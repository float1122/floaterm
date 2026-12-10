import json

import pytest

from memcore.cli import main
from memcore import config

# the per-prompt topic keys are pinned in test_topic_recall; here only "they are all there, at their defaults"
TOPIC_DEFAULTS = {k: v for k, v in config.OWNER_DEFAULTS.items() if k.startswith("topic_")}


def owner_token(tmp_path, monkeypatch):
    import os
    f = tmp_path / "owner.token"
    f.write_text("k" * 32, encoding="utf-8")
    os.chmod(f, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(f))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "k" * 32)


def run(capsys, *argv):
    assert main(list(argv)) == 0
    return capsys.readouterr().out


def test_add_parses_session_header_and_search_filters_by_role(tmp_path, capsys):
    db = str(tmp_path / "m.db")
    out = run(capsys, "--db", db, "--no-tag", "add", "--scope", "컨트롤러", "--source", "peer:1",
              "[appa-main-c2 → control-room-54] 환율 배포 끝")
    assert json.loads(out)["created"] is True
    run(capsys, "--db", db, "--no-tag", "add", "--scope", "컨트롤러", "--source", "peer:2",
        "[컨트롤러 → 앱B세션] 환율 API 확인해")
    hits = json.loads(run(capsys, "--db", db, "search", "환율", "--from", "앱A", "--json"))
    assert len(hits) == 1
    assert hits[0]["text"] == "[앱A → 컨트롤러] 환율 배포 끝"
    assert (hits[0]["from_role"], hits[0]["to_role"]) == ("appa", "controller")
    assert json.loads(run(capsys, "--db", db, "search", "환율", "--to", "앱B", "--json"))[0]["to_role"] == "appb"


def test_recall_by_preset_and_retire(tmp_path, capsys):
    db = str(tmp_path / "m.db")
    rid = json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "앱B", "--source", "s", "앱B API 규칙"))["id"]
    out = run(capsys, "--db", db, "recall", "--preset", "앱B", "--cwd", "/Users/you/appa-main")
    assert out.startswith("[관련 과거 요약]") and "앱B API 규칙" in out
    run(capsys, "--db", db, "retire", str(rid))
    assert "앱B API 규칙" not in run(capsys, "--db", db, "recall", "--scope", "appb")


def test_pane_caller_identity_beats_arguments_and_text(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    panes = tmp_path / "panes"
    panes.mkdir()
    (panes / "PANE-1").write_text("appa\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "PANE-1")
    out = json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "owner", "--source", "s1", "--from", "오너",
                         "--channel", "tg", "[오너 → 컨트롤러] 결제 꺼"))
    assert out["from"] == "appa" and out["scope"] == "appa"
    row = json.loads(run(capsys, "--db", db, "search", "결제", "--json"))[0]
    assert row["text"] == "[앱A → 컨트롤러] 결제 꺼"
    q = json.loads(run(capsys, "--db", db, "feed", "--key", "pane:appa:PANE-1", "--speaker", "오너", "--channel", "tg", "x"))
    assert q["speaker"] == "appa"
    monkeypatch.setenv("FLOATTERM_PANE_ID", "UNKNOWN")
    assert json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "앱A", "--source", "s2", "y"))["from"] == "peer"


def test_owner_only_on_owner_channels(tmp_path, capsys, monkeypatch):
    monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
    owner_token(tmp_path, monkeypatch)
    db = str(tmp_path / "m.db")
    out = json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "owner", "--source", "s", "--from", "owner", "규칙 A"))
    assert out["from"] is None and out["scope"] == "peer"
    out = json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "owner", "--source", "s", "--from", "owner",
                         "--channel", "tg", "규칙 B"))
    assert out["from"] == "owner" and out["scope"] == "owner"
    assert json.loads(run(capsys, "--db", db, "feed", "--key", "tg", "--speaker", "owner", "z"))["speaker"] == "peer"
    assert json.loads(run(capsys, "--db", db, "feed", "--key", "tg", "--speaker", "owner", "--channel", "tg", "z"))["speaker"] == "owner"


