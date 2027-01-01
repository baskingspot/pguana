//! Typed views over PostgreSQL raw parse nodes and a borrowed typed list.
//!
//! Nodes and lists belong to the memory context that produced them. These
//! wrappers borrow those objects; they do not free or copy them.

const std = @import("std");
const mem = std.mem;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const LockMode = @import("lock.zig").LockMode;
const namespace = @import("namespace.zig");
const RangeVar = namespace.RangeVar;
const ObjectClass = @import("oid.zig").ObjectClass;
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");

fn castNode(comptime T: type, ptr: anytype) ?T {
    const node = Node.fromC(ptr) orelse return null;
    return node.cast(T);
}

fn requiredRangeVar(ptr: anytype) err.Error!RangeVar {
    return castNode(RangeVar, ptr) orelse err.raise(
        .internal_error,
        "PostgreSQL statement is missing its relation target",
        .{},
    );
}

fn spanText(ptr: anytype) ?[]const u8 {
    if (ptr == null) return null;
    const text: [*:0]const u8 = @ptrCast(ptr);
    return mem.span(text);
}

fn requiredText(ptr: anytype, message: []const u8) err.Error![]const u8 {
    return spanText(ptr) orelse err.raise(.internal_error, message, .{});
}

/// A PostgreSQL `NodeTag`, named for the statement and raw parse node kinds
/// pguana exposes. Non-exhaustive: tags added by a future server still decode.
pub const NodeTag = enum(u32) {
    invalid = c.T_Invalid,
    query = c.T_Query,
    function_call = c.T_FuncExpr,
    operator_call = c.T_OpExpr,
    aggregate = c.T_Aggref,
    window_function = c.T_WindowFunc,
    scalar_array_op = c.T_ScalarArrayOpExpr,
    distinct_expr = c.T_DistinctExpr,
    null_if = c.T_NullIfExpr,
    collate_expr = c.T_CollateExpr,
    constant = c.T_Const,
    variable = c.T_Var,
    parameter = c.T_Param,
    coerce_to_domain = c.T_CoerceToDomain,
    coerce_via_io = c.T_CoerceViaIO,
    relabel_type = c.T_RelabelType,
    array_coerce = c.T_ArrayCoerceExpr,
    convert_rowtype = c.T_ConvertRowtypeExpr,
    case_expr = c.T_CaseExpr,
    coalesce = c.T_CoalesceExpr,
    min_max = c.T_MinMaxExpr,
    row_expr = c.T_RowExpr,
    array_expr = c.T_ArrayExpr,
    field_select = c.T_FieldSelect,
    subscript = c.T_SubscriptingRef,
    sub_plan = c.T_SubPlan,
    target_entry = c.T_TargetEntry,
    range_tbl_function = c.T_RangeTblFunction,
    a_const = c.T_A_Const,
    column_ref = c.T_ColumnRef,
    type_cast = c.T_TypeCast,
    integer = c.T_Integer,
    float = c.T_Float,
    boolean = c.T_Boolean,
    bit_string = c.T_BitString,
    column_def = c.T_ColumnDef,
    constraint = c.T_Constraint,
    table_like_clause = c.T_TableLikeClause,
    partition_elem = c.T_PartitionElem,
    partition_spec = c.T_PartitionSpec,
    partition_bound_spec = c.T_PartitionBoundSpec,
    partition_cmd = c.T_PartitionCmd,
    alter_table_cmd = c.T_AlterTableCmd,
    def_elem = c.T_DefElem,
    string = c.T_String,
    object_with_args = c.T_ObjectWithArgs,
    type_name = c.T_TypeName,
    role_spec = c.T_RoleSpec,
    stats_elem = c.T_StatsElem,
    range_table_entry = c.T_RangeTblEntry,
    range_table_permission_info = c.T_RTEPermissionInfo,
    range_var = c.T_RangeVar,
    list = c.T_List,
    int_list = c.T_IntList,
    oid_list = c.T_OidList,
    xid_list = c.T_XidList,
    alter_collation = c.T_AlterCollationStmt,
    alter_database_refresh_coll = c.T_AlterDatabaseRefreshCollStmt,
    alter_database_set = c.T_AlterDatabaseSetStmt,
    alter_database = c.T_AlterDatabaseStmt,
    alter_default_privileges = c.T_AlterDefaultPrivilegesStmt,
    alter_domain = c.T_AlterDomainStmt,
    alter_enum = c.T_AlterEnumStmt,
    alter_event_trig = c.T_AlterEventTrigStmt,
    alter_extension_contents = c.T_AlterExtensionContentsStmt,
    alter_extension = c.T_AlterExtensionStmt,
    alter_fdw = c.T_AlterFdwStmt,
    alter_foreign_server = c.T_AlterForeignServerStmt,
    alter_function = c.T_AlterFunctionStmt,
    alter_object_depends = c.T_AlterObjectDependsStmt,
    alter_object_schema = c.T_AlterObjectSchemaStmt,
    alter_op_family = c.T_AlterOpFamilyStmt,
    alter_operator = c.T_AlterOperatorStmt,
    alter_owner = c.T_AlterOwnerStmt,
    alter_policy = c.T_AlterPolicyStmt,
    alter_publication = c.T_AlterPublicationStmt,
    publication_table = c.T_PublicationTable,
    publication_obj_spec = c.T_PublicationObjSpec,
    alter_role_set = c.T_AlterRoleSetStmt,
    alter_role = c.T_AlterRoleStmt,
    alter_seq = c.T_AlterSeqStmt,
    alter_stats = c.T_AlterStatsStmt,
    alter_subscription = c.T_AlterSubscriptionStmt,
    alter_system = c.T_AlterSystemStmt,
    alter_ts_configuration = c.T_AlterTSConfigurationStmt,
    alter_ts_dictionary = c.T_AlterTSDictionaryStmt,
    alter_table_move_all = c.T_AlterTableMoveAllStmt,
    alter_tablespace_options = c.T_AlterTableSpaceOptionsStmt,
    alter_table = c.T_AlterTableStmt,
    alter_type = c.T_AlterTypeStmt,
    alter_user_mapping = c.T_AlterUserMappingStmt,
    call = c.T_CallStmt,
    checkpoint = c.T_CheckPointStmt,
    close_portal = c.T_ClosePortalStmt,
    comment = c.T_CommentStmt,
    composite_type = c.T_CompositeTypeStmt,
    constraints_set = c.T_ConstraintsSetStmt,
    copy = c.T_CopyStmt,
    create_am = c.T_CreateAmStmt,
    create_cast = c.T_CreateCastStmt,
    create_conversion = c.T_CreateConversionStmt,
    create_domain = c.T_CreateDomainStmt,
    create_enum = c.T_CreateEnumStmt,
    create_event_trig = c.T_CreateEventTrigStmt,
    create_extension = c.T_CreateExtensionStmt,
    create_fdw = c.T_CreateFdwStmt,
    create_foreign_server = c.T_CreateForeignServerStmt,
    create_foreign_table = c.T_CreateForeignTableStmt,
    create_function = c.T_CreateFunctionStmt,
    create_op_class = c.T_CreateOpClassStmt,
    create_op_family = c.T_CreateOpFamilyStmt,
    create_plang = c.T_CreatePLangStmt,
    create_policy = c.T_CreatePolicyStmt,
    create_publication = c.T_CreatePublicationStmt,
    create_range = c.T_CreateRangeStmt,
    create_role = c.T_CreateRoleStmt,
    create_schema = c.T_CreateSchemaStmt,
    create_seq = c.T_CreateSeqStmt,
    create_stats = c.T_CreateStatsStmt,
    create = c.T_CreateStmt,
    create_subscription = c.T_CreateSubscriptionStmt,
    create_table_as = c.T_CreateTableAsStmt,
    create_tablespace = c.T_CreateTableSpaceStmt,
    create_transform = c.T_CreateTransformStmt,
    create_trig = c.T_CreateTrigStmt,
    create_user_mapping = c.T_CreateUserMappingStmt,
    createdb = c.T_CreatedbStmt,
    deallocate = c.T_DeallocateStmt,
    declare_cursor = c.T_DeclareCursorStmt,
    define = c.T_DefineStmt,
    delete = c.T_DeleteStmt,
    discard = c.T_DiscardStmt,
    do = c.T_DoStmt,
    drop_owned = c.T_DropOwnedStmt,
    drop_role = c.T_DropRoleStmt,
    drop = c.T_DropStmt,
    drop_subscription = c.T_DropSubscriptionStmt,
    drop_tablespace = c.T_DropTableSpaceStmt,
    drop_user_mapping = c.T_DropUserMappingStmt,
    dropdb = c.T_DropdbStmt,
    execute = c.T_ExecuteStmt,
    explain = c.T_ExplainStmt,
    fetch = c.T_FetchStmt,
    grant_role = c.T_GrantRoleStmt,
    grant = c.T_GrantStmt,
    import_foreign_schema = c.T_ImportForeignSchemaStmt,
    index = c.T_IndexStmt,
    insert = c.T_InsertStmt,
    listen = c.T_ListenStmt,
    load = c.T_LoadStmt,
    lock = c.T_LockStmt,
    merge = c.T_MergeStmt,
    notify = c.T_NotifyStmt,
    pl_assign = c.T_PLAssignStmt,
    planned = c.T_PlannedStmt,
    result = c.T_Result,
    project_set = c.T_ProjectSet,
    modify_table = c.T_ModifyTable,
    append = c.T_Append,
    merge_append = c.T_MergeAppend,
    recursive_union = c.T_RecursiveUnion,
    bitmap_and = c.T_BitmapAnd,
    bitmap_or = c.T_BitmapOr,
    seq_scan = c.T_SeqScan,
    sample_scan = c.T_SampleScan,
    index_scan = c.T_IndexScan,
    index_only_scan = c.T_IndexOnlyScan,
    bitmap_index_scan = c.T_BitmapIndexScan,
    bitmap_heap_scan = c.T_BitmapHeapScan,
    tid_scan = c.T_TidScan,
    tid_range_scan = c.T_TidRangeScan,
    subquery_scan = c.T_SubqueryScan,
    function_scan = c.T_FunctionScan,
    values_scan = c.T_ValuesScan,
    table_func_scan = c.T_TableFuncScan,
    cte_scan = c.T_CteScan,
    named_tuplestore_scan = c.T_NamedTuplestoreScan,
    work_table_scan = c.T_WorkTableScan,
    foreign_scan = c.T_ForeignScan,
    custom_scan = c.T_CustomScan,
    nest_loop = c.T_NestLoop,
    merge_join = c.T_MergeJoin,
    hash_join = c.T_HashJoin,
    material = c.T_Material,
    memoize = c.T_Memoize,
    sort = c.T_Sort,
    incremental_sort = c.T_IncrementalSort,
    group = c.T_Group,
    agg = c.T_Agg,
    window_agg = c.T_WindowAgg,
    unique = c.T_Unique,
    gather = c.T_Gather,
    gather_merge = c.T_GatherMerge,
    hash = c.T_Hash,
    set_op = c.T_SetOp,
    lock_rows = c.T_LockRows,
    limit = c.T_Limit,
    prepare = c.T_PrepareStmt,
    raw = c.T_RawStmt,
    reassign_owned = c.T_ReassignOwnedStmt,
    refresh_mat_view = c.T_RefreshMatViewStmt,
    reindex = c.T_ReindexStmt,
    rename = c.T_RenameStmt,
    replica_identity = c.T_ReplicaIdentityStmt,
    @"return" = c.T_ReturnStmt,
    rule = c.T_RuleStmt,
    sec_label = c.T_SecLabelStmt,
    select = c.T_SelectStmt,
    set_operation = c.T_SetOperationStmt,
    transaction = c.T_TransactionStmt,
    truncate = c.T_TruncateStmt,
    unlisten = c.T_UnlistenStmt,
    update = c.T_UpdateStmt,
    vacuum = c.T_VacuumStmt,
    vacuum_relation = c.T_VacuumRelation,
    variable_set = c.T_VariableSetStmt,
    variable_show = c.T_VariableShowStmt,
    view = c.T_ViewStmt,
    _,
};

/// The command type of an analyzed query or a raw `CREATE RULE` event.
/// Non-exhaustive: kinds added by a future server still decode.
pub const Command = enum(u32) {
    unknown = c.CMD_UNKNOWN,
    select = c.CMD_SELECT,
    update = c.CMD_UPDATE,
    insert = c.CMD_INSERT,
    delete = c.CMD_DELETE,
    merge = c.CMD_MERGE,
    utility = c.CMD_UTILITY,
    nothing = c.CMD_NOTHING,
    _,
};

