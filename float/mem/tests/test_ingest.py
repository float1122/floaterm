import json
import os

from memcore import ingest, store


def write(path, text):
    with open(path, "w", encoding="utf-8") as f:
        f.write(text)


def make_sources(tmp_path):
    inbox = tmp_path / "inbox.jsonl"
    rows = [
        {"ts": "2026-10-16T01:00:00.000Z", "message_id": 1, "text": "앱A 환율 결과 고쳐"},
        {"ts": "2026-10-16T01:02:00.000Z", "message_id": 2, "text": "절대 영어로 쓰지 마", "reply_text": "알았어 고칠게"},
        {"ts": "2026-10-16T03:00:00.000Z", "message_id": 3, "text": "게임A 맵2 어떻게 됐어"},
    ]
    write(inbox, "\n".join(json.dumps(r, ensure_ascii=False) for r in rows) + "\n")
    mem = tmp_path / "memory"
    mem.mkdir()
    write(mem / "feedback-x.md", "---\nname: x\ndescription: \"rule x\"\nmetadata:\n  type: feedback\n---\n\nbody x\n")
    write(mem / "MEMORY.md", "- index\n")
    morning = tmp_path / "morning.md"
    write(morning, "# m\n## 끝난 것\n- 앱A 배포 끝\n- 앱B 배포 끝\n")
    facts = tmp_path / "facts.md"
    write(facts, "## 1. 이력\n| 기간 | 회사 | 역할 |\n|---|---|---|\n| 2016 | ExampleCo | CEO |\n")
    persona = tmp_path / "persona.md"
    write(persona, "## 8. x\n- not me\n## 9. 규칙\n### 9-1. 제품\n1. 데모가 먼저 나와야 한다\n## 10. y\n- no\n")
    return {"telegram": str(inbox), "memory_dir": str(mem), "morning": str(morning),
            "owner_facts": str(facts), "owner_persona": str(persona), "memory_roots": [],
            "tg_access": str(tmp_path / "no-access.json")}  # never the real owner chat id


def test_ingest_counts_and_idempotent_rerun(tmp_path):
    c = store.connect(str(tmp_path / "mem.db"))
    assert oct(os.stat(tmp_path / "mem.db").st_mode & 0o777) == "0o600"
    src = make_sources(tmp_path)
    now = 1_900_000_000.0
    first = ingest.run(c, None, now=now, sources=src)
    # owner: 2 tg bundles + 1 fact + 1 persona rule; controller: feedback memo + 2 morning lines
    # (memory files are written by sessions, so never owner scope)
    assert first == {"owner": 4, "controller": 3}
    assert ingest.run(c, None, now=now, sources=src) == {}
    tg = c.execute("SELECT text FROM memories WHERE source='tg:1'").fetchone()["text"]
    assert "[오너] 앱A 환율 결과 고쳐" in tg and "[컨트롤러] 알았어 고칠게" in tg and "절대 영어" in tg
    assert c.execute("SELECT count(*) FROM memories WHERE text LIKE '%not me%'").fetchone()[0] == 0


def test_removed_lines_are_retired_and_open_bundle_waits(tmp_path):
    c = store.connect(":memory:")
    src = make_sources(tmp_path)
    ingest.run(c, None, now=1_900_000_000.0, sources=src)
    write(src["morning"], "# m\n## 끝난 것\n- 앱A 배포 끝\n")
    ingest.run(c, None, now=1_900_000_000.0, sources=src)
    live = [r[0] for r in c.execute("SELECT text FROM memories WHERE source LIKE 'morning%' AND superseded_by IS NULL")]
    assert live == ["끝난 것: 앱A 배포 끝"]

    c2 = store.connect(":memory:")
    # 'now' right after message 3: its bundle is still open and must not be stored yet
    from datetime import datetime
    now = datetime.fromisoformat("2026-10-16T03:01:00+00:00").timestamp()
    ingest.run(c2, None, now=now, sources=src)
    assert c2.execute("SELECT count(*) FROM memories WHERE source='tg:3'").fetchone()[0] == 0


