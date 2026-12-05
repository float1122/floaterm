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
- 고를 수 있는 건 안전 종류 다섯 개뿐이에요: `schedule`(일정), `content`(문구), `order`(순서), `naming`(이름), `design`(디자인). 그 밖의 종류(`general`, `other`, `ops`, `release`, `research`, `code`)는 카드는 올릴 수 있지만 **늘 오너 답을 기다려요.** 설정 파일에 적어도 안 먹혀요.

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
- `category`가 없거나, 카드 종류 목록(`general`, `ops`, `release`, `design`, `schedule`, `content`, `order`, `naming`, `research`, `code`, `other`)에 없음
- 자동 실행 안 하는 종류에 걸림 (자세한 건 아래)
- 안전 종류(`schedule`, `content`, `order`, `naming`, `design`)가 아님 (`category:not_safe_kind`). 설정과 상관없이 늘 기다려요.
- 안전 종류인데 질문·선택지가 그 종류에 안 맞음 (`category:action_verb`, `category:off_kind`, 자세한 건 아래)
- 오너가 설정에서 고르지 않은 종류 (`not_auto:<종류>`)
- 확신이 low
- `오너결정논리` 근거가 없거나, 그 근거가 이 카드와 안 맞음: 겹치는 낱말 4개 미만, 질문 낱말의 20% 미만, 또는 주제 태그가 질문·카드 종류와 안 맞음
- 같은 topic에서 오너가 전에 결정을 바꾼 적 있음
- 보류·변경·실행·만료된 지 24시간이 안 된 카드(답이 없던 카드는 올린 때부터 셈), 또는 아직 답을 기다리는 카드와 비슷함 (`similar_to_held`): 같은 topic(대체 포함), 같은 선택지, 또는 질문 글자 묶음이 절반 넘게 같음. 말만 바꿔 다시 올려도 자동이 안 되고, 그 24시간 안에는 같은 결정이 또 저절로 실행되지 않아요. 24시간이 지난 뒤나 비슷하다고 못 알아본 표현까지 막지는 못해요.
- 알릴 채널이 없음 (봇도, 짝지은 폰도 없음). 올릴 때와 5분 뒤 실행하기 직전에 둘 다 확인해요.
  - 봇 전송이 실패했는데 폰도 없을 때도 멈춰요.
  - 봇 질문이 끊겼을 때도 멈춰요.
  - 외부 연결(link)은 보낸 사람을 증명하지 못해서 대리 결정 채널로 안 쳐요. 거기로 온 답도 무시해요. 답은 내장 봇과 폰 카드로만 받아요.

자동 실행 안 하는 종류는 이렇게 판단해요:

- `money`, `delete_data`, `credentials`, `bulk_send`, `legal`, `downtime`(재시작·마이그레이션·암호화·점검·restart·migrat* …), `question_lock`(질문 잠금·본인 확인)은 항상 걸려요. 설정의 추가 단어와 개인 설정 파일의 추가 종류도 걸려요.
  - `legal`은 `법` 한 글자로 찾지 않아요(방법·문법). 대신 불법·위반·규정·규칙·정관·공증·내용증명·합의·항소·가처분·벌금·과태료·원천징수·고지·판결, terms·ToS·EULA 같은 낱말로 찾아요. 그래서 "불법인지 보고 진행", "법 위반 아니면 진행"도 걸려요.
