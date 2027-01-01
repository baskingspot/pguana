+++
title = "Quickstart"
template = "quickstart.html"
+++

Write PostgreSQL extensions in Zig.

The starter adds `greet(text)` to Postgres. Run it in a private database without a system install. Already have an extension? See the [guide](guide/) or the [API reference](api/).

# Getting started

## Install

Start in an empty directory as a non-root user. Choose one setup.

**With Zig and Postgres**, use Zig 0.17.1 and PostgreSQL 18 or 19 with server headers on [Linux](guide/#platforms-and-compatibility). Put `pg_config` on `PATH` or set `PG_CONFIG` to its path. Check `pg_config --bindir` for `postgres`, `initdb`, `pg_ctl` and `psql`.

```sh
curl -fsSL https://baskingspot.dev/pguana/v0.1.0.tar.gz | tar -xz --strip-components=2 pguana-0.1.0/starter
```

**With Nix**, the starter includes a development shell with Zig 0.17.1 and PostgreSQL 18 or 19.

```sh
nix flake init -t github:baskingspot/pguana/v0.1.0
nix develop              # or nix develop .#pg19 for PostgreSQL 19
```

## Run the extension

With either setup, add pguana and call `greet`:

```sh
zig fetch --save https://baskingspot.dev/pguana/v0.1.0.tar.gz
zig build run -- -c "SELECT greet('Zig')"
```

```text
    greet
-------------
 Hello, Zig!
(1 row)
```

The first fetch can take a minute while Zig compiles its build runner. `zig build run` starts Postgres in `.pguana` and loads your extension from `zig-out`.

In `src/root.zig`, the SQL function passes the Postgres allocator to an ordinary Zig function:

```zig
fn greetWith(gpa: Allocator, name: []const u8) ![]const u8 {
    return gpa.print("Hello, {s}!", .{name});
}

fn greet(name: []const u8) ![]const u8 {
    return greetWith(pguana.allocator, name);
}
```

Postgres frees the string when it resets the current memory context. The same formatter takes `std.testing.allocator` in the host test.

## Test and stop

```sh
zig build test
zig build stop
```

The starter runs one Zig test and one SQL test in a fresh Postgres cluster. `stop` shuts down the development server and keeps its data.

Try [a null argument](guide/#let-postgres-pass-a-null), [inspect a query before it runs](guide/#hooks) or read [why we chose Zig](guide/#why-zig).
