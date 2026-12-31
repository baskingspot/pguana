# pguana: API design

Status: proposal for Matt, 2026-12-30, approved; the proof of concept
implements the core of it (see the proof-of-concept notes at the end). Section
titles describe the target shape.

Targets: Zig 0.17, PostgreSQL 18 and newer. No legacy versions, no Windows.

## The bet

A Postgres extension is mostly calling Postgres C APIs through a thin boundary.
Zig calls those APIs directly: the same headers the compiler sees define the
bindings, structs line up without an FFI layer, and comptime replaces the
proc-macro layer that pgrx needs to generate SQL from Rust declarations. The
ergonomic goal is pgrx's: the function you write is the SQL function you get,
schema is generated, and tests run inside a real backend. The aim is to do that
with less machinery and fewer cliffs.

## Surface at a glance

Build and extension declaration:

- `pguana.build.extension(b, options)` in `build.zig`
- `pguana.extension(.{ .functions, .types, .sql, .init })`
- `pguana.function(impl, options)`, `pguana.arg(name, options)`, `pguana.default(value)`, `pguana.sqlDefault(expr)`
- `pguana.sql(text, options)` (use `@embedFile` for files)
- `pguana.enumType(T, options)`, `pguana.composite(T, options)`, `pguana.base(T, options)`, `pguana.alias(T, options)`
- `pguana.tests(.{ .cases, .setup, .setup_sql, .postgresql_conf })`, `pguana.case(name, func, options)`
- `pguana.FnCall` (wraps the raw `FunctionCallInfo`: `.raw`, `.collation()`, `.fnExtra(*T)`)

Types in signatures:

- `bool`, `i16`, `i32`, `i64`, `f32`, `f64`; `pguana.Char`, `pguana.Oid`, `pguana.Name`
- text and bytes: `[]const u8`, `pguana.Text`, `pguana.Bytea`
- `pguana.Date`, `Time`, `TimeTz`, `Timestamp`, `TimestampTz`, `Interval`, `Numeric`, `Uuid`, `Json`, `Jsonb`
- arrays: `[]const T`, `[]const ?T`, `pguana.Array(T)`
- polymorphic: `pguana.AnyElement`, `pguana.AnyArray`
- returns: `void`, `T`, `?T`, `!T`, `!?T`, `pguana.SetOf(T)`, `pguana.Table(Row)`

Runtime:

- `pguana.allocator`, `pguana.currentContext()`, `pguana.contextAllocator(ctx)`, `pguana.MemoryContext`
- `pguana.spi.connect()`, `pguana.spi.Error`, `pguana.param(code, value)`; a connection has `query`, `queryAs`, `exec`, `prepare`, `finish`; rows have `next`, `row`; a row has `get`, `getByName`, `borrow`, `borrowByName`
- `pguana.err.raise()`, `pguana.err.raiseFmt()`, `pguana.err.current()`, `pguana.err.clear()`, `pguana.Error` (SQLSTATE codes are `pg.sqlstate.SqlState`)
- `pguana.txn.subtransaction(fn)`
- `pguana.guard.call(f, args)`, `pguana.raw`, `pguana.pg_version` (comptime integer, `PG_VERSION_NUM`)
- `pguana.Text.bytes()`, `pguana.Bytea.bytes()`, `pguana.encoding.isUtf8()` (true when the database encoding is UTF8)
- `pguana.SetOf(T).fromSlice/iterate`, `pguana.Table(Row).fromSlice/iterate`
- `pguana.panic`

## What an extension is

A normal Zig package. One comptime manifest (`pub const extension`) is the SQL
surface. One `pguana.build.extension` call in `build.zig` compiles the shared
library, generates the control file and the SQL script, and wires the dev
steps. The tool is the pinned dependency: the build module and the runner come
from the same `pguana` revision in `build.zig.zon`, so there is no second
binary to install or keep in step.

```
hello/
  build.zig
  build.zig.zon
  src/root.zig
  tests/regress/sql/hello.sql
  tests/regress/expected/hello.out
```

### build.zig

```zig
const std = @import("std");
const pguana = @import("pguana");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    try pguana.build.extension(b, .{
        .name = "hello",
        .version = "0.1.0",
        .comment = "A friendly greeting from Zig.",
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
```

Name, version, and comment live only here. The build helper injects them as
build options; `src/root.zig` never repeats them.

### src/root.zig

```zig
//! hello: say hello from Zig.

const std = @import("std");
const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .hello = pguana.function(hello, .{
            .args = .{pguana.arg("name", .{ .default = pguana.default("world") })},
            .volatility = .immutable,
            .parallel = .safe,
        }),
        .hello_rows = pguana.function(helloRows, .{
            .args = .{pguana.arg("up_to", .{ .default = pguana.default(3) })},
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

fn hello(name: []const u8) ![]const u8 {
    return pguana.allocator.print("Hello, {s}!", .{name});
}

const Greeting = struct {
    n: i32,
    said: []const u8,
};

fn helloRows(upTo: i32) !pguana.Table(Greeting) {
    const n: usize = @intCast(upTo);
    const rows = try pguana.allocator.alloc(Greeting, n);
    for (rows, 0..) |*row, i| {
        const k: i32 = @intCast(i + 1);
        row.* = .{ .n = k, .said = try pguana.allocator.print("hello {d}", .{k}) };
    }
    return .fromSlice(rows);
}

pub const tests = pguana.tests(.{
    .cases = .{
        pguana.case("greets by name", testGreets, .{}),
    },
});

fn testGreets() !void {
    try std.testing.expectEqualStrings("Hello, Zig!", try hello("Zig"));
}
```

