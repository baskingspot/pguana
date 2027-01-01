//! hooks: PostgreSQL hooks from Zig, shaped like pgrx's hooks example.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");
const fmgr = pguana.hooks.fmgr;

pub const extension = pguana.extension(.{
    .functions = .{
        .hooks_loaded = pguana.function(hooksLoaded, .{
            .volatility = .@"volatile",
        }),
        .fmgr_counted = pguana.function(fmgrCounted, .{ .args = .{"n"} }),
        .fmgr_nested = pguana.function(fmgrNested, .{ .args = .{"n"} }),
        .fmgr_boom = pguana.function(fmgrBoom, .{}),
    },
    .sql = .{
        pguana.sql(
            "CREATE TABLE hooks_items (id serial8 primary key, title text);",
            .{ .name = "hooks_items", .bootstrap = true },
        ),
    },
    .init = init,
});

fn hooksLoaded() bool {
    return true;
}

fn init() void {
    fmgr.set(.{ .needs = fmgrNeeds, .hook = fmgrHook });
    pguana.hooks.process_utility.set(processUtilityHook);
    pguana.hooks.post_parse_analyze.set(postParseAnalyzeHook);
    pguana.hooks.executor_run.set(executorRunHook);
    pguana.hooks.object_access.set(objectAccessHook);
}

fn processUtilityHook(args: *const pguana.ProcessUtilityArgs) !void {
    if (args.utilityTag() == .truncate and !args.isSuperuser()) {
        return pguana.raise(.raise_exception, "only superusers can truncate", .{});
    }
    if (rewrite_create and args.utilityTag() == .create) {
        return routeCreate(args);
    }
    if (forward_in_scratch) {
        const scratch: pguana.MemoryContext = try .init("hook scratch", .{});
        defer scratch.deinit();
        const previous = scratch.switchTo();
        defer _ = previous.switchTo();
        try args.next();
        return;
    }
    if (watch_forward) {
        defer cleaned_up = true;
        return args.next();
    }
    return args.next();
}

var forward_in_scratch = false;
var watch_forward = false;
var cleaned_up = false;

fn postParseAnalyzeHook(args: *const pguana.PostParseAnalyzeArgs) !void {
    if (probe) |visitor| {
        if (args.analyzedQuery()) |query| {
            visitor.callbacks += 1;
            visitor.stopped = try walkStatement(query, visitor);
        }
    }
    const command = args.commandType() orelse return args.next();
    if (command == .delete and !args.hasWhereClause()) {
        return pguana.raise(.raise_exception, "DELETE queries must have a WHERE clause", .{});
    }
    if (command == .update and !args.hasWhereClause()) {
        return pguana.raise(.raise_exception, "UPDATE queries must have a WHERE clause", .{});
    }
    return args.next();
}

// Query.walk skips utility payloads. Only follow wrappers that contain an
// analyzed Query. Raw statements do not yet have resolved function IDs.
fn walkStatement(query: pguana.Query, visitor: *Probe) pguana.Error!bool {
    var current = query;
    while (current.utility()) |stmt| {
        if (stmt.callExpression()) |call| return call.walk(visitor);
        const inner = stmt.innerStatement() orelse return false;
        current = inner.cast(pguana.Query) orelse return false;
    }
    return current.walk(visitor);
}

// --- executor-run hook example -------------------------------------------

const max_executor_events = 64;

const ExecutorRecord = struct {
    has_plan: bool,
    count: u64,
};

var executor_buffer: [max_executor_events]ExecutorRecord = undefined;
var executor_events: std.ArrayList(ExecutorRecord) = .initBuffer(&executor_buffer);
var watch_executor = false;
var executor_forward = false;
var executor_cleaned_up = false;

fn executorRunHook(args: *const pguana.ExecutorRunArgs) !void {
    if (executor_forward) {
        defer executor_cleaned_up = true;
        return args.next();
    }
    if (watch_executor) recordExecutor(args);
    return args.next();
}

fn recordExecutor(args: *const pguana.ExecutorRunArgs) void {
    executor_events.appendBounded(.{
        .has_plan = args.plannedStatement() != null,
        .count = args.count,
    }) catch return;
}

// --- object-access hook example -----------------------------------------

const max_object_access = 128;

const ObjectAccessRecord = struct {
    event: pguana.ObjectAccessEvent,
    class_id: pguana.Oid,
    object_id: pguana.Oid,
    sub_id: i32,
    is_internal: ?bool = null,
    drop_flags: ?i32 = null,
    auxiliary_id: ?pguana.Oid = null,
    ereport_on_violation: ?bool = null,
    result: ?bool = null,
};

