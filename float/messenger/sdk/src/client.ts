// Visitor client for a Floaterm Messenger relay (PROTOCOL.md §6–§8).

import { MessengerError, errorFromResponse, isMessengerError } from "./errors.js";
import { LiveSubscription, isMessage, isThread } from "./live.js";
import type { LiveHandlers, LiveTuning, WebSocketCtor } from "./live.js";
import { createStore, randomId } from "./storage.js";
import type { CredentialStore, StorageMode, VisitorState } from "./storage.js";
import { checkClientMsgId, checkDisplayName, checkEmail, checkMessageText, TEXT_MAX } from "./text.js";
import type { CreatedThread, Message, MessagePage, RelayMeta, SentMessage, SiteConfig, Thread } from "./types.js";

/** Returns a fresh, single-use identity token minted by the site's own server (§8), or null when logged out. */
export type IdentityProvider = () => string | null | undefined | Promise<string | null | undefined>;

export interface MessengerOptions {
  /** Public site key `fms_pk_…`. Never pass the secret key `fms_sk_…` or identity key `fms_ik_…`: the SDK refuses them. */
  site: string;
  /** Relay origin, e.g. `https://relay.example.com`. */
  baseUrl: string;
  /**
   * Identity token, or a function returning a fresh one. Tokens are single use (§8), so a function
   * is the right choice when more than one call may need one (create, identify, resume).
   */
  identityToken?: string | IdentityProvider;
  /** Where the visitor id and thread tokens live. Default "local" (localStorage, memory if blocked). */
  storage?: StorageMode;
  /** Custom fetch (tests, polyfills). Default globalThis.fetch. */
  fetch?: typeof fetch;
  /** Custom WebSocket constructor; `null` disables the socket and always polls. */
  WebSocket?: WebSocketCtor | null;
  /** Custom Storage for storage "local" (tests). */
  localStorage?: Storage | null;
  /** Live connection tuning. */
  live?: LiveTuning;
  /** Retries for idempotent requests on network errors. Default 2. */
  retries?: number;
  /** First retry delay; doubles. Default 400 ms. */
  retryDelayMs?: number;
}

export interface CreateThreadInput {
  text: string;
  clientMsgId?: string;
  displayName?: string;
  /** Opt-in reply notification address (§16). Only used when the site enables it. */
  notifyEmail?: string;
  turnstileToken?: string;
  /** Pass an identity token explicitly, `false` to skip the provider. Default: use the provider. */
  identity?: string | false;
}

export interface ListOptions {
  after?: string | null;
  /** 1–100, default 50. */
  limit?: number;
}

export interface SubscribeOptions {
  /**
   * Replay point. A message id replays everything after it, `null` replays the whole thread,
   * omitted starts from "now" (pass the last id you rendered to avoid gaps).
   */
  after?: string | null;
}

export interface Subscription {
  readonly state: LiveSubscription["state"];
  close(): void;
}

const SITE_KEY_RE = /^fms_pk_([a-z0-9]{8,32})_[A-Za-z0-9_-]+$/;
const BODY_MAX_BYTES = 16384;

interface RequestInit2 {
  method: "GET" | "POST" | "PUT" | "DELETE";
  path: string;
  query?: Record<string, string | undefined>;
  body?: Record<string, unknown>;
  threadId?: string;
  idempotent?: boolean;
}

export class Messenger {
  readonly siteKey: string;
  readonly siteId: string;
  readonly baseUrl: string;
  private readonly fetchFn: typeof fetch;
  private readonly wsCtor: WebSocketCtor | null;
  private readonly store: CredentialStore;
  private state: VisitorState;
  private identity: IdentityProvider | null;
  private readonly liveTuning: LiveTuning;
  private readonly retries: number;
  private readonly retryDelayMs: number;
  private readonly subs = new Set<LiveSubscription>();
  private configCache: Promise<SiteConfig> | null = null;
  private metaCache: Promise<RelayMeta> | null = null;

