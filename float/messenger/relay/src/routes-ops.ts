// Operator routes (not part of the protocol). Enabled only when the OPS_TOKEN secret is set.
// POST /v1/ops/rewrap re-wraps every site key and re-seals hub queues under the current MASTER_KEY, in
// batches; GET reports what is still under an old key. Remove MASTER_KEY_PREVIOUS only when both counts are 0.
import type { Env } from "./env";
import { ApiError } from "./errors";
import { assertNoBrowserOrigin, bearer, json } from "./http";
import { keyring, kidOf, sha256Hex, timingSafeEqualStr, unwrapKey, wrapKey } from "./crypto";
import { allHubIds, audit, oldKidSites, updateWrapped, wrappedRow, type WrappedRow } from "./registry";

const SITE_BATCH = 100;

async function authorize(env: Env, req: Request): Promise<void> {
  // Unconfigured = the route does not exist.
  if (!env.OPS_TOKEN) throw new ApiError("not_found", "unknown route");
  assertNoBrowserOrigin(req);
  const given = bearer(req) ?? "";
  if (!timingSafeEqualStr(await sha256Hex(given), await sha256Hex(env.OPS_TOKEN))) throw new ApiError("unauthorized", "ops token required");
}

async function rewrapRow(env: Env, r: WrappedRow): Promise<WrappedRow> {
  const ring = await keyring(env);
  const again = async (wrapped: string, purpose: string) =>
    kidOf(wrapped) === ring.currentId ? wrapped : wrapKey(ring, (await unwrapKey(ring, wrapped, purpose)).raw, purpose);
  return {
    site_id: r.site_id,
    dek_wrapped: await again(r.dek_wrapped, `dek|${r.site_id}`),
    secret_wrapped: await again(r.secret_wrapped, `secret|${r.site_id}`),
    prev_secret_wrapped: r.prev_secret_wrapped ? await again(r.prev_secret_wrapped, `secret|${r.site_id}`) : null,
    identity_key_wrapped: r.identity_key_wrapped ? await again(r.identity_key_wrapped, `identity|${r.site_id}`) : null,
    prev_identity_key_wrapped: r.prev_identity_key_wrapped ? await again(r.prev_identity_key_wrapped, `identity|${r.site_id}`) : null,
  };
}

const REWRAP_ATTEMPTS = 3;

/**
 * Re-wraps one site's keys. The write is compare-and-set against what was read; if a key rotation
 * changed the row in between, the row is read again and re-wrapped from its new values, so a rotated-out
 * key never comes back. Returns false if the row kept changing (it stays under the old key; run again).
 */
export async function rewrapSite(env: Env, first: WrappedRow): Promise<boolean> {
  let row: WrappedRow | null = first;
  for (let i = 0; i < REWRAP_ATTEMPTS && row; i++) {
    if (await updateWrapped(env.DB, row, await rewrapRow(env, row))) return true;
    row = await wrappedRow(env.DB, first.site_id);
  }
  // Deleted meanwhile: nothing left to re-wrap.
  return row === null;
}

export async function handleOps(env: Env, req: Request, path: string): Promise<Response> {
  await authorize(env, req);
  if (path !== "/v1/ops/rewrap") throw new ApiError("not_found", "unknown route");
  if (req.method !== "GET" && req.method !== "POST") throw new ApiError("method_not_allowed");
  const ring = await keyring(env);
  const apply = req.method === "POST";

  let rewrapped = 0;
  let failed = 0;
  if (apply) {
    const { rows } = await oldKidSites(env.DB, ring.currentId, SITE_BATCH);
    for (const r of rows) {
      try {
        if (await rewrapSite(env, r)) rewrapped++;
        else failed++;
      } catch (err) {
        failed++;
        console.error(`[ops] re-wrap failed site=${r.site_id}`, err instanceof Error ? err.message : "unknown");
      }
    }
  }
  const remaining = (await oldKidSites(env.DB, ring.currentId, 0)).total;

  let queueRekeyed = 0;
  let queueRemaining = 0;
  let queueUnreadable = 0;
  for (const hubId of await allHubIds(env.DB)) {
    const r = await env.HUBS.get(env.HUBS.idFromName(hubId)).rekeyQueue(hubId, apply ? 500 : 0);
    queueRekeyed += r.rekeyed;
    queueRemaining += r.remaining;
    queueUnreadable += r.unreadable;
  }
  if (apply) await audit(env.DB, { actor: "system", action: "ops.rewrap", meta: { sites: rewrapped, queue_rows: queueRekeyed } });
  return json({
    current_kid: ring.currentId,
    sites_rewrapped: rewrapped,
    sites_failed: failed,
    sites_old_kid: remaining,
    queue_rows_rekeyed: queueRekeyed,
    queue_rows_old_kid: queueRemaining,
    queue_rows_unreadable: queueUnreadable,
    done: remaining === 0 && queueRemaining === 0,
  });
}
