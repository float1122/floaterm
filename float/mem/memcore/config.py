"""The only values the user decides: how many memories a session gets and the
owner-burst bundle window. One file; FloatTerm's 기억 window edits it."""
import json
import os
import re
from typing import Dict, List, Union

DEFAULT_PATH = "~/Library/Application Support/FloatTerm/mem/config.json"
# tree_max_entries: lines of the 「최근 기억 구조」 tag tree (10 keeps the injected text short)
# recall_max_age_days: session-start recall looks back this far, so very old rows are not pulled in
# hot_days: memories older than this belong in the cold tier (can live on another disk)
OWNER_DEFAULTS = {"recall_k": 20, "bundle_window_sec": 180,  # 20 recalled rows; messages within 3 min form one bundle
                  "tree_max_entries": 10, "recall_max_age_days": 14, "hot_days": 7,
                  # 꿈 (dream): idle minutes before a pane's scope dreams, new rows needed, per-scope daily cap
                  "dream_idle_min": 30, "dream_min_new": 20, "dream_scope_daily_cents": 10,
                  "dream_daily_cents": 50,  # all scopes together
                  "dream_auto": 1,  # 0 pauses the idle trigger (Floaterm idle timer)
                  # 꿈 as a session subagent (each pane runs a small-model subagent itself): FloatTerm types
                  # one line into an idle pane at most every dream_every_min; the packet is capped at dream_packet_rows
                  # rows of one topic and dream_packet_chars characters. dream_api 0 keeps the old API-key path off.
                  # 40000 chars: a packet row line averages ~320 and peaks at 351 chars (measured on a large DB: 27,722 rows,
                  # mean 314, p90 351), so 100 rows (~35,100) + instructions (~2,500) + 옛 상태 pairs fit.
                  "dream_subagent": 1, "dream_every_min": 240, "dream_packet_chars": 40000, "dream_api": 0,
                  "dream_packet_rows": 100,  # 100 rows per packet (was a fixed 40)
                  "dream_full_packets": 20,
                  # 체력 (stamina): a scope with this many undreamed
                  # rows sleeps a run of up to dream_stamina_packets packets; one pane at a time, only while the 5-minute
                  # load average is under dream_max_load (0: CPU cores x 0.8, so dreaming never saturates the CPU)
                  "dream_stamina_rows": 400, "dream_stamina_packets": 10, "dream_max_load": 0,
                  # context total: rhythm memory (recall + topic) stops once Claude Code's own use plus memory
                  # reaches this % of the session's context window. 0 keeps the fixed limits (3,000 tokens at start,
                  # 1,200 chars per prompt)
                  "context_total_pct": 0,
                  # per-prompt topic memory (UserPromptSubmit). With context_total_pct on, the budget slides
                  # from topic_share_pct% of the line (at most topic_max_chars) down to 1,200 chars as the session fills
                  "topic_max_chars": 6000, "topic_share_pct": 2, "topic_k": 12, "topic_snippet_chars": 400,
                  "topic_terms": 6,  # words of the prompt used (rarest first)
                  "topic_rare_max": 10000,  # a word in more live rows never counts; 81..this only by its idf
                  "topic_min_rel_pct": 40,  # rows below this % of the best row's relevance are left out
                  "topic_max_age_days": 14,  # older rows need 2 strong words and only fill in when fewer than 3 match
                  "topic_tag_ms": 1500,  # tag the prompt with the tag model within this; 0 = word search only
                  "topic_cold": 1,  # 1: ask the cold tier when hot rows are few
                  # remote tag hosts the prompt may be sent to (https only, exact hostnames); loopback always ok
                  "topic_tag_remote_ok": []}
LIMITS = {"recall_k": (1, 100), "bundle_window_sec": (10, 3600), "tree_max_entries": (1, 100),
          "recall_max_age_days": (1, 3650), "hot_days": (1, 3650),
          "dream_idle_min": (5, 1440), "dream_min_new": (2, 1000), "dream_scope_daily_cents": (0, 1000),
          "dream_auto": (0, 1), "dream_daily_cents": (0, 5000),
          "dream_subagent": (0, 1), "dream_every_min": (30, 10080), "dream_packet_chars": (1000, 60000),
          "dream_api": (0, 1), "dream_packet_rows": (10, 150),
          "dream_full_packets": (1, 50),
          "dream_stamina_rows": (20, 100000), "dream_stamina_packets": (1, 50), "dream_max_load": (0, 1024),
          "context_total_pct": (0, 95),
          "topic_max_chars": (200, 20000), "topic_share_pct": (0, 10), "topic_k": (1, 50),
          "topic_snippet_chars": (100, 2000), "topic_terms": (1, 12), "topic_rare_max": (10, 100000),
          "topic_min_rel_pct": (0, 100), "topic_max_age_days": (1, 3650), "topic_tag_ms": (0, 4000),
          "topic_cold": (0, 1)}
# keys holding a list of hostnames instead of an int
HOST_LIST_KEYS = {"topic_tag_remote_ok"}
HOST_LIST_MAX = 20
_HOST = re.compile(r"[a-z0-9](?:[a-z0-9.-]{0,251}[a-z0-9])?")


def host_list(value) -> Union[List[str], None]:
    """Lower-cased hostnames, or None when `value` is not a list of valid hostnames (at most 20)."""
    if not isinstance(value, list) or len(value) > HOST_LIST_MAX:
        return None
    out: List[str] = []
    for v in value:
        if not isinstance(v, str) or not _HOST.fullmatch(v.strip().lower()):
            return None
        h = v.strip().lower()
        if h not in out:
            out.append(h)
    return out


def path() -> str:
    return os.path.expanduser(os.environ.get("MEM_CONFIG", DEFAULT_PATH))


def load() -> Dict[str, int]:
    cfg = dict(OWNER_DEFAULTS)
    try:
        with open(path(), encoding="utf-8") as f:
            data = json.load(f)
    except (OSError, json.JSONDecodeError):
        return cfg
    for key, (lo, hi) in LIMITS.items():
        v = data.get(key)
        if isinstance(v, int) and lo <= v <= hi:
            cfg[key] = v
    for key in HOST_LIST_KEYS:
        hosts = host_list(data.get(key))
        if hosts is not None:
            cfg[key] = hosts
    return cfg


def save(updates: Dict[str, int]) -> Dict[str, int]:
    cfg = load()
    for key, value in updates.items():
        if key in HOST_LIST_KEYS:
            hosts = host_list(value)
            if hosts is None:
                raise ValueError("%s must be a list of hostnames (max %d)" % (key, HOST_LIST_MAX))
            cfg[key] = hosts
            continue
        lo, hi = LIMITS[key]
        if not isinstance(value, int) or not lo <= value <= hi:
            raise ValueError("%s must be %d..%d" % (key, lo, hi))
        cfg[key] = value
    p = path()
    os.makedirs(os.path.dirname(p), mode=0o700, exist_ok=True)
    tmp = p + ".tmp"
    fd = os.open(tmp, os.O_CREAT | os.O_WRONLY | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, ensure_ascii=False, indent=2)
    os.replace(tmp, p)
    return cfg