- 한자·일본어 돈 낱말(支払·支付·決済·振込·送金·返金·料金·汇款·转账·退款 …)도 `money`로 걸려요.
- 숫자에 돈 단위가 붙어 있으면(30만, 9,900원인데, $300, ₩5,000, 300 USD, 10k, 5엔, 50 GBP, 20 euros, 30萬원 …) `money`로 걸려요. 한글 수사 금액(오백원, 육백 원, 구천구백원, 일억)도 걸려요. 수사 금액은 단위 묶음 16개까지 되돌아가지 않고 봐서, 아주 긴 입력도 입력 길이에 비례한 시간만 걸려요. 묶음 기호가 있는 숫자(30,000, 9_900), 1+1, 날짜·시각이 아닌 **4자리 이상** 숫자(9900-, 9900/월, 1234. 포함)도 걸려요. ₩·€·₿ 같은 통화 기호는 숫자가 없어도 걸려요. %만 붙은 숫자(CPU 80%)는 돈으로 안 봐요. 수수료·커미션·수익 배분처럼 돈 낱말이 같이 있으면 걸려요.
- 결합 문자(위아래에 붙는 점·획, 아랍 연결선)는 지우고 찾아요(결͏제 → 결제, délete → delete). 따로 떨어진 한글 자모가 하나라도 있으면 `spelled_jamo`로 걸려요: 풀어 쓴 낱말(ㅅㅏㄱㅈㅔ), 반각 자모, 낱말 사이에 끼운 자모(지ㅇ워, 결ᆢ제). NFKC로 바꾼 뒤에도 안 붙은 자모를 세요.
- 낱말 안에 숫자를 섞거나(de1ete), 한글 낱말 사이에 다른 글자를 끼우거나(결1제, 결a제, 삭a제, 결漢제, 결Ⅱ제, 결½제, 결々제, 결ⓐ제, 서a버 재a시작), 괄호·동그라미 한글을 끼우거나(삭㈎제), 글자를 띄어 쓰거나(d e l e t e), 잘라 쓴 것(dele te, res tart, ref und: 한쪽이 3글자 이하)도 붙여서 한 번 더 찾아요. 한글 글자를 끼운 것(환쀍불)은 못 풀어요. 안전 종류의 질문·선택지에서는 이런 낱말이 종류에 안 맞아서 보류돼요. 완벽하진 않아요.
- 라틴 글자와 키릴·그리스·리수 같은 닮은 글자를 한 낱말에 섞으면 `mixed_script`로 걸려요(ꓒelete). 닮은 글자만으로 쓴 낱말은 라틴 글자로 바꿔서 찾아요(작은 대문자 ᴅᴇʟᴇᴛᴇ·ʀᴇꜰᴜɴᴅ, 동그라미 글자 ⓓⓔⓛⓔⓣⓔ 포함).
- 질문·선택지·고른 것·이유·참고·topic의 낱말을 모두 봐요.
- NFKC로 바꾸고 보이지 않는 글자를 지운 뒤 찾아요. 문장부호를 지운 것과 띄어쓰기로 바꾼 것으로도 한 번씩 더 찾아요(삭-제, re-move, force-push). 그래서 전각 글자, 숨은 글자, 사이에 넣은 문장부호로는 못 피해요.
- 영어는 낱말 변화(deleted, payments …)까지 잡아요. 끝 자음을 겹쳐 쓴 것(stopped, banned, formatting)과 끝 e가 빠진 것(wiping)도 잡아요. `stem*`은 그 낱말로 시작하는 말 전부예요.
- 한국어 동사는 활용형까지 잡아요. 줄기(끄, 멈추, 지우, 날리, 없애, 치우, 비우, 밀 …)의 마지막 글자에 활용 받침(ㄴ·ㄹ·ㅁ·ㅂ·ㅆ)이 붙은 꼴도 같은 동사로 봐요: 끌게·끈다·끕시다, 멈출까, 날릴까, 지웁시다, 없앱시다, 치웁시다, 밀고. 받침이 아무거나는 아니에요(끝은 끄가 아님). 한 글자 줄기(끄, 켜, 열, 풀, 밀)는 뒤에 어미가 붙을 때만 봐요(연말·미팅·열 시는 동사가 아님).
- `이자`·`인하`는 낱말 첫머리에서만 돈으로 봐요(줄이자, 승인하자는 아님).

#### 안전 종류에 맞아야 실행해요

