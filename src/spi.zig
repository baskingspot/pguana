//! SPI: guarded connect/finish, typed parameter binding, prepared plans, and
//! row reading. Every PostgreSQL call goes through the guard, so an error
//! unwinds through ordinary Zig `try` and the caller's defers run.

const std = @import("std");
const assert = std.debug.assert;
const mem = std.mem;
const Allocator = mem.Allocator;

const c = @import("pguana_c");

const cstr = @import("cstr.zig");
const custom = @import("custom.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const palloc = @import("palloc.zig");
const debug_allocator = @import("pg_alloc.zig").debug_allocator;
const shim = @import("shim.zig");
const types = @import("types.zig");

const runtime_safety = @import("builtin").mode.runtimeSafety();

pub const Error = err.Error;

const tuple_table_ptr_t = @typeInfo(@TypeOf(c.SPI_freetuptable)).@"fn".param_types[0].?;

const ConnToken = if (runtime_safety) u64 else void;

const DebugState = if (runtime_safety) struct {
    var next_id: u64 = 0;
    var active: std.AutoHashMapUnmanaged(u64, void) = .empty;

    fn newConn() u64 {
        next_id += 1;
        active.put(debug_allocator, next_id, {}) catch
            @panic("pguana: debug tracker out of memory");
        return next_id;
    }

    fn closeConn(id: u64) void {
        if (!active.remove(id)) @panic("pguana: SPI connection already finished");
    }

    fn assertLive(id: u64) void {
        if (!active.contains(id)) @panic("pguana: stale SPI connection handle");
    }
} else struct {};

inline fn beginConn() ConnToken {
    if (runtime_safety) return DebugState.newConn();
    return {};
}

inline fn closeConn(id: ConnToken) void {
    if (runtime_safety) DebugState.closeConn(id);
}

inline fn assertConnLive(id: ConnToken) void {
    if (runtime_safety) DebugState.assertLive(id);
}

/// A PostgreSQL type for an explicitly tagged `param`. Use it when the Zig
/// value's inferred type is not the type the statement needs, or for a NULL
/// whose type cannot be inferred from a bare `null`.
pub const ParamKind = enum(c.Oid) {
    bool = c.BOOLOID,
    int2 = c.INT2OID,
    int4 = c.INT4OID,
    int8 = c.INT8OID,
    float4 = c.FLOAT4OID,
    float8 = c.FLOAT8OID,
    text = c.TEXTOID,
    bytea = c.BYTEAOID,
    oid = c.OIDOID,
};

/// An explicitly typed bind parameter built by `pguana.param`.
pub const Param = struct {
    datum: c.Datum,
    isnull: bool,
    oid: c.Oid,
};

/// Bind a value with an explicit PostgreSQL type. Overrides the type
/// inference that otherwise runs from the Zig type:
///
/// ```zig
/// var rows = try conn.query("SELECT $1::bigint", .{pguana.param(.int8, 42)});
/// var none = try conn.query("SELECT $1::text IS NULL", .{pguana.param(.text, null)});
/// ```
///
/// `null` and `?T` with a null payload bind a NULL of the named type. A text
/// or bytea value is copied into the current memory context; keep the returned
/// `Param` alive only until that context resets.
pub fn param(comptime kind: ParamKind, value: anytype) Error!Param {
    const oid = @backingInt(kind);
    if (@TypeOf(value) == @TypeOf(null)) {
        return .{ .datum = 0, .isnull = true, .oid = oid };
    }
    const info = @typeInfo(@TypeOf(value));
    if (info == .optional) {
        if (value) |v| return param(kind, v);
        return .{ .datum = 0, .isnull = true, .oid = oid };
    }
    return switch (kind) {
        .bool => blk: {
            if (@TypeOf(value) != bool) {
                @compileError("pguana: param(.bool) expects a bool");
            }
            break :blk .{ .datum = c.BoolGetDatum(value), .isnull = false, .oid = oid };
        },
        .int2 => intParam(i16, oid, value),
        .int4 => intParam(i32, oid, value),
        .int8 => intParam(i64, oid, value),
        .float4 => floatParam(f32, oid, value),
        .float8 => floatParam(f64, oid, value),
        .text => try bytesParam(.text, oid, value),
        .bytea => try bytesParam(.bytea, oid, value),
        .oid => intParam(u32, oid, value),
    };
}

fn intParam(comptime T: type, oid: c.Oid, value: anytype) Param {
    switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int => {},
        else => @compileError("pguana: an integer param expects an integer value"),
    }
    const v: T = @intCast(value);
    const datum: c.Datum = switch (T) {
        i16 => c.Int16GetDatum(v),
        i32 => c.Int32GetDatum(v),
        i64 => c.Int64GetDatum(v),
        u32 => c.ObjectIdGetDatum(v),
        else => unreachable,
    };
    return .{ .datum = datum, .isnull = false, .oid = oid };
}

