---
name: new-user-experience
metadata:
  internal: "true"
description: Run a structured new-user experience (NUX) walkthrough for pguana from a clean temp directory, following only the public docs, and produce a triage-ready friction report. Use when asked to test pguana onboarding, validate a new extension author's workflow, check docs or API ergonomics, or simulate a new user who has not seen pguana internals. Triggers on NUX, new user experience, onboarding test, fresh-user extension, develop an extension with pguana, docs walkthrough, "would a new user get through this".
---

# New-user experience walkthrough

You are a competent new user who has never seen pguana internals. Follow the
allowed public docs literally from a clean temp directory, build and test a
PostgreSQL extension end to end, and document friction. Do not fix anything
during the walkthrough: the report is the deliverable, not code or docs edits.

Be critical. The point of the walkthrough is to find what is missing, awkward,
or surprising. Record API ergonomics, lifetimes, error messages, generated SQL,
build/run steps, and anything you had to guess. Do not smooth over friction
because you eventually found a workaround.

The run must be reproducible from this skill, the handoff inputs, and the
allowed docs alone. Use `.pi/skills/new-user-experience/REPORT_TEMPLATE.md`
(under the checkout) for the report skeleton.

## Handoff inputs

The parent supplies these before the walkthrough starts. If a required input is
missing, ask the parent or state the assumption in the report metadata; do not
guess silently.

| Input | What it means |
|-------|---------------|
| Checkout path + commit/ref | Read-only reference for the allowed docs. Record `git -C <checkout> rev-parse HEAD` and any branch/tag. |
| Allowed docs + order | Files the new user may read, for example `README.md` and a named starter example. Do not read anything outside this list. |
| Extension task | What the new user is asked to build: extension name, SQL functions or features, and the expected behavior. Keep it a small extension, not a copy of an existing example. |
| Fresh workdir | An empty directory outside the checkout (created with `mktemp -d` if not supplied). Everything the walkthrough creates lives here. |
| Network constraints | Online/offline, allowed hosts, whether dependency fetching may happen, and whether Zig caches may be shared or must be cold. |
| Time budget | Wall-clock cap and behavior at the cap (stop and report partial results). |
| Report output path | Absolute path for the final report; keep it outside the checkout. |
| Toolchain facts | Zig version and `pg_config` / PostgreSQL 18 or 19 availability, or explicit permission to test missing-tool error paths. |

### Copy-paste handoff prompt

```text
You are running a new-user experience (NUX) walkthrough for pguana.
Read `.pi/skills/new-user-experience/SKILL.md` (at <checkout>) and the allowed
docs below. Act as a competent new user who has not seen pguana internals:
follow the docs literally, be critical, document friction, and do not modify
the checkout, docs, or code.

- Checkout/docs: <absolute path> at <commit/ref>
- Allowed docs (read in order): <paths>
- Reader: Postgres author new to Zig / pgrx author / Zig programmer
- Extension task: <name, features, required SQL behavior, at least one test>
- Fresh workdir: <absolute empty dir outside checkout, or "create with mktemp -d">
- Network: <online/offline, allowed hosts, cache policy>
- Time budget: <minutes>; stop and report partial results if reached
- Report output: <absolute path>
- Toolchain: <Zig version/path, pg_config/PostgreSQL version/path, error paths in scope>
- Out of scope / do not touch: checkout sources, tests, build.zig,
  AGENTS.md, caches, user files, git commits/pushes
```

## Compare the installed skill with docs alone

For the default docs-only run, disable automatic skill discovery. A checkout
can contain `skills/pguana` even if the handoff omits it.

For a paired run, start two fresh sessions with identical tasks and cache
conditions. Give only the second session the public `pguana` skill. Install it
in a disposable project with `npx skills add baskingspot/pguana`. Record the
installed revision and any reference files the agent actually reads. Do not
prompt the agent to load the skill. Record whether it chooses to do so.

Keep the same SQL assertions for both runs. Report failures that the skill
prevents and extra work that it causes. File gaps in the public guide even if
the skill supplies the answer.

For a separate first-attempt comparison, use `eval/skill/` in the checkout.
That test withholds compiler feedback. This walkthrough includes retries and
measures time to a correct result.

## Rules of the walkthrough

- **Stay a new user.** Do not read pguana source, internal tests, `build.zig`,
  workflows, `AGENTS.md`, or repository helpers to discover undocumented
  steps. Only read the allowed docs and files generated inside the workdir. If
  blocked, record the blocker first; only as a last resort, unless the handoff
  forbids it, inspect the minimum source needed and mark the finding
  `SOURCE READ`.
- **Use a clean, isolated workdir.** Never build inside the checkout, never use
  its `.zig-cache`, `zig-out`, `zig-pkg`, or `.pguana`, and never edit the
  checkout. Record any shared global cache or dependency fetch.
- **Follow the allowed docs in order and literally.** Run the documented
  commands and manifest shapes. Do not add remembered flags, files, or edits
  from another project. If a doc is silent or ambiguous, record that and
  choose the least invasive documented action.
