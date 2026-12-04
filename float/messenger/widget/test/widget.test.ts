import { afterEach, describe, expect, it, vi } from "vitest";
import { pickLang, STRINGS } from "../src/i18n.js";
import { mountWidget, readOptions } from "../src/loader.js";
import type { WidgetOptions } from "../src/loader.js";
import { bubble, linkify, safeHref } from "../src/panel/render.js";
import { expectedParentOrigin } from "../src/panel/entry.js";
import { errorText } from "../src/panel/app.js";
import { isTrustedEvent, parseHostMessage, parsePanelMessage, wrap } from "../src/protocol.js";
import { contrastRatio, parseColor, textOn } from "../src/theme.js";
import { MessengerError } from "../../sdk/src/errors.js";

const labels = STRINGS.en;

describe("postMessage origin checks", () => {
  const src = {} as Window;
  const other = {} as Window;
  const ok = { origin: "https://relay.example.com", source: src, data: wrap({ type: "ready" }) };

  it("accepts the expected origin and window with a valid envelope", () => {
    expect(isTrustedEvent(ok, "https://relay.example.com", src)).toBe(true);
  });

  it("rejects another origin, another window, or a missing source", () => {
    expect(isTrustedEvent({ ...ok, origin: "https://evil.example.com" }, "https://relay.example.com", src)).toBe(false);
    expect(isTrustedEvent({ ...ok, origin: "https://relay.example.com.evil.example" }, "https://relay.example.com", src)).toBe(false);
    expect(isTrustedEvent({ ...ok, source: other }, "https://relay.example.com", src)).toBe(false);
    expect(isTrustedEvent(ok, "https://relay.example.com", null)).toBe(false);
  });

  it("never trusts '*' or 'null' origins", () => {
    expect(isTrustedEvent({ ...ok, origin: "null" }, "null", src)).toBe(false);
    expect(isTrustedEvent(ok, "*", src)).toBe(false);
  });

  it("rejects foreign envelopes", () => {
    expect(isTrustedEvent({ ...ok, data: { type: "ready" } }, "https://relay.example.com", src)).toBe(false);
    expect(isTrustedEvent({ ...ok, data: { ns: "floaterm-messenger", v: 2, msg: {} } }, "https://relay.example.com", src)).toBe(false);
  });

  it("parses only known message shapes", () => {
    expect(parsePanelMessage(wrap({ type: "unread", count: 2.7 }))).toEqual({ type: "unread", count: 2 });
    expect(parsePanelMessage(wrap({ type: "unread", count: -1 }))).toBeNull();
    expect(parsePanelMessage(wrap({ type: "eval", code: "x" }))).toBeNull();
    expect(parseHostMessage(wrap({ type: "init", config: { site: 1 } }))).toBeNull();
    const init = parseHostMessage(wrap({ type: "init", config: { site: "s", relay: "r", lang: "xx", theme: "neon" } }));
    expect(init).toMatchObject({ type: "init", config: { lang: "en", theme: "auto", hasIdentity: false } });
  });

  it("panel derives the parent origin from the hash, cross-checked with ancestorOrigins", () => {
    const list = (items: string[]) =>
      ({ length: items.length, item: (i: number) => items[i] ?? null, contains: (s: string) => items.includes(s), 0: items[0] }) as unknown as DOMStringList;
    expect(expectedParentOrigin({ hash: "#parent=https%3A%2F%2Fshop.example.com" })).toBe("https://shop.example.com");
    expect(expectedParentOrigin({ hash: "#parent=https%3A%2F%2Fshop.example.com", ancestorOrigins: list(["https://shop.example.com"]) })).toBe(
      "https://shop.example.com",
    );
    expect(expectedParentOrigin({ hash: "#parent=https%3A%2F%2Fshop.example.com", ancestorOrigins: list(["https://evil.example.com"]) })).toBeNull();
    expect(expectedParentOrigin({ hash: "#parent=javascript%3Aalert(1)" })).toBeNull();
    expect(expectedParentOrigin({ hash: "" })).toBeNull();
  });
});

