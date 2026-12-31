//! SPI: guarded connect/finish, typed parameter binding, prepared plans, and
//! row reading. Every PostgreSQL call goes through the guard, so an error
//! unwinds through ordinary Zig `try` and the caller's defers run.

const std = @import("std");
const Allocator = std.mem.Allocator;

const raw = @import("pguana_raw");

const err = @import("err.zig");
const guard = @import("guard.zig");
const mem = @import("mem.zig");
const shim = @import("shim.zig");
const types = @import("types.zig");

pub const Error = err.Error;

/// A PostgreSQL type for an explicitly tagged `param`. Use it when the Zig
/// value's inferred type is not the type the statement needs, or for a NULL
/// whose type cannot be inferred from a bare `null`.
pub const ParamKind = enum {
    bool,
    int2,
    int4,
    int8,
    float4,
    float8,
    text,
    bytea,
    oid,
};

/// An explicitly typed bind parameter built by `pguana.param`.
pub const Param = struct {
    datum: raw.Datum,
    isnull: bool,
    oid: raw.Oid,
};

/// Bind a value with an explicit PostgreSQL type. Overrides the type
/// inference that otherwise runs from the Zig type:
///
/// ```zig
/// var rows = try conn.query("SELECT $1::bigint", .{pguana.param(.int8, 42)});
/// var none = try conn.query("SELECT $1::text IS NULL", .{pguana.param(.text, null)});
/// ```
///
/// `null` and `?T` with a null payload bind a NULL of the named type.
pub fn param(comptime kind: ParamKind, value: anytype) Param {
    const oid = oidForKind(kind);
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
            break :blk .{ .datum = raw.BoolGetDatum(value), .isnull = false, .oid = oid };
        },
        .int2 => intParam(i16, oid, value),
        .int4 => intParam(i32, oid, value),
        .int8 => intParam(i64, oid, value),
        .float4 => floatParam(f32, oid, value),
        .float8 => floatParam(f64, oid, value),
        .text => bytesParam(.text, oid, value),
        .bytea => bytesParam(.bytea, oid, value),
        .oid => intParam(u32, oid, value),
    };
}

fn intParam(comptime T: type, oid: raw.Oid, value: anytype) Param {
    switch (@typeInfo(@TypeOf(value))) {
        .int, .comptime_int => {},
        else => @compileError("pguana: an integer param expects an integer value"),
    }
    const v: T = @intCast(value);
    const datum: raw.Datum = switch (T) {
        i16 => raw.Int16GetDatum(v),
        i32 => raw.Int32GetDatum(v),
        i64 => raw.Int64GetDatum(v),
        u32 => raw.ObjectIdGetDatum(v),
        else => unreachable,
    };
    return .{ .datum = datum, .isnull = false, .oid = oid };
}

fn floatParam(comptime T: type, oid: raw.Oid, value: anytype) Param {
    const v: T = switch (@typeInfo(@TypeOf(value))) {
        .float, .comptime_float => @floatCast(value),
        .int, .comptime_int => @floatFromInt(value),
        else => @compileError("pguana: a float param expects a number"),
    };
    const datum = if (T == f32) raw.Float4GetDatum(v) else raw.Float8GetDatum(v);
    return .{ .datum = datum, .isnull = false, .oid = oid };
}

