//! The pguana command: dev cluster lifecycle, in-backend tests, and
//! regression runs. Built with baskingspot/cli; the runner talks to
//! PostgreSQL through baskingspot/pg.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const stringToEnum = std.meta.stringToEnum;
const testing = std.testing;
const build_options = @import("build_options");

const cli = @import("cli");
const stdx = @import("stdx");
const stdio = stdx.stdio;

const bench_runner = @import("bench_runner.zig");
const cluster = @import("cluster.zig");
const helpers = @import("helpers.zig");
const install = @import("install.zig");
const options = @import("options.zig");
const package = @import("package.zig");
const pgconfig = @import("pgconfig.zig");
const regress = @import("regress.zig");
const run_cmd = @import("run.zig");
const test_runner = @import("test_runner.zig");
const testutil = @import("testutil.zig");

const top_usage =
    \\usage: pguana <command> [options]
    \\  run      start the dev cluster and open psql
    \\  test     run in-backend tests on an ephemeral cluster
    \\  bench    run in-backend benchmarks on an ephemeral cluster
    \\  regress  run SQL regression tests on an ephemeral cluster
    \\  start    start the dev cluster
    \\  stop     stop the dev cluster
    \\  status   show the dev cluster status
    \\  clean    remove abandoned ephemeral test clusters and socket directories
    \\  install  copy the built extension into a PostgreSQL installation
    \\  package  stage dist/<name>-<version> and a tarball of it
    \\  version  print the pguana version
    \\  -h, --help  show this help
    \\
;

const start_usage =
    \\usage: pguana start --root DIR --pg-config PATH --share DIR --lib DIR [--name NAME] [--port N]
    \\  --root DIR          project root (default .)
    \\  --name NAME         extension name; print the <name>_dev connection when given
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  --share DIR         extension share directory (default <root>/zig-out/share)
    \\  --lib DIR           library directory (default <root>/zig-out/lib)
    \\  --port N            port for the dev cluster (default 55432)
    \\  -h, --help          show this help
    \\
;

const stop_usage =
    \\usage: pguana stop --root DIR --pg-config PATH
    \\  --root DIR          project root (default .)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  -h, --help          show this help
    \\
;

const status_usage =
    \\usage: pguana status --root DIR --pg-config PATH
    \\  --root DIR          project root (default .)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  -h, --help          show this help
    \\
;

const clean_usage =
    \\usage: pguana clean --root DIR
    \\  --root DIR          project root (default .)
    \\  -h, --help          show this help
    \\
;

const version_usage =
    \\usage: pguana version
    \\  -h, --help          show this help
    \\
;

const Command = enum {
    run,
    @"test",
    bench,
    regress,
    start,
    stop,
    status,
    clean,
    install,
    package,
    version,
};

const ParsedOptions = union(enum) {
    options: options.Options,
    help: void,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();

    // stdx.stdio owns the buffered stdout and stderr streams; both must be
    // flushed before the process exits.
    const stdout = stdio.out.writer();
    const stderr = stdio.err.writer();
    defer stdio.flush();

    const raw = try init.minimal.args.toSlice(arena);
    const tokens = try arena.alloc([]const u8, raw.len);
    for (raw, 0..) |token, index| tokens[index] = token;
    const prog = if (tokens.len > 0) Io.Dir.path.basename(tokens[0]) else "pguana";

    var ctx: helpers.Context = .{
        .io = init.io,
        .gpa = init.gpa,
        .arena = arena,
        .stdout = stdout,
        .stderr = stderr,
        .environ = init.minimal.environ,
        .environ_map = init.environ_map,
        .prog = prog,
    };

    const rest: []const []const u8 = if (tokens.len > 0) tokens[1..] else &.{};
    return dispatch(&ctx, rest) catch |err| switch (err) {
        error.Usage => return 2,
        error.Reported => return 1,
        else => {
            ctx.stderr.print("{s}: {s}\n", .{ ctx.prog, @errorName(err) }) catch return 1;
            return 1;
        },
    };
}

