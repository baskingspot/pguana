//! spi: SPI queries, prepared statements, and transactions, shaped like pgrx's
//! spi example.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const pguana = @import("pguana");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const extension = pguana.extension(.{
    .sql = .{
        pguana.sql(
            \\CREATE TABLE spi_example (
            \\    id serial8 NOT NULL PRIMARY KEY,
            \\    title text
            \\);
            \\
            \\INSERT INTO spi_example (title) VALUES ('This is a test');
            \\INSERT INTO spi_example (title) VALUES ('Hello There!');
            \\INSERT INTO spi_example (title) VALUES ('I like pudding');
            \\CREATE TABLE spi_setup (title text);
        ,
            .{ .name = "schema", .bootstrap = true },
        ),
    },
    .functions = .{
        .spi_return_query = pguana.function(spiReturnQuery, .{}),
        .spi_query_random_id = pguana.function(spiQueryRandomId, .{}),
        .spi_query_title = pguana.function(spiQueryTitle, .{
            .args = .{"title"},
        }),
        .spi_query_by_id = pguana.function(spiQueryById, .{
            .args = .{"id"},
        }),
        .spi_insert_title = pguana.function(spiInsertTitle, .{
            .args = .{"title"},
        }),
        .spi_insert_title2 = pguana.function(spiInsertTitle2, .{
            .args = .{"title"},
        }),
        .spi_title_count = pguana.function(spiTitleCount, .{
            .args = .{"prefix"},
        }),
        .spi_delete_titles = pguana.function(spiDeleteTitles, .{
            .args = .{"pattern"},
        }),
        .spi_subtransaction_recover = pguana.function(spiSubtransactionRecover, .{}),
        .spi_subtransaction_insert = pguana.function(spiSubtransactionInsert, .{
            .args = .{"title"},
        }),
        .spi_xact_watch = pguana.function(spiXactWatch, .{}),
        .spi_xact_unwatch = pguana.function(spiXactUnwatch, .{}),
        .spi_xact_reset = pguana.function(spiXactReset, .{}),
        .spi_xact_events = pguana.function(spiXactEvents, .{}),
    },
});

const ClassRow = struct {
    oid: i64,
    name: []const u8,
};

const TitleRow = struct {
    id: i64,
    title: []const u8,
};

fn spiReturnQuery() !pguana.Table(ClassRow) {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(
        ClassRow,
        "SELECT oid::bigint AS oid, relname::text AS name FROM pg_class ORDER BY oid",
        .{},
    );
    return .fromSlice(rows);
}

fn spiQueryRandomId() !?i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return conn.queryOne(i64, "SELECT id FROM spi_example ORDER BY random() LIMIT 1", .{});
}

fn spiQueryTitle(title: []const u8) !?i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return conn.queryOne(i64, "SELECT id FROM spi_example WHERE title = $1", .{title});
}

fn spiQueryById(id: i64) !?[]const u8 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return conn.queryOne(
        ?[]const u8,
        "SELECT title FROM spi_example WHERE id = $1",
        .{id},
    );
}

fn spiInsertTitle(title: []const u8) !?i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return conn.execRowsOne(
        i64,
        "INSERT INTO spi_example (title) VALUES ($1) RETURNING id",
        .{title},
    );
}

fn spiInsertTitle2(title: []const u8) !pguana.Table(TitleRow) {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare(
        "INSERT INTO spi_example (title) VALUES ($1) RETURNING id, title",
        .{[]const u8},
    );
    defer stmt.free();
    const rows = try stmt.execRowsAs(TitleRow, .{title});
    return .fromSlice(rows);
}

fn spiTitleCount(prefix: []const u8) !i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare(
        "SELECT count(*)::bigint FROM spi_example WHERE title LIKE $1",
        .{[]const u8},
    );
    defer stmt.free();
    return (try stmt.queryOne(i64, .{prefix})) orelse 0;
}

fn spiDeleteTitles(pattern: []const u8) !i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const affected = try conn.exec(
        "DELETE FROM spi_example WHERE title LIKE $1",
        .{pattern},
    );
    return @intCast(affected);
}

fn failingInsert() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "INSERT INTO spi_example (title) VALUES ('subtransaction rollback')",
        .{},
    );
    _ = try conn.query("SELECT 1 / 0", .{});
}

fn spiSubtransactionRecover() !i64 {
    pguana.subtransaction(failingInsert) catch |e| {
        if (!pguana.consumeError(e, .division_by_zero)) return e;
    };
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return (try conn.queryOne(
        i64,
        "SELECT count(*)::bigint FROM spi_example WHERE title = 'subtransaction rollback'",
        .{},
    )) orelse 0;
}

