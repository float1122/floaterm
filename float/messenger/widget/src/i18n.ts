// UI strings. Korean copy uses polite speech for site visitors.

import type { Lang } from "./protocol.js";

export interface Strings {
  launcherOpen: string;
  launcherClose: string;
  unread: (n: number) => string;
  frameTitle: string;
  dialogTitle: string;
  close: string;
  greetingDefault: string;
  placeholder: string;
  send: string;
  sending: string;
  sent: string;
  failed: string;
  retry: string;
  you: string;
  operator: string;
  system: string;
  statusWaitingReply: string;
  statusReplied: string;
  statusClosed: string;
  charsLeft: (n: number) => string;
  emailToggle: string;
  emailLabel: string;
  emailHelp: string;
  emailSave: string;
  emailOn: string;
  emailOff: string;
  emailSaved: string;
  deleteConversation: string;
  deleteConfirm: string;
  deleteYes: string;
  deleteNo: string;
  deleted: string;
  privacy: string;
  errors: {
    network: string;
    rate: (seconds: number | undefined) => string;
    threadLimit: string;
    tooLong: string;
    empty: string;
    email: string;
    origin: string;
    gone: string;
    generic: string;
  };
  connection: { live: string; polling: string; reconnecting: string };
  loading: string;
}

const ko: Strings = {
  launcherOpen: "문의 채팅 열기",
  launcherClose: "문의 채팅 닫기",
  unread: (n) => `새 답장 ${n}개`,
  frameTitle: "문의 채팅",
  dialogTitle: "문의하기",
  close: "닫기",
  greetingDefault: "무엇이든 물어보세요. 답장은 이 창으로 와요.",
  placeholder: "메시지를 입력하세요",
  send: "보내기",
  sending: "보내는 중",
  sent: "보냄",
  failed: "못 보냈어요",
  retry: "다시 보내기",
  you: "나",
  operator: "운영자",
  system: "안내",
  statusWaitingReply: "답장 대기 중",
  statusReplied: "답장 도착",
  statusClosed: "대화가 끝났어요. 메시지를 보내면 다시 열려요.",
  charsLeft: (n) => `${n}자 남음`,
  emailToggle: "답장 오면 이메일로 알림 받기 (선택)",
  emailLabel: "이메일 주소",
  emailHelp: "답장이 왔다는 알림만 보내요. 대화 내용은 메일에 담기지 않아요.",
  emailSave: "알림 켜기",
  emailOn: "이메일 알림 켜짐",
  emailOff: "알림 끄기",
  emailSaved: "알림을 켰어요",
  deleteConversation: "대화 삭제",
  deleteConfirm: "이 대화를 지울까요? 되돌릴 수 없어요.",
  deleteYes: "삭제",
  deleteNo: "취소",
  deleted: "대화를 지웠어요.",
  privacy: "개인정보 안내",
  errors: {
    network: "연결이 불안정해요. 잠시 후 다시 시도해 주세요.",
    rate: (s) => (s ? `너무 빨리 보냈어요. ${s}초 뒤에 다시 보내 주세요.` : "너무 빨리 보냈어요. 잠시 후 다시 보내 주세요."),
    threadLimit: "열린 대화가 너무 많아요. 기존 대화에서 이어서 보내 주세요.",
    tooLong: "메시지가 너무 길어요.",
    empty: "메시지를 입력해 주세요.",
    email: "이메일 주소를 확인해 주세요.",
    origin: "이 사이트에서는 채팅을 쓸 수 없어요.",
    gone: "이 대화는 더 이상 없어요.",
    generic: "문제가 생겼어요. 잠시 후 다시 시도해 주세요.",
  },
  connection: { live: "연결됨", polling: "연결됨 (느린 모드)", reconnecting: "다시 연결하는 중" },
  loading: "불러오는 중",
};

const en: Strings = {
  launcherOpen: "Open chat",
  launcherClose: "Close chat",
  unread: (n) => (n === 1 ? "1 new reply" : `${n} new replies`),
  frameTitle: "Chat",
  dialogTitle: "Contact us",
  close: "Close",
  greetingDefault: "Ask us anything. Replies arrive in this window.",
  placeholder: "Write a message",
  send: "Send",
  sending: "Sending",
  sent: "Sent",
  failed: "Not sent",
  retry: "Retry",
  you: "You",
  operator: "Team",
  system: "Notice",
  statusWaitingReply: "Waiting for a reply",
  statusReplied: "Reply received",
  statusClosed: "This conversation was closed. Send a message to reopen it.",
  charsLeft: (n) => `${n} characters left`,
  emailToggle: "Get an email when we reply (optional)",
  emailLabel: "Email address",
  emailHelp: "We only send a notice that a reply arrived. The email never contains your conversation.",
  emailSave: "Turn on",
  emailOn: "Email notice on",
  emailOff: "Turn off",
  emailSaved: "Email notice turned on",
  deleteConversation: "Delete conversation",
  deleteConfirm: "Delete this conversation? This can't be undone.",
  deleteYes: "Delete",
  deleteNo: "Cancel",
  deleted: "Conversation deleted.",
  privacy: "Privacy",
  errors: {
    network: "Connection problem. Please try again in a moment.",
    rate: (s) => (s ? `Too many messages. Try again in ${s} seconds.` : "Too many messages. Try again shortly."),
    threadLimit: "Too many open conversations. Please continue an existing one.",
    tooLong: "That message is too long.",
    empty: "Please write a message.",
    email: "Please check the email address.",
    origin: "Chat isn't available on this site.",
    gone: "This conversation no longer exists.",
    generic: "Something went wrong. Please try again.",
  },
  connection: { live: "Connected", polling: "Connected (slow mode)", reconnecting: "Reconnecting" },
  loading: "Loading",
};

export const STRINGS: Record<Lang, Strings> = { ko, en };

/** `data-lang` wins ("ko" | "en"); otherwise the first browser language decides; default English. */
export function pickLang(dataLang: string | null | undefined, languages: readonly string[]): Lang {
  const forced = (dataLang ?? "").trim().toLowerCase();
  if (forced === "ko" || forced === "en") return forced;
  for (const l of languages) {
    const base = l.toLowerCase().split("-")[0];
    if (base === "ko") return "ko";
    if (base === "en") return "en";
  }
  return "en";
}

export function strings(lang: Lang): Strings {
  return STRINGS[lang];
}
