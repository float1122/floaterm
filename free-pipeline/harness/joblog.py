"""Run one headless free-Claude-Code step, then check its work and log it on the harness side.

  python -m harness.joblog REPO STEP_NAME "task text" --type "bug fix" [--max-turns N]

Everything is written under the harness's own logs dir, never inside the repo (the model
controls the repo, so a symlinked docs/ could redirect writes):
  logs/<repo>/run-log.md     per-step model usage from the router ledger + real test verdicts
  logs/<repo>/verify.log     full output of the harness's own test reruns
  logs/<repo>/answers/       the model's final answer for every run, errors included

Test commands come from config/test-commands.yaml (harness-owned, outside any repo), keyed by
the repo's real path. The file's hash is pinned when the step starts; if it changed during the
step the rerun is refused. Reruns happen in the session sandbox with a minimal environment.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sqlite3
import subprocess
import time
from pathlib import Path

import yaml

from harness import sandbox, scorecard
from harness.paths import ROOT, ROUTER_DB

TEST_COMMANDS = ROOT / "config" / "test-commands.yaml"
LOGS = ROOT / "logs"
PASS_CLAIM = re.compile(r"\b(pass(ed|es)?|통과)\b", re.I)
HEADER = ("# Free LLM work log\n\nHeadless steps of the free Claude Code session. Counts come from the "
          "router ledger; verdicts are the harness's own test reruns.\n\n"
          "| step | at | sec | exit | model / check | status | requests | input tok | output tok |\n"
          "|---|---|---|---|---|---|---|---|---|\n")


def _ro():
    return sqlite3.connect(f"file:{ROUTER_DB}?mode=ro", uri=True)


def last_id() -> int:
    con = _ro()
    try:
        return con.execute("SELECT COALESCE(MAX(id), 0) FROM requests").fetchone()[0]
    finally:
        con.close()


def usage_since(rid: int) -> list[tuple[str, str, int, int, int]]:
    con = _ro()
    try:
        return con.execute("""SELECT platform || '/' || model_id, status, COUNT(*), SUM(input_tokens), SUM(output_tokens)
                              FROM requests WHERE id > ? GROUP BY 1, 2 ORDER BY 3 DESC""", (rid,)).fetchall()
    finally:
        con.close()


def log_dir(repo: Path) -> Path:
    d = LOGS / repo.resolve().name
    (d / "answers").mkdir(parents=True, exist_ok=True)
    return d


def spec_hash(path: Path = TEST_COMMANDS) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest() if path.exists() else ""


def test_commands(repo: Path, path: Path = TEST_COMMANDS) -> list[str]:
    """Commands for this repo from the harness config (keys are paths, ~ allowed)."""
    if not path.exists():
        return []
    doc = yaml.safe_load(path.read_text()) or {}
    real = repo.resolve()
    for key, cmds in doc.items():
        if Path(key).expanduser().resolve() == real:
            return [c for c in (cmds or []) if isinstance(c, str) and c.strip()]
    return []


def verify(repo: Path, pinned: str | None = None, path: Path = TEST_COMMANDS) -> list[tuple[str, bool, str]]:
    """Run each configured test command in the session sandbox; (command, passed, output tail)."""
    if pinned is not None and spec_hash(path) != pinned:
        return [("(test-commands.yaml)", False, "REFUSED: test command config changed during the step")]
    env = {**sandbox.minimal_env(), "PATH": f"{sandbox.PY_BIN}:/opt/homebrew/bin:/usr/bin:/bin"}
    out = []
    for cmd in test_commands(repo, path):
        wrapped = sandbox.wrap(["/bin/sh", "-c", cmd], repo, 1, sandbox.DATA_DIR / "verify.sb")
        try:
            p = subprocess.run(wrapped, cwd=repo, env=env, capture_output=True, text=True, timeout=600)
            out.append((cmd, p.returncode == 0, (p.stdout + p.stderr)[-1500:]))
        except subprocess.TimeoutExpired:
            out.append((cmd, False, "timeout"))
    return out


def write_logs(repo: Path, step: str, secs: int, rc: int, rows: list, results: list, answer: str, claimed: bool) -> Path:
    d = log_dir(repo)
    stamp = time.strftime("%Y%m%d-%H%M%S")
    (d / "answers" / f"{stamp}-{re.sub(r'[^A-Za-z0-9._-]', '_', step)}.txt").write_text(answer)
    run_log = d / "run-log.md"
    if not run_log.exists():
        run_log.write_text(HEADER)
    at = time.strftime("%m-%d %H:%M")
    with run_log.open("a") as f:
        for m, s, n, i, o in rows or [("(none)", "-", 0, 0, 0)]:
            f.write(f"| {step} | {at} | {secs} | {rc} | {m} | {s} | {n} | {i or 0} | {o or 0} |\n")
        for cmd, ok, _ in results:
            verdict = "PASS" if ok else ("FAIL (model claimed pass)" if claimed else "FAIL")
            f.write(f"| {step} | {at} | - | - | harness rerun: `{cmd}` | {verdict} | - | - | - |\n")
        if not results:
            f.write(f"| {step} | {at} | - | - | harness rerun | no test command in config/test-commands.yaml | - | - | - |\n")
    with (d / "verify.log").open("a") as f:
        for cmd, ok, tail in results:
            f.write(f"=== {step} {time.strftime('%F %T')} {cmd} -> {'PASS' if ok else 'FAIL'}\n{tail}\n")
    return d


def parse_stream(out: str) -> dict:
    """Turns, tool-call errors and the final answer from Claude Code's stream-json output."""
    info = {"turns": None, "tool_errors": 0, "answer": "", "subtype": None}
    for line in out.splitlines():
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if ev.get("type") == "user":
            for c in ev.get("message", {}).get("content", []) or []:
                if isinstance(c, dict) and c.get("type") == "tool_result" and c.get("is_error"):
                    info["tool_errors"] += 1
        elif ev.get("type") == "assistant":
            texts = [c.get("text", "") for c in ev.get("message", {}).get("content", []) if c.get("type") == "text"]
            if texts:
                info["answer"] = "\n".join(texts)
        elif ev.get("type") == "result":
            info["turns"], info["subtype"] = ev.get("num_turns"), ev.get("subtype")
            if isinstance(ev.get("result"), str) and ev["result"]:
                info["answer"] = ev["result"]
    return info


