// Local try-out: fake relay on http://localhost:8787, widget files on http://localhost:8788,
// demo page on http://127.0.0.1:5173.
import { readFile } from "node:fs/promises";
import { startFakeRelay, startHostPage, startWidgetHost } from "./fake-relay.mjs";

const SITE = "fms_pk_abcd2345efgh_demo0000key";
const HOST = "http://127.0.0.1:5173";

const relay = await startFakeRelay({
  port: 8787,
  siteKey: SITE,
  // the panel iframe runs on the widget origin, so that origin must be allowed
  allowedOrigins: [HOST, "http://localhost:8788"],
});
const widget = await startWidgetHost({ port: 8788 });
const html = await readFile(new URL("./index.html", import.meta.url), "utf8");
const host = await startHostPage({ port: 5173, html });

process.stdout.write(`demo page:  ${host.url}\nfake relay: ${relay.url}\nwidget:     ${widget.url}/widget/widget.js\n`);

const stop = async () => {
  await Promise.all([relay.close(), host.close(), widget.close()]);
  process.exit(0);
};
process.on("SIGINT", stop);
process.on("SIGTERM", stop);
