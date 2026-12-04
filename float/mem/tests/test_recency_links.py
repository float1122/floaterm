"""Newest memory wins on the same topic, replaced memories hide, links expand, notes archive,
topic recall at prompt time, cold tier export/import, dream plan."""
import datetime as dt
import json
import time

from memcore import dream, notes, store, tier

NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))


def db():
    return store.connect(":memory:")


def test_ts_formats_compare_as_instants():
    assert store.ts_epoch("2026-11-16T04:56:59+09:00") == store.ts_epoch("2026-11-15T19:56:59Z")
    assert store.ts_epoch("2026-11-16T04:56:59+0900") == store.ts_epoch("2026-11-16T04:56:59+09:00")
    assert store.ts_epoch("garbage") == 0.0


def test_recent_order_prefers_newer_on_same_topic_over_extra_generic_tag():
    c = db()
    old = store.add(c, scope="controller", source="a", text="대시보드 점수 수집 안 함", ts="2026-11-01T10:00:00+09:00",
                    base_tags=["앱C", "점수", "수집"]).id
    new = store.add(c, scope="controller", source="b", text="대시보드 서버 숫자 -10 라이브", ts="2026-11-16T04:56:00+09:00",
                    base_tags=["앱C", "점수"]).id
    q = ["앱C", "점수", "수집"]
    assert [h["id"] for h in store.search(c, "", scope="controller", query_tags=q)][0] == old   # relevance: overlap first
    assert [h["id"] for h in store.search(c, "", scope="controller", query_tags=q, order="recent", now=NOW)][0] == new


def test_recall_skips_memories_older_than_max_age_and_labels_age():
    c = db()
    store.add(c, scope="controller", source="a", text="아주 옛 기억", ts="2026-10-01T10:00:00+09:00", base_tags=["업무"])
    store.add(c, scope="controller", source="b", text="사흘 전 기억", ts="2026-11-16T10:00:00+09:00", base_tags=["업무"])
    out = store.recall(c, "controller", now=NOW, max_age_days=14)
    assert "사흘 전 기억" in out and "아주 옛 기억" not in out
    assert "--- 2026-11-16 · 3일 전 (과거 대화 요약 — 현재 상황 아님) ---" in out


def test_replaced_memory_is_hidden_and_expand_reaches_it():
    c = db()
    old = store.add(c, scope="controller", source="a", text="대시보드 점수 안 띄움", base_tags=["대시보드"]).id
    new = store.add(c, scope="controller", source="b", text="대시보드 점수 서버÷2 −10으로 띄움", base_tags=["대시보드"]).id
    assert store.link(c, new, old, "대체함")
    ids = [h["id"] for h in store.search(c, "대시보드", scope="controller")]
    assert ids == [new]
    assert old in [h["id"] for h in store.search(c, "대시보드", scope="controller", include_superseded=True)]
    out = store.expand(c, new)
    assert "=== #%d" % new in out and "#%d (#%d 대체함→ #%d)" % (old, new, old) in out and "안 띄움" in out
    assert "연결: #%d → 대체함" % old in store.recall(c, "controller")


def test_auto_link_by_tg_number():
    c = db()
    a = store.add(c, scope="controller", source="x1", text="[오너] 대시보드 색 바꿔 (tg 12001)").id
    b = store.add(c, scope="controller", source="x2", text="tg 12001 반영: 파란색 배포").id
    assert [(r[0], r[1], r[2]) for r in c.execute("SELECT src, dst, rel FROM links")] == [(b, a, "follows")]


def test_topic_picks_rare_words_newest_first_and_stays_under_cap():
    c = db()
    for i in range(100):
        store.add(c, scope="controller", source="n%d" % i, text="앱C 일반 작업 %d" % i)
    store.add(c, scope="homepage", source="h1", text="대시보드 수집 안 함", ts="2026-11-10T00:00:00+09:00")
    store.add(c, scope="p17", source="m1", text="대시보드 공식: 평균값 사용", ts="2026-11-16T04:57:00+09:00")
    out = store.topic(c, "앱C에 대시보드은 점수 띄우고 있어?", scopes=None, now=NOW)
    lines = out.splitlines()
    assert lines[0].startswith("[주제 기억 — 키워드: 대시보드")
    assert "평균값" in lines[1] and "수집 안 함" in lines[2]          # newest first
    assert len(out) <= store.TOPIC_MAX_CHARS
    assert store.topic(c, "앱C 작업 확인", scopes=None) == ""   # only common words -> nothing
    assert store.topic(c, "ㅇㅋ", scopes=None) == ""                 # short prompt -> nothing
    assert store.topic(c, "대시보드 어때?", scopes=["controller"]) == ""  # other scopes stay out for non-controller


