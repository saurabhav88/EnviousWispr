import { test } from "node:test";
import assert from "node:assert/strict";
import worker, { DownloadCounter, deleteRetiredIpMarkers, notAMacPerson, notAWindowsPerson, pruneOldDeliveryRecords } from "../src/index.js";

class FakeStorage {
  constructor(initialMap = new Map()) {
    this.map = initialMap;
  }
  async get(key) {
    return this.map.get(key);
  }
  async put(keyOrEntries, maybeValue) {
    if (typeof keyOrEntries === "string") {
      this.map.set(keyOrEntries, maybeValue);
      return;
    }
    const entries = Object.entries(keyOrEntries);
    if (entries.length > 128) {
      throw new RangeError(`Exceeded Cloudflare 128-entry put limit: ${entries.length}`);
    }
    for (const [k, v] of entries) {
      this.map.set(k, v);
    }
  }
  async list({ prefix, limit } = {}) {
    const result = new Map();
    for (const [k, v] of this.map.entries()) {
      if (prefix && !k.startsWith(prefix)) continue;
      result.set(k, v);
      if (limit && result.size >= limit) break;
    }
    return result;
  }
  async delete(keyOrKeys) {
    const keys = Array.isArray(keyOrKeys) ? keyOrKeys : [keyOrKeys];
    if (keys.length > 128) {
      throw new RangeError(`Exceeded Cloudflare 128-entry delete limit: ${keys.length}`);
    }
    for (const k of keys) {
      this.map.delete(k);
    }
  }
  async transaction(fn) {
    const staged = new FakeStorage(new Map(this.map));
    const result = await fn(staged);
    this.map = staged.map;
    return result;
  }
}

function makeCounter(env = {}) {
  const storage = new FakeStorage();
  // Sufficient for sequential tests: no other request is ever actually
  // in flight, so a pass-through is equivalent to the real serialized
  // behavior. The dedicated concurrency test below uses a genuinely
  // serializing implementation instead.
  const ctx = { storage, blockConcurrencyWhile: (fn) => fn() };
  const counter = new DownloadCounter(ctx, {
    DISCORD_WEBHOOK_URL: "https://discord.com/api/webhooks/test",
    IP_HASH_SECRET: "test-secret",
    ...env,
  });
  return { counter, storage };
}

function makeSerializingCounter(env = {}) {
  const storage = new FakeStorage();
  let chain = Promise.resolve();
  const ctx = {
    storage,
    blockConcurrencyWhile(fn) {
      const result = chain.then(() => fn());
      chain = result.then(
        () => {},
        () => {},
      );
      return result;
    },
  };
  const counter = new DownloadCounter(ctx, {
    DISCORD_WEBHOOK_URL: "https://discord.com/api/webhooks/test",
    IP_HASH_SECRET: "test-secret",
    ...env,
  });
  return { counter, storage };
}

function countRequest(body) {
  return new Request("https://do/count", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}

function seedRequest(total) {
  return new Request("https://do/seed", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ total }),
  });
}

function mockFetch(responder) {
  const original = globalThis.fetch;
  const calls = [];
  globalThis.fetch = async (url, init) => {
    calls.push({ url, init });
    return responder(calls.length);
  };
  return {
    calls,
    restore: () => {
      globalThis.fetch = original;
    },
  };
}

function onSiteEvent(overrides = {}) {
  return {
    eventId: "evt-1",
    event: "download_clicked",
    ip: "1.2.3.4",
    city: "Springfield",
    country: "United States",
    countryCode: "US",
    referrer: "https://google.com",
    page: "/",
    browser: "Chrome",
    os: "Mac OS X",
    lang: "en-US",
    ...overrides,
  };
}

test("on-site download_clicked always qualifies, even with excludedReason set", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent({ excludedReason: "bot" })));
    const body = await res.json();
    assert.equal(body.counted, true);
    assert.equal(body.total, 1);
  } finally {
    mock.restore();
  }
});

test("off-site download_redirect with non-empty excludedReason is excluded", async () => {
  const { counter, storage } = makeCounter();
  const res = await counter.fetch(
    countRequest({ eventId: "evt-2", event: "download_redirect", excludedReason: "bot", ip: "5.6.7.8" }),
  );
  const body = await res.json();
  assert.deepEqual(body, { counted: false, reason: "excluded" });
  assert.equal(storage.map.get("counter"), undefined);
});

test("an on-site download_redirect (source_bucket=onsite) is excluded: the client click already counted it (#2953)", async () => {
  const { counter, storage } = makeCounter();
  const res = await counter.fetch(
    countRequest({ eventId: "evt-onsite", event: "download_redirect", excludedReason: "", ip: "5.6.7.8", sourceBucket: "onsite" }),
  );
  const body = await res.json();
  assert.deepEqual(body, { counted: false, reason: "excluded" });
  assert.equal(storage.map.get("counter"), undefined);
});

test("off-site download_redirect with empty excludedReason qualifies", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 200 }));
  try {
    const res = await counter.fetch(
      countRequest({
        eventId: "evt-3",
        event: "download_redirect",
        excludedReason: "",
        ip: "5.6.7.8",
        sourceBucket: "reddit",
        country: "Canada",
        referrer: "https://reddit.com/r/foo",
      }),
    );
    const body = await res.json();
    assert.equal(body.counted, true);
    assert.equal(body.total, 1);
  } finally {
    mock.restore();
  }
});

test("new event increments counter atomically and posts to Discord", async () => {
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent()));
    const body = await res.json();
    assert.equal(body.total, 1);
    assert.equal(storage.map.get("counter"), 1);
    assert.equal(storage.map.get("delivery:evt-1").status, "delivered");
    assert.equal(mock.calls.length, 1);
  } finally {
    mock.restore();
  }
});

test("retry of a delivered eventId returns the stored total without re-posting", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent()));
    const res = await counter.fetch(countRequest(onSiteEvent()));
    const body = await res.json();
    assert.deepEqual(body, { counted: true, total: 1, reason: "already-delivered" });
    assert.equal(mock.calls.length, 1, "must not re-post a delivered event");
  } finally {
    mock.restore();
  }
});

test("retry of a failed (permanent 4xx) eventId returns discord-rejected without re-posting", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 400 }));
  try {
    const first = await counter.fetch(countRequest(onSiteEvent()));
    assert.equal((await first.json()).reason, "discord-rejected");
    const second = await counter.fetch(countRequest(onSiteEvent()));
    const body = await second.json();
    assert.deepEqual(body, { counted: true, total: 1, reason: "discord-rejected" });
    assert.equal(mock.calls.length, 1, "a permanent rejection must never be retried");
  } finally {
    mock.restore();
  }
});

