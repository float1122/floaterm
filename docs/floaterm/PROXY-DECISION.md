# 대리 결정 / Proxy decisions

[한국어](#한국어) · [English](#english)

---

## 한국어

### 뭘 하나요

컨트롤러 칸이 오너 대신 하나로 정하면, Floaterm이 그걸 오너 봇(텔레그램)과 폰 결정 카드에 올려요. 카드와 봇 메시지는 **고른 것과 이유를 맨 앞에** 보여주고, 그다음 질문(한 줄, 200자까지)과 근거 기억의 앞부분(100자쯤)을 보여줘요.

오너 답에 따라 이렇게 돼요:

- **OK**: 그대로 해요.
- **바꿔**: 멈추고 바꿀 내용을 기다려요.
- 다른 내용: 그 답대로 가요.
- 정한 시간(기본 5분) 동안 답이 없으면: 오너가 허락한 종류일 때만 그대로 실행해요.

**기본은 꺼져 있어요.** 설정 ▸ 오너 봇 ▸ 대리 결정에서 켜고 저장해요.

- 켜도 답 없이 실행하는 종류는 처음엔 하나도 없어요. 설정 창에서 고른 종류(`autoCategories`)만 답 없으면 실행해요.

- 설정 파일은 이 창이 서명해서 저장해요.
- 서명이 없거나 맞지 않으면(손으로 고쳤거나 다른 프로그램이 썼으면) 꺼진 걸로 읽어요.
- 그때는 설정 창에 안내가 떠요. 다시 켜고 저장하면 돼요.

### 도구 (컨트롤러 칸 전용)

- `owner_decide{question, options[2..6], pick, reason (140자까지), cites:[기억 id], category, topic?, context?, timeout_min?, replace?}`
  - 바로 돌아와요: `{id, mode, deadline, confidence, cites, dropped_cites, hold_reason?}`.
- `owner_decide_status{id}`
  - 결과 줄이 오면, 또는 앱을 다시 켠 뒤에 써요. 폴링하지 마요.
  - 돌려주는 것: `{state, action, pick, question, cites, deadline, hold_reason, answer, late, by, delivered, quiet_paused}`.
- 두 도구 모두 이름에 `owner`가 있어서 로컬 API never-list에 걸려요.
  - 연결된 앱은 어떤 권한으로도 못 불러요.
  - 핸들러도 컨트롤러 칸인지 다시 확인해요.

결과가 나오면 컨트롤러 칸이 쉬고 있을 때 **id만 담은 알림 한 줄**이 들어가요. 앱을 다시 켜도 한 번만 들어가고, 6시간 안에 못 넣으면 버려요.

- `[Floaterm 결정 <id>] 결과 도착 — owner_decide_status로 확인`
- `[Floaterm 결정 <id>] 실행 뒤 오너 답 도착 — owner_decide_status로 확인`

줄만 믿지 말고 `owner_decide_status`로 확인한 뒤 `action`대로 해요:

- `run_pick`: pick을 실행해요.
- `follow_owner_answer`: answer대로 해요.
- `do_not_run`: 만료됐거나 대체됐어요. 하지 마요.
- `owner_cancelled_after_run`: 실행 뒤에 오너가 취소했어요. 되돌려요.
- `owner_answered_after_run`: 실행 뒤에 오너가 답했어요. 답대로 다시 해요.
- `wait`: 아직 기다려요.
- `already_reported`: 이미 한 번 알려준 결과예요. 다시 실행하지 마요. 그때 준 action은 `reported_action`에 있어요.

실행하라는 action(`run_pick`, `follow_owner_answer`, `owner_*_after_run`)은 한 번만 줘요. 앱을 다시 켜도 그대로예요. status로 이미 읽은 결과는 알림 줄도 안 쳐요.

그 전엔 그 결정에 대해 아무것도 하지 마요.

### 근거

`cites`는 기억(mem)의 id예요. Floaterm이 `mem cites --query-stdin --tag-terms`로 직접 읽어요.

- **남기는 근거:** 확인된 오너 말(`오너`, `오너결정논리`)이나 이전 대리 결정 기록만요.
- **빼는 근거:** 나머지(`오너언급`만 있는 것, 대체된 것, 없는 것)는 빼고 `dropped_cites`로 돌려줘요.
- 남긴 근거만 카드·기록·기억에 남아요.
- 근거마다 앞부분(100자쯤, 한 줄), 질문+고른 것과 겹치는 낱말 수, 질문 낱말 수, 그 기억의 주제 태그가 질문이나 카드 종류의 낱말과 맞는 수도 같이 읽어요. 흔한 말(지금·오너·결정·하자 …)은 세지 않아요.

점수 = Σ 무게 × 최근성 (반감기 90일)

- 무게: `오너결정논리` 3, `오너` 2, 이전 확인된 대리 결정 2, 이전 자동 실행 0.7, 이전에 바뀐 결정 −2
- 확신: high ≥ 3, medium ≥ 1.5, 그 밖은 low

### 자동 실행 안 하는 것 (hold)

다음 중 하나라도 해당하면 시간이 지나도 실행 안 하고 답을 기다려요. 24시간 지나면 만료되고 아무것도 안 해요.

- 꺼져 있음
- `category`가 없거나, 자동 가능 목록(`general`, `ops`, `release`, `design`, `schedule`, `content`, `research`, `code`, `other`)에 없음
- 자동 실행 안 하는 종류에 걸림 (자세한 건 아래)
- 오너가 설정에서 고르지 않은 종류 (`not_auto:<종류>`)
- 확신이 low
- `오너결정논리` 근거가 없거나, 그 근거가 이 카드와 안 맞음: 겹치는 낱말 4개 미만, 질문 낱말의 20% 미만, 또는 주제 태그가 질문·카드 종류와 안 맞음
- 같은 topic에서 오너가 전에 결정을 바꾼 적 있음
- 24시간 안에 보류됐거나 오너가 바꾼 카드, 아직 답을 기다리는 카드, 24시간 안에 이미 실행된 카드와 비슷함 (`similar_to_held`): 같은 topic(대체 포함), 같은 선택지, 또는 질문 글자 묶음이 절반 넘게 같음. 말만 바꿔 다시 올려도 자동이 안 되고, 같은 결정이 두 번 실행되지도 않아요.
- 알릴 채널이 없음 (봇도, 짝지은 폰도 없음). 올릴 때와 5분 뒤 실행하기 직전에 둘 다 확인해요.
  - 봇 전송이 실패했는데 폰도 없을 때도 멈춰요.
  - 봇 질문이 끊겼을 때도 멈춰요.
  - 외부 연결(link)은 보낸 사람을 증명하지 못해서 대리 결정 채널로 안 쳐요. 거기로 온 답도 무시해요. 답은 내장 봇과 폰 카드로만 받아요.

자동 실행 안 하는 종류는 이렇게 판단해요:

- `money`, `delete_data`, `credentials`, `bulk_send`, `legal`, `downtime`(재시작·마이그레이션·암호화·점검·restart·migrat* …), `question_lock`(질문 잠금·본인 확인)은 항상 걸려요. 설정의 추가 단어와 개인 설정 파일의 추가 종류도 걸려요.
- 숫자에 돈 단위가 붙어 있으면(30만, 9,900원인데, $300, ₩5,000, 300 USD, 10k, 5엔, 50 GBP …) `money`로 걸려요. 쉼표로 묶은 숫자(30,000)와 날짜·시각이 아닌 4자리 넘는 숫자도 걸려요. %만 붙은 숫자(CPU 80%)는 돈으로 안 봐요. 수수료·커미션·수익 배분처럼 돈 낱말이 같이 있으면 걸려요.
- 결합 문자(위아래에 붙는 점·획, 아랍 연결선)는 지우고 찾아요(결͏제 → 결제, délete → delete). 자모를 풀어 쓴 낱말(ㅅㅏㄱㅈㅔ)은 `spelled_jamo`로 걸려요.
- 라틴 글자와 키릴·그리스 같은 닮은 글자를 한 낱말에 섞으면 `mixed_script`로 걸려요. 닮은 글자만으로 쓴 낱말은 라틴 글자로 바꿔서 찾아요.
- 질문·선택지·고른 것·이유·참고·topic의 낱말을 모두 봐요.
- NFKC로 바꾸고 보이지 않는 글자를 지운 뒤 찾아요. 문장부호를 지운 것과 띄어쓰기로 바꾼 것으로도 한 번씩 더 찾아요(삭-제, re-move, force-push). 그래서 전각 글자, 숨은 글자, 사이에 넣은 문장부호로는 못 피해요.
- 영어는 낱말 변화(deleted, payments …)까지 잡아요. `stem*`은 그 낱말로 시작하는 말 전부예요.

시간이 돼도 바로 실행하지 않고, 설정·종류·근거를 그 자리에서 다시 확인해요. 하나라도 걸리면 실행 대신 멈춰요.

### 그 밖의 규칙

- **기다리는 시간:** 호출한 쪽의 `timeout_min`은 늘리기만 해요. 설정보다 짧게는 못 해요.
- **재시작·깨어남:** 앱을 다시 켜거나 Mac이 깨어나도 바로 실행하지 않아요.
  - 열린 auto 카드는 다시 기다리는 시간을 받고, 봇 질문도 다시 보내요.
  - 마지막으로 알린 실행 시각에서 6시간 넘게 지난 auto 카드는 만료돼요.
  - 깨어남 알림보다 타이머가 먼저 와도, 벽시계와 깨어 있던 시간의 차이로 잠들었던 걸 알아채서 똑같이 처리해요.
- **topic:** topic 하나에 열린 결정은 하나만 있어요.
  - 같은 topic으로 또 부르면 거절하고 기존 id를 알려줘요.
  - `replace:true`면 이전 카드는 같은 쓰기에서 `superseded`가 돼요.
- **개수 제한:** 열린 것 5, 시간당 12, 하루 60 (설정에서 바꿀 수 있어요).
- **조용한 시간:** 봇 메시지는 알림 없이 가고, 폰 푸시는 urgent 대신 normal로 가요. auto 카드는 조용한 시간 동안 실행도 만료도 안 해요. 끝나면 기다리는 시간을 새로 받고, 봇 질문을 알림 있게 다시 보내요.
- **폰 목록:** 대리 카드가 답한 건지는 서명된 결과로만 정해요. 서명 없는 답 줄로는 숨길 수 없어요.
- **무결성:** 폰 결정 카드 파일(`decisions.jsonl`)은 본인 소유 0600이어야 해요.
  - 대리 결정 줄은 줄마다 키체인 키로 서명해요.
  - 서명이 없거나 맞지 않는 줄은 무시해요.
  - 키를 못 읽으면 아무것도 올리지 않고 실행하지도 않아요.
- **감사 기록:** 그 파일에 카드와 결과 줄을 덧붙이기만 해요.
  - 이벤트(`decision_posted`, `decision_confirmed`, `decision_overridden`, `decision_auto_executed`, `decision_overridden_late`, `decision_expired`, `decision_superseded`)에는 id·종류만 있고 질문 내용은 없어요.
  - 답한 곳은 `by`로 남아요: `telegram`, `mobile`, `timer`, `app`.
- **기억:** 결과마다 `mem decide-record`로 결정 기록을 남겨요.
  - 기록에는 `대리결정/<확인|자동|변경|만료>` 태그가 붙고, 근거 기억에 이어 붙여요.
  - 실행 뒤에 바뀌면(`변경`) 그 결정의 `자동` 기록을 대체해요.
  - 이 source(`owner-decide:`)는 Floaterm만 쓸 수 있어요. `mem bundle --source`로도 신뢰 source(`owner-decide:`, `tg:` …)는 못 만들어요.

### 설정 파일 `~/.config/floaterm/owner-decide.json`

설정 창이 서명해서 써요. 본인 소유가 아니거나 권한이 0600이 아니면 기본값(꺼짐)으로 읽어요.

직접 추가할 수 있는 개인 항목은 아래와 같아요. 추가한 뒤 설정 창에서 한 번 저장해야 켜져요. `enabled`와 `autoCategories`는 설정 창이 서명한 파일에서만 먹혀요. 추가 단어·종류는 막는 쪽으로만 먹혀서 손으로 넣어도 돼요.

```json
{
  "enabled": true,
  "timeoutMinutes": 5,
  "autoCategories": ["design", "research"],
  "keywords": ["출시", "launch*"],
  "extraCategories": {"hiring": ["채용", "offer letter"]},
  "quietStart": 0,
  "quietEnd": 480,
  "maxPending": 5,
  "maxPerHour": 12,
  "maxPerDay": 60
}
```

---

## English

The controller pane makes a decision for the owner. Floaterm posts it to the owner bot and the phone decision card. The pick and the reason come first, then the question (one line) and short excerpts of the cited owner memories.

How the owner can answer:

- **OK**: the pick runs.
- **바꿔 (change)**: it stops and waits for the new text.
- Any other reply: Floaterm follows it as written.
- No answer: it runs after the timeout, but only for kinds the owner picked in Settings (`autoCategories`, none by default). The default timeout is 5 minutes; `timeout_min` can only make it longer.

**Off by default.** Only a save in Settings ▸ 오너 봇 ▸ 대리 결정 turns it on or allows kinds to run on silence, because the settings file is signed there.

**Tools (controller pane only):** `owner_decide`, `owner_decide_status`.

- Their names contain `owner`, so the local API never-list refuses them under every scope.
- The handler also checks that the caller is the controller pane.

**Results:** `owner_decide` returns at once. When there is a result, Floaterm types only this line into the controller pane: `[Floaterm 결정 <id>] 결과 도착 — owner_decide_status로 확인`.

- Don't act on that line alone. Call `owner_decide_status` and follow its `action`.
- The actions are `run_pick`, `follow_owner_answer`, `do_not_run`, `owner_cancelled_after_run`, `owner_answered_after_run` and `wait`.
- A run or an owner answer is handed out once, also across restarts. Later calls return `already_reported` (with `reported_action`): don't run it again. A result already read through status gets no notice line.

**Cites:** these are memory ids. Floaterm reads them itself with `mem cites --query-stdin --tag-terms`.

- Only verified owner words (`오너`, `오너결정논리`) and prior proxy records are kept and stored.
- The rest is dropped and listed back in `dropped_cites`.
- Score = Σ weight × recency (90-day half-life). High is ≥ 3, medium ≥ 1.5, anything else is low.

**Never auto-run:** in these cases the card waits for a reply and expires after 24 h.

- The feature is off.
- The category is missing, not on the plain list, or not one the owner allowed (`not_auto:<kind>`).
- It touches money (also any number with a currency or unit such as 원, k, yen, GBP; comma-grouped numbers; numbers of 4+ digits that are not a date or time; a bare percent such as CPU 80% is not money unless a money word like fee or commission is next to it), data deletion, credentials, bulk sends, legal matters, downtime (restart, migration, encryption, maintenance …) or question-locked work.
  - These always hold. Words are checked in every field after NFKC, with invisible characters removed, punctuation removed or turned into spaces, look-alike Cyrillic/Greek letters folded to Latin, and English inflections included. Combining marks and the Arabic tatweel are removed first. A word mixing Latin with look-alike letters holds (`mixed_script`), and so does spelled-out Hangul jamo (`spelled_jamo`).
  - Extra words and categories from settings hold too.
- Confidence is low.
- There is no `오너결정논리` cite about this card: it needs 4+ shared words (common words left out), at least 20% of the question's words, and a topic tag matching the question or the card's category.
- The owner changed a decision on the same topic before.
- It is like a card held or changed by the owner in the last 24 h, a card still waiting for an answer, or a card that already ran in the last 24 h (same topic, replace included; same options; or the question reworded) (`similar_to_held`). The same decision never runs twice on its own.
- No channel can reach the owner (checked when posting and again right before the timer runs it).
  - The external link cannot prove the sender, so it is never a proxy channel and its replies are ignored. Answers come only from the built-in bot and the phone card.
  - A lost bot question also holds the card.

Settings, guards and cites are checked again right before the timer runs a card.

**Restart and wake:** nothing runs right away.

- Open auto cards get a fresh wait, and the bot question is sent again.
- Auto cards more than 6 h past the last deadline the owner was told expire.
- A sleep is also detected from the wall clock jumping past the awake-time clock, so a tick that beats the wake notification never runs a card.

**Integrity and other rules:**

- `decisions.jsonl` must be a 0600 file owned by this user.
- Every proxy line is HMAC-signed with a Keychain key. Unsigned or altered lines are ignored.
- There is one open decision per topic. `replace:true` supersedes the old one in the same write.
- Rate limits apply.
- During quiet hours, the bot message is silent and the phone push is normal instead of urgent. Auto cards neither run nor expire then; when quiet hours end they get a fresh wait and the bot asks again, out loud.
- The phone list shows a proxy card as answered only from its signed result; an unsigned answer line cannot hide it.
- `mem bundle --source` refuses trusted sources (`owner-decide:`, `tg:` …).
- Events carry ids and categories only.
- Each outcome is stored in memory as a `대리결정/<outcome>` decision linked to its cites. A later `변경` replaces the `자동` row.
