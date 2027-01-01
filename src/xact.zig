//! Transaction and subtransaction callbacks: register typed listeners for
//! PostgreSQL's `XactEvent` and `SubXactEvent` notifications.

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");

/// The event kind PostgreSQL reports to a transaction callback.
/// Non-exhaustive: events added by a future server still decode.
pub const XactEvent = enum(c.XactEvent) {
    /// The transaction committed.
    commit = c.XACT_EVENT_COMMIT,
    /// A parallel worker's transaction committed.
    parallel_commit = c.XACT_EVENT_PARALLEL_COMMIT,
    /// The transaction aborted.
    abort = c.XACT_EVENT_ABORT,
    /// A parallel worker's transaction aborted.
    parallel_abort = c.XACT_EVENT_PARALLEL_ABORT,
    /// PostgreSQL finished PREPARE TRANSACTION. This is not COMMIT PREPARED.
    prepare = c.XACT_EVENT_PREPARE,
    /// The transaction is about to commit. Raising an error aborts it.
    pre_commit = c.XACT_EVENT_PRE_COMMIT,
    /// A parallel worker's transaction is about to commit.
    parallel_pre_commit = c.XACT_EVENT_PARALLEL_PRE_COMMIT,
    /// The transaction is about to be prepared. Raising an error aborts it.
    pre_prepare = c.XACT_EVENT_PRE_PREPARE,
    _,
};

/// The event kind PostgreSQL reports to a subtransaction callback.
/// Non-exhaustive: events added by a future server still decode.
pub const SubXactEvent = enum(c.SubXactEvent) {
    /// The subtransaction has finished starting.
    start = c.SUBXACT_EVENT_START_SUB,
    /// The subtransaction committed and was released into its parent.
    commit = c.SUBXACT_EVENT_COMMIT_SUB,
    /// The subtransaction aborted. Resource cleanup follows this callback.
    abort = c.SUBXACT_EVENT_ABORT_SUB,
    /// The subtransaction is about to commit.
    pre_commit = c.SUBXACT_EVENT_PRE_COMMIT_SUB,
    _,
};

/// A PostgreSQL subtransaction id, passed to subtransaction callbacks.
/// Opaque to extensions: compare ids and keep the typed value in bookkeeping.
pub const SubTransactionId = struct {
    value: u32,

    /// `InvalidSubTransactionId`: no subtransaction id.
    pub const invalid: SubTransactionId = .{ .value = c.InvalidSubTransactionId };

    /// True when this is not `InvalidSubTransactionId`.
    pub fn isValid(self: SubTransactionId) bool {
        return self.value != c.InvalidSubTransactionId;
    }
};

/// A transaction callback. `arg` is the pointer passed to
/// `registerXactCallback`, unchanged.
pub const XactCallback = *const fn (event: XactEvent, arg: ?*anyopaque) void;

/// A subtransaction callback. The two ids are typed `SubTransactionId` values;
/// `arg` is the pointer passed to `registerSubXactCallback`, unchanged.
pub const SubXactCallback = *const fn (
    event: SubXactEvent,
    my_subid: SubTransactionId,
    parent_subid: SubTransactionId,
    arg: ?*anyopaque,
) void;

fn XactTrampoline(comptime callback: XactCallback) type {
    return struct {
        fn invoke(event_raw: c.XactEvent, raw_arg: ?*anyopaque) callconv(.c) void {
            const event: XactEvent = @fromBackingInt(event_raw);
            callback(event, raw_arg);
        }
    };
}

fn SubXactTrampoline(comptime callback: SubXactCallback) type {
    return struct {
        fn invoke(
            event_raw: c.SubXactEvent,
            my_subid: c.SubTransactionId,
            parent_subid: c.SubTransactionId,
            raw_arg: ?*anyopaque,
        ) callconv(.c) void {
            const event: SubXactEvent = @fromBackingInt(event_raw);
            callback(
                event,
                .{ .value = my_subid },
                .{ .value = parent_subid },
                raw_arg,
            );
        }
    };
}

/// Register a backend-local observer. Registration survives rollback.
/// PostgreSQL borrows `arg` until unregistration or backend exit.
/// Use the same callback and argument to remove one registration.
///
/// Keep the callback infallible. Commit, prepare and abort notifications
/// run after the decision. Do not use SPI, raise errors or panic there.
pub fn registerXactCallback(
    comptime callback: XactCallback,
    arg: ?*anyopaque,
) err.Error!void {
    const T = XactTrampoline(callback);
    try guard.call(c.RegisterXactCallback, .{ T.invoke, arg });
}

/// Remove one transaction callback registered with the same callback pointer
/// value and `arg`. Does nothing when no matching registration exists. A
/// callback may unregister itself while PostgreSQL is calling it.
pub fn unregisterXactCallback(
    comptime callback: XactCallback,
    arg: ?*anyopaque,
) void {
    const T = XactTrampoline(callback);
    c.UnregisterXactCallback(T.invoke, arg);
}

/// Register a backend-local observer for subtransaction events.
/// Registration survives rollback. PostgreSQL borrows `arg` until
/// unregistration or backend exit. Use the same callback and argument
/// to remove one registration.
///
/// Use the callback for infallible bookkeeping only. An error at startup
/// can terminate the backend. An error during abort can mask the original
/// failure. Do not assume the callback's memory context survives cleanup.
pub fn registerSubXactCallback(
    comptime callback: SubXactCallback,
    arg: ?*anyopaque,
) err.Error!void {
    const T = SubXactTrampoline(callback);
    try guard.call(c.RegisterSubXactCallback, .{ T.invoke, arg });
}

/// Remove one subtransaction callback registered with the same callback pointer
/// value and `arg`. Does nothing when no matching registration exists. A
/// callback may unregister itself while PostgreSQL is calling it.
pub fn unregisterSubXactCallback(
    comptime callback: SubXactCallback,
    arg: ?*anyopaque,
) void {
    const T = SubXactTrampoline(callback);
    c.UnregisterSubXactCallback(T.invoke, arg);
}