var object_access_buffer: [max_object_access]ObjectAccessRecord = undefined;
var object_access_records: std.ArrayList(ObjectAccessRecord) = .initBuffer(&object_access_buffer);
var watch_object_access = false;
var deny_namespace: pguana.Oid = .invalid;

fn objectAccessHook(args: *const pguana.ObjectAccessArgs) !void {
    if (deny_namespace.isValid() and args.event == .namespace_search and
        args.object_id.value == deny_namespace.value)
    {
        if (args.namespaceSearch()) |search| search.deny();
    }
    if (watch_object_access) recordObjectAccess(args);
    return args.next();
}

fn recordObjectAccess(args: *const pguana.ObjectAccessArgs) void {
    const address = args.address();
    var record: ObjectAccessRecord = .{
        .event = args.event,
        .class_id = address.class_id,
        .object_id = address.object_id,
        .sub_id = address.object_sub_id,
    };
    switch (args.event) {
        .post_create => {
            if (args.postCreate()) |payload| record.is_internal = payload.isInternal();
        },
        .drop => {
            if (args.drop()) |payload| record.drop_flags = payload.dropFlags();
        },
        .post_alter => {
            if (args.postAlter()) |payload| {
                record.auxiliary_id = payload.auxiliaryId();
                record.is_internal = payload.isInternal();
            }
        },
        .namespace_search => {
            if (args.namespaceSearch()) |payload| {
                record.ereport_on_violation = payload.ereportOnViolation();
                record.result = payload.result();
            }
        },
        else => {},
    }
    object_access_records.appendBounded(record) catch return;
}

fn findObjectAccess(
    event: pguana.ObjectAccessEvent,
    class_id: pguana.Oid,
    object_id: pguana.Oid,
    sub_id: i32,
) ?ObjectAccessRecord {
    for (object_access_records.items) |record| {
        if (record.event == event and record.class_id.value == class_id.value and
            record.object_id.value == object_id.value and record.sub_id == sub_id)
        {
            return record;
        }
    }
    return null;
}

// --- function-manager hook example --------------------------------------

const max_watched = 8;
const max_events = 64;

const Recorded = struct {
    event: pguana.FunctionEvent,
    oid: u32,
    calls: u64,
};

const SiteState = struct {
    calls: u64 = 0,
};

var watch_buffer: [max_watched]u32 = undefined;
var watched: std.ArrayList(u32) = .initBuffer(&watch_buffer);
var event_buffer: [max_events]Recorded = undefined;
var recorded: std.ArrayList(Recorded) = .initBuffer(&event_buffer);
var reject_start_oid: u32 = 0;
var reject_end_oid: u32 = 0;
var fmgr_target_calls: u64 = 0;

fn fmgrCounted(n: i32) i32 {
    fmgr_target_calls += 1;
    return n * 2;
}

fn fmgrNested(n: i32) !i32 {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const inner = (try conn.execRowsOne(i32, "SELECT fmgr_counted($1)", .{n})) orelse 0;
    return inner + 1;
}

fn fmgrBoom() !i32 {
    return pguana.raise(.division_by_zero, "fmgr target failed", .{
        .detail = "the target raised before returning",
    });
}

fn isWatched(oid: u32) bool {
    return std.mem.findScalar(u32, watched.items, oid) != null;
}

fn fmgrNeeds(oid: pguana.Oid) bool {
    return isWatched(oid.value);
}

fn recordEvent(event: pguana.FunctionEvent, oid: u32, calls: u64) void {
    recorded.appendBounded(.{ .event = event, .oid = oid, .calls = calls }) catch return;
}

fn fmgrHook(args: *const pguana.FunctionHookArgs) void {
    if (!isWatched(args.oid.value)) return;
    if (args.event == .start) {
        const state = args.getOrInit(SiteState, .{}) catch |e| pguana.rethrow(e);
        state.calls += 1;
        recordEvent(args.event, args.oid.value, state.calls);
        if (args.oid.value == reject_start_oid) {
            reject_start_oid = 0;
            pguana.fail(.raise_exception, "fmgr start rejected", .{
                .detail = "the start callback rejected this call",
            });
        }
        return;
    }
    const calls = if (args.state(SiteState)) |state| state.calls else 0;
    recordEvent(args.event, args.oid.value, calls);
    if (args.event == .end and args.oid.value == reject_end_oid) {
        reject_end_oid = 0;
        pguana.fail(.raise_exception, "fmgr end rejected", .{
            .detail = "the end callback rejected this call",
        });
    }
}

