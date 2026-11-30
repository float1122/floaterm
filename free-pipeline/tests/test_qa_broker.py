"""QA browser broker: URL policy, outside requests blocked, click step, screenshot, file safety."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import threading
import urllib.parse
from pathlib import Path

import pytest

from harness import qa_broker as qb
from harness.paths import ROOT
from harness.relay import Refused

HAS_CHROME = os.path.exists(qb.CHROME)
chrome = pytest.mark.skipif(not HAS_CHROME, reason="Google Chrome not installed")


@pytest.fixture
def repo(tmp_path, monkeypatch):
    monkeypatch.setattr(qb, "LOG", tmp_path / "qa.log")
    r = tmp_path / "repo"
    r.mkdir()
    (r / "index.html").write_text("<h1>hi</h1>")
    return r


def test_validate_url_accepts_repo_files_only(repo):
    assert qb.validate_url(f"file://{repo}/index.html", repo).endswith("/index.html")
    for url in ("http://127.0.0.1:8123/", "http://localhost:5173/x", "https://127.0.0.1:8443/"):
        with pytest.raises(ValueError, match="only file://"):
            qb.validate_url(url, repo)


@pytest.mark.parametrize("url", [
    "file:///etc/hosts", "file://{repo}/../outside.html", "file://{repo}/missing.html", "file://{repo}/link.html",
    "https://example.com/", "http://127.0.0.1/", "http://127.0.0.1:9222/json", "http://127.0.0.1:3001/v1/models",
    "http://127.0.0.1.nip.io:8000/", "http://user@127.0.0.1:8000/", "javascript:alert(1)", "file://evil.host/etc/hosts",
])
def test_validate_url_rejects_outside_paths_and_hosts(repo, tmp_path, url):
    (tmp_path / "outside.html").write_text("secret")
    (repo / "link.html").symlink_to(tmp_path / "outside.html")  # symlink escape
    with pytest.raises(ValueError):
        qb.validate_url(url.format(repo=repo), repo)


def test_request_policy(repo):
    assert qb.request_allowed(f"file://{repo}/a/b.png", repo)
    assert qb.request_allowed("data:image/png;base64,AA", repo)
    assert not qb.request_allowed("file:///etc/hosts", repo)
    assert not qb.request_allowed("https://example.com/x.png", repo)
    assert not qb.request_allowed("http://127.0.0.1:8000/x", repo)  # no loopback at all
    assert not qb.request_allowed("http://localhost:3001/v1/models", repo)


def test_snapshot_copies_regular_files_only(repo, tmp_path):
    (tmp_path / "secret.txt").write_text("secret")
    (repo / "sub").mkdir()
    (repo / "sub" / "a.js").write_text("ok")
    (repo / "sub" / "link.txt").symlink_to(tmp_path / "secret.txt")   # symlink inside the repo
    (repo / "linkdir").symlink_to(tmp_path)                            # symlinked dir
    os.link(tmp_path / "secret.txt", repo / "hard.txt")                # hard link
    for skip in (".git", ".qa", "node_modules", "artifacts"):
        (repo / skip).mkdir()
        (repo / skip / "x").write_text("x")
    snap = qb.snapshot(repo)
    try:
        got = sorted(str(p.relative_to(snap)) for p in snap.rglob("*"))
        assert got == ["index.html", "sub", "sub/a.js"]
        assert oct(snap.stat().st_mode & 0o777) == "0o700"
        page = qb.page_in_snapshot(qb.validate_url(f"file://{repo}/sub/a.js", repo), repo, snap)
        assert page == f"file://{snap}/sub/a.js"
        assert qb.request_allowed(page, snap) and not qb.request_allowed(f"file://{repo}/sub/a.js", snap)
    finally:
        import shutil
        shutil.rmtree(snap)


def test_snapshot_size_cap(repo, monkeypatch):
    monkeypatch.setattr(qb, "COPY_MAX_FILES", 1)
    (repo / "b.html").write_text("b")
    with pytest.raises(Refused, match="too big"):
        qb.snapshot(repo)


def test_parse_request_limits(repo):
    ok = qb.parse_request(json.dumps({"url": f"file://{repo}/index.html",
                                      "viewport": [99999, 1], "steps": [{"wait_ms": 5}]}).encode(), repo)
    assert ok["viewport"] == [qb.MAX_VIEWPORT[0], qb.MIN_VIEWPORT[1]]
    for bad in ({"steps": [{"wait_ms": 1}] * 21}, {"steps": [{"wait_ms": 999999}]}, {"steps": [{"rm": "x"}]},
                {"steps": [{"click": "a", "eval": "b"}]}, {"viewport": "big"}):
        with pytest.raises(ValueError):
            qb.parse_request(json.dumps({"url": f"file://{repo}/index.html", **bad}).encode(), repo)


def _ask(repo: Path, *args: str, timeout: str = "60") -> tuple[int, dict]:
    """Run session/qa-browser.py from the repo (as the session would) while the broker serves once."""
    p = subprocess.Popen([sys.executable, str(ROOT / "session" / "qa-browser.py"), *args, "--timeout", timeout],
                         cwd=repo, stdout=subprocess.PIPE, text=True)
    reqs = repo / ".qa" / "requests"
    for _ in range(100):
        if reqs.is_dir() and any(n.endswith(".json") for n in os.listdir(reqs)):
            break
        threading.Event().wait(0.1)
    qb.serve_once(repo)
    out, _ = p.communicate(timeout=30)
    return p.returncode, json.loads(out)


@chrome
def test_external_request_is_blocked_and_reported(repo):
    (repo / "page.html").write_text('<img src="https://example.com/x.png"><iframe src="file:///etc/hosts"></iframe>'
                                    '<script>console.log("ready")</script>')
    code, res = _ask(repo, "page.html", "--wait", "300", "--no-screenshot")
    assert code == 0 and res["ok"], res
    urls = {b["url"] for b in res["blocked"]}
    assert "https://example.com/x.png" in urls and "file:///etc/hosts" in urls
    assert any(c["text"] == "ready" for c in res["console"])
    assert res["screenshot"] is None


@chrome
def test_click_step_works_and_screenshot_is_written(repo):
    (repo / "btn.html").write_text('<button id="b" style="width:200px;height:80px" '
                                   'onclick="document.title=\'clicked\'">go</button>')
    code, res = _ask(repo, "btn.html", "--viewport", "640x480", "--eval", "document.title", "--click", "#b",
                     "--eval", "document.title", "--click", "#missing")
    assert code == 0, res
    s = res["steps"]
    assert s[0]["value"] == '""' and s[1]["ok"] and s[2]["value"] == '"clicked"'
    assert s[3]["ok"] is False and "no element" in s[3]["error"]
    shot = Path(res["screenshot"])
    assert shot.parent == Path(os.path.realpath(repo)) / ".qa" / "shots"
    assert shot.read_bytes()[:8] == b"\x89PNG\r\n\x1a\n"
    assert res["blocked"] == []
    assert not list((repo / ".qa" / "requests").glob("*.json"))  # request consumed


def test_rejected_request_gets_error_result_without_chrome(repo, monkeypatch):
    monkeypatch.setattr(qb, "run_request", lambda *a: pytest.fail("chrome must not start"))
    code, res = _ask(repo, "https://example.com/", timeout="20")
    assert code == 1 and "rejected" in res["error"]


def test_symlinked_qa_dirs_are_refused(repo, tmp_path):
    outside = tmp_path / "elsewhere"
    (outside / "requests").mkdir(parents=True)
    (outside / "requests" / "x.json").write_text(json.dumps({"url": f"file://{repo}/index.html"}))
    (repo / ".qa").symlink_to(outside)
    with pytest.raises(Refused):
        qb.serve_once(repo)
    assert (outside / "requests" / "x.json").exists()
    (repo / ".qa").unlink()
    (repo / ".qa" / "requests").mkdir(parents=True)
    (repo / ".qa" / "results").symlink_to(outside)  # result dir swapped: nothing written outside
    with pytest.raises(Refused):
        qb._write_atomic(repo, "results", "y.json", b"{}")
    assert not (outside / "y.json").exists()


def test_symlinked_or_hardlinked_request_is_refused(repo, tmp_path, monkeypatch):
    monkeypatch.setattr(qb, "run_request", lambda *a: pytest.fail("chrome must not start"))
    secret = tmp_path / "secret.json"
    secret.write_text(json.dumps({"url": f"file://{repo}/index.html"}))
    reqs = repo / ".qa" / "requests"
    reqs.mkdir(parents=True)
    (reqs / "a.json").symlink_to(secret)
    os.link(secret, reqs / "b.json")
    os.mkfifo(reqs / "c.json")
    done = []
    t = threading.Thread(target=lambda: done.append(qb.serve_once(repo)), daemon=True)
    t.start()
    t.join(10)
    assert done, "broker hung on a FIFO"
    assert sorted(r["id"] for r in done[0]) == ["a", "b", "c"] and not any(r["ok"] for r in done[0])
    assert secret.exists()


@chrome
def test_page_loads_from_snapshot_and_symlink_is_not_followed(repo, tmp_path):
    (tmp_path / "secret.txt").write_text("TOPSECRET")
    (repo / "leak.txt").symlink_to(tmp_path / "secret.txt")
    (repo / "p.html").write_text("<script>fetch('leak.txt').then(r => r.text()).then(t => document.title = t)"
                                 ".catch(e => document.title = 'blocked')</script>")
    code, res = _ask(repo, "p.html", "--wait", "500", "--eval", "document.title + '|' + location.href",
                     "--no-screenshot")
    assert code == 0, res
    title, href = json.loads(res["steps"][1]["value"]).split("|")
    assert "TOPSECRET" not in title
    assert str(os.path.realpath(repo)) not in href and "flh-qa-src-" in href  # served from the copy
    assert not Path(urllib.parse.unquote(href[len("file://"):])).parent.exists()  # copy deleted afterwards


def test_http_request_is_rejected(repo, monkeypatch):
    monkeypatch.setattr(qb, "run_request", lambda *a: pytest.fail("chrome must not start"))
    code, res = _ask(repo, "http://127.0.0.1:8000/", timeout="20")
    assert code == 1 and "only file://" in res["error"]
