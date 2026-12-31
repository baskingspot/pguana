//! PostgreSQL hook helpers: typed wrappers for common hooks and `hookFn` for
//! reading other hook signatures.

const c = @import("pguana_c");

const err = @import("err.zig");

/// A statement node tag from PostgreSQL's `NodeTag`, for utility hooks.
/// Non-exhaustive: tags added by a future server still decode.
pub const UtilityTag = enum(u32) {
    alter_collation = @as(u32, @intCast(c.T_AlterCollationStmt)),
    alter_database_refresh_coll = @as(u32, @intCast(c.T_AlterDatabaseRefreshCollStmt)),
    alter_database_set = @as(u32, @intCast(c.T_AlterDatabaseSetStmt)),
    alter_database = @as(u32, @intCast(c.T_AlterDatabaseStmt)),
    alter_default_privileges = @as(u32, @intCast(c.T_AlterDefaultPrivilegesStmt)),
    alter_domain = @as(u32, @intCast(c.T_AlterDomainStmt)),
    alter_enum = @as(u32, @intCast(c.T_AlterEnumStmt)),
    alter_event_trig = @as(u32, @intCast(c.T_AlterEventTrigStmt)),
    alter_extension_contents = @as(u32, @intCast(c.T_AlterExtensionContentsStmt)),
    alter_extension = @as(u32, @intCast(c.T_AlterExtensionStmt)),
    alter_fdw = @as(u32, @intCast(c.T_AlterFdwStmt)),
    alter_foreign_server = @as(u32, @intCast(c.T_AlterForeignServerStmt)),
    alter_function = @as(u32, @intCast(c.T_AlterFunctionStmt)),
    alter_object_depends = @as(u32, @intCast(c.T_AlterObjectDependsStmt)),
    alter_object_schema = @as(u32, @intCast(c.T_AlterObjectSchemaStmt)),
    alter_op_family = @as(u32, @intCast(c.T_AlterOpFamilyStmt)),
    alter_operator = @as(u32, @intCast(c.T_AlterOperatorStmt)),
    alter_owner = @as(u32, @intCast(c.T_AlterOwnerStmt)),
    alter_policy = @as(u32, @intCast(c.T_AlterPolicyStmt)),
    alter_publication = @as(u32, @intCast(c.T_AlterPublicationStmt)),
    alter_role_set = @as(u32, @intCast(c.T_AlterRoleSetStmt)),
    alter_role = @as(u32, @intCast(c.T_AlterRoleStmt)),
    alter_seq = @as(u32, @intCast(c.T_AlterSeqStmt)),
    alter_stats = @as(u32, @intCast(c.T_AlterStatsStmt)),
    alter_subscription = @as(u32, @intCast(c.T_AlterSubscriptionStmt)),
    alter_system = @as(u32, @intCast(c.T_AlterSystemStmt)),
    alter_ts_configuration = @as(u32, @intCast(c.T_AlterTSConfigurationStmt)),
    alter_ts_dictionary = @as(u32, @intCast(c.T_AlterTSDictionaryStmt)),
    alter_table_move_all = @as(u32, @intCast(c.T_AlterTableMoveAllStmt)),
    alter_tablespace_options = @as(u32, @intCast(c.T_AlterTableSpaceOptionsStmt)),
    alter_table = @as(u32, @intCast(c.T_AlterTableStmt)),
    alter_type = @as(u32, @intCast(c.T_AlterTypeStmt)),
    alter_user_mapping = @as(u32, @intCast(c.T_AlterUserMappingStmt)),
    call = @as(u32, @intCast(c.T_CallStmt)),
    checkpoint = @as(u32, @intCast(c.T_CheckPointStmt)),
    close_portal = @as(u32, @intCast(c.T_ClosePortalStmt)),
    comment = @as(u32, @intCast(c.T_CommentStmt)),
    composite_type = @as(u32, @intCast(c.T_CompositeTypeStmt)),
    constraints_set = @as(u32, @intCast(c.T_ConstraintsSetStmt)),
    copy = @as(u32, @intCast(c.T_CopyStmt)),
    create_am = @as(u32, @intCast(c.T_CreateAmStmt)),
    create_cast = @as(u32, @intCast(c.T_CreateCastStmt)),
    create_conversion = @as(u32, @intCast(c.T_CreateConversionStmt)),
    create_domain = @as(u32, @intCast(c.T_CreateDomainStmt)),
    create_enum = @as(u32, @intCast(c.T_CreateEnumStmt)),
    create_event_trig = @as(u32, @intCast(c.T_CreateEventTrigStmt)),
    create_extension = @as(u32, @intCast(c.T_CreateExtensionStmt)),
    create_fdw = @as(u32, @intCast(c.T_CreateFdwStmt)),
    create_foreign_server = @as(u32, @intCast(c.T_CreateForeignServerStmt)),
    create_foreign_table = @as(u32, @intCast(c.T_CreateForeignTableStmt)),
    create_function = @as(u32, @intCast(c.T_CreateFunctionStmt)),
    create_op_class = @as(u32, @intCast(c.T_CreateOpClassStmt)),
    create_op_family = @as(u32, @intCast(c.T_CreateOpFamilyStmt)),
    create_plang = @as(u32, @intCast(c.T_CreatePLangStmt)),
    create_policy = @as(u32, @intCast(c.T_CreatePolicyStmt)),
    create_publication = @as(u32, @intCast(c.T_CreatePublicationStmt)),
    create_range = @as(u32, @intCast(c.T_CreateRangeStmt)),
    create_role = @as(u32, @intCast(c.T_CreateRoleStmt)),
    create_schema = @as(u32, @intCast(c.T_CreateSchemaStmt)),
    create_seq = @as(u32, @intCast(c.T_CreateSeqStmt)),
    create_stats = @as(u32, @intCast(c.T_CreateStatsStmt)),
    create = @as(u32, @intCast(c.T_CreateStmt)),
    create_subscription = @as(u32, @intCast(c.T_CreateSubscriptionStmt)),
    create_table_as = @as(u32, @intCast(c.T_CreateTableAsStmt)),
    create_tablespace = @as(u32, @intCast(c.T_CreateTableSpaceStmt)),
    create_transform = @as(u32, @intCast(c.T_CreateTransformStmt)),
    create_trig = @as(u32, @intCast(c.T_CreateTrigStmt)),
    create_user_mapping = @as(u32, @intCast(c.T_CreateUserMappingStmt)),
    createdb = @as(u32, @intCast(c.T_CreatedbStmt)),
    deallocate = @as(u32, @intCast(c.T_DeallocateStmt)),
    declare_cursor = @as(u32, @intCast(c.T_DeclareCursorStmt)),
    define = @as(u32, @intCast(c.T_DefineStmt)),
    delete = @as(u32, @intCast(c.T_DeleteStmt)),
    discard = @as(u32, @intCast(c.T_DiscardStmt)),
    do = @as(u32, @intCast(c.T_DoStmt)),
    drop_owned = @as(u32, @intCast(c.T_DropOwnedStmt)),
    drop_role = @as(u32, @intCast(c.T_DropRoleStmt)),
    drop = @as(u32, @intCast(c.T_DropStmt)),
    drop_subscription = @as(u32, @intCast(c.T_DropSubscriptionStmt)),
    drop_tablespace = @as(u32, @intCast(c.T_DropTableSpaceStmt)),
    drop_user_mapping = @as(u32, @intCast(c.T_DropUserMappingStmt)),
    dropdb = @as(u32, @intCast(c.T_DropdbStmt)),
    execute = @as(u32, @intCast(c.T_ExecuteStmt)),
    explain = @as(u32, @intCast(c.T_ExplainStmt)),
    fetch = @as(u32, @intCast(c.T_FetchStmt)),
    grant_role = @as(u32, @intCast(c.T_GrantRoleStmt)),
    grant = @as(u32, @intCast(c.T_GrantStmt)),
    import_foreign_schema = @as(u32, @intCast(c.T_ImportForeignSchemaStmt)),
    index = @as(u32, @intCast(c.T_IndexStmt)),
    insert = @as(u32, @intCast(c.T_InsertStmt)),
    listen = @as(u32, @intCast(c.T_ListenStmt)),
    load = @as(u32, @intCast(c.T_LoadStmt)),
    lock = @as(u32, @intCast(c.T_LockStmt)),
    merge = @as(u32, @intCast(c.T_MergeStmt)),
    notify = @as(u32, @intCast(c.T_NotifyStmt)),
    pl_assign = @as(u32, @intCast(c.T_PLAssignStmt)),
    planned = @as(u32, @intCast(c.T_PlannedStmt)),
    prepare = @as(u32, @intCast(c.T_PrepareStmt)),
    raw = @as(u32, @intCast(c.T_RawStmt)),
    reassign_owned = @as(u32, @intCast(c.T_ReassignOwnedStmt)),
    refresh_mat_view = @as(u32, @intCast(c.T_RefreshMatViewStmt)),
    reindex = @as(u32, @intCast(c.T_ReindexStmt)),
    rename = @as(u32, @intCast(c.T_RenameStmt)),
    replica_identity = @as(u32, @intCast(c.T_ReplicaIdentityStmt)),
    @"return" = @as(u32, @intCast(c.T_ReturnStmt)),
    rule = @as(u32, @intCast(c.T_RuleStmt)),
    sec_label = @as(u32, @intCast(c.T_SecLabelStmt)),
    select = @as(u32, @intCast(c.T_SelectStmt)),
    set_operation = @as(u32, @intCast(c.T_SetOperationStmt)),
    transaction = @as(u32, @intCast(c.T_TransactionStmt)),
    truncate = @as(u32, @intCast(c.T_TruncateStmt)),
    unlisten = @as(u32, @intCast(c.T_UnlistenStmt)),
    update = @as(u32, @intCast(c.T_UpdateStmt)),
    vacuum = @as(u32, @intCast(c.T_VacuumStmt)),
    variable_set = @as(u32, @intCast(c.T_VariableSetStmt)),
    variable_show = @as(u32, @intCast(c.T_VariableShowStmt)),
    view = @as(u32, @intCast(c.T_ViewStmt)),
    _,
};

