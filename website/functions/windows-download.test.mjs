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
