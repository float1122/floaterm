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
