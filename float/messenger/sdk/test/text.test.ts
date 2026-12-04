import { describe, expect, it } from "vitest";
import { MessengerError } from "../src/errors.js";
import { checkDisplayName, checkEmail, checkMessageText, codePointLength, normalizeText } from "../src/text.js";

describe("text rules (§5)", () => {
  it("replaces lone surrogates, normalizes newlines, strips controls and bidi, NFC, trims", () => {
    const input = "  a\uD800b\r\nc\rd\u0000e\u0007\u007F\u0085f‮g⁦hé  ";
    expect(normalizeText(input)).toBe("a�b\nc\nd" + "efghé");
  });

  it("keeps tabs and newlines inside text", () => {
    expect(normalizeText("a\tb\nc")).toBe("a\tb\nc");
  });

  it("keeps markup as plain characters", () => {
    expect(normalizeText("<b>hi</b>")).toBe("<b>hi</b>");
  });

  it("counts code points, not UTF-16 units", () => {
    expect(codePointLength("😀😀")).toBe(2);
    expect("😀😀".length).toBe(4);
  });

  it("rejects empty text after normalization", () => {
    expect(() => checkMessageText(" \u0000‮ ")).toThrowError(MessengerError);
    try {
      checkMessageText("   ");
    } catch (e) {
      expect((e as MessengerError).code).toBe("invalid_text");
    }
  });

  it("accepts exactly 2000 code points and rejects 2001", () => {
    expect(checkMessageText("😀".repeat(2000))).toHaveLength(4000);
    try {
      checkMessageText("a".repeat(2001));
      expect.unreachable();
    } catch (e) {
      expect((e as MessengerError).code).toBe("text_too_long");
    }
  });

  it("display name: newlines become spaces, 80 code point cap", () => {
    expect(checkDisplayName("Kim\nLee\tPark")).toBe("Kim Lee Park");
    expect(() => checkDisplayName("x".repeat(81))).toThrowError(/80/);
  });

  it("email shape check", () => {
    expect(checkEmail(" a@b.example ")).toBe("a@b.example");
    for (const bad of ["", "a", "@b", "a@", "a@@b", "a b@c", `${"x".repeat(250)}@b.co`]) {
      expect(() => checkEmail(bad)).toThrowError(MessengerError);
    }
  });
});
