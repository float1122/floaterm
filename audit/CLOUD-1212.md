HIGH 1 / MED 24 / LOW 42 — 읽은 파일 529/6550 (git 추적 파일 전체 기준; 감사 대상 배정 파일 기준 529/649, 부분 읽기 15개 별도)

# 클라우드 전수 감사 1212 — floaterm

- 날짜: 2026-12-12 · 브랜치: `audit/cloud-1212` (main 기준 3baffc5)
- 수정: 21건 (전부 TDD: 실패하는 테스트 먼저 → 수정 → 통과). 수정 안 한 건은 "보고만"으로 표시.
- 비밀값: 값은 이 문서에 쓰지 않았다. 위치만 적었다.
- 외부 API 실호출 없음. 모든 테스트는 가짜 opener / fetch / miniflare 로컬 바인딩으로만 돌았다.

## 범위와 한계 (정직하게)

| 영역 | 읽은 파일 | 비고 |
|---|---|---|
| float/legal-mcp | 46/46 | `*.real.json` 15개는 구조·PII 스캔만 |
| float/mem | 72/72 | `tests/fixtures/peer_corpus.json`은 표본만 |
| free-pipeline | 41/41 | README, docs, fixtures 제외 |
| float/messenger relay + conformance + scripts + PROTOCOL.md | 47/47 | |
| float/messenger sdk + widget | 44/44 | package-lock 제외 |
| float 스크립트/release/api/mcp/remote/test, examples, skills, .github, Makefile | 50/51 | `.github/VOUCHED.td`는 머리말만 |
| macos/Sources/Features/Float (198개 Swift) | 193 전체 + 5 부분 | A 60+4, B 68, C 65 |
| macos/Sources 나머지 (150개 Swift, 대부분 Ghostty 원본) | 36 전체 + 9 부분 | **105개 안 읽음** (Floaterm 수정 파일과 외부 입력 진입점 우선) |
| src/ (Zig, Ghostty 원본 ~1015), pkg/, test/ (4024, 대부분 Ghostty 테스트 자료), vendor, po, images 등 | 0 | **안 읽음.** Zig 도구 없음. Swift 발견 확인용으로 `src/Surface.zig` 일부만 확인 |

- 이 환경은 Linux라 **Zig·Swift 빌드/테스트를 돌릴 수 없다.** Swift 발견은 전부 읽어서만 확인(CONFIRMED-BY-READING / PLAUSIBLE)했고, 규칙(직접 재현한 것만 수정)에 따라 **Swift는 하나도 고치지 않았다.**
- HIGH 1건(Swift)과 Ghostty.App.swift MED 1건은 내가 직접 코드를 따라가 다시 확인했다.

## 테스트 결과 (최종 실행 출력)

```
### legal-mcp: python3 -B -m unittest discover -s tests
Ran 144 tests ... OK                                  (기준선 141 → +3)
### mem: python3 -B -m pytest -q -p no:cacheprovider tests
521 passed, 3 skipped                                 (기준선 511 → +10)
### free-pipeline: python3 -B -m pytest -q -p no:cacheprovider tests
8 failed, 83 passed, 4 skipped                        (기준선 8 failed, 76 passed → +7, 실패는 동일 8개)
  실패 8개 = tests/test_isolation.py: macOS `/usr/bin/sandbox-exec` 없음(7), `httpx` 모듈 없음(1). 환경 문제, 이번 변경과 무관.
### release: (float/release) python3 -B -m pytest -q
7 failed, 26 passed                                   (기준선과 동일: macOS `ditto` 없음)
### float/test_summary_test.py: 5 passed
### messenger relay: npm run test:relay        Test Files 8 passed, Tests 167 passed  (기준선 163 → +4)
### messenger conformance: npm run test:conformance:local   42 passed | 2 skipped, PASS root base, PASS prefixed base /fm
### messenger typecheck: npm run typecheck     exit=0
### sdk: vitest 61 passed (기준선 58 → +3), tsc exit=0
### widget: vitest 44 passed (기준선 42 → +2), tsc exit=0
### float/test/relay-test.sh: ok 14/14, exit 0 (수정 전: Linux에서 FAIL 1 + tty 없으면 무한 대기)
```

