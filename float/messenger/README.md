# Floaterm Messenger

A small website chat. A visitor writes from a widget on your site, and you answer from Floaterm. This folder has three parts:

| Path | What it is |
|---|---|
| [`PROTOCOL.md`](PROTOCOL.md) | The wire protocol (v1). Any backend that follows it works with the widget and with Floaterm. |
| [`relay/`](relay/) | The reference relay: a Cloudflare Worker with Durable Objects and D1 that you host yourself. |
| [`conformance/`](conformance/) | A test suite that checks any backend URL against the protocol. |

What the relay does:

- Messages are plain text only. Attachments are off.
- Message text, display names and identities are encrypted at rest with a per-site key (AES-256-GCM). That key is wrapped by a master key you keep as a Worker secret.

  > Messages are encrypted at rest on the relay (per-site AES-256-GCM key wrapped by MASTER_KEY). This is **not** end-to-end encryption: whoever runs the relay and holds MASTER_KEY can read conversations. Traffic is protected in transit by HTTPS/WSS.

- A conversation is deleted 90 days after its last message. You can change this with `RETENTION_DAYS`.
- A visitor can ask to get an email when a reply arrives. The email says only that a reply arrived, never what it says (PROTOCOL.md §16).
- It has rate limits per IP, per visitor and per site. Turnstile is optional per site.
- Owner replies need a single-use approval id. There is an audit log, and it never stores message bodies.

## Self-hosting the relay

You need Node 20 or newer and a Cloudflare account with Workers and D1. Run everything from this folder (`float/messenger/`).

```sh
npm install
cp relay/wrangler.example.toml relay/wrangler.toml   # wrangler.toml is git-ignored
```

1. **Create the D1 database.** Put its name and id into `relay/wrangler.toml`:

   ```sh
   npx wrangler d1 create <your-db-name>
   npx wrangler d1 migrations apply DB --remote --config relay/wrangler.toml
   ```

2. **Set the secrets.** They are never written to a file:

   ```sh
   openssl rand -base64 32 | npx wrangler secret put MASTER_KEY --config relay/wrangler.toml
   openssl rand -base64 32 | npx wrangler secret put HUB_LINK_SECRET --config relay/wrangler.toml
   # Only if a site turns Turnstile on:
   npx wrangler secret put TURNSTILE_SECRET --config relay/wrangler.toml
   ```

   `MASTER_KEY` encrypts every site's data key, so keep a copy somewhere safe. If you lose it, the stored conversations can't be read.

3. **Deploy:**

   ```sh
   npm run deploy
   curl https://<your-relay-host>/v1/meta
   ```

   To serve the relay under a path such as `https://example.com/fm`, set `BASE_PATH = "/fm"` in `[vars]` and add a route. Clients then use `https://example.com/fm` as their base URL.

4. **Link Floaterm (the hub).** Make a one-time link code that expires after 60 minutes:

   ```sh
   HUB_LINK_SECRET=<the same value> npm run link-code -- 60
   ```

   Paste the code into Floaterm's messenger settings. Floaterm creates its own signing key and links to the relay.

5. **Create a site.** Do this from Floaterm, or with a signed `POST /v1/hub/sites` (PROTOCOL.md §10.3) that lists your site's origins, for example `["https://shop.example.com"]`.
   - You get a public site key (`fms_pk_…`) for the widget.
   - You get a secret key (`fms_sk_…`) for your own server. Keep it on the server; it is only for the admin API (§9).
   - You get an identity key (`fms_ik_…`) and its id (`identity_kid`, `ik_…`) for your own server. Keep the key on the server; it only signs identity tokens, with the kid in the token header (§8). It is a different value from the secret key: neither one works in the other's place.
   - Both keys are shown once.

6. **Embed the widget** with the site key. Visitor requests are accepted only from the origins you listed.
   - Serve the widget panel (the iframe) from an origin other than the relay's, such as a static host or CDN. Browsers send no `Origin` on same-origin `GET`s, and the relay refuses visitor requests without one.
   - Put the iframe's origin in the site's `origins` list. The embedding page's origin isn't the one that calls the relay.

### Configuration

