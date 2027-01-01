//! In-backend tests: `pguana.tests` declares cases that run inside a real
//! PostgreSQL backend. The build helper compiles a test variant of the
//! extension whose generated SQL adds the pguana_test schema, the case
//! functions, and the metadata table the runner reads.

const std = @import("std");
const fmt = std.fmt;

const pg = @import("pg");
const c = @import("pguana_c");

const err = @import("err.zig");
const shim = @import("shim.zig");
const sqlgen = @import("sqlgen.zig");
const types = @import("types.zig");

/// The error a `pguana.case` expects. Both fields are optional; a missing
/// field matches any value.
pub const ExpectError = struct {
    /// Expected SQLSTATE, or null to skip the SQLSTATE check.
    sqlstate: ?pg.sqlstate.SqlState = null,
    /// Substring required in the message, or null to skip the message check.
    message_contains: ?[]const u8 = null,
};

/// Options for `pguana.case`.
pub const TestOptions = struct {
    /// Make the case expect this error instead of failing on any error.
    expect_error: ?ExpectError = null,
};

// ziglint-ignore: Z005 -- the public API name is pguana.case, see docs/slop/api.md
/// Declare an in-backend test case. The function takes no arguments and
/// returns `!void`; options may set `.expect_error`.
pub fn testCase(
    comptime name: []const u8,
    comptime func: anytype,
    comptime options: TestOptions,
) type {
    const ret = @typeInfo(@TypeOf(func)).@"fn".return_type.?;
    if (@typeInfo(ret) != .error_union or @typeInfo(ret).error_union.payload != void) {
        @compileError("pguana: a test function must return an error union with void payload");
    }
    const expect = options.expect_error;
    return struct {
        pub const test_name = name;
        pub const call = func;

        pub const expect_sqlstate: ?[]const u8 = if (expect) |e|
            (if (e.sqlstate) |s| sqlState(s) else null)
        else
            null;
        pub const expect_message: ?[]const u8 = if (expect) |e| e.message_contains else null;

        pub fn symbol(comptime i: usize) []const u8 {
            return fmt.comptimePrint("pguana_test_{d}", .{i});
        }

        pub fn sqlFunctionName(comptime i: usize) []const u8 {
            return fmt.comptimePrint("t{d}", .{i});
        }

        pub fn sqlDecl(comptime i: usize) []const u8 {
            return "CREATE FUNCTION pguana_test." ++ sqlgen.quoteIdent(sqlFunctionName(i)) ++
                "() RETURNS void LANGUAGE C AS 'MODULE_PATHNAME', '" ++ symbol(i) ++ "';\n";
        }

        pub fn sqlInsert(comptime i: usize) []const u8 {
            @setEvalBranchQuota(1_000_000);
            var out: []const u8 =
                "INSERT INTO pguana_test.cases (name, func, expect_sqlstate, " ++
                "expect_message) VALUES (";
            out = out ++ sqlgen.quoteString(test_name) ++ ", ";
            out = out ++ sqlgen.quoteString(sqlFunctionName(i)) ++ ", ";
            out = out ++ (if (expect_sqlstate) |s| sqlgen.quoteString(s) else "NULL") ++ ", ";
            out = out ++ (if (expect_message) |s| sqlgen.quoteString(s) else "NULL") ++ ");\n";
            return out;
        }

        pub fn exportSymbol(comptime i: usize) void {
            comptime {
                @export(&Wrapper(call).callWrapper, .{ .name = symbol(i) });
                @export(&Wrapper(call).finfoWrapper, .{ .name = "pg_finfo_" ++ symbol(i) });
            }
        }
    };
}

/// The handle a benchmark body loops against. `while (b.loop()) { ... }`
/// runs the body `b.n` times inside one backend call; `b.keepAlive(value)`
/// keeps the result of the body from being optimized away.
pub const Bench = struct {
    n: u64,
    i: u64,

    pub fn loop(self: *Bench) bool {
        if (self.i >= self.n) return false;
        self.i += 1;
        return true;
    }

    pub fn keepAlive(self: *const Bench, value: anytype) void {
        _ = self;
        std.mem.doNotOptimizeAway(value);
    }
};

