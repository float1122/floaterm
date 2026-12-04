// Conformance suite: plain Node, talks HTTP/WebSocket to the backend at FM_BASE_URL.
import { defineConfig } from "vitest/config";

export default defineConfig({
  test: {
    root: new URL(".", import.meta.url).pathname,
    include: ["src/**/*.test.ts"],
    environment: "node",
    testTimeout: 30000,
    hookTimeout: 30000,
    // One file at a time keeps per-IP limits on the backend predictable.
    fileParallelism: false,
  },
});
