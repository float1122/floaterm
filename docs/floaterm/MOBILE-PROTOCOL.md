# Floaterm mobile remote — wire protocol v1

This is the exact protocol between Floaterm on the Mac (`FloatMobileServer`) and the phone app
(iOS, "Floaterm Remote"). The phone app implements the client side of everything here.

- No accounts and no server of ours: the Mac shows a QR code once, the phone registers itself with
  keys kept on the phone, and every later request is signed by that phone.
- The Mac only listens on its **tailnet address** (Tailscale, `100.64.0.0/10`) on a `utun*` interface.
  Live bind selection reads local interfaces and a cached Tailscale Self IPv4; it never runs a process
  or waits for status. A utility-queue timer refreshes Self IPv4 at most once per 60 seconds with a
  5-second CLI timeout. With a cached Self IP, only its matching utun address may bind (otherwise nil);
  before the first successful refresh, selection falls back to the first utun 100.64/10 address.
  Nothing is open to the internet or the LAN.
- On top of WireGuard, every request and response body is end-to-end encrypted with a per-session key.

Status column used below: **S1** = implemented in stage 1, **S2** = implemented in stage 2, **S3** = implemented
in stage 3, **S3b** = implemented in stage 3b (practice), **S4** = implemented in stage 4 (pane commands), **S5** = implemented in stage 5 (dashboard), **S6** = implemented in stage 6 (settings), **S8** = implemented in stage 8 (to-dos and push). **Later** = shape fixed here, implemented in a later stage (the server answers `501 not_implemented`
until then).

All examples use fake names, addresses and keys (`mac.example-tailnet.ts.net`, `100.64.0.10`).

---

## 1. Conventions

| Item | Rule |
|---|---|
| Transport | HTTP/1.1 over TCP inside the tailnet, one request per connection (`Connection: close`), plus one long-lived WebSocket per app session. No TLS: WireGuard already encrypts the link and the app layer adds its own encryption (§5). |
| Port | Default `47822`, configurable on the Mac (the QR code carries it). |
| JSON | UTF-8, objects only at the top level. Unknown keys are ignored by both sides unless stated. |
| `b64` | Standard base64 with padding (RFC 4648 §4). |
| `b64url` | URL-safe base64 without padding (RFC 4648 §5). Only used in the QR URL. |
| `hex` | Lowercase hex. |
| Times | JSON timestamps are ISO 8601 UTC with seconds (`2026-01-31T12:00:00Z`). The request `ts` is decimal Unix seconds (`"1800000000"`, no leading zeros, no fraction). |
| P-256 public key | X9.63 uncompressed point, 65 bytes (`04‖X‖Y`). On iOS: `SecKeyCopyExternalRepresentation` / `SecureEnclave.P256.Signing.PrivateKey.publicKey.x963Representation`. |
| P-256 signature | ECDSA with SHA-256 over the given bytes, **DER** encoded (`.ecdsaSignatureMessageX962SHA256` / `signature.derRepresentation`), then b64. |
| X25519 key | Raw 32 bytes (`Curve25519.KeyAgreement.PublicKey.rawRepresentation`). |
| HKDF / HMAC | HKDF-SHA256 (RFC 5869) and HMAC-SHA256. |
| AEAD | ChaCha20-Poly1305 (RFC 8439, 12-byte nonce, 16-byte tag). Sealed bytes = `ciphertext ‖ tag` (no nonce on the wire; it is derived, §5.3). |
| `‖` | Byte concatenation. Strings inside `‖` are their UTF-8 bytes. |

## 2. Keys

| Key | Where | Type | Used for |
|---|---|---|---|
| Phone **sign** key | Phone Secure Enclave, `.privateKeyUsage`, no biometry | P-256 signing | Every read and chat request, session handshake, WebSocket open |
| Phone **bio** key | Phone Secure Enclave, `.privateKeyUsage` + `.biometryCurrentSet` | P-256 signing | Every write request (each use asks for Face ID) |
| Phone **kx** key | Phone Keychain, `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` | X25519 | Static key for the session handshake |
| Phone ephemeral | Memory, one per session | X25519 | Forward secrecy |
| Mac **kx** key | Mac login Keychain (self-only item) | X25519 | Static key for the session handshake; its fingerprint is in the QR |
| Mac ephemeral | Memory, one per session | X25519 | Forward secrecy |
| Pairing key `K` | Derived from the one-time code, memory only | 32 bytes | Pairing HMACs |

- **Device id** = `hex(SHA256(signPub))[0:16]` (16 hex). `id8` = first 8 of that, used in logs (`mobile:<id8>`).
- **Mac fingerprint** `fp` = `hex(SHA256(macKxPub))[0:16]`.
- The app should lock itself and ask for Face ID (or the device passcode) each time it opens and after
  5 minutes in the background, before any key is used. A plain privacy window covers all UI, including
  sheets, while the scene is inactive or backgrounded.

## 3. QR code (Mac → phone, out of band)

Settings ▸ 모바일 ▸ 「폰 연결」 shows a QR code that encodes this URL:

```
floaterm://pair?p=<b64url(JSON)>
```

```json
{"v":1,"host":"mac.example-tailnet.ts.net","port":47822,"code":"K7P2QX9M","fp":"a37f3eddbacb38f4","name":"Work Mac"}
```

| Field | Rule |
|---|---|
| `v` | Protocol version, `1`. The phone refuses any other value. |
| `host` | The Mac's MagicDNS name (`*.ts.net`), or its tailnet IPv4 when MagicDNS is off. The phone refuses any host that is not `*.ts.net` or inside `100.64.0.0/10`. |
| `port` | 1–65535. |
| `code` | 8 characters from `ABCDEFGHJKMNPQRSTUVWXYZ23456789`. Valid 10 minutes, one use. Never sent over the network. |
| `fp` | Fingerprint of the Mac kx key (§2). |
| `name` | Display name of the Mac, at most 64 characters. Display only. |

The code is normalized before use: upper-case, spaces and `-` removed.

## 4. Pairing

```
phone                                              Mac
  | POST /v1/pair/start {sign,bio,kx,nonce,mac} --> | code HMAC ok? whois node key
  | <-- {pairing, kx, nonce, mac}                   | invite used up, SAS shown on the Mac
  | check mac HMAC + fp, show SAS                   |
  | POST /v1/pair/finish {pairing,sig,bioSig} ----> | owner compares the 6 digits on both screens
  | <-- 202 waiting ... (poll every 2 s)            | and clicks 「같아」 on the Mac
  | <-- 200 paired {device, expiresAt}              | device saved
```

The phone creates new keys under temporary Keychain names. Existing pairing keys stay active throughout
start/finish, rejection, cancellation and failure. Only after `state: paired` does one atomic active-set
pointer update publish the new keys and paired Mac together; failed persistence keeps the old set active.

### 4.1 Derivations

```
K        = HKDF(ikm = code, salt = "floaterm-mobile-pair-v1", info = "pair", L = 32)
phoneMAC = HMAC(K, "floaterm-mobile-pair|P|v1|" ‖ sign ‖ bio ‖ kx ‖ phoneNonce)
macMAC   = HMAC(K, "floaterm-mobile-pair|M|v1|" ‖ macKx ‖ macNonce ‖ sign ‖ bio ‖ kx ‖ phoneNonce)
d        = SHA256("floaterm-mobile-sas|v1|" ‖ macKx ‖ sign ‖ bio ‖ kx ‖ macNonce ‖ phoneNonce)
SAS      = format("%06u", uint32_big_endian(d[0..4]) mod 1_000_000)
finish   = "floaterm-mobile-pair-finish|v1\n" ‖ pairing ‖ "\n" ‖ SAS ‖ "\n"
```

`sign`, `bio` are 65-byte X9.63 keys; `kx`, `macKx` 32 bytes; nonces 16 random bytes.
HMACs are compared in constant time.

### 4.2 `POST /v1/pair/start` — S1 (plain JSON, not encrypted, no signature headers)

Request:

```json
{"v":1,"name":"Phone","sign":"<b64 65B>","bio":"<b64 65B>","kx":"<b64 32B>","nonce":"<b64 16B>","mac":"<b64 phoneMAC>"}
```

`name`: 1–40 characters, no control characters.

`200` response:

```json
{"v":1,"pairing":"<hex 16>","kx":"<b64 macKx>","nonce":"<b64 16B>","mac":"<b64 macMAC>","expiresAt":"2026-01-31T12:10:00Z"}
```

The phone must check `macMAC` and that `hex(SHA256(kx))[0:16] == fp` from the QR. If either fails it
stops (someone else answered) and shows an error. Otherwise it shows the SAS.

Mac rules:

- Only while an invite is open (else `404 no_invite`). The invite is used up by the first correct code.
- Never from the Mac itself: a source address that is one of the Mac's own (any interface, loopback, its
  tailnet address) or a `whois` node key equal to the Mac's own node is refused with `403 self_pairing`
  (event `mobile_pair_failed{reason:"self"}`); the invite stays open.
- Only a phone: the `whois` node's `Hostinfo.OS` must be `iOS` (case-insensitive; iPadOS reports `iOS` too).
  Any other or missing OS is refused with `403 not_phone` (event `mobile_pair_failed{reason:"not_ios"}`);
  the invite stays open.
- The owner approves only on the Mac (「같아」) or by replying the six digits to the Floaterm owner bot's own
  question in the owner's private chat. The controller tool `mobile_pair_answer` can only reject.
  「같아」 has no keyboard shortcut and counts only after Touch ID or the Mac password (LocalAuthentication),
  because a pane's child process inherits Floaterm's Accessibility trust and can press Floaterm's buttons.
  The settings row and the bot question show where the request came from (Tailscale node name · OS · IP).
- The Telegram reply path needs no Touch ID because it is filtered to the owner's private chat; its residual
  risk is Accessibility typing into a logged-in Telegram client on a computer, and the node name · OS · IP in
  the question is what lets the owner spot a request that is not their phone.
- The connecting address's Tailscale node key (`tailscale whois`) is recorded and pinned with the device.
- A wrong code (bad `mac`, or a malformed body) counts against the address: 5 wrong codes lock that
  address for 1 hour (`423 locked`); 20 wrong codes in total throw the invite away. More than 10 pairing
  attempts from one address in an hour also lock it for an hour.
- At most 2 paired devices. A third gets `403 device_limit` (re-pairing a device with the same `sign`
  key replaces it and is allowed).

### 4.3 `POST /v1/pair/finish` — S1 (plain JSON)

```json
{"v":1,"pairing":"<hex 16>","sig":"<b64 DER, sign key over `finish`>","bioSig":"<b64 DER, bio key over `finish`>"}
```

Must come from the same Tailscale node as `pair/start`. Both signatures prove the phone holds both
keys (the `bioSig` triggers Face ID). Answers:

| Status | Body | Meaning |
|---|---|---|
| `202` | `{"state":"waiting","expiresAt":"…"}` | Signatures good; the owner has not clicked yet. Poll again in 2 s. |
| `200` | `{"state":"paired","device":"<hex16>","expiresAt":"…"}` | Saved. `expiresAt` = paired + 90 days. |
| `403` | `pair_rejected` | The owner clicked 「아니야」 on the Mac. Start over. |
| `410` | `pair_expired` | 10 minutes passed. |
| `401` | `bad_signature` | A signature did not verify. The pending pairing is thrown away. |

## 5. Session

### 5.1 `POST /v1/session` — S1 (plain JSON)

```json
{"v":1,"device":"<hex16>","eph":"<b64 32B phone ephemeral X25519>","ts":"1800000000","nonce":"<hex 32>","sig":"<b64 DER>"}
```

`sig` = sign key over

```
"floaterm-mobile-session|v1\n" ‖ device ‖ "\n" ‖ eph(b64 text) ‖ "\n" ‖ ts ‖ "\n" ‖ nonce(hex text) ‖ "\n"
```

Checks: known, unexpired device; the connection's node key equals the pinned one; `ts` within ±60 s
of the Mac clock; `nonce` not seen before for that device; signature valid.

`200`:

```json
{"v":1,"session":"<hex 32>","eph":"<b64 32B Mac ephemeral>","expiresAt":"…","idle":1800,"confirm":"<b64 32B>"}
```

### 5.2 Key schedule

```
transcript = SHA256("floaterm-mobile-session|v1|" ‖ device ‖ "|" ‖ session ‖ "|" ‖ ts ‖ "|"
                    ‖ nonce(16 raw bytes) ‖ phoneEph ‖ macEph ‖ phoneKx ‖ macKx)
es = X25519(phoneEph, macKx)     ss = X25519(phoneKx, macKx)
ee = X25519(phoneEph, macEph)    se = X25519(phoneKx, macEph)
okm  = HKDF(ikm = es ‖ ss ‖ ee ‖ se, salt = transcript, info = "floaterm-mobile-v1 session keys", L = 64)
kc2m = okm[0..32]    (phone → Mac)
km2c = okm[32..64]   (Mac → phone)
confirm = HMAC(km2c, "floaterm-mobile-confirm|v1|" ‖ transcript)
```

The phone must check `confirm` (it proves the answer came from the Mac holding the pinned kx key) and
drop the session otherwise. `ts` here is the decimal text, `device` and `session` the hex text.

Session lifetime: 12 hours absolute, 30 minutes idle. At most 4 live sessions per device (the oldest is
dropped). An expired or unknown session gets `401 session_expired` / `401 session_unknown`; the phone
just opens a new one.

### 5.3 Sealing

