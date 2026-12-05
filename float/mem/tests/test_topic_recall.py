"""Per-prompt topic memory: budget grows with room, relevance ranking with a floor, prompt tags with a short
timeout, per-session dedupe, short follow-ups, older/cold fallback, and the post-compaction query."""
import io
import json
import os
import time

import pytest

from memcore import budget, cli, config, store, topic_state
from memcore.cli import main

NOW = time.mktime(time.strptime("2026-12-04 12:00", "%Y-%m-%d %H:%M"))


def ts(days_ago: float) -> str:
    return time.strftime("%Y-%m-%dT%H:%M:%S+0900", time.localtime(NOW - days_ago * 86400))


def run(capsys, *argv):
    assert main(list(argv)) == 0
    return capsys.readouterr().out


def filler(c, n=200):
    for i in range(n):
        store.add(c, scope="appa", source="f%d" % i, text="평범한 작업 기록 %d 진행" % i, ts=ts(1))


def _usage(path, used_pct, size=1000000, session="s1"):
    path.write_text(json.dumps({"session_id": session, "context_window": {
        "context_window_size": size, "used_percentage": used_pct}}), encoding="utf-8")


# ---- ① budget scales with the room left, capped at the compact line -------------------------

def test_budget_grows_above_the_old_cap_when_the_session_has_room(tmp_path, monkeypatch):
    usage = tmp_path / "u.json"
    hook = {"session_id": "s1"}
    _usage(usage, 0.0)
    # 50% of 1M, share 2% -> 10,000, capped at topic_max_chars 6,000
    assert budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) == 6000
    _usage(usage, 25.0)                       # half the room used: halfway between 1,200 and 6,000
    assert budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) == 3600
    _usage(usage, 49.95)                      # ~500 tokens left: 90% of that (safety margin)
    assert 449 <= budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) <= 450
    _usage(usage, 50.0)
    assert budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) == 0
    assert budget.scaled_topic_chars(0, str(usage), hook, 1200, 6000, 2) is None     # off: fixed limit
    assert budget.scaled_topic_chars(50, str(tmp_path / "missing"), hook, 1200, 6000, 2) is None
    _usage(usage, 0.0, size=200000)           # small window: 100k x 2% = 2,000
    assert budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) == 2000


def test_compact_line_caps_the_budget_and_recall(tmp_path, monkeypatch):
    usage = tmp_path / "u.json"
    hook = {"session_id": "s1"}
    monkeypatch.setenv("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "30")
    _usage(usage, 29.9)                       # 50% asked, but the session compacts at 30%: 1,000 left
    assert budget.remaining_tokens(50, str(usage), hook) == 1000
    assert budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) == 900   # 90% of the 1,000 left
    _usage(usage, 31.0)
    assert budget.scaled_topic_chars(50, str(usage), hook, 1200, 6000, 2) == 0
    assert budget.remaining_tokens(50, str(usage), hook) < 0
    monkeypatch.setenv("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "junk")
    assert budget.remaining_tokens(50, str(usage), hook) == 190000


def test_topic_config_keys_have_safe_defaults_and_need_the_owner_token(tmp_path, capsys, monkeypatch):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    cfg = config.load()
    assert (cfg["topic_max_chars"], cfg["topic_k"], cfg["topic_snippet_chars"], cfg["topic_terms"]) == (6000, 12, 400, 6)
    assert (cfg["topic_max_age_days"], cfg["topic_tag_ms"], cfg["topic_min_rel_pct"]) == (14, 1500, 40)
    with pytest.raises(SystemExit):
        run(capsys, "--db", str(tmp_path / "m.db"), "config", "--topic-max-chars", "4000")
    with pytest.raises(ValueError):
        config.save({"topic_tag_ms": 9000})   # the hook has 8 s
    assert config.save({"topic_max_chars": 4000})["topic_max_chars"] == 4000
    tok = tmp_path / "owner.token"
    tok.write_text("k" * 32, encoding="utf-8")
    os.chmod(tok, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(tok))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "k" * 32)
    got = json.loads(run(capsys, "--db", str(tmp_path / "m.db"), "config", "--topic-k", "20", "--topic-tag-ms", "0"))
    assert (got["topic_k"], got["topic_tag_ms"], got["topic_max_chars"]) == (20, 0, 4000)


