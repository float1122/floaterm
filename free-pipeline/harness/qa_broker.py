"""QA browser broker for the free session (runs OUTSIDE the sandbox).

The sandboxed session cannot start Chrome, so it drops a JSON request into
REPO/.qa/requests/<id>.json (session/qa-browser.py does this) and waits for
REPO/.qa/results/<id>.json. This broker serves each request with a NEW headless Chrome:
fresh --user-data-dir in a temp dir (deleted afterwards), DevTools on a random 127.0.0.1 port,
never an existing Chrome, never the user's profile, never port 9222.

Only file:// pages inside the repo are served (no http: there is no dev server, and an http page
could make the broker browse local services). Per request the repo tree is copied (fd-relative walk,
O_NOFOLLOW on every step, regular single-link files only, capped; .git .qa node_modules artifacts
skipped) into a private temp dir owned by the broker, Chrome loads the page from that copy, and the
copy is deleted afterwards. So a symlink planted after the URL check cannot point Chrome elsewhere.

Outside network is blocked three ways:
  1. CDP Fetch at the browser target pauses EVERY request (all tabs, frames, workers); anything that
     is not file:// under the private copy (or data:/blob:/about:blank) is failed with
     BlockedByClient and reported in `blocked`.
  2. --host-resolver-rules maps every host except 127.0.0.1/localhost to NOTFOUND.
  3. --proxy-server=127.0.0.1:9 (a dead port) with loopback NOT bypassed, so sockets the Fetch
     domain does not see (WebSocket) die too, including ones to local services.
`eval` steps run in the page only, so they see what the page sees: the copy, nothing else.

Results are written like harness/relay.py: fd-relative, temp name then rename into place.

  python -m harness.qa_broker serve REPO --watch-pid PID   (start-free-claude.sh runs this)
  python -m harness.qa_broker once REPO                     (serve pending requests, then exit)
"""
from __future__ import annotations

import base64
import json
import os
import re
import secrets
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import urllib.parse
from pathlib import Path

from harness.paths import DATA_DIR, ROOT
from harness.relay import Refused
from harness.repo_id import repo_id

CHROME = os.environ.get("FLH_CHROME", "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
QA = ".qa"
LOG = ROOT / "logs" / "qa-broker.log"
ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
MAX_REQUEST = 64 * 1024
MAX_STEPS = 20
MAX_WAIT_MS = 10_000
REQUEST_DEADLINE_S = 90
LOAD_TIMEOUT_S = 15
EVAL_TIMEOUT_MS = 5_000
MAX_VIEWPORT = (2560, 2560)
MIN_VIEWPORT = (200, 150)
MAX_SHOT_BYTES = 8 * 1024 * 1024
MAX_EVAL_CHARS = 4000
MAX_LIST = 100        # console / errors / blocked entries kept
MAX_TEXT = 500        # chars per entry
MAX_PENDING = 10      # requests served per scan; older extras get an error result
POLL_S = 0.3
PID_CHECK_S = 2
COPY_SKIP = {".git", QA, "node_modules", "artifacts"}   # never copied into the private snapshot
COPY_MAX_FILES = 5000
COPY_MAX_BYTES = 200 * 1024 * 1024
COPY_MAX_DEPTH = 24
KEYS = {"Enter": 13, "Escape": 27, "Tab": 9, "Backspace": 8, " ": 32, "Space": 32,
        "ArrowLeft": 37, "ArrowUp": 38, "ArrowRight": 39, "ArrowDown": 40}


# ---------------------------------------------------------------- files (relay-style, fd-relative)

def _dir_fd(repo: Path, parts: tuple[str, ...], create: bool = False) -> int:
    fd = os.open(os.path.realpath(repo), os.O_RDONLY | os.O_DIRECTORY)
    for part in parts:
        try:
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        except FileNotFoundError:
            if not create:
                os.close(fd)
                raise
            os.mkdir(part, 0o755, dir_fd=fd)
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
        except OSError as e:  # ELOOP / ENOTDIR: symlink or file where a dir should be
            os.close(fd)
            raise Refused(f"{part}: {e.strerror}") from None
        os.close(fd)
        fd = nxt
    return fd


def _read_request(dfd: int, name: str) -> bytes:
    pre = os.stat(name, dir_fd=dfd, follow_symlinks=False)
    if not stat.S_ISREG(pre.st_mode):
        raise Refused(f"{name}: not a regular file")
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY, dir_fd=dfd)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise Refused(f"{name}: not a single-link regular file")
        if st.st_size > MAX_REQUEST:
            raise Refused(f"{name}: request larger than {MAX_REQUEST} bytes")
        return os.read(fd, MAX_REQUEST)
    finally:
        os.close(fd)


