-- Site registry. No message bodies, no visitor data. Secrets are stored as hashes or KEK-wrapped.
CREATE TABLE IF NOT EXISTS hubs (
  hub_id      TEXT PRIMARY KEY,
  token_hash  TEXT NOT NULL,
  public_key  TEXT NOT NULL,          -- base64url raw Ed25519 public key
  name        TEXT,
  created_at  INTEGER NOT NULL,
  disabled    INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS sites (
  site_id            TEXT PRIMARY KEY,
  hub_id             TEXT NOT NULL REFERENCES hubs(hub_id),
  site_key           TEXT NOT NULL UNIQUE,  -- public key fms_pk_...
  secret_hash        TEXT NOT NULL,         -- sha256 of the secret key
  secret_wrapped     TEXT NOT NULL,         -- KEK-wrapped secret key (needed for HS256 verification)
  prev_secret_hash   TEXT,
  prev_secret_wrapped TEXT,
  prev_secret_until  INTEGER,
  dek_wrapped        TEXT NOT NULL,         -- KEK-wrapped per-site AES-256-GCM data key
  settings           TEXT NOT NULL,         -- JSON SiteSettings (name, origins, ...)
  created_at         INTEGER NOT NULL,
  updated_at         INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS sites_by_hub ON sites(hub_id);

CREATE TABLE IF NOT EXISTS link_codes_used (
  nonce    TEXT PRIMARY KEY,
  used_at  INTEGER NOT NULL,
  exp      INTEGER NOT NULL
);

-- Audit log: never message text, emails, subs, tokens or keys.
CREATE TABLE IF NOT EXISTS audit (
  id       INTEGER PRIMARY KEY AUTOINCREMENT,
  at       INTEGER NOT NULL,
  actor    TEXT NOT NULL,     -- hub | site | visitor | system
  action   TEXT NOT NULL,
  hub_id   TEXT,
  site_id  TEXT,
  target   TEXT,
  meta     TEXT
);
CREATE INDEX IF NOT EXISTS audit_by_hub ON audit(hub_id, id);
CREATE INDEX IF NOT EXISTS audit_by_at ON audit(at);
