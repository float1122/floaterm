// Fixes from the independent security review (H1, M1–M8, L1–L10, s3). One describe per finding.
import { SELF, env, runDurableObjectAlarm, runInDurableObject } from "cloudflare:test";
import { afterEach, describe, expect, it, vi } from "vitest";
import { deriveAesKey, keyring, kidOf, seal, sha256Hex, unwrapKey, wrapKey } from "../src/crypto";
import { QUEUE_CAP, type HubDO } from "../src/hub-do";
import { ipBucket } from "../src/http";
import { MISS_BUDGET, getSite, invalidateSite, pruneRegistry, resetMissBudget } from "../src/registry";
import { renderConfirmNotice } from "../src/notifier";
import { AUTH_TIMEOUT_MS, SOCKET_CAP, migrate, type SiteDO } from "../src/site-do";
import worker from "../src/index";
import {
  BASE,
  ORIGIN,
  type Hub,
  type Site,
  adminFetch,
  captureConfirmations,
  confirmLink,
  createThread,
  errorCode,
  hubFetch,
  identityToken,
  newVisitor,
  ownerReply,
  pull,
  setup,
  signedHeaders,
  testAddress,
  visitorFetch,
} from "./helpers";

const hubStub = (hub: Hub) => env.HUBS.get(env.HUBS.idFromName(hub.hubId));
const siteStub = (site: Site) => env.SITES.get(env.SITES.idFromName(site.siteId));
const ops = (method: string, token = "test-ops-token", extra: Record<string, string> = {}) =>
  SELF.fetch(`${BASE}/v1/ops/rewrap`, { method, headers: { Authorization: `Bearer ${token}`, ...extra } });

type OpsReport = {
  current_kid: string;
  sites_old_kid: number;
  sites_rewrapped: number;
  queue_rows_old_kid: number;
  queue_rows_unreadable: number;
  done: boolean;
};
type Ev = { seq: number; event: Record<string, unknown> };
const kindOf = (e: Ev) => e.event.kind as string;

async function openLive(site: Site, threadId: string, ip?: string) {
  const headers: Record<string, string> = { Upgrade: "websocket", Origin: ORIGIN };
  if (ip) headers["CF-Connecting-IP"] = ip;
  return SELF.fetch(`${BASE}/v1/threads/${threadId}/live?site=${site.siteKey}`, { headers });
}

async function openHub(hub: Hub) {
  const res = await SELF.fetch(`${BASE}/v1/hub/connect`, { headers: { Upgrade: "websocket", ...(await signedHeaders(hub, "GET", "/v1/hub/connect")) } });
  const ws = res.webSocket as WebSocket;
  ws.accept();
  return ws;
}

function frames(ws: WebSocket) {
  const got: Record<string, unknown>[] = [];
  ws.addEventListener("message", (e) => got.push(JSON.parse(e.data as string)));
  const closed = new Promise<number>((resolve) => ws.addEventListener("close", (e) => resolve(e.code)));
  const waitFor = async (pred: (f: Record<string, unknown>) => boolean) => {
    for (let i = 0; i < 200; i++) {
      const f = got.find(pred);
      if (f) return f;
      await new Promise((r) => setTimeout(r, 10));
    }
    throw new Error(`frame not received; got ${JSON.stringify(got)}`);
  };
  return { got, closed, waitFor };
}

const randomMasterKey = () => btoa(String.fromCharCode(...crypto.getRandomValues(new Uint8Array(32))));

/** Inserts a queue row sealed under the previous MASTER_KEY (or an unknown one), as an older relay would have. */
async function insertQueueRow(hub: Hub, event: Record<string, unknown>, which: "previous" | "unknown") {
  const ring = await keyring({ MASTER_KEY: which === "previous" ? env.MASTER_KEY_PREVIOUS : randomMasterKey() });
  const key = (await deriveAesKey(ring, `fm-hub-queue|${hub.hubId}`)) as CryptoKey;
  const payload = `${ring.currentId}:${await seal(key, JSON.stringify(event), `${hub.hubId}|queue`)}`;
  await runInDurableObject(hubStub(hub), async (_o: HubDO, state) => {
    state.storage.sql.exec(
      "INSERT INTO queue (payload_enc, created_at, site_id, thread_id, kind) VALUES (?, ?, ?, ?, ?)",
      payload,
      Date.now(),
      String(event.site_id ?? ""),
      null,
      String(event.kind ?? ""),
    );
  });
  return ring.currentId;
}

const queueRows = (hub: Hub) =>
  runInDurableObject(hubStub(hub), async (_o: HubDO, state) =>
    state.storage.sql
      .exec<{ seq: number; payload_enc: string; site_id: string | null; thread_id: string | null; kind: string | null }>(
        "SELECT seq, payload_enc, site_id, thread_id, kind FROM queue ORDER BY seq",
      )
      .toArray(),
  );

afterEach(() => {
  SOCKET_CAP.max = 500;
  QUEUE_CAP.max = 5000;
  MISS_BUDGET.max = 100;
  resetMissBudget();
  vi.restoreAllMocks();
});

