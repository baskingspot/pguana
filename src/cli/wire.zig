//! A small PostgreSQL client over a Unix socket: startup, simple query, and
//! structured backend errors. The wire codec is baskingspot/pg; this owns the
//! socket, the buffers, and the readiness handshake.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const pg = @import("pg");
const stdx = @import("stdx");

// ast-grep-ignore: public-struct-field-default -- message schema: ErrorResponse fields
pub const ServerError = struct {
    severity: ?[]const u8 = null,
    sqlstate: ?pg.sqlstate.SqlState = null,
    message: ?[]const u8 = null,
    detail: ?[]const u8 = null,
    hint: ?[]const u8 = null,
    where: ?[]const u8 = null,
};

pub const Row = []const ?[]const u8;

/// A structured error kept alive after a failed startup, owned by an arena.
pub const Failure = struct {
    arena: std.heap.ArenaAllocator,
    error_info: ServerError,

    pub fn deinit(self: *Failure) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// The result of one simple query. Rows, the command tag, and error fields
/// point into the outcome's arena.
pub const QueryOutcome = struct {
    arena: std.heap.ArenaAllocator,
    rows: []const Row,
    tag: []const u8,
    error_info: ?ServerError,

    pub fn init(gpa: Allocator) QueryOutcome {
        return .{
            .arena = .init(gpa),
            .rows = &.{},
            .tag = "",
            .error_info = null,
        };
    }

    pub fn deinit(self: *QueryOutcome) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn ok(self: *const QueryOutcome) bool {
        return self.error_info == null;
    }
};

// ast-grep-ignore: public-struct-field-default -- options bag: connection settings
pub const ConnectOptions = struct {
    socket_dir: []const u8,
    port: u16,
    database: []const u8,
    user: []const u8 = "postgres",
};

pub const Client = struct {
    io: Io,
    gpa: Allocator,
    stream: net.Stream,
    read_buffer: []u8,
    decoder: pg.frame.Decoder,
    header: ?pg.frame.Header,
    body: std.ArrayList(u8),
    pending: []const u8,
    backend_pid: ?u32,
    parameters: stdx.swiss.String([]const u8),
    param_arena: std.heap.ArenaAllocator,
    ready: bool,

    /// Open a connection on `<socket_dir>/.s.PGSQL.<port>` and complete the
    /// startup cycle. A server ErrorResponse is stored in `failure` and
    /// returns error.ServerRejected.
    fn open(
        io: Io,
        gpa: Allocator,
        options: ConnectOptions,
        failure: *?Failure,
    ) !Client {
        failure.* = null;

        var path_buffer: [net.UnixAddress.max_len + 32]u8 = undefined;
        const socket_path = mem.print(&path_buffer, "{s}/.s.PGSQL.{d}", .{
            options.socket_dir,
            options.port,
        }) catch return error.SocketPathTooLong;
        if (socket_path.len > net.UnixAddress.max_len) return error.SocketPathTooLong;

        const address = try net.UnixAddress.init(socket_path);
        const stream = try address.connect(io);
        const read_buffer = gpa.alloc(u8, 8192) catch |err| {
            stream.close(io);
            return err;
        };

        var client: Client = .{
            .io = io,
            .gpa = gpa,
            .stream = stream,
            .read_buffer = read_buffer,
            .decoder = .init,
            .header = null,
            .body = .empty,
            .pending = &.{},
            .backend_pid = null,
            .parameters = .init,
            .param_arena = .init(gpa),
            .ready = false,
        };
        errdefer client.deinit();

        try client.writeStartup(options.user, options.database);

        while (true) {
            const message = try client.nextMessage();
            switch (message) {
                .authentication => |auth| switch (auth) {
                    .ok => {},
                    else => return error.AuthenticationUnsupported,
                },
                .parameter_status => |status| {
                    try client.recordParameter(status.name, status.value);
                },
                .backend_key_data => |key| {
                    client.backend_pid = key.process;
                },
                .notice_response => {},
                .error_response => |response| {
                    try captureFailure(gpa, response, failure);
                    return error.ServerRejected;
                },
                .ready_for_query => {
                    client.ready = true;
                    return client;
                },
                else => return error.UnexpectedBackendMessage,
            }
        }
    }

    pub fn deinit(self: *Client) void {
        if (self.ready) self.sendTerminate();
        self.stream.close(self.io);
        self.body.deinit(self.gpa);
        self.parameters.deinit(self.gpa);
        self.param_arena.deinit();
        self.gpa.free(self.read_buffer);
        self.* = undefined;
    }

    pub fn parameter(self: *const Client, name: []const u8) ?[]const u8 {
        return self.parameters.get(name);
    }

    /// Run one simple query cycle and collect its rows, tag, and error.
    pub fn query(self: *Client, gpa: Allocator, sql: []const u8) !QueryOutcome {
        var outcome: QueryOutcome = .init(gpa);
        errdefer outcome.deinit();
        const arena = outcome.arena.allocator();

        const message_buffer = try gpa.alloc(u8, sql.len + 16);
        defer gpa.free(message_buffer);
        var encoder: pg.write.Encoder = .init;
        encoder.reset(message_buffer);
        const message: pg.frontend.Message = .{ .query = .{ .sql = sql } };
        const bytes = try message.encode(&encoder);
        try self.writeAll(bytes);

        var rows: std.ArrayList(Row) = .empty;
        var tag: []const u8 = "";
        var server_error: ?ServerError = null;

        while (true) {
            const incoming = try self.nextMessage();
            switch (incoming) {
                .data_row => |row| {
                    var values: std.ArrayList(?[]const u8) = .empty;
                    var iterator = row.values();
                    while (try iterator.next()) |value| {
                        if (value.bytes) |value_bytes| {
                            try values.append(arena, try arena.dupe(u8, value_bytes));
                        } else {
                            try values.append(arena, null);
                        }
                    }
                    try rows.append(arena, try values.toOwnedSlice(arena));
                },
                .command_complete => |complete| {
                    tag = try arena.dupe(u8, complete.tag);
                },
                .error_response => |response| {
                    server_error = try decodeError(response, arena);
                },
                .parameter_status => |status| {
                    try self.recordParameter(status.name, status.value);
                },
                .ready_for_query => break,
                .notice_response,
                .notification_response,
                .row_description,
                .empty_query_response,
                .parse_complete,
                .bind_complete,
                .close_complete,
                .no_data,
                .portal_suspended,
                => {},
                else => {},
            }
        }

        outcome.rows = try rows.toOwnedSlice(arena);
        outcome.tag = tag;
        outcome.error_info = server_error;
        return outcome;
    }

    fn writeStartup(self: *Client, user: []const u8, database: []const u8) !void {
        const capacity = 64 + user.len + database.len;
        const message_buffer = try self.gpa.alloc(u8, capacity);
        defer self.gpa.free(message_buffer);
        var encoder: pg.write.Encoder = .init;
        encoder.reset(message_buffer);
        const parameters = [_]pg.startup.Startup.Parameter{
            .{ .name = "user", .value = user },
            .{ .name = "database", .value = database },
        };
        const message: pg.startup.Message = .{ .startup = .{ .parameters = &parameters } };
        const bytes = try message.encode(&encoder);
        try self.writeAll(bytes);
    }

    fn writeAll(self: *Client, bytes: []const u8) !void {
        var buffer: [4096]u8 = undefined;
        var writer = self.stream.writer(self.io, &buffer);
        writer.interface.writeAll(bytes) catch return writer.err orelse error.WriteFailed;
        writer.interface.flush() catch return writer.err orelse error.WriteFailed;
    }

    fn sendTerminate(self: *Client) void {
        var buffer: [64]u8 = undefined;
        var writer = self.stream.writer(self.io, &buffer);
        writer.interface.writeAll(&pg.frontend.fixed.terminate) catch return;
        writer.interface.flush() catch return;
    }

    fn recordParameter(self: *Client, name: []const u8, value: []const u8) !void {
        const arena = self.param_arena.allocator();
        const name_copy = try arena.dupe(u8, name);
        const value_copy = try arena.dupe(u8, value);
        try self.parameters.put(self.gpa, name_copy, value_copy);
    }

    /// Read one backend message. Slices in the returned message point into
    /// the client's body buffer and stay valid until the next call.
    fn nextMessage(self: *Client) !pg.backend.Message {
        while (true) {
            const step = try self.decoder.next(self.pending);
            const consumed = step.consumed;
            const chunk = self.pending[0..consumed];
            self.pending = self.pending[consumed..];

            switch (step.event) {
                .header => |header| {
                    self.header = header;
                    self.body.clearRetainingCapacity();
                    try self.body.ensureTotalCapacity(self.gpa, header.bodyLength());
                },
                .body => |complete| {
                    try self.body.appendSlice(self.gpa, chunk);
                    if (complete) {
                        const header = self.header.?;
                        self.header = null;
                        return pg.backend.Message.decode(header.tag, self.body.items);
                    }
                },
                .more => {},
            }

            if (self.pending.len == 0) {
                var vectors = [_][]u8{self.read_buffer};
                const count = try self.stream.read(self.io, &vectors);
                if (count == 0) return error.ConnectionClosed;
                self.pending = self.read_buffer[0..count];
            }
        }
    }
};

/// Open a connection on `<socket_dir>/.s.PGSQL.<port>` and complete the
/// startup cycle. A server ErrorResponse is stored in `failure` and returns
/// error.ServerRejected.
pub fn connect(
    io: Io,
    gpa: Allocator,
    options: ConnectOptions,
    failure: *?Failure,
) !Client {
    return Client.open(io, gpa, options, failure);
}

fn captureFailure(
    gpa: Allocator,
    response: pg.backend.ErrorResponse,
    failure: *?Failure,
) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const info = try decodeError(response, arena.allocator());
    failure.* = .{ .arena = arena, .error_info = info };
}

