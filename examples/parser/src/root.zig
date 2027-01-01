//! parser: inspect raw PostgreSQL parse trees through pguana.parse.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .parse_ok = pguana.function(parseOk, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .has_where_clause = pguana.function(hasWhereClause, .{
            .args = .{ "sql", "operation" },
            .volatility = .stable,
        }),
        .copy_option = pguana.function(copyOption, .{
            .args = .{ "sql", "name" },
            .volatility = .stable,
        }),
        .copy_flag = pguana.function(copyFlag, .{
            .args = .{ "sql", "name" },
            .volatility = .stable,
        }),
        .function_option = pguana.function(functionOption, .{
            .args = .{ "sql", "name" },
            .volatility = .stable,
        }),
        .function_flag = pguana.function(functionFlag, .{
            .args = .{ "sql", "name" },
            .volatility = .stable,
        }),
        .function_support = pguana.function(functionSupport, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .ddl_event = pguana.function(ddlEvent, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
    },
});

const Operation = enum { update, delete };

fn parseOperation(text: []const u8) ?Operation {
    const trimmed = std.mem.trim(u8, text, " \t\r\n\x0b\x0c");
    if (std.ascii.eqlIgnoreCase(trimmed, "update")) return .update;
    if (std.ascii.eqlIgnoreCase(trimmed, "delete")) return .delete;
    return null;
}

fn parseOk(sql: []const u8) !bool {
    _ = pguana.parse.raw(sql) catch |e| {
        if (pguana.consumeError(e, .syntax_error)) return false;
        return e;
    };
    return true;
}

fn hasWhereClause(sql: []const u8, operation_text: []const u8) !bool {
    const operation = parseOperation(operation_text) orelse return false;
    const statements = pguana.parse.raw(sql) catch |e| {
        if (pguana.consumeError(e, .syntax_error)) return false;
        return e;
    };
    var saw = false;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        if (operation == .update) {
            const update = stmt.cast(pguana.UpdateStmt) orelse continue;
            saw = true;
            if (!update.hasWhereClause()) return false;
        } else {
            const delete = stmt.cast(pguana.DeleteStmt) orelse continue;
            saw = true;
            if (!delete.hasWhereClause()) return false;
        }
    }
    return saw;
}

fn copyOptions(sql: []const u8) !?pguana.StatementOptions {
    const statements = try pguana.parse.raw(sql);
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        if (stmt.cast(pguana.CopyStmt)) |copy| {
            const value = try copy.options();
            return value;
        }
    }
    return null;
}

fn copyOption(sql: []const u8, name: []const u8) !?[]const u8 {
    const options = try copyOptions(sql) orelse return null;
    const option = try options.find(name) orelse return null;
    const value = try option.string();
    return value;
}

fn copyFlag(sql: []const u8, name: []const u8) !?bool {
    const options = try copyOptions(sql) orelse return null;
    const option = try options.find(name) orelse return null;
    const value = try option.boolean();
    return value;
}

fn functionOptions(sql: []const u8) !?pguana.StatementOptions {
    const statements = try pguana.parse.raw(sql);
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        if (stmt.cast(pguana.CreateFunctionStmt)) |create| {
            const options = try create.options();
            return options;
        }
        if (stmt.cast(pguana.AlterFunctionStmt)) |alter| {
            const options = try alter.actions();
            return options;
        }
    }
    return null;
}

fn functionOption(sql: []const u8, name: []const u8) !?[]const u8 {
    const options = try functionOptions(sql) orelse return null;
    const option = try options.find(name) orelse return null;
    const value = try option.string();
    return value;
}

fn functionFlag(sql: []const u8, name: []const u8) !?bool {
    const options = try functionOptions(sql) orelse return null;
    const option = try options.find(name) orelse return null;
    const value = try option.boolean();
    return value;
}

fn qualifiedText(name: pguana.NameParts) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var iterator = name.iterator();
    while (iterator.next()) |part| {
        if (out.items.len > 0) try out.append(pguana.allocator, '.');
        try out.appendSlice(pguana.allocator, part);
    }
    return out.toOwnedSlice(pguana.allocator);
}

fn functionSupport(sql: []const u8) !?[]const u8 {
    const options = try functionOptions(sql) orelse return null;
    const option = try options.find("support") orelse return null;
    const name = try option.qualifiedName();
    const value = try qualifiedText(name);
    return value;
}

const DdlEvent = struct {
    statement: []const u8,
    extension: ?[]const u8 = null,
    action: ?[]const u8 = null,
    object_type: ?[]const u8 = null,
    target: ?[]const u8 = null,
    owner: ?[]const u8 = null,
    schema: ?[]const u8 = null,
    version: ?[]const u8 = null,
    if_not_exists: ?bool = null,
    missing_ok: ?bool = null,
};

fn ddlEvent(sql: []const u8) !pguana.Table(DdlEvent) {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return .fromSlice(&.{});
    const stmt = raw.stmt() orelse return .fromSlice(&.{});
    const row = try describeDdlEvent(stmt) orelse return .fromSlice(&.{});
    return .fromSlice(&.{row});
}

