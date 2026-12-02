# Floaterm mobile remote — wire protocol v1

This is the exact protocol between Floaterm on the Mac (`FloatMobileServer`) and the phone app
(iOS, "Floaterm Remote"). The phone app implements the client side of everything here.

- No accounts and no server of ours: the Mac shows a QR code once, the phone registers itself with
  keys kept on the phone, and every later request is signed by that phone.
- The Mac only listens on its **tailnet address** (Tailscale, `100.64.0.0/10`). Nothing is open to
  the internet or the LAN.
- On top of WireGuard, every request and response body is end-to-end encrypted with a per-session key.

Status column used below: **S1** = implemented in stage 1, **S2** = implemented in stage 2. **Later** =
shape fixed here, implemented in a later stage (the server answers `501 not_implemented` until then).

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
  5 minutes in the background, before any key is used.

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

## 7. WebSocket — S1 (hello, ping), S2 (events, pane, panes)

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
| `{"t":"sub","topic":"chat","cursor":"…"}` | `{"t":"chat","message":{…}}` | Later |
| `{"t":"sub","topic":"asks"}` | `{"t":"ask","ask":{…}}` / `{"t":"ask_closed","id":"…"}` | Later |
| `{"t":"unsub","topic":"events\|pane\|panes"}` | — | S2 |
| — | `{"t":"settings_changed","revision":12}` | Later |
| — | `{"t":"error","code":"…","message":"…"}` | S1 |

Subscription rules (S2):

- **events**: without `cursor` the feed starts at its current end; with one it replays from there. The Mac
  checks the feed once a second and sends at most 100 events per check; each message's `cursor` points just
  after that event, so a phone that reconnects resubscribes with the last cursor it handled.
- **pane**: one pane at a time; a new `pane` subscription replaces the old one. `scope` defaults to
  `visible`; `lines` (1–2000, default 200) only matters for `tail`. The first message comes at once; after
  that the Mac reads the pane once a second and sends only when `hash` changed. An unknown pane id answers
  `{"t":"error","code":"not_found"}`; a pane that closes while subscribed sends that error once and ends the
  subscription. A malformed one answers `bad_request`.
