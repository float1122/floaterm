"""Regression tests for cloud audit 1212 (no network, no sandbox needed)."""
from __future__ import annotations

import subprocess
import sys

import pytest

from harness import relay, tool_test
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


def _big_to_controller(repo):
    p = repo / "docs/agent-bridge/to-controller.md"
    with p.open("a") as f:
        for i in range(1, 151):
            f.write(f"\n## [F-{i:03d}] report\nstatus: done\n" + ("test output line\n" * 250))
    assert p.stat().st_size > relay.MAX_FILE
    return p


def test_entries_appended_past_the_read_cap_still_alert(env):
    repo, alerts = env
    p = _big_to_controller(repo)
    relay.scan_once([repo], alerts)
    with p.open("a") as f:
        f.write("\n## [F-151] BLOCKED: need a decision\nstatus: blocked\nplease answer\n")
    got = relay.scan_once([repo], alerts)
    assert [a["key"].rsplit(":", 1)[-1] for a in got] == ["F-151"]


def test_reply_id_is_unique_past_the_read_cap(env):
    repo, _ = env
    p = repo / "docs/agent-bridge/from-controller.md"
    with p.open("a") as f:
        for i in range(1, 151):
            f.write(f"\n## [C-{i:03d}] new job\nstatus: open\n" + ("context line\n" * 300))
    assert p.stat().st_size > relay.MAX_FILE
    assert relay.reply(repo, "new", "next job") == "C-151"


def test_wait_mail_uses_flh_repo_from_a_subdirectory(tmp_path):
    repo = tmp_path / "repo"
    (repo / "docs/agent-bridge").mkdir(parents=True)
    (repo / "src").mkdir()
    (tmp_path / "home").mkdir()
    (repo / "docs/agent-bridge/from-controller.md").write_text("# hdr\n\n## [C-001] new job\nstatus: open\ndo X\n")
    out = subprocess.run([sys.executable, "-I", str(ROOT / "session" / "wait-mail.py"), "1"], cwd=repo / "src",
                         env={"HOME": str(tmp_path / "home"), "FLH_REPO": str(repo), "PATH": "/usr/bin:/bin"},
                         capture_output=True, text=True, timeout=30)
    assert "C-001" in out.stdout


def test_wait_mail_sees_entries_past_the_read_cap(tmp_path):
    repo = tmp_path / "repo"
    (repo / "docs/agent-bridge").mkdir(parents=True)
    (tmp_path / "home").mkdir()
    p = repo / "docs/agent-bridge/from-controller.md"
    body = "".join(f"\n## [C-{i:03d}] job\nstatus: done\n" + ("context line\n" * 300) for i in range(1, 151))
    p.write_text("# hdr\n" + body + "\n## [C-151] new job\nstatus: open\nlatest\n")
    run = lambda: subprocess.run([sys.executable, "-I", str(ROOT / "session" / "wait-mail.py"), "1"], cwd=repo,
                                 env={"HOME": str(tmp_path / "home"), "PATH": "/usr/bin:/bin"},
                                 capture_output=True, text=True, timeout=30).stdout
    assert "C-151" in run()


def test_only_this_model_handles_colons_in_model_names():
    served = ["openrouter/qwen/qwen3-coder:free:success", "openrouter/qwen/qwen3-coder:free:success"]
    assert tool_test.only_this_model(served, "qwen/qwen3-coder:free") is True
    assert tool_test.only_this_model(["llm7/gpt-oss:20b:success"], "gpt-oss:20b") is True
    assert tool_test.only_this_model(["llm7/gpt-oss:20b:success", "x/other:success"], "gpt-oss:20b") is False
    assert tool_test.only_this_model([], "m") is False


# ---- qa_broker: a missing Chrome or a hostile request must not lose the whole batch -----------------------------
import glob  # noqa: E402
import json  # noqa: E402
import os  # noqa: E402
import tempfile  # noqa: E402
from pathlib import Path  # noqa: E402

from harness import qa_broker as qb  # noqa: E402


@pytest.fixture
def qa_repo(tmp_path, monkeypatch):
    monkeypatch.setattr(qb, "LOG", tmp_path / "qa.log")
    tmpdir = tmp_path / "tmp"
    tmpdir.mkdir()
    monkeypatch.setattr(tempfile, "tempdir", str(tmpdir))
    r = tmp_path / "repo"
    (r / ".qa" / "requests").mkdir(parents=True)
    (r / "index.html").write_text("<h1>x</h1>")
    return r, tmpdir


def _req(repo, rid, body):
    (repo / ".qa" / "requests" / f"{rid}.json").write_text(body)


def test_missing_chrome_gives_error_results_and_leaks_no_snapshot(qa_repo, monkeypatch):
    repo, tmpdir = qa_repo
    monkeypatch.setattr(qb, "CHROME", "/nonexistent/chrome")
    for rid in ("a1", "b2"):
        _req(repo, rid, json.dumps({"url": f"file://{os.path.realpath(repo)}/index.html"}))
    out = qb.serve_once(Path(repo))
    assert sorted(r["id"] for r in out) == ["a1", "b2"]
    assert all(r["error"] for r in out)
    assert sorted(os.listdir(repo / ".qa" / "results")) == ["a1.json", "b2.json"]
    assert glob.glob(str(tmpdir / "flh-qa-*")) == []


def test_deeply_nested_request_is_rejected_not_fatal(qa_repo):
    repo, _ = qa_repo
    _req(repo, "a1", "[" * 32000 + "]" * 32000)  # under MAX_REQUEST, deeper than the json recursion limit
    _req(repo, "b2", "{}")
    out = qb.serve_once(Path(repo))
    assert sorted(r["id"] for r in out) == ["a1", "b2"]
    assert all(not r["ok"] for r in out)
