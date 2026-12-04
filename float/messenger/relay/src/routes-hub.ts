// Hub routes (PROTOCOL.md §10, §11). Ed25519-signed requests, server-to-server only.
import type { Env } from "./env";
import { ApiError, unwrap } from "./errors";
import { HUB_BODY_MAX, assertNoBrowserOrigin, bearer, intParam, json, noContent, readCapped } from "./http";
import {
  b64urlDecode,
  b64urlEncode,
  ed25519Verify,
  hmacSha256,
  keyring,
  randomBytes,
  randomId,
  randomToken,
  sha256Hex,
  timingSafeEqualStr,
  wrapKey,
  wrapSecret,
} from "./crypto";
import {
  type HubRecord,
  type SiteRecord,
  audit,
  auditOfHub,
  consumeLinkNonce,
  deleteSiteRow,
  disableHub,
  getSite,
  hubByToken,
  insertHub,
  insertSite,
  sitesOfHub,
  updateHubCredentials,
  updateSiteSettings,
} from "./registry";
import { parseSettings } from "./settings";
import { hubReply, hubSetStatus, ownedSite, parseThreadId, siteStub } from "./hub-ops";
import { newIdentityKey, parseImmediate, rotateIdentityKey, rotateSecret } from "./routes-admin";
import { DISPLAY_NAME_MAX, parseShortText } from "./text";

const TS_WINDOW_S = 300;
const NONCE = /^[A-Za-z0-9_-]{16,64}$/;
const MESSAGE_ID = /^m_[0-9A-Z]{26}$/;

function readBody(req: Request): Promise<Uint8Array> {
  return readCapped(req, HUB_BODY_MAX);
}

function parsePublicKey(value: unknown): Uint8Array {
  let pub: Uint8Array;
  try {
    pub = b64urlDecode(typeof value === "string" ? value : "");
  } catch {
    throw new ApiError("bad_request", "public_key must be base64url");
  }
  if (pub.length !== 32) throw new ApiError("bad_request", "public_key must be a raw 32-byte Ed25519 key");
  return pub;
}

function parseBody(req: Request, bytes: Uint8Array): Record<string, unknown> {
  const type = (req.headers.get("Content-Type") ?? "").toLowerCase();
  if (type.startsWith("multipart/")) throw new ApiError("attachments_disabled");
  if (!type.startsWith("application/json")) throw new ApiError("unsupported_media_type", "use application/json");
  let v: unknown;
  try {
    v = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(bytes));
  } catch {
    throw new ApiError("invalid_json", "body must be a JSON object");
  }
  if (typeof v !== "object" || v === null || Array.isArray(v)) throw new ApiError("invalid_json", "body must be a JSON object");
  if ("attachments" in v || "files" in v) throw new ApiError("attachments_disabled");
  return v as Record<string, unknown>;
}

/** Verifies token, timestamp window, signature and nonce (§10.1). `pathWithQuery` is the path as the client sent it. */
async function verifyHub(env: Env, req: Request, pathWithQuery: string, body: Uint8Array): Promise<HubRecord> {
  const hub = await hubByToken(env.DB, bearer(req));
  const ts = req.headers.get("X-FM-Timestamp") ?? "";
  const nonce = req.headers.get("X-FM-Nonce") ?? "";
  const sigB64 = req.headers.get("X-FM-Signature") ?? "";
  if (!/^\d{1,12}$/.test(ts) || Math.abs(Math.floor(Date.now() / 1000) - Number(ts)) > TS_WINDOW_S) {
    throw new ApiError("stale_request", "timestamp outside the allowed window");
  }
  if (!NONCE.test(nonce)) throw new ApiError("bad_signature", "nonce is missing or malformed");
  let sig: Uint8Array;
  try {
    sig = b64urlDecode(sigB64);
  } catch {
    throw new ApiError("bad_signature", "signature is malformed");
  }
  const signed = ["FMHUB1", req.method.toUpperCase(), pathWithQuery, ts, nonce, await sha256Hex(body)].join("\n");
  if (sig.length !== 64 || !(await ed25519Verify(b64urlDecode(hub.public_key), sig, signed))) {
    throw new ApiError("bad_signature", "signature does not verify");
  }
  const fresh = await env.HUBS.get(env.HUBS.idFromName(hub.hub_id)).useNonce(nonce);
  if (!fresh) throw new ApiError("replayed_request", "nonce was already used");
  return hub;
}

function hubSite(site: SiteRecord) {
  return {
    site_id: site.site_id,
    site_key: site.site_key,
    identity_kid: site.identity_kid,
    ...site.settings,
    created_at: new Date(site.created_at).toISOString(),
    updated_at: new Date(site.updated_at).toISOString(),
  };
}

