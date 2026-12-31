//! PostgreSQL clusters for the pguana command: a long-lived dev cluster in
//! <root>/.pguana and a throwaway cluster per test or regress run.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const net = Io.net;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const stdx = @import("stdx");

const helpers = @import("helpers.zig");
const Context = helpers.Context;
const pgconfig = @import("pgconfig.zig");
const Pg = pgconfig.Pg;
const wire = @import("wire.zig");

pub const conf_begin = "# >>> pguana >>>";
pub const conf_end = "# <<< pguana <<<";

pub const Dev = struct {
    root: []const u8,
    pg: Pg,
    share: []const u8,
    lib: []const u8,
    dir: []const u8,
    data_dir: []const u8,
    socket_dir: []const u8,
    log_path: []const u8,
    port: u16,
    pg_ctl: []const u8,
};

/// Compute the dev cluster paths under <root>/.pguana.
pub fn initDev(
    ctx: *Context,
    root: []const u8,
    pg: Pg,
    share: []const u8,
    lib: []const u8,
    port: u16,
) !Dev {
    const arena = ctx.arena;
    const dir = try path.join(arena, &.{ root, ".pguana" });
    return .{
        .root = root,
        .pg = pg,
        .share = share,
        .lib = lib,
        .dir = dir,
        .data_dir = try path.join(arena, &.{ dir, "data" }),
        .socket_dir = try path.join(arena, &.{ dir, "socket" }),
        .log_path = try path.join(arena, &.{ dir, "log" }),
        .port = port,
        .pg_ctl = try path.join(arena, &.{ pg.bindir, "pg_ctl" }),
    };
}

pub fn devIsRunning(ctx: *Context, dev: *const Dev) bool {
    const argv = [_][]const u8{ dev.pg_ctl, "-D", dev.data_dir, "status" };
    return helpers.runQuiet(ctx.io, &argv);
}

/// Initialize the dev cluster if needed, refresh its configuration block, and
/// start it. Calling this while the server runs is a no-op.
pub fn devStart(ctx: *Context, dev: *const Dev) !void {
    if (devIsRunning(ctx, dev)) return;

    try helpers.makeDirPath(ctx, dev.dir);
    try helpers.makeDirPath(ctx, dev.socket_dir);

    const version_file = try path.join(ctx.arena, &.{ dev.data_dir, "PG_VERSION" });
    if (!helpers.fileExists(ctx.io, version_file)) {
        try runInitdb(ctx, dev.pg.bindir, dev.data_dir);
    }

    const block = try configBlock(ctx.arena, dev.socket_dir, dev.port, dev.share, dev.lib);
    const conf_file = try path.join(ctx.arena, &.{ dev.data_dir, "postgresql.conf" });
    const project_conf_path = try path.join(ctx.arena, &.{ dev.root, "postgresql.conf" });
    const extra_conf = (try helpers.readFileIfExists(
        ctx.arena,
        ctx.io,
        project_conf_path,
        1 << 20,
    )) orelse "";
    try refreshConfig(ctx, conf_file, block, extra_conf);

    const argv = [_][]const u8{
        dev.pg_ctl, "-D", dev.data_dir, "-l", dev.log_path, "-w", "start",
    };
    var capture = helpers.runCapture(ctx.gpa, ctx.io, &argv) catch |err| {
        try helpers.report(ctx, "cannot run '{s}': {s}", .{ dev.pg_ctl, @errorName(err) });
        return error.Reported;
    };
    defer capture.deinit(ctx.gpa);
    if (!capture.term.success()) {
        try reportFailure(ctx, "pg_ctl start failed", &capture);
        return error.Reported;
    }
}

pub fn devStop(ctx: *Context, dev: *const Dev) !u8 {
    if (!devIsRunning(ctx, dev)) {
        try ctx.stdout.writeAll("pguana: dev cluster is not running\n");
        return 0;
    }
    const argv = [_][]const u8{ dev.pg_ctl, "-D", dev.data_dir, "-m", "fast", "stop" };
    return helpers.runInherited(ctx.io, &argv);
}

pub fn devStatus(ctx: *Context, dev: *const Dev) !u8 {
    if (!devIsRunning(ctx, dev)) {
        try ctx.stdout.writeAll("pguana: dev cluster is not running\n");
        return 1;
    }
    const argv = [_][]const u8{ dev.pg_ctl, "-D", dev.data_dir, "status" };
    return helpers.runInherited(ctx.io, &argv);
}

