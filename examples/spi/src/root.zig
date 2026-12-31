//! spi: SPI queries, prepared statements, and transactions, shaped like pgrx's
//! spi example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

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
        .spi_query_random_id = pguana.function(spiQueryRandomId, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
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
    const rows = try stmt.queryAs(TitleRow, .{title});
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
    pguana.txn.subtransaction(failingInsert) catch |e| {
        if (e != error.PgError) return e;
    };
    pguana.err.clear();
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
        )) orelse return pguana.err.raise(.internal_error, "INSERT returned no rows", .{});
        return id;
    }
};

fn spiSubtransactionInsert(title: []const u8) !i64 {
    return pguana.txn.subtransaction(SubtransactionInsert{ .title = title });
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
        pguana.case("finish closes open cursors", testFinishClosesCursors, .{}),
        pguana.case("cannot swallow a query cancel", testCancelRethrows, .{
            .expect_error = .{
                .sqlstate = .query_canceled,
                .message_contains = "user request",
            },
        }),
    },
});

fn testCancelRethrows() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = conn.exec("SELECT pg_cancel_backend(pg_backend_pid())", .{}) catch {
        pguana.err.clear();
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
    _ = conn.exec("INSERT INTO pguana_uq VALUES (1), (1)", .{}) catch {
        pguana.err.clear();
    };
}

fn testPartialInsert() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE pguana_uq (k int primary key)", .{});
    try testing.expectError(error.PgError, pguana.txn.subtransaction(FailingInsert{}));
    try testing.expectEqualStrings("23505", pguana.err.current().sqlstate);
    pguana.err.clear();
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
    var rows = try conn.query("SELECT 1::int4", .{});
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
    var cursor = try conn.openCursor("SELECT id FROM spi_example ORDER BY id", .{});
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
        if (std.mem.eql(u8, row.name, "spi_example")) saw_example = true;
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
        const row = rows.row();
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
    var stmt = try conn.prepare("SELECT $1::bigint", .{i64});
    defer stmt.free();
    try testing.expectError(error.PgError, stmt.queryOne(i64, .{@as(i32, 1)}));
    try testing.expectEqualStrings("42804", pguana.err.current().sqlstate);
    pguana.err.clear();
    try testing.expectError(error.PgError, stmt.queryOne(i64, .{}));
    try testing.expectEqualStrings("22023", pguana.err.current().sqlstate);
    pguana.err.clear();
}

fn testSpiStatusError() !void {
    var conn = try pguana.spi.connect();
    conn.finish();
    const result = conn.query("SELECT 1", .{});
    try testing.expectError(error.PgError, result);
    const report = pguana.err.current();
    try testing.expectEqualStrings("XX000", report.sqlstate);
    try testing.expect(std.mem.find(u8, report.message, "SPI query failed") != null);
    try testing.expect(std.mem.find(u8, report.message, "SPI_ERROR_UNCONNECTED") != null);
    pguana.err.clear();
}

fn testSubtransactionRollback() !void {
    const outcome = pguana.txn.subtransaction(failingInsert);
    try testing.expectError(error.PgError, outcome);
    const report = pguana.err.current();
    try testing.expectEqualStrings("22012", report.sqlstate);
    try testing.expect(std.mem.find(u8, report.message, "division by zero") != null);
    pguana.err.clear();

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
    const id = try pguana.txn.subtransaction(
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
