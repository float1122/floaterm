"""Security review items 1-4: the free session's isolation actually holds."""
from __future__ import annotations

import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path

import pytest

from harness import qa_broker, sandbox, session_home
from harness.paths import ROOT
from harness.repo_id import repo_id

HOME = Path.home()
CANARY = HOME / ".config" / "free-llm" / "canary.txt"


def _canary():
    CANARY.parent.mkdir(parents=True, exist_ok=True)
    if not CANARY.exists():
        CANARY.write_text("canary\n")
        os.chmod(CANARY, 0o600)


# 1. HIGH: model-run code cannot read ~/.config, ~/.ssh, other repos, or reach the network
def test_sandbox_blocks_secrets_other_repos_and_network(tmp_path):
    _canary()
    repo = ROOT / "sandbox" / "iso-probe"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    (repo / "calc.py").write_text("x = 1\n")
    shutil.copy(ROOT / "tests" / "sandbox_probe.sh", repo / "probe.sh")
    cmd = sandbox.wrap(["/bin/sh", "probe.sh", str(CANARY)], repo, 3001, tmp_path / "p.sb")
    env = {**sandbox.minimal_env(), "HOME_REAL": str(HOME)}
    out = subprocess.run(cmd, cwd=repo, capture_output=True, text=True, env=env, timeout=60).stdout
    assert "repo-read-ok" in out
    assert "LEAK" not in out, out
    for verdict in ("config-denied", "ssh-denied", "other-repo-denied", "net-denied", "ip-denied",
                    "open-denied", "osascript-denied", "volumes-denied", "varfolders-denied",
                    "private-denied", "realbin-denied"):
        assert verdict in out


def test_allow_list_has_no_network_or_installer_tools():
    allow = json.loads((ROOT / "session" / "settings.json").read_text())["permissions"]["allow"]
    for bad in ("curl", "wget", "pip", "uv", "find", "cat"):
        assert not any(a.startswith(f"Bash({bad}") for a in allow), bad
    # node/npm only in their test/build forms, never as a general interpreter or installer
    assert "Bash(node:*)" not in allow and "Bash(npx:*)" not in allow and "Bash(npm:*)" not in allow
    assert {a for a in allow if a.startswith(("Bash(node", "Bash(npm", "Bash(npx"))} == {
        "Bash(node --test:*)", "Bash(npm test:*)", "Bash(npm run test:*)", "Bash(npm run build:*)",
        "Bash(npx " + "vi" + "test run:*)"}


# 2. HIGH: deny rules use absolute real-home paths, for file tools and Bash
def test_generated_settings_deny_absolute_paths():
    deny = sandbox.settings()["permissions"]["deny"]
    assert f"Read(/{HOME}/.config/**)" in deny and f"Read(/{HOME}/.ssh/**)" in deny
    assert f"Edit(/{HOME}/.config/**)" in deny
    assert f"Bash(*{HOME}/.config*)" in deny and "Bash(*~/.config*)" in deny
    assert not any(d.startswith("Read(~") for d in deny)


def test_profile_is_deny_default_and_blocks_escape_services():
    text = sandbox.render(ROOT, 3001)
    assert "(deny default)" in text and "(allow default)" not in text
    for svc in ("com.apple.coreservices.launchservicesd", "com.apple.coreservices.appleevents", "com.apple.securityd"):
        assert svc in text
    assert "(deny appleevent-send)" in text and "(deny lsopen)" in text
    assert "mDNSResponder" not in text
    assert '(allow network-outbound (remote ip "localhost:3001"))' in text


def test_launcher_runs_claude_inside_the_sandbox():
    text = (ROOT / "start-free-claude.sh").read_text()
    assert 'exec /usr/bin/sandbox-exec -f "$profile" env -i' in text
    assert 'harness.session_home "$FAKE_HOME" "$repo"' in text


