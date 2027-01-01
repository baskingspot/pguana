//! objects: object addresses, extension inventory, and dependencies through
//! pguana.objects.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .objects_extension_of_function = pguana.function(objectsExtensionOfFunction, .{
            .args = .{"func_oid"},
            .volatility = .stable,
        }),
        .objects_function_has_extension_dependency = pguana.function(
            objectsFunctionHasExtensionDependency,
            .{ .args = .{"func_oid"}, .volatility = .stable },
        ),
        .objects_extension_member_count = pguana.function(objectsExtensionMemberCount, .{
            .args = .{"ext_name"},
            .volatility = .stable,
        }),
        .objects_extensions = pguana.function(objectsExtensions, .{ .volatility = .stable }),
        .objects_dependent_views = pguana.function(objectsDependentViews, .{
            .args = .{"table_name"},
            .volatility = .stable,
        }),
        .objects_ddl_target = pguana.function(objectsDdlTarget, .{
            .args = .{ "sql", "missing_ok" },
            .volatility = .stable,
        }),
    },
});

const ExtensionRow = struct {
    oid: pguana.Oid,
    name: []const u8,
    version: []const u8,
    owner: pguana.Oid,
    schema: pguana.Oid,
    relocatable: bool,
};

const ViewRow = struct {
    view_oid: pguana.Oid,
    view_name: []const u8,
};

const TargetRow = struct {
    class_id: pguana.Oid,
    object_id: pguana.Oid,
    object_sub_id: i32,
};

fn objectsExtensionOfFunction(func_oid: pguana.Oid) !?[]const u8 {
    const address: pguana.ObjectAddress = .function(func_oid);
    const ext_oid = (try pguana.extensionOf(address)) orelse return null;
    const info = (try pguana.extensionInfo(ext_oid)) orelse return null;
    return info.name;
}

fn objectsFunctionHasExtensionDependency(func_oid: pguana.Oid) !bool {
    const deps = try pguana.dependencies(.function(func_oid));
    for (deps) |dep| {
        if (dep.kind == .extension and dep.referenced.class() == .extension) return true;
    }
    return false;
}

fn objectsExtensionMemberCount(ext_name: []const u8) !i64 {
    const ext_oid = (try pguana.findExtension(ext_name)) orelse return 0;
    const members = try pguana.extensionMembers(ext_oid);
    return @intCast(members.len);
}

fn objectsExtensions() !pguana.Table(ExtensionRow) {
    const items = try pguana.extensions();
    const rows = try pguana.allocator.alloc(ExtensionRow, items.len);
    for (items, 0..) |item, i| {
        rows[i] = .{
            .oid = item.oid,
            .name = item.name,
            .version = item.version,
            .owner = item.owner,
            .schema = item.schema,
            .relocatable = item.relocatable,
        };
    }
    return .fromSlice(rows);
}

fn objectsDependentViews(table_name: []const u8) !pguana.Table(ViewRow) {
    const table_oid = try pguana.relationOid(.{ .unqualified = table_name });
    const deps = try pguana.dependents(.relation(table_oid));
    var out: std.ArrayList(ViewRow) = .empty;
    for (deps) |dep| {
        if (dep.kind != .normal) continue;
        if (dep.dependent.class() != .rewrite_rule) continue;
        const view = (try viewForRule(dep.dependent.object_id)) orelse continue;
        var duplicate = false;
        for (out.items) |row| {
            if (row.view_oid.value == view.view_oid.value) {
                duplicate = true;
                break;
            }
        }
        if (duplicate) continue;
        try out.append(pguana.allocator, view);
    }
    return .fromSlice(try out.toOwnedSlice(pguana.allocator));
}

