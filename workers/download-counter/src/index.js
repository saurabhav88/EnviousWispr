/**
 * EnviousWispr Download-Notification Counter (#1691)
 *
 * Replaces brittle Hog-script live PostHog queries (which shared PostHog's
 * project-wide 3-concurrent-query ceiling and intermittently rendered
 * "Download #?!" in Discord) with an owned, always-fast counter. PostHog's
 * CDP destinations become thin relays: they POST event fields here, and this
 * Worker owns counting, retry-safe Discord delivery, and message formatting.
 *
 * Each track lives in its own hardcoded Durable Object instance inside the
 * DOWNLOAD_COUNTER namespace (instance names come only from closed allowlists,
 * never directly from a request):
 *   - "global"             -> Mac website & doorway downloads
 *   - "windows-downloads"  -> Windows website & doorway downloads
 *   - "windows-first-open" -> Confirmed Windows production first app opens
 *
 * Plan (design rationale, five grounded-review rounds, all findings):
 * docs/feature-requests/issue-1691-2026-07-19-download-counter-worker.md
 */

import {
  isOffsiteRedirect,
  isOffsiteWindowsRedirect,
  qualifiesDownloadIntent,
  qualifiesWindowsDownloadIntent,
} from "../../shared/download-intent.js";

const COUNTER_INSTANCES = Object.freeze({
  mac: "global",
  "windows-downloads": "windows-downloads",
  "windows-first-open": "windows-first-open",
});

const EVENT_COUNTER_ROUTES = Object.freeze({
  download_clicked: "mac",
  download_redirect: "mac",
  windows_download_clicked: "windows-downloads",
  windows_download_redirect: "windows-downloads",
  "app.launched": "windows-first-open",
});

const MAX_EVENT_ID_LEN = 200;
const MAX_SEED_LIST_LEN = 5000;
const MAX_SEED_ID_LEN = 256;

const LEASE_MS = 15_000;
const DISCORD_ATTEMPT_TIMEOUT_MS = 4_000;
const MAX_RETRY_DELAY_MS = 2_000;

const HOUR_MS = 60 * 60 * 1000;
const TWENTY_FOUR_HOURS = 24;
const SEVEN_DAY_HOURS = 168;

// `$os` as both senders write it: posthog-js in the browser, and
// platformFromUserAgent in website/functions/download.js.
const MAC_OS = "Mac OS X";
const WINDOWS_OS = "Windows";
// Every Cloudflare Pages preview of the website lives under this domain. The
// public site never does.
const PREVIEW_SITE_DOMAIN = "pages.dev";

const EXCLUDED_APP_VERSION_RE = /(?:-dev|-rc|-probe)/i;

// /adjust corrects the counter after the fact, e.g. robot downloads counted
// before the doorway learned to exclude them (#4456). The bound keeps a typo
// from wiping the counter; the id makes a retried call apply only once.
const MAX_ADJUST_DELTA = 1000;
const MAX_ADJUSTMENT_ID_LEN = 100;

// Discord webhook `content` hard-fails with 400 above 2000 characters
// (discord-webhooks.md FACT: posting-contract). Every field folded into the
// message is forwarded, attacker-influenceable request data (referrer, page,
// source), so both a length cap and disabling mention parsing are required —
// not just a formatting nicety.
const DISCORD_CONTENT_MAX_LEN = 2000;

// Discord responses indicating the webhook URL/token itself is wrong, stale,
// or revoked (a config problem, recoverable by fixing the secret) rather than
// a defect in this specific event's content (which would never resolve on
// retry). See postToDiscord's classification.
const WEBHOOK_CONFIG_ERROR_STATUSES = new Set([401, 403, 404]);

// Delivery records are retained (not pruned after minutes) specifically to
// preserve retry-safety. Pruning past 90 days is pure storage hygiene.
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
// writes them now. The sampled sweep deletes them.
export async function deleteRetiredIpMarkers(storage) {
  const entries = await storage.list({ prefix: "seen:", limit: PRUNE_SAMPLE_SIZE });
  if (entries.size > 0) {
    await storage.delete([...entries.keys()]);
  }
}