fn bytesParam(comptime kind: ParamKind, oid: raw.Oid, value: anytype) Param {
    const bytes = coerceBytes(value);
    const ptr: [*]const u8 = if (bytes.len == 0) "" else bytes.ptr;
    const len: c_int = @intCast(bytes.len);
    const datum = switch (kind) {
        .text => shim.pguana_make_text(ptr, len),
        .bytea => shim.pguana_make_bytea(ptr, len),
        else => unreachable,
    };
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

fn oidForKind(kind: ParamKind) raw.Oid {
    return @intCast(switch (kind) {
        .bool => raw.BOOLOID,
        .int2 => raw.INT2OID,
        .int4 => raw.INT4OID,
        .int8 => raw.INT8OID,
        .float4 => raw.FLOAT4OID,
        .float8 => raw.FLOAT8OID,
        .text => raw.TEXTOID,
        .bytea => raw.BYTEAOID,
        .oid => raw.OIDOID,
    });
}

pub const Conn = struct {
    finished: bool,
    caller_context: raw.MemoryContext,

    pub fn finish(self: *Conn) void {
        if (self.finished) return;
        self.finished = true;
        // ziglint-ignore: Z026 -- cleanup drops SPI_finish errors; the caller error wins
        _ = guard.call(raw.SPI_finish, .{}) catch {};
    }

    /// Execute a read-write statement that returns no rows (DML, DDL,
    /// utility) and return the number of rows affected.
    pub fn exec(self: *Conn, sql: []const u8, params: anytype) Error!u64 {
        _ = self;
        const status = try execute(sql, params, false);
        try checkStatus("SPI exec", status);
        return raw.SPI_processed;
    }

    /// Execute a read-write statement and return a cursor over its result
    /// rows. Use this for `INSERT ... RETURNING` and locking selects.
    pub fn execRows(self: *Conn, sql: []const u8, params: anytype) Error!Rows {
        const status = try execute(sql, params, false);
        return makeRows("SPI execRows", status, self.caller_context);
    }

    /// Execute a read-only query and return a cursor over the result.
    pub fn query(self: *Conn, sql: []const u8, params: anytype) Error!Rows {
        const status = try execute(sql, params, true);
        return makeRows("SPI query", status, self.caller_context);
    }

    /// Run a read-only query and return the first column of its first row,
    /// copied into the memory context that was current before `connect`.
    /// Returns null when the query returns no rows; a NULL column raises
    /// unless `T` is optional.
    pub fn queryOne(self: *Conn, comptime T: type, sql: []const u8, params: anytype) Error!One(T) {
        var rows = try self.query(sql, params);
        return firstValue(T, &rows);
    }

    /// Run a read-write query and return the first column of its first row,
    /// copied into the memory context that was current before `connect`.
    /// Use this instead of `queryOne` when the query must see rows written
    /// earlier in the same backend call.
    pub fn execRowsOne(
        self: *Conn,
        comptime T: type,
        sql: []const u8,
        params: anytype,
    ) Error!One(T) {
        var rows = try self.execRows(sql, params);
        return firstValue(T, &rows);
    }

    /// Run a read-only query and copy its rows into a slice of `T`, matching
    /// struct fields to result columns by name. The rows live in the memory
    /// context that was current before `connect`.
    pub fn queryAs(self: *Conn, comptime T: type, sql: []const u8, params: anytype) Error![]T {
        var rows = try self.query(sql, params);
        return collectRows(T, &rows, mem.contextAllocator(self.caller_context));
    }

    /// Run a read-write query and copy its rows into a slice of `T`, matching
    /// struct fields to result columns by name. Use this instead of `queryAs`
    /// when the query must see rows written earlier in the same backend call.
    pub fn execRowsAs(self: *Conn, comptime T: type, sql: []const u8, params: anytype) Error![]T {
        var rows = try self.execRows(sql, params);
        return collectRows(T, &rows, mem.contextAllocator(self.caller_context));
    }

    /// Open a read-only cursor over a query. Fetch rows in batches with
    /// `Cursor.fetch`, and release the portal with `Cursor.close` or by
    /// finishing the connection.
    pub fn openCursor(self: *Conn, sql: []const u8, params: anytype) Error!Cursor {
        const info = @typeInfo(@TypeOf(params));
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("pguana: SPI parameters must be a tuple");
        }
        const n = info.@"struct".field_names.len;
        var values: [n]raw.Datum = undefined;
        var type_oids: [n]raw.Oid = undefined;
        var nulls: [n]u8 = undefined;
        try encodeArgs(params, values[0..], type_oids[0..], nulls[0..]);
        const gpa = mem.allocator;
        const sql_z = try gpa.dupeSentinel(u8, sql, 0);
        const portal = try guard.call(raw.SPI_cursor_open_with_args, .{
            null,
            sql_z.ptr,
            @intCast(n),
            if (n == 0) null else type_oids[0..].ptr,
            if (n == 0) null else values[0..].ptr,
            if (n == 0) null else nulls[0..].ptr,
            true,
            0,
        });
        if (portal == null) return spiStatusError("SPI_cursor_open_with_args", raw.SPI_result);
        return .{
            .portal = portal,
            .closed = false,
            .caller_context = self.caller_context,
        };
    }

    /// Prepare a reusable plan. `arg_types` is a tuple of Zig types or
    /// `ParamKind` values, for example `.{ []const u8, i64 }` or `.{ .text }`.
    /// The plan lives in the SPI connection and is freed by `finish` or by
    /// `Stmt.free`.
    pub fn prepare(self: *Conn, sql: []const u8, comptime arg_types: anytype) Error!Stmt {
        const info = @typeInfo(@TypeOf(arg_types));
        if (info != .@"struct" or !info.@"struct".is_tuple) {
            @compileError("pguana: prepare argument types must be a tuple");
        }
        const n = info.@"struct".field_names.len;
        var oids: [n]raw.Oid = undefined;
        inline for (info.@"struct".field_names, 0..) |fname, i| {
            const item = @field(arg_types, fname);
            if (@TypeOf(item) == type) {
                oids[i] = types.oidFor(item);
            } else if (@TypeOf(item) == ParamKind) {
                oids[i] = oidForKind(item);
            } else {
                @compileError(
                    "pguana: prepare argument types must be Zig types " ++
                        "or pguana.spi.ParamKind values",
                );
            }
        }
        const gpa = mem.allocator;
        const sql_z = try gpa.dupeSentinel(u8, sql, 0);
        const plan = try guard.call(raw.SPI_prepare, .{
            sql_z.ptr,
            @intCast(n),
            if (n == 0) null else oids[0..].ptr,
        });
        if (plan == null) return spiStatusError("SPI_prepare", raw.SPI_result);
        return .{
            .plan = plan,
            .freed = false,
            .nargs = n,
            .caller_context = self.caller_context,
        };
    }
};