/// The statement kind of an analyzed query, for `post_parse_analyze`.
pub const Command = enum { unknown, select, update, insert, delete, merge, utility, nothing };

fn commandFromC(value: c.CmdType) Command {
    if (value == @as(c_uint, @intCast(c.CMD_SELECT))) return .select;
    if (value == @as(c_uint, @intCast(c.CMD_UPDATE))) return .update;
    if (value == @as(c_uint, @intCast(c.CMD_INSERT))) return .insert;
    if (value == @as(c_uint, @intCast(c.CMD_DELETE))) return .delete;
    if (value == @as(c_uint, @intCast(c.CMD_MERGE))) return .merge;
    if (value == @as(c_uint, @intCast(c.CMD_UTILITY))) return .utility;
    if (value == @as(c_uint, @intCast(c.CMD_NOTHING))) return .nothing;
    return .unknown;
}

/// The non-optional function type behind a hook global's type, for example
/// `pguana.hookFn(pguana.c.ProcessUtility_hook_type)`.
// ziglint-ignore: Z005 -- the public API name is pguana.hookFn, see docs/slop/api.md
pub fn hookFn(comptime HookType: type) type {
    const child = switch (@typeInfo(HookType)) {
        .optional => |optional| optional.child,
        else => @compileError("pguana: hookFn expects an optional hook pointer type"),
    };
    const fn_type = switch (@typeInfo(child)) {
        .pointer => |pointer| pointer.child,
        else => @compileError("pguana: hookFn expects an optional hook pointer type"),
    };
    if (@typeInfo(fn_type) != .@"fn") {
        @compileError("pguana: hookFn expects an optional function pointer type");
    }
    return fn_type;
}