fn viewForRule(rule_oid: pguana.Oid) !?ViewRow {
    var rewrite_rel: pguana.Relation = try .open(
        pguana.ObjectClass.rewrite_rule.toOid(),
        .access_share,
    );
    defer rewrite_rel.close();
    var rules: pguana.CatalogScan = try rewrite_rel.catalogScan();
    defer rules.close();
    var view_oid: ?pguana.Oid = null;
    while (try rules.next()) |rule| {
        const oid = try rule.getByName(pguana.Oid, "oid");
        if (oid.value == rule_oid.value) {
            view_oid = try rule.getByName(pguana.Oid, "ev_class");
            break;
        }
    }
    const target = view_oid orelse return null;
    var view_tuple = (try pguana.lookupSysCache(.rel_oid, .{target})) orelse return null;
    defer view_tuple.release();
    const name_value = try view_tuple.getByName(pguana.Name, "relname");
    const name = try pguana.allocator.dupe(u8, name_value.bytes());
    return .{ .view_oid = target, .view_name = name };
}

fn objectsDdlTarget(sql: []const u8, missing_ok: bool) !pguana.Table(TargetRow) {
    const reference = (try ddlObjectRef(sql)) orelse
        return pguana.raiseFmt(.invalid_parameter_value, "statement has no object reference", .{});
    const address: pguana.ObjectAddress = if (missing_ok)
        (try pguana.findObjectRef(reference, .access_share)) orelse return .fromSlice(&.{})
    else
        try pguana.resolveObjectRef(reference, .access_share);
    const rows = try pguana.allocator.alloc(TargetRow, 1);
    rows[0] = .{
        .class_id = address.class_id,
        .object_id = address.object_id,
        .object_sub_id = address.object_sub_id,
    };
    return .fromSlice(rows);
}

fn ddlObjectRef(sql: []const u8) !?pguana.ObjectRef {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return null;
    const statement = raw.stmt() orelse return null;
    if (statement.cast(pguana.AlterOwnerStmt)) |owner| {
        const reference = try owner.object();
        return reference;
    }
    if (statement.cast(pguana.AlterObjectSchemaStmt)) |schema| {
        const reference = try schema.object();
        return reference;
    }
    if (statement.cast(pguana.AlterExtensionContentsStmt)) |contents| {
        const reference = try contents.object();
        return reference;
    }
    return null;
}

fn setupObjects() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const statements = [_][]const u8{
        "CREATE TABLE objects_parent (a integer, b text)",
        "CREATE TABLE objects_other (a integer)",
        "CREATE VIEW objects_view AS SELECT a, b FROM objects_parent",
        "CREATE VIEW objects_view_b AS SELECT b FROM objects_parent",
        "CREATE VIEW objects_view_indirect AS SELECT a FROM objects_view",
    };
    for (statements) |statement| _ = try conn.exec(statement, .{});
}

