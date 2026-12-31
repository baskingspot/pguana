# Supporting PostgreSQL 18 and 19

Status: implemented 2026-12-31. PostgreSQL 18 and 19 build, pass every
example's in-backend tests, and pass the regression suites from one source
tree.

## Goal

One extension source tree builds, tests, and installs against PostgreSQL 18 or
PostgreSQL 19. The user chooses the server by pointing `pg_config` at it
(`PG_CONFIG` or `-Dpg-config=PATH`), and the generated library is built for
that major. PostgreSQL's extension ABI is major-specific: a library compiled
against 18 headers belongs on an 18 server and one compiled against 19 belongs
on a 19 server. Supporting both means supporting both builds from one tree, not
one binary that loads into both.

The guide's supported-version list then names 18 and 19, and the source has no
version-specific code outside the boundary described below.

## What is coupled to the major today

- `build.zig` runs `PgConfig.discover` and rejects a major below 18. It passes
  the chosen headers to `translate-c` to produce `pguana_c`, and compiles
  `src/shim.c` and every Zig module against those headers.
- `include/pguana.h` includes the server headers directly. Translating a
  different major produces different struct fields, constants, OIDs, hook
  signatures, and occasionally renamed or removed functions.
- `src/shim.c` calls PostgreSQL C APIs and macros through stable pguana C
  symbols. Version differences there are already isolated to C.
- Zig runtime modules call `pguana.c` bindings directly in places
  (`types.zig`, `trigger.zig`, `spi.zig`, `bgworker.zig`, `hook.zig`), so a
  struct or macro change in 19 reaches Zig code unless it is normalized in the
  shim.
- The CLI starts dev, test, and regression clusters from the binaries in the
  `pg_config --bindir` of whichever `pg_config` the build selected. That part
  already works for any major.
- `flake.nix` installs only `postgresql_18` and `postgresql_18.pg_config`, and
  CI runs one shell and one job.

## Design

### One rule: normalize version differences at the C boundary

Version-specific C stays in `src/shim.c` behind `#if PG_VERSION_NUM >= 190000`
and in `include/pguana.h` includes and small accessor wrappers. Zig code calls
a pguana shim function with one signature across majors. When a PostgreSQL
struct field, macro, or function signature changes, add a helper to the shim
instead of branching in several Zig modules. `pguana.c` remains the escape
hatch for extension authors; pguana's own runtime should not need version
branches scattered through it.

Where a PostgreSQL API genuinely changes shape between majors, expose a typed
Zig wrapper in pguana that hides the branch. Hooks are the first example: a
typed hook wrapper (install, forward to the previous hook or the standard
implementation, and call from the callback) is better than reproducing
argument lists at each call site and also removes `pguana.c` from extension
code. Background-worker registration and connection setup are the second
example.

`PG_VERSION_NUM` stays available as `pguana.pg_version` for extension code that
must branch itself. pguana's own modules use it only as a last resort.

### Selecting the major

Build-time selection stays `pg_config`-driven:

- `PG_CONFIG=/path/to/pg19/bin/pg_config zig build test`
- `zig build test -Dpg-config=/path/to/pg19/bin/pg_config`
- `pg_config` on `PATH` when only one major is installed.

`PgConfig.discover` accepts majors 18 and 19 and rejects others with a message
that names the supported set and the `pg_config` it ran. There is no separate
`-Dpg-major` that guesses paths; the actual `pg_config` is the source of truth,
so mixed installs and Nix store paths both work. The build helper can report
the selected major (`zig build schema` header or `zig build -h` comment) and
the CLI logs it when starting a cluster.

Successive builds for two majors overwrite `zig-out` in one checkout. That is
acceptable for sequential `zig build test` runs; a user who wants both
artifacts at once uses separate prefixes or worktrees. Add a `-Dpg-major` only
if artifact layout needs it later, not for discovery.

### Compatibility surface to audit for 19

The first PG19 build is the audit. Likely areas:

- `include/pguana.h`: headers added or moved between 18 and 19
  (`parser/analyze.h`, `parser/parse_type.h`, `tcop/utility.h`,
  `postmaster/bgworker.h`, `utils/wait_event.h`, `access/tupmacs.h`, and the
  `fmgr.h` `args` rename workaround). Gate or replace as needed.
