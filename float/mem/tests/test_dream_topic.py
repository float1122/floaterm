"""Dream packets of one topic (100 rows), keyword-keeping merges, heartbeat rows, link reasons, retry."""
import json
import os
import re
import time

import pytest

from memcore import config, dream_check, dream_select, dream_session, store
from memcore.cli import main

NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))
OLD = "2026-11-16T04:00:00+09:00"
OLDER = "2026-11-15T09:30:00+09:00"


def ts(i: int) -> str:
    return "2026-11-1%dT%02d:%02d:00+09:00" % (1 + i // 1440 % 5, i // 60 % 24, i % 60)


def reply_for(c, pid, **body):
    meta = dream_session.packet_meta(c, pid)
    return dict({"packet": pid, "nonce": meta[0], "drop": [], "merge": [], "links": [], "keep": []}, **body)


# ---- A. packet size ------------------------------------------------------------------------------

def test_config_has_packet_rows_with_bounds_and_room_for_100_rows():
    assert config.OWNER_DEFAULTS["dream_packet_rows"] == 100
    assert config.LIMITS["dream_packet_rows"] == (10, 150)
    # ~330 chars per row line (measured on a large DB) x 100 rows + instructions must fit the default char cap
    assert config.OWNER_DEFAULTS["dream_packet_chars"] >= 100 * 351 + 3000
    with pytest.raises(ValueError):
        config.save({"dream_packet_rows": 151})


def test_prepare_takes_up_to_max_rows_not_a_fixed_40():
    c = store.connect(":memory:")
    for i in range(130):
        store.add(c, scope="appa", source="s%d" % i, text="결제 기억 %d번" % i, ts=ts(i), base_tags=["결제"])
    out = dream_session.prepare(c, "appa", now=NOW, max_rows=100, max_chars=60000)
    assert out["rows"] == 100
    assert dream_session.prepare(c, "appa", now=NOW, max_rows=10, max_chars=60000)["rows"] == 10


def test_cli_config_sets_packet_rows_without_owner_token(tmp_path, monkeypatch, capsys):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "c.json"))
    db = str(tmp_path / "m.db")
    store.connect(db).close()
    assert main(["--db", db, "config", "--dream-packet-rows", "80"]) == 0  # no owner token in tests
    capsys.readouterr()
    assert main(["--db", db, "config"]) == 0
    assert json.loads(capsys.readouterr().out)["dream_packet_rows"] == 80


# ---- B. one topic per packet ---------------------------------------------------------------------

def test_packet_is_one_topic_oldest_first_topped_up_by_the_closest_topic():
    c = store.connect(":memory:")
    pay = [store.add(c, scope="appa", source="p%d" % i, text="결제 환불 %d" % i, ts=ts(100 + i),
                     base_tags=["결제", "환불"]).id for i in range(6)]
    refund = [store.add(c, scope="appa", source="r%d" % i, text="환불 규정 %d" % i, ts=ts(200 + i),
                        base_tags=["환불"]).id for i in range(2)]
    game = [store.add(c, scope="appa", source="g%d" % i, text="게임 맵 %d" % i, ts=ts(i),
                      base_tags=["게임"]).id for i in range(3)]
    out = dream_session.prepare(c, "appa", now=NOW, max_rows=8, max_chars=60000)
    assert out["ids"] == pay + refund                 # 결제 (most rows) oldest->newest, then 환불 (shares a tag)
    assert not set(game) & set(out["ids"])
    assert out["topic"] == "결제"
    assert out["text"].index("## 주제: 결제") < out["text"].index("## 주제: 환불")


def test_ubiquitous_tags_do_not_pick_the_topic():
    # 앱C sits on every row (the session's own name) and 오너언급 is a speaker marker: neither is a topic
    rows = [{"tags": json.dumps(["앱C/%d" % i, "오너언급", "감시" if i < 24 else ("광고" if i < 40 else "앱")]),
             "ts": ts(i), "id": i} for i in range(50)]
    topics = dream_select.group(rows, cap=20)
    assert topics[0][0] == "감시" and len(topics[0][1]) == 20
    assert [r["id"] for r in topics[0][1]] == list(range(20))  # oldest first


