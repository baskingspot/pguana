//! Catalog access: typed syscache lookups, relation open/close with lock
//! modes, and simple catalog scans.

const std = @import("std");
const mem = std.mem;

const c = @import("pguana_c");

const cache_specs = @import("cache_specs.zig");
const cstr = @import("cstr.zig");
const custom = @import("custom.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const List = @import("nodes.zig").List;
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");

/// The lock mode passed to `Relation.open` and `Relation.close`.
pub const LockMode = @import("lock.zig").LockMode;

/// The pg_class.relkind code. Not every kind can be opened as a table.
pub const RelationKind = enum(u8) {
    table = c.RELKIND_RELATION,
    index = c.RELKIND_INDEX,
    sequence = c.RELKIND_SEQUENCE,
    toast = c.RELKIND_TOASTVALUE,
    view = c.RELKIND_VIEW,
    materialized_view = c.RELKIND_MATVIEW,
    composite_type = c.RELKIND_COMPOSITE_TYPE,
    foreign_table = c.RELKIND_FOREIGN_TABLE,
    partitioned_table = c.RELKIND_PARTITIONED_TABLE,
    partitioned_index = c.RELKIND_PARTITIONED_INDEX,
    _,

    pub fn fromChar(code: types.Char) RelationKind {
        return @fromBackingInt(code.value);
    }
};

/// The pg_class.relpersistence code.
pub const RelationPersistence = enum(u8) {
    permanent = c.RELPERSISTENCE_PERMANENT,
    unlogged = c.RELPERSISTENCE_UNLOGGED,
    temporary = c.RELPERSISTENCE_TEMP,
    _,
};

/// View properties from the relcache, with PostgreSQL's defaults.
pub const ViewOptions = struct {
    security_invoker: bool,
    security_barrier: bool,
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
        const closed = guard.call(c.table_close, .{ self.raw, @backingInt(self.lock_mode) });
        self.raw = null;
        closed catch |e| err.rethrow(e);
    }

    /// The relation's OID.
    pub fn oid(self: Relation) types.Oid {
        return .{ .value = self.raw.*.rd_id };
    }

    /// The relation's unqualified name, borrowed from the relcache entry.
    /// Valid until `close` releases the relation or a relcache invalidation
    /// rebuilds the entry.
    pub fn name(self: Relation) []const u8 {
        const rel = self.raw.*;
        if (rel.rd_rel == null) return "";
        return mem.sliceTo(&rel.rd_rel.*.relname.data, 0);
    }

    pub fn kind(self: Relation) RelationKind {
        return @fromBackingInt(@as(u8, @bitCast(self.raw.*.rd_rel.*.relkind)));
    }

    /// A temporary relation can belong to another backend.
    pub fn persistence(self: Relation) RelationPersistence {
        return @fromBackingInt(@as(u8, @bitCast(self.raw.*.rd_rel.*.relpersistence)));
    }

    /// True if the current transaction created the relation or changed its
    /// storage locator. This does not establish visibility or lock ownership.
    pub fn createdOrRewritten(self: Relation) bool {
        const rel = self.raw.*;
        return rel.rd_createSubid != c.InvalidSubTransactionId or
            rel.rd_firstRelfilelocatorSubid != c.InvalidSubTransactionId;
    }

    pub fn owner(self: Relation) types.Oid {
        return .{ .value = self.raw.*.rd_rel.*.relowner };
    }

    pub fn namespaceOid(self: Relation) types.Oid {
        return .{ .value = self.raw.*.rd_rel.*.relnamespace };
    }

    /// Null for non-views, including materialized views. Only a view has
    /// ViewOptions in rd_options. A null pointer means both flags are false.
    pub fn viewOptions(self: Relation) ?ViewOptions {
        if (self.kind() != .view) return null;
        const ptr = self.raw.*.rd_options orelse return .{
            .security_invoker = false,
            .security_barrier = false,
        };
        const options: *const c.ViewOptions = @ptrCast(@alignCast(ptr));
        return .{
            .security_invoker = options.security_invoker,
            .security_barrier = options.security_barrier,
        };
    }

    /// Number of columns in the relation's row descriptor.
    pub fn columnCount(self: Relation) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.raw.*.rd_att));
    }

    /// Name of a 0-based column, or null when the column was dropped or the
    /// index is out of range. Borrows the relation's tuple descriptor; valid
    /// until `close` releases the relation or a relcache invalidation rebuilds
    /// it.
    pub fn columnName(self: Relation, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const attr_name = shim.pguana_tupdesc_attr_name(self.raw.*.rd_att, @intCast(col)) orelse
            return null;
        return mem.span(attr_name);
    }

    /// Start a catalog scan over every tuple in a system catalog relation.
    /// The scan registers PostgreSQL's catalog snapshot; close the scan before
    /// closing the relation. Arbitrary user relations are rejected.
    pub fn catalogScan(self: Relation) err.Error!CatalogScan {
        try requireCatalog(self);
        const raw_scan = try guard.call(c.systable_beginscan, .{
            self.raw,
            c.InvalidOid,
            false,
            null,
            0,
            null,
        });
        if (raw_scan == null) {
            return err.raise(.internal_error, "systable_beginscan returned null", .{});
        }
        return .{ .raw = raw_scan, .desc = self.raw.*.rd_att, .names = &.{} };
    }

    /// Start an indexed catalog scan for `cache`, using typed equality keys
    /// validated against the public syscache signature.
    pub fn catalogScanBy(
        self: Relation,
        comptime cache: SysCache,
        keys: anytype,
    ) err.Error!CatalogScan {
        const spec = comptime cache_specs.specFor(@backingInt(cache)) orelse
            @compileError("pguana: indexed catalog scan is not supported for this syscache");
        if (!comptime keysCompatible(cache, @TypeOf(keys))) {
            @compileError("pguana: syscache keys do not match the cache signature");
        }
        try requireCatalog(self);
        if (self.raw.*.rd_id != @as(c.Oid, @intCast(spec.relation_id))) {
            return err.raise(
                .invalid_parameter_value,
                "relation does not match the syscache catalog",
                .{},
            );
        }
        const info = @typeInfo(@TypeOf(keys));
        const n = info.@"struct".field_names.len;
        var values: [n]c.Datum = undefined;
        const names = try palloc.allocator.alloc(types.Name, n);
        errdefer palloc.allocator.free(names);
        var scan_keys: [n]c.ScanKeyData = undefined;
        inline for (info.@"struct".field_names, 0..) |field_name, i| {
            values[i] = try keyDatum(@field(keys, field_name), &names[i]);
            const equality: c.Oid = switch (spec.keys[i].kind) {
                .oid => c.F_OIDEQ,
                .name => c.F_NAMEEQ,
                .int2 => c.F_INT2EQ,
                .int4 => c.F_INT4EQ,
                .char => c.F_CHAREQ,
                .bool => c.F_BOOLEQ,
            };
            try guard.call(c.ScanKeyInit, .{
                &scan_keys[i],
                spec.keys[i].attnum,
                c.BTEqualStrategyNumber,
                equality,
                values[i],
            });
        }
        const index_id: c.Oid = @intCast(spec.index_id);
        const raw_scan = try guard.call(c.systable_beginscan, .{
            self.raw,
            index_id,
            true,
            null,
            @intCast(n),
            &scan_keys[0],
        });
        if (raw_scan == null) {
            return err.raise(.internal_error, "systable_beginscan returned null", .{});
        }
        return .{ .raw = raw_scan, .desc = self.raw.*.rd_att, .names = names };
    }
};

