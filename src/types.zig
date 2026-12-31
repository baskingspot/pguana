//! Type mapping between Zig types and PostgreSQL types: SQL type names,
//! SQLSTATE-free argument decoding, and result encoding.

const std = @import("std");
const mem = std.mem;

const raw = @import("pguana_raw");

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

fn sqlTypeComptime(comptime T: type) []const u8 {
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => {
            if (@hasDecl(T, "pguana_sql_name")) return T.pguana_sql_name;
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
    if (info == .optional) return sqlTypeComptime(info.optional.child);
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .slice) {
            if (p.child == u8) return "text";
            return sqlTypeComptime(p.child) ++ "[]";
        }
    }
    @compileError("pguana: no SQL type for " ++ @typeName(T));
}

pub fn sqlType(comptime T: type) []const u8 {
    return comptime sqlTypeComptime(T);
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
            const copy = gpa.create(State) catch |e| return err.record(e);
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
pub fn returnClause(comptime T: type) []const u8 {
    return comptime blk: {
        @setEvalBranchQuota(100_000);
        if (isSrf(T)) {
            const row_type = T.pguana_row;
            if (T.pguana_srf == .setof) break :blk "SETOF " ++ sqlType(row_type);
            var out: []const u8 = "TABLE (";
            const info = @typeInfo(row_type).@"struct";
            for (info.field_names, info.field_types, 0..) |fname, ftype, i| {
                if (i > 0) out = out ++ ", ";
                out = out ++ sqlgen.quoteIdent(fname) ++ " " ++ sqlType(ftype);
            }
            break :blk out ++ ")";
        }
        break :blk sqlType(T);
    };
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
    const info = @typeInfo(T);
    if (info == .optional) return oidFor(info.optional.child);
    if (comptime isArrayType(T)) return shim.pguana_array_oid(oidFor(info.pointer.child));
    @compileError("pguana: no parameter OID for " ++ @typeName(T));
}

pub fn decodeArg(comptime T: type, fcinfo: raw.FunctionCallInfo, idx: c_int) err.Error!T {
    if (T == FnCall) return .{ .raw = fcinfo };
    const info = @typeInfo(T);
    if (info == .optional) {
        if (shim.pguana_arg_isnull(fcinfo, idx)) return null;
        return decodeArg(info.optional.child, fcinfo, idx);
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
    return decodeDatum(T, shim.pguana_arg_value(fcinfo, idx));
}

pub fn decodeDatum(comptime T: type, d: raw.Datum) err.Error!T {
    if (T == bool) return raw.DatumGetBool(d);
    if (T == i16) return raw.DatumGetInt16(d);
    if (T == i32) return raw.DatumGetInt32(d);
    if (T == i64) return raw.DatumGetInt64(d);
    if (T == f32) return raw.DatumGetFloat4(d);
    if (T == f64) return raw.DatumGetFloat8(d);
    if (T == []const u8) {
        var ptr: [*]const u8 = undefined;
        const len = shim.pguana_text_bytes(d, &ptr);
        return ptr[0..@intCast(len)];
    }
    if (T == Text) return .{ .datum = d };
    if (T == Bytea) return .{ .datum = d };
    if (comptime isArrayType(T)) return decodeArray(T, d);
    @compileError("pguana: cannot decode " ++ @typeName(T) ++ " from a datum");
}

pub fn encodeDatum(comptime T: type, value: T) err.Error!raw.Datum {
    if (T == bool) return raw.BoolGetDatum(value);
    if (T == i16) return raw.Int16GetDatum(value);
    if (T == i32) return raw.Int32GetDatum(value);
    if (T == i64) return raw.Int64GetDatum(value);
    if (T == f32) return raw.Float4GetDatum(value);
    if (T == f64) return raw.Float8GetDatum(value);
    if (T == []const u8) {
        const ptr: [*]const u8 = if (value.len == 0) "" else value.ptr;
        return shim.pguana_make_text(ptr, @intCast(value.len));
    }
    if (T == Text) return value.datum;
    if (T == Bytea) return value.datum;
    if (comptime isArrayType(T)) return encodeArray(T, value);
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => {
            if (@hasDecl(T, "pguanaToDatum")) return value.pguanaToDatum();
        },
        else => {},
    }
    @compileError("pguana: cannot encode " ++ @typeName(T) ++ " as a datum");
}

fn decodeArray(comptime T: type, d: raw.Datum) err.Error!T {
    const E = @typeInfo(T).pointer.child;
    const optional_elem = comptime @typeInfo(E) == .optional;
    const Elem = if (optional_elem) @typeInfo(E).optional.child else E;
    var elems: [*]const raw.Datum = undefined;
    var nulls: [*]const bool = undefined;
    var nelems: c_int = 0;
    shim.pguana_array_split(d, oidFor(Elem), &elems, &nulls, &nelems);
    const n: usize = @intCast(nelems);
    const gpa = palloc.allocator;
    const out = gpa.alloc(E, n) catch |e| return err.record(e);
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (comptime optional_elem) {
            if (nulls[i]) {
                out[i] = null;
            } else {
                out[i] = try decodeDatum(Elem, elems[i]);
            }
        } else {
            if (nulls[i]) {
                return err.raise(.invalid_parameter_value, "array element is NULL", .{});
            }
            out[i] = try decodeDatum(E, elems[i]);
        }
    }
    return out;
}

