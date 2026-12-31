//! `pguana test`: start an ephemeral cluster, install the test extension, and
//! run each pguana_test.cases row in its own transaction.

const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;
const mem = std.mem;
const Allocator = mem.Allocator;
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
    \\usage: pguana test --root DIR --name NAME --pg-config PATH
    \\                     --test-share DIR --test-lib DIR [--filter SUB]
    \\  --root DIR          project root (default .)
    \\  --name NAME         extension name (default: the single *.control file)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  --test-share DIR    test extension share directory (default <root>/zig-out/test/share)
    \\  --test-lib DIR      test library directory (default <root>/zig-out/test/lib)
    \\  --filter SUB        run only cases whose name contains SUB
    \\  -h, --help          show this help
    \\
;

const Case = struct {
    name: []const u8,
    func: []const u8,
    expect_sqlstate: ?[]const u8,
    expect_message: ?[]const u8,
};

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
            } else if (opt.is("test-share", null)) {
                opts.test_share = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("test-lib", null)) {
                opts.test_lib = try helpers.takeValue(ctx, &args, opt, usage);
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

    const conf_path = try path.join(ctx.arena, &.{ paths.test_share, "pguana_test.conf" });
    const extra_conf = (try helpers.readFileIfExists(
        ctx.arena,
        ctx.io,
        conf_path,
        1 << 20,
    )) orelse "";

    var ephemeral: cluster.Ephemeral = try .start(
        ctx,
        paths.root,
        pg,
        paths.test_share,
        paths.test_lib,
        extra_conf,
    );
    defer ephemeral.deinit(ctx);

    const ext_ident = try helpers.quoteIdent(ctx.arena, paths.name);
    {
        var client = try connectTo(ctx, ephemeral.socket_dir, ephemeral.port, "postgres");
        defer client.deinit();
        const sql = try ctx.arena.print("CREATE EXTENSION {s}", .{ext_ident});
        var outcome = try client.query(ctx.gpa, sql);
        defer outcome.deinit();
        if (outcome.error_info) |*err| {
            try wire.printError(ctx.stderr, "CREATE EXTENSION failed", err);
            return error.Reported;
        }
    }

    {
        var client = try connectTo(ctx, ephemeral.socket_dir, ephemeral.port, "postgres");
        defer client.deinit();
        var probe = try client.query(
            ctx.gpa,
            "SELECT to_regprocedure('pguana_test.setup()') IS NOT NULL",
        );
        defer probe.deinit();
        if (probe.error_info) |*err| {
            try wire.printError(ctx.stderr, "cannot probe pguana_test.setup", err);
            return error.Reported;
        }
        const value: []const u8 = if (probe.rows.len > 0 and probe.rows[0].len > 0)
            (probe.rows[0][0] orelse "f")
        else
            "f";
        const has_setup = value.len > 0 and value[0] == 't';
        if (has_setup) {
            var setup = try client.query(ctx.gpa, "SELECT pguana_test.setup()");
            defer setup.deinit();
            if (setup.error_info) |*err| {
                try wire.printError(ctx.stderr, "pguana_test.setup failed", err);
                return error.Reported;
            }
        }
    }

    const cases = try loadCases(ctx, &ephemeral);
    var passed: u32 = 0;
    var failed: u32 = 0;
    for (cases) |case| {
        if (opts.filter) |filter| {
            if (mem.find(u8, case.name, filter) == null) continue;
        }
        const result = try runCase(ctx, &ephemeral, case);
        if (result.ok) {
            passed += 1;
            try ctx.stdout.print("ok {s}\n", .{case.name});
        } else {
            failed += 1;
            try ctx.stdout.print("FAIL {s}\n", .{case.name});
            try ctx.stdout.writeAll(result.details);
        }
    }

    try ctx.stdout.print("pguana: {d} passed, {d} failed\n", .{ passed, failed });
    return if (failed == 0) 0 else 1;
}

fn loadCases(ctx: *Context, ephemeral: *const cluster.Ephemeral) ![]const Case {
    var client = try connectTo(ctx, ephemeral.socket_dir, ephemeral.port, "postgres");
    defer client.deinit();
    var outcome = try client.query(
        ctx.gpa,
        "SELECT name, func, expect_sqlstate, expect_message FROM pguana_test.cases",
    );
    defer outcome.deinit();
    if (outcome.error_info) |*err| {
        try wire.printError(ctx.stderr, "cannot read pguana_test.cases", err);
        return error.Reported;
    }

    var list: std.ArrayList(Case) = .empty;
    for (outcome.rows) |row| {
        if (row.len < 4) continue;
        try list.append(ctx.arena, .{
            .name = try ctx.arena.dupe(u8, row[0] orelse ""),
            .func = try ctx.arena.dupe(u8, row[1] orelse ""),
            .expect_sqlstate = try nonEmptyCopy(ctx.arena, row[2]),
            .expect_message = try nonEmptyCopy(ctx.arena, row[3]),
        });
    }
    return list.toOwnedSlice(ctx.arena);
}

fn nonEmptyCopy(gpa: Allocator, value: ?[]const u8) !?[]const u8 {
    const bytes = value orelse return null;
    if (bytes.len == 0) return null;
    const copy = try gpa.dupe(u8, bytes);
    return copy;
}

const CaseResult = struct {
    ok: bool,
    details: []const u8,
};

fn runCase(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    case: Case,
) !CaseResult {
    var details: Io.Writer.Allocating = .init(ctx.arena);
    const ok = try runCaseInner(ctx, ephemeral, case, &details.writer);
    const text = try details.toOwnedSlice();
    return .{ .ok = ok, .details = text };
}