fn floatParam(comptime T: type, oid: c.Oid, value: anytype) Param {
    const v: T = switch (@typeInfo(@TypeOf(value))) {
        .float, .comptime_float => @floatCast(value),
        .int, .comptime_int => @floatFromInt(value),
        else => @compileError("pguana: a float param expects a number"),
    };
    const datum = if (T == f32) c.Float4GetDatum(v) else c.Float8GetDatum(v);
    return .{ .datum = datum, .isnull = false, .oid = oid };
}

fn bytesParam(comptime kind: ParamKind, oid: c.Oid, value: anytype) Error!Param {
    const bytes = coerceBytes(value);
    const ptr: [*]const u8 = if (bytes.len == 0) "" else bytes.ptr;
    const len: c_int = @intCast(bytes.len);
    const datum = switch (kind) {
        .text => shim.pguana_make_text(ptr, len),
        .bytea => shim.pguana_make_bytea(ptr, len),
        else => unreachable,
    };
    if (datum == 0) return error.OutOfMemory;
    return .{ .datum = datum, .isnull = false, .oid = oid };
}

fn coerceBytes(value: anytype) []const u8 {
    const V = @TypeOf(value);
    if (V == []const u8) return value;
    if (V == *const [0:0]u8) return "";
    const info = @typeInfo(V);
    if (info == .pointer) {
        const p = info.pointer;
        if (p.size == .one and @typeInfo(p.child) == .array) {
            const arr = @typeInfo(p.child).array;
            if (arr.child == u8) return value[0..arr.len];
        }
    }
    @compileError("pguana: a text or bytea param expects a byte slice or string literal");
}

const CursorSlot = struct {
    name: [:0]u8,
    open: bool = true,
    batch_gen: BatchGen,
};

const BatchGen = if (runtime_safety) u64 else void;
const RawBatch = if (runtime_safety) struct {
    slot: *CursorSlot,
    gen: u64,
} else void;
const BatchToken = if (runtime_safety) ?RawBatch else void;

comptime {
    if (!runtime_safety) {
        assert(@sizeOf(ConnToken) == 0);
        assert(@sizeOf(BatchGen) == 0);
        assert(@sizeOf(BatchToken) == 0);
    }
}

inline fn noBatch() BatchToken {
    if (runtime_safety) return null;
    return {};
}

inline fn captureBatch(slot: *CursorSlot) BatchToken {
    if (runtime_safety) return .{ .slot = slot, .gen = slot.batch_gen };
    return {};
}

inline fn assertBatchLive(conn_id: ConnToken, batch: BatchToken) void {
    if (runtime_safety) {
        DebugState.assertLive(conn_id);
        if (batch) |b| {
            if (!b.slot.open or b.slot.batch_gen != b.gen) {
                @panic("pguana: stale SPI cursor batch");
            }
        }
    }
}

