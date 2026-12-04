// One-line embed: <script src="https://relay.example.com/widget/widget.js" data-site="fms_pk_…" async></script>
// Adds a launcher button (Shadow DOM, open so a11y tools can audit it) and an iframe panel served next to this script.
// No cookies, no third-party requests, no eval; styles go through CSSOM / constructed sheets.

import { pickLang, strings } from "./i18n.js";
import { isTrustedEvent, originOf, parsePanelMessage, wrap } from "./protocol.js";
import type { HostToPanel, Lang, PanelConfig, Position, ThemeMode } from "./protocol.js";
import { DEFAULT_ACCENT, parseColor, textOn } from "./theme.js";

export interface WidgetOptions {
  site: string;
  /** Relay base URL (data-relay, required). */
  relay: string;
  /** Folder (URL ending in /) holding panel.html. Default: the script's folder. */
  assetBase: string;
  lang: Lang;
  position: Position;
  theme: ThemeMode;
  color: string | null;
  greeting: string | null;
  launcher: boolean;
  identityUrl: string | null;
  preload: boolean;
}

export type IdentityProviderFn = () => string | null | undefined | Promise<string | null | undefined>;

export interface WidgetApi {
  open(): void;
  close(): void;
  toggle(): void;
  isOpen(): boolean;
  /** For logged-in visitors: return a fresh identity token minted by your server (§8). */
  setIdentityProvider(fn: IdentityProviderFn | null): void;
  destroy(): void;
}

const CSS = `
:host { all: initial; }
.fm-launcher {
  position: fixed; bottom: 20px; z-index: 2147483000;
  width: 56px; height: 56px; border-radius: 50%; border: 0; cursor: pointer;
  background: var(--fm-accent); color: var(--fm-on-accent);
  box-shadow: 0 4px 16px rgba(0,0,0,.25); display: flex; align-items: center; justify-content: center;
  font: 600 14px/1 system-ui, -apple-system, "Segoe UI", sans-serif; padding: 0;
  transition: transform .15s ease;
}
.fm-launcher:hover { transform: scale(1.05); }
.fm-launcher:focus-visible { outline: 3px solid var(--fm-accent); outline-offset: 3px; }
.fm-launcher svg { width: 26px; height: 26px; fill: currentColor; }
.fm-right { right: 20px; } .fm-left { left: 20px; }
.fm-dot {
  position: absolute; top: -2px; right: -2px; min-width: 18px; height: 18px; padding: 0 5px; box-sizing: border-box;
  border-radius: 9px; background: #d93025; color: #fff; font: 700 11px/18px system-ui, sans-serif; text-align: center;
}
.fm-frame-wrap {
  position: fixed; bottom: 88px; z-index: 2147483001; width: 380px; height: 560px;
  max-height: calc(100vh - 108px); max-width: calc(100vw - 40px);
  border-radius: 16px; overflow: hidden; box-shadow: 0 12px 40px rgba(0,0,0,.3); background: transparent;
}
.fm-frame-wrap[hidden] { display: none; }
.fm-frame-wrap iframe { border: 0; width: 100%; height: 100%; display: block; color-scheme: normal; }
.fm-sr { position: absolute; width: 1px; height: 1px; overflow: hidden; clip: rect(0 0 0 0); white-space: nowrap; }
@media (max-width: 640px) {
  .fm-frame-wrap { inset: 0; width: 100%; height: 100%; max-width: none; max-height: none; border-radius: 0; bottom: 0; }
  .fm-open .fm-launcher { display: none; }
}
@media (prefers-reduced-motion: reduce) { .fm-launcher { transition: none; } .fm-launcher:hover { transform: none; } }
`;

const ICON_PATH =
  "M4 4h16a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H8l-4 4V6a2 2 0 0 1 2-2zm3 5v2h10V9H7zm0 4v2h7v-2H7z";