fn watchFunction(conn: *pguana.Conn, signature: []const u8) !pguana.Oid {
    const oid = try conn.queryOne(
        pguana.Oid,
        "SELECT to_regprocedure($1)::oid",
        .{signature},
    ) orelse return pguana.raiseFmt(.undefined_function, "no function named {s}", .{signature});
    if (!isWatched(oid.value)) try watched.appendBounded(oid.value);
    return oid;
}

const RunSql = struct {
    sql: []const u8,

    pub fn call(self: RunSql) !void {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.queryOne(i32, self.sql, .{});
    }
};

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("executor run observes borrowed planned statements", testExecutorPlans, .{}),
        pguana.case("executor run errors run defers before rethrow", testExecutorError, .{}),
        pguana.case(
            "object access observes create alter truncate and drop",
            testObjectAccessTable,
            .{},
        ),
        pguana.case("object access observes function execution", testObjectAccessFunction, .{}),
        pguana.case(
            "object access namespace search payload filters the path",
            testObjectAccessNamespace,
            .{},
        ),
        pguana.case("reads resolved expression IDs and constants", testExpressions, .{}),
        pguana.case("walks procedure inputs only after analysis", testCall, .{}),
        pguana.case("finds the query inside EXPLAIN CREATE TABLE AS", testExplain, .{}),
        pguana.case("utility rewrite preserves original and explicit schema", testRewrite, .{}),
        pguana.case("utility errors run defers before rethrow", testForwardError, .{}),
        pguana.case("utility handoff requires the entry context", testForwardContext, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "restore the utility hook's memory context",
            },
        }),
        pguana.case("walks nested queries and stops at a function", testWalk, .{}),
        pguana.case("distinguishes a DELETE inside a SELECT", testCommands, .{}),
        pguana.case("propagates visitor errors", testWalkError, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "visitor stopped",
            },
        }),
        pguana.case("rejects DELETE without WHERE", testDeleteNoWhere, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "DELETE queries must have a WHERE clause",
            },
        }),
        pguana.case("allows DELETE with WHERE", testDeleteWithWhere, .{}),
        pguana.case("rejects UPDATE without WHERE", testUpdateNoWhere, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "UPDATE queries must have a WHERE clause",
            },
        }),
        pguana.case("allows UPDATE with WHERE", testUpdateWithWhere, .{}),
        pguana.case("allows TRUNCATE as superuser", testTruncate, .{}),
        pguana.case("hook errors keep the boundary depth", testHookDepth, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "final error",
            },
        }),
        pguana.case("fmgr hook sees start and end", testFmgrStartEnd, .{}),
        pguana.case("fmgr hook keeps one slot per callsite", testFmgrSlots, .{}),
        pguana.case("fmgr hook sees nested calls", testFmgrNested, .{}),
        pguana.case("fmgr hook filters by needs", testFmgrNeedsFilters, .{}),
        pguana.case("fmgr abort keeps the target error", testFmgrAbortPreservesError, .{}),
        pguana.case("fmgr start error propagates", testFmgrStartError, .{}),
        pguana.case("fmgr end error propagates", testFmgrEndError, .{}),
        pguana.case("fmgr remove stops events", testFmgrRemove, .{}),
    },
});

fn testForwardContext() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    forward_in_scratch = true;
    defer forward_in_scratch = false;
    _ = try conn.exec("CREATE TEMP TABLE scratch_target (id int)", .{});
}

fn testForwardError() !void {
    const Duplicate = struct {
        const Self = @This();
        pub fn call(_: Self) !void {
            var conn = try pguana.spi.connect();
            defer conn.finish();
            _ = try conn.exec("CREATE TABLE hooks_items (id int)", .{});
        }
    };
    cleaned_up = false;
    watch_forward = true;
    defer watch_forward = false;
    var duplicate = false;
    pguana.subtransaction(Duplicate{}) catch |e| {
        if (!pguana.consumeError(e, .duplicate_table)) return e;
        duplicate = true;
    };
    if (!duplicate) return error.ExpectedDuplicateTable;
    try testing.expect(cleaned_up);
    watch_forward = false;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const alive = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), alive);
}

fn testExecutorPlans() !void {
    executor_events.clearRetainingCapacity();
    watch_executor = true;
    defer watch_executor = false;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SELECT count(*) FROM hooks_items", .{});
    try testing.expect(executor_events.items.len > 0);
    for (executor_events.items) |event| {
        try testing.expect(event.has_plan);
        try testing.expectEqual(@as(u64, 0), event.count);
    }
}

