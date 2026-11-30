"""Controller mailbox relay + wait-mail watcher."""
from __future__ import annotations

import json
import os
import subprocess
import sys

import pytest

from harness import relay
from harness.paths import ROOT


@pytest.fixture
def env(tmp_path, monkeypatch):
    monkeypatch.setattr(relay, "SEEN", tmp_path / "seen.json")
    monkeypatch.setattr(relay, "SESSION_REPOS", tmp_path / "repos.txt")
    monkeypatch.setattr(relay, "LOG", tmp_path / "relay.log")
    repo = tmp_path / "repo"
    repo.mkdir()
    relay.ensure_mailbox(repo)
    return repo, tmp_path / "alerts.jsonl"


def add(repo, text):
    with open(repo / "docs/agent-bridge/to-controller.md", "a") as f:
        f.write(text)


def test_new_entry_alerts_once_and_edit_of_old_entry_does_not(env):
    repo, alerts = env
    assert relay.scan_once([repo], alerts) == []  # first scan: template only
    add(repo, "\n## [F-001] 질문\nstatus: open\nweb 테스트 명령이 뭐야?\n")
    [a] = relay.scan_once([repo], alerts)
    assert a["source"] == "free-llm" and a["role"] == "무료하네스" and a["key"].endswith(":F-001")
    assert "repo F-001" in a["text"] and "web 테스트 명령" in a["text"]
    p = repo / "docs/agent-bridge/to-controller.md"
    p.write_text(p.read_text().replace("status: open", "status: done"))  # edit old entry
    assert relay.scan_once([repo], alerts) == []
    assert len(alerts.read_text().splitlines()) == 1


def test_symlinked_mailbox_is_refused(env, tmp_path):
    repo, alerts = env
    outside = tmp_path / "outside.md"
    outside.write_text("## [F-009] leak\nstatus: open\nsecret\n")
    p = repo / "docs/agent-bridge/to-controller.md"
    p.unlink()
    p.symlink_to(outside)
    relay.scan_once([repo], alerts)
    assert not alerts.exists() or "F-009" not in alerts.read_text()
    with pytest.raises(relay.Refused):
        relay.read_capped(repo)
    (repo / "docs/agent-bridge/from-controller.md").unlink()
    (repo / "docs/agent-bridge/from-controller.md").symlink_to(outside)
    with pytest.raises((relay.Refused, OSError)):
        relay.reply(repo, "new", "x")
    assert "## [C-" not in outside.read_text()


def test_symlinked_docs_dir_is_refused(tmp_path):
    repo = tmp_path / "r2"
    repo.mkdir()
    (tmp_path / "elsewhere").mkdir()
    (repo / "docs").symlink_to(tmp_path / "elsewhere")
    with pytest.raises(relay.Refused):
        relay.read_capped(repo)


def test_oversized_entry_is_truncated(env):
    repo, alerts = env
    relay.scan_once([repo], alerts)
    add(repo, "\n## [F-002] 큰 보고\nstatus: done\n" + "가" * (relay.MAX_ENTRY * 3) + "\n")
    [(eid, body, trunc)] = [e for e in relay.entries(relay.read_capped(repo)) if e[0] == "F-002"]
    assert trunc and len(body) == relay.MAX_ENTRY
    [a] = relay.scan_once([repo], alerts)
    assert a["text"].endswith("(잘림)") and len(a["text"]) < 260


def test_reply_and_wait_mail_round_trip(env, tmp_path):
    repo, _ = env
    home = tmp_path / "home"
    home.mkdir()
    run = lambda *a: subprocess.run([sys.executable, str(ROOT / "session" / "wait-mail.py"), *a], cwd=repo,
                                    env={"HOME": str(home), "PATH": os.environ["PATH"]}, capture_output=True, text=True)
    assert run("1").stdout.strip() == "timeout"
    cid = relay.reply(repo, "new", "calc에 mul 추가")
    assert cid == "C-001"
    out = run("5").stdout
    assert "## [C-001] new job" in out and "calc에 mul 추가" in out
    assert run("1").stdout.strip() == "timeout"  # already seen
    assert relay.reply(repo, "F-001", "답") == "C-002"


def test_dir_swapped_for_symlink_is_refused_on_read_and_write(env, tmp_path):
    repo, alerts = env
    outside = tmp_path / "evil"
    outside.mkdir()
    (outside / "to-controller.md").write_text("## [F-777] x\nstatus: open\nleak\n")
    (outside / "from-controller.md").write_text("")
    bridge = repo / "docs" / "agent-bridge"
    bridge.rename(tmp_path / "moved")
    bridge.symlink_to(outside)  # the model swaps the dir after the mailbox was created
    with pytest.raises(relay.Refused):
        relay.read_capped(repo)
    with pytest.raises(relay.Refused):
        relay.reply(repo, "new", "x")
    with pytest.raises(relay.Refused):
        relay.ensure_mailbox(repo)
    assert (outside / "from-controller.md").read_text() == ""
    relay.scan_once([repo], alerts)
    assert not alerts.exists() or "F-777" not in alerts.read_text()
    # docs/ itself swapped
    bridge.unlink()
    (repo / "docs").rename(tmp_path / "docs-moved")
    (repo / "docs").symlink_to(tmp_path / "docs-moved")
    with pytest.raises(relay.Refused):
        relay.read_capped(repo)


def test_hard_linked_mailbox_is_refused(env, tmp_path):
    repo, _ = env
    secret = tmp_path / "secret.md"
    secret.write_text("## [F-500] s\nstatus: open\nsecret\n")
    p = repo / "docs/agent-bridge/to-controller.md"
    p.unlink()
    os.link(secret, p)
    with pytest.raises(relay.Refused):
        relay.read_capped(repo)


def test_fifo_mailbox_does_not_hang_the_relay(env):
    import threading
    repo, alerts = env
    p = repo / "docs/agent-bridge/to-controller.md"
    p.unlink()
    os.mkfifo(p)
    with pytest.raises(relay.Refused):
        relay.read_capped(repo)
    done = []
    t = threading.Thread(target=lambda: done.append(relay.scan_once([repo], alerts)), daemon=True)
    t.start()
    t.join(5)
    assert done == [[]], "relay hung or alerted on a FIFO"
    q = repo / "docs/agent-bridge/from-controller.md"
    q.unlink()
    os.mkfifo(q)
    with pytest.raises(relay.Refused):
        relay.reply(repo, "new", "x")
