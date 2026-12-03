"""Context total (config context_total_pct): how much room rhythm memory has left in a session.

Claude Code fills the context window with its own conversation; memory (session-start recall and
per-prompt topic memory) only fills what is left up to context_total_pct of the window. The pane's
status line JSON (FloatTerm writes it per pane) gives the window size and how much is used.
"""
import json
import math
from typing import Optional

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


def remaining_tokens(pct: int, usage_path: Optional[str], hook: Optional[dict]) -> Optional[int]:
    """Tokens memory may still add, or None for the fixed limits.

    None when pct is 0 or the usage file is missing, unreadable, over MAX_USAGE_BYTES, too deeply
    nested, or lacks finite fields. Used tokens are
    context_window.used_percentage x context_window_size: the same share Claude Code shows and compacts
    on. A status line from another session (session_id differs) or from before a startup / compact /
    clear counts as 0 used; its window size still applies. The result may be 0 or negative: no room.
    """
    if not pct or not usage_path:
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
        used = 0.0
    else:
        used_pct = _number(ctx.get("used_percentage"))
        if used_pct is None:
            return None
        used = used_pct / 100.0 * size
    return math.floor(pct / 100.0 * size - used)


def topic_chars(remaining: int, cap: int) -> int:
    """Characters for topic memory: est_tokens counts a non-ASCII character as a whole token, so one
    character per token never overshoots; still at most the fixed cap."""
    return min(cap, max(0, remaining))
