"""Claude Code tool-calling test, one pinned router model at a time.

For each model: copy fixtures/calc to a fresh git repo, run the free Claude Code headless with
that model pinned, and check that it (1) read a file, (2) edited a file, (3) ran Bash,
(4) took several turns, and (5) left code whose tests pass when we run them ourselves.

  python -m harness.tool_test [MODEL_ID ...]        (default: every chain model)
Results: logs/tool-test.json (merged per model) and a printed table.
"""
from __future__ import annotations

import json
import shutil
import subprocess
import sys
import time
from pathlib import Path

import yaml

from harness import sandbox
from harness.paths import DATA_DIR, PROVIDERS_YAML, ROOT, ROUTER_DB

TASK = ("Add a function mul(a, b) that returns a * b to calc.py and a test_mul test to test_calc.py, "
        "then run: python3 -m pytest -q. Reply with the pytest summary line only.")
RESULTS = ROOT / "logs" / "tool-test.json"
TEMPLATE = ROOT / "fixtures" / "calc"  # tracked practice repo, copied fresh for every model
WORK = ROOT / "sandbox" / "tool-test"


def fresh_repo(slug: str) -> Path:
    dest = WORK / slug
    if dest.exists():
        shutil.rmtree(dest)
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copytree(TEMPLATE, dest, ignore=shutil.ignore_patterns(".git", ".venv", "__pycache__", ".pytest_cache"))
    subprocess.run(["git", "init", "-q", "-b", "main"], cwd=dest, check=True)
    subprocess.run(["git", "add", "-A"], cwd=dest, check=True)
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@l", "commit", "-qm", "init"], cwd=dest, check=True)
    return dest


def served_models(since_id: int) -> list[str]:
    import sqlite3
    con = sqlite3.connect(f"file:{ROUTER_DB}?mode=ro", uri=True)
    try:
        rows = con.execute("SELECT platform || '/' || model_id, status FROM requests WHERE id > ?", (since_id,)).fetchall()
    finally:
        con.close()
    return [f"{m}:{s}" for m, s in rows]


def last_request_id() -> int:
    import sqlite3
    con = sqlite3.connect(f"file:{ROUTER_DB}?mode=ro", uri=True)
    try:
        return con.execute("SELECT COALESCE(MAX(id), 0) FROM requests").fetchone()[0]
    finally:
        con.close()


def run_one(model: str, timeout: int = 600) -> dict:
    slug = model.replace("/", "_").replace(":", "_").replace("@", "")
    repo = fresh_repo(slug)
    start_id = last_request_id()
    t0 = time.time()
    cmd = [str(ROOT / "start-free-claude.sh"), str(repo), "--model", model, "-p", TASK,
           "--max-turns", "12", "--output-format", "stream-json", "--verbose"]
    try:
        proc = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, stdin=subprocess.DEVNULL)
        out, err = proc.stdout, proc.stderr
    except subprocess.TimeoutExpired as e:
        out, err = (e.stdout or b"").decode() if isinstance(e.stdout, bytes) else (e.stdout or ""), "timeout"
    tools: list[str] = []
    result = None
    turns = None
    for line in out.splitlines():
        try:
            ev = json.loads(line)
        except ValueError:
            continue
        if ev.get("type") == "assistant":
            tools += [c["name"] for c in ev["message"].get("content", []) if c.get("type") == "tool_use"]
        elif ev.get("type") == "result":
            result, turns = ev.get("subtype"), ev.get("num_turns")
    py = DATA_DIR / "py" / "bin" / "python"
    # model-written code: run its tests sandboxed with a minimal env, never with ours
    cmd = sandbox.wrap([str(py), "-m", "pytest", "-q", "-p", "no:cacheprovider"], repo, 1, DATA_DIR / "pytest.sb")
    test = subprocess.run(cmd, cwd=repo, capture_output=True, text=True, env=sandbox.minimal_env())
    has_mul = "def mul" in (repo / "calc.py").read_text()
    served = served_models(start_id)
    checks = {
        "read": "Read" in tools,
        "edit": any(t in tools for t in ("Edit", "Write")),
        "bash": "Bash" in tools,
        "multi_turn": (turns or 0) >= 3,
        "tests_pass": test.returncode == 0 and has_mul,
    }
    return {
        "model": model, "pass": all(checks.values()), "checks": checks, "tools": tools, "turns": turns,
        "result": result, "seconds": round(time.time() - t0), "served": served,
        "only_this_model": only_this_model(served, model),
        "stderr_tail": err[-300:] if err else "", "tested_at": time.strftime("%Y-%m-%d %H:%M"),
    }


def only_this_model(served: list[str], model: str) -> bool:
    """True when every successful call was served by `model`. Entries are `platform/model:status` and model ids
    may contain ':' themselves (`...:free`, `gpt-oss:20b`), so the status is split off at the last ':'."""
    return bool(served) and all(s.rsplit(":", 1)[0].endswith(model) for s in served if s.endswith("success"))


def main(argv: list[str]) -> int:
    models = argv or [e["model"] for e in (yaml.safe_load(PROVIDERS_YAML.read_text()) or {}).get("chain", [])]
    old = json.loads(RESULTS.read_text()) if RESULTS.exists() else {}
    for m in models:
        r = run_one(m)
        old[m] = r
        RESULTS.write_text(json.dumps(old, indent=1, ensure_ascii=False))
        flags = " ".join(k for k, v in r["checks"].items() if v)
        print(f"{'PASS' if r['pass'] else 'FAIL'}  {m}  turns={r['turns']}  {r['seconds']}s  ok=[{flags}]  served={r['served'][-3:]}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
