"""CLI for the scope-bound full-dream snapshot and packet workflow."""
import json
import os

from . import dream_full, dream_session
from .cli import _out, caller_role, owner_token_ok
from .cli_dream import _own_dream_scope


def _scope(roles, given):
    caller = caller_role(roles)
    if caller == "controller" or (caller is None and owner_token_ok()):
        if not given:
            raise SystemExit("mem dream full: --scope 가 필요해")
        return _own_dream_scope(roles, None, given)
    if caller is None:
        raise SystemExit("mem dream full: 패널 밖에서는 오너 토큰이 필요해")
    return _own_dream_scope(roles, caller, given)


def cmd_dream_full(args, conn, roles):
    if args.full_action is None:
        raise SystemExit("mem dream full: plan | prepare | apply | status | verify")
    scope = _scope(roles, args.scope)
    action = args.full_action
    if action == "plan":
        out = dream_full.plan(conn, scope)
    elif action == "status":
        out = dream_full.status(conn, scope, args.run)
    elif action == "verify":
        if args.run is None:
            raise SystemExit("mem dream full verify: --run 번호가 필요해")
        out = dream_full.verify(conn, scope, args.run)
    elif action == "prepare":
        try:
            base = dream_session.packet_dir(os.path.dirname(os.path.abspath(args.db)))
            out = dream_full.prepare(conn, scope, reply_dir=base)
        except (OSError, ValueError):
            out = {"ok": False, "error": "packet_file"}
        if out.get("packet") is not None:
            out = {k: out[k] for k in ("packet", "run", "seq", "path", "rows", "chars")}
    else:
        if args.packet is None:
            raise SystemExit("mem dream full apply: --packet 번호가 필요해")
        base = dream_session.packet_dir(os.path.dirname(os.path.abspath(args.db)))
        out = dream_full.summary(dream_full.apply_file(conn, scope, base, args.packet))
    _out(json.dumps(out, ensure_ascii=False))
    if out.get("ok") is False:
        raise SystemExit(1)
