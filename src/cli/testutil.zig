//! A stack fixture for the CLI's unit tests: fixed writers, an arena, and a
//! testing Io.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;

const helpers = @import("helpers.zig");

pub const Fixture = struct {
    arena: std.heap.ArenaAllocator = undefined,
    env_map: std.process.Environ.Map = undefined,
    out_buffer: [4096]u8 = undefined,
    err_buffer: [4096]u8 = undefined,
    stdout: Io.Writer = undefined,
    stderr: Io.Writer = undefined,
    ctx: helpers.Context = undefined,

    pub fn init(self: *Fixture) void {
        self.arena = .init(testing.allocator);
        self.env_map = .init(testing.allocator);
        self.stdout = .fixed(&self.out_buffer);
        self.stderr = .fixed(&self.err_buffer);
        self.ctx = .{
            .io = testing.io,
            .gpa = testing.allocator,
            .arena = self.arena.allocator(),
            .stdout = &self.stdout,
            .stderr = &self.stderr,
            .environ = std.process.Environ.empty,
            .environ_map = &self.env_map,
            .prog = "pguana",
        };
    }

    pub fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.env_map.deinit();
        self.* = undefined;
    }
};
