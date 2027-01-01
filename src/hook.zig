//! PostgreSQL hook helpers: typed wrappers for common hooks and `hookFn` for
//! reading other hook signatures.

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const nodes = @import("nodes.zig");
const ObjectAddress = @import("objects.zig").ObjectAddress;
const plan = @import("plan.zig");
const Oid = @import("types.zig").Oid;

/// Executor permission-check hooks for observing relation privileges.
pub const executor_check_perms = @import("executor.zig");
/// Function-manager hooks for function call instrumentation.
pub const fmgr = @import("fmgr.zig");
/// The statement kind of an analyzed query, for `post_parse_analyze`.
/// Non-exhaustive: kinds added by a future server still decode.
pub const Command = nodes.Command;
/// Compatibility alias for `pguana.NodeTag`, for utility hooks.
/// Non-exhaustive: tags added by a future server still decode.
pub const UtilityTag = @import("nodes.zig").NodeTag;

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

    /// The arguments passed to a `ProcessUtility` hook. Root alias:
    /// `pguana.ProcessUtilityArgs`. All pointers borrow the hook call unless
    /// copied with `copyForRewrite`.
    pub const Args = struct {
        pstmt: hook_params[0].?,
        query_string: hook_params[1].?,
        read_only_tree: hook_params[2].?,
        context: hook_params[3].?,
        params_list: hook_params[4].?,
        query_env: hook_params[5].?,
        dest: hook_params[6].?,
        completion_tag: hook_params[7].?,

        /// Forward and return a Zig error so the caller's defers run on ERROR.
        pub fn nextGuarded(self: *const Args) err.Error!void {
            try guard.call(Args.next, .{self});
        }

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

        /// Deep-copy the plan before a rewrite, even when the input is writable.
        /// As in standard_ProcessUtility, mark the new tree writable. All other
        /// arguments still borrow the current hook call. Forward once.
        pub fn copyForRewrite(self: *const Args) err.Error!Args {
            const utility_plan: *c.PlannedStmt = self.pstmt orelse
                return err.raise(.internal_error, "utility hook has no plan", .{});
            const copy = try guard.call(c.copyObjectImpl, .{utility_plan});
            var result = self.*;
            result.pstmt = @ptrCast(@alignCast(copy));
            result.read_only_tree = false;
            return result;
        }

        /// The statement borrows the plan. Modify only a copy from copyForRewrite.
        pub fn statement(self: *const Args) ?nodes.Node {
            const utility_plan: *c.PlannedStmt = self.pstmt orelse return null;
            return .{ .raw = utility_plan.utilityStmt orelse return null };
        }

        /// The utility statement's node tag, or null when there is none.
        pub fn utilityTag(self: *const Args) ?UtilityTag {
            const node = self.statement() orelse return null;
            return node.tag();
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
        const handler = active_hook orelse return args.next();
        var boundary = err.beginBoundary();
        // A direct next() or rethrow can longjmp past the handler.
        guard.call(dispatch, .{ handler, &args }) catch |e| boundary.fail(e);
        boundary.check();
    }

    fn dispatch(handler: *const fn (*const Args) void, args: *const Args) void {
        handler(args);
    }
};

