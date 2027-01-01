//! Logical decoding output plugins: declare an output plugin in the extension
//! manifest, receive typed changes, and write output through the decoding
//! context.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;

const c = @import("pguana_c");
const stdx = @import("stdx");

const cstr = @import("cstr.zig");
const custom = @import("custom.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const hook = @import("hook.zig");
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");
const wal = @import("wal.zig");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const Lsn = types.Lsn;
pub const Oid = types.Oid;
pub const Xid = types.Xid;

// The callback typedefs from the translated headers use C pointers; derive
// the parameter types from them so the rest of the file does not spell them.
const startup_params = @typeInfo(hook.hookFn(c.LogicalDecodeStartupCB)).@"fn".param_types;
const begin_params = @typeInfo(hook.hookFn(c.LogicalDecodeBeginCB)).@"fn".param_types;
const change_params = @typeInfo(hook.hookFn(c.LogicalDecodeChangeCB)).@"fn".param_types;
const truncate_params = @typeInfo(hook.hookFn(c.LogicalDecodeTruncateCB)).@"fn".param_types;
const message_params = @typeInfo(hook.hookFn(c.LogicalDecodeMessageCB)).@"fn".param_types;
const filter_params = @typeInfo(hook.hookFn(c.LogicalDecodeFilterByOriginCB)).@"fn".param_types;
const init_params = @typeInfo(hook.hookFn(c.LogicalOutputPluginInit)).@"fn".param_types;

const c_context_t = startup_params[0].?;
const c_options_t = startup_params[1].?;
const c_txn_t = begin_params[1].?;
const c_change_t = change_params[3].?;
const c_relations_t = truncate_params[3].?;
const c_chars_t = message_params[4].?;
const c_origin_t = filter_params[1].?;
const c_callbacks_t = init_params[0].?;

pub const OutputType = enum(c.OutputPluginOutputType) {
    binary = c.OUTPUT_PLUGIN_BINARY_OUTPUT,
    textual = c.OUTPUT_PLUGIN_TEXTUAL_OUTPUT,
};

// ast-grep-ignore: public-struct-field-default -- options bag passed to startup callbacks
pub const OutputOptions = struct {
    output_type: OutputType = .binary,
    receive_rewrites: bool = false,
};

/// One slot option. `name` and `value` borrow the slot option list or the
/// callback's current memory context and expire when the callback returns.
pub const Option = struct {
    name: []const u8,
    value: ?[]const u8,
};

const Writable = if (runtime_safety) bool else void;

comptime {
    if (!runtime_safety) assert(@sizeOf(Writable) == 0);
}

fn debugWritable(value: bool) Writable {
    if (runtime_safety) return value;
    return {};
}

/// The logical decoding callback context. It borrows PostgreSQL's
/// `LogicalDecodingContext` for the callback; pointers and slices read from it
/// expire when the decoding step ends.
pub const Context = struct {
    raw: *c.LogicalDecodingContext,
    prepared: bool,
    writable: Writable,

    pub fn init(raw: *c.LogicalDecodingContext, writable: bool) Context {
        return .{
            .raw = raw,
            .prepared = false,
            .writable = debugWritable(writable),
        };
    }

    /// The slot options. The returned view and its strings borrow the
    /// decoding context for this callback.
    pub fn options(self: *const Context) Options {
        const list = self.raw.output_plugin_options;
        return .{ .list = if (list == null) null else @ptrCast(list) };
    }

    /// The replication slot name. Borrows the slot's name storage for the
    /// backend lifetime or until the slot is dropped.
    pub fn slotName(self: *const Context) []const u8 {
        const name = shim.pguana_logical_slot_name(self.raw) orelse return "";
        return mem.span(name);
    }

    /// Borrow the decoding memory context. Do not `deinit` this handle.
    pub fn memoryContext(self: *const Context) palloc.MemoryContext {
        return .{ .raw = self.raw.context };
    }

    /// Allocator pinned to the decoding context, for data that must outlive
    /// the current callback. Allocations live until that context resets or is
    /// deleted. `pguana.allocator` uses a per-callback scratch context.
    pub fn allocator(self: *const Context) Allocator {
        return self.memoryContext().allocator();
    }

    pub fn prepareWrite(self: *Context, last_write: bool) err.Error!void {
        if (runtime_safety) assert(self.writable);
        try guard.call(shim.pguana_logical_prepare_write, .{ self.raw, last_write });
        self.prepared = true;
    }

    pub fn append(self: *Context, bytes: []const u8) err.Error!void {
        if (!self.prepared) {
            return err.raise(
                .raise_exception,
                "logical output append requires prepareWrite first",
                .{},
            );
        }
        if (bytes.len == 0) return;
        try guard.call(shim.pguana_logical_append, .{
            self.raw,
            bytes.ptr,
            @intCast(bytes.len),
        });
    }

    pub fn appendByte(self: *Context, byte: u8) err.Error!void {
        var buf = [1]u8{byte};
        try self.append(&buf);
    }

    pub fn appendFmt(self: *Context, comptime fmt: []const u8, args: anytype) err.Error!void {
        var stack_buf: [512]u8 = undefined;
        if (mem.print(&stack_buf, fmt, args)) |text| {
            try self.append(text);
            return;
        } else |_| {}
        const needed = std.fmt.count(fmt, args);
        const buf = try palloc.allocator.alloc(u8, needed);
        defer palloc.allocator.free(buf);
        const text = mem.print(buf, fmt, args) catch unreachable;
        try self.append(text);
    }

    pub fn write(self: *Context, last_write: bool) err.Error!void {
        if (!self.prepared) {
            return err.raise(
                .raise_exception,
                "logical output write requires prepareWrite first",
                .{},
            );
        }
        try guard.call(shim.pguana_logical_write, .{ self.raw, last_write });
        self.prepared = false;
    }

    pub fn emit(self: *Context, bytes: []const u8) err.Error!void {
        try self.prepareWrite(true);
        try self.append(bytes);
        try self.write(true);
    }

    pub fn emitFmt(self: *Context, comptime fmt: []const u8, args: anytype) err.Error!void {
        try self.prepareWrite(true);
        try self.appendFmt(fmt, args);
        try self.write(true);
    }
};

/// Slot options readable during startup and callbacks. Option names and
/// values borrow the option list or the callback's current memory context;
/// copy them with `Context.allocator()` to keep them after the callback.
pub const Options = struct {
    list: ?*c.List,

    /// Number of slot options.
    pub fn len(self: Options) usize {
        return @intCast(shim.pguana_logical_option_count(self.list));
    }

    fn at(self: Options, index: usize) err.Error!Option {
        var name: ?[*:0]const u8 = null;
        var value: ?[*:0]const u8 = null;
        _ = try guard.call(shim.pguana_logical_option_at, .{
            self.list,
            @intCast(index),
            &name,
            &value,
        });
        const raw_name = name orelse {
            return err.raise(.internal_error, "option has no name", .{});
        };
        return .{
            .name = mem.span(raw_name),
            .value = if (value) |v| mem.span(v) else null,
        };
    }

    /// Find the last option named `name`, or null. Borrows the option list
    /// for the callback.
    pub fn get(self: Options, name: []const u8) err.Error!?Option {
        var found: ?Option = null;
        var index: usize = 0;
        while (index < self.len()) : (index += 1) {
            const option = try self.at(index);
            if (mem.eql(u8, option.name, name)) found = option;
        }
        return found;
    }

    /// Read option `name` as a string, or null when absent. A present option
    /// without a value raises `invalid_parameter_value`. The slice borrows the
    /// option storage until the callback returns.
    pub fn getString(self: Options, name: []const u8) err.Error!?[]const u8 {
        const option = try self.get(name) orelse return null;
        return option.value orelse err.raiseFmt(
            .invalid_parameter_value,
            "option \"{s}\" requires a value",
            .{name},
        );
    }

    /// Read option `name` as a boolean, using `default` when absent. A bare
    /// option is true. Invalid text raises `invalid_parameter_value`.
    pub fn getBool(self: Options, name: []const u8, default: bool) err.Error!bool {
        const option = try self.get(name) orelse return default;
        const value = option.value orelse return true;
        var parsed = false;
        const ok = try guard.call(shim.pguana_logical_parse_bool, .{
            value.ptr,
            value.len,
            &parsed,
        });
        if (!ok) {
            return err.raiseFmt(
                .invalid_parameter_value,
                "invalid boolean for option \"{s}\"",
                .{name},
            );
        }
        return parsed;
    }

    /// Read option `name` as an integer, using `default` when absent. Invalid
    /// text raises `invalid_parameter_value`.
    pub fn getInt(self: Options, name: []const u8, default: i64) err.Error!i64 {
        const option = try self.get(name) orelse return default;
        const value = option.value orelse return err.raiseFmt(
            .invalid_parameter_value,
            "option \"{s}\" requires a value",
            .{name},
        );
        return stdx.fmt.atoi(i64, value) catch err.raiseFmt(
            .invalid_parameter_value,
            "invalid integer for option \"{s}\"",
            .{name},
        );
    }

    /// Raise `invalid_parameter_value` for the first option name not in
    /// `allowed`.
    pub fn rejectUnknown(self: Options, allowed: []const []const u8) err.Error!void {
        var index: usize = 0;
        while (index < self.len()) : (index += 1) {
            const option = try self.at(index);
            var known = false;
            for (allowed) |name| {
                if (mem.eql(u8, name, option.name)) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                return err.raiseFmt(
                    .invalid_parameter_value,
                    "unknown option \"{s}\"",
                    .{option.name},
                );
            }
        }
    }

    /// Iterate options in source order.
    pub fn iterator(self: Options) Iterator {
        return .{ .options = self, .index = 0 };
    }

    pub const Iterator = struct {
        options: Options,
        index: usize,

        /// Return the next borrowed option, or null at the end.
        pub fn next(self: *Iterator) err.Error!?Option {
            if (self.index >= self.options.len()) return null;
            const option = try self.options.at(self.index);
            self.index += 1;
            return option;
        }
    };
};

/// A borrowed reorder-buffer transaction passed to a callback. It expires when
/// the callback returns.
pub const Transaction = struct {
    raw: *c.ReorderBufferTXN,

    /// The transaction ID.
    pub fn xid(self: Transaction) Xid {
        return .{ .value = self.raw.xid };
    }

    /// The top-level transaction ID for a subtransaction.
    pub fn topLevelXid(self: Transaction) Xid {
        return .{ .value = self.raw.toplevel_xid };
    }

    /// The two-phase transaction GID, or null. Borrows the reorder-buffer
    /// transaction for this callback.
    pub fn gid(self: Transaction) ?[]const u8 {
        const value = self.raw.gid;
        if (value == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(value)));
    }

    /// The transaction's first LSN.
    pub fn firstLsn(self: Transaction) Lsn {
        return .{ .value = self.raw.first_lsn };
    }

    /// The transaction's final LSN.
    pub fn finalLsn(self: Transaction) Lsn {
        return .{ .value = self.raw.final_lsn };
    }

    /// The transaction's end LSN.
    pub fn endLsn(self: Transaction) Lsn {
        return .{ .value = self.raw.end_lsn };
    }

    /// The replication origin ID, or 0 when none.
    pub fn originId(self: Transaction) u32 {
        return self.raw.origin_id;
    }

    /// The replication origin LSN.
    pub fn originLsn(self: Transaction) Lsn {
        return .{ .value = self.raw.origin_lsn };
    }

    /// Commit or prepare time; only meaningful in commit and prepare callbacks.
    pub fn xactTime(self: Transaction) types.TimestampTz {
        return .{ .micros = shim.pguana_logical_txn_xact_time(self.raw) };
    }

    /// The opaque pointer saved with `setPrivate`. The pointer belongs to the
    /// caller; this transaction only borrows it for the callback.
    pub fn private(self: Transaction) ?*anyopaque {
        return self.raw.output_plugin_private;
    }

    /// Save an opaque pointer for this transaction. The pointer remains owned
    /// by the caller and must outlive the transaction callbacks that read it.
    pub fn setPrivate(self: Transaction, ptr: ?*anyopaque) void {
        self.raw.output_plugin_private = ptr;
    }
};

