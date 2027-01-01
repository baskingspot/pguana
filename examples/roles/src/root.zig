//! roles: read-only role and identity queries over pguana.role.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .role_current_user = pguana.function(roleCurrentUser, .{ .volatility = .stable }),
        .role_session_user = pguana.function(roleSessionUser, .{ .volatility = .stable }),
        .role_authenticated_user = pguana.function(roleAuthenticatedUser, .{
            .volatility = .stable,
        }),
        .role_oid = pguana.function(roleOid, .{
            .args = .{"role"},
            .volatility = .stable,
        }),
        .role_name = pguana.function(roleName, .{
            .args = .{"role"},
            .volatility = .stable,
        }),
        .role_superuser = pguana.function(roleSuperuser, .{ .volatility = .stable }),
        .role_can_set = pguana.function(roleCanSet, .{
            .args = .{"role"},
            .volatility = .stable,
        }),
        .role_set_role = pguana.function(roleSetRole, .{ .volatility = .stable }),
    },
});

fn roleCurrentUser() ![]const u8 {
    return pguana.role.currentUser();
}

fn roleSessionUser() ![]const u8 {
    return pguana.role.sessionUser();
}

fn roleAuthenticatedUser() ![]const u8 {
    return pguana.role.authenticatedUser();
}

fn roleOid(role: []const u8) !pguana.Oid {
    return pguana.role.oidFromName(role);
}

fn roleName(role: pguana.Oid) ![]const u8 {
    return pguana.role.nameFromOid(role);
}

fn roleSuperuser() !bool {
    return pguana.role.isSuperuser();
}

fn roleCanSet(role: []const u8) !bool {
    const target = try pguana.role.oidFromName(role);
    return pguana.role.canSetRole(pguana.role.sessionUserId(), target);
}

fn roleSetRole() !?[]const u8 {
    const active = pguana.role.setRoleId() orelse return null;
    const name = try pguana.role.nameFromOid(active);
    return name;
}

fn setupRoles() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const statements = [_][]const u8{
        "CREATE ROLE pguana_roles_alpha",
        "CREATE ROLE pguana_roles_beta",
        "CREATE ROLE pguana_roles_member",
        "CREATE ROLE pguana_roles_usage",
        "CREATE ROLE pguana_roles_setter",
        "CREATE ROLE pguana_roles_admin",
        "CREATE ROLE pguana_roles_mid",
        "CREATE ROLE pguana_roles_top",
        "CREATE ROLE pguana_roles_other",
        "GRANT pguana_roles_beta TO pguana_roles_alpha " ++
            "WITH INHERIT TRUE, SET TRUE, ADMIN FALSE",
        "GRANT pguana_roles_usage TO pguana_roles_member " ++
            "WITH INHERIT FALSE, SET TRUE, ADMIN FALSE",
        "GRANT pguana_roles_setter TO pguana_roles_member " ++
            "WITH INHERIT TRUE, SET FALSE, ADMIN FALSE",
        "GRANT pguana_roles_admin TO pguana_roles_member " ++
            "WITH INHERIT FALSE, SET FALSE, ADMIN TRUE",
        "GRANT pguana_roles_mid TO pguana_roles_member " ++
            "WITH INHERIT TRUE, SET TRUE, ADMIN FALSE",
        "GRANT pguana_roles_top TO pguana_roles_mid " ++
            "WITH INHERIT TRUE, SET TRUE, ADMIN FALSE",
    };
    for (statements) |sql| _ = try conn.exec(sql, .{});
}