describe("H1 MASTER_KEY rotation", () => {
  it("(a) queue rows carry their KEK id; rows from the previous KEK stay readable", async () => {
    const { hub, site } = await setup();
    await createThread(site, "current key");
    const ring = await keyring(env);
    const rows = await queueRows(hub);
    expect(kidOf(rows[0].payload_enc)).toBe(ring.currentId);
    const prevKid = await insertQueueRow(hub, { kind: "thread.updated", site_id: site.siteId, thread: { id: "t_OLD" } }, "previous");
    expect(prevKid).not.toBe(ring.currentId);
    const q = await pull(hub);
    expect(q.events.map(kindOf)).toEqual(["message.new", "thread.updated"]);
  });

  it("(c) an unreadable row is skipped with a log line and does not block later events", async () => {
    const { hub, site } = await setup();
    const err = vi.spyOn(console, "error").mockImplementation(() => undefined);
    await insertQueueRow(hub, { kind: "thread.updated", site_id: site.siteId }, "unknown");
    await createThread(site, "after the bad row");
    const q = await pull(hub);
    expect(q.events).toHaveLength(1);
    expect((q.events[0].event as { message: { text: string } }).message.text).toBe("after the bad row");
    expect(err.mock.calls.some((c) => String(c[0]).includes("skipped unreadable queue row"))).toBe(true);
    // Replay over the socket gets past it too.
    const ws = await openHub(hub);
    const f = frames(ws);
    ws.send(JSON.stringify({ type: "resume", after: 0 }));
    await f.waitFor((x) => x.type === "deliver");
    ws.close();
  });

  it("(b) the ops re-wrap moves every site key and queue row to the current KEK and reports what is left", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "written before rotation");
    // Pretend the site and one queue row were made under the previous MASTER_KEY.
    const cur = await keyring(env);
    const prev = await keyring({ MASTER_KEY: env.MASTER_KEY_PREVIOUS });
    const row = (await env.DB.prepare("SELECT dek_wrapped, secret_wrapped, identity_key_wrapped FROM sites WHERE site_id = ?")
      .bind(site.siteId)
      .first<{ dek_wrapped: string; secret_wrapped: string; identity_key_wrapped: string }>())!;
    const toPrev = async (w: string, purpose: string) => wrapKey(prev, (await unwrapKey(cur, w, purpose)).raw, purpose);
    await env.DB.prepare(
      "UPDATE sites SET dek_wrapped = ?, secret_wrapped = ?, prev_secret_wrapped = ?, identity_key_wrapped = ? WHERE site_id = ?",
    )
      .bind(
        await toPrev(row.dek_wrapped, `dek|${site.siteId}`),
        await toPrev(row.secret_wrapped, `secret|${site.siteId}`),
        await toPrev(row.secret_wrapped, `secret|${site.siteId}`),
        await toPrev(row.identity_key_wrapped, `identity|${site.siteId}`),
        site.siteId,
      )
      .run();
    invalidateSite(site.siteId);
    await insertQueueRow(hub, { kind: "thread.updated", site_id: site.siteId }, "previous");
    // A row under a key that is gone can't be re-sealed; it is reported but doesn't block "done".
    await insertQueueRow(hub, { kind: "thread.updated", site_id: site.siteId }, "unknown");

    expect((await ops("GET", "wrong")).status).toBe(401);
    expect((await ops("GET", "test-ops-token", { Origin: ORIGIN })).status).toBe(403);
    const before = (await (await ops("GET")).json()) as OpsReport;
    expect(before.sites_old_kid).toBeGreaterThanOrEqual(1);
    expect(before.queue_rows_old_kid).toBeGreaterThanOrEqual(1);
    expect(before.done).toBe(false);

    let report = before;
    for (let i = 0; i < 10 && !report.done; i++) report = (await (await ops("POST")).json()) as OpsReport;
    expect(report).toMatchObject({ sites_old_kid: 0, queue_rows_old_kid: 0, done: true });
    expect(report.queue_rows_unreadable).toBeGreaterThanOrEqual(1);
    const after = (await env.DB.prepare("SELECT dek_wrapped, secret_wrapped, prev_secret_wrapped, identity_key_wrapped FROM sites WHERE site_id = ?")
      .bind(site.siteId)
      .first<Record<string, string>>())!;
    for (const v of Object.values(after)) expect(kidOf(v)).toBe(cur.currentId);
    // The site still reads its old messages and accepts its secret key.
    invalidateSite(site.siteId);
    const read = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { token: t.thread_token });
    expect(((await read.json()) as { messages: { text: string }[] }).messages[0].text).toBe("written before rotation");
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(200);
    // And identity tokens still verify with the re-wrapped identity key.
    expect((await createThread(site, "after", { identity: await identityToken(site, { site: site.siteId, sub: "u-h1" }) })).thread.verified).toBe(true);
  });
});

