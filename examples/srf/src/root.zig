//! srf: set-returning functions from Zig, shaped like pgrx's srf example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .generate_series = pguana.function(generateSeries, .{
            .args = .{
                "start",
                "finish",
                pguana.arg("step", .{ .default = pguana.default(1) }),
            },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .generate_series_table = pguana.function(generateSeriesTable, .{
            .args = .{
                "start",
                "finish",
                pguana.arg("step", .{ .default = pguana.default(1) }),
            },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .squares = pguana.function(squares, .{
            .args = .{ "count", pguana.arg("start", .{ .default = pguana.default(0) }) },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .result_table = pguana.function(resultTable, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .one_col = pguana.function(oneCol, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

const Series = struct {
    current: i64,
    finish: i64,
    step: i64,

    pub fn next(self: *Series) ?i64 {
        if (self.step > 0) {
            if (self.current > self.finish) return null;
        } else {
            if (self.current < self.finish) return null;
        }
        const value = self.current;
        self.current += self.step;
        return value;
    }
};

fn generateSeries(start: i64, finish: i64, step: i64) pguana.Error!pguana.SetOf(i64) {
    if (step == 0) {
        return pguana.err.raise(.invalid_parameter_value, "step must not be zero", .{});
    }
    return pguana.SetOf(i64).iterate(Series{ .current = start, .finish = finish, .step = step });
}

pub const SeriesRow = struct {
    id: i64,
    val: i64,
};

const SeriesTable = struct {
    index: i64,
    inner: Series,

    pub fn next(self: *SeriesTable) ?SeriesRow {
        const value = self.inner.next() orelse return null;
        const row: SeriesRow = .{ .id = self.index, .val = value };
        self.index += 1;
        return row;
    }
};

fn generateSeriesTable(start: i64, finish: i64, step: i64) pguana.Error!pguana.Table(SeriesRow) {
    if (step == 0) {
        return pguana.err.raise(.invalid_parameter_value, "step must not be zero", .{});
    }
    return pguana.Table(SeriesRow).iterate(SeriesTable{
        .index = 0,
        .inner = .{ .current = start, .finish = finish, .step = step },
    });
}

pub const SquareRow = struct {
    n: i32,
    square: i64,
};

const Squares = struct {
    current: i32,
    remaining: i32,

    pub fn next(self: *Squares) ?SquareRow {
        if (self.remaining <= 0) return null;
        self.remaining -= 1;
        const n = self.current;
        self.current += 1;
        return .{ .n = n, .square = @as(i64, n) * @as(i64, n) };
    }
};

fn squares(count: i32, start: i32) pguana.Error!pguana.Table(SquareRow) {
    if (count < 0) {
        return pguana.err.raise(.invalid_parameter_value, "count must not be negative", .{});
    }
    return pguana.Table(SquareRow).iterate(Squares{ .current = start, .remaining = count });
}

pub const ResultRow = struct {
    a: ?i32,
    b: ?i32,
};

fn resultTable() pguana.Error!pguana.Table(ResultRow) {
    const rows = pguana.allocator.alloc(ResultRow, 3) catch |e| return pguana.err.record(e);
    rows[0] = .{ .a = 1, .b = 2 };
    rows[1] = .{ .a = null, .b = 3 };
    rows[2] = .{ .a = 4, .b = null };
    return pguana.Table(ResultRow).fromSlice(rows);
}

pub const OneColRow = struct {
    a: ?i32,
};

fn oneCol() pguana.Error!pguana.Table(OneColRow) {
    const rows = pguana.allocator.alloc(OneColRow, 3) catch |e| return pguana.err.record(e);
    rows[0] = .{ .a = 1 };
    rows[1] = .{ .a = null };
    rows[2] = .{ .a = 42 };
    return pguana.Table(OneColRow).fromSlice(rows);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("generates a series", testSeries, .{}),
        pguana.case("generates a series table", testSeriesTable, .{}),
        pguana.case("iterates squares", testSquares, .{}),
        pguana.case("returns a table with nulls", testResultTable, .{}),
        pguana.case("returns one column", testOneCol, .{}),
        pguana.case("rejects a zero step", testZeroStep, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "step must not be zero",
            },
        }),
    },
});

fn testSeries() !void {
    var it = try generateSeries(1, 5, 1);
    var sum: i64 = 0;
    var count: usize = 0;
    while (try it.next()) |v| {
        sum += v;
        count += 1;
    }
    try testing.expectEqual(@as(usize, 5), count);
    try testing.expectEqual(@as(i64, 15), sum);

    var down = try generateSeries(5, 1, -2);
    var count_down: usize = 0;
    while (try down.next()) |_| count_down += 1;
    try testing.expectEqual(@as(usize, 3), count_down);
}

fn testSeriesTable() !void {
    var it = try generateSeriesTable(2, 8, 2);
    var expect_id: i64 = 0;
    var expect_val: i64 = 2;
    while (try it.next()) |row| {
        try testing.expectEqual(expect_id, row.id);
        try testing.expectEqual(expect_val, row.val);
        expect_id += 1;
        expect_val += 2;
    }
    try testing.expectEqual(@as(i64, 4), expect_id);
}

fn testSquares() !void {
    var it = try squares(3, 2);
    const first = (try it.next()).?;
    try testing.expectEqual(@as(i32, 2), first.n);
    try testing.expectEqual(@as(i64, 4), first.square);
    _ = try it.next();
    const third = (try it.next()).?;
    try testing.expectEqual(@as(i64, 16), third.square);
    try testing.expect((try it.next()) == null);
}

fn testResultTable() !void {
    var it = try resultTable();
    const first = (try it.next()).?;
    try testing.expectEqual(@as(?i32, 1), first.a);
    const second = (try it.next()).?;
    try testing.expectEqual(@as(?i32, null), second.a);
    try testing.expectEqual(@as(?i32, 3), second.b);
    const third = (try it.next()).?;
    try testing.expectEqual(@as(?i32, null), third.b);
    try testing.expect((try it.next()) == null);
}

fn testOneCol() !void {
    var it = try oneCol();
    var count: usize = 0;
    while (try it.next()) |row| {
        _ = row;
        count += 1;
    }
    try testing.expectEqual(@as(usize, 3), count);
}

fn testZeroStep() !void {
    _ = try generateSeries(1, 5, 0);
}
