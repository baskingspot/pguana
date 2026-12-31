//! Memory: std.mem.Allocator over PostgreSQL memory contexts, and a small
//! MemoryContext wrapper. Allocations use the NO_OOM palloc paths, so a
//! failure returns null instead of longjmping through Zig frames.

const std = @import("std");

const raw = @import("pguana_raw");

pub const Allocator = std.mem.Allocator;

pub const MemoryContext = raw.MemoryContext;

pub fn currentContext() MemoryContext {
    return raw.CurrentMemoryContext;
}

/// A `std.mem.Allocator` over CurrentMemoryContext.
pub fn allocator() Allocator {
    return contextAllocator(raw.CurrentMemoryContext);
}

/// A `std.mem.Allocator` pinned to one memory context.
pub fn contextAllocator(ctx: MemoryContext) Allocator {
    return .{ .ptr = @ptrCast(ctx), .vtable = &vtable };
}

const vtable: Allocator.VTable = .{
    .alloc = vtableAlloc,
    .resize = vtableResize,
    .remap = vtableRemap,
    .free = vtableFree,
};

fn vtableAlloc(
    ctx: *anyopaque,
    len: usize,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) ?[*]u8 {
    _ = ret_addr;
    if (len > raw.MaxAllocSize) return null;
    const mc: MemoryContext = @ptrCast(@alignCast(ctx));
    const size: usize = if (len == 0) 1 else len;
    const align_bytes = alignment.toByteUnits();
    const p = if (align_bytes > @sizeOf(usize))
        raw.MemoryContextAllocAligned(mc, size, align_bytes, raw.MCXT_ALLOC_NO_OOM)
    else
        raw.MemoryContextAllocExtended(mc, size, raw.MCXT_ALLOC_NO_OOM);
    const ptr = p orelse return null;
    return @as([*]u8, @ptrCast(ptr));
}

fn vtableResize(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    _ = ctx;
    _ = memory;
    _ = alignment;
    _ = new_len;
    _ = ret_addr;
    return false;
}

fn vtableRemap(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    _ = ctx;
    _ = memory;
    _ = alignment;
    _ = new_len;
    _ = ret_addr;
    return null;
}

fn vtableFree(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    ret_addr: usize,
) void {
    _ = ctx;
    _ = alignment;
    _ = ret_addr;
    if (memory.len > 0) raw.pfree(@ptrCast(memory.ptr));
}

/// A child memory context in CurrentMemoryContext's parent chain.
pub fn createContext(name: [*:0]const u8) MemoryContext {
    return raw.AllocSetContextCreateInternal(
        raw.CurrentMemoryContext,
        name,
        @intCast(raw.ALLOCSET_DEFAULT_MINSIZE),
        @intCast(raw.ALLOCSET_DEFAULT_INITSIZE),
        @intCast(raw.ALLOCSET_DEFAULT_MAXSIZE),
    );
}

pub fn resetContext(ctx: MemoryContext) void {
    raw.MemoryContextReset(ctx);
}

pub fn deleteContext(ctx: MemoryContext) void {
    raw.MemoryContextDelete(ctx);
}

pub fn switchTo(ctx: MemoryContext) MemoryContext {
    return raw.MemoryContextSwitchTo(ctx);
}
