// Relay pin: the panel talks only to relays fixed when the widget was built (FM_ALLOWED_RELAYS in build.mjs).
// panel.html can be framed by any page, and that page chooses `init.config.relay`; without a pin it could
// point the panel at its own server and receive the visitor's stored thread token as a Bearer header.

declare const __FM_ALLOWED_RELAYS__: readonly string[] | undefined;
declare const __FM_ALLOW_LOCALHOST__: boolean | undefined;

export interface RelayPin {
  /** Exact https origins (scheme://host[:port]) the panel may call. */
  origins: readonly string[];
  /** Demo/e2e builds only: also allow http(s)://localhost and 127.0.0.1 on any port. */
  allowLocalhost: boolean;
}

/** The pin baked in at build time. An unbuilt module (no defines) gets an empty pin, which allows nothing. */
export function builtPin(): RelayPin {
  return {
    origins: typeof __FM_ALLOWED_RELAYS__ !== "undefined" && Array.isArray(__FM_ALLOWED_RELAYS__) ? __FM_ALLOWED_RELAYS__ : [],
    allowLocalhost: typeof __FM_ALLOW_LOCALHOST__ !== "undefined" && __FM_ALLOW_LOCALHOST__ === true,
  };
}

const LOCAL_HOSTS: readonly string[] = ["localhost", "127.0.0.1"];

/** True only when `relay` parses as a URL whose origin is pinned (https), or is local in a demo build. */
export function isAllowedRelay(relay: string, pin: RelayPin): boolean {
  let u: URL;
  try {
    u = new URL(relay);
  } catch {
    return false;
  }
  if (u.username !== "" || u.password !== "") return false;
  if (u.protocol === "https:" && pin.origins.includes(u.origin)) return true;
  if (pin.allowLocalhost && (u.protocol === "http:" || u.protocol === "https:") && LOCAL_HOSTS.includes(u.hostname)) return true;
  return false;
}