/// A borrowed logical relation passed to a callback. It wraps PostgreSQL's
/// `Relation` and expires when the callback returns.
pub const Relation = extern struct {
    raw: c.Relation,

    /// The relation OID.
    pub fn oid(self: Relation) Oid {
        return .{ .value = shim.pguana_logical_relation_oid(self.raw) };
    }

    /// The relation file number.
    pub fn relNumber(self: Relation) u32 {
        return shim.pguana_logical_relation_relnumber(self.raw);
    }

    /// The unqualified relation name. Borrows the relation's relcache entry
    /// for this callback.
    pub fn name(self: Relation) []const u8 {
        const value = shim.pguana_logical_relation_name(self.raw) orelse return "";
        return mem.span(value);
    }

    /// The schema OID that contains the relation.
    pub fn namespaceOid(self: Relation) Oid {
        return .{ .value = shim.pguana_logical_relation_namespace(self.raw) };
    }

    /// The schema name, allocated in the current memory context and valid
    /// until it resets (after the callback).
    pub fn schemaName(self: Relation) err.Error![]const u8 {
        const value = try guard.call(c.get_namespace_name, .{
            shim.pguana_logical_relation_namespace(self.raw),
        });
        if (value == null) return "";
        return mem.span(@as([*:0]const u8, @ptrCast(value)));
    }

    /// Number of columns in the relation's row descriptor.
    pub fn columnCount(self: Relation) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.tableDesc()));
    }

    /// Name of a 0-based column, or null when dropped or out of range.
    /// Borrows the relation's tuple descriptor for this callback.
    pub fn columnName(self: Relation, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const value = shim.pguana_tupdesc_attr_name(self.tableDesc(), @intCast(col)) orelse
            return null;
        return mem.span(value);
    }

    /// The SQL type OID of a 0-based column. Raises `invalid_parameter_value`
    /// when out of range.
    pub fn columnType(self: Relation, col: usize) err.Error!types.TypeOid {
        if (col >= self.columnCount()) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        return @fromBackingInt(shim.pguana_tupdesc_attr_typid(
            self.tableDesc(),
            @intCast(col),
        ));
    }

    /// True when the relation is a rewrite target.
    pub fn isRewrite(self: Relation) bool {
        return shim.pguana_logical_relation_is_rewrite(self.raw);
    }

    fn tableDesc(self: Relation) c.TupleDesc {
        return shim.pguana_logical_relation_desc(self.raw);
    }
};

