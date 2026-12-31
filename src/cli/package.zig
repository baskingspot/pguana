//! `pguana package`: stage the built extension under `dist/` and write a
//! tarball of the install tree.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const cli = @import("cli");

const helpers = @import("helpers.zig");
const Context = helpers.Context;
const options = @import("options.zig");
const testutil = @import("testutil.zig");

const usage =
    \\usage: pguana package --root DIR --name NAME [--version VERSION]
    \\  --root DIR            project root (default .)
    \\  --name NAME           extension name (default: the single *.control file)
    \\  --version VERSION     package version (default: default_version in the control file)
    \\  -h, --help            show this help
    \\
;

pub const Parsed = union(enum) {
    run: struct {
        options: options.Options,
        version: ?[]const u8,
    },
    help: void,
};

pub fn parse(ctx: *Context, tokens: []const []const u8) !Parsed {
    var args: cli.Args = .fromSlice(tokens);
    args.program_name = ctx.prog;
    var opts: options.Options = .{};
    var version: ?[]const u8 = null;
    while (args.next()) |tok| switch (tok) {
        .positional => |value| {
            return helpers.usage(ctx, usage, "unexpected argument '{s}'", .{value});
        },
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                _ = try helpers.showHelp(ctx, usage);
                return .{ .help = {} };
            }
            if (opt.is("root", null)) {
                opts.root = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("name", null)) {
                opts.name = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("version", null)) {
                version = try helpers.takeValue(ctx, &args, opt, usage);
            } else {
                return helpers.usage(ctx, usage, "unknown option '{f}'", .{opt});
            }
        },
    };
    return .{ .run = .{ .options = opts, .version = version } };
}

