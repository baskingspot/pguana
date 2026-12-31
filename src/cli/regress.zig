//! `pguana regress`: run tests/regress/sql/*.sql through psql against an
//! ephemeral cluster and compare the captured output to expected/*.out.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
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
    \\usage: pguana regress --root DIR --name NAME --pg-config PATH
    \\                       --share DIR --lib DIR [--add NAME] [--auto] [--filter SUB]
    \\  --root DIR          project root (default .)
    \\  --name NAME         extension name (default: the single *.control file)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  --share DIR         extension share directory (default <root>/zig-out/share)
    \\  --lib DIR           library directory (default <root>/zig-out/lib)
    \\  --add NAME          run only NAME and write its output to expected/NAME.out
    \\  --auto              overwrite expected output for failing tests
    \\  --filter SUB        run only tests whose name contains SUB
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
            } else if (opt.is("share", null)) {
                opts.share = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("lib", null)) {
                opts.lib = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("add", null)) {
                opts.add = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.isSwitch("auto", null)) {
                opts.auto = true;
            } else if (opt.is("filter", null)) {
                opts.filter = try helpers.takeValue(ctx, &args, opt, usage);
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

    const regress_dir = try path.join(ctx.arena, &.{ paths.root, "tests", "regress" });
    const project_conf = try path.join(ctx.arena, &.{ regress_dir, "postgresql.conf" });
    const extra_conf = (try helpers.readFileIfExists(
        ctx.arena,
        ctx.io,
        project_conf,
        1 << 20,
    )) orelse "";

    var ephemeral: cluster.Ephemeral = try .start(
        ctx,
        paths.root,
        pg,
        paths.share,
        paths.lib,
        extra_conf,
    );
    defer ephemeral.deinit(ctx);
    const sql_dir = try path.join(ctx.arena, &.{ regress_dir, "sql" });
    const expected_dir = try path.join(ctx.arena, &.{ regress_dir, "expected" });
    const setup_path = try path.join(ctx.arena, &.{ regress_dir, "setup.sql" });
    const db_name = try ctx.arena.print("{s}_regress", .{paths.name});

    try createDatabaseAndExtension(ctx, &ephemeral, &paths);

    var psql_env = try ctx.environ_map.clone(ctx.arena);
    defer psql_env.deinit();
    try psql_env.put("LC_ALL", "C");

    if (helpers.fileExists(ctx.io, setup_path)) {
        const setup_run = try runPsql(
            ctx,
            &ephemeral,
            db_name,
            regress_dir,
            "setup.sql",
            &psql_env,
        );
        if (!setup_run.term.success()) {
            try ctx.stderr.writeAll(setup_run.output);
            try helpers.report(ctx, "setup.sql failed", .{});
            return 1;
        }
    }

    if (opts.add) |name| {
        const sql_path = try path.join(ctx.arena, &.{
            sql_dir,
            try ctx.arena.print("{s}.sql", .{name}),
        });
        if (!helpers.fileExists(ctx.io, sql_path)) {
            try helpers.report(ctx, "test '{s}' not found under {s}", .{ name, sql_dir });
            return error.Reported;
        }
        const expected_path = try path.join(ctx.arena, &.{
            expected_dir,
            try ctx.arena.print("{s}.out", .{name}),
        });
        const file_arg = try ctx.arena.print("sql/{s}.sql", .{name});
        const actual_run = try runPsql(ctx, &ephemeral, db_name, regress_dir, file_arg, &psql_env);
        try helpers.makeDirPath(ctx, expected_dir);
        try helpers.writeFileAbsolute(ctx.io, expected_path, actual_run.output);
        try ctx.stdout.print("ok 1 - {s}\n", .{name});
        try ctx.stdout.print("wrote {s}\n", .{expected_path});
        return 0;
    }

    const names = try listTests(ctx, sql_dir, opts.filter);
    if (names.len == 0) {
        try ctx.stdout.print("no regression tests under {s}\n", .{sql_dir});
        return 0;
    }
    var index: u32 = 0;
    var failed: u32 = 0;
    for (names) |name| {
        index += 1;
        const expected_path = try path.join(ctx.arena, &.{
            expected_dir,
            try ctx.arena.print("{s}.out", .{name}),
        });
        const file_arg = try ctx.arena.print("sql/{s}.sql", .{name});
        const actual_run = try runPsql(ctx, &ephemeral, db_name, regress_dir, file_arg, &psql_env);
        const actual = actual_run.output;
        const expected_opt = try helpers.readFileIfExists(
            ctx.arena,
            ctx.io,
            expected_path,
            64 << 20,
        );
        if (expected_opt != null and mem.eql(u8, actual, expected_opt.?)) {
            try ctx.stdout.print("ok {d} - {s}\n", .{ index, name });
            continue;
        }

        if (opts.auto) {
            try helpers.makeDirPath(ctx, expected_dir);
            try helpers.writeFileAbsolute(ctx.io, expected_path, actual);
            try ctx.stdout.print("updated {d} - {s}\n", .{ index, name });
            continue;
        }

        failed += 1;
        try ctx.stdout.print("not ok {d} - {s}\n", .{ index, name });
        const actual_path = try path.join(ctx.arena, &.{
            ephemeral.root_dir,
            try ctx.arena.print("actual-{d}.out", .{index}),
        });
        try helpers.writeFileAbsolute(ctx.io, actual_path, actual);
        const expected_label = if (expected_opt != null) expected_path else "/dev/null";
        const expected_bytes = expected_opt orelse "";
        if (expected_opt == null) {
            try ctx.stdout.print(
                "  expected file not found: {s}\n" ++
                    "  run `zig build regress -- --add {s}` to create it\n",
                .{ expected_path, name },
            );
        }
        try printDiff(ctx, expected_label, actual_path, expected_bytes, actual);
    }
    return if (failed == 0) 0 else 1;
}

