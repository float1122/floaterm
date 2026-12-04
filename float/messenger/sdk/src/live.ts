// Live updates for one thread (PROTOCOL.md §7): WebSocket with reconnect + backoff,
// `resume` from the last seen id, and a polling fallback over §6.5.

import { MessengerError, errorFromResponse, isMessengerError } from "./errors.js";
import type { Message, MessagePage, Thread } from "./types.js";

/** Minimal WebSocket surface the SDK needs (the browser WebSocket fits it). */
export interface WebSocketLike {
  readonly readyState: number;
  send(data: string): void;
  close(code?: number, reason?: string): void;
  onopen: ((ev: unknown) => void) | null;
  onmessage: ((ev: { data: unknown }) => void) | null;
  onclose: ((ev: { code: number; reason?: string }) => void) | null;
  onerror: ((ev: unknown) => void) | null;
}

export type WebSocketCtor = new (url: string) => WebSocketLike;

export type LiveState = "connecting" | "live" | "reconnecting" | "polling" | "closed";

export interface LiveHandlers {
  /** Every new message, in order, at most once per id (also the visitor's own, from other tabs). */
  onMessage?(message: Message): void;
  /** Thread changed (status, verification, notify). */
  onThread?(thread: Thread): void;
  /** The thread was deleted (by the visitor elsewhere, the site, or the owner). The subscription stops. */
  onDeleted?(): void;
  onState?(state: LiveState): void;
  /** Fatal errors (auth, origin) stop the subscription; others are reported and retried. */
  onError?(error: MessengerError): void;
}

export interface LiveTuning {
  /** First reconnect delay; doubles per failure. Default 1000 ms. */
  backoffBaseMs?: number;
  /** Reconnect delay cap. Default 30000 ms. */
  backoffMaxMs?: number;
  /** Failed socket opens in a row before switching to polling. Default 3. */
  maxOpenFailures?: number;
  /** Polling interval. Default 4000 ms. */
  pollIntervalMs?: number;
  /** While polling, how often to try the socket again. Default 60000 ms. */
  socketRetryMs?: number;
  /** Ping interval; a missing pong by the next ping reconnects. Default 25000 ms. */
  pingIntervalMs?: number;
  /** Close a socket that has not sent `ready` after this long. Default 10000 ms. */
  readyTimeoutMs?: number;
  /** Jitter source (0..1). Default Math.random. */
  random?: () => number;
}

export interface LiveDeps {
  url: string;
  token: () => string | null;
  WebSocket: WebSocketCtor | null;
  poll: (after: string | null) => Promise<MessagePage>;
  getThread: () => Promise<Thread>;
}

/** Messages kept for de-duplication. */
const SEEN_MAX = 2000;
const CLOSE_AUTH = 4401;
// 4403 is reserved and unused (PROTOCOL.md §7): a disallowed origin is refused with HTTP 403 before
// the upgrade, so the socket just fails to open and polling then reports `origin_not_allowed`.
const CLOSE_GONE = 4404;
const CLOSE_RATE = 4429;

export class LiveSubscription {
  private stateValue: LiveState = "connecting";
  private stopped = false;
  private ws: WebSocketLike | null = null;
  private wsReady = false;
  private probing = false;
  /** Last message id seen; undefined = no baseline yet, null = replay from the start. */
  private cursor: string | null | undefined;
  private readonly seen = new Set<string>();
  private failures = 0;
  private openFailures = 0;
  private pollFailures = 0;
  private pollCount = 0;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private readyTimer: ReturnType<typeof setTimeout> | null = null;
  private pingTimer: ReturnType<typeof setInterval> | null = null;
  private pollTimer: ReturnType<typeof setTimeout> | null = null;
  private probeTimer: ReturnType<typeof setTimeout> | null = null;
  private awaitingPong = false;
  private polling = false;
  private readonly t: Required<LiveTuning>;

  constructor(
    private readonly deps: LiveDeps,
    private readonly handlers: LiveHandlers,
    after: string | null | undefined,
    tuning: LiveTuning = {},
  ) {
    this.cursor = after;
    this.t = {
      backoffBaseMs: tuning.backoffBaseMs ?? 1000,
      backoffMaxMs: tuning.backoffMaxMs ?? 30000,
      maxOpenFailures: tuning.maxOpenFailures ?? 3,
      pollIntervalMs: tuning.pollIntervalMs ?? 4000,
      socketRetryMs: tuning.socketRetryMs ?? 60000,
      pingIntervalMs: tuning.pingIntervalMs ?? 25000,
      readyTimeoutMs: tuning.readyTimeoutMs ?? 10000,
      random: tuning.random ?? Math.random,
    };
  }

  get state(): LiveState {
    return this.stateValue;
  }

  /** Id of the last message delivered. */
  get isClosed(): boolean {
    return this.stopped;
  }

  get lastSeenId(): string | null {
    return this.cursor ?? null;
  }

