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

Needs: Apple silicon, Xcode 26 (checked on 26.3), Zig 0.16.0, Python 3, and at least 15 GB free on the home volume.
필요: Apple silicon, Xcode 26, Zig 0.16.0, Python 3, 홈 볼륨 여유 15GB 이상.

```sh
uname -m                                   # arm64
xcodebuild -version                        # Xcode 26.x
"${ZIG:-$HOME/.local/zig/zig-aarch64-macos-0.16.0/zig}" version   # 0.16.0
python3 --version
df -h ~                                    # Avail >= 15G
```

**If stuck / 막히면**
- No Xcode: the human installs Xcode 26 from the App Store and opens it once to accept the license.
- Zig missing: the human downloads Zig 0.16.0 for aarch64-macos from ziglang.org and unpacks it to `~/.local/zig/zig-aarch64-macos-0.16.0/`, or sets `ZIG=/path/to/zig` for the build.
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
float/build.sh             # libghostty (zig) -> FloatTerm.app (xcodebuild Release) -> mem CLI -> MCP helper -> signing
float/build.sh --test      # optional: unit tests + mem tests first
float/build.sh --install   # copy to /Applications/FloatTerm.app
```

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

The human opens `/Applications/FloatTerm.app`. On the first launch a **welcome window** ("Floaterm: Float AGI Project 시작 안내") appears ("쓰는 AI를 켜고 이걸 주세요") with this guide's link; it can be reopened from **Help ▸ Floaterm 시작 안내…**. macOS may ask for permissions as features are used; the human answers them.

Check:

```sh
pgrep -fl FloatTerm.app
ls ~/Library/Application\ Support/FloatTerm/
```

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

Presets live in `~/Library/Application Support/FloatTerm/presets.json`, written by the app's preset manager (menu **프리셋 ▸ 프리셋 관리…**) or by the MCP tools `preset_create` / `preset_save_session`. Start from [examples/presets.json](../../examples/presets.json): `control-room` (controller), `web-app` (resume a session), `qa-browser`, `free-dev`, `free-dev (screen)`. Replace folders and `REPLACE-WITH-SESSION-ID` with real values; drop presets the human does not need.

Check:

```sh
python3 -m json.tool ~/Library/Application\ Support/FloatTerm/presets.json >/dev/null && echo ok
```

Then the 프리셋 menu lists them. If the file was edited by hand, the controller can call `presets_reload`.

## 8. Designate the controller pane / 컨트롤러 지정

Open the `control-room` preset (or any dedicated Claude pane), then pane ⋯ menu ▸ **이 창을 컨트롤러로 지정**. Controller-only tools (`panes_list`, `events_since`, `pane_send_text`, `pane_resume`, `preset_launch`, `todo_add`, …) work only in that pane — see [USAGE.md §5](USAGE.md#5-컨트롤러--작업-패널).

Check (in the controller pane's Claude): call `panes_list`; it returns every pane (in a non-controller pane it is refused).

## 9. Connect the controller to a messenger / 메신저 연결 (required for the controller)

The controller reports to the human and receives orders/answers through a messenger (e.g. Telegram). **Without it, alerts are skipped (log only) and owner answers to permission prompts and browser questions never arrive.** Floaterm does not talk to a messenger itself; you provide a **relay executable**.
컨트롤러는 꼭 메신저와 연결하세요. 연결이 없으면 알림은 로그만 남고, 권한 창·브라우저 질문의 오너 답도 안 들어와요.

1. **Relay location.** `~/.local/bin/floaterm-alert`, or any path set in `FLOATTERM_ALERT_BIN`. It must be executable.
2. **Sending.** Floaterm runs `<relay> send` and writes the message on **stdin** (never argv). For questions with a screenshot it runs `<relay> send --file <path>`. For `browser_ask_owner` / `pane_prompt_ask_owner` the relay must print the sent message ids on stdout as `ids=10,11` (e.g. `sent 2 message(s) ids=10,11`). The same alert goes at most once per 30 minutes.
3. **Bot token and chat id stay in the relay's own config, typed by the human** — never in this repo, never in chat.
4. **Replies.** The relay appends each owner reply as one JSON line to `~/.claude/channels/floaterm/inbox.jsonl` with fields `reply_to`, `message_id`, `text` and a signature `mac`. The inbox must be the user's own regular file with mode **0600**; unsigned or mismatched lines are ignored.
5. **Signature (`floaterm-reply-v1`).** `mac` = hex(HMAC-SHA256(key, `floaterm-reply-v1\n<reply_to>\n<message_id>\n<text>`)). The key is a login Keychain generic password, service `do.float.term.owner-reply`, account `floaterm-reply-v1`, created by Floaterm the first time it asks the owner. Only FloatTerm may read it.
6. **Signing relay (bundled).** Floaterm ships one: `FloatTerm.app/Contents/MacOS/floatterm-reply-sign`. A messenger bridge in any language (node, python, ...) does not read the key itself; for each owner reply it runs that binary and writes the reply record as one JSON object on **stdin**: `{"message_id": 21, "reply_to": 20, "text": "...", ...}` (`reply_to`/`message_id` integers, `text` a string; other fields are kept). The binary adds `mac` and appends the line to the inbox (`--inbox PATH`, default `~/.claude/channels/floaterm/inbox.jsonl`); it creates the inbox 0600 when missing and refuses one that is a symlink, not the user's own, or has group/other bits. It prints `ok` and exits 0, or prints an error on stderr and exits non-zero (2 bad input, 3 no key yet / unreadable, 4 access list or relay list refused, 5 inbox unsafe). On a non-zero exit the bridge may still append the reply unsigned (it is then only a message, never an answer). It never creates or prints the key, and refuses the key when the item's access list is open or names programs other than FloatTerm and the listed relays. Run `floatterm-reply-sign --check` once in a terminal to raise the Keychain prompt and verify the setup without writing.
   Example (node): `execFileSync("/Applications/FloatTerm.app/Contents/MacOS/floatterm-reply-sign", ["--inbox", inboxPath], { input: JSON.stringify(record) })`.
7. **Keychain access for the relay.** The relay that signs replies must be its **own compiled/signed executable** that reads the item with the Keychain API (`SecItemCopyMatching`). On its first read macOS asks; the human chooses **"Always Allow" only when the prompt names that relay binary**. Never allow `security`, `node`, `python3`, a shell or a terminal — that would let every pane read the key. For any other program, choose "Deny".
8. **List the relay path** (absolute, one per line, `#` comments) in `~/.config/floaterm/owner-reply-relays`. The file must be owned by the user and not writable by group/others. Floaterm refuses the key if the item's access list trusts any program other than FloatTerm and the listed relays. A new or changed list takes effect only after the human clicks **허용 (Allow)** in the one alert Floaterm shows listing the added entries; a declined content is not asked again, and removing entries needs no confirmation. Recovery: the human deletes the item in Keychain Access; Floaterm creates a new self-only one; allow the relay again. Rebuilding the relay changes its signature, so macOS asks again. List the relay **before** choosing "Always Allow": once the relay is in the item's access list, Floaterm refuses the key until the relay is also in this file (the bundled relay refuses to read the key while it is not listed). Updating FloatTerm replaces the bundled relay, so macOS may ask once more after an update; allow it only when the prompt names `floatterm-reply-sign` inside FloatTerm.app.