/// Generic SPI connection for a custom type registry. Use `pguana.Conn` for
/// built-in types, or `connectWith(extension.Registry)` for custom types. The
/// connection allocates cursor slots and statement argument types in the
/// memory context current before `connect()`. Finish it before that context
/// resets.
pub fn Conn(comptime Registry: type) type {
    return struct {
        const Self = @This();

        finished: bool,
        caller_context: palloc.MemoryContext,
        cursor_slots: std.ArrayList(*CursorSlot),
        conn_id: ConnToken,

        /// Finish this SPI connection. Call once; a second call is a no-op.
        /// Cursors and statements created on the connection expire.
        pub fn finish(self: *Self) void {
            if (self.finished) return;
            self.finished = true;
            closeConn(self.conn_id);
            if (guard.isPoisoned() or guard.cancelPending()) return;
            for (self.cursor_slots.items) |slot| {
                if (!slot.open) continue;
                slot.open = false;
                if (runtime_safety) slot.batch_gen += 1;
                if (shim.pguana_portal_by_name(slot.name.ptr)) |portal| {
                    // ziglint-ignore: Z026 -- cleanup drops cursor close errors
                    _ = guard.call(shim.pguana_cursor_close, .{portal}) catch {};
                }
            }
            // ziglint-ignore: Z026 -- cleanup drops SPI_finish errors; the caller error wins
            _ = guard.call(c.SPI_finish, .{}) catch {};
        }

        /// Execute a read-write statement that returns no rows (DML, DDL,
        /// utility) and return the number of rows affected.
        pub fn exec(self: *const Self, sql: []const u8, params: anytype) Error!u64 {
            _ = self;
            const status = try execute(Registry, sql, params, false);
            try checkStatus("SPI exec", status);
            return c.SPI_processed;
        }

        /// Execute a read-write statement and return a cursor over its result
        /// rows. Use this for `INSERT ... RETURNING` and locking selects. The
        /// `Rows` view and its rows borrow the connection's SPI result until
        /// the next SPI execution on this connection or `finish`.
        pub fn execRows(
            self: *const Self,
            sql: []const u8,
            params: anytype,
        ) Error!Rows(Registry) {
            const status = try execute(Registry, sql, params, false);
            return makeRows(
                Registry,
                "SPI execRows",
                status,
                self.caller_context,
                self.conn_id,
                noBatch(),
            );
        }

        /// Execute a read-only query and return a cursor over the result. The
        /// `Rows` view and its rows borrow the connection's SPI result until
        /// the next SPI execution on this connection or `finish`.
        pub fn query(
            self: *const Self,
            sql: []const u8,
            params: anytype,
        ) Error!Rows(Registry) {
            const status = try execute(Registry, sql, params, true);
            return makeRows(
                Registry,
                "SPI query",
                status,
                self.caller_context,
                self.conn_id,
                noBatch(),
            );
        }

        /// Run a read-only query and return the first column of its first row,
        /// copied into the memory context that was current before `connect`.
        /// Returns null when the query returns no rows; a NULL column raises
        /// unless `T` is optional.
        pub fn queryOne(
            self: *const Self,
            comptime T: type,
            sql: []const u8,
            params: anytype,
        ) Error!One(T) {
            var rows = try self.query(sql, params);
            return firstValue(Registry, T, &rows);
        }

        /// Run a read-write query and return the first column of its first row,
        /// copied into the memory context that was current before `connect`.
        /// Use this instead of `queryOne` when the query must see rows written
        /// earlier in the same backend call.
        pub fn execRowsOne(
            self: *const Self,
            comptime T: type,
            sql: []const u8,
            params: anytype,
        ) Error!One(T) {
            var rows = try self.execRows(sql, params);
            return firstValue(Registry, T, &rows);
        }

        /// Run a read-only query and copy its rows into a slice of `T`, matching
        /// struct fields to result columns by name. The rows live in the memory
        /// context that was current before `connect`.
        pub fn queryAs(
            self: *const Self,
            comptime T: type,
            sql: []const u8,
            params: anytype,
        ) Error![]T {
            var rows = try self.query(sql, params);
            return collectRows(Registry, T, &rows, self.caller_context.allocator());
        }

        /// Run a read-write query and copy its rows into a slice of `T`, matching
        /// struct fields to result columns by name. Use this instead of `queryAs`
        /// when the query must see rows written earlier in the same backend call.
        pub fn execRowsAs(
            self: *const Self,
            comptime T: type,
            sql: []const u8,
            params: anytype,
        ) Error![]T {
            var rows = try self.execRows(sql, params);
            return collectRows(Registry, T, &rows, self.caller_context.allocator());
        }

        /// Open a read-only cursor over a query. Fetch rows in batches with
        /// `Cursor.fetch`, and release the portal with `Cursor.close` or by
        /// finishing the connection. The cursor borrows the connection and
        /// must not outlive it.
        pub fn openCursor(
            self: *Self,
            sql: []const u8,
            params: anytype,
        ) Error!Cursor(Registry) {
            const info = @typeInfo(@TypeOf(params));
            if (info != .@"struct" or !info.@"struct".is_tuple) {
                @compileError("pguana: SPI parameters must be a tuple");
            }
            const n = info.@"struct".field_names.len;
            var values: [n]c.Datum = undefined;
            var type_oids: [n]c.Oid = undefined;
            var nulls: [n]u8 = undefined;
            try encodeArgs(Registry, params, values[0..], type_oids[0..], nulls[0..]);
            var sql_buf: [sql_stack_len]u8 = undefined;
            const sql_z = try sqlZ(sql, &sql_buf);
            defer releaseSqlZ(sql, sql_z);
            const portal = try guard.call(c.SPI_cursor_open_with_args, .{
                null,
                sql_z.ptr,
                @intCast(n),
                if (n == 0) null else type_oids[0..].ptr,
                if (n == 0) null else values[0..].ptr,
                if (n == 0) null else nulls[0..].ptr,
                true,
                0,
            });
            if (portal == null) return spiStatusError("SPI_cursor_open_with_args", c.SPI_result);
            const slot_gpa = self.caller_context.allocator();
            const portal_opaque: *anyopaque = @ptrCast(portal);
            const raw_name = shim.pguana_portal_name(portal_opaque) orelse
                return err.raise(.internal_error, "cursor has no portal name", .{});
            const slot = try slot_gpa.create(CursorSlot);
            slot.* = .{
                .name = try slot_gpa.dupeSentinel(u8, mem.span(raw_name), 0),
                .open = true,
                .batch_gen = if (runtime_safety) 0 else {},
            };
            try self.cursor_slots.append(slot_gpa, slot);
            return .{
                .slot = slot,
                .last_table = null,
                .closed = false,
                .caller_context = self.caller_context,
                .conn_id = self.conn_id,
            };
        }

        /// Prepare a reusable plan. `arg_types` is a tuple of Zig types or
        /// `ParamKind` values, for example `.{ []const u8, i64 }` or `.{ .text }`.
        /// The plan lives in the SPI connection and is freed by `finish` or by
        /// `Stmt.free`. The cached argument type slice lives in the memory
        /// context current before `connect()`; free the statement or finish the
        /// connection before that context resets.
        pub fn prepare(
            self: *const Self,
            sql: []const u8,
            comptime arg_types: anytype,
        ) Error!Stmt(Registry) {
            const info = @typeInfo(@TypeOf(arg_types));
            if (info != .@"struct" or !info.@"struct".is_tuple) {
                @compileError("pguana: prepare argument types must be a tuple");
            }
            const n = info.@"struct".field_names.len;
            var oids: [n]c.Oid = undefined;
            inline for (info.@"struct".field_names, 0..) |fname, i| {
                const item = @field(arg_types, fname);
                if (@TypeOf(item) == type) {
                    oids[i] = try types.oidForWith(item, Registry);
                } else if (@TypeOf(item) == ParamKind) {
                    oids[i] = @backingInt(item);
                } else {
                    @compileError(
                        "pguana: prepare argument types must be Zig types " ++
                            "or pguana.spi.ParamKind values",
                    );
                }
            }
            var sql_buf: [sql_stack_len]u8 = undefined;
            const sql_z = try sqlZ(sql, &sql_buf);
            defer releaseSqlZ(sql, sql_z);
            const plan = try guard.call(c.SPI_prepare, .{
                sql_z.ptr,
                @intCast(n),
                if (n == 0) null else oids[0..].ptr,
            });
            if (plan == null) return spiStatusError("SPI_prepare", c.SPI_result);
            const arg_oids = self.caller_context.allocator().dupe(
                c.Oid,
                oids[0..n],
            ) catch |e| {
                // ziglint-ignore: Z026 -- cleanup drops SPI_freeplan status
                _ = guard.call(c.SPI_freeplan, .{plan}) catch {};
                return e;
            };
            return .{
                .plan = plan,
                .freed = false,
                .nargs = n,
                .arg_oids = arg_oids,
                .caller_context = self.caller_context,
                .conn_id = self.conn_id,
            };
        }
    };
}