pub const tests = pguana.tests(.{
    .setup = setupObjects,
    .cases = .{
        pguana.case("reports extension membership of functions", testExtensionMembership, .{}),
        pguana.case("reads direct object properties", testProperties, .{}),
        pguana.case("lists extensions and their members", testExtensionInventory, .{}),
        pguana.case("lists views that depend on a table", testDependentViews, .{}),
        pguana.case("rejects an unknown table when listing views", testMissingTable, .{
            .expect_error = .{
                .sqlstate = .undefined_table,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects an unknown extension name", testMissingExtension, .{
            .expect_error = .{
                .sqlstate = .undefined_object,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("returned records outlive catalog resources", testResourceClosure, .{}),
        pguana.case("resolves ALTER OWNER and SET SCHEMA targets", testDdlTargets, .{}),
        pguana.case("finds missing DDL targets without an error", testMissingDdlTarget, .{}),
        pguana.case("rejects a missing DDL target", testRejectsMissingDdlTarget, .{
            .expect_error = .{
                .sqlstate = .undefined_function,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects an unsupported object reference shape", testUnsupportedDdlShape, .{
            .expect_error = .{
                .sqlstate = .feature_not_supported,
                .message_contains = "cannot be resolved",
            },
        }),
        pguana.case("resolves a type name list", testTypeNameList, .{}),
        pguana.case("rejects resolution without a lock mode", testNoDdlLock, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "lock mode",
            },
        }),
        pguana.case("rejects a missing relation DDL target", testRejectsMissingTable, .{
            .expect_error = .{
                .sqlstate = .undefined_table,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("retains relation locks after resolving", testRetainedDdlLock, .{}),
        pguana.case("locks local, shared and relation addresses", testObjectLocks, .{}),
    },
});

fn testExtensionMembership() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const extension_name = (try conn.queryOne(
        ?[]const u8,
        "SELECT objects_extension_of_function(" ++
            "to_regprocedure('objects_extension_of_function(oid)')::oid)",
        .{},
    )).?;
    try testing.expectEqualStrings("objects", extension_name);
    const builtin_name = try conn.queryOne(
        ?[]const u8,
        "SELECT objects_extension_of_function(" ++
            "to_regprocedure('pg_catalog.format_type(oid,integer)')::oid)",
        .{},
    );
    try testing.expect(builtin_name == null);

    const has_dependency = (try conn.queryOne(
        bool,
        "SELECT objects_function_has_extension_dependency(" ++
            "to_regprocedure('objects_extension_of_function(oid)')::oid)",
        .{},
    )).?;
    try testing.expect(has_dependency);
    const builtin_dependency = (try conn.queryOne(
        bool,
        "SELECT objects_function_has_extension_dependency(" ++
            "to_regprocedure('pg_catalog.format_type(oid,integer)')::oid)",
        .{},
    )).?;
    try testing.expect(!builtin_dependency);
}

fn testExtensionInventory() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const ext_oid = try pguana.extensionOid("objects");
    try testing.expect(ext_oid.isValid());
    const members = (try conn.queryOne(
        i64,
        "SELECT objects_extension_member_count('objects')",
        .{},
    )).?;
    try testing.expect(members > 0);
    const missing = (try conn.queryOne(
        i64,
        "SELECT objects_extension_member_count('no_such_pguana_objects_extension')",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 0), missing);
    const listed = (try conn.queryOne(
        bool,
        "SELECT EXISTS (SELECT 1 FROM objects_extensions() " ++
            "WHERE name = 'objects' AND length(version) > 0 " ++
            "AND owner::oid <> 0 AND schema::oid <> 0)",
        .{},
    )).?;
    try testing.expect(listed);
}

fn testDependentViews() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    var rows = try conn.query(
        "SELECT view_name FROM objects_dependent_views('objects_parent') ORDER BY view_name",
        .{},
    );
    try testing.expect(rows.next());
    try testing.expectEqualStrings("objects_view", try rows.row().get([]const u8, 0));
    try testing.expect(rows.next());
    try testing.expectEqualStrings("objects_view_b", try rows.row().get([]const u8, 0));
    try testing.expect(!rows.next());

    var other = try conn.query(
        "SELECT count(*) FROM objects_dependent_views('objects_other')",
        .{},
    );
    try testing.expect(other.next());
    try testing.expectEqual(@as(i64, 0), try other.row().get(i64, 0));
}

fn testMissingTable() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.query("SELECT * FROM objects_dependent_views('no_such_objects_table')", .{});
}

fn testMissingExtension() !void {
    _ = try pguana.extensionOid("no_such_pguana_objects_extension");
}

fn testResourceClosure() !void {
    const all = try pguana.extensions();
    var found = false;
    for (all) |item| {
        if (std.mem.eql(u8, item.name, "objects")) {
            found = true;
            break;
        }
    }
    try testing.expect(found);

    const ext_oid = try pguana.extensionOid("objects");
    const info = (try pguana.extensionInfo(ext_oid)).?;
    try testing.expectEqualStrings("objects", info.name);
    try testing.expect(info.version.len > 0);

    const members = try pguana.extensionMembers(ext_oid);
    try testing.expect(members.len > 0);
    const member = members[0];
    const owner = (try pguana.extensionOf(member)).?;
    try testing.expectEqual(ext_oid.value, owner.value);

    const deps = try pguana.dependencies(member);
    var has_extension_dependency = false;
    for (deps) |dep| {
        if (dep.kind == .extension and dep.referenced.class() == .extension) {
            has_extension_dependency = true;
            break;
        }
    }
    try testing.expect(has_extension_dependency);

    const reverse = try pguana.dependents(.extension(ext_oid));
    try testing.expect(reverse.len > 0);
}

fn testDdlTargets() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const function_target = (try conn.queryOne(
        bool,
        "SELECT class_id = 'pg_proc'::regclass::oid " ++
            "AND object_id = to_regprocedure('objects_extension_of_function(oid)')::oid " ++
            "AND object_sub_id = 0 " ++
            "FROM objects_ddl_target(" ++
            "'ALTER FUNCTION objects_extension_of_function(oid) OWNER TO postgres', false)",
        .{},
    )).?;
    try testing.expect(function_target);
    const table_target = (try conn.queryOne(
        bool,
        "SELECT class_id = 'pg_class'::regclass::oid " ++
            "AND object_id = 'objects_parent'::regclass::oid " ++
            "AND object_sub_id = 0 " ++
            "FROM objects_ddl_target('ALTER TABLE objects_parent SET SCHEMA public', false)",
        .{},
    )).?;
    try testing.expect(table_target);
    const type_target = (try conn.queryOne(
        bool,
        "SELECT class_id = 'pg_type'::regclass::oid " ++
            "AND object_id = 'int4'::regtype::oid " ++
            "FROM objects_ddl_target(" ++
            "'ALTER EXTENSION objects ADD TYPE pg_catalog.int4', false)",
        .{},
    )).?;
    try testing.expect(type_target);
    const schema_target = (try conn.queryOne(
        bool,
        "SELECT class_id = 'pg_namespace'::regclass::oid " ++
            "AND object_id = 'public'::regnamespace::oid " ++
            "FROM objects_ddl_target('ALTER SCHEMA public OWNER TO postgres', false)",
        .{},
    )).?;
    try testing.expect(schema_target);
}

fn testMissingDdlTarget() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const function_rows = (try conn.queryOne(
        i64,
        "SELECT count(*) FROM objects_ddl_target(" ++
            "'ALTER FUNCTION no_such_pguana_objectref_function() OWNER TO postgres', true)",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 0), function_rows);
    const table_rows = (try conn.queryOne(
        i64,
        "SELECT count(*) FROM objects_ddl_target(" ++
            "'ALTER TABLE no_such_pguana_objectref_table SET SCHEMA public', true)",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 0), table_rows);
}

