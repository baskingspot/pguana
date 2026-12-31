//! audit: an audit log extension built from a trigger, SPI, and a table
//! function.

const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .audit_trigger = pguana.function(auditTrigger, .{
            .strict = .not_strict,
        }),
        .audit_changes_for = pguana.function(auditChangesFor, .{
            .args = .{"table_name"},
        }),
        .audit_clear = pguana.function(auditClear, .{}),
    },
    .sql = .{
        pguana.sql(
            \\CREATE SCHEMA audit;
            \\
            \\CREATE TABLE audit.log (
            \\    id bigserial PRIMARY KEY,
            \\    table_name text NOT NULL,
            \\    op text NOT NULL,
            \\    old_row text,
            \\    new_row text,
            \\    at timestamptz NOT NULL DEFAULT now()
            \\);
            \\
            \\CREATE TABLE public.items (
            \\    id bigserial PRIMARY KEY,
            \\    name text NOT NULL,
            \\    qty integer NOT NULL DEFAULT 0
            \\);
        , .{ .name = "audit_schema", .bootstrap = true }),
        pguana.sql(
            \\CREATE TRIGGER audit_changes
            \\    AFTER INSERT OR UPDATE OR DELETE ON public.items
            \\    FOR EACH ROW EXECUTE FUNCTION audit_trigger();
        , .{ .name = "audit_changes" }),
    },
});

/// AFTER INSERT OR UPDATE OR DELETE row trigger on public.items: write one
/// audit.log row per change through SPI.
fn auditTrigger(trigger: pguana.Trigger) !pguana.TriggerResult {
    const gpa = pguana.allocator;
    const schema = try trigger.relationSchema();
    const table_name: []const u8 = try gpa.print("{s}.{s}", .{ schema, trigger.relationName() });
    const op: []const u8 = switch (trigger.operation()) {
        .insert => "insert",
        .update => "update",
        .delete => "delete",
        .truncate => "truncate",
    };
    const old_row: ?[]const u8 = if (trigger.old()) |old| try rowText(old, gpa) else null;
    const new_row: ?[]const u8 = if (trigger.new()) |new| try rowText(new, gpa) else null;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "INSERT INTO audit.log (table_name, op, old_row, new_row) " ++
            "VALUES ($1, $2, $3, $4)",
        .{ table_name, op, old_row, new_row },
    );
    return .returnNull();
}

fn rowText(tuple: pguana.TriggerTuple, gpa: Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const natts: usize = @intCast(tuple.desc.*.natts);
    var i: usize = 0;
    while (i < natts) : (i += 1) {
        const attr = pguana.raw.TupleDescAttr(tuple.desc, @intCast(i));
        if (attr == null) continue;
        if (attr.*.attisdropped) continue;
        if (out.items.len > 0) try out.appendSlice(gpa, ", ");
        const name = mem.sliceTo(&attr.*.attname.data, 0);
        try out.appendSlice(gpa, name);
        try out.appendSlice(gpa, "=");
        const value = try pguana.guard.call(pguana.raw.SPI_getvalue, .{
            tuple.tuple,
            tuple.desc,
            @as(c_int, @intCast(i + 1)),
        });
        if (value == null) {
            try out.appendSlice(gpa, "NULL");
        } else {
            try out.appendSlice(gpa, mem.span(@as([*:0]const u8, @ptrCast(value))));
        }
    }
    return out.toOwnedSlice(gpa);
}

const ChangeRow = struct {
    op: []const u8,
    old_row: ?[]const u8,
    new_row: ?[]const u8,
};

/// The audit.log rows for one table, oldest first.
fn auditChangesFor(tableName: []const u8) !pguana.Table(ChangeRow) {
    // Pin the allocator to the caller's context: SPI_connect switches
    // CurrentMemoryContext, and its context dies at conn.finish().
    const gpa = pguana.contextAllocator(pguana.currentContext());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT op, old_row, new_row FROM audit.log " ++
            "WHERE table_name = $1 ORDER BY id",
        .{tableName},
    );
    var out: std.ArrayList(ChangeRow) = .empty;
    while (rows.next()) {
        const row = rows.row();
        try out.append(gpa, .{
            .op = try row.get([]const u8, 0),
            .old_row = try row.get(?[]const u8, 1),
            .new_row = try row.get(?[]const u8, 2),
        });
    }
    return .fromSlice(try out.toOwnedSlice(gpa));
}

