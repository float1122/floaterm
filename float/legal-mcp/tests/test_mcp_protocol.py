"""MCP stdio protocol end-to-end: spawn the server as a subprocess and talk newline-delimited JSON-RPC.
No network: LAW_OC is absent (or calls are rejected by the input guard before any request)."""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from tests.helpers import AT, FAKE_KEY, env_without_key, log_tmpdir

ROOT = Path(__file__).resolve().parent.parent


def run_session(messages, env, argv=None):
    """Send raw lines (str) or dicts; return (responses, stderr)."""
    lines = []
    for m in messages:
        lines.append(m if isinstance(m, str) else json.dumps(m, ensure_ascii=False))
    proc = subprocess.run(
        argv or [sys.executable, "-m", "legal_mcp"],
        input="\n".join(lines) + "\n",
        capture_output=True, text=True, cwd=str(ROOT) if argv is None else tempfile.gettempdir(),
        env=env, timeout=30,
    )
    out = [json.loads(line) for line in proc.stdout.splitlines() if line.strip()]
    return out, proc.stdout, proc.stderr, proc.returncode


INIT = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                   "clientInfo": {"name": "test", "version": "0"}}}
INITIALIZED = {"jsonrpc": "2.0", "method": "notifications/initialized"}


class ProtocolTest(unittest.TestCase):
    def setUp(self):
        self.tmp = log_tmpdir()
        self.env = env_without_key()
        self.env["LEGAL_MCP_LOG_DIR"] = self.tmp.name

    def tearDown(self):
        self.tmp.cleanup()

    def test_initialize_list_call_without_key(self):
        msgs = [
            INIT, INITIALIZED,
            {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
             "params": {"name": "law_article", "arguments": {"law": "소득세법", "article": "제128조"}}},
            {"jsonrpc": "2.0", "id": 4, "method": "ping"},
        ]
        out, stdout, stderr, code = run_session(msgs, self.env)
        self.assertEqual(code, 0, stderr)
        self.assertEqual([r["id"] for r in out], [1, 2, 3, 4])  # notification got no reply
        init = out[0]["result"]
        self.assertEqual(init["protocolVersion"], "2025-06-18")
        self.assertIn("tools", init["capabilities"])
        self.assertIn("name", init["serverInfo"])

        tools = out[1]["result"]["tools"]
        self.assertEqual(sorted(t["name"] for t in tools),
                         sorted(["law_search", "law_article", "law_history",
                                 "case_search", "case_text", "decision_text",
                                 "admrul_search", "admrul_text", "case_lookup", "law_find"]))
        for t in tools:
            self.assertEqual(t["inputSchema"]["type"], "object")
            self.assertTrue(t.get("annotations", {}).get("readOnlyHint"))

        call = out[2]["result"]
        self.assertTrue(call["isError"])
        self.assertIn("LAW_OC", call["content"][0]["text"])
        self.assertEqual(out[3]["result"], {})

    def test_jsonrpc_errors(self):
        msgs = [
            "{not json",
            INIT,
            {"jsonrpc": "2.0", "id": 5, "method": "no/such"},
            {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "rm_rf", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": "bad"},
            [{"jsonrpc": "2.0", "id": 8, "method": "ping"}],
            {"jsonrpc": "1.0", "id": 9, "method": "ping"},
        ]
        out, stdout, stderr, code = run_session(msgs, self.env)
        self.assertEqual(code, 0, stderr)
        by_id = {r.get("id"): r for r in out}
        self.assertEqual(out[0]["error"]["code"], -32700)
        self.assertIsNone(out[0]["id"])
        self.assertEqual(by_id[5]["error"]["code"], -32601)
        self.assertEqual(by_id[6]["error"]["code"], -32602)
        self.assertEqual(by_id[7]["error"]["code"], -32602)
        self.assertEqual(by_id[9]["error"]["code"], -32600)
        self.assertTrue(any(r.get("error", {}).get("code") == -32600 and r.get("id") is None for r in out))

    def test_script_entry_point_from_other_cwd(self):
        out, _, stderr, code = run_session([INIT, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}], self.env,
                                           argv=[sys.executable, str(ROOT / "run_server.py")])
        self.assertEqual(code, 0, stderr)
        self.assertEqual(len(out[1]["result"]["tools"]), 10)

    def test_stdout_is_protocol_only_and_key_never_printed(self):
        env = dict(self.env)
        env["LAW_OC"] = FAKE_KEY
        msgs = [
            INIT, INITIALIZED,
            # Guard rejects these before any network request.
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
             "params": {"name": "case_search", "arguments": {"keywords": f"someone{AT}example.com"}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call",
             "params": {"name": "decision_text", "arguments": {"domain": "nope", "id": "1"}}},
        ]
        out, stdout, stderr, code = run_session(msgs, env)
        self.assertEqual(code, 0, stderr)
        self.assertTrue(out[1]["result"]["isError"])
        self.assertTrue(out[2]["result"]["isError"])
        for line in stdout.splitlines():
            json.loads(line)  # every stdout line is JSON-RPC
        logs = "".join(p.read_text(encoding="utf-8") for p in Path(self.tmp.name).glob("*"))
        for blob in (stdout, stderr, logs):
            self.assertNotIn(FAKE_KEY, blob)


class RobustnessTest(unittest.TestCase):
    """Malformed stdin lines must never kill the server (security review MEDIUM-1)."""

    def test_bad_lines_do_not_crash(self):
        with log_tmpdir() as d:
            env = env_without_key()
            env["LEGAL_MCP_LOG_DIR"] = d
            msgs = [
                '{"jsonrpc":"2.0","id":"\\ud800","method":"ping"}',          # lone surrogate id
                "[" * 100000,                                                 # deep nesting
                '{"jsonrpc":"2.0","id":' + "9" * 5000 + ',"method":"ping"}',  # huge int
                '{"jsonrpc":"2.0","id":{"a":1},"method":"ping"}',             # non-scalar id
                '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"\\ud800x"}}',
                {"jsonrpc": "2.0", "id": 99, "method": "ping"},
            ]
            out, stdout, stderr, code = run_session(msgs, env)
        self.assertEqual(code, 0, stderr)
        stdout.encode("ascii")  # protocol output is ASCII-only JSON
        self.assertEqual(out[-1], {"jsonrpc": "2.0", "id": 99, "result": {}})
        self.assertEqual(len(out), 6)  # every line answered, server still alive
        self.assertEqual(out[0]["result"], {})  # odd-but-valid id is echoed (escaped)
        # deep nesting, dict id, unknown tool -> errors. The 5000-digit id is an error on 3.11+
        # (int digit limit) and a valid ping on 3.9/3.10; either is fine as long as we survive.
        for i in (1, 3, 4):
            self.assertIn("error", out[i])

    def test_invalid_utf8_on_stdin(self):
        env = env_without_key()
        proc = subprocess.run([sys.executable, "-m", "legal_mcp"],
                              input=b"\xff\xfe garbage\n" + json.dumps({"jsonrpc": "2.0", "id": 1, "method": "ping"}).encode() + b"\n",
                              capture_output=True, cwd=str(ROOT), env=env, timeout=30)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        lines = [json.loads(x) for x in proc.stdout.decode().splitlines()]
        self.assertEqual(lines[-1]["result"], {})


if __name__ == "__main__":
    unittest.main()
