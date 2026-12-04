"""Hot/cold memory tiers: recent memories stay hot, older ones move to the cold tier (another disk is fine).

hot  = this Mac's mem.db (recent `hot_days`), cold = a live mem DB with the same schema (tags, links, FTS)
on the home server SSD, reached over ssh and queried by the same CLI. More tiers (a drive) are later entries
of tiers.json. Moving is copy -> verify (row count + digest) -> prune only on an explicit --yes.
"""
import hashlib
import json
import os
import shlex
import sqlite3
import subprocess
import tempfile
import time
from typing import List, Optional

from . import store

DEFAULT_TIERS = "~/Library/Application Support/FloatTerm/mem/tiers.json"
SSH_OPTS = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=4"]
CALL_TIMEOUT = 20
CODE_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def tiers_path() -> str:
    return os.path.expanduser(os.environ.get("MEM_TIERS", DEFAULT_TIERS))


def cold_tier() -> Optional[dict]:
    """The first enabled ssh tier, or None when tiers are not configured."""
    try:
        with open(tiers_path(), encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, json.JSONDecodeError):
        return None
    for t in cfg.get("tiers", []):
        if t.get("enabled", True) and t.get("kind") == "ssh" and t.get("host") and t.get("root"):
            root = t["root"].rstrip("/")
            return {"name": t.get("name", "cold"), "host": t["host"], "root": root,
                    "db": t.get("db") or root + "/mem-cold.db", "cli": root + "/mem/mem",
                    "python": t.get("python", "python3")}
    return None