describe("M1 visitor budgets can't be dodged with a new header", () => {
  it("posts count against the visitor that created the thread", async () => {
    const { site } = await setup({ limits: { visitor_per_min: 2 } });
    const t = await createThread(site, "one");
    const post = (text: string) =>
      visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: newVisitor(), body: { text } });
    expect((await post("two")).status).toBe(201);
    expect(await errorCode(await post("three"))).toBe("rate_limited");
  });

  it("an IP has a daily budget across visitor ids", async () => {
    const { site } = await setup({ limits: { ip_per_day: 2 } });
    await createThread(site, "a", {}, newVisitor(), "198.51.100.7");
    await createThread(site, "b", {}, newVisitor(), "198.51.100.7");
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), ip: "198.51.100.7", body: { text: "c" } });
    expect(await errorCode(res)).toBe("rate_limited");
    await createThread(site, "other ip", {}, newVisitor(), "198.51.100.8");
  });

  it("Turnstile can switch on only after a daily threshold", async () => {
    const { site } = await setup({ turnstile_site_key: "0x4AAAAAAATESTKEY", turnstile_after_per_day: 2 });
    await createThread(site, "1");
    await createThread(site, "2");
    const third = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "3" } });
    expect(await errorCode(third)).toBe("turnstile_failed");
    await createThread(site, "3", { turnstile_token: "pass" });
  });
});

describe("M2 IPv6 is limited per /64", () => {
  it("buckets addresses", () => {
    expect(ipBucket("203.0.113.9")).toBe("203.0.113.9");
    expect(ipBucket("2001:db8:1:2:aaaa::1")).toBe("2001:db8:1:2::/64");
    expect(ipBucket("2001:0db8:0001:0002:ffff:ffff:ffff:ffff")).toBe("2001:db8:1:2::/64");
    expect(ipBucket("2001:db8::1")).toBe("2001:db8:0:0::/64");
  });

  it("two addresses in one /64 share the per-IP limit", async () => {
    const { site } = await setup({ limits: { ip_per_min: 1 } });
    await createThread(site, "a", {}, newVisitor(), "2001:db8:1:2::1");
    const same = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), ip: "2001:db8:1:2::ffff", body: { text: "b" } });
    expect(await errorCode(same)).toBe("rate_limited");
    await createThread(site, "c", {}, newVisitor(), "2001:db8:1:3::1");
  });
});

describe("M3 visitor socket limits", () => {
  it("upgrades count as reads", async () => {
    const { site } = await setup({ limits: { ip_reads_per_min: 2 } });
    const t = await createThread(site, "hi");
    for (let i = 0; i < 2; i++) ((await openLive(site, t.thread.id)).webSocket as WebSocket).accept();
    const third = await openLive(site, t.thread.id);
    expect(third.status).toBe(429);
    expect(await errorCode(third)).toBe("rate_limited");
  });

  it("caps sockets per site", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    SOCKET_CAP.max = 1;
    ((await openLive(site, t.thread.id)).webSocket as WebSocket).accept();
    expect((await openLive(site, t.thread.id)).status).toBe(429);
  });

  it("closes sockets that don't authenticate within 10 s", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const ws = (await openLive(site, t.thread.id)).webSocket as WebSocket;
    ws.accept();
    const f = frames(ws);
    await runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
      expect(await state.storage.getAlarm()).toBeLessThanOrEqual(Date.now() + AUTH_TIMEOUT_MS);
      for (const s of state.getWebSockets()) s.serializeAttachment({ ...(s.deserializeAttachment() as object), at: Date.now() - AUTH_TIMEOUT_MS - 1 });
    });
    await runDurableObjectAlarm(siteStub(site));
    expect(await f.closed).toBe(4401);
  });
});

describe("M4 no unsalted hashes", () => {
  it("messages have no text hash; visitor and subject hashes are keyed", async () => {
    const { site } = await setup();
    const visitor = newVisitor();
    await createThread(site, "hi", { identity: await identityToken(site, { site: site.siteId, sub: "user-1" }) }, visitor);
    const dump = await runInDurableObject(siteStub(site), async (_o: SiteDO, state) => ({
      cols: state.storage.sql.exec<{ name: string }>("PRAGMA table_info(messages)").toArray().map((c) => c.name),
      thread: state.storage.sql.exec<{ visitor_hash: string; sub_hash: string }>("SELECT visitor_hash, sub_hash FROM threads").one(),
    }));
    expect(dump.cols).not.toContain("text_hash");
    expect(dump.thread.sub_hash).toBeTruthy();
    for (const unsalted of [`v|${site.siteId}|${visitor}`, `v|${visitor}`, visitor]) expect(dump.thread.visitor_hash).not.toBe(await sha256Hex(unsalted));
    for (const unsalted of [`sub|${site.siteId}|user-1`, `sub|user-1`, "user-1"]) expect(dump.thread.sub_hash).not.toBe(await sha256Hex(unsalted));
  });

  it("an older object's text_hash column is dropped by the migration", async () => {
    const { site } = await setup();
    await createThread(site, "hi");
    const cols = await runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
      state.storage.sql.exec("ALTER TABLE messages ADD COLUMN text_hash TEXT");
      migrate(state.storage.sql);
      return state.storage.sql.exec<{ name: string }>("PRAGMA table_info(messages)").toArray().map((c) => c.name);
    });
    expect(cols).not.toContain("text_hash");
  });

  it("visitor deletion is audited without any hash", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "bye");
    expect((await adminFetch(site.secretKey, "DELETE", `/v1/admin/visitors/visitor:${t.visitor}`)).status).toBe(200);
    const res = await hubFetch(hub, "GET", "/v1/hub/audit?after=0&limit=200");
    const entry = ((await res.json()) as { entries: { action: string; target: string }[] }).entries.find((e) => e.action === "visitor.delete");
    expect(entry?.target).toBe("visitor");
  });
});

