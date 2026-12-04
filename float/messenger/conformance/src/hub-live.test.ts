// Profiles "hub" (§10–§11, needs FM_HUB_TOKEN + FM_HUB_PRIVATE_KEY) and "live" (§7).
// When features.live=false the live tests are replaced by polling delivery (§6.5);
// when features.hub_socket=false the hub socket tests are replaced by long-poll (§11.3).
import { describe, expect, it } from "vitest";
import {
  cfg,
  code,
  feature,
  hasHub,
  hub,
  hubHeaders,
  newThread,
  openSocket,
  ownerReply,
  rand,
  url,
  visitor,
  type MessageT,
} from "./client";

const live = await feature("live");
const hubSocket = await feature("hub_socket");

interface Queued {
  seq: number;
  event: { kind: string; site_id: string; thread?: { id: string }; thread_id?: string; message?: MessageT };
}

/** Long-polls until an event for `threadId` matching `kind` shows up (other tests share the queue). */
async function pullFor(threadId: string, kind: string, after = 0, rounds = 10): Promise<Queued> {
  let cursor = after;
  for (let i = 0; i < rounds; i++) {
    const r = await hub("GET", "/v1/hub/pull", undefined, { after: String(cursor), wait: "5" });
    expect(r.status).toBe(200);
    const b = (await r.json()) as { events: Queued[]; acked: number };
    const hit = b.events.find((e) => e.event.kind === kind && (e.event.thread?.id ?? e.event.thread_id) === threadId);
    if (hit) return hit;
    if (b.events.length) cursor = b.events[b.events.length - 1].seq;
  }
  throw new Error(`no ${kind} event for ${threadId}`);
}

describe.skipIf(!hasHub)("§10.1 hub request signing", () => {
  it("a signed request works; replayed, stale, tampered or unsigned ones fail", async () => {
    const full = url("/v1/hub/sites");
    const h = hubHeaders("GET", full);
    expect((await fetch(full, { headers: h })).status).toBe(200);
    const replay = await fetch(full, { headers: h });
    expect(replay.status).toBe(401);
    expect(await code(replay)).toBe("replayed_request");

    const stale = { ...hubHeaders("GET", full), "X-FM-Timestamp": String(Math.floor(Date.now() / 1000) - 900) };
    expect(await code(await fetch(full, { headers: stale }))).toBe("stale_request");

    // Signature over a different path.
    const other = hubHeaders("GET", url("/v1/hub/audit"));
    expect(await code(await fetch(full, { headers: other }))).toBe("bad_signature");

    const unsigned = await fetch(full, { headers: { Authorization: `Bearer ${cfg.hubToken}` } });
    expect(unsigned.status).toBe(401);
  });

  it("body tampering breaks the signature", async () => {
    const t = await newThread();
    const full = url(`/v1/hub/sites/${cfg.siteId}/threads/${t.thread.id}/replies`);
    const signedBody = JSON.stringify({ text: "signed", approval_id: `ap_${rand(12)}` });
    const h = { ...hubHeaders("POST", full, signedBody), "Content-Type": "application/json" };
    const r = await fetch(full, { method: "POST", headers: h, body: JSON.stringify({ text: "tampered", approval_id: `ap_${rand(12)}` }) });
    expect(await code(r)).toBe("bad_signature");
  });
});

describe.skipIf(!hasHub)("§10.3–10.4 hub sites, threads and replies", () => {
  it("lists this site and its threads", async () => {
    const sites = (await (await hub("GET", "/v1/hub/sites")).json()) as { sites: { site_id: string }[] };
    expect(sites.sites.map((s) => s.site_id)).toContain(cfg.siteId);
    await newThread();
    const list = await hub("GET", `/v1/hub/sites/${cfg.siteId}/threads`, undefined, { limit: "50" });
    expect(list.status).toBe(200);
  });

  it("owner reply reaches the visitor; approval ids are single use", async () => {
    const t = await newThread();
    const approval = `ap_${rand(12)}`;
    const r = await ownerReply(t.thread.id, "owner answer", approval);
    expect(r.status).toBe(201);
    const b = (await r.json()) as { message: MessageT };
    expect(b.message).toMatchObject({ author: "owner", text: "owner answer", thread_id: t.thread.id });
    const again = await ownerReply(t.thread.id, "second", approval);
    expect(again.status).toBe(409);
    expect(await code(again)).toBe("approval_reused");
    const msgs = (await (await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token })).json()) as { messages: MessageT[] };
    expect(msgs.messages.map((m) => m.author)).toEqual(["visitor", "owner"]);
  });

  it("a reply needs an approval id", async () => {
    const t = await newThread();
    const r = await hub("POST", `/v1/hub/sites/${cfg.siteId}/threads/${t.thread.id}/replies`, { text: "no approval" });
    expect(r.status).toBe(400);
  });

  it("status changes and unknown threads", async () => {
    const t = await newThread();
    const p = await hub("PATCH", `/v1/hub/sites/${cfg.siteId}/threads/${t.thread.id}`, { status: "closed" });
    expect(p.status).toBe(200);
    const v = (await (await visitor(`/v1/threads/${t.thread.id}`, { token: t.thread_token })).json()) as { thread: { status: string } };
    expect(v.thread.status).toBe("closed");
    const missing = await ownerReply(`t_${"0".repeat(26)}`, "nobody");
    expect(missing.status).toBe(404);
  });
});

