//! Read-only role and identity queries: current and session users, the
//! authenticated user, role name/OID resolution, `pg_has_role`-style
//! membership, superuser checks, and `SET ROLE` state. Nothing here changes
//! the current identity.

const std = @import("std");
const mem = std.mem;

const c = @import("pguana_c");
const invalid_oid: c.Oid = c.InvalidOid;

const cstr = @import("cstr.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const types = @import("types.zig");

/// PostgreSQL `Oid`, used for role identifiers.
pub const Oid = types.Oid;

/// The current effective user id, the SQL `current_user`/`current_role`
/// identity. PostgreSQL uses it for permission checks, so a `SECURITY DEFINER`
/// function reports its owner here, and `SET ROLE` changes it.
pub fn currentUserId() Oid {
    return .{ .value = c.GetUserId() };
}

/// The session user id, the SQL `session_user` identity. Only
/// `SET SESSION AUTHORIZATION` changes it; `SET ROLE` does not.
pub fn sessionUserId() Oid {
    return .{ .value = c.GetSessionUserId() };
}

/// The authenticated user id from connection start. Neither
/// `SET SESSION AUTHORIZATION` nor `SET ROLE` changes it.
pub fn authenticatedUserId() Oid {
    return .{ .value = c.GetAuthenticatedUserId() };
}

/// The outer-level user id: the session user, or the role selected by
/// `SET ROLE`. A `SECURITY DEFINER` function changes only the effective id.
pub fn outerUserId() Oid {
    return .{ .value = c.GetOuterUserId() };
}

/// The role selected by `SET ROLE`, or null when `SET ROLE` is not active.
/// This is PostgreSQL's `GetCurrentRoleId`: it reports the outer-level role,
/// not the effective id inside a `SECURITY DEFINER` function.
pub fn setRoleId() ?Oid {
    const raw = c.GetCurrentRoleId();
    if (raw == invalid_oid) return null;
    return .{ .value = raw };
}

/// True when a `SET ROLE` target is active.
pub fn isSetRoleActive() bool {
    return setRoleId() != null;
}

/// The SQL `current_user` name, allocated in the current memory context. The
/// slice is valid until that context is reset.
pub fn currentUser() err.Error![]const u8 {
    return nameFromOid(currentUserId());
}

/// The SQL `session_user` name, allocated in the current memory context. The
/// slice is valid until that context is reset.
pub fn sessionUser() err.Error![]const u8 {
    return nameFromOid(sessionUserId());
}

/// The authenticated user's name, allocated in the current memory context.
/// The slice is valid until that context is reset.
pub fn authenticatedUser() err.Error![]const u8 {
    return nameFromOid(authenticatedUserId());
}

/// Find a role by exact name, matching `pg_authid.rolname`. Returns null when
/// the role does not exist without setting a pending error. A name that
/// contains a NUL byte returns `invalid_text_representation`. PostgreSQL
/// limits stored role names to 63 bytes, so longer names return null.
pub fn findByName(name: []const u8) err.Error!?Oid {
    if (mem.findScalar(u8, name, 0) != null) {
        return err.raise(
            .invalid_text_representation,
            "role name must not contain a NUL byte",
            .{},
        );
    }
    var buf: [c.NAMEDATALEN]u8 = undefined;
    const z = cstr.print(&buf, name) catch return null;
    const raw = try guard.call(c.get_role_oid, .{ z.ptr, true });
    if (raw == invalid_oid) return null;
    return .{ .value = raw };
}

/// Find a role name by OID, allocated in the current memory context by
/// PostgreSQL's `pstrdup`. Returns null when the OID is not a role without
/// setting a pending error. The slice is valid until that context is reset.
pub fn findByOid(role: Oid) err.Error!?[]const u8 {
    const raw = try guard.call(c.GetUserNameFromId, .{ role.value, true });
    if (raw == null) return null;
    return mem.span(@as([*:0]const u8, @ptrCast(raw)));
}

/// Resolve a role name to its OID. Raises `undefined_object` when the role
/// does not exist. The name must not contain a NUL byte and is matched
/// exactly against `pg_authid.rolname`, whose values PostgreSQL limits to 63
/// bytes.
pub fn oidFromName(name: []const u8) err.Error!Oid {
    const found = try findByName(name);
    if (found) |role| return role;
    return err.raiseFmt(.undefined_object, "role \"{s}\" does not exist", .{name});
}

/// Resolve a role OID to its name, allocated in the current memory context by
/// PostgreSQL's `pstrdup`. The slice is valid until that context is reset.
/// Raises `undefined_object` when the OID is not a role.
pub fn nameFromOid(role: Oid) err.Error![]const u8 {
    const found = try findByOid(role);
    if (found) |name| return name;
    return err.raiseFmt(.undefined_object, "invalid role OID: {d}", .{role.value});
}

/// A `pg_has_role` privilege. `.member` is `MEMBER` (`is_member_of_role`),
/// `.usage` is `USAGE` (`has_privs_of_role`), `.set` is `SET`
/// (`member_can_set_role`), and `.admin` is any spelling with
/// `WITH ADMIN OPTION` or `WITH GRANT OPTION` (`is_admin_of_role`).
pub const Privilege = enum { member, usage, set, admin };

/// True when `member` has `privilege` for `role`, matching `pg_has_role`
/// with explicit user and role OIDs. Superusers have every privilege,
/// including `.admin`.
pub fn hasRole(member: Oid, role: Oid, privilege: Privilege) err.Error!bool {
    return switch (privilege) {
        .member => guard.call(c.is_member_of_role, .{ member.value, role.value }),
        .usage => guard.call(c.has_privs_of_role, .{ member.value, role.value }),
        .set => guard.call(c.member_can_set_role, .{ member.value, role.value }),
        .admin => guard.call(c.is_admin_of_role, .{ member.value, role.value }),
    };
}

/// Like `pg_has_role(role, privilege)` with no user argument: tests the
/// current effective user (`currentUserId`), not the session user.
pub fn currentHasRole(role: Oid, privilege: Privilege) err.Error!bool {
    return hasRole(currentUserId(), role, privilege);
}

/// True when `member` can use `SET ROLE` to become `role`. PostgreSQL checks
/// this for the session user, so pass `sessionUserId()` to ask whether the
/// current session may switch. Equivalent to `hasRole(member, role, .set)`.
pub fn canSetRole(member: Oid, role: Oid) err.Error!bool {
    return hasRole(member, role, .set);
}

/// True when the current effective user (`currentUserId`) is a superuser,
/// matching PostgreSQL's `superuser()`. `SET ROLE` to a non-superuser role
/// makes it false.
pub fn isSuperuser() err.Error!bool {
    return guard.call(c.superuser, .{});
}

/// True when `role` has the superuser attribute, matching PostgreSQL's
/// `superuser_arg()`. An unknown OID returns false.
pub fn isSuperuserRole(role: Oid) err.Error!bool {
    return guard.call(c.superuser_arg, .{role.value});
}