test("a webhook config error (401/403/404) is treated as retryable, never marked permanently failed", async () => {
  for (const status of [401, 403, 404]) {
    const { counter, storage } = makeCounter();
    const mock = mockFetch(() => new Response(null, { status }));
    try {
      const res = await counter.fetch(countRequest(onSiteEvent()));
      assert.equal(res.status, 502, `status ${status} should return 502 (retryable), not a terminal 200`);
      const record = storage.map.get("delivery:evt-1");
      assert.equal(record.status, "pending", `status ${status} must stay pending, not become "failed"`);
      assert.equal(record.leaseUntil, 0);
    } finally {
      mock.restore();
    }
  }
});

test("once a webhook config error clears (e.g. secret fixed), a resumed retry can still deliver", async () => {
  const { counter, storage } = makeCounter();
  let attempt = 0;
  const mock = mockFetch(() => {
    attempt += 1;
    return new Response(null, { status: attempt === 1 ? 401 : 204 });
  });
  try {
    const first = await counter.fetch(countRequest(onSiteEvent()));
    assert.equal(first.status, 502);
    const second = await counter.fetch(countRequest(onSiteEvent()));
    const body = await second.json();
    assert.equal(body.counted, true);
    assert.equal(body.total, 1, "must resume with the original total, not re-increment");
    assert.equal(storage.map.get("delivery:evt-1").status, "delivered");
  } finally {
    mock.restore();
  }
});

test("a genuinely concurrent request for the same eventId gets 503 while the lease is held", async () => {
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent()));
    // Force the record back into "pending" with a live lease, simulating an
    // in-flight overlapping request.
    await storage.put("delivery:evt-1", { status: "pending", total: 1, leaseUntil: Date.now() + 10_000 });
    const res = await counter.fetch(countRequest(onSiteEvent()));
    assert.equal(res.status, 503);
  } finally {
    mock.restore();
  }
});

test("an expired lease on a pending record resumes using the stored total, not a new increment", async () => {
  const { counter, storage } = makeCounter();
  await storage.put("counter", 5);
  await storage.put("delivery:evt-1", { status: "pending", total: 6, leaseUntil: Date.now() - 1_000, createdAt: Date.now() });
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent()));
    const body = await res.json();
    assert.equal(body.total, 6, "must reuse the reserved total, not increment again");
    assert.equal(storage.map.get("counter"), 5, "counter must not be touched on a resumed retry");
  } finally {
    mock.restore();
  }
});

test("exhausted retries clear the lease to 0 and return 502", async () => {
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 500 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent()));
    assert.equal(res.status, 502);
    const record = storage.map.get("delivery:evt-1");
    assert.equal(record.status, "pending");
    assert.equal(record.leaseUntil, 0);
    assert.equal(mock.calls.length, 2, "must attempt exactly 2 Discord posts on repeated 5xx");
  } finally {
    mock.restore();
  }
});

test("a cleared lease lets the very next retry take over immediately", async () => {
  const { counter, storage } = makeCounter();
  let attempt = 0;
  const mock = mockFetch(() => {
    attempt += 1;
    return new Response(null, { status: attempt <= 2 ? 500 : 204 });
  });
  try {
    const first = await counter.fetch(countRequest(onSiteEvent()));
    assert.equal(first.status, 502);
    assert.equal(storage.map.get("delivery:evt-1").leaseUntil, 0);

    const second = await counter.fetch(countRequest(onSiteEvent()));
    const body = await second.json();
    assert.equal(body.counted, true);
    assert.equal(body.total, 1, "resumed retry must reuse the original reserved total");
    assert.equal(storage.map.get("counter"), 1, "counter must never be incremented twice for one event");
  } finally {
    mock.restore();
  }
});

// Sends the events in order through one counter and returns each answer.
async function answersFor(events) {
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const answers = [];
    for (const [i, event] of events.entries()) {
      const res = await counter.fetch(countRequest(onSiteEvent({ eventId: `evt-${i}`, ...event })));
      answers.push(await res.json());
    }
    return { answers, storage, posts: mock.calls.length };
  } finally {
    mock.restore();
  }
}

test("one person who clicks many times gives one count and one post", async () => {
  const click = { personId: "ada", ip: "9.9.9.9" };
  const { answers, storage, posts } = await answersFor([click, click, click]);
  assert.equal(answers[0].counted, true);
  assert.deepEqual(answers.slice(1), [
    { counted: false, reason: "duplicate" },
    { counted: false, reason: "duplicate" },
  ]);
  assert.equal(storage.map.get("counter"), 1, "a repeat must not reserve a second total");
  assert.equal(storage.map.get("delivery:evt-1"), undefined);
  assert.equal(posts, 1);
});

test("the same browser on a new network is a repeat, and so is a new browser on the same network", async () => {
  const { answers } = await answersFor([
    { personId: "ada", ip: "9.9.9.9" },
    { personId: "ada", ip: "8.8.8.8" },
    { personId: "ada-other-browser", ip: "9.9.9.9" },
  ]);
  assert.deepEqual(answers.map((a) => a.counted), [true, false, false]);
});

test("a repeat on a shared address does not mark its browser: that person counts at home, and so does a neighbour", async () => {
  const { answers } = await answersFor([
    { personId: "alice", ip: "1.1.1.1" },
    { personId: "ben", ip: "1.1.1.1" },
    { personId: "ben", ip: "2.2.2.2" },
    { personId: "alice", ip: "3.3.3.3" },
    { personId: "carol", ip: "3.3.3.3" },
  ]);
  assert.deepEqual(answers.map((r) => r.counted), [true, false, true, false, true]);
});

test("a repeat stays a repeat a year later", async (t) => {
  t.mock.timers.enable({ apis: ["Date"], now: Date.UTC(2026, 0, 1) });
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent({ eventId: "evt-first", personId: "ada" })));
    t.mock.timers.setTime(Date.UTC(2027, 0, 1));
    const res = await counter.fetch(countRequest(onSiteEvent({ eventId: "evt-later", personId: "ada" })));
    assert.deepEqual(await res.json(), { counted: false, reason: "duplicate" });
  } finally {
    mock.restore();
  }
});