/// The `post_parse_analyze_hook` hook. Install a handler with
/// `pguana.hooks.post_parse_analyze.set(fn)` from `_PG_init`; call
/// `args.next()` to forward to the previous hook.
pub const post_parse_analyze = struct {
    const hook_fn = hookFn(c.post_parse_analyze_hook_type);
    const hook_params = @typeInfo(hook_fn).@"fn".param_types;

    /// The arguments passed to a `post_parse_analyze` hook. Root alias:
    /// `pguana.PostParseAnalyzeArgs`. The analyzed tree belongs to the hook
    /// call and expires when it returns.
    pub const Args = struct {
        pstate: hook_params[0].?,
        query: hook_params[1].?,
        jstate: hook_params[2].?,

        /// Forward and return a Zig error so the caller's defers run on ERROR.
        pub fn nextGuarded(self: *const Args) err.Error!void {
            try guard.call(Args.next, .{self});
        }

        /// Forward to the previously installed hook, if any.
        pub fn next(self: *const Args) void {
            if (previous) |prev| prev(self.pstate, self.query, self.jstate);
        }

        /// Borrow the analyzed tree for the duration of this hook.
        pub fn analyzedQuery(self: *const Args) ?nodes.Query {
            const query = self.query orelse return null;
            return .{ .raw = query };
        }

        /// The analyzed query's statement kind, or null when there is no query.
        pub fn commandType(self: *const Args) ?Command {
            const query = self.analyzedQuery() orelse return null;
            return query.commandType();
        }

        /// True when the analyzed query has a `WHERE` clause in its jointree.
        pub fn hasWhereClause(self: *const Args) bool {
            const query = self.analyzedQuery() orelse return false;
            return query.hasWhereClause();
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
        const handler = active_hook orelse return args.next();
        var boundary = err.beginBoundary();
        // A direct next() or rethrow can longjmp past the handler.
        guard.call(dispatch, .{ handler, &args }) catch |e| boundary.fail(e);
        boundary.check();
    }

    fn dispatch(handler: *const fn (*const Args) void, args: *const Args) void {
        handler(args);
    }
};

/// The `ExecutorRun_hook` hook. Install a handler with
/// `pguana.hooks.executor_run.set(fn)` from `_PG_init`; call `args.next()` to
/// execute the plan through the previous hook or `standard_ExecutorRun`.
pub const executor_run = struct {
    const hook_fn = hookFn(c.ExecutorRun_hook_type);
    const hook_params = @typeInfo(hook_fn).@"fn".param_types;

    /// The arguments passed to an `ExecutorRun` hook. Root alias:
    /// `pguana.ExecutorRunArgs`. The query descriptor and its plan borrow the
    /// hook call.
    pub const Args = struct {
        query_desc: hook_params[0].?,
        direction: hook_params[1].?,
        count: hook_params[2].?,

        /// Forward and return a Zig error so the caller's defers run on ERROR.
        pub fn nextGuarded(self: *const Args) err.Error!void {
            try guard.call(Args.next, .{self});
        }

        /// Forward to the previously installed hook, or to
        /// `standard_ExecutorRun` when there is none. Call once; skipping it
        /// suppresses execution.
        pub fn next(self: *const Args) void {
            if (previous) |prev| {
                prev(self.query_desc, self.direction, self.count);
            } else {
                c.standard_ExecutorRun(self.query_desc, self.direction, self.count);
            }
        }

        /// Borrow the planned statement for the duration of this hook. Do not
        /// edit the plan in place; copy it before changing it.
        pub fn plannedStatement(self: *const Args) ?plan.PlannedStatement {
            const desc: *c.QueryDesc = self.query_desc orelse return null;
            const stmt = desc.plannedstmt orelse return null;
            return .{ .raw = stmt };
        }
    };

    var previous: c.ExecutorRun_hook_type = null;
    var active_hook: ?*const fn (*const Args) void = null;
    var installed = false;

    /// Install or replace the handler. The first call captures the previous
    /// hook and chains to it from `Args.next`.
    pub fn set(hook: *const fn (*const Args) void) void {
        active_hook = hook;
        if (!installed) {
            previous = c.ExecutorRun_hook;
            c.ExecutorRun_hook = trampoline;
            installed = true;
        }
    }

    /// Disable the handler. If this wrapper is still the topmost hook, restore
    /// the hook captured by `set` and reset the wrapper so a later `set`
    /// captures the hook current then. If a newer hook wraps this one, leave
    /// the pass-through in place and call `remove` again after the newer hook
    /// is removed. Call only between calls.
    pub fn remove() void {
        if (!installed) return;
        active_hook = null;
        if (c.ExecutorRun_hook != trampoline) return;
        c.ExecutorRun_hook = previous;
        previous = null;
        installed = false;
    }

    fn trampoline(
        query_desc: hook_params[0].?,
        direction: hook_params[1].?,
        count: hook_params[2].?,
    ) callconv(.c) void {
        const args: Args = .{
            .query_desc = query_desc,
            .direction = direction,
            .count = count,
        };
        const handler = active_hook orelse return args.next();
        var boundary = err.beginBoundary();
        // A direct next() or rethrow can longjmp past the handler.
        guard.call(dispatch, .{ handler, &args }) catch |e| boundary.fail(e);
        boundary.check();
    }

    fn dispatch(handler: *const fn (*const Args) void, args: *const Args) void {
        handler(args);
    }
};

/// The `object_access_hook` hook. Install a handler with
/// `pguana.hooks.object_access.set(fn)` from `_PG_init`; call `args.next()` to
/// forward to the previous hook. PostgreSQL has no standard object-access
/// handler; when no previous hook exists, forwarding does nothing.
pub const object_access = struct {
    const hook_fn = hookFn(c.object_access_hook_type);
    const hook_params = @typeInfo(hook_fn).@"fn".param_types;

    /// The kind of object access PostgreSQL reports. Non-exhaustive: kinds
    /// added by a future server still decode.
    pub const Event = enum(c.ObjectAccessType) {
        post_create = c.OAT_POST_CREATE,
        drop = c.OAT_DROP,
        post_alter = c.OAT_POST_ALTER,
        namespace_search = c.OAT_NAMESPACE_SEARCH,
        function_execute = c.OAT_FUNCTION_EXECUTE,
        truncate = c.OAT_TRUNCATE,
        _,
    };

    /// The borrowed payload of an `.post_create` event. Expires when the hook
    /// returns.
    pub const PostCreate = struct {
        raw: *c.ObjectAccessPostCreate,

        /// True when PostgreSQL created the object for an internal reason.
        pub fn isInternal(self: PostCreate) bool {
            return self.raw.is_internal;
        }
    };

    /// The borrowed payload of a `.drop` event. Expires when the hook returns.
    pub const Drop = struct {
        raw: *c.ObjectAccessDrop,

        /// `PERFORM_DELETION_*` flags from `catalog/dependency.h`.
        pub fn dropFlags(self: Drop) i32 {
            return @intCast(self.raw.dropflags);
        }
    };

    /// The borrowed payload of a `.post_alter` event. Expires when the hook
    /// returns.
    pub const PostAlter = struct {
        raw: *c.ObjectAccessPostAlter,

        /// The secondary catalog OID, or the invalid OID when unused.
        pub fn auxiliaryId(self: PostAlter) Oid {
            return .{ .value = self.raw.auxiliary_id };
        }

        /// True when PostgreSQL altered the object for an internal reason.
        pub fn isInternal(self: PostAlter) bool {
            return self.raw.is_internal;
        }
    };

    /// The borrowed payload of a `.namespace_search` event. Expires when the
    /// hook returns.
    pub const NamespaceSearch = struct {
        raw: *c.ObjectAccessNamespaceSearch,

        /// True when the hook should report a denial itself.
        pub fn ereportOnViolation(self: NamespaceSearch) bool {
            return self.raw.ereport_on_violation;
        }

        /// True while the search is allowed. Starts true and is allowed only
        /// when every hook leaves it true.
        pub fn result(self: NamespaceSearch) bool {
            return self.raw.result;
        }

        /// Deny the search. A previous denial stays false; this never restores
        /// the search. Core checks the result after the hook returns; raise an
        /// error in the hook when `ereportOnViolation` is true.
        pub fn deny(self: NamespaceSearch) void {
            self.raw.result = false;
        }
    };

    /// The arguments passed to an `object_access` hook. Root alias:
    /// `pguana.ObjectAccessArgs`. The payload in `arg` expires when the hook
    /// returns.
    pub const Args = struct {
        /// What kind of object access happened.
        event: Event,
        /// The catalog that contains the object.
        class_id: Oid,
        /// The object's OID.
        object_id: Oid,
        /// The subobject number, such as a column number, or 0.
        sub_id: i32,
        /// Event-specific payload, or null. Borrowed for this hook call.
        arg: hook_params[4].?,

        /// Forward and return a Zig error so the caller's defers run on ERROR.
        pub fn nextGuarded(self: *const Args) err.Error!void {
            try guard.call(Args.next, .{self});
        }

        /// Forward to the previously installed hook, if any.
        pub fn next(self: *const Args) void {
            if (previous) |prev| {
                prev(
                    @backingInt(self.event),
                    @intCast(self.class_id.value),
                    @intCast(self.object_id.value),
                    @intCast(self.sub_id),
                    self.arg,
                );
            }
        }

        /// The accessed object as a catalog address.
        pub fn address(self: *const Args) ObjectAddress {
            return .init(self.class_id, self.object_id, self.sub_id);
        }

        /// The payload of a `.post_create` event, or null for another event.
        /// The payload expires when the hook returns.
        pub fn postCreate(self: *const Args) ?PostCreate {
            if (self.event != .post_create) return null;
            const raw: *c.ObjectAccessPostCreate =
                @ptrCast(@alignCast(self.arg orelse return null));
            return .{ .raw = raw };
        }

        /// The payload of a `.drop` event, or null for another event. The
        /// payload expires when the hook returns.
        pub fn drop(self: *const Args) ?Drop {
            if (self.event != .drop) return null;
            const raw: *c.ObjectAccessDrop = @ptrCast(@alignCast(self.arg orelse return null));
            return .{ .raw = raw };
        }

        /// The payload of a `.post_alter` event, or null for another event.
        /// The payload expires when the hook returns.
        pub fn postAlter(self: *const Args) ?PostAlter {
            if (self.event != .post_alter) return null;
            const raw: *c.ObjectAccessPostAlter = @ptrCast(@alignCast(self.arg orelse return null));
            return .{ .raw = raw };
        }

        /// The payload of a `.namespace_search` event, or null for another
        /// event. The payload expires when the hook returns.
        pub fn namespaceSearch(self: *const Args) ?NamespaceSearch {
            if (self.event != .namespace_search) return null;
            const raw: *c.ObjectAccessNamespaceSearch =
                @ptrCast(@alignCast(self.arg orelse return null));
            return .{ .raw = raw };
        }
    };

    var previous: c.object_access_hook_type = null;
    var active_hook: ?*const fn (*const Args) void = null;
    var installed = false;

    /// Install or replace the handler. The first call captures the previous
    /// hook and chains to it from `Args.next`.
    pub fn set(hook: *const fn (*const Args) void) void {
        active_hook = hook;
        if (!installed) {
            previous = c.object_access_hook;
            c.object_access_hook = trampoline;
            installed = true;
        }
    }

    /// Disable the handler. If this wrapper is still the topmost hook, restore
    /// the hook captured by `set` and reset the wrapper so a later `set`
    /// captures the hook current then. If a newer hook wraps this one, leave
    /// the pass-through in place and call `remove` again after the newer hook
    /// is removed. Call only between calls.
    pub fn remove() void {
        if (!installed) return;
        active_hook = null;
        if (c.object_access_hook != trampoline) return;
        c.object_access_hook = previous;
        previous = null;
        installed = false;
    }

    fn trampoline(
        access: hook_params[0].?,
        class_id: hook_params[1].?,
        object_id: hook_params[2].?,
        sub_id: hook_params[3].?,
        arg: hook_params[4].?,
    ) callconv(.c) void {
        const args: Args = .{
            .event = @fromBackingInt(access),
            .class_id = .{ .value = @intCast(class_id) },
            .object_id = .{ .value = @intCast(object_id) },
            .sub_id = @intCast(sub_id),
            .arg = arg,
        };
        const handler = active_hook orelse return args.next();
        var boundary = err.beginBoundary();
        // A direct next() or rethrow can longjmp past the handler.
        guard.call(dispatch, .{ handler, &args }) catch |e| boundary.fail(e);
        boundary.check();
    }

    fn dispatch(handler: *const fn (*const Args) void, args: *const Args) void {
        handler(args);
    }
};
