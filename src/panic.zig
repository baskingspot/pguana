//! The panic handler an extension installs with
//! `pub const panic = std.debug.FullPanic(pguana.panic);` (the generated
//! library root does this for the extension).

const std = @import("std");
const mem = std.mem;

const shim = @import("shim.zig");

pub fn panic(message: []const u8, first_trace_addr: ?usize) noreturn {
    _ = first_trace_addr;
    var buf: [shim.slot_len]u8 = undefined;
    const n = @min(message.len, buf.len - 1);
    // buf[0 .. n + 1] always holds n bytes and the sentinel.
    const z = mem.printSentinel(buf[0 .. n + 1], "{s}", .{message[0..n]}, 0) catch unreachable;
    shim.pguana_panic(z.ptr);
}
