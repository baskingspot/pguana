//! greeting: a minimal pguana extension.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .greet = pguana.function(greet, .{ .args = .{"name"} }),
    },
});

fn greetWith(allocator: Allocator, name: []const u8) ![]const u8 {
    return allocator.print("Hello, {s}!", .{name});
}

fn greet(name: []const u8) ![]const u8 {
    return greetWith(pguana.allocator, name);
}

test "greet formats with an allocator" {
    const text = try greetWith(testing.allocator, "Zig");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Hello, Zig!", text);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("greets by name", testGreet, .{}),
    },
});

fn testGreet() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const got = (try conn.queryOne([]const u8, "SELECT greet($1)", .{"Zig"})) orelse
        return error.MissingRow;
    try testing.expectEqualStrings("Hello, Zig!", got);
}
