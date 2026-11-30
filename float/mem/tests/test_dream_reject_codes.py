"""Every rejected item carries a short reason code; an empty reply is reported, not applied."""
import time

from memcore import dream_session, store

NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))
OLD = "2026-11-16T04:00:00+09:00"
OLDER = "2026-11-15T09:30:00+09:00"


def seed(c):
    a = store.add(c, scope="appa", source="a", text="결제 버튼 색 파랑으로 결정 커밋 3233552", ts=OLDER, base_tags=["결제"]).id
    b = store.add(c, scope="appa", source="b", text="결제 버튼 색 빨강으로 바꿈 커밋 9761a55", ts=OLD, base_tags=["결제"]).id
    chat = store.add(c, scope="appa", source="c", text="ㅇㅋ", ts=OLD, base_tags=["잡담"]).id
    eng = store.add(c, scope="appa", source="e", text="appe commit 24c5b2c1 went live at 20:49 with no failures.",
                    ts=OLD, base_tags=["결제"]).id
    return a, b, chat, eng


def reply(c, pid, **kw):
    out = {"packet": pid, "nonce": dream_session.packet_meta(c, pid)[0], "drop": [], "merge": [], "links": [],
           "keep": [], "stale": []}
    out.update(kw)
    return out


def test_every_rejected_item_has_a_known_reason_code():
    c = store.connect(":memory:")
    a, b, chat, eng = seed(c)
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    rep = reply(c, pid,
                drop=[{"id": 999999}, {"id": a}],                       # not in packet / holds a fact
                merge=[{"topic": "결제", "ids": [b, eng], "premise": "결제 버튼 색 빨강", "premise_src": [b],
                        "timeline": [{"what": "결제 버튼 색 빨강으로 바꿈 9761a55", "src": [b]},
                                     {"what": "앱E09 커밋이 라이브 됨", "src": [eng]}]},  # translated: not in row
                       {"topic": "결제", "ids": [a], "premise": "x", "timeline": []}],
                links=[{"src": a, "dst": chat}],                        # no reason
                stale=[{"old": a, "new": b}])                           # pair never shown
    out = dream_session.apply(c, "appa", rep, now=NOW)
    codes = [r["code"] for r in out["rejected"]]
    assert set(codes) <= set(dream_session.REJECT_CODES)
    assert codes.count("not_in_packet") == 1 and "keeps_fact" in codes
    assert "timeline_not_in_source" in codes and "too_few_ids" in codes
    assert "link_no_reason" in codes and "unknown_pair" in codes
    line = [r for r in out["rejected"] if r["code"] == "timeline_not_in_source"][0]
    assert line["line"] == 1  # which timeline line failed
    stored = dream_session.recent_runs(c)[0]
    assert stored["id"] == pid
    assert "timeline_not_in_source" in dream_session.summary(out)


def test_drop_cap_and_used_ids_have_their_own_codes():
    c = store.connect(":memory:")
    rows = [store.add(c, scope="appa", source="s%d" % i, text="잡담 ㅇㅋ 그래", ts=OLD, base_tags=["잡"]).id
            for i in range(4)]
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    out = dream_session.apply(c, "appa", reply(c, pid, drop=[{"id": rows[0]}, {"id": rows[0]}, {"id": rows[1]}]),
                              now=NOW)
    assert [r["code"] for r in out["rejected"]] == ["already_used", "drop_cap"]


def test_empty_reply_is_reported_with_a_retry_hint_and_leaves_the_packet_open():
    c = store.connect(":memory:")
    seed(c)
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    out = dream_session.apply(c, "appa", reply(c, pid), now=NOW)
    assert not out["ok"] and out["empty_reply"] and "빈 답" in out["error"] and "retry" in out["error"]
    assert "빈 답" in dream_session.summary(out)
    pk = c.execute("SELECT applied_ts FROM dream_packets WHERE id=?", (pid,)).fetchone()
    assert pk["applied_ts"] is None  # mem dream retry may still set it aside
    assert c.execute("SELECT count(*) FROM dreamed").fetchone()[0] == 0


def test_keep_only_reply_is_a_valid_nothing_to_change_answer():
    c = store.connect(":memory:")
    a, b, chat, eng = seed(c)
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    out = dream_session.apply(c, "appa", reply(c, pid, keep=[a, b, chat, eng]), now=NOW)
    assert out["ok"] and sorted(out["kept"]) == sorted([a, b, chat, eng]) and not out["rejected"]


def test_instructions_teach_the_common_fixes():
    text = dream_session.INSTRUCTIONS
    assert "번역" in text            # English rows stay English (58% of rejected merge rows were English)
    assert "keep" in text and "빈" in text
    assert "reason" in text          # links need a reason
    assert "예" in text              # a tiny worked example
    assert len(text) < 2600          # Haiku reads it every packet


def test_the_worked_example_in_the_instructions_passes_apply():
    c = store.connect(":memory:")
    r11 = store.add(c, scope="appa", source="a", text="appe commit 24c5b2c1 went live at 20:49 with no failures",
                    ts=OLDER, base_tags=["배포"]).id
    r12 = store.add(c, scope="appa", source="b", text="appe 3d4b793a가 00:00에 라이브 됐어. 웹훅 대기 뒤 빌드, Node 22.23.4 고정",
                    ts=OLD, base_tags=["배포"]).id
    r13 = store.add(c, scope="appa", source="c", text="ㅇㅋ", ts=OLD, base_tags=["배포"]).id
    store.add(c, scope="appa", source="d", text="appe health 확인 부탁", ts=OLD, base_tags=["배포"])  # drop cap 1
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    rep = reply(c, pid, merge=[{"topic": "appe 배포", "ids": [r11, r12], "premise": "appe: 웹훅 대기 → 빌드 → 라이브",
                                "premise_src": [r12], "reason": "같은 appe 배포",
                                "timeline": [{"what": "appe commit 24c5b2c1 went live 20:49 with no failures", "src": [r11]},
                                             {"what": "appe 3d4b793a 라이브, Node 22.23.4 고정", "src": [r12]}]}],
                drop=[{"id": r13, "reason": "잡담"}])
    out = dream_session.apply(c, "appa", rep, now=NOW)
    assert out["ok"] and not out["rejected"] and len(out["merged"]) == 1 and out["dropped"][0]["id"] == r13
    assert sorted(out["merged"][0]["hidden"]) == sorted([r11, r12])  # no keyword lost
    # the wrong example (translated line) is rejected with its code
    pid2_c = store.connect(":memory:")
    a = store.add(pid2_c, scope="appa", source="a", text="appe commit 24c5b2c1 went live at 20:49 with no failures",
                  ts=OLDER, base_tags=["배포"]).id
    b = store.add(pid2_c, scope="appa", source="b", text="appe 3d4b793a가 00:00에 라이브 됐어. 웹훅 대기 뒤 빌드",
                  ts=OLD, base_tags=["배포"]).id
    pid2 = dream_session.prepare(pid2_c, "appa", now=NOW)["packet"]
    bad = reply(pid2_c, pid2, merge=[{"topic": "appe", "ids": [a, b], "premise": "appe: 웹훅 대기 → 빌드",
                                      "premise_src": [b], "timeline": [{"what": "앱E09 커밋 배포 완료", "src": [a]},
                                                                       {"what": "appe 3d4b793a 라이브", "src": [b]}]}])
    out = dream_session.apply(pid2_c, "appa", bad, now=NOW)
    assert out["rejected"][0]["code"] == "timeline_not_in_source"
