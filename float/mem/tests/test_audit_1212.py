"""Regression tests for cloud audit 1212."""
import json
import os
import time

from memcore import cli, dream_session, live, store


def _transcript(tmp_path, sep):
    p = tmp_path / ("t%d.jsonl" % ord(sep))
    recs = [{"type": "user", "message": {"content": "결제 모듈은 토스로 간다" + sep + "환불은 수동"}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "알겠어, 토스로 붙일게요 정리 완료."}]}}]
    # Node's JSON.stringify writes U+2028/U+2029/U+0085 raw inside strings
    p.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in recs), encoding="utf-8")
    return p


def test_feed_transcript_keeps_records_with_unicode_line_separators(tmp_path):
    for sep in (" ", " ", "\u0085", "\x1c"):
        c = store.connect(":memory:")
        p = _transcript(tmp_path, sep)
        assert live.feed_transcript(c, "pane:controller:P", str(p), "controller", final=True) == 2, repr(sep)
        off = int(c.execute("SELECT value FROM ingest_state").fetchone()[0])
        assert off == os.path.getsize(p)


def test_transcript_prompts_keeps_prompt_with_unicode_line_separator(tmp_path):
    p = _transcript(tmp_path, " ")
    prompts = cli._transcript_prompts(str(p))
    assert any("토스로 간다" in x and "환불은 수동" in x for x in prompts)


def test_stale_item_with_non_integer_ids_is_a_schema_error():
    NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))
    c = store.connect(":memory:")
    a = store.add(c, scope="appa", source="a", text="결제 버튼 색 파랑으로 결정 커밋 3233552",
                  ts="2026-11-15T09:30:00+09:00", base_tags=["결제"]).id
    b = store.add(c, scope="appa", source="b", text="결제 버튼 색 빨강으로 바꿈 커밋 9761a55",
                  ts="2026-11-16T04:00:00+09:00", base_tags=["결제"]).id
    pk = dream_session.prepare(c, "appa", now=NOW)
    reply = {"packet": pk["packet"], "nonce": pk["nonce"], "drop": [], "links": [], "keep": [], "merge": [],
             "stale": [{"old": [a], "new": b}]}
    assert dream_session.schema_errors(reply) >= 1
    dream_session.apply(c, "appa", reply, now=NOW)  # must not raise after claiming the packet
    reply["stale"] = []
    # the packet was not burned by the bad reply: a corrected reply is still accepted (or reported, not crashed)
    dream_session.apply(c, "appa", reply, now=NOW)


# ---- a pane session must not hide memories it could not hide with `mem link --rel replaces` -------------------
import io  # noqa: E402
import sqlite3  # noqa: E402

import pytest  # noqa: E402

from memcore.cli import main  # noqa: E402


def _setup_rows(tmp_path, monkeypatch, capsys):
    tok = tmp_path / "owner.token"
    tok.write_text("k" * 32, encoding="utf-8")
    os.chmod(tok, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(tok))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "k" * 32)
    db = str(tmp_path / "m.db")

    def add(*a):
        assert main(["--db", db, "--no-tag", "add", *a]) == 0
        return json.loads(capsys.readouterr().out)["id"]
    owner = add("--scope", "owner", "--source", "owner-facts", "--channel", "owner-ui", "결제는 토스만 쓴다")
    ctl = add("--scope", "controller", "--source", "x", "컨트롤러 규칙 서버 이전")
    monkeypatch.delenv("MEM_OWNER_TOKEN")
    panes = tmp_path / "panes"
    panes.mkdir()
    (panes / "P1").write_text("appa\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "P1")
    mine = add("--scope", "appa", "--source", "s", "아무 말")
    return db, owner, ctl, mine


def _live(db, mid):
    return sqlite3.connect(db).execute("SELECT superseded_by FROM memories WHERE id=?", (mid,)).fetchone()[0] is None


def _refused(argv):
    try:
        rc = main(argv)
    except (SystemExit, ValueError):
        return True
    return rc != 0


def test_pane_cannot_retire_owner_source(tmp_path, monkeypatch, capsys):
    db, owner, ctl, mine = _setup_rows(tmp_path, monkeypatch, capsys)
    assert _refused(["--db", db, "retire", "--source", "owner-facts"])
    assert _live(db, owner)


def test_pane_cannot_retire_or_supersede_other_scope(tmp_path, monkeypatch, capsys):
    db, owner, ctl, mine = _setup_rows(tmp_path, monkeypatch, capsys)
    assert _refused(["--db", db, "retire", str(ctl)])
    assert _refused(["--db", db, "supersede", str(ctl), str(mine)])
    assert _refused(["--db", db, "supersede", str(owner), str(mine)])
    assert _live(db, ctl) and _live(db, owner)


def test_pane_cannot_hide_other_scope_with_add_supersedes(tmp_path, monkeypatch, capsys):
    db, owner, ctl, mine = _setup_rows(tmp_path, monkeypatch, capsys)
    assert _refused(["--db", db, "--no-tag", "add", "--scope", "appa", "--source", "s2",
                     "--supersedes", str(ctl), "새 규칙"])
    assert _live(db, ctl)


def test_pane_cannot_retire_source_via_add_many(tmp_path, monkeypatch, capsys):
    db, owner, ctl, mine = _setup_rows(tmp_path, monkeypatch, capsys)
    monkeypatch.setattr("sys.stdin", io.StringIO(json.dumps({"retire_source": "owner-facts"}) + "\n"))
    main(["--db", db, "--no-tag", "add-many"])
    capsys.readouterr()
    assert _live(db, owner)


def test_pane_may_still_retire_and_supersede_its_own_rows(tmp_path, monkeypatch, capsys):
    db, owner, ctl, mine = _setup_rows(tmp_path, monkeypatch, capsys)
    assert main(["--db", db, "--no-tag", "add", "--scope", "appa", "--source", "s3", "두번째"]) == 0
    second = json.loads(capsys.readouterr().out)["id"]
    assert main(["--db", db, "supersede", str(mine), str(second)]) == 0
    assert main(["--db", db, "retire", str(second)]) == 0
    assert not _live(db, mine) and not _live(db, second)


def _tg_items(tmp_path, chat_id):
    from memcore import ingest, roles as roles_mod
    inbox, access = tmp_path / "inbox.jsonl", tmp_path / "access.json"
    access.write_text(json.dumps({"owner": 111}), encoding="utf-8")
    inbox.write_text(json.dumps({"chat_id": chat_id, "message_id": 5, "ts": "2026-11-01T00:00:00Z",
                                 "text": "정산 계좌는 이제 새 계좌로 바꿔서 보내"}) + "\n", encoding="utf-8")
    os.chmod(inbox, 0o600)
    return ingest.telegram_items(str(inbox), roles_mod.load(), now=time.time(), access_path=str(access))


def test_unverified_telegram_chat_is_not_stored_as_trusted_owner(tmp_path):
    from memcore import ingest
    items = _tg_items(tmp_path, 999)
    c = store.connect(":memory:")
    ingest.write_items(c, items, None)
    row = dict(c.execute("SELECT * FROM memories").fetchone())
    assert store.untrusted_source(row) is not None


def test_verified_telegram_owner_chat_stays_trusted(tmp_path):
    from memcore import ingest
    items = _tg_items(tmp_path, 111)
    c = store.connect(":memory:")
    ingest.write_items(c, items, None)
    row = dict(c.execute("SELECT * FROM memories").fetchone())
    assert store.untrusted_source(row) is None
