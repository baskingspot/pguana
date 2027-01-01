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
    range_table_entry = c.T_RangeTblEntry,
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
        return T.fromNode(self);
    }
};

/// Visit a node's children or end the entire walk.
pub const Visit = enum { descend, stop };

/// A borrowed, analyzed statement. The analyzer resolves names to object IDs.
pub const Query = struct {
    raw: *c.Query,
    pub const node_tag: NodeTag = .query;

    fn fromNode(node: Node) Query {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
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

    fn fromNode(node: Node) Constant {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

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

/// An EXECUTE statement. The arguments are raw expressions, not evaluated values.
pub const ExecuteStmt = struct {
    raw: *c.ExecuteStmt,
    pub const node_tag: NodeTag = .execute;

    fn fromNode(node: Node) ExecuteStmt {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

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
        // transformExpr may modify its input. As in Postgres EvaluateParams,
        // preserve the original parse tree for the executor.
        const copy = try guard.call(c.copyObjectImpl, .{param.raw});
        const state = try guard.call(c.make_parsestate, .{null});
        const result = try guard.call(c.transformExpr, .{
            state, @ptrCast(@alignCast(copy)), c.EXPR_KIND_EXECUTE_PARAMETER,
        });
        // free_parsestate can raise ERROR. On failure the transaction owns cleanup.
        try guard.call(c.free_parsestate, .{state});
        return .{ .raw = result orelse return err.raise(
            .internal_error,
            "Postgres returned no expression",
            .{},
        ) };
    }
};

/// A COPY statement. A null filename denotes the client connection.
pub const CopyStmt = struct {
    raw: *c.CopyStmt,
    pub const node_tag: NodeTag = .copy;
    pub const Endpoint = union(enum) { client, file: [:0]const u8, program: [:0]const u8 };

    fn fromNode(node: Node) CopyStmt {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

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
};

/// A raw statement from `pg_parse_query`.
pub const RawStmt = struct {
    raw: *c.RawStmt,

    pub const node_tag: NodeTag = .raw;

    fn fromNode(node: Node) RawStmt {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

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

    fn fromNode(node: Node) UpdateStmt {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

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

    fn fromNode(node: Node) DeleteStmt {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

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

    fn fromNode(node: Node) SelectStmt {
        return .{ .raw = @ptrCast(@alignCast(node.raw)) };
    }

    pub fn whereClause(self: SelectStmt) ?Node {
        return Node.fromC(self.raw.whereClause);
    }

    pub fn hasWhereClause(self: SelectStmt) bool {
        return self.raw.whereClause != null;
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