def test_cli_topic_uses_the_bigger_budget_with_room(tmp_path, capsys, monkeypatch):
    cfg = tmp_path / "c.json"
    cfg.write_text(json.dumps({"context_total_pct": 50}), encoding="utf-8")
    monkeypatch.setenv("MEM_CONFIG", str(cfg))
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    for i in range(30):
        store.add(c, scope="appa", source="t%d" % i, text="노을빛 배포 기록 %d. " % i + "가" * 400 + ".",
                  ts=store._now_iso())
    c.close()
    usage = tmp_path / "u.json"
    _usage(usage, 1.0)

    def topic(*extra):
        monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"session_id": "s1", "prompt": "노을빛 배포 어떻게 됐어?"})))
        return run(capsys, "--db", db, "topic", "--hook-json", "--scope", "appa", *extra)

    out = topic("--usage", str(usage))
    assert 4000 < len(out) <= 6000 and out.count("\n- #") == 12   # topic_k rows, ~400-char snippets
    os.remove(os.path.join(str(tmp_path), "topic-state", "s1.json"))
    assert len(topic()) <= store.TOPIC_MAX_CHARS                 # no status line: the old fixed 1,200


# ---- ② relevance ranking and the floor ---------------------------------------------------------

def test_rows_on_more_rare_words_beat_newer_rows_on_one():
    c = store.connect(":memory:")
    filler(c)
    both = store.add(c, scope="appa", source="a", text="노을빛 결제창 환불 버튼 고침", ts=ts(5)).id
    one = store.add(c, scope="appa", source="b", text="노을빛 로고 바꿈", ts=ts(0)).id
    out = store.topic(c, "노을빛 결제창 환불 어떻게 됐어", scopes=["appa"], now=NOW)
    ids = [int(ln.split()[1][1:]) for ln in out.splitlines() if ln.startswith("- #")]
    assert ids[0] == both
    assert "관련순" in out.splitlines()[0] and out.startswith("[주제 기억 — 키워드: ")
    assert one not in ids                     # one shared word of three: under the 40% floor


def test_same_relevance_newer_first():
    c = store.connect(":memory:")
    filler(c)
    old = store.add(c, scope="appa", source="a", text="달무리 서버 이전 계획", ts=ts(10)).id
    new = store.add(c, scope="appa", source="b", text="달무리 서버 이전 끝남", ts=ts(1)).id
    out = store.topic(c, "달무리 서버 이전 상황", scopes=["appa"], now=NOW)
    ids = [int(ln.split()[1][1:]) for ln in out.splitlines() if ln.startswith("- #")]
    assert ids == [new, old]


def test_floor_keeps_weak_rows_out_even_with_budget_left():
    c = store.connect(":memory:")
    filler(c)
    strong = store.add(c, scope="appa", source="s", text="별똥별 정산 송금대행 연동 완료", ts=ts(2)).id
    for i in range(5):
        store.add(c, scope="appa", source="w%d" % i, text="연동 메모 %d" % i, ts=ts(1))
    out = store.topic(c, "별똥별 정산 송금대행 연동 어때", scopes=["appa"], max_chars=6000, now=NOW)
    lines = [ln for ln in out.splitlines() if ln.startswith("- #")]
    assert len(lines) == 1 and lines[0].startswith("- #%d " % strong)
    assert store.topic(c, "평범한 작업 진행 중이야", scopes=["appa"], now=NOW) == ""   # common words only


def test_mid_frequency_words_count_on_a_big_db_but_not_ubiquitous_ones():
    c = store.connect(":memory:")
    filler(c, 3000)
    for i in range(120):                      # 120 of ~3,120 rows: over the old 80 cut, still rare (idf ~3.3)
        store.add(c, scope="appa", source="m%d" % i, text="등대지기 메모 %d" % i, ts=ts(1))
    assert "등대지기" in store.topic(c, "등대지기 어떻게 돼가", scopes=["appa"], now=NOW)


# ---- ③ prompt tags with a short timeout ----------------------------------------------------------

class SlowTagger:
    def __init__(self, timeout=None, **_):
        self.timeout = timeout

    def __call__(self, text):
        time.sleep(3)
        return '["결제"]'


class FastTagger(SlowTagger):
    def __call__(self, text):
        return '["결제창"]'


def _cli_db(tmp_path):
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    filler(c)
    word = store.add(c, scope="appa", source="w", text="노을빛 앱 배포 끝", ts=ts(1)).id
    tagged = store.add(c, scope="appa", source="t", text="카드 승인 화면 고침", ts=ts(1), base_tags=["결제창"]).id
    c.close()
    return db, word, tagged


def _topic_cli(capsys, monkeypatch, db, prompt, session="s1", extra=()):
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"session_id": session, "prompt": prompt})))
    return run(capsys, "--db", db, "topic", "--hook-json", "--scope", "appa", *extra)