/// Generic cursor type for a custom type registry. Use `pguana.Cursor` for
/// built-in types. A cursor over a query result opened with
/// `Conn.openCursor`; close it before the connection finishes.
pub fn Cursor(comptime Registry: type) type {
    return struct {
        const Self = @This();

        slot: *CursorSlot,
        last_table: ?*c.SPITupleTable,
        closed: bool,
        caller_context: palloc.MemoryContext,
        conn_id: ConnToken,

        /// Fetch up to `count` rows forward. A `count` of 0 fetches all remaining
        /// rows. The returned `Rows` and its rows borrow the connection's SPI
        /// result table until the next SPI execution on the connection, the
        /// next `fetch`, `close`, or `finish`.
        pub fn fetch(self: *Self, count: usize) Error!Rows(Registry) {
            assertConnLive(self.conn_id);
            if (runtime_safety) {
                if (self.closed) @panic("pguana: cursor fetch after close");
                if (!self.slot.open) @panic("pguana: cursor portal is closed");
                self.slot.batch_gen += 1;
            }
            if (self.last_table) |table| {
                self.last_table = null;
                try guard.call(c.SPI_freetuptable, .{@as(tuple_table_ptr_t, @ptrCast(table))});
            }
            const portal = shim.pguana_portal_by_name(self.slot.name.ptr) orelse
                return err.raise(.internal_error, "cursor portal is no longer open", .{});
            try guard.call(shim.pguana_cursor_fetch, .{ portal, true, @intCast(count) });
            const table: ?*c.SPITupleTable = if (c.SPI_tuptable == null)
                null
            else
                @ptrCast(c.SPI_tuptable);
            self.last_table = table;
            return .{
                .table = table,
                .count = @intCast(c.SPI_processed),
                .index = 0,
                .caller_context = self.caller_context,
                .conn_id = self.conn_id,
                .batch = captureBatch(self.slot),
                .row_valid = if (runtime_safety) false else {},
            };
        }

        /// Close the cursor portal and release its tuple table. Rows fetched
        /// from it expire. Safe to call more than once.
        pub fn close(self: *Self) void {
            if (self.closed) return;
            self.closed = true;
            self.slot.open = false;
            if (runtime_safety) self.slot.batch_gen += 1;
            if (guard.isPoisoned() or guard.cancelPending()) return;
            if (self.last_table) |table| {
                self.last_table = null;
                const table_ptr: tuple_table_ptr_t = @ptrCast(table);
                // ziglint-ignore: Z026 -- cleanup drops tuple table release errors
                _ = guard.call(c.SPI_freetuptable, .{table_ptr}) catch {};
            }
            if (shim.pguana_portal_by_name(self.slot.name.ptr)) |portal| {
                // ziglint-ignore: Z026 -- cleanup drops SPI_cursor_close errors
                _ = guard.call(shim.pguana_cursor_close, .{portal}) catch {};
            }
        }
    };
}