fn requireCatalog(rel: Relation) err.Error!void {
    if (!try guard.call(c.IsCatalogRelation, .{rel.raw})) {
        return err.raise(
            .invalid_parameter_value,
            "catalog scan requires a system catalog relation",
            .{},
        );
    }
}

/// A tuple borrowed from a relation scan. It is valid until the scan ends or
/// moves to the next tuple.
pub const Tuple = struct {
    raw: c.HeapTuple,
    desc: c.TupleDesc,

    pub fn columnCount(self: Tuple) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.desc));
    }

    /// Name of a 0-based column, or null when the column was dropped or the
    /// index is out of range. Borrows the scan's tuple descriptor; valid while
    /// the scan and relation remain open.
    pub fn columnName(self: Tuple, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const name = shim.pguana_tupdesc_attr_name(self.desc, @intCast(col)) orelse return null;
        return mem.span(name);
    }

    /// Decode a 0-based column as `T`. `?T` returns null for a NULL column; a
    /// bare `T` raises `null_value_not_allowed`. String values borrow the
    /// tuple (or the current context after detoasting); `[]u8`, arrays and
    /// composite values are copied into the current memory context.
    pub fn get(self: Tuple, comptime T: type, col: usize) err.Error!T {
        if (col >= self.columnCount()) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        var isnull = false;
        const datum = try guard.call(shim.pguana_heap_getattr, .{
            self.raw, @intCast(col + 1), self.desc, &isnull,
        });
        const oid = shim.pguana_tupdesc_attr_typid(self.desc, @intCast(col));
        return types.decodeChecked(T, datum, isnull, oid, custom.Empty);
    }

    /// Decode a column by name with the same ownership and error rules as `get`.
    pub fn getByName(self: Tuple, comptime T: type, name: []const u8) err.Error!T {
        const col = self.findColumn(name) orelse {
            return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
        };
        return self.get(T, col);
    }

    /// Find the 0-based index of a column by name, or null when absent or
    /// dropped. The name is matched against the scan descriptor.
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

