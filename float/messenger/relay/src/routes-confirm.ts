// Reply-notification confirmation (PROTOCOL.md §16, double opt-in). Opened from the confirmation mail.
// GET only shows a button and changes nothing, so mail scanners that prefetch links can't confirm anything;
// the button POSTs the single-use token, which turns notices on for that conversation.
import type { Env } from "./env";
import { ApiError, unwrap } from "./errors";
import { readCapped } from "./http";
import { getSite } from "./registry";
import { siteStub } from "./hub-ops";
import { ipHash } from "./routes-visitor";

const SITE_ID = /^[a-z0-9]{8,32}$/;
const FORM_MAX = 1024;

function escapeHtml(s: string): string {
  return s.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
}

function page(status: number, title: string, body: string): Response {
  const html =
    `<!doctype html><html lang="en"><head><meta charset="utf-8">` +
    `<meta name="viewport" content="width=device-width, initial-scale=1"><title>${escapeHtml(title)}</title></head>` +
    `<body><main><h1>${escapeHtml(title)}</h1>${body}</main></body></html>`;
  return new Response(html, { status, headers: { "Content-Type": "text/html; charset=utf-8" } });
}

const invalid = () => page(400, "Link not valid", "<p>This link is invalid, was already used, or has expired.</p>");

export async function handleNotifyConfirm(env: Env, req: Request, url: URL): Promise<Response> {
  if (req.method === "GET") {
    const siteId = url.searchParams.get("site") ?? "";
    const token = url.searchParams.get("t") ?? "";
    if (!SITE_ID.test(siteId) || token.length === 0 || token.length > 200) return invalid();
    const site = await getSite(env.DB, siteId, true);
    if (!site) return invalid();
    unwrap(await siteStub(env, site.site_id).confirmPageView(site, await ipHash(env, req)));
    const name = escapeHtml(site.settings.name);
    return page(
      200,
      "Confirm reply emails",
      `<p>Get an email when ${name} replies in its chat window? The email only says that a reply arrived.</p>` +
        `<form method="post" action="confirm">` +
        `<input type="hidden" name="site" value="${escapeHtml(siteId)}">` +
        `<input type="hidden" name="t" value="${escapeHtml(token)}">` +
        `<button type="submit">Yes, email me about replies</button></form>` +
        `<p>If you didn't ask for this, close this page. Nothing will be sent.</p>`,
    );
  }
  if (req.method !== "POST") throw new ApiError("method_not_allowed");
  const type = (req.headers.get("Content-Type") ?? "").split(";")[0].trim().toLowerCase();
  if (type !== "application/x-www-form-urlencoded") throw new ApiError("unsupported_media_type", "expected a form");
  const form = new URLSearchParams(new TextDecoder().decode(await readCapped(req, FORM_MAX)));
  const siteId = form.get("site") ?? "";
  const token = form.get("t") ?? "";
  if (!SITE_ID.test(siteId)) return invalid();
  const site = await getSite(env.DB, siteId, true);
  if (!site) return invalid();
  const r = await siteStub(env, site.site_id).confirmNotify(site, token, await ipHash(env, req));
  if (!r.ok) {
    if (r.error.code === "not_found") return invalid();
    throw new ApiError(r.error.code, r.error.message, r.error.retry_after);
  }
  return page(200, "Reply emails are on", `<p>You'll get an email when ${escapeHtml(site.settings.name)} replies. You can turn it off in the chat window.</p>`);
}
