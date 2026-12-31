//! `pguana bench`: start an ephemeral cluster, install the test extension,
//! and run each pguana_test.benchmarks row inside a backend. The backend
//! measures its own loop and returns total nanoseconds; the runner adapts the
//! iteration count and prints Go benchmark lines for benchstat.

const std = @import("std");
const Io = std.Io;
const path = Io.Dir.path;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const cli = @import("cli");
const stdx = @import("stdx");

const cluster = @import("cluster.zig");
const helpers = @import("helpers.zig");
const Context = helpers.Context;
const options = @import("options.zig");
const pgconfig = @import("pgconfig.zig");
const testutil = @import("testutil.zig");
const wire = @import("wire.zig");

const usage =
    \\usage: pguana bench --root DIR --name NAME --pg-config PATH
    \\                     --test-share DIR --test-lib DIR [options]
    \\  --root DIR          project root (default .)
    \\  --name NAME         extension name (default: the single *.control file)
    \\  --pg-config PATH    pg_config to use (default $PG_CONFIG, else pg_config on PATH)
    \\  --test-share DIR    test extension share directory (default <root>/zig-out/test/share)
    \\  --test-lib DIR      test library directory (default <root>/zig-out/test/lib)
    \\  --filter/-f SUB     run only benchmarks whose name contains SUB
    \\  --count/-c N        run each benchmark N times (default 1)
    \\  --benchtime/-t D    run each benchmark for D (default 100ms), or Nx for N iterations
    \\  --no-env            suppress the header lines (accepted for bench tool compatibility)
    \\  -h, --help          show this help
    \\
;

const BenchRow = struct {
    name: []const u8,
    func: []const u8,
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
            } else if (opt.is("filter", 'f')) {
                opts.filter = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.is("count", 'c')) {
                const raw = try helpers.takeValue(ctx, &args, opt, usage);
                opts.count = cli.parse(u32, raw) catch {
                    return helpers.usage(ctx, usage, "invalid count '{s}'", .{raw});
                };
            } else if (opt.is("benchtime", 't')) {
                opts.benchtime = try helpers.takeValue(ctx, &args, opt, usage);
            } else if (opt.isSwitch("no-env", null)) {
                opts.no_env = true;
            } else {
                return helpers.usage(ctx, usage, "unknown option '{f}'", .{opt});
            }
        },
    };
    return .{ .options = opts };
}

pub const BenchTime = union(enum) {
    iterations: u64,
    duration_ns: u64,
};

pub fn parseBenchTime(spec: []const u8) !BenchTime {
    if (spec.len == 0) return error.InvalidBenchTime;
    const last = spec[spec.len - 1];
    if (last == 'x') {
        const n = stdx.fmt.atoi(u64, spec[0 .. spec.len - 1]) catch
            return error.InvalidBenchTime;
        return .{ .iterations = n };
    }
    var split: usize = 0;
    while (split < spec.len and (std.ascii.isDigit(spec[split]) or spec[split] == '.')) {
        split += 1;
    }
    if (split == 0 or split == spec.len) return error.InvalidBenchTime;
    const unit = spec[split..];
    const amount = std.fmt.parseFloat(f64, spec[0..split]) catch
        return error.InvalidBenchTime;
    const factor: f64 = if (mem.eql(u8, unit, "ns"))
        1
    else if (mem.eql(u8, unit, "us") or mem.eql(u8, unit, "µs"))
        1_000
    else if (mem.eql(u8, unit, "ms"))
        1_000_000
    else if (mem.eql(u8, unit, "s"))
        1_000_000_000
    else if (mem.eql(u8, unit, "m"))
        60_000_000_000
    else if (mem.eql(u8, unit, "h"))
        3_600_000_000_000
    else
        return error.InvalidBenchTime;
    if (amount < 0) return error.InvalidBenchTime;
    return .{ .duration_ns = @intFromFloat(amount * factor) };
}

pub fn command(ctx: *Context, tokens: []const []const u8) !u8 {
    const opts = switch (try parse(ctx, tokens)) {
        .help => return 0,
        .options => |value| value,
    };

    const bench_time: BenchTime = blk: {
        const spec = opts.benchtime orelse "100ms";
        break :blk parseBenchTime(spec) catch {
            try helpers.report(ctx, "invalid benchtime '{s}'", .{spec});
            return error.Reported;
        };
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
        if (value.len > 0 and value[0] == 't') {
            var setup = try client.query(ctx.gpa, "SELECT pguana_test.setup()");
            defer setup.deinit();
            if (setup.error_info) |*err| {
                try wire.printError(ctx.stderr, "pguana_test.setup failed", err);
                return error.Reported;
            }
        }
    }

    const rows = try loadBenchmarks(ctx, &ephemeral);
    var ran: u32 = 0;
    for (rows) |row| {
        if (opts.filter) |filter| {
            if (mem.find(u8, row.name, filter) == null) continue;
        }
        ran += 1;
        var sample: u32 = 0;
        while (sample < opts.count) : (sample += 1) {
            const result: Measurement = switch (bench_time) {
                .iterations => |n| blk: {
                    const total = try runOnce(ctx, &ephemeral, row.func, @max(n, 1));
                    break :blk .{ .n = @max(n, 1), .total_ns = total };
                },
                .duration_ns => |target_ns| try calibrate(ctx, &ephemeral, row.func, target_ns),
            };
            const n_f: f64 = @floatFromInt(result.n);
            const ns_per_op = result.total_ns / n_f;
            try ctx.stdout.print(
                "Benchmark{s} {d} {d:.2} ns/op\n",
                .{ row.name, result.n, ns_per_op },
            );
        }
    }
    if (ran == 0) {
        if (opts.filter) |filter| {
            try helpers.report(ctx, "no benchmarks match '{s}'", .{filter});
        } else {
            try helpers.report(ctx, "no benchmarks in the test extension", .{});
        }
        return error.Reported;
    }
    return 0;
}