/// A cursor over a query result opened with `Conn.openCursor`.
pub const Cursor = struct {
    portal: raw.Portal,
    closed: bool,
    caller_context: raw.MemoryContext,

    /// Fetch up to `count` rows forward. A `count` of 0 fetches all remaining
    /// rows. The rows live until the next fetch or until the cursor closes.
    pub fn fetch(self: *Cursor, count: usize) Error!Rows {
        try guard.call(raw.SPI_cursor_fetch, .{ self.portal, true, @intCast(count) });
        return .{
            .table = if (raw.SPI_tuptable == null) null else @ptrCast(raw.SPI_tuptable),
            .count = @intCast(raw.SPI_processed),
            .index = 0,
            .caller_context = self.caller_context,
        };
    }

    pub fn close(self: *Cursor) void {
        if (self.closed) return;
        self.closed = true;
        // ziglint-ignore: Z026 -- cleanup drops SPI_cursor_close errors
        _ = guard.call(raw.SPI_cursor_close, .{self.portal}) catch {};
    }
};

/// A prepared SPI plan. Execute it with `query`, `queryAs`, or `exec`; free
/// it with `free`, or let the owning connection's `finish` drop it.
pub const Stmt = struct {
    plan: raw.SPIPlanPtr,
    freed: bool,
    nargs: usize,
    caller_context: raw.MemoryContext,

    pub fn free(self: *Stmt) void {
        if (self.freed) return;
        self.freed = true;
        if (self.plan == null) return;
        // ziglint-ignore: Z026 -- cleanup drops SPI_freeplan status
        _ = guard.call(raw.SPI_freeplan, .{self.plan}) catch {};
    }

    /// Execute the plan read-write and return the number of rows affected.
    pub fn exec(self: *Stmt, params: anytype) Error!u64 {
        const status = try self.run(params, false);
        try checkStatus("SPI statement exec", status);
        return raw.SPI_processed;
    }

    /// Execute the plan read-write and return a cursor over its result rows.
    pub fn query(self: *Stmt, params: anytype) Error!Rows {
        const status = try self.run(params, false);
        return makeRows("SPI statement query", status, self.caller_context);
    }

    /// Execute the plan read-write and return the first column of its first
    /// row, copied into the memory context that was current before `connect`.
    /// Returns null when the plan returns no rows; a NULL column raises unless
    /// `T` is optional.
    pub fn queryOne(self: *Stmt, comptime T: type, params: anytype) Error!One(T) {
        var rows = try self.query(params);
        return firstValue(T, &rows);
    }

    /// Execute the plan read-write and collect the rows into a slice of `T`,
    /// matching struct fields to columns by name.
    pub fn queryAs(self: *Stmt, comptime T: type, params: anytype) Error![]T {
        var rows = try self.query(params);
        return collectRows(T, &rows, mem.contextAllocator(self.caller_context));
    }

    fn run(self: *Stmt, params: anytype, read_only: bool) Error!c_int {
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
        var values: [n]raw.Datum = undefined;
        var type_oids: [n]raw.Oid = undefined;
        var nulls: [n]u8 = undefined;
        try encodeArgs(params, values[0..], type_oids[0..], nulls[0..]);
        if (n > 0) {
            inline for (0..n) |i| {
                const expected = try guard.call(raw.SPI_getargtypeid, .{ self.plan, @intCast(i) });
                if (expected != type_oids[i]) {
                    return err.raiseFmt(
                        .datatype_mismatch,
                        "prepared statement parameter {d} has type OID {d}, got OID {d}",
                        .{ i + 1, expected, type_oids[i] },
                    );
                }
            }
        }
        return guard.call(raw.SPI_execute_plan, .{
            self.plan,
            if (n == 0) null else values[0..].ptr,
            if (n == 0) null else nulls[0..].ptr,
            read_only,
            0,
        });
    }
};