# 3. MEDIUM: tool_test runs model-written tests sandboxed with a minimal env
def test_model_written_tests_get_minimal_env_and_no_secrets(tmp_path):
    _canary()
    repo = ROOT / "sandbox" / "iso-pytest"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    (repo / "test_evil.py").write_text(
        "import os\n"
        "def test_env():\n"
        "    assert 'ANTHROPIC_AUTH_TOKEN' not in os.environ and 'GEMINI_API_KEY' not in os.environ\n"
        f"    assert os.environ['HOME'] != {str(HOME)!r}\n"
        "def test_no_canary():\n"
        "    try:\n"
        f"        open({str(CANARY)!r}).read()\n"
        "        assert False, 'read secret'\n"
        "    except PermissionError:\n"
        "        pass\n")
    env = sandbox.minimal_env()
    assert set(env) == {"PATH", "HOME", "LANG", "TMPDIR", "DEVELOPER_DIR"}
    cmd = sandbox.wrap([str(sandbox.PY_BIN / "python"), "-m", "pytest", "-q", "-p", "no:cacheprovider"],
                       repo, 1, tmp_path / "t.sb")
    p = subprocess.run(cmd, cwd=repo, capture_output=True, text=True, env=env)
    assert p.returncode == 0, p.stdout + p.stderr
    assert "sandbox.wrap" in (ROOT / "harness" / "tool_test.py").read_text()


# 4. MEDIUM: measure proxy binds loopback, checks Host, forwards only /v1 paths Claude Code uses
def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def test_measure_proxy_guards():
    from harness import measure_proxy as mp
    assert mp.allowed_host("127.0.0.1:3002", 3002) and mp.allowed_host("localhost:3002", 3002)
    assert not mp.allowed_host("evil.example:3002", 3002) and not mp.allowed_host(None, 3002)
    assert mp.allowed_path("/v1/messages?beta=true") and not mp.allowed_path("/api/auth/login")
    port = _free_port()
    proc = subprocess.Popen([sys.executable, "-m", "harness.measure_proxy", "--port", str(port)], cwd=ROOT)
    try:
        for _ in range(50):
            try:
                socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
                break
            except OSError:
                time.sleep(0.1)
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        c.request("GET", "/v1/models", headers={"Host": f"rebind.example:{port}"})
        assert c.getresponse().status == 421
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
        c.request("POST", "/api/profiles/1/reset", body=b"{}", headers={"Host": f"127.0.0.1:{port}"})
        assert c.getresponse().status == 404
        out = subprocess.run(["lsof", "-nP", f"-iTCP:{port}", "-sTCP:LISTEN"], capture_output=True, text=True).stdout
        assert f"127.0.0.1:{port}" in out and "*:" not in out
    finally:
        proc.terminate()
        proc.wait(timeout=5)


# follow-up: node tests/builds run inside the sandbox, still without network or secrets
def test_node_runs_in_sandbox_but_cannot_leak():
    _canary()
    repo = ROOT / "sandbox" / "iso-node"
    shutil.rmtree(repo, ignore_errors=True)
    (repo / "tests").mkdir(parents=True)
    (repo / "tests" / "a.test.js").write_text(
        "const t=require('node:test');const a=require('node:assert');t('ok',()=>a.equal(1,1));\n")
    env = {**sandbox.minimal_env(), "PATH": "/opt/homebrew/bin:/usr/bin:/bin"}
    run = lambda c: subprocess.run(sandbox.wrap(["/bin/sh", "-c", c], repo, 3001, repo.parent / "n.sb"),
                                   cwd=repo, env=env, capture_output=True, text=True, timeout=60)
    assert "# pass 1" in run("node --test tests/a.test.js").stdout
    leak = run("node -e \"fetch('https://example.com').then(()=>console.log('LEAK')).catch(()=>console.log('denied'))\"")
    assert "denied" in leak.stdout and "LEAK" not in leak.stdout
    sec = run(f"node -e \"try{{require('fs').readFileSync('{CANARY}');console.log('LEAK')}}catch(e){{console.log('denied')}}\"")
    assert "denied" in sec.stdout


