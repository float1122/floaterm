# 비서 모드 / Assistant mode

[한국어](#한국어) · [English](#english)

---

## 한국어

### 뭘 하나요

비서 칸은 사용자의 심부름을 맡는 Claude 칸이에요. 로그인, 가입, 물건 사기, 메일·DM 보내기, SNS 게시·관리, 메일 정리, 전화까지 칸에 붙은 브라우저와 Floaterm 도구로 해요.
돈이 나가거나 밖으로 나가는 일(결제, 보내기, 게시, 가입, 전화, 삭제)은 **하기 직전에 사용자에게 물어봐요.** 이건 지침만이 아니라 코드로도 막혀 있어요.

### 켜는 법

- 메뉴 **프리셋 ▸ 비서 칸 열기 / Open assistant pane**, 또는 시작 안내 창의 같은 버튼.
- 새 탭에서 `claude` 가 홈 폴더로 실행되고, 칸의 role 이 `assistant` 로 붙어요(이미 있으면 `assistant-2`, `assistant-3` …).
- 컨트롤러 칸은 `pane_open` 으로 칸을 열고 `pane_set_role` 로 `assistant-…` role 을 붙여 일을 나눠 맡길 수 있어요.

### 기능과 쓰는 부품

| 기능 | 쓰는 부품 |
|---|---|
| 로그인·가입 | 칸 브라우저(open·snapshot·click·type) + `browser_fill_secret`(비밀값은 Claude에게 안 보여요) + 2단계 인증·보안문자는 `browser_ask_owner` |
| 물건 사기 | 칸 브라우저 + 클릭 가드 + `assistant_confirm(purchase)` |
| SNS 관리 | 칸 브라우저(로그인 유지) + 예약 게시는 `schedule_add` + `assistant_confirm(post)` |
| 메일 정리·보내기 | 웹메일을 칸 브라우저로 열거나 사용자가 붙인 메일 MCP + `assistant_confirm(send)` (정리는 읽기·분류·보관만, 지우기는 `delete`) |
| 전화 | 내장 전화 기능은 없어요. 아래 「전화 연결」 |
| 할 일·기억 | `todo_mine_*`, `note_set`, `schedule_*` |
| 사용자에게 묻기 | 앱 안 확인 창. 설정 ▸ 오너 봇을 연결했으면 텔레그램으로도 와요(먼저 온 답이 이겨요). 외부 연결로 온 「예」는 다른 프로그램도 쓸 수 있어서 결제·삭제·전화는 앱에서 한 번 더 확인해요 |

### 설정 파일 `~/.config/floaterm/assistant`

한 줄에 `기능 = ask|auto|off`, `#` 뒤는 주석. 본인 소유이고 남이 쓸 수 없는 일반 파일이어야 해요(아니면 기본값).

| 기능 | 기본 | 뜻 |
|---|---|---|
| `login` 로그인 | auto | 저장된 비밀값으로 로그인. 2단계 인증은 사용자에게 물어봐요 |
| `signup` 가입 | ask | 새 계정 만들기 직전에 물어봐요 |
| `purchase` 구매·결제 | ask | 돈 나가는 버튼 직전에 **매번** 물어봐요 |
| `send` 메일·DM 보내기 | ask | 보내기 직전에 문안을 보여 주고 물어봐요 |
| `post` SNS 게시·댓글 | ask | 올리기 직전에 물어봐요 |
| `organize` 메일·알림 정리 | auto | 읽기·분류·보관만 |
| `call` 전화 | ask | 걸기 직전에 물어봐요 |
| `delete` 삭제 | ask | 지우기·탈퇴 직전에 물어봐요 |

- `ask`: `assistant_confirm` 으로 묻고, 허락받아야 진행
- `auto`: 묻지 않고 진행
- `off`: 하지 않고 사용자에게 넘김

```sh
mkdir -p ~/.config/floaterm
cat > ~/.config/floaterm/assistant <<'EOF'
# kind = ask | auto | off
purchase = ask
send = ask
organize = auto
EOF
chmod 600 ~/.config/floaterm/assistant
```

설정은 Claude가 시작할 때(MCP 지침)와 클릭할 때마다(가드) 읽어요.

### 클릭 가드

- role 이 `assistant`(또는 `assistant-…`)인 칸에서만 동작해요. 다른 칸은 그대로예요.
- `browser_click`, `browser_click_at`, `browser_drag`(시작·끝 두 곳), `browser_select`(고른 항목), `browser_dialog`(확인으로 답할 때 대화상자 글), `browser_type`(submit=true 이거나 글에 줄바꿈·Enter 가 있을 때 폼의 제출 버튼까지)의 대상 글자(본문·aria-label·value·title·placeholder·`tel:` 링크)를 봐요.
- **`browser_eval` 은 비서 칸에서 승인과 상관없이 항상 거부해요.** click·type·select 로 하세요. `assistant_confirm` 승인은 위 가드 동작에만 써져요.
- 대상을 못 찾거나 글자를 못 읽으면 통과시키지 않고 거부해요. `browser_click_at`·`browser_drag` 좌표가 iframe(다른 프레임) 위면 거부해요. 그 프레임 안 요소는 `browser_snapshot` 의 frame·ref 로 누르세요.
- 결제·구매·주문·구독·Pay·Buy·Checkout·Place order·Subscribe, 보내기·전송·Send, 게시·올리기·Post·Publish·Tweet, 가입·회원가입·Sign up·Create account, 전화·Call, 삭제·Delete 같은 말이면, 그 기능이 `ask` 일 때 승인 없이는 클릭을 거부하고 「assistant_confirm 먼저」라고 돌려줘요. `off` 면 승인이 있어도 거부해요.
- 대소문자·띄어쓰기는 상관없어요. 영어는 낱말 단위로 맞춰요(`Display` 는 `pay` 로 안 쳐요).
- `assistant_confirm(kind, summary)` 에 허락하면 그 칸·그 기능에 **5분짜리 1회용** 승인이 생기고, 다음 가드 클릭 한 번에 써져요. 앱 확인 창은 「거절 / Deny」가 기본(Return) 버튼이고 「허락 / Allow」는 키가 없으며, 창이 뜨고 1초 뒤부터 눌려요.

### 전화 연결

Floaterm 에는 전화 기능이 없어요. 대신:

- **연결 지점** `~/.config/floaterm/assistant-call`: 본인 소유, 남이 못 쓰는 실행 파일을 두면 비서는 `assistant_confirm(call)` 뒤에 `assistant-call <번호> <말할 내용>` 으로 불러요.
- 없으면 페이지의 `tel:` 링크를 눌러 macOS(FaceTime·iPhone 연동)로 넘기거나 번호를 사용자에게 알려 줘요.

예시(전화 API 계정은 직접 준비, 키는 파일에 적지 말고 키체인 등에서 읽기):

```sh
#!/bin/sh
# ~/.config/floaterm/assistant-call <number> <message>
# Example: hand the number to FaceTime / iPhone. Replace with your own calling service.
number="$1"
shift
printf 'calling %s: %s\n' "$number" "$*"
open "tel:$number"
```

```sh
chmod 700 ~/.config/floaterm/assistant-call
```

### 주의

- **카드 번호는 저장하지도 입력하지도 않아요.** 사이트에 저장된 결제수단만 쓰고, 없으면 사용자에게 넘겨요.
- 비밀번호는 `browser_fill_secret` 으로만(0600 파일 또는 키체인). 채팅에 비밀값을 붙이지 마세요.
- 가드는 버튼 글자를 보는 안전망이에요. 큰 돈이 걸린 일은 `purchase = ask` 그대로 두세요.
- 글자·aria-label 이 없는 아이콘 버튼은 무슨 동작인지 알 수 없어서 그냥 통과할 수 있어요.
- 다른 사이트 프레임 안 버튼을 frame 인자로 누르면 그 프레임의 글자로 판정해요. 좌표 클릭은 iframe 이면 막지만, 글자를 읽은 뒤 실제로 누르기 전 사이에 페이지가 바뀌면(아주 짧은 틈) 다른 것이 눌릴 수 있어요.
- `browser_navigate` 로 결제·삭제 주소를 바로 여는 것, `browser_upload_file` 은 가드가 보지 않아요.
- 승인은 앱이 켜져 있는 동안만 기억해요.

---

## English

### What it does

An assistant pane is a Claude pane that runs the user's errands: log in, sign up, buy things, send mail and DMs, post and manage social media, tidy mail, place calls, using the pane's browser and Floaterm tools.
Anything that spends money or goes out (purchase, send, post, sign-up, call, delete) is **asked right before it happens**, enforced in code, not only by instructions.

### Turning it on

- Menu **Presets ▸ 비서 칸 열기 / Open assistant pane**, or the same button in the welcome window.
- A new tab runs `claude` in your home folder with the pane role `assistant` (`assistant-2`, `assistant-3`, … when taken).
- The controller can open more with `pane_open` and give each an `assistant-…` role with `pane_set_role`.

### Features and parts used

| Feature | Parts |
|---|---|
| Log in / sign up | pane browser (open, snapshot, click, type) + `browser_fill_secret` (Claude never sees the secret) + `browser_ask_owner` for 2FA and CAPTCHAs |
| Buy things | pane browser + click guard + `assistant_confirm(purchase)` |
| Social media | pane browser (stays logged in) + `schedule_add` for scheduled posts + `assistant_confirm(post)` |
| Mail tidy / send | webmail in the pane browser or a mail MCP you add + `assistant_confirm(send)` (tidying reads, labels, archives; deleting is `delete`) |
| Phone | no built-in calling; see "Phone hook" |
| To-dos and memory | `todo_mine_*`, `note_set`, `schedule_*` |
| Asking the user | in-app confirm sheet, plus Telegram when the owner bot is connected in Settings ▸ 오너 봇 (first answer wins). A "yes" over the external connection could be written by another program, so purchase, delete and call are confirmed in the app again |

### Config file `~/.config/floaterm/assistant`

One `kind = ask|auto|off` per line, `#` starts a comment. It must be your own regular file that no one else can write; otherwise the defaults apply.

| kind | default | meaning |
|---|---|---|
| `login` | auto | log in with stored secrets; 2FA is asked |
| `signup` | ask | ask before creating an account |
| `purchase` | ask | ask before **every** button that spends money |
| `send` | ask | show the draft and ask before sending |
| `post` | ask | ask before posting or commenting |
| `organize` | auto | read, label, archive only |
| `call` | ask | ask before calling |
| `delete` | ask | ask before deleting or closing accounts |

`ask` asks through `assistant_confirm`; `auto` goes ahead; `off` never does it and hands it to the user.

### Click guard

- Only in panes whose role is `assistant` (or `assistant-…`); other panes are unchanged.
- Checks the target of `browser_click`, `browser_click_at`, `browser_drag` (both ends), `browser_select` (the chosen option), `browser_dialog` (the dialog text, when accepting) and `browser_type` when it submits (submit=true, or a newline/Enter in the text; plus the form's submit buttons): its text, aria-label, value, title, placeholder and `tel:` links.
- **`browser_eval` is always refused in assistant panes, approval or not.** Use click, type or select. `assistant_confirm` approvals only cover the guarded actions above.
- A target that is not found or cannot be read is refused, not passed. A `browser_click_at` / `browser_drag` point on an iframe (another frame) is refused; click elements in that frame by frame and ref from `browser_snapshot`.
- Words like 결제·구매·주문·구독·Pay·Buy·Checkout·Place order·Subscribe, 보내기·전송·Send, 게시·올리기·Post·Publish·Tweet, 가입·회원가입·Sign up·Create account, 전화·Call, 삭제·Delete: when that kind is `ask`, the click is refused without an approval with "call assistant_confirm first"; when `off`, it is always refused.
- Case and spacing do not matter; English matches whole words (`Display` is not `pay`).
- Saying yes to `assistant_confirm(kind, summary)` leaves a **one-time approval valid 5 minutes** for that pane and kind, used by the next guarded click.

### Phone hook

Floaterm has no telephony. Put your own executable at `~/.config/floaterm/assistant-call` (owned by you, not writable by others) and the assistant runs `assistant-call <number> <message>` after `assistant_confirm(call)`. Without it, the assistant clicks a `tel:` link (macOS hands it to FaceTime / iPhone) or gives you the number. See the example script above; bring your own calling service and keep its keys in the Keychain, not in the script.

### Cautions

- **Never store or type card numbers.** Use the payment method saved on the site, or hand over to the user.
- Passwords only through `browser_fill_secret` (0600 file or Keychain). Never paste secrets into the chat.
- The guard is a safety net that reads button text. Keep `purchase = ask` for anything that matters.
- Icon-only buttons with no text or aria-label cannot be classified and may pass.
- A button in another site's frame clicked with the frame argument is judged by that frame's text. Point clicks on an iframe are refused, but if the page changes in the short gap between reading the target and the real click, something else may be clicked.
- Opening a checkout or delete URL directly with `browser_navigate`, and `browser_upload_file`, are not checked by the guard.
- Approvals live only while the app runs.
