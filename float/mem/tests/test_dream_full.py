"""Full dream snapshots, safe supersession, and resumable Haiku packets."""
import json
import os
import re

import pytest

from memcore import config, dream, dream_session, stale, store
from memcore.cli import main

OLD = "2026-05-01T10:00:00+09:00"
NEW = "2026-06-01T10:00:00+09:00"
NOW = dream.ts_epoch("2026-07-01T10:00:00+09:00")
OLD_TEXT = "X 배포 = Vercel"
NEW_TEXT = "X 배포 Cloudflare로 옮김"


@pytest.fixture
def full():
    from memcore import dream_full
    return dream_full


@pytest.fixture
def conn():
    db = store.connect(":memory:")
    yield db
    db.close()


def seed(conn, *, old_text=OLD_TEXT, owner_words=None, old_ts=OLD, new_ts=NEW):
    old = store.add(conn, scope="appa", source="live:old", text=old_text, ts=old_ts,
                    base_tags=["프로젝트X"], owner_words=owner_words).id
    new = store.add(conn, scope="appa", source="live:new", text=NEW_TEXT, ts=new_ts, base_tags=["프로젝트X"]).id
    store.add(conn, scope="appa", source="live:filler", text="서류 검토 완료", ts=NEW, base_tags=["프로젝트X"])
    store.add(conn, scope="appa", source="live:unrelated", text="독립 메모", ts=NEW, base_tags=["문서"])
    return old, new


def packet(full, conn, **options):
    full.plan(conn, "appa", now=NOW)
    return full.prepare(conn, "appa", now=NOW, **options)


def reply(pk, pairs, keep=()):
    return {"packet": pk["packet"], "nonce": pk["nonce"], "supersede": [
        {"old": a, "new": b, "reason": reason} for a, b, reason in pairs], "keep": list(keep)}


def memory(conn, mid):
    return conn.execute("SELECT * FROM memories WHERE id=?", (mid,)).fetchone()


def linked(conn, old, new):
    return conn.execute("SELECT 1 FROM links WHERE src=? AND dst=? AND rel='follows'", (new, old)).fetchone()


def seed_topics(conn, sizes):
    pairs = []
    for n, size in enumerate(sizes):
        topic = f"서비스{n}"
        reason = f"{topic} 호스트{n}"
        old = store.add(conn, scope="appa", source=f"live:{n}:old", ts=OLD, base_tags=[topic],
                        text=f"{reason} Vercel").id
        new = store.add(conn, scope="appa", source=f"live:{n}:new", ts=NEW, base_tags=[topic],
                        text=f"{reason} Cloudflare").id
        for i in range(size - 2):
            store.add(conn, scope="appa", source=f"live:{n}:{i}", ts=NEW, base_tags=[topic],
                      text=f"고유항목{n}-{i} 검토")
        pairs.append((old, new, reason))
    return pairs


def packet_chunks(conn, pk):
    return conn.execute("SELECT * FROM dream_full_chunks WHERE packet_id=? ORDER BY seq", (pk["packet"],)).fetchall()


def test_packs_five_topics_and_applies_them_as_one_packet(full, conn):
    pairs = seed_topics(conn, [2] * 5)
    plan = full.plan(conn, "appa", now=NOW, cap_packets=1)
    assert plan["chunks"] == 5
    pk = full.prepare(conn, "appa", now=NOW)
    assert pk["rows"] == 10 and len(set(pk["ids"])) == 10
    assert [line for line in pk["text"].splitlines() if line.startswith("## 주제 ")] == [
        f"## 주제 {i + 1}: 서비스{i}" for i in range(5)]
    assert pk["text"].count("### ANCHOR (최신 기억)") == pk["text"].count("### OLD 창") == 5
    status = full.status(conn, "appa")
    assert (status["prepared"], status["packets_prepared"], status["pending"]) == (5, 1, 0)
    data = reply(pk, pairs[:3], keep=[old for old, _, _ in pairs[3:]])
    out = full.apply(conn, "appa", data, now=NOW)
    assert out["accepted"] == [{"old": old, "new": new, "hidden": True} for old, new, _ in pairs[:3]]
    assert not out["rejected"] and out["kept"] == 2
    assert [memory(conn, old)["superseded_by"] for old, _, _ in pairs] == [p[1] for p in pairs[:3]] + [None, None]
    assert full.apply(conn, "appa", data, now=NOW)["already_applied"]
    status = full.status(conn, "appa")
    assert (status["status"], status["applied"], status["packets_prepared"]) == ("done", 5, 1)
    assert full.verify(conn, "appa", plan["run"]) == {"rows_before": 10, "rows_now": 10, "pairs": 3, "ok": True}


