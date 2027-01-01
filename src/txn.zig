//! Transactions: run a callback inside a PostgreSQL internal
//! subtransaction, releasing on success and rolling back on error.

const std = @import("std");
const assert = std.debug.assert;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const debug_allocator = @import("pg_alloc.zig").debug_allocator;
const shim = @import("shim.zig");
const Oid = @import("types.zig").Oid;

const runtime_safety = @import("builtin").mode.runtimeSafety();

const Saved = struct {
    context: palloc.MemoryContext,
    owner: c.ResourceOwner,
};

const DebugState = if (runtime_safety) struct {
    var stack: std.ArrayList(u64) = .empty;
    var next_token: u64 = 0;

    fn push() u64 {
        next_token += 1;
        stack.append(debug_allocator, next_token) catch
            @panic("pguana: debug tracker out of memory");
        return next_token;
    }

    fn pop(token: u64) void {
        if (stack.items.len == 0 or stack.items[stack.items.len - 1] != token) {
            @panic("pguana: snapshot ended out of order");
        }
        stack.items.len -= 1;
    }
} else struct {};

const SnapshotToken = if (runtime_safety) u64 else void;

comptime {
    if (!runtime_safety) assert(@sizeOf(SnapshotToken) == 0);
}

fn snapshotToken() SnapshotToken {
    if (runtime_safety) return DebugState.push();
    return {};
}

/// Run a callback inside a PostgreSQL internal subtransaction.
///
/// `func` is either a function taking no arguments or a value whose type has
/// a `call(self) E!T` method, which carries captured state:
///
/// ```zig
/// const Insert = struct {
///     title: []const u8,
///     pub fn call(self: @This()) !i64 { ... }
/// };
/// const id = try pguana.subtransaction(Insert{ .title = title });
/// ```
///
/// On success the subtransaction is released, so its changes join the
/// enclosing transaction. On error it is rolled back with
/// `RollbackAndReleaseCurrentSubTransaction`, and the same error is returned
/// with the pending PostgreSQL error report intact. The memory context and
/// resource owner that were current before the call are restored on both
/// paths.
///
/// Catch PostgreSQL errors at this boundary, not inside `func`: swallowing an
/// error without rolling back leaves the transaction poisoned. A rollback is
/// the only operation that clears the poison flag. Errors raised directly with
/// `err.fail` or a panic do not run Zig defers inside `func`.
pub fn subtransaction(func: anytype) CallResult(@TypeOf(func)) {
    const saved: Saved = .{
        .context = .current(),
        .owner = c.CurrentResourceOwner,
    };
    const was_poisoned = guard.isPoisoned();
    try guard.call(c.BeginInternalSubTransaction, .{null});
    if (invokeCatching(func)) |value| {
        if (guard.isPoisoned() or guard.cancelPending()) {
            try rollback(saved);
            shim.pguana_set_poisoned(was_poisoned);
            shim.pguana_mark_handled();
            return error.PgError;
        }
        try release(saved);
        return value;
    } else |e| {
        try rollback(saved);
        shim.pguana_set_poisoned(was_poisoned);
        shim.pguana_mark_handled();
        return e;
    }
}

/// Run a callback inside a top-level PostgreSQL transaction with an active
/// snapshot, committing on success and aborting on error. Use this from a
/// background worker or other code that runs outside the executor. A SQL
/// function called by PostgreSQL is already inside a transaction; use
/// `subtransaction` there.
///
/// ```zig
/// fn tick() !void {
///     var conn = try pguana.spi.connect();
///     defer conn.finish();
///     _ = try conn.exec("INSERT INTO log (note) VALUES ($1)", .{"tick"});
/// }
///
/// pguana.transaction(tick) catch |e| {
///     if (!pguana.consumeError(e, .undefined_table)) return e;
/// };
/// ```
///
/// An error aborts the transaction, even if `func` swallowed a backend error.
/// Propagate cancellation to the worker boundary. Return only values that
/// survive the end of the transaction, not slices into transaction storage.
pub fn transaction(func: anytype) CallResult(@TypeOf(func)) {
    if (guard.isPoisoned() or guard.cancelPending()) return error.PgError;
    const saved_context: palloc.MemoryContext = .current();
    errdefer {
        c.AbortCurrentTransaction();
        _ = saved_context.switchTo();
        if (!guard.cancelPending()) {
            shim.pguana_set_poisoned(false);
            shim.pguana_mark_handled();
        }
    }
    // The guard restores its entry context on both paths. Run the callback
    // in the transaction context, but never restore it after commit deletes it.
    const context = try guard.call(startTransaction, .{});
    _ = context.switchTo();
    const value = try invokeCatching(func);
    if (guard.isPoisoned() or guard.cancelPending()) return error.PgError;
    c.PopActiveSnapshot();
    _ = saved_context.switchTo();
    try guard.call(c.CommitTransactionCommand, .{});
    return value;
}

fn startTransaction() palloc.MemoryContext {
    c.SetCurrentStatementStartTimestamp();
    c.StartTransactionCommand();
    pushSnapshot();
    return .current();
}