/// A borrowed PostgreSQL node pointer. Use `tag()` for the checked tag view and
/// `cast()` for a checked cast to one of the typed node wrappers.
pub const Node = struct {
    raw: *c.Node,

    fn fromC(ptr: anytype) ?Node {
        if (ptr == null) return null;
        return .{ .raw = @ptrCast(ptr) };
    }

    /// The node's PostgreSQL tag, decoded into `NodeTag`.
    pub fn tag(self: Node) NodeTag {
        return @fromBackingInt(self.raw.type);
    }

    /// Borrow the query inside EXPLAIN, CREATE TABLE AS or DECLARE CURSOR.
    /// Before analysis this can be a raw statement instead of a Query.
    pub fn innerStatement(self: Node) ?Node {
        switch (self.tag()) {
            .explain => {
                const stmt: *c.ExplainStmt = @ptrCast(@alignCast(self.raw));
                return fromC(stmt.query);
            },
            .create_table_as => {
                const stmt: *c.CreateTableAsStmt = @ptrCast(@alignCast(self.raw));
                return fromC(stmt.query);
            },
            .declare_cursor => {
                const stmt: *c.DeclareCursorStmt = @ptrCast(@alignCast(self.raw));
                return fromC(stmt.query);
            },
            else => return null,
        }
    }

    /// The resolved procedure call and its input arguments. Raw CALL statements
    /// have no resolved expression. OUT-only arguments are not inputs.
    pub fn callExpression(self: Node) ?Expression {
        if (self.tag() != .call) return null;
        const stmt: *c.CallStmt = @ptrCast(@alignCast(self.raw));
        const call = stmt.funcexpr orelse return null;
        return .{ .raw = @ptrCast(call) };
    }

    /// Inspect a value in an analyzed tree. Return null for structural nodes
    /// and unrecognized expression kinds. Do not pass a raw parser node.
    pub fn expression(self: Node) ?Expression {
        // exprType raises ERROR for Query, TargetEntry and other structural
        // nodes. Only dispatch the expression tags the public API recognizes.
        return switch (self.tag()) {
            .constant,
            .variable,
            .parameter,
            .function_call,
            .operator_call,
            .aggregate,
            .window_function,
            .scalar_array_op,
            .distinct_expr,
            .null_if,
            .collate_expr,
            .coerce_to_domain,
            .coerce_via_io,
            .relabel_type,
            .array_coerce,
            .convert_rowtype,
            .case_expr,
            .coalesce,
            .min_max,
            .row_expr,
            .array_expr,
            .field_select,
            .subscript,
            .sub_plan,
            => .{ .raw = self.raw },
            else => null,
        };
    }

    /// Relation OID of an analyzed range table entry, or null for other sources.
    pub fn relationId(self: Node) ?types.Oid {
        if (self.tag() != .range_table_entry) return null;
        const entry: *c.RangeTblEntry = @ptrCast(@alignCast(self.raw));
        if (entry.rtekind != c.RTE_RELATION) return null;
        return .{ .value = entry.relid };
    }

    /// The operator OID, distinct from its implementation function.
    pub fn operatorId(self: Node) ?types.Oid {
        switch (self.tag()) {
            .operator_call, .distinct_expr, .null_if => {
                const op: *c.OpExpr = @ptrCast(@alignCast(self.raw));
                return .{ .value = op.opno };
            },
            .scalar_array_op => {
                const op: *c.ScalarArrayOpExpr = @ptrCast(@alignCast(self.raw));
                return .{ .value = op.opno };
            },
            else => return null,
        }
    }

    /// The explicit COLLATE clause, not a collation inferred from an input.
    pub fn collationId(self: Node) ?types.Oid {
        if (self.tag() != .collate_expr) return null;
        const expr: *c.CollateExpr = @ptrCast(@alignCast(self.raw));
        return .{ .value = expr.collOid };
    }

    /// The routine OID for a function, aggregate, window function or operator.
    /// Some operators do not have an implementation OID until planning.
    pub fn functionId(self: Node) ?types.Oid {
        switch (self.tag()) {
            .function_call => {
                const call: *c.FuncExpr = @ptrCast(@alignCast(self.raw));
                return .{ .value = call.funcid };
            },
            .aggregate => {
                const call: *c.Aggref = @ptrCast(@alignCast(self.raw));
                return .{ .value = call.aggfnoid };
            },
            .window_function => {
                const call: *c.WindowFunc = @ptrCast(@alignCast(self.raw));
                return .{ .value = call.winfnoid };
            },
            .scalar_array_op => {
                const call: *c.ScalarArrayOpExpr = @ptrCast(@alignCast(self.raw));
                if (call.opfuncid == c.InvalidOid) return null;
                return .{ .value = call.opfuncid };
            },
            .operator_call, .distinct_expr, .null_if => {
                const call: *c.OpExpr = @ptrCast(@alignCast(self.raw));
                if (call.opfuncid == c.InvalidOid) return null;
                return .{ .value = call.opfuncid };
            },
            else => return null,
        }
    }

    /// True when this node is of type `T`.
    pub fn is(self: Node, comptime T: type) bool {
        if (!@hasDecl(T, "node_tag")) {
            @compileError("pguana: node type must declare node_tag");
        }
        return self.tag() == T.node_tag;
    }

    /// Check the node tag and return the typed view, or null when the node has
    /// a different tag.
    pub fn cast(self: Node, comptime T: type) ?T {
        if (!@hasDecl(T, "node_tag")) {
            @compileError("pguana: node type must declare node_tag");
        }
        if (self.tag() != T.node_tag) return null;
        if (@hasDecl(T, "fromNode")) return T.fromNode(self);
        return .{ .raw = @ptrCast(@alignCast(self.raw)) };
    }
};

/// Visit a node's children or end the entire walk.
pub const Visit = enum { descend, stop };

/// A borrowed, analyzed statement. The analyzer resolves names to object IDs.
pub const Query = struct {
    raw: *c.Query,
    pub const node_tag: NodeTag = .query;

    /// The command of this query, independent of any enclosing statement.
    pub fn commandType(self: Query) Command {
        return @fromBackingInt(self.raw.commandType);
    }

    /// True when this query's join tree has a qualification. This does not
    /// inspect subqueries or prove that the predicate restricts any rows.
    pub fn hasWhereClause(self: Query) bool {
        const tree = self.raw.jointree;
        return tree != null and tree[0].quals != null;
    }

    /// Borrow the utility statement, if present. Query.walk skips this subtree.
    pub fn utility(self: Query) ?Node {
        return Node.fromC(self.raw.utilityStmt);
    }

    /// Visit the query and its expressions in preorder, including subqueries
    /// and range table entries. Postgres skips utility statement payloads.
    /// The visitor must expose `pub fn visit(self: *T, node: Node) pguana.Error!Visit`.
    /// Return true for an early stop. Propagate visitor errors after Postgres returns.
    pub fn walk(self: Query, visitor: anytype) err.Error!bool {
        return walkTree(@ptrCast(self.raw), visitor);
    }
};

/// A typed literal in an analyzed expression. Even SQL NULL has a type.
pub const Constant = struct {
    raw: *c.Const,
    pub const node_tag: NodeTag = .constant;

    pub fn typeOid(self: Constant) types.TypeOid {
        return @fromBackingInt(self.raw.consttype);
    }

    /// Null for SQL NULL. Pass-by-reference values borrow the tree's context.
    pub fn value(self: Constant) ?types.AnyElement {
        if (self.raw.constisnull) return null;
        return .{ .datum = self.raw.constvalue, .oid = self.raw.consttype };
    }

    /// An OID literal or one of PostgreSQL's reg* object references.
    /// Use typeOid() to identify the catalog. Integers are not OIDs.
    pub fn objectId(self: Constant) ?types.Oid {
        const literal = self.value() orelse return null;
        const id = self.typeOid();
        if (id != .oid and ObjectClass.fromRegType(id) == null) return null;
        return .{ .value = @truncate(literal.datum) };
    }
};

/// A typed literal in a raw parse tree (`A_Const`). It borrows the parse
/// tree; literal strings and numbers borrow the node's strings.
pub const RawConstant = struct {
    raw: *c.A_Const,
    pub const node_tag: NodeTag = .a_const;

    pub const Value = union(enum) {
        integer: i32,
        float: []const u8,
        boolean: bool,
        string: []const u8,
        bit_string: []const u8,
    };

    /// True for the SQL NULL literal.
    pub fn isNull(self: RawConstant) bool {
        return self.raw.isnull;
    }

    /// The literal's value. A literal kind PostgreSQL does not produce from
    /// the raw parser raises `internal_error`.
    pub fn value(self: RawConstant) err.Error!?Value {
        if (self.raw.isnull) return null;
        const kind: NodeTag = @fromBackingInt(self.raw.val.node.type);
        return switch (kind) {
            .integer => .{ .integer = @intCast(self.raw.val.ival.ival) },
            .float => .{ .float = try requiredText(
                self.raw.val.fval.fval,
                "PostgreSQL float constant has no text",
            ) },
            .boolean => .{ .boolean = self.raw.val.boolval.boolval },
            .string => .{ .string = try requiredText(
                self.raw.val.sval.sval,
                "PostgreSQL string constant has no text",
            ) },
            .bit_string => .{ .bit_string = try requiredText(
                self.raw.val.bsval.bsval,
                "PostgreSQL bit string constant has no text",
            ) },
            else => err.raise(.internal_error, "unsupported raw constant kind", .{}),
        };
    }
};

/// A resolved expression. Postgres owns the node and its children.
pub const Expression = struct {
    raw: *c.Node,

    pub fn typeOid(self: Expression) err.Error!types.TypeOid {
        return @fromBackingInt(try guard.call(c.exprType, .{self.raw}));
    }

    /// Use the same visitor contract as Query.walk.
    pub fn walk(self: Expression, visitor: anytype) err.Error!bool {
        return walkTree(self.raw, visitor);
    }
};

fn walkTree(root: *c.Node, visitor: anytype) err.Error!bool {
    const State = struct {
        target: @TypeOf(visitor),
        failure: ?err.Error = null,
    };
    const Callback = struct {
        fn visit(ptr: *c.Node, ctx: *anyopaque) callconv(.c) bool {
            const state: *State = @ptrCast(@alignCast(ctx));
            const action = state.target.visit(Node{ .raw = ptr }) catch |e| {
                state.failure = e;
                return true;
            };
            return action == .stop;
        }
    };
    var state: State = .{ .target = visitor };
    const stopped = try guard.call(shim.pguana_walk_tree, .{
        root, Callback.visit, &state,
    });
    if (state.failure) |e| return e;
    return stopped;
}

/// The action a `DefElem` carries in ALTER ... OPTIONS. Statements that do not
/// write SET, ADD or DROP leave the action unspecified; `DefElem.action()`
/// returns null for those.
pub const DefElemAction = enum { set, add, drop };

/// A typed PostgreSQL `DefElem` option. It borrows the parse tree; the
/// argument accessors follow PostgreSQL's `defGet*` rules.
pub const DefElem = struct {
    raw: *c.DefElem,
    pub const node_tag: NodeTag = .def_elem;

    /// The option name (`defname`). Borrows the parse tree.
    pub fn name(self: DefElem) err.Error![]const u8 {
        const ptr = self.raw.defname;
        if (ptr == null) {
            return err.raise(.internal_error, "PostgreSQL option has no name", .{});
        }
        const text: [*:0]const u8 = @ptrCast(ptr);
        return mem.span(text);
    }

    /// The option namespace (`defnamespace`), or null when unqualified.
    /// Borrows the parse tree.
    pub fn namespace(self: DefElem) ?[]const u8 {
        const ptr = self.raw.defnamespace;
        if (ptr == null) return null;
        const text: [*:0]const u8 = @ptrCast(ptr);
        return mem.span(text);
    }

    /// The SET, ADD or DROP action, or null when unspecified.
    pub fn action(self: DefElem) ?DefElemAction {
        return switch (self.raw.defaction) {
            c.DEFELEM_SET => .set,
            c.DEFELEM_ADD => .add,
            c.DEFELEM_DROP => .drop,
            else => null,
        };
    }

    /// Byte offset of the option in the SQL string, or -1 when unknown.
    pub fn location(self: DefElem) i32 {
        return self.raw.location;
    }

    /// The argument as text with `defGetString` semantics: integers and floats
    /// become their literal text, booleans "true"/"false", type names and
    /// name lists their formatted names, and `*` stays "*". An option without
    /// a parameter raises `syntax_error`. The result borrows the parse tree or
    /// the current memory context.
    pub fn string(self: DefElem) err.Error![]const u8 {
        // Recovery: defGetString only reads and formats a parse-tree node.
        // Its syntax errors occur before any catalog or executor work.
        const ptr = try guard.callRecoverable(c.defGetString, .{self.raw});
        if (ptr == null) {
            return err.raise(.internal_error, "PostgreSQL returned no option string", .{});
        }
        const text: [*:0]const u8 = @ptrCast(ptr);
        return mem.span(text);
    }

    /// The argument as a boolean with `defGetBoolean` semantics: a bare
    /// option is true, 0/1 and true/false/on/off (case-insensitive) are
    /// accepted, and anything else raises `syntax_error`.
    pub fn boolean(self: DefElem) err.Error!bool {
        // Recovery: defGetBoolean parses a parse-tree value and only raises a
        // syntax error; it changes no backend state.
        return guard.callRecoverable(c.defGetBoolean, .{self.raw});
    }

    /// The argument as a type name with `defGetTypeName` semantics. A quoted
    /// string is accepted for backwards compatibility; other node kinds raise
    /// `syntax_error`.
    pub fn typeName(self: DefElem) err.Error!TypeName {
        // Recovery: defGetTypeName returns or rejects a parse-tree node and
        // cannot leave transaction state dirty.
        const raw = try guard.callRecoverable(c.defGetTypeName, .{self.raw});
        if (raw == null) {
            return err.raise(.internal_error, "PostgreSQL returned no type name", .{});
        }
        return .{ .raw = @ptrCast(raw) };
    }

    /// The argument as a qualified name with `defGetQualifiedName` semantics.
    /// A TypeName contributes its name parts, a List its String elements, and
    /// a quoted String becomes one unqualified name. Other kinds raise
    /// `syntax_error`. The result borrows the parse tree or the current memory
    /// context.
    pub fn qualifiedName(self: DefElem) err.Error!NameParts {
        // Recovery: defGetQualifiedName walks parse-tree name nodes and only
        // raises syntax errors; no catalog lookup or execution state changes.
        const raw = try guard.callRecoverable(c.defGetQualifiedName, .{self.raw});
        return NameParts.init(@ptrCast(raw));
    }
};

