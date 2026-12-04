// postMessage contract between the host-page loader and the panel iframe.
// Both sides check the sender's origin AND window before acting on a message.
// The panel never sends message text or ids to the host page: only UI signals.

export const NS = "floaterm-messenger";
export const VERSION = 1;

export type Lang = "ko" | "en";
export type Position = "right" | "left";
export type ThemeMode = "auto" | "light" | "dark";

export interface PanelConfig {
  site: string;
  relay: string;
  lang: Lang;
  theme: ThemeMode;
  color: string | null;
  greeting: string | null;
  hasIdentity: boolean;
}

export type HostToPanel =
  | { type: "init"; config: PanelConfig }
  | { type: "open" }
  | { type: "closed" }
  | { type: "identity"; reqId: number; token: string | null };

export type PanelToHost =
  | { type: "ready" }
  | { type: "request-close" }
  | { type: "unread"; count: number }
  | { type: "identity-request"; reqId: number };

export interface Envelope<T> {
  ns: typeof NS;
  v: typeof VERSION;
  msg: T;
}

export function wrap<T>(msg: T): Envelope<T> {
  return { ns: NS, v: VERSION, msg };
}

/** True only for an event from `expectedSource` whose origin is exactly `expectedOrigin`. */
export function isTrustedEvent(
  ev: Pick<MessageEvent, "origin" | "source" | "data">,
  expectedOrigin: string,
  expectedSource: MessageEventSource | null,
): boolean {
  if (!expectedOrigin || expectedOrigin === "null" || expectedOrigin === "*") return false;
  if (ev.origin !== expectedOrigin) return false;
  if (expectedSource === null || ev.source !== expectedSource) return false;
  const d = ev.data as Partial<Envelope<unknown>> | null;
  return typeof d === "object" && d !== null && d.ns === NS && d.v === VERSION && typeof d.msg === "object" && d.msg !== null;
}

const LANGS: readonly string[] = ["ko", "en"];

/** Validates a host → panel message (shape and field types). */
export function parseHostMessage(data: unknown): HostToPanel | null {
  const msg = (data as Envelope<unknown>).msg as Record<string, unknown>;
  switch (msg.type) {
    case "open":
    case "closed":
      return { type: msg.type };
    case "identity":
      if (typeof msg.reqId !== "number") return null;
      return { type: "identity", reqId: msg.reqId, token: typeof msg.token === "string" ? msg.token : null };
    case "init": {
      const c = msg.config as Record<string, unknown> | undefined;
      if (!c || typeof c.site !== "string" || typeof c.relay !== "string") return null;
      return {
        type: "init",
        config: {
          site: c.site,
          relay: c.relay,
          lang: typeof c.lang === "string" && LANGS.includes(c.lang) ? (c.lang as Lang) : "en",
          theme: c.theme === "light" || c.theme === "dark" ? c.theme : "auto",
          color: typeof c.color === "string" ? c.color : null,
          greeting: typeof c.greeting === "string" ? c.greeting : null,
          hasIdentity: c.hasIdentity === true,
        },
      };
    }
    default:
      return null;
  }
}

/** Validates a panel → host message. */
export function parsePanelMessage(data: unknown): PanelToHost | null {
  const msg = (data as Envelope<unknown>).msg as Record<string, unknown>;
  switch (msg.type) {
    case "ready":
    case "request-close":
      return { type: msg.type };
    case "unread":
      return typeof msg.count === "number" && msg.count >= 0 ? { type: "unread", count: Math.floor(msg.count) } : null;
    case "identity-request":
      return typeof msg.reqId === "number" ? { type: "identity-request", reqId: msg.reqId } : null;
    default:
      return null;
  }
}

/** Origin string of an http(s) URL, or null. */
export function originOf(url: string): string | null {
  try {
    const u = new URL(url);
    return u.protocol === "https:" || u.protocol === "http:" ? u.origin : null;
  } catch {
    return null;
  }
}
