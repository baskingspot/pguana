//! Borrowed views over PostgreSQL planned statements and plan trees.
//!
//! A `PlannedStatement` wraps the planner's output. `Plan` wraps any node in
//! its plan trees, and the node-specific views expose children of `Append`,
//! `MergeAppend`, `BitmapAnd`, `BitmapOr`, `SubqueryScan`, and `CustomScan`.
//! Function scans expose their `RangeTblFunction` expressions, `SubPlan` nodes
//! resolve their plan through `PlannedStatement.subplan`, and `SeqScan`
//! resolves its relation OID from the planned statement's range table.
//!
//! Views borrow PostgreSQL memory. They never allocate, copy, or modify a
//! plan. The plan must outlive the views; in an executor hook that is the
//! duration of the hook call.
//!
//! Traversal follows the generic `lefttree`/`righttree` children plus the
//! node-specific child lists PostgreSQL's plan-state walker follows:
//! `Append.appendplans`, `MergeAppend.mergeplans`, `BitmapAnd.bitmapplans`,
//! `BitmapOr.bitmapplans`, `SubqueryScan.subplan`, and
//! `CustomScan.custom_plans`. `PlannedStatement.walk` additionally walks every
//! non-null plan in `PlannedStmt.subplans`. Recursive plan traversal checks
//! PostgreSQL's stack depth through the guard, so an excessively deep plan
//! returns `error.PgError` instead of overflowing the Zig stack.
//!
//! Expressions are traversed separately. `Plan.walkExpressions` follows the
//! common `targetlist`, `qual`, and `initPlan` expressions, `FunctionScan`
//! function expressions, `CustomScan.custom_exprs`, and child plans. Use
//! `Expression.walk` on any expression returned by a target entry, function
//! scan, `SubPlan`, or expression list.
//!
//! Exclusions: only fields shared by PostgreSQL 18 and 19 are interpreted.
//! Version-specific fields (such as `SubPlan.isInitPlan`,
//! `PlannedStmt.planOrigin`, `Append.child_append_relid_sets`, and
//! `ModifyTable.onConflictLockStrength`), permission lists, row marks,
//! partition pruning data, FDW private state, and node-specific expression
//! fields such as join clauses, index quals, values lists, and Result
//! one-time filters remain accessible through `raw` only.

const std = @import("std");

const c = @import("pguana_c");

const err = @import("err.zig");
const executor = @import("executor.zig");
const guard = @import("guard.zig");
const nodes = @import("nodes.zig");
const Expression = nodes.Expression;
const List = nodes.List;
const Node = nodes.Node;
const NodeTag = nodes.NodeTag;
const Visit = nodes.Visit;
const Oid = @import("types.zig").Oid;

fn optional(comptime T: type, ptr: anytype) ?*T {
    if (ptr == null) return null;
    return @ptrCast(ptr);
}

fn listPointer(ptr: anytype) ?*c.List {
    if (ptr == null) return null;
    return @ptrCast(ptr);
}

fn spanText(ptr: anytype) ?[]const u8 {
    if (ptr == null) return null;
    const text: [*:0]const u8 = @ptrCast(ptr);
    return std.mem.span(text);
}

fn planView(ptr: anytype) Plan {
    return .{ .raw = @ptrCast(@alignCast(ptr)) };
}

