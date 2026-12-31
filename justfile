# pguana: a toolkit for writing PostgreSQL extensions in Zig. `just --list` shows the recipes.
# AGENTS.md holds the working conventions.

[private]
default:
    @just --list

[doc("Unit tests for the library and CLI")]
[group("test")]
test:
    zig build test --summary all

[doc("Build the hello example and run its host and in-backend tests against a fresh PostgreSQL 18 cluster")]
[group("test")]
[working-directory("examples/hello")]
example:
    zig build test --summary all

[doc("Run the hello example's SQL regression tests in a fresh cluster")]
[group("test")]
[working-directory("examples/hello")]
regress:
    zig build regress

[doc("Lint Zig (ziglint and baskingspot-lint), Nix, Markdown, the workflows, and this justfile")]
[group("lint")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check src build.zig
    nix fmt -- --ci
    oxfmt --check README.md AGENTS.md .github
    actionlint
    zizmor .
    just --fmt --check

[doc("Format everything lint checks")]
[group("lint")]
fmt:
    ziglint fmt src build.zig
    nix fmt
    oxfmt README.md AGENTS.md .github
    just --fmt

[doc("Everything CI runs")]
[group("ci")]
ci: test example regress lint