- 참고: miniflare가 `workers.cloudflare.com`으로 접속을 시도하다 프록시에 막혔다(403 ×12). 테스트 코드의 외부 호출이 아니라 도구 자체의 접속이고, 테스트 결과에는 영향이 없다.
- `float/messenger`에서 `npm ci`가 실패한다(아래 L-ENV). 그래서 `npm install --no-package-lock --legacy-peer-deps`로 설치했고, lock 파일은 건드리지 않았다.
- Zig(`zig build test`)와 macOS(`float/xctest.sh`) 테스트는 이 환경에서 돌릴 수 없다.

## 수정한 것 (21건, 커밋별)

| 커밋 | 심각도 | 위치 | 내용 | 회귀 테스트 |
|---|---|---|---|---|
| 458af49 | MED | float/legal-mcp/legal_mcp/tools.py:228 (`_versions_search`) | `law_history`가 첫 쪽에 정확한 이름이 하나라도 있으면 거기서 멈췄다. 「소득세법」처럼 시행령과 섞인 결과는 뒤쪽 판이 조용히 빠졌다(100판 중 50판만 표시). "생략" 안내도 `len(rows)` 기준이라 안 나왔다. → 끝까지(최대 5쪽, 중복 제거) 읽고, 안내는 안 읽은 쪽이 남았을 때만 | tests/test_audit_1212.py |
| 458af49 | LOW | tools.py:412 (`_law_addendum`) | 「부칙 제N조」인데 `addendum_no`가 없으면, DRF 요청 2번(최대 2 MB 본문)과 감사 로그를 남긴 뒤에야 거부했다 → 요청 전에 거부 | 같은 파일 |
| 458af49 | LOW | tests/test_mcp_protocol.py, tests/test_real_fixtures.py | `if __name__ == "__main__"`가 마지막 클래스보다 앞에 있어 직접 실행하면 테스트 4개가 조용히 빠졌다 → 파일 끝으로 이동 | 직접 실행으로 확인 (6/6, 10/10) |
| 374aa65 | MED | float/messenger/sdk/src/client.ts:132, 433 | 탭마다 시작할 때 읽은 상태를 통째로 덮어써서, 다른 탭이 저장한 thread token이 지워졌다(익명 방문자는 대화로 돌아갈 길이 없어짐) → 저장 전마다 저장소를 다시 읽음 | sdk/test/audit-1212.test.ts |
| 374aa65 | LOW | sdk/src/client.ts:492, errors.ts:153 | 프록시나 CDN의 HTML 404도 `not_found`로 보고 token을 영구 삭제했다 → relay 프로토콜 본문이 그렇게 말할 때만 삭제 (`MessengerError.fromRelay`) | 같은 파일 |
| 374aa65 | MED | float/messenger/widget/src/panel/app.ts:142 | 저장된 thread를 불러오다 일시 오류(네트워크/5xx)가 나면, 다음 전송이 새 thread를 만들어 옛 대화를 가렸다 → 그 id를 기억해 두고 전송 때 다시 불러옴. 또 실패하면 실패로 표시만 하고 새 thread는 안 만듦 | widget/test/audit-1212.test.ts |
| 374aa65 | LOW | widget/src/panel/app.ts:265 | 401(token 폐기) 뒤에는 새로고침할 때까지 모든 전송이 로컬에서 `no_thread_token`으로 실패했다 → `not_found`처럼 새 thread로 다시 보냄 | 같은 파일 |
| 781e131 | MED | float/messenger/relay/src/registry.ts:57 | 아무나 무작위 site key 100개를 보내면 10초 동안, 그 isolate에 캐시되지 않은 진짜 site가 "unknown"이 됐다(방문자 401, 관리자 401, 소유 hub 404). 캐시된 site에 hub PATCH를 보내면 저장은 되고 500이 났다 → 예산이 다 떨어져도 "없음"이라 하지 않고 `rate_limited`(429, 재시도 가능)를 던짐. 서명된 hub 경로, PATCH 재조회, 관리자 재조회는 D1을 직접 읽음 | relay/test/audit-1212.test.ts, security.test.ts 기대값 갱신 |
| 781e131 | MED | relay/src/site-do.ts:1022 | hub enqueue가 실패하면 +60초 재시도 알람을 걸지만, `alarm()`이 일일 정리가 아직이면 바로 return해서 outbox를 최대 24시간 안 비웠다 → 그 분기에서도 outbox를 비우고, 남으면 +60초에 다시 시도 | 같은 파일 |
| 781e131 | LOW | relay/src/site-do.ts:955 (`deleteVisitor`) | `sub:` 선택자를 §5 정규화(NFC, trim) 없이 해시해서, 같은 sub로 삭제를 요청해도 200 `{deleted_threads:0}`을 돌려주고 데이터가 남았다(GDPR 삭제 실패) → 같은 정규화 적용 | 같은 파일 |
| dab5a12 | MED | float/mem/memcore/cli.py (`cmd_supersede`, `cmd_retire`, add-many `retire_source`, `add --supersedes`) | pane 세션이 `mem link --rel replaces`로는 못 하는 일, 즉 owner·controller 기억 숨기기를 이 네 경로로는 할 수 있었다(프롬프트 주입된 세션이 오너 기억을 지움) → `link_allowed`와 같은 규칙(`hide_allowed`, `retire_source_allowed`). Floaterm 본체(pane id 없음)는 영향 없음 | tests/test_audit_1212.py (자기 scope는 계속 가능한지도 확인) |
| dab5a12 | MED | float/mem/memcore/live.py:146, cli.py:275 | `str.splitlines()`가 U+2028/U+2029/U+0085도 줄바꿈으로 봐서, 그런 문자가 든 오너 프롬프트 기록이 두 조각으로 깨져 조용히 버려졌다 → 바이트로 나눔 (codex 경로처럼) | 같은 파일 |
| dab5a12 | MED | float/mem/memcore/dream_session.py:407 (`schema_errors`) | stale 항목에 list/dict id가 오면, 패킷을 claim하고 merge를 쓴 뒤 `TypeError`로 죽었다. 결과 기록은 없고 재시도도 막혔다 → 스키마 단계에서 거부 | 같은 파일 |
| dab5a12 | MED | float/mem/memcore/ingest.py:108 | 오너가 아닌 Telegram chat의 메시지도 `from_role="owner"`로 저장돼, recall에서 신뢰된 오너 말로 표시됐다(코드 주석은 "never 오너"라고 함) → 오너 chat이 아닌 메시지가 하나라도 있으면 `tg-unknown` | 같은 파일 |
| a579337 | MED | free-pipeline/harness/relay.py:99 | mailbox 앞쪽 512 KiB만 읽어서, 파일이 커진 뒤 새로 붙은 `blocked` 보고는 영영 알림이 안 갔다 → 끝쪽 512 KiB를 읽음 | tests/test_audit_1212.py |
| a579337 | (위와 같은 원인) | relay.py `reply()` | 다음 C-id를 앞쪽 512 KiB에서만 계산해서 이미 있는 번호를 재사용했고, 그 답장은 세션에 전달되지 않았다 → 파일 전체를 훑어 최댓값 | 같은 파일 |
| a579337 | MED | free-pipeline/harness/qa_broker.py:435, 599 | Chrome이 없거나 요청 JSON이 너무 깊으면(RecursionError) 예외가 나서, 이미 지운 요청 묶음 전체가 결과 없이 사라졌다. 세션은 120초씩 기다렸고, 요청마다 repo 스냅샷(최대 200 MB)이 TMPDIR에 남았다 → 요청마다 오류 결과를 쓰고 정리함 | 같은 파일 |
| a579337 | LOW | free-pipeline/session/wait-mail.py:13 | 현재 디렉터리 기준으로 읽어서, 하위 폴더에서는 새 작업을 못 봤다(+ 같은 512 KiB 앞부분 문제) → `FLH_REPO` 사용 + 끝부분 읽기 | 같은 파일 |
| a579337 | LOW | free-pipeline/harness/tool_test.py:102 | `platform/model:status`를 첫 `:`에서 잘라서 `...:free`, `gpt-oss:20b` 모델의 `only_this_model`이 항상 False였다 → 마지막 `:` (`only_this_model()`) | 같은 파일 |
| 87a2f75 | LOW | float/test/relay-test.sh:55 | GNU `stat -f`가 stdout에 출력한 뒤 실패해서 Linux에서 거짓 FAIL이 났다 → GNU 형식을 먼저 시도 | 직접 실행 14/14 |
| 87a2f75 | LOW | float/test/relay-test.sh:68 | tty가 없으면 `set -m`이 무시돼 `tail -F`가 살아남고 `wait`가 끝나지 않았다(CI에서 무한 대기) → 자식 프로세스도 종료 | 직접 실행, 남은 프로세스 없음 확인 |