pub fn command(ctx: *Context, tokens: []const []const u8) !u8 {
    const parsed = switch (try parse(ctx, tokens)) {
        .help => return 0,
        .run => |value| value,
    };
    const opts = parsed.options;
    const version_opt = parsed.version;

    const paths = try options.resolvePaths(ctx, opts, true);
    const io = ctx.io;
    const arena = ctx.arena;

    const ext_dir = try path.join(arena, &.{ paths.share, "extension" });
    const control_path = try path.join(arena, &.{ ext_dir, try arena.print("{s}.control", .{
        paths.name,
    }) });
    const version = blk: {
        if (version_opt) |v| break :blk v;
        const content = (try helpers.readFileIfExists(arena, io, control_path, 1 << 20)) orelse {
            try helpers.report(ctx, "control file not found at {s}", .{control_path});
            return error.Reported;
        };
        break :blk parseDefaultVersion(content) orelse {
            try helpers.report(ctx, "no default_version in {s}", .{control_path});
            return error.Reported;
        };
    };

    const lib_file = try findLibrary(arena, io, paths.lib, paths.name);
    if (lib_file == null) {
        try helpers.report(ctx, "built library for {s} not found in {s}", .{
            paths.name,
            paths.lib,
        });
        return error.Reported;
    }

    var root_dir = Dir.openDirAbsolute(io, paths.root, .{}) catch |err| {
        try helpers.report(ctx, "cannot open {s}: {s}", .{ paths.root, @errorName(err) });
        return error.Reported;
    };
    defer root_dir.close(io);

    const stage_name = try arena.print("{s}-{s}", .{ paths.name, version });
    const dist_rel = try path.join(arena, &.{ "dist", stage_name });
    // ziglint-ignore: Z026 -- a missing previous dist tree is fine
    root_dir.deleteTree(io, dist_rel) catch {};
    try helpers.makeDirPath(ctx, try path.join(arena, &.{ paths.root, dist_rel, "lib" }));
    const stage_ext = try path.join(arena, &.{ paths.root, dist_rel, "share", "extension" });
    try helpers.makeDirPath(ctx, stage_ext);

    const lib_name = try arena.print("{s}.{s}", .{ paths.name, libSuffix(lib_file.?) });
    const lib_src = try path.join(arena, &.{ paths.lib, lib_file.? });
    const lib_dest = try path.join(arena, &.{ paths.root, dist_rel, "lib", lib_name });
    try Dir.copyFileAbsolute(lib_src, lib_dest, io, .{ .make_path = true });

    var src_dir = Dir.openDirAbsolute(io, ext_dir, .{ .iterate = true }) catch |err| {
        try helpers.report(ctx, "cannot open {s}: {s}", .{ ext_dir, @errorName(err) });
        return error.Reported;
    };
    defer src_dir.close(io);
    const control_name = try arena.print("{s}.control", .{paths.name});
    var iterator = src_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const name = try arena.dupe(u8, entry.name);
        const src = try path.join(arena, &.{ ext_dir, name });
        const dest = try path.join(arena, &.{ stage_ext, name });
        if (mem.eql(u8, name, control_name)) {
            const content = (try helpers.readFileIfExists(arena, io, src, 1 << 20)) orelse {
                try helpers.report(ctx, "cannot read '{s}'", .{src});
                return error.Reported;
            };
            const packaged = try helpers.controlForInstall(arena, content, paths.name);
            try helpers.writeFileAbsolute(io, dest, packaged);
        } else {
            try Dir.copyFileAbsolute(src, dest, io, .{ .make_path = true });
        }
    }

    const tarball_rel = try arena.print("dist/{s}-{s}.tar.gz", .{ paths.name, version });
    const tarball = try path.join(arena, &.{ paths.root, tarball_rel });
    const argv = [_][]const u8{
        "tar", "-czf", tarball, "-C", try path.join(arena, &.{ paths.root, "dist" }), stage_name,
    };
    var capture = helpers.runCapture(ctx.gpa, io, &argv) catch |err| {
        try helpers.report(ctx, "cannot run tar: {s}", .{@errorName(err)});
        return error.Reported;
    };
    defer capture.deinit(ctx.gpa);
    if (!capture.term.success()) {
        const detail = mem.trim(u8, capture.stderr, " \r\n");
        try helpers.report(ctx, "tar failed: {s}", .{detail});
        return error.Reported;
    }

    try ctx.stdout.print("{s}\n{s}\n", .{ dist_rel, tarball_rel });
    return 0;
}

fn libSuffix(file: []const u8) []const u8 {
    if (mem.endsWith(u8, file, ".dylib")) return "dylib";
    return "so";
}

fn findLibrary(
    arena: Allocator,
    io: Io,
    lib_dir: []const u8,
    name: []const u8,
) !?[]const u8 {
    const so = try arena.print("{s}.so", .{name});
    if (helpers.fileExists(io, try path.join(arena, &.{ lib_dir, so }))) return so;
    const dylib = try arena.print("{s}.dylib", .{name});
    if (helpers.fileExists(io, try path.join(arena, &.{ lib_dir, dylib }))) return dylib;
    return null;
}

fn parseDefaultVersion(content: []const u8) ?[]const u8 {
    const key = "default_version";
    const start = mem.find(u8, content, key) orelse return null;
    const quote = mem.findScalarPos(u8, content, start, '\'') orelse return null;
    const end = mem.findScalarPos(u8, content, quote + 1, '\'') orelse return null;
    return content[quote + 1 .. end];
}

test "package flag parsing takes root, name, and version" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{
        "--root",    "proj",
        "--name",    "hello",
        "--version", "0.1.0",
    });
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .run => |value| value.options,
    };
    try testing.expectEqualStrings("proj", opts.root);
    try testing.expectEqualStrings("hello", opts.name.?);
}

test "parseDefaultVersion reads the control file" {
    const content = "comment = 'x'\ndefault_version = '0.2.3'\n";
    try testing.expectEqualStrings("0.2.3", parseDefaultVersion(content).?);
    try testing.expectEqual(@as(?[]const u8, null), parseDefaultVersion("nothing here"));
}