/// A borrowed logical tuple view. It borrows the reorder-buffer record and
/// the relation descriptor for this callback. `get` copies scalar values and
/// borrows strings from the tuple or callback scratch context; copy with
/// `Context.allocator()` before the callback returns.
pub const Tuple = struct {
    heap: c.HeapTuple,
    desc: c.TupleDesc,

    pub const Field = struct {
        datum: c.Datum,
        is_null: bool,
        unchanged_toast: bool,
    };

    /// Number of columns in the tuple descriptor.
    pub fn columnCount(self: *const Tuple) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.desc));
    }

    /// Name of a 0-based column, or null when dropped or out of range.
    /// Borrows the relation's tuple descriptor for this callback.
    pub fn columnName(self: *const Tuple, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const name = shim.pguana_tupdesc_attr_name(self.desc, @intCast(col)) orelse return null;
        return mem.span(name);
    }

    fn field(self: *const Tuple, col: usize) err.Error!Field {
        if (col >= self.columnCount()) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        var is_null = false;
        var unchanged = false;
        const datum = try guard.call(shim.pguana_logical_tuple_get, .{
            self.heap,
            self.desc,
            @intCast(col),
            &is_null,
            &unchanged,
        });
        return .{ .datum = datum, .is_null = is_null, .unchanged_toast = unchanged };
    }

    /// True when the 0-based column is NULL.
    pub fn isNull(self: *const Tuple, col: usize) err.Error!bool {
        return (try self.field(col)).is_null;
    }

    /// True when the 0-based column is an unchanged on-disk TOAST value.
    pub fn isUnchangedToast(self: *const Tuple, col: usize) err.Error!bool {
        return (try self.field(col)).unchanged_toast;
    }

    /// Decode a 0-based column. `?T` returns null for a NULL column; a bare
    /// `T` raises `null_value_not_allowed`. An unchanged on-disk TOAST value
    /// raises `feature_not_supported`. String values borrow the tuple or the
    /// callback scratch context; `[]u8`, arrays and composite values are copied
    /// into the current (scratch) context and expire when the callback returns.
    pub fn get(self: *const Tuple, comptime T: type, col: usize) err.Error!T {
        const value = try self.field(col);
        if (value.unchanged_toast) {
            return err.raise(
                .feature_not_supported,
                "column is an unchanged TOAST value",
                .{},
            );
        }
        const oid = shim.pguana_tupdesc_attr_typid(self.desc, @intCast(col));
        if (oid == 0) {
            return err.raise(.internal_error, "column has no type OID", .{});
        }
        return types.decodeChecked(T, value.datum, value.is_null, oid, custom.Empty);
    }

    /// Decode a column by name with the same ownership rules as `get`.
    pub fn getByName(self: *const Tuple, comptime T: type, name: []const u8) err.Error!T {
        const natts = self.columnCount();
        var index: usize = 0;
        while (index < natts) : (index += 1) {
            const column = shim.pguana_tupdesc_attr_name(self.desc, @intCast(index)) orelse
                continue;
            if (cstr.eql(column, name)) return self.get(T, index);
        }
        return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
    }

    /// Render a 0-based column as text with its type's output function, or
    /// null for NULL. The slice lives in the current memory context. An
    /// unchanged on-disk TOAST value raises `feature_not_supported`.
    pub fn columnText(self: *const Tuple, col: usize) err.Error!?[]const u8 {
        if (col >= self.columnCount()) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        var is_null = false;
        var unchanged = false;
        const text = try guard.call(shim.pguana_logical_tuple_column_text, .{
            self.heap,
            self.desc,
            @intCast(col),
            &is_null,
            &unchanged,
        });
        if (unchanged) {
            return err.raise(
                .feature_not_supported,
                "column is an unchanged TOAST value",
                .{},
            );
        }
        if (text == null or is_null) return null;
        return mem.span(text.?);
    }
};

