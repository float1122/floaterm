// WebCrypto helpers: ids, hashing, AES-256-GCM envelope encryption, HMAC, Ed25519 verify.
// Key hierarchy: MASTER_KEY (Worker secret, KEK) wraps one random data key (DEK) per site.
import { ApiError } from "./errors";

const enc = new TextEncoder();
const dec = new TextDecoder();

export function b64urlEncode(bytes: ArrayBuffer | Uint8Array): string {
  const u8 = bytes instanceof Uint8Array ? bytes : new Uint8Array(bytes);
  let s = "";
  for (const b of u8) s += String.fromCharCode(b);
  return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

export function b64urlDecode(s: string): Uint8Array {
  if (!/^[A-Za-z0-9_-]*$/.test(s)) throw new Error("bad base64url");
  const pad = s.length % 4 === 0 ? "" : "=".repeat(4 - (s.length % 4));
  const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/") + pad);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function b64Decode(s: string): Uint8Array {
  const bin = atob(s.trim());
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

export function randomBytes(n: number): Uint8Array {
  const b = new Uint8Array(n);
  crypto.getRandomValues(b);
  return b;
}

export function randomToken(bytes = 32): string {
  return b64urlEncode(randomBytes(bytes));
}

const B32 = "abcdefghijklmnopqrstuvwxyz234567";
/** Lowercase base32 id (used for site_id / hub_id). */
export function randomId(len = 12): string {
  const bytes = randomBytes(len);
  let s = "";
  for (const b of bytes) s += B32[b & 31];
  return s;
}

const CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";
let lastUlidTime = 0;
let lastUlidRand: number[] = [];
/** Monotonic ULID: lexicographic order == creation order within an isolate. */
export function ulid(now = Date.now()): string {
  let rand: number[];
  if (now <= lastUlidTime && lastUlidRand.length === 16) {
    now = lastUlidTime;
    rand = [...lastUlidRand];
    for (let i = 15; i >= 0; i--) {
      if (rand[i] < 31) {
        rand[i]++;
        break;
      }
      rand[i] = 0;
    }
  } else {
    rand = Array.from(randomBytes(16), (b) => b & 31);
  }
  lastUlidTime = now;
  lastUlidRand = rand;
  let t = "";
  let time = now;
  for (let i = 0; i < 10; i++) {
    t = CROCKFORD[time % 32] + t;
    time = Math.floor(time / 32);
  }
  return t + rand.map((r) => CROCKFORD[r]).join("");
}

export async function sha256Hex(data: string | Uint8Array): Promise<string> {
  const bytes = typeof data === "string" ? enc.encode(data) : data;
  const digest = await crypto.subtle.digest("SHA-256", bytes);
  return [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

export function timingSafeEqualStr(a: string, b: string): boolean {
  if (a.length !== b.length) return false;
  let diff = 0;
  for (let i = 0; i < a.length; i++) diff |= a.charCodeAt(i) ^ b.charCodeAt(i);
  return diff === 0;
}

export async function hmacSha256(key: string | Uint8Array, data: string): Promise<Uint8Array> {
  const raw = typeof key === "string" ? enc.encode(key) : key;
  const k = await crypto.subtle.importKey("raw", raw, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, enc.encode(data)));
}

export async function hmacVerify(key: string, data: string, sig: Uint8Array): Promise<boolean> {
  const k = await crypto.subtle.importKey("raw", enc.encode(key), { name: "HMAC", hash: "SHA-256" }, false, [
    "verify",
  ]);
  return crypto.subtle.verify("HMAC", k, sig, enc.encode(data));
}

export async function ed25519Verify(publicKeyRaw: Uint8Array, sig: Uint8Array, data: string): Promise<boolean> {
  try {
    const key = await crypto.subtle.importKey("raw", publicKeyRaw, { name: "Ed25519" }, false, ["verify"]);
    return await crypto.subtle.verify({ name: "Ed25519" }, key, sig, enc.encode(data));
  } catch {
    return false;
  }
}

// ---------------------------------------------------------------- AES-GCM

const CIPHER_PREFIX = "v1.";

async function aesKey(raw: Uint8Array): Promise<CryptoKey> {
  return crypto.subtle.importKey("raw", raw, { name: "AES-GCM" }, false, ["encrypt", "decrypt"]);
}

export async function seal(key: CryptoKey, plaintext: string, aad: string): Promise<string> {
  const iv = randomBytes(12);
  const ct = await crypto.subtle.encrypt(
    { name: "AES-GCM", iv, additionalData: enc.encode(aad) },
    key,
    enc.encode(plaintext),
  );
  const out = new Uint8Array(12 + ct.byteLength);
  out.set(iv, 0);
  out.set(new Uint8Array(ct), 12);
  return CIPHER_PREFIX + b64urlEncode(out);
}

export async function open(key: CryptoKey, sealed: string, aad: string): Promise<string> {
  if (!sealed.startsWith(CIPHER_PREFIX)) throw new Error("unknown ciphertext version");
  const raw = b64urlDecode(sealed.slice(CIPHER_PREFIX.length));
  const pt = await crypto.subtle.decrypt(
    { name: "AES-GCM", iv: raw.slice(0, 12), additionalData: enc.encode(aad) },
    key,
    raw.slice(12),
  );
  return dec.decode(pt);
}

// ---------------------------------------------------------------- key hierarchy

export interface Keyring {
  /** Current KEK id (first 8 hex of SHA-256 of the key). */
  currentId: string;
  keks: Map<string, CryptoKey>;
  /** Current KEK as an HKDF base, used only to derive subkeys. */
  hkdfBase: CryptoKey;
  /** HKDF base per KEK id (current and previous), so data sealed under a derived key stays readable during rotation. */
  hkdf: Map<string, CryptoKey>;
}

const keyringCache = new Map<string, Promise<Keyring>>();

async function decodeKek(b64: string): Promise<{ id: string; raw: Uint8Array }> {
  let raw: Uint8Array;
  try {
    raw = b64Decode(b64);
  } catch {
    throw new ApiError("misconfigured", "MASTER_KEY is not valid base64");
  }
  if (raw.length !== 32) throw new ApiError("misconfigured", "MASTER_KEY must be 32 bytes");
  return { id: (await sha256Hex(raw)).slice(0, 8), raw };
}

export function keyring(env: { MASTER_KEY?: string; MASTER_KEY_PREVIOUS?: string }): Promise<Keyring> {
  if (!env.MASTER_KEY) return Promise.reject(new ApiError("misconfigured", "MASTER_KEY is not set"));
  const cacheKey = `${env.MASTER_KEY}|${env.MASTER_KEY_PREVIOUS ?? ""}`;
  let p = keyringCache.get(cacheKey);
  if (!p) {
    p = (async () => {
      const cur = await decodeKek(env.MASTER_KEY as string);
      const hkdfOf = (raw: Uint8Array) => crypto.subtle.importKey("raw", raw, "HKDF", false, ["deriveKey", "deriveBits"]);
      const keks = new Map<string, CryptoKey>([[cur.id, await aesKey(cur.raw)]]);
      const hkdfBase = await hkdfOf(cur.raw);
      const hkdf = new Map<string, CryptoKey>([[cur.id, hkdfBase]]);
      if (env.MASTER_KEY_PREVIOUS) {
        const prev = await decodeKek(env.MASTER_KEY_PREVIOUS);
        keks.set(prev.id, await aesKey(prev.raw));
        hkdf.set(prev.id, await hkdfOf(prev.raw));
      }
      return { currentId: cur.id, keks, hkdfBase, hkdf };
    })();
    p.catch(() => keyringCache.delete(cacheKey));
    keyringCache.set(cacheKey, p);
  }
  return p;
}

/** Wrapped key format: "<kekId>:<sealed>". AAD binds the wrapped key to its purpose (e.g. "dek|<site_id>"). */
export async function wrapKey(ring: Keyring, raw: Uint8Array, purpose: string): Promise<string> {
  const kek = ring.keks.get(ring.currentId) as CryptoKey;
  return `${ring.currentId}:${await seal(kek, b64urlEncode(raw), purpose)}`;
}

export async function unwrapKey(
  ring: Keyring,
  wrapped: string,
  purpose: string,
): Promise<{ raw: Uint8Array; stale: boolean }> {
  const idx = wrapped.indexOf(":");
  const kid = wrapped.slice(0, idx);
  const kek = ring.keks.get(kid);
  if (!kek) throw new ApiError("misconfigured", "data key was wrapped with an unknown MASTER_KEY");
  const raw = b64urlDecode(await open(kek, wrapped.slice(idx + 1), purpose));
  return { raw, stale: kid !== ring.currentId };
}

export async function importDataKey(raw: Uint8Array): Promise<CryptoKey> {
  return aesKey(raw);
}

/** Wraps a secret string (e.g. site secret key) with the KEK. */
export async function wrapSecret(ring: Keyring, secret: string, purpose: string): Promise<string> {
  return wrapKey(ring, enc.encode(secret), purpose);
}

export async function unwrapSecret(ring: Keyring, wrapped: string, purpose: string): Promise<string> {
  return dec.decode((await unwrapKey(ring, wrapped, purpose)).raw);
}

/** KEK id a wrapped value ("<kid>:<sealed>") was made with. */
export function kidOf(wrapped: string): string {
  const idx = wrapped.indexOf(":");
  return idx > 0 ? wrapped.slice(0, idx) : "";
}

/**
 * Derives a purpose-bound AES key from a KEK (hub queue encryption). `kid` defaults to the current KEK;
 * returns null when that KEK is not loaded (e.g. MASTER_KEY_PREVIOUS was already removed).
 */
export async function deriveAesKey(ring: Keyring, info: string, kid = ring.currentId): Promise<CryptoKey | null> {
  const base = ring.hkdf.get(kid);
  if (!base) return null;
  return crypto.subtle.deriveKey(
    { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: enc.encode(info) },
    base,
    { name: "AES-GCM", length: 256 },
    false,
    ["encrypt", "decrypt"],
  );
}

/** Derives an HMAC key (raw bytes) for keyed hashing (IP addresses in rate counters). */
export async function deriveHmacKey(ring: Keyring, info: string): Promise<Uint8Array> {
  const bits = await crypto.subtle.deriveBits(
    { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: enc.encode(info) },
    ring.hkdfBase,
    256,
  );
  return new Uint8Array(bits);
}

/** HMAC-SHA256 key derived from a site's raw data key: keyed hashes of visitor ids and identity subjects. */
export async function deriveSiteHashKey(dekRaw: Uint8Array, siteId: string): Promise<CryptoKey> {
  const base = await crypto.subtle.importKey("raw", dekRaw, "HKDF", false, ["deriveKey"]);
  return crypto.subtle.deriveKey(
    { name: "HKDF", hash: "SHA-256", salt: new Uint8Array(0), info: enc.encode(`fm-site-hash|${siteId}`) },
    base,
    { name: "HMAC", hash: "SHA-256", length: 256 },
    false,
    ["sign"],
  );
}

/** Keyed hash (base64url HMAC-SHA256) with an imported HMAC key. */
export async function keyedHash(key: CryptoKey, data: string): Promise<string> {
  return b64urlEncode(await crypto.subtle.sign("HMAC", key, enc.encode(data)));
}
