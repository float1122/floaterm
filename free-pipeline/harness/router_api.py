"""Small client for the local FreeLLMAPI admin API (127.0.0.1 only).

The declarative config sets the global fallback table; the router actually routes on the
active profile's chain, so after every boot we reset the active profile to that table.
Credentials come from ~/.config/free-llm/freellmapi.env and are never printed.
"""
from __future__ import annotations

import json
import sqlite3
import sys
import urllib.error
import urllib.request

from harness.paths import BASE_URL, ROUTER_DB, ROUTER_ENV, read_env_file


def _call(method: str, path: str, token: str | None = None, body: dict | None = None, timeout: int = 30) -> dict:
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(BASE_URL + path, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read()
    except urllib.error.HTTPError as e:
        raise RuntimeError(f"{method} {path} -> HTTP {e.code}: {e.read()[:200]!r}") from None
    return json.loads(raw) if raw else {}


def login() -> str:
    env = read_env_file(ROUTER_ENV)
    out = _call("POST", "/api/auth/login", body={"email": env["ADMIN_EMAIL"], "password": env["ADMIN_PASSWORD"]})
    return out["token"]


def unified_key() -> str:
    """The router's own /v1 bearer key (local only). Read from its DB, never logged."""
    con = sqlite3.connect(f"file:{ROUTER_DB}?mode=ro", uri=True)
    try:
        row = con.execute("SELECT value FROM settings WHERE key = 'unified_api_key'").fetchone()
    finally:
        con.close()
    if not row:
        raise RuntimeError("router has no unified key yet (start it once)")
    return row[0]


def sync_active_profile(token: str) -> list[str]:
    """Copy the global fallback order into the active profile; return its enabled chain."""
    active = _call("GET", "/api/profiles/active", token)
    pid = active.get("id") or active.get("profile", {}).get("id") or active.get("activeProfileId")
    if pid is None:
        raise RuntimeError(f"no active profile in {sorted(active)}")
    _call("POST", f"/api/profiles/{pid}/reset", token, body={})
    rows = _call("GET", f"/api/profiles/{pid}/models", token)
    items = rows if isinstance(rows, list) else rows.get("models", [])
    enabled = sorted((r for r in items if r.get("enabled")), key=lambda r: r.get("priority", 0))
    return [f"{r.get('platform')}/{r.get('modelId') or r.get('model_id')}" for r in enabled]


def main() -> int:
    chain = sync_active_profile(login())
    print(f"active profile chain ({len(chain)}): {' > '.join(chain)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
