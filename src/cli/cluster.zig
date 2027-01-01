//! PostgreSQL clusters for the pguana command: a long-lived dev cluster in
//! <root>/.pguana and a throwaway cluster per test or regress run.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const File = Io.File;
const net = Io.net;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const stdx = @import("stdx");

const helpers = @import("helpers.zig");
const Context = helpers.Context;
const pgconfig = @import("pgconfig.zig");
const Pg = pgconfig.Pg;
const testutil = @import("testutil.zig");
const wire = @import("wire.zig");

pub const conf_begin = "# >>> pguana >>>";
pub const conf_end = "# <<< pguana <<<";

const ephemeral_prefix = "ephemeral-";
const socket_prefix = "pguana-";
const marker_file = ".pguana-marker";
const marker_magic = "pguana-ephemeral-v1 ";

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
        try runInitdb(ctx, dev.pg.bindir, dev.data_dir, &.{});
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
    parent_lock: File,
    server_lock: File,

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
        // in the temporary directory, not under the checkout. Canonicalize
        // TMPDIR so recovery derives the same path after resolving symlinks.
        const tmp_base = (try canonicalTempBase(ctx, true)).?;
        var socket_buffer: [32]u8 = undefined;
        const socket_name = try mem.print(&socket_buffer, "pguana-{x}", .{tag});
        const socket_dir = try path.join(arena, &.{ tmp_base, socket_name });
        const log_path = try path.join(arena, &.{ root_dir, "log" });
        const pg_ctl = try path.join(arena, &.{ pg.bindir, "pg_ctl" });
        const psql = try path.join(arena, &.{ pg.bindir, "psql" });

        // A failed exclusive create must never delete someone else's directory.
        var dirs_owned = true;
        try Dir.createDirAbsolute(io, root_dir, .fromMode(0o700));
        errdefer if (dirs_owned) removeTreeQuietly(io, root_dir);
        const marker = try runMarker(arena, root_dir, socket_dir);
        const parent_lock = try createMarker(io, root_dir, marker);
        errdefer if (dirs_owned) parent_lock.close(io);
        try Dir.createDirAbsolute(io, socket_dir, .fromMode(0o700));
        errdefer if (dirs_owned) removeTreeQuietly(io, socket_dir);
        // Keep the socket marker locked in initdb and postgres even if the
        // runner dies before the child creates postmaster.pid.
        const server_lock = try createMarker(io, socket_dir, marker);
        errdefer if (dirs_owned) server_lock.close(io);
        try runInitdb(ctx, pg.bindir, data_dir, &.{server_lock});

        const port = try pickFreePort(ctx);
        const block = try configBlock(arena, socket_dir, port, share, lib);
        const conf_file = try path.join(arena, &.{ data_dir, "postgresql.conf" });
        try refreshConfig(ctx, conf_file, block, extra_conf);

        const postgres = try path.join(arena, &.{ pg.bindir, "postgres" });
        const log_file = try Dir.createFileAbsolute(io, log_path, .{ .truncate = true });
        const argv = [_][]const u8{ postgres, "-D", data_dir };
        const child = helpers.spawnWithFile(
            io,
            &argv,
            null,
            .inherit,
            log_file,
            &.{server_lock},
        ) catch |err| {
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
            .parent_lock = parent_lock,
            .server_lock = server_lock,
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
        // Remove the socket directory first. If cleanup is interrupted again,
        // the run directory still names it and clean can report it.
        removeTreeQuietly(ctx.io, self.socket_dir);
        removeTreeQuietly(ctx.io, self.root_dir);
        self.parent_lock.close(ctx.io);
        self.server_lock.close(ctx.io);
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

/// Recover dead ephemeral runs under `<root>/.pguana`. Only a run whose
/// parent lock and server lock are both free, with no postmaster.pid, can be
/// removed. Live or unclear runs are reported and left untouched.
pub const CleanSummary = struct {
    removed: usize,
    active: usize,
    unresolved: usize,
    const empty: CleanSummary = .{ .removed = 0, .active = 0, .unresolved = 0 };
};

fn canonicalTempBase(ctx: *Context, create: bool) !?[]const u8 {
    const io = ctx.io;
    const arena = ctx.arena;
    const raw = ctx.environ_map.get("TMPDIR") orelse "/tmp";
    const absolute = try helpers.resolveAbsolute(arena, io, raw);
    return Dir.cwd().realPathFileAlloc(io, absolute, arena) catch |err| switch (err) {
        error.FileNotFound => {
            if (!create) return null;
            try helpers.makeDirPath(ctx, absolute);
            return try Dir.cwd().realPathFileAlloc(io, absolute, arena);
        },
        else => return err,
    };
}

// Bind each marker to both paths. A copied checkout must not claim the
// original run's socket directory, even when the two names share a tag.
fn runMarker(arena: Allocator, root: []const u8, socket: []const u8) ![]const u8 {
    return arena.print(marker_magic ++ "{s}\x00{s}", .{ root, socket });
}

fn createMarker(io: Io, dir_path: []const u8, content: []const u8) !File {
    const dir: Dir = try .openDirAbsolute(io, dir_path, .{ .follow_symlinks = false });
    defer dir.close(io);
    const file = try dir.createFile(io, marker_file, .{
        .exclusive = true,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    errdefer file.close(io);
    try file.writeStreamingAll(io, content);
    return file;
}

fn lockMarker(io: Io, dir: Dir, expected: []const u8) !File {
    const file = try dir.openFile(io, marker_file, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    errdefer file.close(io);
    var buffer: [2 * Dir.max_path_bytes + marker_magic.len + 2]u8 = undefined;
    const len = try file.readPositionalAll(io, &buffer, 0);
    if (!mem.eql(u8, buffer[0..len], expected)) return error.InvalidMarker;
    return file;
}

fn ephemeralTag(name: []const u8) ?[]const u8 {
    if (!mem.startsWith(u8, name, ephemeral_prefix)) return null;
    const tag = name[ephemeral_prefix.len..];
    if (tag.len == 0 or tag.len > 16) return null;
    for (tag) |c| {
        if (!(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'))) return null;
    }
    return tag;
}

fn hasPostmasterPid(io: Io, root: Dir) !bool {
    var data = root.openDir(io, "data", .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer data.close(io);
    _ = data.statFile(io, "postmaster.pid", .{
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

pub fn recoverAbandoned(ctx: *Context, root: []const u8) !CleanSummary {
    const io = ctx.io;
    const arena = ctx.arena;
    const parent_dir = try path.join(arena, &.{ root, ".pguana" });
    var parent = Dir.openDirAbsolute(io, parent_dir, .{
        .iterate = true,
        .follow_symlinks = false,
    }) catch |err| switch (err) {
        error.FileNotFound => return .empty,
        else => {
            try helpers.report(ctx, "leaving {s} untouched: {s}", .{
                parent_dir,
                @errorName(err),
            });
            return .{ .removed = 0, .active = 0, .unresolved = 1 };
        },
    };
    defer parent.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var iterator = parent.iterate();
    while (try iterator.next(io)) |entry| {
        if (ephemeralTag(entry.name) == null) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }

    if (names.items.len == 0) return .empty;
    const tmp_base = try canonicalTempBase(ctx, false) orelse {
        try helpers.report(ctx, "No temporary directory. Check {s} manually.", .{parent_dir});
        return .{ .removed = 0, .active = 0, .unresolved = names.items.len };
    };
    const tmp_parent: Dir = try .openDirAbsolute(io, tmp_base, .{ .follow_symlinks = false });
    defer tmp_parent.close(io);

    var summary: CleanSummary = .empty;
    for (names.items) |name| {
        const tag = name[ephemeral_prefix.len..];
        const socket_name = try arena.print(socket_prefix ++ "{s}", .{tag});
        const root_dir = try path.join(arena, &.{ parent_dir, name });
        const socket_dir = try path.join(arena, &.{ tmp_base, socket_name });
        const marker = try runMarker(arena, root_dir, socket_dir);
        recoverOne(io, parent, name, tmp_parent, socket_name, marker) catch |err| {
            if (err == error.ActiveRun) {
                summary.active += 1;
            } else {
                summary.unresolved += 1;
            }
            try helpers.report(ctx, "Skipped {s} and {s}: {s}", .{
                root_dir,
                socket_dir,
                @errorName(err),
            });
            continue;
        };
        summary.removed += 1;
        try helpers.report(ctx, "Removed abandoned cluster {s}", .{root_dir});
    }
    return summary;
}

fn recoverOne(
    io: Io,
    parent: Dir,
    name: []const u8,
    tmp_parent: Dir,
    socket_name: []const u8,
    marker: []const u8,
) !void {
    const root = try parent.openDir(io, name, .{ .follow_symlinks = false });
    defer root.close(io);
    const owner = lockMarker(io, root, marker) catch |err| switch (err) {
        error.WouldBlock => return error.ActiveRun,
        else => return err,
    };
    defer owner.close(io);
    const socket = try tmp_parent.openDir(io, socket_name, .{ .follow_symlinks = false });
    defer socket.close(io);
    const server = lockMarker(io, socket, marker) catch |err| switch (err) {
        error.WouldBlock => return error.ActiveChild,
        else => return err,
    };
    defer server.close(io);
    if (try hasPostmasterPid(io, root)) return error.PostmasterPidPresent;
    try tmp_parent.deleteTree(io, socket_name);
    try parent.deleteTree(io, name);
}

fn runInitdb(
    ctx: *Context,
    bindir: []const u8,
    data_dir: []const u8,
    inherit_files: []const File,
) !void {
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
    var child = std.process.spawn(ctx.io, .{
        .argv = &argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .inherit,
        .inherit_files = inherit_files,
    }) catch |err| {
        try helpers.report(ctx, "cannot run '{s}': {s}", .{ initdb, @errorName(err) });
        return error.Reported;
    };
    defer child.kill(ctx.io);
    if (!(try child.wait(ctx.io)).success()) {
        try helpers.report(ctx, "initdb failed for {s}", .{data_dir});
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

fn recoveryRoot(tmp: *testing.TmpDir, arena: Allocator) ![]const u8 {
    var buffer: [Dir.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buffer);
    const result = try arena.dupe(u8, buffer[0..len]);
    return result;
}

const RecoveryFixture = struct {
    root: []const u8,
    tmp_base: []const u8,
};

fn initRecoveryFixture(tmp: *testing.TmpDir, fixture: *testutil.Fixture) !RecoveryFixture {
    fixture.init();
    const arena = fixture.arena.allocator();
    const root = try recoveryRoot(tmp, arena);
    const tmp_base = try path.join(arena, &.{ root, "tmp" });
    try helpers.makeDirPath(&fixture.ctx, tmp_base);
    try fixture.env_map.put("TMPDIR", tmp_base);
    return .{ .root = root, .tmp_base = tmp_base };
}

const TestRun = struct {
    root_dir: []const u8,
    socket_dir: []const u8,
};

fn makeRecoveryRun(
    fixture: *testutil.Fixture,
    root: []const u8,
    tmp_base: []const u8,
    tag: []const u8,
) !TestRun {
    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const parent_dir = try path.join(arena, &.{ root, ".pguana" });
    try helpers.makeDirPath(&fixture.ctx, parent_dir);
    const root_dir = try path.join(arena, &.{
        parent_dir,
        try arena.print("ephemeral-{s}", .{tag}),
    });
    const socket_dir = try path.join(arena, &.{
        tmp_base,
        try arena.print("pguana-{s}", .{tag}),
    });
    try Dir.createDirAbsolute(io, root_dir, .default_dir);
    try helpers.makeDirPath(&fixture.ctx, try path.join(arena, &.{ root_dir, "data" }));
    try Dir.createDirAbsolute(io, socket_dir, .default_dir);
    const marker = try runMarker(arena, root_dir, socket_dir);
    (try createMarker(io, root_dir, marker)).close(io);
    (try createMarker(io, socket_dir, marker)).close(io);
    return .{ .root_dir = root_dir, .socket_dir = socket_dir };
}

test "clean recovers a dead run and leaves the dev cluster alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const parent_dir = try path.join(arena, &.{ fixture_paths.root, ".pguana" });
    try helpers.makeDirPath(&fixture.ctx, try path.join(arena, &.{ parent_dir, "socket" }));
    try helpers.writeFileAbsolute(io, try path.join(arena, &.{ parent_dir, "log" }), "dev log\n");
    try helpers.makeDirPath(&fixture.ctx, try path.join(arena, &.{ parent_dir, "data" }));
    try helpers.writeFileAbsolute(
        io,
        try path.join(arena, &.{ parent_dir, "data", "postmaster.pid" }),
        "1234\n",
    );

    const run = try makeRecoveryRun(&fixture, fixture_paths.root, fixture_paths.tmp_base, "abc123");
    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);

    try testing.expectEqual(@as(usize, 1), summary.removed);
    try testing.expectEqual(@as(usize, 0), summary.unresolved);
    try testing.expect(!helpers.fileExists(io, run.root_dir));
    try testing.expect(!helpers.fileExists(io, run.socket_dir));
    try testing.expect(helpers.fileExists(io, try path.join(arena, &.{ parent_dir, "log" })));
    try testing.expect(helpers.fileExists(
        io,
        try path.join(arena, &.{ parent_dir, "data", "postmaster.pid" }),
    ));
    try testing.expect(mem.find(u8, fixture.stderr.buffered(), run.root_dir) != null);
}

test "clean leaves an active run untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const run = try makeRecoveryRun(&fixture, fixture_paths.root, fixture_paths.tmp_base, "abc124");
    const marker_path = try path.join(arena, &.{ run.root_dir, marker_file });
    const lock = try Dir.openFileAbsolute(io, marker_path, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer lock.close(io);

    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.active);
    try testing.expect(helpers.fileExists(io, run.root_dir));
    try testing.expect(helpers.fileExists(io, run.socket_dir));
    try testing.expect(mem.find(u8, fixture.stderr.buffered(), "ActiveRun") != null);
    try testing.expect(mem.find(u8, fixture.stderr.buffered(), run.socket_dir) != null);
}

test "clean leaves a live or unverified run untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const run = try makeRecoveryRun(&fixture, fixture_paths.root, fixture_paths.tmp_base, "abc125");
    try helpers.writeFileAbsolute(
        io,
        try path.join(arena, &.{ run.root_dir, "data", "postmaster.pid" }),
        "1234\n",
    );
    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.unresolved);
    try testing.expect(helpers.fileExists(io, run.root_dir));
    try testing.expect(helpers.fileExists(io, run.socket_dir));
    const error_text = fixture.stderr.buffered();
    try testing.expect(mem.find(u8, error_text, "PostmasterPidPresent") != null);
    try testing.expect(mem.find(u8, error_text, run.root_dir) != null);
    try testing.expect(mem.find(u8, error_text, run.socket_dir) != null);
}

test "clean leaves a run whose server lock is held untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const run = try makeRecoveryRun(&fixture, fixture_paths.root, fixture_paths.tmp_base, "abc126");
    const marker_path = try path.join(arena, &.{ run.socket_dir, marker_file });
    const lock = try Dir.openFileAbsolute(io, marker_path, .{
        .mode = .read_write,
        .allow_directory = false,
        .follow_symlinks = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });
    defer lock.close(io);

    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.unresolved);
    try testing.expect(helpers.fileExists(io, run.root_dir));
    try testing.expect(helpers.fileExists(io, run.socket_dir));
    try testing.expect(mem.find(u8, fixture.stderr.buffered(), "ActiveChild") != null);
}

test "clean requires matching markers on both directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const run = try makeRecoveryRun(&fixture, fixture_paths.root, fixture_paths.tmp_base, "abc127");
    try Dir.deleteFileAbsolute(io, try path.join(arena, &.{ run.socket_dir, marker_file }));

    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.unresolved);
    try testing.expect(helpers.fileExists(io, run.root_dir));
    try testing.expect(helpers.fileExists(io, run.socket_dir));
    try testing.expect(mem.find(u8, fixture.stderr.buffered(), run.socket_dir) != null);
}

test "clean leaves a symlink candidate and its target untouched" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const parent_dir = try path.join(arena, &.{ fixture_paths.root, ".pguana" });
    try helpers.makeDirPath(&fixture.ctx, parent_dir);
    const target_dir = try path.join(arena, &.{ fixture_paths.root, "target" });
    try Dir.createDirAbsolute(io, target_dir, .default_dir);
    const target_file = try path.join(arena, &.{ target_dir, "keep" });
    try helpers.writeFileAbsolute(io, target_file, "keep\n");
    const link_path = try path.join(arena, &.{ parent_dir, "ephemeral-abc128" });
    try Dir.symLinkAbsolute(io, target_dir, link_path, .{ .is_directory = true });

    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.unresolved);
    try testing.expect(helpers.fileExists(io, target_file));
    const stat = try Dir.cwd().statFile(io, link_path, .{ .follow_symlinks = false });
    try testing.expect(stat.kind == .sym_link);
}

test "clean rejects a symlinked .pguana directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const target_dir = try path.join(arena, &.{ fixture_paths.root, "real-pguana" });
    try Dir.createDirAbsolute(io, target_dir, .default_dir);
    const target_file = try path.join(arena, &.{ target_dir, "keep" });
    try helpers.writeFileAbsolute(io, target_file, "keep\n");
    const link_path = try path.join(arena, &.{ fixture_paths.root, ".pguana" });
    try Dir.symLinkAbsolute(io, target_dir, link_path, .{ .is_directory = true });

    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.unresolved);
    try testing.expect(helpers.fileExists(io, target_file));
}

