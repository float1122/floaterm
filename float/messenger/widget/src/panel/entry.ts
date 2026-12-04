// Panel bootstrap: trusts only its parent window at the origin given by the loader,
// cross-checked with location.ancestorOrigins where the browser has it, and talks only to relays
// pinned at build time (see relay-pin.ts).

import { isTrustedEvent, originOf, parseHostMessage, wrap } from "../protocol.js";
import type { PanelToHost } from "../protocol.js";
import { builtPin, isAllowedRelay, type RelayPin } from "../relay-pin.js";
import { PanelApp } from "./app.js";

/** Parent origin from `#parent=<origin>`; null when missing or contradicted by ancestorOrigins. */
export function expectedParentOrigin(loc: Pick<Location, "hash"> & { ancestorOrigins?: DOMStringList }): string | null {
  const params = new URLSearchParams(loc.hash.replace(/^#/, ""));
  const claimed = originOf(params.get("parent") ?? "");
  if (!claimed) return null;
  const ancestors = loc.ancestorOrigins;
  if (ancestors && ancestors.length > 0 && ancestors[0] !== claimed) return null;
  return claimed;
}

export function bootPanel(win: Window, pin: RelayPin = builtPin()): void {
  const parentOrigin = expectedParentOrigin(win.location);
  if (!parentOrigin || win.parent === win) return;
  const post = (msg: PanelToHost) => win.parent.postMessage(wrap(msg), parentOrigin);

  let app: PanelApp | null = null;
  let nextReq = 1;
  const pending = new Map<number, (token: string | null) => void>();

  win.addEventListener("message", (ev) => {
    if (!isTrustedEvent(ev, parentOrigin, win.parent)) return;
    const msg = parseHostMessage(ev.data);
    if (!msg) return;
    switch (msg.type) {
      case "init":
        if (app) return; // init once
        if (!isAllowedRelay(msg.config.relay, pin)) {
          // The embedding page picks the relay; refuse any this build wasn't made for.
          console.warn("[floaterm-messenger] relay is not allowed by this widget build");
          return;
        }
        app = new PanelApp(win.document, msg.config, {
          requestClose: () => post({ type: "request-close" }),
          unread: (count) => post({ type: "unread", count }),
          identity: () =>
            new Promise<string | null>((resolve) => {
              const reqId = nextReq++;
              pending.set(reqId, resolve);
              post({ type: "identity-request", reqId });
              win.setTimeout(() => {
                if (pending.delete(reqId)) resolve(null);
              }, 10000);
            }),
        });
        void app.start();
        break;
      case "open":
        app?.open();
        break;
      case "closed":
        app?.closed();
        break;
      case "identity": {
        const resolve = pending.get(msg.reqId);
        if (resolve) {
          pending.delete(msg.reqId);
          resolve(msg.token);
        }
        break;
      }
    }
  });
  post({ type: "ready" });
}

if (typeof window !== "undefined" && !(window as Window & { __FM_TEST__?: boolean }).__FM_TEST__) {
  bootPanel(window);
}