fn describeDdlEvent(stmt: pguana.Node) !?DdlEvent {
    if (stmt.cast(pguana.CreateExtensionStmt)) |create| {
        const options = try create.options();
        return .{
            .statement = "create_extension",
            .extension = try create.extensionName(),
            .schema = try optionString(options, "schema"),
            .version = try optionString(options, "new_version"),
            .if_not_exists = create.ifNotExists(),
        };
    }
    if (stmt.cast(pguana.AlterExtensionStmt)) |alter| {
        const options = try alter.options();
        return .{
            .statement = "alter_extension",
            .extension = try alter.extensionName(),
            .version = try optionString(options, "new_version"),
        };
    }
    if (stmt.cast(pguana.AlterExtensionContentsStmt)) |contents| {
        const object = try contents.object();
        return .{
            .statement = "alter_extension_contents",
            .extension = try contents.extensionName(),
            .action = @tagName(contents.action()),
            .object_type = @tagName(object.kind),
            .target = try objectText(object),
        };
    }
    if (stmt.cast(pguana.AlterOwnerStmt)) |owner| {
        const object = try owner.object();
        return .{
            .statement = "alter_owner",
            .object_type = @tagName(object.kind),
            .target = try objectText(object),
            .owner = try roleSpecText(try owner.newOwner()),
        };
    }
    if (stmt.cast(pguana.AlterObjectSchemaStmt)) |schema| {
        const object = try schema.object();
        return .{
            .statement = "alter_set_schema",
            .object_type = @tagName(object.kind),
            .target = try objectText(object),
            .schema = try schema.newSchema(),
            .missing_ok = schema.missingOk(),
        };
    }
    return null;
}

fn optionString(options: pguana.StatementOptions, name: []const u8) !?[]const u8 {
    const option = try options.find(name) orelse return null;
    const value = try option.string();
    return value;
}

fn objectText(object: pguana.ObjectRef) ![]const u8 {
    return switch (object.target) {
        .relation => |relation| relationText(relation),
        .name => |name| qualifiedText(name),
        .access_method => |value| pguana.allocator.print(
            "{s} USING {s}",
            .{ try qualifiedText(value.name), value.method },
        ),
        .type_name => |value| typeNameText(value),
        .routine => |value| routineText(value),
        .cast => |value| pguana.allocator.print(
            "CAST({s} AS {s})",
            .{ try typeNameText(value.source), try typeNameText(value.target) },
        ),
        .transform => |value| pguana.allocator.print(
            "FOR {s} LANGUAGE {s}",
            .{ try typeNameText(value.type_name), value.language },
        ),
        .large_object => |value| pguana.allocator.print("{d}", .{value.value}),
    };
}

fn typeNameText(value: pguana.TypeName) ![]const u8 {
    return qualifiedText(try value.qualifiedName());
}

fn routineText(routine: pguana.ObjectWithArgs) ![]const u8 {
    const name = try qualifiedText(try routine.name());
    if (routine.argumentsUnspecified()) return name;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(pguana.allocator, name);
    try out.append(pguana.allocator, '(');
    const arguments = try routine.arguments();
    var index: usize = 0;
    while (index < arguments.len()) : (index += 1) {
        if (index > 0) try out.appendSlice(pguana.allocator, ", ");
        if (arguments.get(index)) |argument| {
            try out.appendSlice(pguana.allocator, try typeNameText(argument));
        } else {
            try out.appendSlice(pguana.allocator, "NONE");
        }
    }
    try out.append(pguana.allocator, ')');
    return out.toOwnedSlice(pguana.allocator);
}

fn relationText(relation: pguana.RangeVar) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (relation.catalogName()) |catalog| {
        try out.appendSlice(pguana.allocator, catalog);
        try out.append(pguana.allocator, '.');
    }
    if (relation.schemaName()) |schema| {
        try out.appendSlice(pguana.allocator, schema);
        try out.append(pguana.allocator, '.');
    }
    try out.appendSlice(pguana.allocator, relation.relationName());
    return out.toOwnedSlice(pguana.allocator);
}

fn roleSpecText(role: pguana.RoleSpec) ![]const u8 {
    return switch (role.kind()) {
        .name => role.name() orelse return error.MissingRoleName,
        .current_role => "CURRENT_ROLE",
        .current_user => "CURRENT_USER",
        .session_user => "SESSION_USER",
        .public => "PUBLIC",
        else => return error.UnknownRoleSpec,
    };
}

