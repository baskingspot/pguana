//! Background workers: preload checks, registration, connection setup, and the
//! latch wait loop.

const std = @import("std");
const mem = std.mem;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");

/// Raise an error unless PostgreSQL is loading shared preload libraries. Call
/// this first in `_PG_init` for an extension that registers a background
/// worker.
pub fn requirePreload(extension_name: []const u8) void {
    if (c.process_shared_preload_libraries_in_progress) return;
    var buf: [256]u8 = undefined;
    const message = mem.print(
        &buf,
        "{s} must be loaded via shared_preload_libraries",
        .{extension_name},
    ) catch "extension must be loaded via shared_preload_libraries";
    err.fail(.raise_exception, message, .{});
}

/// When a worker may start after a server restart.
pub const StartTime = enum(c.BgWorkerStartTime) {
    /// After crash recovery finishes.
    recovery_finished = c.BgWorkerStart_RecoveryFinished,
    /// After the database reaches a consistent state.
    consistent_state = c.BgWorkerStart_ConsistentState,
};

/// Registration options for `pguana.bgworker.register`.
// ast-grep-ignore: public-struct-field-default -- options bag for pguana.bgworker.register
pub const Options = struct {
    name: []const u8,
    /// The worker type shown in `pg_stat_activity.backend_type`; defaults to `name`.
    worker_type: ?[]const u8 = null,
    library_name: []const u8,
    function_name: []const u8,
    start_time: StartTime = .recovery_finished,
    /// Seconds before PostgreSQL restarts a crashed worker; -1 means never.
    restart_time: i32 = 1,
    /// Passed to the worker entry point when it takes an `i32` parameter.
    main_arg: i32 = 0,
    shared_memory: bool = true,
    database_connection: bool = true,
    notify_pid: i32 = 0,
};

fn writeField(buf: []u8, text: []const u8) err.Error!void {
    if (text.len >= buf.len) {
        return err.raiseFmt(
            .name_too_long,
            "value is {d} bytes and does not fit a {d}-byte worker field",
            .{ text.len, buf.len },
        );
    }
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
}

/// Register a background worker from `_PG_init`. The worker entry point is
/// exported with `.exports = .{ .name = pguana.bgworker.main(fn) }` and
/// matches `options.function_name`.
pub fn register(options: Options) err.Error!void {
    var worker: c.BackgroundWorker = mem.zeroes(c.BackgroundWorker);
    try writeField(&worker.bgw_name, options.name);
    try writeField(&worker.bgw_type, options.worker_type orelse options.name);
    var flags: c_int = 0;
    if (options.shared_memory) flags |= c.BGWORKER_SHMEM_ACCESS;
    if (options.database_connection) flags |= c.BGWORKER_BACKEND_DATABASE_CONNECTION;
    worker.bgw_flags = flags;
    worker.bgw_start_time = @backingInt(options.start_time);
    worker.bgw_restart_time = options.restart_time;
    try writeField(&worker.bgw_library_name, options.library_name);
    try writeField(&worker.bgw_function_name, options.function_name);
    worker.bgw_main_arg = c.Int32GetDatum(options.main_arg);
    worker.bgw_notify_pid = options.notify_pid;
    try guard.call(c.RegisterBackgroundWorker, .{&worker});
}

/// Export a background worker entry point. The function takes no parameters
/// and returns `void` or `!void`. Register `.exports = .{ .worker_main =
/// pguana.bgworker.main(workerMain) }` and set `function_name` to the same C
/// symbol name.
// ziglint-ignore: Z005 -- the public API name is pguana.bgworker.main, see docs/slop/api.md
pub fn main(comptime impl: anytype) type {
    const info = @typeInfo(@TypeOf(impl));
    if (info != .@"fn") @compileError("pguana: bgworker.main expects a function");
    if (info.@"fn".param_types.len > 1 or
        (info.@"fn".param_types.len == 1 and info.@"fn".param_types[0].? != i32))
    {
        @compileError("pguana: a background worker main function takes no parameters or one i32");
    }
    const ret = info.@"fn".return_type orelse
        @compileError("pguana: a background worker main function must return void or !void");
    const ok = ret == void or
        (@typeInfo(ret) == .error_union and @typeInfo(ret).error_union.payload == void);
    if (!ok) @compileError("pguana: a background worker main function must return void or !void");
    const takes_arg = info.@"fn".param_types.len == 1;
    return struct {
        pub fn call(arg: c.Datum) callconv(.c) void {
            const value = if (takes_arg) c.DatumGetInt32(arg) else {};
            var boundary = err.beginBoundary();
            if (@typeInfo(ret) == .error_union) {
                if (takes_arg) {
                    @call(.auto, impl, .{value}) catch |e| boundary.fail(e);
                    boundary.check();
                } else {
                    @call(.auto, impl, .{}) catch |e| boundary.fail(e);
                    boundary.check();
                }
            } else {
                if (takes_arg) {
                    @call(.auto, impl, .{value});
                } else {
                    @call(.auto, impl, .{});
                }
                boundary.check();
            }
        }
    };
}

/// Connect the worker to `database` as `user` (defaulting to the worker's
/// configured database) and install the configuration reload handler.
pub fn connect(database: ?[]const u8, user: ?[]const u8) err.Error!void {
    c.pqsignal(c.SIGHUP, c.SignalHandlerForConfigReload);
    c.BackgroundWorkerUnblockSignals();
    const gpa = palloc.allocator;
    const db_z: ?[:0]u8 = if (database) |name| try gpa.dupeSentinel(u8, name, 0) else null;
    defer if (db_z) |z| gpa.free(z);
    const user_z: ?[:0]u8 = if (user) |name| try gpa.dupeSentinel(u8, name, 0) else null;
    defer if (user_z) |z| gpa.free(z);
    try guard.call(c.BackgroundWorkerInitializeConnection, .{
        if (db_z) |z| z.ptr else null,
        if (user_z) |z| z.ptr else null,
        0,
    });
}

/// Sleep for the given number of microseconds inside a background worker.
pub fn sleep(microseconds: i64) void {
    c.pg_usleep(@intCast(microseconds));
}

/// Wait for a latch event or the timeout, reset the latch if it fired, and
/// handle configuration reloads and pending interrupts. Call this once per
/// iteration of a background worker loop.
pub fn wait(timeout_ms: i64) err.Error!void {
    try guard.call(waitAndReload, .{timeout_ms});
}

fn waitAndReload(timeout_ms: i64) void {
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