pub const tests = pguana.tests(.{
    .setup = setupRoles,
    .cases = .{
        pguana.case("reads the current identity", testCurrentIdentity, .{}),
        pguana.case("tracks differing users", testDifferingUsers, .{}),
        pguana.case("matches pg_has_role membership", testMembership, .{}),
        pguana.case("tracks SET ROLE state", testSetRoleState, .{}),
        pguana.case("reports an unknown role without poisoning", testUnknownRoleCaught, .{}),
        pguana.case("rejects an unknown role name", testUnknownName, .{
            .expect_error = .{
                .sqlstate = .undefined_object,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects an unknown role OID", testUnknownOid, .{
            .expect_error = .{
                .sqlstate = .undefined_object,
                .message_contains = "invalid role OID",
            },
        }),
        pguana.case("rejects a NUL byte in a role name", testNulName, .{
            .expect_error = .{
                .sqlstate = .invalid_text_representation,
                .message_contains = "NUL",
            },
        }),
    },
});

fn testCurrentIdentity() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();

    const current = (try conn.queryOne([]const u8, "SELECT current_user::text", .{})).?;
    const session = (try conn.queryOne([]const u8, "SELECT session_user::text", .{})).?;
    try testing.expectEqualStrings(current, try pguana.role.currentUser());
    try testing.expectEqualStrings(session, try pguana.role.sessionUser());
    try testing.expectEqualStrings(current, try pguana.role.authenticatedUser());

    const current_id = pguana.role.currentUserId();
    const session_id = pguana.role.sessionUserId();
    const auth_id = pguana.role.authenticatedUserId();
    try testing.expectEqual(current_id.value, session_id.value);
    try testing.expectEqual(current_id.value, auth_id.value);
    try testing.expectEqual(current_id.value, pguana.role.outerUserId().value);
    const catalog_id = (try conn.queryOne(
        pguana.Oid,
        "SELECT oid FROM pg_roles WHERE rolname = current_user",
        .{},
    )).?;
    try testing.expectEqual(catalog_id.value, current_id.value);
    try testing.expectEqual(catalog_id.value, (try pguana.role.oidFromName(current)).value);
    try testing.expectEqual(catalog_id.value, (try pguana.role.findByName(current)).?.value);
    try testing.expectEqualStrings(current, try pguana.role.nameFromOid(current_id));
    try testing.expectEqualStrings(current, (try pguana.role.findByOid(current_id)).?);

    try testing.expect(!pguana.role.isSetRoleActive());
    try testing.expect(pguana.role.setRoleId() == null);
    const superuser = (try conn.queryOne(
        bool,
        "SELECT rolsuper FROM pg_roles WHERE rolname = current_user",
        .{},
    )).?;
    try testing.expectEqual(superuser, try pguana.role.isSuperuser());
    try testing.expectEqual(superuser, try pguana.role.isSuperuserRole(current_id));
}

fn testDifferingUsers() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();

    const alpha = try pguana.role.oidFromName("pguana_roles_alpha");
    const beta = try pguana.role.oidFromName("pguana_roles_beta");
    const authenticated_id = pguana.role.authenticatedUserId();
    const authenticated_name = try pguana.role.authenticatedUser();
    try testing.expect(alpha.value != beta.value);
    try testing.expect(alpha.value != authenticated_id.value);
    try testing.expect(beta.value != authenticated_id.value);

    _ = try conn.exec("SET LOCAL SESSION AUTHORIZATION pguana_roles_alpha", .{});
    try testing.expectEqual(alpha.value, pguana.role.currentUserId().value);
    try testing.expectEqual(alpha.value, pguana.role.sessionUserId().value);
    try testing.expectEqual(authenticated_id.value, pguana.role.authenticatedUserId().value);
    try testing.expectEqual(alpha.value, pguana.role.outerUserId().value);
    try testing.expect(pguana.role.setRoleId() == null);
    try testing.expect(!pguana.role.isSetRoleActive());
    try testing.expect(!try pguana.role.isSuperuser());
    try testing.expectEqualStrings("pguana_roles_alpha", try pguana.role.currentUser());
    try testing.expectEqualStrings("pguana_roles_alpha", try pguana.role.sessionUser());
    try testing.expectEqualStrings(authenticated_name, try pguana.role.authenticatedUser());
    try expectSqlNames(&conn, "pguana_roles_alpha", "pguana_roles_alpha");

    _ = try conn.exec("SET LOCAL ROLE pguana_roles_beta", .{});
    try testing.expectEqual(beta.value, pguana.role.currentUserId().value);
    try testing.expectEqual(alpha.value, pguana.role.sessionUserId().value);
    try testing.expectEqual(authenticated_id.value, pguana.role.authenticatedUserId().value);
    try testing.expectEqual(beta.value, pguana.role.outerUserId().value);
    try testing.expectEqual(beta.value, pguana.role.setRoleId().?.value);
    try testing.expect(pguana.role.isSetRoleActive());
    try testing.expectEqualStrings("pguana_roles_beta", try pguana.role.currentUser());
    try testing.expectEqualStrings("pguana_roles_alpha", try pguana.role.sessionUser());
    try testing.expectEqualStrings(authenticated_name, try pguana.role.authenticatedUser());
    try expectSqlNames(&conn, "pguana_roles_beta", "pguana_roles_alpha");
    try testing.expect(!try pguana.role.isSuperuser());
    try testing.expect(!try pguana.role.isSuperuserRole(beta));
    try testing.expect(try pguana.role.isSuperuserRole(authenticated_id));

    _ = try conn.exec("RESET ROLE", .{});
    try testing.expectEqual(alpha.value, pguana.role.currentUserId().value);
    try testing.expect(!pguana.role.isSetRoleActive());
    _ = try conn.exec("RESET SESSION AUTHORIZATION", .{});
    try testing.expectEqual(authenticated_id.value, pguana.role.currentUserId().value);
    try testing.expectEqual(authenticated_id.value, pguana.role.sessionUserId().value);
}

