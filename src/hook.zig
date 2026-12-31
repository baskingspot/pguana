//! PostgreSQL hook helpers: typed wrappers for common hooks and `hookFn` for
//! reading other hook signatures.

const c = @import("pguana_c");

const err = @import("err.zig");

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
        pub fn next(self: Args) void {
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

        /// True when the utility statement is `TRUNCATE`.
        pub fn isTruncate(self: Args) bool {
            if (self.pstmt == null) return false;
            const utility = self.pstmt[0].utilityStmt;
            if (utility == null) return false;
            return @as(c_uint, @intCast(utility[0].type)) == c.T_TruncateStmt;
        }

        /// True when the current user is a superuser.
        pub fn isSuperuser(_: Args) bool {
            return c.superuser();
        }
    };

    var previous: c.ProcessUtility_hook_type = null;
    var active_hook: ?*const fn (Args) void = null;
    var installed = false;

    /// Install or replace the handler. The first call captures the previous
    /// hook and chains to it from `Args.next`.
    pub fn set(hook: *const fn (Args) void) void {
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
            hook(args);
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
        pub fn next(self: Args) void {
            if (previous) |prev| prev(self.pstate, self.query, self.jstate);
        }

        /// True when the analyzed query is `UPDATE`.
        pub fn isUpdate(self: Args) bool {
            return self.query != null and
                @as(c_uint, @intCast(self.query[0].commandType)) == c.CMD_UPDATE;
        }

        /// True when the analyzed query is `DELETE`.
        pub fn isDelete(self: Args) bool {
            return self.query != null and
                @as(c_uint, @intCast(self.query[0].commandType)) == c.CMD_DELETE;
        }

        /// True when the query has no `WHERE` clause in its jointree.
        pub fn hasWhereClause(self: Args) bool {
            if (self.query == null) return true;
            const jointree = self.query[0].jointree;
            return jointree != null and jointree[0].quals != null;
        }
    };

    var previous: c.post_parse_analyze_hook_type = null;
    var active_hook: ?*const fn (Args) void = null;
    var installed = false;

    pub fn set(hook: *const fn (Args) void) void {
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
            hook(args);
            boundary.check();
        } else {
            args.next();
            boundary.check();
        }
    }
};