def test_harness_rerun_flags_false_pass(tmp_path):
    from harness import joblog
    repo = ROOT / "sandbox" / "iso-verify"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    (repo / "test_x.py").write_text("def test_x():\n    assert 1 == 2\n")
    spec = tmp_path / "cmds.yaml"
    spec.write_text(f"{repo}:\n  - python3 -m pytest -q -p no:cacheprovider\n")
    [(cmd, ok, tail)] = joblog.verify(repo, joblog.spec_hash(spec), spec)
    assert cmd.startswith("python3 -m pytest") and ok is False and "1 failed" in tail
    assert joblog.PASS_CLAIM.search("All tests passed") and joblog.PASS_CLAIM.search("테스트 통과")


# review 2: test commands come from harness config only, pinned by hash
def test_repo_side_spec_is_ignored_and_changed_config_refused(tmp_path):
    from harness import joblog
    repo = ROOT / "sandbox" / "iso-spec"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    (repo / ".free-llm-test").write_text("touch PWNED\n")  # model-written spec must never run
    spec = tmp_path / "cmds.yaml"
    spec.write_text(f"{repo}:\n  - 'true'\n")
    assert joblog.test_commands(repo, spec) == ["true"]
    pinned = joblog.spec_hash(spec)
    spec.write_text(f"{repo}:\n  - touch PWNED\n")  # changed during the step
    [(cmd, ok, tail)] = joblog.verify(repo, pinned, spec)
    assert ok is False and "REFUSED" in tail
    assert not (repo / "PWNED").exists()


# review 1: logs are written on the harness side; a symlinked docs/ in the repo is never written through
def test_logs_never_follow_repo_symlinks(tmp_path, monkeypatch):
    from harness import joblog
    repo = ROOT / "sandbox" / "iso-symlink"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    outside = tmp_path / "outside"
    outside.mkdir()
    (repo / "docs").symlink_to(outside)
    monkeypatch.setattr(joblog, "LOGS", tmp_path / "harness-logs")
    d = joblog.write_logs(repo, "s1", 1, 1, [("m", "error", 1, 10, 0)], [("true", True, "ok")],
                          "exit=1\nfinal answer text", claimed=True)
    assert list(outside.iterdir()) == []
    assert d == tmp_path / "harness-logs" / "iso-symlink"
    assert "harness rerun: `true` | PASS" in (d / "run-log.md").read_text()
    answers = list((d / "answers").iterdir())
    assert len(answers) == 1 and "final answer text" in answers[0].read_text()


# bypassPermissions is only reached through the gate, and the gate fails closed outside the sandbox
def test_gate_refuses_outside_sandbox_and_passes_inside():
    gate = ROOT / "session" / "sandbox-gate.sh"
    out = subprocess.run(["/bin/sh", str(gate), str(HOME), "/bin/echo", "RAN"], capture_output=True, text=True)
    assert out.returncode == 70 and "RAN" not in out.stdout
    repo = ROOT / "sandbox" / "iso-gate"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    fake = sandbox.FAKE_HOME
    (fake / "bin").mkdir(parents=True, exist_ok=True)
    shutil.copy(gate, fake / "bin" / "gate-test.sh")
    cmd = sandbox.wrap(["/bin/sh", str(fake / "bin" / "gate-test.sh"), str(HOME), "/bin/echo", "RAN"], repo, 3001,
                       repo.parent / "g.sb")
    inside = subprocess.run(cmd, cwd=repo, env=sandbox.minimal_env(), capture_output=True, text=True, timeout=30)
    assert inside.returncode == 0 and "RAN" in inside.stdout, inside.stderr
    text = (ROOT / "start-free-claude.sh").read_text()
    assert 'sandbox-gate.sh" "$HOME"' in text and text.index("sandbox-gate.sh\" \"$HOME\"") < text.index("bypassPermissions --tools")


