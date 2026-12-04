import { applyD1Migrations, env } from "cloudflare:test";

declare global {
  namespace Cloudflare {
    interface Env {
      DB: D1Database;
      SITES: DurableObjectNamespace<import("../src/site-do").SiteDO>;
      HUBS: DurableObjectNamespace<import("../src/hub-do").HubDO>;
      MASTER_KEY: string;
      MASTER_KEY_PREVIOUS: string;
      OPS_TOKEN: string;
      HUB_LINK_SECRET: string;
      TURNSTILE_SECRET: string;
      TURNSTILE_VERIFIER: Fetcher;
      TEST_MIGRATIONS: import("cloudflare:test").D1Migration[];
      RETENTION_DAYS: string;
      NOTIFIER: string;
    }
  }
}

await applyD1Migrations(env.DB, env.TEST_MIGRATIONS);
