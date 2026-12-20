// Site server routes (PROTOCOL.md §9). Secret key auth, server-to-server only.
import type { Env } from "./env";
import { ApiError, unwrap } from "./errors";
import { assertNoBrowserOrigin, bearer, intParam, json, noContent, readJson } from "./http";
import { audit, getSiteFromDb, rotateSiteIdentityKey, rotateSiteSecret, siteBySecret, type SiteRecord } from "./registry";
import { parseThreadId, siteStub } from "./hub-ops";
import { type Keyring, keyring, randomId, randomToken, sha256Hex, wrapSecret } from "./crypto";

export const SECRET_GRACE_MS = 10 * 60_000;

/** `{"immediate": true}` ends the old key's grace period now (leaked key). */
export function parseImmediate(body: Record<string, unknown>): boolean {
  if (body.immediate === undefined) return false;
  if (typeof body.immediate !== "boolean") throw new ApiError("bad_request", "immediate must be a boolean");
  return body.immediate;
}

/** Mints a new secret key; the old one stays valid for 10 minutes unless `immediate`. Shared with the hub route. */
export async function rotateSecret(env: Env, site: SiteRecord, actor: "site" | "hub", immediate = false) {
  const secret = `fms_sk_${site.site_id}_${randomToken(32)}`;
  const ring = await keyring(env);
  const now = Date.now();
  const until = immediate ? now : now + SECRET_GRACE_MS;
  // Compare-and-set against the row as it is now, not a cached copy (§9.4).
  const current = (await getSiteFromDb(env.DB, site.site_id)) ?? site;
  await rotateSiteSecret(
    env.DB,
    current,
    { hash: await sha256Hex(secret), wrapped: await wrapSecret(ring, secret, `secret|${site.site_id}`) },
    until,
    immediate,
    now,
  );
  await audit(env.DB, { actor, action: "site.rotate_secret", hub_id: site.hub_id, site_id: site.site_id, meta: { immediate } });
  return { secret_key: secret, previous_valid_until: new Date(until).toISOString() };
}

/**
 * A new identity-token signing key (§8). It is a different random value from the admin secret key, so
 * knowing one never lets anyone use or forge the other. `kid` is public and goes in the JWT header.
 */
export async function newIdentityKey(ring: Keyring, siteId: string): Promise<{ kid: string; key: string; wrapped: string }> {
  const key = `fms_ik_${randomToken(32)}`;
  return { kid: `ik_${randomId(10)}`, key, wrapped: await wrapSecret(ring, key, `identity|${siteId}`) };
}

/** Mints a new identity signing key; the old one stays valid for 10 minutes unless `immediate`. */
export async function rotateIdentityKey(env: Env, site: SiteRecord, actor: "site" | "hub", immediate = false) {
  const next = await newIdentityKey(await keyring(env), site.site_id);
  const now = Date.now();
  const until = immediate ? now : now + SECRET_GRACE_MS;
  const current = (await getSiteFromDb(env.DB, site.site_id)) ?? site;
  await rotateSiteIdentityKey(env.DB, current, next, until, immediate, now);
  await audit(env.DB, { actor, action: "site.rotate_identity_key", hub_id: site.hub_id, site_id: site.site_id, meta: { immediate } });
  return {
    identity_key: next.key,
    identity_kid: next.kid,
    previous_kid: current.identity_kid,
    previous_valid_until: new Date(until).toISOString(),
  };
}

/** Optional small JSON body (`{"immediate": true}`) of the rotate routes. */
async function optionalBody(req: Request): Promise<Record<string, unknown>> {
  const hasBody = req.headers.has("Content-Type") || (req.headers.get("Content-Length") ?? "0") !== "0";
  return hasBody ? readJson(req, 1024) : {};
}

export async function handleAdmin(env: Env, req: Request, url: URL, path: string): Promise<Response> {
  assertNoBrowserOrigin(req);
  const site = await siteBySecret(env.DB, bearer(req));
  const stub = siteStub(env, site.site_id);
  const m = req.method;

  if (path === "/v1/admin/threads") {
    if (m !== "GET") throw new ApiError("method_not_allowed");
    const limit = intParam(url, "limit", 20, 1, 50);
    const after = url.searchParams.get("after") || null;
    if (after !== null) parseThreadId(after);
    const page = unwrap(await stub.listThreads(site, after, limit, true));
    await audit(env.DB, { actor: "site", action: "admin.export", hub_id: site.hub_id, site_id: site.site_id, meta: { threads: page.threads.length } });
    return json(page);
  }

  if (path.startsWith("/v1/admin/visitors/")) {
    if (m !== "DELETE") throw new ApiError("method_not_allowed");
    let selector: string;
    try {
      selector = decodeURIComponent(path.slice("/v1/admin/visitors/".length));
    } catch {
      throw new ApiError("bad_request", "selector is not valid URL encoding");
    }
    return json(unwrap(await stub.deleteVisitor(site, selector)));
  }

  if (path.startsWith("/v1/admin/threads/")) {
    if (m !== "DELETE") throw new ApiError("method_not_allowed");
    const tid = parseThreadId(path.slice("/v1/admin/threads/".length));
    unwrap(await stub.deleteThread(site, tid, "site"));
    return noContent();
  }

  if (path === "/v1/admin/keys/rotate") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    return json(await rotateSecret(env, site, "site", parseImmediate(await optionalBody(req))));
  }

  if (path === "/v1/admin/keys/rotate-identity") {
    if (m !== "POST") throw new ApiError("method_not_allowed");
    return json(await rotateIdentityKey(env, site, "site", parseImmediate(await optionalBody(req))));
  }

  throw new ApiError("not_found", "unknown route");
}
