// Typed errors mapped from PROTOCOL.md §12, plus client-side codes.

/** Error codes a relay can return (§12). New codes may appear within v1 (§18). */
export const PROTOCOL_ERROR_CODES = [
  "bad_request",
  "invalid_json",
  "invalid_text",
  "text_too_long",
  "invalid_email",
  "bad_cursor",
  "missing_visitor",
  "missing_site",
  "attachments_disabled",
  "unsupported_version",
  "unauthorized",
  "invalid_site_key",
  "identity_invalid",
  "identity_expired",
  "identity_replayed",
  "stale_request",
  "replayed_request",
  "bad_signature",
  "origin_required",
  "origin_not_allowed",
  "origin_forbidden",
  "turnstile_failed",
  "notify_disabled",
  "not_found",
  "method_not_allowed",
  "duplicate_message",
  "approval_reused",
  "identity_conflict",
  "thread_full",
  "link_code_used",
  "payload_too_large",
  "unsupported_media_type",
  "rate_limited",
  "thread_limit",
  "internal",
  "misconfigured",
] as const;

export type ProtocolErrorCode = (typeof PROTOCOL_ERROR_CODES)[number];

/** Raised by the SDK itself, before or instead of a relay answer. */
export type ClientErrorCode =
  | "network" // fetch failed (offline, DNS, CORS rejection)
  | "bad_response" // relay answered something that is not protocol JSON
  | "secret_key_in_browser" // a fms_sk_ or fms_ik_ key was passed to the browser SDK
  | "invalid_site_key_format"
  | "no_thread_token" // no stored credential for this thread
  | "no_identity" // identify/resume called without a token or provider
  | "unknown"; // an error code this SDK version does not know

export type MessengerErrorCode = ProtocolErrorCode | ClientErrorCode;

export type ErrorKind =
  | "validation"
  | "auth"
  | "identity"
  | "origin"
  | "not_found"
  | "conflict"
  | "rate_limit"
  | "server"
  | "network"
  | "config";

const KIND: Record<MessengerErrorCode, ErrorKind> = {
  bad_request: "validation",
  invalid_json: "validation",
  invalid_text: "validation",
  text_too_long: "validation",
  invalid_email: "validation",
  bad_cursor: "validation",
  missing_visitor: "validation",
  missing_site: "validation",
  attachments_disabled: "validation",
  unsupported_version: "validation",
  payload_too_large: "validation",
  unsupported_media_type: "validation",
  unauthorized: "auth",
  invalid_site_key: "auth",
  stale_request: "auth",
  replayed_request: "auth",
  bad_signature: "auth",
  identity_invalid: "identity",
  identity_expired: "identity",
  identity_replayed: "identity",
  identity_conflict: "identity",
  origin_required: "origin",
  origin_not_allowed: "origin",
  origin_forbidden: "origin",
  turnstile_failed: "auth",
  notify_disabled: "config",
  not_found: "not_found",
  method_not_allowed: "validation",
  duplicate_message: "conflict",
  approval_reused: "conflict",
  thread_full: "conflict",
  link_code_used: "conflict",
  rate_limited: "rate_limit",
  thread_limit: "rate_limit",
  internal: "server",
  misconfigured: "server",
  network: "network",
  bad_response: "server",
  secret_key_in_browser: "config",
  invalid_site_key_format: "config",
  no_thread_token: "auth",
  no_identity: "identity",
  unknown: "server",
};

export class MessengerError extends Error {
  readonly code: MessengerErrorCode;
  /** The raw code sent by the relay (differs from `code` only when `code` is "unknown"). */
  readonly rawCode: string;
  readonly status: number;
  readonly kind: ErrorKind;
  /** Seconds to wait before retrying (429 answers, §12). */
  readonly retryAfter: number | undefined;
  /** True when the code came from a protocol error body, not guessed from the HTTP status (a proxy page). */
  readonly fromRelay: boolean;

  constructor(code: MessengerErrorCode, message: string, status = 0, retryAfter?: number, rawCode?: string, fromRelay = false) {
    super(message);
    this.name = "MessengerError";
    this.code = code;
    this.rawCode = rawCode ?? code;
    this.status = status;
    this.kind = KIND[code];
    this.retryAfter = retryAfter;
    this.fromRelay = fromRelay;
  }

  /** True for errors where trying the same request later can succeed. */
  get retryable(): boolean {
    return this.kind === "network" || this.kind === "rate_limit" || this.status >= 500;
  }
}

export function isMessengerError(value: unknown, code?: MessengerErrorCode): value is MessengerError {
  return value instanceof MessengerError && (code === undefined || value.code === code);
}

function isProtocolCode(code: string): code is ProtocolErrorCode {
  return (PROTOCOL_ERROR_CODES as readonly string[]).includes(code);
}

/** Fallback when the body carries no usable code. */
function codeForStatus(status: number): MessengerErrorCode {
  if (status === 400) return "bad_request";
  if (status === 401) return "unauthorized";
  if (status === 403) return "origin_not_allowed";
  if (status === 404) return "not_found";
  if (status === 405) return "method_not_allowed";
  if (status === 413) return "payload_too_large";
  if (status === 415) return "unsupported_media_type";
  if (status === 429) return "rate_limited";
  if (status >= 500) return "internal";
  return "unknown";
}

function parseRetryAfter(header: string | null): number | undefined {
  if (header === null) return undefined;
  const n = Number(header);
  return Number.isFinite(n) && n >= 0 ? n : undefined;
}

/** Builds a MessengerError from a non-2xx response body (already parsed, may be anything). */
export function errorFromResponse(status: number, body: unknown, retryAfterHeader: string | null): MessengerError {
  let rawCode = "";
  let message = `HTTP ${status}`;
  let retryAfter = parseRetryAfter(retryAfterHeader);
  if (typeof body === "object" && body !== null && "error" in body) {
    const err = (body as { error: unknown }).error;
    if (typeof err === "object" && err !== null) {
      const e = err as { code?: unknown; message?: unknown; retry_after?: unknown };
      if (typeof e.code === "string") rawCode = e.code;
      if (typeof e.message === "string" && e.message !== "") message = e.message;
      if (typeof e.retry_after === "number" && e.retry_after >= 0) retryAfter = e.retry_after;
    }
  }
  let code: MessengerErrorCode;
  if (rawCode === "") code = codeForStatus(status);
  else if (isProtocolCode(rawCode)) code = rawCode;
  else code = "unknown";
  return new MessengerError(code, message, status, retryAfter, rawCode === "" ? code : rawCode, rawCode !== "");
}