test "clean rejects a symlinked socket directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: testutil.Fixture = undefined;
    const fixture_paths = try initRecoveryFixture(&tmp, &fixture);
    defer fixture.deinit();

    const io = fixture.ctx.io;
    const arena = fixture.arena.allocator();
    const run = try makeRecoveryRun(&fixture, fixture_paths.root, fixture_paths.tmp_base, "abc129");
    const target_dir = try path.join(arena, &.{ fixture_paths.root, "real-socket" });
    try Dir.createDirAbsolute(io, target_dir, .default_dir);
    const marker = try runMarker(arena, run.root_dir, run.socket_dir);
    (try createMarker(io, target_dir, marker)).close(io);
    try Dir.cwd().deleteTree(io, run.socket_dir);
    try Dir.symLinkAbsolute(io, target_dir, run.socket_dir, .{ .is_directory = true });

    const summary = try recoverAbandoned(&fixture.ctx, fixture_paths.root);
    try testing.expectEqual(@as(usize, 0), summary.removed);
    try testing.expectEqual(@as(usize, 1), summary.unresolved);
    try testing.expect(helpers.fileExists(io, run.root_dir));
    try testing.expect(helpers.fileExists(io, target_dir));
    try testing.expect(mem.find(u8, fixture.stderr.buffered(), run.socket_dir) != null);
}
