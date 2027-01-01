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
