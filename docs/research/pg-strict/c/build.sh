#!/usr/bin/env bash
# Build the C pg_strict baseline and bench_driver extensions into WORK_DIR.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
WORK_DIR="${1:-${WORK_DIR:?pass WORK_DIR (e.g. WORK_DIR=\$(mktemp -d))}}"
PG_CONFIG="${PG_CONFIG:-pg_config}"
CC="${CC:-gcc}"
PG_INC="$("$PG_CONFIG" --includedir-server)"

OUT_LIB="$WORK_DIR/c/lib"
OUT_SHARE="$WORK_DIR/c/share/extension"
DRV_LIB="$WORK_DIR/bench_driver/lib"
DRV_SHARE="$WORK_DIR/bench_driver/share/extension"

# Drop nixpkgs cc-wrapper flags when running inside a Nix dev shell so the C
# baseline compiles with plain compiler defaults.
unset NIX_CFLAGS_COMPILE NIX_CFLAGS_COMPILE_aarch64_unknown_linux_gnu NIX_CFLAGS_COMPILE_x86_64_unknown_linux_gnu
unset NIX_CFLAGS_COMPILE_BEFORE_aarch64_unknown_linux_gnu NIX_CFLAGS_COMPILE_AFTER_aarch64_unknown_linux_gnu
unset NIX_CFLAGS_COMPILE_BEFORE_x86_64_unknown_linux_gnu NIX_CFLAGS_COMPILE_AFTER_x86_64_unknown_linux_gnu
unset NIX_HARDENING_ENABLE NIX_HARDENING_ENABLE_aarch64_unknown_linux_gnu NIX_HARDENING_ENABLE_x86_64_unknown_linux_gnu
unset NIX_CFLAGS_LINK NIX_CFLAGS_LINK_aarch64_unknown_linux_gnu NIX_CFLAGS_LINK_x86_64_unknown_linux_gnu
unset NIX_ENFORCE_NO_NATIVE NIX_ENFORCE_NO_NATIVE_aarch64_unknown_linux_gnu NIX_ENFORCE_NO_NATIVE_x86_64_unknown_linux_gnu
unset NIX_LDFLAGS NIX_LDFLAGS_aarch64_unknown_linux_gnu NIX_LDFLAGS_x86_64_unknown_linux_gnu
unset NIX_LDFLAGS_BEFORE_aarch64_unknown_linux_gnu NIX_LDFLAGS_AFTER_aarch64_unknown_linux_gnu
unset NIX_LDFLAGS_BEFORE_x86_64_unknown_linux_gnu NIX_LDFLAGS_AFTER_x86_64_unknown_linux_gnu

CFLAGS=(-O3 -fPIC -shared -Wall -Wextra -Wno-unused-parameter -I"$PG_INC")

mkdir -p "$OUT_LIB" "$OUT_SHARE" "$DRV_LIB" "$DRV_SHARE"

"$CC" "${CFLAGS[@]}" "$ROOT_DIR/c/pg_strict.c" -o "$OUT_LIB/pg_strict.so"
cp "$ROOT_DIR/c/pg_strict.control" "$OUT_SHARE/"
cp "$ROOT_DIR/c/pg_strict--1.1.0.sql" "$OUT_SHARE/"

"$CC" "${CFLAGS[@]}" "$ROOT_DIR/bench_driver/bench_driver.c" -o "$DRV_LIB/bench_driver.so"
cp "$ROOT_DIR/bench_driver/bench_driver.control" "$DRV_SHARE/"
cp "$ROOT_DIR/bench_driver/bench_driver--0.1.0.sql" "$DRV_SHARE/"
