// Profile "visitor" (PROTOCOL.md §2–§7, §12–§14). Required for every backend.
import { describe, expect, it } from "vitest";
import { TEXT_CORPUS } from "./corpus";
import { cfg, code, hasHub, newThread, newVisitor, ownerReply, rand, url, visitor, type MessageT, type ThreadT } from "./client";

const ISO = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$/;

function expectThread(t: ThreadT) {
  expect(t.id).toMatch(/^t_/);
  expect(["open", "waiting", "closed"]).toContain(t.status);
  expect(typeof t.verified).toBe("boolean");
  expect(typeof t.notify_email_set).toBe("boolean");
  expect(typeof t.notify_email_confirmed).toBe("boolean");
  for (const k of ["created_at", "last_activity_at", "expires_at"] as const) expect(t[k]).toMatch(ISO);
}

function expectMessage(m: MessageT) {
  expect(m.id).toMatch(/^m_/);
  expect(m.thread_id).toMatch(/^t_/);
  expect(["visitor", "owner", "system"]).toContain(m.author);
  expect(typeof m.text).toBe("string");
  expect(m.created_at).toMatch(ISO);
}

describe("§6.1 meta and common headers", () => {
  it("GET /v1/meta", async () => {
    const res = await fetch(url("/v1/meta"), { headers: { Origin: cfg.badOrigin } });
    expect(res.status).toBe(200);
    expect(res.headers.get("access-control-allow-origin")).toBe("*");
    const body = (await res.json()) as { protocol: string; features: Record<string, boolean>; limits: Record<string, number> };
    expect(body.protocol).toMatch(/^1\.\d+$/);
    expect(body.features.attachments).toBe(false);
    expect(body.limits.text_max).toBe(2000);
  });

  it("security headers on every response (§2)", async () => {
    const res = await visitor("/v1/site/config");
    expect(res.headers.get("fm-protocol")).toBe("1");
    expect(res.headers.get("cache-control")).toBe("no-store");
    expect(res.headers.get("x-content-type-options")).toBe("nosniff");
    expect(res.headers.get("referrer-policy")).toBe("no-referrer");
    expect(res.headers.get("content-security-policy")).toContain("default-src 'none'");
  });

  it("meta works as a simple request with no headers at all (§6.1)", async () => {
    const res = await fetch(url("/v1/meta"));
    expect(res.status).toBe(200);
    expect(res.headers.get("access-control-allow-origin")).toBe("*");
  });

  it("DELETE with a body → bad_request, and nothing is deleted (§2)", async () => {
    const t = await newThread();
    const res = await visitor(`/v1/threads/${t.thread.id}`, { method: "DELETE", token: t.thread_token, body: "x" });
    expect(res.status).toBe(400);
    expect(await code(res)).toBe("bad_request");
    expect((await visitor(`/v1/threads/${t.thread.id}`, { token: t.thread_token })).status).toBe(200);
  });

  it("unknown major version → unsupported_version (§18)", async () => {
    const res = await fetch(url("/v1/meta"), { headers: { "FM-Protocol": "9" } });
    expect(res.status).toBe(400);
    expect(await code(res)).toBe("unsupported_version");
  });
});

describe("§6.2 site config", () => {
  it("returns the public config", async () => {
    const res = await visitor("/v1/site/config");
    expect(res.status).toBe(200);
    const b = (await res.json()) as Record<string, unknown>;
    expect(b.site_id).toBe(cfg.siteId);
    expect(typeof b.name).toBe("string");
    expect(typeof b.notify_email).toBe("boolean");
    expect(b).toHaveProperty("theme");
    expect(b).toHaveProperty("turnstile_site_key");
  });

  it("missing / unknown site key", async () => {
    const r1 = await fetch(url("/v1/site/config"), { headers: { Origin: cfg.origin } });
    expect(await code(r1)).toBe("missing_site");
    const r2 = await fetch(url("/v1/site/config", { site: `fms_pk_${cfg.siteId}_${rand(18)}` }), { headers: { Origin: cfg.origin } });
    expect(r2.status).toBe(401);
    expect(await code(r2)).toBe("invalid_site_key");
  });
});

