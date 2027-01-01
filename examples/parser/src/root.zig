//! parser: inspect raw PostgreSQL parse trees through pguana.parse.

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

fn parseOk(sql: []const u8) !bool {
    _ = pguana.parse.raw(sql) catch |e| {
        if (pguana.consumeError(e, .syntax_error)) return false;
        return e;
    };
    return true;
}

fn hasWhereClause(sql: []const u8, operation_text: []const u8) !bool {
    const operation = parseOperation(operation_text) orelse return false;
    const statements = pguana.parse.raw(sql) catch |e| {
        if (pguana.consumeError(e, .syntax_error)) return false;
        return e;
    };
    var saw = false;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        if (operation == .update) {
            const update = stmt.cast(pguana.UpdateStmt) orelse continue;
            saw = true;
            if (!update.hasWhereClause()) return false;
        } else {
            const delete = stmt.cast(pguana.DeleteStmt) orelse continue;
            saw = true;
            if (!delete.hasWhereClause()) return false;
        }
    }
    return saw;
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("parses valid SQL", testParseValid, .{}),
        pguana.case("inspects COPY and EXPLAIN without execution", testUtility, .{}),
        pguana.case("resolves EXECUTE arguments without evaluation", testExecute, .{}),
        pguana.case("reports an unresolved EXECUTE argument", testUnresolved, .{
            .expect_error = .{ .sqlstate = .undefined_function },
        }),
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

fn statement(sql: []const u8) !pguana.Node {
    const parsed = try pguana.parse.raw(sql);
    const raw = parsed.get(0) orelse return error.MissingStatement;
    return raw.stmt() orelse error.MissingStatement;
}

fn testUtility() !void {
    const input = try statement("COPY items FROM STDIN WHERE id > 1");
    const copy = input.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    try testing.expect(copy.isFrom());
    try testing.expect(copy.endpoint() == .client);
    try testing.expect(copy.whereClause() != null);
    const output = try statement("COPY items TO '/tmp/items.csv'");
    const destination = output.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    try testing.expect(!destination.isFrom());
    try testing.expectEqualStrings("/tmp/items.csv", destination.endpoint().file);
    const plan = try statement("EXPLAIN SELECT 1");
    try testing.expect(plan.innerStatement().?.is(pguana.SelectStmt));
}

const Count = struct {
    calls: usize = 0,

    pub fn visit(self: *Count, node: pguana.Node) pguana.Error!pguana.Visit {
        if (node.functionId() != null) self.calls += 1;
        return .descend;
    }
};

fn testExecute() !void {
    const node = try statement("EXECUTE demo(lower(upper('a')), 1 / 0)");
    const stmt = node.cast(pguana.ExecuteStmt) orelse return error.ExpectedExecute;
    try testing.expectEqualStrings("demo", stmt.name());
    try testing.expectEqual(2, (try stmt.parameters()).len());
    const expr = (try stmt.resolve(0)).?;
    var count: Count = .{};
    try testing.expect(!try expr.walk(&count));
    try testing.expectEqual(2, count.calls);
    try testing.expect(try expr.typeOid() == .text);
    try testing.expect(try (try stmt.resolve(1)).?.typeOid() == .int4);
    try testing.expect(try stmt.resolve(2) == null);
    try testing.expect(try (try stmt.resolve(0)).?.typeOid() == .text);
}

fn testUnresolved() !void {
    const node = try statement("EXECUTE demo(pguana_missing_fn(1))");
    const stmt = node.cast(pguana.ExecuteStmt) orelse return error.ExpectedExecute;
    _ = try stmt.resolve(0);
}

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
