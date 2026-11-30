"""Measuring pass-through proxy: Claude Code -> this (127.0.0.1:3002) -> router (3001).

Logs, per /v1/messages request, how big Claude Code's system prompt, tool definitions and
message history are (characters and a ~4 chars/token estimate), plus which model the router
used. Bodies themselves are not stored. Run: python -m harness.measure_proxy [--port 3002]
"""
from __future__ import annotations

import argparse
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

import httpx

from harness.paths import BASE_URL, ROOT

LOG = ROOT / "logs" / "measure.jsonl"
HOP = {"host", "content-length", "transfer-encoding", "connection", "accept-encoding"}
# Only what Claude Code needs; never the router's /api/* admin surface.
ALLOWED_PATHS = ("/v1/messages", "/v1/messages/count_tokens", "/v1/models")
PORT = 3002


def allowed_host(host: str | None, port: int) -> bool:
    """DNS-rebinding guard: the Host header must name loopback on our own port."""
    return host in (f"127.0.0.1:{port}", f"localhost:{port}")


def allowed_path(path: str) -> bool:
    base = path.split("?", 1)[0]
    return base in ALLOWED_PATHS
_lock = threading.Lock()


def _chars(obj) -> int:
    return len(json.dumps(obj, ensure_ascii=False)) if obj is not None else 0


def summarize(body: dict) -> dict:
    tools = body.get("tools") or []
    return {
        "model": body.get("model"),
        "stream": bool(body.get("stream")),
        "system_chars": _chars(body.get("system")),
        "tools_n": len(tools),
        "tools_chars": _chars(tools),
        "tool_names": [t.get("name") for t in tools][:60],
        "messages_n": len(body.get("messages") or []),
        "messages_chars": _chars(body.get("messages")),
        "max_tokens": body.get("max_tokens"),
    }


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):  # quiet
        pass

    def _reject(self, code: int, why: str) -> None:
        self.send_response(code)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(why.encode())

    def _forward(self, method: str) -> None:
        if not allowed_host(self.headers.get("Host"), self.server.server_port):
            return self._reject(421, "bad host")
        if not allowed_path(self.path):
            return self._reject(404, "not forwarded")
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length) if length else b""
        rec: dict = {"t": time.strftime("%Y-%m-%dT%H:%M:%S"), "path": self.path, "method": method}
        if self.path.startswith("/v1/messages") and raw:
            dump = os.environ.get("FLH_MEASURE_DUMP")  # debug: keep the last request body
            if dump:
                Path(dump).write_bytes(raw)
            try:
                rec.update(summarize(json.loads(raw)))
            except ValueError:
                pass
        headers = {k: v for k, v in self.headers.items() if k.lower() not in HOP}
        with httpx.Client(timeout=httpx.Timeout(600, connect=10)) as client:
            with client.stream(method, BASE_URL + self.path, content=raw, headers=headers) as up:
                self.send_response(up.status_code)
                for k, v in up.headers.items():
                    if k.lower() not in HOP:
                        self.send_header(k, v)
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for chunk in up.iter_raw():
                    self.wfile.write(f"{len(chunk):X}\r\n".encode() + chunk + b"\r\n")
                    self.wfile.flush()
                self.wfile.write(b"0\r\n\r\n")
                rec.update(status=up.status_code, routed=up.headers.get("x-routed-via"),
                           trail=up.headers.get("x-fallback-trail"))
        if "system_chars" in rec:
            rec["est_prompt_tokens"] = (rec["system_chars"] + rec["tools_chars"] + rec["messages_chars"]) // 4
        with _lock, LOG.open("a") as f:
            f.write(json.dumps(rec, ensure_ascii=False) + "\n")

    def do_POST(self):
        self._forward("POST")

    def do_GET(self):
        self._forward("GET")


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, default=3002)
    args = ap.parse_args()
    LOG.parent.mkdir(exist_ok=True)
    ThreadingHTTPServer(("127.0.0.1", args.port), Handler).serve_forever()


if __name__ == "__main__":
    main()
