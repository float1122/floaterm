# All AI coding clients in Floaterm

Status: incremental implementation. 2026-12-04: per-launch pane MCP registration and verified-ancestry authorization implemented for Codex/Antigravity; live transport and MCP instructions visibility UNVERIFIED. Historical investigation notes below retain their original scope.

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
| Browser/todos/notes MCP | Full | Implemented: per-launch TOML overrides + bundled-helper/pane ancestry; synthetic tests authored, live round trip UNVERIFIED | Antigravity: per-session settings + bundled-helper/pane ancestry implemented; settings consumption/topology/live round trip UNVERIFIED. Standalone gemini unsupported | Unavailable by default |
| Cross-client controller role | Full | Existing pane designation/role checks after verified binding; runtime UNVERIFIED | Same for agy; runtime UNVERIFIED | Unavailable by default |
| Controller task/result | Full | Degraded: exec jobs first; interactive send only with fresh readiness | Degraded: exec after verification; same readiness gate | Human input only |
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
- Antigravity 1.5.23 `agy --help` documents `--settings` as a JSON object or file
  of session-only settings that are never saved. `agy mcp --help` and
  `agy mcp add --help` confirm stdio command/args and repeatable `--env KEY=value`.
  The installed executable's bundled **MCP Servers (`mcp_config.json`)** document
  describes `mcpServers` entries with `command`, `args` and `env`; it also says
  the Language Server spawns stdio helpers. Floaterm passes
  `--settings '{"mcpServers":{"floatterm-browser-<pane UUID lowercase>":{"command":"<bundled helper>","args":[],"env":{"FLOATTERM_PANE_ID":"<pane UUID>"}}}}'`.
  **UNVERIFIED:** whether this settings overlay accepts/merges the documented
  MCP map, its precedence over an existing server, and whether that Language
  Server stays under the pane shell. The bundled MCP document specifies a
  separate global file, so help/schema evidence alone is not proof the overlay
  reaches the MCP manager. No global registration or plugin installation is
  substituted. Standalone `gemini` receives no guessed MCP flags.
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

## Incremental implementation plan

Each step is a separate reviewable change; no step requires completing later adapters. All tests use synthetic/sanitized fixtures and temporary roots. Future macOS tests run through `float/xctest.sh -only-testing:GhosttyTests/<Suite>`; no tests or builds were run for this document.

| Step | Small deliverable | Independent acceptance / tests to add |
|---|---|---|
| 1 | Optional client discriminator and capabilities, no behavior changes | New FloatClientTests: old preset/layout decoding, exact legacy round-trip commands, unknown client preservation; existing FloatLayoutTests |
| 2 | Adapter dispatch with Claude delegating to existing functions | Golden launch/environment bytes across default/designated/token/resume cases; FloatTests, FloatPaneOpenTests, FloatResumePlanTests; confirm legacy arbitrary presets unchanged |
| 3 | Explicit Codex/Gemini/custom launch configuration; preset/default-client and onboarding UI | Arg quoting, missing executable, inherited-env isolation, per-pane persistence; UI render, onboarding without Claude, and layout restore checks; Gemini options remain disabled until help verified |
| 3b | Gemini adapter via the installed Antigravity CLI (`agy`): interactive pane launch, and `agy -p --output-format json` headless jobs. Gemini CLI (`gemini`) stays UNVERIFIED until installed | Help/version recorded first; argv quoting; no Claude env; headless result decoding from fake fixtures; shell tool denial reported as blocked, never bypassed (no `--dangerously-skip-permissions`) |
| 4 | Implemented: bounded controller-only Codex exec jobs without pane MCP; macOS XCTest run pending. Local help: codex-cli 0.173.0; event schema UNVERIFIED, decoded defensively | Fake executable/event fixtures: stdin, output cap, split/malformed JSONL, stderr, nonzero exit, deadline/cancel, concurrency and no duplicate retries; caller authorization and cwd validation |
| 4b | Step 4c: browse-only `--approve-for-me` routes approvals through automatic review with explicit `-s workspace-write`; code argv unchanged. Safety preamble also forbids entering card numbers. Snapshot `approvals` retains bounded, redacted verbatim JSONL events, newest kept; `approval_count` counts detected events; code jobs return empty/zero. Defensive nested type/decision detection on stdout and stderr; complete lines only, at most 256 records within the output byte cap. Existing overlong-line omission applies before detection (omitted lines cannot be counted); refusals retain `blocked` / `approval_required` and the human-pane alternative. No bypass flags or config overrides | LOCAL: maintainer verified Codex CLI 0.173.0 `exec --help`; fake-executable tests added. UNVERIFIED: exact approval event names/schema, actual browser round trip and runtime preamble compliance; macOS tests await maintainer execution. This supersedes the step-4b no-auto-review decision below |
| 5 | Implemented per-launch MCP overrides: Codex `-c` / `--no-daemon`, Antigravity `--settings`; no user config writes. Existing temporary-home registration utility retained, not called by pane launches | Golden argv/quoting/env fixtures added. Local help + agy bundled stdio schema inspected; agy settings consumption and live helper env/topology UNVERIFIED |
| 6 | Implemented kernel peer PID + exact bundled helper + recorded shell PID/start ancestry for app-owned Codex/Gemini launches. Custom/unknown refused; Claude auth unchanged. All readiness/automation gates remain unchanged | Existing refusal fixtures updated to paired verified-binding allow / spoof, wrong pane, PID reuse, unrelated/daemon, wrong helper denials. Real browser/todo/note round trips and XCTest execution UNVERIFIED |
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
close/update. Human-confirmed updates retain their existing path. Claude and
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
| Controller send / idle nudges / panes_list state | Already gated | `F/FloatController.swift:755`; `F/FloatController.swift:366` | — |
| Close, including force; automatic close | Already gated | `F/FloatPaneClose.swift:66`; `F/FloatPaneAutoClose.swift:132` | — |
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
