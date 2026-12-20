// SiteDO: one Durable Object per site. Holds threads, messages, tokens, rate counters and the
// hub outbox for that site. Every body/identity/contact field is AES-256-GCM encrypted with the
// site's data key (AAD = site|thread|message|field).
import { DurableObject } from "cloudflare:workers";
import type { Env } from "./env";
import { ApiError, type Result, capture } from "./errors";
import {
  deriveSiteHashKey,
  importDataKey,
  keyedHash,
  keyring,
  open,
  randomToken,
  seal,
  sha256Hex,
  ulid,
  unwrapKey,
  unwrapSecret,
  wrapKey,
} from "./crypto";
import { type IdentityKey, verifyIdentityToken, type VerifiedIdentity } from "./jwt";
import { createNotifier } from "./notifier";
import { DAY, MINUTE, RateLimiter } from "./ratelimit";
import { audit, getSite, getSiteFromDb, type SiteRecord, updateSiteDek } from "./registry";
import { mailboxKey, normalizeText } from "./text";
import {
  type Author,
  type DeletedBy,
  type HubEvent,
  type HubThreadView,
  type MessagePage,
  type MessageView,
  type ThreadPage,
  type ThreadStatus,
  type ThreadView,
  DUPLICATE_WINDOW_MS,
  MAX_MESSAGES_PER_THREAD,
  MAX_OPEN_THREADS_PER_VISITOR,
  MAX_TOKENS_PER_THREAD,
  NOTIFY_MIN_INTERVAL_MS,
  retentionMs,
} from "./types";

type ThreadRow = {
  id: string;
  visitor_hash: string;
  sub_hash: string | null;
  status: ThreadStatus;
  display_name_enc: string | null;
  notify_email_enc: string | null;
  /** 1 once the address owner clicked the confirmation link (§16 double opt-in). */
  notify_confirmed: number;
  last_notified_at: number | null;
  created_at: number;
  last_activity_at: number;
  message_count: number;
}

type MessageRow = {
  id: string;
  thread_id: string;
  author: Author;
  body_enc: string;
  client_msg_id: string | null;
  created_at: number;
}

interface SocketMeta {
  threadId: string;
  authed: boolean;
  /** When the socket was accepted (unauthenticated sockets are closed after AUTH_TIMEOUT_MS). */
  at: number;
  /** SHA-256 of the thread token the socket authenticated with; the socket closes once it is revoked. */
  tokenHash?: string;
}

/** Most live sockets one site object holds (an object so tests can lower it). */
export const SOCKET_CAP = { max: 500 };
/** An upgraded socket must send `auth` within this time. */
export const AUTH_TIMEOUT_MS = 10_000;

export interface CreateThreadInput {
  visitorId: string;
  ipHash: string;
  text: string;
  clientMsgId: string | null;
  displayName: string | null;
  notifyEmail: string | null;
  identity: unknown;
  /** `{base}` of the relay as the visitor reached it; the confirmation link is built on it. */
  confirmBase: string;
}

const SCHEMA = [
  `CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS threads (
     id TEXT PRIMARY KEY, visitor_hash TEXT NOT NULL, sub_hash TEXT, status TEXT NOT NULL,
     display_name_enc TEXT, notify_email_enc TEXT, notify_confirmed INTEGER NOT NULL DEFAULT 0, last_notified_at INTEGER,
     created_at INTEGER NOT NULL, last_activity_at INTEGER NOT NULL, message_count INTEGER NOT NULL DEFAULT 0)`,
  `CREATE INDEX IF NOT EXISTS threads_by_visitor ON threads(visitor_hash)`,
  `CREATE INDEX IF NOT EXISTS threads_by_sub ON threads(sub_hash)`,
  `CREATE INDEX IF NOT EXISTS threads_by_activity ON threads(last_activity_at)`,
  `CREATE TABLE IF NOT EXISTS messages (
     id TEXT PRIMARY KEY, thread_id TEXT NOT NULL, author TEXT NOT NULL, body_enc TEXT NOT NULL,
     client_msg_id TEXT, created_at INTEGER NOT NULL)`,
  `CREATE INDEX IF NOT EXISTS messages_by_thread ON messages(thread_id, id)`,
  `CREATE TABLE IF NOT EXISTS identities (thread_id TEXT PRIMARY KEY, sub_enc TEXT NOT NULL, email_enc TEXT, name_enc TEXT)`,
  `CREATE TABLE IF NOT EXISTS thread_tokens (hash TEXT PRIMARY KEY, thread_id TEXT NOT NULL, created_at INTEGER NOT NULL)`,
  `CREATE INDEX IF NOT EXISTS tokens_by_thread ON thread_tokens(thread_id, created_at)`,
  `CREATE TABLE IF NOT EXISTS jti_used (jti TEXT PRIMARY KEY, exp INTEGER NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS approvals_used (approval_id TEXT PRIMARY KEY, at INTEGER NOT NULL)`,
  `CREATE TABLE IF NOT EXISTS notify_confirm (hash TEXT PRIMARY KEY, thread_id TEXT NOT NULL, expires_at INTEGER NOT NULL)`,
  `CREATE INDEX IF NOT EXISTS notify_confirm_by_thread ON notify_confirm(thread_id)`,
  `CREATE TABLE IF NOT EXISTS outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, payload_enc TEXT NOT NULL, created_at INTEGER NOT NULL, thread_id TEXT)`,
];

/** Schema upgrades for objects created by earlier versions. */
export function migrate(sql: SqlStorage): void {
  const cols = (t: string) => new Set(sql.exec<{ name: string }>(`PRAGMA table_info(${t})`).toArray().map((c) => c.name));
  // v2: unsalted text hashes are gone; duplicates are found by decrypting the last message.
  if (cols("messages").has("text_hash")) sql.exec("ALTER TABLE messages DROP COLUMN text_hash");
  if (!cols("outbox").has("thread_id")) sql.exec("ALTER TABLE outbox ADD COLUMN thread_id TEXT");
  // v3: reply notices need a confirmed address. Addresses stored before this are unconfirmed.
  if (!cols("threads").has("notify_confirmed")) sql.exec("ALTER TABLE threads ADD COLUMN notify_confirmed INTEGER NOT NULL DEFAULT 0");
}

