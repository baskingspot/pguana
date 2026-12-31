//! PostgreSQL discovery through pg_config: the install paths and the version
//! check. pguana targets PostgreSQL 18 and newer.

const std = @import("std");
const ascii = std.ascii;
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const stdx = @import("stdx");

const helpers = @import("helpers.zig");
const Context = helpers.Context;

pub const min_major = 18;

pub const Pg = struct {
    config: []const u8,
    bindir: []const u8,
    sharedir: []const u8,
    pkglibdir: []const u8,
    version: []const u8,
    major: u32,
};

/// Resolve the install paths from pg_config. `config_arg` is the flag value,
/// $PG_CONFIG, or the `pg_config` found on PATH.
pub fn resolve(ctx: *Context, config_arg: []const u8) !Pg {
    const version = try query(ctx, config_arg, "--version");
    const major = parseMajor(version) orelse {
        try helpers.report(ctx, "cannot parse PostgreSQL version '{s}' from {s}", .{
            version,
            config_arg,
        });
        return error.Reported;
    };
    if (major < min_major) {
        try helpers.report(
            ctx,
            "PostgreSQL {d} or newer is required (found {s}); " ++
                "use the dev shell or pass --pg-config",
            .{ min_major, version },
        );
        return error.Reported;
    }
    return .{
        .config = config_arg,
        .bindir = try query(ctx, config_arg, "--bindir"),
        .sharedir = try query(ctx, config_arg, "--sharedir"),
        .pkglibdir = try query(ctx, config_arg, "--pkglibdir"),
        .version = version,
        .major = major,
    };
}

fn query(ctx: *Context, config_arg: []const u8, flag: []const u8) ![]const u8 {
    var capture = helpers.runCapture(ctx.gpa, ctx.io, &.{ config_arg, flag }) catch |err| {
        try helpers.report(ctx, "cannot run '{s}': {s}", .{ config_arg, @errorName(err) });
        return error.Reported;
    };
    defer capture.deinit(ctx.gpa);
    if (!capture.term.success()) {
        const message = mem.trim(u8, capture.stderr, " \t\r\n");
        try helpers.report(ctx, "'{s} {s}' failed: {s}", .{ config_arg, flag, message });
        return error.Reported;
    }
    return ctx.arena.dupe(u8, mem.trim(u8, capture.stdout, " \t\r\n"));
}

/// The first run of digits in the version text, such as the 18 in
/// "PostgreSQL 18.7".
fn parseMajor(version: []const u8) ?u32 {
    var start: ?usize = null;
    for (version, 0..) |byte, index| {
        if (ascii.isDigit(byte)) {
            if (start == null) start = index;
        } else if (start) |first| {
            return stdx.fmt.atoi(u32, version[first..index]) catch null;
        }
    }
    if (start) |first| {
        return stdx.fmt.atoi(u32, version[first..]) catch null;
    }
    return null;
}

test "parseMajor reads the PostgreSQL version line" {
    try testing.expectEqual(@as(?u32, 18), parseMajor("PostgreSQL 18.7"));
    try testing.expectEqual(@as(?u32, 18), parseMajor("PostgreSQL 18beta1"));
    try testing.expectEqual(@as(?u32, 9), parseMajor("PostgreSQL 9.6.24"));
    try testing.expectEqual(@as(?u32, null), parseMajor("unknown"));
}

test "parseMajor rejects a version with no digits" {
    try testing.expect(parseMajor("PostgreSQL") == null);
}
