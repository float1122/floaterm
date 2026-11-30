"""Backfill past Claude Code transcripts into a mem database.

Same path as live feed-transcript: transcript_events (owner prompts + final replies, noise
and tool output dropped) -> bundle_all (3-minute rule on the real timestamps) -> write_items
(redaction, home server tagger, dedupe on (source, hash)). Only the role mapping and the
per-file checkpoint live here.

Run from float/mem:  nice -n 10 python3 -m memcore.backfill --db <staging.db> --log <log>
"""
import argparse
import glob
import json
import logging
import os
import random
import re
import sqlite3
import sys
import time
from dataclasses import replace
from typing import Callable, Dict, List, Optional

from . import config, ingest, store
from .redact import redact
from . import roles as roles_mod
from . import tagger as tg
from .bundle import bundle_all
from .clean import transcript_events

log = logging.getLogger("mem.backfill")

PROJECTS = os.path.expanduser("~/.claude/projects")
ASSISTANT = "\x00assistant"          # placeholder speaker, replaced by the session's role
FAMILY = ("appa", "appb", "appe")  # roles that share one cwd (appa-main)
# cwd of the appa-main family, incl. scratchpad dirs that encode it as -Users-you-appa-main
SHARED_CWD = re.compile(r"/appa-main(/|$)|-Users-you-appa-main(?=[-/]|$)")
RETRY_DELAY = 3.0


def discover(root: str = PROJECTS) -> List[str]:
    """Top-level session transcripts only (subagent/sidechain files live deeper)."""
    seen, out = set(), []
    for p in sorted(glob.glob(os.path.join(root, "*", "*.jsonl"))):
        if "/subagents/" in p:
            continue
        real = os.path.realpath(p)
        if real not in seen:
            seen.add(real)
            out.append(real)
    return out


def _family_by_content(roles, owner_text: str) -> Optional[str]:
    """Shared cwd: the family role whose keywords the owner used most; a tie means unknown."""
    low = owner_text.lower()
    counts = {}
    for key in FAMILY:
        r = roles.by_key.get(key) or {}
        counts[key] = sum(low.count(k.lower()) for k in r.get("keywords", []))
    best = max(counts.values())
    winners = [k for k, v in counts.items() if v == best]
    return winners[0] if best > 0 and len(winners) == 1 else None


FOLDER_SCOPES = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "folder-scopes.json")


def folder_scope(dirname: str, path: str = FOLDER_SCOPES) -> Optional[str]:
    with open(path, encoding="utf-8") as f:
        rules = json.load(f)["folders"]
    for r in rules:
        if re.search(r["regex"], dirname):
            return r["scope"]
    return None


def decide_role(roles, title: Optional[str], cwd: Optional[str], dirname: str, owner_text: str):
    """(scope, how). Folder table first. A split folder (appa-main: 앱A/앱B/앱E공부 share it)
    goes by session title, then owner content, else unknown-appa. Other folders use roles.json
    cwd rules, else unknown. Nothing is guessed."""
    fs = folder_scope(dirname)
    if fs and fs != "split-appa":
        return fs, "folder"
    if fs == "split-appa" or SHARED_CWD.search(cwd or ""):
        by_title = roles.resolve(name=title) if title else None
        if by_title in FAMILY:
            return by_title, "title"
        by_content = _family_by_content(roles, owner_text)
        if by_content:
            return by_content, "content"
        return "unknown-appa", "ambiguous"
    by_cwd = roles.resolve(cwd=cwd or "") if cwd else None
    if by_cwd and by_cwd != "owner":
        return by_cwd, "cwd"
    return ("unknown-appa", "name") if re.search(r"appa", (cwd or "") + dirname, re.I) else ("unknown", "none")


def _entries(path: str, meta: Dict):
    """Stream JSONL lines; remember cwd / session id / last AI title on the way."""
    with open(path, "rb") as f:
        for raw in f:
            line = raw.strip()
            if not line:
                continue
            try:
                e = json.loads(line)
            except ValueError:
                meta["bad_lines"] = meta.get("bad_lines", 0) + 1
                continue
            if not isinstance(e, dict):
                continue
            if meta.get("cwd") is None and e.get("cwd"):
                meta["cwd"] = e["cwd"]
            if meta.get("sid") is None and e.get("sessionId"):
                meta["sid"] = e["sessionId"]
            if e.get("type") == "ai-title" and e.get("aiTitle"):
                meta["title"] = e["aiTitle"]
            yield e


