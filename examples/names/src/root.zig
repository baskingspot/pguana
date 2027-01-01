//! names: resolve schemas, relations and the search path with pguana.namespace.

const testing = @import("std").testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .names_search_path = pguana.function(namesSearchPath, .{ .volatility = .stable }),
        .names_explicit_search_path = pguana.function(namesExplicitSearchPath, .{
            .volatility = .stable,
        }),
        .names_namespace_oid = pguana.function(namesNamespaceOid, .{
            .args = .{"schema"},
            .volatility = .stable,
        }),
        .names_namespace_name = pguana.function(namesNamespaceName, .{
            .args = .{"oid"},
            .volatility = .stable,
        }),
        .names_quote_identifier = pguana.function(namesQuoteIdentifier, .{
            .args = .{"name"},
            .volatility = .stable,
        }),
        .names_quote_relation = pguana.function(namesQuoteRelation, .{
            .args = .{ "schema", "name" },
            .volatility = .stable,
        }),
        .names_relation_oid = pguana.function(namesRelationOid, .{
            .args = .{"name"},
            .volatility = .stable,
        }),
        .names_qualified_relation_oid = pguana.function(namesQualifiedRelationOid, .{
            .args = .{ "schema", "name" },
            .volatility = .stable,
        }),
        .names_range_var_oid = pguana.function(namesRangeVarOid, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
    },
});

const SchemaRow = struct {
    oid: pguana.Oid,
    schema: []const u8,
};

fn searchPathRows(scope: pguana.SearchPathScope) !pguana.Table(SchemaRow) {
    const path = try pguana.searchPath(scope);
    const rows = try pguana.allocator.alloc(SchemaRow, path.oids().len());
    var index: usize = 0;
    var iterator = path.oids().iterator();
    while (iterator.next()) |oid| : (index += 1) {
        rows[index] = .{ .oid = oid, .schema = try pguana.namespaceName(oid) };
    }
    return .fromSlice(rows);
}

fn namesSearchPath() !pguana.Table(SchemaRow) {
    return searchPathRows(.full);
}

fn namesExplicitSearchPath() !pguana.Table(SchemaRow) {
    return searchPathRows(.explicit);
}

fn namesNamespaceOid(schema: []const u8) !?pguana.Oid {
    return pguana.findNamespace(schema);
}

fn namesNamespaceName(oid: pguana.Oid) !?[]const u8 {
    return pguana.findNamespaceName(oid);
}

fn namesQuoteIdentifier(name: []const u8) ![]const u8 {
    return pguana.quoteIdentifier(name);
}

fn namesQuoteRelation(schema: []const u8, name: []const u8) ![]const u8 {
    const target: pguana.QualifiedName = .{ .qualified = .{ .schema = schema, .name = name } };
    return target.quoted();
}

fn namesRelationOid(name: []const u8) !?pguana.Oid {
    const target: pguana.QualifiedName = .{ .unqualified = name };
    return pguana.findRelation(target);
}

fn namesQualifiedRelationOid(schema: []const u8, name: []const u8) !?pguana.Oid {
    const target: pguana.QualifiedName = .{ .qualified = .{ .schema = schema, .name = name } };
    return pguana.findRelation(target);
}

fn firstRangeVar(sql: []const u8) !?pguana.RangeVar {
    const statements = try pguana.parse.raw(sql);
    const raw_stmt = statements.get(0) orelse return null;
    const stmt = raw_stmt.stmt() orelse return null;
    const select = stmt.cast(pguana.SelectStmt) orelse return null;
    var clauses = (try select.fromClause()).iterator();
    const node = clauses.next() orelse return null;
    return node.cast(pguana.RangeVar);
}

fn namesRangeVarOid(sql: []const u8) !?pguana.Oid {
    const range = try firstRangeVar(sql) orelse return null;
    return range.find();
}

fn parsedTypeName(sql: []const u8) !pguana.TypeName {
    const statements = try pguana.parse.raw(sql);
    const raw_stmt = statements.get(0) orelse return error.MissingStatement;
    const stmt = raw_stmt.stmt() orelse return error.MissingStatement;
    const create = stmt.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const element = (try create.tableElements()).get(0) orelse return error.MissingTypeName;
    const column = element.cast(pguana.ColumnDef) orelse return error.ExpectedColumn;
    return column.typeName() orelse return error.MissingTypeName;
}

