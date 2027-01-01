//! Internal backend checks for pguana. These tests may use `pguana.c` to
//! cross-check the safe wrappers against PostgreSQL directly.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const pguana = @import("pguana");

const plan_tests = @import("plan_tests.zig");

pub const extension = pguana.extension(.{
    .functions = .{
        .installing_extension = pguana.function(installingExtension, .{}),
        .hook_target = pguana.function(hookTarget, .{ .args = .{"fail"} }),
        .fn_extra_probe = pguana.function(fnExtraProbe, .{ .args = .{"input"} }),
        .fn_extra_mismatch = pguana.function(fnExtraMismatch, .{}),
        .fn_extra_direct = pguana.function(fnExtraDirect, .{ .args = .{"input"} }),
    },
    .sql = .{pguana.sql(
        "CREATE TABLE install_record AS SELECT installing_extension() AS installed;",
        .{ .name = "install_record" },
    )},
});

pub const tests = pguana.tests(.{
    .setup_sql = "CREATE TABLE pguana_lock_target (id integer);",
    .cases = .{
        pguana.case("backend settings match the server", testBackendSettings, .{}),
        pguana.case("worker wait returns cancellation to Zig", testWaitCancel, .{
            .expect_error = .{ .sqlstate = .query_canceled, .message_contains = "statement" },
        }),
        pguana.case("interrupt checks propagate cancellation", testInterrupt, .{
            .expect_error = .{ .sqlstate = .query_canceled },
        }),
        pguana.case("identifies the active installation script", testInstallation, .{}),
        pguana.case("discarded plans revalidate on execution", testDiscardPlans, .{}),
        pguana.case("function hooks preserve the previous slot", testHookChain, .{}),
        pguana.case("function hooks keep inner order by default", testHookInnerOrder, .{}),
        pguana.case(
            "function hooks wrap the previous hook in outer order",
            testHookOuterOrder,
            .{},
        ),
        pguana.case(
            "function hooks balance previous start and end errors",
            testHookOuterPreviousErrors,
            .{},
        ),
        pguana.case(
            "function hooks keep inner order previous errors",
            testHookInnerPreviousErrors,
            .{},
        ),
        pguana.case(
            "function hook abort keeps the target error in outer order",
            testHookAbort,
            .{},
        ),
        pguana.case("memory contexts match PostgreSQL ownership", testMemoryContext, .{}),
        pguana.case("a Zig arena can use the current context", testArena, .{}),
        pguana.case("fixed scratch space stays within a Postgres allocation", testFixed, .{}),
        pguana.case("node lists reject the wrong node tag", testListTag, .{
            .expect_error = .{
                .sqlstate = .internal_error,
                .message_contains = "unexpected node tag",
            },
        }),
        pguana.case("executor hook chains and restores previous", testExecutorChain, .{}),
        pguana.case("executor hook preserves deny and non-throwing paths", testExecutorDeny, .{}),
        pguana.case("executor hook propagates errors", testExecutorErrors, .{}),
        pguana.case(
            "object access hook chains and keeps prior denials",
            testObjectAccessChain,
            .{},
        ),
        pguana.case("executor run remove keeps later hooks", testExecutorRunRemoveLater, .{}),
        pguana.case("object access remove keeps later hooks", testObjectAccessRemoveLater, .{}),
        pguana.case("previous hook errors run defers", testObjectAccessForwardError, .{}),
        pguana.case("hook forwarding modes keep the outer guard", testHookForwardingModes, .{}),
        pguana.case("range vars resolve with a relation lock", testRangeVarLock, .{}),
        pguana.case("syscache tuples read typed fields", testSysCacheRead, .{}),
        pguana.case("syscache tuples reject a wrong field type", testSysCacheWrongType, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
        pguana.case("catalog scans reject user relations", testCatalogScanUserRelation, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "system catalog relation",
            },
        }),
        pguana.case("catalog tuples reject a wrong field type", testCatalogTupleWrongType, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "does not match",
            },
        }),
        pguana.case(
            "catalog tuple get indexes match names across tuples",
            testCatalogTupleIndexing,
            .{},
        ),
        pguana.case("inspects real plan trees and subplans", plan_tests.testRealPlans, .{}),
        pguana.case("walks node-specific plan children", plan_tests.testSyntheticPlanTree, .{}),
        pguana.case("function call extra stores aligned state in fn_mcxt", testFnExtraState, .{}),
        pguana.case("function call extra rejects a different type", testFnExtraMismatch, .{
            .expect_error = .{
                .sqlstate = .datatype_mismatch,
                .message_contains = "extra slot holds",
            },
        }),
        pguana.case("function call extra checks types before casting", testFnExtraTagChecks, .{}),
        pguana.case("function call extra reports missing call context", testFnExtraNoCallSite, .{}),
        pguana.case(
            "function call extra starts fresh after its context resets",
            testFnExtraContextReset,
            .{},
        ),
        pguana.case(
            "WAL description restores the caller context on error",
            testWalDescriptionError,
            .{},
        ),
        pguana.case(
            "SPI rows survive a released subtransaction",
            testRowsAcrossSubtransaction,
            .{},
        ),
        pguana.case(
            "SPI rows survive a rolled-back subtransaction",
            testRowsAfterRollback,
            .{},
        ),
    },
});

fn testRangeVarLock() !void {
    const target: pguana.QualifiedName = .{ .unqualified = "pguana_lock_target" };
    const range: pguana.RangeVar = try .fromName(target);
    try testing.expectEqualStrings("pguana_lock_target", range.relationName());
    try testing.expect(range.schemaName() == null);
    try testing.expect(range.catalogName() == null);
    try testing.expectEqualStrings("pguana_lock_target", range.qualifiedName().?.objectName());

    const resolved = (try range.resolve(.access_share, .raise)).?;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const expected = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pguana_lock_target'::regclass::oid",
        .{},
    )).?;
    try testing.expectEqual(expected.value, resolved.value);
    const locked = (try conn.queryOne(
        bool,
        "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE pid = pg_backend_pid() " ++
            "AND relation = $1::oid AND mode = 'AccessShareLock' AND granted)",
        .{try pguana.param(.oid, resolved.value)},
    )).?;
    try testing.expect(locked);

    const missing: pguana.QualifiedName = .{ .unqualified = "pguana_missing_relation" };
    const missing_range: pguana.RangeVar = try .fromName(missing);
    try testing.expect((try missing_range.resolve(.access_share, .return_null)) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.guard.isPoisoned());
}

fn testFixed() !void {
    const buf = try pguana.allocator.alloc(u8, 4096);
    defer pguana.allocator.free(buf);
    var fixed: std.heap.FixedBufferAllocator = .init(buf);
    const scratch = fixed.allocator();
    const bytes = try scratch.dupe(u8, "example");
    try testing.expectEqualStrings("example", buf[0..bytes.len]);
    try testing.expectError(error.OutOfMemory, scratch.alloc(u8, buf.len));
    fixed.reset();
    try testing.expect((try scratch.alloc(u8, buf.len)).ptr == buf.ptr);
}

