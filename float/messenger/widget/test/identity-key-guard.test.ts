// The identity key signs tokens on the site's server (PROTOCOL.md §8); the widget must refuse it in
// data-site like the admin secret key. Fake keys are built at runtime so no key-shaped literal sits here.
import { describe, expect, it } from "vitest";
import { readOptions } from "../src/loader";

const fakeIdentityKey = () => "fms_" + "ik_" + "x".repeat(43);

function script(site: string): HTMLScriptElement {
  const s = document.createElement("script");
  s.src = "https://cdn.example.com/widget/widget.js";
  s.dataset.site = site;
  s.dataset.relay = "https://relay.example.com";
  return s;
}

describe("identity key guard", () => {
  it("refuses an identity key in data-site", () => {
    const r = readOptions(script(fakeIdentityKey()), []);
    expect(r).toMatchObject({ error: expect.stringContaining("identity key") });
    expect("options" in r).toBe(false);
  });

  it("the error never echoes the key", () => {
    const r = readOptions(script(fakeIdentityKey()), []) as { error: string };
    expect(r.error).not.toContain("x".repeat(10));
  });
});