def test_rejects_a_newer_replacement_from_another_topic(full, conn):
    (old, _, reason), (_, new, _) = seed_topics(conn, [2, 2])
    pk = packet(full, conn)
    out = full.apply(conn, "appa", reply(pk, [(old, new, reason)]), now=NOW)
    assert out["accepted"] == []
    assert [r["code"] for r in out["rejected"]] == ["cross_topic"]
    assert memory(conn, old)["superseded_by"] is None
    assert not conn.execute("SELECT 1 FROM stale_checks").fetchone()
    assert not conn.execute("SELECT 1 FROM links").fetchone()


def test_packet_row_limit_keeps_whole_chunks_in_sequence(full, conn):
    seed_topics(conn, [25, 25, 50, 2])
    assert full.plan(conn, "appa", now=NOW)["chunks"] == 4
    for expected_rows, seqs in [(100, [1, 2, 3]), (2, [4])]:
        pk = full.prepare(conn, "appa", now=NOW)
        assert pk["rows"] == len(set(pk["ids"])) == expected_rows
        chunks = packet_chunks(conn, pk)
        assert [chunk["seq"] for chunk in chunks] == seqs
        assert set(pk["ids"]) == {mid for chunk in chunks for mid in json.loads(chunk["ids"])}
    assert full.prepare(conn, "appa", now=NOW)["code"] == "no_pending_chunk"


def test_reissues_all_chunks_of_an_expired_packet_with_a_fresh_nonce(full, conn):
    pairs = seed_topics(conn, [2, 2, 2])
    full.plan(conn, "appa", now=NOW, cap_packets=2)
    first = full.prepare(conn, "appa", now=NOW)
    assert [chunk["seq"] for chunk in packet_chunks(conn, first)] == [1, 2, 3]
    expires = NOW + 6 * 3600
    assert full.prepare(conn, "appa", now=expires)["code"] == "no_pending_chunk"
    second = full.prepare(conn, "appa", now=expires + 1)
    assert second["packet"] != first["packet"] and second["nonce"] != first["nonce"]
    assert second["run"] == first["run"] and second["ids"] == first["ids"]
    assert [chunk["seq"] for chunk in packet_chunks(conn, second)] == [1, 2, 3]
    assert full.status(conn, "appa")["packets_prepared"] == 2
    assert full.apply(conn, "appa", reply(first, pairs), now=expires + 1)["error"] == "stale_packet"
    assert len(full.apply(conn, "appa", reply(second, pairs), now=expires + 1)["accepted"]) == 3


def test_packing_stops_at_the_character_limit(full, conn):
    seed_topics(conn, [2, 2, 2])
    full.plan(conn, "appa", now=NOW)
    first = full.prepare(conn, "appa", now=NOW, max_chars=1150)
    assert first["rows"] == 2 and first["chars"] <= 1150
    second = full.prepare(conn, "appa", now=NOW)
    assert second["seq"] == 2 and second["rows"] == 4


def test_shared_anchor_renders_once_and_can_be_used_in_both_sections(full, conn):
    def add(n, text, ts=NEW):
        return store.add(conn, scope="appa", source=f"live:{n}", ts=ts, base_tags=["항해"],
                         text=text).id

    early = add(0, "프로젝트 나침반 이전값", OLD)
    for i in range(1, 80):
        add(i, f"고유항목{i} 검토")
    late_text = "프로젝트 나침반 중간값" + " 별도 조건" * 50 + " 원문 끝"
    assert dream_session.ROW_CHARS < len(late_text) <= stale.HIDE_MAX_CHARS
    late = add(80, late_text)
    for i in range(81, 89):
        add(i, f"고유항목{i} 검토")
    new = add(89, "프로젝트 나침반 최신값")
    pk = packet(full, conn)
    # The first section has 90 rows and the second references 15 of them.
    assert pk["rows"] == len(set(pk["ids"])) == 90
    assert len(packet_chunks(conn, pk)) == 2
    for mid in (late, new):
        assert pk["text"].count(f"<<<MEM #{mid} ") == 1
        assert f"#{mid}" in pk["text"].split("## 주제 2: 항해")[1]
    assert "원문 끝 MEM>>>" in pk["text"]
    pairs = [(early, new, "프로젝트 나침반"), (late, new, "프로젝트 나침반")]
    out = full.apply(conn, "appa", reply(pk, pairs), now=NOW)
    assert out["accepted"] == [{"old": old, "new": new, "hidden": True} for old in (early, late)]


