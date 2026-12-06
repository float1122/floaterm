# Free pipeline (free-llm-harness)

Claude Code that runs on free LLM tiers only, for new projects and small fixes.
Jobs come from the Floaterm controller pane only; the free session reports to
`mailbox/to-control-room.md` and its pane output.

> Free tiers change often and some providers train on prompts (see `config/providers.yaml`,
> `trains_on_prompts`). Never send secrets, customer data or private code you cannot share.
> Each provider's terms are yours to follow.

```
Claude Code (isolated HOME, 6 tools)  --Anthropic /v1/messages-->  FreeLLMAPI on 127.0.0.1:3001
   start-free-claude.sh                                              priority chain, 429 failover,
                                                                     per-key ledger in SQLite
                                         --> Google AI Studio free tier / Kilo anonymous / Cloudflare Workers AI
```

## Commands

| what | command |
|---|---|
| one-time setup | `bin/setup.sh` |
| start / stop the endpoint | `bin/flh start` / `bin/flh stop` (Anthropic + OpenAI API at `http://127.0.0.1:3001`) |
| quota left, resets, order | `bin/flh status` (`--json` for machines) |
| free Claude Code, interactive | `./start-free-claude.sh ~/sample-game` |
| free session in screen (controller can restart / type) | `bin/free-session.sh start\|restart\|stop\|status\|attach REPO`, `bin/free-session.sh send REPO "one line"` (GNU screen `free-<repo-id>`; owner views it with `attach`) |
| free Claude Code, headless | `./start-free-claude.sh ~/sample-game -p "task" --max-turns 30` |
| headless step with a cost log | `.venv/bin/python -m harness.joblog REPO STEP "task"` (`--type "bug fix"` etc. required; logs to `logs/<repo>/`: run-log.md with real test reruns from `config/test-commands.yaml`, verify.log, answers/) |
| tool-calling test per model | `bin/flh tooltest [MODEL...]` -> `logs/tool-test.json` |
| scorecard (model x task type) | `bin/flh scorecard` · send-back: `bin/flh review REPO STEP "why"` · raw: `logs/<repo>/scorecard.jsonl` · hook (off): `config/routing.yaml` |
| controller mailbox | session writes `docs/agent-bridge/to-controller.md` (`## [F-nnn]`); `bin/flh relay start` turns new entries into lines in `$FLH_ALERTS` (default `~/.local/share/free-llm/controller-alerts.jsonl`); `bin/flh reply REPO F-nnn or new "text"` answers in `from-controller.md`; the session waits with `python3 ~/bin/wait-mail.py`; start prompt `session/START-PROMPT.md` |
| tests | `.venv/bin/python -m pytest -q tests` (after `bin/setup.sh`) |

## What came from where

- **FreeLLMAPI** (github.com/tashfeenahmed/freellmapi, MIT, pinned in `config/vendor.lock`, not modified):
  the router, provider adapters, Anthropic `/v1/messages` translation, failover on 429/5xx with
  cooldowns, per-(provider, model, key) RPM/RPD/TPM/TPD counters and the request ledger in
  SQLite (`~/.local/share/free-llm/freellmapi.db`, survives restarts).
