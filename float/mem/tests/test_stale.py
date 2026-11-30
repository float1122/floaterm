"""옛 상태 고치기: dream pairs an old 「꽉 참」 with a newer 「비움」 and hides or labels the old one."""
import re
import time

from memcore import dream_session, stale, store

NOW = time.mktime(time.strptime("2026-11-19 14:00", "%Y-%m-%d %H:%M"))
D14 = "2026-11-14T15:27:00+09:00"
D15 = "2026-11-15T21:28:00+09:00"
D16 = "2026-11-16T10:00:00+09:00"
D17 = "2026-11-17T09:00:00+09:00"


def judge(c, pairs):
    """Deterministic stand-in for the Haiku judge: the newer row says it was emptied and does not say full again."""
    out = []
    for old, new in pairs:
        text = c.execute("SELECT text FROM memories WHERE id=?", (new,)).fetchone()[0]
        if re.search(r"정리 끝|비웠|비움", text) and "꽉" not in text:
            out.append({"old": old, "new": new})
    return out


def reply_for(c, out, stale_items):
    nonce = dream_session.packet_meta(c, out["packet"])[0]
    return {"packet": out["packet"], "nonce": nonce, "drop": [], "merge": [], "links": [], "keep": [],
            "stale": stale_items}


def seed(c, old_text="작업 B 0/44. ChatGPT 저장 공간이 꽉 차 있어서 참조 이미지 첨부가 안 붙어."):
    old = store.add(c, scope="ad", source="live:a1", text=old_text, ts=D14).id
    fixed = store.add(c, scope="ad", source="live:c1",
                      text="ChatGPT 저장 공간 정리 끝났어. 6.81GB에서 3.25GB로 비웠고 지금 약 3%야.", ts=D15).id
    # unrelated state facts and later rows on other subjects stay untouched
    disk = store.add(c, scope="ad", source="live:a2", text="맥 디스크 남은 공간이 꽉 차서 Gradle 빌드가 멈췄어.",
                     ts=D16).id
    store.add(c, scope="ad", source="live:a3", text="앱A 서버 배포 끝났어. 오류 0건으로 정상이야.", ts=D17)
    gem = store.add(c, scope="ad", source="live:a4", text="Gemini 영상 생성은 시간당 한도에 막혀 있어.", ts=D16).id
    store.add(c, scope="ad", source="live:a5", text="Veo 쇼츠 38화 렌더 다시 했고 검수 정상이야.", ts=D17)
    return old, fixed, disk, gem


def test_old_full_pairs_with_newer_emptied_and_unrelated_state_facts_get_no_pair():
    c = store.connect(":memory:")
    old, fixed, disk, gem = seed(c)
    pairs = stale.find_pairs(c, "ad", now=NOW)
    assert [(p["old"], p["new"]) for p in pairs] == [(old, fixed)]
    assert "꽉 차" in pairs[0]["old_line"] and "정리 끝" in pairs[0]["new_line"]


def test_dream_packet_carries_the_pair_and_apply_hides_the_short_stale_row():
    c = store.connect(":memory:")
    old, fixed, disk, gem = seed(c)
    out = dream_session.prepare(c, "ad", now=NOW)
    assert out["pairs"] == [[old, fixed]]
    assert "## 옛 상태 확인" in out["text"] and "<<<MEM #%d OLD " % old in out["text"]
    assert "<<<MEM #%d NEW " % fixed in out["text"]
    res = dream_session.apply(c, "ad", reply_for(c, out, judge(c, out["pairs"])), now=NOW)
    assert res["ok"] and res["stale"] == [{"old": old, "new": fixed, "hidden": True}]
    assert old in res["changed"]
    row = lambda i: c.execute("SELECT * FROM memories WHERE id=?", (i,)).fetchone()
    assert row(old)["superseded_by"] == fixed
    for i in (fixed, disk, gem):
        assert row(i)["superseded_by"] is None
    assert c.execute("SELECT verdict FROM stale_checks WHERE old_id=? AND new_id=?", (old, fixed)).fetchone()[0] == 1
    assert c.execute("SELECT 1 FROM links WHERE src=? AND dst=? AND rel='follows'", (fixed, old)).fetchone()
    assert "옛상태 1" in dream_session.summary(res)
    assert all(h["id"] != old for h in store.search(c, "ChatGPT 저장", scopes=["ad"]))
    assert stale.find_pairs(c, "ad", now=NOW) == []  # judged: not asked again


def test_long_stale_row_keeps_its_other_facts_and_is_labelled_in_recall_and_topic():
    c = store.connect(":memory:")
    long_text = ("작업 B 0/44. ChatGPT 저장 공간이 꽉 차 있어서 참조 이미지 첨부가 안 붙어. "
                 + "앱C 광고 메일 34곳 발송 완료, 게임A 맵8 타일 3장 요청 접수. " * 12)
    old, fixed, _, _ = seed(c, old_text=long_text)
    assert len(long_text) > stale.HIDE_MAX_CHARS
    out = dream_session.prepare(c, "ad", now=NOW)
    res = dream_session.apply(c, "ad", reply_for(c, out, judge(c, out["pairs"])), now=NOW)
    assert res["stale"] == [{"old": old, "new": fixed, "hidden": False}]
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (old,)).fetchone()[0] is None
    assert stale.marks_for(c, [old]) == {old: fixed}
    block = store.recall(c, "ad", query="ChatGPT 저장", query_tags=[], max_age_days=None, now=NOW)
    assert stale.label(fixed) in block
    assert stale.label(fixed) in store.topic(c, "ChatGPT 저장 공간 상태 어때", scopes=["ad"], now=NOW)


