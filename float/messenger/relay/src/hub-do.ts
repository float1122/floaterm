// HubDO: one Durable Object per linked Floaterm install. Holds the hub's outbound WebSocket,
// the ordered event queue (encrypted), cumulative ack cursor and request-nonce replay cache.
import { DurableObject } from "cloudflare:workers";
import type { Env } from "./env";
import { ApiError } from "./errors";
import { deriveAesKey, keyring, kidOf, open, seal } from "./crypto";
import { audit } from "./registry";
import { hubReply, hubSetStatus } from "./hub-ops";
import { type HubEvent, DAY_MS, retentionMs } from "./types";
import { PROTOCOL_VERSION } from "./http";

interface HubSocketMeta {
  hubId: string;
  resumed: boolean;
}

type QueueRow = {
  seq: number;
  payload_enc: string;
}

/** Most rows one hub queue keeps (an object so tests can lower it). Past this the oldest rows are dropped. */
export const QUEUE_CAP = { max: 5000 };

export interface QueuedEvent {
  seq: number;
  event: HubEvent;
}

const MAX_FRAME = 70 * 1024;
const NONCE_TTL_S = 600;

export class HubDO extends DurableObject<Env> {
  private readonly sql: SqlStorage;
  private waiters: (() => void)[] = [];

  constructor(ctx: DurableObjectState, env: Env) {
    super(ctx, env);
    this.sql = ctx.storage.sql;
    this.sql.exec("CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)");
    this.sql.exec(
      "CREATE TABLE IF NOT EXISTS queue (seq INTEGER PRIMARY KEY AUTOINCREMENT, payload_enc TEXT NOT NULL, created_at INTEGER NOT NULL)",
    );
    this.sql.exec("CREATE TABLE IF NOT EXISTS nonces (nonce TEXT PRIMARY KEY, exp INTEGER NOT NULL)");
    // v2 columns: let deletion and coalescing find rows without decrypting them.
    const cols = new Set(this.sql.exec<{ name: string }>("PRAGMA table_info(queue)").toArray().map((c) => c.name));
    for (const col of ["site_id", "thread_id", "kind"]) {
      if (!cols.has(col)) this.sql.exec(`ALTER TABLE queue ADD COLUMN ${col} TEXT`);
    }
    this.sql.exec("CREATE INDEX IF NOT EXISTS queue_by_thread ON queue(site_id, thread_id)");
  }

  /** Queue payload format: "<kekId>:<sealed>", sealed with a key derived from that KEK (so rotation can't strand rows). */
  private async sealPayload(hubId: string, event: HubEvent): Promise<string> {
    const ring = await keyring(this.env);
    const key = (await deriveAesKey(ring, `fm-hub-queue|${hubId}`)) as CryptoKey;
    return `${ring.currentId}:${await seal(key, JSON.stringify(event), `${hubId}|queue`)}`;
  }

  /** Returns null when the row can't be read (unknown KEK, tampered or corrupt). */
  private async openPayload(hubId: string, payload: string, cache: Map<string, CryptoKey | null>): Promise<HubEvent | null> {
    try {
      const ring = await keyring(this.env);
      const kid = kidOf(payload);
      const sealed = kid ? payload.slice(kid.length + 1) : payload;
      const useKid = kid || ring.currentId;
      if (!cache.has(useKid)) cache.set(useKid, await deriveAesKey(ring, `fm-hub-queue|${hubId}`, useKid));
      const key = cache.get(useKid);
      if (!key) return null;
      return JSON.parse(await open(key, sealed, `${hubId}|queue`)) as HubEvent;
    } catch {
      return null;
    }
  }

  private acked(): number {
    return Number(this.sql.exec<{ v: string }>("SELECT v FROM meta WHERE k = 'acked'").toArray()[0]?.v ?? 0);
  }

  private hubId(): string | null {
    return this.sql.exec<{ v: string }>("SELECT v FROM meta WHERE k = 'hub_id'").toArray()[0]?.v ?? null;
  }

