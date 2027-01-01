//! Internal backend checks for pguana. These tests may use `pguana.c` to
//! cross-check the safe wrappers against PostgreSQL directly.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{ .installing_extension = pguana.function(installingExtension, .{}) },
    .sql = .{pguana.sql(
        "CREATE TABLE install_record AS SELECT installing_extension() AS installed;",
        .{ .name = "install_record" },
    )},
});

pub const tests = pguana.tests(.{
    .setup_sql = "CREATE TABLE pguana_lock_target (id integer);",
    .cases = .{
        pguana.case("identifies the active installation script", testInstallation, .{}),
        pguana.case("discarded plans revalidate on execution", testDiscardPlans, .{}),
        pguana.case("function hooks preserve the previous slot", testHookChain, .{}),
        pguana.case("memory contexts match PostgreSQL ownership", testMemoryContext, .{}),
        pguana.case("node lists reject the wrong node tag", testListTag, .{
            .expect_error = .{
                .sqlstate = .internal_error,
                .message_contains = "unexpected node tag",
            },
        }),
        pguana.case("executor hook chains and restores previous", testExecutorChain, .{}),
        pguana.case("executor hook preserves deny and non-throwing paths", testExecutorDeny, .{}),
        pguana.case("executor hook propagates errors", testExecutorErrors, .{}),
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
    var info = std.mem.zeroes(c.FmgrInfo);
    info.fn_mcxt = context.raw;
    var private: c.Datum = 0;
    for (0..2) |_| {
        for (0..2) |_| {
            c.fmgr_hook.?(c.FHET_START, &info, &private);
            c.fmgr_hook.?(c.FHET_END, &info, &private);
        }
        context.reset();
    }
    try testing.expectEqual(4, Chain.starts);
    try testing.expectEqual(4, Chain.previous_ends);
    // Each context lifetime sees counters 1 then 2, at the same slot address.
    try testing.expectEqual(6, Chain.ends);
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