/// Generic prepared statement type for a custom type registry. Use
/// `pguana.Stmt` for built-in types. A prepared SPI plan sharing the
/// connection's SPI state and a cached argument-type slice in the pre-connect
/// memory context. Free it with `free`, or let `finish` drop the plan; call
/// `free` before `finish` and before the pre-connect context resets.
pub fn Stmt(comptime Registry: type) type {
    return struct {
        const Self = @This();

        plan: c.SPIPlanPtr,
        freed: bool,
        nargs: usize,
        arg_oids: []c.Oid,
        caller_context: palloc.MemoryContext,
        conn_id: ConnToken,

        /// Free the plan and its cached argument OIDs. Call before the owning
        /// connection's `finish` and before the pre-connect context resets.
        /// Safe to call more than once; `finish` also releases the plan.
        pub fn free(self: *Self) void {
            if (self.freed) return;
            self.freed = true;
            if (guard.isPoisoned() or guard.cancelPending()) return;
            self.caller_context.allocator().free(self.arg_oids);
            if (self.plan == null) return;
            // ziglint-ignore: Z026 -- cleanup drops SPI_freeplan status
            _ = guard.call(c.SPI_freeplan, .{self.plan}) catch {};
        }

        /// Execute the plan read-write and return the number of rows affected.
        pub fn exec(self: *const Self, params: anytype) Error!u64 {
            const status = try self.run(params, false);
            try checkStatus("SPI statement exec", status);
            return c.SPI_processed;
        }

        /// Execute the plan read-only and return a cursor over its result rows.
        /// The `Rows` view borrows the connection's SPI result until the next
        /// SPI execution or `finish`.
        pub fn query(self: *const Self, params: anytype) Error!Rows(Registry) {
            const status = try self.run(params, true);
            return makeRows(
                Registry,
                "SPI statement query",
                status,
                self.caller_context,
                self.conn_id,
                noBatch(),
            );
        }

        /// Execute the plan read-write and return a cursor over its result rows.
        /// The `Rows` view borrows the connection's SPI result until the next
        /// SPI execution or `finish`.
        pub fn execRows(self: *const Self, params: anytype) Error!Rows(Registry) {
            const status = try self.run(params, false);
            return makeRows(
                Registry,
                "SPI statement execRows",
                status,
                self.caller_context,
                self.conn_id,
                noBatch(),
            );
        }

        /// Execute the plan read-only and return the first column of its first
        /// row, copied into the memory context that was current before `connect`.
        /// Returns null when the plan returns no rows; a NULL column raises unless
        /// `T` is optional.
        pub fn queryOne(self: *const Self, comptime T: type, params: anytype) Error!One(T) {
            var rows = try self.query(params);
            return firstValue(Registry, T, &rows);
        }

        /// Execute the plan read-write and return the first column of its first
        /// row, copied into the memory context that was current before `connect`.
        pub fn execRowsOne(self: *const Self, comptime T: type, params: anytype) Error!One(T) {
            var rows = try self.execRows(params);
            return firstValue(Registry, T, &rows);
        }

        /// Execute the plan read-only and collect the rows into a slice of `T`,
        /// matching struct fields to columns by name. The rows are copied into
        /// the memory context that was current before `connect`.
        pub fn queryAs(self: *const Self, comptime T: type, params: anytype) Error![]T {
            var rows = try self.query(params);
            return collectRows(Registry, T, &rows, self.caller_context.allocator());
        }

        /// Execute the plan read-write and collect the rows into a slice of `T`,
        /// matching struct fields to columns by name. The rows are copied into
        /// the memory context that was current before `connect`.
        pub fn execRowsAs(self: *const Self, comptime T: type, params: anytype) Error![]T {
            var rows = try self.execRows(params);
            return collectRows(Registry, T, &rows, self.caller_context.allocator());
        }

        fn run(self: *const Self, params: anytype, read_only: bool) Error!c_int {
            assertConnLive(self.conn_id);
            if (runtime_safety) {
                if (self.freed) @panic("pguana: prepared statement used after free");
                if (self.plan == null) @panic("pguana: prepared statement has no plan");
            }
            const info = @typeInfo(@TypeOf(params));
            if (info != .@"struct" or !info.@"struct".is_tuple) {
                @compileError("pguana: SPI parameters must be a tuple");
            }
            const n = info.@"struct".field_names.len;
            if (n != self.nargs) {
                return err.raiseFmt(
                    .invalid_parameter_value,
                    "prepared statement expects {d} parameter(s), got {d}",
                    .{ self.nargs, n },
                );
            }
            var values: [n]c.Datum = undefined;
            var type_oids: [n]c.Oid = undefined;
            var nulls: [n]u8 = undefined;
            try encodeArgs(Registry, params, values[0..], type_oids[0..], nulls[0..]);
            inline for (0..n) |i| {
                const expected = self.arg_oids[i];
                if (expected != type_oids[i]) {
                    return err.raiseFmt(
                        .datatype_mismatch,
                        "prepared statement parameter {d} has type OID {d}, got OID {d}",
                        .{ i + 1, expected, type_oids[i] },
                    );
                }
            }
            return guard.call(c.SPI_execute_plan, .{
                self.plan,
                if (n == 0) null else values[0..].ptr,
                if (n == 0) null else nulls[0..].ptr,
                read_only,
                0,
            });
        }
    };
}

