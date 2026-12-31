//! strings: text, array, set, and table functions from Zig, shaped like pgrx's
//! strings example.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .return_static = pguana.function(returnStatic, .{
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .to_lowercase = pguana.function(toLowercase, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .substring = pguana.function(substring, .{
            .args = .{ "input", "start", "finish" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .append = pguana.function(append, .{
            .args = .{ "input", "extra" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .split = pguana.function(split, .{
            .args = .{ "input", "pattern" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .split_set = pguana.function(splitSet, .{
            .args = .{ "input", "pattern" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .split_table = pguana.function(splitTable, .{
            .args = .{ "input", "pattern" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .shout = pguana.function(shout, .{
            .args = .{"input"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

fn shout(input: []u8) []u8 {
    for (input) |*ch| ch.* = std.ascii.toUpper(ch.*);
    return input;
}

fn returnStatic() []const u8 {
    return "This is a static string xxx";
}

fn toLowercase(input: []const u8) ![]const u8 {
    const out = try pguana.allocator.alloc(u8, input.len);
    for (input, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}

fn substring(input: []const u8, start: i32, finish: i32) ![]const u8 {
    if (start < 0 or finish < start or @as(usize, @intCast(finish)) > input.len) {
        return pguana.err.raise(.invalid_parameter_value, "substring bounds are out of range", .{});
    }
    return input[@intCast(start)..@intCast(finish)];
}

fn append(input: []const u8, extra: []const u8) ![]const u8 {
    const out = try pguana.allocator.alloc(u8, input.len + extra.len);
    @memcpy(out[0..input.len], input);
    @memcpy(out[input.len..], extra);
    return out;
}

fn split(input: []const u8, pattern: []const u8) ![]const []const u8 {
    const alloc = pguana.allocator;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = mem.splitSequence(u8, input, pattern);
    while (it.next()) |part| try parts.append(alloc, part);
    return parts.toOwnedSlice(alloc);
}

fn splitSet(input: []const u8, pattern: []const u8) !pguana.SetOf([]const u8) {
    return .fromSlice(try split(input, pattern));
}

const Row = struct {
    i: i32,
    s: []const u8,
};

fn splitTable(input: []const u8, pattern: []const u8) !pguana.Table(Row) {
    const alloc = pguana.allocator;
    var rows: std.ArrayList(Row) = .empty;
    var it = mem.splitSequence(u8, input, pattern);
    var i: i32 = 0;
    while (it.next()) |part| {
        try rows.append(alloc, .{ .i = i, .s = part });
        i += 1;
    }
    return .fromSlice(try rows.toOwnedSlice(alloc));
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("returns a static string", testReturnStatic, .{}),
        pguana.case("lowercases text", testToLowercase, .{}),
        pguana.case("slices by range", testSubstring, .{}),
        pguana.case("appends text", testAppend, .{}),
        pguana.case("splits into an array", testSplit, .{}),
        pguana.case("splits into a set", testSplitSet, .{}),
        pguana.case("splits into a table", testSplitTable, .{}),
        pguana.case("copies a mutable text argument", testMutableArgumentCopy, .{}),
        pguana.case("rejects a bad range", testSubstringError, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "out of range",
            },
        }),
    },
});

fn testMutableArgumentCopy() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE mutable_text (v text)", .{});
    _ = try conn.exec("INSERT INTO mutable_text VALUES ('hello')", .{});
    const out = (try conn.execRowsOne(
        []const u8,
        "SELECT shout(v) FROM mutable_text",
        .{},
    )).?;
    try testing.expectEqualStrings("HELLO", out);
    const stored = (try conn.execRowsOne(
        []const u8,
        "SELECT v FROM mutable_text",
        .{},
    )).?;
    try testing.expectEqualStrings("hello", stored);
}

fn testReturnStatic() !void {
    try testing.expectEqualStrings("This is a static string xxx", returnStatic());
}

fn testToLowercase() !void {
    try testing.expectEqualStrings("pgrx", try toLowercase("PGRX"));
}

fn testSubstring() !void {
    try testing.expectEqualStrings("bc", try substring("abcdef", 1, 3));
}

fn testAppend() !void {
    try testing.expectEqualStrings("foobar", try append("foo", "bar"));
}

fn testSplit() !void {
    const parts = try split("a,b,c", ",");
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings("a", parts[0]);
    try testing.expectEqualStrings("b", parts[1]);
    try testing.expectEqualStrings("c", parts[2]);
}

fn testSplitSet() !void {
    var set = try splitSet("a b c", " ");
    const first = (try set.next()).?;
    try testing.expectEqualStrings("a", first);
    const second = (try set.next()).?;
    try testing.expectEqualStrings("b", second);
    const third = (try set.next()).?;
    try testing.expectEqualStrings("c", third);
    try testing.expect((try set.next()) == null);
}

fn testSplitTable() !void {
    var rows = try splitTable("a b c", " ");
    var expect_i: i32 = 0;
    while (try rows.next()) |row| {
        try testing.expectEqual(expect_i, row.i);
        expect_i += 1;
    }
    try testing.expectEqual(@as(i32, 3), expect_i);
}

fn testSubstringError() !void {
    _ = try substring("abc", 2, 9);
}
