// Visitor routes (PROTOCOL.md §6, §7). Site key in ?site=, Origin must be on the site's allow-list.
import type { Env } from "./env";
import { ApiError, unwrap } from "./errors";
import {
  VISITOR_BODY_MAX,
  bearer,
  clientIp,
  corsHeaders,
  ipBucket,
  intParam,
  json,
  noContent,
  normalizeOrigin,
  preflightHeaders,
  readJson,
  withHeaders,
} from "./http";
import { deriveHmacKey, b64urlEncode, hmacSha256, keyring } from "./crypto";
import { siteByPublicKey, type SiteRecord } from "./registry";
import { siteStub, parseThreadId } from "./hub-ops";
import { verifyTurnstile } from "./turnstile";
import {
  DISPLAY_NAME_MAX,
  parseClientMsgId,
  parseEmail,
  parseMessageText,
  parseOptionalEmail,
  parseShortText,
  parseVisitorId,
} from "./text";

const MESSAGE_ID = /^m_[0-9A-Z]{26}$/;

let ipKey: { master: string; key: Uint8Array } | null = null;

/** `{base}` of this relay as the client reached it (origin + BASE_PATH). Confirmation links are built on it. */
export function publicBase(env: Env, req: Request): string {
  return `${new URL(req.url).origin}${(env.BASE_PATH ?? "").replace(/\/+$/, "")}`;
}

/** Keyed, day-scoped hash of the client IP. Raw IPs are never stored. */
export async function ipHash(env: Env, req: Request): Promise<string> {
  if (!ipKey || ipKey.master !== env.MASTER_KEY) {
    ipKey = { master: env.MASTER_KEY ?? "", key: await deriveHmacKey(await keyring(env), "fm-ip-hash") };
  }
  const day = Math.floor(Date.now() / 86_400_000);
  return b64urlEncode(await hmacSha256(ipKey.key, `${day}|${ipBucket(clientIp(req))}`)).slice(0, 22);
}

/** Resolves the site and checks the Origin. Returns the site and the CORS headers to attach. */
async function visitorContext(env: Env, req: Request, url: URL): Promise<{ site: SiteRecord; cors: Record<string, string> }> {
  // Writes always see the current registry row (origin changes and deletions apply at once); reads may use the cache.
  const fresh = req.method !== "GET" && req.method !== "OPTIONS";
  const site = await siteByPublicKey(env.DB, url.searchParams.get("site"), fresh);
  const raw = req.headers.get("Origin");
  if (!raw) throw new ApiError("origin_required", "Origin header is required");
  const origin = normalizeOrigin(raw);
  if (!origin || !site.settings.origins.includes(origin)) throw new ApiError("origin_not_allowed", "origin is not allowed for this site");
  return { site, cors: corsHeaders(origin) };
}

function siteConfig(site: SiteRecord) {
  const s = site.settings;
  return {
    site_id: site.site_id,
    name: s.name,
    greeting: s.greeting,
    reply_time_text: s.reply_time_text,
    policy_url: s.policy_url,
    theme: { accent: s.accent },
    turnstile_site_key: s.turnstile_site_key,
    notify_email: s.notify_email,
    limits: { text_max: 2000 },
  };
}

function afterParam(url: URL): string | null {
  const after = url.searchParams.get("after");
  if (after === null || after === "") return null;
  if (!MESSAGE_ID.test(after)) throw new ApiError("bad_cursor", "unknown cursor");
  return after;
}

/**
 * Handles /v1/site/config, /v1/threads..., /v1/identity/resume. Returns null if the path is not a visitor route.
 * Errors thrown after the origin check get CORS headers attached by the caller via `corsOut`.
 */
export async function handleVisitor(
  env: Env,
  req: Request,
  url: URL,
  path: string,
  corsOut: { headers?: Record<string, string> },
): Promise<Response | null> {
  const isVisitorPath =
    path === "/v1/site/config" || path === "/v1/threads" || path.startsWith("/v1/threads/") || path === "/v1/identity/resume";
  if (!isVisitorPath) return null;

  if (req.method === "OPTIONS") {
    const { cors } = await visitorContext(env, req, url);
    const origin = cors["Access-Control-Allow-Origin"];
    return new Response(null, { status: 204, headers: preflightHeaders(origin) });
  }

  const { site, cors } = await visitorContext(env, req, url);
  corsOut.headers = cors;
  const res = await route(env, req, url, path, site);
  return withHeaders(res, cors);
}

