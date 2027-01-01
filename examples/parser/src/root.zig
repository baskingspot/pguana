//! parser: inspect raw PostgreSQL parse trees through pguana.parse and pguana.nodes.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .parse_ok = pguana.function(parseOk, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .has_where_clause = pguana.function(hasWhereClause, .{
            .args = .{ "sql", "operation" },
            .volatility = .stable,
        }),
    },
});

const Operation = enum { update, delete };

fn parseOperation(text: []const u8) ?Operation {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
    if (std.ascii.eqlIgnoreCase(trimmed, "update")) return .update;
    if (std.ascii.eqlIgnoreCase(trimmed, "delete")) return .delete;
    return null;
}

fn isSyntaxError() bool {
    const code = pguana.err.SqlState.fromSlice(pguana.err.current().sqlstate) orelse return false;
    return code == .syntax_error;
}

fn parseOk(sql: []const u8) !bool {
    _ = pguana.parse.raw(sql) catch |e| {
        if (e == error.PgError and isSyntaxError()) {
            pguana.err.clear();
            return false;
        }
        return e;
    };
    return true;
}

fn hasWhereClause(sql: []const u8, operation_text: []const u8) !bool {
    const operation = parseOperation(operation_text) orelse return false;
    const statements = pguana.parse.raw(sql) catch |e| {
        if (e == error.PgError and isSyntaxError()) {
            pguana.err.clear();
            return false;
        }
        return e;
    };
    var saw = false;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        if (operation == .update) {
            const update = stmt.cast(pguana.nodes.UpdateStmt) orelse continue;
            saw = true;
            if (!update.hasWhereClause()) return false;
        } else {
            const delete = stmt.cast(pguana.nodes.DeleteStmt) orelse continue;
            saw = true;
            if (!delete.hasWhereClause()) return false;
        }
    }
    return saw;
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("parses valid SQL", testParseValid, .{}),
        pguana.case("recovers a parse error without poisoning", testParseError, .{}),
        pguana.case("rejects embedded NUL bytes", testNul, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "NUL",
            },
        }),
        pguana.case("checks UPDATE and DELETE WHERE clauses", testWhereClause, .{}),
    },
});

fn testParseValid() !void {
    try testing.expect(try parseOk("SELECT 1"));
    try testing.expect(try parseOk("UPDATE t SET a = 1 WHERE id = 1; DELETE FROM t"));
}

fn testParseError() !void {
    try testing.expect(!try parseOk("not sql"));
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const value = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), value);
}

fn testNul() !void {
    _ = try parseOk("SELECT 1\x00");
}

fn testWhereClause() !void {
    try testing.expect(try hasWhereClause("UPDATE t SET a = 1 WHERE id = 1", "update"));
    try testing.expect(!try hasWhereClause("UPDATE t SET a = 1", "update"));
    try testing.expect(try hasWhereClause("DELETE FROM t WHERE id = 1", "delete"));
    try testing.expect(!try hasWhereClause("DELETE FROM t", "delete"));
    try testing.expect(try hasWhereClause(
        "UPDATE t SET a = 1 WHERE id = 1; DELETE FROM t WHERE id = 2",
        "update",
    ));
    try testing.expect(!try hasWhereClause(
        "UPDATE t SET a = 1; DELETE FROM t WHERE id = 2",
        "update",
    ));
    try testing.expect(!try hasWhereClause("SELECT 1", "update"));
    try testing.expect(!try hasWhereClause("not sql", "delete"));
    try testing.expect(!try hasWhereClause("DELETE FROM t", "select"));
}
