"""`mem dream unhide-lossy`: one-shot repair of merges made under the old dream rules.

Those merges hid every source behind the merged memory, even when the merged text lost the source's keywords (ids,
URLs, paths, numbers, 「」 quotes, tags), so recall could no longer find them (appc: 348 of 365). For every merge
recorded in dream_packets.result, each source still hidden by that merge (superseded_by = the merged id and a
'replaces' link from it) is re-checked with the apply's own rule (dream_session.stays_visible). A source that fails
comes back: superseded_by cleared and the link turned into 'follows'. Nothing is deleted; rows hidden for any other
reason (stale-state supersede, drops, a later replacement) are never touched; a second run changes nothing.
"""
import json
import logging
from typing import Dict, Iterable, Optional

from . import dream_session

log = logging.getLogger(__name__)


def _merges(conn, scopes: Optional[Iterable[str]]):
    """(scope, merged entry) of every applied dream packet, oldest first."""
    q = "SELECT scope, result FROM dream_packets WHERE result IS NOT NULL"
    params: list = []
    if scopes is not None:
        scopes = list(scopes)
        q += " AND scope IN (%s)" % ",".join("?" * len(scopes))
        params = scopes
    for scope, raw in conn.execute(q + " ORDER BY id", params).fetchall():
        try:
            result = json.loads(raw)
        except ValueError:
            continue
        for m in (result.get("merged") or []) if isinstance(result, dict) else []:
            if isinstance(m, dict) and isinstance(m.get("result"), int):
                yield scope, m


def _hidden_by(conn, src_id: int, result_id: int, scope: str):
    """The source row if `result_id`'s merge is what still hides it, else None."""
    r = conn.execute("SELECT * FROM memories WHERE id=?", (src_id,)).fetchone()
    if not r or r["scope"] != scope or r["superseded_by"] != result_id:
        return None
    if not conn.execute("SELECT 1 FROM links WHERE src=? AND dst=? AND rel='replaces'", (result_id, src_id)).fetchone():
        return None
    return r


def _unhide(conn, src_id: int, result_id: int) -> None:
    conn.execute("UPDATE memories SET superseded_by=NULL WHERE id=? AND superseded_by=?", (src_id, result_id))
    conn.execute("UPDATE OR IGNORE links SET rel='follows' WHERE src=? AND dst=? AND rel='replaces'",
                 (result_id, src_id))
    # a follows link result->src already existed: keep the pair linked the other way round instead of deleting a row
    conn.execute("UPDATE OR IGNORE links SET src=?, dst=?, rel='follows' WHERE src=? AND dst=? AND rel='replaces'",
                 (src_id, result_id, result_id, src_id))


def blocked(conn, src_id: int, result_id: int) -> bool:
    """A 'replaces' link that could not be turned into 'follows' (both follows links already exist)."""
    return bool(conn.execute("SELECT 1 FROM links WHERE src=? AND dst=? AND rel='replaces'",
                             (result_id, src_id)).fetchone())


def unhide_lossy(conn, scopes: Optional[Iterable[str]], *, dry_run: bool = False) -> Dict[str, dict]:
    """Per scope: checked (sources still hidden by a dream merge), unhidden, kept_hidden. `scopes` None = all."""
    dream_session._ensure(conn)
    counts: Dict[str, dict] = {}
    stuck = []
    for scope, m in _merges(conn, scopes):
        res = conn.execute("SELECT * FROM memories WHERE id=?", (m["result"],)).fetchone()
        if not res:
            continue
        tags = dream_session._tags(res)
        c = counts.setdefault(scope, {"checked": 0, "unhidden": 0, "kept_hidden": 0})
        for i in m.get("hidden") or []:
            row = _hidden_by(conn, i, res["id"], scope) if isinstance(i, int) else None
            if row is None:
                continue
            c["checked"] += 1
            if not dream_session.stays_visible(row, res["text"] or "", tags):
                c["kept_hidden"] += 1
                continue
            c["unhidden"] += 1
            if not dry_run:
                _unhide(conn, i, res["id"])
                if blocked(conn, i, res["id"]):
                    stuck.append([res["id"], i])
    if not dry_run:
        conn.commit()
    if stuck:
        log.warning("unhide-lossy: replaces links left (both follows exist): %s", stuck)
    return counts
