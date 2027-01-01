//! catalog: relations, syscache lookups, and catalog scans through pguana.catalog.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .relation_name = pguana.function(relationName, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .relation_tuple_count = pguana.function(relationTupleCount, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .relation_first_column_sum = pguana.function(relationFirstColumnSum, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .type_exists = pguana.function(typeExists, .{
            .args = .{"type_oid"},
            .volatility = .stable,
        }),
        .relation_exists = pguana.function(relationExists, .{
            .args = .{"relid"},
            .volatility = .stable,
        }),
        .type_by_name_exists = pguana.function(typeByNameExists, .{
            .args = .{ "type_name", "namespace_oid" },
            .volatility = .stable,
        }),
    },
    .sql = .{
        pguana.sql(
            "CREATE TABLE catalog_items (value bigint);\n" ++
                "INSERT INTO catalog_items VALUES (1), (2), (3);",
            .{ .name = "catalog_items", .bootstrap = true },
        ),
    },
});

fn relationName(relid: pguana.Oid) ![]const u8 {
    var rel: pguana.catalog.Relation = try .open(relid, .access_share);
    defer rel.close();
    return pguana.allocator.dupe(u8, rel.name());
}

fn relationTupleCount(relid: pguana.Oid) !i64 {
    var rel: pguana.catalog.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.catalog.Scan = try rel.scan();
    defer scan.close();
    var count: i64 = 0;
    while (try scan.next()) |_| count += 1;
    return count;
}

fn relationFirstColumnSum(relid: pguana.Oid) !i64 {
    var rel: pguana.catalog.Relation = try .open(relid, .access_share);
    defer rel.close();
    var scan: pguana.catalog.Scan = try rel.scan();
    defer scan.close();
    var total: i64 = 0;
    while (try scan.next()) |tuple| {
        total += try tuple.get(i64, 0);
    }
    return total;
}

fn typeExists(type_oid: pguana.Oid) !bool {
    if (try pguana.catalog.lookup(.type_oid, .{type_oid})) |tuple| {
        tuple.release();
        return true;
    }
    return false;
}

fn relationExists(relid: pguana.Oid) !bool {
    const opened: ?pguana.catalog.Relation = try .tryOpen(relid, .access_share);
    var rel = opened orelse return false;
    rel.close();
    return true;
}

fn typeByNameExists(type_name: []const u8, namespace_oid: pguana.Oid) !bool {
    if (try pguana.catalog.lookup(.type_name_nsp, .{ type_name, namespace_oid })) |tuple| {
        tuple.release();
        return true;
    }
    return false;
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("opens and closes a relation", testRelationName, .{}),
        pguana.case("scans a catalog relation", testRelationScan, .{}),
        pguana.case("looks up type syscache entries", testTypeExists, .{}),
        pguana.case("opens a relation optionally", testRelationExists, .{}),
        pguana.case("looks up syscache entries by name", testTypeByNameExists, .{}),
    },
});

fn testRelationName() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const name = (try conn.queryOne(
        []const u8,
        "SELECT relation_name('pg_class'::regclass::oid)",
        .{},
    )).?;
    try testing.expectEqualStrings("pg_class", name);
}

fn testRelationScan() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const count = (try conn.queryOne(
        i64,
        "SELECT relation_tuple_count('pg_class'::regclass::oid)",
        .{},
    )).?;
    try testing.expect(count > 0);
    const sum = (try conn.queryOne(
        i64,
        "SELECT relation_first_column_sum('catalog_items'::regclass::oid)",
        .{},
    )).?;
    try testing.expectEqual(@as(i64, 6), sum);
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

fn testRelationExists() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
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