fn testArena() !void {
    var arena: std.heap.ArenaAllocator = .init(pguana.allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const first = try gpa.dupe(u8, "first");
    const second = try gpa.alloc(u8, 65536);
    @memset(second, 0);
    try testing.expectEqualStrings("first", first);
    try testing.expect(arena.reset(.free_all));
    try testing.expectEqualStrings("second", try gpa.dupe(u8, "second"));
}

fn testMemoryContext() !void {
    const Context = pguana.MemoryContext;
    const caller: Context = .current();
    const parent: Context = try .init("pguana parent", .{});
    defer parent.deinit();
    const child: Context = try .init("pguana child", .{ .parent = parent });
    defer child.deinit();
    // Ask Postgres directly so the test does not depend on pguana's tracker.
    const c = pguana.c;
    try testing.expect(c.MemoryContextGetParent(parent.raw) == caller.raw);
    try testing.expect(c.MemoryContextGetParent(child.raw) == parent.raw);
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
        try testing.expect(c.GetMemoryChunkContext(buf.ptr) == parent.raw);
        try testing.expect(c.GetMemoryChunkContext(temp.ptr) == child.raw);
        child.reset();
    }
    try testing.expect(Context.current().raw == caller.raw);
    const bytes = try child.allocator().alloc(u8, 8);
    child.allocator().free(bytes);
}

fn testListTag() !void {
    const statements = try pguana.parse.raw("SELECT 1");
    _ = try pguana.List(pguana.UpdateStmt).init(statements.raw);
}

const Chain = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.fmgr_hook_type)).@"fn".param_types;
    var starts: usize = 0;
    var ends: usize = 0;
    var previous_ends: usize = 0;

    fn previous(event: params[0].?, _: params[1].?, slot: params[2].?) callconv(.c) void {
        if (event == c.FHET_START) slot[0] = 123;
        if (event == c.FHET_END and slot[0] == 123) previous_ends += 1;
    }

    fn needs(_: pguana.Oid) bool {
        return true;
    }

    fn observe(args: *const pguana.FunctionHookArgs) void {
        switch (args.event) {
            .start => {
                const counter = args.getOrInit(usize, 0) catch |e| pguana.rethrow(e);
                counter.* += 1;
                starts += 1;
            },
            .end => if (args.state(usize)) |count| {
                ends += count.*;
            },
            else => {},
        }
    }
};

fn testHookChain() !void {
    const c = pguana.c;
    const old = c.fmgr_hook;
    defer c.fmgr_hook = old;
    c.fmgr_hook = Chain.previous;
    Chain.starts = 0;
    Chain.ends = 0;
    Chain.previous_ends = 0;
    pguana.hooks.fmgr.set(.{ .needs = Chain.needs, .hook = Chain.observe });
    defer pguana.hooks.fmgr.remove();
    const context: pguana.MemoryContext = try .init("hook chain", .{});
    defer context.deinit();
    var info = mem.zeroes(c.FmgrInfo);
    info.fn_mcxt = context.raw;
    var private: c.Datum = 0;
    for (0..2) |_| {
        for (0..2) |_| {
            // ziglint-ignore-start: Z035 -- set() replaces c.fmgr_hook; `old` is only for restore
            c.fmgr_hook.?(c.FHET_START, &info, &private);
            c.fmgr_hook.?(c.FHET_END, &info, &private);
            // ziglint-ignore-end
        }
        context.reset();
    }
    try testing.expectEqual(4, Chain.starts);
    try testing.expectEqual(4, Chain.previous_ends);
    // Each context lifetime sees counters 1 then 2, at the same slot address.
    try testing.expectEqual(6, Chain.ends);
}

fn hookTarget(fail: bool) !i32 {
    if (fail) {
        return pguana.raise(.division_by_zero, "hook target failed", .{
            .detail = "hook target detail",
            .hint = "hook target hint",
        });
    }
    return 7;
}

const HookTrace = struct {
    const Entry = enum {
        previous_start,
        previous_end,
        previous_abort,
        handler_start,
        handler_end,
        handler_abort,
    };
    const capacity = 64;
    var entries: [capacity]Entry = undefined;
    var len: usize = 0;

    fn clear() void {
        len = 0;
    }

    fn push(entry: Entry) void {
        if (len < capacity) {
            entries[len] = entry;
            len += 1;
        }
    }

    fn expect(expected: []const Entry) !void {
        try testing.expectEqualSlices(Entry, expected, entries[0..len]);
    }
};

const PreviousHook = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.fmgr_hook_type)).@"fn".param_types;

    var fail_on: ?pguana.FunctionEvent = null;
    var slot_intact = true;

    fn reset() void {
        fail_on = null;
        slot_intact = true;
    }

    fn hook(event: params[0].?, _: params[1].?, slot: params[2].?) callconv(.c) void {
        const mapped: pguana.FunctionEvent = @fromBackingInt(event);
        switch (mapped) {
            .start => {
                slot[0] = 123;
                HookTrace.push(.previous_start);
            },
            .end => {
                if (slot[0] != 123) slot_intact = false;
                HookTrace.push(.previous_end);
            },
            .abort => {
                if (slot[0] != 123) slot_intact = false;
                HookTrace.push(.previous_abort);
            },
            else => {},
        }
        if (fail_on) |target| {
            if (mapped == target) {
                fail_on = null;
                pguana.fail(.division_by_zero, "previous hook failed", .{
                    .detail = "previous detail",
                    .hint = "previous hint",
                });
            }
        }
    }
};

const ObservedHook = struct {
    const State = struct {
        starts: u32 = 0,
    };

    var fail_on: ?pguana.FunctionEvent = null;
    var watched_oid: pguana.Oid = .invalid;

    fn reset() void {
        fail_on = null;
        watched_oid = .invalid;
    }

    fn matches(oid: pguana.Oid) bool {
        return watched_oid.isValid() and oid.value == watched_oid.value;
    }

    fn needs(oid: pguana.Oid) bool {
        return matches(oid);
    }

    fn hook(args: *const pguana.FunctionHookArgs) void {
        if (!matches(args.oid)) return;
        switch (args.event) {
            .start => {
                const state = args.getOrInit(State, .{}) catch |e| pguana.rethrow(e);
                state.starts += 1;
                HookTrace.push(.handler_start);
            },
            .end => {
                _ = args.state(State);
                HookTrace.push(.handler_end);
            },
            .abort => {
                _ = args.state(State);
                HookTrace.push(.handler_abort);
            },
            else => {},
        }
        if (fail_on) |target| {
            if (args.event == target) {
                fail_on = null;
                pguana.fail(.raise_exception, "handler rejected", .{
                    .detail = "handler detail",
                    .hint = "handler hint",
                });
            }
        }
    }
};