fn One(comptime T: type) type {
    return if (@typeInfo(T) == .optional) T else ?T;
}

fn firstValue(comptime Registry: type, comptime T: type, rows: *Rows(Registry)) Error!One(T) {
    if (!rows.next()) return null;
    const value = try rows.row().get(T, 0);
    return value;
}

/// Compatibility alias for the default connection type returned by
/// `connect()`. Use `pguana.Conn` in extension code.
pub const DefaultConn = Conn(custom.Empty);

/// Start SPI with the built-in type registry. Use `pguana.Conn` for the
/// connection type; call `connectWith(extension.Registry)` when parameters or
/// rows use custom types.
pub fn connect() Error!DefaultConn {
    return connectWith(custom.Empty);
}

/// Start SPI with a manifest type registry, for custom types, arrays of them,
/// and rows that decode custom types. Use `connect()` when only built-in types
/// are involved.
pub fn connectWith(comptime Registry: type) Error!Conn(Registry) {
    const saved_context: palloc.MemoryContext = .current();
    const status = try guard.call(c.SPI_connect, .{});
    if (status != c.SPI_OK_CONNECT) return spiStatusError("SPI_connect", status);
    return .{
        .finished = false,
        .caller_context = saved_context,
        .cursor_slots = .empty,
        .conn_id = beginConn(),
    };
}

/// Generic result rows for a custom type registry. Use `pguana.Rows` for
/// built-in types. The view and rows returned from it borrow the SPI result
/// table until the next SPI execution on the connection or `finish`; copy a
/// value with `Row.get` to keep it longer.
pub fn Rows(comptime Registry: type) type {
    return struct {
        const Self = @This();

        table: ?*c.SPITupleTable,
        count: usize,
        index: usize,
        caller_context: palloc.MemoryContext,
        conn_id: ConnToken,
        batch: BatchToken,
        row_valid: if (runtime_safety) bool else void,

        /// Advance to the next row. Returns false at the end. The result table
        /// remains borrowed until the next SPI execution or `finish`.
        pub fn next(self: *Self) bool {
            assertBatchLive(self.conn_id, self.batch);
            if (self.index >= self.count) {
                if (runtime_safety) self.row_valid = false;
                return false;
            }
            self.index += 1;
            if (runtime_safety) self.row_valid = true;
            return true;
        }

        /// Borrow the current row. Valid until the next SPI execution on the
        /// connection, `Cursor.fetch`, or `finish`.
        pub fn row(self: *const Self) Row(Registry) {
            assertBatchLive(self.conn_id, self.batch);
            if (runtime_safety) {
                if (!self.row_valid) @panic("pguana: row() called without a current row");
            }
            return .{
                .table = self.table,
                .index = self.index - 1,
                .caller_context = self.caller_context,
                .conn_id = self.conn_id,
                .batch = self.batch,
            };
        }
    };
}