describe("escaping and links", () => {
  it("renders markup as text, never as elements", () => {
    const li = bubble(document, { key: "m_1", author: "owner", text: '<img src=x onerror="alert(1)"><b>hi</b>', createdAt: null, delivery: null }, labels, "en");
    expect(li.querySelector("img")).toBeNull();
    expect(li.querySelector("b")).toBeNull();
    expect(li.querySelector(".fm-text")?.textContent).toBe('<img src=x onerror="alert(1)"><b>hi</b>');
  });

  it("linkifies only http(s) and trims trailing punctuation", () => {
    const frag = linkify(document, "see https://example.com/a?b=1. and javascript:alert(1) or http://x.example.com)");
    const div = document.createElement("div");
    div.append(frag);
    const links = [...div.querySelectorAll("a")];
    expect(links.map((a) => a.getAttribute("href"))).toEqual(["https://example.com/a?b=1", "http://x.example.com/"]);
    expect(links[0]?.rel).toBe("noopener noreferrer nofollow ugc");
    expect(links[0]?.target).toBe("_blank");
    expect(div.textContent).toBe("see https://example.com/a?b=1. and javascript:alert(1) or http://x.example.com)");
  });

  it("safeHref refuses non-http schemes", () => {
    expect(safeHref("javascript:alert(1)")).toBeNull();
    expect(safeHref("data:text/html,x")).toBeNull();
    expect(safeHref("https://example.com")).toBe("https://example.com/");
  });

  it("unknown authors render as neutral system text", () => {
    const li = bubble(document, { key: "k", author: "robot", text: "x", createdAt: null, delivery: null }, labels, "en");
    expect(li.className).toContain("fm-system");
  });

  it("failed visitor messages get a retry button", () => {
    const onRetry = vi.fn();
    const li = bubble(document, { key: "k", author: "visitor", text: "x", createdAt: null, delivery: "failed" }, labels, "en", onRetry);
    li.querySelector("button")?.click();
    expect(onRetry).toHaveBeenCalledOnce();
  });
});

describe("i18n", () => {
  it("data-lang overrides the browser", () => {
    expect(pickLang("ko", ["en-US"])).toBe("ko");
    expect(pickLang("EN", ["ko-KR"])).toBe("en");
  });

  it("auto picks from navigator languages, defaulting to English", () => {
    expect(pickLang(undefined, ["ko-KR", "en"])).toBe("ko");
    expect(pickLang("auto", ["fr-FR", "en-GB"])).toBe("en");
    expect(pickLang(null, ["fr-FR"])).toBe("en");
  });

  it("ko and en tables have the same keys", () => {
    const keys = (o: object): string[] =>
      Object.entries(o).flatMap(([k, v]) => (typeof v === "object" && v !== null ? keys(v).map((x) => `${k}.${x}`) : [k])).sort();
    expect(keys(STRINGS.ko)).toEqual(keys(STRINGS.en));
  });

  it("email copy says only a notice is sent (D3)", () => {
    expect(STRINGS.ko.emailHelp).toContain("알림만");
    expect(STRINGS.en.emailHelp).toMatch(/only send a notice/);
  });

  it("maps SDK errors to visitor copy", () => {
    expect(errorText(STRINGS.en, new MessengerError("rate_limited", "x", 429, 12))).toContain("12");
    expect(errorText(STRINGS.ko, new MessengerError("network", "x"))).toBe(STRINGS.ko.errors.network);
    expect(errorText(STRINGS.en, new Error("boom"))).toBe(STRINGS.en.errors.generic);
  });
});

describe("theme", () => {
  it("parses #rgb and #rrggbb only", () => {
    expect(parseColor("#0B6")).toBe("#00bb66");
    expect(parseColor("#0b6e4f")).toBe("#0b6e4f");
    expect(parseColor("red; background:url(x)")).toBeNull();
    expect(parseColor("")).toBeNull();
  });

  it("picks a text color with AA contrast", () => {
    for (const c of ["#0b6e4f", "#ffcc00", "#000000", "#ffffff", "#3366ff"]) {
      expect(contrastRatio(c, textOn(c))).toBeGreaterThanOrEqual(4.5);
    }
  });
});