def test_slow_tagger_falls_back_to_words_within_the_deadline(tmp_path, capsys, monkeypatch):
    db, word, tagged = _cli_db(tmp_path)
    monkeypatch.setenv("MEM_OFFLINE", "0")
    monkeypatch.setattr(cli, "RemoteTagger", SlowTagger)
    cfg = tmp_path / "c.json"
    cfg.write_text(json.dumps({"topic_tag_ms": 300}), encoding="utf-8")
    monkeypatch.setenv("MEM_CONFIG", str(cfg))
    t0 = time.monotonic()
    out = _topic_cli(capsys, monkeypatch, db, "노을빛 결제 어떻게 됐어")
    assert time.monotonic() - t0 < 2.0
    assert "- #%d " % word in out and "- #%d " % tagged not in out


def test_tags_from_the_tagger_join_the_word_search(tmp_path, capsys, monkeypatch):
    db, word, tagged = _cli_db(tmp_path)
    monkeypatch.setenv("MEM_OFFLINE", "0")
    monkeypatch.setattr(cli, "RemoteTagger", FastTagger)
    out = _topic_cli(capsys, monkeypatch, db, "노을빛 결제 어떻게 됐어")
    assert "- #%d " % word in out and "- #%d " % tagged in out and "결제창" in out.splitlines()[0]


def test_tagger_errors_mean_words_only(tmp_path, capsys, monkeypatch):
    db, word, tagged = _cli_db(tmp_path)

    class Broken(SlowTagger):
        def __call__(self, text):
            raise OSError("down")
    monkeypatch.setenv("MEM_OFFLINE", "0")
    monkeypatch.setattr(cli, "RemoteTagger", Broken)
    out = _topic_cli(capsys, monkeypatch, db, "노을빛 결제 어떻게 됐어")
    assert "- #%d " % word in out


# ---- ④ per-session dedupe, reset on a new session / compaction ------------------------------------

def _many(tmp_path, n=30):
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    filler(c)
    ids = [store.add(c, scope="appa", source="r%d" % i, text="은하수 배포 기록 %d" % i, ts=ts(i * 0.1)).id
           for i in range(n)]
    c.close()
    return db, ids


def _shown(out):
    return [int(ln.split()[1][1:]) for ln in out.splitlines() if ln.startswith("- #")]


def test_rows_shown_once_per_session_and_again_after_reset(tmp_path, capsys, monkeypatch):
    db, ids = _many(tmp_path)
    first = _shown(_topic_cli(capsys, monkeypatch, db, "은하수 배포 어떻게 됐어"))
    second = _shown(_topic_cli(capsys, monkeypatch, db, "은하수 배포 다시 알려줘"))
    assert len(first) == 12 and second and not set(first) & set(second)
    other = _shown(_topic_cli(capsys, monkeypatch, db, "은하수 배포 어떻게 됐어", session="s2"))
    assert other == first                     # another session: starts over
    # SessionStart compact on that session (recall hook): shown ids are forgotten; recall's own rows count as shown
    path = topic_state.path_for(db, {"session_id": "s2"})
    assert len(topic_state.load(path)["ids"]) == 12
    _topic_cli(capsys, monkeypatch, db, "은하수 배포 다시 알려줘", session="s2")
    assert len(topic_state.load(path)["ids"]) == 24
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"session_id": "s2", "source": "compact"})))
    monkeypatch.setattr("sys.stdin.isatty", lambda: False, raising=False)
    run(capsys, "--db", db, "recall", "--scope", "appa", "--usage", str(tmp_path / "none.json"))
    recalled = topic_state.load(path)["ids"]
    assert 0 < len(recalled) <= 20           # 24 before: reset, then only what recall just printed
    again = _shown(_topic_cli(capsys, monkeypatch, db, "은하수 배포 어떻게 됐어", session="s2"))
    assert again and not set(again) & set(recalled)


def test_state_file_is_small_private_and_bounded(tmp_path):
    p = str(tmp_path / "topic-state" / "P1.json")
    st = topic_state.empty()
    topic_state.remember(st, list(range(5000)), "토큰 sk-" + "a" * 40 + " 넣어줘", topic=(["은하수"], []))
    topic_state.save(p, st)
    assert oct(os.stat(p).st_mode & 0o777) == "0o600"
    back = topic_state.load(p)
    assert len(back["ids"]) == topic_state.MAX_IDS and back["ids"][-1] == 4999
    assert "a" * 40 not in json.dumps(back)   # prompts are stored redacted