/// A borrowed name: PostgreSQL's String name parts, or one String node as a
/// single part.
pub const NameParts = struct {
    const Part = struct {
        raw: *c.String,
        pub const node_tag: NodeTag = .string;
    };
    const Source = union(enum) {
        list: struct { parts: List(Part), start: usize },
        single: Part,
    };
    source: Source,

    /// Split a dotted SQL name with PostgreSQL's quoting and case rules.
    /// The result lives in the current memory context.
    pub fn parse(text: []const u8) err.Error!NameParts {
        if (mem.findScalar(u8, text, 0) != null) {
            return err.raise(.invalid_text_representation, "name contains a NUL byte", .{});
        }
        const allocator = palloc.allocator;
        const z = try allocator.dupeSentinel(u8, text, 0);
        defer allocator.free(z);
        const parts = try guard.call(c.stringToQualifiedNameList, .{ z.ptr, null });
        return init(parts);
    }

    /// Borrow a one- or two-part name. Never discard a catalog qualifier.
    pub fn qualifiedName(self: NameParts) ?namespace.QualifiedName {
        return switch (self.len()) {
            1 => .{ .unqualified = self.get(0).? },
            2 => .{ .qualified = .{ .schema = self.get(0).?, .name = self.get(1).? } },
            else => null,
        };
    }

    fn init(raw: ?*c.List) err.Error!NameParts {
        return initList(raw, 0);
    }

    fn initString(raw: *c.String) err.Error!NameParts {
        const part: Part = .{ .raw = raw };
        if (stringPart(part) == null) {
            return err.raise(.internal_error, "missing name component", .{});
        }
        return .{ .source = .{ .single = part } };
    }

    fn initList(raw: ?*c.List, start: usize) err.Error!NameParts {
        const parts: List(Part) = try .init(raw);
        if (start > parts.len()) {
            return err.raise(.internal_error, "name list is shorter than its prefix", .{});
        }
        for (0..parts.len()) |i| {
            const part = parts.get(i) orelse return err.raise(
                .internal_error,
                "missing name component",
                .{},
            );
            if (stringPart(part) == null) {
                return err.raise(.internal_error, "missing name component", .{});
            }
        }
        return .{ .source = .{ .list = .{ .parts = parts, .start = start } } };
    }

    fn stringPart(part: Part) ?[]const u8 {
        if (part.raw.sval == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(part.raw.sval)));
    }

    pub fn len(self: NameParts) usize {
        return switch (self.source) {
            .list => |value| value.parts.len() - value.start,
            .single => 1,
        };
    }

    pub fn isEmpty(self: NameParts) bool {
        return self.len() == 0;
    }

    /// Return name part `index` in written order, or null when out of range.
    /// The slice borrows the parse tree or the current memory context.
    pub fn get(self: NameParts, index: usize) ?[]const u8 {
        return switch (self.source) {
            .list => |value| {
                if (index >= self.len()) return null;
                const part = value.parts.get(index + value.start) orelse return null;
                return stringPart(part);
            },
            .single => |part| if (index == 0) stringPart(part) else null,
        };
    }

    /// Iterate the name parts in written order, from left to right.
    pub fn iterator(self: NameParts) Iterator {
        return .{ .name = self, .index = 0 };
    }

    pub const Iterator = struct {
        name: NameParts,
        index: usize,

        /// Return the next name part, or null at the end. Borrows the name's
        /// storage.
        pub fn next(self: *Iterator) ?[]const u8 {
            const index = self.index;
            const part = self.name.get(index) orelse return null;
            self.index += 1;
            return part;
        }
    };
};

/// A borrowed `TypeName` from a parse tree.
pub const TypeName = struct {
    raw: *c.TypeName,
    pub const node_tag: NodeTag = .type_name;

    /// The possibly schema-qualified name parts.
    pub fn qualifiedName(self: TypeName) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.names));
    }

    /// Resolve this parsed type name through PostgreSQL's `LookupTypeNameOid`.
    /// Returns null when the type or an explicit schema does not exist without
    /// setting a pending error. A malformed `%TYPE` reference
    /// still raises. Borrows the parse tree; resolve while it lives.
    pub fn findTypeOid(self: TypeName) err.Error!?types.TypeOid {
        const raw = try guard.call(c.LookupTypeNameOid, .{ null, self.raw, true });
        if (raw == c.InvalidOid) return null;
        return .fromOid(.{ .value = @intCast(raw) });
    }

    /// Resolve this parsed type name through PostgreSQL's `LookupTypeNameOid`.
    /// Raises `undefined_object` when the type does not exist, or
    /// `invalid_schema_name` for a missing explicit schema. As with
    /// `LookupTypeNameOid`, a shell type resolves to its OID. Borrows the parse
    /// tree; resolve while it lives.
    pub fn typeOid(self: TypeName) err.Error!types.TypeOid {
        const raw = try guard.call(c.LookupTypeNameOid, .{ null, self.raw, false });
        if (raw == c.InvalidOid) {
            return err.raise(.internal_error, "PostgreSQL returned no type OID", .{});
        }
        return .fromOid(.{ .value = @intCast(raw) });
    }
};

/// A borrowed, checked list of `DefElem` options shared by statements with
/// option lists. `init` rejects a list whose elements are not DefElems.
pub const StatementOptions = struct {
    list: List(DefElem),

    /// Wrap a borrowed PostgreSQL List, checking every element is a DefElem.
    pub fn init(raw: ?*c.List) err.Error!StatementOptions {
        const list: List(DefElem) = try .init(raw);
        return .{ .list = list };
    }

    pub fn len(self: StatementOptions) usize {
        return self.list.len();
    }

    pub fn isEmpty(self: StatementOptions) bool {
        return self.list.isEmpty();
    }

    /// Return the option at `index`, or null when out of range.
    pub fn get(self: StatementOptions, index: usize) ?DefElem {
        return self.list.get(index);
    }

    /// Iterate the options in source order.
    pub fn iterator(self: StatementOptions) List(DefElem).Iterator {
        return self.list.iterator();
    }

    /// Return the first option with this unqualified name in source order, or
    /// null. The option borrows the parse tree. Use iteration when duplicate
    /// names matter.
    pub fn find(self: StatementOptions, name: []const u8) err.Error!?DefElem {
        var it = self.iterator();
        while (it.next()) |option| {
            if (mem.eql(u8, try option.name(), name)) return option;
        }
        return null;
    }
};

/// The kind of object named by PostgreSQL's `ObjectType` for DDL statements.
/// Non-exhaustive: kinds added by a later server still decode.
pub const ObjectType = enum(u32) {
    access_method = c.OBJECT_ACCESS_METHOD,
    aggregate = c.OBJECT_AGGREGATE,
    amop = c.OBJECT_AMOP,
    amproc = c.OBJECT_AMPROC,
    attribute = c.OBJECT_ATTRIBUTE,
    cast = c.OBJECT_CAST,
    column = c.OBJECT_COLUMN,
    collation = c.OBJECT_COLLATION,
    conversion = c.OBJECT_CONVERSION,
    database = c.OBJECT_DATABASE,
    default = c.OBJECT_DEFAULT,
    defacl = c.OBJECT_DEFACL,
    domain = c.OBJECT_DOMAIN,
    domconstraint = c.OBJECT_DOMCONSTRAINT,
    event_trigger = c.OBJECT_EVENT_TRIGGER,
    extension = c.OBJECT_EXTENSION,
    fdw = c.OBJECT_FDW,
    foreign_server = c.OBJECT_FOREIGN_SERVER,
    foreign_table = c.OBJECT_FOREIGN_TABLE,
    function = c.OBJECT_FUNCTION,
    index = c.OBJECT_INDEX,
    language = c.OBJECT_LANGUAGE,
    large_object = c.OBJECT_LARGEOBJECT,
    matview = c.OBJECT_MATVIEW,
    opclass = c.OBJECT_OPCLASS,
    operator = c.OBJECT_OPERATOR,
    opfamily = c.OBJECT_OPFAMILY,
    parameter_acl = c.OBJECT_PARAMETER_ACL,
    policy = c.OBJECT_POLICY,
    procedure = c.OBJECT_PROCEDURE,
    publication = c.OBJECT_PUBLICATION,
    publication_namespace = c.OBJECT_PUBLICATION_NAMESPACE,
    publication_rel = c.OBJECT_PUBLICATION_REL,
    role = c.OBJECT_ROLE,
    routine = c.OBJECT_ROUTINE,
    rule = c.OBJECT_RULE,
    schema = c.OBJECT_SCHEMA,
    sequence = c.OBJECT_SEQUENCE,
    subscription = c.OBJECT_SUBSCRIPTION,
    statistic_ext = c.OBJECT_STATISTIC_EXT,
    tabconstraint = c.OBJECT_TABCONSTRAINT,
    table = c.OBJECT_TABLE,
    tablespace = c.OBJECT_TABLESPACE,
    transform = c.OBJECT_TRANSFORM,
    trigger = c.OBJECT_TRIGGER,
    tsconfiguration = c.OBJECT_TSCONFIGURATION,
    tsdictionary = c.OBJECT_TSDICTIONARY,
    tsparser = c.OBJECT_TSPARSER,
    tstemplate = c.OBJECT_TSTEMPLATE,
    type = c.OBJECT_TYPE,
    user_mapping = c.OBJECT_USER_MAPPING,
    view = c.OBJECT_VIEW,
    _,
};

/// A borrowed PostgreSQL `ObjectWithArgs`: a routine, aggregate or operator
/// name with its argument types. It does not resolve the object.
pub const ObjectWithArgs = struct {
    raw: *c.ObjectWithArgs,
    pub const node_tag: NodeTag = .object_with_args;

    /// The possibly schema-qualified name.
    pub fn name(self: ObjectWithArgs) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.objname));
    }

    /// The argument types. A unary operator's missing operand is a null entry.
    pub fn arguments(self: ObjectWithArgs) err.Error!List(TypeName) {
        return List(TypeName).init(@ptrCast(self.raw.objargs));
    }

    /// True when the SQL omitted the argument list.
    pub fn argumentsUnspecified(self: ObjectWithArgs) bool {
        return self.raw.args_unspecified;
    }
};

/// A typed object target shared by DDL inspection: the `ObjectType` and the
/// borrowed parse-tree reference. Postgres stores relation targets in
/// `relation` and the rest in `object`; both are exposed here.
pub const ObjectRef = struct {
    kind: ObjectType,
    target: Target,
    /// The borrowed parse-tree target PostgreSQL resolves. Do not mutate.
    raw: Raw,

    pub const Raw = struct {
        relation: ?*c.RangeVar,
        object: ?*c.Node,
    };

    pub const Target = union(enum) {
        /// A RangeVar relation target.
        relation: RangeVar,
        /// A single name or a qualified name list.
        name: NameParts,
        /// An operator class or family with its USING access method.
        access_method: AccessMethod,
        /// A TYPE or DOMAIN reference stored as a TypeName.
        type_name: TypeName,
        /// A function, procedure, routine, aggregate or operator.
        routine: ObjectWithArgs,
        /// A CAST source and target type.
        cast: Cast,
        /// A TRANSFORM type and language.
        transform: Transform,
        /// An ALTER LARGE OBJECT numeric identifier.
        large_object: types.Oid,
    };

    pub const AccessMethod = struct {
        method: []const u8,
        name: NameParts,
    };

    pub const Cast = struct {
        source: TypeName,
        target: TypeName,
    };

    pub const Transform = struct {
        type_name: TypeName,
        language: []const u8,
    };

    fn init(kind_raw: c.ObjectType, relation: ?*c.RangeVar, object: ?*c.Node) err.Error!ObjectRef {
        const kind: ObjectType = @fromBackingInt(kind_raw);
        const source: Raw = .{ .relation = relation, .object = object };
        if (relation) |raw| {
            return .{
                .kind = kind,
                .target = .{ .relation = try rangeVar(raw) },
                .raw = source,
            };
        }
        const raw = object orelse return err.raise(
            .internal_error,
            "DDL statement has no object reference",
            .{},
        );
        return .{
            .kind = kind,
            .target = try decodeTarget(kind, .{ .raw = @ptrCast(raw) }),
            .raw = source,
        };
    }

    fn decodeTarget(kind: ObjectType, node: Node) err.Error!Target {
        return switch (node.tag()) {
            .string => .{ .name = try NameParts.initString(@ptrCast(@alignCast(node.raw))) },
            .type_name => .{ .type_name = try requireNode(TypeName, node) },
            .object_with_args => .{ .routine = try requireNode(ObjectWithArgs, node) },
            .range_var => .{ .relation = try requireNode(RangeVar, node) },
            .integer, .float => .{
                .large_object = .{
                    // Recovery: oidparse converts a numeric literal without
                    // touching catalogs or transaction state; errors are bad
                    // input syntax or an out-of-range OID.
                    .value = try guard.callRecoverable(c.oidparse, .{node.raw}),
                },
            },
            .list => return decodeList(kind, node),
            else => return err.raise(.internal_error, "unsupported object reference node", .{}),
        };
    }

    fn decodeList(kind: ObjectType, node: Node) err.Error!Target {
        const list: List(Node) = try .init(@ptrCast(@alignCast(node.raw)));
        return switch (kind) {
            .cast => .{ .cast = try decodeCast(list) },
            .transform => .{ .transform = try decodeTransform(list) },
            .opclass, .opfamily => .{ .access_method = try decodeAccessMethod(list, node) },
            else => .{ .name = try NameParts.init(@ptrCast(@alignCast(node.raw))) },
        };
    }

    fn decodeCast(list: List(Node)) err.Error!Cast {
        if (list.len() != 2) {
            return err.raise(.internal_error, "CAST reference needs two type names", .{});
        }
        const source = list.get(0) orelse return err.raise(
            .internal_error,
            "CAST reference is missing its source type",
            .{},
        );
        const target = list.get(1) orelse return err.raise(
            .internal_error,
            "CAST reference is missing its target type",
            .{},
        );
        return .{
            .source = try requireNode(TypeName, source),
            .target = try requireNode(TypeName, target),
        };
    }

    fn decodeTransform(list: List(Node)) err.Error!Transform {
        if (list.len() != 2) {
            return err.raise(.internal_error, "TRANSFORM reference needs a type and language", .{});
        }
        const type_node = list.get(0) orelse return err.raise(
            .internal_error,
            "TRANSFORM reference is missing its type",
            .{},
        );
        const language_node = list.get(1) orelse return err.raise(
            .internal_error,
            "TRANSFORM reference is missing its language",
            .{},
        );
        return .{
            .type_name = try requireNode(TypeName, type_node),
            .language = try stringText(language_node),
        };
    }

    fn decodeAccessMethod(list: List(Node), node: Node) err.Error!AccessMethod {
        const first = list.get(0) orelse return err.raise(
            .internal_error,
            "operator class reference has no access method",
            .{},
        );
        return .{
            .method = try stringText(first),
            .name = try NameParts.initList(@ptrCast(@alignCast(node.raw)), 1),
        };
    }
};

fn requireNode(comptime T: type, node: Node) err.Error!T {
    return node.cast(T) orelse err.raise(
        .internal_error,
        "object reference has the wrong node kind",
        .{},
    );
}

fn rangeVar(raw: *c.RangeVar) err.Error!RangeVar {
    return requireNode(RangeVar, .{ .raw = @ptrCast(@alignCast(raw)) });
}

fn stringText(node: Node) err.Error![]const u8 {
    if (node.tag() != .string) {
        return err.raise(.internal_error, "object reference expects a string", .{});
    }
    const raw: *c.String = @ptrCast(@alignCast(node.raw));
    return spanText(raw.sval) orelse return err.raise(
        .internal_error,
        "missing name component",
        .{},
    );
}

/// The ALTER EXTENSION ADD or DROP action.
pub const ExtensionAction = enum { add, drop };