def _write_atomic(repo: Path, sub: str, name: str, data: bytes) -> Path:
    """Write REPO/.qa/<sub>/<name> via a temp file + rename inside the same dir fd."""
    dfd = _dir_fd(repo, (QA, sub), create=True)
    try:
        tmp = f".{name}.{secrets.token_hex(4)}.tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644, dir_fd=dfd)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.rename(tmp, name, src_dir_fd=dfd, dst_dir_fd=dfd)  # replaces a planted symlink, never follows it
    finally:
        os.close(dfd)
    return Path(os.path.realpath(repo)) / QA / sub / name


# ---------------------------------------------------------------- URL policy

def _in_repo(path: str, repo: Path) -> bool:
    root = os.path.realpath(repo)
    real = os.path.realpath(path)
    return real == root or real.startswith(root + os.sep)


def _file_path(url: str) -> str | None:
    u = urllib.parse.urlsplit(url)
    if u.scheme != "file" or u.netloc not in ("", "localhost"):
        return None
    return urllib.parse.unquote(u.path)


def validate_url(url: str, repo: Path) -> str:
    """Main page URL: file:// of an existing file inside the repo (nothing else).
    Returns the normalized URL or raises ValueError."""
    if not isinstance(url, str) or len(url) > 2000 or any(c in url for c in "\x00\r\n\t"):
        raise ValueError("bad url")
    path = _file_path(url)
    if path is None:
        raise ValueError(f"only file://<repo>/... pages are allowed: {url}")
    if not _in_repo(path, repo):
        raise ValueError(f"file outside the repo: {url}")
    real = os.path.realpath(path)
    if not os.path.isfile(real):
        raise ValueError(f"no such file in the repo: {url}")
    frag = urllib.parse.urlsplit(url)
    return urllib.parse.urlunsplit(("file", "", urllib.parse.quote(real), frag.query, frag.fragment))


def request_allowed(url: str, root: Path) -> bool:
    """Policy for every request the page makes (Fetch.requestPaused): file:// under root only."""
    if url.startswith(("data:", "blob:", "about:blank")):
        return True
    path = _file_path(url)
    return path is not None and _in_repo(path, root)


# ---------------------------------------------------------------- private snapshot of the repo

def _copy_file(sfd: int, name: str, dfd: int, budget: list[int]) -> bool:
    try:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_NOCTTY, dir_fd=sfd)
    except OSError:  # symlink (ELOOP), vanished, unreadable
        return False
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            return False
        if budget[0] <= 0 or st.st_size > budget[1]:
            raise Refused(f"repo too big to copy (max {COPY_MAX_FILES} files, {COPY_MAX_BYTES} bytes)")
        out = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=dfd)
        with os.fdopen(out, "wb") as f:
            left = st.st_size  # copy at most the size seen at open time
            while left > 0:
                chunk = os.read(fd, min(left, 1 << 20))
                if not chunk:
                    break
                f.write(chunk)
                left -= len(chunk)
        budget[0] -= 1
        budget[1] -= st.st_size
        return True
    finally:
        os.close(fd)


