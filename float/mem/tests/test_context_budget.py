"""Context total (context_total_pct): rhythm memory fills a session only up to this share of its context window."""
import io
import os
import json

import pytest

from memcore import config
from memcore.cli import main


def owner_token(tmp_path, monkeypatch):
    import os
    f = tmp_path / "owner.token"
    f.write_text("k" * 32, encoding="utf-8")
    os.chmod(f, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(f))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "k" * 32)


def run(capsys, *argv):
    assert main(list(argv)) == 0
    return capsys.readouterr().out


# ---- config key ---------------------------------------------------------------

def test_context_total_pct_defaults_to_off_and_old_config_reads_zero(tmp_path, monkeypatch):
    p = tmp_path / "c.json"
    p.write_text(json.dumps({"recall_k": 7}), encoding="utf-8")
    monkeypatch.setenv("MEM_CONFIG", str(p))
    assert config.OWNER_DEFAULTS["context_total_pct"] == 0
    assert config.load()["context_total_pct"] == 0
    assert config.LIMITS["context_total_pct"] == (0, 95)


def test_config_context_total_pct_needs_owner_token_and_range(tmp_path, capsys, monkeypatch):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    db = str(tmp_path / "m.db")
    with pytest.raises(SystemExit):  # not a dream key: owner token only
        run(capsys, "--db", db, "config", "--context-total-pct", "40")
    owner_token(tmp_path, monkeypatch)
    for bad in ("96", "-1"):
        with pytest.raises(SystemExit):
            run(capsys, "--db", db, "config", "--context-total-pct", bad)
    assert json.loads(run(capsys, "--db", db, "config"))["context_total_pct"] == 0
    assert json.loads(run(capsys, "--db", db, "config", "--context-total-pct", "40"))["context_total_pct"] == 40
    assert json.loads(run(capsys, "--db", db, "config", "--context-total-pct", "0"))["context_total_pct"] == 0


# ---- store: every recall/topic part counts toward the limit ----------------------

from memcore import store  # noqa: E402


def _tagger(mapping):
    def complete(text):
        for k, v in mapping.items():
            if k in text:
                return v
        return '["기타"]'
    return complete


def _busy_db():
    """A big tag tree, three dream topics with long premises, and many recent rows."""
    c = store.connect(":memory:")
    t = _tagger({"메모%02d" % i: '["주제%02d"]' % i for i in range(30)})
    now = store._now_iso()
    for i in range(30):
        store.add(c, scope="appa", source="t%d" % i, text="메모%02d 별빛 내용. " % i + "가" * 300 + ".", tagger=t, ts=now)
    for kw in ("별빛", "달빛", "햇빛"):
        store.add(c, scope="appa", source="dream-topic:" + kw,
                  text="[주제: %s] 전제: " % kw + "나" * 2000 + "\n타임라인:\n" +
                       "\n".join("- %s 줄 %d " % (kw, j) + "다" * 150 for j in range(6)), ts=now)
    return c


def test_recall_tree_and_dream_topics_stay_inside_the_budget():
    c = _busy_db()
    for budget in (3000, 1200, 600, 150):
        out = store.recall(c, "appa", "", k=20, budget=budget)
        assert store.est_tokens(out) <= budget, budget
    assert store.recall(c, "appa", "", k=20, budget=0) == ""
    assert store.recall(c, "appa", "", k=20, budget=-5) == ""


def test_long_premise_line_is_cut():
    c = _busy_db()
    out = store.recall(c, "appa", "", k=20, budget=3000)
    premise = next(ln for ln in out.splitlines() if ln.startswith("[주제: "))
    assert len(premise) <= store.BLOCK_MAX_CHARS + len(" …(중략)") and "…(중략)" in premise


def test_topic_with_dream_lines_stays_inside_max_chars():
    c = _busy_db()
    for limit in (1200, 600, 300):
        out = store.topic(c, "별빛 달빛 햇빛 어떻게 됐어?", scopes=["appa"], max_chars=limit)
        assert len(out) <= limit, (limit, len(out))
    assert "[주제: " in store.topic(c, "별빛 달빛 햇빛 어떻게 됐어?", scopes=["appa"], max_chars=1200)
    assert store.topic(c, "별빛 달빛 햇빛 어떻게 됐어?", scopes=["appa"], max_chars=0) == ""


# ---- CLI: --usage turns the pane's status line into the remaining room ------------------

