//! `pguana run`: ensure the dev cluster, recreate the extension in its dev
//! database unless --keep, and exec psql against it.

const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;
const mem = std.mem;
const testing = std.testing;

const cli = @import("cli");

const cluster = @import("cluster.zig");
const helpers = @import("helpers.zig");
const Context = helpers.Context;
const options = @import("options.zig");
const pgconfig = @import("pgconfig.zig");
const testutil = @import("testutil.zig");
const wire = @import("wire.zig");

const usage =
    \\usage: pguana run --root DIR --name NAME --pg-config PATH --share DIR --lib DIR
    \\                  [--keep] [-- psql args]
    \\  --root DIR          project root (default .)
    \\  --name NAME         extension name (default: the single *.control file)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  --share DIR         extension share directory (default <root>/zig-out/share)
    \\  --lib DIR           library directory (default <root>/zig-out/lib)
    \\  --keep              do not drop and recreate the extension
    \\  -h, --help          show this help
    \\  -- ARGS             pass ARGS to psql
    \\
;

pub const RunArgs = struct {
    options: options.Options,
    passthrough: []const []const u8,
};

pub const Parsed = union(enum) {
    run: RunArgs,
    help: void,
};

pub fn parse(ctx: *Context, tokens: []const []const u8) !Parsed {
    var split = tokens.len;
    for (tokens, 0..) |token, index| {
        if (mem.eql(u8, token, "--")) {
            split = index;
            break;
        }
    }
    const own = tokens[0..split];
    const passthrough: []const []const u8 = if (split < tokens.len)
        tokens[split + 1 ..]
    else
        &.{};

    var args: cli.Args = .fromSlice(own);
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
            } else if (opt.is("share", null)) {
                opts.share = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("lib", null)) {
                opts.lib = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.isSwitch("keep", null)) {
                opts.keep = true;
            } else {
                return helpers.usage(ctx, usage, "unknown option '{f}'", .{opt});
            }
        },
    };
    return .{ .run = .{ .options = opts, .passthrough = passthrough } };
}

pub fn command(ctx: *Context, tokens: []const []const u8) !u8 {
    const parsed = switch (try parse(ctx, tokens)) {
        .help => return 0,
        .run => |value| value,
    };
    const opts = parsed.options;

    const paths = try options.resolvePaths(ctx, opts, true);
    const postgres = try pgconfig.resolve(ctx, paths.pg_config);

    var dev = try cluster.initDev(
        ctx,
        paths.root,
        postgres,
        paths.share,
        paths.lib,
        options.default_port,
    );
    try cluster.devStart(ctx, &dev);
    const port = try cluster.devPort(ctx, &dev);

    const db_name = try ctx.arena.print("{s}_dev", .{paths.name});
    const ext_ident = try helpers.quoteIdent(ctx.arena, paths.name);
    try ensureDevDatabase(ctx, &dev, port, db_name);

    const exists = try extensionExists(ctx, &dev, port, db_name, paths.name);
    if (!opts.keep or !exists) {
        var client = try connectTo(ctx, &dev, port, db_name);
        defer client.deinit();
        if (!opts.keep) {
            const sql = try ctx.arena.print("DROP EXTENSION IF EXISTS {s} CASCADE", .{ext_ident});
            var outcome = try client.query(ctx.gpa, sql);
            defer outcome.deinit();
            if (outcome.error_info) |*err| {
                try wire.printError(ctx.stderr, "DROP EXTENSION failed", err);
                return error.Reported;
            }
        }
        {
            const sql = try ctx.arena.print("CREATE EXTENSION {s}", .{ext_ident});
            var outcome = try client.query(ctx.gpa, sql);
            defer outcome.deinit();
            if (outcome.error_info) |*err| {
                try wire.printError(ctx.stderr, "CREATE EXTENSION failed", err);
                return error.Reported;
            }
        }
    }

    try ctx.stderr.print(
        "pguana: psql -h {s} -p {d} -U postgres -d {s}\n",
        .{ dev.socket_dir, port, db_name },
    );
    const psql = try path.join(ctx.arena, &.{ postgres.bindir, "psql" });
    const port_text = try ctx.arena.print("{d}", .{port});
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{
        psql, "-U", "postgres", "-h", dev.socket_dir, "-p", port_text, "-d", db_name,
    });
    try argv.appendSlice(ctx.arena, parsed.passthrough);

    try ctx.stdout.flush();
    try ctx.stderr.flush();
    // replace returns only on failure; success hands the process to psql.
    const replace_err = std.process.replace(ctx.io, .{ .argv = argv.items });
    try helpers.report(ctx, "cannot exec psql: {s}", .{@errorName(replace_err)});
    return 1;
}