fn testRejectsMissingDdlTarget() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.query(
        "SELECT * FROM objects_ddl_target(" ++
            "'ALTER FUNCTION no_such_pguana_objectref_function() OWNER TO postgres', false)",
        .{},
    );
}

fn testUnsupportedDdlShape() !void {
    const statements = try pguana.parse.raw("ALTER TABLE objects_parent SET SCHEMA public");
    const raw = statements.get(0) orelse return error.MissingStatement;
    const statement = raw.stmt() orelse return error.MissingStatement;
    const schema = statement.cast(pguana.AlterObjectSchemaStmt) orelse
        return error.MissingStatement;
    var reference = try schema.object();
    reference.kind = .function;
    _ = try pguana.findObjectRef(reference, .access_share);
}

fn testRetainedDdlLock() !void {
    const statements = try pguana.parse.raw("ALTER TABLE objects_other SET SCHEMA public");
    const raw = statements.get(0) orelse return error.MissingStatement;
    const statement = raw.stmt() orelse return error.MissingStatement;
    const schema = statement.cast(pguana.AlterObjectSchemaStmt) orelse
        return error.MissingStatement;
    const reference = try schema.object();
    const address = try pguana.resolveObjectRef(reference, .access_exclusive);
    try testing.expectEqual(pguana.ObjectClass.relation, address.class());
    const table_oid = try pguana.relationOid(.{ .unqualified = "objects_other" });
    try testing.expectEqual(table_oid.value, address.object_id.value);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const held = (try conn.queryOne(
        bool,
        "SELECT EXISTS (SELECT 1 FROM pg_locks " ++
            "WHERE relation = $1 AND pid = pg_backend_pid() " ++
            "AND mode = 'AccessExclusiveLock')",
        .{table_oid},
    )).?;
    try testing.expect(held);
}

