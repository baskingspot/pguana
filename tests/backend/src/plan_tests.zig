//! Backend tests for pguana.plan: real executor plans through the typed
//! ExecutorRun hook, plus synthetic trees covering node-specific children.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");
const c = pguana.c;

var capture_summary: ?*Capture = null;

const Capture = struct {
    statements: usize = 0,
    command: ?pguana.Command = null,
    has_utility: bool = false,
    root_tag: ?pguana.NodeTag = null,
    range_table_len: usize = 0,
    seq_scans: usize = 0,
    seq_relation_oid: ?pguana.Oid = null,
    main_plans: usize = 0,
    all_plans: usize = 0,
    function_scans: usize = 0,
    function_count: usize = 0,
    function_exprs: usize = 0,
    function_expr_type: ?pguana.TypeOid = null,
    function_ordinality: bool = false,
    function_scan_relid: u32 = 0,
    target_entries: usize = 0,
    target_exprs: usize = 0,
    target_types: [8]pguana.TypeOid = undefined,
    target_type_count: usize = 0,
    qual_count: usize = 0,
    init_plans: usize = 0,
    resolved_subplans: usize = 0,
    subplan_slots: usize = 0,
    subplan_plans: usize = 0,
    expression_nodes: usize = 0,
    expression_functions: usize = 0,
    expression_constants: usize = 0,
    walked_subplans: usize = 0,
    walked_subplan_resolved: usize = 0,
};

const CountPlan = struct {
    count: usize = 0,

    pub fn visit(self: *CountPlan, _: pguana.Plan) pguana.Error!pguana.Visit {
        self.count += 1;
        return .descend;
    }
};

const InspectPlan = struct {
    statement: pguana.PlannedStatement,
    summary: *Capture,

    pub fn visit(self: *InspectPlan, plan: pguana.Plan) pguana.Error!pguana.Visit {
        self.summary.all_plans += 1;
        if (plan.cast(pguana.SeqScan)) |scan| {
            self.summary.seq_scans += 1;
            _ = scan.plan().planNodeId();
            _ = scan.scanRelId();
            if (try scan.relationOid(self.statement)) |oid| {
                self.summary.seq_relation_oid = oid;
            }
        }
        if (plan.cast(pguana.FunctionScan)) |scan| {
            self.summary.function_scans += 1;
            self.summary.function_ordinality = scan.ordinality();
            self.summary.function_scan_relid = scan.scanRelId();
            var functions = try scan.functions();
            self.summary.function_count += functions.len();
            var iterator = functions.iterator();
            while (iterator.next()) |function| {
                const expr = function.expression() orelse continue;
                self.summary.function_exprs += 1;
                if (self.summary.function_expr_type == null) {
                    self.summary.function_expr_type = try expr.typeOid();
                }
                _ = function.columnCount();
            }
        }
        var entries = (try plan.targetList()).iterator();
        while (entries.next()) |entry| {
            self.summary.target_entries += 1;
            _ = entry.name();
            _ = entry.resno();
            _ = entry.resjunk();
            const expr = entry.expression() orelse continue;
            self.summary.target_exprs += 1;
            if (self.summary.target_type_count < self.summary.target_types.len) {
                const index = self.summary.target_type_count;
                self.summary.target_types[index] = try expr.typeOid();
                self.summary.target_type_count += 1;
            }
        }
        self.summary.qual_count += (try plan.qual()).len();
        var init_plans = try plan.initPlans();
        self.summary.init_plans += init_plans.len();
        var init_iterator = init_plans.iterator();
        while (init_iterator.next()) |sub| {
            _ = sub.name();
            if (try sub.plan(self.statement)) |resolved| {
                self.summary.resolved_subplans += 1;
                _ = resolved.planNodeId();
            }
        }
        return .descend;
    }
};

const InspectExpression = struct {
    statement: pguana.PlannedStatement,
    summary: *Capture,

    pub fn visit(self: *InspectExpression, node: pguana.Node) pguana.Error!pguana.Visit {
        self.summary.expression_nodes += 1;
        if (node.functionId() != null) self.summary.expression_functions += 1;
        if (node.cast(pguana.Constant) != null) self.summary.expression_constants += 1;
        if (node.cast(pguana.SubPlan)) |sub| {
            self.summary.walked_subplans += 1;
            _ = sub.testExpression();
            _ = try sub.arguments();
            if (try sub.plan(self.statement)) |resolved| {
                self.summary.walked_subplan_resolved += 1;
                _ = resolved.tag();
            }
        }
        return .descend;
    }
};