// ziglint-ignore: Z005 -- the public API name is pguana.benchmark, see docs/slop/api.md
/// Declare an in-backend benchmark row. The function takes `*pguana.Bench`
/// and returns either void or an error union with void payload.
pub fn benchmark(comptime name: []const u8, comptime func: anytype) type {
    const info = @typeInfo(@TypeOf(func));
    if (info != .@"fn") @compileError("pguana: a benchmark must be a function");
    if (info.@"fn".param_types.len != 1 or info.@"fn".param_types[0] != *Bench) {
        @compileError("pguana: a benchmark function must take one *pguana.Bench parameter");
    }
    const ret = info.@"fn".return_type orelse
        @compileError("pguana: a benchmark function must return void");
    const ok = ret == void or
        (@typeInfo(ret) == .error_union and @typeInfo(ret).error_union.payload == void);
    if (!ok) @compileError("pguana: a benchmark function must return void or !void");

    return struct {
        pub const bench_name = name;
        pub const call = func;

        pub fn symbol(comptime i: usize) []const u8 {
            return fmt.comptimePrint("pguana_bench_{d}", .{i});
        }

        pub fn sqlFunctionName(comptime i: usize) []const u8 {
            return fmt.comptimePrint("b{d}", .{i});
        }

        pub fn sqlDecl(comptime i: usize) []const u8 {
            return "CREATE FUNCTION pguana_test." ++ sqlgen.quoteIdent(sqlFunctionName(i)) ++
                "(n bigint) RETURNS double precision LANGUAGE C AS 'MODULE_PATHNAME', '" ++
                symbol(i) ++ "';\n";
        }

        pub fn sqlInsert(comptime i: usize) []const u8 {
            return "INSERT INTO pguana_test.benchmarks (ord, name, func) VALUES (" ++
                fmt.comptimePrint("{d}, ", .{i}) ++
                sqlgen.quoteString(bench_name) ++ ", " ++
                sqlgen.quoteString(sqlFunctionName(i)) ++ ");\n";
        }

        fn callWrapper(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
            var boundary = err.beginBoundary();
            const n = types.decodeArg(i64, fcinfo, 0) catch |e| boundary.fail(e);
            var b: Bench = .{ .n = @intCast(@max(n, 0)), .i = 0 };
            const start = shim.pguana_now_ns();
            if (@typeInfo(ret) == .error_union) {
                @call(.auto, call, .{&b}) catch |e| boundary.fail(e);
            } else {
                @call(.auto, call, .{&b});
            }
            boundary.check();
            const end = shim.pguana_now_ns();
            shim.setIsNull(fcinfo, false);
            return c.Float8GetDatum(@floatFromInt(end - start));
        }

        fn finfoWrapper() callconv(.c) *const c.Pg_finfo_record {
            return shim.pguana_finfo();
        }

        pub fn exportSymbol(comptime i: usize) void {
            comptime {
                @export(&callWrapper, .{ .name = symbol(i) });
                @export(&finfoWrapper, .{ .name = "pg_finfo_" ++ symbol(i) });
            }
        }
    };
}

fn sqlState(comptime code: pg.sqlstate.SqlState) []const u8 {
    const wire = code.code();
    const frozen = wire;
    return &frozen;
}