## 보고만 한 것 (수정 안 함)

수정하지 않은 이유: Swift/macOS 전용이라 재현 불가, 프라이버시 보호 장치를 약하게 하는 변경, 또는 프로토콜/설계 결정이 필요한 변경.

### HIGH

| 위치 | 상태 | 결함 | 실패 시나리오 | 제안 |
|---|---|---|---|---|
| macos/Sources/Features/Float/FloatProxyDecisionCenter.swift:110, 344-358, 386-399 (호출: FloatMobileServer.swift:1380, `workers` concurrent 큐 :1825/1885) | CONFIRMED-BY-READING (경로), 크래시 자체는 PLAUSIBLE | 폰에서 proxy 카드에 답하면 mobile 서버의 worker 스레드에서 `apply`가 돈다. 그 안에서 "Main thread only"인 `FloatOwnerBot`(Browser/FloatOwnerBot.swift:142)의 `cancel`/`askReply`와 `FloatEvents.record`를 main이 아닌 스레드에서 부른다 | 오너가 폰에서 OK/바꿔를 누르는 순간 bot의 main 스레드 poll이 같은 dictionary를 건드리면 data race가 난다. 앱이 죽거나 대기 질문 표가 깨져 이후 답이 사라진다 | `proxyAnswer` 본문을 `DispatchQueue.main.sync`로, 또는 lock 해제 뒤 부작용을 main으로 넘기기 |

