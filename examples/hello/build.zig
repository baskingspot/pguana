const std = @import("std");

const pguana = @import("pguana");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    try pguana.extension(b, .{
        .name = "hello",
        .version = "0.1.0",
        .comment = "A friendly greeting from Zig.",
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
