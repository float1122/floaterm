// Follow-up review of L2 (double opt-in) and L4 (identity keys): MED-1, MED-2, LOW-1..3 and the tests
// the review found missing. Fake addresses are built at runtime; no key or address literal sits here.
import { SELF, env, runInDurableObject } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import { keyring, unwrapKey, wrapKey } from "../src/crypto";
import { type RateLimiter, DAY } from "../src/ratelimit";
import { getSite, invalidateSite, pruneRegistry, updateWrapped, wrappedRow } from "../src/registry";
import { rewrapSite } from "../src/routes-ops";
import { CONFIRM_PAGE_PER_MIN, CONFIRM_SITE_PER_DAY, type SiteDO } from "../src/site-do";
import { mailboxKey } from "../src/text";
import {
  type Site,
  adminFetch,
  captureConfirmations,
  confirmLink,
  createSite,
  createThread,
  errorCode,
  hubFetch,
  identityToken,
  newVisitor,
  setup,
  testAddress,
  visitorFetch,
} from "./helpers";

const siteStub = (site: Site) => env.SITES.get(env.SITES.idFromName(site.siteId));
const big = { limits: { visitor_per_min: 100, visitor_per_day: 1000, ip_per_min: 1000, ip_per_day: 100000 } };
const at = (local: string, domain: string) => [local, domain].join("@");
const putNotify = (site: Site, t: { thread: { id: string }; thread_token: string }, email: string) =>
  visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email } });
const confirmedOf = (site: Site, id: string) =>
  runInDurableObject(siteStub(site), async (_o: SiteDO, state) =>
    state.storage.sql.exec<{ notify_confirmed: number }>("SELECT notify_confirmed FROM threads WHERE id = ?", id).one().notify_confirmed,
  );
const postWith = async (site: Site, identity: string) =>
  errorCode(await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", identity } }));

describe("MED-1 the per-address budget counts one mailbox however it is spelled", () => {
  it("normalizes case, +tags, Gmail dots and NFKC look-alikes", () => {
    const base = at("janedoe", "gmail.com");
    expect(mailboxKey(at("JaneDoe", "GMAIL.com"))).toBe(base);
    expect(mailboxKey(at("janedoe+shop", "gmail.com"))).toBe(base);
    expect(mailboxKey(at("j.a.n.e.d.o.e", "gmail.com"))).toBe(base);
    expect(mailboxKey(at("jane.doe+x", "googlemail.com"))).toBe(base);
    // Fullwidth letters fold to ASCII under NFKC.
    expect(mailboxKey(at("ｊａｎｅｄｏｅ", "gmail.com"))).toBe(base);
    // Dots matter at other providers; only the +tag goes.
    expect(mailboxKey(at("jane.doe+x", "example.invalid"))).toBe(at("jane.doe", "example.invalid"));
  });

  it("spelling variants of one address share the 3-a-day budget", async () => {
    const mail = captureConfirmations();
    try {
      const { site } = await setup(big);
      const variants = [at("janedoe", "gmail.com"), at("Jane.Doe+a", "gmail.com"), at("j.a.n.e.d.o.e", "googlemail.com")];
      for (const v of variants) await createThread(site, "v", { notify_email: v });
      expect(mail.notices).toHaveLength(3);
      // A fourth spelling (fullwidth, NFKC) is the same mailbox: no mail, and a PUT is refused.
      const fourth = at("ｊａｎｅｄｏｅ+z", "gmail.com");
      const t = await createThread(site, "v4", { notify_email: fourth });
      expect(mail.notices).toHaveLength(3);
      expect(await errorCode(await putNotify(site, t, at("JANEDOE", "gmail.com")))).toBe("rate_limited");
    } finally {
      mail.restore();
    }
  });

  it("a site has a daily ceiling on confirmation mails across all addresses", async () => {
    const mail = captureConfirmations();
    try {
      const { site } = await setup(big);
      // Fill the site counter instead of sending CONFIRM_SITE_PER_DAY mails.
      await runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
        const win = Math.floor(Date.now() / 1000 / DAY);
        state.storage.sql.exec("INSERT OR REPLACE INTO rl (key, win, count) VALUES ('nc:d:site', ?, ?)", win, CONFIRM_SITE_PER_DAY);
      });
      const t = await createThread(site, "x", { notify_email: testAddress("fresh1") });
      expect(t.thread.notify_email_set).toBe(true);
      expect(mail.notices).toHaveLength(0);
      expect(await errorCode(await putNotify(site, t, testAddress("fresh2")))).toBe("rate_limited");
    } finally {
      mail.restore();
    }
  });

  it("budget counters survive the limiter's prune (day windows, nc:d: keys)", async () => {
    const mail = captureConfirmations();
    try {
      const { site } = await setup(big);
      const t = await createThread(site, "x");
      for (let i = 0; i < 3; i++) expect((await putNotify(site, t, testAddress(`pr${i}`))).status).toBe(200);
      const keys = await runInDurableObject(siteStub(site), async (o: SiteDO, state) => {
        (o as unknown as { limiter: RateLimiter }).limiter.prune(Date.now());
        return state.storage.sql.exec<{ key: string }>("SELECT key FROM rl WHERE key LIKE 'nc:%'").toArray().map((r) => r.key);
      });
      expect(keys.length).toBeGreaterThanOrEqual(3);
      for (const k of keys) expect(k.startsWith("nc:d:")).toBe(true);
      expect(await errorCode(await putNotify(site, t, testAddress("pr3")))).toBe("rate_limited");
    } finally {
      mail.restore();
    }
  });
});