fn testExecutorError() !void {
    executor_cleaned_up = false;
    executor_forward = true;
    defer executor_forward = false;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(RunSql{ .sql = "SELECT fmgr_boom()" }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    pguana.clearError();
    try testing.expect(executor_cleaned_up);
    executor_forward = false;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const alive = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), alive);
}

fn testObjectAccessTable() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const relation_class = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pg_class'::regclass::oid",
        .{},
    )).?;
    object_access_records.clearRetainingCapacity();
    watch_object_access = true;
    defer watch_object_access = false;

    _ = try conn.exec("CREATE TABLE hooks_object_access (id integer)", .{});
    const table = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'hooks_object_access'::regclass::oid",
        .{},
    )).?;
    const created = findObjectAccess(.post_create, relation_class, table, 0) orelse
        return error.MissingObjectAccessPostCreate;
    try testing.expectEqual(@as(?bool, false), created.is_internal);

    _ = try conn.exec("ALTER TABLE hooks_object_access ADD COLUMN title text", .{});
    const column = findObjectAccess(.post_create, relation_class, table, 2) orelse
        return error.MissingObjectAccessColumn;
    try testing.expectEqual(@as(?bool, false), column.is_internal);

    _ = try conn.exec("ALTER TABLE hooks_object_access RENAME TO hooks_object_access_renamed", .{});
    const altered = findObjectAccess(.post_alter, relation_class, table, 0) orelse
        return error.MissingObjectAccessPostAlter;
    try testing.expectEqual(@as(?bool, false), altered.is_internal);
    try testing.expect(!altered.auxiliary_id.?.isValid());

    _ = try conn.exec("TRUNCATE hooks_object_access_renamed", .{});
    const truncated = findObjectAccess(.truncate, relation_class, table, 0) orelse
        return error.MissingObjectAccessTruncate;
    try testing.expect(truncated.drop_flags == null);
    try testing.expect(truncated.is_internal == null);

    _ = try conn.exec("DROP TABLE hooks_object_access_renamed", .{});
    const dropped = findObjectAccess(.drop, relation_class, table, 0) orelse
        return error.MissingObjectAccessDrop;
    try testing.expect(dropped.drop_flags != null);

    const address: pguana.ObjectAddress = .init(relation_class, table, 0);
    try testing.expectEqual(pguana.ObjectClass.relation, address.class());
}

fn testObjectAccessFunction() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const procedure_class = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pg_proc'::regclass::oid",
        .{},
    )).?;
    object_access_records.clearRetainingCapacity();
    watch_object_access = true;
    defer watch_object_access = false;
    _ = try conn.exec(
        "CREATE FUNCTION hooks_object_fn() RETURNS integer LANGUAGE plpgsql " ++
            "AS 'BEGIN RETURN 1; END'",
        .{},
    );
    const function_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'hooks_object_fn()'::regprocedure::oid",
        .{},
    )).?;
    const created = findObjectAccess(.post_create, procedure_class, function_oid, 0) orelse
        return error.MissingObjectAccessPostCreate;
    try testing.expectEqual(@as(?bool, false), created.is_internal);

    object_access_records.clearRetainingCapacity();
    const value = (try conn.queryOne(i32, "SELECT hooks_object_fn()", .{})).?;
    try testing.expectEqual(@as(i32, 1), value);
    const executed = findObjectAccess(.function_execute, procedure_class, function_oid, 0) orelse
        return error.MissingObjectAccessFunctionExecute;
    try testing.expect(executed.is_internal == null);
}

fn testObjectAccessNamespace() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const namespace_class = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pg_namespace'::regclass::oid",
        .{},
    )).?;
    const public_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'public'::regnamespace::oid",
        .{},
    )).?;
    _ = try conn.exec("SET search_path = public", .{});
    const before = (try conn.queryOne([]const u8, "SELECT current_schemas(true)::text", .{})).?;
    try testing.expect(std.mem.find(u8, before, "public") != null);

    object_access_records.clearRetainingCapacity();
    watch_object_access = true;
    defer watch_object_access = false;
    _ = try conn.exec("SELECT count(*) FROM public.hooks_items", .{});
    const searched = findObjectAccess(.namespace_search, namespace_class, public_oid, 0) orelse
        return error.MissingObjectAccessNamespaceSearch;
    try testing.expectEqual(@as(?bool, true), searched.ereport_on_violation);
    try testing.expectEqual(@as(?bool, true), searched.result);

    deny_namespace = public_oid;
    defer deny_namespace = .invalid;
    _ = try conn.exec("SET search_path = public", .{});
    const after = (try conn.queryOne([]const u8, "SELECT current_schemas(true)::text", .{})).?;
    try testing.expect(std.mem.find(u8, after, "public") == null);
}

