// Response helpers, security headers, JSON body parsing and CORS (PROTOCOL.md §2, §14).
import { ApiError } from "./errors";

export const PROTOCOL_VERSION = "1.0";
export const IMPLEMENTATION = "floaterm-relay/0.1.0";
export const VISITOR_BODY_MAX = 16 * 1024;
export const HUB_BODY_MAX = 64 * 1024;

const SECURITY_HEADERS: Record<string, string> = {
  "FM-Protocol": "1",
  "Cache-Control": "no-store",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'",
};

export function withSecurityHeaders(res: Response): Response {
  // WebSocket upgrade responses (101) can't be re-wrapped; return as is.
  if (res.status === 101) return res;
  const out = new Response(res.body, res);
  for (const [k, v] of Object.entries(SECURITY_HEADERS)) out.headers.set(k, v);
  return out;
}

export function json(data: unknown, status = 200, extra?: HeadersInit): Response {
  const headers = new Headers(extra);
  headers.set("Content-Type", "application/json; charset=utf-8");
  return new Response(JSON.stringify(data), { status, headers });
}

export function noContent(): Response {
  return new Response(null, { status: 204 });
}

export function errorResponse(err: ApiError): Response {
  const headers = new Headers();
  if (err.retryAfter !== undefined) headers.set("Retry-After", String(err.retryAfter));
  return json({ error: err.toBody() }, err.status, headers);
}

/** Reads a JSON object body with a byte cap. Rejects multipart (attachments) and non-JSON types. */
export async function readJson(req: Request, maxBytes: number): Promise<Record<string, unknown>> {
  const type = (req.headers.get("Content-Type") ?? "").toLowerCase();
  if (type.startsWith("multipart/")) throw new ApiError("attachments_disabled", "attachments are not supported");
  if (!type.startsWith("application/json")) throw new ApiError("unsupported_media_type", "use application/json");
  const buf = await readCapped(req, maxBytes);
  let parsed: unknown;
  try {
    parsed = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(buf));
  } catch {
    throw new ApiError("invalid_json", "body must be a JSON object");
  }
  if (typeof parsed !== "object" || parsed === null || Array.isArray(parsed)) {
    throw new ApiError("invalid_json", "body must be a JSON object");
  }
  const obj = parsed as Record<string, unknown>;
  if ("attachments" in obj || "files" in obj) throw new ApiError("attachments_disabled", "attachments are not supported");
  return obj;
}

/** Normalized origin of a URL string, or null if it is not a valid http(s) origin. */
export function normalizeOrigin(value: string): string | null {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (url.protocol !== "https:" && url.protocol !== "http:") return null;
  if (url.username || url.password) return null;
  if ((url.pathname !== "/" && url.pathname !== "") || url.search || url.hash) return null;
  if (value.endsWith("/")) return null;
  const origin = url.origin.toLowerCase();
  if (url.protocol === "http:" && url.hostname !== "localhost" && url.hostname !== "127.0.0.1") return null;
  return origin;
}

export function corsHeaders(origin: string): Record<string, string> {
  return {
    "Access-Control-Allow-Origin": origin,
    Vary: "Origin",
    "Access-Control-Expose-Headers": "FM-Protocol, Retry-After",
  };
}

export function preflightHeaders(origin: string): Record<string, string> {
  return {
    ...corsHeaders(origin),
    "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE",
    "Access-Control-Allow-Headers": "Authorization, Content-Type, X-FM-Visitor, FM-Protocol",
    "Access-Control-Max-Age": "600",
  };
}

export function withHeaders(res: Response, headers: Record<string, string>): Response {
  if (res.status === 101) return res;
  const out = new Response(res.body, res);
  for (const [k, v] of Object.entries(headers)) out.headers.set(k, v);
  return out;
}

