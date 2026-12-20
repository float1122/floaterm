// Regression tests for cloud audit 1212 (token storage data loss).
import { describe, expect, it } from "vitest";
import { init } from "../src/client.js";
import { BASE, SITE, TOKEN, json, memStorage, message, mockFetch, thread } from "./helpers.js";

describe("cross-tab token storage", () => {
  it("a second instance on the same storage does not erase tokens saved by the first", async () => {
    const ls = memStorage();
    let n = 0;
    const { fetch } = mockFetch(() => {
      n++;
      return json(201, { thread: thread(`t_${n}`), thread_token: TOKEN, message: message(`m_${n}`, "visitor", "hi", `t_${n}`) });
    });
    const tabA = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls, WebSocket: null });
    const tabB = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls, WebSocket: null });
    await tabA.createThread({ text: "from tab A" });
    await tabB.createThread({ text: "from tab B" });
    const reloaded = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls, WebSocket: null });
    expect(reloaded.threadIds().sort()).toEqual(["t_1", "t_2"]);
  });

  it("forgetThread in one instance does not resurrect or drop the other's threads", async () => {
    const ls = memStorage();
    let n = 0;
    const { fetch } = mockFetch(() => {
      n++;
      return json(201, { thread: thread(`t_${n}`), thread_token: TOKEN, message: message(`m_${n}`, "visitor", "hi", `t_${n}`) });
    });
    const tabA = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls, WebSocket: null });
    const tabB = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls, WebSocket: null });
    await tabA.createThread({ text: "a" }); // t_1
    await tabB.createThread({ text: "b" }); // t_2
    tabA.forgetThread("t_1");
    const reloaded = init({ site: SITE, baseUrl: BASE, fetch, localStorage: ls, WebSocket: null });
    expect(reloaded.threadIds()).toEqual(["t_2"]);
  });
});

describe("non-protocol 404", () => {
  it("keeps the thread token when a proxy answers 404 with HTML", async () => {
    let first = true;
    const { fetch } = mockFetch(() => {
      if (first) {
        first = false;
        return json(201, { thread: thread("t_1"), thread_token: TOKEN, message: message("m_1") });
      }
      return new Response("<html>not here</html>", { status: 404, headers: { "Content-Type": "text/html" } });
    });
    const m = init({ site: SITE, baseUrl: BASE, fetch, storage: "memory", retries: 0, WebSocket: null });
    await m.createThread({ text: "hi" });
    await m.getThread("t_1").catch(() => {});
    expect(m.threadIds()).toEqual(["t_1"]);
  });
});