describe.skipIf(!hasHub)("§11.3 delivery by pull/ack (always available)", () => {
  it("visitor messages arrive as message.new; ack is cumulative", async () => {
    const t = await newThread(`pull ${rand()}`);
    const ev = await pullFor(t.thread.id, "message.new");
    expect(ev.event.site_id).toBe(cfg.siteId);
    expect(ev.event.message?.author).toBe("visitor");
    const ack = await hub("POST", "/v1/hub/ack", { seq: ev.seq });
    expect(ack.status).toBe(200);
    expect(((await ack.json()) as { acked: number }).acked).toBeGreaterThanOrEqual(ev.seq);
  });
});

describe.skipIf(!hasHub || !hubSocket)("§11.2 hub socket", () => {
  it("hello, then live delivery after resume", async () => {
    const full = url("/v1/hub/connect");
    const s = await openSocket(full, hubHeaders("GET", full));
    await s.waitFor((f) => f.type === "hello");
    s.ws.send(JSON.stringify({ type: "resume" }));
    // Give the replay a moment, then create a thread and expect it live.
    await new Promise((r) => setTimeout(r, 300));
    const t = await newThread(`socket ${rand()}`);
    const f = await s.waitFor(
      (x) => x.type === "deliver" && ((x.event as Queued["event"]).thread?.id ?? "") === t.thread.id,
      10000,
    );
    expect(typeof f.seq).toBe("number");
    s.ws.send(JSON.stringify({ type: "ping" }));
    await s.waitFor((x) => x.type === "pong");
    s.ws.close();
  });
});

describe.skipIf(!hasHub || hubSocket)("§11.2 fallback: hub_socket=false uses long-poll", () => {
  it("long-poll returns within the wait window", async () => {
    const started = Date.now();
    const t = setTimeout(() => void newThread(`late ${rand()}`), 1000);
    const r = await hub("GET", "/v1/hub/pull", undefined, { after: String(Number.MAX_SAFE_INTEGER - 1), wait: "3" });
    clearTimeout(t);
    expect(r.status).toBe(200);
    expect(Date.now() - started).toBeLessThan(10000);
  });
});

describe.skipIf(!live)("§7 visitor live socket", () => {
  it("auth, resume, and live owner replies", async () => {
    const t = await newThread("live start");
    const s = await openSocket(url(`/v1/threads/${t.thread.id}/live`, { site: cfg.siteKey }), { Origin: cfg.origin });
    s.ws.send(JSON.stringify({ type: "auth", token: t.thread_token }));
    await s.waitFor((f) => f.type === "ready");
    s.ws.send(JSON.stringify({ type: "resume", after: null }));
    await s.waitFor((f) => f.type === "synced");
    expect(s.frames.some((f) => f.type === "message" && (f.message as MessageT).text === "live start")).toBe(true);
    if (hasHub) {
      await ownerReply(t.thread.id, "pushed live");
      await s.waitFor((f) => f.type === "message" && (f.message as MessageT).text === "pushed live");
    } else {
      await visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text: "second" } });
      await s.waitFor((f) => f.type === "message" && (f.message as MessageT).text === "second");
    }
    s.ws.close();
  });

  it("a wrong token closes the socket with 4401", async () => {
    const t = await newThread();
    const s = await openSocket(url(`/v1/threads/${t.thread.id}/live`, { site: cfg.siteKey }), { Origin: cfg.origin });
    s.ws.send(JSON.stringify({ type: "auth", token: `fmt_${"x".repeat(43)}` }));
    expect(await s.closed).toBe(4401);
  });
});

describe.skipIf(live)("§7 fallback: live=false uses polling (§6.5)", () => {
  it("new messages show up by polling with after=cursor", async () => {
    const t = await newThread("poll start");
    const first = (await (await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token })).json()) as { next_cursor: string };
    if (hasHub) await ownerReply(t.thread.id, "polled reply");
    else await visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text: "polled reply" } });
    const next = (await (
      await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token, query: { after: first.next_cursor } })
    ).json()) as { messages: MessageT[] };
    expect(next.messages.map((m) => m.text)).toEqual(["polled reply"]);
  });
});