| Name | Kind | Default | Meaning |
|---|---|---|---|
| `MASTER_KEY` | secret | — | Base64 of 32 random bytes. It wraps the per-site keys. |
| `MASTER_KEY_PREVIOUS` | secret | — | Old master key, used only while you rotate (see below). |
| `HUB_LINK_SECRET` | secret | — | Signs hub link codes. |
| `TURNSTILE_SECRET` | secret | — | Only needed when a site sets `turnstile_site_key`. |
| `OPS_TOKEN` | secret | — | Enables the operator route `/v1/ops/rewrap` (master key rotation). Leave it unset otherwise; the route then doesn't exist. |
| `RETENTION_DAYS` | var | `90` | Days after the last message before a conversation is deleted. |
| `NOTIFIER` | var | `log` | Reply-email adapter. `log` writes a masked line; `none` does nothing. |
| `BASE_PATH` | var | — | Path prefix, for example `/fm`. |

### Reply emails

The relay sends no email by default. To send real mail, register an adapter in your own fork, then set `NOTIFIER` to its name:

```ts
import { registerNotifier, renderConfirmNotice, renderReplyNotice } from "./notifier";

registerNotifier("my-mail", (env) => ({
  name: "my-mail",
  async requestConfirmation(n) {
    const { subject, text } = renderConfirmNotice(n.siteName, n.confirmUrl);
    // send { to: n.to, subject, text } with your mail provider
  },
  async notifyReplyArrived(n) {
    const { subject, text } = renderReplyNotice(n.siteName);
    // send { to: n.to, subject, text } with your mail provider
  },
}));
```

Addresses are double opt-in (PROTOCOL.md §16):

- When a visitor sets an address, the relay calls `requestConfirmation` once. The mail holds a link to `/v1/notify/confirm` with a one-time token. The token is valid for 1 hour, and the relay stores only its hash.
- Opening the link only shows a page with a button, so mail scanners that open links confirm nothing. Pressing the button turns notices on.
- Reply notices go only to confirmed addresses.
- Confirmation mails are limited to 3 per conversation and 3 per mailbox each day, plus 200 per site each day. Spellings of one mailbox (upper case, `+tag`, Gmail dots, full-width letters) count as one.
- The confirm page allows 20 views per IP per minute.
- `ReplyNotice` and `ConfirmNotice` have no field for message text, so an adapter can't leak the conversation. The relay sends at most one reply notice per thread every 30 minutes.
- **Take the recipient only from `n.to`, and pass it to your provider as a structured recipient** (for example the `to` field of its API). Never paste it into raw header text such as a `To:` line. Then a crafted address can't add recipients or headers (PROTOCOL.md §16).

With the built-in `log` or `none` adapters no one receives the confirmation mail, so no address is ever confirmed and no reply notices go out. `log` doesn't write the confirm link either.

### Upgrading from a relay without double opt-in or identity keys

- **Mail adapters:** a custom adapter must now also implement `requestConfirmation`. Addresses stored before the upgrade are unconfirmed, so they get no reply notices until their owners set them again and confirm.
- **Identity keys:** sites created before the upgrade have no identity key and refuse identity tokens. Each site calls `POST /v1/admin/keys/rotate-identity` once, or the hub calls `rotate-identity-key`. It then puts the returned key and kid on its server. The site's secret key no longer signs identity tokens.
- **Migrations:** run the D1 migrations again (`wrangler d1 migrations apply`, setup step 1) to add the identity-key columns.

### Rotating keys

- **Site secret key:** call `POST /v1/admin/keys/rotate` or the hub's `rotate-secret`. The old key keeps working for 10 minutes. If the key leaked, send `{"immediate": true}` and the old key stops working at once.
- **Site identity key:** call `POST /v1/admin/keys/rotate-identity` or the hub's `rotate-identity-key`. You get a new key and kid. Tokens signed with the old kid keep working for 10 minutes; `{"immediate": true}` stops them at once.
  - Rotating one key doesn't change the other.
  - Sites created before identity keys existed have none and refuse identity tokens. Call `rotate-identity` once to get one.
