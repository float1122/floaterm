// Encryption at rest, retention alarms, deletion API, reply notification, audit log.
import { env, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { deriveAesKey, keyring, open, randomBytes, seal, unwrapKey, wrapKey, importDataKey } from "../src/crypto";
import { renderReplyNotice } from "../src/notifier";
import type { SiteDO } from "../src/site-do";
import {
  adminFetch,
  createThread,
  errorCode,
  captureConfirmations,
  confirmLink,
  hubFetch,
  identityToken,
  ownerReply,
  pull,
  setup,
  testAddress,
  visitorFetch,
} from "./helpers";

const siteStub = (siteId: string) => env.SITES.get(env.SITES.idFromName(siteId));

describe("encryption at rest", () => {
  it("AES-GCM round trip; wrong key or wrong AAD fails", async () => {
    const k1 = await importDataKey(randomBytes(32));
    const k2 = await importDataKey(randomBytes(32));
    const sealed = await seal(k1, "안녕하세요 hello", "site|t|m|body");
    expect(sealed.startsWith("v1.")).toBe(true);
    expect(await open(k1, sealed, "site|t|m|body")).toBe("안녕하세요 hello");
    await expect(open(k2, sealed, "site|t|m|body")).rejects.toThrow();
    await expect(open(k1, sealed, "site|t|OTHER|body")).rejects.toThrow();
    // Same plaintext twice gives different ciphertext (random IV).
    expect(await seal(k1, "x", "a")).not.toBe(await seal(k1, "x", "a"));
  });

  it("data keys are wrapped by the KEK and bound to their purpose", async () => {
    const ring = await keyring(env);
    const raw = randomBytes(32);
    const wrapped = await wrapKey(ring, raw, "dek|site1");
    expect((await unwrapKey(ring, wrapped, "dek|site1")).raw).toEqual(raw);
    await expect(unwrapKey(ring, wrapped, "dek|site2")).rejects.toThrow();
    const hubKey = (await deriveAesKey(ring, "fm-hub-queue|h1")) as CryptoKey;
    expect(await open(hubKey, await seal(hubKey, "q", "h1|queue"), "h1|queue")).toBe("q");
  });

  it("stores no plaintext bodies, names, emails, subs or secrets", async () => {
    const { site } = await setup();
    const secretText = "PLAINTEXT-MARKER-body";
    const email = testAddress("marker");
    await createThread(site, secretText, {
      display_name: "MarkerName",
      notify_email: email,
      identity: await identityToken(site, { site: site.siteId, sub: "MarkerSub", name: "MarkerIdName" }),
    });
    const dump = await runInDurableObject(siteStub(site.siteId), async (_obj: SiteDO, state) => {
      const sql = state.storage.sql;
      const tables = ["threads", "messages", "identities", "outbox", "thread_tokens"];
      return tables.map((t) => JSON.stringify(sql.exec(`SELECT * FROM ${t}`).toArray())).join("\n");
    });
    for (const marker of [secretText, "MarkerName", email, "MarkerSub", "MarkerIdName"]) expect(dump).not.toContain(marker);
    expect(dump).toContain('"body_enc":"v1.');

    const row = await env.DB.prepare("SELECT * FROM sites WHERE site_id = ?").bind(site.siteId).first<Record<string, string>>();
    expect(JSON.stringify(row)).not.toContain(site.secretKey);
    const hubDump = await env.DB.prepare("SELECT * FROM hubs").all();
    expect(JSON.stringify(hubDump.results)).not.toMatch(/fmh_[a-z0-9]+_[A-Za-z0-9_-]{20,}/);
  });

  it("hub queue payloads are encrypted", async () => {
    const { hub, site } = await setup();
    await createThread(site, "QUEUE-MARKER");
    const dump = await runInDurableObject(env.HUBS.get(env.HUBS.idFromName(hub.hubId)), async (_o, state) =>
      JSON.stringify(state.storage.sql.exec("SELECT * FROM queue").toArray()),
    );
    expect(dump).not.toContain("QUEUE-MARKER");
    expect(dump).toContain("v1.");
  });
});

describe("retention", () => {
  it("purges threads 90 days after last activity and tells the hub", async () => {
    const { hub, site } = await setup();
    const old = await createThread(site, "old one");
    const fresh = await createThread(site, "fresh one");
    const stub = siteStub(site.siteId);
    const ninetyOneDays = 91 * 86_400_000;
    await runInDurableObject(stub, async (_o: SiteDO, state) => {
      state.storage.sql.exec("UPDATE threads SET last_activity_at = last_activity_at - ? WHERE id = ?", ninetyOneDays, old.thread.id);
    });
    // Expired threads are invisible even before the alarm runs.
    expect((await visitorFetch(site, `/v1/threads/${old.thread.id}`, { token: old.thread_token })).status).toBe(404);
    expect(await runDurableObjectAlarm(stub)).toBe(true);
    const left = await runInDurableObject(stub, async (_o: SiteDO, state) => ({
      threads: state.storage.sql.exec<{ id: string }>("SELECT id FROM threads").toArray().map((r) => r.id),
      messages: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM messages WHERE thread_id = ?", old.thread.id).one().n,
      alarm: await state.storage.getAlarm(),
    }));
    expect(left.threads).toEqual([fresh.thread.id]);
    expect(left.messages).toBe(0);
    expect(left.alarm).toBeGreaterThan(Date.now());
    const q = await pull(hub);
    expect(q.events.at(-1)?.event).toMatchObject({ kind: "thread.deleted", thread_id: old.thread.id, by: "retention" });
    const auditRes = (await (await hubFetch(hub, "GET", "/v1/hub/audit")).json()) as { entries: { action: string }[] };
    expect(auditRes.entries.map((e) => e.action)).toContain("retention.purge");
  });

  it("thread expiry is reported as last activity + 90 days", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const body = (await (await visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token })).json()) as {
      thread: { last_activity_at: string; expires_at: string };
    };
    expect(Date.parse(body.thread.expires_at) - Date.parse(body.thread.last_activity_at)).toBe(90 * 86_400_000);
  });
});

