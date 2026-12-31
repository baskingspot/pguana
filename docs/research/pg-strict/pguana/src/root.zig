//! pg_strict: a pguana port of spa5k/pg_strict (pgrx).
//! Blocks UPDATE and DELETE statements that have no WHERE clause.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");
const c = pguana.c;

const Operation = enum {
    update,
    delete,

    fn sqlName(self: Operation) []const u8 {
        return switch (self) {
            .update => "UPDATE",
            .delete => "DELETE",
        };
    }
};

const StrictMode = enum { off, warn, on };

const update_mode = pguana.guc.enumType(StrictMode, .{
    .name = "pg_strict.require_where_on_update",
    .short = "Mode for requiring WHERE clause on UPDATE statements.",
    .long = "Controls how pg_strict handles UPDATE statements without WHERE clauses.",
    .values = &.{ .off, .warn, .on },
    .default = .off,
});

const delete_mode = pguana.guc.enumType(StrictMode, .{
    .name = "pg_strict.require_where_on_delete",
    .short = "Mode for requiring WHERE clause on DELETE statements.",
    .long = "Controls how pg_strict handles DELETE statements without WHERE clauses.",
    .values = &.{ .off, .warn, .on },
    .default = .off,
});

pub const extension = pguana.extension(.{
    .gucs = .{
        .require_where_on_update = update_mode,
        .require_where_on_delete = delete_mode,
    },
    .functions = .{
        .pg_strict_version = pguana.function(version, .{}),
        .pg_strict_check_where_clause = pguana.function(checkWhereClause, .{
            .args = .{ "query", "stmt_type" },
        }),
        .pg_strict_validate_update = pguana.function(validateUpdate, .{
            .args = .{"query"},
        }),
        .pg_strict_validate_delete = pguana.function(validateDelete, .{
            .args = .{"query"},
        }),
        .pg_strict_config = pguana.function(config, .{}),
        .pg_strict_set_update_mode = pguana.function(setUpdateMode, .{
            .args = .{"mode"},
        }),
        .pg_strict_set_delete_mode = pguana.function(setDeleteMode, .{
            .args = .{"mode"},
        }),
        .pg_strict_enable_update = pguana.function(enableUpdate, .{}),
        .pg_strict_enable_delete = pguana.function(enableDelete, .{}),
        .pg_strict_disable_update = pguana.function(disableUpdate, .{}),
        .pg_strict_disable_delete = pguana.function(disableDelete, .{}),
        .pg_strict_warn_update = pguana.function(warnUpdate, .{}),
        .pg_strict_warn_delete = pguana.function(warnDelete, .{}),
    },
    .init = init,
    .fini = fini,
});

fn init() void {
    pguana.hooks.post_parse_analyze.set(postParseAnalyzeHook);
}

fn fini() void {
    pguana.hooks.post_parse_analyze.remove();
}

fn postParseAnalyzeHook(args: *const pguana.hooks.post_parse_analyze.Args) void {
    args.next();
    const update = update_mode.get();
    const delete = delete_mode.get();
    if (update == .off and delete == .off) return;
    const operation: Operation = switch (args.commandType() orelse return) {
        .delete => .delete,
        .update => .update,
        else => return,
    };
    if (args.hasWhereClause()) return;
    const mode = switch (operation) {
        .update => update,
        .delete => delete,
    };
    const message = violationMessage(operation, true);
    switch (mode) {
        .on => pguana.err.fail(.raise_exception, message, .{}),
        .warn => pguana.log.warning("{s}", .{message}),
        .off => {},
    }
}

fn violationMessage(operation: Operation, comptime with_prefix: bool) []const u8 {
    return switch (operation) {
        .update => if (with_prefix)
            "pg_strict: UPDATE statement without WHERE clause detected. This operation would affect all rows in the table."
        else
            "UPDATE statement without WHERE clause detected. This operation would affect all rows in the table.",
        .delete => if (with_prefix)
            "pg_strict: DELETE statement without WHERE clause detected. This operation would affect all rows in the table."
        else
            "DELETE statement without WHERE clause detected. This operation would affect all rows in the table.",
    };
}

fn version() []const u8 {
    return "1.1.0";
}

fn checkWhereClause(query: []const u8, stmt_type: []const u8) bool {
    const operation = parseOperation(stmt_type) orelse return false;
    const has = hasWhereClause(query, operation) catch return false;
    return has orelse false;
}

fn validateUpdate(query: []const u8) !bool {
    return validateOperation(query, .update);
}