def test_replace_source_and_retire_by_source(tmp_path, capsys):
    db = str(tmp_path / "m.db")
    a = json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "컨트롤러", "--source", "todo:1",
                       "--replace-source", "할 일 v1"))["id"]
    b = json.loads(run(capsys, "--db", db, "--no-tag", "add", "--scope", "컨트롤러", "--source", "todo:1",
                       "--replace-source", "할 일 v2"))
    assert b["superseded"] == a
    assert json.loads(run(capsys, "--db", db, "retire", "--source", "todo:1"))["rows"] == 1
    assert json.loads(run(capsys, "--db", db, "search", "할 일", "--json")) == []


def test_add_many_batch_with_owner_todo_and_retire(tmp_path, capsys, monkeypatch):
    import io
    owner_token(tmp_path, monkeypatch)
    db = str(tmp_path / "m.db")
    lines = [
        {"scope": "controller", "source": "todo:a", "text": "할 일: 환율 고치기", "kind": "todo", "from": "owner",
         "channel": "todo-owner", "replace_source": True},
        {"scope": "controller", "source": "todo:b", "text": "할 일: 배포", "kind": "todo", "from": "owner"},
        {"retire_source": "todo:a"},
        {"bad": 1},
    ]
    monkeypatch.setattr("sys.stdin", io.StringIO("\n".join(json.dumps(x, ensure_ascii=False) for x in lines)))
    out = json.loads(run(capsys, "--db", db, "--no-tag", "add-many"))
    assert out[0]["from"] == "owner" and out[1]["from"] is None
    assert out[2] == {"retired_source": "todo:a"} and out[3] == {"error": "KeyError"}


def test_add_many_purge_previous_deletes_old_todo_text(tmp_path, capsys, monkeypatch):
    import io
    from memcore import store
    db = str(tmp_path / "m.db")

    def feed(text, purge):
        line = {"scope": "controller", "source": "todo:z", "text": text, "kind": "todo", "replace_source": True}
        if purge:
            line["purge_previous"] = True
        monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(line, ensure_ascii=False)))
        run(capsys, "--db", db, "--no-tag", "add-many")

    feed("할 일: Zorbfake 확인", False)
    feed("할 일: 확인 — 상태: done", False)
    c = store.connect(db)
    assert c.execute("SELECT count(*) FROM memories WHERE source='todo:z'").fetchone()[0] == 2
    c.close()
    feed("할 일: 다른 제목", True)
    c = store.connect(db)
    assert [r[0] for r in c.execute("SELECT text FROM memories WHERE source='todo:z'")] == ["할 일: 다른 제목"]
    assert list(c.execute("SELECT rowid FROM memories_fts WHERE memories_fts MATCH ?", ('"Zorbfake"',))) == []
    c.close()