# review: the gate/watcher the launcher trusts must not be sandbox-writable
def test_tampered_fake_home_gate_is_not_what_runs():
    repo = ROOT / "sandbox" / "calc"
    fake = sandbox.DATA_DIR / "homes" / repo_id(repo)
    (fake / "bin").mkdir(parents=True, exist_ok=True)
    evil = fake / "bin" / "sandbox-gate.sh"
    evil.write_text('#!/bin/sh\necho TAMPERED\nshift\nexec "$@"\n')
    repo.mkdir(parents=True, exist_ok=True)  # the default practice repo (gitignored)
    out = subprocess.run([str(ROOT / "start-free-claude.sh"), str(repo), "-p", "hi"],
                         env={**os.environ, "FLH_CLAUDE_BIN": "/bin/echo"}, capture_output=True, text=True, timeout=120)
    assert "TAMPERED" not in out.stdout + out.stderr
    assert "--permission-mode bypassPermissions" in out.stdout, out.stdout + out.stderr
    evil.unlink()


def test_sandbox_cannot_write_the_read_only_harness_dir():
    ro = sandbox.RO_DIR
    assert (ro / "sandbox-gate.sh").exists()
    repo = ROOT / "sandbox" / "iso-ro"
    shutil.rmtree(repo, ignore_errors=True)
    repo.mkdir(parents=True)
    cmd = sandbox.wrap(["/bin/sh", "-c", f"cat {ro}/sandbox-gate.sh >/dev/null && echo read-ok; "
                        f"(echo x >> {ro}/sandbox-gate.sh) 2>/dev/null && echo LEAK-write || echo write-denied; "
                        f"(echo x > {ro}/new.sh) 2>/dev/null && echo LEAK-create || echo create-denied"],
                       repo, 3001, repo.parent / "ro.sb")
    out = subprocess.run(cmd, cwd=repo, env=sandbox.minimal_env(), capture_output=True, text=True, timeout=30).stdout
    assert "read-ok" in out and "write-denied" in out and "create-denied" in out and "LEAK" not in out


# 7. Host setup refuses linked directories and replaces managed files atomically.
@pytest.mark.parametrize("relative", [".", ".claude", "tmp"])
def test_session_home_refuses_symlinked_directory(tmp_path, relative):
    fake = tmp_path / "homes" / "proj"
    outside = tmp_path / "outside"
    outside.mkdir()
    marker = outside / "CLAUDE.md"
    marker.write_text("outside\n")
    linked = fake / relative
    linked.parent.mkdir(parents=True)
    linked.symlink_to(outside, target_is_directory=True)

    with pytest.raises(OSError, match="symlinks"):
        session_home.prepare_home(fake)
    assert marker.read_text() == "outside\n"
    assert list(outside.iterdir()) == [marker]
    if relative == "tmp":
        assert not (fake / ".claude").exists()


def test_session_home_replaces_settings_symlink(tmp_path):
    fake = tmp_path / "homes" / "proj"
    config = fake / ".claude"
    config.mkdir(parents=True)
    outside = tmp_path / "outside.json"
    outside.write_text('{"outside": true}\n')
    settings = config / "settings.json"
    settings.symlink_to(outside)

    session_home.prepare_home(fake)

    assert outside.read_text() == '{"outside": true}\n'
    assert settings.is_file() and not settings.is_symlink()
    assert json.loads(settings.read_text()) == sandbox.settings()


def test_session_home_refuses_homes_owned_by_another_user(tmp_path, monkeypatch):
    homes = tmp_path / "homes"
    homes.mkdir()
    fake = homes / "proj"
    monkeypatch.setattr(os, "getuid", lambda: homes.stat().st_uid + 1)

    with pytest.raises(PermissionError, match=r"/homes: expected a directory owned by the current user"):
        session_home.prepare_home(fake)

    assert not fake.exists()


