# All AI coding clients in Floaterm

Status: incremental implementation. 2026-12-04 follow-up: agy invalid MCP settings removed; app-owned process supervision/exit adapter authored for Codex/agy (live UNVERIFIED); controller pane_close on Codex/agy panes follows the Claude force rule (live UNVERIFIED). Codex MCP remains implemented, agy MCP unavailable. Step-2 turn completion and verified send remain NOT IMPLEMENTED; see the investigation below. Historical notes retain their original scope.

## Scope and evidence

Support Claude Code, OpenAI Codex CLI, Google Gemini CLI, and a human-configured arbitrary command per pane. A controller should delegate work across clients without losing existing Claude behavior.

Evidence: repository source and local `codex-cli 0.173.0` help (`--help`, `exec --help`, `resume --help`, `mcp add --help`). Gemini is not installed. No account files, credentials, or private transcripts were read. **UNVERIFIED** means a candidate mechanism requiring confirmation against the installed version before implementation; it is not a supported contract. CLI help is not proof of working authentication, event semantics, or end-to-end MCP transport.

## Principle: add, never remove

The existing Claude Code path stays exactly as it is and stays the default. Other clients (Codex, Gemini, custom) are added on top, like a robot that shows more functions the further you open it. No step may change, disable or remove existing Claude behavior; legacy presets and layouts keep their exact bytes.

## Verified local facts (2026-12-03)

Checked on a development Mac with `codex-cli 0.173.0` and the Antigravity CLI (`agy` 1.5.23). Only what was observed is listed.

| Item | Observed |
|---|---|
| Codex feature flags (`codex features list`) | `browser_use`, `browser_use_external`, `browser_use_full_cdp_access`, `computer_use`, `apps`, `image_generation`, `in_app_browser` are stable and enabled |
| Codex bundled plugins (`codex plugin list`) | `browser`, `chrome`, `computer-use`, `unified-computer-use`, `codex-app-tools` installed and enabled |
| Codex session messaging | `codex queue --thread <id> --message <text>` exists (queues a message for an existing session) |
| `codex exec -s read-only` tool surface | Exposed a computer-use REPL tool, user-configured MCP browser tools, shell exec and web search. The bundled browser plugin was not exposed as its own tool in exec |
| MCP browser call from `codex exec` | Refused: "MCP tool call requires approval, but approval policy is never". Which approval setting allows a scoped MCP/browser call without a bypass flag is UNVERIFIED |
| Gemini CLI (`gemini`) | Not installed |
| Antigravity CLI (`agy`) | Installed. Has `-p/--print`, `--output-format text|json|stream-json`, `--input-format stream-json`, `--mode accept-edits|auto|plan`, `--sandbox`, `--conversation <id>` resume, `--settings <json>` per session. Headless print mode denies shell tool calls unless allowed |

## Existing Claude assumptions

References are repository-relative `file:line` anchors. `F/` below means `macos/Sources/Features/Float/`; `M/` means `float/mem/memcore/`. These are integration points, including indirect consumers, rather than a list of every occurrence of the word Claude.

| Area | Source anchors | Current assumption / effect |
|---|---|---|
| Launch and persistence | `F/FloatPreset.swift:5`, `:23`; `F/FloatPresetLauncher.swift:23`, `:44`, `:128`, `:142` | Preset stores command/folder/Claude profile; launch metadata has Claude token flags. Initial input executes in a surviving login shell. Restore reruns that command. |
| Controller pane creation | `F/FloatPaneOpen.swift:7`, `:150`, `:168`, `:223` | Default `claude`; MCP command validator only accepts Claude and selected flags. Session adoption rewrites the preset to Claude resume. |
| Command builder and UI | `F/FloatClaudeFlags.swift:35`, `:87`; `F/FloatPresetManagerView.swift:66`, `:105`, `:187` | Claude flags, models, session syntax, placeholders, and new-preset default. |
| Onboarding | `F/FloatOnboarding.swift:16`, `:56`, `:92`, `:328`, `:507` | Installer, availability/login gate, bridge/MCP setup and first controller/login panes assume Claude. New clients need their own onboarding without requiring Claude. |
| Executable discovery | `F/FloatShell.swift:16`, `:24`, `:69` | Searches Claude installation paths and `command -v claude`. |
| Profile isolation | `F/FloatProfiles.swift:8`, `:24`, `:59`, `:67`, `:168`, `:202` | Per-login Claude directory; credential exclusions; shared symlinks including settings and CLAUDE.md, projects/history used across accounts. |
| Environment and trust | `F/FloatPresetLauncher.swift:66`, `:80`, `:92`, `:105`, `:128`; `F/FloatAccountSwitcher.swift:391`; `F/FloatTrustCarryOver.swift:30`, `:119` | CLAUDE_CONFIG_DIR, OAuth token policy, Claude auto-memory environment, trust carry-over; designated login applied even to plain surfaces. |
| Credentials and login | `F/FloatClaudeLogin.swift:37`, `:46`, `:62`; `F/FloatClaudeTokenStore.swift:84`, `:161`; `F/FloatManualLogin.swift:51`; `F/FloatAccountSwitcher.swift:287`, `:334` | Claude credential store/keychain format, auth login/setup-token/logout/status, token-file injection. Must remain client-specific. |
| Account switching | `F/FloatAccountSwitcher.swift:111`, `:144`, `:245`, `:396`; `F/FloatSessionTracker.swift:50`, `:152`; `F/FloatPresetProfileSync.swift:1` | Stop Claude, resume same session with another Claude config directory; status bridge determines observed account. |
| Hooks / status | `F/FloatClaudeBridge.swift:20`, `:38`, `:79`, `:97`, `:243`, `:273`, `:353`; `F/FloatUsage.swift:26`, `:33`, `:83` | settings.json statusLine and hooks record session, tool, subagent, running/question/done/off states. UserPromptSubmit output becomes context; hook JSON and status schema are Claude-specific. |
| Memory injection and collection | `F/FloatMemory.swift:258`, `:397`, `:777`, `:789`, `:805`, `:841`, `:851` | Claude transcript path allowlist; auto-memory prefix; SessionStart prints notes/recall, UserPromptSubmit injects topic recall, Stop records transcript path. |
| Memory transcript parsing | `M/ingest.py:177`, `:404`, `:437`; `M/clean.py:146`, `:193`; `M/live.py:91`; `M/bundle.py:19`; `M/backfill.py:32`, `:140`; `M/cli.py:441`, `:510`; `M/owner_tag.py:14` | Claude project roots/history JSONL; Claude user/assistant content, tool results, sidechain/meta filtering and automated-message provenance; screen fallback also Claude-shaped. |
| Usage / limits | `F/FloatTokenBurn.swift:5`, `:66`, `:131`; `F/FloatUsage.swift:52`, `:131`; `F/FloatLimits.swift:14`; `F/FloatSessionTuning.swift:6` | Claude transcript usage and cache pricing weighting, config-dir keyed quota, Claude auto-compact setting. |
| MCP registration | `F/Browser/FloatMCPRegistration.swift:28`, `:44`, `:55`, `:120`, `:134` | Reads Claude .claude.json mcpServers; runs `claude mcp add/remove --scope user` per profile with rollback. |
| MCP helper identity | `float/mcp/main.swift:7`, `:346`, `:390`, `:399`; `F/Browser/FloatControlServer.swift:155`; `F/FloatProcessTable.swift:193`, `:214`, `:270`, `:281` | Helper takes FLOATTERM_PANE_ID; socket authorization requires kernel peer ancestry through a trusted Claude executable under recorded pane shell. Environment alone is never authorization. |
| Process liveness / busy | `F/FloatProcessTable.swift:62`, `:98`, `:242`; `F/FloatClaudeWatch.swift:39`, `:145`, `:197`; `F/FloatController.swift:745`; `F/FloatSubagents.swift:69`, `:93` | Claude executable/argv matching; root/start-time identity; Claude exit events and stale-state checks; hooks provide semantic busy state. |
| Permission detection | `F/FloatPermissionPrompt.swift:30`, `:48`; `F/FloatPromptAnswer.swift:94`, `:521`, `:559` | English Claude question + numbered choices parsed from visible terminal; exact hash, completeness and owner-only rules gate answers. Keystroke choice semantics are client-specific. |
| Resume / duplicate protection | `F/FloatClaudeFlags.swift:93`, `:119`; `F/FloatResumePlan.swift:33`, `:53`, `:84`; `F/FloatLayoutSnapshot.swift:48`, `:194`; `F/FloatSessionDuplicate.swift:147`; `F/FloatSessionsRestore.swift:1`; `F/FloatAutoResume.swift:158` | `claude --resume` / --continue; UUID/project JSONL lookup, cwd repair, same-session duplication checks, automatic crash restore. |
| Controller text and resume | `F/FloatController.swift:64`, `:329`, `:595`, `:636`, `:719`, `:745`, `:765` | Send requires live trusted Claude, fresh idle/done state, no subagents/background work; bracketed paste plus one Enter. Resume checks shell readiness and confirms Claude PID. |
| Other automation consumers | `F/FloatSchedule.swift:296`; `F/FloatPreNotice.swift:70`; `F/FloatPaneClose.swift:38`; `F/FloatPaneAutoClose.swift:59`; `F/FloatUpdater.swift:115` | Scheduling, restart notices, close/update decisions and restore messaging rely on existing Claude readiness/session behavior; unknown clients must not appear safely idle. |
| Saved-session / assistant defaults | `F/FloatSessionPreset.swift:36`; `F/FloatPeerPresets.swift:34`; `F/Browser/FloatAssistantTools.swift:269`; `F/FloatMenu.swift:59` | Saved session, assistant and peer presets construct Claude commands and Claude-oriented prompts. |
| Skills | `F/FloatLegalMCP.swift:277`, `:350`, `:370`, `:415` | Installs legal-review SKILL.md into shared Claude skills and profile skills folders; this does not establish another client's skill discovery. |
| Compact / resume notices | `F/FloatAutoCompact.swift:219`, `:329`; `F/FloatSwitchResume.swift:7`, `:24`; `F/FloatUpdateResume.swift:31`, `:152` | Context-triggered compact uses Claude readiness; account-switch text mentions SendMessage; restart notices detect Claude resume commands and session state. |
| Claude-only adjacent features | `F/FloatCloudConnect.swift:22`; `F/Browser/FloatPaneLogin.swift:27`, `:464`; `F/Browser/FloatLoginBrowser.swift:7`; `F/FloatChoiceTools.swift:358`, `:612`; `M/dream.py:23`; `F/FloatDreamAgent.swift:38`, `:68`, `:108` | Claude cloud/OAuth/browser account integration and internal model services. Dream agent installation and hook guards also use Claude agent directories/version semantics. Keep these separate from pane-client choice; changing a pane must not silently change an internal inference backend. |
| Public tool descriptions / consumers | `float/mcp/main.swift:126`, `:142`, `:148`, `:158`, `:223`, `:247`, `:251`; `F/FloatMobileServer.swift:1188`; `F/FloatLists.swift:565` | Claude-specific schemas/descriptions and `claude_running` output are compatibility contracts, including mobile/list consumers. |

Key finding: arbitrary commands already launch through human-created presets, but they do not receive a trustworthy multi-client session, state, resume, or controller contract. MCP is protocol-neutral; its registration and socket authentication currently are not.

## Equivalent mechanisms and confidence

`LOCAL` = observed help/source; `REQ` = explicit input from this task, not independently verified. Other cells deliberately retain uncertainty.

