# 실제로 많이 쓰는 법

겉기능 소개가 아니라, 매일 실제로 돌리는 흐름을 많이 쓰는 순서대로 적었어요. 순서는 메인테이너 세션들의 실제 MCP 도구 호출 수 기준이에요(많은 순: 기억 칸 → 내 할 일 → 패널 브라우저 → fill_secret → 컨트롤러 할 일 → 프리셋 저장 → 패널 목록 → 예약 → 이벤트 피드 → 프리셋 열기 → 한 줄 보내기 → 업데이트 적용). 이벤트 피드에서 가장 자주 보는 건 `turn_done`, `pane_idle`, `todo_updated`, `session_started`, `schedule_delivered`예요.

도구 이름은 Claude Code 안에서 `mcp__floatterm-browser__<이름>`으로 보여요. `[컨트롤러 전용]` 도구는 컨트롤러로 지정한 패널에서만 돼요.

---

## 1. 기억 칸 (note_set / note_delete / note_list)

**언제**: 모든 세션이 늘. 압축(compact)·재시작·계정 변경 뒤에도 잊으면 안 되는 걸 적는 곳이에요.

- `slot=task` — 지금 일을 끝낼 때까지 꼭 기억할 것. 사람이 정한 결정·약속·남은 단계·막힌 이유를 **받자마자** 적고, 끝나면 `note_delete`.
- `slot=carry` — 다음 세션에도 필요한 사실(지침 말고). 같은 역할(role)의 패널이 이어받아요.
- 세션 시작·압축 뒤에 SessionStart 훅이 자동으로 다시 보여 줘요.

```text
note_set(slot: "task", key: "남은단계", value: "API 테스트 → main 머지 → 컨트롤러 보고")
note_set(slot: "carry", key: "빌드폴더", value: "~/work/web-app-build (캐시 있음)")
note_delete(slot: "task", key: "남은단계")
```

주의: 비밀값(키·토큰·비밀번호)은 거부돼요. key 60자, value 500자, task 50개·carry 50개까지. 칸을 지침 메모장으로 쓰지 말고 "사실·남은 단계"만.

## 2. 내 할 일 (todo_mine_list / todo_mine_add / todo_mine_update)

**언제**: 컨트롤러가 맡긴 일, 또는 사람에게 직접 받은 일을 처리할 때.

1. 세션 시작하면 `todo_mine_list`로 내 몫 확인.
2. 시작하면 `todo_mine_update(id, status: "in_progress")`.
3. 끝나면 `status: "done"` + note에 커밋 SHA·URL 같은 증거.
4. 막히면 `status: "blocked"` + 이유.
5. 사람에게 직접 받은 일은 `todo_mine_add`로 먼저 등록하고 시작(자동으로 이 패널 세션에 맡겨져요).

주의: "끝난 일을 done으로 안 바꾸고 두는 것"이 제일 흔한 누락이에요. 지금 걸려 있는 일(진행 중 작업·백그라운드 작업·약속)이 목록에 없으면 먼저 등록하세요.

## 3. 패널 브라우저 (browser_open / snapshot / click / type / screenshot / wait / close)

**언제**: 화면 확인, 로그인이 필요한 관리 콘솔 작업, QA.

```text
browser_open(url: "http://localhost:3000")        # 사람을 기다리는 흐름이면 keep: true
browser_snapshot()                                 # 번호 붙은 요소(ref) + 보이는 글
browser_click(ref: 12)  /  browser_type(ref: 7, text: "hello")
browser_wait(...)  /  browser_screenshot()
browser_close()                                    # 다 쓰면 꼭
```

- 클릭이 안 먹으면 `browser_inspect`(그 지점 요소 체인, 덮인 여부, click_at 좌표) → `browser_click_at`.
- alert/confirm은 `browser_dialog`, 파일 업로드는 `browser_upload_file`, 다운로드 확인은 `browser_downloads`.
- 화면에 사람만 풀 수 있는 게 있으면 `browser_ask_owner` → `browser_owner_reply`(격자 스크린샷을 앱 창에 띄우고, 설정 ▸ 오너 봇을 연결했으면 텔레그램으로도 보내요. 먼저 온 답을 써요).

주의: `keep` 없이 연 브라우저는 턴이 끝나고 10분 동안 호출이 없으면 닫혀요.

## 4. 비밀번호 채우기 (browser_fill_secret)

**언제**: 로그인 화면. 값이 모델·대화 기록을 지나가지 않게 앱이 직접 채워요. 결과엔 "filled N chars"만 남아요.

