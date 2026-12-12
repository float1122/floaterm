// The chat panel that runs inside the iframe.

import { Messenger, init, isMessengerError } from "../../../sdk/src/index.js";
import type { Message, MessengerError, MessengerOptions, SiteConfig, Subscription, Thread } from "../../../sdk/src/index.js";
import { strings } from "../i18n.js";
import type { Strings } from "../i18n.js";
import type { PanelConfig } from "../protocol.js";
import { DEFAULT_ACCENT, parseColor, textOn } from "../theme.js";
import { bubble, el } from "./render.js";
import type { Delivery } from "./render.js";

export interface PanelHost {
  /** Tell the host page to close the panel (Esc, close button). */
  requestClose(): void;
  /** Number of owner replies that arrived while closed. */
  unread(count: number): void;
  /** Ask the host page for a fresh identity token (null when logged out). */
  identity(): Promise<string | null>;
}

interface Row {
  key: string;
  id: string | null;
  clientMsgId: string | null;
  author: string;
  text: string;
  createdAt: string | null;
  delivery: Delivery;
}

const TEXT_MAX = 2000;
const COUNTER_FROM = 200;

export class PanelApp {
  private readonly doc: Document;
  private readonly t: Strings;
  private messenger: Messenger | null = null;
  private site: SiteConfig | null = null;
  private thread: Thread | null = null;
  private rows: Row[] = [];
  private sub: Subscription | null = null;
  private isOpen = false;
  private unreadCount = 0;
  private resumed = false;
  /** Stored thread that failed to load for a temporary reason; reused on send instead of forking a new thread. */
  private pendingThreadId: string | null = null;
  private busy = false;
  private seq = 0;

  // elements
  private root!: HTMLElement;
  private list!: HTMLOListElement;
  private statusEl!: HTMLElement;
  private alertEl!: HTMLElement;
  private input!: HTMLTextAreaElement;
  private counter!: HTMLElement;
  private sendBtn!: HTMLButtonElement;
  private notifyBox!: HTMLElement;
  private footer!: HTMLElement;
  private titleEl!: HTMLElement;
  private subtitleEl!: HTMLElement;
  private greetingEl!: HTMLElement;
  private connEl!: HTMLElement;
  private draftEmail = "";

  constructor(
    doc: Document,
    private readonly config: PanelConfig,
    private readonly host: PanelHost,
    private readonly makeMessenger: (o: MessengerOptions) => Messenger = init,
  ) {
    this.doc = doc;
    this.t = strings(config.lang);
  }

  async start(): Promise<void> {
    this.applyTheme(null);
    this.build();
    try {
      this.messenger = this.makeMessenger({
        site: this.config.site,
        baseUrl: this.config.relay,
        storage: "local",
        identityToken: this.config.hasIdentity ? () => this.host.identity() : undefined,
      });
    } catch (err) {
      this.showError(err);
      this.setComposerEnabled(false);
      return;
    }
    try {
      this.site = await this.messenger.config();
      this.applySite(this.site);
    } catch (err) {
      this.showError(err);
    }
    const id = this.messenger.threadIds()[0];
    if (id) await this.loadThread(id);
    this.renderNotify();
  }

  open(): void {
    this.isOpen = true;
    this.unreadCount = 0;
    this.host.unread(0);
    if (!this.resumed && !this.thread && this.config.hasIdentity) {
      this.resumed = true;
      void this.tryResume();
    }
    this.input?.focus();
  }

  closed(): void {
    this.isOpen = false;
  }

  destroy(): void {
    this.sub?.close();
    this.messenger?.destroy();
  }

  // --- data ---

  private async tryResume(): Promise<void> {
    if (!this.messenger) return;
    try {
      const threads = await this.messenger.resume();
      const first = threads[0];
      if (first && !this.thread) await this.loadThread(first.id);
    } catch {
      // logged out or not supported: stay anonymous
    }
  }