const SubtransactionInsert = struct {
    title: []const u8,

    pub fn call(self: SubtransactionInsert) !i64 {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        const id = (try conn.execRowsOne(
            i64,
            "INSERT INTO spi_example (title) VALUES ($1) RETURNING id",
            .{self.title},
        )) orelse return pguana.raise(.internal_error, "INSERT returned no rows", .{});
        return id;
    }
};

fn spiSubtransactionInsert(title: []const u8) !i64 {
    return pguana.subtransaction(SubtransactionInsert{ .title = title });
}

const CallbackKind = enum { xact, subxact };

const CallbackRecord = struct {
    kind: CallbackKind,
    event: []const u8,
    my_subid: pguana.SubTransactionId = .invalid,
    parent_subid: pguana.SubTransactionId = .invalid,
    arg_matched: bool = false,
};

const max_callback_events = 32;
var callback_buffer: [max_callback_events]CallbackRecord = undefined;
var callback_records: std.ArrayList(CallbackRecord) = .initBuffer(&callback_buffer);
var callbacks_registered = false;
var callback_context: u8 = 0;

fn xactEventName(event: pguana.XactEvent) []const u8 {
    return switch (event) {
        .commit => "commit",
        .parallel_commit => "parallel_commit",
        .abort => "abort",
        .parallel_abort => "parallel_abort",
        .prepare => "prepare",
        .pre_commit => "pre_commit",
        .parallel_pre_commit => "parallel_pre_commit",
        .pre_prepare => "pre_prepare",
        else => "unknown",
    };
}

fn subXactEventName(event: pguana.SubXactEvent) []const u8 {
    return switch (event) {
        .start => "start",
        .commit => "commit",
        .abort => "abort",
        .pre_commit => "pre_commit",
        else => "unknown",
    };
}

fn callbackContextMatches(arg: ?*anyopaque) bool {
    const ptr = arg orelse return false;
    return ptr == @as(*anyopaque, @ptrCast(&callback_context));
}

fn recordXactCallback(event: pguana.XactEvent, arg: ?*anyopaque) void {
    callback_records.appendBounded(.{
        .kind = .xact,
        .event = xactEventName(event),
        .arg_matched = callbackContextMatches(arg),
    }) catch return;
}

fn recordSubXactCallback(
    event: pguana.SubXactEvent,
    my_subid: pguana.SubTransactionId,
    parent_subid: pguana.SubTransactionId,
    arg: ?*anyopaque,
) void {
    callback_records.appendBounded(.{
        .kind = .subxact,
        .event = subXactEventName(event),
        .my_subid = my_subid,
        .parent_subid = parent_subid,
        .arg_matched = callbackContextMatches(arg),
    }) catch return;
}

fn watchCallbacks() !void {
    callback_records.clearRetainingCapacity();
    if (callbacks_registered) return;
    try pguana.registerXactCallback(recordXactCallback, &callback_context);
    pguana.registerSubXactCallback(recordSubXactCallback, &callback_context) catch |e| {
        pguana.unregisterXactCallback(recordXactCallback, &callback_context);
        return e;
    };
    callbacks_registered = true;
}

fn unwatchCallbacks() void {
    if (!callbacks_registered) return;
    callbacks_registered = false;
    pguana.unregisterXactCallback(&recordXactCallback, &callback_context);
    pguana.unregisterSubXactCallback(&recordSubXactCallback, &callback_context);
}

fn spiXactWatch() !bool {
    try watchCallbacks();
    return true;
}

fn spiXactUnwatch() bool {
    unwatchCallbacks();
    return true;
}

fn spiXactReset() bool {
    callback_records.clearRetainingCapacity();
    return true;
}

fn spiXactEvents() ![]const u8 {
    var buf: [1024]u8 = undefined;
    var len: usize = 0;
    for (callback_records.items, 0..) |record, index| {
        const prefix = switch (record.kind) {
            .xact => "xact:",
            .subxact => "subxact:",
        };
        const separator = if (index == 0) "" else ",";
        if (len + separator.len + prefix.len + record.event.len > buf.len) break;
        @memcpy(buf[len..][0..separator.len], separator);
        len += separator.len;
        @memcpy(buf[len..][0..prefix.len], prefix);
        len += prefix.len;
        @memcpy(buf[len..][0..record.event.len], record.event);
        len += record.event.len;
    }
    return pguana.allocator.dupe(u8, buf[0..len]);
}

