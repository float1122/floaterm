// Floaterm Messenger relay — Cloudflare Worker entry point. See ../PROTOCOL.md.
import type { Env } from "./env";
import { ApiError } from "./errors";
import { IMPLEMENTATION, PROTOCOL_VERSION, assertNoBody, checkProtocolHeader, errorResponse, json, withHeaders, withSecurityHeaders } from "./http";
import { handleOps } from "./routes-ops";
import { handleNotifyConfirm } from "./routes-confirm";
import { pruneRegistry } from "./registry";
import { handleVisitor } from "./routes-visitor";
import { handleAdmin } from "./routes-admin";
import { handleHub } from "./routes-hub";
import { TEXT_MAX, DISPLAY_NAME_MAX } from "./text";
import { MAX_MESSAGES_PER_THREAD } from "./types";
import { VISITOR_BODY_MAX } from "./http";

export { SiteDO } from "./site-do";
export { HubDO } from "./hub-do";

function meta(): Response {
  return json(
    {
      protocol: PROTOCOL_VERSION,
      implementation: IMPLEMENTATION,
      features: { attachments: false, notify_email: true, turnstile: true, identity: true, live: true, hub_socket: true },
      limits: {
        text_max: TEXT_MAX,
        display_name_max: DISPLAY_NAME_MAX,
        body_max_bytes: VISITOR_BODY_MAX,
        messages_per_thread_max: MAX_MESSAGES_PER_THREAD,
      },
    },
    200,
    { "Access-Control-Allow-Origin": "*" },
  );
}

/** Optional path prefix (BASE_PATH="/fm") so the relay can live under a sub-path. */
function stripBase(env: Env, pathname: string): string | null {
  const base = (env.BASE_PATH ?? "").replace(/\/+$/, "");
  if (!base) return pathname;
  if (pathname === base) return "/";
  return pathname.startsWith(`${base}/`) ? pathname.slice(base.length) : null;
}

async function dispatch(env: Env, req: Request, corsOut: { headers?: Record<string, string> }): Promise<Response> {
  const url = new URL(req.url);
  const path = stripBase(env, url.pathname);
  if (path === null || !path.startsWith("/v1/")) throw new ApiError("not_found", "unknown route");
  checkProtocolHeader(req);
  // Before any lookup or auth: bodies where none belong are refused (§2).
  await assertNoBody(req);

  if (path === "/v1/meta") {
    if (req.method === "OPTIONS") {
      return new Response(null, {
        status: 204,
        headers: { "Access-Control-Allow-Origin": "*", "Access-Control-Allow-Methods": "GET", "Access-Control-Max-Age": "600" },
      });
    }
    if (req.method !== "GET") throw new ApiError("method_not_allowed");
    return meta();
  }
  if (path.startsWith("/v1/hub/")) return await handleHub(env, req, url, path, url.pathname + url.search);
  if (path.startsWith("/v1/admin/")) return await handleAdmin(env, req, url, path);
  if (path.startsWith("/v1/ops/")) return await handleOps(env, req, path);
  // Opened from the confirmation mail in a plain browser tab: no site key, no CORS, the token is the credential.
  if (path === "/v1/notify/confirm") return await handleNotifyConfirm(env, req, url);

  const visitor = await handleVisitor(env, req, url, path, corsOut);
  if (visitor) return visitor;
  throw new ApiError("not_found", "unknown route");
}

export default {
  async fetch(req: Request, env: Env): Promise<Response> {
    const corsOut: { headers?: Record<string, string> } = {};
    try {
      return withSecurityHeaders(await dispatch(env, req, corsOut));
    } catch (err) {
      let apiErr: ApiError;
      if (err instanceof ApiError) {
        apiErr = err;
      } else {
        console.error("[relay] unhandled error", err instanceof Error ? err.message : "unknown");
        apiErr = new ApiError("internal", "internal error");
      }
      if (apiErr.status >= 500) {
        // Server-side details (which secret is missing, etc.) go to the log, never to the client.
        console.error(`[relay] ${apiErr.code}: ${apiErr.message}`);
        apiErr = new ApiError(apiErr.code, apiErr.status === 503 ? "service unavailable" : "internal error");
      }
      const res = errorResponse(apiErr);
      // Errors on an allowed visitor origin still carry CORS so the browser can read the error code.
      return withSecurityHeaders(corsOut.headers ? withHeaders(res, corsOut.headers) : res);
    }
  },

  /** Daily cron (see wrangler.example.toml): prunes the audit log and old link-code nonces. */
  async scheduled(_controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(pruneRegistry(env.DB).then(() => undefined));
  },
} satisfies ExportedHandler<Env>;