낱말 목록은 끝까지 다 채울 수 없어요. 그래서 **안전 종류 카드도 그 종류에 확실히 맞을 때만** 답 없이 실행해요. 아니면 `category:action_verb`(행동 동사가 있을 때)나 `category:off_kind`(없을 때)로 보류해요. 잘못 기다리는 건 괜찮고, 잘못 실행하는 건 안 돼요. 동사와 낱말은 질문과 선택지에서만 봐요. 이유·참고·topic은 위 종류 낱말로 봐요.

- **안전 종류, 허용 동사, 그 종류 낱말:**
  - `schedule`(일정): 옮기기·바꾸기 — 회의·미팅·일정·마감·시간·날짜·약속·발표 … (통화는 뺐어요: 전화이기도 하고 화폐이기도 해요)
  - `content`(문구): 바꾸기 — 문구·제목·카피·문장·오타·글·caption·headline …
  - `order`(순서): 바꾸기·옮기기·올리기·내리기 — 순서·순위·우선순위·정렬 … (배치는 뺐어요: 배치 작업과 헷갈려요)
  - `naming`(이름): 바꾸기 — 이름·명칭·파일명·라벨·title·label …
  - `design`(디자인): 바꾸기·옮기기·올리기·내리기 — 색·아이콘·폰트·버튼·레이아웃·크기 … (background는 뺐어요: background job)
  - 한국어 종류 낱말은 낱말 전체로 맞아야 해요. 조사가 붙거나(회의를, 제목으로) 종류 낱말끼리 붙여 쓴 것(회의시간, 배경색)은 돼요. 종류 낱말로 시작하기만 하는 다른 낱말(회의록, 글로벌, 색인)은 안 돼요.
- **어디서든 보류하는 낱말:** 시스템·데이터·사람·게시·바깥 낱말이 질문·선택지 어디든 있으면 보류해요. 서버·DB·데이터·도메인·계정·배포·설정·로그·사용자·고객·앱·가격, 테이블·버킷·디스크·볼륨·노드·웹훅·크론·네임스페이스·드라이브·캐시·플래그, 외부·공개·업로드·출시·오픈·회의록·녹화·폴더·푸시·메일·알림·공지·광고·링크·채널, server·db·table·bucket·disk·volume·webhook·cron·namespace·drive·public·external·internal·ip·export·release·ship·launch·job·url … 한국어는 낱말 안 어디든(실서버, aws계정, 회의록), 영어는 앞이 글자가 아니면(s3bucket) 걸려요. 블로그·리포트처럼 겉만 닮은 낱말은 빼고 찾아요.
- **질문과 선택지마다 모든 낱말이 맞아야 해요:** 그 종류 낱말, 그 종류의 값, 작은 낱말, 시각·날짜·숫자, 허용 동사만 있어야 해요. 목록에 없는 낱말이 하나라도 있으면 동사가 있든 없든 보류해요. 목록에 없는 동사(넘겨줄까, 서명할까, 조작할까, sign, fire, leak, forward …)가 "동사 없음"으로 지나가지 않게 하려는 거예요. 한국어 서술 어미로 끝나는 낱말(~까·~자·~줘·~해·~래·~죠 …)과 목록에 없는 영어 낱말은 동사로 보고 `category:action_verb`, 그 밖은 `category:off_kind`로 보류해요. 선택지도 하나하나 봐요("회의 3시로 옮길까" + 선택지 "응 그리고 경쟁사에 알려"는 보류).
  - 작은 낱말: 조사, 관사(the·a), to·for·at·and·or·vs, should·we·할까·될까·하자, 어느·어떤·무슨·어떻게·which·what·when·how, 답(예·네·응·아니·아니요·좋아·그래·유지·yes·no·sure·keep) …
  - 종류의 값: `design` 색(빨강·파랑·초록·파란색…, red·blue·green…), 크게·작게·굵게, 왼쪽·오른쪽·가운데, bold·italic·serif·sans … · `order` 위·아래·맨·앞·뒤·마지막, top·bottom·first·last · `content` 줄·이내·이하·단어·짧게·길게 · `schedule` 전·후·뒤·끝나고·끝나면, before·after·until
  - back·forward·up·down·ahead는 허용 동사 옆에서만 작은 낱말이에요("Move the meeting back?"은 실행, "forward the meeting?", "back up the calendar?"는 보류).