pub const tests = pguana.tests(.{
    .setup = setupOnce,
    .cases = .{
        pguana.case("pg_class table", testSpiReturnQuery, .{}),
        pguana.case("random id", testSpiQueryRandomId, .{}),
        pguana.case("query title", testSpiQueryTitle, .{}),
        pguana.case("query by id", testSpiQueryById, .{}),
        pguana.case("insert returning", testSpiInsertTitle, .{}),
        pguana.case("insert table", testSpiInsertTitle2, .{}),
        pguana.case("prepare", testSpiPrepare, .{}),
        pguana.case("exec", testSpiExec, .{}),
        pguana.case("array params", testSpiArrayParams, .{}),
        pguana.case("null params", testSpiNullParams, .{}),
        pguana.case("param overrides", testSpiParamOverrides, .{}),
        pguana.case("borrow and get", testSpiBorrowAndGet, .{}),
        pguana.case("prepared mismatch", testSpiPreparedMismatch, .{}),
        pguana.case("spi errors", testSpiStatusError, .{}),
        pguana.case("rollback recovers", testSubtransactionRollback, .{}),
        pguana.case("subtransaction commit", testSubtransactionCommit, .{}),
        pguana.case("setup ran once", testSetupVisible, .{}),
        pguana.case("fetches a cursor in batches", testCursorBatches, .{}),
        pguana.case("binds a mutable byte slice", testMutableBytesParam, .{}),
        pguana.case("rejects a mismatched integer width", testWrongIntType, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
        pguana.case("rejects an integer read as text", testWrongTextType, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
        pguana.case("rejects a name read as text", testNameType, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
        pguana.case("rejects an out of range column", testColumnOutOfRange, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "out of range",
            },
        }),
        pguana.case("rejects a swallowed SPI error", testSwallowedSpiError, .{
            .expect_error = .{
                .sqlstate = .unique_violation,
                .message_contains = "duplicate key",
            },
        }),
        pguana.case("subtransaction rolls back a partial insert", testPartialInsert, .{}),
        pguana.case("callbacks see subtransaction rollback", testXactCallbackRollback, .{}),
        pguana.case("callbacks see nested typed ids", testXactCallbackNested, .{}),
        pguana.case(
            "callback unregister matches callback and arg",
            testXactCallbackUnregister,
            .{},
        ),
        pguana.case("finish closes open cursors", testFinishClosesCursors, .{}),
        pguana.case("cannot swallow a query cancel", testCancelRethrows, .{
            .expect_error = .{
                .sqlstate = .query_canceled,
                .message_contains = "user request",
            },
        }),
        pguana.case("two cursors keep their own rows", testTwoCursors, .{}),
        pguana.case("finish skips a rolled-back cursor", testCursorRollbackFinish, .{}),
        pguana.case("original error outranks cleanup errors", testOriginalErrorWins, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "original error",
            },
        }),
        pguana.case("rejects AnyArray of a scalar", testAnyArrayMismatch, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
        pguana.case("reads domains and text-family values", testDomainAndTextFamily, .{}),
        pguana.case("earlier poison survives a failed subtransaction", testPoisonSurvives, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "inner failure",
            },
        }),
        pguana.case("a later error replaces a handled subtransaction error", testStaleError, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "later error",
            },
        }),
        pguana.case("handled subtransaction error does not mask a PG error", testHandledError, .{
            .expect_error = .{
                .sqlstate = .undefined_table,
                .message_contains = "no_such_table",
            },
        }),
        pguana.case("decodes toasted text through the slow path", testToastedText, .{}),
        pguana.case("copies mutable text after finish", testMutableTextCopied, .{}),
        pguana.case("debug rejects stale rows", testStaleRows, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "stale SPI connection handle",
            } else null,
        }),
        pguana.case("debug rejects stale statements", testStaleStmt, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "stale SPI connection handle",
            } else null,
        }),
        pguana.case("debug rejects freed statements", testFreedStmt, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "prepared statement used after free",
            } else null,
        }),
        pguana.case("debug rejects stale cursors", testStaleCursor, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "stale SPI connection handle",
            } else null,
        }),
        pguana.case("debug rejects closed cursors", testClosedCursor, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "cursor fetch after close",
            } else null,
        }),
        pguana.case("debug rejects stale cursor batches", testStaleCursorBatch, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "stale SPI cursor batch",
            } else null,
        }),
        pguana.case("debug rejects row before next", testRowBeforeNext, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "row() called without a current row",
            } else null,
        }),
        pguana.case("debug rejects row after the last next", testRowAfterEnd, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "row() called without a current row",
            } else null,
        }),
        pguana.case("debug rejects out-of-order snapshot end", testSnapshotOutOfOrder, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "snapshot ended out of order",
            } else null,
        }),
    },
});

