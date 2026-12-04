// Plain text only: XSS corpus round-trips verbatim and inert, control/bidi chars stripped, fuzz invariants.
import { describe, expect, it } from "vitest";
import { TEXT_CORPUS, fuzzStrings, referenceNormalize } from "../../conformance/src/corpus";
import { normalizeText } from "../src/text";
import { createThread, errorCode, newVisitor, ownerReply, setup, visitorFetch } from "./helpers";

describe("normalizeText", () => {
  it.each(TEXT_CORPUS)("$name", ({ input, expect: want }) => {
    expect(normalizeText(input)).toBe(want ?? "");
  });

  it("fuzz: matches the reference and leaves no forbidden characters", () => {
    for (const s of fuzzStrings(2000)) {
      const n = normalizeText(s);
      expect(n).toBe(referenceNormalize(s));
      expect(n).not.toMatch(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F-\u009F‪-‮⁦-⁩]/);
      expect(n).not.toMatch(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/);
      expect(n.normalize("NFC")).toBe(n);
      expect(normalizeText(n)).toBe(n);
    }
  });
});

describe("server treats text as plain text", () => {
  it("returns every corpus entry exactly as normalized, in JSON, never as HTML", async () => {
    const { hub, site } = await setup({ limits: { visitor_per_min: 1000, visitor_per_day: 1000 } });
    let t = await createThread(site, "start");
    // Same text twice in a thread within 30 s is refused as a duplicate, so start a new thread on repeats.
    let sent = new Set<string>(["start"]);
    for (const c of TEXT_CORPUS) {
      if (c.expect !== null && sent.has(c.expect)) {
        t = await createThread(site, `start ${c.name}`);
        sent = new Set([`start ${c.name}`]);
      }
      if (c.expect !== null) sent.add(c.expect);
      const res = await visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, {
        method: "POST",
        token: t.thread_token,
        visitor: t.visitor,
        body: { text: c.input, client_msg_id: c.name },
      });
      if (c.expect === null) {
        expect(await errorCode(res), c.name).toBe("invalid_text");
        continue;
      }
      expect(res.status, c.name).toBe(201);
      expect(res.headers.get("Content-Type")).toContain("application/json");
      expect(res.headers.get("X-Content-Type-Options")).toBe("nosniff");
      expect(res.headers.get("Content-Security-Policy")).toContain("default-src 'none'");
      const body = (await res.json()) as { message: { text: string } };
      expect(body.message.text, c.name).toBe(c.expect);
    }
    // Owner replies go through the same rules.
    const r = await ownerReply(hub, site, t.thread.id, "<script>x</script>‮\u0000");
    expect(((await r.json()) as { message: { text: string } }).message.text).toBe("<script>x</script>");
  });

  it("display names are single-line, normalized and length-limited", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi", { display_name: " <b>Kim</b>\n‮Lee " });
    const res = await visitorFetch(site, `/v1/threads/${t.thread.id}`, { token: t.thread_token });
    expect(((await res.json()) as { thread: { display_name: string } }).thread.display_name).toBe("<b>Kim</b> Lee");
    const long = await visitorFetch(site, "/v1/threads", { method: "POST", visitor: newVisitor(), body: { text: "x", display_name: "n".repeat(81) } });
    expect(await errorCode(long)).toBe("text_too_long");
  });

  it("rejects non-string text and invalid client_msg_id", async () => {
    const { site } = await setup();
    const t = await createThread(site, "hi");
    const post = (body: unknown) => visitorFetch(site, `/v1/threads/${t.thread.id}/messages`, { method: "POST", token: t.thread_token, visitor: t.visitor, body });
    expect(await errorCode(await post({ text: 42 }))).toBe("invalid_text");
    expect(await errorCode(await post({ text: { html: "<b>" } }))).toBe("invalid_text");
    expect(await errorCode(await post({ text: "ok", client_msg_id: "<bad id>" }))).toBe("bad_request");
  });
});
