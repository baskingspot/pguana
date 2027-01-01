//! executor: observe relation privileges through PostgreSQL's
//! `ExecutorCheckPerms_hook`.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .executor_reset = pguana.function(executorReset, .{}),
        .executor_events = pguana.function(executorEvents, .{}),
        .executor_ranges = pguana.function(executorRanges, .{}),
    },
    .init = init,
});

fn init() void {
    pguana.hooks.executor_check_perms.set(checkPermissions);
}

const max_records = 128;

const RecordedEvent = struct {
    relation: pguana.Oid,
    operation: pguana.RelationOperation,
    check_as_user: ?pguana.Oid,
    inherits: bool,
    ereport_on_violation: bool,
};

const RecordedRange = struct {
    kind: pguana.RangeKind,
    relation: ?pguana.Oid,
    permission_index: ?u32,
};

var event_buffer: [max_records]RecordedEvent = undefined;
var recorded_events: std.ArrayList(RecordedEvent) = .initBuffer(&event_buffer);
var range_buffer: [max_records]RecordedRange = undefined;
var recorded_ranges: std.ArrayList(RecordedRange) = .initBuffer(&range_buffer);

const DenyRule = struct {
    relation: pguana.Oid,
    operation: pguana.RelationOperation,
};

/// Tests set a rule to exercise the deny and non-throwing paths.
var deny_rule: ?DenyRule = null;

fn checkPermissions(
    args: *const pguana.ExecutorCheckPermsArgs,
) pguana.Error!pguana.PermissionDecision {
    var denied: ?pguana.PermissionEvent = null;
    var events = try args.events();
    while (events.next()) |event| {
        recordEvent(event, args.ereport_on_violation);
        if (denied == null and shouldDeny(event)) denied = event;
    }
    var entries = try args.rangeTable();
    var ranges = entries.iterator();
    while (ranges.next()) |entry| recordRange(entry);
    if (denied) |event| {
        var detail_buf: [160]u8 = undefined;
        const detail = std.mem.print(&detail_buf, "relation oid {d} requires {s}", .{
            event.relation.value,
            @tagName(event.operation),
        }) catch "relation privilege denied by the example";
        return args.deny("executor example denied the relation privilege", .{ .detail = detail });
    }
    return .allow;
}

fn shouldDeny(event: pguana.PermissionEvent) bool {
    const rule = deny_rule orelse return false;
    return event.relation.value == rule.relation.value and event.operation == rule.operation;
}

fn recordEvent(event: pguana.PermissionEvent, ereport_on_violation: bool) void {
    recorded_events.appendBounded(.{
        .relation = event.relation,
        .operation = event.operation,
        .check_as_user = event.check_as_user,
        .inherits = event.inherits,
        .ereport_on_violation = ereport_on_violation,
    }) catch return;
}

fn recordRange(entry: pguana.RangeTableEntry) void {
    recorded_ranges.appendBounded(.{
        .kind = entry.kind(),
        .relation = entry.relation(),
        .permission_index = entry.permissionIndex(),
    }) catch return;
}

const EventRow = struct {
    relation: pguana.Oid,
    operation: []const u8,
    check_as_user: ?pguana.Oid,
    inherits: bool,
    ereport_on_violation: bool,
};

fn executorReset() i64 {
    const count: i64 = @intCast(recorded_events.items.len);
    recorded_events.clearRetainingCapacity();
    recorded_ranges.clearRetainingCapacity();
    return count;
}

fn executorEvents() !pguana.Table(EventRow) {
    const rows = try pguana.allocator.alloc(EventRow, recorded_events.items.len);
    for (recorded_events.items, 0..) |record, index| {
        rows[index] = .{
            .relation = record.relation,
            .operation = @tagName(record.operation),
            .check_as_user = record.check_as_user,
            .inherits = record.inherits,
            .ereport_on_violation = record.ereport_on_violation,
        };
    }
    return .fromSlice(rows);
}

const RangeRow = struct {
    kind: []const u8,
    relation: ?pguana.Oid,
    permission_index: ?i32,
};

fn executorRanges() !pguana.Table(RangeRow) {
    const rows = try pguana.allocator.alloc(RangeRow, recorded_ranges.items.len);
    for (recorded_ranges.items, 0..) |record, index| {
        const kind: []const u8 = std.enums.tagName(pguana.RangeKind, record.kind) orelse "unknown";
        rows[index] = .{
            .kind = kind,
            .relation = record.relation,
            .permission_index = if (record.permission_index) |value|
                @as(i32, @intCast(value))
            else
                null,
        };
    }
    return .fromSlice(rows);
}

