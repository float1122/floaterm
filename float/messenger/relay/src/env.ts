// Worker bindings. Secrets come from `wrangler secret put` (or .dev.vars locally), never from code.
import type { SiteDO } from "./site-do";
import type { HubDO } from "./hub-do";

export interface Env {
  DB: D1Database;
  SITES: DurableObjectNamespace<SiteDO>;
  HUBS: DurableObjectNamespace<HubDO>;

  /** base64 of 32 random bytes. Key-encryption key for per-site data keys. Required. */
  MASTER_KEY?: string;
  /** Optional previous KEK during rotation (base64, 32 bytes). */
  MASTER_KEY_PREVIOUS?: string;
  /** Secret used to sign one-time hub link codes. Required for /v1/hub/link. */
  HUB_LINK_SECRET?: string;
  /** Cloudflare Turnstile secret, only needed when a site turns Turnstile on. */
  TURNSTILE_SECRET?: string;
  /** Optional service binding that replaces the public Turnstile siteverify endpoint (tests, proxies). */
  TURNSTILE_VERIFIER?: Fetcher;

  /** Bearer token for the operator routes (/v1/ops/*). Unset = those routes don't exist. */
  OPS_TOKEN?: string;

  /** Days a thread is kept after its last message. Default 90. */
  RETENTION_DAYS?: string;
  /** Optional path prefix the relay is served under, e.g. "/fm". Default: none. */
  BASE_PATH?: string;
  /** Reply notifier adapter: "log" (default) or "none". Real senders are wired privately. */
  NOTIFIER?: string;
}
