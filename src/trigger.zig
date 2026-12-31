//! Triggers: a pgrx-shaped trigger function interface over PostgreSQL's
//! trigger manager. Inject with `pguana.Trigger` and return a
//! `pguana.TriggerResult` from a function declared `RETURNS trigger`.

const std = @import("std");
const mem = std.mem;

const c = @import("pguana_c");

const custom = @import("custom.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");

/// A trigger invocation. An injected parameter: lazy `pguana.function`
/// wrappers call `pguanaInject(fcinfo)` when the trigger manager invokes the
/// extension's function.
pub const Trigger = struct {
    td: *c.TriggerData,

    pub const When = enum { before, after, instead };
    pub const Level = enum { row, statement };
    pub const Operation = enum { insert, update, delete, truncate };

    pub fn pguanaInject(fcinfo: c.FunctionCallInfo) Trigger {
        const td = triggerData(fcinfo) orelse {
            const failure = err.raise(
                .trigger_protocol_violated,
                "pguana.Trigger used outside a trigger function",
                .{},
            );
            err.rethrow(failure);
        };
        return .{ .td = td };
    }

    fn triggerData(fcinfo: c.FunctionCallInfo) ?*c.TriggerData {
        if (fcinfo == null) return null;
        const ctx = fcinfo.*.context;
        if (ctx == null) return null;
        const is_trigger: c.NodeTag = @intCast(c.T_TriggerData);
        if (ctx.*.type != is_trigger) return null;
        return @ptrCast(@alignCast(ctx));
    }

    /// The trigger's name in `pg_trigger` (`tgname`).
    pub fn name(self: Trigger) []const u8 {
        const trig = self.td.tg_trigger;
        if (trig == null) return "";
        const p = trig.*.tgname;
        if (p == null) return "";
        return mem.span(@as([*:0]const u8, @ptrCast(p)));
    }

    pub fn when(self: Trigger) When {
        const timing = self.td.tg_event & @as(u32, @intCast(c.TRIGGER_EVENT_TIMINGMASK));
        if (timing == @as(u32, @intCast(c.TRIGGER_EVENT_BEFORE))) return .before;
        if (timing == @as(u32, @intCast(c.TRIGGER_EVENT_INSTEAD))) return .instead;
        return .after;
    }

    pub fn level(self: Trigger) Level {
        const row_bit: u32 = @intCast(c.TRIGGER_EVENT_ROW);
        return if ((self.td.tg_event & row_bit) != 0) .row else .statement;
    }

    pub fn operation(self: Trigger) Operation {
        const op_mask: u32 = @intCast(c.TRIGGER_EVENT_OPMASK);
        const op = self.td.tg_event & op_mask;
        if (op == @as(u32, @intCast(c.TRIGGER_EVENT_INSERT))) return .insert;
        if (op == @as(u32, @intCast(c.TRIGGER_EVENT_UPDATE))) return .update;
        if (op == @as(u32, @intCast(c.TRIGGER_EVENT_DELETE))) return .delete;
        return .truncate;
    }

    /// The OLD row for a row-level UPDATE or DELETE. Null for INSERT,
    /// statement-level triggers, and TRUNCATE.
    pub fn old(self: Trigger) ?TriggerTuple {
        if (self.level() != .row) return null;
        return switch (self.operation()) {
            .update, .delete => self.wrap(self.td.tg_trigtuple),
            .insert, .truncate => null,
        };
    }

    /// The NEW row for a row-level INSERT or UPDATE. Null for DELETE,
    /// statement-level triggers, and TRUNCATE.
    pub fn new(self: Trigger) ?TriggerTuple {
        if (self.level() != .row) return null;
        return switch (self.operation()) {
            .insert => self.wrap(self.td.tg_trigtuple),
            .update => self.wrap(self.td.tg_newtuple),
            .delete, .truncate => null,
        };
    }

    fn wrap(self: Trigger, tuple: c.HeapTuple) ?TriggerTuple {
        if (tuple == null) return null;
        const rel = self.td.tg_relation;
        if (rel == null) return null;
        return .{ .tuple = tuple, .desc = rel.*.rd_att };
    }

    /// The arguments from `EXECUTE FUNCTION ... (...)` (`tg_argv`).
    pub fn args(self: Trigger) Args {
        const trig = self.td.tg_trigger;
        if (trig == null) return .{ .items = null, .count = 0 };
        if (trig.*.tgnargs <= 0) return .{ .items = null, .count = 0 };
        const raw_args = trig.*.tgargs;
        if (raw_args == null) return .{ .items = null, .count = 0 };
        return .{
            .items = @ptrCast(raw_args),
            .count = @intCast(trig.*.tgnargs),
        };
    }

    /// The table name the trigger is attached to.
    pub fn relationName(self: Trigger) []const u8 {
        const rel = self.td.tg_relation;
        if (rel == null) return "";
        const rd_rel = rel.*.rd_rel;
        if (rd_rel == null) return "";
        return mem.sliceTo(&rd_rel.*.relname.data, 0);
    }

    /// The schema name of the table the trigger is attached to.
    pub fn relationSchema(self: Trigger) ![]const u8 {
        const rel = self.td.tg_relation;
        if (rel == null) return "";
        const rd_rel = rel.*.rd_rel;
        if (rd_rel == null) return "";
        const raw_name = try guard.call(c.get_namespace_name, .{rd_rel.*.relnamespace});
        if (raw_name == null) return "";
        return mem.span(@as([*:0]const u8, @ptrCast(raw_name)));
    }
};