  private async loadThread(id: string): Promise<void> {
    if (!this.messenger) return;
    this.setBusy(true);
    try {
      const [thread, messages] = await Promise.all([this.messenger.getThread(id), this.messenger.history(id)]);
      this.thread = thread;
      this.pendingThreadId = null;
      this.rows = messages.map((m) => this.rowFrom(m));
      this.renderAll();
      this.subscribe(id, messages[messages.length - 1]?.id ?? null);
    } catch (err) {
      if (isMessengerError(err, "not_found") || isMessengerError(err, "unauthorized")) {
        this.thread = null; // expired or deleted: start fresh
        this.pendingThreadId = null;
      } else {
        this.pendingThreadId = id;
        this.showError(err);
      }
    } finally {
      this.setBusy(false);
      this.renderNotify();
      this.renderStatus();
    }
  }

  private subscribe(threadId: string, after: string | null): void {
    if (!this.messenger) return;
    this.sub?.close();
    this.sub = this.messenger.subscribe(
      threadId,
      {
        onMessage: (m) => this.onIncoming(m),
        onThread: (t) => {
          this.thread = t;
          this.renderStatus();
          this.renderNotify();
        },
        onDeleted: () => this.resetConversation(this.t.errors.gone),
        onState: (s) => {
          this.connEl.textContent =
            s === "live" ? "" : s === "polling" ? "" : s === "reconnecting" ? this.t.connection.reconnecting : "";
        },
        onError: (e) => {
          if (e.kind === "auth" || e.kind === "origin") this.showError(e);
        },
      },
      { after },
    );
  }

  private onIncoming(m: Message): void {
    const known = this.rows.find(
      (r) => r.id === m.id || (m.client_msg_id !== null && r.clientMsgId === m.client_msg_id && r.author === "visitor"),
    );
    if (known) {
      known.id = m.id;
      known.createdAt = m.created_at;
      known.delivery = known.author === "visitor" ? "sent" : null;
      this.renderAll();
      return;
    }
    this.rows.push(this.rowFrom(m));
    this.appendRow(this.rows[this.rows.length - 1]!);
    if (m.author === "owner" && this.thread) {
      this.thread = { ...this.thread, status: "waiting" };
      if (!this.isOpen) {
        this.unreadCount++;
        this.host.unread(this.unreadCount);
      }
    }
    this.renderStatus();
  }

  private rowFrom(m: Message): Row {
    return {
      key: m.id,
      id: m.id,
      clientMsgId: m.client_msg_id,
      author: m.author,
      text: m.text,
      createdAt: m.created_at,
      delivery: m.author === "visitor" ? "sent" : null,
    };
  }

  private async send(): Promise<void> {
    if (!this.messenger || this.busy) return;
    const text = this.input.value;
    if (text.trim() === "") {
      this.setAlert(this.t.errors.empty);
      return;
    }
    if ([...text.trim()].length > TEXT_MAX) {
      this.setAlert(this.t.errors.tooLong);
      return;
    }
    this.setAlert("");
    const clientMsgId = `w-${Date.now().toString(36)}-${(this.seq++).toString(36)}`;
    const row: Row = {
      key: clientMsgId,
      id: null,
      clientMsgId,
      author: "visitor",
      text: text.trim(),
      createdAt: new Date().toISOString(),
      delivery: "sending",
    };
    this.rows.push(row);
    this.appendRow(row);
    this.input.value = "";
    this.updateCounter();
    await this.deliver(row);
  }

  private async deliver(row: Row): Promise<void> {
    if (!this.messenger || row.clientMsgId === null) return;
    row.delivery = "sending";
    this.renderAll();
    if (!this.thread && this.pendingThreadId) {
      // the stored conversation failed to load earlier: try it again rather than starting a second thread
      await this.loadThread(this.pendingThreadId);
      if (!this.thread && this.pendingThreadId) {
        row.delivery = "failed";
        this.renderAll();
        return;
      }
    }
    try {
      if (!this.thread) {
        this.setBusy(true);
        const email = this.draftEmail.trim();
        const r = await this.messenger.createThread({
          text: row.text,
          clientMsgId: row.clientMsgId,
          notifyEmail: email !== "" && this.site?.notify_email ? email : undefined,
        });
        this.thread = r.thread;
        this.draftEmail = "";
        this.settle(row, r.message);
        this.subscribe(r.thread.id, r.message.id);
      } else {
        const r = await this.messenger.send(this.thread.id, row.text, { clientMsgId: row.clientMsgId });
        if (r.thread) this.thread = r.thread;
        else this.thread = { ...this.thread, status: "open" };
        this.settle(row, r.message);
      }
    } catch (err) {
      if (
        this.thread &&
        (isMessengerError(err, "not_found") || isMessengerError(err, "unauthorized") || isMessengerError(err, "no_thread_token"))
      ) {
        // the thread expired or its token was revoked: start a new one with this message
        this.thread = null;
        this.sub?.close();
        return this.deliver(row);
      }
      row.delivery = "failed";
      this.renderAll();
      this.showError(err);
    } finally {
      this.setBusy(false);
      this.renderStatus();
      this.renderNotify();
    }
  }

