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
        .recover_nested = pguana.function(recoverNested, .{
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

const FailNested = struct {
    pub fn call(_: FailNested) !void {
        return pguana.err.raise(.raise_exception, "nested subtransaction failure", .{});
    }
};

fn recoverNested() !bool {
    pguana.txn.subtransaction(FailNested{}) catch |e| {
        if (e == error.OutOfMemory) return e;
        pguana.err.clear();
    };
    return false;
}

fn nestedSubCleanup() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.execRowsOne(bool, "SELECT recover_nested()", .{}) catch false;
}

fn testNestedSub() !void {
    defer nestedSubCleanup();
    return pguana.err.raise(.raise_exception, "original survives nested subtransaction", .{});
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
        pguana.case("original survives a nested recovered error", testNestedRecover, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "original survives nested recovery",
            },
        }),
        pguana.case("original survives a nested panic", testNestedPanic, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "original survives nested panic",
            },
        }),
        pguana.case("original survives a nested subtransaction clear", testNestedSub, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "original survives nested subtransaction",
            },
        }),
        pguana.case("debug rejects a double free", testPallocDoubleFree, .{
            .expect_error = if (std.debug.runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "double free or stale memory",
            } else null,
        }),
        pguana.case("debug rejects a wrong-length free", testPallocWrongLength, .{
            .expect_error = if (std.debug.runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "size mismatch",
            } else null,
        }),
        pguana.case("debug rejects a free after context reset", testPallocAfterReset, .{
            .expect_error = if (std.debug.runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "double free or stale memory",
            } else null,
        }),
        pguana.case("debug rejects a wrong pinned context free", testPallocWrongContext, .{
            .expect_error = if (std.debug.runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "wrong memory context",
            } else null,
        }),
        pguana.case("debug rejects deleting the current context", testDeleteCurrentContext, .{
            .expect_error = if (std.debug.runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "reached unreachable code",
            } else null,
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

fn nestedRecoverCleanup() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.execRowsOne(bool, "SELECT parse_ok('not sql')", .{}) catch false;
}

fn nestedPanicCleanup() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.execRowsOne(i32, "SELECT cause_panic()", .{}) catch 0;
}

fn testNestedRecover() !void {
    defer nestedRecoverCleanup();
    return pguana.err.raise(.raise_exception, "original survives nested recovery", .{});
}

fn testNestedPanic() !void {
    defer nestedPanicCleanup();
    return pguana.err.raise(.raise_exception, "original survives nested panic", .{});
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

fn testPallocDoubleFree() !void {
    if (comptime !std.debug.runtime_safety) return;
    const gpa = pguana.allocator;
    const buf = try gpa.alloc(u8, 8);
    gpa.free(buf);
    gpa.free(buf);
}

fn testPallocWrongLength() !void {
    if (comptime !std.debug.runtime_safety) return;
    const gpa = pguana.allocator;
    const buf = try gpa.alloc(u8, 8);
    gpa.free(buf[0..4]);
}

fn testPallocAfterReset() !void {
    if (comptime !std.debug.runtime_safety) return;
    const ctx = pguana.palloc.createContext("pguana debug reset test");
    const gpa = pguana.contextAllocator(ctx);
    const buf = try gpa.alloc(u8, 8);
    pguana.palloc.resetContext(ctx);
    gpa.free(buf);
}

fn testPallocWrongContext() !void {
    if (comptime !std.debug.runtime_safety) return;
    const ctx1 = pguana.palloc.createContext("pguana debug pinned test one");
    const ctx2 = pguana.palloc.createContext("pguana debug pinned test two");
    const gpa1 = pguana.contextAllocator(ctx1);
    const buf = try gpa1.alloc(u8, 8);
    pguana.contextAllocator(ctx2).free(buf);
}

fn testDeleteCurrentContext() !void {
    if (comptime !std.debug.runtime_safety) return;
    pguana.palloc.deleteContext(pguana.palloc.currentContext());
}
