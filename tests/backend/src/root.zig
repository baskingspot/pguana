//! Internal backend checks for pguana. These tests may use `pguana.c` to
//! cross-check the safe wrappers against PostgreSQL directly.

const std = @import("std");
const testing = std.testing;

const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{},
});

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("function hooks preserve the previous slot", testHookChain, .{}),
        pguana.case("memory contexts match PostgreSQL ownership", testMemoryContext, .{}),
        pguana.case("node lists reject the wrong node tag", testListTag, .{
            .expect_error = .{
                .sqlstate = .internal_error,
                .message_contains = "unexpected node tag",
            },
        }),
    },
});

fn testMemoryContext() !void {
    const Context = pguana.MemoryContext;
    const caller: Context = .current();
    const parent: Context = try .init("pguana parent", .{});
    defer parent.deinit();
    const child: Context = try .init("pguana child", .{ .parent = parent });
    defer child.deinit();
    // Ask Postgres directly so the test does not depend on pguana's tracker.
    const c = pguana.c;
    try testing.expect(c.MemoryContextGetParent(parent.raw) == caller.raw);
    try testing.expect(c.MemoryContextGetParent(child.raw) == parent.raw);
    const pinned = parent.allocator();
    const dynamic = pguana.allocator;
    {
        const previous = child.switchTo();
        defer _ = previous.switchTo();
        try testing.expect(previous.raw == caller.raw);
        try testing.expect(Context.current().raw == child.raw);
        const buf = try pinned.alloc(u8, 8);
        defer pinned.free(buf);
        const temp = try dynamic.alloc(u8, 8);
        try testing.expect(c.GetMemoryChunkContext(buf.ptr) == parent.raw);
        try testing.expect(c.GetMemoryChunkContext(temp.ptr) == child.raw);
        child.reset();
    }
    try testing.expect(Context.current().raw == caller.raw);
    const bytes = try child.allocator().alloc(u8, 8);
    child.allocator().free(bytes);
}

fn testListTag() !void {
    const statements = try pguana.parse.raw("SELECT 1");
    _ = try pguana.List(pguana.UpdateStmt).init(statements.raw);
}

const Chain = struct {
    const c = pguana.c;
    const params = @typeInfo(pguana.hookFn(c.fmgr_hook_type)).@"fn".param_types;
    var starts: usize = 0;
    var ends: usize = 0;
    var previous_ends: usize = 0;

    fn previous(event: params[0].?, _: params[1].?, slot: params[2].?) callconv(.c) void {
        if (event == c.FHET_START) slot[0] = 123;
        if (event == c.FHET_END and slot[0] == 123) previous_ends += 1;
    }

    fn needs(_: pguana.Oid) bool {
        return true;
    }

    fn observe(args: *const pguana.FunctionHookArgs) void {
        switch (args.event) {
            .start => {
                const counter = args.getOrInit(usize, 0) catch |e| pguana.rethrow(e);
                counter.* += 1;
                starts += 1;
            },
            .end => if (args.state(usize)) |count| {
                ends += count.*;
            },
            else => {},
        }
    }
};

fn testHookChain() !void {
    const c = pguana.c;
    const old = c.fmgr_hook;
    defer c.fmgr_hook = old;
    c.fmgr_hook = Chain.previous;
    Chain.starts = 0;
    Chain.ends = 0;
    Chain.previous_ends = 0;
    pguana.hooks.fmgr.set(.{ .needs = Chain.needs, .hook = Chain.observe });
    defer pguana.hooks.fmgr.remove();
    const context: pguana.MemoryContext = try .init("hook chain", .{});
    defer context.deinit();
    var info = std.mem.zeroes(c.FmgrInfo);
    info.fn_mcxt = context.raw;
    var private: c.Datum = 0;
    for (0..2) |_| {
        for (0..2) |_| {
            c.fmgr_hook.?(c.FHET_START, &info, &private);
            c.fmgr_hook.?(c.FHET_END, &info, &private);
        }
        context.reset();
    }
    try testing.expectEqual(4, Chain.starts);
    try testing.expectEqual(4, Chain.previous_ends);
    // Each context lifetime sees counters 1 then 2, at the same slot address.
    try testing.expectEqual(6, Chain.ends);
}