  private settle(row: Row, m: Message): void {
    const dup = this.rows.find((r) => r !== row && r.id === m.id);
    if (dup) this.rows = this.rows.filter((r) => r !== dup);
    row.id = m.id;
    row.text = m.text;
    row.createdAt = m.created_at;
    row.delivery = "sent";
    this.renderAll();
  }

  private resetConversation(notice: string | null): void {
    this.sub?.close();
    this.sub = null;
    this.thread = null;
    this.rows = [];
    this.renderAll();
    this.renderStatus();
    this.renderNotify();
    if (notice) this.setAlert(notice, "status");
  }

  // --- view ---

  private build(): void {
    const d = this.doc;
    const t = this.t;
    d.documentElement.lang = this.config.lang;
    this.titleEl = el(d, "h1", { id: "fm-title", class: "fm-title" }, [t.dialogTitle]);
    this.subtitleEl = el(d, "p", { class: "fm-subtitle", hidden: true });
    const closeBtn = el(d, "button", { type: "button", class: "fm-icon-btn", "aria-label": t.close }, ["×"]);
    closeBtn.addEventListener("click", () => this.host.requestClose());
    this.connEl = el(d, "span", { class: "fm-conn", role: "status" });

    this.greetingEl = el(d, "p", { class: "fm-greeting" }, [this.config.greeting ?? t.greetingDefault]);
    this.list = el(d, "ol", { class: "fm-list" });
    const log = el(d, "div", { role: "log", "aria-live": "polite", "aria-relevant": "additions", "aria-label": t.dialogTitle }, [this.list]);
    this.statusEl = el(d, "p", { class: "fm-status", role: "status", "aria-live": "polite" });
    this.alertEl = el(d, "p", { class: "fm-alert", role: "alert", hidden: true });

    this.notifyBox = el(d, "div", { class: "fm-notify" });

    this.input = el(d, "textarea", {
      id: "fm-input",
      class: "fm-input",
      rows: "2",
      maxlength: String(TEXT_MAX * 2),
      placeholder: t.placeholder,
      "aria-label": t.placeholder,
      "aria-describedby": "fm-counter",
    });
    this.counter = el(d, "span", { id: "fm-counter", class: "fm-counter", "aria-live": "polite" });
    this.sendBtn = el(d, "button", { type: "submit", class: "fm-send" }, [t.send]);
    const form = el(d, "form", { class: "fm-composer", novalidate: true }, [this.input, this.counter, this.sendBtn]);
    form.addEventListener("submit", (e) => {
      e.preventDefault();
      void this.send();
    });
    this.input.addEventListener("keydown", (e) => {
      if (e.key === "Enter" && !e.shiftKey && !e.isComposing && e.keyCode !== 229) {
        e.preventDefault();
        void this.send();
      }
    });
    this.input.addEventListener("input", () => this.updateCounter());

    this.footer = el(d, "footer", { class: "fm-footer" });

    this.root = el(
      d,
      "div",
      { class: "fm-panel", role: "dialog", "aria-modal": "true", "aria-labelledby": "fm-title" },
      [
        el(d, "header", { class: "fm-header" }, [el(d, "div", { class: "fm-head-text" }, [this.titleEl, this.subtitleEl]), this.connEl, closeBtn]),
        el(d, "main", { class: "fm-body" }, [this.greetingEl, log]),
        this.statusEl,
        this.alertEl,
        this.notifyBox,
        form,
        this.footer,
      ],
    );
    d.body.replaceChildren(this.root);
    d.addEventListener("keydown", (e) => this.onKeydown(e));
    this.renderFooter();
  }