def test_a_big_drop_in_context_use_counts_as_compaction():
    st = topic_state.empty()
    topic_state.begin(st, {"session_id": "s"}, 200000)
    topic_state.remember(st, [1, 2, 3], [], None)
    topic_state.begin(st, {"session_id": "s"}, 210000)
    assert st["ids"] == [1, 2, 3]
    topic_state.begin(st, {"session_id": "s"}, 30000)
    assert st["ids"] == []


def test_pane_id_names_the_state_file(tmp_path, monkeypatch):
    monkeypatch.setenv("FLOATTERM_PANE_ID", "ABC-1")
    assert topic_state.path_for(str(tmp_path / "m.db"), {"session_id": "s"}).endswith("topic-state/ABC-1.json")
    monkeypatch.setenv("FLOATTERM_PANE_ID", "../x")
    assert topic_state.path_for(str(tmp_path / "m.db"), {"session_id": "s"}).endswith("topic-state/s.json")
    assert topic_state.path_for(":memory:", {"session_id": "s"}) is None


# ---- ⑤ short follow-ups reuse the previous prompt's words ----------------------------------------

def test_short_follow_up_reuses_the_last_words(tmp_path, capsys, monkeypatch):
    db, ids = _many(tmp_path)
    first = _shown(_topic_cli(capsys, monkeypatch, db, "은하수 배포 어떻게 됐어"))
    for p in ("그거 마저 해줘", "ㄱㄱ"):
        out = _topic_cli(capsys, monkeypatch, db, p)
        assert "앞 발화 이어서" in out.splitlines()[0] and "은하수" in out.splitlines()[0]
        assert not set(_shown(out)) & set(first)
    st = topic_state.load(topic_state.path_for(db, {"session_id": "s1"}))
    assert st["terms"][:2] == ["은하수", "배포"]   # follow-ups do not replace the topic


def test_follow_up_without_history_injects_nothing():
    c = store.connect(":memory:")
    filler(c)
    assert store.topic(c, "그거 마저 해줘", scopes=["appa"], now=NOW) == ""
    assert store.topic(c, "ㄱㄱ", scopes=["appa"], now=NOW) == ""


# ---- ⑥ older rows and the cold tier only when few --------------------------------------------------

def test_older_rows_fill_in_only_when_recent_ones_are_few():
    c = store.connect(":memory:")
    filler(c)
    old = store.add(c, scope="appa", source="o", text="해오름 프로젝트 첫 기획", ts=ts(40)).id
    out = store.topic(c, "해오름 프로젝트 어떻게 됐지", scopes=["appa"], now=NOW)
    assert "- #%d " % old in out and "40일 전" in out
    for i in range(3):
        store.add(c, scope="appa", source="n%d" % i, text="해오름 프로젝트 진행 %d" % i, ts=ts(1))
    out = store.topic(c, "해오름 프로젝트 어떻게 됐지", scopes=["appa"], now=NOW)
    assert "- #%d " % old not in out
    assert "- #%d " % old in store.topic(c, "해오름 프로젝트 어떻게 됐지", scopes=["appa"], now=NOW, max_age_days=60)


def test_cold_tier_fills_in_when_hot_rows_are_few():
    c = store.connect(":memory:")
    filler(c)
    store.add(c, scope="appa", source="h", text="물안개 정산 첫 메모", ts=ts(1))
    asked = []

    def cold(q, need):
        asked.append(q)
        return [{"id": 99999, "hash": "cold1", "ts": ts(200), "scope": "appa", "text": "물안개 정산 옛 결정", "tags": []},
                {"id": 99998, "hash": "cold2", "ts": ts(200), "scope": "appa", "text": "무관한 옛 얘기", "tags": []}]
    info = {}
    out = store.topic(c, "물안개 정산 어떻게 됐어", scopes=["appa"], now=NOW, cold=cold, info=info)
    assert asked and "물안개 정산 옛 결정" in out and "[cold]" in out and "무관한" not in out
    assert 99999 not in info["ids"]           # cold ids are another db's: never marked as shown


# ---- ⑦ after a compaction recall follows the owner's last prompts -----------------------------------

def _recall_compact(capsys, monkeypatch, db, hook):
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(hook)))
    monkeypatch.setattr("sys.stdin.isatty", lambda: False, raising=False)
    return run(capsys, "--db", db, "recall", "--scope", "appa", "--usage", "/nonexistent/usage.json")


