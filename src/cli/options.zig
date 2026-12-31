//! Command options and the default paths under a project root.

const std = @import("std");
const ArenaAllocator = std.heap.ArenaAllocator;
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;

const helpers = @import("helpers.zig");
const Context = helpers.Context;

pub const default_port: u16 = 55432;

// ast-grep-ignore: public-struct-field-default -- options bag: flags override defaults
pub const Options = struct {
    root: []const u8 = ".",
    pg_config: ?[]const u8 = null,
    name: ?[]const u8 = null,
    share: ?[]const u8 = null,
    lib: ?[]const u8 = null,
    test_share: ?[]const u8 = null,
    test_lib: ?[]const u8 = null,
    port: u16 = default_port,
    keep: bool = false,
    add: ?[]const u8 = null,
    auto: bool = false,
    filter: ?[]const u8 = null,
    count: u32 = 1,
    benchtime: ?[]const u8 = null,
    no_env: bool = false,
    destdir: ?[]const u8 = null,
};

pub const Paths = struct {
    root: []const u8,
    pg_config: []const u8,
    name: []const u8,
    share: []const u8,
    lib: []const u8,
    test_share: []const u8,
    test_lib: []const u8,
};

/// Fill in the defaults and resolve every path. `pg_config` stays the
/// unresolved flag value (or bare `pg_config`); pgconfig.resolve runs it.
pub fn resolvePaths(ctx: *Context, opts: Options, need_name: bool) !Paths {
    const io = ctx.io;
    const arena = ctx.arena;
    const root: []const u8 = Dir.cwd().realPathFileAlloc(io, opts.root, arena) catch |err| {
        try helpers.report(ctx, "cannot resolve root '{s}': {s}", .{ opts.root, @errorName(err) });
        return error.Reported;
    };
    const pg_config = opts.pg_config orelse envPgConfig(ctx) orelse "pg_config";
    const name = if (need_name) try resolveName(ctx, root, opts.name) else opts.name orelse "";

    const share_default = try path.join(arena, &.{ root, "zig-out", "share" });
    const lib_default = try path.join(arena, &.{ root, "zig-out", "lib" });
    const test_share_default = try path.join(arena, &.{ root, "zig-out", "test", "share" });
    const test_lib_default = try path.join(arena, &.{ root, "zig-out", "test", "lib" });

    return .{
        .root = root,
        .pg_config = pg_config,
        .name = name,
        .share = try pickAbsolute(ctx, opts.share, share_default),
        .lib = try pickAbsolute(ctx, opts.lib, lib_default),
        .test_share = try pickAbsolute(ctx, opts.test_share, test_share_default),
        .test_lib = try pickAbsolute(ctx, opts.test_lib, test_lib_default),
    };
}

fn envPgConfig(ctx: *Context) ?[]const u8 {
    const value = ctx.environ.getPosix("PG_CONFIG") orelse return null;
    if (value.len == 0) return null;
    return value;
}

fn pickAbsolute(ctx: *Context, given: ?[]const u8, fallback: []const u8) ![]const u8 {
    const value = given orelse return fallback;
    return helpers.resolveAbsolute(ctx.arena, ctx.io, value);
}

/// Find the extension name from the single *.control file under
/// <root>/zig-out/share/extension.
fn resolveName(ctx: *Context, root: []const u8, given: ?[]const u8) ![]const u8 {
    if (given) |name| return name;
    const io = ctx.io;
    const arena = ctx.arena;
    const ext_dir = try path.join(arena, &.{ root, "zig-out", "share", "extension" });
    var dir = Dir.openDirAbsolute(io, ext_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => {
            try helpers.report(ctx, "no extension control file under {s}; pass --name", .{ext_dir});
            return error.Reported;
        },
        else => return err,
    };
    defer dir.close(io);

    var found: ?[]const u8 = null;
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        if (!mem.endsWith(u8, entry.name, ".control")) continue;
        count += 1;
        if (found == null) {
            const stem = entry.name[0 .. entry.name.len - ".control".len];
            found = try arena.dupe(u8, stem);
        }
    }
    if (count == 1) return found.?;
    if (count == 0) {
        try helpers.report(ctx, "no extension control file under {s}; pass --name", .{ext_dir});
        return error.Reported;
    }
    try helpers.report(ctx, "multiple extension control files under {s}; pass --name", .{ext_dir});
    return error.Reported;
}

test "defaults resolve under an absolute root" {
    var out_buffer: [256]u8 = undefined;
    var err_buffer: [256]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buffer);
    var err_writer: Io.Writer = .fixed(&err_buffer);
    var env_map: process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .arena = arena.allocator(),
        .stdout = &out_writer,
        .stderr = &err_writer,
        .environ = process.Environ.empty,
        .environ_map = &env_map,
        .prog = "pguana",
    };

    const paths = try resolvePaths(&ctx, .{ .name = "hello" }, true);
    try testing.expect(path.isAbsolute(paths.root));
    try testing.expectEqualStrings("pg_config", paths.pg_config);
    try testing.expectEqualStrings("hello", paths.name);
    try testing.expectStringEndsWith(paths.share, "zig-out/share");
    try testing.expectStringEndsWith(paths.lib, "zig-out/lib");
    try testing.expectStringEndsWith(paths.test_share, "zig-out/test/share");
    try testing.expectStringEndsWith(paths.test_lib, "zig-out/test/lib");
}

test "explicit paths are kept or made absolute" {
    var out_buffer: [256]u8 = undefined;
    var err_buffer: [256]u8 = undefined;
    var out_writer: Io.Writer = .fixed(&out_buffer);
    var err_writer: Io.Writer = .fixed(&err_buffer);
    var env_map: process.Environ.Map = .init(testing.allocator);
    defer env_map.deinit();
    var arena: ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var ctx: Context = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .arena = arena.allocator(),
        .stdout = &out_writer,
        .stderr = &err_writer,
        .environ = process.Environ.empty,
        .environ_map = &env_map,
        .prog = "pguana",
    };

    const paths = try resolvePaths(&ctx, .{
        .pg_config = "/opt/pg/bin/pg_config",
        .name = "hello",
        .share = "/abs/share",
        .lib = "relative/lib",
    }, true);
    try testing.expectEqualStrings("/opt/pg/bin/pg_config", paths.pg_config);
    try testing.expectEqualStrings("/abs/share", paths.share);
    try testing.expect(path.isAbsolute(paths.lib));
    try testing.expectStringEndsWith(paths.lib, "relative/lib");
}