describe("M5 deletion reaches the hub queue and outbox", () => {
  it("a deleted thread leaves only its deletion notice in the queue", async () => {
    const { hub, site } = await setup();
    const keep = await createThread(site, "keep");
    const gone = await createThread(site, "gone");
    expect((await queueRows(hub)).every((r) => r.site_id === site.siteId && r.thread_id)).toBe(true);
    await visitorFetch(site, `/v1/threads/${gone.thread.id}`, { method: "DELETE", token: gone.thread_token });
    const events = (await pull(hub)).events;
    expect(events.map(kindOf)).toEqual(["message.new", "thread.deleted"]);
    expect((events[0].event as { thread: { id: string } }).thread.id).toBe(keep.thread.id);
  });

  it("deleting a site purges its queued events", async () => {
    const { hub, site } = await setup();
    await createThread(site, "x");
    expect((await queueRows(hub)).length).toBeGreaterThan(0);
    expect((await hubFetch(hub, "DELETE", `/v1/hub/sites/${site.siteId}`)).status).toBe(204);
    expect((await queueRows(hub)).filter((r) => r.site_id === site.siteId)).toEqual([]);
  });

  it("undelivered outbox rows of a deleted thread are dropped", async () => {
    const { site } = await setup();
    const t = await createThread(site, "x");
    await runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
      state.storage.sql.exec("INSERT INTO outbox (payload_enc, created_at, thread_id) VALUES ('v1.stuck', ?, ?)", Date.now(), t.thread.id);
    });
    await visitorFetch(site, `/v1/threads/${t.thread.id}`, { method: "DELETE", token: t.thread_token });
    const left = await runInDurableObject(siteStub(site), async (_o: SiteDO, state) =>
      state.storage.sql.exec("SELECT 1 FROM outbox WHERE thread_id = ?", t.thread.id).toArray().length,
    );
    expect(left).toBe(0);
  });
});

describe("M6 immediate secret rotation", () => {
  it("ends the old key's grace at once", async () => {
    const { hub, site } = await setup();
    const rot = await SELF.fetch(`${BASE}/v1/admin/keys/rotate`, {
      method: "POST",
      headers: { Authorization: `Bearer ${site.secretKey}`, "Content-Type": "application/json" },
      body: JSON.stringify({ immediate: true }),
    });
    expect(rot.status).toBe(200);
    const { secret_key } = (await rot.json()) as { secret_key: string };
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(401);
    expect((await adminFetch(secret_key, "GET", "/v1/admin/threads")).status).toBe(200);
    // Same over the hub route.
    const hubRot = await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-secret`, { immediate: true });
    const next = ((await hubRot.json()) as { secret_key: string }).secret_key;
    expect((await adminFetch(secret_key, "GET", "/v1/admin/threads")).status).toBe(401);
    expect((await adminFetch(next, "GET", "/v1/admin/threads")).status).toBe(200);
    const bad = await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-secret`, { immediate: "yes" });
    expect(await errorCode(bad)).toBe("bad_request");
  });
});

describe("M7 bodies are capped before any work", () => {
  it("GET and DELETE with a body are refused", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "x");
    const del = await SELF.fetch(`${BASE}/v1/threads/${t.thread.id}?site=${site.siteKey}`, {
      method: "DELETE",
      headers: { Origin: ORIGIN, Authorization: `Bearer ${t.thread_token}` },
      body: "x",
    });
    expect(await errorCode(del)).toBe("bad_request");
    const path = `/v1/hub/sites/${site.siteId}`;
    const h = await SELF.fetch(`${BASE}${path}`, { method: "DELETE", headers: await signedHeaders(hub, "DELETE", path), body: "{}" });
    expect(await errorCode(h)).toBe("bad_request");
    // The thread survived both.
    expect((await visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token })).status).toBe(200);
  });

  it("a streamed (chunked) body over the cap is cut off with 413", async () => {
    const { site } = await setup();
    const chunk = new TextEncoder().encode(`{"text":"${"a".repeat(4000)}`);
    let sent = 0;
    const body = new ReadableStream<Uint8Array>({
      pull(c) {
        if (sent++ < 50) c.enqueue(chunk);
        else c.close();
      },
    });
    const res = await SELF.fetch(`${BASE}/v1/threads?site=${site.siteKey}`, {
      method: "POST",
      headers: { Origin: ORIGIN, "X-FM-Visitor": newVisitor(), "Content-Type": "application/json" },
      body,
    });
    expect(res.status).toBe(413);
    expect(await errorCode(res)).toBe("payload_too_large");
    expect(sent).toBeLessThan(50);
  });
});

