//! Memory: std.mem.Allocator over PostgreSQL memory contexts, and a small
//! MemoryContext wrapper. Allocations use the NO_OOM palloc paths, so a
//! failure returns null instead of longjmping through Zig frames.

const std = @import("std");
const assert = std.debug.assert;
const Alignment = std.mem.Alignment;
const Allocator = std.mem.Allocator;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const pg_alloc = @import("pg_alloc.zig");
const debug_allocator = pg_alloc.debug_allocator;

const runtime_safety = @import("builtin").mode.runtimeSafety();

/// A handle to a Postgres memory context. Copies refer to the same context.
/// Only the owner calls `deinit`, before the parent resets or deletes it.
pub const MemoryContext = struct {
    raw: c.MemoryContext,

    pub const Options = struct {
        /// Defaults to the current context at the time of `init`.
        parent: ?MemoryContext = null,
    };

    /// Create an AllocSet child. Postgres retains the name, so it must be static.
    pub fn init(comptime name: [:0]const u8, options: Options) err.Error!MemoryContext {
        const parent = options.parent orelse current();
        return .{ .raw = try guard.call(c.AllocSetContextCreateInternal, .{
            parent.raw,
            name.ptr,
            c.ALLOCSET_DEFAULT_MINSIZE,
            c.ALLOCSET_DEFAULT_INITSIZE,
            c.ALLOCSET_DEFAULT_MAXSIZE,
        }) };
    }

    /// Borrow the current context. Do not call `deinit` on this handle.
    pub fn current() MemoryContext {
        return .{ .raw = c.CurrentMemoryContext };
    }

    /// Pin allocations to this context even when the current context changes.
    /// The allocator remains valid across resets, but its allocations do not:
    /// free them or copy what you keep before this context resets or is
    /// deleted. Use it when a result must outlive the current context, such as
    /// a value returned after `conn.finish()`.
    pub fn allocator(self: MemoryContext) Allocator {
        return .{ .ptr = @ptrCast(self.raw), .vtable = &pinned_vtable };
    }

    /// Free all allocations and delete child contexts. Keep this context for reuse.
    pub fn reset(self: MemoryContext) void {
        c.MemoryContextReset(self.raw);
    }

    /// Make this context current and return the previous, borrowed context.
    pub fn switchTo(self: MemoryContext) MemoryContext {
        return .{ .raw = c.MemoryContextSwitchTo(self.raw) };
    }

    /// Delete this context and its children. Restore the previous context first.
    pub fn deinit(self: MemoryContext) void {
        assert(self.raw != null);
        assert(self.raw != c.CurrentMemoryContext);
        c.MemoryContextDelete(self.raw);
    }
};

const Tracker = if (runtime_safety) struct {
    const Entry = struct {
        len: usize,
        alignment: Alignment,
        mc: c.MemoryContext,
    };

    const ContextState = struct {
        mc: c.MemoryContext,
        cb: c.MemoryContextCallback,
    };

    var entries: std.AutoHashMapUnmanaged(usize, Entry) = .empty;
    var contexts: std.AutoHashMapUnmanaged(usize, *ContextState) = .empty;

    fn ensureCallback(mc: c.MemoryContext) void {
        const key = @intFromPtr(mc);
        if (contexts.getPtr(key) != null) return;
        const state = debug_allocator.create(ContextState) catch
            @panic("pguana: debug tracker out of memory");
        state.* = .{
            .mc = mc,
            .cb = .{
                .func = onReset,
                .arg = @ptrCast(state),
                .next = null,
            },
        };
        contexts.put(debug_allocator, key, state) catch {
            debug_allocator.destroy(state);
            @panic("pguana: debug tracker out of memory");
        };
        c.MemoryContextRegisterResetCallback(mc, &state.cb);
    }

    fn record(mc: c.MemoryContext, ptr: [*]u8, len: usize, alignment: Alignment) void {
        const key = @intFromPtr(ptr);
        if (entries.getPtr(key) != null) @panic("pguana: palloc returned a live pointer");
        ensureCallback(mc);
        entries.put(debug_allocator, key, .{
            .len = len,
            .alignment = alignment,
            .mc = mc,
        }) catch @panic("pguana: debug tracker out of memory");
        if (len > 0) @memset(ptr[0..len], 0xaa);
    }

    fn freeChecked(memory: []u8, alignment: Alignment, pinned_mc: ?c.MemoryContext) void {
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
        defer keys.deinit(debug_allocator);
        var it = entries.iterator();
        while (it.next()) |kv| {
            if (@intFromPtr(kv.value_ptr.mc) == @intFromPtr(mc)) {
                keys.append(debug_allocator, kv.key_ptr.*) catch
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
        debug_allocator.destroy(state);
    }
} else struct {};

comptime {
    if (!runtime_safety) assert(@sizeOf(Tracker) == 0);
}

/// The `std.mem.Allocator` over `CurrentMemoryContext`.
///
/// This singleton holds no state: each allocation goes to whichever context
/// is current when it runs. The allocation lives until that context resets or
/// `free` returns it; use `MemoryContext.allocator()` or `FnCall.allocator()`
/// when the result must outlive the current context.
pub const allocator: Allocator = .{
    .ptr = undefined,
    .vtable = &current_vtable,
};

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
    const mc: c.MemoryContext = @ptrCast(@alignCast(ctx));
    return pallocAlloc(mc, len, alignment);
}

fn pallocAlloc(mc: c.MemoryContext, len: usize, alignment: Alignment) ?[*]u8 {
    const bytes = pg_alloc.alloc(mc, len, alignment) orelse return null;
    if (runtime_safety) Tracker.record(mc, bytes, len, alignment);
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
    if (runtime_safety) {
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
    if (runtime_safety) {
        const mc: c.MemoryContext = @ptrCast(@alignCast(ctx));
        Tracker.freeChecked(memory, alignment, mc);
    } else if (memory.len > 0) {
        c.pfree(@ptrCast(memory.ptr));
    }
}
