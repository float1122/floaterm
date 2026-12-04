// Test helpers: link a hub, sign hub requests, create sites, act as a visitor and a site server.
import { SELF, env } from "cloudflare:test";
import { b64urlEncode, hmacSha256, randomToken, sha256Hex } from "../src/crypto";
import { type ConfirmNotice, LogNotifier, registerNotifier } from "../src/notifier";

export const BASE = "https://relay.example.invalid";
export const ORIGIN = "https://shop.example.com";

/** Builds a placeholder address at a reserved domain at runtime (keeps literal addresses out of the repo). */
export function testAddress(local: string): string {
  return [local, "example.invalid"].join("@");
}

export interface Hub {
  hubId: string;
  token: string;
  privateKey: CryptoKey;
}

export interface Site {
  siteId: string;
  siteKey: string;
  secretKey: string;
  /** Identity-token signing key and its public id (§8); separate from the admin secret key. */
  identityKey: string;
  identityKid: string;
}

/** Whatever signs identity tokens in a test: a site, or a made-up key to prove it is refused. */
export type IdentitySigner = { identityKey: string; identityKid: string };

export async function linkCode(expiresInSec = 3600, nonce = randomToken(16)): Promise<string> {
  const exp = Math.floor(Date.now() / 1000) + expiresInSec;
  const mac = b64urlEncode(await hmacSha256(env.HUB_LINK_SECRET, `fml|${exp}|${nonce}`));
  return `fml_${exp}_${nonce}_${mac}`;
}

export async function linkHub(): Promise<Hub> {
  const kp = (await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"])) as CryptoKeyPair;
  const pub = new Uint8Array((await crypto.subtle.exportKey("raw", kp.publicKey)) as ArrayBuffer);
  const res = await SELF.fetch(`${BASE}/v1/hub/link`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ link_code: await linkCode(), public_key: b64urlEncode(pub), name: "test hub" }),
  });
  if (res.status !== 201) throw new Error(`link failed ${res.status} ${await res.text()}`);
  const body = (await res.json()) as { hub_id: string; hub_token: string };
  return { hubId: body.hub_id, token: body.hub_token, privateKey: kp.privateKey };
}

export async function signedHeaders(hub: Hub, method: string, pathWithQuery: string, body = ""): Promise<Record<string, string>> {
  const ts = String(Math.floor(Date.now() / 1000));
  const nonce = randomToken(16);
  const signed = ["FMHUB1", method, pathWithQuery, ts, nonce, await sha256Hex(body)].join("\n");
  const sig = await crypto.subtle.sign({ name: "Ed25519" }, hub.privateKey, new TextEncoder().encode(signed));
  return {
    Authorization: `Bearer ${hub.token}`,
    "X-FM-Timestamp": ts,
    "X-FM-Nonce": nonce,
    "X-FM-Signature": b64urlEncode(sig),
  };
}

export async function hubFetch(hub: Hub, method: string, pathWithQuery: string, body?: unknown, extra: Record<string, string> = {}) {
  const raw = body === undefined ? "" : JSON.stringify(body);
  const headers: Record<string, string> = { ...(await signedHeaders(hub, method, pathWithQuery, raw)), ...extra };
  if (body !== undefined) headers["Content-Type"] = "application/json";
  return SELF.fetch(`${BASE}${pathWithQuery}`, { method, headers, body: body === undefined ? undefined : raw });
}

export async function createSite(hub: Hub, settings: Record<string, unknown> = {}): Promise<Site> {
  const res = await hubFetch(hub, "POST", "/v1/hub/sites", {
    name: "Example Shop",
    origins: [ORIGIN],
    ...settings,
    // Test sites get roomy IP limits; explicit test limits are merged on top.
    limits: { ip_per_min: 1000, ip_reads_per_min: 1000, ip_per_day: 1000, ...((settings.limits as Record<string, number> | undefined) ?? {}) },
  });
  if (res.status !== 201) throw new Error(`site create failed ${res.status} ${await res.text()}`);
  const body = (await res.json()) as {
    site: { site_id: string; site_key: string };
    secret_key: string;
    identity_key: string;
    identity_kid: string;
  };
  return {
    siteId: body.site.site_id,
    siteKey: body.site.site_key,
    secretKey: body.secret_key,
    identityKey: body.identity_key,
    identityKid: body.identity_kid,
  };
}

export async function setup(settings: Record<string, unknown> = {}) {
  const hub = await linkHub();
  const site = await createSite(hub, settings);
  return { hub, site };
}