describe("§14 CORS and origins", () => {
  it("allowed origin gets ACAO + Vary, no credentials", async () => {
    const res = await visitor("/v1/site/config");
    expect(res.headers.get("access-control-allow-origin")).toBe(cfg.origin);
    expect(res.headers.get("vary")?.toLowerCase()).toContain("origin");
    expect(res.headers.get("access-control-allow-credentials")).toBeNull();
  });

  it("no Origin → origin_required; foreign origin → origin_not_allowed without CORS", async () => {
    const r1 = await visitor("/v1/site/config", { origin: null });
    expect(r1.status).toBe(403);
    expect(await code(r1)).toBe("origin_required");
    const r2 = await visitor("/v1/site/config", { origin: cfg.badOrigin });
    expect(r2.status).toBe(403);
    expect(r2.headers.get("access-control-allow-origin")).toBeNull();
    expect(await code(r2)).toBe("origin_not_allowed");
  });

  it("preflight answers only allowed origins", async () => {
    const ok = await visitor("/v1/threads", { method: "OPTIONS", headers: { "Access-Control-Request-Method": "POST" } });
    expect(ok.status).toBe(204);
    expect(ok.headers.get("access-control-allow-origin")).toBe(cfg.origin);
    expect(ok.headers.get("access-control-allow-headers")?.toLowerCase()).toContain("x-fm-visitor");
    const bad = await visitor("/v1/threads", { method: "OPTIONS", origin: cfg.badOrigin });
    expect(bad.status).toBe(403);
    expect(bad.headers.get("access-control-allow-origin")).toBeNull();
  });

  it("hub and admin routes reject browser origins (§9, §10)", async () => {
    for (const path of ["/v1/admin/threads", "/v1/hub/sites"]) {
      const res = await fetch(url(path), { headers: { Origin: cfg.origin, Authorization: "Bearer x" } });
      expect(res.status, path).toBe(403);
      expect(await code(res)).toBe("origin_forbidden");
      expect(res.headers.get("access-control-allow-origin")).toBeNull();
    }
  });
});

describe("§6.3–6.6 threads and messages", () => {
  it("create returns thread, token and first message", async () => {
    const text = `first ${rand()}`;
    const t = await newThread(text, { display_name: "Kim", client_msg_id: "c-1" });
    expectThread(t.thread);
    expect(t.thread.status).toBe("open");
    expect(t.thread.verified).toBe(false);
    expect(t.thread.display_name).toBe("Kim");
    expect(t.thread_token).toMatch(/^fmt_[A-Za-z0-9_-]{43,}$/);
    expectMessage(t.message);
    expect(t.message).toMatchObject({ author: "visitor", text, client_msg_id: "c-1" });
  });

  it("create requires X-FM-Visitor and text", async () => {
    const r1 = await visitor("/v1/threads", { method: "POST", body: { text: "x" } });
    expect(await code(r1)).toBe("missing_visitor");
    const r2 = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), body: {} });
    expect(await code(r2)).toBe("invalid_text");
    const r3 = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x".repeat(2001) } });
    expect(await code(r3)).toBe("text_too_long");
  });

  it("thread routes need the thread token; others look like not_found", async () => {
    const a = await newThread();
    const b = await newThread();
    expect((await visitor(`/v1/threads/${a.thread.id}`)).status).toBe(401);
    expect((await visitor(`/v1/threads/${a.thread.id}`, { token: b.thread_token })).status).toBe(404);
    const own = await visitor(`/v1/threads/${a.thread.id}`, { token: a.thread_token });
    expect(own.status).toBe(200);
    expectThread(((await own.json()) as { thread: ThreadT }).thread);
  });

  it("post, list in order, cursor paging, bad cursor", async () => {
    const t = await newThread("m1");
    for (const text of ["m2", "m3"]) {
      const r = await visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text } });
      expect(r.status).toBe(201);
      const b = (await r.json()) as { message: MessageT; thread: ThreadT };
      expectMessage(b.message);
      expectThread(b.thread);
    }
    const p1 = (await (await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token, query: { limit: "2" } })).json()) as {
      messages: MessageT[];
      next_cursor: string;
      has_more: boolean;
    };
    expect(p1.messages.map((m) => m.text)).toEqual(["m1", "m2"]);
    expect(p1.has_more).toBe(true);
    const p2 = (await (
      await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token, query: { limit: "2", after: p1.next_cursor } })
    ).json()) as { messages: MessageT[]; next_cursor: string; has_more: boolean };
    expect(p2.messages.map((m) => m.text)).toEqual(["m3"]);
    expect(p2.has_more).toBe(false);
    const p3 = (await (await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token, query: { after: p2.next_cursor } })).json()) as {
      messages: MessageT[];
      next_cursor: string;
    };
    expect(p3.messages).toEqual([]);
    expect(p3.next_cursor).toBe(p2.next_cursor);
    const bad = await visitor(`/v1/threads/${t.thread.id}/messages`, { token: t.thread_token, query: { after: "m_unknown" } });
    expect(await code(bad)).toBe("bad_cursor");
  });

  it("client_msg_id is idempotent; quick duplicate text is refused", async () => {
    const t = await newThread();
    const send = (text: string, client_msg_id?: string) =>
      visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text, client_msg_id } });
    const a = await send("same", "k1");
    const b = await send("same", "k1");
    expect(a.status).toBe(201);
    expect(b.status).toBe(200);
    expect(((await b.json()) as { message: MessageT }).message.id).toBe(((await a.json()) as { message: MessageT }).message.id);
    const dup = await send("same");
    expect(dup.status).toBe(409);
    expect(await code(dup)).toBe("duplicate_message");
  });

  it("no more than 3 non-closed threads per visitor", async () => {
    const v = newVisitor();
    for (let i = 0; i < 3; i++) {
      expect((await visitor("/v1/threads", { method: "POST", visitor: v, body: { text: `t${i} ${rand()}` } })).status).toBe(201);
    }
    const r = await visitor("/v1/threads", { method: "POST", visitor: v, body: { text: "fourth" } });
    expect(r.status).toBe(429);
    expect(await code(r)).toBe("thread_limit");
  });

  it("per-visitor rate limit returns 429 with Retry-After", async () => {
    const t = await newThread();
    let limited: Response | null = null;
    for (let i = 0; i < 8 && !limited; i++) {
      const r = await visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text: `burst ${i}` } });
      if (r.status === 429) limited = r;
    }
    expect(limited).not.toBeNull();
    const l = limited as Response;
    expect(Number(l.headers.get("retry-after"))).toBeGreaterThan(0);
    const b = (await l.json()) as { error: { code: string; retry_after: number } };
    expect(b.error.code).toBe("rate_limited");
    expect(b.error.retry_after).toBeGreaterThan(0);
  });

  it("attachments and non-JSON bodies are refused", async () => {
    const r1 = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x", attachments: [] } });
    expect(await code(r1)).toBe("attachments_disabled");
    const r2 = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), headers: { "Content-Type": "text/plain" } });
    expect(r2.status).toBe(415);
    const r3 = await visitor("/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x", pad: "p".repeat(20000) } });
    expect(r3.status).toBe(413);
  });

  it("errors use the standard envelope", async () => {
    const r = await visitor("/v1/threads", { method: "POST", body: { text: "x" } });
    const b = (await r.json()) as { error: { code: string; message: string } };
    expect(typeof b.error.code).toBe("string");
    expect(typeof b.error.message).toBe("string");
  });
});

