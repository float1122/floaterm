import path from "node:path";
import { randomBytes } from "node:crypto";
import { defineConfig } from "vitest/config";
import { cloudflareTest, readD1Migrations } from "@cloudflare/vitest-plugin";

const here = path.dirname(new URL(import.meta.url).pathname);

// Test-only secrets, generated per run. Never real values.
const MASTER_KEY = randomBytes(32).toString("base64");
const MASTER_KEY_PREVIOUS = randomBytes(32).toString("base64");
const HUB_LINK_SECRET = randomBytes(32).toString("base64url");

export default defineConfig(async () => {
  const migrations = await readD1Migrations(path.join(here, "migrations"));
  return {
    plugins: [
      cloudflareTest({
        wrangler: { configPath: path.join(here, "wrangler.example.toml") },
        miniflare: {
          bindings: {
            MASTER_KEY,
            // Loaded as a second KEK so rotation paths (old-key rows, re-wrap) can be tested.
            MASTER_KEY_PREVIOUS,
            HUB_LINK_SECRET,
            OPS_TOKEN: "test-ops-token",
            TURNSTILE_SECRET: "test-turnstile-secret",
            TEST_MIGRATIONS: migrations,
            RETENTION_DAYS: "90",
            NOTIFIER: "log",
          },
          serviceBindings: {
            // Stands in for the public siteverify endpoint: "pass" succeeds on the test shop's hostname,
            // "pass-elsewhere" succeeds on a hostname the site does not list, anything else fails.
            async TURNSTILE_VERIFIER(request: Request) {
              const form = await request.formData();
              const token = form.get("response");
              const ok = (token === "pass" || token === "pass-elsewhere") && form.get("secret") === "test-turnstile-secret";
              return Response.json({ success: ok, hostname: token === "pass" ? "shop.example.com" : "elsewhere.example.invalid" });
            },
          },
        },
      }),
    ],
    test: {
      root: here,
      include: ["test/**/*.test.ts"],
      setupFiles: ["./test/setup.ts"],
    },
  };
});