fn setup() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const statements = [_][]const u8{
        "CREATE SCHEMA names_alpha",
        "CREATE SCHEMA names_beta",
        "CREATE TABLE names_alpha.events (id integer)",
        "CREATE TABLE names_beta.events (id integer)",
        "CREATE TABLE names_alpha.\"Case Sensitive\" (id integer)",
        "CREATE SCHEMA \"Names Case\"",
        "CREATE FUNCTION names_alpha.pick(integer) RETURNS integer " ++
            "LANGUAGE sql IMMUTABLE AS 'SELECT $1'",
        "CREATE FUNCTION names_alpha.pick(text) RETURNS text " ++
            "LANGUAGE sql IMMUTABLE AS 'SELECT $1'",
        "CREATE FUNCTION names_beta.pick(integer) RETURNS integer " ++
            "LANGUAGE sql IMMUTABLE AS 'SELECT $1'",
        "CREATE FUNCTION \"Names Case\".\"Pick Value\"(integer) RETURNS integer " ++
            "LANGUAGE sql IMMUTABLE AS 'SELECT $1'",
        "CREATE DOMAIN \"Names Case\".\"Quoted Type\" AS integer",
    };
    for (statements) |statement| _ = try conn.exec(statement, .{});
}

pub const tests = pguana.tests(.{
    .setup = setup,
    .cases = .{
        pguana.case("search path matches current_schemas", testSearchPath, .{}),
        pguana.case("parses names and resolves text objects", testTextNames, .{}),
        pguana.case("tracks the default text search configuration", testDefaultConfig, .{}),
        pguana.case("rejects malformed identifiers", testBadName, .{
            .expect_error = .{ .sqlstate = .invalid_name },
        }),
        pguana.case("looks up schemas and optional missing names", testNamespaceLookup, .{}),
        pguana.case("maps the pg_temp alias to the temp namespace", testTempNamespace, .{}),
        pguana.case("resolves unqualified and qualified relations", testRelationResolution, .{}),
        pguana.case("views and resolves parsed RangeVar nodes", testRangeVarView, .{}),
        pguana.case(
            "resolves an unqualified RangeVar through search_path",
            testUnqualifiedRangeVar,
            .{},
        ),
        pguana.case("quotes identifiers and qualified names", testQuoting, .{}),
        pguana.case("rejects an unknown namespace name", testMissingNamespaceOid, .{
            .expect_error = .{
                .sqlstate = .invalid_schema_name,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects an unknown namespace OID", testMissingNamespaceName, .{
            .expect_error = .{
                .sqlstate = .invalid_schema_name,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects an unknown relation", testMissingRelation, .{
            .expect_error = .{
                .sqlstate = .undefined_table,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects a missing explicit schema", testMissingSchemaRelation, .{
            .expect_error = .{
                .sqlstate = .invalid_schema_name,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects a NUL byte in a name", testNulName, .{
            .expect_error = .{
                .sqlstate = .invalid_text_representation,
                .message_contains = "NUL",
            },
        }),
        pguana.case("resolves function overloads and schemas", testFunctionResolution, .{}),
        pguana.case("resolves parsed type names and quoted names", testTypeResolution, .{}),
        pguana.case("rejects an unknown function", testMissingFunctionOid, .{
            .expect_error = .{
                .sqlstate = .undefined_function,
                .message_contains = "does not exist",
            },
        }),
        pguana.case("rejects an unknown type", testMissingTypeOid, .{
            .expect_error = .{
                .sqlstate = .undefined_object,
                .message_contains = "does not exist",
            },
        }),
    },
});

fn expectSearchPathMatches(conn: anytype, scope: pguana.SearchPathScope, implicit: bool) !void {
    const actual = try pguana.searchPath(scope);
    var rows = try conn.query(
        "SELECT nspname::text FROM unnest(current_schemas($1)) " ++
            "WITH ORDINALITY AS t(nspname, ord) ORDER BY ord",
        .{implicit},
    );
    var index: usize = 0;
    while (rows.next()) : (index += 1) {
        const expected = try rows.row().get([]const u8, 0);
        const oid = actual.oids().get(index) orelse return error.SearchPathTooShort;
        try testing.expectEqualStrings(expected, try pguana.namespaceName(oid));
    }
    try testing.expectEqual(index, actual.oids().len());
}

fn testSearchPath() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET LOCAL search_path = names_beta, names_alpha, public", .{});
    try expectSearchPathMatches(&conn, .explicit, false);
    try expectSearchPathMatches(&conn, .full, true);

    const alpha = (try pguana.findNamespace("names_alpha")).?;
    const beta = (try pguana.findNamespace("names_beta")).?;
    const explicit = try pguana.searchPath(.explicit);
    try testing.expectEqual(@as(usize, 3), explicit.oids().len());
    try testing.expectEqual(beta.value, explicit.oids().get(0).?.value);
    try testing.expectEqual(alpha.value, explicit.oids().get(1).?.value);
    try testing.expect(!explicit.contains(try pguana.namespaceOid("pg_catalog")));
    const full = try pguana.searchPath(.full);
    try testing.expect(full.contains(try pguana.namespaceOid("pg_catalog")));
    try testing.expect(full.contains(alpha));

    const first = (try conn.queryOne(
        []const u8,
        "SELECT schema FROM names_explicit_search_path() LIMIT 1",
        .{},
    )).?;
    try testing.expectEqualStrings("names_beta", first);
    const has_alpha = (try conn.queryOne(
        bool,
        "SELECT EXISTS (SELECT 1 FROM names_search_path() WHERE schema = 'names_alpha')",
        .{},
    )).?;
    try testing.expect(has_alpha);
}

fn testNamespaceLookup() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const expected = (try conn.queryOne(
        pguana.Oid,
        "SELECT oid FROM pg_namespace WHERE nspname = 'names_alpha'",
        .{},
    )).?;
    const found = (try pguana.findNamespace("names_alpha")).?;
    try testing.expectEqual(expected.value, found.value);
    try testing.expectEqual(expected.value, (try pguana.namespaceOid("names_alpha")).value);
    try testing.expectEqualStrings("names_alpha", (try pguana.findNamespaceName(found)).?);
    try testing.expectEqualStrings("names_alpha", try pguana.namespaceName(found));
    try testing.expect((try pguana.findNamespaceName(.{ .value = 2147483647 })) == null);

    try testing.expect((try pguana.findNamespace("names_missing")) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.guard.isPoisoned());
    try testing.expectError(error.PgError, pguana.findNamespace("names\x00alpha"));
    try testing.expect(pguana.currentError().sqlstate == .invalid_text_representation);
    pguana.clearError();
    try testing.expect(!pguana.guard.isPoisoned());

    const sql_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT names_namespace_oid('names_alpha')",
        .{},
    )).?;
    try testing.expectEqual(expected.value, sql_oid.value);
    const sql_missing = (try conn.queryOne(
        bool,
        "SELECT names_namespace_oid('names_missing') IS NULL",
        .{},
    )).?;
    try testing.expect(sql_missing);
    const sql_name = (try conn.queryOne(
        []const u8,
        "SELECT names_namespace_name($1::oid)",
        .{try pguana.param(.oid, found.value)},
    )).?;
    try testing.expectEqualStrings("names_alpha", sql_name);
}

