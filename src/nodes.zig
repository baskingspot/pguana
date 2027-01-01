//! Typed views over PostgreSQL raw parse nodes and a borrowed typed list.
//!
//! Nodes and lists belong to the memory context that produced them. These
//! wrappers borrow those objects; they do not free or copy them.

const std = @import("std");

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");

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
    def_elem = c.T_DefElem,
    type_name = c.T_TypeName,
    string = c.T_String,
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
    variable_set = c.T_VariableSetStmt,
    variable_show = c.T_VariableShowStmt,
    view = c.T_ViewStmt,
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
        if (comptime !@hasDecl(T, "node_tag")) {
            @compileError("pguana: node type must declare node_tag");
        }
        return self.tag() == T.node_tag;
    }

    /// Check the node tag and return the typed view, or null when the node has
    /// a different tag.
    pub fn cast(self: Node, comptime T: type) ?T {
        if (comptime !@hasDecl(T, "node_tag")) {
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
        return switch (self.typeOid()) {
            .oid,
            .regproc,
            .regprocedure,
            .regoper,
            .regoperator,
            .regclass,
            .regtype,
            .regconfig,
            .regdictionary,
            .regnamespace,
            .regrole,
            .regcollation,
            => .{ .value = @truncate(literal.datum) },
            else => null,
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

    /// The option name (`defname`).
    pub fn name(self: DefElem) err.Error![]const u8 {
        const ptr = self.raw.defname;
        if (ptr == null) {
            return err.raise(.internal_error, "PostgreSQL option has no name", .{});
        }
        const text: [*:0]const u8 = @ptrCast(ptr);
        return std.mem.span(text);
    }

    /// The option namespace (`defnamespace`), or null when unqualified.
    pub fn namespace(self: DefElem) ?[]const u8 {
        const ptr = self.raw.defnamespace;
        if (ptr == null) return null;
        const text: [*:0]const u8 = @ptrCast(ptr);
        return std.mem.span(text);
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
        const ptr = try guard.callRecoverable(c.defGetString, .{self.raw});
        if (ptr == null) {
            return err.raise(.internal_error, "PostgreSQL returned no option string", .{});
        }
        const text: [*:0]const u8 = @ptrCast(ptr);
        return std.mem.span(text);
    }

    /// The argument as a boolean with `defGetBoolean` semantics: a bare
    /// option is true, 0/1 and true/false/on/off (case-insensitive) are
    /// accepted, and anything else raises `syntax_error`.
    pub fn boolean(self: DefElem) err.Error!bool {
        return guard.callRecoverable(c.defGetBoolean, .{self.raw});
    }

    /// The argument as a type name with `defGetTypeName` semantics. A quoted
    /// string is accepted for backwards compatibility; other node kinds raise
    /// `syntax_error`.
    pub fn typeName(self: DefElem) err.Error!TypeName {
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
        const raw = try guard.callRecoverable(c.defGetQualifiedName, .{self.raw});
        return NameParts.init(@ptrCast(raw));
    }
};

/// A borrowed qualified name: PostgreSQL's list of String name parts.
pub const NameParts = struct {
    const Part = struct {
        raw: *c.String,
        pub const node_tag: NodeTag = .string;
    };
    parts: List(Part),

    fn init(raw: ?*c.List) err.Error!NameParts {
        const parts: List(Part) = try .init(raw);
        for (0..parts.len()) |i| {
            if (parts.get(i)) |part| {
                if (part.raw.sval != null) continue;
            }
            return err.raise(.internal_error, "missing name component", .{});
        }
        return .{ .parts = parts };
    }

    pub fn len(self: NameParts) usize {
        return self.parts.len();
    }

    pub fn isEmpty(self: NameParts) bool {
        return self.parts.isEmpty();
    }

    pub fn get(self: NameParts, index: usize) ?[]const u8 {
        const part = self.parts.get(index) orelse return null;
        return std.mem.span(@as([*:0]const u8, @ptrCast(part.raw.sval)));
    }

    /// Iterate the name parts in written order, from left to right.
    pub fn iterator(self: NameParts) Iterator {
        return .{ .name = self, .index = 0 };
    }

    pub const Iterator = struct {
        name: NameParts,
        index: usize,

        pub fn next(self: *Iterator) ?[]const u8 {
            const index = self.index;
            const part = self.name.get(index) orelse return null;
            self.index += 1;
            return part;
        }
    };
};

/// A borrowed `TypeName` from a `DefElem` argument.
pub const TypeName = struct {
    raw: *c.TypeName,
    pub const node_tag: NodeTag = .type_name;

    /// The possibly schema-qualified name parts.
    pub fn qualifiedName(self: TypeName) err.Error!NameParts {
        return NameParts.init(@ptrCast(self.raw.names));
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
    /// null. Use iteration when duplicate names matter.
    pub fn find(self: StatementOptions, name: []const u8) err.Error!?DefElem {
        var it = self.iterator();
        while (it.next()) |option| {
            if (std.mem.eql(u8, try option.name(), name)) return option;
        }
        return null;
    }
};

/// A raw EXECUTE statement. The arguments are raw expressions, not evaluated values.
pub const ExecuteStmt = struct {
    raw: *c.ExecuteStmt,
    pub const node_tag: NodeTag = .execute;

    pub fn name(self: ExecuteStmt) [:0]const u8 {
        return std.mem.span(@as([*:0]const u8, @ptrCast(self.raw.name)));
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
    copy_where: *c.RangeVar,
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

/// A COPY statement. A null filename denotes the client connection.
pub const CopyStmt = struct {
    raw: *c.CopyStmt,
    pub const node_tag: NodeTag = .copy;
    pub const Endpoint = union(enum) { client, file: [:0]const u8, program: [:0]const u8 };

    pub fn endpoint(self: CopyStmt) Endpoint {
        const name = self.raw.filename orelse return .client;
        const text = std.mem.span(@as([*:0]const u8, @ptrCast(name)));
        return if (self.raw.is_program) .{ .program = text } else .{ .file = text };
    }

    pub fn isFrom(self: CopyStmt) bool {
        return self.raw.is_from;
    }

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

    /// The option action list (IMMUTABLE, STRICT, COST, SET, ...).
    pub fn actions(self: AlterFunctionStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.actions));
    }
};

/// A raw CREATE AGGREGATE, OPERATOR or TYPE statement with definition options.
pub const DefineStmt = struct {
    raw: *c.DefineStmt,
    pub const node_tag: NodeTag = .define;

    /// The definition option list, checked as DefElems.
    pub fn definition(self: DefineStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.definition));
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

/// A raw CREATE TABLE statement. Foreign and partitioned tables embed it too.
pub const CreateStmt = struct {
    raw: *c.CreateStmt,
    pub const node_tag: NodeTag = .create;

    /// The WITH clause option list, checked as DefElems.
    pub fn options(self: CreateStmt) err.Error!StatementOptions {
        return StatementOptions.init(@ptrCast(self.raw.options));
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
    if (comptime @typeInfo(T) == .pointer) return .pointer;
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