def test_existing_topic_summary_comes_with_the_packet_and_new_rows_extend_it():
    c = store.connect(":memory:")
    a = store.add(c, scope="appa", source="a", text="결제 버튼 파랑 커밋 3233552", ts=OLDER, base_tags=["결제"]).id
    b = store.add(c, scope="appa", source="b", text="결제 버튼 빨강 커밋 9761a55", ts=OLD, base_tags=["결제"]).id
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    first = dream_session.apply(c, "appa", reply_for(c, pid, merge=[{
        "topic": "결제 버튼", "ids": [a, b], "premise": "결제 버튼 색은 빨강", "premise_src": [b],
        "timeline": [{"what": "결제 버튼 파랑 커밋 3233552", "src": [a]},
                     {"what": "결제 버튼 빨강 커밋 9761a55", "src": [b]}]}]), now=NOW)
    summary = first["merged"][0]["result"]
    d = store.add(c, scope="appa", source="d", text="결제 버튼 초록 커밋 abc1234", ts="2026-11-17T10:00:00+09:00",
                  base_tags=["결제"]).id
    e = store.add(c, scope="appa", source="e", text="결제 버튼 문구 수정 커밋 def5678", ts="2026-11-17T11:00:00+09:00",
                  base_tags=["결제"]).id
    pk = dream_session.prepare(c, "appa", now=NOW)
    assert summary in pk["ids"] and {d, e} <= set(pk["ids"])
    assert "이미 있는 주제 기억" in pk["text"]
    out = dream_session.apply(c, "appa", reply_for(c, pk["packet"], merge=[{
        "topic": "결제 버튼", "ids": [summary, d, e], "premise": "결제 버튼 색은 초록", "premise_src": [d],
        "timeline": [{"what": "결제 버튼 초록 커밋 abc1234", "src": [d]},
                     {"what": "결제 버튼 문구 수정 커밋 def5678", "src": [e]}]}]), now=NOW)
    new = out["merged"][0]["result"]
    text = c.execute("SELECT text FROM memories WHERE id=?", (new,)).fetchone()[0]
    assert all(x in text for x in ("3233552", "9761a55", "abc1234", "def5678"))   # old lines carried, new appended
    assert text.count("\n- ") == 4
    sup = c.execute("SELECT superseded_by FROM memories WHERE id=?", (summary,)).fetchone()[0]
    assert sup == new                                     # one growing memory, not a second one


# ---- C. keywords survive, premise is a durable fact --------------------------------------------

SRC = ("[앱C] 샘플축제는 승인 끝났고 새 id는 `sample-space-id`, 분류는 휴식·힐링/해변. "
       "주소 https://appc.example/s/sample-space-id 「샘플축제」 23:41 발송")


def test_keywords_lists_ids_urls_numbers_quotes_and_tags():
    kw = dream_check.keywords(SRC, tags=["샘플축제", "등록"])
    assert "sample-space-id" in kw and "https://appc.example/s/sample-space-id" in kw
    assert "샘플축제" in kw and "등록" in kw
    assert "23" not in kw and "41" not in kw            # a clock time is not a keyword (lines carry their own time)
    assert dream_check.keywords("커밋 2026-11-17T22:04 기준 11/18 12:07 확인 15235") == ["15235"]
    assert dream_check.keywords("메일이 23:41:59에 나갔어 11/18·11/19") == []          # Hangul right after a time
    assert dream_check.missing_keywords(SRC, "「샘플축제」는 승인 끝났고.", tags=["등록"])
    full = ("샘플축제 승인 · 새 id sample-space-id · https://appc.example/s/sample-space-id"
            " · 「샘플축제」 발송 · 등록")
    assert dream_check.missing_keywords(SRC, full, tags=["등록"]) == []