```
nonce12 = uint32_be(channel) ‖ uint64_be(seq)        channel: 0 = HTTP, 1 = WebSocket
aad     = "floaterm-mobile|v1|" ‖ dir ‖ "|" ‖ chan ‖ "|" ‖ session ‖ "|" ‖ seq(decimal)
          dir: "c2m" (phone → Mac, key kc2m) or "m2c" (Mac → phone, key km2c); chan: "http" or "ws"
sealed  = ChaCha20-Poly1305.seal(key, nonce12, plaintext, aad) → ciphertext ‖ tag
```

| Direction / channel | `seq` used |
|---|---|
| c2m HTTP | the request's `X-FT-Seq` |
| m2c HTTP | the same `seq` as the request it answers |
| c2m WS | the phone's next session `seq` (same counter as HTTP) |
| m2c WS | the Mac's own per-session WebSocket counter, from 1 |

Because the phone's `seq` never repeats within a session and the Mac's WS counter is per session, no
(key, nonce) pair is ever reused.

## 6. Signed requests (everything except §4 and §5.1)

Headers:

| Header | Value |
|---|---|
| `X-FT-Device` | device id (hex 16) |
| `X-FT-Session` | session id (hex 32) |
| `X-FT-TS` | Unix seconds, decimal |
| `X-FT-Nonce` | 16 random bytes, hex 32, never reused |
| `X-FT-Seq` | decimal, ≥ 1 |
| `X-FT-Key` | `n` (sign key) or `b` (bio key) |
| `X-FT-Sig` | b64 DER signature over the signing string below |
| `Content-Type` | `application/octet-stream` when there is a body |
| `Content-Length` | body length (no chunked encoding) |

Signing string:

```
"floaterm-mobile-req|v1\n" ‖ device ‖ "\n" ‖ session ‖ "\n" ‖ METHOD ‖ "\n" ‖ target ‖ "\n"
‖ hex(SHA256(body bytes as sent)) ‖ "\n" ‖ ts ‖ "\n" ‖ nonce ‖ "\n" ‖ seq ‖ "\n" ‖ key ‖ "\n"
```

`target` is exactly the request-target on the request line (path plus `?query`). The body bytes are the
**sealed** body (§5.3, c2m HTTP); an empty body hashes the empty string.

Mac checks, in order (first failure answers):

1. Connection from a tailnet address whose `tailscale whois` node key equals the device's pinned node key (`401 node_mismatch`).
2. Device known (`401 unknown_device`), not expired (`410 device_expired`).
3. Session known and alive for that device.
4. `ts` within ±60 s (`401 stale_ts`).
5. Signature valid with the key `X-FT-Key` names (`401 bad_signature`).
6. `nonce` not seen in the last 120 s for this device (`401 replay`). The Mac keeps at most 4096 nonces per device.
7. `seq`: greater than the highest seen minus 64 and not used before in this session (`401 bad_seq`). This sliding window lets two parallel requests arrive out of order.
8. Endpoint grade: write endpoints need `X-FT-Key: b` (`403 biometric_required`).
9. Body opens with kc2m (`400 bad_seal`), and is JSON when the endpoint takes a body.
10. Rate: at most 120 requests per minute per device (`429 rate_limited`).

Responses to a request that passed check 3 are sealed with km2c (§5.3, m2c HTTP, same `seq`), with
`Content-Type: application/octet-stream` and `X-FT-Seq: <seq>`. The plaintext is JSON.
Errors before that point (and all pairing/session errors) are plain `application/json`.

## 7. WebSocket — S1 (hello, ping), S2 (events, pane, panes), S3 (chat, asks), S6 (settings_changed)

Open: `GET /v1/ws` with the §6 headers (empty body) and the usual RFC 6455 upgrade headers
(`Upgrade: websocket`, `Connection: Upgrade`, `Sec-WebSocket-Key`, `Sec-WebSocket-Version: 13`).
The Mac answers `101 Switching Protocols` with `Sec-WebSocket-Accept`.

- Only **binary** data frames, unfragmented (`FIN` set). Text frames close with `1003`, fragments with `1003`.
- Client frames must be masked (RFC 6455); server frames are not.
- Each binary message = `uint64_be(seq) ‖ sealed` (§5.3, channel `ws`).
  The Mac closes with `1008` when a phone frame fails to open or its `seq` breaks the §6 window rule.
  The phone must drop any Mac frame whose `seq` is not greater than the last one it accepted.
- Max message 256 KiB (`1009` above that).
- The Mac sends a WebSocket `ping` every 30 s; no frame from the phone for 90 s closes the socket.
- Revoking the device or its expiry closes the socket at once (`1008`).
- One WebSocket per session; a second one for the same session closes the first.

Plaintext messages (JSON, field `t` = type):

| Phone → Mac | Mac → phone | Status |
|---|---|---|
| `{"t":"hello"}` | `{"t":"hello","v":1,"device":"<hex16>","server":"floaterm"}` | S1 |
| `{"t":"ping","id":1}` | `{"t":"pong","id":1}` | S1 |
| `{"t":"sub","topic":"events","cursor":"…"}` | `{"t":"event","cursor":"…","event":{…}}` (same shape as `GET /v1/events` items) | S2 |
| `{"t":"sub","topic":"pane","pane":"<paneID>","scope":"visible\|tail","lines":N}` | `{"t":"pane","pane":"…","hash":"…","text":"…","redacted":0,"truncated":false}` at once, then only when the text hash changes, at most once a second | S2 |
| `{"t":"sub","topic":"panes","tail":N}` | `{"t":"panes","panes":[…]}` at once, then every 5 s while subscribed | S2 |
| `{"t":"sub","topic":"chat","cursor":"…"}` | `{"t":"chat","cursor":"…","message":{…}}` (message object of §10.8) | S3 |
| `{"t":"sub","topic":"asks"}` | `{"t":"asks","asks":[…],"decisions":[…]}` (the full open lists of §10.9 and §10.10) at once, then again whenever either changes | S3 |
| `{"t":"sub","topic":"alerts","cursor":"…"}` | `{"t":"alert","cursor":"…","alert":{…}}` (alert row of §10.18) | Alerts |
| `{"t":"sub","topic":"hub","cursor":"…"}` | `{"t":"hub","cursor":"<inode>:<offset>","message":{…}}` (sessions row of §10.17a) | Rooms |
| `{"t":"unsub","topic":"events\|pane\|panes\|chat\|asks\|alerts\|hub"}` | — | S2 (S3 for chat, asks) |
| — | `{"t":"settings_changed","revision":12}` | S6 |
| — | `{"t":"todos_changed"}` | S8 |
| — | `{"t":"error","code":"…","message":"…"}` | S1 |

Subscription rules:

- **events** (S2): without `cursor` the feed starts at its current end; with one it replays from there. The Mac
  checks the feed once a second and sends at most 100 events per check; each message's `cursor` points just
  after that event, so a phone that reconnects resubscribes with the last cursor it handled.
- **pane** (S2): one pane at a time; a new `pane` subscription replaces the old one. `scope` defaults to
  `visible`; `lines` (1–2000, default 200) only matters for `tail`. The first message comes at once; after
  that the Mac reads the pane once a second and sends only when `hash` changed. An unknown pane id answers
  `{"t":"error","code":"not_found"}`; a pane that closes while subscribed sends that error once and ends the
  subscription. A malformed one answers `bad_request`.
