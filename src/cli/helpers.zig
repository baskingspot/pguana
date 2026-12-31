//! Shared plumbing for the pguana command: the command context, subprocess
//! helpers, and the small text and path routines the subcommands share.

const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const path = Io.Dir.path;
const mem = std.mem;
const Allocator = mem.Allocator;
const testing = std.testing;

const cli = @import("cli");

pub const Context = struct {
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
    environ: std.process.Environ,
    environ_map: *std.process.Environ.Map,
    prog: []const u8,
};

/// The captured output and exit status of a child process.
pub const Capture = struct {
    term: std.process.Child.Term,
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
    const result = try std.process.run(gpa, io, .{ .argv = argv });
    return .{ .term = result.term, .stdout = result.stdout, .stderr = result.stderr };
}

/// Run `argv` with its standard streams discarded and report whether it
/// exited with status 0. A spawn or wait failure is also false.
pub fn runQuiet(io: Io, argv: []const []const u8) bool {
    var child = std.process.spawn(io, .{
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
    var child = try std.process.spawn(io, .{ .argv = argv });
    defer child.kill(io);
    const term = try child.wait(io);
    return exitCode(term);
}

pub fn exitCode(term: std.process.Child.Term) u8 {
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

/// Read a file, or null when it does not exist.
pub fn readFileIfExists(
    allocator: Allocator,
    io: Io,
    file_path: []const u8,
    limit: usize,
) !?[]u8 {
    return Dir.cwd().readFileAlloc(io, file_path, allocator, .limited(limit)) catch |err| {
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

pub fn resolveAbsolute(allocator: Allocator, io: Io, value: []const u8) ![]const u8 {
    if (path.isAbsolute(value)) return value;
    const cwd: []const u8 = try std.process.currentPathAlloc(io, allocator);
    return path.resolveAlloc(allocator, &.{ cwd, value });
}

/// A SQL identifier, always double-quoted with embedded quotes doubled.
pub fn quoteIdent(allocator: Allocator, name: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(allocator, '"');
    for (name) |byte| {
        if (byte == '"') try out.append(allocator, '"');
        try out.append(allocator, byte);
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

/// A single-quoted postgresql.conf string with embedded apostrophes doubled.
pub fn escapeConfigString(allocator: Allocator, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (value) |byte| {
        if (byte == '\'') try out.append(allocator, '\'');
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}

/// Prefix an absolute install target with a DESTDIR, if one was given.
pub fn applyDestdir(
    allocator: Allocator,
    destdir: ?[]const u8,
    target: []const u8,
) ![]const u8 {
    const prefix = destdir orelse return target;
    var end = prefix.len;
    while (end > 0 and prefix[end - 1] == '/') end -= 1;
    const trimmed = prefix[0..end];
    if (trimmed.len == 0) return target;
    if (target.len > 0 and target[0] == '/') {
        return allocator.print("{s}{s}", .{ trimmed, target });
    }
    return allocator.print("{s}/{s}", .{ trimmed, target });
}

/// Let a child write to one file from stdout and stderr in arrival order.
pub fn spawnWithFile(
    io: Io,
    argv: []const []const u8,
    environ_map: ?*const std.process.Environ.Map,
    cwd: std.process.Child.Cwd,
    file: Io.File,
) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = argv,
        .environ_map = environ_map,
        .cwd = cwd,
        .stdin = .ignore,
        .stdout = .{ .file = file },
        .stderr = .{ .file = file },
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