/// Turn an ErrorResponse field list into the fields the runner reports.
fn decodeError(response: pg.backend.ErrorResponse, arena: Allocator) !ServerError {
    var result: ServerError = .{};
    var severity: ?[]const u8 = null;
    var severity_unlocalized: ?[]const u8 = null;
    var fields = response.fields();
    while (true) {
        const field = (try fields.next()) orelse break;
        switch (field.kind()) {
            .severity => severity = try arena.dupe(u8, field.value),
            .severity_unlocalized => severity_unlocalized = try arena.dupe(u8, field.value),
            .code => result.sqlstate = field.state(),
            .message => result.message = try arena.dupe(u8, field.value),
            .detail => result.detail = try arena.dupe(u8, field.value),
            .hint => result.hint = try arena.dupe(u8, field.value),
            .where => result.where = try arena.dupe(u8, field.value),
            else => {},
        }
    }
    result.severity = severity orelse severity_unlocalized;
    return result;
}

/// Print a server error as a diagnostic line plus its detail and hint.
pub fn printError(writer: *Io.Writer, label: []const u8, err: *const ServerError) !void {
    const message = err.message orelse "(no message)";
    if (err.sqlstate) |state| {
        const code = state.code();
        try writer.print("{s}: {s} (SQLSTATE {s})\n", .{ label, message, code[0..] });
    } else {
        try writer.print("{s}: {s}\n", .{ label, message });
    }
    if (err.detail) |detail| try writer.print("  detail: {s}\n", .{detail});
    if (err.hint) |hint| try writer.print("  hint: {s}\n", .{hint});
}

