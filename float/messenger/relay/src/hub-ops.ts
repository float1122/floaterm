// Hub operations shared by the REST routes and the hub WebSocket (PROTOCOL.md §10.4, §11.2).
import type { Env } from "./env";
import { ApiError, unwrap } from "./errors";
import { getSiteFromDb, type SiteRecord } from "./registry";
import { parseApprovalId, parseMessageText } from "./text";
import { THREAD_STATUSES, type ThreadStatus } from "./types";

const THREAD_ID = /^t_[0-9A-Z]{26}$/;

/** The site must belong to this hub; any other site is reported as not found. */
export async function ownedSite(env: Env, hubId: string, siteId: string): Promise<SiteRecord> {
  // Signed hub request: read D1 directly so the anonymous unknown-id budget can't hide an owned site.
  const site = await getSiteFromDb(env.DB, siteId);
  if (!site || site.hub_id !== hubId) throw new ApiError("not_found", "site not found");
  return site;
}

export function siteStub(env: Env, siteId: string) {
  return env.SITES.get(env.SITES.idFromName(siteId));
}

export function parseThreadId(id: string): string {
  if (!THREAD_ID.test(id)) throw new ApiError("not_found", "thread not found");
  return id;
}

export async function hubReply(env: Env, hubId: string, siteId: string, threadId: string, text: unknown, approvalId: unknown) {
  const site = await ownedSite(env, hubId, siteId);
  const tid = parseThreadId(threadId);
  const body = parseMessageText(text);
  const approval = parseApprovalId(approvalId);
  return unwrap(await siteStub(env, site.site_id).ownerReply(site, tid, body, approval));
}

export async function hubSetStatus(env: Env, hubId: string, siteId: string, threadId: string, status: unknown) {
  const site = await ownedSite(env, hubId, siteId);
  const tid = parseThreadId(threadId);
  if (typeof status !== "string" || !THREAD_STATUSES.includes(status as ThreadStatus)) {
    throw new ApiError("bad_request", "status must be open, waiting or closed");
  }
  return unwrap(await siteStub(env, site.site_id).setStatus(site, tid, status as ThreadStatus));
}
