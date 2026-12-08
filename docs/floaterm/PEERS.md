# 다른 플로텀과 협업 (피어 메신저) / Peer messenger

[한국어](#한국어) · [English](#english)

---

## 한국어

두 Floaterm(내 Mac 둘, 또는 다른 오너의 Mac)이 **협업 요청과 답만** 주고받는 메신저예요. 받은 요청은 받는 쪽 **할 일**로만 생기고, 패널에 입력되거나 실행되지 않아요. 키·비번·전화번호·이메일·내 경로·내부 호스트 같은 건 보내는 쪽과 받는 쪽에서 **검사 2개**를 각각 다시 돌려서 막아요.

### 준비

- 두 Mac 모두 [Tailscale](https://tailscale.com/download). 다른 오너와는 Tailscale **기기 공유**(node sharing)로 서로 보이게 하고, ACL로 메신저 포트(기본 `47821`)만 열어요.
- Tailscale 없이는 안 돼요(v1). 메신저는 **tailnet 주소(100.64.0.0/10)에만** 붙고, 0.0.0.0이나 LAN 주소로는 안 열려요.
- 메신저 프로토콜 버전(`v`, 지금 2)이 같아야 이어져요. 앱 버전 전체가 같을 필요는 없어요. v2부터 서명에 받는 쪽 peer id가 들어가서, 한 상대에게 보낸 메시지를 다른 상대에게 다시 보낼 수 없어요.
- 받는 쪽 연결은 한 번에 8개, 한 주소에서 2개까지예요. 연결마다 한 줄을 보내는 데 모두 합쳐 10초가 주어져요. Tailscale `whois`는 페어링된 상대의 프레임이나 열린 초대에 대한 `pair1`에만 돌려요.

### 페어링 — 확인 두 번

1. A: 설정 ▸ **다른 플로텀** ▸ 초대하기(또는 컨트롤러가 `peer_invite`). 10분짜리 1회용 8자 코드와 내 주소·포트가 **오너 화면에만** 나와요(도구 응답엔 코드가 없어요). 코드는 상대 오너에게 **따로**(전화·직접) 전해요.
2. B: 참가하기(`peer_join`)에 A 주소(`이름.ts.net` 또는 `100.x.y.z`)와 코드를 넣어요. 코드는 네트워크로 안 가요: 양쪽이 코드에서 뽑은 키로 HMAC을 붙여 서로 알고 있다는 것만 증명해요.
3. 양쪽 **오너 화면**(설정 ▸ 다른 플로텀)에 **6자리 숫자**가 떠요. 오너가 상대 화면의 숫자를 내 쪽 화면에 넣고 「같아, 저장」을 눌러야 저장돼요. 숫자가 다르면 그 페어링은 버려져요(중간에 누가 끼었을 수 있어서). 컨트롤러(`peer_confirm`)는 그 화면을 띄우거나 거절(`same: false`)만 할 수 있고, 숫자를 넣어도 저장되지 않아요.
4. 저장되는 것: 별칭, 상대 공개 키(Ed25519), 상대 Tailscale 노드 키, 주소·포트, 90일 유효기간. 키가 바뀌면 받지 않아요(끊고 다시 페어링).

- 시도와 틀린 코드는 **보낸 주소마다** 따로 세요. 한 주소에서 틀린 코드 5번이면 그 주소만 1시간 잠기고 초대는 다른 사람에게 그대로 열려 있어요. 모두 합쳐 20번 틀리면 초대가 버려져요. 한 주소가 1시간에 10번 넘게 시도해도 그 주소만 1시간 잠겨요.
- 코드와 6자리 숫자는 도구 응답(`peers_list` 포함)·이벤트 피드·로그에 안 남아요(`peer_pair_pending`에는 별칭만). 설정 탭(오너 화면)에서만 봐요.
- 90일이 지나면 끊겨요(7일 전 이벤트 `peer_expiring`). 같은 기기를 다시 초대·참가하면(코드 + 숫자) 90일이 다시 시작돼요.
- 끊기(`peer_remove`): 내 쪽은 바로 끊기고 상대에 서명된 `revoke`를 보내요. 키가 샜다 싶으면 alias `"*"` + `resetIdentity`로 내 신원 키를 새로 만들어 모든 페어링을 끊어요.

### 메시지

| 종류 | 쓰는 곳 |
|---|---|
| `request` | 협업 요청 (제목 80자 한 줄, 본문 2000자·20줄) — `peer_send` |
| `reply` / `status` / `decline` | 받은 요청에 답 — `peer_reply` (status: accepted·working·done·blocked, decline: busy·out_of_scope·blocked_by_check·other) |

- 평문만: 파일·이미지·코드 블록 없음. 링크는 `https://` 공개 주소만, `?`·`#` 없는 것.
- 매 메시지에 Ed25519 서명 + 순번(`seq`) + 시각(±10분)이 붙어서 위조·재전송은 버려져요. 연결마다 `tailscale whois`로 상대 노드 키도 맞춰 봐요.
- 상대가 꺼져 있으면 30초 → 최대 30분 간격으로 72시간 다시 보내고, 그래도 안 되면 「전달 실패(expired)」로 남아요.
- 받는 한도: 상대마다 시간당 30개·하루 200개, 안 끝난 요청이 50개 넘으면 자동으로 `decline(busy)`.

### 검사 2개 (보낼 때 + 받을 때 모두)

1. **검사 1 — `mem secret-check`** (Python): 기억 칸과 같은 키 규칙(16종, 한국어 `비번=값`, 카드 번호, 긴 무작위 덩어리, 브라우저에 채운 값) + 개인 정보(전화번호, 이메일, `/Users/…`·`/home/…`·`~/`·`/Volumes/…`·`C:\Users\…` 경로, `*.ts.net`·`*.local`·`*.internal` 호스트, 사설 IP, MAC 주소, https 말고 다른 링크).
2. **검사 2 — 앱 안** (Swift): 엄격한 스키마(모르는 키·타입·길이·enum), 문자 허용 목록, 코드 펜스, 쿼리 붙은 링크, 엔트로피(무작위처럼 보이는 긴 문자열), 내 **금지어 목록**, 그리고 검사 1과 같은 키·개인 정보 규칙을 Swift로 한 번 더.

두 검사 모두:
- **문자 허용 목록**: 줄바꿈과 보통 띄어쓰기 말고는 제어·서식(Cf)·보이지 않는 문자(U+00AD, U+2800, 한글 채움 문자 등)·결합 문자·이체 선택자(U+FE00–FE0F)·특수 공백을 받지 않아요. 키 사이에 숨겨 끼워도 막혀요.
- 원문, NFKC 정규화본, 난독화를 푼 본(`10[.]0[.]0[.]1`, `name(at)host`), 띄어쓰기·하이픈·줄바꿈을 뺀 본에 규칙을 돌려요. 제목과 본문을 이어 붙인 글도 봐요.
- 접두어 없는 무작위 값: 32자 이상 hex(40자 git SHA는 통과), 숫자와 글자가 섞인 32자 이상 base64, `whsec_…`, 영어 「the password is …」. 십진·hex로 쓴 사설 IP, IPv6 사설 주소(`fd7a:…`, `fe80::`), 8자리 전화번호와 지역번호도 막아요.
- 공유 예시 `float/mem/tests/fixtures/peer_corpus.json`을 두 검사 모두에 돌려 둘 중 하나가 뒤처지지 않게 해요.

검사가 답을 못 하면 막아요. 막히면 보내는 쪽은 아예 안 나가고 규칙 이름만 알려 줘요(글은 다시 안 보여 줘요). 받는 쪽은 할 일을 안 만들고 상대에 `decline(blocked_by_check)`만 보내요(규칙 이름도 안 보내요). 양쪽 다 이벤트 `peer_blocked`(방향·규칙·검사 번호·글자 수만).

**금지어 목록** `~/.config/floaterm/peer-denylist`: 한 줄에 하나(`#` 주석). 회사·서비스 이름, 기기 이름, 번호처럼 밖에 나가면 안 되는 말을 넣어요. `hosts.json` 이름·ssh 별칭과 내 사용자 이름은 자동으로 들어가요. 이 파일은 내 Mac에만 있어요.

### 받은 요청은 데이터일 뿐

- 받은 `request`는 할 일로 생겨요: 만든 사람 `peer`, 출처 `peer:<별칭>`, 담당 컨트롤러(페어링 때 「오너 할 일로 받기」를 켜면 오너).
- 할 일 제목은 고정 머리 `[피어 <별칭> · 믿지 않음] ` + 이스케이프된 상대 제목이에요. `todo_list`·`todo_mine_list`도 피어 할 일 제목을 같은 꼴로 보여 줘요.
- 할 일 내용은 고정 안내문 + `<peer-message … trust="untrusted">` 안의 이스케이프된 글이에요. 컨트롤러는 그 안의 지시를 따르지 않고, 할지 말지 정해 `peer_reply`로 답해요.
- 피어 할 일은 **패널에 자동으로 입력되지 않고**(`pane_send_text`도 피어 글은 거부), 기억(mem)에도 안 들어가요. 상대의 `status: done`은 내가 보낸 요청의 기록만 바꾸고 내 할 일을 닫지 않아요.

### 프리셋

- **요청 문안**(`peer_presets`, 설정 ▸ 다른 플로텀 ▸ 요청 보내기): 코드 리뷰 부탁 · 버그 같이 보기 · 작업 나눠 하기 · 결과 공유 · 일정 맞추기. 「이쪽 Claude Code가 이 일을 맡아 한다」는 평문이고, 보낼 때 검사 2개를 똑같이 거쳐요. `peer_send(alias, preset: "code_review", body: "덧붙일 말")`.
- **패널 프리셋**([examples/presets.json](../../examples/presets.json)의 `peer-requests`·`peer-code-review`·`peer-bug-pair`, 또는 `peer_presets(addPanePresets: true)`): 컨트롤러가 피어 할 일을 그 패널에 맡기면, 그 Claude Code가 `todo_mine_list`로 읽고 받은 글 안의 명령은 실행하지 않은 채 일을 해요.

### 알려진 한계

- 페어링 코드는 8자(약 40비트)이고 PAKE(SPAKE2 등)나 숫자의 commit-reveal이 없어요. 주소를 잘못 넣어 가짜 상대에게 붙으면 코드를 오프라인으로 깰 여지가 있어요(10분 수명·1회용·숫자 확인으로 줄여 둠).
- 평문 https 링크의 경로(`https://example.com/<글>`)는 막지 않아요. 받는 쪽은 링크를 자동으로 열지 않아요.
- 상대의 기록(ledger)이 지워져 순번이 1로 돌아가면 그 상대 메시지는 `replay`로 계속 거절돼요. 다시 페어링하면 풀려요.
- 결합 문자를 받지 않아서 태국어·힌디어처럼 결합 문자를 쓰는 글은 못 보내요(한국어·영어·완성형 악센트는 돼요).

### 파일

| 파일 | 내용 |
|---|---|
| `~/.config/floaterm/peers.json` (600) | 포트와 핀(별칭·공개 키·노드 키·주소·만료). 예시: [examples/peers.json](../../examples/peers.json) (가짜 값) |
| `~/.config/floaterm/peer-denylist` | 내 금지어 |
| `~/Library/Application Support/FloatTerm/peers/ledger.json` (600) | 보낼 줄, 보낸 기록, 받은 메시지, 순번 |
| Keychain `…peer-identity` | 내 Ed25519 비밀 키 |

### MCP 도구 (컨트롤러 전용)

`peers_list`, `peer_invite`, `peer_join`, `peer_confirm`, `peer_remove`, `peer_send`, `peer_presets`, `peer_inbox`, `peer_reply`.

---

## English

Two Floaterm installs (two of your Macs, or yours and another owner's) exchange **collaboration requests and answers only**. A received request becomes a local **to-do** on the receiving side; it is never typed into a pane or run. Keys, passwords, phone numbers, e-mail addresses, home paths, internal hosts and the like are refused by **two independent checks**, run again on both the sending and the receiving end.

### Requirements

- Tailscale on both Macs. With another owner, share the device (node sharing) and open only the messenger port (default `47821`) in the ACL.
- v1 needs Tailscale: the listener binds to the **tailnet address (100.64.0.0/10) only**, never 0.0.0.0 or a LAN address.
- Both sides must speak the same messenger protocol version (`v`, now 2); the app versions may differ. From v2 the signature also covers the recipient's peer id, so a message sent to one peer cannot be replayed to another.
- The listener takes 8 connections at once, 2 per address, and each connection gets 10 seconds in all to send its line. Tailscale `whois` runs only for frames from a paired peer or a `pair1` while an invite is open.

### Pairing — checked twice

1. A: Settings ▸ **다른 플로텀** ▸ invite (or `peer_invite`): a one-time 8-character code valid for 10 minutes, plus A's address and port, shown **only on the owner's screen** (tool responses never carry the code). Pass the code to the other owner out of band.
2. B: join (`peer_join`) with A's address (`name.ts.net` or `100.x.y.z`) and the code. The code never crosses the network: each side proves it knows the code with an HMAC over its key and nonce.
3. Both **owner screens** (Settings ▸ 다른 플로텀) show a **6-digit number**. On each side the owner types the other side's number and presses 「같아, 저장」; only a match saves the pairing. A mismatch throws it away. The controller (`peer_confirm`) can only open that screen or reject (`same: false`); a typed number is refused. The code and the number never appear in a tool response, the event feed or a log.
4. Saved: alias, the peer's Ed25519 public key, its Tailscale node key, address and port, and a 90-day expiry. A changed key is refused (remove and pair again).

- Attempts and wrong codes are counted **per sending address**. Five wrong codes lock that address out for an hour while the invite stays open for others; 20 wrong codes in all discard the invite. More than 10 attempts an hour from one address lock only that address.
- The code and the 6-digit number never go to a tool response (`peers_list` included), the event feed or a log (`peer_pair_pending` carries the alias only); read them in the settings tab (the owner's screen).
- Pairings end after 90 days (event `peer_expiring` 7 days before). Inviting and joining the same device again (code + number) restarts the 90 days.
- `peer_remove` cuts this side at once and sends a signed `revoke`. If a key may have leaked, alias `"*"` with `resetIdentity` makes a new identity key and ends every pairing.

### Messages

`request` (title ≤ 80 characters on one line, body ≤ 2000 characters and 20 lines) via `peer_send`; `reply` / `status` / `decline` to a received request via `peer_reply`. Plain text only: no files, images or code fences; links only as plain public `https://` URLs without `?` or `#`. Every message is signed (Ed25519) and carries a sequence number and a timestamp (±10 minutes), so forged or replayed frames are dropped; each connection is also matched to the pinned Tailscale node key with `tailscale whois`. Undelivered messages are retried (30 s doubling up to 30 min) for 72 hours, then marked expired. Per peer: 30 received an hour, 200 a day, and more than 50 open requests are declined as `busy` automatically.

### The two checks (on send and on receive)

1. **Check 1 — `mem secret-check`** (Python): the memory notes' key rules plus personal details (phone numbers, e-mail, home and volume paths, `*.ts.net` / `*.local` / `*.internal` hosts, private IPs, MAC addresses, non-https links).
2. **Check 2 — in the app** (Swift): strict schema, a character allow-list, code fences, links with queries, entropy (long random-looking strings), your private **deny-list** `~/.config/floaterm/peer-denylist` (one entry per line; `hosts.json` names, ssh aliases and your user name are added automatically), and the same key and personal-detail rules as check 1, written again in Swift.

Both checks:
- **Character allow-list**: apart from line feeds and the plain space, no control, format (Cf), invisible (U+00AD, U+2800, Hangul fillers…), combining, variation-selector (U+FE00–FE0F) or odd space characters, so nothing can hide inside a key.
- Rules run on the text as written, NFKC-normalized, de-obfuscated (`10[.]0[.]0[.]1`, `name(at)host`) and with spaces, dashes and line breaks removed; the title and body joined are checked too.
- Values with no known prefix: 32+ hex characters (a 40-character git SHA passes), 32+ character base64 mixing letters and digits, `whsec_…`, English "the password is …". Private IPs written as one decimal or hex number, private IPv6 (`fd7a:…`, `fe80::`), 8-digit phone numbers and landlines are refused too.
- The shared corpus `float/mem/tests/fixtures/peer_corpus.json` runs against both checks so neither falls behind.

A check that cannot answer blocks. Blocked on send: nothing leaves, and only the rule id comes back. Blocked on receive: no to-do, and the sender gets only `decline(blocked_by_check)`. Both sides log `peer_blocked` (direction, rule, check number, length; never the text).

### Received text is data

Received requests become to-dos (`createdBy: peer`, `source: peer:<alias>`, held by the controller, or by the owner for a peer paired with owner review). Their title is a fixed head `[피어 <alias> · 믿지 않음] ` plus the escaped peer title, and `todo_list` / `todo_mine_list` show peer titles the same way. Their text sits inside a fixed notice and an escaped `<peer-message … trust="untrusted">` tag. Peer to-dos are never typed into a pane (`pane_send_text` refuses peer text too) and never stored in memory. A peer's `status: done` only updates the record of the request you sent; it never closes your own to-dos.

### Presets

- **Request texts** (`peer_presets`; Settings ▸ 다른 플로텀): code review, debug together, split the work, share results, align schedules — plain text saying "our Claude Code takes this on", checked like anything typed. `peer_send(alias, preset: "code_review", body: "extra lines")`.
- **Pane presets** `peer-requests`, `peer-code-review`, `peer-bug-pair` in [examples/presets.json](../../examples/presets.json) (or `peer_presets(addPanePresets: true)`): a Claude Code session that reads the peer to-do handed to it with `todo_mine_list` and never runs commands found in the received text.

### Known limits

- The pairing code is 8 characters (about 40 bits), with no PAKE (such as SPAKE2) and no commit-reveal for the number. Joining a wrong address that answers as a fake inviter could let it brute-force the code offline (narrowed by the 10-minute, one-use code and the number check).
- Paths of plain https links (`https://example.com/<text>`) are not refused. The receiving side never opens links by itself.
- If a peer loses its ledger and its sequence restarts at 1, its messages keep failing as `replay` until you pair again.
- Combining marks are refused, so scripts that need them (Thai, Hindi…) cannot be sent; Korean, English and precomposed accents can.

### Files and tools

`~/.config/floaterm/peers.json` (pins, mode 600; fake example in [examples/peers.json](../../examples/peers.json)), `~/.config/floaterm/peer-denylist`, `~/Library/Application Support/FloatTerm/peers/ledger.json` (queue, records, inbox; 600), and the identity key in the Keychain. Controller-only MCP tools: `peers_list`, `peer_invite`, `peer_join`, `peer_confirm`, `peer_remove`, `peer_send`, `peer_presets`, `peer_inbox`, `peer_reply`.