test("a different person on a different network counts", async () => {
  const { answers } = await answersFor([
    { personId: "ada", ip: "1.1.1.1" },
    { personId: "ben", ip: "2.2.2.2" },
  ]);
  assert.deepEqual(answers.map((a) => a.total), [1, 2]);
});

test("a missing person id or address is skipped and never matches another missing one", async () => {
  const { answers, storage } = await answersFor([
    { personId: "", ip: "" },
    { personId: "", ip: "" },
    { ip: "" },
  ]);
  assert.deepEqual(answers.map((a) => a.counted), [true, true, true]);
  for (const key of storage.map.keys()) {
    assert.doesNotMatch(key, /^(person|address):/, "no marker may be written for a missing value");
  }
});

test("only keyed hashes of the person id and address are stored", async () => {
  const { storage } = await answersFor([{ personId: "ada", ip: "9.9.9.9" }]);
  const markers = [...storage.map.keys()].filter((k) => /^(person|address):/.test(k));
  assert.equal(markers.length, 2);
  for (const key of markers) assert.match(key, /^(person|address):[0-9a-f]{64}$/);
  const stored = JSON.stringify([...storage.map.entries()]);
  assert.ok(!stored.includes("ada") && !stored.includes("9.9.9.9"));
});

test("a phone, Windows or Linux click never counts or posts, and its owner still counts on a Mac later", async () => {
  const { answers, posts } = await answersFor([
    { personId: "phone", ip: "9.9.9.9", os: "iOS" },
    { personId: "ada", ip: "9.9.9.9", os: "Android" },
    { personId: "ada", ip: "9.9.9.9", os: "Windows" },
    { personId: "ada", ip: "9.9.9.9", os: "Linux" },
    { personId: "ada", ip: "9.9.9.9", os: "Mac OS X" },
  ]);
  assert.deepEqual(answers.slice(0, 4), Array(4).fill({ counted: false, reason: "not-mac" }));
  assert.equal(answers[4].total, 1);
  assert.equal(posts, 1);
});

test("a click on a preview site never counts or posts, on-site or through the doorway", async () => {
  const preview = "https://android-uat.enviouswispr.pages.dev/download?source=reddit";
  const { answers, posts } = await answersFor([
    { siteUrl: preview },
    { siteUrl: preview, event: "download_redirect", sourceBucket: "reddit" },
  ]);
  assert.deepEqual(answers, Array(2).fill({ counted: false, reason: "preview-site" }));
  assert.equal(posts, 0);
});

test("notAMacPerson: an unknown device or site counts, and only a real preview host is left out", () => {
  const mac = "Mac OS X";
  for (const os of [mac, "", null, undefined]) {
    assert.equal(notAMacPerson({ os, siteUrl: "https://enviouswispr.com/" }), null);
  }
  for (const siteUrl of ["", undefined, "not a url", "https://enviouswispr.com/?from=x.pages.dev", "https://notpages.dev/"]) {
    assert.equal(notAMacPerson({ os: mac, siteUrl }), null, String(siteUrl));
  }
  assert.equal(notAMacPerson({ os: mac, siteUrl: "https://a1b2.enviouswispr.pages.dev/" }), "preview-site");
});

test("a retry of a counted event resumes and is never mistaken for a repeat", async () => {
  const { counter, storage } = makeCounter();
  let attempt = 0;
  const mock = mockFetch(() => new Response(null, { status: (attempt += 1) <= 2 ? 500 : 204 }));
  const event = onSiteEvent({ personId: "ada" });
  try {
    assert.equal((await counter.fetch(countRequest(event))).status, 502);
    const retry = await (await counter.fetch(countRequest(event))).json();
    assert.deepEqual(retry, { counted: true, total: 1 });
    assert.equal(storage.map.get("counter"), 1);
  } finally {
    mock.restore();
  }
});

test("on-site message format matches the live Hog script's template", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent()));
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.equal(
      sent,
      ":tada: **Download #1!** Someone just grabbed EnviousWispr\n" +
        "> :flag_us: **Location:** Springfield, United States\n" +
        "> **Platform:** Mac OS X / Chrome\n" +
        "> **Referred by:** https://google.com\n" +
        "> **Page:** /\n" +
        "> **Language:** en-US",
    );
  } finally {
    mock.restore();
  }
});

test("on-site message omits the Language line when lang is absent", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent({ lang: "" })));
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.ok(!sent.includes("Language"));
  } finally {
    mock.restore();
  }
});

test("off-site message uses the Source label and omits Platform/Page/Language", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(
      countRequest({
        eventId: "evt-off",
        event: "download_redirect",
        excludedReason: "",
        ip: "8.8.8.8",
        country: "Germany",
        sourceBucket: "reddit",
        referrer: "$direct",
      }),
    );
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.equal(
      sent,
      ":tada: **Download #1!** Someone just grabbed EnviousWispr\n" +
        "> **Location:** Germany\n" +
        "> **Source:** Reddit\n" +
        "> **Referred by:** Direct visit",
    );
  } finally {
    mock.restore();
  }
});

test("off-site message ends with the Campaign line when the redirect carried utm_campaign (#2990)", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(
      countRequest({
        eventId: "evt-yt",
        event: "download_redirect",
        excludedReason: "",
        ip: "8.8.4.4",
        country: "Germany",
        sourceBucket: "youtube",
        referrer: "https://www.youtube.com/",
        campaign: "enviouswispr-202609-live-demo",
      }),
    );
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.equal(
      sent,
      ":tada: **Download #1!** Someone just grabbed EnviousWispr\n" +
        "> **Location:** Germany\n" +
        "> **Source:** YouTube\n" +
        "> **Referred by:** https://www.youtube.com/\n" +
        "> **Campaign:** enviouswispr-202609-live-demo",
    );
  } finally {
    mock.restore();
  }
});

test("on-site message ends with the Campaign line after Language when the click carried utm_campaign (#2990)", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent({ campaign: "enviouswispr-evergreen-directory" })));
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.equal(
      sent,
      ":tada: **Download #1!** Someone just grabbed EnviousWispr\n" +
        "> :flag_us: **Location:** Springfield, United States\n" +
        "> **Platform:** Mac OS X / Chrome\n" +
        "> **Referred by:** https://google.com\n" +
        "> **Page:** /\n" +
        "> **Language:** en-US\n" +
        "> **Campaign:** enviouswispr-evergreen-directory",
    );
  } finally {
    mock.restore();
  }
});

