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

/// A `std.log` handler that writes to the PostgreSQL server log. pguana's
/// generated library entry installs this as `std_options.logFn`, so
/// `std.log.info` and scoped loggers from extension code and its dependencies
/// land in the server log. `err` and `warn` map to PostgreSQL WARNING, `info`
/// to LOG, and `debug` to DEBUG1. The scope name prefixes non-default scopes.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    const pg_level: Level = switch (level) {
        .err, .warn => .warning,
        .info => .log,
        .debug => .debug,
    };
    if (comptime scope == .default) {
        emit(pg_level, format, args);
    } else {
        emit(pg_level, @tagName(scope) ++ ": " ++ format, args);
    }
}

/// Options for the generated entry: the extension resolves `std.log`
/// messages through PostgreSQL.
pub const std_options: std.Options = .{ .logFn = logFn };