const ManualHook = struct {
    info: pguana.c.FmgrInfo,
    slot: pguana.c.Datum,
    context: pguana.MemoryContext,
    old_hook: @TypeOf(pguana.c.fmgr_hook),

    fn init(order: ?pguana.FunctionHookOrder) !ManualHook {
        const context: pguana.MemoryContext = try .init("fmgr order", .{});
        HookTrace.clear();
        PreviousHook.reset();
        ObservedHook.reset();
        ObservedHook.watched_oid = .{ .value = 42 };
        const old_hook = pguana.c.fmgr_hook;
        pguana.c.fmgr_hook = PreviousHook.hook;
        if (order) |value| {
            pguana.hooks.fmgr.set(.{
                .needs = ObservedHook.needs,
                .hook = ObservedHook.hook,
                .order = value,
            });
        } else {
            pguana.hooks.fmgr.set(.{
                .needs = ObservedHook.needs,
                .hook = ObservedHook.hook,
            });
        }
        var self: ManualHook = .{
            .info = mem.zeroes(pguana.c.FmgrInfo),
            .slot = 0,
            .context = context,
            .old_hook = old_hook,
        };
        self.info.fn_oid = 42;
        self.info.fn_mcxt = context.raw;
        return self;
    }

    fn deinit(self: *ManualHook) void {
        pguana.hooks.fmgr.remove();
        pguana.c.fmgr_hook = self.old_hook;
        self.context.deinit();
        self.* = undefined;
    }

    fn emit(self: *ManualHook, event: pguana.FunctionEvent) void {
        pguana.c.fmgr_hook.?(@backingInt(event), &self.info, &self.slot);
    }
};

const ManualEvent = struct {
    fixture: *ManualHook,
    event: pguana.FunctionEvent,

    pub fn call(self: ManualEvent) pguana.Error!void {
        pguana.c.fmgr_hook.?(@backingInt(self.event), &self.fixture.info, &self.fixture.slot);
    }
};

const RunHookTarget = struct {
    fail: bool,
    value: *?i32,

    pub fn call(self: RunHookTarget) pguana.Error!void {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        self.value.* = try conn.queryOne(i32, "SELECT hook_target($1)", .{self.fail});
    }
};

fn testHookInnerOrder() !void {
    var fixture: ManualHook = try .init(null);
    defer fixture.deinit();

    fixture.emit(.start);
    fixture.emit(.end);
    fixture.emit(.start);
    fixture.emit(.abort);
    try HookTrace.expect(&.{
        .previous_start,
        .handler_start,
        .handler_end,
        .previous_end,
        .previous_start,
        .handler_start,
        .handler_abort,
        .previous_abort,
    });
    try testing.expectEqual(@as(pguana.c.Datum, 123), fixture.slot);
    try testing.expect(PreviousHook.slot_intact);
}

fn testHookOuterOrder() !void {
    var fixture: ManualHook = try .init(.outer);
    defer fixture.deinit();
    var inner_slot: pguana.c.Datum = 0;

    fixture.emit(.start);
    pguana.c.fmgr_hook.?(@backingInt(pguana.FunctionEvent.start), &fixture.info, &inner_slot);
    pguana.c.fmgr_hook.?(@backingInt(pguana.FunctionEvent.end), &fixture.info, &inner_slot);
    fixture.emit(.end);
    fixture.emit(.start);
    fixture.emit(.abort);
    try HookTrace.expect(&.{
        .handler_start,
        .previous_start,
        .handler_start,
        .previous_start,
        .previous_end,
        .handler_end,
        .previous_end,
        .handler_end,
        .handler_start,
        .previous_start,
        .previous_abort,
        .handler_abort,
    });
    try testing.expectEqual(@as(pguana.c.Datum, 123), fixture.slot);
    try testing.expectEqual(@as(pguana.c.Datum, 123), inner_slot);
    try testing.expect(PreviousHook.slot_intact);
}

fn testHookOuterPreviousErrors() !void {
    var fixture: ManualHook = try .init(.outer);
    defer fixture.deinit();
    PreviousHook.fail_on = .start;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(ManualEvent{ .fixture = &fixture, .event = .start }),
    );
    var report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expectEqualStrings("previous hook failed", report.message);
    try testing.expectEqualStrings("previous detail", report.detail);
    try testing.expectEqualStrings("previous hint", report.hint);
    pguana.clearError();
    try HookTrace.expect(&.{ .handler_start, .previous_start, .handler_abort });
    try testing.expect(PreviousHook.slot_intact);

    HookTrace.clear();
    fixture.emit(.end);
    try HookTrace.expect(&.{.previous_end});

    HookTrace.clear();
    fixture.emit(.start);
    PreviousHook.fail_on = .end;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(ManualEvent{ .fixture = &fixture, .event = .end }),
    );
    report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expectEqualStrings("previous hook failed", report.message);
    try testing.expectEqualStrings("previous detail", report.detail);
    try testing.expectEqualStrings("previous hint", report.hint);
    pguana.clearError();
    try HookTrace.expect(&.{
        .handler_start,
        .previous_start,
        .previous_end,
        .handler_abort,
    });
    try testing.expect(PreviousHook.slot_intact);

    HookTrace.clear();
    fixture.emit(.end);
    try HookTrace.expect(&.{.previous_end});
}

fn testHookInnerPreviousErrors() !void {
    var fixture: ManualHook = try .init(null);
    defer fixture.deinit();
    PreviousHook.fail_on = .start;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(ManualEvent{ .fixture = &fixture, .event = .start }),
    );
    pguana.clearError();
    try HookTrace.expect(&.{.previous_start});

    fixture.emit(.start);
    PreviousHook.fail_on = .end;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(ManualEvent{ .fixture = &fixture, .event = .end }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expectEqualStrings("previous hook failed", report.message);
    pguana.clearError();
    try HookTrace.expect(&.{
        .previous_start,
        .previous_start,
        .handler_start,
        .handler_end,
        .previous_end,
    });
}

fn testHookAbort() !void {
    const oid = blk: {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        break :blk (try conn.queryOne(
            pguana.Oid,
            "SELECT 'hook_target(boolean)'::regprocedure::oid",
            .{},
        )).?;
    };
    const old = pguana.c.fmgr_hook;
    defer pguana.c.fmgr_hook = old;
    HookTrace.clear();
    PreviousHook.reset();
    ObservedHook.reset();
    ObservedHook.watched_oid = oid;
    pguana.c.fmgr_hook = PreviousHook.hook;
    pguana.hooks.fmgr.set(.{
        .needs = ObservedHook.needs,
        .hook = ObservedHook.hook,
        .order = .outer,
    });
    defer pguana.hooks.fmgr.remove();

    var value: ?i32 = null;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(RunHookTarget{ .fail = true, .value = &value }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expectEqualStrings("hook target failed", report.message);
    try testing.expectEqualStrings("hook target detail", report.detail);
    try testing.expectEqualStrings("hook target hint", report.hint);
    pguana.clearError();
    try HookTrace.expect(&.{
        .handler_start,
        .previous_start,
        .previous_abort,
        .handler_abort,
    });
    try testing.expect(PreviousHook.slot_intact);

    HookTrace.clear();
    try pguana.subtransaction(RunHookTarget{ .fail = false, .value = &value });
    try testing.expectEqual(@as(?i32, 7), value);
    try HookTrace.expect(&.{
        .handler_start,
        .previous_start,
        .previous_end,
        .handler_end,
    });
    try testing.expect(PreviousHook.slot_intact);
}

const ExecutorPrevious = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.ExecutorCheckPerms_hook_type)).@"fn".param_types;

    var calls: u32 = 0;
    var allow = true;
    var report = true;
    var lists_are_null = false;

    fn check(
        range_table: params[0].?,
        permission_infos: params[1].?,
        ereport_on_violation: params[2].?,
    ) callconv(.c) bool {
        calls += 1;
        report = ereport_on_violation;
        lists_are_null = range_table == null and permission_infos == null;
        return allow;
    }
};