/// The port the running dev cluster listens on, from postmaster.pid, or the
/// configured port when the file is absent.
pub fn devPort(ctx: *Context, dev: *const Dev) !u16 {
    const pid_file = try path.join(ctx.arena, &.{ dev.data_dir, "postmaster.pid" });
    const content = (try helpers.readFileIfExists(ctx.arena, ctx.io, pid_file, 64 * 1024)) orelse {
        return dev.port;
    };
    return parsePostmasterPort(content) orelse dev.port;
}

/// A throwaway cluster with its own data directory, socket directory, log,
/// and an ephemeral port. deinit stops postgres and removes the directory.
pub const Ephemeral = struct {
    root_dir: []const u8,
    data_dir: []const u8,
    socket_dir: []const u8,
    log_path: []const u8,
    port: u16,
    pg_ctl: []const u8,
    psql: []const u8,
    child: ?std.process.Child = null,

    pub fn start(
        ctx: *Context,
        root: []const u8,
        pg: Pg,
        share: []const u8,
        lib: []const u8,
        extra_conf: []const u8,
    ) !Ephemeral {
        const io = ctx.io;
        const arena = ctx.arena;

        const parent_dir = try path.join(arena, &.{ root, ".pguana" });
        try helpers.makeDirPath(ctx, parent_dir);

        var random_bytes: [8]u8 = undefined;
        io.random(&random_bytes);
        const tag = mem.readInt(u64, &random_bytes, .little);
        var name_buffer: [32]u8 = undefined;
        const base_name = try mem.print(&name_buffer, "ephemeral-{x}", .{tag});
        const root_dir = try path.join(arena, &.{ parent_dir, base_name });
        const data_dir = try path.join(arena, &.{ root_dir, "data" });
        // Unix socket paths cap at 107 bytes, so the socket directory lives
        // in the temporary directory, not under the checkout.
        const tmp_base = ctx.environ_map.get("TMPDIR") orelse "/tmp";
        var socket_buffer: [32]u8 = undefined;
        const socket_name = try mem.print(&socket_buffer, "pguana-{x}", .{tag});
        const socket_dir = try path.join(arena, &.{ tmp_base, socket_name });
        const log_path = try path.join(arena, &.{ root_dir, "log" });
        const pg_ctl = try path.join(arena, &.{ pg.bindir, "pg_ctl" });
        const psql = try path.join(arena, &.{ pg.bindir, "psql" });

        // The directories belong to this attempt from here on. If anything
        // fails before the child exists, remove both; once the child exists,
        // `ephemeral.deinit` owns cleanup.
        var dirs_owned = true;
        errdefer {
            if (dirs_owned) {
                removeTreeQuietly(io, root_dir);
                removeTreeQuietly(io, socket_dir);
            }
        }

        try helpers.makeDirPath(ctx, socket_dir);
        try runInitdb(ctx, pg.bindir, data_dir);

        const port = try pickFreePort(ctx);
        const block = try configBlock(arena, socket_dir, port, share, lib);
        const conf_file = try path.join(arena, &.{ data_dir, "postgresql.conf" });
        try refreshConfig(ctx, conf_file, block, extra_conf);

        const postgres = try path.join(arena, &.{ pg.bindir, "postgres" });
        const log_file = try Dir.createFileAbsolute(io, log_path, .{ .truncate = true });
        const argv = [_][]const u8{ postgres, "-D", data_dir };
        const child = helpers.spawnWithFile(io, &argv, null, .inherit, log_file) catch |err| {
            log_file.close(io);
            try helpers.report(ctx, "cannot start postgres: {s}", .{@errorName(err)});
            return error.Reported;
        };
        log_file.close(io);

        var ephemeral: Ephemeral = .{
            .root_dir = root_dir,
            .data_dir = data_dir,
            .socket_dir = socket_dir,
            .log_path = log_path,
            .port = port,
            .pg_ctl = pg_ctl,
            .psql = psql,
            .child = child,
        };
        dirs_owned = false;
        errdefer ephemeral.deinit(ctx);

        try ephemeral.waitReady(ctx);
        return ephemeral;
    }

    pub fn deinit(self: *Ephemeral, ctx: *Context) void {
        if (self.child) |*child| {
            stopChild(ctx, self, child);
        }
        removeTreeQuietly(ctx.io, self.root_dir);
        removeTreeQuietly(ctx.io, self.socket_dir);
        self.* = undefined;
    }

    fn waitReady(self: *const Ephemeral, ctx: *Context) !void {
        const io = ctx.io;
        const started_at: Io.Timestamp = .now(io, .awake);
        while (true) {
            if (self.tryConnect(ctx)) return;
            const elapsed = started_at.durationTo(.now(io, .awake));
            if (elapsed.nanoseconds > 30 * std.time.ns_per_s) {
                const log_text = helpers.readFileIfExists(
                    ctx.arena,
                    io,
                    self.log_path,
                    1 << 20,
                ) catch null;
                try helpers.report(ctx, "cluster did not become ready on port {d}", .{self.port});
                if (log_text) |text| try ctx.stderr.writeAll(text);
                return error.Reported;
            }
            try io.sleep(.fromMilliseconds(50), .awake);
        }
    }

    fn tryConnect(self: *const Ephemeral, ctx: *Context) bool {
        var failure: ?wire.Failure = null;
        defer {
            if (failure) |*info| info.deinit();
        }
        var client = wire.connect(ctx.gpa, ctx.io, .{
            .socket_dir = self.socket_dir,
            .port = self.port,
            .database = "postgres",
        }, &failure) catch return false;
        client.deinit();
        return true;
    }
};

