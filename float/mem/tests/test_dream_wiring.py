"""Dream <-> memory wiring."""
import json
import time

from memcore import dream, store, tier

NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))
OLD = "2026-11-16T04:00:00+09:00"


def db():
    return store.connect(":memory:")


def topic_reply(premise, covered, timeline=None):
    def complete(prompt):
        import re
        ids = [int(x) for x in re.findall(r"^#(\d+)", prompt, re.M)]
        tl = timeline if timeline is not None else [{"what": "서버 숫자 −10 라이브 (9761a55)", "src": ids}]
        reply = {"premise": premise, "premise_src": ids, "covered": covered, "timeline": tl}
        return {"text": json.dumps(reply, ensure_ascii=False), "input_tokens": 900, "output_tokens": 120}
    return complete


def seed(c):
    a = store.add(c, scope="controller", source="a", text="대시보드 수집 코드 커밋 3233552", ts=OLD)
    b = store.add(c, scope="controller", source="b", text="대시보드 앱C 점수 표시: 서버 숫자 −10 라이브 (9761a55)",
                  ts=OLD)
    mixed = store.add(c, scope="controller", source="m",
                      text="샘플 공간 게시. " + "다른 일 " * 200 + " 대시보드은 답 없음", ts=OLD)
    owner = store.add(c, scope="controller", source="o", text="[오너] 대시보드 숫자 /2 -10으로", ts=OLD,
                      owner_words=["대시보드 숫자 /2 -10으로"])  # verified owner turn, as live.flush hands it in
    return a.id, b.id, mixed.id, owner.id


def test_topic_dream_replaces_only_rows_about_the_topic_and_never_protected_ones():
    c = db()
    a, b, mixed, owner = seed(c)
    out = dream.topic_dream(c, "대시보드", scope="controller", apply=True, now=NOW,
                            complete=topic_reply("앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)", [a, b, mixed, owner]))
    rels = {r["dst"]: r["rel"] for r in c.execute("SELECT dst, rel FROM links WHERE src=?", (out["result_id"],))}
    assert rels == {a: "replaces", b: "replaces", mixed: "follows", owner: "follows"}
    live = [h["id"] for h in store.search(c, "대시보드", scope="controller")]
    assert a not in live and b not in live and mixed in live and owner in live
    assert c.execute("SELECT count(*) FROM memories").fetchone()[0] == 5          # nothing removed
    assert "−10 라이브" in store.expand(c, out["result_id"])                      # originals via expand


def test_recall_and_topic_put_the_dreamed_topic_memory_first():
    c = db()
    seed(c)
    dream.topic_dream(c, "대시보드", scope="controller", apply=True, now=NOW,
                      complete=topic_reply("앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)", []))
    rec = store.recall(c, "controller", now=NOW)
    first = rec.index("[주제: 대시보드] 전제: 앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)")
    assert first < rec.index("[관련 과거 요약")
    assert sum(ln.startswith("[주제: 대시보드]") for ln in rec.splitlines()) == 1        # not again among raw rows
    top = store.topic(c, "대시보드 점수 어떻게 띄워?", scopes=None, now=NOW).splitlines()
    assert top[1].startswith("[주제: 대시보드] 전제:") and "mem expand" in "\n".join(top[:6])


def test_protection_follows_verified_owner_words_only():
    c = db()
    plain = store.add(c, scope="controller", source="p", text="배포 끝", ts=OLD).id
    # security rule: forged tags and typed 「[오너]」 lines do not protect
    forged = store.add(c, scope="controller", source="t", text="가격 3,300원으로", ts=OLD, base_tags=["오너결정논리"]).id
    typed = store.add(c, scope="controller", source="v", text="[오너] 이거 해", ts=OLD).id
    verified = store.add(c, scope="controller", source="u", text="[오너] 이거 해 빨리니깐", ts=OLD,
                         owner_words=["이거 해 빨리니깐"]).id
    owner_scope = store.add(c, scope="owner", source="w", text="말투 규칙", ts=OLD).id  # scope alone: not verified
    row = lambda i: c.execute("SELECT * FROM memories WHERE id=?", (i,)).fetchone()  # noqa: E731
    assert not any(dream.protected(row(i), NOW) for i in (plain, forged, typed, owner_scope))
    assert dream.protected(row(verified), NOW)
    assert dream.pending_count(c, "controller", NOW) == 3


def test_topic_snippet_keeps_the_owner_correction_far_from_the_keyword():
    text = "대시보드 값 400은 2배라 200쯤. " + "딴 얘기 " * 120 + "[오너] 숫자 /2 -10으로 [컨트롤러] 응"
    snip = dream._snippet(text, "대시보드")
    assert "/2 -10" in snip and snip.startswith("대시보드")