PROMPT = "노을빛 배포 어떻게 됐어?"


def _cli_env(tmp_path, monkeypatch, pct, rows=30):
    """A db with many long rows on one rare word, a config with context_total_pct, a usage file path."""
    cfg = tmp_path / "c.json"
    cfg.write_text(json.dumps({"context_total_pct": pct}), encoding="utf-8")
    monkeypatch.setenv("MEM_CONFIG", str(cfg))
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    now = store._now_iso()
    for i in range(rows):
        store.add(c, scope="appa", source="t%d" % i, text="노을빛 배포 기록 %d. " % i + "가" * 400 + ".", ts=now)
    c.close()
    return db, tmp_path / "usage.json"


def _usage(path, used_pct, size=1000000, session="S1"):
    path.write_text(json.dumps({"session_id": session, "context_window": {
        "context_window_size": size, "used_percentage": used_pct,
        "current_usage": {"input_tokens": 1, "cache_read_input_tokens": 0, "cache_creation_input_tokens": 0,
                          "output_tokens": 0}}}), encoding="utf-8")


def _recall(capsys, monkeypatch, db, *extra, hook=None):
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(hook or {})))
    return run(capsys, "--db", db, "recall", "--scope", "appa", *extra)


def _topic(capsys, monkeypatch, db, *extra, session="S1"):
    """Budget checks compare repeated calls: start each with no per-session state (shown ids would be skipped)."""
    import shutil
    shutil.rmtree(os.path.join(os.path.dirname(db), "topic-state"), ignore_errors=True)
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"session_id": session, "prompt": PROMPT})))
    return run(capsys, "--db", db, "topic", "--hook-json", "--scope", "appa", *extra)


def test_off_or_no_usage_file_keeps_the_fixed_limits(tmp_path, capsys, monkeypatch):
    db, usage = _cli_env(tmp_path, monkeypatch, pct=0)
    base_r = _recall(capsys, monkeypatch, db)
    base_t = _topic(capsys, monkeypatch, db)
    assert 2500 < store.est_tokens(base_r) <= 3000 and 1000 < len(base_t) <= 1200
    _usage(usage, 49.9)
    hook = {"session_id": "S1", "source": "resume"}
    assert _recall(capsys, monkeypatch, db, "--usage", str(usage), hook=hook) == base_r      # pct 0: off
    assert _topic(capsys, monkeypatch, db, "--usage", str(usage)) == base_t
    (tmp_path / "on").mkdir()
    db2, usage2 = _cli_env(tmp_path / "on", monkeypatch, pct=50)
    missing = str(usage2)  # never written
    assert _recall(capsys, monkeypatch, db2, "--usage", missing, hook=hook) == base_r
    assert _topic(capsys, monkeypatch, db2, "--usage", missing) == base_t
    usage2.write_text("{not json", encoding="utf-8")
    assert _recall(capsys, monkeypatch, db2, "--usage", str(usage2), hook=hook) == base_r
    usage2.write_text(json.dumps({"session_id": "S1"}), encoding="utf-8")   # no context_window
    assert _topic(capsys, monkeypatch, db2, "--usage", str(usage2)) == base_t


def test_half_of_the_window_caps_recall_and_topic(tmp_path, capsys, monkeypatch):
    db, usage = _cli_env(tmp_path, monkeypatch, pct=50)
    hook = {"session_id": "S1", "source": "resume"}
    _usage(usage, 49.9)                       # 1,000,000 x (50% - 49.9%) = 1,000 tokens left
    out = _recall(capsys, monkeypatch, db, "--usage", str(usage), hook=hook)
    assert out and store.est_tokens(out) <= 1000
    top = _topic(capsys, monkeypatch, db, "--usage", str(usage))
    assert top and len(top) <= 1000
    _usage(usage, 49.95)                      # 500 tokens left: topic shrinks under its 1,200-char cap
    assert 0 < len(_topic(capsys, monkeypatch, db, "--usage", str(usage))) <= 500
    _usage(usage, 50.0)                       # full: nothing for recall or topic
    assert _recall(capsys, monkeypatch, db, "--usage", str(usage), hook=hook) == ""
    assert _topic(capsys, monkeypatch, db, "--usage", str(usage)) == ""
    _usage(usage, 80.0)
    assert _recall(capsys, monkeypatch, db, "--usage", str(usage), hook=hook) == ""
    # explicit limits still win (manual runs, tests)
    assert _recall(capsys, monkeypatch, db, "--usage", str(usage), "--budget", "3000", hook=hook)
    assert _topic(capsys, monkeypatch, db, "--usage", str(usage), "--max-chars", "1200")


