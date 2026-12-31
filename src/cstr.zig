//! Fixed-size C string buffers like PostgreSQL's char arrays.

const std = @import("std");

const err = @import("err.zig");

/// Copy `text` into a fixed-size C string buffer and return the
/// null-terminated slice written into it. Delegates to
/// `std.mem.printSentinel`, so bytes past the terminator stay as they were.
/// Raises `name_too_long` when `text` does not fit with its terminator; it
/// never truncates silently.
pub fn copy(buf: []u8, text: []const u8) err.Error![:0]u8 {
    if (text.len >= buf.len) {
        return err.raiseFmt(
            .name_too_long,
            "value is {d} bytes and does not fit a {d}-byte C string buffer",
            .{ text.len, buf.len },
        );
    }
    return std.mem.printSentinel(buf, "{s}", .{text}, 0) catch unreachable;
}