def _remote(t: dict, argv: List[str], timeout: int = CALL_TIMEOUT) -> Optional[str]:
    cmd = "MEM_OFFLINE=1 MEM_TIERS=/nonexistent %s %s --db %s --no-tag %s" % (
        shlex.quote(t["python"]), shlex.quote(t["cli"]), shlex.quote(t["db"]), " ".join(shlex.quote(a) for a in argv))
    try:
        p = subprocess.run(["ssh"] + SSH_OPTS + [t["host"], cmd], capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return p.stdout if p.returncode == 0 else None


def cold_call(argv: List[str]) -> Optional[str]:
    """stdout of the mem CLI on the cold tier; None when not configured or unreachable."""
    t = cold_tier()
    return _remote(t, argv) if t else None


def cold_search(query: str, scope: Optional[str] = None, k: int = 20, timeout: int = CALL_TIMEOUT) -> Optional[list]:
    """[] when no cold tier is configured; None when it is configured but unreachable (cold-tier host off)
    or slower than `timeout` seconds (the prompt hook passes a short one)."""
    t = cold_tier()
    if not t:
        return []
    argv = ["search", query, "--json", "--hot-only", "--k", str(max(1, k))]
    if scope:
        argv += ["--scope", scope]
    out = _remote(t, argv, timeout=timeout)
    if out is None:
        return None
    try:
        return json.loads(out.strip() or "[]")
    except json.JSONDecodeError:
        return None


# ---- moving rows ---------------------------------------------------------------

def cutoff(days: int, now: Optional[float] = None) -> str:
    return time.strftime("%Y-%m-%d", time.localtime((now or time.time()) - days * 86400))


# Dream summaries (dream-topic:, dream:) stay hot whatever their date; only the raw rows move to cold.
OLD_WHERE = "substr(ts, 1, 10) < ? AND source NOT LIKE 'dream%'"


def digest(conn, days: int, now: Optional[float] = None) -> dict:
    c = cutoff(days, now)
    h, n = hashlib.sha256(), 0
    for r in conn.execute("SELECT id, hash, superseded_by FROM memories WHERE %s ORDER BY id" % OLD_WHERE, (c,)):
        h.update(("%d:%s:%s;" % (r[0], r[1], r[2])).encode())
        n += 1
    return {"cutoff": c, "rows": n, "digest": h.hexdigest()}


def plan(conn, days: int, now: Optional[float] = None) -> dict:
    c = cutoff(days, now)
    r = conn.execute("SELECT count(*), sum(superseded_by IS NOT NULL), sum(length(text)) FROM memories WHERE %s"
                     % OLD_WHERE, (c,)).fetchone()
    total = conn.execute("SELECT count(*) FROM memories").fetchone()[0]
    links = conn.execute("SELECT count(*) FROM links WHERE src IN (SELECT id FROM memories WHERE %s) OR dst IN "
                         "(SELECT id FROM memories WHERE %s)" % (OLD_WHERE, OLD_WHERE), (c, c)).fetchone()[0]
    return {"cutoff": c, "move_rows": r[0], "of_rows": total, "superseded_in_move": r[1] or 0,
            "text_mb": round((r[2] or 0) / 1048576, 1), "links": links, "cold": cold_tier()}


STATE_KEY = "tier_pushed_cutoff"


def export(conn, days: int, out: Optional[str] = None, now: Optional[float] = None,
           since: Optional[str] = None) -> dict:
    """Old rows (all columns, ids kept so links stay valid) into a fresh DB with the full schema.
    since: only rows on or after that date (the daily delta after the first full push)."""
    c = cutoff(days, now)
    out = out or os.path.join(tempfile.mkdtemp(prefix="mem-tier-"), "export.db")
    dst = store.connect(out)
    cols = [r[1] for r in conn.execute("PRAGMA table_info(memories)")]
    marks = ",".join("?" * len(cols))
    n = 0
    where, params = OLD_WHERE, [c]
    if since:  # rows that crossed the cutoff since the last push, or were added later with an old date
        last = json.loads(since)
        where += " AND (substr(ts, 1, 10) >= ? OR id > ?)"
        params += [last["cutoff"], last["max_id"]]
    for r in conn.execute("SELECT %s FROM memories WHERE %s ORDER BY id" % (",".join(cols), where), params):
        dst.execute("INSERT OR IGNORE INTO memories (%s) VALUES (%s)" % (",".join(cols), marks), tuple(r))
        n += 1
    for r in conn.execute("SELECT src, dst, rel, created_at FROM links WHERE src IN (SELECT id FROM memories WHERE "
                          "%s) OR dst IN (SELECT id FROM memories WHERE %s)" % (OLD_WHERE, OLD_WHERE), (c, c)):
        dst.execute("INSERT OR IGNORE INTO links (src, dst, rel, created_at) VALUES (?,?,?,?)", tuple(r))
    dst.commit()
    d = digest(dst, days, now)
    dst.close()
    max_id = conn.execute("SELECT max(id) FROM memories").fetchone()[0] or 0
    return {"file": out, "rows": n, "digest": d["digest"], "cutoff": c, "max_id": max_id}


def import_file(conn, path: str) -> dict:
    """Cold side: merge an export (INSERT OR IGNORE keeps rows already there; FTS triggers index new ones)."""
    conn.execute("ATTACH DATABASE ? AS src", (path,))
    cols = ",".join(r[1] for r in conn.execute("PRAGMA table_info(memories)"))
    before = conn.execute("SELECT count(*) FROM memories").fetchone()[0]
    conn.execute("INSERT OR IGNORE INTO memories (%s) SELECT %s FROM src.memories" % (cols, cols))
    conn.execute("INSERT OR IGNORE INTO links (src, dst, rel, created_at) SELECT src, dst, rel, created_at FROM src.links")
    conn.commit()
    conn.execute("DETACH DATABASE src")
    after = conn.execute("SELECT count(*) FROM memories").fetchone()[0]
    return {"added": after - before, "cold_rows": after}


def push(conn, days: int, out: Optional[str] = None) -> dict:
    """Export old rows, ship code + export to the cold tier, merge there. Hot keeps every row."""
    t = cold_tier()
    if not t:
        return {"ok": False, "error": "tiers.json 에 cold 계층 없음"}
    row = conn.execute("SELECT value FROM ingest_state WHERE key=?", (STATE_KEY,)).fetchone()
    temp = out is None
    ex = export(conn, days, out, since=row[0] if row else None)
    host, root = t["host"], t["root"]
    steps = [
        ["ssh"] + SSH_OPTS + [host, "test -d %s && mkdir -p %s/mem %s/incoming" % (
            shlex.quote(os.path.dirname(root)), shlex.quote(root), shlex.quote(root))],
        ["rsync", "-a", "--exclude", "__pycache__", "--exclude", "tests", "--exclude", ".*",
         CODE_DIR + "/", "%s:%s/mem/" % (host, root)],
        ["rsync", "-a", ex["file"], "%s:%s/incoming/export.db" % (host, root)],
    ]
    for cmd in steps:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=1800)
        if p.returncode != 0:
            return {"ok": False, "step": cmd[0], "error": (p.stderr or p.stdout)[-300:]}
    merged = _remote(t, ["tier", "import", "--out", root + "/incoming/export.db"], timeout=1800)
    if merged is None:
        return {"ok": False, "step": "import", "export": ex}
    _same_rows(conn, days, sync=True)  # superseded_by changes made in hot after an earlier push
    conn.execute("INSERT OR REPLACE INTO ingest_state(key, value) VALUES (?, ?)", (STATE_KEY, json.dumps(
        {"cutoff": ex["cutoff"], "max_id": ex["max_id"]})))
    conn.commit()
    if temp:  # our own temp export; the cold tier has merged it
        for side in ("", "-wal", "-shm"):
            if os.path.exists(ex["file"] + side):
                os.unlink(ex["file"] + side)
    return {"ok": True, "export": ex, "cold": json.loads(merged.strip() or "{}")}