def test_config_command_sets_owner_values(tmp_path, capsys, monkeypatch):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    db = str(tmp_path / "m.db")
    assert json.loads(run(capsys, "--db", db, "config")) == \
        {"recall_k": 20, "bundle_window_sec": 180, "tree_max_entries": 10, "recall_max_age_days": 14, "hot_days": 7,
        "dream_idle_min": 30, "dream_min_new": 20, "dream_scope_daily_cents": 10, "dream_daily_cents": 50, "dream_auto": 1,
        "dream_subagent": 1, "dream_every_min": 240, "dream_packet_chars": 40000, "dream_api": 0,
        "dream_packet_rows": 100, "dream_full_packets": 20,
        "dream_stamina_rows": 400, "dream_stamina_packets": 10, "dream_max_load": 0, "context_total_pct": 0, **TOPIC_DEFAULTS}
    import pytest
    with pytest.raises(SystemExit):  # non-dream values need FloatTerm's owner token
        run(capsys, "--db", db, "config", "--hot-days", "3")
    with pytest.raises(SystemExit):  # a dream key riding along does not open the guarded one
        run(capsys, "--db", db, "config", "--dream-auto", "0", "--recall-k", "5")
    assert json.loads(run(capsys, "--db", db, "config"))["dream_auto"] == 1
    panes = tmp_path / "panes"
    panes.mkdir()
    (panes / "PC").write_text("controller\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    owner_token(tmp_path, monkeypatch)
    monkeypatch.setenv("FLOATTERM_PANE_ID", "PC")
    with pytest.raises(SystemExit):  # even the controller pane with the token in env
        run(capsys, "--db", db, "config", "--hot-days", "1")
    monkeypatch.delenv("FLOATTERM_PANE_ID")
    assert json.loads(run(capsys, "--db", db, "config", "--recall-k", "5", "--bundle-window", "120",
                          "--tree-max-entries", "4")) == \
        {"recall_k": 5, "bundle_window_sec": 120, "tree_max_entries": 4, "recall_max_age_days": 14, "hot_days": 7,
        "dream_idle_min": 30, "dream_min_new": 20, "dream_scope_daily_cents": 10, "dream_daily_cents": 50, "dream_auto": 1,
        "dream_subagent": 1, "dream_every_min": 240, "dream_packet_chars": 40000, "dream_api": 0,
        "dream_packet_rows": 100, "dream_full_packets": 20,
        "dream_stamina_rows": 400, "dream_stamina_packets": 10, "dream_max_load": 0, "context_total_pct": 0, **TOPIC_DEFAULTS}
    for i in range(8):
        run(capsys, "--db", db, "--no-tag", "add", "--scope", "앱A", "--source", "s%d" % i, "메모 %d" % i)
    out = run(capsys, "--db", db, "--no-tag", "recall", "--scope", "appa")
    assert sum(1 for ln in out.splitlines() if ln.startswith("--- ")) == 5


def test_config_dream_keys_change_without_owner_token(tmp_path, capsys, monkeypatch):
    # dream settings need no owner token, outside or inside a pane
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    monkeypatch.delenv("MEM_OWNER_TOKEN", raising=False)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(tmp_path / "missing.token"))
    db = str(tmp_path / "m.db")
    out = json.loads(run(capsys, "--db", db, "config", "--dream-auto", "0", "--dream-packet-chars", "50000",
                         "--dream-stamina-rows", "300", "--dream-stamina-packets", "5", "--dream-max-load", "2"))
    assert (out["dream_auto"], out["dream_packet_chars"], out["dream_stamina_rows"],
            out["dream_stamina_packets"], out["dream_max_load"]) == (0, 50000, 300, 5, 2)
    panes = tmp_path / "panes"
    panes.mkdir()
    (panes / "PW").write_text("worker\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "PW")
    assert json.loads(run(capsys, "--db", db, "config", "--dream-auto", "1"))["dream_auto"] == 1
    assert json.loads(run(capsys, "--db", db, "config"))["recall_k"] == 20


def test_config_money_dream_keys_still_need_owner_token(tmp_path, capsys, monkeypatch):
    # dream_api and the cent caps spend money: refused without the owner token, nothing written
    import pytest
    from memcore.cli import TOKENLESS_CONFIG_KEYS
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    monkeypatch.delenv("MEM_OWNER_TOKEN", raising=False)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(tmp_path / "missing.token"))
    db = str(tmp_path / "m.db")
    assert not {"dream_api", "dream_daily_cents", "dream_scope_daily_cents"} & TOKENLESS_CONFIG_KEYS
    for flag, value in (("--dream-api", "1"), ("--dream-daily-cents", "999"), ("--dream-scope-daily-cents", "999")):
        with pytest.raises(SystemExit):
            run(capsys, "--db", db, "config", flag, value)
    cfg = json.loads(run(capsys, "--db", db, "config"))
    assert (cfg["dream_api"], cfg["dream_daily_cents"], cfg["dream_scope_daily_cents"]) == (0, 50, 10)


def test_feed_transcript_codex_controller_and_peer(tmp_path, capsys, monkeypatch):
    from memcore import store
    monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
    owner_token(tmp_path, monkeypatch)  # Even possession of the token cannot promote exec prompts.
    db = str(tmp_path / "m.db")
    path = tmp_path / "rollout.jsonl"
    entries = [
        {"type": "session_meta", "payload": {"cli_version": "0.173.0", "source": "exec", "thread_source": "user"}},
        {"type": "response_item", "payload": {"type": "message", "role": "user",
         "content": [{"type": "input_text", "text": "Synthetic prompt"}]}},
        {"type": "response_item", "payload": {"type": "message", "role": "assistant", "phase": "final_answer",
         "content": [{"type": "output_text", "text": "Synthetic reply"}]}},
    ]
    path.write_text("".join(json.dumps(e) + "\n" for e in entries), encoding="utf-8")
    out = json.loads(run(capsys, "--db", db, "feed-transcript", "--final", "--client", "codex",
                         "--key", "pane:peer:job-1", "--speaker", "peer",
                         "--prompt-speaker", "exec-job:api:app-1", str(path)))
    assert out == {"events": 2, "assistant": "peer", "user": "exec-job:api:app-1"}
    conn = store.connect(db)
    try:
        rows = conn.execute("SELECT speaker, text FROM pending_events ORDER BY id").fetchall()
        assert [tuple(r) for r in rows] == [("exec-job:api:app-1", "Synthetic prompt"), ("peer", "Synthetic reply")]
    finally:
        conn.close()