fn testTempNamespace() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE names_temp (id integer)", .{});
    const expected = (try conn.queryOne(pguana.Oid, "SELECT pg_my_temp_schema()", .{})).?;
    const found = (try pguana.findNamespace("pg_temp")).?;
    try testing.expectEqual(expected.value, found.value);
    try testing.expectEqual(expected.value, (try pguana.namespaceOid("pg_temp")).value);
    const name = (try pguana.findNamespaceName(found)).?;
    try testing.expect(name.len > 0);
}

fn testRelationResolution() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET LOCAL search_path = names_beta, names_alpha, public", .{});
    const beta_events = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_beta.events'::regclass::oid",
        .{},
    )).?;
    const alpha_events = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_alpha.events'::regclass::oid",
        .{},
    )).?;
    const unqualified: pguana.QualifiedName = .{ .unqualified = "events" };
    const qualified: pguana.QualifiedName = .{
        .qualified = .{ .schema = "names_alpha", .name = "events" },
    };
    try testing.expectEqual(beta_events.value, (try pguana.findRelation(unqualified)).?.value);
    try testing.expectEqual(alpha_events.value, (try pguana.findRelation(qualified)).?.value);
    try testing.expectEqual(beta_events.value, (try pguana.relationOid(unqualified)).value);
    try testing.expectEqual(alpha_events.value, (try pguana.relationOid(qualified)).value);
    try testing.expect((try pguana.findRelation(.{ .unqualified = "missing" })) == null);
    try testing.expect((try pguana.findRelation(.{
        .qualified = .{ .schema = "names_missing", .name = "events" },
    })) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.guard.isPoisoned());

    const sql_unqualified = (try conn.queryOne(
        pguana.Oid,
        "SELECT names_relation_oid('events')",
        .{},
    )).?;
    try testing.expectEqual(beta_events.value, sql_unqualified.value);
    const sql_qualified = (try conn.queryOne(
        pguana.Oid,
        "SELECT names_qualified_relation_oid('names_alpha', 'events')",
        .{},
    )).?;
    try testing.expectEqual(alpha_events.value, sql_qualified.value);
    const sql_missing = (try conn.queryOne(
        bool,
        "SELECT names_relation_oid('missing') IS NULL",
        .{},
    )).?;
    try testing.expect(sql_missing);
}

