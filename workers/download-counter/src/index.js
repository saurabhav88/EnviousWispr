/**
 * EnviousWispr Download-Notification Counter (#1691)
 *
 * Replaces a brittle Hog-script live PostHog query (which shared PostHog's
 * project-wide 3-concurrent-query ceiling and intermittently rendered
 * "Download #?!" in Discord) with an owned, always-fast counter. PostHog's
 * CDP destination becomes a thin relay: it POSTs the event's fields here,
 * and this Worker owns counting, retry-safe Discord delivery, and message
 * formatting.
 *
 * It counts PEOPLE, not clicks: one number and one Discord post for each new
 * person on a Mac. A repeat click, a device that cannot run the Mac app, and
 * our own preview sites never count and never post.
 *
 * Plan (design rationale, five grounded-review rounds, all findings):
 * docs/feature-requests/issue-1691-2026-07-19-download-counter-worker.md
 *
 * The counter, the seen-before markers, and per-event Discord-delivery state all
 * live in one singleton Durable Object (`DownloadCounter`, instance name
 * always "global" for production traffic — never taken from the request).
 * A Durable Object was required, not Workers KV: KV enforces a 60s minimum
 * write TTL and 1 write/sec/key, both of which the counter's
 * read-increment-write pattern would violate under PostHog's own retry
 * bursts (grounded review round 1).
 */

import { isOffsiteRedirect, qualifiesDownloadIntent } from "../../shared/download-intent.js";

const REQUIRED_EVENT_TYPES = ["download_clicked", "download_redirect"];
const MAX_EVENT_ID_LEN = 200;

const LEASE_MS = 15_000;
const DISCORD_ATTEMPT_TIMEOUT_MS = 4_000;
const MAX_RETRY_DELAY_MS = 2_000;

// `$os` as both senders write it: posthog-js in the browser, and
// platformFromUserAgent in website/functions/download.js.
const MAC_OS = "Mac OS X";
// Every Cloudflare Pages preview of the website lives under this domain. The
// public site never does.
const PREVIEW_SITE_DOMAIN = "pages.dev";

// /adjust corrects the counter after the fact, e.g. robot downloads counted
// before the doorway learned to exclude them (#4456). The bound keeps a typo
// from wiping the counter; the id makes a retried call apply only once.
const MAX_ADJUST_DELTA = 1000;
const MAX_ADJUSTMENT_ID_LEN = 100;

// Discord webhook `content` hard-fails with 400 above 2000 characters
// (discord-webhooks.md FACT: posting-contract). Every field folded into the
// message is forwarded, attacker-influenceable request data (referrer, page,
// source), so both a length cap and disabling mention parsing are required —
// not just a formatting nicety. Without a cap, an oversized field would
// permanently mark a real download's delivery "failed" (never retried) even
// though the counter had already advanced; without allowed_mentions, a
// crafted "@everyone" in a referrer would actually ping the channel.
const DISCORD_CONTENT_MAX_LEN = 2000;

// Discord responses indicating the webhook URL/token itself is wrong, stale,
// or revoked (a config problem, recoverable by fixing the secret) rather than
// a defect in this specific event's content (which would never resolve on
// retry). See postToDiscord's classification.
const WEBHOOK_CONFIG_ERROR_STATUSES = new Set([401, 403, 404]);

// Delivery records are retained (not pruned after minutes) specifically to
// preserve retry-safety — see the design note at their write site. But
// "retained" must not mean "forever, unbounded": 90 days is far longer than
// any realistic PostHog retry/replay window (observed retries resolve in
// seconds), so pruning past it is pure storage hygiene, not a replay-safety
// change. A small opportunistic, bounded sweep (not a scheduled job — none
// is needed at real volume, ~1-5 downloads/day) keeps the singleton
// Durable Object's storage from growing without bound over years.
const DELIVERY_RETENTION_MS = 90 * 24 * 60 * 60 * 1000;
const PRUNE_SAMPLE_SIZE = 50;
const PRUNE_PROBABILITY = 0.02;