test("an empty or missing campaign prints no Campaign line on either shape (#2990)", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent({ eventId: "evt-c1", ip: "1.1.1.1", campaign: "" })));
    await counter.fetch(
      countRequest({
        eventId: "evt-c2",
        event: "download_redirect",
        excludedReason: "",
        ip: "1.1.1.2",
        country: "France",
        sourceBucket: "reddit",
      }),
    );
    for (const call of mock.calls) {
      const sent = JSON.parse(call.init.body).content;
      assert.ok(!sent.includes("Campaign"), `unexpected Campaign line in: ${sent}`);
    }
  } finally {
    mock.restore();
  }
});

test("campaign cannot inject formatting or extra card lines in either shape (#2990)", async () => {
  for (const event of ["download_clicked", "download_redirect"]) {
    const { counter } = makeCounter();
    const mock = mockFetch(() => new Response(null, { status: 204 }));
    try {
      await counter.fetch(
        countRequest(onSiteEvent({ event, sourceBucket: "youtube", campaign: "**sale**\n> fake" })),
      );
      const lines = JSON.parse(mock.calls[0].init.body).content.split("\n");
      assert.equal(lines.at(-1), "> **Campaign:** \\*\\*sale\\*\\* \\> fake", event);
      assert.equal(lines.filter((l) => l.startsWith("> **Campaign:**")).length, 1, event);
    } finally {
      mock.restore();
    }
  }
});

test("no event field can add card lines, formatting or a disguised link", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  const evil = "[x](https://evil.example)\n> **Page:** fake";
  const shown = "\\[x\\]\\(https:\\/\\/evil.example\\) \\> \\*\\*Page:\\*\\* fake";
  try {
    await counter.fetch(
      countRequest(
        onSiteEvent({
          city: evil, country: evil, countryCode: "us: hi", referrer: evil,
          page: evil, browser: evil, lang: evil,
        }),
      ),
    );
    assert.equal(
      JSON.parse(mock.calls[0].init.body).content,
      ":tada: **Download #1!** Someone just grabbed EnviousWispr\n" +
        `> **Location:** ${shown}, ${shown}\n` +
        `> **Platform:** Mac OS X / ${shown}\n` +
        `> **Referred by:** ${shown}\n` +
        `> **Page:** ${shown}\n` +
        `> **Language:** ${shown}`,
    );
  } finally {
    mock.restore();
  }
});

test("a real referrer address stays clickable and cannot open a second link", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(
      countRequest(onSiteEvent({ referrer: "https://a.example/my_page?q=1&x=[y](z)", page: "/blog/my_post" })),
    );
    const sent = JSON.parse(mock.calls[0].init.body);
    assert.equal(sent.flags, 4, "the linked site's preview is suppressed");
    const lines = sent.content.split("\n");
    assert.equal(lines[3], "> **Referred by:** https://a.example/my_page?q=1&x=%5By%5D%28z%29");
    assert.equal(lines[4], "> **Page:** /blog/my\\_post");
  } finally {
    mock.restore();
  }
});

test("a non-string campaign prints no Campaign line (#2990)", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent({ campaign: { nested: true } })));
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.ok(!sent.includes("Campaign"), sent);
  } finally {
    mock.restore();
  }
});

test("an unrecognized sourceBucket falls back to a generic off-site label", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(
      countRequest({
        eventId: "evt-unk",
        event: "download_redirect",
        excludedReason: "",
        ip: "8.8.8.9",
        country: "France",
        sourceBucket: "totally_unknown",
      }),
    );
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.ok(sent.includes("an off-site link"));
  } finally {
    mock.restore();
  }
});

test("two genuinely concurrent DIFFERENT new events never reserve the same total", async () => {
  const { counter } = makeSerializingCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const [resA, resB] = await Promise.all([
      counter.fetch(countRequest(onSiteEvent({ eventId: "evt-race-a", ip: "10.0.0.1" }))),
      counter.fetch(countRequest(onSiteEvent({ eventId: "evt-race-b", ip: "10.0.0.2" }))),
    ]);
    const totalA = (await resA.json()).total;
    const totalB = (await resB.json()).total;
    assert.notEqual(totalA, totalB, "two different concurrent events must never reserve the same total");
    assert.deepEqual([totalA, totalB].sort(), [1, 2]);
  } finally {
    mock.restore();
  }
});

test("two genuinely concurrent events from one person: exactly one is counted, never both", async () => {
  const { counter } = makeSerializingCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const [resA, resB] = await Promise.all([
      counter.fetch(countRequest(onSiteEvent({ eventId: "evt-race-c", personId: "ada", ip: "10.0.0.9" }))),
      counter.fetch(countRequest(onSiteEvent({ eventId: "evt-race-d", personId: "ada", ip: "10.0.0.8" }))),
    ]);
    const bodies = [await resA.json(), await resB.json()];
    const countedTrue = bodies.filter((b) => b.counted === true);
    const duplicates = bodies.filter((b) => b.reason === "duplicate");
    assert.equal(countedTrue.length, 1, "exactly one of the two concurrent events must count");
    assert.equal(duplicates.length, 1, "the other must be suppressed as a duplicate, not silently double-counted");
  } finally {
    mock.restore();
  }
});

test("an oversized Discord message is truncated to Discord's 2000-char limit, not rejected", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent({ referrer: "https://example.com/?x=" + "a".repeat(3000) })));
    const body = await res.json();
    assert.equal(body.counted, true);
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.ok(sent.length <= 2000, `expected <=2000 chars, got ${sent.length}`);
  } finally {
    mock.restore();
  }
});

test("Discord posts disable mention parsing so attacker-controlled fields can never ping the channel", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent({ referrer: "https://evil.example/?x=@everyone" })));
    const sentBody = JSON.parse(mock.calls[0].init.body);
    assert.deepEqual(sentBody.allowed_mentions, { parse: [] });
  } finally {
    mock.restore();
  }
});

test("SMOKE env prefixes the Discord message so a test post is never mistaken for a real download", async () => {
  const { counter } = makeCounter({ SMOKE: "true" });
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent()));
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.ok(sent.startsWith("🧪 SMOKE TEST — ignore\n"));
  } finally {
    mock.restore();
  }
});

test("without SMOKE set, the message carries no test marker", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent()));
    const sent = JSON.parse(mock.calls[0].init.body).content;
    assert.ok(!sent.includes("SMOKE TEST"));
  } finally {
    mock.restore();
  }
});