async function link(env: Env, body: Record<string, unknown>): Promise<Response> {
  if (!env.HUB_LINK_SECRET) throw new ApiError("misconfigured", "HUB_LINK_SECRET is not set");
  const code = typeof body.link_code === "string" ? body.link_code : "";
  const m = /^fml_(\d{1,12})_([A-Za-z0-9_-]{16,64})_([A-Za-z0-9_-]{43})$/.exec(code);
  if (!m) throw new ApiError("unauthorized", "invalid link code");
  const [, exp, nonce, mac] = m;
  const expected = b64urlEncode(await hmacSha256(env.HUB_LINK_SECRET, `fml|${exp}|${nonce}`));
  if (!timingSafeEqualStr(expected, mac) || Number(exp) < Math.floor(Date.now() / 1000)) {
    throw new ApiError("unauthorized", "invalid or expired link code");
  }
  const pub = parsePublicKey(body.public_key);
  const name = parseShortText(body.name, DISPLAY_NAME_MAX, "name");
  if (!(await consumeLinkNonce(env.DB, nonce, Number(exp)))) throw new ApiError("link_code_used", "link code was already used");
  const hubId = randomId(12);
  const token = `fmh_${hubId}_${randomToken(32)}`;
  await insertHub(env.DB, {
    hub_id: hubId,
    token_hash: await sha256Hex(token),
    public_key: b64urlEncode(pub),
    name,
    created_at: Date.now(),
    disabled: 0,
  });
  await audit(env.DB, { actor: "hub", action: "hub.link", hub_id: hubId });
  return json({ hub_id: hubId, hub_token: token }, 201);
}

async function createSite(env: Env, hub: HubRecord, body: Record<string, unknown>): Promise<Response> {
  const settings = parseSettings(body);
  const ring = await keyring(env);
  const siteId = randomId(12);
  const secret = `fms_sk_${siteId}_${randomToken(32)}`;
  const now = Date.now();
  const identity = await newIdentityKey(ring, siteId);
  const rec: SiteRecord = {
    site_id: siteId,
    hub_id: hub.hub_id,
    site_key: `fms_pk_${siteId}_${randomToken(18)}`,
    secret_hash: await sha256Hex(secret),
    secret_wrapped: await wrapSecret(ring, secret, `secret|${siteId}`),
    prev_secret_hash: null,
    prev_secret_wrapped: null,
    prev_secret_until: null,
    identity_kid: identity.kid,
    identity_key_wrapped: identity.wrapped,
    prev_identity_kid: null,
    prev_identity_key_wrapped: null,
    prev_identity_until: null,
    dek_wrapped: await wrapKey(ring, randomBytes(32), `dek|${siteId}`),
    settings,
    created_at: now,
    updated_at: now,
  };
  await insertSite(env.DB, rec);
  await audit(env.DB, { actor: "hub", action: "site.create", hub_id: hub.hub_id, site_id: siteId });
  return json({ site: hubSite(rec), secret_key: secret, identity_key: identity.key, identity_kid: identity.kid }, 201);
}

export async function handleHub(env: Env, req: Request, url: URL, path: string, rawPathWithQuery: string): Promise<Response> {
  assertNoBrowserOrigin(req);
  const m = req.method;

  if (path === "/v1/hub/link") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const bytes = await readBody(req);
    return await link(env, parseBody(req, bytes));
  }

  // GET/DELETE bodies were already refused (§2), so they sign over an empty body.
  const bytes = m === "GET" || m === "DELETE" ? new Uint8Array(0) : await readBody(req);
  const hub = await verifyHub(env, req, rawPathWithQuery, bytes);
  const hubStub = env.HUBS.get(env.HUBS.idFromName(hub.hub_id));

  if (path === "/v1/hub/connect") {
    if (m !== "GET" || req.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      throw new ApiError("bad_request", "expected a WebSocket upgrade");
    }
    const headers = new Headers({ Upgrade: "websocket", "X-FM-Hub-Id": hub.hub_id });
    return hubStub.fetch(new Request(req.url, { method: "GET", headers }));
  }
  if (path === "/v1/hub/pull") {
    if (m !== "GET") throw new ApiError("method_not_allowed");
    const after = intParam(url, "after", 0, 0, Number.MAX_SAFE_INTEGER);
    const wait = intParam(url, "wait", 0, 0, 25);
    return json(await hubStub.pull(hub.hub_id, after, wait));
  }
  if (path === "/v1/hub/ack") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const seq = parseBody(req, bytes).seq;
    if (typeof seq !== "number" || !Number.isInteger(seq) || seq < 0) throw new ApiError("bad_request", "seq must be an integer");
    return json({ acked: await hubStub.ack(seq) });
  }
  if (path === "/v1/hub/audit") {
    if (m !== "GET") throw new ApiError("method_not_allowed");
    const after = intParam(url, "after", 0, 0, Number.MAX_SAFE_INTEGER);
    const limit = intParam(url, "limit", 50, 1, 200);
    const entries = await auditOfHub(env.DB, hub.hub_id, after, limit);
    return json({ entries, next_cursor: entries.length ? entries[entries.length - 1].id : after });
  }
  if (path === "/v1/hub/revoke") {
    // The hub gives up its own credential (lost device, uninstall). Irreversible: link again to come back.
    if (m !== "POST") throw new ApiError("method_not_allowed");
    await disableHub(env.DB, hub.hub_id);
    await hubStub.disconnect(4401, "hub revoked");
    await audit(env.DB, { actor: "hub", action: "hub.revoke", hub_id: hub.hub_id });
    return noContent();
  }
  if (path === "/v1/hub/rotate-key") {
    // New signing key and token; the old pair stops working at once and the live socket is closed.
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const pub = parsePublicKey(parseBody(req, bytes).public_key);
    const token = `fmh_${hub.hub_id}_${randomToken(32)}`;
    await updateHubCredentials(env.DB, hub.hub_id, await sha256Hex(token), b64urlEncode(pub));
    await hubStub.disconnect(4401, "hub key rotated");
    await audit(env.DB, { actor: "hub", action: "hub.rotate_key", hub_id: hub.hub_id });
    return json({ hub_id: hub.hub_id, hub_token: token });
  }
  if (path === "/v1/hub/sites") {
    if (m === "GET") return json({ sites: (await sitesOfHub(env.DB, hub.hub_id)).map(hubSite) });
    if (m === "POST") return await createSite(env, hub, parseBody(req, bytes));
    throw new ApiError("method_not_allowed");
  }
  if (path.startsWith("/v1/hub/sites/")) return await siteRoutes(env, req, url, path, hub, bytes);

  throw new ApiError("not_found", "unknown route");
}

