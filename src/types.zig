//! Type mapping between Zig types and PostgreSQL types: SQL type names,
//! SQLSTATE-free argument decoding, and result encoding.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const testing = std.testing;

const c = @import("pguana_c");
const extension_info = @import("pguana_extension");

const custom = @import("custom.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");
const sqlgen = @import("sqlgen.zig");

/// PostgreSQL `oid`, distinct from `u32` in signatures. Built-in type OID
/// names live on `TypeOid`.
pub const Oid = @import("oid.zig").Oid;
pub const TypeOid = @import("oid.zig").TypeOid;

/// A text datum borrowed from PostgreSQL. Zero-copy in and out.
pub const Text = struct {
    datum: c.Datum,

    /// Borrow the datum's bytes. An inline datum stays borrowed from its
    /// owner (the function call, SPI row, or copied datum). A toasted datum is
    /// detoasted into the current memory context and the slice is valid until
    /// that context resets.
    pub fn bytes(self: Text) err.Error![]const u8 {
        return textBytes(self.datum);
    }
};

/// A bytea datum borrowed from PostgreSQL. Zero-copy in and out.
pub const Bytea = struct {
    datum: c.Datum,

    /// Borrow the datum's bytes with the same lifetime as `Text.bytes`.
    pub fn bytes(self: Bytea) err.Error![]const u8 {
        return textBytes(self.datum);
    }
};

/// A UUID stored as 16 bytes by reference.
pub const Uuid = struct {
    bytes: [16]u8,

    pub const pguana_sql_name = "uuid";

    pub fn fromBytes(bytes: [16]u8) Uuid {
        return .{ .bytes = bytes };
    }
};

/// PostgreSQL `date`: days since 2000-01-01.
pub const Date = struct {
    days: i32,

    pub const pguana_sql_name = "date";
};

/// PostgreSQL `time`: microseconds since midnight.
pub const Time = struct {
    micros: i64,

    pub const pguana_sql_name = "time";
};

/// PostgreSQL `timetz`: time of day and numeric zone offset in seconds.
pub const TimeTz = struct {
    time: i64,
    zone: i32,

    pub const pguana_sql_name = "timetz";
};

/// PostgreSQL `timestamp`: microseconds since 2000-01-01.
pub const Timestamp = struct {
    micros: i64,

    pub const pguana_sql_name = "timestamp";
};

/// PostgreSQL `timestamptz`: microseconds since 2000-01-01 UTC.
pub const TimestampTz = struct {
    micros: i64,

    pub const pguana_sql_name = "timestamptz";
};

/// PostgreSQL `interval`, in PostgreSQL's months/days/microseconds split.
pub const Interval = struct {
    time: i64,
    day: i32,
    month: i32,

    pub const pguana_sql_name = "interval";
};

/// PostgreSQL `name`: up to 63 bytes plus a NUL terminator.
pub const name_data_len = 64;

/// A PostgreSQL `name`. The fixed buffer is stored inline, so the value owns
/// its bytes and copies with the struct.
pub const Name = struct {
    data: [name_data_len]u8,

    pub const pguana_sql_name = "name";

    /// Borrow this value's bytes while the original `Name` remains alive and unchanged.
    pub fn bytes(self: *const Name) []const u8 {
        assert(self.data[name_data_len - 1] == 0);
        return mem.sliceTo(&self.data, 0);
    }

    /// Build a `name` value. Raises `name_too_long` when `text` exceeds
    /// PostgreSQL's 63-byte limit instead of truncating it silently.
    pub fn fromBytes(text: []const u8) err.Error!Name {
        if (text.len >= name_data_len) {
            return err.raiseFmt(
                .name_too_long,
                "name value is {d} bytes; the limit is {d}",
                .{ text.len, name_data_len - 1 },
            );
        }
        var out: Name = .{ .data = @splat(0) };
        @memcpy(out.data[0..text.len], text);
        return out;
    }
};

/// True when `T` is a `pguana.Array(E)` view type.
pub fn isArrayView(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "pguana_array_elem"),
        else => false,
    };
}

fn hasInlineLayout(comptime T: type) bool {
    return T == bool or T == i16 or T == i32 or T == i64 or T == f32 or T == f64 or
        T == Uuid or T == Date or T == Time or T == Timestamp or T == TimestampTz or
        T == Oid or T == Char;
}

/// A borrowed PostgreSQL array. Passing it in or out copies nothing, and
/// `.get(i)` decodes one element at a time. `.slice()` returns a slice into
/// the array's own data for the fixed-width scalar element types PostgreSQL
/// stores inline (bool, i16, i32, i64, f32, f64, Uuid, Date, Time, Timestamp,
/// TimestampTz, Oid, Char); it returns null for nulls, more than one
/// dimension, or an alignment it cannot honor.
///
/// The view and every slice borrow the `ArrayType` datum. A function argument
/// view expires when the call returns; a `Row.borrow` view expires at the next
/// SPI execution on the connection; a `Row.get` view lives in the caller
/// context until that context resets. Copy before the owner is released.
pub fn Array(comptime T: type) type {
    if (@typeInfo(T) == .optional) {
        @compileError("pguana: Array(T) element type must not be optional; use []const ?T");
    }
    return struct {
        const Self = @This();

        pub const pguana_array_elem = T;

        datum: c.Datum,

        /// Number of elements in the array.
        pub fn len(self: Self) usize {
            return @intCast(shim.pguana_array_len(self.datum));
        }

        /// True when the array has no elements.
        pub fn isEmpty(self: Self) bool {
            return self.len() == 0;
        }

        /// Decode element `i`, or null when `i` is out of range or the element
        /// is NULL. Scalar values are copies; pass-by-reference elements borrow
        /// the array datum.
        pub fn get(self: Self, i: usize) err.Error!?T {
            var value: c.Datum = 0;
            var isnull: bool = true;
            if (!shim.pguana_array_get(self.datum, @intCast(i), &value, &isnull)) {
                return null;
            }
            if (isnull) return null;
            return try decodeDatumWith(T, value, oidFor(T), custom.Empty);
        }

        /// Borrow the inline element data as a slice, or null when the array
        /// has nulls, more than one dimension, or an alignment unsupported for
        /// `T`. The slice is valid while the array datum is alive.
        pub fn slice(self: Self) ?[]const T {
            if (comptime !hasInlineLayout(T)) {
                @compileError(
                    "pguana: Array(" ++ @typeName(T) ++ ") has no zero-copy slice; use get()",
                );
            }
            var data: ?[*]const u8 = null;
            var nitems: c_int = 0;
            var hasnull: c_int = 0;
            var ndim: c_int = 0;
            shim.pguana_array_view(self.datum, &data, &nitems, &hasnull, &ndim);
            if (ndim > 1 or hasnull != 0) return null;
            const n: usize = @intCast(nitems);
            if (n == 0) return &.{};
            const ptr = data orelse return null;
            if (@intFromPtr(ptr) % @alignOf(T) != 0) return null;
            const typed: [*]const T = @ptrCast(@alignCast(ptr));
            return typed[0..n];
        }
    };
}