/// Start an ephemeral cluster for the test or bench runner, install `name`
/// from the test extension directories, and run `pguana_test.setup()` when
/// the extension provides it.
pub fn startTestCluster(
    ctx: *Context,
    root: []const u8,
    pg: Pg,
    test_share: []const u8,
    test_lib: []const u8,
    name: []const u8,
) !Ephemeral {
    const conf_path = try path.join(ctx.arena, &.{ test_share, "pguana_test.conf" });
    const extra_conf = (try helpers.readFileIfExists(
        ctx.arena,
        ctx.io,
        conf_path,
        1 << 20,
    )) orelse "";

    var ephemeral: Ephemeral = try .start(
        ctx,
        root,
        pg,
        test_share,
        test_lib,
        extra_conf,
    );
    errdefer ephemeral.deinit(ctx);

    var client = try helpers.connectClient(
        ctx,
        ephemeral.socket_dir,
        ephemeral.port,
        "postgres",
        "cluster",
    );
    defer client.deinit();

    const ext_ident = try helpers.quoteIdent(ctx.arena, name);
    const create_sql = try ctx.arena.print("CREATE EXTENSION {s}", .{ext_ident});
    var create_outcome = try client.query(ctx.gpa, create_sql);
    defer create_outcome.deinit();
    if (create_outcome.error_info) |*err| {
        try wire.printError(ctx.stderr, "CREATE EXTENSION failed", err);
        return error.Reported;
    }

    var probe = try client.query(
        ctx.gpa,
        "SELECT to_regprocedure('pguana_test.setup()') IS NOT NULL",
    );
    defer probe.deinit();
    if (probe.error_info) |*err| {
        try wire.printError(ctx.stderr, "cannot probe pguana_test.setup", err);
        return error.Reported;
    }
    const value: []const u8 = if (probe.rows.len > 0 and probe.rows[0].len > 0)
        (probe.rows[0][0] orelse "f")
    else
        "f";
    if (value.len > 0 and value[0] == 't') {
        var setup = try client.query(ctx.gpa, "SELECT pguana_test.setup()");
        defer setup.deinit();
        if (setup.error_info) |*err| {
            try wire.printError(ctx.stderr, "pguana_test.setup failed", err);
            return error.Reported;
        }
    }
    return ephemeral;
}

fn stopChild(ctx: *Context, self: *Ephemeral, child: *std.process.Child) void {
    if (child.id == null) return;
    const argv = [_][]const u8{ self.pg_ctl, "-D", self.data_dir, "-m", "fast", "stop" };
    if (!helpers.runQuiet(ctx.io, &argv)) {
        child.kill(ctx.io);
        return;
    }
    _ = child.wait(ctx.io) catch {
        child.kill(ctx.io);
        return;
    };
}

fn removeTreeQuietly(io: Io, dir_path: []const u8) void {
    Dir.cwd().deleteTree(io, dir_path) catch return;
}