fn validateDelete(query: []const u8) !bool {
    return validateOperation(query, .delete);
}

fn validateOperation(query: []const u8, operation: Operation) !bool {
    const has = (try hasWhereClause(query, operation)) orelse {
        return pguana.err.raiseFmt(
            .raise_exception,
            "Failed to parse {s} query.",
            .{operation.sqlName()},
        );
    };
    if (!has) {
        return pguana.err.raise(.raise_exception, violationMessage(operation, false), .{});
    }
    return true;
}

const ConfigRow = struct {
    setting: []const u8,
    current_value: []const u8,
    description: []const u8,
};

fn config() !pguana.Table(ConfigRow) {
    const rows = try pguana.allocator.alloc(ConfigRow, 2);
    rows[0] = .{
        .setting = "require_where_on_update",
        .current_value = modeName(update_mode.get()),
        .description = "Require WHERE clause on UPDATE statements",
    };
    rows[1] = .{
        .setting = "require_where_on_delete",
        .current_value = modeName(delete_mode.get()),
        .description = "Require WHERE clause on DELETE statements",
    };
    return pguana.Table(ConfigRow).fromSlice(rows);
}

fn modeName(mode: StrictMode) []const u8 {
    return switch (mode) {
        .off => "off",
        .warn => "warn",
        .on => "on",
    };
}

fn setUpdateMode(mode: []const u8) bool {
    return setMode("pg_strict.require_where_on_update", mode);
}

fn setDeleteMode(mode: []const u8) bool {
    return setMode("pg_strict.require_where_on_delete", mode);
}

fn enableUpdate() bool {
    return setMode("pg_strict.require_where_on_update", "on");
}

fn enableDelete() bool {
    return setMode("pg_strict.require_where_on_delete", "on");
}

fn disableUpdate() bool {
    return setMode("pg_strict.require_where_on_update", "off");
}

fn disableDelete() bool {
    return setMode("pg_strict.require_where_on_delete", "off");
}

fn warnUpdate() bool {
    return setMode("pg_strict.require_where_on_update", "warn");
}

fn warnDelete() bool {
    return setMode("pg_strict.require_where_on_delete", "warn");
}

fn setMode(guc_name: []const u8, mode: []const u8) bool {
    const trimmed = std.mem.trim(u8, mode, " \t\r\n");
    const normalized: []const u8 = if (std.ascii.eqlIgnoreCase(trimmed, "off"))
        "off"
    else if (std.ascii.eqlIgnoreCase(trimmed, "warn"))
        "warn"
    else if (std.ascii.eqlIgnoreCase(trimmed, "on"))
        "on"
    else {
        pguana.log.warning("Invalid mode '{s}'. Use 'off', 'warn', or 'on'.", .{mode});
        return false;
    };
    const sql = pguana.allocator.print("SET {s} = '{s}'", .{ guc_name, normalized }) catch return false;
    var conn = pguana.spi.connect() catch return false;
    defer conn.finish();
    _ = conn.exec(sql, .{}) catch {
        pguana.err.clear();
        return false;
    };
    return true;
}

fn parseOperation(stmt_type: []const u8) ?Operation {
    const trimmed = std.mem.trim(u8, stmt_type, " \t\r\n\x0b\x0c");
    if (std.ascii.eqlIgnoreCase(trimmed, "update")) return .update;
    if (std.ascii.eqlIgnoreCase(trimmed, "delete")) return .delete;
    return null;
}

