"""Context total (context_total_pct): rhythm memory fills a session only up to this share of its context window."""
import io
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