fn expectSqlNames(conn: anytype, current: []const u8, session: []const u8) !void {
    const got_current = (try conn.queryOne([]const u8, "SELECT current_user::text", .{})).?;
    const got_session = (try conn.queryOne([]const u8, "SELECT session_user::text", .{})).?;
    try testing.expectEqualStrings(current, got_current);
    try testing.expectEqualStrings(session, got_session);
}

const PrivilegeCase = struct {
    target: []const u8,
    privilege: pguana.role.Privilege,
    sql: []const u8,
};

const membership_cases = [_]PrivilegeCase{
    .{ .target = "pguana_roles_usage", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_usage", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_usage", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_usage", .privilege = .admin, .sql = "MEMBER WITH ADMIN OPTION" },
    .{ .target = "pguana_roles_setter", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_setter", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_setter", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_admin", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_admin", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_admin", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_admin", .privilege = .admin, .sql = "MEMBER WITH ADMIN OPTION" },
    .{ .target = "pguana_roles_mid", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_mid", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_mid", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_top", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_top", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_top", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_other", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_other", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_other", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_other", .privilege = .admin, .sql = "MEMBER WITH ADMIN OPTION" },
    .{ .target = "pguana_roles_member", .privilege = .member, .sql = "MEMBER" },
    .{ .target = "pguana_roles_member", .privilege = .usage, .sql = "USAGE" },
    .{ .target = "pguana_roles_member", .privilege = .set, .sql = "SET" },
    .{ .target = "pguana_roles_member", .privilege = .admin, .sql = "MEMBER WITH ADMIN OPTION" },
};

fn testMembership() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();

    const member = try pguana.role.oidFromName("pguana_roles_member");
    const usage = try pguana.role.oidFromName("pguana_roles_usage");
    try testing.expect(try pguana.role.hasRole(member, usage, .member));
    try testing.expect(!try pguana.role.hasRole(member, usage, .usage));
    try testing.expect(try pguana.role.hasRole(member, usage, .set));
    try testing.expect(!try pguana.role.hasRole(member, usage, .admin));

    for (membership_cases) |item| {
        try expectMembershipCase(&conn, member, item);
    }
    try expectUnknownRoleMembership(&conn, member);

    for ([_]struct { target: []const u8, can_set: bool }{
        .{ .target = "pguana_roles_usage", .can_set = true },
        .{ .target = "pguana_roles_setter", .can_set = false },
        .{ .target = "pguana_roles_admin", .can_set = false },
        .{ .target = "pguana_roles_mid", .can_set = true },
        .{ .target = "pguana_roles_top", .can_set = true },
        .{ .target = "pguana_roles_other", .can_set = false },
    }) |item| {
        const target = try pguana.role.oidFromName(item.target);
        const can_set = try pguana.role.canSetRole(member, target);
        try testing.expectEqual(item.can_set, can_set);
        try testing.expectEqual(
            can_set,
            try pguana.role.hasRole(member, target, .set),
        );
    }

    _ = try conn.exec("SET LOCAL ROLE pguana_roles_member", .{});
    try expectCurrentMembership(&conn);
    _ = try conn.exec("RESET ROLE", .{});
}

fn expectMembershipCase(conn: anytype, member: pguana.Oid, item: PrivilegeCase) !void {
    const target = try pguana.role.oidFromName(item.target);
    const got = try pguana.role.hasRole(member, target, item.privilege);
    const expected = (try conn.queryOne(
        bool,
        "SELECT pg_has_role($1::name, $2::name, $3::text)",
        .{ "pguana_roles_member", item.target, item.sql },
    )).?;
    try testing.expectEqual(expected, got);
}

fn expectUnknownRoleMembership(conn: anytype, member: pguana.Oid) !void {
    const unknown: pguana.Oid = .{ .value = 2147483647 };
    for (std.enums.values(pguana.role.Privilege)) |privilege| {
        try testing.expect(!try pguana.role.hasRole(member, unknown, privilege));
    }
    try testing.expect(!try pguana.role.isSuperuserRole(unknown));
    const expected = (try conn.queryOne(
        bool,
        "SELECT pg_has_role($1::name, $2::oid, 'MEMBER')",
        .{ "pguana_roles_member", try pguana.param(.oid, unknown.value) },
    )).?;
    try testing.expect(!expected);
}

fn expectCurrentMembership(conn: anytype) !void {
    const member = pguana.role.currentUserId();
    try testing.expectEqual(
        (try pguana.role.oidFromName("pguana_roles_member")).value,
        member.value,
    );
    const usage = try pguana.role.oidFromName("pguana_roles_usage");
    try testing.expect(try pguana.role.currentHasRole(usage, .member));
    try testing.expect(!try pguana.role.currentHasRole(usage, .usage));
    try testing.expect(try pguana.role.currentHasRole(usage, .set));
    const expected = (try conn.queryOne(
        bool,
        "SELECT pg_has_role($1::name, $2::text)",
        .{ "pguana_roles_usage", "SET" },
    )).?;
    try testing.expectEqual(expected, try pguana.role.currentHasRole(usage, .set));
}

fn testSetRoleState() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();

    const session_id = pguana.role.sessionUserId();
    const beta = try pguana.role.oidFromName("pguana_roles_beta");
    try testing.expect(pguana.role.setRoleId() == null);
    try testing.expect(!pguana.role.isSetRoleActive());

    _ = try conn.exec("SET LOCAL ROLE pguana_roles_beta", .{});
    try testing.expectEqual(beta.value, pguana.role.setRoleId().?.value);
    try testing.expect(pguana.role.isSetRoleActive());
    try testing.expectEqual(beta.value, pguana.role.currentUserId().value);
    try testing.expectEqual(session_id.value, pguana.role.sessionUserId().value);
    try testing.expectEqual(beta.value, pguana.role.outerUserId().value);

    _ = try conn.exec("SET LOCAL ROLE NONE", .{});
    try testing.expect(pguana.role.setRoleId() == null);
    try testing.expect(!pguana.role.isSetRoleActive());
    try testing.expectEqual(session_id.value, pguana.role.currentUserId().value);
    try testing.expectEqual(session_id.value, pguana.role.outerUserId().value);
}