  private async ensureAlarm(): Promise<void> {
    if (!(await this.ctx.storage.getAlarm())) await this.ctx.storage.setAlarm(Date.now() + DAY_MS);
  }

  // ------------------------------------------------------------ RPC

  /** Records a signed-request nonce. Returns false if it was seen within the replay window. */
  async useNonce(nonce: string): Promise<boolean> {
    const now = Math.floor(Date.now() / 1000);
    this.sql.exec("DELETE FROM nonces WHERE exp < ?", now);
    if (this.sql.exec("SELECT 1 FROM nonces WHERE nonce = ?", nonce).toArray().length) return false;
    this.sql.exec("INSERT INTO nonces (nonce, exp) VALUES (?, ?)", nonce, now + NONCE_TTL_S);
    await this.ensureAlarm();
    return true;
  }

  async enqueue(hubId: string, event: HubEvent): Promise<number> {
    this.sql.exec("INSERT OR IGNORE INTO meta (k, v) VALUES ('hub_id', ?)", hubId);
    const payload = await this.sealPayload(hubId, event);
    const threadId = event.kind === "thread.deleted" ? event.thread_id : event.thread.id;
    // Everything below runs in one synchronous block, so live delivery is always in seq order.
    if (event.kind === "thread.deleted") {
      // Nothing about a deleted thread may linger in the queue (only the deletion notice itself).
      this.sql.exec("DELETE FROM queue WHERE site_id = ? AND thread_id = ?", event.site_id, threadId);
    } else if (event.kind === "thread.updated") {
      // Coalesce: only the newest undelivered snapshot of a thread matters.
      this.sql.exec(
        "DELETE FROM queue WHERE kind = 'thread.updated' AND site_id = ? AND thread_id = ? AND seq > ?",
        event.site_id,
        threadId,
        this.acked(),
      );
    }
    const seq = this.sql
      .exec<{ seq: number }>(
        "INSERT INTO queue (payload_enc, created_at, site_id, thread_id, kind) VALUES (?, ?, ?, ?, ?) RETURNING seq",
        payload,
        Date.now(),
        event.site_id,
        threadId,
        event.kind,
      )
      .one().seq;
    const count = this.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM queue").one().n;
    if (count > QUEUE_CAP.max) {
      const drop = count - QUEUE_CAP.max;
      this.sql.exec("DELETE FROM queue WHERE seq IN (SELECT seq FROM queue ORDER BY seq LIMIT ?)", drop);
      console.warn(`[hub] queue cap reached, dropped ${drop} oldest event(s)`);
    }
    const frame = JSON.stringify({ type: "deliver", seq, event });
    for (const ws of this.ctx.getWebSockets()) {
      if ((ws.deserializeAttachment() as HubSocketMeta | null)?.resumed) {
        try {
          ws.send(frame);
        } catch {
          /* closing */
        }
      }
    }
    const waiters = this.waiters;
    this.waiters = [];
    for (const w of waiters) w();
    await this.ensureAlarm();
    return seq;
  }

  /**
   * Up to `limit` readable events after `after`. Unreadable rows are skipped with a log line instead of
   * blocking the queue. `scanned` is the last seq looked at, readable or not.
   */
  private async readAfter(hubId: string, after: number, limit: number): Promise<{ events: QueuedEvent[]; scanned: number }> {
    const cache = new Map<string, CryptoKey | null>();
    const events: QueuedEvent[] = [];
    let scanned = after;
    while (events.length < limit) {
      const rows = this.sql
        .exec<QueueRow>("SELECT seq, payload_enc FROM queue WHERE seq > ? ORDER BY seq LIMIT ?", scanned, limit - events.length)
        .toArray();
      if (!rows.length) break;
      for (const r of rows) {
        scanned = r.seq;
        const event = await this.openPayload(hubId, r.payload_enc, cache);
        if (event) events.push({ seq: r.seq, event });
        else console.error(`[hub] skipped unreadable queue row seq=${r.seq} kid=${kidOf(r.payload_enc) || "none"}`);
      }
    }
    return { events, scanned };
  }