/** Reads options from the script tag's data attributes. Returns null (with a reason) if unusable. */
export function readOptions(
  script: HTMLScriptElement,
  languages: readonly string[],
): { options: WidgetOptions } | { error: string } {
  const site = (script.dataset.site ?? "").trim();
  if (site.startsWith("fms_sk_")) return { error: "data-site holds a SECRET key; use the public fms_pk_ key" };
  if (site.startsWith("fms_ik_")) return { error: "data-site holds a SECRET identity key; use the public fms_pk_ key" };
  if (!/^fms_pk_[a-z0-9]{8,32}_[A-Za-z0-9_-]+$/.test(site)) return { error: "data-site must be a public site key (fms_pk_…)" };
  let src: URL;
  try {
    src = new URL(script.src);
  } catch {
    return { error: "cannot resolve the script URL" };
  }
  const assetBase = new URL("./", src).href;
  const relayRaw = (script.dataset.relay ?? "").trim();
  if (relayRaw === "") return { error: "data-relay (the relay base URL) is required" };
  const relay = relayRaw.replace(/\/$/, "");
  if (!originOf(relay)) return { error: "data-relay must be an http(s) URL" };
  const position: Position = script.dataset.position === "left" ? "left" : "right";
  const themeAttr = script.dataset.theme;
  const theme: ThemeMode = themeAttr === "light" || themeAttr === "dark" ? themeAttr : "auto";
  return {
    options: {
      site,
      relay,
      assetBase,
      lang: pickLang(script.dataset.lang, languages),
      position,
      theme,
      color: parseColor(script.dataset.color),
      greeting: script.dataset.greeting?.trim() || null,
      launcher: script.dataset.launcher !== "none",
      identityUrl: script.dataset.identityUrl?.trim() || null,
      preload: script.dataset.preload !== "false",
    },
  };
}

export function mountWidget(win: Window, options: WidgetOptions): WidgetApi {
  const doc = win.document;
  const t = strings(options.lang);
  const panelUrl = new URL("panel.html", options.assetBase);
  const panelOrigin = panelUrl.origin;
  const hostOrigin = win.location.origin;
  panelUrl.hash = new URLSearchParams({ parent: hostOrigin }).toString();

  const accent = options.color ?? DEFAULT_ACCENT;
  const hostEl = doc.createElement("div");
  hostEl.setAttribute("data-floaterm-messenger", "");
  const shadow = hostEl.attachShadow({ mode: "open" });
  applyStyles(shadow, doc);

  const box = doc.createElement("div");
  box.className = "fm-box";
  box.style.setProperty("--fm-accent", accent);
  box.style.setProperty("--fm-on-accent", textOn(accent));

  const launcher = doc.createElement("button");
  launcher.type = "button";
  launcher.className = `fm-launcher fm-${options.position}`;
  launcher.setAttribute("aria-label", t.launcherOpen);
  launcher.setAttribute("aria-expanded", "false");
  launcher.setAttribute("aria-haspopup", "dialog");
  launcher.append(icon(doc));
  const dot = doc.createElement("span");
  dot.className = "fm-dot";
  dot.hidden = true;
  dot.setAttribute("aria-hidden", "true");
  launcher.append(dot);
  if (!options.launcher) launcher.hidden = true;

  const wrapEl = doc.createElement("div");
  wrapEl.className = `fm-frame-wrap fm-${options.position}`;
  wrapEl.hidden = true;

  box.append(launcher, wrapEl);
  shadow.append(box);
  (doc.body ?? doc.documentElement).append(hostEl);

  let iframe: HTMLIFrameElement | null = null;
  let panelReady = false;
  let open = false;
  let identityFn: IdentityProviderFn | null = options.identityUrl ? fetchIdentity(win, options.identityUrl) : null;
  const queue: HostToPanel[] = [];

  const send = (msg: HostToPanel) => {
    if (!iframe?.contentWindow || !panelReady) {
      queue.push(msg);
      return;
    }
    iframe.contentWindow.postMessage(wrap(msg), panelOrigin);
  };

  const ensureFrame = () => {
    if (iframe) return;
    iframe = doc.createElement("iframe");
    iframe.src = panelUrl.href;
    iframe.title = t.frameTitle;
    iframe.setAttribute("referrerpolicy", "no-referrer");
    iframe.setAttribute(
      "sandbox",
      "allow-scripts allow-same-origin allow-forms allow-popups allow-popups-to-escape-sandbox",
    );
    iframe.setAttribute("allow", "");
    wrapEl.append(iframe);
  };

  const panelConfig = (): PanelConfig => ({
    site: options.site,
    relay: options.relay,
    lang: options.lang,
    theme: options.theme,
    color: options.color,
    greeting: options.greeting,
    hasIdentity: identityFn !== null,
  });

  const onMessage = (ev: MessageEvent) => {
    if (!iframe || !isTrustedEvent(ev, panelOrigin, iframe.contentWindow)) return;
    const msg = parsePanelMessage(ev.data);
    if (!msg) return;
    switch (msg.type) {
      case "ready": {
        if (panelReady) return;
        panelReady = true;
        iframe.contentWindow?.postMessage(wrap<HostToPanel>({ type: "init", config: panelConfig() }), panelOrigin);
        for (const m of queue.splice(0)) send(m);
        break;
      }
      case "request-close":
        api.close();
        break;
      case "unread":
        setUnread(msg.count);
        break;
      case "identity-request":
        void resolveIdentity(identityFn).then((token) => send({ type: "identity", reqId: msg.reqId, token }));
        break;
    }
  };
  win.addEventListener("message", onMessage);

  const setUnread = (n: number) => {
    dot.hidden = n <= 0 || open;
    dot.textContent = n > 9 ? "9+" : String(n);
    launcher.setAttribute("aria-label", n > 0 && !open ? `${t.launcherOpen} (${t.unread(n)})` : open ? t.launcherClose : t.launcherOpen);
  };

  const onKey = (e: KeyboardEvent) => {
    if (e.key === "Escape" && open) api.close();
  };
  doc.addEventListener("keydown", onKey);

  const api: WidgetApi = {
    open() {
      ensureFrame();
      if (open) return;
      open = true;
      wrapEl.hidden = false;
      box.classList.add("fm-open");
      launcher.setAttribute("aria-expanded", "true");
      setUnread(0);
      iframe?.focus();
      send({ type: "open" });
    },
    close() {
      if (!open) return;
      open = false;
      wrapEl.hidden = true;
      box.classList.remove("fm-open");
      launcher.setAttribute("aria-expanded", "false");
      setUnread(0);
      send({ type: "closed" });
      if (!launcher.hidden) launcher.focus();
    },
    toggle() {
      if (open) api.close();
      else api.open();
    },
    isOpen: () => open,
    setIdentityProvider(fn) {
      identityFn = fn;
    },
    destroy() {
      win.removeEventListener("message", onMessage);
      doc.removeEventListener("keydown", onKey);
      hostEl.remove();
    },
  };

  launcher.addEventListener("click", () => api.toggle());

  if (options.preload) {
    // load the panel when the page is idle so unread replies can show on the launcher
    const idle = (win as Window & { requestIdleCallback?: (cb: () => void) => number }).requestIdleCallback;
    if (idle) idle.call(win, ensureFrame);
    else win.setTimeout(ensureFrame, 1500);
  }
  return api;
}

