//! arrays: array arguments and results, shaped like pgrx's arrays example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .sq_euclid = pguana.function(sqEuclid, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .sum_array = pguana.function(sumArray, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .default_array = pguana.function(defaultArray, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .sum_default = pguana.function(sumDefault, .{
            .args = .{pguana.arg("input", .{ .default = pguana.sqlDefault("default_array()") })},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .i32_array_no_nulls = pguana.function(i32ArrayNoNulls, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .i32_array_with_nulls = pguana.function(i32ArrayWithNulls, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .strip_nulls = pguana.function(stripNulls, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .static_names = pguana.function(staticNames, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .static_names_set = pguana.function(staticNamesSet, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

fn sqEuclid(a: []const f32, b: []const f32) pguana.Error!f32 {
    if (a.len != b.len) {
        return pguana.err.raise(.invalid_parameter_value, "arrays must have equal length", .{});
    }
    var sum: f32 = 0;
    for (a, b) |x, y| {
        const d = x - y;
        sum += d * d;
    }
    return sum;
}

fn sumArray(input: []const ?i32) i64 {
    var sum: i64 = 0;
    for (input) |item| {
        if (item) |v| sum += v;
    }
    return sum;
}

fn defaultArray() []const i32 {
    return &.{};
}

fn sumDefault(input: []const ?i32) i64 {
    return sumArray(input);
}

fn i32ArrayNoNulls() pguana.Error![]const i32 {
    const out = pguana.allocator.alloc(i32, 5) catch |e| return pguana.err.record(e);
    for (out, 0..) |*x, i| x.* = @intCast(i + 1);
    return out;
}

fn i32ArrayWithNulls() pguana.Error![]const ?i32 {
    const out = pguana.allocator.alloc(?i32, 7) catch |e| return pguana.err.record(e);
    const values = [_]?i32{ 1, null, 2, 3, null, 4, 5 };
    @memcpy(out, &values);
    return out;
}

fn stripNulls(input: []const ?i32) pguana.Error![]const i32 {
    const out = pguana.allocator.alloc(i32, input.len) catch |e| return pguana.err.record(e);
    var n: usize = 0;
    for (input) |item| {
        if (item) |v| {
            out[n] = v;
            n += 1;
        }
    }
    return out[0..n];
}

fn staticNames() pguana.Error![]const ?[]const u8 {
    const out = pguana.allocator.alloc(?[]const u8, 4) catch |e| return pguana.err.record(e);
    out[0] = "Brandy";
    out[1] = "Sally";
    out[2] = null;
    out[3] = "Anchovy";
    return out;
}

fn staticNamesSet() pguana.Error!pguana.SetOf([]const ?[]const u8) {
    const rows = pguana.allocator.alloc([]const ?[]const u8, 3) catch |e|
        return pguana.err.record(e);
    rows[0] = try staticNames();
    const second = pguana.allocator.alloc(?[]const u8, 2) catch |e| return pguana.err.record(e);
    second[0] = "Eric";
    second[1] = "David";
    rows[1] = second;
    const third = pguana.allocator.alloc(?[]const u8, 3) catch |e| return pguana.err.record(e);
    third[0] = "ZomboDB";
    third[1] = "PostgreSQL";
    third[2] = "Elasticsearch";
    rows[2] = third;
    return pguana.SetOf([]const ?[]const u8).fromSlice(rows);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("computes squared distance", testSqEuclid, .{}),
        pguana.case("sums an array with nulls", testSumArray, .{}),
        pguana.case("defaults to an empty array", testSumDefault, .{}),
        pguana.case("builds arrays with and without nulls", testBuildArrays, .{}),
        pguana.case("strips nulls", testStripNulls, .{}),
        pguana.case("returns arrays of text with nulls", testStaticNames, .{}),
        pguana.case("returns a set of arrays", testStaticNamesSet, .{}),
        pguana.case("rejects mismatched lengths", testLengthError, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "equal length",
            },
        }),
    },
});

fn testSqEuclid() !void {
    const d = try sqEuclid(&.{ 0.0, 1.0 }, &.{ 3.0, 5.0 });
    try testing.expectApproxEqAbs(@as(f32, 25.0), d, 0.0001);
}

fn testSumArray() !void {
    const input = [_]?i32{ 1, null, 2, 3, null, 4, 5 };
    try testing.expectEqual(@as(i64, 15), sumArray(&input));
}

fn testSumDefault() !void {
    const empty: []const ?i32 = &.{};
    try testing.expectEqual(@as(i64, 0), sumDefault(empty));
}

fn testBuildArrays() !void {
    const plain = try i32ArrayNoNulls();
    try testing.expectEqual(@as(usize, 5), plain.len);
    try testing.expectEqual(@as(i32, 3), plain[2]);
    const nulls = try i32ArrayWithNulls();
    try testing.expectEqual(@as(?i32, null), nulls[1]);
    try testing.expectEqual(@as(?i32, 5), nulls[6]);
}

fn testStripNulls() !void {
    const input = [_]?i32{ 1, null, 2, 3, null, 4, 5 };
    const stripped = try stripNulls(&input);
    try testing.expectEqual(@as(usize, 5), stripped.len);
    try testing.expectEqual(@as(i32, 5), stripped[4]);
}

fn testStaticNames() !void {
    const names = try staticNames();
    try testing.expectEqualStrings("Brandy", names[0].?);
    try testing.expectEqual(@as(?[]const u8, null), names[2]);
}

fn testStaticNamesSet() !void {
    var set = try staticNamesSet();
    const first = (try set.next()).?;
    try testing.expectEqual(@as(usize, 4), first.len);
    const second = (try set.next()).?;
    try testing.expectEqualStrings("David", second[1].?);
    _ = try set.next();
    try testing.expect((try set.next()) == null);
}

fn testLengthError() !void {
    _ = try sqEuclid(&.{ 1.0, 2.0 }, &.{1.0});
}
