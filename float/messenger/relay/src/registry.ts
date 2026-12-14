// D1 site registry, hub registry and audit log.
import { ApiError } from "./errors";
import { sha256Hex, timingSafeEqualStr } from "./crypto";
import { type SiteSettings, withDefaults } from "./settings";

export interface SiteRecord {
  site_id: string;
  hub_id: string;
  site_key: string;
  secret_hash: string;
  secret_wrapped: string;
  prev_secret_hash: string | null;
  prev_secret_wrapped: string | null;
  prev_secret_until: number | null;
  /** Identity-token signing key (§8), separate from the admin secret key. Null on sites made before it existed. */
  identity_kid: string | null;
  identity_key_wrapped: string | null;
  prev_identity_kid: string | null;
  prev_identity_key_wrapped: string | null;
  prev_identity_until: number | null;
  dek_wrapped: string;
  settings: SiteSettings;
  created_at: number;
  updated_at: number;
}

export interface HubRecord {
  hub_id: string;
  token_hash: string;
  public_key: string;
  name: string | null;
  created_at: number;
  disabled: number;
}

type SiteRow = Omit<SiteRecord, "settings"> & { settings: string };

const SITE_ID = /^[a-z0-9]{8,32}$/;
const SITE_CACHE_MS = 30_000;
const siteCache = new Map<string, { at: number; rec: SiteRecord | null }>();

function rowToSite(row: SiteRow): SiteRecord {
  return { ...row, settings: withDefaults(JSON.parse(row.settings) as Partial<SiteSettings>) };
}

export function invalidateSite(siteId: string): void {
  siteCache.delete(siteId);
}

/**
 * Lookups of unknown site ids are budgeted per isolate: random well-formed ids each miss the cache, and
 * without a budget every one of them would cost a D1 read.
 */
export const MISS_BUDGET = { max: 100, windowMs: 10_000 };
let missWindow = { start: 0, count: 0 };

function missAllowed(now: number): boolean {
  if (now - missWindow.start >= MISS_BUDGET.windowMs) missWindow = { start: now, count: 0 };
  return missWindow.count < MISS_BUDGET.max;
}

/** Test hook: resets the unknown-id budget. */
export function resetMissBudget(): void {
  missWindow = { start: 0, count: 0 };
}

export async function getSite(db: D1Database, siteId: string, fresh = false): Promise<SiteRecord | null> {
  if (!SITE_ID.test(siteId)) return null;
  const now = Date.now();
  const hit = siteCache.get(siteId);
  if (!fresh && hit && now - hit.at < SITE_CACHE_MS) return hit.rec;
  // Known ids (cached, even if stale) always refresh; unknown ones only while the miss budget lasts.
  // A refused lookup is "try again", never "unknown site": answering not-found here would let anyone lock
  // real, uncached sites out by spending the budget with random ids.
  if (!hit?.rec && !missAllowed(now)) {
    const wait = Math.max(1, Math.ceil((missWindow.start + MISS_BUDGET.windowMs - now) / 1000));
    throw new ApiError("rate_limited", "too many lookups, try again shortly", wait);
  }
  const row = await db.prepare("SELECT * FROM sites WHERE site_id = ?").bind(siteId).first<SiteRow>();
  const rec = row ? rowToSite(row) : null;
  if (!rec) missWindow.count++;
  siteCache.set(siteId, { at: now, rec });
  return rec;
}

/**
 * Authoritative lookup for irreversible decisions (the retention alarm wipes a site's whole store once its
 * row is gone). Always reads D1, ignoring the cache and the unknown-id budget, so a lookup refused by the
 * budget can never be mistaken for a deleted site. D1 errors propagate to the caller.
 */
export async function getSiteFromDb(db: D1Database, siteId: string): Promise<SiteRecord | null> {
  if (!SITE_ID.test(siteId)) return null;
  const row = await db.prepare("SELECT * FROM sites WHERE site_id = ?").bind(siteId).first<SiteRow>();
  const rec = row ? rowToSite(row) : null;
  siteCache.set(siteId, { at: Date.now(), rec });
  return rec;
}

