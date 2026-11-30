"""`mem dream unhide-lossy`: sources an old-rules dream hid although the merged text lost their keywords come back
(most hidden sources had lost ids, URLs or message numbers)."""
import json
import os
import time

import pytest

from memcore import dream_repair, dream_session, store
from memcore.cli import main

NOW = time.mktime(time.strptime("2026-11-19 01:00", "%Y-%m-%d %H:%M"))
OLD = "2026-11-16T04:00:00+09:00"
OLDER = "2026-11-15T09:30:00+09:00"


def old_rules_merge(c, monkeypatch, scope="appa"):
    """Two rows merged under the old rules (every source hidden); `a` loses its path, `b` keeps every keyword."""
    a = store.add(c, scope=scope, source="a-" + scope, text="결제 버튼 파랑 커밋 3233552 경로 ~/appa/pay.ts", ts=OLDER,
                  base_tags=["결제"]).id
    b = store.add(c, scope=scope, source="b-" + scope, text="결제 버튼 빨강 커밋 9761a55", ts=OLD,
                  base_tags=["결제"]).id
    pid = dream_session.prepare(c, scope, now=NOW)["packet"]
    meta = dream_session.packet_meta(c, pid)
    reply = {"packet": pid, "nonce": meta[0], "drop": [], "links": [], "keep": [], "merge": [{
        "topic": "결제 버튼", "ids": [a, b], "premise": "결제 버튼 색은 빨강", "premise_src": [b],
        "timeline": [{"what": "결제 버튼 파랑 커밋 3233552", "src": [a]},     # path dropped
                     {"what": "결제 버튼 빨강 커밋 9761a55", "src": [b]}]}]}
    with monkeypatch.context() as m:
        m.setattr(dream_session, "_lost", lambda *x: [])                       # the old rules hid every source
        out = dream_session.apply(c, scope, reply, now=NOW)
    merged = out["merged"][0]
    assert sorted(merged["hidden"]) == sorted([a, b])
    return a, b, merged["result"]


def sup(c, mid):
    return c.execute("SELECT superseded_by FROM memories WHERE id=?", (mid,)).fetchone()[0]


def rels(c, src, dst):
    return {r[0] for r in c.execute("SELECT rel FROM links WHERE src=? AND dst=?", (src, dst))}


def snapshot(c):
    return (list(c.execute("SELECT id, superseded_by, text, tags FROM memories ORDER BY id")),
            list(c.execute("SELECT src, dst, rel FROM links ORDER BY id")))


def test_a_source_that_lost_keywords_is_unhidden_and_linked_and_one_that_kept_them_stays_hidden(monkeypatch):
    c = store.connect(":memory:")
    a, b, res = old_rules_merge(c, monkeypatch)
    assert not store.search(c, "pay.ts", scope="appa")                      # the lost path cannot be recalled
    counts = dream_repair.unhide_lossy(c, ["appa"])
    assert counts == {"appa": {"checked": 2, "unhidden": 1, "kept_hidden": 1}}
    assert sup(c, a) is None and sup(c, b) == res and sup(c, res) is None    # merged memory kept
    assert rels(c, res, a) == {"follows"} and rels(c, res, b) == {"replaces"}
    assert [r["id"] for r in store.search(c, "pay.ts", scope="appa")] == [a]


def test_second_run_changes_nothing(monkeypatch):
    c = store.connect(":memory:")
    old_rules_merge(c, monkeypatch)
    dream_repair.unhide_lossy(c, ["appa"])
    before = snapshot(c)
    assert dream_repair.unhide_lossy(c, ["appa"]) == {"appa": {"checked": 1, "unhidden": 0, "kept_hidden": 1}}
    assert snapshot(c) == before


def test_dry_run_counts_but_writes_nothing(monkeypatch):
    c = store.connect(":memory:")
    old_rules_merge(c, monkeypatch)
    before = snapshot(c)
    assert dream_repair.unhide_lossy(c, ["appa"], dry_run=True) == {
        "appa": {"checked": 2, "unhidden": 1, "kept_hidden": 1}}
    assert snapshot(c) == before


