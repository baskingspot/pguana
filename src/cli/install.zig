//! `pguana install`: copy the built library and extension scripts into a
//! PostgreSQL installation, with an optional DESTDIR prefix.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const mem = std.mem;
const testing = std.testing;

const cli = @import("cli");

const helpers = @import("helpers.zig");
const Context = helpers.Context;
const options = @import("options.zig");
const pgconfig = @import("pgconfig.zig");
const testutil = @import("testutil.zig");

const usage =
    \\usage: pguana install --root DIR --name NAME --pg-config PATH [--destdir DIR]
    \\  --root DIR          project root (default .)
    \\  --name NAME         extension name (default: the single *.control file)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  --destdir DIR       prefix every install path with DIR
    \\  -h, --help          show this help
    \\
;

pub const Parsed = union(enum) {
    options: options.Options,
    help: void,
};

pub fn parse(ctx: *Context, tokens: []const []const u8) !Parsed {
    var args: cli.Args = .fromSlice(tokens);
    args.program_name = ctx.prog;
    var opts: options.Options = .{};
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
            } else if (opt.is("pg-config", null)) {
                opts.pg_config = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("destdir", null)) {
                opts.destdir = try helpers.takeValue(ctx, &args, opt, usage);
            } else {
                return helpers.usage(ctx, usage, "unknown option '{f}'", .{opt});
            }
        },
    };
    return .{ .options = opts };
}

pub fn command(ctx: *Context, tokens: []const []const u8) !u8 {
    const opts = switch (try parse(ctx, tokens)) {
        .help => return 0,
        .options => |value| value,
    };

    const paths = try options.resolvePaths(ctx, opts, true);
    const pg = try pgconfig.resolve(ctx, paths.pg_config);
    const io = ctx.io;
    const arena = ctx.arena;

    const lib_src = try path.join(arena, &.{
        paths.root,
        "zig-out",
        "lib",
        try arena.print("{s}.so", .{paths.name}),
    });
    const ext_src_dir = try path.join(arena, &.{ paths.root, "zig-out", "share", "extension" });
    if (!helpers.fileExists(io, lib_src)) {
        try helpers.report(ctx, "built library not found at {s}", .{lib_src});
        return error.Reported;
    }

    const pkglibdir = try helpers.applyDestdir(arena, opts.destdir, pg.pkglibdir);
    const sharedir = try helpers.applyDestdir(arena, opts.destdir, pg.sharedir);
    const ext_dest_dir = try path.join(arena, &.{ sharedir, "extension" });
    try ensureDir(ctx, pkglibdir);
    try ensureDir(ctx, ext_dest_dir);

    const lib_dest = try path.join(arena, &.{
        pkglibdir,
        try arena.print("{s}.so", .{paths.name}),
    });
    try copyInto(ctx, lib_src, lib_dest);

    var src_dir = Dir.openDirAbsolute(io, ext_src_dir, .{ .iterate = true }) catch |err| {
        try helpers.report(ctx, "cannot open {s}: {s}", .{ ext_src_dir, @errorName(err) });
        return error.Reported;
    };
    defer src_dir.close(io);

    const control_name = try arena.print("{s}.control", .{paths.name});
    var iterator = src_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const file_name = try arena.dupe(u8, entry.name);
        const src = try path.join(arena, &.{ ext_src_dir, file_name });
        const dest = try path.join(arena, &.{ ext_dest_dir, file_name });
        if (mem.eql(u8, file_name, control_name)) {
            const content = (try helpers.readFileIfExists(arena, io, src, 1 << 20)) orelse {
                try helpers.report(ctx, "cannot read '{s}'", .{src});
                return error.Reported;
            };
            const installed = try helpers.controlForInstall(arena, content, paths.name);
            try helpers.writeFileAbsolute(io, dest, installed);
        } else {
            try copyInto(ctx, src, dest);
        }
    }
    return 0;
}

fn ensureDir(ctx: *Context, dir: []const u8) !void {
    Dir.cwd().createDirPath(ctx.io, dir) catch |err| {
        try helpers.report(ctx, "cannot create directory '{s}': {s}", .{
            dir,
            @errorName(err),
        });
        switch (err) {
            error.ReadOnlyFileSystem, error.AccessDenied => {
                try helpers.report(ctx, "the destination is not writable; " ++
                    "pass --destdir DIR (zig build install-pg -- --destdir DIR) " ++
                    "or point PG_CONFIG at a writable PostgreSQL install", .{});
            },
            else => {},
        }
        return error.Reported;
    };
}

fn copyInto(ctx: *Context, src: []const u8, dest: []const u8) !void {
    Dir.copyFileAbsolute(src, dest, ctx.io, .{ .make_path = true }) catch |err| {
        try helpers.report(ctx, "cannot copy '{s}' to '{s}': {s}", .{
            src,
            dest,
            @errorName(err),
        });
        switch (err) {
            error.ReadOnlyFileSystem, error.AccessDenied => {
                try helpers.report(ctx, "the destination is not writable; " ++
                    "pass --destdir DIR (zig build install-pg -- --destdir DIR) " ++
                    "or point PG_CONFIG at a writable PostgreSQL install", .{});
            },
            else => {},
        }
        return error.Reported;
    };
}

test "install flag parsing takes every documented flag" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{
        "--root",      "proj",
        "--name",      "hello",
        "--pg-config", "/pg/pg_config",
        "--destdir",   "/stage",
    });
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("proj", opts.root);
    try testing.expectEqualStrings("hello", opts.name.?);
    try testing.expectEqualStrings("/pg/pg_config", opts.pg_config.?);
    try testing.expectEqualStrings("/stage", opts.destdir.?);
}

test "install rejects an unknown option" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    try testing.expectError(error.Usage, parse(&fixture.ctx, &.{"--nope"}));
}
