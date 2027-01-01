const std = @import("std");

const pguana = @import("pguana");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    try pguana.extension(b, .{
        .name = "catalog",
        .version = "0.1.0",
        .comment = "Open relations, look up system cache entries, and scan catalogs.",
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