var probe: ?*Probe = null;

const Probe = struct {
    callbacks: usize = 0,
    queries: usize = 0,
    first_command: ?pguana.Command = null,
    last_command: ?pguana.Command = null,
    qualified_command: ?pguana.Command = null,
    functions: usize = 0,
    entries: usize = 0,
    relations: usize = 0,
    stopped: bool = false,
    aggregate: ?pguana.Oid = null,
    window: ?pguana.Oid = null,
    operator: ?pguana.Oid = null,
    collation: ?pguana.Oid = null,
    table: ?pguana.Oid = null,
    reference: ?pguana.ObjectAddress = null,
    number: ?i32 = null,
    null_int: bool = false,
    first_routine: ?pguana.Oid = null,
    saw_text: bool = false,
    mode: enum { all, first, fail } = .all,

    pub fn visit(self: *Probe, node: pguana.Node) pguana.Error!pguana.Visit {
        if (node.cast(pguana.Query)) |query| {
            self.queries += 1;
            if (self.first_command == null) self.first_command = query.commandType();
            self.last_command = query.commandType();
            if (query.hasWhereClause()) self.qualified_command = query.commandType();
        }
        if (node.cast(pguana.RangeTableEntry)) |entry| {
            self.entries += 1;
            if (entry.kind() == .relation and node.relationId() != null) self.relations += 1;
        }
        switch (node.tag()) {
            .aggregate => self.aggregate = node.functionId(),
            .window_function => self.window = node.functionId(),
            .scalar_array_op => self.operator = node.operatorId(),
            .collate_expr => self.collation = node.collationId(),
            .constant => {
                const literal = node.cast(pguana.Constant).?;
                if (pguana.ObjectAddress.fromConstant(literal)) |ref| {
                    self.reference = ref;
                    self.table = ref.object_id;
                }
                if (literal.typeOid() == .int4) {
                    if (literal.value()) |value| {
                        self.number = try value.get(i32);
                    } else {
                        self.null_int = true;
                    }
                }
            },
            else => {},
        }
        if (node.expression()) |expr| {
            if (try expr.typeOid() == .text) self.saw_text = true;
        }
        if (node.functionId()) |oid| {
            if (self.first_routine == null) self.first_routine = oid;
            self.functions += 1;
            switch (self.mode) {
                .all => {},
                .first => return .stop,
                .fail => return pguana.raise(.invalid_parameter_value, "visitor stopped", .{}),
            }
        }
        return .descend;
    }
};

fn testWalk() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var visitor: Probe = .{};
    probe = &visitor;
    defer probe = null;
    const sql = "SELECT upper(lower(title)) FROM (SELECT title FROM hooks_items) AS items";
    _ = try conn.exec(sql, .{});
    try testing.expectEqual(@as(usize, 2), visitor.queries);
    try testing.expectEqual(@as(usize, 2), visitor.functions);
    try testing.expectEqual(@as(usize, 2), visitor.entries);
    try testing.expectEqual(@as(usize, 1), visitor.relations);
    try testing.expect(!visitor.stopped);
    visitor = .{ .mode = .first };
    _ = try conn.exec(sql, .{});
    try testing.expect(visitor.stopped);
    try testing.expectEqual(@as(usize, 1), visitor.functions);
}

fn testCommands() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var visitor: Probe = .{};
    probe = &visitor;
    defer probe = null;
    _ = try conn.exec(
        \\WITH removed AS (DELETE FROM hooks_items WHERE false RETURNING id)
        \\SELECT id FROM removed
    , .{});
    try testing.expectEqual(1, visitor.callbacks);
    try testing.expectEqual(2, visitor.queries);
    try testing.expectEqual(pguana.Command.select, visitor.first_command);
    try testing.expectEqual(pguana.Command.delete, visitor.last_command);
    try testing.expectEqual(pguana.Command.delete, visitor.qualified_command);
    visitor = .{};
    _ = try conn.exec("SELECT id FROM hooks_items", .{});
    try testing.expect(visitor.qualified_command == null);
}

