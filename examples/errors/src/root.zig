//! errors: errors raised from Zig, details and hints, and panics.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

const runtime_safety = @import("builtin").mode.runtimeSafety();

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
    return pguana.raise(.invalid_parameter_value, message, .{});
}

fn throwDetailed(message: []const u8) !i32 {
    return pguana.raise(.invalid_parameter_value, message, .{
        .detail = "this is the detail",
        .hint = "this is the hint",
    });
}

fn checkRange(value: i32) !i32 {
    if (value < 0 or value > 100) {
        return pguana.raiseFmt(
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
        return pguana.raise(.raise_exception, "nested subtransaction failure", .{});
    }
};

fn recoverNested() !bool {
    pguana.subtransaction(FailNested{}) catch |e| {
        if (e == error.OutOfMemory) return e;
        pguana.clearError();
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
    return pguana.raise(.raise_exception, "original survives nested subtransaction", .{});
}

fn wrapCurrent() !i32 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = conn.exec("SELECT 1/0", .{}) catch |e| {
        if (e != error.PgError) return e;
    };
    return pguana.raise(.raise_exception, "wrapped", .{
        .detail = pguana.currentError().message,
    });
}

fn parseOk(sql: []const u8) !bool {
    _ = pguana.parse.raw(sql) catch |e| {
        if (pguana.consumeError(e, .syntax_error)) return false;
        return e;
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
        pguana.case("custom SQLSTATE survives a mismatch", testCustomState, .{}),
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
        pguana.case("same SQLSTATE preserves outer report", testOuterReportSameState, .{
            .expect_error = .{
                .sqlstate = .syntax_error,
                .message_contains = "outer syntax error",
            },
        }),
        pguana.case("nested guard cleanup keeps the original error", testNestedGuardCleanup, .{}),
        pguana.case("consumeError rejects query_canceled", testConsumeCancelCode, .{}),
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
        pguana.case("memory context pins allocations across switches", testMemoryContext, .{}),
        pguana.case("debug rejects a double free", testPallocDoubleFree, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "double free or stale memory",
            } else null,
        }),
        pguana.case("debug rejects a wrong-length free", testPallocWrongLength, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "size mismatch",
            } else null,
        }),
        pguana.case("debug rejects a free after context reset", testPallocAfterReset, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "double free or stale memory",
            } else null,
        }),
        pguana.case("debug rejects a wrong pinned context free", testPallocWrongContext, .{
            .expect_error = if (runtime_safety) .{
                .sqlstate = .internal_error,
                .message_contains = "wrong memory context",
            } else null,
        }),
        pguana.case("debug rejects deleting the current context", testDeleteCurrentContext, .{
            .expect_error = if (runtime_safety) .{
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
    return pguana.raise(.raise_exception, "original survives nested", .{});
}

fn testNestedRaise() !void {
    defer nestedRaiseCleanup();
    return pguana.raise(.raise_exception, "original survives nested raise", .{});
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
    return pguana.raise(.raise_exception, "original survives nested recovery", .{});
}

fn testNestedPanic() !void {
    defer nestedPanicCleanup();
    return pguana.raise(.raise_exception, "original survives nested panic", .{});
}

fn testOuterReportSameState() !void {
    defer nestedRecoverCleanup();
    return pguana.raise(.syntax_error, "outer syntax error", .{});
}

fn nestedGuardCleanup() void {
    var conn = pguana.spi.connect() catch return;
    defer conn.finish();
    _ = conn.exec("SELECT invalid_cleanup_column", .{}) catch 0;
}

const GuardFailure = struct {
    pub fn call(_: GuardFailure) !void {
        defer nestedGuardCleanup();
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec("SELECT 1/0", .{});
    }
};

fn testNestedGuardCleanup() !void {
    try testing.expectError(error.PgError, pguana.subtransaction(GuardFailure{}));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expectEqualStrings("division by zero", report.message);
    try testing.expect(!pguana.consumeError(error.PgError, .unique_violation));
    try testing.expect(pguana.consumeError(error.PgError, .division_by_zero));
    try testing.expect(pguana.currentError().sqlstate == null);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    try testing.expectEqual(@as(i32, 1), (try conn.queryOne(i32, "SELECT 1", .{})).?);
}

fn testConsumeCancelCode() !void {
    const e = pguana.raise(.query_canceled, "cancelled by code", .{});
    try testing.expect(!pguana.consumeError(e, .query_canceled));
    try testing.expect(pguana.currentError().sqlstate == .query_canceled);
    try testing.expectEqualStrings("cancelled by code", pguana.currentError().message);
    pguana.clearError();
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.consumeError(e, .query_canceled));
    var conn = try pguana.spi.connect();
    defer conn.finish();
    try testing.expectEqual(@as(i32, 1), (try conn.queryOne(i32, "SELECT 1", .{})).?);
}

fn testWrapCurrentDetail() !void {
    try testing.expectError(error.PgError, pguana.subtransaction(wrapCurrent));
    const report = pguana.currentError();
    try testing.expectEqualStrings("wrapped", report.message);
    try testing.expectEqualStrings("division by zero", report.detail);
    pguana.clearError();
}

fn testCustomState() !void {
    const state: pguana.SqlState = .fromBytes("ZZ999");
    const e = pguana.raise(state, "custom", .{ .detail = "detail", .hint = "hint" });
    try testing.expect(!pguana.consumeError(e, .unique_violation));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == state);
    try testing.expectEqualStrings("custom", report.message);
    try testing.expectEqualStrings("detail", report.detail);
    try testing.expectEqualStrings("hint", report.hint);
    try testing.expect(pguana.consumeError(e, state));
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expectEqualStrings("ZZ999", &report.sqlstate.?.code());
}

