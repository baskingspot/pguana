//! Background worker helpers: preload checks and the latch wait loop.

const std = @import("std");

const c = @import("pguana_c");

const err = @import("err.zig");

/// Raise an error unless PostgreSQL is loading shared preload libraries. Call
/// this first in `_PG_init` for an extension that registers a background
/// worker.
pub fn requirePreload(extension_name: []const u8) void {
    if (c.process_shared_preload_libraries_in_progress) return;
    var buf: [256]u8 = undefined;
    const message = std.mem.print(
        &buf,
        "{s} must be loaded via shared_preload_libraries",
        .{extension_name},
    ) catch "extension must be loaded via shared_preload_libraries";
    err.rethrow(err.raise(.raise_exception, message, .{}));
}

/// Wait for a latch event or the timeout, reset the latch if it fired, and
/// handle configuration reloads and pending interrupts. Call this once per
/// iteration of a background worker loop.
pub fn wait(timeout_ms: i64) void {
    const events = c.WaitLatch(
        c.MyLatch,
        c.WL_LATCH_SET | c.WL_TIMEOUT | c.WL_EXIT_ON_PM_DEATH,
        @intCast(timeout_ms),
        c.PG_WAIT_EXTENSION,
    );
    if ((events & c.WL_LATCH_SET) != 0) c.ResetLatch(c.MyLatch);
    if (c.ConfigReloadPending != 0) {
        c.ConfigReloadPending = 0;
        c.ProcessConfigFile(c.PGC_SIGHUP);
    }
    if (c.InterruptPending != 0) c.ProcessInterrupts();
}
