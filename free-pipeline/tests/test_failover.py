"""Integration: the top provider answers 429, the request must land on the next one, and the
router's persistent ledger must record both (failed attempt + cooldown + success row).

Runs a throwaway FreeLLMAPI instance (own port, DB and config in a temp dir) in front of two
fake OpenAI-compatible upstreams on localhost. No real provider is contacted.
"""
from __future__ import annotations

import json
import os
import secrets
import socket
import sqlite3
import subprocess
import threading
import time
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import pytest

from harness.paths import ROOT

SERVER = ROOT / "vendor" / "freellmapi" / "server"


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def fake_upstream(status: int, hits: list) -> ThreadingHTTPServer:
    class H(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_GET(self):  # model list / key validation
            body = json.dumps({"object": "list", "data": [{"id": "fake-model", "object": "model"}]}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.end_headers()
            self.wfile.write(body)

        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            hits.append(status)
            if status == 429:
                self.send_response(429); self.send_header("Content-Type", "application/json")
                self.send_header("Retry-After", "60"); self.end_headers()
                self.wfile.write(b'{"error":{"message":"rate limited","type":"rate_limit_error"}}')
                return
            body = {"id": "x", "object": "chat.completion", "created": 0, "model": "fake-model",
                    "choices": [{"index": 0, "finish_reason": "stop", "message": {"role": "assistant", "content": "hello from B"}}],
                    "usage": {"prompt_tokens": 5, "completion_tokens": 3, "total_tokens": 8}}
            raw = json.dumps(body).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)

    srv = ThreadingHTTPServer(("127.0.0.1", free_port()), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


@pytest.mark.skipif(not (SERVER / "dist" / "index.js").exists(), reason="router not built")
def test_429_on_top_provider_falls_over_and_ledger_records_it(tmp_path: Path):
    hits_a: list = []
    hits_b: list = []
    a, b = fake_upstream(429, hits_a), fake_upstream(200, hits_b)
    url_a = f"http://127.0.0.1:{a.server_port}/v1"
    url_b = f"http://127.0.0.1:{b.server_port}/v1"
    cfg = {
        "customProviders": [
            {"baseUrl": url_a, "apiKey": "k-a", "label": "A", "models": [{"model": "fake-model", "supportsTools": True}]},
            {"baseUrl": url_b, "apiKey": "k-b", "label": "B", "models": [{"model": "fake-model", "supportsTools": True}]},
        ],
        "fallback": [
            {"platform": "custom", "modelId": "fake-model", "endpoint": url_a, "priority": 1, "enabled": True},
            {"platform": "custom", "modelId": "fake-model", "endpoint": url_b, "priority": 2, "enabled": True},
        ],
        "routing": {"strategy": "priority"},
    }
    (tmp_path / "config.json").write_text(json.dumps(cfg))
    db = tmp_path / "router.db"
    port = free_port()
    env = {
        "PATH": os.environ["PATH"], "HOME": str(tmp_path), "NODE_ENV": "production",
        "HOST": "127.0.0.1", "PORT": str(port), "ENCRYPTION_KEY": secrets.token_hex(32),
        "FREEAPI_ENV_PATH": "/dev/null", "FREEAPI_CONFIG_PATH": str(tmp_path / "config.json"),
        "FREEAPI_DB_PATH": str(db), "CATALOG_SYNC_DISABLED": "1", "FREELLMAPI_UPDATE_CHECK": "off",
        "FREEAPI_PROXY_LOCAL_DESTINATIONS": "true", "COOLDOWN_PROBE_DISABLED": "1", "PROXY_RATE_LIMIT_RPM": "0",
    }
    proc = subprocess.Popen(["node", "dist/index.js"], cwd=SERVER, env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    try:
        for _ in range(80):
            try:
                urllib.request.urlopen(f"http://127.0.0.1:{port}/v1/models", timeout=1)
            except urllib.error.HTTPError:
                break  # 401 = listening
            except OSError:
                time.sleep(0.25)
                continue
            break
        con = sqlite3.connect(db)
        key = con.execute("SELECT value FROM settings WHERE key='unified_api_key'").fetchone()[0]
        # route on the global chain: point the active profile at the fallback table
        con.execute("DELETE FROM settings WHERE key='active_profile_id'")
        con.commit()
        con.close()
        req = urllib.request.Request(
            f"http://127.0.0.1:{port}/v1/chat/completions",
            data=json.dumps({"model": "auto", "messages": [{"role": "user", "content": "hi"}]}).encode(),
            headers={"Authorization": f"Bearer {key}", "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=60) as r:
            body = json.loads(r.read())
            trail = r.headers.get("X-Fallback-Trail") or ""
        assert body["choices"][0]["message"]["content"] == "hello from B"
        assert hits_a == [429] and hits_b == [200]
        assert "rate" in trail.lower() or "429" in trail
        rows, attempts, cooldowns = [], [], 0
        for _ in range(40):  # the router writes its ledger rows just after answering
            con = sqlite3.connect(db)
            rows = con.execute("SELECT status FROM requests ORDER BY id").fetchall()
            attempts = con.execute("SELECT outcome FROM request_attempts ORDER BY id").fetchall()
            cooldowns = con.execute("SELECT COUNT(*) FROM rate_limit_cooldowns").fetchone()[0]
            con.close()
            if rows and len(attempts) >= 2 and cooldowns:
                break
            time.sleep(0.1)
        assert ("success",) in rows
        assert len(attempts) >= 2
        assert cooldowns >= 1  # provider A benched in the persistent ledger
    finally:
        proc.terminate()
        proc.wait(timeout=10)
        a.shutdown(); b.shutdown()
