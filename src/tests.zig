//! In-backend tests: `pguana.tests` declares cases that run inside a real
//! PostgreSQL backend. The build helper compiles a test variant of the
//! extension whose generated SQL adds the pguana_test schema, the case
//! functions, and the metadata table the runner reads.

const std = @import("std");

const pg = @import("pg");
const raw = @import("pguana_raw");

const err = @import("err.zig");
const shim = @import("shim.zig");
const sqlgen = @import("sqlgen.zig");

pub const ExpectError = struct {
    sqlstate: ?pg.sqlstate.SqlState = null,
    message_contains: ?[]const u8 = null,
};

pub const TestOptions = struct {
    expect_error: ?ExpectError = null,
};

// ziglint-ignore: Z005 -- the public API name is pguana.case, see docs/slop/api.md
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
            return std.fmt.comptimePrint("pguana_test_{d}", .{i});
        }

        pub fn sqlFunctionName(comptime i: usize) []const u8 {
            return std.fmt.comptimePrint("t{d}", .{i});
        }

        pub fn sqlDecl(comptime i: usize) []const u8 {
            return "CREATE FUNCTION pguana_test." ++ sqlgen.quoteIdent(sqlFunctionName(i)) ++
                "() RETURNS void LANGUAGE C AS 'MODULE_PATHNAME', '" ++ symbol(i) ++ "';\n";
        }

        pub fn sqlInsert(comptime i: usize) []const u8 {
            @setEvalBranchQuota(100_000);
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

fn sqlState(comptime code: pg.sqlstate.SqlState) []const u8 {
    const wire = code.code();
    const frozen = wire;
    return &frozen;
}

fn Wrapper(comptime f: anytype) type {
    return struct {
        fn callWrapper(fcinfo: raw.FunctionCallInfo) callconv(.c) raw.Datum {
            _ = fcinfo;
            f() catch |e| err.rethrow(e);
            return 0;
        }

        fn finfoWrapper() callconv(.c) *const raw.Pg_finfo_record {
            return shim.pguana_finfo();
        }
    };
}

// ziglint-ignore: Z005 -- the public API name is pguana.tests, see docs/slop/api.md
pub fn tests(comptime options: anytype) type {
    const cases_raw = comptime blk: {
        if (@hasField(@TypeOf(options), "cases")) break :blk options.cases;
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
    const has_setup = comptime @hasField(@TypeOf(options), "setup");
    return struct {
        pub fn writeSchema(writer: anytype) !void {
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

        fn setupWrapper(fcinfo: raw.FunctionCallInfo) callconv(.c) raw.Datum {
            _ = fcinfo;
            if (comptime has_setup) {
                const result = options.setup();
                if (@typeInfo(@TypeOf(result)) == .error_union) {
                    result catch |e| err.rethrow(e);
                }
            }
            return 0;
        }

        fn setupFinfo() callconv(.c) *const raw.Pg_finfo_record {
            return shim.pguana_finfo();
        }

        pub fn exportAll() void {
            comptime {
                const info = @typeInfo(@TypeOf(cases_raw)).@"struct";
                for (info.field_names, 0..) |fname, i| {
                    const Case = @field(cases_raw, fname);
                    Case.exportSymbol(i);
                }
                if (has_setup) {
                    @export(&setupWrapper, .{ .name = "pguana_test_setup" });
                    @export(&setupFinfo, .{ .name = "pg_finfo_pguana_test_setup" });
                }
            }
        }
    };
}
