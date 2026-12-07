"""Which rows one dream packet holds : ONE topic per packet instead of the newest 40 rows of 40+
topics. AppC's 21 packets mixed unrelated rows, so the same topic split into several merged memories (#39684,
#39706, #39255) and ~25% of packets changed nothing.

- Each row's topic is its first tag that is not a marker (STOP_TAGS) and not ubiquitous in the backlog (the session's
  own name sits on most rows: a tag on more than UBIQUITOUS_SHARE of >= UBIQUITOUS_MIN_ROWS rows is not a topic).
- The packet takes the topic with the most waiting rows, oldest -> newest, then tops up with the topics that share
  the most tags with it until the row cap.
- The newest merged memories (dream summaries) of that topic come along so new rows extend them.
"""
import json
from collections import Counter
from typing import Dict, List, Optional, Tuple

from . import dream
from .dream_check import STOP_TAGS

UBIQUITOUS_SHARE = 0.5
UBIQUITOUS_MIN_ROWS = 40
MAX_SUMMARIES = 3
DREAM_SOURCE = "dream:"


def bases(row) -> List[str]:
    try:
        return list(dict.fromkeys(str(t).split("/")[0] for t in json.loads(row["tags"] or "[]")))
    except (ValueError, TypeError):
        return []


def ubiquitous(rows: list) -> set:
    if len(rows) < UBIQUITOUS_MIN_ROWS:
        return set()
    counts = Counter(t for r in rows for t in bases(r))
    return {t for t, n in counts.items() if n > UBIQUITOUS_SHARE * len(rows)}


def topic_of(row, skip: set) -> str:
    tags = bases(row)
    for t in tags:
        if t not in skip:
            return t
    return tags[0] if tags else "기타"


def _oldest(rows: list) -> float:
    return min(dream.ts_epoch(r["ts"]) for r in rows)


def group(rows: list, cap: int) -> List[Tuple[str, list]]:
    """[(topic, rows oldest->newest)] for one packet: the biggest topic first, then its closest topics, <= cap rows."""
    skip = set(STOP_TAGS) | ubiquitous(rows)
    by: Dict[str, list] = {}
    for r in sorted(rows, key=lambda r: (dream.ts_epoch(r["ts"]), r["id"])):
        by.setdefault(topic_of(r, skip), []).append(r)
    if not by:
        return []
    main = min(by, key=lambda t: (-len(by[t]), _oldest(by[t])))
    co = Counter(t for r in by[main] for t in bases(r) if t not in skip and t != main)
    rest = sorted((t for t in by if t != main), key=lambda t: (-co[t], -len(by[t]), _oldest(by[t])))
    out, left = [], cap
    for t in [main] + rest:
        if left <= 0:
            break
        take = by[t][:left]
        out.append((t, take))
        left -= len(take)
    return out


def summaries(conn, scope: str, topic: str, exclude: set, now: Optional[float],
              limit: int = MAX_SUMMARIES, *, live_summaries: Optional[list] = None) -> list:
    """Find tagged summaries, optionally using an already ordered full-dream snapshot."""
    out = []
    cur = live_summaries if live_summaries is not None else conn.execute(
        "SELECT * FROM memories WHERE scope=? AND superseded_by IS NULL AND source LIKE ? "
        "ORDER BY id DESC", (scope, DREAM_SOURCE + "%"))
    for r in cur:
        if r["id"] in exclude or topic not in bases(r) or (live_summaries is None and dream.protected(r, now)):
            continue
        out.append(r)
        if len(out) >= limit:
            break
    return out


def is_summary(row) -> bool:
    return str(row["source"] or "").startswith(DREAM_SOURCE)
