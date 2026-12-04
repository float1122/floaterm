// Wire shapes (PROTOCOL.md §4, §11).

export type ThreadStatus = "open" | "waiting" | "closed";
export type Author = "visitor" | "owner" | "system";

export interface ThreadView {
  id: string;
  status: ThreadStatus;
  verified: boolean;
  display_name: string | null;
  notify_email_set: boolean;
  /** True once the address owner confirmed it (§16); notices are sent only then. */
  notify_email_confirmed: boolean;
  created_at: string;
  last_activity_at: string;
  expires_at: string;
}

export interface HubThreadView extends ThreadView {
  site_id: string;
  visitor_ref: string;
  identity: { sub: string; email: string | null; name: string | null } | null;
  message_count: number;
}

export interface MessageView {
  id: string;
  thread_id: string;
  author: Author;
  text: string;
  created_at: string;
  client_msg_id: string | null;
}

export type DeletedBy = "visitor" | "site" | "hub" | "retention";

export type HubEvent =
  | { kind: "message.new"; site_id: string; thread: HubThreadView; message: MessageView }
  | { kind: "thread.updated"; site_id: string; thread: HubThreadView }
  | { kind: "thread.deleted"; site_id: string; thread_id: string; by: DeletedBy };

export interface MessagePage {
  messages: MessageView[];
  next_cursor: string | null;
  has_more: boolean;
}

export interface ThreadPage<T> {
  threads: T[];
  next_cursor: string | null;
  has_more: boolean;
}

export const THREAD_STATUSES: readonly ThreadStatus[] = ["open", "waiting", "closed"];
export const MAX_OPEN_THREADS_PER_VISITOR = 3;
export const MAX_MESSAGES_PER_THREAD = 1000;
export const MAX_TOKENS_PER_THREAD = 10;
export const DUPLICATE_WINDOW_MS = 30_000;
export const NOTIFY_MIN_INTERVAL_MS = 30 * 60_000;
export const DEFAULT_RETENTION_DAYS = 90;
export const DAY_MS = 86_400_000;

export function retentionMs(env: { RETENTION_DAYS?: string }): number {
  const n = Number(env.RETENTION_DAYS ?? DEFAULT_RETENTION_DAYS);
  const days = Number.isFinite(n) && n >= 1 && n <= 3650 ? n : DEFAULT_RETENTION_DAYS;
  return days * DAY_MS;
}