fn eventRow(sql: []const u8) !?DdlEvent {
    var events = try ddlEvent(sql);
    return events.next();
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("resolves COPY WHERE against its target", testCopyWhere, .{}),
        pguana.case("parses valid SQL", testParseValid, .{}),
        pguana.case("inspects COPY and EXPLAIN without execution", testUtility, .{}),
        pguana.case("resolves EXECUTE arguments without evaluation", testExecute, .{}),
        pguana.case("reports an unresolved EXECUTE argument", testUnresolved, .{
            .expect_error = .{ .sqlstate = .undefined_function },
        }),
        pguana.case("recovers a parse error without poisoning", testParseError, .{}),
        pguana.case("rejects embedded NUL bytes", testNul, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "NUL",
            },
        }),
        pguana.case("checks UPDATE and DELETE WHERE clauses", testWhereClause, .{}),
        pguana.case("inspects COPY options", testCopyOptions, .{}),
        pguana.case("inspects CREATE and ALTER FUNCTION options", testFunctionOptions, .{}),
        pguana.case("reads type names, actions and namespaces", testDefElemSemantics, .{}),
        pguana.case("inspects CREATE and ALTER EXTENSION", testExtensionStatements, .{}),
        pguana.case("inspects ALTER EXTENSION ADD and DROP", testExtensionContents, .{}),
        pguana.case("inspects ALTER OWNER targets and roles", testAlterOwner, .{}),
        pguana.case("inspects ALTER SET SCHEMA targets", testAlterObjectSchema, .{}),
        pguana.case("returns DDL events through SQL", testDdlEventSql, .{}),
        pguana.case("recovers an option type error", testOptionErrorRecovered, .{}),
        pguana.case("rejects a COPY option without a parameter", testCopyMissingParameter, .{
            .expect_error = .{
                .sqlstate = .syntax_error,
                .message_contains = "format requires a parameter",
            },
        }),
        pguana.case("rejects a non-boolean COPY option", testCopyBadBoolean, .{
            .expect_error = .{
                .sqlstate = .syntax_error,
                .message_contains = "header requires a Boolean value",
            },
        }),
        pguana.case("rejects a non-type-name option argument", testBadTypeName, .{
            .expect_error = .{
                .sqlstate = .syntax_error,
                .message_contains = "argument of basetype must be a type name",
            },
        }),
        pguana.case("rejects a non-name option argument", testBadQualifiedName, .{
            .expect_error = .{
                .sqlstate = .syntax_error,
                .message_contains = "argument of sfunc must be a name",
            },
        }),
    },
});

fn statement(sql: []const u8) !pguana.Node {
    const parsed = try pguana.parse.raw(sql);
    const raw = parsed.get(0) orelse return error.MissingStatement;
    return raw.stmt() orelse error.MissingStatement;
}

fn testUtility() !void {
    const input = try statement("COPY items FROM STDIN WHERE id > 1");
    const copy = input.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    try testing.expect(copy.isFrom());
    try testing.expect(copy.endpoint() == .client);
    try testing.expect(copy.whereClause() != null);
    const output = try statement("COPY items TO '/tmp/items.csv'");
    const destination = output.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    try testing.expect(!destination.isFrom());
    try testing.expectEqualStrings("/tmp/items.csv", destination.endpoint().file);
    const plan = try statement("EXPLAIN SELECT 1");
    try testing.expect(plan.innerStatement().?.is(pguana.SelectStmt));
}

const Count = struct {
    calls: usize = 0,

    pub fn visit(self: *Count, node: pguana.Node) pguana.Error!pguana.Visit {
        if (node.functionId() != null) self.calls += 1;
        return .descend;
    }
};

fn testCopyWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE samples (label text)", .{});
    const node = try statement("COPY samples FROM STDIN WHERE lower(label) = 'x'");
    const copy = node.cast(pguana.CopyStmt).?;
    for (0..2) |_| {
        const where = (try copy.resolveWhere()).?;
        try testing.expect(try where.typeOid() == .bool);
        var count: Count = .{};
        try testing.expect(!try where.walk(&count));
        try testing.expectEqual(2, count.calls);
    }
    const plain = try statement("COPY missing FROM STDIN");
    try testing.expect(try plain.cast(pguana.CopyStmt).?.resolveWhere() == null);
    const InvalidColumn = struct {
        const Self = @This();
        stmt: pguana.CopyStmt,

        pub fn call(self: Self) pguana.Error!void {
            _ = try self.stmt.resolveWhere();
        }
    };
    const bad = try statement("COPY samples FROM STDIN WHERE unknown_label IS NULL");
    pguana.subtransaction(InvalidColumn{ .stmt = bad.cast(pguana.CopyStmt).? }) catch |e| {
        if (!pguana.consumeError(e, .undefined_column)) return e;
        try testing.expect(try copy.resolveWhere() != null);
        return;
    };
    return error.ExpectedMissingColumn;
}

fn testExecute() !void {
    const node = try statement("EXECUTE demo(lower(upper('a')), 1 / 0)");
    const stmt = node.cast(pguana.ExecuteStmt) orelse return error.ExpectedExecute;
    try testing.expectEqualStrings("demo", stmt.name());
    try testing.expectEqual(2, (try stmt.parameters()).len());
    const expr = (try stmt.resolve(0)).?;
    var count: Count = .{};
    try testing.expect(!try expr.walk(&count));
    try testing.expectEqual(2, count.calls);
    try testing.expect(try expr.typeOid() == .text);
    try testing.expect(try (try stmt.resolve(1)).?.typeOid() == .int4);
    try testing.expect(try stmt.resolve(2) == null);
    try testing.expect(try (try stmt.resolve(0)).?.typeOid() == .text);
}

fn testUnresolved() !void {
    const node = try statement("EXECUTE demo(pguana_missing_fn(1))");
    const stmt = node.cast(pguana.ExecuteStmt) orelse return error.ExpectedExecute;
    _ = try stmt.resolve(0);
}

