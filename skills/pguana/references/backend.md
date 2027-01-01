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

## Errors

Wrap recoverable database work in `pguana.txn.subtransaction`. Pass a function or a struct with `pub fn call(self: @This()) !void`. Catch outside the subtransaction. After rollback compare `pguana.err.current().sqlstate` as bytes with `std.mem.eql(u8, state, "23505")` for a unique violation. Clear only an expected error with `pguana.err.clear()`. Propagate every other error, including cancellation. A Zig `catch` alone cannot repair a failed transaction.

Prefer typed wrappers. For a fallible raw call use `try pguana.guard.call(pguana.c.get_namespace_name, .{namespace_oid})` or the equivalent for the target symbol. Check pointer lifetimes and node tags before casts.

## Triggers

Declare tables with `pguana.sql(ddl, .{ .name = "table_name", .bootstrap = true })` in `.sql`. Put `CREATE TRIGGER` in a separate named block without `.bootstrap`, after generated functions.

Use `fn handle(t: pguana.Trigger) !pguana.TriggerResult` with `.strict = .not_strict` and no `.args`. For a row trigger, `t.old()` and `t.new()` return optional tuples. Read nullable columns with `try row.getByName(?[]const u8, "column")`. Unwrap optional slices with `if (value) |bytes|` and compare bytes with `std.mem.eql(u8, a, b)`. Each setter returns a new tuple. Return `.returnTuple(updated)` to keep a BEFORE UPDATE row. `.returnNull()` skips it.