/// A raw EXECUTE statement. The arguments are raw expressions, not evaluated values.
pub const ExecuteStmt = struct {
    raw: *c.ExecuteStmt,
    pub const node_tag: NodeTag = .execute;

    pub fn name(self: ExecuteStmt) [:0]const u8 {
        return mem.span(@as([*:0]const u8, @ptrCast(self.raw.name)));
    }

    pub fn parameters(self: ExecuteStmt) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.params));
    }

    /// Resolve one argument before coercion to the prepared parameter type.
    /// Postgres analyzes the expression without a prepared statement lookup. It
    /// belongs to the current context. A missing position returns null.
    pub fn resolve(self: ExecuteStmt, index: usize) err.Error!?Expression {
        const param = (try self.parameters()).get(index) orelse return null;
        const expr = try resolveExpression(param, .execute_parameter);
        return expr;
    }
};

const ExpressionContext = union(enum) {
    execute_parameter,
    partition_bound,
    copy_where: *c.RangeVar,
    alter_using: AlterTableStmt,
};

fn resolveExpression(node: Node, context: ExpressionContext) err.Error!Expression {
    // transformExpr may modify its input. As in Postgres EvaluateParams,
    // preserve the original parse tree for the executor.
    const copy = try guard.call(c.copyObjectImpl, .{node.raw});
    const state = try guard.call(c.make_parsestate, .{null});
    const raw: *c.Node = @ptrCast(@alignCast(copy));
    const result = switch (context) {
        .execute_parameter => try guard.call(c.transformExpr, .{
            state, raw, c.EXPR_KIND_EXECUTE_PARAMETER,
        }),
        .partition_bound => try guard.call(c.transformExpr, .{
            state, raw, c.EXPR_KIND_PARTITION_BOUND,
        }),
        .alter_using => |stmt| blk: {
            // transformAlterTableStmt registers an already locked relation
            // with AccessShareLock in the RTE, regardless of the actual lock.
            const mode = try stmt.lockMode();
            const target = try stmt.relation();
            const rel = try guard.call(c.table_openrv, .{ target.raw, @backingInt(mode) });
            const item = try guard.call(c.addRangeTableEntryForRelation, .{
                state, rel, c.AccessShareLock, null, false, true,
            });
            try guard.call(c.addNSItemToQuery, .{ state, item, false, true, true });
            const expr = try guard.call(c.transformExpr, .{
                state, raw, c.EXPR_KIND_ALTER_COL_TRANSFORM,
            });
            try guard.call(c.table_close, .{ rel, c.NoLock });
            break :blk expr;
        },
        .copy_where => |target| blk: {
            // Follow DoCopy through collation assignment, before planning
            // or constant folding. Keep the relation lock until xact end.
            const rel = try guard.call(c.table_openrv, .{ target, c.RowExclusiveLock });
            const item = try guard.call(c.addRangeTableEntryForRelation, .{
                state, rel, c.RowExclusiveLock, null, false, false,
            });
            try guard.call(c.addNSItemToQuery, .{ state, item, false, true, true });
            const expr = try guard.call(c.transformExpr, .{ state, raw, c.EXPR_KIND_COPY_WHERE });
            const predicate = try guard.call(c.coerce_to_boolean, .{ state, expr, "WHERE" });
            try guard.call(c.assign_expr_collations, .{ state, predicate });
            try guard.call(c.table_close, .{ rel, c.NoLock });
            break :blk predicate;
        },
    };
    // free_parsestate can raise ERROR. On failure the transaction owns cleanup.
    try guard.call(c.free_parsestate, .{state});
    return .{ .raw = result orelse return err.raise(
        .internal_error,
        "Postgres returned no expression",
        .{},
    ) };
}
/// The kind of a raw `SET` or `RESET` statement.
pub const VariableSetKind = enum(u32) {
    set_value = c.VAR_SET_VALUE,
    set_default = c.VAR_SET_DEFAULT,
    set_current = c.VAR_SET_CURRENT,
    set_multi = c.VAR_SET_MULTI,
    reset = c.VAR_RESET,
    reset_all = c.VAR_RESET_ALL,
    _,
};

/// The lifetime of a setting assignment. `SET LOCAL` is local; `SET` and
/// `SET SESSION` are session.
pub const SetScope = enum { session, local };

/// A raw `SET`, `SET LOCAL` or `RESET` statement.
pub const VariableSetStmt = struct {
    raw: *c.VariableSetStmt,
    pub const node_tag: NodeTag = .variable_set;

    /// The assignment or reset kind.
    pub fn kind(self: VariableSetStmt) VariableSetKind {
        return @fromBackingInt(self.raw.kind);
    }

    /// Whether the setting applies only to the current transaction.
    pub fn scope(self: VariableSetStmt) SetScope {
        return if (self.raw.is_local) .local else .session;
    }

    /// The setting name, or null for `RESET ALL`. Borrows the parse tree.
    pub fn name(self: VariableSetStmt) ?[]const u8 {
        const ptr = self.raw.name;
        if (ptr == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(ptr)));
    }

    /// The raw value nodes in source order. `SET` values are usually
    /// `RawConstant` nodes; `SET TIME ZONE` can also use a `TypeCast`. The list
    /// borrows the parse tree.
    pub fn values(self: VariableSetStmt) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.args));
    }

    /// Format the assigned value through PostgreSQL's
    /// `ExtractSetVariableArgs`, applying GUC list quoting and joining list
    /// values. Returns null for statements without a server value (`DEFAULT`,
    /// `RESET`, `RESET ALL`, and `SET TRANSACTION`). Raises a
    /// PostgreSQL error when a non-list setting receives multiple values, or
    /// when `FROM CURRENT` names an unknown setting. The returned string is
    /// allocated in the current memory context and valid until it resets.
    pub fn formatted(self: VariableSetStmt) err.Error!?[]const u8 {
        const assignment = self.kind();
        if (assignment != .set_value and assignment != .set_current) return null;
        const ptr = try guard.call(c.ExtractSetVariableArgs, .{self.raw});
        if (ptr == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(ptr)));
    }
};

/// The kind of a `RoleSpec` target.
pub const RoleSpecKind = enum(u32) {
    name = c.ROLESPEC_CSTRING,
    current_role = c.ROLESPEC_CURRENT_ROLE,
    current_user = c.ROLESPEC_CURRENT_USER,
    session_user = c.ROLESPEC_SESSION_USER,
    public = c.ROLESPEC_PUBLIC,
    _,
};

/// A borrowed role target from a statement such as `ALTER ROLE`.
pub const RoleSpec = struct {
    raw: *c.RoleSpec,
    pub const node_tag: NodeTag = .role_spec;

    pub const Kind = RoleSpecKind;

    /// The byte offset in the SQL text, or -1 if unknown.
    pub fn location(self: RoleSpec) i32 {
        return self.raw.location;
    }

    pub fn kind(self: RoleSpec) RoleSpecKind {
        return @fromBackingInt(self.raw.roletype);
    }

    /// The written role name, or null for a special role specification.
    /// Borrows the parse tree.
    pub fn name(self: RoleSpec) ?[]const u8 {
        if (self.kind() != .name) return null;
        const ptr = self.raw.rolename;
        if (ptr == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(ptr)));
    }

    /// Resolve the role ID through PostgreSQL's `get_rolespec_oid`. Returns
    /// null when an explicit role does not exist or the target is `PUBLIC`,
    /// without setting a pending error. `CURRENT_USER` and `CURRENT_ROLE`
    /// resolve to the effective user; `SESSION_USER` resolves to the session
    /// user.
    pub fn find(self: RoleSpec) err.Error!?types.Oid {
        switch (self.kind()) {
            .public => return null,
            .name => if (self.name() == null) {
                return err.raise(
                    .internal_error,
                    "PostgreSQL role specification has no name",
                    .{},
                );
            },
            .current_role, .current_user, .session_user => {},
            else => return err.raise(
                .internal_error,
                "unrecognized PostgreSQL role specification",
                .{},
            ),
        }
        const raw = try guard.call(c.get_rolespec_oid, .{ self.raw, true });
        if (raw == c.InvalidOid) return null;
        return .{ .value = raw };
    }

    /// Resolve the role ID through PostgreSQL, raising `undefined_object`
    /// when an explicit role does not exist or the target is `PUBLIC`.
    pub fn oid(self: RoleSpec) err.Error!types.Oid {
        if (try self.find()) |role| return role;
        if (self.name()) |role_name| {
            return err.raiseFmt(.undefined_object, "role \"{s}\" does not exist", .{role_name});
        }
        if (self.kind() == .public) {
            return err.raise(.undefined_object, "role \"public\" does not exist", .{});
        }
        return err.raise(
            .internal_error,
            "PostgreSQL returned no role for this role specification",
            .{},
        );
    }
};

/// A raw `ALTER ROLE` or `ALTER USER` statement with role attributes.
pub const AlterRoleStmt = struct {
    raw: *c.AlterRoleStmt,
    pub const node_tag: NodeTag = .alter_role;

    /// The role being altered.
    pub fn role(self: AlterRoleStmt) err.Error!RoleSpec {
        const raw = self.raw.role;
        if (raw == null) {
            return err.raise(.internal_error, "PostgreSQL ALTER ROLE has no role", .{});
        }
        return roleSpecFromRaw(@ptrCast(raw));
    }

    /// The role attribute options, checked as DefElems. `CONNECTION LIMIT` is
    /// the `connectionlimit` option.
    pub fn options(self: AlterRoleStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw `ALTER ROLE ... SET` or `ALTER ROLE ... RESET` statement.
pub const AlterRoleSetStmt = struct {
    raw: *c.AlterRoleSetStmt,
    pub const node_tag: NodeTag = .alter_role_set;

    /// The role whose settings change, or null for `ALTER ROLE ALL`.
    pub fn role(self: AlterRoleSetStmt) err.Error!?RoleSpec {
        const raw = self.raw.role;
        if (raw == null) return null;
        const spec = try roleSpecFromRaw(@ptrCast(raw));
        return spec;
    }

    /// The database name, or null when the setting applies to all databases.
    /// Borrows the parse tree.
    pub fn database(self: AlterRoleSetStmt) ?[]const u8 {
        const ptr = self.raw.database;
        if (ptr == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(ptr)));
    }

    /// The embedded `SET` or `RESET` statement.
    pub fn set(self: AlterRoleSetStmt) err.Error!VariableSetStmt {
        const raw = self.raw.setstmt;
        if (raw == null) {
            return err.raise(.internal_error, "PostgreSQL ALTER ROLE SET has no setting", .{});
        }
        const ptr: *c.VariableSetStmt = @ptrCast(raw);
        const tag: NodeTag = @fromBackingInt(ptr.type);
        if (tag != .variable_set) {
            return err.raise(
                .internal_error,
                "PostgreSQL role setting is not a SET statement",
                .{},
            );
        }
        return .{ .raw = ptr };
    }
};

fn roleSpecFromRaw(raw: *c.RoleSpec) err.Error!RoleSpec {
    const tag: NodeTag = @fromBackingInt(raw.type);
    if (tag != .role_spec) {
        return err.raise(
            .internal_error,
            "PostgreSQL role node is not a role specification",
            .{},
        );
    }
    return .{ .raw = raw };
}

/// A COPY statement. A null filename denotes the client connection.
pub const CopyStmt = struct {
    raw: *c.CopyStmt,
    pub const node_tag: NodeTag = .copy;
    pub const Endpoint = union(enum) { client, file: [:0]const u8, program: [:0]const u8 };

    /// The COPY endpoint. `file` and `program` borrow the parse tree.
    pub fn endpoint(self: CopyStmt) Endpoint {
        const name = self.raw.filename orelse return .client;
        const text = mem.span(@as([*:0]const u8, @ptrCast(name)));
        return if (self.raw.is_program) .{ .program = text } else .{ .file = text };
    }

    /// True for `COPY FROM`; false for `COPY TO`.
    pub fn isFrom(self: CopyStmt) bool {
        return self.raw.is_from;
    }

    /// The raw `WHERE` filter, or null. Borrows the parse tree.
    pub fn whereClause(self: CopyStmt) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    /// Analyze a copy of the WHERE predicate against the COPY FROM target.
    /// Hold RowExclusiveLock until transaction end. Does not execute COPY.
    pub fn resolveWhere(self: CopyStmt) err.Error!?Expression {
        const filter = self.whereClause() orelse return null;
        const target = self.raw.relation orelse return err.raise(
            .invalid_parameter_value,
            "COPY WHERE requires a target table",
            .{},
        );
        const expr = try resolveExpression(filter, .{ .copy_where = target });
        return expr;
    }

    /// The COPY option list, checked to contain DefElem nodes.
    pub fn options(self: CopyStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw CREATE FUNCTION or CREATE PROCEDURE statement.
pub const CreateFunctionStmt = struct {
    raw: *c.CreateFunctionStmt,
    pub const node_tag: NodeTag = .create_function;

    /// The option list (AS, LANGUAGE, STRICT, ...), checked as DefElems.
    pub fn options(self: CreateFunctionStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw ALTER FUNCTION, ALTER PROCEDURE or ALTER ROUTINE statement.
pub const AlterFunctionStmt = struct {
    raw: *c.AlterFunctionStmt,
    pub const node_tag: NodeTag = .alter_function;

    /// The kind of routine altered: `.function`, `.procedure`, or `.routine`.
    pub fn objectType(self: AlterFunctionStmt) ObjectType {
        return @fromBackingInt(self.raw.objtype);
    }

    /// The typed routine reference. Borrows the parse tree.
    pub fn object(self: AlterFunctionStmt) err.Error!ObjectRef {
        const raw = self.raw.func orelse return err.raise(
            .internal_error,
            "PostgreSQL ALTER FUNCTION has no routine",
            .{},
        );
        return ObjectRef.init(self.raw.objtype, null, @ptrCast(raw));
    }

    /// The option action list (IMMUTABLE, STRICT, COST, SET, ...).
    pub fn actions(self: AlterFunctionStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.actions));
    }
};

/// A raw CREATE AGGREGATE, OPERATOR, TYPE, COLLATION or TEXT SEARCH statement
/// with definition options.
pub const DefineStmt = struct {
    raw: *c.DefineStmt,
    pub const node_tag: NodeTag = .define;

    /// The kind of object being defined.
    pub fn objectType(self: DefineStmt) ObjectType {
        return @fromBackingInt(self.raw.kind);
    }

    /// The possibly schema-qualified object name. Borrows the parse tree.
    pub fn name(self: DefineStmt) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.defnames));
    }

    /// The typed object reference with its name target. Borrows the parse tree.
    pub fn object(self: DefineStmt) err.Error!ObjectRef {
        const raw = self.raw.defnames orelse return err.raise(
            .internal_error,
            "PostgreSQL definition has no object name",
            .{},
        );
        return ObjectRef.init(self.raw.kind, null, @ptrCast(raw));
    }

    /// True for the pre-8.2 aggregate definition syntax.
    pub fn oldStyle(self: DefineStmt) bool {
        return self.raw.oldstyle;
    }

    /// True when IF NOT EXISTS was written.
    pub fn ifNotExists(self: DefineStmt) bool {
        return self.raw.if_not_exists;
    }

    /// True when OR REPLACE was written, as for CREATE OR REPLACE AGGREGATE.
    pub fn replace(self: DefineStmt) bool {
        return self.raw.replace;
    }

    /// The definition option list, checked as DefElems.
    pub fn definition(self: DefineStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.definition));
    }
};