fn testCopyOptions() !void {
    const input = "COPY items FROM STDIN (FORMAT 'csv', HEADER, DELIMITER ';', " ++
        "QUOTE '\"', FORCE_QUOTE *, FORCE_NOT_NULL ('a', 'b'), REJECT_LIMIT 10)";
    try testing.expectEqualStrings("csv", (try copyOption(input, "format")).?);
    try testing.expectEqualStrings(";", (try copyOption(input, "delimiter")).?);
    try testing.expectEqualStrings("\"", (try copyOption(input, "quote")).?);
    try testing.expectEqualStrings("*", (try copyOption(input, "force_quote")).?);
    try testing.expectEqualStrings("a.b", (try copyOption(input, "force_not_null")).?);
    try testing.expectEqualStrings("10", (try copyOption(input, "reject_limit")).?);
    try testing.expectEqualStrings(
        "1.5",
        (try copyOption("COPY items FROM STDIN (REJECT_LIMIT 1.5)", "reject_limit")).?,
    );
    try testing.expectEqual(true, try copyFlag(input, "header"));
    try testing.expectEqual(false, try copyFlag("COPY items FROM STDIN (HEADER false)", "header"));
    try testing.expectEqual(true, try copyFlag("COPY items FROM STDIN (HEADER 1)", "header"));
    try testing.expectEqual(false, try copyFlag("COPY items FROM STDIN (HEADER 0)", "header"));
    try testing.expectEqual(false, try copyFlag("COPY items FROM STDIN (HEADER 'OFF')", "header"));
    try testing.expectEqualStrings(
        "csv",
        (try copyOption("COPY items FROM STDIN WITH CSV HEADER", "format")).?,
    );
    try testing.expectEqual(
        true,
        try copyFlag("COPY items FROM STDIN WITH CSV HEADER", "header"),
    );
    try testing.expect((try copyOption("COPY items FROM STDIN", "format")) == null);
    try testing.expect((try copyFlag("COPY items FROM STDIN", "header")) == null);
    try testing.expect((try copyOption("SELECT 1", "format")) == null);
    const plain = try statement("COPY items FROM STDIN");
    const plain_copy = plain.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    const plain_options = try plain_copy.options();
    try testing.expect(plain_options.isEmpty());
    try testing.expectEqual(@as(usize, 0), plain_options.len());
    const duplicate = try statement("COPY items FROM STDIN (FORMAT 'csv', FORMAT 'binary')");
    const copy = duplicate.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    const options = try copy.options();
    try testing.expectEqual(@as(usize, 2), options.len());
    try testing.expectEqualStrings("csv", try (try options.find("format")).?.string());
}

fn testFunctionOptions() !void {
    const create = "CREATE FUNCTION demo(n integer) RETURNS integer LANGUAGE c " ++
        "IMMUTABLE STRICT SECURITY DEFINER PARALLEL SAFE SUPPORT pg_catalog.demo_support " ++
        "AS 'demo', 'demo'";
    try testing.expectEqualStrings("c", (try functionOption(create, "language")).?);
    try testing.expectEqualStrings("immutable", (try functionOption(create, "volatility")).?);
    try testing.expectEqualStrings("safe", (try functionOption(create, "parallel")).?);
    try testing.expectEqualStrings("pg_catalog.demo_support", (try functionSupport(create)).?);
    try testing.expectEqual(true, try functionFlag(create, "strict"));
    try testing.expectEqual(true, try functionFlag(create, "security"));
    try testing.expect((try functionFlag(create, "leakproof")) == null);
    try testing.expect((try functionFlag(create, "window")) == null);
    try testing.expectEqualStrings("true", (try functionOption(create, "strict")).?);
    const alter = "ALTER FUNCTION demo(integer) IMMUTABLE STRICT COST 100 PARALLEL " ++
        "RESTRICTED SUPPORT demo_support";
    try testing.expectEqualStrings("immutable", (try functionOption(alter, "volatility")).?);
    try testing.expectEqualStrings("restricted", (try functionOption(alter, "parallel")).?);
    try testing.expectEqualStrings("100", (try functionOption(alter, "cost")).?);
    try testing.expectEqualStrings("demo_support", (try functionSupport(alter)).?);
    try testing.expectEqual(true, try functionFlag(alter, "strict"));
    const called = "ALTER FUNCTION demo(integer) CALLED ON NULL INPUT NOT LEAKPROOF";
    try testing.expectEqual(false, try functionFlag(called, "strict"));
    try testing.expectEqual(false, try functionFlag(called, "leakproof"));
    try testing.expectEqual(
        false,
        try functionFlag("CREATE FUNCTION demo() RETURNS integer LANGUAGE c " ++
            "CALLED ON NULL INPUT NOT LEAKPROOF AS 'x'", "strict"),
    );
    try testing.expectEqual(
        false,
        try functionFlag("CREATE FUNCTION demo() RETURNS integer LANGUAGE c " ++
            "SECURITY INVOKER AS 'x'", "security"),
    );
    const window = "CREATE FUNCTION demo() RETURNS integer LANGUAGE c WINDOW AS 'x'";
    try testing.expectEqual(true, try functionFlag(window, "window"));
    try testing.expect((try functionOption("SELECT 1", "language")) == null);
    try testing.expect((try functionSupport("CREATE FUNCTION demo() RETURNS integer")) == null);
}

