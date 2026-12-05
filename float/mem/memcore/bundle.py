"""Group owner bursts (+ replies given meanwhile) into one memory.

Rule: messages within the bundle window (config, owner default 180 s)
of each other are one bundle, replies included; the bundle closes when nothing new arrives
for the window. The bundle is stored as the raw conversation (the reference memory engine stores
question/reply verbatim). No summary line: reference engines summarise with an LLM,
which mem does not call.
"""
import re
import unicodedata
from dataclasses import dataclass, field
from typing import Callable, List, Optional

from . import config
from .clean import Event

# Every character str.splitlines() breaks on; a body may only break lines with "\n".
_LINE_BREAKS = re.compile(r"\r\n?|[\x0b\x0c\x1c\x1d\x1e\x85  ]")
# Brackets a reader may take for a speaker label once NFKC has folded full-width forms (［ becomes [).
_LABEL_OPENERS = "[【〔〖〘〚⟦❲⁅"
# Characters that render blank but are not whitespace or format characters: Hangul fillers, the braille
# blank, the Mongolian vowel separator.
_BLANK_LETTERS = "ᅟᅠㅤﾠ⠀᠎"
# Categories with no glyph of their own: separators, controls, format characters, combining marks
# (a mark first on a line draws nothing visible before the bracket).
_INVISIBLE_CATEGORIES = {"Zs", "Zl", "Zp", "Cc", "Cf", "Mn", "Me"}


def _label_start(line: str) -> int:
    """Index of the first visible character when it opens a label, else -1. Everything that draws no glyph
    is skipped (whitespace incl. NBSP and U+3000, format characters like ZWSP, BOM and RLO, combining marks,
    blank fillers); the character is compared after NFKC, so full-width ［ counts as [."""
    for i, ch in enumerate(line):
        if ch.isspace() or unicodedata.category(ch) in _INVISIBLE_CATEGORIES or ch in _BLANK_LETTERS:
            continue
        folded = unicodedata.normalize("NFKC", ch)
        return i if ch in _LABEL_OPENERS or folded[:1] in _LABEL_OPENERS else -1
    return -1


def escape_body(body: str) -> str:
    """A body line after the first that opens with `[` would read as a new speaker turn (a forged `[오너] …`
    inside a job's reply); it gets a backslash, `\\[오너] …`, so it stays visible but is never a label.
    Invisible or full-width disguises (`\\u200b[오너]`, `\\u3000［오너］`, `【오너】`) are caught the same way."""
    first, sep, rest = _LINE_BREAKS.sub("\n", body).partition("\n")
    lines = []
    for line in rest.split("\n"):
        start = _label_start(line)
        lines.append(line if start < 0 else line[:start] + "\\" + line[start:])
    return first + sep + "\n".join(lines)

DEFAULT_WINDOW = float(config.OWNER_DEFAULTS["bundle_window_sec"])
# Transcript turns: a Claude reply can take many minutes after the owner's message, so an
# owner message whose reply is still missing keeps the bundle open for up to this long.
REPLY_WAIT = 3600.0
TRANSCRIPT = "transcript"


@dataclass
class Bundle:
    events: List[Event] = field(default_factory=list)

    @property
    def owner_events(self):
        return [e for e in self.events if e.speaker == "owner"]

    @property
    def first_ts(self):
        return next((e.ts for e in self.events if e.ts), 0.0)

    @property
    def last_ts(self):
        return max((e.ts for e in self.events), default=0.0)

    @property
    def last_owner_ts(self):
        return max((e.ts for e in self.owner_events), default=0.0)

    def render(self, label: Callable[[str], str]) -> str:
        lines = []
        seen = set()
        for e in self.events:
            key = (e.speaker, e.text.strip())
            if key in seen:
                continue
            seen.add(key)
            tag = "[%s]" % label(e.speaker)
            body = e.text.strip()
            if body.startswith(tag):
                body = body[len(tag):].strip()  # floaterm-alert already prefixes its own label
            # the owner's own lines stay verbatim (owner-word checks compare them exactly)
            lines.append("%s %s" % (tag, body if e.speaker == "owner" else escape_body(body)))
        return "\n".join(lines)


class Bundler:
    def __init__(self, window: float = DEFAULT_WINDOW):
        self.window = window
        self.open: Optional[Bundle] = None

    @staticmethod
    def _awaiting_reply(b: "Bundle") -> bool:
        last = b.events[-1]
        return last.speaker == "owner" and last.channel == TRANSCRIPT

    def _continues(self, ev: Event) -> bool:
        b = self.open
        if b is None:
            return False
        if not ev.ts or not b.last_ts:
            return True  # no clock (screen paste): treat as continuous
        if self._awaiting_reply(b) and ev.channel == TRANSCRIPT and ev.ts - b.last_owner_ts <= REPLY_WAIT:
            return True  # the reply (or a message queued while Claude works) belongs here
        return ev.ts - b.last_ts <= self.window

    def feed(self, ev: Event) -> List[Bundle]:
        closed = []
        if self.open is not None and not self._continues(ev):
            closed.append(self.open)
            self.open = None
        if self.open is None:
            self.open = Bundle()
        self.open.events.append(ev)
        return closed

    def flush(self, now: Optional[float] = None) -> List[Bundle]:
        """Close the open bundle if its timer ran out (now=None closes unconditionally)."""
        b = self.open
        if b is None:
            return []
        if now is not None:
            if now - b.last_ts <= self.window:  # same rule as feed()
                return []
            if self._awaiting_reply(b) and now - b.last_owner_ts <= REPLY_WAIT:
                return []
        self.open = None
        return [b]


def bundle_all(events: List[Event], window: float = DEFAULT_WINDOW) -> List[Bundle]:
    bundler = Bundler(window)
    out: List[Bundle] = []
    for ev in sorted(events, key=lambda e: e.ts) if all(e.ts for e in events) else events:
        out.extend(bundler.feed(ev))
    out.extend(bundler.flush())
    return out
