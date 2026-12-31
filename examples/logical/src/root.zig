//! logical: a logical decoding output plugin written in Zig.

const std = @import("std");
const mem = std.mem;
const testing = std.testing;

const pguana = @import("pguana");
const logical = pguana.logical;

pub const extension = pguana.extension(.{
    .output_plugin = logical.outputPlugin(State, .{
        .startup = onStartup,
        .begin = onBegin,
        .change = onChange,
        .truncate = onTruncate,
        .commit = onCommit,
        .message = onMessage,
        .skip_origin = onSkipOrigin,
        .shutdown = onShutdown,
    }),
    .sql = .{
        pguana.sql(
            "CREATE TABLE logical_items (id bigserial PRIMARY KEY, note text);\n" ++
                "ALTER TABLE logical_items REPLICA IDENTITY FULL;",
            .{ .name = "logical_items", .bootstrap = true },
        ),
    },
});

const Format = enum { text, binary };

const State = struct {
    format: Format,
    include_xids: bool,
};

fn onStartup(
    ctx: *logical.Context,
    options: *logical.OutputOptions,
    is_init: bool,
) !State {
    if (is_init) {
        options.output_type = .textual;
        return .{ .format = .text, .include_xids = true };
    }
    const opts = ctx.options();
    try opts.rejectUnknown(&.{ "format", "include-xids" });
    const format_text = (try opts.getString("format")) orelse "text";
    const format: Format = if (mem.eql(u8, format_text, "text"))
        .text
    else if (mem.eql(u8, format_text, "binary"))
        .binary
    else
        return pguana.err.raiseFmt(
            .invalid_parameter_value,
            "unknown format \"{s}\"",
            .{format_text},
        );
    const include_xids = try opts.getBool("include-xids", true);
    options.output_type = if (format == .binary) .binary else .textual;
    return .{ .format = format, .include_xids = include_xids };
}

fn beginRecord(ctx: *logical.Context, state: *State, tag: u8, lsn: pguana.Lsn) !void {
    try ctx.prepareWrite(true);
    if (state.format == .binary) {
        try ctx.appendByte(tag);
        var bytes: [8]u8 = undefined;
        mem.writeInt(u64, &bytes, lsn.value, .big);
        try ctx.append(&bytes);
    }
}

fn finishRecord(ctx: *logical.Context, state: *State) !void {
    _ = state;
    try ctx.write(true);
}

fn appendRelation(ctx: *logical.Context, rel: logical.Relation) !void {
    const schema = try rel.schemaName();
    try ctx.append(schema);
    try ctx.append(".");
    try ctx.append(rel.name());
}

fn appendTuple(ctx: *logical.Context, tuple: logical.Tuple) !void {
    var first = true;
    var index: usize = 0;
    while (index < tuple.columnCount()) : (index += 1) {
        const name = tuple.columnName(index) orelse continue;
        if (!first) try ctx.append(", ");
        first = false;
        try ctx.append(name);
        try ctx.append("=");
        if (try tuple.columnText(index)) |text| {
            try ctx.append(text);
        } else {
            try ctx.append("NULL");
        }
    }
}

fn onBegin(state: *State, ctx: *logical.Context, txn: logical.Transaction) !void {
    try beginRecord(ctx, state, 'B', txn.firstLsn());
    try ctx.append("BEGIN");
    if (state.include_xids) try ctx.appendFmt(" {d}", .{txn.xid().value});
    try finishRecord(ctx, state);
}

fn onChange(
    state: *State,
    ctx: *logical.Context,
    txn: logical.Transaction,
    rel: logical.Relation,
    change: logical.Change,
) !void {
    _ = txn;
    const kind = try change.kind();
    const tag: u8 = switch (kind) {
        .insert => 'I',
        .update => 'U',
        .delete => 'D',
    };
    try beginRecord(ctx, state, tag, change.lsn());
    switch (kind) {
        .insert => try ctx.append("I "),
        .update => try ctx.append("U "),
        .delete => try ctx.append("D "),
    }
    try appendRelation(ctx, rel);
    try ctx.append(": ");
    switch (kind) {
        .insert => {
            if (change.newTuple()) |tuple| {
                try appendTuple(ctx, tuple);
            } else {
                try ctx.append("new(NULL)");
            }
        },
        .update => {
            try ctx.append("old(");
            if (change.oldTuple()) |tuple| try appendTuple(ctx, tuple) else try ctx.append("NULL");
            try ctx.append(") new(");
            if (change.newTuple()) |tuple| try appendTuple(ctx, tuple) else try ctx.append("NULL");
            try ctx.append(")");
        },
        .delete => {
            try ctx.append("old(");
            if (change.oldTuple()) |tuple| try appendTuple(ctx, tuple) else try ctx.append("NULL");
            try ctx.append(")");
        },
    }
    try finishRecord(ctx, state);
}

fn onTruncate(
    state: *State,
    ctx: *logical.Context,
    txn: logical.Transaction,
    relations: []const logical.Relation,
    info: logical.TruncateInfo,
) !void {
    try beginRecord(ctx, state, 'T', txn.firstLsn());
    try ctx.append("TRUNCATE ");
    for (relations, 0..) |rel, index| {
        if (index > 0) try ctx.append(", ");
        try appendRelation(ctx, rel);
    }
    if (info.cascade()) try ctx.append(" CASCADE");
    if (info.restartSequences()) try ctx.append(" RESTART SEQUENCES");
    try finishRecord(ctx, state);
}

