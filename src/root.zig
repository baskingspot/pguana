//! pguana: a toolkit for writing PostgreSQL extensions in Zig.
//!
//! `pguana.extension` declares the SQL surface: functions, generated schema,
//! and the C symbols PostgreSQL loads. `pguana.raw` is the translated
//! PostgreSQL header surface; `pguana.guard.call` runs a fallible C call with
//! an exception frame so errors unwind as Zig errors.

const ext = @import("ext.zig");
const tests_mod = @import("tests.zig");
const types = @import("types.zig");

/// The translated PostgreSQL 18 headers, built into the extension.
pub const raw = @import("pguana_raw");
/// `PG_VERSION_NUM` of the headers this extension was built against.
pub const pg_version = raw.PG_VERSION_NUM;

pub const err = @import("err.zig");
pub const Error = err.Error;
pub const arg = ext.arg;
pub const default = ext.default;
pub const extension = ext.extension;
pub const function = ext.function;
pub const Parallel = ext.Parallel;
pub const sql = ext.sql;
pub const sqlDefault = ext.sqlDefault;
pub const Strict = ext.Strict;
pub const Volatility = ext.Volatility;
pub const guard = @import("guard.zig");
pub const mem = @import("mem.zig");
pub const allocator = mem.allocator;
pub const contextAllocator = mem.contextAllocator;
pub const currentContext = mem.currentContext;
pub const MemoryContext = mem.MemoryContext;
pub const panic = @import("panic.zig").panic;
pub const spi = @import("spi.zig");
pub const case = tests_mod.testCase;
pub const tests = tests_mod.tests;
pub const Bytea = types.Bytea;
pub const FnCall = types.FnCall;
pub const SetOf = types.SetOf;
pub const sqlType = types.sqlType;
pub const Table = types.Table;
pub const Text = types.Text;

test {
    _ = ext;
    _ = types;
    _ = err;
    _ = @import("sqlgen.zig");
}
