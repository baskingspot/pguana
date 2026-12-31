//! Memory: std.mem.Allocator over PostgreSQL memory contexts, and a small
//! MemoryContext wrapper. Allocations use the NO_OOM palloc paths, so a
//! failure returns null instead of longjmping through Zig frames.

const std = @import("std");
const assert = std.debug.assert;
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

const c = @import("pguana_c");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const MemoryContext = c.MemoryContext;

const Tracker = if (runtime_safety) struct {
    const c_allocator = std.heap.c_allocator;

    const Entry = struct {
        len: usize,
        alignment: Alignment,
        mc: MemoryContext,
    };

    const ContextState = struct {
        mc: MemoryContext,
        cb: c.MemoryContextCallback,
    };

    var entries: std.AutoHashMapUnmanaged(usize, Entry) = .empty;
    var contexts: std.AutoHashMapUnmanaged(usize, *ContextState) = .empty;

    fn ensureCallback(mc: MemoryContext) void {
        const key = @intFromPtr(mc);
        if (contexts.getPtr(key) != null) return;
        const state = c_allocator.create(ContextState) catch
            @panic("pguana: debug tracker out of memory");
        state.* = .{
            .mc = mc,
            .cb = .{
                .func = onReset,
                .arg = @ptrCast(state),
                .next = null,
            },
        };
        contexts.put(c_allocator, key, state) catch {
            c_allocator.destroy(state);
            @panic("pguana: debug tracker out of memory");
        };
        c.MemoryContextRegisterResetCallback(mc, &state.cb);
    }

    fn record(mc: MemoryContext, ptr: [*]u8, len: usize, alignment: Alignment) void {
        const key = @intFromPtr(ptr);
        if (entries.getPtr(key) != null) @panic("pguana: palloc returned a live pointer");
        ensureCallback(mc);
        entries.put(c_allocator, key, .{
            .len = len,
            .alignment = alignment,
            .mc = mc,
        }) catch @panic("pguana: debug tracker out of memory");
        if (len > 0) @memset(ptr[0..len], 0xaa);
    }

    fn freeChecked(memory: []u8, alignment: Alignment, pinned_mc: ?MemoryContext) void {
        if (memory.len == 0) return;
        const key = @intFromPtr(memory.ptr);
        const entry = entries.getPtr(key) orelse
            @panic("pguana: palloc free of unknown pointer (double free or stale memory)");
        if (entry.len != memory.len) @panic("pguana: palloc free size mismatch");
        if (entry.alignment != alignment) @panic("pguana: palloc free alignment mismatch");
        if (pinned_mc) |mc| {
            if (@intFromPtr(entry.mc) != @intFromPtr(mc)) {
                @panic("pguana: palloc free from wrong memory context");
            }
        }
        @memset(memory, 0xaa);
        _ = entries.remove(key);
        c.pfree(@ptrCast(memory.ptr));
    }

    fn onReset(arg: ?*anyopaque) callconv(.c) void {
        const raw = arg orelse @panic("pguana: reset callback has no state");
        const state: *ContextState = @ptrCast(@alignCast(raw));
        const mc = state.mc;
        var keys: std.ArrayList(usize) = .empty;
        defer keys.deinit(c_allocator);
        var it = entries.iterator();
        while (it.next()) |kv| {
            if (@intFromPtr(kv.value_ptr.mc) == @intFromPtr(mc)) {
                keys.append(c_allocator, kv.key_ptr.*) catch
                    @panic("pguana: debug tracker out of memory");
            }
        }
        for (keys.items) |key| {
            const entry = entries.getPtr(key) orelse continue;
            if (entry.len > 0) {
                const ptr: [*]u8 = @ptrFromInt(key);
                @memset(ptr[0..entry.len], 0xdd);
            }
            _ = entries.remove(key);
        }
        _ = contexts.remove(@intFromPtr(mc));
        c_allocator.destroy(state);
    }
} else struct {};

comptime {
    if (!runtime_safety) assert(@sizeOf(Tracker) == 0);
}

pub fn currentContext() MemoryContext {
    return c.CurrentMemoryContext;
}

