import io
import json
import sys

from memcore import cli, notes, store

PANE = "11111111-2222-3333-4444-555555555555"


def db():
    return store.connect(":memory:")


def put(c, slot, key, value, **kw):
    return notes.set_note(c, slot=slot, pane_id=kw.pop("pane", PANE), scope=kw.pop("scope", "floatterm"),
                          key=key, value=value, **kw)


def test_set_adds_then_rewrites_the_same_key():
    c = db()
    assert put(c, "task", "남은단계", "B 빌드", source="msg 1001", now="2026-10-27T03:40:00+09:00") == "added"
    assert put(c, "task", " 남은단계 ", "B 빌드 → main ff", now="2026-10-27T03:50:00+09:00") == "updated"
    rows = notes.list_notes(c, slot="task", owner=PANE)
    assert [(r["key"], r["value"], r["source"]) for r in rows] == [("남은단계", "B 빌드 → main ff", "msg 1001")]
    assert rows[0]["created_at"] == "2026-10-27T03:40:00+09:00" and rows[0]["updated_at"].endswith("03:50:00+09:00")


def test_task_is_per_pane_and_carry_is_per_role():
    c = db()
    put(c, "task", "k", "mine")
    put(c, "task", "k", "other pane", pane="99999999-2222-3333-4444-555555555555")
    put(c, "carry", "repo", "vendor/ghostty", pane="99999999-2222-3333-4444-555555555555")
    assert [r["value"] for r in notes.list_notes(c, slot="task", owner=PANE)] == ["mine"]
    # Another pane of the same role sees and can rewrite the carry note.
    assert [r["value"] for r in notes.list_notes(c, slot="carry", owner="floatterm")] == ["vendor/ghostty"]
    assert notes.delete_note(c, slot="carry", pane_id=PANE, scope="floatterm", key="repo")
    assert not notes.delete_note(c, slot="carry", pane_id=PANE, scope="floatterm", key="repo")


def test_secrets_are_refused_not_stored():
    c = db()
    for value in ("TOSS_SECRET=live_sk_abcdef1234567890", "비밀번호는 hunter2hunter", "ghp_" + "a" * 30,
                  "Bearer abcdefghijklmnop1234"):
        try:
            put(c, "carry", "x", value)
            raise AssertionError("stored: " + value)
        except notes.NoteError as e:
            assert "비밀값" in str(e)
    try:
        put(c, "task", "login", "toss uses dummy-pw-123 here", secrets=["dummy-pw-123"])
        raise AssertionError("stored a filled secret")
    except notes.NoteError:
        pass
    assert notes.list_all(c) == []


def test_everyday_notes_pass_and_refusals_say_why():
    c = db()
    # Plain work notes: short SHAs, file names, account names, the word 토큰, a short filled value (a carrier).
    for value in ("73edf3d1e 적용 뒤 자동 이동을 메뉴 값으로 꺼 둠. a3으로 옮기는 예약은 취소",
                  "a3 토큰 저장됨, pins.json 의 a2 는 00000000-0000-4000-8000-000000000001 전용",
                  "commit 8dd838911 16e5e9ee7, XY 회선", "full sha 3418b0ec2d4f6a8b0c1e3f5a7b9d1f3e5a7c9e1b"):
        put(c, "task", "k", value, secrets=["XY", "4821"])
    # A short filled PIN standing on its own is still refused.
    try:
        put(c, "task", "pin", "door code 4821 works", secrets=["4821"])
        raise AssertionError("stored a short filled secret")
    except notes.NoteError as e:
        assert "채운 비밀값" in str(e)
    for value, part in (("set FLOAT_SECRET=abcd1234efgh", "KEY=값"), ("key aB3dE5gH7jK9mN1pQ3sT5vX7zA9cE1gI3", "긴 키"),
                        ("ghp_" + "a" * 30, "GitHub")):
        try:
            put(c, "carry", "x", value)
            raise AssertionError("stored: " + value)
        except notes.NoteError as e:
            assert part in str(e) and "abcd1234efgh" not in str(e)


def test_limits_and_sizes():
    c = db()
    for i in range(notes.LIMITS["task"]):
        put(c, "task", "k%d" % i, "v")
    try:
        put(c, "task", "one more", "v")
        raise AssertionError("over the limit")
    except notes.NoteError as e:
        assert "가득" in str(e)
    put(c, "task", "k0", "rewrite still works")
    for key, value in (("", "v"), ("k" * 61, "v"), ("ok", ""), ("ok", "v" * 501)):
        try:
            put(c, "carry", key, value)
            raise AssertionError("accepted %r" % key)
        except notes.NoteError:
            pass
    try:
        put(c, "other", "k", "v")
        raise AssertionError("bad slot")
    except notes.NoteError:
        pass