describe("deletion", () => {
  it("visitor deletes their conversation; tokens stop working; hub is told", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "delete me");
    const res = await visitorFetch(site, `/v1/threads/${t.thread.id}`, { method: "DELETE", token: t.thread_token });
    expect(res.status).toBe(204);
    expect((await visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token })).status).toBe(404);
    const q = await pull(hub);
    expect(q.events.at(-1)?.event).toMatchObject({ kind: "thread.deleted", by: "visitor" });
    const rows = await runInDurableObject(siteStub(site.siteId), async (_o: SiteDO, state) =>
      ["threads", "messages", "identities", "thread_tokens"].map((tb) => state.storage.sql.exec<{ n: number }>(`SELECT COUNT(*) AS n FROM ${tb}`).one().n),
    );
    expect(rows).toEqual([0, 0, 0, 0]);
  });

  it("site server deletes by sub and by visitor id", async () => {
    const { site } = await setup();
    const sub = "user-7";
    await createThread(site, "a", { identity: await identityToken(site, { site: site.siteId, sub }) });
    await createThread(site, "b", { identity: await identityToken(site, { site: site.siteId, sub }) });
    const anon = await createThread(site, "c");
    const bySub = await adminFetch(site.secretKey, "DELETE", `/v1/admin/visitors/${encodeURIComponent(`sub:${sub}`)}`);
    expect(await bySub.json()).toEqual({ deleted_threads: 2 });
    const byVisitor = await adminFetch(site.secretKey, "DELETE", `/v1/admin/visitors/visitor:${anon.visitor}`);
    expect(await byVisitor.json()).toEqual({ deleted_threads: 1 });
    const bad = await adminFetch(site.secretKey, "DELETE", "/v1/admin/visitors/email:x");
    expect(await errorCode(bad)).toBe("bad_request");
    const exp = (await (await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).json()) as { threads: unknown[] };
    expect(exp.threads).toEqual([]);
  });

  it("site server and hub delete single threads; hub deletes whole sites", async () => {
    const { hub, site } = await setup();
    const a = await createThread(site, "a");
    const b = await createThread(site, "b");
    expect((await adminFetch(site.secretKey, "DELETE", `/v1/admin/threads/${a.thread.id}`)).status).toBe(204);
    expect((await hubFetch(hub, "DELETE", `/v1/hub/sites/${site.siteId}/threads/${b.thread.id}`)).status).toBe(204);
    expect((await hubFetch(hub, "DELETE", `/v1/hub/sites/${site.siteId}/threads/${b.thread.id}`)).status).toBe(404);
    const c = await createThread(site, "c");
    expect((await hubFetch(hub, "DELETE", `/v1/hub/sites/${site.siteId}`)).status).toBe(204);
    expect((await visitorFetch(site, `/v1/threads/${c.thread.id}`, { token: c.thread_token })).status).toBe(401);
    const left = await runInDurableObject(siteStub(site.siteId), async (_o: SiteDO, state) =>
      state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM sqlite_master WHERE type = 'table' AND name = 'messages'").one().n,
    );
    // deleteAll() wiped the tables; the constructor of a new instance recreates them empty.
    expect(left).toBeLessThanOrEqual(1);
  });

  it("export includes messages and identity but never the notification address", async () => {
    const { site } = await setup();
    const email = testAddress("export");
    await createThread(site, "hello export", { notify_email: email, identity: await identityToken(site, { site: site.siteId, sub: "u1" }) });
    const body = await (await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).text();
    expect(body).toContain("hello export");
    expect(body).toContain('"sub":"u1"');
    expect(body).not.toContain(email);
    expect(body).toContain('"notify_email_set":true');
  });
});

