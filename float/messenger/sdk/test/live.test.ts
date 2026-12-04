import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { init } from "../src/client.js";
import type { MessengerError } from "../src/errors.js";
import type { LiveState } from "../src/live.js";
import type { Message, Thread } from "../src/types.js";
import { BASE, FakeSocket, FakeSocketCtor, SITE, TOKEN, apiError, json, message, mockFetch, thread } from "./helpers.js";
import type { Call } from "./helpers.js";

type Page = { messages: Message[]; next_cursor: string | null; has_more: boolean };

function setup(opts: { live?: boolean; ws?: boolean; pages?: (after: string | null) => Page | Response } = {}) {
  const pages = opts.pages ?? ((after) => ({ messages: [], next_cursor: after, has_more: false }));
  const { fetch, calls } = mockFetch((c: Call) => {
    const p = c.url.pathname;
    if (p === "/v1/meta") return json(200, { protocol: "1.0", features: { live: opts.live ?? true }, limits: {} });
    if (p === "/v1/threads") {
      return json(201, { thread: thread(), thread_token: TOKEN, message: message("m_1") });
    }
    if (p === "/v1/threads/t_1/messages") {
      const r = pages(c.url.searchParams.get("after"));
      return r instanceof Response ? r : json(200, r);
    }
    if (p === "/v1/threads/t_1") return json(200, { thread: thread("t_1", { status: "waiting" }) });
    return apiError(404, "not_found");
  });
  const m = init({
    site: SITE,
    baseUrl: BASE,
    fetch,
    storage: "memory",
    WebSocket: opts.ws === false ? null : FakeSocketCtor,
    retries: 0,
    live: { random: () => 1, backoffBaseMs: 1000, backoffMaxMs: 30000, pollIntervalMs: 4000, socketRetryMs: 60000 },
  });
  const got: Message[] = [];
  const threads: Thread[] = [];
  const states: LiveState[] = [];
  const errors: MessengerError[] = [];
  let deleted = 0;
  const handlers = {
    onMessage: (x: Message) => got.push(x),
    onThread: (t: Thread) => threads.push(t),
    onState: (s: LiveState) => states.push(s),
    onError: (e: MessengerError) => errors.push(e),
    onDeleted: () => deleted++,
  };
  return { m, calls, got, threads, states, errors, handlers, deletedCount: () => deleted };
}

/** Lets pending promises (meta fetch etc.) settle under fake timers. */
async function flush(): Promise<void> {
  for (let i = 0; i < 10; i++) await Promise.resolve();
  await vi.advanceTimersByTimeAsync(0);
}

beforeEach(() => {
  vi.useFakeTimers();
  FakeSocket.reset();
});
afterEach(() => {
  vi.useRealTimers();
});

describe("live socket (§7)", () => {
  it("authenticates with the first frame, never puts the token in the URL", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    const sub = s.m.subscribe("t_1", s.handlers, { after: "m_1" });
    await flush();
    const ws = FakeSocket.last();
    expect(ws.url).toBe(`wss://relay.example.com/v1/threads/t_1/live?site=${encodeURIComponent(SITE)}`);
    expect(ws.url).not.toContain("fmt_");
    ws.open();
    expect(ws.sent[0]).toEqual({ type: "auth", token: TOKEN });
    ws.push({ type: "ready", thread: thread(), cursor: "m_3" });
    expect(ws.sent[1]).toEqual({ type: "resume", after: "m_1" });
    expect(sub.state).toBe("live");
    ws.push({ type: "message", message: message("m_2") });
    ws.push({ type: "message", message: message("m_3") });
    ws.push({ type: "synced", cursor: "m_3" });
    ws.push({ type: "message", message: message("m_3") }); // duplicate
    ws.push({ type: "mystery", x: 1 }); // unknown frame ignored
    expect(s.got.map((x) => x.id)).toEqual(["m_2", "m_3"]);
    sub.close();
    expect(ws.closedWith).toBe(1000);
  });

  it("without `after`, starts from the ready cursor and does not replay", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers);
    await flush();
    const ws = FakeSocket.last();
    ws.open();
    ws.push({ type: "ready", thread: thread(), cursor: "m_9" });
    expect(ws.sent.filter((f) => f.type === "resume")).toHaveLength(0);
  });

  it("reconnects with exponential backoff and resumes from the last seen id", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers, { after: null });
    await flush();
    const a = FakeSocket.last();
    a.open();
    a.push({ type: "ready", thread: thread(), cursor: "m_1" });
    expect(a.sent[1]).toEqual({ type: "resume", after: null });
    a.push({ type: "message", message: message("m_1") });
    a.push({ type: "message", message: message("m_2") });
    a.serverClose(1001);
    expect(s.states.at(-1)).toBe("reconnecting");
    await vi.advanceTimersByTimeAsync(999);
    expect(FakeSocket.instances).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    const b = FakeSocket.last();
    expect(b).not.toBe(a);
    b.open();
    b.push({ type: "ready", thread: thread(), cursor: "m_3" });
    expect(b.sent[1]).toEqual({ type: "resume", after: "m_2" });
    b.push({ type: "message", message: message("m_2") }); // replay overlap
    b.push({ type: "message", message: message("m_3") });
    expect(s.got.map((x) => x.id)).toEqual(["m_1", "m_2", "m_3"]);
  });

  it("backoff doubles across failed opens: 1s, 2s, then falls back to polling", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers, { after: "m_1" });
    await flush();
    FakeSocket.last().serverClose(1006);
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(2);
    FakeSocket.last().serverClose(1006);
    await vi.advanceTimersByTimeAsync(1999);
    expect(FakeSocket.instances).toHaveLength(2);
    await vi.advanceTimersByTimeAsync(1);
    expect(FakeSocket.instances).toHaveLength(3);
    FakeSocket.last().serverClose(1006);
    await flush();
    expect(s.states.at(-1)).toBe("polling");
    expect(s.calls.some((c) => c.url.pathname === "/v1/threads/t_1/messages")).toBe(true);
  });

  it("stops on 4401 with an auth error", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    const sub = s.m.subscribe("t_1", s.handlers);
    await flush();
    FakeSocket.last().serverClose(4401);
    expect(sub.state).toBe("closed");
    expect(s.errors[0]?.code).toBe("unauthorized");
    await vi.advanceTimersByTimeAsync(120000);
    expect(FakeSocket.instances).toHaveLength(1);
  });

  it("deleted frame / 4404 → onDeleted once, token forgotten, stopped", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers);
    await flush();
    const ws = FakeSocket.last();
    ws.open();
    ws.push({ type: "ready", thread: thread(), cursor: null });
    ws.push({ type: "deleted" });
    ws.serverClose(4404);
    expect(s.deletedCount()).toBe(1);
    expect(s.m.threadIds()).toEqual([]);
  });

  it("4429 waits at least the max backoff before reconnecting", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers);
    await flush();
    const ws = FakeSocket.last();
    ws.open();
    ws.push({ type: "ready", thread: thread(), cursor: null });
    ws.serverClose(4429);
    await vi.advanceTimersByTimeAsync(29999);
    expect(FakeSocket.instances).toHaveLength(1);
    await vi.advanceTimersByTimeAsync(1);
    expect(FakeSocket.instances).toHaveLength(2);
  });

  it("a missing pong closes the socket and reconnects", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers);
    await flush();
    const ws = FakeSocket.last();
    ws.open();
    ws.push({ type: "ready", thread: thread(), cursor: null });
    await vi.advanceTimersByTimeAsync(25000);
    expect(ws.sent.at(-1)).toEqual({ type: "ping" });
    await vi.advanceTimersByTimeAsync(25000); // no pong
    expect(ws.closedWith).toBeDefined();
    await vi.advanceTimersByTimeAsync(1000);
    expect(FakeSocket.instances).toHaveLength(2);
  });
});