  private onKeydown(e: KeyboardEvent): void {
    if (e.key === "Escape") {
      e.preventDefault();
      this.host.requestClose();
      return;
    }
    if (e.key !== "Tab") return;
    // focus trap inside the dialog
    const items = [...this.root.querySelectorAll<HTMLElement>("button, a[href], input, textarea, [tabindex]:not([tabindex='-1'])")].filter(
      (x) => !x.hasAttribute("disabled") && !x.closest("[hidden]"),
    );
    if (items.length === 0) return;
    const first = items[0]!;
    const last = items[items.length - 1]!;
    const active = this.doc.activeElement;
    if (e.shiftKey && (active === first || !this.root.contains(active))) {
      e.preventDefault();
      last.focus();
    } else if (!e.shiftKey && (active === last || !this.root.contains(active))) {
      e.preventDefault();
      first.focus();
    }
  }

  private applySite(site: SiteConfig): void {
    if (site.name) this.titleEl.textContent = site.name;
    if (site.reply_time_text) {
      this.subtitleEl.textContent = site.reply_time_text;
      this.subtitleEl.hidden = false;
    }
    if (!this.config.greeting && site.greeting) this.greetingEl.textContent = site.greeting;
    this.applyTheme(site.theme?.accent ?? null);
    this.renderFooter();
  }

  private applyTheme(siteAccent: string | null): void {
    const accent = parseColor(this.config.color) ?? parseColor(siteAccent) ?? DEFAULT_ACCENT;
    const html = this.doc.documentElement;
    html.style.setProperty("--fm-accent", accent);
    html.style.setProperty("--fm-on-accent", textOn(accent));
    if (this.config.theme === "auto") html.removeAttribute("data-theme");
    else html.setAttribute("data-theme", this.config.theme);
  }

  private renderAll(): void {
    const items = this.rows.map((r) => this.rowEl(r));
    this.list.replaceChildren(...items);
    this.scrollToEnd();
  }

  private appendRow(r: Row): void {
    this.list.append(this.rowEl(r));
    this.scrollToEnd();
  }

  private rowEl(r: Row): HTMLLIElement {
    return bubble(
      this.doc,
      { key: r.key, author: r.author, text: r.text, createdAt: r.createdAt, delivery: r.delivery },
      this.t,
      this.config.lang,
      r.delivery === "failed" ? () => void this.deliver(r) : undefined,
    );
  }

  private scrollToEnd(): void {
    const body = this.list.closest(".fm-body");
    if (body) body.scrollTop = body.scrollHeight;
  }

  private renderStatus(): void {
    const last = this.rows[this.rows.length - 1];
    let text = "";
    if (this.thread) {
      if (this.thread.status === "closed") text = this.t.statusClosed;
      else if (this.thread.status === "waiting" || last?.author === "owner") text = this.t.statusReplied;
      else if (last?.author === "visitor" && last.delivery === "sent") text = this.t.statusWaitingReply;
    }
    this.statusEl.textContent = text;
    this.statusEl.hidden = text === "";
  }

  private renderNotify(): void {
    const d = this.doc;
    const t = this.t;
    this.notifyBox.replaceChildren();
    if (!this.site?.notify_email) {
      this.notifyBox.hidden = true;
      return;
    }
    this.notifyBox.hidden = false;
    if (this.thread?.notify_email_set) {
      const off = el(d, "button", { type: "button", class: "fm-link-btn" }, [t.emailOff]);
      off.addEventListener("click", () => void this.clearNotify());
      this.notifyBox.append(el(d, "p", { class: "fm-notify-on" }, [t.emailOn, " · ", off]));
      return;
    }
    const details = el(d, "details", { class: "fm-notify-details" });
    const summary = el(d, "summary", {}, [t.emailToggle]);
    const emailInput = el(d, "input", {
      id: "fm-email",
      type: "email",
      class: "fm-email",
      autocomplete: "email",
      inputmode: "email",
      maxlength: "254",
      "aria-describedby": "fm-email-help",
    });
    emailInput.value = this.draftEmail;
    emailInput.addEventListener("input", () => {
      this.draftEmail = emailInput.value;
    });
    const help = el(d, "p", { id: "fm-email-help", class: "fm-help" }, [t.emailHelp]);
    const label = el(d, "label", { for: "fm-email" }, [t.emailLabel]);
    details.append(summary, label, emailInput, help);
    if (this.thread) {
      const save = el(d, "button", { type: "button", class: "fm-secondary" }, [t.emailSave]);
      save.addEventListener("click", () => void this.saveNotify(emailInput.value));
      details.append(save);
    }
    if (this.draftEmail !== "") details.open = true;
    this.notifyBox.append(details);
  }

