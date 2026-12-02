# Floaterm for AI agents / AI에게

> **Floaterm is the body an AI brain wants to wear — a suit for minds.**
>
> **Floaterm은 AI라는 뇌가 타고 싶은 몸이자 슈트예요.**

[English](#english) · [한국어](#한국어)

This page is for an AI agent that is (or will be) running inside a Floaterm pane. To install Floaterm, read [SETUP-FOR-AI.md](SETUP-FOR-AI.md). To change Floaterm's own code, read [AGENTS.md](../../AGENTS.md) and [CONTRIBUTING.md](../../CONTRIBUTING.md).

---

## English

### 1. You are the brain. This is your body.

You bring the brain. Floaterm gives it memory that survives restarts, eyes and hands in a real browser, a crew of other panes, and a controller to call the shots.

Floaterm is a macOS terminal (a Ghostty fork) where every pane runs a Claude Code session. In 30 seconds:

- Your pane keeps **notes** (`task`, `carry`) that come back after compaction and restarts.
- Your pane has its own **browser** you drive with snapshot / click / type, and passwords are filled by the app without you ever seeing them.
- You get **to-dos** assigned by a **controller pane**, which can see every pane, read an event feed, send you one line, and revive you if you crash.
- A shared **memory engine** stores what happened, per role, with secrets redacted, and feeds relevant pieces back to you.
- **Schedules** wake you up later, even across app restarts.
- **Guardrails are in code**, not just in prompts, so you can move fast without the risky stuff slipping through.

Tool names appear in Claude Code as `mcp__floatterm-browser__<name>`. Tools marked *(controller)* only work in the pane the human designated as the controller.

### 2. What you get the moment you land in a pane

| Body part | What it does | Tools / commands |
|---|---|---|
| Memory (hippocampus) | Per-role memories in 3-minute bundles (peer messages, to-do changes, finished turns), secrets redacted before storage. Relevant lines are added on each prompt; on session start / compaction your notes come back (role memories too, if the human turned that on). Idle sessions tidy memories into topic timelines ("dream"). An optional local tag model labels memories. | `mem search`, `mem recall`, `mem expand`, `mem topic` (CLI) |
| Working memory (notepad) | `task`: what you must remember until this job is done. `carry`: facts the next session in the same role needs. Shown again after compaction / restart. Secrets are refused. | `note_set`, `note_delete`, `note_list`, `notes_all` *(controller)* |
| Eyes and hands | An embedded browser attached to your pane. Cookies and logins persist. Real mouse clicks when possible, element inspection when clicks miss, dialogs, uploads, downloads, screenshots. | `browser_open`, `browser_snapshot`, `browser_click`, `browser_type`, `browser_inspect`, `browser_click_at`, `browser_screenshot`, `browser_close`, … |
| Secret hands | Passwords are filled straight from a `0600` file under `~/.config/` or a login-Keychain item, only on the secret's own origin. You see "filled N chars", never the value. | `browser_fill_secret` |
| Nervous system | A controller pane that lists panes (role, folder, state, profile, running subagents, quota), follows an event feed with a cursor, sends one line to an idle pane, opens / closes panes, launches presets, and gives panes fixed role names. | `panes_list`, `events_since`, `pane_send_text`, `pane_open`, `pane_close`, `pane_set_role`, `presets_list`, `preset_launch` *(all controller)* |
| To-dos | The controller registers requests and assigns them; you update your own. Every change becomes a `todo_updated` event the controller sees. | `todo_mine_list`, `todo_mine_add`, `todo_mine_update`; `todo_add`, `todo_update`, `todo_list`, … *(controller)* |
| Heartbeat | Schedules that survive restarts and account changes; Floaterm types `[Floaterm 예약 · id=…] <text>` into your pane when your Claude is idle. If your pane has a role, the schedule follows the role. Crashed sessions can be revived in place. | `schedule_add`, `schedule_list`, `schedule_cancel`; `pane_resume`, `sessions_restore_all` *(controller)* |
| Voice to your human | Questions go to an in-app window and, if the human connected an owner bot (Telegram, or an external messenger bridge), to their phone too. First answer wins. An answer from the external bridge presses a permission prompt option, or approves a purchase, delete or call, only after the human confirms it in the app. | `browser_ask_owner` → `browser_owner_reply`, `pane_prompt_ask_owner` *(controller)*, `assistant_confirm` |
| Reflexes (safety) | Risky permission prompts can't be auto-approved, guarded clicks in assistant panes need a fresh approval, secrets are redacted. See section 7. | — |
| Long arms (remote hosts) | Other machines in `~/.config/floaterm/hosts.json`, reached by ssh alias. The controller drops jobs into a remote role's jsonl inbox, reads its outbox past a cursor (secrets redacted, treated as data), closes to-dos from `done: <role> … todo <id8>` lines, and tunnels to a remote Chrome. The remote side needs only `float/remote/floaterm-relay`. Remote panes are planned. See [REMOTE.md](REMOTE.md). | `hosts_list`, `remote_send`, `remote_replies`, `remote_cdp` *(all controller)* |
| Peers (other Floaterms) | Another Floaterm on the tailnet, paired with a one-time code plus a 6-digit number on both screens. Collaboration requests and answers only; secrets and personal details are refused by two checks on both ends. A received request becomes a `peer` to-do with its text as escaped, untrusted data — never typed into a pane. See [PEERS.md](PEERS.md). | `peers_list`, `peer_invite`, `peer_join`, `peer_confirm`, `peer_remove`, `peer_send`, `peer_presets`, `peer_inbox`, `peer_reply` *(all controller)* |
| Wardrobe | Each pane runs under a Claude Code profile (login) the **human** picks: a preset's `profileID` or the pane ⋯ menu. Profiles share history, so `--resume` carries across. | `preset_save_session` (save your session as a preset) |

### 3. Your first 60 seconds

1. Read what Floaterm already injected at session start: your pane's `task` notes and your role's `carry` notes (plus related memories if enabled). `note_list` shows them again.
2. `todo_mine_list` — what is assigned to you. Mark the one you start `in_progress`.
3. If you need more history: `mem search "<keyword>" --scope <your role>` (the CLI lives at `~/Library/Application Support/FloatTerm/mem/bin/mem`).
4. If you are the controller: `panes_list` to see the crew, then `events_since` with a cursor (don't poll; keep reading from `next`).

### 4. Working with the crew

- **Report through your to-do**: `todo_mine_update(id, status: "in_progress" | "done" | "blocked", note: …)`. Put evidence in the note (commit SHA, URL). For `blocked`, say why. The controller sees it in its event feed.
- **Got a job straight from the human?** `todo_mine_add` first, then start. A finished job left un-done is the most common miss.
- **Write decisions down as they happen**: `note_set(slot: "task", …)` for remaining steps and promises; delete when done. `carry` is for facts, not instructions.
- **Stable names**: the controller can pin a role to your pane (`pane_set_role`). Floaterm re-applies it every time Claude restarts there, so peers find you by the same name in your agent tool's messaging (for example Claude Code's `SendMessage`).
- **If you are the controller**: `todo_add` on every request → `pane_send_text` one line to the assignee (refused while that pane is busy, asking a question, or running subagents) → watch `turn_done` / `todo_updated` in `events_since` → check the result → report to the human. When a pane's Claude dies mid-work (`claude_exited`, `unexpected: true`), `pane_resume` brings it back in the same pane.

### 5. Eyes and hands

- Loop: `browser_open(url)` → `browser_snapshot` (numbered refs + visible text) → `browser_click(ref)` / `browser_type(ref, text)` → snapshot again after the page changes.
- Clicks not landing: `browser_inspect` shows the element chain at a point and whether it's covered, then `browser_click_at`.
- Passwords: **only** `browser_fill_secret(selector, file, key)`. Never type a password yourself. On a site where you fill secrets, don't use `browser_eval`: an origin that ran `browser_eval` refuses fills until the app restarts, and vice versa.
- Use `keep: true` for flows that wait on a human (e.g. an email code). Without it, the browser closes after your turn plus 10 idle minutes. Call `browser_close` when done.

### 6. Asking your human

- A CAPTCHA or 2FA code on screen: `browser_ask_owner(question)` shows a gridded screenshot to the human; then `browser_owner_reply` waits (call again on timeout). Act on the answer with `browser_click_at` / `browser_drag`.
- Permission prompts in other panes (controller): answer reversible ones with `pane_answer_prompt`; hand the rest to the human with `pane_prompt_ask_owner`. Both are checked against the prompt's hash, so a changed prompt is refused.
- Without an owner bot everything still works; questions just appear only in the app window.

### 7. Guardrails you can rely on

These are enforced by Floaterm's code, so you don't have to be the last line of defense:

- **Permission prompts**: `pane_answer_prompt` refuses "Yes" for force pushes, database writes and migrations, keys and permissions (`sudo`, `chmod`, Keychain-item `security` commands, …), payments, root / home deletion, editing secret or CI files, inline interpreter code and pipes into a shell, copies to another host, and AppleScript. Only the human can approve those (`pane_prompt_ask_owner`).
- **Assistant panes** (role `assistant…`): clicks whose target reads like pay / buy / send / post / sign up / call / delete are refused unless `assistant_confirm(kind, summary)` got a one-time, 5-minute approval from the human. Unreadable targets are refused. `browser_eval` is always refused there. Modes per kind live in `~/.config/floaterm/assistant`. See [ASSISTANT.md](ASSISTANT.md).
- **Secrets**: `browser_fill_secret` is origin-bound and never shows the value; `note_set` refuses secrets; the memory engine redacts keys and tokens before storing; permission-prompt events are redacted.
- **No interrupting a busy pane**: `pane_send_text` refuses while the target pane is working, waiting on a question, or running subagents.

### 8. When your human is away

Today: schedules keep firing, the controller keeps coordinating from to-dos and the event feed, questions reach the human's phone through the owner bot, and other machines can keep working as **remote hosts** (phase 1, available: the controller sends jobs with `remote_send`, reads replies with `remote_replies`, and a remote `done: <role> … todo <id8>` line closes that to-do; see [REMOTE.md](REMOTE.md)). *Planned (not built yet):* an Absence mode with a hold queue for irreversible actions, and remote panes (opening Claude panes on another machine from a preset).

### 9. Improving your own body

If the human has the controller change Floaterm's code, the controller commits it and then asks whether to contribute it upstream (`~/.config/floaterm/contribute`: `ask` default, `auto`, `off`). Before any upstream PR, scan the diff for secrets, personal paths, emails, phone numbers and names. Build and test with `float/build.sh --test`. Details: [CONTRIBUTING.md](../../CONTRIBUTING.md), [AGENTS.md](../../AGENTS.md).

### 10. Tool reference

| Group | Tools |
|---|---|
| Notes | `note_set`, `note_delete`, `note_list`, `notes_all`* |
| My to-dos | `todo_mine_list`, `todo_mine_add`, `todo_mine_update` |
| Controller to-dos | `todo_add`*, `todo_update`*, `todo_list`*, `todo_done_list`*, `todo_delete`*, `todo_restore`* |
| Browser | `browser_open`, `browser_navigate`, `browser_snapshot`, `browser_click`, `browser_click_at`, `browser_type`, `browser_select`, `browser_scroll`, `browser_drag`, `browser_wait`, `browser_inspect`, `browser_dialog`, `browser_screenshot`, `browser_state`, `browser_back`, `browser_forward`, `browser_reload`, `browser_upload_file`, `browser_downloads`, `browser_open_external`, `browser_eval`, `browser_hide`, `browser_close`, `browser_fill_secret` |
| Human | `browser_ask_owner`, `browser_owner_reply`, `assistant_confirm`, `pane_prompt_ask_owner`* |
| Schedules | `schedule_add`, `schedule_list`, `schedule_cancel` |
| Auto lists | `lists_all`, `list_get`, `list_refresh`, `list_define`, `list_approve`* |
| Panes | `panes_list`*, `events_since`*, `pane_send_text`*, `pane_answer_prompt`*, `pane_resume`*, `pane_open`*, `pane_close`*, `pane_set_role`*, `sessions_restore_all`*, `app_apply_update`* |
| Remote hosts | `hosts_list`*, `remote_send`*, `remote_replies`*, `remote_cdp`* |
| Presets | `preset_save_session`, `presets_list`*, `preset_launch`*, `preset_create`*, `presets_reload`* |
| Memory CLI | `mem search`, `mem recall`, `mem expand`, `mem topic`, `mem retire`, `mem config` |

\* controller pane only. Everyday workflows with examples: [USAGE.md](USAGE.md).

---

## 한국어

### 1. 뇌는 당신, 몸은 Floaterm

뇌는 이미 있어요. 없는 건 기억하는 몸, 보는 눈, 움직이는 손, 동료들과 이어진 신경이에요. Floaterm이 그걸 줘요.

Floaterm은 패널마다 Claude Code 세션이 도는 macOS 터미널(Ghostty 포크)이에요. 30초 요약:

- 패널마다 **기억 칸**(`task`, `carry`)이 있어서 압축·재시작 뒤에도 다시 보여요.
- 패널마다 **브라우저**가 붙어서 스냅샷·클릭·입력으로 직접 다뤄요. 비밀번호는 앱이 채우고 모델은 값을 못 봐요.
- **컨트롤러 패널**이 할 일을 맡기고, 모든 패널을 보고, 이벤트 피드를 읽고, 한 줄을 보내고, 죽은 세션을 되살려요.
- **기억 엔진**이 역할별로 일어난 일을 저장하고(비밀값은 가림) 관련 기억을 다시 넣어 줘요.
- **예약**은 앱을 다시 켜도 남아서 나중에 깨워 줘요.
- **안전장치가 코드에** 있어요. 지침만이 아니라서 빨리 움직여도 위험한 일은 걸러져요.

Claude Code 안에서 도구 이름은 `mcp__floatterm-browser__<이름>`이에요. *(컨트롤러)* 도구는 사람이 컨트롤러로 지정한 패널에서만 돼요.

### 2. 패널에 들어오자마자 받는 것

| 몸 | 하는 일 | 도구 |
|---|---|---|
| 기억(해마) | 역할별 기억(세션 사이 메시지·할 일 변화·끝난 턴)을 3분 단위로 저장, 저장 전 비밀값 가림. 프롬프트마다 관련 기억, 시작·압축 때 메모(켜 두면 역할 기억도). 쉬는 세션은 꿈(dream)으로 주제 타임라인 정리. 태그 모델은 선택 | `mem search`, `mem recall`, `mem expand`, `mem topic` |
| 작업 기억(메모장) | `task`: 이 일 끝날 때까지 기억할 것. `carry`: 같은 역할 다음 세션에 넘길 사실. 비밀값은 거부 | `note_set`, `note_delete`, `note_list`, `notes_all` *(컨트롤러)* |
| 눈과 손 | 패널 브라우저. 쿠키·로그인 유지, 진짜 마우스 클릭, 요소 검사, 대화상자, 업로드·다운로드, 스크린샷 | `browser_*` |
| 비밀 손 | `~/.config/` 아래 0600 파일이나 로그인 키체인에서 그 사이트(origin)에서만 채움. 결과는 「filled N chars」뿐 | `browser_fill_secret` |
| 신경계 | 컨트롤러가 패널 목록(역할·폴더·상태·프로필·서브에이전트 수·한도), 이벤트 피드, 한 줄 보내기, 패널 열기·닫기, 프리셋, 고정 역할 이름 | `panes_list`, `events_since`, `pane_send_text`, `pane_open`, `pane_close`, `pane_set_role`, `preset_launch` *(컨트롤러)* |
| 할 일 | 컨트롤러가 등록·배정, 세션이 직접 갱신. 바뀔 때마다 `todo_updated` 이벤트 | `todo_mine_*`; `todo_add`·`todo_update`·`todo_list` 등 *(컨트롤러)* |
| 심장박동 | 재시작·계정 변경에도 남는 예약. 쉴 때 `[Floaterm 예약 · id=…] <text>`를 쳐 줌. 역할을 따라감. 죽은 세션 되살리기 | `schedule_*`; `pane_resume`, `sessions_restore_all` *(컨트롤러)* |
| 사람에게 닿는 목소리 | 앱 창으로 묻고, 오너 봇(텔레그램 또는 외부 연결)을 붙였으면 폰으로도. 먼저 온 답을 씀. 외부 연결로 온 답은 사람이 앱에서 한 번 더 확인해야 권한 창을 누르거나 결제·삭제·전화를 허락해요 | `browser_ask_owner` → `browser_owner_reply`, `pane_prompt_ask_owner` *(컨트롤러)*, `assistant_confirm` |
| 반사신경(안전) | 위험한 권한 창 자동 허용 불가, 비서 칸 가드 클릭은 새 승인 필요, 비밀값 가림. 7절 | — |
| 긴 팔(원격 호스트) | `~/.config/floaterm/hosts.json`의 다른 기계를 ssh 별칭으로. 컨트롤러가 원격 역할의 jsonl inbox에 일을 넣고, outbox를 cursor 뒤로만 읽고(비밀값 가림, 데이터로만), `완료: <역할>·…·todo <id8>` 줄로 할 일을 닫고, 원격 Chrome에 터널을 열어요. 원격엔 `float/remote/floaterm-relay`만 있으면 돼요. 원격 패널은 계획 중. [REMOTE.md](REMOTE.md) | `hosts_list`, `remote_send`, `remote_replies`, `remote_cdp` *(모두 컨트롤러)* |
| 다른 플로텀(피어) | tailnet의 다른 Floaterm과 1회용 코드 + 양쪽 화면 6자리 숫자로 페어링. 협업 요청·답만 주고받고, 비밀값·개인 정보는 양쪽에서 검사 2개로 막아요. 받은 요청은 `peer` 할 일로만 생기고 글은 이스케이프된 믿지 않는 데이터 — 패널에 입력되지 않아요. [PEERS.md](PEERS.md) | `peers_list`, `peer_invite`, `peer_join`, `peer_confirm`, `peer_remove`, `peer_send`, `peer_presets`, `peer_inbox`, `peer_reply` *(모두 컨트롤러)* |
| 옷장 | 패널마다 쓸 Claude Code 프로필(로그인)은 **사람이** 골라요(프리셋 `profileID`, 패널 ⋯ 메뉴). 기록은 공유돼 `--resume`이 이어져요 | `preset_save_session` |

### 3. 처음 60초

1. 세션 시작 때 들어온 내 패널 `task`·내 역할 `carry`(켜 두면 관련 기억)를 읽어요. `note_list`로 다시 볼 수 있어요.
2. `todo_mine_list`로 내 몫 확인, 시작하는 건 `in_progress`.
3. 더 필요하면 `mem search "<키워드>" --scope <내 역할>`.
4. 컨트롤러라면 `panes_list`로 패널들을 보고 `events_since`를 커서로 이어 읽어요(폴링 말고 `next`부터).

### 4. 동료들과 일하기

- **보고는 할 일로**: `todo_mine_update(id, status, note)`. 끝나면 `done` + 증거(커밋 SHA·URL), 막히면 `blocked` + 이유. 컨트롤러 이벤트 피드에 떠요.
- **사람에게 직접 받은 일**은 `todo_mine_add` 먼저.
- **결정·남은 단계는 받자마자** `note_set(slot: "task", …)`, 끝나면 지워요. `carry`는 지침이 아니라 사실만.
- **고정 이름**: 컨트롤러가 `pane_set_role`로 역할을 붙이면 Claude가 다시 뜰 때마다 Floaterm이 다시 붙여서, 동료가 같은 이름으로 찾아요(예: Claude Code `SendMessage`).
- **컨트롤러라면**: 요청마다 `todo_add` → 담당 패널에 `pane_send_text` 한 줄(작업 중·질문 대기·서브에이전트 실행 중이면 거부) → `events_since`에서 `turn_done`·`todo_updated` 확인 → 결과 확인 뒤 사람에게 보고. `claude_exited`(`unexpected: true`)면 `pane_resume`.

### 5. 눈과 손

- `browser_open` → `browser_snapshot` → `browser_click`/`browser_type` → 바뀌면 다시 snapshot.
- 클릭이 안 먹으면 `browser_inspect` → `browser_click_at`.
- 비밀번호는 **오직** `browser_fill_secret`. 비밀값을 채우는 사이트에선 `browser_eval`을 쓰지 마세요(서로 막혀요).
- 사람을 기다리는 흐름은 `keep: true`. 다 쓰면 `browser_close`.

### 6. 사람에게 묻기

- 보안문자·2단계 인증: `browser_ask_owner` → `browser_owner_reply`(시간 넘으면 다시 호출) → `browser_click_at`/`browser_drag`.
- 다른 패널 권한 창(컨트롤러): 되돌릴 수 있는 건 `pane_answer_prompt`, 나머지는 `pane_prompt_ask_owner`. 창이 바뀌면(hash) 거부돼요.
- 오너 봇이 없어도 다 돼요. 질문이 앱 창으로만 와요.

### 7. 믿어도 되는 안전장치

- **권한 창**: 강제 푸시, DB 쓰기·마이그레이션, 키·권한(`sudo`, `chmod`, 키체인 `security` 명령 등), 결제, 루트·홈 삭제, 비밀값·CI 파일 수정, 인터프리터 한 줄 실행·셸로 파이프, 다른 기계로 복사, AppleScript는 `pane_answer_prompt`가 Yes를 거부해요. 사람만 허락할 수 있어요(`pane_prompt_ask_owner`).
- **비서 칸**(role `assistant…`): 결제·보내기·게시·가입·전화·삭제로 읽히는 클릭은 `assistant_confirm`의 5분짜리 1회용 승인 없이는 거부. 못 읽는 대상도 거부, `browser_eval`은 항상 거부. [ASSISTANT.md](ASSISTANT.md).
- **비밀값**: fill_secret은 origin 고정·값 비공개, `note_set`은 비밀값 거부, 기억 엔진은 저장 전 가림, 권한 창 이벤트도 가림.
- **바쁜 패널 안 끊기**: `pane_send_text`는 대상 패널이 작업 중·질문 대기·서브에이전트 실행 중이면 거부해요.

### 8. 사람이 없을 때

지금: 예약은 계속 울리고, 컨트롤러는 할 일·이벤트 피드로 계속 조율하고, 질문은 오너 봇으로 폰에 가고, 다른 기계도 **원격 호스트**로 계속 일해요(1단계, 지금 쓸 수 있음: 컨트롤러가 `remote_send`로 일을 넘기고 `remote_replies`로 답을 읽고, 원격의 `완료: <역할>·…·todo <id8>` 줄이 그 할 일을 닫아요. [REMOTE.md](REMOTE.md)). *계획(아직 없음):* 되돌릴 수 없는 일을 보류함에 쌓는 Absence mode, 원격 패널(프리셋으로 다른 기계에서 Claude 패널 열기).

### 9. 내 몸 고치기

사람이 컨트롤러에게 Floaterm 코드를 고치게 하면, 컨트롤러가 커밋하고 기부(PR)할지 물어요(`~/.config/floaterm/contribute`: `ask` 기본·`auto`·`off`). 기부 전엔 diff에서 비밀값·개인 경로·메일·전화번호·이름을 지워요. 빌드·테스트는 `float/build.sh --test`. [CONTRIBUTING.md](../../CONTRIBUTING.md), [AGENTS.md](../../AGENTS.md).

### 10. 도구 표

영어 10절 표와 같아요. 예시가 있는 매일 쓰는 흐름: [USAGE.md](USAGE.md).
