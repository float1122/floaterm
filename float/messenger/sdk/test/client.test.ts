import { describe, expect, it } from "vitest";
import { init } from "../src/client.js";
import { MessengerError, isMessengerError, PROTOCOL_ERROR_CODES } from "../src/errors.js";
import { BASE, SITE, TOKEN, apiError, json, memStorage, message, mockFetch, thread } from "./helpers.js";

function created(id = "t_1") {
  return json(201, { thread: thread(id), thread_token: TOKEN, message: message("m_1", "visitor", "hello", id) });
}

async function expectCode(p: Promise<unknown>, code: string): Promise<MessengerError> {
  try {
    await p;
  } catch (e) {
    expect(isMessengerError(e)).toBe(true);
    expect((e as MessengerError).code).toBe(code);
    return e as MessengerError;
  }
  throw new Error(`expected ${code}`);
}

describe("init", () => {
  it("refuses a secret key", () => {
    expect(() => init({ site: "fms_sk_abcd2345efgh_secret", baseUrl: BASE })).toThrowError(
      expect.objectContaining({ code: "secret_key_in_browser" }),
    );
  });

  it("rejects a malformed site key", () => {
    expect(() => init({ site: "pk_nope", baseUrl: BASE })).toThrowError(
      expect.objectContaining({ code: "invalid_site_key_format" }),
    );
  });

  it("requires https except for localhost", () => {
    expect(() => init({ site: SITE, baseUrl: "http://relay.example.com" })).toThrowError();
    expect(init({ site: SITE, baseUrl: "http://localhost:8787", storage: "memory" }).baseUrl).toBe(
      "http://localhost:8787",
    );
  });

  it("extracts the site id and creates a random visitor id", () => {
    const m = init({ site: SITE, baseUrl: BASE, storage: "memory" });
    expect(m.siteId).toBe("abcd2345efgh");
    expect(m.visitorId).toMatch(/^[A-Za-z0-9_-]{43}$/);
  });
});

describe("base URL with a path prefix (§2)", () => {
  it("appends /v1/... to the prefix as a string and strips one trailing slash", async () => {
    const { fetch, calls } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: "https://app.example.com/fm/", fetch, storage: "memory" });
    expect(m.baseUrl).toBe("https://app.example.com/fm");
    await m.createThread({ text: "hi" });
    expect(calls[0]?.url.pathname).toBe("/fm/v1/threads");
    expect(calls[0]?.url.origin).toBe("https://app.example.com");
  });

  it("uses the prefix for meta and the live socket URL", async () => {
    const { fetch, calls } = mockFetch(() => json(200, { protocol: "1.0", features: { live: true }, limits: {} }));
    const m = init({ site: SITE, baseUrl: "https://app.example.com/fm", fetch, storage: "memory" });
    await m.meta();
    expect(calls[0]?.url.href).toBe("https://app.example.com/fm/v1/meta");
    // a CORS simple request: no custom headers, so no preflight (preflights need ?site=)
    expect(calls[0]?.headers).toEqual({});
  });
});

describe("requests", () => {
  it("sends site key, visitor id, protocol header; never cookies", async () => {
    const { fetch, calls } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await m.createThread({ text: "  hello  ", displayName: "Kim", notifyEmail: "a@b.example" });
    const c = calls[0]!;
    expect(c.method).toBe("POST");
    expect(c.url.searchParams.get("site")).toBe(SITE);
    expect(c.headers["x-fm-visitor"]).toBe(m.visitorId);
    expect(c.headers["fm-protocol"]).toBe("1");
    expect(c.headers["content-type"]).toBe("application/json");
    expect(c.init.credentials).toBe("omit");
    expect(c.body).toMatchObject({ text: "hello", display_name: "Kim", notify_email: "a@b.example" });
    expect((c.body as { client_msg_id: string }).client_msg_id).toMatch(/^[A-Za-z0-9_-]{1,64}$/);
  });

  it("stores the thread token and uses it as Bearer on thread routes", async () => {
    const { fetch, calls } = mockFetch((c) =>
      c.url.pathname === "/v1/threads" ? created() : json(200, { thread: thread() }),
    );
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await m.createThread({ text: "hi" });
    expect(m.threadIds()).toEqual(["t_1"]);
    await m.getThread("t_1");
    expect(calls[1]?.headers.authorization).toBe(`Bearer ${TOKEN}`);
    expect(calls[1]?.url.pathname).toBe("/v1/threads/t_1");
  });

  it("fails fast without a stored token", async () => {
    const { fetch, calls } = mockFetch(() => json(200, {}));
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await expectCode(m.getThread("t_x"), "no_thread_token");
    expect(calls).toHaveLength(0);
  });

  it("checks text limits before any request", async () => {
    const { fetch, calls } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await expectCode(m.createThread({ text: "x".repeat(2001) }), "text_too_long");
    await expectCode(m.createThread({ text: "\u0000 " }), "invalid_text");
    await expectCode(m.createThread({ text: "ok", notifyEmail: "nope" }), "invalid_email");
    await expectCode(m.createThread({ text: "ok", displayName: "n".repeat(81) }), "text_too_long");
    await expectCode(m.createThread({ text: "ok", clientMsgId: "bad id!" }), "bad_request");
    expect(calls).toHaveLength(0);
  });

  it("send keeps a caller client_msg_id and retries network errors with the same id", async () => {
    let n = 0;
    const { fetch, calls } = mockFetch((c) => {
      if (c.url.pathname === "/v1/threads") return created();
      n++;
      if (n === 1) throw new TypeError("Failed to fetch");
      return json(201, { message: message("m_2"), thread: thread() });
    });
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", retryDelayMs: 0 });
    await m.createThread({ text: "hi" });
    const r = await m.send("t_1", "again", { clientMsgId: "c-42" });
    expect(r.message.id).toBe("m_2");
    const sends = calls.filter((c) => c.url.pathname.endsWith("/messages"));
    expect(sends).toHaveLength(2);
    expect(sends.map((c) => (c.body as { client_msg_id: string }).client_msg_id)).toEqual(["c-42", "c-42"]);
  });

  it("does not retry thread creation (not idempotent)", async () => {
    const { fetch, calls } = mockFetch(() => {
      throw new TypeError("offline");
    });
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", retryDelayMs: 0 });
    await expectCode(m.createThread({ text: "hi" }), "network");
    expect(calls).toHaveLength(1);
  });

  it("rejects bodies over 16 KiB client-side", async () => {
    const { fetch } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    // 2000 four-byte code points = 8000 bytes of text, plus a long display name stays under; force via email
    await expectCode(
      m.createThread({ text: "😀".repeat(2000), turnstileToken: "x".repeat(9000) }),
      "payload_too_large",
    );
  });
});

