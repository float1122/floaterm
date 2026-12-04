#!/usr/bin/env node
// Runs the conformance suite against a local `wrangler dev` relay, twice:
//   1. served at the root            → FM_BASE_URL=http://127.0.0.1:<port>
//   2. served under a path prefix    → FM_BASE_URL=http://127.0.0.1:<port>/fm   (PROTOCOL.md §2)
// Everything stays on this machine: local D1 + Durable Objects, throwaway secrets, no Cloudflare API calls.
// Secrets are written to conformance/.conformance-state/ (git-ignored) and never printed.
import { spawn, spawnSync } from "node:child_process";
import { createHash, createHmac, generateKeyPairSync, randomBytes, sign } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const here = dirname(fileURLToPath(import.meta.url));
const root = resolve(here, "..", "..");
const relay = join(root, "relay");
// A new folder per run (git-ignored); old runs can be removed by hand.
const state = join(root, "conformance", ".conformance-state", `run-${Date.now()}`);
const ORIGIN = "https://shop.example.com";
const port = Number(process.env.FM_LOCAL_PORT ?? 8799);
const childEnv = { ...process.env, WRANGLER_SEND_METRICS: "false", CI: "1" };

function prepare() {
  mkdirSync(state, { recursive: true });
  const secrets = {
    MASTER_KEY: randomBytes(32).toString("base64"),
    HUB_LINK_SECRET: randomBytes(32).toString("base64url"),
  };
  writeFileSync(join(state, ".dev.vars"), Object.entries(secrets).map(([k, v]) => `${k}="${v}"`).join("\n") + "\n", { mode: 0o600 });
  const toml = readFileSync(join(relay, "wrangler.example.toml"), "utf8")
    .replace(/^main = .*$/m, `main = ${JSON.stringify(join(relay, "src", "index.ts"))}`)
    .replace(/^migrations_dir = .*$/m, `migrations_dir = ${JSON.stringify(join(relay, "migrations"))}`)
    .replace("<YOUR_D1_DATABASE_NAME>", "fm-conformance-local")
    .replace("<YOUR_D1_DATABASE_ID>", "00000000-0000-0000-0000-000000000000");
  writeFileSync(join(state, "wrangler.toml"), toml);
  return secrets;
}

function wranglerBin() {
  return join(root, "node_modules", ".bin", "wrangler");
}

function migrate(persist) {
  const r = spawnSync(wranglerBin(), ["d1", "migrations", "apply", "DB", "--local", "--config", join(state, "wrangler.toml"), "--persist-to", persist], {
    env: childEnv,
    stdio: ["ignore", "ignore", "inherit"],
  });
  if (r.status !== 0) throw new Error("d1 migrations failed");
}

async function startRelay(persist, basePath) {
  const args = ["dev", "--config", join(state, "wrangler.toml"), "--ip", "127.0.0.1", "--port", String(port), "--persist-to", persist, "--show-interactive-dev-session=false"];
  if (basePath) args.push("--var", `BASE_PATH:${basePath}`);
  const child = spawn(wranglerBin(), args, { env: childEnv, stdio: ["ignore", "ignore", "pipe"] });
  let stderr = "";
  child.stderr.on("data", (d) => (stderr = (stderr + d).slice(-4000)));
  const base = `http://127.0.0.1:${port}${basePath ?? ""}`;
  for (let i = 0; i < 120; i++) {
    if (child.exitCode !== null) throw new Error(`wrangler dev exited: ${stderr}`);
    try {
      const r = await fetch(`${base}/v1/meta`);
      if (r.status === 200) return { child, base };
    } catch {
      /* not up yet */
    }
    await new Promise((r) => setTimeout(r, 500));
  }
  child.kill("SIGTERM");
  throw new Error(`relay did not start: ${stderr}`);
}

function linkCode(secret) {
  const exp = Math.floor(Date.now() / 1000) + 600;
  const nonce = randomBytes(16).toString("base64url");
  const mac = createHmac("sha256", secret).update(`fml|${exp}|${nonce}`).digest("base64url");
  return `fml_${exp}_${nonce}_${mac}`;
}

async function provision(base, secrets) {
  const { publicKey, privateKey } = generateKeyPairSync("ed25519");
  const rawPub = publicKey.export({ format: "der", type: "spki" }).subarray(-32).toString("base64url");
  const link = await fetch(`${base}/v1/hub/link`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ link_code: linkCode(secrets.HUB_LINK_SECRET), public_key: rawPub, name: "conformance hub" }),
  });
  if (link.status !== 201) throw new Error(`hub link failed: ${link.status}`);
  const { hub_token } = await link.json();
  const body = JSON.stringify({
    name: "Conformance Shop",
    origins: [ORIGIN],
    notify_email: true,
    // Every request comes from one local IP; keep the per-IP limits out of the way.
    limits: { ip_per_min: 100000, ip_reads_per_min: 100000, ip_per_day: 100000, site_per_day: 100000 },
  });
  const full = `${base}/v1/hub/sites`;
  const ts = String(Math.floor(Date.now() / 1000));
  const nonce = randomBytes(16).toString("base64url");
  const signed = ["FMHUB1", "POST", new URL(full).pathname, ts, nonce, createHash("sha256").update(body).digest("hex")].join("\n");
  const res = await fetch(full, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      Authorization: `Bearer ${hub_token}`,
      "X-FM-Timestamp": ts,
      "X-FM-Nonce": nonce,
      "X-FM-Signature": sign(null, Buffer.from(signed), privateKey).toString("base64url"),
    },
    body,
  });
  if (res.status !== 201) throw new Error(`site create failed: ${res.status}`);
  const site = await res.json();
  return {
    FM_SITE_KEY: site.site.site_key,
    FM_SECRET_KEY: site.secret_key,
    FM_IDENTITY_KEY: site.identity_key,
    FM_IDENTITY_KID: site.identity_kid,
    FM_HUB_TOKEN: hub_token,
    FM_HUB_PRIVATE_KEY: privateKey.export({ format: "der", type: "pkcs8" }).toString("base64url"),
  };
}

function runSuite(base, creds, label) {
  console.log(`\n=== conformance: ${label} (FM_BASE_URL=${base}) ===`);
  const r = spawnSync(join(root, "node_modules", ".bin", "vitest"), ["run", "--config", join(root, "conformance", "vitest.config.ts")], {
    cwd: root,
    env: { ...process.env, ...creds, FM_BASE_URL: base, FM_ORIGIN: ORIGIN },
    stdio: "inherit",
  });
  return r.status === 0;
}

async function once(label, basePath, secrets) {
  const persist = join(state, `persist-${basePath ? "prefixed" : "root"}`);
  migrate(persist);
  const { child, base } = await startRelay(persist, basePath);
  try {
    return runSuite(base, await provision(base, secrets), label);
  } finally {
    child.kill("SIGTERM");
    await new Promise((r) => (child.exitCode !== null ? r() : child.once("exit", r)));
  }
}

const secrets = prepare();
const results = [];
for (const [label, prefix] of [["root base", null], ["prefixed base /fm", "/fm"]]) {
  results.push([label, await once(label, prefix, secrets)]);
}
for (const [label, ok] of results) console.log(`${ok ? "PASS" : "FAIL"}  ${label}`);
process.exit(results.every(([, ok]) => ok) ? 0 : 1);
