# Changelog

All notable changes to pguana are recorded here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Changed

- `MemoryContext` now wraps the Postgres pointer. Replace `palloc.createContext(name)` with `try MemoryContext.init(name, .{})`, `currentContext()` with `MemoryContext.current()`, and `contextAllocator(ctx)` with `ctx.allocator()`. Use `ctx.switchTo()`, `ctx.reset()`, and `ctx.deinit()` for the context lifecycle.

### Added

- Inspect `CREATE EXTENSION`, `ALTER EXTENSION`, `ALTER EXTENSION ADD/DROP`, `ALTER OWNER` and `ALTER SET SCHEMA` parse trees with typed statement wrappers and a shared `pguana.ObjectRef` (`pguana.ObjectType`, `pguana.ObjectWithArgs`, `pguana.RoleSpec`, `pguana.ExtensionAction`, and single-name `pguana.NameParts`) without resolving catalog OIDs.
- Inspect PostgreSQL `DefElem` option lists with `pguana.DefElem`, `pguana.StatementOptions`, `pguana.NameParts`, and `pguana.TypeName`. `DefElem` exposes names, optional SET/ADD/DROP action, location, and checked `string()`, `boolean()`, `typeName()`, and `qualifiedName()` argument accessors with PostgreSQL `defGet*` semantics; `CopyStmt.options()`, `CreateFunctionStmt.options()`, `AlterFunctionStmt.actions()`, `DefineStmt.definition()`, `AlterForeignServerStmt.options()`, and `CreateStmt.options()` return the shared checked view.
- Resolve schema and relation names with `pguana.QualifiedName`, `pguana.searchPath` and `pguana.RangeVar`. Use `RangeVar.resolve` with a `pguana.LockMode` to lock the relation.

- Inspect utility statements with `args.statement()` and `Query.utility()`. `CopyStmt.endpoint()` distinguishes clients, files and programs. `ExecuteStmt.resolve()` returns an analyzed expression. Use `CopyStmt.resolveWhere()` to analyze a filter against the target table.

- `pguana.currentError().sqlstate` returns `?SqlState`. Compare it with `.unique_violation` or use `pguana.consumeError(e, .unique_violation)` to match and clear a recoverable error.
- Read system catalogs with `pguana.lookupSysCache`, `Relation.catalogScan` and `Relation.catalogScanBy`. The compiler checks the key types and count. Tuple reads check column types.

- `pguana.TypeOid`, named built-in PostgreSQL type OIDs (including `event_trigger`) with `toOid()`/`fromOid()` conversion to the general `pguana.Oid`; `Oid` keeps `.value` and gains `Oid.invalid` and `isValid()`. Custom type OIDs round-trip through SQL and SPI. `AnyElement.typeOid()`, `AnyArray.elementOid()` and `logical.Relation.columnType()` return `TypeOid`. `FnCall.collation()` returns `Oid`.
- `pguana.parse.raw(sql)` for guarded raw SQL parsing, `pguana.List(T)` for borrowed typed PostgreSQL lists, and `pguana.nodes` with `NodeTag`, `Node.tag()`/`cast()`, and typed `RawStmt`, `UpdateStmt`, `DeleteStmt`, and `SelectStmt` wrappers. Parse errors return `error.PgError` without poisoning; query cancellation stays fatal. `pguana.hooks.UtilityTag` is now an alias for `pguana.NodeTag`.
- Inspect analyzed expressions with `args.analyzedQuery()` and `Query.walk`. Use `Node.expression()` for result types and `Node.callExpression()` for procedure inputs. Read routine, operator and collation IDs from `Node` and typed literals from `Constant`. Use `args.nextGuarded()` when a hook must run cleanup after a Postgres error.