/** Confirmation links (§16): single use, valid 1 hour, at most 3 a day per thread and per address. */
export const CONFIRM_TTL_MS = 60 * 60_000;
const CONFIRM_PER_DAY = 3;
/** Ceiling on confirmation mails one site sends per day, whatever the addresses (§16). */
export const CONFIRM_SITE_PER_DAY = 200;
/** Confirm-page views (GET) per IP per minute; a person opens the page once or twice. */
export const CONFIRM_PAGE_PER_MIN = 20;
const CONFIRM_TOKEN = /^fmc_[A-Za-z0-9_-]{43}$/;

const OUTBOX_RETRY_MS = 60_000;
const iso = (ms: number) => new Date(ms).toISOString();

export class SiteDO extends DurableObject<Env> {
  private readonly sql: SqlStorage;
  private readonly limiter: RateLimiter;
  private dek: { wrapped: string; key: CryptoKey; hashKey: CryptoKey } | null = null;

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    for (const stmt of SCHEMA) this.sql.exec(stmt);
    migrate(this.sql);
    this.limiter = new RateLimiter(this.sql);
  }

  /** Set after a site is deleted: the object refuses all further work for it. */
  private deleted(): boolean {
    return this.sql.exec("SELECT 1 FROM meta WHERE k = 'deleted'").toArray().length > 0;
  }

  /** Keyed hash of a visitor id or identity subject (HMAC with a key derived from the site's data key). */
  private async hashOf(kind: "v" | "sub" | "addr", value: string): Promise<string> {
    if (!this.dek) throw new ApiError("internal", "site key not bound");
    return keyedHash(this.dek.hashKey, `${kind}|${value}`);
  }

  // ------------------------------------------------------------ plumbing

  private async bind(site: SiteRecord): Promise<CryptoKey> {
    if (this.deleted()) throw new ApiError("not_found", "site not found");
    this.sql.exec("INSERT OR IGNORE INTO meta (k, v) VALUES ('site_id', ?)", site.site_id);
    if (this.dek && this.dek.wrapped === site.dek_wrapped) return this.dek.key;
    const ring = await keyring(this.env);
    const purpose = `dek|${site.site_id}`;
    const { raw, stale } = await unwrapKey(ring, site.dek_wrapped, purpose);
    if (stale) {
      // Lazy re-wrap under the current MASTER_KEY.
      const rewrapped = await wrapKey(ring, raw, purpose);
      await updateSiteDek(this.env.DB, site.site_id, rewrapped);
    }
    const key = await importDataKey(raw);
    this.dek = { wrapped: site.dek_wrapped, key, hashKey: await deriveSiteHashKey(raw, site.site_id) };
    if (!(await this.ctx.storage.getAlarm())) await this.ctx.storage.setAlarm(Date.now() + DAY * 1000);
    return key;
  }

  private aad(site: SiteRecord, threadId: string, msgId: string, field: string): string {
    return `${site.site_id}|${threadId}|${msgId}|${field}`;
  }

  private async enc(key: CryptoKey, site: SiteRecord, t: string, m: string, f: string, v: string | null) {
    return v === null ? null : seal(key, v, this.aad(site, t, m, f));
  }

  private async dec(key: CryptoKey, site: SiteRecord, t: string, m: string, f: string, v: string | null) {
    return v === null ? null : open(key, v, this.aad(site, t, m, f));
  }

  private thread(id: string, now = Date.now()): ThreadRow | null {
    const row = this.sql.exec<ThreadRow>("SELECT * FROM threads WHERE id = ?", id).toArray()[0];
    if (!row || row.last_activity_at + retentionMs(this.env) <= now) return null;
    return row;
  }

  private async authThread(threadId: string, token: string | null): Promise<ThreadRow> {
    if (!token || !/^fmt_[A-Za-z0-9_-]{32,128}$/.test(token)) throw new ApiError("unauthorized", "thread token required");
    const hash = await sha256Hex(token);
    const tok = this.sql.exec<{ thread_id: string }>("SELECT thread_id FROM thread_tokens WHERE hash = ?", hash).toArray()[0];
    const row = tok && tok.thread_id === threadId ? this.thread(threadId) : null;
    if (!row) throw new ApiError("not_found", "thread not found");
    return row;
  }

  private async mintToken(threadId: string): Promise<string> {
    const token = `fmt_${randomToken(32)}`;
    this.sql.exec(
      "INSERT INTO thread_tokens (hash, thread_id, created_at) VALUES (?, ?, ?)",
      await sha256Hex(token),
      threadId,
      Date.now(),
    );
    const extra = this.sql
      .exec<{ hash: string }>(
        "SELECT hash FROM thread_tokens WHERE thread_id = ? ORDER BY created_at DESC, rowid DESC LIMIT -1 OFFSET ?",
        threadId,
        MAX_TOKENS_PER_THREAD,
      )
      .toArray();
    for (const r of extra) this.sql.exec("DELETE FROM thread_tokens WHERE hash = ?", r.hash);
    if (extra.length) this.closeRevoked(threadId);
    return token;
  }

  /** Closes live sockets of a thread whose token no longer exists. */
  private closeRevoked(threadId: string): void {
    const live = new Set(this.sql.exec<{ hash: string }>("SELECT hash FROM thread_tokens WHERE thread_id = ?", threadId).toArray().map((r) => r.hash));
    for (const ws of this.ctx.getWebSockets(threadId)) {
      const meta = ws.deserializeAttachment() as SocketMeta | null;
      if (meta?.authed && meta.tokenHash && !live.has(meta.tokenHash)) {
        try {
          ws.close(4401, "token revoked");
        } catch {
          /* closing */
        }
      }
    }
  }

  private visitorView(key: CryptoKey, site: SiteRecord, row: ThreadRow): Promise<ThreadView> {
    return (async () => ({
      id: row.id,
      status: row.status,
      verified: row.sub_hash !== null,
      display_name: await this.dec(key, site, row.id, "-", "display_name", row.display_name_enc),
      notify_email_set: row.notify_email_enc !== null,
      notify_email_confirmed: row.notify_email_enc !== null && row.notify_confirmed === 1,
      created_at: iso(row.created_at),
      last_activity_at: iso(row.last_activity_at),
      expires_at: iso(row.last_activity_at + retentionMs(this.env)),
    }))();
  }

  private async hubView(key: CryptoKey, site: SiteRecord, row: ThreadRow): Promise<HubThreadView> {
    const base = await this.visitorView(key, site, row);
    const idRow = this.sql
      .exec<{ sub_enc: string; email_enc: string | null; name_enc: string | null }>(
        "SELECT sub_enc, email_enc, name_enc FROM identities WHERE thread_id = ?",
        row.id,
      )
      .toArray()[0];
    const identity = idRow
      ? {
          sub: (await this.dec(key, site, row.id, "-", "sub", idRow.sub_enc)) as string,
          email: await this.dec(key, site, row.id, "-", "email", idRow.email_enc),
          name: await this.dec(key, site, row.id, "-", "name", idRow.name_enc),
        }
      : null;
    return {
      ...base,
      site_id: site.site_id,
      visitor_ref: (await sha256Hex(`ref|${row.visitor_hash}`)).slice(0, 16),
      identity,
      message_count: row.message_count,
    };
  }

  private async messageView(key: CryptoKey, site: SiteRecord, m: MessageRow): Promise<MessageView> {
    return {
      id: m.id,
      thread_id: m.thread_id,
      author: m.author,
      text: (await this.dec(key, site, m.thread_id, m.id, "body", m.body_enc)) as string,
      created_at: iso(m.created_at),
      client_msg_id: m.client_msg_id,
    };
  }

  private async page(key: CryptoKey, site: SiteRecord, threadId: string, after: string | null, limit: number): Promise<MessagePage> {
    if (after !== null) {
      const exists = this.sql.exec("SELECT 1 FROM messages WHERE id = ? AND thread_id = ?", after, threadId).toArray();
      if (exists.length === 0) throw new ApiError("bad_cursor", "unknown cursor");
    }
    const rows = this.sql
      .exec<MessageRow>(
        "SELECT * FROM messages WHERE thread_id = ? AND id > ? ORDER BY id LIMIT ?",
        threadId,
        after ?? "",
        limit + 1,
      )
      .toArray();
    const has_more = rows.length > limit;
    const slice = rows.slice(0, limit);
    const messages = await Promise.all(slice.map((m) => this.messageView(key, site, m)));
    return { messages, next_cursor: slice.length ? slice[slice.length - 1].id : after, has_more };
  }

  private async verifyIdentity(site: SiteRecord, token: unknown): Promise<VerifiedIdentity> {
    const ring = await keyring(this.env);
    // Identity tokens are signed with the site's identity key, never with the admin secret key (§8).
    const keys: IdentityKey[] = [];
    if (site.identity_kid && site.identity_key_wrapped) {
      keys.push({ kid: site.identity_kid, key: await unwrapSecret(ring, site.identity_key_wrapped, `identity|${site.site_id}`) });
    }
    if (site.prev_identity_kid && site.prev_identity_key_wrapped && site.prev_identity_until && site.prev_identity_until > Date.now()) {
      keys.push({ kid: site.prev_identity_kid, key: await unwrapSecret(ring, site.prev_identity_key_wrapped, `identity|${site.site_id}`) });
    }
    const id = await verifyIdentityToken(token, site.site_id, keys);
    const now = Math.floor(Date.now() / 1000);
    this.sql.exec("DELETE FROM jti_used WHERE exp < ?", now - 60);
    const used = this.sql.exec("SELECT 1 FROM jti_used WHERE jti = ?", id.jti).toArray();
    if (used.length) throw new ApiError("identity_replayed", "identity token was already used");
    this.sql.exec("INSERT INTO jti_used (jti, exp) VALUES (?, ?)", id.jti, id.exp + 60);
    return id;
  }

  private async bindIdentity(key: CryptoKey, site: SiteRecord, threadId: string, id: VerifiedIdentity): Promise<string> {
    const subHash = await this.hashOf("sub", id.sub);
    this.sql.exec(
      "INSERT OR REPLACE INTO identities (thread_id, sub_enc, email_enc, name_enc) VALUES (?, ?, ?, ?)",
      threadId,
      await this.enc(key, site, threadId, "-", "sub", id.sub),
      await this.enc(key, site, threadId, "-", "email", id.email),
      await this.enc(key, site, threadId, "-", "name", id.name),
    );
    this.sql.exec("UPDATE threads SET sub_hash = ? WHERE id = ?", subHash, threadId);
    return subHash;
  }

  private writeLimits(site: SiteRecord, ipHash: string): void {
    this.limiter.hit(`ip:w:${ipHash}`, site.settings.limits.ip_per_min, MINUTE);
  }

  private readLimits(site: SiteRecord, ipHash: string): void {
    this.limiter.hit(`ip:r:${ipHash}`, site.settings.limits.ip_reads_per_min, MINUTE);
  }

  /** Budgets for anything a visitor can make the relay store or forward (messages, notify/identify changes). */
  private messageLimits(site: SiteRecord, visitorHash: string, ipHash: string): void {
    const l = site.settings.limits;
    this.limiter.hit(`v:m:${visitorHash}`, l.visitor_per_min, MINUTE);
    this.limiter.hit(`v:d:${visitorHash}`, l.visitor_per_day, DAY);
    this.limiter.hit(`ip:d:${ipHash}`, l.ip_per_day, DAY);
    this.limiter.hit(`site:d:all`, l.site_per_day, DAY);
  }

  /** Messages counted against the site's daily budget so far today (Turnstile threshold, §13). */
  async siteDayCount(): Promise<number> {
    const win = Math.floor(Date.now() / 1000 / DAY);
    const row = this.sql.exec<{ win: number; count: number }>("SELECT win, count FROM rl WHERE key = 'site:d:all'").toArray()[0];
    return row && row.win === win ? row.count : 0;
  }

  private async insertMessage(
    key: CryptoKey,
    site: SiteRecord,
    threadId: string,
    author: Author,
    text: string,
    clientMsgId: string | null,
  ): Promise<MessageRow> {
    const id = `m_${ulid()}`;
    const now = Date.now();
    const row: MessageRow = {
      id,
      thread_id: threadId,
      author,
      body_enc: (await this.enc(key, site, threadId, id, "body", text)) as string,
      client_msg_id: clientMsgId,
      created_at: now,
    };
    this.sql.exec(
      "INSERT INTO messages (id, thread_id, author, body_enc, client_msg_id, created_at) VALUES (?, ?, ?, ?, ?, ?)",
      row.id,
      row.thread_id,
      row.author,
      row.body_enc,
      row.client_msg_id,
      row.created_at,
    );
    this.sql.exec(
      "UPDATE threads SET last_activity_at = ?, message_count = message_count + 1 WHERE id = ?",
      now,
      threadId,
    );
    return row;
  }

  // ------------------------------------------------------------ hub outbox

  private async emit(key: CryptoKey, site: SiteRecord, event: HubEvent): Promise<void> {
    this.sql.exec(
      "INSERT INTO outbox (payload_enc, created_at, thread_id) VALUES (?, ?, ?)",
      await seal(key, JSON.stringify(event), `${site.site_id}|outbox`),
      Date.now(),
      event.kind === "thread.deleted" ? event.thread_id : event.thread.id,
    );
    await this.flushOutbox(site, key);
  }

  private async flushOutbox(site: SiteRecord, key: CryptoKey): Promise<void> {
    const rows = this.sql.exec<{ id: number; payload_enc: string }>("SELECT id, payload_enc FROM outbox ORDER BY id").toArray();
    if (!rows.length) return;
    const hub = this.env.HUBS.get(this.env.HUBS.idFromName(site.hub_id));
    for (const r of rows) {
      try {
        const event = JSON.parse(await open(key, r.payload_enc, `${site.site_id}|outbox`)) as HubEvent;
        await hub.enqueue(site.hub_id, event);
        this.sql.exec("DELETE FROM outbox WHERE id = ?", r.id);
      } catch (err) {
        console.error("[site] hub enqueue failed, will retry", err instanceof Error ? err.message : "unknown");
        await this.ctx.storage.setAlarm(Date.now() + OUTBOX_RETRY_MS);
        return;
      }
    }
  }

  // ------------------------------------------------------------ live sockets

  private broadcast(threadId: string, frame: unknown): void {
    const data = JSON.stringify(frame);
    for (const ws of this.ctx.getWebSockets(threadId)) {
      const meta = ws.deserializeAttachment() as SocketMeta | null;
      if (meta?.authed) {
        try {
          ws.send(data);
        } catch {
          /* socket already closing */
        }
      }
    }
  }

  private hasLiveVisitor(threadId: string): boolean {
    return this.ctx.getWebSockets(threadId).some((ws) => (ws.deserializeAttachment() as SocketMeta | null)?.authed);
  }

  async fetch(req: Request): Promise<Response> {
    const threadId = req.headers.get("X-FM-Thread") ?? "";
    const siteId = req.headers.get("X-FM-Site-Id") ?? "";
    const ipHash = req.headers.get("X-FM-Ip-Hash") ?? "";
    if (req.headers.get("Upgrade")?.toLowerCase() !== "websocket" || !threadId || !siteId || !ipHash) {
      return new Response("expected websocket", { status: 426 });
    }
    try {
      const site = await getSite(this.env.DB, siteId);
      if (!site || this.deleted()) throw new ApiError("not_found", "site not found");
      // Upgrades count as reads, and one object holds a bounded number of sockets.
      this.readLimits(site, ipHash);
      if (this.ctx.getWebSockets().length >= SOCKET_CAP.max) throw new ApiError("rate_limited", "too many live connections", 30);
    } catch (err) {
      if (!(err instanceof ApiError)) throw err;
      return Response.json({ error: err.toBody() }, { status: err.status, headers: err.retryAfter ? { "Retry-After": String(err.retryAfter) } : {} });
    }
    this.sql.exec("INSERT OR IGNORE INTO meta (k, v) VALUES ('site_id', ?)", siteId);
    const pair = new WebSocketPair();
    const now = Date.now();
    const meta: SocketMeta = { threadId, authed: false, at: now };
    this.ctx.acceptWebSocket(pair[1], [threadId]);
    pair[1].serializeAttachment(meta);
    await this.scheduleAlarm(now + AUTH_TIMEOUT_MS);
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  /** Moves the alarm earlier if needed (never later). */
  private async scheduleAlarm(at: number): Promise<void> {
    const current = await this.ctx.storage.getAlarm();
    if (!current || current > at) await this.ctx.storage.setAlarm(at);
  }

  /** Closes sockets that did not authenticate in time. Returns when the next one is due, or null. */
  private closeUnauthenticated(now: number): number | null {
    let next: number | null = null;
    for (const ws of this.ctx.getWebSockets()) {
      const meta = ws.deserializeAttachment() as SocketMeta | null;
      if (!meta || meta.authed) continue;
      const due = (meta.at ?? 0) + AUTH_TIMEOUT_MS;
      if (due <= now) {
        try {
          ws.close(4401, "auth timeout");
        } catch {
          /* closing */
        }
      } else if (next === null || due < next) {
        next = due;
      }
    }
    return next;
  }

  async webSocketMessage(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
    const meta = ws.deserializeAttachment() as SocketMeta;
    let frame: { type?: unknown; token?: unknown; after?: unknown };
    try {
      if (typeof raw !== "string" || raw.length > 4096) throw new Error();
      frame = JSON.parse(raw);
      if (typeof frame !== "object" || frame === null) throw new Error();
    } catch {
      ws.close(4400, "bad frame");
      return;
    }
    const siteId = this.siteId();
    let site: SiteRecord | null = null;
    if (siteId) {
      try {
        site = await getSite(this.env.DB, siteId);
      } catch (err) {
        if (!(err instanceof ApiError)) throw err;
        site = await getSiteFromDb(this.env.DB, siteId); // budget refused: this object's own site, read D1
      }
    }
    if (!site) {
      ws.close(4404, "gone");
      return;
    }
    if (!meta.authed) {
      if (frame.type !== "auth") {
        ws.close(4401, "auth required");
        return;
      }
      try {
        const token = typeof frame.token === "string" ? frame.token : null;
        const row = await this.authThread(meta.threadId, token);
        const key = await this.bind(site);
        ws.serializeAttachment({ ...meta, authed: true, tokenHash: await sha256Hex(token as string) } satisfies SocketMeta);
        const last = this.sql.exec<{ id: string }>("SELECT id FROM messages WHERE thread_id = ? ORDER BY id DESC LIMIT 1", row.id).toArray()[0];
        ws.send(JSON.stringify({ type: "ready", thread: await this.visitorView(key, site, row), cursor: last?.id ?? null }));
      } catch {
        ws.close(4401, "auth failed");
      }
      return;
    }
    // The token this socket authenticated with may have been revoked since.
    if (meta.tokenHash && !this.sql.exec("SELECT 1 FROM thread_tokens WHERE hash = ?", meta.tokenHash).toArray().length) {
      ws.close(4401, "token revoked");
      return;
    }
    if (frame.type === "ping") {
      ws.send(JSON.stringify({ type: "pong" }));
      return;
    }
    if (frame.type === "resume") {
      const key = await this.bind(site);
      if (!this.thread(meta.threadId)) {
        ws.close(4404, "gone");
        return;
      }
      let after = typeof frame.after === "string" ? frame.after : null;
      try {
        for (;;) {
          const page = await this.page(key, site, meta.threadId, after, 100);
          for (const m of page.messages) ws.send(JSON.stringify({ type: "message", message: m }));
          after = page.next_cursor;
          if (!page.has_more) break;
        }
        ws.send(JSON.stringify({ type: "synced", cursor: after }));
      } catch (err) {
        const code = err instanceof ApiError ? err.code : "internal";
        ws.send(JSON.stringify({ type: "error", error: { code, message: code } }));
        ws.close(4400, code);
      }
      return;
    }
    ws.close(4400, "unknown frame");
  }

  async webSocketClose(ws: WebSocket, code: number): Promise<void> {
    try {
      ws.close(code === 1005 ? 1000 : code, "closed");
    } catch {
      /* already closed */
    }
  }

  private siteId(): string | null {
    return this.sql.exec<{ v: string }>("SELECT v FROM meta WHERE k = 'site_id'").toArray()[0]?.v ?? null;
  }

  // ------------------------------------------------------------ visitor RPC

  async createThread(site: SiteRecord, input: CreateThreadInput): Promise<Result<{ thread: ThreadView; thread_token: string; message: MessageView }>> {
    return capture(async () => {
      const key = await this.bind(site);
      const visitorHash = await this.hashOf("v", input.visitorId);
      this.writeLimits(site, input.ipHash);
      const now = Date.now();
      const open = this.sql
        .exec<{ n: number }>(
          "SELECT COUNT(*) AS n FROM threads WHERE visitor_hash = ? AND status != 'closed' AND last_activity_at > ?",
          visitorHash,
          now - retentionMs(this.env),
        )
        .toArray()[0].n;
      if (open >= MAX_OPEN_THREADS_PER_VISITOR) throw new ApiError("thread_limit", "too many open conversations", 60);
      const identity = input.identity !== undefined && input.identity !== null ? await this.verifyIdentity(site, input.identity) : null;
      this.messageLimits(site, visitorHash, input.ipHash);

      const id = `t_${ulid()}`;
      this.sql.exec(
        `INSERT INTO threads (id, visitor_hash, sub_hash, status, display_name_enc, notify_email_enc, created_at, last_activity_at, message_count)
         VALUES (?, ?, NULL, 'open', ?, ?, ?, ?, 0)`,
        id,
        visitorHash,
        await this.enc(key, site, id, "-", "display_name", input.displayName),
        site.settings.notify_email ? await this.enc(key, site, id, "-", "notify_email", input.notifyEmail) : null,
        now,
        now,
      );
      if (identity) await this.bindIdentity(key, site, id, identity);
      const msg = await this.insertMessage(key, site, id, "visitor", input.text, input.clientMsgId);
      const token = await this.mintToken(id);
      if (site.settings.notify_email && input.notifyEmail) {
        // Never fails the new conversation: past the confirmation budget the address just stays unconfirmed.
        await this.startConfirmation(site, id, input.notifyEmail, input.confirmBase, false);
      }
      const row = this.thread(id) as ThreadRow;
      const message = await this.messageView(key, site, msg);
      await this.emit(key, site, { kind: "message.new", site_id: site.site_id, thread: await this.hubView(key, site, row), message });
      return { thread: await this.visitorView(key, site, row), thread_token: token, message };
    });
  }

  async getThread(site: SiteRecord, threadId: string, token: string | null, ipHash: string): Promise<Result<{ thread: ThreadView }>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.readLimits(site, ipHash);
      const row = await this.authThread(threadId, token);
      return { thread: await this.visitorView(key, site, row) };
    });
  }

  async listMessages(
    site: SiteRecord,
    threadId: string,
    token: string | null,
    ipHash: string,
    after: string | null,
    limit: number,
  ): Promise<Result<MessagePage>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.readLimits(site, ipHash);
      await this.authThread(threadId, token);
      return await this.page(key, site, threadId, after, limit);
    });
  }

  async postMessage(
    site: SiteRecord,
    threadId: string,
    token: string | null,
    ipHash: string,
    text: string,
    clientMsgId: string | null,
  ): Promise<Result<{ message: MessageView; thread: ThreadView; created: boolean }>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.writeLimits(site, ipHash);
      let row = await this.authThread(threadId, token);
      if (clientMsgId) {
        const prior = this.sql
          .exec<MessageRow>("SELECT * FROM messages WHERE thread_id = ? AND client_msg_id = ?", threadId, clientMsgId)
          .toArray()[0];
        if (prior) {
          return { message: await this.messageView(key, site, prior), thread: await this.visitorView(key, site, row), created: false };
        }
      }
      if (row.message_count >= MAX_MESSAGES_PER_THREAD) throw new ApiError("thread_full", "this conversation is full");
      const last = this.sql
        .exec<MessageRow>("SELECT * FROM messages WHERE thread_id = ? AND author = 'visitor' ORDER BY id DESC LIMIT 1", threadId)
        .toArray()[0];
      if (last && Date.now() - last.created_at < DUPLICATE_WINDOW_MS) {
        const lastText = await this.dec(key, site, threadId, last.id, "body", last.body_enc);
        if (lastText === text) throw new ApiError("duplicate_message", "same message was just sent");
      }
      // Budgets follow the visitor that created the thread, not a client-supplied header.
      this.messageLimits(site, row.visitor_hash, ipHash);
      const msg = await this.insertMessage(key, site, threadId, "visitor", text, clientMsgId);
      this.sql.exec("UPDATE threads SET status = 'open' WHERE id = ?", threadId);
      row = this.thread(threadId) as ThreadRow;
      const message = await this.messageView(key, site, msg);
      const thread = await this.visitorView(key, site, row);
      this.broadcast(threadId, { type: "message", message });
      await this.emit(key, site, { kind: "message.new", site_id: site.site_id, thread: await this.hubView(key, site, row), message });
      return { message, thread, created: true };
    });
  }

  async identify(site: SiteRecord, threadId: string, token: string | null, ipHash: string, identity: unknown): Promise<Result<{ thread: ThreadView }>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.writeLimits(site, ipHash);
      const row = await this.authThread(threadId, token);
      this.messageLimits(site, row.visitor_hash, ipHash);
      const id = await this.verifyIdentity(site, identity);
      const subHash = await this.hashOf("sub", id.sub);
      if (row.sub_hash && row.sub_hash !== subHash) throw new ApiError("identity_conflict", "thread belongs to another user");
      await this.bindIdentity(key, site, threadId, id);
      const updated = this.thread(threadId) as ThreadRow;
      const thread = await this.visitorView(key, site, updated);
      this.broadcast(threadId, { type: "thread", thread });
      await this.emit(key, site, { kind: "thread.updated", site_id: site.site_id, thread: await this.hubView(key, site, updated) });
      return { thread };
    });
  }

  async resume(site: SiteRecord, ipHash: string, identity: unknown): Promise<Result<{ threads: { thread: ThreadView; thread_token: string }[] }>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.writeLimits(site, ipHash);
      const id = await this.verifyIdentity(site, identity);
      const subHash = await this.hashOf("sub", id.sub);
      const rows = this.sql
        .exec<ThreadRow>(
          "SELECT * FROM threads WHERE sub_hash = ? AND last_activity_at > ? ORDER BY last_activity_at DESC LIMIT 50",
          subHash,
          Date.now() - retentionMs(this.env),
        )
        .toArray();
      const threads = [];
      for (const r of rows) threads.push({ thread: await this.visitorView(key, site, r), thread_token: await this.mintToken(r.id) });
      return { threads };
    });
  }

  async setNotify(
    site: SiteRecord,
    threadId: string,
    token: string | null,
    ipHash: string,
    email: string | null,
    confirmBase: string,
  ): Promise<Result<{ thread: ThreadView }>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.writeLimits(site, ipHash);
      const current = await this.authThread(threadId, token);
      if (email !== null && !site.settings.notify_email) throw new ApiError("notify_disabled", "this site does not send reply notifications");
      this.messageLimits(site, current.visitor_hash, ipHash);
      if (email !== null) await this.confirmationBudget(threadId, email, true);
      // Any change (new address or off) needs a fresh confirmation; old links stop working.
      this.sql.exec("DELETE FROM notify_confirm WHERE thread_id = ?", threadId);
      this.sql.exec(
        "UPDATE threads SET notify_email_enc = ?, notify_confirmed = 0 WHERE id = ?",
        await this.enc(key, site, threadId, "-", "notify_email", email),
        threadId,
      );
      if (email !== null) await this.startConfirmation(site, threadId, email, confirmBase, true, false);
      const row = this.thread(threadId) as ThreadRow;
      const thread = await this.visitorView(key, site, row);
      this.broadcast(threadId, { type: "thread", thread });
      await this.emit(key, site, { kind: "thread.updated", site_id: site.site_id, thread: await this.hubView(key, site, row) });
      return { thread };
    });
  }

  async visitorDelete(site: SiteRecord, threadId: string, token: string | null, ipHash: string): Promise<Result<null>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.writeLimits(site, ipHash);
      await this.authThread(threadId, token);
      await this.deleteThreadInternal(key, site, threadId, "visitor");
      await audit(this.env.DB, { actor: "visitor", action: "thread.delete", hub_id: site.hub_id, site_id: site.site_id, target: threadId });
      return null;
    });
  }

  // ------------------------------------------------------------ site server / hub RPC

  async listThreads(site: SiteRecord, after: string | null, limit: number, withMessages: boolean): Promise<Result<ThreadPage<HubThreadView & { messages?: MessageView[] }>>> {
    return capture(async () => {
      const key = await this.bind(site);
      const rows = this.sql
        .exec<ThreadRow>(
          "SELECT * FROM threads WHERE id > ? AND last_activity_at > ? ORDER BY id LIMIT ?",
          after ?? "",
          Date.now() - retentionMs(this.env),
          limit + 1,
        )
        .toArray();
      const has_more = rows.length > limit;
      const slice = rows.slice(0, limit);
      const threads = [];
      for (const r of slice) {
        const view: HubThreadView & { messages?: MessageView[] } = await this.hubView(key, site, r);
        if (withMessages) {
          const msgs = this.sql.exec<MessageRow>("SELECT * FROM messages WHERE thread_id = ? ORDER BY id", r.id).toArray();
          view.messages = await Promise.all(msgs.map((m) => this.messageView(key, site, m)));
        }
        threads.push(view);
      }
      return { threads, next_cursor: slice.length ? slice[slice.length - 1].id : after, has_more };
    });
  }

  async hubMessages(site: SiteRecord, threadId: string, after: string | null, limit: number): Promise<Result<MessagePage>> {
    return capture(async () => {
      const key = await this.bind(site);
      if (!this.thread(threadId)) throw new ApiError("not_found", "thread not found");
      return await this.page(key, site, threadId, after, limit);
    });
  }

  async ownerReply(site: SiteRecord, threadId: string, text: string, approvalId: string): Promise<Result<{ message: MessageView; thread: HubThreadView }>> {
    return capture(async () => {
      const key = await this.bind(site);
      const row = this.thread(threadId);
      if (!row) throw new ApiError("not_found", "thread not found");
      if (row.message_count >= MAX_MESSAGES_PER_THREAD) throw new ApiError("thread_full", "this conversation is full");
      const used = this.sql.exec("SELECT 1 FROM approvals_used WHERE approval_id = ?", approvalId).toArray();
      if (used.length) throw new ApiError("approval_reused", "approval_id was already used");
      this.sql.exec("INSERT INTO approvals_used (approval_id, at) VALUES (?, ?)", approvalId, Date.now());
      const msg = await this.insertMessage(key, site, threadId, "owner", text, null);
      this.sql.exec("UPDATE threads SET status = 'waiting' WHERE id = ?", threadId);
      const updated = this.thread(threadId) as ThreadRow;
      const message = await this.messageView(key, site, msg);
      this.broadcast(threadId, { type: "message", message });
      this.broadcast(threadId, { type: "thread", thread: await this.visitorView(key, site, updated) });
      await audit(this.env.DB, { actor: "hub", action: "reply.sent", hub_id: site.hub_id, site_id: site.site_id, target: threadId });
      await this.maybeNotify(key, site, updated);
      return { message, thread: await this.hubView(key, site, updated) };
    });
  }

  /**
   * Counts one confirmation mail against the thread's and the address's daily budget. Strict callers get
   * rate_limited past it; otherwise returns false and nothing is sent.
   */
  private async confirmationBudget(threadId: string, email: string, strict: boolean): Promise<boolean> {
    // One mailbox, however it is spelled (case, +tag, Gmail dots, NFKC look-alikes), shares one budget.
    const addr = await this.hashOf("addr", mailboxKey(email));
    // Keys carry ":d:" so the limiter's prune treats them as day windows.
    const budgets: [string, number][] = [
      [`nc:d:t:${threadId}`, CONFIRM_PER_DAY],
      [`nc:d:a:${addr}`, CONFIRM_PER_DAY],
      ["nc:d:site", CONFIRM_SITE_PER_DAY],
    ];
    try {
      for (const [k, limit] of budgets) this.limiter.peek(k, limit, DAY);
    } catch (err) {
      if (strict) throw err;
      return false;
    }
    for (const [k, limit] of budgets) this.limiter.hit(k, limit, DAY);
    return true;
  }

  /** Mints a single-use confirmation token (only its hash is kept) and mails the link to the address. */
  private async startConfirmation(
    site: SiteRecord,
    threadId: string,
    email: string,
    confirmBase: string,
    strict: boolean,
    countBudget = true,
  ): Promise<void> {
    if (countBudget && !(await this.confirmationBudget(threadId, email, strict))) return;
    const token = `fmc_${randomToken(32)}`;
    this.sql.exec(
      "INSERT INTO notify_confirm (hash, thread_id, expires_at) VALUES (?, ?, ?)",
      await sha256Hex(token),
      threadId,
      Date.now() + CONFIRM_TTL_MS,
    );
    const confirmUrl = `${confirmBase}/v1/notify/confirm?site=${encodeURIComponent(site.site_id)}&t=${encodeURIComponent(token)}`;
    try {
      await createNotifier(this.env).requestConfirmation({ to: email, siteName: site.settings.name, siteId: site.site_id, threadId, confirmUrl });
      await audit(this.env.DB, { actor: "system", action: "notify.confirm_requested", hub_id: site.hub_id, site_id: site.site_id, target: threadId });
    } catch (err) {
      console.error("[notify] confirmation failed", err instanceof Error ? err.message : "unknown");
    }
  }

  /** Counts one view of the confirm page (GET, §16) against the per-IP read limit. */
  async confirmPageView(site: SiteRecord, ipHash: string): Promise<Result<null>> {
    return capture(async () => {
      this.limiter.hit(`ip:cg:${ipHash}`, Math.min(site.settings.limits.ip_reads_per_min, CONFIRM_PAGE_PER_MIN), MINUTE);
      return null;
    });
  }

  /** The address owner opened the confirmation link (§16). Single use; expired or unknown → not_found. */
  async confirmNotify(site: SiteRecord, token: string, ipHash: string): Promise<Result<{ thread_id: string }>> {
    return capture(async () => {
      const key = await this.bind(site);
      this.writeLimits(site, ipHash);
      if (!CONFIRM_TOKEN.test(token)) throw new ApiError("not_found", "link is invalid or expired");
      const hash = await sha256Hex(token);
      const found = this.sql
        .exec<{ thread_id: string; expires_at: number }>("SELECT thread_id, expires_at FROM notify_confirm WHERE hash = ?", hash)
        .toArray()[0];
      this.sql.exec("DELETE FROM notify_confirm WHERE hash = ?", hash);
      if (!found || found.expires_at <= Date.now()) throw new ApiError("not_found", "link is invalid or expired");
      const current = this.thread(found.thread_id);
      if (!current || current.notify_email_enc === null) throw new ApiError("not_found", "link is invalid or expired");
      this.sql.exec("UPDATE threads SET notify_confirmed = 1 WHERE id = ?", found.thread_id);
      const row = this.thread(found.thread_id) as ThreadRow;
      this.broadcast(row.id, { type: "thread", thread: await this.visitorView(key, site, row) });
      await this.emit(key, site, { kind: "thread.updated", site_id: site.site_id, thread: await this.hubView(key, site, row) });
      await audit(this.env.DB, { actor: "visitor", action: "notify.confirmed", hub_id: site.hub_id, site_id: site.site_id, target: row.id });
      return { thread_id: row.id };
    });
  }

  private async maybeNotify(key: CryptoKey, site: SiteRecord, row: ThreadRow): Promise<void> {
    // Unconfirmed addresses get nothing (double opt-in, §16).
    if (!row.notify_email_enc || row.notify_confirmed !== 1 || !site.settings.notify_email) return;
    if (this.hasLiveVisitor(row.id)) return;
    const now = Date.now();
    if (row.last_notified_at && now - row.last_notified_at < NOTIFY_MIN_INTERVAL_MS) return;
    this.sql.exec("UPDATE threads SET last_notified_at = ? WHERE id = ?", now, row.id);
    try {
      const to = (await this.dec(key, site, row.id, "-", "notify_email", row.notify_email_enc)) as string;
      await createNotifier(this.env).notifyReplyArrived({ to, siteName: site.settings.name, siteId: site.site_id, threadId: row.id });
      await audit(this.env.DB, { actor: "system", action: "notify.reply_arrived", hub_id: site.hub_id, site_id: site.site_id, target: row.id });
    } catch (err) {
      console.error("[notify] failed", err instanceof Error ? err.message : "unknown");
    }
  }

  async setStatus(site: SiteRecord, threadId: string, status: ThreadStatus): Promise<Result<{ thread: HubThreadView }>> {
    return capture(async () => {
      const key = await this.bind(site);
      if (!this.thread(threadId)) throw new ApiError("not_found", "thread not found");
      this.sql.exec("UPDATE threads SET status = ? WHERE id = ?", status, threadId);
      const row = this.thread(threadId) as ThreadRow;
      this.broadcast(threadId, { type: "thread", thread: await this.visitorView(key, site, row) });
      return { thread: await this.hubView(key, site, row) };
    });
  }

  async deleteThread(site: SiteRecord, threadId: string, by: DeletedBy): Promise<Result<null>> {
    return capture(async () => {
      const key = await this.bind(site);
      if (!this.thread(threadId)) throw new ApiError("not_found", "thread not found");
      await this.deleteThreadInternal(key, site, threadId, by);
      await audit(this.env.DB, { actor: by === "site" ? "site" : "hub", action: "thread.delete", hub_id: site.hub_id, site_id: site.site_id, target: threadId });
      return null;
    });
  }

  /** selector: "sub:<sub>" or "visitor:<visitor_id>". */
  async deleteVisitor(site: SiteRecord, selector: string): Promise<Result<{ deleted_threads: number }>> {
    return capture(async () => {
      const key = await this.bind(site);
      let column: "sub_hash" | "visitor_hash";
      let hash: string;
      const sub = selector.startsWith("sub:") ? normalizeText(selector.slice(4)) : "";
      if (sub.length > 0 && [...sub].length <= 128) {
        // the same §5 normalization identity tokens get before their sub is hashed (jwt.ts)
        column = "sub_hash";
        hash = await this.hashOf("sub", sub);
      } else if (/^visitor:[A-Za-z0-9_-]{22,64}$/.test(selector)) {
        column = "visitor_hash";
        hash = await this.hashOf("v", selector.slice(8));
      } else {
        throw new ApiError("bad_request", "selector must be sub:<sub> or visitor:<visitor_id>");
      }
      const rows = this.sql.exec<{ id: string }>(`SELECT id FROM threads WHERE ${column} = ?`, hash).toArray();
      for (const r of rows) await this.deleteThreadInternal(key, site, r.id, "site");
      await audit(this.env.DB, {
        actor: "site",
        action: "visitor.delete",
        hub_id: site.hub_id,
        site_id: site.site_id,
        // No hash in the audit log: it would let anyone with the log link entries to a person.
        target: column === "sub_hash" ? "sub" : "visitor",
        meta: { deleted_threads: rows.length },
      });
      return { deleted_threads: rows.length };
    });
  }

  /** Site deletion: wipe everything in this object. */
  async purgeAll(): Promise<void> {
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.send(JSON.stringify({ type: "deleted" }));
        ws.close(4404, "gone");
      } catch {
        /* closing */
      }
    }
    await this.ctx.storage.deleteAlarm();
    await this.ctx.storage.deleteAll();
    this.dek = null;
    // Tombstone: a stale cached site record elsewhere must not be able to write here again.
    for (const stmt of SCHEMA) this.sql.exec(stmt);
    this.sql.exec("INSERT OR REPLACE INTO meta (k, v) VALUES ('deleted', '1')");
  }

  private async deleteThreadInternal(key: CryptoKey, site: SiteRecord, threadId: string, by: DeletedBy): Promise<void> {
    // Undelivered hub events about this thread go too; the hub queue drops its own copies on thread.deleted.
    this.sql.exec("DELETE FROM outbox WHERE thread_id = ?", threadId);
    this.sql.exec("DELETE FROM messages WHERE thread_id = ?", threadId);
    this.sql.exec("DELETE FROM identities WHERE thread_id = ?", threadId);
    this.sql.exec("DELETE FROM thread_tokens WHERE thread_id = ?", threadId);
    this.sql.exec("DELETE FROM notify_confirm WHERE thread_id = ?", threadId);
    this.sql.exec("DELETE FROM threads WHERE id = ?", threadId);
    for (const ws of this.ctx.getWebSockets(threadId)) {
      try {
        if ((ws.deserializeAttachment() as SocketMeta | null)?.authed) ws.send(JSON.stringify({ type: "deleted" }));
        ws.close(4404, "gone");
      } catch {
        /* closing */
      }
    }
    await this.emit(key, site, { kind: "thread.deleted", site_id: site.site_id, thread_id: threadId, by });
  }

  // ------------------------------------------------------------ retention alarm

  async alarm(): Promise<void> {
    const now = Date.now();
    const nextAuth = this.closeUnauthenticated(now);
    if (this.deleted()) return;
    const due = Number(this.sql.exec<{ v: string }>("SELECT v FROM meta WHERE k = 'retention_due'").toArray()[0]?.v ?? 0);
    if (due > now) {
      // The daily pass isn't due yet. Woken for the auth timeout, or for a hub enqueue that failed
      // (flushOutbox's retry alarm): flush the outbox now instead of waiting up to a day.
      let next = nextAuth !== null ? Math.min(nextAuth, due) : due;
      if (this.sql.exec("SELECT 1 FROM outbox LIMIT 1").toArray().length > 0) {
        const siteId = this.siteId();
        const site = siteId ? await getSiteFromDb(this.env.DB, siteId) : null;
        if (site) {
          await this.flushOutbox(site, await this.bind(site));
          if (this.sql.exec("SELECT 1 FROM outbox LIMIT 1").toArray().length > 0) next = Math.min(next, now + OUTBOX_RETRY_MS);
        }
      }
      await this.ctx.storage.setAlarm(next);
      return;
    }
    const siteId = this.siteId();
    // Read D1 directly: getSite() can refuse (rate_limited) when the per-isolate miss budget is spent,
    // and that must never be taken as "site deleted" here.
    const site = siteId ? await getSiteFromDb(this.env.DB, siteId) : null;
    if (!site) {
      // Site row is really gone from the registry: nothing here may outlive it.
      await this.ctx.storage.deleteAll();
      return;
    }
    const key = await this.bind(site);
    const cutoff = now - retentionMs(this.env);
    const expired = this.sql.exec<{ id: string }>("SELECT id FROM threads WHERE last_activity_at <= ?", cutoff).toArray();
    for (const r of expired) await this.deleteThreadInternal(key, site, r.id, "retention");
    if (expired.length) {
      await audit(this.env.DB, {
        actor: "system",
        action: "retention.purge",
        hub_id: site.hub_id,
        site_id: site.site_id,
        meta: { deleted_threads: expired.length },
      });
    }
    this.sql.exec("DELETE FROM jti_used WHERE exp < ?", Math.floor(now / 1000) - 60);
    this.sql.exec("DELETE FROM notify_confirm WHERE expires_at <= ?", now);
    this.sql.exec("DELETE FROM approvals_used WHERE at <= ?", cutoff);
    this.limiter.prune(now);
    await this.flushOutbox(site, key);
    const pending = this.sql.exec("SELECT 1 FROM outbox LIMIT 1").toArray().length > 0;
    const daily = now + DAY * 1000;
    this.sql.exec("INSERT OR REPLACE INTO meta (k, v) VALUES ('retention_due', ?)", String(pending ? now + OUTBOX_RETRY_MS : daily));
    let next = pending ? now + OUTBOX_RETRY_MS : daily;
    if (nextAuth !== null) next = Math.min(next, nextAuth);
    const current = await this.ctx.storage.getAlarm();
    if (!current || current <= now || current > next) await this.ctx.storage.setAlarm(next);
  }
}