const RunSql = struct {
    sql: []const u8,

    pub fn call(self: RunSql) pguana.Error!void {
        return run(self.sql);
    }
};

fn run(sql: []const u8) pguana.Error!void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(sql, .{});
}

fn qualified(schema: []const u8, table: []const u8) ![]const u8 {
    return pguana.allocator.print("{s}.{s}", .{ schema, table });
}

fn relationOid(name: []const u8) !pguana.Oid {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const oid = try conn.queryOne(pguana.Oid, "SELECT to_regclass($1)::oid", .{name});
    return oid orelse pguana.raiseFmt(.undefined_table, "no relation named {s}", .{name});
}

fn createTable(schema: []const u8, table: []const u8, columns: []const u8) !pguana.Oid {
    try run(try pguana.allocator.print("CREATE SCHEMA IF NOT EXISTS {s}", .{schema}));
    try run(try pguana.allocator.print(
        "CREATE TABLE {s}.{s} ({s})",
        .{ schema, table, columns },
    ));
    return relationOid(try qualified(schema, table));
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("observes read insert update delete", testReadInsertUpdateDelete, .{}),
        pguana.case(
            "separates permission info from range table",
            testSeparatesPermissionsFromRangeTable,
            .{},
        ),
        pguana.case("denies with insufficient privilege", testDeniesWithInsufficientPrivilege, .{}),
        pguana.case("keeps core checks before hook", testCoreCheckRunsBeforeHook, .{}),
        pguana.case(
            "returns false without throwing when report is off",
            testReturnsFalseOnNonThrowingCheck,
            .{},
        ),
        pguana.case("remove stops observation", testRemoveStopsObservation, .{}),
    },
});

fn testReadInsertUpdateDelete() !void {
    const oid = try createTable("executor_dml", "items", "id integer, label text");
    _ = executorReset();
    const name = try qualified("executor_dml", "items");
    const insert_sql = try pguana.allocator.print("INSERT INTO {s} VALUES (1, 'a')", .{name});
    const select_sql = try pguana.allocator.print("SELECT count(*) FROM {s}", .{name});
    const update_sql = try pguana.allocator.print("UPDATE {s} SET label = 'b'", .{name});
    const delete_sql = try pguana.allocator.print("DELETE FROM {s}", .{name});
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec(insert_sql, .{});
        _ = try conn.queryOne(i64, select_sql, .{});
        _ = try conn.exec(update_sql, .{});
        _ = try conn.exec(delete_sql, .{});
    }
    var seen_read = false;
    var seen_insert = false;
    var seen_update = false;
    var seen_delete = false;
    for (recorded_events.items) |event| {
        try testing.expectEqual(oid, event.relation);
        try testing.expect(event.check_as_user == null);
        try testing.expect(event.ereport_on_violation);
        switch (event.operation) {
            .read => {
                try testing.expect(event.inherits);
                seen_read = true;
            },
            .insert => {
                try testing.expect(!event.inherits);
                seen_insert = true;
            },
            .update => seen_update = true,
            .delete => seen_delete = true,
        }
    }
    try testing.expect(seen_read);
    try testing.expect(seen_insert);
    try testing.expect(seen_update);
    try testing.expect(seen_delete);

    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(
        EventRow,
        "SELECT relation, operation, check_as_user, inherits, ereport_on_violation " ++
            "FROM executor_events()",
        .{},
    );
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("insert", rows[0].operation);
    try testing.expectEqualStrings("read", rows[1].operation);
    try testing.expectEqualStrings("update", rows[2].operation);
    try testing.expectEqualStrings("delete", rows[3].operation);
}