/// A borrowed PostgreSQL `PlannedStmt`. Accessors read the fields shared by
/// PostgreSQL 18 and 19; version-specific fields stay on `raw`.
pub const PlannedStatement = struct {
    raw: *c.PlannedStmt,
    pub const node_tag: NodeTag = .planned;

    /// The command type of the planned statement.
    pub fn commandType(self: PlannedStatement) nodes.Command {
        return @fromBackingInt(self.raw.commandType);
    }

    /// True for `INSERT`, `UPDATE`, `DELETE`, or `MERGE` with `RETURNING`.
    pub fn hasReturning(self: PlannedStatement) bool {
        return self.raw.hasReturning;
    }

    /// True when the statement contains a data-modifying CTE.
    pub fn hasModifyingCte(self: PlannedStatement) bool {
        return self.raw.hasModifyingCTE;
    }

    /// True when PostgreSQL sets the command tag from this statement.
    pub fn canSetTag(self: PlannedStatement) bool {
        return self.raw.canSetTag;
    }

    /// True when parallel mode is required to execute the plan.
    pub fn parallelModeNeeded(self: PlannedStatement) bool {
        return self.raw.parallelModeNeeded;
    }

    /// The planner-assigned plan identifier.
    pub fn planId(self: PlannedStatement) i64 {
        return self.raw.planId;
    }

    /// The query identifier, or zero when not computed.
    pub fn queryId(self: PlannedStatement) i64 {
        return self.raw.queryId;
    }

    /// The utility statement for a utility command, or null for a planned
    /// query. Utility statements have no main plan tree.
    pub fn utility(self: PlannedStatement) ?Node {
        const ptr = optional(c.Node, self.raw.utilityStmt) orelse return null;
        return .{ .raw = ptr };
    }

    /// The main plan tree, or null for a utility statement. Borrows the
    /// planned statement.
    pub fn plan(self: PlannedStatement) ?Plan {
        const ptr = optional(c.Plan, self.raw.planTree) orelse return null;
        return .{ .raw = ptr };
    }

    /// The planned statement's range table entries, checked as
    /// `RangeTblEntry` nodes. Scan nodes index this list by 1-based
    /// `scanrelid`. Borrows the planned statement.
    pub fn rangeTable(self: PlannedStatement) err.Error!List(executor.RangeTableEntry) {
        return List(executor.RangeTableEntry).init(listPointer(self.raw.rtable));
    }

    /// The borrowed `PlannedStmt.subplans` list. The list can contain null
    /// slots; use `len()` and `get(index)` when `SubPlan.plan_id` indexes
    /// matter. `iterator()` skips null slots.
    pub fn subplans(self: PlannedStatement) err.Error!PlanList {
        return PlanList.init(listPointer(self.raw.subplans));
    }

    /// Resolve a `SubPlan.plan_id` (a 1-based index into `subplans`). Returns
    /// null for a non-positive index, an out-of-range index, or a null slot.
    /// The returned plan borrows this statement.
    pub fn subplan(self: PlannedStatement, plan_id: i32) err.Error!?Plan {
        if (plan_id <= 0) return null;
        const subplans_list = try self.subplans();
        return subplans_list.get(@intCast(plan_id - 1));
    }

    /// Visit the main plan tree and every non-null plan in `subplans` in
    /// preorder. The visitor must expose
    /// `pub fn visit(self: *T, plan: Plan) pguana.Error!pguana.Visit`.
    /// Returns true when the visitor stops early. Errors propagate directly.
    pub fn walk(self: PlannedStatement, visitor: anytype) err.Error!bool {
        if (self.plan()) |root| {
            if (try root.walk(visitor)) return true;
        }
        const subplans_list = try self.subplans();
        var iterator = subplans_list.iterator();
        while (iterator.next()) |subplan_plan| {
            if (try subplan_plan.walk(visitor)) return true;
        }
        return false;
    }

    /// Visit expressions in the main plan tree and every non-null subplan in
    /// the same order as `walk`. The visitor receives `pguana.Node` and uses
    /// the `Expression.walk` contract. Returns true when stopped early.
    pub fn walkExpressions(self: PlannedStatement, visitor: anytype) err.Error!bool {
        if (self.plan()) |root| {
            if (try root.walkExpressions(visitor)) return true;
        }
        const subplans_list = try self.subplans();
        var iterator = subplans_list.iterator();
        while (iterator.next()) |subplan_plan| {
            if (try subplan_plan.walkExpressions(visitor)) return true;
        }
        return false;
    }
};