def test_packed_apply_rolls_back_earlier_topics_and_fails_all_chunks(full, conn):
    pairs = seed_topics(conn, [2, 2])
    pk = packet(full, conn)
    conn.execute("CREATE TEMP TRIGGER fail_second_link BEFORE INSERT ON links "
                 f"WHEN NEW.dst={pairs[1][0]} BEGIN SELECT RAISE(ABORT, 'test write failure'); END")
    assert full.apply(conn, "appa", reply(pk, pairs), now=NOW)["error"] == "database"
    assert all(memory(conn, old)["superseded_by"] is None for old, _, _ in pairs)
    assert not conn.execute("SELECT 1 FROM stale_checks").fetchone()
    assert not conn.execute("SELECT 1 FROM links").fetchone()
    assert conn.execute("SELECT applied_ts FROM dream_packets WHERE id=?", (pk["packet"],)).fetchone()[0] is None
    assert [c["status"] for c in packet_chunks(conn, pk)] == ["failed", "failed"]
    retry = full.prepare(conn, "appa", now=NOW)
    assert retry["nonce"] != pk["nonce"] and retry["ids"] == pk["ids"]


def test_applying_after_a_blocked_retry_preserves_a_skipped_chunk(full, conn):
    pairs = seed_topics(conn, [2, 2])
    pk = packet(full, conn)
    conn.execute("UPDATE memories SET superseded_by=0 WHERE id IN (?,?)", pairs[0][:2])
    conn.commit()
    retry_at = NOW + 6 * 3600 + 1
    assert full.prepare(conn, "appa", now=retry_at, max_chars=120)["code"] == "packet_chars"
    assert full.apply(conn, "appa", reply(pk, pairs[1:]), now=retry_at)["ok"]
    status = full.status(conn, "appa")
    assert (status["status"], status["applied"], status["skipped"]) == ("done", 1, 1)


def test_full_dream_hides_older_fact_without_changing_its_text(full, conn):
    old, new = seed(conn)
    plan = full.plan(conn, "appa", now=NOW)
    assert plan["chunks"] == 1 and plan["skipped"] == 1 and plan["est_tokens"] > 0
    pk = full.prepare(conn, "appa", now=NOW)
    assert "## ANCHOR (최신 기억)" in pk["text"] and "## OLD 창" in pk["text"]
    out = full.apply(conn, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)
    assert out["accepted"] == [{"old": old, "new": new, "hidden": True}]
    assert memory(conn, old)["superseded_by"] == new
    assert memory(conn, old)["text"] == OLD_TEXT and memory(conn, new)["text"] == NEW_TEXT
    assert linked(conn, old, new)
    assert conn.execute("SELECT verdict FROM stale_checks WHERE old_id=? AND new_id=?", (old, new)).fetchone()[0] == 1
    assert [r["id"] for r in store.search(conn, "배포", scope="appa")] == [new]
    recalled = {}
    store.recall(conn, "appa", query="배포", max_age_days=None, info=recalled)
    assert new in recalled["ids"] and old not in recalled["ids"]
    assert conn.execute("SELECT COUNT(*) FROM memories").fetchone()[0] == 4
    assert conn.execute("SELECT model FROM dream_runs").fetchone()[0] == "haiku-subagent-full"
    assert full.status(conn, "appa")["status"] == "done"
    expected = {"rows_before": 4, "rows_now": 4, "pairs": 1, "ok": True}
    assert full.verify(conn, "appa", plan["run"]) == expected
    # Break the required relation without deleting a row.
    conn.execute("UPDATE links SET dst=? WHERE src=? AND dst=? AND rel='follows'", (new, new, old))
    conn.commit()
    assert full.verify(conn, "appa", plan["run"]) == dict(expected, ok=False)


@pytest.mark.parametrize("tie", [False, True])
def test_direction_uses_timestamp_then_id(full, conn, tie):
    old, new = seed(conn, old_ts=NEW if tie else OLD)
    pk = packet(full, conn)
    out = full.apply(conn, "appa", reply(pk, [(new, old, "X 배포")]), now=NOW)
    assert [r["code"] for r in out["rejected"]] == ["wrong_direction"]
    assert memory(conn, old)["superseded_by"] is None and memory(conn, new)["superseded_by"] is None
    assert not conn.execute("SELECT 1 FROM stale_checks").fetchone()
    assert not conn.execute("SELECT 1 FROM links").fetchone()


