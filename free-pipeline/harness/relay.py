"""Controller mailbox relay for the free Claude Code session (runs outside the sandbox).

Free session -> controller: entries in REPO/docs/agent-bridge/to-controller.md
    ## [F-001] short title
    status: open
    <body>
Controller -> free session: `bin/flh reply REPO F-001 "text"` appends to from-controller.md.

The relay watches to-controller.md in every repo a free session was started in
(~/.local/share/free-llm/session-repos.txt, written by start-free-claude.sh). For each NEW entry
id it appends one alert line to $FLH_ALERTS (default ~/.local/share/free-llm/controller-alerts.jsonl). It never sends
messages to any session. Files are read as plain data: only `## [F-nnn]` headers are parsed,
reads are capped, symlinks are refused (O_NOFOLLOW + realpath must stay inside the repo).

  python -m harness.relay start|stop|status|once
  python -m harness.relay reply REPO F-nnn|new "text"
"""
from __future__ import annotations

import fcntl
import hashlib
import json
import os
import re
import signal
import stat
import sys
import time
from pathlib import Path

from harness.paths import DATA_DIR, ROOT

ALERTS = Path(os.environ.get("FLH_ALERTS", Path.home() / ".local" / "share" / "free-llm" / "controller-alerts.jsonl"))
SESSION_REPOS = DATA_DIR / "session-repos.txt"
SEEN = DATA_DIR / "relay-seen.json"
PID = DATA_DIR / "relay.pid"
LOG = ROOT / "logs" / "relay.log"
BRIDGE = Path("docs") / "agent-bridge"
TO_CONTROLLER = BRIDGE / "to-controller.md"
FROM_CONTROLLER = BRIDGE / "from-controller.md"
MAX_FILE = 512 * 1024      # bytes read from to-controller.md
MAX_ENTRY = 4000           # chars kept per entry
ALERT_CHARS = 120
POLL_S = 10
HEADER = re.compile(r"^## \[(F-\d{1,5})\][^\n]*$", re.M)
TO_TEMPLATE = ("# Free session -> controller (control-room)\n\n"
               "One entry per question or report. Never edit an old entry; add a new one.\n\n"
               "```\n## [F-nnn] short title\nstatus: open | done | blocked\n<what, repo state, test output>\n```\n")
FROM_TEMPLATE = "# Controller (control-room) -> free session\n\nRead this at the start of every turn.\n"


class Refused(Exception):
    pass


def _open_in_repo(repo: Path, rel: Path, flags: int, mode: int = 0o644, create_dirs: bool = False) -> int:
    """fd-relative walk repo -> docs -> agent-bridge -> file, each step O_NOFOLLOW, so a directory
    swapped for a symlink at any moment is refused instead of followed. The opened file must be a
    regular file with exactly one link (no hard links to files elsewhere)."""
    fds = [os.open(os.path.realpath(repo), os.O_RDONLY | os.O_DIRECTORY)]
    try:
        for part in rel.parent.parts:
            try:
                fds.append(os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fds[-1]))
            except FileNotFoundError:
                if not create_dirs:
                    raise
                os.mkdir(part, 0o755, dir_fd=fds[-1])
                fds.append(os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fds[-1]))
            except OSError as e:  # ELOOP / ENOTDIR: a symlink or a file where a dir should be
                raise Refused(f"{part}: {e.strerror}") from None
        # pre-check without following links: a FIFO/device/socket here would block or misbehave
        try:
            pre = os.stat(rel.name, dir_fd=fds[-1], follow_symlinks=False)
        except FileNotFoundError:
            if not flags & os.O_CREAT:
                raise
        else:
            if not stat.S_ISREG(pre.st_mode):
                raise Refused(f"{rel}: not a regular file")
        try:
            # O_NONBLOCK: even if a FIFO is swapped in after the pre-check, open() cannot hang
            fd = os.open(rel.name, flags | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY, mode, dir_fd=fds[-1])
        except (FileNotFoundError, FileExistsError):
            raise
        except OSError as e:
            raise Refused(f"{rel}: {e.strerror}") from None
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            os.close(fd)
            raise Refused(f"{rel}: not a single-link regular file")
        fcntl.fcntl(fd, fcntl.F_SETFL, fcntl.fcntl(fd, fcntl.F_GETFL) & ~os.O_NONBLOCK)
        return fd
    finally:
        for d in fds:
            os.close(d)


