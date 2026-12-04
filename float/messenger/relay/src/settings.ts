// Site settings validation (PROTOCOL.md §10.3).
import { ApiError } from "./errors";
import { normalizeOrigin } from "./http";
import { DISPLAY_NAME_MAX, parseShortText } from "./text";

export interface SiteLimits {
  ip_per_min: number;
  ip_reads_per_min: number;
  /** Messages (and notify/identify changes) per IP per day, across all visitor ids. */
  ip_per_day: number;
  visitor_per_min: number;
  visitor_per_day: number;
  site_per_day: number;
}

export interface SiteSettings {
  name: string;
  origins: string[];
  greeting: string | null;
  reply_time_text: string | null;
  policy_url: string | null;
  accent: string | null;
  turnstile_site_key: string | null;
  /**
   * With a Turnstile key: 0 = every new thread needs a Turnstile token; N > 0 = only once the site has
   * taken N messages today (Turnstile switches on under load).
   */
  turnstile_after_per_day: number;
  notify_email: boolean;
  limits: SiteLimits;
}

export const DEFAULT_LIMITS: SiteLimits = {
  ip_per_min: 20,
  ip_reads_per_min: 120,
  ip_per_day: 200,
  visitor_per_min: 5,
  visitor_per_day: 50,
  site_per_day: 2000,
};

const MAX_ORIGINS = 20;
const LIMIT_MAX = 100_000;

function parseOrigins(value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0 || value.length > MAX_ORIGINS) {
    throw new ApiError("bad_request", `origins must be a list of 1-${MAX_ORIGINS} origins`);
  }
  const out = new Set<string>();
  for (const o of value) {
    const n = typeof o === "string" ? normalizeOrigin(o) : null;
    if (!n) throw new ApiError("bad_request", "each origin must be https://host[:port] (http only for localhost)");
    out.add(n);
  }
  return [...out];
}

function parseUrl(value: unknown, field: string): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string" || value.length > 500) throw new ApiError("bad_request", `${field} is invalid`);
  try {
    const u = new URL(value);
    if (u.protocol !== "https:" && u.protocol !== "http:") throw new Error();
  } catch {
    throw new ApiError("bad_request", `${field} must be an http(s) URL`);
  }
  return value;
}

function parseAccent(value: unknown): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string" || !/^#[0-9a-fA-F]{6}$/.test(value)) {
    throw new ApiError("bad_request", "accent must be #rrggbb");
  }
  return value.toLowerCase();
}

function parseTurnstileKey(value: unknown): string | null {
  if (value === undefined || value === null || value === "") return null;
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]{4,100}$/.test(value)) {
    throw new ApiError("bad_request", "turnstile_site_key is invalid");
  }
  return value;
}

function parseLimits(value: unknown, base: SiteLimits): SiteLimits {
  if (value === undefined) return base;
  if (typeof value !== "object" || value === null || Array.isArray(value)) {
    throw new ApiError("bad_request", "limits must be an object");
  }
  const out: SiteLimits = { ...base };
  for (const key of Object.keys(DEFAULT_LIMITS) as (keyof SiteLimits)[]) {
    const v = (value as Record<string, unknown>)[key];
    if (v === undefined) continue;
    if (typeof v !== "number" || !Number.isInteger(v) || v < 1 || v > LIMIT_MAX) {
      throw new ApiError("bad_request", `limits.${key} must be an integer 1-${LIMIT_MAX}`);
    }
    out[key] = v;
  }
  return out;
}

/** Validates a full (create) or partial (update, with `base`) settings object. */
export function parseSettings(input: Record<string, unknown>, base?: SiteSettings): SiteSettings {
  const has = (k: string) => Object.prototype.hasOwnProperty.call(input, k);
  const pick = <T>(k: string, parse: (v: unknown) => T, fallback: T): T => (has(k) ? parse(input[k]) : fallback);

  const name = has("name") ? parseShortText(input.name, DISPLAY_NAME_MAX, "name") : (base?.name ?? null);
  if (!name) throw new ApiError("bad_request", "name is required");
  if (!has("origins") && !base) throw new ApiError("bad_request", "origins is required");

  return {
    name,
    origins: has("origins") ? parseOrigins(input.origins) : (base as SiteSettings).origins,
    greeting: pick("greeting", (v) => parseShortText(v, 300, "greeting"), base?.greeting ?? null),
    reply_time_text: pick("reply_time_text", (v) => parseShortText(v, 80, "reply_time_text"), base?.reply_time_text ?? null),
    policy_url: pick("policy_url", (v) => parseUrl(v, "policy_url"), base?.policy_url ?? null),
    accent: pick("accent", parseAccent, base?.accent ?? null),
    turnstile_site_key: pick("turnstile_site_key", parseTurnstileKey, base?.turnstile_site_key ?? null),
    turnstile_after_per_day: pick(
      "turnstile_after_per_day",
      (v) => {
        if (typeof v !== "number" || !Number.isInteger(v) || v < 0 || v > LIMIT_MAX) {
          throw new ApiError("bad_request", `turnstile_after_per_day must be an integer 0-${LIMIT_MAX}`);
        }
        return v;
      },
      base?.turnstile_after_per_day ?? 0,
    ),
    notify_email: pick(
      "notify_email",
      (v) => {
        if (typeof v !== "boolean") throw new ApiError("bad_request", "notify_email must be a boolean");
        return v;
      },
      base?.notify_email ?? true,
    ),
    limits: parseLimits(input.limits, base?.limits ?? DEFAULT_LIMITS),
  };
}

/** Settings stored before a field existed get defaults for it. */
export function withDefaults(stored: Partial<SiteSettings>): SiteSettings {
  return {
    name: stored.name ?? "",
    origins: stored.origins ?? [],
    greeting: stored.greeting ?? null,
    reply_time_text: stored.reply_time_text ?? null,
    policy_url: stored.policy_url ?? null,
    accent: stored.accent ?? null,
    turnstile_site_key: stored.turnstile_site_key ?? null,
    turnstile_after_per_day: stored.turnstile_after_per_day ?? 0,
    notify_email: stored.notify_email ?? true,
    limits: { ...DEFAULT_LIMITS, ...(stored.limits ?? {}) },
  };
}