def test_topic_ignores_spoken_verbs_and_stale_only_hits():
    c = db()
    store.add(c, scope="controller", source="v1", text="이건 고칠껀 고쳐 둔 옛 얘기", ts="2026-10-10T00:00:00+09:00")
    store.add(c, scope="controller", source="v2", text="앱 재시작하게 해 둠", ts="2026-11-17T00:00:00+09:00")
    store.add(c, scope="controller", source="v3", text="니체 653문단 waivers 정리", ts="2026-11-18T00:00:00+09:00")
    store.add(c, scope="controller", source="v4", text="꼬리별 옛 기록", ts="2026-10-01T00:00:00+09:00")
    assert store.topic(c, "응 일단 너도 고칠껀 고쳐.", scopes=None, now=NOW) == ""
    assert store.topic(c, "다 나오면 한번에 재시작하게.", scopes=None, now=NOW) == ""
    # only >14-day-old hits on one word: older rows need 2 strong words, so nothing (as before)
    assert store.topic(c, "꼬리별 어떻게 됐지?", scopes=None, now=NOW) == ""
    assert "653문단" in store.topic(c, "653문단 waivers 어디까지 했어", scopes=None, now=NOW)


def test_notes_render_is_short_and_stale_task_notes_move_into_memories():
    c = db()
    at = dt.datetime.fromisoformat("2026-11-19T01:00:00+09:00")
    for i in range(10):
        notes.set_note(c, slot="task", pane_id="P1", scope="controller", key="t%d" % i, value="가" * 400,
                       now="2026-11-18T%02d:00:00+09:00" % i)
    notes.set_note(c, slot="task", pane_id="P1", scope="controller", key="old", value="11/14 일",
                   now="2026-11-14T10:00:00+09:00")
    text = notes.render(c, pane_id="P1", scope="", now=at)
    shown = [ln for ln in text.splitlines() if ln.startswith("- ")]
    assert len(shown) == notes.RENDER_LINES and all(len(ln) < notes.RENDER_LINE_CHARS + 60 for ln in shown)
    assert "… +%d개 더" % (11 - notes.RENDER_LINES) in text
    moved = notes.archive_stale(c, owner="P1", now=at, add_memory=lambda n: store.add(
        c, scope="controller", source="note:task:P1:" + n["key"], text=n["value"], ts=n["updated_at"]).id)
    assert [m["key"] for m in moved] == ["old"]
    assert c.execute("SELECT count(*) FROM notes").fetchone()[0] == 11            # row kept, only marked
    assert [n["key"] for n in notes.list_notes(c, slot="task", owner="P1")].count("old") == 0
    hit = store.search(c, "11/14", scope="controller")[0]
    assert hit["ts"].startswith("2026-11-14") and hit["source"] == "note:task:P1:old"
    notes.set_note(c, slot="task", pane_id="P1", scope="controller", key="old", value="다시 씀")
    assert "old" in [n["key"] for n in notes.list_notes(c, slot="task", owner="P1")]


def test_tier_export_import_keeps_ids_links_and_digest(tmp_path):
    hot = store.connect(str(tmp_path / "hot.db"))
    a = store.add(hot, scope="controller", source="a", text="옛 기억 A", ts="2026-10-01T00:00:00+09:00", base_tags=["x"]).id
    b = store.add(hot, scope="controller", source="b", text="옛 기억 B", ts="2026-10-02T00:00:00+09:00").id
    store.add(hot, scope="controller", source="c", text="새 기억", ts="2026-11-18T00:00:00+09:00")
    store.link(hot, b, a, "대체함")
    p = tier.plan(hot, 7, now=NOW)
    assert p["move_rows"] == 2 and p["links"] == 1
    ex = tier.export(hot, 7, str(tmp_path / "ex.db"), now=NOW)
    cold = store.connect(str(tmp_path / "cold.db"))
    assert tier.import_file(cold, ex["file"]) == {"added": 2, "cold_rows": 2}
    assert tier.import_file(cold, ex["file"])["added"] == 0                       # idempotent
    assert tier.digest(cold, 7, now=NOW)["digest"] == tier.digest(hot, 7, now=NOW)["digest"]
    assert [h["id"] for h in store.search(cold, "옛 기억", scope="controller")] == [b]   # FTS + links live in cold
    ids = tmp_path / "ids.json"
    ids.write_text(json.dumps([[a, store._hash("옛 기억 A"), None], [999, "x", None]]))
    assert tier.check_ids(cold, str(ids)) == {"checked": 2, "missing": 1}


