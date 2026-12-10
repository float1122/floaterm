
from memcore import roles as roles_mod
from memcore import store


def db():
    return store.connect(":memory:")


def fake_tagger(mapping):
    def complete(text):
        for k, v in mapping.items():
            if k in text:
                return v
        return '["기타"]'
    return complete


def test_ranking_is_tag_overlap_then_newest_like_reference_engines():
    c = db()
    t = fake_tagger({"쿠폰": '["환율", "쿠폰"]', "영어": '["환율"]', "웹훅": '["결제"]', "옛": '["환율", "쿠폰"]'})
    old = store.add(c, scope="appa", source="t", text="옛 환율 쿠폰 메모", ts="2026-10-01T00:00:00+09:00", tagger=t).id
    one = store.add(c, scope="appa", source="t", text="환율 화면 영어 금지", ts="2026-10-15T00:00:00+09:00", tagger=t).id
    two = store.add(c, scope="appa", source="t", text="환율 결과 쿠폰 수정", ts="2026-10-10T00:00:00+09:00", tagger=t).id
    store.add(c, scope="appa", source="t", text="결제 웹훅 재시도", tagger=t)
    q = ["환율", "쿠폰"]
    relevance = store.search(c, "", scope="appa", query_tags=q)
    assert [h["id"] for h in relevance] == [two, old, one]          # overlap 2,2,1; newest first on ties
    assert [h["score"] for h in relevance] == [2, 2, 1]
    appa = store.search(c, "", scope="appa", query_tags=q, order="newest")
    assert [h["id"] for h in appa] == [one, two, old]           # createdAt desc, then overlap
    assert all(h["importance"] == 1 for h in relevance)         # engine fallback; not used for ranking


def test_text_matches_fill_in_after_tag_hits():
    c = db()
    tagged = store.add(c, scope="appa", source="t", text="환율 규칙", tagger=fake_tagger({"환율": '["환율"]'})).id
    plain = store.add(c, scope="appa", source="t", text="환율 얘기 (태그 없음)").id
    assert [h["id"] for h in store.search(c, "환율", scope="appa")] == [tagged, plain]


def test_superseded_rows_are_skipped_and_newest_wins():
    c = db()
    old = store.add(c, scope="owner", source="tg:1", text="묶음은 90초 기준", kind="rule").id
    new = store.add(c, scope="owner", source="tg:2", text="묶음은 3분 기준", kind="rule", supersedes=old).id
    hits = store.search(c, "묶음")
    assert [h["id"] for h in hits] == [new]
    assert {h["id"] for h in store.search(c, "묶음", include_superseded=True)} == {old, new}


def test_identical_text_keeps_newest():
    c = db()
    store.add(c, scope="owner", source="a", text="같은 규칙", ts="2026-10-01T00:00:00+09:00")
    n = store.add(c, scope="owner", source="b", text="같은 규칙", ts="2026-10-16T00:00:00+09:00").id
    assert [h["id"] for h in store.search(c, "규칙")] == [n]


def test_add_is_idempotent_and_redacts():
    c = db()
    r1 = store.add(c, scope="owner", source="x", text="키 sk-proj-abcdefghijklmnopqrstuvwx 저장")
    r2 = store.add(c, scope="owner", source="x", text="키 sk-proj-abcdefghijklmnopqrstuvwx 저장")
    assert r1.id == r2.id and r2.created is False
    row = c.execute("SELECT text FROM memories WHERE id=?", (r1.id,)).fetchone()
    assert "sk-proj" not in row["text"] and "[REDACTED]" in row["text"]


def test_replace_source_supersedes_previous_version():
    c = db()
    a = store.add(c, scope="owner", source="memory-file:x.md", text="v1", replace_source=True).id
    b = store.add(c, scope="owner", source="memory-file:x.md", text="v2", replace_source=True)
    assert b.superseded == a
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (a,)).fetchone()[0] == b.id


def test_purge_previous_deletes_old_rows_and_their_search_entries(tmp_path):
    c = store.connect(str(tmp_path / "scratch.db"))
    src = "todo:fake1"
    a = store.add(c, scope="controller", source=src, text="할 일: Zorbfake 에게 전화",
                  replace_source=True).id
    b = store.add(c, scope="controller", source=src, text="할 일: Zorbfake 에게 전화 — 상태: done",
                  replace_source=True).id
    other = store.add(c, scope="controller", source="todo:fake2", text="할 일: Fakename 메모", replace_source=True).id
    store.add(c, scope="controller", source="todo:fake2", text="할 일: 메모 v2", replace_source=True)
    c.execute("INSERT INTO links(src, dst, rel, created_at) VALUES (?,?,'follows','x')", (b, a))
    before = {x[0] for x in c.execute("SELECT rowid FROM memories_fts WHERE memories_fts MATCH ?", ('"Zorbfake"',))}
    assert before == {a, b}
    r = store.add(c, scope="controller", source=src, text="할 일: 고객에게 전화", replace_source=True,
                  purge_previous=True)
    assert r.created
    rows = c.execute("SELECT id FROM memories WHERE source=?", (src,)).fetchall()
    assert [x[0] for x in rows] == [r.id]
    fts = [x[0] for x in c.execute("SELECT rowid FROM memories_fts WHERE memories_fts MATCH ?", ('"Zorbfake"',))]
    assert fts == []
    assert c.execute("SELECT count(*) FROM links WHERE src IN (?,?) OR dst IN (?,?)", (a, b, a, b)).fetchone()[0] == 0
    # another source keeps its history; off by default
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (other,)).fetchone()[0] is not None
    # going back to an older text (now a fresh row) purges too
    back = store.add(c, scope="controller", source=src, text="할 일: 고객에게 전화 v2", replace_source=True,
                     purge_previous=True)
    again = store.add(c, scope="controller", source=src, text="할 일: 고객에게 전화 v2", replace_source=True,
                      purge_previous=True)
    assert again.id == back.id
    assert [x[0] for x in c.execute("SELECT id FROM memories WHERE source=?", (src,))] == [back.id]


