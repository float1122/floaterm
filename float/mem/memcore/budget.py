"""Context total (config context_total_pct): how much room rhythm memory has left in a session.

Claude Code fills the context window with its own conversation; memory (session-start recall and
per-prompt topic memory) only fills what is left up to context_total_pct of the window. The pane's
status line JSON (FloatTerm writes it per pane) gives the window size and how much is used.
"""
import json
import math
import os
from typing import Optional, Tuple

# SessionStart sources whose context starts (almost) empty: the last status line is from before
FRESH_SOURCES = frozenset(("startup", "compact", "clear"))
# A status line is a few hundred bytes; anything bigger is not one (fixed limits).
MAX_USAGE_BYTES = 1 << 20


def _number(value) -> Optional[float]:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return None
    try:
        value = float(value)
    except OverflowError:  # an int past float range
        return None
    return value if math.isfinite(value) else None


def compact_pct() -> Optional[float]:
    """Claude Code's auto-compact line (CLAUDE_AUTOCOMPACT_PCT_OVERRIDE, % of the window), or None when unset/odd."""
    value = _number_text(os.environ.get("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", ""))
    return value if value is not None and 0 < value <= 100 else None


def _number_text(raw: str) -> Optional[float]:
    try:
        return _number(float(raw.strip()))
    except (ValueError, AttributeError):
        return None


def effective_pct(pct: int) -> float:
    """context_total_pct, never above the compact line: memory must not push a session into compaction."""
    line = compact_pct()
    return min(float(pct), line) if pct and line else float(pct or 0)


def read_usage(usage_path: Optional[str], hook: Optional[dict]) -> Optional[Tuple[float, float]]:
    """(window size, used tokens) from the pane's status line, or None when it is missing or odd.

    Used tokens are context_window.used_percentage x context_window_size: the same share Claude Code shows and
    compacts on. A status line from another session (session_id differs) or from before a startup / compact /
    clear counts as 0 used; its window size still applies.
    """
    if not usage_path:
        return None
    try:
        with open(usage_path, "rb") as f:
            text = f.read(MAX_USAGE_BYTES + 1)
        if len(text) > MAX_USAGE_BYTES:
            return None
        usage = json.loads(text)
        ctx = usage["context_window"]
        size = _number(ctx["context_window_size"])
    except (OSError, ValueError, KeyError, TypeError, RecursionError):
        return None
    if size is None or size <= 0:
        return None
    hook = hook if isinstance(hook, dict) else {}
    if hook.get("source") in FRESH_SOURCES or hook.get("session_id") != usage.get("session_id"):
        return size, 0.0
    used_pct = _number(ctx.get("used_percentage"))
    if used_pct is None:
        return None
    return size, used_pct / 100.0 * size


def remaining_tokens(pct: int, usage_path: Optional[str], hook: Optional[dict]) -> Optional[int]:
    """Tokens memory may still add, or None for the fixed limits.

    None when pct is 0 or the usage file is missing, unreadable, over MAX_USAGE_BYTES, too deeply
    nested, or lacks finite fields (see read_usage). The line is context_total_pct of the window, capped at
    Claude Code's compact line (CLAUDE_AUTOCOMPACT_PCT_OVERRIDE) when that is set. The result may be 0 or
    negative: no room.
    """
    if not pct:
        return None
    got = read_usage(usage_path, hook)
    if got is None:
        return None
    size, used = got
    return math.floor(effective_pct(pct) / 100.0 * size - used)


def topic_chars(remaining: int, cap: int) -> int:
    """Characters for topic memory: est_tokens counts a non-ASCII character as a whole token, so one
    character per token never overshoots; still at most the fixed cap."""
    return min(cap, max(0, remaining))


SAFETY_SHARE = 0.9  # leave 10% of the room before the line unused


def scaled_topic_chars(pct: int, usage_path: Optional[str], hook: Optional[dict], base: int, max_chars: int,
                       share_pct: int) -> Optional[int]:
    """Per-prompt topic budget that grows with the room left, or None for the fixed limit (pct 0 / no usage).

    top = line x share_pct% (the line: context_total_pct of the window, capped at the compact line), kept
    within [base, max_chars]. The budget slides from top (empty context) down to base as the session fills
    toward the line, and is capped at 90% of the tokens left before the line (chars and tokens differ, so
    this is a safety margin, not an exact guarantee) to keep memory alone from pushing the session past it.
    A 1M window with a 30% line and share 2% gives 6,000 chars at the start; a 200k window gives the old 1,200.
    """
    if not pct:
        return None
    got = read_usage(usage_path, hook)
    if got is None:
        return None
    size, used = got
    line = effective_pct(pct) / 100.0 * size
    remaining = math.floor(line - used)
    if remaining <= 0 or line <= 0:
        return 0
    base = min(base, max_chars)
    top = max(base, min(max_chars, int(line * share_pct / 100.0)))
    room = min(1.0, remaining / line)
    return max(0, min(int(remaining * SAFETY_SHARE), int(base + (top - base) * room)))
