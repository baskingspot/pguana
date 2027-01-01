//! Catalog access: typed syscache lookups, relation open/close with lock
//! modes, and simple catalog scans.

const std = @import("std");
const mem = std.mem;

const c = @import("pguana_c");

const cstr = @import("cstr.zig");
const custom = @import("custom.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");

/// The lock mode passed to `Relation.open` and `Relation.close`.
pub const LockMode = enum(c.LOCKMODE) {
    none = c.NoLock,
    access_share = c.AccessShareLock,
    row_share = c.RowShareLock,
    row_exclusive = c.RowExclusiveLock,
    share_update_exclusive = c.ShareUpdateExclusiveLock,
    share = c.ShareLock,
    share_row_exclusive = c.ShareRowExclusiveLock,
    exclusive = c.ExclusiveLock,
    access_exclusive = c.AccessExclusiveLock,
};

/// A PostgreSQL relation opened with `open` or `tryOpen`. Close it with
/// `close` before the surrounding memory context resets. The relation and its
/// lock mode must be matched by the caller; `close` uses the mode saved at open.
pub const Relation = struct {
    raw: c.Relation,
    lock_mode: LockMode,

    /// Open a relation by OID with `lock_mode`. Missing relations raise a
    /// PostgreSQL error; use `tryOpen` when absence is normal.
    pub fn open(relid: types.Oid, lock_mode: LockMode) err.Error!Relation {
        const raw = try guard.call(c.table_open, .{ relid.value, @backingInt(lock_mode) });
        if (raw == null) {
            return err.raise(.internal_error, "table_open returned null", .{});
        }
        return .{ .raw = raw, .lock_mode = lock_mode };
    }

    /// Open a relation by OID, returning null when it does not exist.
    pub fn tryOpen(relid: types.Oid, lock_mode: LockMode) err.Error!?Relation {
        const raw = try guard.call(c.try_table_open, .{ relid.value, @backingInt(lock_mode) });
        if (raw == null) return null;
        return .{ .raw = raw, .lock_mode = lock_mode };
    }

    /// Close the relation and release its lock. Safe to call once.
    pub fn close(self: *Relation) void {
        if (self.raw == null) return;
        // ziglint-ignore: Z026 -- cleanup drops table_close errors; it returns void
        guard.call(c.table_close, .{ self.raw, @backingInt(self.lock_mode) }) catch {};
        self.raw = null;
    }

    /// The relation's OID.
    pub fn oid(self: Relation) types.Oid {
        return .{ .value = self.raw.*.rd_id };
    }

    /// The relation's unqualified name, borrowed from the relcache entry.
    pub fn name(self: Relation) []const u8 {
        const rel = self.raw.*;
        if (rel.rd_rel == null) return "";
        return mem.sliceTo(&rel.rd_rel.*.relname.data, 0);
    }

    /// Number of columns in the relation's row descriptor.
    pub fn columnCount(self: Relation) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.raw.*.rd_att));
    }

    /// Name of a 0-based column, or null when the column was dropped or the
    /// index is out of range.
    pub fn columnName(self: Relation, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const attr_name = shim.pguana_tupdesc_attr_name(self.raw.*.rd_att, @intCast(col)) orelse
            return null;
        return mem.span(attr_name);
    }

    /// Start a catalog scan over every tuple in the relation. The scan uses
    /// PostgreSQL's catalog snapshot; close the scan before closing the relation.
    pub fn scan(self: Relation) err.Error!Scan {
        const rel_id = self.raw.*.rd_id;
        const snapshot = try guard.call(c.GetCatalogSnapshot, .{rel_id});
        const raw_scan = try guard.call(c.systable_beginscan, .{
            self.raw,
            c.InvalidOid,
            false,
            snapshot,
            0,
            null,
        });
        if (raw_scan == null) {
            return err.raise(.internal_error, "systable_beginscan returned null", .{});
        }
        return .{ .raw = raw_scan, .desc = self.raw.*.rd_att };
    }
};

/// A tuple borrowed from a relation scan. It is valid until the scan ends or
/// moves to the next tuple.
pub const Tuple = struct {
    raw: c.HeapTuple,
    desc: c.TupleDesc,

    pub fn columnCount(self: Tuple) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.desc));
    }

    pub fn columnName(self: Tuple, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const name = shim.pguana_tupdesc_attr_name(self.desc, @intCast(col)) orelse return null;
        return mem.span(name);
    }

    /// Decode a 0-based column as `T`. `?T` returns null for a NULL column; a
    /// bare `T` raises `null_value_not_allowed`.
    pub fn get(self: Tuple, comptime T: type, col: usize) err.Error!T {
        if (col >= self.columnCount()) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        var isnull = false;
        const datum = shim.pguana_heap_getattr(self.raw, @intCast(col + 1), self.desc, &isnull);
        const oid = shim.pguana_tupdesc_attr_typid(self.desc, @intCast(col));
        return types.decodeChecked(T, datum, isnull, oid, custom.Empty);
    }

    pub fn getByName(self: Tuple, comptime T: type, name: []const u8) err.Error!T {
        const col = self.findColumn(name) orelse {
            return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
        };
        return self.get(T, col);
    }

    pub fn findColumn(self: Tuple, name: []const u8) ?usize {
        const natts = self.columnCount();
        var i: usize = 0;
        while (i < natts) : (i += 1) {
            const col_name = shim.pguana_tupdesc_attr_name(self.desc, @intCast(i)) orelse continue;
            if (cstr.eql(col_name, name)) return i;
        }
        return null;
    }
};

