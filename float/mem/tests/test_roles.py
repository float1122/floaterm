from memcore import roles as roles_mod


def r():
    return roles_mod.load()


def test_preset_wins_for_shared_cwd():
    # 앱A/앱B/앱E공부 presets all run in ~/appa-main
    assert r().resolve(preset="앱B", cwd="/Users/you/appa-main") == "appb"
    assert r().resolve(preset="앱E공부", cwd="/Users/you/appa-main") == "appe"
    assert r().resolve(cwd="/Users/you/appa-main/api") == "appa"


def test_volatile_session_names_map_to_fixed_roles():
    for name in ("control-room-54", "control-room-f6", "control-room-d3"):
        assert r().resolve(session_name=name) == "controller"
    assert r().resolve(session_name="appa-main-c2") == "appa"
    assert r().resolve(session_name="앱A 지표 조사") == "appa"
    assert r().resolve(cwd="/Users/you/game-a/Assets") == "gamea"
    assert r().resolve(cwd="/Users/you/ad-studio/projects") == "ad"


def test_aliases_and_labels():
    assert r().from_alias("앱A세션") == "appa"
    assert r().from_alias("컨트롤러") == "controller"
    assert r().label("appb") == "앱B"


def test_message_header_parsing():
    f, t, body = roles_mod.parse_header("[앱A세션 → 컨트롤러] 배포 끝", r())
    assert (f, t, body) == ("appa", "controller", "배포 끝")
    f, t, body = roles_mod.parse_header("[control-room-54 → appa-main-c2] 확인해", r())
    assert (f, t) == ("controller", "appa")
    assert roles_mod.parse_header("평문", r()) == (None, None, "평문")


def test_presets_are_scopes_and_new_presets_get_their_own(tmp_path):
    import json
    from memcore.roles import Roles, scope_key_for
    f = tmp_path / "scopes.json"
    f.write_text(json.dumps({"presets": {"앱A": "appa", "앱B": "appb", "sideproj": "sideproj",
                                         "새 프리셋": scope_key_for("새 프리셋", set()), "bad": "Owner!"}},
                            ensure_ascii=False), encoding="utf-8")
    r = Roles(scopes_file=str(f))
    assert r.resolve(preset="앱B", cwd="/Users/x/appa-main") == "appb"
    assert r.resolve(preset="sideproj") == "sideproj" and r.label("sideproj") == "sideproj"
    key = r.resolve(preset="새 프리셋")
    assert key == "p8e656d72dc"
    assert r.label(key) == "새 프리셋" and r.from_alias("새 프리셋") == key
    assert r.label("appa") == "앱A" and r.from_alias("앱B세션") == "appb"
    assert r.resolve(preset="bad") is None          # invalid keys are ignored
    assert r.resolve(preset="없는 프리셋", cwd="/Users/x/game-a") == "gamea"  # fallback table


def test_scope_key_rule_matches_swift():
    from memcore.roles import scope_key_for
    assert scope_key_for("sideproj", set()) == "sideproj"
    assert scope_key_for("Float IDE 2", set()) == "floatide2"
    assert scope_key_for("sideproj", {"sideproj"}).startswith("p")
    assert scope_key_for("owner", set()).startswith("p")
    assert scope_key_for("새 프리셋", set()) == "p" + __import__("hashlib").sha256("새 프리셋".encode()).hexdigest()[:10]
