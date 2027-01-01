//! The extension manifest: `pguana.extension`, `pguana.function`, args,
//! defaults, comptime-validated SQL generation, and the C symbol exports.

const std = @import("std");
const fmt = std.fmt;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const c = @import("pguana_c");

const custom = @import("custom.zig");
const err = @import("err.zig");
const shim = @import("shim.zig");
const sqlgen = @import("sqlgen.zig");
const types = @import("types.zig");

/// SQL function volatility: `VOLATILE`, `STABLE`, or `IMMUTABLE`.
pub const Volatility = enum { @"volatile", stable, immutable };
/// SQL function parallel safety: `PARALLEL UNSAFE`, `RESTRICTED`, or `SAFE`.
pub const Parallel = enum { unsafe, restricted, safe };
/// NULL-input handling: infer from optional parameters, or force STRICT or
/// CALLED ON NULL INPUT.
pub const Strict = enum { infer, strict, not_strict };
/// SQL function security context: `SECURITY INVOKER` or `SECURITY DEFINER`.
pub const Security = enum { invoker, definer };

/// A rendered SQL default expression for a function argument.
pub const Default = struct {
    text: []const u8,
};

/// Render a Zig literal as a SQL default value.
pub fn default(comptime value: anytype) Default {
    return .{ .text = renderDefault(value) };
}

/// Use an arbitrary SQL expression as an argument default.
pub fn sqlDefault(comptime expr: []const u8) Default {
    return .{ .text = expr };
}

fn renderDefault(comptime value: anytype) []const u8 {
    const T = @TypeOf(value);
    if (T == @TypeOf(null)) return "NULL";
    if (T == bool) return if (value) "true" else "false";
    const info = @typeInfo(T);
    if (info == .int or info == .comptime_int) {
        return fmt.comptimePrint("{d}", .{value});
    }
    if (info == .float or info == .comptime_float) {
        return fmt.comptimePrint("{d}", .{value});
    }
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .one and @typeInfo(p.child) == .array) {
            const child = @typeInfo(p.child).array;
            return sqlgen.quoteString(value[0..child.len]);
        }
        if (p.size == .slice and p.child == u8) return sqlgen.quoteString(value);
    }
    @compileError("pguana: unsupported default value of type " ++ @typeName(T));
}

/// A SQL function argument declaration built by `pguana.arg`.
// ast-grep-ignore: public-struct-field-default -- built by pguana.arg, not literals
pub const Arg = struct {
    name: []const u8,
    default: ?Default = null,
    variadic: bool = false,
};

fn optionOrDefault(
    comptime T: type,
    comptime options: anytype,
    comptime name: []const u8,
    comptime fallback: T,
) T {
    if (@hasField(@TypeOf(options), name)) {
        return @field(options, name);
    }
    return fallback;
}

/// Options for `pguana.arg`: a literal or SQL default and `VARIADIC`.
// ast-grep-ignore: public-struct-field-default -- options bag for pguana.arg
pub const ArgOptions = struct {
    default: ?Default = null,
    variadic: bool = false,
};

/// Declare a SQL function argument with a required SQL name.
pub fn arg(comptime name: []const u8, comptime options: ArgOptions) Arg {
    return .{
        .name = name,
        .default = options.default,
        .variadic = options.variadic,
    };
}

/// An entry of `.args` is either a bare name string or a `pguana.arg`.
fn normalizeArg(comptime item: anytype) Arg {
    const T = @TypeOf(item);
    if (T == Arg) return item;
    const info = @typeInfo(T);
    if (info == .pointer) {
        const p = info.pointer;
        if (p.child == u8 and p.size == .slice) return .{ .name = item };
        if (p.size == .one and @typeInfo(p.child) == .array) {
            const arr = @typeInfo(p.child).array;
            if (arr.child == u8) return .{ .name = item[0..arr.len] };
        }
    }
    @compileError("pguana: an .args entry must be a name string or pguana.arg(...)");
}

