// Relay pin (build-time FM_ALLOWED_RELAYS): the panel refuses an init whose relay this build wasn't made for.
import { afterEach, describe, expect, it, vi } from "vitest";
import { bootPanel } from "../src/panel/entry.js";
import { wrap } from "../src/protocol.js";
import { builtPin, isAllowedRelay, type RelayPin } from "../src/relay-pin.js";

const PIN: RelayPin = { origins: ["https://relay.example.com"], allowLocalhost: false };
const DEMO: RelayPin = { origins: [], allowLocalhost: true };

describe("isAllowedRelay", () => {
  it("accepts a pinned https origin, with or without a path prefix", () => {
    expect(isAllowedRelay("https://relay.example.com", PIN)).toBe(true);
    expect(isAllowedRelay("https://relay.example.com/fm", PIN)).toBe(true);
  });

  it("refuses foreign, look-alike, downgraded and malformed relays", () => {
    // URL with userinfo built at runtime so the literal doesn't read as an address.
    const withUserinfo = ["https://user", "relay.example.com"].join("@");
    for (const relay of [
      "https://evil.example.com",
      "https://relay.example.com.evil.example",
      "https://relay.example.com:8443",
      "http://relay.example.com",
      withUserinfo,
      "relay.example.com",
      "",
    ]) {
      expect(isAllowedRelay(relay, PIN), relay).toBe(false);
    }
  });

  it("allows localhost only when the build is a demo build", () => {
    expect(isAllowedRelay("http://localhost:8787", PIN)).toBe(false);
    expect(isAllowedRelay("http://127.0.0.1:8787", PIN)).toBe(false);
    expect(isAllowedRelay("http://localhost:8787", DEMO)).toBe(true);
    expect(isAllowedRelay("http://127.0.0.1:18787/fm", DEMO)).toBe(true);
    expect(isAllowedRelay("https://relay.example.com", DEMO)).toBe(false);
  });

  it("an unbuilt module has an empty pin that allows nothing", () => {
    const pin = builtPin();
    expect(pin).toEqual({ origins: [], allowLocalhost: false });
    expect(isAllowedRelay("https://relay.example.com", pin)).toBe(false);
  });
});

describe("panel init with a pinned relay", () => {
  const PARENT = "https://shop.example.com";

  function bootFake(pin: RelayPin) {
    const parent = { postMessage: vi.fn() };
    let listener: ((ev: MessageEvent) => void) | null = null;
    const win = {
      location: { hash: `#parent=${encodeURIComponent(PARENT)}` },
      parent,
      document,
      setTimeout: window.setTimeout.bind(window),
      addEventListener: (type: string, fn: (ev: MessageEvent) => void) => {
        if (type === "message") listener = fn;
      },
    } as unknown as Window;
    bootPanel(win, pin);
    const init = (relay: string) =>
      listener?.({
        origin: PARENT,
        source: parent,
        data: wrap({ type: "init", config: { site: "fms_pk_abcd2345efgh_x1", relay, lang: "en" } }),
      } as unknown as MessageEvent);
    return { init };
  }

  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
    document.body.replaceChildren();
    localStorage.clear();
  });

  it("refuses a foreign relay: no panel, no request", async () => {
    const fetchSpy = vi.fn(async () => new Response("{}", { status: 404 }));
    vi.stubGlobal("fetch", fetchSpy);
    const warn = vi.spyOn(console, "warn").mockImplementation(() => {});
    bootFake(PIN).init("https://evil.example.com");
    await new Promise((r) => setTimeout(r, 0));
    expect(document.querySelector("[role=dialog]")).toBeNull();
    expect(fetchSpy).not.toHaveBeenCalled();
    expect(warn).toHaveBeenCalledWith(expect.stringContaining("not allowed"));
  });

  it("accepts the pinned relay and calls only it", async () => {
    const fetchSpy = vi.fn(async () => new Response(JSON.stringify({ error: { code: "not_found", message: "x" } }), { status: 404 }));
    vi.stubGlobal("fetch", fetchSpy);
    bootFake(PIN).init("https://relay.example.com");
    for (let i = 0; i < 10; i++) await new Promise((r) => setTimeout(r, 0));
    expect(document.querySelector("[role=dialog]")).not.toBeNull();
    expect(fetchSpy).toHaveBeenCalled();
    for (const call of fetchSpy.mock.calls as unknown[][]) expect(new URL(String(call[0])).origin).toBe("https://relay.example.com");
  });
});
