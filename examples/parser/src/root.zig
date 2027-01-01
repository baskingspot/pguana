//! parser: inspect raw PostgreSQL parse trees through pguana.parse.

const std = @import("std");
const mem = std.mem;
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
        .ddl_inventory = pguana.function(ddlInventory, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .ddl_target = pguana.function(ddlTarget, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .table_columns = pguana.function(tableColumns, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .publication_targets = pguana.function(publicationTargets, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .event_triggers = pguana.function(eventTriggers, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .rules = pguana.function(rules, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
        .statistics_objects = pguana.function(statisticsObjects, .{
            .args = .{"sql"},
            .volatility = .stable,
        }),
    },
});

const Operation = enum { update, delete };

fn parseOperation(text: []const u8) ?Operation {
    const trimmed = mem.trim(u8, text, " \t\r\n\x0b\x0c");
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

fn relationText(relation: pguana.RangeVar) ![]const u8 {
    const name = relation.qualifiedName() orelse return "";
    return name.quoted();
}

fn typeText(name: pguana.TypeName) ![]const u8 {
    return qualifiedText(try name.qualifiedName());
}

fn expectRelation(relation: pguana.RangeVar, schema: ?[]const u8, name: []const u8) !void {
    if (schema) |expected| {
        try testing.expectEqualStrings(expected, relation.schemaName().?);
    } else {
        try testing.expect(relation.schemaName() == null);
    }
    try testing.expectEqualStrings(name, relation.relationName());
}

fn literalText(node: pguana.Node) !?[]const u8 {
    const constant = node.cast(pguana.RawConstant) orelse return null;
    return switch ((try constant.value()) orelse return "NULL") {
        .integer => |value| try pguana.allocator.print("{d}", .{value}),
        .float => |text| text,
        .boolean => |value| if (value) "true" else "false",
        .string => |text| text,
        .bit_string => |text| text,
    };
}

fn columnDefaultLiteral(column: pguana.ColumnDef) !?[]const u8 {
    if (column.rawDefault()) |expression| return literalText(expression);
    var constraints = (try column.constraints()).iterator();
    while (constraints.next()) |constraint| {
        if (constraint.kind() != .default) continue;
        const expression = constraint.rawExpression() orelse return null;
        return literalText(expression);
    }
    return null;
}

fn statementRelation(stmt: pguana.Node) !?pguana.RangeVar {
    if (stmt.cast(pguana.CreateStmt)) |create| {
        const value = try create.relation();
        return value;
    }
    if (stmt.cast(pguana.AlterTableStmt)) |alter| {
        const value = try alter.relation();
        return value;
    }
    if (stmt.cast(pguana.IndexStmt)) |index| {
        const value = try index.relation();
        return value;
    }
    if (stmt.cast(pguana.CreateTrigStmt)) |trigger| {
        const value = try trigger.relation();
        return value;
    }
    if (stmt.cast(pguana.CreatePolicyStmt)) |policy| {
        const value = try policy.relation();
        return value;
    }
    if (stmt.cast(pguana.AlterPolicyStmt)) |policy| {
        const value = try policy.relation();
        return value;
    }
    return null;
}

/// Table name targeted by a CREATE TABLE, ALTER TABLE, CREATE INDEX,
/// CREATE TRIGGER or CREATE/ALTER POLICY statement.
fn ddlTarget(sql: []const u8) !?[]const u8 {
    const statements = try pguana.parse.raw(sql);
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const target = try statementRelation(stmt) orelse continue;
        const name = target.qualifiedName() orelse return null;
        const value = try name.quoted();
        return value;
    }
    return null;
}

const ColumnRow = struct {
    table_name: []const u8,
    column_name: []const u8,
    type_name: []const u8,
    default_literal: ?[]const u8,
};

/// Columns and literal defaults of every CREATE TABLE in `sql`, the core
/// input for a schema-diff tool.
fn tableColumns(sql: []const u8) !pguana.Table(ColumnRow) {
    const statements = try pguana.parse.raw(sql);
    var rows: std.ArrayList(ColumnRow) = .empty;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const create = stmt.cast(pguana.CreateStmt) orelse continue;
        const table_name = try relationText(try create.relation());
        var elements = (try create.tableElements()).iterator();
        while (elements.next()) |element| {
            const column = element.cast(pguana.ColumnDef) orelse continue;
            const type_name = if (column.typeName()) |name| try typeText(name) else "";
            try rows.append(pguana.allocator, .{
                .table_name = table_name,
                .column_name = try column.name(),
                .type_name = type_name,
                .default_literal = try columnDefaultLiteral(column),
            });
        }
    }
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
}

const PublicationTargetRow = struct {
    publication: []const u8,
    kind: []const u8,
    relation: ?[]const u8 = null,
    schema: ?[]const u8 = null,
    columns: ?[]const u8 = null,
    has_filter: bool = false,
    excluded: bool = false,
};

fn publicationColumns(table: pguana.PublicationTable) !?[]const u8 {
    const columns = try table.columns();
    if (columns.isEmpty()) return null;
    var out: std.ArrayList(u8) = .empty;
    var iterator = columns.iterator();
    while (iterator.next()) |column| {
        if (out.items.len > 0) try out.append(pguana.allocator, ',');
        try out.appendSlice(pguana.allocator, try column.name());
    }
    const value = try out.toOwnedSlice(pguana.allocator);
    return value;
}

fn appendPublicationTargets(
    rows: *std.ArrayList(PublicationTargetRow),
    publication: []const u8,
    targets: pguana.List(pguana.PublicationObjSpec),
) !void {
    var iterator = targets.iterator();
    while (iterator.next()) |target| {
        var row: PublicationTargetRow = .{
            .publication = publication,
            .kind = @tagName(target.kind()),
        };
        if (target.table()) |table| {
            const relation = try table.relation();
            row.relation = try relationText(relation);
            row.schema = relation.schemaName();
            row.columns = try publicationColumns(table);
            row.has_filter = table.whereClause() != null;
            row.excluded = table.isExcept();
        } else {
            row.schema = target.name();
        }
        try rows.append(pguana.allocator, row);
    }
}

fn publicationTargets(sql: []const u8) !pguana.Table(PublicationTargetRow) {
    const statements = try pguana.parse.raw(sql);
    var rows: std.ArrayList(PublicationTargetRow) = .empty;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        if (stmt.cast(pguana.CreatePublicationStmt)) |create| {
            try appendPublicationTargets(&rows, try create.name(), try create.targets());
        } else if (stmt.cast(pguana.AlterPublicationStmt)) |alter| {
            try appendPublicationTargets(&rows, try alter.name(), try alter.targets());
        }
    }
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
}

fn joinedNameParts(parts: pguana.NameParts, separator: u8) !?[]const u8 {
    if (parts.isEmpty()) return null;
    var out: std.ArrayList(u8) = .empty;
    var iterator = parts.iterator();
    while (iterator.next()) |part| {
        if (out.items.len > 0) try out.append(pguana.allocator, separator);
        try out.appendSlice(pguana.allocator, part);
    }
    const value = try out.toOwnedSlice(pguana.allocator);
    return value;
}

fn optionalQualifiedText(name: pguana.NameParts) !?[]const u8 {
    if (name.isEmpty()) return null;
    const value = try qualifiedText(name);
    return value;
}

const EventTriggerRow = struct {
    name: []const u8,
    event: []const u8,
    function_name: []const u8,
    tags: ?[]const u8 = null,
};

fn eventTriggerTags(create: pguana.CreateEventTrigStmt) !?[]const u8 {
    const when = try create.whenClause();
    const option = try when.find("tag") orelse return null;
    return joinedNameParts(try option.qualifiedName(), ',');
}

fn eventTriggers(sql: []const u8) !pguana.Table(EventTriggerRow) {
    const statements = try pguana.parse.raw(sql);
    var rows: std.ArrayList(EventTriggerRow) = .empty;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const create = stmt.cast(pguana.CreateEventTrigStmt) orelse continue;
        try rows.append(pguana.allocator, .{
            .name = try create.name(),
            .event = try create.eventName(),
            .function_name = try qualifiedText(try create.functionName()),
            .tags = try eventTriggerTags(create),
        });
    }
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
}

const RuleRow = struct {
    relation: []const u8,
    name: []const u8,
    event: []const u8,
    instead: bool,
    replace: bool,
    has_where: bool,
    action_count: i64,
};

fn rules(sql: []const u8) !pguana.Table(RuleRow) {
    const statements = try pguana.parse.raw(sql);
    var rows: std.ArrayList(RuleRow) = .empty;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const rule = stmt.cast(pguana.RuleStmt) orelse continue;
        const action_count: i64 = @intCast((try rule.actions()).len());
        try rows.append(pguana.allocator, .{
            .relation = try relationText(try rule.relation()),
            .name = try rule.name(),
            .event = @tagName(rule.event()),
            .instead = rule.instead(),
            .replace = rule.replace(),
            .has_where = rule.hasWhereClause(),
            .action_count = action_count,
        });
    }
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
}

const StatisticsRow = struct {
    name: ?[]const u8 = null,
    kinds: ?[]const u8 = null,
    elements: ?[]const u8 = null,
    relations: []const u8,
    if_not_exists: bool,
};

