// The identity key signs tokens on the site's server (PROTOCOL.md §8); the browser SDK must refuse it
// like the admin secret key. Fake keys are built at runtime so no key-shaped literal sits in the file.
import { describe, expect, it } from "vitest";
import { init, isMessengerError } from "../src/index.js";

const BASE = "https://relay.example.com";
const fakeIdentityKey = () => "fms_" + "ik_" + "x".repeat(43);

describe("identity key guard", () => {
  it("refuses an identity key passed as the site key", () => {
    let caught: unknown = null;
    try {
      init({ site: fakeIdentityKey(), baseUrl: BASE });
    } catch (err) {
      caught = err;
    }
    expect(isMessengerError(caught)).toBe(true);
    expect((caught as { code: string }).code).toBe("secret_key_in_browser");
    // The message names the kind of key, never the value.
    expect((caught as Error).message).not.toContain("x".repeat(10));
  });

  it("refuses it with surrounding whitespace too", () => {
    expect(() => init({ site: `  ${fakeIdentityKey()}\n`, baseUrl: BASE })).toThrowError(/identity key/);
  });
});