fn testExpressions() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var visitor: Probe = .{};
    {
        probe = &visitor;
        defer probe = null;
        _ = try conn.exec(
            \\SELECT count(*), row_number() OVER (), 'hooks_items'::regclass,
            \\       'a' COLLATE "C", 42 = ANY ('{42}'::int[]), NULL::integer
            \\FROM hooks_items
        , .{});
    }
    try testing.expect(visitor.null_int);
    try testing.expectEqual(pguana.ObjectClass.relation, visitor.reference.?.class());
    try testing.expectEqual(42, visitor.number.?);
    const expected = .{
        .{ visitor.aggregate, "SELECT 'count()'::regprocedure::oid" },
        .{ visitor.window, "SELECT 'row_number()'::regprocedure::oid" },
        .{ visitor.operator, "SELECT '=(integer,integer)'::regoperator::oid" },
        .{ visitor.collation, "SELECT '\"C\"'::regcollation::oid" },
        .{ visitor.table, "SELECT 'hooks_items'::regclass::oid" },
    };
    inline for (expected) |item| {
        try testing.expectEqual(try conn.queryOne(pguana.Oid, item[1], .{}), item[0]);
    }
}

fn testExplain() !void {
    const sql = "EXPLAIN CREATE TEMP TABLE titles AS SELECT upper(title) FROM hooks_items";
    const raw = try pguana.parse.raw(sql);
    const inner = raw.get(0).?.stmt().?.innerStatement().?;
    try testing.expect(inner.cast(pguana.Query) == null);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const expected = try conn.queryOne(pguana.Oid, "SELECT 'upper(text)'::regprocedure::oid", .{});
    var visitor: Probe = .{};
    probe = &visitor;
    defer probe = null;
    _ = try conn.exec(sql, .{});
    // Postgres calls the hook for EXPLAIN, CREATE TABLE AS and SELECT.
    // Each callback reaches the same SELECT through a different wrapper.
    try testing.expectEqual(3, visitor.callbacks);
    try testing.expectEqual(3, visitor.queries);
    try testing.expectEqual(3, visitor.relations);
    try testing.expectEqual(3, visitor.functions);
    try testing.expectEqual(expected, visitor.first_routine);
}

fn testCall() !void {
    const sql = "CALL echo_text(upper('a'))";
    const raw = try pguana.parse.raw(sql);
    try testing.expect(raw.get(0).?.stmt().?.callExpression() == null);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "CREATE PROCEDURE echo_text(text) LANGUAGE SQL AS 'SELECT 1'",
        .{},
    );
    const expected = try conn.queryOne(
        pguana.Oid,
        "SELECT 'echo_text(text)'::regprocedure::oid",
        .{},
    );
    var visitor: Probe = .{};
    probe = &visitor;
    defer probe = null;
    _ = try conn.exec(sql, .{});
    try testing.expectEqual(expected, visitor.first_routine);
    try testing.expect(visitor.saw_text);
    try testing.expectEqual(2, visitor.functions);
}

fn testWalkError() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var visitor: Probe = .{ .mode = .fail };
    probe = &visitor;
    defer probe = null;
    _ = try conn.exec("SELECT lower('abc')", .{});
}

fn testDeleteNoWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("DELETE FROM hooks_items", .{});
}

fn testDeleteWithWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a'), ('b')", .{});
    const deleted = try conn.exec("DELETE FROM hooks_items WHERE title = 'a'", .{});
    try testing.expectEqual(@as(u64, 1), deleted);
    const remaining = (try conn.execRowsOne(i64, "SELECT count(*) FROM hooks_items", .{})).?;
    try testing.expectEqual(@as(i64, 1), remaining);
}

fn testUpdateNoWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("UPDATE hooks_items SET title = 'x'", .{});
}

fn testUpdateWithWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a'), ('b')", .{});
    const updated = try conn.exec("UPDATE hooks_items SET title = 'c' WHERE title = 'a'", .{});
    try testing.expectEqual(@as(u64, 1), updated);
    const value = (try conn.execRowsOne(
        []const u8,
        "SELECT title FROM hooks_items WHERE title = 'c'",
        .{},
    )).?;
    try testing.expectEqualStrings("c", value);
}

const DivZero = struct {
    pub fn call(_: DivZero) !void {
        return pguana.raise(.division_by_zero, "division by zero", .{});
    }
};

const MissingTruncate = struct {
    pub fn call(_: MissingTruncate) !void {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        _ = try conn.exec("TRUNCATE no_such_table_here", .{});
    }
};

fn testHookDepth() !void {
    try testing.expectError(error.PgError, pguana.subtransaction(DivZero{}));
    pguana.clearError();
    try testing.expectError(error.PgError, pguana.subtransaction(MissingTruncate{}));
    pguana.clearError();
    return pguana.raise(.raise_exception, "final error", .{});
}

