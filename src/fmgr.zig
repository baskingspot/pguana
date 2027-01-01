//! Function-manager hooks: typed wrappers for PostgreSQL's
//! `needs_fmgr_hook` and `fmgr_hook` globals for function call
//! instrumentation.
//!
//! A handler gets `.start` before a hooked function runs, `.end` after it
//! returns, and `.abort` when PostgreSQL unwinds the call with an error. The
//! wrapper chains the hook that was installed before it and leaves that hook's
//! private slot untouched; this handler's own slot lives separately per call
//! site. The previous hook wraps this handler by default; `Handler.order`
//! selects the outer order for instrumentation that must cover the previous
//! hook.

const std = @import("std");
const Allocator = std.mem.Allocator;

const c = @import("pguana_c");

const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const MemoryContext = palloc.MemoryContext;
const shim = @import("shim.zig");
const types = @import("types.zig");
const Oid = types.Oid;

const hook_fn = @typeInfo(@typeInfo(c.fmgr_hook_type).optional.child).pointer.child;
const hook_params = @typeInfo(hook_fn).@"fn".param_types;
const c_event = hook_params[0].?;
const c_fmgr_info = hook_params[1].?;
const c_arg = hook_params[2].?;

/// The event kind PostgreSQL reports for a hooked function call.
pub const Event = enum(c.FmgrHookEventType) {
    /// The function is about to be called.
    start = c.FHET_START,
    /// The function returned normally.
    end = c.FHET_END,
    /// The function raised a PostgreSQL error and the call is unwinding.
    abort = c.FHET_ABORT,
    _,
};