/// The `ProcessUtility_hook` hook. Install a handler with
/// `pguana.hooks.process_utility.set(fn)` from `_PG_init`; call `args.next()`
/// to forward to the previous hook or PostgreSQL's standard implementation.
pub const process_utility = struct {
    const hook_fn = hookFn(c.ProcessUtility_hook_type);
    const hook_params = @typeInfo(hook_fn).@"fn".param_types;

    pub const Args = struct {
        pstmt: hook_params[0].?,
        query_string: hook_params[1].?,
        read_only_tree: hook_params[2].?,
        context: hook_params[3].?,
        params_list: hook_params[4].?,
        query_env: hook_params[5].?,
        dest: hook_params[6].?,
        completion_tag: hook_params[7].?,

        /// Forward to the previously installed hook, or to
        /// `standard_ProcessUtility` when there is none.
        pub fn next(self: *const Args) void {
            if (previous) |prev| {
                prev(
                    self.pstmt,
                    self.query_string,
                    self.read_only_tree,
                    self.context,
                    self.params_list,
                    self.query_env,
                    self.dest,
                    self.completion_tag,
                );
            } else {
                c.standard_ProcessUtility(
                    self.pstmt,
                    self.query_string,
                    self.read_only_tree,
                    self.context,
                    self.params_list,
                    self.query_env,
                    self.dest,
                    self.completion_tag,
                );
            }
        }

        /// The utility statement's node tag, or null when there is none.
        pub fn utilityTag(self: *const Args) ?UtilityTag {
            if (self.pstmt == null) return null;
            const utility = self.pstmt[0].utilityStmt;
            if (utility == null) return null;
            return @fromBackingInt(@as(u32, @intCast(utility[0].type)));
        }

        /// True when the current user is a superuser.
        pub fn isSuperuser(_: *const Args) bool {
            return c.superuser();
        }
    };

    var previous: c.ProcessUtility_hook_type = null;
    var active_hook: ?*const fn (*const Args) void = null;
    var installed = false;

    /// Install or replace the handler. The first call captures the previous
    /// hook and chains to it from `Args.next`.
    pub fn set(hook: *const fn (*const Args) void) void {
        active_hook = hook;
        if (!installed) {
            previous = c.ProcessUtility_hook;
            c.ProcessUtility_hook = trampoline;
            installed = true;
        }
    }

    /// Restore the previous hook and clear the handler.
    pub fn remove() void {
        if (!installed) return;
        c.ProcessUtility_hook = previous;
        previous = null;
        active_hook = null;
        installed = false;
    }

    fn trampoline(
        pstmt: hook_params[0].?,
        query_string: hook_params[1].?,
        read_only_tree: hook_params[2].?,
        context: hook_params[3].?,
        params_list: hook_params[4].?,
        query_env: hook_params[5].?,
        dest: hook_params[6].?,
        completion_tag: hook_params[7].?,
    ) callconv(.c) void {
        const args: Args = .{
            .pstmt = pstmt,
            .query_string = query_string,
            .read_only_tree = read_only_tree,
            .context = context,
            .params_list = params_list,
            .query_env = query_env,
            .dest = dest,
            .completion_tag = completion_tag,
        };
        var boundary = err.beginBoundary();
        if (active_hook) |hook| {
            hook(&args);
            boundary.check();
        } else {
            args.next();
            boundary.check();
        }
    }
};

