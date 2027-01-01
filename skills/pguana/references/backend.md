# Code inside Postgres

## SPI

```zig
var conn = try pguana.spi.connect();
defer conn.finish();
const count = try conn.queryOne(i64, "SELECT count(*) FROM items WHERE tag = $1", .{tag});
```

Bind values with `$1` and a typed tuple. Give integer literals an explicit type even in tests, for example `.{@as(i32, 1)}`. A bare `comptime_int` has no parameter OID. For an untyped null use `try pguana.param(.int8, null)`. `queryOne(T, ...)` returns `!?T` for nonoptional `T`. For nullable columns pass `?T`. Both a missing row and a null column then return `null`.

Use `_ = try conn.exec(sql, params);` for writes without results. Use `execRowsOne` for `RETURNING` and for reads that must see writes earlier in the same call. This applies inside backend tests too. `queryOne` uses the original snapshot.

Iterate with `while (rows.next())`. Both `rows.next()` and `rows.row()` are infallible. Use `try` for column reads.

Use `row.get` for a copy in the pre-connect context. A `row.borrow` result expires at the next SPI execution or `finish`. Keep each backend test independent. Each case rolls back. Use `.setup` for shared fixtures.

## Catalog reads

Use `try pguana.lookupSysCache(.type_oid, .{oid})` for a single type. Unwrap the optional into a mutable tuple and `defer tuple.release()`. Pass `pguana.Oid`, not `u32`. For a catalog scan, close the scan before the relation. A row expires on the next `scan.next()` or `scan.close()`.

Use `pguana.ObjectAddress` for dependencies. `dependencies(address)` lists what the object needs. `dependents(address)` lists what needs it. Use `extensionMembers(oid)` for membership. An automatic dependency does not imply membership.

Use `pguana.resolveObjectRef(ref, lock)` for a parsed DDL target. The lock lasts until transaction end. `address.properties()` reads the direct owner and namespace, not effective privileges.

Use `pguana.currentExtensionOid()` to identify an active install or update script. A utility statement alone does not identify the script.

## Allocation lifetime

For scalar state across rows, use `try call.fnExtra(T, initial)` on an injected `pguana.FnCall`. Use one type per call site. Check the arguments on each call. Copy retained bytes with `try call.allocator()`. Never share the slot with another handler. The slot lives in `fn_mcxt`; after that context resets or is deleted, initialize a new `FmgrInfo` instead of reusing `fn_extra`.

Use `pguana.allocator` for backend allocations. Never use `std.heap.c_allocator` or a separate heap in extension code. Pass the allocator to Zig helpers. Use `std.testing.allocator` only in host tests. Zig allocators can use Postgres storage. Give an arena `pguana.allocator` or a fixed buffer allocator a slice from it. Across context switches, pin the backing allocator with `ctx.allocator()`. Finish cleanup before the context resets.

`pguana.allocator` follows the current context. To keep a result across `conn.finish()`, capture `pguana.MemoryContext.current().allocator()` before `connect`. Use that allocator for the result. A reset invalidates all slices in the context. Do not call `deinit` on a borrowed context.

## Postgres errors

Wrap recoverable database work in `pguana.subtransaction`. Pass a function or a struct with `pub fn call(self: @This()) !void`. Catch outside the subtransaction. After rollback, use `if (!pguana.consumeError(e, .unique_violation)) return e;` to clear only that error. Inspect `pguana.currentError().sqlstate` as a nullable enum. Never put `clearError()` in an `errdefer`: the caller needs the report on failure. A Zig `catch` alone cannot repair a failed transaction.

Prefer typed wrappers. For a raw call, check the matching Postgres source for `ERROR`, ownership and cleanup requirements. A C signature alone cannot establish them.

- `try pguana.guard.call(f, args)` converts a Postgres `ERROR` to `error.PgError`. Put the guard around the C call itself. A `longjmp` skips any `defer` between the error and the guard.
- A guard does not roll back a transaction. Propagate the error unless you have a recovery boundary.
- Reserve `guard.callRecoverable` for calls known to leave transaction state intact on error. A read-only query alone does not establish that guarantee.
- For a raw `void` callback that permits errors, put fallible work in a `!void` helper. Propagate its error with `catch |e| pguana.rethrow(e)` after the helper's cleanup.

## Postgres objects