@pytest.mark.parametrize("case", ["verified_owner", "long", "owner_mark", "recent"])
def test_sensitive_rows_are_labelled_only(full, conn, case):
    old_text = {"long": OLD_TEXT + " 별도 검수 항목" * 60, "owner_mark": "[오너] " + OLD_TEXT}.get(case, OLD_TEXT)
    recent = "2026-07-01T00:00:00+09:00"
    old, new = seed(conn, old_text=old_text, owner_words=[OLD_TEXT] if case == "verified_owner" else None,
                    old_ts=recent if case == "recent" else OLD, new_ts=recent if case == "recent" else NEW)
    if case in ("verified_owner", "recent"):
        assert dream.protected(memory(conn, old), NOW)
    pk = packet(full, conn)
    out = full.apply(conn, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)
    assert out["accepted"] == [{"old": old, "new": new, "hidden": False}]
    assert memory(conn, old)["superseded_by"] is None
    assert stale.marks_for(conn, [old]) == {old: new}
    assert linked(conn, old, new)
    assert full.verify(conn, "appa", pk["run"])["ok"]


@pytest.mark.parametrize("old_text, hidden", [
    pytest.param(OLD_TEXT + " — 오너 5/1: 「버셀로 가」", False, id="owner-and-quote"),
    pytest.param(OLD_TEXT + " — 오너 결정", False, id="owner-only"),
    pytest.param(OLD_TEXT + " — 「버셀로 가」", False, id="quote-only"),
    pytest.param(OLD_TEXT + " — 「유지」", False, id="two-character-quote"),
    pytest.param(OLD_TEXT + " — 「가」", True, id="one-character-quote"),
])
def test_supersession_hiding_respects_owner_mentions_and_quote_length(full, conn, old_text, hidden):
    old, new = seed(conn, old_text=old_text)
    pk = packet(full, conn)
    out = full.apply(conn, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)
    assert out["accepted"] == [{"old": old, "new": new, "hidden": hidden}]
    assert memory(conn, old)["superseded_by"] == (new if hidden else None)
    assert linked(conn, old, new)
    assert conn.execute("SELECT verdict FROM stale_checks WHERE old_id=? AND new_id=?", (old, new)).fetchone()[0] == 1


def test_resumes_five_chunks_and_claims_each_packet_once(full, tmp_path):
    path = str(tmp_path / "resume.db")
    conn = store.connect(path)
    for n in range(5):
        for label, date in [("Vercel", OLD), ("Cloudflare", NEW)]:
            store.add(conn, scope="appa", source=f"live:{n}:{label}", ts=date, base_tags=[f"서비스{n}"],
                      text=f"서비스{n} 호스트{n} {label}")
    snapshot = full.plan(conn, "appa", now=NOW)
    assert snapshot["chunks"] == 5
    pk = full.prepare(conn, "appa", now=NOW, max_chars=1300)
    assert [chunk["seq"] for chunk in packet_chunks(conn, pk)] == [1, 2]
    old0, new0, old1, new1 = pk["ids"]
    data = reply(pk, [(old0, new0, "서비스0 호스트0"), (old1, new1, "서비스1 호스트1")])
    assert len(full.apply(conn, "appa", data, now=NOW)["accepted"]) == 2
    assert full.apply(conn, "appa", data, now=NOW)["already_applied"]
    assert conn.execute("SELECT COUNT(*) FROM dream_runs").fetchone()[0] == 1
    conn.close()
    conn = store.connect(path)
    assert full.plan(conn, "appa", now=NOW + 1) == snapshot
    resumed = full.prepare(conn, "appa", now=NOW)
    assert resumed["seq"] == 3 and resumed["rows"] == 6
    conn.close()


def test_windows_include_latest_anchor_without_repeating_window_ids(full, conn):
    old, _ = seed(conn)
    for n in range(82):
        store.add(conn, scope="appa", source=f"live:filler:{n}", text=f"고유항목{n} 검토", ts=NEW, base_tags=["프로젝트X"])
    summary = store.add(conn, scope="appa", source="dream:s1:0", text="X 배포 요약", ts=NEW,
                        base_tags=["프로젝트X"]).id
    result = full.plan(conn, "appa", now=NOW)
    assert result["chunks"] == 1 and result["skipped"] == 2
    row = conn.execute("SELECT ids, anchor_ids FROM dream_full_chunks WHERE run_id=? AND status='pending'",
                       (result["run"],)).fetchone()
    window, anchor = json.loads(row["ids"]), json.loads(row["anchor_ids"])
    assert len(window) == 80 and window[0] == old
    # The newest 15 overlap the end of the first window, and the summary is in the newest 15.
    assert len(anchor) == 6 and anchor[-1] == summary and not (set(window) & set(anchor))