  async pull(hubId: string, after: number, waitSec: number): Promise<{ events: QueuedEvent[]; acked: number }> {
    this.sql.exec("INSERT OR IGNORE INTO meta (k, v) VALUES ('hub_id', ?)", hubId);
    let { events } = await this.readAfter(hubId, after, 100);
    if (!events.length && waitSec > 0) {
      await new Promise<void>((resolve) => {
        const timer = setTimeout(resolve, waitSec * 1000);
        this.waiters.push(() => {
          clearTimeout(timer);
          resolve();
        });
      });
      ({ events } = await this.readAfter(hubId, after, 100));
    }
    return { events, acked: this.acked() };
  }

  /** Site deletion: drop every queued event of that site. */
  async purgeSite(siteId: string): Promise<number> {
    const n = this.sql.exec<{ n: number }>("SELECT COUNT(*) AS n FROM queue WHERE site_id = ?", siteId).one().n;
    this.sql.exec("DELETE FROM queue WHERE site_id = ?", siteId);
    return n;
  }

  /** MASTER_KEY rotation: re-seals rows made under another KEK. Returns how many were re-sealed and how many still are old. */
  async rekeyQueue(hubId: string, batch = 500): Promise<{ rekeyed: number; remaining: number; unreadable: number }> {
    const ring = await keyring(this.env);
    const cache = new Map<string, CryptoKey | null>();
    const old = (r: QueueRow) => kidOf(r.payload_enc) !== ring.currentId;
    const rows = this.sql.exec<QueueRow>("SELECT seq, payload_enc FROM queue ORDER BY seq").toArray().filter(old);
    // Rows under a KEK that is no longer loaded can never be read again: they are reported as unreadable,
    // not as "old", so they don't hold back removing MASTER_KEY_PREVIOUS (readAfter already skips them).
    const known = rows.filter((r) => ring.keks.has(kidOf(r.payload_enc)));
    let rekeyed = 0;
    let failed = 0;
    for (const r of known.slice(0, batch)) {
      const event = await this.openPayload(hubId, r.payload_enc, cache);
      if (!event) {
        failed++;
        continue;
      }
      this.sql.exec("UPDATE queue SET payload_enc = ? WHERE seq = ?", await this.sealPayload(hubId, event), r.seq);
      rekeyed++;
    }
    return { rekeyed, remaining: known.length - rekeyed - failed, unreadable: rows.length - known.length + failed };
  }

  /** Closes the live hub socket (hub disabled or its key rotated). */
  async disconnect(code: number, reason: string): Promise<void> {
    for (const ws of this.ctx.getWebSockets()) {
      try {
        ws.close(code, reason);
      } catch {
        /* closing */
      }
    }
  }

  async ack(seq: number): Promise<number> {
    const current = this.acked();
    if (!Number.isInteger(seq) || seq <= current) return current;
    const max = this.sql.exec<{ m: number | null }>("SELECT MAX(seq) AS m FROM queue").one().m ?? current;
    const next = Math.min(seq, Math.max(max, current));
    this.sql.exec("DELETE FROM queue WHERE seq <= ?", next);
    this.sql.exec("INSERT OR REPLACE INTO meta (k, v) VALUES ('acked', ?)", String(next));
    return next;
  }

  // ------------------------------------------------------------ socket