const ExecutorHandler = struct {
    var calls: u32 = 0;

    fn check(_: *const pguana.ExecutorCheckPermsArgs) pguana.Error!pguana.PermissionDecision {
        calls += 1;
        return .allow;
    }
};

var saved_executor_hook: @TypeOf(pguana.c.ExecutorCheckPerms_hook) = null;

fn testExecutorChain() !void {
    const c = pguana.c;
    saved_executor_hook = c.ExecutorCheckPerms_hook;
    defer c.ExecutorCheckPerms_hook = saved_executor_hook;
    ExecutorPrevious.calls = 0;
    ExecutorPrevious.allow = true;
    ExecutorPrevious.report = true;
    ExecutorPrevious.lists_are_null = false;
    ExecutorHandler.calls = 0;
    c.ExecutorCheckPerms_hook = ExecutorPrevious.check;
    pguana.hooks.executor_check_perms.set(ExecutorHandler.check);
    defer pguana.hooks.executor_check_perms.remove();

    try testing.expect(try pguana.guard.call(c.ExecCheckPermissions, .{ null, null, false }));
    try testing.expectEqual(@as(u32, 1), ExecutorPrevious.calls);
    try testing.expect(!ExecutorPrevious.report);
    try testing.expect(ExecutorPrevious.lists_are_null);
    try testing.expectEqual(@as(u32, 1), ExecutorHandler.calls);

    ExecutorPrevious.allow = false;
    try testing.expect(!try pguana.guard.call(c.ExecCheckPermissions, .{ null, null, false }));
    try testing.expect(!try pguana.guard.call(c.ExecCheckPermissions, .{ null, null, true }));
    try testing.expectEqual(@as(u32, 3), ExecutorPrevious.calls);
    try testing.expectEqual(@as(u32, 1), ExecutorHandler.calls);

    ExecutorPrevious.allow = true;
    pguana.hooks.executor_check_perms.remove();
    try testing.expectEqual(ExecutorPrevious.check, c.ExecutorCheckPerms_hook);
    try testing.expect(try pguana.guard.call(c.ExecCheckPermissions, .{ null, null, false }));
    try testing.expectEqual(@as(u32, 4), ExecutorPrevious.calls);
    try testing.expectEqual(@as(u32, 1), ExecutorHandler.calls);
}

const ExecutorDeny = struct {
    var report = true;

    fn check(args: *const pguana.ExecutorCheckPermsArgs) pguana.Error!pguana.PermissionDecision {
        report = args.ereport_on_violation;
        return .deny;
    }
};

fn testExecutorDeny() !void {
    const c = pguana.c;
    const old = c.ExecutorCheckPerms_hook;
    defer c.ExecutorCheckPerms_hook = old;
    c.ExecutorCheckPerms_hook = null;
    pguana.hooks.executor_check_perms.set(ExecutorDeny.check);
    defer pguana.hooks.executor_check_perms.remove();

    try testing.expect(!try pguana.guard.call(c.ExecCheckPermissions, .{ null, null, false }));
    try testing.expect(!ExecutorDeny.report);
    try testing.expect(pguana.currentError().sqlstate == null);

    const DenyCall = struct {
        const Self = @This();

        pub fn call(_: Self) !void {
            _ = try pguana.guard.call(pguana.c.ExecCheckPermissions, .{ null, null, true });
        }
    };
    try testing.expectError(error.PgError, pguana.subtransaction(DenyCall{}));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .insufficient_privilege);
    try testing.expectEqualStrings("permission denied", report.message);
    pguana.clearError();
    try testing.expect(ExecutorDeny.report);
}

const ExecutorError = struct {
    var calls: u32 = 0;

    fn check(_: *const pguana.ExecutorCheckPermsArgs) pguana.Error!pguana.PermissionDecision {
        calls += 1;
        return pguana.raise(.invalid_parameter_value, "executor handler failed", .{
            .detail = "handler detail",
            .hint = "handler hint",
        });
    }
};

const ExecutorFailPrevious = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.ExecutorCheckPerms_hook_type)).@"fn".param_types;

    fn check(
        _: params[0].?,
        _: params[1].?,
        _: params[2].?,
    ) callconv(.c) bool {
        pguana.fail(.raise_exception, "previous executor hook failed", .{
            .detail = "previous detail",
        });
    }
};

fn testExecutorErrors() !void {
    const c = pguana.c;
    const old = c.ExecutorCheckPerms_hook;
    defer c.ExecutorCheckPerms_hook = old;
    c.ExecutorCheckPerms_hook = null;
    ExecutorError.calls = 0;
    pguana.hooks.executor_check_perms.set(ExecutorError.check);
    defer pguana.hooks.executor_check_perms.remove();

    const ErrorCall = struct {
        const Self = @This();

        pub fn call(_: Self) !void {
            _ = try pguana.guard.call(pguana.c.ExecCheckPermissions, .{ null, null, true });
        }
    };
    try testing.expectError(error.PgError, pguana.subtransaction(ErrorCall{}));
    var report = pguana.currentError();
    try testing.expect(report.sqlstate == .invalid_parameter_value);
    try testing.expectEqualStrings("executor handler failed", report.message);
    try testing.expectEqualStrings("handler detail", report.detail);
    try testing.expectEqualStrings("handler hint", report.hint);
    pguana.clearError();
    try testing.expectEqual(@as(u32, 1), ExecutorError.calls);

    pguana.hooks.executor_check_perms.remove();
    c.ExecutorCheckPerms_hook = ExecutorFailPrevious.check;
    pguana.hooks.executor_check_perms.set(ExecutorError.check);
    try testing.expectError(error.PgError, pguana.subtransaction(ErrorCall{}));
    report = pguana.currentError();
    try testing.expect(report.sqlstate == .raise_exception);
    try testing.expectEqualStrings("previous executor hook failed", report.message);
    try testing.expectEqualStrings("previous detail", report.detail);
    pguana.clearError();
    try testing.expectEqual(@as(u32, 1), ExecutorError.calls);
}