describe("M8 thread.updated can't flood the hub", () => {
  it("notify changes use the visitor budget", async () => {
    const { site } = await setup({ limits: { visitor_per_min: 2 } });
    const t = await createThread(site, "x");
    const put = () => visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: testAddress("n") } });
    expect((await put()).status).toBe(200);
    expect(await errorCode(await put())).toBe("rate_limited");
  });

  it("undelivered updates of one thread are coalesced", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "x");
    for (let i = 0; i < 3; i++) {
      const put = i % 2 === 0;
      await visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, {
        method: put ? "PUT" : "DELETE",
        token: t.thread_token,
        body: put ? { email: testAddress("n") } : undefined,
      });
    }
    expect((await queueRows(hub)).map((r) => r.kind)).toEqual(["message.new", "thread.updated"]);
  });

  it("the queue keeps at most QUEUE_CAP rows", async () => {
    const { hub, site } = await setup();
    QUEUE_CAP.max = 2;
    vi.spyOn(console, "warn").mockImplementation(() => undefined);
    for (const text of ["a", "b", "c"]) await createThread(site, text);
    const q = await pull(hub);
    expect(q.events.map((e) => (e.event as { message: { text: string } }).message.text)).toEqual(["b", "c"]);
  });
});

describe("L1 deleted sites and changed origins apply at once", () => {
  it("a deleted site's object refuses writes even from a stale record", async () => {
    const { hub, site } = await setup();
    const record = (await getSite(env.DB, site.siteId, true))!;
    expect((await hubFetch(hub, "DELETE", `/v1/hub/sites/${site.siteId}`)).status).toBe(204);
    const r = await siteStub(site).createThread(record, {
      visitorId: newVisitor(),
      ipHash: "x",
      text: "zombie",
      clientMsgId: null,
      displayName: null,
      notifyEmail: null,
      identity: undefined,
      confirmBase: BASE,
    });
    expect(r.ok).toBe(false);
    expect(!r.ok && r.error.code).toBe("not_found");
  });

  it("an origin removed from the list can't write any more", async () => {
    const { hub, site } = await setup();
    await createThread(site, "before");
    expect((await hubFetch(hub, "PATCH", `/v1/hub/sites/${site.siteId}`, { origins: ["https://new.example.com"] })).status).toBe(200);
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "after" } });
    expect(await errorCode(res)).toBe("origin_not_allowed");
  });
});

describe("L3 audit pruning", () => {
  it("drops entries older than a year; the cron handler is wired", async () => {
    await env.DB.prepare("INSERT INTO audit (at, actor, action) VALUES (?, 'system', 'ancient')").bind(Date.now() - 400 * 86_400_000).run();
    await env.DB.prepare("INSERT INTO audit (at, actor, action) VALUES (?, 'system', 'recent')").bind(Date.now() - 300 * 86_400_000).run();
    expect((await pruneRegistry(env.DB)).audit).toBeGreaterThanOrEqual(1);
    const left = await env.DB.prepare("SELECT action FROM audit WHERE action IN ('ancient', 'recent')").all<{ action: string }>();
    expect(left.results.map((r) => r.action)).toEqual(["recent"]);
    expect(typeof worker.scheduled).toBe("function");
  });
});

describe("L5 Turnstile hostname", () => {
  it("a token solved on another hostname fails", async () => {
    const { site } = await setup({ turnstile_site_key: "0x4AAAAAAATESTKEY" });
    vi.spyOn(console, "warn").mockImplementation(() => undefined);
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", turnstile_token: "pass-elsewhere" } });
    expect(await errorCode(res)).toBe("turnstile_failed");
  });
});

describe("L6 revoked tokens lose their sockets", () => {
  it("a socket closes once its token is pushed out by newer ones", async () => {
    const { site } = await setup();
    const sub = "user-l6";
    const t = await createThread(site, "hi", { identity: await identityToken(site, { site: site.siteId, sub }) });
    const ws = (await openLive(site, t.thread.id)).webSocket as WebSocket;
    ws.accept();
    const f = frames(ws);
    ws.send(JSON.stringify({ type: "auth", token: t.thread_token }));
    await f.waitFor((x) => x.type === "ready");
    for (let i = 0; i < 10; i++) {
      const r = await visitorFetch(site, "/v1/identity/resume", { method: "POST", body: { identity: await identityToken(site, { site: site.siteId, sub }) } });
      expect(r.status).toBe(200);
    }
    expect(await f.closed).toBe(4401);
  });
});

