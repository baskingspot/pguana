//! Type mapping between Zig types and PostgreSQL types: SQL type names,
//! SQLSTATE-free argument decoding, and result encoding.

const std = @import("std");
const mem = std.mem;

const raw = @import("pguana_raw");

const custom = @import("custom.zig");
const err = @import("err.zig");
const palloc = @import("mem.zig");
const shim = @import("shim.zig");
const sqlgen = @import("sqlgen.zig");

/// A text datum borrowed from PostgreSQL. Zero-copy in and out.
pub const Text = struct {
    datum: raw.Datum,

    pub fn bytes(self: Text) []const u8 {
        var ptr: [*]const u8 = undefined;
        const len = shim.pguana_text_bytes(self.datum, &ptr);
        return ptr[0..@intCast(len)];
    }
};

/// A bytea datum borrowed from PostgreSQL. Zero-copy in and out.
pub const Bytea = struct {
    datum: raw.Datum,

    pub fn bytes(self: Bytea) []const u8 {
        var ptr: [*]const u8 = undefined;
        const len = shim.pguana_bytea_bytes(self.datum, &ptr);
        return ptr[0..@intCast(len)];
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

/// PostgreSQL `oid`, distinct from `u32` in signatures.
pub const Oid = struct {
    value: u32,

    pub const pguana_sql_name = "oid";
};

/// PostgreSQL `name`: up to 63 bytes plus a NUL terminator.
pub const name_data_len = 64;

pub const Name = struct {
    data: [name_data_len]u8,

    pub const pguana_sql_name = "name";

    pub fn bytes(self: Name) []const u8 {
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
// ziglint-ignore: Z005 -- the public API name is pguana.Array, see docs/slop/api.md
pub fn Array(comptime T: type) type {
    if (comptime @typeInfo(T) == .optional) {
        @compileError("pguana: Array(T) element type must not be optional; use []const ?T");
    }
    return struct {
        const Self = @This();

        pub const pguana_array_elem = T;

        datum: raw.Datum,

        pub fn len(self: Self) usize {
            return @intCast(shim.pguana_array_len(self.datum));
        }

        pub fn isEmpty(self: Self) bool {
            return self.len() == 0;
        }

        pub fn get(self: Self, i: usize) err.Error!?T {
            var value: raw.Datum = 0;
            var isnull: bool = true;
            if (!shim.pguana_array_get(self.datum, @intCast(i), &value, &isnull)) {
                return null;
            }
            if (isnull) return null;
            return try decodeDatumWith(T, value, oidFor(T), custom.Empty);
        }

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
    datum: raw.Datum,
    oid: raw.Oid,

    pub const pguana_sql_name = "anyelement";

    pub fn get(self: AnyElement, comptime T: type) err.Error!T {
        return decodeDatumWith(T, self.datum, self.oid, custom.Empty);
    }

    pub fn from(comptime T: type, value: T) err.Error!AnyElement {
        const oid = oidFor(T);
        return .{
            .datum = try encodeDatumWith(T, value, oid, custom.Empty),
            .oid = oid,
        };
    }

    pub fn typeOid(self: AnyElement) raw.Oid {
        return self.oid;
    }
};

/// A borrowed `anyarray` datum. `.getAny(i)` reads one element as an
/// `AnyElement`; `.as(T)` checks the element type and returns a typed
/// `pguana.Array(T)` view.
pub const AnyArray = struct {
    datum: raw.Datum,
    array_oid: raw.Oid,

    pub const pguana_sql_name = "anyarray";

    pub fn len(self: AnyArray) usize {
        return @intCast(shim.pguana_array_len(self.datum));
    }

    pub fn isEmpty(self: AnyArray) bool {
        return self.len() == 0;
    }

    pub fn elementOid(self: AnyArray) raw.Oid {
        return shim.pguana_array_element_type(self.array_oid);
    }

    pub fn getAny(self: AnyArray, i: usize) err.Error!?AnyElement {
        var value: raw.Datum = 0;
        var isnull: bool = true;
        if (!shim.pguana_array_get(self.datum, @intCast(i), &value, &isnull)) {
            return null;
        }
        if (isnull) return null;
        return .{ .datum = value, .oid = self.elementOid() };
    }

    pub fn as(self: AnyArray, comptime T: type) err.Error!Array(T) {
        const want = oidFor(T);
        if (shim.pguana_array_element_type(self.array_oid) != want) {
            return err.raise(
                .datatype_mismatch,
                "anyarray element type does not match the requested array",
                .{},
            );
        }
        return .{ .datum = self.datum };
    }

    pub fn get(self: AnyArray, comptime T: type, i: usize) err.Error!?T {
        const view = try self.as(T);
        return view.get(i);
    }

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

        datum: raw.Datum,

        pub const pguana_sql_name = sql_name;

        pub fn bytes(self: Self) []const u8 {
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_type_output_text(self.datum, @intCast(oid_const), &ptr);
            return ptr[0..@intCast(len)];
        }
    };
}

/// PostgreSQL `json` as a borrowed datum view; `.bytes()` returns the text.
pub const Json = DatumView(raw.JSONOID, "json");
/// PostgreSQL `jsonb` as a borrowed datum view; `.bytes()` returns canonical text.
pub const Jsonb = DatumView(raw.JSONBOID, "jsonb");
/// PostgreSQL `numeric` as a borrowed datum view; `.bytes()` returns decimal text.
pub const Numeric = DatumView(raw.NUMERICOID, "numeric");

/// An injected parameter holding the raw function-call info.
pub const FnCall = struct {
    raw: raw.FunctionCallInfo,

    pub fn pguanaInject(fcinfo: raw.FunctionCallInfo) FnCall {
        return .{ .raw = fcinfo };
    }

    pub fn collation(self: FnCall) raw.Oid {
        return self.raw[0].fncollation;
    }
};

/// True when `T` is supplied by the wrapper rather than decoded from a SQL
/// argument. A type opts in with `pub fn pguana_injected(fcinfo) T`.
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
            if (comptime Registry.has(T)) return Registry.sqlName(T);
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
    if (T == []const u8) return "text";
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
        };

        pub fn fromSlice(items: []const T) Self {
            return .{ .source = .{ .slice = items } };
        }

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
            };
            return .{ .source = .{ .iter = .{ .ctx = copy, .next_fn = Fn.next } } };
        }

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

pub fn returnClause(comptime T: type) []const u8 {
    return returnClauseWith(T, custom.Empty);
}

pub fn oidFor(comptime T: type) raw.Oid {
    if (T == bool) return @intCast(raw.BOOLOID);
    if (T == i16) return @intCast(raw.INT2OID);
    if (T == i32) return @intCast(raw.INT4OID);
    if (T == i64) return @intCast(raw.INT8OID);
    if (T == f32) return @intCast(raw.FLOAT4OID);
    if (T == f64) return @intCast(raw.FLOAT8OID);
    if (T == []const u8 or T == Text) return @intCast(raw.TEXTOID);
    if (T == Bytea) return @intCast(raw.BYTEAOID);
    if (T == Uuid) return @intCast(raw.UUIDOID);
    if (T == Date) return @intCast(raw.DATEOID);
    if (T == Time) return @intCast(raw.TIMEOID);
    if (T == TimeTz) return @intCast(raw.TIMETZOID);
    if (T == Timestamp) return @intCast(raw.TIMESTAMPOID);
    if (T == TimestampTz) return @intCast(raw.TIMESTAMPTZOID);
    if (T == Interval) return @intCast(raw.INTERVALOID);
    if (T == Oid) return @intCast(raw.OIDOID);
    if (T == Name) return @intCast(raw.NAMEOID);
    if (T == Char) return @intCast(raw.CHAROID);
    if (T == Json) return @intCast(raw.JSONOID);
    if (T == Jsonb) return @intCast(raw.JSONBOID);
    if (T == Numeric) return @intCast(raw.NUMERICOID);
    if (T == AnyElement or T == AnyArray) return 0;
    if (comptime isArrayView(T)) return shim.pguana_array_oid(oidFor(T.pguana_array_elem));
    const info = @typeInfo(T);
    if (info == .optional) return oidFor(info.optional.child);
    if (comptime isArrayType(T)) return shim.pguana_array_oid(oidFor(info.pointer.child));
    @compileError("pguana: no parameter OID for " ++ @typeName(T));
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
    fcinfo: raw.FunctionCallInfo,
    idx: c_int,
    comptime Registry: type,
) err.Error!T {
    if (T == FnCall) return .{ .raw = fcinfo };
    const info = @typeInfo(T);
    if (info == .optional) {
        if (shim.pguana_arg_isnull(fcinfo, idx)) return null;
        return decodeArgWith(info.optional.child, fcinfo, idx, Registry);
    }
    if (shim.pguana_arg_isnull(fcinfo, idx)) {
        var buf: [64]u8 = undefined;
        const message = mem.print(
            &buf,
            "argument {d} is NULL",
            .{idx + 1},
        ) catch "argument is NULL";
        return err.raise(.invalid_parameter_value, message, .{});
    }
    const oid: raw.Oid = if (comptime needsOid(T, Registry))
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
    }
    return decodeDatumWith(T, shim.pguana_arg_value(fcinfo, idx), oid, Registry);
}