fn testRangeVarView() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const quoted_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_alpha.\"Case Sensitive\"'::regclass::oid",
        .{},
    )).?;
    const range = (try firstRangeVar("SELECT * FROM names_alpha.\"Case Sensitive\"")).?;
    try testing.expect(range.catalogName() == null);
    try testing.expectEqualStrings("names_alpha", range.schemaName().?);
    try testing.expectEqualStrings("Case Sensitive", range.relationName());
    const name = range.qualifiedName().?;
    try testing.expectEqualStrings("names_alpha", name.schemaName().?);
    try testing.expectEqualStrings("Case Sensitive", name.objectName());
    try testing.expectEqual(quoted_oid.value, (try range.find()).?.value);
    try testing.expectEqual(quoted_oid.value, (try range.oid()).value);

    const from_name: pguana.RangeVar = try .fromName(.{
        .qualified = .{ .schema = "names_alpha", .name = "Case Sensitive" },
    });
    try testing.expectEqual(quoted_oid.value, (try from_name.find()).?.value);
    const sql_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT names_range_var_oid($1)",
        .{"SELECT * FROM names_alpha.\"Case Sensitive\""},
    )).?;
    try testing.expectEqual(quoted_oid.value, sql_oid.value);

    const catalog_range = (try firstRangeVar("SELECT * FROM catalog_db.public.pg_class")).?;
    try testing.expectEqualStrings("catalog_db", catalog_range.catalogName().?);
    try testing.expect(catalog_range.qualifiedName() == null);
}

fn testUnqualifiedRangeVar() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET LOCAL search_path = names_beta, names_alpha, public", .{});
    const beta_events = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_beta.events'::regclass::oid",
        .{},
    )).?;
    const range: pguana.RangeVar = try .fromName(.{ .unqualified = "events" });
    try testing.expect(range.schemaName() == null);
    try testing.expectEqualStrings("events", range.relationName());
    try testing.expectEqualStrings("events", range.qualifiedName().?.objectName());
    try testing.expectEqual(beta_events.value, (try range.find()).?.value);
    const sql_unqualified = (try conn.queryOne(
        pguana.Oid,
        "SELECT names_range_var_oid('SELECT * FROM events')",
        .{},
    )).?;
    try testing.expectEqual(beta_events.value, sql_unqualified.value);
}

