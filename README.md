<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/static/logo-dark.svg">
    <img src="docs/static/logo.svg" alt="pguana" height="48">
  </picture>
</h1>

Write PostgreSQL extensions in Zig.

Postgres already parsed the query. Your hook can borrow its tree and check `query.hasWhereClause()` without parsing the SQL again. And when Zig needs memory, you can give the standard library the allocator Postgres already uses.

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

`SELECT greet('Zig')` returns `Hello, Zig!`. Postgres frees the string when it resets the current memory context. pguana generates the SQL declaration and C entry point from the same function.

pguana is incubating. [Try it](#install) or read [why we chose Zig](https://baskingspot.dev/pguana/guide/#why-zig).

## What is in it

- [SQL functions](https://baskingspot.dev/pguana/guide/#types): use `?T` for a nullable argument and `Table(Row)` for a table result.
- [Queries](https://baskingspot.dev/pguana/guide/#spi-and-transactions): run SQL in the caller's transaction with `pguana.spi.connect()`.
- [Hooks](https://baskingspot.dev/pguana/guide/#hooks): inspect a statement before execution and forward it with `try args.next()`.
- [Packaging](https://baskingspot.dev/pguana/guide/#packaging-and-install): build an archive with the shared library, control file and upgrade scripts.

Not implemented:

- Windows support.

## Install

Start in an empty directory as a non-root user. Both options give you the same extension.

**With Zig and Postgres installed**, use Zig 0.17.1 and PostgreSQL 18 or 19 on Linux (x86_64 or aarch64, glibc). Install the server headers and `pg_config`. Check the directory from `pg_config --bindir` for the server binaries and `psql`. Put `pg_config` on `PATH` or set `PG_CONFIG` to its path.

```sh
curl -fsSL https://github.com/baskingspot/pguana/archive/refs/heads/main.tar.gz | tar -xz --strip-components=2 pguana-main/starter
```

**With Nix (optional)**, the [baskingspot/nix](https://github.com/baskingspot/nix) shell provides Zig, PostgreSQL 18, `ziglint`, Shed and `just`.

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

pguana builds with Zig 0.17.1 and PostgreSQL 18 or 19.

## Documentation

- [Quickstart](https://baskingspot.dev/pguana/): call your first function from SQL and test it in Postgres.
- [Guide](https://baskingspot.dev/pguana/guide/): choose a memory context, handle errors and work with server internals.
- [API reference](https://baskingspot.dev/pguana/api/): look up a signature or the lifetime of a borrowed value.
- [Examples](examples/): build and run an extension for each subsystem.
- [Agent skill evaluation](eval/skill/): compare first attempts with and without the skill.

## Work on it

Direnv loads the dev shell. `just ci` runs what CI runs: the library and CLI tests, every example's host and in-backend tests, every regression suite, the hello package install and upgrade test, lint, the benchmark smoke run, and the docs build.

## License

pguana uses the [Apache License 2.0](LICENSE). The [starter template](starter/) uses the [MIT License](starter/LICENSE).

Neither license covers the baskingspot marks in `docs/static/`. See [`docs/static/LICENSE`](docs/static/LICENSE).

## How it's made

Built with LLM assistance. [How, in detail](https://github.com/baskingspot/.github/blob/main/docs/AI.md).

<a href="https://github.com/baskingspot"><img src="https://raw.githubusercontent.com/baskingspot/.github/main/brand/assets/badge.svg" alt="baskingspot" height="24"></a>
