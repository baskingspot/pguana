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
    _ = try pguana.List(pguana.nodes.UpdateStmt).init(statements.raw);
}
