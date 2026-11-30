import json

from memcore import store
from memcore.store import recall_scopes


def _seed():
    c = store.connect(":memory:")
    store.add(c, scope="owner", source="tg:1", text="오너 전용 기억 환율", kind="fact")
    store.add(c, scope="appa", source="pane:appa:1", text="앱A 기억 환율 통계", kind="fact")
    store.add(c, scope="controller", source="pane:controller:1", text="컨트롤러 기억 환율", kind="fact")
    return c


def test_owner_rows_go_only_to_the_owner_recipient_scope():
    c = _seed()
    ctrl = store.recall(c, "controller", "환율", k=20)
    appa = store.recall(c, "appa", "환율", k=20)
    assert "오너 전용 기억" in ctrl
    assert "오너 전용 기억" not in appa
    assert "앱A 기억" in appa and "컨트롤러 기억" not in appa


def test_recipients_come_from_config_not_code(tmp_path, monkeypatch):
    cfg = tmp_path / "recall-scopes.json"
    cfg.write_text(json.dumps({"owner_recipients": ["appa"]}), encoding="utf-8")
    monkeypatch.setattr(store, "RECALL_SCOPES", str(cfg))
    assert recall_scopes("appa") == ["appa", "owner"]
    assert recall_scopes("controller") == ["controller"]


def test_missing_recall_scopes_file_withholds_owner_rows(monkeypatch, tmp_path):
    from memcore import store
    monkeypatch.setattr(store, "RECALL_SCOPES", str(tmp_path / "absent.json"))
    assert store.recall_scopes("controller") == ["controller"]


def test_shared_scope_is_read_by_every_member_and_nobody_else(tmp_path, monkeypatch):
    cfg = tmp_path / "recall-scopes.json"
    cfg.write_text(json.dumps({"owner_recipients": ["controller"],
                               "shared_scopes": {"appafamily": ["appa", "appb", "appe"]}}), encoding="utf-8")
    monkeypatch.setattr(store, "RECALL_SCOPES", str(cfg))
    assert recall_scopes("appb") == ["appb", "appafamily"]
    assert recall_scopes("appe") == ["appe", "appafamily"]
    assert recall_scopes("controller") == ["controller", "owner"]
    assert recall_scopes("ad") == ["ad"]