def test_pairs_the_judge_left_out_are_recorded_as_no_and_unknown_pairs_are_rejected():
    c = store.connect(":memory:")
    old, fixed, disk, _ = seed(c)
    out = dream_session.prepare(c, "ad", now=NOW)
    res = dream_session.apply(c, "ad", reply_for(c, out, [{"old": disk, "new": fixed}]), now=NOW)
    assert res["stale"] == [] and any("옛 상태 쌍" in r["why"] for r in res["rejected"])
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (disk,)).fetchone()[0] is None
    assert c.execute("SELECT verdict FROM stale_checks WHERE old_id=?", (old,)).fetchone()[0] == 0
    assert stale.marks_for(c, [old]) == {}


def test_owner_lines_are_never_hidden_only_labelled():
    c = store.connect(":memory:")
    old, fixed, _, _ = seed(c, old_text="[오너] ChatGPT 저장 공간이 꽉 차 있어서 첨부가 안 붙어.")
    out = dream_session.prepare(c, "ad", now=NOW)
    res = dream_session.apply(c, "ad", reply_for(c, out, [{"old": old, "new": fixed}]), now=NOW)
    assert res["stale"] == [{"old": old, "new": fixed, "hidden": False}]


def test_owner_scope_rows_are_no_evidence_for_other_sessions():
    c = store.connect(":memory:")
    store.add(c, scope="ad", source="live:a1", text="ChatGPT 저장 공간이 꽉 차 있어서 첨부가 안 붙어.", ts=D14)
    store.add(c, scope="owner", source="live:o1", text="ChatGPT 저장 공간 정리 끝났어. 3%로 비웠어.", ts=D15)
    assert stale.find_pairs(c, "ad", now=NOW) == []


def test_a_newer_row_that_repeats_the_condition_is_no_evidence():
    c = store.connect(":memory:")
    store.add(c, scope="ad", source="live:a1", text="ChatGPT 저장 공간이 꽉 차 있어서 첨부가 안 붙어.", ts=D14)
    store.add(c, scope="ad", source="live:a2",
              text="재시도는 고쳤어. 그래도 ChatGPT 저장 공간이 꽉 차서 참조 이미지를 못 붙여.", ts=D16)
    assert stale.find_pairs(c, "ad", now=NOW) == []


def test_topic_labels_an_unjudged_old_state_line_when_newer_lines_exist():
    c = store.connect(":memory:")
    old = store.add(c, scope="ad", source="live:a1", text="Rodin 백업 다운로드가 막혀 있어.", ts=D14).id
    store.add(c, scope="ad", source="live:a2", text="Rodin 백업 다운로드 128개 받았어.", ts=D17)
    out = store.topic(c, "Rodin 백업 어떻게 됐어", scopes=["ad"], now=NOW)
    line = [ln for ln in out.splitlines() if ln.startswith("- #%d " % old)][0]
    assert line.endswith("(옛 상태일 수 있음)")


def test_rows_of_a_role_the_session_cannot_recall_never_enter_its_packet():
    c = store.connect(":memory:")
    old = store.add(c, scope="ad", source="live:a1", text="ChatGPT 저장 공간이 꽉 차 있어서 첨부가 안 붙어.", ts=D14).id
    other = store.add(c, scope="gamea", source="live:v1",
                      text="ChatGPT 저장 공간 정리 끝났어. 3%로 비웠어. 비밀 작업 메모.", ts=D15).id
    assert stale.find_pairs(c, "ad", now=NOW) == []
    out = dream_session.prepare(c, "ad", now=NOW)
    assert out["packet"] is None or "#%d " % other not in out["text"]
    # the controller recalls every scope (cli._topic_scopes rule): it may use the same row for its own old fact
    mine = store.add(c, scope="controller", source="live:k1", text="ChatGPT 저장 공간이 꽉 차서 첨부 안 붙어.", ts=D14).id
    assert [(p["old"], p["new"]) for p in stale.find_pairs(c, "controller", now=NOW)] == [(mine, other)]
    assert old not in {p["old"] for p in stale.find_pairs(c, "controller", now=NOW)}


def test_shared_scope_rows_are_evidence_inside_the_family():
    c = store.connect(":memory:")
    old = store.add(c, scope="appa", source="live:i1", text="페이 결제 서버 배포가 막혀 있어.", ts=D14).id
    new = store.add(c, scope="appafamily", source="live:f1", text="페이 결제 서버 배포 다시 됨, 복구 끝났어.", ts=D16).id
    store.add(c, scope="appb", source="live:h1", text="페이 결제 서버 배포 정상, 복구 끝났어.", ts=D17)  # not recallable
    assert [(p["old"], p["new"]) for p in stale.find_pairs(c, "appa", now=NOW)] == [(old, new)]


def test_apply_refuses_to_supersede_with_a_row_outside_the_sessions_recall():
    c = store.connect(":memory:")
    old, fixed, _, _ = seed(c)
    other = store.add(c, scope="gamea", source="live:v1", text="ChatGPT 저장 공간 정리 끝났어. 비웠어.", ts=D16).id
    out = dream_session.prepare(c, "ad", now=NOW)
    # a forged packet row naming an out-of-range newer memory (prepare never builds one)
    c.execute("UPDATE dream_packets SET pairs=? WHERE id=?", ("[[%d, %d]]" % (old, other), out["packet"]))
    c.commit()
    res = dream_session.apply(c, "ad", reply_for(c, out, [{"old": old, "new": other}]), now=NOW)
    assert res["stale"] == [] and any(r["why"] == "범위 밖 새 기억" for r in res["rejected"])
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (old,)).fetchone()[0] is None
    assert not c.execute("SELECT 1 FROM links WHERE src=? AND dst=?", (other, old)).fetchone()
    assert stale.marks_for(c, [old]) == {}
