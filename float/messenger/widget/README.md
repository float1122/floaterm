# Floaterm Messenger widget

A designed chat bubble for any site, in one line. Visitors write to you; your replies come back
in the same window. Built on [`@floaterm/messenger`](../sdk/README.md) and the
[protocol](../PROTOCOL.md).

```html
<script src="https://cdn.example.com/widget/widget.js" data-site="fms_pk_abcd2345efgh_…" data-relay="https://relay.example.com" async></script>
```

- Launcher button + panel in an iframe (your page's CSS and scripts can't touch the conversation)
- Korean and English (auto from the browser, or `data-lang`), light/dark, accent color, left/right
- Full-screen panel on phones, keyboard and screen-reader friendly (dialog, focus trap, Esc closes,
  live region for new messages), tested with axe (WCAG 2.1 A/AA)
- "답장 대기 중 / Waiting for a reply" state, optional "email me when you reply" field
  (the email says only that a reply arrived; the conversation is never in it)
- No cookies, no analytics, no third-party requests; works under a strict CSP (no inline script/style, no eval)
- All message text is rendered as text; only `http(s)` links are made clickable

## Embed options (`data-*` on the script tag)

| Attribute | Values | Default | Notes |
|---|---|---|---|
| `data-site` | `fms_pk_…` | required | Public site key. A secret key (`fms_sk_…`) is refused. |
| `data-relay` | URL | required | Relay base URL (may include a path prefix). See "Hosting" below. |
| `data-lang` | `ko` \| `en` \| `auto` | `auto` | `auto` = first matching `navigator.languages`, else English. |
| `data-color` | `#rgb` \| `#rrggbb` | site config accent, else `#0b6e4f` | Text color on the accent is picked for contrast. |
| `data-position` | `right` \| `left` | `right` | |
| `data-theme` | `auto` \| `light` \| `dark` | `auto` | `auto` follows `prefers-color-scheme`. |
| `data-greeting` | text | site config greeting | First line shown in the panel. |
| `data-launcher` | `none` | shown | Hide the bubble and open the panel from your own button. |
| `data-identity-url` | same-origin path | none | Endpoint on your site returning a fresh identity token (plain text or `{"token": "…"}`) for logged-in visitors. |
| `data-preload` | `false` | `true` | `true` loads the panel when the page is idle so new replies show a badge on the bubble. |

## JavaScript API

After the script runs, `window.FloatermMessenger` has:

```js
FloatermMessenger.open();
FloatermMessenger.close();
FloatermMessenger.toggle();
FloatermMessenger.isOpen();
FloatermMessenger.setIdentityProvider(async () => (await fetch("/me/messenger-token")).text());
FloatermMessenger.destroy();
```

Your own button with `data-launcher="none"`:

```html
<button type="button" onclick="FloatermMessenger.open()">Contact us</button>
```

(With a strict CSP, attach the click handler from your own script file instead of `onclick`.)

## Logged-in visitors

Serve a token endpoint on your own site (behind your login), signed with the site's **identity
key** (`fms_ik_…`, not the admin secret key) on the server, with its `identity_kid` in the header.
The widget calls it only when it needs one (start of a thread, cross-device history).
Example (Node, Express):

```js
import { createHmac, randomUUID } from "node:crypto";

const b64 = (o) => Buffer.from(JSON.stringify(o)).toString("base64url");
function identityToken(identityKey, kid, siteId, user) {
  const now = Math.floor(Date.now() / 1000);
  const head = b64({ alg: "HS256", typ: "JWT", kid });
  const body = b64({ aud: "floaterm-messenger", site: siteId, sub: String(user.id),
    email: user.email, name: user.name, iat: now, exp: now + 300, jti: randomUUID() });
  const sig = createHmac("sha256", identityKey).update(`${head}.${body}`).digest("base64url");
  return `${head}.${body}.${sig}`;
}

app.get("/me/messenger-token", requireLogin, (req, res) => {
  res.type("text/plain").send(identityToken(process.env.MESSENGER_IDENTITY_KEY,
    process.env.MESSENGER_IDENTITY_KID, "abcd2345efgh", req.user));
});
```

