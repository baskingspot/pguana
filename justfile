# pguana: a toolkit for writing PostgreSQL extensions in Zig. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests for the library and CLI")]
[group("test")]
test:
    zig build test --summary all

[doc("Build every example and run its host and in-backend tests against a fresh PostgreSQL 18 cluster")]
[group("test")]
example:
    #!/usr/bin/env bash
    set -euo pipefail
    for dir in examples/*/; do
        echo "== ${dir}"
        (cd "$dir" && zig build test)
    done

[doc("Run every example's SQL regression tests in a fresh cluster")]
[group("test")]
regress:
    #!/usr/bin/env bash
    set -euo pipefail
    shopt -s nullglob
    for dir in examples/*/; do
        files=("$dir"tests/regress/sql/*.sql)
        if [ ${#files[@]} -gt 0 ]; then
            echo "== ${dir}"
            (cd "$dir" && zig build regress)
        fi
    done

[doc("Run the in-backend benchmarks in examples/bench; args pass to the command: just bench --count=5 --filter=SpiExec")]
[group("bench")]
bench *ARGS:
    cd examples/bench && zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the rows build and run, without measuring")]
[group("bench")]
bench-smoke:
    cd examples/bench && zig build bench -- --benchtime=8x --count=1 --no-env

[doc("Lint Zig (ziglint and baskingspot-lint), Nix, Markdown, the workflows, and this justfile")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src examples
    ziglint fmt --check src build.zig examples
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src build.zig examples
    nix fmt
    oxfmt README.md AGENTS.md .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test example regress lint bench-smoke
