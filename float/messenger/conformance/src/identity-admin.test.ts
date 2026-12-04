// Profiles "identity" (§8, needs FM_IDENTITY_KEY + FM_IDENTITY_KID) and "admin" (§9, needs FM_SECRET_KEY).
import { describe, expect, it } from "vitest";
import { admin, cfg, code, hasAdmin, hasIdentity, identityToken, newThread, newVisitor, rand, url, visitor, type ThreadT } from "./client";

describe.skipIf(!hasIdentity)("§8 identity tokens", () => {
  it("a valid token marks the thread verified", async () => {
    const t = await newThread("verified hi", { identity: identityToken({ name: "Kim" }) });
    expect(t.thread.verified).toBe(true);
  });

  it("refuses bad tokens", async () => {
    const now = Math.floor(Date.now() / 1000);
    const wrongKey = `fms_ik_${rand(32)}`;
    const cases: [string, string][] = [
      ["identity_invalid", identityToken({}, undefined, wrongKey)],
      ["identity_invalid", identityToken({}, { alg: "HS256", typ: "JWT", kid: undefined })],
      ["identity_invalid", identityToken({}, { alg: "HS256", typ: "JWT", kid: "ik_not_a_kid" })],
      ["identity_invalid", identityToken({}, { alg: "none", typ: "JWT" })],
      ["identity_invalid", identityToken({}, { alg: "HS512", typ: "JWT" })],
      ["identity_invalid", identityToken({ aud: "other" })],
      ["identity_invalid", identityToken({ site: "zzzzzzzzzzzz" })],
      ["identity_invalid", identityToken({ sub: undefined })],
      ["identity_invalid", "a.b.c"],
      ["identity_expired", identityToken({ iat: now - 400, exp: now - 100 })],
      ["identity_expired", identityToken({ iat: now, exp: now + 601 })],
    ];
    // The admin secret key is not an identity key: a token signed with it fails (§8).
    if (cfg.secretKey) cases.push(["identity_invalid", identityToken({}, undefined, cfg.secretKey)]);
    for (const [want, token] of cases) {
      const r = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", identity: token } });
      expect(await code(r), token.slice(0, 40)).toBe(want);
    }
  });

  it("a token is single use", async () => {
    const jwt = identityToken();
    await newThread("once", { identity: jwt });
    const r = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "twice", identity: jwt } });
    expect(await code(r)).toBe("identity_replayed");
  });

  it("resume returns the user's threads with fresh thread tokens", async () => {
    const sub = `user-${rand()}`;
    const t = await newThread("from phone", { identity: identityToken({ sub }) });
    const r = await visitor("/v1/identity/resume", { method: "POST", body: { identity: identityToken({ sub }) } });
    expect(r.status).toBe(200);
    const b = (await r.json()) as { threads: { thread: ThreadT; thread_token: string }[] };
    expect(b.threads.map((x) => x.thread.id)).toEqual([t.thread.id]);
    expect((await visitor(`/v1/threads/${t.thread.id}`, { token: b.threads[0].thread_token })).status).toBe(200);
  });

  it("identify binds once and refuses another user", async () => {
    const t = await newThread();
    const ok = await visitor(`/v1/threads/${t.thread.id}/identify`, { method: "POST", token: t.thread_token, body: { identity: identityToken() } });
    expect(((await ok.json()) as { thread: ThreadT }).thread.verified).toBe(true);
    const other = await visitor(`/v1/threads/${t.thread.id}/identify`, { method: "POST", token: t.thread_token, body: { identity: identityToken() } });
    expect(await code(other)).toBe("identity_conflict");
  });
});

describe.skipIf(!hasAdmin)("§9 admin API", () => {
  it("needs the secret key; the public key is refused", async () => {
    expect((await admin("/v1/admin/threads")).status).toBe(200);
    const pub = await fetch(url("/v1/admin/threads"), { headers: { Authorization: `Bearer ${cfg.siteKey}` } });
    expect(pub.status).toBe(401);
    const wrong = await fetch(url("/v1/admin/threads"), { headers: { Authorization: `Bearer fms_sk_${cfg.siteId}_${rand(32)}` } });
    expect(wrong.status).toBe(401);
  });

  it("export pages threads with messages and never includes notification addresses", async () => {
    const address = ["export", "example.invalid"].join("@");
    const marker = `export ${rand()}`;
    const t = await newThread(marker);
    await visitor(`/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: address } });
    let after: string | null = null;
    let found = false;
    for (let i = 0; i < 50 && !found; i++) {
      const res: Response = await admin("/v1/admin/threads", "GET", { limit: "50", ...(after ? { after } : {}) });
      const text = await res.text();
      expect(text).not.toContain(address);
      found = text.includes(marker);
      const page = JSON.parse(text) as { next_cursor: string | null; has_more: boolean };
      if (!page.has_more) break;
      after = page.next_cursor;
    }
    expect(found).toBe(true);
  });

  it("deletes a thread and a visitor's data", async () => {
    const a = await newThread();
    expect((await admin(`/v1/admin/threads/${a.thread.id}`, "DELETE")).status).toBe(204);
    expect((await visitor(`/v1/threads/${a.thread.id}`, { token: a.thread_token })).status).toBe(404);
    const b = await newThread();
    const del = await admin(`/v1/admin/visitors/${encodeURIComponent(`visitor:${b.visitor}`)}`, "DELETE");
    expect(del.status).toBe(200);
    expect(((await del.json()) as { deleted_threads: number }).deleted_threads).toBeGreaterThanOrEqual(1);
    expect((await visitor(`/v1/threads/${b.thread.id}`, { token: b.thread_token })).status).toBe(404);
  });
});