fn runInitdb(ctx: *Context, bindir: []const u8, data_dir: []const u8) !void {
    const initdb = try path.join(ctx.arena, &.{ bindir, "initdb" });
    const argv = [_][]const u8{
        initdb,
        "-D",
        data_dir,
        "-U",
        "postgres",
        "-A",
        "trust",
        "-E",
        "UTF8",
        "--locale=C",
        "--no-instructions",
    };
    var capture = helpers.runCapture(ctx.gpa, ctx.io, &argv) catch |err| {
        try helpers.report(ctx, "cannot run '{s}': {s}", .{ initdb, @errorName(err) });
        return error.Reported;
    };
    defer capture.deinit(ctx.gpa);
    if (!capture.term.success()) {
        try reportFailure(ctx, "initdb failed", &capture);
        return error.Reported;
    }
}

fn reportFailure(ctx: *Context, label: []const u8, capture: *const helpers.Capture) !void {
    try helpers.report(ctx, "{s}", .{label});
    const err_text = mem.trim(u8, capture.stderr, " \t\r\n");
    if (err_text.len > 0) try ctx.stderr.print("{s}\n", .{err_text});
    const out_text = mem.trim(u8, capture.stdout, " \t\r\n");
    if (out_text.len > 0) try ctx.stderr.print("{s}\n", .{out_text});
}

fn pickFreePort(ctx: *Context) !u16 {
    const address: net.IpAddress = .{ .ip4 = .loopback(0) };
    const socket = address.bind(ctx.io, .{ .mode = .stream }) catch |err| {
        try helpers.report(ctx, "cannot allocate an ephemeral port: {s}", .{@errorName(err)});
        return error.Reported;
    };
    defer socket.close(ctx.io);
    const port = socket.address.getPort();
    if (port == 0) {
        try helpers.report(ctx, "cannot allocate an ephemeral port", .{});
        return error.Reported;
    }
    return port;
}

/// The marked block written to postgresql.conf for a cluster.
pub fn configBlock(
    arena: Allocator,
    socket_dir: []const u8,
    port: u16,
    share: []const u8,
    lib: []const u8,
) ![]u8 {
    const socket_escaped = try helpers.escapeConfigString(arena, socket_dir);
    defer arena.free(socket_escaped);
    const share_escaped = try helpers.escapeConfigString(arena, share);
    defer arena.free(share_escaped);
    const lib_escaped = try helpers.escapeConfigString(arena, lib);
    defer arena.free(lib_escaped);
    return arena.print(
        conf_begin ++ "\n" ++
            "listen_addresses = ''\n" ++
            "unix_socket_directories = '{s}'\n" ++
            "port = {d}\n" ++
            "extension_control_path = '{s}:$system'\n" ++
            "dynamic_library_path = '{s}:$libdir'\n" ++
            "log_min_messages = warning\n" ++
            conf_end ++ "\n",
        .{ socket_escaped, port, share_escaped, lib_escaped },
    );
}

/// Replace the marked block in postgresql.conf, putting the non-empty lines
/// of `extra` inside that block so a refresh replaces them, and write the
/// file back.
pub fn refreshConfig(
    ctx: *Context,
    conf_file: []const u8,
    block: []const u8,
    extra: []const u8,
) !void {
    const arena = ctx.arena;
    const existing = (try helpers.readFileIfExists(arena, ctx.io, conf_file, 1 << 20)) orelse "";
    const rendered = try renderConfig(arena, existing, block, extra);
    try helpers.writeFileAbsolute(ctx.io, conf_file, rendered);
}

fn renderConfig(
    arena: Allocator,
    existing: []const u8,
    block: []const u8,
    extra: []const u8,
) ![]const u8 {
    const kept = try removeBlock(arena, existing);

    var out: std.ArrayList(u8) = .empty;
    if (kept.len > 0) {
        try out.appendSlice(arena, kept);
        if (kept[kept.len - 1] != '\n') try out.append(arena, '\n');
    }
    if (mem.find(u8, block, conf_end)) |end_index| {
        try out.appendSlice(arena, block[0..end_index]);
        if (end_index > 0 and block[end_index - 1] != '\n') try out.append(arena, '\n');
        try appendConfLines(arena, &out, extra);
        try out.appendSlice(arena, block[end_index..]);
    } else {
        try out.appendSlice(arena, block);
        try appendConfLines(arena, &out, extra);
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') {
        try out.append(arena, '\n');
    }
    return out.toOwnedSlice(arena);
}