fn runCaseInner(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    case: Case,
    details: *Io.Writer,
) !bool {
    const log_before = (try helpers.readFileIfExists(
        ctx.arena,
        ctx.io,
        ephemeral.log_path,
        1 << 20,
    )) orelse "";
    var client = try connectTo(ctx, ephemeral.socket_dir, ephemeral.port, "postgres");
    defer client.deinit();

    var begin = try client.query(ctx.gpa, "BEGIN");
    defer begin.deinit();
    if (begin.error_info) |*err| {
        try printActualError(details, "BEGIN failed", err);
        return false;
    }

    const ident = try helpers.quoteIdent(ctx.arena, case.func);
    const sql = try ctx.arena.print("SELECT pguana_test.{s}()", .{ident});
    var select_outcome = try client.query(ctx.gpa, sql);
    defer select_outcome.deinit();

    var rollback = try client.query(ctx.gpa, "ROLLBACK");
    defer rollback.deinit();
    if (rollback.error_info) |*err| {
        try printActualError(details, "ROLLBACK failed", err);
        return false;
    }

    const expects_error = case.expect_sqlstate != null or case.expect_message != null;
    if (!expects_error) {
        if (select_outcome.error_info) |*err| {
            if (testAssertion(err)) |name| {
                try details.print("  test assertion failed: {s}\n", .{name});
            } else {
                try printActualError(details, "unexpected error", err);
            }
            try appendBackendLog(details, ctx, ephemeral, log_before);
            return false;
        }
        return true;
    }

    const actual = select_outcome.error_info orelse {
        if (case.expect_sqlstate) |want| {
            try details.print("  expected SQLSTATE {s}, query succeeded\n", .{want});
        }
        if (case.expect_message) |want| {
            try details.print(
                "  expected message containing \"{s}\", query succeeded\n",
                .{want},
            );
        }
        try appendBackendLog(details, ctx, ephemeral, log_before);
        return false;
    };

    var matched = true;
    if (case.expect_sqlstate) |want| {
        if (actual.sqlstate) |state| {
            const code = state.code();
            if (!mem.eql(u8, code[0..], want)) {
                matched = false;
                try details.print("  expected SQLSTATE {s}, got {s}\n", .{ want, code[0..] });
            }
        } else {
            matched = false;
            try details.print("  expected SQLSTATE {s}, got (none)\n", .{want});
        }
    }
    if (case.expect_message) |want| {
        const got_message = actual.message orelse "";
        if (mem.find(u8, got_message, want) == null) {
            matched = false;
            try details.print(
                "  expected message containing \"{s}\", got \"{s}\"\n",
                .{ want, got_message },
            );
        }
    }
    if (!matched) {
        try printActualError(details, "error", &actual);
        try appendBackendLog(details, ctx, ephemeral, log_before);
    }
    return matched;
}

fn testAssertion(err: *const wire.ServerError) ?[]const u8 {
    const message = err.message orelse return null;
    const prefix = "unhandled Zig error: ";
    if (!mem.startsWith(u8, message, prefix)) return null;
    const name = message[prefix.len..];
    if (!mem.startsWith(u8, name, "Test")) return null;
    return name;
}

fn appendBackendLog(
    details: *Io.Writer,
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    before: []const u8,
) !void {
    const after = (try helpers.readFileIfExists(
        ctx.arena,
        ctx.io,
        ephemeral.log_path,
        1 << 20,
    )) orelse return;
    const fresh = if (after.len >= before.len and mem.startsWith(u8, after, before))
        after[before.len..]
    else
        after;
    const trimmed = mem.trim(u8, fresh, " \t\r\n");
    if (trimmed.len == 0) return;
    try details.writeAll("  backend output:\n");
    var lines = mem.splitScalar(u8, trimmed, '\n');
    var count: usize = 0;
    while (lines.next()) |line| {
        const clean = mem.trim(u8, line, " \t\r");
        if (clean.len == 0) continue;
        if (count >= 20) break;
        count += 1;
        try details.print("    {s}\n", .{clean});
    }
}

fn printActualError(writer: *Io.Writer, label: []const u8, err: *const wire.ServerError) !void {
    if (err.sqlstate) |state| {
        const code = state.code();
        try writer.print("  {s}: SQLSTATE {s}\n", .{ label, code[0..] });
    } else {
        try writer.print("  {s}\n", .{label});
    }
    if (err.message) |message| try writer.print("  message: {s}\n", .{message});
    if (err.detail) |detail| try writer.print("  detail: {s}\n", .{detail});
    if (err.hint) |hint| try writer.print("  hint: {s}\n", .{hint});
}

fn connectTo(
    ctx: *Context,
    socket_dir: []const u8,
    port: u16,
    database: []const u8,
) !wire.Client {
    var failure: ?wire.Failure = null;
    defer {
        if (failure) |*info| info.deinit();
    }
    return wire.connect(ctx.io, ctx.gpa, .{
        .socket_dir = socket_dir,
        .port = port,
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

test "test flag parsing takes every documented flag" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{
        "--root",       "proj",
        "--name",       "hello",
        "--pg-config",  "/pg/pg_config",
        "--test-share", "/t/share",
        "--test-lib",   "/t/lib",
        "--filter",     "greets",
    });
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("proj", opts.root);
    try testing.expectEqualStrings("hello", opts.name.?);
    try testing.expectEqualStrings("/pg/pg_config", opts.pg_config.?);
    try testing.expectEqualStrings("/t/share", opts.test_share.?);
    try testing.expectEqualStrings("/t/lib", opts.test_lib.?);
    try testing.expectEqualStrings("greets", opts.filter.?);
}

test "test rejects an unknown option" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    try testing.expectError(
        error.Usage,
        parse(&fixture.ctx, &.{"--bogus"}),
    );
}

test "test help exits through the help arm" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{"-h"});
    try testing.expect(parsed == .help);
}