/// A borrowed PostgreSQL `Plan` node: the common fields of every plan node,
/// generic children, expressions, and checked casts to typed node views.
pub const Plan = struct {
    raw: *c.Plan,

    /// The concrete plan node tag.
    pub fn tag(self: Plan) NodeTag {
        return @fromBackingInt(self.raw.type);
    }

    /// The number of disabled plan nodes.
    pub fn disabledNodes(self: Plan) i32 {
        return @intCast(self.raw.disabled_nodes);
    }

    /// Estimated cost before returning the first row.
    pub fn startupCost(self: Plan) f64 {
        return self.raw.startup_cost;
    }

    /// Estimated total cost.
    pub fn totalCost(self: Plan) f64 {
        return self.raw.total_cost;
    }

    /// Estimated number of result rows.
    pub fn planRows(self: Plan) f64 {
        return self.raw.plan_rows;
    }

    /// Estimated average result row width in bytes.
    pub fn planWidth(self: Plan) i32 {
        return @intCast(self.raw.plan_width);
    }

    /// True when the node is parallel-aware.
    pub fn parallelAware(self: Plan) bool {
        return self.raw.parallel_aware;
    }

    /// True when the node is parallel-safe.
    pub fn parallelSafe(self: Plan) bool {
        return self.raw.parallel_safe;
    }

    /// True when the node is asynchronous-capable.
    pub fn asyncCapable(self: Plan) bool {
        return self.raw.async_capable;
    }

    /// The plan node's unique identifier within the plan trees.
    pub fn planNodeId(self: Plan) i32 {
        return @intCast(self.raw.plan_node_id);
    }

    /// The outer (left) input plan, or null. Borrows the plan tree.
    pub fn left(self: Plan) ?Plan {
        const ptr = optional(c.Plan, self.raw.lefttree) orelse return null;
        return .{ .raw = ptr };
    }

    /// The inner (right) input plan, or null. Borrows the plan tree.
    pub fn right(self: Plan) ?Plan {
        const ptr = optional(c.Plan, self.raw.righttree) orelse return null;
        return .{ .raw = ptr };
    }

    /// The node's init plans as `SubPlan` expressions. Resolve each plan tree
    /// with `SubPlan.plan(planned_statement)`. Borrows the plan tree.
    pub fn initPlans(self: Plan) err.Error!List(SubPlan) {
        return List(SubPlan).init(listPointer(self.raw.initPlan));
    }

    /// The node's target list of `TargetEntry` nodes. Borrows the plan tree.
    pub fn targetList(self: Plan) err.Error!List(TargetEntry) {
        return List(TargetEntry).init(listPointer(self.raw.targetlist));
    }

    /// The node's implicitly-ANDed qual expressions. Borrows the plan tree.
    pub fn qual(self: Plan) err.Error!ExpressionList {
        return ExpressionList.init(listPointer(self.raw.qual));
    }

    /// True when this plan node has type `T`.
    pub fn is(self: Plan, comptime T: type) bool {
        if (!@hasDecl(T, "node_tag")) {
            @compileError("pguana: plan view type must declare node_tag");
        }
        return self.tag() == T.node_tag;
    }

    /// Check the plan tag and return the typed view, or null for another node
    /// kind. The view borrows the plan tree.
    pub fn cast(self: Plan, comptime T: type) ?T {
        if (!@hasDecl(T, "node_tag")) {
            @compileError("pguana: plan view type must declare node_tag");
        }
        if (self.tag() != T.node_tag) return null;
        return .{ .raw = @ptrCast(@alignCast(self.raw)) };
    }

    /// Visit this node and its structural children in preorder. Generic left
    /// and right children come first, then the node-specific children of
    /// `Append`, `MergeAppend`, `BitmapAnd`, `BitmapOr`, `SubqueryScan`, and
    /// `CustomScan`. Init-plan and other `SubPlan` expressions are resolved by
    /// `PlannedStatement.walk`. The visitor must expose
    /// `pub fn visit(self: *T, plan: Plan) pguana.Error!pguana.Visit`.
    pub fn walk(self: Plan, visitor: anytype) err.Error!bool {
        if (c.stack_is_too_deep()) try guard.call(c.check_stack_depth, .{});
        const action = try visitor.visit(self);
        if (action == .stop) return true;
        return self.walkChildren(visitor, .plans);
    }

    /// Visit expressions attached to this plan and its structural children in
    /// preorder: target-list expressions, qual expressions, init-plan
    /// `SubPlan` expressions, `FunctionScan` function expressions, and
    /// `CustomScan.custom_exprs`, followed by child plans. The visitor receives
    /// `pguana.Node` with the `Expression.walk` contract. Other node-specific
    /// expression fields are excluded; see the module documentation.
    pub fn walkExpressions(self: Plan, visitor: anytype) err.Error!bool {
        if (c.stack_is_too_deep()) try guard.call(c.check_stack_depth, .{});
        var target = try self.targetList();
        var entries = target.iterator();
        while (entries.next()) |entry| {
            const expr = entry.expression() orelse continue;
            if (try expr.walk(visitor)) return true;
        }
        const quals = try self.qual();
        if (try quals.walk(visitor)) return true;
        var init_plans = try self.initPlans();
        var init_iterator = init_plans.iterator();
        while (init_iterator.next()) |sub| {
            const expr: Expression = .{ .raw = @ptrCast(@alignCast(sub.raw)) };
            if (try expr.walk(visitor)) return true;
        }
        if (self.cast(FunctionScan)) |scan| {
            var functions = try scan.functions();
            var function_iterator = functions.iterator();
            while (function_iterator.next()) |function| {
                const expr = function.expression() orelse continue;
                if (try expr.walk(visitor)) return true;
            }
        }
        if (self.cast(CustomScan)) |scan| {
            const expressions = try scan.expressions();
            if (try expressions.walk(visitor)) return true;
        }
        return self.walkChildren(visitor, .expressions);
    }

    const WalkMode = enum { plans, expressions };

    fn walkChildren(self: Plan, visitor: anytype, comptime mode: WalkMode) err.Error!bool {
        if (self.left()) |child| {
            if (try walkChild(child, visitor, mode)) return true;
        }
        if (self.right()) |child| {
            if (try walkChild(child, visitor, mode)) return true;
        }
        switch (self.tag()) {
            .append => {
                const append = self.cast(Append) orelse return false;
                if (try walkPlanList(try append.plans(), visitor, mode)) return true;
            },
            .merge_append => {
                const append = self.cast(MergeAppend) orelse return false;
                if (try walkPlanList(try append.plans(), visitor, mode)) return true;
            },
            .bitmap_and => {
                const scan = self.cast(BitmapAnd) orelse return false;
                if (try walkPlanList(try scan.plans(), visitor, mode)) return true;
            },
            .bitmap_or => {
                const scan = self.cast(BitmapOr) orelse return false;
                if (try walkPlanList(try scan.plans(), visitor, mode)) return true;
            },
            .subquery_scan => {
                const scan = self.cast(SubqueryScan) orelse return false;
                if (scan.subplan()) |child| {
                    if (try walkChild(child, visitor, mode)) return true;
                }
            },
            .custom_scan => {
                const scan = self.cast(CustomScan) orelse return false;
                if (try walkPlanList(try scan.plans(), visitor, mode)) return true;
            },
            else => {},
        }
        return false;
    }
};

