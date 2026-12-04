// Clean rebuild of the files you upload to a CDN: removes sdk/dist and widget/dist, rebuilds both from
// source, then prints the versioned upload path and the Subresource Integrity hash of each file.
// Upload only what this prints, never an older dist/ left on disk.
//
//   FM_ALLOWED_RELAYS="https://relay.example.com" npm run build:widget:clean
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync, readdirSync, rmSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";

const root = fileURLToPath(new URL("..", import.meta.url));
const sdk = join(root, "sdk");
const widget = join(root, "widget");

function fail(message) {
  process.stderr.write(`build-widget-clean: ${message}\n`);
  process.exit(1);
}

if (!(process.env.FM_ALLOWED_RELAYS ?? "").trim()) {
  fail("FM_ALLOWED_RELAYS is required (comma-separated https relay origins the widget may talk to)");
}

function run(cwd, cmd, args) {
  const res = spawnSync(cmd, args, { cwd, stdio: "inherit", env: process.env });
  if (res.status !== 0) fail(`${cmd} ${args.join(" ")} failed in ${cwd}`);
}

// Generated build output only; both folders are git-ignored.
for (const dir of [join(sdk, "dist"), join(widget, "dist")]) rmSync(dir, { recursive: true, force: true });

run(sdk, "npm", ["run", "build"]);
run(widget, process.execPath, ["build.mjs"]);

const sri = (file) => `sha384-${createHash("sha384").update(readFileSync(file)).digest("base64")}`;
const version = (dir) => JSON.parse(readFileSync(join(dir, "package.json"), "utf8")).version;

const out = [];
const widgetVersion = version(widget);
out.push(`widget ${widgetVersion}: upload widget/dist/* to <cdn>/widget/${widgetVersion}/`);
for (const name of readdirSync(join(widget, "dist")).sort()) {
  out.push(`  widget/${widgetVersion}/${name}  ${sri(join(widget, "dist", name))}`);
}
const sdkVersion = version(sdk);
out.push(`sdk ${sdkVersion}: IIFE bundle for <script> use`);
out.push(`  messenger/${sdkVersion}/messenger.iife.js  ${sri(join(sdk, "dist", "messenger.iife.js"))}`);
process.stdout.write(`\n${out.join("\n")}\n`);