/// A catalog scan over a system catalog relation. Close it before closing the relation.
pub const CatalogScan = struct {
    raw: c.SysScanDesc,
    desc: c.TupleDesc,
    names: []types.Name,

    /// Advance to the next borrowed tuple, or null at the end of the scan.
    pub fn next(self: *CatalogScan) err.Error!?Tuple {
        if (self.raw == null) return null;
        const tuple = try guard.call(c.systable_getnext, .{self.raw});
        if (tuple == null) return null;
        return .{ .raw = tuple, .desc = self.desc };
    }

    /// End the scan. Safe to call once.
    pub fn close(self: *CatalogScan) void {
        if (self.raw == null) return;
        const closed = guard.call(c.systable_endscan, .{self.raw});
        if (self.names.len > 0) palloc.allocator.free(self.names);
        self.raw = null;
        self.names = &.{};
        closed catch |e| err.rethrow(e);
    }
};

/// A PostgreSQL system cache identifier.
pub const SysCache = enum(c_int) {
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
    parameteracloid = c.PARAMETERACLOID,
    partrelid = c.PARTRELID,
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
    cache: SysCache,

    /// Release the system cache reference. Safe to call once.
    pub fn release(self: *SysCacheTuple) void {
        if (self.raw == null) return;
        const released = guard.call(c.ReleaseSysCache, .{self.raw});
        self.raw = null;
        released catch |e| err.rethrow(e);
    }

    // The cache owns the tuple. Borrow a descriptor only for the read.
    fn openCatalog(self: *const SysCacheTuple) err.Error!c.Relation {
        if (self.raw == null) {
            return err.raise(.internal_error, "system cache tuple is released", .{});
        }
        const spec = cache_specs.specFor(@backingInt(self.cache)) orelse
            return err.raise(.internal_error, "system cache tuple has an unsupported cache", .{});
        const relid: c.Oid = @intCast(spec.relation_id);
        const rel = try guard.call(c.RelationIdGetRelation, .{relid});
        if (rel == null) return err.raise(.internal_error, "catalog relation is not open", .{});
        return rel;
    }

    /// Decode a zero-based catalog column. Use an optional type for nullable
    /// columns. Returned values borrow this cached tuple until `release`,
    /// except string values that were toasted, which copy into the current
    /// memory context, and `[]u8`, arrays and composite values, which copy
    /// there too.
    pub fn get(self: *const SysCacheTuple, comptime T: type, col: usize) err.Error!T {
        const rel = try self.openCatalog();
        defer guard.call(c.RelationClose, .{rel}) catch |e| err.rethrow(e);
        const tuple: Tuple = .{ .raw = self.raw, .desc = rel.*.rd_att };
        return tuple.get(T, col);
    }

    /// Decode a named column with the same type checks as a scan tuple.
    pub fn getByName(self: *const SysCacheTuple, comptime T: type, name: []const u8) err.Error!T {
        const rel = try self.openCatalog();
        defer guard.call(c.RelationClose, .{rel}) catch |e| err.rethrow(e);
        const tuple: Tuple = .{ .raw = self.raw, .desc = rel.*.rd_att };
        return tuple.getByName(T, name);
    }
};

/// Look up a tuple in a PostgreSQL system cache. `pguana.lookupSysCache` is
/// the documented root spelling; `catalog.lookup` remains available as a
/// compatibility alias.
///
/// `cache` must be a comptime-supported cache and `keys` must be a tuple that
/// matches that cache's public key signature exactly. Key values are
/// `pguana.Oid`, `pguana.Name`, `[]const u8` (converted to a `name`), `i16`,
/// `i32`, `pguana.Char`, or `bool`. The returned tuple borrows the system
/// cache and must be released with `SysCacheTuple.release`; null means no
/// tuple matched.
pub fn lookup(comptime cache: SysCache, keys: anytype) err.Error!?SysCacheTuple {
    comptime validateKeys(cache, @TypeOf(keys));
    const info = @typeInfo(@TypeOf(keys));
    const n = info.@"struct".field_names.len;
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
    return .{ .raw = raw, .cache = cache };
}

fn keyKindFor(comptime T: type) ?cache_specs.KeyKind {
    if (T == types.Oid) return .oid;
    if (comptime isNameKey(T)) return .name;
    if (T == i16) return .int2;
    if (T == i32 or T == c_int) return .int4;
    if (T == types.Char) return .char;
    if (T == bool) return .bool;
    return null;
}

