// End-to-end: a host page on one origin embeds widget.js from a fake relay on another origin.
// Checks the visitor flow, an owner reply arriving live, keyboard use, and axe (WCAG 2.1 AA).
import AxeBuilder from "@axe-core/playwright";
import { expect, test } from "@playwright/test";
import type { Frame, Page } from "@playwright/test";
import { startFakeRelay, startHostPage, startWidgetHost } from "../demo/fake-relay.mjs";

const SITE = "fms_pk_abcd2345efgh_e2e0000key";
const RELAY_PORT = 18787;
const HOST_PORT = 15173;
const CDN_PORT = 18788;
const CDN = `http://localhost:${CDN_PORT}`;
const RELAY = `http://localhost:${RELAY_PORT}`;
const HOST = `http://127.0.0.1:${HOST_PORT}`;

const html = (lang: string) => `<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1"><title>Host page</title>
<meta http-equiv="Content-Security-Policy" content="default-src 'self'; script-src ${CDN}; frame-src ${CDN}; style-src 'self'">
</head><body><main><h1>Example Shop</h1><p>Host page content.</p></main>
<script src="${CDN}/widget/widget.js" data-site="${SITE}" data-relay="${RELAY}" data-lang="${lang}" async></script></body></html>`;

type Server = { close(): Promise<void> };
let relay: Server & { url: string };
let host: Server;
let cdn: Server;

test.beforeAll(async () => {
  relay = await startFakeRelay({ port: RELAY_PORT, siteKey: SITE, allowedOrigins: [HOST, CDN] });
  cdn = await startWidgetHost({ port: CDN_PORT });
  host = await startHostPage({ port: HOST_PORT, html: html("ko") });
});

test.afterAll(async () => {
  await Promise.all([relay.close(), host.close(), cdn.close()]);
});

async function openPanel(page: Page): Promise<Frame> {
  await page.goto(HOST);
  await page.getByRole("button", { name: "문의 채팅 열기" }).click();
  const launcher = page.locator("button.fm-launcher");
  await expect(launcher).toHaveAttribute("aria-expanded", "true");
  await expect(launcher).toHaveAttribute("aria-label", "문의 채팅 닫기"); // hidden under the full-screen panel on mobile
  const handle = await page.locator("iframe").elementHandle();
  const frame = await handle?.contentFrame();
  if (!frame) throw new Error("panel frame missing");
  await frame.waitForSelector("[role=dialog]");
  return frame;
}

test("visitor sends, owner reply arrives live, text is escaped", async ({ page, request }) => {
  const errors: string[] = [];
  page.on("pageerror", (e) => errors.push(e.message));
  page.on("console", (m) => {
    if (m.type() === "error") errors.push(m.text());
  });
  const frame = await openPanel(page);
  await expect(frame.locator("#fm-title")).toHaveText("Example Shop");
  await frame.locator("#fm-input").fill("<img src=x onerror=alert(1)> 배송 언제 와요?");
  await frame.locator("#fm-input").press("Enter");
  await expect(frame.locator(".fm-visitor .fm-text").first()).toHaveText("<img src=x onerror=alert(1)> 배송 언제 와요?");
  await expect(frame.locator(".fm-status")).toHaveText("답장 대기 중");
  expect(await frame.locator(".fm-list img").count()).toBe(0);

  await request.post(`${RELAY}/__test/reply`, { data: { text: "오늘 보내요 https://shop.example.com/track" } });
  await expect(frame.locator(".fm-owner .fm-text")).toHaveText("오늘 보내요 https://shop.example.com/track");
  await expect(frame.locator(".fm-owner a")).toHaveAttribute("href", "https://shop.example.com/track");
  await expect(frame.locator(".fm-status")).toHaveText("답장 도착");
  expect(errors).toEqual([]);
});

test("keyboard: Esc closes and focus returns to the launcher; no cookies set", async ({ page, context }) => {
  const frame = await openPanel(page);
  await frame.locator("#fm-input").focus();
  await page.keyboard.press("Escape");
  const launcher = page.getByRole("button", { name: "문의 채팅 열기" });
  await expect(launcher).toHaveAttribute("aria-expanded", "false");
  await expect(launcher).toBeFocused();
  expect(await context.cookies()).toEqual([]);
});

test("axe: host page with widget open has no WCAG A/AA violations; panel too", async ({ page }) => {
  const frame = await openPanel(page);
  await frame.locator("#fm-input").fill("hello");
  await frame.locator("#fm-input").press("Enter");
  await expect(frame.locator(".fm-status")).not.toBeEmpty();
  const results = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"]).analyze();
  expect(results.violations.map((v) => `${v.id}: ${v.nodes.map((n) => n.target.join(" ")).join(", ")}`)).toEqual([]);
});

test("mobile: panel fills the viewport", async ({ page }, info) => {
  test.skip(info.project.name !== "mobile", "mobile only");
  await openPanel(page);
  const box = await page.locator("iframe").boundingBox();
  const vp = page.viewportSize();
  expect({ w: Math.round(box?.width ?? 0), h: Math.round(box?.height ?? 0), x: box?.x, y: box?.y }).toEqual({
    w: vp?.width,
    h: vp?.height,
    x: 0,
    y: 0,
  });
});

test("keyboard: Tab stays inside the open panel (focus trap)", async ({ page }) => {
  const frame = await openPanel(page);
  await frame.locator("#fm-input").focus();
  for (let i = 0; i < 12; i++) {
    await page.keyboard.press(i % 3 === 0 ? "Shift+Tab" : "Tab");
    expect(await frame.evaluate(() => document.querySelector("[role=dialog]")?.contains(document.activeElement) ?? false)).toBe(true);
  }
});

test("axe in dark mode, with an owner reply holding a link", async ({ page, request }) => {
  await page.emulateMedia({ colorScheme: "dark" });
  const frame = await openPanel(page);
  await frame.locator("#fm-input").fill("dark");
  await frame.locator("#fm-input").press("Enter");
  await expect(frame.locator(".fm-status")).toHaveText("답장 대기 중");
  await request.post(`${RELAY}/__test/reply`, { data: { text: "see https://shop.example.com/track" } });
  await expect(frame.locator(".fm-owner a")).toBeVisible();
  const results = await new AxeBuilder({ page }).withTags(["wcag2a", "wcag2aa", "wcag21a", "wcag21aa"]).analyze();
  expect(results.violations.map((v) => v.id)).toEqual([]);
});