fn testParseOk() !void {
    try testing.expect(try parseOk("SELECT 1"));
    try testing.expect(!try parseOk("not sql"));
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const value = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), value);
}

fn testMemoryContext() !void {
    const Context = pguana.MemoryContext;
    const caller: Context = .current();
    const parent: Context = try .init("pguana parent", .{});
    defer parent.deinit();
    const child: Context = try .init("pguana child", .{ .parent = parent });
    defer child.deinit();
    try testing.expect(parent.raw != caller.raw);
    try testing.expect(child.raw != parent.raw);
    const pinned = parent.allocator();
    const dynamic = pguana.allocator;
    {
        const previous = child.switchTo();
        defer _ = previous.switchTo();
        try testing.expect(previous.raw == caller.raw);
        try testing.expect(Context.current().raw == child.raw);
        const buf = try pinned.alloc(u8, 8);
        defer pinned.free(buf);
        const temp = try dynamic.alloc(u8, 8);
        try testing.expect(buf.ptr != temp.ptr);
        child.reset();
    }
    try testing.expect(Context.current().raw == caller.raw);
    const bytes = try child.allocator().alloc(u8, 8);
    child.allocator().free(bytes);
}

fn testPallocDoubleFree() !void {
    if (!runtime_safety) return;
    const gpa = pguana.allocator;
    const buf = try gpa.alloc(u8, 8);
    gpa.free(buf);
    gpa.free(buf);
}

fn testPallocWrongLength() !void {
    if (!runtime_safety) return;
    const gpa = pguana.allocator;
    const buf = try gpa.alloc(u8, 8);
    gpa.free(buf[0..4]);
}

fn testPallocAfterReset() !void {
    if (!runtime_safety) return;
    const ctx: pguana.MemoryContext = try .init("pguana debug reset test", .{});
    const gpa = ctx.allocator();
    const buf = try gpa.alloc(u8, 8);
    ctx.reset();
    gpa.free(buf);
}

fn testPallocWrongContext() !void {
    if (!runtime_safety) return;
    const first: pguana.MemoryContext = try .init("pguana first", .{});
    const second: pguana.MemoryContext = try .init("pguana second", .{});
    const buf = try first.allocator().alloc(u8, 8);
    second.allocator().free(buf);
}

fn testDeleteCurrentContext() !void {
    if (!runtime_safety) return;
    const ctx: pguana.MemoryContext = .current();
    ctx.deinit();
}