def test_role_filters():
    c = db()
    store.add(c, scope="controller", source="peer", text="[앱A → 컨트롤러] 배포 완료", from_role="appa", to_role="controller")
    store.add(c, scope="controller", source="peer", text="[컨트롤러 → 앱B] 배포 해", from_role="controller", to_role="appb")
    assert len(store.search(c, "배포", from_role="appa")) == 1
    assert store.search(c, "배포", to_role="appb")[0]["from_role"] == "controller"


def test_fts_long_terms_and_tag_tokens():
    c = db()
    store.add(c, scope="appa", source="t", text="서머타임 안내 배포", tagger=fake_tagger({"서머": '["서머타임"]'}))
    assert store.search(c, "서머타임", scope="appa")
    assert store.search(c, "서머타임 결과")  # partial term match still found


def test_recall_block_uses_tag_tree_and_summary_format():
    c = db()
    t = fake_tagger({"환율": '["환율"]', "앱B": '["앱B"]'})
    for i in range(60):
        store.add(c, scope="appa", source="t", text="환율 메모 %d. " % i + "가" * 300 + ".", tagger=t)
    store.add(c, scope="owner", source="o", text="환율 결과는 엔진에서만 뽑아", kind="rule", tagger=t)
    store.add(c, scope="appb", source="h", text="앱B 전용 환율", tagger=t)
    out = store.recall(c, "appa", "", k=20, label=roles_mod.load().label, budget=3000)
    lines = out.splitlines()
    # The tree de-duplicates tag strings; owner "환율/0" and appa "환율/0" count once (per-scope indexes)
    assert lines[0] == "최근 기억 구조:" and lines[1] == "- 환율: 60개"
    assert "[관련 과거 요약 — 태그: 환율]" in lines
    assert "(과거 대화 요약 — 현재 상황 아님) ---" in out
    assert "엔진에서만" not in out and "앱B 전용" not in out   # owner rows go to controller only
    assert store.est_tokens(out) <= 3000
    assert sum(1 for ln in lines if ln.startswith("--- ")) <= 20


def test_recall_count_is_k():
    c = db()
    for i in range(30):
        store.add(c, scope="appa", source="t", text="짧은 메모 %d" % i)
    out = store.recall(c, "appa", "", k=7)
    assert sum(1 for ln in out.splitlines() if ln.startswith("--- ")) == 7


def test_recall_tree_lines_follow_tree_max():
    c = db()
    t = fake_tagger({"메모%02d" % i: '["주제%02d"]' % i for i in range(15)})
    for i in range(15):
        store.add(c, scope="appa", source="t", text="메모%02d 내용" % i, tagger=t)

    def tree_lines(out):
        return [ln for ln in out.split("\n\n")[0].splitlines() if ln.startswith("- ")]

    assert len(tree_lines(store.recall(c, "appa", "", k=5))) == 10   # default 10
    out = store.recall(c, "appa", "", k=5, tree_max=3)
    assert len(tree_lines(out)) == 3
    header = next(ln for ln in out.splitlines() if ln.startswith("[관련 과거 요약 — 태그: "))
    assert len(header.split(": ", 1)[1].rstrip("]").split(", ")) == 3   # query tags cut too


def test_appa_excerpt_rules():
    from memcore.excerpt import excerpt_by_length, split_sentences
    assert excerpt_by_length("짧은 글.") == "짧은 글."
    long = " ".join("문장 번호 %02d 입니다 내용이 조금 깁니다." % i for i in range(30))
    ex = excerpt_by_length(long)
    assert " …(중략)" in ex and ex.startswith("문장 번호 00") and ex.endswith("문장 번호 29 입니다 내용이 조금 깁니다.")
    assert split_sentences("흠. 오늘은 좋은 날이야. 알았지?") == ["흠. 오늘은 좋은 날이야. 알았지?"]


def test_reverted_source_text_is_revived():
    c = db()
    a = store.add(c, scope="owner", source="memory-file:x.md", text="A", replace_source=True).id
    b = store.add(c, scope="owner", source="memory-file:x.md", text="B", replace_source=True).id
    again = store.add(c, scope="owner", source="memory-file:x.md", text="A", replace_source=True)
    assert again.id == a
    live = [r[0] for r in c.execute("SELECT id FROM memories WHERE superseded_by IS NULL")]
    assert live == [a]
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (b,)).fetchone()[0] == a


def test_recall_keeps_going_past_one_huge_memory(tmp_path):
    from memcore import store
    conn = store.connect(str(tmp_path / "m.db"))
    huge = "가" * 6000  # one "sentence", no boundaries: excerpt returns it whole
    store.add(conn, text=huge, scope="controller", source="t:1", base_tags=["업데이트"])
    for i in range(5):
        store.add(conn, text="짧은 기억 %d 입니다. 내용이 조금 있어요." % i, scope="controller",
                  source="t:%d" % (i + 2), base_tags=["업데이트"])
    out = store.recall(conn, "controller")
    assert out.count("--- ") == 6
    assert store.est_tokens(out) <= store.RECALL_TOKEN_BUDGET