- `pguana.role` for read-only role queries: `currentUser`/`currentUserId`, `sessionUser`/`sessionUserId`, `authenticatedUser`/`authenticatedUserId`, `outerUserId`, `findByName`/`findByOid` returning null without a pending error when a role is missing, `oidFromName`/`nameFromOid` raising `undefined_object` for a missing role, `hasRole`/`currentHasRole` for `pg_has_role`-style `member`, `usage`, `set`, and `admin` checks, `canSetRole`, `setRoleId`/`isSetRoleActive`, and `isSuperuser`/`isSuperuserRole`.
- `nix flake init -t github:baskingspot/pguana` creates the starter with optional development shells for PostgreSQL 18 and 19.
- Install the optional agent skill for PostgreSQL extensions with `npx skills add baskingspot/pguana`.
- A minimal starter project in `starter/` with a valid `build.zig.zon` fingerprint, `greet(text)` returning `text`, and an in-backend SPI test. Extract it from the repository tarball into an empty directory, add pguana with `zig fetch --save`, then run `zig build test` and `zig build run -- -c "SELECT greet('Zig')"`.
- `pguana.extension` and `pguana.function`: comptime manifest, argument names, defaults, volatility, parallel safety, STRICT inference, generated `CREATE FUNCTION` SQL, and the C ABI symbol exports.
- `pguana.c`, `pguana.guard.call`, and the C shim: PostgreSQL 18 and 19 headers translated at build time and a setjmp guard that turns `ereport(ERROR)` into a Zig error. Caught errors poison the transaction until a subtransaction rollback; `pguana.guard.callRecoverable` is for read-only parse errors that can be recovered without poisoning.
- Hot-path guard elision for pure datum encode/decode and text conversion, with a non-OOM text allocation and an inlined success-boundary check, bringing the extension wrapper to parity with a C baseline.
- PostgreSQL 18 and 19 support from one source tree: `pg_config` selects the major (`PG_CONFIG` or `-Dpg-config`), the build cache invalidates when that selection changes, and shim helpers isolate PG19 tuple/macro differences. The flake adds a `pg19` shell and CI runs `just ci` in both shells.
- `pguana.allocator`, a singleton over `CurrentMemoryContext` like `std.heap.c_allocator`, with the NO_OOM palloc paths.
- `pguana.raise` and `raiseFmt`, taking any `pguana.SqlState` code, with the per-backend error slot; `pguana.fail`/`failFmt` for callbacks that return void; `pguana.log.debug`/`log`/`notice`/`warning` for server log output; the generated library entry installs `pguana.log.logFn` as `std_options.logFn`, mapping `std.log` to PostgreSQL log levels (`err`/`warn` to WARNING, `info` to LOG, `debug` to DEBUG1); a panic handler that reports to PostgreSQL instead of aborting the backend.
- Scalar types: `Uuid`, `Date`, `Time`, `TimeTz`, `Timestamp`, `TimestampTz`, `Interval`, `Oid`, `Name` (`fromBytes` raises `name_too_long` past 63 bytes), `Char`, `Json`, `Jsonb`, `Numeric`, `Lsn` (`pg_lsn`, with `format` and `parse`), and `Xid` (`xid`).
- `pguana.wal`: live-cluster WAL reading through `XLogReader`. `Reader.init`/`deinit`/`seek`/`next`/`currentLsn`, record header fields and `main_data`, block references and image metadata, `restoreImage`, `rmgrName`, `recordType`, and `description`; `currentLsn`, `flushLsn`, and `replayLsn` helpers.
- `pguana.logical`: logical decoding output plugins in the manifest `.output_plugin = pguana.logical.outputPlugin(State, .{...})`, exporting `_PG_output_plugin_init`. Startup, begin, change, commit, optional truncate/message/skip_origin/shutdown callbacks; `Context` output writing and options, `Transaction`, `Relation`, `Tuple`, `Change`, `TruncateInfo`, and `Message`.
- Examples `examples/walinspect` (SQL WAL inspection functions over `pguana.wal`) and `examples/logical` (an output plugin with in-backend and regression tests).
- Custom types in the manifest `.types`: `pguana.enumType`, `pguana.composite`, `pguana.base`, and `pguana.alias`, with generated DDL and SQL type OID resolution. Generated type DDL runs before `.bootstrap` SQL blocks, and `extension.Registry` enables custom types in SPI through `pguana.spi.connectWith`.
- Triggers: `pguana.Trigger` (injected parameter), `TriggerTuple`, and `TriggerResult`.
- `pguana.guc`: typed custom GUC declarations (`boolean`, `integer`, `real`, `string`, `enumType`) with `define()`/`get()`; manifest `.gucs` registers them in the generated `_PG_init` before `.init` runs. `examples/gucs` covers defaults, `SET`, and enum validation.
- `pguana.guc.get(T, name)` reads an existing PostgreSQL setting as `bool`, `i32`, `f64`, or `[]const u8`; `pguana.GucScope` overrides settings at a nested GUC level and restores them on `end()`, including on error unwinding.
- `pguana.sql` blocks in the manifest, with `.bootstrap`, and `_PG_init` through `.init`.
- `pguana.subtransaction(fn)`.
- `pguana.spi`: connect/finish, `connectWith(extension.Registry)` for custom types, typed parameters and `pguana.param`, `query`, `queryOne`, `exec`, `execRows`, `execRowsOne`, `queryAs`, `execRowsAs`, `prepare` with `Stmt.queryOne`, `openCursor` with `Cursor.fetch`, `row.get`, `row.getByName` (a NULL column raises `null_value_not_allowed` unless the type is optional; an unknown column name raises `undefined_column`), `row.borrow`, `row.borrowByName`. Optional function parameters such as `?[]const u8` decode NULL as `null`.
- `TriggerTuple.columnCount`, `columnName`, `columnText`, and `setNullByName` for row introspection.
- `pguana.transaction(fn)` for top-level transactions in background workers, and `pguana.freshSnapshot()`.
- `pguana.hooks.process_utility` and `pguana.hooks.post_parse_analyze` typed hook wrappers with chaining, plus `pguana.hookFn` for other hook globals.
- `pguana.hooks.fmgr.set` and `.remove` wrap `needs_fmgr_hook` and `fmgr_hook` for function call instrumentation, chaining previous hooks with separate private slots and preserving PostgreSQL error reports; `examples/hooks` covers start, end, abort, nested calls, and hook errors.
- `pguana.hooks.executor_check_perms.set` and `.remove` wrap `ExecutorCheckPerms_hook` for observing relation privileges. `ExecutorCheckPermsArgs.permissionInfos()` yields `PermissionInfo` with typed `Oid` relations and `RelationOperations` for `read`, `insert`, `update`, and `delete`; `events()` yields `PermissionEvent`; `rangeTable()` yields `RangeTableEntry` separately. Previous hooks chain, handler errors keep their report, and `deny()` raises `insufficient_privilege` only when `ereport_on_violation` is true; `examples/executor` covers the false nonthrow path.
- `pguana.bgworker.requirePreload`, `register`, `main`, `connect`, `wait`, and `sleep` cover background workers; `pguana.print` copies a string into a fixed-size buffer with a NUL terminator.
- Background worker registration takes an options struct (`name`, `worker_type`, `library_name`, `function_name`, `start_time`, `restart_time`, `main_arg`, flags); the exported entry point is `pguana.bgworker.main(fn)`.
- `pguana.tests` and `pguana.case` with the generated `pguana_test` schema and in-backend runner, an optional `.setup` hook, and `.postgresql_conf` lines. `zig build test` prints host test results; a failing in-backend case prints the backend output captured from the cluster log.
- `pguana.tests` `.benchmarks` and `pguana.Bench`, with `pguana bench` and the `zig build bench` step: in-backend benchmark rows printed in Go benchmark format.
- `pguana.symbol` and manifest `.exports`, to export extra C symbols such as a background worker entry point.
- The `pguana` command on `baskingspot/cli` and `baskingspot/pg`: `run`, `test`, `bench`, `regress`, `start`, `stop`, `status`, `install`, `package`.
- The build helper `pguana.extension` and its `zig build` steps: default install into `zig-out`, `schema`, `test`, `bench`, `run`, `regress`, `start`/`stop`/`status`, `package`, `install-pg`. Build options cover `.relocatable`, `.superuser`, `.trusted`, `.schema`, `.requires`, and `.extra_headers`; manifest `.fini` exports `_PG_fini`. `-Dpg-config=PATH` selects `pg_config`, `install-pg -- --destdir DIR` stages the install, `run` and `start` print the psql connection command (and `start` creates `<name>_dev` when needed), `stop` is a no-op when the cluster is not running, and `status` prints a short message when stopped. A project-root `postgresql.conf` adds lines to the dev cluster, and `tests/regress/postgresql.conf` adds lines to the regression cluster. Packaged and installed control files set `module_pathname = '$libdir/<name>'`; dev and test clusters keep the bare name.
- Arrays: `[]const T` and `[]const ?T` arguments and results for the built-in scalar element types.
- `pguana.Array(T)`: a borrowed array view, passed in and out without copying, with `get`, `len`, and a zero-copy `slice()` for inline scalar element types.
- `pguana.AnyElement` and `pguana.AnyArray` for `anyelement`/`anyarray`: `AnyElement.get(T)` and `AnyElement.from(T, value)`, `AnyArray.getAny`, `AnyArray.as(T)`, `AnyArray.get(T, i)`, and `AnyArray.fromSlice(T, items)`.
- `pguana.SetOf(T)` for `RETURNS SETOF` and `pguana.Table(Row)` for `RETURNS TABLE`, from a slice or an iterator.
- `examples/hello`, the reference extension and end-to-end test; pgrx-shaped examples `examples/strings`, `examples/arrays`, `examples/srf`, `examples/errors`, `examples/custom_types`, `examples/operators`, `examples/spi`, `examples/triggers`, `examples/hooks`, `examples/executor`, `examples/bgworker`, `examples/walinspect`, `examples/logical`, `examples/gucs`, the `examples/audit` trigger plus SPI demo, and `examples/bench` for in-backend benchmarks.
- Upgrade scripts in `sql/` installed beside the extension script; `zig build package` stages `dist/<name>-<version>/` and writes the tarball.
- Ephemeral test and regression clusters put their socket directory under `$TMPDIR` instead of the checkout, so long paths no longer hit the 107-byte Unix socket limit.
- Control files escape single quotes in the extension comment.
- `translate_c` and its `aro` dependency come from `baskingspot/translate-c` and `baskingspot/arocc`, copies of the upstream codeberg revisions, so CI does not depend on codeberg.org.
- PostgreSQL 18 and 19 (`pg_config`) in the Nix dev shells: `default` for 18 and `pg19` for 19.
