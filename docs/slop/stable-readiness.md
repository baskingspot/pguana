# Stable release readiness

Date: 2026-12-31. Working tree: hardening commits through `00ae66d`.
This note is internal working analysis, not user documentation.

## What changed after the stable-readiness question

An adversarial FFI and error-path audit at `8f9188b` found three release
blockers and twenty smaller defects. The blockers were:

1. Catching a PostgreSQL error from `guard.call` and swallowing it left a
   half-finished SPI statement able to commit. Query cancel could be swallowed
   the same way.
2. A `[]u8` parameter was a `@constCast` of PostgreSQL's shared datum, so
   writing to it changed stored table rows.
3. Decoding did not verify the datum's SQL type OID, so an `int8` read as `i32`
   truncated and a scalar read as `[]const u8` segfaulted.

The fixes in `390c8b7` and `a2c7839` cover those and the audit's serious
findings: guarded transaction callbacks, preserved `ErrorData`, UTF-8-safe slot
truncation, view-datum copies in `Row.get`, transaction poisoning, mutable
text copies, type checks at every decode boundary, per-row/per-callback memory
contexts, array detoasting once, cursor batch freeing and portal closing,
cached column names, extension-owned custom type lookup and quoting,
`.skip_origin` on PostgreSQL 18 and 19, background worker timestamps and
context restoration, config reload signals, hidden shim symbol visibility, and
non-backend-thread guards. `pguana.guc` landed in `e3a96ad`/`10ae636`, and
`00ae66d` adds control file options and `.fini`.

A second independent review at `d6f7dd8` confirmed the crash, poison, cancel,
type-check, cursor, custom-type, domain, UTF-8, and GUC fixes, and found four
error-reporting regressions: a stale slot after raising, a successful nested
boundary clearing an outer pending error, a handled subtransaction error
masking a later PostgreSQL error, and aliasing when wrapping `err.current()`.
`0eb4e60` fixed the first two rounds' findings and `a519590` scopes error state
to call boundaries with a propagating/handled distinction, a long-lived error
context, and temporary copies in the slot store. A third focused probe verified
the stale-slot, handled-subtransaction, wrapping, and nested success/raise/trigger
paths, then found that a nested call recovering from its own error or panicking
could still overwrite the outer error, and that a longjmp through a hook leaked
the boundary depth. `4341ad8` makes `err.clear`, `mark_handled`, panic, and
boundary clearing respect the slot's owner depth, and makes `pguana_try`
restore the saved boundary depth. `examples/errors` and `examples/hooks` cover
each path.

## Evidence so far

- CI is green on PostgreSQL 18 and 19 for both `just ci` jobs, including all
  examples, regress suites, lint, benchmark smoke, and docs build.
- `docs/slop/pgrx-comparison.md`: a real pgrx extension, `spa5k/pg_strict`, was
  ported to pguana and compared with a clean C baseline and the unmodified pgrx
  tree. pguana is within 1–3% of C on parse, SPI, and SRF paths; faster than
  pgrx on every measured path. Clean build time is 9.4 s for pguana, about
  106 s for pgrx, and 0.4 s for C.
- Clean Debian bookworm containers with only `postgresql-server-dev-18` or
  `postgresql-server-dev-19` and the static Zig binary passed `examples/hello`'s
  host and in-backend tests without Nix, direnv, or the pguana dev shell.
- New in-backend examples cover error poisoning, subtransaction partial-insert
  rollback, query-cancel rethrow, type mismatches, out-of-range columns,
  custom type lookup under a hostile `search_path`, `SetOf` composites, GUC
  types, and `.skip_origin`.

## Driving overhead lower (next after the freeze)

The comparison shows pguana within a few percent of C on real calls and
faster than pgrx, but the 0-argument call is still about 1.8x the C cost in the
latest run. That gap is worth attacking with targeted profiling rather than
guessing. The likely contributors are the generated wrapper's decode/encode
calls and the dynamic-argument helpers (`pguana_arg_value`,
`pguana_arg_isnull`, `pguana_set_isnull`, `pguana_make_text`) crossing the
Zig/C boundary as non-inlined calls, plus the `Boundary` enter/leave bookkeeping
added to every exported callback. Explicit inline annotations (or comptime
specialisation of the hot accessors in `types.zig` and `ext.zig`) may remove a
large part of that fixed cost.

Plan once the stable boundary work is done:

1. Profile the three-way harness with `perf` (or callgrind) on the 0-arg,
   text-arg, and SPI paths to see where the extra ~7 ns goes.
2. Mark the hot shim accessors and wrapper helpers inline or move the
   trivial datum accessors into Zig where the translated ABI allows it; keep
   the C shim for macros only.
3. Re-measure with the same harness and put before/after numbers in
   `docs/slop/pgrx-comparison.md`. Keep only changes that show a reproducible
   win; the target is parity with C on the wrapper paths.

This is a performance follow-up, not a blocker for the API freeze.

## Gates before calling the API stable

1. Rerun both `just ci` jobs after the final boundary fixes; the independent
   verification rounds have covered the audit findings and their regressions.
2. Freeze the supported surface: decide whether `pguana.wal` and
   `pguana.logical` are stable or explicitly experimental; document that
   aggregates, casts, operators, and triggers can use SQL blocks; keep custom
   access methods, plan nodes, shared memory state, and custom WAL resource
   managers as non-goals; decide whether typed GUC check/assign hooks are
   required or stay a documented `pguana.c` escape hatch.
3. Add a PostgreSQL `--enable-cassert` run for the example and regress suites.
   Repeat the audit's memory-growth probes for arrays, cursors, `queryAs`,
   SRFs, and large logical transactions under cassert, and add a two-extension
   coexistence test for hidden shim symbols and custom type ownership.
4. Exercise `zig build package` plus `install-pg` into a non-Nix directory.
5. Run a fresh NUX walkthrough for the WAL and logical decoding guide, and one
   more pgrx-style extension if a second port is useful.
6. Graduate the repository: flip the `stage` property from incubating to
   stable, run the house audit, choose the first version, and tag through the
   release workflow. Keep the comparison harness and the `--enable-cassert` job
   outside the default `just ci` if their dependencies are too heavy.
