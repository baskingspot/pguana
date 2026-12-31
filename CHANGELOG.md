# Changelog

All notable changes to pguana are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `pguana.extension` and `pguana.function`: comptime manifest, argument names, defaults, volatility, parallel safety, STRICT inference, generated `CREATE FUNCTION` SQL, and the C ABI symbol exports.
- `pguana.raw`, `pguana.guard.call`, and the C shim: PostgreSQL 18 headers translated at build time and a setjmp guard that turns `ereport(ERROR)` into a Zig error.
- `pguana.allocator`, a singleton over `CurrentMemoryContext` like `std.heap.c_allocator`, using the NO_OOM palloc paths, plus memory context helpers.
- `pguana.err.raise` and `raiseFmt`, taking any `pg.sqlstate.SqlState` code, with the per-backend error slot; a panic handler that reports to PostgreSQL instead of aborting the backend.
- Scalar types: `Uuid`, `Date`, `Time`, `TimeTz`, `Timestamp`, `TimestampTz`, `Interval`, `Oid`, `Name`, `Char`, `Json`, `Jsonb`, `Numeric`.
- Custom types in the manifest `.types`: `pguana.enumType`, `pguana.composite`, `pguana.base`, and `pguana.alias`, with generated DDL and SQL type OID resolution.
- Triggers: `pguana.Trigger` (injected parameter), `TriggerTuple`, and `TriggerResult`.
- `pguana.sql` blocks in the manifest, with `.bootstrap`, and `_PG_init` through `.init`.
- `pguana.txn.subtransaction(fn)`.
- `pguana.spi`: connect/finish, typed parameters and `pguana.param`, `query`, `exec`, `execRows`, `queryAs`, `prepare`, `row.get`, `row.getByName`, `row.borrow`, `row.borrowByName`.
- `pguana.tests` and `pguana.case` with the generated `pguana_test` schema and in-backend runner.
- The `pguana` command on `baskingspot/cli` and `baskingspot/pg`: `run`, `test`, `regress`, `start`, `stop`, `status`, `install`.
- The build helper `pguana.build.extension` and its `zig build` steps: default install into `zig-out`, `schema`, `test`, `run`, `regress`, `start`/`stop`/`status`, `install-pg`.
- Arrays: `[]const T` and `[]const ?T` arguments and results for the built-in scalar element types.
- `pguana.SetOf(T)` for `RETURNS SETOF` and `pguana.Table(Row)` for `RETURNS TABLE`, from a slice or an iterator.
- `examples/hello`, the reference extension and end-to-end test; pgrx-shaped examples `examples/strings`, `examples/arrays`, `examples/srf`, `examples/errors`, `examples/custom_types`, `examples/operators`, `examples/spi`, `examples/triggers`, `examples/hooks`, and the `examples/audit` trigger plus SPI demo.
- Ephemeral test and regression clusters put their socket directory under `$TMPDIR` instead of the checkout, so long paths no longer hit the 107-byte Unix socket limit.
- Control files escape single quotes in the extension comment.
- `translate_c` and its `aro` dependency come from `baskingspot/translate-c` and `baskingspot/arocc`, copies of the upstream codeberg revisions, so CI does not depend on codeberg.org.
- PostgreSQL 18 and `pg_config` in the Nix dev shell.
