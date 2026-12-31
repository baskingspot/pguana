//! PostgreSQL log output: write to the server log from Zig.

const std = @import("std");

const shim = @import("shim.zig");

const Level = enum(c_int) { debug = 0, log = 1, notice = 2, warning = 3 };

fn emit(level: Level, comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    const fallback: [:0]const u8 = "log message too long";
    const message = std.mem.printSentinel(&buf, fmt, args, 0) catch fallback;
    shim.pguana_log(@backingInt(level), message.ptr);
}

/// Write a DEBUG1 message to the PostgreSQL server log.
pub fn debug(comptime fmt: []const u8, args: anytype) void {
    emit(.debug, fmt, args);
}

/// Write a LOG message to the PostgreSQL server log.
pub fn log(comptime fmt: []const u8, args: anytype) void {
    emit(.log, fmt, args);
}

/// Write a NOTICE message to the PostgreSQL server log and client.
pub fn notice(comptime fmt: []const u8, args: anytype) void {
    emit(.notice, fmt, args);
}

/// Write a WARNING message to the PostgreSQL server log and client.
pub fn warning(comptime fmt: []const u8, args: anytype) void {
    emit(.warning, fmt, args);
}