- `src/shim.c`: `ProcessUtility`/`post_parse_analyze` hook shapes when hooks
  are wrapped, `WaitLatch` constants, `ArrayType`/`TupleDesc` accessors,
  `SPI_cursor_*`, `heap_getattr`, `heap_modify_tuple`, `parseTypeString`,
  `ConstructTupleDescriptor`-adjacent calls, and module magic data.
- `src/types.zig`, `trigger.zig`, `spi.zig`, `bgworker.zig`: direct `pguana.c`
  struct access and field names (`TriggerData`, `SPITupleTable`, `TupleDesc`,
  `BackgroundWorker`, `Latch`). Move to shim accessors where 19 differs.
- `src/cli`: cluster startup flags, SQL queries against `pg_settings` or
  `pg_stat_activity`, and extension path settings. The version refusal message
  changes from "18 or newer" to naming 18 and 19.
- Examples: the hook example's parameter list follows the raw hook type; a
  typed hook wrapper makes the example version-independent. Trigger, SPI,
  custom type, and array examples should compile unchanged.

Generated SQL should not embed major-specific OIDs or catalog-specific names;
pguana already resolves user type OIDs at runtime from the selected server.
The control file and extension SQL are expected to be identical across majors;
only the shared library differs.

### Flake and CI

- `flake.nix`: keep the default dev shell on PostgreSQL 18 and add a `pg19`
  shell with `postgresql_19` and `postgresql_19.pg_config`. Both use the same
  `zig.fromBuildZon` release. Put `docs` and `base` in both.
- `justfile`: keep `just ci` as the single-version gate; it runs in whichever
  shell invoked it. Add no duplicate recipes.
- `.github/ci.yaml`: two jobs, one default (18) and one with `shell: pg19`,
  plus the existing lint/smoke controls. The shared `ci.yml` already supports
  `shell` entries. Deploy docs once, on the default shell.
- Local verification: `direnv exec . just ci` uses 18; a PG19 shell runs the
  same command with `postgresql_19.pg_config` first on `PATH`. All examples
  compile and run their in-backend and regression suites against both majors.
- When 20 is released, add its shell and move the lower bound if the supported
  window is "current and previous major". Raise the floor in
  `PgConfig.discover`, docs, and CI together.

### Docs and packaging

- Guide and README requirements: "PostgreSQL 18 or 19; pick the major by
  choosing `pg_config`". Show both `PG_CONFIG=...` and `-Dpg-config=...`
  examples.
- Packaging: `zig build package` produces one tarball per build, so run it once
  per major. The tarball's SQL/control are the same; the library is built for
  the selected major. `install-pg -- --destdir` follows the selected
  `pg_config`.
- Tests: add a short matrix section to the guide's tests and packaging
  chapters showing the two commands.
- Keep Limits limited to WAL decoding and Windows support.

## Work plan

1. Build selection: widen `PgConfig.discover` to 18 and 19, update its refusal
   message, expose the major in docs, and test both `-Dpg-config` and
   `PG_CONFIG`.
2. Nix and CI: add the `pg19` dev shell and a second CI job. Install or build
   PostgreSQL 19 locally with Nix when the attribute is available.
3. Compile sweep against PG19 headers: fix `pguana.h` includes, translate-c
   collisions, and `shim.c` conditionals until the library and every example
   compile. Keep version branches at the shim boundary.
4. Runtime sweep: run every example's in-backend and regression suites against
   a PG19 cluster; fix CLI cluster settings and SQL queries if they differ.
5. Remove remaining version-sensitive or raw-C use in examples by adding typed
   wrappers (hooks, background-worker registration), then rerun the NUX
   extension evals against both majors.
6. Publish the supported-version matrix in README and guide; confirm the live
   guide and CI.

## Risks and open questions

- PostgreSQL 19 may change a struct layout that a Zig module reads directly
  (`TriggerData`, `TupleDesc`, `BackgroundWorker`). The shim accessor rule
  covers it, but the sweep must find every direct access.
- `translate-c` against 19 headers may hit new macro or identifier collisions.
  The existing `fmgr.h` `args` rename in `include/pguana.h` is the precedent;
  fix collisions in the umbrella header, not in translated output.
- Nixpkgs may not expose `postgresql_19` yet on the pinned unstable revision.
  Pin a newer nixpkgs or add the shell when available; CI matrix can start with
  a source build only if needed.
- Supporting more than the current and previous major multiplies the CI matrix
  without much gain. Pick a window (18+19 now) and state it.