/// A value of PostgreSQL's `anyelement` pseudo-type: the resolved type's
/// datum plus its OID. Use `.get(T)` to read it as a Zig type and
/// `AnyElement.from(T, value)` to build one.
pub const AnyElement = struct {
    datum: c.Datum,
    oid: c.Oid,

    pub const pguana_sql_name = "anyelement";

    /// Decode the element as `T`. Pass-by-reference values borrow the datum.
    pub fn get(self: *const AnyElement, comptime T: type) err.Error!T {
        try checkOidWith(T, self.oid, custom.Empty);
        return decodeDatumWith(T, self.datum, self.oid, custom.Empty);
    }

    /// Build an `AnyElement` from a Zig value. A pass-by-reference value is
    /// encoded into the current memory context and is valid until it resets.
    pub fn from(comptime T: type, value: T) err.Error!AnyElement {
        const oid = oidFor(T);
        return .{
            .datum = try encodeDatumWith(T, value, oid, custom.Empty),
            .oid = oid,
        };
    }

    /// The resolved element type OID.
    pub fn typeOid(self: *const AnyElement) TypeOid {
        return @fromBackingInt(self.oid);
    }
};

/// A borrowed `anyarray` datum. `.getAny(i)` reads one element as an
/// `AnyElement`; `.as(T)` checks the element type and returns a typed
/// `pguana.Array(T)` view. Both borrow the array datum; copy before its owner
/// (function call, SPI row, or caller context) is released.
pub const AnyArray = struct {
    datum: c.Datum,
    array_oid: c.Oid,

    pub const pguana_sql_name = "anyarray";

    pub fn len(self: *const AnyArray) usize {
        return @intCast(shim.pguana_array_len(self.datum));
    }

    pub fn isEmpty(self: *const AnyArray) bool {
        return self.len() == 0;
    }

    pub fn elementOid(self: *const AnyArray) TypeOid {
        return @fromBackingInt(shim.pguana_array_element_type(self.array_oid));
    }

    /// Decode element `i` as an untyped `AnyElement`, or null when out of
    /// range or NULL. Pass-by-reference values borrow the array datum.
    pub fn getAny(self: *const AnyArray, i: usize) err.Error!?AnyElement {
        var value: c.Datum = 0;
        var isnull: bool = true;
        if (!shim.pguana_array_get(self.datum, @intCast(i), &value, &isnull)) {
            return null;
        }
        if (isnull) return null;
        return .{ .datum = value, .oid = @backingInt(self.elementOid()) };
    }

    /// Return a typed view over the array after checking its element type.
    /// The view borrows this array datum.
    pub fn as(self: *const AnyArray, comptime T: type) err.Error!Array(T) {
        try checkOidWith(T, shim.pguana_array_element_type(self.array_oid), custom.Empty);
        return .{ .datum = self.datum };
    }

    /// Decode element `i` as `T`, or null when out of range or NULL.
    pub fn get(self: *const AnyArray, comptime T: type, i: usize) err.Error!?T {
        const view = try self.as(T);
        return view.get(i);
    }

    /// Build an `anyarray` from a slice. The datum is encoded into the current
    /// memory context and is valid until it resets.
    pub fn fromSlice(comptime T: type, items: []const T) err.Error!AnyArray {
        return .{
            .datum = try encodeDatumWith([]const T, items, 0, custom.Empty),
            .array_oid = shim.pguana_array_oid(oidFor(T)),
        };
    }
};

/// PostgreSQL `"char"`, the one-byte internal character type.
pub const Char = struct {
    value: u8,

    pub const pguana_sql_name = "\"char\"";
};

fn DatumView(comptime oid_const: c_int, comptime sql_name: []const u8) type {
    return struct {
        const Self = @This();

        datum: c.Datum,

        pub const pguana_sql_name = sql_name;

        /// Render the datum through its type output function. PostgreSQL
        /// allocates the string in the current memory context; the slice is
        /// valid until that context resets.
        pub fn bytes(self: Self) err.Error![]const u8 {
            var ptr: [*]const u8 = undefined;
            const len = try guard.call(shim.pguana_type_output_text, .{
                self.datum,
                oid_const,
                &ptr,
            });
            return ptr[0..@intCast(len)];
        }
    };
}

/// PostgreSQL `json` as a borrowed datum view; `.bytes()` returns the text.
pub const Json = DatumView(c.JSONOID, "json");
/// PostgreSQL `jsonb` as a borrowed datum view; `.bytes()` returns canonical text.
pub const Jsonb = DatumView(c.JSONBOID, "jsonb");
/// PostgreSQL `numeric` as a borrowed datum view; `.bytes()` returns decimal text.
pub const Numeric = DatumView(c.NUMERICOID, "numeric");

/// PostgreSQL `pg_lsn`, a 64-bit WAL position.
pub const Lsn = struct {
    value: u64,

    pub const pguana_sql_name = "pg_lsn";

    pub fn from(value: u64) Lsn {
        return .{ .value = value };
    }

    /// Format as PostgreSQL prints an LSN: `X/Y` in uppercase hex. The
    /// returned slice borrows `buf` and stays valid until `buf` is overwritten
    /// or released; it is empty when `buf` is too small.
    pub fn format(self: Lsn, buf: []u8) []const u8 {
        return mem.print(buf, "{X}/{X}", .{
            @as(u32, @truncate(self.value >> 32)),
            @as(u32, @truncate(self.value)),
        }) catch "";
    }

    pub fn parse(text: []const u8) err.Error!Lsn {
        const slash = mem.findScalar(u8, text, '/') orelse
            return err.raise(.invalid_text_representation, "invalid pg_lsn value", .{});
        const hi = std.fmt.parseInt(u32, text[0..slash], 16) catch
            return err.raise(.invalid_text_representation, "invalid pg_lsn value", .{});
        const lo = std.fmt.parseInt(u32, text[slash + 1 ..], 16) catch
            return err.raise(.invalid_text_representation, "invalid pg_lsn value", .{});
        return .{ .value = (@as(u64, hi) << 32) | lo };
    }
};

