// The two download doorways: where each one sends a person, and what each one records.
// Run: node --test functions/windows-download.test.mjs
import test from "node:test";
import assert from "node:assert/strict";
import { onRequest as macDownload } from "./download.js";
import { onRequest as windowsDownload } from "./windows/download.js";

const MAC = "https://github.com/saurabhav88/EnviousWispr/releases/latest/download/EnviousWispr.dmg";
const WINDOWS = "https://github.com/Envious-Labs-LLC/enviouswispr-windows/releases/latest/download/EnviousWispr-Setup.exe";
const EDGE =
  "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36 Edg/143.0.0.0";

async function press(handler, url, { method = "GET", capture = async () => new Response("{}"), waitUntil } = {}) {
  const sent = [];
  const pending = [];
  const realFetch = globalThis.fetch;
  globalThis.fetch = (address, options) => {
    sent.push({ address, body: JSON.parse(options.body) });
    return capture();
  };
  try {
    const request = new Request(url, {
      method,
      headers: { "User-Agent": EDGE, Referer: "https://enviouswispr.com/windows/" },
    });
    const response = await handler({ request, waitUntil: waitUntil ?? ((work) => pending.push(work)) });
    await Promise.all(pending);
    return { response, sent };
  } finally {
    globalThis.fetch = realFetch;
  }
}

function assertRedirect(response, target) {
  assert.equal(response.status, 302);
  assert.equal(response.headers.get("Location"), target);
  assert.equal(response.headers.get("Cache-Control"), "no-store");
}

test("a Windows download goes to Setup and is recorded under its own name", async () => {
  const { response, sent } = await press(
    windowsDownload,
    "https://enviouswispr.com/windows/download?source=onsite&placement=windows-hero",
  );
  assertRedirect(response, WINDOWS);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].body.event, "windows_download_redirect");
  assert.equal(sent[0].body.properties.app, "enviouswispr-windows");
  assert.equal(sent[0].body.properties.placement, "windows-hero");
  assert.equal(sent[0].body.properties.page, "/windows/");
  assert.equal(sent[0].body.properties.$os, "Windows");
});

test("a Mac download keeps its address, event name and app name", async () => {
  const { response, sent } = await press(macDownload, "https://enviouswispr.com/download?source=onsite&placement=nav");
  assertRedirect(response, MAC);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].body.event, "download_redirect");
  assert.equal(sent[0].body.properties.app, "enviouswispr");
});

test("the download starts even when nothing can be recorded", async () => {
  const url = "https://enviouswispr.com/windows/download";
  const offline = await press(windowsDownload, url, { capture: () => Promise.reject(new Error("offline")) });
  assertRedirect(offline.response, WINDOWS);
  const broken = await press(windowsDownload, url, {
    waitUntil: () => {
      throw new Error("no waitUntil");
    },
  });
  assertRedirect(broken.response, WINDOWS);
});

test("a HEAD request is redirected and not recorded", async () => {
  const { response, sent } = await press(windowsDownload, "https://enviouswispr.com/windows/download", { method: "HEAD" });
  assertRedirect(response, WINDOWS);
  assert.equal(sent.length, 0);
});

import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

test("SiteServices captures windows_download_clicked for /windows/download links without touching /download", async () => {
  const testDir = path.dirname(fileURLToPath(import.meta.url));
  const servicesPath = path.resolve(testDir, "../src/components/SiteServices.astro");
  const services = fs.readFileSync(servicesPath, "utf8");
  const scriptMatch = services.match(/<script>([\s\S]*?)<\/script>/i);
  assert.ok(scriptMatch, "SiteServices must contain a script block");
  const body = scriptMatch[1].replace(/import\s*\{[\s\S]*?\}\s*from\s*'[^']+';/, "");
  const playAttr = await import("../src/utils/play-attribution.js");

  const listeners = { click: [], auxclick: [] };
  const captured = [];
  const context = {
    document: {
      referrer: "",
      createElement: () => ({}),
      getElementsByTagName: () => [{ parentNode: { insertBefore: () => {} } }],
      head: { appendChild: () => {} },
      querySelectorAll: () => [],
      addEventListener: (ev, fn) => {
        if (!listeners[ev]) listeners[ev] = [];
        listeners[ev].push(fn);
      },
    },
    URL,
    setTimeout: () => {},
    location: {
      href: "https://enviouswispr.com/windows/",
      search: "",
      hostname: "enviouswispr.com",
      pathname: "/windows/",
    },
    addEventListener: () => {},
    removeEventListener: () => {},
    performance: { getEntriesByType: () => [{ type: "navigate" }] },
    sessionStorage: { getItem: () => null, setItem: () => {}, removeItem: () => {} },
    STORAGE_KEY: playAttr.STORAGE_KEY,
    isSameSiteContinuation: playAttr.isSameSiteContinuation,
    resolveVisitAttribution: playAttr.resolveVisitAttribution,
    buildPlayTarget: playAttr.buildPlayTarget,
  };
  context.window = context;
  vm.runInNewContext(body, context);
  context.posthog.capture = (name, props) => captured.push([name, props]);

  const makeLink = ({ href, dataset = {}, closestMatch = null }) => ({
    href,
    dataset,
    closest: (selector) => (selector === closestMatch ? {} : null),
  });

  const winHeroLink = makeLink({
    href: "https://enviouswispr.com/windows/download?source=onsite&placement=windows-hero",
  });
  for (const fn of listeners.click) {
    fn({ type: "click", target: { closest: (sel) => (sel === 'a[href^="/windows/download"]' ? winHeroLink : null) } });
  }

  const winNavLink = makeLink({
    href: "https://enviouswispr.com/windows/download?source=onsite",
    closestMatch: "nav",
  });
  for (const fn of listeners.auxclick) {
    fn({ type: "auxclick", button: 1, target: { closest: (sel) => (sel === 'a[href^="/windows/download"]' ? winNavLink : null) } });
  }

  const macLink = makeLink({
    href: "https://enviouswispr.com/download?source=onsite",
    dataset: { downloadSource: "hero" },
  });
  for (const fn of listeners.click) {
    fn({ type: "click", target: { closest: (sel) => (sel === 'a[href^="/download"]' ? macLink : null) } });
  }

  assert.equal(winHeroLink.href, "https://enviouswispr.com/windows/download?source=onsite&placement=windows-hero");
  assert.equal(winNavLink.href, "/windows/download?source=onsite&placement=nav");
  assert.deepEqual(JSON.parse(JSON.stringify(captured)), [
    ["windows_download_clicked", { app: "enviouswispr-windows", source: "windows-hero", page: "/windows/" }],
    ["windows_download_clicked", { app: "enviouswispr-windows", source: "nav", page: "/windows/" }],
    ["download_clicked", { source: "hero", page: "/windows/" }],
  ]);
});
