// @floaterm/messenger — browser SDK for Floaterm Messenger (PROTOCOL.md v1, visitor surface).

export { Messenger, init, init as createMessenger } from "./client.js";
export type {
  CreateThreadInput,
  IdentityProvider,
  ListOptions,
  MessengerOptions,
  SubscribeOptions,
  Subscription,
} from "./client.js";
export { MessengerError, isMessengerError, errorFromResponse, PROTOCOL_ERROR_CODES } from "./errors.js";
export type { ClientErrorCode, ErrorKind, MessengerErrorCode, ProtocolErrorCode } from "./errors.js";
export type { LiveHandlers, LiveState, LiveTuning, WebSocketCtor, WebSocketLike } from "./live.js";
export type { StorageMode } from "./storage.js";
export {
  normalizeText,
  codePointLength,
  checkMessageText,
  checkDisplayName,
  checkEmail,
  TEXT_MAX,
  DISPLAY_NAME_MAX,
} from "./text.js";
export type {
  CreatedThread,
  Message,
  MessageAuthor,
  MessagePage,
  RelayMeta,
  SentMessage,
  SiteConfig,
  Thread,
  ThreadStatus,
} from "./types.js";