fn statisticsElements(create: pguana.CreateStatsStmt) !?[]const u8 {
    var elements = (try create.expressions()).iterator();
    var out: std.ArrayList(u8) = .empty;
    while (elements.next()) |element| {
        if (out.items.len > 0) try out.append(pguana.allocator, ',');
        if (element.name()) |name| {
            try out.appendSlice(pguana.allocator, name);
        } else if (element.expression() != null) {
            try out.appendSlice(pguana.allocator, "(expression)");
        } else {
            try out.appendSlice(pguana.allocator, "(unknown)");
        }
    }
    if (out.items.len == 0) return null;
    const value = try out.toOwnedSlice(pguana.allocator);
    return value;
}

fn statisticsRelations(create: pguana.CreateStatsStmt) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var iterator = (try create.relations()).iterator();
    while (iterator.next()) |relation| {
        if (out.items.len > 0) try out.append(pguana.allocator, ',');
        try out.appendSlice(pguana.allocator, try relationText(relation));
    }
    const value = try out.toOwnedSlice(pguana.allocator);
    return value;
}

fn statisticsObjects(sql: []const u8) !pguana.Table(StatisticsRow) {
    const statements = try pguana.parse.raw(sql);
    var rows: std.ArrayList(StatisticsRow) = .empty;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const create = stmt.cast(pguana.CreateStatsStmt) orelse continue;
        try rows.append(pguana.allocator, .{
            .name = try optionalQualifiedText(try create.name()),
            .kinds = try joinedNameParts(try create.statTypes(), ','),
            .elements = try statisticsElements(create),
            .relations = try statisticsRelations(create),
            .if_not_exists = create.ifNotExists(),
        });
    }
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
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
    options: ?[]const u8 = null,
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
    const rows = try pguana.allocator.alloc(DdlEvent, 1);
    rows[0] = row;
    return .fromSlice(rows);
}

/// Every recognized DDL statement in `sql`, the general inventory view.
fn ddlInventory(sql: []const u8) !pguana.Table(DdlEvent) {
    const statements = try pguana.parse.raw(sql);
    var rows: std.ArrayList(DdlEvent) = .empty;
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const row = try describeDdlEvent(stmt) orelse continue;
        try rows.append(pguana.allocator, row);
    }
    return .fromSlice(try rows.toOwnedSlice(pguana.allocator));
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
    if (stmt.cast(pguana.AlterFunctionStmt)) |alter| {
        const object = try alter.object();
        return .{
            .statement = "alter_function",
            .object_type = @tagName(object.kind),
            .target = try objectText(object),
            .options = try optionNames(try alter.actions()),
        };
    }
    if (stmt.cast(pguana.DefineStmt)) |define| {
        const object = try define.object();
        return .{
            .statement = defineStatementName(object.kind),
            .object_type = @tagName(object.kind),
            .target = try objectText(object),
            .options = try optionNames(try define.definition()),
            .if_not_exists = define.ifNotExists(),
        };
    }
    if (stmt.cast(pguana.AlterTsDictionaryStmt)) |dictionary| {
        const object = try dictionary.object();
        return .{
            .statement = "alter_ts_dictionary",
            .object_type = @tagName(object.kind),
            .target = try objectText(object),
            .options = try optionNames(try dictionary.options()),
        };
    }
    return null;
}

fn optionString(options: pguana.StatementOptions, name: []const u8) !?[]const u8 {
    const option = try options.find(name) orelse return null;
    const value = try option.string();
    return value;
}

fn defineStatementName(kind: pguana.ObjectType) []const u8 {
    return switch (kind) {
        .aggregate => "create_aggregate",
        .operator => "create_operator",
        .type => "create_type",
        .collation => "create_collation",
        .tsparser => "create_ts_parser",
        .tsdictionary => "create_ts_dictionary",
        .tstemplate => "create_ts_template",
        .tsconfiguration => "create_ts_configuration",
        else => "define",
    };
}

fn optionNames(options: pguana.StatementOptions) !?[]const u8 {
    if (options.isEmpty()) return null;
    var out: std.ArrayList(u8) = .empty;
    var iterator = options.iterator();
    while (iterator.next()) |option| {
        if (out.items.len > 0) try out.append(pguana.allocator, ',');
        try out.appendSlice(pguana.allocator, try option.name());
    }
    const value = try out.toOwnedSlice(pguana.allocator);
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
        pguana.case("recovers a large object OID overflow", testLargeObjectRangeRecovered, .{}),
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
        pguana.case("inspects CREATE TABLE columns and defaults", testCreateTable, .{}),
        pguana.case("inspects LIKE, inheritance and partition keys", testTableRelations, .{}),
        pguana.case("inspects partition bounds", testPartitionBounds, .{}),
        pguana.case("resolves partition expressions before evaluation", testBoundValues, .{}),
        pguana.case("inspects ALTER TABLE subcommands", testAlterTable, .{}),
        pguana.case("inspects ALTER TABLE kinds and constraints", testAlterTableDetails, .{}),
        pguana.case("inspects DROP statements and target kinds", testDropStmt, .{}),
        pguana.case("inspects VACUUM and ANALYZE", testVacuumStmt, .{}),
        pguana.case("inspects REINDEX targets and options", testReindexStmt, .{}),
        pguana.case("inspects REFRESH MATERIALIZED VIEW", testRefreshMatView, .{}),
        pguana.case("resolves USING before type coercion", testAlterUsing, .{}),
        pguana.case("finds relation targets across table DDL", testDdlTargets, .{}),
        pguana.case("runs the public table DDL helpers", testDdlHelpers, .{}),
        pguana.case("inspects CREATE PUBLICATION", testCreatePublication, .{}),
        pguana.case("inspects ALTER PUBLICATION", testAlterPublication, .{}),
        pguana.case("inspects CREATE EVENT TRIGGER", testCreateEventTrigger, .{}),
        pguana.case("inspects CREATE RULE", testCreateRule, .{}),
        pguana.case("inspects CREATE STATISTICS", testCreateStatistics, .{}),
        pguana.case("inspects ALTER FUNCTION targets", testAlterFunctionTarget, .{}),
        pguana.case("inspects CREATE definitions and kinds", testDefineTargets, .{}),
        pguana.case("inspects ALTER TEXT SEARCH DICTIONARY", testAlterTsDictionary, .{}),
        pguana.case("runs the general DDL inventory", testDdlInventory, .{}),
    },
});

fn statement(sql: []const u8) !pguana.Node {
    const parsed = try pguana.parse.raw(sql);
    const raw = parsed.get(0) orelse return error.MissingStatement;
    return raw.stmt() orelse error.MissingStatement;
}

fn createPublication(sql: []const u8) !pguana.CreatePublicationStmt {
    const stmt = try statement(sql);
    return stmt.cast(pguana.CreatePublicationStmt) orelse error.ExpectedCreatePublication;
}