def test_render_lists_task_then_carry_newest_first_and_caps():
    c = db()
    put(c, "task", "old", "first", now="2026-10-27T01:00:00+09:00")
    put(c, "task", "new", "second", source="msg 1002", now="2026-10-27T02:00:00+09:00")
    put(c, "carry", "repo", "vendor/ghostty-secret-url", now="2026-10-27T02:00:00+09:00")
    import datetime as dt
    at = dt.datetime.fromisoformat("2026-10-27T03:00:00+09:00")  # task notes show only while fresh (48h)
    text = notes.render(c, pane_id=PANE, scope="floatterm", label="Floaterm 브라우저", now=at)
    lines = text.splitlines()
    assert lines[0].startswith("[끝낼 때까지 꼭 기억 — 이 패널]")
    assert lines[1] == "- new: second (msg 1002 · 10/27 02:00)"
    assert lines[2] == "- old: first (10/27 01:00)"
    assert lines[4].startswith("[다음에도 가져갈 기억 — Floaterm 브라우저]")
    assert notes.render(c, pane_id="", scope="") == ""
    for i in range(10):
        put(c, "carry", "big%d" % i, "x" * 400)
    capped = notes.render(c, pane_id="", scope="floatterm").splitlines()
    assert capped[-1].startswith("… +") and len("\n".join(capped)) < notes.RENDER_MAX + 200


def run_cli(argv, stdin=""):
    out, old_in, old_out = io.StringIO(), sys.stdin, sys.stdout
    sys.stdin, sys.stdout = io.StringIO(stdin), out
    try:
        cli.main(argv)
    finally:
        sys.stdin, sys.stdout = old_in, old_out
    return out.getvalue()


def owner_token(tmp_path, monkeypatch):
    token = tmp_path / "owner.token"
    token.write_text("t" * 32)
    token.chmod(0o600)
    monkeypatch.setenv("MEM_OWNER_TOKEN_FILE", str(token))
    monkeypatch.setenv("MEM_OWNER_TOKEN", "t" * 32)


def test_without_a_pane_only_floatterm_may_call(tmp_path, monkeypatch):
    path = str(tmp_path / "mem.db")
    refused = json.loads(run_cli(["--db", path, "note", "list-all"]))
    assert refused["ok"] is False
    owner_token(tmp_path, monkeypatch)
    assert json.loads(run_cli(["--db", path, "note", "list-all"]))["ok"] is True


def test_cli_round_trip_reads_values_from_stdin(tmp_path, monkeypatch):
    owner_token(tmp_path, monkeypatch)
    path = str(tmp_path / "mem.db")
    base = ["--db", path, "note"]
    ok = json.loads(run_cli(base + ["set", "--pane", PANE, "--scope", "floatterm"],
                            json.dumps({"slot": "task", "key": "약속", "value": "06:00 적용 뒤 확인", "source": "msg 1001"})))
    assert ok == {"ok": True, "result": "added", "scope": "floatterm"}
    refused = json.loads(run_cli(base + ["set", "--pane", PANE, "--scope", "floatterm"],
                                 json.dumps({"slot": "carry", "key": "k", "value": "PASSWORD=abcd1234"})))
    assert refused["ok"] is False and "비밀값" in refused["error"]
    listed = json.loads(run_cli(base + ["list", "--pane", PANE, "--scope", "floatterm"]))
    assert [n["key"] for n in listed["task"]] == ["약속"] and listed["carry"] == []
    assert "- 약속: 06:00 적용 뒤 확인" in run_cli(base + ["render", "--pane", PANE, "--scope", "floatterm"])
    gone = json.loads(run_cli(base + ["delete", "--pane", PANE, "--scope", "floatterm"], json.dumps({"slot": "task", "key": "약속"})))
    assert gone["result"] == "deleted"
    assert json.loads(run_cli(base + ["list-all"]))["notes"] == []


def test_inside_a_pane_only_its_own_notes(tmp_path, monkeypatch):
    path = str(tmp_path / "mem.db")
    panes = tmp_path / "panes"
    panes.mkdir()
    other = "99999999-2222-3333-4444-555555555555"
    (panes / PANE).write_text("floatterm\n")
    (panes / other).write_text("controller\n")
    monkeypatch.setenv("MEM_PANES_DIR", str(panes))
    c = store.connect(path)
    notes.set_note(c, slot="task", pane_id=other, scope="controller", key="ctl", value="controller task")
    c.close()
    base = ["--db", path, "note"]
    monkeypatch.setenv("FLOATTERM_PANE_ID", PANE)
    # Arguments naming another pane or role are ignored inside a pane.
    run_cli(base + ["set", "--pane", other, "--scope", "controller"], json.dumps({"slot": "task", "key": "k", "value": "v"}))
    listed = json.loads(run_cli(base + ["list", "--pane", other, "--scope", "controller"]))
    assert listed["scope"] == "floatterm" and [n["key"] for n in listed["task"]] == ["k"]
    assert "controller task" not in run_cli(base + ["render", "--pane", other, "--scope", "controller"])
    assert json.loads(run_cli(base + ["list-all"]))["ok"] is False
    monkeypatch.setenv("FLOATTERM_PANE_ID", other)
    assert len(json.loads(run_cli(base + ["list-all"]))["notes"]) == 2
