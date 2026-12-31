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
  parallel safety, STRICT inference, and generated `CREATE FUNCTION` SQL.
- `pguana.raw`: PostgreSQL 18 server headers translated at build time.
  `pguana.guard.call` runs a fallible C call with a PostgreSQL exception frame
  so errors unwind as Zig errors.
- `pguana.allocator()`: a `std.mem.Allocator` over `CurrentMemoryContext`,
  using the NO_OOM palloc paths.
- `pguana.err.raise` and `raiseFmt`: SQLSTATE, message, detail, and hint
  carried through a Zig error return and re-raised at the boundary. The code
  type is `pg.sqlstate.SqlState` (`pguana.err.Code`).
- `pguana.spi`: guarded connect and finish, typed bind parameters, `query`,
  `exec`, `queryAs`, `row.get`, and `row.getByName`.
- `pguana.tests` and `pguana.case`: in-backend tests, one transaction per
  case, with expected errors.
- The `pguana` command, built on baskingspot/cli and talking to PostgreSQL
  through baskingspot/pg. The build helper wires it to the steps `zig build
  test`, `run`, `regress`, `start`, `stop`, `status`, and `install-pg`.

Not implemented yet: custom types, arrays, set-returning functions, triggers,
aggregates, operators, casts, background workers, prepared statements, cursors,
migrations, and packaging.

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

The example extension lives in `examples/hello/src/root.zig`.

## Work on it

Direnv loads the dev shell, and `just ci` runs what CI runs: the library and
CLI tests, the example's host and in-backend tests, the regression suite, and
lint. Without Nix, `zig build test` and `cd examples/hello && zig build test`
work with Zig 0.17 and `pg_config` on `PATH`.

## License

MIT. See `LICENSE`.