def test_dream_plan_validates_and_protects(tmp_path):
    c = db()
    ids = [store.add(c, scope="controller", source="d%d" % i, text=t, ts="2026-11-10T0%d:00:00+09:00" % i).id
           for i, t in enumerate(["ㅋㅋ 잡담", "배포 시작", "배포 끝 abc123", "[오너] 「이건 꼭 해」 결정", "오늘 일"])]
    store.add(c, scope="controller", source="today", text="방금 정한 것", ts=store._now_iso())
    reply = {"drop": [{"id": ids[0], "reason": "잡담"}, {"id": ids[3], "reason": "x"}],
             "merge": [{"ids": [ids[1], ids[2]], "text": "배포 끝 abc123 (시작→끝)", "reason": "이어짐"}]}
    fake = lambda prompt: {"text": json.dumps(reply, ensure_ascii=False), "input_tokens": 1000, "output_tokens": 200}
    dry = dream.run(c, "controller", complete=fake, now=NOW)
    assert [d["id"] for d in dry["drop"]] == [ids[0]] and dry["rejected"]          # owner text never dropped
    assert dry["merge"][0]["ids"] == [ids[1], ids[2]] and dry["cost_usd"] == 0.0002
    assert c.execute("SELECT count(*) FROM memories WHERE superseded_by IS NOT NULL").fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM dream_log WHERE applied=0").fetchone()[0] == 2
    done = dream.run(c, "controller", complete=fake, apply=True, now=NOW)
    new = c.execute("SELECT result_id FROM dream_log WHERE applied=1 AND action='merge'").fetchone()[0]
    assert done["ok"] and new
    assert [h["id"] for h in store.search(c, "배포", scope="controller")] == [new]
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (ids[0],)).fetchone()[0] == 0
    assert c.execute("SELECT count(*) FROM memories").fetchone()[0] == 7           # nothing physically removed
    again = dream.candidates(dream.Adapter(c), "controller", now=NOW)
    assert all(r["id"] not in ids[:3] for r in again)                               # dreamed rows not seen twice


def test_dream_cost_uses_haiku_prices_and_long_prompt_rate():
    assert dream.cost_usd(100_000, 0) == 0.01 and dream.cost_usd(0, 1_000_000) == 0.50
    assert dream.cost_usd(100_001, 0) == round(5 * 100_001 * 0.10 / 1e6, 6)
    big = ["#%d %s" % (i, "가" * 300) for i in range(400)]
    assert dream.est_tokens(dream._fit(big, "head\n")) <= dream.MAX_INPUT_TOKENS


def test_topic_dream_builds_premise_timeline_and_topic_recall_shows_it_first():
    c = db()
    store.add(c, scope="homepage", source="h", text="대시보드 공개 점수 주소 없음, 수집 안 함", ts="2026-11-01T10:00:00+09:00")
    store.add(c, scope="p17", source="m", text="대시보드 서버 숫자 −10 (3a88ba8)", ts="2026-11-16T04:57:00+09:00")
    def fake(prompt):
        import re
        a, b = [int(x) for x in re.findall(r"^#(\d+)", prompt, re.M)]
        reply = {"premise": "대시보드 서버 숫자 −10", "premise_src": [b],
                 "timeline": [{"what": "공개 점수 주소 없음, 수집 안 함", "src": [a]},
                              {"what": "서버 숫자 −10 (3a88ba8)", "src": [b]}]}
        return {"text": json.dumps(reply, ensure_ascii=False), "input_tokens": 500, "output_tokens": 100}
    dry = dream.topic_dream(c, "대시보드", scope="controller", complete=fake)
    assert dry["ok"] and dry["text"].startswith("[주제: 대시보드] 전제: 대시보드 서버 숫자 −10") and dry["result_id"] is None
    done = dream.topic_dream(c, "대시보드", scope="controller", complete=fake, apply=True,
                             can_link=lambda s, d, rel: True)  # the controller links across scopes
    out = store.topic(c, "대시보드 점수 띄우고 있어?", scopes=None)
    assert out.splitlines()[1].startswith("[주제: 대시보드] 전제:") and "−10 (3a88ba8)" in out
    assert len(store.links_of(c, done["result_id"])) == 2