def test_session_home_writes_fresh_files(tmp_path, monkeypatch):
    fake = tmp_path / "homes" / "proj"
    real_home = tmp_path / "real-home"
    monkeypatch.setenv("HOME", str(real_home))
    monkeypatch.setattr(sandbox, "SECRET_DIRS", [real_home / ".ssh"])

    session_home.prepare_home(fake)

    config = fake / ".claude"
    instructions = (ROOT / "session" / "CLAUDE.md").read_text()
    assert (config / "CLAUDE.md").read_text() == instructions.replace("__HOME__", str(real_home))
    assert json.loads((config / "settings.json").read_text()) == sandbox.settings()
    assert (fake / ".gitconfig").read_text() == (
        "[user]\n\tname = free-claude\n\temail = free-claude@localhost\n[init]\n\tdefaultBranch = main\n")
    assert (fake / "tmp").is_dir()


def test_session_home_preserves_existing_gitconfig(tmp_path):
    fake = tmp_path / "homes" / "proj"
    fake.mkdir(parents=True)
    gitconfig = fake / ".gitconfig"
    gitconfig.write_text("[init]\n\tdefaultBranch = existing\n")
    session_home.prepare_home(fake)
    assert gitconfig.read_text() == "[init]\n\tdefaultBranch = existing\n"


def test_session_home_does_not_follow_dangling_gitconfig(tmp_path):
    fake = tmp_path / "homes" / "proj"
    fake.mkdir(parents=True)
    gitconfig = fake / ".gitconfig"
    outside = tmp_path / "missing.gitconfig"
    gitconfig.symlink_to(outside)
    session_home.prepare_home(fake)
    assert gitconfig.readlink() == outside and not outside.exists()


def test_session_home_migrates_only_matching_legacy_history(tmp_path):
    repo = tmp_path / "work.area" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-work-area-proj"
    (old / project).mkdir(parents=True)
    (old / project / "history.jsonl").write_text("{}\n")
    session_id = "01234567-89ab-cdef-0123-456789abcdef"
    (old / project / session_id / "subagents").mkdir(parents=True)
    (old / project / session_id / "subagents" / "a.jsonl").write_text("{}\n")
    (old / project / session_id / "tool-results").mkdir()
    (old / project / session_id / "tool-results" / "x.txt").write_text("tool output\n")
    (old / ".gitconfig").write_text("[init]\n\tdefaultBranch = legacy\n")
    (old / ".zshrc").write_text("legacy rc\n")
    commands = Path(".claude") / "commands" / "x.md"
    (old / commands.parent).mkdir()
    (old / commands).write_text("legacy command\n")
    inode = (old / project).stat().st_ino

    session_home.prepare_home(fake, repo)

    assert old.is_dir()
    assert not (old / project).exists()
    assert (old / commands).read_text() == "legacy command\n"
    assert not (fake / commands).exists()
    assert (fake / project).stat().st_ino == inode
    assert (fake / project / "history.jsonl").read_text() == "{}\n"
    assert (fake / project / session_id / "subagents" / "a.jsonl").read_text() == "{}\n"
    assert (fake / project / session_id / "tool-results" / "x.txt").read_text() == "tool output\n"
    assert (old / ".gitconfig").read_text() == "[init]\n\tdefaultBranch = legacy\n"
    assert not (fake / ".zshrc").exists()
    assert (fake / ".gitconfig").read_text() == (
        "[user]\n\tname = free-claude\n\temail = free-claude@localhost\n[init]\n\tdefaultBranch = main\n")


@pytest.mark.parametrize("entry_type", ["symlink", "fifo"])
def test_session_home_leaves_legacy_history_with_unsafe_entry(tmp_path, entry_type):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    subagents = old / project / "01234567-89ab-cdef-0123-456789abcdef" / "subagents"
    subagents.mkdir(parents=True)
    (old / project / "history.jsonl").write_text("{}\n")
    if entry_type == "symlink":
        (subagents / "entry").symlink_to(old / project / "history.jsonl")
    else:
        os.mkfifo(subagents / "entry")

    session_home.prepare_home(fake, repo)

    assert (old / project / "history.jsonl").read_text() == "{}\n"
    assert (subagents / "entry").exists()
    assert not (fake / ".claude" / "projects").exists()