```html
<script src="https://cdn.example.com/widget/widget.js" data-site="fms_pk_…" data-relay="https://relay.example.com" data-identity-url="/me/messenger-token" async></script>
```

## Hosting the widget files

Build output in `dist/`: `widget.js` (loader), `panel.html`, `panel.js`, `panel.css` — serve all
four from the same folder.

### Pin your relay at build time

The panel is a public page that any site can frame, and the embedding page chooses `data-relay`.
So each build is pinned to the relay(s) you run, and the panel refuses any other:

```sh
FM_ALLOWED_RELAYS="https://relay.example.com" npm run build
# several relays: FM_ALLOWED_RELAYS="https://relay.example.com,https://relay2.example.com"
```

- Entries are bare `https` origins (`scheme://host[:port]`, no path). The comparison is on the exact
  origin, so `data-relay` may still carry a path prefix (`https://relay.example.com/fm`).
- A build without `FM_ALLOWED_RELAYS` **fails**; it never falls back to "any relay". `http`,
  `localhost` and `127.0.0.1` entries also fail a normal build.
- The same origins become the panel's CSP `connect-src` (`https://…` and `wss://…` of each host,
  nothing else).
- `node build.mjs --demo` (used by `npm run demo` and `npm run test:e2e`) additionally allows
  `localhost`/`127.0.0.1` on any port. Never upload a `--demo` build.

### Upload only a clean rebuild

From `float/messenger/`:

```sh
FM_ALLOWED_RELAYS="https://relay.example.com" npm run build:widget:clean   # same as predeploy:widget
```

This removes `sdk/dist` and `widget/dist`, rebuilds both from source, and prints the versioned path
(`widget/<version>/…`) and the `sha384-…` SRI hash of every file. Upload exactly those files to that
versioned folder; never upload a `dist/` that was left over from an earlier build.

- **Serve them from an origin other than the relay's API origin**, and add that origin to the
  site's allowed origins on the relay. The panel calls the relay from the widget origin; browsers
  send no `Origin` header on same-origin `GET`s, and the relay requires one (PROTOCOL §6, §14).
  Example: widget on `https://cdn.example.com`, relay on `https://relay.example.com`, allowed
  origins = your site + `https://cdn.example.com`.
- `panel.html` must be frameable by the sites that embed it (no `X-Frame-Options: DENY`, and a
  `frame-ancestors` that allows them if you set one).
- Optional: pin a version with Subresource Integrity (hash printed by `build:widget:clean`):
  `<script src="https://cdn.example.com/widget/0.1.0/widget.js" integrity="sha384-…" crossorigin="anonymous" …>`.

### Your site's CSP

```
script-src https://cdn.example.com;
frame-src  https://cdn.example.com;
```

The launcher's styles are applied with constructed stylesheets inside a Shadow DOM, so no
`style-src 'unsafe-inline'` is needed.

## How it works

```
your page ── widget.js ── launcher (Shadow DOM)
                    └──── <iframe panel.html> ── @floaterm/messenger ── relay (REST + WebSocket)
```

The loader and the panel talk only through `postMessage`, and each side checks both the sender
window and its exact origin. The panel never sends message text to your page: only "ready",
"close", the unread count and identity-token requests.

## Local demo

```sh
npm install
npm run demo        # builds with --demo (local relays allowed); not for upload
# demo page  http://127.0.0.1:5173/
# fake relay http://localhost:8787   (in-memory, for trying the UI only)
# widget     http://localhost:8788/widget/widget.js
curl -X POST http://localhost:8787/__test/reply -H 'Content-Type: application/json' -d '{"text":"We ship today."}'
```

## Tests

```sh
npm test          # vitest: origin checks, relay pin + build CSP, escaping, i18n, theme, loader, panel
npm run test:e2e  # Playwright + axe against the fake relay (needs Playwright's Chromium)
```

## License

MIT