The author never writes `Pg_magic_func`, `PG_FUNCTION_INFO_V1`,
`pg_finfo_*`, `_PG_init`, a `.control` file, or `CREATE FUNCTION`. The build
helper generates a library root that imports `src/root.zig`, installs the panic
handler, and exports the magic and the per-function wrappers. The same
`src/root.zig` also compiles into a host program for schema generation with no
PostgreSQL linked in.

### Generated files

`hello.control`:

```
comment = 'A friendly greeting from Zig.'
default_version = '0.1.0'
module_pathname = 'hello'
relocatable = true
```

`module_pathname` is the bare name on purpose: PostgreSQL resolves it through
`dynamic_library_path`, which is what lets a dev cluster load the library
directly out of `zig-out/lib` (see Tooling).

`hello--0.1.0.sql`:

```sql
CREATE FUNCTION hello("name" text DEFAULT 'world') RETURNS text
LANGUAGE C IMMUTABLE PARALLEL SAFE STRICT
AS 'MODULE_PATHNAME', 'hello';

CREATE FUNCTION hello_rows("up_to" integer DEFAULT 3)
RETURNS TABLE ("n" integer, "said" text)
LANGUAGE C IMMUTABLE PARALLEL SAFE STRICT
AS 'MODULE_PATHNAME', 'hello_rows';
```

The declaration key is the C symbol. `.name` changes only the SQL name, so
overloads are two keys with one `.name`:

```zig
.parse_port_int = pguana.function(parsePortInt, .{
    .name = "parse_port",
    .args = .{pguana.arg("port")}, // fn parsePortInt(port: i32)
}),
.parse_port_text = pguana.function(parsePortText, .{
    .name = "parse_port",
    .args = .{pguana.arg("text")}, // fn parsePortText(text: []const u8)
}),
```

## The manifest

`pub const extension = pguana.extension(.{ ... })` is a zero-sized comptime
value. Its fields:

| Field | What it declares |
| --- | --- |
| `.functions` | SQL functions, keyed by C symbol (the default SQL name) |
| `.types` | enums, composites, base types, and aliases (DDL is generated) |
| `.sql` | raw SQL blocks with ordering |
| `.init` | `_PG_init` hook: `fn onInit() pguana.Error!void`; exported as `_PG_init` through the same wrapper/guard |

`pub const tests = pguana.tests(...)` is a sibling in the root, not part of
`extension`: tests are dev surface, and the release library never references
them.

`pguana.extension` validates everything at comptime: the `.functions` keys are
distinct C symbols, arg count matches the Zig parameters (minus injected
`pguana.FnCall`), defaults are trailing, every parameter and return type maps
to a SQL type, and the return shape is supported. A duplicate `(SQL name, SQL
arg types)` pair is a compile error; the same SQL name with different argument
types is an allowed overload. Errors name the declaration and say what to
change.

### Functions

```zig
pguana.function(impl, .{
    .args = .{ // names are required because Zig does not reflect parameter names
        pguana.arg("text"),
        pguana.arg("count", .{ .default = pguana.default(1) }),
    },
    .volatility = .immutable, // .volatile (default), .stable, .immutable
    .parallel = .safe,        // .unsafe (default), .restricted, .safe
    .strict = .infer,         // .infer (default), .strict, .not_strict
    .name = null,             // SQL name override
    .schema = null,           // schema qualification override
    .cost = null,
    .rows = null,
    .leakproof = false,
    .security = .invoker,     // .invoker (default), .definer
})
```

- `.args` is an ordered tuple of `pguana.arg(name, options)`. The arity is
  checked against the Zig signature at comptime. A function with parameters
  and no `.args` is a compile error; unnamed SQL parameters are a footgun
  (named arguments, error messages, and `\df` all degrade).
- `pguana.arg` options: `.default = pguana.default(value)` for a literal
  (integer, float, bool, string, null), `.default = pguana.sqlDefault("now()")`
  for an arbitrary SQL expression, `.variadic = true` on a trailing parameter
  (the Zig parameter must be `[]const T` or `pguana.Array(T)`; SQL emits
  `VARIADIC T[]`). PostgreSQL applies defaults before calling the wrapper; the
  Zig function always receives every parameter.
- `strict`: `.infer` emits `STRICT` when no parameter is optional (`?T`), the
  pgrx rule. A `?T` parameter makes the function non-strict. `.strict` forces
  `STRICT` (and rejects `?T` parameters); `.not_strict` forces a non-strict
  function, where a NULL arriving in a non-optional parameter is a raised
  argument error.
- `pguana.FnCall` is an injected parameter that can appear anywhere in the Zig
  signature. It wraps the raw `FunctionCallInfo` as `.raw`, with
  `.collation()` and `.fnExtra(*T)` helpers, without counting as a SQL
  argument.

### Return shapes

The Zig return type, after stripping `!` (error union) and `?` (nullable),
decides the SQL shape:

| Zig return | SQL |
| --- | --- |
| `void` | void |
| `T` | scalar or array type |
| `?T` | nullable; wrapper sets `isnull` |
| `!T`, `!?T` | same as `T`, `?T`, with errors raised as PostgreSQL errors |
| `pguana.SetOf(T)` | `RETURNS SETOF T` |
| `pguana.Table(Row)` | `RETURNS TABLE (...)`; `Row` field names are column names |

`pguana.SetOf(T)` and `pguana.Table(Row)` have two constructors with
deliberately different lifetimes:

- `.fromSlice(items)` is materialized through `SFRM_Materialize` into a
tuplestore in the per-query memory context. The wrapper converts and copies
the rows before returning, so the backing slice only has to live for the
single call (`CurrentMemoryContext` is fine). Rows may contain NULLs and
strings. This is the safe default.
- `.iterate(state)` runs value-per-call. The wrapper copies `state` into an
allocation in `flinfo->fn_mcxt` kept through `fn_extra`, and calls
`state.next(*Self) ?Row` (or `!?Row`) once per row. `state` must own its data
and must not point into the current stack frame; strings returned by `next`
must live in the query or function context.

### Raw SQL blocks

```zig
.sql = .{
    pguana.sql("CREATE TABLE hello_log (msg text)", .{ .name = "hello_log", .bootstrap = true }),
    pguana.sql(@embedFile("sql/seed.sql"), .{ .name = "seed" }),
},
```

Generated entities are emitted in a fixed order (types, then functions), then
`.sql` blocks in declaration order. `.bootstrap = true` emits a block before
generated entities (extensions, schemas, tables that functions default
against). `.requires = &.{ "hello_rows" }` places a block after named
entities; the names are declaration keys (the struct keys), not `.name`
overrides, and raw SQL blocks are named by their `.name`. It is for DDL that
builds an object over a generated function (operators, casts, aggregates).
Position covers everything else; there is no general before/after graph.

## Types

Types carry the SQL type; nothing about a function's SQL signature is declared
twice.

| Zig | PostgreSQL | Notes |
| --- | --- | --- |
| `bool` | boolean | |
| `i16`, `i32`, `i64` | smallint, integer, bigint | |
| `f32`, `f64` | real, double precision | |
| `pguana.Char` | `"char"` | bare `i8` is a compile error |
| `pguana.Oid` | oid | bare `u32` is a compile error |
| `pguana.Name` | name | |
| `[]const u8` | text | bytes, no encoding validation |
| `pguana.Text` | text | borrowed varlena; zero-copy in and out |
| `pguana.Bytea` | bytea | borrowed varlena; `[]const u8` is never bytea |
| `pguana.Date`, `Time`, `TimeTz`, `Timestamp`, `TimestampTz`, `Interval` | counterparts | integer-backed wrappers |
| `pguana.Uuid` | uuid | `[16]u8` newtype |
| `pguana.Numeric` | numeric | opaque varlena view; string/float conversion via numeric I/O |
| `pguana.Json`, `Jsonb` | json, jsonb | raw bytes; jsonb through its output function at the boundary |
| `[]const T`, `[]const ?T` | `T[]` | 1-D, copied; null elements only in the optional form |
| `pguana.Array(T)` | `T[]` | zero-copy view: `.len()`, `.get(i)`, `.dims()`, `.elementOid()` |
| `pguana.AnyElement`, `AnyArray` | anyelement, anyarray | runtime OID dispatch |
| `?T` | nullable T | input turns off STRICT inference; return sets NULL |
| `void` | void | |

- **Text vs bytea.** Zig has one slice type. `[]const u8` maps to text, which
  is what Zig code means by a string. Bytea is the nominal `pguana.Bytea`.
  Input `[]const u8` is the detoasted varlena's bytes (zero copy for a normal
  datum); output copies into a fresh palloc'd varlena in `CurrentMemoryContext`.
  `pguana.Text` and `pguana.Bytea` hold the original datum, with `.bytes()`
  to detoast on demand, and pass the datum through unchanged when returned:
  the zero-copy path.
  No hidden UTF-8 check; a helper `pguana.encoding.isUtf8()` is available, not
  automatic.
- **Arrays.** `[]const T` and `[]const ?T` are the ergonomic copied forms; a
  multi-dimensional input to them is a raised argument error, not a silent
  truncation. `pguana.Array(T)` is the zero-copy view over `ArrayType`.
- **Polymorphic.** `pguana.AnyElement` and `pguana.AnyArray` carry the
  runtime OID; `.get(T)` converts. Runtime wrappers are the primitive; comptime
  helpers sit on top.

### Custom types

Custom types are declared in the manifest's `.types` table and their DDL is
generated. There is no hidden `@hasDecl` protocol: a type is known to SQL
because the manifest says so, which also validates every use in a signature.