  constructor(options: MessengerOptions) {
    if (typeof options !== "object" || options === null) {
      throw new MessengerError("invalid_site_key_format", "options are required");
    }
    const site = typeof options.site === "string" ? options.site.trim() : "";
    if (site.startsWith("fms_sk_")) {
      throw new MessengerError(
        "secret_key_in_browser",
        "a secret key (fms_sk_…) must never be used in the browser; pass the public site key (fms_pk_…)",
      );
    }
    if (site.startsWith("fms_ik_")) {
      throw new MessengerError(
        "secret_key_in_browser",
        "an identity key (fms_ik_…) signs tokens on your server and must never be used in the browser; pass the public site key (fms_pk_…)",
      );
    }
    const m = SITE_KEY_RE.exec(site);
    if (!m || m[1] === undefined) {
      throw new MessengerError("invalid_site_key_format", "site must be a public site key: fms_pk_<site_id>_<random>");
    }
    this.siteKey = site;
    this.siteId = m[1];
    this.baseUrl = normalizeBaseUrl(options.baseUrl);
    const f = options.fetch ?? globalThis.fetch;
    if (typeof f !== "function") throw new MessengerError("network", "fetch is not available");
    this.fetchFn = f.bind(globalThis);
    this.wsCtor =
      options.WebSocket === undefined
        ? typeof globalThis.WebSocket === "function"
          ? (globalThis.WebSocket as unknown as WebSocketCtor)
          : null
        : options.WebSocket;
    this.store = createStore(options.storage ?? "local", this.siteId, options.localStorage);
    this.state = this.store.load() ?? { visitorId: randomId(), threads: [] };
    this.store.save(this.state);
    this.identity = toProvider(options.identityToken);
    this.liveTuning = options.live ?? {};
    this.retries = options.retries ?? 2;
    this.retryDelayMs = options.retryDelayMs ?? 400;
  }

  /** The random visitor id sent as `X-FM-Visitor` (§3). */
  get visitorId(): string {
    return this.state.visitorId;
  }

  get storageMode(): StorageMode {
    return this.store.mode;
  }

  /** Thread ids this browser holds a token for, most recently used first. */
  threadIds(): string[] {
    return this.state.threads.map((t) => t.id);
  }

  hasThread(threadId: string): boolean {
    return this.state.threads.some((t) => t.id === threadId);
  }

  /** Sets or replaces the identity source (e.g. after the visitor logs in). */
  setIdentity(identity: string | IdentityProvider | null): void {
    this.identity = toProvider(identity ?? undefined);
  }

  /** `GET /v1/meta` (§6.1), cached for the life of this client. */
  meta(refresh = false): Promise<RelayMeta> {
    if (!this.metaCache || refresh) {
      const p = this.fetchMeta();
      p.catch(() => {
        if (this.metaCache === p) this.metaCache = null;
      });
      this.metaCache = p;
    }
    return this.metaCache;
  }

  /** False when the relay says it serves no live socket (§7); polling is used then. */
  async liveSupported(): Promise<boolean> {
    try {
      const meta = await this.meta();
      return meta.features?.live !== false;
    } catch {
      // unknown: try the socket; failed opens fall back to polling anyway
      return true;
    }
  }

  private async fetchMeta(): Promise<RelayMeta> {
    const res = await this.fetchFn(`${this.baseUrl}/v1/meta`, {
      method: "GET",
      credentials: "omit",
      cache: "no-store",
      // no custom headers: keeps this a CORS "simple" request (no preflight, which needs ?site=)
    }).catch((err: unknown) => {
      throw networkError(err);
    });
    return (await this.parse(res)) as RelayMeta;
  }

  /** Public site config (§6.2), cached for the life of this client. */
  config(refresh = false): Promise<SiteConfig> {
    if (!this.configCache || refresh) {
      const p = this.request({ method: "GET", path: "/v1/site/config", idempotent: true }).then(
        (body) => body as SiteConfig,
      );
      p.catch(() => {
        if (this.configCache === p) this.configCache = null;
      });
      this.configCache = p;
    }
    return this.configCache;
  }

  /** Starts a conversation (§6.3). Stores the returned thread token. */
  async createThread(input: CreateThreadInput): Promise<CreatedThread> {
    const body: Record<string, unknown> = { text: checkMessageText(input.text, TEXT_MAX) };
    body.client_msg_id = checkClientMsgId(input.clientMsgId ?? newClientMsgId());
    if (input.displayName !== undefined && input.displayName.trim() !== "") {
      body.display_name = checkDisplayName(input.displayName);
    }
    if (input.notifyEmail !== undefined && input.notifyEmail.trim() !== "") {
      body.notify_email = checkEmail(input.notifyEmail);
    }
    if (input.turnstileToken) body.turnstile_token = input.turnstileToken;
    const identity = input.identity === false ? null : (input.identity ?? (await this.nextIdentity()));
    if (identity) body.identity = identity;
    const res = await this.request({ method: "POST", path: "/v1/threads", body });
    const r = res as { thread?: unknown; thread_token?: unknown; message?: unknown };
    if (!isThread(r.thread) || typeof r.thread_token !== "string" || !isMessage(r.message)) {
      throw new MessengerError("bad_response", "unexpected create-thread response");
    }
    this.remember(r.thread.id, r.thread_token);
    return { thread: r.thread, message: r.message };
  }

