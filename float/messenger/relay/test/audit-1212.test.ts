// Regression tests for cloud audit 1212.
import { SELF, env, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { randomToken } from "../src/crypto";
import { getSite, resetMissBudget } from "../src/registry";
import type { SiteDO } from "../src/site-do";
import { BASE, adminFetch, createThread, errorCode, hubFetch, identityToken, newVisitor, pull, setup, visitorFetch } from "./helpers";

afterEach(() => {
  resetMissBudget();
  vi.restoreAllMocks();
});

const B32 = "abcdefghijklmnopqrstuvwxyz234567";
const randId = () => Array.from(crypto.getRandomValues(new Uint8Array(12)), (b) => B32[b & 31]).join("");

async function burnMissBudget() {
  for (let i = 0; i < 100; i++) {
    await SELF.fetch(`${BASE}/v1/site/config?site=fms_pk_${randId()}_${randomToken(18)}`, { headers: { Origin: "https://x.example" } });
  }
}

describe("unknown-id miss budget", () => {
  it("does not make a real site look unknown: signed hub calls still work, others get a retryable 429", async () => {
    resetMissBudget();
    const { hub, site } = await setup();
    await burnMissBudget();
    const hubThreads = await hubFetch(hub, "GET", `/v1/hub/sites/${site.siteId}/threads`);
    expect(hubThreads.status).toBe(200);
    const cfg = await visitorFetch(site, "/v1/site/config");
    expect([200, 429]).toContain(cfg.status);
    if (cfg.status !== 200) expect(await errorCode(cfg)).toBe("rate_limited");
    const admin = await adminFetch(site.secretKey, "GET", "/v1/admin/threads");
    expect([200, 429]).toContain(admin.status);
  });

  it("a hub PATCH on a cached site answers with the updated site, not 500", async () => {
    resetMissBudget();
    const { hub, site } = await setup();
    expect((await visitorFetch(site, "/v1/site/config")).status).toBe(200);
    await burnMissBudget();
    const res = await hubFetch(hub, "PATCH", `/v1/hub/sites/${site.siteId}`, { greeting: "changed" });
    expect(res.status).toBe(200);
    resetMissBudget();
    expect((await getSite(env.DB, site.siteId, true))?.settings.greeting).toBe("changed");
  });
});

describe("outbox retry", () => {
  it("a failed hub enqueue is retried by the next alarm even when the daily pass is not due", async () => {
    const { hub, site } = await setup();
    await createThread(site, "first");
    const stub = env.SITES.get(env.SITES.idFromName(site.siteId));
    await runInDurableObject(stub, async (_o: SiteDO, state) => {
      state.storage.sql.exec("INSERT OR REPLACE INTO meta (k, v) VALUES ('retention_due', ?)", String(Date.now() + 86_400_000));
    });
    vi.spyOn(console, "error").mockImplementation(() => undefined);
    const rec = (await getSite(env.DB, site.siteId, true))!;
    await runInDurableObject(stub, async (o: SiteDO) => {
      const real = (o as unknown as { env: typeof env }).env;
      (o as unknown as { env: unknown }).env = { ...real, HUBS: { idFromName: () => "x", get: () => ({ enqueue: async () => { throw new Error("hub down"); } }) } };
      const r = await o.createThread(rec, { visitorId: newVisitor(), ipHash: "iph", text: "retried", clientMsgId: null, displayName: null, notifyEmail: null, identity: undefined, confirmBase: BASE });
      expect(r.ok).toBe(true);
      (o as unknown as { env: unknown }).env = real;
    });
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    const outbox = await runInDurableObject(stub, async (_o: SiteDO, state) => state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM outbox").one().n);
    expect(outbox).toBe(0);
    const q = await pull(hub);
    const texts = q.events.map((e) => (e.event as { message?: { text: string } }).message?.text);
    expect(texts).toContain("retried");
  });
});

describe("admin delete by sub", () => {
  it("normalizes the sub selector the same way identity tokens are normalized", async () => {
    const { site } = await setup();
    const sub = " café-42 ";
    const t = await createThread(site, "x", { identity: await identityToken(site, { site: site.siteId, sub }) });
    expect(t.thread.verified).toBe(true);
    const del = await adminFetch(site.secretKey, "DELETE", `/v1/admin/visitors/${encodeURIComponent(`sub:${sub}`)}`);
    expect(await del.json()).toEqual({ deleted_threads: 1 });
  });
});
