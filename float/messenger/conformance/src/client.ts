// Minimal protocol client for the conformance suite (Node ≥ 20, no dependencies).
import { createHash, createHmac, createPrivateKey, randomBytes, randomUUID, sign } from "node:crypto";

export interface Config {
  base: string;
  siteKey: string;
  siteId: string;
  origin: string;
  badOrigin: string;
  secretKey: string | null;
  /** Identity signing key and its kid (§8); separate from the admin secret key. */
  identityKey: string | null;
  identityKid: string | null;
  hubToken: string | null;
  hubPrivateKey: string | null;
}

function need(name: string): string {
  const v = process.env[name];
  if (!v) throw new Error(`conformance: ${name} is required (see conformance/README section in ../README.md)`);
  return v;
}

export function loadConfig(): Config {
  const base = need("FM_BASE_URL").replace(/\/+$/, "");
  const siteKey = need("FM_SITE_KEY");
  const m = /^fms_pk_([a-z0-9]{8,32})_/.exec(siteKey);
  if (!m) throw new Error("conformance: FM_SITE_KEY must look like fms_pk_<site_id>_<random>");
  return {
    base,
    siteKey,
    siteId: m[1],
    origin: need("FM_ORIGIN"),
    badOrigin: process.env.FM_BAD_ORIGIN ?? "https://not-allowed.example.invalid",
    secretKey: process.env.FM_SECRET_KEY || null,
    identityKey: process.env.FM_IDENTITY_KEY || null,
    identityKid: process.env.FM_IDENTITY_KID || null,
    hubToken: process.env.FM_HUB_TOKEN || null,
    hubPrivateKey: process.env.FM_HUB_PRIVATE_KEY || null,
  };
}

export const cfg = loadConfig();
export const hasIdentity = cfg.identityKey !== null && cfg.identityKid !== null;
export const hasAdmin = cfg.secretKey !== null;
export const hasHub = cfg.hubToken !== null && cfg.hubPrivateKey !== null;

/** §2: `{base}` may carry a path prefix; URLs are built by string concatenation, never URL resolution. */
export function url(path: string, query: Record<string, string> = {}): string {
  if (!path.startsWith("/v1/")) throw new Error(`path must start with /v1/: ${path}`);
  const qs = new URLSearchParams(query).toString();
  return `${cfg.base}${path}${qs ? `?${qs}` : ""}`;
}

/** Path + query as the server sees it (with the base prefix), for hub signatures. */
export function signedPath(fullUrl: string): string {
  const u = new URL(fullUrl);
  return u.pathname + u.search;
}

export const newVisitor = () => randomBytes(16).toString("base64url");
export const rand = (n = 8) => randomBytes(n).toString("base64url");

export interface VisitorReq {
  method?: string;
  body?: unknown;
  token?: string;
  visitor?: string;
  origin?: string | null;
  query?: Record<string, string>;
  headers?: Record<string, string>;
}

export function visitor(path: string, o: VisitorReq = {}): Promise<Response> {
  const headers: Record<string, string> = { ...(o.headers ?? {}) };
  if (o.origin !== null) headers.Origin = o.origin ?? cfg.origin;
  if (o.token) headers.Authorization = `Bearer ${o.token}`;
  if (o.visitor) headers["X-FM-Visitor"] = o.visitor;
  if (o.body !== undefined) headers["Content-Type"] = "application/json";
  return fetch(url(path, { ...(o.query ?? {}), site: cfg.siteKey }), {
    method: o.method ?? "GET",
    headers,
    body: o.body === undefined ? undefined : JSON.stringify(o.body),
  });
}

export async function code(res: Response): Promise<string> {
  const b = (await res.json()) as { error?: { code?: string } };
  return b.error?.code ?? "";
}

export interface ThreadT {
  id: string;
  status: string;
  verified: boolean;
  display_name: string | null;
  notify_email_set: boolean;
  notify_email_confirmed: boolean;
  created_at: string;
  last_activity_at: string;
  expires_at: string;
}
export interface MessageT {
  id: string;
  thread_id: string;
  author: string;
  text: string;
  created_at: string;
  client_msg_id: string | null;
}

export async function newThread(text = `hello ${rand()}`, extra: Record<string, unknown> = {}) {
  const v = newVisitor();
  const res = await visitor("/v1/threads", { method: "POST", visitor: v, body: { text, ...extra } });
  if (res.status !== 201) throw new Error(`create thread: ${res.status} ${await res.text()}`);
  const body = (await res.json()) as { thread: ThreadT; thread_token: string; message: MessageT };
  return { ...body, visitor: v };
}

// ------------------------------------------------------------ identity (§8)

