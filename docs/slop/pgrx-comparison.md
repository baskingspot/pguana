# pg_strict: C, pgrx, and pguana comparison

Date: 2026-12-31. Target: `spa5k/pg_strict` 1.1.0 at commit
`190145cc8d3c06a6b57fd625ae452eb1861cffc4` (pgrx 0.20.1), ported to pguana (at
`7f305ca`) on PostgreSQL 18.7, aarch64 Linux (ARM Neoverse-V3, 8 cores). The C
baseline implements the same SQL surface, hook, and GUCs in 550 lines (plus 93
lines of handwritten SQL). The pgrx tree is unmodified upstream (`src/*.rs` is
482 lines excluding `src/tests/`); the pguana port is 387 lines including its
in-backend tests (~290 lines of implementation).

Runnable harness, C and pguana ports, pinned upstream fetch script, and raw
evidence are preserved in `docs/research/pg-strict/`.

## Method

`bench_driver.so` resolves `fmgr_info` once per query, switches into a child
`AllocSetContext` that resets every 256 (`bench_call0`) or 64
(`bench_call1_text`, `bench_call2_text`) iterations, and calls
`FunctionCallInvoke` in a tight loop timed with `CLOCK_THREAD_CPUTIME_ID`.
`bench_spi_query` runs `SPI_execute` + `SPI_freetuptable` in a loop under two
cases: `SELECT 1` with GUCs at default (`off`) and `UPDATE pg_strict_bench SET
a = 1 WHERE id = 1` (0 matching rows) with `pg_strict.require_where_on_update =
'on'`, alongside a no-extension cluster (`none`) so PostgreSQL's own SPI cost is
visible.

All clusters start under `setarch aarch64 -R` (ASLR disabled) to remove
per-postmaster layout swings observed on Neoverse-V3. Every benchmark warms up
before timing, then runs 10 interleaved rounds rotating implementation order
(`none`, `c`, `pgrx`, `pguana`) each round. All three extensions are built in
release mode: C with `gcc -O3`, pgrx with its upstream `release` profile
(`opt-level = 3`, `lto = "fat"`, `codegen-units = 1`), and pguana with
`zig build -Doptimize=ReleaseFast` (which strips non-debug libraries
automatically).

Values are medians (with interquartile range) in nanoseconds per call across 10
interleaved rounds (from `docs/research/pg-strict/results/results-2026-12-31.json`):

| Benchmark | No ext (ns) | C (ns) | pgrx (ns) | pguana (ns) | pguana / C | pguana / pgrx |
|---|---:|---:|---:|---:|---:|---:|
| `pg_strict_version()` (0 args) | — | 5.82 (IQR 0.05) | 17.76 (IQR 0.07) | 6.48 (IQR 0.04) | 1.11 | 0.36 |
| `pg_strict_validate_update(text)` | — | 442.5 (IQR 0.38) | 522.9 (IQR 1.90) | 451.1 (IQR 0.28) | 1.02 | 0.86 |
| `pg_strict_check_where_clause(text, text)` | — | 446.1 (IQR 0.52) | 543.1 (IQR 1.28) | 458.9 (IQR 0.43) | 1.03 | 0.84 |
| `bench_spi_query("SELECT 1")` (hook off) | 1657.6 (IQR 10.5) | 1659.4 (IQR 8.5) | 1671.4 (IQR 7.0) | 1660.4 (IQR 11.4) | 1.00 | 0.99 |
| `bench_spi_query("UPDATE ... WHERE")` (hook on) | 6853.1 (IQR 46.5) | 6848.2 (IQR 52.8) | 6871.3 (IQR 42.5) | 6891.1 (IQR 43.6) | 1.01 | 1.00 |

The SQL-level checks match across all three implementations:
`pg_strict_version()` returns `1.1.0`, and `pg_strict_check_where_clause`
returns `f`, `t`, `f` for missing WHERE, valid WHERE, and invalid SQL. Both C
and pguana perform the same zero-allocation ASCII-trimmed case-insensitive
`stmt_type` check and embedded-NUL scan on `query`.

### Dropped SRF row (`LATERAL pg_strict_config()`)

An earlier version of this comparison included
`SELECT count(*) FROM generate_series(1, 50000) g, LATERAL pg_strict_config()`.
Checking `EXPLAIN (ANALYZE, TIMING OFF, SUMMARY ON)` showed that PostgreSQL
reversed the join order on all three implementations because
`pg_strict_config()` has no reference to `g`:

