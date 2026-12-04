// Identity token verification (PROTOCOL.md §8). HS256 only, ≤10 min lifetime, single-use jti.
// Replay tracking (jti) is done by the caller (SiteDO) because it needs durable storage.
import { ApiError } from "./errors";
import { b64urlDecode, hmacVerify } from "./crypto";
import { DISPLAY_NAME_MAX, EMAIL_MAX, normalizeText, parseShortText } from "./text";

export const IDENTITY_AUD = "floaterm-messenger";
export const IDENTITY_MAX_LIFETIME = 600;
export const IDENTITY_SKEW = 60;
const TOKEN_MAX = 4096;
const JTI = /^[A-Za-z0-9_-]{16,128}$/;

export interface VerifiedIdentity {
  sub: string;
  email: string | null;
  name: string | null;
  jti: string;
  exp: number;
}

function decodeJson(part: string): Record<string, unknown> {
  let v: unknown;
  try {
    v = JSON.parse(new TextDecoder("utf-8", { fatal: true, ignoreBOM: false }).decode(b64urlDecode(part)));
  } catch {
    throw new ApiError("identity_invalid", "identity token is malformed");
  }
  if (typeof v !== "object" || v === null || Array.isArray(v)) {
    throw new ApiError("identity_invalid", "identity token is malformed");
  }
  return v as Record<string, unknown>;
}

function intClaim(claims: Record<string, unknown>, name: string, required: boolean): number | null {
  const v = claims[name];
  if (v === undefined && !required) return null;
  if (typeof v !== "number" || !Number.isInteger(v)) throw new ApiError("identity_invalid", `claim ${name} is invalid`);
  return v;
}

/** An identity signing key the site may currently sign with, by its public id. */
export interface IdentityKey {
  kid: string;
  key: string;
}

const KID = /^[A-Za-z0-9_-]{1,64}$/;

/**
 * Verifies signature and claims. `keys` are the site's currently valid identity signing keys (current, and
 * the previous one during rotation); the token's `kid` header picks one. These keys are never the admin
 * secret key. Throws ApiError identity_invalid / identity_expired.
 */
export async function verifyIdentityToken(
  token: unknown,
  siteId: string,
  keys: IdentityKey[],
  nowSec = Math.floor(Date.now() / 1000),
): Promise<VerifiedIdentity> {
  if (typeof token !== "string" || token.length === 0 || token.length > TOKEN_MAX) {
    throw new ApiError("identity_invalid", "identity token is malformed");
  }
  const parts = token.split(".");
  if (parts.length !== 3) throw new ApiError("identity_invalid", "identity token is malformed");
  const [h, p, s] = parts;
  const header = decodeJson(h);
  if (header.alg !== "HS256") throw new ApiError("identity_invalid", "identity token must use HS256");
  if (header.typ !== undefined && header.typ !== "JWT") throw new ApiError("identity_invalid", "bad typ");
  if (header.crit !== undefined) throw new ApiError("identity_invalid", "crit is not supported");
  if (typeof header.kid !== "string" || !KID.test(header.kid)) throw new ApiError("identity_invalid", "kid header is required");
  const signing = keys.find((k) => k.kid === header.kid);
  if (!signing) throw new ApiError("identity_invalid", "unknown kid");

  let sig: Uint8Array;
  try {
    sig = b64urlDecode(s);
  } catch {
    throw new ApiError("identity_invalid", "identity token is malformed");
  }
  if (!(await hmacVerify(signing.key, `${h}.${p}`, sig))) throw new ApiError("identity_invalid", "identity token signature is invalid");

  const claims = decodeJson(p);
  if (claims.aud !== IDENTITY_AUD) throw new ApiError("identity_invalid", "aud must be floaterm-messenger");
  if (claims.site !== siteId) throw new ApiError("identity_invalid", "site claim does not match");

  const iat = intClaim(claims, "iat", true) as number;
  const exp = intClaim(claims, "exp", true) as number;
  const nbf = intClaim(claims, "nbf", false);
  if (exp <= nowSec) throw new ApiError("identity_expired", "identity token expired");
  if (iat > nowSec + IDENTITY_SKEW) throw new ApiError("identity_expired", "iat is in the future");
  if (exp - iat > IDENTITY_MAX_LIFETIME) throw new ApiError("identity_expired", "identity token lives over 10 minutes");
  if (nbf !== null && nbf > nowSec + IDENTITY_SKEW) throw new ApiError("identity_expired", "identity token not yet valid");

  if (typeof claims.jti !== "string" || !JTI.test(claims.jti)) throw new ApiError("identity_invalid", "jti is invalid");
  if (typeof claims.sub !== "string") throw new ApiError("identity_invalid", "sub is required");
  const sub = normalizeText(claims.sub);
  if (sub.length === 0 || [...sub].length > 128) throw new ApiError("identity_invalid", "sub must be 1-128 chars");

  let email: string | null = null;
  if (claims.email !== undefined && claims.email !== null) {
    if (typeof claims.email !== "string") throw new ApiError("identity_invalid", "email is invalid");
    email = normalizeText(claims.email);
    if (email.length > EMAIL_MAX || email.split("@").length !== 2) {
      throw new ApiError("identity_invalid", "email is invalid");
    }
  }
  let name: string | null;
  try {
    name = parseShortText(claims.name, DISPLAY_NAME_MAX, "name");
  } catch {
    throw new ApiError("identity_invalid", "name is invalid");
  }
  return { sub, email, name, jti: claims.jti, exp };
}