fn testTruncate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO hooks_items (title) VALUES ('a')", .{});
    _ = try conn.exec("TRUNCATE hooks_items", .{});
    const remaining = (try conn.execRowsOne(i64, "SELECT count(*) FROM hooks_items", .{})).?;
    try testing.expectEqual(@as(i64, 0), remaining);
}

fn testFmgrStartEnd() !void {
    recorded.clearRetainingCapacity();
    fmgr_target_calls = 0;
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const counted = try watchFunction(&conn, "fmgr_counted(integer)");
    const value = (try conn.queryOne(i32, "SELECT fmgr_counted(21)", .{})).?;
    try testing.expectEqual(@as(i32, 42), value);
    try testing.expectEqual(@as(u64, 1), fmgr_target_calls);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[0].event);
    try testing.expectEqual(counted.value, recorded.items[0].oid);
    try testing.expectEqual(@as(u64, 1), recorded.items[0].calls);
    try testing.expectEqual(pguana.FunctionEvent.end, recorded.items[1].event);
    try testing.expectEqual(counted.value, recorded.items[1].oid);
    try testing.expectEqual(@as(u64, 1), recorded.items[1].calls);
}

fn testFmgrSlots() !void {
    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try watchFunction(&conn, "fmgr_counted(integer)");
    const sum = (try conn.queryOne(
        i64,
        "SELECT sum(fmgr_counted(g)) FROM generate_series(1, 3) AS g",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 12), sum);
    try testing.expectEqual(@as(usize, 6), recorded.items.len);
    var index: u32 = 0;
    while (index < 3) : (index += 1) {
        const start = recorded.items[index * 2];
        const end = recorded.items[index * 2 + 1];
        const expected: u64 = @as(u64, @intCast(index)) + 1;
        try testing.expectEqual(pguana.FunctionEvent.start, start.event);
        try testing.expectEqual(pguana.FunctionEvent.end, end.event);
        try testing.expectEqual(expected, start.calls);
        try testing.expectEqual(expected, end.calls);
    }

    recorded.clearRetainingCapacity();
    const pair = (try conn.queryOne(i32, "SELECT fmgr_counted(1) + fmgr_counted(2)", .{})).?;
    try testing.expectEqual(@as(i32, 6), pair);
    try testing.expectEqual(@as(usize, 4), recorded.items.len);
    try testing.expectEqual(@as(u64, 1), recorded.items[0].calls);
    try testing.expectEqual(@as(u64, 1), recorded.items[2].calls);
}

fn testFmgrNested() !void {
    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const nested = try watchFunction(&conn, "fmgr_nested(integer)");
    const counted = try watchFunction(&conn, "fmgr_counted(integer)");
    const value = (try conn.queryOne(i32, "SELECT fmgr_nested(5)", .{})).?;
    try testing.expectEqual(@as(i32, 11), value);
    try testing.expectEqual(@as(usize, 4), recorded.items.len);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[0].event);
    try testing.expectEqual(nested.value, recorded.items[0].oid);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[1].event);
    try testing.expectEqual(counted.value, recorded.items[1].oid);
    try testing.expectEqual(pguana.FunctionEvent.end, recorded.items[2].event);
    try testing.expectEqual(counted.value, recorded.items[2].oid);
    try testing.expectEqual(pguana.FunctionEvent.end, recorded.items[3].event);
    try testing.expectEqual(nested.value, recorded.items[3].oid);
}

fn testFmgrNeedsFilters() !void {
    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const counted = try watchFunction(&conn, "fmgr_counted(integer)");
    const value = (try conn.queryOne(i32, "SELECT fmgr_nested(4)", .{})).?;
    try testing.expectEqual(@as(i32, 9), value);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
    try testing.expectEqual(counted.value, recorded.items[0].oid);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[0].event);
    try testing.expectEqual(pguana.FunctionEvent.end, recorded.items[1].event);
}