describe("features.live = false (§7 optional)", () => {
  it("never opens a WebSocket and polls §6.5 instead", async () => {
    let served = false;
    const s = setup({
      live: false,
      pages: (after) => {
        if (after === "m_1" && !served) {
          served = true;
          return { messages: [message("m_2", "owner", "reply")], next_cursor: "m_2", has_more: false };
        }
        return { messages: [], next_cursor: after, has_more: false };
      },
    });
    await s.m.createThread({ text: "hi" });
    const sub = s.m.subscribe("t_1", s.handlers, { after: "m_1" });
    await flush();
    expect(sub.state).toBe("polling");
    expect(s.got.map((x) => x.id)).toEqual(["m_2"]);
    // owner message → thread refreshed
    expect(s.threads.at(-1)?.status).toBe("waiting");
    await vi.advanceTimersByTimeAsync(4000);
    await vi.advanceTimersByTimeAsync(120000);
    expect(FakeSocket.instances).toHaveLength(0);
    const afters = s.calls.filter((c) => c.url.pathname.endsWith("/messages")).map((c) => c.url.searchParams.get("after"));
    expect(afters[0]).toBe("m_1");
    expect(afters.slice(1).every((a) => a === "m_2")).toBe(true);
    sub.close();
  });

  it("polling backs off on 429 using retry_after", async () => {
    let n = 0;
    const s = setup({
      ws: false,
      pages: (after) => {
        n++;
        if (n === 2) return apiError(429, "rate_limited", { retry_after: 20 }, { "Retry-After": "20" });
        return { messages: [], next_cursor: after, has_more: false };
      },
    });
    await s.m.createThread({ text: "hi" });
    s.m.subscribe("t_1", s.handlers, { after: "m_1" });
    await flush();
    await vi.advanceTimersByTimeAsync(4000); // second poll → 429
    expect(s.errors[0]?.code).toBe("rate_limited");
    await vi.advanceTimersByTimeAsync(19999);
    expect(n).toBe(2);
    await vi.advanceTimersByTimeAsync(1);
    expect(n).toBe(3);
  });

  it("polling 404 means the thread is gone", async () => {
    const s = setup({ ws: false, pages: () => apiError(404, "not_found") });
    await s.m.createThread({ text: "hi" });
    const sub = s.m.subscribe("t_1", s.handlers, { after: "m_1" });
    await flush();
    expect(s.deletedCount()).toBe(1);
    expect(sub.state).toBe("closed");
  });

  it("while polling, a successful socket probe takes over", async () => {
    const s = setup();
    await s.m.createThread({ text: "hi" });
    const sub = s.m.subscribe("t_1", s.handlers, { after: "m_1" });
    await flush();
    for (let i = 0; i < 3; i++) {
      FakeSocket.last().serverClose(1006);
      await vi.advanceTimersByTimeAsync(4000);
    }
    expect(sub.state).toBe("polling");
    const before = FakeSocket.instances.length;
    await vi.advanceTimersByTimeAsync(60000);
    expect(FakeSocket.instances.length).toBe(before + 1);
    const probe = FakeSocket.last();
    probe.open();
    probe.push({ type: "ready", thread: thread(), cursor: "m_1" });
    expect(sub.state).toBe("live");
    const polls = s.calls.length;
    await vi.advanceTimersByTimeAsync(20000);
    expect(s.calls.length).toBe(polls);
  });
});
