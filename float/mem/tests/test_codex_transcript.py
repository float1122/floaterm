"""Synthetic fixtures for the verified Codex exec rollout contract."""
import json

import pytest

from memcore.clean import codex_transcript_events
from memcore import live, store
from memcore.redact import MASK

# Job prompts are labelled with their real source, never as the controller's words.
EXEC_JOB = "exec-job:unknown"


def meta(**changes):
    return {"type": "session_meta", "payload": dict(
        cli_version="0.173.0", source="exec", thread_source="user", **changes)}


def message(role, text, phase=None):
    return {"timestamp": "2026-12-03T01:00:00Z", "type": "response_item", "payload": {
        "type": "message", "role": role, "phase": phase, "id": role + "-id",
        "content": [{"type": "input_text" if role == "user" else "output_text", "text": text}]}}


def done(text="Reply"):
    return {"timestamp": "2026-12-03T01:00:01Z", "type": "event_msg", "payload": {
        "type": "task_complete", "last_agent_message": text, "id": "done-id"}}


def turn(prompt="Prompt", reply="Reply"):
    return [message("user", prompt), message("assistant", reply, "final_answer")]


def write(path, entries, mode="w"):
    with path.open(mode, encoding="utf-8") as f:
        for entry in entries:
            f.write(json.dumps(entry) + "\n")


def texts(conn):
    return [tuple(r) for r in conn.execute("SELECT speaker, text FROM pending_events ORDER BY id")]


def test_exec_happy_path():
    user = message("user", "<system-reminder>hidden</system-reminder>Prompt")
    user["payload"]["content"] += [
        {"type": "input_text", "text": "  # AGENTS.md instructions secret context"},
        {"type": "input_text", "text": "\n<environment_context>context</environment_context>"}]
    entries = [meta(), message("developer", "instructions"), user,
               message("assistant", "Progress", "commentary")]
    for kind in ("reasoning", "function_call", "function_call_output", "custom_tool_call",
                 "custom_tool_call_output", "additional_tools", "agent_message"):
        entries.append({"type": "response_item", "payload": {"type": kind, "text": "noise"}})
    entries += [message("assistant", "Reply", "final_answer"), done()]
    ev = codex_transcript_events(entries, "appa")
    assert [(e.speaker, e.text) for e in ev] == [(EXEC_JOB,"Prompt"), ("appa", "Reply")]
    assert all(e.channel == "transcript" and e.ts > 0 for e in ev)
    assert [e.ref for e in ev] == ["user-id", "assistant-id"]
    assert all(e.speaker != "owner" for e in ev)


def test_fallback_and_per_turn_dedup():
    ev = codex_transcript_events([meta(), message("user", "First"), done("Fallback"),
                                 *turn("Second", "Final"), done("Mirror")], "appa")
    assert [(e.speaker, e.text) for e in ev] == [
        (EXEC_JOB,"First"), ("appa", "Fallback"), (EXEC_JOB,"Second"), ("appa", "Final")]
    assert ev[1].ref == "done-id"


@pytest.mark.parametrize("change", [
    {"cli_version": "0.174.0"}, {"cli_version": None}, {"source": {"subagent": {}}},
    {"thread_source": "subagent"}, {"source": "interactive"}, {"source": "unknown"},
    {"source": None},
])
def test_unsupported_meta(change):
    m = meta()
    m["payload"].update(change)
    assert codex_transcript_events([m, *turn()], "appa") == []


def test_missing_and_first_meta_only():
    assert codex_transcript_events(turn(), "appa") == []
    assert codex_transcript_events([{"type": "session_meta", "payload": None}, meta(), *turn()], "appa") == []


def test_malformed_entries():
    entries = [None, [], "bad", 4, {"payload": []}, {"type": "response_item", "payload": None},
               {"type": "response_item", "payload": {"type": "message", "role": "user",
                                                        "content": [None, {}, {"type": "input_text", "text": 7}]}},
               {"type": "response_item", "payload": {"type": "message", "role": "assistant",
                                                        "phase": "final_answer", "content": "bad"}}]
    assert codex_transcript_events([meta(), *entries, *turn()], "appa")[-1].text == "Reply"


def test_live_incremental_redaction_and_late_mirror(tmp_path):
    c = store.connect(":memory:")
    p = tmp_path / "rollout.jsonl"
    secret = "sk-proj-" + ("Ab1Cd2Ef3Gh4Ij5Kl6Mn7Op8Qr9St0UvWxYz" * 2)[:40]
    write(p, [meta(), *turn(reply="Key " + secret)])
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 2
    assert texts(c) == [(EXEC_JOB,"Prompt"), ("appa", "Key " + MASK)]
    write(p, [done("Key " + secret)], "a")
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 0
    write(p, [*turn("Next", "Second"), done("Second")], "a")
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 2
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex", final=True) == 0
    assert texts(c)[-2:] == [(EXEC_JOB,"Next"), ("appa", "Second")]


def test_partial_write_and_trailing_turn(tmp_path):
    c = store.connect(":memory:")
    p = tmp_path / "rollout.jsonl"
    write(p, [meta(), message("user", "Prompt"), message("assistant", "Progress", "commentary")])
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 0
    assert c.execute("SELECT value FROM ingest_state").fetchone()[0] == "0"
    line = json.dumps(message("assistant", "Reply", "final_answer"))
    with p.open("a") as f:
        f.write(line[:20])
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 0
    with p.open("a") as f:
        f.write(line[20:] + "\n")
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 2
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 0
    write(p, [message("user", "Unfinished")], "a")
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 0
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex", final=True) == 1
    assert texts(c)[-1] == (EXEC_JOB,"Unfinished")


def test_live_fallback_and_malformed_lines(tmp_path):
    c = store.connect(":memory:")
    p = tmp_path / "rollout.jsonl"
    write(p, [meta(), None, [], message("user", "Prompt")])
    with p.open("a") as f:
        f.write("not json\n")
    write(p, [done()], "a")
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 2
    assert texts(c) == [(EXEC_JOB,"Prompt"), ("appa", "Reply")]


def test_unknown_client(tmp_path):
    with pytest.raises(ValueError, match="Unknown transcript client"):
        live.feed_transcript(store.connect(":memory:"), "k", str(tmp_path / "missing"), "appa", client="other")


def test_late_final_after_consumed_fallback_is_not_duplicated(tmp_path):
    c = store.connect(":memory:")
    p = tmp_path / "rollout.jsonl"
    write(p, [meta(), message("user", "Prompt"), done()])
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 2
    write(p, [message("assistant", "Reply", "final_answer"), done()], "a")
    assert live.feed_transcript(c, "k", str(p), "appa", client="codex") == 0
    assert texts(c) == [(EXEC_JOB,"Prompt"), ("appa", "Reply")]