pub const ChangeKind = enum { insert, update, delete };

/// A borrowed reorder-buffer change passed to a change callback. It expires
/// when the callback returns.
pub const Change = struct {
    raw: *c.ReorderBufferChange,
    relation: Relation,

    /// The change kind: insert, update, or delete.
    pub fn kind(self: *const Change) err.Error!ChangeKind {
        return switch (shim.pguana_logical_change_action(self.raw)) {
            c.REORDER_BUFFER_CHANGE_INSERT => .insert,
            c.REORDER_BUFFER_CHANGE_UPDATE => .update,
            c.REORDER_BUFFER_CHANGE_DELETE => .delete,
            else => err.raise(.internal_error, "unexpected reorder buffer change action", .{}),
        };
    }

    /// The change LSN.
    pub fn lsn(self: *const Change) Lsn {
        return .{ .value = shim.pguana_logical_change_lsn(self.raw) };
    }

    /// The replication origin ID, or 0 when none.
    pub fn originId(self: *const Change) u32 {
        return shim.pguana_logical_change_origin(self.raw);
    }

    /// The OLD tuple for UPDATE and DELETE, when logged. Borrows the change
    /// for this callback.
    pub fn oldTuple(self: *const Change) ?Tuple {
        const heap = shim.pguana_logical_change_old_tuple(self.raw);
        if (heap == null) return null;
        return .{ .heap = heap.?, .desc = self.relation.tableDesc() };
    }

    /// The NEW tuple for INSERT and UPDATE, when logged. Borrows the change
    /// for this callback.
    pub fn newTuple(self: *const Change) ?Tuple {
        const heap = shim.pguana_logical_change_new_tuple(self.raw);
        if (heap == null) return null;
        return .{ .heap = heap.?, .desc = self.relation.tableDesc() };
    }

    /// The relation file locator for the changed relation.
    pub fn relationLocator(self: *const Change) wal.RelFileLocator {
        var spc_oid: u32 = 0;
        var db_oid: u32 = 0;
        var rel_number: u32 = 0;
        shim.pguana_logical_change_rlocator(self.raw, &spc_oid, &db_oid, &rel_number);
        return .{
            .spc_oid = .{ .value = spc_oid },
            .db_oid = .{ .value = db_oid },
            .rel_number = rel_number,
        };
    }

    /// Borrow the change as a `TruncateInfo` for a truncate callback.
    pub fn truncateInfo(self: *const Change) TruncateInfo {
        return .{ .raw = self.raw };
    }
};

