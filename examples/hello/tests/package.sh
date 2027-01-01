#!/usr/bin/env bash
# Exercise the installed files, not the development search paths in zig-out.
set -euo pipefail
cd "$(dirname "$0")/.."
zig build package

pg_config=${PG_CONFIG:-pg_config}
bindir=$("$pg_config" --bindir)
sharedir=$("$pg_config" --sharedir)
pkglibdir=$("$pg_config" --pkglibdir)
work=$(mktemp -d "${TMPDIR:-/tmp}/pguana-package.XXXXXX")
data=$work/data
cleanup() {
    if [[ -f $data/postmaster.pid ]]; then
        "$bindir/pg_ctl" -D "$data" -m fast -w stop
    fi
    chmod -R u+w "$work"
    rm -rf "$work"
}
trap cleanup EXIT

# PostgreSQL locates $libdir and $system relative to the server executable.
# Preserve the installation layout under a private, writable prefix.
iso=$work/iso
mkdir -p "$iso$bindir" "$iso$sharedir" "$iso$pkglibdir"
cp "$bindir/initdb" "$bindir/postgres" "$bindir/pg_ctl" "$iso$bindir/"
cp -R "$sharedir/." "$iso$sharedir/"
cp -R "$pkglibdir/." "$iso$pkglibdir/"
chmod -R u+w "$iso$sharedir" "$iso$pkglibdir"

tar -xzf dist/hello-0.1.0.tar.gz -C "$work"
cd "$work"
cp -R hello-0.1.0/lib/. "$iso$pkglibdir/"
cp -R hello-0.1.0/share/extension/. "$iso$sharedir/extension/"
"$iso$bindir/initdb" --no-sync -D "$data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
cat >>"$data/postgresql.conf" <<EOF
listen_addresses = ''
unix_socket_directories = '$work'
port = 55432
EOF
if ! "$iso$bindir/pg_ctl" -D "$data" -l "$work/server.log" -w start; then
    cat "$work/server.log" >&2
    exit 1
fi

sql() {
    "$bindir/psql" -X -qAt -v ON_ERROR_STOP=1 -h "$work" -p 55432 -U postgres -d postgres -c "$1"
}
check() {
    local actual
    actual=$(sql "$1")
    if [[ $actual != "$2" ]]; then
        printf '%s: expected %s, got %s\n' "$1" "$2" "$actual" >&2
        exit 1
    fi
}
check 'SHOW extension_control_path' \$system
check 'SHOW dynamic_library_path' \$libdir
sql "CREATE EXTENSION hello VERSION '0.1.0'"
check "SELECT probin FROM pg_proc WHERE proname = 'hello'" \$libdir/hello
check "SELECT hello('Zig')" 'Hello, Zig!'
check "SELECT extversion FROM pg_extension WHERE extname = 'hello'" '0.1.0'
sql "ALTER EXTENSION hello UPDATE TO '0.1.1'"
check 'SELECT hello_upgraded()' 'upgraded'
check "SELECT extversion FROM pg_extension WHERE extname = 'hello'" '0.1.1'
sql 'DROP EXTENSION hello'
check "SELECT count(*) FROM pg_extension WHERE extname = 'hello'" 0
check "SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace" 0
echo 'ok - hello package install and upgrade'
