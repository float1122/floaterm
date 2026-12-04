// Client-side text rules (PROTOCOL.md §5) and limits (§13). The relay normalizes again;
// these checks only let the UI fail fast with the same codes.

import { MessengerError } from "./errors.js";

export const TEXT_MAX = 2000;
export const DISPLAY_NAME_MAX = 80;
export const EMAIL_MAX = 254;
export const CLIENT_MSG_ID_RE = /^[A-Za-z0-9_-]{1,64}$/;

// Lone surrogates: a high surrogate not followed by a low one, or a low one not preceded by a high one.
const LONE_SURROGATE = /[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g;
const CONTROLS = /[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F]/g;
const BIDI = /[‪-‮⁦-⁩]/g;

/** Applies §5 steps 1–6 in order. */
export function normalizeText(input: string): string {
  return input
    .replace(LONE_SURROGATE, "�")
    .replace(/\r\n?/g, "\n")
    .replace(CONTROLS, "")
    .replace(BIDI, "")
    .normalize("NFC")
    .trim();
}

/** Number of Unicode code points (what §5 counts), not UTF-16 units. */
export function codePointLength(text: string): number {
  let n = 0;
  for (const _ of text) n++;
  return n;
}

/** Normalizes a message text and enforces §5/§13; throws invalid_text / text_too_long. */
export function checkMessageText(input: string, max = TEXT_MAX): string {
  if (typeof input !== "string") throw new MessengerError("invalid_text", "text must be a string");
  const text = normalizeText(input);
  if (text === "") throw new MessengerError("invalid_text", "text is empty");
  if (codePointLength(text) > max) {
    throw new MessengerError("text_too_long", `text is longer than ${max} characters`);
  }
  return text;
}

/** Normalizes a display name (§5: newlines and tabs become spaces, 80 code points). */
export function checkDisplayName(input: string): string {
  const name = normalizeText(input).replace(/[\n\t]/g, " ");
  if (name === "") throw new MessengerError("invalid_text", "display name is empty");
  if (codePointLength(name) > DISPLAY_NAME_MAX) {
    throw new MessengerError("text_too_long", `display name is longer than ${DISPLAY_NAME_MAX} characters`);
  }
  return name;
}

/** Light shape check for a notification address; the relay decides (invalid_email). */
export function checkEmail(input: string): string {
  const email = typeof input === "string" ? input.trim() : "";
  const at = email.indexOf("@");
  const ok =
    email.length > 0 &&
    email.length <= EMAIL_MAX &&
    at > 0 &&
    at === email.lastIndexOf("@") &&
    at < email.length - 1 &&
    !/\s/.test(email);
  if (!ok) throw new MessengerError("invalid_email", "email address is not valid");
  return email;
}

export function checkClientMsgId(id: string): string {
  if (!CLIENT_MSG_ID_RE.test(id)) throw new MessengerError("bad_request", "client_msg_id must match [A-Za-z0-9_-]{1,64}");
  return id;
}