fn captureRun(args: *const pguana.ExecutorRunArgs) void {
    if (args.plannedStatement()) |statement| {
        if (capture_summary) |summary| {
            inspectStatement(statement, summary) catch |e| pguana.rethrow(e);
        }
    }
    args.nextGuarded() catch |e| pguana.rethrow(e);
}

fn inspectStatement(statement: pguana.PlannedStatement, summary: *Capture) !void {
    summary.statements += 1;
    summary.command = statement.commandType();
    summary.has_utility = statement.utility() != null;
    _ = statement.hasReturning();
    _ = statement.hasModifyingCte();
    _ = statement.canSetTag();
    _ = statement.parallelModeNeeded();
    _ = statement.planId();
    _ = statement.queryId();
    const root = statement.plan() orelse return;
    summary.root_tag = root.tag();
    summary.range_table_len = (try statement.rangeTable()).len();
    var count: CountPlan = .{};
    _ = try root.walk(&count);
    summary.main_plans = count.count;
    {
        const subplans = try statement.subplans();
        summary.subplan_slots = subplans.len();
        var index: usize = 0;
        while (index < subplans.len()) : (index += 1) {
            if (subplans.get(index) != null) summary.subplan_plans += 1;
        }
    }
    var inspect: InspectPlan = .{ .statement = statement, .summary = summary };
    _ = try statement.walk(&inspect);
    var expressions: InspectExpression = .{ .statement = statement, .summary = summary };
    _ = try statement.walkExpressions(&expressions);
}

fn runCaptured(conn: *pguana.Conn, sql: []const u8, summary: *Capture) !void {
    summary.* = .{};
    capture_summary = summary;
    defer capture_summary = null;
    pguana.hooks.executor_run.set(captureRun);
    defer pguana.hooks.executor_run.remove();
    var rows = try conn.query(sql, .{});
    while (rows.next()) {}
}

fn hasTargetType(summary: *const Capture, oid: pguana.TypeOid) bool {
    for (summary.target_types[0..summary.target_type_count]) |value| {
        if (value == oid) return true;
    }
    return false;
}

pub fn testRealPlans() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();

    var summary: Capture = .{};
    try runCaptured(
        &conn,
        "SELECT value, ord FROM generate_series(1, 3) WITH ORDINALITY AS g(value, ord) " ++
            "WHERE value > 1",
        &summary,
    );
    try testing.expectEqual(@as(usize, 1), summary.statements);
    try testing.expect(summary.command == .select);
    try testing.expect(!summary.has_utility);
    try testing.expect(summary.root_tag == .function_scan);
    try testing.expectEqual(@as(usize, 1), summary.function_scans);
    try testing.expectEqual(@as(usize, 1), summary.function_count);
    try testing.expectEqual(@as(usize, 1), summary.function_exprs);
    try testing.expect(summary.function_expr_type == .int4);
    try testing.expect(summary.function_ordinality);
    try testing.expect(summary.function_scan_relid > 0);
    try testing.expect(summary.target_entries >= 2);
    try testing.expect(summary.target_exprs >= 2);
    try testing.expect(summary.target_type_count >= 2);
    try testing.expect(hasTargetType(&summary, .int4));
    try testing.expect(hasTargetType(&summary, .int8));
    try testing.expect(summary.qual_count >= 1);
    try testing.expect(summary.expression_nodes > 0);
    try testing.expect(summary.expression_functions >= 1);
    try testing.expect(summary.expression_constants >= 1);
    try testing.expectEqual(summary.main_plans, summary.all_plans);
    try testing.expectEqual(@as(usize, 0), summary.subplan_slots);

    try runCaptured(
        &conn,
        "SELECT (SELECT max(g) FROM generate_series(1, 4) AS g) AS m",
        &summary,
    );
    try testing.expectEqual(@as(usize, 1), summary.statements);
    try testing.expect(summary.command == .select);
    try testing.expect(summary.subplan_slots >= 1);
    try testing.expect(summary.subplan_plans >= 1);
    try testing.expect(summary.init_plans >= 1);
    try testing.expect(summary.resolved_subplans >= 1);
    try testing.expect(summary.walked_subplans >= 1);
    try testing.expect(summary.walked_subplan_resolved >= 1);
    try testing.expect(summary.all_plans > summary.main_plans);
    try testing.expect(summary.function_scans >= 1);
    try testing.expect(summary.function_exprs >= 1);
    try testing.expect(summary.expression_functions >= 1);
    try testing.expect(summary.expression_constants >= 1);

    const table_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'pguana_lock_target'::regclass::oid",
        .{},
    )).?;
    try runCaptured(&conn, "SELECT * FROM pguana_lock_target", &summary);
    try testing.expectEqual(@as(usize, 1), summary.statements);
    try testing.expect(summary.command == .select);
    try testing.expect(summary.root_tag == .seq_scan);
    try testing.expect(summary.seq_scans >= 1);
    try testing.expect(summary.range_table_len >= 1);
    try testing.expectEqual(table_oid.value, summary.seq_relation_oid.?.value);
}

