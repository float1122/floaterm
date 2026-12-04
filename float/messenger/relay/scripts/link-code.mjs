#!/usr/bin/env node
// Prints a one-time hub link code (PROTOCOL.md §10.2). Reads HUB_LINK_SECRET from the environment
// (the same value you gave `wrangler secret put HUB_LINK_SECRET`) and prints only the code.
//   HUB_LINK_SECRET=... node relay/scripts/link-code.mjs [minutes, default 60]
import { createHmac, randomBytes } from "node:crypto";

const secret = process.env.HUB_LINK_SECRET;
if (!secret) {
  console.error("HUB_LINK_SECRET is not set");
  process.exit(1);
}
const minutes = Number(process.argv[2] ?? 60);
if (!Number.isInteger(minutes) || minutes < 1 || minutes > 1440) {
  console.error("minutes must be an integer 1-1440");
  process.exit(1);
}
const exp = Math.floor(Date.now() / 1000) + minutes * 60;
const nonce = randomBytes(16).toString("base64url");
const mac = createHmac("sha256", secret).update(`fml|${exp}|${nonce}`).digest("base64url");
console.log(`fml_${exp}_${nonce}_${mac}`);
