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
        .sum_variadic = pguana.function(sumVariadic, .{
            .args = .{pguana.arg("input", .{ .variadic = true })},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .view_sum = pguana.function(viewSum, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .view_slice_sum = pguana.function(viewSliceSum, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .view_passthrough = pguana.function(viewPassthrough, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .view_first_text = pguana.function(viewFirstText, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .any_identity = pguana.function(anyIdentity, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .any_first = pguana.function(anyFirst, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .any_count = pguana.function(anyCount, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .any_doubled = pguana.function(anyDoubled, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .any_twice = pguana.function(anyTwice, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

fn sqEuclid(a: []const f32, b: []const f32) !f32 {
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

fn sumVariadic(input: []const ?i32) i64 {
    return sumArray(input);
}

fn i32ArrayNoNulls() ![]const i32 {
    const out = try pguana.allocator.alloc(i32, 5);
    for (out, 0..) |*x, i| x.* = @intCast(i + 1);
    return out;
}

fn i32ArrayWithNulls() ![]const ?i32 {
    const out = try pguana.allocator.alloc(?i32, 7);
    const values = [_]?i32{ 1, null, 2, 3, null, 4, 5 };
    @memcpy(out, &values);
    return out;
}

fn stripNulls(input: []const ?i32) ![]const i32 {
    var out: std.ArrayList(i32) = .empty;
    for (input) |item| {
        if (item) |v| try out.append(pguana.allocator, v);
    }
    return out.toOwnedSlice(pguana.allocator);
}

fn viewSum(input: pguana.Array(i32)) !i64 {
    var sum: i64 = 0;
    var i: usize = 0;
    while (i < input.len()) : (i += 1) {
        if (try input.get(i)) |value| sum += value;
    }
    return sum;
}

fn viewSliceSum(input: pguana.Array(i32)) ?i64 {
    const items = input.slice() orelse return null;
    var sum: i64 = 0;
    for (items) |value| sum += value;
    return sum;
}

fn viewPassthrough(input: pguana.Array(i32)) pguana.Array(i32) {
    return input;
}

fn viewFirstText(input: pguana.Array([]const u8)) !?[]const u8 {
    const value = try input.get(0);
    return value;
}

fn anyIdentity(value: pguana.AnyElement) pguana.AnyElement {
    return value;
}

fn anyFirst(input: pguana.AnyArray) !?pguana.AnyElement {
    const value = try input.getAny(0);
    return value;
}

fn anyCount(input: pguana.AnyArray) i64 {
    return @intCast(input.len());
}

fn anyDoubled(input: pguana.AnyArray) !pguana.AnyArray {
    const items = try input.as(i32);
    const slice = items.slice() orelse {
        return pguana.err.raise(
            .datatype_mismatch,
            "any_doubled needs a one-dimensional int array without NULLs",
            .{},
        );
    };
    const out = try pguana.allocator.alloc(i32, slice.len);
    for (slice, 0..) |value, i| out[i] = value * 2;
    return pguana.AnyArray.fromSlice(i32, out);
}

fn anyTwice(value: pguana.AnyElement) !pguana.AnyElement {
    const n = try value.get(i32);
    return pguana.AnyElement.from(i32, n * 2);
}

const static_names = [_]?[]const u8{ "Brandy", "Sally", null, "Anchovy" };

fn staticNames() ![]const ?[]const u8 {
    return &static_names;
}

fn staticNamesSet() !pguana.SetOf([]const ?[]const u8) {
    var rows: std.ArrayList([]const ?[]const u8) = .empty;
    try rows.append(pguana.allocator, &static_names);
    try rows.append(pguana.allocator, &.{ "Eric", "David" });
    try rows.append(pguana.allocator, &.{ "ZomboDB", "PostgreSQL", "Elasticsearch" });
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("computes squared distance", testSqEuclid, .{}),
        pguana.case("sums variadic arguments", testSumVariadic, .{}),
        pguana.case("sums an array with nulls", testSumArray, .{}),
        pguana.case("defaults to an empty array", testSumDefault, .{}),
        pguana.case("builds arrays with and without nulls", testBuildArrays, .{}),
        pguana.case("strips nulls", testStripNulls, .{}),
        pguana.case("returns arrays of text with nulls", testStaticNames, .{}),
        pguana.case("returns a set of arrays", testStaticNamesSet, .{}),
        pguana.case("reads an array view zero-copy", testArrayView, .{}),
        pguana.case("slices an array view", testArrayViewSlice, .{}),
        pguana.case("passes anyelement through", testAnyElement, .{}),
        pguana.case("reads anyarray elements", testAnyArray, .{}),
        pguana.case("rejects a mismatched anyarray element type", testAnyMismatch, .{
            .expect_error = .{ .sqlstate = .datatype_mismatch },
        }),
        pguana.case("rejects mismatched lengths", testLengthError, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "equal length",
            },
        }),
    },
});

fn testSumVariadic() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const total = (try conn.queryOne(i64, "SELECT sum_variadic(1, 2, 3)", .{})).?;
    try testing.expectEqual(@as(i64, 6), total);
}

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

fn testArrayView() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const sum = (try conn.queryOne(i64, "SELECT view_sum('{1,NULL,2,5}'::int[])", .{})).?;
    try testing.expectEqual(@as(i64, 8), sum);

    const first = (try conn.queryOne(
        []const u8,
        "SELECT view_first_text('{alpha,beta}'::text[])",
        .{},
    )).?;
    try testing.expectEqualStrings("alpha", first);

    var pass = try conn.query("SELECT view_passthrough('{4,5,6}'::int[])", .{});
    try testing.expect(pass.next());
    const passed = try pass.row().borrow(pguana.Array(i32), 0);
    const passed_slice = passed.slice().?;
    try testing.expectEqual(@as(usize, 3), passed_slice.len);
    try testing.expectEqual(@as(i32, 5), passed_slice[1]);
}

fn testArrayViewSlice() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const sum = (try conn.queryOne(?i64, "SELECT view_slice_sum('{10,20,30}'::int[])", .{})).?;
    try testing.expectEqual(@as(i64, 60), sum);

    const nulls = try conn.queryOne(?i64, "SELECT view_slice_sum('{1,NULL,3}'::int[])", .{});
    try testing.expect(nulls == null);

    const empty = (try conn.queryOne(?i64, "SELECT view_slice_sum('{}'::int[])", .{})).?;
    try testing.expectEqual(@as(i64, 0), empty);
}

fn testAnyElement() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const ints = (try conn.queryOne(i32, "SELECT any_identity(42)", .{})).?;
    try testing.expectEqual(@as(i32, 42), ints);

    const texts = (try conn.queryOne(
        []const u8,
        "SELECT any_identity('hi'::text)",
        .{},
    )).?;
    try testing.expectEqualStrings("hi", texts);

    const array_text = (try conn.queryOne(
        []const u8,
        "SELECT array_to_string(any_identity(ARRAY[1,2]), ',')",
        .{},
    )).?;
    try testing.expectEqualStrings("1,2", array_text);

    const twice = (try conn.queryOne(i32, "SELECT any_twice(21)", .{})).?;
    try testing.expectEqual(@as(i32, 42), twice);
}

fn testAnyArray() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const first = (try conn.queryOne(
        []const u8,
        "SELECT any_first(ARRAY['a','b'])",
        .{},
    )).?;
    try testing.expectEqualStrings("a", first);

    const count = (try conn.queryOne(i64, "SELECT any_count(ARRAY[1,2,3])", .{})).?;
    try testing.expectEqual(@as(i64, 3), count);

    const doubled = (try conn.queryOne(
        []const u8,
        "SELECT array_to_string(any_doubled(ARRAY[1,2,3]), ',')",
        .{},
    )).?;
    try testing.expectEqualStrings("2,4,6", doubled);
}

fn testAnyMismatch() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.query("SELECT any_doubled(ARRAY['a'])", .{});
}

fn testLengthError() !void {
    _ = try sqEuclid(&.{ 1.0, 2.0 }, &.{1.0});
}
