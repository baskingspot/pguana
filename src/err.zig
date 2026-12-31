//! Errors: raising PostgreSQL errors from Zig, and the pending-error slot
//! that carries SQLSTATE, message, detail, and hint across a Zig error return.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;

const pg = @import("pg");
const c = @import("pguana_c");

const shim = @import("shim.zig");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const Error = error{ PgError, OutOfMemory };

/// SQLSTATE codes. Same enum as pg's wire codec, so a code raised here is the
/// code a client sees, with no second table.
pub const SqlState = pg.sqlstate.SqlState;

pub const RaiseOptions = struct {
    detail: ?[]const u8 = null,
    hint: ?[]const u8 = null,
};

/// Record a PostgreSQL error report in the pending slot and return
/// `error.PgError`. The function's own defers run; the wrapper re-raises the
/// slot when the error reaches the boundary.
pub fn raise(code: SqlState, message: []const u8, options: RaiseOptions) Error {
    if (shim.pguana_outer_error_propagating()) return error.PgError;
    shim.pguana_slot_setn(
        @backingInt(code),
        message.ptr,
        @intCast(message.len),
        if (options.detail) |d| d.ptr else null,
        if (options.detail) |d| @intCast(d.len) else 0,
        if (options.hint) |h| h.ptr else null,
        if (options.hint) |h| @intCast(h.len) else 0,
    );
    return error.PgError;
}

pub fn raiseFmt(code: SqlState, comptime fmt: []const u8, args: anytype) Error {
    var buf: [shim.slot_len]u8 = undefined;
    const message = mem.print(&buf, fmt, args) catch "error message too long";
    return raise(code, message, .{});
}

/// Record an arbitrary Zig error in the pending slot. `error.PgError` keeps
/// the report it already carries.
pub fn record(e: anyerror) Error {
    recordIntoSlot(e);
    return error.PgError;
}

fn recordIntoSlot(e: anyerror) void {
    if (e == error.PgError) return;
    if (shim.pguana_outer_error_propagating()) return;
    if (e == error.OutOfMemory) {
        shim.pguana_slot_set(@backingInt(SqlState.out_of_memory), "out of memory", null, null);
        return;
    }
    var buf: [shim.slot_len]u8 = undefined;
    const message = mem.print(
        &buf,
        "unhandled Zig error: {s}",
        .{@errorName(e)},
    ) catch "unhandled Zig error";
    shim.pguana_slot_setn(
        @backingInt(SqlState.internal_error),
        message.ptr,
        @intCast(message.len),
        null,
        0,
        null,
        0,
    );
}

/// Record an error and raise it immediately. Use this in callbacks that return
/// nothing, such as hooks and background worker mains.
pub fn fail(code: SqlState, message: []const u8, options: RaiseOptions) noreturn {
    rethrow(raise(code, message, options));
}

/// Format and raise a PostgreSQL error immediately.
pub fn failFmt(code: SqlState, comptime fmt: []const u8, args: anytype) noreturn {
    rethrow(raiseFmt(code, fmt, args));
}

/// Re-raise the pending slot as a PostgreSQL ERROR. Does not return.
pub fn rethrow(e: anyerror) noreturn {
    recordIntoSlot(e);
    shim.pguana_raise_slot();
}

pub const Report = struct {
    sqlstate: []const u8,
    message: []const u8,
    detail: []const u8,
    hint: []const u8,
};

/// The pending report, borrowed from the shim's slot.
pub fn current() Report {
    return .{
        .sqlstate = mem.span(shim.pguana_slot_sqlstate()),
        .message = mem.span(shim.pguana_slot_message()),
        .detail = mem.span(shim.pguana_slot_detail()),
        .hint = mem.span(shim.pguana_slot_hint()),
    };
}

pub fn clear() void {
    if (shim.pguana_is_poisoned() or shim.pguana_is_cancel_pending()) return;
    if (shim.pguana_slot_is_outer()) return;
    shim.pguana_slot_clear();
}

/// One exported function/callback boundary. Enter before running user code,
/// then call `finish` or `check` exactly once. A nested boundary restores the
/// outer pending error instead of clearing it.
const EntryMc = if (runtime_safety) c.MemoryContext else void;

comptime {
    if (!runtime_safety) assert(@sizeOf(EntryMc) == 0);
}

pub const Boundary = struct {
    active: bool,
    entry_mc: EntryMc,

    pub fn check(self: *Boundary) void {
        if (!self.active) return;
        self.active = false;
        if (shim.pguana_poisoned or shim.pguana_cancel_pending) {
            shim.pguana_boundary_leave(false);
            rethrow(error.PgError);
        }
        if (comptime runtime_safety) {
            assert(c.CurrentMemoryContext == self.entry_mc);
        }
        const depth = shim.pguana_boundary_depth;
        if (shim.pguana_slot_live and shim.pguana_slot_owner_depth == depth) {
            shim.pguana_boundary_leave(true);
        } else if (depth > 0) {
            shim.pguana_boundary_depth = depth - 1;
        }
    }

    pub fn finish(self: *Boundary, comptime T: type, result: Error!T) T {
        const value = result catch |e| {
            if (self.active) {
                self.active = false;
                shim.pguana_boundary_leave(false);
            }
            rethrow(e);
        };
        self.check();
        return value;
    }

    pub fn fail(self: *Boundary, e: anyerror) noreturn {
        if (self.active) {
            self.active = false;
            shim.pguana_boundary_leave(false);
        }
        rethrow(e);
    }
};

fn captureCurrentContext() EntryMc {
    if (comptime runtime_safety) return c.CurrentMemoryContext;
    return {};
}

pub fn beginBoundary() Boundary {
    shim.pguana_boundary_depth += 1;
    return .{ .active = true, .entry_mc = captureCurrentContext() };
}