async function siteRoutes(env: Env, req: Request, url: URL, path: string, hub: HubRecord, bytes: Uint8Array): Promise<Response> {
  const parts = path.slice("/v1/hub/sites/".length).split("/");
  const site = await ownedSite(env, hub.hub_id, parts[0]);
  const stub = siteStub(env, site.site_id);
  const m = req.method;
  const rest = parts.slice(1);

  if (rest.length === 0) {
    if (m === "PATCH") {
      const settings = parseSettings(parseBody(req, bytes), site.settings);
      await updateSiteSettings(env.DB, site.site_id, settings);
      await audit(env.DB, { actor: "hub", action: "site.update", hub_id: hub.hub_id, site_id: site.site_id });
      return json({ site: hubSite((await getSite(env.DB, site.site_id, true)) as SiteRecord) });
    }
    if (m === "DELETE") {
      await stub.purgeAll();
      await env.HUBS.get(env.HUBS.idFromName(hub.hub_id)).purgeSite(site.site_id);
      await deleteSiteRow(env.DB, site.site_id);
      await audit(env.DB, { actor: "hub", action: "site.delete", hub_id: hub.hub_id, site_id: site.site_id });
      return noContent();
    }
    throw new ApiError("method_not_allowed");
  }
  if (rest.length === 1 && rest[0] === "rotate-secret") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const body = bytes.byteLength ? parseBody(req, bytes) : {};
    return json(await rotateSecret(env, site, "hub", parseImmediate(body)));
  }
  if (rest.length === 1 && rest[0] === "rotate-identity-key") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const body = bytes.byteLength ? parseBody(req, bytes) : {};
    return json(await rotateIdentityKey(env, site, "hub", parseImmediate(body)));
  }
  if (rest[0] !== "threads") throw new ApiError("not_found", "unknown route");

  if (rest.length === 1) {
    if (m !== "GET") throw new ApiError("method_not_allowed");
    const after = url.searchParams.get("after") || null;
    if (after !== null) parseThreadId(after);
    return json(unwrap(await stub.listThreads(site, after, intParam(url, "limit", 50, 1, 100), false)));
  }
  const tid = parseThreadId(rest[1]);
  if (rest.length === 2) {
    if (m === "PATCH") return json(await hubSetStatus(env, hub.hub_id, site.site_id, tid, parseBody(req, bytes).status));
    if (m === "DELETE") {
      unwrap(await stub.deleteThread(site, tid, "hub"));
      return noContent();
    }
    throw new ApiError("method_not_allowed");
  }
  if (rest.length === 3 && rest[2] === "messages") {
    if (m !== "GET") throw new ApiError("method_not_allowed");
    const after = url.searchParams.get("after") || null;
    if (after !== null && !MESSAGE_ID.test(after)) throw new ApiError("bad_cursor", "unknown cursor");
    return json(unwrap(await stub.hubMessages(site, tid, after, intParam(url, "limit", 50, 1, 100))));
  }
  if (rest.length === 3 && rest[2] === "replies") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const body = parseBody(req, bytes);
    return json(await hubReply(env, hub.hub_id, site.site_id, tid, body.text, body.approval_id), 201);
  }
  throw new ApiError("not_found", "unknown route");
}