/// The arguments passed to `Handler.hook`.
pub const Args = struct {
    /// What happened to the call.
    event: Event,
    /// The OID of the function being called, not the call handler.
    oid: Oid,
    storage: *?*anyopaque,
    /// The memory context that owns this call site (`FmgrInfo.fn_mcxt`).
    /// Allocations made in it live until that context resets or is deleted,
    /// not just for the current call; for an executor expression that is
    /// usually the current statement. Do not `deinit` this borrowed handle.
    context: MemoryContext,

    /// Borrow the state for this call site, or null before `getOrInit`. Use
    /// one type per handler. The pointer belongs to the call-site context.
    pub fn state(self: Args, comptime T: type) ?*T {
        const ptr = self.storage.* orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    /// On first use, allocate the state in the call site's memory context
    /// (`FmgrInfo.fn_mcxt`, see `context`) and initialize it from `initial`.
    /// The returned pointer lives until that context resets or is deleted. Call
    /// only during .start. Use the same T for every event.
    pub fn getOrInit(self: Args, comptime T: type, initial: T) err.Error!*T {
        if (self.state(T)) |ptr| return ptr;
        const ptr = try self.context.allocator().create(T);
        ptr.* = initial;
        self.storage.* = ptr;
        return ptr;
    }
};

/// How this handler nests with the hook that was installed before it.
pub const Order = enum {
    /// Default: the previous hook sees `.start` first and `.end` or `.abort`
    /// last, so it wraps this handler.
    inner,
    /// This handler sees `.start` first and `.end` or `.abort` last, so it
    /// wraps the previous hook.
    outer,
};

/// The pair of callbacks installed over `needs_fmgr_hook` and `fmgr_hook`.
// ast-grep-ignore: public-struct-field-default -- options bag for pguana.hooks.fmgr.set
pub const Handler = struct {
    /// Called for each function OID when PostgreSQL builds call information.
    /// Return true when calls to that OID must be routed through the hook.
    /// Built-in functions in PostgreSQL's built-in table never consult this
    /// hook. The callback must not raise.
    needs: *const fn (oid: Oid) bool,
    /// Called for each start, end, and abort event of a routed call. A
    /// PostgreSQL error raised here on `.start` or `.end` propagates with its
    /// original report after the chain is unwound. In `.inner` order, if
    /// `.start` raises, the previous hook receives a balancing `.abort`; in
    /// `.outer` order, if the previous hook raises on `.start` or `.end`, this
    /// handler receives a balancing `.abort`. On `.abort`, PostgreSQL is
    /// already handling the target's error: the callback must not raise,
    /// panic, or allocate from `CurrentMemoryContext`; a second error would
    /// replace the target's error. Use the slot and `args.context` only for
    /// bookkeeping.
    hook: *const fn (args: *const Args) void,
    /// Event order relative to the previous hook. `.inner` keeps the default:
    /// the previous hook receives `.start` first and `.end` or `.abort` last.
    /// `.outer` calls this handler's `.start` first and its `.end` or `.abort`
    /// last, so a timer covers the previous hook. If the previous hook raises
    /// on `.start` or `.end` in `.outer` order, this handler receives a
    /// balancing `.abort` and the previous hook's report propagates.
    order: Order = .inner,
};

const Chain = struct {
    handler: ?Handler,
    previous_hook: c.fmgr_hook_type,
};

const CallState = struct {
    key: u64,
    private: ?*anyopaque = null,
    active_calls: u32 = 0,
    callback: c.MemoryContextCallback,

    fn init(key: u64, self: *CallState) CallState {
        return .{
            .key = key,
            .callback = .{
                .func = onContextReset,
                .arg = @ptrCast(self),
                .next = null,
            },
        };
    }
};

var installed = false;
var active_handler: ?Handler = null;
var previous_needs: c.needs_fmgr_hook_type = null;
var previous_hook: c.fmgr_hook_type = null;
var states: std.AutoHashMapUnmanaged(u64, *CallState) = .empty;

/// Install or replace the handler. The first call captures the current
/// `needs_fmgr_hook` and `fmgr_hook` and chains to both; later calls replace
/// the callbacks while keeping the captured chain. Install only between calls.
pub fn set(handler: Handler) void {
    if (installed) {
        states.clearRetainingCapacity();
        active_handler = handler;
        return;
    }
    previous_needs = c.needs_fmgr_hook;
    previous_hook = c.fmgr_hook;
    active_handler = handler;
    c.needs_fmgr_hook = needsTrampoline;
    c.fmgr_hook = fmgrTrampoline;
    installed = true;
}

/// Disable the handler and drop the per-call-site slots. When this wrapper is
/// still the topmost hook, restore the hooks captured by `set` and reset the
/// wrapper so a later `set` captures the hooks current then. If a newer hook
/// has wrapped this one, only disable this handler and leave the pass-through
/// in place; call `remove` again after the newer hook is removed to restore
/// the captured hooks. Call this only while no call is active.
pub fn remove() void {
    if (!installed) return;
    active_handler = null;
    states.clearRetainingCapacity();
    if (c.needs_fmgr_hook != needsTrampoline or c.fmgr_hook != fmgrTrampoline) return;
    c.needs_fmgr_hook = previous_needs;
    c.fmgr_hook = previous_hook;
    previous_needs = null;
    previous_hook = null;
    installed = false;
}

// Bookkeeping entries outlive every call-site context, so the table lives in
// TopMemoryContext. Entries are removed when their call-site context resets.
fn mapAllocator() Allocator {
    const top: MemoryContext = .{ .raw = c.TopMemoryContext };
    return top.allocator();
}

fn stateKey(arg_ptr: *c.Datum) u64 {
    return @intCast(@intFromPtr(arg_ptr));
}

fn stateFor(info: *c.FmgrInfo, arg_ptr: *c.Datum) error{OutOfMemory}!*CallState {
    const key = stateKey(arg_ptr);
    if (states.get(key)) |state| return state;

    const context: MemoryContext = .{ .raw = info.fn_mcxt };
    const allocator = context.allocator();
    const state = try allocator.create(CallState);
    errdefer allocator.destroy(state);
    state.* = CallState.init(key, state);
    try states.put(mapAllocator(), key, state);
    c.MemoryContextRegisterResetCallback(info.fn_mcxt, &state.callback);
    return state;
}

fn onContextReset(arg: ?*anyopaque) callconv(.c) void {
    const raw = arg orelse return;
    const state: *CallState = @ptrCast(@alignCast(raw));
    if (states.get(state.key)) |current| {
        if (current == state) _ = states.remove(state.key);
    }
}

fn makeArgs(event: Event, info: *c.FmgrInfo, state: *CallState) Args {
    return .{
        .event = event,
        .oid = .{ .value = info.fn_oid },
        .storage = &state.private,
        .context = .{ .raw = info.fn_mcxt },
    };
}

const HookCall = struct {
    handler: Handler,
    args: *const Args,
};

fn invokeHook(call: HookCall) void {
    call.handler.hook(call.args);
}

fn callHandler(handler: Handler, args: *const Args) err.Error!void {
    const was_poisoned = guard.isPoisoned();
    guard.call(invokeHook, .{HookCall{ .handler = handler, .args = args }}) catch |e| {
        shim.pguana_set_poisoned(was_poisoned);
        return e;
    };
}

fn forward(previous: c.fmgr_hook_type, event: c_event, flinfo: c_fmgr_info, arg: c_arg) void {
    if (previous) |prev| prev(event, flinfo, arg);
}

fn callPrevious(
    previous: c.fmgr_hook_type,
    event: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) err.Error!void {
    if (previous == null) return;
    const was_poisoned = guard.isPoisoned();
    guard.call(forward, .{ previous, event, flinfo, arg }) catch |e| {
        shim.pguana_set_poisoned(was_poisoned);
        return e;
    };
}

fn callAbort(handler: Handler, info: *c.FmgrInfo, state: *CallState) void {
    const args = makeArgs(.abort, info, state);
    // PostgreSQL calls the abort event inside its PG_CATCH frame, and the
    // outer order synthesizes one when the previous hook raises on start or
    // end. Catch nothing here: a guard would flush the saved error state, and
    // a second error would mask the original error. The handler only touches
    // bookkeeping; keep the backend context too.
    const saved_context: c.MemoryContext = c.CurrentMemoryContext;
    handler.hook(&args);
    _ = c.MemoryContextSwitchTo(saved_context);
}

fn abortActiveCall(handler: Handler, info: *c.FmgrInfo, state: *CallState) void {
    if (state.active_calls == 0) return;
    state.active_calls -= 1;
    callAbort(handler, info, state);
}

fn handleStart(
    chain: Chain,
    handler: Handler,
    event_raw: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) void {
    const info: *c.FmgrInfo = @ptrCast(@alignCast(flinfo));
    const arg_ptr: *c.Datum = @ptrCast(@alignCast(arg));
    const state = stateFor(info, arg_ptr) catch |e| err.rethrow(e);
    forward(chain.previous_hook, event_raw, flinfo, arg);

    const args = makeArgs(.start, info, state);
    callHandler(handler, &args) catch |e| {
        const abort_event: c_event = @backingInt(Event.abort);
        forward(chain.previous_hook, abort_event, flinfo, arg);
        err.rethrow(e);
    };
    state.active_calls +|= 1;
}

fn handleEnd(
    chain: Chain,
    handler: Handler,
    event_raw: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) void {
    const info: *c.FmgrInfo = @ptrCast(@alignCast(flinfo));
    const arg_ptr: *c.Datum = @ptrCast(@alignCast(arg));
    const state = states.get(stateKey(arg_ptr));
    if (state) |current| {
        if (current.active_calls > 0) {
            current.active_calls -= 1;
            const args = makeArgs(.end, info, current);
            callHandler(handler, &args) catch |e| {
                forward(chain.previous_hook, event_raw, flinfo, arg);
                err.rethrow(e);
            };
        }
    }
    forward(chain.previous_hook, event_raw, flinfo, arg);
}

fn handleAbort(
    chain: Chain,
    handler: Handler,
    event_raw: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) void {
    const info: *c.FmgrInfo = @ptrCast(@alignCast(flinfo));
    const arg_ptr: *c.Datum = @ptrCast(@alignCast(arg));
    if (states.get(stateKey(arg_ptr))) |state| abortActiveCall(handler, info, state);
    forward(chain.previous_hook, event_raw, flinfo, arg);
}

fn handleStartOuter(
    chain: Chain,
    handler: Handler,
    event_raw: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) void {
    const info: *c.FmgrInfo = @ptrCast(@alignCast(flinfo));
    const arg_ptr: *c.Datum = @ptrCast(@alignCast(arg));
    const state = stateFor(info, arg_ptr) catch |e| err.rethrow(e);

    const args = makeArgs(.start, info, state);
    callHandler(handler, &args) catch |e| err.rethrow(e);
    state.active_calls +|= 1;
    callPrevious(chain.previous_hook, event_raw, flinfo, arg) catch |e| {
        if (states.get(stateKey(arg_ptr))) |current| abortActiveCall(handler, info, current);
        err.rethrow(e);
    };
}

fn handleEndOuter(
    chain: Chain,
    handler: Handler,
    event_raw: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) void {
    const info: *c.FmgrInfo = @ptrCast(@alignCast(flinfo));
    const arg_ptr: *c.Datum = @ptrCast(@alignCast(arg));
    callPrevious(chain.previous_hook, event_raw, flinfo, arg) catch |e| {
        if (states.get(stateKey(arg_ptr))) |state| abortActiveCall(handler, info, state);
        err.rethrow(e);
    };
    const state = states.get(stateKey(arg_ptr)) orelse return;
    if (state.active_calls == 0) return;
    state.active_calls -= 1;
    const args = makeArgs(.end, info, state);
    callHandler(handler, &args) catch |e| err.rethrow(e);
}

fn handleAbortOuter(
    chain: Chain,
    handler: Handler,
    event_raw: c_event,
    flinfo: c_fmgr_info,
    arg: c_arg,
) void {
    const info: *c.FmgrInfo = @ptrCast(@alignCast(flinfo));
    const arg_ptr: *c.Datum = @ptrCast(@alignCast(arg));
    // The previous hook ends before this outer handler. Abort callbacks must
    // not raise; a guard here would flush the target's error state.
    const saved_context: c.MemoryContext = c.CurrentMemoryContext;
    forward(chain.previous_hook, event_raw, flinfo, arg);
    _ = c.MemoryContextSwitchTo(saved_context);
    if (states.get(stateKey(arg_ptr))) |state| abortActiveCall(handler, info, state);
}

fn needsTrampoline(fn_oid: c.Oid) callconv(.c) bool {
    const previous = previous_needs;
    const handler = active_handler;
    var needed = false;
    if (previous) |prev| needed = prev(fn_oid);
    if (handler) |current| {
        if (current.needs(.{ .value = fn_oid })) needed = true;
    }
    return needed;
}

fn fmgrTrampoline(event_raw: c_event, flinfo: c_fmgr_info, arg: c_arg) callconv(.c) void {
    const chain: Chain = .{
        .handler = active_handler,
        .previous_hook = previous_hook,
    };
    const handler = chain.handler orelse {
        forward(chain.previous_hook, event_raw, flinfo, arg);
        return;
    };
    if (flinfo == null or arg == null) {
        forward(chain.previous_hook, event_raw, flinfo, arg);
        return;
    }
    const event: Event = @fromBackingInt(event_raw);
    switch (event) {
        .start => switch (handler.order) {
            .inner => handleStart(chain, handler, event_raw, flinfo, arg),
            .outer => handleStartOuter(chain, handler, event_raw, flinfo, arg),
        },
        .end => switch (handler.order) {
            .inner => handleEnd(chain, handler, event_raw, flinfo, arg),
            .outer => handleEndOuter(chain, handler, event_raw, flinfo, arg),
        },
        .abort => switch (handler.order) {
            .inner => handleAbort(chain, handler, event_raw, flinfo, arg),
            .outer => handleAbortOuter(chain, handler, event_raw, flinfo, arg),
        },
        _ => forward(chain.previous_hook, event_raw, flinfo, arg),
    }
}