```zig
const Status = enum { queued, running, done };
const Point = struct { x: f64, y: f64 };
const Tag = struct {
    raw: u64,
    pub fn encode(self: Tag, allocator: std.mem.Allocator) ![]u8 { ... }
    pub fn decode(bytes: []const u8) !Tag { ... }
};
const Ip4 = struct {
    octets: [4]u8,
    pub fn parse(text: []const u8) !Ip4 { ... }
    pub fn format(self: Ip4, allocator: std.mem.Allocator) ![]u8 { ... }
};

pub const extension = pguana.extension(.{
    .types = .{
        .job_status = pguana.enumType(Status, .{}),
        .point = pguana.composite(Point, .{}),
        .tag = pguana.base(Tag, .{
            .encode = Tag.encode, // fn (Tag, std.mem.Allocator) ![]u8
            .decode = Tag.decode, // fn ([]const u8) !Tag
            .textIn = null,       // default: hex
            .textOut = null,
        }),
        // existing SQL type, no DDL:
        .ip4 = pguana.alias(Ip4, .{
            .sql = "inet",
            .parse = Ip4.parse,   // fn ([]const u8) !Ip4, through the type's text input
            .format = Ip4.format, // fn (Ip4, std.mem.Allocator) ![]u8
        }),
    },
    .functions = .{
        .advance = pguana.function(advance, .{ .args = .{pguana.arg("s")} }),
    },
});

fn advance(s: Status) Status {
    return if (s == .queued) .running else s;
}
```

- `pguana.enumType(T, .{})` generates `CREATE TYPE ... AS ENUM (...)` and maps
  tags to labels; conversion goes through the enum's I/O. `.name` defaults to
  the manifest key.
- `pguana.composite(T, .{})` generates `CREATE TYPE ... AS (...)` from the
  struct fields; values deform/form through the tuple descriptor.
- `pguana.base(T, .{...})` generates a varlena base type. `.encode` writes the
  binary payload; `.decode` reads it. The wrapper copies the encoded bytes into
  the varlena in `CurrentMemoryContext` and frees the temporary. Text I/O is
  hex unless `.textIn`/`.textOut` are given (`fn([]const u8) !Tag` and
  `fn(Tag, std.mem.Allocator) ![]u8`).
- `pguana.alias(T, .{ .sql = "inet", .parse = ..., .format = ... })` maps a Zig
  type onto an existing SQL type without emitting DDL, converting through the
  SQL type's text input/output.

Type OIDs are resolved from the executing function's catalog entry
(`get_fn_expr_argtype`, `get_func_rettype`) or from the extension's installed
namespace captured at load, and cached per backend; no lookup by bare name
that breaks when `search_path` changes or the extension is relocated.
PostgreSQL's C ABI always passes the Datum, so only polymorphic and I/O paths
need the OID at runtime.

## Errors, panics, and the longjmp boundary

`ereport(ERROR)` is `siglongjmp`. A `defer` or `errdefer` between a call and
the jump site never runs. The fix is to catch the jump at the C call, turn it
into a Zig error return, and let ordinary `try` unwinding run the frames'
cleanup.

### Raising from Zig

```zig
pub fn parsePort(text: []const u8) !i32 {
    const port = std.fmt.parseInt(i32, text, 10) catch {
        return pguana.err.raise(.invalid_text_representation, "port is not an integer", .{
            .detail = text,
            .hint = "pass a number from 1 to 65535",
        });
    };
    if (port < 1 or port > 65535) {
        return pguana.err.raiseFmt(.numeric_value_out_of_range, "port {d} is out of range", .{port});
    }
    return port;
}
```

`pguana.err.raise` records a report (SQLSTATE, message, detail, hint) in the
pending-error slot and returns `error.PgError`. It does not jump, so the
function's own defers run. `pguana.err.raiseFmt` formats into the slot.
Extension functions use ordinary Zig error unions (`!T`, inferred), so `try`
works on `pguana.allocator.alloc`, `std.fmt.parseInt`, and everything else;
the wrapper maps any error to a PostgreSQL error at the boundary.
SQLSTATE codes are `pg.sqlstate.SqlState`: the baskingspot/pg table of every
condition name, packed as five ASCII bytes. `.invalid_text_representation` is
the enum value; `.code()` returns its five bytes.
`pguana.Error` is `error{ PgError, OutOfMemory }`; user functions may return any
error set. At the generated boundary:

- `error.PgError` is re-raised with its recorded SQLSTATE and fields.
- `error.OutOfMemory` maps to `out_of_memory` (53200).
- any other error maps to `internal_error` (XX000) with `@errorName(err)` as
  the message.
- `pguana.err.current()` returns the last caught report for inspection;
  `pguana.err.clear()` drops it.

### The guard

Every fallible C call made through the safe layer runs inside a C trampoline:

```c
int pguana_try(pguana_thunk_fn thunk, void *ctx) {
    sigjmp_buf jb;
    PG_exception_stack prev = PG_exception_stack;
    ErrorContextCallback *prev_ctx = error_context_stack;
    MemoryContext prev_mc = CurrentMemoryContext;
    if (sigsetjmp(jb, 0) == 0) {
        PG_exception_stack = &jb;
        int status = thunk(ctx);
        PG_exception_stack = prev;
        error_context_stack = prev_ctx;
        CurrentMemoryContext = prev_mc;
        return status;
    }
    PG_exception_stack = prev;
    error_context_stack = prev_ctx;
    CurrentMemoryContext = prev_mc;
    pguana_capture_error(); /* CopyErrorData into the error slot in a dedicated
                             * per-backend error context under TopMemoryContext,
                             * then FlushErrorState */
    return 1;
}
```