```text
-> Function Scan on pg_strict_config  (actual rows=2.00 loops=1)
-> Function Scan on generate_series g (actual rows=50000.00 loops=2)
```

`pg_strict_config()` executed once per query rather than 50,000 times, so that
row measured `generate_series` and aggregation rather than SRF throughput. It
is dropped from the table; the three captured plans are preserved in
`docs/research/pg-strict/results/lateral-explain-2026-12-31.txt`.

### Observed source differences (unprofiled attribution)

The timings above compare unmodified upstream `spa5k/pg_strict` against clean
C and pguana implementations of the same SQL surface. They do not isolate
framework overhead from upstream implementation choices; no per-instruction
profile of the pgrx binary was collected to attribute the delta between pgrx
and C/pguana. Observable source differences include:

- Upstream `spa5k/pg_strict` uses `#[pg_extern]` and `#[pg_guard]` with
  `&str` parameters, `CString::new`, a `Vec<ParsedStmt>` in `QueryAnalyzer`,
  and `stmt_type.trim().to_ascii_lowercase()` on `check_where_clause`.
- Both the C baseline and pguana port walk the `pg_parse_query` list directly
  without an intermediate vector, borrow `text` bytes without UTF-8 validation,
  and compare `stmt_type` in place.
- In `bench_spi_query("UPDATE ... WHERE")` with the hook enabled, all three
  implementations sit within the ~45 ns (~0.7%) IQR of the no-extension
  PostgreSQL baseline.

## Build, size, and ergonomics

| Measure | C (`gcc -O3`) | pgrx 0.20.1 (`release`, fat LTO) | pguana (`-Doptimize=ReleaseFast`) |
|---|---:|---:|---:|
| Cold compile (warm pkg cache, empty build cache) | 0.31 s | 105–108 s | 92.3 s (incl. `translate-c`/`arocc`) |
| Source-edit release rebuild (warm deps/toolchain) | 0.31 s | 89.8 s | 15.1 s |
| Stripped `.so` size (`.text` size) | 67.8 KB (14.8 KB) | 2.23 MB (2.11 MB) | 61.7 KB (55.7 KB) |
| Unstripped `.so` size | 73.4 KB | 3.67 MB | — (stripped by default off `.debug`) |
| SQL surface | handwritten | generated by macros | generated from comptime manifest |
| GUCs | manual `DefineCustom*` | `GucSetting` statics + registry | typed `pguana.guc` declarations in `.gucs` |
| Hook | manual globals | `#[pg_guard]` + `pg_sys` | typed `pguana.hooks.post_parse_analyze` |
| Raw parser access | direct C | `unsafe` `pg_sys` + `PgTryBuilder` | `pguana.c` + `guard.callRecoverable` |
| Tests | external SQL | pgrx test framework | in-backend `pguana.tests` + regress |

pguana's cold build from an empty Zig global cache compiles `translate-c` and
`arocc` once (~92.3 s, comparable to pgrx's cold compile of `pgrx-bindgen`,
`serde`, and `pgrx`). Once the toolchain and dependency cache is warm, editing
extension source and rebuilding in release mode takes 15.1 s for pguana versus
89.8 s for pgrx (whose upstream `Cargo.toml` enables `lto = "fat"` and
`codegen-units = 1`). Non-debug pguana libraries are stripped automatically by
`build.zig`, producing a 61.7 KB `.so`.

## Profiling pass history (pguana)

An earlier pguana build ran `pg_strict_version()` at ~16.6 ns due to five shim
calls plus a `sigsetjmp` frame per call. Two optimization passes brought it to
6.48 ns (0.66 ns above C's 5.82 ns):

1. Pure datum conversions skip the guard; only custom registry codecs, arrays,
   and TOASTed/compressed text take a `guard.callCatch` frame. Inline text
   returns use a non-OOM `pguana_make_text` allocation that returns
   `error.OutOfMemory` instead of longjmping.
2. Boundary depth and error flags live in Zig-owned hidden globals shared with
   the C shim, so the success path updates depth and checks flags inline instead
   of calling `pguana_boundary_enter` and `pguana_boundary_finish`, and
   `fcinfo->args` is read directly in Zig.

pgrx's build needs `cargo pgrx init` and a matched `cargo-pgrx`, `bindgen`, and
clang/libclang setup; the pgrx build here also needed the Nix compiler hardening
flags cleared for libclang. pguana needs Zig and `pg_config`, with no separate
toolchain state. The pguana port added `guard.callRecoverable` (in
`src/guard.zig`, covered by `examples/errors`) so `pg_strict_check_where_clause`
can catch parse errors without poisoning the transaction.
