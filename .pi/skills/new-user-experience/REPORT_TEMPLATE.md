# pguana NUX report

## Metadata

| Field | Value |
|-------|-------|
| Run date (UTC) | |
| Worker / session | |
| OS / arch | |
| Shell | |
| Checkout | `<path> @ <commit/ref>` |
| Docs allowed | |
| Reader and prior Zig experience | |
| README answers and missing evidence | |
| Extension task | |
| Dependency form used | `path` / `git` / `release` |
| Zig version / path | |
| PostgreSQL / pg_config | |
| Workdir | |
| Network constraints | |
| Time budget / elapsed | |
| Source read during walkthrough? | `no` / `yes (see NUX-XX)` |
| Checkout modified? | `no` (expected) |

## Metrics

| Metric | Value | Breakdown / notes |
|--------|-------|-------------------|
| First correct starter SELECT | `N s` | query, expected and actual result, cold or warm |
| First starter backend pass | `N s` | from the same start, or reason absent |
| Before first result | | manual edits, failed commands, docs detours, resolved commit |
| Signature change | | prediction, generated SQL, observed result |
| Time to first generated schema | `N s` | project setup `N s` + first `zig build schema` `N s` |
| Time to first in-backend test pass | `N s` | implement `N s` + `zig build test` `N s` |
| Time to package | `N s` | `zig build package` `N s` + inspect `N s` |
| Total walkthrough elapsed | `N s` | |
| Retries / extra attempts | | |
| Cache / network state | | e.g. shared Zig global cache, dependencies fetched on demand |

Use separate tables for cold and warm runs. Measure both starter times from the first setup action. Include downloads and retries. The implementation test below covers the custom extension.

- **Time to first generated schema:** wall-clock from creating the project
  directory through the first successful `zig build schema` that prints the
  expected SQL.
- **Time to first in-backend test pass:** wall-clock from starting the task
  implementation through the first `zig build test` where all host and
  in-backend cases pass.
- **Time to package:** wall-clock from starting `zig build package` through a
  verified `dist/` staging directory and tarball.

## Steps

Result values: `pass`, `fail`, `blocked`, `skipped`, `deviation`.

| # | Phase | Command (cwd / env) | Expected (doc + section) | Observed (exit, key output) | Result | Time (s) |
|---|-------|---------------------|--------------------------|------------------------------|--------|----------|
| 1 | preflight | | | | | |
| 2 | project-setup | | | | | |
| 3 | implement | | | | | |
| 4 | in-backend-tests | | | | | |
| 5 | dev-cluster | | | | | |
| 6 | package | | | | | |
| 7 | error-paths | | | | | |
| 8 | cleanup | | | | | |

## Friction items

Severity definitions:

- **blocker:** a phase cannot be completed using only the allowed docs and
  documented prerequisites; requires an undocumented workaround, source
  lookup, or abandonment.
- **friction:** the phase completes, but with extra attempts, misleading
  output, ambiguity, avoidable waiting, or unrecorded assumptions.
- **docs:** documentation is incorrect, missing, outdated, or inconsistent
  with observed behavior, where the product behavior itself is reasonable.
- **polish:** cosmetic or minor non-blocking issue (typo, awkward wording,
  small UX papercut).

Root-cause classification: `product` / `docs` / `environment`.

### NUX-01: `<short title>`

- **Severity:** `blocker` / `friction` / `docs` / `polish`
- **Area:** `getting-started` / `project-setup` / `manifest` / `types` /
  `build` / `test` / `spi` / `triggers` / `dev-cluster` / `package` /
  `error-paths` / `docs` / `environment` / `other`
- **Classification:** `product` / `docs` / `environment`
- **Doc claim / expected:** `<file#section>` says ...
- **Observed:** exact command, exit code, output excerpt
- **Evidence / repro:** minimal steps or log path; deterministic `yes/no`
- **Impact:** who hits it, time lost, whether it blocks
- **Workaround:** what you did; mark `DEVIATION` if you left the documented path
- **Suggested fix:** concrete docs edit or code change; note confidence

## Environment quirks (not product findings)

- ...

## What worked

- ...

## Top priorities

1. `NUX-XX` - why this first (blocker count, time-to-schema impact, breadth)
2. ...

## Skipped / not run

| Item | Reason |
|------|--------|
| | |

## Rerun delta (for parent verification)

| Metric / finding | Baseline | Rerun | Delta / status |
|------------------|----------|-------|----------------|
| First correct starter SELECT | `N s` | query, expected and actual result, cold or warm |
| First starter backend pass | `N s` | from the same start, or reason absent |
| Before first result | | manual edits, failed commands, docs detours, resolved commit |
| Signature change | | prediction, generated SQL, observed result |
| Time to first generated schema | | | |
| Time to first in-backend test pass | | | |
| Time to package | | | |
| NUX-01 | | | `fixed` / `still present` / `changed` |