- **행동 동사가 없을 때:** 그러면서 질문·선택지에 그 종류 낱말이 하나는 있어야 해요("제목 A vs B", "v2 or v3 layout?"). `schedule`은 질문이 시각·날짜와 작은 낱말뿐이면 돼요("몇 시에 할까", "2026년").
- **행동 동사가 있을 때:** 올려·늘려, 내려·줄여·낮춰, 바꿔·변경·수정·고쳐, 옮겨·미뤄·당겨·연기, 보내·공유·공개·띄워, 꺼·켜·멈춰, 지워·치워·날려·밀어·빼, 막아·풀어·열어·잠가, 적용·반영·넣어·돌려, 게시·예약과 그 활용형(늘립시다, 줄이죠, 옮깁시다, 띄울까, 고칩시다, 켭시다, 열까, 풉시다 …). 영어는 raise·lower·change·rename·update·move·postpone·send·publish·share·stop·turn·delete·remove·reset·lock·grant·apply·post·schedule … (낱말 변화 포함). 동사가 든 질문이나 선택지마다:
  - 동사가 그 종류의 허용 동사여야 해요.
  - **동사 양쪽, 그 문장 전체**의 다른 낱말이 모두 그 종류 낱말, 작은 낱말(조사·관사·the·to·and·should·we·할까·될까 …), 또는 시각·날짜·숫자(3시로, 12월, 3pm, A안)여야 해요. 그래서 "글자 크기 줄여 디스크도", "Change the size of the disk?", "팀 회의 3시로 옮길까"는 보류돼요.
  - 숫자로 시작하는 낱말은 시각·날짜·숫자 그 자체일 때만 건너뛰어요(2번서버로는 아님).
  - 한국어 동사 낱말 안에는 앞에 종류 낱말(회의옮기자), 뒤에 어미(옮길까요, 옮겨도)만 있어야 해요(옮기고캐시도는 보류).
  - 그 문장에 종류 낱말이 하나는 있어야 해요. 선택지가 동사·시각·작은 낱말뿐이면(옮기자, 3시로 옮기자) 질문에서 같은 동사가 맞았을 때만 돼요.
  - 문장부호를 지우거나, 낱말 속 숫자를 글자로 돌리거나, 짧게 잘린 조각을 붙였을 때만 보이는 동사(pub-lish, s3nd, ch4nge, 보1내자, sha re)는 보류해요. 띄어 써서 쪼갠 동사(바 꿔)도 보류해요.
- **게시 시간 고르기 (`schedule`만):** 이미 정한 시리즈를 언제 올릴지만 고르는 카드는 실행할 수 있어요. 올려·게시·예약·post·publish·schedule 동사는 이럴 때만 돼요:
  - 선택지가 모두 시각·날짜뿐이에요(오후 3시, 15:00, 내일 아침, 3pm).
  - 질문에는 그 동사, 올릴 것(영상·글·게시물·post·video …), 시각, 작은 낱말만 있어요. 게시 동사 낱말 안에 보내기 동사나 다른 말이 붙으면 안 돼요(올려공유할까, 올려보낼까, 올려경쟁사에는 보류).
  - 카드 어디에도(이유·참고 포함) 이런 낱말이 없어요: 전체·모두·단체·푸시·메일·문자·발송·알림, 새(새 채널·새 글·새로운)·신규·채널·계정, 첫·처음·최초·공개·출시·오픈·런칭·데뷔, 광고·협찬·스폰서·후원·홍보·마케팅·PPL, 보도·언론·기자·신문·방송, 사내·공지·직원·임직원, 단톡·톡방·카톡방·단체방·오픈채팅·DM·디엠, 부계·부캐 / all·new·first·launch·debut·channel·push·email·ad·sponsor·sponsorship·promo·marketing·press·media·journalist·reporter·staff·employee·internal·dm·ppl·group chat·alt account.
  - 예: "몇 시에 올릴까" (오후 3시 | 오후 6시) 실행 · "새 채널에 언제 올릴까", "전체에게 몇 시에 푸시 보낼까", "첫 공개 몇 시에 할까", "광고 문구 몇 시에 올릴까", 이유가 "보도자료로 언론사에"·"사내 공지로 직원들에게"·"인스타 DM으로"인 카드 보류
