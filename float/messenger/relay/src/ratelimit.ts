// Fixed-window counters in Durable Object SQLite storage (PROTOCOL.md §13).
import { ApiError } from "./errors";

export const MINUTE = 60;
export const DAY = 86_400;

export class RateLimiter {
  constructor(private readonly sql: SqlStorage) {
    sql.exec("CREATE TABLE IF NOT EXISTS rl (key TEXT PRIMARY KEY, win INTEGER NOT NULL, count INTEGER NOT NULL)");
  }

  /** Counts one hit; throws rate_limited (429) once `limit` hits happened in the current window. */
  hit(key: string, limit: number, windowSec: number, code: "rate_limited" | "thread_limit" = "rate_limited", now = Date.now()): void {
    const win = Math.floor(now / 1000 / windowSec);
    const row = this.sql.exec<{ win: number; count: number }>("SELECT win, count FROM rl WHERE key = ?", key).toArray()[0];
    const count = row && row.win === win ? row.count : 0;
    if (count >= limit) {
      const retry = Math.max(1, (win + 1) * windowSec - Math.floor(now / 1000));
      throw new ApiError(code, "too many requests, slow down", retry);
    }
    this.sql.exec(
      "INSERT INTO rl (key, win, count) VALUES (?, ?, ?) ON CONFLICT(key) DO UPDATE SET win = excluded.win, count = excluded.count",
      key,
      win,
      count + 1,
    );
  }

  /** Checks without counting (used to test a limit before doing work that might fail validation). */
  peek(key: string, limit: number, windowSec: number, now = Date.now()): void {
    const win = Math.floor(now / 1000 / windowSec);
    const row = this.sql.exec<{ win: number; count: number }>("SELECT win, count FROM rl WHERE key = ?", key).toArray()[0];
    if (row && row.win === win && row.count >= limit) {
      throw new ApiError("rate_limited", "too many requests, slow down", Math.max(1, (win + 1) * windowSec - Math.floor(now / 1000)));
    }
  }

  /** Drops counters whose window ended more than two days ago (IP hashes live ≤ 48 h). */
  prune(now = Date.now()): void {
    const rows = this.sql.exec<{ key: string; win: number }>("SELECT key, win FROM rl").toArray();
    for (const r of rows) {
      const windowSec = r.key.includes(":d:") ? DAY : MINUTE;
      if ((r.win + 1) * windowSec * 1000 < now - 2 * DAY * 1000) this.sql.exec("DELETE FROM rl WHERE key = ?", r.key);
    }
  }
}