fn testDefElemSemantics() !void {
    const aggregate = try statement(
        "CREATE AGGREGATE demo (BASETYPE = int4, STYPE = 'bigint', " ++
            "SFUNC = pg_catalog.demo_sfunc, FINALFUNC = 'demo_final')",
    );
    const define = aggregate.cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    const options = try define.definition();
    try testing.expectEqual(@as(usize, 4), options.len());
    const base = (try options.find("basetype")).?;
    try testing.expectEqualStrings("basetype", try base.name());
    try testing.expect(base.namespace() == null);
    try testing.expect(base.action() == null);
    try testing.expect(base.location() >= 0);
    try testing.expectEqualStrings("int4", try base.string());
    const base_name = try (try base.typeName()).qualifiedName();
    try testing.expectEqualStrings("int4", try qualifiedText(base_name));
    const stype = (try options.find("stype")).?;
    const stype_name = try (try stype.typeName()).qualifiedName();
    try testing.expectEqualStrings("bigint", try qualifiedText(stype_name));
    const sfunc = (try options.find("sfunc")).?;
    const sfunc_name = try sfunc.qualifiedName();
    try testing.expectEqual(@as(usize, 2), sfunc_name.len());
    try testing.expect(!sfunc_name.isEmpty());
    try testing.expectEqualStrings("pg_catalog", sfunc_name.get(0).?);
    try testing.expectEqualStrings("demo_sfunc", sfunc_name.get(1).?);
    try testing.expect(sfunc_name.get(2) == null);
    try testing.expectEqualStrings("pg_catalog.demo_sfunc", try qualifiedText(sfunc_name));
    const finalfunc = (try options.find("finalfunc")).?;
    try testing.expectEqualStrings("demo_final", try qualifiedText(try finalfunc.qualifiedName()));
    const server = (try statement(
        "ALTER SERVER demo OPTIONS (SET host 'db', ADD port '5432', DROP user)",
    )).cast(pguana.AlterForeignServerStmt) orelse return error.ExpectedAlterServer;
    const server_options = try server.options();
    try testing.expectEqual(@as(usize, 3), server_options.len());
    var option_count: usize = 0;
    var option_iterator = server_options.iterator();
    while (option_iterator.next()) |_| option_count += 1;
    try testing.expectEqual(@as(usize, 3), option_count);
    const host = server_options.get(0).?;
    try testing.expectEqualStrings("host", try host.name());
    try testing.expect(host.action() == .set);
    try testing.expectEqualStrings("db", try host.string());
    const port = (try server_options.find("port")).?;
    try testing.expect(port.action() == .add);
    try testing.expectEqualStrings("5432", try port.string());
    const user = (try server_options.find("user")).?;
    try testing.expect(user.action() == .drop);
    try testing.expectEqualStrings("user", try user.name());
    const create = (try statement(
        "CREATE TABLE demo (id integer) WITH (fillfactor = 90, " ++
            "toast.autovacuum_enabled = false)",
    )).cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const table_options = try create.options();
    try testing.expectEqual(@as(usize, 2), table_options.len());
    const fillfactor = (try table_options.find("fillfactor")).?;
    try testing.expect(fillfactor.namespace() == null);
    try testing.expectEqualStrings("90", try fillfactor.string());
    const toast = table_options.get(1).?;
    try testing.expectEqualStrings("toast", toast.namespace().?);
    try testing.expectEqualStrings("autovacuum_enabled", try toast.name());
    try testing.expect(!try toast.boolean());
}

fn expectNameParts(name: pguana.NameParts, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, name.len());
    for (expected, 0..) |part, index| {
        try testing.expectEqualStrings(part, name.get(index).?);
    }
    try testing.expect(name.get(expected.len) == null);
}

fn expectTypeName(value: pguana.TypeName, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, try typeNameText(value));
}

fn expectRelation(object: pguana.ObjectRef, schema: []const u8, name: []const u8) !void {
    const relation = switch (object.target) {
        .relation => |value| value,
        else => return error.ExpectedRelation,
    };
    try testing.expectEqualStrings(schema, relation.schemaName().?);
    try testing.expectEqualStrings(name, relation.relationName());
}

fn testExtensionStatements() !void {
    const create = (try statement(
        "CREATE EXTENSION IF NOT EXISTS demo WITH SCHEMA public VERSION '1.2' CASCADE",
    )).cast(pguana.CreateExtensionStmt) orelse return error.ExpectedCreateExtension;
    try testing.expectEqualStrings("demo", try create.extensionName());
    try testing.expect(create.ifNotExists());
    const options = try create.options();
    try testing.expectEqual(@as(usize, 3), options.len());
    try testing.expectEqualStrings("public", try (try options.find("schema")).?.string());
    try testing.expectEqualStrings("1.2", try (try options.find("new_version")).?.string());
    try testing.expect(try (try options.find("cascade")).?.boolean());

    const plain = (try statement("CREATE EXTENSION demo")).cast(pguana.CreateExtensionStmt) orelse
        return error.ExpectedCreateExtension;
    try testing.expect(!plain.ifNotExists());
    try testing.expect((try plain.options()).isEmpty());

    const alter = (try statement("ALTER EXTENSION demo UPDATE TO '2.0'"))
        .cast(pguana.AlterExtensionStmt) orelse return error.ExpectedAlterExtension;
    try testing.expectEqualStrings("demo", try alter.extensionName());
    const update = try alter.options();
    try testing.expectEqualStrings("2.0", try (try update.find("new_version")).?.string());

    const row = (try eventRow(
        "CREATE EXTENSION IF NOT EXISTS demo WITH SCHEMA public VERSION '1.2'",
    )).?;
    try testing.expectEqualStrings("create_extension", row.statement);
    try testing.expectEqualStrings("demo", row.extension.?);
    try testing.expectEqualStrings("public", row.schema.?);
    try testing.expectEqualStrings("1.2", row.version.?);
    try testing.expect(row.if_not_exists.?);
    const update_row = (try eventRow("ALTER EXTENSION demo UPDATE TO '2.0'")).?;
    try testing.expectEqualStrings("alter_extension", update_row.statement);
    try testing.expectEqualStrings("2.0", update_row.version.?);
    try testing.expect((try eventRow("SELECT 1")) == null);
}

