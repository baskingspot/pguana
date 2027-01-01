//! walinspect: read the live cluster's WAL into SQL rows with pguana.wal.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const extension = pguana.extension(.{
    .functions = .{
        .wal_current_lsn = pguana.function(walCurrentLsn, .{}),
        .wal_records = pguana.function(walRecords, .{
            .args = .{ "start_lsn", "end_lsn" },
        }),
    },
    .sql = .{
        pguana.sql(
            "CREATE TABLE wal_items (id bigserial PRIMARY KEY, note text);",
            .{ .name = "wal_items", .bootstrap = true },
        ),
    },
});

fn walCurrentLsn() pguana.Lsn {
    return pguana.wal.currentLsn();
}

const WalRow = struct {
    lsn: pguana.Lsn,
    end_lsn: pguana.Lsn,
    xid: pguana.Xid,
    rmgr: ?[]const u8,
    record_type: ?[]const u8,
    description: []const u8,
    main_len: i64,
    blocks: i64,
};

fn walRecords(start_lsn: pguana.Lsn, end_lsn: pguana.Lsn) !pguana.Table(WalRow) {
    const gpa = pguana.allocator;
    var rows: std.ArrayList(WalRow) = .empty;
    if (start_lsn.value < end_lsn.value) {
        var reader: pguana.wal.Reader = try .init(.{ .start_lsn = start_lsn });
        defer reader.deinit();
        while (try reader.next()) |record| {
            if (record.lsn.value >= end_lsn.value) break;
            var blocks: i64 = 0;
            var iterator = record.blocks();
            while (iterator.next()) |_| blocks += 1;
            try rows.append(gpa, .{
                .lsn = record.lsn,
                .end_lsn = record.end_lsn,
                .xid = record.xid,
                .rmgr = record.rmgrName(),
                .record_type = record.recordType(),
                .description = try record.description(),
                .main_len = @intCast(record.main_data.len),
                .blocks = blocks,
            });
        }
    }
    return .fromSlice(try rows.toOwnedSlice(gpa));
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("current lsn is set", testCurrentLsn, .{}),
        pguana.case("reads heap records", testHeapRecords, .{}),
        pguana.case("bad start lsn is rejected", testBadStart, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "first WAL page",
            },
        }),
        pguana.case("debug rejects a stale WAL record", testStaleRecord, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "stale WAL record",
            } else null,
        }),
    },
});

fn testCurrentLsn() !void {
    const lsn = pguana.wal.currentLsn();
    try testing.expect(lsn.value > 0);
}

fn testHeapRecords() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const start = pguana.wal.currentLsn();
    _ = try conn.exec("INSERT INTO wal_items (note) VALUES ('wal test')", .{});
    _ = try conn.queryOne(pguana.Lsn, "SELECT pg_switch_wal()", .{});
    const end = pguana.wal.currentLsn();
    try testing.expect(end.value >= start.value);
    var table = try walRecords(start, end);
    var saw_heap = false;
    while (try table.next()) |row| {
        if (row.rmgr) |name| {
            if (std.mem.eql(u8, name, "Heap")) {
                // walRecords has already closed the reader and its scratch context.
                if (std.mem.startsWith(u8, row.record_type orelse "", "INSERT")) {
                    try testing.expectStringStartsWith(row.description, "off:");
                    saw_heap = true;
                }
                try testing.expect(row.record_type != null);
                try testing.expect(row.blocks > 0 or row.main_len > 0);
            }
        }
    }
    try testing.expect(saw_heap);
}

fn testBadStart() !void {
    _ = try walRecords(.{ .value = 0 }, .{ .value = 100 });
}

fn testStaleRecord() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const start = pguana.wal.currentLsn();
    _ = try conn.exec("INSERT INTO wal_items (note) VALUES ('wal stale debug')", .{});
    _ = try conn.queryOne(pguana.Lsn, "SELECT pg_switch_wal()", .{});
    var record: ?pguana.wal.Record = null;
    {
        var reader: pguana.wal.Reader = try .init(.{ .start_lsn = start });
        defer reader.deinit();
        record = try reader.next();
    }
    const stale = record orelse return pguana.raise(
        .internal_error,
        "no WAL record found for stale check",
        .{},
    );
    _ = try stale.description();
}
