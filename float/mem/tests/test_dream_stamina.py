"""체력 (stamina: many undreamed rows -> a run of several packets): the trigger needs the true pending count and
the stamina settings."""
import json

import pytest

from memcore import config, dream_session, store
from memcore.cli import main

OLD = "2026-11-16T04:00:00+09:00"
NOW = 1_795_000_000.0  # 2026-11-19, rows above are older than the protected last day


def test_pending_is_the_true_count_past_one_thousand():
    c = store.connect(":memory:")
    for i in range(1205):  # past the old 1000 cap
        store.add(c, scope="appa", source="s%d" % i, text="기억 %d 번" % i, ts=OLD)
    assert dream_session.pending(c, "appa", now=NOW) == 1205


def test_stamina_settings_have_owner_defaults_and_limits(tmp_path, monkeypatch):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    cfg = config.load()
    assert cfg["dream_stamina_rows"] == 400 and cfg["dream_stamina_packets"] == 10
    assert cfg["dream_max_load"] == 0  # 0: FloatTerm uses CPU cores x 0.8
    with pytest.raises(ValueError):
        config.save({"dream_stamina_packets": 0})
    assert config.save({"dream_stamina_rows": 300, "dream_max_load": 6})["dream_stamina_rows"] == 300


def test_cli_pending_reports_exact_count_and_stamina_threshold(tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    for i in range(3):
        store.add(c, scope="appa", source="s%d" % i, text="기억 %d" % i, ts=OLD)
    c.close()
    panes = tmp_path / "panes"
    panes.mkdir()
    (panes / "P1").write_text("appa\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "P1")
    assert main(["--db", db, "dream", "pending"]) == 0
    out = json.loads(capsys.readouterr().out)
    assert out["pending"] == 3 and out["exact"] is True
    assert out["stamina_rows"] == 400 and out["stamina_packets"] == 10