/// Generic row view for a custom type registry. Use `pguana.Row` for built-in
/// types. A `Row` borrows the SPI tuple table; `get` copies into the caller
/// context and `borrow` points into SPI memory.
pub fn Row(comptime Registry: type) type {
    return struct {
        const Self = @This();

        table: ?*c.SPITupleTable,
        index: usize,
        caller_context: palloc.MemoryContext,
        conn_id: ConnToken,
        batch: BatchToken,

        /// Copy a 0-based column into the memory context that was current
        /// before `connect`, so it outlives the connection. A NULL column
        /// raises unless `T` is optional.
        pub fn get(self: *const Self, comptime T: type, col: usize) Error!T {
            const field = try self.readField(col);
            return decodeCopied(
                Registry,
                T,
                field.datum,
                field.isnull,
                field.oid,
                self.caller_context,
            );
        }

        /// Copy a column by name into the memory context that was current before
        /// `connect`.
        pub fn getByName(self: *const Self, comptime T: type, name: []const u8) Error!T {
            return self.get(T, try self.findColumn(name));
        }

        /// Read a 0-based column without copying. A slice points into SPI memory
        /// and is valid only until the next SPI execution on the connection or
        /// `finish`; copy it with `get` to keep it longer.
        pub fn borrow(self: *const Self, comptime T: type, col: usize) Error!T {
            const field = try self.readField(col);
            return decodeColumn(Registry, T, field.datum, field.isnull, field.oid);
        }

        /// Borrow a column by name; same lifetime as `borrow`.
        pub fn borrowByName(self: *const Self, comptime T: type, name: []const u8) Error!T {
            return self.borrow(T, try self.findColumn(name));
        }

        const Field = struct {
            datum: c.Datum,
            isnull: bool,
            oid: c.Oid,
        };

        fn readField(self: *const Self, col: usize) Error!Field {
            assertBatchLive(self.conn_id, self.batch);
            const table = self.table orelse {
                return err.raise(.internal_error, "row has no SPI result table", .{});
            };
            assert(@as(u64, @intCast(self.index)) < table.numvals);
            const tuple = table.vals[self.index];
            const desc = table.tupdesc;
            const natts: usize = @intCast(shim.pguana_tupdesc_natts(desc));
            if (col >= natts) {
                return err.raiseFmt(
                    .invalid_parameter_value,
                    "column {d} is out of range",
                    .{col},
                );
            }
            var isnull = false;
            const datum = try guard.call(c.SPI_getbinval, .{
                tuple,
                desc,
                @intCast(col + 1),
                &isnull,
            });
            return .{
                .datum = datum,
                .isnull = isnull,
                .oid = shim.pguana_tupdesc_attr_typid(desc, @intCast(col)),
            };
        }

        fn findColumn(self: *const Self, name: []const u8) Error!usize {
            assertBatchLive(self.conn_id, self.batch);
            const table = self.table orelse {
                return err.raise(.internal_error, "row has no SPI result table", .{});
            };
            return findColumnInDesc(table.tupdesc, name);
        }
    };
}

fn findColumnInDesc(desc: c.TupleDesc, name: []const u8) Error!usize {
    const natts: usize = @intCast(shim.pguana_tupdesc_natts(desc));
    var i: usize = 0;
    while (i < natts) : (i += 1) {
        const fname = shim.pguana_tupdesc_attr_name(desc, @intCast(i)) orelse continue;
        if (cstr.eql(fname, name)) return i;
    }
    return err.raiseFmt(.undefined_column, "no column named {s}", .{name});
}

fn isByValueType(comptime T: type) bool {
    return T == bool or T == i16 or T == i32 or T == i64 or T == f32 or T == f64 or
        T == types.Uuid or T == types.Date or T == types.Time or T == types.TimeTz or
        T == types.Timestamp or T == types.TimestampTz or T == types.Interval or
        T == types.Oid or T == types.Name or T == types.Char or T == types.Lsn or
        T == types.Xid;
}

fn needsDatumCopy(comptime T: type) bool {
    if (T == []u8) return false;
    const info = @typeInfo(T);
    if (info == .optional) return needsDatumCopy(info.optional.child);
    return !isByValueType(T);
}

fn decodeCopied(
    comptime Registry: type,
    comptime T: type,
    datum: c.Datum,
    isnull: bool,
    oid: c.Oid,
    caller_context: palloc.MemoryContext,
) Error!T {
    const info = @typeInfo(T);
    if (info == .optional) {
        if (isnull) return null;
        const value = try decodeCopied(
            Registry,
            info.optional.child,
            datum,
            false,
            oid,
            caller_context,
        );
        return value;
    }
    if (isnull) {
        return err.raise(.null_value_not_allowed, "column is NULL", .{});
    }
    try types.checkOidWith(T, oid, Registry);
    if (comptime !needsDatumCopy(T) and T != []u8) {
        return types.decodeDatumWith(T, datum, oid, Registry);
    }
    const prev = caller_context.switchTo();
    defer _ = prev.switchTo();
    const copied = if (comptime needsDatumCopy(T))
        try guard.call(shim.pguana_datum_copy, .{ datum, oid })
    else
        datum;
    return types.decodeDatumWith(T, copied, oid, Registry);
}

fn decodeColumn(
    comptime Registry: type,
    comptime T: type,
    datum: c.Datum,
    isnull: bool,
    oid: c.Oid,
) Error!T {
    return types.decodeChecked(T, datum, isnull, oid, Registry);
}

fn makeRows(
    comptime Registry: type,
    comptime what: []const u8,
    status: c_int,
    caller_context: palloc.MemoryContext,
    conn_id: ConnToken,
    batch: BatchToken,
) Error!Rows(Registry) {
    try checkStatus(what, status);
    return .{
        .table = if (c.SPI_tuptable == null) null else @ptrCast(c.SPI_tuptable),
        .count = @intCast(c.SPI_processed),
        .index = 0,
        .caller_context = caller_context,
        .conn_id = conn_id,
        .batch = batch,
        .row_valid = if (runtime_safety) false else {},
    };
}

