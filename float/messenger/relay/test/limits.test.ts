// Rate limits (per visitor, IP, site), Turnstile, size limits and attachment refusal.
import { describe, expect, it } from "vitest";
import { createThread, errorCode, hubFetch, newVisitor, setup, visitorFetch } from "./helpers";

describe("rate limits", () => {
  it("per visitor: 5 messages per minute (creation counts)", async () => {
    const { site } = await setup();
    const t = await createThread(site, "m0");
    const codes: number[] = [];
    for (let i = 1; i <= 5; i++) {
      const res = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, {
        method: "POST",
        token: t.thread_token,
        visitor: t.visitor,
        body: { text: `m${i}` },
      });
      codes.push(res.status);
      if (res.status === 429) {
        expect(await errorCode(res)).toBe("rate_limited");
        expect(Number(res.headers.get("Retry-After"))).toBeGreaterThan(0);
      }
    }
    expect(codes).toEqual([201, 201, 201, 201, 429]);
    // Another visitor on the same site is not affected.
    expect((await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "other" } })).status).toBe(201);
  });

  it("per IP: writes are capped per minute regardless of visitor id", async () => {
    const { site } = await setup({ limits: { ip_per_min: 3 } });
    const ip = "198.51.100.7";
    const statuses = [];
    for (let i = 0; i < 4; i++) {
      const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), ip, body: { text: `x${i}` } });
      statuses.push(res.status);
    }
    expect(statuses).toEqual([201, 201, 201, 429]);
    const otherIp = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), ip: "198.51.100.8", body: { text: "y" } });
    expect(otherIp.status).toBe(201);
  });

  it("per IP: reads are capped separately", async () => {
    const { site } = await setup({ limits: { ip_reads_per_min: 2 } });
    const t = await createThread(site, "hi", {}, newVisitor(), "198.51.100.9");
    const read = () => visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token, ip: "198.51.100.9" });
    expect((await read()).status).toBe(200);
    expect((await read()).status).toBe(200);
    expect((await read()).status).toBe(429);
  });

  it("per site: daily message cap", async () => {
    const { site } = await setup({ limits: { site_per_day: 2 } });
    await createThread(site, "a");
    await createThread(site, "b");
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "c" } });
    expect(res.status).toBe(429);
  });

  it("limits are validated when set by the hub", async () => {
    const { hub, site } = await setup();
    const res = await hubFetch(hub, "PATCH", `/v1/hub/sites/${site.siteId}`, { limits: { ip_per_min: 0 } });
    expect(await errorCode(res)).toBe("bad_request");
  });
});

describe("turnstile", () => {
  it("is required only when the site turns it on", async () => {
    const { site } = await setup({ turnstile_site_key: "0x4AAAAAAATESTKEY" });
    const missing = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi" } });
    expect(await errorCode(missing)).toBe("turnstile_failed");
    const wrong = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", turnstile_token: "fail" } });
    expect(wrong.status).toBe(403);
    const ok = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi", turnstile_token: "pass" } });
    expect(ok.status).toBe(201);
    const cfg = (await (await visitorFetch(site, "/v1/site/config")).json()) as { turnstile_site_key: string };
    expect(cfg.turnstile_site_key).toBe("0x4AAAAAAATESTKEY");
  });

  it("is not asked for when off", async () => {
    const { site } = await setup();
    expect((await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "hi" } })).status).toBe(201);
  });
});

describe("input limits", () => {
  it("text: 2000 code points max, empty refused", async () => {
    const { site } = await setup();
    const post = (text: string) => visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text } });
    expect((await post("가".repeat(2000))).status).toBe(201);
    expect(await errorCode(await post("가".repeat(2001)))).toBe("text_too_long");
    // Astral characters count as one code point each.
    expect((await post("😀".repeat(2000))).status).toBe(201);
    expect(await errorCode(await post("   \n\t  "))).toBe("invalid_text");
    expect(await errorCode(await post("\u0000\u0007‮"))).toBe("invalid_text");
  });

  it("refuses oversized bodies, non-JSON, multipart and attachments", async () => {
    const { site } = await setup();
    const big = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x", pad: "y".repeat(20_000) } });
    expect(big.status).toBe(413);
    const att = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x", attachments: [{ name: "a.png" }] } });
    expect(await errorCode(att)).toBe("attachments_disabled");
    const multipart = await visitorFetch(site, "/v1/threads", {
      method: "POST",
      visitor: newVisitor(),
      headers: { "Content-Type": "multipart/form-data; boundary=x" },
    });
    expect(await errorCode(multipart)).toBe("attachments_disabled");
    const text = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), headers: { "Content-Type": "text/plain" } });
    expect(text.status).toBe(415);
    const arr = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: [1, 2] });
    expect(await errorCode(arr)).toBe("invalid_json");
  });

  it("requires a well-formed visitor id", async () => {
    const { site } = await setup();
    const res = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: "short", body: { text: "hi" } });
    expect(await errorCode(res)).toBe("missing_visitor");
  });
});
