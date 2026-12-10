"""Keep only what was really said: owner text and the assistant's prose.

Two inputs are supported:
- Claude Code transcript JSONL entries (tool_use / tool_result / thinking / reminders
  dropped; one-line progress announcements dropped; other prose kept).
- A pasted terminal screen (owner lines start with '❯'; noise from noise-patterns.json).
"""
import json
import os
import re
from dataclasses import dataclass
from typing import Iterable, List, Optional

NOISE_CONFIG = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "noise-patterns.json")

_WRAPPER_TAGS = (
    "system-reminder", "command-name", "command-message", "command-args", "local-command-stdout",
    "local-command-stderr", "local-command-caveat", "task-notification", "user-prompt-submit-hook",
    "bash-input", "bash-stdout", "bash-stderr", "cross-session-message-meta",
)
_WRAPPER_RE = re.compile(r"<(%s)\b[^>]*>[\s\S]*?</\1>" % "|".join(_WRAPPER_TAGS))
_CROSS_OPEN = re.compile(r"</?cross-session-message\b[^>]*>")
_CROSS_ATTR = re.compile(r"<cross-session-message\b([^>]*)>")
_ATTR = re.compile(r"\b(from-name|from|sender|source|session|name)\s*=\s*[\"']([^\"']+)[\"']")
# Claude Code prefixes an inter-session envelope with this line; it is transport, not speech.
_ANOTHER = re.compile(r"^\s*Another Claude session sent a message:[ \t]*", re.M)


@dataclass(frozen=True)
class Event:
    ts: float          # epoch seconds (0 when unknown)
    speaker: str       # role key: 'owner', 'controller', 'appa', ...
    text: str
    channel: str = ""  # 'tg', 'terminal', 'todo', 'peer', 'transcript'
    ref: str = ""      # source id (message id, uuid)


def strip_wrappers(text: str) -> str:
    """Remove system reminders, command/hook wrappers and cross-session envelopes; keep body."""
    if not text:
        return ""
    out = _WRAPPER_RE.sub("", text)
    out = _CROSS_OPEN.sub("", out)
    out = _ANOTHER.sub("", out)
    return re.sub(r"\n{3,}", "\n\n", out).strip()


def is_progress(text: str, patterns=None) -> bool:
    """One-line announcement with no content ('확인할게.', 'Let me check.')."""
    t = text.strip()
    if not t or "\n" in t:
        return False
    pats = patterns if patterns is not None else load_noise()[2]
    return any(p.search(t) for p in pats)


def final_reply(blocks: Iterable[dict]) -> str:
    """The turn's final answer: the text blocks after its last tool call.

    Prose written between tool calls (narration, progress, facts it was working on) is not
    the answer and is dropped. One-line progress announcements are dropped too.
    """
    progress = load_noise()[2]
    blocks = list(blocks)
    last_tool = max((i for i, b in enumerate(blocks) if b.get("type") == "tool_use"), default=-1)
    texts = []
    for b in blocks[last_tool + 1:]:
        if b.get("type") != "text":
            continue
        t = strip_wrappers(b.get("text", ""))
        if t and not is_progress(t, progress):
            texts.append(t)
    return "\n\n".join(texts)


def classify_user_text(raw: str, roles=None, default: str = "owner"):
    """Who really said a user-side message, and its clean body.

    A cross-session envelope or a '[보내는 → 받는]' header from a known non-owner role
    means another session wrote it; it must never be stored as the owner speaking.
    Unknown senders inside an envelope become 'peer'.
    """
    from . import roles as roles_mod
    roles = roles or roles_mod.load()
    m = _CROSS_ATTR.search(raw or "")
    body = strip_wrappers(raw)
    frm, to, rest = roles_mod.parse_header(body, roles)
    speaker = default
    if m:
        attrs = dict(_ATTR.findall(m.group(1)))
        cand = None
        for key in ("from-name", "sender", "source", "session", "name", "from"):
            if attrs.get(key) and not cand:  # "from" is often a socket path: try the readable name first
                cand = roles.resolve(name=attrs[key])
        if not cand and frm in roles.by_key:
            cand = frm
        speaker = cand if cand and cand != "owner" else "peer"
    elif frm in roles.by_key and frm != "owner":
        speaker = frm
    if speaker != default and frm:
        body = "[%s → %s] %s" % (roles.label(frm if frm in roles.by_key else speaker),
                                 roles.label(to) if to in roles.by_key else to, rest.strip())
    return speaker, body