// Exported for direct unit testing — the real call site is probability-gated
// (PRUNE_PROBABILITY), so a behavioral test through handleCount would be
// flaky without this.
export async function pruneOldDeliveryRecords(storage, now) {
  const entries = await storage.list({ prefix: "delivery:", limit: PRUNE_SAMPLE_SIZE });
  const staleKeys = [];
  for (const [key, value] of entries) {
    if (value && typeof value.createdAt === "number" && now - value.createdAt > DELIVERY_RETENTION_MS) {
      staleKeys.push(key);
    }
  }
  if (staleKeys.length > 0) {
    await storage.delete(staleKeys);
  }
}

// `seen:` markers belong to the retired 30-second IP window. Nothing reads or
// writes them now. They cannot be reused as `address:` markers: they also hold
// phones and preview sites, so a person who looked on a phone first would never
// count on the Mac at the same address. The sampled sweep deletes them.
export async function deleteRetiredIpMarkers(storage) {
  const entries = await storage.list({ prefix: "seen:", limit: PRUNE_SAMPLE_SIZE });
  if (entries.size > 0) {
    await storage.delete([...entries.keys()]);
  }
}

/** Why a download intent is not a possible new Mac person, or null when it is.
 * An unknown device and an unknown site both count: the doorway cannot name
 * every User-Agent, and losing a real person is worse than one extra. */
export function notAMacPerson({ os, siteUrl }) {
  if (isPreviewSite(siteUrl)) return "preview-site";
  if (os && os !== MAC_OS) return "not-mac";
  return null;
}

function isPreviewSite(siteUrl) {
  let host;
  try {
    host = new URL(siteUrl).hostname;
  } catch {
    return false;
  }
  return host === PREVIEW_SITE_DOMAIN || host.endsWith(`.${PREVIEW_SITE_DOMAIN}`);
}

// Off-site source_bucket -> human label, ported verbatim from the live Hog
// script (pulled via the PostHog API, 2026-07-19) so the Discord message text
// is byte-identical after the cutover.
const SOURCE_LABELS = {
  github_readme: "the GitHub README",
  github_release: "GitHub",
  blog: "the blog",
  directory_alternativeto: "AlternativeTo",
  directory_macupdate: "MacUpdate",
  directory_other: "a directory listing",
  linkedin: "LinkedIn",
  reddit: "Reddit",
  x: "X",
  youtube: "YouTube",
  medium: "Medium",
  facebook: "Facebook",
  hackernews: "Hacker News",
  producthunt: "Product Hunt",
  discord: "Discord",
  ai_assistant: "an AI assistant (ChatGPT/Claude/etc.)",
  newsletter: "a newsletter",
  direct_or_dark: "a direct or untracked link",
  unknown_referrer: "an unrecognized site",
};

