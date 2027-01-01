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