비밀값 위치는 둘 중 하나:

- **파일**: `~/.config/` 아래, 내 소유, 권한 0600 이하.
  - `KEY=value` 줄 + 같은 파일에 `KEY_ORIGIN=https://host` 줄, 또는
  - 파일 전체가 값 + 옆에 `<파일>.origin`(내용 `https://host`)
- **키체인**: 로그인 키체인 일반 암호, 항목 레이블이 `https://host`.

```text
browser_fill_secret(selector: "input[type=password]", file: "~/.config/logins/admin.env", key: "PASSWORD")
```

주의:
- 비밀값은 자기 origin에서만 채워지고 다른 사이트에선 거부돼요.
- 한 번 채운 origin에서는 `browser_eval`이 앱 재시작 전까지 막히고, 거꾸로 `browser_eval`이 돈 origin에선 fill이 막혀요. **로그인할 사이트에서는 browser_eval을 쓰지 마세요** (확인은 snapshot·screenshot·click으로).

## 5. 컨트롤러 + 작업 패널

**준비**: 한 패널을 컨트롤러로 지정(패널 ⋯ 메뉴 ▸ 이 창을 컨트롤러로 지정). 프리셋 `control-room` 같은 전용 세션을 추천해요.

컨트롤러가 실제로 하는 일:

| 하고 싶은 것 | 도구 |
|---|---|
| 패널 전부 보기(역할·폴더·상태·프로필·서브에이전트 수) | `panes_list` |
| 무슨 일이 있었는지 따라 읽기 — **폴링 말고** 커서로 이어 읽기 | `events_since(cursor, limit)` → 응답의 `next`를 다음 cursor로 |
| 쉬는 패널에 한 줄 지시 | `pane_send_text(paneID, text)` (작업 중·질문 대기면 거부) |
| 패널에 고정 이름 붙이기(재시작해도 SendMessage로 찾게) | `pane_set_role(paneID, role)` |
| 죽은 세션 되살리기 | `claude_exited`(unexpected=true) 이벤트 보고 `pane_resume(paneID)` |
| 앱 재시작 뒤 전부 복구 | `sessions_restore_all` |
| 다른 패널 권한 창 답하기 / 사람에게 넘기기 | `pane_answer_prompt` / `pane_prompt_ask_owner` (`permission_prompt` 이벤트의 hash) |
| 프리셋으로 새 패널(탭·창·분할) | `presets_list` → `preset_launch(preset, target)` |
| 새 패널 열기·닫기 | `pane_open` / `pane_close` |

흐름 예: 사람 요청이 오면 `todo_add`로 등록 → 담당 패널에 `pane_send_text` 한 줄 → `events_since`에서 `todo_updated`·`turn_done` 확인 → 결과 확인 뒤 사람에게 보고.

## 6. 할 일 (컨트롤러 쪽: todo_add / todo_update / todo_list)

- 받은 요청은 **받는 즉시** `todo_add` (assignee: 세션 ID / `"controller"` / `"owner"`). 원문 인용과 출처를 같이 적어 두면 나중에 누락 확인이 쉬워요.
- `todo_list`로 열린 일, `todo_done_list`로 끝난 일, `todo_restore`로 지운 것 되살리기.
- 세션 재시작·인수인계 전에 `todo_list`로 빠진 게 없는지 확인.

## 7. 기억 엔진 (memory engine)

**무엇이 저장되나**: 세션 사이 메시지, 할 일 변화, 끝난 턴(사람이 한 말 + 최종 답), (Claude Code 텔레그램 채널 플러그인을 쓰면) 텔레그램으로 받은 사람 메시지. 3분 단위로 묶어 저장하고, 저장 전에 비밀값을 가려요.

**어디로 가나**: 역할별 scope. 프리셋 이름 → scope는 `float/mem/scopes.default.json`(앱이 처음 한 번 데이터 폴더의 `mem/scopes.json`으로 복사), 역할 정의는 `float/mem/roles.json`. DB 기본 위치 `~/Library/Application Support/FloatTerm/mem/mem.db` (`MEM_DB`로 변경). **mem.db는 커밋 금지.**

**자동으로 들어오는 때** (설정 ▸ 기억 탭):
- SessionStart(시작·재개·압축): 그 패널 메모(task/carry) + 켜 두면 역할의 상위 기억.
- UserPromptSubmit: 프롬프트의 드문 단어로 찾은 최신 기억 몇 줄.
- Stop: 대화 기록 경로를 앱에 넘겨 저장.

