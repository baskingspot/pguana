//! Custom SQL types declared in the extension manifest: enums, composites,
//! base types with varlena storage, and aliases over existing SQL types.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");
const sqlgen = @import("sqlgen.zig");
const types = @import("types.zig");

pub const Kind = enum { @"enum", composite, base, alias };

/// The registry used when no custom types are declared.
pub const Empty = struct {
    pub fn has(comptime T: type) bool {
        _ = T;
        return false;
    }

    pub fn sqlName(comptime T: type) []const u8 {
        _ = T;
        @compileError("pguana: no custom types are declared");
    }

    // ziglint-ignore: Z005 -- Registry-style lookup returns a type
    pub fn desc(comptime T: type) type {
        _ = T;
        @compileError("pguana: no custom types are declared");
    }
};

/// Comptime lookup table from Zig type to its manifest type descriptor.
pub fn Registry(comptime table: anytype) type {
    const Table = @TypeOf(table);
    const info = @typeInfo(Table).@"struct";
    return struct {
        const names = info.field_names;

        pub fn indexOf(comptime ZigType: type) usize {
            inline for (names, 0..) |fname, i| {
                const Desc = @field(table, fname);
                if (Desc.ZigType == ZigType) return i;
            }
            return names.len;
        }

        pub fn has(comptime ZigType: type) bool {
            return comptime indexOf(ZigType) < names.len;
        }

        pub fn sqlName(comptime ZigType: type) []const u8 {
            const i = comptime indexOf(ZigType);
            if (i == names.len) {
                @compileError(
                    "pguana: type " ++ @typeName(ZigType) ++ " is not declared in .types",
                );
            }
            const Desc = @field(table, names[i]);
            return Desc.sqlName(names[i]);
        }

        // ziglint-ignore: Z005 -- Registry-style lookup returns a type
        pub fn desc(comptime ZigType: type) type {
            const i = comptime indexOf(ZigType);
            if (i == names.len) {
                @compileError(
                    "pguana: type " ++ @typeName(ZigType) ++ " is not declared in .types",
                );
            }
            return @field(table, names[i]);
        }
    };
}

fn hasSet(comptime options: anytype, comptime name: []const u8) bool {
    if (!@hasField(@TypeOf(options), name)) return false;
    return @TypeOf(@field(options, name)) != @TypeOf(null);
}

fn stringOption(comptime options: anytype, comptime name: []const u8) ?[]const u8 {
    if (!hasSet(options, name)) return null;
    return @field(options, name);
}

fn invokeUser(comptime f: anytype, args: anytype, comptime R: type) err.Error!R {
    const Thunk = struct {
        fn run(a: @TypeOf(args)) err.Error!R {
            const r = @call(.auto, f, a);
            if (@typeInfo(@TypeOf(r)) == .error_union) {
                return r catch |e| return err.record(e);
            }
            return r;
        }
    };
    return guard.callCatch(Thunk.run, .{args});
}

fn hexEncode(bytes: []const u8, allocator: Allocator) err.Error![]u8 {
    const out = try allocator.alloc(u8, bytes.len * 2);
    const digits = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = digits[b >> 4];
        out[i * 2 + 1] = digits[b & 0x0f];
    }
    return out;
}

fn hexDecode(text: []const u8, allocator: Allocator) err.Error![]u8 {
    if (text.len % 2 != 0) {
        return err.raise(.invalid_text_representation, "invalid hex input for base type", .{});
    }
    const out = try allocator.alloc(u8, text.len / 2);
    for (out, 0..) |*b, i| {
        const hi = hexVal(text[i * 2]) orelse
            return err.raise(.invalid_text_representation, "invalid hex input for base type", .{});
        const lo = hexVal(text[i * 2 + 1]) orelse
            return err.raise(.invalid_text_representation, "invalid hex input for base type", .{});
        b.* = (hi << 4) | lo;
    }
    return out;
}

