//! catalog: relations, syscache lookups, and catalog scans through pguana catalog APIs.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .relation_name = pguana.function(relationName, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .relation_exists = pguana.function(relationExists, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .catalog_tuple_count = pguana.function(catalogTupleCount, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .catalog_oid_for_name = pguana.function(catalogOidForName, .{
            .args = .{ "relid", "name", "namespace_oid" },
            .volatility = .stable,
        }),
        .catalog_name_exists = pguana.function(catalogNameExists, .{
            .args = .{ "relid", "name", "namespace_oid" },
            .volatility = .stable,
        }),
        .type_exists = pguana.function(typeExists, .{
            .args = .{"type_oid"},
            .volatility = .stable,
        }),
        .type_name = pguana.function(typeName, .{
            .args = .{"type_oid"},
            .volatility = .stable,
        }),
        .type_by_name_exists = pguana.function(typeByNameExists, .{
            .args = .{ "type_name", "namespace_oid" },
            .volatility = .stable,
        }),
    },
});

fn relationName(relid: pguana.Oid) ![]const u8 {
    var rel: pguana.Relation = try .open(relid, .access_share);
    defer rel.close();
    return pguana.allocator.dupe(u8, rel.name());
}

fn relationExists(relid: pguana.Oid) !bool {
    const opened: ?pguana.Relation = try .tryOpen(relid, .access_share);
    var rel = opened orelse return false;
    rel.close();
    return true;
}

fn catalogTupleCount(relid: pguana.Oid) !i64 {
    var rel: pguana.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.CatalogScan = try rel.catalogScan();
    defer scan.close();
    var count: i64 = 0;
    while (try scan.next()) |_| count += 1;
    return count;
}

fn catalogOidForName(relid: pguana.Oid, name: []const u8, namespace_oid: pguana.Oid) !?pguana.Oid {
    var rel: pguana.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.CatalogScan = try rel.catalogScanBy(.rel_name_nsp, .{ name, namespace_oid });
    defer scan.close();
    const tuple = (try scan.next()) orelse return null;
    const value = try tuple.getByName(pguana.Oid, "oid");
    return value;
}

fn catalogNameExists(relid: pguana.Oid, name: []const u8, namespace_oid: pguana.Oid) !bool {
    return (try catalogOidForName(relid, name, namespace_oid)) != null;
}

fn typeExists(type_oid: pguana.Oid) !bool {
    if (try pguana.lookupSysCache(.type_oid, .{type_oid})) |found| {
        var tuple = found;
        defer tuple.release();
        return true;
    }
    return false;
}

fn typeName(type_oid: pguana.Oid) !?[]const u8 {
    if (try pguana.lookupSysCache(.type_oid, .{type_oid})) |found| {
        var tuple = found;
        defer tuple.release();
        const name = try tuple.getByName(pguana.Name, "typname");
        const copy = try pguana.allocator.dupe(u8, name.bytes());
        return copy;
    }
    return null;
}

fn typeByNameExists(type_name: []const u8, namespace_oid: pguana.Oid) !bool {
    if (try pguana.lookupSysCache(.type_name_nsp, .{ type_name, namespace_oid })) |found| {
        var tuple = found;
        defer tuple.release();
        return true;
    }
    return false;
}

pub const tests = pguana.tests(.{
    .setup_sql = "CREATE UNLOGGED TABLE catalog_fixture (id int);",
    .cases = .{
        pguana.case("distinguishes new storage from persistence", testStorage, .{}),
        pguana.case("opens and closes a relation", testRelationName, .{}),
        pguana.case("lists only direct children and partitions", testInheritance, .{}),
        pguana.case("distinguishes view options from table options", testViews, .{}),
        pguana.case("scans a catalog relation", testCatalogScan, .{}),
        pguana.case("uses an indexed catalog scan", testIndexedCatalogScan, .{}),
        pguana.case("looks up type syscache entries", testTypeExists, .{}),
        pguana.case("reads typed syscache fields", testTypeName, .{}),
        pguana.case("looks up syscache entries by name", testTypeByNameExists, .{}),
        pguana.case("rejects embedded NUL in a name key", testNameNul, .{
            .expect_error = .{ .sqlstate = .invalid_text_representation },
        }),
    },
});

fn testStorage() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const id = try pguana.relationOid(.{ .unqualified = "catalog_fixture" });
    {
        var rel: pguana.Relation = try .open(id, .access_share);
        defer rel.close();
        try testing.expect(rel.persistence() == .unlogged);
        try testing.expect(!rel.createdOrRewritten());
    }
    _ = try conn.exec("TRUNCATE catalog_fixture", .{});
    var rewritten: pguana.Relation = try .open(id, .access_share);
    defer rewritten.close();
    try testing.expect(rewritten.persistence() == .unlogged);
    try testing.expect(rewritten.createdOrRewritten());
}