def test_a_source_whose_keywords_are_lost_stays_visible_and_linked():
    c = store.connect(":memory:")
    a = store.add(c, scope="appa", source="a", text="결제 버튼 파랑 커밋 3233552 경로 ~/appa/pay.ts", ts=OLDER,
                  base_tags=["결제"]).id
    b = store.add(c, scope="appa", source="b", text="결제 버튼 빨강 커밋 9761a55", ts=OLD, base_tags=["결제"]).id
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    out = dream_session.apply(c, "appa", reply_for(c, pid, merge=[{
        "topic": "결제 버튼", "ids": [a, b], "premise": "결제 버튼 색은 빨강", "premise_src": [b],
        "timeline": [{"what": "결제 버튼 파랑 커밋 3233552", "src": [a]},   # path dropped
                     {"what": "결제 버튼 빨강 커밋 9761a55", "src": [b]}]}]), now=NOW)
    m = out["merged"][0]
    assert m["hidden"] == [b] and m["kept_visible"] == [a]
    sup = {r[0]: r[1] for r in c.execute("SELECT id, superseded_by FROM memories")}
    assert sup[a] is None and sup[b] == m["result"]
    rels = {r[0]: r[1] for r in c.execute("SELECT dst, rel FROM links WHERE src=?", (m["result"],))}
    assert rels[a] == "follows" and rels[b] == "replaces"


@pytest.mark.parametrize("premise,why", [
    ("결제 버튼 빨강 커밋 9761a55", "타임라인"),               # copy of one timeline line
    ("지금 결제 버튼은 빨강이야", "지금"),                      # transient state
    ("결제 버튼은 빨강. 현재 대기 0건", "지금"),
])
def test_premise_must_be_a_durable_fact(premise, why):
    err = dream_check.premise_error(premise, ["결제 버튼 파랑 커밋 3233552", "결제 버튼 빨강 커밋 9761a55"])
    assert err and why in err
    assert dream_check.premise_error("결제 버튼 색은 빨강(9761a55)으로 정함", ["결제 버튼 빨강 커밋 9761a55",
                                                                          "파랑 3233552"]) is None


def test_apply_rejects_a_merge_whose_premise_is_a_timeline_line():
    c = store.connect(":memory:")
    a = store.add(c, scope="appa", source="a", text="결제 버튼 파랑 커밋 3233552", ts=OLDER, base_tags=["결제"]).id
    b = store.add(c, scope="appa", source="b", text="결제 버튼 빨강 커밋 9761a55", ts=OLD, base_tags=["결제"]).id
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    out = dream_session.apply(c, "appa", reply_for(c, pid, merge=[{
        "topic": "결제", "ids": [a, b], "premise": "결제 버튼 빨강 커밋 9761a55", "premise_src": [b],
        "timeline": [{"what": "결제 버튼 파랑 커밋 3233552", "src": [a]},
                     {"what": "결제 버튼 빨강 커밋 9761a55", "src": [b]}]}]), now=NOW)
    assert not out["merged"] and "전제" in out["rejected"][0]["why"]


def test_instructions_ask_for_keyword_fragments_and_durable_premise():
    text = dream_session.INSTRUCTIONS
    assert "키워드" in text and "전제" in text and "지금" in text and "reason" in dream_session.REPLY_SCHEMA


# ---- D. heartbeat rows ---------------------------------------------------------------------------

@pytest.mark.parametrize("text,yes", [
    ("[앱C] 등록 신청 감시가 30분 다 돼서 꺼지길래 다시 켰어. 그 30분 동안 새 신청은 없었어. "
     "새로 들어오면 바로 보고 처리할게.", True),
    ("[앱C] 등록 신청 감시가 30분이 돼서 꺼졌길래 다시 켰어. 그 사이에 새 신청은 없었어.", True),
    ("[앱C] 감시 다시 켰어. 들어온 신청은 아까 승인한 「샘플정원」 하나뿐이었어.", False),   # a name
    ("[오너] 감시 다시 켰어. 새 신청은 없었어.", False),
    ("[앱C] 감시를 다시 켰어. 새 신청은 없었어. 랭킹 작업은 00:03 실행을 기다려.", False),  # other news
    ("[앱C] 감시를 다시 켰어. 새 신청은 없었어. tg 12003 지시대로 반려했어.", False),
])
def test_heartbeat_pattern_is_narrow(text, yes):
    assert dream_check.is_heartbeat(text) is yes