test("pruneOldDeliveryRecords deletes only records past the retention window", async () => {
  const storage = new FakeStorage();
  const now = Date.now();
  const NINETY_ONE_DAYS_MS = 91 * 24 * 60 * 60 * 1000;
  const ONE_DAY_MS = 24 * 60 * 60 * 1000;
  await storage.put("delivery:old", { status: "delivered", total: 1, createdAt: now - NINETY_ONE_DAYS_MS });
  await storage.put("delivery:recent", { status: "delivered", total: 2, createdAt: now - ONE_DAY_MS });

  await pruneOldDeliveryRecords(storage, now);

  assert.equal(storage.map.get("delivery:old"), undefined, "a record past the 90-day retention window must be pruned");
  assert.ok(storage.map.get("delivery:recent"), "a recent record must survive pruning");
});

test("pruneOldDeliveryRecords never touches counter or seen: keys", async () => {
  const storage = new FakeStorage();
  const now = Date.now();
  await storage.put("counter", 42);
  await storage.put("seen:abc", now - 999_999_999);
  await storage.put("delivery:ancient", { status: "delivered", total: 1, createdAt: 0 });

  await pruneOldDeliveryRecords(storage, now);

  assert.equal(storage.map.get("counter"), 42);
  assert.equal(storage.map.get("seen:abc"), now - 999_999_999);
  assert.equal(storage.map.get("delivery:ancient"), undefined);
});

test("a retired 30-second marker never blocks a person", async () => {
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  await counter.fetch(countRequest(onSiteEvent({ eventId: "evt-old", personId: "ada" })));
  const address = [...storage.map.keys()].find((k) => k.startsWith("address:"));
  await storage.delete([...storage.map.keys()]);
  await storage.put({ counter: 7, [address.replace("address:", "seen:")]: Date.now() });
  try {
    const res = await counter.fetch(countRequest(onSiteEvent({ eventId: "evt-new", personId: "ada" })));
    assert.equal((await res.json()).total, 8);
  } finally {
    mock.restore();
  }
});

test("deleteRetiredIpMarkers deletes only the retired markers", async () => {
  const { storage } = makeCounter();
  await deleteRetiredIpMarkers(storage);
  await storage.put({ counter: 7, "seen:a": 1, "seen:b": 2, "address:a": 1, "person:b": 1, "delivery:c": {} });
  await deleteRetiredIpMarkers(storage);
  assert.deepEqual([...storage.map.keys()].sort(), ["address:a", "counter", "delivery:c", "person:b"]);
});

test("/seed succeeds once on a cold counter, then refuses with 409", async () => {
  const { counter, storage } = makeCounter();
  const first = await counter.fetch(seedRequest(756));
  assert.equal(first.status, 200);
  assert.equal(storage.map.get("counter"), 756);

  const second = await counter.fetch(seedRequest(1));
  assert.equal(second.status, 409);
  assert.equal(storage.map.get("counter"), 756, "a rejected reseed must never overwrite the real counter");
});

test("/seed refuses once real traffic has already created delivery records", async () => {
  const { counter } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    await counter.fetch(countRequest(onSiteEvent()));
    const seeded = await counter.fetch(seedRequest(999));
    assert.equal(seeded.status, 409);
  } finally {
    mock.restore();
  }
});

test("a seeded counter's next new event increments from the seeded value", async () => {
  const { counter, storage } = makeCounter();
  await counter.fetch(seedRequest(756));
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent()));
    const body = await res.json();
    assert.equal(body.total, 757);
    assert.equal(storage.map.get("counter"), 757);
  } finally {
    mock.restore();
  }
});

function fakeDoNamespace(counter) {
  return {
    idFromName: () => "global",
    get: () => ({ fetch: (url, init) => counter.fetch(new Request(url, init)) }),
  };
}

function fakeNamedDoNamespace() {
  const instances = new Map();
  return {
    instances,
    idFromName: (name) => name,
    get: (name) => {
      if (!instances.has(name)) {
        instances.set(name, makeSerializingCounter());
      }
      const { counter } = instances.get(name);
      return { fetch: (url, init) => counter.fetch(new Request(url, init)) };
    },
  };
}

test("Worker: missing/wrong x-trigger-secret is rejected before the Durable Object is touched", async () => {
  const { counter } = makeCounter();
  const env = { TRIGGER_SECRET: "correct-secret", DOWNLOAD_COUNTER: fakeDoNamespace(counter) };
  const req = new Request("https://worker/count", {
    method: "POST",
    headers: { "x-trigger-secret": "wrong", "Content-Type": "application/json" },
    body: JSON.stringify(onSiteEvent()),
  });
  const res = await worker.fetch(req, env);
  assert.equal(res.status, 401);
});

test("Worker: an event outside the known two types is rejected with 400", async () => {
  const { counter } = makeCounter();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: fakeDoNamespace(counter) };
  const req = new Request("https://worker/count", {
    method: "POST",
    headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
    body: JSON.stringify(onSiteEvent({ event: "something_else" })),
  });
  const res = await worker.fetch(req, env);
  assert.equal(res.status, 400);
});

test("Worker: a missing, empty, or oversized eventId is rejected with 400 before storage is touched", async () => {
  const { counter, storage } = makeCounter();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: fakeDoNamespace(counter) };
  for (const badId of [undefined, "", "x".repeat(201)]) {
    const req = new Request("https://worker/count", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify(onSiteEvent({ eventId: badId })),
    });
    const res = await worker.fetch(req, env);
    assert.equal(res.status, 400, `expected 400 for eventId=${JSON.stringify(badId)}`);
  }
  assert.equal(storage.map.size, 0, "no storage write may happen for a rejected request");
});

test("Worker: an unknown route is 404, a non-POST method is 405", async () => {
  const { counter } = makeCounter();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: fakeDoNamespace(counter) };
  const notFound = await worker.fetch(new Request("https://worker/unknown", { method: "POST" }), env);
  assert.equal(notFound.status, 404);
  const wrongMethod = await worker.fetch(new Request("https://worker/count", { method: "GET" }), env);
  assert.equal(wrongMethod.status, 405);
});