- Use `pguana.Oid` for object identity. Different catalogs can use the same number. Compare type IDs with `pguana.TypeOid` names such as `.int4`. Convert a type ID to `Oid` with `toOid()`.
- Use `pguana.role.findByName` or `findByOid` for an optional lookup. Use `oidFromName` or `nameFromOid` when absence must raise SQLSTATE `42704`. Distinguish the effective user from the session user.
- Read an existing setting with `try pguana.guc.get(i32, "work_mem")`. For temporary changes, use `var scope: pguana.GucScope = .init(); defer scope.end();`. This restores all changes at that level. To retain ordinary SQL changes, call `try scope.finish()` on success.
- Use `pguana.guc.checkString` for proposals to an existing string setting. Return a diagnostic instead of an error. The previous hook can change or reject an accepted proposal. `RESET` can restore a saved value without a check.

## Hooks

For raw SQL, iterate the result of `try pguana.parse.raw(sql)` with `.iterator()`. Use `node.cast(pguana.UpdateStmt)` to check a tag before field access. Raw nodes have no resolved function IDs.
In `Query.walk`, check each `query.commandType()` and `query.hasWhereClause()` for data changes in a `WITH` clause. The outer command can be `SELECT`.
For utility statements, inspect `args.statement()` or `query.utility()`. Use `node.cast(pguana.AlterTableStmt)` and other typed views. Do not walk a raw expression as an analyzed one. Use `stmt.resolveWhere()` on `COPY FROM` and `stmt.callExpression()` on an analyzed `CALL` node. Treat `VariableSetStmt.formatted()` as fallible server work.

For `EXECUTE`, `try stmt.resolve(index)` analyzes a copy of an argument. Analysis can call type input functions. For analyzed literals, use `node.cast(pguana.Constant)`. Use `pguana.ObjectAddress.fromConstant(literal)` for a `reg*` reference. A plain OID does not identify a catalog.

For execution plans, use `args.plannedStatement()` in `pguana.hooks.executor_run`. Walk the main tree and subplans with `stmt.walk`. A plan node does not prove execution. `walkExpressions` omits join conditions and index qualifications.

For object events, use `pguana.hooks.object_access` and `args.address()`. For transaction cleanup, register an infallible `XactCallback` or `SubXactCallback`. Registration survives rollback.

For function instrumentation, use `pguana.hooks.fmgr.set`. Filter on `args.oid` even if `needs` selects one function. Use `args.getOrInit(T, initial)` on `.start` and `args.state(T)` on `.end` or `.abort`. Set `.order = .outer` to see `.start` before the previous hook and `.end` or `.abort` after it. Never raise or allocate on `.abort`.

For a rewrite, use `const copy = try args.copyForRewrite();`. Edit only nodes from `copy.statement()`. Forward the copy instead of the original.

Use `!void` handlers for `process_utility`, `post_parse_analyze`, `executor_run` and `object_access`. Forward once with `try args.next()`. Return `pguana.raise(...)` to reject a statement. `args.nextUnchecked()` can skip cleanup on a Postgres error. Before utility forwarding, close SPI and restore the original memory context. Do not retain transaction resources across the call.

In a post-analysis hook, use `args.analyzedQuery()` and `query.walk(&visitor)` for resolved expressions. The walk skips utility statement payloads.

For relation privilege checks, `pguana.hooks.executor_check_perms.set(handler)` observes `ExecutorCheckPerms_hook`. Read required operations and typed relation and role OIDs from `args.permissionInfos()` or `args.events()`, not from `args.rangeTable()`. Return `.allow` or call `args.deny("message", .{})`; when `args.ereport_on_violation` is false, `args.deny` returns `.deny` and the wrapper returns false without raising.

## Triggers

Declare tables with `pguana.sql(ddl, .{ .name = "table_name", .bootstrap = true })` in `.sql`. Put `CREATE TRIGGER` in a separate named block without `.bootstrap`, after generated functions.

Use `fn handle(t: pguana.Trigger) !pguana.TriggerResult` with `.strict = .not_strict` and no `.args`. For a row trigger, `t.old()` and `t.new()` return optional tuples. Read nullable columns with `try row.getByName(?[]const u8, "column")`. Unwrap optional slices with `if (value) |bytes|` and compare bytes with `std.mem.eql(u8, a, b)`. Each setter returns a new tuple. Return `.returnTuple(updated)` to keep a BEFORE UPDATE row. `.returnNull()` skips it.
