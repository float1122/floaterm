from memcore import roles as roles_mod
from memcore.backfill import decide_role, folder_scope


def test_folder_table_maps_single_role_folders():
    assert folder_scope("-Users-you-control-room") == "controller"
    assert folder_scope("-Users-you-ad-studio") == "ad"
    assert folder_scope("-Users-you-game-a") == "gamea"
    assert folder_scope("-Users-you-shop--claude-worktrees-agent-x") == "shop"
    assert folder_scope("-Users-you-unlisted") is None


def test_split_appa_folder_uses_title_then_content_else_unknown_appa():
    roles = roles_mod.load()
    folder = "-Users-you-appa-main-7cff643d-scratchpad-x"
    assert decide_role(roles, "앱B 결제 작업", "/x", folder, "아무말")[0] == "appb"
    assert decide_role(roles, None, "/x", folder, "앱E공부 강의 정리해줘")[0] == "appe"
    assert decide_role(roles, None, "/x", folder, "뭔가 얘기")[0] == "unknown-appa"


def test_folder_outside_table_falls_back_to_cwd_rules():
    roles = roles_mod.load()
    assert decide_role(roles, None, "/Users/you/control-room/vendor/ghostty", "-x", "")[0] == "controller"
    assert decide_role(roles, None, None, "-Users-you-some-library", "")[0] == "unknown"