fn createDatabaseAndExtension(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    paths: *const options.Paths,
) !void {
    const db_name = try ctx.arena.print("{s}_regress", .{paths.name});
    const db_ident = try helpers.quoteIdent(ctx.arena, db_name);
    const ext_ident = try helpers.quoteIdent(ctx.arena, paths.name);

    {
        var client = try connectTo(ctx, ephemeral, "postgres");
        defer client.deinit();
        const sql = try ctx.arena.print("CREATE DATABASE {s}", .{db_ident});
        var outcome = try client.query(ctx.gpa, sql);
        defer outcome.deinit();
        if (outcome.error_info) |*err| {
            try wire.printError(ctx.stderr, "CREATE DATABASE failed", err);
            return error.Reported;
        }
    }
    {
        var client = try connectTo(ctx, ephemeral, db_name);
        defer client.deinit();
        const sql = try ctx.arena.print("CREATE EXTENSION {s}", .{ext_ident});
        var outcome = try client.query(ctx.gpa, sql);
        defer outcome.deinit();
        if (outcome.error_info) |*err| {
            try wire.printError(ctx.stderr, "CREATE EXTENSION failed", err);
            return error.Reported;
        }
    }
}

fn listTests(ctx: *Context, sql_dir: []const u8, filter: ?[]const u8) ![]const []const u8 {
    var dir = Dir.openDirAbsolute(ctx.io, sql_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(ctx.io);

    var names: std.ArrayList([]const u8) = .empty;
    var iterator = dir.iterate();
    while (try iterator.next(ctx.io)) |entry| {
        if (entry.kind == .directory) continue;
        if (!mem.endsWith(u8, entry.name, ".sql")) continue;
        const stem = entry.name[0 .. entry.name.len - ".sql".len];
        if (filter) |sub| {
            if (mem.find(u8, stem, sub) == null) continue;
        }
        try names.append(ctx.arena, try ctx.arena.dupe(u8, stem));
    }
    mem.sort([]const u8, names.items, {}, stringLess);
    return names.toOwnedSlice(ctx.arena);
}

fn stringLess(_: void, lhs: []const u8, rhs: []const u8) bool {
    return mem.order(u8, lhs, rhs) == .lt;
}

const PsqlRun = struct {
    output: []const u8,
    term: std.process.Child.Term,
};

fn runPsql(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    db_name: []const u8,
    regress_dir: []const u8,
    file_arg: []const u8,
    environ_map: *const std.process.Environ.Map,
) !PsqlRun {
    const io = ctx.io;
    const output_path = try path.join(ctx.arena, &.{ ephemeral.root_dir, "psql.out" });
    const output_file = try Dir.createFileAbsolute(io, output_path, .{ .truncate = true });
    defer output_file.close(io);

    const port_text = try ctx.arena.print("{d}", .{ephemeral.port});
    const argv = [_][]const u8{
        ephemeral.psql,
        "-X",
        "-a",
        "-q",
        "-P",
        "pager=off",
        "-v",
        "ON_ERROR_STOP=1",
        "-U",
        "postgres",
        "-h",
        ephemeral.socket_dir,
        "-p",
        port_text,
        "-d",
        db_name,
        "-f",
        file_arg,
    };
    const cwd: std.process.Child.Cwd = .{ .path = regress_dir };
    var child = try helpers.spawnWithFile(io, &argv, environ_map, cwd, output_file);
    defer child.kill(io);
    const term = try child.wait(io);
    const output = (try helpers.readFileIfExists(
        ctx.arena,
        io,
        output_path,
        64 << 20,
    )) orelse "";
    return .{ .output = output, .term = term };
}

fn printDiff(
    ctx: *Context,
    expected_path: []const u8,
    actual_path: []const u8,
    expected: []const u8,
    actual: []const u8,
) !void {
    const argv = [_][]const u8{ "diff", "-u", expected_path, actual_path };
    var capture = helpers.runCapture(ctx.gpa, ctx.io, &argv) catch {
        return printBoth(ctx, expected, actual);
    };
    defer capture.deinit(ctx.gpa);
    if (helpers.exitCode(capture.term) >= 2) {
        return printBoth(ctx, expected, actual);
    }
    if (capture.stdout.len > 0) try ctx.stdout.writeAll(capture.stdout);
    if (capture.stderr.len > 0) try ctx.stderr.writeAll(capture.stderr);
}

fn printBoth(ctx: *Context, expected: []const u8, actual: []const u8) !void {
    try ctx.stdout.writeAll("--- expected\n");
    try ctx.stdout.writeAll(expected);
    if (expected.len > 0 and expected[expected.len - 1] != '\n') try ctx.stdout.writeAll("\n");
    try ctx.stdout.writeAll("--- actual\n");
    try ctx.stdout.writeAll(actual);
    if (actual.len > 0 and actual[actual.len - 1] != '\n') try ctx.stdout.writeAll("\n");
}

fn connectTo(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    database: []const u8,
) !wire.Client {
    var failure: ?wire.Failure = null;
    defer {
        if (failure) |*info| info.deinit();
    }
    return wire.connect(ctx.io, ctx.gpa, .{
        .socket_dir = ephemeral.socket_dir,
        .port = ephemeral.port,
        .database = database,
    }, &failure) catch |err| {
        if (failure) |*info| {
            try wire.printError(ctx.stderr, "connection rejected", &info.error_info);
        } else {
            try helpers.report(ctx, "cannot connect to cluster: {s}", .{@errorName(err)});
        }
        return error.Reported;
    };
}

test "regress flag parsing takes every documented flag" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{
        "--root",      "proj",
        "--name",      "hello",
        "--pg-config", "/pg/pg_config",
        "--share",     "/s",
        "--lib",       "/l",
        "--add",       "hello",
        "--auto",      "--filter",
        "sub",
    });
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("proj", opts.root);
    try testing.expectEqualStrings("hello", opts.name.?);
    try testing.expectEqualStrings("/pg/pg_config", opts.pg_config.?);
    try testing.expectEqualStrings("/s", opts.share.?);
    try testing.expectEqualStrings("/l", opts.lib.?);
    try testing.expectEqualStrings("hello", opts.add.?);
    try testing.expect(opts.auto);
    try testing.expectEqualStrings("sub", opts.filter.?);
}

test "regress rejects an unknown option" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    try testing.expectError(error.Usage, parse(&fixture.ctx, &.{"--nope"}));
}