fn walkChild(child: Plan, visitor: anytype, comptime mode: Plan.WalkMode) err.Error!bool {
    return switch (mode) {
        .plans => child.walk(visitor),
        .expressions => child.walkExpressions(visitor),
    };
}

fn walkPlanList(
    plans: PlanList,
    visitor: anytype,
    comptime mode: Plan.WalkMode,
) err.Error!bool {
    var iterator = plans.iterator();
    while (iterator.next()) |child| {
        if (try walkChild(child, visitor, mode)) return true;
    }
    return false;
}

/// A borrowed PostgreSQL `List` of `Plan` pointers. Empty lists are null in
/// PostgreSQL. `get(i)` returns null for an out-of-range index or a null
/// pointer cell; `iterator()` skips null cells. Unlike `pguana.List`, plan
/// nodes have no single node tag, so only the list tag is checked.
pub const PlanList = struct {
    raw: ?*c.List,

    /// Wrap a borrowed list. Raises `internal_error` when the list tag is not
    /// a PostgreSQL `List`.
    pub fn init(raw: ?*c.List) err.Error!PlanList {
        if (raw) |list| {
            const tag: NodeTag = @fromBackingInt(list.type);
            if (tag != .list) {
                return err.raise(
                    .internal_error,
                    "PostgreSQL list tag does not match a plan list",
                    .{},
                );
            }
        }
        return .{ .raw = raw };
    }

    pub fn len(self: PlanList) usize {
        const list = self.raw orelse return 0;
        if (list.length <= 0) return 0;
        return @intCast(list.length);
    }

    pub fn isEmpty(self: PlanList) bool {
        return self.len() == 0;
    }

    /// Return the plan at `index`, or null when out of range or the cell is
    /// null.
    pub fn get(self: PlanList, index: usize) ?Plan {
        const list = self.raw orelse return null;
        if (index >= self.len()) return null;
        const ptr = list.elements[index].ptr_value orelse return null;
        return .{ .raw = @ptrCast(@alignCast(ptr)) };
    }

    /// Iterate borrowed child plans in list order, skipping null cells.
    pub fn iterator(self: PlanList) Iterator {
        return .{ .list = self, .index = 0 };
    }

    pub const Iterator = struct {
        list: PlanList,
        index: usize,

        /// Return the next borrowed plan, or null at the end.
        pub fn next(self: *Iterator) ?Plan {
            while (self.index < self.list.len()) {
                const index = self.index;
                self.index += 1;
                if (self.list.get(index)) |plan| return plan;
            }
            return null;
        }
    };
};