describe("L7 5xx responses say nothing specific", () => {
  it("a key problem returns a generic 503", async () => {
    const { site } = await setup();
    vi.spyOn(console, "error").mockImplementation(() => undefined);
    await env.DB.prepare("UPDATE sites SET dek_wrapped = 'deadbeef:v1.AAAA' WHERE site_id = ?").bind(site.siteId).run();
    invalidateSite(site.siteId);
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x" } });
    expect(res.status).toBe(503);
    const body = (await res.json()) as { error: { code: string; message: string } };
    expect(body.error).toMatchObject({ code: "misconfigured", message: "service unavailable" });
  });
});

describe("L9 unknown site ids are budgeted", () => {
  it("stops querying D1 for unknown ids once the budget is spent", async () => {
    let queries = 0;
    const db = {
      prepare: () => {
        queries++;
        return { bind: () => ({ first: async () => null }) };
      },
    } as unknown as D1Database;
    MISS_BUDGET.max = 2;
    resetMissBudget();
    for (const id of ["unknown0001", "unknown0002"]) expect(await getSite(db, id)).toBeNull();
    // once spent, lookups are refused as retryable (never "unknown site") and cost no D1 query
    for (const id of ["unknown0003", "unknown0004"]) await expect(getSite(db, id)).rejects.toMatchObject({ code: "rate_limited" });
    expect(queries).toBe(2);
  });
});

describe("MED-1 retention alarm trusts only D1 for site deletion", () => {
  const forceDailyPass = (site: Site) =>
    runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
      state.storage.sql.exec("INSERT OR REPLACE INTO meta (k, v) VALUES ('retention_due', '0')");
    });
  const storeState = (site: Site) =>
    runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
      // deleteAll() drops the tables too, so a purged store has no threads/meta tables at all.
      const tables = state.storage.sql
        .exec<{ name: string }>("SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('threads', 'meta')")
        .toArray();
      if (tables.length < 2) return { threads: 0, siteId: null };
      return {
        threads: state.storage.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM threads").one().n,
        siteId: state.storage.sql.exec<{ v: string }>("SELECT v FROM meta WHERE k = 'site_id'").toArray()[0]?.v ?? null,
      };
    });

  it("keeps the data when the miss budget refuses the lookup", async () => {
    const { site } = await setup();
    await createThread(site, "keep me");
    await forceDailyPass(site);
    MISS_BUDGET.max = 0;
    resetMissBudget();
    invalidateSite(site.siteId);
    // Precondition: the budgeted lookup now refuses the live site.
    await expect(getSite(env.DB, site.siteId, true)).rejects.toMatchObject({ code: "rate_limited" });
    invalidateSite(site.siteId);
    expect(await runDurableObjectAlarm(siteStub(site))).toBe(true);
    expect(await storeState(site)).toEqual({ threads: 1, siteId: site.siteId });
  });

  it("still purges the store when the site row is really gone", async () => {
    const { site } = await setup();
    await createThread(site, "bye");
    await forceDailyPass(site);
    await env.DB.prepare("DELETE FROM sites WHERE site_id = ?").bind(site.siteId).run();
    invalidateSite(site.siteId);
    expect(await runDurableObjectAlarm(siteStub(site))).toBe(true);
    expect(await storeState(site)).toEqual({ threads: 0, siteId: null });
  });
});