/** Hub and site-server routes are server-to-server: any browser marker is refused (§9, §10). */
export function assertNoBrowserOrigin(req: Request): void {
  if (req.headers.has("Origin") || req.headers.has("Sec-Fetch-Site")) {
    throw new ApiError("origin_forbidden", "this endpoint is server-to-server only");
  }
}

export function bearer(req: Request): string | null {
  const h = req.headers.get("Authorization");
  if (!h) return null;
  const m = /^Bearer\s+(\S+)$/.exec(h);
  return m ? m[1] : null;
}

export function clientIp(req: Request): string {
  return req.headers.get("CF-Connecting-IP") ?? "0.0.0.0";
}

/**
 * Rate-limit bucket for an address: IPv4 as is, IPv6 by its /64 (one subscriber usually owns a whole /64,
 * so per-address counting would be trivial to dodge).
 */
export function ipBucket(ip: string): string {
  if (!ip.includes(":")) return ip;
  let addr = ip.replace(/^\[|\]$/g, "").split("%")[0].toLowerCase();
  // An embedded IPv4 tail (::ffff:1.2.3.4) only matters for the low 64 bits; drop it.
  if (addr.includes(".")) addr = addr.slice(0, addr.lastIndexOf(":") + 1) + "0:0";
  const [head, tail] = addr.includes("::") ? addr.split("::") : [addr, null];
  const h = head ? head.split(":") : [];
  const t = tail ? tail.split(":") : [];
  const groups = tail === null ? h : [...h, ...Array(Math.max(0, 8 - h.length - t.length)).fill("0"), ...t];
  if (groups.length !== 8 || groups.some((g) => !/^[0-9a-f]{1,4}$/.test(g))) return addr;
  return `${groups.slice(0, 4).map((g) => g.replace(/^0+(?=.)/, "")).join(":")}::/64`;
}

/**
 * Reads a request body with a hard byte cap, streaming, so a chunked or lying request can't make the relay
 * buffer more than `maxBytes`. Cancels the stream as soon as the cap is passed.
 */
export async function readCapped(req: Request, maxBytes: number): Promise<Uint8Array> {
  const declared = req.headers.get("Content-Length");
  if (declared !== null && Number(declared) > maxBytes) throw new ApiError("payload_too_large");
  if (!req.body) return new Uint8Array(0);
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      await reader.cancel().catch(() => undefined);
      throw new ApiError("payload_too_large");
    }
    chunks.push(value);
  }
  const out = new Uint8Array(total);
  let off = 0;
  for (const c of chunks) {
    out.set(c, off);
    off += c.byteLength;
  }
  return out;
}

/** GET, HEAD, DELETE and OPTIONS carry no body in this protocol (§2); one is refused before any other work. */
export async function assertNoBody(req: Request): Promise<void> {
  if (!["GET", "HEAD", "DELETE", "OPTIONS"].includes(req.method)) return;
  const len = req.headers.get("Content-Length");
  if ((len !== null && len !== "0") || req.headers.has("Transfer-Encoding")) {
    throw new ApiError("bad_request", "this method takes no request body");
  }
  if (req.body && req.headers.get("Upgrade")?.toLowerCase() !== "websocket") {
    try {
      await readCapped(req, 0);
    } catch {
      throw new ApiError("bad_request", "this method takes no request body");
    }
  }
}

export function intParam(url: URL, name: string, def: number, min: number, max: number): number {
  const raw = url.searchParams.get(name);
  if (raw === null || raw === "") return def;
  if (!/^\d+$/.test(raw)) throw new ApiError("bad_request", `${name} must be an integer`);
  const n = Number(raw);
  if (n < min || n > max) throw new ApiError("bad_request", `${name} must be ${min}-${max}`);
  return n;
}

export function checkProtocolHeader(req: Request): void {
  const v = req.headers.get("FM-Protocol");
  if (v !== null && v.trim().split(".")[0] !== "1") {
    throw new ApiError("unsupported_version", "this server implements protocol 1");
  }
}