fn hexVal(ch: u8) ?u8 {
    return switch (ch) {
        '0'...'9' => ch - '0',
        'a'...'f' => ch - 'a' + 10,
        'A'...'F' => ch - 'A' + 10,
        else => null,
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.enum, see docs/slop/api.md
pub fn enumType(comptime T: type, comptime options: anytype) type {
    if (@typeInfo(T) != .@"enum") {
        @compileError("pguana: pguana.enum requires an enum type, got " ++ @typeName(T));
    }
    const name_override = comptime stringOption(options, "name");
    return struct {
        pub const kind: Kind = .@"enum";
        pub const ZigType = T;

        pub fn sqlName(comptime key: []const u8) []const u8 {
            return name_override orelse key;
        }

        pub fn ddl(comptime key: []const u8, comptime RegistryType: type) []const u8 {
            _ = RegistryType;
            return comptime blk: {
                const name = sqlName(key);
                var out: []const u8 = "CREATE TYPE " ++ sqlgen.quoteIdent(name) ++ " AS ENUM (";
                const fields = @typeInfo(T).@"enum".field_names;
                for (fields, 0..) |f, i| {
                    if (i > 0) out = out ++ ", ";
                    out = out ++ sqlgen.quoteString(f);
                }
                break :blk out ++ ");\n\n";
            };
        }

        pub fn writeDdl(
            comptime key: []const u8,
            comptime RegistryType: type,
            writer: anytype,
        ) !void {
            try writer.writeAll(ddl(key, RegistryType));
        }

        pub fn decode(comptime RegistryType: type, d: c.Datum, oid: c.Oid) err.Error!T {
            _ = RegistryType;
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_type_output_text(d, oid, &ptr);
            const label = ptr[0..@intCast(len)];
            return std.meta.stringToEnum(T, label) orelse
                return err.raise(
                    .invalid_text_representation,
                    "enum value does not match a tag of the Zig enum",
                    .{},
                );
        }

        pub fn encode(comptime RegistryType: type, value: T, oid: c.Oid) err.Error!c.Datum {
            _ = RegistryType;
            const label = @tagName(value);
            const ptr: [*]const u8 = if (label.len == 0) "" else label.ptr;
            return shim.pguana_type_input_text(oid, ptr, @intCast(label.len));
        }
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.composite, see docs/slop/api.md
pub fn composite(comptime T: type, comptime options: anytype) type {
    const info = @typeInfo(T);
    if (info != .@"struct") {
        @compileError("pguana: pguana.composite requires a struct type, got " ++ @typeName(T));
    }
    if (info.@"struct".is_tuple) {
        @compileError("pguana: pguana.composite requires a struct with named fields");
    }
    if (info.@"struct".field_names.len == 0) {
        @compileError("pguana: pguana.composite requires at least one field");
    }
    const name_override = comptime stringOption(options, "name");
    return struct {
        pub const kind: Kind = .composite;
        pub const ZigType = T;

        pub fn sqlName(comptime key: []const u8) []const u8 {
            return name_override orelse key;
        }

        pub fn ddl(comptime key: []const u8, comptime RegistryType: type) []const u8 {
            return comptime blk: {
                const name = sqlName(key);
                var out: []const u8 = "CREATE TYPE " ++ sqlgen.quoteIdent(name) ++ " AS (";
                const sinfo = @typeInfo(T).@"struct";
                for (sinfo.field_names, sinfo.field_types, 0..) |fname, ftype, i| {
                    if (i > 0) out = out ++ ", ";
                    out = out ++ sqlgen.quoteIdent(fname) ++ " " ++
                        types.sqlTypeWith(ftype, RegistryType);
                }
                break :blk out ++ ");\n\n";
            };
        }

        pub fn writeDdl(
            comptime key: []const u8,
            comptime RegistryType: type,
            writer: anytype,
        ) !void {
            try writer.writeAll(ddl(key, RegistryType));
        }

        pub fn decode(comptime RegistryType: type, d: c.Datum, oid: c.Oid) err.Error!T {
            _ = oid;
            var values: [*]const c.Datum = undefined;
            var nulls: [*]const bool = undefined;
            var field_oids: [*]const c.Oid = undefined;
            var natts: c_int = 0;
            shim.pguana_composite_deform(d, &values, &nulls, &field_oids, &natts);
            const sinfo = @typeInfo(T).@"struct";
            if (@as(usize, @intCast(natts)) != sinfo.field_names.len) {
                return err.raise(
                    .datatype_mismatch,
                    "composite field count does not match the Zig struct",
                    .{},
                );
            }
            var out: T = undefined;
            inline for (sinfo.field_names, sinfo.field_types, 0..) |fname, ftype, i| {
                if (comptime @typeInfo(ftype) == .optional) {
                    const Child = @typeInfo(ftype).optional.child;
                    if (nulls[i]) {
                        @field(out, fname) = null;
                    } else {
                        try types.checkOidWith(Child, field_oids[i], RegistryType);
                        @field(out, fname) = try types.decodeDatumWith(
                            Child,
                            values[i],
                            field_oids[i],
                            RegistryType,
                        );
                    }
                } else {
                    if (nulls[i]) {
                        return err.raise(
                            .invalid_parameter_value,
                            "composite field is NULL",
                            .{},
                        );
                    }
                    try types.checkOidWith(ftype, field_oids[i], RegistryType);
                    @field(out, fname) = try types.decodeDatumWith(
                        ftype,
                        values[i],
                        field_oids[i],
                        RegistryType,
                    );
                }
            }
            return out;
        }

        pub fn encode(comptime RegistryType: type, value: T, oid: c.Oid) err.Error!c.Datum {
            if (oid == 0) {
                return err.raise(.internal_error, "cannot resolve the composite type OID", .{});
            }
            var field_oids: [*]const c.Oid = undefined;
            var natts: c_int = 0;
            shim.pguana_composite_field_types(oid, &field_oids, &natts);
            const sinfo = @typeInfo(T).@"struct";
            if (@as(usize, @intCast(natts)) != sinfo.field_names.len) {
                return err.raise(
                    .datatype_mismatch,
                    "composite field count does not match the SQL type",
                    .{},
                );
            }
            const n = sinfo.field_names.len;
            var values: [n]c.Datum = undefined;
            var nulls: [n]bool = undefined;
            inline for (sinfo.field_names, sinfo.field_types, 0..) |fname, ftype, i| {
                const encoded = try types.encodeMaybeWith(
                    ftype,
                    @field(value, fname),
                    field_oids[i],
                    RegistryType,
                );
                values[i] = encoded.d;
                nulls[i] = encoded.isnull;
            }
            return shim.pguana_composite_make(oid, values[0..].ptr, nulls[0..].ptr, @intCast(n));
        }
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.base, see docs/slop/api.md
pub fn base(comptime T: type, comptime options: anytype) type {
    if (!hasSet(options, "encode")) {
        @compileError("pguana: pguana.base requires .encode");
    }
    if (!hasSet(options, "decode")) {
        @compileError("pguana: pguana.base requires .decode");
    }
    const name_override = comptime stringOption(options, "name");
    return struct {
        const Self = @This();

        pub const kind: Kind = .base;
        pub const ZigType = T;

        pub fn sqlName(comptime key: []const u8) []const u8 {
            return name_override orelse key;
        }

        fn callEncode(value: T) err.Error![]const u8 {
            return invokeUser(@field(options, "encode"), .{ value, palloc.allocator }, []const u8);
        }

        fn callDecode(bytes: []const u8) err.Error!T {
            return invokeUser(@field(options, "decode"), .{bytes}, T);
        }

        fn callTextIn(text: []const u8) err.Error!T {
            if (comptime hasSet(options, "textIn")) {
                return invokeUser(@field(options, "textIn"), .{text}, T);
            }
            const payload = try hexDecode(text, palloc.allocator);
            return callDecode(payload);
        }

        fn callTextOut(value: T) err.Error![]const u8 {
            if (comptime hasSet(options, "textOut")) {
                return invokeUser(
                    @field(options, "textOut"),
                    .{ value, palloc.allocator },
                    []const u8,
                );
            }
            const payload = try callEncode(value);
            return hexEncode(payload, palloc.allocator);
        }

        fn ioDecl(
            comptime name: []const u8,
            comptime sym: []const u8,
            comptime arg: []const u8,
            comptime ret: []const u8,
        ) []const u8 {
            return "CREATE FUNCTION " ++ sqlgen.quoteIdent(name) ++
                "(" ++ arg ++ ") RETURNS " ++ ret ++ "\n" ++
                "LANGUAGE C IMMUTABLE STRICT\n" ++
                "AS 'MODULE_PATHNAME', " ++ sqlgen.quoteString(sym) ++ ";\n";
        }

        pub fn ddl(comptime key: []const u8, comptime RegistryType: type) []const u8 {
            _ = RegistryType;
            return comptime blk: {
                const name = sqlName(key);
                const qname = sqlgen.quoteIdent(name);
                var out: []const u8 = "CREATE TYPE " ++ qname ++ ";\n";
                out = out ++ ioDecl(name ++ "_in", key ++ "_in", "cstring", qname);
                out = out ++ ioDecl(name ++ "_out", key ++ "_out", qname, "cstring");
                out = out ++ ioDecl(name ++ "_recv", key ++ "_recv", "internal", qname);
                out = out ++ ioDecl(name ++ "_send", key ++ "_send", qname, "bytea");
                out = out ++ "CREATE TYPE " ++ qname ++ " (\n";
                out = out ++ "    INPUT = " ++ sqlgen.quoteIdent(name ++ "_in") ++ ",\n";
                out = out ++ "    OUTPUT = " ++ sqlgen.quoteIdent(name ++ "_out") ++ ",\n";
                out = out ++ "    RECEIVE = " ++ sqlgen.quoteIdent(name ++ "_recv") ++ ",\n";
                out = out ++ "    SEND = " ++ sqlgen.quoteIdent(name ++ "_send") ++ ",\n";
                out = out ++ "    INTERNALLENGTH = variable,\n";
                out = out ++ "    STORAGE = extended\n";
                break :blk out ++ ");\n\n";
            };
        }

        pub fn writeDdl(
            comptime key: []const u8,
            comptime RegistryType: type,
            writer: anytype,
        ) !void {
            try writer.writeAll(ddl(key, RegistryType));
        }

        pub fn decode(comptime RegistryType: type, d: c.Datum, oid: c.Oid) err.Error!T {
            _ = RegistryType;
            _ = oid;
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_bytea_bytes(d, &ptr);
            return Self.callDecode(ptr[0..@intCast(len)]);
        }

        pub fn encode(comptime RegistryType: type, value: T, oid: c.Oid) err.Error!c.Datum {
            _ = RegistryType;
            _ = oid;
            const bytes = try Self.callEncode(value);
            const ptr: [*]const u8 = if (bytes.len == 0) "" else bytes.ptr;
            return shim.pguana_make_bytea(ptr, @intCast(bytes.len));
        }

        fn inImpl(fcinfo: c.FunctionCallInfo) err.Error!c.Datum {
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_arg_cstring_bytes(fcinfo, 0, &ptr);
            const value = try Self.callTextIn(ptr[0..@intCast(len)]);
            const payload = try Self.callEncode(value);
            const p: [*]const u8 = if (payload.len == 0) "" else payload.ptr;
            return shim.pguana_make_bytea(p, @intCast(payload.len));
        }

        fn outImpl(fcinfo: c.FunctionCallInfo) err.Error!c.Datum {
            const d = shim.pguana_arg_value(fcinfo, 0);
            const value = try Self.decode(Empty, d, 0);
            const text = try Self.callTextOut(value);
            const ptr: [*]const u8 = if (text.len == 0) "" else text.ptr;
            return shim.pguana_make_cstring(ptr, @intCast(text.len));
        }

        fn recvImpl(fcinfo: c.FunctionCallInfo) err.Error!c.Datum {
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_arg_stringinfo_bytes(fcinfo, 0, &ptr);
            const value = try Self.callDecode(ptr[0..@intCast(len)]);
            const payload = try Self.callEncode(value);
            const p: [*]const u8 = if (payload.len == 0) "" else payload.ptr;
            return shim.pguana_make_bytea(p, @intCast(payload.len));
        }

        fn sendImpl(fcinfo: c.FunctionCallInfo) err.Error!c.Datum {
            const d = shim.pguana_arg_value(fcinfo, 0);
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_bytea_bytes(d, &ptr);
            return shim.pguana_make_bytea(ptr, len);
        }

        pub fn exportSymbols(comptime key: []const u8) void {
            const W = struct {
                fn run(
                    comptime which: enum { in, out, recv, send },
                    fcinfo: c.FunctionCallInfo,
                ) err.Error!c.Datum {
                    const Thunk = struct {
                        fn call(fc: c.FunctionCallInfo) err.Error!c.Datum {
                            return switch (which) {
                                .in => Self.inImpl(fc),
                                .out => Self.outImpl(fc),
                                .recv => Self.recvImpl(fc),
                                .send => Self.sendImpl(fc),
                            };
                        }
                    };
                    return guard.callCatch(Thunk.call, .{fcinfo});
                }
                fn inW(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
                    var boundary = err.beginBoundary();
                    return boundary.finish(c.Datum, run(.in, fcinfo));
                }
                fn inF() callconv(.c) *const c.Pg_finfo_record {
                    return shim.pguana_finfo();
                }
                fn outW(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
                    var boundary = err.beginBoundary();
                    return boundary.finish(c.Datum, run(.out, fcinfo));
                }
                fn outF() callconv(.c) *const c.Pg_finfo_record {
                    return shim.pguana_finfo();
                }
                fn recvW(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
                    var boundary = err.beginBoundary();
                    return boundary.finish(c.Datum, run(.recv, fcinfo));
                }
                fn recvF() callconv(.c) *const c.Pg_finfo_record {
                    return shim.pguana_finfo();
                }
                fn sendW(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
                    var boundary = err.beginBoundary();
                    return boundary.finish(c.Datum, run(.send, fcinfo));
                }
                fn sendF() callconv(.c) *const c.Pg_finfo_record {
                    return shim.pguana_finfo();
                }
            };
            comptime {
                @export(&W.inW, .{ .name = key ++ "_in" });
                @export(&W.inF, .{ .name = "pg_finfo_" ++ key ++ "_in" });
                @export(&W.outW, .{ .name = key ++ "_out" });
                @export(&W.outF, .{ .name = "pg_finfo_" ++ key ++ "_out" });
                @export(&W.recvW, .{ .name = key ++ "_recv" });
                @export(&W.recvF, .{ .name = "pg_finfo_" ++ key ++ "_recv" });
                @export(&W.sendW, .{ .name = key ++ "_send" });
                @export(&W.sendF, .{ .name = "pg_finfo_" ++ key ++ "_send" });
            }
        }
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.alias, see docs/slop/api.md
pub fn alias(comptime T: type, comptime options: anytype) type {
    if (!hasSet(options, "sql")) {
        @compileError("pguana: pguana.alias requires .sql");
    }
    if (!hasSet(options, "parse")) {
        @compileError("pguana: pguana.alias requires .parse");
    }
    if (!hasSet(options, "format")) {
        @compileError("pguana: pguana.alias requires .format");
    }
    const sql_name: []const u8 = @field(options, "sql");
    return struct {
        pub const kind: Kind = .alias;
        pub const ZigType = T;

        pub fn sqlName(comptime key: []const u8) []const u8 {
            _ = key;
            return sql_name;
        }

        pub fn ddl(comptime key: []const u8, comptime RegistryType: type) []const u8 {
            _ = key;
            _ = RegistryType;
            return "";
        }

        pub fn writeDdl(
            comptime key: []const u8,
            comptime RegistryType: type,
            writer: anytype,
        ) !void {
            _ = writer;
            _ = ddl(key, RegistryType);
        }

        pub fn decode(comptime RegistryType: type, d: c.Datum, oid: c.Oid) err.Error!T {
            _ = RegistryType;
            var ptr: [*]const u8 = undefined;
            const len = shim.pguana_type_output_text(d, oid, &ptr);
            return invokeUser(@field(options, "parse"), .{ptr[0..@intCast(len)]}, T);
        }

        pub fn encode(comptime RegistryType: type, value: T, oid: c.Oid) err.Error!c.Datum {
            _ = RegistryType;
            const text = try invokeUser(
                @field(options, "format"),
                .{ value, palloc.allocator },
                []const u8,
            );
            const ptr: [*]const u8 = if (text.len == 0) "" else text.ptr;
            return shim.pguana_type_input_text(oid, ptr, @intCast(text.len));
        }
    };
}
