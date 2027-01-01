# Test the pguana skill

The test asks two fresh agents to change the same [starter](../../starter). Both get a copy of the README and guide. Only one gets the [pguana skill](../../skills/pguana). Neither gets a compiler or the [SQL checks](checks.json). Each agent can inspect and edit its files before it submits one attempt.

The grader copies only `src/root.zig` into a separate starter with a path dependency on this checkout. A pass requires all of these results:

- `zig build schema` succeeds.
- `zig build test` succeeds and reports at least one passing backend case.
- The independent SQL checks pass in Postgres through `zig build run`.

A pass measures the tested behavior. It does not establish code quality, test coverage or time to a fix after compiler feedback. Read the generated source for requirements such as parameter binding that the SQL checks cannot establish.

## Run a comparison

Use a disposable environment without production credentials. The grader executes model-generated native code as your user. The [path check](paths.mjs) limits agent tools during generation. It is not a sandbox.

Use Python 3.10 or later, [pi](https://pi.dev), Zig 0.17.1 and PostgreSQL 18 with server headers. Run as a non-root user. Configure a model in pi. Each prompt uses a separate session and can incur API charges.

Run these commands from the repository root:

```sh
work=$(mktemp -d)
python3 eval/skill/run.py route "$work/routes"
python3 eval/skill/run.py generate "$work/attempts"
```

`route` checks whether the agent reads `SKILL.md` for each [request](routing.json). `generate` runs each [task](tasks.json) twice per condition. Use `--model provider/id:level` to override the default model. Use `--repeat 1 --tasks write trigger` for a short trial. To add a third condition, pass `--zig-skill /path/to/baskingspot/skills/skills/zig-017` to `generate`.

Review every `src/root.zig` under `$work/attempts`. Reject unsafe code before execution. Keep raw session traces private. After review, run:

```sh
python3 eval/skill/run.py grade-reviewed "$work/attempts"
```

The grader prints the first failed stage or `pass`, whether the agent read the skill, and the final turn token count. It exits nonzero if any attempt fails. Inspect `schema.log`, `test.log` and `sql.log` in the attempt directory. Record infrastructure failures separately. Never count an incomplete model response as an extension failure.

## Review backend behavior

The `parse`, `lifetime` and `scope` tasks postdate the first comparison. Use `--tasks parse lifetime scope` for a separate run.

Record source review separately from the SQL result:

- `parse`: Check that the function consumes only `syntax_error` and propagates other reports.
- `lifetime`: Trace both labels to memory that survives the next query and `finish()`. Check that formatting occurs after disconnect.
- `scope`: Check that both success and failure restore the setting. A PL/pgSQL exception block rolls back its own changes and can mask absent cleanup.

Reject direct C bindings and separate heaps. Do not count a source review as a SQL pass.

## Change the skill

Use a failure to identify a missing decision or an incorrect API assumption. Fix incorrect public docs even if the skill can supply the answer. Add one rule or remove one distraction. Rerun both conditions with the same model and tools. Reserve new prompts until after the edit. Report those results separately from the tasks that informed the change.

The [Agent Skills guidance](https://agentskills.io/skill-creation/best-practices) and [Anthropic's authoring guide](https://platform.claude.com/docs/en/agents-and-tools/agent-skills/best-practices) recommend a short body with task-specific references. [OpenAI's guidance](https://developers.openai.com/codex/skills/) covers trigger scope. The [Agent Skills evaluation guide](https://agentskills.io/skill-creation/evaluating-skills) describes paired comparisons. The prompts and grader live outside the installable directory so they do not ship with the skill.

## First comparison

The [36 attempts](results.csv) used pi 1.12.0 with DeepSeek V4.1 Flash 1214 at `max`, Zig 0.17.1 and PostgreSQL 18.7 on Arm Linux. The docs and starter came from `bb3bc8a`. The skill matches `52a8563`. The same model had two independent attempts per task per condition. The agents had no compiler feedback.

| Prompts                                                          | Docs alone | Docs and pguana |
| ---------------------------------------------------------------- | ---------: | --------------: |
| Six tasks that informed edits                                    |       8/12 |           12/12 |
| Three new tasks after the last edit (`history`, `ratio`, `swap`) |        6/6 |             6/6 |

The four failures occurred at compile time. Two involved recovery from a duplicate key. One treated `pguana.spi.Conn` as a concrete type. The other compared a SQLSTATE byte slice to an enum literal and passed untyped integers to SPI. One trigger used `switch` on an optional slice. One array function returned an error union without `try` before the optional result coercion. The new tasks show no advantage for either condition.

The agent read the skill in all 18 attempts that offered it. Median total tokens across all turns rose from 80,462 to 92,616 per attempt. This count includes cached input on repeated turns. It does not measure the price of a request. In a separate test with two runs per question, all six relevant requests triggered a read and all six unrelated requests skipped it.

An earlier trial on four prompts gave 7/8 passes in each condition, including a third condition with `zig-017` available. The final test uses only the two conditions above. The first pilot let an agent find examples through the checkout path. The final comparison uses copies and restricts tool paths. The pilot does not contribute to the table.
