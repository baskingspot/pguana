//! Executor permission-check hooks: observe relation privileges from
//! PostgreSQL's `ExecutorCheckPerms_hook`.
//!
//! Postgres runs its own privilege checks for every entry in `rtePermInfos`
//! before calling the hook. Required operations and the check-as identity live
//! on `RTEPermissionInfo` (`Args.permissionInfos`); the range table
//! (`Args.rangeTable`) also holds joins, subqueries, and functions and only
//! links to permission entries through `permissionIndex`. A hook cannot grant
//! privileges Postgres denied.

const std = @import("std");
const testing = std.testing;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const nodes = @import("nodes.zig");
const List = nodes.List;
const types = @import("types.zig");
const Oid = types.Oid;

const hook_fn = @typeInfo(@typeInfo(c.ExecutorCheckPerms_hook_type).optional.child).pointer.child;
const hook_params = @typeInfo(hook_fn).@"fn".param_types;
const c_list = hook_params[0].?;
const c_report = hook_params[2].?;

/// A relation privilege the executor requires.
pub const Operation = enum(u32) {
    /// `ACL_SELECT`: read relation columns.
    read,
    /// `ACL_INSERT`: insert rows.
    insert,
    /// `ACL_UPDATE`: update rows, including `SELECT FOR UPDATE`.
    update,
    /// `ACL_DELETE`: delete rows.
    delete,
};

/// The required operations for one relation, mapped from `requiredPerms`.
pub const Operations = std.EnumSet(Operation);

/// One required operation on one relation, yielded by `Args.events`.
pub const Event = struct {
    /// The relation whose privilege is required.
    relation: Oid,
    /// The operation requiring privilege.
    operation: Operation,
    /// The role to check privileges as, or null for the current user.
    check_as_user: ?Oid,
    /// True when Postgres checks inheritance children separately.
    inherits: bool,
};

/// A borrowed range table entry from `Args.rangeTable`. This wrapper exposes
/// the entry kind, relation OID, and permission index. Required privileges
/// live on `PermissionInfo`, not on the range table.
pub const RangeTableEntry = struct {
    raw: *c.RangeTblEntry,

    pub const node_tag: nodes.NodeTag = .range_table_entry;

    /// The kind of range table entry: relation, join, subquery, function, and
    /// so on.
    pub fn kind(self: RangeTableEntry) RangeKind {
        return @fromBackingInt(self.raw.rtekind);
    }

    /// The relation OID Postgres recorded for this entry, or null when it has
    /// none. A view rewritten to a subquery keeps its view OID.
    pub fn relation(self: RangeTableEntry) ?Oid {
        if (self.raw.relid == c.InvalidOid) return null;
        return .{ .value = self.raw.relid };
    }

    /// The 1-based position of this entry in `Args.permissionInfos`, or null
    /// when no permission check applies to the entry.
    pub fn permissionIndex(self: RangeTableEntry) ?u32 {
        if (self.raw.perminfoindex == 0) return null;
        return @intCast(self.raw.perminfoindex);
    }
};

/// The non-exhaustive kind of a `RangeTableEntry`.
pub const RangeKind = enum(u32) {
    relation = c.RTE_RELATION,
    subquery = c.RTE_SUBQUERY,
    join = c.RTE_JOIN,
    function = c.RTE_FUNCTION,
    table_function = c.RTE_TABLEFUNC,
    values = c.RTE_VALUES,
    cte = c.RTE_CTE,
    named_tuplestore = c.RTE_NAMEDTUPLESTORE,
    result = c.RTE_RESULT,
    grouping = c.RTE_GROUP,
    _,
};

/// A borrowed `RTEPermissionInfo` from `Args.permissionInfos`. It records the
/// relation, required operations, and check-as role for query startup.
pub const PermissionInfo = struct {
    raw: *c.RTEPermissionInfo,

    pub const node_tag: nodes.NodeTag = .range_table_permission_info;

    /// The relation whose privileges are required.
    pub fn relation(self: PermissionInfo) Oid {
        return .{ .value = self.raw.relid };
    }

    /// The required operations, mapped from PostgreSQL's `requiredPerms`.
    pub fn operations(self: PermissionInfo) Operations {
        var result: Operations = .empty;
        const bits = self.raw.requiredPerms;
        if ((bits & c.ACL_SELECT) != 0) result.insert(.read);
        if ((bits & c.ACL_INSERT) != 0) result.insert(.insert);
        if ((bits & c.ACL_UPDATE) != 0) result.insert(.update);
        if ((bits & c.ACL_DELETE) != 0) result.insert(.delete);
        return result;
    }

    /// The role to check privileges as, or null for the current user.
    pub fn checkAsUser(self: PermissionInfo) ?Oid {
        if (self.raw.checkAsUser == c.InvalidOid) return null;
        return .{ .value = self.raw.checkAsUser };
    }

    /// True when Postgres checks inheritance children separately.
    pub fn inherits(self: PermissionInfo) bool {
        return self.raw.inh;
    }
};

/// What a permission hook decides.
pub const Decision = enum { allow, deny };

