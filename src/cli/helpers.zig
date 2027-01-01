//! Shared plumbing for the pguana command: the command context, subprocess
//! helpers, and the small text and path routines the subcommands share.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const mem = std.mem;
const Allocator = mem.Allocator;
const process = std.process;
const testing = std.testing;

const cli = @import("cli");

const wire = @import("wire.zig");

pub const Context = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    environ: process.Environ,
    environ_map: *process.Environ.Map,
    prog: []const u8,
};

/// The captured output and exit status of a child process.
pub const Capture = struct {
    term: process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *Capture, gpa: Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        self.* = undefined;
    }
};

/// Run `argv`, wait for it, and capture its stdout and stderr.
pub fn runCapture(gpa: Allocator, io: Io, argv: []const []const u8) !Capture {
    const result = try process.run(gpa, io, .{ .argv = argv });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

/// Run `argv` with its standard streams discarded and report whether it
/// exited with status 0. A spawn or wait failure is also false.
pub fn runQuiet(io: Io, argv: []const []const u8) bool {
    var child = process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    defer child.kill(io);
    const term = child.wait(io) catch return false;
    return term.success();
}

/// Run `argv` with standard streams inherited, and return its exit code.
pub fn runInherited(io: Io, argv: []const []const u8) !u8 {
    var child = try process.spawn(io, .{ .argv = argv });
    defer child.kill(io);
    const term = try child.wait(io);
    return exitCode(term);
}

pub fn exitCode(term: process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        else => 1,
    };
}

/// Print a diagnostic and the usage text, then return error.Usage. The main
/// dispatch maps error.Usage to exit code 2.
pub fn usage(
    ctx: *Context,
    usage_text: []const u8,
    comptime fmt: []const u8,
    args: anytype,
) error{Usage} {
    ctx.stderr.print("{s}: " ++ fmt ++ "\n", .{ctx.prog} ++ args) catch return error.Usage;
    ctx.stderr.writeAll(usage_text) catch return error.Usage;
    return error.Usage;
}

pub fn usageUnexpected(
    ctx: *Context,
    usage_text: []const u8,
    tok: cli.Token,
) error{Usage} {
    return switch (tok) {
        .positional => |value| usage(ctx, usage_text, "unexpected argument '{s}'", .{value}),
        .option => |opt| usage(ctx, usage_text, "unknown option '{f}'", .{opt}),
    };
}

pub fn showHelp(ctx: *Context, usage_text: []const u8) !u8 {
    try ctx.stdout.writeAll(usage_text);
    return 0;
}

/// Print a pguana-prefixed diagnostic to stderr.
pub fn report(ctx: *Context, comptime fmt: []const u8, args: anytype) !void {
    try ctx.stderr.print("{s}: " ++ fmt ++ "\n", .{ctx.prog} ++ args);
}

/// Connect to a cluster, reporting a rejected startup or a raw connect error
/// with the same wording as the CLI subcommands. `cluster_label` names the
/// endpoint, such as "dev cluster" or "cluster".
pub fn connectClient(
    ctx: *Context,
    socket_dir: []const u8,
    port: u16,
    database: []const u8,
    cluster_label: []const u8,
) !wire.Client {
    var failure: ?wire.Failure = null;
    defer {
        if (failure) |*info| info.deinit();
    }
    return wire.connect(ctx.gpa, ctx.io, .{
        .socket_dir = socket_dir,
        .port = port,
        .database = database,
    }, &failure) catch |err| {
        if (failure) |*info| {
            try wire.printError(ctx.stderr, "connection rejected", &info.error_info);
        } else {
            try report(ctx, "cannot connect to {s}: {s}", .{ cluster_label, @errorName(err) });
        }
        return error.Reported;
    };
}

/// The value of an option, or a usage error naming the option.
pub fn takeValue(
    ctx: *Context,
    args: *cli.Args,
    opt: cli.Option,
    usage_text: []const u8,
) error{Usage}![]const u8 {
    if (args.takeValue(opt)) |value| return value;
    return usage(ctx, usage_text, "{f} needs a value", .{opt});
}

pub fn fileExists(io: Io, file_path: []const u8) bool {
    Dir.cwd().access(io, file_path, .{}) catch return false;
    return true;
}

/// Find `<name>.so` or `<name>.dylib` in `lib_dir`, returning the file name.
pub fn findLibrary(
    arena: Allocator,
    io: Io,
    lib_dir: []const u8,
    name: []const u8,
) !?[]const u8 {
    for ([_][]const u8{ "so", "dylib" }) |suffix| {
        const candidate = try arena.print("{s}.{s}", .{ name, suffix });
        if (fileExists(io, try path.join(arena, &.{ lib_dir, candidate }))) return candidate;
    }
    return null;
}

pub fn libSuffix(file: []const u8) []const u8 {
    if (mem.endsWith(u8, file, ".dylib")) return "dylib";
    return "so";
}

/// Read a file, or null when it does not exist.
pub fn readFileIfExists(
    gpa: Allocator,
    io: Io,
    file_path: []const u8,
    limit: usize,
) !?[]u8 {
    return Dir.cwd().readFileAlloc(io, file_path, gpa, .limited(limit)) catch |err| {
        return switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    };
}

pub fn writeFileAbsolute(io: Io, file_path: []const u8, data: []const u8) !void {
    var file = try Dir.createFileAbsolute(io, file_path, .{ .truncate = true });
    defer file.close(io);
    try file.writeStreamingAll(io, data);
}

