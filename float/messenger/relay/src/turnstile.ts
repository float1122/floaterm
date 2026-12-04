// Optional Cloudflare Turnstile check on thread creation (per-site toggle).
import type { Env } from "./env";
import { ApiError } from "./errors";

const SITEVERIFY = "https://challenges.cloudflare.com/turnstile/v0/siteverify";

/** Verifies a Turnstile token. The solved challenge must come from one of the site's own origins (by hostname). */
export async function verifyTurnstile(env: Env, token: unknown, ip: string, origins: string[]): Promise<void> {
  if (typeof token !== "string" || token.length === 0 || token.length > 2048) {
    throw new ApiError("turnstile_failed", "turnstile token required");
  }
  if (!env.TURNSTILE_SECRET) {
    console.error("[turnstile] site requires Turnstile but TURNSTILE_SECRET is not set");
    throw new ApiError("turnstile_failed", "turnstile is not configured");
  }
  const form = new FormData();
  form.set("secret", env.TURNSTILE_SECRET);
  form.set("response", token);
  form.set("remoteip", ip);
  const doFetch = env.TURNSTILE_VERIFIER ? env.TURNSTILE_VERIFIER.fetch.bind(env.TURNSTILE_VERIFIER) : fetch;
  let success = false;
  try {
    const res = await doFetch(SITEVERIFY, { method: "POST", body: form });
    const body = (await res.json()) as { success?: boolean; hostname?: string };
    const hosts = new Set(origins.map((o) => new URL(o).hostname));
    success = res.ok && body.success === true && typeof body.hostname === "string" && hosts.has(body.hostname.toLowerCase());
    if (res.ok && body.success === true && !success) console.warn("[turnstile] token was solved on a hostname this site does not list");
  } catch (err) {
    console.error("[turnstile] verification request failed", err instanceof Error ? err.message : "unknown");
  }
  if (!success) throw new ApiError("turnstile_failed", "turnstile check failed");
}