fn testExtensionContents() !void {
    const add = (try statement("ALTER EXTENSION demo ADD TABLE public.events"))
        .cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    try testing.expectEqualStrings("demo", try add.extensionName());
    try testing.expect(add.action() == .add);
    try testing.expect(add.objectType() == .table);
    const table = try add.object();
    try testing.expect(table.kind == .table);
    try expectNameParts(table.target.name, &.{ "public", "events" });

    const drop = (try statement(
        "ALTER EXTENSION demo DROP FUNCTION public.demo_fn(int4, text)",
    )).cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    try testing.expect(drop.action() == .drop);
    try testing.expect(drop.objectType() == .function);
    const function = try drop.object();
    try testing.expect(function.kind == .function);
    try expectNameParts(try function.target.routine.name(), &.{ "public", "demo_fn" });
    const arguments = try function.target.routine.arguments();
    try testing.expectEqual(@as(usize, 2), arguments.len());
    try expectTypeName(arguments.get(0).?, "int4");
    try expectTypeName(arguments.get(1).?, "text");
    try testing.expect(!function.target.routine.argumentsUnspecified());

    const operator = (try statement("ALTER EXTENSION demo ADD OPERATOR && (int4, NONE)"))
        .cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const call = try operator.object();
    try testing.expect(call.kind == .operator);
    try expectNameParts(try call.target.routine.name(), &.{"&&"});
    const operands = try call.target.routine.arguments();
    try testing.expectEqual(@as(usize, 2), operands.len());
    try expectTypeName(operands.get(0).?, "int4");
    try testing.expect(operands.get(1) == null);

    const type_stmt = (try statement("ALTER EXTENSION demo ADD TYPE public.mood"))
        .cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const type_ref = try type_stmt.object();
    try testing.expect(type_ref.kind == .type);
    try expectTypeName(type_ref.target.type_name, "public.mood");

    const cast = (try statement("ALTER EXTENSION demo ADD CAST (int4 AS text)"))
        .cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const cast_ref = try cast.object();
    try testing.expect(cast_ref.kind == .cast);
    try expectTypeName(cast_ref.target.cast.source, "int4");
    try expectTypeName(cast_ref.target.cast.target, "text");

    const transform = (try statement(
        "ALTER EXTENSION demo ADD TRANSFORM FOR public.mood LANGUAGE plpgsql",
    )).cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const transform_ref = try transform.object();
    try testing.expect(transform_ref.kind == .transform);
    try expectTypeName(transform_ref.target.transform.type_name, "public.mood");
    try testing.expectEqualStrings("plpgsql", transform_ref.target.transform.language);

    const opclass = (try statement(
        "ALTER EXTENSION demo ADD OPERATOR CLASS public.demo_ops USING btree",
    )).cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const opclass_ref = try opclass.object();
    try testing.expect(opclass_ref.kind == .opclass);
    try testing.expectEqualStrings("btree", opclass_ref.target.access_method.method);
    try expectNameParts(opclass_ref.target.access_method.name, &.{ "public", "demo_ops" });

    const opfamily = (try statement(
        "ALTER EXTENSION demo DROP OPERATOR FAMILY demo_family USING hash",
    )).cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const opfamily_ref = try opfamily.object();
    try testing.expect(opfamily_ref.kind == .opfamily);
    try testing.expectEqualStrings("hash", opfamily_ref.target.access_method.method);
    try expectNameParts(opfamily_ref.target.access_method.name, &.{"demo_family"});

    const schema = (try statement("ALTER EXTENSION demo ADD SCHEMA demo_schema"))
        .cast(pguana.AlterExtensionContentsStmt) orelse return error.ExpectedExtensionContents;
    const schema_ref = try schema.object();
    try testing.expect(schema_ref.kind == .schema);
    try expectNameParts(schema_ref.target.name, &.{"demo_schema"});

    const row = (try eventRow("ALTER EXTENSION demo ADD TABLE public.events")).?;
    try testing.expectEqualStrings("alter_extension_contents", row.statement);
    try testing.expectEqualStrings("add", row.action.?);
    try testing.expectEqualStrings("table", row.object_type.?);
    try testing.expectEqualStrings("public.events", row.target.?);
}

