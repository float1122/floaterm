// End-to-end visitor ↔ hub flow, cursors, live socket, status transitions.
import { SELF } from "cloudflare:test";
import { describe, expect, it } from "vitest";
import {
  BASE,
  ORIGIN,
  approvalId,
  createThread,
  errorCode,
  hubFetch,
  newVisitor,
  ownerReply,
  pull,
  setup,
  visitorFetch,
} from "./helpers";

describe("meta and config", () => {
  it("serves /v1/meta to any origin with security headers", async () => {
    const res = await SELF.fetch(`${BASE}/v1/meta`, { headers: { Origin: "https://anything.example" } });
    expect(res.status).toBe(200);
    expect(res.headers.get("Access-Control-Allow-Origin")).toBe("*");
    expect(res.headers.get("FM-Protocol")).toBe("1");
    expect(res.headers.get("X-Content-Type-Options")).toBe("nosniff");
    expect(res.headers.get("Cache-Control")).toBe("no-store");
    const body = (await res.json()) as { protocol: string; features: Record<string, boolean> };
    expect(body.protocol).toBe("1.0");
    expect(body.features.attachments).toBe(false);
    expect(body.features.hub_socket).toBe(true);
  });

  it("serves site config for an allowed origin", async () => {
    const { site } = await setup({ greeting: "Hi", accent: "#0B6E4F" });
    const res = await visitorFetch(site, "/v1/site/config");
    expect(res.status).toBe(200);
    expect(res.headers.get("Access-Control-Allow-Origin")).toBe(ORIGIN);
    const body = (await res.json()) as Record<string, unknown>;
    expect(body).toMatchObject({ site_id: site.siteId, name: "Example Shop", greeting: "Hi", theme: { accent: "#0b6e4f" }, notify_email: true });
  });

  it("rejects unknown versions and unknown routes", async () => {
    const res = await SELF.fetch(`${BASE}/v1/meta`, { headers: { "FM-Protocol": "2" } });
    expect(await errorCode(res)).toBe("unsupported_version");
    const nf = await SELF.fetch(`${BASE}/v2/meta`);
    expect(nf.status).toBe(404);
  });
});

