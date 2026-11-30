"""Scorecard: which free model can be trusted with which kind of job.

Raw data: logs/<repo>/scorecard.jsonl (harness-side; the model never writes it). One line per
(step, model) with the harness-verified verdict, plus review lines from the controller.

  python -m harness.scorecard [--repo NAME] [--json]      print per model x task type
  python -m harness.scorecard review REPO STEP "why"       record that the controller sent a step back

"ok to hand off" for a task type = 3+ verified passes, zero false claims, and no step sent back
by review counted as a pass.
"""
from __future__ import annotations

import json
import statistics
import sys
import time
from collections import defaultdict
from pathlib import Path

import yaml

from harness.paths import ROOT

LOGS = ROOT / "logs"
ROUTING = ROOT / "config" / "routing.yaml"
TASK_TYPES = ("new feature", "bug fix", "test writing", "refactor", "data processing", "UI/CSS",
              "docs", "3D/asset script", "server/API")
VERDICTS = ("PASS", "FAIL", "FALSE_CLAIM", "NO_TEST")
HANDOFF_MIN_PASSES = 3


def path_for(repo_name: str) -> Path:
    d = LOGS / repo_name
    d.mkdir(parents=True, exist_ok=True)
    return d / "scorecard.jsonl"


def append(repo_name: str, record: dict) -> None:
    if record.get("kind", "step") == "step":
        if record.get("task_type") not in TASK_TYPES:
            raise ValueError(f"unknown task type: {record.get('task_type')}")
        if record.get("verdict") not in VERDICTS:
            raise ValueError(f"unknown verdict: {record.get('verdict')}")
    with path_for(repo_name).open("a") as f:
        f.write(json.dumps({"ts": time.strftime("%Y-%m-%dT%H:%M:%S"), **record}, ensure_ascii=False) + "\n")


def review(repo_name: str, step: str, why: str) -> None:
    append(repo_name, {"kind": "review", "step": step, "sent_back": True, "why": why})


def load(repo: str | None = None) -> list[dict]:
    files = [path_for(repo)] if repo else sorted(LOGS.glob("*/scorecard.jsonl"))
    rows = []
    for f in files:
        if f.exists():
            rows += [dict(json.loads(l), repo=f.parent.name) for l in f.read_text().splitlines() if l.strip()]
    return rows


def summarize(rows: list[dict]) -> dict[tuple[str, str], dict]:
    sent_back = {(r["repo"], r["step"]): r["why"] for r in rows if r.get("kind") == "review"}
    cells: dict[tuple[str, str], dict] = defaultdict(lambda: {"steps": 0, "pass": 0, "fail": 0, "false": 0,
                                                              "no_test": 0, "sent_back": 0, "turns": []})
    for r in rows:
        if r.get("kind", "step") != "step" or not r.get("primary", True):
            continue
        c = cells[(r["model"], r["task_type"])]
        c["steps"] += 1
        back = (r["repo"], r["step"]) in sent_back
        c["sent_back"] += back
        v = r["verdict"]
        if v == "PASS" and not back:
            c["pass"] += 1
        elif v == "FALSE_CLAIM":
            c["false"] += 1
        elif v == "NO_TEST":
            c["no_test"] += 1
        else:
            c["fail"] += 1
        if isinstance(r.get("turns"), int):
            c["turns"].append(r["turns"])
    out = {}
    for k, c in cells.items():
        tested = c["steps"] - c["no_test"]
        out[k] = {**{x: c[x] for x in ("steps", "pass", "fail", "false", "no_test", "sent_back")},
                  "success_rate": round(c["pass"] / tested, 2) if tested else None,
                  "false_share": round(c["false"] / tested, 2) if tested else None,
                  "median_turns": statistics.median(c["turns"]) if c["turns"] else None,
                  "ok_to_hand_off": c["pass"] >= HANDOFF_MIN_PASSES and c["false"] == 0}
    return out


def render(summary: dict) -> str:
    lines = [f"{'model':<44} {'task type':<16} {'steps':>5} {'pass':>4} {'fail':>4} {'false':>5} "
             f"{'back':>4} {'success':>7} {'false%':>6} {'med.turns':>9}  hand off"]
    for (m, t), c in sorted(summary.items(), key=lambda x: (x[0][1], -x[1]["pass"], x[0][0])):
        sr = "-" if c["success_rate"] is None else f"{c['success_rate']:.0%}"
        fs = "-" if c["false_share"] is None else f"{c['false_share']:.0%}"
        mt = "-" if c["median_turns"] is None else str(c["median_turns"])
        lines.append(f"{m:<44} {t:<16} {c['steps']:>5} {c['pass']:>4} {c['fail']:>4} {c['false']:>5} "
                     f"{c['sent_back']:>4} {sr:>7} {fs:>6} {mt:>9}  {'OK' if c['ok_to_hand_off'] else '-'}")
    lines.append(f"\nhand off = {HANDOFF_MIN_PASSES}+ verified passes (not sent back by review) and 0 false claims; "
                 "NO_TEST steps do not count")
    return "\n".join(lines)


def preferred_model(task_type: str, routing_path: Path = ROUTING) -> str | None:
    """Routing hook: best hand-off model for a task type, only when enabled in config/routing.yaml."""
    cfg = yaml.safe_load(routing_path.read_text()) if routing_path.exists() else {}
    if not (cfg or {}).get("prefer_scorecard_model_by_task_type"):
        return None
    best = [(c["success_rate"] or 0, c["pass"], m) for (m, t), c in summarize(load()).items()
            if t == task_type and c["ok_to_hand_off"]]
    return max(best)[2].split("/", 1)[1] if best else None


def main(argv: list[str]) -> int:
    if argv[:1] == ["review"] and len(argv) == 4:
        review(Path(argv[1]).expanduser().resolve().name, argv[2], argv[3])
        print("recorded")
        return 0
    repo = argv[argv.index("--repo") + 1] if "--repo" in argv else None
    s = summarize(load(repo))
    if "--json" in argv:
        print(json.dumps({f"{m} | {t}": v for (m, t), v in s.items()}, indent=1, ensure_ascii=False))
    else:
        print(render(s) if s else "no scorecard data yet")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
