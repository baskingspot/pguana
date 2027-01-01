//! Postgres allocation primitive shared by the tracked allocator and its metadata.

const std = @import("std");
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

const c = @import("pguana_c");

pub inline fn alloc(mc: c.MemoryContext, len: usize, alignment: Alignment) ?[*]u8 {
    if (len > c.MaxAllocSize) return null;
    const size: usize = if (len == 0) 1 else len;
    const align_bytes = alignment.toByteUnits();
    const p = if (align_bytes > @sizeOf(usize))
        c.MemoryContextAllocAligned(mc, size, align_bytes, c.MCXT_ALLOC_NO_OOM)
    else
        c.MemoryContextAllocExtended(mc, size, c.MCXT_ALLOC_NO_OOM);
    const ptr = p orelse return null;
    const bytes: [*]u8 = @ptrCast(ptr);
    return bytes;
}

/// Tracker tables span transactions and outlive the contexts they observe.
/// They must bypass Tracker.record to avoid recursion.
pub const debug_allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &.{
        .alloc = debugAlloc,
        .resize = Allocator.noResize,
        .remap = Allocator.noRemap,
        .free = debugFree,
    },
};

fn debugAlloc(_: *anyopaque, len: usize, alignment: Alignment, _: usize) ?[*]u8 {
    return alloc(c.TopMemoryContext, len, alignment);
}

fn debugFree(_: *anyopaque, memory: []u8, _: Alignment, _: usize) void {
    if (memory.len > 0) c.pfree(@ptrCast(memory.ptr));
}