The Zig side is one generic entry point:
`try pguana.guard.call(pguana.raw.table_open, .{ relid, 0 })` (with
`relid: pguana.raw.Oid`) instantiates a comptime thunk for the target
function's signature, holds the arguments in a context struct, and returns
`pguana.Error!Ret`. Fixed-arity functions only; true C varargs stay raw or get
a named shim. The thunk has no cleanup to skip; the caller's Zig frames are
below the C frame and untouched, so their `defer`s run normally. The
hand-written safe layer (`spi`, `mem`, `datum`, conversions) is built on
`pguana.guard.call`.

### Panics

The generated library root sets `pub const panic = std.debug.FullPanic(pguana.panic)`.
The handler checks for a PostgreSQL exception stack. If one exists, it reports
`panic: <message>` as SQLSTATE XX000 and `errfinish`es, so the statement aborts
and the backend stays alive. With no exception stack (broken state during
load), it prints to stderr and aborts. Defers between the panic and PostgreSQL
are skipped; that is the documented best-effort case. A Zig bounds check or
overflow panic in a safe build kills the statement, not the server.

### The boundary contract

- Guarded calls turn longjmps into Zig errors; `try` and `defer` work.
- The exported wrapper turns uncaught Zig errors into PostgreSQL errors.
- Panics go straight to PostgreSQL ERROR.
- `pguana.raw` calls are the unsafe escape hatch and may longjmp through Zig
  frames.

Catching `error.PgError` does not roll back a failed subtransaction.
Continuing after a failed DML/DDL statement requires a subtransaction; the
error API ships `pguana.txn.subtransaction(fn)`: it begins an internal
subtransaction, releases it on success, and on an error rolls it back
(`RollbackAndReleaseCurrentSubTransaction`), restores the memory context and
resource owner, keeps the pending error report, and returns the error. The one
rule: do not catch and swallow a PostgreSQL error inside the subtransaction
body without rolling back; catch at the subtransaction boundary.

## Memory

```zig
pub const allocator: std.mem.Allocator;                // CurrentMemoryContext, per call
pub fn contextAllocator(ctx: pguana.MemoryContext) std.mem.Allocator;
```

Both are ordinary `std.mem.Allocator`s over palloc, so `std.ArrayList`,
`allocator.print`, `std.HashMap` work and everything is freed at statement
end like any palloc:

```zig
var ctx = try pguana.MemoryContext.create("scratch", .{
    .parent = pguana.currentContext(),
    .min_size = 1024,
});
defer ctx.delete();
const a = ctx.allocator();
```

- No longjmp can leave the allocator. `alloc` uses
  `palloc_extended(..., MCXT_ALLOC_NO_OOM)` (and `palloc_aligned` above
  `MAXIMUM_ALIGNOF`) and returns null, which becomes `error.OutOfMemory`. It
  rejects sizes over `MaxAllocSize` before calling Postgres, because `palloc`
  raises rather than returning null.
- `free` calls `pfree`. `resize` returns false. `remap` uses
  `repalloc_extended` with `NO_OOM`, or returns null so `std` copies and frees.
- `MemoryContext` also has `reset`, `switchTo` (returns the previous context),
  `setParent`, and `registerResetCallback`.

Anything PostgreSQL will keep must live in a context that outlives the call.
`CurrentMemoryContext` is the default for result datums.

## SPI

```zig
const User = struct { id: i32, name: []const u8 };

pub fn findUser(id: i32) !?User {
    var conn = try pguana.spi.connect();
    defer conn.finish();

    var rows = try conn.query("SELECT id, name FROM users WHERE id = $1", .{id});
    if (!try rows.next()) return null;
    const row = rows.row();
    return .{
        .id = try row.get(i32, 0),
        .name = try row.getByName([]const u8, "name"), // copied into the caller's context
    };
}
```

- `connect()` wraps `SPI_connect`; `finish()` wraps `SPI_finish` (idempotent,
  safe after a caught error). `defer conn.finish()` is the normal shape.
- `query` and `queryAs` execute read-only (`SPI_execute`, `read_only = true`);
  `exec` and `prepare` execute read-write. Use `exec` for locking selects
  (`SELECT ... FOR UPDATE`) and any DML or DDL; a read-only execution of those
  is the `cannot execute ... in a read-only` error.
- The second argument is a tuple of bind values. Parameter OIDs are inferred
  from Zig types (`i32` → int4, `[]const u8` → text, `pguana.Bytea` → bytea,
  `?T` sets NULL); `pguana.param(.int8, value)` overrides inference.
- `rows.next()` advances; `row.get(T, index)` and `row.getByName(T, name)` copy
  pass-by-reference values into the memory context current before `connect`,
  so they outlive the connection. `row.borrow` and `row.borrowByName` are
  zero-copy and valid only until the next `query`/`exec` on that connection or
  `finish`; the SPI tuptable is replaced by the next SPI execution. The `rows`
  handle has the same lifetime.
- `conn.queryAs(User, sql, params)` collects rows into a slice of `User`,
  mapping struct fields to columns by name (positional with `.positional`).
- `conn.exec(sql, params)` returns rows affected. `conn.prepare(sql, .{})`
  returns a reusable statement.