/// A catalog scan over a relation. Close it before closing the relation.
pub const Scan = struct {
    raw: c.SysScanDesc,
    desc: c.TupleDesc,

    /// Advance to the next borrowed tuple, or null at the end of the scan.
    pub fn next(self: *Scan) err.Error!?Tuple {
        if (self.raw == null) return null;
        const tuple = try guard.call(c.systable_getnext, .{self.raw});
        if (tuple == null) return null;
        return .{ .raw = tuple, .desc = self.desc };
    }

    /// End the scan. Safe to call once.
    pub fn close(self: *Scan) void {
        if (self.raw == null) return;
        // ziglint-ignore: Z026 -- cleanup drops systable_endscan errors; it returns void
        guard.call(c.systable_endscan, .{self.raw}) catch {};
        self.raw = null;
    }
};

/// A PostgreSQL system cache identifier.
pub const SysCache = enum(c_int) {
    invalid = -1,
    aggfnoid = c.AGGFNOID,
    amname = c.AMNAME,
    amoid = c.AMOID,
    amopopid = c.AMOPOPID,
    amopstrategy = c.AMOPSTRATEGY,
    amprocnum = c.AMPROCNUM,
    attname = c.ATTNAME,
    attnum = c.ATTNUM,
    authmemmemrole = c.AUTHMEMMEMROLE,
    authmemrolemem = c.AUTHMEMROLEMEM,
    authname = c.AUTHNAME,
    authoid = c.AUTHOID,
    castsourcetarget = c.CASTSOURCETARGET,
    claamnamensp = c.CLAAMNAMENSP,
    claoid = c.CLAOID,
    collnameencnsp = c.COLLNAMEENCNSP,
    colloid = c.COLLOID,
    condefault = c.CONDEFAULT,
    connamensp = c.CONNAMENSP,
    constroid = c.CONSTROID,
    convoid = c.CONVOID,
    databaseoid = c.DATABASEOID,
    defaclrolenspobj = c.DEFACLROLENSPOBJ,
    enumoid = c.ENUMOID,
    enumtypoidname = c.ENUMTYPOIDNAME,
    eventtriggername = c.EVENTTRIGGERNAME,
    eventtriggeroid = c.EVENTTRIGGEROID,
    extensionname = c.EXTENSIONNAME,
    extensionoid = c.EXTENSIONOID,
    foreigndatawrappername = c.FOREIGNDATAWRAPPERNAME,
    foreigndatawrapperoid = c.FOREIGNDATAWRAPPEROID,
    foreignservername = c.FOREIGNSERVERNAME,
    foreignserveroid = c.FOREIGNSERVEROID,
    foreigntablerel = c.FOREIGNTABLEREL,
    indexrelid = c.INDEXRELID,
    langname = c.LANGNAME,
    langoid = c.LANGOID,
    namespacename = c.NAMESPACENAME,
    namespaceoid = c.NAMESPACEOID,
    opernamensp = c.OPERNAMENSP,
    operoid = c.OPEROID,
    opfamilyamnamensp = c.OPFAMILYAMNAMENSP,
    opfamilyoid = c.OPFAMILYOID,
    parameteraclname = c.PARAMETERACLNAME,
    parameteracloid = c.PARAMETERACLOID,
    partrelid = c.PARTRELID,
    procnameargsnsp = c.PROCNAMEARGSNSP,
    procoid = c.PROCOID,
    publicationname = c.PUBLICATIONNAME,
    publicationnamespace = c.PUBLICATIONNAMESPACE,
    publicationnamespacemap = c.PUBLICATIONNAMESPACEMAP,
    publicationoid = c.PUBLICATIONOID,
    publicationrel = c.PUBLICATIONREL,
    publicationrelmap = c.PUBLICATIONRELMAP,
    rangemultirange = c.RANGEMULTIRANGE,
    rangetype = c.RANGETYPE,
    relnamensp = c.RELNAMENSP,
    reloid = c.RELOID,
    replorigident = c.REPLORIGIDENT,
    replorigname = c.REPLORIGNAME,
    rulerelname = c.RULERELNAME,
    seqrelid = c.SEQRELID,
    statextdatastxoid = c.STATEXTDATASTXOID,
    statextnamensp = c.STATEXTNAMENSP,
    statextoid = c.STATEXTOID,
    statrelattinh = c.STATRELATTINH,
    subscriptionname = c.SUBSCRIPTIONNAME,
    subscriptionoid = c.SUBSCRIPTIONOID,
    subscriptionrelmap = c.SUBSCRIPTIONRELMAP,
    tablespaceoid = c.TABLESPACEOID,
    trfoid = c.TRFOID,
    trftypelang = c.TRFTYPELANG,
    tsconfigmap = c.TSCONFIGMAP,
    tsconfignamensp = c.TSCONFIGNAMENSP,
    tsconfigoid = c.TSCONFIGOID,
    tsdictnamensp = c.TSDICTNAMENSP,
    tsdictoid = c.TSDICTOID,
    tsparsernamensp = c.TSPARSERNAMENSP,
    tsparseroid = c.TSPARSEROID,
    tstemplatenamensp = c.TSTEMPLATENAMENSP,
    tstemplateoid = c.TSTEMPLATEOID,
    typenamensp = c.TYPENAMENSP,
    typeoid = c.TYPEOID,
    usermappingoid = c.USERMAPPINGOID,
    usermappinguserserver = c.USERMAPPINGUSERSERVER,

    pub const type_oid = .typeoid;
    pub const type_name_nsp = .typenamensp;
    pub const rel_oid = .reloid;
    pub const rel_name_nsp = .relnamensp;
    pub const att_name = .attname;
    pub const att_num = .attnum;
    pub const proc_oid = .procoid;
    pub const extension_oid = .extensionoid;
    pub const extension_name = .extensionname;
    pub const event_trigger_oid = .eventtriggeroid;
    pub const event_trigger_name = .eventtriggername;
    pub const namespace_oid = .namespaceoid;
    pub const namespace_name = .namespacename;
};