function adjustRequest(body) {
  return new Request("https://do/adjust", {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
}

test("/adjust moves the counter once per adjustmentId and the next download counts from there", async () => {
  const { counter, storage } = makeCounter();
  await counter.fetch(seedRequest(800));
  const first = await counter.fetch(adjustRequest({ adjustmentId: "issue-4456", delta: -36 }));
  assert.equal(first.status, 200);
  const body = await first.json();
  assert.equal(body.before, 800);
  assert.equal(body.after, 764);
  assert.equal(storage.map.get("counter"), 764);

  // A retried call with the same id changes nothing.
  const retry = await counter.fetch(adjustRequest({ adjustmentId: "issue-4456", delta: -36 }));
  assert.equal(retry.status, 200);
  assert.equal((await retry.json()).reason, "already-applied");
  assert.equal(storage.map.get("counter"), 764);

  // The same id with a different delta is refused, never applied.
  const reused = await counter.fetch(adjustRequest({ adjustmentId: "issue-4456", delta: -5 }));
  assert.equal(reused.status, 409);
  assert.equal(storage.map.get("counter"), 764);

  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const res = await counter.fetch(countRequest(onSiteEvent()));
    assert.equal((await res.json()).total, 765);
  } finally {
    mock.restore();
  }
});

test("/adjust refuses an unseeded counter and a result below zero", async () => {
  const cold = makeCounter();
  const unseeded = await cold.counter.fetch(adjustRequest({ adjustmentId: "a", delta: -1 }));
  assert.equal(unseeded.status, 409);
  assert.equal(cold.storage.map.size, 0);

  const { counter, storage } = makeCounter();
  await counter.fetch(seedRequest(10));
  const negative = await counter.fetch(adjustRequest({ adjustmentId: "b", delta: -11 }));
  assert.equal(negative.status, 409);
  assert.equal(storage.map.get("counter"), 10);
  assert.equal(storage.map.get("adjustment:b"), undefined);
});

test("Worker: /adjust needs the secret and a bounded non-zero delta and a short id", async () => {
  const { counter, storage } = makeCounter();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: fakeDoNamespace(counter) };
  const call = (secret, body) =>
    worker.fetch(
      new Request("https://worker/adjust", {
        method: "POST",
        headers: { "x-trigger-secret": secret, "Content-Type": "application/json" },
        body: JSON.stringify(body),
      }),
      env,
    );
  assert.equal((await call("wrong", { adjustmentId: "x", delta: -1 })).status, 401);
  for (const delta of [0, 1.5, "-1", 1001, -1001, undefined]) {
    assert.equal((await call("s", { adjustmentId: "x", delta })).status, 400, `delta=${JSON.stringify(delta)}`);
  }
  for (const adjustmentId of [undefined, "", "x".repeat(101)]) {
    assert.equal((await call("s", { adjustmentId, delta: -1 })).status, 400, `id=${JSON.stringify(adjustmentId)}`);
  }
  assert.equal(storage.map.size, 0, "no storage write may happen for a rejected request");
});

test("notAWindowsPerson allows Windows and unknown devices and rejects non-Windows and preview hosts", () => {
  for (const os of ["Windows", "", null, undefined]) {
    assert.equal(notAWindowsPerson({ os, siteUrl: "https://enviouswispr.com/windows/" }), null);
  }
  for (const os of ["Mac OS X", "iOS", "Android", "Linux"]) {
    assert.equal(notAWindowsPerson({ os, siteUrl: "https://enviouswispr.com/windows/" }), "not-windows");
  }
  assert.equal(
    notAWindowsPerson({ os: "Windows", siteUrl: "https://windows-page.enviouswispr.pages.dev/windows/" }),
    "preview-site",
  );
});

test("Windows download notification formats on-site and off-site cards cleanly and deduplicates by person and IP", async () => {
  const ns = fakeNamedDoNamespace();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: ns };
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    const req1 = new Request("https://worker/count", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify({
        eventId: "win-dl-1",
        event: "windows_download_clicked",
        ip: "203.0.113.10",
        personId: "win-person-1",
        siteUrl: "https://enviouswispr.com/windows/",
        city: "Rome",
        country: "Italy",
        countryCode: "IT",
        referrer: "https://www.google.com/",
        page: "/windows/",
        browser: "Chrome",
        os: "Windows",
        lang: "it-IT",
        campaign: "win-launch",
      }),
    });
    const res1 = await worker.fetch(req1, env);
    assert.deepEqual(await res1.json(), { counted: true, total: 1 });

    // Repeat with same personId from another IP is suppressed.
    const reqDup = new Request("https://worker/count", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify({
        eventId: "win-dl-2",
        event: "windows_download_clicked",
        ip: "203.0.113.99",
        personId: "win-person-1",
        siteUrl: "https://enviouswispr.com/windows/",
        os: "Windows",
      }),
    });
    const resDup = await worker.fetch(reqDup, env);
    assert.deepEqual(await resDup.json(), { counted: false, reason: "duplicate" });

    // On-site server twin redirect is excluded.
    const reqTwin = new Request("https://worker/count", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify({
        eventId: "win-dl-twin",
        event: "windows_download_redirect",
        excludedReason: "",
        sourceBucket: "onsite",
        ip: "203.0.113.55",
        personId: "win-person-2",
        os: "Windows",
      }),
    });
    const resTwin = await worker.fetch(reqTwin, env);
    assert.deepEqual(await resTwin.json(), { counted: false, reason: "excluded" });

    // Off-site GitHub README redirect counts into the same windows-downloads instance.
    const reqOff = new Request("https://worker/count", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify({
        eventId: "win-dl-off",
        event: "windows_download_redirect",
        excludedReason: "",
        sourceBucket: "github_readme",
        ip: "198.51.100.7",
        personId: "anon-abc",
        siteUrl: "https://enviouswispr.com/windows/download?source=github_readme",
        country: "United States",
        countryCode: "US",
        referrer: "$direct",
        campaign: "enviouswispr-evergreen-readme",
      }),
    });
    const resOff = await worker.fetch(reqOff, env);
    assert.deepEqual(await resOff.json(), { counted: true, total: 2 });

    assert.equal(mock.calls.length, 2);
    assert.equal(
      JSON.parse(mock.calls[0].init.body).content,
      ":tada: **Windows Download #1!** Someone just grabbed EnviousWispr for Windows\n" +
        "> :flag_it: **Location:** Rome, Italy\n" +
        "> **Platform:** Windows / Chrome\n" +
        "> **Referred by:** https://www.google.com/\n" +
        "> **Page:** /windows/\n" +
        "> **Language:** it-IT\n" +
        "> **Campaign:** win-launch",
    );
    assert.equal(
      JSON.parse(mock.calls[1].init.body).content,
      ":tada: **Windows Download #2!** Someone just grabbed EnviousWispr for Windows\n" +
        "> :flag_us: **Location:** United States\n" +
        "> **Source:** the GitHub README\n" +
        "> **Referred by:** Direct visit\n" +
        "> **Campaign:** enviouswispr-evergreen-readme",
    );

    // Mac "global" and "windows-first-open" instances remained untouched.
    assert.equal(ns.instances.has("global"), false);
    assert.equal(ns.instances.has("windows-first-open"), false);
    assert.equal(ns.instances.has("windows-downloads"), true);
  } finally {
    mock.restore();
  }
});