fn testViews() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE base (id integer) WITH (fillfactor=90)", .{});
    _ = try conn.exec("CREATE TEMP VIEW plain AS SELECT * FROM base", .{});
    _ = try conn.exec(
        "CREATE TEMP VIEW filtered WITH (security_invoker, security_barrier) " ++
            "AS SELECT * FROM base WHERE id > 0",
        .{},
    );
    for ([_][]const u8{ "base", "plain", "filtered" }, 0..) |name, i| {
        const id = try pguana.relationOid(.{ .unqualified = name });
        var rel: pguana.Relation = try .open(id, .access_share);
        defer rel.close();
        try testing.expect(rel.persistence() == .temporary);
        try testing.expect(rel.createdOrRewritten());
        try testing.expectEqual(pguana.role.currentUserId(), rel.owner());
        try testing.expectEqual(try pguana.namespaceOid("pg_temp"), rel.namespaceOid());
        var tuple = (try pguana.lookupSysCache(.rel_oid, .{id})).?;
        defer tuple.release();
        const code = try tuple.getByName(pguana.Char, "relkind");
        try testing.expectEqual(pguana.RelationKind.fromChar(code), rel.kind());
        if (i == 0) {
            try testing.expect(rel.kind() == .table);
            try testing.expect(rel.viewOptions() == null);
        } else {
            try testing.expect(rel.kind() == .view);
            const flags = rel.viewOptions().?;
            try testing.expectEqual(i == 2, flags.security_invoker);
            try testing.expectEqual(i == 2, flags.security_barrier);
        }
    }
}

fn testRelationName() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const name = (try conn.queryOne(
        []const u8,
        "SELECT relation_name('pg_class'::regclass::oid)",
        .{},
    )).?;
    try testing.expectEqualStrings("pg_class", name);
    const exists = (try conn.queryOne(
        bool,
        "SELECT relation_exists('pg_class'::regclass::oid)",
        .{},
    )).?;
    try testing.expect(exists);
    const missing = (try conn.queryOne(
        bool,
        "SELECT relation_exists(999999::oid)",
        .{},
    )).?;
    try testing.expect(!missing);
}

fn testCatalogScan() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const count = (try conn.queryOne(
        i64,
        "SELECT catalog_tuple_count('pg_class'::regclass::oid)",
        .{},
    )).?;
    try testing.expect(count > 0);
}

fn testIndexedCatalogScan() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const found = (try conn.queryOne(
        bool,
        "SELECT catalog_oid_for_name('pg_class'::regclass::oid, 'pg_class', " ++
            "'pg_catalog'::regnamespace::oid) = 'pg_class'::regclass::oid",
        .{},
    )).?;
    try testing.expect(found);
    const missing = (try conn.queryOne(
        bool,
        "SELECT catalog_name_exists('pg_class'::regclass::oid, 'no_such_relation', " ++
            "'pg_catalog'::regnamespace::oid)",
        .{},
    )).?;
    try testing.expect(!missing);
}

fn testTypeExists() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const exists = (try conn.queryOne(
        bool,
        "SELECT type_exists('int4'::regtype::oid)",
        .{},
    )).?;
    try testing.expect(exists);
    const missing = (try conn.queryOne(
        bool,
        "SELECT type_exists(999999::oid)",
        .{},
    )).?;
    try testing.expect(!missing);
}

fn testTypeName() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const name = (try conn.queryOne(
        []const u8,
        "SELECT type_name('int4'::regtype::oid)",
        .{},
    )).?;
    try testing.expectEqualStrings("int4", name);
    const missing = try conn.queryOne(
        ?[]const u8,
        "SELECT type_name(999999::oid)",
        .{},
    );
    try testing.expect(missing == null);
}

fn testTypeByNameExists() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const exists = (try conn.queryOne(
        bool,
        "SELECT type_by_name_exists('int4', 'pg_catalog'::regnamespace::oid)",
        .{},
    )).?;
    try testing.expect(exists);
    const missing = (try conn.queryOne(
        bool,
        "SELECT type_by_name_exists('no_such_type', 'pg_catalog'::regnamespace::oid)",
        .{},
    )).?;
    try testing.expect(!missing);
}

fn testNameNul() !void {
    _ = try typeByNameExists("int4\x00extra", try pguana.namespaceOid("pg_catalog"));
}

fn testInheritance() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE parent (id int)", .{});
    _ = try conn.exec("CREATE TEMP TABLE child () INHERITS (parent)", .{});
    _ = try conn.exec("CREATE TEMP TABLE grandchild () INHERITS (child)", .{});
    const parent = try pguana.relationOid(.{ .unqualified = "parent" });
    const child = try pguana.relationOid(.{ .unqualified = "child" });
    const children = try pguana.inheritanceChildren(parent, .access_share, .snapshot);
    try testing.expectEqual(1, children.len());
    try testing.expectEqual(child, children.get(0).?);
    _ = try conn.exec("CREATE TEMP TABLE events (id int) PARTITION BY LIST (id)", .{});
    _ = try conn.exec("CREATE TEMP TABLE current_events PARTITION OF events DEFAULT", .{});
    const events = try pguana.relationOid(.{ .unqualified = "events" });
    const current = try pguana.relationOid(.{ .unqualified = "current_events" });
    const partitions = try pguana.inheritanceChildren(events, .access_share, .include_detaching);
    try testing.expectEqual(1, partitions.len());
    try testing.expectEqual(current, partitions.get(0).?);
    const empty = try pguana.inheritanceChildren(current, .none, .snapshot);
    try testing.expect(empty.isEmpty());
}
