import os
import sys

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.environ["MEM_OFFLINE"] = "1"

PRIVATE_FIXTURES = os.path.expanduser("~/control-room/research/mem/fixtures")
os.environ.pop("FLOATTERM_PANE_ID", None)  # tests run inside FloatTerm panes
os.environ["MEM_ALLOW_TEST_OVERRIDES"] = "1"
os.environ.pop("MEM_OWNER_TOKEN", None)
os.environ["MEM_OWNER_TOKEN_FILE"] = "/nonexistent/owner.token"
os.environ["MEM_CONFIG"] = "/nonexistent/mem-config.json"  # owner defaults
os.environ["MEM_SCOPES"] = "/nonexistent/scopes.json"  # bundled default mapping
os.environ["MEM_TIERS"] = "/nonexistent/tiers.json"  # never reach the real cold tier from tests
os.environ["MEM_DREAM_LOG"] = "/nonexistent/dream.log"
# a pane's own settings must not leak in: the compact line caps memory budgets, the tagger host is the pane's
for _name in ("CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "MEM_TAGGER_URL", "MEM_TAGGER_KEY_FILE"):
    os.environ.pop(_name, None)