| Mechanism | Codex CLI | Gemini CLI | Custom CLI |
|---|---|---|---|
| Interactive launch | LOCAL: `codex [PROMPT]`, `-C <dir>` | UNVERIFIED: `gemini [prompt]`; interactive prompt flag varies by version | User-owned command; no assumed flags |
| Config / profile | LOCAL: default ~/.codex/config.toml; help names CODEX_HOME and current `-p` layered config files. CODEX_HOME auth isolation is indicated by exec help. Full directory/session isolation and daemon interaction UNVERIFIED. Config profile is not an account. | UNVERIFIED: ~/.gemini/settings.json; GEMINI_CLI_HOME relocation candidate, full auth/session isolation unproven | None by default; explicit environment only |
| MCP registration | REQ: `[mcp_servers.floatterm-browser]` in config.toml; LOCAL: `codex mcp add floatterm-browser -- <helper>` and --env. Inherited pane env and daemon spawning behavior UNVERIFIED | REQ: settings.json `mcpServers`; UNVERIFIED: ~/.gemini versus workspace .gemini scope, CLI registration syntax and env inheritance | None unless client supports MCP; manual adapter |
| Instructions | REQ: AGENTS.md; UNVERIFIED: global placement, hierarchy and overrides for target version | REQ: GEMINI.md; UNVERIFIED: hierarchy, configured filenames and inclusion rules | None; optional explicit initial prompt |
| Hooks / prompt injection | LOCAL help exposes enabled hooks and persisted hook trust. Event names, config schema, additional-context support and compact/resume coverage UNVERIFIED; do not assume no hooks or copy Claude hooks. Initial prompt via argv/stdin is LOCAL | UNVERIFIED: hooks (e.g. SessionStart/BeforeAgent/AfterAgent), settings schema, context output and version support. Initial `-p` task candidate | No universal equivalent; initial task only when command supports it |
| Interactive resume | LOCAL: `codex resume <session-id> [PROMPT]`, --last. Use exact IDs, never --last for automation | UNVERIFIED: `gemini --resume <session-id>` / `-r`; ID discovery and cwd scope need verification | None unless explicitly configured |
| Non-interactive | LOCAL: `codex exec`, stdin prompt, --json JSONL, -o final-message file; exec resume subcommand. Event schema and approval failures need fixtures | UNVERIFIED: `gemini -p <prompt>`; JSON/stream-json flags and schema version-dependent | None unless a separate explicit exec specification exists |
| Approvals | LOCAL: --ask-for-approval on-request/never and sandbox modes; exact TUI dialogue/keys UNVERIFIED. Exec has no proven interactive approval channel | UNVERIFIED: default confirmation / approval-mode options and exact TUI keys | Human terminal interaction only |
| Transcripts | UNVERIFIED: legacy ~/.codex/sessions/... rollout JSONL; local help explicitly mentions migration to paginated thread history, so JSONL cannot be the universal contract | UNVERIFIED: ~/.gemini/tmp/<project>/chats/session-*.json; schema/location/retention need version fixtures | None |
| Skills / account switch | UNVERIFIED skill discovery paths. No verified cross-account resume contract; no Claude token/keychain reuse | UNVERIFIED skill discovery and cross-account resume. No Claude credential reuse | None |

Validation later: inspect sanitized installed documentation/help and a disposable CLI home; record version and fixture formats. No generated config should be installed until its parser and merge behavior are verified. No network verification was performed in this design run.

## Design

### Choice of approach

1. Rename Claude strings globally: small initial diff but invalid hook, credential, transcript and permission semantics; reject.
2. Add a small client discriminator and capability adapters around the existing Claude path: recommended, incremental and preserves behavior.
3. Replace all interaction with provider RPC/SDK daemons: richer structured events, but a much larger compatibility and lifecycle change. Keep as a later transport adapter, not a prerequisite.

### Model and boundaries

Propose a Codable `FloatClient` discriminator: `claude`, `codex`, `gemini`, `custom`. Keep custom command/executable/arguments in launch configuration, not in an enum raw value. Add optional `client` to FloatPreset and FloatLaunch. Missing fields use the **legacy launch path unchanged**, which means Claude integrations plus existing arbitrary-command presets; do not reparse or rewrite old commands. Explicit new client values opt into adapters. Unknown future values must preserve the command and degrade to custom, never silently execute Claude.

A small adapter registry offers independent capabilities, not one large mandatory protocol:

| Adapter | Responsibility |
|---|---|
| Launch | Executable resolution, typed argv/environment, allowed controller flags; legacy Claude command renderer remains intact |
| Profile | Client-scoped profile ID/config root; credentials and config merge rules; no universal credential format |
| MCP | Registration format/merge/rollback, version support, child environment and peer identity |
| Lifecycle | Process identity + session ID + fresh activity/readiness evidence, with provenance/version |
| Session | Exact-ID resume and discovery; identity `(client, profile namespace, sessionID)` |
| Context | Instructions, optional hooks and initial context; capability for each event rather than a hooks boolean |
| Transcript | Parse versioned source into normalized owner/agent/tool/final events with provenance |
| Permission | Parse verified dialogue, immutable fingerprint and exact response keys; absent adapter means human-only |
| Exec | Non-interactive argv/stdin, event decoder, cancellation/deadline and bounded output |

Represent unsupported capabilities explicitly with reason/version. Liveness is not readiness. Missing, stale, or unrecognized state is `unknown`, not idle. New status records include client, PID/start time, session namespace, source and timestamp; retain existing Claude records/consumers until migrated. Keep legacy `claude_running` meaningful only for Claude; add `client`, `client_running`, and capabilities without renaming old fields/events. Emit a new generic exit event for new clients; do not duplicate Claude exit automation.

### Feature levels (proposed initial release)

Full = implemented and verified; degraded = usable with stated limits; unavailable = intentionally disabled until adapter verification. This is a target matrix, not a claim of current support.

| Feature | Claude | Codex | Gemini | Custom |
|---|---|---|---|---|
| Interactive pane / preset / layout | Full, legacy | Full after launch tests | Full after installed-help check | Full, human command |
| Profile selection | Full | Degraded: verified CODEX_HOME only; config presets separate | Degraded: default profile until isolation verified | Explicit env only |
| Browser/todos/notes MCP | Full | Implemented: per-launch TOML overrides + bundled-helper/pane ancestry; synthetic tests authored, live round trip UNVERIFIED | Antigravity: unavailable; 1.5.23 rejects MCP in session settings, no documented per-session MCP path found. Standalone gemini unsupported | Unavailable by default |
| Cross-client controller role | Full | Existing pane designation/role checks after verified binding; runtime UNVERIFIED | Unavailable: no per-session MCP registration | Unavailable by default |
| Controller task/result | Full | Exec jobs; interactive send unavailable (no verified prompt-ready contract) | Exec jobs; interactive send unavailable (no per-session completion contract) | Human input only |
| Pane lifecycle | Full | Process supervisor authored: live unknown / reported exit off; client_exited with status/signal. turn_done and ready send NOT IMPLEMENTED; live UNVERIFIED | Same process-only adapter; no turn completion signal | Unknown |
| Controller pane_close | Full | Supervised launch only: pane shell back at its prompt (and no background shells) → close; otherwise refused, forceable, whatever the recorded state (a stale `off` is not enough); force=true closes. Automatic close still excluded. Live UNVERIFIED | agy launches: same as Codex. Standalone `gemini`: old unforceable `readiness_unavailable` | Old unforceable `readiness_unavailable` |
| Hooks / compact recall / topic recall | Full | Unavailable until event adapter verified; explicit notes/MCP degraded fallback | Same | Unavailable |
| Memory ingestion / tokens / context | Full | Step 9b: finished Codex 0.173.0 exec jobs (code/browse) feed their own rollout by thread_id as controller prompt + agent final reply; interactive panes, scanning other rollouts, tokens and hooks/context injection UNVERIFIED/not done | Unavailable until a verified versioned parser; tokens and context UNVERIFIED | Unavailable |
| Exact resume / auto-resume | Full | Degraded: exact known ID; auto-resume disabled initially | Unavailable until verified | Unavailable; optionally relaunch command, labeled fresh |
| Automated permission answers / trust carry | Full, unchanged | Unavailable initially; human approvals | Unavailable initially; human approvals | Unavailable |
| Account switching / quota / cloud | Full | Unavailable initially; choose profile for a new session | Unavailable initially | Unavailable |
| Skill installation | Full | Unavailable until discovery verified; explicit instructions fallback | Same | Unavailable |

Capability failures must be shown in settings/tool responses. Notes/todos remain Floaterm data; automatic injection is a separate capability. Do not manufacture token counts, account quotas, busy state, or human provenance from generic terminal output.

### Selection and migration

Preset editor: `Client [Claude Code | Codex | Gemini | Custom]`, client-specific executable/options, folder, client-scoped profile, and a short capability summary. New-pane UI uses the same choices. Onboarding selects a client before executable/login checks; selecting Codex, Gemini or custom must not require installing Claude or activate Claude hooks. App setting `Default client` defaults to Claude; it affects new panes only. A pane shows its active client in its top bar. Changing the default never relaunches existing panes; switching an active pane's client creates a new session after an explicit user action. Restore uses persisted client, never today's default.

Legacy Claude presets and saved layouts retain exact command bytes, profile resolution, token logic, trust policy, hooks, registration and events. No initial bulk migration; no hooks/config rewrites merely because a client is available. Explicit non-Claude launches must not receive Claude token, config-dir, auto-memory or compact variables. Audit inherited environment at the surface creation boundary as well as command rendering. Never symlink another client's auth/history into Claude profiles or share new clients' credential directories automatically.

Instructions are not interchangeable: do not overwrite repository AGENTS.md/GEMINI.md/CLAUDE.md. Offer opt-in generated Floaterm instructions only through verified supported inclusion/overlay mechanisms; otherwise provide a visible initial task/context. Existing shared instructions and hooks remain untouched.

### Controller delegation

**Interactive route:** controller (of any authenticated supported client) uses `pane_open(client: codex, ...)`, receives pane ID/client/capabilities, then `pane_send_text`. Reuse existing text/control-character limits, bracketed paste and single Enter, but dispatch readiness/liveness to the selected adapter. The send gate requires the correct pane-rooted process generation and fresh verified input-ready state, plus no permission prompt, running turn or background work. Until such evidence exists, refuse with `readiness_unavailable`; terminal silence and a visible prompt alone are insufficient. A later verified native queue/RPC transport may provide this evidence. Local Codex help lists queue/app-server, but their contract is UNVERIFIED here.

Results: explicit MCP todo/note updates work after authentication; structured lifecycle events may signal turn completion. Do not promise that screen scraping yields the final answer. Text handoffs are recorded as controller/peer input, never as owner-typed instructions. Existing owner-only approval policy applies across clients.

**Headless route (first reliable Codex delegation):** add controller-only `client_exec_start/status/cancel` tools, returning an opaque job ID, independent of an interactive pane session. Start a managed `Process` with argv such as `codex exec --json -C <cwd> -`, prompt on stdin; collect bounded stdout JSONL, separate stderr, exit status and final message. Configure the supported sandbox policy explicitly; never add bypass/trust/automatic approval flags to make a job succeed. Approval-required or unsupported interactions become a reported job failure/blocked result. No shell interpolation of tasks. Executable, cwd and profile must be selected/validated, not arbitrary controller-provided shell text.

A job stores client/version/cwd/profile/session ID if verified, timestamps and redacted bounded result. Limit concurrency/output/time, terminate only its own managed process tree, handle cancellation and malformed events, and never silently retry a possibly mutating task. Reusing an interactive session requires exact verified session ownership and exclusive access; default to a fresh exec job. No assumption that exec is the same conversation as the pane. Exec children need a separate scoped job identity if MCP is enabled: do not fake a pane ID or relax pane socket authorization. First version can omit pane MCP in exec jobs and return output to the controller.

### Authentication and process topology