  /** Starts the subscription. `socket: false` skips the WebSocket and polls (§7: `features.live = false`). */
  start(socket = true): void {
    if (this.stopped) return;
    if (!socket) this.deps.WebSocket = null;
    if (this.deps.WebSocket) this.openSocket(false);
    else this.startPolling();
  }

  close(): void {
    if (this.stopped) return;
    this.stopped = true;
    this.clearSocketTimers();
    this.clearTimer("reconnectTimer");
    this.clearTimer("pollTimer");
    this.clearTimer("probeTimer");
    this.dropSocket(1000);
    this.setState("closed");
  }

  // --- socket ---

  private openSocket(probe: boolean): void {
    if (this.stopped || !this.deps.WebSocket) return;
    const token = this.deps.token();
    if (!token) {
      this.fail(new MessengerError("no_thread_token", "no stored token for this thread"));
      return;
    }
    this.probing = probe;
    this.wsReady = false;
    if (!probe) this.setState(this.failures === 0 && this.openFailures === 0 ? "connecting" : "reconnecting");
    let ws: WebSocketLike;
    try {
      ws = new this.deps.WebSocket(this.deps.url);
    } catch {
      this.onSocketClosed(null, 1006);
      return;
    }
    this.ws = ws;
    ws.onopen = () => {
      if (this.ws !== ws) return;
      this.sendFrame({ type: "auth", token });
    };
    ws.onmessage = (ev) => {
      if (this.ws !== ws) return;
      this.onFrame(ev.data);
    };
    ws.onclose = (ev) => this.onSocketClosed(ws, ev.code);
    ws.onerror = () => {
      // a close event follows
    };
    this.readyTimer = setTimeout(() => {
      if (this.ws === ws && !this.wsReady) this.dropSocket(4000, true);
    }, this.t.readyTimeoutMs);
  }

  private sendFrame(frame: Record<string, unknown>): void {
    try {
      this.ws?.send(JSON.stringify(frame));
    } catch {
      // the close handler takes over
    }
  }

  private onFrame(data: unknown): void {
    if (typeof data !== "string") return;
    let frame: unknown;
    try {
      frame = JSON.parse(data);
    } catch {
      return;
    }
    if (typeof frame !== "object" || frame === null) return;
    const f = frame as { type?: unknown; [k: string]: unknown };
    switch (f.type) {
      case "ready":
        this.onReady(f.thread, f.cursor);
        break;
      case "message":
        if (isMessage(f.message)) this.deliver(f.message);
        break;
      case "synced":
        if (typeof f.cursor === "string") this.cursor = f.cursor;
        break;
      case "thread":
        if (isThread(f.thread)) this.handlers.onThread?.(f.thread);
        break;
      case "deleted":
        this.onDeleted();
        break;
      case "error":
        this.onErrorFrame(f.error);
        break;
      case "pong":
        this.awaitingPong = false;
        break;
      default:
        // unknown frames are ignored (§2)
        break;
    }
  }

  private onReady(thread: unknown, cursor: unknown): void {
    this.wsReady = true;
    this.clearTimer("readyTimer");
    this.failures = 0;
    this.openFailures = 0;
    if (this.probing) {
      this.probing = false;
      this.stopPolling();
    }
    if (isThread(thread)) this.handlers.onThread?.(thread);
    if (this.cursor === undefined) {
      this.cursor = typeof cursor === "string" ? cursor : null;
    } else if (this.cursor !== (typeof cursor === "string" ? cursor : null)) {
      this.sendFrame({ type: "resume", after: this.cursor });
    }
    this.setState("live");
    this.awaitingPong = false;
    this.pingTimer = setInterval(() => {
      if (this.awaitingPong) {
        this.dropSocket(4000, true);
        return;
      }
      this.awaitingPong = true;
      this.sendFrame({ type: "ping" });
    }, this.t.pingIntervalMs);
  }

  private onErrorFrame(raw: unknown): void {
    // a close follows; fatal close codes are handled there
    this.handlers.onError?.(errorFromResponse(0, { error: raw }, null));
  }