fn testSysCacheRead() !void {
    const oid = pguana.TypeOid.int4.toOid();
    const found = (try pguana.lookupSysCache(.type_oid, .{oid})) orelse
        return error.MissingTuple;
    var tuple = found;
    defer tuple.release();
    const name = try tuple.getByName(pguana.Name, "typname");
    try testing.expectEqualStrings("int4", name.bytes());
    const name_by_col = try tuple.get(pguana.Name, 1);
    try testing.expectEqualStrings("int4", name_by_col.bytes());
    const read_oid = try tuple.getByName(pguana.Oid, "oid");
    try testing.expectEqual(oid.value, read_oid.value);

    var conn = try pguana.spi.connect();
    defer conn.finish();
    const namespace = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pg_catalog'::regnamespace::oid",
        .{},
    )).?;
    const relation = (try pguana.lookupSysCache(.rel_name_nsp, .{ "pg_class", namespace })) orelse
        return error.MissingTuple;
    var rel_tuple = relation;
    defer rel_tuple.release();
    const rel_name = try rel_tuple.getByName(pguana.Name, "relname");
    try testing.expectEqualStrings("pg_class", rel_name.bytes());
    const rel_name_by_col = try rel_tuple.get(pguana.Name, 1);
    try testing.expectEqualStrings("pg_class", rel_name_by_col.bytes());
}

fn testSysCacheWrongType() !void {
    const oid = pguana.TypeOid.int4.toOid();
    const found = (try pguana.lookupSysCache(.type_oid, .{oid})) orelse
        return error.MissingTuple;
    var tuple = found;
    defer tuple.release();
    _ = try tuple.getByName(i64, "typname");
}

fn testCatalogScanUserRelation() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TABLE catalog_scan_user_item (value bigint)", .{});
    const relid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'catalog_scan_user_item'::regclass::oid",
        .{},
    )) orelse return error.MissingRelid;
    var rel: pguana.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.CatalogScan = try rel.catalogScan();
    defer scan.close();
}

fn testCatalogTupleWrongType() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const relid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pg_class'::regclass::oid",
        .{},
    )) orelse return error.MissingRelid;
    var rel: pguana.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.CatalogScan = try rel.catalogScan();
    defer scan.close();
    const tuple = (try scan.next()) orelse return error.MissingTuple;
    _ = try tuple.getByName(i64, "relname");
}

fn testCatalogTupleIndexing() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const relid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pg_class'::regclass::oid",
        .{},
    )).?;
    var rel: pguana.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.CatalogScan = try rel.catalogScan();
    defer scan.close();
    var seen: usize = 0;
    while (try scan.next()) |tuple| {
        try testing.expectEqualStrings("oid", tuple.columnName(0).?);
        try testing.expectEqualStrings("relname", tuple.columnName(1).?);
        const oid_by_col = try tuple.get(pguana.Oid, 0);
        const oid_by_name = try tuple.getByName(pguana.Oid, "oid");
        try testing.expectEqual(oid_by_col.value, oid_by_name.value);
        const name_by_name = try tuple.getByName(pguana.Name, "relname");
        const name_by_col = try tuple.get(pguana.Name, 1);
        try testing.expectEqualStrings(name_by_name.bytes(), name_by_col.bytes());
        seen += 1;
        if (seen == 5) break;
    }
    try testing.expect(seen > 0);
}

fn installingExtension() ?pguana.Oid {
    return pguana.currentExtensionOid();
}

fn testBackendSettings() !void {
    try pguana.checkForInterrupts();
    const directory = try pguana.guc.get([]const u8, "data_directory");
    try testing.expectEqualStrings(directory, pguana.dataDirectory().?);
    try testing.expect(pguana.inTransactionBlock());
    try testing.expectEqual(@as(i32, pguana.block_size), try pguana.guc.get(i32, "block_size"));
}

fn testWaitCancel() !void {
    pguana.c.QueryCancelPending = 1;
    pguana.c.InterruptPending = 1;
    pguana.bgworker.wait(0) catch {
        try testing.expect(pguana.guard.cancelPending());
        pguana.clearError();
        try testing.expectEqual(pguana.SqlState.query_canceled, pguana.currentError().sqlstate.?);
        // A later error during cleanup must not replace the original cancellation.
        return pguana.raise(.internal_error, "cleanup failed", .{});
    };
    return error.ExpectedCancel;
}

fn testInterrupt() !void {
    // Set the same flags as the query cancel signal handler, without a timer.
    pguana.c.QueryCancelPending = 1;
    pguana.c.InterruptPending = 1;
    pguana.checkForInterrupts() catch |e| {
        try testing.expect(pguana.guard.cancelPending());
        return e;
    };
    return error.ExpectedCancel;
}

const ExtraAligned = struct {
    marker: u64 align(64),
    initialized: bool = false,
    calls: u32 = 0,
};

fn fnExtraProbe(fcinfo: pguana.FnCall, input: i32) ![]const u8 {
    const state = try fcinfo.fnExtra(ExtraAligned, .{
        .marker = 0,
        .initialized = false,
        .calls = 0,
    });
    const context = try fcinfo.context();
    const alloc = try fcinfo.allocator();
    const scratch = try alloc.alloc(u8, 4);
    defer alloc.free(scratch);
    const slot = fcinfo.raw[0].flinfo[0].fn_extra orelse
        return pguana.raise(.internal_error, "fn_extra slot is empty", .{});
    const slot_bytes: [*]u8 = @ptrCast(slot);
    if (pguana.c.GetMemoryChunkContext(slot_bytes) != context.raw) {
        return pguana.raise(.internal_error, "fn_extra storage is outside fn_mcxt", .{});
    }
    if (pguana.c.GetMemoryChunkContext(scratch.ptr) != context.raw) {
        return pguana.raise(.internal_error, "fn_mcxt allocator is pinned", .{});
    }
    if (@intFromPtr(state) % @alignOf(ExtraAligned) != 0) {
        return pguana.raise(.internal_error, "fn_extra storage is misaligned", .{});
    }
    state.calls += 1;
    return pguana.allocator.print("{d}:{d}:{d}", .{
        input,
        state.calls,
        @intFromPtr(state) % @alignOf(ExtraAligned),
    });
}

fn fnExtraMismatch(fcinfo: pguana.FnCall) !i32 {
    const first = try fcinfo.fnExtra(u8, 0);
    first.* +|= 1;
    _ = try fcinfo.fnExtra(u128, 0);
    return 0;
}

fn fnExtraDirect(fcinfo: pguana.FnCall, input: i32) !i32 {
    const state = try fcinfo.fnExtra(ExtraAligned, .{
        .marker = 0,
        .initialized = false,
        .calls = 0,
    });
    state.calls += 1;
    return @as(i32, @intCast(state.calls)) + input;
}

const ExtraHighAlign = struct {
    bytes: [4]u64 align(64),
    calls: u32 = 0,
};

