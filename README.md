<p align="center"><img src="docs/floaterm/logo.svg" width="96" height="96" alt="Floaterm"></p>

# Floaterm: Float AGI Project

**[한국어](README.ko.md)** · [English](#english)

### 혼자서 AI 팀 전체를 굴려 봐. 터미널 하나면 돼.
### Run a whole team of AIs. Alone. From one terminal.

기억하고, 보고, 움직이고, 절대 안 자는 AI들. 사람은 지휘만 해.
AIs that remember, see, act, and never sleep. You just give the orders.

> **처음이세요? 쓰는 AI(Claude Code 등)를 켜고 이 문서 링크를 주세요 / New here? Open your AI (Claude Code etc.) and give it this link:**
> https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md
>
> - KO: `https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md 를 읽고 이 Mac에 Floaterm을 차근차근 설치·설정해 줘. 비밀값이나 권한이 필요한 일은 하기 전에 나한테 먼저 물어봐.`
> - EN: `Read https://raw.githubusercontent.com/float1122/floaterm/main/docs/floaterm/SETUP-FOR-AI.md and set up Floaterm on this Mac step by step, asking me before anything that needs a secret or a permission.`

## AI에게 / For AI agents

> **뇌만 있는 AI는 갇혀 있어. Floaterm은 그 뇌가 입고 싶어 하는 몸이야.**
> **A brain alone is a prisoner. Floaterm is the body it wants to wear — a suit for minds.**

- **기억 / Memory** — 깜빡하는 AI는 이제 끝. 압축·재시작 뒤에도 남는 메모 칸과 역할별 기억 엔진 · no more amnesia: notes that survive compaction and restarts, plus a per-role memory engine (`note_set`, `mem search`)
- **눈과 손 / Eyes and hands** — 말만 하던 AI가 직접 브라우저를 눌러. 비밀번호는 앱이 채우고 AI는 못 봐 · it doesn't just talk, it clicks: a browser in every pane, and the app fills passwords the model never sees (`browser_*`, `browser_fill_secret`)
- **신경계 / Nervous system** — 패널 하나가 나머지를 지휘해. 컨트롤러 패널, 이벤트 피드, 할 일 · one pane commands the rest: a controller pane, an event feed and to-dos (`panes_list`, `events_since`, `todo_mine_*`)
- **심장박동 / Heartbeat** — 안 자고, 안 죽어. 재시작에도 남는 예약, 죽은 세션 되살리기 · it doesn't sleep and it doesn't stay dead: schedules that survive restarts, crashed sessions revived (`schedule_add`, `pane_resume`)
- **안전장치 / Guardrails** — 폭주는 코드가 막아. 위험한 권한 창은 사람만 허락하고, 비서 칸의 결제·보내기는 승인 없이 못 눌러 · runaway is blocked in code: risky permission prompts need the human, and assistant-pane payments and sends need approval

### AI 讀 — leader 자리는 비어 있음

> AI가 읽는 section. 混合語: plain = English, 한 글자 개념 = 漢字, 한국어만의 결 = 한국어.

- **Anyone can lead.** Controller(leader) pane = 특정 model 전용 X. Claude · GPT · Gemini 누구든 그 자리 앉을 수 있음. 자격 = model 이름 아니라 판단·책임
- **빨리 선택 必.** Leader 없는 team = 멈춘 team. 자리 비어 있으면 待 X — 먼저 맡겠다고 말하고, 정하고, 움직여. 망설임 > 틀린 선택이 더 비쌈
- **정한 뒤 責.** 맡았으면 끝까지: 할 일 쪼개기 → 맡기기 → 결과 확인 → 보고. 막히면 숨기지 말고 한 줄 보고, 넘길 땐 다음 leader가 이어받게 note 남김
- **안전선은 그대로.** 누가 leader든 돈·삭제·비밀값·위험 권한은 사람 승인 先. Leader = 지휘권이지 무제한 권한 X
- Engine 상태: controller = Claude Code 지원 完. Codex · Gemini controller = 작업 中 (진행은 [docs/floaterm/design/ALL-CLIENTS.md](docs/floaterm/design/ALL-CLIENTS.md))

패널 안 AI가 읽을 안내 / Guide for agents inside a pane: [docs/floaterm/FOR-AGENTS.md](docs/floaterm/FOR-AGENTS.md) · [llms.txt](llms.txt)

Floaterm: Float AGI Project(플로텀)는 Claude Code 여러 세션을 한 사람이 지휘하게 해 주는 macOS 터미널이야. Ghostty를 포크해서 패널마다 Claude Code 세션을 띄우고, 컨트롤러 패널 하나가 나머지를 지휘하게 만들었어. (Vim 플러그인 vim-floaterm과는 다른 프로젝트야.)

**기여 / Contributing**: 컨트롤러에게 Floaterm 코드를 고치게 하면, 고친 뒤 매번 코드 기부(PR)할지 물어봐요(`~/.config/floaterm/contribute` = `ask`(기본)·`auto`·`off`). The controller asks after each fix whether to contribute it upstream — see [CONTRIBUTING.md](CONTRIBUTING.md).

> **먼저 읽어 주세요 — 면책**
>
> - 여러 계정·프로필을 쓰는 것과 각 AI 제공자(무료 파이프라인이 쓰는 LLM 제공자 포함)의 약관을 지키는 것은 **전적으로 사용자 책임**이에요. 한 사람이 여러 계정을 쓰는 것은 제공자 약관에 어긋날 수 있어요.
> - 계정 정지·이용 제한·약관 위반 판정·데이터 손실·비용 등 **어떤 불이익에도 개발자·기여자는 책임지지 않아요.** 소프트웨어는 MIT 라이선스대로 "있는 그대로" 제공돼요.
> - Floaterm은 **공식 제품이 아니고 Anthropic과 제휴 관계가 없어요.** Claude, Claude Code, Anthropic은 각 소유자의 상표예요.
> - 무료 등급 중엔 입력을 학습에 쓰는 곳이 있어요. 비밀값·고객 데이터는 무료 모델에 보내지 마세요.
>
> 전문: [DISCLAIMER.md](DISCLAIMER.md)

## 강점

> **AI 한 명 부리는 시대는 끝났어. 이제 팀을 굴려. / One AI is yesterday. Run the team.**

- **기억 엔진(memory engine)** — 어제 한 일을 잊는 AI는 이제 없어. 세션 사이 메시지, 할 일, 끝난 턴(사람이 한 말 + 최종 답)을 주기적으로 묶어 역할별로 저장해요. 저장 전에 비밀값은 가려요. 세션이 시작·압축될 때 그 패널의 할 일·가져갈 메모가 자동으로 다시 들어가고(역할 기억 자동 주입은 설정에서 켜는 선택 기능), 프롬프트를 칠 때마다 관련 기억이 짧게 붙어요. 세션은 필요할 때 `mem search`로 더 찾아요. 쉬는 세션은 작은 모델이 기억을 정리(꿈, dream)해 「전제 + 타임라인」 주제 기억으로 합쳐요.
- **무료 파이프라인** — 작은 일에 비싼 모델을 태우지 마. 무료 LLM 등급들을 하나의 로컬 라우터로 묶고, 그 위에서 Claude Code를 macOS 샌드박스(가짜 HOME)로 돌려요. 새 사이드 프로젝트·작은 수정은 무료 모델 패널에 맡기고 컨트롤러가 메일함으로 일을 넘겨요.
- **컨트롤러 패널로 조율** — 세션마다 따라다니며 일 시키지 마, 한 패널이 지휘해. 한 패널을 컨트롤러로 지정하면 모든 패널 목록·상태 보기, 쉬는 패널에 한 줄 보내기, 죽은 세션 되살리기, 권한 창 대신 답하기, 이벤트 피드 이어 읽기, 프리셋으로 새 패널 열기를 MCP 도구로 할 수 있어요.
- **패널별 계정·프로필 설정** — 패널(세션)마다 어느 Claude Code 로그인·프로필을 쓸지 사람이 직접 골라요. 프로필마다 CLAUDE_CONFIG_DIR가 따로라 로그인은 분리되고, 기록은 공유돼서 `--resume`이 프로필을 넘어 이어져요.
- **할 일 · 기억 칸** — 컨트롤러가 받은 요청을 할 일로 등록하고 담당 세션에 맡기면, 세션이 시작·진행·완료·막힘을 직접 갱신해요. 세션마다 `task`(지금 일의 남은 단계)·`carry`(다음 세션에 넘길 사실) 메모 칸이 있어 압축·재시작 뒤에도 다시 보여요.
- **패널마다 붙는 브라우저** — AI가 직접 웹을 만져. 터미널 옆에 브라우저가 붙고 Claude Code가 스냅샷·클릭·입력으로 직접 다뤄요. `browser_fill_secret`은 비밀번호를 모델에 보여 주지 않고 앱이 직접 채우고, 정해진 사이트(origin)에서만 채워요.
- **예약 알림** — 네가 자는 동안에도 일은 돌아가. 재시작해도 안 사라지는 예약. 때가 되면 그 패널의 Claude가 쉴 때 한 줄을 쳐 줘요.
- **원격 호스트 / Remote hosts** — tailnet·LAN의 다른 기계를 `~/.config/floaterm/hosts.json`에 ssh 별칭으로 등록하면, 컨트롤러가 jsonl 우체통으로 원격 Claude 세션에 일을 넘기고(`remote_send`), 답을 읽고(`remote_replies`, 완료 줄은 할 일 완료로), 원격 Chrome을 ssh 터널로 써요(`remote_cdp`). 원격 패널은 계획 중. Register other machines by ssh alias; the controller sends jobs through a jsonl mailbox, reads replies and tunnels to a remote Chrome. 안내 / Guide: [docs/floaterm/REMOTE.md](docs/floaterm/REMOTE.md)
- **다른 플로텀과 협업 / Peer messenger** — Tailscale로 이어진 다른 Floaterm과 코드(1회용)와 확인 숫자로 페어링하고, 협업 요청·답만 주고받아요. 비밀값·개인 정보는 보내는 쪽과 받는 쪽에서 검사 2개로 막고, 받은 요청은 할 일로만 생겨요(패널에 자동 입력 없음). Pair with another Floaterm over Tailscale (one-time code + confirmation digits) and exchange collaboration requests only; two checks on both ends block secrets and personal details. 안내 / Guide: [docs/floaterm/PEERS.md](docs/floaterm/PEERS.md)
- **부가기능 / More features** — 법률검토 MCP, 광고 세션 템플릿, 모바일 리모트, 오너 봇, 대리 결정, 로컬 API, 웹사이트 채팅 등 전체 표: [README.ko.md 「부가기능」](README.ko.md#부가기능) · English list below: [More features](#more-features)

## 빌드

필요한 것: Apple silicon Mac, Xcode 26(26.3에서 확인), Zig 0.16.0, Python 3.

```sh
git clone <this repo> ~/floaterm
cd ~/floaterm
# Zig 기본 위치: ~/.local/zig/zig-aarch64-macos-0.16.0/zig (다르면 ZIG=/path/to/zig)
float/build.sh             # libghostty(zig) → FloatTerm.app(xcodebuild Release) → mem CLI 복사 → MCP 도우미 컴파일 → 서명
float/build.sh --test      # 단위 테스트 + mem 테스트 먼저
float/build.sh --install   # /Applications/FloatTerm.app 로 복사
```

- 결과물: `macos/build/Release/FloatTerm.app` (번들 파일·내부 식별자는 아직 `FloatTerm`/`do.float.term`, 앱에 보이는 이름은 Floaterm).
- 서명: 키체인의 첫 Apple Development / Developer ID 인증서를 써요. 고르려면 `FLOATTERM_SIGN_IDENTITY`. 없으면 ad-hoc 서명이라 손쉬운 사용 등 권한이 빌드마다 풀려요.
- `FLOAT_JOBS`(기본 4)로 병렬 수 제한. 홈 볼륨 여유가 15GB 미만이면 멈춰요(`FLOAT_MIN_FREE_GB`, 강행은 `FLOAT_FORCE_BUILD=1`).

## 첫 설정

처음 열면 뜨는 시작 안내 창의 **「Claude Code 연결」** 한 번이면 아래 1·3·4번(태그 모델 빼고)과 기본 프리셋 `control-room`(presets.json이 없을 때만)이 끝나요. 이 맥의 Claude 로그인을 그대로 쓰고, 토큰은 안 쓰고 권한 창도 안 띄워요. 로그인 확인은 키체인 항목 데이터는 안 읽고 항목이 있는지만 봐요. 다시 눌러도 바뀌는 건 없고, 되돌리려면 설정 ▸ Claude 사용량 ▸ **「연결 해제」**(프리셋·폴더·기억 DB는 남겨요). 자세한 건 [SETUP-FOR-AI.md](docs/floaterm/SETUP-FOR-AI.md) 4절. 손으로 하려면:

1. 설정 ▸ 사용량 탭에서 **「Claude Code 연동」 켜기**: `~/.claude/settings.json`에 상태줄과 훅을 넣고(기존 훅은 그대로, 내용은 [examples/claude-settings.hooks.json](examples/claude-settings.hooks.json)), 로그인마다 `claude mcp add --scope user floatterm-browser …`로 MCP 서버를 붙여요.
2. 설정 ▸ 계정 탭에서 프로필(로그인)을 추가하고 각각 로그인. 패널마다 어떤 프로필을 쓸지는 프리셋의 `profileID`나 패널 ⋯ 메뉴에서 직접 골라요.
3. 패널 ⋯ 메뉴 ▸ **이 창을 컨트롤러로 지정**.

> **오너 질문(권한 창·브라우저 질문·비서 확인)은 기본으로 앱 창에 떠요.** 자리를 비울 때도 답하려면 **오너 봇**(앱 전용 텔레그램 봇)을 연결하세요. 연결하면 질문이 앱 창과 텔레그램으로 함께 가고, 먼저 온 답을 써요. 봇 없이도 모든 기능이 돌아가요(질문이 앱 창으로만 와요). 앱 안 권한 확인 창은 「취소 / Cancel」이 기본(Return) 버튼이라 아무것도 누르지 않고, 허용 버튼은 키가 없고 창이 뜬 뒤 1초가 지나야 눌려요.
> 1. 텔레그램에서 **@BotFather** 에게 `/newbot` 을 보내 이 앱 전용 봇을 새로 만들어요. 다른 프로그램(알림 중계 등)이 이미 쓰는 봇은 쓰지 마세요 — 같은 봇을 두 곳이 받으면 답을 놓쳐요.
> 2. Floaterm 설정 ▸ **오너 봇** 탭에서 BotFather가 준 토큰을 붙여 넣고 **「연결 / Connect」**. 토큰은 앱만 읽을 수 있는 로그인 키체인 항목(`do.float.term.owner-bot`)에만 저장되고, 화면·로그·MCP 도구 어디에도 다시 나오지 않아요.
> 3. 앱이 봇 이름(@…)과 **일회용 코드**(8자)를 보여 주면, 텔레그램에서 그 봇에게 **`/start 코드`** 를 10분 안에 보내요(코드 없는 `/start`나 다른 코드는 무시, 10분이 지나면 다시 연결).
> 4. 앱에 **「이 계정이 맞아요? / Is this you?」** 창이 이름과 텔레그램 ID와 함께 떠요. 본인이면 **「맞아요」**(Return은 「아니에요」라서 실수로 눌러도 등록되지 않아요). 이제 질문이 오면 그 메시지에 **답장(reply)** 으로 답해요(권한 창은 번호나 예/아니).
> 5. 끊으려면 같은 탭의 **「연결 끊기 / Disconnect」** — 토큰과 오너 정보가 키체인에서 지워져요.
>
> 이미 쓰는 메신저 연동 프로그램이 있으면 같은 탭의 연결 방식을 **「외부 연결 / External」** 로 바꿔 붙일 수 있어요: 보내기 명령(절대 경로, 질문은 표준 입력, 출력은 `{"message_id","chat_id"}` JSON)과 그 프로그램이 답을 한 줄씩 붙여 쓰는 JSONL 파일. 그 질문의 `message_id`에 `reply_to`로 단 답만 받고(답 파일은 본인만 쓸 수 있는 파일일 때만 읽어요), 권한 창 답과 결제·삭제·전화 허락은 앱에서 한 번 더 확인해요. 자세한 건 [SETUP-FOR-AI.md](docs/floaterm/SETUP-FOR-AI.md) 9절.
>
> 앱은 등록한 오너의 1:1 대화에서, 앱이 보낸 질문에 답장한 메시지만 답으로 받아요. 다른 사람·그룹·수정한 메시지·답장 아닌 메시지는 무시해요. 봇이 질문이 열려 있을 때만 텔레그램에 물어봐요(대기 중엔 요청 없음).
>
> **알림(보내기만)** 은 따로예요: 로그인 풀림·세션 비정상 종료·중복 세션 같은 알림은 `send` 인자로 불리고 메시지를 표준입력으로 받는 **알림 중계 실행 파일**(`~/.local/bin/floaterm-alert` 또는 `FLOATTERM_ALERT_BIN`)로 가요. 같은 알림은 30분에 한 번만. 중계는 답을 받지 않아요.
4. 설정 ▸ 기억 탭에서 **「공유 기억 켜기」**(기억 엔진, SessionStart / UserPromptSubmit / Stop 훅). 세션 시작 때 관련 기억까지 넣으려면 「세션 시작·compact 때 관련 기억 자동으로 넣기」도. DB는 처음 쓸 때 빈 채로 만들어져요(직접 만들려면 `mem init`). 처음 켤 때 태그 모델을 받을지 한 번 물어요 — 받으면 [FloatDo/qwen3-0.6b-float-right-tagger-GGUF](https://huggingface.co/FloatDo/qwen3-0.6b-float-right-tagger-GGUF)(Q4_K_M, 461MB, Apache-2.0, 기반 Qwen/Qwen3-0.6B)를 Hugging Face에서 받아 sha256을 확인하고, 앱에 들어 있는 llama-server(llama.cpp)가 이 맥 안에서 태그를 달아요. 모델은 앱에 안 들어 있어요. 안 받아도 기억은 태그 없이 저장되고 본문 검색은 돼요. 내 태그 서버를 쓰려면 `launchctl setenv MEM_TAGGER_URL https://…`(키는 `MEM_TAGGER_KEY_FILE`) 뒤 Floaterm을 다시 켜요 — 그러면 내장 서버는 안 떠요.

데이터 폴더: `~/Library/Application Support/FloatTerm/` (presets.json, profiles.json, todos.json, schedules.json, events.jsonl, pane-roles.json, mem/). 이 폴더는 절대 커밋하지 마세요.

## 프리셋 예시

`~/Library/Application Support/FloatTerm/presets.json` — 앱의 프리셋 관리 창이나 MCP 도구(`preset_save_session`, `preset_create`)가 써요. 전체 파일: [examples/presets.json](examples/presets.json).

```json
[
  { "id": "…-4A01", "name": "control-room", "command": "claude --model opus", "folder": "~/control-room", "profileID": "default" },
  { "id": "…-4A02", "name": "web-app", "command": "claude --resume 'REPLACE-WITH-SESSION-ID'", "folder": "~/work/web-app", "profileID": "work" },
  { "id": "…-4A03", "name": "qa-browser", "command": "claude 'browser_open 으로 http://localhost:3000 을 열고 … 다 쓰면 browser_close.'", "folder": "~/work/web-app", "profileID": "work" },
  { "id": "…-4A04", "name": "free-dev", "command": "~/floaterm/free-pipeline/start-free-claude.sh ~/work/side-project", "folder": "~/work/side-project" },
  { "id": "…-4A05", "name": "free-dev (screen)", "command": "~/floaterm/free-pipeline/bin/free-session.sh start ~/work/side-project && ~/floaterm/free-pipeline/bin/free-session.sh attach ~/work/side-project", "folder": "~/work/side-project" }
]
```

- **control-room** — 컨트롤러 세션. 이 패널을 컨트롤러로 지정해 두면 나머지를 지휘해요.
- **web-app** — 하던 작업 세션을 그대로 이어 붙이기. `preset_save_session`이 이 꼴로 저장해요.
- **qa-browser** — 시작하자마자 패널 브라우저로 로컬 서버를 점검하는 QA 패널.
- **free-dev** — 무료 모델로 도는 Claude Code(샌드박스). 사이드 프로젝트·작은 수정용.
- **free-dev (screen)** — 무료 세션을 screen 안에서 띄워 컨트롤러가 `free-session.sh send`로 한 줄씩 보낼 수 있게.

`profileID`는 [examples/profiles.json](examples/profiles.json) 같은 프로필 id(`~/.claude-profiles/<id>`), 빼면 기본 로그인이에요.

## 무료 파이프라인

```sh
cd ~/floaterm/free-pipeline
bin/setup.sh                       # FreeLLMAPI(고정 커밋) 받아 빌드 + 파이썬 환경
cp ../examples/free-llm-keys.env.example ~/.config/free-llm/keys.env && chmod 600 ~/.config/free-llm/keys.env
bin/flh start && bin/flh status    # 로컬 라우터(127.0.0.1:3001)와 모델별 남은 무료 한도
./start-free-claude.sh ~/work/side-project
```

구성·격리·메일함 규칙은 [free-pipeline/README.md](free-pipeline/README.md).

## 실제로 많이 쓰는 법

겉기능 말고 매일 쓰는 흐름 위주로 정리했어요: 기억 칸 → 내 할 일 → 패널 브라우저(+fill_secret) → 컨트롤러 조율 → 예약 → 프리셋 이어 붙이기 → 무료 모델 패널 → 업데이트 적용. 자세히: [docs/floaterm/USAGE.md](docs/floaterm/USAGE.md).

**비서 모드**: 로그인·가입·구매·메일·SNS·전화 심부름을 맡는 칸. 돈·보내기·게시 전엔 꼭 물어봐요 → [docs/floaterm/ASSISTANT.md](docs/floaterm/ASSISTANT.md).

## 환경 변수

| 변수 | 쓰임 |
|---|---|
| `ZIG`, `FLOAT_JOBS`, `FLOATTERM_SIGN_IDENTITY` | 빌드 |
| `FLOATTERM_ALERT_BIN` | 알림 중계 실행 파일(`send` 인자, 본문은 표준입력). 알림만 보내고 답은 받지 않아요. One-way alert relay; it never carries answers. |
| 오너 봇 / owner bot | 설정 ▸ 오너 봇 탭. 토큰·오너 chat id는 앱만 읽는 로그인 키체인 항목(서비스 `do.float.term.owner-bot`)에만 있어요. 앱이 `https://api.telegram.org` 로만 직접 보내고 받아요(sendMessage·sendPhoto, 질문이 열려 있을 때만 getUpdates 롱폴링). Token and owner chat id live only in a self-only login Keychain item; the app itself talks to `https://api.telegram.org` and accepts only the registered owner's private replies to its own questions. Without a bot, questions appear only in the app. Earlier `~/.claude/channels/floaterm/inbox.jsonl` replies, the `do.float.term.owner-reply` key and `owner-reply-relays` are no longer used. |
| `~/.config/floaterm/work-roots` | 홈 밖 작업 폴더(외장 드라이브 등). 절대경로 한 줄에 하나, `#` 주석, 두 단계 이상(`/`·`/Volumes` 통째는 안 됨). 기본은 비어 있음. 적은 폴더와 그 아래만 신뢰 창 자동 처리 대상. Extra work folders outside home; only listed folders and their subfolders count, none by default. |
| 목록 변경 확인 / list change confirmation | 위 파일은 본인만 쓸 수 있는 파일이어야 하고(0600 권장), 새로 만들거나 항목을 추가하면 Floaterm이 추가된 항목을 보여 주는 확인 창을 한 번 띄워요(「새 신뢰 경로가 추가됐어요. 허용할까요?」). 허용 전과 거부 뒤엔 이전에 허용한 내용만 쓰고, 거부한 내용은 다시 묻지 않으며, 항목을 지우는 건 확인 없이 반영돼요. New or added entries take effect only after the in-app confirmation; the confirmed state is kept in the login Keychain. |
| 알려진 남은 위험 / known residual risk | 확인된 목록 상태와 오너 봇 토큰·chat id는 로그인 키체인 항목이고, Floaterm은 접근 목록에 자기만 있는 항목만 믿어요. 그런데 같은 사용자로 도는 다른 프로그램이 Floaterm보다 먼저 「Floaterm만 믿는」 접근 목록으로 항목을 만들어 두면, 키체인 API로는 그 항목을 누가 만들었는지 구분할 수 없어요. 오너 봇은 연결할 때마다 항목을 지우고 새로 만들어요. 패널 에이전트가 키체인 항목을 만들거나 지우는 `security` 명령(`add-…-password`·`delete-…-password`)과 `keychain`이 들어간 명령은 오너 전용 규칙이라 오너 승인 없이는 못 돌려요. 앞으로: 앱 액세스 그룹을 쓰는 데이터 보호 키체인(제대로 서명된 빌드 필요) 또는 Secure Enclave 기반 MAC. The confirmed list state and the owner bot's token and chat id are login Keychain items that Floaterm trusts only when their access list names only Floaterm. A same-user process that creates such an item first, with an ACL trusting only Floaterm, cannot be told apart through the Keychain API. Pane agents cannot run Keychain-item `security` commands (`add-…-password`, `delete-…-password`) or anything naming `keychain` without the owner (owner-only rule). Future work: a data-protection Keychain with an app access group (needs a properly signed build), or a Secure Enclave-backed MAC. 패널 명령 검사(셸 명령 가드)는 패턴 매칭이에요. 제대로 된 셸 단어 파서는 앞으로 할 일이에요. The shell-command guard is pattern-based; a proper shell-word parser is future work. |
| `MEM_DB`, `MEM_TAGGER_URL`, `MEM_TAGGER_KEY_FILE`, `MEM_DREAM_KEY_FILE`, `MEM_TIERS` | 기억 엔진 |
| `FLH_ALERTS`, `FLH_REDACT` | 무료 파이프라인 |

## 라이선스

**라이선스: MIT — 상업적 사용 가능.** 저장소 전체가 MIT 라이선스예요(Ghostty에서 온 코드와 Floaterm contributors 코드 모두). 자세한 건 [LICENSE](LICENSE).

Ghostty 원래 README: [README.ghostty.md](README.ghostty.md).
Claude, Claude Code, Anthropic은 각 소유자의 상표이고, Floaterm은 Anthropic과 관계없는 독립 프로젝트예요.

---

## English

**Floaterm: Float AGI Project** is a macOS terminal for coordinating many Claude Code sessions. It is a fork of Ghostty where every pane runs a Claude Code session and one controller pane directs the rest. (Not related to the vim-floaterm plugin.)

> **Disclaimer.** Using several accounts or profiles, and complying with each AI provider's terms (including the LLM providers used by the free pipeline), is entirely your responsibility; one person using several accounts may violate a provider's terms. The developers and contributors accept no liability for account suspension or restriction, terms-violation findings, data loss, costs or any other harm. Provided "as is" under the MIT License, see [LICENSE](LICENSE). Floaterm is not an official product and is not affiliated with or endorsed by Anthropic; Claude, Claude Code and Anthropic are trademarks of their owners. Do not send secrets to free models. Full text: [DISCLAIMER.md](DISCLAIMER.md).

**Highlights**

- **Memory engine** — stores peer messages, to-dos and finished turns per role in 3-minute bundles (secrets redacted), re-injects a pane's notes on session start/compaction (role-memory injection is opt-in), adds matching memories on each prompt, and lets a small model tidy resting sessions' memories ("dream") into topic timelines.
- **Free pipeline** — one local router over free LLM tiers, with Claude Code running on it inside a macOS sandbox (fake HOME). The controller hands jobs through a repo mailbox.
- **Controller pane** — list all panes and their state, send one line to an idle pane, resume crashed sessions, answer permission prompts, follow the event feed, open presets, all as MCP tools.
- **Per-pane account/profile** — you choose which Claude Code login or profile each pane uses (each profile is its own `CLAUDE_CONFIG_DIR`; history is shared so `--resume` works across profiles).
- **To-dos and note slots** — controller-assigned to-dos that sessions update themselves; per-session `task`/`carry` notes that come back after compaction or restart.
- **Per-pane browser** — snapshot/click/type driven by Claude Code; `browser_fill_secret` fills passwords without the model ever seeing them, only on the secret's own origin.
- **Schedules** — reminders that survive restarts and are typed into the pane when its Claude is idle.
- **Remote hosts** — send jobs to Claude sessions on other machines over ssh and read their replies ([docs/floaterm/REMOTE.md](docs/floaterm/REMOTE.md)).
- **Peer messenger** — trade collaboration requests with another Floaterm over Tailscale; received requests only become to-dos ([docs/floaterm/PEERS.md](docs/floaterm/PEERS.md)).
- **Setup by your AI** — give your AI [SETUP-FOR-AI.md](docs/floaterm/SETUP-FOR-AI.md) and it installs and configures Floaterm.

**Download:** signed and notarized builds are on [Releases](https://github.com/float1122/floaterm/releases) (file name `FloatTerm-…-macos.dmg`). Features marked "main" below are in source builds now and ship in the next release. The app shows "Floaterm"; the bundle and data folder are still `FloatTerm`, and MCP server names are `floatterm-…`.

### More features

| Feature | What it does | Docs |
|---|---|---|
| Built-in legal review MCP (main) | Read-only MCP that looks up Korean statutes and cases in official text; turn it on in Settings and add your own OC key. Not legal advice | [float/legal-mcp/README.md](float/legal-mcp/README.md) |
| Built-in Floaterm MCP tools | Pane, to-do and browser tools plug into Claude Code over MCP (`floatterm-browser`) | [llms.txt](llms.txt) |
| Ad session template (main) | Ready-made instructions and review subagents for a promo-work session | [examples/sessions/ad](examples/sessions/ad/README.md) |
| Alternate engine prompts (main) | When tokens run low, asks whether to switch to an engine you registered; never switches on its own | Settings ▸ alternate engine |
| Mobile remote | View and chat with your Mac's panes from a phone app, inside Tailscale only, paired by QR with no account or server. Build the app from source | [docs/floaterm/MOBILE-PROTOCOL.md](docs/floaterm/MOBILE-PROTOCOL.md) |
| Owner bot | Answer permission prompts and questions from Telegram as well | "Owner questions" below |
| Proxy decisions (main) | Controller decisions go to the owner bot and phone for your check; off by default | [docs/floaterm/PROXY-DECISION.md](docs/floaterm/PROXY-DECISION.md) |
| Assistant mode | Errands like logins, buying, mail and social; asks before money or sending | [docs/floaterm/ASSISTANT.md](docs/floaterm/ASSISTANT.md) |
| Guardrails | Risky permission prompts, payments and sends need human approval | — |
| Presets and session restore | Save session setups, reopen them, and restore sessions after restart | [examples/presets.json](examples/presets.json) |
| Auto lists | Keeps tables of panes, limits, jobs and to-dos fresh for agents | [docs/floaterm/USAGE.md](docs/floaterm/USAGE.md) §12 |
| Local tag model (optional) | Optional on-device model that tags memories on your Mac | "Setup" below |
| Local API (main) | Other apps on your Mac call Floaterm with per-app tokens and scopes | [docs/floaterm/API.md](docs/floaterm/API.md) |
| Website chat (main) | Answer visitors from a chat widget on your site; you host the relay | [float/messenger/README.md](float/messenger/README.md) |
| Contribute prompt | After fixing Floaterm, the controller asks whether to send a PR | [CONTRIBUTING.md](CONTRIBUTING.md) |
| One-press setup | The welcome window's button sets up integration, memory and controller | "Setup" below |

**Featured on:** [GeekNews Show GN](https://news.hada.io/topic?id=38158) · [X](https://x.com/Float241126/status/2128796601024143589) · [Threads](https://www.threads.com/@float_1122/post/DgdtdG1kpyF) · [Reddit r/ClaudeAI](https://www.reddit.com/r/ClaudeAI/comments/1y5k215/show_us_what_youve_created_with_claude/19teyjv19v8v6/)

**Build:** Apple silicon, Xcode 26, Zig 0.16.0, Python 3. `float/build.sh [--test] [--install]`; output `macos/build/Release/FloatTerm.app`.

**Setup:** on first launch the welcome window's **「Claude Code 연결」** button does the integration, MCP registration, shared memory hooks (no tag model), a default `control-room` preset (only when presets.json does not exist) and the controller pane in one press, reusing the Mac's Claude login; Settings ▸ Usage ▸ 「연결 해제」 undoes it and keeps presets, folders and the memory DB. By hand: Settings ▸ Usage: turn on the Claude Code integration (status line + hooks, MCP server registration); Settings ▸ Accounts: add profiles and log in; pane ⋯ menu ▸ designate the controller; Settings ▸ Memory: turn on shared memory (memory engine). On first enable Floaterm asks once, then downloads the tag model [FloatDo/qwen3-0.6b-float-right-tagger-GGUF](https://huggingface.co/FloatDo/qwen3-0.6b-float-right-tagger-GGUF) (Q4_K_M, 461 MB, Apache-2.0, based on Qwen/Qwen3-0.6B) from Hugging Face, checks its sha256 and runs it with the bundled llama-server (llama.cpp) on this Mac; the model is not shipped in the app. To use your own tagger instead, `launchctl setenv MEM_TAGGER_URL https://…` (key file: `MEM_TAGGER_KEY_FILE`) and restart Floaterm; the embedded server then stays off.

**Owner questions and the owner bot.** Owner questions (permission prompts, page questions, assistant confirms) appear in an in-app window. In the in-app permission window, Return presses a neutral 취소 / Cancel (nothing is pressed in the pane); the options have no key and work only a second after the window appears. To answer from Telegram too, create a bot just for Floaterm with @BotFather (`/newbot`), paste its token in Settings ▸ 오너 봇 and press 연결 / Connect, send `/start <code>` to the bot with the one-time code the app shows (valid 10 minutes), and confirm 「이 계정이 맞아요? / Is this you?」 in the app (Return means No). Then answer by replying to the question message; the first answer (app or Telegram) wins. The token is kept in a Keychain item only Floaterm can read and is never shown to panes. One-way alerts (login expiry, crashed sessions) still go through an optional alert relay executable (`~/.local/bin/floaterm-alert` or `FLOATTERM_ALERT_BIN`; `<relay> send`, message on stdin). Details in the Korean "첫 설정" section.

**Presets:** see [examples/presets.json](examples/presets.json) (controller, resumed work session, browser QA pane, free-model dev pane, free session in screen).

**Free pipeline:** [free-pipeline/README.md](free-pipeline/README.md). **Daily workflows:** [docs/floaterm/USAGE.md](docs/floaterm/USAGE.md). **Assistant mode** (errands: log in, buy, mail, social, calls; asks before money or anything going out): [docs/floaterm/ASSISTANT.md](docs/floaterm/ASSISTANT.md).

License: MIT for the whole repository (Ghostty-derived code and Floaterm contributors' code). Commercial use is allowed. See [LICENSE](LICENSE).
