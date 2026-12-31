//! hooks: PostgreSQL hooks from Zig, shaped like pgrx's hooks example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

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

fn hooksLoaded() bool {
    return true;
}

fn init() void {
    pguana.hooks.process_utility.set(processUtilityHook);
    pguana.hooks.post_parse_analyze.set(postParseAnalyzeHook);
}

fn fail(message: []const u8) noreturn {
    pguana.err.fail(.raise_exception, message, .{});
}

fn processUtilityHook(args: pguana.hooks.process_utility.Args) void {
    if (args.isTruncate() and !args.isSuperuser()) {
        fail("only superusers can truncate");
    }
    args.next();
}

fn postParseAnalyzeHook(args: pguana.hooks.post_parse_analyze.Args) void {
    if (args.isDelete() and !args.hasWhereClause()) {
        fail("DELETE queries must have a WHERE clause");
    }
    if (args.isUpdate() and !args.hasWhereClause()) {
        fail("UPDATE queries must have a WHERE clause");
    }
    args.next();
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
        pguana.case("rejects UPDATE without WHERE", testUpdateNoWhere, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "UPDATE queries must have a WHERE clause",
            },
        }),
        pguana.case("allows UPDATE with WHERE", testUpdateWithWhere, .{}),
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
    const remaining = (try conn.execRowsOne(i64, "SELECT count(*) FROM hooks_items", .{})).?;
    try testing.expectEqual(@as(i64, 1), remaining);
}

fn testUpdateNoWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("UPDATE hooks_items SET title = 'x'", .{});
}

fn testUpdateWithWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a'), ('b')", .{});
    const updated = try conn.exec("UPDATE hooks_items SET title = 'c' WHERE title = 'a'", .{});
    try testing.expectEqual(@as(u64, 1), updated);
    const value = (try conn.execRowsOne(
        []const u8,
        "SELECT title FROM hooks_items WHERE title = 'c'",
        .{},
    )).?;
    try testing.expectEqualStrings("c", value);
}

fn testTruncate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a')", .{});
    _ = try conn.exec("TRUNCATE hooks_items", .{});
    const remaining = (try conn.execRowsOne(i64, "SELECT count(*) FROM hooks_items", .{})).?;
    try testing.expectEqual(@as(i64, 0), remaining);
}