Extend trusted client identity per explicit launch, preserving kernel peer PID, shell PID/start-time and ancestry checks. Never trust executable basename, argv or FLOATTERM_PANE_ID alone. Node-based launchers require verified script/package identity in addition to a runtime binary; trusting all `node` processes grants unrelated programs control. Codex may use a shared daemon that breaks shell ancestry; Gemini topology is unverified. Establish a tested direct child mode where available (Codex help offers --no-daemon), or design a scoped authenticated broker later. Until then MCP must refuse, rather than weaken authorization. Custom commands receive no controller authority by default.

### Pane MCP implementation (2026-12-04)

This supersedes the step-6 refusal-only policy for explicit `codex` and `gemini`
launches. It does not enable lifecycle, resume, hooks or automated approvals.

- Codex 0.173.0 local `--help` and `mcp --help` confirm dotted `-c key=value`
  overrides with TOML values; interactive `--help` documents `--no-daemon` as
  running without the shared background server even when it already runs.
  Each launch prepends these global options (before any resume subcommand):
  `--no-daemon -c 'mcp_servers.floatterm-browser-<pane UUID lowercase>={command="<bundled helper>",args=[],env={FLOATTERM_PANE_ID="<pane UUID>"},enabled=true}'`.
  Local disposable-home checks found Codex deep-merges even whole-table
  overrides: an existing HTTP URL causes `url is not supported for stdio`.
  Therefore the registration key is `floatterm-browser-<pane UUID lowercase>`;
  this avoids colliding with the user's ordinary `floatterm-browser` entry.
  The helper's initialize serverInfo name remains `floatterm-browser`.
  Tool names are unchanged; the client-generated namespace includes the pane suffix.
  JSON-encoded strings form valid TOML basic strings; each entire override is
  shell-quoted once. No config file is edited. Direct mode is required because
  shared-daemon helper processes cannot reach the pane shell and are refused.
- Antigravity 1.5.23 live finding: `--settings` rejects `mcpServers` with
  `Error: --settings: unknown setting "mcpServers"`; the initial implementation
  confused the session settings schema with the separate MCP file schema.
  Automatic MCP arguments are now disabled, so ordinary agy launch does not fail.
  Local `agy --help`, `agy mcp --help`, `agy mcp add --help` and the installed
  executable's bundled **MCP Servers (`mcp_config.json`)** document were checked.
  The document lists only global `~/.gemini/config/mcp_config.json` and enabled
  plugin `plugins/<plugin_name>/mcp_config.json`. No documented per-session flag,
  workspace file, config-directory environment override or settings key pointing
  to an MCP file was found. No global registration, plugin installation, project
  file or guessed HOME override is substituted. agy MCP remains unavailable.
- The surface UUID is bound at surface creation, after the pane exists; launch
  and fresh layout restoration use the same renderer. Static helper path/JSON
  are encoded before shell quoting. Non-Claude Claude-environment isolation
  is retained. Claude command bytes, registration, helper and instructions are
  unchanged. No `~/.codex/config.toml`, `~/.gemini/*`, AGENTS.md or GEMINI.md writes.
- The socket uses the kernel peer PID, the peer's pane environment, the exact
  app-bundled helper executable path (resolved), and a bounded ancestry walk to
  the recorded shell PID/start time. Every new-client chain member must be live
  with a known, chronologically possible start time. Client eligibility comes
  from app-owned surface launch metadata, never argv or executable basename.
  A generic Node process is not a client identity: only the exact bundled helper
  in the verified pane tree is authorized. Custom/unknown launches and helpers
  under unrelated/shared daemons fail closed. No secret or broker fallback was
  added; if real agy topology escapes the pane tree, it remains refused and
  needs a separately designed scoped binding. Role/controller checks remain
  the existing pane-based checks after peer authentication.
- Non-Claude to-do ownership uses an app-owned namespaced pane identifier,
  not a guessed Codex/Gemini conversation ID or stale Claude monitor record.
  This supports own-list/add/update and controller assignment while exact CLI
  session binding remains deferred. `panes_list.todoOwnerID` exposes the
  assignee ID separately from the provider session ID for controller assignment.
  Notes retain existing task-by-pane and
  carry-by-role scope rules. No automatic note/context injection is added.
- The unchanged helper emits MCP `instructions` for all clients. **UNVERIFIED:**
  whether Codex or agy exposes those instructions to the model. No context
  files, initial instruction prompt, or hook fallback is added in this step.

Validation: new/updated launch goldens (including late surface UUID binding),
peer/ancestry fixtures and composed auth/to-do/note request fixtures are authored.
`swiftc` compiled the production `FloatClient.swift` and `FloatProcessTable.swift`
with minimal app-dependency stubs in a temporary directory. The executable passed
JSON/shell round trips and synthetic ancestry allow/deny checks, and invoked the
installed Codex with a disposable `CODEX_HOME` containing a conflicting ordinary
HTTP `floatterm-browser` entry: the pane-suffixed stdio entry had the expected
helper/env, no inherited URL/tool filter, and the config file stayed byte-identical.
This validates configuration parsing, not MCP startup or authentication transport.
Swift syntax parsing and `git diff --check` passed; no full app build or XCTest was
run. Full app/XCTest and real client transport remain maintainer checks. Run `float/xctest.sh` with the client, peer, todo and note
suites, then in actual Codex/agy panes check `todo_mine_add/list/update`,
`note_set/list/delete`, browser access and controller/non-controller denials.
Measure actual helper parent chain and instructions exposure after app swap.
Readiness-dependent controller tools still return `readiness_unavailable` for
non-Claude target panes; MCP authorization does not make those panes idle.

### Pane state adapter investigation (2026-12-04, incomplete)

This is **not** acceptance of the requested step-2 done/ready/send lifecycle.
Only launch repair and process-exit infrastructure are implemented in this diff.

- Local `codex --help`, `codex exec --help`, `codex --version`, installed package
  file inventory and native binary strings were inspected. The npm package has
  a README but no bundled configuration guide/schema. Binary strings identify
  `hooks/src/legacy_notify.rs`, `agent-turn-complete`, `thread-id`, `turn-id`,
  `input-messages`, and `last-assistant-message`. This identifies a candidate;
  strings are not proof of invocation timing or prompt readiness.