/// PostgreSQL `xid`, a 32-bit transaction id.
pub const Xid = struct {
    value: u32,

    pub const pguana_sql_name = "xid";
};

/// Fixed slot prefix, independent of the stored type's layout. The value
/// starts at an aligned offset after this header, never by reinterpreting the
/// allocation as a generic struct containing `T`.
const ExtraHeader = extern struct {
    type_tag: *const u8,
};

// A unique static address per T, so reusing a slot with a different Zig type
// is caught without storing or comparing type-name strings.
fn extraTypeTag(comptime T: type) *const u8 {
    const Tag = struct {
        const target = T;
        var marker: u8 = 0;
    };
    _ = Tag.target;
    return &Tag.marker;
}

fn extraValueOffset(comptime T: type) usize {
    return mem.alignForward(usize, @sizeOf(ExtraHeader), @alignOf(T));
}

fn extraAlignment(comptime T: type) usize {
    return @max(@alignOf(ExtraHeader), @alignOf(T));
}

/// An injected parameter holding the raw function-call info.
pub const FnCall = struct {
    raw: c.FunctionCallInfo,

    pub fn pguanaInject(fcinfo: c.FunctionCallInfo) FnCall {
        return .{ .raw = fcinfo };
    }

    pub fn collation(self: FnCall) Oid {
        return .{ .value = self.raw[0].fncollation };
    }

    fn flinfo(self: FnCall) err.Error!*c.FmgrInfo {
        if (self.raw == null) {
            return err.raise(.internal_error, "function call has no call info", .{});
        }
        const info = self.raw[0].flinfo;
        if (info == null) {
            return err.raise(
                .feature_not_supported,
                "per-call-site state is not available in a direct function call",
                .{},
            );
        }
        return @ptrCast(@alignCast(info));
    }

    /// Borrow the memory context that owns this call site (`FmgrInfo.fn_mcxt`).
    ///
    /// Allocations made in it live until that context resets or is deleted,
    /// not just for the current call; for an executor expression that is
    /// usually the current statement. Do not `deinit` this borrowed handle.
    /// A direct function call has no call-site context and raises
    /// `feature_not_supported`.
    pub fn context(self: FnCall) err.Error!palloc.MemoryContext {
        const info = try self.flinfo();
        if (info.fn_mcxt == null) {
            return err.raise(
                .internal_error,
                "function call has no call-site memory context",
                .{},
            );
        }
        return .{ .raw = info.fn_mcxt };
    }

    /// Allocate from the call-site context (`FmgrInfo.fn_mcxt`). The
    /// allocations live until that context resets, not just for the current
    /// call. For one typed value kept across calls, use `fnExtra`.
    pub fn allocator(self: FnCall) err.Error!mem.Allocator {
        return (try self.context()).allocator();
    }

    /// Get or initialize the typed value kept in `FmgrInfo.fn_extra` for this
    /// call site. The value lives in `FmgrInfo.fn_mcxt` and is initialized from
    /// `initial` only on first use; later calls return the same pointer.
    ///
    /// The state belongs to the call site, not to one call. A query expression
    /// reuses the same slot for every row and rescan, and the arguments can
    /// change between calls, so revalidate cached values when an argument
    /// changes instead of assuming the first call's arguments stay constant.
    /// Values or pointers inside `initial` must outlive the call site, not
    /// point into the current call's stack frame.
    ///
    /// The slot is owned by this call site and must never be shared with
    /// PostgreSQL or another handler. Use this only in a scalar function;
    /// PostgreSQL's value-per-call SRF protocol (including
    /// `init_MultiFuncCall`) owns `fn_extra` for its own state, so never use
    /// `fnExtra` alongside it. A direct function call has no slot and raises
    /// `feature_not_supported`. Use one Zig type per call site: a different
    /// type raises `datatype_mismatch`. The returned value belongs to
    /// `fn_mcxt`; do not free or destroy it.
    ///
    /// The slot is expected to contain a value written by a previous
    /// `fnExtra` call for this call site; another owner writing it is a
    /// programming error outside the contract. The slot and its value live in
    /// `fn_mcxt`: when that context resets or is deleted, create or
    /// reinitialize a fresh `FmgrInfo` with `fn_extra = null` before calling
    /// `fnExtra` again. PostgreSQL does not clear `fn_extra` when a context
    /// resets.
    pub fn fnExtra(self: FnCall, comptime T: type, initial: T) err.Error!*T {
        const info = try self.flinfo();
        if (info.fn_extra) |raw| {
            if (@intFromPtr(raw) % @alignOf(ExtraHeader) != 0) {
                return err.raise(
                    .internal_error,
                    "function call extra slot is not aligned",
                    .{},
                );
            }
            // Check the fixed leading header before touching any T-relative
            // address. A mismatch must not cast or index as the new T.
            const header: *const ExtraHeader = @ptrCast(@alignCast(raw));
            if (header.type_tag != extraTypeTag(T)) {
                return err.raise(
                    .datatype_mismatch,
                    "function call extra slot holds a different type",
                    .{},
                );
            }
            const offset = comptime extraValueOffset(T);
            const value_addr = @intFromPtr(raw) + offset;
            if (value_addr % @alignOf(T) != 0) {
                return err.raise(
                    .internal_error,
                    "function call extra slot is not aligned for its type",
                    .{},
                );
            }
            const base: [*]u8 = @ptrCast(raw);
            const value: *T = @ptrCast(@alignCast(base + offset));
            return value;
        }
        const alloc = try self.allocator();
        const alignment = comptime mem.Alignment.fromByteUnits(extraAlignment(T));
        const offset = comptime extraValueOffset(T);
        const total = offset + @max(@sizeOf(T), 1);
        const bytes = try alloc.alignedAlloc(u8, alignment, total);
        const header: *ExtraHeader = @ptrCast(@alignCast(bytes.ptr));
        header.* = .{ .type_tag = extraTypeTag(T) };
        const value: *T = @ptrCast(@alignCast(bytes.ptr + offset));
        value.* = initial;
        info.fn_extra = @ptrCast(bytes.ptr);
        return value;
    }
};