  private async saveNotify(email: string): Promise<void> {
    if (!this.messenger || !this.thread) return;
    try {
      this.thread = await this.messenger.setNotifyEmail(this.thread.id, email);
      this.draftEmail = "";
      this.renderNotify();
      this.setAlert(this.t.emailSaved, "status");
    } catch (err) {
      this.showError(err);
    }
  }

  private async clearNotify(): Promise<void> {
    if (!this.messenger || !this.thread) return;
    try {
      this.thread = await this.messenger.clearNotifyEmail(this.thread.id);
      this.renderNotify();
    } catch (err) {
      this.showError(err);
    }
  }

  private renderFooter(): void {
    const d = this.doc;
    const t = this.t;
    const parts: HTMLElement[] = [];
    const policy = this.site?.policy_url;
    if (policy && /^https:\/\//i.test(policy)) {
      parts.push(el(d, "a", { href: policy, target: "_blank", rel: "noopener noreferrer" }, [t.privacy]));
    }
    const del = el(d, "button", { type: "button", class: "fm-link-btn fm-delete" }, [t.deleteConversation]);
    del.addEventListener("click", () => this.confirmDelete());
    parts.push(del);
    this.footer.replaceChildren(...parts);
  }

  private confirmDelete(): void {
    if (!this.thread) {
      this.resetConversation(null);
      return;
    }
    const d = this.doc;
    const t = this.t;
    const yes = el(d, "button", { type: "button", class: "fm-danger" }, [t.deleteYes]);
    const no = el(d, "button", { type: "button", class: "fm-secondary" }, [t.deleteNo]);
    const box = el(d, "div", { class: "fm-confirm", role: "group", "aria-label": t.deleteConversation }, [
      el(d, "p", {}, [t.deleteConfirm]),
      yes,
      no,
    ]);
    no.addEventListener("click", () => this.renderFooter());
    yes.addEventListener("click", () => void this.deleteThread());
    this.footer.replaceChildren(box);
    no.focus();
  }

  private async deleteThread(): Promise<void> {
    if (!this.messenger || !this.thread) return;
    try {
      await this.messenger.deleteThread(this.thread.id);
      this.resetConversation(this.t.deleted);
    } catch (err) {
      this.showError(err);
    }
    this.renderFooter();
    this.input.focus();
  }

  private updateCounter(): void {
    const left = TEXT_MAX - [...this.input.value].length;
    this.counter.textContent = left <= COUNTER_FROM ? this.t.charsLeft(Math.max(left, 0)) : "";
    this.counter.classList.toggle("fm-over", left < 0);
  }

  private setBusy(b: boolean): void {
    this.busy = b;
    this.sendBtn.disabled = b;
  }

  private setComposerEnabled(on: boolean): void {
    this.input.disabled = !on;
    this.sendBtn.disabled = !on;
  }

  private setAlert(text: string, role: "alert" | "status" = "alert"): void {
    this.alertEl.setAttribute("role", role);
    this.alertEl.textContent = text;
    this.alertEl.hidden = text === "";
  }

  private showError(err: unknown): void {
    this.setAlert(errorText(this.t, err));
  }
}

export function errorText(t: Strings, err: unknown): string {
  if (!isMessengerError(err)) return t.errors.generic;
  const e: MessengerError = err;
  switch (e.code) {
    case "network":
      return t.errors.network;
    case "rate_limited":
      return t.errors.rate(e.retryAfter);
    case "thread_limit":
      return t.errors.threadLimit;
    case "text_too_long":
      return t.errors.tooLong;
    case "invalid_text":
      return t.errors.empty;
    case "invalid_email":
      return t.errors.email;
    case "origin_not_allowed":
    case "origin_required":
    case "invalid_site_key":
    case "invalid_site_key_format":
    case "secret_key_in_browser":
      return t.errors.origin;
    case "not_found":
      return t.errors.gone;
    default:
      return t.errors.generic;
  }
}