- **panes** (S2): rows are the `GET /v1/panes` rows. With `tail` (0–20, default 0) each row also carries
  `"tail"` (the last `tail` lines of that pane's screen, masked as in §10.2, at most 4 KiB) and
  `"tailRedacted"` (the count of masks), or `"tail": null` when the screen could not be read. This is what the
  card grid of 「화면으로 보기」 shows.
- **chat** (S3): `cursor` is the decimal chat cursor from `GET /v1/chat` (or from the last `chat` message
  handled). Without it the topic starts at the current end of the chat log; a cursor past the end is treated
  as the end. Nothing is sent at once. The Mac checks the chat log once a second and sends at most 50 messages
  per check, oldest first; each message's `cursor` points just after that message. Messages the phone itself
  posted arrive here too (same `id`), so the phone replaces its local copy. A malformed cursor answers
  `bad_request`; a Mac without a chat configured answers `unavailable`.
- **asks** (S3): the first `asks` message comes at once. The Mac checks once a second and sends the whole open
  lists again when a card was added, answered, timed out or a decision card was added or answered. There are no
  per-card add/close messages: the phone replaces both lists with each message.
- A message that would not fit 256 KiB is replaced by `{"t":"error","code":"too_large"}`.

## 8. Errors

Body: `{"error":{"code":"<code>","message":"<short human text>"}}`. Messages never echo request data.

| HTTP | Code | When |
|---|---|---|
| 400 | `bad_request` | Malformed HTTP, JSON, field, or header |
| 400 | `bad_seal` | Body did not open |
| 400 | `version` | Unsupported `v` |
| 401 | `node_mismatch` | Tailscale node key differs from the pinned one |
| 401 | `unknown_device` | Device not paired (or revoked) |
| 401 | `session_unknown` / `session_expired` | Open a new session |
| 401 | `stale_ts` | `ts` outside ±60 s |
| 401 | `replay` | Nonce used before |
| 401 | `bad_seq` | `seq` outside the window or used before |
| 401 | `bad_signature` | Signature did not verify |
| 401 | `bad_code` | Pairing code wrong |
| 403 | `biometric_required` | Write endpoint signed with the sign key |
| 403 | `forbidden` | Not allowed for mobile (e.g. answering the controller's own prompt) |
| 403 | `device_limit` | 2 devices already paired |
| 403 | `pair_rejected` | Owner said the numbers differ |
| 403 | `not_tailnet` | Source address outside the tailnet |
| 403 | `self_pairing` | pair/start from the Mac itself (own address or own Tailscale node) |
| 403 | `not_phone` | pair/start from a tailnet node whose Tailscale OS is not iOS (or unknown) |
| 404 | `not_found` / `no_invite` | Unknown path or pane / no open invite |
| 405 | `method_not_allowed` | |
| 409 | `conflict` | Settings revision changed (body also carries `latest`) |
| 409 | `busy` | Pane refused input because Claude is working (body carries `reason`) |
| 410 | `pair_expired` / `device_expired` | |
| 413 | `too_large` | Header block > 8 KiB, body > endpoint limit |
| 423 | `locked` | Pairing locked for this address (1 hour) |
| 429 | `rate_limited` | Body carries `retryAfter` seconds |
| 500 | `internal` | |
| 501 | `not_implemented` | Endpoint of a later stage |
| 503 | `unavailable` | Server shutting down or the Mac is busy |

## 9. Limits

| Limit | Value |
|---|---|
| Connections | 8 at once, 2 per source address; extra connections are closed before a byte is read |
| Request read | whole request (line, headers, body) within 10 s |
| Header block | 8 KiB |
| Body | 64 KiB; only exact `POST /v1/chat/files`: 69,970,604 bytes sealed (base64 + 64 KiB metadata/tag budget), decoded file ≤ 50 MiB |
| Requests | 120 per minute per device |
| Sessions | 4 live per device; 30 new sessions per hour per device |
| Pairing | 10-minute one-time code; 5 wrong codes per address → 1 h lock; 20 wrong in total → invite discarded; 10 attempts per address per hour |
| Devices | 2, each valid 90 days (re-pair to renew) |
| Chat text | 1–4000 characters per message (after control characters other than newline and tab are dropped) |
| Chat pages | `GET /v1/chat` `limit` 1–200 (default 50); `GET /v1/chat/search` `limit` 1–50 (default 20), `q` 1–100 characters |
| Hosts | `GET /v1/hosts` at most 8 entries (this Mac + 7); liveness re-checked at most once per 2 minutes |
| Chat `clientID` | 8–64 characters `[A-Za-z0-9-]`; remembered 7 days |
| Ask answers | code 1–200 characters, no control characters; `choice` 0–15 |
| Ask images | JPEG, at most 120 KiB each; images in one asks list at most 160 KiB in all (the rest come as `"image": null, "imageOmitted": true`) |
| Decision cards | 1–8 options; at most the newest 50 cards listed; note up to 1000 characters |
| Avatar | one drawing ≤ 64 KiB of JSON, ≤ 256 elements, ≤ 512 commands per path, ≤ 4096 path commands in all; drawings in one `GET /v1/avatar` list at most 160 KiB in all |

## 10. Endpoints

Grade: **read** = sign key (`n`) or bio key; **chat** = sign key; **write** = bio key (`b`, Face ID per request).
All bodies and responses below are the plaintext JSON inside the sealed envelope (§5.3, §6).

**Stage 3 change:** sending a chat message (`POST /v1/chat/messages`) is **write** grade, not chat grade as
first planned. The text goes straight into the inbox the controller acts on, so it gets the same protection as
any other write: it must be signed with the bio key (`X-FT-Key: b`, Face ID on each send), and a request signed
with the sign key is refused at check 8 (`403 biometric_required`) before its body is opened. Only `POST
/v1/chat/ack` stays chat grade.

| Method and path | Grade | Status |
|---|---|---|
| `POST /v1/pair/start`, `POST /v1/pair/finish` | pairing | S1 |
| `POST /v1/session` | handshake | S1 |
| `GET /v1/ws` | read | S1 (hello, ping) |
| `GET /v1/panes` | read | S1 |
| `GET /v1/panes/{id}/text` | read | S2 |
| `GET /v1/events` | read | S2 |
| `POST /v1/panes/{id}/send` | write | S4 |
| `POST /v1/panes/{id}/prompt-answer` | write | S4 |
| `POST /v1/panes/{id}/resume` | write | S4 |
| `POST /v1/panes/{id}/switch-account` | write | S4 |
| `GET /v1/todos`, `POST /v1/todos` | read / write | S8 |
| `GET /v1/chat`, `GET /v1/chat/search` | read | S3 |
| `POST /v1/chat/messages` | write | S3 |
| `POST /v1/chat/ack` | chat | S3 |
| `POST /v1/chat/files` | write | S10 |
| `GET /v1/hub?before=<ts>&limit=N` | read | hub (old phones): `{"messages":[{ts,from,to,text,via}],"more":bool}`, newest first, every `via`, masked again (redact + the §10.17 internal-address set), text ≤ 4000, names ≤ 80, `limit` 1–100 (default 50), rows sharing the last shown `ts` stay on the same page (it may go over `limit`), body ≤ 200 KiB (oldest cut → `more`), bad `before` → 400. Same strict reader as §10.17a: unsafe hub file → `500 {"error":{"code":"hub_file_unsafe"}}`, unsafe `.1` only → adds `"code":"hub_file_unsafe"` |
| `POST /v1/hub/reply` | write | hub: `{"to":[names],"text","clientID"}`, 1–3 distinct names seen in the hub in the last 24 h, chat text rules, secret-like → 400 `secret_like`, clientID repeat within 7 days not delivered again → `{"delivered":[…],"failed":[…]}`, all failed → 503 |
| `GET /v1/alerts?cursor=<c>&limit=N`, `POST /v1/alerts/ack` | read / chat | Alerts (§10.18) |
| `GET /v1/rooms` | read | Rooms: the room list summary (§10.17) |
| `GET /v1/rooms/sessions?cursor=<c>\|before=<c>&limit=N` | read | Rooms: the 세션끼리 room (§10.17a); POST, PUT, DELETE → 404 |
| `GET /v1/asks`, `POST /v1/asks/{id}/answer` | read / write | S3 |
| `GET /v1/decisions`, `POST /v1/decisions/{id}/answer` | read / write | S3 |
| `GET /v1/avatar` | read | S3 |
| `GET /v1/practice` | read | S3b |
| `GET /v1/dashboard`, `GET /v1/dashboard/{key}` | read | S5 |
| `GET /v1/settings`, `PATCH /v1/settings` | read / write | S6 |
| `GET /v1/hosts` → `{"hosts":[{"name","os","self","online","chat"}]}` | read | This Mac first, then up to seven configured hosts. `online` uses the cached SSH probe, started at most once every two minutes. `chat` indicates chat is configured (§10.8a). |
| `GET /v1/hosts/{name}/chat` | read | The remote controller's recent messages, in log order (§10.8a). |
| `POST /v1/hosts/{name}/messages` | write | Deliver text to the controller on that host (§10.8a). |
| `GET /v1/devices` | read | S9 |
| `DELETE /v1/devices/{id}` | write (self only) | S8 |
| `POST /v1/push/register` | write | S8 |
| `GET /v1/office` | read | S11 (§10.15) |
| `POST /v1/office/act` | write | S11 (§10.15) |
| `GET /v1/mini/accounts` | read | S12 (§10.16) |

### 10.1 `GET /v1/panes` — S1

```json
{"panes":[{
  "paneID":"6F1C…","title":"build","windowTitle":"Floaterm","isController":false,"role":"worker",
  "sessionName":"build","state":"idle","crashed":false,"claudeRunning":true,"busy":false,"subagents":0,
  "profileID":"p1","profileName":"Account 1","authFailing":false,"tokens1h":1200,
  "quota":{"remaining5h":62,"remaining7d":80,"resetsAt":"…"}
}]}
```

**S4 additions.** Each row also carries `prompt`: `null`, or for a pane whose `state` is `question` and whose screen
shows a Claude Code permission dialog, `{"hash":"…","title":"…","detail":"…","question":"…","options":[{"number":1,"label":"Yes"}]}`
(every string masked like pane text, §10.2; `hash` is the value `prompt-answer` needs). `GET /v1/panes` also
answers `"profiles":[{"profileID":"p1","profileName":"Account 1"}]`, the logins `switch-account` can name. The
`panes` WebSocket topic carries the same `prompt` field (not `profiles`).

`role`, `sessionName`, `quota`, `tokens1h` may be `null`. `quota` is the same object the Mac's
`panes_list` tool shows. Account e-mail, working folder and Claude session id are **not** sent.
`state` is one of the Mac's pane phases (`idle`, `working`, `done`, `permission`, `crashed`, `unknown`, …);
treat unknown values as `unknown`.

### 10.2 `GET /v1/panes/{id}/text?scope=visible|tail&lines=N` — S2

`scope` defaults to `visible` (the screen as shown). `tail` is the screen with its scrollback, cut to the
last `lines` lines (1–2000, default 200). `lines` with `visible`, any other `scope`, a `lines` outside the
range or a pane id that is not 1–64 letters, digits and `-` answer `400 bad_request`; an unknown pane
`404 not_found`.

```json
{"pane":"6F1C…","scope":"visible","hash":"<hex 16>","text":"…","redacted":2,"truncated":false}
```

- Plain text without colors: control characters other than newline and tab are dropped, trailing spaces and
  trailing blank lines too.
- Before leaving the Mac the text goes through the secret registry scrub (values filled into pane browsers)
  and then `FloatRedact` (token shapes, `KEY=value` secrets in any letter case, card numbers, long opaque
  runs). Every mask shows as `‹가림›`; `redacted` counts them in the text as sent.
- Masking comes before any cutting: the whole text (screen plus scrollback) is masked first, then the tail
  lines and the size cap are taken, so a cut never leaves half a key or token unrecognised. A raw text over
  256 KiB is first cut to its last 256 KiB, dropping the first (partial) line. A `-----BEGIN … KEY-----`
  line with no matching `END` is masked from there to the end, and an `-----END … KEY-----` line with no
  `BEGIN` before it is masked from the start of the text down to it.
- At most 96 KiB of UTF-8 text: a longer text keeps its **end**, starting at a whole line, and `truncated`
  is `true`.
- `hash` = `hex(SHA256(text as sent))[0:16]`, so it never reflects a masked secret.
- The phone does not store terminal text.

### 10.3 `GET /v1/events?cursor=<c>&limit=N` — S2

```json
{"cursor":"<next>","rotated":false,"events":[{"ts":"…","type":"permission_prompt","paneID":"…","sessionName":"build","fields":{…}}]}
```

Same records as the Mac's `events_since` tool. `cursor` is a decimal byte offset (default `0`), `limit`
1–500 (default 100); anything else answers `400 bad_request`. `rotated` is `true` when the cursor was past
the end of the feed (it was rotated) and reading restarted at its start.

Each record keeps `ts`, `type`, `paneID` and `sessionName`. `fields` holds only the keys allowlisted for
that event type (`FloatMobileText.eventFieldAllowlist`, e.g. `turn_done` → `state`, `permission_prompt` →
`title`, `detail`, `question`, `options`, `hash`, `untrusted`), and only plain values (strings, numbers,
booleans, lists of those). An event type not on the list arrives with empty `fields`. Account e-mail,
folders, session ids and any other key are never sent. Every string is masked like pane text (§10.2). A record larger than 16 KiB arrives with `"fields":{"truncated":true}`.

### 10.4 `POST /v1/panes/{id}/send` — S4

```json
{"text":"one line, at most 500 characters","clientID":"<8-64 of [A-Za-z0-9-]>"}
```

`200 {"sent":true}`. The text goes through the same gate as the controller's `pane_send_text`
(`FloatNudgeGate`): one line, at most 500 characters, no control, zero-width or bidi characters, no peer text
→ otherwise `400 bad_request` with `reason`. Then the live check: Claude in that pane must be running, idle or
done, with no subagent or background shell → otherwise `409 busy` with `reason` (the Mac's own words, e.g.
"Claude가 아직 작업 중이거나 답을 기다리는 중이라 안 보냈어 (state: running)"). There is no mobile bypass of this gate.
`clientID` is optional; a send that went through is remembered for 10 minutes per device, pane and clientID,
and a repeat answers `200 {"sent":true,"duplicate":true}` without typing again. The clientID is reserved before
the send starts, so a second request with the same clientID while the first is still sending is `409 busy` with
`reason` and never types. A refused send releases the clientID, so a retry tries again.

Command error bodies (§10.4–10.6) are the usual `{"error":{…}}` plus a top-level `"reason"` string the app shows
as is. Reasons are fixed Mac texts; they never echo the request.

### 10.5 `POST /v1/panes/{id}/prompt-answer` — S4

Mobile choices accept only trimmed, case-insensitive plain `Yes` / `Yes, proceed` or explicit
No / deny / cancel / Esc choices (including the standard Claude No-and-tell-Claude label); any other
label requires the Mac. The phone never approves a cut dialog. Mac/owner choices are unchanged.

```json
{"hash":"<prompt hash from the event or the pane row>","choice":1}
```

Exactly these two keys; `hash` 1–128 letters and digits, `choice` an integer 1–9. The answer is pressed with
the owner's authority (`FloatPromptAnswer`, answerer `owner`) and only while the dialog on screen still has
that hash. `200 {"answered":true}`; `409 conflict` with `reason` when the pane is no longer asking or the hash
changed; `403 forbidden` for the controller pane's own prompt. The phone keeps the controller's two floors
(`FloatPromptAnswer.phoneRefusal`): it may not approve a dialog the Mac did not read to its top, and it may not
pick a choice that keeps allowing beyond this dialog ("don't ask again", "allow all … during this session",
"always"). Both are `403 forbidden` with `reason`; "No" is always allowed. The app shows the dialog's whole
`detail` (scrolling when long), never a cut preview.

### 10.6 `POST /v1/panes/{id}/resume`, `POST /v1/panes/{id}/switch-account` — S4

`resume`: `{}` (or no body) → `200 {"resumed":true}`. Same checks as the controller's `pane_resume`
(dead Claude, known session, no resume or switch already running); a refusal is `409 busy` with `reason`.

`switch-account`: `{"profileID":"p2"}` (one of `GET /v1/panes` `profiles`, 1–64 characters) →
`200 {"profileID":"p2"}` once the switch started (its result arrives as `switch_*` events). An unknown login is
`400 bad_request` with `reason`; a pane that is working is `409 busy` with `reason`. `{"best":true}` (the
account with the most room) is not taken yet: `400 bad_request`. Mobile switching additionally requires
launch client nil or `claude` and a live pane-rooted Claude process or a recorded Claude session ID;
other panes get the existing `409 busy` refusal with `reason`.

An unknown pane is `404 not_found` for all four commands.

### 10.7 To-dos — S8

`GET /v1/todos?status=open|blocked|done&limit=N`

```json
{"todos":[{"id":"A1B2C3D4","title":"…","holder":"build","owner":"controller","status":"open",
           "createdAt":"…","updatedAt":"…","note":null,"source":"app"}]}
```

`POST /v1/todos` (write): `{"title":"…","holder":"<pane session name or \"controller\">","note":"…","clientID":"<uuid>"}`
→ `201 {"todo":{…}}`. Same title and note limits as the Mac's `todo_add` tool. A repeated `clientID`
returns the first result instead of a duplicate. `clientID` is a UUID, scoped to the paired device;
the newest 1000 mobile creation IDs are remembered across restarts, together with the original redacted
response. Creation and the receipt are one store commit, so retries after a crash do not create a second item.
`status` defaults to `open`; `limit` defaults to 100 and must be 1–500. Invalid values return 400.
`open` includes every unfinished item (including blocked); `blocked` is its subset; `done` reads the
existing archive. The mobile statuses `open`/`blocked`/`done` project the Mac's more detailed workflow statuses.
Holder names resolve to exactly one live pane session or `controller`; ambiguous or missing names are refused.
The same `FloatTodoTools.add` validation and store are used: trimmed title 1–200 characters, note at most
500 characters. `source` is always `app`; the caller cannot override it. All outbound text is redacted
through the same secret-registry and FloatRedact path as other mobile text. Responses over 200 KiB return 413.
POST requires the biometric key; a sign-key request fails before the store is touched.

Each connected WebSocket gets unsolicited `{"t":"todos_changed"}` on its first check and after a store
change, coalesced to at most once per second per session, even with no subscriptions. Dashboard fetches
fresh open items on this signal, on opening, and on pull-to-refresh. Its add sheet freezes the title,
holder and note for confirmation, then signs with Face ID. DEBUG builds provide invented sample items.

### 10.8 Chat with the controller — S3

Chat subscriptions retain parsed messages and read only appended bytes, resetting their file offset on
shrink or rotation. `GET /v1/chat` drops oldest messages until the JSON body is at most 200 KiB and sets
`"truncated":true` when trimmed; its cursor still names the page end.
Dictation requires on-device recognition; unsupported devices disable the microphone and show
「이 기기는 기기 안 받아쓰기를 지원 안 해」. Audio never falls back to server recognition.

**Files on the Mac.** `~/.config/floaterm/mobile-chat.json` (optional, all keys optional) names three files;
a value may start with `~/`, relative paths and `..` are refused and the default is kept:

| Key | Default | What |
|---|---|---|
| `inbox` | `~/.config/floaterm/chat-inbox.jsonl` | JSON lines the controller reads. Owner messages from the phone are appended here. |
| `chat` | `~/Library/Application Support/FloatTerm/chat/chat.jsonl` | The chat log: owner and controller messages, JSON lines. |
| `decisions` | `~/.config/floaterm/decisions.jsonl` | Decision cards (§10.10). |

The ack file is `chat-ack.json` next to the chat log. All files are mode 600, folders 700. Lines are written
with one `O_APPEND` write each and synced, so other local programs may append to the same files. The server
reads the config once, when it starts. If the chat cannot be set up the chat endpoints answer `503 unavailable`.

Inbox line (one per owner message; the controller treats `source: "app"` as a message from the owner's phone):

```json
{"ts":"2027-01-15T09:00:00.123Z","message_id":"a124","source":"app","text":"…","reply_to":"c1736931605000a1b2","reply_text":"<first 300 characters of the quoted message>"}
```

`reply_to` / `reply_text` appear only for a reply. Owner ids are `a<n>`: `n` is one more than the highest
`a<n>` seen in the chat log **or** the inbox, so they never clash with ids other programs already wrote there.

Chat log lines: `{"id","from":"owner|controller","ts","text","replyTo"?,"clientID"?,"source"?}`. Controller ids
are `c<unix ms><4 hex>`. A controller reply is added by the controller's `chat_send` tool or by any local
program that appends the same line shape. Lines that do not parse, or a last line without its newline, are skipped.

Message object (what the phone receives):

```json
{"id":"a124","from":"owner","ts":"2027-01-15T09:00:00Z","text":"…","replyTo":null,"state":"delivered","clientID":"<owner messages that had one>"}
```

- `id`: `a` or `c` then 1–40 of `[0-9a-z]`.
- `replyTo`: a message id or `null`.
- `state`: controller messages are always `sent`. Owner messages are `read` once any controller message follows
  them in the log, else `delivered`.

Endpoints:

- `GET /v1/chat?cursor=<c>&limit=N` (read) → `{"cursor":"<c>","messages":[…]}`.
  Without `cursor`: the last `limit` messages. With `cursor`: messages after it, oldest first, up to `limit`.
  `cursor` is a decimal byte offset in the chat log (up to 19 digits); the answer's `cursor` points just after
  the last message returned (or stays put when there is none). `limit` 1–200, default 50.
- `GET /v1/chat/search?q=<text>&before=<id>&limit=N` (read) → `{"messages":[…],"more":true}`.
  Case- and diacritic-insensitive substring match, newest first, only messages before `before` when given.
  `q` 1–100 characters (percent-encoded), `limit` 1–50, default 20. `more` is true when more hits exist.
- `POST /v1/chat/messages` (**write**, bio key) → `{"text":"…","replyTo":"a120","clientID":"<id>"}`.
  Only these three keys; `replyTo` and `clientID` optional.
  - New message → `201 {"message":{…}}` (`state` `delivered`). The inbox line is written first; if that fails
    nothing goes into the chat log and the answer is `500 internal`.
  - Same `clientID` as an owner message stored in the last 7 days → `200 {"message":{…stored one…},"duplicate":true}`;
    nothing is written.
  - Empty text, text over 4000 characters, a bad `replyTo` or `clientID`, or an unknown key → `400 bad_request`.
- `POST /v1/chat/ack` (chat grade) → `{"upTo":"c1736931605000a1b2"}` → `200 {}`; an id not in the chat log →
  `404 not_found`. The ack only moves forward. A local program that also sends the reply on another channel can
  read the ack file to see whether the phone has shown it.
- `POST /v1/chat/files` — **S10 implemented**, write, biometric key. Sealed body (only these keys):
  `{"name":"photo.jpg","type":"image/jpeg","data":"<b64>","text":"optional caption","clientID":"<id>"}`,
  `name`, `type`, `data` and `clientID` are required; caption `text` is optional (empty allowed, ≤ 4000 characters).
  Decoded file ≤ 50 MiB. Allowed types: image/jpeg, image/png, image/heic, image/gif, image/webp,
  application/pdf, text/plain. Magic bytes must match the declaration; plain text must be UTF-8 without NUL.
  The exact route alone allows a sealed body up to 69,970,604 bytes and a 120-second whole-request read
  window; all other routes retain 64 KiB and 10 seconds. Content-Length is checked before reading the body.
  All §6 checks precede decryption. Responses and 7-day clientID deduplication match chat/messages.

  Storage is `<inbox folder>/files/a<n>-<random hex>.<sniffed extension>`. The folder must be owner-owned
  mode 700 and cannot be a symlink; path components are opened without following symlinks. Files are mode
  600, created with O_CREAT|O_EXCL|O_NOFOLLOW, written and fsynced. The supplied name never enters a path:
  only its redacted display form (controls and `/` removed, trimmed, ≤ 120 characters) is retained.
  Inbox lines additionally contain `file` (absolute stored path), `file_name`, `file_type`, `file_size`;
  `text` is the caption. Chat log and phone messages contain `attachment: {name,type,size}` with no path
  (phone messages without a file contain `attachment:null`). There is no download route.
  The file is written first, then inbox, then chat log. Failed publication rolls back appended log bytes;
  files are retained as orphans, with only a count recorded in `mobile_chat_file_orphan`.
  Success records only `mobile_chat_file {by,type,size}`. Names, captions, paths and contents never enter events.

**Owner text reaches the inbox only after every §6 check passed with the bio key.** A bad signature, the sign
key used for this write, a replayed nonce or `seq`, an expired or revoked device all fail before the body is
opened, and the inbox is not touched.

**Offline queue (phone side).** When the Mac is unreachable the phone keeps unsent messages in a local queue
stored with complete file protection (encrypted while the phone is locked) and sends them in order when it
reconnects. Each item carries a `clientID` (UUID made once, when the owner presses send). The Mac drops a
repeated `clientID` (above), so a resend never makes a second copy. Queued items older than 24 hours are not sent
on their own: the phone shows text messages for the owner to resend (same `clientID`) or drop.
A send attempt with no answer within 60 s plus 1 s per 100 kB of attachment (counted from when that item is
picked, not when it was queued) marks the item failed. A failed item waits for the owner (resend or drop) and
does not hold back the items after it, so "in order" is the order of attempts. Every send is signed with the
Face ID key, so a failed item is never sent again without an owner tap: not on reconnect and not on relaunch.
Items that only timed out (no answer, broken link, a 5xx or unreadable answer) and are younger than 24 hours are
counted in one bar 「못 보낸 글 N개 — 다시 보내기」; one tap makes them all pending again and sends them. Items
the Mac refused, and items whose Face ID was cancelled or failed, are resent only by their own 재시도. An owner
message that arrives from the Mac with a queued `clientID` replaces the queued copy. The queue file
(`Application Support/chat-queue.json`) is excluded from iCloud and computer backups (`isExcludedFromBackup`,
set after every write).
S10 attachments use the same ordered queue and biometric send, retain original image bytes (including HEIC),
with a total decoded attachment budget of 200 MiB. The queue file uses complete file protection. Attachment
bytes are removed from the queue after success or 24-hour expiry (at load, send and while the chat is visible);
expired attachments cannot be resent. Other files are never deleted. PhotosPicker and the PDF/plain-text
picker show a preview with optional caption; files over 50 MiB show 「파일은 50 MiB까지 보낼 수 있어」.

### 10.8a Controller chat per computer

The chat tab's computer chips switch conversations. The paired Mac uses §10.8. On the phone,
offline hosts, Windows hosts and hosts without chat are grey and disabled. An older Mac may omit
`chat`; the phone treats a remote host with that field missing as unavailable.

A remote host's optional `controllerRole` in `hosts.json` must name a role assigned to that
host. With the relay enabled, the host advertises `chat: true`. The paired Mac uses its existing
relay to deliver and read remote messages. Only `name`, `os`, `self`, `online` and `chat`
are in the host list. Addresses, SSH aliases, relay paths, role names and keys stay on the Mac.

- `GET /v1/hosts/{name}/chat` returns `{"messages":[{"id","from","ts","text","clientID"?}]}` with
  up to 50 messages, oldest first. The server masks the text again on read and caps it at 4,000
  characters. The history response fits within 192 KiB of message data.
- `POST /v1/hosts/{name}/messages` accepts `{"text","clientID"?}`. It uses the controller chat's
  text cleaning and 4,000-character limit, followed by the `remote_send` secret check.
  Secret-like text returns `400 secret_like` before relay delivery. A successful send returns
  `201 {"message":{…}}`. A repeated client ID for the same host within seven days returns
  `200 {"message":{…},"duplicate":true}`. The inbox sees `from:"owner-phone"` and the configured
  `controllerRole` as `to`. The chat log stores the message with `from:"owner"`.
- Both routes return `404` for an unknown host or one without a relay or controller role. An
  unreachable relay on send returns `503 host_unreachable`. The phone shows 「못 보냈어」 and retries
  with the same client ID when the owner taps 「재시도」.
- While a phone is paired, the Mac checks the enabled outboxes on a 20-second timer. A reply is
  accepted when its `from` matches the configured controller role and its `to` is `owner-phone`.
  A controller using the existing relay CLI can set `FLOATERM_RELAY_TO=owner-phone` for its reply.
  Outbox text is untrusted display text. The Mac masks and caps it before storing it as
  `from:"controller"` and sending a `chat` push with the host name (§10.14). Both directions appear in the hub.
- The logs are `chat-hosts/<name>.jsonl` under the Mac's FloaTerm application support directory.
  The directory is mode 0700 and files are mode 0600. Files are opened with `O_NOFOLLOW` and
  writes use `O_APPEND`.

### 10.9 Owner-action requests ("asks") — S3

Some steps need the owner's hand: a sign-in code (2-step verification), a CAPTCHA reading, an approval in
another app, a confirmation for an assistant action, or a permission prompt handed to the owner. Each is the
same question the Mac shows in its own sheet; it also appears as a card on the paired phone, and **the first
answer from any channel wins** and closes the others. A card disappears when it is answered (anywhere), when the
question times out, or when it is cancelled.

```json
{"asks":[{"id":"k9","kind":"code","paneID":"…","sessionName":"…",
          "title":"…","detail":"…","choices":["…"],"takesCode":true,
          "image":"<b64 JPEG or null>","imageOmitted":true,
          "createdAt":"…","expiresAt":"…"}]}
```

- `id`: `k` then digits. `kind`: `code`, `captcha`, `approve`, `confirm` or `prompt`.
- `choices` are buttons (answer = index). `takesCode` adds a text field (`code` and `captcha`).
- `image` is a small JPEG of the page (longest side at most 900 px, at most 120 KiB), present only on cards that
  carry one. Images are included while one list stays under 160 KiB; later ones come as `"image": null` with
  `"imageOmitted": true` (the phone can fetch the list again after answering earlier cards).
- Only open, unexpired cards are listed, oldest first.

Endpoints:

- `GET /v1/asks` (read) → the list above. WebSocket topic `asks` (§7) sends it again on every change.
- `POST /v1/asks/{id}/answer` (write, bio key). The body has exactly one key:
  `{"code":"123456"}` (1–200 characters after trimming, no control characters; only for cards with `takesCode`),
  `{"choice":0}` (an integer index into `choices`), or `{"cancel":true}`.
  → `200 {"delivered":true}`. The answer goes to the waiting question, which continues as if it had been answered
  on the Mac (a code is handed to the tool that asked, which types it into the page).
  A card that is already answered, timed out or unknown → `404 not_found`; an answer that does not fit the card
  (a code for a card without a text field, a `choice` out of range) or a malformed body → `400 bad_request`.
- **The code value is never written to any log, event, chat log or push.** The Mac records only
  `mobile_ask_answered` with the card kind, the answer kind and, for a code, its **length** (§11). The phone does
  not keep it after sending.

Permission prompts forwarded by `pane_prompt_ask_owner` retain the same phone limits as
`/v1/panes/{id}/prompt-answer`: no approval when the prompt top was unreadable, and no "always" /
"don't ask again" choice. A refused mobile ask answer returns HTTP 403 with the same
`{"error":{"code":"forbidden","message":"…"},"reason":"…"}` shape and keeps the card open.
Mac/owner UI and other owner channels keep their existing behavior.

### 10.10 Decision cards — S3

A decision with options; the owner taps one. Cards come from the `decisions` file of §10.8: any local program
appends one JSON line per card, and answers are appended to the same file.

Card line (written by a local program):

```json
{"id":"d4","title":"…","from":"<who asked>","options":[{"id":"a","label":"…"},{"id":"b","label":"…"}],"recommend":"a","createdAt":"…"}
```

- `id` and option ids: 1–40 of `[A-Za-z0-9_-]`. 1–8 options. `title` is cut at 500 characters, labels at 200,
  `from` at 80. A repeated card `id` is ignored. `recommend` is optional.

Answer line (appended by the Mac): `{"answer":"d4","option":"a","note":"…","ts":"…","by":"mobile"}`. The first
answer line for a card counts. Checking for an existing answer, posting the owner message and appending
the answer are serialized under the chat lock. If the owner message cannot be posted, no answer line
is appended and the card stays open.

Card object (what the phone receives): the card line plus `"recommend": null` when absent, and `"answer":"a"`
when answered (only with `status=all`).

Endpoints:

- `GET /v1/decisions?status=open|all` (read) → `{"decisions":[…]}`. Default `open` (unanswered only). At most the
  newest 50 cards. WebSocket topic `asks` (§7) carries the open ones too.
- `POST /v1/decisions/{id}/answer` (write, bio key): `{"option":"a","note":"optional"}` (only these keys; note up
  to 1000 characters) → `200 {"answered":true}`. The Mac appends the answer line and also posts an owner chat
  message so the controller sees it like any other message:

  ```
  [결정 d4] <title>
  → a. <label>
  메모: <note>
  ```

  An unknown or already answered card → `404 not_found`; an unknown option or malformed body → `400 bad_request`.

### 10.10a Controller avatar — S3

The controller can draw itself as a small vector picture. Each new model that runs the controller may add one
**generation**; older generations stay as they are. The Mac never draws a generation on its own. The phone shows
the current one next to controller messages and lists all of them under Settings ▸ 프로필.

**Storage on the Mac.** `~/.config/floaterm/avatars/gen-N.json` (folder 700, files 600), one file per generation,
`N` counting up from 1. A file is created once and never overwritten. The file holds
`{"gen":N,"modelID":"…","createdAt":"…","note":"…","shape":{…}}`. `modelID` is 1–100 characters of ASCII letters,
digits and `._:@/[]-`; `note` is up to 500 characters, no control characters other than newline. A generation is
added only through the controller's `avatar_save` tool (other panes are refused); `avatar_list` and `avatar_get`
read them.

**Drawing format (`shape`).** JSON, version 1:

```json
{"v":1,"viewBox":[0,0,64,64],
 "background":{"linear":{"x1":0,"y1":0,"x2":64,"y2":64,"stops":[{"offset":0,"color":"#203040"},{"offset":1,"color":"#405060"}]}},
 "elements":[
   {"type":"circle","cx":32,"cy":32,"r":24,"fill":"#FFCC88","stroke":{"color":"#000000","width":2}},
   {"type":"ellipse","cx":24,"cy":28,"rx":3,"ry":4,"fill":"#000000"},
   {"type":"roundrect","x":20,"y":40,"w":24,"h":6,"r":3,"fill":"#AA3344","opacity":0.8},
   {"type":"path","d":[["M",10,10],["L",20,10],["Q",25,5,30,10],["C",35,15,40,5,45,10],["Z"]],"fill":"#FFFFFF80"}]}
```

| Part | Rule |
|---|---|
| Top level | Keys `v` (must be `1`), `viewBox`, `elements`, optional `background`. Nothing else. |
| `viewBox` | `[0,0,w,h]`, `w` and `h` in 16–1024. |
| Elements | At most 256. `type` is one of `circle` (`cx cy r`), `ellipse` (`cx cy rx ry`), `rect` (`x y w h`), `roundrect` (`x y w h r`), `path` (`d`). Each also may have `fill`, `stroke`, `opacity`, and must have a `fill` or a `stroke`. |
| `path.d` | Non-empty list of commands, at most 512 per path and 4096 in the whole drawing. Commands: `["M",x,y]`, `["L",x,y]`, `["Q",x1,y1,x,y]`, `["C",x1,y1,x2,y2,x,y]`, `["Z"]`. The first must be `M`. No arcs or other letters. |
| Paint (`fill`, `background`) | A color `#RRGGBB` or `#RRGGBBAA`, or `{"linear":{"x1","y1","x2","y2","stops":[{"offset","color"}]}}` with 2–8 stops. |
| `stroke` | `{"color":"#…","width":N}`, width clamped to 0–64. |
| `opacity` | Clamped to 0–1. |
| Numbers | Finite JSON numbers only (booleans and strings are refused). Coordinates are clamped to the view box, sizes to its larger side, a rounded corner to half the smaller side. |
| Size | The encoded drawing is at most 64 KiB. |
| Forbidden | Unknown keys anywhere, text, images, links, scripts, filters. |

**Validation.** The same strict check runs on save (`avatar_save` refuses the drawing and says why), on every
load from disk on the Mac (a file that fails is skipped and never drawn), and on the phone for every drawing it
receives (a drawing that fails is shown as a plain placeholder). After the check a drawing is stored in its
canonical form (clamped numbers, upper-case colors). Both apps draw it the same way (SwiftUI `Canvas`, scaled to
fit and centered).

**Endpoint.**

- `GET /v1/avatar` (read) →

  ```json
  {"current":{"gen":2,"modelID":"…","createdAt":"…","note":"…","summary":{"elements":6,"pathCommands":2,"bytes":812,"viewBox":[0,0,64,64]},"shape":{…}},
   "generations":[{"gen":2,…,"shape":{…}},{"gen":1,…,"shape":null}]}
  ```

  `current` is the newest generation with its drawing, or `null` when there is none. `generations` lists all of
  them, newest first; drawings are included while their total stays under 160 KiB, older ones come with
  `"shape": null` (fetch them one by one).
- `GET /v1/avatar?gen=N` (read) → `{"generation":{…with shape…}}`, or `404 not_found`. A malformed `gen` →
  `400 bad_request`.

### 10.10b `GET /v1/practice?session=<role>&limit=<n>` — S3b

The practice page for one session role: its stage, how many records the next stage still needs, and the
newest records. The phone can only read it; there is no write endpoint.

- Grade: **read** (sign key `n`). Every check of §5 applies (device, node, session, ts, signature, nonce,
  seq, rate). A missing signature, a bad signature or an expired session is refused before the store is
  read. The answer is sealed m2c like every other read endpoint.
- Query:
  - `session` (required): a role name (letters, digits, `-`, `_`, `.`, starting with a letter or digit,
    at most 40 characters). Anything else → `400 bad_request`.
  - `limit` (optional): decimal, default **20**, clamped to **1…100**. Non-decimal → `400 bad_request`.
- `200` body:

```json
{
  "stage": 2,
  "stageName": "익힘",
  "nextAt": 41,
  "records": [
    {
      "id": "p0a1b2c3d4e5f",
      "ts": "2027-01-15T09:00:00Z",
      "kind": "done",
      "title": "split the parser",
      "evidence": [{"type": "todo", "ref": "AB12CD34-0000-4000-8000-000000000001"},
                   {"type": "commit", "ref": "deadbee"}],
      "session": "worker-a"
    }
  ]
}
```

  - `stage`: 1…5. It never drops: the Mac keeps the highest stage reached.
  - `stageName`: 입문 / 익힘 / 다짐 / 깊어짐 / 두루.
  - `nextAt`: how many more counted records the next stage needs, i.e. what the app shows as
    「다음 단계까지 N건」. `null` at stage 5. No score and no other roles are sent (no ranking).
  - `records`: newest first. `title` is masked again on the way out (secret-registry scrub, then
    FloatRedact). Refs are full; the app shortens them for display (`todo:` + 8, `commit:` + 7).
  - An unknown role is not an error: stage 1, `nextAt` 20, no records.
- Stage thresholds (Mac config `practice.json`, defaults): 0 / 20 / 80 / 250 / 600. Score = `done` +
  `fix` + `insight` records, plus each `mistake` that a `fix` shares an evidence ref with; an unfixed
  mistake counts 0.

#### Record schema (stored and collected)

| key | type | rule |
|---|---|---|
| `id` | string | `p` + 12 lowercase hex, derived from session, kind and evidence (stored records only) |
| `ts` | string | RFC 3339 UTC |
| `kind` | string | `done` \| `mistake` \| `fix` \| `insight` |
| `title` | string | 1…120 characters, masked before it is written |
| `evidence` | array | 1…8 of `{type, ref}`; `todo` (8–64 letters/digits/`-`), `commit` (7–40 hex), `mem` (1–12 digits), `reward` (reward-ledger entry, 1–64 of letters/digits/`._:-`, collectors only) |
| `session` | string | role, as above |

No other keys. A record with no evidence is refused. Dedupe: a record whose kind already has a stored
record sharing any `(type, ref)` is skipped (so `done` counts once per evidence ref; the same evidence
under another kind is allowed).

#### Avatar generation fields (added in S3b)

Generation objects (`GET /v1/avatar` `current`, `generations[]`, `generation`) may carry:

- `stage` (integer 1…5): the controller's practice stage when the generation was drawn.
- `practiceRefs` (array of at most **10** distinct practice record ids, `p` + 12 hex): the records the
  generation drew on.

Both are absent on older generations. The validator refuses other values; the existing limits (256
elements, 64 KiB shape, strict keys) are unchanged.

### 10.11 Dashboard — S5

Both endpoints are **read** grade, signed and sealed under §6. They never write settings or data.

- `GET /v1/dashboard` → `{"cards":[{"key":"example","title":"Example","updatedAt":"…"}]}`.
  Lists built-ins (`accounts`, `todos`, `hosts`) first, then collector keys in lexical order.
  The list resolves each card through the same cache as the detail route. An error entry is
  `{"key":"example","error":"collector_failed"}` (no title or timestamp).
- `GET /v1/dashboard/{key}` → a full card, or the same error entry (HTTP 200):

```json
{"key":"example","title":"Example","rows":[{"label":"items","today":12,"yesterday":9,"d7":70,"total":900}],
 "now":3,"note":null,"updatedAt":"2026-01-31T12:00:00Z"}
```

The phone reads the list, then fetches each successful card's detail. It shows each table, an optional
`now` badge, note, timestamp and fixed error text. Loading on appear and pull-to-refresh use the same
10-minute cache; refresh does not bypass it. Different collector keys are collected independently
on a cold list, so their deadlines do not add up. Dashboard HTTP reads allow 35 seconds on the phone;
other endpoints keep their existing timeout.

**Collectors.** Only executables directly inside `~/.config/floaterm/dashboard.d/` are discovered.
The directory must be owner-owned, not a symlink, and mode 700; otherwise only built-ins are listed.
In that case the list response includes `"collectorsDisabled":"folder_not_private"` (absent when private).
The Mac logs that fixed reason once on entering the disabled state, without logging the path. The phone
shows 「수집기 폴더 권한을 700으로 해 줘」 above the built-in cards.
Entries use the practice/list runner's existing safety checks: owner-owned regular executable files,
no group/other write bits. Symlinks inside `dashboard.d` remain supported, including links to another
folder, when the resolved target passes those file checks and its parent is owner-owned, non-symlink,
mode 700. The original entry and directory are checked again immediately before spawning.
Regular files and symlinks to regular executable files are accepted; directories, non-executables,
broken links and invalid names are ignored. Key = file name without its final extension, matching
`[a-z0-9_-]{1,32}`. Built-in keys are reserved. If multiple entries have the same key, the first
executable in lexical filename order wins.

Run directly, with no arguments or shell, empty stdin, discarded stderr, a 25-second deadline and
256 KiB stdout cap. Timeout or overflow kills the entire process group. Failures never return or log
collector stdout/stderr. Error codes: `collector_failed` (launch/nonzero/signal), `timeout`,
`invalid_output` (oversize, invalid JSON or contract violation). Successes and errors are cached for
10 minutes from completion per key; simultaneous requests for a key share one run. Unknown valid key
→ `404 not_found`; malformed key → `400 bad_request`.

**Output contract.** A JSON object with exactly `key`, `title`, `rows`, `now`, `note`, optionally
`updatedAt`; no unknown fields. `key` must equal the discovered key. `title`: 1–80 characters.
`rows`: 0–100 objects, each with exactly `label` (1–80 characters), `today`, `yesterday`, `d7`, `total`.
All numeric fields, including `now`, are finite JSON numbers or `null` (never booleans/strings).
`note`: `null` or up to 1000 characters. Text rejects control characters except newline.
Optional collector `updatedAt` must be an ISO 8601 timestamp of at most 32 characters; the Mac always
replaces it with its own UTC completion timestamp. A list too large for the response limit answers
`413 too_large`.

**Built-ins.** Reuse the app's existing local data; no additional network request:

- `accounts`: one row per account using the app's display name, `today` = remaining 5h quota %, `d7` =
  remaining 7d quota %. Other columns are null. Reset times appear in the note, with display names.
  Labels and reset-note names pass through the mobile text redactor; names containing `@` become
  `Account N`. No emails, credentials or tokens are sent.
- `todos`: `open` (all unfinished), `blocked` (subset), `stale` (unfinished and last updated more than
  72 hours ago); each count is in `today`. Other columns are null.
- `hosts`: one row per configured host, `today` = last observed alive state (1/0), or null before an
  existing host check has run. Dashboard never triggers SSH or Tailscale checks. A `peers` row contains
  the paired-peer count. Labels pass through the mobile text redactor; names containing `@` become
  `Host N`. Other columns are null.

**Install the fake example** (run from the repository root):

```sh
mkdir -p ~/.config/floaterm/dashboard.d
chmod 700 ~/.config/floaterm/dashboard.d
cp docs/floaterm/examples/dashboard.d/example.sh ~/.config/floaterm/dashboard.d/example.sh
chmod +x ~/.config/floaterm/dashboard.d/example.sh
```

Or symlink the executable example from an owner-owned mode-700 source folder using an absolute
source path. Keep the filename `example.sh`
so its key matches the JSON. This example contains only invented labels and fake values.

### 10.12 Settings — S6

`GET /v1/settings`:

```json
{"schemaVersion":1,"revision":12,"groups":[{"id":"terminal","title":"Terminal","items":[
  {"key":"scrollbackLines","type":"int","value":10000,"range":[0,1000000],"writable":true},
  {"key":"fontSize","type":"enum","value":"default","options":["default","8","9","10","11","12","13","14","15","16","17","18","19","20","21","22","23","24","25","26","27","28","29","30","31","32","33","34","35","36"],"writable":true}]},
  {"id":"status","title":"맥 상태","items":[{"key":"accountsSignedIn","type":"int","value":3,"writable":false}]}]}
```

Both routes use §6 signing and sealing. GET is **read** grade; PATCH is **write** grade and requires the
bio key (`X-FT-Key: b`), just like pane commands. A sign-key PATCH is refused before providers are read.

`type`: `bool`, `int`, `string`, `enum` (string value with string `options`). `range`, when present, is
an inclusive `[minimum,maximum]`. Values have exactly the declared type (JSON booleans are not integers).
Unknown future item types are ignored by the phone. Public groups and stable keys:

| Group | Keys | Writable |
|---|---|---|
| `terminal` | `scrollbackLines` (0…1000000), `scrollbackMegabytes` (0…1000), `showPaneHeader`, `fontSize`, `fontFamily`, `hangulFontFamily`, `autoCompact`, `autoCompactThreshold` (50…95), `autoCompactExclude` | Yes, through `FloatSettingsStore.save`, including the Mac UI's config reload |
| `assistant` | `assistant.login`, `assistant.signup`, `assistant.purchase`, `assistant.send`, `assistant.post`, `assistant.organize`, `assistant.call`, `assistant.delete` | No; the public build only has a reader. Options: `ask`, `auto`, `off` |
| `status` | `accountsSignedIn`, `cloudRegistered`, `ownerBotRegistered`, `peersCount`, `hostsCount`, `presetsCount` | No |

`fontSize` uses `"default"` for the existing unset/Ghostty default, or `"8"`…`"36"`. Empty `fontFamily`
restores the existing default; empty `hangulFontFamily` disables the existing map. `autoCompactExclude` uses
the Mac UI's comma-separated representation and parsing. No setting defaults or meanings change.
Font names use the Mac config's existing validation; strings are at most 4000 characters without control
characters or Unicode newline/paragraph separators (including U+2028 and U+2029). String snapshots are
scrubbed through the secret registry and FloatRedact; text containing
path separators or `@` is masked entirely. Masked text is never automatically written back by the phone.
Revision hashes cover the original snapshot so changes to masked text still advance the revision.

Status contains **only** aggregate integers and booleans. `cloudRegistered` means at least one profile has
the existing GitHub-connection marker file (checked by existence only). `ownerBotRegistered` reflects the
existing built-in bot's connected state. No credential store is queried by these providers. No emails,
tokens, keys, paths, account identities or host names are sent. Claude permission/approval settings are absent.

`PATCH /v1/settings` requires exactly
`{"ifMatch":12,"changes":{"scrollbackLines":20000}}` (1…32 distinct change keys).
`ifMatch` is a nonnegative JSON integer inside the sealed, signed body. An optional decimal
`If-Match: <revision>` header is accepted only if it equals the body revision; a mismatch is 400.
Header-only requests are rejected. Every key must exist, be writable, and match
its type, range, options and provider validation. All providers prepare their changes before any apply;
an invalid/read-only/unknown key rejects the entire batch with the existing `400 bad_request` body.
Missing/malformed body `ifMatch` or a malformed header is also 400. A stale revision returns HTTP 409 with
`{"error":{"code":"conflict","message":"changed meanwhile"},"latest":{…full GET body…}}`, without applying
anything. Success is `200 {"revision":13}`. A successful PATCH advances the revision once, even for a no-op
batch. Store or revision-file failures return 500; already committed providers are rolled back.

The counter and snapshot hash persist privately in `mobile-settings.json` next to `mobile-devices.json`
(file 600, directory 700); no setting values are stored there. Unchanged snapshots keep their revision,
including after a restart. Mac terminal saves signal through `FloatSettingsStore.didSave`. Sources without
a signal (assistant file and status sources) are compared on GET and at most once per second across all WebSocket sessions. A difference
advances the counter once. Every session receives unsolicited `settings_changed` with the current revision
on its first tick and whenever that revision changes, even without topic subscriptions; the phone fetches
the schema again. Disconnected phones fetch the current schema on opening Settings.
An existing unreadable or corrupt revision file fails closed with 500 rather than resetting the counter.

The phone batches edits into one frozen confirmation sheet and only then signs the PATCH with the bio key
(Face ID). On 409 it replaces its displayed settings with `latest`, clears the refused edits, and shows
「맥에서 바뀌었어, 다시 확인해 줘」. It does not automatically retry against the new revision. Phone-only
connection and profile sections remain local. In DEBUG builds only, `-fake` and the existing `-FakeData YES`
use made-up schema data; release builds ignore both.

**Providers.** `FloatMobileSettingsGroup` supplies an ID, title, items snapshot, pure prepare/validation
closure returning commit/rollback closures, and optional existing save notifications. Live operations are
serialized on the main thread with Mac UI saves. Other builds may register extra groups through
`FloatMobileEnvironment.settingsGroups` (or the registry's `register`) without changing server routes.
Providers must use their existing save paths, leave their store unchanged on a failed commit, restore the
captured state on rollback, and only expose allowlisted non-secret values. Auto-switch/auto-control groups
are not part of this public build, and no stand-ins are created.

### 10.13 Devices — S9

`GET /v1/devices` → `{"devices":[{"id":"<hex16>","name":"Phone","pairedAt":"…","expiresAt":"…","lastSeen":"…","self":true}]}`.
`DELETE /v1/devices/{id}` (write, S8): only the calling device itself (to unpair from the phone), returning `200 {}`. It removes the push registration too.
The read response includes all entries in the existing paired-device store, including expired entries,
with exactly `id`, `name`, `pairedAt`, `expiresAt`, `lastSeen`, and `self` per device. `id` is the existing
16 lowercase hex device ID; no keys, node keys, IP addresses, or tailnet names are exposed as fields.
`name` passes through the mobile text redactor. Dates are ISO 8601 strings; `lastSeen` is `null` until
seen since this server started. Existing authenticated session/HTTP/WebSocket activity updates it in
memory only, with no additional device-file writes. `self` identifies the requesting phone.

The phone's Settings ▸ 기기 lists devices and marks this phone. “이 폰 연결 해제” uses the existing
Face ID write confirmation, clears the local pairing and keys only after authenticated success, and
returns to pairing. Other devices are read-only with “다른 기기 해제는 Mac에서”.
Revoking other devices is done on the Mac.

### 10.14 Push and alert levels — S8

`POST /v1/push/register` (write): `{"token":"<hex APNs token>","env":"production|sandbox","preview":false}` → `200 {}`.
The token is 64–200 lowercase hex characters (whole bytes); `preview` must be a JSON boolean and `env`
one of the two values shown. Invalid registration returns 400. Registration remains available when sending
is disabled. One registration per paired device persists in `mobile-push-devices.json`, file 600/directory
700, beside `mobile-devices.json`, through the same private-file writer. Mac revoke and signed self-unpair
remove it; expired devices are never push targets. A late APNs failure cannot remove a newer registration.

The Mac sends pushes straight to APNs. Levels:

| Level | APNs | Used for |
|---|---|---|
| `normal` | `interruption-level: active` (or `passive` for quiet info) | Chat replies, finished work |
| `urgent` | `interruption-level: time-sensitive` (needs the Time Sensitive entitlement) | Owner-action requests, decision cards, crashed panes |

The payload is only `{"aps":{"alert":{"body":"1 new message"},"interruption-level":"active",
"sound":"default"},"kind":"chat|ask|decision|pane|alert","id":"…","level":"normal|urgent"}`.
An `alert` (§10.18) is urgent when critical, otherwise passive.
A remote controller chat push (§10.8a) also carries `"host":"<name>"`; tapping it opens that computer's chat.
Normal uses `active`, urgent uses `time-sensitive`; finished-work information uses `passive` with no sound.
Text stays "1 new message" unless that device opted into previews. Preview text is redacted before cutting
to 120 characters; ask cards always use the fixed text because a title may contain a one-time code.
No code answer, key, JWT or device token appears in logs, events or push content.

The Mac watches controller chat replies (normal), newly observed ask/decision cards (urgent),
`claude_exited` with `unexpected:true` (urgent), and the existing `turn_done` event (normal/passive).
The utility-queue watcher works without WebSocket subscribers and starts at the current feed end;
existing cards/chat at startup are not pushed again. Phone-created items (`source:app`) are excluded.
At most one push per kind, per 10 seconds, per device is sent. Each host chat has its own limit. APNs HTTP/2 requests time out after 10 s.
A 410 or 400 `BadDeviceToken` removes that registration. Diagnostics record only `kind`, `level`, `status`.

**Local sender configuration.** Pushes are **off without** a safe owner-only local file
`~/.config/floaterm/mobile-push.json`. It is never sent to the phone. Example (placeholders only):

```json
{"keyPath":"/ABSOLUTE/PRIVATE/PATH/AuthKey.p8","keyID":"EXAMPLEKEYID","teamID":"EXAMPLETEAMID","topic":"com.example.floatermremote"}
```

Keep this file and the `.p8` owned by the current user, mode 600 (no group/other access).
Symlink files, unsafe permissions, missing configuration or an unreadable key disable sending with
one fixed-reason log line. No key contents, paths, JWTs or APNs tokens are logged. The sender signs ES256
provider JWTs locally, retaining a JWT for less than 50 minutes, and runs away from the main thread.
The topic must match the locally signed app's bundle identifier. The public project uses placeholders;
local signing supplies actual identifiers. Debug uses the APNs sandbox, Release production.

On the phone, Settings ▸ 알림 requests permission only after pairing, once through the OS permission
flow. Existing permission is restored after connecting. Tokens register with the bio key only when the
token, target Mac, APNs environment or phone-local 알림 미리보기 toggle changes; only a successful
registration digest is persisted locally. Failed registrations can be retried from Settings.
Tapping chat/ask/decision opens 대화 and the matching item; pane notifications open 화면으로 보기; alert
notifications open the 알림 tab.
The project includes APNs and Time Sensitive entitlements, with no background mode.
If an urgent item stays unanswered, further behavior is local Mac configuration, outside this protocol.

### 10.15 3D office page — S11

The phone shows a 3D office web page built from a snapshot the Mac serves, and sends commands from it. The page
opens from the 「메타버스」 tab and from 대시보드 ▸ 「3D 사무실」.

**Data source.** An external collector writes two files into the office folder (see *Connecting a collector*
below). The Mac never runs the collector itself.

- `office.json`: a JSON object with `generatedAt`, `schema` (the iOS page also accepts `schemaVersion`), `offices`
  and quests. At most 192 KiB. The collector must scrub all phone-visible fields before writing the file, including
  secrets, personal data and private identifiers. The Mac validates the file and seals its payload without a further
  scrub. Keep raw collector data and pane mappings out of `office.json`.
- `agent-map.json`: `{"generatedAt":"<same as office.json>","agents":{"mac-xxxxxxxx":"<paneID>"}}`.
  **Private: never sent to the phone.**

Both files must be regular files (a symlink at the path is refused), mode exactly 600 and owned by the current
user. The Mac opens them with `O_NOFOLLOW` and checks the open descriptor.

#### Connecting a collector

A collector is any program you run (for example from launchd) that describes your panes as offices. FloaTerm
ships none; without one the office page stays empty.

1. Write `office.json` and `agent-map.json` into `~/Library/Application Support/FloatTerm/office/`. The
   environment variable `FLOATTERM_OFFICE_DIR` overrides the folder in debug builds only; release builds never
   read it.
2. Make both regular files (no symlinks), owned by your user, mode `0600` (`chmod 600`). Write each to a temporary
   file in the same folder and rename it into place so the Mac never reads half a file.
3. `office.json` is one JSON object: `"schema": 1`, `"generatedAt"` (ISO 8601 date-time, e.g.
   `2026-12-17T10:00:00Z`) and `"offices"`, an array of rooms, each with an `id` and an `agents` array. Each agent
   has an `id` of the form `mac-` plus 8 lowercase hex digits, and display fields such as `name`, `session` or
   `role`. A room with `"id":"mini"` holds agents on a registered remote Mac (see order/todo below).
4. `agent-map.json` maps each local agent `id` to a live pane ID, and its `generatedAt` must be exactly the same
   string as the `office.json` it belongs to. Write both on each pass.
5. Rewrite both files about every 30 seconds. Acts built from an office more than 10 minutes old are refused as
   `stale`.

Until `office.json` exists, `GET /v1/office` answers `404 {"error":{"code":"not_connected"}}` and the phone
shows 「수집기를 연결하면 사무실이 보여요」 with a link to this section.

**`GET /v1/office`** (read) → `200` with the bytes of `office.json` sealed as they are (not re-serialized),
with one exception: the Mac may add a top-level **`resources`** key. It inserts
`,"resources":{…}` just before office.json's closing `}`, so every byte before that brace stays the same and
the answer is still one JSON object. An older phone ignores the key. Nothing is added when office.json already has a
`resources` key, is not a JSON object, or the source below is missing or unusable.

`resources` comes only from an optional local resource monitor's status file: the Mac setting
`officeResourceStatusFile` (a `~/` prefix is expanded), default
`~/Library/Application Support/FloatTerm/resource-status.json`. Read only: regular file, not a symlink, mode 600,
owned by this user, at most 64 KiB, a JSON object with `generated_at` and `modules`. A `generated_at` more than
10 minutes old or more than 1 minute ahead of the Mac's clock means nothing is added. Shape:

```json
"resources": {"generatedAt": "2026-12-18T10:17:00+00:00",
  "offices": {"mac": {"level": "severe", "severe": true, "cpu": 100, "mem": 46, "diskFreeGB": 7},
              "mini": {"level": "bad", "severe": false, "mem": 40, "diskFreeGB": 24},
              "win": {"level": "ok", "severe": false, "mem": 78, "diskFreeGB": 18}}}
```

Module → office: `disks`, `memory`, `load`, `swap`, `processes` → `mac`; `mini` → `mini`; `windows` → `win`. Any
other module is not an office's resource and is never sent. `level` is the worst check `state` of that office's
modules (`ok` < `bad` < `severe`); `severe` is `level == "severe"`. Optional whole numbers, each left out when the
source has no usable value: `cpu` = 1-minute load ÷ cores × 100, capped at 100 (mac only); `mem` = 100 − free
memory %; `diskFreeGB` = the lowest free space among that office's volumes, whole GB rounded down. Never sent: host
names, volume names or paths, process names, account keys, alert text or thresholds.

Errors carry only a code, never file text: `404 {"error":{"code":"not_connected"}}` (no `office.json` yet),
`{"error":{"code":"failed"}}` with `500` (unreadable, symlink, wrong mode or owner, not a JSON object) or
`{"error":{"code":"too_large"}}` with `413` (over 192 KiB). Read failures record `mobile_office_failed` with only
the response code in `code`.

**`POST /v1/office/act`** (write, bio key). Body (opened plaintext, at most 4 KiB):

```json
{"kind":"order","payload":{"agentId":"mac-0a1b2c3d","session":"build","text":"run the tests"},"generatedAt":"2026-12-17T10:00:00Z","clientId":"2c97f08a-3bc3-4012-86ba-b801ac393713"}
{"kind":"todo","payload":{"agentId":"mac-0a1b2c3d","session":"build","title":"Fix login"},"generatedAt":"2026-12-17T10:00:00Z","clientId":"4c97f08a-3bc3-4012-86ba-b801ac393713"}
{"kind":"decide","payload":{"id":"q7Hk2m","choice":"a","label":"지금 배포"},"generatedAt":"2026-12-17T10:00:00Z"}
{"kind":"withdraw","payload":{"id":"q7Hk2m"},"generatedAt":"2026-12-17T10:00:00Z"}
{"kind":"note","payload":{"id":"q7Hk2m","text":"내일 다시 보자"},"generatedAt":"2026-12-17T10:00:00Z"}
{"kind":"blocked_note","payload":{"id":"<to-do id>","text":"로그 먼저 봐줘"},"generatedAt":"2026-12-17T10:00:00Z"}
```

`generatedAt` (every kind) is the `generatedAt` of the `office.json` the phone's confirm sheet was built from, and
`label` (decide only) is the option label that sheet showed. The phone app adds both from the office it fetched
itself; the 3D page never supplies them (its own `act(kind, payload)` fields are unchanged, and extra keys from the
page are refused by the app). `generatedAt`: 1–40 characters, no control characters or outer spaces, ISO 8601
date-time (with or without fractional seconds). `label`: no control characters, then trimmed, 1–200 characters.
Missing or malformed → `invalid`. For `order` and `todo`, the app creates a `clientId` per confirmed action
and reuses it on retry. The Mac accepts 8–64 ASCII letters, digits or hyphens and remembers successful requests
by device, kind and ID for 10 minutes, subject to the sent-book capacity. An already delivered request returns
`200 {"ok":true,"duplicate":true}`. A concurrent retry while the original is in flight returns `409 denied`.
Older phones can omit `clientId`.

Answer: `200 {"ok":true}` (a note kept as a to-do adds `"held":true`) or `{"ok":false,"error":"<code>"}` with
`400 invalid`, `404 not_found`, `429 rate_limited`, `409 denied` (the pane gate refused), `409 stale` (see below) or
`500 failed`. Errors never echo request text. Remote office acts can also return `400 secret_like`,
`404 remote_host_unknown`, or `503 remote_unreachable`.

**`stale`.** Every kind: `generatedAt` more than 10 minutes before or more than 1 minute after the Mac's clock →
`stale`, and nothing runs (equality with the current `office.json` is not required; the collector rewrites it about
every 30 s). decide: see below. The phone shows the page `invalid` (the page's error list is unchanged) and tells the
owner natively 「사무실을 새로고침한 뒤 다시 해줘.」 with a reload action. For loads, the phone checks the snapshot
time and shape before rendering and offers a retry for connection, data and page failures.

| Kind | Checks | Then |
|---|---|---|
| `order` | `agentId` matches `^mac-[0-9a-f]{8}$`; `text` excludes controls and invisible formatting (including zero-width, bidi and tag scalars), then trimmed, 1–500 characters. `session` is display only, never used for routing. | `agentId` → paneID through `agent-map.json` (its `generatedAt` must equal `office.json`'s, else `not_found`; an unsafe map is `failed`); the pane must be in the live pane list, else `not_found`. Then the same path as `POST /v1/panes/{id}/send` (same gate and `mobile_send` event). |
| `todo` | As `order`, with `title` 1–200 characters (the to-do store's limit). | Same resolution, then the same to-do store path as `POST /v1/todos`, held by the pane's role, or its session when it has none. Records `mobile_todo_added`. |
| `decide` | `id` 1–8 of `[0-9A-Za-z-]`, not starting with `-`, matched exactly (never as a prefix); `choice` 1–30 characters, no control characters; `label` as above. | See below. |
| `withdraw` | `id` as decide. | The decision is closed with the fixed answer 「오너 취소(폰)」. |
| `note` | `id` as decide; `text` as order. | The text goes to the live pane of the session that filed the decision (the log's `session`: exactly one pane with that role, else exactly one with that session name), prefixed 「[오너 의견 · 결정 <id>]」, and the decision is closed with 「오너 의견으로 답함: <text>」. No such pane → the text is kept as a to-do for the controller, the decision stays open, and the answer carries `"held":true`. |
| `blocked_note` | `id` is a blocked to-do's id (36-character uppercase UUID, matched exactly); `text` as order. | The text goes to the live pane of the to-do's holder, prefixed 「[오너 의견 · 막힘 <id>]」. No live pane → kept as a to-do (for the controller when the holder is a session or nobody, else for the holder) with `"held":true`. The blocked to-do itself never changes. |

For acts on an agent in the collector's `mini` room, the Mac looks up the exact unique agent ID there. Its role
comes from the agent's `role`, `session` or `name`. The role must be registered to a remote macOS host in
`hosts.json` with its relay enabled (else `remote_host_unknown`; a room marked `"online":false` →
`remote_unreachable`). The Mac uses the same relay sender as an owner hub reply. A remote `todo` delivers an owner
message marked as a to-do for the remote role; a local `todo` creates a local store entry. Secret-shaped or
registry-scrubbed text is refused before relay delivery.

Unknown kinds, extra keys (including `label` on order/todo), non-string fields and bodies over 4 KiB are `invalid`.
`generatedAt` freshness is checked after parsing and before any pane, to-do or command step. At most **20 acts per
minute per device**; every attempt counts, refused ones too (`rate_limited`).

**decide, withdraw and note via an optional decision command.** These kinds need the Mac setting
`officeDecisionCommand`: the absolute path of a command (a `~/` prefix is expanded) that keeps decisions in a log.
Unset, empty or relative → decide, withdraw and note answer `not_found` and nothing is read or run. Open decisions
come from the log named by `officeDecisionLog`, default
`~/Library/Application Support/FloatTerm/office-decisions.jsonl` (regular file owned by this user with mode 0600,
opened with `O_NOFOLLOW`). Lines are replayed in order: `{"op":"add","id":…,"options":[…],"session":…}` sets or
replaces the decision (a later `add` reopens it and drops an earlier answer; `session` is optional);
`{"op":"resolve","id":…}` answers it only if it was already added; `{"op":"msg","id":…}` lines are kept for open
decisions. Malformed lines are skipped. Above 8 MiB, the app compacts the active log to the open decisions and
their `msg` lines and keeps one full archive named `<log>.1`. Unknown or answered id → `not_found`.

Options keep their original positions. Non-string, empty or control/format-character labels keep their slot
and cannot be chosen. `choice` is
read as a position letter first when it is one lowercase letter `a`–`z` (`a` = index 0 of the original array; it must
land on a kept option), otherwise as the exact label of exactly one kept option. An empty slot, an out-of-range
letter, a label shared by two kept options, no match, or a decision without options (free text) → `invalid`.
A matched label that is exactly `--` is also `invalid` (older argparse would drop it).

The matched log label must then match the act's `label` as the phone could see it: `full` = the log label trimmed
of surrounding spaces, `shown` = the first 30 Unicode code points of `full`, trimmed again (how the office page
shows an option); a non-empty `label` equal to `full` or `shown` matches. Anything else → `stale` (`409`), the
command does not run and no `decision_answered` is recorded. A label the collector masked (e.g. an email or path)
never matches and is always `stale`. The command gets the exact, untrimmed safe label.

The Mac then runs `<command> resolve -- <id> <answer>` directly (absolute path, fixed argv, no shell, inherited
environment, output discarded). After 10 seconds the app sends SIGTERM, then SIGKILL if the process is still
running two seconds later. The `--` ends the command's options so values such as `-h` stay positional. A non-zero
exit or timeout → `failed`. The app holds one in-process lock while it replays the log once, checks the answer and
runs the command. The command is not assumed to share that lock, so its own writes can race with the app's resolve
or compaction; compaction checks for outside writes before replacement and the archive retains the old inode. On
success the Mac records `decision_answered` with `id`, `source` = `phone-3d` and `choice` (the scrubbed label,
capped at 200 Unicode scalars, or the fixed withdraw or note answer, never the note text).

Every act, accepted or refused, records one `mobile_office_act` event (§11).

### 10.16 Mini apps — S12

The phone's 대시보드 「미니앱」 section opens bundled pages full screen (like §10.15): `floaterm-mini://<app>/index.html`
served from the app bundle by a custom scheme handler, never from the web or file://. Every page carries the CSP
`default-src 'self' floaterm-mini:`. The web view uses a non-persistent store, refuses subframes, new windows and any
navigation outside its own `floaterm-mini://<app>/`. A page asks for data with `window.__floatHost.get(name, args)`;
the app accepts only `accounts` (no args) on the accounts page, and then sends the signed read itself with the sign
key. There is no other bridge name and no write.

The route is **read** grade, counts against the per-device per-minute limit (§9) like every signed request, and
answers from data the Mac already holds: no collector runs and no network call at request time.

**`GET /v1/mini/accounts`** — no query (any query → `400 bad_request`). Source: the Mac's live accounts list (the
same rows as the dashboard accounts card) and `panes_list`, most remaining first (5-hour %, else weekly %; ties keep
the source order).

```json
{"accounts":[{"name":"기본","remaining5h":90,"remaining7d":55,"reset5h":"12/18(금) 19시","reset7d":"12/24(목) 9시",
              "panes":["build"]}],
 "updatedAt":"2026-12-19T10:00:00Z"}
```

`name` is the login's nickname (the default login → 「기본」) through the secret scrub; a nickname with `@` or `/`
becomes 「계정 N」. `reset5h` / `reset7d` are KST display text (`null` when unknown; `reset5h` is `null` when the
5-hour % is). `panes` are the role, session name or title of the panes on that login, at most 20 (scrubbed; a name
with `@` or `/`, or a pane with none of the three, is 「이름 없음」). Never sent: email, token, key or config path,
profile or pane id, cwd. Errors are the fixed §8 bodies; they never echo the query.

Every successful read records `mobile_mini_read` (§11).

### 10.17 Rooms

The phone's 「대화」 tab lists rooms: 컨트롤러 (the §10.8 chat), 알림 (§10.18) and 세션끼리 (the message hub, read
only). The group room comes later.

**`GET /v1/rooms`** (read, no query):

```json
{"rooms":[{"id":"sessions","title":"세션끼리","lastTs":"2027-01-15T08:00:30.000Z","preview":"…","lastID":"0f3a9c2b7d1e4a65"},
          {"id":"controller","title":"컨트롤러","lastTs":"2027-01-15T08:00:20.000Z","preview":"…","lastID":"<chat id>"},
          {"id":"alerts","title":"알림","lastTs":null,"preview":null,"lastID":null}]}
```

- One row per room: `controller` (last chat message), `alerts` (last alert row; its title is the preview) and
  `sessions` (newest hub line whose `via` is `pane`, `peer` or `remote`; `chat` lines belong to 컨트롤러). A room
  with nothing in it yet has `lastTs`, `preview` and `lastID` null, and is sorted last.
- Sorted by `lastTs`, newest first; equal times keep the order controller, group, alerts, sessions.
- `preview` is masked (the secret registry, FloatRedact, then the internal-address set below) and cut to 80
  characters, line breaks as spaces.
- `lastID` is the room's own id: the chat message id, the alert id, or the hub row id (16 hex characters of
  sha256 over `inode|ts|from|to|offset`, §10.17a). Never a file offset, inode or path.
- The alerts room is always listed: on a Mac without the alerts store its `lastTs`, `preview` and `lastID` are
  null (never another room's values or a default text). Only the group room is left out while it does not exist.
- Reading the list records no event. An old Mac answers `404`: the phone builds the list itself from chat and
  alerts.

**Internal-address set** (`FloatMobileText.redactInternal`, shared with the alerts store): IPv4 addresses (exactly
four parts, each 0–255), IPv6 addresses (two or more colons, hex only, with `::`, a hex letter or all eight
groups), email addresses, host names ending `.ts.net`, `.local`, `.lan`, `.internal` or `.home.arpa`,
`localhost:<port>` and `127.0.0.1:<port>` URLs, and home paths (`/Users/<name>/` becomes `~/`). Bytes that are not
valid UTF-8 become U+FFFD first.

### 10.17a 세션끼리 room

The message hub (`messages.jsonl` and `.1`), read only. One reader (FloatHubReader) serves this route, the `hub`
WebSocket topic, `GET /v1/hub` and the room list.

**Files.** Each file is opened without following a link (O_NOFOLLOW) and fstat'ed: it must be a regular file,
owned by the Mac user, mode 0600. A missing file reads as empty. An unsafe current file → `500
{"error":{"code":"hub_file_unsafe"}}` with no rows; an unsafe `.1` alone → the current file's rows plus
`"code":"hub_file_unsafe"`. `code` is always that fixed string, never a path or a uid. Rotation renames the
current file to `.1` (same inode).

**`GET /v1/rooms/sessions?cursor=<c>|before=<c>&limit=N`** (read):

```json
{"messages":[{"id":"0f3a9c2b7d1e4a65","ts":"2027-01-15T08:00:30.000Z","from":"worker","to":"control-room",
              "text":"…","via":"pane"}],
 "more":false,"cursor":"<inode>:<offset>","before":"<inode>:<offset>"}
```

- Only rows whose `via` is `pane`, `peer` or `remote`; `chat` and `group` lines are never returned.
- `from`, `to` and `text` are masked again on read (the secret registry, FloatRedact, the §10.17 internal-address
  set). `text` ≤ 2000 characters (a cut row has `"truncated":true`), names ≤ 80.
- Messages are oldest first. `limit` 1–100 (default 50); the encoded answer is at most 200 KiB.
- No query: the newest `limit` rows. `before=<c>`: the rows just before that position (older pages; the oldest
  rows are cut by the size cap, `more` says older rows remain). `cursor=<c>`: the rows after that position (newest
  are cut by the size cap and come next time, `more` true).
- `cursor` in the answer is where to continue forward (the hub's end when nothing is left, so bad and hidden
  lines are passed over); `before` is the oldest row shown, for the next older page. A cursor is opaque to the
  phone: `<inode>:<offset>` of one hub file. A cursor from before a rotation still works (its inode is now `.1`); a
  cursor naming a file no longer held starts from the oldest row held (`cursor`) or is past every row (`before`).
- A negative, non-decimal or malformed cursor, an offset past its file's size, or both `cursor` and `before` →
  `400`. POST, PUT and DELETE → `404`.
- A truncated line or bad JSON is skipped; the position still moves past it.
- `id` = first 16 hex characters of sha256(`inode|ts|from|to|offset`). A row keeps its id through rotation; the
  same line in the two files gets two ids.
- Reading records no event.

**WebSocket topic `hub`**: `{"t":"sub","topic":"hub","cursor":"…"}`; without a cursor it starts at the hub's end.
Once a second the Mac fstat's the current file and reads only when its inode or size changed (or the last read
left rows over); at most 50 rows per check, oldest first, each `{"t":"hub","cursor":"…","message":{…}}` with the
cursor just after that row. An unsafe file sends nothing until it changes; a malformed cursor answers `bad_request`.

**Incoming peer messages.** A peer message gets one hub line only after both peer checks pass (FloatPeerGuard,
then check 1); a refused one is never written. It is written through the hub log's own append, `from` =
`peer:<our local alias for that peer>` (never a name the peer sent), `to` = the controller, `via` = `peer`, title
and body masked as for a sent line.

### 10.18 Alerts (알림)

Automated owner alerts live in their own store (`alerts.jsonl`, never the chat). They are posted only through the
local API (`alert_post`, scope `alerts:write`); the phone reads and acks them.

- **`GET /v1/alerts?cursor=<c>&limit=N`** (read): `{"alerts":[{id,ts,kind,severity,title,body,count[,dedupKey]
  [,source]}],"cursor":"<c>"}`, oldest first, rows written after the decimal byte `cursor` (from the start without
  one), `limit` 1–200 (default 200), about 200 KiB at most. A repeat inside the dedup window comes again with its new
  `count`. `kind` is one of `resource`, `server`, `deadman`, `codex`, `engine`, `app`; `severity` one of `info`,
  `warn`, `critical`. A malformed cursor or limit → `400`; a Mac without the store → `503 unavailable`.
- **`POST /v1/alerts/ack {"upTo":"<id>"}`** (chat): the phone has shown everything up to that id; only moves
  forward. An unknown id → `404`.
- **WebSocket topic `alerts`**: `{"t":"sub","topic":"alerts","cursor":"…"}`; without a cursor it starts at the end
  of the store. Checked once a second, at most 50 rows per check: `{"t":"alert","cursor":"…","alert":{…}}`.
- Titles, bodies and sources are masked when stored: FloatRedact, then the internal-address set of §10.17
  (`[REDACTED]` is the stored mask). Events never carry alert text.

## 11. Events the Mac records

All as `mobile_*` in the Mac's event feed, by `mobile:<id8>`, with sizes only (never bodies, codes,
keys or terminal text): `mobile_invite`, `mobile_pair_pending`, `mobile_pair_locked`,
`mobile_invite_discarded`, `mobile_pair_failed`, `mobile_paired`, `mobile_revoked`, `mobile_session`,
`mobile_denied` (route, fixed reason code, optional paneID; authentication refusals also keep code/by), `mobile_ws_open`, `mobile_ws_close`, and one event per write:

| Event | Fields | Status |
|---|---|---|
| `mobile_chat_message` | `by`, `length` (characters of the text). Only for a new message, not for a repeated `clientID`. | S3 |
| `mobile_ask_answered` | `by`, `kind` (card kind), `answer` (`code`, `choice` or `cancel`), and `codeLength` for a code or `choice` for a button. **Never the code itself.** | S3 |
| `mobile_decision_answered` | `by`, `noteLength`. | S3 |
| `mobile_send` | `by`, `pane`, `length` (characters), `result` (`ok`, `busy`, `bad_request`, `not_found`, `failed`, `duplicate`). Never the text. | S4 |
| `mobile_prompt_answer` | `by`, `pane`, `choice`, `result` (`ok`, `conflict`, `forbidden`, `not_found`, …). | S4 |
| `mobile_resume` | `by`, `pane`, `result`. | S4 |
| `mobile_switch_account` | `by`, `pane`, `result`; `profileID` only when it is a validated existing profile. | S4 |
| `mobile_todo_added` | `by`, `titleLength`, only for a newly created item. No title or note. | S8 |
| `mobile_push` | `kind`, `level`, numeric APNs `status` only. | S8 |
| `mobile_settings_patch` | `by`, HTTP `result`; successful PATCHes also carry sorted changed `keys`. One event per PATCH reaching the settings handler, no values (including string values). | S6 |
| `mobile_office_failed` | `code` (the error code of the answer). One per failed office read after authentication. | S11 |
| `mobile_office_act` | `by`, `kind` (`order`, `todo`, `decide`, `withdraw`, `note`, `blocked_note` or `unknown`), `result` (`ok`, `held`, `duplicate` or the error code), and `target` (the checked `agentId`, decision id or to-do id) once the body parsed. One per act, accepted or refused. Never the text, title or choice. | S11 |
| `decision_answered` | `id`, `source` (`phone-3d`), `choice` (the scrubbed, capped option label or a fixed outcome for withdraw and note). Only after the decision command succeeded. | S11 |
| `mobile_mini_read` | `route` (`accounts`). Never values or numbers. A refused query records nothing. | S12 |

Phone ask-card and prompt refusals record exactly one `mobile_denied` event containing only route,
a fixed reason code and optional paneID, never labels, answer text or values. Other refused mobile
writes that have no existing write audit also record `mobile_denied`.

Reading the chat, asks, decisions or the avatar records nothing. Chat text lives only in the inbox and chat log
files of §10.8. A code or CAPTCHA answer from the phone is not written to the inbox, the chat log, the event
feed, any log line or a push.

Practice events (S3b):

| type | fields sent to the phone | when |
|---|---|---|
| `practice_added` | `session`, `kind`, `id` | a session stored a record with `practice_add` |
| `practice_stage_up` | `session`, `stage`, `stageName` | a role reached a higher stage (tool or collector) |

`practice_rejected` is also recorded on the Mac (field `session`) but is not allowlisted, so the phone gets
only `ts`, `type`, `paneID` and `sessionName` for it.

## 12. Revoking

On the Mac (Settings ▸ 모바일): 「끊기」 per device, or 「모든 기기 끊기」. The device is removed from
`~/.config/floaterm/mobile-devices.json` (mode 600), its sessions are dropped and any open connection
(including the WebSocket) is closed at once. The phone sees `401 unknown_device` (or `410 device_expired`)
and shows 「다시 연결 필요」. That answer is plain JSON and unauthenticated, so the phone deletes its keys
and pairing only when the user confirms, never on its own.

On the phone, a 2xx answer to a signed request is accepted only sealed (`application/octet-stream`,
`X-FT-Seq` equal to the request's, opens with km2c); a plain 2xx is treated as a different Mac. Responses
with a `Content-Length` that is not plain digits or is over 256 KiB (the largest message, §7) are refused.

## 13. Test vectors

Inputs (fake, for tests only). P-256 keys are given as public keys only, because ECDSA signatures are
randomized; X25519 private keys are given so both sides can be recomputed.

```
code         K7P2-QX9M   (normalized K7P2QX9M)
sign         BDI1LzpbJ91HNnnpCnuA5SlqfmXxcmR3seV2HDykp19Ulp04QgiMqDta0JWfjrIBSXWYanxW0NOcfVCnsxaWG40=
bio          BNaDrThfxSJwICArnGn2O4C+E1oA7rMgWg5BCsjligQj/UPzmk8P+9YHnzmY/NbpTKFLs/JZzWC3uKoYx7CN3rI=
phoneKx priv e9e5d06fdf4d85ff981fd3a7d4012abfda9ac8e139a39aff0430b3437d834889
macKx priv   9383e3d35c702672d39a4e01729de705500d189136be28636e05ab18e7025176
phoneEph priv 31d80fff422ef672a1bdb91634d5b8dfa240ff32b8f4234ae09659582e94ad91
macEph priv  c53cdbc5f542450becc88854fed63ed3efe6163f4a8286ef3f424267f99f3d40
phoneNonce   AAECAwQFBgcICQoLDA0ODw==   (bytes 00..0f)
macNonce     EBESExQVFhcYGRobHB0eHw==   (bytes 10..1f)
session      00112233445566778899aabbccddeeff
ts           1800000000
nonce        0f0e0d0c0b0a09080706050403020100
```

Outputs:

```
K            481288ba911b908a519ba4a8182a9302b06f5b7467cf02f8681878d2d764abb0
kx           SeBn01H4A5ctxo6xjP1J7wA96wb5q6G3yr+Cx0drxzA=
macKx        TSy2qWCF6HRVOSIvAY+pcpNeZxSqR2KEf0y9Omqlmh8=
phoneEph     gekboFGr6b8kOouQypLAjGe2rpofw+lYlpxhv4/nGRc=
macEph       9FOIUsFOjxg3CUza/cC91sUsprJyPzEVIAry/1UOeCk=
phoneMAC     tc2K7aQyxz2IETtT1B1KEYyj6lGq1ENGRQUB4rIA+P4=
macMAC       8X0vh4yKivpsmLtS749VQiJsCf/Wwq7mkkdpwBCdsLs=
SAS          724546
fp           a37f3eddbacb38f4
device       eafb0d50567f9a04
transcript   6a802fa1949d19ba15de3c14c88e47ccc37ae98b08599414b65f5b0473abe9a3
kc2m         3d39e3c2ad7714da0834c488856164a1187c842f1fffc46bc1d59601be896382
km2c         741d0c65ed08cb66fa82dbd8d4fbc821981d472d8c91d981f107706e091672ce
confirm      eWB764N61jTsx26P4rbqyAinecskxU9uYDgaKrdxFWg=
seal(kc2m, c2m, http, seq 7, {"text":"hi"})  mV8D+vfGhuoc4D36RfYk5Qf/L71U8jQtq6gCz34=
seal(km2c, m2c, http, seq 7, {"ok":true})    jGyru5eLIdLvL2bqb8aTRFEo6JeShtnkTu4U
seal(km2c, m2c, ws,   seq 1, {"t":"hello"})  RKUf8fvRTslZSF37ccbtlnIiSqbURrk5kFEWXw0=
```

Signing string for `POST /v1/panes/X/send`, seq 7, key `b`, with the sealed body above
(each line ends with `\n`):

```
floaterm-mobile-req|v1
eafb0d50567f9a04
00112233445566778899aabbccddeeff
POST
/v1/panes/X/send
8a1fbe93f3e37b7562b33ce02bc58ca3c76edf6e7b77c9e86a6eb9acafd4ad9f
1800000000
0f0e0d0c0b0a09080706050403020100
7
b
```

The Mac's unit tests check every value above.

The same vectors, plus one fixed request signature, are in
`macos/Tests/Features/Float/Fixtures/mobile-vectors.json`. The Mac tests and the phone app's tests
(`ios/FloatermRemote`) both check that file, so the two sides cannot drift apart. Its P-256 private key is
a test key made for that file only.