/// True when `T` is supplied by the wrapper rather than decoded from a SQL
/// argument. A type opts in with `pub fn pguanaInject(fcinfo) T`.
pub fn isInjected(comptime T: type) bool {
    if (T == FnCall) return true;
    return switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => @hasDecl(T, "pguanaInject"),
        else => false,
    };
}

fn isArrayType(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    const p = info.pointer;
    return p.size == .slice and p.child != u8;
}

fn sqlTypeComptimeWith(comptime T: type, comptime Registry: type) []const u8 {
    if (comptime isArrayView(T)) {
        return sqlTypeComptimeWith(T.pguana_array_elem, Registry) ++ "[]";
    }
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => {
            if (@hasDecl(T, "pguana_sql_name")) return T.pguana_sql_name;
            if (comptime Registry.has(T)) {
                const name = Registry.sqlName(T);
                if (comptime Registry.desc(T).kind == .alias) return name;
                return sqlgen.quoteIdent(name);
            }
        },
        else => {},
    }
    if (T == void) return "void";
    if (T == bool) return "boolean";
    if (T == i16) return "smallint";
    if (T == i32) return "integer";
    if (T == i64) return "bigint";
    if (T == f32) return "real";
    if (T == f64) return "double precision";
    if (T == []const u8 or T == []u8) return "text";
    if (T == Text) return "text";
    if (T == Bytea) return "bytea";
    if (T == FnCall) @compileError("pguana: FnCall has no SQL type");
    const info = @typeInfo(T);
    if (info == .optional) return sqlTypeComptimeWith(info.optional.child, Registry);
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .slice) {
            if (p.child == u8) return "text";
            return sqlTypeComptimeWith(p.child, Registry) ++ "[]";
        }
    }
    @compileError("pguana: no SQL type for " ++ @typeName(T));
}

pub fn sqlTypeWith(comptime T: type, comptime Registry: type) []const u8 {
    return comptime sqlTypeComptimeWith(T, Registry);
}

/// The SQL type name for `T` using the built-in type mapping.
pub fn sqlType(comptime T: type) []const u8 {
    return sqlTypeWith(T, custom.Empty);
}

pub const SrfKind = enum { setof, table };

fn Rows(comptime T: type, comptime kind: SrfKind) type {
    return struct {
        const Self = @This();

        pub const pguana_srf = kind;
        pub const pguana_row = T;

        source: Source,

        const Source = union(enum) {
            slice: []const T,
            iter: Iter,
        };

        const Iter = struct {
            ctx: *anyopaque,
            next_fn: *const fn (*anyopaque) err.Error!?T,
            deinit_fn: ?*const fn (*anyopaque) void,
        };

        /// Keep the slice alive after the Zig handler returns. The wrapper
        /// encodes the rows afterward. Do not return a slice into the stack.
        pub fn fromSlice(items: []const T) Self {
            return .{ .source = .{ .slice = items } };
        }

        /// Return rows from an iterator state copied into the current memory
        /// context. The wrapper calls `state.next()` once per row during the
        /// call and calls `state.deinit()` afterward when defined. The state
        /// copy and any slices it returns must remain valid until the row is
        /// encoded; use `pguana.allocator` for scratch and `FnCall.allocator`
        /// or a query context for data that must outlive the call.
        pub fn iterate(state: anytype) err.Error!Self {
            const State = @TypeOf(state);
            const gpa = palloc.allocator;
            const copy = try gpa.create(State);
            copy.* = state;
            const Fn = struct {
                fn next(ctx: *anyopaque) err.Error!?T {
                    const s: *State = @ptrCast(@alignCast(ctx));
                    const result = s.next();
                    if (@typeInfo(@TypeOf(result)) == .error_union) return try result;
                    return result;
                }
                fn deinit(ctx: *anyopaque) void {
                    const s: *State = @ptrCast(@alignCast(ctx));
                    s.deinit();
                }
            };
            const has_deinit = @hasDecl(State, "deinit");
            return .{ .source = .{ .iter = .{
                .ctx = copy,
                .next_fn = Fn.next,
                .deinit_fn = if (has_deinit) Fn.deinit else null,
            } } };
        }

        /// Call the iterator state's `deinit` hook when present, and release
        /// the iterator. Safe to call more than once.
        pub fn deinit(self: *Self) void {
            switch (self.source) {
                .iter => |it| {
                    if (it.deinit_fn) |cleanup| cleanup(it.ctx);
                    self.source = .{ .slice = &.{} };
                },
                .slice => {},
            }
        }

        /// Return the next row, or null at the end. A row's fields are encoded
        /// before the following `next` call.
        pub fn next(self: *Self) err.Error!?T {
            switch (self.source) {
                .slice => |items| {
                    if (items.len == 0) return null;
                    self.source = .{ .slice = items[1..] };
                    return items[0];
                },
                .iter => |it| return it.next_fn(it.ctx),
            }
        }
    };
}

/// A function result of SQL `RETURNS SETOF T`.
pub fn SetOf(comptime T: type) type {
    return Rows(T, .setof);
}

/// A function result of SQL `RETURNS TABLE (...)`, with column names and types
/// from the fields of `Row`.
pub fn Table(comptime Row: type) type {
    return Rows(Row, .table);
}

pub fn isSrf(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .@"struct" => @hasDecl(T, "pguana_srf"),
        else => false,
    };
}

/// The text after `RETURNS` in a generated `CREATE FUNCTION`.
pub fn returnClauseWith(comptime T: type, comptime Registry: type) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        if (isSrf(T)) {
            const row_type = T.pguana_row;
            if (T.pguana_srf == .setof) break :blk "SETOF " ++ sqlTypeWith(row_type, Registry);
            var out: []const u8 = "TABLE (";
            const info = @typeInfo(row_type).@"struct";
            for (info.field_names, info.field_types, 0..) |fname, ftype, i| {
                if (i > 0) out = out ++ ", ";
                out = out ++ sqlgen.quoteIdent(fname) ++ " " ++ sqlTypeWith(ftype, Registry);
            }
            break :blk out ++ ")";
        }
        break :blk sqlTypeWith(T, Registry);
    };
}