**CLI** (`~/Library/Application Support/FloatTerm/mem/bin/mem`, 또는 `float/mem/mem`):

```sh
mem init                                  # 빈 DB 만들기(스키마만)
mem search "배포" --scope controller       # 키워드 검색
mem recall --scope controller             # 세션 시작에 들어가는 묶음 미리 보기
mem expand 1234                           # 한 기억의 앞뒤·연결 펼치기
mem topic "결제"                          # 주제 기억
mem retire 1234                           # 숨기기(지우지 않음)
mem config                                # 회상 개수·묶음 시간
```

**태그**: 기억을 처음 켤 때 태그 모델을 받을지 한 번 물어요(설정 ▸ 기억 ▸ 태그 모델에서 나중에 받거나 다시 받기). 받으면 [FloatDo/qwen3-0.6b-float-right-tagger-GGUF](https://huggingface.co/FloatDo/qwen3-0.6b-float-right-tagger-GGUF)의 `qwen3-0.6b-float-right-tagger-Q4_K_M.gguf`(484,219,680바이트 ≈ 461MB, Apache-2.0, 기반 Qwen/Qwen3-0.6B)를 고정 리비전으로 받아 sha256을 확인하고 `~/Library/Application Support/FloatTerm/models/`에 둬요(끊기면 이어 받기, 최대 4번 시도). 기억이 켜져 있는 동안 앱에 든 llama-server(llama.cpp, `float/llama/build-llama-server.sh`가 고정 커밋으로 빌드)가 임의의 로컬 포트에서 돌고, `mem`에는 `MEM_TAGGER_URL`·`MEM_TAGGER_KEY_FILE`(기억 폴더의 0600 `tagger.key`)로 넘겨줘요. 3~10개 태그를 달아요. 모델이 없거나 서버가 안 뜨면 태그 없이 저장되고 전문 검색은 그대로 돼요. 내 서버(OpenAI 호환 `/v1/completions`)를 쓰려면 `launchctl setenv MEM_TAGGER_URL https://…`(필요하면 `MEM_TAGGER_KEY_FILE`도) 뒤 Floaterm을 다시 켜요 — 그 값이 우선이고 내장 서버는 안 떠요.

**태그 모델 고르기**: 설정 ▸ 기억 ▸ 태그 모델에서 **내장**(기본, 위 방식)·**로컬 태거**·**외부 서버** 중 하나를 골라요. 로컬 태거는 이 맥에서 직접 띄운 OpenAI 호환 서버 주소만 받아요(`127.0.0.1`·`::1`·`localhost`, 예: `http://127.0.0.1:8081`). 외부 서버는 `https://` 주소와 API 키를 받고, 키는 FloatTerm만 읽는 키체인 항목(`do.float.term.tagger-key`)에 저장돼요. `mem`은 키를 파일로만 읽어서, 외부 서버를 쓰는 동안에만 기억 폴더의 0600 `tagger-external.key`에 키를 써 두고 다른 선택으로 바꾸거나 기억을 끄거나 앱을 끄면 비워요. 고른 값은 `MEM_TAGGER_URL`·`MEM_TAGGER_KEY_FILE`로 `mem`에 넘어가고(로컬 태거에는 내장 키 대신 따로 만든 0600 `tagger-local.key`), 로컬·외부를 고르면 내장 서버는 안 떠요. 「연결 확인」은 `<주소>/health`를 불러 봐요. `launchctl setenv MEM_TAGGER_URL`로 정한 값이 있으면 그게 여전히 먼저예요. / Pick 내장 (embedded, default), 로컬 태거 (a loopback-only local server) or 외부 서버 (https URL + API key kept in the Keychain); the choice only sets the `MEM_TAGGER_URL` / `MEM_TAGGER_KEY_FILE` that `mem` gets, and a user-set `MEM_TAGGER_URL` still wins.

**꿈(dream)**: 세션이 일정 시간(`dream_idle_min`, 기본 30분) 쉬고 새 기억이 쌓이면, Floaterm이 그 패널에 한 줄을 보내 세션 자신의 `dream-haiku` 서브에이전트(Haiku)가 기억을 정리하게 해요 — `mem dream prepare`가 묶음 파일을 만들고, 에이전트가 답 JSON을 쓰면 `mem dream apply`가 반영해요(API 키 없음, 추가 비용 없음). 내용 없는 잡담·완전 중복은 빼고(실제 삭제가 아니라 대체 처리), 같은 주제는 합치고, 주제별 「전제 + 타임라인」 기억을 만들어요. `mem dream pending` / `runs` / `retry`로 상태를 보고 다시 돌릴 수 있어요. 자동 실행은 `config.json`의 `dream_auto`(기본 1, 예시 파일은 0으로 꺼 둠)로 켜고 꺼요. 최근 하루치와 확인된 사람 말은 보호돼요. 옛 API 경로(`dream_api`, `MEM_DREAM_KEY_FILE`)는 기본 꺼짐이에요.

**참조·압축 설정**: 설정 ▸ 기억 ▸ 「참조·압축」에서 두 값을 바꿔요. ① 기억 참조 개수 — 기억을 불러올 때 넣는 개수(`mem/config.json`의 `recall_k`, 1~100, 기본 20). ② 세션 맥락 압축 % — Claude Code가 컨텍스트 몇 %에서 자동 압축할지(공유 `~/.claude/settings.json`의 `env.CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`, 5~95). 다른 설정 키는 그대로 두고, 끄면 그 키만 지워 Claude Code 기본값으로 돌아가요. 둘 다 다음 Claude 시작부터 적용돼요.

**사람 말 표시**: "오너"·"오너결정논리" 태그는 확인된 출처(텔레그램 채널 access.json의 오너 chat id, 대화 기록에서 사람이 직접 친 줄)에서 온 말에만 붙어요.

**오래된 기억 보관(선택)**: ssh로 다른 기계에 cold tier — `examples/mem/tiers.json`.

## 8. 예약 알림 (schedule_add / schedule_list / schedule_cancel)

**언제**: "30분 뒤 배포 상태 확인", "매일 9시 점검"처럼 세션 안 cron보다 오래 가야 하는 예약.

```text
schedule_add(text: "배포 로그 확인하고 이상 있으면 보고", inMinutes: 30)
schedule_add(text: "아침 점검", at: "09:00", everyMinutes: 1440)
```

- 앱 재시작·계정 변경에도 남아요. 때가 되면 그 패널 Claude가 쉴 때 `[Floaterm 예약 · id=…] <text>`를 쳐 줘요(작업 중이면 끝날 때까지 기다림).
- 패널에 역할이 있으면 역할 앞으로 걸려서 패널이 바뀌어도 따라가요. 다른 패널 대상(`target`)은 컨트롤러만.

## 9. 프리셋으로 세션 이어 붙이기 (preset_save_session / presets_list / preset_launch)

- 지금 패널의 세션을 프리셋으로: `preset_save_session` → `claude --resume <id>`, 그 폴더, 그 프로필로 저장돼요.
- 다시 열기: `presets_list` → `preset_launch`. 같은 세션이 이미 떠 있으면 중복으로 열지 마세요.
- 앱은 재시작 때 레이아웃과 세션을 복구해요.
- 예시 8개: [examples/presets.json](../../examples/presets.json). `peer-requests`·`peer-code-review`·`peer-bug-pair` 는 다른 플로텀과의 협업(메신저, [PEERS.md](PEERS.md)) 일을 맡는 패널이야.

## 10. 무료 모델 패널

- `free-pipeline/start-free-claude.sh <repo>` — 무료 LLM 등급을 묶은 로컬 라우터 위에서 Claude Code가 macOS 샌드박스(가짜 HOME, 밖 네트워크는 라우터만)로 돌아요.
- 일 넘기기: 저장소 메일함(`docs/agent-bridge/from-controller.md`에 `bin/flh reply REPO new "할 일"`), 결과는 `to-controller.md` → `bin/flh relay start`가 알림 줄로. screen으로 띄웠다면 `bin/free-session.sh send REPO "한 줄"`.
- 남은 무료 한도: `bin/flh status`. 모델별 성적: `bin/flh scorecard`.
- 새 사이드 프로젝트·작은 수정에 써요. 주력 서비스 저장소는 `config/blocked-repos.txt`에 넣어 막아 두세요.

## 11. 업데이트 적용 (app_apply_update)

`app_apply_update(inMinutes: 15)` — 다른 Claude 패널마다 "N분 뒤 재시작 — 커밋하고 note에 남은 단계 적어" 알림을 한 번 보내고, 시간이 되면 재시작해요. 세션은 재시작 뒤 복구돼요.

## 12. 자동 목록 (lists_all / list_get / list_refresh / list_define / list_approve)

**언제**: 패널·계정 한도·돌고 있는 일·할 일, 또는 직접 정한 표(서버·작업 폴더 등)를 손으로 다시 조사하기 전에.

```text
lists_all()                          # 이름·generatedAt·stale·행 수만 (행 내용 없음)
list_get(name: "todos")              # 행 포함, limit 기본 100·최대 500
list_refresh(name: "demo-hosts")     # 지금 다시 만들기, 같은 목록은 30초에 한 번
```

- 목록 하나 = `~/.config/floaterm/lists/<name>.json` 한 파일(`name`, `generatedAt`, `source`, `ttlSec`, `rows`, `truncated`). 이름은 `[a-z0-9-]` 1~32자, 행은 평평한 JSON(문자열·숫자·불리언). 행 500개·행당 2KiB·파일 256KiB를 넘으면 잘리고 `truncated: true`.
- 내장 목록: `panes`(패널·역할·상태), `accounts`(계정별 남은 한도·리셋 시각, 토큰 없음), `jobs`(서브에이전트·예약), `todos`(열린 할 일). `panes`·`accounts`는 컨트롤러 패널만 읽고, 다른 패널은 `todos`·`jobs`에서 자기 세션·패널·역할 행만 봐요.
- 수집기 목록: `~/.config/floaterm/lists.d/<name>` 실행 파일이 표준출력으로 `{"rows":[...], "ttlSec"?: 600}` JSON 한 개를 내요. practice.d와 같은 규칙으로만 돌아요(내 소유·group/other 쓰기 없음·폴더 700, 20초 넘으면 프로세스 그룹째 종료 — `setsid`로 새 세션을 만든 자식은 살아남을 수 있어요, 실패하면 이전 파일 유지). 예시: [examples/lists.d/demo-hosts](../../examples/lists.d/demo-hosts).
- 갱신: 목록마다 `ttlSec`(기본 300, 최소 30, 수집기는 출력 또는 `lists.d/<name>.conf`의 `ttlSec=600`)마다 다시 만들어요. 한 목록은 한 번에 하나만 돌고, `generatedAt`이 `2×ttlSec`보다 오래되면 읽을 때 `stale: true`가 붙어요(지우지 않음).
- 가리기: 저장 전에 모든 행을 비밀값 가리기에 통과시키고, 이름에 token·secret·password·key·cookie가 들어간 필드는 통째로 버려요. 에러·로그에는 목록 이름·행 수·사유 코드만 남아요.
- 새 목록: `list_define(name, command, ttlSec)`는 큐(`lists.d/pending/`)에만 들어가요. 명령은 4KB까지, 줄바꿈·탭 말고는 제어·서식 문자가 없어야 하고, 가리기에 걸릴 값(비밀값)이 들어 있으면 거부돼요(`secret_in_command`: 수집기는 비밀값을 실행할 때 파일에서 읽어요). 대기는 전체 50개·요청한 패널당 10개까지(`pending_full`). 컨트롤러가 `list_approve()`로 대기 목록(저장된 명령 그대로와 그 `sha256`)을 보고 `list_approve(name: ..., sha256: ...)`로 설치(또는 `reject: true`)해야 돌기 시작해요 — 목록 정의는 이 맥에서 명령을 실행하는 거라서. 같은 이름의 요청이 대기 중이면 새 요청은 거부되고, 검토 뒤 바뀐 요청은 `sha256`이 안 맞아 설치되지 않아요.
- 컨트롤러 승인은 샌드박스가 아니에요. 셸이나 파일 쓰기 권한이 있는 패널은 같은 사용자로 돌기 때문에 `lists.d`·`practice.d`에 파일을 직접 넣을 수 있어요. Claude Code 권한 설정에서 두 폴더 쓰기를 막아 두기를 권해요.
- 세션 시작 때 「[목록] 쓸 수 있는 목록: …」 한 줄이 떠요(이름만, 컨트롤러 전용인 `panes`·`accounts`는 빼고).

## 패널 계정 고르기

- 프로필은 `~/.claude-profiles/<id>`, 각자 CLAUDE_CONFIG_DIR가 따로라 로그인이 분리돼요. 설정·훅·기록은 `~/.claude`와 공유돼서 `--resume`이 이어져요.
- 어느 패널이 어느 프로필을 쓸지는 **사람이 직접** 골라요: 프리셋의 `profileID`, 또는 패널 ⋯ 메뉴에서 프로필 선택(같은 세션을 그 로그인으로 이어서 다시 띄움).
- 여러 계정 사용과 제공자 약관 준수는 사용자 책임이에요 — [DISCLAIMER.md](../../DISCLAIMER.md).
