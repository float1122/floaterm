// Builds dist/: widget.js (loader), panel.js + panel.html + panel.css (iframe app).
//
// The panel only talks to relays pinned here, at build time:
//   FM_ALLOWED_RELAYS="https://relay.example.com[,https://relay2.example.com]" node build.mjs
// Each entry must be a bare https origin. A production build without FM_ALLOWED_RELAYS fails.
// `--demo` builds for the local demo and Playwright tests: localhost and 127.0.0.1 (any port, http or
// https) are allowed in addition to FM_ALLOWED_RELAYS, which may then be empty. Never ship a --demo build.
// `--out <dir>` writes somewhere other than dist/.
import { build } from "esbuild";
import { copyFile, mkdir, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";

const args = process.argv.slice(2);
const demo = args.includes("--demo");
const outIdx = args.indexOf("--out");
const outDir = outIdx >= 0 ? args[outIdx + 1] : "dist";

function fail(message) {
  process.stderr.write(`build.mjs: ${message}\n`);
  process.exit(1);
}

if (!outDir) fail("--out needs a directory");

const LOCAL_HOSTS = new Set(["localhost", "127.0.0.1", "[::1]"]);

/** Parses FM_ALLOWED_RELAYS into exact https origins; fails the build on anything else. */
function pinnedOrigins(raw) {
  const origins = [];
  for (const entry of raw.split(/[\s,]+/).filter(Boolean)) {
    let u;
    try {
      u = new URL(entry);
    } catch {
      fail(`FM_ALLOWED_RELAYS entry is not a URL: ${entry}`);
    }
    if (u.protocol !== "https:") fail(`FM_ALLOWED_RELAYS entries must be https: ${entry}`);
    if (u.username || u.password || u.search || u.hash || (u.pathname !== "/" && u.pathname !== "")) {
      fail(`FM_ALLOWED_RELAYS entries must be bare origins (scheme://host[:port]), no path: ${entry}`);
    }
    if (!demo && LOCAL_HOSTS.has(u.hostname)) fail(`local relays are only allowed in --demo builds: ${entry}`);
    if (!origins.includes(u.origin)) origins.push(u.origin);
  }
  return origins;
}

const origins = pinnedOrigins(process.env.FM_ALLOWED_RELAYS ?? "");
if (!demo && origins.length === 0) {
  fail("FM_ALLOWED_RELAYS is required for a production build (comma-separated https relay origins). Use --demo for local try-outs.");
}

// connect-src: https + wss of each pinned origin; local hosts only in demo builds.
const connect = origins.flatMap((o) => [o, o.replace(/^https:/, "wss:")]);
if (demo) connect.push("http://localhost:*", "ws://localhost:*", "http://127.0.0.1:*", "ws://127.0.0.1:*");
const CONNECT_PLACEHOLDER = "__FM_CONNECT_SRC__";

const common = {
  bundle: true,
  format: "iife",
  target: ["es2020"],
  minify: true,
  legalComments: "none",
  logLevel: "info",
  define: {
    __FM_ALLOWED_RELAYS__: JSON.stringify(origins),
    __FM_ALLOW_LOCALHOST__: JSON.stringify(demo),
  },
};

await mkdir(outDir, { recursive: true });
await build({ ...common, entryPoints: ["src/widget.ts"], outfile: join(outDir, "widget.js") });
await build({ ...common, entryPoints: ["src/panel/entry.ts"], outfile: join(outDir, "panel.js") });

const html = await readFile("static/panel.html", "utf8");
if (html.split(CONNECT_PLACEHOLDER).length !== 2) fail(`static/panel.html must contain ${CONNECT_PLACEHOLDER} exactly once`);
await writeFile(join(outDir, "panel.html"), html.replace(CONNECT_PLACEHOLDER, connect.join(" ")));
await copyFile("static/panel.css", join(outDir, "panel.css"));

process.stdout.write(`${demo ? "DEMO build (do not deploy)" : "production build"}; relays: ${origins.join(" ") || "(local only)"}\n`);