test "an error response becomes structured fields" {
    const body = "S" ++ "ERROR\x00" ++
        "V" ++ "ERROR\x00" ++
        "C" ++ "23505\x00" ++
        "M" ++ "duplicate key\x00" ++
        "D" ++ "key (id)=(1)\x00" ++
        "H" ++ "retry\x00" ++
        "W" ++ "at line 1\x00" ++
        "\x00";
    const message: pg.backend.Message = try .decode('E', body);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const err = try decodeError(message.error_response, arena.allocator());
    try testing.expectEqualStrings("ERROR", err.severity.?);
    try testing.expectEqual(pg.sqlstate.SqlState.unique_violation, err.sqlstate.?);
    try testing.expectEqualStrings("duplicate key", err.message.?);
    try testing.expectEqualStrings("key (id)=(1)", err.detail.?);
    try testing.expectEqualStrings("retry", err.hint.?);
    try testing.expectEqualStrings("at line 1", err.where.?);
}

test "the unlocalized severity fills in when severity is absent" {
    const body = "V" ++ "FATAL\x00" ++ "C" ++ "28P01\x00" ++ "M" ++ "bad password\x00" ++ "\x00";
    const message: pg.backend.Message = try .decode('E', body);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const err = try decodeError(message.error_response, arena.allocator());
    try testing.expectEqualStrings("FATAL", err.severity.?);
    try testing.expectEqual(pg.sqlstate.SqlState.invalid_password, err.sqlstate.?);
}