def test_full_replies_and_normal_replies_stay_separate(full):
    def normal(conn):
        pk = dream_session.prepare(conn, "appa", now=NOW)
        text = re.sub(r"#\d+ · scope", "#N · scope", pk["text"]).replace(str(pk["nonce"]), "<nonce>")
        text = text.replace(f'"packet":{pk["packet"]}', '"packet":N')
        out = dream_session.apply(conn, "appa", {"packet": pk["packet"], "nonce": pk["nonce"], "keep": pk["ids"]},
                                  now=NOW)
        return text, out

    before, after = store.connect(":memory:"), store.connect(":memory:")
    seed(before)
    old, new = seed(after)
    full.plan(after, "appa", now=NOW)
    assert normal(before) == normal(after)
    normal_pk = {"packet": 1, "nonce": dream_session.packet_meta(after, 1)[0]}
    assert full.apply(after, "appa", reply(normal_pk, []), now=NOW)["error"] == "wrong_kind"
    pk = full.prepare(after, "appa", now=NOW)
    rejected = dream_session.apply(after, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)
    assert rejected == {"ok": False, "error": "스키마 밖 항목 1개"}
    assert not dream_session.apply(after, "appa", {"packet": pk["packet"], "nonce": pk["nonce"], "keep": [old]},
                                   now=NOW)["ok"]
    assert [r["id"] for r in dream_session.recent_runs(after)] == [1]
    assert full.apply(after, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)["ok"]
    before.close()
    after.close()


def test_reissues_failed_and_expired_packets_with_fresh_nonce(full, conn):
    old, new = seed(conn)
    first = packet(full, conn)
    malformed = dict(reply(first, [(old, new, "X 배포")]), stray="untrusted")
    assert full.apply(conn, "appa", malformed, now=NOW)["error"] == "schema"
    assert full.status(conn, "appa")["failed"] == 1
    second = full.prepare(conn, "appa", now=NOW)
    assert (second["run"], second["seq"]) == (first["run"], first["seq"])
    assert full.prepare(conn, "appa", now=NOW + 6 * 3600)["packet"] is None
    third = full.prepare(conn, "appa", now=NOW + 6 * 3600 + 1)
    assert (third["run"], third["seq"]) == (first["run"], first["seq"])
    assert len({pk["nonce"] for pk in (first, second, third)}) == 3
    assert full.apply(conn, "appa", reply(second, [(old, new, "X 배포")]), now=NOW)["error"] == "stale_packet"
    assert full.apply(conn, "appa", reply(third, [(old, new, "X 배포")]), now=NOW)["ok"]


def test_cap_counts_reissues_and_remains_fixed_on_replan(full, conn):
    old, new = seed(conn)
    plan = full.plan(conn, "appa", now=NOW, cap_packets=1)
    pk = full.prepare(conn, "appa", now=NOW)
    assert full.plan(conn, "appa", now=NOW, cap_packets=50) == plan
    blocked = full.prepare(conn, "appa", now=NOW + 6 * 3600 + 1)
    assert blocked["packet"] is None and blocked["code"] == "cap_reached"
    assert conn.execute("SELECT COUNT(*) FROM dream_packets").fetchone()[0] == 1
    assert full.apply(conn, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)["ok"]


def test_cap_is_per_rolling_day_so_a_long_run_resumes(full, conn):
    old, new = seed(conn)
    full.plan(conn, "appa", now=NOW, cap_packets=1)
    pk = full.prepare(conn, "appa", now=NOW)
    assert full.prepare(conn, "appa", now=NOW + 6 * 3600 + 1)["code"] == "cap_reached"
    again = full.prepare(conn, "appa", now=NOW + 24 * 3600 + 1)  # next day: the unapplied chunk is re-issued
    assert again["packet"] is not None and again["seq"] == pk["seq"]
    assert full.apply(conn, "appa", reply(again, [(old, new, "X 배포")]), now=NOW + 24 * 3600 + 2)["ok"]


def test_prepare_skips_when_both_window_memories_have_gone(full, conn):
    old, new = seed(conn)
    full.plan(conn, "appa", now=NOW)
    conn.execute("UPDATE memories SET superseded_by=0 WHERE id IN (?,?)", (old, new))
    conn.commit()
    assert full.prepare(conn, "appa", now=NOW)["packet"] is None
    assert full.status(conn, "appa")["status"] == "done"
    assert full.status(conn, "appa")["skipped"] == 2


def test_rechecks_live_rows_and_grounds_a_reason_in_both_memories(full, conn):
    old, new = seed(conn)
    pk = packet(full, conn)
    out = full.apply(conn, "appa", reply(pk, [(old, new, "Vercel"), (old, new, "Cloudflare"),
                                             (old, new, "Vercel Cloudflare"), (old, new, "and for"),
                                             (old, new + 999, "X 배포")]), now=NOW)
    assert out["accepted"] == []
    assert [r["code"] for r in out["rejected"]] == ["link_reason_not_in_rows", "link_reason_not_in_rows",
                                                   "link_reason_not_in_rows", "link_no_reason", "not_in_packet"]
    pk = packet(full, conn)
    conn.execute("UPDATE memories SET superseded_by=0 WHERE id=?", (new,))
    conn.commit()
    out = full.apply(conn, "appa", reply(pk, [(old, new, "X 배포")]), now=NOW)
    assert [r["code"] for r in out["rejected"]] == ["not_live"]
    assert memory(conn, old)["superseded_by"] is None