/// A borrowed truncate change view. It expires when the callback returns.
pub const TruncateInfo = struct {
    raw: *c.ReorderBufferChange,

    /// True for `TRUNCATE ... CASCADE`.
    pub fn cascade(self: TruncateInfo) bool {
        return shim.pguana_logical_change_truncate_cascade(self.raw);
    }

    /// True for `TRUNCATE ... RESTART IDENTITY`.
    pub fn restartSequences(self: TruncateInfo) bool {
        return shim.pguana_logical_change_truncate_restart_sequences(self.raw);
    }
};

/// A logical decoding message passed to the message callback. `prefix` and
/// `payload` borrow the callback arguments and expire when the callback
/// returns; copy them with `Context.allocator()` to keep them.
pub const Message = struct {
    lsn: Lsn,
    transactional: bool,
    prefix: []const u8,
    payload: []const u8,
    txn: ?Transaction,
};

const config_fields = .{
    "startup",
    "begin",
    "change",
    "truncate",
    "commit",
    "message",
    "skip_origin",
    "shutdown",
};

fn isConfigField(comptime name: []const u8) bool {
    inline for (config_fields) |field| {
        if (comptime mem.eql(u8, field, name)) return true;
    }
    return false;
}

fn fnInfo(comptime f: anytype, comptime label: []const u8) std.lang.Type.Fn {
    const info = @typeInfo(@TypeOf(f));
    return switch (info) {
        .@"fn" => |fn_info| fn_info,
        .pointer => |pointer| switch (@typeInfo(pointer.child)) {
            .@"fn" => |fn_info| fn_info,
            else => @compileError("pguana: output plugin ." ++ label ++ " must be a function"),
        },
        else => @compileError("pguana: output plugin ." ++ label ++ " must be a function"),
    };
}

fn expectParams(
    comptime f: anytype,
    comptime label: []const u8,
    comptime expected: []const type,
) void {
    const info = comptime fnInfo(f, label);
    if (info.param_types.len != expected.len) {
        @compileError("pguana: output plugin ." ++ label ++ " has the wrong parameter count");
    }
    inline for (expected, 0..) |want, index| {
        const got = info.param_types[index] orelse
            @compileError("pguana: output plugin ." ++ label ++ " must not be generic");
        if (got != want) {
            @compileError("pguana: output plugin ." ++ label ++ " parameter " ++
                std.fmt.comptimePrint("{d}", .{index + 1}) ++ " has the wrong type");
        }
    }
}

