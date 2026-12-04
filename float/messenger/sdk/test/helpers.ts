// Test doubles: a scripted fetch and a controllable WebSocket.

import type { WebSocketCtor, WebSocketLike } from "../src/live.js";
import type { Message, Thread } from "../src/types.js";

export const SITE = "fms_pk_abcd2345efgh_Zx9yW8vU7tS6";
export const BASE = "https://relay.example.com";

export interface Call {
  method: string;
  url: URL;
  headers: Record<string, string>;
  body: unknown;
  init: RequestInit;
}

export type Responder = (call: Call) => Response | Promise<Response>;

export function json(status: number, body: unknown, headers: Record<string, string> = {}): Response {
  return new Response(status === 204 ? null : JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...headers },
  });
}

export function apiError(status: number, code: string, extra: Record<string, unknown> = {}, headers: Record<string, string> = {}): Response {
  return json(status, { error: { code, message: code, ...extra } }, headers);
}

export function mockFetch(responder: Responder): { fetch: typeof fetch; calls: Call[] } {
  const calls: Call[] = [];
  const f = async (input: RequestInfo | URL, init: RequestInit = {}): Promise<Response> => {
    const url = new URL(typeof input === "string" ? input : input instanceof URL ? input.href : input.url);
    const headers: Record<string, string> = {};
    for (const [k, v] of Object.entries((init.headers ?? {}) as Record<string, string>)) headers[k.toLowerCase()] = v;
    const body = typeof init.body === "string" ? (JSON.parse(init.body) as unknown) : undefined;
    const call: Call = { method: init.method ?? "GET", url, headers, body, init };
    calls.push(call);
    return responder(call);
  };
  return { fetch: f as typeof fetch, calls };
}

export function thread(id = "t_1", patch: Partial<Thread> = {}): Thread {
  return {
    id,
    status: "open",
    verified: false,
    display_name: null,
    notify_email_set: false,
    notify_email_confirmed: false,
    created_at: "2026-12-04T09:00:00.000Z",
    last_activity_at: "2026-12-04T09:00:00.000Z",
    expires_at: "2027-03-04T09:00:00.000Z",
    ...patch,
  };
}

export function message(id: string, author = "visitor", text = `text ${id}`, threadId = "t_1"): Message {
  return { id, thread_id: threadId, author, text, created_at: "2026-12-04T09:00:00.000Z", client_msg_id: null };
}

export const TOKEN = "fmt_" + "A".repeat(43);

export function memStorage(): Storage {
  const map = new Map<string, string>();
  return {
    get length() {
      return map.size;
    },
    clear: () => map.clear(),
    getItem: (k: string) => map.get(k) ?? null,
    key: (i: number) => [...map.keys()][i] ?? null,
    removeItem: (k: string) => void map.delete(k),
    setItem: (k: string, v: string) => void map.set(k, String(v)),
  };
}

export class FakeSocket implements WebSocketLike {
  static instances: FakeSocket[] = [];
  readyState = 0;
  sent: Array<Record<string, unknown>> = [];
  closedWith: number | undefined;
  onopen: ((ev: unknown) => void) | null = null;
  onmessage: ((ev: { data: unknown }) => void) | null = null;
  onclose: ((ev: { code: number; reason?: string }) => void) | null = null;
  onerror: ((ev: unknown) => void) | null = null;
  constructor(readonly url: string) {
    FakeSocket.instances.push(this);
  }
  send(data: string): void {
    this.sent.push(JSON.parse(data) as Record<string, unknown>);
  }
  close(code?: number): void {
    this.closedWith = code ?? 1000;
    this.readyState = 3;
  }
  // server side helpers
  open(): void {
    this.readyState = 1;
    this.onopen?.({});
  }
  push(frame: Record<string, unknown>): void {
    this.onmessage?.({ data: JSON.stringify(frame) });
  }
  serverClose(code: number): void {
    this.readyState = 3;
    this.onclose?.({ code });
  }
  static reset(): void {
    FakeSocket.instances = [];
  }
  static last(): FakeSocket {
    const s = FakeSocket.instances[FakeSocket.instances.length - 1];
    if (!s) throw new Error("no socket");
    return s;
  }
}

export const FakeSocketCtor: WebSocketCtor = FakeSocket;
