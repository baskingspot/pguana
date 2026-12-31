//! Background worker helpers: preload checks and the latch wait loop.

const std = @import("std");

const raw = @import("pguana_raw");

const err = @import("err.zig");

/// Raise an error unless PostgreSQL is loading shared preload libraries. Call
/// this first in `_PG_init` for an extension that registers a background
/// worker.
pub fn requirePreload(extension_name: []const u8) void {
    if (raw.process_shared_preload_libraries_in_progress) return;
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
    const events = raw.WaitLatch(
        raw.MyLatch,
        raw.WL_LATCH_SET | raw.WL_TIMEOUT | raw.WL_EXIT_ON_PM_DEATH,
        @intCast(timeout_ms),
        raw.PG_WAIT_EXTENSION,
    );
    if ((events & raw.WL_LATCH_SET) != 0) raw.ResetLatch(raw.MyLatch);
    if (raw.ConfigReloadPending != 0) {
        raw.ConfigReloadPending = 0;
        raw.ProcessConfigFile(raw.PGC_SIGHUP);
    }
    if (raw.InterruptPending != 0) raw.ProcessInterrupts();
}