fn testTwoCursors() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var c1 = try conn.openCursor("SELECT g::bigint FROM generate_series(1, 4) g", .{});
    defer c1.close();
    var c2 = try conn.openCursor("SELECT g::bigint FROM generate_series(10, 14) g", .{});
    defer c2.close();
    var r1 = try c1.fetch(2);
    var r2 = try c2.fetch(2);
    var first: usize = 0;
    while (r1.next()) : (first += 1) {
        try testing.expectEqual(@as(i64, @intCast(first + 1)), try r1.row().get(i64, 0));
    }
    try testing.expectEqual(@as(usize, 2), first);
    var second: usize = 0;
    while (r2.next()) : (second += 1) {
        try testing.expectEqual(@as(i64, @intCast(second + 10)), try r2.row().get(i64, 0));
    }
    try testing.expectEqual(@as(usize, 2), second);
    var r1b = try c1.fetch(2);
    var rest: usize = 0;
    while (r1b.next()) : (rest += 1) {
        try testing.expectEqual(@as(i64, @intCast(rest + 3)), try r1b.row().get(i64, 0));
    }
    try testing.expectEqual(@as(usize, 2), rest);
}

const AlwaysFail = struct {
    pub fn call(_: AlwaysFail) !void {
        return pguana.raise(.raise_exception, "inner failure", .{});
    }
};

fn testPoisonSurvives() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE pguana_uq (k int primary key)", .{});
    _ = conn.exec("INSERT INTO pguana_uq VALUES (1), (1)", .{}) catch 0;
    pguana.subtransaction(AlwaysFail{}) catch |e| switch (e) {
        error.PgError => {},
        error.OutOfMemory => return e,
    };
}

fn testMutableTextCopied() !void {
    var text: []u8 = &.{};
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        var rows = try conn.query("SELECT 'hello'::text", .{});
        try testing.expect(rows.next());
        text = try rows.row().get([]u8, 0);
    }
    try testing.expectEqualStrings("hello", text);
    text[0] = 'H';
    try testing.expectEqualStrings("Hello", text);
}

fn testToastedText() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE pguana_big_text (body text)", .{});
    _ = try conn.exec(
        "INSERT INTO pguana_big_text VALUES (repeat('abc', 40000))",
        .{},
    );
    const body = (try conn.execRowsOne(
        []const u8,
        "SELECT body FROM pguana_big_text",
        .{},
    )).?;
    try testing.expectEqual(@as(usize, 120000), body.len);
    try testing.expectEqualStrings("abc", body[body.len - 3 ..]);
}

fn testHandledError() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    try testing.expectError(error.PgError, pguana.subtransaction(AlwaysFail{}));
    _ = try conn.exec("SELECT * FROM no_such_table", .{});
}

fn testStaleError() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE pguana_uq (k int primary key)", .{});
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(FailingInsert{}),
    );
    return pguana.raise(.raise_exception, "later error", .{});
}

const CursorOpener = struct {
    conn: *pguana.Conn,
    pub fn call(self: CursorOpener) !void {
        _ = try self.conn.openCursor("SELECT 1", .{});
        return pguana.raise(.raise_exception, "rollback cursor", .{});
    }
};

fn testCursorRollbackFinish() !void {
    var conn = try pguana.spi.connect();
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(CursorOpener{ .conn = &conn }),
    );
    pguana.clearError();
    conn.finish();
}

fn cleanupError() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.exec("SELECT 1/0", .{}) catch 0;
}

fn testOriginalErrorWins() !void {
    defer cleanupError();
    return pguana.raise(.raise_exception, "original error", .{});
}

fn testAnyArrayMismatch() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne(pguana.AnyArray, "SELECT 1", .{});
}

fn testDomainAndTextFamily() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE DOMAIN pguana_text_domain AS text", .{});
    const domain = (try conn.execRowsOne(
        []const u8,
        "SELECT 'domain'::pguana_text_domain",
        .{},
    )).?;
    try testing.expectEqualStrings("domain", domain);
    const names = (try conn.queryOne(
        []const []const u8,
        "SELECT ARRAY['a','b']::varchar[]",
        .{},
    )).?;
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("b", names[1]);
    const json = (try conn.queryOne([]const u8, "SELECT '{\"a\":1}'::json", .{})).?;
    try testing.expectEqualStrings("{\"a\":1}", json);
}