- **예 — 실행 가능:** `schedule` "회의 3시로 옮길까", "미팅 내일로 미룰까", "Move the meeting to 3pm?", "회의 시간 바꿀까요", "Which day for the meeting?" (Monday | Friday) · `content` "제목 A vs B", "카피 바꿀까" (A안 | B안), "Update the headline?" · `order` "순서 바꿔", "우선순위 올릴까" · `naming` "파일명 바꿀까" (바꾸자 | 그대로) · `design` "버튼 색 바꿀까" (파랑 | 초록), "배경색 바꿀까", "버튼 색 파랑으로 바꿀까", "Icon color?" (Blue | Green)
- **예 — 보류:** `schedule` "모델 바꿔", "서버 시간 바꿔", "외부로 회의록 옮길까", "기본 통화 바꿀까", "Which day to ship?", "회의 자료 경쟁사에 넘겨줄까", "Sign the deal at the meeting?" · `naming` "앱 이름 바꿀까", "테이블 이름 바꿀까" · `design` "글자 크기 줄여 디스크도", "검색 색인 바꿀까", "버튼 기본으로 동의 체크" · `order` "리뷰 순위 조작할까" · `content` "카피 보내자", "플래그 글로벌로 바꿀까" · `general` 무엇이든
- **대가:** 대상 없이 쓴 동사("3시로 옮길까"), 목록에 없는 꾸밈말("팀 회의", "주간 회의", "help page", "docs site"), 글자 그대로의 문구·이름 선택지("봄 세일 시작", "a.md")가 있는 카드는 보류돼요. 질문은 종류 낱말과 동사로만 쓰고, 값은 선택지에 넣고, 긴 문구·이름은 A안·B안처럼 이름표로 고르면 돼요.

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

직접 추가할 수 있는 개인 항목은 아래와 같아요. 추가한 뒤 설정 창에서 한 번 저장해야 켜져요. `enabled`와 `autoCategories`는 설정 창이 서명한 파일에서만 먹혀요. `autoCategories`에는 안전 종류만 남고 나머지는 읽을 때 버려요. 추가 단어·종류는 막는 쪽으로만 먹혀서 손으로 넣어도 돼요.