fn pushSnapshot() void {
    c.PushActiveSnapshot(c.GetTransactionSnapshot());
}

/// A pushed transaction snapshot. Pop it with `end`.
pub const Snapshot = struct {
    active: bool,
    token: SnapshotToken,

    pub fn end(self: *Snapshot) void {
        if (!self.active) return;
        if (runtime_safety) DebugState.pop(self.token);
        self.active = false;
        c.PopActiveSnapshot();
    }
};

/// Push a fresh READ COMMITTED snapshot so the next SPI query sees rows
/// committed after the current statement began. Pop it with `Snapshot.end`.
///
/// ```zig
/// var snapshot = try pguana.freshSnapshot();
/// defer snapshot.end();
/// const count = try conn.queryOne(i64, "SELECT count(*) FROM t", .{});
/// ```
pub fn freshSnapshot() err.Error!Snapshot {
    try guard.call(pushSnapshot, .{});
    return .{ .active = true, .token = snapshotToken() };
}

fn invokeCatching(func: anytype) CallResult(@TypeOf(func)) {
    const F = @TypeOf(func);
    if (@typeInfo(F) == .@"fn") {
        const Ctx = struct {
            result: CallResult(F) = undefined,
        };
        var ctx: Ctx = .{};
        const Thunk = struct {
            fn run(p: *anyopaque) callconv(.c) c_int {
                const ctx_ptr: *Ctx = @ptrCast(@alignCast(p));
                ctx_ptr.result = invoke(func);
                return 0;
            }
        };
        if (shim.pguana_try(Thunk.run, &ctx) != 0) return error.PgError;
        return ctx.result;
    }
    const Ctx = struct {
        func: F,
        result: CallResult(F) = undefined,
    };
    var ctx: Ctx = .{ .func = func };
    const Thunk = struct {
        fn run(p: *anyopaque) callconv(.c) c_int {
            const ctx_ptr: *Ctx = @ptrCast(@alignCast(p));
            ctx_ptr.result = invoke(ctx_ptr.func);
            return 0;
        }
    };
    if (shim.pguana_try(Thunk.run, &ctx) != 0) return error.PgError;
    return ctx.result;
}

fn invoke(func: anytype) CallResult(@TypeOf(func)) {
    switch (@typeInfo(@TypeOf(func))) {
        .@"fn", .pointer => return @call(.auto, func, .{}),
        .@"struct" => return func.call(),
        else => unreachable,
    }
}

fn release(saved: Saved) err.Error!void {
    defer restore(saved);
    try guard.call(c.ReleaseCurrentSubTransaction, .{});
}

fn rollback(saved: Saved) err.Error!void {
    defer restore(saved);
    try guard.call(c.RollbackAndReleaseCurrentSubTransaction, .{});
}

fn restore(saved: Saved) void {
    _ = saved.context.switchTo();
    c.CurrentResourceOwner = saved.owner;
}

fn CallResult(comptime F: type) type {
    const fn_type = switch (@typeInfo(F)) {
        .@"fn" => F,
        .pointer => |p| blk: {
            if (@typeInfo(p.child) != .@"fn") {
                @compileError(
                    "pguana: transaction expects a function or a struct with a call method",
                );
            }
            break :blk p.child;
        },
        .@"struct" => blk: {
            if (!@hasDecl(F, "call")) {
                @compileError(
                    "pguana: transaction expects a function or a struct with a call method",
                );
            }
            break :blk @TypeOf(F.call);
        },
        else => @compileError(
            "pguana: transaction expects a function or a struct with a call method",
        ),
    };
    const info = @typeInfo(fn_type).@"fn";
    if (info.is_generic) {
        @compileError("pguana: a transaction callback must not be generic");
    }
    const ret = info.return_type orelse
        @compileError("pguana: a transaction callback must return an error union");
    if (@typeInfo(ret) != .error_union) {
        @compileError("pguana: a transaction callback must return an error union");
    }
    return err.Error!@typeInfo(ret).error_union.payload;
}

/// True while PostgreSQL has a transaction in progress, including an
/// implicit transaction. This does not test for an explicit BEGIN block.
pub fn inTransaction() bool {
    return c.IsTransactionState();
}

/// PostgreSQL's IsTransactionBlock: true in an explicit block, an implicit
/// multi-statement block or a subtransaction. False for a standalone command.
pub fn inTransactionBlock() bool {
    return c.IsTransactionBlock();
}

/// The extension whose installation or update script is active, otherwise
/// null. This identifies the script, not the library that owns the caller.
pub fn currentExtensionOid() ?Oid {
    if (!c.creating_extension) return null;
    return .{ .value = c.CurrentExtensionObject };
}

/// End the current command for visibility within this transaction. This
/// does not replace an existing snapshot or commit the transaction.
pub fn advanceCommandCounter() err.Error!void {
    try guard.call(c.CommandCounterIncrement, .{});
}

/// Invalidate saved plans and cached expressions in this backend, as with
/// DISCARD PLANS. Prepared statements remain available for the next execution.
pub fn discardPlans() err.Error!void {
    try guard.call(c.ResetPlanCache, .{});
}
