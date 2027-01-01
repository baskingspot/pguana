//! Write PostgreSQL extensions in Zig.
//!
//! `pguana.extension` declares the SQL surface: functions, types, raw SQL
//! blocks, and the C symbols PostgreSQL loads. `pguana.c` is the translated
//! PostgreSQL header surface; `pguana.guard.call` runs a fallible C call with
//! an exception frame so errors unwind as Zig errors.

const custom = @import("custom.zig");
const ext = @import("ext.zig");
const tests_mod = @import("tests.zig");
const types = @import("types.zig");

/// The translated PostgreSQL 18 or 19 headers, built into the extension.
pub const c = @import("pguana_c");
/// `PG_VERSION_NUM` of the headers this extension was built against.
pub const pg_version = c.PG_VERSION_NUM;

// Extension declaration.
pub const arg = ext.arg;
pub const default = ext.default;
pub const extension = ext.extension;
pub const function = ext.function;
pub const Parallel = ext.Parallel;
pub const sql = ext.sql;
pub const sqlDefault = ext.sqlDefault;
pub const symbol = ext.symbol;
pub const hookFn = @import("hook.zig").hookFn;
pub const hooks = @import("hook.zig");
pub const print = @import("cstr.zig").print;
pub const Security = ext.Security;
pub const Strict = ext.Strict;
pub const Volatility = ext.Volatility;

// Custom types.
pub const alias = custom.alias;
pub const base = custom.base;
pub const composite = custom.composite;
pub const enumType = custom.enumType;

// Value types.
pub const AnyArray = types.AnyArray;
pub const AnyElement = types.AnyElement;
pub const Array = types.Array;
pub const Bytea = types.Bytea;
pub const Char = types.Char;
pub const Date = types.Date;
pub const FnCall = types.FnCall;
pub const Interval = types.Interval;
pub const Json = types.Json;
pub const Jsonb = types.Jsonb;
pub const Lsn = types.Lsn;
pub const Name = types.Name;
pub const Numeric = types.Numeric;
pub const Oid = types.Oid;
pub const TypeOid = types.TypeOid;
pub const SetOf = types.SetOf;
pub const Table = types.Table;
pub const Text = types.Text;
pub const Time = types.Time;
pub const TimeTz = types.TimeTz;
pub const Timestamp = types.Timestamp;
pub const TimestampTz = types.TimestampTz;
pub const Uuid = types.Uuid;
pub const Xid = types.Xid;
pub const sqlType = types.sqlType;

// Runtime.
pub const bgworker = @import("bgworker.zig");
pub const guc = @import("guc.zig");
pub const err = @import("err.zig");
pub const Error = err.Error;
pub const guard = @import("guard.zig");
pub const log = @import("log.zig");
pub const palloc = @import("palloc.zig");
pub const allocator = palloc.allocator;
pub const MemoryContext = palloc.MemoryContext;
pub const panic = @import("panic.zig").panic;
pub const role = @import("role.zig");
pub const txn = @import("txn.zig");

pub const logical = @import("logical.zig");
pub const wal = @import("wal.zig");

// Raw parser nodes and lists.
pub const nodes = @import("nodes.zig");
pub const parse = @import("parse.zig");
pub const List = nodes.List;
pub const NodeTag = nodes.NodeTag;
pub const catalog = @import("catalog.zig");
pub const Relation = catalog.Relation;
pub const LockMode = catalog.LockMode;
pub const Scan = catalog.Scan;
pub const Tuple = catalog.Tuple;
pub const SysCache = catalog.SysCache;
pub const SysCacheTuple = catalog.SysCacheTuple;

// SPI.
pub const spi = @import("spi.zig");
pub const param = spi.param;
pub const Param = spi.Param;
pub const ParamKind = spi.ParamKind;

// Triggers.
pub const Trigger = @import("trigger.zig").Trigger;
pub const TriggerResult = @import("trigger.zig").TriggerResult;
pub const TriggerTuple = @import("trigger.zig").TriggerTuple;

// Tests.
pub const case = tests_mod.testCase;
pub const tests = tests_mod.tests;
pub const benchmark = tests_mod.benchmark;
pub const Bench = tests_mod.Bench;

test {
    _ = ext;
    _ = types;
    _ = custom;
    _ = err;
    _ = @import("cstr.zig");
    _ = @import("sqlgen.zig");
    _ = @import("wal.zig");
    _ = @import("logical.zig");
    _ = @import("guc.zig");
    _ = @import("nodes.zig");
    _ = @import("parse.zig");
    _ = @import("role.zig");
    _ = @import("oid.zig");
    _ = @import("catalog.zig");
}