pub fn oidFor(comptime T: type) c.Oid {
    if (T == bool) return c.BOOLOID;
    if (T == i16) return c.INT2OID;
    if (T == i32) return c.INT4OID;
    if (T == i64) return c.INT8OID;
    if (T == f32) return c.FLOAT4OID;
    if (T == f64) return c.FLOAT8OID;
    if (T == []const u8 or T == []u8 or T == Text) return c.TEXTOID;
    if (T == Bytea) return c.BYTEAOID;
    if (T == Uuid) return c.UUIDOID;
    if (T == Date) return c.DATEOID;
    if (T == Time) return c.TIMEOID;
    if (T == TimeTz) return c.TIMETZOID;
    if (T == Timestamp) return c.TIMESTAMPOID;
    if (T == TimestampTz) return c.TIMESTAMPTZOID;
    if (T == Interval) return c.INTERVALOID;
    if (T == Oid) return c.OIDOID;
    if (T == Name) return c.NAMEOID;
    if (T == Char) return c.CHAROID;
    if (T == Json) return c.JSONOID;
    if (T == Jsonb) return c.JSONBOID;
    if (T == Numeric) return c.NUMERICOID;
    if (T == Lsn) return c.PG_LSNOID;
    if (T == Xid) return c.XIDOID;
    if (T == AnyElement or T == AnyArray) return 0;
    if (comptime isArrayView(T)) return shim.pguana_array_oid(oidFor(T.pguana_array_elem));
    const info = @typeInfo(T);
    if (info == .optional) return oidFor(info.optional.child);
    if (comptime isArrayType(T)) return shim.pguana_array_oid(oidFor(info.pointer.child));
    @compileError("pguana: no parameter OID for " ++ @typeName(T));
}

/// The SQL type OID for `T`, resolving manifest custom types by their SQL
/// name through the catalog.
pub fn oidForWith(comptime T: type, comptime Registry: type) err.Error!c.Oid {
    if (comptime Registry.has(T)) {
        const name = comptime Registry.sqlName(T);
        if (comptime Registry.desc(T).kind == .alias) {
            return guard.call(shim.pguana_type_oid, .{ name.ptr, @intCast(name.len) });
        }
        const oid = try guard.call(shim.pguana_extension_type_oid, .{
            extension_info.name.ptr,
            @intCast(extension_info.name.len),
            name.ptr,
            @intCast(name.len),
        });
        if (oid == 0) {
            return err.raiseFmt(
                .undefined_object,
                "custom type \"{s}\" is not found in this extension",
                .{name},
            );
        }
        return oid;
    }
    const info = @typeInfo(T);
    if (info == .optional) return oidForWith(info.optional.child, Registry);
    if (info == .pointer and info.pointer.size == .slice and info.pointer.child != u8) {
        const child = info.pointer.child;
        const elem = if (@typeInfo(child) == .optional)
            @typeInfo(child).optional.child
        else
            child;
        return shim.pguana_array_oid(try oidForWith(elem, Registry));
    }
    return oidFor(T);
}

fn needsOid(comptime T: type, comptime Registry: type) bool {
    if (comptime Registry.has(T)) return true;
    if (T == AnyElement or T == AnyArray) return true;
    if (comptime isArrayView(T)) return needsOid(T.pguana_array_elem, Registry);
    const info = @typeInfo(T);
    if (info == .optional) return needsOid(info.optional.child, Registry);
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .slice and p.child != u8) {
            const child = p.child;
            const elem = if (@typeInfo(child) == .optional)
                @typeInfo(child).optional.child
            else
                child;
            return needsOid(elem, Registry);
        }
    }
    return false;
}

pub fn decodeArgWith(
    comptime T: type,
    fcinfo: c.FunctionCallInfo,
    idx: c_int,
    comptime Registry: type,
) err.Error!T {
    if (T == FnCall) return .{ .raw = fcinfo };
    const info = @typeInfo(T);
    if (info == .optional) {
        if (shim.argIsNull(fcinfo, idx)) return null;
        const value = try decodeArgWith(info.optional.child, fcinfo, idx, Registry);
        return value;
    }
    if (shim.argIsNull(fcinfo, idx)) {
        return err.raiseFmt(.null_value_not_allowed, "argument {d} is NULL", .{idx + 1});
    }
    const oid: c.Oid = if (comptime needsOid(T, Registry))
        shim.pguana_fn_arg_type(fcinfo, idx)
    else
        0;
    if (comptime needsOid(T, Registry)) {
        if (oid == 0) {
            return err.raise(
                .internal_error,
                "cannot resolve the SQL type OID for an argument",
                .{},
            );
        }
        try checkOidWith(T, oid, Registry);
    }
    return decodeDatumWith(T, shim.argValue(fcinfo, idx), oid, Registry);
}

pub fn decodeArg(comptime T: type, fcinfo: c.FunctionCallInfo, idx: c_int) err.Error!T {
    return decodeArgWith(T, fcinfo, idx, custom.Empty);
}

fn textFamily(oid: c.Oid) bool {
    return oid == c.TEXTOID or
        oid == c.VARCHAROID or
        oid == c.BPCHAROID or
        oid == c.JSONOID;
}

fn textLike(comptime T: type) bool {
    return T == []const u8 or T == []u8 or T == Text;
}

fn oidsCompatible(a: c.Oid, b: c.Oid) bool {
    if (a == b) return true;
    return textFamily(a) and textFamily(b);
}

fn resolveBaseOid(oid: c.Oid) err.Error!c.Oid {
    return guard.call(shim.pguana_base_type, .{oid});
}

fn checkArrayElement(
    comptime T: type,
    actual_elem: c.Oid,
    comptime Registry: type,
) err.Error!void {
    const E = if (comptime isArrayView(T))
        T.pguana_array_elem
    else
        @typeInfo(T).pointer.child;
    const Elem = if (comptime @typeInfo(E) == .optional)
        @typeInfo(E).optional.child
    else
        E;
    if (comptime textLike(Elem)) {
        if (textFamily(actual_elem)) return;
        const base = try resolveBaseOid(actual_elem);
        if (textFamily(base)) return;
        return typeMismatch(Elem, actual_elem);
    }
    const expected = if (comptime Registry.has(Elem))
        try oidForWith(Elem, Registry)
    else
        oidFor(Elem);
    if (actual_elem == expected) return;
    const base = try resolveBaseOid(actual_elem);
    if (base == expected) return;
    return typeMismatch(Elem, actual_elem);
}

