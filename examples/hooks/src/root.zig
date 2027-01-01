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
    pguana.fail(.raise_exception, message, .{});
}

fn processUtilityHook(args: *const pguana.hooks.process_utility.Args) void {
    if (args.utilityTag() == .truncate and !args.isSuperuser()) {
        fail("only superusers can truncate");
    }
    if (watch_forward) {
        forward(args) catch |e| pguana.rethrow(e);
        return;
    }
    args.next();
}

var watch_forward = false;
var cleaned_up = false;

fn forward(args: *const pguana.hooks.process_utility.Args) !void {
    defer cleaned_up = true;
    try args.nextGuarded();
}

fn postParseAnalyzeHook(args: *const pguana.hooks.post_parse_analyze.Args) void {
    if (probe) |visitor| {
        if (args.analyzedQuery()) |query| {
            visitor.stopped = query.walk(visitor) catch |e| pguana.rethrow(e);
        }
    }
    const command = args.commandType() orelse return args.next();
    if (command == .delete and !args.hasWhereClause()) {
        fail("DELETE queries must have a WHERE clause");
    }
    if (command == .update and !args.hasWhereClause()) {
        fail("UPDATE queries must have a WHERE clause");
    }
    args.next();
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("utility errors run defers before rethrow", testForwardError, .{}),
        pguana.case("walks nested queries and stops at a function", testWalk, .{}),
        pguana.case("propagates visitor errors", testWalkError, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "visitor stopped",
            },
        }),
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
        pguana.case("hook errors keep the boundary depth", testHookDepth, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "final error",
            },
        }),
    },
});

fn testForwardError() !void {
    const Duplicate = struct {
        const Self = @This();
        pub fn call(_: Self) !void {
            var conn = try pguana.spi.connect();
            defer conn.finish();
            _ = try conn.exec("CREATE TABLE hooks_items (id int)", .{});
        }
    };
    cleaned_up = false;
    watch_forward = true;
    defer watch_forward = false;
    pguana.subtransaction(Duplicate{}) catch |e| {
        if (!pguana.consumeError(e, .duplicate_table)) return e;
        return testing.expect(cleaned_up);
    };
    return error.ExpectedDuplicateTable;
}

var probe: ?*Probe = null;

const Probe = struct {
    queries: usize = 0,
    functions: usize = 0,
    entries: usize = 0,
    relations: usize = 0,
    stopped: bool = false,
    mode: enum { all, first, fail } = .all,

    pub fn visit(self: *Probe, node: pguana.Node) pguana.Error!pguana.Visit {
        if (node.is(pguana.Query)) self.queries += 1;
        if (node.tag() == .range_table_entry) self.entries += 1;
        if (node.relationId() != null) self.relations += 1;
        if (node.functionId() != null) {
            self.functions += 1;
            switch (self.mode) {
                .all => {},
                .first => return .stop,
                .fail => return pguana.raise(.invalid_parameter_value, "visitor stopped", .{}),
            }
        }
        return .descend;
    }
};

fn testWalk() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var visitor: Probe = .{};
    probe = &visitor;
    defer probe = null;
    const sql = "SELECT upper(lower(title)) FROM (SELECT title FROM hooks_items) AS items";
    _ = try conn.exec(sql, .{});
    try testing.expectEqual(@as(usize, 2), visitor.queries);
    try testing.expectEqual(@as(usize, 2), visitor.functions);
    try testing.expectEqual(@as(usize, 2), visitor.entries);
    try testing.expectEqual(@as(usize, 1), visitor.relations);
    try testing.expect(!visitor.stopped);
    visitor = .{ .mode = .first };
    _ = try conn.exec(sql, .{});
    try testing.expect(visitor.stopped);
    try testing.expectEqual(@as(usize, 1), visitor.functions);
}

fn testWalkError() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var visitor: Probe = .{ .mode = .fail };
    probe = &visitor;
    defer probe = null;
    _ = try conn.exec("SELECT lower('abc')", .{});
}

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

const DivZero = struct {
    pub fn call(_: DivZero) !void {
        return pguana.raise(.division_by_zero, "division by zero", .{});
    }
};

const MissingTruncate = struct {
    pub fn call(_: MissingTruncate) !void {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec("TRUNCATE no_such_table_here", .{});
    }
};

fn testHookDepth() !void {
    try testing.expectError(error.PgError, pguana.subtransaction(DivZero{}));
    pguana.clearError();
    try testing.expectError(error.PgError, pguana.subtransaction(MissingTruncate{}));
    pguana.clearError();
    return pguana.raise(.raise_exception, "final error", .{});
}

fn testTruncate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a')", .{});
    _ = try conn.exec("TRUNCATE hooks_items", .{});
    const remaining = (try conn.execRowsOne(i64, "SELECT count(*) FROM hooks_items", .{})).?;
    try testing.expectEqual(@as(i64, 0), remaining);
}