describe("L10 hub revoke and key rotation", () => {
  it("revoke disables the hub and closes its socket", async () => {
    const { hub } = await setup();
    const f = frames(await openHub(hub));
    expect((await hubFetch(hub, "POST", "/v1/hub/revoke")).status).toBe(204);
    expect(await f.closed).toBe(4401);
    expect((await hubFetch(hub, "GET", "/v1/hub/sites")).status).toBe(401);
  });

  it("rotate-key swaps token and signing key at once", async () => {
    const { hub } = await setup();
    const kp = (await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"])) as CryptoKeyPair;
    const raw = new Uint8Array((await crypto.subtle.exportKey("raw", kp.publicKey)) as ArrayBuffer);
    const pub = btoa(String.fromCharCode(...raw)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
    const f = frames(await openHub(hub));
    const res = await hubFetch(hub, "POST", "/v1/hub/rotate-key", { public_key: pub });
    expect(res.status).toBe(200);
    const { hub_token } = (await res.json()) as { hub_token: string };
    expect(await f.closed).toBe(4401);
    expect((await hubFetch(hub, "GET", "/v1/hub/sites")).status).toBe(401);
    const next: Hub = { hubId: hub.hubId, token: hub_token, privateKey: kp.privateKey };
    expect((await hubFetch(next, "GET", "/v1/hub/sites")).status).toBe(200);
  });
});

describe("s3 /v1/meta is a simple request", () => {
  it("works with no headers at all and allows any origin", async () => {
    const res = await SELF.fetch(`${BASE}/v1/meta`);
    expect(res.status).toBe(200);
    expect(res.headers.get("Access-Control-Allow-Origin")).toBe("*");
  });
});

describe("L2 reply emails need a confirmed address (double opt-in)", () => {
  const big = { limits: { visitor_per_min: 100, visitor_per_day: 1000 } };
  const threadRow = (site: Site, id: string) =>
    runInDurableObject(siteStub(site), async (_o: SiteDO, state) =>
      state.storage.sql.exec<{ notify_confirmed: number }>("SELECT notify_confirmed FROM threads WHERE id = ?", id).one(),
    );
  const putNotify = (site: Site, t: { thread: { id: string }; thread_token: string }, email: string) =>
    visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email } });

  it("an unconfirmed address gets no reply notice; the link confirms once", async () => {
    const log = vi.spyOn(console, "log").mockImplementation(() => undefined);
    const mail = captureConfirmations();
    try {
      const { hub, site } = await setup();
      const email = testAddress("optin");
      const t = await createThread(site, "notify me", { notify_email: email });
      expect(t.thread).toMatchObject({ notify_email_set: true, notify_email_confirmed: false });
      expect(mail.notices).toHaveLength(1);
      expect(mail.notices[0]).toMatchObject({ to: email, threadId: t.thread.id });

      // Pending: an owner reply sends nothing.
      await ownerReply(hub, site, t.thread.id, "before confirm");
      expect(log.mock.calls.some((c) => String(c[0]).includes("reply_arrived"))).toBe(false);

      // Opening the link (GET) shows a button and changes nothing (mail scanners prefetch links).
      const shown = await SELF.fetch(mail.notices[0].confirmUrl);
      expect(shown.status).toBe(200);
      expect(shown.headers.get("Content-Type")).toContain("text/html");
      expect(await shown.text()).toContain('method="post"');
      expect((await threadRow(site, t.thread.id)).notify_confirmed).toBe(0);

      const ok = await confirmLink(mail.notices[0].confirmUrl);
      expect(ok.status).toBe(200);
      expect(ok.headers.get("Access-Control-Allow-Origin")).toBeNull();
      expect((await threadRow(site, t.thread.id)).notify_confirmed).toBe(1);
      // Single use.
      expect((await confirmLink(mail.notices[0].confirmUrl)).status).toBe(400);

      const view = (await (await visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token })).json()) as {
        thread: { notify_email_confirmed: boolean };
      };
      expect(view.thread.notify_email_confirmed).toBe(true);
      await ownerReply(hub, site, t.thread.id, "after confirm");
      expect(log.mock.calls.some((c) => String(c[0]).includes("reply_arrived"))).toBe(true);
      // The default adapter never logs the link or its token.
      expect(log.mock.calls.some((c) => String(c.join(" ")).includes("fmc_"))).toBe(false);
    } finally {
      mail.restore();
    }
  });

  it("tokens are stored hashed, expire after an hour, and die when the address changes", async () => {
    const mail = captureConfirmations();
    try {
      const { site } = await setup(big);
      const t = await createThread(site, "x");
      expect((await putNotify(site, t, testAddress("first"))).status).toBe(200);
      const first = new URL(mail.notices[0].confirmUrl).searchParams.get("t") as string;
      const stored = await runInDurableObject(siteStub(site), async (_o: SiteDO, state) =>
        JSON.stringify(state.storage.sql.exec("SELECT * FROM notify_confirm").toArray()),
      );
      expect(stored).not.toContain(first);
      expect(stored).toContain(await sha256Hex(first));

      // A new address replaces the pending one: the first link no longer works.
      expect((await putNotify(site, t, testAddress("second"))).status).toBe(200);
      expect((await confirmLink(mail.notices[0].confirmUrl)).status).toBe(400);

      // An expired link fails too.
      await runInDurableObject(siteStub(site), async (_o: SiteDO, state) => {
        state.storage.sql.exec("UPDATE notify_confirm SET expires_at = ?", Date.now() - 1);
      });
      expect((await confirmLink(mail.notices[1].confirmUrl)).status).toBe(400);
      expect((await threadRow(site, t.thread.id)).notify_confirmed).toBe(0);

      // Turning notices off kills a pending link as well.
      expect((await putNotify(site, t, testAddress("third"))).status).toBe(200);
      await visitorFetch(site, `/v1/threads/${t.thread.id}/notify`, { method: "DELETE", token: t.thread_token });
      expect((await confirmLink(mail.notices[2].confirmUrl)).status).toBe(400);
      // A made-up token is refused the same way.
      expect((await confirmLink(mail.notices[2].confirmUrl, `fmc_${"A".repeat(43)}`)).status).toBe(400);
    } finally {
      mail.restore();
    }
  });

  it("confirmation mails are limited per conversation and per address", async () => {
    const mail = captureConfirmations();
    try {
      const { site } = await setup(big);
      const t = await createThread(site, "x");
      for (let i = 0; i < 3; i++) expect((await putNotify(site, t, testAddress(`p${i}`))).status).toBe(200);
      expect(await errorCode(await putNotify(site, t, testAddress("p3")))).toBe("rate_limited");

      // One address can't be signed up from many conversations either.
      const victim = testAddress("victim");
      for (let i = 0; i < 3; i++) await createThread(site, `v${i}`, { notify_email: victim });
      const sent = mail.notices.filter((n) => n.to === victim).length;
      expect(sent).toBe(3);
      // Past the budget the conversation still starts, but no mail goes out.
      const extra = await createThread(site, "v3", { notify_email: victim });
      expect(mail.notices.filter((n) => n.to === victim)).toHaveLength(3);
      expect(await errorCode(await putNotify(site, extra, victim))).toBe("rate_limited");
    } finally {
      mail.restore();
    }
  });

  it("the confirmation mail carries the link and the site name only", () => {
    const n = renderConfirmNotice("Example Shop", `${BASE}/v1/notify/confirm?site=abc&t=fmc_x`);
    expect(n.subject).toContain("Example Shop");
    expect(n.text).toContain("/v1/notify/confirm?");
    expect(n.text).not.toContain("fmt_");
  });

  it("the confirm route takes only a form POST", async () => {
    const res = await SELF.fetch(`${BASE}/v1/notify/confirm`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ site: "x", t: "y" }),
    });
    expect(await errorCode(res)).toBe("unsupported_media_type");
    expect((await SELF.fetch(`${BASE}/v1/notify/confirm?site=nosuchsite1&t=fmc_x`)).status).toBe(400);
  });
});

