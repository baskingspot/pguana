# pguana

A toolkit for writing PostgreSQL extensions in Zig, with pgrx's ergonomics.

Postgres extensions are mostly calls into Postgres C APIs behind a thin
boundary, and Zig calls those APIs directly: the headers that compile the
extension define the bindings, and comptime stands in for the macro layer pgrx
builds on Rust. You write ordinary Zig functions, declare them in one comptime
manifest, and `zig build` produces the shared library, the control file, and
the SQL. Tests run inside a real PostgreSQL backend.

This project is incubating. It is a proof of concept: the API will change.

## What works

- `pguana.extension` and `pguana.function`: arg names, defaults, volatility,
  parallel safety, STRICT inference, `_PG_init` via `.init`, raw SQL blocks via
  `.sql` (with `.bootstrap`), and generated `CREATE FUNCTION` SQL.
- Types: `bool`, `i16`, `i32`, `i64`, `f32`, `f64`, `[]const u8` (text),
  `pguana.Text`, `pguana.Bytea`, `pguana.Uuid`, `pguana.Date`, `Time`,
  `TimeTz`, `Timestamp`, `TimestampTz`, `Interval`, `Oid`, `Name`, `Char`,
  `Json`, `Jsonb`, `Numeric`, `?T`, copied arrays `[]const T` and
  `[]const ?T`, `pguana.SetOf(T)` (`RETURNS SETOF`) and `pguana.Table(Row)`
  (`RETURNS TABLE`).
- Custom types in the manifest's `.types`: `pguana.enumType(T, .{})`,
  `pguana.composite(T, .{})`, `pguana.base(T, .{ .encode, .decode })`, and
  `pguana.alias(T, .{ .sql, .parse, .format })`, with DDL generation.
- Triggers: `pguana.Trigger`, `TriggerTuple`, and `TriggerResult` with an
  injected `pguana.Trigger` parameter. `TriggerTuple` reads and writes columns
  by index or name, and exposes `columnCount`, `columnName`, and `columnText`
  for row introspection.
- `pguana.raw`: PostgreSQL 18 server headers translated at build time.
  `pguana.guard.call` runs a fallible C call with a PostgreSQL exception frame
  so errors unwind as Zig errors; hooks register through `_PG_init`.
- `pguana.allocator`: a singleton `std.mem.Allocator` over
  `CurrentMemoryContext` using the NO_OOM palloc paths.
- `pguana.err.raise` and `raiseFmt`: SQLSTATE, message, detail, and hint
  carried through a Zig error return and re-raised at the boundary. The code
  type is `pg.sqlstate.SqlState`. Functions return ordinary `!T` error unions;
  any error becomes a PostgreSQL error at the boundary.
- `pguana.spi`: guarded connect and finish, typed bind parameters and
  `pguana.param`, `query`, `queryOne`, `queryAs`, `exec`, `execRows`,
  `execRowsOne`, `execRowsAs`, `prepare` with `Stmt.queryOne`/`queryAs`,
  `openCursor` with `Cursor.fetch`, `row.get` and `row.getByName` (copied),
  `row.borrow` and `borrowByName`.
- `pguana.txn.subtransaction(fn)` for work that rolls back without aborting
  the outer transaction; `pguana.txn.transaction(fn)` for a top-level
  transaction with a snapshot (background workers), and
  `pguana.txn.freshSnapshot()` to push a new READ COMMITTED snapshot.
- `pguana.bgworker.requirePreload` and `pguana.bgworker.wait` for background
  worker registration and latch loops; `pguana.hookFn` extracts the callback
  type from a PostgreSQL hook global; `pguana.cstr.copy` writes a fixed-size C
  string buffer with `std.mem.printSentinel` and raises `name_too_long` on
  overflow instead of truncating.
- `pguana.tests` and `pguana.case`: in-backend tests, one transaction per
  case, with expected errors, an optional `.setup` hook, and
  `.postgresql_conf` lines for the ephemeral cluster. `.benchmarks` declares
  in-backend benchmark rows (`pguana.benchmark` and `pguana.Bench`).
- The `pguana` command, built on baskingspot/cli and talking to PostgreSQL
  through baskingspot/pg. The build helper wires it to the steps `zig build
  test`, `bench`, `run`, `regress`, `start`, `stop`, `status`, `package`, and
  `install-pg`.
- Upgrade scripts in `sql/` are installed beside the extension script;
  `zig build package` stages `dist/<name>-<version>/` and a tarball of it.
- Extra C symbols for callbacks PostgreSQL looks up by name (background worker
  entry points) via `.exports` and `pguana.symbol(fn)`.

Operators, casts, and aggregates are declared in `.sql` blocks over generated
functions and custom types.

Not implemented yet: custom scan/executor nodes and WAL decoding.

## Requirements

Zig 0.17 and a PostgreSQL 18 server install with `pg_config` on `PATH`, in
`PG_CONFIG`, or passed as `-Dpg-config=PATH`. Nix is not required; the repo's
dev shell provides Zig and PostgreSQL 18 through Nix (`direnv allow`).

## Try the example

```sh
cd examples/hello
zig build schema       # print the generated SQL
zig build run          # dev cluster in .pguana, CREATE EXTENSION, psql
# SELECT hello(); SELECT count_chars('banana', 'a'); SELECT spi_count('banana', 'a');
zig build test         # host tests and in-backend tests in a fresh cluster
zig build regress      # SQL regression tests from tests/regress
```

Examples are the end-to-end tests: `hello` (scalars, SPI, errors),
`strings` and `srf` (text, arrays, set-returning functions), `arrays`,
`errors` (details, hints, panics), `custom_types` (enum, composite, base,
alias, scalars), `operators` (operator, cast, aggregate), `spi` (queries,
parameters, prepared statements, cursors, subtransactions), `triggers`,
`hooks` (`_PG_init` hooks), `bgworker` (a background worker registered in
`_PG_init`), `audit` (a trigger plus SPI audit log), and `bench` (in-backend
benchmark rows; `just bench`).

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs: the library and
CLI tests, every example's host and in-backend tests, every regression suite,
and lint. Without Nix, `zig build test` and `cd examples/hello && zig build
test` work with Zig 0.17 and `pg_config` on `PATH`.

## License

MIT. See `LICENSE`.