async function route(env: Env, req: Request, url: URL, path: string, site: SiteRecord): Promise<Response> {
  const stub = siteStub(env, site.site_id);
  const m = req.method;

  if (path === "/v1/site/config") {
    if (m !== "GET") throw new ApiError("method_not_allowed");
    return json(siteConfig(site));
  }

  if (path === "/v1/identity/resume") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const body = await readJson(req, VISITOR_BODY_MAX);
    return json(unwrap(await stub.resume(site, await ipHash(env, req), body.identity)));
  }

  if (path === "/v1/threads") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const visitorId = parseVisitorId(req.headers.get("X-FM-Visitor"));
    const body = await readJson(req, VISITOR_BODY_MAX);
    const text = parseMessageText(body.text);
    const clientMsgId = parseClientMsgId(body.client_msg_id);
    const displayName = parseShortText(body.display_name, DISPLAY_NAME_MAX, "display_name");
    const notifyEmail = site.settings.notify_email ? parseOptionalEmail(body.notify_email) : null;
    if (site.settings.turnstile_site_key) {
      const after = site.settings.turnstile_after_per_day;
      if (after === 0 || (await stub.siteDayCount()) >= after) {
        await verifyTurnstile(env, body.turnstile_token, clientIp(req), site.settings.origins);
      }
    }
    const result = unwrap(
      await stub.createThread(site, {
        visitorId,
        ipHash: await ipHash(env, req),
        text,
        clientMsgId,
        displayName,
        notifyEmail,
        identity: body.identity,
        confirmBase: publicBase(env, req),
      }),
    );
    return json(result, 201);
  }

  const parts = path.slice("/v1/threads/".length).split("/");
  const threadId = parseThreadId(parts[0]);
  const sub = parts.slice(1).join("/");
  const token = bearer(req);

  if (sub === "") {
    if (m === "GET") return json(unwrap(await stub.getThread(site, threadId, token, await ipHash(env, req))));
    if (m === "DELETE") {
      unwrap(await stub.visitorDelete(site, threadId, token, await ipHash(env, req)));
      return noContent();
    }
    throw new ApiError("method_not_allowed");
  }

  if (sub === "messages") {
    if (m === "GET") {
      const limit = intParam(url, "limit", 50, 1, 100);
      return json(unwrap(await stub.listMessages(site, threadId, token, await ipHash(env, req), afterParam(url), limit)));
    }
    if (m === "POST") {
      // Still required by the protocol, but budgets are keyed by the thread's own visitor, not this header.
      parseVisitorId(req.headers.get("X-FM-Visitor"));
      const body = await readJson(req, VISITOR_BODY_MAX);
      const text = parseMessageText(body.text);
      const clientMsgId = parseClientMsgId(body.client_msg_id);
      const r = unwrap(await stub.postMessage(site, threadId, token, await ipHash(env, req), text, clientMsgId));
      return json({ message: r.message, thread: r.thread }, r.created ? 201 : 200);
    }
    throw new ApiError("method_not_allowed");
  }

  if (sub === "identify") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    const body = await readJson(req, VISITOR_BODY_MAX);
    return json(unwrap(await stub.identify(site, threadId, token, await ipHash(env, req), body.identity)));
  }

  if (sub === "notify") {
    if (m === "PUT") {
      const body = await readJson(req, VISITOR_BODY_MAX);
      if (!site.settings.notify_email) throw new ApiError("notify_disabled", "this site does not send reply notifications");
      const email = parseEmail(body.email);
      return json(unwrap(await stub.setNotify(site, threadId, token, await ipHash(env, req), email, publicBase(env, req))));
    }
    if (m === "DELETE") return json(unwrap(await stub.setNotify(site, threadId, token, await ipHash(env, req), null, publicBase(env, req))));
    throw new ApiError("method_not_allowed");
  }

  if (sub === "live") {
    if (m !== "GET" || req.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
      throw new ApiError("bad_request", "expected a WebSocket upgrade");
    }
    const headers = new Headers(req.headers);
    headers.set("X-FM-Thread", threadId);
    headers.set("X-FM-Site-Id", site.site_id);
    headers.set("X-FM-Ip-Hash", await ipHash(env, req));
    return stub.fetch(new Request(req.url, { method: "GET", headers }));
  }

  throw new ApiError("not_found", "unknown route");
}
