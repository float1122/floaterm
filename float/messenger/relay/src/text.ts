// Plain-text normalization and field validators (PROTOCOL.md §5). No HTML is ever produced here.
import { ApiError } from "./errors";

export const TEXT_MAX = 2000;
export const DISPLAY_NAME_MAX = 80;
export const EMAIL_MAX = 254;

// C0 except \t (09) and \n (0A); DEL; C1. \r is handled before this runs.
const CONTROL_CHARS = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F\u0080-\u009F]/g;
const BIDI_CONTROLS = /[‪-‮⁦-⁩]/g;
// Invisible or line-breaking format characters: ZWSP, LRM, RLM, Arabic letter mark, BOM/ZWNBSP, LS, PS.
// ZWNJ/ZWJ (U+200C/U+200D) stay: emoji sequences and Persian/Indic spelling need them.
const INVISIBLES = /[\u200B\u200E\u200F\u061C\uFEFF\u2028\u2029]/g;
const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;

export function normalizeText(input: string): string {
  return input
    .replace(LONE_SURROGATE, "�")
    .replace(/\r\n?/g, "\n")
    .replace(CONTROL_CHARS, "")
    .replace(BIDI_CONTROLS, "")
    .replace(INVISIBLES, "")
    .normalize("NFC")
    .trim();
}

export function codePointLength(s: string): number {
  let n = 0;
  for (const _ of s) n++;
  return n;
}

/** Message text: required, normalized, 1..2000 code points. */
export function parseMessageText(value: unknown): string {
  if (typeof value !== "string") throw new ApiError("invalid_text", "text must be a string");
  const text = normalizeText(value);
  if (text.length === 0) throw new ApiError("invalid_text", "text is empty");
  if (codePointLength(text) > TEXT_MAX) throw new ApiError("text_too_long", `text is over ${TEXT_MAX} characters`);
  return text;
}

/** Single-line short string (names): newlines/tabs become spaces. Returns null when absent or empty. */
export function parseShortText(value: unknown, max: number, field: string): string | null {
  if (value === undefined || value === null) return null;
  if (typeof value !== "string") throw new ApiError("bad_request", `${field} must be a string`);
  const text = normalizeText(value).replace(/[\n\t]+/g, " ");
  if (text.length === 0) return null;
  if (codePointLength(text) > max) throw new ApiError("text_too_long", `${field} is over ${max} characters`);
  return text;
}

export function parseEmail(value: unknown): string {
  if (typeof value !== "string") throw new ApiError("invalid_email");
  const v = normalizeText(value);
  if (v.length > EMAIL_MAX || !/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(v)) throw new ApiError("invalid_email");
  return v;
}

const GMAIL_DOMAINS = new Set(["gmail.com", "googlemail.com"]);

/**
 * The mailbox an address most likely reaches, for rate-limit keys only (§16): NFKC, lower case,
 * no `+tag`, and for Gmail no dots in the local part. The address that is stored and mailed is never changed.
 */
export function mailboxKey(email: string): string {
  const v = email.normalize("NFKC").toLowerCase().trim();
  const at = v.lastIndexOf("@");
  if (at <= 0) return v;
  let local = v.slice(0, at);
  let domain = v.slice(at + 1).replace(/\.+$/, "");
  const plus = local.indexOf("+");
  if (plus > 0) local = local.slice(0, plus);
  if (GMAIL_DOMAINS.has(domain)) {
    local = local.replace(/\./g, "");
    domain = "gmail.com";
  }
  return `${local}@${domain}`;
}

export function parseOptionalEmail(value: unknown): string | null {
  if (value === undefined || value === null || value === "") return null;
  return parseEmail(value);
}

const CLIENT_MSG_ID = /^[A-Za-z0-9_-]{1,64}$/;
export function parseClientMsgId(value: unknown): string | null {
  if (value === undefined || value === null) return null;
  if (typeof value !== "string" || !CLIENT_MSG_ID.test(value)) {
    throw new ApiError("bad_request", "client_msg_id must match [A-Za-z0-9_-]{1,64}");
  }
  return value;
}

const VISITOR_ID = /^[A-Za-z0-9_-]{22,64}$/;
export function parseVisitorId(value: string | null): string {
  if (!value || !VISITOR_ID.test(value)) throw new ApiError("missing_visitor", "X-FM-Visitor header is required");
  return value;
}

const APPROVAL_ID = /^[A-Za-z0-9_-]{8,64}$/;
export function parseApprovalId(value: unknown): string {
  if (typeof value !== "string" || !APPROVAL_ID.test(value)) {
    throw new ApiError("bad_request", "approval_id must match [A-Za-z0-9_-]{8,64}");
  }
  return value;
}

/** Masks an address for logs: k***@e***.invalid style. Never log the full address. */
export function maskEmail(email: string): string {
  const [local, domain = ""] = email.split("@");
  const dot = domain.lastIndexOf(".");
  const host = dot > 0 ? domain.slice(0, dot) : domain;
  const tld = dot > 0 ? domain.slice(dot) : "";
  return `${local.slice(0, 1)}***@${host.slice(0, 1)}***${tld}`;
}