fn testCancelRethrows() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = conn.exec("SELECT pg_cancel_backend(pg_backend_pid())", .{}) catch |e| {
        try testing.expect(!pguana.consumeError(e, .query_canceled));
        pguana.clearError();
    };
}

fn testFinishClosesCursors() !void {
    var conn = try pguana.spi.connect();
    _ = try conn.openCursor("SELECT 1", .{});
    conn.finish();
    var check = try pguana.spi.connect();
    defer check.finish();
    const count = (try check.queryOne(
        i64,
        "SELECT count(*) FROM pg_cursors WHERE statement = 'SELECT 1'",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 0), count);
}

const FailingInsert = struct {
    pub fn call(_: FailingInsert) !void {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec("INSERT INTO pguana_uq VALUES (1), (1)", .{});
    }
};

fn testSwallowedSpiError() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE pguana_uq (k int primary key)", .{});
    _ = conn.exec("INSERT INTO pguana_uq VALUES (1), (1)", .{}) catch |e| {
        try testing.expect(!pguana.consumeError(e, .unique_violation));
        pguana.clearError();
    };
}

fn testPartialInsert() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE pguana_uq (k int primary key)", .{});
    try testing.expectError(error.PgError, pguana.subtransaction(FailingInsert{}));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .unique_violation);
    try testing.expect(!pguana.consumeError(error.OutOfMemory, .unique_violation));
    try testing.expect(!pguana.consumeError(error.PgError, .division_by_zero));
    try testing.expect(pguana.currentError().sqlstate == .unique_violation);
    try testing.expect(pguana.consumeError(error.PgError, .unique_violation));
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.consumeError(error.PgError, .unique_violation));
    const count = (try conn.execRowsOne(i64, "SELECT count(*) FROM pguana_uq", .{})).?;
    try testing.expectEqual(@as(i64, 0), count);
}

fn testWrongIntType() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne(i32, "SELECT 5000000000::int8", .{});
}

fn testWrongTextType() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne([]const u8, "SELECT 1", .{});
}

fn testNameType() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne([]const u8, "SELECT current_user", .{});
}

fn testColumnOutOfRange() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows: pguana.Rows = try conn.query("SELECT 1::int4", .{});
    try testing.expect(rows.next());
    _ = try rows.row().get(i32, 5000);
}

fn testMutableBytesParam() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const text = try pguana.allocator.print("hello {s}", .{"spi"});
    const len = (try conn.queryOne(i32, "SELECT length($1)", .{text})).?;
    try testing.expectEqual(@as(i32, 9), len);
}

fn testCursorBatches() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var cursor: pguana.Cursor = try conn.openCursor("SELECT id FROM spi_example ORDER BY id", .{});
    defer cursor.close();
    var first = try cursor.fetch(2);
    var seen: usize = 0;
    while (first.next()) {
        _ = try first.row().get(i64, 0);
        seen += 1;
    }
    try testing.expectEqual(@as(usize, 2), seen);
    var second = try cursor.fetch(10);
    var rest: usize = 0;
    while (second.next()) {
        _ = try second.row().get(i64, 0);
        rest += 1;
    }
    try testing.expectEqual(@as(usize, 1), rest);
    var empty = try cursor.fetch(10);
    try testing.expect(!empty.next());
}

fn setupOnce() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO spi_setup (title) VALUES ($1)", .{"seeded once"});
}

fn testSetupVisible() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const count = (try conn.queryOne(
        i64,
        "SELECT count(*) FROM spi_setup WHERE title = $1",
        .{"seeded once"},
    )) orelse return error.MissingRow;
    try testing.expectEqual(@as(i64, 1), count);
}

fn testSpiReturnQuery() !void {
    var table = try spiReturnQuery();
    var saw_example = false;
    var row_count: usize = 0;
    while (try table.next()) |row| {
        row_count += 1;
        try testing.expect(row.oid > 0);
        if (mem.eql(u8, row.name, "spi_example")) saw_example = true;
    }
    try testing.expect(row_count > 0);
    try testing.expect(saw_example);
}

fn testSpiQueryRandomId() !void {
    const maybe_id = try spiQueryRandomId();
    try testing.expect(maybe_id != null);
    const id = maybe_id.?;
    try testing.expect(id >= 1 and id <= 3);
}

fn testSpiQueryTitle() !void {
    const found = try spiQueryTitle("This is a test");
    try testing.expect(found != null);
    try testing.expectEqual(@as(i64, 1), found.?);
    try testing.expect((try spiQueryTitle("no such title")) == null);
}

