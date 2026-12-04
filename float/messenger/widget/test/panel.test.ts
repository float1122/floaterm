import { afterEach, describe, expect, it } from "vitest";
import { init } from "../../sdk/src/client.js";
import type { MessengerOptions } from "../../sdk/src/client.js";
import { PanelApp } from "../src/panel/app.js";
import type { PanelConfig } from "../src/protocol.js";

const SITE = "fms_pk_abcd2345efgh_x1";
const TOKEN = "fmt_" + "A".repeat(43);

function jsonRes(status: number, body: unknown): Response {
  return new Response(status === 204 ? null : JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });
}

function fakeRelay(notifyOn = true) {
  const calls: Array<{ method: string; path: string; body: Record<string, unknown> | null }> = [];
  const thread = { id: "t_1", status: "open", verified: false, display_name: null, notify_email_set: false, notify_email_confirmed: false, created_at: "2026-12-04T09:00:00.000Z", last_activity_at: "2026-12-04T09:00:00.000Z", expires_at: "2027-03-04T09:00:00.000Z" };
  const f = async (input: RequestInfo | URL, initArg: RequestInit = {}): Promise<Response> => {
    const url = new URL(String(input));
    const method = initArg.method ?? "GET";
    const body = typeof initArg.body === "string" ? (JSON.parse(initArg.body) as Record<string, unknown>) : null;
    calls.push({ method, path: url.pathname, body });
    if (url.pathname === "/v1/meta") return jsonRes(200, { protocol: "1.0", features: { live: false }, limits: {} });
    if (url.pathname === "/v1/site/config") {
      return jsonRes(200, { site_id: "abcd2345efgh", name: "Shop <b>", greeting: null, reply_time_text: null, policy_url: "https://shop.example.com/p", theme: {}, turnstile_site_key: null, notify_email: notifyOn, limits: { text_max: 2000 } });
    }
    if (url.pathname === "/v1/threads" && method === "POST") {
      return jsonRes(201, { thread, thread_token: TOKEN, message: { id: "m_1", thread_id: "t_1", author: "visitor", text: body?.text, created_at: "2026-12-04T09:00:00.000Z", client_msg_id: body?.client_msg_id ?? null } });
    }
    if (url.pathname === "/v1/threads/t_1/messages") return jsonRes(200, { messages: [], next_cursor: url.searchParams.get("after"), has_more: false });
    if (url.pathname === "/v1/threads/t_1") return jsonRes(200, { thread });
    return jsonRes(404, { error: { code: "not_found", message: "x" } });
  };
  const make = (o: MessengerOptions) => init({ ...o, fetch: f as typeof fetch, WebSocket: null, storage: "memory" });
  return { calls, make };
}

const cfg = (over: Partial<PanelConfig> = {}): PanelConfig => ({
  site: SITE,
  relay: "https://relay.example.com",
  lang: "ko",
  theme: "auto",
  color: null,
  greeting: null,
  hasIdentity: false,
  ...over,
});

const host = { requestClose: () => {}, unread: () => {}, identity: async () => null };

async function settle(): Promise<void> {
  for (let i = 0; i < 20; i++) await new Promise((r) => setTimeout(r, 0));
}

let app: PanelApp | null = null;
afterEach(() => {
  app?.destroy();
  app = null;
  document.body.replaceChildren();
});

describe("panel", () => {
  it("renders a dialog with ko strings and the site name as text", async () => {
    const r = fakeRelay();
    app = new PanelApp(document, cfg(), host, r.make);
    await app.start();
    const dialog = document.querySelector("[role=dialog]");
    expect(dialog?.getAttribute("aria-modal")).toBe("true");
    expect(document.querySelector("#fm-title")?.textContent).toBe("Shop <b>");
    expect(document.querySelector("#fm-title b")).toBeNull();
    expect(document.querySelector(".fm-send")?.textContent).toBe("보내기");
    expect(document.querySelector("[role=log]")?.getAttribute("aria-live")).toBe("polite");
  });

  it("shows the optional notify field with notice-only wording when the site has it on", async () => {
    const r = fakeRelay(true);
    app = new PanelApp(document, cfg(), host, r.make);
    await app.start();
    expect(document.querySelector("#fm-email")).not.toBeNull();
    expect(document.querySelector("#fm-email")?.getAttribute("aria-describedby")).toBe("fm-email-help");
    expect(document.querySelector("#fm-email-help")?.textContent).toContain("알림만");
  });

  it("first message creates a thread, renders text as text and shows 답장 대기 중", async () => {
    const r = fakeRelay();
    app = new PanelApp(document, cfg(), host, r.make);
    await app.start();
    const input = document.querySelector<HTMLTextAreaElement>("#fm-input")!;
    input.value = "<script>x</script> 배송 언제 와요?";
    input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", bubbles: true }));
    await settle();
    const create = r.calls.find((c) => c.path === "/v1/threads");
    expect(create?.body).toMatchObject({ text: "<script>x</script> 배송 언제 와요?" });
    expect(create?.body?.notify_email).toBeUndefined();
    const row = document.querySelector(".fm-visitor .fm-text");
    expect(row?.textContent).toBe("<script>x</script> 배송 언제 와요?");
    expect(document.querySelector(".fm-list script")).toBeNull();
    expect(document.querySelector(".fm-status")?.textContent).toBe("답장 대기 중");
  });

  it("does not send while composing Korean (IME); no notify field when the site has it off", async () => {
    const r = fakeRelay(false);
    app = new PanelApp(document, cfg({ lang: "en" }), host, r.make);
    await app.start();
    expect(document.querySelector("#fm-email")).toBeNull();
    const input = document.querySelector<HTMLTextAreaElement>("#fm-input")!;
    input.value = "안녕";
    input.dispatchEvent(new KeyboardEvent("keydown", { key: "Enter", isComposing: true, bubbles: true }));
    await settle();
    expect(r.calls.some((c) => c.path === "/v1/threads")).toBe(false);
  });

  it("Esc asks the host to close", async () => {
    const r = fakeRelay();
    let closed = 0;
    app = new PanelApp(document, cfg(), { ...host, requestClose: () => closed++ }, r.make);
    await app.start();
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
    expect(closed).toBe(1);
  });

  it("refuses to start with a secret key and says so", async () => {
    const r = fakeRelay();
    app = new PanelApp(document, cfg({ site: "fms_sk_abcd2345efgh_x1" }), host, r.make);
    await app.start();
    expect(document.querySelector(".fm-alert")?.textContent).not.toBe("");
    expect(document.querySelector<HTMLTextAreaElement>("#fm-input")?.disabled).toBe(true);
    expect(r.calls).toHaveLength(0);
  });
});