fn expectFnExtraTagMismatch(
    comptime First: type,
    first_initial: First,
    comptime Second: type,
    second_initial: Second,
) !void {
    var fcinfo: pguana.c.FunctionCallInfoBaseData =
        mem.zeroes(pguana.c.FunctionCallInfoBaseData);
    var flinfo: pguana.c.FmgrInfo = mem.zeroes(pguana.c.FmgrInfo);
    const context: pguana.MemoryContext = try .init("fn extra mismatch", .{});
    defer context.deinit();
    flinfo.fn_mcxt = context.raw;
    fcinfo.flinfo = &flinfo;
    const call: pguana.FnCall = .{ .raw = &fcinfo };
    const first = try call.fnExtra(First, first_initial);
    try testing.expect(@intFromPtr(first) % @alignOf(First) == 0);
    try testing.expectError(error.PgError, call.fnExtra(Second, second_initial));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .datatype_mismatch);
    try testing.expectEqualStrings(
        "function call extra slot holds a different type",
        report.message,
    );
    pguana.clearError();
}

fn testFnExtraTagChecks() !void {
    const high: ExtraHighAlign = .{ .bytes = .{ 0, 0, 0, 0 } };
    const vec: @Vector(4, u64) = @splat(0);
    try expectFnExtraTagMismatch(u8, 0, u128, 0);
    try expectFnExtraTagMismatch(u128, 0, u8, 0);
    try expectFnExtraTagMismatch(u8, 0, @Vector(4, u64), vec);
    try expectFnExtraTagMismatch(@Vector(4, u64), vec, u8, 0);
    try expectFnExtraTagMismatch(u8, 0, ExtraHighAlign, high);
    try expectFnExtraTagMismatch(ExtraHighAlign, high, u8, 0);
}

fn testFnExtraState() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT fn_extra_probe(x) FROM (VALUES (1), (1), (2)) AS v(x)",
        .{},
    );
    const expected = [_][]const u8{ "1:1:0", "1:2:0", "2:3:0" };
    var index: usize = 0;
    while (rows.next()) : (index += 1) {
        try testing.expect(index < expected.len);
        try testing.expectEqualStrings(expected[index], try rows.row().get([]const u8, 0));
    }
    try testing.expectEqual(expected.len, index);
    const pair = (try conn.queryOne(
        []const u8,
        "SELECT fn_extra_probe(7) || ',' || fn_extra_probe(8)",
        .{},
    )).?;
    try testing.expectEqualStrings("7:1:0,8:1:0", pair);
}

fn testFnExtraMismatch() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne(i32, "SELECT fn_extra_mismatch()", .{});
}

fn testFnExtraNoCallSite() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'fn_extra_direct(integer)'::regprocedure::oid",
        .{},
    )).?;
    var info: pguana.c.FmgrInfo = mem.zeroes(pguana.c.FmgrInfo);
    try pguana.guard.call(pguana.c.fmgr_info, .{ oid.value, &info });
    const Direct = struct {
        const Self = @This();

        addr: pguana.c.PGFunction,

        pub fn call(self: Self) !void {
            _ = try pguana.guard.call(pguana.c.DirectFunctionCall1Coll, .{
                self.addr,
                @as(pguana.c.Oid, 0),
                pguana.c.Int32GetDatum(0),
            });
        }
    };
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(Direct{ .addr = info.fn_addr }),
    );
    var report = pguana.currentError();
    try testing.expect(report.sqlstate == .feature_not_supported);
    try testing.expectEqualStrings(
        "per-call-site state is not available in a direct function call",
        report.message,
    );
    pguana.clearError();

    info.fn_mcxt = null;
    const Call = struct {
        const Self = @This();

        info: *pguana.c.FmgrInfo,

        pub fn call(self: Self) !void {
            _ = try pguana.guard.call(pguana.c.FunctionCall1Coll, .{
                self.info,
                @as(pguana.c.Oid, 0),
                pguana.c.Int32GetDatum(0),
            });
        }
    };
    try testing.expectError(error.PgError, pguana.subtransaction(Call{ .info = &info }));
    report = pguana.currentError();
    try testing.expect(report.sqlstate == .internal_error);
    try testing.expectEqualStrings(
        "function call has no call-site memory context",
        report.message,
    );
    pguana.clearError();
}

fn testInstallation() !void {
    try testing.expect(pguana.inTransaction());
    try testing.expect(pguana.currentExtensionOid() == null);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const matches = try conn.queryOne(
        bool,
        "SELECT installed = oid FROM install_record, pg_catalog.pg_extension " ++
            "WHERE extname = 'pguana_backend'",
        .{},
    );
    try testing.expect(matches.?);
    // Mark the command ID as used so the counter must advance.
    const before = pguana.c.GetCurrentCommandId(true);
    try pguana.advanceCommandCounter();
    try testing.expectEqual(before + 1, pguana.c.GetCurrentCommandId(false));
}

fn testDiscardPlans() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var stmt = try conn.prepare("SELECT 42::int", .{});
    defer stmt.free();
    // Unsaved SPI plans are not part of the backend's saved plan list.
    const status = try pguana.guard.call(pguana.c.SPI_keepplan, .{stmt.plan});
    try testing.expectEqual(0, status);
    try testing.expect(pguana.c.SPI_plan_is_valid(stmt.plan));
    try pguana.discardPlans();
    try testing.expect(!pguana.c.SPI_plan_is_valid(stmt.plan));
    try testing.expectEqual(42, (try stmt.queryOne(i32, .{})).?);
    try testing.expect(pguana.c.SPI_plan_is_valid(stmt.plan));
}

var saved_executor_run_hook: @TypeOf(pguana.c.ExecutorRun_hook) = null;
var saved_object_access_hook: @TypeOf(pguana.c.object_access_hook) = null;
var installed_executor_run_hook: @TypeOf(pguana.c.ExecutorRun_hook) = null;
var installed_object_access_hook: @TypeOf(pguana.c.object_access_hook) = null;

const ObjectAccessPrevious = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.object_access_hook_type)).@"fn".param_types;

    var calls: u32 = 0;
    var deny = false;
    var fail_next = false;

    fn hook(
        _: params[0].?,
        _: params[1].?,
        _: params[2].?,
        _: params[3].?,
        arg: params[4].?,
    ) callconv(.c) void {
        calls += 1;
        if (fail_next) {
            fail_next = false;
            pguana.fail(.raise_exception, "previous object access hook failed", .{
                .detail = "previous object access detail",
                .hint = "previous object access hint",
            });
        }
        if (!deny) return;
        const payload: *c.ObjectAccessNamespaceSearch =
            @ptrCast(@alignCast(arg orelse return));
        payload.result = false;
    }

    fn later(
        _: params[0].?,
        _: params[1].?,
        _: params[2].?,
        _: params[3].?,
        _: params[4].?,
    ) callconv(.c) void {}
};

