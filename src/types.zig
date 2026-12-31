//! Type mapping between Zig types and PostgreSQL types: SQL type names,
//! SQLSTATE-free argument decoding, and result encoding.

const std = @import("std");

const raw = @import("pguana_raw");

const err = @import("err.zig");
const shim = @import("shim.zig");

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

    pub fn collation(self: FnCall) raw.Oid {
        return self.raw[0].fncollation;
    }
};

pub fn sqlType(comptime T: type) []const u8 {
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
    if (info == .optional) return sqlType(info.optional.child);
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .slice and p.child == u8) return "text";
    }
    @compileError("pguana: no SQL type for " ++ @typeName(T));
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
        const message = std.mem.print(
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
    @compileError("pguana: cannot encode " ++ @typeName(T) ++ " as a datum");
}

pub fn encodeReturn(comptime T: type, fcinfo: raw.FunctionCallInfo, value: T) err.Error!raw.Datum {
    if (T == void) return 0;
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