- **One grace period at a time:** while an old key's 10 minutes are running, another rotation without `immediate` is refused with `429 rate_limited`. `Retry-After` says when the grace ends. `{"immediate": true}` is always accepted. When a grace period ends, the relay deletes its copy of the old key.
- **Hub credential:** a signed `POST /v1/hub/rotate-key` with a new public key returns a new hub token. `POST /v1/hub/revoke` turns the hub off. Either one closes the hub's live socket.
- **Master key:**
  1. Set the old value as `MASTER_KEY_PREVIOUS` and a new `MASTER_KEY`. Set `OPS_TOKEN` too, if it isn't set yet.
  2. Run the re-wrap. It re-wraps every site's data key, secret keys and identity keys, and re-seals queued hub events, under the new key:

     ```sh
     RELAY_URL=https://relay.example.com OPS_TOKEN=<value> node relay/scripts/rewrap.mjs
     ```

     The script calls `POST /v1/ops/rewrap` in batches. After each batch it prints how many sites (`sites_old_kid`) and queued events (`queue_rows_old_kid`) are still under the old key. Use `--check` to only print the counts.
  3. **Don't remove `MASTER_KEY_PREVIOUS` until both counts are 0.** Until then, sites and events under the old key need it to be read.

  Queued events carry the id of the key that sealed them, so events queued during the switch stay readable. An event the relay can't decrypt is skipped and logged, so it doesn't block the queue. This happens if a key was removed too early. The script counts such events as `queue_rows_unreadable`, not as `queue_rows_old_kid`, because no key can recover them.

### Scheduled cleanup

`wrangler.example.toml` sets a daily cron (`[triggers]`). It deletes audit entries older than 365 days, expired link-code nonces, and stored copies of old secret and identity keys whose grace period has ended. Conversations are deleted by each site's own alarm (`RETENTION_DAYS`).

### Things to add at the edge

- The per-IP limits count per site, and IPv6 clients are counted per /64. For one limit per IP across all sites, add a Cloudflare WAF rate-limiting rule on the relay host.
- Turnstile can stay off until a site is busy: `turnstile_after_per_day` turns it on once the site has taken that many visitor messages in a day (`0` means always).
- Every response sends `Content-Security-Policy: default-src 'none'`, `nosniff`, `no-store` and `no-referrer`. Visitor routes answer CORS only for the site's own origins. Hub and admin routes refuse requests that come with a browser `Origin`.

## Tests

```sh
npm run typecheck              # tsc for relay/ and conformance/
npm run test:relay             # unit and integration tests in workerd (@cloudflare/vitest-plugin)
npm run test:conformance:local # starts `wrangler dev` locally twice (root base and /fm prefix) and runs the suite
```

`test:conformance:local` uses only local D1 and Durable Objects, with throwaway secrets written to `conformance/.conformance-state/run-*/` (git-ignored). It makes no Cloudflare API calls. You can delete old `run-*` folders by hand.

### Running the conformance suite against any backend

```sh
FM_BASE_URL=https://relay.example.com/fm \
FM_SITE_KEY=fms_pk_... \
FM_ORIGIN=https://shop.example.com \
FM_SECRET_KEY=fms_sk_... \
FM_IDENTITY_KEY=fms_ik_... \
FM_IDENTITY_KID=ik_... \
FM_HUB_TOKEN=fmh_... \
FM_HUB_PRIVATE_KEY=<base64url PKCS8 DER Ed25519 key> \
npm run test:conformance
```

| Variable | Profile | Notes |
|---|---|---|
| `FM_BASE_URL` | all | It may include a path prefix. URLs are built by joining strings. |
| `FM_SITE_KEY`, `FM_ORIGIN` | visitor | `FM_ORIGIN` must be one of the site's origins. |
| `FM_BAD_ORIGIN` | visitor | Optional. Defaults to `https://not-allowed.example.invalid`. |
| `FM_SECRET_KEY` | admin | Leave it unset to skip this profile. When set, the identity profile also checks that a token signed with it is refused. |
| `FM_IDENTITY_KEY`, `FM_IDENTITY_KID` | identity | The site's identity key and kid. Leave them unset to skip this profile. |
| `FM_HUB_TOKEN`, `FM_HUB_PRIVATE_KEY` | hub | Leave them unset to skip. The owner-reply tests need them too. |

- When `/v1/meta` reports `features.live: false`, the live-socket tests are replaced by polling tests.
- When it reports `features.hub_socket: false`, the hub tests use long-poll.
- All requests come from one IP, so give the test site `limits.ip_per_min` of at least 200.
- Use a test site. The suite creates threads, and deletes some of them.

## License

MIT, like the rest of Floaterm.
