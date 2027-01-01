//! hello: a pguana example extension.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .hello = pguana.function(hello, .{
            .args = .{pguana.arg("name", .{ .default = pguana.default("world") })},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .count_chars = pguana.function(countChars, .{
            .args = .{ "text", "target" },
            .volatility = .immutable,
        }),
        .add = pguana.function(add, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .boom = pguana.function(boom, .{
            .args = .{"x"},
            .volatility = .immutable,
        }),
        .spi_count = pguana.function(spiCount, .{
            .args = .{ "text", "target" },
        }),
        .spi_port = pguana.function(spiPort, .{
            .args = .{},
        }),
        .maybe_greet = pguana.function(maybeGreet, .{
            .args = .{"name"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .cached_square = pguana.function(cachedSquare, .{
            .args = .{"input"},
        }),
    },
});

fn hello(name: []const u8) ![]const u8 {
    return pguana.allocator.print("Hello, {s}!", .{name});
}

fn countChars(text: []const u8, target: []const u8) !i32 {
    if (target.len != 1) {
        return pguana.raise(
            .invalid_parameter_value,
            "target must be exactly one byte",
            .{},
        );
    }
    var n: i32 = 0;
    for (text) |c| {
        if (c == target[0]) n += 1;
    }
    return n;
}

fn add(a: i32, b: i32) i32 {
    return a + b;
}

fn boom(x: i32) !i32 {
    if (x < 0) {
        return pguana.raiseFmt(
            .numeric_value_out_of_range,
            "x is {d}, must not be negative",
            .{x},
        );
    }
    return x;
}

fn spiCount(text: []const u8, target: []const u8) !i64 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return (try conn.queryOne(
        i64,
        "SELECT count_chars($1, $2)::bigint",
        .{ text, target },
    )) orelse 0;
}

fn spiPort() !i32 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    return (try conn.queryOne(
        i32,
        "SELECT setting::integer FROM pg_settings WHERE name = 'port'",
        .{},
    )) orelse 0;
}

fn maybeGreet(name: ?[]const u8) ![]const u8 {
    const who = name orelse return "Hello, nobody!";
    return pguana.allocator.print("Hello, {s}!", .{who});
}

const SquareCache = struct {
    input: i32 = 0,
    square: i64 = 0,
    computed: bool = false,
    computations: u32 = 0,
};

fn cachedSquare(fcinfo: pguana.FnCall, input: i32) ![]const u8 {
    // The call site is shared by every row of a query, and each call can have
    // a different argument. Recompute whenever input changes.
    const state = try fcinfo.fnExtra(SquareCache, .{});
    if (!state.computed or state.input != input) {
        state.input = input;
        state.square = @as(i64, input) * @as(i64, input);
        state.computed = true;
        state.computations +|= 1;
    }
    return pguana.allocator.print("{d}/{d}", .{ state.square, state.computations });
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("greets by name", testGreets, .{}),
        pguana.case("adds two integers", testAdd, .{}),
        pguana.case("counts chars", testCountChars, .{}),
        pguana.case("runs SPI", testSpi, .{}),
        pguana.case("queries by column name", testQueryAs, .{}),
        pguana.case("accepts a nullable argument", testMaybeGreet, .{}),
        pguana.case("caches state per call site and input", testCachedSquare, .{}),
        pguana.case("rejects negative", testBoom, .{
            .expect_error = .{
                .sqlstate = .numeric_value_out_of_range,
                .message_contains = "must not be negative",
            },
        }),
        pguana.case("rejects bad target", testBadTarget, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "exactly one byte",
            },
        }),
    },
});

fn testGreets() !void {
    try testing.expectEqualStrings("Hello, Zig!", try hello("Zig"));
}

fn testAdd() !void {
    try testing.expectEqual(@as(i32, 5), add(2, 3));
}

fn testCountChars() !void {
    try testing.expectEqual(@as(i32, 3), try countChars("banana", "a"));
}

fn testSpi() !void {
    try testing.expectEqual(@as(i64, 3), try spiCount("banana", "a"));
    try testing.expect(try spiPort() > 0);
}

fn testQueryAs() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const Setting = struct { name: []const u8, setting: []const u8 };
    const rows = try conn.queryAs(
        Setting,
        "SELECT name, setting FROM pg_settings " ++
            "WHERE name IN ('port', 'data_directory') ORDER BY name",
        .{},
    );
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("data_directory", rows[0].name);
}

fn testMaybeGreet() !void {
    try testing.expectEqualStrings("Hello, nobody!", try maybeGreet(null));
    try testing.expectEqualStrings("Hello, Zig!", try maybeGreet("Zig"));
}

fn testCachedSquare() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT cached_square(x) FROM (VALUES (2), (2), (5), (2)) AS v(x)",
        .{},
    );
    const expected = [_][]const u8{ "4/1", "4/1", "25/2", "4/3" };
    var index: usize = 0;
    while (rows.next()) : (index += 1) {
        try testing.expect(index < expected.len);
        try testing.expectEqualStrings(expected[index], try rows.row().get([]const u8, 0));
    }
    try testing.expectEqual(expected.len, index);
    // Separate expressions have separate call sites and separate state.
    const pair = (try conn.queryOne(
        []const u8,
        "SELECT cached_square(2) || ',' || cached_square(3)",
        .{},
    )).?;
    try testing.expectEqualStrings("4/1,9/1", pair);
}

fn testBadTarget() !void {
    _ = try countChars("banana", "ab");
}

test "host add" {
    try testing.expectEqual(@as(i32, 5), add(2, 3));
}

fn testBoom() !void {
    _ = try boom(-1);
}