/// The `std.mem.Allocator` over `CurrentMemoryContext`.
///
/// Like `std.heap.c_allocator`, this is a singleton with no state of its own:
/// each allocation goes to whichever context is current when it runs.
pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &current_vtable,
};

/// A `std.mem.Allocator` pinned to one memory context.
pub fn contextAllocator(ctx: MemoryContext) Allocator {
    return .{ .ptr = @ptrCast(ctx), .vtable = &pinned_vtable };
}

const current_vtable: Allocator.VTable = .{
    .alloc = currentAlloc,
    .resize = Allocator.noResize,
    .remap = Allocator.noRemap,
    .free = currentFree,
};

const pinned_vtable: Allocator.VTable = .{
    .alloc = pinnedAlloc,
    .resize = Allocator.noResize,
    .remap = Allocator.noRemap,
    .free = pinnedFree,
};

fn currentAlloc(
    ctx: *anyopaque,
    len: usize,
    alignment: Alignment,
    ret_addr: usize,
) ?[*]u8 {
    _ = ctx;
    _ = ret_addr;
    return pallocAlloc(c.CurrentMemoryContext, len, alignment);
}

fn pinnedAlloc(
    ctx: *anyopaque,
    len: usize,
    alignment: Alignment,
    ret_addr: usize,
) ?[*]u8 {
    _ = ret_addr;
    const mc: MemoryContext = @ptrCast(@alignCast(ctx));
    return pallocAlloc(mc, len, alignment);
}

fn pallocAlloc(mc: MemoryContext, len: usize, alignment: Alignment) ?[*]u8 {
    if (len > c.MaxAllocSize) return null;
    const size: usize = if (len == 0) 1 else len;
    const align_bytes = alignment.toByteUnits();
    const p = if (align_bytes > @sizeOf(usize))
        c.MemoryContextAllocAligned(mc, size, align_bytes, c.MCXT_ALLOC_NO_OOM)
    else
        c.MemoryContextAllocExtended(mc, size, c.MCXT_ALLOC_NO_OOM);
    const ptr = p orelse return null;
    const bytes: [*]u8 = @ptrCast(ptr);
    if (comptime runtime_safety) Tracker.record(mc, bytes, len, alignment);
    return bytes;
}

fn currentFree(
    ctx: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    ret_addr: usize,
) void {
    _ = ctx;
    _ = ret_addr;
    if (comptime runtime_safety) {
        Tracker.freeChecked(memory, alignment, null);
    } else if (memory.len > 0) {
        c.pfree(@ptrCast(memory.ptr));
    }
}

fn pinnedFree(
    ctx: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    ret_addr: usize,
) void {
    _ = ret_addr;
    if (comptime runtime_safety) {
        const mc: MemoryContext = @ptrCast(@alignCast(ctx));
        Tracker.freeChecked(memory, alignment, mc);
    } else if (memory.len > 0) {
        c.pfree(@ptrCast(memory.ptr));
    }
}

/// A child memory context in CurrentMemoryContext's parent chain.
pub fn createContext(name: [*:0]const u8) MemoryContext {
    return createChildContext(c.CurrentMemoryContext, name);
}

/// A child memory context under `parent`.
pub fn createChildContext(parent: MemoryContext, name: [*:0]const u8) MemoryContext {
    return c.AllocSetContextCreateInternal(
        parent,
        name,
        @intCast(c.ALLOCSET_DEFAULT_MINSIZE),
        @intCast(c.ALLOCSET_DEFAULT_INITSIZE),
        @intCast(c.ALLOCSET_DEFAULT_MAXSIZE),
    );
}

pub fn resetContext(ctx: MemoryContext) void {
    c.MemoryContextReset(ctx);
}

pub fn deleteContext(ctx: MemoryContext) void {
    assert(ctx != null);
    assert(ctx != c.CurrentMemoryContext);
    c.MemoryContextDelete(ctx);
}

pub fn switchTo(ctx: MemoryContext) MemoryContext {
    return c.MemoryContextSwitchTo(ctx);
}