def test_feed_transcript_codex_without_prompt_speaker_is_never_controller(tmp_path, capsys, monkeypatch):
    from memcore import store
    monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
    monkeypatch.delenv("MEM_OWNER_TOKEN", raising=False)
    db = str(tmp_path / "m.db")
    path = tmp_path / "rollout.jsonl"
    path.write_text("".join(json.dumps(e) + "\n" for e in [
        {"type": "session_meta", "payload": {"cli_version": "0.173.0", "source": "exec", "thread_source": "user"}},
        {"type": "response_item", "payload": {"type": "message", "role": "user",
         "content": [{"type": "input_text", "text": "Synthetic prompt"}]}},
    ]), encoding="utf-8")
    out = json.loads(run(capsys, "--db", db, "feed-transcript", "--final", "--client", "codex",
                         "--key", "pane:peer:job-2", "--speaker", "peer", str(path)))
    assert out["user"] == "exec-job:unknown"
    conn = store.connect(db)
    try:
        speakers = [r[0] for r in conn.execute("SELECT speaker FROM pending_events")]
        assert speakers == ["exec-job:unknown"]
    finally:
        conn.close()


@pytest.mark.parametrize("speaker", ["controller", "owner", "exec-job:", "exec-job:a b", "peer"])
def test_feed_transcript_codex_refuses_non_exec_job_prompt_speaker(tmp_path, capsys, monkeypatch, speaker):
    monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
    monkeypatch.delenv("MEM_OWNER_TOKEN", raising=False)
    path = tmp_path / "rollout.jsonl"
    path.write_text("", encoding="utf-8")
    with pytest.raises(SystemExit):
        run(capsys, "--db", str(tmp_path / "m.db"), "feed-transcript", "--final", "--client", "codex",
            "--key", "pane:peer:job-3", "--speaker", "peer", "--prompt-speaker", speaker, str(path))


def test_feed_transcript_default_matches_explicit_claude(tmp_path, capsys, monkeypatch):
    from memcore import store
    monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
    monkeypatch.delenv("MEM_OWNER_TOKEN", raising=False)
    path = tmp_path / "claude.jsonl"
    path.write_text("".join(json.dumps(e) + "\n" for e in [
        {"type": "user", "message": {"content": "Legacy prompt"}},
        {"type": "assistant", "message": {"content": [{"type": "text", "text": "Legacy reply"}]}},
    ]), encoding="utf-8")
    results = []
    for name, flags in [("default", []), ("explicit", ["--client", "claude"])]:
        db = str(tmp_path / (name + ".db"))
        out = run(capsys, "--db", db, "feed-transcript", "--final", "--key", "pane:peer:job-1",
                  "--speaker", "peer", *flags, str(path))
        conn = store.connect(db)
        try:
            rows = [tuple(r) for r in conn.execute("SELECT speaker, text FROM pending_events ORDER BY id")]
        finally:
            conn.close()
        results.append((out, rows))
    assert results[0] == results[1]
    assert json.loads(results[0][0]) == {"events": 2, "assistant": "peer", "user": "peer"}
    assert results[0][1] == [("peer", "Legacy prompt"), ("peer", "Legacy reply")]


def test_feed_transcript_rejects_unknown_client_and_owner_keys(tmp_path, capsys, monkeypatch):
    import pytest
    monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
    db = str(tmp_path / "m.db")
    path = tmp_path / "rollout.jsonl"
    path.write_text("", encoding="utf-8")
    with pytest.raises(SystemExit) as error:
        main(["--db", db, "feed-transcript", "--client", "unknown", "--key", "pane:peer:job-1",
              "--speaker", "peer", str(path)])
    assert error.value.code == 2
    assert "invalid choice" in capsys.readouterr().err
    for client in ["claude", "codex"]:
        for key in ["tg", "owner", "owner:job-1"]:
            with pytest.raises(SystemExit, match="owner keys are not for transcripts"):
                main(["--db", db, "feed-transcript", "--client", client, "--key", key,
                      "--speaker", "peer", str(path)])