def read_capped(repo: Path, rel: Path = TO_CONTROLLER) -> str:
    try:
        fd = _open_in_repo(repo, rel, os.O_RDONLY)
    except FileNotFoundError:
        return ""
    with os.fdopen(fd, "rb") as f:
        # New entries are appended: keep the newest MAX_FILE bytes, starting at a whole line.
        size = os.fstat(f.fileno()).st_size
        if size > MAX_FILE:
            f.seek(size - MAX_FILE)
            data = f.read(MAX_FILE)
            return data[data.find(b"\n") + 1:].decode("utf-8", "replace")
        return f.read(MAX_FILE).decode("utf-8", "replace")


def max_reply_number(repo: Path) -> int:
    """Highest C-nnn in from-controller.md, read line by line over the whole file (not capped)."""
    try:
        fd = _open_in_repo(repo, FROM_CONTROLLER, os.O_RDONLY)
    except FileNotFoundError:
        return 0
    best = 0
    with os.fdopen(fd, "rb") as f:
        for line in f:
            m = REPLY_HEADER.match(line.decode("utf-8", "replace"))
            if m:
                best = max(best, int(m.group(1)[2:]))
    return best


def entries(text: str) -> list[tuple[str, str, bool]]:
    """(id, entry text capped at MAX_ENTRY, truncated?) for each `## [F-nnn]` header."""
    heads = list(HEADER.finditer(text))
    out = []
    for i, m in enumerate(heads):
        end = heads[i + 1].start() if i + 1 < len(heads) else len(text)
        body = text[m.start():end]
        out.append((m.group(1), body[:MAX_ENTRY], len(body) > MAX_ENTRY))
    return out


def _clean(s: str) -> str:
    return re.sub(r"[\x00-\x1f\x7f]+", " ", s).strip()


def alert_for(repo: Path, eid: str, body: str, truncated: bool) -> dict:
    first = _clean(body.split("\n", 1)[1] if "\n" in body else body)[:ALERT_CHARS]
    title = _clean(body.split("\n", 1)[0].split("]", 1)[-1])[:60]
    name = Path(os.path.realpath(repo)).name
    key = f"free-llm:{name}:{eid}"
    return {"id": "free-llm-" + hashlib.sha256(key.encode()).hexdigest()[:12],
            "ts": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "host": "mac", "source": "free-llm",
            "key": key, "role": "무료하네스",
            "text": f"무료하네스 {name} {eid} {title}: {first}" + (" (잘림)" if truncated else ""),
            "server": "mac"}


def _load_seen() -> dict[str, list[str]]:
    try:
        return json.loads(SEEN.read_text())
    except (OSError, ValueError):
        return {}


def repos() -> list[Path]:
    if not SESSION_REPOS.exists():
        return []
    out = []
    for line in SESSION_REPOS.read_text().splitlines():
        p = Path(line.strip())
        if line.strip() and p.is_dir() and p not in out:
            out.append(p)
    return out


def scan_once(repo_list: list[Path] | None = None, alerts: Path | None = None) -> list[dict]:
    """Alert on entry ids not seen before. The first scan of a repo marks existing ids as seen."""
    alerts = alerts or ALERTS
    seen = _load_seen()
    sent = []
    for repo in repo_list if repo_list is not None else repos():
        key = os.path.realpath(repo)
        try:
            found = entries(read_capped(repo))
        except Refused as e:
            _log(f"refused {repo}: {e}")
            continue
        known = set(seen.get(key, []))
        first_scan = key not in seen
        for eid, body, trunc in found:
            if eid in known:
                continue  # edits to an old entry never alert
            known.add(eid)
            if first_scan and os.environ.get("FLH_RELAY_ALERT_EXISTING") != "1":
                continue
            a = alert_for(repo, eid, body, trunc)
            alerts.parent.mkdir(parents=True, exist_ok=True)
            with alerts.open("a", encoding="utf-8") as f:
                f.write(json.dumps(a, ensure_ascii=False) + "\n")
            sent.append(a)
        seen[key] = sorted(known)
    SEEN.parent.mkdir(parents=True, exist_ok=True)
    SEEN.write_text(json.dumps(seen))
    return sent


