"""Generate first attempts, then grade reviewed source in a disposable checkout."""

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
TASKS = json.loads((HERE / "tasks.json").read_text())
CHECKS = json.loads((HERE / "checks.json").read_text())
MODEL = "fireworks/accounts/fireworks/models/deepseek-v4p1-flash-1214:max"
PROMPT = " Replace the starter in src/root.zig only. Zig 0.17.1, PostgreSQL 18. Use local guide.md and README.md as needed. Work only in this directory except for available skills. No shell or compiler is available. Write your best complete implementation, then stop."


def generate(case, model, zig_skill, question=None):
    arm, task, _ = case.name.split("-")
    if question:
        case.mkdir()
    else:
        shutil.copytree(
            ROOT / "starter",
            case,
            ignore=shutil.ignore_patterns(
                ".zig-cache", "zig-out", "zig-pkg", ".pguana", "dist"
            ),
        )
        shutil.copy(ROOT / "docs/content/guide/_index.md", case / "guide.md")
        shutil.copy(ROOT / "README.md", case / "README.md")
    cmd = [
        "pi",
        "-ne",
        "-e",
        str(HERE / "paths.mjs"),
        "-nc",
        "-ns",
        "-np",
        "--no-mcp",
        "--no-session",
        "--model",
        model,
        "--mode",
        "json",
        "--tools",
        "read" if question else "read,grep,write,edit",
    ]
    if arm != "docs":
        skills = [ROOT / "skills/pguana"]
        if arm == "both":
            skills.append(zig_skill)
        for skill in skills:
            cmd += [
                "--skill",
                str(shutil.copytree(skill, case / "available" / skill.name)),
            ]
    with (case / "trace.jsonl").open("x") as out, (case / "stderr").open("x") as err:
        subprocess.run(
            cmd
            + [
                "-p",
                question + " Answer in two sentences."
                if question
                else TASKS[task] + PROMPT,
            ],
            cwd=case,
            stdout=out,
            stderr=err,
            timeout=360,
            check=True,
        )
    events = list(map(json.loads, (case / "trace.jsonl").read_text().splitlines()))
    messages = [event["message"] for event in events if event["type"] == "message_end"]
    visible = any(
        "pguana/SKILL.md" in str(m) for m in messages if m["role"] == "system"
    )
    if visible != (arm != "docs"):
        raise RuntimeError(f"Unexpected skill catalog: {case}")
    messages = [m for m in messages if m["role"] == "assistant"]
    if not messages or messages[-1]["stopReason"] != "stop":
        raise RuntimeError(f"Incomplete model response: {case}")
    successful = {
        e["toolCallId"]
        for e in events
        if e["type"] == "tool_execution_end" and not e["isError"]
    }
    reads = [
        e["args"]["path"]
        for e in events
        if e["type"] == "tool_execution_start"
        and e["toolName"] == "read"
        and e["toolCallId"] in successful
    ]
    metrics = {
        "model": model,
        "loaded": any("pguana/SKILL.md" in path for path in reads),
        "last_turn_tokens": messages[-1]["usage"]["totalTokens"],
        "total_tokens": sum(m["usage"]["totalTokens"] for m in messages),
    }
    (case / "metrics.json").write_text(json.dumps(metrics))
    print(case.name, metrics, flush=True)
    return metrics["loaded"]


def grade(case):
    task = case.name.split("-")[1]
    base = case.parent
    work = base / "judge"
    env = dict(
        os.environ,
        SHED_DISABLE="1",
        ZIG_GLOBAL_CACHE_DIR=str(base / "global"),
        ZIG_LOCAL_CACHE_DIR=str(base / "local"),
        ZIG_LOCAL_PKG_DIR=str(base / "pkg"),
    )
    if not work.exists():
        (work / "src").mkdir(parents=True)
        shutil.copy(ROOT / "starter/build.zig", work)
        zon = (ROOT / "starter/build.zig.zon").read_text()
        dep = (
            ".dependencies = .{ .pguana = .{ .path = "
            + json.dumps(os.path.relpath(ROOT, work))
            + " } },"
        )
        (work / "build.zig.zon").write_text(zon.replace(".dependencies = .{},", dep))
    shutil.copyfile(case / "src/root.zig", work / "src/root.zig")
    sql = "DO $check$ BEGIN " + CHECKS[task] + " END $check$; SELECT 53419;"
    for stage, args in [
        ("schema", ["schema"]),
        ("test", ["test"]),
        ("sql", ["run", "--", "-X", "-At", "-v", "ON_ERROR_STOP=1", "-c", sql]),
    ]:
        try:
            proc = subprocess.run(
                ["zig", "build", *args],
                check=False,
                env=env,
                cwd=work,
                capture_output=True,
                text=True,
                timeout=240,
            )
        finally:
            if stage == "sql":
                subprocess.run(
                    ["zig", "build", "stop"],
                    env=env,
                    cwd=work,
                    check=True,
                    timeout=60,
                    capture_output=True,
                )
        out = proc.stdout + proc.stderr
        (case / f"{stage}.log").write_text(out)
        if (
            proc.returncode
            or (
                stage == "test"
                and not re.search(r"pguana: [1-9]\d* passed, 0 failed", out)
            )
            or (stage == "sql" and "53419" not in proc.stdout.splitlines())
        ):
            return stage
    return "pass"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["generate", "grade-reviewed", "route"])
    parser.add_argument("directory", type=Path)
    parser.add_argument("--model", default=MODEL)
    parser.add_argument(
        "--zig-skill",
        type=Path,
        help="Add a third arm with zig-017 from baskingspot/skills",
    )
    parser.add_argument("--repeat", type=int, default=2)
    parser.add_argument("--tasks", nargs="+", choices=TASKS, default=list(TASKS))
    parser.add_argument("--jobs", type=int, default=3)
    args = parser.parse_args()
    base = args.directory.resolve()
    if args.action != "grade-reviewed":
        if args.repeat < 1 or base.is_relative_to(ROOT):
            parser.error(
                "Use a positive repeat count and a new directory outside the checkout."
            )
        base.mkdir()
        if args.action == "route":
            questions = json.loads((HERE / "routing.json").read_text())
            trials = list(questions) * args.repeat
            with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
                results = pool.map(
                    lambda pair: generate(
                        base / f"skill-route-{pair[0]}", args.model, None, pair[1]
                    ),
                    enumerate(trials),
                )
                failures = [
                    q
                    for q, result in zip(trials, results, strict=True)
                    if result != questions[q]
                ]
            if failures:
                raise SystemExit(f"Unexpected routing: {failures}")
            return
        arms = ["docs", "skill"] + (["both"] if args.zig_skill else [])
        cases = [
            base / f"{arm}-{task}-{i}"
            for i in range(args.repeat)
            for task in args.tasks
            for arm in arms
        ]
        (base / "cases.json").write_text(json.dumps([case.name for case in cases]))
        with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
            list(
                pool.map(lambda case: generate(case, args.model, args.zig_skill), cases)
            )
    else:
        failed = 0
        for name in json.loads((base / "cases.json").read_text()):
            if not re.fullmatch(r"(docs|skill|both)-[a-z]+-[0-9]+", name):
                parser.error("Invalid attempt name")
            case = base / name
            metrics = json.loads((case / "metrics.json").read_text())
            result = grade(case)
            print(
                name, result, metrics["loaded"], metrics["last_turn_tokens"], flush=True
            )
            failed += result != "pass"
        if failed:
            raise SystemExit(f"{failed} failed attempts")


if __name__ == "__main__":
    main()