def verify(conn, days: int) -> dict:
    """Hot old rows vs the same rows in cold: equal count and digest means prune is safe."""
    hot = digest(conn, days)
    out = cold_call(["tier", "digest", "--days", str(days)])
    if out is None:
        return {"ok": False, "error": "cold 계층 연결 안 됨", "hot": hot}
    try:
        cold = json.loads(out.strip())
    except json.JSONDecodeError:
        return {"ok": False, "error": "cold digest 를 못 읽음", "hot": hot}
    # cold may hold more old rows (earlier pushes, merged backups): every hot old row must be there unchanged
    same = hot["rows"] <= cold["rows"] and _same_rows(conn, days)
    return {"ok": same, "same_digest": hot["digest"] == cold["digest"], "hot": hot, "cold": cold}


def _same_rows(conn, days: int, sync: bool = False) -> bool:
    """Every hot old (id, hash, superseded_by) exists in cold: checked by sending the id list digest."""
    c = cutoff(days)
    rows = conn.execute("SELECT id, hash, superseded_by FROM memories WHERE %s ORDER BY id" % OLD_WHERE, (c,)).fetchall()
    with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
        json.dump([[r[0], r[1], r[2]] for r in rows], f)
        path = f.name
    t = cold_tier()
    if not t:
        return False
    p = subprocess.run(["rsync", "-a", path, "%s:%s/incoming/hot-ids.json" % (t["host"], t["root"])],
                       capture_output=True, text=True, timeout=600)
    os.unlink(path)
    if p.returncode != 0:
        return False
    if sync:
        _remote(t, ["tier", "sync", "--out", t["root"] + "/incoming/hot-ids.json"], timeout=600)
    out = _remote(t, ["tier", "check", "--out", t["root"] + "/incoming/hot-ids.json"], timeout=600)
    try:
        return bool(out) and json.loads(out.strip()).get("missing") == 0
    except json.JSONDecodeError:
        return False


def sync_superseded(conn, path: str) -> dict:
    """Cold side: take hot's superseded_by for rows that changed after they were pushed (same id + hash)."""
    with open(path, encoding="utf-8") as f:
        want = json.load(f)
    n = 0
    for mid, h, sup in want:
        cur = conn.execute("UPDATE memories SET superseded_by=? WHERE id=? AND hash=? AND superseded_by IS NOT ?",
                           (sup, mid, h, sup))
        n += cur.rowcount
    conn.commit()
    return {"updated": n}


def check_ids(conn, path: str) -> dict:
    """Cold side: how many of the listed (id, hash, superseded_by) rows are missing here."""
    with open(path, encoding="utf-8") as f:
        want = json.load(f)
    missing = 0
    for mid, h, sup in want:
        r = conn.execute("SELECT hash, superseded_by FROM memories WHERE id=?", (mid,)).fetchone()
        if not r or r[0] != h or r[1] != sup:
            missing += 1
    return {"checked": len(want), "missing": missing}


def prune(conn, days: int) -> dict:
    """Remove hot old rows only after verify passes. Run VACUUM afterwards to give the space back."""
    v = verify(conn, days)
    if not v.get("ok"):
        return {"ok": False, "error": "verify 실패 — 안 지움", "verify": v}
    c = cutoff(days)
    cur = conn.execute("DELETE FROM memories WHERE %s" % OLD_WHERE, (c,))
    conn.commit()
    return {"ok": True, "removed": cur.rowcount, "cutoff": c}


def backup_missing(conn, backup_path: str) -> dict:
    """Rows in an old backup DB whose (source, hash) is not in this DB (read-only report)."""
    b = sqlite3.connect("file:%s?mode=ro" % backup_path, uri=True)
    have = {(r[0], r[1]) for r in conn.execute("SELECT source, hash FROM memories")}
    rows = b.execute("SELECT source, hash, ts, scope FROM memories").fetchall()
    missing = [r for r in rows if (r[0], r[1]) not in have]
    b.close()
    return {"backup": backup_path, "rows": len(rows), "missing": len(missing),
            "missing_scopes": sorted({r[3] for r in missing})[:20],
            "missing_dates": [min((r[2] for r in missing), default=None), max((r[2] for r in missing), default=None)]}
