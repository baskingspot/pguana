+++
title = "pguana"
+++

Write PostgreSQL extensions in Zig.

Postgres already has a memory allocator. In Zig, you can hand it to the standard library. That's one reason we like Zig for extensions that spend most of their time in the Postgres C API.

```zig
const pguana = @import("pguana");

pub const extension = pguana.extension(.{
    .functions = .{
        .greet = pguana.function(greet, .{ .args = .{"name"} }),
    },
});

fn greet(name: []const u8) ![]const u8 {
    return pguana.allocator.print("Hello, {s}!", .{name});
}
```

`SELECT greet('Zig')` returns `Hello, Zig!`. Zig formats the string and Postgres frees the memory when it resets the current context. pguana generates the `CREATE FUNCTION` statement and the C entry point from the same declaration.

pguana is incubating. [Try the extension](#install) or [see why we chose Zig](#why-zig).

- [Platforms and compatibility](#platforms-and-compatibility): when to rebuild an extension and what can change between releases.
- [Why Zig](#why-zig): why we like Zig for Postgres hooks and where we'd use Rust.
- [The manifest](#the-manifest): `pguana.extension`, `pguana.function`, SQL blocks, `_PG_init`, and extra exported symbols.
- [Types](#types): scalars, text, arrays, sets, tables, custom types, and polymorphic `anyelement`/`anyarray`.
- [Memory contexts](#memory-contexts): choose where Zig allocates and when Postgres frees the memory.
- [Errors](#errors): ordinary Zig error unions, `pguana.raise`, and the exception guard.
- [SPI and transactions](#spi-and-transactions): queries, one-row helpers, prepared plans, cursors, and subtransactions.
- [Triggers](#triggers): `pguana.Trigger`, `TriggerTuple`, and `TriggerResult`.
- [GUCs](#gucs): typed custom configuration variables, registered in `_PG_init`, and scoped overrides of existing settings.
- [Roles](#roles): read-only current, session, and authenticated identities, role lookup, membership, and SET ROLE state.
- [Names and relations](#names-and-relations): namespace, relation, function and type lookups, the search path, identifier quoting, and typed `RangeVar` views.
- [Objects and extensions](#objects-and-extensions): object addresses, extension membership and dependencies.
- [WAL inspection](#wal-inspection): `pguana.wal.Reader`, records, block references, and resource-manager descriptions.
- [Logical decoding](#logical-decoding): `pguana.logical.outputPlugin`, typed change callbacks, and output writing.
- [C API and hooks](#c-api-and-hooks): `pguana.c`, `pguana.guard.call`, and hook functions.
- [Background workers](#background-workers): preload checks, latch waits, and top-level transactions.
- [Tests and benchmarks](#tests-and-benchmarks): in-backend cases, regression tests, and benchmark rows.
- [Packaging and install](#packaging-and-install): `zig build package`, `install-pg`, and upgrade scripts.
- [Performance](#performance): the Zig port of `pg_strict` validated SQL in 451 ns versus 523 ns for upstream Rust, with no clear difference for the full `UPDATE`.
- [Limits](#limits): what pguana does not cover yet.

The [API reference](api/) documents every symbol.

# Getting started

## Install

Start in an empty directory. Both options give you the same extension.

**With Zig and Postgres installed**, use Zig 0.17.1 and PostgreSQL 18 or 19 on Linux (x86_64 or aarch64, glibc). Install the server headers and `pg_config`. Check the directory from `pg_config --bindir` for the server binaries and `psql`. Put `pg_config` on `PATH` or set `PG_CONFIG` to its path. The [platform section](#platforms-and-compatibility) lists the tested combinations.

```sh
curl -fsSL https://github.com/baskingspot/pguana/archive/refs/heads/main.tar.gz | tar -xz --strip-components=2 pguana-main/starter
```

**With Nix**, the [baskingspot/nix](https://github.com/baskingspot/nix) shell provides Zig, PostgreSQL 18, `ziglint`, Shed and `just`.

```sh
nix flake init -t github:baskingspot/pguana
nix develop              # or nix develop .#pg19 for PostgreSQL 19
```

**With either setup**, add pguana and run your first query:

```sh
zig fetch --save git+https://github.com/baskingspot/pguana
zig build run -- -c "SELECT greet('Zig')"
```

With an empty global cache, Zig compiles its build runner during `zig fetch`. This first step can take a minute.

The query returns `Hello, Zig!`. The development server loads the extension from `zig-out` and keeps its data in `.pguana`. It needs no write access to the Postgres installation.

```sh
zig build test   # test the formatter locally and greet in a fresh Postgres cluster
zig build stop   # stop the development server
```

## Work in the Nix shell

`flake.lock` pins the tools. `build.zig.zon` selects the Zig release line and records the pguana revision. If you use direnv, review `.envrc` and run `direnv allow` instead of `nix develop`.

```sh
just fmt                         # format the Zig files and justfile
just lint                        # check the code and formatting
just test                        # run the host and Postgres tests
just ci                          # run lint and test
just run -c "SELECT greet('Zig')"  # pass arguments to psql
just stop                        # stop the development server
```

## Use a coding agent

The optional [pguana skill](https://github.com/baskingspot/pguana/tree/main/skills/pguana) teaches a coding agent how to map Zig types to SQL and test the result inside Postgres. Install it in your extension project:

```sh
npx skills add baskingspot/pguana
```

For example, ask your agent:

> Change `greet` to accept a null name and return `Hello, world!`. Show me the generated SQL and add a test that calls `greet(NULL)` inside Postgres.

The skill works on its own. Only the installer needs `npx`. The extension still builds with Zig and Postgres.

## Import it

The starter moves the formatter into `greetWith` so the same code can use two allocators. The host test passes `std.testing.allocator`. Inside Postgres, `greet` passes `pguana.allocator`. To set up a project by hand instead, run these commands in an empty directory named `greeting`:

```sh
zig init -m
zig fetch --save git+https://github.com/baskingspot/pguana
mkdir -p src
```

`zig init -m` creates `build.zig.zon` with a fingerprint for the package name. `zig fetch` records the pguana URL and hash. Copy the `greet` example at the top of this page into `src/root.zig`. Replace `build.zig` with this file:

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

In `build.zig`, `pguana.extension(b, options)` configures the build. The control file takes `.relocatable` (default `true`), `.superuser` (default `true`), `.trusted` (default `false`), `.schema` and `.requires`. Use `.extra_headers` to add PostgreSQL headers to `pguana.c`.

To select a different server, pass `-Dpg-config=PATH` to each build step. See [Platforms and compatibility](#platforms-and-compatibility) for when to rebuild the shared library for another PostgreSQL major or platform.

Inspect the generated declaration with `zig build schema`:

```sql
CREATE FUNCTION "greet"("name" text) RETURNS text
LANGUAGE C VOLATILE PARALLEL UNSAFE STRICT
AS 'MODULE_PATHNAME', 'greet';
```

Postgres calls the compiled function through its C interface. That is why the declaration says `LANGUAGE C`.

## Let Postgres pass a null

`STRICT` tells Postgres to return `NULL` for a null argument without a call to Zig. To let `greet` choose a default instead, replace the function in `src/root.zig`:

```zig
fn greet(name: ?[]const u8) ![]const u8 {
    return pguana.allocator.print("Hello, {s}!", .{name orelse "world"});
}
```

The `?` makes the argument optional. `orelse` supplies the value for a missing name. The registration stays the same.

```sh
zig build schema
zig build run -- -c "SELECT greet(NULL)"
```

The generated SQL says `CALLED ON NULL INPUT`. The query returns `Hello, world!`.

## Run the development server

`zig build run` opens `psql` in the `<name>_dev` database. By default it drops and recreates the extension. To keep the installed version and its state, use `zig build run -Dkeep=true`. If the extension is absent, either command creates it.

The server stays up after `psql` exits. `zig build start` prints the connection command without a reload. The socket lives under `.pguana/socket` on port 55432. For a direct `psql` connection, use an absolute socket path.

To change server settings, edit `postgresql.conf` in the project root. For example, `shared_preload_libraries = 'myext'` preloads a worker or hook. Run `zig build stop` and then `zig build start` to apply changes.

`zig build status` exits nonzero if the cluster is down. Read the `pguana:` line above the Zig build summary for the reason. `zig build stop` also succeeds if the cluster is already down.

## Read the examples

Start with a SQL function, then try an extension that changes what Postgres does with a query.

- [Hello](https://github.com/baskingspot/pguana/blob/main/examples/hello/src/root.zig): call a Zig function from SQL and test it inside Postgres.
- [Catalog](https://github.com/baskingspot/pguana/blob/main/examples/catalog/src/root.zig): open relations with lock modes, look up syscache entries, and scan catalog tuples.
- [Parser](https://github.com/baskingspot/pguana/blob/main/examples/parser/src/root.zig): iterate raw statements, check `UPDATE`/`DELETE` `WHERE` clauses, and inspect table DDL without `pguana.c`.
- [Hooks](https://github.com/baskingspot/pguana/blob/main/examples/hooks/src/root.zig): reject an `UPDATE` or `DELETE` without a `WHERE` clause.
- [Executor](https://github.com/baskingspot/pguana/blob/main/examples/executor/src/root.zig): observe relation privileges for reads, inserts, updates, and deletes.
- [Names](https://github.com/baskingspot/pguana/blob/main/examples/names/src/root.zig): resolve schemas, relations, functions and types, read the search path, quote identifiers, and inspect `RangeVar` nodes.
- [Objects](https://github.com/baskingspot/pguana/blob/main/examples/objects/src/root.zig): inspect object addresses, extension members, dependent views, and ALTER OWNER or SET SCHEMA targets.
- [Audit log](https://github.com/baskingspot/pguana/blob/main/examples/audit/src/root.zig): record each row change with a trigger and query the history through a table function.

[All examples](https://github.com/baskingspot/pguana/tree/main/examples) include source and tests.

# Platforms and compatibility

pguana supports Zig 0.17.1 with PostgreSQL 18 and 19 on Linux with glibc. CI runs `just ci` for each major on x86_64 and aarch64. Other platforms and compiler versions fall outside this test matrix.

An extension built for PostgreSQL 18 cannot load into PostgreSQL 19. The shared library also depends on the operating system and CPU architecture. The `pguana.c` declarations come from the selected server headers and can differ between majors.

Build a separate package for each target. Select the target installation by its `pg_config`:

```sh
zig build package -Dpg-config=/path/to/pg_config
```

After the first tag, patch releases preserve the public Zig API and build requirements within a minor line. Before 1.0, a minor release can change either. For example, a move from 0.1 to 0.2 can require a new function signature or a new Zig version. The [changelog](https://github.com/baskingspot/pguana/blob/main/CHANGELOG.md) lists each incompatible change and the steps to update your extension.

# Why Zig

We like Zig when most of the code we need is already in Postgres.

Say you have a compression library and want to call it from SQL. Once Postgres hands you the bytes, you can forget about Postgres until you have a result. We'd write the extension in the language of the library.

Now say you want to reject an `UPDATE` without a `WHERE` clause, as [pg_strict](https://github.com/spa5k/pg_strict/tree/190145cc8d3c06a6b57fd625ae452eb1861cffc4) does. Postgres has already parsed the statement by the time your hook runs. The hook needs to know which tree it got, how long it can keep a pointer into that tree and how to report an error to the server.

The check itself is one line.

<a id="at-the-c-boundary"></a>

## Why not C

C is the obvious choice. The server headers tell you exactly which functions to call and what the data looks like. Zig can use those same headers. What we prefer about Zig is what happens once we have the data.

For example, one of `pg_strict`'s SQL functions takes the kind of statement to check as a `text` argument. Postgres stores the length with the bytes. There's no terminating zero, so you can't just pass the value to `strcasecmp`.

Our [C version](https://github.com/baskingspot/pguana/blob/main/docs/research/pg-strict/c/pg_strict.c#L172-L196) finds the start and end of the string, trims whitespace from both ends and passes the remaining length to a comparison routine. Here's the whole Zig function:

```zig
fn parseOperation(stmt_type: []const u8) ?Operation {
    const trimmed = std.mem.trim(u8, stmt_type, " \t\r\n\x0b\x0c");
    if (std.ascii.eqlIgnoreCase(trimmed, "update")) return .update;
    if (std.ascii.eqlIgnoreCase(trimmed, "delete")) return .delete;
    return null;
}
```

`[]const u8` is a slice: a pointer and a length that travel together. `trim` returns a shorter view of the same bytes. Both standard library functions work on the text Postgres gave us, without a copy.

## Who frees the memory?

Suppose a SQL function takes `{1,NULL,3}` and returns `{1,3}`. We can use Zig's `std.ArrayList` to build the result. Where does the list get its memory? From Postgres.

```zig
fn stripNulls(input: []const ?i32) ![]const i32 {
    var out: std.ArrayList(i32) = .empty;
    for (input) |item| {
        if (item) |v| try out.append(pguana.allocator, v);
    }
    return out.toOwnedSlice(pguana.allocator);
}
```

`std.ArrayList` knows nothing about Postgres. It takes an allocator when it needs space. Pass `pguana.allocator` and the list grows in the current Postgres memory context. When Postgres resets that context, it frees the storage too.

Xata made [the same observation about Zig and Postgres](https://xata.io/blog/introducing-pgzx) in its introduction to pgzx. See the [array extension](https://github.com/baskingspot/pguana/blob/main/examples/arrays/src/root.zig#L148-L154) for the full example.

What if Postgres resets the context first and your Zig code tries to free the list later? In `debug` and `safe`, [pguana checks for that mistake](#memory-context-checks).

<a id="beyond-the-wrappers"></a>

## Why not Rust

For a compression library in Rust, we'd use [pgrx](https://github.com/pgcentralfoundation/pgrx). It can give the compressor a borrowed slice of bytes. The compressor stays in safe Rust.

A good place to draw the same boundary in `pg_strict` is around the parser. [The Rust implementation](https://github.com/spa5k/pg_strict/blob/190145cc8d3c06a6b57fd625ae452eb1861cffc4/src/analyzer.rs#L112-L122) checks the node type, then reads a field through a raw pointer:

```rust
let has_where = unsafe { !(*update).whereClause.is_null() };
```

The rest of the extension can use `has_where` without ever touching the pointer. Rust marks exactly where we take responsibility for the dereference.

An executor hook has a wider interface to cover. Even a simple question like “Which table does this sequential scan read?” takes us from a plan node into the range table. Where pgrx has no safe wrapper, we have to decide what to expose to safe Rust and how long it can live.

We prefer Zig for that work. Here's how we'd draw the boundary around a raw `UPDATE` node:

```zig
fn updateHasWhere(node: pguana.Node) ?bool {
    const update = node.cast(pguana.UpdateStmt) orelse return null;
    return update.hasWhereClause();
}
```

The cast checks the node tag. [The view](https://github.com/baskingspot/pguana/blob/31e68b299c3d1889c6142965cc915397ccf96a6f/src/nodes.zig#L2273-L2286) holds a pointer to the original `pguana.c.UpdateStmt`. If we need the list of columns to update, we can read `update.raw.targetList` in the same function. If we need it in a second hook, that's a good time to write a typed accessor.

Zig won't tell us when Postgres frees the tree. We have to finish with the pointer while the tree is alive, just as we do inside the Rust `unsafe` block.

<details>
<summary>Why does the Rust version collect statements in a Vec?</summary>

[The Rust code](https://github.com/spa5k/pg_strict/blob/190145cc8d3c06a6b57fd625ae452eb1861cffc4/src/analyzer.rs#L76-L135) keeps a summary of each statement: the operation and whether it has a `WHERE` clause. The rest of the extension can use those values in safe Rust, even after Postgres frees the tree.

[The Zig port we measured](https://github.com/baskingspot/pguana/blob/main/docs/research/pg-strict/pguana/src/root.zig#L257-L275) reads `whereClause` directly and stops at the first offending statement. Both languages allow either approach.

</details>

We wouldn't rewrite a working hook for speed without measuring it. In [our benchmark](#whole-statements), the difference between C, Rust and Zig on an actual `UPDATE` was smaller than the variation between runs.

## What pguana handles

Postgres can jump out of a C call on `ERROR`, straight past a Zig `defer`. For a fallible call through `pguana.c`, [`pguana.guard.call`](#errors) catches that jump and returns `error.PgError`. Your cleanup runs before the error goes back to Postgres.

A `ProcessUtility` hook has to pass each command it accepts to the next hook or to Postgres. Use `args.next()` for a straight handoff. If you have cleanup to do afterward, `try args.nextGuarded()` puts the same error boundary around the handoff.

<details>
<summary>How ParadeDB passes a command to the next hook</summary>

[ParadeDB's `pg_search`](https://github.com/paradedb/paradedb/blob/62294a4c4f15735fbe0c90a5836814d44cde621b/pg_search/src/api/v1.rs#L766-L811) checks for deprecated syntax. Its `unsafe` callback then forwards eight arguments. Here's the choice it makes, with the argument lists folded onto one line:

```rust
if let Some(previous) = PREV_PROCESS_UTILITY_HOOK {
    pg_sys::ffi::pg_guard_ffi_boundary(|| {
        previous(plan, query_string, read_only_tree, context, params, query_env, dest, qc)
    });
} else {
    pg_sys::standard_ProcessUtility(
        plan, query_string, read_only_tree, context, params, query_env, dest, qc,
    );
}
```

Here's how the same hook fits in pguana. `warnUtility` stands for the extension's own checks.

```zig
fn processUtility(args: *const pguana.ProcessUtilityArgs) void {
    if (args.statement()) |stmt| warnUtility(stmt);
    args.next();
}
```

[The hook implementation](https://github.com/baskingspot/pguana/blob/31e68b299c3d1889c6142965cc915397ccf96a6f/src/hook.zig#L60-L91) passes all eight arguments along. See [Hooks](#hooks) for a complete handler.

</details>

A [background worker](#background-workers) has another routine job: reload the configuration after `SIGHUP`. Once the worker connects, `pguana.bgworker.wait` handles that too.

<details>
<summary>How pg_pinecone and pg_zoekt reload the configuration</summary>

[pg_pinecone](https://github.com/pinecone-io/pg_pinecone/blob/b7900f04f1f90e5c49caf9d62a73440cf7900de9/pg_pinecone/src/worker.rs#L565-L575) checks for a signal after the worker wakes up. [pg_zoekt](https://github.com/dolcetriade/pg_zoekt/blob/c30a9cdafe0caabb14bd27096327d963e50907bc/src/bgworker.rs#L352-L364) makes the same check at the top of its loop:

```rust
if BackgroundWorker::sighup_received() {
    unsafe {
        pg_sys::ProcessConfigFile(pg_sys::GucContext::PGC_SIGHUP);
    }
}
```

In [our worker](https://github.com/baskingspot/pguana/blob/main/examples/bgworker/src/root.zig#L51-L61), `connect` installs the signal handler. Each call to `wait` checks for a pending reload before it returns.

```zig
try pguana.bgworker.connect("postgres", null);
while (true) {
    try pguana.bgworker.wait(100);
    // Do one batch of work.
}
```

This comparison covers the reload only. For example, `pg_pinecone` also uses the return value of `wait_latch` to decide when to exit.

</details>

# The manifest

In `src/root.zig`, `pguana.extension(manifest)` declares what Postgres loads. This is separate from the build helper in `build.zig`.

- `.functions` maps a C symbol name to `pguana.function(impl, options)`.
- `.types` maps SQL type names to `pguana.enumType`, `pguana.composite`, `pguana.base`, or `pguana.alias`.
- `.sql` is a list of `pguana.sql(text, options)` blocks. End each SQL statement with `;`.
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
- `[]const u8` is `text`; function argument bytes are borrowed for the call. `[]u8` is a mutable copy in the current memory context. `pguana.Text` and `pguana.Bytea` are borrowed datum views with `.bytes()`; SPI `Row.get` copies them into the caller context, while `Row.borrow` aliases SPI memory. `.bytes()` returns a slice of the datum, or of a detoasted copy in the current memory context when the datum is toasted. Copy it to keep it after the owning call, SPI result, or context is released.
- `pguana.Uuid`, `pguana.Date`, `pguana.Time`, `pguana.TimeTz`, `pguana.Timestamp`, `pguana.TimestampTz`, `pguana.Interval`, `pguana.Oid`, `pguana.Name`, `pguana.Char`, `pguana.Json`, `pguana.Jsonb`, `pguana.Numeric`, `pguana.Lsn` (`pg_lsn`), and `pguana.Xid` (`xid`) cover the remaining built-in scalar types. `pguana.Oid` holds any 32-bit OID with `Oid.invalid` and `isValid()`; `pguana.TypeOid` names built-in type OIDs (including `event_trigger`) and converts to and from `Oid` with `toOid()` and `fromOid()`. Custom type OIDs stay in the non-exhaustive `TypeOid` backing value and round-trip through SQL and SPI.
- `?T` maps to a nullable SQL type; SQL NULL decodes as `null` and `null` encodes as SQL NULL.
- `[]const T` and `[]const ?T` are copied arrays of the built-in element types. `pguana.Array(T)` is a borrowed array view with `len`, `isEmpty`, `get`, and a zero-copy `slice()` for inline scalar element types. The view and `slice()` borrow the `ArrayType` datum: a function argument view lives for the call, a `Row.borrow` view until the next SPI execution, and a `Row.get` view in the caller context until that context resets.
- `pguana.AnyElement` and `pguana.AnyArray` bind `anyelement` and `anyarray`; read built-in types with `.get(T)` or `.as(T)`, and build with `AnyElement.from(T, value)` or `AnyArray.fromSlice(T, items)`. `.get` and `.as` borrow the input datum. `from` and `fromSlice` encode into the current memory context, which owns the result until it resets.
- `pguana.SetOf(T)` returns `SETOF T`; `pguana.Table(Row)` returns `TABLE (...)` with column names from the struct fields. Both accept `.fromSlice` or `.iterate`. The wrapper reads `.fromSlice(items)` after your Zig handler returns. Use static or context-owned storage, never a local array. `.iterate(state)` copies `state` into the current memory context and calls `state.next()` once per row during the call, then `state.deinit()` when it defines one. Slices returned by `next` must stay valid until that row is encoded; use memory owned by the state or the current context.

`pguana.Table(Row)` returns a table with columns from the row struct; nullable fields become nullable columns:

```zig
const NoteRow = struct { id: i64, body: ?[]const u8 };

fn notes() !pguana.Table(NoteRow) {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    const rows = try conn.queryAs(NoteRow, "SELECT id, body FROM notes ORDER BY id", .{});
    return .fromSlice(rows);
}
```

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

The encode, textOut, and format callbacks receive `pguana.allocator`, which allocates in the current memory context for the call. The wrapper copies the returned bytes into the PostgreSQL datum before returning, so the slice only needs to live for the call. Decode, text input, and alias parse callbacks receive borrowed input bytes that expire when the callback returns; copy any bytes the Zig value retains.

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

# Memory contexts

Postgres keeps a tree of memory contexts and one pointer to the current context in each backend process. `pguana.allocator` follows that pointer at each allocation. `pguana.MemoryContext.current()` reads it once and returns a handle to that particular context.

PostgreSQL operations such as `record.description()` allocate their results in the current context unless the API specifies another lifetime. `pguana.allocator` follows the current context, so an allocation lives until the context active at allocation resets or `free` returns it. For a Zig helper that takes `std.mem.Allocator`, pass `pguana.allocator` in the extension and `std.testing.allocator` in host tests. Use `ctx.allocator()` when the helper's result must outlive the current context, such as a value returned after `conn.finish()`, `call.allocator()` for state kept at a function call site, and `logical.Context.allocator()` for logical decoding state that outlives one callback.

A Zig arena can use Postgres memory too:

```zig
var arena: std.heap.ArenaAllocator = .init(pguana.allocator);
defer arena.deinit();
const scratch = arena.allocator();
const buf = try scratch.alloc(u8, 4096);
@memset(buf, 0);
```

Each new arena chunk comes from the context active at that allocation. If the arena spans context switches, use `ctx.allocator()` as its backing allocator. Deinitialize the arena before Postgres resets or deletes the context. Do not return a slice from the arena after `deinit()`.

For a hard limit on scratch space, give `FixedBufferAllocator` one Postgres allocation. Once the 4 KiB buffer fills, the next allocation fails with `error.OutOfMemory`.

```zig
const buf = try pguana.allocator.alloc(u8, 4096);
defer pguana.allocator.free(buf);
var fixed: std.heap.FixedBufferAllocator = .init(buf);
const scratch = fixed.allocator();
const bytes = try scratch.alloc(u8, buf.len);
@memset(bytes, 0);
```

The limit applies only to code that uses `scratch`. Neither allocator changes the current Postgres context.

For temporary work that also includes Postgres allocations, create a child context:

```zig
const scratch: pguana.MemoryContext = try .init("scratch", .{});
defer scratch.deinit();
const gpa = scratch.allocator();

const buf = try gpa.alloc(u8, 4096);
@memset(buf, 0);
```

`init` creates a child of the current context. To choose a different parent, pass `.{ .parent = parent }`. Postgres retains the context name, so `init` takes a comptime string.

`scratch.reset()` frees the allocations and deletes any child contexts. You can reuse `gpa` after the reset. `scratch.deinit()` deletes the context itself and invalidates `gpa` too. Delete the context once, before its parent resets or deletes it.

## Keep state between calls

PostgreSQL can evaluate one expression for many rows. Give a scalar function a `pguana.FnCall` parameter to keep state at that call site. The parameter does not appear in SQL.

```zig
fn countCalls(call: pguana.FnCall) !i64 {
    const count = try call.fnExtra(i64, 0);
    count.* +|= 1;
    return count.*;
}
```

Two expressions in one `SELECT` can have separate counters. A rescan can reuse a counter. The arguments can change on every row. If you cache a result, check the inputs before reuse.

`fnExtra` initializes the slot on first use. Use one type per slot. Never share it with a value-per-call set-returning function or another owner of `fn_extra`. Direct calls without a call site return `feature_not_supported`. The slot lives in `fn_mcxt`; if that context resets or is deleted, reinitialize a fresh `FmgrInfo` with `fn_extra = null` before calling again. PostgreSQL does not clear `fn_extra` on a context reset.

`try call.context()` borrows the call site's memory context. Use `try call.allocator()` to copy any input bytes that the state needs after the call. A stored slice alone does not extend the input lifetime.

## Pin an allocator

Suppose you need a result to survive `conn.finish()`. Capture the caller's context before you connect to SPI:

```zig
const caller: pguana.MemoryContext = .current();
const result = caller.allocator();
var conn = try pguana.spi.connect();
defer conn.finish();
const count = (try conn.queryOne(i64, "SELECT count(*) FROM pg_class", .{})).?;
return result.print("{d} relations", .{count});
```

While SPI has its own context active, `result` still allocates in the caller's context. `pguana.allocator` follows the switch to SPI. Both implement `std.mem.Allocator` and return `error.OutOfMemory` on allocation failure.

## Switch contexts

Pass `scratch.allocator()` when a function accepts an allocator. For a Postgres function that uses the current context implicitly, switch for the duration of the call:

```zig
const previous = scratch.switchTo();
defer _ = previous.switchTo();
```

A switch changes the backend pointer, not the tree. If you create two children of the same parent, they stay siblings even if you switch from one to the other. Postgres does not push the old context onto a stack. The `defer` above restores it when Zig leaves the scope.

`current()` and `switchTo()` return borrowed handles. Do not call `deinit()` on them. Restore the previous context before you delete `scratch`.

## Memory context checks

Postgres can free a buffer without a call to Zig's `free`. In `debug` and `safe`, pguana registers a callback with Postgres for each context that holds tracked allocations. When Postgres resets or deletes the context, the callback removes those allocations from the tracker.

For example, suppose you allocate eight bytes in one context and free them through an allocator pinned to another. Postgres can find the original context from the pointer alone, so `pfree` does not need to know which allocator you used. The [backend test](https://github.com/baskingspot/pguana/blob/main/examples/errors/src/root.zig#L364-L370) deliberately mixes up the allocators:

```zig
const first: pguana.MemoryContext = try .init("pguana first", .{});
const second: pguana.MemoryContext = try .init("pguana second", .{});
const buf = try first.allocator().alloc(u8, 8);
second.allocator().free(buf);
```

Postgres reports the error to the SQL caller:

```text
pguana: palloc free from wrong memory context
```

On `free`, pguana also checks for unknown pointers, including double frees and stale pointers after a reset. It checks the length and alignment against the original allocation.

These checks cover allocations and frees through pguana's allocators, not arbitrary C calls or reads through stale pointers. A context reset is normal cleanup, not a leak. The tracker does not report leaks. `ReleaseFast` and `ReleaseSmall` omit the tracker.

# Errors

In a long loop, call `try pguana.checkForInterrupts();` between batches. PostgreSQL processes pending interrupts at that point. A query cancellation returns `error.PgError` with SQLSTATE `57014`. Propagate the error so that Zig cleanup runs before control returns to PostgreSQL.

A function may return `T` or `!T`. The error set is inferred; inside the function, return `error` values normally. To raise a PostgreSQL error with a specific SQLSTATE, use `pguana.raise` or `raiseFmt`:

```zig
if (value < 0) {
    return pguana.raise(.numeric_value_out_of_range, "value must not be negative", .{});
}
```

`pguana.raise(sqlstate, message, options)` takes a `pguana.SqlState`, a message used as written, and `RaiseOptions` with optional `.detail` and `.hint`. In a callback that returns nothing, such as a hook or background worker main, use `pguana.fail(code, message, options)` or `pguana.failFmt(code, fmt, args)` instead of returning the error. `pguana.log.debug`, `.log`, `.notice`, and `.warning` write formatted messages to the PostgreSQL server log; `notice` and `warning` also reach the client. SQLSTATE names are fields of `pguana.SqlState`, for example `.invalid_parameter_value` (22023), `.unique_violation` (23505), `.numeric_value_out_of_range` (22003), `.null_value_not_allowed` (22004), and `.datatype_mismatch` (42804). `pguana.raiseFmt(code, fmt, args)` formats the message. The report travels through the error slot and is re-raised at the wrapper boundary. Any other Zig error becomes a PostgreSQL error with SQLSTATE `XX000` and the error name in the message. A Zig panic inside a backend function is caught and reported as an internal error instead of aborting the process.

pguana's generated library entry installs `pguana.log.logFn` as `std_options.logFn`, so `std.log` messages from extension code and its dependencies go to the PostgreSQL server log. `std.log` levels map as follows: `err` and `warn` to WARNING, `info` to LOG, and `debug` to DEBUG1; a non-default scope prefixes the message with the scope name.

For a fallible direct PostgreSQL C call, wrap it in `pguana.guard.call`:

```zig
const text = try pguana.guard.call(c.get_namespace_name, .{namespace_oid});
```

`guard.call` puts a PostgreSQL exception frame around the C call, so `ereport(ERROR)` longjmps back as `error.PgError` and ordinary Zig `defer`s run. Catch the error and inspect `pguana.currentError()` for SQLSTATE, message, detail, and hint. A caught PostgreSQL error poisons the transaction: the function boundary re-raises it unless a `pguana.subtransaction` rolls it back first. After rollback, use [`pguana.consumeError`](#spi-and-transactions) to handle an expected SQLSTATE. A query cancel (57014) is always re-raised. `pguana.fail` and a Zig panic raise directly, so defers inside the callback do not run.

# SPI and transactions

`pguana.spi.connect()` starts SPI and returns a `pguana.Conn`; `defer conn.finish()` ends it.

```zig
var conn = try pguana.spi.connect();
defer conn.finish();
const count = (try conn.queryOne(i64, "SELECT count(*) FROM notes WHERE body = $1", .{body})) orelse 0;
```

Give integer literals in parameter tuples an explicit type, such as `.{@as(i32, 1)}`. A bare `comptime_int` has no Postgres type OID.

Parameters are a tuple of typed Zig values; an optional Zig value holding `null` binds SQL NULL directly. Use `try pguana.param(.int8, value)` when the SQL type must be explicit, or for a bare `null` whose Zig type cannot be inferred:

```zig
const title: ?[]const u8 = null;
_ = try conn.exec("INSERT INTO notes (body) VALUES ($1)", .{title});
_ = try conn.queryOne(bool, "SELECT ($1::bigint IS NULL)::boolean", .{try pguana.param(.int8, null)});
```

The connection’s statements, cursors and results use `pguana.Stmt`, `pguana.Cursor`, `pguana.Rows` and `pguana.Row`. For a custom type registry, use the generic `pguana.spi.Conn(Registry)`, `pguana.spi.Cursor(Registry)`, `pguana.spi.Stmt(Registry)`, `pguana.spi.Rows(Registry)` and `pguana.spi.Row(Registry)`. `pguana.spi.connectWith(extension.Registry)` returns `pguana.spi.Conn(extension.Registry)`, and its results use the matching generic types. `pguana.spi.DefaultConn` remains a compatibility alias for `pguana.Conn`.

The common query methods are:

- `query` returns `Rows` for a read-only query; `execRows` returns `Rows` for a read-write statement, needed to see rows written earlier in the same backend call. `Rows` and the rows it yields borrow the connection's SPI result table. They expire at the next SPI execution on that connection or `conn.finish()`; call `row.get` to copy a value into the pre-connect context.
- `queryOne(T, sql, params)` and `execRowsOne(T, sql, params)` return the first column of the first row. The return type is `!?T`, or `!?U` when `T` is `?U`; a missing row is `null`, and when `T` is optional a SQL NULL column is also `null`. When `T` is not optional, a NULL column raises `null_value_not_allowed`. `Stmt.queryOne` follows the same rule.
- `queryAs(T, sql, params)` and `execRowsAs(T, sql, params)` collect rows into `[]T`, matching result columns to struct fields by name. The rows are copied into the memory context that was current before `connect`. `Stmt.queryAs` and `Stmt.execRowsAs` use the same context.
- `exec(sql, params)` runs a statement that returns no rows and returns the affected row count.
- `prepare(sql, .{ i32, []const u8 })` returns a `Stmt` with `exec`, `query`, `queryOne`, and `queryAs` (read-only), and `execRows`, `execRowsOne`, and `execRowsAs` (read-write); free it with `stmt.free()` before `conn.finish()` or let `conn.finish()` clean up the plan. The statement's cached argument types live in the memory context that was current before `connect`; free or finish before that context resets.
- `openCursor(sql, params)` returns a `Cursor`; `fetch(count)` returns the next batch of rows, valid until the next fetch or `cursor.close()`, and `close()` releases the portal. Close the cursor before `conn.finish()`.

Functions that only read through SPI should usually set `.volatility = .stable`; leave `.parallel` at `.unsafe` unless you know the function is parallel safe. Write functions keep the default volatile and parallel unsafe settings.

`Rows.next()` advances and `rows.row()` returns a `Row`. `row.get(T, col)` copies a column into the pre-connect context; `row.borrow(T, col)` reads it in place until the next SPI execution or `finish`. Both have `getByName`/`borrowByName` variants. `pguana.param` copies a text or bytea parameter into the current memory context; keep the returned `Param` in use before that context resets.

A read-only `query*` uses the snapshot from the start of the calling backend call. Inside one function or one in-backend test case, use `execRows`, `execRowsOne`, or `execRowsAs` for a read that must see rows written earlier in the same call.

`pguana.subtransaction(fn)` runs a function or a struct with a `call` method inside a PostgreSQL internal subtransaction. On error, the subtransaction rolls back and the error returns with the report intact, so the outer transaction stays usable. An error caught with `guard.call` outside a subtransaction aborts the function at its boundary. For the narrow exception for read-only calls, see [Parse SQL](#parse-sql). Handle a failed write after rollback:

```zig
pguana.subtransaction(Insert{ .title = title }) catch |e| {
    if (!pguana.consumeError(e, .unique_violation)) return e;
};
```

`consumeError` clears only a matching, recoverable Postgres error. Every other error keeps its report. Do not use `errdefer pguana.clearError()`: that discards the report on the path that needs it.

To inspect a report without clearing it, compare `pguana.currentError().sqlstate == .unique_violation`. The field is a `?pguana.SqlState`. It is null when no report is pending. The SQLSTATE is a copy. The message, detail and hint expire when the report changes.

`pguana.inTransaction()` includes implicit transactions. `pguana.inTransactionBlock()` is false for a standalone command. It is true inside `BEGIN`, an implicit multi-statement block or a subtransaction. `pguana.currentExtensionOid()` returns the OID of the extension whose install or update script runs now. It returns null outside a script. The result identifies the script, not the library that contains your function.

`try pguana.advanceCommandCounter()` calls `CommandCounterIncrement` for code that changes catalogs directly. Ordinary SPI commands manage the counter themselves. This call does not commit the transaction or replace an active snapshot.

`try pguana.discardPlans()` has the effect of `DISCARD PLANS` in the current backend. Postgres invalidates saved query plans and cached expressions. Prepared statements still exist. Postgres can plan them again on the next execution. This affects other callers in the session, not just your extension.

`pguana.registerXactCallback` and `pguana.registerSubXactCallback` track transaction events in one backend. A savepoint rollback does not remove a registration. The callback and its argument must remain valid until you unregister them or the backend exits.

```zig
fn observe(event: pguana.XactEvent, _: ?*anyopaque) void {
    if (event == .abort) aborted +|= 1;
}

var aborted: usize = 0;

fn start() !void {
    try pguana.registerXactCallback(observe, null);
}

fn stop() void {
    pguana.unregisterXactCallback(observe, null);
}
```

Keep these callbacks infallible. Commit and abort notifications arrive after PostgreSQL decides the outcome. Do not issue SQL there. A subtransaction callback also receives the child and parent `SubTransactionId` values. These identify nested scopes, not database transaction IDs.

`pguana.transaction(fn)` is the top-level equivalent for code outside the executor, such as a background worker. `pguana.freshSnapshot()` pushes a new READ COMMITTED snapshot so the next query sees rows committed after the statement began. Keep it in a mutable variable and pop it with `end()`:

```zig
var snapshot = try pguana.freshSnapshot();
defer snapshot.end();
const count = try conn.execRowsOne(i64, "SELECT count(*) FROM t", .{});
```

# Catalog access

`pguana` catalog APIs wrap relation opens, system cache lookups, and simple catalog scans. Lock modes are named values such as `.access_share`, `.row_exclusive`, and `.access_exclusive`.

```zig
const relid = try pguana.relationOid(.{ .qualified = .{ .schema = "pg_catalog", .name = "pg_class" } });
var rel: pguana.Relation = try .open(relid, .access_share);
defer rel.close();

var scan: pguana.CatalogScan = try rel.catalogScan();
defer scan.close();
while (try scan.next()) |tuple| {
    const oid = try tuple.get(pguana.Oid, 0);
    _ = oid;
}
```

`pguana.Relation.open(oid, lock_mode)` takes `pguana.Oid` and `pguana.LockMode` and raises a PostgreSQL error for a missing relation; `tryOpen` returns null instead. `close` uses the lock mode recorded at open. `Relation` also exposes `oid()`, `name()`, `columnCount()`, and `columnName(col)`. `name()` and `columnName()` borrow the relcache entry and stay valid until `close` or a relcache invalidation rebuilds it. `catalogScan()` scans a system catalog with PostgreSQL's catalog snapshot and rejects non-catalog relations; close the scan before closing the relation. `catalogScanBy(cache, keys)` uses the cache's catalog index with the same typed key signature checks as syscache lookup. A scanned `Tuple` borrows the scan until the next `next()` or `close` and exposes 0-based `get(T, col)`, `getByName(T, name)`, `columnCount()`, and `columnName(col)`. String values from `Tuple.get` borrow the tuple or the current context after detoasting; `[]u8`, arrays and composites copy into the current memory context.

`Relation.persistence()` distinguishes permanent, unlogged and temporary relations. The temporary relation can belong to another session. `Relation.createdOrRewritten()` reports whether the current transaction created the relation or changed its storage locator. For example, `TRUNCATE` can change the locator without a change to the OID.

`Relation.kind()` returns a `pguana.RelationKind`. `owner()` and `namespaceOid()` return OIDs. `viewOptions()` returns null for a table or materialized view. For a view, it returns the `security_invoker` and `security_barrier` flags. Both default to false.

`try pguana.inheritanceChildren(parent, .access_share, .snapshot)` lists direct child OIDs for inheritance and partition trees. The list lives in the current memory context. Postgres retains child locks until transaction end. With `.none`, a child can disappear before you open it. `.snapshot` respects pending detaches visible to the active snapshot. `.include_detaching` includes those partitions until the catalog row disappears.

Look up a system cache by its typed `pguana.SysCache` entry and typed keys:

```zig
if (try pguana.lookupSysCache(.type_oid, .{type_oid})) |found| {
    var tuple = found;
    defer tuple.release();
    const name = try tuple.getByName(pguana.Name, "typname");
    _ = name.bytes();
}
```

The cache and key tuple are checked at comptime: the key count and each key type must match the cache's public catalog signature (`pguana.Oid`, `pguana.Name`, `[]const u8` for a `name`, `i16`, `i32`, `pguana.Char`, or `bool`). `lookupSysCache` returns null when no entry matches. The returned `SysCacheTuple` must be released exactly once with `release()`; values from `get(T, col)` and `getByName` borrow the cached tuple until that release, except detoasted strings, `[]u8`, arrays and composites, which copy into the current memory context. The two accessors validate the requested Zig type against the catalog column type before conversion. [The catalog example](https://github.com/baskingspot/pguana/tree/main/examples/catalog) opens relations, scans catalogs, uses indexed scans, and reads typed syscache fields.

# Triggers

Declare a trigger function by adding a `pguana.Trigger` parameter. The wrapper injects it; the SQL return type is `trigger` when the function returns `pguana.TriggerResult`. Set `.strict = .not_strict` on the function options and omit `.args` (it is empty because the trigger parameter is injected):

```zig
.functions = .{
    .before_insert = pguana.function(beforeInsert, .{ .strict = .not_strict }),
},
.sql = .{
    pguana.sql(
        "CREATE TRIGGER notes_before_insert BEFORE INSERT ON notes " ++
            "FOR EACH ROW EXECUTE FUNCTION before_insert();",
        .{ .name = "notes_before_insert" },
    ),
},

fn beforeInsert(trigger: pguana.Trigger) !pguana.TriggerResult {
    if (trigger.operation() != .insert) return .returnNull();
    var tuple = trigger.new() orelse return .returnNull();
    const body = try tuple.getByName(?[]const u8, "body");
    if (body) |value| {
        if (std.mem.eql(u8, value, "Fox")) {
            tuple = try tuple.setByName([]const u8, "body", "Bear");
        }
    }
    return .returnTuple(tuple);
}
```

`Trigger` exposes `name`, `when` (`.before`/`.after`/`.instead`), `level` (`.row`/`.statement`), `operation` (`.insert`/`.update`/`.delete`/`.truncate`), `old`, `new`, `args`, `relationName`, and `relationSchema`. `TriggerTuple` reads and writes columns with `get(T, col)`, `set(T, col, value)`, `setNull(col)`, `getByName(T, name)`, `setByName(T, name, value)`, and `setNullByName(name)`; each setter returns a new tuple and leaves the original unchanged. Set NULL by name with `setByName(?[]const u8, name, null)` or `setNullByName(name)`. It inspects columns with `columnCount`, `columnName`, and `columnText`. `TriggerResult` has `returnTuple` for a NEW or OLD row and `returnNull` to return NULL. `Trigger` views, `old()`/`new()` tuples, and `args()` borrow the trigger call and expire when it returns. `relationSchema()` and `columnText()` allocate in the current memory context; setter tuples allocate there too. `get` copies by-value columns and borrows string values from the tuple or a detoasted copy in the current memory context, while `[]u8`, arrays and composites copy into the current memory context.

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
    if (!enabled_guc.get()) return .off;
    return mode_guc.get();
}
```

`boolean`, `integer`, `real`, `string`, and `enumType` share `.name`, `.short`, `.long` (default empty), `.context` (default `.userset`; also `.internal`, `.postmaster`, `.sighup`, `.su_backend`, `.backend`, `.suset`), and `.flags` (raw PostgreSQL `GUC_*` bits, default `0`). `integer` and `real` require `.min` and `.max`; `string` defaults to empty and returns a borrowed slice from `get()`; `enumType` uses the enum tag names as the SQL setting values. Names follow PostgreSQL syntax: a segment that is a keyword such as `limit` or `verbose` needs quoting in `SET` (`SET myext."limit" = 10`). The custom declarations do not support check, assign, or show hooks; use `guc.checkString` for an existing string setting.

`examples/gucs` declares one of each kind. Its tests check the SQL function result before and after `SET`. `SHOW` alone only proves that Postgres stored the value.

## Read and override existing settings

`pguana.guc.get(T, name)` reads an existing PostgreSQL setting by name. `T` is `bool`, `i32`, `f64`, or `[]const u8`. Numeric values use PostgreSQL's base unit: `work_mem` returns kilobytes and `statement_timeout` returns milliseconds. A string result is allocated in the current memory context, like `pguana.allocator`.

```zig
const work_mem = try pguana.guc.get(i32, "work_mem");
const search_path = try pguana.guc.get([]const u8, "search_path");
```

An unknown name raises PostgreSQL's `unrecognized configuration parameter` error with SQLSTATE `42704` (`undefined_object`), and PostgreSQL's privilege checks apply. A value that does not parse as `T` raises `datatype_mismatch` (`42804`).

Override existing settings for a lexical scope with `pguana.GucScope`:

```zig
var scope: pguana.GucScope = .init();
defer scope.end();
try scope.set(i32, "work_mem", 8192);
try scope.set([]const u8, "search_path", "pg_catalog");
```

Use a scope inside a transaction. End nested scopes in reverse order. `scope.end()` restores **all** settings changed at its Postgres nest level, even changes from SQL. A subtransaction rollback leaves overrides from the outer scope intact.

Apply overrides before any SQL changes to the same setting at that level. Postgres requires this order for saved overrides. For another override after SQL, start a nested scope.

If a callback must preserve ordinary SQL changes, call `try scope.finish()` on success. Keep `defer scope.end()` for early returns. An ordinary `SET` replaces a saved override of the same setting. In that case `finish()` retains the SQL value. Neither method commits the transaction.

For optional tuning, `try scope.trySet(i32, "work_mem", 8192)` returns false if Postgres declines the change. It requests `USERSET` with `WARNING` severity. An `ERROR` from a hook still propagates. Use `set` for required changes.

Postgres checks privileges as it does for `SET`. It accepts unknown dotted names as custom placeholders. See [examples/gucs](https://github.com/baskingspot/pguana/tree/main/examples/gucs) for nested scopes and rollback.

## Check an existing string setting

Declare a typed check hook for an existing PostgreSQL string GUC with `pguana.guc.checkString(name, handler)`, and call `install()` from `.init` or `_PG_init`:

```zig
const app_name_check = pguana.guc.checkString("application_name", checkApplicationName);

fn checkApplicationName(
    value: ?[]const u8,
    source: pguana.GucSource,
) pguana.GucCheckResult {
    _ = source;
    const text = value orelse return .accept;
    if (text.len == 0) return .accept;
    if (!std.mem.startsWith(u8, text, "pguana-")) return .{ .reject = .{
        .message = "application_name must start with \"pguana-\"",
        .hint = "SET application_name = 'pguana-demo'",
    } };
    return .accept;
}

fn installHooks() !void {
    try app_name_check.install();
}
```

`install()` adds the hook for the backend session. It rejects unknown names, non-string settings and placeholders. It does not check the current value. The proposed value can be null. `source.isInteractive()` distinguishes interactive changes from sources such as configuration files.

The handler runs once per proposal. It can run outside a transaction. It must not raise a Postgres error. A successful check does not guarantee an assignment.

Do not set other parameters in the handler. Nested checks share diagnostic state. `RESET` and `SET ... TO DEFAULT` can restore saved values without another check. If the active value matters, read it at the point of use.

- `.accept` passes the proposal to the previous hook.
- `.replace` passes a copy of the replacement instead. A NUL byte or an allocation failure rejects the proposal.
- `.reject` skips the previous hook. Supply a message, detail, hint or SQLSTATE as needed. The default code is `.invalid_parameter_value`.

Return slices that outlive the handler, such as literals or a slice of the input. Never return a slice of a local buffer.

The previous hook can still reject or change the value. Its diagnostics pass through unchanged. For example, Postgres can expand a control character in `application_name` after your length check. See [examples/gucs](https://github.com/baskingspot/pguana/tree/main/examples/gucs).

# Roles

Postgres checks privileges against `current_user`. Inside a `SECURITY DEFINER` function, that is the function owner. To check whether the session user can switch to a role, use the session identity:

```zig
fn canReport() !bool {
    const role = pguana.role;
    const target = try role.findByName("reporting") orelse return false;
    return role.canSetRole(role.sessionUserId(), target);
}
```

| Identity       | Name                  | OID                     |
| -------------- | --------------------- | ----------------------- |
| Effective user | `currentUser()`       | `currentUserId()`       |
| Session user   | `sessionUser()`       | `sessionUserId()`       |
| Original login | `authenticatedUser()` | `authenticatedUserId()` |

`SET ROLE` changes the effective user. `SET SESSION AUTHORIZATION` also changes the session user. Neither changes the original login. `setRoleId()` returns the active `SET ROLE` target or null. SQL `current_role` means `current_user`, not that target.

For an absent role, `findByName` and `findByOid` return null. Use `oidFromName` or `nameFromOid` for SQLSTATE `42704` instead. Name slices expire at the next reset of the current memory context.

`hasRole(member, role, privilege)` checks the same privileges as `pg_has_role`. The [roles example](https://github.com/baskingspot/pguana/tree/main/examples/roles) compares those results against SQL.

# Names and relations

Postgres resolves names with its catalog rules. `pguana.QualifiedName` keeps unqualified and schema-qualified names distinct: `.unqualified` searches `search_path`, while `.qualified` uses the named schema. `findRelation` returns null for an absent relation; `relationOid` raises `undefined_table`:

```zig
fn relationOid(schema: ?[]const u8, name: []const u8) !?pguana.Oid {
    const target: pguana.QualifiedName = if (schema) |value|
        .{ .qualified = .{ .schema = value, .name = name } }
    else
        .{ .unqualified = name };
    return pguana.findRelation(target);
}
```

`findNamespace` and `namespaceOid` look up an explicit schema name. Existing schemas require `USAGE`, and `pg_temp` maps to the backend's temporary schema. `findNamespaceName` and `namespaceName` resolve an OID to a schema name. `searchPath(.full)` returns the active path including implicit `pg_catalog` and temporary entries; `searchPath(.explicit)` returns only the configured schemas. The list is valid until the current memory context resets.

`quoteIdentifier` and `QualifiedName.quoted()` use PostgreSQL's own quoting rules and allocate their result in the current memory context. A NUL byte in a name raises `invalid_text_representation`.

`RangeVar` views read raw parse nodes through `node.cast(pguana.RangeVar)` or create one with `RangeVar.fromName`. `find()` and `oid()` resolve without a relation lock; `resolve(lock, missing)` takes a `pguana.LockMode` such as `.access_share` and either raises or returns null for an absent relation. Names from `findNamespaceName`, `namespaceName`, `quoteIdentifier`, and `quoted()` expire when the current memory context resets. A `RangeVar` created by `fromName` and its copied strings live in that context too; a view from a parse node borrows the node.

`try pguana.NameParts.parse(text)` uses Postgres identifier rules. For example, `App."With.Dot"` has two parts: `app` and `With.Dot`. `parts.qualifiedName()` borrows a `QualifiedName` from one or two parts. It returns null for a longer name instead of silently dropping a catalog qualifier.

`pguana.findTextSearchConfig`, `pguana.findTextSearchDictionary` and `pguana.findCollation` accept a `QualifiedName`. Each returns an optional `Oid`. A missing name returns null. Other Postgres errors propagate. `try pguana.currentTextSearchConfig()` returns the current default configuration OID or null if unavailable.

`findFunction(name, arg_types)` resolves an exact function signature from a `pguana.QualifiedName` and a slice of `pguana.TypeOid` values through PostgreSQL's `LookupFuncName`. `findFunction` returns null when no function matches, while `functionOid` raises `undefined_function`; a missing explicit schema raises `invalid_schema_name` from `functionOid` and returns null from `findFunction`. Argument types must match in order, with no default-argument or variadic expansion, and procedures are ignored. Temporary name nodes live in the current memory context.

```zig
const signature = [_]pguana.TypeOid{ .int4, .text };
const target: pguana.QualifiedName = .{ .unqualified = "my_function" };
const found = try pguana.findFunction(target, &signature);
```

`TypeName.typeOid()` resolves a parsed `pguana.TypeName` to a `pguana.TypeOid` through PostgreSQL's `LookupTypeNameOid`; `TypeName.findTypeOid()` returns null for an absent type or explicit schema instead of raising. `typeOid()` raises `undefined_object` for a missing type and `invalid_schema_name` for a missing explicit schema. A parsed type name borrows the parse tree that produced it, and, as with `LookupTypeNameOid`, a shell type resolves to its OID.

# Objects and extensions

`pguana.ObjectAddress` identifies a PostgreSQL catalog object by catalog class, object OID, and optional subobject number. Construct addresses with `.relation(oid)`, `.function(oid)`, `.extension(oid)`, `.rewriteRule(oid)`, or `.at(.function, oid)` using `pguana.ObjectClass`. `.class()` returns the catalog class, and `.extensionOid()` returns the owning extension OID or null.

```zig
const address: pguana.ObjectAddress = .function(func_oid);
const ext_oid = (try address.extensionOid()) orelse return null;
```

`pguana.findExtension(name)` returns the extension OID or null without a pending error. `pguana.extensionOid(name)` raises `undefined_object` for a missing name. `pguana.extensions()` lists every row of `pg_extension`, and `pguana.extensionInfo(oid)` returns one row or null. `pguana.Extension` exposes `oid`, `name`, `version`, `owner`, `schema`, and `relocatable`. `pguana.extensionMembers(ext_oid)` returns the addresses recorded in `pg_depend` with extension dependency records. Auto-extension records (`'x'`) are dependencies, not membership, and are not included.

`pguana.dependencies(address)` returns rows where `address` is the dependent object. `pguana.dependents(address)` returns rows where it is the referenced object. Each `pguana.Dependency` carries `kind`, `dependent`, and `referenced`; `kind` is a `pguana.DependencyKind`. When `object_sub_id` is 0, the query matches the object and its subobjects, so a table address includes dependencies on its columns; a positive subobject number matches exactly. `pguana.extensionOf(address)` returns the owning extension OID or null. Results and copied names are allocated in the current memory context and remain valid after the catalog scan or syscache closes. The functions also live under `pguana.objects`. [The objects example](https://github.com/baskingspot/pguana/tree/main/examples/objects) lists extension members and views that depend on a table.

`pguana.resolveObjectRef(ref, lock)` raises an error for a missing object. `pguana.findObjectRef(ref, lock)` returns null if Postgres permits a missing target. Some lookups still require the parent relation. Unsupported target shapes raise `feature_not_supported`.

`try address.properties()` returns the direct owner and namespace OIDs from the catalog. A missing row returns null. A missing field means the object class has no such property. For example, a rewrite rule has no direct owner. A column uses the properties of its table. This lookup does not check privileges or lock the object.

For a known address, `try address.lock(.access_share)` locks the object until transaction end. A column locks its table. Shared objects such as roles use a cluster-wide lock. The lock does not establish that the object still exists. Check the catalog again after a wait. For a parsed name, prefer `resolveObjectRef` to combine lookup and lock acquisition.

Choose a lock other than `.none`. Postgres retains the lock until transaction end. The lookup closes any relation reference without release of the lock. The [objects example](https://github.com/baskingspot/pguana/tree/main/examples/objects) resolves `ALTER OWNER`, `SET SCHEMA` and `ALTER EXTENSION` targets.

# WAL inspection

`pguana.wal` reads the live cluster's WAL through PostgreSQL's `XLogReader`. `pguana.wal.currentLsn()` returns the flushed WAL position (the replay position on a standby); `flushLsn()` and `replayLsn()` return the two separately. `pguana.Lsn` (`pg_lsn`) and `pguana.Xid` (`xid`) are SQL value types, so LSNs and xids can cross function and SPI boundaries.

```zig
var reader: pguana.wal.Reader = try .init(.{ .start_lsn = start_lsn });
defer reader.deinit();
while (try reader.next()) |record| {
    if (record.lsn.value >= end_lsn.value) break;
    const rmgr = record.rmgrName() orelse "unknown";
    const kind = record.recordType() orelse "";
    const desc = try record.description();
    defer pguana.allocator.free(desc);
    _ = rmgr;
    _ = kind;
}
```

`Reader.init` takes `.start_lsn` and `.mode`: `.available` (default) stops at the end of WAL that exists now and returns `null`; `.wait` blocks for future WAL. The reader owns a child memory context and must be deinitialized before that context resets. `seek(lsn)` positions at the first valid record at or after `lsn`. A `Record` borrows the reader until the next `next`, `seek`, or `deinit`.

A record exposes `lsn`, `end_lsn`, `prev_lsn`, `total_len`, `xid`, `rmid`, `info`, `origin_id`, `top_level_xid`, and `main_data`. `main_data` borrows the reader's record buffer until the next `next`, `seek`, or `deinit`. `blocks()` yields each in-use `BlockRef`: its `id`, `locator`, `fork`, `blockno`, `flags`, image and data presence, `Image` metadata (`len`, `hole_offset`, `hole_length`, `hasHole()`, `compression()`), and borrowed `data` with the same reader lifetime. `restoreImage(block_id, &page)` restores a full-page image into a `[page_size]u8`. `rmgrName()` returns null for unknown or custom resource managers and otherwise borrows PostgreSQL's static name; `recordType()` returns `rm_identify`'s static name; `description()` copies `rm_desc` output into the caller's current memory context. The copy survives `next()` and `deinit()`. Free it after use in a long loop or let the context reclaim it.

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

fn onChange(
    _: *State,
    ctx: *pguana.logical.Context,
    _: pguana.logical.Transaction,
    rel: pguana.logical.Relation,
    change: pguana.logical.Change,
) !void {
    try ctx.emitFmt("{s} {s}", .{ @tagName(try change.kind()), rel.name() });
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

`startup` runs once when a slot is created (`is_init = true`, with no options) and again at each decode start (`is_init = false`, with the slot options). It returns the state value; pguana allocates it in the decoding context and passes `*State` to the other callbacks. `.begin`, `.change`, and `.commit` are required; `.truncate`, `.message`, `.skip_origin`, and `.shutdown` are optional. Callback error unions propagate as PostgreSQL errors at the boundary; callbacks that return nothing may use `pguana.fail`. `.skip_origin(state, ctx, origin_id) bool` returns true to skip changes from that replication origin. Streaming and two-phase callbacks are not part of the API yet.

`OutputOptions` sets `output_type` (`.binary` by default, or `.textual`) and `receive_rewrites`. `Context` exposes `options()`, `slotName()`, `memoryContext()`, `allocator()` (pinned to the decoding context), and output methods: `prepareWrite(last_write)`, `append(bytes)`, `appendByte`, `appendFmt`, `write(last_write)`, and the single-write `emit(bytes)` and `emitFmt(fmt, args)`. Only call write methods from writable callbacks (`begin`, `change`, `truncate`, `commit`, `message`); one `write` becomes one output row in `pg_logical_slot_get_changes` or one `pg_recvlogical` frame.

During change callbacks, `pguana.allocator` uses a scratch context that pguana resets after each callback. Use `ctx.allocator()`, which is pinned to the decoding context, for data that must outlive the callback or the decoding step. `ctx.slotName()` borrows the replication slot's name. `Transaction.private()` and `setPrivate()` store only an opaque pointer that the caller must keep alive. `Options` reads the slot options: `get(name)`, `getString`, `getBool` (booleans use PostgreSQL's `true`/`false`, `on`/`off`, `yes`/`no`, `1`/`0`; a bare option means true), `getInt`, `rejectUnknown(allowed)`, and `iterator()`. Option names and values borrow the slot option list or the callback context and expire when the callback returns. Repeated names use the last value. The `startup` callback returns the plugin state, which pguana copies into the decoding context; keep any slices in it in decoding-context, static or owned memory.

- `Transaction`: `xid()`, `topLevelXid()`, `gid()`, `firstLsn()`, `finalLsn()`, `endLsn()`, `originId()`, `originLsn()`, `xactTime()`, `private()`/`setPrivate()`. `gid()` borrows the reorder-buffer transaction for the callback.
- `Relation`: `oid()`, `relNumber()`, `name()`, `namespaceOid()`, `schemaName()`, `columnCount()`, `columnName(col)`, `columnType(col)`, `isRewrite()`. `name()` and `columnName()` borrow the relation and its descriptor for the callback; `schemaName()` allocates in the current memory context.
- `Tuple`: `get(T, col)`, `getByName`, `columnText(col)`, `columnCount()`, `columnName(col)`, `isNull(col)`, `isUnchangedToast(col)`. `columnText` returns text from the type's output function in the current memory context. An unchanged on-disk TOAST column raises `feature_not_supported`. The tuple, its column names, and string values borrowed by `get` expire when the callback returns. Values copied by `get` use the callback scratch context, so copy with `ctx.allocator()` to keep them.
- `Change`: `kind()` (`.insert`, `.update`, `.delete`), `lsn()`, `originId()`, `oldTuple()`, `newTuple()`, `relationLocator()`, `truncateInfo()`. Each view borrows the change or callback until it returns. An UPDATE that changes no replica-identity column has no old tuple unless the table uses `REPLICA IDENTITY FULL`.
- `Message`: `lsn`, `transactional`, `prefix`, `payload` (length-delimited bytes), and `txn`. `prefix` and `payload` borrow the callback arguments and expire when it returns.
- `TruncateInfo`: `cascade()`, `restartSequences()`. It borrows the change for the callback.

To run a plugin, the server needs `wal_level = logical`, and PostgreSQL 18 and 19 require the plugin name in `output_plugin_libraries` (the default is `'pgoutput, test_decoding'`). Put those lines in `.postgresql_conf` for in-backend tests, in `tests/regress/postgresql.conf` for regression tests, and in the project-root `postgresql.conf` for the dev cluster. For a library named `logical`, set `output_plugin_libraries = 'logical'` in the test cluster. To see a change, insert a row after you create the slot:

```sql
CREATE TABLE notes_for_slot (body text);
SELECT pg_create_logical_replication_slot('notes_slot', 'logical');
INSERT INTO notes_for_slot VALUES ('hello');
SELECT lsn, xid, data FROM pg_logical_slot_get_changes('notes_slot', NULL, NULL, 'include-xids', '0');
SELECT pg_drop_replication_slot('notes_slot');
DROP TABLE notes_for_slot;
```

The plugin above emits text and accepts only `include-xids`. The [full example](https://github.com/baskingspot/pguana/tree/main/examples/logical) also accepts `format=binary` with `pg_logical_slot_get_binary_changes`. `pg_logical_slot_peek_changes` does not consume changes. A thin SQL wrapper over a slot function should revoke EXECUTE from PUBLIC in a `.sql` block when only a role should read changes.

# C API and hooks

`pguana.c` exposes the PostgreSQL 18 or 19 server headers that you build against. For version-specific internals, isolate direct access in a small typed function. Document the PostgreSQL invariant that makes the access valid. Use `pguana.guard.call` for calls that can raise `ERROR`.

`pguana.block_size` is the size of a data page in bytes. `pguana.dataDirectory()` borrows the server path directly from `DataDir` and returns null before initialization. This access does not check SQL privileges. Do not return the path to unprivileged callers.

## Parse SQL

`pguana.parse.raw(sql)` runs PostgreSQL's raw parser and returns a borrowed `pguana.List(pguana.RawStmt)`. Use `pguana.Node.tag()` or a checked `cast()` to inspect statement nodes:

```zig
fn hasUpdateWhere(sql: []const u8) !bool {
    const statements = pguana.parse.raw(sql) catch |e| {
        if (pguana.consumeError(e, .syntax_error)) return false;
        return e;
    };
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const update = stmt.cast(pguana.UpdateStmt) orelse continue;
        return update.hasWhereClause();
    }
    return false;
}
```

`pguana.parse.raw` rejects embedded NUL bytes. A syntax error returns `error.PgError` with the SQLSTATE and message in `pguana.currentError()`, but does not poison the transaction; use `pguana.consumeError(e, .syntax_error)` to handle it. Query cancellation is never recovered: it stays pending and fails the statement. The statement list and nodes borrow the current memory context, so copy anything you need after that context resets. `pguana.List(T)` also wraps pointer, `i32`, `pguana.Oid`, and `pguana.Xid` list elements.

Statements that carry PostgreSQL `DefElem` options expose a checked `pguana.StatementOptions` view: `CopyStmt.options()`, `CreateFunctionStmt.options()`, `AlterFunctionStmt.actions()`, `DefineStmt.definition()`, `AlterForeignServerStmt.options()`, and `CreateStmt.options()`. Iterate or index the options, or use `find(name)` for the first option with that unqualified name. `DefElem.name()` and `namespace()` return option names, `action()` returns `.set`, `.add`, or `.drop` (or null when unspecified), and `location()` returns the SQL byte offset.

Argument accessors follow PostgreSQL's `defGet*` rules. `string()` converts integers and floats to literal text, booleans to `"true"`/`"false"`, type names and name lists to their formatted names, and `*` to `"*"`. `boolean()` treats a bare option as true and accepts 0, 1, true, false, on, and off case-insensitively. `typeName()` accepts a `TypeName` or a quoted string and returns a `pguana.TypeName`; use its `qualifiedName()` for the name parts. `qualifiedName()` accepts a `TypeName`, a list of strings, or a quoted string and returns a `pguana.NameParts` with `len()`, `get()`, and `iterator()`. For a `syntax_error`, use `pguana.consumeError(e, .syntax_error)` as for a parse error. The option list, names, and synthesized strings and lists borrow the current memory context. Do not keep them after it resets.

```zig
fn copyFormat(sql: []const u8) !?[]const u8 {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return null;
    const stmt = raw.stmt() orelse return null;
    const copy = stmt.cast(pguana.CopyStmt) orelse return null;
    const options = try copy.options();
    const option = try options.find("format") orelse return null;
    const value = try option.string();
    return value;
}

fn functionStrict(sql: []const u8) !?bool {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return null;
    const stmt = raw.stmt() orelse return null;
    const options = if (stmt.cast(pguana.CreateFunctionStmt)) |create|
        try create.options()
    else if (stmt.cast(pguana.AlterFunctionStmt)) |alter|
        try alter.actions()
    else
        return null;
    const option = try options.find("strict") orelse return null;
    const value = try option.boolean();
    return value;
}
```

`pguana.CreateExtensionStmt`, `pguana.AlterExtensionStmt`, and `pguana.AlterExtensionContentsStmt` inspect extension DDL. They expose `extensionName()`, `options()` as `StatementOptions`, `CreateExtensionStmt.ifNotExists()`, and for ADD/DROP `action()` (`.add` or `.drop`), `objectType()`, and `object()`. `pguana.AlterOwnerStmt` adds `newOwner()` returning a `pguana.RoleSpec` (`.kind()` is `.name`, `.current_role`, `.current_user`, `.session_user`, or `.public`, with `name()` for the explicit name); `pguana.AlterObjectSchemaStmt` adds `newSchema()` and `missingOk()`.

`object()` returns a `pguana.ObjectRef`: a `pguana.ObjectType` kind and a typed `target`, both borrowed from the parse tree. `target` separates `.relation` (`RangeVar`), `.name` (a single or qualified `NameParts`), `.access_method` (an operator class or family and its `USING` method), `.type_name`, `.routine` (`ObjectWithArgs` with `name()`, `arguments()`, and `argumentsUnspecified()`), `.cast`, `.transform`, and `.large_object` (`Oid`). These wrappers read the parse tree only; they do not resolve catalog addresses. The [parser example](https://github.com/baskingspot/pguana/tree/main/examples/parser) turns them into `ddl_event(sql)` and `ddl_inventory(sql)` tables.

`AlterFunctionStmt.objectType()` reports `.function`, `.procedure`, or `.routine`, and `object()` returns the typed `.routine` `ObjectRef`; `actions()` still returns the option list. `DefineStmt.objectType()` reports the `ObjectType` for `CREATE AGGREGATE`, `OPERATOR`, `TYPE`, `COLLATION`, and `TEXT SEARCH` statements. `name()` returns `NameParts`. `object()` wraps that name in an `ObjectRef`, without an aggregate signature. `definition()` returns the options. The methods `oldStyle()`, `ifNotExists()`, and `replace()` report the flags. `pguana.AlterTsDictionaryStmt` inspects `ALTER TEXT SEARCH DICTIONARY` with `name()`, `objectType()` (always `.tsdictionary`), `object()`, and `options()` for its `DefElem` list. These views read the raw tree without resolving names or applying DDL.
`VariableSetStmt` represents `SET`, `SET LOCAL`, and `RESET` statements. `name()` returns the setting name, or null for `RESET ALL`. `kind()` returns a `pguana.VariableSetKind` (`.set_value`, `.set_default`, `.set_current`, `.set_multi`, `.reset`, or `.reset_all`), and `scope()` returns `.session` or `.local`. `values()` returns the raw value nodes: `SET` values are `RawConstant` nodes with `isNull()` and a typed `value()` (`.integer`, `.float`, `.boolean`, `.string`, or `.bit_string`), while `SET TIME ZONE` can also supply a `TypeCast` node. `formatted()` calls PostgreSQL's `ExtractSetVariableArgs` to flatten and quote the value as a GUC string, returning null when the statement has no value (`DEFAULT`, `RESET`, `RESET ALL`, or `SET TRANSACTION`). `FROM CURRENT` can invoke a GUC show hook. Use a subtransaction for recovery from format errors.

`AlterRoleStmt` exposes `role()` as a `pguana.RoleSpec` and `options()` as a checked `pguana.StatementOptions`; `ALTER ROLE ... CONNECTION LIMIT` is the `connectionlimit` option. `AlterRoleSetStmt` exposes the optional `role()` (`ALTER ROLE ALL` has none), the optional `database()`, and the embedded `VariableSetStmt` through `set()`. A `RoleSpec` keeps `kind()` (`.name`, `.current_role`, `.current_user`, `.session_user`, or `.public`) and `name()` (null for special targets). `find()` resolves the role ID through PostgreSQL's `get_rolespec_oid` and returns null for a missing name or `PUBLIC` without a pending error; `oid()` raises `undefined_object` instead. `CURRENT_USER` and `CURRENT_ROLE` resolve to the effective user, and `SESSION_USER` resolves to the session user.

```zig
fn alterRoleLimit(sql: []const u8) !?i32 {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return null;
    const stmt = raw.stmt() orelse return null;
    const alter = stmt.cast(pguana.AlterRoleStmt) orelse return null;
    const role = try alter.role();
    if (role.kind() == .name) _ = try role.find();
    const options = try alter.options();
    const option = try options.find("connectionlimit") orelse return null;
    const text = try option.string();
    const limit = try std.fmt.parseInt(i32, text, 10);
    return limit;
}

fn setSearchPath(sql: []const u8) !?[]const u8 {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return null;
    const stmt = raw.stmt() orelse return null;
    const set = stmt.cast(pguana.VariableSetStmt) orelse return null;
    const name = set.name() orelse return null;
    if (!std.mem.eql(u8, name, "search_path")) return null;
    return set.formatted();
}
```

The [roles example](https://github.com/baskingspot/pguana/tree/main/examples/roles) exercises `ALTER ROLE ... CONNECTION LIMIT`, `SET search_path`, `SET LOCAL`, `RESET`, and role-spec resolution.

For raw PostgreSQL calls that can change state, use a [subtransaction](#spi-and-transactions).

### Table DDL

Raw CREATE TABLE and ALTER TABLE nodes expose typed borrowed views without running parse analysis or changing the tree. `CreateStmt.relation()` returns the target `RangeVar`; `tableElements()` returns the raw element list, which mixes `ColumnDef`, `TableLikeClause`, and `Constraint` nodes, so cast each with `Node.cast`. `ColumnDef` exposes `name()`, `typeName()`, `rawDefault()`, and `constraints()`. In the raw tree, a CREATE TABLE column `DEFAULT` is a `Constraint` with `kind() == .default` and `rawExpression()`; PostgreSQL moves it to `raw_default` during analysis. `ALTER TABLE ... ALTER COLUMN TYPE ... USING` instead stores the USING expression in `ColumnDef.rawDefault()`. `Constraint.rawExpression()` and `ColumnDef.rawDefault()` return raw `Node` expressions; `Node.cast(pguana.RawConstant)` reads a literal through `value()` as an integer, float, boolean, string, bit string, or SQL NULL.

`CreateStmt.inhRelations()` lists INHERITS or PARTITION OF parents as `RangeVar`s, and `partitionParent()` returns the single parent of a partition. `partitionSpec()` returns the `PartitionSpec` from PARTITION BY with `strategy()` and `keys()`; each `PartitionElem` exposes `name()`, `expression()`, `collation()`, and `opclass()`, with `NameParts` for the latter two. `partitionBound()` returns the `PartitionBoundSpec` from PARTITION OF ... FOR VALUES with `strategy()`, `isDefault()`, `modulus()`, `remainder()`, `listDatums()`, `lowerDatums()`, and `upperDatums()`. In the raw tree the datum lists hold raw expressions, not analyzed `PartitionRangeDatum` nodes. A `TableLikeClause` from `tableElements()` exposes `relation()` and `options()`, a set of `TableLikeOption` values; a plain LIKE has no flags until analysis.

`try bound.resolve(.lower, 0)` inspects the first lower bound. Use `.upper` for the upper bound or `.list` for a list partition. An absent position returns null. A value is `.minvalue`, `.maxvalue` or `.expression`. Postgres analyzes a copy before conversion to the partition key type. Analysis can call type input functions. It does not evaluate or validate the final bound.

`try alter.lockMode()` asks Postgres for the strongest lock across all `ALTER TABLE` subcommands. `index.lockMode()` reports the initial table lock for `CREATE INDEX`. `index.concurrently()` identifies `CONCURRENTLY`. Neither lookup acquires a lock.

`AlterTableStmt.relation()` names the altered table and `commands()` returns the checked list of `AlterTableCmd`s. `AlterTableCmd.action()` is a non-exhaustive `AlterTableAction`; `name()` returns the column or object name when present; `definition()` is the raw payload, with checked `columnDef()`, `partition()`, `constraint()`, and `parent()` casts for the subcommands that carry them. ATTACH and DETACH PARTITION carry a `PartitionCmd` from `partition()` with `relation()`, `bound()`, and `concurrent()`. ALTER COLUMN TYPE carries a `ColumnDef` whose `typeName()` and `rawDefault()` are the new type and USING expression.

`try alter.resolveUsing(index)` analyzes a copy of an `ALTER COLUMN TYPE ... USING` expression against the original table. The index counts all subcommands from zero. An absent clause or index returns null without a table lookup. Postgres retains the statement lock until transaction end. The expression type precedes conversion to the target type. Analysis can call type input functions.

The same `relation()` method gives the table target across `CreateStmt`, `AlterTableStmt`, `IndexStmt`, `CreateTrigStmt`, `CreatePolicyStmt`, and `AlterPolicyStmt`; `TableLikeClause.relation()` and `PartitionCmd.relation()` name their referenced relation. A malformed raw node without a target raises `internal_error`; list and payload accessors that check tags raise `internal_error` on a mismatch. Everything borrows the parse tree or the current memory context. The [Parser example](https://github.com/baskingspot/pguana/blob/main/examples/parser/src/root.zig) builds `ddl_target(sql)` and `table_columns(sql)` on these views.

```zig
fn ddlTarget(sql: []const u8) !?[]const u8 {
    const statements = try pguana.parse.raw(sql);
    var iterator = statements.iterator();
    while (iterator.next()) |raw_stmt| {
        const stmt = raw_stmt.stmt() orelse continue;
        const target = if (stmt.cast(pguana.CreateStmt)) |create|
            try create.relation()
        else if (stmt.cast(pguana.AlterTableStmt)) |alter|
            try alter.relation()
        else if (stmt.cast(pguana.IndexStmt)) |index|
            try index.relation()
        else if (stmt.cast(pguana.CreateTrigStmt)) |trigger|
            try trigger.relation()
        else if (stmt.cast(pguana.CreatePolicyStmt)) |policy|
            try policy.relation()
        else
            continue;
        const name = target.qualifiedName() orelse return null;
        return try name.quoted();
    }
    return null;
}
```

### Publications

`pguana.CreatePublicationStmt` and `pguana.AlterPublicationStmt` inspect `CREATE PUBLICATION` and `ALTER PUBLICATION` parse trees without resolving names or changing the tree. Both expose `name()`, `options()` as a checked `pguana.StatementOptions`, `targets()` as a `pguana.List(pguana.PublicationObjSpec)` in source order, and `forAllTables()`. `forAllSequences()` reports PostgreSQL 19 `ALL SEQUENCES` and returns false before 19. `AlterPublicationStmt.action()` returns a `pguana.PublicationAction`: `.add`, `.drop`, or `.set`. The options-only `SET (...)` form reports `.set`, although PostgreSQL leaves its raw action at the zero value.

`PublicationObjSpec.kind()` returns a `pguana.PublicationObjectKind`: `.table`, `.schema`, `.current_schema`, or PostgreSQL 19 `.except_table`. `name()` returns the schema name for `.schema` targets, `table()` returns a `PublicationTable` for table and `EXCEPT` targets, and `location()` returns the SQL byte offset. `PublicationTable.relation()` returns the target `RangeVar`; `columns()` returns a `List(ColumnName)` whose entries have `name()`; `whereClause()` returns the raw `WHERE` filter as a `pguana.Node` without analyzing it; and `isExcept()` reports PostgreSQL 19 `EXCEPT` membership, always false before 19. In PostgreSQL 19, `FOR ALL TABLES EXCEPT (...)` sets `forAllTables()` and puts the excluded tables in `targets()` as `.except_table` targets. All returned nodes, lists and strings borrow the parse tree until the current memory context resets. The [Parser example](https://github.com/baskingspot/pguana/blob/main/examples/parser/src/root.zig) builds `publication_targets(sql)` on these views.

```zig
fn publicationTables(sql: []const u8) !void {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return;
    const stmt = raw.stmt() orelse return;
    const create = stmt.cast(pguana.CreatePublicationStmt) orelse return;
    const options = try create.options();
    if (try options.find("publish")) |publish| {
        _ = try publish.string();
    }
    var targets = (try create.targets()).iterator();
    while (targets.next()) |target| {
        if (target.kind() != .table) continue;
        const table = target.table() orelse continue;
        _ = try table.relation();
        var columns = (try table.columns()).iterator();
        while (columns.next()) |column| {
            _ = try column.name();
        }
        _ = table.whereClause();
    }
}
```

### Event triggers, rules and statistics

`pguana.CreateEventTrigStmt` inspects `CREATE EVENT TRIGGER` parse trees. `name()` returns the trigger name, `eventName()` the event name, `whenClause()` returns the `WHEN` filters as a checked `pguana.StatementOptions` whose `DefElem` arguments are tag lists readable with `qualifiedName()`, and `functionName()` returns the called function as `pguana.NameParts`. The raw parser accepts unknown event names and tags; PostgreSQL validates them when it creates the trigger.

`pguana.RuleStmt` inspects `CREATE [OR REPLACE] RULE` parse trees. `relation()` returns the target `RangeVar`, `name()` the rule name, `event()` a `pguana.Command` (`.select`, `.update`, `.insert`, or `.delete`), `instead()` and `replace()` the clauses, `whereClause()` and `hasWhereClause()` the raw qualification, and `actions()` the raw action statements as `pguana.List(pguana.Node)`. `DO NOTHING` has an empty action list.

`pguana.CreateStatsStmt` inspects `CREATE STATISTICS` parse trees. `name()` returns the possibly schema-qualified object name as `pguana.NameParts` and is empty when the statement omits it. `statTypes()` returns the requested kinds (`ndistinct`, `dependencies`, `mcv`) as `pguana.NameParts`, `expressions()` returns a `pguana.List(pguana.StatsElem)` whose entries have `name()` or `expression()`, and `relations()` returns the `FROM` relations as `pguana.List(pguana.RangeVar)`. `ifNotExists()`, `transformed()`, `comment()`, and `owner()` expose the remaining fields; raw parser statements leave `transformed()` false, `comment()` null, and `owner()` null. All three views borrow the parse tree and do not resolve names or change the tree. The [Parser example](https://github.com/baskingspot/pguana/blob/main/examples/parser/src/root.zig) builds `event_triggers(sql)`, `rules(sql)`, and `statistics_objects(sql)` on them.

```zig
fn eventTriggerTags(sql: []const u8) !?[]const u8 {
    const statements = try pguana.parse.raw(sql);
    const raw = statements.get(0) orelse return null;
    const stmt = raw.stmt() orelse return null;
    const create = stmt.cast(pguana.CreateEventTrigStmt) orelse return null;
    const when = try create.whenClause();
    const option = try when.find("tag") orelse return null;
    const tags = try option.qualifiedName();
    if (tags.isEmpty()) return null;
    var out: std.ArrayList(u8) = .empty;
    var iterator = tags.iterator();
    while (iterator.next()) |tag| {
        if (out.items.len > 0) try out.append(pguana.allocator, ',');
        try out.appendSlice(pguana.allocator, tag);
    }
    const value = try out.toOwnedSlice(pguana.allocator);
    return value;
}
```

## Inspect maintenance commands

`DropStmt.targets()` returns borrowed object references in source order. PostgreSQL stores a schema name as one string and a table name as a list of identifiers. Both yield the `.name` variant of `ObjectRef.target`. A function signature yields `.routine`.

```zig
fn inspectDrop(drop: pguana.DropStmt) !void {
    var targets = (try drop.targets()).iterator();
    while (try targets.next()) |ref| {
        switch (ref.target) {
            .name => |parts| pguana.log.notice("name has {d} parts", .{parts.len()}),
            else => continue,
        }
    }
}
```

`VacuumStmt.isVacuum()` distinguishes `VACUUM` from a standalone `ANALYZE`. Both expose `options()` and `relations()`. An empty list of relations means all eligible relations.

`ReindexStmt.kind()` identifies the target. For an index or table, read `relation()`. For a schema or database, read `name()`. Use `try stmt.concurrently()` for `REINDEX` and `stmt.concurrently()` for `REFRESH MATERIALIZED VIEW`.

## Hooks

Install the common hooks from `_PG_init` with the typed wrappers. Call `args.next()` to forward to the previous hook (or, for `process_utility`, PostgreSQL's `standard_ProcessUtility` when no previous hook exists):

```zig
.init = init,

fn init() void {
    pguana.hooks.process_utility.set(processUtilityHook);
    pguana.hooks.post_parse_analyze.set(postParseAnalyzeHook);
}

fn processUtilityHook(args: *const pguana.ProcessUtilityArgs) void {
    if (args.utilityTag() == .truncate and !args.isSuperuser()) {
        pguana.fail(.raise_exception, "only superusers can truncate", .{});
    }
    args.next();
}

fn postParseAnalyzeHook(args: *const pguana.PostParseAnalyzeArgs) void {
    if (args.commandType() == .delete and !args.hasWhereClause()) {
        pguana.fail(.raise_exception, "DELETE requires a WHERE clause", .{});
    }
    args.next();
}
```

`process_utility.Args` exposes the hook arguments (`pstmt`, `query_string`, `read_only_tree`, `context`, `params_list`, `query_env`, `dest`, `completion_tag`) and `utilityTag()`, `isSuperuser()`, and `next`. `post_parse_analyze.Args` exposes `pstate`, `query`, `jstate`, `commandType()`, `hasWhereClause()`, and `next`. Call `.remove()` to restore the previous hook.

If your hook owns resources across the call to the next hook, use `try args.nextGuarded()` in a fallible helper. A Postgres error inside `args.next()` can skip the caller's `defer`. Rethrow at the hook boundary after the helper returns.

In a `post_parse_analyze` hook, Postgres has already resolved function names. This visitor stops at the first function or operator with a known implementation:

```zig
const FirstCall = struct {
    id: ?pguana.Oid = null,

    pub fn visit(self: *FirstCall, node: pguana.Node) pguana.Error!pguana.Visit {
        self.id = node.functionId() orelse return .descend;
        return .stop;
    }
};

fn firstCall(args: *const pguana.PostParseAnalyzeArgs) !?pguana.Oid {
    const query = args.analyzedQuery() orelse return null;
    var visitor: FirstCall = .{};
    _ = try query.walk(&visitor);
    return visitor.id;
}
```

A `SELECT` can contain a `DELETE` in a `WITH` clause. The hook reports the outer command. In the visitor, use `node.cast(pguana.Query)` and read each `query.commandType()` and `query.hasWhereClause()` separately. A qualification such as `WHERE true` does not guarantee a selective predicate.

Use `args.statement()` in a utility hook or `query.utility()` after analysis. Both return a borrowed `?pguana.Node`. For `EXPLAIN`, `CREATE TABLE AS` and `DECLARE CURSOR`, `node.innerStatement()` returns the enclosed statement. Check its tag before you treat it as an analyzed query.

One SQL statement can trigger several callbacks. For `EXPLAIN CREATE TABLE AS SELECT`, Postgres invokes the analysis hook for `EXPLAIN`, `CREATE TABLE AS` and `SELECT`. If you follow `innerStatement()` each time, you visit the same `SELECT` three times.

Never edit a cached utility statement. Call `const copy = try args.copyForRewrite();` before a change. Obtain the target from `copy.statement()`. `try target.qualify("archive")` sets the schema only if none is present. Forward the copy once with `try copy.nextGuarded()`. The plan copy belongs to the current context. The other arguments expire when the hook returns.

For `COPY FROM`, `try stmt.resolveWhere()` analyzes a copy of the predicate against the target columns. Without a `WHERE` clause it returns null. Otherwise Postgres takes a row-exclusive lock until transaction end. Analysis does not copy rows or check all permissions. Use a subtransaction for recovery.

For `EXECUTE`, `stmt.parameters()` returns a list of raw argument nodes. `try stmt.resolve(0)` analyzes a copy of the first argument before coercion to the prepared parameter type. The result is a `?pguana.Expression`. Use `try expr.typeOid()` for its type or `try expr.walk(&visitor)` for its tree. Analysis can invoke type input functions and raise errors. It is not a sandbox.

In a visitor, `node.expression()` returns a view for recognized value expressions. Use `try expr.typeOid()` to read the result type. A query or range table entry returns null. Use this method only on analyzed trees.

`Query.walk` skips utility statements. For `CALL`, use `query.utility()` and then `stmt.callExpression()`. The result includes the resolved procedure and its input arguments. The raw parser has no procedure ID and returns null.

`node.functionId()` identifies the routine for a function, aggregate, window function or operator. `node.operatorId()` identifies the operator itself. The two IDs refer to different catalogs. `node.collationId()` reports an explicit `COLLATE` clause.

Use `node.cast(pguana.Constant)` for an analyzed literal. `literal.typeOid()` preserves the type even when `literal.value()` returns null for SQL NULL. For `regclass` and other object references, `literal.objectId()` returns the OID. An integer with the same value is not an object reference.

`pguana.ObjectAddress.fromConstant(literal)` pairs a `reg*` OID with its catalog, without a lookup. A plain `oid`, SQL NULL or the invalid OID returns null. `pguana.ObjectClass.fromRegType(type_oid)` identifies the catalog from the type alone.

The walk visits the query before its children. It includes subqueries and range table entries, but skips the payload of utility statements. The nodes belong to Postgres. Keep only the copied OID after the hook returns.

For other hook globals, `pguana.hookFn(HookType)` turns an optional hook pointer type into its function type so parameter types can be read with `@typeInfo`. A hook callback returns nothing, so raise with `pguana.fail(.raise_exception, "message", .{})` (or `pguana.rethrow(pguana.raise(...))`). Fixed-size C string buffers use `pguana.print(buf, text)`, a NUL-terminating copy shorthand.

## Inspect an execution plan

`pguana.hooks.executor_run` runs each time the executor advances a query. A cursor can cause several calls for one plan. The plan belongs to PostgreSQL. Do not retain pointers after the hook returns.

```zig
fn onRun(args: *const pguana.ExecutorRunArgs) void {
    if (args.plannedStatement()) |stmt| {
        var scans: CountScans = .{};
        _ = stmt.walk(&scans) catch |e| pguana.rethrow(e);
        pguana.log.debug("{d} sequential scans in plan", .{scans.count});
    }
    args.next();
}

const CountScans = struct {
    count: usize = 0,

    pub fn visit(self: *CountScans, node: pguana.Plan) pguana.Error!pguana.Visit {
        if (node.cast(pguana.SeqScan) != null) self.count += 1;
        return .descend;
    }
};
```

Install the handler with `pguana.hooks.executor_run.set(onRun)`. Forward each call once. Without `args.next()` or `try args.nextGuarded()`, PostgreSQL does not execute the plan.

`PlannedStatement.walk` visits the main tree and each non-null subplan. `Plan.walk` visits only that subtree. `try scan.relationOid(stmt)` resolves a sequential scan through the range table. The presence of a node does not prove that PostgreSQL ran it.

`walkExpressions` visits target lists, qualifications, initialization plans, function scan expressions and custom scan expressions. It omits other node-specific fields such as join conditions and index qualifications. Do not use it as an exhaustive list of function calls.

## Observe object access

Install an object hook with `pguana.hooks.object_access.set(handler)`. The handler takes `*const pguana.ObjectAccessArgs`. Read `args.event` and `args.address()`. The optional payloads, such as `args.postCreate()` and `args.namespaceSearch()`, expire when the hook returns.

Call `args.next()` to preserve the previous hook. For a namespace search, `search.deny()` can change the result to false but cannot reverse an earlier denial. If `search.ereportOnViolation()` is true, report the denial as an error.

## Instrument function calls

Postgres calls a function manager hook before and after a function runs. Install the hook from `_PG_init`. This example counts calls at each call site:

```zig
var tracked: pguana.Oid = .invalid;

fn init() void {
    pguana.hooks.fmgr.set(.{ .needs = needsHook, .hook = countCall });
}

fn needsHook(oid: pguana.Oid) bool {
    return tracked.isValid() and oid.value == tracked.value;
}

fn countCall(args: *const pguana.FunctionHookArgs) void {
    if (args.event != .start or !needsHook(args.oid)) return;
    const calls = args.getOrInit(u64, 0) catch |e| pguana.rethrow(e);
    calls.* +|= 1;
}
```

Set `tracked` to a function OID before Postgres prepares the call. Postgres checks `needs` when it builds call information. Built-in functions bypass the hook. A `SECURITY DEFINER` function or a function with a `SET` clause can reach the hook even when `needs` returns false.

`getOrInit` allocates once in the call site's context. Use the same type with `args.state(T)` on later events. Each call site has separate storage. The previous hook keeps its own private slot.

By default the previous hook wraps the handler: it receives `.start` first and `.end` or `.abort` last. Set `.order = .outer` to wrap the previous hook instead:

```zig
pguana.hooks.fmgr.set(.{ .needs = needsHook, .hook = countCall, .order = .outer });
```

An outer handler receives `.start` before the previous hook and `.end` or `.abort` after it, so a timer covers the previous hook. If the previous hook raises on `.start` or `.end`, the outer handler receives a balancing `.abort` and the original error report propagates. `pguana.FunctionHookOrder` names the order type.

On success, Postgres sends `.end`. On error, it sends `.abort` while the original error is still active. Do not allocate, panic or raise errors in the abort callback. A second error can replace the first. A previous hook that raises from `.abort` can replace the original error and skip the outer handler's `.abort`.

Install, replace or remove handlers only between calls. `pguana.hooks.fmgr.remove()` disables the handler. It restores the previous hook if no later hook wraps it.

## Observe relation privileges

Postgres calls `ExecutorCheckPerms_hook` after its own relation checks pass. Install a handler from `_PG_init` with `pguana.hooks.executor_check_perms.set(handler)`:

```zig
var watched: pguana.Oid = .invalid;

fn init() void {
    pguana.hooks.executor_check_perms.set(observePrivileges);
}

fn observePrivileges(
    args: *const pguana.ExecutorCheckPermsArgs,
) pguana.Error!pguana.PermissionDecision {
    var permissions = try args.permissionInfos();
    var infos = permissions.iterator();
    while (infos.next()) |info| {
        if (info.relation().value == watched.value and
            info.operations().contains(.update))
        {
            return args.deny("updates are disabled for the watched relation", .{});
        }
    }
    return .allow;
}
```

`args.permissionInfos()` borrows PostgreSQL's `rtePermInfos` list as `pguana.List(pguana.PermissionInfo)`. Each entry records the relation (`relation()`, a `pguana.Oid`), its required operations (`operations()`, a `pguana.RelationOperations` set of `read`, `insert`, `update`, and `delete`), the check-as role (`checkAsUser()`, a `?pguana.Oid`; null means the current user), and whether inheritance children are checked separately (`inherits()`). `args.events()` returns one `pguana.PermissionEvent` per required operation with the same fields. Use these values for privilege checks.

`args.rangeTable()` borrows PostgreSQL's `rangeTable` list as `pguana.List(pguana.RangeTableEntry)`. Range table entries include joins, subqueries, functions, and relation references. `kind()` returns a `pguana.RangeKind`, `relation()` returns a `?pguana.Oid`, and `permissionIndex()` returns the 1-based index into `permissionInfos()` or null when no check applies. The range table carries no required privileges. Read privileges from `permissionInfos()` or `events()`, not from the range table.

Postgres checks every permission entry before the hook runs. A core denial raises `insufficient_privilege` or returns false without calling the hook, so the hook cannot grant privileges Postgres denied. Return `.allow` to accept the checked privileges. A bare `.deny` raises `insufficient_privilege` when `args.ereport_on_violation` is true. `args.deny(message, options)` raises with `insufficient_privilege`, your message, and the detail and hint from `options`. When `args.ereport_on_violation` is false, as in the `RI_Initial_Check` that `ALTER TABLE ... ADD FOREIGN KEY` runs, `args.deny` returns `.deny` and the wrapper returns false without raising; Postgres falls back to trigger validation. A Zig error returned from the handler reaches PostgreSQL with its SQLSTATE, message, detail, and hint.

The wrapper calls the previous hook first. If the previous hook returns false, the handler is skipped and false is returned. A Postgres error from the previous hook or the handler propagates with its report intact. `pguana.hooks.executor_check_perms.remove()` disables the handler and restores the captured hook when this wrapper is still topmost. If a newer hook wraps it, `remove()` leaves a pass-through until the newer hook is removed and `remove()` runs again. Install, replace, or remove the hook only between queries. See [examples/executor](https://github.com/baskingspot/pguana/tree/main/examples/executor) for a disposable-schema test suite.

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
        try pguana.bgworker.wait(100);
        pguana.transaction(tick) catch |e| {
            // The worker can start before CREATE EXTENSION creates its table.
            if (!pguana.consumeError(e, .undefined_table)) return e;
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
    .cases = .{
        pguana.case("greets", testGreet, .{}),
        pguana.case("rejects division by zero", testDivideByZero, .{
            .expect_error = .{
                .sqlstate = .division_by_zero,
                .message_contains = "division by zero",
            },
        }),
    },
});
```

`zig build typecheck` checks the extension, backend cases and host tests without a server. It does not link or run them. Zig only checks reachable code. The build script and header translator still run.

`zig build test` starts a temporary cluster with the selected `pg_config` and installs the extension. The cluster has its own port and socket. For custom server settings, add `.postgresql_conf` to `pguana.tests`, as in [Background workers](#background-workers).

If a test, benchmark or regression run stops abruptly, run `zig build clean` with the original `TMPDIR`. The command checks `.pguana/ephemeral-<id>` and `$TMPDIR/pguana-<id>` (default `/tmp`). It requires matching markers, two free locks and no `postmaster.pid`. It skips active runs and never touches the development cluster.

If ownership is uncertain, `clean` prints both paths and exits nonzero. Check the paths and the server status before you intervene. If an abandoned server still runs, use `pg_ctl -D .pguana/ephemeral-<id>/data -m fast stop` with its actual ID. Run `zig build clean` again.

Each case returns `!void`. The runner commits `.setup` once, then rolls back each case. All cases see the setup data but not each other's writes. This example uses the `notes` table from [The manifest](#the-manifest) and the starter's `greet` function:

```zig
fn setupOnce() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.exec("INSERT INTO notes (body) VALUES ($1)", .{"seeded"});
}

fn testDivideByZero() !void {
    var conn = try pguana.spi.connect();
    defer conn.finish();
    _ = try conn.queryOne(i32, "SELECT 1 / 0", .{});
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
    var snapshot = try pguana.freshSnapshot();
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

`.expect_error` checks the SQLSTATE and a substring of the message; without it, any error fails the case. When a case fails, the runner prints the case name and the backend output captured from the cluster log; a `std.testing` assertion failure is reported as a test assertion failure instead of a SQLSTATE. Ordinary Zig `test` blocks in `src/root.zig` run as host tests under the same `zig build test`; check both the Zig test summary and the `pguana:` backend summary.

Zig can skip tests in a file that the host test binary does not reference. A top-level import alone does not force discovery. If `src/names.zig` contains host tests, add this block to `src/root.zig`:

```zig
test {
    _ = @import("names.zig");
}
```

The discovery block counts as one host test. It does not register any backend cases.

## Regression tests

`zig build regress` compares `psql` output from `tests/regress/sql/<name>.sql` against `tests/regress/expected/<name>.out`. With no SQL files, it prints a message and exits successfully.

```sh
zig build regress -- --add notes      # record output for a new test
zig build regress -- --filter notes   # run tests whose names contain notes
zig build regress -- --auto           # replace expected output for failed tests
```

Review the output after `--add` or `--auto`. Both can record errors as expected output. The runner creates the extension for you. Put custom server settings in `tests/regress/postgresql.conf`.

`psql` stops at the first error because the runner sets `ON_ERROR_STOP=1`. Put expected errors last or in separate files. The output includes the relative SQL path and line number. For SQLSTATE codes, add `\set VERBOSITY verbose` at the top of the SQL file.

## Benchmarks

Benchmark rows are declared in `.benchmarks` with `pguana.benchmark(name, fn)` and run inside a real backend:

```zig
fn add(a: i32, b: i32) i32 {
    return a + b;
}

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

`zig build bench` prints Go benchmark lines for `benchstat`. For example, `zig build bench -- --filter=AddCall --count=5` runs the row five times. Use `--benchtime` to set the duration. A row's loop body runs `b.n` times inside one backend call and `b.keepAlive` keeps the result from being optimized away.

# Packaging and install

`zig build package` stages the install tree under `dist/<name>-<version>/` with `lib/` and `share/extension/`, and writes `dist/<name>-<version>.tar.gz`. The tarball contains the shared library, the control file, the generated extension SQL, and any upgrade scripts from `sql/`. The staged and installed control file sets `module_pathname = '$libdir/<name>'`, so PostgreSQL finds the library in its own `lib` directory. Dev and test clusters keep the bare library name because they search the build output through `dynamic_library_path`.

Upgrade scripts are ordinary PostgreSQL scripts in `sql/`, named `<name>--<old>--<new>.sql`, for example `sql/greeting--0.1.0--0.1.1.sql`. They are installed beside the control file and run by `ALTER EXTENSION greeting UPDATE TO '0.1.1'`.

`zig build install-pg` copies the built library and extension files into the `pg_config` prefix. To stage them under another directory, pass `--destdir`:

```sh
zig build install-pg -- --destdir /tmp/greeting-install
```

`--destdir` prepends that directory to the full `pg_config` paths, so the library lands under `DIR` + `pg_config --pkglibdir` and the extension files under `DIR` + `pg_config --sharedir` + `/extension`. `--destdir` may be absolute or relative to the current directory. When the destination cannot be created or written, the command names the paths it tried and suggests `--destdir` or a writable `PG_CONFIG`.

# Performance

We ported [pg_strict 1.1.0](https://github.com/spa5k/pg_strict/tree/190145cc8d3c06a6b57fd625ae452eb1861cffc4) to Zig and wrote a C baseline. How much time does the extension add to an `UPDATE`?

## Function calls

When we passed the text `UPDATE t SET a = 1 WHERE id = 1` to `pg_strict_validate_update`, the Zig port took 451 ns. That's 72 ns less than upstream Rust with pgrx and 9 ns more than C.

| Median CPU time per call                   |       C | Rust with pgrx | Zig with pguana |
| ------------------------------------------ | ------: | -------------: | --------------: |
| `pg_strict_version()`                      | 5.82 ns |       17.76 ns |         6.48 ns |
| `pg_strict_validate_update(text)`          |  442 ns |         523 ns |          451 ns |
| `pg_strict_check_where_clause(text, text)` |  446 ns |         543 ns |          459 ns |

The driver calls each function directly inside Postgres. The version function returns a short string. The other two call the Postgres parser. Rust's `unsafe` keyword adds no runtime check. These measurements include the different [allocation and traversal choices](#why-not-rust) in the two ports. They don't isolate the cost of pgrx itself.

## Whole statements

The hook gets a tree that Postgres already parsed. With the check enabled, an `UPDATE` that matched no rows took **6.89 µs with pguana, 6.87 µs with pgrx and 6.85 µs with C**. Without an extension it took 6.85 µs. The differences were smaller than the variation between rounds. For this workload, we'd choose on the strength of the API.

These are medians from ten interleaved rounds on PostgreSQL 18.7 on an Arm Neoverse V3. The statement test runs through SPI inside the server. The [driver, source and samples](https://github.com/baskingspot/pguana/tree/main/docs/research/pg-strict) include the release settings for pgrx 0.20.1 and pguana at `7f305ca`.

## Compiled size

The stripped extension library was 62 kB for Zig, 68 kB for C and 2.23 MB for Rust. C had the smallest `.text` section at 7 kB, against 28 kB for Zig and 1.40 MB for Rust. The [build record](https://github.com/baskingspot/pguana/blob/main/docs/research/pg-strict/results/environment-2026-12-31.txt) gives the byte counts and compiler flags.

# Limits

Not implemented:

- Windows support. See [Platforms and compatibility](#platforms-and-compatibility).
- Function-manager hooks do not see PostgreSQL's built-in functions, and they also see `SECURITY DEFINER` and `proconfig` calls whose `needs` returned false; filter by `args.oid`. Removing `pguana.hooks.fmgr` while a newer hook is installed over it leaves a pass-through in the chain until the newer hook is removed and `remove` runs again.
- `PermissionInfo` exposes relation-level required operations. Column-level ACL bitmaps (`selectedCols`, `insertedCols`, and `updatedCols`) are not exposed.