def load_reuse(path: Optional[str]) -> Dict[str, tuple]:
    """source -> (text, tags) from an earlier staging db. Tags are reused only when the tagger
    would see the same input (first MAX_INPUT_CHARS of the redacted text), so no model call
    is repeated for unchanged bundles."""
    if not path or not os.path.exists(path):
        return {}
    c = sqlite3.connect(path)
    try:
        rows = c.execute("SELECT source, text, tags FROM memories WHERE source LIKE 'transcript:%' "
                         "AND superseded_by IS NULL AND tagger='float-right-tagger'").fetchall()
    finally:
        c.close()
    return {src: (text, json.loads(tags)) for src, text, tags in rows}


def process_file(path: str, conn, roles, complete: Optional[Callable[[str], str]],
                 window: float, reuse: Optional[Dict[str, tuple]] = None) -> Dict:
    """Store one transcript's bundles. Returns the stats written to the checkpoint."""
    meta: Dict = {}
    events = transcript_events(_entries(path, meta), ASSISTANT, user_role="owner", roles=roles)
    owners = [e for e in events if e.speaker == "owner"]
    stats = {"size": os.path.getsize(path), "owner_turns": len(owners), "bundles": 0,
             "owner_bundles": 0, "stored": 0, "scope": None, "bad_lines": meta.get("bad_lines", 0)}
    if len(owners) < 2:
        stats["skipped"] = "fewer-than-2-owner-turns"
        return stats
    owner_text = "\n".join(e.text for e in owners)
    folder = os.path.basename(os.path.dirname(path))
    role, how = decide_role(roles, meta.get("title"), meta.get("cwd"), folder, owner_text)
    if role == "owner":
        role, how = "unknown", "none"
    stats.update(scope=role, folder=folder, how=how)
    events = [replace(e, speaker=role) if e.speaker == ASSISTANT else e for e in events]
    sid = meta.get("sid") or os.path.splitext(os.path.basename(path))[0]
    items = []
    bundles = bundle_all(events, window)
    stats["bundles"] = len(bundles)
    for b in bundles:
        bo = b.owner_events
        if not bo:
            continue  # a reply with no owner text in its bundle: nothing to remember
        ref = next((e.ref for e in bo if e.ref), "") or str(int(b.first_ts))
        body_owner = "\n".join(e.text for e in bo)
        items.append(ingest.Item(
            scope=role, source="transcript:%s:%s" % (sid, ref), text=b.render(roles.label),
            kind=store.classify(body_owner), ts=ingest._iso(b.first_ts) if b.first_ts else None,
            project=roles.infer_project(body_owner), title=meta.get("title"), replace_source=True))
    stats["owner_bundles"] = len(items)
    reused, fresh = [], []
    for it in items:
        old = (reuse or {}).get(it.source)
        if old and old[0][:tg.MAX_INPUT_CHARS] == tg_input(it.text):
            it.tags = old[1]
            reused.append(it)
        else:
            fresh.append(it)
    counts = {}
    for batch, fn in ((reused, None), (fresh, complete)):
        if batch:
            for k, v in ingest.write_items(conn, batch, fn).items():
                counts[k] = counts.get(k, 0) + v
    stats["reused_tags"] = len(reused)
    stats["stored"] = counts.get(role, 0)
    return stats


def tg_input(text: str) -> str:
    return redact(text)[:tg.MAX_INPUT_CHARS]


def _checkpoint_key(path: str) -> str:
    return "backfill:" + path


def _done(conn, path: str, size: int) -> bool:
    row = conn.execute("SELECT value FROM ingest_state WHERE key=?", (_checkpoint_key(path),)).fetchone()
    if not row:
        return False
    try:
        return json.loads(row[0]).get("size") == size
    except ValueError:
        return False


def _mark(conn, path: str, stats: Dict) -> None:
    conn.execute("INSERT OR REPLACE INTO ingest_state (key, value) VALUES (?, ?)",
                 (_checkpoint_key(path), json.dumps(stats, ensure_ascii=False)))
    conn.commit()


def make_tagger(no_tag: bool) -> Optional[Callable[[str], str]]:
    """home server tagger: one retry after a transport failure; write_items stores untagged after that."""
    if no_tag or os.environ.get("MEM_OFFLINE") == "1":
        return None
    remote = tg.RemoteTagger()

    def complete(text: str) -> str:
        try:
            return remote(text)
        except tg.TaggerUnavailable:
            time.sleep(RETRY_DELAY)
            return remote(text)
    return complete