const ObjectAccessHandler = struct {
    var calls: u32 = 0;
    var saw_denial = false;

    fn handle(args: *const pguana.ObjectAccessArgs) anyerror!void {
        calls += 1;
        try args.next();
        if (args.namespaceSearch()) |search| {
            saw_denial = !search.result();
            search.deny();
        }
    }
};

fn testObjectAccessChain() !void {
    const c = pguana.c;
    saved_object_access_hook = c.object_access_hook;
    defer c.object_access_hook = saved_object_access_hook;
    ObjectAccessPrevious.calls = 0;
    ObjectAccessPrevious.deny = true;
    ObjectAccessHandler.calls = 0;
    ObjectAccessHandler.saw_denial = false;
    c.object_access_hook = ObjectAccessPrevious.hook;
    pguana.hooks.object_access.set(ObjectAccessHandler.handle);
    defer pguana.hooks.object_access.remove();

    const allowed = try pguana.guard.call(
        c.RunNamespaceSearchHook,
        .{ c.NamespaceRelationId, false },
    );
    try testing.expect(!allowed);
    try testing.expectEqual(@as(u32, 1), ObjectAccessPrevious.calls);
    try testing.expectEqual(@as(u32, 1), ObjectAccessHandler.calls);
    try testing.expect(ObjectAccessHandler.saw_denial);
}

const ExecutorRunHooks = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.ExecutorRun_hook_type)).@"fn".param_types;

    fn first(
        _: params[0].?,
        _: params[1].?,
        _: params[2].?,
    ) callconv(.c) void {}

    fn later(
        _: params[0].?,
        _: params[1].?,
        _: params[2].?,
    ) callconv(.c) void {}

    fn handle(args: *const pguana.ExecutorRunArgs) anyerror!void {
        return args.next();
    }
};

fn testExecutorRunRemoveLater() !void {
    const c = pguana.c;
    saved_executor_run_hook = c.ExecutorRun_hook;
    defer c.ExecutorRun_hook = saved_executor_run_hook;
    c.ExecutorRun_hook = ExecutorRunHooks.first;
    pguana.hooks.executor_run.set(ExecutorRunHooks.handle);
    installed_executor_run_hook = c.ExecutorRun_hook;
    c.ExecutorRun_hook = ExecutorRunHooks.later;
    pguana.hooks.executor_run.remove();
    try testing.expectEqual(ExecutorRunHooks.later, c.ExecutorRun_hook);

    c.ExecutorRun_hook = installed_executor_run_hook;
    pguana.hooks.executor_run.remove();
    try testing.expectEqual(ExecutorRunHooks.first, c.ExecutorRun_hook);
}

fn testObjectAccessRemoveLater() !void {
    const c = pguana.c;
    saved_object_access_hook = c.object_access_hook;
    defer c.object_access_hook = saved_object_access_hook;
    c.object_access_hook = ObjectAccessPrevious.hook;
    pguana.hooks.object_access.set(ObjectAccessHandler.handle);
    installed_object_access_hook = c.object_access_hook;
    c.object_access_hook = ObjectAccessPrevious.later;
    pguana.hooks.object_access.remove();
    try testing.expectEqual(ObjectAccessPrevious.later, c.object_access_hook);

    c.object_access_hook = installed_object_access_hook;
    ObjectAccessPrevious.deny = false;
    ObjectAccessPrevious.calls = 0;
    const allowed = try pguana.guard.call(
        c.RunNamespaceSearchHook,
        .{ c.NamespaceRelationId, false },
    );
    try testing.expect(allowed);
    try testing.expectEqual(@as(u32, 1), ObjectAccessPrevious.calls);
    pguana.hooks.object_access.remove();
    try testing.expectEqual(ObjectAccessPrevious.hook, c.object_access_hook);
}

const ObjectAccessSearch = struct {
    pub fn call(_: ObjectAccessSearch) !void {
        _ = try pguana.guard.call(pguana.c.RunNamespaceSearchHook, .{
            pguana.c.NamespaceRelationId,
            false,
        });
    }
};

const HookFixture = struct {
    const Mode = enum { guarded, unchecked, rethrow, returned, oom, swallow };
    var mode: Mode = .guarded;
    var cleaned: u32 = 0;

    fn handle(args: *const pguana.ObjectAccessArgs) !void {
        defer cleaned += 1;
        switch (mode) {
            .guarded => try args.next(),
            .unchecked => args.nextUnchecked(),
            .rethrow => pguana.fail(.raise_exception, "handler rethrow failed", .{}),
            .returned => return error.HookRejected,
            .oom => return error.OutOfMemory,
            // Even a handler that discards the error cannot clear poison.
            .swallow => args.next() catch pguana.clearError(),
        }
    }

    fn expectFailure(
        how: Mode,
        state: pguana.SqlState,
        message: []const u8,
        cleanup_count: u32,
    ) !void {
        mode = how;
        defer mode = .guarded;
        cleaned = 0;
        try testing.expectError(error.PgError, pguana.subtransaction(ObjectAccessSearch{}));
        try testing.expectEqualStrings(message, pguana.currentError().message);
        try testing.expect(pguana.consumeError(error.PgError, state));
        try testing.expectEqual(cleanup_count, cleaned);

        mode = .guarded;
        try (ObjectAccessSearch{}).call();
        try testing.expectEqual(cleanup_count + 1, cleaned);
    }
};

fn testObjectAccessForwardError() !void {
    const c = pguana.c;
    const old = c.object_access_hook;
    defer c.object_access_hook = old;
    c.object_access_hook = ObjectAccessPrevious.hook;
    ObjectAccessPrevious.deny = false;
    ObjectAccessPrevious.fail_next = true;
    HookFixture.cleaned = 0;
    pguana.hooks.object_access.set(HookFixture.handle);
    defer pguana.hooks.object_access.remove();

    try testing.expectError(error.PgError, pguana.subtransaction(ObjectAccessSearch{}));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .raise_exception);
    try testing.expectEqualStrings("previous object access hook failed", report.message);
    try testing.expectEqualStrings("previous object access detail", report.detail);
    try testing.expectEqualStrings("previous object access hint", report.hint);
    pguana.clearError();
    try testing.expectEqual(@as(u32, 1), HookFixture.cleaned);

    const allowed = try pguana.guard.call(c.RunNamespaceSearchHook, .{
        c.NamespaceRelationId,
        false,
    });
    try testing.expect(allowed);
    try testing.expectEqual(@as(u32, 2), HookFixture.cleaned);

    var conn = try pguana.spi.connect();
    defer conn.finish();
    try testing.expectEqual(@as(?i32, 1), try conn.queryOne(i32, "SELECT 1", .{}));
}