  private onSocketClosed(ws: WebSocketLike | null, code: number): void {
    if (ws !== null && this.ws !== ws) return;
    const wasReady = this.wsReady;
    const wasProbe = this.probing;
    this.ws = null;
    this.wsReady = false;
    this.probing = false;
    this.clearSocketTimers();
    if (this.stopped) return;

    if (code === CLOSE_GONE) {
      this.onDeleted();
      return;
    }
    if (code === CLOSE_AUTH) {
      this.fail(new MessengerError("unauthorized", "thread token was not accepted", 401));
      return;
    }
    if (wasProbe) {
      // a probe from polling mode failed: keep polling, try again later
      this.scheduleProbe();
      return;
    }
    if (!wasReady) this.openFailures++;
    this.failures++;
    if (this.openFailures >= this.t.maxOpenFailures) {
      this.startPolling();
      return;
    }
    let delay = this.backoff(this.failures);
    if (code === CLOSE_RATE) delay = Math.max(delay, this.t.backoffMaxMs);
    this.setState("reconnecting");
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      this.openSocket(false);
    }, delay);
  }

  private dropSocket(code: number, reconnect = false): void {
    const ws = this.ws;
    if (!ws) return;
    if (reconnect) {
      // treat like a server close so the normal backoff path runs
      try {
        ws.close(code);
      } catch {
        // ignore
      }
      this.onSocketClosed(ws, 1006);
      return;
    }
    this.ws = null;
    ws.onopen = null;
    ws.onmessage = null;
    ws.onclose = null;
    ws.onerror = null;
    try {
      ws.close(code);
    } catch {
      // ignore
    }
  }

  // --- polling ---

  private startPolling(): void {
    if (this.stopped || this.polling) return;
    this.polling = true;
    this.pollFailures = 0;
    this.setState("polling");
    this.schedulePoll(0);
    this.scheduleProbe();
  }

  private stopPolling(): void {
    this.polling = false;
    this.clearTimer("pollTimer");
    this.clearTimer("probeTimer");
  }

  private scheduleProbe(): void {
    if (!this.deps.WebSocket || this.stopped || !this.polling) return;
    this.clearTimer("probeTimer");
    this.probeTimer = setTimeout(() => {
      this.probeTimer = null;
      if (this.polling && !this.ws) this.openSocket(true);
    }, this.t.socketRetryMs);
  }

  private schedulePoll(delay: number): void {
    this.clearTimer("pollTimer");
    this.pollTimer = setTimeout(() => {
      this.pollTimer = null;
      void this.pollOnce();
    }, delay);
  }

  private async pollOnce(): Promise<void> {
    if (this.stopped || !this.polling) return;
    try {
      let sawOwner = false;
      let more = true;
      let guard = 0;
      const baseline = this.cursor === undefined;
      while (more && guard++ < 20) {
        const page = await this.deps.poll(this.cursor ?? null);
        if (this.stopped || !this.polling) return;
        for (const m of page.messages) {
          if (baseline) this.seenAdd(m.id);
          else {
            if (m.author !== "visitor") sawOwner = true;
            this.deliver(m);
          }
        }
        if (page.nextCursor !== null) this.cursor = page.nextCursor;
        else if (this.cursor === undefined) this.cursor = null;
        more = page.hasMore;
      }
      this.pollCount++;
      if (sawOwner || this.pollCount % 10 === 0) {
        const thread = await this.deps.getThread();
        if (this.stopped || !this.polling) return;
        this.handlers.onThread?.(thread);
      }
      this.pollFailures = 0;
      this.schedulePoll(this.t.pollIntervalMs);
    } catch (err) {
      if (this.stopped || !this.polling) return;
      const e = isMessengerError(err) ? err : new MessengerError("network", String(err));
      if (e.code === "not_found") {
        this.onDeleted();
        return;
      }
      if (e.code === "unauthorized" || e.kind === "origin" || e.code === "invalid_site_key") {
        this.fail(e);
        return;
      }
      this.pollFailures++;
      this.handlers.onError?.(e);
      let delay = Math.max(this.t.pollIntervalMs, this.backoff(this.pollFailures));
      if (e.retryAfter !== undefined) delay = Math.max(delay, e.retryAfter * 1000);
      this.schedulePoll(delay);
    }
  }

  // --- shared ---

  private deliver(message: Message): void {
    if (this.seen.has(message.id)) return;
    this.seenAdd(message.id);
    this.cursor = message.id;
    this.handlers.onMessage?.(message);
  }

  private seenAdd(id: string): void {
    this.seen.add(id);
    if (this.seen.size > SEEN_MAX) {
      const first = this.seen.values().next();
      if (!first.done) this.seen.delete(first.value);
    }
  }

  private onDeleted(): void {
    if (this.stopped) return;
    this.handlers.onDeleted?.();
    this.close();
  }

  private fail(error: MessengerError): void {
    this.handlers.onError?.(error);
    this.close();
  }

  private backoff(n: number): number {
    const exp = Math.min(this.t.backoffMaxMs, this.t.backoffBaseMs * 2 ** Math.max(0, n - 1));
    return Math.round(exp * (0.5 + this.t.random() * 0.5));
  }

  private setState(state: LiveState): void {
    if (this.stateValue === state) return;
    this.stateValue = state;
    this.handlers.onState?.(state);
  }

  private clearSocketTimers(): void {
    this.clearTimer("readyTimer");
    if (this.pingTimer !== null) {
      clearInterval(this.pingTimer);
      this.pingTimer = null;
    }
  }

  private clearTimer(name: "reconnectTimer" | "readyTimer" | "pollTimer" | "probeTimer"): void {
    const t = this[name];
    if (t !== null) {
      clearTimeout(t);
      this[name] = null;
    }
  }
}

export function isMessage(v: unknown): v is Message {
  if (typeof v !== "object" || v === null) return false;
  const m = v as Record<string, unknown>;
  return typeof m.id === "string" && typeof m.text === "string" && typeof m.author === "string";
}

export function isThread(v: unknown): v is Thread {
  if (typeof v !== "object" || v === null) return false;
  const t = v as Record<string, unknown>;
  return typeof t.id === "string" && typeof t.status === "string";
}