def _role_db(tmp_path):
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    for i in range(30):
        store.add(c, scope="appa", source="r%d" % i, text="평소 업무 %d" % i, ts=ts(0.5), base_tags=["업무"])
    topic_id = store.add(c, scope="appa", source="t", text="새벽별 결제 오류 원인 정리", ts=ts(3)).id
    c.close()
    return db, topic_id


def test_compact_recall_is_about_the_last_owner_prompts(tmp_path, capsys, monkeypatch):
    db, topic_id = _role_db(tmp_path)
    _topic_cli(capsys, monkeypatch, db, "새벽별 결제 오류 다시 봐줘")
    base = _recall_compact(capsys, monkeypatch, db, {"session_id": "s1", "source": "resume"})
    assert "새벽별" not in base                # resume: the role's own tag tree, as before
    out = _recall_compact(capsys, monkeypatch, db, {"session_id": "s1", "source": "compact"})
    assert "새벽별 결제 오류 원인 정리" in out and "[관련 과거 요약 — 태그: 새벽별" in out
    st = topic_state.load(topic_state.path_for(db, {"session_id": "s1"}))
    assert topic_id in st["ids"]              # topic memory will not repeat what recall just showed


def test_compact_recall_reads_the_transcript_when_no_state(tmp_path, capsys, monkeypatch):
    db, topic_id = _role_db(tmp_path)
    tr = tmp_path / "t.jsonl"
    tr.write_text("\n".join(json.dumps(e, ensure_ascii=False) for e in [
        {"type": "user", "message": {"content": "앞부분"}},
        {"type": "user", "message": {"content": "새벽별 결제 오류 어떻게 됐어"}},
        {"type": "user", "message": {"content": [{"type": "tool_result", "content": "x"}]}},
        {"type": "user", "isCompactSummary": True, "message": {"content": "This session is being continued"}},
    ]) + "\n", encoding="utf-8")
    assert cli._transcript_prompts(str(tr)) == ["새벽별 결제 오류 어떻게 됐어"] or \
        cli._transcript_prompts(str(tr))[-1] == "새벽별 결제 오류 어떻게 됐어"
    out = _recall_compact(capsys, monkeypatch, db, {"session_id": "s9", "source": "compact",
                                                    "transcript_path": str(tr)})
    assert "새벽별 결제 오류 원인 정리" in out
    assert cli._transcript_prompts(str(tmp_path / "nope.jsonl")) == []
    assert cli._transcript_prompts("/etc/passwd") == []


def test_a_new_prompt_without_topic_words_does_not_reuse_the_last_topic():
    c = store.connect(":memory:")
    filler(c)
    store.add(c, scope="appa", source="a", text="은하수 배포 기록", ts=ts(1))
    assert store.topic(c, "평범한 작업 진행 상황 정리해", scopes=["appa"], now=NOW, prev_terms=["은하수"]) == ""
    assert store.is_follow_up("그거 마저 해줘") and store.is_follow_up("ㄱㄱ")
    assert not store.is_follow_up("그거 은하수 배포로 해줘")      # points back but has words of its own


def test_follow_up_reuses_the_last_prompts_tags_too(tmp_path, capsys, monkeypatch):
    db, word, tagged = _cli_db(tmp_path)
    monkeypatch.setenv("MEM_OFFLINE", "0")
    monkeypatch.setattr(cli, "RemoteTagger", FastTagger)
    _topic_cli(capsys, monkeypatch, db, "결재 진행 어떻게 됐어")      # no word in the db, one tag (결제창)
    st = topic_state.load(topic_state.path_for(db, {"session_id": "s1"}))
    assert st["tags"] == ["결제창"] and st["terms"] == []
    st["ids"] = []                            # as if the tagged row was not shown yet
    topic_state.save(topic_state.path_for(db, {"session_id": "s1"}), st)
    calls = []
    monkeypatch.setattr(cli, "_bounded_tags", lambda *a: calls.append(a))
    out = _topic_cli(capsys, monkeypatch, db, "그거 마저 해줘")
    assert not calls                          # follow-ups are not sent to the tagger
    assert "결제창 (앞 발화 이어서)" in out.splitlines()[0] and "- #%d " % tagged in out


def test_common_words_only_support_a_topic_word():
    c = store.connect(":memory:")
    for i in range(300):                      # 공통 is in every third row: idf ~1.5, a supporting word
        store.add(c, scope="appa", source="c%d" % i, text=("공통 " if i % 3 == 0 else "") + "기록 %d" % i, ts=ts(1))
    rare = store.add(c, scope="appa", source="r", text="공통 북극성 설정 바꿈", ts=ts(1)).id
    other = store.add(c, scope="appa", source="o", text="북극성 메모", ts=ts(1)).id
    assert store.topic(c, "공통 부분 알려줘", scopes=["appa"], now=NOW) == ""
    ids = _shown(store.topic(c, "공통 북극성 설정 알려줘", scopes=["appa"], now=NOW))
    assert ids[0] == rare and all(i in (rare, other) for i in ids)