fn testAlterOwner() !void {
    const function = (try statement("ALTER FUNCTION public.demo_fn(int4) OWNER TO CURRENT_USER"))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    try testing.expect(function.objectType() == .function);
    const function_ref = try function.object();
    try testing.expect(function_ref.kind == .function);
    try expectNameParts(try function_ref.target.routine.name(), &.{ "public", "demo_fn" });
    try expectTypeName((try function_ref.target.routine.arguments()).get(0).?, "int4");
    const current = try function.newOwner();
    try testing.expect(current.kind() == .current_user);
    try testing.expect(current.name() == null);
    try testing.expect(current.location() >= 0);

    const schema = (try statement("ALTER SCHEMA demo OWNER TO \"Alice\""))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    const schema_ref = try schema.object();
    try testing.expect(schema_ref.kind == .schema);
    try expectNameParts(schema_ref.target.name, &.{"demo"});
    const alice = try schema.newOwner();
    try testing.expect(alice.kind() == .name);
    try testing.expectEqualStrings("Alice", alice.name().?);

    const type_stmt = (try statement("ALTER TYPE public.mood OWNER TO CURRENT_ROLE"))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    const type_ref = try type_stmt.object();
    try testing.expect(type_ref.kind == .type);
    try expectNameParts(type_ref.target.name, &.{ "public", "mood" });
    try testing.expect((try type_stmt.newOwner()).kind() == .current_role);

    const opclass = (try statement(
        "ALTER OPERATOR CLASS public.demo_ops USING btree OWNER TO SESSION_USER",
    )).cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    const opclass_ref = try opclass.object();
    try testing.expect(opclass_ref.kind == .opclass);
    try testing.expectEqualStrings("btree", opclass_ref.target.access_method.method);
    try expectNameParts(opclass_ref.target.access_method.name, &.{ "public", "demo_ops" });
    try testing.expect((try opclass.newOwner()).kind() == .session_user);

    const database = (try statement("ALTER DATABASE demo OWNER TO PUBLIC"))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    const database_ref = try database.object();
    try testing.expect(database_ref.kind == .database);
    try expectNameParts(database_ref.target.name, &.{"demo"});
    try testing.expect((try database.newOwner()).kind() == .public);

    const large = (try statement("ALTER LARGE OBJECT 12345 OWNER TO bob"))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    const large_ref = try large.object();
    try testing.expect(large_ref.kind == .large_object);
    try testing.expectEqual(@as(u32, 12345), large_ref.target.large_object.value);
    const bob = try large.newOwner();
    try testing.expect(bob.kind() == .name);
    try testing.expectEqualStrings("bob", bob.name().?);

    const big = (try statement("ALTER LARGE OBJECT 3000000000 OWNER TO bob"))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    try testing.expectEqual(@as(u32, 3000000000), (try big.object()).target.large_object.value);

    const unspecified = (try statement("ALTER FUNCTION demo_fn OWNER TO bob"))
        .cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    const unspecified_ref = try unspecified.object();
    try testing.expect(unspecified_ref.target.routine.argumentsUnspecified());
    try testing.expect((try unspecified_ref.target.routine.arguments()).isEmpty());
    try expectNameParts(try unspecified_ref.target.routine.name(), &.{"demo_fn"});

    const row = (try eventRow("ALTER SCHEMA demo OWNER TO CURRENT_USER")).?;
    try testing.expectEqualStrings("alter_owner", row.statement);
    try testing.expectEqualStrings("schema", row.object_type.?);
    try testing.expectEqualStrings("demo", row.target.?);
    try testing.expectEqualStrings("CURRENT_USER", row.owner.?);
}

fn testAlterObjectSchema() !void {
    const relations = [_]struct {
        sql: []const u8,
        kind: pguana.ObjectType,
        name: []const u8,
    }{
        .{
            .sql = "ALTER TABLE public.events SET SCHEMA archive",
            .kind = .table,
            .name = "events",
        },
        .{
            .sql = "ALTER VIEW public.events_view SET SCHEMA archive",
            .kind = .view,
            .name = "events_view",
        },
        .{
            .sql = "ALTER SEQUENCE public.events_seq SET SCHEMA archive",
            .kind = .sequence,
            .name = "events_seq",
        },
        .{
            .sql = "ALTER MATERIALIZED VIEW public.events_mat SET SCHEMA archive",
            .kind = .matview,
            .name = "events_mat",
        },
        .{
            .sql = "ALTER FOREIGN TABLE public.events_ft SET SCHEMA archive",
            .kind = .foreign_table,
            .name = "events_ft",
        },
    };
    for (relations) |case| {
        const stmt = (try statement(case.sql)).cast(pguana.AlterObjectSchemaStmt) orelse
            return error.ExpectedAlterSchema;
        try testing.expect(stmt.objectType() == case.kind);
        try expectRelation(try stmt.object(), "public", case.name);
        try testing.expectEqualStrings("archive", try stmt.newSchema());
        try testing.expect(!stmt.missingOk());
    }

    const exists = (try statement("ALTER TABLE IF EXISTS public.events SET SCHEMA archive"))
        .cast(pguana.AlterObjectSchemaStmt) orelse return error.ExpectedAlterSchema;
    try testing.expect(exists.missingOk());
    try expectRelation(try exists.object(), "public", "events");

    const function = (try statement(
        "ALTER FUNCTION public.demo_fn(int4) SET SCHEMA archive",
    )).cast(pguana.AlterObjectSchemaStmt) orelse return error.ExpectedAlterSchema;
    try testing.expect(function.objectType() == .function);
    const function_ref = try function.object();
    try testing.expect(function_ref.kind == .function);
    try expectNameParts(try function_ref.target.routine.name(), &.{ "public", "demo_fn" });
    try expectTypeName((try function_ref.target.routine.arguments()).get(0).?, "int4");

    const type_stmt = (try statement("ALTER TYPE public.mood SET SCHEMA archive"))
        .cast(pguana.AlterObjectSchemaStmt) orelse return error.ExpectedAlterSchema;
    const type_ref = try type_stmt.object();
    try testing.expect(type_stmt.objectType() == .type);
    try testing.expect(type_ref.kind == .type);
    try expectNameParts(type_ref.target.name, &.{ "public", "mood" });

    const extension_stmt = (try statement("ALTER EXTENSION demo SET SCHEMA archive"))
        .cast(pguana.AlterObjectSchemaStmt) orelse return error.ExpectedAlterSchema;
    const extension_ref = try extension_stmt.object();
    try testing.expect(extension_ref.kind == .extension);
    try expectNameParts(extension_ref.target.name, &.{"demo"});
    try testing.expectEqualStrings("archive", try extension_stmt.newSchema());

    const opclass = (try statement(
        "ALTER OPERATOR CLASS public.demo_ops USING btree SET SCHEMA archive",
    )).cast(pguana.AlterObjectSchemaStmt) orelse return error.ExpectedAlterSchema;
    const opclass_ref = try opclass.object();
    try testing.expect(opclass_ref.kind == .opclass);
    try testing.expectEqualStrings("btree", opclass_ref.target.access_method.method);
    try expectNameParts(opclass_ref.target.access_method.name, &.{ "public", "demo_ops" });

    const row = (try eventRow("ALTER TABLE IF EXISTS public.events SET SCHEMA archive")).?;
    try testing.expectEqualStrings("alter_set_schema", row.statement);
    try testing.expectEqualStrings("table", row.object_type.?);
    try testing.expectEqualStrings("public.events", row.target.?);
    try testing.expectEqualStrings("archive", row.schema.?);
    try testing.expect(row.missing_ok.?);
}