```sh
mkdir -p ~/.config/floaterm && chmod 700 ~/.config/floaterm
printf '%s\n' /Applications/FloatTerm.app/Contents/MacOS/floatterm-reply-sign > ~/.config/floaterm/owner-reply-relays   # real path of the binary that signs replies
chmod 600 ~/.config/floaterm/owner-reply-relays
```

Check:

```sh
test -x "${FLOATTERM_ALERT_BIN:-$HOME/.local/bin/floaterm-alert}" && echo relay ok
stat -f '%Lp %Su' ~/.claude/channels/floaterm/inbox.jsonl          # 600 <you>
stat -f '%Lp %Su' ~/.config/floaterm/owner-reply-relays            # 600 <you>
/Applications/FloatTerm.app/Contents/MacOS/floatterm-reply-sign --check   # after Floaterm asked the owner once: "ok" (allow the Keychain prompt for this binary only)
echo 'Floaterm relay test' | "${FLOATTERM_ALERT_BIN:-$HOME/.local/bin/floaterm-alert}" send   # the human sees it in the messenger
```

**If stuck**
- Alerts never arrive: `log show --last 10m --predicate 'subsystem == "do.float.term" AND category == "alert"'` — "floaterm-alert not found" means wrong path or not executable.
- Owner answers ignored: check the inbox mode (0600), that every line has `mac`, and `log show --last 10m --predicate 'subsystem == "do.float.term" AND category == "owner-ask"'` (key refused / access list messages explain the fix).
- An old `~/Library/Application Support/FloatTerm/owner-reply.key` file is no longer used; the human may remove it.

## 10. Extra trusted work folders (optional) / 추가 작업 폴더

By default only folders under home count as the user's own work folders. To add others (e.g. projects on an external drive), list them in `~/.config/floaterm/work-roots`: absolute paths, one per line, `#` comments, at least two levels deep (never `/`, `/Volumes`, `/Users` or `/tmp` as a whole). **Nothing is listed by default.** The file must be the user's own and not writable by others, or it is ignored. Any program can write this file, so new entries count only after the human clicks **허용 (Allow)** in the alert Floaterm shows once for that content (「새 신뢰 경로/중계가 추가됐어요. 허용할까요?」). Until then, and after **거부 (Deny)**, the previously allowed list stays in use; a denied content is never asked again, and removing entries needs no confirmation.

```sh
printf '%s\n' '/Volumes/MyDrive/projects' >> ~/.config/floaterm/work-roots   # the human picks the folder
chmod 600 ~/.config/floaterm/work-roots
stat -f '%Lp %Su' ~/.config/floaterm/work-roots
```

## 11. Shared memory (optional) / 공유 기억

The human turns on **Settings ▸ Memory ▸ 「공유 기억 켜기」** (SessionStart / UserPromptSubmit / Stop hooks), and optionally 「세션 시작·compact 때 관련 기억 자동으로 넣기」. The DB is created empty on first use.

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

- [ ] `/Applications/FloatTerm.app` runs; welcome window seen
- [ ] `~/.claude/settings.json` has Floaterm hooks; `claude mcp list` shows `floatterm-browser`
- [ ] Profiles logged in (by the human)
- [ ] Presets load; controller pane designated; `panes_list` works there
- [ ] Relay test message reached the human; inbox and `owner-reply-relays` are 0600
- [ ] (optional) work-roots, shared memory, free pipeline
- [ ] No secret was pasted into chat, printed, or committed