### MED (보고만, 13건)

| 위치 | 상태 | 결함 → 시나리오 |
|---|---|---|
| macos/Sources/Ghostty/Ghostty.App.swift:831 | CONFIRMED-BY-READING (src/Surface.zig:4524 확인) | Floaterm의 "로컬 경로는 절대 실행 안 함" 분기는 `.text`에서만 돈다. Cmd+클릭 링크는 `.unknown`으로 들어오므로 `NSWorkspace.shared.open(url)`(:882)에 닿는다 → 출력된 `./run.command`나 `/Applications/X.app`을 Cmd+클릭하면 실행된다. 반대로 "Open Config"(.text)는 뷰어로 간다. 제안: `.unknown`에도 적용 |
| macos/Sources/App/AppDelegate.swift:1011 | CONFIRMED-BY-READING | `willPresent`가 `userInfo["surface"]`가 없으면 `[]`를 돌려준다 → 앱이 앞에 있을 때 "로그인이 만료됐어"(FloatAuthHealth), 계정 전환 같은 앱 수준 알림이 배너도 알림 센터 기록도 없이 사라진다 |
| free-pipeline/session/sandbox.sb.in:27-36 | PLAUSIBLE (macOS) | `(allow mach-lookup)` 전체 허용 + `/usr/bin` 실행 허용 → 샌드박스 안의 모델이 `pbpaste`로 클립보드(토큰/비밀번호일 수 있음)를 읽어 무료 provider 프롬프트로 보낼 수 있다. 제안: pasteboard 서비스와 pbpaste/pbcopy/screencapture 차단 + gate probe |
| macos/Sources/Features/Float/FloatMobileServer.swift:240-253 | CONFIRMED-BY-READING | `write`가 블로킹 쓰기(최대 10초) 동안 lock을 잡는다. `cut()`도 같은 lock이 필요 → 연결이 멈춘 폰을 끊으면 main 스레드가 소켓당 최대 10초 멈춘다 |
| FloatListGuard.swift:202-221, FloatOwnerLinkSettingsView.swift:199-207 | PLAUSIBLE | trust 목록 확인이 `FloatOwnerPresenceGate` 없는 평범한 NSAlert다. FloatOwnerPresence.swift:284가 직접 말하듯, pane 자식 프로세스는 Accessibility로 "허용"을 누를 수 있다 → alt-engine 명령이나 owner-link inbox가 오너 없이 신뢰된다 |
| FloatFileViewer.swift:376-377 | PLAUSIBLE | `.atomic` 저장이 원래 권한·xattr을 버린다 → 0600인 `.env`가 저장 후 0644가 되고, 스크립트는 실행 비트를 잃는다 |
| Browser/FloatPaneLogin.swift:190 + FloatAPIService.swift:753 | CONFIRMED-BY-READING | `pane_login_account_mismatch` 이벤트의 `profile_email`, `screen_email`이 sanitizer를 통과한다 → `read` scope를 가진 로컬 앱이 `/v1/events`로 두 계정 이메일을 받는다 |
| FloatAPIApps.swift:269-280, 447-457 | CONFIRMED-BY-READING | `touch()`(lastUsedAt)가 전체 저장을 거친다. Keychain 세대는 먼저 올리고, 파일 쓰기가 한 번 실패하면 `cache = []`가 된다 → 이후 모든 연결 앱 인증이 실패하고, 다음 "create"가 기존 항목을 영구 삭제한다 |
| Browser/FloatAssistantTools.swift / FloatAssistant.swift `guardPlan` | PLAUSIBLE | assistant pane에서 `browser_reload`/`back`/`forward`는 guard 밖이고 `.formResubmitted`가 허용된다 → 승인된 "구매" 한 번 뒤에 reload로 POST가 반복될 수 있다 |
| FloatAltEngine.swift:215-223 | CONFIRMED-BY-READING | `proc_listchildpids`의 반환값(개수)을 바이트로 취급한다(같은 repo의 FloatProcessTable.swift:372는 개수로 씀) → 시간 초과 때 `/bin/sh`만 죽고 자식은 고아로 계속 돈다 |
| FloatClientJobs.swift:719-722 | CONFIRMED-BY-READING | 끝난 job을 지우지 않는다 → 256번째 이후 job은 앱을 재시작할 때까지 거부되고, job마다 출력 ~512 KB를 쥐고 있다 |
| FloatProxyDecisionCenter.swift:227, 444-474, 506-533; FloatProxyDecision.swift:1803 | CONFIRMED-BY-READING | 조용한 시간에 올라온 카드(`quiet=true`)는 재시작했거나 끝나기 직전에 올라왔으면, 약속한 "다시 물어봄" 없이 자동 실행된다 |
| float/api/generator/main.swift:31, 40-44 | CONFIRMED-BY-READING | 생성기가 비공개 도구(`tools.private.json`, gitignore 안 됨)를 추적되는 `float/mcp/main.swift`에 써넣는다. drift 테스트는 이 파일을 검사하지 않는다 → 비공개 도구 이름과 스키마가 다음 커밋이나 upstream PR로 나간다 |