fn testFmgrAbortPreservesError() !void {
    recorded.clearRetainingCapacity();
    var boom: pguana.Oid = undefined;
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        boom = try watchFunction(&conn, "fmgr_boom()");
    }
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(RunSql{ .sql = "SELECT fmgr_boom()" }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .division_by_zero);
    try testing.expectEqualStrings("fmgr target failed", report.message);
    try testing.expectEqualStrings("the target raised before returning", report.detail);
    pguana.clearError();
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[0].event);
    try testing.expectEqual(boom.value, recorded.items[0].oid);
    try testing.expectEqual(@as(u64, 1), recorded.items[0].calls);
    try testing.expectEqual(pguana.FunctionEvent.abort, recorded.items[1].event);
    try testing.expectEqual(boom.value, recorded.items[1].oid);
    try testing.expectEqual(@as(u64, 1), recorded.items[1].calls);

    // The aborted statement's context reset must clear its bookkeeping.
    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try watchFunction(&conn, "fmgr_counted(integer)");
    const value = (try conn.queryOne(i32, "SELECT fmgr_counted(10)", .{})).?;
    try testing.expectEqual(@as(i32, 20), value);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
}

fn testFmgrStartError() !void {
    recorded.clearRetainingCapacity();
    fmgr_target_calls = 0;
    var counted: pguana.Oid = undefined;
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        counted = try watchFunction(&conn, "fmgr_counted(integer)");
    }
    reject_start_oid = counted.value;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(RunSql{ .sql = "SELECT fmgr_counted(3)" }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .raise_exception);
    try testing.expectEqualStrings("fmgr start rejected", report.message);
    try testing.expectEqualStrings("the start callback rejected this call", report.detail);
    pguana.clearError();
    try testing.expectEqual(@as(u64, 0), fmgr_target_calls);
    try testing.expectEqual(@as(usize, 1), recorded.items.len);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[0].event);

    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const value = (try conn.queryOne(i32, "SELECT fmgr_counted(4)", .{})).?;
    try testing.expectEqual(@as(i32, 8), value);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
}

fn testFmgrEndError() !void {
    recorded.clearRetainingCapacity();
    fmgr_target_calls = 0;
    var counted: pguana.Oid = undefined;
    {
        var conn = try pguana.spi.connect();
        defer conn.finish();
        counted = try watchFunction(&conn, "fmgr_counted(integer)");
    }
    reject_end_oid = counted.value;
    try testing.expectError(
        error.PgError,
        pguana.subtransaction(RunSql{ .sql = "SELECT fmgr_counted(5)" }),
    );
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .raise_exception);
    try testing.expectEqualStrings("fmgr end rejected", report.message);
    try testing.expectEqualStrings("the end callback rejected this call", report.detail);
    pguana.clearError();
    try testing.expectEqual(@as(u64, 1), fmgr_target_calls);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
    try testing.expectEqual(pguana.FunctionEvent.start, recorded.items[0].event);
    try testing.expectEqual(pguana.FunctionEvent.end, recorded.items[1].event);

    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const value = (try conn.queryOne(i32, "SELECT fmgr_counted(6)", .{})).?;
    try testing.expectEqual(@as(i32, 12), value);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);
}

fn testFmgrRemove() !void {
    recorded.clearRetainingCapacity();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try watchFunction(&conn, "fmgr_counted(integer)");
    const before = (try conn.queryOne(i32, "SELECT fmgr_counted(1)", .{})).?;
    try testing.expectEqual(@as(i32, 2), before);
    try testing.expectEqual(@as(usize, 2), recorded.items.len);

    fmgr.remove();
    defer fmgr.set(.{ .needs = fmgrNeeds, .hook = fmgrHook });
    recorded.clearRetainingCapacity();
    const after = (try conn.queryOne(i32, "SELECT fmgr_counted(2)", .{})).?;
    try testing.expectEqual(@as(i32, 4), after);
    try testing.expectEqual(@as(usize, 0), recorded.items.len);
}

var rewrite_create = false;
var original_unchanged = false;

fn routeCreate(args: *const pguana.ProcessUtilityArgs) !void {
    const copy = try args.copyForRewrite();
    const create = copy.statement().?.cast(pguana.CreateStmt).?;
    var target = try create.relation();
    if (try target.qualify("archive")) {
        const original = args.statement().?.cast(pguana.CreateStmt).?;
        original_unchanged = (try original.relation()).schemaName() == null;
    }
    return copy.next();
}

fn testRewrite() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE SCHEMA archive", .{});
    original_unchanged = false;
    rewrite_create = true;
    defer rewrite_create = false;
    _ = try conn.exec("CREATE TABLE notes (id integer)", .{});
    try testing.expect(original_unchanged);
    _ = try conn.exec("CREATE TABLE public.notes (id integer)", .{});
    const distinct = try conn.execRowsOne(
        bool,
        "SELECT 'archive.notes'::regclass <> 'public.notes'::regclass",
        .{},
    );
    try testing.expect(distinct.?);
}
