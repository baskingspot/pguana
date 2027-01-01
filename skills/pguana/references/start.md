# Start a project

Check `zig version` and `pg_config --version`. Use Zig 0.17.1 and PostgreSQL 18 or 19 with server headers and `psql`. Set `PG_CONFIG` to select the server installation.

From an empty directory only:

```sh
curl -fsSL https://github.com/baskingspot/pguana/archive/refs/heads/main.tar.gz | tar -xz --strip-components=2 pguana-main/starter
zig fetch --save git+https://github.com/baskingspot/pguana
zig build run -- -c "SELECT greet('Zig')"
zig build test
zig build stop
```

Use `zig build typecheck` for compiler feedback without a cluster. It does not link the extension or run tests.

Expect `Hello, Zig!` and a backend pass. Keep the generated dependency hash. Set the extension name and version in `build.zig`. Replace the greeting and its tests in `src/root.zig`.

`zig build run` drops and recreates the extension in the project development database by default. Use only a disposable cluster. `-Dkeep=true` keeps the installed extension, so it can mask changes. `zig build install-pg` writes to the server installation. Do not run it without explicit permission.