  async fetch(req: Request): Promise<Response> {
    const hubId = req.headers.get("X-FM-Hub-Id");
    if (req.headers.get("Upgrade")?.toLowerCase() !== "websocket" || !hubId) {
      return new Response("expected websocket", { status: 426 });
    }
    this.sql.exec("INSERT OR IGNORE INTO meta (k, v) VALUES ('hub_id', ?)", hubId);
    for (const old of this.ctx.getWebSockets()) {
      try {
        old.close(4409, "replaced");
      } catch {
        /* closing */
      }
    }
    const pair = new WebSocketPair();
    this.ctx.acceptWebSocket(pair[1]);
    pair[1].serializeAttachment({ hubId, resumed: false } satisfies HubSocketMeta);
    pair[1].send(JSON.stringify({ type: "hello", hub_id: hubId, acked: this.acked(), protocol: PROTOCOL_VERSION }));
    await audit(this.env.DB, { actor: "hub", action: "hub.connect", hub_id: hubId });
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  async webSocketMessage(ws: WebSocket, raw: string | ArrayBuffer): Promise<void> {
    const meta = ws.deserializeAttachment() as HubSocketMeta;
    let f: Record<string, unknown>;
    try {
      if (typeof raw !== "string" || raw.length > MAX_FRAME) throw new Error();
      f = JSON.parse(raw);
      if (typeof f !== "object" || f === null || Array.isArray(f)) throw new Error();
    } catch {
      ws.close(4400, "bad frame");
      return;
    }
    switch (f.type) {
      case "ping":
        ws.send(JSON.stringify({ type: "pong" }));
        return;
      case "ack":
        await this.ack(Number(f.seq));
        return;
      case "resume":
        await this.replay(ws, meta, typeof f.after === "number" && f.after >= 0 ? f.after : this.acked());
        return;
      case "reply":
      case "set_status":
        ws.send(JSON.stringify(await this.request(meta.hubId, f)));
        return;
      default:
        ws.close(4400, "unknown frame");
    }
  }

  /** Sends everything after `after`, then marks the socket live — checked synchronously so nothing slips between. */
  private async replay(ws: WebSocket, meta: HubSocketMeta, after: number): Promise<void> {
    let cursor = after;
    for (;;) {
      const { events, scanned } = await this.readAfter(meta.hubId, cursor, 200);
      for (const e of events) ws.send(JSON.stringify({ type: "deliver", seq: e.seq, event: e.event }));
      cursor = scanned;
      const more = this.sql.exec("SELECT 1 FROM queue WHERE seq > ? LIMIT 1", cursor).toArray().length > 0;
      if (!more) {
        ws.serializeAttachment({ ...meta, resumed: true } satisfies HubSocketMeta);
        return;
      }
    }
  }

  private async request(hubId: string, f: Record<string, unknown>): Promise<unknown> {
    const reqId = typeof f.req_id === "string" ? f.req_id.slice(0, 64) : null;
    try {
      const siteId = String(f.site_id ?? "");
      const threadId = String(f.thread_id ?? "");
      const data =
        f.type === "reply"
          ? await hubReply(this.env, hubId, siteId, threadId, f.text, f.approval_id)
          : await hubSetStatus(this.env, hubId, siteId, threadId, f.status);
      return { type: "result", req_id: reqId, ok: true, data };
    } catch (err) {
      const e = err instanceof ApiError ? err : new ApiError("internal", "internal error");
      if (!(err instanceof ApiError)) console.error("[hub] request failed", err instanceof Error ? err.message : "unknown");
      return { type: "result", req_id: reqId, ok: false, error: e.toBody() };
    }
  }

  async webSocketClose(ws: WebSocket, code: number): Promise<void> {
    try {
      ws.close(code === 1005 ? 1000 : code, "closed");
    } catch {
      /* already closed */
    }
  }

  // ------------------------------------------------------------ retention

  async alarm(): Promise<void> {
    const now = Date.now();
    this.sql.exec("DELETE FROM queue WHERE created_at <= ?", now - retentionMs(this.env));
    this.sql.exec("DELETE FROM nonces WHERE exp < ?", Math.floor(now / 1000));
    if (this.hubId()) await this.ctx.storage.setAlarm(now + DAY_MS);
  }
}