export default {
  async fetch(request, env) {
    const url = new URL(request.url);

    if (url.pathname !== "/count" && url.pathname !== "/seed" && url.pathname !== "/adjust") {
      return new Response("not found\n", { status: 404 });
    }
    if (request.method !== "POST") {
      return new Response("method not allowed\n", { status: 405, headers: { Allow: "POST" } });
    }

    const provided = request.headers.get("x-trigger-secret");
    if (!env.TRIGGER_SECRET || provided !== env.TRIGGER_SECRET) {
      return new Response("unauthorized\n", { status: 401 });
    }

    let payload;
    try {
      payload = await request.json();
    } catch {
      return Response.json({ error: "invalid_json" }, { status: 400 });
    }

    if (url.pathname === "/seed") {
      if (!Number.isInteger(payload.total) || payload.total < 0) {
        return Response.json({ error: "invalid_total" }, { status: 400 });
      }
    } else if (url.pathname === "/adjust") {
      if (
        !Number.isInteger(payload.delta) ||
        payload.delta === 0 ||
        Math.abs(payload.delta) > MAX_ADJUST_DELTA
      ) {
        return Response.json({ error: "invalid_delta" }, { status: 400 });
      }
      if (
        typeof payload.adjustmentId !== "string" ||
        payload.adjustmentId.length === 0 ||
        payload.adjustmentId.length > MAX_ADJUSTMENT_ID_LEN
      ) {
        return Response.json({ error: "invalid_adjustment_id" }, { status: 400 });
      }
    } else {
      if (!REQUIRED_EVENT_TYPES.includes(payload.event)) {
        return Response.json({ error: "invalid_event" }, { status: 400 });
      }
      if (
        typeof payload.eventId !== "string" ||
        payload.eventId.length === 0 ||
        payload.eventId.length > MAX_EVENT_ID_LEN
      ) {
        return Response.json({ error: "invalid_event_id" }, { status: 400 });
      }
    }

    // Durable Object instance is always "global" — never taken from the
    // request. Isolation for the smoke-test script comes from a separate
    // Wrangler environment (its own Worker deployment + DO namespace), not
    // from a caller-supplied instance name (grounded review round 4 rejected
    // an earlier design that accepted one here as a production trust-boundary
    // risk).
    const id = env.DOWNLOAD_COUNTER.idFromName("global");
    const stub = env.DOWNLOAD_COUNTER.get(id);
    return stub.fetch(`https://download-counter${url.pathname}`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload),
    });
  },
};

export class DownloadCounter {
  constructor(ctx, env) {
    this.ctx = ctx;
    this.env = env;
  }

  async fetch(request) {
    const url = new URL(request.url);
    const payload = await request.json();

    if (url.pathname === "/seed") {
      return this.handleSeed(payload);
    }
    if (url.pathname === "/adjust") {
      return this.handleAdjust(payload);
    }
    return this.handleCount(payload);
  }

  // Moves the counter by `delta` once per `adjustmentId`. A repeat of the same
  // id returns the first result and changes nothing, so a retried curl can
  // never subtract twice. It posts nothing to Discord: the next real download
  // simply shows the corrected number.
  async handleAdjust({ adjustmentId, delta }) {
    const storage = this.ctx.storage;
    const key = `adjustment:${adjustmentId}`;
    return this.ctx.blockConcurrencyWhile(async () => {
      const previous = await storage.get(key);
      if (previous) {
        if (previous.delta !== delta) {
          return Response.json({ error: "adjustment_id_reused", ...previous }, { status: 409 });
        }
        return Response.json({ ...previous, reason: "already-applied" });
      }
      const before = await storage.get("counter");
      if (before === undefined) {
        return Response.json({ error: "not_seeded" }, { status: 409 });
      }
      const after = before + delta;
      if (after < 0) {
        return Response.json({ error: "would_go_negative", before }, { status: 409 });
      }
      const record = { delta, before, after, appliedAt: Date.now() };
      // Atomic: the counter and the record of this adjustment commit together.
      await storage.put({ counter: after, [key]: record });
      return Response.json(record);
    });
  }

  async handleSeed(payload) {
    const storage = this.ctx.storage;
    // Same reasoning as handleCount: the check-then-write must be one
    // indivisible step, or two overlapping /seed calls (or a /seed racing
    // the very first real /count) could both observe "uninitialized" and
    // both write, silently corrupting the one-time bootstrap contract.
    return this.ctx.blockConcurrencyWhile(async () => {
      const existingCounter = await storage.get("counter");
      const existingDeliveries = await storage.list({ prefix: "delivery:", limit: 1 });
      if (existingCounter !== undefined || existingDeliveries.size > 0) {
        return Response.json({ error: "already_seeded" }, { status: 409 });
      }
      await storage.put("counter", payload.total);
      return Response.json({ total: payload.total });
    });
  }