def _user_text(content) -> Optional[str]:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        if any(isinstance(b, dict) and b.get("type") == "tool_result" for b in content):
            return None  # tool output, not something a person typed
        return "\n".join(b.get("text", "") for b in content if isinstance(b, dict) and b.get("type") == "text")
    return None


def _ts(entry: dict) -> float:
    from datetime import datetime
    raw = entry.get("timestamp") or entry.get("ts")
    if not raw:
        return 0.0
    try:
        return datetime.fromisoformat(str(raw).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return 0.0


_CROSS_PRESENT = re.compile(r"<cross-session-message\b")
# Lines FloatTerm itself types into a pane. "[Floaterm" with no closing bracket on purpose: schedule
# lines ("[Floaterm 예약 · id=…]"), to-do alerts ("[Floaterm 할 일 알림 · …]") and every other
# "[Floaterm …]" header are injected too, and must never count as the owner's words.
INJECTED_PREFIXES = ("[floaterm", "[floatterm", "꿈꾸는중... [floaterm", "/rename ",
                     "this session is being continued from a previous conversation")


def _is_automated(entry: dict, text: str) -> bool:
    """User-side entries that no person typed in a pane: SDK/print runs, system notices
    (task notifications, limit resets) and FloatTerm's own injected lines. Inter-session
    envelopes are kept (they are peers, classified later)."""
    if str(entry.get("entrypoint") or "").startswith("sdk"):
        return True
    if entry.get("promptSource") == "system" and not _CROSS_PRESENT.search(text or ""):
        return True
    # Context-compaction summaries are written by Claude Code, not typed by the owner.
    if entry.get("isCompactSummary"):
        return True
    # Old transcripts carry "[FloatTerm]" or "[FloaTerm]"; new injections say "[Floaterm …]". All count
    # (case-insensitive, any text after the name).
    return (text or "").lstrip().lower().startswith(INJECTED_PREFIXES)


def transcript_events(entries: Iterable[dict], assistant_role: str, user_role: str = "owner",
                      roles=None) -> List[Event]:
    """Claude Code transcript entries -> owner prompts + final assistant replies, in order."""
    events: List[Event] = []
    turn: List[dict] = []
    turn_ts = 0.0

    def close_turn():
        nonlocal turn
        if turn:
            reply = final_reply(turn)
            if reply:
                events.append(Event(turn_ts, assistant_role, reply, "transcript"))
        turn = []

    for e in entries:
        if e.get("isSidechain") or e.get("isMeta"):
            continue
        kind = e.get("type")
        msg = e.get("message") or {}
        if kind == "user":
            text = _user_text(msg.get("content"))
            if text is None:
                continue  # tool_result: still inside the assistant turn
            if _is_automated(e, text):
                continue  # not typed by a person in a pane; does not end the assistant turn
            speaker, body = classify_user_text(text, roles, user_role)
            if not body:
                continue
            close_turn()
            events.append(Event(_ts(e), speaker, body, "transcript", e.get("uuid", "")))
        elif kind == "assistant":
            content = msg.get("content")
            if isinstance(content, list):
                turn.extend(b for b in content if isinstance(b, dict))
                turn_ts = _ts(e) or turn_ts
    close_turn()
    return events


def load_noise(path: str = NOISE_CONFIG):
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    return ([re.compile(p) for p in data["tool"]], [re.compile(p) for p in data["status"]],
            [re.compile(p) for p in data.get("progress", [])])


def parse_screen(text: str, assistant_role: str = "controller", leading_speaker: str = "owner",
                 noise_path: str = NOISE_CONFIG, user_role: str = "owner") -> List[Event]:
    """Parse a pasted Claude Code screen into owner/assistant events with zero noise lines.

    - '❯ ' starts an owner block; following lines indented by 2+ spaces continue it.
    - Text before the first marker belongs to `leading_speaker` (pastes usually start mid-prompt).
    - Only UI noise is dropped. An assistant block before a tool line is dropped only when
      it is a bare one-line announcement; prose with facts ('…찾았어. …옮길게') stays.
    """
    tool_pats, status_pats, progress_pats = load_noise(noise_path)
    blocks: List[List] = []  # [speaker, lines, followed_by_tool]
    cur = None
    seen_marker = False

    def is_tool(line):
        return any(p.search(line) for p in tool_pats)

    def is_status(line):
        return any(p.search(line) for p in status_pats)

    for raw in text.splitlines():
        line = raw.rstrip()
        if is_tool(line):
            if cur is not None:
                cur[2] = True
                cur = None
            continue
        if is_status(line):
            cur = None
            continue
        if line.startswith("❯"):
            seen_marker = True
            cur = ["owner", [line.lstrip("❯").strip()], False]
            blocks.append(cur)
            continue
        if cur is not None and cur[0] == "owner" and seen_marker:
            if line.startswith("  ") and line.strip():
                cur[1].append(line.strip())
                continue
            if not line.strip():
                cur = None
                continue
        if not line.strip():
            if cur is not None:
                cur[1].append("")
            continue
        if cur is None:
            speaker = leading_speaker if not seen_marker and not blocks else assistant_role
            cur = [speaker, [], False]
            blocks.append(cur)
        cur[1].append(re.sub(r"^[⏺●]\s?", "", line) if cur[0] != "owner" else line.strip())

    events: List[Event] = []
    for speaker, lines, followed_by_tool in blocks:
        body = "\n".join(lines).strip()
        if not body:
            continue
        if speaker != "owner" and followed_by_tool and is_progress(body, progress_pats):
            continue  # bare 'I'll do X' before a tool call; prose with facts stays
        if speaker == "owner":
            speaker, body = classify_user_text(body, None, user_role)
        events.append(Event(0.0, speaker, body, "terminal"))
    return events


EXEC_JOB_UNKNOWN = "exec-job:unknown"


def codex_transcript_events(entries, assistant_role, roles=None, prompt_speaker=EXEC_JOB_UNKNOWN) -> List[Event]:
    """Parse only the verified 0.173 exec rollout contract; prompts are automation.

    prompt_speaker: the prompt's real source (`exec-job:<caller>`). A job prompt is never stored as the
    owner's or the controller's words, whoever started the job.
    """
    entries = [e for e in entries if isinstance(e, dict)]
    meta = next((e.get("payload") for e in entries if e.get("type") == "session_meta"), None)
    if not isinstance(meta, dict) or not (
            isinstance(meta.get("cli_version"), str) and meta["cli_version"].startswith("0.173.")
            and meta.get("source") == "exec" and meta.get("thread_source") == "user"):
        return []
    events = []
    final_seen = False
    reply = None

    def close_turn():
        if reply is not None:
            events.append(reply)

    for e in entries:
        p = e.get("payload")
        if not isinstance(p, dict):
            continue
        is_message = e.get("type") == "response_item" and p.get("type") == "message"
        if is_message and p.get("role") == "user":
            close_turn()
            reply = None
            final_seen = False
            content = p.get("content")
            texts = []
            for b in content if isinstance(content, list) else []:
                if not isinstance(b, dict) or b.get("type") not in ("input_text", "output_text"):
                    continue
                raw = b.get("text")
                if not isinstance(raw, str) or raw.strip().startswith((
                        "# AGENTS.md instructions", "<environment_context>")):
                    continue
                body = strip_wrappers(raw)
                if body:
                    texts.append(body)
            if texts:
                events.append(Event(_ts(e), prompt_speaker, "\n\n".join(texts), "transcript",
                                    p.get("id") if isinstance(p.get("id"), str) else ""))
        elif is_message and p.get("role") == "assistant" and p.get("phase") == "final_answer":
            final_seen = True
            content = p.get("content")
            text = "\n\n".join(b["text"] for b in content if isinstance(b, dict)
                                and b.get("type") == "output_text" and isinstance(b.get("text"), str)
                                ) if isinstance(content, list) else ""
            reply = Event(_ts(e), assistant_role, text, "transcript",
                          p.get("id") if isinstance(p.get("id"), str) else "") if text.strip() else None
        elif e.get("type") == "event_msg" and p.get("type") == "task_complete" and not final_seen:
            text = p.get("last_agent_message")
            if isinstance(text, str) and text.strip():
                reply = Event(_ts(e), assistant_role, text, "transcript",
                              p.get("id") if isinstance(p.get("id"), str) else "")
    close_turn()
    return events
