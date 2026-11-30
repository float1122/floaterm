"""Scorecard: verdict attribution, hand-off rule, review send-backs, routing hook (off by default)."""
from __future__ import annotations

import json

import pytest

from harness import joblog, scorecard


def step(model, task, verdict, step_id, turns=5, primary=True, repo="r"):
    return {"kind": "step", "repo": repo, "step": step_id, "task_type": task, "model": model,
            "primary": primary, "verdict": verdict, "turns": turns}


def test_hand_off_needs_three_verified_passes_and_no_false_claim():
    rows = [step("a/m1", "bug fix", "PASS", f"s{i}", turns=t) for i, t in enumerate((3, 5, 9))]
    rows += [step("a/m2", "bug fix", "PASS", f"t{i}") for i in range(3)] + [step("a/m2", "bug fix", "FALSE_CLAIM", "t9")]
    s = scorecard.summarize(rows)
    assert s[("a/m1", "bug fix")]["ok_to_hand_off"] is True
    assert s[("a/m1", "bug fix")]["median_turns"] == 5 and s[("a/m1", "bug fix")]["success_rate"] == 1.0
    m2 = s[("a/m2", "bug fix")]
    assert m2["ok_to_hand_off"] is False and m2["false_share"] == 0.25


def test_review_send_back_and_no_test_do_not_count_as_passes():
    rows = [step("a/m", "docs", "PASS", f"s{i}") for i in range(3)]
    rows.append({"kind": "review", "repo": "r", "step": "s0", "sent_back": True, "why": "wrong"})
    rows.append(step("a/m", "docs", "NO_TEST", "s9"))
    rows.append(step("a/helper", "docs", "PASS", "s1", primary=False))  # assist rows are not scored
    c = scorecard.summarize(rows)[("a/m", "docs")]
    assert c["pass"] == 2 and c["sent_back"] == 1 and c["no_test"] == 1 and c["ok_to_hand_off"] is False
    assert ("a/helper", "docs") not in scorecard.summarize(rows)


def test_verdicts_and_primary_attribution():
    assert joblog.verdict_of([], True) == "NO_TEST"
    assert joblog.verdict_of([("t", True, "")], False) == "PASS"
    assert joblog.verdict_of([("t", True, ""), ("u", False, "")], True) == "FALSE_CLAIM"
    assert joblog.verdict_of([("u", False, "")], False) == "FAIL"
    rows = [("g/a", "success", 5, 1, 1), ("k/b", "success", 2, 1, 1), ("k/c", "error", 3, 1, 0)]
    recs = joblog.score_rows("s", "bug fix", rows, "PASS", {"turns": 7, "tool_errors": 1, "subtype": "success"})
    assert [(r["model"], r["primary"]) for r in recs] == [("g/a", True), ("k/b", False)]
    assert recs[0]["router_retries"] == 3 and recs[0]["turns"] == 7 and recs[0]["tool_errors"] == 1


def test_parse_stream_counts_tool_errors_and_keeps_final_answer():
    lines = [
        {"type": "assistant", "message": {"content": [{"type": "tool_use", "name": "Bash"}]}},
        {"type": "user", "message": {"content": [{"type": "tool_result", "is_error": True, "content": "denied"}]}},
        {"type": "assistant", "message": {"content": [{"type": "text", "text": "# pass 3"}]}},
        {"type": "result", "subtype": "error_max_turns", "num_turns": 12},
    ]
    info = joblog.parse_stream("\n".join(json.dumps(x) for x in lines) + "\nnot json\n")
    assert info == {"turns": 12, "tool_errors": 1, "answer": "# pass 3", "subtype": "error_max_turns"}


def test_raw_data_is_harness_side_and_validated(tmp_path, monkeypatch):
    monkeypatch.setattr(scorecard, "LOGS", tmp_path)
    scorecard.append("repo1", {"kind": "step", "step": "s", "task_type": "UI/CSS", "model": "a/b",
                               "primary": True, "verdict": "PASS"})
    assert (tmp_path / "repo1" / "scorecard.jsonl").exists()
    with pytest.raises(ValueError, match="poetry"):
        scorecard.append("repo1", {"kind": "step", "step": "s", "task_type": "poetry", "model": "a/b", "verdict": "PASS"})


def test_routing_hook_is_off_by_default_and_picks_best_when_on(tmp_path, monkeypatch):
    assert scorecard.preferred_model("bug fix") is None  # shipped config: off
    monkeypatch.setattr(scorecard, "LOGS", tmp_path)
    for i in range(3):
        scorecard.append("r", {"kind": "step", "step": f"s{i}", "task_type": "bug fix", "model": "kilo/x:free",
                               "primary": True, "verdict": "PASS"})
    on = tmp_path / "routing.yaml"
    on.write_text("prefer_scorecard_model_by_task_type: true\n")
    assert scorecard.preferred_model("bug fix", on) == "x:free"
    assert scorecard.preferred_model("docs", on) is None