fn argsFromOptions(comptime options: anytype) []const Arg {
    if (!@hasField(@TypeOf(options), "args")) return &.{};
    const raw_args = options.args;
    const info = @typeInfo(@TypeOf(raw_args));
    if (info == .@"struct" and info.@"struct".is_tuple) {
        const n = info.@"struct".field_names.len;
        var arr: [n]Arg = undefined;
        inline for (info.@"struct".field_names, 0..) |fname, i| {
            arr[i] = normalizeArg(@field(raw_args, fname));
        }
        const frozen = arr;
        return &frozen;
    }
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .one and @typeInfo(p.child) == .array) {
            if (@typeInfo(p.child).array.child != Arg) {
                @compileError("pguana: .args must hold pguana.arg values");
            }
            return raw_args;
        }
        if (p.size == .slice and p.child == Arg) return raw_args;
    }
    @compileError("pguana: .args must be a tuple of pguana.arg values");
}

// ziglint-ignore: Z005 -- the public API name is pguana.function, see docs/slop/api.md
/// Declare a SQL function over a Zig implementation. Options cover `.args`,
/// `.name`, `.schema`, `.volatility`, `.parallel`, `.strict`, `.cost`,
/// `.rows`, `.leakproof`, and `.security`; the declaration generates SQL and
/// exports the C entry point.
pub fn function(comptime impl: anytype, comptime options: anytype) type {
    const Fn = @TypeOf(impl);
    const fn_info = @typeInfo(Fn).@"fn";
    if (fn_info.is_generic) @compileError("pguana: generic functions cannot be exported");
    if (fn_info.attrs.varargs) @compileError("pguana: C variadic functions cannot be exported");

    const args = argsFromOptions(options);
    const sql_name: ?[]const u8 = optionOrDefault(?[]const u8, options, "name", null);
    const volatility: Volatility = optionOrDefault(
        Volatility,
        options,
        "volatility",
        .@"volatile",
    );
    const parallel: Parallel = optionOrDefault(Parallel, options, "parallel", .unsafe);
    const strict_opt: Strict = optionOrDefault(Strict, options, "strict", .infer);
    const schema: ?[]const u8 = optionOrDefault(?[]const u8, options, "schema", null);
    const cost: ?f64 = optionOrDefault(?f64, options, "cost", null);
    const rows: ?f64 = optionOrDefault(?f64, options, "rows", null);
    const leakproof: bool = optionOrDefault(bool, options, "leakproof", false);
    const security: Security = optionOrDefault(Security, options, "security", .invoker);

    const param_count = comptime blk: {
        var n: usize = 0;
        var optional = false;
        for (fn_info.param_types) |maybe_T| {
            const T = maybe_T orelse @compileError("pguana: generic parameters are not supported");
            if (types.isInjected(T)) continue;
            n += 1;
            if (@typeInfo(T) == .optional) optional = true;
        }
        break :blk .{ n, optional };
    };
    if (param_count[0] != args.len) {
        const noun = if (param_count[0] == 1) "parameter" else "parameters";
        @compileError(fmt.comptimePrint(
            "pguana: the function takes {d} SQL {s} but .args lists {d}",
            .{ param_count[0], noun, args.len },
        ));
    }
    const strict: bool = switch (strict_opt) {
        .infer => !param_count[1],
        .strict => blk: {
            if (param_count[1]) {
                @compileError("pguana: .strict cannot be used with a nullable parameter");
            }
            break :blk true;
        },
        .not_strict => false,
    };

    return struct {
        const Self = @This();

        pub const call = impl;
        pub const fn_type = Fn;
        pub const arg_list = args;
        pub const sql_name_override = sql_name;
        pub const schema_opt = schema;
        pub const volatility_opt = volatility;
        pub const parallel_opt = parallel;
        pub const is_strict = strict;
        pub const cost_opt = cost;
        pub const rows_opt = rows;
        pub const leakproof_opt = leakproof;
        pub const security_opt = security;

        pub const ret_zig: type = blk: {
            const R = @typeInfo(fn_type).@"fn".return_type.?;
            if (@typeInfo(R) == .error_union) break :blk @typeInfo(R).error_union.payload;
            break :blk R;
        };

        pub fn sqlSignatureWith(comptime key: []const u8, comptime Registry: type) []const u8 {
            @setEvalBranchQuota(1_000_000);
            const name = sql_name_override orelse key;
            var out: []const u8 = "CREATE FUNCTION ";
            if (schema_opt) |sname| out = out ++ sqlgen.quoteIdent(sname) ++ ".";
            out = out ++ sqlgen.quoteIdent(name);
            out = out ++ "(";
            const info = @typeInfo(fn_type).@"fn";
            var arg_index: usize = 0;
            inline for (info.param_types) |maybe_T| {
                const T = maybe_T orelse
                    @compileError("pguana: generic parameters are not supported");
                if (!types.isInjected(T)) {
                    const a = arg_list[arg_index];
                    arg_index += 1;
                    if (arg_index > 1) out = out ++ ", ";
                    out = out ++ sqlgen.quoteIdent(a.name);
                    if (a.variadic) out = out ++ " VARIADIC";
                    out = out ++ " " ++ types.sqlTypeWith(T, Registry);
                    if (a.default) |d| {
                        out = out ++ " DEFAULT " ++ d.text;
                    }
                }
            }
            out = out ++ ") RETURNS " ++ types.returnClauseWith(ret_zig, Registry);
            out = out ++ "\nLANGUAGE C";
            out = out ++ switch (volatility_opt) {
                .@"volatile" => " VOLATILE",
                .stable => " STABLE",
                .immutable => " IMMUTABLE",
            };
            out = out ++ switch (parallel_opt) {
                .unsafe => " PARALLEL UNSAFE",
                .restricted => " PARALLEL RESTRICTED",
                .safe => " PARALLEL SAFE",
            };
            out = out ++ if (is_strict) " STRICT" else " CALLED ON NULL INPUT";
            if (leakproof_opt) out = out ++ " LEAKPROOF";
            if (security_opt == .definer) out = out ++ " SECURITY DEFINER";
            if (cost_opt) |cost_value| {
                out = out ++ fmt.comptimePrint(" COST {d}", .{cost_value});
            }
            if (rows_opt) |r| out = out ++ fmt.comptimePrint(" ROWS {d}", .{r});
            out = out ++ "\nAS 'MODULE_PATHNAME', '" ++ key ++ "';\n\n";
            return out;
        }

        fn invokeWith(
            fcinfo: c.FunctionCallInfo,
            comptime Registry: type,
        ) err.Error!c.Datum {
            const info = @typeInfo(fn_type).@"fn";
            const Tuple = std.meta.ArgsTuple(fn_type);
            var call_args: Tuple = undefined;
            var arg_index: c_int = 0;
            inline for (info.param_types, 0..) |maybe_T, i| {
                const T = maybe_T orelse
                    @compileError("pguana: generic parameters are not supported");
                if (comptime types.isInjected(T)) {
                    call_args[i] = T.pguanaInject(fcinfo);
                } else {
                    call_args[i] = try types.decodeArgWith(T, fcinfo, arg_index, Registry);
                    arg_index += 1;
                }
            }
            const R = info.return_type.?;
            if (@typeInfo(R) == .error_union) {
                const value = @call(.auto, call, call_args) catch |e| return err.record(e);
                return types.encodeReturnWith(
                    @typeInfo(R).error_union.payload,
                    fcinfo,
                    value,
                    Registry,
                );
            } else {
                const value = @call(.auto, call, call_args);
                return types.encodeReturnWith(R, fcinfo, value, Registry);
            }
        }

        pub fn exportSymbolsWith(comptime key: []const u8, comptime Registry: type) void {
            const W = struct {
                fn callWrapper(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
                    var boundary = err.beginBoundary();
                    return boundary.finish(c.Datum, Self.invokeWith(fcinfo, Registry));
                }

                fn finfoWrapper() callconv(.c) *const c.Pg_finfo_record {
                    return shim.pguana_finfo();
                }
            };
            comptime {
                @export(&W.callWrapper, .{ .name = key });
                @export(&W.finfoWrapper, .{ .name = "pg_finfo_" ++ key });
            }
        }
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.symbol, see docs/slop/api.md
/// Declare an extra C symbol exported from the extension library, for
/// callbacks PostgreSQL looks up by name (a background worker main, a hook).
/// The function is only analyzed when the library is built.
pub fn symbol(comptime impl: anytype) type {
    return struct {
        pub const call = impl;
    };
}

fn magicFunc() callconv(.c) *const c.Pg_magic_struct {
    return shim.pguana_magic();
}

/// A raw SQL block emitted in generated extension SQL by `pguana.sql`.
pub const SqlBlock = struct {
    text: []const u8,
    name: ?[]const u8,
    bootstrap: bool,
};

/// A raw SQL statement emitted in the generated extension script. Blocks with
/// `.bootstrap = true` go after generated custom type DDL and before the
/// generated functions; the rest go after the functions in manifest order.
pub fn sql(comptime text: []const u8, comptime options: anytype) SqlBlock {
    return .{
        .text = text,
        .name = optionOrDefault(?[]const u8, options, "name", null),
        .bootstrap = optionOrDefault(bool, options, "bootstrap", false),
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.extension, see docs/slop/api.md
/// Declare the extension manifest: `.functions`, `.types`, `.sql`, `.gucs`,
/// `.output_plugin`, `.init`, `.fini`, and `.exports`. The returned type
/// generates the SQL surface and exports the C entry points.
pub fn extension(comptime manifest: anytype) type {
    const types_table = comptime blk: {
        if (@hasField(@TypeOf(manifest), "types")) break :blk manifest.types;
        break :blk @as(struct {}, .{});
    };
    const TypeRegistry = custom.Registry(types_table);
    return struct {
        /// The manifest's type registry, for `pguana.spi.connectWith`.
        pub const Registry = TypeRegistry;

        fn writeSqlBlocks(writer: anytype, comptime bootstrap: bool) !void {
            if (!@hasField(@TypeOf(manifest), "sql")) return;
            const blocks = manifest.sql;
            const info = @typeInfo(@TypeOf(blocks)).@"struct";
            inline for (info.field_names) |fname| {
                const block = @field(blocks, fname);
                if (block.bootstrap == bootstrap) {
                    try writer.writeAll(block.text);
                    try writer.writeAll("\n\n");
                }
            }
        }

        fn writeTypes(writer: anytype) !void {
            if (!@hasField(@TypeOf(manifest), "types")) return;
            const tinfo = @typeInfo(@TypeOf(manifest.types)).@"struct";
            inline for (.{ custom.Kind.@"enum", custom.Kind.base, custom.Kind.composite }) |want| {
                inline for (tinfo.field_names) |key| {
                    const Desc = @field(manifest.types, key);
                    if (Desc.kind == want) {
                        try Desc.writeDdl(key, TypeRegistry, writer);
                    }
                }
            }
        }

        pub fn writeSchema(writer: anytype) !void {
            try writer.writeAll("-- pguana: generated, do not edit\n\n");
            try writeTypes(writer);
            try writeSqlBlocks(writer, true);
            if (@hasField(@TypeOf(manifest), "functions")) {
                const funcs = manifest.functions;
                const info = @typeInfo(@TypeOf(funcs)).@"struct";
                inline for (info.field_names) |key| {
                    const Desc = @field(funcs, key);
                    const statement = comptime Desc.sqlSignatureWith(key, TypeRegistry);
                    try writer.writeAll(statement);
                }
            }
            try writeSqlBlocks(writer, false);
        }

        fn finiWrapper() callconv(.c) void {
            const fini_fn = manifest.fini;
            const R = @typeInfo(@TypeOf(fini_fn)).@"fn".return_type.?;
            var boundary = err.beginBoundary();
            if (@typeInfo(R) == .error_union) {
                fini_fn() catch |e| boundary.fail(e);
                boundary.check();
            } else {
                fini_fn();
                boundary.check();
            }
        }

        fn initWrapper() callconv(.c) void {
            if (@hasField(@TypeOf(manifest), "gucs")) {
                const gucs = manifest.gucs;
                const info = @typeInfo(@TypeOf(gucs)).@"struct";
                inline for (info.field_names) |key| {
                    const G = @field(gucs, key);
                    G.define();
                }
            }
            if (@hasField(@TypeOf(manifest), "init")) {
                const init_fn = manifest.init;
                const R = @typeInfo(@TypeOf(init_fn)).@"fn".return_type.?;
                var boundary = err.beginBoundary();
                if (@typeInfo(R) == .error_union) {
                    init_fn() catch |e| boundary.fail(e);
                    boundary.check();
                } else {
                    init_fn();
                    boundary.check();
                }
            }
        }

        pub fn exportAll() void {
            comptime {
                if (@hasField(@TypeOf(manifest), "types")) {
                    const tinfo = @typeInfo(@TypeOf(manifest.types)).@"struct";
                    for (tinfo.field_names) |key| {
                        const Desc = @field(manifest.types, key);
                        if (@hasDecl(Desc, "exportSymbols")) {
                            Desc.exportSymbols(key);
                        }
                    }
                }
                if (@hasField(@TypeOf(manifest), "functions")) {
                    const funcs = manifest.functions;
                    const info = @typeInfo(@TypeOf(funcs)).@"struct";
                    for (info.field_names) |key| {
                        const Desc = @field(funcs, key);
                        Desc.exportSymbolsWith(key, TypeRegistry);
                    }
                }
                if (@hasField(@TypeOf(manifest), "exports")) {
                    const ex = manifest.exports;
                    const info = @typeInfo(@TypeOf(ex)).@"struct";
                    for (info.field_names) |sym| {
                        const Sym = @field(ex, sym);
                        @export(&Sym.call, .{ .name = sym });
                    }
                }
                if (@hasField(@TypeOf(manifest), "output_plugin")) {
                    manifest.output_plugin.exportSymbols();
                }
                if (@hasField(@TypeOf(manifest), "init") or @hasField(@TypeOf(manifest), "gucs")) {
                    @export(&initWrapper, .{ .name = "_PG_init" });
                }
                if (@hasField(@TypeOf(manifest), "fini")) {
                    @export(&finiWrapper, .{ .name = "_PG_fini" });
                }
                @export(&magicFunc, .{ .name = "Pg_magic_func" });
            }
        }
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    try testing.expect(mem.find(u8, haystack, needle) != null);
}

test "default renders literals" {
    try testing.expectEqualStrings("'world'", default("world").text);
    try testing.expectEqualStrings("3", default(3).text);
    try testing.expectEqualStrings("NULL", default(null).text);
    try testing.expectEqualStrings("'it''s'", default("it's").text);
}

test "sql blocks are emitted around generated functions" {
    const manifest_type = extension(.{
        .functions = .{},
        .sql = .{
            sql("CREATE TABLE t ();", .{ .name = "t", .bootstrap = true }),
            sql("CREATE TRIGGER tr AFTER INSERT ON t EXECUTE FUNCTION f();", .{}),
        },
    });
    var buf: [1024]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try manifest_type.writeSchema(&writer);
    const out = writer.buffered();
    try testing.expect(mem.find(u8, out, "CREATE TABLE t ();") != null);
    try testing.expect(mem.find(u8, out, "CREATE TRIGGER") != null);
    const table_pos = mem.find(u8, out, "CREATE TABLE t ();").?;
    const trigger_pos = mem.find(u8, out, "CREATE TRIGGER").?;
    try testing.expect(table_pos < trigger_pos);
}

test "function options render into the signature" {
    const manifest_type = extension(.{
        .functions = .{
            .fancy = function(fancyImpl, .{
                .args = .{arg("values", .{ .variadic = true })},
                .volatility = .immutable,
                .parallel = .safe,
                .strict = .strict,
                .schema = "other",
                .cost = 500,
                .rows = 10,
                .leakproof = true,
                .security = .definer,
            }),
        },
    });
    var buf: [2048]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try manifest_type.writeSchema(&writer);
    const out = writer.buffered();
    try testing.expect(mem.find(u8, out, "CREATE FUNCTION \"other\".\"fancy\"") != null);
    try testing.expect(mem.find(u8, out, "\"values\" VARIADIC") != null);
    try testing.expect(mem.find(u8, out, "IMMUTABLE PARALLEL SAFE STRICT") != null);
    try testing.expect(mem.find(
        u8,
        out,
        "LEAKPROOF SECURITY DEFINER COST 500 ROWS 10",
    ) != null);
}

fn fancyImpl(values: []const ?i32) i32 {
    _ = values;
    return 1;
}

test "sqlType maps the scalar types" {
    try testing.expectEqualStrings("text", types.sqlType([]const u8));
    try testing.expectEqualStrings("integer", types.sqlType(i32));
    try testing.expectEqualStrings("integer", types.sqlType(?i32));
    try testing.expectEqualStrings("bytea", types.sqlType(types.Bytea));
    try testing.expectEqualStrings("uuid", types.sqlType(types.Uuid));
    try testing.expectEqualStrings("date", types.sqlType(types.Date));
    try testing.expectEqualStrings("time", types.sqlType(types.Time));
    try testing.expectEqualStrings("timetz", types.sqlType(types.TimeTz));
    try testing.expectEqualStrings("timestamp", types.sqlType(types.Timestamp));
    try testing.expectEqualStrings("timestamptz", types.sqlType(types.TimestampTz));
    try testing.expectEqualStrings("interval", types.sqlType(types.Interval));
    try testing.expectEqualStrings("oid", types.sqlType(types.Oid));
    try testing.expectEqualStrings("name", types.sqlType(types.Name));
    try testing.expectEqualStrings("\"char\"", types.sqlType(types.Char));
    try testing.expectEqualStrings("json", types.sqlType(types.Json));
    try testing.expectEqualStrings("jsonb", types.sqlType(types.Jsonb));
    try testing.expectEqualStrings("numeric", types.sqlType(types.Numeric));
    try testing.expectEqualStrings("uuid[]", types.sqlType([]const types.Uuid));
}

test "custom types emit DDL before functions" {
    const Mood = enum { sad, happy };
    const Point = struct { x: f64, y: i32 };
    const Tag = struct {
        const Self = @This();

        raw: u64,
        pub fn encode(self: Self, allocator: Allocator) ![]u8 {
            _ = self;
            return allocator.alloc(u8, 0);
        }
        pub fn decode(bytes: []const u8) !Self {
            _ = bytes;
            return .{ .raw = 0 };
        }
    };
    const Impl = struct {
        fn advance(m: Mood) Mood {
            return m;
        }
        fn shift(p: Point, dx: f64) Point {
            return .{ .x = p.x + dx, .y = p.y };
        }
        fn bump(t: Tag) Tag {
            return t;
        }
    };
    const manifest = extension(.{
        .types = .{
            .mood = custom.enumType(Mood, .{}),
            .point = custom.composite(Point, .{}),
            .tag = custom.base(Tag, .{
                .encode = Tag.encode,
                .decode = Tag.decode,
            }),
        },
        .sql = .{
            sql("CREATE TABLE m (x mood);", .{ .name = "m", .bootstrap = true }),
        },
        .functions = .{
            .advance = function(Impl.advance, .{ .args = .{"m"} }),
            .shift = function(Impl.shift, .{ .args = .{ "p", "dx" } }),
            .bump = function(Impl.bump, .{ .args = .{"t"} }),
        },
    });
    var buf: [8192]u8 = undefined;
    var writer: Io.Writer = .fixed(&buf);
    try manifest.writeSchema(&writer);
    const out = writer.buffered();
    try expectContains(out, "CREATE TYPE \"mood\" AS ENUM ('sad', 'happy');");
    try expectContains(out, "CREATE TYPE \"point\" AS (\"x\" double precision, \"y\" integer);");
    try expectContains(out, "CREATE TYPE \"tag\";");
    try expectContains(out, "CREATE FUNCTION \"tag_in\"(cstring) RETURNS \"tag\"");
    try expectContains(out, "AS 'MODULE_PATHNAME', 'tag_in';");
    try expectContains(out, "INTERNALLENGTH = variable");
    try expectContains(out, "CREATE FUNCTION \"advance\"(\"m\" \"mood\") RETURNS \"mood\"");
    try expectContains(
        out,
        "CREATE FUNCTION \"shift\"(\"p\" \"point\", \"dx\" double precision) RETURNS \"point\"",
    );
    try expectContains(out, "CREATE FUNCTION \"bump\"(\"t\" \"tag\") RETURNS \"tag\"");
    const tag_pos = mem.find(u8, out, "CREATE TYPE \"tag\";").?;
    const table_pos = mem.find(u8, out, "CREATE TABLE m (x mood);").?;
    const fn_pos = mem.find(u8, out, "CREATE FUNCTION \"advance\"").?;
    try testing.expect(tag_pos < table_pos);
    try testing.expect(table_pos < fn_pos);
}
