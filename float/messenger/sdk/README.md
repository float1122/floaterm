# @floaterm/messenger

Browser SDK for **Floaterm Messenger**: let visitors of your site message you from your own UI.
It speaks the visitor surface of the [protocol](../PROTOCOL.md) (§6–§8) to any compatible relay.

- Zero runtime dependencies, ESM + a small IIFE build
- Live updates over WebSocket with reconnect/backoff and `resume`, polling fallback (§7, §6.5)
- Typed errors for every protocol error code (§12), client-side text/limit checks (§5, §13)
- No cookies. Stores only a random visitor id and thread tokens (localStorage or memory)
- Refuses secret keys: only the public site key ever goes to the browser

Want a ready-made chat bubble instead? Use the [widget](../widget/README.md) (one `<script>` line).

## Install

```sh
npm install @floaterm/messenger
```

or load the IIFE build (global `FloatermMessenger`):

```html
<script src="https://cdn.example.com/messenger.iife.js"></script>
```

## Quick start

```ts
import { init, isMessengerError } from "@floaterm/messenger";

const m = init({
  site: "fms_pk_abcd2345efgh_…",          // public site key
  baseUrl: "https://relay.example.com",   // relay base URL (may include a path prefix)
});

// start or continue a conversation
let threadId = m.threadIds()[0];
if (!threadId) {
  const { thread } = await m.createThread({ text: "When will my order ship?" });
  threadId = thread.id;
}

// render history, then follow live updates from the last id you rendered
const history = await m.history(threadId);
history.forEach(render);
const sub = m.subscribe(
  threadId,
  {
    onMessage: render,                       // each message once, in order
    onThread: (t) => showStatus(t.status),   // "open" = waiting for reply, "waiting" = replied
    onDeleted: () => clearUi(),
    onState: (s) => showConnection(s),       // connecting | live | reconnecting | polling | closed
    onError: (e) => console.warn(e.code),
  },
  { after: history.at(-1)?.id ?? null },
);

try {
  await m.send(threadId, "Order #1234");
} catch (e) {
  if (isMessengerError(e, "rate_limited")) retryIn(e.retryAfter);
}

function render(msg) {
  const li = document.createElement("li");
  li.textContent = msg.text;                 // ALWAYS text, never innerHTML (§5)
  list.append(li);
}
```

## Options (`init`)

| Option | Type | Default | Notes |
|---|---|---|---|
| `site` | string | required | Public site key `fms_pk_<site_id>_<random>`. A `fms_sk_…` key throws `secret_key_in_browser`. |
| `baseUrl` | string | required | Relay base URL, e.g. `https://relay.example.com` or `https://app.example.com/fm`. `https` required except localhost. One trailing slash is stripped; routes are appended as `${baseUrl}/v1/…`. |
| `identityToken` | string \| `() => string \| null \| Promise<…>` | none | Identity token from your server (§8). Tokens are single use, so pass a function that fetches a fresh one. |
| `storage` | `"local"` \| `"memory"` | `"local"` | Where the visitor id and thread tokens live. `local` falls back to memory when localStorage is blocked. |
| `WebSocket` | constructor \| `null` | `globalThis.WebSocket` | `null` = always poll. |
| `fetch` | function | `globalThis.fetch` | |
| `live` | object | | `backoffBaseMs` 1000, `backoffMaxMs` 30000, `maxOpenFailures` 3, `pollIntervalMs` 4000, `socketRetryMs` 60000, `pingIntervalMs` 25000, `readyTimeoutMs` 10000 |
| `retries` | number | 2 | Retries of idempotent requests on network/5xx errors. |

When the relay reports `features.live = false` in `/v1/meta`, the SDK never opens a socket and polls.

## API