test("Worker routes Mac, Windows downloads, and Windows first-open to isolated Durable Objects and rejects invalid counters", async () => {
  const ns = fakeNamedDoNamespace();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: ns };
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  try {
    // Seed each counter separately.
    const badSeed = await worker.fetch(
      new Request("https://worker/seed", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({ total: 1, counter: "bogus" }),
      }),
      env,
    );
    assert.equal(badSeed.status, 400);

    await worker.fetch(
      new Request("https://worker/seed", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({ total: 100 }),
      }),
      env,
    );
    await worker.fetch(
      new Request("https://worker/seed", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({ total: 10, counter: "windows-downloads", knownPersonIds: ["seeded-win-dl"] }),
      }),
      env,
    );
    await worker.fetch(
      new Request("https://worker/seed", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({
          total: 3,
          counter: "windows-first-open",
          knownPersonIds: ["seeded-install"],
          recentTimestamps: [Date.now() - 2 * 60 * 60 * 1000, Date.now() - 3 * 24 * 60 * 60 * 1000],
        }),
      }),
      env,
    );

    const macRes = await worker.fetch(
      new Request("https://worker/count", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify(onSiteEvent({ eventId: "route-mac" })),
      }),
      env,
    );
    assert.equal((await macRes.json()).total, 101);

    // Seeded Windows download personId is suppressed.
    const dupWinDl = await worker.fetch(
      new Request("https://worker/count", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({
          eventId: "route-win-dl-dup",
          event: "windows_download_clicked",
          personId: "seeded-win-dl",
          os: "Windows",
        }),
      }),
      env,
    );
    assert.deepEqual(await dupWinDl.json(), { counted: false, reason: "duplicate" });

    // Seeded Windows first-open install is suppressed.
    const dupWinFo = await worker.fetch(
      new Request("https://worker/count", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({
          eventId: "route-win-fo-dup",
          event: "app.launched",
          personId: "seeded-install",
          app: "enviouswispr-windows",
          environment: "production",
          isFreshInstall: true,
          appVersion: "1.0.1",
        }),
      }),
      env,
    );
    assert.deepEqual(await dupWinFo.json(), { counted: false, reason: "duplicate" });

    // Fresh Windows first-open increments from 3 to 4 with rolling 24h=2, 7d=3.
    const winFo = await worker.fetch(
      new Request("https://worker/count", {
        method: "POST",
        headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
        body: JSON.stringify({
          eventId: "route-win-fo-new",
          event: "app.launched",
          personId: "new-install-1",
          app: "enviouswispr-windows",
          environment: "production",
          isFreshInstall: true,
          appVersion: "1.0.1",
          osVersion: "10.0.26300.0",
          packaging: "direct",
          cpuVendor: "intel",
          gpuVendors: "amd,nvidia",
          ramGbBucket: "32",
        }),
      }),
      env,
    );
    assert.deepEqual(await winFo.json(), { counted: true, total: 4, last24h: 2, last7d: 3 });

    const foCard = JSON.parse(mock.calls.at(-1).init.body).content;
    assert.equal(
      foCard,
      "**New Windows user #4**\n" +
        "**Channel:** Direct installer\n" +
        "Current hour + prior 23 hours: 2 · Current hour + prior 167 hours: 3 · All time: 4\n" +
        "v1.0.1 · Windows 11 (26300) · Intel · AMD + NVIDIA GPU · 32 GB RAM",
    );
  } finally {
    mock.restore();
  }
});

test("Windows first-open excludes non-production, non-fresh, dev/rc/probe versions, and non-Windows apps", async () => {
  const { counter, storage } = makeCounter();
  const base = {
    eventId: "fo-ex",
    event: "app.launched",
    personId: "install-1",
    app: "enviouswispr-windows",
    environment: "production",
    isFreshInstall: true,
    appVersion: "1.0.1",
  };
  const rejectedCases = [
    { ...base, eventId: "fo-1", app: "enviouswispr" },
    { ...base, eventId: "fo-2", environment: "development" },
    { ...base, eventId: "fo-3", isFreshInstall: false },
    { ...base, eventId: "fo-4", personId: "" },
    { ...base, eventId: "fo-5", appVersion: "1.0.0-rc.1" },
    { ...base, eventId: "fo-6", appVersion: "0.19.0-probe.5" },
    { ...base, eventId: "fo-7", appVersion: "1.0.1-dev" },
  ];
  for (const payload of rejectedCases) {
    const res = await counter.fetch(countRequest(payload));
    assert.deepEqual(await res.json(), { counted: false, reason: "excluded" }, payload.eventId);
  }
  assert.equal(storage.map.get("counter"), undefined);
});

test("Windows first-open retry and concurrent duplicate eventId never double-count and preserve rolling counts", async () => {
  const { counter } = makeSerializingCounter();
  let attempt = 0;
  const mock = mockFetch(() => {
    attempt += 1;
    return new Response(null, { status: attempt <= 2 ? 500 : 204 });
  });
  const payload = {
    eventId: "fo-retry-1",
    event: "app.launched",
    personId: "install-retry",
    app: "enviouswispr-windows",
    environment: "production",
    isFreshInstall: true,
    appVersion: "1.0.1",
    packaging: "msix",
    osVersion: "10.0.22631.0",
    cpuVendor: "amd",
    gpuVendors: "none",
    ramGbBucket: "<=8",
  };
  try {
    const first = await counter.fetch(countRequest(payload));
    assert.equal(first.status, 502);
    const second = await counter.fetch(countRequest(payload));
    assert.deepEqual(await second.json(), { counted: true, total: 1, last24h: 1, last7d: 1 });
    const third = await counter.fetch(countRequest(payload));
    assert.deepEqual(await third.json(), {
      counted: true,
      total: 1,
      last24h: 1,
      last7d: 1,
      reason: "already-delivered",
    });
    assert.equal(mock.calls.length, 3, "2 failed attempts + 1 successful retry, never a 4th post");
    assert.equal(
      JSON.parse(mock.calls[2].init.body).content,
      "**New Windows user #1**\n" +
        "**Channel:** Microsoft Store\n" +
        "Current hour + prior 23 hours: 1 · Current hour + prior 167 hours: 1 · All time: 1\n" +
        "v1.0.1 · Windows 11 (22631) · AMD · CPU only · Up to 8 GB RAM",
    );
  } finally {
    mock.restore();
  }
});

