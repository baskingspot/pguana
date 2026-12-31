# What pg_strict costs inside Postgres

The [Zig port](pguana/src/root.zig) took 72 ns less per call than [upstream Rust](https://github.com/spa5k/pg_strict/tree/190145cc8d3c06a6b57fd625ae452eb1861cffc4) to validate an `UPDATE` string. The hook on an actual `UPDATE` showed no clear advantage for either implementation over the [C baseline](c/pg_strict.c).

Each cell gives the median thread CPU time in nanoseconds, with the interquartile range in parentheses. The driver ran ten rounds after warmup and rotated the order of the implementations each round.

| Operation | No extension | C | Rust with pgrx | Zig with pguana |
| --- | ---: | ---: | ---: | ---: |
| `pg_strict_version()` | n/a | 5.82 (0.05) | 17.76 (0.07) | 6.48 (0.04) |
| `pg_strict_validate_update(text)` | n/a | 442.48 (0.38) | 522.85 (1.90) | 451.05 (0.28) |
| `pg_strict_check_where_clause(text, text)` | n/a | 446.11 (0.52) | 543.13 (1.28) | 458.93 (0.43) |
| SPI `SELECT 1`, check off | 1657.61 (10.49) | 1659.43 (8.54) | 1671.37 (7.02) | 1660.37 (11.44) |
| SPI `UPDATE`, check on | 6853.11 (46.49) | 6848.15 (52.82) | 6871.29 (42.47) | 6891.09 (43.65) |

The [driver](bench_driver/bench_driver.c) resolves each function once and calls it through `FunctionCallInvoke`. The SPI rows include `SPI_execute` and result cleanup. The `UPDATE` matches no rows. None of these tests includes a client round trip.

The [raw samples](results/results-2026-12-31.json) come from PostgreSQL 18.7 on Arm Neoverse V3. The [environment record](results/environment-2026-12-31.txt) lists the build flags and tool versions. The original run used pguana at `7f305ca` and pgrx 0.20.1. The [harness](harness/run.py) checks the version and three `WHERE` cases before it starts the timer.

## Why the table omits `config_srf`

The original query joined `generate_series(1, 50000)` to `LATERAL pg_strict_config()`. The function took no argument from the series. In [all three plans](results/lateral-explain-2026-12-31.txt), the function scan shows `loops=1`. The raw file retains that row, but division by 50,000 gives no useful cost per call.

## Reproduce

Use Linux with PostgreSQL 18, its server headers, GCC, Python 3 and Zig 0.17.1. Run the commands from the repository root as a non-root user. The Zig port uses the pguana checkout that contains this directory. The Rust build fetches the original source at the pinned commit. This repository includes no upstream Rust source.

1. Create an isolated workspace and build the C baseline and `bench_driver`:

```sh
WORK_DIR=$(mktemp -d)
bash docs/research/pg-strict/c/build.sh "$WORK_DIR"
```

2. Build the Zig port in `ReleaseFast`:

```sh
(
    cd docs/research/pg-strict/pguana
    ZIG_LOCAL_PKG_DIR="$WORK_DIR/zig-pkg" ZIG_LOCAL_CACHE_DIR="$WORK_DIR/zig-cache" \
        zig build -Doptimize=ReleaseFast --prefix "$WORK_DIR/pguana"
)
```

3. Put `cargo-pgrx` 0.20.1, Cargo, `rustc`, `rustfmt` and Clang on `PATH`. Set `LIBCLANG_PATH` to the directory that contains `libclang`. Build the Rust extension:

```sh
bash docs/research/pg-strict/pgrx/build.sh "$WORK_DIR"
```

4. Run the 10-round interleaved benchmark harness:

```sh
python3 docs/research/pg-strict/harness/run.py --work-dir "$WORK_DIR"
```

Use `--keep-aslr` to skip `setarch <arch> -R`. Pass a subset of implementation
names (for example `none c pguana`) to run without `pgrx`. Remove `"$WORK_DIR"`
after you save `results.json`.
