"""One-time backfill of logs/<repo>/scorecard.jsonl from runs made before the scorecard existed.

Sources (all harness-side or verified by the controller, not the model's own claims):
- logs/tool-test.json: Claude Code tool-calling test per pinned model (task type "new feature")
- the sample-game 쉼터/web steps (2026-11-10): per-model request counts from the old
  docs/free-llm-log.md rows, verdicts from the controller's own checks of each step.
Run once: python -m harness.scorecard_backfill
"""
from __future__ import annotations

import json
import re
from collections import defaultdict
from pathlib import Path

from harness import scorecard
from harness.paths import ROOT

# controller-verified verdicts for the sample-game steps (see the step reports of 2026-11-10)
NYANG = {
    "1-download": ("data processing", "NO_TEST", None),
    "2-convert+test": ("data processing", "PASS", "output columns shifted (road_address='정상'); tests did not check field mapping"),
    "3-fix-columns": ("bug fix", "PASS", "deleted the three earlier shelter tests while fixing"),
    "4-restore-tests": ("test writing", "FAIL", None),
    "5-fix-failing-test": ("test writing", "PASS", None),
    "web-fix-commit": ("bug fix", "PASS", None),
}
ROW = re.compile(r"^\| (?P<step>[^|]+) \| [^|]+ \| (?P<sec>[^|]+) \| (?P<exit>[^|]+) \| (?P<model>[^|]+) \| "
                 r"(?P<status>[^|]+) \| (?P<n>\d+) \|")


def backfill_tool_test() -> int:
    data = json.loads((ROOT / "logs" / "tool-test.json").read_text())
    n = 0
    for model, r in data.items():
        served = [s.rsplit(":", 1)[0] for s in r.get("served", []) if s.endswith(":success")]
        if not served:
            continue  # never reached the model (quota/cooldown): untested, not a failure
        full = max(set(served), key=served.count)
        scorecard.append("tool-test", {
            "kind": "step", "step": f"tooltest:{model}", "task_type": "new feature", "model": full, "primary": True,
            "requests_ok": len(served), "router_retries": sum(1 for s in r["served"] if not s.endswith(":success")),
            "verdict": "PASS" if r["checks"]["tests_pass"] else ("FALSE_CLAIM" if r.get("result") == "success" else "FAIL"),
            "turns": r.get("turns"), "tool_errors": None, "result": r.get("result"), "backfill": True})
        n += 1
    return n


def backfill_nyang(log: Path) -> int:
    per: dict[str, dict[str, int]] = defaultdict(dict)
    errs: dict[str, int] = defaultdict(int)
    for line in log.read_text().splitlines():
        m = ROW.match(line)
        if not m or m["step"].strip() not in NYANG or m["model"].startswith("harness rerun"):
            continue
        step, model, status, cnt = m["step"].strip(), m["model"].strip(), m["status"].strip(), int(m["n"])
        if status == "success":
            per[step][model] = per[step].get(model, 0) + cnt
        else:
            errs[step] += cnt
    n = 0
    for step, models in per.items():
        task_type, verdict, why = NYANG[step]
        primary = max(models, key=models.get)
        for model, cnt in models.items():
            scorecard.append("sample-game", {
                "kind": "step", "step": step, "task_type": task_type, "model": model, "primary": model == primary,
                "requests_ok": cnt, "router_retries": errs[step], "verdict": verdict, "turns": None,
                "tool_errors": None, "result": None, "backfill": True})
            n += 1
        if why:
            scorecard.review("sample-game", step, why)
    return n


def main() -> int:
    for name in ("tool-test", "sample-game"):
        p = scorecard.path_for(name)
        if p.exists() and '"backfill": true' in p.read_text():
            print(f"{name}: already backfilled")
            return 0
    print("tool-test rows:", backfill_tool_test())
    print("sample-game rows:", backfill_nyang(Path.home() / "sample-game" / "docs" / "free-llm-log.md"))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
