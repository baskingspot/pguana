//! The panic handler an extension installs with
//! `pub const panic = std.debug.FullPanic(pguana.panic);` (the generated
//! library root does this for the extension).

const shim = @import("shim.zig");

pub fn panic(message: []const u8, first_trace_addr: ?usize) noreturn {
    _ = first_trace_addr;
    var buf: [shim.slot_len]u8 = undefined;
    const n = @min(message.len, buf.len - 1);
    @memcpy(buf[0..n], message[0..n]);
    buf[n] = 0;
    shim.pguana_panic(@ptrCast(&buf));
}