describe("paging (§6.5)", () => {
  it("passes after/limit and maps the page", async () => {
    const { fetch, calls } = mockFetch((c) => {
      if (c.url.pathname === "/v1/threads") return created();
      return json(200, { messages: [message("m_2"), { junk: true }], next_cursor: "m_2", has_more: true });
    });
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await m.createThread({ text: "hi" });
    const page = await m.list("t_1", { after: "m_1", limit: 2 });
    expect(calls[1]?.url.searchParams.get("after")).toBe("m_1");
    expect(calls[1]?.url.searchParams.get("limit")).toBe("2");
    expect(page).toEqual({ messages: [message("m_2")], nextCursor: "m_2", hasMore: true });
    await expect(m.list("t_1", { limit: 0 })).rejects.toThrowError(/limit/);
    await expect(m.list("t_1", { limit: 101 })).rejects.toThrowError(/limit/);
  });

  it("history follows next_cursor until has_more is false", async () => {
    const pages: Record<string, unknown> = {
      "": { messages: [message("m_1"), message("m_2")], next_cursor: "m_2", has_more: true },
      m_2: { messages: [message("m_3")], next_cursor: "m_3", has_more: false },
    };
    const { fetch, calls } = mockFetch((c) => {
      if (c.url.pathname === "/v1/threads") return created();
      return json(200, pages[c.url.searchParams.get("after") ?? ""]);
    });
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await m.createThread({ text: "hi" });
    const all = await m.history("t_1");
    expect(all.map((x) => x.id)).toEqual(["m_1", "m_2", "m_3"]);
    expect(calls.filter((c) => c.url.pathname.endsWith("/messages"))).toHaveLength(2);
  });
});

describe("error mapping (§12)", () => {
  it.each([
    [400, "bad_cursor", "validation"],
    [401, "unauthorized", "auth"],
    [401, "identity_expired", "identity"],
    [403, "origin_not_allowed", "origin"],
    [409, "duplicate_message", "conflict"],
    [429, "thread_limit", "rate_limit"],
    [503, "misconfigured", "server"],
  ])("%i %s → kind %s", async (status, code, kind) => {
    const { fetch } = mockFetch(() => apiError(status, code));
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", retries: 0 });
    const e = await expectCode(m.createThread({ text: "hi" }), code);
    expect(e.status).toBe(status);
    expect(e.kind).toBe(kind);
  });

  it("carries retry_after from body or header", async () => {
    const { fetch } = mockFetch(() => apiError(429, "rate_limited", { retry_after: 12 }, { "Retry-After": "12" }));
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    const e = await expectCode(m.createThread({ text: "hi" }), "rate_limited");
    expect(e.retryAfter).toBe(12);
    expect(e.retryable).toBe(true);
  });

  it("maps unknown codes to 'unknown' and keeps the raw code", async () => {
    const { fetch } = mockFetch(() => apiError(400, "brand_new_code"));
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    const e = await expectCode(m.createThread({ text: "hi" }), "unknown");
    expect(e.rawCode).toBe("brand_new_code");
  });

  it("falls back to the HTTP status when the body is not protocol JSON", async () => {
    const { fetch } = mockFetch(() => new Response("<html>", { status: 404 }));
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await expectCode(m.config(), "not_found");
  });

  it("knows every §12 code", () => {
    expect(PROTOCOL_ERROR_CODES).toHaveLength(36);
  });

  it("forgets a thread token after 404 (expired or deleted)", async () => {
    const { fetch } = mockFetch((c) => (c.url.pathname === "/v1/threads" ? created() : apiError(404, "not_found")));
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await m.createThread({ text: "hi" });
    await expectCode(m.getThread("t_1"), "not_found");
    expect(m.threadIds()).toEqual([]);
  });
});