describe("conversation flow", () => {
  it("visitor creates a thread, hub receives it, owner replies, visitor reads it", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "When will my order ship?", { display_name: "Kim" });
    expect(t.thread.status).toBe("open");
    expect(t.thread_token).toMatch(/^fmt_/);
    expect(t.message.text).toBe("When will my order ship?");

    const q = await pull(hub);
    expect(q.events).toHaveLength(1);
    expect(q.events[0].event).toMatchObject({ kind: "message.new", site_id: site.siteId });
    const ev = q.events[0].event as { thread: Record<string, unknown>; message: Record<string, unknown> };
    expect(ev.thread.display_name).toBe("Kim");
    expect(ev.thread.identity).toBeNull();
    expect(ev.message.text).toBe("When will my order ship?");

    const reply = await ownerReply(hub, site, t.thread.id, "Tomorrow!");
    expect(reply.status).toBe(201);
    const rb = (await reply.json()) as { message: { author: string }; thread: { status: string } };
    expect(rb.message.author).toBe("owner");
    expect(rb.thread.status).toBe("waiting");

    const list = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { token: t.thread_token });
    const lb = (await list.json()) as { messages: { author: string; text: string }[]; next_cursor: string };
    expect(lb.messages.map((m) => [m.author, m.text])).toEqual([
      ["visitor", "When will my order ship?"],
      ["owner", "Tomorrow!"],
    ]);

    // Poll from the cursor: nothing new.
    const again = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages?after=${lb.next_cursor}`, { token: t.thread_token });
    const ab = (await again.json()) as { messages: unknown[]; next_cursor: string; has_more: boolean };
    expect(ab.messages).toEqual([]);
    expect(ab.next_cursor).toBe(lb.next_cursor);
    expect(ab.has_more).toBe(false);

    // A visitor follow-up reopens the thread.
    const post = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, {
      method: "POST",
      token: t.thread_token,
      visitor: t.visitor,
      body: { text: "Thanks" },
    });
    expect(post.status).toBe(201);
    expect(((await post.json()) as { thread: { status: string } }).thread.status).toBe("open");
  });

  it("paginates with after/limit and rejects unknown cursors", async () => {
    const { site } = await setup();
    const t = await createThread(site, "one");
    for (const text of ["two", "three"]) {
      await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text } });
    }
    const p1 = (await (await visitorFetch(site, `/v1/threads/${t.thread.id}/messages?limit=2`, { token: t.thread_token })).json()) as {
      messages: { text: string }[];
      next_cursor: string;
      has_more: boolean;
    };
    expect(p1.messages.map((m) => m.text)).toEqual(["one", "two"]);
    expect(p1.has_more).toBe(true);
    const p2 = (await (
      await visitorFetch(site, `/v1/threads/${t.thread.id}/messages?limit=2&after=${p1.next_cursor}`, { token: t.thread_token })
    ).json()) as { messages: { text: string }[]; has_more: boolean };
    expect(p2.messages.map((m) => m.text)).toEqual(["three"]);
    expect(p2.has_more).toBe(false);

    const bad = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages?after=m_00000000000000000000000000`, { token: t.thread_token });
    expect(await errorCode(bad)).toBe("bad_cursor");
  });

  it("client_msg_id is idempotent and duplicates are suppressed", async () => {
    const { site } = await setup();
    const t = await createThread(site, "first");
    const send = (text: string, client_msg_id?: string) =>
      visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text, client_msg_id } });
    const a = await send("same text", "c-1");
    expect(a.status).toBe(201);
    const b = await send("same text", "c-1");
    expect(b.status).toBe(200);
    expect(((await b.json()) as { message: { id: string } }).message.id).toBe(((await a.json()) as { message: { id: string } }).message.id);
    const dup = await send("same text");
    expect(dup.status).toBe(409);
    expect(await errorCode(dup)).toBe("duplicate_message");
  });

  it("hub can set status, list threads and read messages", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "hi");
    const patch = await hubFetch(hub, "PATCH", `/v1/hub/sites/${site.siteId}/threads/${t.thread.id}`, { status: "closed" });
    expect(((await patch.json()) as { thread: { status: string } }).thread.status).toBe("closed");
    const bad = await hubFetch(hub, "PATCH", `/v1/hub/sites/${site.siteId}/threads/${t.thread.id}`, { status: "archived" });
    expect(await errorCode(bad)).toBe("bad_request");
    const list = (await (await hubFetch(hub, "GET", `/v1/hub/sites/${site.siteId}/threads`)).json()) as { threads: { id: string; visitor_ref: string }[] };
    expect(list.threads.map((x) => x.id)).toEqual([t.thread.id]);
    expect(list.threads[0].visitor_ref).toMatch(/^[0-9a-f]{16}$/);
    const msgs = (await (await hubFetch(hub, "GET", `/v1/hub/sites/${site.siteId}/threads/${t.thread.id}/messages`)).json()) as {
      messages: { text: string }[];
    };
    expect(msgs.messages.map((m) => m.text)).toEqual(["hi"]);
  });

  it("approval ids are single use", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "hi");
    const ap = approvalId();
    expect((await ownerReply(hub, site, t.thread.id, "one", ap)).status).toBe(201);
    const again = await ownerReply(hub, site, t.thread.id, "two", ap);
    expect(again.status).toBe(409);
    expect(await errorCode(again)).toBe("approval_reused");
    const missing = await hubFetch(hub, "POST", `/v1/hub/sites/${site.siteId}/threads/${t.thread.id}/replies`, { text: "x" });
    expect(await errorCode(missing)).toBe("bad_request");
  });

  it("a hub cannot touch another hub's site", async () => {
    const a = await setup();
    const b = await setup();
    const t = await createThread(a.site, "hi");
    const res = await ownerReply(b.hub, a.site, t.thread.id, "nope");
    expect(res.status).toBe(404);
    const sites = (await (await hubFetch(b.hub, "GET", "/v1/hub/sites")).json()) as { sites: { site_id: string }[] };
    expect(sites.sites.map((s) => s.site_id)).toEqual([b.site.siteId]);
  });

  it("enforces the 3 open threads per visitor cap", async () => {
    const { site } = await setup();
    const visitor = newVisitor();
    for (let i = 0; i < 3; i++) await createThread(site, `q${i}`, {}, visitor);
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor, body: { text: "q4" } });
    expect(res.status).toBe(429);
    expect(await errorCode(res)).toBe("thread_limit");
    expect(res.headers.get("Retry-After")).toBeTruthy();
  });
});