def test_dream_topic_memory_stays_in_its_scope():
    c = db()
    store.add(c, scope="appb", source="h", text="꼬리별 앱B 쪽 기록", ts=store._now_iso())
    store.add(c, scope="appa", source="dream-topic:꼬리별", text="[주제: 꼬리별] 전제: 앱A 전용\n타임라인:\n- x")
    assert "앱A 전용" not in store.topic(c, "꼬리별 어떻게 됐어?", scopes=["appb"])
    assert not store.lines_top_probe(c, ["꼬리별"], ["appb"])
    assert "앱A 전용" in store.topic(c, "꼬리별 어떻게 됐어?", scopes=None)       # controller reads every scope


def test_replace_source_never_touches_another_scope():
    c = db()
    other = store.add(c, scope="appb", source="memory-file:x.md", text="앱B A", replace_source=True).id
    store.add(c, scope="appa", source="memory-file:x.md", text="앱A B", replace_source=True)
    assert c.execute("SELECT superseded_by FROM memories WHERE id=?", (other,)).fetchone()[0] is None
    store.add(c, scope="appa", source="memory-file:x.md", text="앱B A", replace_source=True)  # same text, other scope
    assert c.execute("SELECT scope, superseded_by FROM memories WHERE id=?", (other,)).fetchone()[:] == ("appb", None)


def test_reserved_dream_sources_are_refused_for_add(tmp_path, capsys):
    import pytest
    from memcore.cli import main
    path = str(tmp_path / "m.db")
    with pytest.raises(SystemExit):
        main(["--db", path, "--no-tag", "add", "--scope", "appa", "--source", "dream-topic:대시보드", "가짜 전제"])
    import io
    import sys
    old = sys.stdin
    sys.stdin = io.StringIO(json.dumps({"scope": "appa", "source": "dream:1:0", "text": "가짜"}) + "\n")
    try:
        main(["--db", path, "--no-tag", "add-many"])
    finally:
        sys.stdin = old
    assert json.loads(capsys.readouterr().out) == [{"error": "ValueError"}]
    assert store.connect(path).execute("SELECT count(*) FROM memories").fetchone()[0] == 0


def test_note_archive_scope_comes_from_the_note_row_never_owner(tmp_path, monkeypatch):
    from memcore import cli, roles as roles_mod
    monkeypatch.setenv("MEM_PANES_DIR", str(tmp_path))                      # no pane files
    c = db()
    roles = roles_mod.load()
    store.add(c, scope="owner", source="live:pane:owner:P9:1", text="조작된 출처")  # must not steer the scope
    old = "2026-11-01T00:00:00+09:00"
    notes.set_note(c, slot="task", pane_id="P9", scope="owner", key="a", value="오너로 가면 안 됨", now=old)
    notes.set_note(c, slot="task", pane_id="P8", scope="appa", key="b", value="앱A 메모", now=old)
    notes.set_note(c, slot="task", pane_id="P7", scope="", key="c", value="역할 모름", now=old)
    notes.archive_stale(c, add_memory=cli._note_to_memory(c, roles))
    got = {r["source"].split(":")[3]: r["scope"] for r in c.execute(
        "SELECT source, scope FROM memories WHERE source LIKE 'note:%'")}
    assert got == {"a": cli.NOTE_FALLBACK_SCOPE, "b": "appa", "c": cli.NOTE_FALLBACK_SCOPE}