/** Deletes hourly bucket keys strictly older than the trailing 7-day window. */
export async function pruneOldHourlyBuckets(storage, now) {
  const minHour = Math.floor(now / HOUR_MS) - (SEVEN_DAY_HOURS - 1);
  const entries = await storage.list({ prefix: "bucket:" });
  const staleKeys = [];
  for (const key of entries.keys()) {
    const hour = parseBucketHour(key);
    if (hour !== null && hour < minHour) {
      staleKeys.push(key);
    }
  }
  if (staleKeys.length > 0) {
    await storage.delete(staleKeys);
  }
}

function parseBucketHour(key) {
  if (!key.startsWith("bucket:")) return null;
  const raw = key.slice("bucket:".length);
  if (!/^-?\d+$/.test(raw)) return null;
  const hour = Number(raw);
  return Number.isSafeInteger(hour) ? hour : null;
}

function ineligiblePerson(requiredOs, mismatchReason, { os, siteUrl }) {
  if (isPreviewSite(siteUrl)) return "preview-site";
  if (os && os !== requiredOs) return mismatchReason;
  return null;
}

/** Why a download intent is not a possible new Mac person, or null when it is.
 * An unknown device and an unknown site both count: the doorway cannot name
 * every User-Agent, and losing a real person is worse than one extra. */
export function notAMacPerson(fields) {
  return ineligiblePerson(MAC_OS, "not-mac", fields);
}