fn isStringLiteral(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    const p = info.pointer;
    if (p.size != .one or @typeInfo(p.child) != .array) return false;
    return @typeInfo(p.child).array.child == u8;
}

fn keysCompatible(comptime cache: SysCache, comptime Keys: type) bool {
    const spec = cache_specs.specFor(@backingInt(cache)) orelse return false;
    const info = @typeInfo(Keys);
    if (info != .@"struct" or !info.@"struct".is_tuple) return false;
    if (info.@"struct".field_names.len != spec.keys.len) return false;
    inline for (info.@"struct".field_types, 0..) |K, i| {
        const kind = keyKindFor(K) orelse return false;
        if (kind != spec.keys[i].kind) return false;
    }
    return true;
}

fn validateKeys(comptime cache: SysCache, comptime Keys: type) void {
    if (!keysCompatible(cache, Keys)) {
        @compileError("pguana: syscache keys do not match the cache signature");
    }
}

fn isNameKey(comptime T: type) bool {
    return T == types.Name or T == []const u8 or isStringLiteral(T);
}

fn keyDatum(value: anytype, name_buf: *types.Name) err.Error!c.Datum {
    const T = @TypeOf(value);
    if (T == types.Oid) return c.ObjectIdGetDatum(value.value);
    if (T == types.Char) return c.CharGetDatum(value.value);
    if (comptime isNameKey(T)) {
        const name_ptr: *const anyopaque = @ptrCast(&name_buf.data);
        if (T == types.Name) {
            if (value.data[types.name_data_len - 1] != 0) {
                return err.raise(.invalid_text_representation, "unterminated catalog name", .{});
            }
            name_buf.* = value;
        } else {
            const bytes: []const u8 = if (T == []const u8) value else value[0..];
            if (mem.findScalar(u8, bytes, 0) != null) {
                return err.raise(.invalid_text_representation, "NUL in catalog name", .{});
            }
            const parsed: types.Name = try .fromBytes(bytes);
            name_buf.* = parsed;
        }
        return c.PointerGetDatum(name_ptr);
    }
    if (T == i16) return c.Int16GetDatum(value);
    if (T == i32 or T == c_int) return c.Int32GetDatum(value);
    if (T == bool) return c.BoolGetDatum(value);
    @compileError("pguana: unsupported syscache key type " ++ @typeName(T));
}

test "syscache signatures reject mismatches" {
    const testing = std.testing;
    const Oid = types.Oid;
    inline for (std.enums.values(SysCache)) |cache| {
        try testing.expect(cache_specs.specFor(@backingInt(cache)) != null);
    }
    try testing.expect(keysCompatible(.rel_oid, @TypeOf(.{@as(Oid, undefined)})));
    try testing.expect(!keysCompatible(.rel_oid, @TypeOf(.{ @as(Oid, undefined), @as(i32, 0) })));
    try testing.expect(!keysCompatible(.rel_oid, @TypeOf(.{@as(i32, 0)})));
    try testing.expect(!keysCompatible(.rel_name_nsp, @TypeOf(.{@as(Oid, undefined)})));
    try testing.expect(keysCompatible(
        .rel_name_nsp,
        @TypeOf(.{ @as([]const u8, undefined), @as(Oid, undefined) }),
    ));
    try testing.expect(keysCompatible(
        .att_num,
        @TypeOf(.{ @as(Oid, undefined), @as(i16, 0) }),
    ));
    try testing.expect(!keysCompatible(
        .att_num,
        @TypeOf(.{ @as(Oid, undefined), @as(i32, 0) }),
    ));
    try testing.expect(!keysCompatible(
        .amopopid,
        @TypeOf(.{ @as(Oid, undefined), @as(Oid, undefined), @as(Oid, undefined) }),
    ));
}

/// Whether a pending partition detach follows the active snapshot or the
/// catalog row. Both modes include ordinary inheritance children.
pub const InheritanceVisibility = enum { snapshot, include_detaching };

/// Return direct child OIDs in the current memory context, not descendants.
/// The slice is valid until that context resets. PostgreSQL retains child
/// locks until transaction end. With .none, a concurrent drop can remove a
/// child before you open it.
pub fn inheritanceChildren(
    parent: types.Oid,
    lock: LockMode,
    visibility: InheritanceVisibility,
) err.Error!List(types.Oid) {
    const raw = try guard.call(c.find_inheritance_children_extended, .{
        parent.value, visibility == .snapshot, @backingInt(lock), null, null,
    });
    return List(types.Oid).init(raw);
}
