# Changelog

All notable changes to pguana are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- `pguana.extension` and `pguana.function`: comptime manifest, argument names, defaults, volatility, parallel safety, STRICT inference, generated `CREATE FUNCTION` SQL, and the C ABI symbol exports.
- `pguana.raw`, `pguana.guard.call`, and the C shim: PostgreSQL 18 headers translated at build time and a setjmp guard that turns `ereport(ERROR)` into a Zig error.
- `pguana.allocator()` over `CurrentMemoryContext` using the NO_OOM palloc paths, plus memory context helpers.
- `pguana.err.raise` and `raiseFmt`, taking any `pg.sqlstate.SqlState` code, with the per-backend error slot; a panic handler that reports to PostgreSQL instead of aborting the backend.
- `pguana.spi`: connect/finish, typed parameters, `query`, `exec`, `queryAs`, `row.get`, `row.getByName`.
- `pguana.tests` and `pguana.case` with the generated `pguana_test` schema and in-backend runner.
- The `pguana` command on `baskingspot/cli` and `baskingspot/pg`: `run`, `test`, `regress`, `start`, `stop`, `status`, `install`.
- The build helper `pguana.build.extension` and its `zig build` steps: default install into `zig-out`, `schema`, `test`, `run`, `regress`, `start`/`stop`/`status`, `install-pg`.
- `examples/hello`, the reference extension and end-to-end test.
- `translate_c` and its `aro` dependency come from `baskingspot/translate-c` and `baskingspot/arocc`, copies of the upstream codeberg revisions, so CI does not depend on codeberg.org.
- PostgreSQL 18 and `pg_config` in the Nix dev shell.
