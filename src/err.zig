//! Errors: raising PostgreSQL errors from Zig, and the pending-error slot
//! that carries SQLSTATE, message, detail, and hint across a Zig error return.

const std = @import("std");
const mem = std.mem;

const shim = @import("shim.zig");

pub const Error = error{ PgError, OutOfMemory };

/// SQLSTATE codes pguana knows by name. The five-character code is what goes
/// over the wire.
pub const Code = enum {
    internal_error,
    out_of_memory,
    invalid_parameter_value,
    invalid_text_representation,
    numeric_value_out_of_range,
    undefined_object,
    insufficient_privilege,

    pub fn sqlstate(self: Code) *const [5]u8 {
        return switch (self) {
            .internal_error => "XX000",
            .out_of_memory => "53200",
            .invalid_parameter_value => "22023",
            .invalid_text_representation => "22P02",
            .numeric_value_out_of_range => "22003",
            .undefined_object => "42704",
            .insufficient_privilege => "42501",
        };
    }
};

pub const RaiseOptions = struct {
    detail: ?[]const u8 = null,
    hint: ?[]const u8 = null,
};

fn nul(buf: []u8, s: []const u8) [*:0]const u8 {
    const n = @min(s.len, buf.len - 1);
    // buf[0 .. n + 1] always holds n bytes and the sentinel.
    const z = mem.printSentinel(buf[0 .. n + 1], "{s}", .{s[0..n]}, 0) catch unreachable;
    return z.ptr;
}

/// Record a PostgreSQL error report in the pending slot and return
/// `error.PgError`. The function's own defers run; the wrapper re-raises the
/// slot when the error reaches the boundary.
pub fn raise(code: Code, message: []const u8, options: RaiseOptions) Error {
    var message_buf: [shim.slot_len]u8 = undefined;
    var detail_buf: [shim.slot_len]u8 = undefined;
    var hint_buf: [shim.slot_len]u8 = undefined;
    const message_z = nul(&message_buf, message);
    const detail_z: ?[*:0]const u8 = if (options.detail) |d| nul(&detail_buf, d) else null;
    const hint_z: ?[*:0]const u8 = if (options.hint) |h| nul(&hint_buf, h) else null;
    shim.pguana_slot_set(code.sqlstate(), message_z, detail_z, hint_z);
    return error.PgError;
}

pub fn raiseFmt(comptime code: Code, comptime fmt: []const u8, args: anytype) Error {
    var buf: [shim.slot_len]u8 = undefined;
    const message = mem.print(&buf, fmt, args) catch fmt;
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
    if (e == error.OutOfMemory) {
        shim.pguana_slot_set(Code.out_of_memory.sqlstate(), "out of memory", null, null);
        return;
    }
    var buf: [shim.slot_len]u8 = undefined;
    const message = mem.print(
        &buf,
        "unhandled Zig error: {s}",
        .{@errorName(e)},
    ) catch "unhandled Zig error";
    var zbuf: [shim.slot_len]u8 = undefined;
    const z = nul(&zbuf, message);
    shim.pguana_slot_set(Code.internal_error.sqlstate(), z, null, null);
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
    shim.pguana_slot_clear();
}