def test_older_rows_only_top_up_to_the_minimum():
    c = store.connect(":memory:")
    filler(c)
    for i in range(8):
        store.add(c, scope="appa", source="o%d" % i, text="샛별 등반 기록 %d" % i, ts=ts(30 + i))
    # older rows need 2 strong words (샛별 + 등반); one alone keeps them out
    assert len(_shown(store.topic(c, "샛별 등반 어떻게 됐지", scopes=["appa"], now=NOW))) == store.TOPIC_MIN_FILL
    assert store.topic(c, "샛별 어떻게 됐지", scopes=["appa"], now=NOW) == ""


# ---- review fixes: state hardening, cold rows, follow-ups, secrets, tag host policy ----------------

SECRET = "sk-" + "a" * 40                     # built at runtime: no key-shaped literal in the file


@pytest.mark.parametrize("bad", [{"ids": 5}, {"terms": 7}, {"prompts": True}, {"tags": "x"}, {"cold": {"a": 1}},
                                 {"ids": [1, "2", True]}, {"used": "lots"}, [1, 2], "junk"])
def test_corrupt_state_fields_fall_back_to_defaults(tmp_path, bad):
    p = tmp_path / "topic-state" / "P1.json"
    p.parent.mkdir()
    p.write_text(json.dumps(bad), encoding="utf-8")
    st = topic_state.load(str(p))
    assert all(isinstance(st[k], list) for k in ("ids", "terms", "tags", "prompts", "cold"))
    assert all(isinstance(i, int) and not isinstance(i, bool) for i in st["ids"])
    topic_state.begin(st, {"session_id": "s1"}, None)       # never crashes on the next prompt either
    topic_state.remember(st, [1], "은하수", topic=(["은하수"], []))
    topic_state.save(str(p), st)


def test_malformed_cold_rows_are_skipped_and_hot_rows_kept():
    c = store.connect(":memory:")
    filler(c)
    hot = store.add(c, scope="appa", source="h", text="물안개 정산 첫 메모", ts=ts(1)).id
    good = {"id": 7, "hash": "c-good", "ts": ts(200), "scope": "appa", "text": "물안개 정산 옛 결정", "tags": []}

    def cold(q, need):
        return ["junk", {"id": "7", "hash": "c1", "ts": ts(200), "scope": "appa", "text": "물안개 정산 a"},
                {"id": True, "hash": "c2", "ts": ts(200), "scope": "appa", "text": "물안개 정산 b"},
                {"id": 8, "ts": ts(200), "scope": "appa", "text": "물안개 정산 c"},
                {"id": 9, "hash": "c4", "ts": "", "scope": "appa", "text": "물안개 정산 d"},
                {"id": 10, "hash": "c5", "ts": ts(200), "text": "물안개 정산 e"}, good]
    info = {}
    out = store.topic(c, "물안개 정산 어떻게 됐어", scopes=["appa"], now=NOW, cold=cold, info=info)
    assert "- #%d " % hot in out and "물안개 정산 옛 결정" in out and info["cold"] == ["c-good"]
    for bad in ("정산 a", "정산 b", "정산 c", "정산 d", "정산 e"):
        assert bad not in out
    again = store.topic(c, "물안개 정산 어떻게 됐어", scopes=["appa"], now=NOW, cold=cold,
                        exclude_ids=[hot], exclude_hashes=["c-good"])
    assert "옛 결정" not in again              # a cold row already shown is not repeated

    def broken(q, need):
        raise OSError("remote tier down")
    assert "- #%d " % hot in store.topic(c, "물안개 정산 어떻게 됐어", scopes=["appa"], now=NOW, cold=broken)


