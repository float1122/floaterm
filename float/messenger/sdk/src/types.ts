// Wire types of the visitor surface (PROTOCOL.md §4, §6, §7).

export type ThreadStatus = "open" | "waiting" | "closed";

/** Thread, visitor view (§4.1). */
export interface Thread {
  id: string;
  status: ThreadStatus;
  verified: boolean;
  display_name: string | null;
  notify_email_set: boolean;
  /** The address owner confirmed it (§16); reply emails go out only when true. */
  notify_email_confirmed: boolean;
  created_at: string;
  last_activity_at: string;
  expires_at: string;
}

/** Known authors. Clients must tolerate unknown values (§2), so the type stays open. */
export type MessageAuthor = "visitor" | "owner" | "system" | (string & {});

/** Message (§4.2). `text` is plain text: render it as text, never as HTML. */
export interface Message {
  id: string;
  thread_id: string;
  author: MessageAuthor;
  text: string;
  created_at: string;
  client_msg_id: string | null;
}

/** Public site config (§4.4). */
export interface SiteConfig {
  site_id: string;
  name: string;
  greeting: string | null;
  reply_time_text: string | null;
  policy_url: string | null;
  theme: { accent?: string | null };
  turnstile_site_key: string | null;
  notify_email: boolean;
  limits: { text_max: number };
}

/** `GET /v1/meta` (§6.1). */
export interface RelayMeta {
  protocol: string;
  implementation: string;
  features: Record<string, boolean>;
  limits: {
    text_max: number;
    display_name_max: number;
    body_max_bytes: number;
    messages_per_thread_max: number;
  };
}

export interface MessagePage {
  messages: Message[];
  /** Pass as `after` to get the next page (§6.5). */
  nextCursor: string | null;
  hasMore: boolean;
}

export interface CreatedThread {
  thread: Thread;
  message: Message;
}

export interface SentMessage {
  thread: Thread | null;
  message: Message;
}

export interface ResumedThread {
  thread: Thread;
}