fn One(comptime T: type) type {
    return if (@typeInfo(T) == .optional) T else ?T;
}

fn firstValue(comptime T: type, rows: *Rows) Error!One(T) {
    if (!rows.next()) return null;
    const value = try rows.row().get(T, 0);
    return value;
}

pub fn connect() Error!Conn {
    const saved_context = raw.CurrentMemoryContext;
    const status = try guard.call(raw.SPI_connect, .{});
    if (status != raw.SPI_OK_CONNECT) return spiStatusError("SPI_connect", status);
    return .{ .finished = false, .caller_context = saved_context };
}

pub const Rows = struct {
    table: ?*raw.SPITupleTable,
    count: usize,
    index: usize,
    caller_context: raw.MemoryContext,

    pub fn next(self: *Rows) bool {
        if (self.index >= self.count) return false;
        self.index += 1;
        return true;
    }

    pub fn row(self: *Rows) Row {
        return .{
            .table = self.table,
            .index = self.index - 1,
            .caller_context = self.caller_context,
        };
    }
};

pub const Row = struct {
    table: ?*raw.SPITupleTable,
    index: usize,
    caller_context: raw.MemoryContext,

    /// Copy a 0-based column. Scalar values are returned by value; text,
    /// bytea, arrays, and `Text`/`Bytea` values are copied into the memory
    /// context that was current before `connect`, so they outlive the
    /// connection. A NULL column raises unless `T` is optional.
    pub fn get(self: Row, comptime T: type, col: usize) Error!T {
        const borrowed = try self.borrow(T, col);
        const gpa = mem.contextAllocator(self.caller_context);
        return copyInto(T, borrowed, self.caller_context, gpa);
    }

    /// Copy a column by name into the memory context that was current before
    /// `connect`.
    pub fn getByName(self: Row, comptime T: type, name: []const u8) Error!T {
        return self.get(T, try self.findColumn(name));
    }

    /// Read a 0-based column without copying. A slice points into SPI memory
    /// and is valid only until the next SPI execution on the connection or
    /// `finish`; copy it with `get` to keep it longer.
    pub fn borrow(self: Row, comptime T: type, col: usize) Error!T {
        const table = self.table orelse {
            return err.raise(.internal_error, "row has no SPI result table", .{});
        };
        const tuple = table.vals[self.index];
        const desc = table.tupdesc;
        var isnull = false;
        const datum = try guard.call(raw.SPI_getbinval, .{
            tuple,
            desc,
            @intCast(col + 1),
            &isnull,
        });
        return decodeColumn(T, datum, isnull);
    }

    /// Borrow a column by name; same lifetime as `borrow`.
    pub fn borrowByName(self: Row, comptime T: type, name: []const u8) Error!T {
        return self.borrow(T, try self.findColumn(name));
    }

    fn findColumn(self: Row, name: []const u8) Error!usize {
        const table = self.table orelse {
            return err.raise(.internal_error, "row has no SPI result table", .{});
        };
        const desc = table.tupdesc;
        const natts: usize = @intCast(desc[0].natts);
        var i: usize = 0;
        while (i < natts) : (i += 1) {
            const fname = try guard.call(raw.SPI_fname, .{ desc, @intCast(i + 1) });
            if (fname == null) continue;
            if (std.mem.eql(u8, std.mem.span(fname), name)) return i;
        }
        var buf: [128]u8 = undefined;
        const message = std.mem.print(&buf, "no column named {s}", .{name}) catch "no such column";
        return err.raise(.undefined_column, message, .{});
    }
};

fn copyInto(
    comptime T: type,
    value: T,
    context: raw.MemoryContext,
    gpa: Allocator,
) Error!T {
    if (T == []const u8) {
        const copied = try gpa.dupe(u8, value);
        return copied;
    }
    if (T == types.Text) {
        return .{ .datum = try copyBytes(value.bytes(), context, true) };
    }
    if (T == types.Bytea) {
        return .{ .datum = try copyBytes(value.bytes(), context, false) };
    }
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| {
            const copied = try copyInto(info.optional.child, v, context, gpa);
            return copied;
        }
        return null;
    }
    if (info == .pointer and info.pointer.size == .slice) {
        const Child = info.pointer.child;
        const out = try gpa.alloc(Child, value.len);
        for (value, 0..) |item, i| {
            out[i] = try copyInto(Child, item, context, gpa);
        }
        return out;
    }
    return value;
}