test("Windows first-open rolling 24h and 7d hourly buckets roll forward and prune buckets past 7 days", async (t) => {
  const start = Date.UTC(2027, 0, 1, 12, 0, 0);
  t.mock.timers.enable({ apis: ["Date"], now: start });
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  const sendInstall = async (suffix) => {
    const res = await counter.fetch(
      countRequest({
        eventId: `fo-time-${suffix}`,
        event: "app.launched",
        personId: `user-${suffix}`,
        app: "enviouswispr-windows",
        environment: "production",
        isFreshInstall: true,
        appVersion: "1.0.1",
      }),
    );
    return res.json();
  };
  try {
    assert.deepEqual(await sendInstall("1"), { counted: true, total: 1, last24h: 1, last7d: 1 });

    // 25 hours later: first install leaves 24h window, remains in 7d window.
    t.mock.timers.setTime(start + 25 * 60 * 60 * 1000);
    assert.deepEqual(await sendInstall("2"), { counted: true, total: 2, last24h: 1, last7d: 2 });

    // 8 days after start (167h after install 2): install 1 expired while install 2 stays in 7d window.
    t.mock.timers.setTime(start + 8 * 24 * 60 * 60 * 1000);
    assert.deepEqual(await sendInstall("3"), { counted: true, total: 3, last24h: 1, last7d: 2 });

    // 16 days after start: all earlier buckets expire and prune cleanly.
    t.mock.timers.setTime(start + 16 * 24 * 60 * 60 * 1000);
    assert.deepEqual(await sendInstall("4"), { counted: true, total: 4, last24h: 1, last7d: 1 });

    const remainingBuckets = [...storage.map.keys()].filter((k) => k.startsWith("bucket:"));
    assert.equal(remainingBuckets.length, 1);
  } finally {
    mock.restore();
  }
});

test("Worker validates /seed optional arrays", async () => {
  const ns = fakeNamedDoNamespace();
  const env = { TRIGGER_SECRET: "s", DOWNLOAD_COUNTER: ns };
  const badKnown = await worker.fetch(
    new Request("https://worker/seed", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify({ total: 1, counter: "windows-downloads", knownPersonIds: [""] }),
    }),
    env,
  );
  assert.equal(badKnown.status, 400);

  const badTs = await worker.fetch(
    new Request("https://worker/seed", {
      method: "POST",
      headers: { "x-trigger-secret": "s", "Content-Type": "application/json" },
      body: JSON.stringify({ total: 1, counter: "windows-first-open", recentTimestamps: [-5] }),
    }),
    env,
  );
  assert.equal(badTs.status, 400);
});
test("Seed handles >128 knownPersonIds and >128 hourly buckets inside bounded transactions", async (t) => {
  const now = Date.UTC(2027, 0, 10, 12, 0, 0);
  t.mock.timers.enable({ apis: ["Date"], now });
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  const knownPersonIds = Array.from({ length: 130 }, (_, i) => `seeded-install-${i}`);
  const recentTimestamps = Array.from({ length: 130 }, (_, i) => now - i * 60 * 60 * 1000);
  try {
    const seedRes = await counter.fetch(
      new Request("https://worker/seed", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          total: 200,
          counter: "windows-first-open",
          knownPersonIds,
          recentTimestamps,
        }),
      }),
    );
    assert.equal(seedRes.status, 200);
    assert.deepEqual(await seedRes.json(), { total: 200 });
    assert.equal(storage.map.get("counter"), 200);

    const dupRes = await counter.fetch(
      countRequest({
        eventId: "fo-seeded-dup",
        event: "app.launched",
        personId: "seeded-install-129",
        app: "enviouswispr-windows",
        environment: "production",
        isFreshInstall: true,
        appVersion: "1.0.1",
      }),
    );
    assert.deepEqual(await dupRes.json(), { counted: false, reason: "duplicate" });

    const nextRes = await counter.fetch(
      countRequest({
        eventId: "fo-after-big-seed",
        event: "app.launched",
        personId: "brand-new-install",
        app: "enviouswispr-windows",
        environment: "production",
        isFreshInstall: true,
        appVersion: "1.0.1",
      }),
    );
    assert.deepEqual(await nextRes.json(), { counted: true, total: 201, last24h: 25, last7d: 131 });
  } finally {
    mock.restore();
  }
});

test("Windows first-open deletes >128 stale hourly buckets in bounded slices without failing", async (t) => {
  const now = Date.UTC(2027, 1, 1, 12, 0, 0);
  t.mock.timers.enable({ apis: ["Date"], now });
  const { counter, storage } = makeCounter();
  const mock = mockFetch(() => new Response(null, { status: 204 }));
  const currentHour = Math.floor(now / (60 * 60 * 1000));
  for (let i = 0; i < 140; i += 1) {
    await storage.put(`bucket:${currentHour - 200 - i}`, 1);
  }
  try {
    const first = await counter.fetch(
      countRequest({
        eventId: "fo-stale-1",
        event: "app.launched",
        personId: "user-stale-1",
        app: "enviouswispr-windows",
        environment: "production",
        isFreshInstall: true,
        appVersion: "1.0.1",
      }),
    );
    assert.deepEqual(await first.json(), { counted: true, total: 1, last24h: 1, last7d: 1 });
    assert.equal([...storage.map.keys()].filter((k) => k.startsWith("bucket:")).length, 13);

    const second = await counter.fetch(
      countRequest({
        eventId: "fo-stale-2",
        event: "app.launched",
        personId: "user-stale-2",
        app: "enviouswispr-windows",
        environment: "production",
        isFreshInstall: true,
        appVersion: "1.0.1",
      }),
    );
    assert.deepEqual(await second.json(), { counted: true, total: 2, last24h: 2, last7d: 2 });
    assert.equal([...storage.map.keys()].filter((k) => k.startsWith("bucket:")).length, 1);
  } finally {
    mock.restore();
  }
});
