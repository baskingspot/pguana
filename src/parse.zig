//! Guarded raw SQL parsing through PostgreSQL's `pg_parse_query`.

const std = @import("std");

const c = @import("pguana_c");

const cstr = @import("cstr.zig");
const err = @import("err.zig");
const guard = @import("guard.zig");
const nodes = @import("nodes.zig");
const palloc = @import("palloc.zig");

/// A borrowed list of raw statements returned by `raw`.
pub const Statements = nodes.List(nodes.RawStmt);

/// Parse `sql` with PostgreSQL's raw parser.
///
/// The returned statements borrow the current memory context. A syntax error
/// returns `error.PgError` with the report in `pguana.currentError()`, but does
/// not poison the transaction; call `pguana.clearError()` to continue. Query
/// cancellation is never recovered: it leaves the transaction poisoned and
/// propagates to the boundary.
///
/// Recovery argument: `pg_parse_query` runs only the raw parser, before name
/// resolution, rewriting, planning, or execution, so its errors cannot change
/// transaction state and do not need a subtransaction.
pub fn raw(sql: []const u8) err.Error!Statements {
    if (std.mem.findScalar(u8, sql, 0) != null) {
        return err.raise(
            .invalid_parameter_value,
            "SQL must not contain a NUL byte",
            .{},
        );
    }
    var stack: [256]u8 = undefined;
    if (cstr.print(&stack, sql)) |z| {
        return parseZ(z);
    } else |_| {}
    const z = try palloc.allocator.dupeSentinel(u8, sql, 0);
    defer palloc.allocator.free(z);
    return parseZ(z);
}

fn parseZ(z: [:0]u8) err.Error!Statements {
    const parsed = try guard.callRecoverable(c.pg_parse_query, .{z.ptr});
    if (parsed == null) return Statements.init(null);
    return Statements.init(@ptrCast(parsed));
}