function applyStyles(shadow: ShadowRoot, doc: Document): void {
  // Constructed sheets are not inline <style>, so strict style-src CSP on the host page still works.
  try {
    const sheet = new CSSStyleSheet();
    sheet.replaceSync(CSS);
    shadow.adoptedStyleSheets = [sheet];
  } catch {
    const style = doc.createElement("style");
    style.textContent = CSS;
    shadow.append(style);
  }
}

function icon(doc: Document): SVGSVGElement {
  const ns = "http://www.w3.org/2000/svg";
  const svg = doc.createElementNS(ns, "svg");
  svg.setAttribute("viewBox", "0 0 24 24");
  svg.setAttribute("aria-hidden", "true");
  svg.setAttribute("focusable", "false");
  const path = doc.createElementNS(ns, "path");
  path.setAttribute("d", ICON_PATH);
  svg.append(path);
  return svg;
}

function fetchIdentity(win: Window, url: string): IdentityProviderFn {
  return async () => {
    // same-origin endpoint of the host site; its own session decides who the visitor is
    const target = new URL(url, win.location.href);
    if (target.origin !== win.location.origin) return null;
    const res = await win.fetch(target.href, { credentials: "same-origin", cache: "no-store" });
    if (!res.ok) return null;
    const text = (await res.text()).trim();
    if (text.startsWith("{")) {
      try {
        const j = JSON.parse(text) as { token?: unknown };
        return typeof j.token === "string" ? j.token : null;
      } catch {
        return null;
      }
    }
    return text || null;
  };
}

async function resolveIdentity(fn: IdentityProviderFn | null): Promise<string | null> {
  if (!fn) return null;
  try {
    const v = await fn();
    return typeof v === "string" && v.length > 0 && v.length <= 4096 ? v : null;
  } catch {
    return null;
  }
}

/** Auto-start from the current <script> tag. */
export function autoStart(win: Window): WidgetApi | null {
  const w = win as Window & { FloatermMessenger?: WidgetApi };
  if (w.FloatermMessenger) return w.FloatermMessenger;
  const doc = win.document;
  const script =
    (doc.currentScript as HTMLScriptElement | null) ??
    doc.querySelector<HTMLScriptElement>("script[data-site][src*='widget']");
  if (!script) return null;
  const parsed = readOptions(script, win.navigator.languages ?? [win.navigator.language]);
  if ("error" in parsed) {
    console.warn(`[floaterm-messenger] ${parsed.error}`);
    return null;
  }
  const start = () => {
    w.FloatermMessenger = mountWidget(win, parsed.options);
  };
  if (doc.body) start();
  else doc.addEventListener("DOMContentLoaded", start, { once: true });
  return w.FloatermMessenger ?? null;
}