def test_memo_slots_are_outside_the_budget(tmp_path, capsys, monkeypatch):
    db, usage = _cli_env(tmp_path, monkeypatch, pct=50)
    _usage(usage, 90.0)
    owner_token(tmp_path, monkeypatch)
    pane = "11111111-2222-3333-4444-555555555555"
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"slot": "task", "key": "약속", "value": "배포 뒤 확인"})))
    run(capsys, "--db", db, "note", "set", "--pane", pane, "--scope", "appa")
    assert _recall(capsys, monkeypatch, db, "--usage", str(usage), hook={"session_id": "S1", "source": "resume"}) == ""
    assert "- 약속: 배포 뒤 확인" in run(capsys, "--db", db, "note", "render", "--pane", pane, "--scope", "appa")


def test_stale_usage_counts_as_empty(tmp_path, capsys, monkeypatch):
    db, usage = _cli_env(tmp_path, monkeypatch, pct=50)
    _usage(usage, 60.0)                       # over the line, but from before this session started
    base = _recall(capsys, monkeypatch, db, "--budget", "500000")  # 50% of 1,000,000, nothing used
    for hook in ({"session_id": "S2", "source": "resume"},      # another session's status line
                 {"session_id": "S1", "source": "compact"},     # context was just compacted
                 {"session_id": "S1", "source": "startup"},
                 {"session_id": "S1", "source": "clear"}):
        assert _recall(capsys, monkeypatch, db, "--usage", str(usage), hook=hook) == base, hook
    assert _topic(capsys, monkeypatch, db, "--usage", str(usage), session="S2") != ""
    assert _topic(capsys, monkeypatch, db, "--usage", str(usage), session="S1") == ""
    _usage(usage, 0.0, size=4000)             # the file's window size still applies: 50% of 4,000 = 2,000
    out = _recall(capsys, monkeypatch, db, "--usage", str(usage), hook={"session_id": "S2", "source": "startup"})
    assert out and store.est_tokens(out) <= 2000


# ---- odd usage files fall back to the fixed limits instead of failing --------------------

from memcore import budget  # noqa: E402

HOOK = {"session_id": "S1", "source": "resume"}


def test_non_finite_or_huge_numbers_mean_fixed_limits(tmp_path):
    usage = tmp_path / "usage.json"
    for size, used in (("NaN", "10"), ("Infinity", "10"), ("-Infinity", "10"),
                       ("1000000", "NaN"), ("1000000", "Infinity"), ("1" + "0" * 400, "10")):
        usage.write_text('{"session_id": "S1", "context_window": {"context_window_size": %s, '
                         '"used_percentage": %s}}' % (size, used), encoding="utf-8")
        assert budget.remaining_tokens(50, str(usage), HOOK) is None, (size, used)
    _usage(usage, 10.0)                       # a sane file still works
    assert budget.remaining_tokens(50, str(usage), HOOK) == 400000


def test_deeply_nested_or_oversized_usage_means_fixed_limits(tmp_path):
    usage = tmp_path / "usage.json"
    usage.write_text("[" * 200000 + "]" * 200000, encoding="utf-8")
    assert budget.remaining_tokens(50, str(usage), HOOK) is None
    pad = " " * budget.MAX_USAGE_BYTES
    usage.write_text('{"session_id": "S1", "context_window": {"context_window_size": 1000000, '
                     '"used_percentage": 10}}' + pad, encoding="utf-8")
    assert budget.remaining_tokens(50, str(usage), HOOK) is None


def test_odd_usage_file_keeps_recall_and_topic_on_fixed_limits(tmp_path, capsys, monkeypatch):
    db, usage = _cli_env(tmp_path, monkeypatch, pct=50)
    base_r = _recall(capsys, monkeypatch, db)
    base_t = _topic(capsys, monkeypatch, db)
    usage.write_text('{"session_id": "S1", "context_window": {"context_window_size": NaN, '
                     '"used_percentage": 10}}', encoding="utf-8")
    assert _recall(capsys, monkeypatch, db, "--usage", str(usage), hook=HOOK) == base_r
    usage.write_text("[" * 200000 + "]" * 200000, encoding="utf-8")
    assert _topic(capsys, monkeypatch, db, "--usage", str(usage)) == base_t