fn testSpiQueryById() !void {
    const title = try spiQueryById(1);
    try testing.expect(title != null);
    try testing.expectEqualStrings("This is a test", title.?);
    try testing.expect((try spiQueryById(999)) == null);
}

fn testSpiInsertTitle() !void {
    const maybe_id = try spiInsertTitle("Inserted by test");
    try testing.expect(maybe_id != null);
    const id = maybe_id.?;
    try testing.expect(id > 3);
    // A read-only SPI query keeps the snapshot from the start of this call,
    // so read back the row over the read-write path.
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const title = (try conn.execRowsOne(
        []const u8,
        "SELECT title FROM spi_example WHERE id = $1",
        .{id},
    )).?;
    try testing.expectEqualStrings("Inserted by test", title);
}

fn testSpiInsertTitle2() !void {
    var table = try spiInsertTitle2("Inserted by table test");
    const maybe_row = try table.next();
    try testing.expect(maybe_row != null);
    const row = maybe_row.?;
    try testing.expect(row.id > 3);
    try testing.expectEqualStrings("Inserted by table test", row.title);
    try testing.expect((try table.next()) == null);
}

fn testSpiPrepare() !void {
    try testing.expectEqual(@as(i64, 1), try spiTitleCount("I like%"));
    try testing.expectEqual(@as(i64, 3), try spiTitleCount("%"));
    try testing.expectEqual(@as(i64, 0), try spiTitleCount("no match%"));
}

fn testSpiExec() !void {
    _ = try spiInsertTitle("exec row 1");
    _ = try spiInsertTitle("exec row 2");
    try testing.expectEqual(@as(i64, 2), try spiDeleteTitles("exec row %"));
    try testing.expectEqual(@as(i64, 0), try spiTitleCount("exec row %"));
}

fn testSpiArrayParams() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const ids: []const i64 = &.{ 2, 4, 6 };
    const count = (try conn.queryOne(
        i64,
        "SELECT count(*)::bigint FROM unnest($1::bigint[]) AS x WHERE x >= 4",
        .{ids},
    )).?;
    try testing.expectEqual(@as(i64, 2), count);

    const is_null = (try conn.queryOne(
        bool,
        "SELECT ($1::bigint[] IS NULL)::boolean",
        .{@as(?[]const i64, null)},
    )) orelse false;
    try testing.expect(is_null);
}

fn testSpiNullParams() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const is_null = (try conn.queryOne(
        bool,
        "SELECT ($1::bigint IS NULL)::boolean",
        .{@as(?i64, null)},
    )) orelse false;
    try testing.expect(is_null);
}

fn testSpiParamOverrides() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const big = (try conn.queryOne(
        i64,
        "SELECT $1::bigint",
        .{try pguana.param(.int8, 9000000000)},
    )).?;
    try testing.expectEqual(@as(i64, 9000000000), big);

    const text_matches = (try conn.queryOne(
        bool,
        "SELECT $1::text = 'literal'",
        .{try pguana.param(.text, "literal")},
    )) orelse false;
    try testing.expect(text_matches);

    const literal_matches = (try conn.queryOne(
        bool,
        "SELECT $1::text = 'direct literal'",
        .{"direct literal"},
    )) orelse false;
    try testing.expect(literal_matches);

    const override_null = (try conn.queryOne(
        bool,
        "SELECT ($1::bigint IS NULL)::boolean",
        .{try pguana.param(.int8, null)},
    )) orelse false;
    try testing.expect(override_null);
}

fn testSpiBorrowAndGet() !void {
    var copied: []const u8 = &.{};
    var text_view: pguana.Text = undefined;
    var bytea_view: pguana.Bytea = undefined;
    var array_view: pguana.Array(i64) = undefined;
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        var rows = try conn.query(
            "SELECT 'outlives the connection'::text AS t, 42::bigint AS n, " ++
                "ARRAY[1,2,3]::bigint[] AS a, '\\xdeadbeef'::bytea AS b",
            .{},
        );
        try testing.expect(rows.next());
        const row: pguana.Row = rows.row();
        try testing.expectEqualStrings(
            "outlives the connection",
            try row.borrow([]const u8, 0),
        );
        try testing.expectEqualStrings(
            "outlives the connection",
            try row.borrowByName([]const u8, "t"),
        );
        const borrowed_text = try row.borrowByName(pguana.Text, "t");
        try testing.expectEqualStrings(
            "outlives the connection",
            try borrowed_text.bytes(),
        );
        copied = try row.getByName([]const u8, "t");
        try testing.expectEqualStrings("outlives the connection", copied);
        try testing.expectEqual(@as(i64, 42), try row.getByName(i64, "n"));
        const arr = try row.getByName([]const i64, "a");
        try testing.expectEqual(@as(usize, 3), arr.len);
        try testing.expectEqual(@as(i64, 2), arr[1]);
        text_view = try row.getByName(pguana.Text, "t");
        bytea_view = try row.getByName(pguana.Bytea, "b");
        array_view = try row.getByName(pguana.Array(i64), "a");
        try testing.expectEqualStrings("outlives the connection", try text_view.bytes());
        try testing.expectEqualSlices(
            u8,
            &.{ 0xde, 0xad, 0xbe, 0xef },
            try bytea_view.bytes(),
        );
    }
    try testing.expectEqualStrings("outlives the connection", copied);
    try testing.expectEqualStrings("outlives the connection", try text_view.bytes());
    try testing.expectEqualSlices(u8, &.{ 0xde, 0xad, 0xbe, 0xef }, try bytea_view.bytes());
    try testing.expectEqual(@as(usize, 3), array_view.len());
    try testing.expectEqual(@as(?i64, 3), try array_view.get(2));
}