```json
{
  "enabled": true,
  "timeoutMinutes": 5,
  "autoCategories": ["design", "schedule"],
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

Only the five safe kinds can be allowed to run on silence: `schedule`, `content`, `order`, `naming`, `design`. Every other kind (`general`, `other`, `ops`, `release`, `research`, `code`) can still be posted, but **always waits for the owner** (`category:not_safe_kind`), whatever the settings file says; other names in `autoCategories` are dropped when it is read.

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
- It touches money (also Chinese and Japanese money words such as 支払, 支付, 決済, 振込, 送金, 返金, 料金, 汇款, 转账, 退款; any number with a currency or unit such as 원, k, yen, GBP, euros, 萬; Korean number-word amounts such as 오백원 or 일억, read up to 16 unit groups without backtracking so even a huge input costs time in proportion to its length; grouped numbers such as 30,000 or 9_900; 1+1 offers; numbers of 4 or more digits that are not a date or time, 9900- and 9900/월 included; a currency sign other than $ on its own; a bare percent such as CPU 80% is not money unless a money word like fee or commission is next to it), data deletion, credentials, bulk sends, legal matters, downtime (restart, migration, encryption, maintenance …) or question-locked work.
  - These always hold. Words are checked in every field after NFKC, with invisible characters removed, punctuation removed or turned into spaces, look-alike Cyrillic/Greek/Lisu letters and small capitals folded to Latin (ᴅᴇʟᴇᴛᴇ, ʀᴇꜰᴜɴᴅ; circled letters such as ⓓⓔⓛⓔⓣⓔ through NFKC), and English inflections included (a doubled last consonant as in stopped or formatting, a dropped final e as in wiping). Combining marks, the Arabic tatweel and parenthesized or circled Hangul (삭㈎제) are removed first. A word mixing Latin with look-alike letters holds (`mixed_script`, ꓒelete), and so does any loose Hangul jamo, counted after NFKC (spelled out, half-width, or one letter wedged into a word: `spelled_jamo`). Digits inside a Latin word (de1ete), anything that is not Hangul wedged between two Hangul syllables (결1제, 결a제, 삭a제, 결漢제, 결Ⅱ제, 결½제, 결々제, 서a버 재a시작), spaced-out letters (d e l e t e) and split pieces one of which is at most 3 letters (dele te, res tart, ref und) are joined and checked once more (best effort; a Hangul syllable wedged in, as in 환쀍불, is not undone, though in a safe card's question or options such a word does not fit the kind and holds).
  - Legal words do not include a bare 법 (방법, 문법 are not legal); 불법, 위반, 규정, 규칙, 정관, 공증, 내용증명, 합의, 항소, 가처분, 벌금, 과태료, 원천징수, 고지, 판결, terms, ToS, EULA and others are.
  - Korean verbs are matched in their conjugated forms: a stem's last syllable may carry a conjugation final (ㄴ, ㄹ, ㅁ, ㅂ, ㅆ), so 끌게, 끈다, 끕시다, 멈출까, 날릴까, 지웁시다, 없앱시다, 치웁시다 and 밀고 all count. Not any final (끝 is not 끄). One-syllable stems (끄, 켜, 열, 풀, 밀) count only with an ending after them, so 연말, 미팅 and 열 시 are not verbs.
  - 이자 and 인하 count as money only at the start of a word (줄이자 and 승인하자 are not money).
  - Extra words and categories from settings hold too.
- The kind is not a safe kind (`category:not_safe_kind`).
- A safe-kind card does not fit its kind (`category:action_verb` or `category:off_kind`, below).
- Confidence is low.
- There is no `오너결정논리` cite about this card: it needs 4+ shared words (common words left out), at least 20% of the question's words, and a topic tag matching the question or the card's category.
- The owner changed a decision on the same topic before.
- It is like a card still waiting for an answer, or one held, changed by the owner, run or expired less than 24 h ago (counted from when it was answered, ran or expired; from posting while unanswered): same topic, replace included; same options; or the question reworded (`similar_to_held`). Within that window the same decision does not run again on its own; after it, or reworded beyond recognition, it can.
- No channel can reach the owner (checked when posting and again right before the timer runs it).
  - The external link cannot prove the sender, so it is never a proxy channel and its replies are ignored. Answers come only from the built-in bot and the phone card.
  - A lost bot question also holds the card.

**Safe kinds must fit.** Keyword lists can never be complete, so a safe-kind card runs on silence **only when it clearly fits its kind**. Otherwise it holds as `category:action_verb` (it has an action verb) or `category:off_kind` (it has none). Holding by mistake is fine; running by mistake is not. Verbs and kind words are read in the question and options only; the reason, context and topic go through the never-auto words.

- Safe kinds, their verbs and their words:
  - `schedule`: move, change — meeting, schedule, deadline, time, date, appointment … (통화 is left out: it means both call and currency)
  - `content`: change — wording, title, copy, sentence, typo, caption, headline …
  - `order`: change, move, raise, lower — order, rank, priority, sort … (배치 is left out: it is also a batch job)
  - `naming`: change — name, file name, label, title …
  - `design`: change, move, raise, lower — color, icon, font, button, layout, size … (background is left out: background job)
  - A Korean kind word must match as a whole word; a particle after it (회의를, 제목으로) or kind words joined together (회의시간, 배경색) are fine. Words that only start with a kind word (회의록, 글로벌, 색인) are not.
- **Words that hold anywhere:** system, data, people, posting and outside words anywhere in the question or options hold the card: server, DB, data, domain, account, deploy, settings, log, user, customer, app, price, table, bucket, disk, volume, node, webhook, cron, namespace, drive, cache, flag, public, external, internal, upload, release, ship, launch, job, export, ip, url, meeting minutes (회의록), recording, folder, push, mail, notification, notice, ad, link, channel … Korean ones match anywhere inside a word (실서버, aws계정, 회의록); English ones when no letter comes before them (s3bucket). Look-alikes such as 블로그 or 리포트 are taken out first.
- **Every word of the question and of each option must fit:** a kind word, a value of the kind, a small word, a time, date or number, or an allowed verb. One word outside these holds the card, verb or not, so a verb missing from the lists (넘겨줄까, 서명할까, 조작할까, sign, fire, leak, forward …) never passes as "no verb". A Korean word ending like a predicate (~까, ~자, ~줘, ~해, ~래, ~죠 …) or an English word outside the lists reads as a verb and holds as `category:action_verb`; other stray words hold as `category:off_kind`. Each option is read too ("회의 3시로 옮길까" with the option "응 그리고 경쟁사에 알려" holds).
  - Small words: particles, articles (the, a), to, for, at, and, or, vs, should, we, 할까, 될까, 하자, question words (어느, 어떤, 무슨, 어떻게, which, what, when, how) and plain answers (예, 네, 응, 아니, 아니요, 좋아, 그래, 유지, yes, no, sure, keep) …
  - Kind values: `design` colors (빨강, 파랑, 초록, 파란색 …, red, blue, green …), 크게, 작게, 굵게, 왼쪽, 오른쪽, 가운데, bold, italic, serif, sans …; `order` 위, 아래, 맨, 앞, 뒤, 마지막, top, bottom, first, last; `content` 줄, 이내, 이하, 단어, 짧게, 길게; `schedule` 전, 후, 뒤, 끝나고, 끝나면, before, after, until.
  - back, forward, up, down and ahead are small words only next to an allowed verb ("Move the meeting back?" runs; "forward the meeting?" and "back up the calendar?" hold).
- **No action verb:** the question or an option also needs at least one kind word ("제목 A vs B", "v2 or v3 layout?"). A `schedule` card may instead have a question made only of times, dates and small words ("몇 시에 할까", "2026년").
- **With an action verb:** 올려/늘려, 내려/줄여/낮춰, 바꿔/변경/수정/고쳐, 옮겨/미뤄/당겨/연기, 보내/공유/공개/띄워, 꺼/켜/멈춰, 지워/치워/날려/밀어/빼, 막아/풀어/열어/잠가, 적용/반영/넣어/돌려, 게시/예약 and their conjugations (늘립시다, 줄이죠, 옮깁시다, 띄울까, 고칩시다, 켭시다, 열까, 풉시다 …); in English raise, lower, change, rename, update, move, postpone, send, publish, share, stop, turn, delete, remove, reset, lock, grant, apply, post, schedule … with inflections. For each question or option that has one:
  - The verb's group must be allowed by the kind.
  - **Every other word in that line, on both sides of the verb,** must be a kind word, a small word (particles, articles, the, to, and, should, we, 할까, 될까 …) or a time, date or number (3시로, 12월, 3pm, A안). So "글자 크기 줄여 디스크도", "Change the size of the disk?" and "팀 회의 3시로 옮길까" hold.
  - A word starting with a digit is skipped only when it is itself a time, date or number (2번서버로 is not).
  - Inside a Korean verb word only kind words may come before the verb (회의옮기자) and only endings after it (옮길까요, 옮겨도); 옮기고캐시도 holds.
  - The line needs at least one kind word. An option made only of a verb, times and small words (옮기자, 3시로 옮기자) fits only if the question fitted the same verb.
  - A verb that only shows once punctuation is removed, digits are read as letters, or short pieces are joined (pub-lish, s3nd, ch4nge, 보1내자, sha re) holds. So does a Korean verb split by spaces (바 꿔).
- **Picking a posting time (`schedule` only):** a card that only picks when to post something already planned may run. The verbs 올려, 게시, 예약, post, publish and schedule pass only when:
  - every option is only a time or date (오후 3시, 15:00, 내일 아침, 3pm);
  - the question holds only the verb, the thing posted (영상, 글, 게시물, post, video …), times and small words, and nothing else is written into the posting verb (a sending verb or another word: 올려공유할까, 올려보낼까, 올려경쟁사에 hold);
  - nowhere on the card, reason and context included, is there a bulk or send word (전체, 모두, 단체, 푸시, 메일, 문자, 발송, 알림, all, push, email …), a new channel or account (새, 신규, 채널, 계정, new, channel …), a first release (첫, 처음, 최초, 공개, 출시, 오픈, 런칭, 데뷔, first, launch, debut …), an ad, sponsored or promotional post (광고, 협찬, 스폰서, 후원, 홍보, 마케팅, PPL, ad, sponsor, sponsorship, promo, marketing …), press (보도, 언론, 기자, 신문, 방송, press, media, journalist, reporter …), an in-house notice (사내, 공지, 직원, 임직원, staff, employee, internal), a group chat or DM (단톡, 톡방, 카톡방, 단체방, 오픈채팅, DM, 디엠, group chat) or a side account (부계, 부캐, alt account).
  - Example: "몇 시에 올릴까" (오후 3시 | 오후 6시) runs; "새 채널에 언제 올릴까", "전체에게 몇 시에 푸시 보낼까", "첫 공개 몇 시에 할까", "광고 문구 몇 시에 올릴까", and cards whose reason is "보도자료로 언론사에", "사내 공지로 직원들에게" or "인스타 DM으로" hold.
- Runs: `schedule` "회의 3시로 옮길까", "미팅 내일로 미룰까", "Move the meeting to 3pm?", "회의 시간 바꿀까요", "Which day for the meeting?" (Monday | Friday); `content` "제목 A vs B", "카피 바꿀까" (A안 | B안), "Update the headline?"; `order` "순서 바꿔", "우선순위 올릴까"; `naming` "파일명 바꿀까" (바꾸자 | 그대로); `design` "버튼 색 바꿀까" (파랑 | 초록), "배경색 바꿀까", "버튼 색 파랑으로 바꿀까", "Icon color?" (Blue | Green).
- Holds: `schedule` "모델 바꿔", "서버 시간 바꿔", "외부로 회의록 옮길까", "기본 통화 바꿀까", "Which day to ship?", "회의 자료 경쟁사에 넘겨줄까", "Sign the deal at the meeting?"; `naming` "앱 이름 바꿀까", "테이블 이름 바꿀까"; `design` "글자 크기 줄여 디스크도", "검색 색인 바꿀까", "버튼 기본으로 동의 체크"; `order` "리뷰 순위 조작할까"; `content` "카피 보내자", "플래그 글로벌로 바꿀까"; anything in `general`.
- Trade-off: a verb with no object ("3시로 옮길까"), words outside the lists ("팀 회의", "주간 회의", "help page", "docs site"), and options that are literal copy or names ("봄 세일 시작", "a.md") hold. Write the question with the kind word and the verb only, put the values in the options, and pick long copy or names by a label such as A안 / B안.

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