describe("confirm tokens are bound to their site and thread", () => {
  it("another site's token, or another thread's, confirms nothing else", async () => {
    const mail = captureConfirmations();
    try {
      const { hub, site } = await setup(big);
      const other = await createSite(hub, big);
      const a = await createThread(site, "a", { notify_email: testAddress("bind-a") });
      const b = await createThread(site, "b", { notify_email: testAddress("bind-b") });
      const [linkA] = mail.notices.filter((n) => n.threadId === a.thread.id).map((n) => n.confirmUrl);

      // Site A's token sent with site B's id is unknown there.
      const swapped = new URL(linkA);
      swapped.searchParams.set("site", other.siteId);
      expect((await confirmLink(swapped.toString())).status).toBe(400);
      expect(await confirmedOf(site, a.thread.id)).toBe(0);

      // Thread A's token confirms thread A only.
      expect((await confirmLink(linkA)).status).toBe(200);
      expect(await confirmedOf(site, a.thread.id)).toBe(1);
      expect(await confirmedOf(site, b.thread.id)).toBe(0);
    } finally {
      mail.restore();
    }
  });
});

describe("LOW-3 the confirm page is limited per IP", () => {
  it("refuses an IP past the per-minute views; other IPs still see the page", async () => {
    const mail = captureConfirmations();
    try {
      const { site } = await setup(big);
      await createThread(site, "x", { notify_email: testAddress("getlimit") });
      const url = mail.notices[0].confirmUrl;
      const view = (ip: string) => SELF.fetch(url, { headers: { "CF-Connecting-IP": ip } });
      for (let i = 0; i < CONFIRM_PAGE_PER_MIN; i++) expect((await view("192.0.2.10")).status).toBe(200);
      const over = await view("192.0.2.10");
      expect(over.status).toBe(429);
      expect(await errorCode(over)).toBe("rate_limited");
      expect((await view("198.51.100.20")).status).toBe(200);
    } finally {
      mail.restore();
    }
  });
});

describe("identity tokens are bound to their site", () => {
  it("a token signed with another site's key and kid is refused", async () => {
    const { hub, site } = await setup();
    const other = await createSite(hub);
    expect(await postWith(site, await identityToken(other, { site: site.siteId, sub: "x" }))).toBe("identity_invalid");
    // Our key with the other site's kid fails as well.
    expect(await postWith(site, await identityToken({ identityKey: site.identityKey, identityKid: other.identityKid }, { site: site.siteId, sub: "x" }))).toBe(
      "identity_invalid",
    );
  });
});

