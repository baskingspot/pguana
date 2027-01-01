<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="pguana" height="48">
  </picture>
</h1>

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

pguana is incubating. [Try the extension](#install) or [see why we chose Zig](https://baskingspot.dev/pguana/#why-zig).

## What is in it

- [Platforms and compatibility](https://baskingspot.dev/pguana/#platforms-and-compatibility): when to rebuild an extension and what can change between releases.
- [Why Zig](https://baskingspot.dev/pguana/#why-zig): why we like Zig for Postgres hooks and where we'd use Rust.
- [The manifest](https://baskingspot.dev/pguana/#the-manifest): `pguana.extension`, `pguana.function`, SQL blocks, `_PG_init`, and extra exported symbols.
- [Types](https://baskingspot.dev/pguana/#types): scalars, text, arrays, sets, tables, custom types, and polymorphic `anyelement`/`anyarray`.
- [Memory contexts](https://baskingspot.dev/pguana/#memory-contexts): choose where Zig allocates and when Postgres frees the memory.
- [Errors](https://baskingspot.dev/pguana/#errors): ordinary Zig error unions, `pguana.raise`, `pguana.log`, and the exception guard.
- [SPI and transactions](https://baskingspot.dev/pguana/#spi-and-transactions): queries, one-row helpers, prepared plans, cursors, and subtransactions.
- [Triggers](https://baskingspot.dev/pguana/#triggers): `pguana.Trigger`, `TriggerTuple`, and `TriggerResult`.
- [GUCs](https://baskingspot.dev/pguana/#gucs): typed custom configuration variables, registered in `_PG_init`, and scoped overrides of existing settings.
- [Roles](https://baskingspot.dev/pguana/#roles): read-only current, session, and authenticated identities, role lookup, membership, and SET ROLE state.
- [Names and relations](https://baskingspot.dev/pguana/#names-and-relations): namespace, relation, function and type lookups, the search path, identifier quoting, and typed `RangeVar` views.
- [WAL inspection](https://baskingspot.dev/pguana/#wal-inspection): `pguana.wal.Reader`, records, block references, and resource-manager descriptions.
- [Logical decoding](https://baskingspot.dev/pguana/#logical-decoding): `pguana.logical.outputPlugin`, typed change callbacks, and output writing.
- [C API and hooks](https://baskingspot.dev/pguana/#c-api-and-hooks): `pguana.c`, `pguana.guard.call`, and hook functions.
- [Background workers](https://baskingspot.dev/pguana/#background-workers): preload checks, latch waits, and top-level transactions.
- [Tests and benchmarks](https://baskingspot.dev/pguana/#tests-and-benchmarks): in-backend cases, regression tests, and benchmark rows.
- [Packaging and install](https://baskingspot.dev/pguana/#packaging-and-install): `zig build package`, `install-pg`, and upgrade scripts.
- [Performance](https://baskingspot.dev/pguana/#performance): the Zig port of `pg_strict` validated SQL in 451 ns versus 523 ns for upstream Rust, with no clear difference for the full `UPDATE`.

Not implemented:

- Windows support.

## Install

Start in an empty directory. Both options give you the same extension.

**With Zig and Postgres installed**, use Zig 0.17.1 and PostgreSQL 18 or 19 on Linux (x86_64 or aarch64, glibc). Install the server headers and `pg_config`. Check the directory from `pg_config --bindir` for the server binaries and `psql`. Put `pg_config` on `PATH` or set `PG_CONFIG` to its path.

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

The optional [pguana skill](skills/pguana) teaches a coding agent how to map Zig types to SQL and test the result inside Postgres. Install it in your extension project:

```sh
npx skills add baskingspot/pguana
```

## Documentation

- The [guide](https://baskingspot.dev/pguana/) shows how to create an extension, declare functions and types, use SPI and triggers, and test and package the result.
- The [API reference](https://baskingspot.dev/pguana/api/) documents every symbol.
- [`examples/`](examples/) has the reference extension `hello`, `walinspect`, `logical`, `gucs`, and smaller examples for each area.

## Work on it

Direnv loads the dev shell. `just ci` runs what CI runs: the library and CLI tests, every example's host and in-backend tests, every regression suite, the hello package install and upgrade test, lint, the benchmark smoke run, and the docs build.

## License

pguana uses the [Apache License 2.0](LICENSE). The [starter template](starter/) uses the [MIT License](starter/LICENSE).

Neither license covers the baskingspot marks in `docs/static/`. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