const Measurement = struct {
    n: u64,
    total_ns: f64,
};

fn calibrate(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    func: []const u8,
    target_ns: u64,
) !Measurement {
    var n: u64 = 1;
    var total: f64 = 0;
    var round: usize = 0;
    while (true) : (round += 1) {
        total = try runOnce(ctx, ephemeral, func, n);
        if (total >= @as(f64, @floatFromInt(target_ns))) break;
        if (round >= 40) break;
        const target_f: f64 = @floatFromInt(target_ns);
        const scale = @max(1.0, target_f / @max(total, 1.0));
        const grown = @as(f64, @floatFromInt(n)) * @min(scale * 1.1, 100.0);
        const next_f = @max(grown, @as(f64, @floatFromInt(n + 1)));
        n = @intFromFloat(@ceil(@min(next_f, 1e12)));
    }
    return .{ .n = n, .total_ns = total };
}

fn runOnce(
    ctx: *Context,
    ephemeral: *const cluster.Ephemeral,
    func: []const u8,
    n: u64,
) !f64 {
    var client = try connectTo(ctx, ephemeral.socket_dir, ephemeral.port, "postgres");
    defer client.deinit();
    const ident = try helpers.quoteIdent(ctx.arena, func);
    const sql = try ctx.arena.print("SELECT pguana_test.{s}({d})", .{ ident, n });
    var outcome = try client.query(ctx.gpa, sql);
    defer outcome.deinit();
    if (outcome.error_info) |*err| {
        try wire.printError(ctx.stderr, "benchmark query failed", err);
        return error.Reported;
    }
    if (outcome.rows.len == 0 or outcome.rows[0].len == 0) {
        try helpers.report(ctx, "benchmark returned no row", .{});
        return error.Reported;
    }
    const text = outcome.rows[0][0] orelse {
        try helpers.report(ctx, "benchmark returned NULL", .{});
        return error.Reported;
    };
    return std.fmt.parseFloat(f64, text) catch {
        try helpers.report(ctx, "benchmark returned '{s}'", .{text});
        return error.Reported;
    };
}

fn loadBenchmarks(ctx: *Context, ephemeral: *const cluster.Ephemeral) ![]const BenchRow {
    var client = try connectTo(ctx, ephemeral.socket_dir, ephemeral.port, "postgres");
    defer client.deinit();
    var outcome = try client.query(
        ctx.gpa,
        "SELECT name, func FROM pguana_test.benchmarks ORDER BY ord",
    );
    defer outcome.deinit();
    if (outcome.error_info) |*err| {
        try wire.printError(ctx.stderr, "cannot read pguana_test.benchmarks", err);
        return error.Reported;
    }
    var list: std.ArrayList(BenchRow) = .empty;
    for (outcome.rows) |row| {
        if (row.len < 2) continue;
        try list.append(ctx.arena, .{
            .name = try ctx.arena.dupe(u8, row[0] orelse ""),
            .func = try ctx.arena.dupe(u8, row[1] orelse ""),
        });
    }
    return list.toOwnedSlice(ctx.arena);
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

test "bench flag parsing takes filter, count, and benchtime" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    const parsed = try parse(&fixture.ctx, &.{
        "--root",
        "proj",
        "--filter",
        "Spi",
        "--count",
        "5",
        "--benchtime",
        "250ms",
        "--no-env",
    });
    const opts = switch (parsed) {
        .help => return error.TestUnexpectedResult,
        .options => |value| value,
    };
    try testing.expectEqualStrings("Spi", opts.filter.?);
    try testing.expectEqual(@as(u32, 5), opts.count);
    try testing.expectEqualStrings("250ms", opts.benchtime.?);
    try testing.expect(opts.no_env);
}

test "benchtime parses durations and iteration counts" {
    try testing.expectEqual(@as(u64, 8), (try parseBenchTime("8x")).iterations);
    try testing.expectEqual(@as(u64, 250_000_000), (try parseBenchTime("250ms")).duration_ns);
    try testing.expectEqual(@as(u64, 1_000_000_000), (try parseBenchTime("1s")).duration_ns);
    try testing.expectError(error.InvalidBenchTime, parseBenchTime("nope"));
}

test "bench rejects an unknown option" {
    var fixture: testutil.Fixture = undefined;
    fixture.init();
    defer fixture.deinit();

    try testing.expectError(error.Usage, parse(&fixture.ctx, &.{"--bogus"}));
}