  /** `GET /v1/threads/{id}` (§6.4). */
  async getThread(threadId: string): Promise<Thread> {
    const res = (await this.request({ method: "GET", path: threadPath(threadId), threadId, idempotent: true })) as {
      thread?: unknown;
    };
    if (!isThread(res.thread)) throw new MessengerError("bad_response", "unexpected thread response");
    return res.thread;
  }

  /** One page of messages (§6.5). Pass `nextCursor` as `after` for the next page. */
  async list(threadId: string, options: ListOptions = {}): Promise<MessagePage> {
    const limit = options.limit ?? 50;
    if (!Number.isInteger(limit) || limit < 1 || limit > 100) {
      throw new MessengerError("bad_request", "limit must be an integer 1–100");
    }
    const res = (await this.request({
      method: "GET",
      path: `${threadPath(threadId)}/messages`,
      query: { after: options.after ?? undefined, limit: String(limit) },
      threadId,
      idempotent: true,
    })) as { messages?: unknown; next_cursor?: unknown; has_more?: unknown };
    if (!Array.isArray(res.messages)) throw new MessengerError("bad_response", "unexpected messages response");
    return {
      messages: (res.messages as unknown[]).filter(isMessage),
      nextCursor: typeof res.next_cursor === "string" ? res.next_cursor : null,
      hasMore: res.has_more === true,
    };
  }

  /** Every message after `after` (whole thread by default), following pages. */
  async history(threadId: string, options: { after?: string | null; maxPages?: number } = {}): Promise<Message[]> {
    const out: Message[] = [];
    let after = options.after ?? null;
    const maxPages = options.maxPages ?? 20;
    for (let i = 0; i < maxPages; i++) {
      const page = await this.list(threadId, { after, limit: 100 });
      out.push(...page.messages);
      if (!page.hasMore || page.nextCursor === null || page.nextCursor === after) break;
      after = page.nextCursor;
    }
    return out;
  }

  /** Sends a visitor message (§6.6). A client_msg_id makes retries safe; one is generated if omitted. */
  async send(threadId: string, text: string, options: { clientMsgId?: string } = {}): Promise<SentMessage> {
    const clean = checkMessageText(text, TEXT_MAX);
    const clientMsgId = checkClientMsgId(options.clientMsgId ?? newClientMsgId());
    const res = (await this.request({
      method: "POST",
      path: `${threadPath(threadId)}/messages`,
      body: { text: clean, client_msg_id: clientMsgId },
      threadId,
      idempotent: true, // safe: same client_msg_id is de-duplicated by the relay
    })) as { message?: unknown; thread?: unknown };
    if (!isMessage(res.message)) throw new MessengerError("bad_response", "unexpected send response");
    this.touch(threadId);
    return { message: res.message, thread: isThread(res.thread) ? res.thread : null };
  }

  /** Binds a verified identity to a thread (§6.7). */
  async identify(threadId: string, token?: string): Promise<Thread> {
    const identity = token ?? (await this.nextIdentity());
    if (!identity) throw new MessengerError("no_identity", "no identity token available");
    const res = (await this.request({
      method: "POST",
      path: `${threadPath(threadId)}/identify`,
      body: { identity },
      threadId,
    })) as { thread?: unknown };
    if (!isThread(res.thread)) throw new MessengerError("bad_response", "unexpected identify response");
    return res.thread;
  }

  /** Cross-device history for a logged-in visitor (§6.8). Stores the new tokens; newest activity first. */
  async resume(token?: string): Promise<Thread[]> {
    const identity = token ?? (await this.nextIdentity());
    if (!identity) throw new MessengerError("no_identity", "no identity token available");
    const res = (await this.request({ method: "POST", path: "/v1/identity/resume", body: { identity } })) as {
      threads?: unknown;
    };
    if (!Array.isArray(res.threads)) throw new MessengerError("bad_response", "unexpected resume response");
    const threads: Thread[] = [];
    for (const item of res.threads as unknown[]) {
      if (typeof item !== "object" || item === null) continue;
      const it = item as { thread?: unknown; thread_token?: unknown };
      if (isThread(it.thread) && typeof it.thread_token === "string") {
        threads.push(it.thread);
      }
    }
    // remember in reverse so the newest ends up first
    for (const item of [...(res.threads as unknown[])].reverse()) {
      const it = item as { thread?: unknown; thread_token?: unknown };
      if (isThread(it.thread) && typeof it.thread_token === "string") this.remember(it.thread.id, it.thread_token);
    }
    return threads;
  }