/// The `post_parse_analyze_hook` hook. Install a handler with
/// `pguana.hooks.post_parse_analyze.set(fn)` from `_PG_init`; call
/// `args.next()` to forward to the previous hook.
pub const post_parse_analyze = struct {
    const hook_fn = hookFn(c.post_parse_analyze_hook_type);
    const hook_params = @typeInfo(hook_fn).@"fn".param_types;

    pub const Args = struct {
        pstate: hook_params[0].?,
        query: hook_params[1].?,
        jstate: hook_params[2].?,

        /// Forward to the previously installed hook, if any.
        pub fn next(self: *const Args) void {
            if (previous) |prev| prev(self.pstate, self.query, self.jstate);
        }

        /// The analyzed query's statement kind, or null when there is no query.
        pub fn commandType(self: *const Args) ?Command {
            if (self.query == null) return null;
            return commandFromC(self.query[0].commandType);
        }

        /// True when the analyzed query has a `WHERE` clause in its jointree.
        pub fn hasWhereClause(self: *const Args) bool {
            if (self.query == null) return false;
            const jointree = self.query[0].jointree;
            return jointree != null and jointree[0].quals != null;
        }
    };

    var previous: c.post_parse_analyze_hook_type = null;
    var active_hook: ?*const fn (*const Args) void = null;
    var installed = false;

    pub fn set(hook: *const fn (*const Args) void) void {
        active_hook = hook;
        if (!installed) {
            previous = c.post_parse_analyze_hook;
            c.post_parse_analyze_hook = trampoline;
            installed = true;
        }
    }

    pub fn remove() void {
        if (!installed) return;
        c.post_parse_analyze_hook = previous;
        previous = null;
        active_hook = null;
        installed = false;
    }

    fn trampoline(
        pstate: hook_params[0].?,
        query: hook_params[1].?,
        jstate: hook_params[2].?,
    ) callconv(.c) void {
        const args: Args = .{
            .pstate = pstate,
            .query = query,
            .jstate = jstate,
        };
        var boundary = err.beginBoundary();
        if (active_hook) |hook| {
            hook(&args);
            boundary.check();
        } else {
            args.next();
            boundary.check();
        }
    }
};
