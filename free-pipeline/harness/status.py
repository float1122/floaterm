"""`status`: remaining free quota per provider/model, when it resets, and the current order.

Reads the router's own SQLite ledger read-only (requests, cooldowns, Cloudflare neurons;
it persists across restarts) and applies each provider's documented window from
providers.yaml. Also shows the Codex lane (shared ChatGPT quota, 5% stop line).

  python -m harness.status [--json]
"""
from __future__ import annotations

import json
import os
import sqlite3
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from zoneinfo import ZoneInfo

import yaml

from harness.paths import PROVIDERS_YAML, ROUTER_DB

# Optional extra lane: a script that prints one usage line (exit 0 open, 3 stopped). Off when unset.
CODEX_USAGE = Path(os.environ["FLH_CODEX_USAGE"]) if os.environ.get("FLH_CODEX_USAGE") else None
UTC = timezone.utc


def window(reset: str, now: datetime) -> tuple[datetime, datetime]:
    """(start, next_reset) of the provider's current quota window, both UTC."""
    if reset == "pacific-midnight":
        local = now.astimezone(ZoneInfo("America/Los_Angeles"))
        start = local.replace(hour=0, minute=0, second=0, microsecond=0)
        return start.astimezone(UTC), (start + timedelta(days=1)).astimezone(UTC)
    if reset == "rolling-hour":
        return now - timedelta(hours=1), now + timedelta(hours=1)
    start = now.replace(hour=0, minute=0, second=0, microsecond=0)
    return start, start + timedelta(days=1)


def _q(con: sqlite3.Connection, sql: str, args: tuple = ()) -> list[tuple]:
    try:
        return con.execute(sql, args).fetchall()
    except sqlite3.Error:
        return []


def usage(con, platform: str, model: str | None, since: datetime) -> dict:
    cond, args = "platform = ? AND created_at >= ?", [platform, since.strftime("%Y-%m-%d %H:%M:%S")]
    if model:
        cond += " AND model_id = ?"
        args.append(model)
    rows = _q(con, f"SELECT status, COUNT(*), SUM(input_tokens + output_tokens) FROM requests WHERE {cond} GROUP BY status", tuple(args))
    ok = sum(n for s, n, _ in rows if s == "success")
    err = sum(n for s, n, _ in rows if s != "success")
    tok = sum(t or 0 for _, _, t in rows)
    return {"ok": ok, "err": err, "tokens": tok}


def active_chain(con) -> list[tuple[str, str, int]]:
    return _q(con, """
        SELECT m.platform, m.model_id, pm.enabled FROM profile_models pm
        JOIN models m ON m.id = pm.model_db_id
        WHERE pm.profile_id = (SELECT CAST(value AS INTEGER) FROM settings WHERE key = 'active_profile_id')
          AND pm.enabled = 1
        ORDER BY pm.priority""")


def codex_lane() -> dict:
    if CODEX_USAGE is None:
        return {"state": "off", "line": "FLH_CODEX_USAGE not set"}
    if not CODEX_USAGE.exists():
        return {"state": "unknown", "line": f"{CODEX_USAGE} missing"}
    try:
        p = subprocess.run([str(CODEX_USAGE)], capture_output=True, text=True, timeout=30)
    except subprocess.TimeoutExpired:
        return {"state": "unknown", "line": "usage script timed out"}
    line = (p.stdout or p.stderr).strip().splitlines()
    state = {0: "open", 3: "stopped (<=5% left)"}.get(p.returncode, "unknown")
    return {"state": state, "line": " | ".join(line)}


def collect(now: datetime | None = None) -> dict:
    now = now or datetime.now(UTC)
    doc = yaml.safe_load(PROVIDERS_YAML.read_text())
    providers, chain = doc["providers"], doc["chain"]
    con = sqlite3.connect(f"file:{ROUTER_DB}?mode=ro", uri=True)
    try:
        cooldowns = {(p, m): datetime.fromtimestamp(ms / 1000, UTC)
                     for p, m, ms in _q(con, "SELECT platform, model_id, expires_at_ms FROM rate_limit_cooldowns")}
        models = []
        for e in chain:
            meta = providers.get(e["platform"], {})
            start, nxt = window(meta.get("reset", "utc-midnight"), now)
            u = usage(con, e["platform"], e["model"], start)
            rpd = (e.get("limits") or {}).get("rpd")
            cd = cooldowns.get((e["platform"], e["model"]))
            models.append({
                "platform": e["platform"], "model": e["model"], "enabled": e.get("enabled", True),
                "tool_test": e.get("tool_test"), "used_ok": u["ok"], "errors": u["err"], "tokens": u["tokens"],
                "rpd": rpd, "left": (rpd - u["ok"] - u["err"]) if rpd else None,
                "resets": nxt.isoformat(timespec="minutes"),
                "cooldown_until": cd.isoformat(timespec="minutes") if cd and cd > now else None,
            })
        pools = {}
        kilo = usage(con, "kilo", None, now - timedelta(hours=1))
        pools["kilo"] = {"used_last_hour": kilo["ok"] + kilo["err"], "limit_per_hour": 200}
        day = now.strftime("%Y-%m-%d")
        neurons = _q(con, "SELECT SUM(MAX(neurons, COALESCE(remote_neurons, 0))) FROM cloudflare_neuron_usage WHERE day = ?", (day,))
        used_n = round((neurons[0][0] or 0) if neurons else 0)
        pools["cloudflare"] = {"neurons_today": used_n, "limit": 10000, "router_cap": 9000, "left": 10000 - used_n}
        order = [f"{p}/{m}" for p, m, _ in active_chain(con)]
    finally:
        con.close()
    return {"at": now.isoformat(timespec="minutes"), "models": models, "pools": pools,
            "order": order, "codex": codex_lane()}


def render(s: dict) -> str:
    out = [f"free pool status  {s['at']} UTC", ""]
    out.append(f"{'model':<44} {'test':<8} {'used':>5} {'err':>4} {'RPD':>5} {'left':>5}  resets (UTC)      note")
    for m in s["models"]:
        note = "OFF" if not m["enabled"] else (f"cooldown to {m['cooldown_until'][11:16]}" if m["cooldown_until"] else "")
        rpd = m["rpd"] if m["rpd"] else "-"
        left = m["left"] if m["left"] is not None else "-"
        out.append(f"{m['platform'] + '/' + m['model']:<44} {m['tool_test'] or '':<8} {m['used_ok']:>5} {m['errors']:>4} "
                   f"{rpd:>5} {left:>5}  {m['resets'][:16]}  {note}")
    k, c = s["pools"]["kilo"], s["pools"]["cloudflare"]
    out += ["", f"kilo (shared, per IP): {k['used_last_hour']}/{k['limit_per_hour']} requests in the last hour",
            f"cloudflare (shared): {c['neurons_today']}/{c['limit']} neurons today (router stops at {c['router_cap']}), "
            f"resets 00:00 UTC",
            f"codex lane (low, shared ChatGPT quota): {s['codex']['state']} — {s['codex']['line']}",
            "", "current order: " + (" > ".join(s["order"]) or "(router not started yet)")]
    return "\n".join(out)


def main(argv: list[str]) -> int:
    s = collect()
    print(json.dumps(s, indent=1) if "--json" in argv else render(s))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
