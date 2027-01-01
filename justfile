# pguana: a toolkit for writing PostgreSQL extensions in Zig. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests for the library and CLI")]
[group("test")]
test:
    zig build test --summary all
    cd tests/backend && zig build test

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

[doc("Install the hello package tarball into an isolated PostgreSQL installation and test its upgrade")]
[group("test")]
package-test:
    examples/hello/tests/package.sh

[doc("Run the in-backend benchmarks in examples/bench; args pass to the command: just bench --count=5 --filter=SpiExec")]
[group("bench")]
bench *ARGS:
    cd examples/bench && zig build bench -- {{ ARGS }}

[doc("Run every benchmark once: proves the rows build and run, without measuring")]
[group("bench")]
bench-smoke:
    cd examples/bench && zig build bench -- --benchtime=8x --count=1 --no-env

[private]
api:
    docgen --root src/root.zig --title pguana --repo-url https://github.com/baskingspot/pguana --rev main --format json --out docs/data

[doc("Build the site into zig-out/site/pguana/: docgen JSON rendered by the theme's api.html")]
[group("docs")]
doc: api
    baskingspot-docs build pguana

[doc("Edit the guide with live reload (http://127.0.0.1:1111)")]
[group("docs")]
guide: api
    baskingspot-docs serve pguana

[doc("Deploy the rendered site to Cloudflare as an assets-only Worker (config in wrangler.jsonc). Needs CLOUDFLARE_API_TOKEN in the environment, plus CLOUDFLARE_ACCOUNT_ID if the token can see more than one account")]
[group("docs")]
doc-deploy: doc
    wrangler deploy

[doc("Lint Zig (ziglint and baskingspot-lint), Nix, Markdown, the workflows, and this justfile")]
[group("lint")]
lint:
    shellcheck examples/hello/tests/package.sh
    shfmt -d -i 4 examples/hello/tests/package.sh
    ziglint
    baskingspot-lint src examples starter tests
    ziglint fmt --check src build.zig examples starter tests
    clang-format --dry-run --Werror src/shim.c src/shim.h include/pguana.h
    clang-tidy --verify-config
    clang-tidy src/shim.c -- -D_GNU_SOURCE=1 -I include -isystem $(pg_config --includedir-server) -isystem $(pg_config --includedir)
    clang-tidy include/pguana.h -- -x c-header -D_GNU_SOURCE=1 -I include -isystem $(pg_config --includedir-server) -isystem $(pg_config --includedir)
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md docs/content docs/config.toml wrangler.jsonc .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    shfmt -w -i 4 examples/hello/tests/package.sh
    ziglint fmt src build.zig examples starter tests
    clang-format -i src/shim.c src/shim.h include/pguana.h
    nix fmt
    oxfmt README.md AGENTS.md docs/content docs/config.toml wrangler.jsonc .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test example regress package-test lint bench-smoke doc
