+++
title = "pguana"
+++

A toolkit for writing PostgreSQL extensions in Zig, with pgrx's ergonomics.

Postgres extensions are mostly calls into Postgres C APIs behind a thin boundary, and Zig calls those APIs directly: the headers that compile the extension define the bindings, and comptime stands in for the macro layer pgrx builds on Rust. You write ordinary Zig functions, declare them in one comptime manifest, and `zig build` produces the shared library, the control file, and the SQL. Tests run inside a real PostgreSQL backend.

pguana is incubating. It builds PostgreSQL 18 and 19 extensions with Zig 0.17.1.

- [The manifest](#the-manifest): `pguana.extension`, `pguana.function`, SQL blocks, `_PG_init`, and extra exported symbols.
- [Types](#types): scalars, text, arrays, sets, tables, custom types, and polymorphic `anyelement`/`anyarray`.
- [Errors](#errors): ordinary Zig error unions, `pguana.err.raise`, and the exception guard.
- [SPI and transactions](#spi-and-transactions): queries, one-row helpers, prepared plans, cursors, and subtransactions.
- [Triggers](#triggers): `pguana.Trigger`, `TriggerTuple`, and `TriggerResult`.
- [GUCs](#gucs): typed custom configuration variables, registered in `_PG_init`.
- [WAL inspection](#wal-inspection): `pguana.wal.Reader`, records, block references, and resource-manager descriptions.
- [Logical decoding](#logical-decoding): `pguana.logical.outputPlugin`, typed change callbacks, and output writing.
- [C API and hooks](#c-api-and-hooks): `pguana.c`, `pguana.guard.call`, and hook functions.
- [Background workers](#background-workers): preload checks, latch waits, and top-level transactions.
- [Tests and benchmarks](#tests-and-benchmarks): in-backend cases, regression tests, and benchmark rows.
- [Packaging and install](#packaging-and-install): `zig build package`, `install-pg`, and upgrade scripts.
- [Limits](#limits): what pguana does not cover yet.

The [API reference](api/) documents every symbol.

# Getting started

## Install

pguana needs Zig 0.17.1 and a PostgreSQL 18 or 19 server install. `pg_config` is found on `PATH`, from the `PG_CONFIG` environment variable, or from `-Dpg-config=PATH`. Choose the major by choosing `pg_config`; the build, tests, and dev cluster use that install. One source tree builds for both, but each major needs its own build: SQL and the control file are the same, the shared library is major-specific.

A new extension project has three files, shown under [Import it](#import-it): `build.zig`, `build.zig.zon`, and `src/root.zig`. Create them with `build.zig.zon` missing `.fingerprint`, and run `zig build schema` once. Zig stops with `missing top-level 'fingerprint' field; suggested value: 0x...`. Add `.fingerprint = 0x...,` to `build.zig.zon`, then add pguana:

```sh
zig fetch --save git+https://github.com/baskingspot/pguana
```

`zig fetch` writes `.dependencies.pguana.url` (with the pinned commit in the `#...` fragment) and `.dependencies.pguana.hash` into `build.zig.zon`. pguana is not tagged yet; the git form is the install form until the first release. For a local checkout, use a relative path instead:

```zig
.dependencies = .{
    .pguana = .{ .path = "../pguana" },
},
```

The path is relative to the extension project's `build.zig.zon`.

## Import it

Add the build helper to `build.zig`:

```zig
const std = @import("std");
const pguana = @import("pguana");

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    try pguana.extension(b, .{
        .name = "greeting",
        .version = "0.1.0",
        .comment = "A friendly greeting.",
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
}
```

`build.zig.zon` is a normal Zig package manifest. Zig requires a `.fingerprint` derived from the package name. Start with the manifest missing that field:

```zig
.{
    .name = .greeting,
    .version = "0.1.0",
    .minimum_zig_version = "0.17.1",
    .dependencies = .{},
    .paths = .{ "build.zig", "build.zig.zon", "src" },
}
```

Zig reports the required `.fingerprint` value on the first `zig build schema` run; add it by hand, then run `zig fetch` to add `.dependencies.pguana` as described under [Install](#install). Declare the extension in `src/root.zig`:

```zig
const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .greet = pguana.function(greet, .{
            .args = .{"name"},
            .volatility = .immutable,
            .parallel = .safe,
        }),
    },
});

fn greet(name: []const u8) ![]const u8 {
    return pguana.allocator.print("Hello, {s}!", .{name});
}
```

The build helper wires the useful steps:

```sh
zig build schema   # print the generated SQL
zig build test     # host tests and in-backend tests in a fresh PostgreSQL cluster
zig build run      # dev cluster in .pguana, refresh the extension, open psql
zig build package  # stage dist/<name>-<version>/ and a tarball
```

`zig build test` runs ordinary Zig `test` blocks and in-backend cases. `zig build run` starts a dev cluster on port 55432 with its socket under `.pguana/socket`, creates the `<name>_dev` database, and drops and recreates the extension unless `-Dkeep=true` is passed (`zig build run -Dkeep=true -- -c "SELECT greet('Zig')"`). `-Dkeep=true` keeps existing state and creates the extension if it is missing. To add server settings to the dev cluster, put them in `postgresql.conf` at the project root; pguana appends those lines to the cluster's configuration on each start (stop and start the cluster after changing them). For example, `shared_preload_libraries = 'myext'` preloads an extension that registers a background worker or hook. The cluster stays running after psql exits; connect with

```sh
psql -h "$PWD/.pguana/socket" -p 55432 -U postgres -d <name>_dev
```

libpq treats `-h` as a Unix socket path only when it starts with `/`; `zig build run` and `zig build start` print the absolute path. Stop the cluster with `zig build stop`. `zig build run -- -c "SELECT greet('Zig')"` runs one statement without an interactive session. `zig build start` starts the cluster, creates `<name>_dev` if needed, and prints its connection command; it does not reload the extension. `zig build status` exits non-zero when the cluster is stopped, and `zig build stop` is a no-op when it is already stopped. Expected non-zero exits still print Zig's build summary lines after the pguana message, including an internal `configure command exited with code 1` line; the `pguana:` line is the diagnostic to read.

## Read the examples

[`examples/hello`](https://github.com/baskingspot/pguana/tree/main/examples/hello) is the reference extension: scalar functions, SPI, errors, and tests. The other examples isolate one area each: `strings`, `arrays`, `srf`, `errors`, `custom_types`, `operators`, `spi`, `triggers`, `hooks`, `bgworker`, `audit`, `bench`, `walinspect`, and `logical`.

`pguana.extension` also accepts `.relocatable` (default `true`), `.superuser` (default `true`), `.trusted` (default `false`), `.schema`, `.requires`, and `.extra_headers`. The first five become fields in the generated control file; `.extra_headers` adds PostgreSQL headers to the translated `pguana.c` module.

# The manifest

`pguana.extension` takes a comptime struct whose fields declare the extension:

- `.functions` maps a C symbol name to `pguana.function(impl, options)`.
- `.types` maps SQL type names to `pguana.enumType`, `pguana.composite`, `pguana.base`, or `pguana.alias`.
- `.sql` is a list of `pguana.sql(text, options)` blocks.
- `.gucs` maps names to `pguana.guc.boolean`, `integer`, `real`, `string`, or `enumType` declarations; the generated `_PG_init` registers them before `.init` runs.
- `.output_plugin` declares a logical decoding output plugin with `pguana.logical.outputPlugin`; it exports `_PG_output_plugin_init` and emits no SQL of its own.
- `.init` names the function exported as `_PG_init`; `.fini` names the function exported as `_PG_fini`.
- `.exports` maps extra C symbol names to `pguana.symbol(fn)` for callbacks PostgreSQL looks up by name, such as a background worker entry point.

The SQL name of a function is the field name; pass `.name = "sql_name"` to override it. Function options are:

- `.args`: a tuple of argument names or `pguana.arg(name, .{ .default = ..., .variadic = true })`. The tuple length must match the SQL parameters.
- `.volatility`: `.@"volatile"` (default), `.stable`, or `.immutable`.
- `.parallel`: `.unsafe` (default), `.restricted`, or `.safe`.
- `.strict`: `.infer` (default; STRICT unless a parameter is nullable `?T`), `.strict`, or `.not_strict`.
- `.cost`, `.rows`, `.leakproof`, `.security` (`.invoker` or `.definer`), and `.schema`.
- `.name` overrides the SQL function name.

Generated SQL has four phases, in order: custom type DDL, `.bootstrap = true` SQL blocks in manifest order, generated functions, then all other SQL blocks in manifest order. Put tables and schemas the functions reference in `.bootstrap` blocks, and triggers, operators, casts, and aggregates over generated functions in ordinary blocks:

```text
custom types -> bootstrapped SQL blocks -> generated functions -> other SQL blocks
```

```zig
.sql = .{
    pguana.sql(
        "CREATE TABLE notes (id bigserial PRIMARY KEY, body text);",
        .{ .name = "notes", .bootstrap = true },
    ),
    pguana.sql(
        "CREATE FUNCTION note_count() RETURNS bigint LANGUAGE sql " ++
            "AS $$ SELECT count(*) FROM notes $$;",
        .{ .name = "note_count" },
    ),
},
```

Operators, casts, aggregates, and triggers over generated functions live in ordinary SQL blocks. `_PG_init` loads with the library; call `pguana.bgworker.requirePreload` first if extension loading must happen through `shared_preload_libraries`.

# Types

Function parameters and results use ordinary Zig types:

- `bool`, `i16`, `i32`, `i64`, `f32`, `f64` map to the matching PostgreSQL types.
- `[]const u8` is `text`; function argument bytes are borrowed for the call. `[]u8` is a mutable copy in the current memory context. `pguana.Text` and `pguana.Bytea` are borrowed datum views with `.bytes()`; SPI `Row.get` copies them into the caller context, while `Row.borrow` aliases SPI memory.
- `pguana.Uuid`, `pguana.Date`, `pguana.Time`, `pguana.TimeTz`, `pguana.Timestamp`, `pguana.TimestampTz`, `pguana.Interval`, `pguana.Oid`, `pguana.Name`, `pguana.Char`, `pguana.Json`, `pguana.Jsonb`, `pguana.Numeric`, `pguana.Lsn` (`pg_lsn`), and `pguana.Xid` (`xid`) cover the remaining built-in scalar types.
- `?T` maps to a nullable SQL type; SQL NULL decodes as `null` and `null` encodes as SQL NULL.
- `[]const T` and `[]const ?T` are copied arrays of the built-in element types. `pguana.Array(T)` is a borrowed array view with `len`, `isEmpty`, `get`, and a zero-copy `slice()` for inline scalar element types.
- `pguana.AnyElement` and `pguana.AnyArray` bind `anyelement` and `anyarray`; read built-in types with `.get(T)` or `.as(T)`, and build with `AnyElement.from(T, value)` or `AnyArray.fromSlice(T, items)`.
- `pguana.SetOf(T)` returns `SETOF T`; `pguana.Table(Row)` returns `TABLE (...)` with column names from the struct fields. Both accept `.fromSlice` or `.iterate`.

`pguana.Table(Row)` returns a table with columns from the row struct; nullable fields become nullable columns:

```zig
const NoteRow = struct { id: i64, note: ?[]const u8 };

fn notes() !pguana.Table(NoteRow) {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(NoteRow, "SELECT id, note FROM notes ORDER BY id", .{});
    return .fromSlice(rows);
}
```

`pguana.allocator` is a `std.mem.Allocator` over the current PostgreSQL memory context, using the NO_OOM palloc paths. Allocations returned from SQL functions live until the context resets; the allocator also supports `free`.

## Custom types

Declare custom types in the manifest's `.types`:

```zig
const Mood = enum { sad, ok, happy };
const Point = struct { x: f64, y: f64 };

.types = .{
    .mood = pguana.enumType(Mood, .{}),
    .point2d = pguana.composite(Point, .{}),
    .tag = pguana.base(Tag, .{ .encode = Tag.encode, .decode = Tag.decode }),
    .ip4 = pguana.alias(Ipv4, .{ .sql = "inet", .parse = Ipv4.parse, .format = Ipv4.format }),
},
```

Enums and composites get generated DDL, and generated type DDL runs before `.bootstrap` SQL blocks so bootstrap tables can use custom types. Enum values use the Zig enum tag names. A base type provides `encode(value, allocator) ![]u8` and `decode(bytes) !T`. An alias maps a Zig type to an existing SQL type with parse/format functions. Custom types work as function parameters, results, and array elements; the wrapper resolves their runtime type OIDs from the catalog.

The extension type exposes its manifest type registry as `extension.Registry`. `pguana.spi.connect()` handles built-in types; use `pguana.spi.connectWith(extension.Registry)` when SPI parameters or rows use custom types:

```zig
var conn = try pguana.spi.connectWith(extension.Registry);
defer conn.finish();
const mood = (try conn.queryOne(Mood, "SELECT $1::mood", .{Mood.ok})).?;
_ = try conn.exec(
    "INSERT INTO mood_notes (mood, note) VALUES ($1, $2)",
    .{ mood, "hi" },
);
```

# Errors

A function may return `T` or `!T`. The error set is inferred; inside the function, return `error` values normally. To raise a PostgreSQL error with a specific SQLSTATE, use `pguana.err.raise` or `raiseFmt`:

```zig
if (value < 0) {
    return pguana.err.raise(.numeric_value_out_of_range, "value must not be negative", .{});
}
```

`pguana.err.raise(sqlstate, message, options)` takes a `pg.sqlstate.SqlState`, a message used as written, and `RaiseOptions` with optional `.detail` and `.hint`. In a callback that returns nothing, such as a hook or background worker main, use `pguana.err.fail(code, message, options)` or `pguana.err.failFmt(code, fmt, args)` instead of returning the error. `pguana.log.debug`, `.log`, `.notice`, and `.warning` write formatted messages to the PostgreSQL server log; `notice` and `warning` also reach the client. SQLSTATE names are fields of `pg.sqlstate.SqlState`, for example `.invalid_parameter_value` (22023), `.unique_violation` (23505), `.numeric_value_out_of_range` (22003), `.null_value_not_allowed` (22004), and `.datatype_mismatch` (42804). `pguana.err.raiseFmt(code, fmt, args)` formats the message when the SQLSTATE is a comptime enum. The report travels through the error slot and is re-raised at the wrapper boundary. Any other Zig error becomes a PostgreSQL error with SQLSTATE `XX000` and the error name in the message. A Zig panic inside a backend function is caught and reported as an internal error instead of aborting the process.

pguana's generated library entry installs `pguana.log.logFn` as `std_options.logFn`, so `std.log` messages from extension code and its dependencies go to the PostgreSQL server log. `std.log` levels map as follows: `err` and `warn` to WARNING, `info` to LOG, and `debug` to DEBUG1; a non-default scope prefixes the message with the scope name. `pguana.log.debug`, `.log`, `.notice`, and `.warning` call the PostgreSQL log at those levels directly; `notice` and `warning` also reach the client.

For a fallible direct PostgreSQL C call, wrap it in `pguana.guard.call`:

```zig
const text = try pguana.guard.call(c.get_namespace_name, .{namespace_oid});
```

`guard.call` puts a PostgreSQL exception frame around the C call, so `ereport(ERROR)` longjmps back as `error.PgError` and ordinary Zig `defer`s run. Catch the error and inspect `pguana.err.current()` for SQLSTATE, message, detail, and hint. A caught PostgreSQL error poisons the transaction: the function boundary re-raises it unless a `pguana.txn.subtransaction` rolls it back first. Catch errors you intend to recover from around a subtransaction, then call `pguana.err.clear()` after the rollback. A query cancel (57014) is always re-raised. `pguana.err.fail` and a Zig panic raise directly, so defers inside the callback do not run.

# SPI and transactions

`pguana.spi.connect()` starts SPI and returns a `Conn`; `defer conn.finish()` ends it.

```zig
var conn = try pguana.spi.connect();
defer conn.finish();
const count = (try conn.queryOne(i64, "SELECT count(*) FROM notes WHERE body = $1", .{body})) orelse 0;
```

Parameters are a tuple of typed Zig values; an optional Zig value holding `null` binds SQL NULL directly. Use `try pguana.param(.int8, value)` when the SQL type must be explicit, or for a bare `null` whose Zig type cannot be inferred:

```zig
const title: ?[]const u8 = null;
_ = try conn.exec("INSERT INTO notes (body) VALUES ($1)", .{title});
_ = try conn.queryOne(bool, "SELECT ($1::bigint IS NULL)::boolean", .{try pguana.param(.int8, null)});
```

The common query methods are:

- `query` returns `Rows` for a read-only query; `execRows` returns `Rows` for a read-write statement, needed to see rows written earlier in the same backend call.
- `queryOne(T, sql, params)` and `execRowsOne(T, sql, params)` return the first column of the first row. The return type is `!?T`, or `!?U` when `T` is `?U`; a missing row is `null`, and when `T` is optional a SQL NULL column is also `null`. When `T` is not optional, a NULL column raises `null_value_not_allowed`. `Stmt.queryOne` follows the same rule.
- `queryAs(T, sql, params)` and `execRowsAs(T, sql, params)` collect rows into `[]T`, matching result columns to struct fields by name. The rows are copied into the memory context that was current before `connect`.
- `exec(sql, params)` runs a statement that returns no rows and returns the affected row count.
- `prepare(sql, .{ i32, []const u8 })` returns a `Stmt` with `exec`, `query`, `queryOne`, and `queryAs`; free it with `stmt.free()` or let `conn.finish()` clean it up.
- `openCursor(sql, params)` returns a `Cursor`; `fetch(count)` returns the next batch of rows and `close()` releases the portal.

Functions that only read through SPI should usually set `.volatility = .stable`; leave `.parallel` at `.unsafe` unless you know the function is parallel safe. Write functions keep the default volatile and parallel unsafe settings.

`Rows.next()` advances and `rows.row()` returns a `Row`. `row.get(T, col)` copies a column into the pre-connect context; `row.borrow(T, col)` reads it in place until the next SPI execution or `finish`. Both have `getByName`/`borrowByName` variants.

A read-only `query*` uses the snapshot from the start of the calling backend call. Inside one function or one in-backend test case, use `execRows`, `execRowsOne`, or `execRowsAs` for a read that must see rows written earlier in the same call.

`pguana.txn.subtransaction(fn)` runs a function or a struct with a `call` method inside a PostgreSQL internal subtransaction. On error, the subtransaction rolls back and the error returns with the report intact, so the outer transaction stays usable. It is also the only place a caught PostgreSQL error can be cleared; an error caught with `guard.call` outside a subtransaction aborts the function at its boundary:

```zig
pguana.txn.subtransaction(Insert{ .title = title }) catch |err| switch (err) {
    error.PgError => pguana.err.clear(),
    else => return err,
};
```

`pguana.txn.transaction(fn)` is the top-level equivalent for code outside the executor, such as a background worker. `pguana.txn.freshSnapshot()` pushes a new READ COMMITTED snapshot so the next query sees rows committed after the statement began. Keep it in a mutable variable and pop it with `end()`:

```zig
var snapshot = pguana.txn.freshSnapshot();
defer snapshot.end();
const count = try conn.execRowsOne(i64, "SELECT count(*) FROM t", .{});
```

# Triggers

Declare a trigger function by adding a `pguana.Trigger` parameter. The wrapper injects it; the SQL return type is `trigger` when the function returns `pguana.TriggerResult`. Set `.strict = .not_strict` on the function options and omit `.args` (it is empty because the trigger parameter is injected):

```zig
.before_insert = pguana.function(beforeInsert, .{ .strict = .not_strict }),
.sql = .{
    pguana.sql(
        "CREATE TRIGGER notes_before_insert BEFORE INSERT ON notes " ++
            "FOR EACH ROW EXECUTE FUNCTION before_insert();",
        .{ .name = "notes_before_insert" },
    ),
},

fn beforeInsert(trigger: pguana.Trigger) !pguana.TriggerResult {
    if (trigger.operation() != .insert) return .returnNull();
    var tuple = trigger.new() orelse return .skip();
    const title = try tuple.getByName(?[]const u8, "title");
    if (title) |value| {
        if (std.mem.eql(u8, value, "Fox")) {
            tuple = try tuple.setByName([]const u8, "title", "Bear");
        }
    }
    return .returnNew(tuple);
}
```

`Trigger` exposes `name`, `when` (`.before`/`.after`/`.instead`), `level` (`.row`/`.statement`), `operation` (`.insert`/`.update`/`.delete`/`.truncate`), `old`, `new`, `args`, `relationName`, and `relationSchema`. `TriggerTuple` reads and writes columns with `get(T, col)`, `set(T, col, value)`, `setNull(col)`, `getByName(T, name)`, `setByName(T, name, value)`, and `setNullByName(name)`; each setter returns a new tuple and leaves the original unchanged. Set NULL by name with `setByName(?[]const u8, name, null)` or `setNullByName(name)`. It inspects columns with `columnCount`, `columnName`, and `columnText`. `TriggerResult` has `returnNew`, `returnOld`, `returnTuple`, `returnNull`, and `skip`.

# GUCs

Declare custom configuration variables with `pguana.guc` and put them in the manifest's `.gucs`. The returned type has `define()`, `get()`, and `isDefined()`; the generated `_PG_init` calls `define()` on every `.gucs` entry before the manifest's `.init` runs, so hooks and workers registered there already see the settings. `get()` reads the current backend value.

```zig
const Mode = enum { off, warn, on };
const mode_guc = pguana.guc.enumType(Mode, .{
    .name = "myext.mode",
    .short = "Example mode",
    .values = &.{ .off, .warn, .on },
    .default = .off,
});
const enabled_guc = pguana.guc.boolean(.{
    .name = "myext.enabled",
    .short = "Enable the feature",
    .default = false,
});

pub const extension = pguana.extension(.{
    .gucs = .{ .mode = mode_guc, .enabled = enabled_guc },
});

fn currentMode() Mode {
    return mode_guc.get();
}
```

`boolean`, `integer`, `real`, `string`, and `enumType` share `.name`, `.short`, `.long` (default empty), `.context` (default `.userset`; also `.internal`, `.postmaster`, `.sighup`, `.su_backend`, `.backend`, `.suset`), and `.flags` (raw PostgreSQL `GUC_*` bits, default `0`). `integer` and `real` require `.min` and `.max`; `string` defaults to empty and returns a borrowed slice from `get()`; `enumType` uses the enum tag names as the SQL setting values. Names follow PostgreSQL syntax: a segment that is a keyword such as `limit` or `verbose` needs quoting in `SET` (`SET myext."limit" = 10`). For a custom check, assign, or show hook, use `pguana.c.DefineCustom*Variable` directly.

`examples/gucs` declares one of each kind, reads them from a SQL function, and exercises both defaults and `SET`.

# WAL inspection

`pguana.wal` reads the live cluster's WAL through PostgreSQL's `XLogReader`. `pguana.wal.currentLsn()` returns the flushed WAL position (the replay position on a standby); `flushLsn()` and `replayLsn()` return the two separately. `pguana.Lsn` (`pg_lsn`) and `pguana.Xid` (`xid`) are SQL value types, so LSNs and xids can cross function and SPI boundaries.

```zig
var reader: pguana.wal.Reader = try .init(.{ .start_lsn = start_lsn });
defer reader.deinit();
while (try reader.next()) |record| {
    if (record.lsn.value >= end_lsn.value) break;
    const rmgr = record.rmgrName() orelse "unknown";
    const kind = record.recordType() orelse "";
    const desc = try record.description(pguana.allocator);
    _ = desc;
    _ = rmgr;
    _ = kind;
}
```

`Reader.init` takes `.start_lsn` and `.mode`: `.available` (default) stops at the end of WAL that exists now and returns `null`; `.wait` blocks for future WAL. The reader owns a child memory context and must be deinitialized before that context resets. `seek(lsn)` positions at the first valid record at or after `lsn`. A `Record` borrows the reader until the next `next`, `seek`, or `deinit`.

A record exposes `lsn`, `end_lsn`, `prev_lsn`, `total_len`, `xid`, `rmid`, `info`, `origin_id`, `top_level_xid`, and `main_data`. `blocks()` yields each in-use `BlockRef`: its `id`, `locator`, `fork`, `blockno`, `flags`, image and data presence, `Image` metadata (`len`, `hole_offset`, `hole_length`, `hasHole()`, `compression()`), and borrowed `data`. `restoreImage(block_id, &page)` restores a full-page image into a `[page_size]u8`. `rmgrName()` returns null for unknown or custom resource managers; `recordType()` returns `rm_identify` and `description(allocator)` copies `rm_desc` output into `allocator` using a temporary context.

Reading WAL does not reserve it: checkpoints can recycle segments while a reader is positioned in them. Use a replication slot for durable consumption. In SQL, a `pguana.Table` function over `Reader` produces an inspection function like `pg_walinspect`; restrict EXECUTE with a `.sql` block when the function should not be public. The [WAL inspection example](https://github.com/baskingspot/pguana/tree/main/examples/walinspect) shows `wal_current_lsn()` and `wal_records(start_lsn, end_lsn)`.

# Logical decoding

A logical decoding output plugin is declared in the extension manifest with `.output_plugin = pguana.logical.outputPlugin(State, .{ ... })`. The plugin's name is the shared library base name, normally the extension name. The manifest exports `_PG_output_plugin_init`; the extension may also declare functions and SQL.

```zig
const State = struct { include_xids: bool };

pub const extension = pguana.extension(.{
    .output_plugin = pguana.logical.outputPlugin(State, .{
        .startup = onStartup,
        .begin = onBegin,
        .change = onChange,
        .commit = onCommit,
        .message = onMessage,
    }),
});

fn onStartup(
    ctx: *pguana.logical.Context,
    options: *pguana.logical.OutputOptions,
    is_init: bool,
) !State {
    if (is_init) {
        options.output_type = .textual;
        return .{ .include_xids = true };
    }
    const opts = ctx.options();
    try opts.rejectUnknown(&.{"include-xids"});
    const include_xids = try opts.getBool("include-xids", true);
    options.output_type = .textual;
    return .{ .include_xids = include_xids };
}

fn onBegin(state: *State, ctx: *pguana.logical.Context, txn: pguana.logical.Transaction) !void {
    if (state.include_xids) {
        try ctx.emitFmt("BEGIN {d}", .{txn.xid().value});
    } else {
        try ctx.emit("BEGIN");
    }
}

fn onCommit(
    state: *State,
    ctx: *pguana.logical.Context,
    txn: pguana.logical.Transaction,
    commit_lsn: pguana.Lsn,
) !void {
    _ = state;
    _ = txn;
    _ = commit_lsn;
    try ctx.emit("COMMIT");
}
```

`startup` runs once when a slot is created (`is_init = true`, with no options) and again at each decode start (`is_init = false`, with the slot options). It returns the state value; pguana allocates it in the decoding context and passes `*State` to the other callbacks. `.begin`, `.change`, and `.commit` are required; `.truncate`, `.message`, `.skip_origin`, and `.shutdown` are optional. Callback error unions propagate as PostgreSQL errors at the boundary; callbacks that return nothing may use `pguana.err.fail`. `.skip_origin(state, ctx, origin_id) bool` returns true to skip changes from that replication origin. Streaming and two-phase callbacks are not part of the API yet.

`OutputOptions` sets `output_type` (`.binary` by default, or `.textual`) and `receive_rewrites`. `Context` exposes `options()`, `slotName()`, `memoryContext()`, `allocator()` (pinned to the decoding context), and output methods: `prepareWrite(last_write)`, `append(bytes)`, `appendByte`, `appendFmt`, `write(last_write)`, and the single-write `emit(bytes)` and `emitFmt(fmt, args)`. Only call write methods from writable callbacks (`begin`, `change`, `truncate`, `commit`, `message`); one `write` becomes one output row in `pg_logical_slot_get_changes` or one `pg_recvlogical` frame.

`pguana.allocator` inside a callback is a per-callback context that is reset after the callback; use `ctx.allocator()` for data that must outlive it. `Options` reads the slot options: `get(name)`, `getString`, `getBool` (booleans use PostgreSQL's `true`/`false`, `on`/`off`, `yes`/`no`, `1`/`0`; a bare option means true), `getInt`, `rejectUnknown(allowed)`, and `iterator()`. Repeated names use the last value.

- `Transaction`: `xid()`, `topLevelXid()`, `gid()`, `firstLsn()`, `finalLsn()`, `endLsn()`, `originId()`, `originLsn()`, `xactTime()`, `private()`/`setPrivate()`.
- `Relation`: `oid()`, `relNumber()`, `name()`, `namespaceOid()`, `schemaName()`, `columnCount()`, `columnName(col)`, `columnType(col)`, `isRewrite()`.
- `Tuple`: `get(T, col)`, `getByName`, `columnText(col)`, `columnCount()`, `columnName(col)`, `isNull(col)`, `isUnchangedToast(col)`. `columnText` returns text from the type's output function in the current memory context. An unchanged on-disk TOAST column raises `feature_not_supported`.
- `Change`: `kind()` (`.insert`, `.update`, `.delete`), `lsn()`, `originId()`, `oldTuple()`, `newTuple()`, `relationLocator()`, `truncateInfo()`. An UPDATE that changes no replica-identity column has no old tuple unless the table uses `REPLICA IDENTITY FULL`.
- `Message`: `lsn`, `transactional`, `prefix`, `payload` (length-delimited bytes), and `txn`.
- `TruncateInfo`: `cascade()`, `restartSequences()`.

To run a plugin, the server needs `wal_level = logical`, and PostgreSQL 18 and 19 require the plugin name in `output_plugin_libraries` (the default is `'pgoutput, test_decoding'`). Put those lines in `.postgresql_conf` for in-backend tests, in `tests/regress/postgresql.conf` for regression tests, and in the project-root `postgresql.conf` for the dev cluster. Use PostgreSQL's slot functions or `pg_recvlogical`:

```sql
SELECT pg_create_logical_replication_slot('notes_slot', 'logical');
SELECT lsn, xid, data FROM pg_logical_slot_get_changes('notes_slot', NULL, NULL, 'include-xids', '0');
SELECT data FROM pg_logical_slot_get_binary_changes('notes_slot', NULL, NULL, 'format', 'binary');
SELECT pg_drop_replication_slot('notes_slot') IS NOT NULL;
```

`pg_logical_slot_peek_changes` does not consume changes. A thin SQL wrapper over a slot function should revoke EXECUTE from PUBLIC in a `.sql` block when only a role should read changes. The [logical example](https://github.com/baskingspot/pguana/tree/main/examples/logical) declares a plugin with `.sql` bootstrap tables, in-backend tests, and a regression suite.

# C API and hooks

`pguana.c` is the PostgreSQL server header surface, translated at build time from the headers the extension is compiled against (18 or 19). It is the escape hatch for APIs without a wrapper yet; treat every use in extension code as an API gap.

## Hooks

Install the common hooks from `_PG_init` with the typed wrappers. Call `args.next()` to forward to the previous hook (or, for `process_utility`, PostgreSQL's `standard_ProcessUtility` when no previous hook exists):

```zig
.init = init,

fn init() void {
    pguana.hooks.process_utility.set(processUtilityHook);
    pguana.hooks.post_parse_analyze.set(postParseAnalyzeHook);
}

fn processUtilityHook(args: pguana.hooks.process_utility.Args) void {
    if (args.isTruncate() and !args.isSuperuser()) {
        // raise an error or handle the statement
    }
    args.next();
}

fn postParseAnalyzeHook(args: pguana.hooks.post_parse_analyze.Args) void {
    if (args.isDelete() and !args.hasWhereClause()) {
        // raise an error or handle the query
    }
    args.next();
}
```

`process_utility.Args` exposes the hook arguments (`pstmt`, `query_string`, `read_only_tree`, `context`, `params_list`, `query_env`, `dest`, `completion_tag`) and helpers `isTruncate`, `isSuperuser`, and `next`. `post_parse_analyze.Args` exposes `pstate`, `query`, `jstate`, `isDelete`, `hasWhereClause`, and `next`. Call `.remove()` to restore the previous hook.

For other hook globals, `pguana.hookFn(HookType)` turns an optional hook pointer type into its function type so parameter types can be read with `@typeInfo`. A hook callback returns nothing, so raise with `pguana.err.fail(.raise_exception, "message", .{})` (or `pguana.err.rethrow(pguana.err.raise(...))`). Fixed-size C string buffers use `pguana.print(buf, text)`, a `std.mem.printSentinel(..., 0)` shorthand.

# Background workers

A background worker registers from `_PG_init`, loaded through `shared_preload_libraries`:

```zig
.init = init,
.exports = .{
    .worker_main = pguana.bgworker.main(workerMain),
},

fn init() !void {
    pguana.bgworker.requirePreload("myext");
    try pguana.bgworker.register(.{
        .name = "myext worker",
        .library_name = "myext",
        .function_name = "worker_main",
        .main_arg = 42,
    });
}

fn workerMain(arg: i32) !void {
    _ = arg;
    try pguana.bgworker.connect("postgres", null);
    while (true) {
        pguana.bgworker.wait(100);
        pguana.txn.transaction(tick) catch {
            pguana.log.warning("worker tick failed: {s}", .{pguana.err.current().message});
            pguana.err.clear();
        };
    }
}

fn tick() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO log (note) VALUES ($1)", .{"tick"});
}
```

`_PG_init` may return `!void`; call `requirePreload` first, then install hooks and register the worker. `pguana.bgworker.register` takes an options struct with `name`, `worker_type` (defaults to the name), `library_name`, `function_name`, `start_time` (`.recovery_finished` or `.consistent_state`), `restart_time`, `main_arg`, `shared_memory`, `database_connection`, and `notify_pid`. The exported entry point is `pguana.bgworker.main(fn)`; the function takes no parameters or one `i32` (the `main_arg`), and returns `void` or `!void`. `pguana.bgworker.connect` unblocks signals and opens the database connection. `pguana.bgworker.wait(timeout_ms)` waits on the worker latch, handles configuration reload and pending interrupts, and resets the latch when it fires. `pguana.bgworker.sleep(microseconds)` sleeps in worker and test loops.

The worker connects to the database named in `pguana.bgworker.connect`. In-backend test clusters use the `postgres` database; the dev cluster's extension database is `<name>_dev`, so point the worker at that database when its table lives there. If one binary must serve both, choose the database from an extension setting or build option rather than editing the constant per run. For tests, `.postgresql_conf = &.{"shared_preload_libraries = 'myext'"}` supplies the cluster setting; for the dev cluster, put the same line in the project-root `postgresql.conf`. If a worker needs a direct PostgreSQL facility with no wrapper, `pguana.c` and `pguana.guard.call` remain available.

# Tests and benchmarks

In-backend cases live in `pguana.tests` in `src/root.zig`. Each case runs in its own transaction against an ephemeral PostgreSQL cluster:

```zig
pub const tests = pguana.tests(.{
    .setup = setupOnce,
    .postgresql_conf = &.{"shared_preload_libraries = 'myext'"},
    .cases = .{
        pguana.case("greets", testGreet, .{}),
        pguana.case("rejects empty", testEmpty, .{
            .expect_error = .{
                .sqlstate = .invalid_parameter_value,
                .message_contains = "empty",
            },
        }),
    },
});
```

A case is a function returning `!void`. The runner starts an ephemeral PostgreSQL cluster for the test run using the binaries from the selected `pg_config` (`PG_CONFIG` or `-Dpg-config`; 18 or 19), creates the extension, calls `.setup` once when present, and runs each case in its own transaction that is rolled back at the end. The ephemeral cluster lives in a temporary directory with its own port and socket; its log is captured and shown in failure output, and `.postgresql_conf` lines are written into that cluster's configuration. Cases do not see each other's writes; `.setup` runs in its own autocommit statement, so its writes persist for every case. A case calls the extension through SQL with SPI:

```zig
fn setupOnce() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO notes (body) VALUES ($1)", .{"seeded"});
}

fn testGreet() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const got = (try conn.queryOne([]const u8, "SELECT greet($1)", .{"Zig"})) orelse
        return error.MissingRow;
    try std.testing.expectEqualStrings("Hello, Zig!", got);
}
```

A case transaction is rolled back, so a separate background worker cannot see rows a case inserts. Seed rows that a worker must process in `.setup` (its writes commit), then poll in the case with `freshSnapshot` and read-write helpers:

```zig
var attempts: usize = 0;
while (attempts < 100) : (attempts += 1) {
    var snapshot = pguana.txn.freshSnapshot();
    defer snapshot.end();
    const state = (try conn.execRowsOne([]const u8, "SELECT state FROM jobs WHERE id = $1", .{id})) orelse "";
    if (std.mem.eql(u8, state, "done")) return;
    pguana.bgworker.sleep(50_000);
}
return error.WorkerNeverRan;
```

A case that writes and then reads in the same transaction must use the read-write helpers, because a read-only query keeps the statement's snapshot:

```zig
const id = (try conn.execRowsOne(i64, "INSERT INTO notes (body) VALUES ($1) RETURNING id", .{"x"})).?;
const body = (try conn.execRowsOne([]const u8, "SELECT body FROM notes WHERE id = $1", .{id})).?;
```

`.expect_error` checks the SQLSTATE and a substring of the message; without it, any error fails the case. When a case fails, the runner prints the case name and the backend output captured from the cluster log; a `std.testing` assertion failure is reported as a test assertion failure instead of a SQLSTATE. Ordinary Zig `test` blocks in `src/root.zig` run as host tests under the same `zig build test`; Zig prints the host test summary first, then the in-backend cases print the `pguana:` summary.

Regression tests are SQL files in `tests/regress/sql/<name>.sql`, compared against `tests/regress/expected/<name>.out` using `psql` output. The runner creates the extension before it runs each SQL file, so do not put `CREATE EXTENSION` in the file. To add server settings for the regression cluster (for example `shared_preload_libraries = 'myext'`), create `tests/regress/postgresql.conf`; pguana appends its lines to the ephemeral cluster's configuration. `psql` runs with `ON_ERROR_STOP=1`, so an error ends the file: put expected errors last or in their own file. `zig build regress` runs them, `zig build regress -- --add <name>` writes expected output for a new file, `zig build regress -- --auto` refreshes expected output for failing tests and exits 0, and `--filter SUB` selects tests by name. `--add` captures the exact psql output, including any `ERROR:` lines; inspect the file it writes. Error output records the relative `sql/<name>.sql` path and line number from psql, so moving or renaming an error test requires refreshing its expected file. Expected files use psql's default verbosity, which omits the SQLSTATE; add `\set VERBOSITY verbose` at the top of a SQL file if you want SQLSTATE codes in the captured output. With no SQL files under `tests/regress/sql`, `zig build regress` prints a message and exits 0.

Benchmark rows are declared in `.benchmarks` with `pguana.benchmark(name, fn)` and run inside a real backend:

```zig
fn benchAdd(b: *pguana.Bench) void {
    var sink: i64 = 0;
    defer b.keepAlive(sink);
    while (b.loop()) {
        sink +%= add(2, 3);
    }
}

pub const tests = pguana.tests(.{
    .cases = .{},
    .benchmarks = .{
        pguana.benchmark("AddCall", benchAdd),
    },
});
```

`zig build bench` (or `just bench` in this repo) runs the rows and prints Go benchmark lines for `benchstat`; `--filter`, `--count`, and `--benchtime` control the run. A row's loop body runs `b.n` times inside one backend call and `b.keepAlive` keeps the result from being optimized away.

# Packaging and install

`zig build package` stages the install tree under `dist/<name>-<version>/` with `lib/` and `share/extension/`, and writes `dist/<name>-<version>.tar.gz`. The tarball contains the shared library, the control file, the generated extension SQL, and any upgrade scripts from `sql/`. The staged and installed control file sets `module_pathname = '$libdir/<name>'`, so PostgreSQL finds the library in its own `lib` directory. Dev and test clusters keep the bare library name because they search the build output through `dynamic_library_path`.

Upgrade scripts are ordinary PostgreSQL scripts in `sql/`, named `<name>--<old>--<new>.sql`, for example `sql/greeting--0.1.0--0.1.1.sql`. They are installed beside the control file and run by `ALTER EXTENSION greeting UPDATE TO '0.1.1'`.

`zig build install-pg` copies the built library and extension files into the `pg_config` prefix. To stage them under another directory, pass `--destdir`:

```sh
zig build install-pg -- --destdir /tmp/greeting-install
```

`--destdir` prepends that directory to the full `pg_config` paths, so the library lands under `DIR` + `pg_config --pkglibdir` and the extension files under `DIR` + `pg_config --sharedir` + `/extension`. `--destdir` may be absolute or relative to the current directory. When the destination cannot be created or written, the command names the paths it tried and suggests `--destdir` or a writable `PG_CONFIG`.

# Limits

Not implemented:

- Windows support: pguana targets Unix-like systems.