export function newVisitor(): string {
  return randomToken(16);
}

export interface VisitorOpts {
  method?: string;
  body?: unknown;
  token?: string;
  visitor?: string;
  origin?: string | null;
  ip?: string;
  headers?: Record<string, string>;
}

export function visitorFetch(site: Site, path: string, o: VisitorOpts = {}) {
  const headers: Record<string, string> = { ...(o.headers ?? {}) };
  if (o.origin !== null) headers.Origin = o.origin ?? ORIGIN;
  if (o.token) headers.Authorization = `Bearer ${o.token}`;
  if (o.visitor) headers["X-FM-Visitor"] = o.visitor;
  if (o.ip) headers["CF-Connecting-IP"] = o.ip;
  if (o.body !== undefined) headers["Content-Type"] = "application/json";
  const sep = path.includes("?") ? "&" : "?";
  return SELF.fetch(`${BASE}${path}${sep}site=${encodeURIComponent(site.siteKey)}`, {
    method: o.method ?? "GET",
    headers,
    body: o.body === undefined ? undefined : JSON.stringify(o.body),
  });
}

export interface Created {
  thread: { id: string; status: string; verified: boolean; notify_email_set: boolean };
  thread_token: string;
  message: { id: string; text: string };
}

export async function createThread(site: Site, text = "hello", extra: Record<string, unknown> = {}, visitor = newVisitor(), ip?: string) {
  const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor, ip, body: { text, ...extra } });
  if (res.status !== 201) throw new Error(`thread create failed ${res.status} ${await res.text()}`);
  return { ...((await res.json()) as Created), visitor };
}

/** Signs an identity token like a site server would. The header gets the signer's `kid` unless it sets its own. */
export async function identityToken(
  signer: IdentitySigner,
  claims: Record<string, unknown>,
  header: Record<string, unknown> = { alg: "HS256", typ: "JWT" },
): Promise<string> {
  const enc = (o: unknown) => b64urlEncode(new TextEncoder().encode(JSON.stringify(o)));
  const now = Math.floor(Date.now() / 1000);
  const h = enc({ kid: signer.identityKid, ...header });
  const p = enc({ aud: "floaterm-messenger", iat: now, exp: now + 300, jti: randomToken(16), ...claims });
  const sig = b64urlEncode(await hmacSha256(signer.identityKey, `${h}.${p}`));
  return `${h}.${p}.${sig}`;
}

export function adminFetch(secretKey: string, method: string, path: string, extra: Record<string, string> = {}) {
  return SELF.fetch(`${BASE}${path}`, { method, headers: { Authorization: `Bearer ${secretKey}`, ...extra } });
}

export async function errorCode(res: Response): Promise<string> {
  const body = (await res.json()) as { error?: { code: string } };
  return body.error?.code ?? "";
}

let approvalCounter = 0;
export function approvalId(): string {
  approvalCounter++;
  return `ap_${approvalCounter}_${randomToken(8)}`;
}

export async function ownerReply(hub: Hub, site: Site, threadId: string, text: string, approval = approvalId()) {
  return hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/threads/${threadId}/replies`, { text, approval_id: approval });
}

export async function pull(hub: Hub, after = 0) {
  const res = await hubFetch(hub, "GET", `/v1/hub/pull?after=${after}&wait=0`);
  return (await res.json()) as { events: { seq: number; event: Record<string, unknown> }[]; acked: number };
}

/**
 * Records confirmation mails (§16) while keeping the default log adapter's behaviour. Tests run in the same
 * isolate as the worker, so the registered adapter is the one the relay uses. Call restore() when done.
 */
export function captureConfirmations() {
  const notices: ConfirmNotice[] = [];
  const base = new LogNotifier();
  registerNotifier("log", () => ({
    name: "log",
    notifyReplyArrived: (n) => base.notifyReplyArrived(n),
    async requestConfirmation(n) {
      notices.push(n);
      await base.requestConfirmation(n);
    },
  }));
  return { notices, restore: () => registerNotifier("log", () => new LogNotifier()) };
}

/** Presses the button on the confirmation page, as the address owner would. */
export function confirmLink(confirmUrl: string, token?: string) {
  const u = new URL(confirmUrl);
  const form = new URLSearchParams({ site: u.searchParams.get("site") ?? "", t: token ?? u.searchParams.get("t") ?? "" });
  return SELF.fetch(`${u.origin}${u.pathname}`, {
    method: "POST",
    headers: { "Content-Type": "application/x-www-form-urlencoded" },
    body: form.toString(),
  });
}