def _copy_dir(sfd: int, dfd: int, depth: int, budget: list[int]) -> None:
    if depth > COPY_MAX_DEPTH:
        return
    for name in sorted(os.listdir(sfd)):
        if depth == 0 and name in COPY_SKIP or name in (".git", "node_modules"):
            continue
        try:
            st = os.stat(name, dir_fd=sfd, follow_symlinks=False)
        except OSError:
            continue
        if stat.S_ISDIR(st.st_mode):
            try:
                child = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=sfd)
            except OSError:  # swapped for a symlink after lstat
                continue
            try:
                os.mkdir(name, 0o700, dir_fd=dfd)
                dchild = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=dfd)
                try:
                    _copy_dir(child, dchild, depth + 1, budget)
                finally:
                    os.close(dchild)
            finally:
                os.close(child)
        elif stat.S_ISREG(st.st_mode):
            _copy_file(sfd, name, dfd, budget)
        # symlinks, FIFOs, sockets, devices: never copied


def snapshot(repo: Path) -> Path:
    """Copy the repo tree into a new broker-owned temp dir (0700). Caller deletes it."""
    dest = Path(os.path.realpath(tempfile.mkdtemp(prefix="flh-qa-src-")))
    try:
        sfd = os.open(os.path.realpath(repo), os.O_RDONLY | os.O_DIRECTORY)
        dfd = os.open(dest, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            _copy_dir(sfd, dfd, 0, [COPY_MAX_FILES, COPY_MAX_BYTES])
        finally:
            os.close(sfd)
            os.close(dfd)
    except BaseException:
        shutil.rmtree(dest, ignore_errors=True)
        raise
    return dest


def page_in_snapshot(url: str, repo: Path, snap: Path) -> str:
    """Map a validated repo file:// URL to the same file in the snapshot (must have been copied)."""
    u = urllib.parse.urlsplit(url)
    rel = os.path.relpath(urllib.parse.unquote(u.path), os.path.realpath(repo))
    target = snap / rel
    if rel.startswith("..") or not target.is_file() or target.is_symlink():
        raise ValueError(f"page not copied (symlink, hard link or skipped dir): {rel}")
    return urllib.parse.urlunsplit(("file", "", urllib.parse.quote(str(target)), u.query, u.fragment))


def parse_request(raw: bytes, repo: Path) -> dict:
    req = json.loads(raw.decode("utf-8"))
    if not isinstance(req, dict):
        raise ValueError("request must be a JSON object")
    url = validate_url(req.get("url"), repo)
    vw = req.get("viewport") or [1280, 800]
    if not (isinstance(vw, list) and len(vw) == 2 and all(isinstance(x, int) for x in vw)):
        raise ValueError("viewport must be [width, height]")
    vw = [max(MIN_VIEWPORT[i], min(MAX_VIEWPORT[i], vw[i])) for i in range(2)]
    steps = req.get("steps") or []
    if not isinstance(steps, list) or len(steps) > MAX_STEPS:
        raise ValueError(f"steps must be a list of at most {MAX_STEPS}")
    clean = []
    for s in steps:
        if not (isinstance(s, dict) and len(s) == 1):
            raise ValueError(f"bad step: {s!r}")
        (k, v), = s.items()
        if k in ("click", "press", "eval") and isinstance(v, str) and 0 < len(v) <= 4000:
            clean.append({k: v})
        elif k == "wait_ms" and isinstance(v, int) and 0 <= v <= MAX_WAIT_MS:
            clean.append({k: v})
        else:
            raise ValueError(f"bad step: {s!r}")
    return {"url": url, "viewport": vw, "steps": clean, "screenshot": req.get("screenshot", True) is not False}


# ---------------------------------------------------------------- minimal CDP websocket client

class CDP:
    """Tiny RFC 6455 client (text frames, client masking) — stdlib only."""

    def __init__(self, port: int, path: str, timeout: float = 10):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=timeout)
        key = base64.b64encode(os.urandom(16)).decode()
        self.sock.sendall((f"GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nUpgrade: websocket\r\n"
                           f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(4096)
            if not chunk:
                raise ConnectionError("devtools closed during handshake")
            head += chunk
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            raise ConnectionError("devtools handshake refused")
        self.buf = head.split(b"\r\n\r\n", 1)[1]
        self.next_id = 0
        self.events: list[dict] = []

    def _recv_exact(self, n: int) -> bytes:
        while len(self.buf) < n:
            chunk = self.sock.recv(1 << 16)
            if not chunk:
                raise ConnectionError("devtools closed")
            self.buf += chunk
        out, self.buf = self.buf[:n], self.buf[n:]
        return out

    def _send_frame(self, data: bytes, op: int = 1) -> None:
        mask = os.urandom(4)
        n = len(data)
        head = bytes([0x80 | op])
        if n < 126:
            head += bytes([0x80 | n])
        elif n < 65536:
            head += bytes([0x80 | 126]) + struct.pack(">H", n)
        else:
            head += bytes([0x80 | 127]) + struct.pack(">Q", n)
        self.sock.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def recv(self, timeout: float) -> dict | None:
        self.sock.settimeout(max(timeout, 0.01))
        msg = b""
        try:
            while True:
                b1, b2 = self._recv_exact(2)
                n = b2 & 0x7F
                if n == 126:
                    n = struct.unpack(">H", self._recv_exact(2))[0]
                elif n == 127:
                    n = struct.unpack(">Q", self._recv_exact(8))[0]
                payload = self._recv_exact(n)
                op = b1 & 0x0F
                if op == 8:
                    raise ConnectionError("devtools closed")
                if op == 9:
                    self._send_frame(payload, 10)
                    continue
                if op in (0, 1, 2):
                    msg += payload
                    if b1 & 0x80:
                        return json.loads(msg)
        except (socket.timeout, TimeoutError):
            if msg:
                raise ConnectionError("partial frame") from None
            return None

    def send(self, method: str, params: dict | None = None, session: str | None = None) -> int:
        self.next_id += 1
        m = {"id": self.next_id, "method": method, "params": params or {}}
        if session:
            m["sessionId"] = session
        self._send_frame(json.dumps(m).encode())
        return self.next_id

    def call(self, method: str, params: dict | None = None, session: str | None = None, timeout: float = 10,
             on_event=None) -> dict:
        mid = self.send(method, params, session)
        end = time.time() + timeout
        while time.time() < end:
            m = self.recv(end - time.time())
            if m is None:
                continue
            if m.get("id") == mid:
                if "error" in m:
                    raise RuntimeError(f"{method}: {m['error'].get('message')}")
                return m.get("result", {})
            if on_event:
                on_event(m)
        raise TimeoutError(f"{method} timed out")

    def close(self) -> None:
        try:
            self.sock.close()
        except OSError:
            pass


# ---------------------------------------------------------------- one request, one fresh Chrome

def _clip(s, n=MAX_TEXT) -> str:
    s = str(s)
    return s if len(s) <= n else s[:n] + "…"


def _push(lst: list, item) -> None:
    if len(lst) < MAX_LIST:
        lst.append(item)


def _chrome_args(profile: str) -> list[str]:
    return [CHROME, "--headless=new", f"--user-data-dir={profile}",
            "--remote-debugging-address=127.0.0.1", "--remote-debugging-port=0",
            "--no-first-run", "--no-default-browser-check", "--disable-sync", "--disable-extensions",
            "--disable-component-extensions-with-background-pages", "--disable-background-networking",
            "--disable-component-update", "--disable-default-apps", "--disable-domain-reliability",
            "--disable-client-side-phishing-detection", "--metrics-recording-only", "--no-pings",
            "--disable-features=OptimizationHints,MediaRouter,Translate,AutofillServerCommunication",
            "--force-webrtc-ip-handling-policy=disable_non_proxied_udp", "--mute-audio", "--hide-scrollbars",
            "--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost",
            "--proxy-server=127.0.0.1:9", "--proxy-bypass-list=<-loopback>", "about:blank"]


def _wait_port(profile: str, proc: subprocess.Popen, timeout: float = 15) -> tuple[int, str]:
    end = time.time() + timeout
    f = os.path.join(profile, "DevToolsActivePort")
    while time.time() < end:
        if proc.poll() is not None:
            raise RuntimeError("chrome exited at start")
        try:
            port, path = Path(f).read_text().split()[:2]
            return int(port), path
        except (OSError, ValueError):
            time.sleep(0.1)
    raise TimeoutError("chrome did not open devtools")


def run_request(repo: Path, rid: str, req: dict) -> dict:
    """Serve one validated request (parse_request output). Always kills Chrome and removes its profile."""
    res = {"id": rid, "ok": False, "url": req["url"], "console": [], "page_errors": [], "blocked": [],
           "failed_requests": [], "dialogs": [], "steps": [], "screenshot": None, "error": None}
    deadline = time.time() + REQUEST_DEADLINE_S
    snap = None
    try:
        snap = snapshot(repo)
        page_url = page_in_snapshot(req["url"], repo, snap)
    except (Refused, OSError, ValueError) as e:
        if snap:
            shutil.rmtree(snap, ignore_errors=True)
        res["error"] = _clip(f"{type(e).__name__}: {e}")
        return res
    profile = tempfile.mkdtemp(prefix="flh-qa-")
    try:
        proc = subprocess.Popen(_chrome_args(profile), stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL, start_new_session=True)
    except OSError as e:  # Chrome missing or not executable: report it, never leak the snapshot
        shutil.rmtree(profile, ignore_errors=True)
        shutil.rmtree(snap, ignore_errors=True)
        res["error"] = _clip(f"cannot start chrome: {type(e).__name__}: {e}")
        return res
    cdp = None
    try:
        port, path = _wait_port(profile, proc)
        cdp = CDP(port, path)
        page = {"session": None, "loaded": False}

        def on_event(m: dict) -> None:
            meth, p = m.get("method"), m.get("params", {})
            if meth == "Fetch.requestPaused":
                url = p["request"]["url"]
                if request_allowed(url, snap):
                    cdp.send("Fetch.continueRequest", {"requestId": p["requestId"]})
                else:
                    _push(res["blocked"], {"url": _clip(_unsnap(url, snap, repo), 300), "type": p.get("resourceType")})
                    cdp.send("Fetch.failRequest", {"requestId": p["requestId"], "errorReason": "BlockedByClient"})
            elif m.get("sessionId") != page["session"]:
                return
            elif meth == "Runtime.consoleAPICalled":
                text = " ".join(_clip(a.get("value", a.get("description", a.get("type")))) for a in p.get("args", []))
                _push(res["console"], {"type": p.get("type"), "text": _clip(text)})
            elif meth == "Runtime.exceptionThrown":
                d = p.get("exceptionDetails", {})
                _push(res["page_errors"], _clip(_unsnap(d.get("exception", {}).get("description") or d.get("text"), snap, repo)))
            elif meth == "Log.entryAdded":
                e = p.get("entry", {})
                if e.get("level") == "error" and "ERR_BLOCKED_BY_CLIENT" not in str(e.get("text")):
                    _push(res["console"], {"type": "log-error", "text": _clip(e.get("text"))})
            elif meth == "Network.loadingFailed" and not str(p.get("errorText")).startswith("net::ERR_BLOCKED_BY_CLIENT"):
                _push(res["failed_requests"], {"error": p.get("errorText"), "type": p.get("type")})
            elif meth == "Page.javascriptDialogOpening":
                _push(res["dialogs"], _clip(p.get("message")))
                cdp.send("Page.handleJavaScriptDialog", {"accept": True}, page["session"])
            elif meth == "Page.loadEventFired":
                page["loaded"] = True

        call = lambda meth, params=None, s=None, t=10: cdp.call(meth, params, s, t, on_event)
        # browser-wide: pause every request of every target before it leaves Chrome
        call("Fetch.enable", {"patterns": [{"urlPattern": "*", "requestStage": "Request"}]})
        call("Browser.setDownloadBehavior", {"behavior": "deny"})
        tid = call("Target.createTarget", {"url": "about:blank"})["targetId"]
        sid = call("Target.attachToTarget", {"targetId": tid, "flatten": True})["sessionId"]
        page["session"] = sid
        for dom in ("Page.enable", "Runtime.enable", "Log.enable", "Network.enable"):
            call(dom, None, sid)
        w, h = req["viewport"]
        call("Emulation.setDeviceMetricsOverride", {"width": w, "height": h, "deviceScaleFactor": 1, "mobile": False}, sid)
        nav = call("Page.navigate", {"url": page_url}, sid, LOAD_TIMEOUT_S)
        if nav.get("errorText"):
            raise RuntimeError(f"navigation failed: {nav['errorText']}")
        _pump(cdp, on_event, min(time.time() + LOAD_TIMEOUT_S, deadline), until=lambda: page["loaded"])
        if not page["loaded"]:
            res["steps"].append({"note": "load event not seen within timeout; continuing"})
        for step in req["steps"]:
            if time.time() > deadline:
                raise TimeoutError("request deadline")
            res["steps"].append(_do_step(step, call, cdp, on_event, sid, deadline))
        _pump(cdp, on_event, time.time() + 0.3)
        if req["screenshot"]:
            data = base64.b64decode(call("Page.captureScreenshot", {"format": "png"}, sid, 20)["data"])
            if len(data) > MAX_SHOT_BYTES:
                res["error"] = f"screenshot over {MAX_SHOT_BYTES} bytes, not saved"
            else:
                res["screenshot"] = str(_write_atomic(repo, "shots", f"{rid}.png", data))
        _pump(cdp, on_event, time.time() + 0.2)
        res["ok"] = res["error"] is None
    except Exception as e:  # report to the session; broker keeps running
        res["error"] = _clip(f"{type(e).__name__}: {e}")
    finally:
        if cdp:
            cdp.close()
        _kill(proc)
        shutil.rmtree(profile, ignore_errors=True)
        shutil.rmtree(snap, ignore_errors=True)
    return res


def _unsnap(text, snap: Path, repo: Path) -> str:
    """Show repo paths, not snapshot paths, in what goes back to the session."""
    return str(text).replace(str(snap), os.path.realpath(repo))


def _pump(cdp: CDP, on_event, until_ts: float, until=lambda: False) -> None:
    while time.time() < until_ts and not until():
        m = cdp.recv(min(0.2, max(until_ts - time.time(), 0.01)))
        if m is not None and "method" in m:
            on_event(m)


def _do_step(step: dict, call, cdp: CDP, on_event, sid: str, deadline: float) -> dict:
    (k, v), = step.items()
    out: dict = {k: _clip(v, 200) if isinstance(v, str) else v, "ok": True}
    if k == "wait_ms":
        _pump(cdp, on_event, min(time.time() + v / 1000, deadline))
    elif k == "click":
        js = ("(() => { const e = document.querySelector(%s); if (!e) return null; e.scrollIntoView({block:'center'});"
              " const r = e.getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()") % json.dumps(v)
        r = call("Runtime.evaluate", {"expression": js, "returnByValue": True}, sid)
        xy = r.get("result", {}).get("value")
        if not xy:
            return {**out, "ok": False, "error": "no element matches"}
        for typ in ("mouseMoved", "mousePressed", "mouseReleased"):
            call("Input.dispatchMouseEvent", {"type": typ, "x": xy[0], "y": xy[1], "button": "left", "clickCount": 1}, sid)
    elif k == "press":
        code = KEYS.get(v, ord(v.upper()) if len(v) == 1 else 0)
        key = " " if v == "Space" else v
        text = key if len(key) == 1 else ("\r" if v == "Enter" else "")
        call("Input.dispatchKeyEvent", {"type": "keyDown", "key": key, "windowsVirtualKeyCode": code, "text": text}, sid)
        call("Input.dispatchKeyEvent", {"type": "keyUp", "key": key, "windowsVirtualKeyCode": code}, sid)
    elif k == "eval":
        r = call("Runtime.evaluate", {"expression": v, "returnByValue": True, "awaitPromise": True,
                                      "timeout": EVAL_TIMEOUT_MS}, sid, EVAL_TIMEOUT_MS / 1000 + 5)
        if "exceptionDetails" in r:
            d = r["exceptionDetails"]
            return {**out, "ok": False, "error": _clip(d.get("exception", {}).get("description") or d.get("text"))}
        val = r.get("result", {})
        out["value"] = _clip(json.dumps(val.get("value"), ensure_ascii=False) if "value" in val
                             else val.get("description", val.get("type")), MAX_EVAL_CHARS)
    return out


def _kill(proc: subprocess.Popen) -> None:
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(proc.pid, sig)
        except (ProcessLookupError, PermissionError):
            return
        try:
            proc.wait(3)
            return
        except subprocess.TimeoutExpired:
            continue


# ---------------------------------------------------------------- serving loop

def serve_once(repo: Path) -> list[dict]:
    """Serve pending REPO/.qa/requests/*.json; each request file is removed once taken."""
    try:
        dfd = _dir_fd(repo, (QA, "requests"))
    except FileNotFoundError:
        return []
    try:
        names = sorted(n for n in os.listdir(dfd) if n.endswith(".json") and not n.startswith("."))
        taken = []
        for name in names:
            rid = name[:-5]
            try:
                raw = None if not ID_RE.match(rid) else _read_request(dfd, name)
            except (Refused, OSError) as e:
                raw, err = None, str(e)
            else:
                err = "bad request id" if raw is None else None
            try:
                os.unlink(name, dir_fd=dfd)
            except OSError:
                pass
            if ID_RE.match(rid):
                taken.append((rid, raw, err))
    finally:
        os.close(dfd)
    out = []
    for i, (rid, raw, err) in enumerate(taken):
        if err is None and i >= MAX_PENDING:
            err = "too many pending requests"
        if err is None:
            try:
                req = parse_request(raw, repo)
            except (ValueError, UnicodeDecodeError, RecursionError) as e:
                err = f"rejected: {type(e).__name__}" if isinstance(e, RecursionError) else f"rejected: {e}"
        if err is None:
            try:
                res = run_request(repo, rid, req)
            except Exception as e:  # one bad request must not drop the rest of the (already unlinked) batch
                res = {"id": rid, "ok": False, "error": _clip(f"{type(e).__name__}: {e}")}
        else:
            res = {"id": rid, "ok": False, "error": _clip(err)}
        _log(f"{Path(os.path.realpath(repo)).name} {rid} ok={res['ok']} blocked={len(res.get('blocked', []))} "
             f"err={res.get('error')}")
        try:
            _write_atomic(repo, "results", f"{rid}.json", json.dumps(res, ensure_ascii=False, indent=1).encode())
        except (Refused, OSError) as e:
            _log(f"cannot write result {rid}: {e}")
        out.append(res)
    return out


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    # an exited session not yet reaped by its parent is a zombie: treat it as gone
    st = subprocess.run(["/bin/ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
    return bool(st) and not st.startswith("Z")


def pids_file(repo: Path) -> Path:
    return DATA_DIR / f"qa-broker-{repo_id(repo)}.pids"


def serve(repo: Path, watch_pid: int) -> None:
    """Serve until every session pid registered for this repo has exited."""
    pf = pids_file(repo)
    _log(f"broker started for {os.path.realpath(repo)} (watching {watch_pid})")
    next_check, alive = 0.0, True
    while True:
        try:
            pids = [int(x) for x in pf.read_text().split()] if pf.exists() else [watch_pid]
        except ValueError:
            pids = [watch_pid]
        if time.time() >= next_check:
            next_check = time.time() + PID_CHECK_S
            alive = any(_alive(p) for p in pids)
        if not alive:
            pf.unlink(missing_ok=True)
            _log(f"broker stopped for {os.path.realpath(repo)}: session exited")
            return
        try:
            serve_once(repo)
        except Refused as e:
            _log(f"refused: {e}")
        except Exception as e:  # keep serving
            _log(f"serve error: {e!r}")
        time.sleep(POLL_S)


def _log(msg: str) -> None:
    LOG.parent.mkdir(exist_ok=True)
    with LOG.open("a") as f:
        f.write(f"{time.strftime('%F %T')} {msg}\n")


def main(argv: list[str]) -> int:
    if len(argv) == 4 and argv[0] == "serve" and argv[2] == "--watch-pid":
        serve(Path(argv[1]).expanduser(), int(argv[3]))
        return 0
    if len(argv) == 2 and argv[0] == "once":
        print(json.dumps(serve_once(Path(argv[1]).expanduser()), ensure_ascii=False, indent=1))
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
