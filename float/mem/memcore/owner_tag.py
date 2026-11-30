"""Owner tags: memories that hold the owner's own words carry the 오너 tag.

Threat model: every session, Floaterm and the Telegram bridge run as the same OS user, so a local process with that
user's rights is inside the trust boundary — it could rewrite the tg inbox, access.json, a transcript or the CLI
prompt history (~/.claude/history.jsonl), and a
signing key would be just as readable. Without OS-level separation that cannot be stopped, and it is not what this
guards against. What it stops is mistakes and text dressed up as the owner: a session typing 「[오너]」, quoting
him, writing a memory file or using an owner-looking source. (The tg inbox must still be 0600 to count.)

Only provenance decides 오너; text never does, because any session can type 「[오너]」 and memory files are written
by sessions. Verified owner words come from these sources only, handed to store.add as owner_words by ingest code
(older rows are matched against 1-3 by ingest.migrate_owner_tags: whole 「[오너]」 blocks, exact, 8+ chars):
  1. the owner's Telegram chat (tg inbox records whose chat_id is the owner's, access.json)
  2. transcript lines with type=user that a person typed (tool results and injected text — task notifications,
     cross-session messages, system reminders, Floaterm lines — excluded), on a pane fed through the owner channel
  3. the CLI prompt history ~/.claude/history.jsonl (what was typed at the prompt; entries with pasted content or
     paste/image placeholders, slash commands and injected text excluded) — same trust as transcript user lines
  오너          - the row holds verified owner words.
  오너결정논리  - one verified piece holds a decision word (하자·정해·빼·금지·하지마·말고·거로·해야 …) and a reason
                  word (니깐·자나·왜냐·때문·거든·야지 …).
  오너언급      - not verified but about the owner: a line opening with [오너], an [오너 tg N…] / [오너 터미널…]
                  label, a 「…」 quote of him (오너 + particle/marker + 「), or an owner file (owner-facts, owner-persona,
                  feedback/user memory files). Searchable only: never dream-protected, never decision logic.
The three names are reserved: tagger output and callers' base_tags cannot carry them (store.add strips them).
"""
import re
from typing import Iterable, List, Optional

from . import tagger as tg

OWNER_TAG = "오너"
# Owner decision + the reason he gave, so later decisions can follow the same logic.
LOGIC_TAG = "오너결정논리"
MENTION_TAG = "오너언급"
RESERVED_TAGS = frozenset({OWNER_TAG, LOGIC_TAG, MENTION_TAG})

# "[오너]" opening a line (a speaker turn); "[오너 tg N…]" / "[오너 터미널…]" anywhere (todo items cite them).
_OWNER_LINE = re.compile(r"(?m)^[ \t]*\[오너\]|\[오너[ \t]+(?:tg|터미널)[^\]\n]*\]")
_MARKER = (r"(?:(?:터미널|원문|tg\s*\d[\d·~,\s]*|\d{1,2}/\d{1,2}(?:\s*\d{1,2}:\d[\dx])?|텔레그램|패널|말대로"
           r"|말한|말씀|물어본|지시|정한|정함|규칙)(?:에서|에|은|는|:)?)")
_SEP = r"[\s,:()\[\]·]*"
# 오너 + particle (가/는/이/의) + any markers, or 오너 + at least one marker, then 「; or the citation form
# 「(오너 「…」)」 / 「— 오너 「…」」. A bare 「오너 「KB 올려」를 기다림」 (words not said yet) does not count.
_OWNER_QUOTE = re.compile(r"(?:오너(?:님)?(?:(?:가|는|이|의)%s(?:%s%s){0,4}|%s(?:%s%s){1,4})"
                          r"|(?:^|[(—]\s*)오너\s*)「" % (_SEP, _MARKER, _SEP, _SEP, _MARKER, _SEP), re.M)
_DECISION = re.compile(r"하자|하기로|로\s?하|로\s?가|정해|정하|정했|결정|확정|바꿔|빼|넣어|금지|하지\s?마|지\s?마|말고"
                       r"|무조건|항상|반드시|절대|해라|하라|그만|없애|아니(?:야|라|지)|필요\s?없|안\s?돼|거로|걸로|바꾸|해야|가야"
                       r"|(?:열어|해|줘|둬|내|돌려|가자)(?=[.!?~\s」]|$)", re.M)
_REASON = re.compile(r"니깐|니까|자나|잖아|왜냐|때문|이유|거든|야지|라서|Why:|\*\*Why")


def verified_reason(*, owner_words: Optional[List[str]] = None, **_ignored) -> Optional[str]:
    """Why the row is verifiably the owner's, or None. Scope, sender and source never count on their own."""
    if owner_words and any((w or "").strip() for w in owner_words):
        return "owner-words"
    return None


_OWNER_FILE = re.compile(r"^(?:owner-facts|owner-persona)|^memory-file:(?:.*[:/])?(?:feedback|user)[-_]")


def mention_reason(text: str, source: str = "") -> Optional[str]:
    """Unverified sign that the row is about the owner."""
    body = text or ""
    if _OWNER_LINE.search(body):
        return "owner-line"
    if _OWNER_QUOTE.search(body):
        return "quote"
    if _OWNER_FILE.match(source or ""):
        return "owner-file"
    return None


def verified_words(*, owner_words: Optional[List[str]] = None, **_ignored) -> List[str]:
    """The owner's verified words of a row (only what a trusted ingest path handed in)."""
    return [w for w in owner_words or [] if (w or "").strip()]


def is_owner_logic(**kw) -> bool:
    """A decision and its reason in the same piece of the owner's verified words."""
    return any(_DECISION.search(w) and _REASON.search(w) for w in verified_words(**kw))


def strip_reserved(base_tags: Optional[List[str]]) -> Optional[List[str]]:
    """Drop reserved owner tag names from model/caller tags (only provenance may set them)."""
    if base_tags is None:
        return None
    return [t for t in base_tags if tg.base_of(t) not in RESERVED_TAGS]


def owner_tags(tags: List[str], existing_scope_tags: Iterable[str], *, text: str, source: str = "",
               owner_words: Optional[List[str]] = None, **_ignored) -> List[str]:
    """tags plus 오너/N (+ 오너결정논리/N) for verified owner words, or 오너언급/N for an unverified owner row."""
    out = list(tags)
    existing = list(existing_scope_tags)
    have = {tg.base_of(t) for t in out}
    if verified_reason(owner_words=owner_words):
        if OWNER_TAG not in have:
            out += tg.auto_index([OWNER_TAG], existing)
        if LOGIC_TAG not in have and is_owner_logic(owner_words=owner_words):
            out += tg.auto_index([LOGIC_TAG], existing)
    elif mention_reason(text, source) and MENTION_TAG not in have:
        out += tg.auto_index([MENTION_TAG], existing)
    return out