/// Delete every audit.log row and return the count.
fn auditClear() !i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const removed = try conn.exec("DELETE FROM audit.log", .{});
    return @intCast(removed);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("records inserts and updates", testRecordsInsertUpdate, .{}),
        pguana.case("records deletes", testRecordsDelete, .{}),
        pguana.case("filters changes by table", testFiltersByTable, .{}),
        pguana.case("clears the log", testClear, .{}),
    },
});

fn collectChanges(tableName: []const u8) ![]ChangeRow {
    const gpa = pguana.contextAllocator(pguana.currentContext());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.execRows(
        "SELECT op, old_row, new_row FROM audit_changes_for($1)",
        .{tableName},
    );
    var out: std.ArrayList(ChangeRow) = .empty;
    while (rows.next()) {
        const row = rows.row();
        try out.append(gpa, .{
            .op = try row.get([]const u8, 0),
            .old_row = try row.get(?[]const u8, 1),
            .new_row = try row.get(?[]const u8, 2),
        });
    }
    const slice = try out.toOwnedSlice(gpa);
    return slice;
}

fn testRecordsInsertUpdate() !void {
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec(
            "INSERT INTO items (id, name, qty) VALUES (1, 'Widget', 3)",
            .{},
        );
        _ = try conn.exec("UPDATE items SET qty = 5 WHERE id = 1", .{});
    }
    const changes = try collectChanges("public.items");
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqualStrings("insert", changes[0].op);
    try testing.expect(changes[0].old_row == null);
    try testing.expectEqualStrings("id=1, name=Widget, qty=3", changes[0].new_row.?);
    try testing.expectEqualStrings("update", changes[1].op);
    try testing.expectEqualStrings("id=1, name=Widget, qty=3", changes[1].old_row.?);
    try testing.expectEqualStrings("id=1, name=Widget, qty=5", changes[1].new_row.?);
}

fn testRecordsDelete() !void {
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec(
            "INSERT INTO items (id, name, qty) VALUES (2, 'Gadget', 1)",
            .{},
        );
        _ = try conn.exec("DELETE FROM items WHERE id = 2", .{});
    }
    const changes = try collectChanges("public.items");
    try testing.expectEqual(@as(usize, 2), changes.len);
    try testing.expectEqualStrings("insert", changes[0].op);
    try testing.expectEqualStrings("delete", changes[1].op);
    try testing.expectEqualStrings("id=2, name=Gadget, qty=1", changes[1].old_row.?);
    try testing.expect(changes[1].new_row == null);
}

fn testFiltersByTable() !void {
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec(
            "INSERT INTO items (id, name, qty) VALUES (4, 'Thing', 1)",
            .{},
        );
        _ = try conn.exec(
            "INSERT INTO audit.log (table_name, op, old_row, new_row) " ++
                "VALUES ('public.other', 'mystery', NULL, 'x')",
            .{},
        );
    }
    const other = try collectChanges("public.other");
    try testing.expectEqual(@as(usize, 1), other.len);
    try testing.expectEqualStrings("mystery", other[0].op);
    try testing.expect(other[0].old_row == null);
    try testing.expectEqualStrings("x", other[0].new_row.?);

    const items = try collectChanges("public.items");
    try testing.expectEqual(@as(usize, 1), items.len);
    try testing.expectEqualStrings("insert", items[0].op);
}

fn testClear() !void {
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec(
            "INSERT INTO items (id, name, qty) VALUES (3, 'Doohickey', 2)",
            .{},
        );
    }
    try testing.expectEqual(@as(i64, 1), try auditClear());
    const changes = try collectChanges("public.items");
    try testing.expectEqual(@as(usize, 0), changes.len);
}