describe("LOW-1 / LOW-2 key rotation", () => {
  it("a second non-immediate rotation inside the grace window is refused; immediate always works", async () => {
    const { hub, site } = await setup();
    expect((await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate-identity")).status).toBe(200);
    const again = await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate-identity");
    expect(again.status).toBe(429);
    expect(await errorCode(again)).toBe("rate_limited");
    expect(Number(again.headers.get("Retry-After"))).toBeGreaterThan(500);
    const imm = await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-identity-key`, { immediate: true });
    expect(imm.status).toBe(200);

    // Same rule for the admin secret.
    const s1 = (await (await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate")).json()) as { secret_key: string };
    expect((await adminFetch(s1.secret_key, "POST", "/v1/admin/keys/rotate")).status).toBe(429);
    expect((await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-secret`, { immediate: true })).status).toBe(200);
  });

  it("two rotations at once: one wins, the other is refused, and no key is lost", async () => {
    const { site } = await setup();
    const [r1, r2] = await Promise.all([
      adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate-identity"),
      adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate-identity"),
    ]);
    expect([r1.status, r2.status].sort()).toEqual([200, 429]);
    const won = (await (r1.status === 200 ? r1 : r2).json()) as { identity_key: string; identity_kid: string; previous_kid: string };
    expect(won.previous_kid).toBe(site.identityKid);
    // Both the new key and the original (in grace) still verify.
    const ok = async (signer: { identityKey: string; identityKid: string }) =>
      (await createThread(site, "hi", { identity: await identityToken(signer, { site: site.siteId, sub: `c${Math.random()}` }) })).thread.verified;
    expect(await ok({ identityKey: won.identity_key, identityKid: won.identity_kid })).toBe(true);
    expect(await ok(site)).toBe(true);
  });

  it("immediate rotation and the daily prune clear the old keys' stored copies", async () => {
    const { hub, site } = await setup();
    const prevCols = async () =>
      (await env.DB.prepare(
        "SELECT prev_secret_hash, prev_secret_wrapped, prev_identity_kid, prev_identity_key_wrapped FROM sites WHERE site_id = ?",
      )
        .bind(site.siteId)
        .first<Record<string, string | null>>())!;

    // Immediate: nothing of the old key stays.
    await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-identity-key`, { immediate: true });
    await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-secret`, { immediate: true });
    expect(await prevCols()).toEqual({ prev_secret_hash: null, prev_secret_wrapped: null, prev_identity_kid: null, prev_identity_key_wrapped: null });

    // Grace: kept until it ends, then the daily prune clears it.
    await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-identity-key`);
    await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-secret`);
    const during = await prevCols();
    for (const v of Object.values(during)) expect(v).not.toBeNull();
    await pruneRegistry(env.DB);
    expect(await prevCols()).toEqual(during);
    await env.DB.prepare("UPDATE sites SET prev_secret_until = ?, prev_identity_until = ? WHERE site_id = ?")
      .bind(Date.now() - 1, Date.now() - 1, site.siteId)
      .run();
    await pruneRegistry(env.DB);
    expect(await prevCols()).toEqual({ prev_secret_hash: null, prev_secret_wrapped: null, prev_identity_kid: null, prev_identity_key_wrapped: null });
  });
});

describe("MED-2 the MASTER_KEY re-wrap never brings back a rotated-out key", () => {
  it("a rotation between the re-wrap's read and write wins", async () => {
    const { hub, site } = await setup();
    // Put the site under the previous MASTER_KEY so the re-wrap has work to do.
    const cur = await keyring(env);
    const prev = await keyring({ MASTER_KEY: env.MASTER_KEY_PREVIOUS });
    const row = (await wrappedRow(env.DB, site.siteId))!;
    const toPrev = async (w: string, purpose: string) => wrapKey(prev, (await unwrapKey(cur, w, purpose)).raw, purpose);
    await env.DB.prepare("UPDATE sites SET dek_wrapped = ?, secret_wrapped = ?, identity_key_wrapped = ? WHERE site_id = ?")
      .bind(
        await toPrev(row.dek_wrapped, `dek|${site.siteId}`),
        await toPrev(row.secret_wrapped, `secret|${site.siteId}`),
        await toPrev(row.identity_key_wrapped as string, `identity|${site.siteId}`),
        site.siteId,
      )
      .run();
    invalidateSite(site.siteId);

    // The re-wrap reads the row...
    const stale = (await wrappedRow(env.DB, site.siteId))!;
    // ...then the identity key leaks and is rotated out at once...
    const rot = await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-identity-key`, { immediate: true });
    const fresh = (await rot.json()) as { identity_key: string; identity_kid: string };

    // ...so a write based on the stale read must not land.
    expect(await updateWrapped(env.DB, stale, stale)).toBe(false);
    // The re-wrap re-reads and re-wraps what is there now.
    expect(await rewrapSite(env, stale)).toBe(true);

    const rec = (await getSite(env.DB, site.siteId, true))!;
    expect(rec.identity_kid).toBe(fresh.identity_kid);
    expect(rec.prev_identity_key_wrapped).toBeNull();
    expect(await postWith(site, await identityToken(site, { site: site.siteId, sub: "old" }))).toBe("identity_invalid");
    const t = await createThread(site, "hi", {
      identity: await identityToken({ identityKey: fresh.identity_key, identityKid: fresh.identity_kid }, { site: site.siteId, sub: "new" }),
    });
    expect(t.thread.verified).toBe(true);
    // Everything is under the current MASTER_KEY now, and the admin secret still works.
    const after = (await wrappedRow(env.DB, site.siteId))!;
    for (const v of [after.dek_wrapped, after.secret_wrapped, after.identity_key_wrapped]) expect(v?.startsWith(`${cur.currentId}:`)).toBe(true);
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(200);
  });
});
