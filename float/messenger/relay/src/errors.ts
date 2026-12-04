// Protocol error codes (PROTOCOL.md §12) and a serializable error shape that can cross DO RPC.

export const ERROR_STATUS = {
  bad_request: 400,
  invalid_json: 400,
  invalid_text: 400,
  text_too_long: 400,
  invalid_email: 400,
  bad_cursor: 400,
  missing_visitor: 400,
  missing_site: 400,
  attachments_disabled: 400,
  unsupported_version: 400,
  unauthorized: 401,
  invalid_site_key: 401,
  identity_invalid: 401,
  identity_expired: 401,
  identity_replayed: 401,
  stale_request: 401,
  replayed_request: 401,
  bad_signature: 401,
  origin_required: 403,
  origin_not_allowed: 403,
  origin_forbidden: 403,
  turnstile_failed: 403,
  notify_disabled: 403,
  not_found: 404,
  method_not_allowed: 405,
  duplicate_message: 409,
  approval_reused: 409,
  identity_conflict: 409,
  thread_full: 409,
  link_code_used: 409,
  payload_too_large: 413,
  unsupported_media_type: 415,
  rate_limited: 429,
  thread_limit: 429,
  internal: 500,
  misconfigured: 503,
} as const;

export type ErrorCode = keyof typeof ERROR_STATUS;

export interface ErrorBody {
  code: ErrorCode;
  message: string;
  retry_after?: number;
}

export class ApiError extends Error {
  readonly code: ErrorCode;
  readonly retryAfter?: number;

  constructor(code: ErrorCode, message?: string, retryAfter?: number) {
    super(message ?? code);
    this.code = code;
    this.retryAfter = retryAfter;
  }

  get status(): number {
    return ERROR_STATUS[this.code];
  }

  toBody(): ErrorBody {
    const body: ErrorBody = { code: this.code, message: this.message };
    if (this.retryAfter !== undefined) body.retry_after = this.retryAfter;
    return body;
  }
}

/** DO RPC results: errors are returned as data because thrown classes do not survive RPC. */
export type Result<T> = { ok: true; data: T } | { ok: false; error: ErrorBody };

export function ok<T>(data: T): Result<T> {
  return { ok: true, data };
}

export async function capture<T>(fn: () => Promise<T>): Promise<Result<T>> {
  try {
    return ok(await fn());
  } catch (err) {
    if (err instanceof ApiError) return { ok: false, error: err.toBody() };
    throw err;
  }
}

export function unwrap<T>(result: Result<T>): T {
  if (result.ok) return result.data;
  throw new ApiError(result.error.code, result.error.message, result.error.retry_after);
}