fn expectVoidReturn(comptime f: anytype, comptime label: []const u8) void {
    const info = comptime fnInfo(f, label);
    const ret = info.return_type orelse
        @compileError("pguana: output plugin ." ++ label ++ " must not be generic");
    const ok = ret == void or
        (@typeInfo(ret) == .error_union and @typeInfo(ret).error_union.payload == void);
    if (!ok) @compileError("pguana: output plugin ." ++ label ++ " must return void or !void");
}

fn requireContext(raw: c_context_t) *c.LogicalDecodingContext {
    if (raw == null) {
        err.fail(.internal_error, "logical decoding context is null", .{});
    }
    return @ptrCast(raw);
}

fn requireState(comptime State: type, raw: c_context_t) *State {
    const raw_ctx = requireContext(raw);
    const pointer = raw_ctx.output_plugin_private orelse {
        err.fail(.internal_error, "output plugin state is missing", .{});
    };
    return @ptrCast(@alignCast(pointer));
}

fn requireTxn(raw: c_txn_t) Transaction {
    if (raw == null) {
        err.fail(.internal_error, "reorder buffer transaction is null", .{});
    }
    return .{ .raw = @ptrCast(raw) };
}

fn optionalTxn(raw: c_txn_t) ?Transaction {
    if (raw == null) return null;
    return .{ .raw = @ptrCast(raw) };
}

fn requireRelation(raw: c.Relation) Relation {
    if (raw == null) {
        err.fail(.internal_error, "logical decoding relation is null", .{});
    }
    return .{ .raw = raw };
}

fn requireChange(raw: c_change_t) *c.ReorderBufferChange {
    if (raw == null) {
        err.fail(.internal_error, "reorder buffer change is null", .{});
    }
    return @ptrCast(raw);
}

fn callCallback(
    scratch: palloc.MemoryContext,
    ctx: *Context,
    comptime R: type,
    comptime f: anytype,
    args: anytype,
) R {
    var boundary = err.beginBoundary();
    scratch.reset();
    const previous = scratch.switchTo();
    // A callback can rethrow rather than return an error union. Restore the
    // decoding context before the error leaves this callback boundary.
    const result = guard.call(f, args) catch |e| {
        _ = previous.switchTo();
        scratch.reset();
        boundary.fail(e);
    };
    _ = previous.switchTo();
    scratch.reset();
    if (@typeInfo(@TypeOf(result)) == .error_union) {
        const value = result catch |e| boundary.fail(e);
        boundary.check();
        assert(!ctx.prepared);
        return value;
    }
    boundary.check();
    assert(!ctx.prepared);
    return result;
}

fn callVoid(
    scratch: palloc.MemoryContext,
    ctx: *Context,
    comptime f: anytype,
    args: anytype,
) void {
    return callCallback(scratch, ctx, void, f, args);
}

fn callBool(
    scratch: palloc.MemoryContext,
    ctx: *Context,
    comptime f: anytype,
    args: anytype,
) bool {
    return callCallback(scratch, ctx, bool, f, args);
}

