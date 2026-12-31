#!/usr/bin/env bash
# Fetch and build upstream spa5k/pg_strict (pgrx 0.20.1) at a pinned commit.
# No Rust source from spa5k/pg_strict is vendored in this repository because
# the upstream repository does not include a LICENSE file.
set -euo pipefail

UPSTREAM_URL="https://github.com/spa5k/pg_strict.git"
UPSTREAM_COMMIT="190145cc8d3c06a6b57fd625ae452eb1861cffc4"

WORK_DIR="${1:-${WORK_DIR:?pass WORK_DIR (e.g. WORK_DIR=\$(mktemp -d))}}"
PG_CONFIG_BIN="$(command -v "${PG_CONFIG:-pg_config}")"
PG_MAJOR="$("$PG_CONFIG_BIN" --version | awk '{print $2}' | cut -d. -f1)"
if [ "$PG_MAJOR" != "18" ] && [ "$PG_MAJOR" != "19" ]; then
    echo "unsupported PostgreSQL major: $PG_MAJOR (expected 18 or 19)" >&2
    exit 1
fi

PGRX_WORK="$WORK_DIR/pgrx-build"
SRC="$PGRX_WORK/src-tree"
export PGRX_HOME="$PGRX_WORK/.pgrx"
export CARGO_HOME="${CARGO_HOME:-$PGRX_WORK/cargo-home}"
export CARGO_TARGET_DIR="$PGRX_WORK/target"

mkdir -p "$PGRX_WORK"
if [ ! -d "$SRC/.git" ]; then
    git clone "$UPSTREAM_URL" "$SRC"
fi
git -C "$SRC" fetch --depth 1 origin "$UPSTREAM_COMMIT" || true
git -C "$SRC" checkout --detach "$UPSTREAM_COMMIT"
actual_commit="$(git -C "$SRC" rev-parse HEAD)"
if [ "$actual_commit" != "$UPSTREAM_COMMIT" ]; then
    echo "commit mismatch: expected $UPSTREAM_COMMIT, got $actual_commit" >&2
    exit 1
fi

# Clear nixpkgs cc-wrapper flags so pgrx-c-macros's clang driver and libclang
# observe identical preprocessor environments.
unset NIX_CFLAGS_COMPILE NIX_CFLAGS_COMPILE_aarch64_unknown_linux_gnu NIX_CFLAGS_COMPILE_x86_64_unknown_linux_gnu
unset NIX_CFLAGS_COMPILE_BEFORE_aarch64_unknown_linux_gnu NIX_CFLAGS_COMPILE_AFTER_aarch64_unknown_linux_gnu
unset NIX_CFLAGS_COMPILE_BEFORE_x86_64_unknown_linux_gnu NIX_CFLAGS_COMPILE_AFTER_x86_64_unknown_linux_gnu
unset NIX_HARDENING_ENABLE NIX_HARDENING_ENABLE_aarch64_unknown_linux_gnu NIX_HARDENING_ENABLE_x86_64_unknown_linux_gnu
unset NIX_CFLAGS_LINK NIX_CFLAGS_LINK_aarch64_unknown_linux_gnu NIX_CFLAGS_LINK_x86_64_unknown_linux_gnu
unset NIX_ENFORCE_NO_NATIVE NIX_ENFORCE_NO_NATIVE_aarch64_unknown_linux_gnu NIX_ENFORCE_NO_NATIVE_x86_64_unknown_linux_gnu
unset NIX_LDFLAGS NIX_LDFLAGS_aarch64_unknown_linux_gnu NIX_LDFLAGS_x86_64_unknown_linux_gnu
unset NIX_LDFLAGS_BEFORE_aarch64_unknown_linux_gnu NIX_LDFLAGS_AFTER_aarch64_unknown_linux_gnu
unset NIX_LDFLAGS_BEFORE_x86_64_unknown_linux_gnu NIX_LDFLAGS_AFTER_x86_64_unknown_linux_gnu

if [ ! -f "$PGRX_HOME/config.toml" ]; then
    cargo pgrx init "--pg${PG_MAJOR}" "$PG_CONFIG_BIN"
fi

(
    cd "$SRC"
    cargo pgrx package --pg-config "$PG_CONFIG_BIN" --no-default-features --features "pg${PG_MAJOR}"
)

PKG_ROOT="$CARGO_TARGET_DIR/release/pg_strict-pg${PG_MAJOR}"
OUT_LIB="$WORK_DIR/pgrx/lib"
OUT_SHARE="$WORK_DIR/pgrx/share/extension"
mkdir -p "$OUT_LIB" "$OUT_SHARE"

SO_PATH="$(find "$PKG_ROOT" -name 'pg_strict.so' -o -name 'pg_strict.dylib' | head -n 1)"
CTL_PATH="$(find "$PKG_ROOT" -name 'pg_strict.control' | head -n 1)"
SQL_PATH="$(find "$PKG_ROOT" -name 'pg_strict--*.sql' | head -n 1)"

cp "$SO_PATH" "$OUT_LIB/"
cp "$CTL_PATH" "$OUT_SHARE/"
cp "$SQL_PATH" "$OUT_SHARE/"
