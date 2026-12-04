// DOM builders. Message text is only ever inserted as text nodes (PROTOCOL.md §5);
// links are built with DOM APIs and allowed only for http/https.

const URL_RE = /\bhttps?:\/\/[^\s<>"'`]+/gi;
const TRAILING = /[.,;:!?)\]}'"»”’]+$/;

type Attrs = Record<string, string | boolean | undefined>;

export function el<K extends keyof HTMLElementTagNameMap>(
  doc: Document,
  tag: K,
  attrs: Attrs = {},
  children: Array<Node | string | null | undefined> = [],
): HTMLElementTagNameMap[K] {
  const node = doc.createElement(tag);
  for (const [k, v] of Object.entries(attrs)) {
    if (v === undefined || v === false) continue;
    if (k.startsWith("on")) throw new Error("event handler attributes are not allowed");
    node.setAttribute(k, v === true ? "" : v);
  }
  for (const c of children) {
    if (c === null || c === undefined) continue;
    node.append(typeof c === "string" ? doc.createTextNode(c) : c);
  }
  return node;
}

/** Returns a safe http(s) href or null. */
export function safeHref(raw: string): string | null {
  try {
    const u = new URL(raw);
    return u.protocol === "http:" || u.protocol === "https:" ? u.href : null;
  } catch {
    return null;
  }
}

/** Plain text → fragment of text nodes and <a> elements. Never parses HTML. */
export function linkify(doc: Document, text: string): DocumentFragment {
  const frag = doc.createDocumentFragment();
  let last = 0;
  for (const m of text.matchAll(URL_RE)) {
    const start = m.index ?? 0;
    let raw = m[0];
    const trail = TRAILING.exec(raw);
    if (trail) raw = raw.slice(0, raw.length - trail[0].length);
    const href = safeHref(raw);
    if (!href || raw === "") continue;
    if (start > last) frag.append(doc.createTextNode(text.slice(last, start)));
    const a = doc.createElement("a");
    a.href = href;
    a.target = "_blank";
    a.rel = "noopener noreferrer nofollow ugc";
    a.textContent = raw;
    frag.append(a);
    last = start + raw.length;
  }
  if (last < text.length) frag.append(doc.createTextNode(text.slice(last)));
  return frag;
}

export type Delivery = "sending" | "sent" | "failed" | null;

export interface BubbleInput {
  key: string;
  author: string;
  text: string;
  createdAt: string | null;
  delivery: Delivery;
}

export interface BubbleLabels {
  you: string;
  operator: string;
  system: string;
  sending: string;
  sent: string;
  failed: string;
  retry: string;
}

export function formatTime(iso: string | null, lang: string): string {
  if (!iso) return "";
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return "";
  try {
    return new Intl.DateTimeFormat(lang, { hour: "numeric", minute: "2-digit" }).format(d);
  } catch {
    return "";
  }
}

/** One message row. Unknown authors render as neutral system text (§2). */
export function bubble(doc: Document, m: BubbleInput, labels: BubbleLabels, lang: string, onRetry?: () => void): HTMLLIElement {
  const kind = m.author === "visitor" ? "visitor" : m.author === "owner" ? "owner" : "system";
  const who = kind === "visitor" ? labels.you : kind === "owner" ? labels.operator : labels.system;
  const body = el(doc, "div", { class: "fm-text" });
  body.append(linkify(doc, m.text));
  const meta = el(doc, "div", { class: "fm-meta" });
  const time = formatTime(m.createdAt, lang);
  if (time && m.createdAt) meta.append(el(doc, "time", { datetime: m.createdAt }, [time]));
  if (m.delivery) {
    const label = m.delivery === "sending" ? labels.sending : m.delivery === "sent" ? labels.sent : labels.failed;
    meta.append(el(doc, "span", { class: `fm-chip fm-chip-${m.delivery}` }, [label]));
    if (m.delivery === "failed" && onRetry) {
      const btn = el(doc, "button", { type: "button", class: "fm-link-btn" }, [labels.retry]);
      btn.addEventListener("click", onRetry);
      meta.append(btn);
    }
  }
  return el(doc, "li", { class: `fm-msg fm-${kind}`, "data-key": m.key }, [
    el(doc, "span", { class: "fm-sr" }, [`${who}: `]),
    body,
    meta,
  ]);
}
