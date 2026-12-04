// Credentials, CORS/origin rules, hub request signing, identity tokens.
import { SELF, env } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { b64urlEncode, randomToken } from "../src/crypto";
import {
  BASE,
  ORIGIN,
  adminFetch,
  createSite,
  createThread,
  errorCode,
  hubFetch,
  identityToken,
  linkCode,
  linkHub,
  setup,
  signedHeaders,
  visitorFetch,
} from "./helpers";

describe("CORS and origin", () => {
  it("requires an Origin on visitor routes", async () => {
    const { site } = await setup();
    const res = await visitorFetch(site, "/v1/site/config", { origin: null });
    expect(res.status).toBe(403);
    expect(await errorCode(res)).toBe("origin_required");
  });

  it("rejects origins that are not on the allow-list, without CORS headers", async () => {
    const { site } = await setup();
    for (const origin of ["https://evil.example", "http://shop.example.com", "https://shop.example.com.evil.example", "null"]) {
      const res = await visitorFetch(site, "/v1/site/config", { origin });
      expect(res.status, origin).toBe(403);
      expect(res.headers.get("Access-Control-Allow-Origin")).toBeNull();
    }
  });

  it("answers preflight only for allowed origins", async () => {
    const { site } = await setup();
    const ok = await visitorFetch(site, "/v1/threads", { method: "OPTIONS" });
    expect(ok.status).toBe(204);
    expect(ok.headers.get("Access-Control-Allow-Origin")).toBe(ORIGIN);
    expect(ok.headers.get("Access-Control-Allow-Headers")).toContain("X-FM-Visitor");
    expect(ok.headers.get("Access-Control-Allow-Credentials")).toBeNull();
    const bad = await visitorFetch(site, "/v1/threads", { method: "OPTIONS", origin: "https://evil.example" });
    expect(bad.status).toBe(403);
    expect(bad.headers.get("Access-Control-Allow-Origin")).toBeNull();
  });

  it("keeps CORS headers on errors for allowed origins so the widget can read the code", async () => {
    const { site } = await setup();
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", body: { text: "hi" } });
    expect(await errorCode(res)).toBe("missing_visitor");
    expect(res.headers.get("Access-Control-Allow-Origin")).toBe(ORIGIN);
  });

  it("hub and admin routes refuse any browser Origin and never send CORS headers", async () => {
    const { hub, site } = await setup();
    const h = await hubFetch(hub, "GET", "/v1/hub/sites", undefined, { Origin: ORIGIN });
    expect(h.status).toBe(403);
    expect(await errorCode(h)).toBe("origin_forbidden");
    expect(h.headers.get("Access-Control-Allow-Origin")).toBeNull();
    const fetchSite = await hubFetch(hub, "GET", "/v1/hub/sites", undefined, { "Sec-Fetch-Site": "cross-site" });
    expect(fetchSite.status).toBe(403);
    const a = await adminFetch(site.secretKey, "GET", "/v1/admin/threads", { Origin: ORIGIN });
    expect(a.status).toBe(403);
    expect(await errorCode(a)).toBe("origin_forbidden");
    const pre = await SELF.fetch(`${BASE}/v1/hub/sites`, { method: "OPTIONS", headers: { Origin: ORIGIN } });
    expect(pre.status).toBe(403);
    expect(pre.headers.get("Access-Control-Allow-Origin")).toBeNull();
  });

  it("allows localhost over http only when registered", async () => {
    const { site } = await setup({ origins: ["http://localhost:3000"] });
    expect((await visitorFetch(site, "/v1/site/config", { origin: "http://localhost:3000" })).status).toBe(200);
    expect((await visitorFetch(site, "/v1/site/config", { origin: "http://localhost:4000" })).status).toBe(403);
    const hub = await linkHub();
    const bad = await hubFetch(hub, "POST", "/v1/hub/sites", { name: "x", origins: ["http://shop.example.com"] });
    expect(await errorCode(bad)).toBe("bad_request");
  });
});

describe("site key and thread token", () => {
  it("rejects missing and unknown site keys", async () => {
    const res = await SELF.fetch(`${BASE}/v1/site/config`, { headers: { Origin: ORIGIN } });
    expect(await errorCode(res)).toBe("missing_site");
    const unk = await SELF.fetch(`${BASE}/v1/site/config?site=fms_pk_abcdefgh_${randomToken(18)}`, { headers: { Origin: ORIGIN } });
    expect(unk.status).toBe(401);
    expect(await errorCode(unk)).toBe("invalid_site_key");
  });

  it("a secret key is never accepted as a site key", async () => {
    const { site } = await setup();
    const res = await SELF.fetch(`${BASE}/v1/site/config?site=${site.secretKey}`, { headers: { Origin: ORIGIN } });
    expect(await errorCode(res)).toBe("invalid_site_key");
  });

  it("thread routes need the thread's own token; other tokens look like not found", async () => {
    const { site } = await setup();
    const a = await createThread(site, "a");
    const b = await createThread(site, "b");
    const none = await visitorFetch(site, `/v1/threads/${a.thread.id}`);
    expect(none.status).toBe(401);
    const other = await visitorFetch(site, `/v1/threads/${a.thread.id}/messages`, { token: b.thread_token });
    expect(other.status).toBe(404);
    const own = await visitorFetch(site, `/v1/threads/${a.thread.id}`, { token: a.thread_token });
    expect(own.status).toBe(200);
  });

  it("a thread token from one site does not work on another site", async () => {
    const one = await setup();
    const two = await createSite(one.hub);
    const t = await createThread(one.site, "a");
    const res = await visitorFetch(two, `/v1/threads/${t.thread.id}`, { token: t.thread_token });
    expect(res.status).toBe(404);
  });
});