- A single checkout cannot hold both `zig-out` outputs at once. Document
  sequential builds or add a per-major install prefix if users ask for both
  artifacts simultaneously.

## What pgrx does, and how pguana compares

Checked 2026-12-31 against pgrx 0.20.1 (`docs.rs/crate/pgrx/0.20.1/source/Cargo.toml`)
and the v0.20.0 release notes.

- pgrx selects the PostgreSQL major with Cargo features: `pg15`, `pg16`,
  `pg17`, `pg18`, and `pg19` map to `pgrx-pg-sys/pgXX`. Extensions choose one
  feature, usually in `default`, and `cargo-pgrx test` can build and test the
  same crate against several majors. `pgrx-pg-sys` generates bindings for the
  selected major at build time from that server's headers, and version-specific
  extension code is gated with Rust `cfg(feature = "pgXX")`.
- `cargo pgrx init` downloads and builds every supported PostgreSQL release
  (with `--enable-cassert`); the extension build itself still uses `pg_config`
  to find the selected server. pgrx 0.20 supports PostgreSQL 15 through 19.
- pgrx 0.20 translates PostgreSQL function-like macros and static inline
  functions into Rust instead of calling the C symbols. That is the same
  problem pguana hits when PG19 makes `fastgetattr` and `TupleDescAttr` static
  inline functions or gives `CompactAttribute` bitfields: a translated extern
  can be undefined at load time or untranslatable by `translate-c`.
- CI runs a feature matrix across majors; the docs name the supported window.

pguana takes the same broad shape with Zig-native mechanics:

- No Cargo features. The major is picked by the `pg_config` the build uses
  (`PG_CONFIG` or `-Dpg-config=PATH`), and `PgConfig.discover` accepts 18 and
  19. The build configure cache is poisoned because `PG_CONFIG` is environment
  state the build cache does not otherwise observe; switching `PG_CONFIG`
  rebuilds the translated bindings and shim for the new headers.
- Translate-c runs against the selected headers on every build, as pgrx's
  `pgrx-pg-sys` does against that major's headers. Where PG19 changes a C
  macro, static inline function, or struct layout that translate-c cannot
  express (or that becomes an undefined symbol), pguana wraps it in
  `src/shim.c` with one stable signature and calls that from Zig. Extension
  code can branch on `pguana.pg_version` when it needs its own compatibility
  path, as pgrx extensions branch on `cfg(feature = ...)`.
- pguana's CI runs `just ci` in two dev shells: the default (PostgreSQL 18)
  and `pg19` (PostgreSQL 19), both provided by the flake. Local testing uses
  `nix develop .#pg19 --command just test`, or sets `PG_CONFIG` to a PG19
  `pg_config`. pgrx's `cargo pgrx init` download manager is not needed because
  pguana builds against any installed server found through `pg_config`.

## What the PG18/19 implementation changed

- `build.zig`: `PgConfig.discover` accepts PostgreSQL 18 and 19 and names both
  in the refusal; `extension()` and the root build call `b.graph.poisonCache()`
  so `PG_CONFIG`/`PATH` changes reconfigure.
- `flake.nix` and `.github/ci.yaml`: `devShells.pg19` with `postgresql_19` and
  its `pg_config`; CI runs `just ci` in the default (18) and `pg19` shells.
- `src/shim.c`:
  - include `utils/typcache.h` for `lookup_rowtype_tupdesc`;
  - `ARR_NULLBITMAP` uses `uint8` in PG19 instead of `bits8`;
  - `pguana_tupdesc_natts`, `pguana_tupdesc_attr_name`, and
    `pguana_tupdesc_attr_typid` replace Zig-side `TupleDesc` field access and
    `TupleDescAttr`, whose PG19 definition uses a macro `offsetof` translate-c
    cannot resolve and whose `CompactAttribute` has bitfields translate-c turns
    opaque;
  - `pguana_heap_getattr` wraps `heap_getattr` because PG19 makes `fastgetattr`
    static inline and translate-c leaves an undefined extern;
  - `pguana_pointer_datum` wraps `PointerGetDatum`, whose PG19 macro takes
    `anytype` and cannot infer a Zig `@ptrCast` argument.
- **Verified:** root tests, all 13 example test suites, all regression suites,
  package/install, and the benchmark smoke run pass against PostgreSQL 19.0 as
  well as PostgreSQL 18.7.
