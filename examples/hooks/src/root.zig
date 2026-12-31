//! hooks: PostgreSQL hooks from Zig, shaped like pgrx's hooks example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");
const raw = pguana.raw;

pub const extension = pguana.extension(.{
    .functions = .{
        .hooks_loaded = pguana.function(hooksLoaded, .{
            .volatility = .@"volatile",
        }),
    },
    .sql = .{
        pguana.sql(
            "CREATE TABLE hooks_items (id serial8 primary key, title text);",
            .{ .name = "hooks_items", .bootstrap = true },
        ),
    },
    .init = init,
});

var prev_process_utility: raw.ProcessUtility_hook_type = null;
var prev_post_parse_analyze: raw.post_parse_analyze_hook_type = null;

fn hooksLoaded() bool {
    return true;
}

fn init() void {
    prev_process_utility = raw.ProcessUtility_hook;
    raw.ProcessUtility_hook = processUtilityHook;
    prev_post_parse_analyze = raw.post_parse_analyze_hook;
    raw.post_parse_analyze_hook = postParseAnalyzeHook;
}

fn fail(message: []const u8) noreturn {
    pguana.err.rethrow(pguana.err.raise(.raise_exception, message, .{}));
}

fn HookFn(comptime HookType: type) type {
    return @typeInfo(@typeInfo(HookType).optional.child).pointer.child;
}

const ProcessUtilityFn = HookFn(raw.ProcessUtility_hook_type);
const put_params = @typeInfo(ProcessUtilityFn).@"fn".param_types;

fn processUtilityHook(
    pstmt: put_params[0].?,
    query_string: put_params[1].?,
    read_only_tree: put_params[2].?,
    context: put_params[3].?,
    params: put_params[4].?,
    query_env: put_params[5].?,
    dest: put_params[6].?,
    completion_tag: put_params[7].?,
) callconv(.c) void {
    if (pstmt != null) {
        const utility = pstmt[0].utilityStmt;
        if (utility != null and @as(c_uint, @intCast(utility[0].type)) == raw.T_TruncateStmt) {
            if (!raw.superuser()) fail("only superusers can truncate");
        }
    }
    if (prev_process_utility) |prev| {
        prev(pstmt, query_string, read_only_tree, context, params, query_env, dest, completion_tag);
    } else {
        raw.standard_ProcessUtility(
            pstmt,
            query_string,
            read_only_tree,
            context,
            params,
            query_env,
            dest,
            completion_tag,
        );
    }
}

const PostParseAnalyzeFn = HookFn(raw.post_parse_analyze_hook_type);
const ppa_params = @typeInfo(PostParseAnalyzeFn).@"fn".param_types;

fn postParseAnalyzeHook(
    pstate: ppa_params[0].?,
    query: ppa_params[1].?,
    jstate: ppa_params[2].?,
) callconv(.c) void {
    if (query != null and @as(c_uint, @intCast(query[0].commandType)) == raw.CMD_DELETE) {
        const jointree = query[0].jointree;
        if (jointree == null or jointree[0].quals == null) {
            fail("DELETE queries must have a WHERE clause");
        }
    }
    if (prev_post_parse_analyze) |prev| prev(pstate, query, jstate);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("rejects DELETE without WHERE", testDeleteNoWhere, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "DELETE queries must have a WHERE clause",
            },
        }),
        pguana.case("allows DELETE with WHERE", testDeleteWithWhere, .{}),
        pguana.case("allows TRUNCATE as superuser", testTruncate, .{}),
    },
});

fn testDeleteNoWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("DELETE FROM hooks_items", .{});
}

fn testDeleteWithWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a'), ('b')", .{});
    const deleted = try conn.exec("DELETE FROM hooks_items WHERE title = 'a'", .{});
    try testing.expectEqual(@as(u64, 1), deleted);
    var rows = try conn.execRows("SELECT count(*) FROM hooks_items", .{});
    try testing.expect(rows.next());
    try testing.expectEqual(@as(i64, 1), try rows.row().get(i64, 0));
}

fn testTruncate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a')", .{});
    _ = try conn.exec("TRUNCATE hooks_items", .{});
    var rows = try conn.execRows("SELECT count(*) FROM hooks_items", .{});
    try testing.expect(rows.next());
    try testing.expectEqual(@as(i64, 0), try rows.row().get(i64, 0));
}