describe("hub credential", () => {
  it("link codes are single use and must be valid", async () => {
    const kp = (await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"])) as CryptoKeyPair;
    const pub = b64urlEncode(new Uint8Array((await crypto.subtle.exportKey("raw", kp.publicKey)) as ArrayBuffer));
    const code = await linkCode();
    const link = (link_code: string) =>
      SELF.fetch(`${BASE}/v1/hub/link`, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ link_code, public_key: pub }) });
    expect((await link(code)).status).toBe(201);
    const again = await link(code);
    expect(again.status).toBe(409);
    expect(await errorCode(again)).toBe("link_code_used");
    expect((await link(await linkCode(-10))).status).toBe(401);
    const forged = code.replace(/_[^_]+$/, `_${"A".repeat(43)}`);
    expect((await link(forged)).status).toBe(401);
  });

  it("rejects bad tokens, stale timestamps, replayed nonces and bad signatures", async () => {
    const hub = await linkHub();
    const path = "/v1/hub/sites";
    const good = await signedHeaders(hub, "GET", path);
    expect((await SELF.fetch(`${BASE}${path}`, { headers: good })).status).toBe(200);

    const replay = await SELF.fetch(`${BASE}${path}`, { headers: good });
    expect(await errorCode(replay)).toBe("replayed_request");

    const stale = await signedHeaders(hub, "GET", path);
    stale["X-FM-Timestamp"] = String(Math.floor(Date.now() / 1000) - 1000);
    expect(await errorCode(await SELF.fetch(`${BASE}${path}`, { headers: stale }))).toBe("stale_request");

    const wrongPath = await signedHeaders(hub, "GET", "/v1/hub/audit");
    expect(await errorCode(await SELF.fetch(`${BASE}${path}`, { headers: wrongPath }))).toBe("bad_signature");

    const other = await linkHub();
    const otherSig = await signedHeaders(other, "GET", path);
    const mixed = { ...(await signedHeaders(hub, "GET", path)), "X-FM-Signature": otherSig["X-FM-Signature"] };
    expect(await errorCode(await SELF.fetch(`${BASE}${path}`, { headers: mixed }))).toBe("bad_signature");

    const badToken = { ...(await signedHeaders(hub, "GET", path)), Authorization: `Bearer fmh_${hub.hubId}_${randomToken(32)}` };
    expect(await errorCode(await SELF.fetch(`${BASE}${path}`, { headers: badToken }))).toBe("unauthorized");
  });

  it("the signature covers the body", async () => {
    const hub = await linkHub();
    const body = JSON.stringify({ name: "Shop", origins: [ORIGIN] });
    const headers = await signedHeaders(hub, "POST", "/v1/hub/sites", body);
    const tampered = JSON.stringify({ name: "Shop", origins: ["https://evil.example"] });
    const res = await SELF.fetch(`${BASE}/v1/hub/sites`, {
      method: "POST",
      headers: { ...headers, "Content-Type": "application/json" },
      body: tampered,
    });
    expect(await errorCode(res)).toBe("bad_signature");
  });

  it("visitors and site keys cannot post owner replies", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const res = await SELF.fetch(`${BASE}/v1/hub/sites/${site.siteId}/threads/${t.thread.id}/replies`, {
      method: "POST",
      headers: { Authorization: `Bearer ${t.thread_token}`, "Content-Type": "application/json" },
      body: JSON.stringify({ text: "fake owner", approval_id: "ap_12345678" }),
    });
    expect(res.status).toBe(401);
    const viaSecret = await SELF.fetch(`${BASE}/v1/hub/sites/${site.siteId}/threads/${t.thread.id}/replies`, {
      method: "POST",
      headers: { Authorization: `Bearer ${site.secretKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({ text: "fake owner", approval_id: "ap_12345678" }),
    });
    expect(viaSecret.status).toBe(401);
  });
});

describe("secret key", () => {
  it("authenticates admin routes and rotates with a 10 minute grace", async () => {
    const { site } = await setup();
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(200);
    expect((await adminFetch(`fms_sk_${site.siteId}_${randomToken(32)}`, "GET", "/v1/admin/threads")).status).toBe(401);
    expect((await adminFetch(site.siteKey, "GET", "/v1/admin/threads")).status).toBe(401);

    const rot = await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate");
    const body = (await rot.json()) as { secret_key: string; previous_valid_until: string };
    expect(body.secret_key).toMatch(/^fms_sk_/);
    expect(Date.parse(body.previous_valid_until) - Date.now()).toBeGreaterThan(9 * 60_000);
    expect((await adminFetch(body.secret_key, "GET", "/v1/admin/threads")).status).toBe(200);
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(200);

    // Grace over: old key stops working.
    await env.DB.prepare("UPDATE sites SET prev_secret_until = ? WHERE site_id = ?").bind(Date.now() - 1, site.siteId).run();
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(401);
  });
});

describe("identity token", () => {
  const sub = "user-42";

  it("binds a verified identity at thread creation and shows it to the hub only", async () => {
    const { hub, site } = await setup();
    const jwt = await identityToken(site, { site: site.siteId, sub, name: "Kim" });
    const t = await createThread(site, "hi", { identity: jwt });
    expect(t.thread.verified).toBe(true);
    expect(JSON.stringify(t)).not.toContain(sub);
    const list = (await (await hubFetch(hub, "GET", `/v1/hub/sites/${site.siteId}/threads`)).json()) as {
      threads: { identity: { sub: string; name: string } }[];
    };
    expect(list.threads[0].identity).toMatchObject({ sub, name: "Kim" });
  });

  it("rejects bad signatures, alg none, wrong aud/site, expiry and long lifetimes", async () => {
    const { site } = await setup();
    const now = Math.floor(Date.now() / 1000);
    const cases: [string, Promise<string>][] = [
      ["identity_invalid", identityToken({ identityKey: `fms_ik_${randomToken(32)}`, identityKid: site.identityKid }, { site: site.siteId, sub })],
      ["identity_invalid", identityToken(site, { site: site.siteId, sub }, { alg: "none", typ: "JWT" })],
      ["identity_invalid", identityToken(site, { site: site.siteId, sub }, { alg: "HS512", typ: "JWT" })],
      ["identity_invalid", identityToken(site, { site: site.siteId, sub, aud: "other" })],
      ["identity_invalid", identityToken(site, { site: "zzzzzzzzzzzz", sub })],
      ["identity_invalid", identityToken(site, { site: site.siteId })],
      ["identity_invalid", identityToken(site, { site: site.siteId, sub, jti: "short" })],
      ["identity_expired", identityToken(site, { site: site.siteId, sub, iat: now - 400, exp: now - 100 })],
      ["identity_expired", identityToken(site, { site: site.siteId, sub, iat: now, exp: now + 601 })],
      ["identity_expired", identityToken(site, { site: site.siteId, sub, iat: now + 300, exp: now + 600 })],
    ];
    for (const [code, tokenP] of cases) {
      const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: randomToken(16), body: { text: "hi", identity: await tokenP } });
      expect(await errorCode(res), code).toBe(code);
    }
    const garbage = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: randomToken(16), body: { text: "hi", identity: "a.b.c" } });
    expect(await errorCode(garbage)).toBe("identity_invalid");
  });

  it("is single use (jti replay protection)", async () => {
    const { site } = await setup();
    const jwt = await identityToken(site, { site: site.siteId, sub });
    await createThread(site, "hi", { identity: jwt });
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: randomToken(16), body: { text: "again", identity: jwt } });
    expect(res.status).toBe(401);
    expect(await errorCode(res)).toBe("identity_replayed");
  });

  it("resume returns the user's threads with fresh tokens across devices", async () => {
    const { site } = await setup();
    const t = await createThread(site, "from phone", { identity: await identityToken(site, { site: site.siteId, sub }) });
    await createThread(site, "anonymous");
    const res = await visitorFetch(site, "/v1/identity/resume", {
      method: "POST",
      body: { identity: await identityToken(site, { site: site.siteId, sub }) },
    });
    const body = (await res.json()) as { threads: { thread: { id: string }; thread_token: string }[] };
    expect(body.threads.map((x) => x.thread.id)).toEqual([t.thread.id]);
    expect(body.threads[0].thread_token).not.toBe(t.thread_token);
    const read = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { token: body.threads[0].thread_token });
    expect(read.status).toBe(200);
    // The original token still works too.
    expect((await visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token })).status).toBe(200);
  });

  it("identify binds a later login and refuses a different user", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const ok = await visitorFetch(site, `/v1/threads/${t.thread.id}/identify`, {
      method: "POST",
      token: t.thread_token,
      body: { identity: await identityToken(site, { site: site.siteId, sub }) },
    });
    expect(((await ok.json()) as { thread: { verified: boolean } }).thread.verified).toBe(true);
    const conflict = await visitorFetch(site, `/v1/threads/${t.thread.id}/identify`, {
      method: "POST",
      token: t.thread_token,
      body: { identity: await identityToken(site, { site: site.siteId, sub: "someone-else" }) },
    });
    expect(await errorCode(conflict)).toBe("identity_conflict");
  });

  it("rotating the admin secret does not touch identity tokens", async () => {
    const { site } = await setup();
    await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate");
    const t = await createThread(site, "hi", { identity: await identityToken(site, { site: site.siteId, sub }) });
    expect(t.thread.verified).toBe(true);
  });
});