/// A raw ALTER TEXT SEARCH DICTIONARY statement.
pub const AlterTsDictionaryStmt = struct {
    raw: *c.AlterTSDictionaryStmt,
    pub const node_tag: NodeTag = .alter_ts_dictionary;

    /// The possibly schema-qualified dictionary name. Borrows the parse tree.
    pub fn name(self: AlterTsDictionaryStmt) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.dictname));
    }

    /// The kind of object altered, always `.tsdictionary`.
    pub fn objectType(self: AlterTsDictionaryStmt) ObjectType {
        _ = self;
        return .tsdictionary;
    }

    /// The typed dictionary reference with its name target. Borrows the parse
    /// tree.
    pub fn object(self: AlterTsDictionaryStmt) err.Error!ObjectRef {
        const raw = self.raw.dictname orelse return err.raise(
            .internal_error,
            "PostgreSQL ALTER TEXT SEARCH DICTIONARY has no dictionary name",
            .{},
        );
        return ObjectRef.init(c.OBJECT_TSDICTIONARY, null, @ptrCast(raw));
    }

    /// The dictionary option list, checked as DefElems.
    pub fn options(self: AlterTsDictionaryStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw ALTER SERVER statement. Its options carry SET, ADD and DROP actions.
pub const AlterForeignServerStmt = struct {
    raw: *c.AlterForeignServerStmt,
    pub const node_tag: NodeTag = .alter_foreign_server;

    /// The option list, checked as DefElems.
    pub fn options(self: AlterForeignServerStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// The partition strategy of a partitioned table or partition bound.
/// Non-exhaustive: a DEFAULT bound has no strategy, and future servers may
/// add one.
pub const PartitionStrategy = enum(u32) {
    list = c.PARTITION_STRATEGY_LIST,
    range = c.PARTITION_STRATEGY_RANGE,
    hash = c.PARTITION_STRATEGY_HASH,
    _,
};

/// The kind of a PostgreSQL `Constraint`.
pub const ConstraintKind = enum(u32) {
    null = c.CONSTR_NULL,
    not_null = c.CONSTR_NOTNULL,
    default = c.CONSTR_DEFAULT,
    identity = c.CONSTR_IDENTITY,
    generated = c.CONSTR_GENERATED,
    check = c.CONSTR_CHECK,
    primary = c.CONSTR_PRIMARY,
    unique = c.CONSTR_UNIQUE,
    exclusion = c.CONSTR_EXCLUSION,
    foreign = c.CONSTR_FOREIGN,
    deferrable = c.CONSTR_ATTR_DEFERRABLE,
    not_deferrable = c.CONSTR_ATTR_NOT_DEFERRABLE,
    deferred = c.CONSTR_ATTR_DEFERRED,
    immediate = c.CONSTR_ATTR_IMMEDIATE,
    enforced = c.CONSTR_ATTR_ENFORCED,
    not_enforced = c.CONSTR_ATTR_NOT_ENFORCED,
    _,
};

/// A typed PostgreSQL `Constraint` from a raw table definition. In a raw
/// CREATE TABLE, column defaults and NOT NULL live here; use `kind()` and
/// `rawExpression()` to inspect them without transforming the tree.
pub const Constraint = struct {
    raw: *c.Constraint,
    pub const node_tag: NodeTag = .constraint;

    /// The constraint kind (`contype`).
    pub fn kind(self: Constraint) ConstraintKind {
        return @fromBackingInt(self.raw.contype);
    }

    /// The constraint name, or null when unnamed. Borrows the node.
    pub fn name(self: Constraint) ?[]const u8 {
        return spanText(self.raw.conname);
    }

    /// The existing index name from `ALTER TABLE ... ADD CONSTRAINT ... USING
    /// INDEX`, or null. Borrows the node.
    pub fn existingIndex(self: Constraint) ?[]const u8 {
        return spanText(self.raw.indexname);
    }

    /// The raw CHECK, DEFAULT or generated expression, or null. The node may
    /// contain any raw expression; cast it with `Node.cast` when its tag is
    /// known.
    pub fn rawExpression(self: Constraint) ?Node {
        return Node.fromC(self.raw.raw_expr);
    }
};

/// A typed PostgreSQL `ColumnDef` from a CREATE TABLE, ALTER TABLE ADD COLUMN
/// or ALTER COLUMN TYPE subcommand.
pub const ColumnDef = struct {
    raw: *c.ColumnDef,
    pub const node_tag: NodeTag = .column_def;

    /// The column name. Borrows the node.
    pub fn name(self: ColumnDef) err.Error![]const u8 {
        return requiredText(self.raw.colname, "PostgreSQL column has no name");
    }

    /// The column type name, or null for a typed-table column option. Borrows
    /// the node; use `TypeName.qualifiedName()` for its name parts.
    pub fn typeName(self: ColumnDef) ?TypeName {
        return castNode(TypeName, self.raw.typeName);
    }

    /// The raw default expression (`raw_default`), or null. In a raw CREATE
    /// TABLE, a DEFAULT clause is a `Constraint` in `constraints()`;
    /// PostgreSQL moves it to `raw_default` during analysis. For ALTER COLUMN
    /// TYPE, this holds the USING expression.
    pub fn rawDefault(self: ColumnDef) ?Node {
        return Node.fromC(self.raw.raw_default);
    }

    /// The column's constraint list, checked as `Constraint` nodes.
    pub fn constraints(self: ColumnDef) err.Error!List(Constraint) {
        return List(Constraint).init(@ptrCast(self.raw.constraints));
    }
};

/// Which clauses PostgreSQL copies for a `LIKE` table clause.
pub const TableLikeOption = enum {
    comments,
    compression,
    constraints,
    defaults,
    generated,
    identity,
    indexes,
    statistics,
    storage,
};

/// The `INCLUDING`/`EXCLUDING` options of a `TableLikeClause`.
pub const TableLikeOptions = std.EnumSet(TableLikeOption);

/// A typed PostgreSQL `TableLikeClause` from a CREATE TABLE element list.
pub const TableLikeClause = struct {
    raw: *c.TableLikeClause,
    pub const node_tag: NodeTag = .table_like_clause;

    /// The relation named by the LIKE clause. Borrows the node.
    pub fn relation(self: TableLikeClause) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }

    /// The raw INCLUDING/EXCLUDING bitmask decoded into a set. In the raw
    /// parse tree, a plain LIKE has no flags; PostgreSQL otherwise expands it
    /// during analysis.
    pub fn options(self: TableLikeClause) TableLikeOptions {
        const masks = [_]struct { option: TableLikeOption, mask: u32 }{
            .{ .option = .comments, .mask = @intCast(c.CREATE_TABLE_LIKE_COMMENTS) },
            .{ .option = .compression, .mask = @intCast(c.CREATE_TABLE_LIKE_COMPRESSION) },
            .{ .option = .constraints, .mask = @intCast(c.CREATE_TABLE_LIKE_CONSTRAINTS) },
            .{ .option = .defaults, .mask = @intCast(c.CREATE_TABLE_LIKE_DEFAULTS) },
            .{ .option = .generated, .mask = @intCast(c.CREATE_TABLE_LIKE_GENERATED) },
            .{ .option = .identity, .mask = @intCast(c.CREATE_TABLE_LIKE_IDENTITY) },
            .{ .option = .indexes, .mask = @intCast(c.CREATE_TABLE_LIKE_INDEXES) },
            .{ .option = .statistics, .mask = @intCast(c.CREATE_TABLE_LIKE_STATISTICS) },
            .{ .option = .storage, .mask = @intCast(c.CREATE_TABLE_LIKE_STORAGE) },
        };
        var result: TableLikeOptions = .empty;
        for (masks) |entry| {
            if ((self.raw.options & entry.mask) != 0) result.insert(entry.option);
        }
        return result;
    }
};

/// A typed PostgreSQL `PartitionElem` from a partition key specification.
pub const PartitionElem = struct {
    raw: *c.PartitionElem,
    pub const node_tag: NodeTag = .partition_elem;

    /// The partitioning column name, or null when the key is an expression.
    /// Borrows the parse tree.
    pub fn name(self: PartitionElem) ?[]const u8 {
        return spanText(self.raw.name);
    }

    /// The raw partitioning expression, or null for a plain column.
    pub fn expression(self: PartitionElem) ?Node {
        return Node.fromC(self.raw.expr);
    }

    /// The optional COLLATE name parts; empty when unspecified.
    pub fn collation(self: PartitionElem) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.collation));
    }

    /// The optional operator class name parts; empty when unspecified.
    pub fn opclass(self: PartitionElem) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.opclass));
    }
};

/// A typed PostgreSQL `PartitionSpec` from a PARTITION BY clause.
pub const PartitionSpec = struct {
    raw: *c.PartitionSpec,
    pub const node_tag: NodeTag = .partition_spec;

    /// The partition strategy.
    pub fn strategy(self: PartitionSpec) PartitionStrategy {
        return @fromBackingInt(@as(u32, @intCast(self.raw.strategy)));
    }

    /// The partitioning keys, checked as `PartitionElem` nodes.
    pub fn keys(self: PartitionSpec) err.Error!List(PartitionElem) {
        return List(PartitionElem).init(@ptrCast(self.raw.partParams));
    }
};

/// A typed PostgreSQL `PartitionBoundSpec` from a PARTITION OF or ATTACH
/// PARTITION clause. In the raw parse tree, bound datums are raw expressions
/// (`A_Const`, `ColumnRef`, ...), not analyzed `PartitionRangeDatum` nodes.
pub const PartitionBoundSpec = struct {
    raw: *c.PartitionBoundSpec,
    pub const node_tag: NodeTag = .partition_bound_spec;

    /// The partition strategy. A DEFAULT bound leaves it unspecified;
    /// check `isDefault()` first when that is possible.
    pub fn strategy(self: PartitionBoundSpec) PartitionStrategy {
        return @fromBackingInt(@as(u32, self.raw.strategy));
    }

    /// True for the DEFAULT partition bound.
    pub fn isDefault(self: PartitionBoundSpec) bool {
        return self.raw.is_default;
    }

    /// The hash modulus, or null for a non-hash bound.
    pub fn modulus(self: PartitionBoundSpec) ?i32 {
        if (self.strategy() != .hash) return null;
        return @intCast(self.raw.modulus);
    }

    /// The hash remainder, or null for a non-hash bound.
    pub fn remainder(self: PartitionBoundSpec) ?i32 {
        if (self.strategy() != .hash) return null;
        return @intCast(self.raw.remainder);
    }

    pub const Source = enum { list, lower, upper };

    pub const Value = union(enum) {
        minvalue,
        maxvalue,
        expression: Expression,
    };

    /// Resolve one raw datum before coercion to the partition key type.
    /// No parent lookup, constant folding or bound validation. Null means
    /// the selected list has no datum at that zero-based index.
    pub fn resolve(self: PartitionBoundSpec, source: Source, index: usize) err.Error!?Value {
        const datums = switch (source) {
            .list => try self.listDatums(),
            .lower => try self.lowerDatums(),
            .upper => try self.upperDatums(),
        };
        const node = datums.get(index) orelse return null;
        // transformPartitionRangeBounds recognizes only bare, single-field
        // ColumnRefs as infinities. Let transformExpr diagnose other names.
        if (source != .list) {
            if (try infinity(node)) |value| return value;
        }
        const expr = try resolveExpression(node, .partition_bound);
        return .{ .expression = expr };
    }

    fn infinity(node: Node) err.Error!?Value {
        if (node.tag() != .column_ref) return null;
        const ref: *c.ColumnRef = @ptrCast(@alignCast(node.raw));
        const fields: List(Node) = try .init(@ptrCast(ref.fields));
        if (fields.len() != 1) return null;
        const field = fields.get(0) orelse return null;
        if (field.tag() != .string) return null;
        const name = try stringText(field);
        if (mem.eql(u8, name, "minvalue")) return .minvalue;
        if (mem.eql(u8, name, "maxvalue")) return .maxvalue;
        return null;
    }

    /// The raw LIST partition expressions; empty for other strategies.
    pub fn listDatums(self: PartitionBoundSpec) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.listdatums));
    }

    /// The raw lower RANGE partition expressions; empty for other strategies.
    pub fn lowerDatums(self: PartitionBoundSpec) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.lowerdatums));
    }

    /// The raw upper RANGE partition expressions; empty for other strategies.
    pub fn upperDatums(self: PartitionBoundSpec) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.upperdatums));
    }
};

/// A typed PostgreSQL `PartitionCmd`, the definition of ALTER TABLE ATTACH
/// or DETACH PARTITION.
pub const PartitionCmd = struct {
    raw: *c.PartitionCmd,
    pub const node_tag: NodeTag = .partition_cmd;

    /// The partition relation named by the command (`name`). Borrows the node.
    pub fn relation(self: PartitionCmd) err.Error!RangeVar {
        return requiredRangeVar(self.raw.name);
    }

    /// The bound to attach, or null for DETACH.
    pub fn bound(self: PartitionCmd) ?PartitionBoundSpec {
        return castNode(PartitionBoundSpec, self.raw.bound);
    }

    /// True when the command asked for CONCURRENTLY.
    pub fn concurrent(self: PartitionCmd) bool {
        return self.raw.concurrent;
    }
};