### LOW (보고만, 32건)

| 위치 | 상태 | 결함 → 시나리오 |
|---|---|---|
| float/legal-mcp/legal_mcp/guard.py:72 | CONFIRMED | PII용 "digits" 보기가 숫자 사이의 모든 구분자를 지워, `개정 2023.3.21 2023.9.1`이나 `부칙 <제07929호,2006.4.28>` 같은 평범한 법령 문장을 주민번호·전화번호로 보고 거부한다. 고치려면 PII 차단을 약하게 해야 해서 보고만 함 (제안: 날짜 토큰·천 단위 콤마만 예외) |
| float/messenger/widget/src/loader.ts:183-202 | CONFIRMED | `setIdentityProvider`를 패널 준비 뒤에 부르면 패널에 전달되지 않는다 → 로그인 후 cross-device resume이 안 됨. 프로토콜에 메시지 추가가 필요 |
| float/messenger/package-lock.json | CONFIRMED | lock 파일에 workspace(sdk, widget)가 없고 peer 충돌이 있어 `npm ci`가 실패한다 |
| float/mem/memcore/cli.py:127 (+ store.py:627) | CONFIRMED | pane이 `mem add --scope controller`로 다른 scope에 쓸 수 있다. session-start recall에는 출처 라벨이 없다. 정상 사용을 막을 수 있어 보고만 함 |
| free-pipeline/bin/free-session.sh:63-66 | PLAUSIBLE | `screen -X stuff`가 `^M`/`^C`를 해석해서 "한 줄만" 보장을 우회한다 |
| free-pipeline/harness/tool_test.py:337-338 | CONFIRMED-BY-READING | 모델이 쓴 pytest 재실행에 timeout이 없다(무한 루프 테스트면 멈춤). macOS 샌드박스가 필요해 재현 못 함 |
| free-pipeline/bin/router.sh:51-53, harness/relay.py:233-239 | CONFIRMED-BY-READING | 재부팅 뒤 오래된 pid 파일로 엉뚱한 프로세스에 SIGTERM을 보낸다 |
| free-pipeline/start-free-claude.sh:47 | CONFIRMED-BY-READING | `xargs`로 trim해서 공백 두 칸이나 백슬래시가 든 차단 경로가 안 맞는다(fail-open). `'`가 있으면 매번 실행 오류 |
| macos/Sources/Ghostty/Ghostty.Shell.swift:194 | PLAUSIBLE (upstream) | 드롭한 파일 이름의 `\n`을 escape하지 않는다 → bracketed paste가 없으면 두 번째 줄이 실행된다 |
| macos/Sources/Ghostty/Ghostty.App.swift:521-525 | CONFIRMED-BY-READING (upstream) | 확인이 필요한 text 없는 OSC 52 쓰기를 기록 없이 버린다 |
| FloatMobileServer.swift:705, 1062, 459 | CONFIRMED-BY-READING | `cut()`이 lock 밖에서 돌아 재사용된 fd를 shutdown할 수 있다 |
| FloatMobileServer.swift:477-507 | PLAUSIBLE | `ensureListener`가 직렬화되지 않아 listener가 추적되지 않는 상태가 될 수 있다 |
| FloatMobileServer.swift:419-423 | PLAUSIBLE | `macKeyCache`에 lock이 없다 → 키가 두 번 생성되면 페어링된 폰이 깨진다 |
| FloatMobileChat.swift:430-434, 652-664 | CONFIRMED-BY-READING | 채팅 로그 쓰기가 실패해도 inbox 줄은 되돌리지 않는다 → 재시도하면 controller가 메시지를 두 번 받는다 |
| FloatEvents.swift:137-161 | PLAUSIBLE | 1 MiB보다 긴 한 줄이 있으면 이벤트 리더가 그 자리에서 멈춘다 |
| FloatMobileScreens.swift:190-199 | CONFIRMED-BY-READING | 버려진 줄 때문에 커서가 실제 위치와 어긋난다 |
| FloatDefaultPlugins.swift:231-240 | PLAUSIBLE | timeout이 손자 프로세스를 죽이지 않아 읽기가 계속 막힌다 |
| FloatMemory.swift:363-367 | PLAUSIBLE | stdin을 다 쓴 뒤에야 stdout을 읽어서 파이프 교착이 날 수 있다 |
| FloatPeerPairing.swift:111-117 | CONFIRMED-BY-READING | 쓴 다음에 chmod 0600을 하고 그 결과를 무시한다 → 잠깐(실패하면 계속) 0644 |
| Browser/FloatBrowserControl.swift:758, Browser/FloatOwnerAsk.swift:157 | CONFIRMED-BY-READING | 스크린샷(CAPTCHA, 로그인 화면 포함)을 정리하지 않는다 |
| Browser/FloatPaneLogin.swift:58-81, 503 | CONFIRMED-BY-READING | main 스레드에서 동기 `lsof`와 프로세스 스캔을 한다 → UI가 멈춘다 |
| FloatProxyDecisionCenter.swift:585-589 | CONFIRMED-BY-READING | append가 실패해도 `reported=true`로 둔다 → 재시작 뒤 controller가 같은 일을 두 번 한다 |
| FloatProxyDecisionCenter.swift:228-236 | CONFIRMED-BY-READING | replace할 때 새 카드를 먼저 쓴다 → supersede 쓰기가 실패하면 열린 카드가 두 개가 된다 |
| FloatSubagents.swift:323-325 | CONFIRMED-BY-READING | 명령줄에 "mcp"가 들어 있으면 MCP 서버로 본다(fail-open) → `npm run build:mcp` 같은 백그라운드 작업이 auto-close에 죽는다 |
| FloatPeerService.swift:70-75, FloatSchedule.swift:226-230 | CONFIRMED-BY-READING | 디코드에 실패하면 백업 없이 빈 원장으로 덮어쓴다 → peer 메시지가 replay로 영구 실패하고 일정이 사라진다 |
| FloatPracticeTools.swift:124-126 | PLAUSIBLE | `terminationHandler`를 `run()` 뒤에 설정해서, 가끔 5초 timeout으로 "증거 못 찾음"이 된다 |
| FloatPermissionPrompt.swift:217-251 + FloatTrustCarryOver.swift:227-242 | PLAUSIBLE | 화면 글자만 보고 trust 대화상자에 자동으로 답한다 → 가짜 박스로 숫자+Enter를 입력하게 만들 수 있다 |
| float/mcp/main.swift:536 | CONFIRMED-BY-READING | `timeout_ms`를 제한하지 않는다 → 아주 큰 값이면 overflow trap으로 MCP 도우미가 죽고, 음수면 timeout이 꺼져 영원히 기다린다 |
| float/xctest.sh:80-82, 141-142 | PLAUSIBLE | 동시에 두 번 실행하면 한쪽이 다른 쪽의 test host를 죽인다 |
| float/xctest.sh:96-112 | PLAUSIBLE | `FLOAT_TEST_SRC`가 다른 체크아웃을 가리키면 `rsync --delete`가 거기 있는 미커밋 파일을 지운다 |
| float/llama/build-llama-server.sh:30-37 | CONFIRMED-BY-READING | HEAD만 비교한다 → 수정된 작업 트리나 바뀐 캐시 바이너리가 그대로 서명돼 번들된다 |
| float/release/remote-sign.sh:240 | CONFIRMED-BY-READING | 중첩된 `$()`의 실패를 `set -e`가 못 잡는다 → `--key ""`로 나중에 엉뚱한 notarytool 오류가 난다 |