fn collectRows(
    comptime Registry: type,
    comptime T: type,
    rows: *Rows(Registry),
    gpa: Allocator,
) Error![]T {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("pguana: queryAs expects a struct row type");
    const fields = info.@"struct";
    const remaining = rows.count - rows.index;
    if (remaining == 0) return &.{};
    const table = rows.table orelse {
        return err.raise(.internal_error, "row has no SPI result table", .{});
    };
    var cols: [fields.field_names.len]usize = undefined;
    inline for (fields.field_names, 0..) |fname, i| {
        cols[i] = try findColumnInDesc(table.tupdesc, fname);
    }
    const out = try gpa.alloc(T, remaining);
    errdefer gpa.free(out);
    var out_index: usize = 0;
    while (rows.next()) : (out_index += 1) {
        const row = rows.row();
        var item: T = undefined;
        inline for (fields.field_names, fields.field_types, 0..) |fname, ftype, i| {
            @field(item, fname) = try row.get(ftype, cols[i]);
        }
        out[out_index] = item;
    }
    return out;
}

const sql_stack_len = 256;

fn sqlZ(sql: []const u8, buf: *[sql_stack_len]u8) Error![:0]u8 {
    if (cstr.print(buf, sql)) |z| {
        return z;
    } else |_| {}
    const gpa = palloc.allocator;
    const z = try gpa.allocSentinel(u8, sql.len, 0);
    @memcpy(z, sql);
    return z;
}

fn releaseSqlZ(sql: []const u8, z: [:0]u8) void {
    if (sql.len < sql_stack_len) return;
    if (guard.isPoisoned() or guard.cancelPending()) return;
    palloc.allocator.free(z);
}

fn encodeArgs(
    comptime Registry: type,
    params: anytype,
    values: []c.Datum,
    type_oids: []c.Oid,
    nulls: []u8,
) Error!void {
    const info = @typeInfo(@TypeOf(params));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("pguana: SPI parameters must be a tuple");
    }
    inline for (info.@"struct".field_names, 0..) |fname, i| {
        try encodeArg(Registry, @field(params, fname), &values[i], &type_oids[i], &nulls[i]);
    }
}

fn encodeArg(
    comptime Registry: type,
    value: anytype,
    value_out: *c.Datum,
    oid_out: *c.Oid,
    null_out: *u8,
) Error!void {
    const T = @TypeOf(value);
    if (T == Param) {
        value_out.* = value.datum;
        oid_out.* = value.oid;
        null_out.* = if (value.isnull) 'n' else ' ';
        return;
    }
    if (comptime isStringLiteral(T)) {
        const s: []const u8 = value;
        const encoded = try types.encodeParam([]const u8, s);
        value_out.* = encoded[0];
        oid_out.* = types.oidFor([]const u8);
        null_out.* = if (encoded[1] != 0) 'n' else ' ';
        return;
    }
    const oid = try types.oidForWith(T, Registry);
    oid_out.* = oid;
    if (@typeInfo(T) == .optional) {
        if (value) |v| {
            value_out.* = try types.encodeDatumWith(@typeInfo(T).optional.child, v, oid, Registry);
            null_out.* = ' ';
        } else {
            value_out.* = 0;
            null_out.* = 'n';
        }
        return;
    }
    value_out.* = try types.encodeDatumWith(T, value, oid, Registry);
    null_out.* = ' ';
}

fn isStringLiteral(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    const p = info.pointer;
    if (p.size != .one) return false;
    if (@typeInfo(p.child) != .array) return false;
    return @typeInfo(p.child).array.child == u8;
}

fn execute(comptime Registry: type, sql: []const u8, params: anytype, read_only: bool) Error!c_int {
    const info = @typeInfo(@TypeOf(params));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("pguana: SPI parameters must be a tuple");
    }
    const n = info.@"struct".field_names.len;
    var values: [n]c.Datum = undefined;
    var type_oids: [n]c.Oid = undefined;
    var nulls: [n]u8 = undefined;
    try encodeArgs(Registry, params, values[0..], type_oids[0..], nulls[0..]);

    var sql_buf: [sql_stack_len]u8 = undefined;
    const sql_z = try sqlZ(sql, &sql_buf);
    defer releaseSqlZ(sql, sql_z);

    return guard.call(c.SPI_execute_with_args, .{
        sql_z.ptr,
        @intCast(n),
        if (n == 0) null else type_oids[0..].ptr,
        if (n == 0) null else values[0..].ptr,
        if (n == 0) null else nulls[0..].ptr,
        read_only,
        0,
    });
}

fn checkStatus(comptime what: []const u8, status: c_int) Error!void {
    if (status > 0) return;
    return spiStatusError(what, status);
}

fn spiStatusError(comptime what: []const u8, status: c_int) Error {
    const name = guard.call(c.SPI_result_code_string, .{status}) catch null;
    const reason: []const u8 = if (name == null) "unknown SPI error" else mem.span(name);
    var buf: [192]u8 = undefined;
    const message = mem.print(
        &buf,
        "{s} failed: {s} ({d})",
        .{ what, reason, status },
    ) catch what;
    return err.raise(.internal_error, message, .{});
}