fn testSpiPreparedMismatch() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt: pguana.Stmt = try conn.prepare("SELECT $1::bigint", .{i64});
    defer stmt.free();
    try testing.expectError(error.PgError, stmt.queryOne(i64, .{@as(i32, 1)}));
    try testing.expect(pguana.currentError().sqlstate == .datatype_mismatch);
    pguana.clearError();
    try testing.expectError(error.PgError, stmt.queryOne(i64, .{}));
    try testing.expect(pguana.currentError().sqlstate == .invalid_parameter_value);
    pguana.clearError();
}

fn testSpiStatusError() !void {
    var conn = try pguana.spi.connect();
    conn.finish();
    const result = conn.query("SELECT 1", .{});
    try testing.expectError(error.PgError, result);
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .internal_error);
    try testing.expect(mem.find(u8, report.message, "SPI query failed") != null);
    try testing.expect(mem.find(u8, report.message, "SPI_ERROR_UNCONNECTED") != null);
    pguana.clearError();
}

fn testSubtransactionRollback() !void {
    const outcome = pguana.subtransaction(failingInsert);
    try testing.expectError(error.PgError, outcome);
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expect(mem.find(u8, report.message, "division by zero") != null);
    pguana.clearError();

    var conn = try pguana.spi.connect();
    defer conn.finish();
    const remaining = (try conn.queryOne(
        i64,
        "SELECT count(*)::bigint FROM spi_example WHERE title = 'subtransaction rollback'",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 0), remaining);

    const alive = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), alive);
}

fn testSubtransactionCommit() !void {
    const id = try pguana.subtransaction(
        SubtransactionInsert{ .title = "committed in subtransaction" },
    );
    try testing.expect(id > 3);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const title = (try conn.execRowsOne(
        []const u8,
        "SELECT title FROM spi_example WHERE id = $1",
        .{id},
    )).?;
    try testing.expectEqualStrings("committed in subtransaction", title);
}

fn expectSubXactEvent(
    record: CallbackRecord,
    event: []const u8,
    my_subid: pguana.SubTransactionId,
    parent_subid: pguana.SubTransactionId,
) !void {
    try testing.expectEqual(CallbackKind.subxact, record.kind);
    try testing.expectEqualStrings(event, record.event);
    try testing.expectEqual(my_subid.value, record.my_subid.value);
    try testing.expectEqual(parent_subid.value, record.parent_subid.value);
    try testing.expect(record.arg_matched);
}

fn testXactCallbackRollback() !void {
    try watchCallbacks();
    defer unwatchCallbacks();
    callback_records.clearRetainingCapacity();

    const outcome = pguana.subtransaction(failingInsert);
    try testing.expectError(error.PgError, outcome);
    try testing.expect(pguana.currentError().sqlstate == .division_by_zero);
    try testing.expect(pguana.consumeError(error.PgError, .division_by_zero));

    var conn = try pguana.spi.connect();
    defer conn.finish();
    const remaining = (try conn.queryOne(
        i64,
        "SELECT count(*)::bigint FROM spi_example WHERE title = 'subtransaction rollback'",
        .{},
    )) orelse 0;
    try testing.expectEqual(@as(i64, 0), remaining);

    try testing.expectEqual(@as(usize, 2), callback_records.items.len);
    const start = callback_records.items[0];
    const abort = callback_records.items[1];
    try testing.expect(start.my_subid.isValid());
    try testing.expect(start.parent_subid.isValid());
    try testing.expect(start.my_subid.value != start.parent_subid.value);
    try expectSubXactEvent(start, "start", start.my_subid, start.parent_subid);
    try expectSubXactEvent(abort, "abort", start.my_subid, start.parent_subid);
}