fn alterPublication(sql: []const u8) !pguana.AlterPublicationStmt {
    const stmt = try statement(sql);
    return stmt.cast(pguana.AlterPublicationStmt) orelse error.ExpectedAlterPublication;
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

fn testAlterFunctionTarget() !void {
    const node = try statement("ALTER FUNCTION public.demo_fn(int4, text) IMMUTABLE STRICT");
    const alter = node.cast(pguana.AlterFunctionStmt) orelse return error.ExpectedAlterFunction;
    try testing.expect(alter.objectType() == .function);
    const object = try alter.object();
    try testing.expect(object.kind == .function);
    const routine = switch (object.target) {
        .routine => |value| value,
        else => return error.ExpectedRoutine,
    };
    try expectNameParts(try routine.name(), &.{ "public", "demo_fn" });
    const arguments = try routine.arguments();
    try testing.expectEqual(@as(usize, 2), arguments.len());
    try expectTypeName(arguments.get(0).?, "int4");
    try expectTypeName(arguments.get(1).?, "text");
    try testing.expect(!routine.argumentsUnspecified());
    const actions = try alter.actions();
    try testing.expectEqualStrings("immutable", try (try actions.find("volatility")).?.string());
    try testing.expect(try (try actions.find("strict")).?.boolean());

    const procedure = (try statement("ALTER PROCEDURE public.demo_proc(int4) STABLE"))
        .cast(pguana.AlterFunctionStmt) orelse return error.ExpectedAlterFunction;
    try testing.expect(procedure.objectType() == .procedure);
    const procedure_object = try procedure.object();
    try testing.expect(procedure_object.kind == .procedure);
    try expectNameParts(try procedure_object.target.routine.name(), &.{ "public", "demo_proc" });

    const routine_stmt = (try statement("ALTER ROUTINE demo_fn IMMUTABLE"))
        .cast(pguana.AlterFunctionStmt) orelse return error.ExpectedAlterFunction;
    try testing.expect(routine_stmt.objectType() == .routine);
    const routine_object = try routine_stmt.object();
    try testing.expect(routine_object.kind == .routine);
    try testing.expect(routine_object.target.routine.argumentsUnspecified());
    try expectNameParts(try routine_object.target.routine.name(), &.{"demo_fn"});
    try testing.expect((try routine_object.target.routine.arguments()).isEmpty());
}

fn testDefineTargets() !void {
    const aggregate = (try statement(
        "CREATE AGGREGATE public.demo_agg (BASETYPE = int4, STYPE = int4, SFUNC = int4pl)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(aggregate.objectType() == .aggregate);
    try expectNameParts(try aggregate.name(), &.{ "public", "demo_agg" });
    const aggregate_object = try aggregate.object();
    try testing.expect(aggregate_object.kind == .aggregate);
    try expectNameParts(aggregate_object.target.name, &.{ "public", "demo_agg" });
    try testing.expect(aggregate.oldStyle());
    try testing.expect(!aggregate.ifNotExists());
    try testing.expect(!aggregate.replace());
    try testing.expectEqual(@as(usize, 3), (try aggregate.definition()).len());

    const replaced = (try statement(
        "CREATE OR REPLACE AGGREGATE public.demo_agg (int4) " ++
            "(SFUNC = int4pl, STYPE = int4)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(replaced.objectType() == .aggregate);
    try testing.expect(!replaced.oldStyle());
    try testing.expect(replaced.replace());

    const operator = (try statement(
        "CREATE OPERATOR public.@@ (LEFTARG = int4, RIGHTARG = int4, FUNCTION = int4pl)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(operator.objectType() == .operator);
    const operator_object = try operator.object();
    try testing.expect(operator_object.kind == .operator);
    try expectNameParts(operator_object.target.name, &.{ "public", "@@" });

    const type_stmt = (try statement(
        "CREATE TYPE public.mood (INPUT = int4in, OUTPUT = int4out)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(type_stmt.objectType() == .type);
    try expectNameParts((try type_stmt.object()).target.name, &.{ "public", "mood" });

    const shell = (try statement("CREATE TYPE public.shell"))
        .cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(shell.objectType() == .type);
    try expectNameParts(try shell.name(), &.{ "public", "shell" });
    try testing.expect((try shell.definition()).isEmpty());

    const dictionary = (try statement(
        "CREATE TEXT SEARCH DICTIONARY public.simple_dict (TEMPLATE = simple)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(dictionary.objectType() == .tsdictionary);
    const dictionary_object = try dictionary.object();
    try testing.expect(dictionary_object.kind == .tsdictionary);
    try expectNameParts(dictionary_object.target.name, &.{ "public", "simple_dict" });
    const dictionary_options = try dictionary.definition();
    const template = (try dictionary_options.find("template")) orelse return error.MissingOption;
    try testing.expectEqualStrings("simple", try template.string());

    const parser_stmt = (try statement(
        "CREATE TEXT SEARCH PARSER public.demo_parser " ++
            "(START = prsd_start, GETTOKEN = prsd_nexttoken, END = prsd_end, " ++
            "LEXTYPES = prsd_lextype)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(parser_stmt.objectType() == .tsparser);
    const template_stmt = (try statement(
        "CREATE TEXT SEARCH TEMPLATE public.demo_template " ++
            "(INIT = dsimple_init, LEXIZE = dsimple_lexize)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(template_stmt.objectType() == .tstemplate);
    const configuration_stmt = (try statement(
        "CREATE TEXT SEARCH CONFIGURATION public.demo_config (PARSER = pg_catalog.default)",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(configuration_stmt.objectType() == .tsconfiguration);
    const collation = (try statement(
        "CREATE COLLATION IF NOT EXISTS public.demo_collation (locale = 'C')",
    )).cast(pguana.DefineStmt) orelse return error.ExpectedDefine;
    try testing.expect(collation.objectType() == .collation);
    try testing.expect(collation.ifNotExists());
    try expectNameParts(try collation.name(), &.{ "public", "demo_collation" });
}

fn testAlterTsDictionary() !void {
    const node = try statement(
        "ALTER TEXT SEARCH DICTIONARY public.simple_dict " ++
            "(StopWords = english, Language = 'en')",
    );
    const dictionary = node.cast(pguana.AlterTsDictionaryStmt) orelse
        return error.ExpectedAlterTsDictionary;
    try expectNameParts(try dictionary.name(), &.{ "public", "simple_dict" });
    try testing.expect(dictionary.objectType() == .tsdictionary);
    const object = try dictionary.object();
    try testing.expect(object.kind == .tsdictionary);
    try expectNameParts(object.target.name, &.{ "public", "simple_dict" });
    const options = try dictionary.options();
    try testing.expectEqual(@as(usize, 2), options.len());
    const stopwords = (try options.find("stopwords")) orelse return error.MissingOption;
    try testing.expectEqualStrings("english", try stopwords.string());
    try testing.expect(stopwords.action() == null);
    const language = (try options.find("language")) orelse return error.MissingOption;
    try testing.expectEqualStrings("en", try language.string());
    try testing.expect(language.location() >= 0);

    const bare = (try statement("ALTER TEXT SEARCH DICTIONARY demo (dummy)"))
        .cast(pguana.AlterTsDictionaryStmt) orelse return error.ExpectedAlterTsDictionary;
    const bare_options = try bare.options();
    try testing.expectEqual(@as(usize, 1), bare_options.len());
    try testing.expectEqualStrings("dummy", try (bare_options.get(0).?).name());
    try expectNameParts(try bare.name(), &.{"demo"});
}

fn testDdlInventory() !void {
    const sql = "ALTER FUNCTION public.demo_fn(int4) IMMUTABLE; " ++
        "CREATE AGGREGATE public.demo_agg (BASETYPE = int4, STYPE = int4, SFUNC = int4pl); " ++
        "CREATE TEXT SEARCH DICTIONARY public.simple_dict (TEMPLATE = simple); " ++
        "ALTER TEXT SEARCH DICTIONARY public.simple_dict (Language = 'en')";
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(DdlEvent, "SELECT * FROM ddl_inventory($1)", .{sql});
    try testing.expectEqual(@as(usize, 4), rows.len);
    try testing.expectEqualStrings("alter_function", rows[0].statement);
    try testing.expectEqualStrings("function", rows[0].object_type.?);
    try testing.expectEqualStrings("public.demo_fn(int4)", rows[0].target.?);
    try testing.expectEqualStrings("volatility", rows[0].options.?);
    try testing.expectEqualStrings("create_aggregate", rows[1].statement);
    try testing.expectEqualStrings("aggregate", rows[1].object_type.?);
    try testing.expectEqualStrings("public.demo_agg", rows[1].target.?);
    try testing.expectEqualStrings("basetype,stype,sfunc", rows[1].options.?);
    try testing.expectEqualStrings("create_ts_dictionary", rows[2].statement);
    try testing.expectEqualStrings("tsdictionary", rows[2].object_type.?);
    try testing.expectEqualStrings("public.simple_dict", rows[2].target.?);
    try testing.expectEqualStrings("template", rows[2].options.?);
    try testing.expectEqualStrings("alter_ts_dictionary", rows[3].statement);
    try testing.expectEqualStrings("tsdictionary", rows[3].object_type.?);
    try testing.expectEqualStrings("public.simple_dict", rows[3].target.?);
    try testing.expectEqualStrings("language", rows[3].options.?);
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

fn expectObjectRelation(object: pguana.ObjectRef, schema: []const u8, name: []const u8) !void {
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
        try expectObjectRelation(try stmt.object(), "public", case.name);
        try testing.expectEqualStrings("archive", try stmt.newSchema());
        try testing.expect(!stmt.missingOk());
    }

    const exists = (try statement("ALTER TABLE IF EXISTS public.events SET SCHEMA archive"))
        .cast(pguana.AlterObjectSchemaStmt) orelse return error.ExpectedAlterSchema;
    try testing.expect(exists.missingOk());
    try expectObjectRelation(try exists.object(), "public", "events");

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
    try testing.expect(mem.find(u8, report.message, "requires a parameter") != null);
    try testing.expect(pguana.consumeError(error.PgError, .syntax_error));
    try testing.expect(!pguana.guard.isPoisoned());
    try testing.expect(try (try options.find("header")).?.boolean());
}

fn testLargeObjectRangeRecovered() !void {
    const node = try statement("ALTER LARGE OBJECT 4294967296 OWNER TO CURRENT_USER");
    const alter = node.cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    try testing.expectError(error.PgError, alter.object());
    const report = pguana.currentError();
    const state = report.sqlstate orelse return error.MissingSqlState;
    try testing.expect(state != .query_canceled);
    try testing.expect(pguana.consumeError(error.PgError, state));
    try testing.expect(!pguana.guard.isPoisoned());
    const next = try statement("ALTER LARGE OBJECT 12345 OWNER TO CURRENT_USER");
    const next_alter = next.cast(pguana.AlterOwnerStmt) orelse return error.ExpectedAlterOwner;
    try testing.expectEqual(@as(u32, 12345), (try next_alter.object()).target.large_object.value);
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

fn testCreateTable() !void {
    const node = try statement(
        "CREATE TABLE app.events (" ++
            "id int4 DEFAULT 7, " ++
            "label text DEFAULT 'draft', " ++
            "active bool DEFAULT true, " ++
            "blank text DEFAULT NULL, " ++
            "payload app.payload_type, " ++
            "CONSTRAINT events_payload_check CHECK (label <> '')) " ++
            "WITH (fillfactor = 80)",
    );
    const create = node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    try expectRelation(try create.relation(), "app", "events");
    const options = try create.options();
    const fillfactor = (try options.find("fillfactor")) orelse return error.MissingOption;
    try testing.expectEqualStrings("80", try fillfactor.string());

    var elements = (try create.tableElements()).iterator();
    var columns: usize = 0;
    var saw_check = false;
    while (elements.next()) |element| {
        if (element.cast(pguana.ColumnDef)) |column| {
            columns += 1;
            const name = try column.name();
            if (mem.eql(u8, name, "id")) {
                try testing.expectEqualStrings("int4", try typeText(column.typeName().?));
                try testing.expect(column.rawDefault() == null);
                try testing.expectEqualStrings("7", (try columnDefaultLiteral(column)).?);
                const constraints = try column.constraints();
                const constraint = constraints.get(0) orelse return error.MissingConstraint;
                try testing.expectEqual(pguana.ConstraintKind.default, constraint.kind());
                try testing.expect(constraint.name() == null);
                const raw = constraint.rawExpression() orelse return error.MissingDefault;
                try testing.expectEqualStrings("7", (try literalText(raw)).?);
            } else if (mem.eql(u8, name, "label")) {
                try testing.expectEqualStrings("text", try typeText(column.typeName().?));
                try testing.expectEqualStrings("draft", (try columnDefaultLiteral(column)).?);
            } else if (mem.eql(u8, name, "active")) {
                try testing.expectEqualStrings("true", (try columnDefaultLiteral(column)).?);
            } else if (mem.eql(u8, name, "blank")) {
                try testing.expectEqualStrings("NULL", (try columnDefaultLiteral(column)).?);
                const constraints = try column.constraints();
                const constraint = constraints.get(0) orelse return error.MissingConstraint;
                const raw = constraint.rawExpression() orelse return error.MissingDefault;
                const constant = raw.cast(pguana.RawConstant) orelse return error.ExpectedConstant;
                try testing.expect(constant.isNull());
                try testing.expect((try constant.value()) == null);
            } else if (mem.eql(u8, name, "payload")) {
                const type_name = try column.typeName().?.qualifiedName();
                try testing.expectEqual(@as(usize, 2), type_name.len());
                try testing.expectEqualStrings("app", type_name.get(0).?);
                try testing.expectEqualStrings("payload_type", type_name.get(1).?);
                try testing.expect((try columnDefaultLiteral(column)) == null);
            }
        } else if (element.cast(pguana.Constraint)) |constraint| {
            try testing.expectEqual(pguana.ConstraintKind.check, constraint.kind());
            try testing.expectEqualStrings("events_payload_check", constraint.name().?);
            try testing.expect(constraint.rawExpression() != null);
            saw_check = true;
        }
    }
    try testing.expectEqual(@as(usize, 5), columns);
    try testing.expect(saw_check);
}

fn testTableRelations() !void {
    const copy_node = try statement(
        "CREATE TABLE app.copy (LIKE app.events INCLUDING DEFAULTS EXCLUDING INDEXES)",
    );
    const copy = copy_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    var copy_elements = (try copy.tableElements()).iterator();
    const like_node = copy_elements.next() orelse return error.ExpectedLike;
    const like = like_node.cast(pguana.TableLikeClause) orelse return error.ExpectedLike;
    try testing.expect(copy_elements.next() == null);
    try expectRelation(try like.relation(), "app", "events");
    const like_options = like.options();
    try testing.expect(like_options.contains(.defaults));
    try testing.expect(!like_options.contains(.indexes));
    try testing.expect(!like_options.contains(.constraints));

    const all_node = try statement("CREATE TABLE app.copy_all (LIKE app.events INCLUDING ALL)");
    const all_create = all_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    var all_elements = (try all_create.tableElements()).iterator();
    const all_like_node = all_elements.next() orelse return error.ExpectedLike;
    const all_like = all_like_node.cast(pguana.TableLikeClause) orelse return error.ExpectedLike;
    const all_options = all_like.options();
    try testing.expect(all_options.contains(.comments));
    try testing.expect(all_options.contains(.compression));
    try testing.expect(all_options.contains(.constraints));
    try testing.expect(all_options.contains(.defaults));
    try testing.expect(all_options.contains(.generated));
    try testing.expect(all_options.contains(.identity));
    try testing.expect(all_options.contains(.indexes));
    try testing.expect(all_options.contains(.statistics));
    try testing.expect(all_options.contains(.storage));

    const inherited_node = try statement(
        "CREATE TABLE app.child (extra int4) " ++
            "INHERITS (app.parent, public.second_parent)",
    );
    const inherited = inherited_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const parents = try inherited.inhRelations();
    try testing.expectEqual(@as(usize, 2), parents.len());
    try expectRelation(parents.get(0).?, "app", "parent");
    try expectRelation(parents.get(1).?, "public", "second_parent");
    try testing.expect(inherited.partitionSpec() == null);
    try testing.expect(inherited.partitionBound() == null);
    try testing.expect((try inherited.partitionParent()) == null);

    const ordered_node = try statement(
        "CREATE TABLE app.orders (id int4, created date) PARTITION BY RANGE (created)",
    );
    const ordered = ordered_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const spec = ordered.partitionSpec() orelse return error.ExpectedPartitionSpec;
    try testing.expectEqual(pguana.PartitionStrategy.range, spec.strategy());
    var keys = (try spec.keys()).iterator();
    const key = keys.next() orelse return error.ExpectedPartitionKey;
    try testing.expectEqualStrings("created", key.name().?);
    try testing.expect(key.expression() == null);
    try testing.expect((try key.collation()).isEmpty());
    try testing.expect((try key.opclass()).isEmpty());
    try testing.expect(keys.next() == null);
    try testing.expect(ordered.partitionBound() == null);
    try testing.expect((try ordered.partitionParent()) == null);

    const expr_node = try statement(
        "CREATE TABLE app.orders_expr (id int4) PARTITION BY HASH ((id + 1))",
    );
    const expr_create = expr_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const expr_spec = expr_create.partitionSpec() orelse return error.ExpectedPartitionSpec;
    try testing.expectEqual(pguana.PartitionStrategy.hash, expr_spec.strategy());
    const expr_key = (try expr_spec.keys()).get(0) orelse return error.ExpectedPartitionKey;
    try testing.expect(expr_key.name() == null);
    try testing.expect(expr_key.expression() != null);

    const collated_node = try statement(
        "CREATE TABLE app.tagged (tag text) " ++
            "PARTITION BY RANGE (tag COLLATE \"C\" text_ops)",
    );
    const collated = collated_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const collated_spec = collated.partitionSpec() orelse return error.ExpectedPartitionSpec;
    const collated_key = (try collated_spec.keys()).get(0) orelse return error.ExpectedPartitionKey;
    const collation = try collated_key.collation();
    try testing.expectEqual(@as(usize, 1), collation.len());
    try testing.expectEqualStrings("C", collation.get(0).?);
    const opclass = try collated_key.opclass();
    try testing.expectEqual(@as(usize, 1), opclass.len());
    try testing.expectEqualStrings("text_ops", opclass.get(0).?);
}

fn testBoundValues() !void {
    const node = try statement(
        "CREATE TABLE part PARTITION OF parent FOR VALUES FROM (MINVALUE) TO (MAXVALUE)",
    );
    const range = node.cast(pguana.CreateStmt).?.partitionBound().?;
    try testing.expect((try range.resolve(.lower, 0)).? == .minvalue);
    try testing.expect((try range.resolve(.upper, 0)).? == .maxvalue);
    try testing.expect(try range.resolve(.list, 0) == null);
    const attach = try statement(
        "ALTER TABLE parent ATTACH PARTITION part FOR VALUES IN (abs(-2), 1 / 0)",
    );
    const cmd = (try attach.cast(pguana.AlterTableStmt).?.commands()).get(0).?;
    const list = cmd.partition().?.bound().?;
    for (0..2) |i| {
        const expr = (try list.resolve(.list, i)).?.expression;
        try testing.expect(try expr.typeOid() == .int4);
        var count: Count = .{};
        try testing.expect(!try expr.walk(&count));
        try testing.expectEqual(1, count.calls);
    }
    try testing.expect(try list.resolve(.list, 2) == null);
}

fn testPartitionBounds() !void {
    const range_node = try statement(
        "CREATE TABLE app.orders_2024 PARTITION OF app.orders " ++
            "FOR VALUES FROM ('2024-01-01') TO ('2025-01-01')",
    );
    const range_create = range_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    try expectRelation(try range_create.relation(), "app", "orders_2024");
    try expectRelation((try range_create.partitionParent()).?, "app", "orders");
    try testing.expectEqual(@as(usize, 1), (try range_create.inhRelations()).len());
    const range_bound = range_create.partitionBound() orelse return error.ExpectedPartitionBound;
    try testing.expectEqual(pguana.PartitionStrategy.range, range_bound.strategy());
    try testing.expect(!range_bound.isDefault());
    try testing.expect(range_bound.modulus() == null);
    try testing.expect(range_bound.remainder() == null);
    try testing.expect((try range_bound.listDatums()).isEmpty());
    var lower = (try range_bound.lowerDatums()).iterator();
    const lower_node = lower.next() orelse return error.ExpectedLowerBound;
    try testing.expectEqualStrings("2024-01-01", (try literalText(lower_node)).?);
    try testing.expect(lower.next() == null);
    var upper = (try range_bound.upperDatums()).iterator();
    const upper_node = upper.next() orelse return error.ExpectedUpperBound;
    try testing.expectEqualStrings("2025-01-01", (try literalText(upper_node)).?);
    try testing.expect(upper.next() == null);

    const max_node = try statement(
        "CREATE TABLE app.orders_rest PARTITION OF app.orders " ++
            "FOR VALUES FROM ('2025-01-01') TO (MAXVALUE)",
    );
    const max_create = max_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    const max_bound = max_create.partitionBound() orelse return error.ExpectedPartitionBound;
    var max_upper = (try max_bound.upperDatums()).iterator();
    const max_datum = max_upper.next() orelse return error.ExpectedUpperBound;
    try testing.expect(max_datum.tag() == .column_ref);

    const list_node = try statement(
        "CREATE TABLE app.regions_us PARTITION OF app.regions FOR VALUES IN ('us', 'ca')",
    );
    const list_create = list_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    try expectRelation((try list_create.partitionParent()).?, "app", "regions");
    const list_bound = list_create.partitionBound() orelse return error.ExpectedPartitionBound;
    try testing.expectEqual(pguana.PartitionStrategy.list, list_bound.strategy());
    try testing.expect(!list_bound.isDefault());
    const list_datums = try list_bound.listDatums();
    try testing.expectEqual(@as(usize, 2), list_datums.len());
    try testing.expectEqualStrings("us", (try literalText(list_datums.get(0).?)).?);
    try testing.expectEqualStrings("ca", (try literalText(list_datums.get(1).?)).?);
    try testing.expect((try list_bound.lowerDatums()).isEmpty());
    try testing.expect((try list_bound.upperDatums()).isEmpty());
    try testing.expect(list_bound.modulus() == null);

    const hash_node = try statement(
        "CREATE TABLE app.accounts_0 PARTITION OF app.accounts " ++
            "FOR VALUES WITH (modulus 4, remainder 0)",
    );
    const hash_create = hash_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    try expectRelation((try hash_create.partitionParent()).?, "app", "accounts");
    const hash_bound = hash_create.partitionBound() orelse return error.ExpectedPartitionBound;
    try testing.expectEqual(pguana.PartitionStrategy.hash, hash_bound.strategy());
    try testing.expectEqual(@as(?i32, 4), hash_bound.modulus());
    try testing.expectEqual(@as(?i32, 0), hash_bound.remainder());
    try testing.expect((try hash_bound.listDatums()).isEmpty());
    try testing.expect((try hash_bound.lowerDatums()).isEmpty());
    try testing.expect((try hash_bound.upperDatums()).isEmpty());

    const default_node = try statement(
        "CREATE TABLE app.orders_other PARTITION OF app.orders DEFAULT",
    );
    const default_create = default_node.cast(pguana.CreateStmt) orelse return error.ExpectedCreate;
    try expectRelation((try default_create.partitionParent()).?, "app", "orders");
    const default_bound = default_create.partitionBound() orelse
        return error.ExpectedPartitionBound;
    try testing.expect(default_bound.isDefault());
    try testing.expect((try default_bound.listDatums()).isEmpty());
    try testing.expect((try default_bound.lowerDatums()).isEmpty());
    try testing.expect((try default_bound.upperDatums()).isEmpty());
    try testing.expect(default_bound.modulus() == null);
    try testing.expect(default_bound.remainder() == null);
}

fn testAlterUsing() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TEMP TABLE measurements (label text)", .{});
    const node = try statement(
        "ALTER TABLE measurements ADD COLUMN note text DEFAULT 'none', " ++
            "ALTER COLUMN label TYPE bigint USING length(label)",
    );
    const stmt = node.cast(pguana.AlterTableStmt).?;
    try testing.expect(try stmt.resolveUsing(0) == null);
    try testing.expect(try stmt.resolveUsing(2) == null);
    for (0..2) |_| {
        const expr = (try stmt.resolveUsing(1)).?;
        try testing.expect(try expr.typeOid() == .int4);
        var count: Count = .{};
        try testing.expect(!try expr.walk(&count));
        try testing.expectEqual(1, count.calls);
    }
    const plain = try statement("ALTER TABLE absent ALTER COLUMN id TYPE bigint");
    try testing.expect(try plain.cast(pguana.AlterTableStmt).?.resolveUsing(0) == null);
}

fn testAlterTable() !void {
    const attach_node = try statement(
        "ALTER TABLE app.orders ATTACH PARTITION app.orders_2025 " ++
            "FOR VALUES FROM ('2025-01-01') TO ('2026-01-01')",
    );
    const attach = attach_node.cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    try expectRelation(try attach.relation(), "app", "orders");
    try testing.expect(!attach.missingOk());
    var attach_commands = (try attach.commands()).iterator();
    const attach_cmd = attach_commands.next() orelse return error.ExpectedCommand;
    try testing.expect(attach_commands.next() == null);
    try testing.expectEqual(pguana.AlterTableAction.attach_partition, attach_cmd.action());
    try testing.expect(attach_cmd.name() == null);
    try testing.expect(attach_cmd.columnDef() == null);
    try testing.expect(attach_cmd.constraint() == null);
    try testing.expect(attach_cmd.parent() == null);
    try testing.expect(attach_cmd.definition() != null);
    const partition_cmd = attach_cmd.partition() orelse return error.ExpectedPartitionCmd;
    try expectRelation(try partition_cmd.relation(), "app", "orders_2025");
    try testing.expect(!partition_cmd.concurrent());
    const attach_bound = partition_cmd.bound() orelse return error.ExpectedPartitionBound;
    try testing.expectEqual(pguana.PartitionStrategy.range, attach_bound.strategy());
    var attach_lower = (try attach_bound.lowerDatums()).iterator();
    const attach_lower_node = attach_lower.next() orelse return error.ExpectedLowerBound;
    try testing.expectEqualStrings("2025-01-01", (try literalText(attach_lower_node)).?);
    var attach_upper = (try attach_bound.upperDatums()).iterator();
    const attach_upper_node = attach_upper.next() orelse return error.ExpectedUpperBound;
    try testing.expectEqualStrings("2026-01-01", (try literalText(attach_upper_node)).?);

    const detach_node = try statement(
        "ALTER TABLE app.orders DETACH PARTITION app.orders_2025 CONCURRENTLY",
    );
    const detach = detach_node.cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    var detach_commands = (try detach.commands()).iterator();
    const detach_cmd = detach_commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.detach_partition, detach_cmd.action());
    const detach_partition = detach_cmd.partition() orelse return error.ExpectedPartitionCmd;
    try expectRelation(try detach_partition.relation(), "app", "orders_2025");
    try testing.expect(detach_partition.concurrent());
    try testing.expect(detach_partition.bound() == null);

    const alter_node = try statement(
        "ALTER TABLE IF EXISTS app.events " ++
            "ALTER COLUMN id TYPE numeric(10,2) USING id::numeric, " ++
            "ALTER COLUMN label SET DEFAULT 'x', " ++
            "ADD COLUMN note text DEFAULT 'n', " ++
            "INHERIT app.base_events, " ++
            "NO INHERIT app.old_events, " ++
            "DROP COLUMN IF EXISTS old",
    );
    const alter = alter_node.cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    try testing.expect(alter.missingOk());
    try testing.expectEqual(pguana.LockMode.access_exclusive, try alter.lockMode());
    const stats = try statement("ALTER TABLE events ALTER COLUMN id SET STATISTICS 50");
    const light = stats.cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    try testing.expectEqual(pguana.LockMode.share_update_exclusive, try light.lockMode());
    var commands = (try alter.commands()).iterator();

    const type_cmd = commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.alter_column_type, type_cmd.action());
    try testing.expectEqualStrings("id", type_cmd.name().?);
    try testing.expect(type_cmd.partition() == null);
    const type_def = type_cmd.columnDef() orelse return error.ExpectedColumnDef;
    try testing.expectEqualStrings("pg_catalog.numeric", try typeText(type_def.typeName().?));
    const using = type_def.rawDefault() orelse return error.ExpectedUsing;
    try testing.expect(using.tag() == .type_cast);

    const default_cmd = commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.column_default, default_cmd.action());
    try testing.expectEqualStrings("label", default_cmd.name().?);
    try testing.expect(default_cmd.columnDef() == null);
    const default_expr = default_cmd.definition() orelse return error.ExpectedDefault;
    try testing.expectEqualStrings("x", (try literalText(default_expr)).?);

    const add_cmd = commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.add_column, add_cmd.action());
    try testing.expect(add_cmd.name() == null);
    const add_def = add_cmd.columnDef() orelse return error.ExpectedColumnDef;
    try testing.expectEqualStrings("note", try add_def.name());
    try testing.expectEqualStrings("n", (try columnDefaultLiteral(add_def)).?);

    const inherit_cmd = commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.add_inherit, inherit_cmd.action());
    try expectRelation(inherit_cmd.parent().?, "app", "base_events");

    const noinherit_cmd = commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.drop_inherit, noinherit_cmd.action());
    try expectRelation(noinherit_cmd.parent().?, "app", "old_events");

    const drop_cmd = commands.next() orelse return error.ExpectedCommand;
    try testing.expectEqual(pguana.AlterTableAction.drop_column, drop_cmd.action());
    try testing.expectEqualStrings("old", drop_cmd.name().?);
    try testing.expect(drop_cmd.missingOk());
    try testing.expect(drop_cmd.definition() == null);
    try testing.expect(drop_cmd.parent() == null);
    try testing.expect(commands.next() == null);
}

fn testAlterTableDetails() !void {
    const table = (try statement("ALTER TABLE app.events ADD COLUMN x int4"))
        .cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    try testing.expect(table.objectType() == .table);
    try testing.expect((try table.relation()).inherits());

    const only = (try statement("ALTER TABLE ONLY app.events ADD COLUMN x int4"))
        .cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    try testing.expect(!(try only.relation()).inherits());

    const star = (try statement("ALTER TABLE app.events * ADD COLUMN x int4"))
        .cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    try testing.expect((try star.relation()).inherits());

    const kinds = [_]struct {
        sql: []const u8,
        kind: pguana.ObjectType,
    }{
        .{ .sql = "ALTER INDEX app.events_idx SET (fillfactor = 90)", .kind = .index },
        .{
            .sql = "ALTER VIEW app.events_view SET (security_barrier = true)",
            .kind = .view,
        },
        .{
            .sql = "ALTER MATERIALIZED VIEW app.events_mat SET (fillfactor = 90)",
            .kind = .matview,
        },
        .{
            .sql = "ALTER SEQUENCE app.events_seq SET (fillfactor = 90)",
            .kind = .sequence,
        },
        .{
            .sql = "ALTER FOREIGN TABLE app.events_ft ADD COLUMN x int4",
            .kind = .foreign_table,
        },
        .{
            .sql = "ALTER TYPE public.mood ADD ATTRIBUTE extra int4",
            .kind = .type,
        },
    };
    for (kinds) |case| {
        const alter = (try statement(case.sql)).cast(pguana.AlterTableStmt) orelse
            return error.ExpectedAlterTable;
        try testing.expectEqual(case.kind, alter.objectType());
    }

    const existing = (try statement(
        "ALTER TABLE app.events ADD CONSTRAINT events_pk PRIMARY KEY USING INDEX events_idx",
    )).cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    const command = (try existing.commands()).get(0) orelse return error.ExpectedCommand;
    const primary = command.constraint() orelse return error.ExpectedConstraint;
    try testing.expect(primary.kind() == .primary);
    try testing.expectEqualStrings("events_pk", primary.name().?);
    try testing.expectEqualStrings("events_idx", primary.existingIndex().?);

    const check = (try statement(
        "ALTER TABLE app.events ADD CONSTRAINT events_check CHECK (id > 0)",
    )).cast(pguana.AlterTableStmt) orelse return error.ExpectedAlterTable;
    const check_cmd = (try check.commands()).get(0) orelse return error.ExpectedCommand;
    try testing.expect(check_cmd.constraint().?.existingIndex() == null);
}

fn testDropStmt() !void {
    const table_node = try statement("DROP TABLE IF EXISTS app.events, other CASCADE");
    const table = table_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(table.objectType() == .table);
    try testing.expect(table.behavior() == .cascade);
    try testing.expect(table.missingOk());
    try testing.expect(!table.concurrently());
    const table_targets = try table.targets();
    try testing.expectEqual(@as(usize, 2), table_targets.len());
    const first = (try table_targets.get(0)) orelse return error.MissingTarget;
    try testing.expect(first.kind == .table);
    const first_name = switch (first.target) {
        .name => |name| name,
        else => return error.ExpectedName,
    };
    try expectNameParts(first_name, &.{ "app", "events" });
    const first_qualified = first_name.qualifiedName() orelse return error.ExpectedQualifiedName;
    try testing.expectEqualStrings("app", first_qualified.schemaName().?);
    try testing.expectEqualStrings("events", first_qualified.objectName());
    const second = (try table_targets.get(1)) orelse return error.MissingTarget;
    const second_name = switch (second.target) {
        .name => |name| name,
        else => return error.ExpectedName,
    };
    try expectNameParts(second_name, &.{"other"});
    try testing.expect(second_name.qualifiedName().?.schemaName() == null);
    try testing.expect(try table_targets.get(2) == null);
    var count: usize = 0;
    var iterator = table_targets.iterator();
    while (try iterator.next()) |_| : (count += 1) {}
    try testing.expectEqual(@as(usize, 2), count);

    const schema_node = try statement("DROP SCHEMA IF EXISTS demo, \"Mixed.Case\" RESTRICT");
    const schema = schema_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(schema.objectType() == .schema);
    try testing.expect(schema.behavior() == .restrict);
    try testing.expect(schema.missingOk());
    const schema_targets = try schema.targets();
    const plain = (try schema_targets.get(0)) orelse return error.MissingTarget;
    try testing.expect(plain.kind == .schema);
    const plain_name = switch (plain.target) {
        .name => |name| name,
        else => return error.ExpectedName,
    };
    try expectNameParts(plain_name, &.{"demo"});
    try testing.expect(plain_name.qualifiedName().?.schemaName() == null);
    const quoted = (try schema_targets.get(1)) orelse return error.MissingTarget;
    const quoted_name = switch (quoted.target) {
        .name => |name| name,
        else => return error.ExpectedName,
    };
    try expectNameParts(quoted_name, &.{"Mixed.Case"});
    try testing.expect(quoted_name.qualifiedName().?.schemaName() == null);
    try testing.expectEqualStrings("Mixed.Case", quoted_name.qualifiedName().?.objectName());

    const index_node = try statement("DROP INDEX CONCURRENTLY IF EXISTS app.events_idx");
    const index = index_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(index.objectType() == .index);
    try testing.expect(index.concurrently());
    try testing.expect(index.missingOk());
    try testing.expect(index.behavior() == .restrict);
    const index_target = (try (try index.targets()).get(0)) orelse return error.MissingTarget;
    const index_name = switch (index_target.target) {
        .name => |name| name,
        else => return error.ExpectedName,
    };
    try expectNameParts(index_name, &.{ "app", "events_idx" });

    const function_node = try statement("DROP FUNCTION public.demo_fn(int4, text)");
    const function = function_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(function.objectType() == .function);
    const routine_target = (try (try function.targets()).get(0)) orelse
        return error.MissingTarget;
    const routine = switch (routine_target.target) {
        .routine => |value| value,
        else => return error.ExpectedRoutine,
    };
    try expectNameParts(try routine.name(), &.{ "public", "demo_fn" });
    const arguments = try routine.arguments();
    try testing.expectEqual(@as(usize, 2), arguments.len());
    try expectTypeName(arguments.get(0).?, "int4");
    try expectTypeName(arguments.get(1).?, "text");

    const type_node = try statement("DROP TYPE public.mood");
    const type_drop = type_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(type_drop.objectType() == .type);
    const type_target = (try (try type_drop.targets()).get(0)) orelse return error.MissingTarget;
    const type_name = switch (type_target.target) {
        .type_name => |value| value,
        else => return error.ExpectedTypeName,
    };
    try expectTypeName(type_name, "public.mood");

    const opclass_node = try statement("DROP OPERATOR CLASS public.demo_ops USING btree");
    const opclass_drop = opclass_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(opclass_drop.objectType() == .opclass);
    const opclass_target = (try (try opclass_drop.targets()).get(0)) orelse
        return error.MissingTarget;
    const access_method = switch (opclass_target.target) {
        .access_method => |value| value,
        else => return error.ExpectedAccessMethod,
    };
    try testing.expectEqualStrings("btree", access_method.method);
    try expectNameParts(access_method.name, &.{ "public", "demo_ops" });

    const cast_node = try statement("DROP CAST (int4 AS text)");
    const cast_drop = cast_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(cast_drop.objectType() == .cast);
    const cast_target = (try (try cast_drop.targets()).get(0)) orelse return error.MissingTarget;
    const cast = switch (cast_target.target) {
        .cast => |value| value,
        else => return error.ExpectedCast,
    };
    try expectTypeName(cast.source, "int4");
    try expectTypeName(cast.target, "text");

    const transform_node = try statement("DROP TRANSFORM FOR public.mood LANGUAGE plpgsql");
    const transform_drop = transform_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(transform_drop.objectType() == .transform);
    const transform_target = (try (try transform_drop.targets()).get(0)) orelse
        return error.MissingTarget;
    const transform = switch (transform_target.target) {
        .transform => |value| value,
        else => return error.ExpectedTransform,
    };
    try expectTypeName(transform.type_name, "public.mood");
    try testing.expectEqualStrings("plpgsql", transform.language);

    const trigger_node = try statement("DROP TRIGGER audit_trg ON app.events");
    const trigger = trigger_node.cast(pguana.DropStmt) orelse return error.ExpectedDrop;
    try testing.expect(trigger.objectType() == .trigger);
    const trigger_target = (try (try trigger.targets()).get(0)) orelse return error.MissingTarget;
    const trigger_name = switch (trigger_target.target) {
        .name => |name| name,
        else => return error.ExpectedName,
    };
    try expectNameParts(trigger_name, &.{ "app", "events", "audit_trg" });
}

fn testVacuumStmt() !void {
    const vacuum_node = try statement(
        "VACUUM (FULL, FREEZE, VERBOSE, ANALYZE) app.events (id, label), app.other",
    );
    const vacuum = vacuum_node.cast(pguana.VacuumStmt) orelse return error.ExpectedVacuum;
    try testing.expect(vacuum.isVacuum());
    const options = try vacuum.options();
    try testing.expectEqual(@as(usize, 4), options.len());
    try testing.expect(try (try options.find("full")).?.boolean());
    try testing.expect(try (try options.find("freeze")).?.boolean());
    try testing.expect(try (try options.find("verbose")).?.boolean());
    try testing.expect(try (try options.find("analyze")).?.boolean());
    const relations = try vacuum.relations();
    try testing.expectEqual(@as(usize, 2), relations.len());
    const first = relations.get(0) orelse return error.MissingRelation;
    try expectRelation(first.relation().?, "app", "events");
    try testing.expect(first.oid() == null);
    const columns = try first.columns();
    try testing.expectEqual(@as(usize, 2), columns.len());
    try testing.expectEqualStrings("id", try columns.get(0).?.name());
    try testing.expectEqualStrings("label", try columns.get(1).?.name());
    const second = relations.get(1) orelse return error.MissingRelation;
    try expectRelation(second.relation().?, "app", "other");
    try testing.expect((try second.columns()).isEmpty());

    const only_node = try statement("VACUUM ONLY app.events");
    const only = only_node.cast(pguana.VacuumStmt) orelse return error.ExpectedVacuum;
    const only_relation = (try only.relations()).get(0) orelse return error.MissingRelation;
    try testing.expect(!only_relation.relation().?.inherits());

    const analyze_node = try statement("ANALYZE VERBOSE app.events (id)");
    const analyze = analyze_node.cast(pguana.VacuumStmt) orelse return error.ExpectedVacuum;
    try testing.expect(!analyze.isVacuum());
    try testing.expect(try (try (try analyze.options()).find("verbose")).?.boolean());
    const analyze_relations = try analyze.relations();
    try testing.expectEqual(@as(usize, 1), analyze_relations.len());
    const analyze_relation = analyze_relations.get(0) orelse return error.MissingRelation;
    try expectRelation(analyze_relation.relation().?, "app", "events");
    const analyze_columns = try analyze_relation.columns();
    try testing.expectEqual(@as(usize, 1), analyze_columns.len());
    try testing.expectEqualStrings("id", try analyze_columns.get(0).?.name());

    const bare_node = try statement("VACUUM");
    const bare = bare_node.cast(pguana.VacuumStmt) orelse return error.ExpectedVacuum;
    try testing.expect(bare.isVacuum());
    try testing.expect((try bare.options()).isEmpty());
    try testing.expect((try bare.relations()).isEmpty());
}

fn testReindexStmt() !void {
    const index_node = try statement("REINDEX INDEX CONCURRENTLY app.events_idx");
    const index = index_node.cast(pguana.ReindexStmt) orelse return error.ExpectedReindex;
    try testing.expect(index.kind() == .index);
    try expectRelation(index.relation().?, "app", "events_idx");
    try testing.expect(index.name() == null);
    try testing.expect(try index.concurrently());
    const index_options = try index.options();
    try testing.expectEqual(@as(usize, 1), index_options.len());
    try testing.expectEqualStrings("concurrently", try (index_options.get(0).?).name());

    const repeated = try statement("REINDEX (concurrently false) INDEX CONCURRENTLY app.idx");
    const last = repeated.cast(pguana.ReindexStmt) orelse return error.ExpectedReindex;
    try testing.expect(try last.concurrently());

    const table_node = try statement("REINDEX (VERBOSE) TABLE app.events");
    const table = table_node.cast(pguana.ReindexStmt) orelse return error.ExpectedReindex;
    try testing.expect(table.kind() == .table);
    try expectRelation(table.relation().?, "app", "events");
    try testing.expect(table.name() == null);
    try testing.expect(!try table.concurrently());
    const table_options = try table.options();
    try testing.expectEqual(@as(usize, 1), table_options.len());
    try testing.expectEqualStrings("verbose", try (table_options.get(0).?).name());

    const schema_node = try statement("REINDEX SCHEMA app");
    const schema = schema_node.cast(pguana.ReindexStmt) orelse return error.ExpectedReindex;
    try testing.expect(schema.kind() == .schema);
    try testing.expect(schema.relation() == null);
    try testing.expectEqualStrings("app", schema.name().?);
    try testing.expect((try schema.options()).isEmpty());
    try testing.expect(!try schema.concurrently());

    const database_node = try statement("REINDEX DATABASE appdb");
    const database = database_node.cast(pguana.ReindexStmt) orelse return error.ExpectedReindex;
    try testing.expect(database.kind() == .database);
    try testing.expect(database.relation() == null);
    try testing.expectEqualStrings("appdb", database.name().?);

    const system_node = try statement("REINDEX SYSTEM");
    const system = system_node.cast(pguana.ReindexStmt) orelse return error.ExpectedReindex;
    try testing.expect(system.kind() == .system);
    try testing.expect(system.relation() == null);
    try testing.expect(system.name() == null);
}

fn testRefreshMatView() !void {
    const plain_node = try statement("REFRESH MATERIALIZED VIEW app.metrics");
    const plain = plain_node.cast(pguana.RefreshMatViewStmt) orelse
        return error.ExpectedRefreshMatView;
    try expectRelation(try plain.relation(), "app", "metrics");
    try testing.expect(!plain.concurrently());
    try testing.expect(!plain.skipData());

    const concurrent_node = try statement(
        "REFRESH MATERIALIZED VIEW CONCURRENTLY app.metrics WITH NO DATA",
    );
    const concurrent = concurrent_node.cast(pguana.RefreshMatViewStmt) orelse
        return error.ExpectedRefreshMatView;
    try expectRelation(try concurrent.relation(), "app", "metrics");
    try testing.expect(concurrent.concurrently());
    try testing.expect(concurrent.skipData());
}

fn testDdlTargets() !void {
    try testing.expectEqualStrings(
        "app.events",
        (try ddlTarget("CREATE TABLE app.events (id int4)")).?,
    );
    try testing.expectEqualStrings(
        "app.events",
        (try ddlTarget("ALTER TABLE app.events ADD COLUMN x int4")).?,
    );
    try testing.expectEqualStrings(
        "app.events",
        (try ddlTarget("CREATE INDEX events_idx ON app.events (id)")).?,
    );
    try testing.expectEqualStrings(
        "app.events",
        (try ddlTarget(
            "CREATE TRIGGER events_trg BEFORE INSERT ON app.events " ++
                "FOR EACH ROW EXECUTE FUNCTION app.trigger_fn()",
        )).?,
    );
    try testing.expectEqualStrings(
        "app.events",
        (try ddlTarget("CREATE POLICY events_policy ON app.events FOR SELECT USING (true)")).?,
    );
    try testing.expectEqualStrings(
        "app.events",
        (try ddlTarget("ALTER POLICY events_policy ON app.events USING (true)")).?,
    );
    try testing.expectEqualStrings("events", (try ddlTarget("CREATE TABLE events (id int4)")).?);
    try testing.expect((try ddlTarget("SELECT 1")) == null);

    const index_node = try statement(
        "CREATE INDEX events_idx ON app.events (id) WITH (fillfactor = 90)",
    );
    const index = index_node.cast(pguana.IndexStmt) orelse return error.ExpectedIndex;
    try testing.expectEqual(pguana.LockMode.share, index.lockMode());
    const online = try statement("CREATE INDEX CONCURRENTLY events_idx ON app.events (id)");
    const concurrent = online.cast(pguana.IndexStmt) orelse return error.ExpectedIndex;
    try testing.expect(concurrent.concurrently());
    try testing.expectEqual(pguana.LockMode.share_update_exclusive, concurrent.lockMode());
    try expectRelation(try index.relation(), "app", "events");
    const index_options = try index.options();
    const fillfactor = (try index_options.find("fillfactor")) orelse return error.MissingOption;
    try testing.expectEqualStrings("90", try fillfactor.string());

    const trigger_node = try statement(
        "CREATE TRIGGER events_trg BEFORE INSERT ON app.events " ++
            "FOR EACH ROW EXECUTE FUNCTION app.trigger_fn()",
    );
    const trigger = trigger_node.cast(pguana.CreateTrigStmt) orelse return error.ExpectedTrigger;
    try expectRelation(try trigger.relation(), "app", "events");
    const policy_node = try statement(
        "CREATE POLICY events_policy ON app.events FOR SELECT USING (true)",
    );
    const policy = policy_node.cast(pguana.CreatePolicyStmt) orelse return error.ExpectedPolicy;
    try expectRelation(try policy.relation(), "app", "events");
    const alter_policy_node = try statement(
        "ALTER POLICY events_policy ON app.events USING (true)",
    );
    const alter_policy = alter_policy_node.cast(pguana.AlterPolicyStmt) orelse
        return error.ExpectedPolicy;
    try expectRelation(try alter_policy.relation(), "app", "events");
    try testing.expect((try statement("SELECT 1")).cast(pguana.CreateStmt) == null);
}

fn testCreatePublication() !void {
    const sql = "CREATE PUBLICATION app_pub " ++
        "FOR TABLE app.events (id, label) WHERE (id > 0), app.other, " ++
        "TABLES IN SCHEMA analytics, CURRENT_SCHEMA " ++
        "WITH (publish = 'insert, update', publish_via_partition_root = true)";
    const create = try createPublication(sql);
    try testing.expectEqualStrings("app_pub", try create.name());
    const targets = try create.targets();
    try testing.expectEqual(@as(usize, 4), targets.len());
    const events = targets.get(0) orelse return error.MissingTarget;
    try testing.expect(events.kind() == .table);
    const events_table = events.table() orelse return error.MissingTable;
    try expectRelation(try events_table.relation(), "app", "events");
    const columns = try events_table.columns();
    try testing.expectEqual(@as(usize, 2), columns.len());
    try testing.expectEqualStrings("id", try columns.get(0).?.name());
    try testing.expectEqualStrings("label", try columns.get(1).?.name());
    try testing.expect(events_table.whereClause() != null);
    const other = (targets.get(1) orelse return error.MissingTarget).table().?;
    try expectRelation(try other.relation(), "app", "other");
    const schema = targets.get(2) orelse return error.MissingTarget;
    try testing.expectEqualStrings("analytics", schema.name().?);
    const current = targets.get(3) orelse return error.MissingTarget;
    try testing.expect(current.kind() == .current_schema);
    const options = try create.options();
    try testing.expectEqualStrings("insert, update", try (try options.find("publish")).?.string());
    try testing.expect(try (try options.find("publish_via_partition_root")).?.boolean());
    const all = try createPublication("CREATE PUBLICATION every FOR ALL TABLES");
    try testing.expect(all.forAllTables());
    if (pguana.pg_version >= 190000) {
        const pg19 = try createPublication(
            "CREATE PUBLICATION modern FOR ALL TABLES EXCEPT (TABLE app.audit), ALL SEQUENCES",
        );
        try testing.expect(pg19.forAllSequences());
        const excluded = (try pg19.targets()).get(0) orelse return error.MissingTarget;
        try testing.expect(excluded.kind() == .except_table);
        try expectRelation(try excluded.table().?.relation(), "app", "audit");
        try testing.expect(excluded.table().?.isExcept());
    }
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const n = (try conn.queryOne(i64, "SELECT count(*) FROM publication_targets($1)", .{sql})).?;
    try testing.expectEqual(@as(i64, 4), n);
}

fn testAlterPublication() !void {
    const add = try alterPublication("ALTER PUBLICATION app_pub ADD TABLE app.events (id)");
    try testing.expect(add.action() == .add);
    const target = (try add.targets()).get(0) orelse return error.MissingTarget;
    try expectRelation(try target.table().?.relation(), "app", "events");
    const drop = try alterPublication("ALTER PUBLICATION p DROP TABLE t");
    try testing.expect(drop.action() == .drop);
    try testing.expect((try alterPublication("ALTER PUBLICATION p SET TABLE t")).action() == .set);
    const options = try alterPublication("ALTER PUBLICATION p SET (publish = 'truncate')");
    try testing.expect(options.action() == .set);
    try testing.expect((try options.targets()).isEmpty());
    const publish = try (try options.options()).find("publish");
    try testing.expectEqualStrings("truncate", try publish.?.string());
    if (pguana.pg_version >= 190000) {
        const sequences = try alterPublication("ALTER PUBLICATION p SET ALL SEQUENCES");
        try testing.expect(sequences.forAllSequences());
        const except = try alterPublication(
            "ALTER PUBLICATION p SET ALL TABLES EXCEPT (TABLE app.audit)",
        );
        try testing.expect(except.forAllTables());
        const excluded = (try except.targets()).get(0) orelse return error.MissingTarget;
        try testing.expect(excluded.table().?.isExcept());
    }
}

fn testCreateEventTrigger() !void {
    const sql = "CREATE EVENT TRIGGER audit_ddl ON ddl_command_end " ++
        "WHEN TAG IN ('CREATE TABLE', 'ALTER TABLE') " ++
        "EXECUTE FUNCTION app.log_ddl()";
    const node = try statement(sql);
    const create = node.cast(pguana.CreateEventTrigStmt) orelse
        return error.ExpectedEventTrigger;
    try testing.expectEqualStrings("audit_ddl", try create.name());
    try testing.expectEqualStrings("ddl_command_end", try create.eventName());
    try expectNameParts(try create.functionName(), &.{ "app", "log_ddl" });
    const when = try create.whenClause();
    try testing.expectEqual(@as(usize, 1), when.len());
    const tag_filter = when.get(0) orelse return error.MissingFilter;
    try testing.expectEqualStrings("tag", try tag_filter.name());
    try expectNameParts(try tag_filter.qualifiedName(), &.{ "CREATE TABLE", "ALTER TABLE" });
    const plain = (try statement(
        "CREATE EVENT TRIGGER login_watch ON login EXECUTE PROCEDURE app.watch_login()",
    )).cast(pguana.CreateEventTrigStmt) orelse return error.ExpectedEventTrigger;
    try testing.expect((try plain.whenClause()).isEmpty());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(
        EventTriggerRow,
        "SELECT * FROM event_triggers($1)",
        .{sql},
    );
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("audit_ddl", rows[0].name);
    try testing.expectEqualStrings("ddl_command_end", rows[0].event);
    try testing.expectEqualStrings("app.log_ddl", rows[0].function_name);
    try testing.expectEqualStrings("CREATE TABLE,ALTER TABLE", rows[0].tags.?);
}

fn testCreateRule() !void {
    const sql = "CREATE OR REPLACE RULE log_update AS ON UPDATE TO app.accounts " ++
        "WHERE NEW.balance <> OLD.balance DO INSTEAD " ++
        "(UPDATE app.totals SET n = n + 1; NOTIFY app_accounts)";
    const node = try statement(sql);
    const rule = node.cast(pguana.RuleStmt) orelse return error.ExpectedRule;
    try expectRelation(try rule.relation(), "app", "accounts");
    try testing.expectEqualStrings("log_update", try rule.name());
    try testing.expect(rule.event() == .update);
    try testing.expect(rule.hasWhereClause());
    try testing.expect(rule.whereClause() != null);
    try testing.expect(rule.instead());
    try testing.expect(rule.replace());
    const actions = try rule.actions();
    try testing.expectEqual(@as(usize, 2), actions.len());
    const first = actions.get(0) orelse return error.MissingAction;
    try testing.expect(first.tag() == .update);
    const second = actions.get(1) orelse return error.MissingAction;
    try testing.expect(second.tag() == .notify);
    const plain = (try statement(
        "CREATE RULE no_delete AS ON DELETE TO app.accounts DO ALSO NOTHING",
    )).cast(pguana.RuleStmt) orelse return error.ExpectedRule;
    try testing.expect(plain.event() == .delete);
    try testing.expect(!plain.hasWhereClause());
    try testing.expect(plain.whereClause() == null);
    try testing.expect(!plain.instead());
    try testing.expect(!plain.replace());
    try testing.expect((try plain.actions()).isEmpty());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(RuleRow, "SELECT * FROM rules($1)", .{sql});
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("app.accounts", rows[0].relation);
    try testing.expectEqualStrings("log_update", rows[0].name);
    try testing.expectEqualStrings("update", rows[0].event);
    try testing.expect(rows[0].instead);
    try testing.expect(rows[0].replace);
    try testing.expect(rows[0].has_where);
    try testing.expectEqual(@as(i64, 2), rows[0].action_count);
}

fn testCreateStatistics() !void {
    const sql = "CREATE STATISTICS IF NOT EXISTS app.account_stats " ++
        "(ndistinct, dependencies, mcv) ON id, (lower(label)) FROM app.accounts";
    const node = try statement(sql);
    const create = node.cast(pguana.CreateStatsStmt) orelse return error.ExpectedStats;
    try expectNameParts(try create.name(), &.{ "app", "account_stats" });
    try testing.expect(create.ifNotExists());
    try testing.expect(!create.transformed());
    try testing.expect(create.comment() == null);
    try testing.expect(create.owner() == null);
    try expectNameParts(
        try create.statTypes(),
        &.{ "ndistinct", "dependencies", "mcv" },
    );
    const elements = try create.expressions();
    try testing.expectEqual(@as(usize, 2), elements.len());
    const column = elements.get(0) orelse return error.MissingElement;
    try testing.expectEqualStrings("id", column.name().?);
    try testing.expect(column.expression() == null);
    const expression = elements.get(1) orelse return error.MissingElement;
    try testing.expect(expression.name() == null);
    try testing.expect(expression.expression() != null);
    const relations = try create.relations();
    try testing.expectEqual(@as(usize, 1), relations.len());
    try expectRelation(relations.get(0).?, "app", "accounts");
    const anon = (try statement("CREATE STATISTICS ON id, label FROM app.accounts"))
        .cast(pguana.CreateStatsStmt) orelse return error.ExpectedStats;
    try testing.expect((try anon.name()).isEmpty());
    try testing.expect((try anon.statTypes()).isEmpty());
    try testing.expect(!anon.ifNotExists());
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(
        StatisticsRow,
        "SELECT * FROM statistics_objects($1)",
        .{sql},
    );
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("app.account_stats", rows[0].name.?);
    try testing.expectEqualStrings("ndistinct,dependencies,mcv", rows[0].kinds.?);
    try testing.expectEqualStrings("id,(expression)", rows[0].elements.?);
    try testing.expectEqualStrings("app.accounts", rows[0].relations);
    try testing.expect(rows[0].if_not_exists);
}

fn testDdlHelpers() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const target = (try conn.queryOne(
        []const u8,
        "SELECT ddl_target($1)",
        .{"CREATE INDEX app_events_idx ON app.events (id)"},
    )).?;
    try testing.expectEqualStrings("app.events", target);
    const sql = "CREATE TABLE app.measure (id int4 DEFAULT 1, label text DEFAULT 'hi')";
    var rows = try conn.query(
        "SELECT table_name, column_name, type_name, default_literal " ++
            "FROM table_columns($1) ORDER BY column_name",
        .{sql},
    );
    var count: usize = 0;
    while (rows.next()) : (count += 1) {
        const row = rows.row();
        if (count == 0) {
            try testing.expectEqualStrings("app.measure", try row.get([]const u8, 0));
            try testing.expectEqualStrings("id", try row.get([]const u8, 1));
            try testing.expectEqualStrings("int4", try row.get([]const u8, 2));
            try testing.expectEqualStrings("1", (try row.get(?[]const u8, 3)).?);
        } else if (count == 1) {
            try testing.expectEqualStrings("app.measure", try row.get([]const u8, 0));
            try testing.expectEqualStrings("label", try row.get([]const u8, 1));
            try testing.expectEqualStrings("text", try row.get([]const u8, 2));
            try testing.expectEqualStrings("hi", (try row.get(?[]const u8, 3)).?);
        } else {
            return error.UnexpectedRow;
        }
    }
    try testing.expectEqual(@as(usize, 2), count);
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
