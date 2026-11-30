"""topic() on the FTS/tail index must return exactly what the old LIKE + full-row scan returned, and stay fast."""
import random
import time

from memcore import store

NOW = 1795060000.0
TS = "2026-11-18T10:00:00"


def _old_text_ids(conn, terms):
    long_terms = [t for t in terms if len(t) >= 3]
    ids = set()
    if long_terms:
        q = " OR ".join(store._fts_quote(t) for t in long_terms)
        ids |= {r[0] for r in conn.execute("SELECT rowid FROM memories_fts WHERE memories_fts MATCH ?", (q,))}
    for t in (t for t in terms if len(t) < 3):
        like = "%" + t.replace("%", "") + "%"
        ids |= {r[0] for r in conn.execute("SELECT id FROM memories WHERE lower(text) LIKE ?", (like,))}
    return ids


def _old_term_ids(conn, term, where, params, live=None):
    ids = _old_text_ids(conn, [term])
    if not ids:
        return set()
    return {r["id"] for r in store._rows(conn, ids, where, params)}


def _fixture(conn):
    texts = [
        "앱A 결제 오류 고쳐", "결제 화면은 앱A", "앱E 일정 앱A", "앱A", "APPA UI 깨짐 ui", "ui",
        "페이 송금대행 정산 앱B", "앱B 정산 메모 페이", "앱C 광고 요청", "광고 감시 알림 앱C",
        "달력 일정 날짜", "날짜 정하기 루프 달력", "앱D 쇼츠 상하단", "쇼츠 업로드 앱D 유튜브",
        "Ui 끝에 대문자 UI", "앱A는 조사 붙음", "정산\n줄바꿈 앱A\n", "가앱A나", "결제",
    ]
    ids = []
    for i, t in enumerate(texts):
        scope = ["controller", "appa", "appb"][i % 3]
        ids.append(store.add(conn, scope=scope, source="t%d" % i, text=t, ts=TS).id)
    store.supersede(conn, ids[1], ids[2])                    # hidden by superseded_by
    store.link(conn, ids[3], ids[4], "replaces")             # hidden by a live 'replaces' link
    conn.commit()
    return ids


PROMPTS = ["앱A 결제 오류 다시 확인해줘", "앱B 정산 송금대행 페이 연동 상태 어때", "앱C 광고 요청 감시 알림 고쳐",
           "앱D 유튜브 업로드 쇼츠 상하단 확인", "달력 일정 날짜 정하기 루프 돌려줘", "ui 깨진거 APPA 확인해"]


def test_short_words_match_the_like_scan_exactly():
    c = store.connect(":memory:")
    _fixture(c)
    for t in ["앱A", "결제", "ui", "UI", "정산", "타\n", "가인", "없음"]:
        assert store._text_ids(c, [t]) == _old_text_ids(c, [t]), t


def test_topic_output_is_unchanged(monkeypatch):
    c = store.connect(":memory:")
    _fixture(c)
    for scopes in (None, ["appa"], ["controller", "appb"]):
        new = [store.topic(c, p, scopes=scopes, now=NOW) for p in PROMPTS]
        with monkeypatch.context() as m:
            m.setattr(store, "_term_ids", _old_term_ids)
            m.setattr(store, "_text_ids", _old_text_ids)
            old = [store.topic(c, p, scopes=scopes, now=NOW) for p in PROMPTS]
        assert new == old
        assert any(new)


def test_without_tail_index_falls_back_to_like():
    c = store.connect(":memory:")
    _fixture(c)
    c.execute("DROP INDEX ix_mem_tail2")
    assert store._text_ids(c, ["앱A"]) == _old_text_ids(c, ["앱A"])


def test_topic_is_fast_on_a_large_table():
    c = store.connect(":memory:")
    rnd = random.Random(7)
    words = ["결제", "정산", "페이", "앱B", "앱A", "앱E", "광고", "알림", "감시", "요청", "오류", "업로드"]
    filler = "가나다라마바사아자차카타파하" * 40                 # ~560 chars of row text that LIKE had to read
    rows = [(TS, ["controller", "appa", "appb"][i % 3], "s", "fact",
             " ".join(rnd.sample(words, 3)) + " " + filler + " %d" % i, "h%d" % i, TS) for i in range(30000)]
    c.executemany("INSERT INTO memories(ts, scope, source, kind, text, hash, created_at) VALUES (?,?,?,?,?,?,?)", rows)
    c.commit()
    t0 = time.perf_counter()
    for p in PROMPTS:
        store.topic(c, p, scopes=None, now=NOW)
    new_s = time.perf_counter() - t0
    c.execute("DROP INDEX ix_mem_tail2")                     # forces the old LIKE path for comparison
    t0 = time.perf_counter()
    for p in PROMPTS:
        store.topic(c, p, scopes=None, now=NOW)
    like_s = time.perf_counter() - t0
    assert new_s < 2.0, new_s
    assert new_s < like_s, (new_s, like_s)