pub fn makeDirPath(ctx: *Context, dir_path: []const u8) !void {
    Dir.cwd().createDirPath(ctx.io, dir_path) catch |err| {
        try report(ctx, "cannot create directory '{s}': {s}", .{ dir_path, @errorName(err) });
        return error.Reported;
    };
}

pub fn resolveAbsolute(gpa: Allocator, io: Io, value: []const u8) ![]const u8 {
    if (path.isAbsolute(value)) return value;
    const cwd: []const u8 = try process.currentPathAlloc(io, gpa);
    return path.resolveAlloc(gpa, &.{ cwd, value });
}

/// Rewrite the control file's module_pathname from the bare library name used
/// by dev and test clusters to `$libdir/<name>` for a packaged or installed
/// extension. Leaves content unchanged when the line is not found.
pub fn controlForInstall(arena: Allocator, content: []const u8, name: []const u8) ![]const u8 {
    const needle = try arena.print("module_pathname = '{s}'", .{name});
    const idx = mem.find(u8, content, needle) orelse return content;
    const replacement = try arena.print("module_pathname = '$libdir/{s}'", .{name});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, content[0..idx]);
    try out.appendSlice(arena, replacement);
    try out.appendSlice(arena, content[idx + needle.len ..]);
    return out.toOwnedSlice(arena);
}

pub const destdir_hint =
    "the destination is not writable; " ++
    "pass --destdir DIR (zig build install-pg -- --destdir DIR) " ++
    "or point PG_CONFIG at a writable PostgreSQL install";

/// Copy every file in `src_dir_path` into `dest_dir_path`, rewriting the
/// `<name>.control` file for an installed extension. On copy failure, report
/// the error and `copy_failure_hint` when given.
pub fn copyExtensionFiles(
    ctx: *Context,
    src_dir_path: []const u8,
    dest_dir_path: []const u8,
    name: []const u8,
    copy_failure_hint: ?[]const u8,
) !void {
    const io = ctx.io;
    const arena = ctx.arena;
    var src_dir = Dir.openDirAbsolute(io, src_dir_path, .{ .iterate = true }) catch |err| {
        try report(ctx, "cannot open {s}: {s}", .{ src_dir_path, @errorName(err) });
        return error.Reported;
    };
    defer src_dir.close(io);

    const control_name = try arena.print("{s}.control", .{name});
    var iterator = src_dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        const file_name = try arena.dupe(u8, entry.name);
        const src = try path.join(arena, &.{ src_dir_path, file_name });
        const dest = try path.join(arena, &.{ dest_dir_path, file_name });
        if (mem.eql(u8, file_name, control_name)) {
            const content = (try readFileIfExists(arena, io, src, 1 << 20)) orelse {
                try report(ctx, "cannot read '{s}'", .{src});
                return error.Reported;
            };
            const installed = try controlForInstall(arena, content, name);
            try writeFileAbsolute(io, dest, installed);
        } else {
            Dir.copyFileAbsolute(src, dest, io, .{ .make_path = true }) catch |err| {
                try report(ctx, "cannot copy '{s}' to '{s}': {s}", .{
                    src,
                    dest,
                    @errorName(err),
                });
                if (copy_failure_hint) |hint| try report(ctx, "{s}", .{hint});
                return error.Reported;
            };
        }
    }
}

/// A SQL identifier, always double-quoted with embedded quotes doubled.
pub fn quoteIdent(gpa: Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(gpa, '"');
    for (name) |byte| {
        if (byte == '"') try out.append(gpa, '"');
        try out.append(gpa, byte);
    }
    try out.append(gpa, '"');
    return out.toOwnedSlice(gpa);
}

/// A single-quoted postgresql.conf string with embedded apostrophes doubled.
pub fn escapeConfigString(gpa: Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |byte| {
        if (byte == '\'') try out.append(gpa, '\'');
        try out.append(gpa, byte);
    }
    return out.toOwnedSlice(gpa);
}

/// Prefix an absolute install target with a DESTDIR, if one was given.
pub fn applyDestdir(
    gpa: Allocator,
    destdir: ?[]const u8,
    target: []const u8,
) ![]const u8 {
    const prefix = destdir orelse return target;
    var end = prefix.len;
    while (end > 0 and prefix[end - 1] == '/') end -= 1;
    const trimmed = prefix[0..end];
    if (trimmed.len == 0) return target;
    if (target.len > 0 and target[0] == '/') {
        return gpa.print("{s}{s}", .{ trimmed, target });
    }
    return gpa.print("{s}/{s}", .{ trimmed, target });
}

/// Let a child write to one file from stdout and stderr in arrival order.
pub fn spawnWithFile(
    io: Io,
    argv: []const []const u8,
    environ_map: ?*const process.Environ.Map,
    cwd: process.Child.Cwd,
    file: Io.File,
    inherit_files: []const Io.File,
) !process.Child {
    return process.spawn(io, .{
        .argv = argv,
        .environ_map = environ_map,
        .cwd = cwd,
        .stdin = .ignore,
        .stdout = .{ .file = file },
        .stderr = .{ .file = file },
        .inherit_files = inherit_files,
    });
}

test "quoteIdent doubles embedded quotes" {
    const got = try quoteIdent(testing.allocator, "a\"b");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("\"a\"\"b\"", got);
}

test "escapeConfigString doubles apostrophes" {
    const got = try escapeConfigString(testing.allocator, "a'b");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("a''b", got);
}

test "applyDestdir prefixes an absolute target" {
    const got = try applyDestdir(testing.allocator, "/tmp/stage/", "/usr/lib/pg");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("/tmp/stage/usr/lib/pg", got);
}
