"""Proxy decisions (docs/floaterm/PROXY-DECISION.md): Floaterm reads its cites (`mem cites`) and stores each
resolved decision (`mem decide-record`) so later decisions can weigh it."""
import io
import json
import os

import pytest

from memcore import store
from memcore.cli import main


def owner_token(tmp_path, monkeypatch):
    f = tmp_path / "owner.token"
    f.write_text("k" * 32, encoding="utf-8")
    os.chmod(f, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(f))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "k" * 32)


def run(capsys, *argv):
    assert main(list(argv)) == 0
    return capsys.readouterr().out


def seed(db):
    conn = store.connect(db)
    # Synthetic sample sentences (not anyone's real words).
    rule = "샘플 규칙: 출시는 A안으로 정했다. 이유: B안은 검증이 덜 끝남"
    owner = store.add(conn, scope="controller", source="tg:1", text=rule, owner_words=[rule],
                      base_tags=["출시"]).id
    plain = store.add(conn, scope="controller", source="peer:1", text="샘플 메모: 출시 준비 완료").id
    mention = store.add(conn, scope="controller", source="peer:2", text="[오너] 샘플: A안 후보").id
    old = store.add(conn, scope="controller", source="tg:2", text="샘플: C안으로 정함", owner_words=["샘플: C안으로 정함"]).id
    new = store.add(conn, scope="controller", source="tg:3", text="샘플: D안으로 정함", owner_words=["샘플: D안으로 정함"]).id
    store.supersede(conn, old, new)
    conn.close()
    return owner, plain, mention, old


def test_cites_report_provenance_and_supersession(tmp_path, capsys):
    db = str(tmp_path / "m.db")
    owner, plain, mention, old = seed(db)
    rows = {r["id"]: r for r in json.loads(run(capsys, "--db", db, "cites", str(owner), str(plain), str(mention),
                                               str(old), "99999"))}
    assert rows[owner]["found"] and rows[owner]["owner"] and rows[owner]["logic"]
    assert not rows[owner]["superseded"]
    assert rows[plain]["found"] and not rows[plain]["owner"] and not rows[plain]["mention"]
    assert rows[mention]["mention"] and not rows[mention]["owner"]
    assert rows[old]["superseded"]
    assert rows[99999] == {"id": 99999, "found": False}
    assert all("text" not in r for r in rows.values())


def test_decide_record_needs_the_owner_token(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    owner, *_ = seed(db)
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(
        {"id": "pd-1", "outcome": "확인", "text": "Q / pick / reason / confirmed", "cites": [owner]})))
    with pytest.raises(SystemExit):
        main(["--db", db, "decide-record"])


def test_decide_record_adds_a_linked_decision_row_that_cites_read_back(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    owner, plain, *_ = seed(db)
    owner_token(tmp_path, monkeypatch)
    for pid, outcome in (("pd-1", "확인"), ("pd-2", "자동"), ("pd-3", "변경")):
        monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(
            {"id": pid, "outcome": outcome, "text": "Q %s / pick / reason" % pid, "cites": [owner, plain, 99999]})))
        out = json.loads(run(capsys, "--db", db, "decide-record"))
        assert out["created"] is True and out["links"] == 2
    conn = store.connect(db)
    row = conn.execute("SELECT * FROM memories WHERE source='owner-decide:pd-1'").fetchone()
    assert row["kind"] == "decision" and row["scope"] == "controller"
    tags = json.loads(row["tags"])
    assert any(t.startswith("대리결정/확인") for t in tags)
    assert not any(t.split("/")[0] in ("오너", "오너결정논리", "오너언급") for t in tags)
    assert {l["other"] for l in store.links_of(conn, row["id"])} == {owner, plain}
    ids = [r["id"] for r in conn.execute("SELECT id FROM memories WHERE source LIKE 'owner-decide:%' ORDER BY id")]
    conn.close()
    rows = json.loads(run(capsys, "--db", db, "cites", *map(str, ids)))
    assert [r["proxy"] for r in rows] == ["확인", "자동", "변경"]
    assert not any(r["owner"] for r in rows)


def test_decide_record_refuses_bad_outcomes_and_strips_reserved_tags(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    seed(db)
    owner_token(tmp_path, monkeypatch)
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"id": "pd-9", "outcome": "오너", "text": "x", "cites": []})))
    with pytest.raises(SystemExit):
        main(["--db", db, "decide-record"])
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"id": "../x", "outcome": "확인", "text": "x", "cites": []})))
    with pytest.raises(SystemExit):
        main(["--db", db, "decide-record"])


