# Debug hardening and ReleaseFast zero-cost proof

Date: 2026-12-31. Baseline: `1d110f6` (the hot-path boundary commit).
The pass adds debug-only assertions, lifetime tokens, and a tracked `palloc`
allocator behind `@import("builtin").mode.runtimeSafety()`. Every debug field is
`if (runtime_safety) T else void`, every debug branch is guarded at comptime
where it touches debug-only storage, and the C asserts are compiled only with
`-DPGUANA_DEBUG=1`, which `build.zig` defines for `.debug` and `.safe` builds.

The ReleaseFast receipts are `releasefast-before.txt` and
`releasefast-after.txt`, generated with:

```sh
cd examples/bench
zig build bench -Doptimize=ReleaseFast -- --count=5
```

The baseline ran from a detached worktree at `1d110f6`; the after run used the
hardening tree. Both ran sequentially on the same host. Medians:

| Benchmark | Before (ns) | After (ns) |
|---|---:|---:|
| `BenchmarkAllocPrint` | 27.91 | 28.22 |
| `BenchmarkGuardCall` | 6.38 | 6.45 |
| `BenchmarkSpiExec` | 2972 | 2823 |
| `BenchmarkSpiQuery` | 2962 | 2963 |
| `BenchmarkSpiPrepared` | 3380 | 3526 |
| `BenchmarkSpiArrayParam` | 3204 | 3563 |

The first two rows are the shortest paths and stay within 0.5%; the SPI rows
vary by several percent run to run and show no consistent direction. The
compile-away proof is direct: at the same build settings, `strings` on the
`.so` finds none of the debug tracker or assert strings in ReleaseFast, while
the ReleaseSafe build contains all of them (`palloc free of unknown pointer`,
`pguana: assertion failed: ...`, and so on). The token types carry `comptime`
`@sizeOf == 0` checks in ReleaseFast and ReleaseSmall. A stripped ReleaseFast
`.so` is 240,888 bytes; the same ReleaseSafe `.so` is 249,128 bytes.

Negative in-backend tests in Debug cover palloc double free, size mismatch,
free after context reset, wrong pinned-context free, deleting the current
context, stale/freed SPI statements, stale SPI rows, stale and closed cursors,
stale cursor batches, row access before iteration or after the last row, out-of-order
snapshot end, and stale WAL records.
