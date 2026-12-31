//! Transactions: run a callback inside a PostgreSQL internal
//! subtransaction, releasing on success and rolling back on error.

const raw = @import("pguana_raw");

const err = @import("err.zig");
const guard = @import("guard.zig");
const mem = @import("mem.zig");

const Saved = struct {
    context: raw.MemoryContext,
    owner: raw.ResourceOwner,
};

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
/// const id = try pguana.txn.subtransaction(Insert{ .title = title });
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
/// error without rolling back leaves the subtransaction aborted.
pub fn subtransaction(func: anytype) CallResult(@TypeOf(func)) {
    const saved: Saved = .{
        .context = raw.CurrentMemoryContext,
        .owner = raw.CurrentResourceOwner,
    };
    try guard.call(raw.BeginInternalSubTransaction, .{null});
    if (invoke(func)) |value| {
        try release(saved);
        return value;
    } else |e| {
        try rollback(saved);
        return e;
    }
}

fn invoke(func: anytype) CallResult(@TypeOf(func)) {
    switch (@typeInfo(@TypeOf(func))) {
        .@"fn", .pointer => return @call(.auto, func, .{}),
        .@"struct" => return func.call(),
        else => unreachable,
    }
}

fn release(saved: Saved) err.Error!void {
    guard.call(raw.ReleaseCurrentSubTransaction, .{}) catch |e| {
        restore(saved);
        return e;
    };
    restore(saved);
}

fn rollback(saved: Saved) err.Error!void {
    guard.call(raw.RollbackAndReleaseCurrentSubTransaction, .{}) catch |e| {
        restore(saved);
        return e;
    };
    restore(saved);
}

fn restore(saved: Saved) void {
    _ = mem.switchTo(saved.context);
    raw.CurrentResourceOwner = saved.owner;
}

fn CallResult(comptime F: type) type {
    const fn_type = switch (@typeInfo(F)) {
        .@"fn" => F,
        .pointer => |p| blk: {
            if (@typeInfo(p.child) != .@"fn") {
                @compileError(
                    "pguana: subtransaction expects a function or a struct with a call method",
                );
            }
            break :blk p.child;
        },
        .@"struct" => blk: {
            if (!@hasDecl(F, "call")) {
                @compileError(
                    "pguana: subtransaction expects a function or a struct with a call method",
                );
            }
            break :blk @TypeOf(F.call);
        },
        else => @compileError(
            "pguana: subtransaction expects a function or a struct with a call method",
        ),
    };
    const info = @typeInfo(fn_type).@"fn";
    if (info.is_generic) {
        @compileError("pguana: a subtransaction callback must not be generic");
    }
    const ret = info.return_type orelse
        @compileError("pguana: a subtransaction callback must return an error union");
    if (@typeInfo(ret) != .error_union) {
        @compileError("pguana: a subtransaction callback must return an error union");
    }
    return err.Error!@typeInfo(ret).error_union.payload;
}