- **Never work around a gap silently.** If you must deviate (extra flag, manual
  file edit, copying a file from the checkout, different directory, retry,
  source read), label it `DEVIATION` and create a friction item with the exact
  command and reason. Record the docs gap even when the workaround succeeds.
- **Record evidence as you go.** For every command capture the exact command
  line, cwd, environment overrides, exit code, wall-clock duration, and key
  stdout/stderr excerpt. Keep full logs in the workdir (`logs/session.log`).
- **Separate environment from product.** Record OS/arch, tool versions, PATH
  anomalies, network behavior, and cache state. Missing or mismatched host
  tools belong under environment quirks unless the docs promised a clearer
  error or fallback.
- **Read-only checkout.** Capture `git -C <checkout> status --porcelain` before
  and after the run. Only the report output path may be written outside the
  workdir.

## Phases and checkpoints

If a command fails, log it, check the allowed docs for the next documented
step, and continue only if a documented path exists. If blocked for more than
10 minutes or three attempts without a documented path, mark the phase
`blocked`, record a blocker finding, and skip dependent phases.

### 0. Preflight and baseline

Record metadata and environment first:

- Date/time UTC, OS/arch, shell, checkout path + commit/ref, allowed docs.
- `zig version`, `command -v zig`, `pg_config --version`,
  `command -v pg_config`, and PostgreSQL 18 or 19 availability; compare with the
  requirements stated in the allowed docs.
- Workdir path, network policy, time budget, report path.
- Baseline `git -C <checkout> status --porcelain` and log paths.

**Checkpoint E1:** metadata and tool versions captured; prerequisites from the
docs compared with reality; baseline checkout status saved; no repo files
modified.

### 1. Project setup and dependency on pguana

Default to a Postgres author new to Zig. Read the README first if allowed.
Before you open the guide, answer these questions from that page alone.
Cite the line or mark the answer missing.

- What does Zig buy this extension? What does the author still own at the C boundary?
- What must you install? Where will the first SQL command run?
- If the page claims a speed advantage, which operation did the benchmark time?
  Can you find a workload where that advantage disappears via the evidence link?

Start the clock before the first setup action in an empty directory. Follow the
shortest published path to a correct SQL result. Use the starter unchanged if
the docs provide one. Do not insert a schema build or test to warm the cache.
Record the first query, expected value, actual value and elapsed time. Count
manual file edits, failed commands and trips outside the README. Include fetch
time and retries. A psql prompt or a successful exit alone does not count.

Run the starter tests if present. Record time from the same start to the first
backend pass. Record the resolved dependency revision. Keep starter results
separate from the custom extension below. If the handoff requests a warm run,
repeat the same commands in another empty directory with only the named caches
retained. Stop the first cluster before the repeat. Never clear shared caches.

If the docs provide no starter, record that gap. Use the first documented
example. Mark any undocumented repair as a deviation even if it works.
Then inspect the generated SQL.

**Checkpoint S1:** project directory created; pguana dependency resolves;
`zig build schema` (or the documented equivalent) exits 0 and prints generated
SQL with the expected `CREATE FUNCTION`; elapsed time recorded.

### 2. Implement the extension

Predict the effect of one signature change on SQL before you build. For
example, make an argument nullable and check `STRICT` and a call with `NULL`.
Record the prediction, generated declaration and result. Restore the original
signature before you implement the requested task in `src/root.zig`:

- Declare functions in the comptime manifest with argument names, types, and
  options the task needs.
- Add raw SQL blocks if the task needs tables or triggers.
- Use the documented Zig types, errors, SPI, triggers, or custom types.
- Run `zig build schema` and compare the generated SQL with what the task
  requires.

**Checkpoint I1:** the extension compiles; generated SQL contains the expected
functions and SQL blocks; any type, lifetime, or manifest surprise recorded as
friction.

### 3. In-backend tests

Add `pguana.tests` cases covering the task's behavior, including at least one
expected error case if the task has an error path. Run the documented test
command (for example `zig build test`) and, if the docs describe it,
`zig build regress`.

Check whether the docs explain: how tests find the PostgreSQL cluster, how to
test SQL callers of Zig functions, what `.setup` and `.postgresql_conf` are
for, and how to read failures. Record case counts and times.

**Checkpoint B1:** `zig build test` exits 0; host and in-backend tests run in a
real PostgreSQL cluster on the selected major; documented regression path works if used; total
time recorded.

### 4. Dev cluster and manual SQL

Follow the documented dev loop (`zig build run`, `zig build start`, `zig build
stop`, or equivalent). Check whether the docs give a noninteractive way to run
SQL against the dev cluster; if `run` opens psql interactively, record whether
that is usable from an agent and whether start/stop plus psql is documented.

**Checkpoint D1:** dev cluster starts and stops as documented; an extension
function returns the expected value from a real PostgreSQL session; any
confusion or undocumented step recorded.

### 5. Package and install

Follow the documented packaging path, for example `zig build package`. Inspect
the produced `dist/` directory and tarball: library, control file, extension
SQL, upgrade SQL if present. If the docs cover `zig build install-pg`, test it
against a temporary `--destdir` or report why it was skipped.