pub fn decodeArg(comptime T: type, fcinfo: raw.FunctionCallInfo, idx: c_int) err.Error!T {
    return decodeArgWith(T, fcinfo, idx, custom.Empty);
}

pub fn decodeDatumWith(
    comptime T: type,
    d: raw.Datum,
    oid: raw.Oid,
    comptime Registry: type,
) err.Error!T {
    if (comptime isArrayView(T)) return .{ .datum = d };
    if (T == AnyElement) return .{ .datum = d, .oid = oid };
    if (T == AnyArray) return .{ .datum = d, .array_oid = oid };
    if (T == bool) return raw.DatumGetBool(d);
    if (T == i16) return raw.DatumGetInt16(d);
    if (T == i32) return raw.DatumGetInt32(d);
    if (T == i64) return raw.DatumGetInt64(d);
    if (T == f32) return raw.DatumGetFloat4(d);
    if (T == f64) return raw.DatumGetFloat8(d);
    if (T == Uuid) {
        var bytes: [16]u8 = undefined;
        shim.pguana_uuid_get(d, &bytes);
        return .{ .bytes = bytes };
    }
    if (T == Date) return .{ .days = raw.DatumGetInt32(d) };
    if (T == Time) return .{ .micros = raw.DatumGetInt64(d) };
    if (T == TimeTz) {
        var time: i64 = undefined;
        var zone: i32 = undefined;
        shim.pguana_timetz_get(d, &time, &zone);
        return .{ .time = time, .zone = zone };
    }
    if (T == Timestamp) return .{ .micros = raw.DatumGetInt64(d) };
    if (T == TimestampTz) return .{ .micros = raw.DatumGetInt64(d) };
    if (T == Interval) {
        var time: i64 = undefined;
        var day: i32 = undefined;
        var month: i32 = undefined;
        shim.pguana_interval_get(d, &time, &day, &month);
        return .{ .time = time, .day = day, .month = month };
    }
    if (T == Oid) return .{ .value = @intCast(raw.DatumGetObjectId(d)) };
    if (T == Name) {
        var data: [name_data_len]u8 = undefined;
        shim.pguana_name_get(d, &data);
        return .{ .data = data };
    }
    if (T == Char) return .{ .value = @bitCast(raw.DatumGetChar(d)) };
    if (T == Json or T == Jsonb or T == Numeric) return .{ .datum = d };
    if (T == []const u8) {
        var ptr: [*]const u8 = undefined;
        const len = shim.pguana_text_bytes(d, &ptr);
        return ptr[0..@intCast(len)];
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

pub fn decodeDatum(comptime T: type, d: raw.Datum) err.Error!T {
    return decodeDatumWith(T, d, 0, custom.Empty);
}

pub fn encodeDatumWith(
    comptime T: type,
    value: T,
    oid: raw.Oid,
    comptime Registry: type,
) err.Error!raw.Datum {
    if (comptime isArrayView(T)) return value.datum;
    if (T == AnyElement or T == AnyArray) return value.datum;
    if (T == bool) return raw.BoolGetDatum(value);
    if (T == i16) return raw.Int16GetDatum(value);
    if (T == i32) return raw.Int32GetDatum(value);
    if (T == i64) return raw.Int64GetDatum(value);
    if (T == f32) return raw.Float4GetDatum(value);
    if (T == f64) return raw.Float8GetDatum(value);
    if (T == Uuid) return shim.pguana_uuid_make(&value.bytes);
    if (T == Date) return raw.Int32GetDatum(value.days);
    if (T == Time) return raw.Int64GetDatum(value.micros);
    if (T == TimeTz) return shim.pguana_timetz_make(value.time, value.zone);
    if (T == Timestamp) return raw.Int64GetDatum(value.micros);
    if (T == TimestampTz) return raw.Int64GetDatum(value.micros);
    if (T == Interval) return shim.pguana_interval_make(value.time, value.day, value.month);
    if (T == Oid) return raw.ObjectIdGetDatum(@intCast(value.value));
    if (T == Name) return shim.pguana_name_make(&value.data);
    if (T == Char) return raw.CharGetDatum(@bitCast(value.value));
    if (T == Json or T == Jsonb or T == Numeric) return value.datum;
    if (T == []const u8) {
        const ptr: [*]const u8 = if (value.len == 0) "" else value.ptr;
        return shim.pguana_make_text(ptr, @intCast(value.len));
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

pub fn encodeDatum(comptime T: type, value: T) err.Error!raw.Datum {
    return encodeDatumWith(T, value, 0, custom.Empty);
}

fn decodeArrayWith(
    comptime T: type,
    d: raw.Datum,
    array_oid: raw.Oid,
    comptime Registry: type,
) err.Error!T {
    const E = @typeInfo(T).pointer.child;
    const optional_elem = comptime @typeInfo(E) == .optional;
    const Elem = if (optional_elem) @typeInfo(E).optional.child else E;
    const elm_oid = if (comptime Registry.has(Elem))
        shim.pguana_array_element_type(array_oid)
    else
        oidFor(Elem);
    var elems: [*]const raw.Datum = undefined;
    var nulls: [*]const bool = undefined;
    var nelems: c_int = 0;
    shim.pguana_array_split(d, elm_oid, &elems, &nulls, &nelems);
    const n: usize = @intCast(nelems);
    const out = try palloc.allocator.alloc(E, n);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (comptime optional_elem) {
            if (nulls[i]) {
                out[i] = null;
            } else {
                out[i] = try decodeDatumWith(Elem, elems[i], elm_oid, Registry);
            }
        } else {
            if (nulls[i]) {
                return err.raise(.invalid_parameter_value, "array element is NULL", .{});
            }
            out[i] = try decodeDatumWith(E, elems[i], elm_oid, Registry);
        }
    }
    return out;
}

fn encodeArrayWith(
    comptime T: type,
    items: T,
    array_oid: raw.Oid,
    comptime Registry: type,
) err.Error!raw.Datum {
    const E = @typeInfo(T).pointer.child;
    const optional_elem = comptime @typeInfo(E) == .optional;
    const Elem = if (optional_elem) @typeInfo(E).optional.child else E;
    const elm_oid = if (comptime Registry.has(Elem))
        shim.pguana_array_element_type(array_oid)
    else
        oidFor(Elem);
    const n = items.len;
    const gpa = palloc.allocator;
    const datums = try gpa.alloc(raw.Datum, n);
    const nulls = try gpa.alloc(bool, n);
    for (items, 0..) |item, i| {
        if (comptime optional_elem) {
            if (item) |v| {
                datums[i] = try encodeDatumWith(Elem, v, elm_oid, Registry);
                nulls[i] = false;
            } else {
                datums[i] = 0;
                nulls[i] = true;
            }
        } else {
            datums[i] = try encodeDatumWith(E, item, elm_oid, Registry);
            nulls[i] = false;
        }
    }
    const elems_ptr: ?[*]const raw.Datum = if (n == 0) null else datums.ptr;
    const nulls_ptr: ?[*]const bool = if (n == 0) null else nulls.ptr;
    return shim.pguana_array_make(elems_ptr, nulls_ptr, @intCast(n), elm_oid);
}

pub const MaybeDatum = struct { d: raw.Datum, isnull: bool };

pub fn encodeMaybeWith(
    comptime T: type,
    value: T,
    oid: raw.Oid,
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

pub fn encodeMaybe(comptime T: type, value: T) err.Error!MaybeDatum {
    return encodeMaybeWith(T, value, 0, custom.Empty);
}

fn encodeSrfWith(
    comptime T: type,
    fcinfo: raw.FunctionCallInfo,
    value: T,
    comptime Registry: type,
) err.Error!raw.Datum {
    const kind = T.pguana_srf;
    const row_type = T.pguana_row;
    var store: ?*anyopaque = null;
    var desc: ?*anyopaque = null;
    shim.pguana_srf_begin(fcinfo, &store, &desc);
    const store_p = store orelse
        return err.raise(.internal_error, "materialize mode is not available here", .{});
    const desc_p = desc orelse return err.raise(
        .internal_error,
        "no result descriptor for the set-returning function",
        .{},
    );
    const ncols: usize = if (comptime kind == .table)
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
    var rows = value;
    while (try rows.next()) |row| {
        var datums: [ncols]raw.Datum = undefined;
        var nulls: [ncols]bool = undefined;
        if (comptime kind == .table) {
            const info = @typeInfo(row_type).@"struct";
            inline for (info.field_names, info.field_types, 0..) |fname, ftype, i| {
                const col_oid = shim.pguana_srf_column_type(desc_p, @intCast(i));
                const encoded = try encodeMaybeWith(ftype, @field(row, fname), col_oid, Registry);
                datums[i] = encoded.d;
                nulls[i] = encoded.isnull;
            }
        } else {
            const col_oid = shim.pguana_srf_column_type(desc_p, 0);
            const encoded = try encodeMaybeWith(row_type, row, col_oid, Registry);
            datums[0] = encoded.d;
            nulls[0] = encoded.isnull;
        }
        shim.pguana_srf_put(store_p, desc_p, &datums, &nulls);
    }
    return 0;
}

pub fn encodeReturnWith(
    comptime T: type,
    fcinfo: raw.FunctionCallInfo,
    value: T,
    comptime Registry: type,
) err.Error!raw.Datum {
    if (T == void) return 0;
    if (comptime isSrf(T)) return encodeSrfWith(T, fcinfo, value, Registry);
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| return encodeReturnWith(info.optional.child, fcinfo, v, Registry);
        shim.pguana_set_isnull(fcinfo, true);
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

pub fn encodeReturn(comptime T: type, fcinfo: raw.FunctionCallInfo, value: T) err.Error!raw.Datum {
    return encodeReturnWith(T, fcinfo, value, custom.Empty);
}

/// Encode a bind parameter. The second value is the SPI null marker: 1 for
/// NULL, 0 otherwise.
pub fn encodeParam(comptime T: type, value: T) err.Error!struct { raw.Datum, u8 } {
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