/** Windows twin of notAMacPerson. */
export function notAWindowsPerson(fields) {
  return ineligiblePerson(WINDOWS_OS, "not-windows", fields);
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

const CHANNEL_LABELS = {
  direct: "Direct installer",
  msix: "Microsoft Store",
  store: "Microsoft Store",
  packaged: "Microsoft Store",
};

const CPU_LABELS = {
  intel: "Intel",
  amd: "AMD",
  qualcomm: "Qualcomm",
};

const GPU_LABELS = {
  nvidia: "NVIDIA",
  amd: "AMD",
  intel: "Intel",
  qualcomm: "Qualcomm",
};

const RAM_LABELS = {
  "<=8": "Up to 8 GB RAM",
  "16": "16 GB RAM",
  "32": "32 GB RAM",
  "64+": "64+ GB RAM",
};

function validateSeedPayload(payload) {
  if (!Number.isInteger(payload.total) || payload.total < 0) {
    return Response.json({ error: "invalid_total" }, { status: 400 });
  }
  if (payload.counter !== undefined && !Object.hasOwn(COUNTER_INSTANCES, payload.counter)) {
    return Response.json({ error: "invalid_counter" }, { status: 400 });
  }
  if (payload.knownPersonIds !== undefined) {
    if (
      !Array.isArray(payload.knownPersonIds) ||
      payload.knownPersonIds.length > MAX_SEED_LIST_LEN ||
      payload.knownPersonIds.some((id) => typeof id !== "string" || id.length === 0 || id.length > MAX_SEED_ID_LEN)
    ) {
      return Response.json({ error: "invalid_known_person_ids" }, { status: 400 });
    }
  }
  if (payload.recentTimestamps !== undefined) {
    if (
      !Array.isArray(payload.recentTimestamps) ||
      payload.recentTimestamps.length > MAX_SEED_LIST_LEN ||
      payload.recentTimestamps.some((ts) => typeof ts !== "number" || !Number.isFinite(ts) || ts < 0)
    ) {
      return Response.json({ error: "invalid_recent_timestamps" }, { status: 400 });
    }
  }
  return null;
}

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
    if (!payload || typeof payload !== "object" || Array.isArray(payload)) {
      return Response.json({ error: "invalid_json" }, { status: 400 });
    }

    let counterKey;
    if (url.pathname === "/seed") {
      const err = validateSeedPayload(payload);
      if (err) return err;
      counterKey = payload.counter ?? "mac";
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
      if (payload.counter !== undefined && !Object.hasOwn(COUNTER_INSTANCES, payload.counter)) {
        return Response.json({ error: "invalid_counter" }, { status: 400 });
      }
      counterKey = payload.counter ?? "mac";
    } else {
      if (!Object.hasOwn(EVENT_COUNTER_ROUTES, payload.event)) {
        return Response.json({ error: "invalid_event" }, { status: 400 });
      }
      if (
        typeof payload.eventId !== "string" ||
        payload.eventId.length === 0 ||
        payload.eventId.length > MAX_EVENT_ID_LEN
      ) {
        return Response.json({ error: "invalid_event_id" }, { status: 400 });
      }
      counterKey = EVENT_COUNTER_ROUTES[payload.event];
    }

    const instanceName = COUNTER_INSTANCES[counterKey];
    const id = env.DOWNLOAD_COUNTER.idFromName(instanceName);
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
      await storage.put({ counter: after, [key]: record });
      return Response.json(record);
    });
  }

  async handleSeed(payload) {
    const storage = this.ctx.storage;
    return this.ctx.blockConcurrencyWhile(async () => {
      const existingCounter = await storage.get("counter");
      const existingDeliveries = await storage.list({ prefix: "delivery:", limit: 1 });
      if (existingCounter !== undefined || existingDeliveries.size > 0) {
        return Response.json({ error: "already_seeded" }, { status: 409 });
      }

      const now = Date.now();
      const batch = { counter: payload.total };

      if (Array.isArray(payload.knownPersonIds) && payload.knownPersonIds.length > 0) {
        const prefix = payload.counter === "windows-first-open" ? "install:" : "person:";
        for (const id of payload.knownPersonIds) {
          if (typeof id === "string" && id.length > 0) {
            batch[`${prefix}${await keyedHash(id, this.env.IP_HASH_SECRET)}`] = now;
          }
        }
      }

      if (payload.counter === "windows-first-open" && Array.isArray(payload.recentTimestamps)) {
        const currentHour = Math.floor(now / HOUR_MS);
        const oldestHour = currentHour - (SEVEN_DAY_HOURS - 1);
        const counts = new Map();
        for (const ts of payload.recentTimestamps) {
          if (typeof ts !== "number" || !Number.isFinite(ts) || ts < 0) continue;
          const hour = Math.floor(ts / HOUR_MS);
          if (hour >= oldestHour && hour <= currentHour) {
            counts.set(hour, (counts.get(hour) ?? 0) + 1);
          }
        }
        for (const [hour, count] of counts) {
          batch[`bucket:${hour}`] = count;
        }
      }

      await storage.put(batch);
      return Response.json({ total: payload.total });
    });
  }

  async handleCount(payload) {
    if (payload.event === "app.launched") {
      return this.handleWindowsFirstOpen(payload);
    }
    if (payload.event === "windows_download_clicked" || payload.event === "windows_download_redirect") {
      return this.handleDownloadCount(payload, "windows");
    }
    return this.handleDownloadCount(payload, "mac");
  }

  async resolveExistingDelivery(deliveryKey, record, now, extraFields = {}) {
    if (record.status === "delivered") {
      return {
        respond: Response.json({ counted: true, total: record.total, ...extraFields, reason: "already-delivered" }),
      };
    }
    if (record.status === "failed") {
      return {
        respond: Response.json({ counted: true, total: record.total, ...extraFields, reason: "discord-rejected" }),
      };
    }
    if (record.leaseUntil > now) {
      return { respond: new Response(null, { status: 503, headers: { "Retry-After": "2" } }) };
    }
    const updated = { ...record, leaseUntil: now + LEASE_MS };
    await this.ctx.storage.put(deliveryKey, updated);
    return { record: updated };
  }

  async deliverWithLease(deliveryKey, record, content, extraFields = {}) {
    const safeContent = this.env.SMOKE === "true" ? `🧪 SMOKE TEST — ignore\n${content}` : content;
    const result = await postToDiscord(this.env.DISCORD_WEBHOOK_URL, safeContent, {
      timeoutMs: DISCORD_ATTEMPT_TIMEOUT_MS,
      maxRetryDelayMs: MAX_RETRY_DELAY_MS,
    });

    if (result.outcome === "delivered") {
      await this.ctx.storage.put(deliveryKey, { ...record, status: "delivered" });
      return Response.json({ counted: true, total: record.total, ...extraFields });
    }

    if (result.outcome === "rejected") {
      await this.ctx.storage.put(deliveryKey, { ...record, status: "failed", failedStatus: result.status });
      console.error(
        `download-counter: Discord permanently rejected post (status ${result.status}) for delivery=${deliveryKey}, total=${record.total}`,
      );
      return Response.json({ counted: true, total: record.total, ...extraFields, reason: "discord-rejected" });
    }

    // Exhausted network/429/5xx retries. Clear the lease immediately so
    // PostHog's next retry can reacquire it right away.
    await this.ctx.storage.put(deliveryKey, { ...record, leaseUntil: 0 });
    return new Response(null, { status: 502 });
  }

  async handleDownloadCount(payload, platform) {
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

    const qualifies =
      platform === "windows"
        ? qualifiesWindowsDownloadIntent({ event, excludedReason, sourceBucket })
        : qualifiesDownloadIntent({ event, excludedReason, sourceBucket });
    if (!qualifies) {
      return Response.json({ counted: false, reason: "excluded" });
    }
    const ineligibleReason =
      platform === "windows" ? notAWindowsPerson({ os, siteUrl }) : notAMacPerson({ os, siteUrl });
    if (ineligibleReason) {
      return Response.json({ counted: false, reason: ineligibleReason });
    }

    const storage = this.ctx.storage;
    const deliveryKey = `delivery:${eventId}`;

    const decision = await this.ctx.blockConcurrencyWhile(async () => {
      const now = Date.now();
      const record = await storage.get(deliveryKey);
      if (record) {
        return this.resolveExistingDelivery(deliveryKey, record, now);
      }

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

    const isOffsite =
      platform === "windows"
        ? isOffsiteWindowsRedirect({ event, sourceBucket })
        : isOffsiteRedirect({ event, sourceBucket });

    const content = formatMessage({
      platform,
      total: record.total,
      isOffsite,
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

    return this.deliverWithLease(deliveryKey, record, content);
  }

  async handleWindowsFirstOpen(payload) {
    const {
      eventId,
      app,
      environment,
      isFreshInstall,
      personId,
      appVersion,
      osVersion,
      packaging,
      cpuVendor,
      gpuVendors,
      ramGbBucket,
    } = payload;

    const excludedVersion = typeof appVersion === "string" && EXCLUDED_APP_VERSION_RE.test(appVersion);
    if (
      app !== "enviouswispr-windows" ||
      environment !== "production" ||
      isFreshInstall !== true ||
      typeof personId !== "string" ||
      personId.length === 0 ||
      excludedVersion
    ) {
      return Response.json({ counted: false, reason: "excluded" });
    }

    const storage = this.ctx.storage;
    const deliveryKey = `delivery:${eventId}`;

    const decision = await this.ctx.blockConcurrencyWhile(async () => {
      const now = Date.now();
      const record = await storage.get(deliveryKey);
      if (record) {
        return this.resolveExistingDelivery(deliveryKey, record, now, {
          last24h: record.last24h,
          last7d: record.last7d,
        });
      }

      const installKey = `install:${await keyedHash(personId, this.env.IP_HASH_SECRET)}`;
      if ((await storage.get(installKey)) !== undefined) {
        return { respond: Response.json({ counted: false, reason: "duplicate" }) };
      }

      const storedCounter = (await storage.get("counter")) ?? 0;
      const total = storedCounter + 1;

      const currentHour = Math.floor(now / HOUR_MS);
      const min24hHour = currentHour - (TWENTY_FOUR_HOURS - 1);
      const min7dHour = currentHour - (SEVEN_DAY_HOURS - 1);

      const bucketEntries = await storage.list({ prefix: "bucket:" });
      const currentBucketKey = `bucket:${currentHour}`;
      const currentBucketCount = (bucketEntries.get(currentBucketKey) ?? 0) + 1;

      let sum24h = currentBucketCount;
      let sum7d = currentBucketCount;
      const staleBucketKeys = [];

      for (const [key, value] of bucketEntries) {
        const hour = parseBucketHour(key);
        if (hour === null || typeof value !== "number") continue;
        if (hour < min7dHour) {
          staleBucketKeys.push(key);
          continue;
        }
        if (hour === currentHour) continue;
        if (hour <= currentHour) {
          sum7d += value;
          if (hour >= min24hHour) {
            sum24h += value;
          }
        }
      }

      const last7d = Math.min(total, sum7d);
      const last24h = Math.min(last7d, sum24h);
      const newRecord = {
        status: "pending",
        total,
        last24h,
        last7d,
        leaseUntil: now + LEASE_MS,
        createdAt: now,
      };

      await storage.put({
        counter: total,
        [installKey]: now,
        [currentBucketKey]: currentBucketCount,
        [deliveryKey]: newRecord,
      });

      if (staleBucketKeys.length > 0) {
        await storage.delete(staleBucketKeys);
      }
      if (Math.random() < PRUNE_PROBABILITY) {
        await pruneOldDeliveryRecords(storage, now);
      }
      return { record: newRecord };
    });

    if (decision.respond) {
      return decision.respond;
    }
    const record = decision.record;

    const content = formatWindowsFirstOpenMessage({
      total: record.total,
      last24h: record.last24h,
      last7d: record.last7d,
      appVersion,
      osVersion,
      packaging,
      cpuVendor,
      gpuVendors,
      ramGbBucket,
    });

    return this.deliverWithLease(deliveryKey, record, content, {
      last24h: record.last24h,
      last7d: record.last7d,
    });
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

function formatMessage({
  platform = "mac",
  total,
  isOffsite,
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
}) {
  const headline =
    platform === "windows"
      ? `:tada: **Windows Download #${total}!** Someone just grabbed EnviousWispr for Windows`
      : `:tada: **Download #${total}!** Someone just grabbed EnviousWispr`;
  const resolvedCountry = cardText(country) || "Unknown location";
  const cityText = cardText(city);
  const location = cityText ? `${cityText}, ${resolvedCountry}` : resolvedCountry;
  const flag = /^[a-z]{2}$/i.test(cardText(countryCode)) ? `:flag_${countryCode.toLowerCase()}: ` : "";
  const referrerValue = (referrer !== "$direct" && cardLink(referrer)) || "Direct visit";
  const campaignText = cardText(campaign);
  const campaignLine = campaignText ? `\n> **Campaign:** ${campaignText}` : "";

  if (isOffsite) {
    const sourceLabel = SOURCE_LABELS[sourceBucket] ?? "an off-site link";
    return (
      `${headline}\n` +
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
    `${headline}\n` +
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

function formatWindowsOs(osVersion) {
  if (typeof osVersion !== "string") return "";
  const trimmed = osVersion.trim();
  if (!trimmed) return "";
  const match = trimmed.match(/^10\.0\.(\d+)/);
  if (match) {
    const build = Number(match[1]);
    if (build >= 22000) {
      return `Windows 11 (${build})`;
    }
  }
  return `Windows (${cardText(trimmed)})`;
}

function formatWindowsHardware({ cpuVendor, gpuVendors, ramGbBucket }) {
  const parts = [];
  const cpuKey = typeof cpuVendor === "string" ? cpuVendor.trim().toLowerCase() : "";
  if (cpuKey && Object.hasOwn(CPU_LABELS, cpuKey)) {
    parts.push(CPU_LABELS[cpuKey]);
  }

  const gpuRaw = typeof gpuVendors === "string" ? gpuVendors.trim().toLowerCase() : "";
  if (gpuRaw === "none") {
    parts.push("CPU only");
  } else if (gpuRaw && gpuRaw !== "unknown") {
    const names = [];
    for (const token of gpuRaw.split(",")) {
      const key = token.trim();
      if (Object.hasOwn(GPU_LABELS, key) && !names.includes(GPU_LABELS[key])) {
        names.push(GPU_LABELS[key]);
      }
    }
    if (names.length > 0) {
      parts.push(`${names.join(" + ")} GPU`);
    }
  }

  const ramRaw = typeof ramGbBucket === "string" ? ramGbBucket.trim() : "";
  if (ramRaw && Object.hasOwn(RAM_LABELS, ramRaw)) {
    parts.push(RAM_LABELS[ramRaw]);
  }
  return parts;
}

function formatWindowsFirstOpenMessage({
  total,
  last24h,
  last7d,
  appVersion,
  osVersion,
  packaging,
  cpuVendor,
  gpuVendors,
  ramGbBucket,
}) {
  const pkgKey = typeof packaging === "string" ? packaging.trim().toLowerCase() : "";
  const channelLabel = CHANNEL_LABELS[pkgKey] ?? "Unknown";

  const details = [];
  const verText = cardText(typeof appVersion === "string" ? appVersion.trim() : "");
  if (verText) details.push(`v${verText}`);
  const osLabel = formatWindowsOs(osVersion);
  if (osLabel) details.push(osLabel);
  details.push(...formatWindowsHardware({ cpuVendor, gpuVendors, ramGbBucket }));

  const detailsLine = details.length > 0 ? `\n${details.join(" · ")}` : "";
  return (
    `**New Windows user #${total}**\n` +
    `**Channel:** ${channelLabel}\n` +
    `Last 24h: ${last24h} · Last 7 days: ${last7d} · All time: ${total}` +
    detailsLine
  );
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