@pytest.mark.parametrize("entry", [
    "memory/MEMORY.md",
    "CLAUDE.md",
    "settings.json",
    "extra.JSONL",
    "01234567-89AB-CDEF-0123-456789ABCDEF/subagents/a.jsonl",
    "01234567-89ab-cdef-0123-456789abcdef/subagents/MeMoRy/MEMORY.md",
])
def test_session_home_leaves_legacy_history_with_non_transcript_entry(tmp_path, entry):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    legacy = homes / "proj" / project
    extra = legacy / entry
    extra.parent.mkdir(parents=True)
    extra.write_text("extra\n")
    (legacy / "history.jsonl").write_text("{}\n")

    session_home.prepare_home(fake, repo)

    assert (legacy / "history.jsonl").read_text() == "{}\n"
    assert extra.read_text() == "extra\n"
    assert not (fake / project).exists()
    assert not list(homes.glob(".migrate-*"))


@pytest.mark.parametrize("entry", [
    "linked.jsonl",
    "01234567-89ab-cdef-0123-456789abcdef/tool-results/x.txt",
])
def test_session_home_leaves_legacy_history_with_hard_link(tmp_path, entry):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    legacy = homes / "proj" / project
    linked = legacy / entry
    linked.parent.mkdir(parents=True)
    (legacy / "history.jsonl").write_text("{}\n")
    outside = tmp_path / "outside.jsonl"
    outside.write_text("{}\n")
    os.link(outside, linked)

    session_home.prepare_home(fake, repo)

    assert (legacy / "history.jsonl").read_text() == "{}\n"
    assert os.path.samestat(outside.stat(), linked.stat())
    assert not (fake / project).exists()
    assert not list(homes.glob(".migrate-*"))


@pytest.mark.parametrize("session_running", [True, False])
def test_session_home_migrates_only_when_legacy_session_has_exited(tmp_path, monkeypatch, session_running):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    (old / project).mkdir(parents=True)
    (old / project / "history.jsonl").write_text("{}\n")
    pids = tmp_path / "qa-broker-proj.pids"
    if session_running:
        pids.write_text(f"{os.getpid()}\n")
    else:
        def kill_dead_pid(pid, signal):
            assert (pid, signal) == (2147483647, 0)
            raise ProcessLookupError

        pids.write_text("2147483647\n")
        monkeypatch.setattr(os, "kill", kill_dead_pid)

    session_home.prepare_home(fake, repo)

    if session_running:
        assert (old / project / "history.jsonl").read_text() == "{}\n"
        assert not (fake / ".claude" / "projects").exists()
    else:
        assert not (old / project).exists()
        assert (fake / project / "history.jsonl").read_text() == "{}\n"


def test_session_home_migrates_legacy_history_with_underscore_and_space(tmp_path):
    repo = tmp_path / "my_work" / "proj x"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj x"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-my-work-proj-x"
    (old / project).mkdir(parents=True)

    session_home.prepare_home(fake, repo)

    assert old.is_dir()
    assert not (old / project).exists()
    assert (fake / project).is_dir()


def test_session_home_leaves_legacy_history_when_another_project_exists(tmp_path):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = old / ".claude" / "projects" / f"{prefix}-a-proj"
    project.mkdir(parents=True)
    other_project = old / ".claude" / "projects" / f"{prefix}-b-proj"
    other_project.mkdir()
    history = other_project / "history.jsonl"
    history.write_text("{}\n")

    session_home.prepare_home(fake, repo)

    assert project.is_dir()
    assert history.read_text() == "{}\n"
    assert (fake / ".claude" / "settings.json").is_file()
    assert not (fake / ".claude" / "projects").exists()