  /** Turns reply notification on (§6.9, §16). The relay sends only "you have a reply", never message text. */
  async setNotifyEmail(threadId: string, email: string): Promise<Thread> {
    const res = (await this.request({
      method: "PUT",
      path: `${threadPath(threadId)}/notify`,
      body: { email: checkEmail(email) },
      threadId,
    })) as { thread?: unknown };
    if (!isThread(res.thread)) throw new MessengerError("bad_response", "unexpected notify response");
    return res.thread;
  }

  /** Turns reply notification off and erases the stored address (§6.9). */
  async clearNotifyEmail(threadId: string): Promise<Thread> {
    const res = (await this.request({
      method: "DELETE",
      path: `${threadPath(threadId)}/notify`,
      threadId,
      idempotent: true,
    })) as { thread?: unknown };
    if (!isThread(res.thread)) throw new MessengerError("bad_response", "unexpected notify response");
    return res.thread;
  }

  /** Hard-deletes the conversation on the relay (§6.10) and forgets its token. */
  async deleteThread(threadId: string): Promise<void> {
    try {
      await this.request({ method: "DELETE", path: threadPath(threadId), threadId, idempotent: true });
    } catch (err) {
      if (!isMessengerError(err, "not_found")) throw err;
    }
    this.forgetThread(threadId);
  }

  /** Live updates for a thread (§7), falling back to polling (§6.5). */
  subscribe(threadId: string, handlers: LiveHandlers, options: SubscribeOptions = {}): Subscription {
    const url = `${this.baseUrl.replace(/^http/, "ws")}${threadPath(threadId)}/live?site=${encodeURIComponent(this.siteKey)}`;
    const sub = new LiveSubscription(
      {
        url,
        token: () => this.tokenFor(threadId),
        WebSocket: this.wsCtor,
        poll: (after) => this.list(threadId, { after, limit: 100 }),
        getThread: () => this.getThread(threadId),
      },
      {
        ...handlers,
        onState: (s) => {
          if (s === "closed") this.subs.delete(sub);
          handlers.onState?.(s);
        },
        onDeleted: () => {
          this.forgetThread(threadId);
          handlers.onDeleted?.();
        },
      },
      options.after,
      this.liveTuning,
    );
    this.subs.add(sub);
    if (this.wsCtor === null) sub.start(false);
    else
      void this.liveSupported().then((live) => {
        if (!sub.isClosed) sub.start(live);
      });
    return {
      get state() {
        return sub.state;
      },
      close: () => sub.close(),
    };
  }

  /** Forgets one thread token locally (does not delete anything on the relay). */
  forgetThread(threadId: string): void {
    this.refresh();
    const next = this.state.threads.filter((t) => t.id !== threadId);
    if (next.length === this.state.threads.length) return;
    this.state = { visitorId: this.state.visitorId, threads: next };
    this.store.save(this.state);
  }

  /** Clears everything this SDK stored and starts over with a new visitor id. */
  reset(): void {
    this.destroy();
    this.store.clear();
    this.state = { visitorId: randomId(), threads: [] };
    this.store.save(this.state);
  }

  /** Closes all live subscriptions. */
  destroy(): void {
    for (const s of [...this.subs]) s.close();
    this.subs.clear();
  }

  // --- internals ---

  /** Re-reads stored state so a save never overwrites what another tab (same storage) saved meanwhile. */
  private refresh(): void {
    const disk = this.store.load();
    if (disk) this.state = disk;
  }

  private tokenFor(threadId: string): string | null {
    if (!this.state.threads.some((t) => t.id === threadId)) this.refresh();
    return this.state.threads.find((t) => t.id === threadId)?.token ?? null;
  }

  private remember(threadId: string, token: string): void {
    this.refresh();
    const rest = this.state.threads.filter((t) => t.id !== threadId);
    this.state = { visitorId: this.state.visitorId, threads: [{ id: threadId, token }, ...rest].slice(0, 10) };
    this.store.save(this.state);
  }

  private touch(threadId: string): void {
    this.refresh();
    const t = this.state.threads.find((x) => x.id === threadId);
    if (t && this.state.threads[0]?.id !== threadId) this.remember(threadId, t.token);
  }

  private async nextIdentity(): Promise<string | null> {
    if (!this.identity) return null;
    const token = await this.identity();
    return typeof token === "string" && token !== "" ? token : null;
  }