fn dispatch(ctx: *helpers.Context, tokens: []const []const u8) !u8 {
    if (tokens.len == 0) {
        try ctx.stderr.writeAll(top_usage);
        return 2;
    }
    const command_name = tokens[0];
    if (mem.eql(u8, command_name, "-h") or mem.eql(u8, command_name, "--help")) {
        try ctx.stdout.writeAll(top_usage);
        return 0;
    }
    const rest = tokens[1..];
    const command = stringToEnum(Command, command_name) orelse {
        if (command_name.len > 0 and command_name[0] == '-') {
            return helpers.usage(ctx, top_usage, "unknown option '{s}'", .{command_name});
        }
        return helpers.usage(ctx, top_usage, "unknown command '{s}'", .{command_name});
    };
    return switch (command) {
        .run => run_cmd.command(ctx, rest),
        .@"test" => test_runner.command(ctx, rest),
        .bench => bench_runner.command(ctx, rest),
        .regress => regress.command(ctx, rest),
        .start => startCommand(ctx, rest),
        .stop => stopCommand(ctx, rest),
        .status => statusCommand(ctx, rest),
        .clean => cleanCommand(ctx, rest),
        .install => install.command(ctx, rest),
        .package => package.command(ctx, rest),
        .version => versionCommand(ctx, rest),
    };
}

fn parseStart(ctx: *helpers.Context, tokens: []const []const u8) !ParsedOptions {
    var args: cli.Args = .fromSlice(tokens);
    args.program_name = ctx.prog;
    var opts: options.Options = .{};
    while (args.next()) |tok| switch (tok) {
        .positional => return helpers.usageUnexpected(ctx, start_usage, tok),
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                _ = try helpers.showHelp(ctx, start_usage);
                return .{ .help = {} };
            }
            if (opt.is("root", null)) {
                opts.root = try helpers.takeValue(ctx, &args, opt, start_usage);
            } else if (opt.is("name", null)) {
                opts.name = try helpers.takeValue(ctx, &args, opt, start_usage);
            } else if (opt.is("pg-config", null)) {
                opts.pg_config = try helpers.takeValue(ctx, &args, opt, start_usage);
            } else if (opt.is("share", null)) {
                opts.share = try helpers.takeValue(ctx, &args, opt, start_usage);
            } else if (opt.is("lib", null)) {
                opts.lib = try helpers.takeValue(ctx, &args, opt, start_usage);
            } else if (opt.is("port", null)) {
                const raw = try helpers.takeValue(ctx, &args, opt, start_usage);
                opts.port = cli.parse(u16, raw) catch {
                    return helpers.usage(ctx, start_usage, "invalid port '{s}'", .{raw});
                };
            } else {
                return helpers.usageUnexpected(ctx, start_usage, tok);
            }
        },
    };
    return .{ .options = opts };
}

fn parseClusterQuery(
    ctx: *helpers.Context,
    tokens: []const []const u8,
    usage_text: []const u8,
) !ParsedOptions {
    var args: cli.Args = .fromSlice(tokens);
    args.program_name = ctx.prog;
    var opts: options.Options = .{};
    while (args.next()) |tok| switch (tok) {
        .positional => return helpers.usageUnexpected(ctx, usage_text, tok),
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) {
                _ = try helpers.showHelp(ctx, usage_text);
                return .{ .help = {} };
            }
            if (opt.is("root", null)) {
                opts.root = try helpers.takeValue(ctx, &args, opt, usage_text);
            } else if (opt.is("pg-config", null)) {
                opts.pg_config = try helpers.takeValue(ctx, &args, opt, usage_text);
            } else {
                return helpers.usageUnexpected(ctx, usage_text, tok);
            }
        },
    };
    return .{ .options = opts };
}

fn startCommand(ctx: *helpers.Context, tokens: []const []const u8) !u8 {
    const opts = switch (try parseStart(ctx, tokens)) {
        .help => return 0,
        .options => |value| value,
    };
    const paths = try options.resolvePaths(ctx, opts, false);
    const pg = try pgconfig.resolve(ctx, paths.pg_config);
    var dev = try cluster.initDev(ctx, paths.root, pg, paths.share, paths.lib, opts.port);
    try cluster.devStart(ctx, &dev);
    const port = try cluster.devPort(ctx, &dev);
    if (paths.name.len > 0) {
        const db_name = try ctx.arena.print("{s}_dev", .{paths.name});
        try run_cmd.ensureDevDatabase(ctx, &dev, port, db_name);
        try ctx.stdout.print(
            "pguana: psql -h {s} -p {d} -U postgres -d {s}\n",
            .{ dev.socket_dir, port, db_name },
        );
    } else {
        try ctx.stdout.print(
            "pguana: psql -h {s} -p {d} -U postgres -d postgres\n",
            .{ dev.socket_dir, port },
        );
    }
    return 0;
}