/// The text arguments attached to a trigger, as a zero-copy view over
/// `tg_argv`.
pub const Args = struct {
    items: ?[*]const ?[*:0]const u8,
    count: usize,

    pub fn len(self: Args) usize {
        return self.count;
    }

    pub fn get(self: Args, index: usize) ?[]const u8 {
        if (index >= self.count) return null;
        const ptrs = self.items orelse return null;
        const p = ptrs[index] orelse return null;
        return mem.span(p);
    }
};

/// A row handed to an OLD or NEW trigger variable: the raw `HeapTuple` and the
/// relation's `TupleDesc`.
pub const TriggerTuple = struct {
    tuple: c.HeapTuple,
    desc: c.TupleDesc,

    pub const Field = struct {
        datum: c.Datum,
        isnull: bool,
    };

    /// The raw datum and NULL flag for a 0-based column.
    pub fn datum(self: TriggerTuple, col: usize) !Field {
        const natts: usize = self.columnCount();
        if (col >= natts) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        var isnull = false;
        const value = shim.pguana_heap_getattr(self.tuple, @intCast(col + 1), self.desc, &isnull);
        return .{ .datum = value, .isnull = isnull };
    }

    /// Decode a 0-based column. `?T` returns null for a NULL column; a bare
    /// `T` raises `null_value_not_allowed`.
    pub fn get(self: TriggerTuple, comptime T: type, col: usize) !T {
        const field = try self.datum(col);
        const oid = self.columnOid(col) orelse
            return err.raise(.internal_error, "column has no type OID", .{});
        const info = @typeInfo(T);
        if (info == .optional) {
            if (field.isnull) return null;
            try types.checkOidWith(info.optional.child, oid, custom.Empty);
            const value = try types.decodeDatumWith(
                info.optional.child,
                field.datum,
                oid,
                custom.Empty,
            );
            return value;
        }
        if (field.isnull) {
            return err.raise(.null_value_not_allowed, "column is NULL", .{});
        }
        try types.checkOidWith(T, oid, custom.Empty);
        return types.decodeDatumWith(T, field.datum, oid, custom.Empty);
    }

    fn columnOid(self: TriggerTuple, col: usize) ?c.Oid {
        if (col >= self.columnCount()) return null;
        const oid = shim.pguana_tupdesc_attr_typid(self.desc, @intCast(col));
        return if (oid == 0) null else oid;
    }

    /// Decode a column by name.
    pub fn getByName(self: TriggerTuple, comptime T: type, name: []const u8) !T {
        const col = self.findColumn(name) orelse {
            return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
        };
        return self.get(T, col);
    }

    /// Return a new tuple with a 0-based column replaced. `?T` with null sets
    /// the column to NULL. The new tuple is allocated in CurrentMemoryContext.
    pub fn set(self: TriggerTuple, comptime T: type, col: usize, value: T) !TriggerTuple {
        const oid = self.columnOid(col) orelse
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        try types.checkOidWith(T, oid, custom.Empty);
        const encoded = try types.encodeParam(T, value);
        return self.modify(col, encoded[0], encoded[1] != 0);
    }

    /// Return a new tuple with a column set to NULL.
    pub fn setNull(self: TriggerTuple, col: usize) !TriggerTuple {
        return self.modify(col, 0, true);
    }

    /// Return a new tuple with a named column replaced.
    pub fn setByName(
        self: TriggerTuple,
        comptime T: type,
        name: []const u8,
        value: T,
    ) !TriggerTuple {
        const col = self.findColumn(name) orelse {
            return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
        };
        return self.set(T, col, value);
    }

    /// Number of columns in the row, including dropped columns.
    pub fn columnCount(self: TriggerTuple) usize {
        return @intCast(shim.pguana_tupdesc_natts(self.desc));
    }

    /// Name of a 0-based column, or null when the column was dropped or the
    /// index is out of range.
    pub fn columnName(self: TriggerTuple, col: usize) ?[]const u8 {
        if (col >= self.columnCount()) return null;
        const name = shim.pguana_tupdesc_attr_name(self.desc, @intCast(col)) orelse return null;
        return mem.span(name);
    }

    /// Render a 0-based column as text with its type's output function, or
    /// null for a NULL value. Dropped columns are null. The slice lives in
    /// CurrentMemoryContext until the next context reset.
    pub fn columnText(self: TriggerTuple, col: usize) !?[]const u8 {
        if (col >= self.columnCount()) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        if (self.columnName(col) == null) return null;
        const value = try guard.call(c.SPI_getvalue, .{
            self.tuple,
            self.desc,
            @as(c_int, @intCast(col + 1)),
        });
        if (value == null) return null;
        return mem.span(@as([*:0]const u8, @ptrCast(value)));
    }

    /// Return a new tuple with a named column set to NULL.
    pub fn setNullByName(self: TriggerTuple, name: []const u8) !TriggerTuple {
        const col = self.findColumn(name) orelse {
            return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
        };
        return self.setNull(col);
    }

    /// Find the 0-based column index for a name.
    pub fn findColumn(self: TriggerTuple, name: []const u8) ?usize {
        var i: usize = 0;
        while (i < self.columnCount()) : (i += 1) {
            const col_name = self.columnName(i) orelse continue;
            if (mem.eql(u8, col_name, name)) return i;
        }
        return null;
    }

    fn modify(self: TriggerTuple, col: usize, value: c.Datum, is_null: bool) !TriggerTuple {
        const natts: usize = self.columnCount();
        if (col >= natts) {
            return err.raiseFmt(.invalid_parameter_value, "column {d} is out of range", .{col});
        }
        const gpa = palloc.allocator;
        const values = try gpa.alloc(c.Datum, natts);
        const nulls = try gpa.alloc(bool, natts);
        const replaces = try gpa.alloc(bool, natts);
        @memset(values, 0);
        @memset(nulls, false);
        @memset(replaces, false);
        values[col] = value;
        nulls[col] = is_null;
        replaces[col] = true;
        const new_tuple = try guard.call(c.heap_modify_tuple, .{
            self.tuple,
            self.desc,
            values.ptr,
            nulls.ptr,
            replaces.ptr,
        });
        if (new_tuple == null) {
            return err.raise(.internal_error, "heap_modify_tuple returned null", .{});
        }
        return .{ .tuple = new_tuple, .desc = self.desc };
    }
};