def test_heartbeat_rows_may_be_dropped_beyond_the_cap_even_with_numbers():
    c = store.connect(":memory:")
    beats = [store.add(c, scope="appa", source="h%d" % i, text="[앱A] 결제 감시가 30분 다 돼서 다시 켰어. "
                       "그 30분 동안 새 신청은 없었어.", ts=ts(i), base_tags=["감시"]).id for i in range(6)]
    keep = [store.add(c, scope="appa", source="k%d" % i, text="감시 설정 %d" % i, ts=ts(50 + i),
                      base_tags=["감시"]).id for i in range(2)]
    pk = dream_session.prepare(c, "appa", now=NOW)
    assert dream_session.drop_cap(pk["rows"]) == 2
    out = dream_session.apply(c, "appa", reply_for(c, pk["packet"], drop=[{"id": i} for i in beats + keep]),
                              now=NOW)
    assert sorted(d["id"] for d in out["dropped"]) == sorted(beats)


# ---- E. links carry a reason ---------------------------------------------------------------------

def test_links_need_a_grounded_reason():
    c = store.connect(":memory:")
    ids = [store.add(c, scope="appa", source="l%d" % i, text="결제 환불 규정 %d 검토" % i, ts=ts(i),
                     base_tags=["결제"]).id for i in range(4)]
    pk = dream_session.prepare(c, "appa", now=NOW)
    out = dream_session.apply(c, "appa", reply_for(c, pk["packet"], links=[
        {"src": ids[0], "dst": ids[1]},                              # no reason: a bare chain link
        {"src": ids[1], "dst": ids[2], "reason": "이어짐"},           # generic
        {"src": ids[2], "dst": ids[3], "reason": "우주 날씨 이야기"},   # not in either row
        {"src": ids[0], "dst": ids[3], "reason": "환불 규정 검토 후속"}]), now=NOW)
    assert out["linked"] == [[ids[0], ids[3]]] and len(out["rejected"]) == 3


# ---- F. retry ------------------------------------------------------------------------------------

def pane(tmp_path, monkeypatch, role="appa"):
    panes = tmp_path / "panes"
    panes.mkdir(exist_ok=True)
    (panes / "P1").write_text(role + "\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "P1")


def test_retry_archives_a_bad_reply_so_the_agent_can_write_again(tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    a = store.add(c, scope="appa", source="a", text="결제 버튼 파랑", ts=OLDER, base_tags=["결제"]).id
    store.add(c, scope="appa", source="b", text="결제 버튼 빨강", ts=OLD, base_tags=["결제"])
    c.close()
    pane(tmp_path, monkeypatch)
    assert main(["--db", db, "dream", "prepare", "--out"]) == 0
    out = json.loads(capsys.readouterr().out)
    pid, base = out["packet"], os.path.dirname(out["path"])
    nonce = re.search(r'"nonce":"([0-9a-f]{32})"', open(out["path"], encoding="utf-8").read()).group(1)
    reply_file = os.path.join(base, "reply-%d-%s.json" % (pid, nonce))
    with open(reply_file, "w", encoding="utf-8") as f:
        f.write("not json")
    with pytest.raises(SystemExit):
        main(["--db", db, "dream", "apply", "--packet", str(pid)])
    assert "dream retry --packet %d" % pid in capsys.readouterr().out
    assert main(["--db", db, "dream", "retry", "--packet", str(pid)]) == 0
    assert not os.path.exists(reply_file) and os.path.exists(out["path"])
    assert any(n.startswith("reply-%d-%s.retry-" % (pid, nonce)) for n in os.listdir(base))
    capsys.readouterr()
    with open(reply_file, "w", encoding="utf-8") as f:
        json.dump({"packet": pid, "nonce": nonce, "keep": [a]}, f)
    assert main(["--db", db, "dream", "apply", "--packet", str(pid)]) == 0
    with pytest.raises(SystemExit):  # applied packets are final
        main(["--db", db, "dream", "retry", "--packet", str(pid)])
    capsys.readouterr()


def test_retry_refuses_another_scopes_packet(tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "m.db")
    c = store.connect(db)
    store.add(c, scope="appb", source="a", text="앱B 정산 하나", ts=OLDER, base_tags=["정산"])
    store.add(c, scope="appb", source="b", text="앱B 정산 둘", ts=OLD, base_tags=["정산"])
    pid = dream_session.prepare(c, "appb", now=NOW)["packet"]
    c.close()
    pane(tmp_path, monkeypatch)
    with pytest.raises(SystemExit) as e:
        main(["--db", db, "dream", "retry", "--packet", str(pid)])
    assert "scope" in str(e.value)
