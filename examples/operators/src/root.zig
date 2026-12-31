//! operators: operators, casts, and aggregates over Zig functions and a base
//! type, shaped like pgrx's operators example.

const std = @import("std");
const Allocator = std.mem.Allocator;
const testing = std.testing;

const pguana = @import("pguana");

const Counter = struct {
    raw: i64,

    fn encode(self: Counter, allocator: Allocator) ![]u8 {
        const out = try allocator.alloc(u8, 8);
        std.mem.writeInt(i64, out[0..8], self.raw, .big);
        return out;
    }

    fn decode(bytes: []const u8) !Counter {
        if (bytes.len != 8) return error.InvalidCounter;
        return .{ .raw = std.mem.readInt(i64, bytes[0..8], .big) };
    }
};

pub const extension = pguana.extension(.{
    .types = .{
        .counter = pguana.base(Counter, .{
            .encode = Counter.encode,
            .decode = Counter.decode,
        }),
    },
    .functions = .{
        .counter_from_bigint = pguana.function(counterFromBigint, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .counter_value = pguana.function(counterValue, .{
            .args = .{"value"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .counter_eq = pguana.function(counterEq, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .counter_lt = pguana.function(counterLt, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .my_add = pguana.function(myAdd, .{
            .args = .{ "a", "b" },
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
    .sql = .{
        pguana.sql(
            \\CREATE OPERATOR = (
            \\    LEFTARG = counter,
            \\    RIGHTARG = counter,
            \\    FUNCTION = counter_eq,
            \\    COMMUTATOR = =
            \\);
            \\CREATE OPERATOR < (
            \\    LEFTARG = counter,
            \\    RIGHTARG = counter,
            \\    FUNCTION = counter_lt,
            \\    COMMUTATOR = >
            \\);
            \\CREATE CAST (bigint AS counter)
            \\    WITH FUNCTION counter_from_bigint(bigint)
            \\    AS ASSIGNMENT;
            \\CREATE AGGREGATE my_sum(bigint) (
            \\    SFUNC = my_add,
            \\    STYPE = bigint
            \\);
        , .{ .name = "operators" }),
    },
});

fn counterFromBigint(value: i64) Counter {
    return .{ .raw = value };
}

fn counterValue(value: Counter) i64 {
    return value.raw;
}

fn counterEq(a: Counter, b: Counter) bool {
    return a.raw == b.raw;
}

fn counterLt(a: Counter, b: Counter) bool {
    return a.raw < b.raw;
}

fn myAdd(a: i64, b: i64) i64 {
    return a + b;
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("compares counters with =", testEq, .{}),
        pguana.case("orders counters with <", testLt, .{}),
        pguana.case("casts bigint to counter", testCast, .{}),
        pguana.case("sums bigints with an aggregate", testAggregate, .{}),
    },
});

fn testEq() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT (5::bigint)::counter = (5::bigint)::counter AND " ++
            "NOT ((5::bigint)::counter = (6::bigint)::counter)",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expectEqual(true, try rows.row().get(bool, 0));
}

fn testLt() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT (3::bigint)::counter < (5::bigint)::counter AND " ++
            "NOT ((5::bigint)::counter < (3::bigint)::counter)",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expectEqual(true, try rows.row().get(bool, 0));
}

fn testCast() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query("SELECT counter_value(42::bigint::counter)", .{});
    try testing.expect(rows.next());
    try testing.expectEqual(@as(i64, 42), try rows.row().get(i64, 0));
}

fn testAggregate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT my_sum(x) FROM (VALUES (1::bigint), (2), (3)) AS t(x)",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expectEqual(@as(i64, 6), try rows.row().get(i64, 0));
}