fn stopCommand(ctx: *helpers.Context, tokens: []const []const u8) !u8 {
    const opts = switch (try parseClusterQuery(ctx, tokens, stop_usage)) {
        .help => return 0,
        .options => |value| value,
    };
    const paths = try options.resolvePaths(ctx, opts, false);
    const pg = try pgconfig.resolve(ctx, paths.pg_config);
    const dev = try cluster.initDev(
        ctx,
        paths.root,
        pg,
        paths.share,
        paths.lib,
        options.default_port,
    );
    return cluster.devStop(ctx, &dev);
}

fn statusCommand(ctx: *helpers.Context, tokens: []const []const u8) !u8 {
    const opts = switch (try parseClusterQuery(ctx, tokens, status_usage)) {
        .help => return 0,
        .options => |value| value,
    };
    const paths = try options.resolvePaths(ctx, opts, false);
    const pg = try pgconfig.resolve(ctx, paths.pg_config);
    const dev = try cluster.initDev(
        ctx,
        paths.root,
        pg,
        paths.share,
        paths.lib,
        options.default_port,
    );
    return cluster.devStatus(ctx, &dev);
}

fn cleanCommand(ctx: *helpers.Context, tokens: []const []const u8) !u8 {
    const opts = switch (try parseClusterQuery(ctx, tokens, clean_usage)) {
        .help => return 0,
        .options => |value| value,
    };
    const paths = try options.resolvePaths(ctx, opts, false);
    const summary = try cluster.recoverAbandoned(ctx, paths.root);
    return if (summary.unresolved == 0) 0 else 1;
}

fn versionCommand(ctx: *helpers.Context, tokens: []const []const u8) !u8 {
    var args: cli.Args = .fromSlice(tokens);
    args.program_name = ctx.prog;
    while (args.next()) |tok| switch (tok) {
        .positional => return helpers.usageUnexpected(ctx, version_usage, tok),
        .option => |opt| {
            if (opt.isSwitch("help", 'h')) return helpers.showHelp(ctx, version_usage);
            return helpers.usageUnexpected(ctx, version_usage, tok);
        },
    };
    try ctx.stdout.print("pguana {s}\n", .{build_options.version});
    return 0;
}

test "start parses port and paths" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parseStart(&fixture.ctx, &.{
        "--root",      "proj",
        "--pg-config", "/pg/pg_config",
        "--share",     "/s",
        "--lib",       "/l",
        "--port",      "55555",
    });
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("proj", opts.root);
    try testing.expectEqualStrings("/pg/pg_config", opts.pg_config.?);
    try testing.expectEqualStrings("/s", opts.share.?);
    try testing.expectEqualStrings("/l", opts.lib.?);
    try testing.expectEqual(@as(u16, 55555), opts.port);
}

test "start rejects a bad port" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    try testing.expectError(error.Usage, parseStart(&fixture.ctx, &.{ "--port", "nope" }));
}

test "stop and status accept only root and pg-config" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parseClusterQuery(
        &fixture.ctx,
        &.{ "--root", "proj", "--pg-config", "/pg/pg_config" },
        stop_usage,
    );
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("proj", opts.root);
    try testing.expectEqualStrings("/pg/pg_config", opts.pg_config.?);

    try testing.expectError(
        error.Usage,
        parseClusterQuery(&fixture.ctx, &.{"--share"}, status_usage),
    );
}

test "clean accepts root and help" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parseClusterQuery(&fixture.ctx, &.{ "--root", "proj" }, clean_usage);
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("proj", opts.root);

    const help = try parseClusterQuery(&fixture.ctx, &.{"-h"}, clean_usage);
    try testing.expect(help == .help);
}

test {
    _ = @import("helpers.zig");
    _ = @import("pgconfig.zig");
    _ = @import("options.zig");
    _ = @import("cluster.zig");
    _ = @import("wire.zig");
    _ = @import("run.zig");
    _ = @import("test_runner.zig");
    _ = @import("bench_runner.zig");
    _ = @import("regress.zig");
    _ = @import("install.zig");
    _ = @import("package.zig");
}