/** Site key format: fms_pk_<site_id>_<random>. */
export function siteIdFromKey(key: string, kind: "pk" | "sk"): string | null {
  const m = new RegExp(`^fms_${kind}_([a-z0-9]{8,32})_[A-Za-z0-9_-]{16,128}$`).exec(key);
  return m ? m[1] : null;
}

export async function siteByPublicKey(db: D1Database, key: string | null, fresh = false): Promise<SiteRecord> {
  if (!key) throw new ApiError("missing_site", "site query parameter is required");
  const id = siteIdFromKey(key, "pk");
  const rec = id ? await getSite(db, id, fresh) : null;
  if (!rec || !timingSafeEqualStr(rec.site_key, key)) throw new ApiError("invalid_site_key", "unknown site key");
  return rec;
}

/** Authenticates a site secret key (current, or previous within its grace period). */
export async function siteBySecret(db: D1Database, secret: string | null, now = Date.now()): Promise<SiteRecord> {
  const id = secret ? siteIdFromKey(secret, "sk") : null;
  if (!secret || !id) throw new ApiError("unauthorized", "secret key required");
  const rec = await getSite(db, id, true);
  if (!rec) throw new ApiError("unauthorized", "secret key required");
  const h = await sha256Hex(secret);
  if (timingSafeEqualStr(h, rec.secret_hash)) return rec;
  if (
    rec.prev_secret_hash &&
    rec.prev_secret_until &&
    rec.prev_secret_until > now &&
    timingSafeEqualStr(h, rec.prev_secret_hash)
  ) {
    return rec;
  }
  throw new ApiError("unauthorized", "secret key required");
}