def test_packet_respects_char_limit_without_losing_planned_rows(full, conn):
    seed(conn)
    plan = full.plan(conn, "appa", now=NOW)
    small = full.prepare(conn, "appa", now=NOW, max_chars=120)
    assert small["packet"] is None and small["code"] == "packet_chars"
    pk = full.prepare(conn, "appa", now=NOW, max_chars=1600)
    assert pk["run"] == plan["run"] and len(pk["text"]) <= 1600
    assert len(pk["ids"]) == 3


def test_cli_permissions_and_file_round_trip(tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "mem.db")
    conn = store.connect(db)
    old, new = seed(conn)
    conn.close()
    panes = tmp_path / "panes"
    panes.mkdir()
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "p")
    (panes / "p").write_text("appb", encoding="utf-8")
    args = ["--db", db, "dream", "full"]
    with pytest.raises(SystemExit, match="자기 scope"):
        main(args + ["plan", "--scope", "appa"])
    (panes / "p").write_text("controller", encoding="utf-8")
    with pytest.raises(SystemExit, match="--scope"):
        main(args + ["plan"])
    with pytest.raises(SystemExit, match="unknown scope"):
        main(args + ["plan", "--scope", "owner"])
    assert main(args + ["plan", "--scope", "appa"]) == 0
    run = json.loads(capsys.readouterr().out)["run"]
    base = tmp_path / "dream-packets"
    base.mkdir()
    for n in range(21):
        (base / f"packet-{n + 500}-{'a' * 32}.txt").touch()
    assert main(args + ["prepare", "--scope", "appa"]) == 0
    pk = json.loads(capsys.readouterr().out)
    assert "text" not in pk and len(list(base.glob("packet-*.txt"))) == 22
    nonce = re.search(r"-([0-9a-f]{32})\.txt$", pk["path"])[1]
    pk["nonce"] = nonce
    path = base / f"reply-{pk['packet']}-{nonce}.json"
    path.write_text(json.dumps(reply(pk, [(old, new, "X 배포")])), encoding="utf-8")
    assert main(args + ["apply", "--scope", "appa", "--packet", str(pk["packet"])]) == 0
    assert json.loads(capsys.readouterr().out)["hidden"] == 1
    assert path.exists()
    assert main(args + ["apply", "--scope", "appa", "--packet", str(pk["packet"])]) == 0
    assert json.loads(capsys.readouterr().out)["already_applied"]
    assert main(args + ["verify", "--scope", "appa", "--run", str(run)]) == 0
    assert json.loads(capsys.readouterr().out)["ok"]


def test_outside_a_pane_needs_the_owner_token(tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "mem.db")
    args = ["--db", db, "dream", "full", "plan", "--scope", "appa"]
    with pytest.raises(SystemExit, match="오너 토큰"):
        main(args)
    token = tmp_path / "owner.token"
    token.write_text("test-owner-token-123", encoding="utf-8")
    token.chmod(0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(token))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "test-owner-token-123")
    assert main(args) == 0
    assert json.loads(capsys.readouterr().out)["chunks"] == 0


def test_full_dream_packet_config_limits(tmp_path, monkeypatch):
    monkeypatch.setenv("MEM_CONFIG", str(tmp_path / "config.json"))
    assert config.load()["dream_full_packets"] == 20
    for cap in (1, 50):
        config.save({"dream_full_packets": cap})
        assert config.load()["dream_full_packets"] == cap
    for cap in (0, 51):
        with pytest.raises(ValueError, match=r"1\.\.50"):
            config.save({"dream_full_packets": cap})


def test_full_apply_rolls_back_the_claim_and_previous_writes_on_error(full, conn):
    old, new = seed(conn)
    pk = packet(full, conn)
    conn.execute("CREATE TEMP TRIGGER fail_link BEFORE INSERT ON links "
                 "BEGIN SELECT RAISE(ABORT, 'test write failure'); END")
    data = reply(pk, [(old, new, "X 배포")])
    assert full.apply(conn, "appa", data, now=NOW)["error"] == "database"
    assert memory(conn, old)["superseded_by"] is None
    assert not conn.execute("SELECT 1 FROM stale_checks").fetchone()
    assert conn.execute("SELECT applied_ts FROM dream_packets WHERE id=?", (pk["packet"],)).fetchone()[0] is None
    assert full.status(conn, "appa")["failed"] == 1
    retried = full.prepare(conn, "appa", now=NOW)
    assert retried["packet"] != pk["packet"] and retried["seq"] == pk["seq"]