fn testDdlEventSql() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const target = (try conn.queryOne(
        []const u8,
        "SELECT target FROM ddl_event($1)",
        .{"ALTER FUNCTION public.demo_fn(int4, text) OWNER TO CURRENT_USER"},
    )).?;
    try testing.expectEqualStrings("public.demo_fn(int4, text)", target);
    const owner = (try conn.queryOne(
        []const u8,
        "SELECT owner FROM ddl_event($1)",
        .{"ALTER FUNCTION public.demo_fn(int4, text) OWNER TO CURRENT_USER"},
    )).?;
    try testing.expectEqualStrings("CURRENT_USER", owner);
    const rows = try conn.queryAs(DdlEvent, "SELECT * FROM ddl_event($1)", .{"SELECT 1"});
    try testing.expectEqual(@as(usize, 0), rows.len);
}

fn testOptionErrorRecovered() !void {
    const node = try statement("COPY items FROM STDIN (FORMAT, HEADER)");
    const copy = node.cast(pguana.CopyStmt) orelse return error.ExpectedCopy;
    const options = try copy.options();
    const format = (try options.find("format")).?;
    try testing.expectError(error.PgError, format.string());
    const report = pguana.currentError();
    try testing.expect(report.sqlstate == .syntax_error);
    try testing.expect(std.mem.find(u8, report.message, "requires a parameter") != null);
    try testing.expect(pguana.consumeError(error.PgError, .syntax_error));
    try testing.expect(!pguana.guard.isPoisoned());
    try testing.expect(try (try options.find("header")).?.boolean());
}

fn testCopyMissingParameter() !void {
    _ = try copyOption("COPY items FROM STDIN (FORMAT)", "format");
}

fn testCopyBadBoolean() !void {
    _ = try copyFlag("COPY items FROM STDIN (HEADER 'maybe')", "header");
}

fn testBadTypeName() !void {
    const node = try statement("CREATE AGGREGATE demo (BASETYPE = 42)");
    const define = node.cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    const options = try define.definition();
    const option = (try options.find("basetype")) orelse return error.MissingOption;
    _ = try option.typeName();
}

fn testBadQualifiedName() !void {
    const node = try statement("CREATE AGGREGATE demo (SFUNC = 42)");
    const define = node.cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    const options = try define.definition();
    const option = (try options.find("sfunc")) orelse return error.MissingOption;
    _ = try option.qualifiedName();
}

fn testParseValid() !void {
    try testing.expect(try parseOk("SELECT 1"));
    try testing.expect(try parseOk("UPDATE t SET a = 1 WHERE id = 1; DELETE FROM t"));
}

fn testParseError() !void {
    try testing.expect(!try parseOk("not sql"));
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const value = (try conn.queryOne(i32, "SELECT 1", .{})).?;
    try testing.expectEqual(@as(i32, 1), value);
}

fn testNul() !void {
    _ = try parseOk("SELECT 1\x00");
}

fn testWhereClause() !void {
    try testing.expect(try hasWhereClause("UPDATE t SET a = 1 WHERE id = 1", "update"));
    try testing.expect(!try hasWhereClause("UPDATE t SET a = 1", "update"));
    try testing.expect(try hasWhereClause("DELETE FROM t WHERE id = 1", "delete"));
    try testing.expect(!try hasWhereClause("DELETE FROM t", "delete"));
    try testing.expect(try hasWhereClause(
        "UPDATE t SET a = 1 WHERE id = 1; DELETE FROM t WHERE id = 2",
        "update",
    ));
    try testing.expect(!try hasWhereClause(
        "UPDATE t SET a = 1; DELETE FROM t WHERE id = 2",
        "update",
    ));
    try testing.expect(!try hasWhereClause("SELECT 1", "update"));
    try testing.expect(!try hasWhereClause("not sql", "delete"));
    try testing.expect(!try hasWhereClause("DELETE FROM t", "select"));
}