const InnerFailure = struct {
    pub fn call(_: InnerFailure) !void {
        return pguana.raise(.raise_exception, "inner callback rollback", .{});
    }
};

const OuterWithInner = struct {
    pub fn call(_: OuterWithInner) !void {
        pguana.subtransaction(InnerFailure{}) catch |e| {
            if (!pguana.consumeError(e, .raise_exception)) return e;
        };
    }
};

fn testXactCallbackNested() !void {
    try watchCallbacks();
    defer unwatchCallbacks();
    callback_records.clearRetainingCapacity();

    try pguana.subtransaction(OuterWithInner{});

    try testing.expectEqual(@as(usize, 5), callback_records.items.len);
    const outer_start = callback_records.items[0];
    const inner_start = callback_records.items[1];
    const inner_abort = callback_records.items[2];
    const outer_pre_commit = callback_records.items[3];
    const outer_commit = callback_records.items[4];
    try testing.expect(outer_start.my_subid.isValid());
    try testing.expect(inner_start.my_subid.isValid());
    try testing.expect(inner_start.parent_subid.value == outer_start.my_subid.value);
    try testing.expect(inner_start.my_subid.value != outer_start.my_subid.value);
    try expectSubXactEvent(
        outer_start,
        "start",
        outer_start.my_subid,
        outer_start.parent_subid,
    );
    try expectSubXactEvent(
        inner_start,
        "start",
        inner_start.my_subid,
        outer_start.my_subid,
    );
    try expectSubXactEvent(
        inner_abort,
        "abort",
        inner_start.my_subid,
        outer_start.my_subid,
    );
    try expectSubXactEvent(
        outer_pre_commit,
        "pre_commit",
        outer_start.my_subid,
        outer_start.parent_subid,
    );
    try expectSubXactEvent(
        outer_commit,
        "commit",
        outer_start.my_subid,
        outer_start.parent_subid,
    );
}

const NoopSubtransaction = struct {
    pub fn call(_: NoopSubtransaction) !void {}
};

fn testXactCallbackUnregister() !void {
    try watchCallbacks();
    defer unwatchCallbacks();
    callback_records.clearRetainingCapacity();

    try pguana.subtransaction(NoopSubtransaction{});
    try testing.expectEqual(@as(usize, 3), callback_records.items.len);

    var other_context: u8 = 0;
    pguana.unregisterXactCallback(&recordXactCallback, &other_context);
    pguana.unregisterSubXactCallback(&recordSubXactCallback, &other_context);
    callback_records.clearRetainingCapacity();
    try pguana.subtransaction(NoopSubtransaction{});
    try testing.expectEqual(@as(usize, 3), callback_records.items.len);

    unwatchCallbacks();
    callback_records.clearRetainingCapacity();
    try pguana.subtransaction(NoopSubtransaction{});
    try testing.expectEqual(@as(usize, 0), callback_records.items.len);
}

fn testStaleRows() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query("SELECT 1::int", .{});
    conn.finish();
    _ = rows.next();
}

fn testStaleStmt() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare("SELECT 1::int", .{});
    conn.finish();
    _ = try stmt.exec(.{});
}

fn testFreedStmt() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare("SELECT 1::int", .{});
    stmt.free();
    _ = try stmt.exec(.{});
}

fn testStaleCursor() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var cursor = try conn.openCursor("SELECT generate_series(1, 3)", .{});
    conn.finish();
    _ = try cursor.fetch(1);
}

fn testClosedCursor() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var cursor = try conn.openCursor("SELECT generate_series(1, 3)", .{});
    cursor.close();
    _ = try cursor.fetch(1);
}

fn testStaleCursorBatch() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var cursor = try conn.openCursor("SELECT generate_series(1, 6)", .{});
    defer cursor.close();
    var first = try cursor.fetch(2);
    _ = try cursor.fetch(2);
    _ = first.next();
}

fn testRowBeforeNext() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query("SELECT 1::int", .{});
    _ = rows.row();
}

fn testSnapshotOutOfOrder() !void {
    if (comptime !runtime_safety) return;
    var first = pguana.freshSnapshot();
    var second = pguana.freshSnapshot();
    defer second.end();
    first.end();
}

fn testRowAfterEnd() !void {
    if (comptime !runtime_safety) return;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query("SELECT 1::int", .{});
    _ = rows.next();
    _ = rows.next();
    _ = rows.row();
}