describe("hub queue", () => {
  it("acks are cumulative and acked events are not replayed", async () => {
    const { hub, site } = await setup();
    await createThread(site, "a");
    await createThread(site, "b");
    const q = await pull(hub);
    expect(q.events.map((e) => e.seq)).toEqual([1, 2]);
    const ack = await hubFetch(hub, "POST", "/v1/hub/ack", { seq: 1 });
    expect(((await ack.json()) as { acked: number }).acked).toBe(1);
    const lower = await hubFetch(hub, "POST", "/v1/hub/ack", { seq: 0 });
    expect(((await lower.json()) as { acked: number }).acked).toBe(1);
    const q2 = await pull(hub, 0);
    expect(q2.events.map((e) => e.seq)).toEqual([2]);
    expect(q2.acked).toBe(1);
  });

  it("hub socket: hello, resume replay, live delivery, reply over the socket", async () => {
    const { hub, site } = await setup();
    await createThread(site, "before connect");
    const res = await hubFetch(hub, "GET", "/v1/hub/connect", undefined, { Upgrade: "websocket" });
    expect(res.status).toBe(101);
    const ws = res.webSocket as WebSocket;
    ws.accept();
    const frames: Record<string, unknown>[] = [];
    const waitFor = async (pred: (f: Record<string, unknown>) => boolean) => {
      for (let i = 0; i < 100; i++) {
        const f = frames.find(pred);
        if (f) return f;
        await new Promise((r) => setTimeout(r, 10));
      }
      throw new Error(`frame not received; got ${JSON.stringify(frames)}`);
    };
    ws.addEventListener("message", (e) => frames.push(JSON.parse(e.data as string)));
    const hello = await waitFor((f) => f.type === "hello");
    expect(hello.acked).toBe(0);
    ws.send(JSON.stringify({ type: "resume", after: 0 }));
    const first = await waitFor((f) => f.type === "deliver" && f.seq === 1);
    expect((first.event as { kind: string }).kind).toBe("message.new");

    const t = await createThread(site, "while connected");
    const live = await waitFor((f) => f.type === "deliver" && f.seq === 2);
    expect(((live.event as { message: { text: string } }).message.text)).toBe("while connected");

    ws.send(JSON.stringify({ type: "reply", req_id: "r1", site_id: site.siteId, thread_id: t.thread.id, text: "hello back", approval_id: approvalId() }));
    const result = await waitFor((f) => f.type === "result" && f.req_id === "r1");
    expect(result.ok).toBe(true);
    ws.send(JSON.stringify({ type: "ack", seq: 2 }));
    ws.send(JSON.stringify({ type: "ping" }));
    await waitFor((f) => f.type === "pong");
    ws.close();
  });
});

describe("visitor live socket", () => {
  it("authenticates by first frame and pushes owner replies", async () => {
    const { hub, site } = await setup();
    const t = await createThread(site, "hi");
    const res = await SELF.fetch(`${BASE}/v1/threads/${t.thread.id}/live?site=${site.siteKey}`, {
      headers: { Upgrade: "websocket", Origin: ORIGIN },
    });
    expect(res.status).toBe(101);
    const ws = res.webSocket as WebSocket;
    ws.accept();
    const frames: Record<string, unknown>[] = [];
    ws.addEventListener("message", (e) => frames.push(JSON.parse(e.data as string)));
    const waitFor = async (pred: (f: Record<string, unknown>) => boolean) => {
      for (let i = 0; i < 100; i++) {
        const f = frames.find(pred);
        if (f) return f;
        await new Promise((r) => setTimeout(r, 10));
      }
      throw new Error(`frame not received; got ${JSON.stringify(frames)}`);
    };
    ws.send(JSON.stringify({ type: "auth", token: t.thread_token }));
    const ready = await waitFor((f) => f.type === "ready");
    expect(ready.cursor).toBe(t.message.id);
    ws.send(JSON.stringify({ type: "resume", after: null }));
    await waitFor((f) => f.type === "synced");
    expect(frames.filter((f) => f.type === "message")).toHaveLength(1);
    await ownerReply(hub, site, t.thread.id, "pushed");
    const pushed = await waitFor((f) => f.type === "message" && (f.message as { author: string }).author === "owner");
    expect((pushed.message as { text: string }).text).toBe("pushed");
    ws.close();
  });

  it("closes sockets that send a wrong token", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const res = await SELF.fetch(`${BASE}/v1/threads/${t.thread.id}/live?site=${site.siteKey}`, {
      headers: { Upgrade: "websocket", Origin: ORIGIN },
    });
    const ws = res.webSocket as WebSocket;
    ws.accept();
    const closed = new Promise<number>((resolve) => ws.addEventListener("close", (e) => resolve(e.code)));
    ws.send(JSON.stringify({ type: "auth", token: `fmt_${"x".repeat(43)}` }));
    expect(await closed).toBe(4401);
  });

  it("refuses the upgrade from a foreign origin", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const res = await SELF.fetch(`${BASE}/v1/threads/${t.thread.id}/live?site=${site.siteKey}`, {
      headers: { Upgrade: "websocket", Origin: "https://evil.example" },
    });
    expect(res.status).toBe(403);
  });
});