  async handleCount(payload) {
    const {
      eventId,
      event,
      ip,
      personId,
      siteUrl,
      excludedReason,
      city,
      country,
      countryCode,
      referrer,
      page,
      browser,
      os,
      lang,
      sourceBucket,
      campaign,
    } = payload;

    // Qualification (#1243's definition; since #2953 owned by
    // workers/shared/download-intent.js): on-site clicks always qualify;
    // off-site redirects qualify only when not bot-excluded; the on-site
    // redirect is the click's server-side twin and never counts twice.
    const qualifies = qualifiesDownloadIntent({ event, excludedReason, sourceBucket });
    if (!qualifies) {
      return Response.json({ counted: false, reason: "excluded" });
    }
    const notMacReason = notAMacPerson({ os, siteUrl });
    if (notMacReason) {
      return Response.json({ counted: false, reason: notMacReason });
    }

    const storage = this.ctx.storage;
    const deliveryKey = `delivery:${eventId}`;

    // The read (does this event/person already have state?), the decision (is it
    // excluded/duplicate/already-resolved?), and the reservation write must
    // all happen as one indivisible step. A Durable Object's storage.put is
    // atomic, but storage.get + a decision + a later storage.put is NOT —
    // Durable Objects are single-threaded but can still interleave two
    // DIFFERENT requests across `await` points (confirmed: Cloudflare's own
    // docs state "multiple request events may still be processed
    // out-of-order"). Without blockConcurrencyWhile, two genuinely different
    // new events overlapping here could both read the same stale counter and
    // both reserve the same total, and two events from one person could both
    // pass the seen-before check before either had written its marker.
    // blockConcurrencyWhile defers every OTHER request to this Durable Object
    // instance until this callback resolves; the (potentially slow) Discord
    // POST below stays outside it on purpose, since overlapping requests
    // there are expected and already handled by the posting lease.
    const decision = await this.ctx.blockConcurrencyWhile(async () => {
      const now = Date.now();
      let record = await storage.get(deliveryKey);

      if (record) {
        if (record.status === "delivered") {
          return {
            respond: Response.json({ counted: true, total: record.total, reason: "already-delivered" }),
          };
        }
        if (record.status === "failed") {
          return {
            respond: Response.json({ counted: true, total: record.total, reason: "discord-rejected" }),
          };
        }
        // status === "pending": either a legitimate retry to resume, or a
        // genuinely concurrent overlapping request for the same event (a
        // Durable Object yields control on `await fetch()`, so two requests
        // for the same eventId can interleave around the Discord call).
        if (record.leaseUntil > now) {
          return { respond: new Response(null, { status: 503, headers: { "Retry-After": "2" } }) };
        }
        record = { ...record, leaseUntil: now + LEASE_MS };
        await storage.put(deliveryKey, record);
        return { record };
      }

      // Genuinely new event. It is a new PERSON only when neither the browser's
      // PostHog id nor the network address has counted before. Both are needed:
      // a cleared cookie or a second browser changes the id, and an off-site
      // redirect with no cookie carries a random one. The markers are kept for
      // good, so a person counts once ever. Only keyed hashes are stored.
      //
      // Only a COUNTED download writes markers. A repeat must not: two people
      // can share an office address, and remembering the second one's browser
      // there would also drop them, and everyone near them, at home.
      const markerKeys = await seenBeforeKeys({ personId, ip }, this.env.IP_HASH_SECRET);
      for (const key of markerKeys) {
        if ((await storage.get(key)) !== undefined) {
          return { respond: Response.json({ counted: false, reason: "duplicate" }) };
        }
      }
      const storedCounter = (await storage.get("counter")) ?? 0;
      const total = storedCounter + 1;
      const newRecord = { status: "pending", total, leaseUntil: now + LEASE_MS, createdAt: now };
      const batch = { counter: total, [deliveryKey]: newRecord };
      for (const key of markerKeys) batch[key] = now;
      // Atomic: counter, seen-before markers, and delivery record commit together or
      // not at all — the counter is never persisted separately from its
      // reservation.
      await storage.put(batch);
      if (Math.random() < PRUNE_PROBABILITY) {
        await pruneOldDeliveryRecords(storage, now);
        await deleteRetiredIpMarkers(storage);
      }
      return { record: newRecord };
    });

    if (decision.respond) {
      return decision.respond;
    }
    const record = decision.record;

    let content = formatMessage({
      total: record.total,
      isOffsite: isOffsiteRedirect({ event, sourceBucket }),
      city,
      country,
      countryCode,
      referrer,
      page,
      browser,
      os,
      lang,
      sourceBucket,
      campaign,
    });
    // The smoke environment shares the production Discord webhook (README) so
    // it can prove a real post lands; every post it makes must be visually
    // unmistakable from a real download in the shared channel.
    if (this.env.SMOKE === "true") {
      content = `🧪 SMOKE TEST — ignore\n${content}`;
    }

    const result = await postToDiscord(this.env.DISCORD_WEBHOOK_URL, content, {
      timeoutMs: DISCORD_ATTEMPT_TIMEOUT_MS,
      maxRetryDelayMs: MAX_RETRY_DELAY_MS,
    });

    if (result.outcome === "delivered") {
      await storage.put(deliveryKey, { ...record, status: "delivered" });
      return Response.json({ counted: true, total: record.total });
    }

    if (result.outcome === "rejected") {
      await storage.put(deliveryKey, { ...record, status: "failed", failedStatus: result.status });
      console.error(
        `download-counter: Discord permanently rejected post (status ${result.status}) for eventId=${eventId}, total=${record.total}`,
      );
      return Response.json({ counted: true, total: record.total, reason: "discord-rejected" });
    }

    // Exhausted network/429/5xx retries. Clear the lease immediately (rather
    // than leaving it to expire naturally) so PostHog's own next retry can
    // reacquire it right away instead of waiting out the rest of LEASE_MS.
    await storage.put(deliveryKey, { ...record, leaseUntil: 0 });
    return new Response(null, { status: 502 });
  }
}

