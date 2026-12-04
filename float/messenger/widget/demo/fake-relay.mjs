// In-memory fake of the visitor surface of a relay (PROTOCOL.md §6, §7), for the demo and
// the Playwright test. Not a real relay: no persistence, no rate limits, no identity checks.
// startWidgetHost() serves the built widget files from ../dist on a separate origin (like a CDN).
// Keep the widget on a different origin than the relay: browsers send no Origin header on
// same-origin GETs, and visitor routes require one (§6, §14).
//
// Test-only route: POST /__test/reply {"text": "..."} posts an owner reply to the newest thread.

import { randomBytes } from "node:crypto";
import { readFile } from "node:fs/promises";
import { createServer } from "node:http";
import { extname, join, normalize } from "node:path";
import { fileURLToPath } from "node:url";
import { WebSocketServer } from "ws";

const here = fileURLToPath(new URL(".", import.meta.url));
const DIST = join(here, "..", "dist");
const TYPES = { ".js": "text/javascript", ".html": "text/html; charset=utf-8", ".css": "text/css" };

const rid = (n = 16) => randomBytes(n).toString("base64url");
const now = () => new Date().toISOString();

export async function startFakeRelay({ port = 8787, siteKey, allowedOrigins, live = true, name = "Example Shop" }) {
  const threads = new Map(); // id -> { thread, messages, token, visitor, sockets:Set }
  const commonHeaders = {
    "FM-Protocol": "1",
    "Cache-Control": "no-store",
    "X-Content-Type-Options": "nosniff",
    "Referrer-Policy": "no-referrer",
  };

  const cors = (origin) => ({
    "Access-Control-Allow-Origin": origin,
    Vary: "Origin",
    "Access-Control-Expose-Headers": "FM-Protocol, Retry-After",
  });

  function send(res, status, body, extra = {}) {
    res.writeHead(status, { ...commonHeaders, "Content-Type": "application/json", ...extra });
    res.end(status === 204 ? undefined : JSON.stringify(body));
  }
  const fail = (res, status, code, extra) => send(res, status, { error: { code, message: code } }, extra);

  function visitorView(t) {
    return { ...t.thread };
  }

  function push(t, frame) {
    for (const ws of t.sockets) ws.send(JSON.stringify(frame));
  }

  function addMessage(t, author, text, clientMsgId = null) {
    const m = { id: `m_${rid(10)}`, thread_id: t.thread.id, author, text, created_at: now(), client_msg_id: clientMsgId };
    t.messages.push(m);
    t.thread.last_activity_at = m.created_at;
    t.thread.status = author === "owner" ? "waiting" : "open";
    push(t, { type: "message", message: m });
    push(t, { type: "thread", thread: visitorView(t) });
    return m;
  }

  async function readJson(req) {
    const chunks = [];
    for await (const c of req) chunks.push(c);
    const raw = Buffer.concat(chunks).toString("utf8");
    if (raw === "") return {};
    return JSON.parse(raw);
  }

  function authThread(req, id) {
    const t = threads.get(id);
    const auth = req.headers.authorization ?? "";
    if (!t || auth !== `Bearer ${t.token}`) return null;
    return t;
  }

  const server = createServer(async (req, res) => {
    const url = new URL(req.url ?? "/", `http://localhost:${port}`);
    const p = url.pathname;
    const origin = req.headers.origin;

    if (p === "/__test/reply" && req.method === "POST") {
      const body = await readJson(req);
      const t = [...threads.values()].at(-1);
      if (!t) return fail(res, 404, "not_found");
      return send(res, 201, { message: addMessage(t, "owner", String(body.text ?? "")) });
    }

    if (p === "/v1/meta") {
      return send(res, 200, {
        protocol: "1.0",
        implementation: "fake-relay/0.0.0",
        features: { attachments: false, notify_email: true, turnstile: false, identity: false, live },
        limits: { text_max: 2000, display_name_max: 80, body_max_bytes: 16384, messages_per_thread_max: 1000 },
      }, { "Access-Control-Allow-Origin": "*" });
    }

    if (!p.startsWith("/v1/")) return fail(res, 404, "not_found");
    if (url.searchParams.get("site") === null) return fail(res, 400, "missing_site");
    if (url.searchParams.get("site") !== siteKey) return fail(res, 401, "invalid_site_key");
    if (!origin) return fail(res, 403, "origin_required");
    if (!allowedOrigins.includes(origin)) return fail(res, 403, "origin_not_allowed");
    const h = cors(origin);

    if (req.method === "OPTIONS") {
      res.writeHead(204, {
        ...h,
        "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE",
        "Access-Control-Allow-Headers": "Authorization, Content-Type, X-FM-Visitor, FM-Protocol",
        "Access-Control-Max-Age": "600",
      });
      return res.end();
    }

    try {
      if (p === "/v1/site/config" && req.method === "GET") {
        return send(res, 200, {
          site_id: siteKey.split("_")[2],
          name,
          greeting: null,
          reply_time_text: null,
          policy_url: "https://shop.example.com/privacy",
          theme: { accent: "#0b6e4f" },
          turnstile_site_key: null,
          notify_email: true,
          limits: { text_max: 2000 },
        }, h);
      }

      if (p === "/v1/threads" && req.method === "POST") {
        const visitor = req.headers["x-fm-visitor"];
        if (typeof visitor !== "string" || !/^[A-Za-z0-9_-]{22,64}$/.test(visitor)) return fail(res, 400, "missing_visitor", h);
        const body = await readJson(req);
        const text = String(body.text ?? "").trim();
        if (text === "") return fail(res, 400, "invalid_text", h);
        const id = `t_${rid(12)}`;
        const t = {
          token: `fmt_${rid(32)}`,
          visitor,
          sockets: new Set(),
          messages: [],
          thread: {
            id,
            status: "open",
            verified: false,
            display_name: null,
            notify_email_set: typeof body.notify_email === "string" && body.notify_email !== "",
            created_at: now(),
            last_activity_at: now(),
            expires_at: new Date(Date.now() + 90 * 864e5).toISOString(),
          },
        };
        threads.set(id, t);
        const message = addMessage(t, "visitor", text, body.client_msg_id ?? null);
        return send(res, 201, { thread: visitorView(t), thread_token: t.token, message }, h);
      }

      const m = /^\/v1\/threads\/([^/]+)(\/messages|\/notify)?$/.exec(p);
      if (m) {
        const t = authThread(req, decodeURIComponent(m[1]));
        if (!t) return fail(res, 404, "not_found", h);
        const sub = m[2] ?? "";
        if (sub === "" && req.method === "GET") return send(res, 200, { thread: visitorView(t) }, h);
        if (sub === "" && req.method === "DELETE") {
          push(t, { type: "deleted" });
          for (const ws of t.sockets) ws.close(4404);
          threads.delete(t.thread.id);
          return send(res, 204, null, h);
        }
        if (sub === "/messages" && req.method === "GET") {
          const after = url.searchParams.get("after");
          const limit = Math.min(100, Math.max(1, Number(url.searchParams.get("limit") ?? 50)));
          let start = 0;
          if (after) {
            const i = t.messages.findIndex((x) => x.id === after);
            if (i < 0) return fail(res, 400, "bad_cursor", h);
            start = i + 1;
          }
          const page = t.messages.slice(start, start + limit);
          return send(res, 200, {
            messages: page,
            next_cursor: page.at(-1)?.id ?? after ?? null,
            has_more: start + limit < t.messages.length,
          }, h);
        }
        if (sub === "/messages" && req.method === "POST") {
          const body = await readJson(req);
          const text = String(body.text ?? "").trim();
          if (text === "") return fail(res, 400, "invalid_text", h);
          const existing = body.client_msg_id ? t.messages.find((x) => x.client_msg_id === body.client_msg_id) : null;
          if (existing) return send(res, 200, { message: existing, thread: visitorView(t) }, h);
          const msg = addMessage(t, "visitor", text, body.client_msg_id ?? null);
          return send(res, 201, { message: msg, thread: visitorView(t) }, h);
        }
        if (sub === "/notify" && req.method === "PUT") {
          const body = await readJson(req);
          if (typeof body.email !== "string" || !body.email.includes("@")) return fail(res, 400, "invalid_email", h);
          t.thread.notify_email_set = true;
          return send(res, 200, { thread: visitorView(t) }, h);
        }
        if (sub === "/notify" && req.method === "DELETE") {
          t.thread.notify_email_set = false;
          return send(res, 200, { thread: visitorView(t) }, h);
        }
      }
      return fail(res, 404, "not_found", h);
    } catch {
      return fail(res, 400, "invalid_json", h);
    }
  });

  const wss = new WebSocketServer({ noServer: true });
  server.on("upgrade", (req, socket, head) => {
    const url = new URL(req.url ?? "/", `http://localhost:${port}`);
    const m = /^\/v1\/threads\/([^/]+)\/live$/.exec(url.pathname);
    if (!live || !m || url.searchParams.get("site") !== siteKey || !allowedOrigins.includes(req.headers.origin ?? "")) {
      socket.destroy();
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws) => {
      let t = null;
      ws.on("message", (raw) => {
        let f;
        try {
          f = JSON.parse(String(raw));
        } catch {
          return ws.close(4400);
        }
        if (!t) {
          const cand = threads.get(decodeURIComponent(m[1]));
          if (f.type !== "auth" || !cand || f.token !== cand.token) return ws.close(4401);
          t = cand;
          t.sockets.add(ws);
          ws.send(JSON.stringify({ type: "ready", thread: visitorView(t), cursor: t.messages.at(-1)?.id ?? null }));
          return;
        }
        if (f.type === "ping") ws.send(JSON.stringify({ type: "pong" }));
        if (f.type === "resume") {
          const i = f.after ? t.messages.findIndex((x) => x.id === f.after) : -1;
          for (const msg of t.messages.slice(i + 1)) ws.send(JSON.stringify({ type: "message", message: msg }));
          ws.send(JSON.stringify({ type: "synced", cursor: t.messages.at(-1)?.id ?? null }));
        }
      });
      ws.on("close", () => t?.sockets.delete(ws));
    });
  });

  await new Promise((r) => server.listen(port, "127.0.0.1", r));
  return {
    url: `http://localhost:${port}`,
    threads,
    close: () =>
      new Promise((r) => {
        for (const c of wss.clients) c.terminate();
        server.close(() => r());
        server.closeAllConnections?.();
      }),
  };
}