/// A raw CREATE TABLE statement. Foreign and partitioned tables embed it too;
/// the outer statement owns the target relation.
pub const CreateStmt = struct {
    raw: *c.CreateStmt,
    pub const node_tag: NodeTag = .create;

    /// The table being created. Borrows the node.
    pub fn relation(self: CreateStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }

    /// The raw WITH clause option list, checked as DefElems.
    pub fn options(self: CreateStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }

    /// The raw table element list. In a raw parse tree this mixes
    /// `ColumnDef`, `TableLikeClause`, and `Constraint` nodes; cast each with
    /// `Node.cast`.
    pub fn tableElements(self: CreateStmt) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.tableElts));
    }

    /// The parent relations from INHERITS or PARTITION OF, checked as
    /// `RangeVar` nodes.
    pub fn inhRelations(self: CreateStmt) err.Error!List(RangeVar) {
        return List(RangeVar).init(@ptrCast(self.raw.inhRelations));
    }

    /// The partition key specification from PARTITION BY, or null.
    pub fn partitionSpec(self: CreateStmt) ?PartitionSpec {
        return castNode(PartitionSpec, self.raw.partspec);
    }

    /// The partition bound from PARTITION OF ... FOR VALUES, or null.
    pub fn partitionBound(self: CreateStmt) ?PartitionBoundSpec {
        return castNode(PartitionBoundSpec, self.raw.partbound);
    }

    /// The parent of a PARTITION OF table, or null for a non-partition. The
    /// raw tree stores it in `inhRelations`; this returns the first parent
    /// when a partition bound is present.
    pub fn partitionParent(self: CreateStmt) err.Error!?RangeVar {
        if (self.partitionBound() == null) return null;
        return (try self.inhRelations()).get(0);
    }
};

/// The ALTER TABLE subcommand kinds carried by `AlterTableCmd.subtype`.
/// Non-exhaustive so a future server's subcommand still decodes.
pub const AlterTableAction = enum(u32) {
    add_column = c.AT_AddColumn,
    add_column_to_view = c.AT_AddColumnToView,
    column_default = c.AT_ColumnDefault,
    cooked_column_default = c.AT_CookedColumnDefault,
    drop_not_null = c.AT_DropNotNull,
    set_not_null = c.AT_SetNotNull,
    set_expression = c.AT_SetExpression,
    drop_expression = c.AT_DropExpression,
    set_statistics = c.AT_SetStatistics,
    set_options = c.AT_SetOptions,
    reset_options = c.AT_ResetOptions,
    set_storage = c.AT_SetStorage,
    set_compression = c.AT_SetCompression,
    drop_column = c.AT_DropColumn,
    add_index = c.AT_AddIndex,
    re_add_index = c.AT_ReAddIndex,
    add_constraint = c.AT_AddConstraint,
    re_add_constraint = c.AT_ReAddConstraint,
    re_add_domain_constraint = c.AT_ReAddDomainConstraint,
    alter_constraint = c.AT_AlterConstraint,
    validate_constraint = c.AT_ValidateConstraint,
    add_index_constraint = c.AT_AddIndexConstraint,
    drop_constraint = c.AT_DropConstraint,
    re_add_comment = c.AT_ReAddComment,
    alter_column_type = c.AT_AlterColumnType,
    alter_column_generic_options = c.AT_AlterColumnGenericOptions,
    change_owner = c.AT_ChangeOwner,
    cluster_on = c.AT_ClusterOn,
    drop_cluster = c.AT_DropCluster,
    set_logged = c.AT_SetLogged,
    set_unlogged = c.AT_SetUnLogged,
    drop_oids = c.AT_DropOids,
    set_access_method = c.AT_SetAccessMethod,
    set_table_space = c.AT_SetTableSpace,
    set_rel_options = c.AT_SetRelOptions,
    reset_rel_options = c.AT_ResetRelOptions,
    replace_rel_options = c.AT_ReplaceRelOptions,
    enable_trig = c.AT_EnableTrig,
    enable_always_trig = c.AT_EnableAlwaysTrig,
    enable_replica_trig = c.AT_EnableReplicaTrig,
    disable_trig = c.AT_DisableTrig,
    enable_trig_all = c.AT_EnableTrigAll,
    disable_trig_all = c.AT_DisableTrigAll,
    enable_trig_user = c.AT_EnableTrigUser,
    disable_trig_user = c.AT_DisableTrigUser,
    enable_rule = c.AT_EnableRule,
    enable_always_rule = c.AT_EnableAlwaysRule,
    enable_replica_rule = c.AT_EnableReplicaRule,
    disable_rule = c.AT_DisableRule,
    add_inherit = c.AT_AddInherit,
    drop_inherit = c.AT_DropInherit,
    add_of = c.AT_AddOf,
    drop_of = c.AT_DropOf,
    replica_identity = c.AT_ReplicaIdentity,
    enable_row_security = c.AT_EnableRowSecurity,
    disable_row_security = c.AT_DisableRowSecurity,
    force_row_security = c.AT_ForceRowSecurity,
    no_force_row_security = c.AT_NoForceRowSecurity,
    generic_options = c.AT_GenericOptions,
    attach_partition = c.AT_AttachPartition,
    detach_partition = c.AT_DetachPartition,
    detach_partition_finalize = c.AT_DetachPartitionFinalize,
    add_identity = c.AT_AddIdentity,
    set_identity = c.AT_SetIdentity,
    drop_identity = c.AT_DropIdentity,
    re_add_statistics = c.AT_ReAddStatistics,
    _,
};

/// A typed PostgreSQL `AlterTableCmd`. Its `definition()` is the raw
/// subcommand payload; the typed accessors check its tag before casting.
pub const AlterTableCmd = struct {
    raw: *c.AlterTableCmd,
    pub const node_tag: NodeTag = .alter_table_cmd;

    /// The ALTER TABLE subcommand kind.
    pub fn action(self: AlterTableCmd) AlterTableAction {
        return @fromBackingInt(self.raw.subtype);
    }

    /// The column, constraint, trigger or other object name, or null when the
    /// subcommand does not name one. Borrows the node.
    pub fn name(self: AlterTableCmd) ?[]const u8 {
        return spanText(self.raw.name);
    }

    /// The raw subcommand payload (`def`), or null.
    pub fn definition(self: AlterTableCmd) ?Node {
        return Node.fromC(self.raw.def);
    }

    /// The payload as a `ColumnDef` when it has that tag; otherwise null.
    pub fn columnDef(self: AlterTableCmd) ?ColumnDef {
        return castNode(ColumnDef, self.raw.def);
    }

    /// The payload as a `PartitionCmd` when it has that tag; otherwise null.
    pub fn partition(self: AlterTableCmd) ?PartitionCmd {
        return castNode(PartitionCmd, self.raw.def);
    }

    /// The payload as a `Constraint` when it has that tag; otherwise null.
    pub fn constraint(self: AlterTableCmd) ?Constraint {
        return castNode(Constraint, self.raw.def);
    }

    /// The parent relation of INHERIT or NO INHERIT, or null for other
    /// subcommands.
    pub fn parent(self: AlterTableCmd) ?RangeVar {
        return castNode(RangeVar, self.raw.def);
    }

    /// True when the subcommand asked to skip a missing object.
    pub fn missingOk(self: AlterTableCmd) bool {
        return self.raw.missing_ok;
    }

    /// True when the subcommand asked to recurse.
    pub fn recurse(self: AlterTableCmd) bool {
        return self.raw.recurse;
    }
};

/// A raw ALTER TABLE (or ALTER FOREIGN TABLE) statement. Its subcommands
/// live in `commands()`.
pub const AlterTableStmt = struct {
    raw: *c.AlterTableStmt,
    pub const node_tag: NodeTag = .alter_table;

    /// The kind of object altered: `.table`, `.index`, `.sequence`, `.view`,
    /// `.matview`, `.foreign_table`, or `.type` for ALTER TYPE attribute
    /// changes.
    pub fn objectType(self: AlterTableStmt) ObjectType {
        return @fromBackingInt(self.raw.objtype);
    }

    /// The strongest lock requested by the subcommands. Acquires no lock.
    pub fn lockMode(self: AlterTableStmt) err.Error!LockMode {
        const mode = try guard.call(c.AlterTableGetLockLevel, .{self.raw.cmds});
        return @fromBackingInt(mode);
    }

    /// The table being altered. Borrows the node.
    pub fn relation(self: AlterTableStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }

    /// The subcommands, checked as `AlterTableCmd` nodes.
    pub fn commands(self: AlterTableStmt) err.Error!List(AlterTableCmd) {
        return List(AlterTableCmd).init(@ptrCast(self.raw.cmds));
    }

    /// Analyze a copy of the USING clause at a zero-based subcommand index.
    /// Return null for an absent clause or index. Keep the statement's table
    /// lock until transaction end. The result precedes target type coercion.
    pub fn resolveUsing(self: AlterTableStmt, index: usize) err.Error!?Expression {
        const cmd = (try self.commands()).get(index) orelse return null;
        if (cmd.action() != .alter_column_type) return null;
        const column = cmd.columnDef() orelse return null;
        const raw = column.rawDefault() orelse return null;
        const expr = try resolveExpression(raw, .{ .alter_using = self });
        return expr;
    }

    /// True for ALTER TABLE IF EXISTS.
    pub fn missingOk(self: AlterTableStmt) bool {
        return self.raw.missing_ok;
    }
};

/// A raw CREATE INDEX statement, wrapped for its relation target and WITH
/// options.
pub const IndexStmt = struct {
    raw: *c.IndexStmt,
    pub const node_tag: NodeTag = .index;

    pub fn concurrently(self: IndexStmt) bool {
        return self.raw.concurrent;
    }

    /// The initial table lock selected by ProcessUtility, before DefineIndex.
    pub fn lockMode(self: IndexStmt) LockMode {
        return if (self.concurrently()) .share_update_exclusive else .share;
    }

    /// The relation the index is built on. Borrows the node.
    pub fn relation(self: IndexStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }

    /// The WITH clause option list, checked as DefElems.
    pub fn options(self: IndexStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw CREATE TRIGGER statement, wrapped for its relation target.
pub const CreateTrigStmt = struct {
    raw: *c.CreateTrigStmt,
    pub const node_tag: NodeTag = .create_trig;

    /// The relation the trigger fires on. Borrows the node.
    pub fn relation(self: CreateTrigStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }
};

/// A raw CREATE POLICY statement, wrapped for its relation target.
pub const CreatePolicyStmt = struct {
    raw: *c.CreatePolicyStmt,
    pub const node_tag: NodeTag = .create_policy;

    /// The table the policy applies to (`table`). Borrows the node.
    pub fn relation(self: CreatePolicyStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.table);
    }
};

/// A raw ALTER POLICY statement, wrapped for its relation target.
pub const AlterPolicyStmt = struct {
    raw: *c.AlterPolicyStmt,
    pub const node_tag: NodeTag = .alter_policy;

    /// The table the policy applies to (`table`). Borrows the node.
    pub fn relation(self: AlterPolicyStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.table);
    }
};

/// A raw CREATE EXTENSION statement.
pub const CreateExtensionStmt = struct {
    raw: *c.CreateExtensionStmt,
    pub const node_tag: NodeTag = .create_extension;

    /// The extension name. Borrows the parse tree.
    pub fn extensionName(self: CreateExtensionStmt) err.Error![]const u8 {
        return requiredText(self.raw.extname, "CREATE EXTENSION has no extension name");
    }

    /// True when IF NOT EXISTS was written.
    pub fn ifNotExists(self: CreateExtensionStmt) bool {
        return self.raw.if_not_exists;
    }

    /// The WITH options: `schema`, `new_version`, and `cascade`.
    pub fn options(self: CreateExtensionStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw ALTER EXTENSION UPDATE statement.
pub const AlterExtensionStmt = struct {
    raw: *c.AlterExtensionStmt,
    pub const node_tag: NodeTag = .alter_extension;

    /// The extension name. Borrows the parse tree.
    pub fn extensionName(self: AlterExtensionStmt) err.Error![]const u8 {
        return requiredText(self.raw.extname, "ALTER EXTENSION has no extension name");
    }

    /// The UPDATE options: `new_version`.
    pub fn options(self: AlterExtensionStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }
};

/// A raw ALTER EXTENSION ADD or DROP statement.
pub const AlterExtensionContentsStmt = struct {
    raw: *c.AlterExtensionContentsStmt,
    pub const node_tag: NodeTag = .alter_extension_contents;

    /// The extension name. Borrows the parse tree.
    pub fn extensionName(self: AlterExtensionContentsStmt) err.Error![]const u8 {
        return requiredText(self.raw.extname, "ALTER EXTENSION has no extension name");
    }

    /// The ADD or DROP action.
    pub fn action(self: AlterExtensionContentsStmt) ExtensionAction {
        return if (self.raw.action > 0) .add else .drop;
    }

    /// The kind of object added or dropped.
    pub fn objectType(self: AlterExtensionContentsStmt) ObjectType {
        return @fromBackingInt(self.raw.objtype);
    }

    /// The typed object reference. Borrows the statement's parse tree.
    pub fn object(self: AlterExtensionContentsStmt) err.Error!ObjectRef {
        return ObjectRef.init(self.raw.objtype, null, self.raw.object);
    }
};

/// A raw ALTER ... OWNER TO statement.
pub const AlterOwnerStmt = struct {
    raw: *c.AlterOwnerStmt,
    pub const node_tag: NodeTag = .alter_owner;

    /// The kind of object whose owner changes.
    pub fn objectType(self: AlterOwnerStmt) ObjectType {
        return @fromBackingInt(self.raw.objectType);
    }

    /// The typed object reference. Uses `relation` when Postgres stores the target there.
    pub fn object(self: AlterOwnerStmt) err.Error!ObjectRef {
        return ObjectRef.init(self.raw.objectType, self.raw.relation, self.raw.object);
    }

    /// The new owner role specification.
    pub fn newOwner(self: AlterOwnerStmt) err.Error!RoleSpec {
        const owner = self.raw.newowner orelse return err.raise(
            .internal_error,
            "ALTER OWNER has no owner",
            .{},
        );
        return requireNode(RoleSpec, .{ .raw = @ptrCast(owner) });
    }
};

/// A raw ALTER ... SET SCHEMA statement.
pub const AlterObjectSchemaStmt = struct {
    raw: *c.AlterObjectSchemaStmt,
    pub const node_tag: NodeTag = .alter_object_schema;

    /// The kind of object moved to the new schema.
    pub fn objectType(self: AlterObjectSchemaStmt) ObjectType {
        return @fromBackingInt(self.raw.objectType);
    }

    /// The typed object reference. Uses `relation` when Postgres stores the target there.
    pub fn object(self: AlterObjectSchemaStmt) err.Error!ObjectRef {
        return ObjectRef.init(self.raw.objectType, self.raw.relation, self.raw.object);
    }

    /// The target schema name. Borrows the parse tree.
    pub fn newSchema(self: AlterObjectSchemaStmt) err.Error![]const u8 {
        return requiredText(self.raw.newschema, "ALTER SET SCHEMA has no schema name");
    }

    /// True when IF EXISTS was written.
    pub fn missingOk(self: AlterObjectSchemaStmt) bool {
        return self.raw.missing_ok;
    }
};

/// A raw statement from `pg_parse_query`.
pub const RawStmt = struct {
    raw: *c.RawStmt,

    pub const node_tag: NodeTag = .raw;

    /// The statement node, or null when the raw statement has no statement.
    pub fn stmt(self: RawStmt) ?Node {
        return Node.fromC(self.raw.stmt);
    }

    /// Byte offset into the query string, or -1 when unknown.
    pub fn location(self: RawStmt) i32 {
        return self.raw.stmt_location;
    }

    /// Byte length of the statement, or 0 when it runs to the end.
    pub fn length(self: RawStmt) i32 {
        return self.raw.stmt_len;
    }
};

/// A raw UPDATE statement. Inspect its WHERE presence with `hasWhereClause`.
pub const UpdateStmt = struct {
    raw: *c.UpdateStmt,

    pub const node_tag: NodeTag = .update;

    pub fn whereClause(self: UpdateStmt) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    pub fn hasWhereClause(self: UpdateStmt) bool {
        return self.raw.whereClause != null;
    }
};

/// A raw DELETE statement. Inspect its WHERE presence with `hasWhereClause`.
pub const DeleteStmt = struct {
    raw: *c.DeleteStmt,

    pub const node_tag: NodeTag = .delete;

    pub fn whereClause(self: DeleteStmt) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    pub fn hasWhereClause(self: DeleteStmt) bool {
        return self.raw.whereClause != null;
    }
};

/// A raw SELECT statement.
pub const SelectStmt = struct {
    raw: *c.SelectStmt,

    pub const node_tag: NodeTag = .select;

    pub fn whereClause(self: SelectStmt) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    pub fn hasWhereClause(self: SelectStmt) bool {
        return self.raw.whereClause != null;
    }

    /// The FROM items as PostgreSQL nodes. Cast entries to `RangeVar` for
    /// table references.
    pub fn fromClause(self: SelectStmt) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.fromClause));
    }
};

