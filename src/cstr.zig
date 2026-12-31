//! C string helpers.

const std = @import("std");
const testing = std.testing;

/// Format `text` into `buf` with a NUL terminator, returning the
/// null-terminated slice. Shorthand for
/// `std.mem.printSentinel(buf, "{s}", .{text}, 0)`.
pub inline fn print(buf: []u8, text: []const u8) std.mem.PrintError![:0]u8 {
    return std.mem.printSentinel(buf, "{s}", .{text}, 0);
}

test "print writes and errors" {
    var buf: [8]u8 = undefined;
    const written = try print(&buf, "abc");
    try testing.expectEqualStrings("abc", written);
    try testing.expectEqual(@as(u8, 0), buf[3]);
    try testing.expectError(error.NoSpaceLeft, print(&buf, "12345678"));
}