fn encodeArray(comptime T: type, items: T) err.Error!raw.Datum {
    const E = @typeInfo(T).pointer.child;
    const optional_elem = comptime @typeInfo(E) == .optional;
    const Elem = if (optional_elem) @typeInfo(E).optional.child else E;
    const n = items.len;
    var datums: []raw.Datum = &.{};
    var nulls: []bool = &.{};
    if (n > 0) {
        const gpa = palloc.allocator;
        datums = gpa.alloc(raw.Datum, n) catch |e| return err.record(e);
        nulls = gpa.alloc(bool, n) catch |e| return err.record(e);
    }
    for (items, 0..) |item, i| {
        if (comptime optional_elem) {
            if (item) |v| {
                datums[i] = try encodeDatum(Elem, v);
                nulls[i] = false;
            } else {
                datums[i] = 0;
                nulls[i] = true;
            }
        } else {
            datums[i] = try encodeDatum(E, item);
            nulls[i] = false;
        }
    }
    const elems_ptr: ?[*]const raw.Datum = if (n == 0) null else datums.ptr;
    const nulls_ptr: ?[*]const bool = if (n == 0) null else nulls.ptr;
    return shim.pguana_array_make(elems_ptr, nulls_ptr, @intCast(n), oidFor(Elem));
}

pub const MaybeDatum = struct { d: raw.Datum, isnull: bool };

pub fn encodeMaybe(comptime T: type, value: T) err.Error!MaybeDatum {
    if (T == void) return .{ .d = 0, .isnull = true };
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| {
            const d = try encodeDatum(info.optional.child, v);
            return .{ .d = d, .isnull = false };
        }
        return .{ .d = 0, .isnull = true };
    }
    return .{ .d = try encodeDatum(T, value), .isnull = false };
}

fn encodeSrf(comptime T: type, fcinfo: raw.FunctionCallInfo, value: T) err.Error!raw.Datum {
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
                const encoded = try encodeMaybe(ftype, @field(row, fname));
                datums[i] = encoded.d;
                nulls[i] = encoded.isnull;
            }
        } else {
            const encoded = try encodeMaybe(row_type, row);
            datums[0] = encoded.d;
            nulls[0] = encoded.isnull;
        }
        shim.pguana_srf_put(store_p, desc_p, &datums, &nulls);
    }
    return 0;
}

pub fn encodeReturn(comptime T: type, fcinfo: raw.FunctionCallInfo, value: T) err.Error!raw.Datum {
    if (T == void) return 0;
    if (comptime isSrf(T)) return encodeSrf(T, fcinfo, value);
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| return encodeReturn(info.optional.child, fcinfo, v);
        shim.pguana_set_isnull(fcinfo, true);
        return 0;
    }
    return encodeDatum(T, value);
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