fn testUnknownRoleCaught() !void {
    try testing.expect((try pguana.role.findByName("pguana_roles_missing")) == null);
    try testing.expect((try pguana.role.findByOid(.{ .value = 2147483647 })) == null);
    try testing.expectEqualStrings("", pguana.err.current().sqlstate);
    try testing.expectEqualStrings("", pguana.err.current().message);
    try testing.expect(!pguana.guard.isPoisoned());
    try testing.expectError(error.PgError, pguana.role.oidFromName("pguana_roles_missing"));
    const report = pguana.err.current();
    try testing.expectEqualStrings("42704", report.sqlstate);
    try testing.expect(mem.find(u8, report.message, "does not exist") != null);
    pguana.err.clear();
    try testing.expect((try pguana.role.findByName("pguana_roles_missing")) == null);
    try testing.expectEqualStrings("", pguana.err.current().sqlstate);
    try testing.expect(!pguana.guard.isPoisoned());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const one = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), one);
}

fn testUnknownName() !void {
    _ = try pguana.role.oidFromName("pguana_roles_missing");
}

fn testUnknownOid() !void {
    _ = try pguana.role.nameFromOid(.{ .value = 2147483647 });
}

fn testNulName() !void {
    _ = try pguana.role.oidFromName("pguana\x00role");
}