- **panes**: rows are the `GET /v1/panes` rows. With `tail` (0–20, default 0) each row also carries
  `"tail"` (the last `tail` lines of that pane's screen, masked as in §10.2, at most 4 KiB) and
  `"tailRedacted"` (the count of masks), or `"tail": null` when the screen could not be read. This is what the
  card grid of 「화면으로 보기」 shows.
- `chat` and `asks` answer `{"t":"error","code":"not_implemented"}` until their stage.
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
| Body | 64 KiB (except `POST /v1/chat/files`: 50 MiB, later stage) |
| Requests | 120 per minute per device |
| Sessions | 4 live per device; 30 new sessions per hour per device |
| Pairing | 10-minute one-time code; 5 wrong codes per address → 1 h lock; 20 wrong in total → invite discarded; 10 attempts per address per hour |
| Devices | 2, each valid 90 days (re-pair to renew) |

## 10. Endpoints

Grade: **read** = sign key (`n`) or bio key; **chat** = sign key; **write** = bio key (`b`, Face ID per request).
All bodies and responses below are the plaintext JSON inside the sealed envelope (§5.3, §6).

| Method and path | Grade | Status |
|---|---|---|
| `POST /v1/pair/start`, `POST /v1/pair/finish` | pairing | S1 |
| `POST /v1/session` | handshake | S1 |
| `GET /v1/ws` | read | S1 (hello, ping) |
| `GET /v1/panes` | read | S1 |
| `GET /v1/panes/{id}/text` | read | S2 |
| `GET /v1/events` | read | S2 |
| `POST /v1/panes/{id}/send` | write | Later (stage 4) |
| `POST /v1/panes/{id}/prompt-answer` | write | Later (stage 4) |
| `POST /v1/panes/{id}/resume` | write | Later (stage 4) |
| `POST /v1/panes/{id}/switch-account` | write | Later (stage 4) |
| `GET /v1/todos`, `POST /v1/todos` | read / write | Later (stage 5) |
| `GET /v1/chat`, `GET /v1/chat/search` | read | Later (stage 3) |
| `POST /v1/chat/messages`, `POST /v1/chat/files`, `POST /v1/chat/ack` | chat | Later (stage 3) |
| `GET /v1/asks`, `POST /v1/asks/{id}/answer` | read / write | Later (stage 3) |
| `GET /v1/decisions`, `POST /v1/decisions/{id}/answer` | read / write | Later (stage 3) |
| `GET /v1/dashboard`, `GET /v1/dashboard/{key}` | read | Later (stage 5) |
| `GET /v1/settings`, `PATCH /v1/settings` | read / write | Later (stage 6) |
| `GET /v1/devices`, `DELETE /v1/devices/{id}` | read / write | Later |
| `POST /v1/push/register` | write | Later (stage 3) |

### 10.1 `GET /v1/panes` — S1

```json
{"panes":[{
  "paneID":"6F1C…","title":"build","windowTitle":"Floaterm","isController":false,"role":"worker",
  "sessionName":"build","state":"idle","crashed":false,"claudeRunning":true,"busy":false,"subagents":0,
  "profileID":"p1","profileName":"Account 1","authFailing":false,"tokens1h":1200,
  "quota":{"remaining5h":62,"remaining7d":80,"resetsAt":"…"}
}]}
```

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

### 10.4 `POST /v1/panes/{id}/send` — Later

```json
{"text":"one line, at most 500 characters","clientID":"<uuid>"}
```

`200 {"sent":true}`. Refused unless Claude in that pane is idle or done, the text is one line, has no
control characters and is at most 500 characters: `409 busy {"reason":"…"}` or `400 bad_request`.
There is no mobile bypass of this gate.

### 10.5 `POST /v1/panes/{id}/prompt-answer` — Later

```json
{"hash":"<prompt hash from the event>","choice":1}
```

`200 {"answered":true}`; `409` when the pane is no longer asking or the hash changed;
`403 forbidden` for the controller pane's own prompt.

### 10.6 `POST /v1/panes/{id}/resume`, `POST /v1/panes/{id}/switch-account` — Later

`resume`: `{}` → `200 {"resumed":true}`.
`switch-account`: `{"profileID":"p2"}` (or `{"best":true}` to take the account with the most room) →
`200 {"profileID":"p2"}`.

### 10.7 To-dos — Later

`GET /v1/todos?status=open|blocked|done&limit=N`

```json
{"todos":[{"id":"A1B2C3D4","title":"…","holder":"build","owner":"controller","status":"open",
           "createdAt":"…","updatedAt":"…","note":null,"source":"app"}]}
```

`POST /v1/todos` (write): `{"title":"…","holder":"<pane session name or \"controller\">","note":"…","clientID":"<uuid>"}`
→ `201 {"todo":{…}}`. Same title and note limits as the Mac's `todo_add` tool. A repeated `clientID`
returns the first result instead of a duplicate.

### 10.8 Chat with the controller — Later

The Mac keeps one chat log (JSON lines, mode 600). Owner messages are appended to a configurable inbox
file the controller reads; the controller answers with the `floaterm chat send` command.

Message object:

```json
{"id":"a123","from":"owner|controller","ts":"…","text":"…","replyTo":"a120","file":{"name":"…","size":123,"type":"image/jpeg"},
 "state":"sent|delivered|read","clientID":"<uuid, owner messages only>"}
```

- `GET /v1/chat?cursor=<c>&limit=N` → `{"cursor":"…","messages":[…]}` (oldest first after the cursor; `limit` ≤ 200).
- `GET /v1/chat/search?q=<text>&before=<id>&limit=N` → `{"messages":[…],"more":true}`. Plain substring match,
  case-insensitive, newest first, `q` 1–100 characters, `limit` ≤ 50.
- `POST /v1/chat/messages` → `{"text":"…","replyTo":"a120","clientID":"<uuid>"}` → `201 {"message":{…}}`.
  Text 1–4000 characters.
- `POST /v1/chat/files` — multipart is not used; the sealed body is
  `{"name":"photo.jpg","type":"image/jpeg","data":"<b64>","text":"optional caption","clientID":"<uuid>"}`,
  file at most 50 MiB, type from an allow-list (images, PDF, plain text). The Mac picks the stored file name.
- `POST /v1/chat/ack` → `{"upTo":"a130"}` → `200 {}`. The phone acks what it has shown; the Mac uses it to
  decide whether to fall back to another channel.

**Offline queue (phone side).** When the Mac is unreachable the phone keeps unsent messages (and to-dos)
in an encrypted local queue and sends them in order when it reconnects. Each item carries a `clientID`
(UUID made once, when the owner presses send). The Mac remembers `clientID`s for 7 days: a repeated
`clientID` returns `200` with the message already stored, never a second copy. Queued items older than
24 hours are shown to the owner to resend or drop, not sent silently.

### 10.9 Owner-action requests ("asks") — Later

Some steps need the owner's hand: a sign-in code (2-step verification), a CAPTCHA reading, an approval
in another app, a confirmation for an assistant action, or a permission prompt the controller handed over.
They appear as cards in the app.

```json
{"asks":[{"id":"k9","kind":"code|captcha|approve|confirm|prompt","paneID":"…","sessionName":"…",
          "title":"Sign-in code for example.com","detail":"…","choices":["Approve","Deny"],
          "image":"<b64 PNG, captcha only>","createdAt":"…","expiresAt":"…"}]}
```

- `GET /v1/asks` (read) lists open cards; WebSocket topic `asks` pushes new and closed ones.
- `POST /v1/asks/{id}/answer` (write, Face ID):
  `{"code":"123456"}` for `code` / `captcha`, `{"choice":0}` for `approve` / `confirm` / `prompt`, or `{"cancel":true}`.
  → `200 {"delivered":true}`. A code is typed straight into the waiting browser field of that pane.
- **The code value is never written to any log, event, chat log or push.** The Mac records only
  `mobile_ask_answered` with the kind and the code **length**. The phone does not keep it after sending.

### 10.10 Decision cards — Later

A session can raise a decision with options; the owner taps one.

```json
{"decisions":[{"id":"d4","title":"…","from":"<session name>","options":[{"id":"a","label":"…"},{"id":"b","label":"…"}],
               "recommend":"a","createdAt":"…"}]}
```

- `GET /v1/decisions?status=open` (read).
- `POST /v1/decisions/{id}/answer` (write): `{"option":"a","note":"optional"}` → `200 {"answered":true}`.
  The answer goes to the controller like a chat message.

### 10.11 Dashboard — Later

`GET /v1/dashboard` → `{"cards":[{"key":"example","title":"…","updatedAt":"…"}]}`.
`GET /v1/dashboard/{key}` → the collector's JSON as is:

```json
{"key":"example","title":"Example","rows":[{"label":"visits","today":12,"yesterday":9,"d7":70,"total":900}],
 "now":3,"note":null,"updatedAt":"…"}
```

Collectors are executables in `~/.config/floaterm/dashboard.d/` that print this JSON (25 s timeout,
10-minute cache). Built-in cards: `accounts` (remaining quota per account), `todos`, `hosts`.

### 10.12 Settings — Later

`GET /v1/settings`:

```json
{"schemaVersion":1,"revision":12,"groups":[{"id":"terminal","title":"Terminal","items":[
  {"key":"scrollback","type":"int","value":10000,"range":[1000,100000],"writable":true},
  {"key":"accountsSignedIn","type":"int","value":3,"writable":false}]}]}
```

`type`: `bool`, `int`, `string`, `enum` (with `options`). `PATCH /v1/settings` (write) with header
`If-Match: <revision>` and `{"changes":{"scrollback":20000}}` → `200 {"revision":13}` or
`409 conflict {"latest":{…same as GET…}}`. Changes made on the Mac push `settings_changed` over the WebSocket.

### 10.13 Devices — Later

`GET /v1/devices` → `{"devices":[{"id":"<hex16>","name":"Phone","pairedAt":"…","expiresAt":"…","lastSeen":"…","self":true}]}`.
`DELETE /v1/devices/{id}` (write): only the calling device itself (to unpair from the phone).
Revoking other devices is done on the Mac.

### 10.14 Push and alert levels — Later

`POST /v1/push/register` (write): `{"token":"<hex APNs token>","env":"production|sandbox","preview":false}` → `200 {}`.

The Mac sends pushes straight to APNs. Levels:

| Level | APNs | Used for |
|---|---|---|
| `normal` | `interruption-level: active` (or `passive` for quiet info) | Chat replies, finished work |
| `urgent` | `interruption-level: time-sensitive` (needs the Time Sensitive entitlement) | Owner-action requests, decision cards, crashed panes |

Push text is "1 new message" unless the owner turns on previews. Payload carries only
`{"kind":"chat|ask|decision|pane","id":"…","level":"normal|urgent"}`. If an urgent item stays unanswered,
what happens next is local configuration on the Mac, not part of this protocol.

## 11. Events the Mac records

All as `mobile_*` in the Mac's event feed, by `mobile:<id8>`, with sizes only (never bodies, codes,
keys or terminal text): `mobile_invite`, `mobile_pair_pending`, `mobile_pair_locked`,
`mobile_invite_discarded`, `mobile_pair_failed`, `mobile_paired`, `mobile_revoked`, `mobile_session`,
`mobile_denied` (code, route), `mobile_ws_open`, `mobile_ws_close`, and for later stages one event per
write (`mobile_send`, `mobile_prompt_answer`, `mobile_ask_answered`, …) with lengths.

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
