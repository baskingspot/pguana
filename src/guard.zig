//! The guard: call a PostgreSQL C function with a PostgreSQL exception
//! frame around it, so an `ereport(ERROR)` longjmp comes back as
//! `error.PgError` and the caller's Zig frames unwind normally.

const std = @import("std");

const err = @import("err.zig");
const shim = @import("shim.zig");

/// True after a guarded call caught a PostgreSQL error in this transaction.
/// Only a successful subtransaction rollback clears it.
pub fn isPoisoned() bool {
    return shim.pguana_is_poisoned();
}

/// True when a caught error was a query cancel (57014). A cancel is never
/// swallowed, even inside a subtransaction.
pub fn cancelPending() bool {
    return shim.pguana_is_cancel_pending();
}

/// Clear the poisoned mark after a subtransaction rollback.
pub fn clearPoison() void {
    shim.pguana_clear_poison();
}

/// Restore the poisoned mark saved before a nested operation.
pub fn setPoisoned(value: bool) void {
    shim.pguana_set_poisoned(value);
}

/// Clear both error flags after a top-level transaction abort.
pub fn clearAllFlags() void {
    shim.pguana_clear_all_flags();
}

pub fn call(
    comptime f: anytype,
    args: std.meta.ArgsTuple(@TypeOf(f)),
) err.Error!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const Fn = @TypeOf(f);
    const ret = @typeInfo(Fn).@"fn".return_type.?;
    const Args = std.meta.ArgsTuple(Fn);
    const Ctx = struct {
        args: Args,
        result: ret,
    };
    var ctx: Ctx = .{
        .args = args,
        .result = if (ret == void) {} else undefined,
    };
    const Thunk = struct {
        fn run(p: *anyopaque) callconv(.c) c_int {
            const c: *Ctx = @ptrCast(@alignCast(p));
            if (ret == void) {
                @call(.auto, f, c.args);
            } else {
                c.result = @call(.auto, f, c.args);
            }
            return 0;
        }
    };
    if (shim.pguana_try(Thunk.run, &ctx) != 0) return error.PgError;
    return ctx.result;
}

/// Like `call`, for a function returning `err.Error!T`: a PostgreSQL
/// longjmp becomes `error.PgError`, and a normal Zig error passes through.
pub fn callCatch(
    comptime f: anytype,
    args: std.meta.ArgsTuple(@TypeOf(f)),
) err.Error!@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.payload {
    const Fn = @TypeOf(f);
    const ret = @typeInfo(Fn).@"fn".return_type.?;
    if (@typeInfo(ret) != .error_union) {
        @compileError("pguana: guard.callCatch expects a function returning an error union");
    }
    const Payload = @typeInfo(ret).error_union.payload;
    const Args = std.meta.ArgsTuple(Fn);
    const Ctx = struct {
        args: Args,
        result: err.Error!Payload = undefined,
    };
    var ctx: Ctx = .{ .args = args };
    const Thunk = struct {
        fn run(p: *anyopaque) callconv(.c) c_int {
            const ctx_ptr: *Ctx = @ptrCast(@alignCast(p));
            ctx_ptr.result = @call(.auto, f, ctx_ptr.args);
            return 0;
        }
    };
    if (shim.pguana_try(Thunk.run, &ctx) != 0) return error.PgError;
    return ctx.result;
}

/// Like `call`, for a read-only PostgreSQL function whose error does not leave
/// transaction state dirty, such as `pg_parse_query`. The caught error is
/// still placed in the pending slot for `err.current()`, but the transaction
/// is not poisoned. Query cancels are never treated as recoverable.
pub fn callRecoverable(
    comptime f: anytype,
    args: std.meta.ArgsTuple(@TypeOf(f)),
) err.Error!@typeInfo(@TypeOf(f)).@"fn".return_type.? {
    const Fn = @TypeOf(f);
    const ret = @typeInfo(Fn).@"fn".return_type.?;
    const Args = std.meta.ArgsTuple(Fn);
    const Ctx = struct {
        args: Args,
        result: ret,
    };
    var ctx: Ctx = .{
        .args = args,
        .result = if (ret == void) {} else undefined,
    };
    const Thunk = struct {
        fn run(p: *anyopaque) callconv(.c) c_int {
            const ctx_ptr: *Ctx = @ptrCast(@alignCast(p));
            if (ret == void) {
                @call(.auto, f, ctx_ptr.args);
            } else {
                ctx_ptr.result = @call(.auto, f, ctx_ptr.args);
            }
            return 0;
        }
    };
    const was_poisoned = shim.pguana_is_poisoned();
    if (shim.pguana_try(Thunk.run, &ctx) != 0) {
        if (shim.pguana_is_cancel_pending()) return error.PgError;
        shim.pguana_set_poisoned(was_poisoned);
        shim.pguana_mark_handled();
        return error.PgError;
    }
    return ctx.result;
}