fn Wrapper(comptime f: anytype) type {
    return struct {
        fn callWrapper(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
            _ = fcinfo;
            var boundary = err.beginBoundary();
            f() catch |e| boundary.fail(e);
            boundary.check();
            return 0;
        }

        fn finfoWrapper() callconv(.c) *const c.Pg_finfo_record {
            return shim.pguana_finfo();
        }
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.tests, see docs/slop/api.md
/// Declare the extension's in-backend tests and benchmarks. Options cover
/// `.cases`, `.benchmarks`, `.setup`, `.setup_sql`, and `.postgresql_conf`.
pub fn tests(comptime options: anytype) type {
    const cases_raw = comptime blk: {
        if (@hasField(@TypeOf(options), "cases")) break :blk options.cases;
        break :blk .{};
    };
    const benchmarks_raw = comptime blk: {
        if (@hasField(@TypeOf(options), "benchmarks")) break :blk options.benchmarks;
        break :blk .{};
    };
    const setup_sql: ?[]const u8 = comptime blk: {
        if (@hasField(@TypeOf(options), "setup_sql")) break :blk options.setup_sql;
        break :blk null;
    };
    const postgresql_conf: []const []const u8 = comptime blk: {
        if (@hasField(@TypeOf(options), "postgresql_conf")) break :blk options.postgresql_conf;
        break :blk &.{};
    };
    const has_setup = @hasField(@TypeOf(options), "setup");
    return struct {
        pub fn writeSchema(writer: anytype) !void {
            @setEvalBranchQuota(1_000_000);
            try writer.writeAll("\n-- pguana_test\n");
            try writer.writeAll("CREATE SCHEMA IF NOT EXISTS pguana_test;\n");
            try writer.writeAll(
                \\CREATE TABLE pguana_test.cases (
                \\    name text NOT NULL,
                \\    func text NOT NULL,
                \\    expect_sqlstate text,
                \\    expect_message text
                \\);
                \\
                \\
            );
            const info = @typeInfo(@TypeOf(cases_raw)).@"struct";
            inline for (info.field_names, 0..) |fname, i| {
                const Case = @field(cases_raw, fname);
                const decl = comptime Case.sqlDecl(i);
                try writer.writeAll(decl);
                const insert = comptime Case.sqlInsert(i);
                try writer.writeAll(insert);
            }
            const bench_info = @typeInfo(@TypeOf(benchmarks_raw)).@"struct";
            if (bench_info.field_names.len > 0) {
                try writer.writeAll(
                    \\CREATE TABLE pguana_test.benchmarks (
                    \\    ord integer NOT NULL,
                    \\    name text NOT NULL,
                    \\    func text NOT NULL
                    \\);
                    \\
                    \\
                );
                inline for (bench_info.field_names, 0..) |fname, i| {
                    const BenchCase = @field(benchmarks_raw, fname);
                    try writer.writeAll(comptime BenchCase.sqlDecl(i));
                    try writer.writeAll(comptime BenchCase.sqlInsert(i));
                }
            }
            if (has_setup) {
                try writer.writeAll(
                    "CREATE FUNCTION pguana_test.setup() RETURNS void LANGUAGE C " ++
                        "AS 'MODULE_PATHNAME', 'pguana_test_setup';\n",
                );
            }
            if (setup_sql) |sql| {
                try writer.writeAll("\n");
                try writer.writeAll(sql);
                try writer.writeAll("\n");
            }
        }

        pub fn writeConf(writer: anytype) !void {
            inline for (postgresql_conf) |line| {
                try writer.writeAll(line);
                try writer.writeAll("\n");
            }
        }

        fn setupWrapper(fcinfo: c.FunctionCallInfo) callconv(.c) c.Datum {
            _ = fcinfo;
            var boundary = err.beginBoundary();
            if (comptime has_setup) {
                const result = options.setup();
                if (@typeInfo(@TypeOf(result)) == .error_union) {
                    result catch |e| boundary.fail(e);
                }
            }
            boundary.check();
            return 0;
        }

        fn setupFinfo() callconv(.c) *const c.Pg_finfo_record {
            return shim.pguana_finfo();
        }

        pub fn exportAll() void {
            comptime {
                @setEvalBranchQuota(1_000_000);
                const info = @typeInfo(@TypeOf(cases_raw)).@"struct";
                for (info.field_names, 0..) |fname, i| {
                    const Case = @field(cases_raw, fname);
                    Case.exportSymbol(i);
                }
                const bench_info = @typeInfo(@TypeOf(benchmarks_raw)).@"struct";
                for (bench_info.field_names, 0..) |fname, i| {
                    const BenchCase = @field(benchmarks_raw, fname);
                    BenchCase.exportSymbol(i);
                }
                if (has_setup) {
                    @export(&setupWrapper, .{ .name = "pguana_test_setup" });
                    @export(&setupFinfo, .{ .name = "pg_finfo_pguana_test_setup" });
                }
            }
        }
    };
}