/// The return value of a trigger function (`RETURNS trigger`). For a BEFORE
/// or INSTEAD OF row-level trigger, return the NEW row to proceed, the OLD
/// row to keep it unchanged where PostgreSQL allows it, or skip the row with
/// null. AFTER and statement-level triggers ignore the value, so return
/// `returnNull()`.
pub const TriggerResult = struct {
    datum: c.Datum,

    pub const pguana_sql_name = "trigger";

    pub fn pguanaToDatum(self: TriggerResult) !c.Datum {
        return self.datum;
    }

    /// Return a tuple (typically the modified NEW row from a BEFORE trigger).
    pub fn returnNew(tuple: TriggerTuple) TriggerResult {
        return .{ .datum = shim.pguana_pointer_datum(@ptrCast(tuple.tuple)) };
    }

    /// Return the OLD row unchanged.
    pub fn returnOld(tuple: TriggerTuple) TriggerResult {
        return .{ .datum = shim.pguana_pointer_datum(@ptrCast(tuple.tuple)) };
    }

    /// Return an explicit tuple.
    pub fn returnTuple(tuple: TriggerTuple) TriggerResult {
        return .{ .datum = shim.pguana_pointer_datum(@ptrCast(tuple.tuple)) };
    }

    /// Return NULL: skip the operation for a BEFORE row trigger, or the
    /// normal result for AFTER and statement-level triggers.
    pub fn returnNull() TriggerResult {
        return .{ .datum = 0 };
    }

    /// An alias for `returnNull`: skip the row in a BEFORE row trigger.
    pub fn skip() TriggerResult {
        return .{ .datum = 0 };
    }
};
