"""Port of a reference app's sentence-split.ts (splitSentences, takeHeadAndTailSentences,
excerptSummaryByLength). Numbers come from that app, measured on real summaries there."""
from typing import Dict, List

MIN_SENTENCE_LENGTH = 10
MIN_EXCERPT_CHARS = 100
EXCERPT_RULES = [(300, 0, 0), (500, 2, 2), (1000, 1, 2), (float("inf"), 1, 1)]
OMISSION = " …(중략)"
_BOUNDARY = {".", "!", "?", "…", "\n"}


def _merge_short(sentences: List[Dict]) -> List[Dict]:
    if len(sentences) <= 1:
        return sentences
    result: List[Dict] = []
    for i, s in enumerate(sentences):
        is_last = s["last"] or i == len(sentences) - 1
        if is_last:
            if len(s["text"].strip()) < MIN_SENTENCE_LENGTH and result:
                result[-1]["text"] += s["text"]
                result[-1]["last"] = True
            else:
                result.append(s)
            continue
        if len(s["text"]) < MIN_SENTENCE_LENGTH and result:
            result[-1]["text"] += s["text"]
        else:
            result.append(s)
    return result


def split_sentences(content: str) -> List[str]:
    if not content:
        return []
    sentences, current = [], ""
    for ch in content:
        current += ch
        if ch in _BOUNDARY:
            sentences.append({"text": current, "last": False})
            current = ""
    if current:
        sentences.append({"text": current, "last": True})
    if sentences:
        sentences[-1]["last"] = True
    merged = _merge_short(sentences)
    if len(merged) > 1 and len(merged[0]["text"].strip()) < MIN_SENTENCE_LENGTH:
        merged[1]["text"] = merged[0]["text"] + merged[1]["text"]
        merged.pop(0)
    return [s["text"] for s in merged]


def take_head_and_tail(content: str, head: int, tail: int, marker: str = OMISSION) -> str:
    sentences = split_sentences(content)
    if not sentences:
        return ""
    if len(sentences) <= head + tail:
        return content
    h = "".join(sentences[:head]).strip()
    t = "".join(sentences[max(0, len(sentences) - tail):]).strip()
    return "%s%s%s" % (h, marker, t)


def excerpt_by_length(content: str) -> str:
    n = len(content)
    head = tail = 0
    for max_len, h, t in EXCERPT_RULES:
        if n < max_len:
            head, tail = h, t
            break
    if head == 0 and tail == 0:
        return content
    sentences = split_sentences(content)
    if len(sentences) <= head + tail:
        return content
    result = take_head_and_tail(content, head, tail)
    if len(result) < MIN_EXCERPT_CHARS and len(sentences) > head + tail + 1:
        result = take_head_and_tail(content, head, tail + 1)
    if len(result) < MIN_EXCERPT_CHARS and len(sentences) > head + tail + 2:
        result = take_head_and_tail(content, head + 1, tail + 1)
    return content if len(result) < MIN_EXCERPT_CHARS else result