describe("loader", () => {
  afterEach(() => {
    document.body.replaceChildren();
  });

  function script(attrs: Record<string, string>): HTMLScriptElement {
    const s = document.createElement("script");
    s.src = "https://relay.example.com/widget/widget.js";
    for (const [k, v] of Object.entries(attrs)) s.setAttribute(k, v);
    return s;
  }

  it("reads data attributes", () => {
    const r = readOptions(
      script({ "data-site": "fms_pk_abcd2345efgh_x1", "data-relay": "https://relay.example.com/", "data-lang": "ko", "data-position": "left", "data-color": "#f00", "data-theme": "dark" }),
      ["en"],
    );
    expect(r).toMatchObject({
      options: {
        site: "fms_pk_abcd2345efgh_x1",
        relay: "https://relay.example.com",
        assetBase: "https://relay.example.com/widget/",
        lang: "ko",
        position: "left",
        color: "#ff0000",
        theme: "dark",
        launcher: true,
      },
    });
  });

  it("requires data-relay", () => {
    expect(readOptions(script({ "data-site": "fms_pk_abcd2345efgh_x1" }), [])).toMatchObject({ error: expect.stringContaining("data-relay") });
  });

  it("refuses a secret key in data-site", () => {
    expect(readOptions(script({ "data-site": "fms_sk_abcd2345efgh_x1" }), [])).toMatchObject({ error: expect.stringContaining("SECRET") });
  });

  function mount(over: Partial<WidgetOptions> = {}) {
    const opts: WidgetOptions = {
      site: "fms_pk_abcd2345efgh_x1",
      relay: "https://relay.example.com",
      assetBase: "https://relay.example.com/widget/",
      lang: "en",
      position: "right",
      theme: "auto",
      color: null,
      greeting: null,
      launcher: true,
      identityUrl: null,
      preload: false,
      ...over,
    };
    return mountWidget(window, opts);
  }

  it("mounts a shadow host and toggles open/closed", () => {
    const api = mount();
    const host = document.querySelector("[data-floaterm-messenger]");
    expect(host).not.toBeNull();
    expect(host?.shadowRoot?.querySelector("button.fm-launcher")).not.toBeNull();
    expect(document.querySelector("iframe")).toBeNull(); // lives inside the shadow root
    api.open();
    expect(api.isOpen()).toBe(true);
    api.close();
    expect(api.isOpen()).toBe(false);
    api.destroy();
    expect(document.querySelector("[data-floaterm-messenger]")).toBeNull();
  });

  it("ignores messages from the wrong origin; a close request from the right frame closes", () => {
    const shadowSpy = vi.spyOn(Element.prototype, "attachShadow");
    const api = mount();
    const root = shadowSpy.mock.results[0]?.value as ShadowRoot;
    shadowSpy.mockRestore();
    api.open();
    const iframe = root.querySelector("iframe");
    expect(iframe?.getAttribute("src")).toBe(
      `https://relay.example.com/widget/panel.html#parent=${encodeURIComponent(window.location.origin)}`,
    );
    expect(iframe?.getAttribute("sandbox")).toContain("allow-scripts");
    // jsdom gives iframes inside shadow roots no window; stand one in
    const posted: unknown[] = [];
    const frameWin = { postMessage: (m: unknown, o: string) => posted.push([m, o]) } as unknown as Window;
    Object.defineProperty(iframe, "contentWindow", { value: frameWin });
    window.dispatchEvent(new MessageEvent("message", { origin: "https://evil.example.com", source: frameWin, data: wrap({ type: "ready" }) }));
    expect(posted).toHaveLength(0);
    window.dispatchEvent(new MessageEvent("message", { origin: "https://relay.example.com", source: frameWin, data: wrap({ type: "ready" }) }));
    // init then the queued "open", both addressed to the panel origin only
    expect(posted.map((p) => (p as [{ msg: { type: string } }, string])[0].msg.type)).toEqual(["init", "open"]);
    expect(posted.every((p) => (p as [unknown, string])[1] === "https://relay.example.com")).toBe(true);
    window.dispatchEvent(new MessageEvent("message", { origin: "https://evil.example.com", source: frameWin, data: wrap({ type: "request-close" }) }));
    expect(api.isOpen()).toBe(true);
    window.dispatchEvent(new MessageEvent("message", { origin: "https://relay.example.com", source: window, data: wrap({ type: "request-close" }) }));
    expect(api.isOpen()).toBe(true);
    window.dispatchEvent(new MessageEvent("message", { origin: "https://relay.example.com", source: frameWin, data: wrap({ type: "request-close" }) }));
    expect(api.isOpen()).toBe(false);
    api.destroy();
  });

  it("Esc closes and focus returns to the launcher; aria-expanded follows", () => {
    const shadowSpy = vi.spyOn(Element.prototype, "attachShadow");
    const api = mount();
    const root = shadowSpy.mock.results[0]?.value as ShadowRoot;
    shadowSpy.mockRestore();
    const launcher = root.querySelector("button.fm-launcher") as HTMLButtonElement;
    expect(launcher.getAttribute("aria-label")).toBe("Open chat");
    launcher.click();
    expect(launcher.getAttribute("aria-expanded")).toBe("true");
    document.dispatchEvent(new KeyboardEvent("keydown", { key: "Escape" }));
    expect(api.isOpen()).toBe(false);
    expect(launcher.getAttribute("aria-expanded")).toBe("false");
    expect(root.activeElement).toBe(launcher);
    api.destroy();
  });
});