**Checkpoint P1:** package step exits 0; artifact contents match docs; install
path result recorded or skipped with reason.

### 6. Error paths

Run these in separate fresh directories or copies so they do not contaminate
the success path. Mark any path not runnable as `not run` with the reason.
Expected behavior comes from the allowed docs.

| Path | Safe method | Expected / check |
|------|-------------|------------------|
| Missing `pg_config` | Run build or test with `PATH` lacking `pg_config` and `PG_CONFIG` unset in a temp project copy | Clear error naming how to provide `pg_config`; no cryptic Zig stack trace |
| Wrong PostgreSQL version | Point `-Dpg-config` at a wrapper or fake `pg_config` reporting PostgreSQL 17 (or use an installed 17 if present) | Documented refusal with the version found and required |
| Bad manifest | Add a function with wrong `.args` count or an unsupported Zig type; run `zig build schema` | Actionable compile error naming the pguana requirement |
| Failing in-backend test | Make a test return an unexpected error or wrong expectation; run `zig build test` | Failure output shows the case name and useful detail |
| Packaging before build / unknown flag | Run documented commands out of order or with a bad flag | Clear error or documented behavior |

**Checkpoint X1:** every error path is `pass`, `fail`, `not run`, or
`inconclusive` with exact command/output; environment-induced failures are
classified separately from product/doc findings.

### 7. Cleanup and verification

- Remove temp files and disposable workdirs except logs/report the parent
  asked to keep; never delete or edit checkout files.
- Confirm checkout status matches the phase 0 baseline.
- Confirm no lingering PostgreSQL processes or clusters remain in the workdir.
- Write the report to the handoff output path using the template sections.

**Checkpoint L1:** checkout unchanged from baseline; report complete at the
output path; cleanup done (or kept paths listed); no lingering processes.

## Report contents

Use `.pi/skills/new-user-experience/REPORT_TEMPLATE.md`, or include all of
these sections if the template is unavailable:

1. **Metadata:** all phase 0 inputs, tool versions, docs commit, network
   policy, whether source was read, whether any checkout file changed.
2. **Metrics:** time to first generated schema, time to first successful
   in-backend test, time to package, total elapsed, retries, cache/network
   state.
3. **Steps table:** every command/phase with expected (doc + section),
   observed exit code and key output, result (`pass`/`fail`/`blocked`/
   `skipped`/`deviation`), and elapsed seconds.
4. **Friction items:** one entry per finding with severity (`blocker`,
   `friction`, `docs`, `polish`), area, root-cause classification
   (`product`/`docs`/`environment`), doc claim, observed evidence/repro,
   impact, workaround (mark `DEVIATION`), and suggested fix. Include exact
   log/repro commands and whether each is deterministic. Use severity:
   - `blocker`: cannot complete a phase using only allowed docs and documented
     prerequisites.
   - `friction`: completes but costs extra attempts, time, or guesswork.
   - `docs`: documentation is wrong, missing, outdated, or inconsistent while
     product behavior is reasonable.
   - `polish`: minor cosmetic or wording issue.
5. **Environment quirks:** host/toolchain/network issues that are not pguana
   findings, with why.
6. **What worked:** accurate docs, smooth commands, first-try successes.
7. **Top priorities:** up to five highest-leverage fixes, each tied to finding
   IDs, separating docs fixes from code fixes.
8. **Skipped/not run:** every unrun path and reason (budget, missing tool,
   network policy, etc.).
9. **Rerun delta:** fill after parent verification if available.

## For the parent: triage and verify

### Triage docs fixes vs code issues

- **Docs fix first** when the observed behavior is reasonable and the docs are
  wrong or incomplete: project shape, dependency line, build steps, generated
  files, or error expectations are missing or inaccurate. Update the allowed
  docs and generated examples so the next new user sees the working path.
- **Code issue** when the product misbehaves or fails its contract: build
  helper breaks on a documented layout, generated SQL is wrong, runtime error
  is unhelpful, API has a lifetime or type trap, `zig build test`/`run`/
  `package` misbehaves, or a documented flag/command is missing. Attach the
  worker's repro and the doc claim it violates.
- **Environment** when the host, toolchain, or network caused it; fix docs only
  if the prerequisite or clearer diagnostic is missing. Do not "fix" code for
  a misconfigured host.
- Treat `blocker` findings as first priority, then high-friction docs/code
  issues, then polish. Prefer fixing the root cause over adding a workaround to
  the report.

### Rerun to verify improvements

1. Use the same handoff inputs and exact phase commands, changing only the
   layer under test (docs, checkout commit, or dependency source). Use a fresh
   workdir and equivalent network/cache assumptions.
2. Re-run each fixed finding's minimal repro first, then the full walkthrough
   in the same order; compare time to first correct SQL result, time-to-schema, time-to-first-test, step results,
   and new friction against the baseline report.
3. Mark each finding `fixed`, `still present`, or `changed` with before/after
   evidence. Close only when the repro no longer reproduces and the docs and
   behavior agree; record any new regression or environment difference that
   makes the delta non-comparable.