def pilot_selection(files: List[str], n: int, seed: int = 20261016, min_bytes: int = 50_000) -> List[str]:
    """n files of real size spread over as many different project dirs as possible."""
    by_proj: Dict[str, List[str]] = {}
    for p in files:
        if os.path.getsize(p) < min_bytes:
            continue
        by_proj.setdefault(os.path.basename(os.path.dirname(p)), []).append(p)
    rng = random.Random(seed)
    projs = sorted(by_proj)
    rng.shuffle(projs)
    picked = []
    while len(picked) < n and any(by_proj.values()):
        for pk in projs:
            if by_proj[pk] and len(picked) < n:
                picked.append(by_proj[pk].pop(rng.randrange(len(by_proj[pk]))))
    return picked


def run(files: List[str], db_path: str, *, no_tag: bool = False, progress_every: int = 25,
        window: Optional[float] = None, reuse_path: Optional[str] = None) -> Dict[str, int]:
    conn = store.connect(db_path)
    reuse = load_reuse(reuse_path)
    roles = roles_mod.load()
    complete = make_tagger(no_tag)
    window = window or float(config.load()["bundle_window_sec"])
    totals = {"files": 0, "skipped_done": 0, "skipped_few": 0, "bundles": 0, "owner_bundles": 0,
              "stored": 0, "errors": 0}
    started = time.time()
    for i, path in enumerate(files, 1):
        size = os.path.getsize(path)
        if _done(conn, path, size):
            totals["skipped_done"] += 1
            continue
        try:
            stats = process_file(path, conn, roles, complete, window, reuse)
        except Exception as exc:  # keep going; the file is retried next run (no checkpoint)
            totals["errors"] += 1
            log.error("file %d failed: %s (%s)", i, type(exc).__name__, os.path.basename(path))
            continue
        _mark(conn, path, stats)
        totals["files"] += 1
        if stats.get("skipped"):
            totals["skipped_few"] += 1
        for k in ("bundles", "owner_bundles", "stored"):
            totals[k] += stats.get(k, 0)
        if i % progress_every == 0 or i == len(files):
            _progress(conn, i, len(files), totals, started)
    _progress(conn, len(files), len(files), totals, started, final=True)
    conn.close()
    return totals


def _progress(conn, i, total, totals, started, final=False) -> None:
    rows = conn.execute("SELECT tagger, count(*) FROM memories WHERE source LIKE 'transcript:%' "
                        "AND superseded_by IS NULL GROUP BY tagger").fetchall()
    by = {r[0]: r[1] for r in rows}
    tagged, untagged = by.get("float-right-tagger", 0), by.get("none", 0)
    pct = 100.0 * tagged / max(1, tagged + untagged)
    log.info("%s files %d/%d | bundles %d owner_bundles %d stored %d | tagged %d untagged %d (%.1f%%) | "
             "skipped_done %d few_turns %d errors %d | %.0fs",
             "DONE" if final else "progress", i, total, totals["bundles"], totals["owner_bundles"],
             totals["stored"], tagged, untagged, pct, totals["skipped_done"], totals["skipped_few"],
             totals["errors"], time.time() - started)


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(prog="mem-backfill")
    ap.add_argument("--db", required=True)
    ap.add_argument("--log", required=True)
    ap.add_argument("--pilot", type=int, help="only N transcripts spread over projects")
    ap.add_argument("--reuse", help="earlier staging db whose tags are reused for identical tagger input")
    ap.add_argument("--files-from", help="text file with one transcript path per line (overrides discovery)")
    ap.add_argument("--no-tag", action="store_true")
    args = ap.parse_args(argv)
    handlers = [logging.FileHandler(args.log, encoding="utf-8"), logging.StreamHandler(sys.stdout)]
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", handlers=handlers)
    files = discover()
    if args.files_from:
        with open(args.files_from, encoding="utf-8") as f:
            files = [ln.strip() for ln in f if ln.strip()]
    elif args.pilot:
        files = pilot_selection(files, args.pilot)
    log.info("start: %d transcripts (%s)", len(files), "pilot" if args.pilot else "full")
    cutoff = time.time() - 3 * 86400
    old = [p for p in files if os.path.getmtime(p) < cutoff]   # owner: older than 3 days first
    recent = [p for p in files if os.path.getmtime(p) >= cutoff]
    run(old, args.db, no_tag=args.no_tag, reuse_path=args.reuse)
    log.info("3일 넘은 파일 처리 완료 (%d files)", len(old))
    run(recent, args.db, no_tag=args.no_tag, reuse_path=args.reuse)
    return 0


if __name__ == "__main__":
    sys.exit(main())
