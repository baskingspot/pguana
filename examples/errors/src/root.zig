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
        .log_messages = pguana.function(logMessages, .{
            .args = .{},
        }),
        .parse_ok = pguana.function(parseOk, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .wrap_current = pguana.function(wrapCurrent, .{
            .args = .{},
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

fn wrapCurrent() !i32 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = conn.exec("SELECT 1/0", .{}) catch |e| {
        if (e != error.PgError) return e;
    };
    return pguana.err.raise(.raise_exception, "wrapped", .{
        .detail = pguana.err.current().message,
    });
}

fn parseOk(sql: []const u8) !bool {
    const sql_z = try pguana.allocator.allocSentinel(u8, sql.len, 0);
    @memcpy(sql_z, sql);
    _ = pguana.guard.callRecoverable(pguana.c.pg_parse_query, .{sql_z.ptr}) catch {
        pguana.err.clear();
        return false;
    };
    return true;
}

fn logMessages() i32 {
    const log = std.log.scoped(.demo);
    std.log.warn("std.log warning from pguana", .{});
    log.warn("scoped warning {d}", .{7});
    return 0;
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
        pguana.case("recovers a read-only parse error", testParseOk, .{}),
        pguana.case("original survives a nested pguana call", testNestedSuccess, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "original survives nested",
            },
        }),
        pguana.case("original survives a nested pguana error", testNestedRaise, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "original survives nested raise",
            },
        }),
        pguana.case("wraps the current error without aliasing", testWrapCurrentDetail, .{}),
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

fn testNameTooLong() !void {
    _ = try pguana.Name.fromBytes(
        "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" ++
            "abcdefghijklmnop",
    );
}

fn testPanic() !void {
    _ = causePanic();
}

fn nestedSuccessCleanup() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.execRowsOne(bool, "SELECT parse_ok('SELECT 1')", .{}) catch false;
}

fn nestedRaiseCleanup() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.execRowsOne(i32, "SELECT throw_error('nested error')", .{}) catch 0;
}

fn testNestedSuccess() !void {
    defer nestedSuccessCleanup();
    return pguana.err.raise(.raise_exception, "original survives nested", .{});
}

fn testNestedRaise() !void {
    defer nestedRaiseCleanup();
    return pguana.err.raise(.raise_exception, "original survives nested raise", .{});
}

fn testWrapCurrentDetail() !void {
    try testing.expectError(error.PgError, pguana.txn.subtransaction(wrapCurrent));
    const report = pguana.err.current();
    try testing.expectEqualStrings("wrapped", report.message);
    try testing.expectEqualStrings("division by zero", report.detail);
    pguana.err.clear();
}

fn testParseOk() !void {
    try testing.expect(try parseOk("SELECT 1"));
    try testing.expect(!try parseOk("not sql"));
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const value = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), value);
}