- PostgreSQL errors raised inside SPI unwind as `error.PgError` through the
  guard. Non-`SPI_OK` return codes map to `pguana.spi.Error`, so misuse never
  looks like zero rows. Cursors are a later wrapper over `SPI_cursor_open`.

## Raw access and bindings

Zig 0.17 removed `@cImport`; translation is a build step through the ZSF
`translate-c` package, the same one alloconda uses. pguana translates a
curated umbrella header of PostgreSQL 18+ server headers
(`postgres.h`, `fmgr.h`, `miscadmin.h`, `varatt.h`, `access/table.h`, `utils/*`,
`executor/spi.h`, `catalog/*`, `nodes/*`, ...) at build time, with include
paths from the target's `pg_config`. The result is `pguana.raw`: the exact
translated C surface, `[*c]` pointers and C integer types included. The build
helper takes `.extra_headers = &.{ "executor/executor.h" }` to widen the
translation without hand-writing a translate-c step. A full header set is an
opt-in; a missing header is a one-line addition to the curated list.

`pguana.raw` is unsafe: any call can longjmp. Everything above it goes through
`pguana.guard.call(f, .{...})` or the safe layer built on it.

Function-like C macros do not translate. pguana ships a small C shim
(`pguana_shim.c`, compiled with the same headers) for the ones that matter:

- `pguana_try` / `pguana_capture_error` (the guard above)
- error reporting: `pguana_raise(...)` over `errstart`/`errcode`/`errmsg`/
  `errdetail`/`errhint`/`errfinish`
- ABI magic: the shim returns `PG_MODULE_MAGIC_DATA`'s fields so the magic
  struct always matches the headers
- varlena helpers (`VARSIZE_ANY`, `SET_VARSIZE`) and `CHECK_FOR_INTERRUPTS`

The SRF macros expand to control flow in the caller's frame, so they cannot be
C functions: the SRF wrapper is implemented in Zig over the exported
`init_MultiFuncCall` / `per_MultiFuncCall` / `end_MultiFuncCall` functions
(value-per-call) or a tuplestore (materialize).

This replaces pgrx's libclang + bindgen + C macro transpiler with a compiler
step and a few dozen lines of C.

Version gating is comptime data from the headers: `pguana.pg_version` is a
comptime integer equal to `PG_VERSION_NUM`. `PG_VERSION_NUM` is a macro, so
the C shim exposes it as a C constant (or the build helper extracts it) and
the generated build option supplies the comptime integer. Code writes
`if (comptime pguana.pg_version >= 190000)`. One PostgreSQL major per build; no
cargo-style feature matrix.

What stays unsafe, by contract: `pguana.raw` calls, dereferencing PG nodes,
casting a `Datum` to an arbitrary type or OID, `@ptrCast` at the boundary,
exporting a Zig callback to PostgreSQL without a guard (hooks, background
worker mains), using a memory context you do not own, and calling PostgreSQL
from any thread but the backend thread.

## Tooling

The `pguana` command, built on baskingspot/cli, does cluster lifecycle, schema
output, test driving, and regression runs. Every verb is also a `zig build`
step wired by `pguana.build.extension`, which passes the step's context to the
command. The command is built from the pinned dependency, so it cannot drift
from the library.

| Step | What it does |
| --- | --- |
| `zig build` | library + generated control/SQL into `zig-out/` (`lib/hello.so`, `share/extension/hello.control`, `share/extension/hello--0.1.0.sql`) |
| `zig build schema` | print the generated SQL (host program, no PG linked) |
| `zig build test` | host `test` blocks, then in-backend `pguana.test` cases in a fresh cluster |
| `zig build run` | dev cluster, create/refresh the extension, open `psql` |
| `zig build start` / `stop` / `status` | manage the dev cluster |
| `zig build regress` | pg_regress-style SQL tests: `tests/regress/sql/*.sql` vs `expected/*.out` |
| `zig build package` | release tree and tarball for distribution |
| `zig build install-pg` | copy into a real `pg_config` install's `pkglibdir` and `sharedir/extension` |

Step arguments pass after `--`, as usual for `zig build`: `zig build regress --
--add hello`, `zig build test -- --filter=greets`, `zig build run -- --keep`.

PostgreSQL discovery: `-Dpg-config=PATH`, else `PG_CONFIG`, else `pg_config`
from `PATH`; a version below 18 fails with a message that names the dev shell.
Reading `pg_config` in the build helper's configure phase touches the
environment, which poisons Zig 0.17's configuration cache (`--cache-poison`
defaults to `pure`; the configuration re-runs when the environment may have
changed, and `disallowed` would reject it). The clean shape is a make-time step
that resolves the paths once and emits the include directory for translate-c
and a generated `pg_paths.zig` (bindir, sharedir, pkglibdir) for the runner.
If the build graph cannot carry a generated include directory cleanly, accept
configure-time discovery and the cache re-run instead of adding an init
command or a config file. This replaces `cargo pgrx init`; the extension
template's dev shell must provide PostgreSQL 18 built with debug and
assertions enabled (a flake override; nixpkgs' default `postgresql_18` is not
that). There is no source downloader in v1.

The dev loop uses PostgreSQL 18's `extension_control_path` and
`dynamic_library_path`, both runtime-settable:

```
extension_control_path = '/abs/project/zig-out/share:$system'
dynamic_library_path   = '/abs/project/zig-out/lib:$libdir'
```

`extension_control_path` appends `/extension` to each entry and reads the SQL
script from the directory where the control file was found. With
`module_pathname = 'hello'` the library resolves through
`dynamic_library_path`. So `run` and `test` need no install step, no root, and
no writable PostgreSQL prefix. The dev cluster lives in `.pguana/` (gitignored,
the template `.gitignore` includes it): `db/` for the data directory, a socket
directory, and `postgresql.conf` with absolute `zig-out` paths.

`run` starts the dev cluster if needed, creates database `<name>_dev` if it is
missing, then in a new connection runs `DROP EXTENSION IF EXISTS <name> CASCADE;
CREATE EXTENSION <name>;` and execs `psql` against that database on the unix
socket (passing `-h`/`-p`, not relying on inherited `PGHOST`/`PGPORT`). `--keep`
skips the drop/recreate. A new psql backend is what loads the rebuilt `.so`;
other backends keep the old one. The recreate happens in the dedicated dev
database, never `postgres`.

### Tests inside the backend

```zig
pub const tests = pguana.tests(.{
    .setup = seed, // once, committed, after CREATE EXTENSION
    .setup_sql = "CREATE TABLE users (id int primary key, name text);",
    .postgresql_conf = &.{"shared_preload_libraries = 'hello'"},
    .cases = .{
        pguana.case("greets by name", testGreets, .{}),
        pguana.case("rejects negative", testNegative, .{
            .expect_error = .{ .sqlstate = .invalid_parameter_value, .message_contains = "negative" },
        }),
    },
});
```

The test build compiles the library in test mode, where each case is exported
as a SQL function in the `pguana_test` schema and the generated script
installs them alongside the extension's own. `zig build test` starts an
ephemeral cluster in a fresh temp directory (per invocation, so concurrent
runs do not share), installs through `extension_control_path`, and runs
`CREATE EXTENSION` → `.setup_sql` → `.setup` (a `fn() pguana.Error!void` run
once and committed) → the cases. For each case it runs
`BEGIN; SELECT pguana_test.tN(); ROLLBACK;` in its own connection. Each test is
its own transaction, so a failure cannot poison later tests. Tests can call
extension functions directly or through SQL/SPI.

The runner speaks the PostgreSQL wire protocol through the org's `pg` wire
codec and a small in-tree client over the cluster's unix socket (trust auth,
simple query protocol, no TLS). That avoids a libpq C dependency and gives
structured `ErrorResponse` fields (SQLSTATE, message, detail, hint) with no
psql text parsing; `BackendKeyData` gives the serving backend's PID so the
failure report shows that backend's log lines. `psql` still drives `run` and
the regression runner. `expect_error` matches SQLSTATE and/or a message
substring; an unexpected error, or an expected error that does not arrive, is
a failure. Pure Zig `test` blocks in the package run on the host as usual and
cannot touch PostgreSQL.

`zig build test` prints host test results through testingx, then one line per
backend case (`ok name` / `FAIL name`) and a final summary
(`pguana: N passed, M failed (host H, backend B)`). A failure prints SQLSTATE,
message, detail, hint, and the serving PID's log lines. `--filter=SUB`
restricts both sets.

The test build keeps production artifacts clean: the library is built into
`zig-out/test/lib` and a temp extension directory holds a control file plus a
SQL script that appends the generated test functions to the production SQL.
The ephemeral cluster points `extension_control_path` and
`dynamic_library_path` at those directories first, so `CREATE EXTENSION hello`
installs the real extension and the tests install beside it.

`zig build regress` starts its own ephemeral cluster and fresh database per
invocation, installs the extension, runs `setup.sql` once, then runs each
`tests/regress/sql/*.sql` through `psql -X -a -q -P pager=off -v
ON_ERROR_STOP=1` (fixed flags, so expected files are stable) and diffs output
against `expected/*.out`. It does not use the `pg_regress` binary, which
server-dev packages and nixpkgs do not reliably carry. Flags: `--add NAME`
(bootstrap expected output), `--auto` (accept output), `--resetdb`, and
`--filter`.

`zig build package` builds with `-Doptimize=ReleaseSafe` unless overridden and
writes a DESTDIR-style tree — `lib/hello.so`,
`share/extension/hello.control`, `share/extension/hello--0.1.0.sql` — plus a
`dist/` tarball. The script sits beside the control file because PostgreSQL
reads scripts from the control file's directory; upgrade scripts go there too.
No RPM/DEB in v1. Upgrade scripts are hand-written `hello--0.1.0--0.2.0.sql`
files shipped by `package`; no migration generator.

### Not in v1

- PostgreSQL source download/build (`init`).
- Multiple PostgreSQL versions from one tree.
- `pguana new` as a verb: a template repo covers project creation.
- Aggregates, operators, casts, triggers, background workers as first-class
  declarations. They go through `.sql` plus `pguana.raw`/guard until designed.
- In-backend benchmarks (`zig build bench`); host benchmarks use testingx.
- Schema diffing / automatic migrations.
- Cursors and prepared-statement caching beyond `prepare`.

## Decisions and rejected alternatives