/// A borrowed PostgreSQL list of analyzed expressions. Use `get` or
/// `iterator` for `Expression` views, or `walk` to walk every expression with
/// `Expression.walk`.
pub const ExpressionList = struct {
    list: List(Node),

    /// Wrap a borrowed list. Raises `internal_error` when the list tag is not
    /// a PostgreSQL `List`.
    pub fn init(raw: ?*c.List) err.Error!ExpressionList {
        return .{ .list = try List(Node).init(raw) };
    }

    pub fn len(self: ExpressionList) usize {
        return self.list.len();
    }

    pub fn isEmpty(self: ExpressionList) bool {
        return self.list.isEmpty();
    }

    /// Return the expression at `index`, or null when out of range or the cell
    /// is null.
    pub fn get(self: ExpressionList, index: usize) ?Expression {
        const node = self.list.get(index) orelse return null;
        return .{ .raw = node.raw };
    }

    /// Iterate expressions in list order, skipping null cells.
    pub fn iterator(self: ExpressionList) Iterator {
        return .{ .list = self.list.iterator() };
    }

    /// Walk each expression in order with the visitor contract of
    /// `Expression.walk`. Returns true when the visitor stops early.
    pub fn walk(self: ExpressionList, visitor: anytype) err.Error!bool {
        var it = self.iterator();
        while (it.next()) |expr| {
            if (try expr.walk(visitor)) return true;
        }
        return false;
    }

    pub const Iterator = struct {
        list: List(Node).Iterator,

        /// Return the next borrowed expression, or null at the end.
        pub fn next(self: *Iterator) ?Expression {
            const node = self.list.next() orelse return null;
            return .{ .raw = node.raw };
        }
    };
};

