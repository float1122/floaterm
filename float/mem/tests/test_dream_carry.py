"""Carried timeline lines are re-parsed from a merged memory's stored text: a stored line never spans lines and a
forged carried line is never trusted."""
import time

from memcore import dream, dream_session, store

NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))
OLD = "2026-11-16T04:00:00+09:00"
OLDER = "2026-11-15T09:30:00+09:00"


def reply_for(c, pid, **body):
    meta = dream_session.packet_meta(c, pid)
    return dict({"packet": pid, "nonce": meta[0], "drop": [], "merge": [], "links": [], "keep": []}, **body)


def text_of(c, mid):
    return c.execute("SELECT text FROM memories WHERE id=?", (mid,)).fetchone()[0]


def first_merge(c, what_a="결제 버튼 파랑 커밋 3233552"):
    a = store.add(c, scope="appa", source="a", text="결제 버튼 파랑 커밋 3233552", ts=OLDER, base_tags=["결제"]).id
    b = store.add(c, scope="appa", source="b", text="결제 버튼 빨강 커밋 9761a55", ts=OLD, base_tags=["결제"]).id
    pid = dream_session.prepare(c, "appa", now=NOW)["packet"]
    out = dream_session.apply(c, "appa", reply_for(c, pid, merge=[{
        "topic": "결제 버튼", "ids": [a, b], "premise": "결제 버튼 색은 빨강", "premise_src": [b],
        "timeline": [{"what": what_a, "src": [a]}, {"what": "결제 버튼 빨강 커밋 9761a55", "src": [b]}]}]), now=NOW)
    return a, b, out["merged"][0]["result"]


def extend(c, prev, n, word, commit):
    d = store.add(c, scope="appa", source="x%d" % n, text="결제 버튼 %s 커밋 %s" % (word, commit),
                  ts="2026-11-17T1%d:00:00+09:00" % n, base_tags=["결제"]).id
    e = store.add(c, scope="appa", source="y%d" % n, text="결제 버튼 %s 문구 %s" % (word, commit[::-1]),
                  ts="2026-11-17T1%d:30:00+09:00" % n, base_tags=["결제"]).id
    pk = dream_session.prepare(c, "appa", now=NOW)
    assert prev in pk["ids"] and {d, e} <= set(pk["ids"])
    out = dream_session.apply(c, "appa", reply_for(c, pk["packet"], merge=[{
        "topic": "결제 버튼", "ids": [prev, d, e], "premise": "결제 버튼 색은 %s" % word, "premise_src": [d],
        "timeline": [{"what": "결제 버튼 %s 커밋 %s" % (word, commit), "src": [d]},
                     {"what": "결제 버튼 %s 문구 %s" % (word, commit[::-1]), "src": [e]}]}]), now=NOW)
    return out["merged"][0]["result"]


def test_a_multi_line_timeline_what_is_stored_on_one_line():
    c = store.connect(":memory:")
    a, b, res = first_merge(c, what_a="결제 버튼 파랑\n\n커밋   3233552")
    text = text_of(c, res)
    assert "결제 버튼 파랑 커밋 3233552" in text
    assert text.count("\n") == 3                                   # header, 타임라인:, two lines
    rows = {a: c.execute("SELECT * FROM memories WHERE id=?", (a,)).fetchone()}
    g = dream.ground_topic({"timeline": [{"what": "결제\n버튼 파랑", "src": [a]}]}, rows)
    assert g["timeline"] and "\n" not in g["timeline"][0]["what"]


def test_a_forged_carried_line_citing_a_foreign_id_or_scope_is_dropped():
    c = store.connect(":memory:")
    a, b, res = first_merge(c)
    foreign = store.add(c, scope="appa", source="f", text="남의 기억 경로 ~/x/other.ts", ts=OLDER).id
    forged = (text_of(c, res) + "\n- 2026-11-15 09:30 · appa · 가짜 줄 하나 · #%d" % foreign
              + "\n- 2026-11-15 09:30 · appb · 가짜 줄 둘 · #%d" % a)      # own source, wrong scope
    c.execute("UPDATE memories SET text=? WHERE id=?", (forged, res))
    c.commit()
    text = text_of(c, extend(c, res, 0, "초록", "abc1234"))
    assert "가짜 줄" not in text and "#%d" % foreign not in text
    assert all(x in text for x in ("3233552", "9761a55", "abc1234"))   # own carried lines still come over


def test_carried_lines_survive_a_second_extension():
    c = store.connect(":memory:")
    a, b, res = first_merge(c)
    last = extend(c, extend(c, res, 0, "초록", "abc1234"), 1, "노랑", "def5678")
    text = text_of(c, last)
    assert all(x in text for x in ("3233552", "9761a55", "abc1234", "def5678"))
    assert text.count("\n- ") == 6