describe("L4 identity tokens use their own key, not the admin secret", () => {
  it("sites get a separate identity key with a public kid", async () => {
    const { hub, site } = await setup();
    expect(site.identityKey).toMatch(/^fms_ik_/);
    expect(site.identityKid).toMatch(/^ik_/);
    expect(site.identityKey).not.toBe(site.secretKey);
    const listed = JSON.stringify(await (await hubFetch(hub, "GET", "/v1/hub/sites")).json());
    expect(listed).toContain(site.identityKid);
    expect(listed).not.toContain(site.identityKey);
  });

  it("the admin secret can't sign identity tokens, and the identity key can't call admin routes", async () => {
    const { site } = await setup();
    const forged = await identityToken({ identityKey: site.secretKey, identityKid: site.identityKid }, { site: site.siteId, sub: "x" });
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", identity: forged } });
    expect(await errorCode(res)).toBe("identity_invalid");
    expect((await adminFetch(site.identityKey, "GET", "/v1/admin/threads")).status).toBe(401);
  });

  it("the kid header is required and must name a current key", async () => {
    const { site } = await setup();
    const post = async (identity: string) =>
      errorCode(await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", identity } }));
    expect(await post(await identityToken(site, { site: site.siteId, sub: "x" }, { alg: "HS256", typ: "JWT", kid: undefined }))).toBe("identity_invalid");
    expect(await post(await identityToken({ ...site, identityKid: "ik_unknown000" }, { site: site.siteId, sub: "x" }))).toBe("identity_invalid");
  });

  it("rotation keeps the old key for 10 minutes, or ends it at once", async () => {
    const { hub, site } = await setup();
    const verified = async (signer: { identityKey: string; identityKid: string }) =>
      (await createThread(site, "hi", { identity: await identityToken(signer, { site: site.siteId, sub: "rot" }) }).catch(() => null))?.thread
        .verified ?? false;
    const rot = await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate-identity");
    expect(rot.status).toBe(200);
    const r1 = (await rot.json()) as { identity_key: string; identity_kid: string; previous_kid: string };
    expect(r1.previous_kid).toBe(site.identityKid);
    const next = { identityKey: r1.identity_key, identityKid: r1.identity_kid };
    expect(await verified(site)).toBe(true);
    expect(await verified(next)).toBe(true);
    // The admin secret is unchanged by an identity rotation.
    expect((await adminFetch(site.secretKey, "GET", "/v1/admin/threads")).status).toBe(200);

    const hubRot = await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/rotate-identity-key`, { immediate: true });
    expect(hubRot.status).toBe(200);
    const r2 = (await hubRot.json()) as { identity_key: string; identity_kid: string };
    expect(await verified(next)).toBe(false);
    expect(await verified({ identityKey: r2.identity_key, identityKid: r2.identity_kid })).toBe(true);
  });

  it("a site made before identity keys existed refuses identity tokens until it rotates one", async () => {
    const { site } = await setup();
    await env.DB.prepare("UPDATE sites SET identity_kid = NULL, identity_key_wrapped = NULL WHERE site_id = ?").bind(site.siteId).run();
    invalidateSite(site.siteId);
    const res = await visitorFetch(site, "/v1/threads", {
      method: "POST",
      visitor: newVisitor(),
      body: { text: "hi", identity: await identityToken(site, { site: site.siteId, sub: "x" }) },
    });
    expect(await errorCode(res)).toBe("identity_invalid");
    const rot = (await (await adminFetch(site.secretKey, "POST", "/v1/admin/keys/rotate-identity")).json()) as {
      identity_key: string;
      identity_kid: string;
      previous_kid: string | null;
    };
    expect(rot.previous_kid).toBeNull();
    const t = await createThread(site, "hi", {
      identity: await identityToken({ identityKey: rot.identity_key, identityKid: rot.identity_kid }, { site: site.siteId, sub: "x" }),
    });
    expect(t.thread.verified).toBe(true);
  });
});