fn testQuoting() !void {
    try testing.expectEqualStrings("plain", try pguana.quoteIdentifier("plain"));
    try testing.expectEqualStrings("\"MixedCase\"", try pguana.quoteIdentifier("MixedCase"));
    try testing.expectEqualStrings("\"select\"", try pguana.quoteIdentifier("select"));
    try testing.expectEqualStrings("\"has\"\"quote\"", try pguana.quoteIdentifier("has\"quote"));
    const plain: pguana.QualifiedName = .{ .unqualified = "MixedCase" };
    try testing.expectEqualStrings("\"MixedCase\"", try plain.quoted());
    const qualified: pguana.QualifiedName = .{
        .qualified = .{ .schema = "names_alpha", .name = "Case Sensitive" },
    };
    try testing.expectEqualStrings("names_alpha.\"Case Sensitive\"", try qualified.quoted());
    const keyword_schema: pguana.QualifiedName = .{
        .qualified = .{ .schema = "select", .name = "plain" },
    };
    try testing.expectEqualStrings("\"select\".plain", try keyword_schema.quoted());
    try testing.expectError(error.PgError, pguana.quoteIdentifier("bad\x00name"));
    try testing.expect(pguana.currentError().sqlstate == .invalid_text_representation);
    pguana.clearError();
    try testing.expect(!pguana.guard.isPoisoned());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const quoted = (try conn.queryOne(
        []const u8,
        "SELECT names_quote_relation('names_alpha', 'Case Sensitive')",
        .{},
    )).?;
    try testing.expectEqualStrings("names_alpha.\"Case Sensitive\"", quoted);
    const quoted_ident = (try conn.queryOne(
        []const u8,
        "SELECT names_quote_identifier('MixedCase')",
        .{},
    )).?;
    try testing.expectEqualStrings("\"MixedCase\"", quoted_ident);
}

fn testFunctionResolution() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("SET LOCAL search_path = names_beta, names_alpha, public", .{});
    const alpha_int = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_alpha.pick(integer)'::regprocedure::oid",
        .{},
    )).?;
    const alpha_text = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_alpha.pick(text)'::regprocedure::oid",
        .{},
    )).?;
    const beta_int = (try conn.queryOne(
        pguana.Oid,
        "SELECT 'names_beta.pick(integer)'::regprocedure::oid",
        .{},
    )).?;
    const quoted_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT '\"Names Case\".\"Pick Value\"(integer)'::regprocedure::oid",
        .{},
    )).?;
    const unqualified: pguana.QualifiedName = .{ .unqualified = "pick" };
    const alpha: pguana.QualifiedName = .{
        .qualified = .{ .schema = "names_alpha", .name = "pick" },
    };
    const beta: pguana.QualifiedName = .{
        .qualified = .{ .schema = "names_beta", .name = "pick" },
    };
    const quoted: pguana.QualifiedName = .{
        .qualified = .{ .schema = "Names Case", .name = "Pick Value" },
    };
    const found = try pguana.findFunction(unqualified, &.{.int4});
    try testing.expectEqual(beta_int.value, found.?.value);
    try testing.expectEqual(beta_int.value, (try pguana.functionOid(beta, &.{.int4})).value);
    try testing.expectEqual(alpha_int.value, (try pguana.functionOid(alpha, &.{.int4})).value);
    try testing.expectEqual(alpha_text.value, (try pguana.functionOid(alpha, &.{.text})).value);
    try testing.expectEqual(quoted_oid.value, (try pguana.functionOid(quoted, &.{.int4})).value);
    try testing.expect((try pguana.findFunction(alpha, &.{.int8})) == null);
    try testing.expect((try pguana.findFunction(unqualified, &.{})) == null);
    const absent = try pguana.findFunction(
        .{ .unqualified = "names_missing_function" },
        &.{},
    );
    try testing.expect(absent == null);
    try testing.expect((try pguana.findFunction(.{
        .qualified = .{ .schema = "names_missing", .name = "pick" },
    }, &.{.int4})) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.guard.isPoisoned());
    const zero = try pguana.findFunction(.{ .unqualified = "current_database" }, &.{});
    try testing.expect(zero.?.isValid());
}