fn onCommit(
    state: *State,
    ctx: *logical.Context,
    txn: logical.Transaction,
    commit_lsn: pguana.Lsn,
) !void {
    try beginRecord(ctx, state, 'C', commit_lsn);
    try ctx.append("COMMIT");
    if (state.include_xids) try ctx.appendFmt(" {d}", .{txn.xid().value});
    try finishRecord(ctx, state);
}

fn onMessage(state: *State, ctx: *logical.Context, message: logical.Message) !void {
    try beginRecord(ctx, state, 'M', message.lsn);
    try ctx.appendFmt("MESSAGE transactional={s} prefix={s} payload=", .{
        if (message.transactional) "true" else "false",
        message.prefix,
    });
    try ctx.append(message.payload);
    try finishRecord(ctx, state);
}

fn onSkipOrigin(state: *State, ctx: *logical.Context, origin_id: u32) bool {
    _ = state;
    _ = ctx;
    _ = origin_id;
    return false;
}

fn onShutdown(state: *State, ctx: *logical.Context) void {
    _ = state;
    _ = ctx;
}

pub const tests = pguana.tests(.{
    .postgresql_conf = &.{
        "wal_level = logical",
        "output_plugin_libraries = 'logical'",
    },
    .setup = setupChanges,
    .cases = .{
        pguana.case("decodes changes", testChanges, .{}),
        pguana.case("binary output", testBinary, .{}),
        pguana.case("option without xids", testIncludeXids, .{}),
        pguana.case("rejects unknown option", testUnknownOption, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "unknown option",
            },
        }),
    },
});

fn setupChanges() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec(
        "SELECT pg_create_logical_replication_slot('logical_slot', 'logical')",
        .{},
    );
    _ = try conn.exec("INSERT INTO logical_items (note) VALUES ('one'), ('two')", .{});
    _ = try conn.exec("UPDATE logical_items SET note = 'uno' WHERE note = 'one'", .{});
    _ = try conn.exec("DELETE FROM logical_items WHERE note = 'two'", .{});
    _ = try conn.exec("SELECT pg_logical_emit_message(true, 'logical', 'hello')", .{});
    _ = try conn.exec("TRUNCATE logical_items", .{});
}

fn testChanges() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(
        struct { data: []const u8 },
        "SELECT data FROM pg_logical_slot_peek_changes(" ++
            "'logical_slot', NULL, NULL, 'include-xids', '0')",
        .{},
    );
    try testing.expect(rows.len > 0);
    var saw_insert = false;
    var saw_update = false;
    var saw_delete = false;
    var saw_message = false;
    var saw_truncate = false;
    for (rows) |row| {
        if (mem.eql(u8, row.data, "BEGIN") or mem.eql(u8, row.data, "COMMIT")) continue;
        if (mem.eql(u8, row.data, "I public.logical_items: id=1, note=one")) saw_insert = true;
        if (mem.eql(
            u8,
            row.data,
            "U public.logical_items: old(id=1, note=one) new(id=1, note=uno)",
        )) saw_update = true;
        if (mem.eql(u8, row.data, "D public.logical_items: old(id=2, note=two)")) {
            saw_delete = true;
        }
        if (mem.eql(u8, row.data, "MESSAGE transactional=true prefix=logical payload=hello")) {
            saw_message = true;
        }
        if (mem.eql(u8, row.data, "TRUNCATE public.logical_items")) saw_truncate = true;
    }
    try testing.expect(saw_insert);
    try testing.expect(saw_update);
    try testing.expect(saw_delete);
    try testing.expect(saw_message);
    try testing.expect(saw_truncate);
}

fn testBinary() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const has_insert = (try conn.queryOne(
        bool,
        "SELECT count(*) > 0 FROM pg_logical_slot_peek_binary_changes(" ++
            "'logical_slot', NULL, NULL, 'format', 'binary') " ++
            "WHERE get_byte(data, 0) = 73 " ++
            "AND convert_from(substring(data from 10), 'UTF8') = " ++
            "'I public.logical_items: id=1, note=one'",
        .{},
    )) orelse false;
    try testing.expect(has_insert);
    const has_begin = (try conn.queryOne(
        bool,
        "SELECT count(*) > 0 FROM pg_logical_slot_peek_binary_changes(" ++
            "'logical_slot', NULL, NULL, 'format', 'binary') WHERE get_byte(data, 0) = 66",
        .{},
    )) orelse false;
    try testing.expect(has_begin);
}

fn testIncludeXids() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const plain = (try conn.queryOne(
        bool,
        "SELECT bool_or(data = 'BEGIN') FROM pg_logical_slot_peek_changes(" ++
            "'logical_slot', NULL, NULL, 'include-xids', '0')",
        .{},
    )) orelse false;
    try testing.expect(plain);
    const with_xids = (try conn.queryOne(
        bool,
        "SELECT bool_or(data LIKE 'BEGIN %') FROM pg_logical_slot_peek_changes(" ++
            "'logical_slot', NULL, NULL)",
        .{},
    )) orelse false;
    try testing.expect(with_xids);
}

fn testUnknownOption() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne(
        []const u8,
        "SELECT data FROM pg_logical_slot_peek_changes(" ++
            "'logical_slot', NULL, NULL, 'nope', '1')",
        .{},
    );
}