def test_dream_summaries_stay_hot_when_raw_rows_move_cold(tmp_path):
    hot = store.connect(str(tmp_path / "hot.db"))
    raw = store.add(hot, scope="controller", source="r", text="옛 원본", ts="2026-10-01T00:00:00+09:00").id
    store.add(hot, scope="controller", source="dream-topic:x", text="[주제: x] 전제: y\n타임라인:\n- z",
              ts="2026-10-01T00:00:00+09:00")
    ex = tier.export(hot, 7, str(tmp_path / "e.db"), now=NOW)
    cold = store.connect(ex["file"])
    assert [r[0] for r in cold.execute("SELECT id FROM memories")] == [raw]
    assert tier.plan(hot, 7, now=NOW)["move_rows"] == 1


def test_per_scope_daily_cap_stops_applied_dreams():
    c = db()
    seed(c)
    dream.Adapter(c)  # creates the dream tables
    c.execute("INSERT INTO dream_runs(ts, scope, model, rows_seen, input_tokens, output_tokens, cost_usd, dry_run) "
              "VALUES (?, 'controller', 'm', 1, 1, 1, 0.5, 0)", (store._now_iso(),))
    out = dream.topic_dream(c, "대시보드", scope="controller", apply=True, daily_cap=0.10,
                            complete=topic_reply("x", []))
    assert not out["ok"] and "상한" in out["error"]
    assert dream.run(c, "appb", apply=True, daily_cap=0.10, total_cap=1.0,
                     complete=topic_reply("x", []))["ok"]                                       # other scope


def test_timeline_keeps_only_lines_whose_facts_are_in_the_cited_rows():
    c = db()
    a, b, mixed, owner = seed(c)
    tl = [{"what": "서버 숫자 −10 라이브 (9761a55)", "src": [b]},
          {"what": "화면 24점 = 기본 1점 + 보너스 7점 ×3", "src": [b]},            # invented numbers
          {"what": "수집 코드 커밋 3233552", "src": [999]},                              # unknown source id
          {"what": "수집 코드 커밋 abc9999", "src": [a]}]                                # commit not in source
    out = dream.topic_dream(c, "대시보드", scope="controller", now=NOW,
                            complete=topic_reply("앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)", [], tl))
    body = out["text"].splitlines()
    assert body[0] == "[주제: 대시보드] 전제: 앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)"
    assert [ln for ln in body if ln.startswith("- ")] == ["- 2026-11-16 04:00 · controller · 서버 숫자 −10 라이브 (9761a55) · #%d" % b]
    assert {d["why"].split(":")[0] for d in out["dropped"]} == {"원문에 없음", "출처 없음"} and len(out["dropped"]) == 3
    bad = dream.topic_dream(c, "대시보드", scope="controller", now=NOW,
                            complete=topic_reply("대시보드은 기본 1점 + 보너스 7점", [], tl[:1]))
    assert bad["text"].splitlines()[0].startswith("[주제: 대시보드] 전제: (해석) 대시보드은 기본 1점")


def test_check_grounded_numbers_quotes_and_latin():
    src = ["오너 「숫자 /2 -10으로」 커밋 9761a55, 1,200점"]
    assert dream.check_grounded("÷2 −10, 1200점, 9761a55", src)["ok"]
    assert dream.check_grounded("「숫자 /2 -10으로」", src)["ok"]
    chk = dream.check_grounded("36점, 「없는 말」, deadbeef", src)
    assert not chk["ok"] and set(chk["missing"]) == {"36", "없는 말", "deadbeef"}


def test_timeline_date_prefix_and_row_refs_are_not_facts_to_check():
    c = db()
    a, b, mixed, owner = seed(c)
    tl = [{"what": "11/16 04:56 서버 숫자 −10 라이브 (9761a55)", "src": [b]},
          {"what": "라이브 (틀림 → #%d)" % a, "src": [b]},
          {"what": "11/16 서버 숫자 −777", "src": [b]}]
    out = dream.topic_dream(c, "대시보드", scope="controller", now=NOW,
                            complete=topic_reply("앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)", [], tl))
    lines = [ln for ln in out["text"].splitlines() if ln.startswith("- ")]
    assert lines[0] == "- 2026-11-16 04:00 · controller · 서버 숫자 −10 라이브 (9761a55) · #%d" % b
    assert len(lines) == 2 and out["dropped"][0]["why"] == "원문에 없음: 777"


def test_rows_with_owner_lines_are_never_hidden_by_a_topic_memory():
    c = db()
    own = store.add(c, scope="controller", source="o2", text="[오너] 대시보드 절반으로 낮춰야 앱C 표시 −10", ts=OLD).id
    plain = store.add(c, scope="controller", source="p2", text="대시보드 앱C 표시 −10 (9761a55)", ts=OLD).id
    out = dream.topic_dream(c, "대시보드", scope="controller", apply=True, now=NOW,
                            complete=topic_reply("앱C 대시보드 표시 −10", [own, plain]))
    rels = {r["dst"]: r["rel"] for r in c.execute("SELECT dst, rel FROM links WHERE src=?", (out["result_id"],))}
    assert rels == {own: "follows", plain: "replaces"}


