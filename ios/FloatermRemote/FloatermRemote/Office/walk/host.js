// Bridge to the FloaTerm iOS app (see BRIDGE.md). When the app injects
// window.__floatHost = { version: 1, getOffice(), act(kind, payload) }, data and actions go
// through it and the page never calls fetch. Without it the page keeps its same-origin fetch path.
// Everything the host returns is treated as untrusted: only known shapes and error codes pass.

export const OFFICE_ERRORS = ['offline', 'denied', 'too_large', 'failed'];
export const ACT_ERRORS = ['cancelled', 'denied', 'invalid', 'not_found', 'rate_limited', 'offline', 'failed'];

const isPlain = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

/** The host object, or null when absent or not the v1 shape. */
export function getHost() {
  const h = globalThis.__floatHost;
  if (!isPlain(h) || h.version !== 1) return null;
  if (typeof h.getOffice !== 'function' || typeof h.act !== 'function') return null;
  return h;
}

/** -> { ok: true, data: object } | { ok: false, error: one of OFFICE_ERRORS } */
export async function loadOffice(host) {
  let timer;
  let r;
  try {
    // Settle before app.js stops waiting, so it can release its polling guard.
    const timeout = new Promise((resolve) => {
      timer = setTimeout(() => {
        host.report?.('fetchTimedOut');
        resolve({ ok: false, error: 'failed' });
      }, 14000);
    });
    r = await Promise.race([host.getOffice(), timeout]);
  } catch (e) {
    host.report?.('pageFailed');
    return { ok: false, error: 'failed' };
  } finally {
    clearTimeout(timer);
  }
  if (!isPlain(r)) {
    host.report?.('pageFailed');
    return { ok: false, error: 'failed' };
  }
  if (r.ok === true && isPlain(r.data)) {
    // app.js applies the data in its promise callback. Let its render loop run before declaring the page ready.
    if (typeof host.report === 'function') {
      requestAnimationFrame(() => requestAnimationFrame(() => {
        const alert = document.getElementById('alert');
        host.report(alert && !alert.hidden ? 'pageFailed' : 'pageRendered');
      }));
    }
    const data = r.data.schema === undefined && r.data.schemaVersion === 1 ? { ...r.data, schema: 1 } : r.data;
    return { ok: true, data };
  }
  if (r.ok === true) host.report?.('pageFailed');
  return { ok: false, error: OFFICE_ERRORS.includes(r.error) ? r.error : 'failed' };
}

/** -> { ok: true, held?: true } | { ok: false, error: one of ACT_ERRORS }
 *  held: the Mac kept a note as a todo because the session is off (only a real boolean true). */
export async function hostAct(host, kind, payload) {
  let r;
  try {
    r = await host.act(kind, payload);
  } catch (e) {
    return { ok: false, error: 'failed' };
  }
  if (!isPlain(r)) return { ok: false, error: 'failed' };
  if (r.ok === true) return r.held === true ? { ok: true, held: true } : { ok: true };
  return { ok: false, error: ACT_ERRORS.includes(r.error) ? r.error : 'failed' };
}