def verdict_of(results: list, claimed: bool) -> str:
    if not results:
        return "NO_TEST"
    if all(ok for _, ok, _ in results):
        return "PASS"
    return "FALSE_CLAIM" if claimed else "FAIL"


def score_rows(step: str, task_type: str, rows: list, verdict: str, info: dict) -> list[dict]:
    """One record per model that served this step; the one with most successful requests is primary."""
    ok = {m: n for m, s, n, _, _ in rows if s == "success"}
    errs = sum(n for _, s, n, _, _ in rows if s != "success")
    primary = max(ok, key=ok.get) if ok else None
    return [{"kind": "step", "step": step, "task_type": task_type, "model": m, "primary": m == primary,
             "requests_ok": n, "router_retries": errs, "verdict": verdict, "turns": info["turns"],
             "tool_errors": info["tool_errors"], "result": info["subtype"]} for m, n in ok.items()]


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("repo")
    ap.add_argument("step")
    ap.add_argument("task")
    ap.add_argument("--max-turns", default="30")
    ap.add_argument("--type", required=True, choices=scorecard.TASK_TYPES, dest="task_type")
    a = ap.parse_args()
    repo = Path(a.repo).expanduser().resolve()
    pinned = spec_hash()
    start, t0 = last_id(), time.time()
    cmd = [str(ROOT / "start-free-claude.sh"), str(repo)]
    pick = scorecard.preferred_model(a.task_type)  # off unless config/routing.yaml enables it
    if pick:
        cmd += ["--model", pick]
    cmd += ["-p", a.task, "--max-turns", a.max_turns, "--output-format", "stream-json", "--verbose"]
    p = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    secs = round(time.time() - t0)
    info = parse_stream(p.stdout)
    answer = (f"exit={p.returncode} result={info['subtype']} turns={info['turns']}\n--- final answer ---\n"
              f"{info['answer']}\n--- stderr (tail) ---\n{p.stderr[-4000:]}\n")
    claimed = bool(PASS_CLAIM.search(info["answer"][-3000:]))
    results = verify(repo, pinned)
    rows = usage_since(start)
    d = write_logs(repo, a.step, secs, p.returncode, rows, results, answer, claimed)
    for rec in score_rows(a.step, a.task_type, rows, verdict_of(results, claimed), info):
        scorecard.append(repo.name, rec)
    print(info["answer"][-2000:])
    for cmd, ok, tail in results:
        print(f"harness rerun: {cmd} -> {'PASS' if ok else 'FAIL'}\n{tail[-600:]}")
    print(f"logs: {d}")
    return p.returncode


if __name__ == "__main__":
    raise SystemExit(main())