- The public [Codex configuration schema](https://github.com/openai/codex/blob/main/codex-rs/core/config.schema.json)
  describes `notify` as an external-command array and inline `hooks.Stop` as an
  array of matcher groups. It is current-source evidence, not verification of
  the installed 0.173.0 runtime. `-c notify=[...]` would replace an existing
  notifier; replacing `hooks.Stop` could replace user inline hooks. Neither is
  shipped here. No user hooks are trusted, disabled, replaced or read from disk.
- An independent review rejected the initial notify candidate: completion of
  turn A can arrive after the user has already entered/queued turn B. A helper
  spawn timestamp newer than the input does not prove B completed or that the
  TUI is resting. (Superseded for Codex `pane_send_text` by "Codex turn completion
  (2026-12-04)" below, which correlates by input digest.) There is no enabled notification adapter and no `turn_done`
  event for new clients. Both new clients continue refusing send with
  `readiness_unavailable` (`FloatClientAdapters.readinessRefusal(for:)`).
  The hook-review dialog is never inferred from text and remains `unknown`.
- agy 1.5.23 `agy hooks --help` returns global help (no hooks subcommand).
  The binary's bundled **Lifecycle Hooks (`hooks.json`)** document describes
  named hooks including `Stop`, and merging named hooks from configs/plugins.
  No documented way to carry an additional hooks file with `--settings` or a
  per-session hooks path was found. This does **not** claim agy has no hooks;
  it has no verified per-session completion integration within these constraints.
- Codex/agy launch now uses the existing bundled executable as an app-owned
  supervisor: `'<helper>' '--client-run' '<resolved client executable>' <argv>`.
  Codex retains exactly its step-1 `--no-daemon -c 'mcp_servers.<pane-key>=...'`.
  agy adds no MCP/settings/hook options. Client arguments remain individually
  shell-quoted, including resume commands. Standalone gemini remains direct.
  No submit-key adaptation is enabled because neither client is eligible for send.
  (Codex send: see "Codex turn completion (2026-12-04)" below; same text path as Claude.)
- The supervisor uses `posix_spawnp` with inherited terminal descriptors and
  process group, then `waitpid` for the actual child. It registers before spawn
  so immediate exec failures can be reported too. Private lifecycle requests use
  the existing kernel peer PID/exact bundled path/pane ancestry gate; app-owned
  launch argv and supervisor PID/start-time generation are checked additionally.
  Child PID claims require an observed direct child with kernel start time.
  No payload pane identity is accepted in place of the socket's verified pane.
- `client_exited` is a sibling of `claude_exited`, with `client` (`codex` or
  the persisted `gemini` discriminator for agy), `exit_code`, `signal`, and
  `unexpected = exit_code != 0 || signal != 0`. No duplicate Claude event or
  automatic new-client resume is emitted. `panes_list` uses `unknown` while
  live and `off` after an authenticated exit, with `client`/`client_running`;
  old Claude session IDs are not reused. Missing evidence stays unknown.

Authored tests: `FloatClientStateTests` covers authenticated supervisor binding,
spoofed pane/wrong executable/outside ancestry/wrong launch argv refusal,
duplicate registration and exit, live-child exit refusal, immediate spawn
failure, normal/nonzero/signal exits, and fail-closed unsupported completion.
Launch goldens cover supervisor quoting, agy with no bad settings, retained Codex
MCP options, and absence of notify/trust bypass. Claude state/readiness tests
are unchanged. Swift syntax parsing and helper type checking passed. The production client/state
code and extracted production peer-auth rules compiled with minimal app dependency
stubs, and a standalone executable passed binding, signal-exit, unknown/off,
completion-refusal and argv round-trip assertions for both clients. The new XCTest
source type-checked against that stubbed module and the Xcode XCTest overlay;
XCTest was not executed. Full-app compilation and live terminal behavior remain
maintainer checks. No credential/auth files read,
no user config writes, no commit/push, no file removals.

**Open acceptance blockers:** a verified additive Codex event mechanism that
preserves all existing notifier/hooks, exact input/turn/queued-work correlation,
and a prompt-ready contract; actual supervisor terminal/signal behavior and
socket/root capture timing (registration is synchronous with a 3-second
response timeout per `_client_lifecycle` request, launch retried up to 20 times only on `noRecordedShell`; rejected/timed-out registration can leave exit observation
unknown); agy per-session MCP/hooks support (if any). The
requested launch → running → done-ready → send → running test is not claimed:
that feature is intentionally still unavailable. (For Codex, superseded by "Codex turn completion and send
readiness (2026-12-04)" below; agy remains unavailable.)

### Pane state follow-up: scope consolidation and pane_close (2026-12-04)

Unit A (consistency of the uncommitted tree). The change now contains only:
(1) agy launched with no MCP/settings arguments (goldens updated), and
(2) client process exit tracking via the `--client-run` supervisor above.
Reverted from the previous partial work, to be redone in the Codex
turn-complete unit: the helper's `--client-notify` mode, the runtime
`-c notify=[...]` rewrite in `--client-run`, the `done` lifecycle event,
`FloatClientState.noteInput/refusal`, and the `liveNudgeRefusal` / `typeAndSubmit`
edits. `pane_send_text` and every other readiness gate are back to
`FloatClientAdapters.readinessRefusal(for:)` = `readiness_unavailable` for
explicit non-Claude panes. `FloatCodexNotify.swift` and
`FloatCodexNotifyTests.swift` are no longer referenced by the helper build or
the app and were moved out of the worktree for the later unit. Other details:
- The supervisor needs `FLOATTERM_PANE_ID`; without it, it now `execvp`s the
  client unsupervised instead of refusing to launch (state stays `unknown`).
- `panes_list` uses its single existing process-table scan for both Claude
  liveness and client state. Only supervised panes (see review follow-up) show
  the process state, `client`, `client_running` and null session IDs; custom,
  unknown and standalone `gemini` panes keep `readiness_unavailable` as state.
- Private `_client_lifecycle` socket requests require `.allowed` from the
  unchanged peer check (kernel peer PID, exact bundled helper path, pane
  ancestry, app-owned launch client) plus exact launch argv and supervisor
  PID/start time. Claude/nil/custom panes never record lifecycle.
- The `events_since` tool description (shared with Claude panes) was not
  changed; `client_exited` is documented here only.
- MCP mode of the helper rejects `tools/call` names starting with `_`, so the
  private `_client_lifecycle` request is never reachable as a tool.

Unit B (controller `pane_close` for Codex/agy). The live finding was
`refused`, `readiness_unavailable`, `forceable: false` even with `force=true`:
`FloatPaneCloseTools.run` returned early on `readinessRefusal`. That early return
is removed. For explicit non-Claude panes `facts` uses only Floaterm's own
evidence: the `FloatClientState` phase and whether the pane's recorded shell is
back at its prompt (same `FloatShellRules` check as resume). Rule:
(superseded by the review follow-up below: only a shell at its prompt closes
without force; any recorded state alone is refused with `forceable: true`);
`force=true` → close. The controller's own pane and unknown pane IDs stay unforceable.
Claude hook state, session IDs and subagent counts are never read for these
panes (`sessionID` in the result is null). Claude/nil panes take the unchanged
branch. Automatic close (`FloatPaneAutoClose`) still skips non-Claude panes, and
`pane_send_text` gating is untouched. Records are in memory: after an app
restart a still-running client pane reads `unknown` (force needed).

Tests (XCTest/Swift Testing sources only; not executed here — `xcrun swiftc
-parse` passed on every changed Swift file, and the helper sources type-check):
`FloatClientStateTests` (`testSupervisorBindingAndNormalExit`,
`testAgyNoCompletionAndAbnormalExit`,
`testImmediateSpawnFailureReportsExitWithoutChildObservation`,
`testSpoofedPaneWrongExecutableAndOutsideAncestryAreRefused`,
`testLiveClientWithoutChildObservationStaysUnknownAndOffIsSticky`,
`testClaudeAndCustomPanesNeverRecordLifecycle`); `FloatPaneCloseTests`
(`explicitClientStateAloneNeverClosesWithoutForce`,
`explicitClientUnknownRunningQuestionNeedForce`,
`explicitClientRefusalNamesStateAndNeverReadiness`,
`explicitClientShellAtPromptClosesEvenWithStaleRunning`,
`explicitClientBackgroundWorkStillNeedsForce`,
`claudeFactsWithoutClientPhaseAreUnchanged`);
`FloatClientAutomationRuntimeTests/testRuntimeNonClaudePaneCloseIsForceableNotReadinessRefused`.
**UNVERIFIED live:** supervisor terminal/signal behaviour, `client_exited`
delivery, and an actual controller pane_close of a Codex and an agy pane
(expected: refused forceable while running; closed with `force=true`).

#### Review follow-up (2026-12-04)

- **Supervised scope.** `FloatClientAdapters.supervisedProgram(_:)` is the single
  test of "app-launched under `--client-run`": `.codex`, or `.gemini` whose
  program choice (`LaunchAdapter.geminiProgram`, shared with the launch renderer)
  is `agy`. pane_close and panes_list use the new path only for these; every
  other non-Claude pane keeps the old behavior (unforceable `readiness_unavailable`).
- **pane_close rule.** Recorded state alone never closes a pane without force,
  `off` included: after a supervised client exits, a client started by hand (or
  a launch whose argv no longer matches and is refused) would still read `off`.
  Without force a supervised pane closes only when its recorded shell is back at
  its prompt with no children, and `FloatBackgroundWork.paneHasBackgroundShells`
  (the panes_list `busy` source) is false. That function only inspects Claude
  process children, so for Codex/agy panes it currently always reports false.
- **Fresh record.** A newly verified `launch` after `off` replaces the record
  (new supervisor PID/start time, no child); the old generation can no longer
  report. A live, not-yet-off supervisor still blocks a second launch.
- **Record cleanup.** pane_close forgets the pane's record after closing;
  panes_list prunes records whose pane surface no longer exists.
- **Supervisor signals (UNVERIFIED live).** SIGINT/SIGQUIT/SIGTSTP stay default
  through registration and are ignored only just before `posix_spawnp` (the
  client gets them back as default). SIGTERM/SIGHUP to the supervisor are
  forwarded to the client (held if they arrive before the spawn returns) and the
  supervisor keeps waiting so the exit is reported. `waitpid` uses `WUNTRACED`:
  when the client stops (Ctrl-Z or its own `SIGTSTP`), the supervisor stops
  itself with SIGSTOP so the shell takes the terminal back, then sends SIGCONT
  to the client when it is resumed.
- **Stale test fixed.** `FloatClientAutomationRuntimeTests.testRuntimeMobileAnswerPromptAndSwitchAccountRefuseBeforeEffects`
  expected Claude panes without a session to reach the account switcher. Commit
  cb94a60 (an ancestor of this branch's base) added
  `FloatMobileLiveCommands.switchAccountRefusal`, so such panes now refuse with
  `Claude 세션이 있는 패널만 계정을 바꿀 수 있어` first. This change did not
  touch that path, and Codex still refuses with `readiness_unavailable` first.
  The test now asserts the session refusal, then gives the pane a session and
  asserts the original switcher refusal.

Tests added/changed: `FloatClientStateTests/testRelaunchAfterOffStartsFreshRecord`,
`testLiveSupervisorBlocksSecondLaunchUntilOff`, `testForgetAndPruneDropClosedPaneRecords`;
`FloatClientTests/testSupervisedProgramMatchesLaunchWrapping`;
`FloatPaneCloseTests` `explicitClientStateAloneNeverClosesWithoutForce` (replaces
`explicitClientDoneIdleOffAndShellCloseWithoutForce`),
`explicitClientShellAtPromptClosesWithoutForce`,
`explicitClientBackgroundWorkStillNeedsForce` (now at the prompt);
`FloatClientAutomationRuntimeTests/testRuntimeNonClaudePaneCloseIsForceableNotReadinessRefused`
(Codex forceable; custom keeps the old refusal even with force);
`FloatClientAutomationRuntimeTests/testRuntimeMobileAnswerPromptAndSwitchAccountRefuseBeforeEffects`.
Only `xcrun swiftc -parse` (all changed Swift files) and helper `-typecheck` were run.

### Codex turn completion and send readiness (2026-12-04)

Goal: a supervised Codex pane reports turn completion through Codex's `notify`
program and becomes `done`; controller `pane_send_text` works only in verified
`done`, after which the pane is `running`. agy has no completion signal.

**Launch (runtime, not the typed line).** The app-typed command is unchanged
(`'<helper>' '--client-run' '<codex>' --no-daemon -c 'mcp_servers.…'` …), so the
`_client_lifecycle` launch check and existing goldens are unaffected and the user's
notifier never appears in the terminal. Just before `posix_spawnp`, the supervisor
(only when the client basename is `codex`) rewrites the child argv to
`codex -c 'notify=["<helper>","--client-notify","<user notify argv as JSON>"]' <original argv>`
(`FloatCodexNotify.supervisedArguments`). The user notifier is the last of: root
`notify` in `$CODEX_HOME/config.toml` (default `~/.codex/config.toml`), root `notify`
in `$CODEX_HOME/<profile>.config.toml` for `-p/--profile`, an explicit `-c/--config notify=…`
in the user's argv (removed and chained instead). These files are read-only and never
printed or logged; no auth file is opened. `started` carries `notify: true|false`.
If any of these cannot be parsed exactly (non-string array, duplicate key, dotted
quoted key, unreadable file, bad profile name), **nothing is added**: the user's notify
keeps working natively, and the pane has no `done` (send refusal
`codex_notify_unavailable`). This is the chosen reading of "don't chain": never risk
silently replacing the user's notifier. The same refusal (no override, `notify: false`)
applies when a layer could hold a notifier we do not read:
- `CODEX_HOME` empty is treated as unset (`~/.codex`); a relative `CODEX_HOME` is refused
  (it would resolve against the pane's folder, which the repository controls).
- The base config sets a root `profile` key (legacy `[profiles.<name>]` selection) and the
  argv has no `-p/--profile`, or the argv sets `-c profile=…`.
- A `.codex/config.toml` exists in the start folder (`-C/--cd` if given, else the pane's
  folder) or any ancestor up to `/` (existence check only, never parsed; the `.codex` that is
  `$CODEX_HOME` itself is skipped).
- Option values are read in every form Codex accepts: `-p work`, `-p=work`, `-pwork`,
  `--profile work`, `--profile=work`, and the same for `-c/--config` and `-C/--cd`; an attached
  empty value (`-p=`) is refused. Everything after `--` is kept verbatim and not inspected.
  Retained arguments keep their exact original bytes and order.

**Notify mode.** Codex runs `<helper> --client-notify <user JSON> <payload>`. The helper
sends `_client_lifecycle {event: turn_complete, inputs: [sha256 hex of each trimmed
input-message, at most 64]}` only for `type == "agent-turn-complete"`; no text, thread-id,
turn-id or cwd leaves it. Then it `execvp`s the user's notifier with its original argv
plus the payload as last argument (Codex's own contract), without a shell; nothing if
there is none or the chain JSON is malformed. Without a payload argument it reports nothing
but still exec's the user's notifier with its original argv. MCP mode still rejects `_*`
tool names.

**Authorization** (`FloatClientState.turnComplete`), on top of the unchanged socket
verdict (kernel peer PID, exact bundled helper path, claimed pane = peer environment,
bounded ancestry to the recorded shell, app-owned client = `.codex`): a live record that
is not `off`, `notify == true`, `started` recorded (supervised Codex PID/start time), both
supervisor and Codex alive, peer argv[1] = `--client-notify`, peer started after Codex,
and the peer's ancestry reaches the supervisor **through that exact Codex process**
(`FloatPeerAuth.ancestry(of:reachingRoot: supervisor)`). Each notifier process reports
once. Payload pane/thread IDs are never read.

**State.** `launch`/`started` → `unknown` (the TUI may be loading or showing its own
dialog). Verified completion with nothing pending → `done` (covers the initial-prompt
turn and human-typed turns). `pane_send_text` in `done` types through the unchanged
`typeAndSubmit` (Ghostty bracketed paste when mode 2004 is on, then one Enter) and sets
`running` with the digest of the sent text. A completion whose inputs contain that digest
→ `done`; any other completion (an earlier or human-typed turn) leaves `running` and emits
`client_turn_unmatched` (`client`, `state: running`; no text, no digest) so the controller
can see it. Exit → `off`. Each transition to `done` emits `client_turn_done` (`client`,
`state`, `matched_send`) — a sibling of `turn_done`, so the Claude-only mobile push consumer
is not triggered. `panes_list.state` shows these phases for supervised panes.

`done` is a hint, not a guarantee: any descendant process of that pane's Codex can fake a
completion (see Known limits); the effect is scoped to that pane.

**Force escape.** A Floaterm turn that never reports a matching completion (usage limit,
Esc, error, or human-typed text appended to our paste) would otherwise leave the pane
`running` forever. `pane_send_text` takes an optional `force: true`, honoured only for a
supervised Codex pane whose state is `running` (with a chained notifier); it sends,
keeps `running` with the new pending digest, and records `controller_nudge` with
`forced: true`. `force` changes nothing for `unknown`/`off`/notify-unavailable Codex panes,
agy (same `completion_signal_unavailable`), custom, unknown and Claude panes.

**Gates.** Only `pane_send_text` (`FloatControllerTools.sendText`) uses the new gate for
supervised panes (`FloatClientAdapters.supervisedProgram`). Refusals:
`codex_not_ready: … (state: unknown|running|off)`, `codex_notify_unavailable: …`, and
for agy `completion_signal_unavailable: agy 패널은 Floaterm이 확인할 수 있는 턴 완료 신호가
없어서 안 보냈어`. `liveNudgeRefusal` and every other automation gate (to-do delivery,
schedules, dream, mobile text, resume/update nudges, …) still return
`readiness_unavailable` for Codex. Claude/legacy/custom/standalone gemini panes take
the unchanged `liveNudgeRefusal` branch; Claude bytes, events and gating are unchanged.
The `pane_send_text` input schema gained the optional `force` boolean (described as
Codex-only, ignored for all other panes); its description text and `panes_list` were not
edited. `controller_nudge` carries `forced` only when a forced send happened.

**Screen gate on every Codex send (2026-12-05).** `done` alone no longer licenses a send:
after a verified completion the owner can type into the pane by hand, Codex can then show an
approval prompt, and the pane still reads `done`. So every Codex `pane_send_text` (`done` and
forced alike, `FloatControllerTools.sendCodex`) now: (1) passes the state gate; (2) forced only:
at most `FloatClientState.forcedSendLimit` (3) forced sends per pane per 60 s
(`codex_force_rate_limited`); (3) reads the screen fresh (viewport = active screen, no cache) and
needs no Codex approval wording anywhere and Codex's input line holding its own empty-composer
placeholder (`forcedSendRefusal`; a bare `›` no longer counts, since a question's blank answer
line, unnumbered choices under a bare marker and a draft with an empty first line look the same);
(4) pastes the text only; (5) re-reads the screen fresh every 50 ms for up to ~1.5 s until the input
line holds exactly the pasted text (whitespace ignored, footer allowed below) and no approval wording
shows (`pastedSubmitRefusal`), then re-checks the state gate, and only then presses Enter and sets
`running`. Otherwise Enter is not pressed and the send is refused
(`codex_paste_not_confirmed`, `codex_approval_after_paste`); the pasted text may stay in the input
line, which makes the next send's screen check refuse until it is cleared. One Codex send per pane is
confirmed at a time (`codex_send_in_flight`). The reply now comes after the confirmation.
Residual: the last read and the Enter run in the same main-queue turn, but Codex could still redraw
between them; the window is one turn instead of the whole paste.

**The notify token is not a secret from the model.** Under Codex's default configuration the
commands the model runs inherit `FLOATERM_NOTIFY_TOKEN` (the `*TOKEN*` exclude applies only with
`ignore_default_excludes = false` set explicitly or `inherit = "core"`), and a sandboxed command can
read the parent Codex's environment through sysctl `KERN_PROCARGS2` anyway. What blocks a forged
completion under the default sandbox is its refusal of unix-socket connects; with
`network_access = true` or `danger-full-access` a model-run command can forge one. The token is
kept as one extra layer (it keeps out processes outside that Codex's environment), not as the
boundary. A forged completion only yields `done`, and the screen gate above is the real gate for
what a send can do. Redesigning the token (inherited fd, one-shot socket) was considered and not
done: with the screen gate, a forged `done` only opens "send to a Codex that is visibly idle".

**CLI facts.**
- VERIFIED locally (codex-cli 0.173.0): `codex --help` documents `-c, --config <key=value>`
  with the value parsed as TOML (example `-c 'sandbox_permissions=["disk-full-read-access"]'`)
  and `-p, --profile` = "Layer $CODEX_HOME/<name>.config.toml on top of the base user config".
  With a disposable `CODEX_HOME`, `codex debug prompt-input -c '<value>'` accepted the exact
  nested form `notify=["/h","--client-notify","[\"/n o\",\"it's\"]"]` (exit 0) and rejected
  `notify=42` ("invalid type: integer `42`, expected a sequence in `notify`") and
  `notify=["a",1]` ("expected a string"): the loader type-checks `notify` as an array of strings.
- VERIFIED (pty probes, no keys sent in the first two): the TUI enables bracketed paste
  (`ESC[?2004h`) and pushes kitty keyboard flags 5 (`ESC[>5u`), under which Enter is still CR.
  With user hooks enabled, a "Hooks need review" dialog
  (1 Review / 2 Trust all and continue / 3 Continue without trusting) appeared before the
  initial prompt ran; no notify fired while it was shown. With hooks disabled for the probe
  only, the initial-prompt turn ended in an error and no notify fired. A third probe that
  sent paste + CR to a
  freshly started TUI hit an "Update available" dialog whose default choice is "Update now":
  the CR started `npm install -g @openai/codex`. Floaterm therefore never sends in `unknown`.
- INFERRED / UNVERIFIED: that notify fires for a successful first (initial-prompt) turn
  (the probe could not complete a turn); that `input-messages` contains the
  submitted text verbatim modulo surrounding whitespace (a large paste could be summarized;
  then the turn stays `running`); that Codex launches notify with the inherited environment
  (`FLOATTERM_PANE_ID`) as a descendant of the native Codex process (npm `codex.js` → native
  binary → notifier); that paste + one Enter submits the composer (Claude path reused unchanged,
  no per-client submit); whether a dialog can appear after a completed turn while the pane
  reads `done`.

**Known limits.** `done` is "the last verified turn finished and Floaterm sent nothing
since"; a human typing into the pane afterwards is not observed (no prompt-submit signal
without hooks), so a send can then queue behind the human's turn. A Floaterm turn that ends
without notify (error, interrupted, dialog left open) leaves `running` until a completion
containing that text arrives, the client exits, or the controller sends with `force: true`;
there is no timeout. Records are in memory (app restart → `unknown`). Project-scoped Codex
config layers and legacy `[profiles.<name>]` tables are not parsed; when either may apply
(see Launch) no notifier is chained, so the pane has no `done`. Codex's argv (visible to same-user `ps`) contains the user's notifier argv, as their
config file already does. Same-user processes inside that pane's Codex tree (including
model-run shell commands) can run the bundled helper in notify mode and are indistinguishable
from Codex's own notify spawn (shells/sandbox-exec exec in place; argv and environment are
readable by the same user, so no per-launch secret is possible). Effect: a premature `done`
for that pane only, so a later controller send may queue behind its own running turn; other
panes are unaffected (claimed pane, shell ancestry and the exact Codex PID/start time must
match). Tests are authored; XCTest not run.

Tests: `FloatCodexNotifyTests` (`testArgvGoldenWithoutUserNotifier`,
`testArgvGoldenWithUserNotifierAndQuoting`, `testTOMLCommentsQuotedKeyMultilineCRLFAndTableScopes`,
`testProfileAndExplicitNotifyOverrideAreChainedRatherThanLost`,
`testUnreadableOrMalformedNotifierAddsNoOverride`, `testTurnDigestsCarryNoTextOrPayloadIdentity`,
`testEmptyCodexHomeIsUnsetAndRelativeIsRefused`, `testRootProfileKeyWithoutProfileFlagAddsNoOverride`,
`testProjectCodexConfigInCwdOrAncestorAddsNoOverride`, `testAttachedShortOptionForms`,
`testDoubleDashKeepsLaterArgumentsVerbatim`, `testChainWithoutPayloadStillRunsUserNotifier`);
`FloatClientStateTests` (`testCodexLaunchStartedDoneSendRunningDone` (asserts
`client_turn_unmatched`), `testCodexNotifySpoofsAreRefused`,
`testCodexWithoutChainedNotifierNeverBecomesDone`, `testAgySendRefusalNamesMissingCompletionSignal`,
`testTurnCompleteStateGuardsBehindPeerAuth` (older notifier, dead supervisor, dead Codex,
65 inputs, non-string and mixed input elements, non-array, non-digest),
`testForcedSendOnlyFromRunningCodex`);
`FloatClientAutomationRuntimeTests/testRuntimeSendTextCodexOnlyWhenDoneAndAgyNamesMissingSignal`
(now also: `force` refused for agy, ignored for Claude/custom, refused for Codex `unknown`,
sends from Codex `running` with `forced` in `controller_nudge`).
Validation here: `xcrun swiftc -parse` on every changed Swift file; helper `-typecheck` and
build with `FloatCodexNotify.swift` (added to `float/build.sh`); the production state/client/
process-table/notify sources compiled with minimal stubs and the two new XCTest files ran
under a small XCTest shim (27/27 test methods, both suites, passed); the built helper's
`--client-notify` mode exec'd a fake user notifier with exact argv + payload. Real XCTest,
full app build and a live Codex pane round trip remain maintainer checks.

### agy MCP (1.5.23): no per-session mechanism

Question: can Floaterm attach its pane MCP server to one interactive `agy` pane without
writing user or project files? Evidence from `~/.local/bin/agy` 1.5.23 (single arm64 Mach-O):
`--help` output and the documentation embedded in the binary only. No agy session was started,
`agy mcp add` was not run and no credential file was read.

- `agy --help` has no MCP flag. `--settings` is "Settings for this session only, never saved:
  JSON object of settings.json keys", but `mcpServers` is not a settings key: it is rejected
  with `Error: --settings: unknown setting "mcpServers"` (format string `unknown setting %q`
  in the binary).
- Embedded "MCP Servers (mcp_config.json)" doc: "Global Configuration:
  ~/.gemini/config/mcp_config.json (applies to all sessions)." and "Plugin Configuration:
  plugins/<plugin_name>/mcp_config.json (active when the plugin is enabled)."
- Embedded plugins doc: "A plugin must be contained within a subdirectory of a plugins/
  folder in a customization root (e.g., .agents/plugins/)." `plugins.json` lives in a
  customization root ("`.agents/` in your project, or ~/.gemini/config/ globally") and is
  honoured in every `.agents/` folder between the working folder and the project root.
- Embedded IDE doc: agy "automatically discovers ... <project-root>/.agents/ folder, loading
  project-specific rules, custom skills, and plugins."
- `agy mcp add` (flags `-e/--env`, `-H/--header`, `-t/--type`) writes the global config.
- `agy acp` (not listed in the main help) takes `--gemini-dir`, `--app-data-dir`,
  `--cli_dir_name`, `--ide-mcp-port`, `--process-per-session`; the binary contains the ACP
  server symbols `sessionMCPSpecs`, `clientMCPSpecs` and `preloadMCPServers`.

Options:

| Option | Scope | Decision |
| --- | --- | --- |
| Global `~/.gemini/config/mcp_config.json` (what `agy mcp add` edits) | Every agy session of the user | Rejected: writes user global config and affects sessions outside Floaterm |
| Project `.agents/plugins.json` / `.agents/plugins/<name>/mcp_config.json` | Every session in that project | Rejected: writes into the user's project folder |
| `agy acp` with per-session `mcpServers` from the ACP client | One ACP session | ACP client mode, not the TUI pane; UNVERIFIED (needs a live ACP handshake); future work |

Conclusion: agy MCP stays off. agy panes get no Floaterm pane MCP tools, and nothing is
written to global or project agy configuration.

## Incremental implementation plan

Each step is a separate reviewable change; no step requires completing later adapters. All tests use synthetic/sanitized fixtures and temporary roots. Future macOS tests run through `float/xctest.sh -only-testing:GhosttyTests/<Suite>`; no tests or builds were run for this document.

| Step | Small deliverable | Independent acceptance / tests to add |
|---|---|---|
| 1 | Optional client discriminator and capabilities, no behavior changes | New FloatClientTests: old preset/layout decoding, exact legacy round-trip commands, unknown client preservation; existing FloatLayoutTests |
| 2 | Original adapter dispatch retained. Pane-state follow-up: supervisor/process exit implemented; Codex turn completion via chained `notify` and `pane_send_text` in verified `done` implemented (live round trip UNVERIFIED); agy completion/send NOT AVAILABLE | Golden launch/environment bytes across default/designated/token/resume cases; FloatTests, FloatPaneOpenTests, FloatResumePlanTests; confirm legacy arbitrary presets unchanged |
| 3 | Explicit Codex/Gemini/custom launch configuration; preset/default-client and onboarding UI | Arg quoting, missing executable, inherited-env isolation, per-pane persistence; UI render, onboarding without Claude, and layout restore checks; Gemini options remain disabled until help verified |
| 3b | Gemini adapter via the installed Antigravity CLI (`agy`): interactive pane launch, and `agy -p --output-format json` headless jobs. Gemini CLI (`gemini`) stays UNVERIFIED until installed | Help/version recorded first; argv quoting; no Claude env; headless result decoding from fake fixtures; shell tool denial reported as blocked, never bypassed (no `--dangerously-skip-permissions`) |
| 4 | Implemented: bounded controller-only Codex exec jobs without pane MCP; macOS XCTest run pending. Local help: codex-cli 0.173.0; event schema UNVERIFIED, decoded defensively | Fake executable/event fixtures: stdin, output cap, split/malformed JSONL, stderr, nonzero exit, deadline/cancel, concurrency and no duplicate retries; caller authorization and cwd validation |
| 4b | Step 4c: browse-only `--approve-for-me` routes approvals through automatic review with explicit `-s workspace-write`; code argv unchanged. Safety preamble also forbids entering card numbers. Snapshot `approvals` retains bounded, redacted verbatim JSONL events, newest kept; `approval_count` counts detected events; code jobs return empty/zero. Defensive nested type/decision detection on stdout and stderr; complete lines only, at most 256 records within the output byte cap. Existing overlong-line omission applies before detection (omitted lines cannot be counted); refusals retain `blocked` / `approval_required` and the human-pane alternative. No bypass flags or config overrides | LOCAL: maintainer verified Codex CLI 0.173.0 `exec --help`; fake-executable tests added. UNVERIFIED: exact approval event names/schema, actual browser round trip and runtime preamble compliance; macOS tests await maintainer execution. This supersedes the step-4b no-auto-review decision below |
| 5 | Implemented per-launch MCP overrides: Codex `-c` / `--no-daemon`, Antigravity automatic MCP disabled after live settings rejection; no user config writes. Existing temporary-home registration utility retained, not called by pane launches | Golden argv/quoting/env fixtures added. Local help + agy bundled stdio schema inspected; agy MCP unavailable after live settings rejection; supervisor/live helper env/topology UNVERIFIED |
| 6 | Implemented kernel peer PID + exact bundled helper + recorded shell PID/start ancestry for app-owned Codex/Gemini launches. Custom/unknown refused; Claude auth unchanged. Readiness/automation gates remain fail-closed; panes_list adds process-only state | Existing refusal fixtures updated to paired verified-binding allow / spoof, wrong pane, PID reuse, unrelated/daemon, wrong helper denials. Real browser/todo/note round trips and XCTest execution UNVERIFIED |
| 7 | UNVERIFIED: exact Codex pane/session binding. Restore retains the existing fresh `codex` launch; no resume metadata or behavior added. Controller send stays refused with `readiness_unavailable` (step 6 unchanged) | Added FloatClientTests regression for a saved Codex layout without a session ID: fresh launch with per-launch MCP configuration, layout round-trip, stale Claude status ignored and readiness gates retained. Existing legacy layout, FloatResumePlanTests and FloatPaneOpenTests remain unchanged; XCTest execution pending |
| 8 | Gemini (`agy`) code exec implemented; local help verified at 1.5.23; Gemini CLI (`gemini`) remains UNVERIFIED and unsupported for jobs | Fake-executable tests added for argv, empty stdin, secret environment isolation, JSON, malformed output and refusals. Runtime JSON schema, authentication, approval semantics, MCP/profile isolation and ancestry remain UNVERIFIED; no live jobs run. |
| 9 | Step 9b implemented: finished Codex exec jobs feed their own 0.173.0 rollout by thread_id into memory as controller prompt + agent final reply (peer). Interactive Codex panes, automatic scanning of other rollouts, other versions, Gemini, hooks/context injection and tokens remain UNVERIFIED/not done; Swift XCTest execution pending | Memory clean/live tests for user/tool/final events, controller versus owner provenance, redaction, partial writes, compaction and dedup; hook install/uninstall preserves foreign settings and instructions |
| 10 | Remaining automation and optional permission adapters | Schedule/restart/close/mobile/list tests for unknown readiness; per-client exact permission fixtures, stale hash and owner-only denials. Cross-account switching/quotas only as separately verified work |

Release gates: default Claude golden fixtures unchanged; no new-client credentials leak into other launches; MCP peer spoofing remains denied; unknown state never enables destructive close/update or task injection. Verify at least one real interactive launch and an authenticated tool round trip per advertised client in a disposable environment. Unverified features remain visibly unavailable. This design does not authorize implementation, config installation, or upstream publication.

### Step 7 offline exact-resume investigation (2026-12-03)

Only local `codex resume --help` and `codex --help` were executed for this investigation.
Resume help reports `codex resume [OPTIONS] [SESSION_ID] [PROMPT]` and describes
`SESSION_ID` as a UUID or session name, with UUIDs taking precedence. It also
documents `--last` and a picker. This verifies the exact-ID command syntax only;
neither help documents a launch-time session-ID assignment flag, an exported
session-ID environment variable, or a rollout naming/notification contract that
binds an interactive pane to its newly created conversation. Generic `--config`
overrides do not establish any particular session-ID configuration key.

The current launch metadata has no Codex session binding. `FloatSessionTracker`
ignores explicit non-Claude launches; `FloatPaneResume`, `FloatResumePlan` and
layout session extraction use Claude evidence. Layout restoration delegates to
`FloatPresetLauncher.restoration(of:)`, whose non-Claude branch reruns the saved
command through the existing quoted, environment-isolated input path.

**UNVERIFIED:** acquiring and verifying the exact Codex conversation owned by a
pane. No optional ID field or resume behavior was added without that contract.
No `--last`, name/cwd matching, screen scraping, transcript scanning or guessed
configuration keys are used to discover sessions. This finding does not prove
that no binding mechanism exists; it is the limit of the permitted help-only
evidence. No interactive sessions, network calls, or reads/listings/edits of the
real Codex home were performed. PATH-alias warnings were harmless.

The new `FloatClientTests.testCodexLayoutWithoutSessionBindingRestoresFresh`
uses a synthetic saved layout and checks exact fresh launch bytes, unchanged
layout encoding, rejection of stale Claude session adoption and retained
`readiness_unavailable`; per-launch MCP supersedes the historical refusal. ID round-trip, resume quoting and duplicate
Codex ID behavior remain deferred with the unavailable binding mechanism.
Production code and Claude resume paths are unchanged. No xcodebuild or XCTest
was run; maintainer validation: `float/xctest.sh -only-testing:GhosttyTests/FloatClientTests
-only-testing:GhosttyTests/FloatResumePlanTests -only-testing:GhosttyTests/FloatPaneOpenTests`.

### Step 4b local approval investigation (2026-12-03)

Read-only commands, without network calls or edits to user configuration:

- `codex --version`: `codex-cli 0.173.0`.
- `codex exec --help`: `-c, --config <key=value>` and `Use a dotted path ... to override nested values`; sandbox values `read-only, workspace-write, danger-full-access`. `--approve-for-me`: `Route approval requests through automatic review using the workspace-write sandbox`. This is a general approval mechanism, not verified per-server/per-tool authorization; it is not passed to jobs.
- `codex --help`: `--ask-for-approval` values `on-request` and `never`; neither documents a scoped browser approval exemption.
- `codex features list`: `browser_use`, `browser_use_external`, `browser_use_full_cdp_access`, `computer_use`, `apps`, and `in_app_browser` each report `stable true`. Feature availability is not approval authorization.
- `codex mcp --help`, `codex mcp add --help`, `codex plugin --help`, `codex debug --help`, and `codex app-server --help`: inspected local management/config help; none documents a per-tool/per-server approval setting that enables browser calls in exec. The installed package README provides no such configuration documentation. This does **not** prove that no scoped setting exists; it remains UNVERIFIED, so no speculative `-c` keys are used.

The previously observed refusal, `MCP tool call requires approval, but approval policy is never`, was not re-probed against a live model or MCP server in this offline change. Fake executables reproduce that message in JSONL and stderr. Safety preambles are instructions, not a permission enforcement boundary: payment, purchase, messages/mail, posting, sign-up and deletion must stop for human approval. No probe job kind is exposed.

### Step 6 offline authentication investigation (2026-12-03, historical; MCP refusal superseded below)

Read-only `codex --help`, `codex exec --help`, and `codex mcp --help`
were inspected. Interactive help documents `--no-daemon` as running without the
shared background server even if it is already running, and `--remote` as
connecting to an app server. Exec help documents `--remote`; exec and MCP help
do not list `--no-daemon`. These help outputs do not prove that an MCP server is
a direct descendant of the pane's Codex process, nor identify the native binary
behind a launcher. No interactive sessions, network requests, or real configuration
reads/edits were performed. PATH-alias warnings were ignored.

The existing kernel peer PID, peer pane environment, recorded shell PID/start-time,
bounded ancestry walk and trusted Claude executable checks remain unchanged.
Non-Claude app-owned launch metadata now explicitly refuses MCP even if a trusted
Claude is nested below that launch. No trust is granted to a Codex basename, argv,
Node runtime, environment, or a shared daemon. Synthetic process fixtures cover
plausible direct Codex chains (refused), forged argv/environment, unrelated Node,
wrong pane, shell PID reuse and daemon ancestry breaks. Claude fixtures are retained.

No verified interactive turn/idle signal was found in these help outputs. The
capability gate reports `readiness_unavailable` and blocks controller send, close,
auto-close and unattended updates for explicit non-Claude panes, including forced
close/update. (Controller pane_close superseded by the 2026-12-04 follow-up below;
auto-close and updates unchanged.) Human-confirmed updates retain their existing path. Claude and
legacy nil-client gates retain their existing decisions.

**UNVERIFIED:** full target compilation, XCTest execution, actual MCP process
topology, per-launch binary/script identity, authenticated browser/todo/notes
round trip and lifecycle freshness/background-work integration. This is a secure
refusal fallback, not enabled interactive Codex MCP. Maintainer validation:
`float/xctest.sh -only-testing:GhosttyTests/FloatClientTests` and the existing
process-table/peer suites in `FloatTests.swift`. No xcodebuild was run.

### Step 8 local help evidence (2026-12-03)

Only version/help commands were run. `agy --version` returned `1.5.23`.
`agy --help` and each of `agy --help -p`, `agy --help --output-format`,
`agy --help --mode`, `agy --help --sandbox` returned the same global help (exit 0).
`agy help -p`, `agy help --output-format`, `agy help --mode`, and `agy help --sandbox`
reported `Error: unknown subcommand: <flag>`; no flag-specific help exists through that route.
Exact relevant global help lines:

```text
-p                              Short alias for --print
--print                         Run a single prompt non-interactively and print the response
--output-format                 Output format for print mode (text, json, stream-json) (default text)
--mode                          Set the agent execution mode for this session (accept-edits, auto, plan)
--sandbox                       Run in a sandbox with terminal restrictions enabled
--input-format                  Input format for print mode (text, stream-json). stream-json reads one NDJSON message per line from stdin and runs a turn for each; it requires --output-format stream-json (default text)
```

Jobs resolve **only `agy`**, with typed argv `-p <single prompt argument>
--output-format json --mode accept-edits --sandbox`; stdin is closed without a prompt
(prompt capped at 128 KiB to stay under ARG_MAX).
Help explicitly confirms stdin only for stream-json, whose input envelope is UNVERIFIED.
Verified live (agy 1.5.23, harmless prompts in a scratch folder): `--mode plan` only
drafts a plan and asks for approval, so it never completes a job; `accept-edits` with
`--sandbox` edited a file and completed. No automatic approval flags are used. Verified
JSON shape: `{"conversation_id", "status": "SUCCESS", "response", "duration_seconds",
"num_turns", "usage"}`; a status other than `SUCCESS` fails the job. `error.message`,
`is_error` and `permission_denials` remain defensive candidate fields (not observed). Pretty JSON documents and
line-delimited fallback are bounded; malformed lines are counted. Approval/tool denial
messages become blocked without retry (subject to the existing output redaction/cap).
No interactive sessions, network jobs, configuration or credential reads were performed.
`gemini` is not installed per the supplied local facts and remains UNVERIFIED; there is
no job fallback to that binary. Existing Codex argv, stdin and environment policy remain unchanged.

## Step 9a local format evidence

Verified local format: codex-cli 0.173.0 rollout JSONL at `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl`. This is a version-scoped parser contract, not automatic discovery or app integration. No real transcript content is included here.

- Lines contain `timestamp` (ISO8601), `type`, `payload`, and `ordinal`.
- `session_meta.payload` includes `cli_version`, `originator` (`codex_exec`), `source` (`exec`, or a `{"subagent": {...}}` dict for subagent threads), `thread_source` (`user` / `subagent`), `id`, and `cwd`. Only `0.173.*` + `exec` + `user` is accepted; missing/unknown metadata fails closed.
- `response_item` messages have payload `type=message`, `role=developer|user|assistant`, and a `content` list of `input_text` / `output_text` objects with `text`. Assistant `phase` is `commentary` or `final_answer`. User content starting with `# AGENTS.md instructions` or `<environment_context>` is injected context, not speech. Exec prompts are always controller speech, never owner words.
- Other response payload types ignored: `reasoning` (encrypted), `function_call`, `function_call_output`, `custom_tool_call`, `custom_tool_call_output`, `additional_tools`, `agent_message`.
- `event_msg.payload.type=task_complete` carries `last_agent_message`, mirroring the final answer; used only as a per-turn fallback. Other events (`task_started`, `token_count`, `item_completed`, `turn_aborted`, etc.) are ignored. A user message begins a new turn.
- Other top-level types ignored: `turn_context`, `world_state`, `token_usage_record`, `inter_agent_communication_metadata`.
- Interactive/non-exec source values and other CLI versions remain UNVERIFIED. Gemini, hooks/context injection, automatic rollout discovery and app wiring are not done.


## Step 9b finished exec job wiring

Codex code and browse jobs retain the first well-formed `thread.started.thread_id` from stdout and expose it as optional `thread_id` in job status. After termination and output draining (including failure, cancellation and timeout), each job attempts at most one memory feed, only when memory is enabled and its CLI is installed. Gemini never feeds.

Lookup uses the CODEX_HOME actually passed to the child, or `~/.codex`, under `sessions/`. It checks only local start/end dates and the day before start, non-recursively, for exactly one regular, non-symlink `rollout-*-<thread_id>.jsonl` within the resolved sessions root. No match, ambiguity or escaping paths silently skip. It never scans unrelated rollouts.

The call is `feed-transcript --final --client codex --key pane:peer:<job UUID> --speaker peer <path>`, always without owner authority. The existing bundle-key format keeps scope `peer` (external/unknown counterpart), separate from the controller pane; the version-scoped parser assigns exec prompts to `controller` and final replies to `peer`, never owner. CLI defaults and the Claude path remain unchanged. Enablement, lookup and feeding are injectable for temporary-home tests.

Interactive Codex panes, automatic scanning of other rollouts, Gemini memory, hooks/context injection and tokens remain not done/UNVERIFIED. Swift changes have synthetic XCTest coverage but XCTest execution is pending the user's run.

## Step 10 automation gate audit

Step 10 status (supersedes the planned wording in row 10): refusal gates implemented
for schedule registration, resume/auto-resume, restore-all, automated account
switch/retry, switch-resume, compact/rename, restart notice reservations,
permission/folder-trust adapters and answers, delayed keys and mobile commands.
Every gate uses the app-owned launch client and existing
`FloatClientAdapters.readinessRefusal(for:)` (`readiness_unavailable`).
Legacy nil and explicit Claude retain their existing branches. Permission adapters
for non-Claude remain unavailable (human approval directly in the pane only).
Cross-account switching and quotas for non-Claude are **not done**. No new approvals,
hooks, settings, UI, or exec-job changes are included.

`F/` below means `macos/Sources/Features/Float/`. “To open” entries are future
verification candidates, not authorization to implement them in this step.
Role reservations without a current pane remain data-only; every later delivery
re-resolves the role and checks the actual pane before consuming the slot.

| Automation entry point | Audit result | Evidence (file:line) | To open for Codex/Gemini |
|---|---|---|---|
| MCP dispatch (including browser/controller tools) | Verified peer binding required; blanket Codex/agy refusal superseded by 2026-12-04 pane MCP implementation | `F/Browser/FloatControlServer.swift`; `F/FloatProcessTable.swift` | Live transport validation; individual readiness-dependent tools still refuse |
| Controller send / idle nudges / panes_list state | Controller send: supervised Codex only in verified `done` (2026-12-04), agy refused with `completion_signal_unavailable`; other idle nudges still gated | `F/FloatController.swift` `sendText`; `F/FloatClientState.swift` `sendRefusal` | Live Codex round trip |
| Close, including force; automatic close | Controller pane_close: process-state rule since 2026-12-04 follow-up (unknown/running need force). Automatic close: still gated | `F/FloatPaneClose.swift`; `F/FloatPaneAutoClose.swift:132` | — |
| Unattended update, including forced/quiet/scheduled apply | Already gated | `F/FloatUpdater.swift:130` | — |
| schedule_add: caller, explicit pane and current role holder; refusal precedes store.add/event | Gated now | `F/FloatSchedule.swift:219` | Verified readiness and role-to-pane launch binding at registration and delivery. |
| Scheduled send and delivery-slot reservation | Already gated | `F/FloatSchedule.swift:314` | —; the slot is updated only after the live gate. |
| pane_resume; fresh recheck before trust writes/typing | Gated now | `F/FloatController.swift:603`; `F/FloatController.swift:643` | Verified exact session ownership, client resume command and fresh shell/readiness evidence. |
| Auto-resume watchdog (before retry-book changes) | Gated now | `F/FloatAutoResume.swift:189` | Verified client exit/failure lifecycle and exact resume binding. |
| sessions_restore_all: persisted layout and preset client; failed row before profile/open | Gated now | `F/FloatSessionsRestore.swift:26`; `F/FloatSessionsRestore.swift:51` | Verified namespaced session identity and exact resume binding; never adopt Claude status. |
| Automated account switch / cloud-token relaunch; before guard/book/profile/trust/signal effects | Gated now | `F/FloatAccountSwitcher.swift:82`; `F/FloatCloudLoginRelaunch.swift:210` | Verified client-specific account/profile isolation, session binding and quota semantics. |
| Cloud login/token-move reservations, decision and retry book | Gated now | `F/FloatCloudLoginRelaunch.swift:94`; `F/FloatCloudLoginRelaunch.swift:160`; `F/FloatCloudLoginRelaunch.swift:221` | Verified client credential/profile isolation and exact restart/session/readiness contract. |
| Switch exit callback, launch completion, fresh retry and delayed Ctrl-C | Gated now | `F/FloatAccountSwitcher.swift:158`; `F/FloatAccountSwitcher.swift:240`; `F/FloatAccountSwitcher.swift:280` | Verified client process ownership, restart protocol and fresh readiness at each callback. |
| Switch-resume line reservation, arm, notice typing and delayed/retried Enter | Gated now | `F/FloatSwitchResume.swift:150`; `F/FloatSwitchResume.swift:199`; `F/FloatSwitchResume.swift:228` | Verified prompt-submit/lifecycle events, readiness and exact resumed-session binding. |
| Update-resume nudge | Already gated | `F/FloatUpdateResume.swift:161` | — |
| Pre-restart notices, including hook-only notice-file reservations | Gated now | `F/FloatPreNotice.swift:59` | Verified per-client notice transport/lifecycle and readiness; no Claude hook fallback. |
| Auto-compact eligibility/live recheck and final typer | Gated now | `F/FloatAutoCompact.swift:165`; `F/FloatAutoCompact.swift:328` | Verified context measurement, compact command, lifecycle/readiness and submit confirmation. |
| Automatic /rename after launch | Gated now | `F/FloatPaneRoles.swift:209` | Verified client rename command and fresh idle/readiness evidence. |
| Permission adapter: non-Claude screen is unavailable; no prompt event from Claude parser | Gated now | `F/FloatPermissionPrompt.swift:163` | Verified versioned exact prompt/approval event schema and client keystroke semantics; separate permission review. |
| pane_answer_prompt, owner request flow and delayed Enter | Gated now | `F/FloatPromptAnswer.swift:560`; `F/FloatPromptAnswer.swift:675`; `F/FloatPromptAnswer.swift:576` | Verified exact prompt/approval schema, stale-hash binding and owner-only denials; no new auto-approvals. |
| Folder-trust automatic digit and delayed Enter | Gated now | `F/FloatPermissionPrompt.swift:181`; `F/FloatPermissionPrompt.swift:185` | Verified exact folder-trust schema, canonical folder ownership and client approval semantics; separate permission review. |
| Mobile/remote text; mobile idempotency reservation released on refusal | Already gated | `F/FloatMobileCommands.swift:213`; `F/FloatMobileCommands.swift:120` | — |
| Mobile prompt answer and account switch | Gated now | `F/FloatMobileCommands.swift:230` | Verified prompt schema for answers; verified account isolation/session/readiness for switching. |
| Mobile resume | Gated now (shared resume gate) | `F/FloatMobileCommands.swift:254` | Verified exact session binding and lifecycle/readiness, same as pane_resume. |
| Cloud connect /login typing | Already gated | `F/FloatCloudConnect.swift:89`; the existing live nudge gate runs before the human menu flow types /login. | — |
| To-do task delivery / dream idle work | Already gated | `F/FloatTodoDelivery.swift:130`; `F/FloatDreamTrigger.swift:280` | — |
| peer_send / inbound peer requests | Not applicable: no pane typing | `F/FloatPeerService.swift:832`; peer requests become untrusted to-dos excluded from FloatTodoDelivery. | — |
| remote_send | Not applicable: transport writes remote inbox.jsonl, not pane input | `F/FloatRemoteTools.swift:118`; `F/FloatRemoteRelay.swift:32`; any downstream local to-do delivery uses its live gate. | — |
| list_refresh / list refresh timer | Not applicable: refreshes data/isolated collector process, no pane input | `F/FloatLists.swift:342`; `F/FloatLists.swift:592` | — |
| choice_suggest / assistant flows | Not applicable to pane typing: isolated inference / browser guard | `F/FloatChoiceTools.swift:352`; `F/FloatAssistant.swift:20`; browser dispatch requires verified pane MCP identity. | — |
| FloatAutoSwitch.closeSpentPanes / automatic quota switching | Not applicable: no such symbol or entry point in this worktree | Repository-wide Swift grep found no FloatAutoSwitch or closeSpentPanes. Existing automatic close and switch paths are covered above. | — |
| Human menu/account switch, direct terminal input, preset/new-pane launch and saved layout initial launch | Not applicable: explicit human/startup launch paths retained | `F/FloatMenu.swift:293`; `F/FloatLayoutRestorer.swift:117`; step 7 fresh non-Claude restoration remains unchanged; no automated resume binding is inferred. | — |
| client_exec_* jobs | Not applicable: separate managed job identity | FloatClientJobs.swift is unchanged; no exec approvals, argv or permission policies changed. | — |

### Step 10 validation limits

Follow-up runtime fixtures (2026-12-03, **authored; XCTest not run in this session**):
`FloatClientAutomationRuntimeTests` in `FloatClientAutomationGateTests.swift` calls
the real entry points with an app-owned Codex launch and paired legacy nil / explicit
Claude launches. The original Boundary tests and the historical validation notes
below are retained. This follow-up supersedes their statement that *all* of these
paths have only source coverage; it does not claim live-client integration coverage.

| Path | New executable tests / observed boundary |
|---|---|
| pane_resume | `testRuntimePaneResumeRefusesBeforeRootReadOrGuard`: Codex returns `readiness_unavailable`, never reads the shell root or acquires the resume guard; both Claude cases acquire and release the real guard around a refused background decision. |
| typeResume fresh recheck | `testRuntimeTypeResumeRechecksBeforeFactsTrustOrTyping`: Codex never gathers facts or writes trust/input/events; Claude reaches a successful pure decision and then the missing-model refusal. |
| auto-resume observe | `testRuntimeAutoResumeObservePreservesBookAndNeverCallsResumerForCodex`: seeded failure book stays identical for Codex; Claude marks pending and invokes the existing resumer seam. |
| non-interactive account switch | `testRuntimeAccountSwitchRefusesBeforeGuardProfileOrLaunchMutation`: Codex never acquires the switch guard, prepares a profile, writes trust/input/events, changes launch or switch-start time; Claude acquires the real guard and then refuses the missing model. |
| auto-compact live gate | `testRuntimeCompactLiveGateRefusesBeforeShellProbe`: Codex returns the refusal before root/process evidence; Claude reaches the existing no-live-Claude decision. |
| role /rename | `testRuntimeRoleRenameRefusesBeforeRenameBookTypingOrEvent`: actual apply loop; Codex performs no rename-book/transport/event write; Claude reaches all three through intercepted book and input transports. |
| permission screen / prompt event | `testRuntimePermissionScreenReturnsUnavailableForCodex`: actual current/scan path, no parsed prompt, reported-book entry or event for Codex; Claude reports the prompt. |
| folder-trust digit / delayed Enter | `testRuntimeFolderTrustRefusesBeforeBookDigitEventAndDelayedEnter`, `testRuntimeFolderTrustDelayedEnterRechecksLaunch`: Codex never mutates the trust-handled book or queries trusted logins; Claude sends digit and delayed Enter. A Claude-to-Codex change before the actual queued callback suppresses Enter and leaves book/events unchanged. Trusted-login evidence is injected; no new approval policy is introduced. |
| pane_answer_prompt / delayed Enter / askOwner | `testRuntimePromptAnswerRefusesWithoutDigitEventOrDelayedEnter`, `testRuntimePromptAnswerDelayedEnterRechecksLaunch`, `testRuntimeAskOwnerRefusesBeforePendingOrQuestion`: Codex has no key/event/pending mutation; Claude uses the existing **deny** option and delayed Enter. Owner requests use the test host's existing no-channel transport: Claude reserves a real pending handle and expires it; Codex never reserves one. No owner is contacted. |
| switch-resume setLine / arm / typeLine | `testRuntimeSwitchResumeSetLineArmAndTypeLineRefuseWithoutMutation`: Codex leaves line/watch/submit books empty; Claude reserves all three and types once. |
| switch-resume tick / submit retries | `testRuntimeSwitchResumeTickRechecksBeforeWatchConsumptionOrTyping`, `testRuntimeSwitchResumeTickRechecksBeforeDelayedAndRetriedEnter`: seeded Claude work changes to Codex before the real tick/submit callback; books, events and keys stay unchanged. Claude consumes the notice and sends initial/retried Enter. The submit callback's existing `now` argument advances the retry window deterministically. |
| pre-restart notice deliver | `testRuntimePreRestartNoticeRefusesBeforeFilesOrEvent`: hook-only delivery still refuses Codex before directory/key/notice creation; Claude writes unique temporary fixture files and records delivery. |
| cloud login/token reservations | `testRuntimeCloudLoginAndTokenReservationsRefuseWithoutPendingMutation`: both real enumeration loops; the pending observer detects even transient insert/remove mutations. Codex makes none; Claude reserves before the missing-session decision drops the entry. |
| cloud decision / retry | `testRuntimeCloudDecisionAndRetryRefuseBeforeRetryBookMutation`: Codex drops before credential access and changes neither pending nor refusal count; Claude returns wait and reserves retry state. A later Codex recheck preserves seeded pending/count state. |
| mobile answerPrompt / switchAccount | `testRuntimeMobileAnswerPromptAndSwitchAccountRefuseBeforeEffects`: actual live commands; Codex refuses both without effects; Claude sends the existing deny digit/Enter, and account switching acquires the real switch guard before the missing-model refusal. |

The fixture's `SurfaceView.init(automationFixture:launch:screen:)` calls the existing
`OSSurfaceView.init(id:frame:)` (notification registration only). It does not call
`ghostty_surface_new`, construct `Ghostty.Surface`, or create a PTY/process/renderer.
A `TerminalController` receives this existing fixture tree and the test host's
already-loaded app; `BaseTerminalController` therefore skips its real surface
initializer. No window is shown. The suite requires the normal Floaterm Test app
host and main-thread execution; it does not bootstrap a separate Ghostty app.
All mutable seams default to nil under `#if DEBUG`; teardown resets them, stops
fixture timers and restores the monitor's prior in-memory row. Input, event,
profile preparation and trust-write entry points are intercepted. Account refresh is
intercepted before lazy profile-store initialization so it cannot persist real login
metadata. Release paths
retain their original behavior. No hook/settings/approval changes are made.

**Still structural-only client gates (model-required exception):**

- Account-switch successful completion, process-exit callback, `confirmLaunch` retry,
  and each delayed automated Ctrl-C. These closures capture a real `Ghostty.Surface`
  after `switchPane`'s non-optional model guard. There is no existing model fake;
  constructing one would create a real terminal. The nearest existing pure decisions
  are exercised by `testModelRequiredSwitchExitAndCompletionDecisions`
  (`FloatSwitchExitStart.decide` and `FloatSwitchTypeGate.refusal`). They do **not**
  prove the client rechecks, signals, trust writes or delayed keys in those closures.
- `FloatPaneTyper.submit`'s final client gate is after its real-model guard.
  `testModelRequiredCompactTyperAndPureTextDecision` calls the real typer (false,
  no transport/event/write for all three clients) and its existing pure text
  validation. It deliberately does **not** count that earlier model refusal as
  runtime coverage of the client gate. The auto-compact live gate above is covered.

The successful PTY typing / trust-write tail of `typeResume`, account switching,
cloud relaunch and mobile account switching remains unverified with a live client.
No real Codex/Gemini or Claude process is launched. This session ran Swift syntax
parsing and diff/static checks only; no xcodebuild, XCTest or commit was run.
The historical XCTest counts below predate these additions and do not validate them.

Historical step 10 validation (retained):


`FloatClientAutomationGateTests` adds executable synthetic launch fixtures for
own-pane/explicit-pane/role schedule registration and layout/preset restore-all.
They assert refusal before schedule persistence/profile access/open planning and
retain nil/Claude cases. Paired `testCodex*Boundary` / `testClaude*Boundary` cases
check the source boundaries for every other new gate with the same launch fixtures;
these are structural contracts, **not live no-keystroke integration tests**.
Existing Claude tests and golden fixtures are unchanged. The source mirror helper
is used for boundary checks; no real credentials or launched client are required.

Maintainer validation (2026-12-03): the full macOS XCTest suite built and ran; 1934 passed, 3 failed (6 skipped)
under full-suite load (two timing-sensitive existing tests and one step 9b timing fixture). Rerun in isolation,
FloatClientJobsTests, FloatClientAutomationGateTests and FloatCollectorRunnerTests passed (97/97), and
FloatRemoteHostsTests passed; the step 9b fixture was made deterministic.
UNVERIFIED: live refusal/no-side-effect behavior with a real Codex/Gemini pane and Claude runtime equivalence
(including delayed callbacks). The requested per-path runtime no-side-effect XCTest coverage remains incomplete
for the source-boundary-only paths; this is not a release-gate pass.

### Step 10 new XCTest names

Behavior fixtures (refusal/persistence/profile/open planning):

- `testCodexScheduleOwnPaneRefusesWithoutReservation`
- `testClaudeScheduleOwnPaneIsUnchanged`
- `testCodexScheduleExplicitPaneRefusesWithoutReservation`
- `testClaudeScheduleExplicitPaneIsUnchanged`
- `testCodexScheduleRoleRefusesWithoutReservation`
- `testClaudeScheduleRoleIsUnchanged`
- `testCodexRestoreLayoutRefusesBeforeProfileOrOpen`
- `testClaudeRestoreLayoutIsUnchanged`
- `testCodexRestorePresetRefusesBeforeProfileOrOpen`
- `testClaudeRestorePresetIsUnchanged`

Structural contracts (Codex refusal policy + guard before effect; nil/Claude pass-through policy):

- `testCodexResumeBoundary` / `testClaudeResumeBoundary`
- `testCodexResumeRecheckBoundary` / `testClaudeResumeRecheckBoundary`
- `testCodexAutoResumeBoundary` / `testClaudeAutoResumeBoundary`
- `testCodexAccountSwitchBoundary` / `testClaudeAccountSwitchBoundary`
- `testCodexAccountSwitchCompletionBoundary` / `testClaudeAccountSwitchCompletionBoundary`
- `testCodexAccountSwitchExitBoundary` / `testClaudeAccountSwitchExitBoundary`
- `testCodexAccountSwitchRetryBoundary` / `testClaudeAccountSwitchRetryBoundary`
- `testCodexAccountSwitchDelayedInterruptBoundary` / `testClaudeAccountSwitchDelayedInterruptBoundary`
- `testCodexCompactBoundary` / `testClaudeCompactBoundary`
- `testCodexCompactTypingBoundary` / `testClaudeCompactTypingBoundary`
- `testCodexRenameBoundary` / `testClaudeRenameBoundary`
- `testCodexPermissionAdapterBoundary` / `testClaudePermissionAdapterBoundary`
- `testCodexPromptAnswerBoundary` / `testClaudePromptAnswerBoundary`
- `testCodexPromptDelayedEnterBoundary` / `testClaudePromptDelayedEnterBoundary`
- `testCodexPromptAskOwnerBoundary` / `testClaudePromptAskOwnerBoundary`
- `testCodexFolderTrustBoundary` / `testClaudeFolderTrustBoundary`
- `testCodexFolderTrustDelayedEnterBoundary` / `testClaudeFolderTrustDelayedEnterBoundary`
- `testCodexSwitchResumeTypingBoundary` / `testClaudeSwitchResumeTypingBoundary`
- `testCodexSwitchResumeReservationBoundary` / `testClaudeSwitchResumeReservationBoundary`
- `testCodexCloudLoginReservationBoundary` / `testClaudeCloudLoginReservationBoundary`
- `testCodexCloudTokenReservationBoundary` / `testClaudeCloudTokenReservationBoundary`
- `testCodexCloudRelaunchDecisionBoundary` / `testClaudeCloudRelaunchDecisionBoundary`
- `testCodexCloudRelaunchRetryBoundary` / `testClaudeCloudRelaunchRetryBoundary`
- `testCodexSwitchResumeArmBoundary` / `testClaudeSwitchResumeArmBoundary`
- `testCodexSwitchResumeDelayedEnterBoundary` / `testClaudeSwitchResumeDelayedEnterBoundary`
- `testCodexSwitchResumeNoticeBoundary` / `testClaudeSwitchResumeNoticeBoundary`
- `testCodexRestartNoticeBoundary` / `testClaudeRestartNoticeBoundary`
- `testCodexMobilePromptBoundary` / `testClaudeMobilePromptBoundary`
- `testCodexMobileAccountSwitchBoundary` / `testClaudeMobileAccountSwitchBoundary`