fn nodeTagOf(ptr: *anyopaque) NodeTag {
    const node: *c.Node = @ptrCast(@alignCast(ptr));
    return @fromBackingInt(node.type);
}

/// A borrowed PostgreSQL List, typed by its element kind.
///
/// `T` is a pointer type, `Node`, a node wrapper type (a struct with a `raw` pointer
/// field and a `node_tag`), `i32`, `pguana.Oid`, or `pguana.Xid`. The list's
/// `NodeTag` is checked at construction; for node wrappers every non-null
/// element must match its declared tag. `List(Node)` accepts mixed node tags.
/// Empty lists are represented by `null`
/// in PostgreSQL and are valid for every element type.
///
/// `get(i)` returns null for an out-of-range index or a null pointer cell.
/// `iterator()` skips null pointer cells, so use `get(i)` when positional
/// indexes matter.
pub fn List(comptime T: type) type {
    const kind = kindFor(T);
    const expected: NodeTag = switch (kind) {
        .pointer, .node => .list,
        .int => .int_list,
        .oid => .oid_list,
        .xid => .xid_list,
    };

    return struct {
        const Self = @This();

        raw: ?*c.List,

        /// Wrap a borrowed PostgreSQL list. Returns an error when the list tag
        /// does not match the element type.
        pub fn init(raw: ?*c.List) err.Error!Self {
            if (raw) |list| {
                const tag: NodeTag = @fromBackingInt(list.type);
                if (tag != expected) {
                    return err.raise(
                        .internal_error,
                        "PostgreSQL list tag does not match the element type",
                        .{},
                    );
                }
                if (comptime kind == .node and T != Node) {
                    const count: usize = if (list.length > 0) @intCast(list.length) else 0;
                    var i: usize = 0;
                    while (i < count) : (i += 1) {
                        const ptr = list.elements[i].ptr_value orelse continue;
                        if (nodeTagOf(ptr) != T.node_tag) {
                            return err.raise(
                                .internal_error,
                                "PostgreSQL list element has an unexpected node tag",
                                .{},
                            );
                        }
                    }
                }
            }
            return .{ .raw = raw };
        }

        pub fn len(self: Self) usize {
            const list = self.raw orelse return 0;
            if (list.length <= 0) return 0;
            return @intCast(list.length);
        }

        pub fn isEmpty(self: Self) bool {
            return self.len() == 0;
        }

        /// Return the element at `index`, or null when `index` is out of range
        /// or the cell is a null pointer.
        pub fn get(self: Self, index: usize) ?T {
            const list = self.raw orelse return null;
            if (index >= self.len()) return null;
            const cell = list.elements[index];
            if (comptime kind == .int) return cell.int_value;
            if (comptime kind == .oid) return .{ .value = cell.oid_value };
            if (comptime kind == .xid) return .{ .value = cell.xid_value };
            const ptr = cell.ptr_value orelse return null;
            if (comptime kind == .pointer) return @ptrCast(@alignCast(ptr));
            if (T != Node and nodeTagOf(ptr) != T.node_tag) return null;
            return .{ .raw = @ptrCast(@alignCast(ptr)) };
        }

        /// Iterate borrowed elements, skipping null pointer cells.
        pub fn iterator(self: Self) Iterator {
            return .{ .list = self, .index = 0 };
        }

        pub const Iterator = struct {
            list: Self,
            index: usize,

            /// Return the next borrowed element, or null at the end.
            pub fn next(self: *Iterator) ?T {
                while (self.index < self.list.len()) {
                    const index = self.index;
                    self.index += 1;
                    if (self.list.get(index)) |value| return value;
                }
                return null;
            }
        };
    };
}

const ListKind = enum { pointer, node, int, oid, xid };

fn kindFor(comptime T: type) ListKind {
    if (@typeInfo(T) == .pointer) return .pointer;
    if (T == Node) return .node;
    if (T == types.Oid) return .oid;
    if (T == types.Xid) return .xid;
    if (T == i32 or T == c_int) return .int;
    if (@typeInfo(T) == .@"struct" and @hasField(T, "raw")) {
        if (!@hasDecl(T, "node_tag")) {
            @compileError("pguana: a List node wrapper must declare node_tag");
        }
        return .node;
    }
    @compileError("pguana: unsupported List element type " ++ @typeName(T));
}

/// Compatibility alias for `ColumnName`.
pub const PublicationColumn = ColumnName;

/// A borrowed column name from a PostgreSQL list of identifiers.
pub const ColumnName = struct {
    raw: *c.String,
    pub const node_tag: NodeTag = .string;

    /// The column name. Borrows the parse tree.
    pub fn name(self: ColumnName) err.Error![]const u8 {
        return requiredText(self.raw.sval, "PostgreSQL column has no name");
    }
};

/// The kind of a publication target in a raw parse tree. Non-exhaustive so a
/// kind added by a later server still decodes.
pub const PublicationObjectKind = enum(u32) {
    table = c.PUBLICATIONOBJ_TABLE,
    schema = c.PUBLICATIONOBJ_TABLES_IN_SCHEMA,
    current_schema = c.PUBLICATIONOBJ_TABLES_IN_CUR_SCHEMA,
    continuation = c.PUBLICATIONOBJ_CONTINUATION,
    except_table = if (c.PG_VERSION_NUM >= 190000)
        c.PUBLICATIONOBJ_EXCEPT_TABLE
    else
        std.math.maxInt(u32),
    _,
};

/// A borrowed publication table target. The relation, columns and filter are
/// read from the parse tree; nothing is resolved or analyzed.
pub const PublicationTable = struct {
    raw: *c.PublicationTable,
    pub const node_tag: NodeTag = .publication_table;

    /// The target relation. Borrows the node.
    pub fn relation(self: PublicationTable) err.Error!RangeVar {
        return castNode(RangeVar, self.raw.relation) orelse err.raise(
            .internal_error,
            "PostgreSQL publication table has no relation",
            .{},
        );
    }

    /// The column list in source order. An empty list publishes every column.
    /// Borrows the parse tree.
    pub fn columns(self: PublicationTable) err.Error!List(ColumnName) {
        return List(ColumnName).init(@ptrCast(self.raw.columns));
    }

    /// The raw `WHERE` filter expression, not analyzed or copied. Borrows the
    /// parse tree.
    pub fn whereClause(self: PublicationTable) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    /// True when this table is excluded by a PostgreSQL 19 `EXCEPT` clause.
    /// Always false before PostgreSQL 19.
    pub fn isExcept(self: PublicationTable) bool {
        if (c.PG_VERSION_NUM >= 190000) return self.raw.except;
        return false;
    }
};

/// A borrowed publication target from a `FOR` or `ADD`/`DROP`/`SET` list.
pub const PublicationObjSpec = struct {
    raw: *c.PublicationObjSpec,
    pub const node_tag: NodeTag = .publication_obj_spec;

    /// The decoded target kind. PostgreSQL resolves continuation entries
    /// before it returns the parse tree.
    pub fn kind(self: PublicationObjSpec) PublicationObjectKind {
        return @fromBackingInt(self.raw.pubobjtype);
    }

    /// The schema name for a `.schema` target, or null for other kinds.
    /// Borrows the parse tree.
    pub fn name(self: PublicationObjSpec) ?[]const u8 {
        if (self.kind() != .schema) return null;
        return spanText(self.raw.name);
    }

    /// The table target for `.table` or `.except_table`, or null for schema
    /// targets. Borrows the parse tree.
    pub fn table(self: PublicationObjSpec) ?PublicationTable {
        return castNode(PublicationTable, self.raw.pubtable);
    }

    /// Byte offset of the target in the SQL string, or -1 when unknown.
    pub fn location(self: PublicationObjSpec) i32 {
        return self.raw.location;
    }
};

/// The typed action of an `ALTER PUBLICATION` statement. Non-exhaustive so a
/// future server action still decodes.
pub const PublicationAction = enum(u32) {
    add = c.AP_AddObjects,
    drop = c.AP_DropObjects,
    set = c.AP_SetObjects,
    _,
};

/// A raw `CREATE PUBLICATION` statement. Targets and options borrow the parse
/// tree; no catalog lookup or parse analysis runs.
pub const CreatePublicationStmt = struct {
    raw: *c.CreatePublicationStmt,
    pub const node_tag: NodeTag = .create_publication;

    /// The publication name. Borrows the parse tree.
    pub fn name(self: CreatePublicationStmt) err.Error![]const u8 {
        return requiredText(self.raw.pubname, "PostgreSQL CREATE PUBLICATION has no name");
    }

    /// The `WITH` options, checked as `DefElem` nodes. An empty list means no
    /// options were written.
    pub fn options(self: CreatePublicationStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }

    /// The publication targets in source order. PostgreSQL 19 `EXCEPT` tables
    /// appear as `.except_table` targets. Borrows the parse tree.
    pub fn targets(self: CreatePublicationStmt) err.Error!List(PublicationObjSpec) {
        return List(PublicationObjSpec).init(@ptrCast(self.raw.pubobjects));
    }

    /// True for `FOR ALL TABLES`.
    pub fn forAllTables(self: CreatePublicationStmt) bool {
        return self.raw.for_all_tables;
    }

    /// True for `FOR ALL SEQUENCES`, added by PostgreSQL 19. Always false
    /// before PostgreSQL 19.
    pub fn forAllSequences(self: CreatePublicationStmt) bool {
        if (c.PG_VERSION_NUM >= 190000) return self.raw.for_all_sequences;
        return false;
    }
};

/// A raw `ALTER PUBLICATION` statement. Targets and options borrow the parse
/// tree; no catalog lookup or parse analysis runs.
pub const AlterPublicationStmt = struct {
    raw: *c.AlterPublicationStmt,
    pub const node_tag: NodeTag = .alter_publication;

    /// The publication name. Borrows the parse tree.
    pub fn name(self: AlterPublicationStmt) err.Error![]const u8 {
        return requiredText(self.raw.pubname, "PostgreSQL ALTER PUBLICATION has no name");
    }

    /// The `SET` options, checked as `DefElem` nodes. Empty for `ADD`, `DROP`
    /// and object-list `SET` statements.
    pub fn options(self: AlterPublicationStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }

    /// The target list for `ADD`, `DROP` and object-list `SET`. Empty for
    /// options-only `SET` statements. Borrows the parse tree.
    pub fn targets(self: AlterPublicationStmt) err.Error!List(PublicationObjSpec) {
        return List(PublicationObjSpec).init(@ptrCast(self.raw.pubobjects));
    }

    /// The `ADD`, `DROP` or `SET` action. `ALTER PUBLICATION ... SET (options)`
    /// reports `.set`; PostgreSQL leaves the raw action at its zero value for
    /// that form.
    pub fn action(self: AlterPublicationStmt) PublicationAction {
        if (self.raw.options != null) return .set;
        return @fromBackingInt(self.raw.action);
    }

    /// True for `ADD`/`DROP`/`SET` with `ALL TABLES`, or a `SET` of all tables.
    pub fn forAllTables(self: AlterPublicationStmt) bool {
        return self.raw.for_all_tables;
    }

    /// True for `SET ALL SEQUENCES`, added by PostgreSQL 19. Always false
    /// before PostgreSQL 19.
    pub fn forAllSequences(self: AlterPublicationStmt) bool {
        if (c.PG_VERSION_NUM >= 190000) return self.raw.for_all_sequences;
        return false;
    }
};

/// A raw `CREATE EVENT TRIGGER` statement. Filters and function names borrow
/// the parse tree; no catalog lookup or parse analysis runs.
pub const CreateEventTrigStmt = struct {
    raw: *c.CreateEventTrigStmt,
    pub const node_tag: NodeTag = .create_event_trig;

    /// The event trigger name. Borrows the parse tree.
    pub fn name(self: CreateEventTrigStmt) err.Error![]const u8 {
        return requiredText(
            self.raw.trigname,
            "PostgreSQL CREATE EVENT TRIGGER has no name",
        );
    }

    /// The event name (`ddl_command_start`, `ddl_command_end`, `sql_drop`,
    /// `table_rewrite`, or `login`). The raw parser does not validate it.
    pub fn eventName(self: CreateEventTrigStmt) err.Error![]const u8 {
        return requiredText(
            self.raw.eventname,
            "PostgreSQL CREATE EVENT TRIGGER has no event name",
        );
    }

    /// The `WHEN` filters, checked as `DefElem` nodes. Each filter argument is
    /// a list of strings; use `DefElem.qualifiedName()` to read the values.
    /// Empty when no `WHEN` clause was written. Borrows the parse tree.
    pub fn whenClause(self: CreateEventTrigStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.whenclause));
    }

    /// The function name parts from `EXECUTE FUNCTION` or `EXECUTE PROCEDURE`.
    /// Borrows the parse tree.
    pub fn functionName(self: CreateEventTrigStmt) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.funcname));
    }
};