fn extensionExists(
    ctx: *Context,
    dev: *const cluster.Dev,
    port: u16,
    db_name: []const u8,
    ext_name: []const u8,
) !bool {
    var client = try connectTo(ctx, dev, port, db_name);
    defer client.deinit();
    var outcome = try client.query(ctx.gpa, "SELECT extname FROM pg_extension");
    defer outcome.deinit();
    if (outcome.error_info) |*err| {
        try wire.printError(ctx.stderr, "cannot list extensions", err);
        return error.Reported;
    }
    for (outcome.rows) |row| {
        if (row.len > 0) {
            if (row[0]) |value| {
                if (mem.eql(u8, value, ext_name)) return true;
            }
        }
    }
    return false;
}

/// Create `db_name` on the dev cluster if it does not exist.
pub fn ensureDevDatabase(
    ctx: *Context,
    dev: *const cluster.Dev,
    port: u16,
    db_name: []const u8,
) !void {
    const db_ident = try helpers.quoteIdent(ctx.arena, db_name);
    var client = try connectTo(ctx, dev, port, "postgres");
    defer client.deinit();
    {
        var existing = try client.query(ctx.gpa, "SELECT datname FROM pg_database");
        defer existing.deinit();
        if (existing.error_info) |*err| {
            try wire.printError(ctx.stderr, "cannot list databases", err);
            return error.Reported;
        }
        for (existing.rows) |row| {
            if (row.len > 0) {
                if (row[0]) |value| {
                    if (mem.eql(u8, value, db_name)) return;
                }
            }
        }
    }
    const sql = try ctx.arena.print("CREATE DATABASE {s}", .{db_ident});
    var outcome = try client.query(ctx.gpa, sql);
    defer outcome.deinit();
    if (outcome.error_info) |*err| {
        try wire.printError(ctx.stderr, "CREATE DATABASE failed", err);
        return error.Reported;
    }
}

fn connectTo(
    ctx: *Context,
    dev: *const cluster.Dev,
    port: u16,
    database: []const u8,
) !wire.Client {
    var failure: ?wire.Failure = null;
    defer {
        if (failure) |*info| info.deinit();
    }
    return wire.connect(ctx.io, ctx.gpa, .{
        .socket_dir = dev.socket_dir,
        .port = port,
        .database = database,
    }, &failure) catch |err| {
        if (failure) |*info| {
            try wire.printError(ctx.stderr, "connection rejected", &info.error_info);
        } else {
            try helpers.report(ctx, "cannot connect to dev cluster: {s}", .{@errorName(err)});
        }
        return error.Reported;
    };
}

test "run parses flags and keeps everything after -- for psql" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{
        "--root",      "proj",
        "--name",      "hello",
        "--pg-config", "/pg/pg_config",
        "--share",     "/s",
        "--lib",       "/l",
        "--keep",      "--",
        "-c",          "select 1",
    });
    const run_args = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .run => |value| value,
    };
    try testing.expectEqualStrings("proj", run_args.options.root);
    try testing.expectEqualStrings("hello", run_args.options.name.?);
    try testing.expectEqualStrings("/pg/pg_config", run_args.options.pg_config.?);
    try testing.expectEqualStrings("/s", run_args.options.share.?);
    try testing.expectEqualStrings("/l", run_args.options.lib.?);
    try testing.expect(run_args.options.keep);
    try testing.expectEqual(@as(usize, 2), run_args.passthrough.len);
    try testing.expectEqualStrings("-c", run_args.passthrough[0]);
    try testing.expectEqualStrings("select 1", run_args.passthrough[1]);
}

test "run without -- has no psql arguments" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{"--keep"});
    switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .run => |value| try testing.expectEqual(@as(usize, 0), value.passthrough.len),
    }
}

test "run rejects an unknown option before --" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    try testing.expectError(error.Usage, parse(&fixture.ctx, &.{"--bogus"}));
}