/// Return null on a parse error; otherwise whether the query has a WHERE
/// clause on every statement matching `operation` (and false when none
/// matches, matching pg_strict's QueryAnalyzer::has_where_clause).
fn hasWhereClause(query: []const u8, operation: Operation) !?bool {
    if (std.mem.findScalar(u8, query, 0) != null) return null;
    const sql_z = try pguana.allocator.allocSentinel(u8, query.len, 0);
    @memcpy(sql_z, query);
    const raw = pguana.guard.callRecoverable(c.pg_parse_query, .{sql_z.ptr}) catch |e| switch (e) {
        error.PgError => {
            pguana.err.clear();
            return null;
        },
        else => return e,
    };
    if (raw == null) return false;
    const count: usize = @intCast(raw[0].length);
    var saw = false;
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const cell = raw[0].elements[i];
        const ptr = cell.ptr_value orelse continue;
        const raw_stmt: *c.RawStmt = @ptrCast(@alignCast(ptr));
        const stmt_ptr = raw_stmt.stmt orelse continue;
        const node: *c.Node = @ptrCast(@alignCast(stmt_ptr));
        const tag: c_uint = @intCast(node.type);
        if (operation == .update and tag == @as(c_uint, @intCast(c.T_UpdateStmt))) {
            const stmt: *c.UpdateStmt = @ptrCast(@alignCast(node));
            saw = true;
            if (stmt.whereClause == null) return false;
        } else if (operation == .delete and tag == @as(c_uint, @intCast(c.T_DeleteStmt))) {
            const stmt: *c.DeleteStmt = @ptrCast(@alignCast(node));
            saw = true;
            if (stmt.whereClause == null) return false;
        }
    }
    return saw;
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("version and config defaults", testDefaults, .{}),
        pguana.case("validates update and delete queries", testValidate, .{}),
        pguana.case("set mode helpers", testSetMode, .{}),
        pguana.case("rejects UPDATE without WHERE when enabled", testHookUpdate, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "UPDATE statement without WHERE clause",
            },
        }),
        pguana.case("allows UPDATE with WHERE", testHookUpdateWithWhere, .{}),
        pguana.case("rejects DELETE without WHERE when enabled", testHookDelete, .{
            .expect_error = .{
                .sqlstate = .raise_exception,
                .message_contains = "DELETE statement without WHERE clause",
            },
        }),
    },
});

fn testDefaults() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const ver = (try conn.queryOne([]const u8, "SELECT pg_strict_version()", .{})).?;
    try testing.expectEqualStrings("1.1.0", ver);
    const off = (try conn.queryOne([]const u8, "SELECT current_setting('pg_strict.require_where_on_update')", .{})).?;
    try testing.expectEqualStrings("off", off);
    const rows = try conn.queryAs(
        ConfigRow,
        "SELECT setting, current_value, description FROM pg_strict_config()",
        .{},
    );
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("require_where_on_update", rows[0].setting);
    try testing.expectEqualStrings("off", rows[0].current_value);
}

fn testValidate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const no_where = (try conn.queryOne(
        bool,
        "SELECT pg_strict_check_where_clause('UPDATE t SET a = 1', 'update')",
        .{},
    )).?;
    try testing.expect(!no_where);
    const with_where = (try conn.queryOne(
        bool,
        "SELECT pg_strict_check_where_clause('UPDATE t SET a = 1 WHERE id = 1', 'update')",
        .{},
    )).?;
    try testing.expect(with_where);
    const bad = (try conn.queryOne(
        bool,
        "SELECT pg_strict_check_where_clause('not sql', 'update')",
        .{},
    )).?;
    try testing.expect(!bad);
    _ = try conn.exec("SET pg_strict.require_where_on_update = off", .{});
    const validated = (try conn.execRowsOne(
        bool,
        "SELECT pg_strict_validate_update('UPDATE t SET a = 1 WHERE id = 1')",
        .{},
    )).?;
    try testing.expect(validated);
}

fn testSetMode() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const ok = (try conn.execRowsOne(bool, "SELECT pg_strict_enable_update()", .{})).?;
    try testing.expect(ok);
    const mode = (try conn.execRowsOne(
        []const u8,
        "SELECT current_setting('pg_strict.require_where_on_update')",
        .{},
    )).?;
    try testing.expectEqualStrings("on", mode);
    const invalid = (try conn.execRowsOne(bool, "SELECT pg_strict_set_update_mode('bogus')", .{})).?;
    try testing.expect(!invalid);
}

fn testHookUpdate() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TABLE pg_strict_items (id serial8 primary key, title text)", .{});
    _ = try conn.exec("SELECT pg_strict_enable_update()", .{});
    _ = try conn.exec("UPDATE pg_strict_items SET title = 'x'", .{});
}

fn testHookUpdateWithWhere() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TABLE pg_strict_items (id serial8 primary key, title text)", .{});
    _ = try conn.exec("SELECT pg_strict_enable_update()", .{});
    _ = try conn.exec("INSERT INTO pg_strict_items (title) VALUES ('a'), ('b')", .{});
    const updated = try conn.exec("UPDATE pg_strict_items SET title = 'c' WHERE title = 'a'", .{});
    try testing.expectEqual(@as(u64, 1), updated);
}

fn testHookDelete() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("CREATE TABLE pg_strict_items (id serial8 primary key, title text)", .{});
    _ = try conn.exec("SELECT pg_strict_enable_delete()", .{});
    _ = try conn.exec("DELETE FROM pg_strict_items", .{});
}