/// Verify that an actual SQL type OID can be read as `T`. Text accepts the
/// text family and domains over it; arrays check their element type; custom
/// manifest types resolve in the extension's own schema.
pub fn checkOidWith(
    comptime T: type,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!void {
    if (oid == 0) return;
    if (@typeInfo(T) == .optional) {
        return checkOidWith(@typeInfo(T).optional.child, oid, Registry);
    }
    if (T == AnyElement or T == FnCall or T == void) return;
    if (T == AnyArray) {
        if (shim.pguana_array_element_type(oid) != 0) return;
        return typeMismatch(T, oid);
    }
    if (comptime textLike(T)) {
        if (textFamily(oid)) return;
        const base = try resolveBaseOid(oid);
        if (textFamily(base)) return;
        return typeMismatch(T, oid);
    }
    if (comptime Registry.has(T)) {
        const expected = try oidForWith(T, Registry);
        if (oid == expected) return;
        const base = try resolveBaseOid(oid);
        if (base == expected) return;
        return typeMismatch(T, oid);
    }
    if (comptime isArrayView(T) or isArrayType(T)) {
        const actual_elem = shim.pguana_array_element_type(oid);
        if (actual_elem == 0) return typeMismatch(T, oid);
        return checkArrayElement(T, actual_elem, Registry);
    }
    if (oid == oidFor(T)) return;
    const base = try resolveBaseOid(oid);
    if (base == oidFor(T)) return;
    return typeMismatch(T, oid);
}

fn typeMismatch(comptime T: type, actual: c.Oid) err.Error {
    return err.raiseFmt(
        .datatype_mismatch,
        "SQL type OID {d} does not match Zig type {s}",
        .{ actual, @typeName(T) },
    );
}

fn needsGuardDecode(comptime T: type, comptime Registry: type) bool {
    if (comptime Registry.has(T)) return true;
    if (comptime isArrayType(T) or isArrayView(T)) return true;
    return T == AnyArray;
}

fn needsGuardEncode(comptime T: type, comptime Registry: type) bool {
    if (comptime Registry.has(T)) return true;
    if (comptime isArrayType(T)) return true;
    return false;
}

fn textBytes(d: c.Datum) err.Error![]const u8 {
    var ptr: [*]const u8 = undefined;
    const len = shim.pguana_text_bytes_inline(d, &ptr);
    if (len >= 0) return ptr[0..@intCast(len)];
    const Thunk = struct {
        fn run(datum: c.Datum) err.Error![]const u8 {
            var p: [*]const u8 = undefined;
            const n = shim.pguana_text_bytes(datum, &p);
            return p[0..@intCast(n)];
        }
    };
    return guard.callCatch(Thunk.run, .{d});
}

/// Decode a column value with NULL and SQL type checks. `?T` returns null for
/// a NULL column; a bare `T` raises `null_value_not_allowed`.
pub fn decodeChecked(
    comptime T: type,
    datum: c.Datum,
    isnull: bool,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!T {
    const info = @typeInfo(T);
    if (info == .optional) {
        if (isnull) return null;
        const Child = info.optional.child;
        try checkOidWith(Child, oid, Registry);
        const value = try decodeDatumWith(Child, datum, oid, Registry);
        return value;
    }
    if (isnull) {
        return err.raise(.null_value_not_allowed, "column is NULL", .{});
    }
    try checkOidWith(T, oid, Registry);
    return decodeDatumWith(T, datum, oid, Registry);
}

pub fn decodeDatumWith(
    comptime T: type,
    d: c.Datum,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!T {
    if (comptime needsGuardDecode(T, Registry)) {
        const Thunk = struct {
            fn run(datum: c.Datum, typoid: c.Oid) err.Error!T {
                return decodeDatumInner(T, datum, typoid, Registry);
            }
        };
        return guard.callCatch(Thunk.run, .{ d, oid });
    }
    return decodeDatumInner(T, d, oid, Registry);
}

fn decodeDatumInner(
    comptime T: type,
    d: c.Datum,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!T {
    if (comptime isArrayView(T)) return .{ .datum = shim.pguana_array_detoast(d) };
    if (T == AnyElement) return .{ .datum = d, .oid = oid };
    if (T == AnyArray) {
        return .{ .datum = shim.pguana_array_detoast(d), .array_oid = oid };
    }
    if (T == bool) return c.DatumGetBool(d);
    if (T == i16) return c.DatumGetInt16(d);
    if (T == i32) return c.DatumGetInt32(d);
    if (T == i64) return c.DatumGetInt64(d);
    if (T == f32) return c.DatumGetFloat4(d);
    if (T == f64) return c.DatumGetFloat8(d);
    if (T == Uuid) {
        var bytes: [16]u8 = undefined;
        shim.pguana_uuid_get(d, &bytes);
        return .{ .bytes = bytes };
    }
    if (T == Date) return .{ .days = c.DatumGetInt32(d) };
    if (T == Time) return .{ .micros = c.DatumGetInt64(d) };
    if (T == TimeTz) {
        var time: i64 = undefined;
        var zone: i32 = undefined;
        shim.pguana_timetz_get(d, &time, &zone);
        return .{ .time = time, .zone = zone };
    }
    if (T == Timestamp) return .{ .micros = c.DatumGetInt64(d) };
    if (T == TimestampTz) return .{ .micros = c.DatumGetInt64(d) };
    if (T == Interval) {
        var time: i64 = undefined;
        var day: i32 = undefined;
        var month: i32 = undefined;
        shim.pguana_interval_get(d, &time, &day, &month);
        return .{ .time = time, .day = day, .month = month };
    }
    if (T == Oid) return .{ .value = c.DatumGetObjectId(d) };
    if (T == Name) {
        var data: [name_data_len]u8 = undefined;
        shim.pguana_name_get(d, &data);
        return .{ .data = data };
    }
    if (T == Char) return .{ .value = @bitCast(c.DatumGetChar(d)) };
    if (T == Json or T == Jsonb or T == Numeric) return .{ .datum = d };
    if (T == Lsn) return .{ .value = shim.pguana_lsn_get(d) };
    if (T == Xid) return .{ .value = shim.pguana_xid_get(d) };
    if (T == []const u8 or T == []u8) {
        const slice = try textBytes(d);
        if (T == []u8) {
            const copy = try palloc.allocator.alloc(u8, slice.len);
            @memcpy(copy, slice);
            return copy;
        }
        return slice;
    }
    if (T == Text) return .{ .datum = d };
    if (T == Bytea) return .{ .datum = d };
    if (comptime isArrayType(T)) return decodeArrayWith(T, d, oid, Registry);
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => {
            if (comptime Registry.has(T)) return Registry.desc(T).decode(Registry, d, oid);
        },
        else => {},
    }
    @compileError("pguana: cannot decode " ++ @typeName(T) ++ " from a datum");
}

pub fn encodeDatumWith(
    comptime T: type,
    value: T,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!c.Datum {
    if (comptime needsGuardEncode(T, Registry)) {
        const Thunk = struct {
            fn run(val: T, typoid: c.Oid) err.Error!c.Datum {
                return encodeDatumInner(T, val, typoid, Registry);
            }
        };
        return guard.callCatch(Thunk.run, .{ value, oid });
    }
    return encodeDatumInner(T, value, oid, Registry);
}

fn encodeDatumInner(
    comptime T: type,
    value: T,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!c.Datum {
    if (comptime isArrayView(T)) return value.datum;
    if (T == AnyElement) {
        if (oid != 0 and !oidsCompatible(value.oid, oid)) {
            return err.raise(
                .datatype_mismatch,
                "anyelement value type does not match the resolved SQL type",
                .{},
            );
        }
        return value.datum;
    }
    if (T == AnyArray) {
        if (oid != 0 and value.array_oid != oid) {
            return err.raise(
                .datatype_mismatch,
                "anyarray value type does not match the resolved SQL type",
                .{},
            );
        }
        return value.datum;
    }
    if (T == bool) return c.BoolGetDatum(value);
    if (T == i16) return c.Int16GetDatum(value);
    if (T == i32) return c.Int32GetDatum(value);
    if (T == i64) return c.Int64GetDatum(value);
    if (T == f32) return c.Float4GetDatum(value);
    if (T == f64) return c.Float8GetDatum(value);
    if (T == Uuid) {
        const datum = shim.pguana_uuid_make(&value.bytes);
        if (datum == 0) return error.OutOfMemory;
        return datum;
    }
    if (T == Date) return c.Int32GetDatum(value.days);
    if (T == Time) return c.Int64GetDatum(value.micros);
    if (T == TimeTz) {
        const datum = shim.pguana_timetz_make(value.time, value.zone);
        if (datum == 0) return error.OutOfMemory;
        return datum;
    }
    if (T == Timestamp) return c.Int64GetDatum(value.micros);
    if (T == TimestampTz) return c.Int64GetDatum(value.micros);
    if (T == Interval) {
        const datum = shim.pguana_interval_make(value.time, value.day, value.month);
        if (datum == 0) return error.OutOfMemory;
        return datum;
    }
    if (T == Oid) return c.ObjectIdGetDatum(value.value);
    if (T == Name) {
        const datum = shim.pguana_name_make(&value.data);
        if (datum == 0) return error.OutOfMemory;
        return datum;
    }
    if (T == Char) return c.CharGetDatum(@bitCast(value.value));
    if (T == Json or T == Jsonb or T == Numeric) return value.datum;
    if (T == Lsn) return shim.pguana_lsn_make(value.value);
    if (T == Xid) return shim.pguana_xid_make(value.value);
    if (T == []const u8 or T == []u8) {
        const ptr: [*]const u8 = if (value.len == 0) "" else value.ptr;
        const datum = shim.pguana_make_text(ptr, @intCast(value.len));
        if (datum == 0) return error.OutOfMemory;
        return datum;
    }
    if (T == Text) return value.datum;
    if (T == Bytea) return value.datum;
    if (comptime isArrayType(T)) return encodeArrayWith(T, value, oid, Registry);
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => {
            if (@hasDecl(T, "pguanaToDatum")) return value.pguanaToDatum();
            if (comptime Registry.has(T)) return Registry.desc(T).encode(Registry, value, oid);
        },
        else => {},
    }
    @compileError("pguana: cannot encode " ++ @typeName(T) ++ " as a datum");
}

pub fn encodeDatum(comptime T: type, value: T) err.Error!c.Datum {
    return encodeDatumWith(T, value, 0, custom.Empty);
}

fn decodeArrayWith(
    comptime T: type,
    d: c.Datum,
    array_oid: c.Oid,
    comptime Registry: type,
) err.Error!T {
    const E = @typeInfo(T).pointer.child;
    const optional_elem = @typeInfo(E) == .optional;
    const Elem = if (optional_elem) @typeInfo(E).optional.child else E;
    const actual_elm_oid = if (array_oid != 0)
        shim.pguana_array_element_type(array_oid)
    else
        0;
    const elm_oid = if (actual_elm_oid != 0)
        actual_elm_oid
    else if (comptime Registry.has(Elem))
        try oidForWith(Elem, Registry)
    else
        oidFor(Elem);
    var elems: [*]const c.Datum = undefined;
    var nulls: [*]const bool = undefined;
    var nelems: c_int = 0;
    shim.pguana_array_split(d, elm_oid, &elems, &nulls, &nelems);
    const n: usize = @intCast(nelems);
    const out = try palloc.allocator.alloc(E, n);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (optional_elem) {
            if (nulls[i]) {
                out[i] = null;
            } else {
                out[i] = try decodeDatumInner(Elem, elems[i], elm_oid, Registry);
            }
        } else {
            if (nulls[i]) {
                return err.raise(.null_value_not_allowed, "array element is NULL", .{});
            }
            out[i] = try decodeDatumInner(E, elems[i], elm_oid, Registry);
        }
    }
    return out;
}

fn encodeArrayWith(
    comptime T: type,
    items: T,
    array_oid: c.Oid,
    comptime Registry: type,
) err.Error!c.Datum {
    const E = @typeInfo(T).pointer.child;
    const optional_elem = @typeInfo(E) == .optional;
    const Elem = if (optional_elem) @typeInfo(E).optional.child else E;
    const elm_oid = if (comptime Registry.has(Elem))
        if (array_oid != 0)
            shim.pguana_array_element_type(array_oid)
        else
            try oidForWith(Elem, Registry)
    else
        oidFor(Elem);
    const n = items.len;
    const gpa = palloc.allocator;
    const datums = try gpa.alloc(c.Datum, n);
    defer gpa.free(datums);
    const nulls = try gpa.alloc(bool, n);
    defer gpa.free(nulls);
    for (items, 0..) |item, i| {
        if (optional_elem) {
            if (item) |v| {
                datums[i] = try encodeDatumInner(Elem, v, elm_oid, Registry);
                nulls[i] = false;
            } else {
                datums[i] = 0;
                nulls[i] = true;
            }
        } else {
            datums[i] = try encodeDatumInner(E, item, elm_oid, Registry);
            nulls[i] = false;
        }
    }
    const elems_ptr: ?[*]const c.Datum = if (n == 0) null else datums.ptr;
    const nulls_ptr: ?[*]const bool = if (n == 0) null else nulls.ptr;
    return shim.pguana_array_make(elems_ptr, nulls_ptr, @intCast(n), elm_oid);
}

pub const MaybeDatum = struct { d: c.Datum, isnull: bool };

pub fn encodeMaybeWith(
    comptime T: type,
    value: T,
    oid: c.Oid,
    comptime Registry: type,
) err.Error!MaybeDatum {
    if (T == void) return .{ .d = 0, .isnull = true };
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| {
            const d = try encodeDatumWith(info.optional.child, v, oid, Registry);
            return .{ .d = d, .isnull = false };
        }
        return .{ .d = 0, .isnull = true };
    }
    return .{ .d = try encodeDatumWith(T, value, oid, Registry), .isnull = false };
}

fn pureScalar(comptime T: type) bool {
    if (@typeInfo(T) == .optional) return pureScalar(@typeInfo(T).optional.child);
    return T == bool or T == i16 or T == i32 or T == i64 or T == f32 or T == f64 or
        T == Date or T == Time or T == Timestamp or T == TimestampTz or
        T == Oid or T == Char or T == Lsn or T == Xid;
}

fn srfNeedsScratch(kind: anytype, comptime Row: type, comptime expands: bool) bool {
    if (comptime kind == .table or expands) {
        inline for (@typeInfo(Row).@"struct".field_types) |ftype| {
            if (!pureScalar(ftype)) return true;
        }
        return false;
    }
    return !pureScalar(Row);
}

fn encodeSrfWith(
    comptime T: type,
    fcinfo: c.FunctionCallInfo,
    value: T,
    comptime Registry: type,
) err.Error!c.Datum {
    const kind = T.pguana_srf;
    const row_type = T.pguana_row;
    var store: ?*anyopaque = null;
    var desc: ?*anyopaque = null;
    try guard.call(shim.pguana_srf_begin, .{ fcinfo, &store, &desc });
    const store_p = store orelse
        return err.raise(.internal_error, "materialize mode is not available here", .{});
    const desc_p = desc orelse return err.raise(
        .internal_error,
        "no result descriptor for the set-returning function",
        .{},
    );
    const expands_composite = comptime kind == .setof and Registry.has(row_type) and
        Registry.desc(row_type).kind == .composite;
    const ncols: usize = if (kind == .table or expands_composite)
        @typeInfo(row_type).@"struct".field_names.len
    else
        1;
    if (@as(usize, @intCast(shim.pguana_srf_ncols(desc_p))) != ncols) {
        return err.raise(
            .internal_error,
            "result row shape does not match the SQL definition",
            .{},
        );
    }
    var col_oids: [ncols]c.Oid = undefined;
    for (0..ncols) |i| {
        col_oids[i] = shim.pguana_srf_column_type(desc_p, @intCast(i));
    }
    const needs_scratch = comptime srfNeedsScratch(kind, row_type, expands_composite);
    const previous: palloc.MemoryContext = .current();
    const scratch: ?palloc.MemoryContext = if (needs_scratch)
        try .init("pguana srf row", .{})
    else
        null;
    defer if (scratch) |ctx| ctx.deinit();
    var rows = value;
    defer rows.deinit();
    while (try rows.next()) |row| {
        if (needs_scratch) _ = scratch.?.switchTo();
        defer if (needs_scratch) {
            _ = previous.switchTo();
            scratch.?.reset();
        };
        var datums: [ncols]c.Datum = undefined;
        var nulls: [ncols]bool = undefined;
        if (kind == .table or expands_composite) {
            const info = @typeInfo(row_type).@"struct";
            inline for (info.field_names, info.field_types, 0..) |fname, ftype, i| {
                const encoded = try encodeMaybeWith(
                    ftype,
                    @field(row, fname),
                    col_oids[i],
                    Registry,
                );
                datums[i] = encoded.d;
                nulls[i] = encoded.isnull;
            }
        } else {
            const encoded = try encodeMaybeWith(row_type, row, col_oids[0], Registry);
            datums[0] = encoded.d;
            nulls[0] = encoded.isnull;
        }
        try guard.call(shim.pguana_srf_put, .{
            store_p,
            desc_p,
            datums[0..],
            nulls[0..],
        });
    }
    return 0;
}
pub fn encodeReturnWith(
    comptime T: type,
    fcinfo: c.FunctionCallInfo,
    value: T,
    comptime Registry: type,
) err.Error!c.Datum {
    if (T == void) return 0;
    if (comptime isSrf(T)) return encodeSrfWith(T, fcinfo, value, Registry);
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| return encodeReturnWith(info.optional.child, fcinfo, v, Registry);
        shim.setIsNull(fcinfo, true);
        return 0;
    }
    if (comptime needsOid(T, Registry)) {
        const oid = shim.pguana_fn_ret_type(fcinfo);
        if (oid == 0) {
            return err.raise(.internal_error, "cannot resolve the SQL return type OID", .{});
        }
        return encodeDatumWith(T, value, oid, Registry);
    }
    return encodeDatumWith(T, value, 0, Registry);
}

/// Encode a bind parameter. The second value is the SPI null marker: 1 for
/// NULL, 0 otherwise.
pub fn encodeParam(comptime T: type, value: T) err.Error!struct { c.Datum, u8 } {
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| {
            const d = try encodeDatum(info.optional.child, v);
            return .{ d, 0 };
        }
        return .{ 0, 1 };
    }
    return .{ try encodeDatum(T, value), 0 };
}

test "Lsn formats" {
    const lsn: Lsn = .{ .value = 0x16b3748 };
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0/16B3748", lsn.format(&buf));
}
