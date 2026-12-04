// Shared text corpus for XSS / normalization tests (PROTOCOL.md §5). Used by the relay unit tests and
// the conformance suite. `expect` is the exact text a conforming backend returns; null = must be refused
// with invalid_text.

export interface CorpusCase {
  name: string;
  input: string;
  expect: string | null;
}

const XSS_VERBATIM = [
  "<script>alert(1)</script>",
  "<img src=x onerror=alert(1)>",
  "<svg/onload=alert(1)>",
  '"><script>alert(document.cookie)</script>',
  "javascript:alert(1)",
  "<a href=\"javascript:alert(1)\">click</a>",
  "<iframe srcdoc=\"<script>alert(1)</script>\"></iframe>",
  "<style>body{display:none}</style>",
  "{{constructor.constructor('alert(1)')()}}",
  "${alert(1)}",
  "<b>bold</b> &amp; &lt;not an entity&gt; &#x3C;script&#x3E;",
  "</textarea><script>alert(1)</script>",
  "<math><mtext><table><mglyph><style><img src=x onerror=alert(1)>",
  "'; DROP TABLE messages; --",
  "\" OR 1=1 --",
  "%3Cscript%3Ealert(1)%3C%2Fscript%3E",
  "data:text/html;base64,PHNjcmlwdD5hbGVydCgxKTwvc2NyaXB0Pg==",
  "\\u003cscript\\u003e",
  "<!--#exec cmd=\"ls\"-->",
  "[link](javascript:alert(1)) **md** `code`",
];

export const TEXT_CORPUS: CorpusCase[] = [
  ...XSS_VERBATIM.map((s, i) => ({ name: `xss-${i}`, input: s, expect: s })),
  { name: "crlf", input: "line1\r\nline2\rline3", expect: "line1\nline2\nline3" },
  { name: "tab-kept", input: "a\tb", expect: "a\tb" },
  { name: "nul-stripped", input: "a\u0000b", expect: "ab" },
  { name: "c0-stripped", input: "a\u0001\u0007\u0008\u000B\u000C\u001Bb", expect: "ab" },
  { name: "del-c1-stripped", input: "a\u007F\u0085\u009Fb", expect: "ab" },
  { name: "bidi-override-stripped", input: "invoice‮fdp.exe", expect: "invoicefdp.exe" },
  { name: "bidi-isolates-stripped", input: "⁦a⁧b⁨c⁩", expect: "abc" },
  { name: "lone-high-surrogate", input: "a\uD800b", expect: "a�b" },
  { name: "lone-low-surrogate", input: "a\uDC00b", expect: "a�b" },
  { name: "nfc", input: "é", expect: "é" },
  { name: "hangul-nfc", input: "가", expect: "가" },
  { name: "trim", input: "  \n hi \n  ", expect: "hi" },
  { name: "emoji", input: "👍🏽 ok 👨‍👩‍👧", expect: "👍🏽 ok 👨‍👩‍👧" },
  { name: "rtl-text-kept", input: "שלום مرحبا", expect: "שלום مرحبا" },
  { name: "korean", input: "배송 언제 와요?", expect: "배송 언제 와요?" },
  { name: "zero-width-space-stripped", input: "a\u200Bb", expect: "ab" },
  { name: "lrm-rlm-alm-stripped", input: "a\u200E\u200F\u061Cb", expect: "ab" },
  { name: "bom-stripped", input: "\uFEFFhi\uFEFF", expect: "hi" },
  { name: "line-paragraph-separators-stripped", input: "a\u2028b\u2029c", expect: "abc" },
  { name: "zwj-zwnj-kept", input: "a\u200Cb\u200Dc", expect: "a\u200Cb\u200Dc" },
  { name: "json-breakers", input: "\"}]{\\\"", expect: "\"}]{\\\"" },
  { name: "only-controls", input: "\u0000\u0001‮", expect: null },
  { name: "only-whitespace", input: " \n\t ", expect: null },
  { name: "empty", input: "", expect: null },
];

/** Deterministic pseudo-random strings for fuzzing (mulberry32). */
export function fuzzStrings(count: number, seed = 1234): string[] {
  let a = seed >>> 0;
  const rand = () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  const pool = [
    "a", "Z", "0", " ", "\n", "\r", "\t", "<", ">", "&", '"', "'", "/", "\\", "`", "=",
    "\u0000", "\u0007", "\u001B", "\u007F", "\u0085", "‪", "‮", "⁦", "⁩",
    "\u200B", "\u200D", "\u2028", "\u061C", "é", "é", "😀", "\uD800", "\uDC00", "가", "가", "ﷺ", "﻿",
  ];
  const out: string[] = [];
  for (let i = 0; i < count; i++) {
    const len = 1 + Math.floor(rand() * 40);
    let s = "";
    for (let j = 0; j < len; j++) s += pool[Math.floor(rand() * pool.length)];
    out.push(s);
  }
  return out;
}

/** Reference normalization, mirrors PROTOCOL.md §5 step by step. */
export function referenceNormalize(input: string): string {
  return input
    .replace(/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?<![\uD800-\uDBFF])[\uDC00-\uDFFF]/g, "�")
    .replace(/\r\n?/g, "\n")
    .replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F\u007F\u0080-\u009F]/g, "")
    .replace(/[‪-‮⁦-⁩]/g, "")
    .replace(/[\u200B\u200E\u200F\u061C\uFEFF\u2028\u2029]/g, "")
    .normalize("NFC")
    .trim();
}