/// Iterates one `Event` for each required operation across every permission
/// entry, in permission order and `read`, `insert`, `update`, `delete` order.
pub const EventIterator = struct {
    infos: List(PermissionInfo).Iterator,
    current: ?Current = null,

    const Current = struct {
        relation: Oid,
        check_as_user: ?Oid,
        inherits: bool,
        operations: Operations.Iterator,
    };

    /// Return the next required relation operation, or null when done.
    pub fn next(self: *EventIterator) ?Event {
        while (true) {
            if (self.current) |*current| {
                const operation = current.operations.next() orelse {
                    self.current = null;
                    continue;
                };
                return .{
                    .relation = current.relation,
                    .operation = operation,
                    .check_as_user = current.check_as_user,
                    .inherits = current.inherits,
                };
            }
            const info = self.infos.next() orelse return null;
            const operations = info.operations();
            self.current = .{
                .relation = info.relation(),
                .check_as_user = info.checkAsUser(),
                .inherits = info.inherits(),
                .operations = operations.iterator(),
            };
        }
    }
};

/// The arguments passed to the executor permission hook.
pub const Args = struct {
    /// PostgreSQL's `rangeTable` argument. It contains every range table
    /// entry, including joins, subqueries, and functions.
    range_table: c_list,
    /// PostgreSQL's `rtePermInfos` argument. It contains one permission entry
    /// for each relation whose privileges are checked.
    permission_infos: c_list,
    /// True when Postgres expects a violation to raise an error. False for
    /// non-throwing checks such as `RI_Initial_Check`, which require returning
    /// false without raising.
    ereport_on_violation: c_report,

    /// Borrow the range table entries for this hook call.
    pub fn rangeTable(self: *const Args) err.Error!List(RangeTableEntry) {
        return List(RangeTableEntry).init(self.range_table);
    }

    /// Borrow the per-relation permission entries for this hook call. Read
    /// required operations and the check-as role from this list, not from the
    /// range table.
    pub fn permissionInfos(self: *const Args) err.Error!List(PermissionInfo) {
        return List(PermissionInfo).init(self.permission_infos);
    }

    /// Iterate one `Event` per required operation on each permission entry.
    pub fn events(self: *const Args) err.Error!EventIterator {
        const infos = try self.permissionInfos();
        return .{ .infos = infos.iterator() };
    }

    /// Deny the check with `insufficient_privilege`.
    ///
    /// When `ereport_on_violation` is true, record `message` and `options` in
    /// the pending error slot and return `error.PgError` so the hook boundary
    /// raises the error. When false, return `.deny` without raising so
    /// Postgres takes its non-throwing path. For another SQLSTATE on the
    /// raising path, call `pguana.raise`; return `.deny` when
    /// `ereport_on_violation` is false.
    pub fn deny(
        self: *const Args,
        message: []const u8,
        options: err.RaiseOptions,
    ) err.Error!Decision {
        if (self.ereport_on_violation) {
            return err.raise(.insufficient_privilege, message, options);
        }
        return .deny;
    }
};

/// A permission-check handler. Return `.allow` to accept the privileges
/// Postgres checked. Return `.deny`, or call `Args.deny`, to reject them. Any
/// Zig error raised from the handler reaches PostgreSQL with its report intact.
pub const Handler = *const fn (args: *const Args) anyerror!Decision;

var previous: c.ExecutorCheckPerms_hook_type = null;
var active_handler: ?Handler = null;
var installed = false;

/// Install or replace the handler. The first call captures the current
/// `ExecutorCheckPerms_hook` and calls it before this handler; if the previous
/// hook returns false, this handler is skipped and false is returned. Install
/// only between queries.
pub fn set(handler: Handler) void {
    active_handler = handler;
    if (installed) return;
    previous = c.ExecutorCheckPerms_hook;
    c.ExecutorCheckPerms_hook = trampoline;
    installed = true;
}

/// Disable the handler. If this wrapper is still the topmost hook, restore the
/// hook captured by `set` and reset the wrapper so a later `set` captures the
/// hook current then. If a newer hook wraps this one, leave the pass-through
/// in place and call `remove` again after the newer hook is removed. Call only
/// between queries.
pub fn remove() void {
    if (!installed) return;
    active_handler = null;
    if (c.ExecutorCheckPerms_hook != trampoline) return;
    c.ExecutorCheckPerms_hook = previous;
    previous = null;
    installed = false;
}

const c_hook = @typeInfo(c.ExecutorCheckPerms_hook_type).optional.child;

fn callHook(
    hook: c_hook,
    range_table: c_list,
    permission_infos: c_list,
    ereport_on_violation: c_report,
) bool {
    return hook(range_table, permission_infos, ereport_on_violation);
}

fn finish(args: *const Args, decision: Decision) bool {
    if (decision == .allow) return true;
    if (!args.ereport_on_violation) return false;
    err.fail(.insufficient_privilege, "permission denied", .{});
}

fn trampoline(
    range_table: c_list,
    permission_infos: c_list,
    ereport_on_violation: c_report,
) callconv(.c) bool {
    if (previous) |hook| {
        const previous_allowed = guard.call(callHook, .{
            hook,
            range_table,
            permission_infos,
            ereport_on_violation,
        }) catch |e| err.rethrow(e);
        if (!previous_allowed) return false;
    }

    const handler = active_handler orelse return true;
    const args: Args = .{
        .range_table = range_table,
        .permission_infos = permission_infos,
        .ereport_on_violation = ereport_on_violation,
    };
    var boundary = err.beginBoundary();
    const decision = handler(&args) catch |e| boundary.fail(e);
    boundary.check();
    return finish(&args, decision);
}

test "operations map to read insert update delete" {
    try testing.expectEqual(@as(usize, 4), std.enums.values(Operation).len);
    try testing.expectEqualStrings("read", @tagName(Operation.read));
    try testing.expectEqualStrings("delete", @tagName(Operation.delete));
}