def fm(name, desc, mtype, body):
    return "---\nname: %s\ndescription: %s\nmetadata:\n  type: %s\n---\n\n%s\n" % (name, desc, mtype, body)


def make_project_roots(tmp_path):
    """Two roots: ~/.claude/projects and a profile whose projects/ is a symlink to it (as on the Mac)."""
    root = tmp_path / "claude" / "projects"

    def project(folder, files):
        d = root / folder / "memory"
        d.mkdir(parents=True)
        for fname, text in files.items():
            write(d / fname, text)

    project("-Users-you-appa-main", {
        "academy-a.md": fm("academy-a", "앱E공부 감사 규칙", "feedback", "앱E공부 body"),
        "appa-x.md": fm("appa-x", "앱A 환율 규칙", "feedback", "앱A 환율 body"),
        "MEMORY.md": "- index\n"})
    project("-Users-you-shop", {
        "sm.md": fm("sm", "스마트스토어 규칙", "feedback", "same body"),
        "copy.md": fm("sm", "스마트스토어 규칙", "feedback", "same body")})  # same file, copied
    project("-Users-you-no-such-project", {"u.md": fm("u", "unmapped", "project", "unmapped body")})
    prof = tmp_path / "profiles" / "a3"
    prof.mkdir(parents=True)
    os.symlink(root, prof / "projects")
    return [str(root), str(prof / "projects")]


FOLDER_RULES = {"folders": [
    {"regex": "^-Users-you-appa-main$", "scope": "appafamily"},
    {"regex": "^-Users-you-shop$", "scope": "shop"}]}


def test_project_memories_map_by_folder_once_per_realpath_and_dedupe_content(tmp_path):
    roots = make_project_roots(tmp_path)
    rules = tmp_path / "memory-folder-scopes.json"
    write(rules, json.dumps(FOLDER_RULES))
    items, skipped = ingest.project_memory_items(roots, ingest.load_folder_rules(str(rules)), None)
    by_src = {it.source: it for it in items}
    # profile symlink must not double the folder; MEMORY.md is never ingested
    assert len([s for s in by_src if "academy-a" in s]) == 1
    assert not any("MEMORY" in s for s in by_src)
    assert by_src["memory-file:-Users-you-appa-main:academy-a.md"].project == "appe"
    assert by_src["memory-file:-Users-you-appa-main:appa-x.md"].project == "appa"
    assert by_src["memory-file:-Users-you-shop:sm.md"].scope == "shop"
    assert skipped == ["-Users-you-no-such-project"]
    # two files with identical text in the same scope collapse to one memory
    same = [it for it in items if it.text.endswith("same body")]
    kept = ingest.dedupe_memory_items(same)
    assert len(same) == 2 and len(kept) == 1 and kept[0].scope == "shop"


def test_run_ingests_project_memories_idempotently(tmp_path):
    c = store.connect(":memory:")
    src = make_sources(tmp_path)
    roots = make_project_roots(tmp_path)
    rules = tmp_path / "memory-folder-scopes.json"
    write(rules, json.dumps(FOLDER_RULES))
    src.update({"memory_roots": roots, "folder_rules": str(rules)})
    now = 1_900_000_000.0
    first = ingest.run(c, None, now=now, sources=src)
    assert first["appafamily"] == 2 and first["shop"] == 1
    assert ingest.run(c, None, now=now, sources=src) == {}
    # a deleted project file retires its row
    os.remove(os.path.join(roots[0], "-Users-you-appa-main", "memory", "appa-x.md"))
    ingest.run(c, None, now=now, sources=src)
    live = [r[0] for r in c.execute("SELECT text FROM memories WHERE scope='appafamily' AND superseded_by IS NULL")]
    assert len(live) == 1 and "앱E공부" in live[0]


def test_no_built_in_memory_folder_maps_to_owner_scope():
    # Any session can write its own memory folder, so none may promote into the owner scope.
    import json
    import pathlib
    rules = json.loads((pathlib.Path(__file__).parent.parent / "memory-folder-scopes.json").read_text())
    assert all(rule["scope"] != "owner" for rule in rules["folders"])