def test_only_the_first_accepted_replacement_is_recorded(full, conn):
    old, new = seed(conn, old_text="[오너] " + OLD_TEXT)
    later = store.add(conn, scope="appa", source="live:later", text="X 배포 Fly로 옮김",
                      ts="2026-06-02T10:00:00+09:00", base_tags=["프로젝트X"]).id
    pk = packet(full, conn)
    stale.mark(conn, old, new, False, OLD)
    conn.commit()
    row_id = conn.execute("SELECT rowid FROM stale_checks").fetchone()[0]
    out = full.apply(conn, "appa", reply(pk, [(old, new, "X 배포"), (old, later, "X 배포")]), now=NOW)
    assert out["accepted"] == [{"old": old, "new": new, "hidden": False}]
    assert [r["code"] for r in out["rejected"]] == ["already_used"]
    assert [tuple(r) for r in conn.execute("SELECT rowid, new_id, verdict FROM stale_checks")] == [(row_id, new, 1)]
    assert linked(conn, old, new) and not linked(conn, old, later)


def test_file_reply_refuses_duplicate_json_keys(full, conn, tmp_path):
    old, new = seed(conn)
    base = dream_session.packet_dir(str(tmp_path))
    pk = packet(full, conn, reply_dir=base)
    payload = json.dumps(reply(pk, [(old, new, "X 배포")]))
    payload = payload.replace(f'"old": {old}', f'"old": {new}, "old": {old}')
    path = dream_session.reply_path(base, pk["packet"], pk["nonce"])
    with open(path, "w", encoding="utf-8") as f:
        f.write(payload)
    assert full.apply_file(conn, "appa", base, pk["packet"])["error"] == "schema"
    assert memory(conn, old)["superseded_by"] is None
    assert full.status(conn, "appa")["failed"] == 1


def test_normal_file_maintenance_leaves_full_packets_alone(full, tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "shared.db")
    conn = store.connect(db)
    seed(conn)
    base = dream_session.packet_dir(str(tmp_path))
    pk = packet(full, conn, reply_dir=base)
    os.utime(pk["path"], (1, 1))
    for n in range(20):
        (tmp_path / "dream-packets" / f"packet-{n + 500}-{'a' * 32}.txt").touch()
    removed = []
    with monkeypatch.context() as patch:
        patch.setattr(dream_session.os, "unlink", removed.append)
        assert main(["--db", db, "dream", "prepare", "--scope", "appa", "--out"]) == 0
    assert json.loads(capsys.readouterr().out)["packet"] != pk["packet"]
    assert len(removed) == 1 and pk["path"] not in removed
    with pytest.raises(ValueError, match="전체꿈"):
        dream_session.retry(conn, "appa", base, pk["packet"])
    conn.close()


@pytest.mark.parametrize("first_status", ["applied", "prepared", "failed"])
def test_normal_prepare_preserves_prepared_and_failed_full_packet_files(full, tmp_path, capsys, first_status):
    db = str(tmp_path / "mem.db")
    conn = store.connect(db)
    base = dream_session.packet_dir(str(tmp_path))
    full_files = []
    for scope in ("appa", "appb"):
        old = store.add(conn, scope=scope, source=f"live:{scope}:old", text=OLD_TEXT, ts=OLD, base_tags=["test"]).id
        store.add(conn, scope=scope, source=f"live:{scope}:new", text=NEW_TEXT, ts=NEW, base_tags=["test"])
        full.plan(conn, scope, now=NOW)
        pk = full.prepare(conn, scope, now=NOW, reply_dir=base)
        assert pk["packet"], pk
        path = dream_session.reply_path(base, pk["packet"], pk["nonce"])
        with open(path, "w", encoding="utf-8") as f:
            json.dump(reply(pk, [], keep=[old]), f)
        if first_status == "applied" and scope == "appa":
            os.utime(path, (NOW, NOW))
            assert full.apply_file(conn, scope, base, pk["packet"])["ok"]
        elif first_status == "failed" and scope == "appa":
            assert full.apply(conn, scope, reply(pk, []), now=NOW)["error"] == "empty_reply"
        assert {chunk["status"] for chunk in packet_chunks(conn, pk)} == {
            first_status if scope == "appa" else "prepared"
        }
        for file_path in (pk["path"], path):
            os.utime(file_path, (1, 1))
        full_files.append((pk["path"], path))
    conn.close()

    for n in range(dream_session.KEEP_FILES):
        path = tmp_path / "dream-packets" / f"packet-{n + 500}-{'a' * 32}.txt"
        path.touch()
        os.utime(path, (2, 2))

    assert main(["--db", db, "dream", "prepare", "--scope", "appa", "--out"]) == 0
    assert os.path.isfile(json.loads(capsys.readouterr().out)["path"])
    apply_first = first_status == "applied"
    assert [os.path.isfile(path) for path in full_files[0]] == [not apply_first] * 2
    assert all(os.path.isfile(path) for path in full_files[1])
    assert len(os.listdir(base)) == dream_session.KEEP_FILES + (2 if apply_first else 4)


