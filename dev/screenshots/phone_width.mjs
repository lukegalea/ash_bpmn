// SPDX-FileCopyrightText: 2026 Luke Galea
// SPDX-License-Identifier: MIT
//
// Opens the designer and an instance in the viewer at a phone's width (390 px)
// and fails when either page is wider than the screen, naming what reaches past
// its edge. The canvas scrolls inside its own frame, so it never counts.
// Requires the demo app to be running:
//
//     mix dev.setup && mix dev.assets && mix dev.server
//     node dev/screenshots/phone_width.mjs
//
// With SHOTS=<dir> it also writes each page's picture there, as
// phone-<page>.png, for a reviewer to look at.

import { chromium } from "playwright";

const base = process.env.BASE_URL || "http://localhost:4008";
const PHONE = { width: 390, height: 844 };

const browser = await chromium.launch(
  process.env.CHROMIUM ? { executablePath: process.env.CHROMIUM } : {},
);
const page = await browser.newPage({ viewport: PHONE });

// The widest page there is, and the leaves past the right edge.
const tooWide = () =>
  page.evaluate((screen) => {
    const width = document.documentElement.scrollWidth;
    if (width <= screen) return null;
    const past = (el) => el.getBoundingClientRect().right > screen + 1;
    const found = [...document.querySelectorAll("body *")]
      .filter((el) => past(el) && ![...el.children].some(past))
      .filter((el) => !el.closest(".djs-container, .ash-bpmn-canvas-frame"))
      .slice(0, 5)
      .map((el) => `<${el.localName}> ${(el.textContent ?? "").trim().replace(/\s+/g, " ").slice(0, 50)}`);
    return `${width} px: ${found.join("; ")}`;
  }, PHONE.width);

const pages = [{ name: "designer", path: "/designer" }];

// The first instance the demo lists, in the viewer.
await page.goto(`${base}/instances`, { waitUntil: "networkidle" });
const instance = await page.locator('a[href^="/instances/"]').first().getAttribute("href");
if (instance) pages.push({ name: "viewer", path: instance });

const failures = [];

for (const { name, path } of pages) {
  await page.goto(`${base}${path}`, { waitUntil: "networkidle" });
  await page.waitForSelector(".djs-container svg", { timeout: 20_000 });
  await page.waitForTimeout(800);
  const wide = await tooWide();
  console.log(`${path}: ${wide ?? `fits ${PHONE.width} px`}`);
  if (wide) failures.push(`${path} is wider than the screen: ${wide}`);
  if (process.env.SHOTS) await page.screenshot({ path: `${process.env.SHOTS}/phone-${name}.png` });
}

await browser.close();

if (instance === null) failures.push("the demo lists no instance to open in the viewer");
if (failures.length) {
  console.error(failures.join("\n"));
  process.exit(1);
}