/// A tuple borrowed from a system cache lookup. Release it exactly once with
/// `release`.
pub const SysCacheTuple = struct {
    raw: c.HeapTuple,

    pub fn release(self: SysCacheTuple) void {
        if (self.raw == null) return;
        // ziglint-ignore: Z026 -- cleanup drops ReleaseSysCache errors; it returns void
        guard.call(c.ReleaseSysCache, .{self.raw}) catch {};
    }
};

/// Look up a tuple in a PostgreSQL system cache.
///
/// `keys` is a tuple of 1 to 4 typed key values: `pguana.Oid`, `pguana.Name`,
/// `[]const u8` (converted to a `name` key), `i16`, `i32`, or `bool`. The
/// returned tuple borrows the system cache and must be released with
/// `SysCacheTuple.release`. Returns null when no tuple matches.
pub fn lookup(cache: SysCache, keys: anytype) err.Error!?SysCacheTuple {
    const info = @typeInfo(@TypeOf(keys));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("pguana: syscache keys must be a tuple");
    }
    const n = info.@"struct".field_names.len;
    if (n < 1 or n > 4) {
        @compileError("pguana: syscache lookup takes 1 to 4 keys");
    }
    var values: [n]c.Datum = undefined;
    var names: [n]types.Name = undefined;
    inline for (info.@"struct".field_names, 0..) |field_name, i| {
        values[i] = try keyDatum(@field(keys, field_name), &names[i]);
    }
    const raw = switch (n) {
        1 => try guard.call(c.SearchSysCache1, .{ @backingInt(cache), values[0] }),
        2 => try guard.call(c.SearchSysCache2, .{ @backingInt(cache), values[0], values[1] }),
        3 => try guard.call(c.SearchSysCache3, .{
            @backingInt(cache),
            values[0],
            values[1],
            values[2],
        }),
        4 => try guard.call(c.SearchSysCache4, .{
            @backingInt(cache),
            values[0],
            values[1],
            values[2],
            values[3],
        }),
        else => unreachable,
    };
    if (raw == null) return null;
    return .{ .raw = raw };
}

fn keyDatum(value: anytype, name_buf: *types.Name) err.Error!c.Datum {
    const T = @TypeOf(value);
    if (T == types.Oid) return c.ObjectIdGetDatum(value.value);
    const name_ptr: *const anyopaque = @ptrCast(&name_buf.data);
    if (T == types.Name) {
        name_buf.* = value;
        return c.PointerGetDatum(name_ptr);
    }
    if (T == []const u8) {
        const parsed: types.Name = try .fromBytes(value);
        name_buf.* = parsed;
        return c.PointerGetDatum(name_ptr);
    }
    if (T == i16) return c.Int16GetDatum(value);
    if (T == i32 or T == c_int) return c.Int32GetDatum(value);
    if (T == bool) return c.BoolGetDatum(value);
    @compileError("pguana: unsupported syscache key type " ++ @typeName(T));
}