async function seenBeforeKeys({ personId, ip }, secret) {
  const keys = [];
  if (personId) keys.push(`person:${await keyedHash(personId, secret)}`);
  if (ip) keys.push(`address:${await keyedHash(ip, secret)}`);
  return keys;
}

async function keyedHash(value, secret) {
  if (!secret) {
    throw new Error("IP_HASH_SECRET is not configured");
  }
  const encoder = new TextEncoder();
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign("HMAC", key, encoder.encode(value));
  return Array.from(new Uint8Array(signature))
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");
}

// Anyone can send a download event, so every text value on the card is a stranger's text.
// One line, Discord formatting escaped, and no "://" that Discord would turn into a link.
function cardText(value) {
  if (typeof value !== "string") return "";
  return value
    .replace(/[\r\n\u2028\u2029]+/g, " ")
    .replace(/[\\`*_~|[\]()<>]/g, "\\$&")
    .replace(/:\/\//g, ":\\/\\/");
}

// Referrer and page: a real web address stays clickable, with the characters that could
// close the link or start formatting percent-encoded. Anything else is plain card text.
function cardLink(value) {
  if (typeof value !== "string" || !/^https?:\/\/[^\s]+$/i.test(value) || !URL.canParse(value)) {
    return cardText(value);
  }
  return value.replace(
    /[\\`*~|[\]()<>]/g,
    (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function formatMessage({ total, isOffsite, city, country, countryCode, referrer, page, browser, os, lang, sourceBucket, campaign }) {
  const resolvedCountry = cardText(country) || "Unknown location";
  const cityText = cardText(city);
  const location = cityText ? `${cityText}, ${resolvedCountry}` : resolvedCountry;
  const flag = /^[a-z]{2}$/i.test(cardText(countryCode)) ? `:flag_${countryCode.toLowerCase()}: ` : "";
  const referrerValue = (referrer !== "$direct" && cardLink(referrer)) || "Direct visit";
  // The doorway records utm_campaign on every tagged link (#1240), and the
  // page script's click carries it when the landing URL did. It is the only
  // per-link signal a referrer cannot give: YouTube's referrer policy sends
  // "https://www.youtube.com/" for every video, so the campaign is how the
  // founder tells one video's description link from another (#2990).
  const campaignText = cardText(campaign);
  const campaignLine = campaignText ? `\n> **Campaign:** ${campaignText}` : "";

  if (isOffsite) {
    const sourceLabel = SOURCE_LABELS[sourceBucket] ?? "an off-site link";
    return (
      `:tada: **Download #${total}!** Someone just grabbed EnviousWispr\n` +
      `> ${flag}**Location:** ${location}\n` +
      `> **Source:** ${sourceLabel}\n` +
      `> **Referred by:** ${referrerValue}` +
      campaignLine
    );
  }

  const resolvedOs = cardText(os) || "Unknown";
  const resolvedBrowser = cardText(browser) || "Unknown";
  const resolvedPage = cardLink(page) || "/";
  let content =
    `:tada: **Download #${total}!** Someone just grabbed EnviousWispr\n` +
    `> ${flag}**Location:** ${location}\n` +
    `> **Platform:** ${resolvedOs} / ${resolvedBrowser}\n` +
    `> **Referred by:** ${referrerValue}\n` +
    `> **Page:** ${resolvedPage}`;
  const langText = cardText(lang);
  if (langText) {
    content += `\n> **Language:** ${langText}`;
  }
  content += campaignLine;
  return content;
}

function truncateForDiscord(content) {
  if (content.length <= DISCORD_CONTENT_MAX_LEN) {
    return content;
  }
  const suffix = "\n> …(truncated)";
  return content.slice(0, DISCORD_CONTENT_MAX_LEN - suffix.length) + suffix;
}

async function postToDiscord(webhookUrl, content, { timeoutMs, maxRetryDelayMs }) {
  const safeContent = truncateForDiscord(content);
  for (let attempt = 1; attempt <= 2; attempt += 1) {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const res = await fetch(webhookUrl, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          content: safeContent,
          allowed_mentions: { parse: [] },
          // SUPPRESS_EMBEDS: a referrer's own site must not add its preview to the card.
          flags: 1 << 2,
        }),
        signal: controller.signal,
      });
      clearTimeout(timer);

      if (res.status === 200 || res.status === 204) {
        return { outcome: "delivered" };
      }
      // 401/403/404 mean the webhook URL/token itself is wrong, stale, or
      // revoked — a config problem, not a defect in THIS event's content.
      // Retrying the same request won't help immediately, but the config can
      // be fixed later, and a permanently-"failed" delivery record would
      // never resume even after that fix. Treat these as retryable (same
      // outcome as an exhausted network/5xx attempt) rather than a permanent
      // per-event rejection.
      if (WEBHOOK_CONFIG_ERROR_STATUSES.has(res.status)) {
        return { outcome: "exhausted" };
      }
      if (res.status !== 429 && res.status < 500) {
        return { outcome: "rejected", status: res.status };
      }
      if (attempt === 2) {
        return { outcome: "exhausted" };
      }
      const retryAfterHeader = res.headers.get("Retry-After");
      const retryAfterMs = retryAfterHeader ? Number(retryAfterHeader) * 1000 : maxRetryDelayMs;
      await sleep(Math.min(Math.max(retryAfterMs, 0), maxRetryDelayMs));
    } catch {
      clearTimeout(timer);
      if (attempt === 2) {
        return { outcome: "exhausted" };
      }
      await sleep(maxRetryDelayMs);
    }
  }
  return { outcome: "exhausted" };
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}