(합계: HIGH 1 = 보고 1. MED 24 = 수정 11 + 보고 13. FloatAltEngine과 FloatClientJobs는 감사자가 LOW-MED로 매긴 것을 MED로 셌다. LOW 42 = 수정 10 + 보고 32. relay.py의 C-id 재사용은 같은 원인의 MED 1건으로 셌다.)

## 삭제 후보 (제안만, 삭제하지 않음)

- float/legal-mcp: `tools.py:450-451`(`_law_version` 중복), `tools.py:1` docstring의 "6 tools"(실제 10개)
- float/messenger/sdk: `types.ts:75` `ResumedThread`, `live.ts:119` `lastSeenId`; widget `i18n.ts`의 쓰지 않는 키 `connection.live/polling`, `loading`
- float/messenger/relay: `sites.secret_wrapped`/`prev_secret_wrapped` (쓰기만 하고 아무도 풀지 않음; migration 주석도 낡음), `siteCache`의 음성 항목이 무한히 늘어남(LRU 권장)
- float/mem: `store._relevance`, `store.lines_top_probe`, `notes.looks_secret`, `roles.Roles.keys`, `ingest.migrate_owner_tags` 계열(일회성 마이그레이션), `dream.py` API 경로(기본 꺼짐), `backfill.pilot_selection`
- free-pipeline: `harness/scorecard_backfill.py`(일회성), `session_home._migrate_home` 등(~150줄 마이그레이션)
- macOS Float: `FloatDrainFirst.swift`, `Browser/FloatCodexRegistration.swift`(테스트만 참조), `FloatOwnerBotFilter.answer`, `FloatLoginScripts.clickAuthorize`, `FloatChallenge.isChallenge`, `FloatControllerRedesignation`, `FloatBackgroundWork.paneBackgroundCommands`, `FloatLimitAction`, `FloatTaggerServer.environment`, `FloatPresetLauncher.surfaceConfiguration`, `FloatCodexNotify.notify/optionalNotify`, `FloatCollectorRunner.run`, `FloatMobileProtocol.normalizedCode`
- macOS 기타: `AppDelegate.terminate()`/`reviewWindows(_:)` (:1423-1488), Sparkle 업데이트 UI 전체(`sparkleEnabled = false`), `checkForUpdates`의 `return` 뒤 코드(:1063). `com.mitchellh.ghostty.*` 알림·pasteboard 이름이 Ghostty와 겹친다(삭제가 아니라 이름 변경 후보)
- .github: workflow가 없는데 `dependabot.yml`/`pinact.yml`, `scripts/*`, VOUCHED/discussion 템플릿이 있음. `Makefile`의 `glad` 타깃. `skills/README.md`에 `legal-review`가 빠져 있음(문서 누락)
