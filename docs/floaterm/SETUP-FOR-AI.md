# Floaterm: Float AGI Project — setup guide for your AI / AI에게 주는 설치·설정 안내

> **사람에게**: 이 파일은 당신이 쓰는 AI(Claude Code 등)에게 주는 문서예요. AI를 켜고 이렇게 말하세요.
>
> ```text
> https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md 를 읽고 이 Mac에 Floaterm을 차근차근 설치·설정해 줘. 비밀값이나 권한이 필요한 일은 하기 전에 나한테 먼저 물어봐.
> ```
>
> **For the human**: hand this file to the AI you use (Claude Code etc.) and say:
>
> ```text
> Read https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md and set up Floaterm on this Mac step by step, asking me before anything that needs a secret or a permission.
> ```

---

## 0. Rules for the AI (read first) / AI가 지킬 규칙

1. **Secrets are typed by the human, never by you.** Bot tokens, chat ids, API keys, passwords, Keychain values: ask the human to put them in the file or dialog themselves (their own editor, Keychain Access, the app's settings). Never ask them to paste a secret into this chat, never echo or `cat` a secret file, never write a secret into the repo or a commit. To check a secret file, check only that it exists and its mode (`test -s FILE`, `stat -f '%Lp' FILE`).
   비밀값(봇 토큰·chat id·API 키·비밀번호·키체인 값)은 **사람이 직접** 넣어요. AI에게 붙여 넣게 하지 말고, AI는 파일 내용을 출력하지 않고, 저장소·커밋에 넣지 않아요.
2. **Permission dialogs are the human's.** macOS prompts (Accessibility, Screen Recording, Keychain "Always Allow", external volumes), Claude Code login, and `sudo` are done by the human. Tell them what will appear and what to choose, then wait.
   macOS 권한 창·키체인 창·로그인·sudo는 사람이 눌러요. AI는 무엇이 뜨고 무엇을 고르면 되는지만 알려 주고 기다려요.
3. **One step at a time.** Run the step's check command, show the result, and continue only when it passes. If it fails, read "If stuck" for that step before trying anything else. Do not invent commands that are not in this repo.
   한 단계씩: 확인 명령을 돌려 통과하면 다음으로. 막히면 그 단계의 「막히면」부터 봐요. 저장소에 없는 명령을 지어내지 말아요.
4. **Before you start, have the human read the disclaimer:** [DISCLAIMER.md](../../DISCLAIMER.md). Using several accounts/profiles and following each AI/LLM provider's terms is the user's responsibility; Floaterm is not an Anthropic product. Do not send secrets or customer data to free models.
   시작 전에 [DISCLAIMER.md](../../DISCLAIMER.md)(면책)를 사람에게 보여 주세요. 여러 계정 사용·제공자 약관 준수는 사용자 책임이에요.
5. Never commit the data folder `~/Library/Application Support/FloatTerm/` or anything under `~/.config/`.

Reference docs in this repo: [README.md](../../README.md) (build, first setup, env vars), [USAGE.md](USAGE.md) (daily workflows and MCP tools), [free-pipeline/README.md](../../free-pipeline/README.md), [examples/](../../examples/).

---

## 1. Check the Mac / 맥 확인

Needs: Apple silicon, Xcode 26 (checked on 26.3), Zig 0.16.0, Python 3, CMake (builds the memory tagger's llama-server), and at least 15 GB free on the home volume.
필요: Apple silicon, Xcode 26, Zig 0.16.0, Python 3, CMake(기억 태거용 llama-server 빌드), 홈 볼륨 여유 15GB 이상.

```sh
uname -m                                   # arm64
xcodebuild -version                        # Xcode 26.x
"${ZIG:-$HOME/.local/zig/zig-aarch64-macos-0.16.0/zig}" version   # 0.16.0
python3 --version
cmake --version                            # any recent 3.x
df -h ~                                    # Avail >= 15G
```

**If stuck / 막히면**
- No Xcode: the human installs Xcode 26 from the App Store and opens it once to accept the license.
- Zig missing: the human downloads Zig 0.16.0 for aarch64-macos from ziglang.org and unpacks it to `~/.local/zig/zig-aarch64-macos-0.16.0/`, or sets `ZIG=/path/to/zig` for the build.
- CMake missing: the human installs it (Homebrew `cmake` or cmake.org).
- Low disk: `float/build.sh` stops under 15 GB (`FLOAT_MIN_FREE_GB`). Free space first; `FLOAT_FORCE_BUILD=1` only with the human's OK.

## 2. Get the source / 소스 받기

```sh
git clone https://github.com/float1122/floaterm.git ~/floaterm
cd ~/floaterm && git log -1 --oneline
```

The rest of this guide assumes `~/floaterm`. If the human wants another folder, use it consistently (presets in `examples/presets.json` use `~/floaterm/...` paths).

## 3. Build and install / 빌드·설치

```sh
cd ~/floaterm
float/build.sh             # libghostty (zig) -> FloatTerm.app (xcodebuild Release) -> mem CLI -> MCP helper -> llama-server (cmake) -> signing
float/build.sh --test      # optional: unit tests + mem tests first
float/build.sh --install   # copy to /Applications/FloatTerm.app
```

Tests only / 테스트만: always `float/xctest.sh` (or `float/xctest.sh -only-testing:GhosttyTests/<Suite>`), never a bare `xcodebuild test`. Tests run in the Debug app "Floaterm Test" (bundle id `do.float.term.debug`), not the live app (`do.float.term`), so the human grants macOS permissions to "Floaterm Test" once and never to the live app. 테스트는 항상 `float/xctest.sh`로. 테스트 앱은 「Floaterm Test」(`do.float.term.debug`)라 권한 창이 떠도 실제 앱 권한과 섞이지 않아요.

Check / 확인:

```sh
ls -d ~/floaterm/macos/build/Release/FloatTerm.app
ls -d /Applications/FloatTerm.app          # after --install
codesign -dv /Applications/FloatTerm.app 2>&1 | grep -E 'Authority|Signature'
```

The app shows as **Floaterm**; the bundle and internal id are still `FloatTerm` / `do.float.term`.

**If stuck / 막히면**
- "zig 0.16.0 not found": set `ZIG=...` (step 1).
- Build asks "그래도 빌드할까?" or stops with "물어볼 터미널이 없어": the disk/memory guard. Ask the human, then rerun with `FLOAT_FORCE_BUILD=1`.
- Machine slow during build: lower `FLOAT_JOBS` (default 4).
- Signing: the first Apple Development / Developer ID certificate in the Keychain is used (`FLOATTERM_SIGN_IDENTITY` to pick one). With none, the build is ad-hoc signed and macOS privacy grants (Accessibility etc.) reset on every rebuild — tell the human.

## 4. First launch / 첫 실행

The human opens `/Applications/FloatTerm.app`. On the first launch a **welcome window** ("Floaterm: Float AGI Project 시작 안내") appears with one button, **「Claude Code 연결」**; it can be reopened from **Help ▸ Floaterm 시작 안내…**. This guide's prompt is still there under 「다른 방법: AI에게 설치 안내 주기」. macOS may ask for permissions as features are used; the human answers them.

The button reuses the Claude Code login already on the Mac and runs, in order, what the separate settings would do. It uses no token and raises no permission dialog; for the login check it only asks the Keychain whether a Claude Code item exists and never reads the item's data, so no Keychain dialog appears.

1. Claude Code bridge and shared memory hooks (step 5, step 11) in `~/.claude/settings.json`, in one write: the file is either fully updated or left as it was. The first original is kept once as `settings.json.floatterm.bak`, existing hooks stay, and a new settings.json is created 0600. Memory starts **without** the tag model; Settings ▸ 기억 can download it later.
2. A default preset `control-room` (command `claude`, folder `~/control-room`, created 0700), **only when `presets.json` does not exist yet**
3. `claude mcp add --scope user floatterm-browser …` per login (step 5). A login that already has the same entry is skipped (read from its `.claude.json`); a different entry is replaced, and if adding the new one fails the old one is put back.
4. After the MCP step: opens the `control-room` preset made in step 2 in a window and makes it the controller (step 8), so its first session already has the browser tools. An existing setup's presets are never launched, and a controller whose pane is still open is kept.
5. One example to-do 「첫 할 일: 패널 하나 더 열어 보기」

Pressing it again changes nothing (each step reports 「이미 됨」; hooks are found by the full path of Floaterm's own scripts, so a user script with the same file name is left alone; an existing presets.json is never touched). **Settings ▸ Claude 사용량 ▸ 「연결 해제」** removes the bridge and memory hooks in one write, then turns memory off and removes the MCP entry; presets, `~/control-room` and the memory database are kept and only listed on screen.

`claude` is looked up where the MCP step runs it: the usual folders, then the login shell (npm global, nvm, volta, bun installs); while it is missing the window asks the login shell again every few re-checks.

When something is missing or a step fails, the window shows one line and one action:

| Situation | Line | Action |
|---|---|---|
| no `claude` found | Claude Code가 안 보여. 먼저 설치해야 해 | 설치 명령 복사 (`curl -fsSL https://claude.ai/install.sh \| bash`); the window re-checks by itself |
| not logged in | Claude 로그인이 아직이야 | 패널에서 로그인 (opens a `claude` pane; the human logs in) |
| login check did not answer within 2 s (never treated as logged in) | 로그인 확인이 늦어지고 있어. 확인되면 버튼이 켜져 | 다시 확인 |
| `settings.json` unreadable | 설정 파일을 못 읽었어. 건드리지 않았어 | 설정 파일 열기 (file and backup path shown) |
| writing `settings.json` failed | 설정 파일에 못 썼어. 설정은 그대로야 | 설정 파일 열기 |
| MCP, preset, controller pane or to-do step failed | 몇 단계가 안 끝났어. 다시 해도 된 건 그대로야 | 다시 시도 (the failed and finished steps are listed) |
| ad-hoc signed source build | 이 빌드는 서명이 없어서 권한을 다시 물어 | 서명 안내 보기 (step 3) |

Keychain and privacy (Accessibility, Screen Recording) dialogs are not in this table because connect never raises them: a Keychain dialog belongs to the stored-token login (Settings ▸ Accounts), and each privacy permission is asked by the feature that needs it, the first time it is used (Settings ▸ 권한 lists them).

Defaults after connecting: on: Claude Code bridge, shared memory (secrets masked), to-dos, controller pane, status lights and done alerts, session restore. Off until asked: related-memory auto injection, tag model download, owner bot / Telegram, peers, remote hosts, free pipeline, assistant pane, extra work-roots, Accessibility / Screen Recording requests (each permission is asked only when its feature is first used). One login (`default` = `~/.claude`) to start; more logins are added in Settings ▸ Accounts.

/ 시작 안내 창의 **「Claude Code 연결」** 한 번이면 5·7(기본 프리셋)·8·11(태그 모델 빼고)이 끝나요. 다시 눌러도 바뀌는 건 없고, 「연결 해제」는 hooks·MCP만 빼고 프리셋·폴더·기억 DB는 지우지 않아요.

**Finishing by talking to the controller.** After connecting, the human can say the rest to the controller pane (텔레그램 연결, 패널 추가, 기억 모델 받기). The controller's Claude reads this guide and runs the matching step under the rules in §0, which stay as they are: secrets are typed by the human into the app's fields or Keychain, never pasted into chat or printed (§0.1); permission dialogs, logins and `sudo` are the human's (§0.2); one step at a time, each step's check must pass before the next, and no command that is not in this repo (§0.3). Writes stay in `~/Library/Application Support/FloatTerm/`, the marked Floaterm hooks in `~/.claude/settings.json` and `~/control-room`; for anything else, ask the human first. What the controller does shows up in the event feed (`events_since`).
/ 연결 뒤 나머지는 컨트롤러 패널에 말로 하면 돼요. 컨트롤러는 이 문서의 해당 단계를 §0 규칙(비밀값은 사람이, 권한 창·로그인·sudo는 사람이, 한 단계씩 확인 통과 후 다음, 문서에 없는 명령 금지) 그대로 따라요.

Check:

```sh
pgrep -fl FloatTerm.app
ls ~/Library/Application\ Support/FloatTerm/
grep -c 'claude-hook.sh' ~/.claude/settings.json        # > 0 after 「Claude Code 연결」
grep -c 'claude-mem-hook.sh' ~/.claude/settings.json    # > 0
```

If the welcome window already did steps 5, 7, 8 and 11, skip them (their checks still apply).

### Clean-account first-run test (manual) / 깨끗한 계정 첫 실행 확인

On a new macOS user account or a VM, with only the app copied:

1. `claude` not installed: the window shows 「Claude Code가 안 보여」
2. Claude Code installed but not logged in: 「Claude 로그인이 아직이야」
3. After logging in, press 「Claude Code 연결」 once: `~/.claude/settings.json` has the hooks, `claude mcp list` shows `floatterm-browser`, `presets.json` has `control-room`, `~/control-room` exists, a controller pane is open
4. In that pane, `panes_list`, `todo_list` and `note_set` succeed
5. Press the button again: no file changes (`shasum` of settings.json and presets.json before and after)
6. 「연결 해제」: settings.json matches the original apart from formatting (compare with `settings.json.floatterm.bak`); presets and folders are still there
7. No Keychain or privacy dialog appeared during connect

## 5. Claude Code integration / Claude Code 연동

The human turns on **Settings ▸ Usage ▸ 「Claude Code 연동」**. Floaterm then adds a status line and hooks to `~/.claude/settings.json` (existing hooks stay; the exact content is [examples/claude-settings.hooks.json](../../examples/claude-settings.hooks.json)) and registers the MCP server per login with `claude mcp add --scope user floatterm-browser …`.

Check:

```sh
grep -c 'claude-hook.sh' ~/.claude/settings.json      # > 0
claude mcp list 2>/dev/null | grep floatterm-browser
```

Inside a Floaterm pane, the tools show up as `mcp__floatterm-browser__<name>`.

**If stuck**: no `claude` command — the human installs Claude Code first and logs in. MCP missing for one profile — toggle the integration off/on after that profile has logged in (step 6).

**Optional: a separate Chrome.** Besides the built-in pane browser, a pane's Claude can drive a real Chrome through the [chrome-devtools MCP](https://github.com/ChromeDevTools/chrome-devtools-mcp): `claude mcp add chrome-devtools -- npx -y chrome-devtools-mcp@latest --userDataDir "$HOME/.cache/floaterm-agent-chrome"` (run once per profile/login; `--isolated` gives a throwaway profile instead, and `--browserUrl http://127.0.0.1:9222` attaches to a Chrome already started with remote debugging — see its README for all flags). **Use a separate Chrome profile (its own user-data-dir), never your everyday logged-in profile**: the agent can see every page, cookie and logged-in session in that browser and act in it as you.
**선택: 별도 크롬.** 패널 내장 브라우저 말고 진짜 크롬도 chrome-devtools MCP로 조종할 수 있어요. 위 `claude mcp add chrome-devtools -- npx -y chrome-devtools-mcp@latest --userDataDir …` 명령을 로그인(프로필)마다 한 번 실행하세요(`--isolated`는 매번 지워지는 임시 프로필, `--browserUrl`은 이미 띄운 크롬에 붙기 — 나머지 옵션은 그 README 참고). **평소 로그인해 쓰는 크롬 프로필 말고 따로 만든 프로필(별도 user-data-dir)을 쓰세요.** AI가 그 브라우저의 모든 페이지·쿠키·로그인 세션을 보고 사용자처럼 행동할 수 있어요.

## 6. Profiles (logins) / 프로필

The human adds profiles in **Settings ▸ Accounts** and logs in to each (login is the human's job). Each profile is `~/.claude-profiles/<id>` with its own `CLAUDE_CONFIG_DIR`; history is shared, so `--resume` works across profiles. Which pane uses which profile is chosen by the human: a preset's `profileID` or the pane ⋯ menu. Example ids: [examples/profiles.json](../../examples/profiles.json). Multi-account use and provider terms: [DISCLAIMER.md](../../DISCLAIMER.md).

Check: `ls ~/.claude-profiles/`

## 7. Presets / 프리셋

Presets live in `~/Library/Application Support/FloatTerm/presets.json`, written by the app's preset manager (menu **프리셋 ▸ 프리셋 관리…**) or by the MCP tools `preset_create` / `preset_save_session`. Start from [examples/presets.json](../../examples/presets.json): `control-room` (controller), `web-app` (resume a session), `qa-browser`, `free-dev`, `free-dev (screen)`, and the messenger panes `peer-requests`, `peer-code-review`, `peer-bug-pair` (see [PEERS.md](PEERS.md)). Replace folders and `REPLACE-WITH-SESSION-ID` with real values; drop presets the human does not need.

Check:

```sh
python3 -m json.tool ~/Library/Application\ Support/FloatTerm/presets.json >/dev/null && echo ok
```

Then the 프리셋 menu lists them. If the file was edited by hand, the controller can call `presets_reload`.

## 8. Designate the controller pane / 컨트롤러 지정

Open the `control-room` preset (or any dedicated Claude pane), then pane ⋯ menu ▸ **이 창을 컨트롤러로 지정**. Controller-only tools (`panes_list`, `events_since`, `pane_send_text`, `pane_resume`, `preset_launch`, `todo_add`, …) work only in that pane — see [USAGE.md §5](USAGE.md#5-컨트롤러--작업-패널).

Check (in the controller pane's Claude): call `panes_list`; it returns every pane (in a non-controller pane it is refused).

## 9. Owner questions and the owner bot / 오너 질문과 오너 봇

Owner questions (`pane_prompt_ask_owner`, `browser_ask_owner` / `browser_owner_reply`, `assistant_confirm`) always appear in an **in-app window**. To answer while away from the Mac, the human connects an **owner bot**: a Telegram bot used only by this app. With a bot, each question goes to the app window and to Telegram, and the first answer wins. Without one, everything still works; questions appear only in the app.
오너 질문은 기본으로 앱 창에 떠요. 자리를 비울 때도 답하려면 오너 봇을 연결하세요.

**The human does every step below. Never ask for, read, paste or log the bot token** — it is typed only into the app's settings and stored in a Keychain item only Floaterm can read. No MCP tool returns it.

1. In Telegram, the human sends `/newbot` to **@BotFather** and creates a **new bot just for Floaterm**. Do not reuse a bot that another program (an alert relay, another bridge) already polls: two readers of one bot lose answers, and the app shows "다른 프로그램이 같은 봇의 업데이트를 받고 있어".
2. Floaterm ▸ 설정 ▸ **오너 봇** tab: paste the token BotFather gave into **봇 토큰 / Bot token** and press **연결 / Connect**. The app checks it with Telegram (`getMe`) and shows the bot's @name.
3. The app shows a one-time 8-character code. Within 10 minutes, the human sends **`/start <code>`** to that bot in Telegram. A bare `/start`, another code, or a late one is ignored; after 10 minutes the token is forgotten and the human connects again.
4. The app shows **「이 계정이 맞아요? / Is this you?」** with the sender's name and Telegram ID. If it is the human, **맞아요 / Yes** (Return answers No, and the buttons wait a second before they work). The bot then says it is connected.
5. To answer a question on Telegram, **reply** to the question message (permission prompts: the option number or 예/아니; assistant confirm: 예/아니; page questions: free text).
6. **연결 끊기 / Disconnect** in the same tab removes the token and the owner from the Keychain.

What counts as an answer: only a new message in the private chat with the registered owner, sent by the owner, that replies to one of the app's open questions. Other people, groups, edited messages and plain messages are ignored. The app talks only to `https://api.telegram.org`, and polls (`getUpdates`, 25 s long poll) only while a question is open or while waiting for `/start`.

Check (the human looks at the app): 설정 ▸ 오너 봇 shows 「연결됨 @<bot>」. Then in the controller pane, a `pane_prompt_ask_owner` result says 「앱 창과 오너 봇으로 물었어」.

### External connection (optional) / 외부 연결

If the human already runs a messenger bridge, Floaterm can use it instead of its built-in bot: 설정 ▸ 오너 봇 ▸ 연결 방식 **외부 연결 / External**, fill in the fields and press **저장 / Save**. Only one reader runs at a time: with the external connection active, the built-in bot does not poll.
이미 쓰는 메신저 연동 프로그램이 있으면 내장 봇 대신 그걸 붙일 수 있어요.

- **Send command**: an absolute path plus arguments, one per line. Floaterm runs it without a shell, writes the question text on **stdin**, appends the JSON arguments (default `--json`) and waits at most 15 s. The last line of its output must be `{"message_id": <id>, "chat_id": <id>}` (`chat_id` optional). When a question carries a button, the button arguments (default `--webapp-button <label> <url>`) go before the JSON arguments; after it is answered, the command runs once more with `--remove-keyboard`. Page questions go out as text only (no screenshot).
- **Inbox JSONL**: the bridge appends one JSON object per line for each incoming message. Default fields: `message_id`, `chat_id`, `text`, `reply_to`, and `web_app_data` (`data`, `button_text`) used when there is no `text`; every name can be changed under 고급 / Advanced. Only lines written after Floaterm starts reading count (a truncated file is read again from the start), and a line is an answer only when its `reply_to` is the `message_id` the send command returned for that question (and its `chat_id` matches that question's, and the optional owner `chat_id` filter).
- The settings live in `~/.config/floaterm/owner-link` (a private file, never in app preferences). Saving in Settings pins that content; if any other program changes the file, the change is unused until the human allows it in the app's own alert.
- **Forgery risk**: any program running as the same user can append to the inbox, so an external answer is only as trustworthy as that file. The inbox is read only when it is a private file (owned by the user, not group- or other-writable, not a symlink) in a private folder. Floaterm also asks again in the app before an external answer presses a pane permission prompt option (Deny first, Return presses nothing, closing denies) or approves an assistant purchase, delete or call.

Generic example (paths are placeholders):

```text
# ~/.config/floaterm/owner-link (written by 설정 ▸ 오너 봇 ▸ 저장)
mode = external
send = /usr/local/bin/my-notify
send_args = ["send"]
inbox = /Users/me/.local/state/my-notify/inbox.jsonl
```

```sh
echo 'test question' | /usr/local/bin/my-notify send --json   # prints {"message_id": 101, "chat_id": 42}
# the bridge then appends a reply line like:
# {"message_id": 102, "chat_id": 42, "text": "1", "reply_to": 101}
```

**Alerts are separate and one-way.** Login expiry, crashed sessions and duplicate sessions are sent through an **alert relay** executable you may provide (`~/.local/bin/floaterm-alert`, or `FLOATTERM_ALERT_BIN`): Floaterm runs `<relay> send` with the message on **stdin** (never argv). The same alert goes at most once per 30 minutes. The relay never carries answers; its own bot token and chat id stay in its own config, typed by the human.

```sh
test -x "${FLOATTERM_ALERT_BIN:-$HOME/.local/bin/floaterm-alert}" && echo relay ok
echo 'Floaterm relay test' | "${FLOATTERM_ALERT_BIN:-$HOME/.local/bin/floaterm-alert}" send   # the human sees it in the messenger
```

**If stuck**
- Owner bot: `log show --last 10m --predicate 'subsystem == "do.float.term" AND category == "owner-bot"'` (send/poll failures, never the token). 「텔레그램이 봇 토큰을 거부했어」: the token was revoked; connect again with a new one.
- Alerts never arrive: `log show --last 10m --predicate 'subsystem == "do.float.term" AND category == "alert"'` — "floaterm-alert not found" means wrong path or not executable.
- Older versions took answers from signed lines in `~/.claude/channels/floaterm/inbox.jsonl`. Answers are no longer read from there; the signing key (Keychain service `do.float.term.owner-reply`) and `~/.config/floaterm/owner-reply-relays` are unused and the human may remove them.

## 10. Extra trusted work folders (optional) / 추가 작업 폴더

By default only folders under home count as the user's own work folders. To add others (e.g. projects on an external drive), list them in `~/.config/floaterm/work-roots`: absolute paths, one per line, `#` comments, at least two levels deep (never `/`, `/Volumes`, `/Users` or `/tmp` as a whole). **Nothing is listed by default.** The file must be the user's own and not writable by others, or it is ignored. Any program can write this file, so new entries count only after the human clicks **허용 (Allow)** in the alert Floaterm shows once for that content (「새 신뢰 경로가 추가됐어요. 허용할까요?」). Until then, and after **거부 (Deny)**, the previously allowed list stays in use; a denied content is never asked again, and removing entries needs no confirmation.

```sh
printf '%s\n' '/Volumes/MyDrive/projects' >> ~/.config/floaterm/work-roots   # the human picks the folder
chmod 600 ~/.config/floaterm/work-roots
stat -f '%Lp %Su' ~/.config/floaterm/work-roots
```

## 11. Shared memory (optional) / 공유 기억

The human turns on **Settings ▸ Memory ▸ 「공유 기억 켜기」** (SessionStart / UserPromptSubmit / Stop hooks), and optionally 「세션 시작·compact 때 관련 기억 자동으로 넣기」. The DB is created empty on first use.

Tag model: on first enable Floaterm asks once (「태그 모델을 받을까?」 — the human answers, not the AI). On 「받기」 it downloads [FloatDo/qwen3-0.6b-float-right-tagger-GGUF](https://huggingface.co/FloatDo/qwen3-0.6b-float-right-tagger-GGUF) (`qwen3-0.6b-float-right-tagger-Q4_K_M.gguf`, 461 MB, Apache-2.0, based on Qwen/Qwen3-0.6B) from Hugging Face into `~/Library/Application Support/FloatTerm/models/`, verifies its sha256, and runs it with the llama-server bundled by `float/build.sh` (llama.cpp, MIT; the build needs `cmake`). Progress and state: Settings ▸ Memory ▸ 태그 모델. Without the model, memories are stored untagged. To use your own tagger instead: `launchctl setenv MEM_TAGGER_URL https://…` (and `MEM_TAGGER_KEY_FILE`), then restart Floaterm.

/ 태그 모델: 처음 켤 때 한 번 물어요(사람이 답해요). 받으면 Hugging Face에서 461MB 모델을 받아 앱 안 llama-server로 이 맥에서 태깅해요. 내 서버를 쓰려면 `MEM_TAGGER_URL`.

```sh
grep -c 'claude-mem-hook.sh' ~/.claude/settings.json
~/Library/Application\ Support/FloatTerm/mem/bin/mem config
```

Details and the CLI: [USAGE.md §7](USAGE.md#7-기억-엔진-memory-engine).

## 12. Free pipeline (optional) / 무료 파이프라인

Claude Code on free LLM tiers in a macOS sandbox, for side projects and small fixes. Needs Node.js/npm and `python3.12`. Some free tiers train on prompts — never send secrets or customer data ([DISCLAIMER.md](../../DISCLAIMER.md)).

```sh
cd ~/floaterm/free-pipeline
bin/setup.sh
mkdir -p ~/.config/free-llm && cp ../examples/free-llm-keys.env.example ~/.config/free-llm/keys.env && chmod 600 ~/.config/free-llm/keys.env
```

**The human opens `~/.config/free-llm/keys.env` in their own editor and fills in the keys they have.** Do not read it back.

```sh
bin/flh start && bin/flh status      # local router on 127.0.0.1:3001 and free quota left per model
./start-free-claude.sh ~/work/side-project
```

Add main service repos to `config/blocked-repos.txt` so the free session refuses them. Mailbox, screen sessions and isolation: [free-pipeline/README.md](../../free-pipeline/README.md).

**If stuck**: `bin/flh status` shows no quota — keys missing or wrong (the human checks the file). Tests: `.venv/bin/python -m pytest -q tests`.

## 13. Daily use / 매일 쓰는 법

Point the human to [USAGE.md](USAGE.md). In short:

- Every session: `note_set` (task / carry) for decisions and remaining steps; `todo_mine_list` / `todo_mine_update` for assigned work.
- Controller: `todo_add` on each request → `pane_send_text` to the right pane → follow `events_since` (cursor, not polling) → report to the human via the messenger.
- Browser per pane: `browser_open` → `browser_snapshot` → click/type → `browser_close`. Passwords only via `browser_fill_secret` from a 0600 file under `~/.config/` or a Keychain item; never `browser_eval` on a login site.
- Schedules: `schedule_add`. Resume work: `preset_save_session` / `preset_launch`. Updates: `app_apply_update`.

### Assistant pane / 비서 칸

EN: If the human wants errands done (log in, sign up, buy, send mail or DMs, post, tidy mail, calls), show them **Presets ▸ 비서 칸 열기 / Open assistant pane**: it opens a `claude` tab with the role `assistant`. In that pane, purchase, send, post, sign-up, call and delete are asked first through `assistant_confirm`, and Floaterm refuses such clicks until the user says yes. The human can set each kind to `ask`, `auto` or `off` in `~/.config/floaterm/assistant` (a file only they can write). Never store or type card numbers. Details: [ASSISTANT.md](ASSISTANT.md).

KO: 심부름(로그인·가입·구매·메일·DM·SNS·정리·전화)을 맡기려면 **프리셋 ▸ 비서 칸 열기** 를 알려 주세요. role `assistant` 칸이 열리고, 결제·보내기·게시·가입·전화·삭제는 `assistant_confirm` 으로 먼저 물어봐요(허락 전에는 Floaterm 이 그 클릭을 막아요). 기능별 `ask`·`auto`·`off` 는 `~/.config/floaterm/assistant`(본인만 쓸 수 있는 파일). 카드 번호는 저장·입력하지 않아요. 자세히: [ASSISTANT.md](ASSISTANT.md).

## 14. Fixing Floaterm and contributing / 고치고 기부하기

When the user has the controller change Floaterm's own code, after the change **always ask** whether to contribute it upstream (a PR to github.com/float1122/floaterm). Never open an upstream PR without a yes. If yes: first scan the diff for secrets, tokens, keys, personal paths, emails, phone numbers and names and remove them; then guide or do fork → branch → commit → PR as in [CONTRIBUTING.md](../../CONTRIBUTING.md).
컨트롤러에게 Floaterm 코드를 고치게 하면, 고친 뒤 매번 코드 기부(PR)할지 물어봐요.

The human can change this in `~/.config/floaterm/contribute` (first word; a file only they can write, otherwise the default applies). The controller's MCP server reads it when Claude starts:

| value | behaviour |
|---|---|
| `ask` (default) | ask after every change whether to open an upstream PR |
| `auto` | commit and push to the user's own configured remote without asking; an upstream PR still needs a yes |
| `off` | do not ask; upstream PR only when the user asks |

```sh
printf 'ask\n' > ~/.config/floaterm/contribute && chmod 600 ~/.config/floaterm/contribute   # ask | auto | off
```

## Done checklist / 완료 확인

- [ ] `/Applications/FloatTerm.app` runs; welcome window seen (「Claude Code 연결」 pressed, or steps 5–8 done by hand)
- [ ] `~/.claude/settings.json` has Floaterm hooks; `claude mcp list` shows `floatterm-browser`
- [ ] Profiles logged in (by the human)
- [ ] Presets load; controller pane designated; `panes_list` works there
- [ ] Owner questions appear in the app; if the human connected an owner bot, 설정 ▸ 오너 봇 shows 「연결됨」
- [ ] (optional) work-roots, shared memory, free pipeline
- [ ] No secret was pasted into chat, printed, or committed