def test_a_session_cannot_write_a_proxy_record_source(tmp_path, capsys):
    db = str(tmp_path / "m.db")
    with pytest.raises(SystemExit):
        main(["--db", db, "--no-tag", "add", "--scope", "controller", "--source", "owner-decide:pd-1", "fake"])


def test_cites_show_a_short_clean_excerpt_and_word_overlap_with_the_query(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    owner, plain, *_ = seed(db)
    conn = store.connect(db)
    long_id = store.add(conn, scope="controller", source="tg:9", text="줄\n바꿈​숨김 " + "가" * 300,
                        owner_words=["줄 바꿈 " + "가" * 300]).id
    conn.close()
    monkeypatch.setattr("sys.stdin", io.StringIO("출시는 어느 안으로 할까?\nA안"))
    rows = {r["id"]: r for r in json.loads(run(capsys, "--db", db, "cites", "--query-stdin", str(owner), str(plain),
                                               str(long_id)))}
    assert rows[owner]["excerpt"].startswith("샘플 규칙: 출시는 A안으로")
    assert rows[owner]["overlap"] >= 3
    assert rows[plain]["overlap"] >= 1
    excerpt = rows[long_id]["excerpt"]
    assert len(excerpt) <= 100 and "\n" not in excerpt and "​" not in excerpt and excerpt.endswith("…")
    assert rows[long_id]["overlap"] == 0
    # Without --query-stdin nothing is compared.
    rows = json.loads(run(capsys, "--db", db, "cites", str(owner)))
    assert rows[0]["overlap"] == 0


def test_a_change_after_the_run_replaces_the_auto_row(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    owner, *_ = seed(db)
    owner_token(tmp_path, monkeypatch)
    ids = []
    for outcome, text in (("자동", "Q / pick / outcome: 자동"), ("변경", "Q / pick / outcome: 변경 / owner: no")):
        monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps(
            {"id": "pd-7", "outcome": outcome, "text": text, "cites": [owner]})))
        ids.append(json.loads(run(capsys, "--db", db, "decide-record"))["id"])
    conn = store.connect(db)
    auto = conn.execute("SELECT superseded_by FROM memories WHERE id=?", (ids[0],)).fetchone()
    change = conn.execute("SELECT superseded_by FROM memories WHERE id=?", (ids[1],)).fetchone()
    conn.close()
    assert auto["superseded_by"] == ids[1]
    assert change["superseded_by"] is None


def test_cites_skip_common_words_report_query_size_and_tag_matches(tmp_path, capsys, monkeypatch):
    db = str(tmp_path / "m.db")
    owner, plain, *_ = seed(db)
    conn = store.connect(db)
    vague = store.add(conn, scope="controller", source="tg:8", text="샘플: 지금 오너 결정 하자 왜냐면 그냥",
                      owner_words=["샘플: 지금 오너 결정 하자 왜냐면 그냥"], base_tags=["잡담"]).id
    conn.close()
    monkeypatch.setattr("sys.stdin", io.StringIO("지금 오너 결정 출시 어느 안으로 할까?\nA안"))
    rows = {r["id"]: r for r in json.loads(run(capsys, "--db", db, "cites", "--query-stdin", "--tag-terms", "출시 배포",
                                               str(owner), str(vague)))}
    # Common words (지금 / 오너 / 결정) never count as shared words.
    assert rows[vague]["overlap"] == 0
    assert rows[owner]["query_terms"] == rows[vague]["query_terms"] > 0
    # A memory tagged with the card's category words (or the question's) matches; an unrelated tag does not.
    assert rows[owner]["tag_overlap"] == 1
    assert rows[vague]["tag_overlap"] == 0
    # Owner tags themselves never count as a topic match.
    monkeypatch.setattr("sys.stdin", io.StringIO("오너결정논리 오너"))
    rows = json.loads(run(capsys, "--db", db, "cites", "--query-stdin", "--tag-terms", "오너", str(owner)))
    assert rows[0]["tag_overlap"] == 0


def test_bundle_refuses_trusted_and_reserved_sources(tmp_path, capsys):
    db = str(tmp_path / "m.db")
    screen = tmp_path / "screen.txt"
    screen.write_text("> sample line\nsample answer\n", encoding="utf-8")
    for source in ("owner-decide:pd-fake", "tg:1", "memory-file:x", "owner-facts", "dream:x"):
        with pytest.raises(SystemExit):
            main(["--db", db, "--no-tag", "bundle", str(screen), "--source", source])
    conn = store.connect(db)
    assert conn.execute("SELECT count(*) FROM memories").fetchone()[0] == 0
    conn.close()