- **This repo**: `config/providers.yaml` (our order, documented free limits, trains-on-prompts,
  reset rule) -> `harness/gen_config.py` (FreeLLMAPI declarative config, keys only from
  `~/.config/free-llm/keys.env`) and `harness/router_api.py` (copies the order into the active
  profile, which is what FreeLLMAPI actually routes on); `harness/status.py` (`status`: per-model
  left-today against each provider's own reset, shared Kilo/Cloudflare pools);
  `start-free-claude.sh` (isolation, blocklist, lean tools); `harness/tool_test.py`;
  `harness/measure_proxy.py`; `harness/joblog.py`.

## Free session in screen (bin/free-session.sh)

The interactive free session runs inside sandbox-exec with a fake HOME, so Floaterm cannot type
into it. `bin/free-session.sh` keeps it in a detached GNU screen (`/usr/bin/screen`, no install)
named `free-<repo-id>`, so the controller can drive it. The repo id combines a screen-safe
basename prefix and the first 12 hex digits of the SHA-256 of the physical checkout path. The
same id identifies its isolated HOME, sandbox profiles and QA broker PID files.

- `start REPO` starts `start-free-claude.sh REPO` in screen (router and QA broker come up with it);
  `restart REPO` quits only that exact screen session and starts again; `stop REPO` quits it.
- `send REPO "text"` types one line and Enter (no newlines, at most 500 chars).
- `status REPO` prints running or not and the last 15 screen lines through `redact.sh`.
  screen 4.0 `hardcopy` mangles non-ASCII, so Korean shows as `?` there; the typed text itself
  arrives intact (check the session transcript).
- `attach REPO` attaches shared (`screen -x`) from your Floaterm pane.

A fresh repo shows Claude Code's first-run "trust this folder" and "auto mode" prompts once;
answer them by attaching (the default choice of the trust prompt exits).

## Router hardening (localhost only, no phone-home)

Set in `bin/router.sh`: `HOST=127.0.0.1`, `ALLOWED_HOSTS=localhost,127.0.0.1`,
`CATALOG_SYNC_DISABLED=1` (no freellmapi.co catalog/licence calls; the bundled catalog plus our
own model rows are used), `FREELLMAPI_UPDATE_CHECK=off` (no GitHub checks),
`FREEAPI_ENV_PATH=/dev/null`, `CLOUDFLARE_NEURON_ANALYTICS=0`, key health probes every 30 min.
Off by default in the code and left off: model probes (`MODEL_PROBE_ENABLED`), DB backup uploads
(`FREEAPI_DB_BACKUP_*`), web search engines, MCP, response cache, prompt compression,
context handoff. Code read: `server/src/index.ts`, `services/catalog-sync.ts`, `routes/update.ts`,
`services/health.ts`, `services/model-probe.ts`, `services/cooldown-probe.ts`, `lib/db-backup.ts`,
`services/search.ts`. No patch was needed.

## Free session isolation

- **macOS sandbox (`session/sandbox.sb.in`, `harness/sandbox.py`)**: Claude Code and everything it
  runs live under `sandbox-exec`. Nothing in the real home is readable or writable except the work
  repo, the fake HOME, the claude install and the shared Python env; `~/.config`, `~/.ssh`,
  `~/.claude*`, `~/.codex` and other repos are denied. Outbound network is only the router port on
  localhost (no DNS either). Tests in `tests/test_isolation.py` check this with a canary file.
  A separate macOS user would be stronger but needs sudo; not done.
- Model-written tests in `harness/tool_test.py` run in the same sandbox with PATH + fake HOME only.
- `settings.json` is generated at launch with deny rules on absolute paths (`Read(//Users/…/.config/**)`,
  `Bash(*/Users/…/.config*)`, …). No curl/wget/pip/uv/ssh in the allow list (denied too).
- `harness/measure_proxy.py` binds 127.0.0.1, rejects any Host other than 127.0.0.1/localhost on its
  port (DNS rebinding), and forwards only `/v1/messages`, `/v1/messages/count_tokens`, `/v1/models`.
- Refuses repos in `config/blocked-repos.txt` (main service repos) and anything under them.
- `env -i`: only PATH/HOME/TERM/LANG, router URL, the router's local bearer key, model names.
  No production keys, nothing from `~/.config/keys`.
- Isolated HOME `~/.local/share/free-llm/homes/<repo-id>`: no main-session hooks, MCP servers or memory.
  `session/settings.json` also excludes `~/.claude/CLAUDE.md` and `~/.claude/rules/**`, which
  Claude Code otherwise picks up as an ancestor-directory CLAUDE.md for any repo under `~`.
- `session/CLAUDE.md`: work only in the given repo, take jobs only from control-room, never message
  other sessions, report to the outbox.
- Tools: Read, Edit, Write, Bash, Glob, Grep (`FLH_TOOLS=default` restores all).

## Measured (2026-11-10, Claude Code 2.1.322)

| request part | default setup | this setup |
|---|---|---|
| system prompt | 5,947 chars | 5,778 chars |
| tool definitions | 12 tools, 29,995 chars | 6 tools (+1 placeholder), 11,696 chars |
| first user message (memory, context) | 78,873 chars | 11,021 chars |
| input tokens on the first request (router ledger) | 27,956 (Gemini) / 39,080 (Nemotron) | 7,276 (Nemotron) |

History grows every turn: a 30-turn job averaged ~23K input tokens per request.