test "a simple query encodes with pg's frontend codec" {
    var buffer: [64]u8 = undefined;
    var encoder: pg.write.Encoder = .init;
    encoder.reset(&buffer);
    const message: pg.frontend.Message = .{ .query = .{ .sql = "select 1" } };
    const bytes = try message.encode(&encoder);
    try testing.expectEqualSlices(u8, "Q\x00\x00\x00\x0dselect 1\x00", bytes);

    const decoded: pg.frontend.Decoded = try .decode(bytes[0], bytes[5..]);
    try testing.expectEqualStrings("select 1", decoded.query.sql);
}

test "a data row decodes with pg's backend codec" {
    const body = "\x00\x02" ++ "\x00\x00\x00\x03one" ++ "\xff\xff\xff\xff";
    const message: pg.backend.Message = try .decode('D', body);
    var values = message.data_row.values();
    try testing.expectEqualStrings("one", (try values.next()).?.bytes.?);
    try testing.expect((try values.next()).?.bytes == null);
    try testing.expectEqual(@as(?pg.backend.DataRow.Value, null), try values.next());
}

test "a startup message round-trips through pg's codec" {
    var buffer: [128]u8 = undefined;
    var encoder: pg.write.Encoder = .init;
    encoder.reset(&buffer);
    const parameters = [_]pg.startup.Startup.Parameter{
        .{ .name = "user", .value = "postgres" },
        .{ .name = "database", .value = "postgres" },
    };
    const message: pg.startup.Message = .{ .startup = .{ .parameters = &parameters } };
    const bytes = try message.encode(&encoder);

    try testing.expectEqual(pg.startup.Kind.startup, pg.startup.peek(bytes).?);
    const decoded: pg.startup.Message = try .decode(bytes[4..]);
    var sent = decoded.startup.sent();
    const user = (try sent.next()).?;
    try testing.expectEqualStrings("user", user.name);
    try testing.expectEqualStrings("postgres", user.value);
    const database = (try sent.next()).?;
    try testing.expectEqualStrings("database", database.name);
    try testing.expectEqualStrings("postgres", database.value);
    try testing.expectEqual(@as(?pg.startup.Startup.Parameter, null), try sent.next());
}

test "backend key data and ready for query decode" {
    const key: pg.backend.Message = try .decode('K', "\x00\x00\x22\xa0\xd9\x0c\xae\xdb");
    try testing.expectEqual(@as(u32, 8864), key.backend_key_data.process);

    const ready: pg.backend.Message = try .decode('Z', "I");
    try testing.expectEqual(pg.messages.Transaction.idle, ready.ready_for_query.status);
}