describe("storage modes", () => {
  it("local: persists visitor id and tokens across instances", async () => {
    const ls = memStorage();
    const { fetch } = mockFetch(() => created());
    const a = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls });
    await a.createThread({ text: "hi" });
    const b = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls });
    expect(b.storageMode).toBe("local");
    expect(b.visitorId).toBe(a.visitorId);
    expect(b.threadIds()).toEqual(["t_1"]);
    const raw = ls.getItem("floaterm-messenger:v1:abcd2345efgh") ?? "";
    expect(Object.keys(JSON.parse(raw) as object).sort()).toEqual(["threads", "visitorId"]);
  });

  it("memory: writes nothing to localStorage", async () => {
    const ls = memStorage();
    const { fetch } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", localStorage: ls });
    await m.createThread({ text: "hi" });
    expect(ls.length).toBe(0);
    expect(m.threadIds()).toEqual(["t_1"]);
  });

  it("local: survives a throwing localStorage by keeping memory", async () => {
    const broken = memStorage();
    broken.setItem = () => {
      throw new Error("QuotaExceeded");
    };
    const { fetch } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: BASE, fetch, localStorage: broken });
    await m.createThread({ text: "hi" });
    expect(m.threadIds()).toEqual(["t_1"]);
  });

  it("ignores corrupted stored state", () => {
    const ls = memStorage();
    ls.setItem("floaterm-messenger:v1:abcd2345efgh", "{not json");
    const m = init({ site: SITE, baseUrl: BASE, localStorage: ls, fetch: mockFetch(() => json(200, {})).fetch });
    expect(m.visitorId).toMatch(/^[A-Za-z0-9_-]{43}$/);
  });

  it("reset clears storage and makes a new visitor id", async () => {
    const ls = memStorage();
    const { fetch } = mockFetch(() => created());
    const m = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls });
    const before = m.visitorId;
    await m.createThread({ text: "hi" });
    m.reset();
    expect(m.visitorId).not.toBe(before);
    expect(m.threadIds()).toEqual([]);
  });
});

describe("identity, notify, delete", () => {
  it("a fixed identity token is used once only (§8 single use)", async () => {
    const { fetch, calls } = mockFetch((c) =>
      c.url.pathname === "/v1/threads" ? created(`t_${calls.length}`) : json(200, {}),
    );
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", identityToken: "jws.a.b" });
    await m.createThread({ text: "one" });
    await m.createThread({ text: "two" });
    expect((calls[0]?.body as { identity?: string }).identity).toBe("jws.a.b");
    expect((calls[1]?.body as { identity?: string }).identity).toBeUndefined();
  });

  it("an identity provider is called per exchange; identify posts the token", async () => {
    let n = 0;
    const { fetch, calls } = mockFetch((c) =>
      c.url.pathname === "/v1/threads" ? created() : json(200, { thread: thread("t_1", { verified: true }) }),
    );
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", identityToken: () => `tok-${++n}` });
    await m.createThread({ text: "hi", identity: false });
    expect((calls[0]?.body as { identity?: string }).identity).toBeUndefined();
    const t = await m.identify("t_1");
    expect(t.verified).toBe(true);
    expect(calls[1]?.url.pathname).toBe("/v1/threads/t_1/identify");
    expect(calls[1]?.body).toEqual({ identity: "tok-1" });
  });

  it("resume stores new tokens newest first, without a thread token header", async () => {
    const { fetch, calls } = mockFetch(() =>
      json(200, {
        threads: [
          { thread: thread("t_new"), thread_token: TOKEN },
          { thread: thread("t_old"), thread_token: "fmt_" + "B".repeat(43) },
        ],
      }),
    );
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await expectCode(m.resume(), "no_identity");
    const threads = await m.resume("jws.x.y");
    expect(threads.map((t) => t.id)).toEqual(["t_new", "t_old"]);
    expect(m.threadIds()).toEqual(["t_new", "t_old"]);
    expect(calls[0]?.headers.authorization).toBeUndefined();
  });

  it("notify on/off and delete", async () => {
    const { fetch, calls } = mockFetch((c) => {
      if (c.url.pathname === "/v1/threads") return created();
      if (c.method === "DELETE" && c.url.pathname === "/v1/threads/t_1") return json(204, null);
      return json(200, { thread: thread("t_1", { notify_email_set: c.method === "PUT" }) });
    });
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory" });
    await m.createThread({ text: "hi" });
    expect((await m.setNotifyEmail("t_1", "a@b.example")).notify_email_set).toBe(true);
    expect(calls[1]?.body).toEqual({ email: "a@b.example" });
    expect((await m.clearNotifyEmail("t_1")).notify_email_set).toBe(false);
    expect(calls[2]?.method).toBe("DELETE");
    await m.deleteThread("t_1");
    expect(calls[3]?.method).toBe("DELETE");
    expect(m.threadIds()).toEqual([]);
  });
});
