#!/usr/bin/env node
// Re-wraps every site key and re-seals every hub queue under the current MASTER_KEY, by calling the relay's
// operator route POST /v1/ops/rewrap until nothing old is left. Prints the counts after each batch.
//   RELAY_URL=https://relay.example.com OPS_TOKEN=... node relay/scripts/rewrap.mjs [--check]
// --check only reports (GET) and changes nothing. Remove MASTER_KEY_PREVIOUS only after this prints
// "sites_old_kid=0 queue_rows_old_kid=0".
const base = (process.env.RELAY_URL ?? "").replace(/\/+$/, "");
const token = process.env.OPS_TOKEN;
if (!base || !token) {
  console.error("RELAY_URL and OPS_TOKEN must be set");
  process.exit(1);
}
const checkOnly = process.argv.includes("--check");

async function call(method) {
  const res = await fetch(`${base}/v1/ops/rewrap`, { method, headers: { Authorization: `Bearer ${token}` } });
  if (!res.ok) {
    console.error(`relay answered ${res.status}`);
    process.exit(1);
  }
  return res.json();
}

function print(r) {
  console.log(
    [
      `current_kid=${r.current_kid}`,
      `sites_rewrapped=${r.sites_rewrapped}`,
      `sites_failed=${r.sites_failed}`,
      `sites_old_kid=${r.sites_old_kid}`,
      `queue_rows_rekeyed=${r.queue_rows_rekeyed}`,
      `queue_rows_old_kid=${r.queue_rows_old_kid}`,
      `queue_rows_unreadable=${r.queue_rows_unreadable}`,
    ].join(" "),
  );
}

if (checkOnly) {
  print(await call("GET"));
  process.exit(0);
}

for (let round = 1; round <= 1000; round++) {
  const r = await call("POST");
  print(r);
  if (r.done) {
    console.log("done: nothing is left under an old MASTER_KEY; MASTER_KEY_PREVIOUS can be removed");
    process.exit(0);
  }
  if (r.sites_rewrapped === 0 && r.queue_rows_rekeyed === 0) {
    console.error("no progress in this round (see sites_failed and the relay log); stopping");
    process.exit(2);
  }
}
console.error("stopped after 1000 rounds");
process.exit(2);
