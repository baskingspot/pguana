//! roles: read-only role queries and SET/ALTER ROLE parse-tree inspection.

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
        .role_alter_connection_limit = pguana.function(roleAlterConnectionLimit, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .role_set_search_path = pguana.function(roleSetSearchPath, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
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

fn settingStatement(stmt: pguana.Node) !?pguana.VariableSetStmt {
    if (stmt.cast(pguana.VariableSetStmt)) |set| return set;
    if (stmt.cast(pguana.AlterRoleSetStmt)) |alter| {
        const value = try alter.set();
        return value;
    }
    return null;
}

fn roleAlterConnectionLimit(sql: []const u8) !?i32 {
    const statements = try pguana.parse.raw(sql);
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const alter = stmt.cast(pguana.AlterRoleStmt) orelse continue;
        _ = try alter.role();
        const options = try alter.options();
        const option = try options.find("connectionlimit") orelse return null;
        const value = try option.string();
        const limit = try std.fmt.parseInt(i32, value, 10);
        return limit;
    }
    return null;
}

fn roleSetSearchPath(sql: []const u8) !?[]const u8 {
    const statements = try pguana.parse.raw(sql);
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const setting = try settingStatement(stmt) orelse continue;
        const name = setting.name() orelse return null;
        if (!mem.eql(u8, name, "search_path")) return null;
        return setting.formatted();
    }
    return null;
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
        pguana.case("inspects SET and RESET statements", testSetStatements, .{}),
        pguana.case("inspects ALTER ROLE attributes and SET forms", testAlterRoleStatements, .{}),
        pguana.case("resolves RoleSpec targets without poisoning", testRoleSpecLookup, .{}),
        pguana.case("parses roles through the SQL functions", testRoleParsingFunctions, .{}),
        pguana.case("recovers a SET value formatting error", testSetFormatErrorRecovered, .{}),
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
    privilege: pguana.RolePrivilege,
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
    for (std.enums.values(pguana.RolePrivilege)) |privilege| {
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

fn statement(sql: []const u8) !pguana.Node {
    const parsed = try pguana.parse.raw(sql);
    const raw = parsed.get(0) orelse return error.MissingStatement;
    return raw.stmt() orelse error.MissingStatement;
}

fn expectStringLiteral(node: pguana.Node, expected: []const u8) !void {
    const literal = node.cast(pguana.RawConstant) orelse return error.ExpectedAConst;
    try testing.expect(!literal.isNull());
    const value = (try literal.value()) orelse return error.ExpectedValue;
    switch (value) {
        .string => |text| try testing.expectEqualStrings(expected, text),
        else => return error.ExpectedStringLiteral,
    }
}

fn expectIntegerLiteral(node: pguana.Node, expected: i32) !void {
    const literal = node.cast(pguana.RawConstant) orelse return error.ExpectedAConst;
    try testing.expect(!literal.isNull());
    const value = (try literal.value()) orelse return error.ExpectedValue;
    switch (value) {
        .integer => |number| try testing.expectEqual(expected, number),
        else => return error.ExpectedIntegerLiteral,
    }
}

fn testSetStatements() !void {
    const plain = (try statement("SET search_path = public, pg_catalog"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expectEqualStrings("search_path", plain.name().?);
    try testing.expectEqual(pguana.SetScope.session, plain.scope());
    try testing.expectEqual(pguana.VariableSetKind.set_value, plain.kind());
    const values = try plain.values();
    try testing.expectEqual(@as(usize, 2), values.len());
    try expectStringLiteral(values.get(0).?, "public");
    try expectStringLiteral(values.get(1).?, "pg_catalog");
    try testing.expectEqualStrings("public, pg_catalog", (try plain.formatted()).?);

    const local = (try statement("SET LOCAL search_path TO roles_alpha, public"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expectEqual(pguana.SetScope.local, local.scope());
    try testing.expectEqual(pguana.VariableSetKind.set_value, local.kind());
    try testing.expectEqualStrings("roles_alpha, public", (try local.formatted()).?);

    const timeout = (try statement("SET statement_timeout = 1000"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    const timeout_values = try timeout.values();
    try testing.expectEqual(@as(usize, 1), timeout_values.len());
    try expectIntegerLiteral(timeout_values.get(0).?, 1000);
    try testing.expectEqualStrings("1000", (try timeout.formatted()).?);

    const reset = (try statement("RESET search_path"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expectEqualStrings("search_path", reset.name().?);
    try testing.expectEqual(pguana.SetScope.session, reset.scope());
    try testing.expectEqual(pguana.VariableSetKind.reset, reset.kind());
    try testing.expect((try reset.values()).isEmpty());
    try testing.expect((try reset.formatted()) == null);

    const reset_all = (try statement("RESET ALL"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expect(reset_all.name() == null);
    try testing.expectEqual(pguana.VariableSetKind.reset_all, reset_all.kind());
    try testing.expect((try reset_all.values()).isEmpty());
    try testing.expect((try reset_all.formatted()) == null);

    const default_value = (try statement("SET search_path TO DEFAULT"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expectEqual(pguana.VariableSetKind.set_default, default_value.kind());
    try testing.expect((try default_value.formatted()) == null);

    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET LOCAL search_path = roles_alpha, public", .{});
    const current = (try conn.queryOne(
        []const u8,
        "SELECT current_setting('search_path')",
        .{},
    )).?;
    const from_current = (try statement("SET search_path FROM CURRENT"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expectEqual(pguana.VariableSetKind.set_current, from_current.kind());
    try testing.expectEqualStrings(current, (try from_current.formatted()).?);
}

fn testAlterRoleStatements() !void {
    const alter = (try statement("ALTER ROLE pguana_roles_beta CONNECTION LIMIT 7"))
        .cast(pguana.AlterRoleStmt) orelse return error.ExpectedAlterRole;
    const role = try alter.role();
    try testing.expectEqual(pguana.RoleSpecKind.name, role.kind());
    try testing.expectEqualStrings("pguana_roles_beta", role.name().?);
    const beta = try pguana.role.oidFromName("pguana_roles_beta");
    try testing.expectEqual(beta.value, (try role.find()).?.value);
    try testing.expectEqual(beta.value, (try role.oid()).value);
    const options = try alter.options();
    try testing.expectEqual(@as(usize, 1), options.len());
    const limit = (try options.find("connectionlimit")).?;
    try testing.expectEqualStrings("connectionlimit", try limit.name());
    try testing.expect(limit.namespace() == null);
    try testing.expect(limit.action() == null);
    try testing.expectEqualStrings("7", try limit.string());

    const current = (try statement("ALTER ROLE CURRENT_USER CONNECTION LIMIT 5"))
        .cast(pguana.AlterRoleStmt) orelse return error.ExpectedAlterRole;
    const current_spec = try current.role();
    try testing.expectEqual(pguana.RoleSpecKind.current_user, current_spec.kind());
    try testing.expect(current_spec.name() == null);
    const current_id = pguana.role.currentUserId();
    try testing.expectEqual(current_id.value, (try current_spec.find()).?.value);
    try testing.expectEqual(current_id.value, (try current_spec.oid()).value);

    const session = (try statement("ALTER ROLE SESSION_USER CONNECTION LIMIT 5"))
        .cast(pguana.AlterRoleStmt) orelse return error.ExpectedAlterRole;
    const session_spec = try session.role();
    try testing.expectEqual(pguana.RoleSpecKind.session_user, session_spec.kind());
    try testing.expectEqual(
        pguana.role.sessionUserId().value,
        (try session_spec.oid()).value,
    );

    const current_role = (try statement("ALTER ROLE CURRENT_ROLE CONNECTION LIMIT 5"))
        .cast(pguana.AlterRoleStmt) orelse return error.ExpectedAlterRole;
    try testing.expectEqual(
        pguana.RoleSpecKind.current_role,
        (try current_role.role()).kind(),
    );

    const alter_set = (try statement(
        "ALTER ROLE pguana_roles_beta SET search_path = roles_alpha, public",
    )).cast(pguana.AlterRoleSetStmt) orelse return error.ExpectedAlterRoleSet;
    const target = (try alter_set.role()) orelse return error.ExpectedRole;
    try testing.expectEqualStrings("pguana_roles_beta", target.name().?);
    try testing.expect(alter_set.database() == null);
    const set = try alter_set.set();
    try testing.expectEqualStrings("search_path", set.name().?);
    try testing.expectEqual(pguana.SetScope.session, set.scope());
    try testing.expectEqual(pguana.VariableSetKind.set_value, set.kind());
    try testing.expectEqual(@as(usize, 2), (try set.values()).len());
    try testing.expectEqualStrings("roles_alpha, public", (try set.formatted()).?);

    const alter_all = (try statement(
        "ALTER ROLE ALL IN DATABASE postgres RESET search_path",
    )).cast(pguana.AlterRoleSetStmt) orelse return error.ExpectedAlterRoleSet;
    try testing.expect((try alter_all.role()) == null);
    try testing.expectEqualStrings("postgres", alter_all.database().?);
    const reset = try alter_all.set();
    try testing.expectEqual(pguana.VariableSetKind.reset, reset.kind());
    try testing.expect((try reset.formatted()) == null);
}

fn testRoleSpecLookup() !void {
    const missing_stmt = (try statement("ALTER ROLE pguana_roles_missing CONNECTION LIMIT 5"))
        .cast(pguana.AlterRoleStmt) orelse return error.ExpectedAlterRole;
    const missing = try missing_stmt.role();
    try testing.expect((try missing.find()) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.guard.isPoisoned());
    try testing.expectError(error.PgError, missing.oid());
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .undefined_object);
    try testing.expect(mem.find(u8, report.message, "does not exist") != null);
    try testing.expect(pguana.consumeError(error.PgError, .undefined_object));
    try testing.expect(!pguana.guard.isPoisoned());

    const public_stmt = (try statement("ALTER ROLE PUBLIC CONNECTION LIMIT 5"))
        .cast(pguana.AlterRoleStmt) orelse return error.ExpectedAlterRole;
    const public_spec = try public_stmt.role();
    try testing.expectEqual(pguana.RoleSpecKind.public, public_spec.kind());
    try testing.expect(public_spec.name() == null);
    try testing.expect((try public_spec.find()) == null);
    try testing.expectError(error.PgError, public_spec.oid());
    try testing.expect(pguana.currentError().sqlstate == .undefined_object);
    pguana.clearError();

    try testing.expect((try statement("SELECT 1")).cast(pguana.RoleSpec) == null);
    const set = (try statement("SET search_path = public"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expect((try set.values()).get(0).?.cast(pguana.AlterRoleStmt) == null);
}

fn testRoleParsingFunctions() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const limit = (try conn.queryOne(
        i32,
        "SELECT role_alter_connection_limit(" ++
            "'ALTER ROLE pguana_roles_beta CONNECTION LIMIT 9')",
        .{},
    )).?;
    try testing.expectEqual(@as(i32, 9), limit);
    const none = (try conn.queryOne(
        bool,
        "SELECT role_alter_connection_limit('SELECT 1') IS NULL",
        .{},
    )).?;
    try testing.expect(none);
    const path = (try conn.queryOne(
        []const u8,
        "SELECT role_set_search_path('SET search_path = public, pg_catalog')",
        .{},
    )).?;
    try testing.expectEqualStrings("public, pg_catalog", path);
    const local = (try conn.queryOne(
        []const u8,
        "SELECT role_set_search_path('SET LOCAL search_path = roles_alpha, public')",
        .{},
    )).?;
    try testing.expectEqualStrings("roles_alpha, public", local);
    const alter_path = (try conn.queryOne(
        []const u8,
        "SELECT role_set_search_path(" ++
            "'ALTER ROLE pguana_roles_beta SET search_path = roles_alpha')",
        .{},
    )).?;
    try testing.expectEqualStrings("roles_alpha", alter_path);
    const reset = (try conn.queryOne(
        bool,
        "SELECT role_set_search_path('RESET search_path') IS NULL",
        .{},
    )).?;
    try testing.expect(reset);
}

fn testSetFormatErrorRecovered() !void {
    const set = (try statement("SET statement_timeout = 1, 2"))
        .cast(pguana.VariableSetStmt) orelse return error.ExpectedSet;
    try testing.expectEqual(@as(usize, 2), (try set.values()).len());
    const Format = struct {
        const Self = @This();
        stmt: pguana.VariableSetStmt,

        pub fn call(self: Self) pguana.Error!void {
            _ = try self.stmt.formatted();
        }
    };
    try testing.expectError(error.PgError, pguana.subtransaction(Format{ .stmt = set }));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .invalid_parameter_value);
    try testing.expect(mem.find(u8, report.message, "takes only one argument") != null);
    try testing.expect(pguana.consumeError(error.PgError, .invalid_parameter_value));
    try testing.expect(!pguana.guard.isPoisoned());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const one = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), one);
}

fn testUnknownRoleCaught() !void {
    try testing.expect((try pguana.role.findByName("pguana_roles_missing")) == null);
    try testing.expect((try pguana.role.findByOid(.{ .value = 2147483647 })) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expectEqualStrings("", pguana.currentError().message);
    try testing.expect(!pguana.guard.isPoisoned());
    try testing.expectError(error.PgError, pguana.role.oidFromName("pguana_roles_missing"));
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .undefined_object);
    try testing.expect(mem.find(u8, report.message, "does not exist") != null);
    pguana.clearError();
    try testing.expect((try pguana.role.findByName("pguana_roles_missing")) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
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
