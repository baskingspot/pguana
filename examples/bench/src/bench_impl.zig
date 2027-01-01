//! In-backend benchmark rows for the pguana runtime: direct calls, the
//! allocator, the guard frame, SPI in its exec, query, prepared, and
//! array-parameter forms, and direct versus guarded hook forwarding.

const pguana = @import("pguana");

pub fn noop() i32 {
    return 42;
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

pub fn countChars(text: []const u8, target: []const u8) i32 {
    if (target.len != 1) return 0;
    var n: i32 = 0;
    for (text) |ch| {
        if (ch == target[0]) n += 1;
    }
    return n;
}

pub fn arraySum(values: []const i32) i64 {
    var total: i64 = 0;
    for (values) |v| total += v;
    return total;
}

pub fn benchNoopCall(b: *pguana.Bench) void {
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        sink +%= noop();
    }
}

pub fn benchAddCall(b: *pguana.Bench) void {
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        sink +%= add(2, 3);
    }
}

pub fn benchAllocPrint(b: *pguana.Bench) !void {
    while (b.loop()) {
        const text = try pguana.allocator.print("Hello, {s}!", .{"world"});
        b.keepAlive(text);
        pguana.allocator.free(text);
    }
}

pub fn benchGuardCall(b: *pguana.Bench) !void {
    while (b.loop()) {
        try pguana.guard.call(pguana.bgworker.sleep, .{0});
    }
}

pub fn benchSpiExec(b: *pguana.Bench) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    while (b.loop()) {
        _ = try conn.exec("SELECT add(2, 3)", .{});
    }
}

pub fn benchSpiQuery(b: *pguana.Bench) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        var rows = try conn.query("SELECT count_chars('banana', 'a')", .{});
        if (rows.next()) {
            sink +%= rows.row().get(i32, 0) catch return error.ReadFailed;
        }
    }
}

pub fn benchSpiPrepared(b: *pguana.Bench) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare("SELECT add($1, $2)", .{ i32, i32 });
    defer stmt.free();
    while (b.loop()) {
        _ = try stmt.exec(.{ @as(i32, 2), @as(i32, 3) });
    }
}

pub fn benchSpiArrayParam(b: *pguana.Bench) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare("SELECT array_sum($1)", .{[]const i32});
    defer stmt.free();
    var values: [64]i32 = undefined;
    for (&values, 0..) |*v, i| v.* = @intCast(i);
    const items: []const i32 = values[0..];
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        var rows = try stmt.query(.{items});
        if (rows.next()) {
            sink +%= rows.row().get(i64, 0) catch return error.ReadFailed;
        }
    }
}

const Counter = struct {
    var target: pguana.Oid = .invalid;
    var calls: usize = 0;

    fn needs(oid: pguana.Oid) bool {
        return oid.value == target.value;
    }

    fn hook(args: *const pguana.FunctionHookArgs) void {
        if (args.event == .start and needs(args.oid)) calls += 1;
    }
};

/// One prepared query per iteration. A variable argument prevents folding.
pub fn benchFmgrCalls(b: *pguana.Bench) !void {
    try countCalls(b, .inner);
}

pub fn benchFmgrCallsOuter(b: *pguana.Bench) !void {
    try countCalls(b, .outer);
}

fn countCalls(b: *pguana.Bench, order: pguana.FunctionHookOrder) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    Counter.target = try pguana.functionOid(.{ .unqualified = "add" }, &.{ .int4, .int4 });
    pguana.hooks.fmgr.set(.{ .needs = Counter.needs, .hook = Counter.hook, .order = order });
    defer pguana.hooks.fmgr.remove();
    var stmt = try conn.prepare("SELECT add(i, 1) FROM generate_series(1, 32) AS i", .{});
    defer stmt.free();
    while (b.loop()) {
        Counter.calls = 0;
        _ = try stmt.exec(.{});
        if (Counter.calls != 32) return error.WrongCallCount;
    }
}

// Each helper installs one handler for the loop and removes it on exit, so
// repeated samples never stack or leak registrations.
fn Forward(comptime Args: type) type {
    return struct {
        var calls: u64 = 0;

        fn direct(args: *const Args) !void {
            calls += 1;
            args.nextUnchecked();
        }

        fn guarded(args: *const Args) !void {
            calls += 1;
            try args.next();
        }
    };
}

const PostParseHook = Forward(pguana.PostParseAnalyzeArgs);

/// One unprepared SPI SELECT per iteration, so PostgreSQL parses and analyzes
/// the statement each time and the post-parse hook forwards once per query.
fn runPostParseHook(
    b: *pguana.Bench,
    handler: *const fn (*const pguana.PostParseAnalyzeArgs) anyerror!void,
) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    PostParseHook.calls = 0;
    pguana.hooks.post_parse_analyze.set(handler);
    defer pguana.hooks.post_parse_analyze.remove();
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        const value = (try conn.queryOne(i32, "SELECT add(2, 3)", .{})) orelse
            return error.MissingRow;
        if (value != 5) return error.WrongValue;
        sink +%= value;
    }
    if (PostParseHook.calls != b.n) return error.WrongCallCount;
}

pub fn benchHookPostParseDirect(b: *pguana.Bench) !void {
    return runPostParseHook(b, PostParseHook.direct);
}

pub fn benchHookPostParseGuarded(b: *pguana.Bench) !void {
    return runPostParseHook(b, PostParseHook.guarded);
}

const ExecutorHook = Forward(pguana.ExecutorRunArgs);

/// One prepared SPI SELECT per iteration, so the executor-run hook forwards
/// once per execution and its result proves the plan ran.
fn runExecutorHook(
    b: *pguana.Bench,
    handler: *const fn (*const pguana.ExecutorRunArgs) anyerror!void,
) !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare("SELECT add(2, 3)", .{});
    defer stmt.free();
    ExecutorHook.calls = 0;
    pguana.hooks.executor_run.set(handler);
    defer pguana.hooks.executor_run.remove();
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        const value = (try stmt.queryOne(i32, .{})) orelse return error.MissingRow;
        if (value != 5) return error.WrongValue;
        sink +%= value;
    }
    if (ExecutorHook.calls != b.n) return error.WrongCallCount;
}

pub fn benchHookExecutorDirect(b: *pguana.Bench) !void {
    return runExecutorHook(b, ExecutorHook.direct);
}

pub fn benchHookExecutorGuarded(b: *pguana.Bench) !void {
    return runExecutorHook(b, ExecutorHook.guarded);
}