fn testSeparatesPermissionsFromRangeTable() !void {
    const left = try createTable("executor_join", "left_items", "id integer");
    const right = try createTable("executor_join", "right_items", "id integer");
    _ = executorReset();
    try run("SELECT count(*) FROM executor_join.left_items AS l " ++
        "JOIN executor_join.right_items AS r ON l.id = r.id");
    var left_event = false;
    var right_event = false;
    var event_count: usize = 0;
    for (recorded_events.items) |event| {
        try testing.expectEqual(pguana.RelationOperation.read, event.operation);
        if (event.relation.value == left.value) left_event = true;
        if (event.relation.value == right.value) right_event = true;
        event_count += 1;
    }
    try testing.expect(left_event);
    try testing.expect(right_event);
    try testing.expectEqual(@as(usize, 2), event_count);

    var join_entry = false;
    var left_entry = false;
    var right_entry = false;
    for (recorded_ranges.items) |entry| {
        switch (entry.kind) {
            .join => {
                join_entry = true;
                try testing.expect(entry.relation == null);
                try testing.expect(entry.permission_index == null);
            },
            .relation => {
                try testing.expect(entry.permission_index != null);
                const relation = entry.relation orelse return error.MissingRelation;
                if (relation.value == left.value) left_entry = true;
                if (relation.value == right.value) right_entry = true;
            },
            else => {},
        }
    }
    try testing.expect(join_entry);
    try testing.expect(left_entry);
    try testing.expect(right_entry);
    try testing.expect(recorded_ranges.items.len > event_count);

    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(
        RangeRow,
        "SELECT kind, relation, permission_index FROM executor_ranges()",
        .{},
    );
    try testing.expect(rows.len >= recorded_ranges.items.len);
}

fn testDeniesWithInsufficientPrivilege() !void {
    const oid = try createTable("executor_deny", "items", "id integer, label text");
    _ = executorReset();
    deny_rule = .{ .relation = oid, .operation = .read };
    defer deny_rule = null;
    const name = try qualified("executor_deny", "items");
    const sql = try pguana.allocator.print("SELECT label FROM {s}", .{name});
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(RunSql{ .sql = sql }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .insufficient_privilege);
    try testing.expectEqualStrings(
        "executor example denied the relation privilege",
        report.message,
    );
    try testing.expect(std.mem.find(u8, report.detail, "requires read") != null);
    pguana.clearError();
    var recorded = false;
    for (recorded_events.items) |event| {
        if (event.relation.value == oid.value and event.operation == .read) {
            recorded = true;
            try testing.expect(event.ereport_on_violation);
        }
    }
    try testing.expect(recorded);
}

fn testCoreCheckRunsBeforeHook() !void {
    const oid = try createTable("executor_core", "items", "id integer");
    _ = executorReset();
    try run("CREATE ROLE executor_core_reader");
    try run("GRANT USAGE ON SCHEMA executor_core TO executor_core_reader");
    try run("SET ROLE executor_core_reader");
    const name = try qualified("executor_core", "items");
    const sql = try pguana.allocator.print("SELECT id FROM {s}", .{name});
    const attempt = pguana.subtransaction(RunSql{ .sql = sql });
    try run("RESET ROLE");
    try testing.expectError(error.PgError, attempt);
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .insufficient_privilege);
    try testing.expect(
        std.mem.find(u8, report.message, "permission denied for table") != null,
    );
    pguana.clearError();
    for (recorded_events.items) |event| {
        try testing.expect(event.relation.value != oid.value);
    }
}

fn testReturnsFalseOnNonThrowingCheck() !void {
    const child = try createTable("executor_ri", "children", "parent_id integer");
    _ = try createTable("executor_ri", "parents", "id integer PRIMARY KEY");
    _ = executorReset();
    deny_rule = .{ .relation = child, .operation = .read };
    defer deny_rule = null;
    try run("ALTER TABLE executor_ri.children " ++
        "ADD CONSTRAINT executor_ri_children_fk " ++
        "FOREIGN KEY (parent_id) REFERENCES executor_ri.parents (id)");
    var saw_non_throwing = false;
    for (recorded_events.items) |event| {
        if (event.relation.value == child.value and event.operation == .read) {
            try testing.expect(!event.ereport_on_violation);
            saw_non_throwing = true;
        }
    }
    try testing.expect(saw_non_throwing);
    try testing.expect(pguana.currentError().sqlstate == null);
}

fn testRemoveStopsObservation() !void {
    _ = try createTable("executor_remove", "items", "id integer");
    _ = executorReset();
    defer pguana.hooks.executor_check_perms.set(checkPermissions);
    pguana.hooks.executor_check_perms.remove();
    const name = try qualified("executor_remove", "items");
    const sql = try pguana.allocator.print("SELECT id FROM {s}", .{name});
    try run(sql);
    try testing.expectEqual(@as(usize, 0), recorded_events.items.len);
    pguana.hooks.executor_check_perms.set(checkPermissions);
    try run(sql);
    try testing.expect(recorded_events.items.len > 0);
}
