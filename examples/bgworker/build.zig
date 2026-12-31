const std = @import("std");

const pguana = @import("pguana");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    try pguana.extension(b, .{
        .name = "bgworker",
        .version = "0.1.0",
        .comment = "A background worker registered from _PG_init.",
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
