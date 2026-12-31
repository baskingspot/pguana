//! bench: in-backend benchmarks for the pguana runtime.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

const bench = @import("bench.zig");
const impl = @import("bench_impl.zig");

pub const extension = pguana.extension(.{
    .functions = .{
        .noop = pguana.function(impl.noop, .{
            .args = .{},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .add = pguana.function(impl.add, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .count_chars = pguana.function(impl.countChars, .{
            .args = .{ "text", "target" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .array_sum = pguana.function(impl.arraySum, .{
            .args = .{"values"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("bench functions work", testFuncs, .{}),
    },
    .benchmarks = bench.benchmarks,
});

fn testFuncs() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const sum = (try conn.queryOne(i32, "SELECT add(2, 3)", .{})).?;
    try testing.expectEqual(@as(i32, 5), sum);
}
