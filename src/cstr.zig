//! C string helpers.

const std = @import("std");
const testing = std.testing;

/// Copy `text` into `buf` with a NUL terminator, returning the
/// null-terminated slice. Returns `error.NoSpaceLeft` when `buf` cannot hold
/// `text` and the terminator.
pub fn print(buf: []u8, text: []const u8) error{NoSpaceLeft}![:0]u8 {
    if (text.len >= buf.len) return error.NoSpaceLeft;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    return buf[0..text.len :0];
}

/// Compare a NUL-terminated C string against a byte slice in a single pass.
pub fn eql(z: [*:0]const u8, s: []const u8) bool {
    for (s, 0..) |b, i| {
        if (b == 0 or z[i] != b) return false;
    }
    return z[s.len] == 0;
}

test "print writes and errors" {
    var buf: [8]u8 = undefined;
    const written = try print(&buf, "abc");
    try testing.expectEqualStrings("abc", written);
    try testing.expectEqual(@as(u8, 0), buf[3]);
    try testing.expectEqualStrings("", try print(&buf, ""));
    try testing.expectEqual(@as(u8, 0), buf[0]);
    try testing.expectError(error.NoSpaceLeft, print(&buf, "12345678"));
    try testing.expectError(error.NoSpaceLeft, print(buf[0..0], ""));
}

test "eql compares C strings against slices" {
    const empty: [*:0]const u8 = "";
    const abc: [*:0]const u8 = "abc";
    try testing.expect(eql(empty, ""));
    try testing.expect(!eql(empty, "a"));
    try testing.expect(!eql(empty, "\x00"));
    try testing.expect(eql(abc, "abc"));
    try testing.expect(!eql(abc, "ab"));
    try testing.expect(!eql(abc, "abcd"));
    try testing.expect(!eql(abc, "xbc"));
    try testing.expect(!eql(abc, "abc\x00"));
    try testing.expect(!eql(abc, "a\x00c"));
}