def test_rows_superseded_for_other_reasons_are_untouched(monkeypatch):
    c = store.connect(":memory:")
    a, b, res = old_rules_merge(c, monkeypatch)
    newer = store.add(c, scope="appa", source="n", text="결제 버튼 경로 바뀜 ~/appa/pay2.ts", ts=OLD).id
    store.supersede(c, a, newer)                                            # later replaced by something else
    stale_old = store.add(c, scope="appa", source="s", text="결제 서버 막힘 ~/x/y.ts", ts=OLDER).id
    store.supersede(c, stale_old, newer)                                    # stale-state supersede, no dream
    assert dream_repair.unhide_lossy(c, ["appa"]) == {"appa": {"checked": 1, "unhidden": 0, "kept_hidden": 1}}
    assert sup(c, a) == newer and sup(c, stale_old) == newer and sup(c, b) == res


def test_an_existing_follows_link_does_not_leave_the_source_hidden(monkeypatch):
    c = store.connect(":memory:")
    a, b, res = old_rules_merge(c, monkeypatch)
    store.link(c, res, a, "follows")                                        # e.g. an auto tg link
    dream_repair.unhide_lossy(c, ["appa"])
    assert sup(c, a) is None and "replaces" not in rels(c, res, a)
    assert [r["id"] for r in store.search(c, "pay.ts", scope="appa")] == [a]
    assert rels(c, res, a) | rels(c, a, res)                                # still linked


def test_only_the_given_scope_is_touched(monkeypatch):
    c = store.connect(":memory:")
    a1, _, _ = old_rules_merge(c, monkeypatch, scope="appa")
    a2, _, _ = old_rules_merge(c, monkeypatch, scope="appb")
    assert set(dream_repair.unhide_lossy(c, ["appa"])) == {"appa"}
    assert sup(c, a1) is None and sup(c, a2) is not None
    assert set(dream_repair.unhide_lossy(c, None, dry_run=True)) == {"appa", "appb"}


# ---- CLI scope gate ------------------------------------------------------------------------------

def pane(tmp_path, monkeypatch, role="appa"):
    panes = tmp_path / "panes"
    panes.mkdir(exist_ok=True)
    (panes / "P1").write_text(role + "\n", encoding="utf-8")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    monkeypatch.setenv("FLOATTERM_PANE_ID", "P1")


def seed_db(path, monkeypatch):
    c = store.connect(path)
    ids = old_rules_merge(c, monkeypatch, "appa"), old_rules_merge(c, monkeypatch, "appb")
    c.close()
    return ids


def test_cli_a_session_repairs_only_its_own_scope(tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "m.db")
    (ia, _, _), (ha, _, _) = seed_db(db, monkeypatch)
    pane(tmp_path, monkeypatch)
    with pytest.raises(SystemExit):
        main(["--db", db, "dream", "unhide-lossy", "--scope", "appb"])
    capsys.readouterr()
    assert main(["--db", db, "dream", "unhide-lossy", "--dry-run"]) == 0
    assert json.loads(capsys.readouterr().out) == {
        "dry_run": True, "scopes": {"appa": {"checked": 2, "unhidden": 1, "kept_hidden": 1}}}
    assert main(["--db", db, "dream", "unhide-lossy"]) == 0
    assert json.loads(capsys.readouterr().out)["scopes"]["appa"]["unhidden"] == 1
    c = store.connect(db)
    assert sup(c, ia) is None and sup(c, ha) is not None


def test_cli_all_scopes_needs_the_owner_token(tmp_path, monkeypatch, capsys):
    db = str(tmp_path / "m.db")
    seed_db(db, monkeypatch)
    with pytest.raises(SystemExit) as e:
        main(["--db", db, "dream", "unhide-lossy", "--dry-run"])
    assert "오너 토큰" in str(e.value)
    tok = tmp_path / "owner.token"
    tok.write_text("t" * 32, encoding="utf-8")
    os.chmod(tok, 0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(tok))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "t" * 32)
    assert main(["--db", db, "dream", "unhide-lossy", "--dry-run"]) == 0
    assert set(json.loads(capsys.readouterr().out)["scopes"]) == {"appa", "appb"}