// ziglint-ignore: Z005 -- the public API name is pguana.logical.outputPlugin, see docs/slop/api.md
/// Declare a logical decoding output plugin for the extension manifest:
/// `.output_plugin = pguana.logical.outputPlugin(State, .{ ... })`.
///
/// Required callbacks: `.startup`, `.begin`, `.change`, `.commit`. Optional:
/// `.truncate`, `.message`, `.skip_origin`, `.shutdown`. Streaming and
/// two-phase callbacks are not supported yet.
///
/// `startup` returns the plugin state. The wrapper stores the state in the
/// decoding memory context (`ctx.allocator()`). Any slices in `State` must
/// point to storage that outlives the callbacks, such as decoding context,
/// static, or owned memory; slices of callback arguments expire with the
/// callback.
pub fn outputPlugin(comptime State: type, comptime config: anytype) type {
    const Config = @TypeOf(config);
    const info = @typeInfo(Config);
    if (info != .@"struct") {
        @compileError("pguana: outputPlugin options must be a struct");
    }
    inline for (info.@"struct".field_names) |name| {
        if (!isConfigField(name)) {
            if (mem.startsWith(u8, name, "stream_") or
                mem.startsWith(u8, name, "prepare") or
                mem.eql(u8, name, "begin_prepare") or
                mem.eql(u8, name, "commit_prepared") or
                mem.eql(u8, name, "rollback_prepared") or
                mem.eql(u8, name, "filter_prepare"))
            {
                @compileError("pguana: output plugin ." ++ name ++
                    " is not supported yet (streaming and two-phase decoding are deferred)");
            }
            @compileError("pguana: unknown output plugin option ." ++ name);
        }
    }
    inline for (.{ "startup", "begin", "change", "commit" }) |required| {
        if (!@hasField(Config, required)) {
            @compileError("pguana: output plugin requires ." ++ required);
        }
    }
    const startup_fn = config.startup;
    const begin_fn = config.begin;
    const change_fn = config.change;
    const commit_fn = config.commit;
    const has_truncate = @hasField(Config, "truncate");
    const has_message = @hasField(Config, "message");
    const has_skip_origin = @hasField(Config, "skip_origin");
    const has_shutdown = @hasField(Config, "shutdown");

    comptime {
        expectParams(startup_fn, "startup", &.{ *Context, *OutputOptions, bool });
        {
            const startup_info = fnInfo(startup_fn, "startup");
            const startup_ret = startup_info.return_type orelse
                @compileError("pguana: output plugin .startup must not be generic");
            const startup_ok = startup_ret == State or
                (@typeInfo(startup_ret) == .error_union and
                    @typeInfo(startup_ret).error_union.payload == State);
            if (!startup_ok) {
                @compileError("pguana: output plugin .startup must return State or !State");
            }
        }
        expectParams(begin_fn, "begin", &.{ *State, *Context, Transaction });
        expectParams(change_fn, "change", &.{ *State, *Context, Transaction, Relation, Change });
        expectParams(commit_fn, "commit", &.{ *State, *Context, Transaction, Lsn });
        expectVoidReturn(begin_fn, "begin");
        expectVoidReturn(change_fn, "change");
        expectVoidReturn(commit_fn, "commit");
        if (has_truncate) {
            expectParams(config.truncate, "truncate", &.{
                *State,
                *Context,
                Transaction,
                []const Relation,
                TruncateInfo,
            });
            expectVoidReturn(config.truncate, "truncate");
        }
        if (has_message) {
            expectParams(config.message, "message", &.{ *State, *Context, Message });
            expectVoidReturn(config.message, "message");
        }
        if (has_skip_origin) {
            expectParams(config.skip_origin, "skip_origin", &.{ *State, *Context, u32 });
            const skip_info = fnInfo(config.skip_origin, "skip_origin");
            const skip_ret = skip_info.return_type orelse
                @compileError("pguana: output plugin .skip_origin must not be generic");
            const skip_ok = skip_ret == bool or
                (@typeInfo(skip_ret) == .error_union and
                    @typeInfo(skip_ret).error_union.payload == bool);
            if (!skip_ok) {
                @compileError("pguana: output plugin .skip_origin must return bool or !bool");
            }
        }
        if (has_shutdown) {
            expectParams(config.shutdown, "shutdown", &.{ *State, *Context });
            expectVoidReturn(config.shutdown, "shutdown");
        }
    }

    const PluginState = struct {
        state: State,
        scratch: palloc.MemoryContext,
    };

    return struct {
        const Self = @This();

        pub fn exportSymbols() void {
            comptime {
                @export(&initPlugin, .{ .name = "_PG_output_plugin_init" });
            }
        }

        fn initPlugin(cb_raw: c_callbacks_t) callconv(.c) void {
            if (cb_raw == null) return;
            const cb: *c.OutputPluginCallbacks = @ptrCast(cb_raw);
            cb.* = mem.zeroes(c.OutputPluginCallbacks);
            cb.startup_cb = startupTrampoline;
            cb.begin_cb = beginTrampoline;
            cb.change_cb = changeTrampoline;
            cb.commit_cb = commitTrampoline;
            if (comptime has_truncate) cb.truncate_cb = truncateTrampoline;
            if (comptime has_message) cb.message_cb = messageTrampoline;
            if (comptime has_skip_origin) cb.filter_by_origin_cb = filterByOriginTrampoline;
            if (comptime has_shutdown) cb.shutdown_cb = shutdownTrampoline;
        }

        fn startupTrampoline(
            raw_ctx: c_context_t,
            c_options: c_options_t,
            is_init: bool,
        ) callconv(.c) void {
            const raw = requireContext(raw_ctx);
            var ctx: Context = .init(raw, false);
            var options: OutputOptions = .{};
            if (c_options != null) {
                const raw_opts: *c.OutputPluginOptions = @ptrCast(c_options);
                options.output_type = @fromBackingInt(raw_opts.output_type);
                options.receive_rewrites = raw_opts.receive_rewrites;
            }
            var boundary = err.beginBoundary();
            const state: State = blk: {
                const result = @call(.auto, startup_fn, .{ &ctx, &options, is_init });
                if (@typeInfo(@TypeOf(result)) == .error_union) {
                    const value = result catch |e| boundary.fail(e);
                    break :blk value;
                }
                break :blk result;
            };
            boundary.check();
            assert(!ctx.prepared);
            const allocator = ctx.allocator();
            const pointer = allocator.create(PluginState) catch |e| err.rethrow(e);
            pointer.* = .{
                .state = state,
                .scratch = palloc.MemoryContext.init("pguana logical scratch", .{
                    .parent = ctx.memoryContext(),
                }) catch |e| err.rethrow(e),
            };
            raw.output_plugin_private = pointer;
            if (c_options != null) {
                const raw_opts: *c.OutputPluginOptions = @ptrCast(c_options);
                raw_opts.output_type = @backingInt(options.output_type);
                raw_opts.receive_rewrites = options.receive_rewrites;
            }
        }

        fn beginTrampoline(
            raw_ctx: c_context_t,
            c_txn: c_txn_t,
        ) callconv(.c) void {
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), true);
            const txn = requireTxn(c_txn);
            callVoid(plugin.scratch, &ctx, begin_fn, .{ state, &ctx, txn });
        }

        fn changeTrampoline(
            raw_ctx: c_context_t,
            c_txn: c_txn_t,
            raw_relation: c.Relation,
            c_change: c_change_t,
        ) callconv(.c) void {
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), true);
            const txn = requireTxn(c_txn);
            const relation = requireRelation(raw_relation);
            const change: Change = .{
                .raw = requireChange(c_change),
                .relation = relation,
            };
            callVoid(plugin.scratch, &ctx, change_fn, .{ state, &ctx, txn, relation, change });
        }

        fn truncateTrampoline(
            raw_ctx: c_context_t,
            c_txn: c_txn_t,
            nrelations: c_int,
            relations: c_relations_t,
            c_change: c_change_t,
        ) callconv(.c) void {
            if (comptime !has_truncate) return;
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), true);
            const txn = requireTxn(c_txn);
            const count: usize = if (nrelations > 0) @intCast(nrelations) else 0;
            const rel_slice: []const Relation = if (count == 0)
                &.{}
            else
                @as([*]const Relation, @ptrCast(relations))[0..count];
            const change = requireChange(c_change);
            const truncate_info: TruncateInfo = .{ .raw = change };
            callVoid(plugin.scratch, &ctx, config.truncate, .{
                state,
                &ctx,
                txn,
                rel_slice,
                truncate_info,
            });
        }

        fn commitTrampoline(
            raw_ctx: c_context_t,
            c_txn: c_txn_t,
            commit_lsn: c.XLogRecPtr,
        ) callconv(.c) void {
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), true);
            const txn = requireTxn(c_txn);
            callVoid(plugin.scratch, &ctx, commit_fn, .{
                state,
                &ctx,
                txn,
                Lsn{ .value = commit_lsn },
            });
        }

        fn messageTrampoline(
            raw_ctx: c_context_t,
            c_txn: c_txn_t,
            message_lsn: c.XLogRecPtr,
            transactional: bool,
            prefix: c_chars_t,
            message_size: c.Size,
            message: c_chars_t,
        ) callconv(.c) void {
            if (comptime !has_message) return;
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), true);
            const prefix_slice: []const u8 = if (prefix == null)
                ""
            else
                mem.span(@as([*:0]const u8, @ptrCast(prefix)));
            const payload: []const u8 = if (message == null or message_size == 0)
                &.{}
            else
                @as([*]const u8, @ptrCast(message))[0..message_size];
            const value: Message = .{
                .lsn = .{ .value = message_lsn },
                .transactional = transactional,
                .prefix = prefix_slice,
                .payload = payload,
                .txn = optionalTxn(c_txn),
            };
            callVoid(plugin.scratch, &ctx, config.message, .{ state, &ctx, value });
        }

        fn filterByOriginTrampoline(
            raw_ctx: c_context_t,
            origin_id: c_origin_t,
        ) callconv(.c) bool {
            if (comptime !has_skip_origin) return false;
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), false);
            const origin: u32 = origin_id;
            return callBool(plugin.scratch, &ctx, config.skip_origin, .{ state, &ctx, origin });
        }

        fn shutdownTrampoline(raw_ctx: c_context_t) callconv(.c) void {
            if (comptime !has_shutdown) return;
            const plugin = requireState(PluginState, raw_ctx);
            const state = &plugin.state;
            var ctx: Context = .init(requireContext(raw_ctx), false);
            callVoid(plugin.scratch, &ctx, config.shutdown, .{ state, &ctx });
        }
    };
}