describe("§5 plain text", () => {
  it("every corpus entry is stored and returned exactly as normalized, as JSON", async () => {
    // A new thread every few messages keeps under the per-visitor limit, and on repeated
    // text, since the same text twice within 30 s is refused as a duplicate.
    let t = await newThread();
    let sent = new Set<string>();
    let posts = 0;
    for (const c of TEXT_CORPUS) {
      if (posts >= 3 || (c.expect !== null && sent.has(c.expect))) {
        t = await newThread();
        sent = new Set();
        posts = 0;
      }
      posts++;
      const r = await visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text: c.input } });
      if (c.expect === null) {
        expect(await code(r), c.name).toBe("invalid_text");
        continue;
      }
      sent.add(c.expect);
      expect(r.status, c.name).toBe(201);
      expect(r.headers.get("content-type"), c.name).toContain("application/json");
      expect(((await r.json()) as { message: MessageT }).message.text, c.name).toBe(c.expect);
    }
  });
});

describe("§6.9 / §6.10 notify and delete", () => {
  it("notify on/off never echoes the address", async () => {
    const cfgRes = (await (await visitor("/v1/site/config")).json()) as { notify_email: boolean };
    const t = await newThread();
    const address = ["conformance", "example.invalid"].join("@");
    const on = await visitor(`/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: address } });
    if (!cfgRes.notify_email) {
      expect(await code(on)).toBe("notify_disabled");
      return;
    }
    const onText = await on.text();
    expect(onText).not.toContain(address);
    const onThread = (JSON.parse(onText) as { thread: ThreadT }).thread;
    expect(onThread.notify_email_set).toBe(true);
    // §16 double opt-in: setting an address never confirms it.
    expect(onThread.notify_email_confirmed).toBe(false);
    const bad = await visitor(`/v1/threads/${t.thread.id}/notify`, { method: "PUT", token: t.thread_token, body: { email: "nope" } });
    expect(await code(bad)).toBe("invalid_email");
    const off = await visitor(`/v1/threads/${t.thread.id}/notify`, { method: "DELETE", token: t.thread_token });
    expect(((await off.json()) as { thread: ThreadT }).thread.notify_email_set).toBe(false);
  });

  it("visitor delete removes the thread", async () => {
    const t = await newThread();
    expect((await visitor(`/v1/threads/${t.thread.id}`, { method: "DELETE", token: t.thread_token })).status).toBe(204);
    expect((await visitor(`/v1/threads/${t.thread.id}`, { token: t.thread_token })).status).toBe(404);
  });
});

describe.skipIf(!hasHub)("§4.1 status transitions (needs hub for owner replies)", () => {
  it("open → waiting on owner reply → open on visitor message", async () => {
    const t = await newThread();
    const r = await ownerReply(t.thread.id, "owner says hi");
    expect(r.status).toBe(201);
    const after = (await (await visitor(`/v1/threads/${t.thread.id}`, { token: t.thread_token })).json()) as { thread: ThreadT };
    expect(after.thread.status).toBe("waiting");
    const p = await visitor(`/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body: { text: "visitor again" } });
    expect(((await p.json()) as { thread: ThreadT }).thread.status).toBe("open");
  });
});