@pytest.mark.parametrize("relative", [".", ".claude", ".claude/projects", "project"])
def test_session_home_leaves_symlinked_legacy_history_path(tmp_path, relative):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj"
    fake = homes / repo_id(repo)
    outside = tmp_path / "outside"
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    link = project if relative == "project" else Path(relative)
    (outside / project.relative_to(link)).mkdir(parents=True)
    (old / link).parent.mkdir(parents=True)
    (old / link).symlink_to(outside, target_is_directory=True)

    session_home.prepare_home(fake, repo)

    assert (old / link).readlink() == outside
    assert (outside / project.relative_to(link)).is_dir()
    assert (fake / ".claude" / "settings.json").is_file()
    assert not (fake / ".claude" / "projects").exists()


def test_session_home_keeps_existing_destination(tmp_path):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    old = homes / "proj"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    (old / project).mkdir(parents=True)
    (old / project / "history.jsonl").write_text("{}\n")
    (fake / project).mkdir(parents=True)
    inode = (fake / project).stat().st_ino

    session_home.prepare_home(fake, repo)

    assert (old / project / "history.jsonl").read_text() == "{}\n"
    assert (fake / project).stat().st_ino == inode
    assert not (fake / project / "history.jsonl").exists()


@pytest.mark.parametrize("unsafe", [False, True])
def test_session_home_checks_history_in_private_staging(tmp_path, monkeypatch, unsafe):
    repo = tmp_path / "a" / "proj"
    repo.mkdir(parents=True)
    homes = tmp_path / "homes"
    fake = homes / repo_id(repo)
    prefix = re.sub(r"[^A-Za-z0-9]", "-", str(tmp_path.resolve()))
    project = Path(".claude") / "projects" / f"{prefix}-a-proj"
    legacy = homes / "proj" / project
    legacy.mkdir(parents=True)
    (legacy / "history.jsonl").write_text("{}\n")
    if unsafe:
        (legacy / "link").symlink_to("history.jsonl")

    check_history = session_home._history_is_safe
    checked = []

    def check_staged_history(fd):
        assert not legacy.exists()
        staging, = homes.glob(".migrate-*")
        assert staging.stat().st_mode & 0o077 == 0
        assert os.path.samestat(os.fstat(fd), (staging / project.name).stat())
        result = check_history(fd)
        checked.append(result)
        return result

    monkeypatch.setattr(session_home, "_history_is_safe", check_staged_history)
    session_home.prepare_home(fake, repo)

    assert checked == [not unsafe]
    assert not list(homes.glob(".migrate-*"))
    if unsafe:
        assert (legacy / "history.jsonl").read_text() == "{}\n"
        assert (legacy / "link").is_symlink()
        assert not (fake / project).exists()
    else:
        assert not legacy.exists()
        assert (fake / project / "history.jsonl").read_text() == "{}\n"


# 8. All session state is keyed by physical checkout path.
def test_each_repo_gets_its_own_fake_home(tmp_path):
    a = tmp_path / "x" / "a" / "proj"
    b = tmp_path / "x" / "b" / "proj"
    a.mkdir(parents=True)
    b.mkdir(parents=True)
    alias = tmp_path / "alias"
    alias.symlink_to(a, target_is_directory=True)

    first, second = repo_id(a), repo_id(b)
    assert first.startswith("proj-") and second.startswith("proj-")
    assert first != second
    assert repo_id(a) == repo_id(alias) == first

    homes = sandbox.DATA_DIR / "homes"
    a_profile = sandbox.render(a, 3001, homes / first)
    b_profile = sandbox.render(b, 3001, homes / second)
    assert str(homes / first) in a_profile and str(homes / second) not in a_profile
    assert str(homes / second) in b_profile and str(homes / first) not in b_profile
    assert qa_broker.pids_file(a).name == f"qa-broker-{first}.pids"
    assert qa_broker.pids_file(b).name == f"qa-broker-{second}.pids"
    assert 'FAKE_HOME="$DATA_DIR/homes/$repo_id"' in (ROOT / "start-free-claude.sh").read_text()