/** Serves ../dist under /widget/ — the "CDN" origin of widget.js and the panel. */
export async function startWidgetHost({ port = 8788 }) {
  const server = createServer(async (req, res) => {
    const p = new URL(req.url ?? "/", "http://localhost").pathname;
    if (!p.startsWith("/widget/")) {
      res.writeHead(404);
      return res.end();
    }
    const file = normalize(join(DIST, p.slice("/widget/".length)));
    if (!file.startsWith(DIST + "/")) {
      res.writeHead(404);
      return res.end();
    }
    try {
      const body = await readFile(file);
      res.writeHead(200, { "Content-Type": TYPES[extname(file)] ?? "application/octet-stream", "Cache-Control": "no-store" });
      res.end(body);
    } catch {
      res.writeHead(404);
      res.end();
    }
  });
  await new Promise((r) => server.listen(port, "127.0.0.1", r));
  return {
    url: `http://localhost:${port}`,
    close: () =>
      new Promise((r) => {
        server.close(() => r());
        server.closeAllConnections?.();
      }),
  };
}

/** Serves one HTML file as the "host site". */
export async function startHostPage({ port = 5173, html }) {
  const server = createServer((req, res) => {
    if ((req.url ?? "/").split("?")[0] !== "/") {
      res.writeHead(404);
      return res.end();
    }
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" });
    res.end(html);
  });
  await new Promise((r) => server.listen(port, "127.0.0.1", r));
  return {
    url: `http://127.0.0.1:${port}/`,
    close: () =>
      new Promise((r) => {
        server.close(() => r());
        server.closeAllConnections?.();
      }),
  };
}