REPLY_HEADER = re.compile(r"^## \[(C-\d{1,5})\]", re.M)


def reply(repo: Path, eid: str, text: str) -> str:
    """Append a controller entry `## [C-nnn] re: F-xxx` (eid "new" = a new job, not a reply)."""
    if eid != "new" and not re.fullmatch(r"F-\d{1,5}", eid):
        raise SystemExit(f"bad entry id: {eid} (use F-nnn or new)")
    cid = f"C-{max_reply_number(repo) + 1:03d}"
    fd = _open_in_repo(repo, FROM_CONTROLLER, os.O_WRONLY | os.O_APPEND | os.O_CREAT, create_dirs=True)
    with os.fdopen(fd, "a") as f:
        if os.fstat(f.fileno()).st_size == 0:
            f.write(FROM_TEMPLATE)
        ref = "new job" if eid == "new" else f"re: {eid}"
        f.write(f"\n## [{cid}] {ref} ({time.strftime('%Y-%m-%d %H:%M')})\nstatus: open\n{text.strip()}\n")
    return cid


def ensure_mailbox(repo: Path) -> None:
    """Create the two mailbox files if missing (called by the launcher, outside the sandbox)."""
    for rel, tpl in ((TO_CONTROLLER, TO_TEMPLATE), (FROM_CONTROLLER, FROM_TEMPLATE)):
        try:
            fd = _open_in_repo(repo, rel, os.O_WRONLY | os.O_CREAT | os.O_EXCL, create_dirs=True)
        except FileExistsError:
            continue
        with os.fdopen(fd, "w") as f:
            f.write(tpl)
    # baseline the repo now, so the first entry the session writes is "new" even if it lands
    # before the relay's first poll of this repo
    seen = _load_seen()
    if os.path.realpath(repo) not in seen:
        seen[os.path.realpath(repo)] = sorted(e[0] for e in entries(read_capped(repo)))
        SEEN.parent.mkdir(parents=True, exist_ok=True)
        SEEN.write_text(json.dumps(seen))
    lines = SESSION_REPOS.read_text().splitlines() if SESSION_REPOS.exists() else []
    real = os.path.realpath(repo)
    if real not in lines:
        SESSION_REPOS.parent.mkdir(parents=True, exist_ok=True)
        with SESSION_REPOS.open("a") as f:
            f.write(real + "\n")


def _log(msg: str) -> None:
    LOG.parent.mkdir(exist_ok=True)
    with LOG.open("a") as f:
        f.write(f"{time.strftime('%F %T')} {msg}\n")


def _running() -> int | None:
    try:
        pid = int(PID.read_text())
        os.kill(pid, 0)
        return pid
    except (OSError, ValueError):
        return None


def loop() -> None:
    PID.write_text(str(os.getpid()))
    _log("relay started")
    while True:
        try:
            for a in scan_once():
                _log(f"alert {a['key']}")
        except Exception as e:  # keep relaying; log and continue
            _log(f"scan error: {e!r}")
        time.sleep(POLL_S)


def main(argv: list[str]) -> int:
    cmd = argv[0] if argv else "status"
    if cmd == "start":
        if _running():
            print(f"relay already running (pid {_running()})")
            return 0
        if os.fork() == 0:
            os.setsid()
            sys.stdout = sys.stderr = open(os.devnull, "w")
            loop()
        time.sleep(0.5)
        print(f"relay running (pid {_running()}), watching {len(repos())} repo(s)")
        return 0
    if cmd == "stop":
        pid = _running()
        if pid:
            os.kill(pid, signal.SIGTERM)
            PID.unlink(missing_ok=True)
            print("relay stopped")
        else:
            print("relay not running")
        return 0
    if cmd == "status":
        pid = _running()
        print(f"relay {'running (pid %d)' % pid if pid else 'stopped'}; repos: {[str(r) for r in repos()]}")
        return 0
    if cmd == "once":
        print(json.dumps(scan_once(), ensure_ascii=False))
        return 0
    if cmd == "reply" and len(argv) == 4:
        print("posted", reply(Path(argv[1]).expanduser(), argv[2], argv[3]))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