/** Signs like a site server: HS256 with the identity key, `kid` in the header unless `header` sets its own. */
export function identityToken(
  claims: Record<string, unknown> = {},
  header: Record<string, unknown> = { alg: "HS256", typ: "JWT" },
  key = cfg.identityKey,
): string {
  if (!key || !cfg.identityKid) throw new Error("identity profile needs FM_IDENTITY_KEY and FM_IDENTITY_KID");
  const enc = (o: unknown) => Buffer.from(JSON.stringify(o)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  const h = enc({ kid: cfg.identityKid, ...header });
  const p = enc({ aud: "floaterm-messenger", site: cfg.siteId, sub: `user-${rand()}`, iat: now, exp: now + 300, jti: randomUUID(), ...claims });
  return `${h}.${p}.${createHmac("sha256", key).update(`${h}.${p}`).digest("base64url")}`;
}

export function admin(path: string, method = "GET", query: Record<string, string> = {}, extra: Record<string, string> = {}): Promise<Response> {
  if (!cfg.secretKey) throw new Error("admin profile needs FM_SECRET_KEY");
  return fetch(url(path, query), { method, headers: { Authorization: `Bearer ${cfg.secretKey}`, ...extra } });
}

// ------------------------------------------------------------ hub (§10)

export function hubHeaders(method: string, fullUrl: string, body = ""): Record<string, string> {
  if (!cfg.hubToken || !cfg.hubPrivateKey) throw new Error("hub profile needs FM_HUB_TOKEN and FM_HUB_PRIVATE_KEY");
  const key = createPrivateKey({ key: Buffer.from(cfg.hubPrivateKey, "base64url"), format: "der", type: "pkcs8" });
  const ts = String(Math.floor(Date.now() / 1000));
  const nonce = rand(16);
  const digest = createHash("sha256").update(body).digest("hex");
  const signed = ["FMHUB1", method.toUpperCase(), signedPath(fullUrl), ts, nonce, digest].join("\n");
  return {
    Authorization: `Bearer ${cfg.hubToken}`,
    "X-FM-Timestamp": ts,
    "X-FM-Nonce": nonce,
    "X-FM-Signature": sign(null, Buffer.from(signed), key).toString("base64url"),
  };
}

export function hub(method: string, path: string, body?: unknown, query: Record<string, string> = {}, extra: Record<string, string> = {}): Promise<Response> {
  const full = url(path, query);
  const raw = body === undefined ? "" : JSON.stringify(body);
  const headers: Record<string, string> = { ...hubHeaders(method, full, raw), ...extra };
  if (body !== undefined) headers["Content-Type"] = "application/json";
  return fetch(full, { method, headers, body: body === undefined ? undefined : raw });
}

export async function ownerReply(threadId: string, text: string, approvalId = `ap_${rand(12)}`): Promise<Response> {
  return hub("POST", `/v1/hub/sites/${cfg.siteId}/threads/${threadId}/replies`, { text, approval_id: approvalId });
}

// ------------------------------------------------------------ sockets

export interface Frames {
  ws: WebSocket;
  frames: Record<string, unknown>[];
  waitFor(pred: (f: Record<string, unknown>) => boolean, ms?: number): Promise<Record<string, unknown>>;
  closed: Promise<number>;
}

/** Node's WebSocket (undici) accepts non-standard headers, which we need for Origin and hub signatures. */
export function openSocket(fullUrl: string, headers: Record<string, string>): Promise<Frames> {
  const wsUrl = fullUrl.replace(/^http/, "ws");
  const Ctor = WebSocket as unknown as new (u: string, o: { headers: Record<string, string> }) => WebSocket;
  const ws = new Ctor(wsUrl, { headers });
  const frames: Record<string, unknown>[] = [];
  ws.addEventListener("message", (e) => frames.push(JSON.parse(String(e.data))));
  const closed = new Promise<number>((resolve) => ws.addEventListener("close", (e) => resolve(e.code)));
  const waitFor = async (pred: (f: Record<string, unknown>) => boolean, ms = 5000) => {
    const end = Date.now() + ms;
    while (Date.now() < end) {
      const f = frames.find(pred);
      if (f) return f;
      await new Promise((r) => setTimeout(r, 20));
    }
    throw new Error(`frame not received; got ${JSON.stringify(frames).slice(0, 500)}`);
  };
  return new Promise((resolve, reject) => {
    ws.addEventListener("open", () => resolve({ ws, frames, waitFor, closed }));
    ws.addEventListener("error", () => reject(new Error("socket failed to open")));
  });
}

let metaCache: { features: Record<string, boolean> } | null = null;
export async function meta(): Promise<{ features: Record<string, boolean> }> {
  if (!metaCache) metaCache = (await (await fetch(url("/v1/meta"))).json()) as { features: Record<string, boolean> };
  return metaCache;
}
export async function feature(name: "live" | "hub_socket"): Promise<boolean> {
  return (await meta()).features?.[name] !== false;
}