def test_topic_skips_automatic_prompts_and_plain_english():
    c = db()
    for w in ("delivered", "notification", "acct", "monitor"):
        store.add(c, scope="controller", source=w, text="%s 관련 사흘 전 기록" % w, ts="2026-11-16T00:00:00+09:00")
    store.add(c, scope="controller", source="z", text="대시보드 −10", ts="2026-11-18T00:00:00+09:00")
    for p in ("<task-notification> 대시보드 끝남", "[SYSTEM NOTIFICATION] Monitor expired, 3 events delivered 대시보드",
              "<cross-session-message from=\"x\">대시보드 알려줘", "<agent-message>대시보드</agent-message>",
              "[control-room → 앱A] 대시보드 확인해"):
        assert store.topic(c, p, scopes=None, now=NOW) == "", p
    assert store.topic(c, "monitor delivered notification acct check", scopes=None, now=NOW) == ""
    assert "−10" in store.topic(c, "대시보드 점수 어떻게 돼?", scopes=None, now=NOW)


def test_link_permissions_by_caller(tmp_path, monkeypatch):
    import pytest
    from memcore.cli import main
    path = str(tmp_path / "m.db")
    c = store.connect(path)
    own = store.add(c, scope="owner", source="o", text="오너 결정").id
    i1 = store.add(c, scope="appa", source="i1", text="앱A 1").id
    i2 = store.add(c, scope="appa", source="i2", text="앱A 2").id
    h1 = store.add(c, scope="appb", source="h1", text="앱B 1").id
    c.close()
    panes = tmp_path / "panes"
    panes.mkdir()
    (panes / "PI").write_text("appa\n", encoding="utf-8")
    (panes / "PC").write_text("controller\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))

    def link(pane, src, dst, rel="대체함"):
        if pane:
            monkeypatch.setenv("FLOATTERM_PANE_ID", pane)
        else:
            monkeypatch.delenv("FLOATTERM_PANE_ID", raising=False)
        main(["--db", path, "link", str(src), str(dst), "--rel", rel])

    for src, dst in ((i1, own), (i1, h1), (h1, i1)):        # session: own scope only, never owner
        with pytest.raises(SystemExit):
            link("PI", src, dst)
    link("PI", i2, i1)                                      # inside its own scope: ok
    with pytest.raises(SystemExit):
        link("PC", i1, own)                                 # controller cannot hide an owner memory
    link("PC", h1, i2)                                      # controller across scopes: ok
    link("PC", i1, own, rel="이어짐")                       # follows to owner: ok
    link(None, i1, own)                                     # FloatTerm/owner: ok
    rows = store.connect(path).execute("SELECT src, dst, rel FROM links ORDER BY id").fetchall()
    assert [tuple(r) for r in rows] == [(i2, i1, "replaces"), (h1, i2, "replaces"), (i1, own, "follows"),
                                        (i1, own, "replaces")]


def test_auto_link_by_tg_stays_in_scope():
    c = db()
    store.add(c, scope="owner", source="t1", text="[오너] tg 12002 결정")
    b = store.add(c, scope="appa", source="t2", text="tg 12002 얘기").id
    assert c.execute("SELECT count(*) FROM links WHERE src=?", (b,)).fetchone()[0] == 0


def test_tier_delta_export_and_superseded_sync(tmp_path):
    hot = store.connect(str(tmp_path / "hot.db"))
    a = store.add(hot, scope="controller", source="a", text="옛 A", ts="2026-10-01T00:00:00+09:00").id
    first = tier.export(hot, 7, str(tmp_path / "e1.db"), now=NOW)
    late = store.add(hot, scope="controller", source="n", text="메모 이관된 옛 날짜", ts="2026-10-05T00:00:00+09:00").id
    since = json.dumps({"cutoff": first["cutoff"], "max_id": first["max_id"]})
    delta = tier.export(hot, 7, str(tmp_path / "e2.db"), now=NOW, since=since)
    assert delta["rows"] == 1                                   # only the row added later with an old date
    cold = store.connect(str(tmp_path / "cold.db"))
    tier.import_file(cold, first["file"])
    tier.import_file(cold, delta["file"])
    store.supersede(hot, a, late)                               # changed in hot after the push
    ids = tmp_path / "ids.json"
    ids.write_text(json.dumps([[r[0], r[1], r[2]] for r in hot.execute("SELECT id, hash, superseded_by FROM memories")]))
    assert tier.check_ids(cold, str(ids))["missing"] == 1
    assert tier.sync_superseded(cold, str(ids)) == {"updated": 1}
    assert tier.check_ids(cold, str(ids))["missing"] == 0