@pytest.mark.parametrize("failed", [False, True], ids=["expired", "failed"])
def test_normal_prepare_prunes_reissued_full_packet_files(full, tmp_path, capsys, failed):
    db = str(tmp_path / "mem.db")
    conn = store.connect(db)
    old, _ = seed(conn)
    base = dream_session.packet_dir(str(tmp_path))
    first = packet(full, conn, reply_dir=base)
    if failed:
        assert full.apply(conn, "appa", reply(first, []), now=NOW)["error"] == "empty_reply"
    reissue_at = NOW if failed else NOW + full.REISSUE_SECONDS + 1
    second = full.prepare(conn, "appa", now=reissue_at, reply_dir=base)
    assert second["packet"] != first["packet"]
    assert not packet_chunks(conn, first)
    assert [chunk["status"] for chunk in packet_chunks(conn, second)] == ["prepared"]
    assert conn.execute("SELECT applied_ts FROM dream_packets WHERE id=?", (first["packet"],)).fetchone()[0] is None
    conn.close()

    packet_files = []
    for pk in (first, second):
        path = dream_session.reply_path(base, pk["packet"], pk["nonce"])
        with open(path, "w", encoding="utf-8") as f:
            json.dump(reply(pk, [], keep=[old]), f)
        for file_path in (pk["path"], path):
            os.utime(file_path, (1, 1))
        packet_files.append((pk["path"], path))
    for n in range(dream_session.KEEP_FILES):
        path = tmp_path / "dream-packets" / f"packet-{n + 500}-{'a' * 32}.txt"
        path.touch()
        os.utime(path, (2, 2))

    assert main(["--db", db, "dream", "prepare", "--scope", "appa", "--out"]) == 0
    assert os.path.isfile(json.loads(capsys.readouterr().out)["path"])
    assert not any(os.path.exists(path) for path in packet_files[0])
    assert all(os.path.isfile(path) for path in packet_files[1])


def test_packet_shows_entire_hide_eligible_row_and_utc_order(full, conn):
    old_text = OLD_TEXT + " 별도 조건" * 50 + " 원문 끝"
    assert dream_session.ROW_CHARS < len(old_text) <= stale.HIDE_MAX_CHARS
    seed(conn, old_text=old_text, old_ts="2026-06-01T10:00:01+09:00", new_ts="2026-06-01T01:00:02Z")
    pk = packet(full, conn)
    assert "원문 끝 MEM>>>" in pk["text"]
    assert "2026-06-01T01:00:01Z" in pk["text"] and "2026-06-01T01:00:02Z" in pk["text"]


def test_empty_reply_is_retryable_and_keep_only_reply_completes(full, conn):
    old, new = seed(conn)
    pk = packet(full, conn)
    assert full.apply(conn, "appa", reply(pk, []), now=NOW)["error"] == "empty_reply"
    assert full.status(conn, "appa")["failed"] == 1
    pk = full.prepare(conn, "appa", now=NOW)
    out = full.apply(conn, "appa", reply(pk, [], keep=[old, new]), now=NOW)
    assert out["ok"] and out["kept"] == 2 and not out["accepted"]
    assert full.status(conn, "appa")["status"] == "done"


def test_anchor_adds_latest_live_topic_summary_by_timestamp(full, conn):
    seed(conn)
    summary = store.add(conn, scope="appa", source="dream:s1:0", text="X 배포 요약 최신",
                        ts="2026-06-03T10:00:00+09:00", base_tags=["요약", "프로젝트X"],
                        owner_words=["X 배포 요약 최신"]).id
    older = store.add(conn, scope="appa", source="dream:s2:0", text="X 배포 요약 이전",
                      ts="2026-06-02T10:00:00+09:00", base_tags=["요약", "프로젝트X"]).id
    run = full.plan(conn, "appa", now=NOW)["run"]
    row = conn.execute("SELECT ids, anchor_ids FROM dream_full_chunks WHERE run_id=? AND topic='프로젝트X'",
                       (run,)).fetchone()
    assert summary not in json.loads(row["ids"]) and older not in json.loads(row["ids"])
    assert json.loads(row["anchor_ids"]) == [summary]
