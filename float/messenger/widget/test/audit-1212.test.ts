// @vitest-environment jsdom
// Regression tests for cloud audit 1212 (panel thread recovery).
import { afterEach, describe, expect, it } from "vitest";
import { init } from "../../sdk/src/client.js";
import type { MessengerOptions } from "../../sdk/src/client.js";
import { PanelApp } from "../src/panel/app.js";

const SITE = "fms_pk_abcd2345efgh_x1";
const BASE = "https://relay.example.com";
const tok = (c: string) => "fmt_" + c.repeat(43);
const thread = (id: string) => ({ id, status: "open", verified: false, display_name: null, notify_email_set: false, notify_email_confirmed: false, created_at: "x", last_activity_at: "x", expires_at: "x" });
const res = (s: number, b: unknown) => new Response(s === 204 ? null : JSON.stringify(b), { status: s, headers: { "Content-Type": "application/json" } });
function memStorage(): Storage {
  const m = new Map<string, string>();
  return { get length() { return m.size; }, clear: () => m.clear(), getItem: (k) => m.get(k) ?? null, key: (i) => [...m.keys()][i] ?? null, removeItem: (k) => void m.delete(k), setItem: (k, v) => void m.set(k, String(v)) };
}
const settle = async () => { for (let i = 0; i < 30; i++) await new Promise((r) => setTimeout(r, 0)); };
const cfg = { site: SITE, relay: BASE, lang: "en" as const, theme: "auto" as const, color: null, greeting: null, hasIdentity: false };
const host = { requestClose() {}, unread() {}, identity: async () => null };
const config = () => res(200, { site_id: "abcd2345efgh", name: "S", theme: {}, notify_email: false, limits: { text_max: 2000 } });

function send(text: string) {
  const input = document.querySelector<HTMLTextAreaElement>("#fm-input")!;
  input.value = text;
  input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
}

let app: PanelApp | null = null;
afterEach(() => {
  app?.destroy();
  app = null;
  document.body.replaceChildren();
});

describe("panel thread recovery", () => {
  it("a transient load failure does not fork a new thread on the next send", async () => {
    const calls: string[] = [];
    let offline = true;
    const f = (async (input: string, init: RequestInit = {}) => {
      const u = new URL(String(input));
      const meth = init.method ?? "GET";
      calls.push(`${meth} ${u.pathname}`);
      if (u.pathname === "/v1/site/config") return config();
      if (u.pathname === "/v1/meta") return res(200, { features: { live: false } });
      if (u.pathname === "/v1/threads/t_old/messages" && meth === "POST") return res(200, { message: { id: "m_2", thread_id: "t_old", author: "visitor", text: "x", created_at: "x", client_msg_id: null } });
      if (u.pathname.startsWith("/v1/threads/t_old")) {
        if (offline) throw new TypeError("Failed to fetch");
        return u.pathname.endsWith("/messages") ? res(200, { messages: [], next_cursor: null, has_more: false }) : res(200, { thread: thread("t_old") });
      }
      if (u.pathname === "/v1/threads" && meth === "POST") return res(201, { thread: thread("t_new"), thread_token: tok("N"), message: { id: "m_9", author: "visitor", text: "x", client_msg_id: null } });
      return res(404, { error: { code: "not_found", message: "x" } });
    }) as typeof fetch;
    const ls = memStorage();
    ls.setItem("floaterm-messenger:v1:abcd2345efgh", JSON.stringify({ visitorId: "V".repeat(43), threads: [{ id: "t_old", token: tok("O") }] }));
    const make = (o: MessengerOptions) => init({ ...o, fetch: f, WebSocket: null, localStorage: ls, retries: 0 });
    app = new PanelApp(document, cfg, host, make);
    await app.start();
    offline = false;
    send("follow-up on my order");
    await settle();
    expect(calls).not.toContain("POST /v1/threads");
    expect(calls).toContain("POST /v1/threads/t_old/messages");
  });

  it("after a 401 on send, the next send starts a new thread instead of failing locally forever", async () => {
    const calls: string[] = [];
    let n = 0;
    const f = (async (input: string, init: RequestInit = {}) => {
      const u = new URL(String(input));
      const meth = init.method ?? "GET";
      calls.push(`${meth} ${u.pathname}`);
      if (u.pathname === "/v1/site/config") return config();
      if (u.pathname === "/v1/threads" && meth === "POST") {
        n++;
        return res(201, { thread: thread(`t_${n}`), thread_token: tok(String(n)), message: { id: `m_${n}`, author: "visitor", text: "a", client_msg_id: null } });
      }
      if (u.pathname === "/v1/threads/t_1/messages" && meth === "POST") return res(401, { error: { code: "unauthorized", message: "x" } });
      if (u.pathname.startsWith("/v1/threads/t_")) return u.pathname.endsWith("/messages") ? res(200, { messages: [], next_cursor: null, has_more: false }) : res(200, { thread: thread("t_1") });
      return res(404, { error: { code: "not_found", message: "x" } });
    }) as typeof fetch;
    const make = (o: MessengerOptions) => init({ ...o, fetch: f, WebSocket: null, storage: "memory", retries: 0 });
    app = new PanelApp(document, cfg, host, make);
    await app.start();
    for (const t of ["first", "second"]) {
      send(t);
      await settle();
    }
    expect(calls.filter((c) => c === "POST /v1/threads")).toHaveLength(2);
    expect(document.querySelector(".fm-alert")?.textContent ?? "").toBe("");
  });
});