/// A borrowed `TargetEntry` from a plan target list.
pub const TargetEntry = struct {
    raw: *c.TargetEntry,
    pub const node_tag: NodeTag = .target_entry;

    /// The entry's expression, or null when PostgreSQL left it empty.
    /// Borrows the plan tree.
    pub fn expression(self: TargetEntry) ?Expression {
        const expr = self.raw.expr;
        if (expr == null) return null;
        return .{ .raw = @ptrCast(@alignCast(expr)) };
    }

    /// The output column name, or null when unnamed. Borrows the plan tree.
    pub fn name(self: TargetEntry) ?[]const u8 {
        return spanText(self.raw.resname);
    }

    /// The 1-based output column number.
    pub fn resno(self: TargetEntry) i16 {
        return @intCast(self.raw.resno);
    }

    /// True when the entry is not emitted as an output column.
    pub fn resjunk(self: TargetEntry) bool {
        return self.raw.resjunk;
    }
};

/// A borrowed `RangeTblFunction` from `FunctionScan.functions`.
pub const RangeTblFunction = struct {
    raw: *c.RangeTblFunction,
    pub const node_tag: NodeTag = .range_tbl_function;

    /// The analyzed function-call expression, or null. Borrows the plan tree.
    pub fn expression(self: RangeTblFunction) ?Expression {
        const expr = self.raw.funcexpr;
        if (expr == null) return null;
        return .{ .raw = @ptrCast(expr) };
    }

    /// Number of columns this function contributes to the range table entry.
    pub fn columnCount(self: RangeTblFunction) i32 {
        return @intCast(self.raw.funccolcount);
    }
};

/// A borrowed `SubPlan` expression. Its `plan_id` indexes the owning
/// statement's `subplans` list from 1.
pub const SubPlan = struct {
    raw: *c.SubPlan,
    pub const node_tag: NodeTag = .sub_plan;

    /// The 1-based index into `PlannedStatement.subplans`.
    pub fn planId(self: SubPlan) i32 {
        return @intCast(self.raw.plan_id);
    }

    /// The planner-assigned name for EXPLAIN and debugging, or null. Borrows
    /// the plan tree.
    pub fn name(self: SubPlan) ?[]const u8 {
        return spanText(self.raw.plan_name);
    }

    /// The combining expression, or null. `Expression.walk` also visits its
    /// children. Borrows the plan tree.
    pub fn testExpression(self: SubPlan) ?Expression {
        const expr = self.raw.testexpr;
        if (expr == null) return null;
        return .{ .raw = @ptrCast(expr) };
    }

    /// The expressions passed to the subplan's parameters. Borrows the plan
    /// tree.
    pub fn arguments(self: SubPlan) err.Error!ExpressionList {
        return ExpressionList.init(listPointer(self.raw.args));
    }

    /// Resolve this `SubPlan`'s plan tree through its owning statement.
    /// Returns null when the id is out of range or the slot is null. Borrows
    /// the statement's plan tree.
    pub fn plan(self: SubPlan, statement: PlannedStatement) err.Error!?Plan {
        return statement.subplan(self.planId());
    }
};

/// A borrowed `SeqScan` plan node. Use `relationOid` to resolve its target
/// relation from the owning statement's planned range table.
pub const SeqScan = struct {
    raw: *c.SeqScan,
    pub const node_tag: NodeTag = .seq_scan;

    /// The underlying common `Plan` view.
    pub fn plan(self: SeqScan) Plan {
        return planView(self.raw);
    }

    /// The 1-based index into `PlannedStatement.rangeTable`.
    pub fn scanRelId(self: SeqScan) u32 {
        return @intCast(self.raw.scan.scanrelid);
    }

    /// Resolve the scanned relation OID from the owning statement's range
    /// table. Returns null when `scanrelid` is zero/out of range or the entry
    /// is not a relation.
    pub fn relationOid(self: SeqScan, statement: PlannedStatement) err.Error!?Oid {
        const index = self.raw.scan.scanrelid;
        if (index == 0) return null;
        const range_table = try statement.rangeTable();
        const entry = range_table.get(index - 1) orelse return null;
        if (entry.kind() != .relation) return null;
        return entry.relation();
    }
};

