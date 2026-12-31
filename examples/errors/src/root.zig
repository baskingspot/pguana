//! errors: errors raised from Zig, details and hints, and panics.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .throw_error = pguana.function(throwError, .{
            .args = .{"message"},
            .volatility = .immutable,
        }),
        .throw_detailed = pguana.function(throwDetailed, .{
            .args = .{"message"},
            .volatility = .immutable,
        }),
        .check_range = pguana.function(checkRange, .{
            .args = .{"value"},
            .volatility = .immutable,
        }),
        .cause_panic = pguana.function(causePanic, .{
            .args = .{},
            .volatility = .immutable,
        }),
    },
});

fn throwError(message: []const u8) !i32 {
    return pguana.err.raise(.invalid_parameter_value, message, .{});
}

fn throwDetailed(message: []const u8) !i32 {
    return pguana.err.raise(.invalid_parameter_value, message, .{
        .detail = "this is the detail",
        .hint = "this is the hint",
    });
}

fn checkRange(value: i32) !i32 {
    if (value < 0 or value > 100) {
        return pguana.err.raiseFmt(
            .numeric_value_out_of_range,
            "value {d} is outside 0..100",
            .{value},
        );
    }
    return value;
}

fn causePanic() i32 {
    @panic("boom from Zig");
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("raises a message", testRaise, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "something went wrong",
            },
        }),
        pguana.case("raises with detail and hint", testRaiseDetailed, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "detailed failure",
            },
        }),
        pguana.case("formats a range error", testRange, .{
            .expect_error = .{
                .sqlstate = .numeric_value_out_of_range,
                .message_contains = "value 101 is outside 0..100",
            },
        }),
        pguana.case("accepts in-range values", testRangeOk, .{}),
        pguana.case("rejects a too-long C string", testCStringTooLong, .{
            .expect_error = .{
                .sqlstate = .name_too_long,
                .message_contains = "does not fit",
            },
        }),
        pguana.case("rejects a too-long name", testNameTooLong, .{
            .expect_error = .{
                .sqlstate = .name_too_long,
                .message_contains = "limit is 63",
            },
        }),
        pguana.case("turns a panic into a PostgreSQL error", testPanic, .{
            .expect_error = .{
                .sqlstate = .internal_error,
                .message_contains = "boom from Zig",
            },
        }),
    },
});

fn testRaise() !void {
    _ = try throwError("something went wrong");
}

fn testRaiseDetailed() !void {
    _ = try throwDetailed("detailed failure");
}

fn testRange() !void {
    _ = try checkRange(101);
}

fn testRangeOk() !void {
    try testing.expectEqual(@as(i32, 42), try checkRange(42));
}

fn testCStringTooLong() !void {
    var buf: [8]u8 = undefined;
    _ = try pguana.cstr.copy(&buf, "this does not fit");
}

fn testNameTooLong() !void {
    _ = try pguana.Name.fromBytes(
        "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" ++
            "abcdefghijklmnop",
    );
}

fn testPanic() !void {
    _ = causePanic();
}
