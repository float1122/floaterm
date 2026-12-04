// @vitest-environment node
/// <reference types="node" />
// Build output: panel.html's CSP connect-src holds only the pinned relay origins (https + wss), and a
// production build without a pin fails instead of allowing every relay.
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterAll, describe, expect, it } from "vitest";

const WIDGET = fileURLToPath(new URL("..", import.meta.url));
const outs: string[] = [];

function runBuild(env: Record<string, string>, extra: string[] = []) {
  const out = mkdtempSync(join(tmpdir(), "fm-widget-build-"));
  outs.push(out);
  const base: Record<string, string | undefined> = { ...process.env };
  delete base.FM_ALLOWED_RELAYS;
  const res = spawnSync(process.execPath, ["build.mjs", "--out", out, ...extra], {
    cwd: WIDGET,
    env: { ...base, ...env },
    encoding: "utf8",
  });
  return { status: res.status, stderr: res.stderr, out };
}

function connectSrc(out: string): string[] {
  const html = readFileSync(join(out, "panel.html"), "utf8");
  const csp = /http-equiv="Content-Security-Policy" content="([^"]*)"/.exec(html)?.[1] ?? "";
  const directive = csp.split(";").map((d) => d.trim()).find((d) => d.startsWith("connect-src ")) ?? "";
  return directive.split(/\s+/).slice(1);
}

afterAll(() => {
  // Only the temp build folders this file created.
  for (const out of outs) rmSync(out, { recursive: true, force: true });
});

describe("widget build relay pin", () => {
  it("CSP connect-src contains only the pinned origins", () => {
    const r = runBuild({ FM_ALLOWED_RELAYS: "https://relay.example.com, https://relay2.example.com:8443" });
    expect(r.status, r.stderr).toBe(0);
    expect(connectSrc(r.out)).toEqual([
      "https://relay.example.com",
      "wss://relay.example.com",
      "https://relay2.example.com:8443",
      "wss://relay2.example.com:8443",
    ]);
    const panel = readFileSync(join(r.out, "panel.js"), "utf8");
    expect(panel).toContain("https://relay.example.com");
    expect(panel).not.toContain("__FM_ALLOWED_RELAYS__");
  }, 30_000);

  it("fails a production build without FM_ALLOWED_RELAYS", () => {
    const r = runBuild({});
    expect(r.status).not.toBe(0);
    expect(r.stderr).toContain("FM_ALLOWED_RELAYS is required");
  }, 30_000);

  it("fails on non-https, path-carrying or local entries in a production build", () => {
    for (const bad of ["http://relay.example.com", "https://relay.example.com/fm", "https://localhost:8787", "not a url"]) {
      const r = runBuild({ FM_ALLOWED_RELAYS: bad });
      expect(r.status, bad).not.toBe(0);
    }
  }, 60_000);

  it("only a --demo build allows localhost in CSP", () => {
    const r = runBuild({}, ["--demo"]);
    expect(r.status, r.stderr).toBe(0);
    expect(connectSrc(r.out)).toEqual(["http://localhost:*", "ws://localhost:*", "http://127.0.0.1:*", "ws://127.0.0.1:*"]);
  }, 30_000);
});