fn testNoDdlLock() !void {
    const statements = try pguana.parse.raw("ALTER TABLE objects_parent SET SCHEMA public");
    const raw = statements.get(0) orelse return error.MissingStatement;
    const statement = raw.stmt() orelse return error.MissingStatement;
    const schema = statement.cast(pguana.AlterObjectSchemaStmt) orelse
        return error.MissingStatement;
    const reference = try schema.object();
    _ = try pguana.findObjectRef(reference, .none);
}

fn testRejectsMissingTable() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.query(
        "SELECT * FROM objects_ddl_target(" ++
            "'ALTER TABLE no_such_pguana_objectref_table SET SCHEMA public', false)",
        .{},
    );
}

fn testTypeNameList() !void {
    const statements = try pguana.parse.raw("ALTER TYPE pg_catalog.int4 SET SCHEMA pg_catalog");
    const raw = statements.get(0) orelse return error.MissingStatement;
    const statement = raw.stmt() orelse return error.MissingStatement;
    const schema = statement.cast(pguana.AlterObjectSchemaStmt) orelse
        return error.MissingStatement;
    const reference = try schema.object();
    const address = (try pguana.findObjectRef(reference, .access_share)).?;
    try testing.expectEqual(pguana.ObjectClass.type_object, address.class());
    try testing.expectEqual(pguana.TypeOid.int4.toOid(), address.object_id);
}

fn testObjectLocks() !void {
    const installed: pguana.ObjectAddress = .extension(try pguana.extensionOid("objects"));
    const role: pguana.ObjectAddress = .at(.role, pguana.role.currentUserId());
    const id = try pguana.relationOid(.{ .unqualified = "objects_parent" });
    const column: pguana.ObjectAddress = .relationColumn(id, 1);
    try installed.lock(.access_share);
    try role.lock(.access_share);
    try column.lock(.share);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const held = try conn.queryOne(
        i64,
        "SELECT count(*) FROM pg_locks WHERE pid = pg_backend_pid() AND granted AND (" ++
            "(locktype = 'relation' AND relation = $1 AND mode = 'ShareLock') OR " ++
            "(locktype = 'object' AND mode = 'AccessShareLock' AND objsubid = 0 AND (" ++
            "(classid = 'pg_authid'::regclass AND objid = $2 AND database = 0) OR " ++
            "(classid = 'pg_extension'::regclass AND objid = $3 AND database = " ++
            "(SELECT oid FROM pg_database WHERE datname = current_database())))))",
        .{ id, role.object_id, installed.object_id },
    );
    try testing.expectEqual(3, held.?);
}

fn testProperties() !void {
    const table = try pguana.relationOid(.{ .unqualified = "objects_parent" });
    const column: pguana.ObjectAddress = .relationColumn(table, 1);
    const properties = (try column.properties()).?;
    var rel: pguana.Relation = try .open(table, .access_share);
    defer rel.close();
    try testing.expectEqual(rel.owner(), properties.owner.?);
    try testing.expectEqual(rel.namespaceOid(), properties.namespace.?);
    const schema: pguana.ObjectAddress = .at(.namespace, rel.namespaceOid());
    const schema_info = (try schema.properties()).?;
    try testing.expect(schema_info.owner != null);
    try testing.expect(schema_info.namespace == null);
    const missing: pguana.ObjectAddress = .function(.invalid);
    try testing.expect(try missing.properties() == null);
    const routine: pguana.ObjectAddress = .function(try pguana.functionOid(
        .{ .unqualified = "objects_extension_of_function" },
        &.{.oid},
    ));
    const routine_info = (try routine.properties()).?;
    try testing.expectEqual(pguana.role.currentUserId(), routine_info.owner.?);
    try testing.expectEqual(properties.namespace, routine_info.namespace);
    // pg_rewrite has an OID index but no OID syscache or direct owner.
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rule_oid = try conn.queryOne(
        pguana.Oid,
        "SELECT oid FROM pg_rewrite WHERE ev_class = 'objects_view'::regclass",
        .{},
    );
    const rule: pguana.ObjectAddress = .rewriteRule(rule_oid.?);
    const rule_info = (try rule.properties()).?;
    try testing.expect(rule_info.owner == null);
    try testing.expect(rule_info.namespace == null);
}