export async function insertSite(db: D1Database, rec: SiteRecord): Promise<void> {
  await db
    .prepare(
      `INSERT INTO sites (site_id, hub_id, site_key, secret_hash, secret_wrapped, identity_kid, identity_key_wrapped, dek_wrapped,
         settings, created_at, updated_at)
       VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
    )
    .bind(
      rec.site_id,
      rec.hub_id,
      rec.site_key,
      rec.secret_hash,
      rec.secret_wrapped,
      rec.identity_kid,
      rec.identity_key_wrapped,
      rec.dek_wrapped,
      JSON.stringify(rec.settings),
      rec.created_at,
      rec.updated_at,
    )
    .run();
  invalidateSite(rec.site_id);
}

export async function updateSiteSettings(db: D1Database, siteId: string, settings: SiteSettings): Promise<void> {
  await db
    .prepare("UPDATE sites SET settings = ?, updated_at = ? WHERE site_id = ?")
    .bind(JSON.stringify(settings), Date.now(), siteId)
    .run();
  invalidateSite(siteId);
}

export async function updateSiteDek(db: D1Database, siteId: string, dekWrapped: string): Promise<void> {
  await db.prepare("UPDATE sites SET dek_wrapped = ? WHERE site_id = ?").bind(dekWrapped, siteId).run();
  invalidateSite(siteId);
}

/** Raw site row access for operator key maintenance (MASTER_KEY re-wrap). */
export interface WrappedRow {
  site_id: string;
  dek_wrapped: string;
  secret_wrapped: string;
  prev_secret_wrapped: string | null;
  identity_key_wrapped: string | null;
  prev_identity_key_wrapped: string | null;
}

/** Sites with any value wrapped under a KEK other than `currentId`. */
export async function oldKidSites(db: D1Database, currentId: string, limit: number): Promise<{ rows: WrappedRow[]; total: number }> {
  const where = `substr(dek_wrapped, 1, 9) != ?1 OR substr(secret_wrapped, 1, 9) != ?1
    OR (prev_secret_wrapped IS NOT NULL AND substr(prev_secret_wrapped, 1, 9) != ?1)
    OR (identity_key_wrapped IS NOT NULL AND substr(identity_key_wrapped, 1, 9) != ?1)
    OR (prev_identity_key_wrapped IS NOT NULL AND substr(prev_identity_key_wrapped, 1, 9) != ?1)`;
  const prefix = `${currentId}:`;
  const total = (await db.prepare(`SELECT COUNT(*) AS n FROM sites WHERE ${where}`).bind(prefix).first<{ n: number }>())?.n ?? 0;
  const { results } = await db
    .prepare(
      `SELECT site_id, dek_wrapped, secret_wrapped, prev_secret_wrapped, identity_key_wrapped, prev_identity_key_wrapped
       FROM sites WHERE ${where} LIMIT ?2`,
    )
    .bind(prefix, limit)
    .all<WrappedRow>();
  return { rows: results, total };
}

export async function wrappedRow(db: D1Database, siteId: string): Promise<WrappedRow | null> {
  return db
    .prepare(
      `SELECT site_id, dek_wrapped, secret_wrapped, prev_secret_wrapped, identity_key_wrapped, prev_identity_key_wrapped
       FROM sites WHERE site_id = ?`,
    )
    .bind(siteId)
    .first<WrappedRow>();
}

/**
 * Writes re-wrapped values only if the row still holds exactly what `old` read (compare-and-set), so a key
 * rotation that lands between the read and this write is never undone. Returns false when the row changed.
 */
export async function updateWrapped(db: D1Database, old: WrappedRow, next: WrappedRow): Promise<boolean> {
  const res = await db
    .prepare(
      `UPDATE sites SET dek_wrapped = ?, secret_wrapped = ?, prev_secret_wrapped = ?, identity_key_wrapped = ?,
       prev_identity_key_wrapped = ?
       WHERE site_id = ? AND dek_wrapped IS ? AND secret_wrapped IS ? AND prev_secret_wrapped IS ?
         AND identity_key_wrapped IS ? AND prev_identity_key_wrapped IS ?`,
    )
    .bind(
      next.dek_wrapped,
      next.secret_wrapped,
      next.prev_secret_wrapped,
      next.identity_key_wrapped,
      next.prev_identity_key_wrapped,
      old.site_id,
      old.dek_wrapped,
      old.secret_wrapped,
      old.prev_secret_wrapped,
      old.identity_key_wrapped,
      old.prev_identity_key_wrapped,
    )
    .run();
  invalidateSite(old.site_id);
  return (res.meta.changes ?? 0) > 0;
}

export async function allHubIds(db: D1Database): Promise<string[]> {
  const { results } = await db.prepare("SELECT hub_id FROM hubs").all<{ hub_id: string }>();
  return results.map((r) => r.hub_id);
}

/**
 * Thrown when a rotation can't be applied: another one changed the key since `rec` was read, or a
 * non-immediate rotation is asked for while the previous key's grace period is still open (that would
 * silently end it early and drop a key someone may still be using).
 */
function rotationBusy(prevUntil: number | null, now: number): ApiError {
  const wait = prevUntil && prevUntil > now ? Math.ceil((prevUntil - now) / 1000) : 1;
  return new ApiError("rate_limited", "a key rotation is already in progress; try again later", wait);
}

/**
 * Installs a new secret key with compare-and-set on the key `rec` holds. Not immediate: the current key
 * stays valid until `prevUntil`. Immediate: the old key is dropped at once (hash and wrapped copy cleared).
 */
export async function rotateSiteSecret(
  db: D1Database,
  rec: SiteRecord,
  next: { hash: string; wrapped: string },
  prevUntil: number,
  immediate: boolean,
  now = Date.now(),
): Promise<void> {
  const res = await db
    .prepare(
      `UPDATE sites SET
         prev_secret_hash = CASE WHEN ?1 THEN NULL ELSE secret_hash END,
         prev_secret_wrapped = CASE WHEN ?1 THEN NULL ELSE secret_wrapped END,
         prev_secret_until = ?2, secret_hash = ?3, secret_wrapped = ?4, updated_at = ?5
       WHERE site_id = ?6 AND secret_hash = ?7
         AND (?1 OR prev_secret_until IS NULL OR prev_secret_until <= ?5)`,
    )
    .bind(immediate ? 1 : 0, prevUntil, next.hash, next.wrapped, now, rec.site_id, rec.secret_hash)
    .run();
  invalidateSite(rec.site_id);
  if ((res.meta.changes ?? 0) === 0) throw rotationBusy(rec.prev_secret_until, now);
}

/**
 * Installs a new identity signing key with compare-and-set on the kid `rec` holds (not the wrapped bytes, so a
 * concurrent master-key re-wrap does not fail a rotation; the SQL copies the current wrapped value). Not immediate: the
 * current key becomes "previous" until `prevUntil`. Immediate: the old key is dropped at once.
 */
export async function rotateSiteIdentityKey(
  db: D1Database,
  rec: SiteRecord,
  next: { kid: string; wrapped: string },
  prevUntil: number,
  immediate: boolean,
  now = Date.now(),
): Promise<void> {
  const res = await db
    .prepare(
      `UPDATE sites SET
         prev_identity_kid = CASE WHEN ?1 THEN NULL ELSE identity_kid END,
         prev_identity_key_wrapped = CASE WHEN ?1 THEN NULL ELSE identity_key_wrapped END,
         prev_identity_until = ?2, identity_kid = ?3, identity_key_wrapped = ?4, updated_at = ?5
       WHERE site_id = ?6 AND identity_kid IS ?7
         AND (?1 OR prev_identity_until IS NULL OR prev_identity_until <= ?5)`,
    )
    .bind(immediate ? 1 : 0, prevUntil, next.kid, next.wrapped, now, rec.site_id, rec.identity_kid)
    .run();
  invalidateSite(rec.site_id);
  if ((res.meta.changes ?? 0) === 0) throw rotationBusy(rec.prev_identity_until, now);
}

export async function deleteSiteRow(db: D1Database, siteId: string): Promise<void> {
  await db.prepare("DELETE FROM sites WHERE site_id = ?").bind(siteId).run();
  invalidateSite(siteId);
}

export async function sitesOfHub(db: D1Database, hubId: string): Promise<SiteRecord[]> {
  const { results } = await db
    .prepare("SELECT * FROM sites WHERE hub_id = ? ORDER BY created_at")
    .bind(hubId)
    .all<SiteRow>();
  return results.map(rowToSite);
}

/** Hub token format: fmh_<hub_id>_<random>. */
export async function hubByToken(db: D1Database, token: string | null): Promise<HubRecord> {
  const m = token ? /^fmh_([a-z0-9]{8,32})_[A-Za-z0-9_-]{16,128}$/.exec(token) : null;
  if (!token || !m) throw new ApiError("unauthorized", "hub token required");
  const row = await db.prepare("SELECT * FROM hubs WHERE hub_id = ?").bind(m[1]).first<HubRecord>();
  if (!row || row.disabled) throw new ApiError("unauthorized", "hub token required");
  if (!timingSafeEqualStr(await sha256Hex(token), row.token_hash)) throw new ApiError("unauthorized", "hub token required");
  return row;
}

export async function disableHub(db: D1Database, hubId: string): Promise<void> {
  await db.prepare("UPDATE hubs SET disabled = 1 WHERE hub_id = ?").bind(hubId).run();
}

export async function updateHubCredentials(db: D1Database, hubId: string, tokenHash: string, publicKey: string): Promise<void> {
  await db.prepare("UPDATE hubs SET token_hash = ?, public_key = ? WHERE hub_id = ?").bind(tokenHash, publicKey, hubId).run();
}

export async function insertHub(db: D1Database, hub: HubRecord): Promise<void> {
  await db
    .prepare("INSERT INTO hubs (hub_id, token_hash, public_key, name, created_at, disabled) VALUES (?, ?, ?, ?, ?, 0)")
    .bind(hub.hub_id, hub.token_hash, hub.public_key, hub.name, hub.created_at)
    .run();
}

/** Marks a link-code nonce used. Returns false when it was used before. */
export async function consumeLinkNonce(db: D1Database, nonce: string, exp: number): Promise<boolean> {
  const now = Date.now();
  await db.prepare("DELETE FROM link_codes_used WHERE exp < ?").bind(Math.floor(now / 1000) - 86400).run();
  const res = await db
    .prepare("INSERT OR IGNORE INTO link_codes_used (nonce, used_at, exp) VALUES (?, ?, ?)")
    .bind(nonce, now, exp)
    .run();
  return (res.meta.changes ?? 0) > 0;
}

// ---------------------------------------------------------------- audit

export interface AuditInput {
  actor: "hub" | "site" | "visitor" | "system";
  action: string;
  hub_id?: string | null;
  site_id?: string | null;
  target?: string | null;
  meta?: Record<string, string | number | boolean | null>;
}

export interface AuditEntry {
  id: number;
  at: string;
  actor: string;
  action: string;
  site_id: string | null;
  target: string | null;
  meta: Record<string, unknown> | null;
}

export async function audit(db: D1Database, e: AuditInput): Promise<void> {
  await db
    .prepare("INSERT INTO audit (at, actor, action, hub_id, site_id, target, meta) VALUES (?, ?, ?, ?, ?, ?, ?)")
    .bind(
      Date.now(),
      e.actor,
      e.action,
      e.hub_id ?? null,
      e.site_id ?? null,
      e.target ?? null,
      e.meta ? JSON.stringify(e.meta) : null,
    )
    .run();
}

export const AUDIT_RETENTION_DAYS = 365;

/** Forgets previous secret and identity keys whose grace period ended, so no copy of them stays stored. */
export async function clearExpiredPreviousKeys(db: D1Database, now = Date.now()): Promise<number> {
  const a = await db
    .prepare(
      `UPDATE sites SET prev_secret_hash = NULL, prev_secret_wrapped = NULL
       WHERE prev_secret_until <= ? AND (prev_secret_hash IS NOT NULL OR prev_secret_wrapped IS NOT NULL)`,
    )
    .bind(now)
    .run();
  const b = await db
    .prepare(
      `UPDATE sites SET prev_identity_kid = NULL, prev_identity_key_wrapped = NULL
       WHERE prev_identity_until <= ? AND (prev_identity_kid IS NOT NULL OR prev_identity_key_wrapped IS NOT NULL)`,
    )
    .bind(now)
    .run();
  siteCache.clear();
  return (a.meta.changes ?? 0) + (b.meta.changes ?? 0);
}

/** Drops audit entries older than a year and expired link-code nonces (daily cron). */
export async function pruneRegistry(db: D1Database, now = Date.now()): Promise<{ audit: number }> {
  const res = await db.prepare("DELETE FROM audit WHERE at < ?").bind(now - AUDIT_RETENTION_DAYS * 86_400_000).run();
  await db.prepare("DELETE FROM link_codes_used WHERE exp < ?").bind(Math.floor(now / 1000) - 86400).run();
  await clearExpiredPreviousKeys(db, now);
  return { audit: res.meta.changes ?? 0 };
}

export async function auditOfHub(db: D1Database, hubId: string, after: number, limit: number): Promise<AuditEntry[]> {
  const { results } = await db
    .prepare("SELECT id, at, actor, action, site_id, target, meta FROM audit WHERE hub_id = ? AND id > ? ORDER BY id LIMIT ?")
    .bind(hubId, after, limit)
    .all<{ id: number; at: number; actor: string; action: string; site_id: string | null; target: string | null; meta: string | null }>();
  return results.map((r) => ({
    ...r,
    at: new Date(r.at).toISOString(),
    meta: r.meta ? (JSON.parse(r.meta) as Record<string, unknown>) : null,
  }));
}