/// A borrowed `FunctionScan` plan node.
pub const FunctionScan = struct {
    raw: *c.FunctionScan,
    pub const node_tag: NodeTag = .function_scan;

    /// The underlying common `Plan` view.
    pub fn plan(self: FunctionScan) Plan {
        return planView(self.raw);
    }

    /// The range table index of the scanned function relation.
    pub fn scanRelId(self: FunctionScan) u32 {
        return @intCast(self.raw.scan.scanrelid);
    }

    /// The range table functions in source order. Borrows the plan tree.
    pub fn functions(self: FunctionScan) err.Error!List(RangeTblFunction) {
        return List(RangeTblFunction).init(listPointer(self.raw.functions));
    }

    /// True for `WITH ORDINALITY`.
    pub fn ordinality(self: FunctionScan) bool {
        return self.raw.funcordinality;
    }
};

/// A borrowed `Append` plan node. Its children are in `appendplans`, not
/// `lefttree`/`righttree`.
pub const Append = struct {
    raw: *c.Append,
    pub const node_tag: NodeTag = .append;

    pub fn plan(self: Append) Plan {
        return planView(self.raw);
    }

    pub fn plans(self: Append) err.Error!PlanList {
        return PlanList.init(listPointer(self.raw.appendplans));
    }
};

/// A borrowed `MergeAppend` plan node.
pub const MergeAppend = struct {
    raw: *c.MergeAppend,
    pub const node_tag: NodeTag = .merge_append;

    pub fn plan(self: MergeAppend) Plan {
        return planView(self.raw);
    }

    pub fn plans(self: MergeAppend) err.Error!PlanList {
        return PlanList.init(listPointer(self.raw.mergeplans));
    }
};

/// A borrowed `BitmapAnd` plan node.
pub const BitmapAnd = struct {
    raw: *c.BitmapAnd,
    pub const node_tag: NodeTag = .bitmap_and;

    pub fn plan(self: BitmapAnd) Plan {
        return planView(self.raw);
    }

    pub fn plans(self: BitmapAnd) err.Error!PlanList {
        return PlanList.init(listPointer(self.raw.bitmapplans));
    }
};

/// A borrowed `BitmapOr` plan node.
pub const BitmapOr = struct {
    raw: *c.BitmapOr,
    pub const node_tag: NodeTag = .bitmap_or;

    pub fn plan(self: BitmapOr) Plan {
        return planView(self.raw);
    }

    pub fn plans(self: BitmapOr) err.Error!PlanList {
        return PlanList.init(listPointer(self.raw.bitmapplans));
    }
};

/// A borrowed `SubqueryScan` plan node. Its subplan is in `subplan`, not
/// `lefttree`.
pub const SubqueryScan = struct {
    raw: *c.SubqueryScan,
    pub const node_tag: NodeTag = .subquery_scan;

    pub fn plan(self: SubqueryScan) Plan {
        return planView(self.raw);
    }

    /// The scanned subplan, or null.
    pub fn subplan(self: SubqueryScan) ?Plan {
        const ptr = optional(c.Plan, self.raw.subplan) orelse return null;
        return .{ .raw = ptr };
    }
};

/// A borrowed `CustomScan` plan node. Its child plans are in `custom_plans`;
/// the expressions it may evaluate are in `custom_exprs`.
pub const CustomScan = struct {
    raw: *c.CustomScan,
    pub const node_tag: NodeTag = .custom_scan;

    pub fn plan(self: CustomScan) Plan {
        return planView(self.raw);
    }

    pub fn plans(self: CustomScan) err.Error!PlanList {
        return PlanList.init(listPointer(self.raw.custom_plans));
    }

    pub fn expressions(self: CustomScan) err.Error!ExpressionList {
        return ExpressionList.init(listPointer(self.raw.custom_exprs));
    }
};
