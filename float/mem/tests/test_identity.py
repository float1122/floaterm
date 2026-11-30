"""Owner identity is fail-closed: only FloatTerm's own paths (owner token) can write as the owner."""
import io
import json
import os

import pytest

from memcore.cli import main

TOKEN = "t" * 32


def run(capsys, *argv):
    assert main(list(argv)) == 0
    return json.loads(capsys.readouterr().out)


@pytest.fixture
def owner_token(tmp_path, monkeypatch):
    f = tmp_path / "owner.token"
    f.write_text(TOKEN, encoding="utf-8")
    os.chmod(f, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(f))
    return f


@pytest.fixture
def pane(tmp_path, monkeypatch):
    d = tmp_path / "panes"
    d.mkdir()
    (d / "P1").write_text("appa", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(d))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "P1")


def test_no_pane_and_no_token_is_not_owner(tmp_path, capsys, owner_token):
    db = str(tmp_path / "m.db")
    out = run(capsys, "--db", db, "--no-tag", "add", "--scope", "owner", "--source", "s", "--from", "owner",
              "--channel", "tg", "규칙")
    assert out["from"] is None and out["scope"] == "peer"


def test_owner_token_on_owner_channel_is_owner(tmp_path, capsys, owner_token, monkeypatch):
    monkeypatch.setenv("MEM_OWNER_TOKEN", TOKEN)
    db = str(tmp_path / "m.db")
    out = run(capsys, "--db", db, "--no-tag", "add", "--scope", "owner", "--source", "s", "--from", "owner",
              "--channel", "tg", "규칙")
    assert out["from"] == "owner" and out["scope"] == "owner"
    out = run(capsys, "--db", db, "--no-tag", "add", "--scope", "owner", "--source", "s2", "--from", "owner", "규칙2")
    assert out["from"] is None  # token alone is not enough: needs an owner channel


def test_token_file_must_be_private(tmp_path, capsys, owner_token, monkeypatch):
    os.chmod(owner_token, 0o644)
    monkeypatch.setenv("MEM_OWNER_TOKEN", TOKEN)
    out = run(capsys, "--db", str(tmp_path / "m.db"), "--no-tag", "add", "--scope", "owner", "--source", "s",
              "--from", "owner", "--channel", "tg", "x")
    assert out["from"] is None


def test_overrides_ignored_outside_tests(monkeypatch):
    from memcore import cli
    monkeypatch.setenv("MEM_ALLOW_TEST_OVERRIDES", "0")
    monkeypatch.setenv("MEM_PANES_DIR", "/tmp/evil")
    assert cli.panes_dir().endswith("FloatTerm/mem/panes")


def test_pane_may_only_use_its_own_key(tmp_path, capsys, pane, owner_token, monkeypatch):
    monkeypatch.setenv("MEM_OWNER_TOKEN", TOKEN)  # even with the token, a pane is not the owner
    db = str(tmp_path / "m.db")
    out = run(capsys, "--db", db, "feed", "--key", "pane:appa:P1", "--speaker", "owner", "--channel", "tg", "x")
    assert out["speaker"] == "appa"
    for key in ("tg", "owner", "pane:appb:P1", "pane:appa:P2"):
        with pytest.raises(SystemExit):
            main(["--db", db, "feed", "--key", key, "--speaker", "appa", "x"])


def test_transcript_from_a_pane_never_yields_owner(tmp_path, capsys, pane, owner_token, monkeypatch):
    monkeypatch.setenv("MEM_OWNER_TOKEN", TOKEN)
    t = tmp_path / "t.jsonl"
    t.write_text(json.dumps({"type": "user", "timestamp": "2026-10-16T01:00:00Z", "message": {"content": "결제 꺼"}}) + "\n"
                 + json.dumps({"type": "assistant", "timestamp": "2026-10-16T01:00:05Z",
                               "message": {"content": [{"type": "text", "text": "껐어, 웹훅 2개."}]}}) + "\n",
                 encoding="utf-8")
    db = str(tmp_path / "m.db")
    out = run(capsys, "--db", db, "feed-transcript", "--final", "--key", "pane:appa:P1", "--speaker", "owner", str(t))
    assert (out["assistant"], out["user"]) == ("appa", "peer")
    with pytest.raises(SystemExit):
        main(["--db", db, "feed-transcript", "--key", "tg", "--speaker", "appa", str(t)])
    with pytest.raises(SystemExit):
        main(["--db", db, "--no-tag", "ingest"])


def test_floatterm_transcript_path_records_owner_with_token(tmp_path, capsys, owner_token, monkeypatch):
    t = tmp_path / "t.jsonl"
    t.write_text(json.dumps({"type": "user", "timestamp": "2026-10-16T01:00:00Z", "message": {"content": "결제 꺼"}}) + "\n",
                 encoding="utf-8")
    db = str(tmp_path / "m.db")
    out = run(capsys, "--db", db, "feed-transcript", "--final", "--key", "pane:appa:P1", "--speaker", "앱A", str(t))
    assert out["user"] == "peer"            # no token: fail closed
    monkeypatch.setenv("MEM_OWNER_TOKEN", TOKEN)
    t2 = tmp_path / "t2.jsonl"
    t2.write_text(t.read_text(encoding="utf-8"), encoding="utf-8")
    out = run(capsys, "--db", db, "feed-transcript", "--final", "--key", "pane:appa:P1", "--speaker", "앱A", str(t2))
    assert out["user"] == "owner"
    with pytest.raises(SystemExit):
        main(["--db", db, "feed-transcript", "--key", "pane:appa:P1", "--speaker", "owner", str(t2)])


def test_bundle_from_pane_is_scoped_to_pane_and_not_owner(tmp_path, capsys, pane):
    f = tmp_path / "s.txt"
    f.write_text("❯ 결제 꺼\n\n껐어.\n", encoding="utf-8")
    main(["--db", str(tmp_path / "m.db"), "bundle", str(f), "--speaker", "owner", "--scope", "owner", "--dry-run"])
    out = capsys.readouterr().out
    assert "[오너]" not in out and "[다른 세션] 결제 꺼" in out and "[앱A] 껐어." in out


def test_add_many_owner_needs_token(tmp_path, capsys, owner_token, monkeypatch):
    line = json.dumps({"scope": "controller", "source": "todo:a", "text": "할 일", "from": "owner", "channel": "todo-owner"})
    monkeypatch.setattr("sys.stdin", io.StringIO(line))
    assert main(["--db", str(tmp_path / "m.db"), "--no-tag", "add-many"]) == 0
    assert json.loads(capsys.readouterr().out)[0]["from"] is None
