//! triggers: trigger functions from Zig, shaped like pgrx's triggers example.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .trigger_example = pguana.function(triggerExample, .{
            .strict = .not_strict,
        }),
        .trigger_update = pguana.function(triggerUpdate, .{
            .strict = .not_strict,
        }),
        .trigger_guard = pguana.function(triggerGuard, .{
            .strict = .not_strict,
        }),
    },
    .sql = .{
        pguana.sql(
            \\CREATE TABLE test (
            \\    id bigserial PRIMARY KEY,
            \\    title varchar(50),
            \\    description text,
            \\    payload jsonb
            \\);
        , .{ .name = "test", .bootstrap = true }),
        pguana.sql(
            \\CREATE TRIGGER test_trigger
            \\    BEFORE INSERT ON test
            \\    FOR EACH ROW EXECUTE FUNCTION trigger_example();
        , .{ .name = "test_trigger" }),
        pguana.sql(
            \\CREATE TRIGGER test_update_trigger
            \\    BEFORE UPDATE ON test
            \\    FOR EACH ROW EXECUTE FUNCTION trigger_update(' (updated)');
        , .{ .name = "test_update_trigger" }),
        pguana.sql(
            \\CREATE TRIGGER test_delete_trigger
            \\    BEFORE DELETE ON test
            \\    FOR EACH ROW EXECUTE FUNCTION trigger_guard('Keep');
        , .{ .name = "test_delete_trigger" }),
    },
});

/// BEFORE INSERT row trigger: rewrite a Fox title to Bear.
fn triggerExample(trigger: pguana.Trigger) !pguana.TriggerResult {
    if (trigger.when() != .before or trigger.level() != .row or
        trigger.operation() != .insert)
    {
        return .returnNull();
    }
    var tuple = trigger.new() orelse return .skip();
    const title = try tuple.getByName(?[]const u8, "title");
    if (title) |value| {
        if (mem.eql(u8, value, "Fox")) {
            tuple = try tuple.setByName([]const u8, "title", "Bear");
        }
    }
    return .returnNew(tuple);
}

/// BEFORE UPDATE row trigger: append the first trigger argument to the title
/// when OLD and NEW differ.
fn triggerUpdate(trigger: pguana.Trigger) !pguana.TriggerResult {
    if (trigger.when() != .before or trigger.level() != .row or
        trigger.operation() != .update)
    {
        return .returnNull();
    }
    var new_tuple = trigger.new() orelse return .returnNull();
    const old_tuple = trigger.old() orelse return .returnNull();
    const old_title = try old_tuple.getByName(?[]const u8, "title");
    const new_title = try new_tuple.getByName(?[]const u8, "title");
    if (!optionalEql(old_title, new_title)) {
        const suffix = trigger.args().get(0) orelse "";
        if (suffix.len > 0) {
            if (new_title) |title| {
                const updated = try pguana.allocator.print("{s}{s}", .{ title, suffix });
                new_tuple = try new_tuple.setByName([]const u8, "title", updated);
            }
        }
    }
    return .returnNew(new_tuple);
}

/// BEFORE DELETE row trigger: skip rows whose title matches the first
/// trigger argument; let the rest through.
fn triggerGuard(trigger: pguana.Trigger) !pguana.TriggerResult {
    if (trigger.when() != .before or trigger.level() != .row or
        trigger.operation() != .delete)
    {
        return .returnNull();
    }
    const old_tuple = trigger.old() orelse return .skip();
    const title = try old_tuple.getByName(?[]const u8, "title");
    if (trigger.args().get(0)) |locked| {
        if (title) |value| {
            if (mem.eql(u8, value, locked)) return .skip();
        }
    }
    return .returnOld(old_tuple);
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return mem.eql(u8, a.?, b.?);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("rewrites Fox to Bear", testFoxToBear, .{}),
        pguana.case("leaves other titles alone", testOtherTitle, .{}),
        pguana.case("leaves a NULL title alone", testNullTitle, .{}),
        pguana.case("update appends the trigger argument", testUpdateSuffix, .{}),
        pguana.case("update leaves an unchanged title alone", testUpdateUnchanged, .{}),
        pguana.case("delete skips the locked title", testDeleteGuard, .{}),
        pguana.case("delete removes other titles", testDeleteOther, .{}),
    },
});

fn testFoxToBear() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.execRows(
        "INSERT INTO test (id, title, description, payload) " ++
            "VALUES (1, 'Fox', 'a fox', '{\"kind\":\"fox\"}') " ++
            "RETURNING title, description, payload->>'kind'",
        .{},
    );
    try testing.expect(rows.next());
    const row = rows.row();
    try testing.expectEqualStrings("Bear", try row.get([]const u8, 0));
    try testing.expectEqualStrings("a fox", try row.get([]const u8, 1));
    try testing.expectEqualStrings("fox", try row.get([]const u8, 2));
}

fn testOtherTitle() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.execRows(
        "INSERT INTO test (id, title, description) VALUES (1, 'Goat', 'a goat') " ++
            "RETURNING title",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expectEqualStrings("Goat", try rows.row().get([]const u8, 0));
}

fn testNullTitle() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.execRows(
        "INSERT INTO test (id, title, description) VALUES (1, NULL, 'no title') " ++
            "RETURNING title",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expect((try rows.row().get(?[]const u8, 0)) == null);
}

fn testUpdateSuffix() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "INSERT INTO test (id, title, description) VALUES (1, 'Goat', 'a goat')",
        .{},
    );
    var rows = try conn.execRows(
        "UPDATE test SET title = 'Elk' WHERE id = 1 RETURNING title",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expectEqualStrings("Elk (updated)", try rows.row().get([]const u8, 0));
}

fn testUpdateUnchanged() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "INSERT INTO test (id, title, description) VALUES (1, 'Goat', 'before')",
        .{},
    );
    var rows = try conn.execRows(
        "UPDATE test SET description = 'after' WHERE id = 1 RETURNING title, description",
        .{},
    );
    try testing.expect(rows.next());
    const row = rows.row();
    try testing.expectEqualStrings("Goat", try row.get([]const u8, 0));
    try testing.expectEqualStrings("after", try row.get([]const u8, 1));
}

fn testDeleteGuard() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "INSERT INTO test (id, title, description) VALUES (1, 'Keep', 'stay')",
        .{},
    );
    const removed = try conn.exec("DELETE FROM test WHERE id = 1", .{});
    try testing.expectEqual(@as(u64, 0), removed);
    var rows = try conn.execRows("SELECT count(*) FROM test WHERE id = 1", .{});
    try testing.expect(rows.next());
    try testing.expectEqual(@as(i64, 1), try rows.row().get(i64, 0));
}

fn testDeleteOther() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "INSERT INTO test (id, title, description) VALUES (1, 'Drop', 'go')",
        .{},
    );
    const removed = try conn.exec("DELETE FROM test WHERE id = 1", .{});
    try testing.expectEqual(@as(u64, 1), removed);
    var rows = try conn.execRows("SELECT count(*) FROM test WHERE id = 1", .{});
    try testing.expect(rows.next());
    try testing.expectEqual(@as(i64, 0), try rows.row().get(i64, 0));
}