  private async request(init: RequestInit2): Promise<unknown> {
    const url = new URL(this.baseUrl + init.path);
    url.searchParams.set("site", this.siteKey);
    for (const [k, v] of Object.entries(init.query ?? {})) if (v !== undefined) url.searchParams.set(k, v);

    const headers: Record<string, string> = { "FM-Protocol": "1", "X-FM-Visitor": this.state.visitorId };
    if (init.threadId !== undefined) {
      const token = this.tokenFor(init.threadId);
      if (!token) throw new MessengerError("no_thread_token", "no stored token for this thread");
      headers.Authorization = `Bearer ${token}`;
    }
    let payload: string | undefined;
    if (init.body !== undefined) {
      payload = JSON.stringify(init.body);
      if (new TextEncoder().encode(payload).length > BODY_MAX_BYTES) {
        throw new MessengerError("payload_too_large", "request body is over 16 KiB");
      }
      headers["Content-Type"] = "application/json";
    }

    const attempts = init.idempotent ? this.retries + 1 : 1;
    let lastErr: MessengerError | null = null;
    for (let i = 0; i < attempts; i++) {
      if (i > 0) await delay(this.retryDelayMs * 2 ** (i - 1));
      let res: Response;
      try {
        res = await this.fetchFn(url.toString(), {
          method: init.method,
          headers,
          body: payload,
          credentials: "omit",
          cache: "no-store",
          mode: "cors",
          referrerPolicy: "no-referrer",
        });
      } catch (err) {
        lastErr = networkError(err);
        continue;
      }
      try {
        return await this.parse(res);
      } catch (err) {
        if (isMessengerError(err) && init.threadId !== undefined && err.fromRelay && (err.code === "not_found" || err.code === "unauthorized")) {
          // expired, deleted or revoked: the stored token is useless now
          this.forgetThread(init.threadId);
        }
        if (isMessengerError(err) && err.status >= 500 && i + 1 < attempts) {
          lastErr = err;
          continue;
        }
        throw err;
      }
    }
    throw lastErr ?? new MessengerError("network", "request failed");
  }

  private async parse(res: Response): Promise<unknown> {
    if (res.status === 204) return null;
    let body: unknown = null;
    const text = await res.text().catch(() => "");
    if (text !== "") {
      try {
        body = JSON.parse(text);
      } catch {
        body = null;
      }
    }
    if (!res.ok) throw errorFromResponse(res.status, body, res.headers.get("Retry-After"));
    if (typeof body !== "object" || body === null) {
      throw new MessengerError("bad_response", "relay answered with a non-JSON body", res.status);
    }
    return body;
  }
}

/** Creates a client. Throws `secret_key_in_browser` if given a secret or identity key. */
export function init(options: MessengerOptions): Messenger {
  return new Messenger(options);
}

function toProvider(value: string | IdentityProvider | undefined): IdentityProvider | null {
  if (value === undefined) return null;
  if (typeof value === "function") return value;
  if (typeof value === "string") {
    // a fixed token is single use: hand it out once
    let token: string | null = value;
    return () => {
      const t = token;
      token = null;
      return t;
    };
  }
  return null;
}

function normalizeBaseUrl(value: string): string {
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    throw new MessengerError("invalid_site_key_format", "baseUrl must be an absolute http(s) URL");
  }
  const local = url.hostname === "localhost" || url.hostname === "127.0.0.1" || url.hostname === "[::1]";
  if (url.protocol !== "https:" && !(url.protocol === "http:" && local)) {
    throw new MessengerError("invalid_site_key_format", "baseUrl must use https (http only for localhost)");
  }
  if (url.search !== "" || url.hash !== "") {
    throw new MessengerError("invalid_site_key_format", "baseUrl must not carry a query or fragment");
  }
  // §2: {base} = origin + optional path prefix, no trailing slash; routes are appended as strings
  return `${url.origin}${url.pathname.replace(/\/$/, "")}`;
}

function threadPath(threadId: string): string {
  if (typeof threadId !== "string" || !threadId.startsWith("t_")) {
    throw new MessengerError("bad_request", "thread id must start with t_");
  }
  return `/v1/threads/${encodeURIComponent(threadId)}`;
}

function newClientMsgId(): string {
  return `c-${randomId(12)}`;
}

function networkError(err: unknown): MessengerError {
  const msg = err instanceof Error ? err.message : String(err);
  return new MessengerError("network", `network error: ${msg}`);
}

function delay(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}