fn newNode(comptime T: type, tag: c_int) *T {
    const node_tag: c.NodeTag = @intCast(tag);
    return @ptrCast(@alignCast(c.newNode(@sizeOf(T), node_tag)));
}

fn asOpaque(value: anytype) ?*anyopaque {
    return @ptrCast(@alignCast(value));
}

fn pointerCell(value: ?*anyopaque) c.ListCell {
    var cell: c.ListCell = undefined;
    cell.ptr_value = value;
    return cell;
}

fn listTag() c.NodeTag {
    return @intCast(c.T_List);
}

fn seqScan(id: i32) *c.Plan {
    const scan: *c.SeqScan = newNode(c.SeqScan, c.T_SeqScan);
    scan.*.scan.plan.plan_node_id = @intCast(id);
    return @ptrCast(scan);
}

pub fn testSyntheticPlanTree() !void {
    const subquery_node: *c.SubqueryScan = newNode(c.SubqueryScan, c.T_SubqueryScan);
    subquery_node.*.scan.plan.plan_node_id = 3;
    subquery_node.*.subplan = @ptrCast(seqScan(4));

    const custom_node: *c.CustomScan = newNode(c.CustomScan, c.T_CustomScan);
    custom_node.*.scan.plan.plan_node_id = 2;
    custom_node.*.scan.plan.lefttree = @ptrCast(subquery_node);
    custom_node.*.custom_plans = c.list_make1_impl(listTag(), pointerCell(asOpaque(seqScan(5))));

    const merge_node: *c.MergeAppend = newNode(c.MergeAppend, c.T_MergeAppend);
    merge_node.*.plan.plan_node_id = 6;
    merge_node.*.mergeplans = c.list_make1_impl(listTag(), pointerCell(asOpaque(seqScan(7))));

    const bitmap_and_node: *c.BitmapAnd = newNode(c.BitmapAnd, c.T_BitmapAnd);
    bitmap_and_node.*.plan.plan_node_id = 8;
    bitmap_and_node.*.bitmapplans = c.list_make1_impl(listTag(), pointerCell(asOpaque(seqScan(9))));

    const bitmap_or_node: *c.BitmapOr = newNode(c.BitmapOr, c.T_BitmapOr);
    bitmap_or_node.*.plan.plan_node_id = 10;
    bitmap_or_node.*.bitmapplans = c.list_make1_impl(listTag(), pointerCell(asOpaque(seqScan(11))));

    const root_node: *c.Append = newNode(c.Append, c.T_Append);
    root_node.*.plan.plan_node_id = 1;
    root_node.*.appendplans = c.list_make2_impl(
        listTag(),
        pointerCell(asOpaque(custom_node)),
        pointerCell(asOpaque(merge_node)),
    );
    root_node.*.plan.righttree = @ptrCast(bitmap_and_node);
    root_node.*.plan.lefttree = @ptrCast(bitmap_or_node);

    const init_sub: *c.SubPlan = newNode(c.SubPlan, c.T_SubPlan);
    init_sub.*.plan_id = 1;
    init_sub.*.plan_name = null;
    init_sub.*.testexpr = null;
    init_sub.*.args = null;
    root_node.*.plan.initPlan = c.list_make1_impl(listTag(), pointerCell(asOpaque(init_sub)));

    const statement_node: *c.PlannedStmt = newNode(c.PlannedStmt, c.T_PlannedStmt);
    statement_node.*.planTree = @ptrCast(root_node);
    const null_cell: ?*anyopaque = null;
    statement_node.*.subplans = c.list_make2_impl(
        listTag(),
        pointerCell(asOpaque(seqScan(12))),
        pointerCell(null_cell),
    );

    const statement: pguana.PlannedStatement = .{ .raw = statement_node };
    const root_plan = statement.plan() orelse return error.MissingPlan;
    try testing.expect(root_plan.tag() == .append);
    try testing.expect(root_plan.is(pguana.Append));
    try testing.expect(root_plan.cast(pguana.FunctionScan) == null);

    const append = root_plan.cast(pguana.Append) orelse return error.ExpectedAppend;
    try testing.expectEqual(@as(i32, 1), append.plan().planNodeId());
    const append_children = try append.plans();
    try testing.expectEqual(@as(usize, 2), append_children.len());
    try testing.expectEqual(@as(i32, 2), append_children.get(0).?.planNodeId());
    try testing.expectEqual(@as(i32, 6), append_children.get(1).?.planNodeId());
    try testing.expect(append_children.get(2) == null);

    const custom_plan = append_children.get(0).?;
    const custom = custom_plan.cast(pguana.CustomScan) orelse return error.ExpectedCustomScan;
    try testing.expectEqual(@as(i32, 2), custom.plan().planNodeId());
    const custom_children = try custom.plans();
    try testing.expectEqual(@as(i32, 5), custom_children.get(0).?.planNodeId());
    try testing.expect((try custom.expressions()).isEmpty());
    const subquery_plan = custom_plan.left() orelse return error.ExpectedLeft;
    const subquery = subquery_plan.cast(pguana.SubqueryScan) orelse return error.ExpectedSubquery;
    try testing.expectEqual(@as(i32, 4), subquery.subplan().?.planNodeId());

    const merge = append_children.get(1).?.cast(pguana.MergeAppend) orelse
        return error.ExpectedMergeAppend;
    try testing.expectEqual(@as(i32, 7), (try merge.plans()).get(0).?.planNodeId());

    const bitmap_and = root_plan.right().?.cast(pguana.BitmapAnd) orelse
        return error.ExpectedBitmapAnd;
    try testing.expectEqual(@as(i32, 9), (try bitmap_and.plans()).get(0).?.planNodeId());
    const bitmap_or = root_plan.left().?.cast(pguana.BitmapOr) orelse
        return error.ExpectedBitmapOr;
    try testing.expectEqual(@as(i32, 11), (try bitmap_or.plans()).get(0).?.planNodeId());
    _ = root_plan.disabledNodes();
    _ = root_plan.startupCost();
    _ = root_plan.totalCost();
    _ = root_plan.planRows();
    _ = root_plan.planWidth();
    _ = root_plan.parallelAware();
    _ = root_plan.parallelSafe();
    _ = root_plan.asyncCapable();

    const init_plans = try root_plan.initPlans();
    try testing.expectEqual(@as(usize, 1), init_plans.len());
    const init_sub_view = init_plans.get(0) orelse return error.ExpectedSubPlan;
    try testing.expectEqual(@as(i32, 1), init_sub_view.planId());
    try testing.expect(init_sub_view.name() == null);
    try testing.expect(init_sub_view.testExpression() == null);
    try testing.expect((try init_sub_view.arguments()).isEmpty());
    const resolved = (try init_sub_view.plan(statement)) orelse return error.ExpectedSubPlanPlan;
    try testing.expectEqual(@as(i32, 12), resolved.planNodeId());

    const subplans = try statement.subplans();
    try testing.expectEqual(@as(usize, 2), subplans.len());
    try testing.expectEqual(@as(i32, 12), subplans.get(0).?.planNodeId());
    try testing.expect(subplans.get(1) == null);
    try testing.expectEqual(@as(i32, 12), (try statement.subplan(1)).?.planNodeId());
    try testing.expect(try statement.subplan(2) == null);
    try testing.expect(try statement.subplan(0) == null);
    try testing.expect(try statement.subplan(3) == null);
    var subplan_iterator = subplans.iterator();
    try testing.expectEqual(@as(i32, 12), subplan_iterator.next().?.planNodeId());
    try testing.expect(subplan_iterator.next() == null);

    const Collector = struct {
        const Self = @This();

        ids: [16]i32 = undefined,
        len: usize = 0,

        pub fn visit(self: *Self, plan: pguana.Plan) pguana.Error!pguana.Visit {
            self.ids[self.len] = plan.planNodeId();
            self.len += 1;
            return .descend;
        }
    };
    var collector: Collector = .{};
    try testing.expect(!try statement.walk(&collector));
    try testing.expectEqualSlices(
        i32,
        &.{ 1, 10, 11, 8, 9, 2, 3, 4, 5, 6, 7, 12 },
        collector.ids[0..collector.len],
    );

    const StopAtTwo = struct {
        const Self = @This();

        count: usize = 0,

        pub fn visit(self: *Self, plan: pguana.Plan) pguana.Error!pguana.Visit {
            _ = plan;
            self.count += 1;
            return if (self.count == 2) .stop else .descend;
        }
    };
    var stopper: StopAtTwo = .{};
    try testing.expect(try statement.walk(&stopper));
    try testing.expectEqual(@as(usize, 2), stopper.count);

    const NoExpressions = struct {
        const Self = @This();

        pub fn visit(_: *Self, _: pguana.Node) pguana.Error!pguana.Visit {
            return .descend;
        }
    };
    var none: NoExpressions = .{};
    try testing.expect(!try statement.walkExpressions(&none));
}