fn testHookForwardingModes() !void {
    const c = pguana.c;
    const old = c.object_access_hook;
    defer c.object_access_hook = old;
    c.object_access_hook = ObjectAccessPrevious.hook;
    ObjectAccessPrevious.deny = false;
    pguana.hooks.object_access.set(HookFixture.handle);
    defer pguana.hooks.object_access.remove();

    ObjectAccessPrevious.fail_next = true;
    try HookFixture.expectFailure(
        .unchecked,
        .raise_exception,
        "previous object access hook failed",
        0,
    );
    ObjectAccessPrevious.fail_next = true;
    try HookFixture.expectFailure(
        .swallow,
        .raise_exception,
        "previous object access hook failed",
        1,
    );
    try HookFixture.expectFailure(.rethrow, .raise_exception, "handler rethrow failed", 0);
    try HookFixture.expectFailure(
        .returned,
        .internal_error,
        "unhandled Zig error: HookRejected",
        1,
    );
    try HookFixture.expectFailure(.oom, .out_of_memory, "out of memory", 1);
}

fn testFnExtraContextReset() !void {
    const ExtraState = struct {
        marker: u32 = 0,
    };
    const c = pguana.c;
    const context: pguana.MemoryContext = try .init("fn extra reset", .{});
    defer context.deinit();

    {
        var fcinfo: c.FunctionCallInfoBaseData = mem.zeroes(c.FunctionCallInfoBaseData);
        var flinfo: c.FmgrInfo = mem.zeroes(c.FmgrInfo);
        flinfo.fn_mcxt = context.raw;
        fcinfo.flinfo = &flinfo;
        const call: pguana.FnCall = .{ .raw = &fcinfo };
        const first = try call.fnExtra(ExtraState, .{ .marker = 5 });
        first.marker = 9;
    }
    context.reset();

    // A context reset invalidates the old FmgrInfo and its fn_extra slot.
    var fcinfo: c.FunctionCallInfoBaseData = mem.zeroes(c.FunctionCallInfoBaseData);
    var flinfo: c.FmgrInfo = mem.zeroes(c.FmgrInfo);
    flinfo.fn_mcxt = context.raw;
    fcinfo.flinfo = &flinfo;
    const fresh: pguana.FnCall = .{ .raw = &fcinfo };
    const second = try fresh.fnExtra(ExtraState, .{ .marker = 1 });
    try testing.expectEqual(@as(u32, 1), second.marker);
    const slot = flinfo.fn_extra orelse return error.MissingExtraSlot;
    try testing.expect(c.GetMemoryChunkContext(slot) == context.raw);
    second.marker = 7;
    const third = try fresh.fnExtra(ExtraState, .{ .marker = 1 });
    try testing.expectEqual(second, third);
    try testing.expectEqual(@as(u32, 7), third.marker);
}

var wal_desc_restored = false;
var wal_desc_context_ok = false;

fn failingRmgrDesc(_: *pguana.c.StringInfoData, _: *pguana.c.XLogReaderState) callconv(.c) void {
    // Raise a real PostgreSQL ERROR from inside the WAL describer.
    _ = pguana.parse.raw("not sql") catch |e| pguana.rethrow(e);
}

const WalDescriptionFailure = struct {
    record: pguana.wal.Record,

    pub fn call(self: WalDescriptionFailure) pguana.Error!void {
        const caller: pguana.MemoryContext = .current();
        _ = self.record.description() catch |e| {
            wal_desc_restored = pguana.MemoryContext.current().raw == caller.raw;
            if (wal_desc_restored) {
                const bytes = try pguana.allocator.alloc(u8, 8);
                defer pguana.allocator.free(bytes);
                wal_desc_context_ok = pguana.c.GetMemoryChunkContext(bytes.ptr) == caller.raw;
            }
            return e;
        };
        return pguana.raise(.internal_error, "WAL description unexpectedly succeeded", .{});
    }
};

fn testWalDescriptionError() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const start = pguana.wal.currentLsn();
    _ = try conn.exec("INSERT INTO pguana_lock_target VALUES (1)", .{});
    _ = try conn.queryOne(pguana.Lsn, "SELECT pg_switch_wal()", .{});

    var reader: pguana.wal.Reader = try .init(.{ .start_lsn = start });
    defer reader.deinit();
    var target: ?pguana.wal.Record = null;
    while (try reader.next()) |record| {
        if (record.rmgrName()) |name| {
            if (mem.eql(u8, name, "Heap")) {
                if (record.recordType()) |kind| {
                    if (mem.startsWith(u8, kind, "INSERT")) {
                        target = record;
                        break;
                    }
                }
            }
        }
    }
    const record = target orelse return error.MissingWalInsert;

    const index: usize = record.rmid;
    const original = pguana.c.RmgrTable[index].rm_desc;
    // RmgrTable is mutable per-backend state; restore the describer on every path.
    pguana.c.RmgrTable[index].rm_desc = @ptrCast(&failingRmgrDesc);
    defer pguana.c.RmgrTable[index].rm_desc = original;

    wal_desc_restored = false;
    wal_desc_context_ok = false;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(WalDescriptionFailure{ .record = record }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .syntax_error);
    try testing.expect(mem.find(u8, report.message, "syntax error") != null);
    try testing.expect(pguana.consumeError(error.PgError, .syntax_error));
    try testing.expect(wal_desc_restored);
    try testing.expect(wal_desc_context_ok);

    pguana.c.RmgrTable[index].rm_desc = original;
    const before: pguana.MemoryContext = .current();
    const description = try record.description();
    try testing.expect(description.len > 0);
    const description_ptr: *anyopaque = @ptrCast(@constCast(description.ptr));
    try testing.expect(pguana.c.GetMemoryChunkContext(description_ptr) == before.raw);
    const alive = (try conn.execRowsOne(i32, "SELECT 1", .{})) orelse 0;
    try testing.expectEqual(@as(i32, 1), alive);
}

const NoopSubtransaction = struct {
    pub fn call(_: NoopSubtransaction) !void {}
};

fn testRowsAcrossSubtransaction() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT 'one'::text UNION ALL SELECT 'two'::text",
        .{},
    );
    try testing.expect(rows.next());
    const borrowed = try rows.row().borrow([]const u8, 0);
    const copied = try rows.row().get([]const u8, 0);
    try pguana.subtransaction(NoopSubtransaction{});
    try testing.expect(rows.next());
    try testing.expectEqualStrings("two", try rows.row().get([]const u8, 0));
    try testing.expectEqualStrings("one", borrowed);
    try testing.expectEqualStrings("one", copied);
    try testing.expect(!rows.next());
}

const FailingRollback = struct {
    pub fn call(_: FailingRollback) pguana.Error!void {
        return pguana.raise(.raise_exception, "rows rollback", .{});
    }
};

fn testRowsAfterRollback() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT 'one'::text UNION ALL SELECT 'two'::text",
        .{},
    );
    try testing.expect(rows.next());
    const first = try rows.row().get([]const u8, 0);
    try testing.expectError(error.PgError, pguana.subtransaction(FailingRollback{}));
    try testing.expect(pguana.consumeError(error.PgError, .raise_exception));
    try testing.expect(rows.next());
    try testing.expectEqualStrings("two", try rows.row().get([]const u8, 0));
    try testing.expectEqualStrings("one", first);
    try testing.expect(!rows.next());
}