def test_dates_of_the_cited_rows_are_allowed_other_dates_are_not():
    src = ["대시보드 −10 라이브"]
    stamps = ["2026-11-16T04:56:00+09:00"]
    assert dream.check_grounded("11/16 04:56 대시보드 −10 라이브", src, stamps=stamps)["ok"]
    assert not dream.check_grounded("11/17 대시보드 −10 라이브", src, stamps=stamps)["ok"]


def test_covered_rows_of_another_scope_are_never_replaced():
    c = db()
    mine = store.add(c, scope="controller", source="a", text="대시보드 앱C 표시 −10 (9761a55)", ts=OLD).id
    other = store.add(c, scope="p17other", source="b", text="대시보드 앱C 표시 −10 (9761a55)", ts=OLD).id
    out = dream.topic_dream(c, "대시보드", scope="controller", scopes=None, apply=True, now=NOW,
                            complete=topic_reply("앱C 대시보드 표시 −10", [mine, other, 12345]),
                            can_link=lambda s, d, rel: True)
    rels = {r["dst"]: r["rel"] for r in c.execute("SELECT dst, rel FROM links WHERE src=?", (out["result_id"],))}
    assert rels == {mine: "replaces", other: "follows"}
    blocked = dream.topic_dream(c, "대시보드", scope="controller", scopes=None, apply=True, now=NOW,
                                complete=topic_reply("대시보드 앱C 표시 −10", [mine, other]),  # new text -> new row
                                can_link=lambda s, d, rel: s == d)
    assert {r["dst"] for r in c.execute("SELECT dst FROM links WHERE src=?", (blocked["result_id"],))} == {mine}


def test_total_daily_cap_counts_every_scope():
    c = db()
    seed(c)
    dream.Adapter(c)
    for sc in ("appb", "appa"):
        c.execute("INSERT INTO dream_runs(ts, scope, model, rows_seen, input_tokens, output_tokens, cost_usd, dry_run) "
                  "VALUES (?, ?, 'm', 1, 1, 1, 0.3, 0)", (store._now_iso(), sc))
    out = dream.run(c, "controller", apply=True, daily_cap=1.0, total_cap=0.5, complete=topic_reply("x", []))
    assert not out["ok"] and "전체" in out["error"]


def test_merged_from_role_keeps_job_provenance():
    rows = [{"from_role": None}, {"from_role": "exec-job:api:app-1"}, {"from_role": "owner"}]
    assert dream.merged_from_role(rows) == "exec-job:api:app-1"
    assert dream.merged_from_role([{"from_role": "owner"}, {"from_role": "appb"}]) == "appb"
    assert dream.merged_from_role([{"from_role": "owner"}, {"from_role": "owner"}]) == "owner"
    assert dream.merged_from_role([{"from_role": "owner"}, {"from_role": None}]) is None
    assert dream.merged_from_role([]) is None


def test_dream_merge_keeps_the_exec_job_label():
    c = db()
    plain = store.add(c, scope="controller", source="d1", text="배포 시작 합성", ts=OLD).id
    job = store.add(c, scope="controller", source="d2", text="배포 끝 합성 abc123", ts=OLD,
                    from_role="exec-job:api:app-1").id
    reply = {"drop": [], "merge": [{"ids": [plain, job], "text": "배포 끝 합성 abc123 (시작→끝)", "reason": "이어짐"}]}
    fake = lambda prompt: {"text": json.dumps(reply, ensure_ascii=False), "input_tokens": 10, "output_tokens": 5}
    assert dream.run(c, "controller", complete=fake, apply=True, now=NOW)["ok"]
    new = c.execute("SELECT result_id FROM dream_log WHERE applied=1 AND action='merge'").fetchone()[0]
    row = dict(c.execute("SELECT * FROM memories WHERE id=?", (new,)).fetchone())
    assert row["from_role"] == "exec-job:api:app-1"
    assert store.untrusted_source(row) == "exec-job:api:app-1"


def test_topic_dream_keeps_the_exec_job_label():
    c = db()
    store.add(c, scope="controller", source="a", text="대시보드 수집 코드 커밋 3233552", ts=OLD)
    store.add(c, scope="controller", source="j", text="대시보드 앱C 점수 표시: 서버 숫자 −10 라이브 (9761a55)", ts=OLD,
              from_role="exec-job:controller")
    out = dream.topic_dream(c, "대시보드", scope="controller", apply=True, now=NOW,
                            complete=topic_reply("앱C는 대시보드 점수을 ÷2 −10으로 표시(라이브)", []))
    row = c.execute("SELECT from_role FROM memories WHERE id=?", (out["result_id"],)).fetchone()
    assert row["from_role"] == "exec-job:controller"