- **Declaration table, not side-effect registration.** Zig has no mutable
  comptime registry across blocks, and evaluation order is not declaration
  order. A single keyed table is enumerable, so schema, docs, and tests walk
  it. pgzx's `comptime { PG_FUNCTION_V1(...) }` cannot enumerate.
- **Positional Zig functions plus `.args` names, not struct-args.** Zig's
  `@typeInfo` has no parameter names; a struct-args signature
  (`fn f(args: struct { ... })`) would remove the duplication but makes every
  function read unlike Zig and zero-argument functions awkward. `.args` keeps
  the function a normal function and comptime checks arity. Struct-args sugar
  can be added later as a constructor over the same descriptor.
- **`[]const u8` is text; bytea is nominal.** Zig has one slice type.
  `pguana.Text` exists for the zero-copy pass-through, not as the everyday
  text type.
- **Manifest-registered types, not a hidden decl protocol.** A type is known
  to SQL because `.types` lists it; that validates every signature use and
  keeps DDL generation in one place.
- **Build steps, not a separately installed CLI.** The build module and runner
  are the pinned dependency; version mismatch is impossible.
- **Build-time header translation plus a C shim for macros.** pgrx's
  libclang/bindgen/macro-transpiler stack is what we are replacing; a
  source-generated 1:1 guarded `sys` mirror adds a fragile code generator for
  little ergonomic gain over `pguana.guard.call(raw.fn, .{...})`.
- **One PostgreSQL major per build, 18+.** Header truth at compile time;
  comptime version constants; no feature matrix.
- **Subtransactions ship with the error API.** `pguana.txn.subtransaction(fn)`
  is the supported way to catch a PostgreSQL error and keep going.
- **Build-time translation only, for now.** No shipped binding set; revisit an
  optional pre-generated path only if cold-build time proves painful.

## Proof-of-concept notes (2026-12-30)

The code in this repo implements the core. Where the implementation differs
from the proposal above:

- `pguana.test` cannot exist because `test` is a Zig keyword; the test case
  constructor is `pguana.case(name, func, options)`.
- An `.args` entry is a bare name string or `pguana.arg(name, options)`, so
  plain arguments need no wrapper: `.args = .{ "text", "target" }`.
- The volatile value is spelled `.@"volatile"` (a Zig keyword). `.immutable`
  and `.stable` are ordinary identifiers.
- The `pguana` command lives in `src/cli/` and uses baskingspot/cli for flags
  and baskingspot/pg for the wire client. `zig build` steps in an extension
  project build it from the pinned dependency and call it with their context.
- Test cases export C symbols `pguana_test_<i>` and SQL functions
  `pguana_test.t<i>`; the generated SQL adds `pguana_test.cases` for the
  runner to read. `.postgresql_conf` lines go to `zig-out/test/share/pguana_test.conf`
  and `.setup_sql` is appended to the test SQL.
- `pguana.SetOf(T)` and `pguana.Table(Row)` materialize through
  `InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC)` in one call; the
  executor's expected descriptor gives the columns for both `RETURNS SETOF`
  and `RETURNS TABLE`. `.fromSlice` and `.iterate` both produce the same
  value; `.iterate(state)` copies `state` into `CurrentMemoryContext` and
  type-erases its `next` function, and rows are written as it is consumed.
- Arrays are the copied `[]const T` / `[]const ?T` forms, using
  `deconstruct_array` and `construct_md_array` with `get_typlenbyvalalign`,
  and `get_array_type` for the array OID.
- The implemented surface is the list in `README.md`: scalar types including
  `Uuid`, date/time, `Oid`, `Name`, `Char`, `Json`/`Jsonb`, `Numeric`, copied
  arrays, `pguana.SetOf`, `pguana.Table`; custom types through `pguana.enumType`
  (`enum` is a Zig keyword), `pguana.composite`, `pguana.base`, and
  `pguana.alias` in the manifest `.types`; `pguana.sql` blocks and `.init`;
  triggers (`pguana.Trigger`, `TriggerTuple`, `TriggerResult`);
  `pguana.txn.subtransaction`; SPI (`prepare`, `execRows`, `borrow`,
  `pguana.param`); `pguana.raw`, `pguana.guard.call`, the allocator,
  `pguana.err`, in-backend tests, generated SQL, and the `pguana` command.
  Operators, casts, and aggregates are written in `.sql` blocks over the
  generated functions. Background workers, cursors, migrations, and packaging
  are still the target.

## Open questions for Matt

1. **v1 SQL surface and depth.** Default: functions, set-returning
   functions/tables, enums, composites, base types, aliases, raw SQL,
   in-backend tests, regression tests. Triggers, aggregates, operators, casts,
   and background workers go through SQL plus raw for now. `pguana.Numeric` is
   opaque with string/float conversions; arrays are copied slices plus the
   zero-copy `pguana.Array(T)` view; packaging is the `dist/` tree plus
   tarball. Enough for a first release?
2. **PostgreSQL acquisition.** Default: no downloader; `pg_config` from the
   dev shell, managed dev/ephemeral clusters only. Do non-Nix users need a
   `pgrx init`-style source build?
3. **Migrations.** Default: manual `--old--new.sql` upgrade scripts, no
   schema diffing.
4. **Benchmarks.** Default: deferred; testingx on the host now, in-backend
   bench reusing the test harness later.