fn removeBlock(gpa: Allocator, content: []const u8) ![]const u8 {
    const begin = mem.find(u8, content, conf_begin) orelse return gpa.dupe(u8, content);
    const after_begin = begin + conf_begin.len;
    var out: std.ArrayList(u8) = .empty;
    if (mem.find(u8, content[after_begin..], conf_end)) |offset| {
        var end = after_begin + offset + conf_end.len;
        if (end < content.len and content[end] == '\r') end += 1;
        if (end < content.len and content[end] == '\n') end += 1;
        try out.appendSlice(gpa, content[0..begin]);
        try out.appendSlice(gpa, content[end..]);
    } else {
        try out.appendSlice(gpa, content[0..begin]);
    }
    return out.toOwnedSlice(gpa);
}

fn appendConfLines(gpa: Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    var lines = mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        try out.appendSlice(gpa, trimmed);
        try out.append(gpa, '\n');
    }
}

fn parsePostmasterPort(content: []const u8) ?u16 {
    var lines = mem.splitScalar(u8, content, '\n');
    _ = lines.next() orelse return null;
    _ = lines.next() orelse return null;
    _ = lines.next() orelse return null;
    const port_line = lines.next() orelse return null;
    return stdx.fmt.atoi(u16, mem.trim(u8, port_line, " \t\r")) catch null;
}

test "configBlock writes the expected settings" {
    const block = try configBlock(
        testing.allocator,
        "/tmp/sock",
        55432,
        "/proj/share",
        "/proj/lib",
    );
    defer testing.allocator.free(block);
    try testing.expect(mem.find(u8, block, "listen_addresses = ''\n") != null);
    try testing.expect(mem.find(u8, block, "unix_socket_directories = '/tmp/sock'\n") != null);
    try testing.expect(mem.find(u8, block, "port = 55432\n") != null);
    try testing.expect(mem.find(
        u8,
        block,
        "extension_control_path = '/proj/share:$system'\n",
    ) != null);
    try testing.expect(mem.find(
        u8,
        block,
        "dynamic_library_path = '/proj/lib:$libdir'\n",
    ) != null);
    try testing.expect(mem.find(u8, block, "log_min_messages = warning\n") != null);
}

test "removeBlock strips a marked block and keeps the rest" {
    const original =
        "port = 5432\n" ++
        conf_begin ++ "\nport = 1\n" ++ conf_end ++ "\n" ++
        "shared_buffers = 128MB\n";
    const stripped = try removeBlock(testing.allocator, original);
    defer testing.allocator.free(stripped);
    try testing.expectEqualStrings("port = 5432\nshared_buffers = 128MB\n", stripped);
}

test "removeBlock leaves a file with no block alone" {
    const stripped = try removeBlock(testing.allocator, "port = 5432\n");
    defer testing.allocator.free(stripped);
    try testing.expectEqualStrings("port = 5432\n", stripped);
}

test "appendConfLines skips blank lines" {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(testing.allocator);
    try appendConfLines(testing.allocator, &out, "shared_preload_libraries = 'hello'\n\n  \n");
    defer out.deinit(testing.allocator);
    try testing.expectEqualStrings("shared_preload_libraries = 'hello'\n", out.items);
}

test "a second refresh replaces extra lines instead of duplicating them" {
    var arena_alloc: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_alloc.deinit();
    const arena = arena_alloc.allocator();

    const block = try configBlock(arena, "/tmp/sock", 55432, "/proj/share", "/proj/lib");
    const extra = "shared_preload_libraries = 'hello'\n";

    const first = try renderConfig(arena, "", block, extra);
    const second = try renderConfig(arena, first, block, extra);

    try testing.expectEqualStrings(first, second);
    try testing.expectEqual(
        @as(usize, 1),
        mem.count(u8, second, "shared_preload_libraries = 'hello'"),
    );
    const extra_at = mem.find(u8, second, "shared_preload_libraries = 'hello'").?;
    const end_at = mem.find(u8, second, conf_end).?;
    try testing.expect(extra_at < end_at);
}

test "parsePostmasterPort reads the fourth line" {
    const pid =
        "1234\n" ++
        "/tmp/data\n" ++
        "1700000000\n" ++
        "55432\n" ++
        "/tmp/socket\n" ++
        "\n" ++
        "1234567 0\n";
    try testing.expectEqual(@as(?u16, 55432), parsePostmasterPort(pid));
    try testing.expectEqual(@as(?u16, null), parsePostmasterPort("1234\n"));
}