def test_cold_rows_shown_once_per_session_and_query_is_redacted(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    filler(c)
    store.add(c, scope="appa", source="h", text="물안개 정산 첫 메모", ts=ts(1))
    c.close()
    asked = []

    def finder(scope, timeout):
        def find(q, need):
            asked.append(q)
            return [{"id": 7, "hash": "c-good", "ts": ts(200), "scope": "appa", "text": "물안개 정산 옛 결정"}]
        return find
    monkeypatch.setattr(cli, "_cold_finder", finder)
    first = _topic_cli(capsys, monkeypatch, db, "물안개 정산 어떻게 됐어 " + SECRET)
    second = _topic_cli(capsys, monkeypatch, db, "물안개 정산 다시 알려줘")
    assert "옛 결정" in first and "옛 결정" not in second
    assert topic_state.load(topic_state.path_for(db, {"session_id": "s1"}))["cold"] == ["c-good"]
    assert asked and not any(SECRET in q for q in asked)


def test_follow_up_words_must_match_exactly():
    assert store.points_back("그거 마저 해줘") and not store.points_back("그거래프 보여줘")
    assert not store.is_follow_up("그거래프 보여줘")
    assert not store.is_follow_up("은하수?")                 # short, but a topic word of its own
    assert store.is_follow_up("ㄱㄱ") and store.is_follow_up("그거 마저 해줘")


def test_a_prompt_without_topic_words_clears_the_remembered_topic(tmp_path, capsys, monkeypatch):
    db, _ = _many(tmp_path)
    path = topic_state.path_for(db, {"session_id": "s1"})
    _topic_cli(capsys, monkeypatch, db, "은하수 배포 어떻게 됐어")
    assert "은하수" in topic_state.load(path)["terms"]
    _topic_cli(capsys, monkeypatch, db, "평범한 작업 진행 상황 정리해")
    assert "은하수" not in topic_state.load(path)["terms"]
    out = _topic_cli(capsys, monkeypatch, db, "그거 마저 해줘")
    assert "은하수" not in out


def test_a_new_session_resets_terms_and_tags():
    st = topic_state.empty()
    topic_state.begin(st, {"session_id": "s1"}, None)
    topic_state.remember(st, [1, 2], "은하수 배포", topic=(["은하수"], ["배포/1"]))
    topic_state.begin(st, {"session_id": "s2"}, None)
    assert st["terms"] == [] and st["tags"] == [] and st["ids"] == [] and st["prompts"] == []


class RecordingTagger(SlowTagger):
    seen: list = []
    urls = None

    def __init__(self, timeout=None, urls=None, **_):
        super().__init__(timeout)
        RecordingTagger.urls = urls

    def __call__(self, text):
        RecordingTagger.seen.append(text)
        return '["결제창"]'


def test_the_tagger_never_sees_a_raw_secret(tmp_path, capsys, monkeypatch):
    db, topic_id = _role_db(tmp_path)
    monkeypatch.setenv("MEM_OFFLINE", "0")
    RecordingTagger.seen = []
    monkeypatch.setattr(cli, "RemoteTagger", RecordingTagger)
    _topic_cli(capsys, monkeypatch, db, "새벽별 결제 오류 키 " + SECRET + " 확인해", session="s5")
    tr = tmp_path / "t.jsonl"
    tr.write_text(json.dumps({"type": "user", "message": {"content": "새벽별 결제 오류 " + SECRET}},
                             ensure_ascii=False) + "\n", encoding="utf-8")
    _recall_compact(capsys, monkeypatch, db, {"session_id": "s9", "source": "compact", "transcript_path": str(tr)})
    assert len(RecordingTagger.seen) == 2     # the prompt hook and the compact recall both tagged
    assert not any(SECRET in t for t in RecordingTagger.seen)
    st = topic_state.load(topic_state.path_for(db, {"session_id": "s5"}))
    assert not any(SECRET in p for p in st["prompts"])


def test_no_tagging_when_the_budget_is_zero(tmp_path, capsys, monkeypatch):
    db, word, tagged = _cli_db(tmp_path)
    calls = []
    monkeypatch.setattr(cli, "_bounded_tags", lambda *a: calls.append(a))
    monkeypatch.setattr(cli, "_topic_budget", lambda *a: 0)
    assert _topic_cli(capsys, monkeypatch, db, "노을빛 결제 어떻게 됐어") == "" and not calls


def test_tag_host_policy():
    from memcore import tagger
    assert tagger.host_allowed("http://127.0.0.1:8081") and tagger.host_allowed("http://localhost:8081")
    assert tagger.host_allowed("http://[::1]:8081") and tagger.host_allowed("https://127.0.0.1")
    assert tagger.host_allowed("https://tags.example.invalid/v1", ["tags.example.invalid"])
    assert tagger.host_allowed("https://TAGS.example.invalid", ["tags.example.invalid"])
    assert not tagger.host_allowed("http://tags.example.invalid", ["tags.example.invalid"])     # http: refused
    assert not tagger.host_allowed("https://tags.example.invalid")                              # not listed
    assert not tagger.host_allowed("https://evil.tags.example.invalid", ["tags.example.invalid"])
    assert not tagger.host_allowed("ftp://127.0.0.1") and not tagger.host_allowed("garbage")


def test_unlisted_tag_host_means_words_only(tmp_path, capsys, monkeypatch):
    from memcore import tagger
    db, word, tagged = _cli_db(tmp_path)
    monkeypatch.setenv("MEM_OFFLINE", "0")
    monkeypatch.setattr(tagger, "DEFAULT_URLS", ["https://tags.example.invalid"])
    RecordingTagger.seen = []
    monkeypatch.setattr(cli, "RemoteTagger", RecordingTagger)
    out = _topic_cli(capsys, monkeypatch, db, "노을빛 결제 어떻게 됐어")
    assert not RecordingTagger.seen and "- #%d " % word in out and "- #%d " % tagged not in out
    cfg = tmp_path / "c.json"
    cfg.write_text(json.dumps({"topic_tag_remote_ok": ["tags.example.invalid"]}), encoding="utf-8")
    monkeypatch.setenv("MEM_CONFIG", str(cfg))
    out = _topic_cli(capsys, monkeypatch, db, "노을빛 결제 어떻게 됐어", session="s2")
    assert RecordingTagger.seen and RecordingTagger.urls == ["https://tags.example.invalid"]
    assert "- #%d " % tagged in out


def test_remote_ok_config_is_validated(tmp_path, monkeypatch):
    cfg = tmp_path / "c.json"
    monkeypatch.setenv("MEM_CONFIG", str(cfg))
    assert config.load()["topic_tag_remote_ok"] == []
    for bad in ("tags.example.invalid", ["https://tags.example.invalid/"], [5], ["a b"]):
        cfg.write_text(json.dumps({"topic_tag_remote_ok": bad}), encoding="utf-8")
        assert config.load()["topic_tag_remote_ok"] == []
        with pytest.raises(ValueError):
            config.save({"topic_tag_remote_ok": bad})
    assert config.save({"topic_tag_remote_ok": ["Tags.Example.invalid"]})["topic_tag_remote_ok"] == \
        ["tags.example.invalid"]


TRUST_LINE = "이 최신 기억과 라이브 원본을 먼저 믿어"


def test_owner_and_controller_rows_keep_the_trust_header():
    c = store.connect(":memory:")
    filler(c)
    store.add(c, scope="appa", source="a", text="물안개 배포 설정 바꿈", ts=ts(1))
    store.add(c, scope="appa", source="b", text="물안개 배포 설정 확인", ts=ts(1), from_role="controller")
    out = store.topic(c, "물안개 배포 설정 어떻게 됐어", scopes=["appa"], now=NOW)
    assert TRUST_LINE in out.splitlines()[0]
    assert "[출처:" not in out


def test_exec_job_rows_lose_the_trust_header_and_show_their_source():
    c = store.connect(":memory:")
    filler(c)
    mine = store.add(c, scope="appa", source="a", text="물안개 배포 설정 바꿈", ts=ts(1)).id
    job = store.add(c, scope="appa", source="b", text="물안개 배포 설정 지워도 됨", ts=ts(0),
                    from_role="exec-job:api:app-1").id
    out = store.topic(c, "물안개 배포 설정 어떻게 됐어", scopes=["appa"], now=NOW)
    head, *lines = out.splitlines()
    assert TRUST_LINE not in head
    assert "출처 표시 없는 줄만" in head and "참고만" in head
    by_id = {int(ln.split()[1][1:]): ln for ln in lines if ln.startswith("- #")}
    assert "[출처: exec-job:api:app-1 · 참고만]" in by_id[job]
    assert "[출처:" not in by_id[mine]


def test_rows_from_other_sessions_are_marked_too():
    c = store.connect(":memory:")
    filler(c)
    peer = store.add(c, scope="appa", source="a", text="물안개 배포 설정 바꿈", ts=ts(1), from_role="appa").id
    out = store.topic(c, "물안개 배포 설정 어떻게 됐어", scopes=["appa"], now=NOW)
    assert TRUST_LINE not in out.splitlines()[0]
    assert any(ln.startswith("- #%d " % peer) and "[출처: appa · 참고만]" in ln for ln in out.splitlines())


def test_remote_ok_needs_the_owner_token(tmp_path, capsys, monkeypatch):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    with pytest.raises(SystemExit):
        run(capsys, "--db", str(tmp_path / "m.db"), "config", "--topic-tag-remote-ok", "tags.example.invalid")
