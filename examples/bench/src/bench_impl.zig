//! In-backend benchmark rows for the pguana runtime: direct calls, the
//! allocator, the guard frame, and SPI in its exec, query, prepared, and
//! array-parameter forms.

const pguana = @import("pguana");
const raw = pguana.raw;

pub fn noop() i32 {
    return 42;
}

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

pub fn countChars(text: []const u8, target: []const u8) i32 {
    if (target.len != 1) return 0;
    var n: i32 = 0;
    for (text) |c| {
        if (c == target[0]) n += 1;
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
        try pguana.guard.call(raw.pg_usleep, .{0});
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
