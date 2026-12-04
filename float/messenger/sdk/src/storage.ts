// Visitor credential storage. Only the random visitor id and the thread tokens are kept;
// nothing about the person. No cookies are ever used.

export type StorageMode = "local" | "memory";

export interface StoredThread {
  id: string;
  token: string;
}

export interface VisitorState {
  visitorId: string;
  threads: StoredThread[];
}

export interface CredentialStore {
  load(): VisitorState | null;
  save(state: VisitorState): void;
  clear(): void;
  readonly mode: StorageMode;
}

const VISITOR_RE = /^[A-Za-z0-9_-]{22,64}$/;
const THREAD_RE = /^t_\S{1,200}$/;
const TOKEN_RE = /^fmt_[A-Za-z0-9_-]{16,512}$/;
const MAX_THREADS = 10;

function parseState(raw: string | null): VisitorState | null {
  if (raw === null) return null;
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null) return null;
  const v = value as { visitorId?: unknown; threads?: unknown };
  if (typeof v.visitorId !== "string" || !VISITOR_RE.test(v.visitorId)) return null;
  const threads: StoredThread[] = [];
  if (Array.isArray(v.threads)) {
    for (const t of v.threads as unknown[]) {
      if (typeof t !== "object" || t === null) continue;
      const { id, token } = t as { id?: unknown; token?: unknown };
      if (typeof id === "string" && typeof token === "string" && THREAD_RE.test(id) && TOKEN_RE.test(token)) {
        threads.push({ id, token });
      }
    }
  }
  return { visitorId: v.visitorId, threads: threads.slice(0, MAX_THREADS) };
}

export class MemoryStore implements CredentialStore {
  readonly mode = "memory" as const;
  private state: VisitorState | null = null;
  load(): VisitorState | null {
    return this.state ? { visitorId: this.state.visitorId, threads: [...this.state.threads] } : null;
  }
  save(state: VisitorState): void {
    this.state = { visitorId: state.visitorId, threads: state.threads.slice(0, MAX_THREADS) };
  }
  clear(): void {
    this.state = null;
  }
}

/** localStorage-backed store. Falls back to memory when localStorage is unavailable (private mode, sandbox). */
export class LocalStore implements CredentialStore {
  readonly mode = "local" as const;
  private readonly fallback = new MemoryStore();
  constructor(
    private readonly key: string,
    private readonly ls: Storage | null,
  ) {}
  load(): VisitorState | null {
    if (this.ls) {
      try {
        const parsed = parseState(this.ls.getItem(this.key));
        if (parsed) return parsed;
      } catch {
        // storage blocked: use memory
      }
    }
    return this.fallback.load();
  }
  save(state: VisitorState): void {
    this.fallback.save(state);
    if (!this.ls) return;
    try {
      this.ls.setItem(this.key, JSON.stringify({ visitorId: state.visitorId, threads: state.threads.slice(0, MAX_THREADS) }));
    } catch {
      // quota or blocked: memory copy stays
    }
  }
  clear(): void {
    this.fallback.clear();
    if (!this.ls) return;
    try {
      this.ls.removeItem(this.key);
    } catch {
      // ignore
    }
  }
}

function defaultLocalStorage(): Storage | null {
  try {
    return typeof globalThis.localStorage === "undefined" ? null : globalThis.localStorage;
  } catch {
    return null;
  }
}

export function createStore(mode: StorageMode, siteId: string, ls?: Storage | null): CredentialStore {
  if (mode === "memory") return new MemoryStore();
  return new LocalStore(`floaterm-messenger:v1:${siteId}`, ls === undefined ? defaultLocalStorage() : ls);
}

/** 32 random bytes as base64url (43 chars, ≥128 bit as §3 requires). */
export function randomId(bytes = 32): string {
  const buf = new Uint8Array(bytes);
  globalThis.crypto.getRandomValues(buf);
  let bin = "";
  for (const b of buf) bin += String.fromCharCode(b);
  return btoa(bin).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}
