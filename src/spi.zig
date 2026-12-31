//! SPI: guarded connect/finish, typed parameter binding, and row reading.
//! Every PostgreSQL call goes through the guard, so an error unwinds through
//! ordinary Zig `try` and the caller's defers run.

const std = @import("std");
const Allocator = std.mem.Allocator;

const raw = @import("pguana_raw");

const err = @import("err.zig");
const guard = @import("guard.zig");
const mem = @import("mem.zig");
const types = @import("types.zig");

pub const Error = err.Error;

pub const Conn = struct {
    finished: bool,

    pub fn finish(self: *Conn) void {
        if (self.finished) return;
        self.finished = true;
        // ziglint-ignore: Z026 -- cleanup drops SPI_finish errors; the caller error wins
        _ = guard.call(raw.SPI_finish, .{}) catch {};
    }

    /// Execute a statement that returns no rows (DML, DDL, utility).
    pub fn exec(self: *Conn, sql: []const u8, params: anytype) Error!u64 {
        _ = self;
        const status = try execute(sql, params, false);
        if (status <= 0) return err.raise(.internal_error, "SPI execution failed", .{});
        return raw.SPI_processed;
    }

    /// Execute a read-only query and return a cursor over the result.
    pub fn query(self: *Conn, sql: []const u8, params: anytype) Error!Rows {
        _ = self;
        const status = try execute(sql, params, true);
        if (status <= 0) return err.raise(.internal_error, "SPI query failed", .{});
        return .{
            .table = if (raw.SPI_tuptable == null) null else @ptrCast(raw.SPI_tuptable),
            .count = @intCast(raw.SPI_processed),
            .index = 0,
        };
    }

    /// Run a query and copy its rows into a slice of `T`, matching struct
    /// fields to result columns by name.
    pub fn queryAs(self: *Conn, comptime T: type, sql: []const u8, params: anytype) Error![]T {
        var rows = try self.query(sql, params);
        const alloc = mem.allocator();
        var list: std.ArrayList(T) = .empty;
        while (rows.next()) {
            const row = rows.row();
            var item: T = undefined;
            const info = @typeInfo(T).@"struct";
            inline for (info.field_names, info.field_types) |fname, ftype| {
                const value = try row.getByName(ftype, fname);
                @field(item, fname) = try copyValue(ftype, value, alloc);
            }
            list.append(alloc, item) catch |e| return err.record(e);
        }
        return list.toOwnedSlice(alloc) catch |e| return err.record(e);
    }
};

fn copyValue(comptime T: type, value: T, alloc: Allocator) Error!T {
    if (T == []const u8) return alloc.dupe(u8, value) catch |e| return err.record(e);
    const info = @typeInfo(T);
    if (info == .optional) {
        if (value) |v| {
            const copied = try copyValue(info.optional.child, v, alloc);
            return copied;
        }
        return null;
    }
    return value;
}

fn execute(sql: []const u8, params: anytype, read_only: bool) Error!c_int {
    const P = @TypeOf(params);
    const info = @typeInfo(P);
    if (info != .@"struct") @compileError("pguana: SPI parameters must be a tuple");
    const n = info.@"struct".field_names.len;

    var values: [n]raw.Datum = undefined;
    var type_oids: [n]raw.Oid = undefined;
    var nulls: [n]u8 = undefined;
    inline for (info.@"struct".field_names, 0..) |fname, i| {
        const value = @field(params, fname);
        const T = @TypeOf(value);
        const encoded = try types.encodeParam(T, value);
        values[i] = encoded[0];
        nulls[i] = encoded[1];
        type_oids[i] = types.oidFor(T);
    }

    const alloc = mem.allocator();
    const sql_z = alloc.dupeSentinel(u8, sql, 0) catch |e| return err.record(e);

    return guard.call(raw.SPI_execute_with_args, .{
        sql_z.ptr,
        @intCast(n),
        if (n == 0) null else &type_oids,
        if (n == 0) null else &values,
        if (n == 0) null else &nulls,
        read_only,
        0,
    });
}

pub fn connect() Error!Conn {
    const status = try guard.call(raw.SPI_connect, .{});
    if (status != raw.SPI_OK_CONNECT) {
        return err.raise(.internal_error, "SPI_connect failed", .{});
    }
    return .{ .finished = false };
}

pub const Rows = struct {
    table: ?*raw.SPITupleTable,
    count: usize,
    index: usize,

    pub fn next(self: *Rows) bool {
        if (self.index >= self.count) return false;
        self.index += 1;
        return true;
    }

    pub fn row(self: *Rows) Row {
        return .{
            .table = self.table,
            .index = self.index - 1,
        };
    }
};

pub const Row = struct {
    table: ?*raw.SPITupleTable,
    index: usize,

    pub fn get(self: Row, comptime T: type, col: usize) Error!T {
        const tuple = self.table.?.vals[self.index];
        const desc = self.table.?.tupdesc;
        var isnull = false;
        const datum = try guard.call(raw.SPI_getbinval, .{
            tuple,
            desc,
            @intCast(col + 1),
            &isnull,
        });
        const value = try decodeColumn(T, datum, isnull);
        return value;
    }

    pub fn getByName(self: Row, comptime T: type, name: []const u8) Error!T {
        const desc = self.table.?.tupdesc;
        const natts: usize = @intCast(desc[0].natts);
        var i: usize = 0;
        while (i < natts) : (i += 1) {
            const fname = try guard.call(raw.SPI_fname, .{ desc, @intCast(i + 1) });
            if (fname == null) continue;
            if (std.mem.eql(u8, std.mem.span(fname), name)) {
                return self.get(T, i);
            }
        }
        var buf: [128]u8 = undefined;
        const message = std.mem.print(
            &buf,
            "no column named {s}",
            .{name},
        ) catch "no such column";
        return err.raise(.undefined_object, message, .{});
    }
};

fn decodeColumn(comptime T: type, datum: raw.Datum, isnull: bool) Error!T {
    const info = @typeInfo(T);
    if (info == .optional) {
        if (isnull) return null;
        return decodeColumn(info.optional.child, datum, false);
    }
    if (isnull) {
        return err.raise(.invalid_parameter_value, "column is NULL", .{});
    }
    return types.decodeDatum(T, datum);
}
