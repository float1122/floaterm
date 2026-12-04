// Reply notification (PROTOCOL.md §16, owner decision D3).
// The notice types have no field for message text on purpose: an adapter cannot leak a message body.
// An address gets reply notices only after its owner confirms it (double opt-in): the relay first sends one
// confirmation mail with a single-use link, and only a click on that link turns notices on.
// The default adapter only logs a masked line. A real sender is plugged in privately by the operator.
import type { Env } from "./env";
import { maskEmail } from "./text";

export interface ReplyNotice {
  /** Recipient address the visitor opted in with. */
  to: string;
  siteName: string;
  siteId: string;
  threadId: string;
}

/** Asks the address owner to confirm reply notices. `confirmUrl` carries a single-use, 1-hour token. */
export interface ConfirmNotice {
  to: string;
  siteName: string;
  siteId: string;
  threadId: string;
  confirmUrl: string;
}

export interface ReplyNotifier {
  readonly name: string;
  notifyReplyArrived(notice: ReplyNotice): Promise<void>;
  /** Sends the confirmation mail. Adapters must send `confirmUrl` only to `to` and never log it. */
  requestConfirmation(notice: ConfirmNotice): Promise<void>;
}

/** Subject and body every adapter should send. Contains only the site name. */
export function renderReplyNotice(siteName: string): { subject: string; text: string } {
  return {
    subject: `New reply from ${siteName}`,
    text:
      `You have a new reply from ${siteName}.\n\n` +
      `Open ${siteName}'s website and the chat window to read it.\n\n` +
      `You received this because you asked to be notified about replies. ` +
      `You can turn it off in the chat window.`,
  };
}

/** Subject and body of the confirmation mail. Contains the site name and the confirm link, nothing else. */
export function renderConfirmNotice(siteName: string, confirmUrl: string): { subject: string; text: string } {
  return {
    subject: `Confirm reply notifications from ${siteName}`,
    text:
      `Someone asked to get an email when ${siteName} replies in its chat window, using this address.\n\n` +
      `If that was you, open this link within 1 hour and press the button:\n${confirmUrl}\n\n` +
      `If it wasn't you, ignore this email. Nothing more will be sent to this address unless the link is used.`,
  };
}

export class LogNotifier implements ReplyNotifier {
  readonly name = "log";
  async notifyReplyArrived(n: ReplyNotice): Promise<void> {
    // Masked recipient only; never the full address, never any message text.
    console.log(`[notify] reply_arrived site=${n.siteId} thread=${n.threadId} to=${maskEmail(n.to)}`);
  }
  async requestConfirmation(n: ConfirmNotice): Promise<void> {
    // The link is a credential: never logged. With this adapter nobody can confirm, so no notices are sent.
    console.log(`[notify] confirm_requested site=${n.siteId} thread=${n.threadId} to=${maskEmail(n.to)}`);
  }
}

export class NoopNotifier implements ReplyNotifier {
  readonly name = "none";
  async notifyReplyArrived(): Promise<void> {}
  async requestConfirmation(): Promise<void> {}
}

type NotifierFactory = (env: Env) => ReplyNotifier;
const factories = new Map<string, NotifierFactory>([
  ["log", () => new LogNotifier()],
  ["none", () => new NoopNotifier()],
]);

/** Lets a private build register its own adapter (e.g. an email API) under a name chosen by NOTIFIER. */
export function registerNotifier(name: string, factory: NotifierFactory): void {
  factories.set(name, factory);
}

export function createNotifier(env: Env): ReplyNotifier {
  const f = factories.get(env.NOTIFIER ?? "log") ?? factories.get("log");
  return (f as NotifierFactory)(env);
}