/// A raw `CREATE [OR REPLACE] RULE` statement. The relation, qualification
/// and action statements borrow the parse tree; no analysis or execution
/// runs.
pub const RuleStmt = struct {
    raw: *c.RuleStmt,
    pub const node_tag: NodeTag = .rule;

    /// The relation the rule applies to. Borrows the parse tree.
    pub fn relation(self: RuleStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }

    /// The rule name. Borrows the parse tree.
    pub fn name(self: RuleStmt) err.Error![]const u8 {
        return requiredText(self.raw.rulename, "PostgreSQL CREATE RULE has no name");
    }

    /// The raw `WHERE` qualification, or null. Not analyzed.
    pub fn whereClause(self: RuleStmt) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    /// True when the rule has a `WHERE` qualification.
    pub fn hasWhereClause(self: RuleStmt) bool {
        return self.raw.whereClause != null;
    }

    /// The rule event: `ON SELECT`, `ON UPDATE`, `ON DELETE` or `ON INSERT`.
    pub fn event(self: RuleStmt) Command {
        return @fromBackingInt(self.raw.event);
    }

    /// True for `DO INSTEAD`; false for `DO` and `DO ALSO`.
    pub fn instead(self: RuleStmt) bool {
        return self.raw.instead;
    }

    /// The raw action statements in source order. `DO NOTHING` has an empty
    /// list. Cast entries with `Node.cast`. Borrows the parse tree.
    pub fn actions(self: RuleStmt) err.Error!List(Node) {
        return List(Node).init(@ptrCast(self.raw.actions));
    }

    /// True for `CREATE OR REPLACE RULE`.
    pub fn replace(self: RuleStmt) bool {
        return self.raw.replace;
    }
};

/// A raw statistics element from `CREATE STATISTICS ... ON`. It names either
/// a column or an expression; the raw parser sets exactly one.
pub const StatsElem = struct {
    raw: *c.StatsElem,
    pub const node_tag: NodeTag = .stats_elem;

    /// The referenced column name, or null when the element is an expression.
    /// Borrows the parse tree.
    pub fn name(self: StatsElem) ?[]const u8 {
        return spanText(self.raw.name);
    }

    /// The raw expression, or null when the element is a plain column.
    pub fn expression(self: StatsElem) ?Node {
        return Node.fromC(self.raw.expr);
    }
};

/// A raw `CREATE STATISTICS` statement. Names, elements and relations borrow
/// the parse tree; no catalog lookup or parse analysis runs.
pub const CreateStatsStmt = struct {
    raw: *c.CreateStatsStmt,
    pub const node_tag: NodeTag = .create_stats;

    /// The possibly schema-qualified statistics object name. Empty when the
    /// statement omitted it; PostgreSQL generates a name at execution.
    pub fn name(self: CreateStatsStmt) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.defnames));
    }

    /// The requested statistics kinds (`ndistinct`, `dependencies`, `mcv`)
    /// as written. Empty when PostgreSQL chooses the defaults. Borrows the
    /// parse tree.
    pub fn statTypes(self: CreateStatsStmt) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.stat_types));
    }

    /// The statistics elements from `ON`, each a column name or expression.
    /// Borrows the parse tree.
    pub fn expressions(self: CreateStatsStmt) err.Error!List(StatsElem) {
        return List(StatsElem).init(@ptrCast(self.raw.exprs));
    }

    /// The relations from `FROM`, checked as `RangeVar` nodes. Borrows the
    /// parse tree.
    pub fn relations(self: CreateStatsStmt) err.Error!List(RangeVar) {
        return List(RangeVar).init(@ptrCast(self.raw.relations));
    }

    /// The comment assigned by an internal statistics clone, or null. The raw
    /// parser leaves it null. Borrows the parse tree.
    pub fn comment(self: CreateStatsStmt) ?[]const u8 {
        return spanText(self.raw.stxcomment);
    }

    /// True for `IF NOT EXISTS`.
    pub fn ifNotExists(self: CreateStatsStmt) bool {
        return self.raw.if_not_exists;
    }

    /// True when `transformStatsStmt` already ran on this node. Raw parser
    /// statements report false.
    pub fn transformed(self: CreateStatsStmt) bool {
        return self.raw.transformed;
    }

    /// The owner OID assigned by `transformStatsStmt`, or null when the
    /// statement uses the current user.
    pub fn owner(self: CreateStatsStmt) ?types.Oid {
        if (self.raw.owner == c.InvalidOid) return null;
        return .{ .value = self.raw.owner };
    }
};

/// The dependency behavior of a `DROP` statement. Non-exhaustive: a value
/// added by a later server still decodes.
pub const DropBehavior = enum(u32) {
    restrict = c.DROP_RESTRICT,
    cascade = c.DROP_CASCADE,
    _,
};

/// A raw `DROP` statement. Its targets borrow the parse tree and are decoded
/// according to `objectType()`; no catalog lookup runs.
pub const DropStmt = struct {
    raw: *c.DropStmt,
    pub const node_tag: NodeTag = .drop;

    /// The kind of object being dropped (`removeType`).
    pub fn objectType(self: DropStmt) ObjectType {
        return @fromBackingInt(self.raw.removeType);
    }

    /// The RESTRICT or CASCADE behavior. The raw parser defaults to RESTRICT.
    pub fn behavior(self: DropStmt) DropBehavior {
        return @fromBackingInt(self.raw.behavior);
    }

    /// True for `IF EXISTS`.
    pub fn missingOk(self: DropStmt) bool {
        return self.raw.missing_ok;
    }

    /// True for `DROP INDEX ... CONCURRENTLY`.
    pub fn concurrently(self: DropStmt) bool {
        return self.raw.concurrent;
    }

    /// The target list in source order. Each target is decoded as an
    /// `ObjectRef` against `objectType()`; qualified name lists and single
    /// unqualified name strings both decode as `.name` (`NameParts`). A
    /// policy, rule, or trigger target is a flat name list whose final part
    /// is the object name after the relation parts. Borrows the parse tree.
    pub fn targets(self: DropStmt) err.Error!DropTargets {
        return .init(self.objectType(), @ptrCast(self.raw.objects));
    }
};

/// A borrowed list of `DROP` targets, checked against the statement's
/// `ObjectType`. `get()` and `Iterator.next()` can raise `internal_error` when a
/// raw target has a shape PostgreSQL does not produce for that object type.
pub const DropTargets = struct {
    kind: ObjectType,
    list: List(Node),

    /// Wrap the borrowed target list and check its PostgreSQL list tag.
    pub fn init(kind: ObjectType, raw: ?*c.List) err.Error!DropTargets {
        const list: List(Node) = try .init(raw);
        return .{ .kind = kind, .list = list };
    }

    pub fn len(self: DropTargets) usize {
        return self.list.len();
    }

    pub fn isEmpty(self: DropTargets) bool {
        return self.list.isEmpty();
    }

    /// Decode the target at a zero-based index. Returns null when the index is
    /// out of range or the list cell is null. Borrows the parse tree; the
    /// returned `ObjectRef` is accepted by `resolveObjectRef` and
    /// `findObjectRef`.
    pub fn get(self: DropTargets, index: usize) err.Error!?ObjectRef {
        const node = self.list.get(index) orelse return null;
        const target = try decodeDropTarget(self.kind, node);
        return target;
    }

    /// Iterate the targets in source order, skipping null list cells.
    pub fn iterator(self: DropTargets) Iterator {
        return .{ .targets = self, .index = 0 };
    }

    pub const Iterator = struct {
        targets: DropTargets,
        index: usize,

        pub fn next(self: *Iterator) err.Error!?ObjectRef {
            while (self.index < self.targets.len()) {
                const index = self.index;
                self.index += 1;
                if (try self.targets.get(index)) |target| return target;
            }
            return null;
        }
    };
};

fn decodeDropTarget(kind: ObjectType, node: Node) err.Error!ObjectRef {
    const tag = node.tag();
    const matches = switch (kind) {
        .table,
        .sequence,
        .view,
        .matview,
        .index,
        .foreign_table,
        .collation,
        .conversion,
        .statistic_ext,
        .tsparser,
        .tsdictionary,
        .tstemplate,
        .tsconfiguration,
        .policy,
        .rule,
        .trigger,
        .opclass,
        .opfamily,
        .cast,
        .transform,
        => tag == .list,
        .access_method,
        .database,
        .event_trigger,
        .extension,
        .fdw,
        .language,
        .publication,
        .schema,
        .foreign_server,
        .role,
        .subscription,
        .tablespace,
        => tag == .string,
        .type, .domain => tag == .type_name,
        .function, .procedure, .routine, .aggregate, .operator => tag == .object_with_args,
        .large_object => tag == .integer or tag == .float,
        else => false,
    };
    if (!matches) {
        return err.raise(
            .internal_error,
            "PostgreSQL DROP target does not match its object type",
            .{},
        );
    }
    return ObjectRef.init(@backingInt(kind), null, @ptrCast(node.raw));
}

/// A typed PostgreSQL `VacuumRelation`: one target of VACUUM or ANALYZE.
pub const VacuumRelation = struct {
    raw: *c.VacuumRelation,
    pub const node_tag: NodeTag = .vacuum_relation;

    /// The target relation, or null for an internal OID-only entry. Borrows
    /// the node.
    pub fn relation(self: VacuumRelation) ?RangeVar {
        return castNode(RangeVar, self.raw.relation);
    }

    /// The resolved relation OID, or null when it has not been looked up. The
    /// raw parser leaves it unresolved.
    pub fn oid(self: VacuumRelation) ?types.Oid {
        if (self.raw.oid == c.InvalidOid) return null;
        return .{ .value = @intCast(self.raw.oid) };
    }

    /// The target column list, checked as `ColumnName` nodes. Empty means
    /// every column. Borrows the parse tree.
    pub fn columns(self: VacuumRelation) err.Error!List(ColumnName) {
        return List(ColumnName).init(@ptrCast(self.raw.va_cols));
    }
};

/// A raw `VACUUM` or `ANALYZE` statement. Options use the shared `DefElem`
/// view and targets are checked `VacuumRelation` nodes.
pub const VacuumStmt = struct {
    raw: *c.VacuumStmt,
    pub const node_tag: NodeTag = .vacuum;

    /// The options (`FULL`, `FREEZE`, `VERBOSE`, `ANALYZE`, ...), checked as
    /// `DefElem` nodes. Borrows the parse tree.
    pub fn options(self: VacuumStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
    }

    /// The target relations, checked as `VacuumRelation` nodes. Empty means
    /// all relations. Borrows the parse tree.
    pub fn relations(self: VacuumStmt) err.Error!List(VacuumRelation) {
        return List(VacuumRelation).init(@ptrCast(self.raw.rels));
    }

    /// True for `VACUUM`; false for `ANALYZE`.
    pub fn isVacuum(self: VacuumStmt) bool {
        return self.raw.is_vacuumcmd;
    }
};

/// The kind of object a `REINDEX` statement targets. Non-exhaustive: a value
/// added by a later server still decodes.
pub const ReindexObjectType = enum(u32) {
    index = c.REINDEX_OBJECT_INDEX,
    table = c.REINDEX_OBJECT_TABLE,
    schema = c.REINDEX_OBJECT_SCHEMA,
    system = c.REINDEX_OBJECT_SYSTEM,
    database = c.REINDEX_OBJECT_DATABASE,
    _,
};

/// A raw `REINDEX` statement. Its `params` list uses the shared `DefElem`
/// view; `CONCURRENTLY` is appended there as a bare `concurrently` option.
pub const ReindexStmt = struct {
    raw: *c.ReindexStmt,
    pub const node_tag: NodeTag = .reindex;

    /// The kind of target: `.index`, `.table`, `.schema`, `.system`, or
    /// `.database`.
    pub fn kind(self: ReindexStmt) ReindexObjectType {
        return @fromBackingInt(self.raw.kind);
    }

    /// The table or index to reindex for `.index` and `.table`; null for
    /// `.schema`, `.system`, and `.database`, whose name is in `name()`.
    /// Borrows the node.
    pub fn relation(self: ReindexStmt) ?RangeVar {
        return castNode(RangeVar, self.raw.relation);
    }

    /// The schema or database name for `.schema` and `.database`, or null for
    /// other kinds and when `REINDEX DATABASE` omitted the current database
    /// name. Borrows the node.
    pub fn name(self: ReindexStmt) ?[]const u8 {
        return spanText(self.raw.name);
    }

    /// The option list, checked as `DefElem` nodes. `CONCURRENTLY` is added
    /// here as a `concurrently` option.
    pub fn options(self: ReindexStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.params));
    }

    /// True when the option list enables `concurrently`. Reads the options
    /// with `DefElem.boolean()` semantics; an absent option is false.
    pub fn concurrently(self: ReindexStmt) err.Error!bool {
        // ExecReindex reads options in order. The last occurrence wins.
        var options_it = (try self.options()).iterator();
        var enabled = false;
        while (options_it.next()) |option| {
            if (mem.eql(u8, try option.name(), "concurrently")) {
                enabled = try option.boolean();
            }
        }
        return enabled;
    }
};

/// A raw `REFRESH MATERIALIZED VIEW` statement.
pub const RefreshMatViewStmt = struct {
    raw: *c.RefreshMatViewStmt,
    pub const node_tag: NodeTag = .refresh_mat_view;

    /// The materialized view to refresh. Borrows the node.
    pub fn relation(self: RefreshMatViewStmt) err.Error!RangeVar {
        return requiredRangeVar(self.raw.relation);
    }

    /// True for `REFRESH MATERIALIZED VIEW CONCURRENTLY`.
    pub fn concurrently(self: RefreshMatViewStmt) bool {
        return self.raw.concurrent;
    }

    /// True for `WITH NO DATA`; false for `WITH DATA` and the default.
    pub fn skipData(self: RefreshMatViewStmt) bool {
        return self.raw.skipData;
    }
};