fn testTypeResolution() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const quoted_oid = (try conn.queryOne(
        pguana.Oid,
        "SELECT '\"Names Case\".\"Quoted Type\"'::regtype::oid",
        .{},
    )).?;
    const quoted = try parsedTypeName(
        "CREATE TABLE names_probe (value \"Names Case\".\"Quoted Type\")",
    );
    try testing.expectEqual(quoted_oid.value, (try quoted.typeOid()).toOid().value);
    const system = try parsedTypeName("CREATE TABLE names_probe (value pg_catalog.int4)");
    try testing.expectEqual(pguana.TypeOid.int4, try system.typeOid());
    const plain = try parsedTypeName("CREATE TABLE names_probe (value text)");
    try testing.expectEqual(pguana.TypeOid.text, (try plain.findTypeOid()).?);
    const missing = try parsedTypeName("CREATE TABLE names_probe (value names_missing_type)");
    try testing.expect((try missing.findTypeOid()) == null);
    try testing.expect(pguana.currentError().sqlstate == null);
    try testing.expect(!pguana.guard.isPoisoned());
}

fn testMissingFunctionOid() !void {
    _ = try pguana.functionOid(.{ .unqualified = "names_missing_function" }, &.{});
}

fn testMissingTypeOid() !void {
    const missing = try parsedTypeName("CREATE TABLE names_probe (value names_missing_type)");
    _ = try missing.typeOid();
}

fn testMissingNamespaceOid() !void {
    _ = try pguana.namespaceOid("names_missing");
}

fn testMissingNamespaceName() !void {
    _ = try pguana.namespaceName(.{ .value = 2147483647 });
}

fn testMissingRelation() !void {
    _ = try pguana.relationOid(.{ .unqualified = "missing" });
}

fn testMissingSchemaRelation() !void {
    _ = try pguana.relationOid(.{
        .qualified = .{ .schema = "names_missing", .name = "events" },
    });
}

fn testNulName() !void {
    _ = try pguana.findNamespace("names\x00alpha");
}

fn testBadName() !void {
    _ = try pguana.NameParts.parse("app..label");
}

fn testTextNames() !void {
    const parsed: pguana.NameParts = try .parse("App.\"With.Dot\"");
    const quoted = parsed.qualifiedName().?;
    try testing.expectEqualStrings("app", quoted.schemaName().?);
    try testing.expectEqualStrings("With.Dot", quoted.objectName());
    const catalog: pguana.NameParts = try .parse("db.app.label");
    try testing.expect(catalog.qualifiedName() == null);
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const simple = (try pguana.NameParts.parse("pg_catalog.simple")).qualifiedName().?;
    const collation = (try pguana.NameParts.parse("\"C\"")).qualifiedName().?;
    const config_oid = try conn.queryOne(pguana.Oid, "SELECT 'simple'::regconfig::oid", .{});
    const dict_oid = try conn.queryOne(pguana.Oid, "SELECT 'simple'::regdictionary::oid", .{});
    const coll_oid = try conn.queryOne(pguana.Oid, "SELECT '\"C\"'::regcollation::oid", .{});
    try testing.expectEqual(config_oid.?, (try pguana.findTextSearchConfig(simple)).?);
    try testing.expectEqual(dict_oid.?, (try pguana.findTextSearchDictionary(simple)).?);
    try testing.expectEqual(coll_oid.?, (try pguana.findCollation(collation)).?);
    const absent: pguana.QualifiedName = .{ .unqualified = "pguana_missing_name" };
    try testing.expect(try pguana.findTextSearchConfig(absent) == null);
    try testing.expect(try pguana.findTextSearchDictionary(absent) == null);
    try testing.expect(try pguana.findCollation(absent) == null);
}

fn testDefaultConfig() !void {
    const original = (try pguana.currentTextSearchConfig()).?;
    var scope: pguana.GucScope = .init();
    defer scope.end();
    var conn = try pguana.spi.connect();
    defer conn.finish();
    for ([_][]const u8{ "pg_catalog.simple", "pg_catalog.english" }) |name| {
        try scope.set([]const u8, "default_text_search_config", name);
        const expected = try conn.queryOne(pguana.Oid, "SELECT get_current_ts_config()::oid", .{});
        try testing.expectEqual(expected.?, (try pguana.currentTextSearchConfig()).?);
        const parsed: pguana.NameParts = try .parse(name);
        const resolved = try pguana.findTextSearchConfig(parsed.qualifiedName().?);
        try testing.expectEqual(expected.?, resolved.?);
    }
    scope.end();
    try testing.expectEqual(original, (try pguana.currentTextSearchConfig()).?);
}