| Method | Route | Returns |
|---|---|---|
| `meta()` | `GET /v1/meta` | `RelayMeta` |
| `config()` | `GET /v1/site/config` | `SiteConfig` (cached) |
| `createThread({ text, displayName?, notifyEmail?, clientMsgId?, turnstileToken?, identity? })` | `POST /v1/threads` | `{ thread, message }`; stores the thread token |
| `getThread(id)` | `GET /v1/threads/{id}` | `Thread` |
| `list(id, { after?, limit? })` | `GET …/messages` | `{ messages, nextCursor, hasMore }` |
| `history(id, { after? })` | pages of `list` | `Message[]` |
| `send(id, text, { clientMsgId? })` | `POST …/messages` | `{ message, thread }` (retries reuse the same `client_msg_id`) |
| `subscribe(id, handlers, { after? })` | `WS …/live` or polling | `{ state, close() }` |
| `identify(id, token?)` | `POST …/identify` | `Thread` |
| `resume(token?)` | `POST /v1/identity/resume` | `Thread[]`; stores new tokens |
| `setNotifyEmail(id, email)` / `clearNotifyEmail(id)` | `PUT` / `DELETE …/notify` | `Thread` |
| `deleteThread(id)` | `DELETE /v1/threads/{id}` | `void`; forgets the token |
| `threadIds()`, `forgetThread(id)`, `reset()`, `destroy()` | local | |

`subscribe({ after })`: a message id replays everything after it, `null` replays the whole thread,
omitted starts from "now".

## Errors

Every failure is a `MessengerError` with `code` (a §12 code or a client code), `status`, `kind`
(`validation | auth | identity | origin | not_found | conflict | rate_limit | server | network | config`),
`retryAfter` (seconds, on 429) and `retryable`. Unknown codes from newer relays become `code: "unknown"`
with the original in `rawCode`.

Client-side checks use the same codes before any request: `invalid_text`, `text_too_long`
(2,000 code points; display name 80), `invalid_email`, `payload_too_large` (16 KiB body).

A 404 or 401 on a thread route means the thread expired, was deleted or the token was revoked;
the SDK forgets that token.

## Logged-in visitors (identity token)

Your **server** signs a short-lived token with the site's identity key (`fms_ik_…`, separate from the
admin secret key) and puts the key's `identity_kid` in the header; the browser only passes it on.
Never ship either key to the browser.

```js
// server (Node) — e.g. GET /me/messenger-token, behind your own login
import { createHmac, randomUUID } from "node:crypto";

const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");

export function identityToken(identityKey, kid, siteId, user) {
  const now = Math.floor(Date.now() / 1000);
  const head = b64({ alg: "HS256", typ: "JWT", kid });
  const body = b64({
    aud: "floaterm-messenger", site: siteId, sub: String(user.id),
    email: user.email, name: user.name,
    iat: now, exp: now + 300, jti: randomUUID(),   // single use, ≤ 10 min
  });
  const sig = createHmac("sha256", identityKey).update(`${head}.${body}`).digest("base64url");
  return `${head}.${body}.${sig}`;
}

app.get("/me/messenger-token", requireLogin, (req, res) => {
  res.type("text/plain").send(identityToken(process.env.MESSENGER_IDENTITY_KEY,
    process.env.MESSENGER_IDENTITY_KID, "abcd2345efgh", req.user));
});
```

```ts
// browser
const m = init({
  site: "fms_pk_abcd2345efgh_…",
  baseUrl: "https://relay.example.com",
  identityToken: async () => {
    const r = await fetch("/me/messenger-token", { credentials: "same-origin" });
    return r.ok ? r.text() : null;
  },
});
await m.resume();                  // threads of this user from other devices
// or bind the current anonymous thread after login:
await m.identify(threadId);
```

## Reply notification email

`createThread({ notifyEmail })` or `setNotifyEmail(id, email)` turn on an optional email that says
only that a reply arrived (no message text, no links with tokens, §16). Only used when the site
config has `notify_email: true`. `clearNotifyEmail(id)` erases the address.

## Build and test

```sh
npm install
npm run build      # dist/index.js (ESM), dist/index.min.js, dist/messenger.iife.js, dist/*.d.ts
npm test           # vitest
npm run typecheck
```

## License

MIT
