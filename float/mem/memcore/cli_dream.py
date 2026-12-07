"""`mem dream prepare | apply | pending | runs | retry`: a session's own Haiku subagent tidies its scope (no API key,
no cost). Split out of cli.py (800-line cap)."""
import json
import os
import sys
from typing import Optional

from . import config, dream_session
from .cli import _dream_status, _out, _role, caller_role, owner_token_ok


def _own_dream_scope(roles, caller: Optional[str], given: Optional[str]) -> str:
    """Session subagent dream: a pane works on its own role's scope only; FloatTerm (no pane) names one."""
    scope = _role(roles, given)
    if caller == "peer":
        raise SystemExit("mem dream: 이 패널은 역할이 없어 꿈을 못 꿔")
    if caller is not None:
        if scope and scope != caller:
            raise SystemExit("mem dream: 세션은 자기 scope(%s)만 정리해" % caller)
        scope = caller
    if not scope or scope not in roles.by_key or scope in ("owner", "peer"):
        raise SystemExit("mem dream: unknown scope %r (known session roles only)" % scope)
    return scope


def _retry_hint(packet: int) -> str:
    return " · to retry: mem dream retry --packet %d, then call Agent again with the same packet path" % packet


def _write_packet(conn, base: str, out: dict, name: str) -> str:
    # Share the write lock with full prepare and apply so pruning sees the committed state.
    with conn:
        conn.execute("BEGIN IMMEDIATE")
        preserve = frozenset()
        if dream_session._has_kind(conn) and conn.execute(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='dream_full_chunks'"
        ).fetchone():
            preserve = frozenset("%d-%s" % (r[0], r[1]) for r in conn.execute(
                "SELECT id, nonce FROM dream_packets WHERE kind='full' AND applied_ts IS NULL "
                "AND EXISTS (SELECT 1 FROM dream_full_chunks c WHERE c.packet_id=dream_packets.id "
                "AND c.status IN ('prepared', 'failed'))"
            ))
        return dream_session.write_packet(base, out["packet"], out["text"], name, nonce=out["nonce"],
                                          preserve=preserve)


def _prepare(args, conn, scope: str, cfg: dict, base: str) -> None:
    out = dream_session.prepare(conn, scope, max_chars=cfg["dream_packet_chars"], max_rows=cfg["dream_packet_rows"],
                                reply_dir=base if args.out is not None else None)
    if not out["packet"]:
        _out("No memories to dream (%s, %d). apply 禁, stop here." % (scope, out["rows"]))
        return
    _dream_status("꿈꾸는중... (%s · 꾸러미 #%d · 기억 %d개 · %d자)" % (scope, out["packet"], out["rows"], out["chars"]))
    if args.out is None:
        _out(out["text"])
        return
    try:
        path = _write_packet(conn, base, out, args.out)
    except (ValueError, OSError) as exc:
        raise SystemExit("mem dream prepare: %s" % exc)
    # path + id only: the session hands the path to the dream-haiku agent and never reads the packet itself
    _out(json.dumps({"packet": out["packet"], "path": path, "rows": out["rows"]}, ensure_ascii=False))


def _apply(args, conn, scope: str, base: str) -> None:
    meta = dream_session.packet_meta(conn, args.packet) if args.packet is not None else None
    if args.packet is not None:
        # The agent wrote its JSON to reply-<packet>-<nonce>.json; mem reads it here so the session never sees it.
        try:
            if not meta:
                raise ValueError("no packet")
            raw = dream_session.read_reply(base, args.packet, meta[0], meta[1])
        except (ValueError, OSError):
            raise SystemExit("mem dream apply: 꾸러미 #%d 답 파일이 없거나 이상해" % args.packet
                             + (_retry_hint(args.packet) if meta else ""))
    else:
        raw = sys.stdin.read()
    reply = dream_session.parse_reply(raw)
    if args.packet is not None and isinstance(reply, dict) and reply.get("packet") != args.packet:
        reply = None  # the reply file must answer the packet it is named after
    out = dream_session.apply(conn, scope, reply, raw=raw)
    line = dream_session.summary(out)
    _dream_status("%s (%s · 바뀐 id %s)" % (line, scope, out.get("changed", [])))
    if out.get("ok") and args.packet is not None:
        dream_session.remove_packet_files(base, args.packet, meta[0])  # this run's own packet and reply files
    if not out.get("ok") and args.packet is not None:
        line += _retry_hint(args.packet)
    _out(json.dumps(out, ensure_ascii=False) if args.json else line)
    if not out.get("ok"):
        raise SystemExit(1)


def _retry(args, conn, scope: str, base: str) -> None:
    if args.packet is None:
        raise SystemExit("mem dream retry: --packet 번호가 필요해")
    try:
        out = dream_session.retry(conn, scope, base, args.packet)
    except ValueError as exc:
        raise SystemExit("mem dream retry: %s" % exc)
    _dream_status("꿈 다시 (%s · 꾸러미 #%d · 옛 답 %s)" % (scope, args.packet, "치움" if out["archived"] else "없음"))
    _out(json.dumps(out, ensure_ascii=False))


def _unhide_lossy(args, conn, roles) -> None:
    """A pane repairs its own scope only; all scopes (no --scope outside a pane) need FloatTerm's owner token."""
    from . import dream_repair
    caller = caller_role(roles)
    if caller is None and not args.scope:
        if not owner_token_ok():
            raise SystemExit("mem dream unhide-lossy: 모든 scope는 Floaterm(오너 토큰)만 돼. --scope 하나를 줘")
        scopes = None
    else:
        scopes = [_own_dream_scope(roles, caller, args.scope)]
    out = dream_repair.unhide_lossy(conn, scopes, dry_run=args.dry_run)
    _out(json.dumps({"dry_run": bool(args.dry_run), "scopes": out}, ensure_ascii=False))


def cmd_dream_session(args, conn, roles):
    """prepare | apply | pending | runs | retry | unhide-lossy."""
    if args.action == "full":
        from .cli_dream_full import cmd_dream_full
        return cmd_dream_full(args, conn, roles)
    if getattr(args, "full_action", None) is not None or getattr(args, "run", None) is not None:
        raise SystemExit("mem dream: plan | prepare | apply | status | verify with mem dream full")
    if args.action == "unhide-lossy":
        _unhide_lossy(args, conn, roles)
        return
    if args.action == "runs":  # cost log: scope, ids in, ids changed, packet/reply size per run
        _out(json.dumps(dream_session.recent_runs(conn), ensure_ascii=False))
        return
    scope = _own_dream_scope(roles, caller_role(roles), args.scope)
    cfg = config.load()
    if args.action == "pending":
        _out(json.dumps({"scope": scope, "pending": dream_session.pending(conn, scope), "exact": True,
                         "on": bool(cfg["dream_subagent"]), "min_new": cfg["dream_min_new"],
                         "stamina_rows": cfg["dream_stamina_rows"], "stamina_packets": cfg["dream_stamina_packets"]}))
        return
    if not cfg["dream_subagent"]:
        raise SystemExit("mem dream: 서브에이전트 꿈이 꺼져 있어 (dream_subagent=0)")
    base = dream_session.packet_dir(os.path.dirname(os.path.abspath(args.db)))
    if args.action == "prepare":
        _prepare(args, conn, scope, cfg, base)
    elif args.action == "retry":
        _retry(args, conn, scope, base)
    else:
        _apply(args, conn, scope, base)