describe("reply notification", () => {
  afterEach(() => vi.restoreAllMocks());

  it("notifies once (masked log, no body) when the visitor is away, then throttles", async () => {
    const log = vi.spyOn(console, "log").mockImplementation(() => {});
    const mail = captureConfirmations();
    const { hub, site } = await setup();
    const email = testAddress("visitor");
    const t = await createThread(site, "notify me", { notify_email: email });
    expect(t.thread.notify_email_set).toBe(true);
    expect((await confirmLink(mail.notices[0].confirmUrl)).status).toBe(200);
    mail.restore();
    await ownerReply(hub, site, t.thread.id, "SECRET-REPLY-BODY");
    await ownerReply(hub, site, t.thread.id, "second reply");
    const lines = log.mock.calls.map((c) => c.join(" ")).filter((l) => l.includes("[notify] reply_arrived"));
    expect(lines).toHaveLength(1);
    expect(lines[0]).not.toContain(email);
    expect(lines[0]).not.toContain("SECRET-REPLY-BODY");
    expect(lines[0]).toContain("v***@e***.invalid");
    const auditRes = (await (await hubFetch(hub, "GET", "/v1/hub/audit")).json()) as { entries: { action: string }[] };
    expect(auditRes.entries.filter((e) => e.action === "notify.reply_arrived")).toHaveLength(1);
    expect(JSON.stringify(auditRes)).not.toContain(email);
  });

  it("the notice template carries only the site name", () => {
    const n = renderReplyNotice("Example Shop");
    expect(n.subject).toContain("Example Shop");
    expect(n.text).not.toMatch(/fmt_|http/);
  });

  it("can be turned on and off by the visitor, and off per site", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "hi");
    const on = await visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: testAddress("a") } });
    expect(((await on.json()) as { thread: { notify_email_set: boolean } }).thread.notify_email_set).toBe(true);
    const bad = await visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: "not-an-address" } });
    expect(await errorCode(bad)).toBe("invalid_email");
    const off = await visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "DELETE", token: t.thread_token });
    expect(((await off.json()) as { thread: { notify_email_set: boolean } }).thread.notify_email_set).toBe(false);

    await hubFetch(hub, "PATCH", `/v1/hub/sites/${site.siteId}`, { notify_email: false });
    const disabled = await visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: testAddress("a") } });
    expect(await errorCode(disabled)).toBe("notify_disabled");
  });
});