fn copyBytes(
    bytes: []const u8,
    context: raw.MemoryContext,
    comptime is_text: bool,
) Error!raw.Datum {
    const ptr: [*]const u8 = if (bytes.len == 0) "" else bytes.ptr;
    const len: c_int = @intCast(bytes.len);
    const prev = mem.switchTo(context);
    defer _ = mem.switchTo(prev);
    const datum = if (is_text)
        try guard.call(shim.pguana_make_text, .{ ptr, len })
    else
        try guard.call(shim.pguana_make_bytea, .{ ptr, len });
    return datum;
}

fn decodeColumn(comptime T: type, datum: raw.Datum, isnull: bool) Error!T {
    const info = @typeInfo(T);
    if (info == .optional) {
        if (isnull) return null;
        const value = try decodeColumn(info.optional.child, datum, false);
        return value;
    }
    if (isnull) {
        return err.raise(.null_value_not_allowed, "column is NULL", .{});
    }
    return types.decodeDatum(T, datum);
}

fn makeRows(
    comptime what: []const u8,
    status: c_int,
    caller_context: raw.MemoryContext,
) Error!Rows {
    try checkStatus(what, status);
    return .{
        .table = if (raw.SPI_tuptable == null) null else @ptrCast(raw.SPI_tuptable),
        .count = @intCast(raw.SPI_processed),
        .index = 0,
        .caller_context = caller_context,
    };
}

fn collectRows(comptime T: type, rows: *Rows, gpa: Allocator) Error![]T {
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("pguana: queryAs expects a struct row type");
    var list: std.ArrayList(T) = .empty;
    while (rows.next()) {
        const row = rows.row();
        var item: T = undefined;
        inline for (info.@"struct".field_names, info.@"struct".field_types) |fname, ftype| {
            @field(item, fname) = try row.getByName(ftype, fname);
        }
        try list.append(gpa, item);
    }
    const owned = try list.toOwnedSlice(gpa);
    return owned;
}

fn encodeArgs(
    params: anytype,
    values: []raw.Datum,
    type_oids: []raw.Oid,
    nulls: []u8,
) Error!void {
    const info = @typeInfo(@TypeOf(params));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("pguana: SPI parameters must be a tuple");
    }
    inline for (info.@"struct".field_names, 0..) |fname, i| {
        try encodeArg(@field(params, fname), &values[i], &type_oids[i], &nulls[i]);
    }
}

fn encodeArg(value: anytype, value_out: *raw.Datum, oid_out: *raw.Oid, null_out: *u8) Error!void {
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
    const encoded = try types.encodeParam(T, value);
    value_out.* = encoded[0];
    oid_out.* = types.oidFor(T);
    null_out.* = if (encoded[1] != 0) 'n' else ' ';
}

fn isStringLiteral(comptime T: type) bool {
    const info = @typeInfo(T);
    if (info != .pointer) return false;
    const p = info.pointer;
    if (p.size != .one) return false;
    if (@typeInfo(p.child) != .array) return false;
    return @typeInfo(p.child).array.child == u8;
}

fn execute(sql: []const u8, params: anytype, read_only: bool) Error!c_int {
    const info = @typeInfo(@TypeOf(params));
    if (info != .@"struct" or !info.@"struct".is_tuple) {
        @compileError("pguana: SPI parameters must be a tuple");
    }
    const n = info.@"struct".field_names.len;
    var values: [n]raw.Datum = undefined;
    var type_oids: [n]raw.Oid = undefined;
    var nulls: [n]u8 = undefined;
    try encodeArgs(params, values[0..], type_oids[0..], nulls[0..]);

    const gpa = mem.allocator;
    const sql_z = try gpa.dupeSentinel(u8, sql, 0);

    return guard.call(raw.SPI_execute_with_args, .{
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
    const name = guard.call(raw.SPI_result_code_string, .{status}) catch null;
    const reason: []const u8 = if (name == null) "unknown SPI error" else std.mem.span(name);
    var buf: [192]u8 = undefined;
    const message = std.mem.print(
        &buf,
        "{s} failed: {s} ({d})",
        .{ what, reason, status },
    ) catch what;
    return err.raise(.internal_error, message, .{});
}
