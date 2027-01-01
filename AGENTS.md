# AGENTS.md

Working notes for AI coding agents in baskingspot/pguana.

## What this is

A toolkit for writing PostgreSQL extensions in Zig, with pgrx's ergonomics. It is incubating: unstable, with no promises about its API. Targets Zig 0.17.1 and PostgreSQL 18 and 19 on Linux (x86_64 and aarch64, glibc).

The API design proposal is `docs/slop/api.md`; read it before changing the public shape.

## Layout

- `src/root.zig` is the `pguana` runtime module extensions import: the manifest, types, errors, memory, SPI, tests.
- `src/ext.zig` holds the manifest and comptime SQL generation; `src/types.zig`, `src/err.zig`, `src/guard.zig`, `src/palloc.zig`, `src/spi.zig`, `src/tests.zig` are the pieces.
- `include/pguana.h` is the umbrella header translate-c turns into `pguana_c`; `src/shim.c` is the C shim for macros, varargs, and setjmp.
- `translate_c` comes from `baskingspot/translate-c`, a copy of `ziglang/translate-c` (codeberg) whose `.aro` points at `baskingspot/arocc`. Upstream codeberg is unreliable from CI; do not point dependencies at third-party mirrors. Both forks carry `upstream` stage and an `UPSTREAM.md`.
- `src/cli/` is the `pguana` command: cluster lifecycle, wire client over `baskingspot/pg`, test and regression runners, `run`, `install`. It uses `baskingspot/cli` for flags.
- `src/build/` holds the entry sources the build helper embeds for the library root and the schema dumper.
- `build.zig` exports `pguana.extension(b, options)`, which a consuming extension calls from its own `build.zig`. `examples/hello` is the reference consumer and the end-to-end test.

## Environment

Zig 0.17, the current stable. The flake is the tool contract, from `baskingspot/nix`: direnv loads the dev shell from `.envrc`, which provides Zig, `ziglint`, and the base tools, plus PostgreSQL 18 (`postgresql_18` and its `pg_config`) for building and testing. The `pg19` shell replaces those with PostgreSQL 19; CI runs `just ci` in both shells on both supported architectures. Nothing comes from the system PATH. The shell is already in it, so run commands directly. For another directory's dev shell, use `direnv exec <dir> <command>`. The justfile is the command interface: `just test`, `just example`, `just regress`, `just package-test`, `just lint`, `just ci`. Run `just fmt` before you commit.

Nix must not be a requirement for using pguana. The library, the build helper, and the CLI take PostgreSQL from `-Dpg-config=PATH`, `PG_CONFIG`, or `pg_config` on `PATH`, and the tests run without the flake when Zig 0.17 and PostgreSQL 18 or 19 are installed. Keep it that way; do not add a Nix-only step to the extension build.

`build.zig.zon`'s `minimum_zig_version` names the release line, and the flake follows it with `zig.fromBuildZon`. A repo that must also build on the previous release imports that version too, gives it its own shell, and runs the suite there. Say which versions this repo supports here, in this paragraph, so there is one place to look.

## Docs

The quickstart is `docs/content/_index.md`. The guide is `docs/content/guide/_index.md`. The site generates the API reference
from `src/root.zig` into `docs/data/api.json`. `just doc` builds the site into
`zig-out/site/pguana/`, `just guide` serves it with live reload, and `just
doc-deploy` publishes it with wrangler. The site is registered in
`baskingspot/site`. Keep the README headings, the guide chapters, and
`docs/config.toml` in step; `docs/slop/` is not linked from either.

## API shape

Keep public examples free of `pguana.c`. Before you add a wrapper, name the extension that needs it. Show the repeated work or safety hazard that the existing API leaves to the caller. Prefer a borrowed view of the PostgreSQL object over a parallel Zig representation. Do not expand the API for header coverage.

For uncommon PostgreSQL internals, isolate each `pguana.c` use behind a typed function. Document the version and lifetime assumptions. Guard each call that can raise `ERROR`. Do not hide a dependency behind a local shim, a hardcoded number or a renamed import.

Put public types and operations at the root by default. Use `pguana.SqlState`, `pguana.raise` and `pguana.consumeError` in examples. Keep a namespace when it identifies the subsystem, as in `pguana.wal.Reader`. A separate source file does not justify a namespace.

Expose Zig types such as `pguana.Oid` and typed names for PostgreSQL constants. Give each operation an explicit error and lifetime contract.

Never write `[*c]` in Zig, including library internals, tests, and examples. Only generated `translate-c` output can contain `[*c]`. Choose a Zig pointer or slice that matches the C API contract.

Use `pguana.allocator` inside PostgreSQL operations. Do not require an allocator argument for the default result lifetime. If callers need control over that lifetime, prefer an explicit `MemoryContext`.

Pass `std.mem.Allocator` to independent Zig helpers. Zig allocators can subdivide PostgreSQL memory. Keep all backing storage alive until the last use of the allocator and its results. Never use `std.heap.c_allocator` or an independent heap. The debug tracker uses the same Postgres allocation primitive without recursion.

## Rules

- Commit messages are one line, `area: summary`, and every commit is signed. Do not rewrite pushed history.
- Gate commands on their exit codes, and claim only what you ran.
- Format with `ziglint fmt` and lint with `ziglint`. `just fmt` and `just lint` run both.
- A dependency a user does not need is lazy. Call `b.dependencyLazy`, and put every use that needs a value inside `if (dep) |d| { ... }`. The first configure pass returns null, and the build runner fetches the package after it. An unwrap outside that block panics, and it reads as a broken build script. A warm `zig-pkg` hides this, so check with `rm -rf zig-pkg .zig-cache && zig build test`.
- A change to a hot path brings its benchmark rows. Run `just bench --count=5 --filter=NAME` before and after, and put both in the commit's report. The rows run inside a real backend through `pguana.benchmark` in `examples/bench/src/bench.zig`, with the bodies in `bench_impl.zig`. `just bench-smoke` runs every row in CI and measures nothing.
- This repo's GitHub settings come from `baskingspot/.github`, with `just settings`. Do not change them by hand.
- To graduate the project, follow the `baskingspot-new-repo` skill: logos, a real README, and the audit passing.

## Changelog

`CHANGELOG.md` is one file, Keep a Changelog format, newest first. Add a bullet
under `## [Unreleased]` in the same change that alters something a user can
notice: the public API, expected behavior, performance a benchmark row would
show, a supported backend, or the build requirements. Docs, CI, and internal
refactors do not need one unless they change how someone uses the package.

Write from the user's side: what changed, and what they must do about it. Name
the symbol, flag, or error. One line, under Added, Changed, Fixed, or Removed.

To release, run `release-prep.py VERSION` in the repo, with the script from
`baskingspot/.github`, review the diff, commit it signed, push, then
`gh workflow run release.yml -f version=X.Y.Z`. The prep moves the Unreleased
section into a dated heading, sets `.version` in `build.zig.zon`, and points the
install command at the tag. The workflow changes no files and creates no commit,
and it refuses a version the changelog does not carry. Do not tag by hand.
