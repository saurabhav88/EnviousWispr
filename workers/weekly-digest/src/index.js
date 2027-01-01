/**
 * EnviousWispr Weekly Digest - Cloudflare Worker (issues #1243, #1589)
 *
 * Runs Monday 09:00 America/New_York via QStash HTTP trigger (#3570) and posts ONE Discord
 * message with eight sections: all website traffic (Cloudflare), tracked visitor
 * activity (PostHog), downloads (GitHub + Homebrew + PostHog), app usage (PostHog), meeting
 * echo cleanup (PostHog, #4355), the Ollama model list and its weekly routine (#3837), the cloud model routine
 * (#4353), and the week's errors on the current release line (Sentry, #1965).
 *
 * ORCHESTRATION OWNERSHIP. This file resolves the report window ONCE, resolves
 * the dev-ID exclusion ONCE, schedules every outbound query itself under one
 * concurrency limiter, assembles ONE payload, and decides whether the run was
 * clean. Transport, retry, limiting and Discord protocol belong to
 * `workers/shared`; the SQL, the window, the failure policy and every sentence
 * the founder reads belong here.
 *
 * WHAT #1589 FIXED. Four of these were WRONG NUMBERS rather than missing ones,
 * and a wrong number is worse than an absent one:
 *   - 5 concurrent PostHog queries against a documented 3-concurrent ceiling,
 *     with no retry and no HTTP status check at all.
 *   - Every failure rendered as "?" beside real figures, indistinguishable
 *     from a quiet week.
 *   - Active installs summed two Trends buckets over an 8-day window, counting
 *     anyone present in both twice: 210 reported where 189 was true.
 *   - Page views and visitors counted a DIFFERENT PRODUCT
 *     (app.enviousstaging.com) and localhost dev servers.
 *   - "All-time" downloads read only GitHub's first page: 30 of 45 releases.
 *   - A Cloudflare failure rendered as a confident 0.
 *   - The public trigger URL needed no secret and would post to Discord for
 *     anyone who knew it.
 *
 * Privacy: output and logs are counts, labels and durations only. Never a
 * distinct_id, never a response body, never the API key or trigger secret.
 */

import {
  MAC_PRODUCTION_CLAUSE,
  productionClauseFor,
  querySection,
  resolveDevIds,
  rowsToObjects,
  runLimited,
  windowClause,
} from "../../shared/posthog.js";
import { deliverReport } from "../../shared/discord.js";
import { readNewestReceipt } from "./run-log.js";
import { DOWNLOAD_INTENT_SQL, OFFSITE_REDIRECT_SQL } from "../../shared/download-intent.js";
import {
  fetchSentrySection,
  formatSentrySection,
  formatSentryUnavailable,
} from "../../reporting/sentry-section.js";

const WORKER_LABEL = "weekly_digest";

/** PostHog allows only 3 concurrent queries per project (#1588), and that
 * project is shared with EnviousStaging. Two in flight leaves a slot of
 * headroom. This is the GLOBAL ceiling for this run: sections describe their
 * work, they never schedule it, because two limiters of 2 is a limiter of 4. */
const CONCURRENCY_LIMIT = 2;

const REPORT_DAYS = 7;

/** The EnviousWispr website's own hosts. Everything else in PostHog project
 * 354235 belongs to another product or to a local dev server
 * (analytics-operations.md FACT: posthog-project-is-shared-with-enviousstaging).
 *
 * `www` does not appear in 30 days of live data and is listed anyway: its
 * absence is a fact about today's DNS, not a guarantee. */
const SITE_HOSTS = ["enviouswispr.com", "www.enviouswispr.com"];

/**
 * The trigger gate, as its own function so it can be tested without running a
 * digest. Exported for that reason: the handler's only other path is
 * `runDigest`, which reaches PostHog, Cloudflare, GitHub and Discord, so a test
 * that drove the handler to prove the gate OPENS would either hit production or
 * assert something weaker than "the gate opened". It did both, briefly.
 *
 * HEADER ONLY, deliberately. A `?token=` form would put the secret in the URL,
 * where it survives in browser and shell history, proxies and request logs;
 * leaking it restores exactly the unauthenticated Discord-posting access this
 * gate exists to close. The daily report also accepts a query param -
 * pre-existing, out of scope here, and not a reason to copy it.
 *
 * Fails CLOSED: an unset TRIGGER_SECRET refuses everything, so a
 * half-configured deploy cannot be triggered by anyone.
 */
export function isAuthorizedTrigger(request, env) {
  if (!env.TRIGGER_SECRET) return false;
  return request.headers.get("x-trigger-secret") === env.TRIGGER_SECRET;
}

export default {
  async scheduled(event, env) {
    await runDigest(env);
  },

  /**
   * Manual trigger. Secret-gated and FAILS CLOSED: the workers.dev URL is
   * public, and before #1589 any request to it posted a real digest to Discord.
   * An unset TRIGGER_SECRET refuses everything, so a half-configured deploy
   * cannot be triggered by anyone.
   */
  async fetch(request, env) {
    if (!isAuthorizedTrigger(request, env)) {
      return new Response("unauthorized\n", { status: 401 });
    }
    try {
      const content = await runDigest(env);
      return new Response(content + "\n", { status: 200 });
    } catch (err) {
      // Deliberately posts nothing here. runDigest owns every Discord request;
      // a second post from this layer is how a failed run tells the founder
      // twice, or tells him after he already has the digest.
      return new Response("weekly digest failed: " + err.message + "\n", { status: 500 });
    }
  },
};

// ----- Window ---------------------------------------------------------------

/**
 * Seven whole UTC days, HALF-OPEN: `start` inclusive, `end` exclusive.
 *
 * The shipped worker used `now - 7d` to `now` with BOTH ends inclusive, which
 * is eight calendar dates. That is what produced a second weekly Trends bucket
 * and, with the bucket-summing extractor, the 210-vs-189 double count. A
 * half-open range is also what stops consecutive weeks sharing a day.
 *
 * UTC days, not Eastern days. KNOWN LIMIT, recorded rather than hidden: the
 * daily report measures Eastern calendar days, so a week of daily reports and
 * one weekly digest cover windows offset by the Eastern UTC offset and will not
 * reconcile to the exact person. Aligning them means sharing the daily report's
 * timezone machinery, which is a separate change with its own risk to a working
 * worker.
 */
export function resolveWeekWindow(now = new Date()) {
  const end = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate()));
  const start = new Date(end.getTime() - REPORT_DAYS * 86400000);
  return Object.freeze({
    start,
    end,
    win: windowClause(start, end),
    startDay: start.toISOString().slice(0, 10),
    // The last day INCLUDED, for display and for Cloudflare's inclusive filter.
    // Never `end` itself: that day is outside the window.
    lastDay: new Date(end.getTime() - 86400000).toISOString().slice(0, 10),
  });
}

// ----- Cloudflare -----------------------------------------------------------

/**
 * Site-wide traffic. One request, a different API with no shared ceiling, so it
 * runs outside the PostHog limiter.
 *
 * Every failure path throws. Before #1589 none of them did: a non-2xx, a
 * GraphQL `errors` array, or a missing zone all left `zone` undefined, the
 * totals loops ran over empty arrays, and the digest reported a confident 0
 * unique visitors. Three distinct producers of one silent wrong answer.
 */
export async function fetchCloudflareStats(env, window, { fetchFn = fetch } = {}) {
  const token = typeof env?.CF_ANALYTICS_TOKEN === "string" ? env.CF_ANALYTICS_TOKEN.trim() : "";
  if (!token) {
    throw new Error("Cloudflare Analytics token is missing");
  }

  const query = `query {
    viewer {
      zones(filter: {zoneTag: "${env.CF_ZONE_ID}"}) {
        totals: httpRequests1dGroups(
          limit: ${REPORT_DAYS}
          filter: {date_geq: "${window.startDay}", date_leq: "${window.lastDay}"}
        ) {
          sum { requests pageViews }
          uniq { uniques }
        }
        byDay: httpRequests1dGroups(
          limit: ${REPORT_DAYS}
          filter: {date_geq: "${window.startDay}", date_leq: "${window.lastDay}"}
        ) {
          dimensions { date }
          sum {
            pageViews
            countryMap { clientCountryName requests }
          }
        }
      }
    }
  }`;

  // NOTE: the former "Top Referrers" query (httpRequestsAdaptiveGroups {
  // refererHost }) was removed (#1243): refererHost is rejected by the
  // Cloudflare API on the zone dataset (the valid field, clientRefererHost, is
  // paid-only), so the section was silently empty. Download attribution now
  // comes from PostHog source_bucket.
  const res = await fetchFn("https://api.cloudflare.com/client/v4/graphql", {
    method: "POST",
    headers: {
      Authorization: `Bearer ${token}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ query }),
  });
  if (!res.ok) throw new Error(`Cloudflare Analytics HTTP ${res.status}`);

  const body = await res.json();
  // GraphQL answers 200 with an `errors` array, so a status-only check passes
  // and `zone` is still undefined. Separate producer, separate check.
  if (Array.isArray(body?.errors) && body.errors.length > 0) {
    throw new Error("Cloudflare Analytics returned GraphQL errors");
  }
  const zone = body?.data?.viewer?.zones?.[0];
  if (!zone) throw new Error("Cloudflare Analytics returned no zone");

  // A 200 carrying a zone but no `totals`/`byDay` array, or groups missing
  // their numeric fields, is malformed - NOT an empty week. `|| []` and `|| 0`
  // would turn exactly that into a confident zero, which is the silent-zero
  // failure this function exists to remove; it would just move one level
  // deeper. An EMPTY array is still legitimate (a genuinely dead week), so the
  // check is on the SHAPE, never on the length.
  if (!Array.isArray(zone.totals) || !Array.isArray(zone.byDay)) {
    throw new Error("Cloudflare Analytics returned a zone without totals/byDay");
  }

  let totalRequests = 0, totalPageViews = 0, summedDailyUniques = 0;
  const countries = {};
  const num = (value, field) => {
    if (typeof value !== "number" || !Number.isFinite(value)) {
      throw new Error(`Cloudflare Analytics returned a non-numeric ${field}`);
    }
    return value;
  };
  for (const g of zone.totals) {
    totalRequests += num(g?.sum?.requests, "requests");
    totalPageViews += num(g?.sum?.pageViews, "pageViews");
    summedDailyUniques += num(g?.uniq?.uniques, "uniques");
  }
  for (const g of zone.byDay) {
    // countryMap may legitimately be absent for a day with no traffic; a
    // PRESENT but malformed entry is not tolerated. The NAME is validated
    // alongside the count: a missing one becomes the object key "undefined" and
    // gets published as a busiest place, which is a wrong answer wearing a
    // country's clothes.
    for (const c of g?.sum?.countryMap ?? []) {
      const country = c?.clientCountryName;
      if (typeof country !== "string" || country.length === 0) {
        throw new Error("Cloudflare Analytics returned a country entry without a name");
      }
      countries[country] = (countries[country] || 0) + num(c?.requests, "countryMap.requests");
    }
  }

  return {
    totalRequests,
    totalPageViews,
    // Named for what it IS. This sums each day's unique-IP count, so a visitor
    // on three days counts three times; calling it "unique visitors" was the
    // label lying about the arithmetic (founder decision 2026-08-01: relabel,
    // do not change the query).
    summedDailyUniques,
    topCountries: Object.entries(countries).sort((a, b) => b[1] - a[1]).slice(0, 5),
  };
}

// ----- GitHub ---------------------------------------------------------------

const GITHUB_PAGE_SIZE = 100;
// Bound on pages walked. 45 releases exist today; 50 pages is 5,000 releases,
// far beyond any real state, and it exists only so a malformed paging response
// cannot spin forever inside a Worker's wall clock.
const GITHUB_MAX_PAGES = 50;

/**
 * All-time DMG downloads across EVERY release.
 *
 * The shipped version made one unpaginated request. GitHub's default page size
 * is 30 and this repo has 45 releases, so the "All-Time" figure silently
 * omitted 15 releases' worth of downloads.
 *
 * A mid-pagination failure throws rather than returning the pages gathered so
 * far: a total assembled from 2 of 5 pages is a plausible, confidently wrong
 * number, which is the exact defect class this change exists to remove.
 */
export async function fetchGitHubDownloads(env, { fetchFn = fetch } = {}) {
  const headers = { "User-Agent": "EnviousWispr-Digest-Worker" };
  if (env.GITHUB_TOKEN) headers.Authorization = `token ${env.GITHUB_TOKEN}`;

  let directDownloads = 0;
  let versionedDownloads = 0;
  let latestVersion = "?";

  for (let page = 1; page <= GITHUB_MAX_PAGES; page += 1) {
    const res = await fetchFn(
      `https://api.github.com/repos/${env.GITHUB_REPO}/releases?per_page=${GITHUB_PAGE_SIZE}&page=${page}`,
      { headers }
    );
    if (!res.ok) throw new Error(`GitHub releases HTTP ${res.status}`);
    const releases = await res.json();
    if (!Array.isArray(releases)) throw new Error("GitHub releases returned a non-array");

    if (page === 1) {
      const tag = releases[0]?.tag_name;
      if (releases.length && typeof tag !== "string") {
        throw new Error("GitHub releases returned a release without a tag_name");
      }
      latestVersion = tag || "?";
    }
    for (const rel of releases) {
      // `rel.assets || []` would treat a release whose asset list is MISSING as
      // a release with no downloads, silently undercounting the all-time total
      // while reporting success. A release with an empty array is different and
      // legitimate: some releases genuinely ship no dmg.
      if (!Array.isArray(rel?.assets)) {
        throw new Error("GitHub releases returned a release without an assets array");
      }
      for (const asset of rel.assets) {
        // A non-string name silently fails the .dmg test and skips a real
        // asset, which is the same undercount by a different route.
        if (typeof asset?.name !== "string") {
          throw new Error("GitHub releases returned an asset without a name");
        }
        if (!asset.name.endsWith(".dmg")) continue;
        // Same class as the PostHog and Cloudflare checks: a 200 whose body is
        // the wrong shape must not become a number. `|| 0` here would silently
        // undercount a dmg whose counter came back null or a string, which
        // reads as a quiet week rather than as the malformed response it is.
        if (
          typeof asset.download_count !== "number" ||
          !Number.isFinite(asset.download_count) ||
          asset.download_count < 0
        ) {
          throw new Error("GitHub releases returned a non-numeric download_count");
        }
        if (asset.name === "EnviousWispr.dmg") {
          directDownloads += asset.download_count;
        } else {
          versionedDownloads += asset.download_count;
        }
      }
    }
    if (releases.length < GITHUB_PAGE_SIZE) {
      return { directDownloads, versionedDownloads, latestVersion };
    }
  }
  throw new Error(`GitHub releases exceeded ${GITHUB_MAX_PAGES} pages`);
}

// ----- Homebrew Cask analytics ----------------------------------------------

function isPlainObject(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}

/**
 * Official Homebrew Cask opt-in analytics from formulae.brew.sh.
 *
 * Reads 30-day and 365-day install counts for `HOMEBREW_CASK_TOKEN`. Strictly
 * validates every field read from the JSON payload so a malformed 200 response
 * degrades the line instead of printing a silent zero or undefined.
 */
export async function fetchHomebrewDownloads(env, { fetchFn = fetch } = {}) {
  const apiUrl = env?.HOMEBREW_CASK_API_URL;
  if (typeof apiUrl !== "string" || !apiUrl.startsWith("https://")) {
    throw new Error("HOMEBREW_CASK_API_URL is missing or not https");
  }
  let parsedUrl;
  try {
    parsedUrl = new URL(apiUrl);
  } catch {
    throw new Error("HOMEBREW_CASK_API_URL is not a valid URL");
  }
  if (parsedUrl.protocol !== "https:") {
    throw new Error("HOMEBREW_CASK_API_URL is missing or not https");
  }

  const token = env?.HOMEBREW_CASK_TOKEN;
  if (typeof token !== "string" || !/^[a-z0-9][a-z0-9@._+-]*$/.test(token)) {
    throw new Error("HOMEBREW_CASK_TOKEN is missing or invalid");
  }

  const res = await fetchFn(apiUrl, {
    headers: { "User-Agent": "EnviousWispr-Digest-Worker" },
  });
  if (!res.ok) throw new Error(`Homebrew API HTTP ${res.status}`);

  const body = await res.json();
  if (!isPlainObject(body) || body.token !== token) {
    throw new Error("Homebrew API returned an unexpected cask token");
  }
  if (!isPlainObject(body.analytics) || !isPlainObject(body.analytics.install)) {
    throw new Error("Homebrew API returned missing analytics.install");
  }

  const readWindow = (winKey) => {
    const bucket = body.analytics.install[winKey];
    if (!isPlainObject(bucket) || !Object.hasOwn(bucket, token)) {
      throw new Error(`Homebrew API returned missing install.${winKey} entry`);
    }
    const count = bucket[token];
    if (typeof count !== "number" || !Number.isInteger(count) || !Number.isFinite(count) || count < 0) {
      throw new Error(`Homebrew API returned an invalid install.${winKey} count`);
    }
    return count;
  };

  return {
    install30d: readWindow("30d"),
    install365d: readWindow("365d"),
  };
}

// ----- Ollama model list (#3837) --------------------------------------------

const DAY_MS = 86400000;

/** How far back the receipt read looks. Two weekly runs fit, so one receipt is
 * still visible when the digest itself skipped a week. */
const OLLAMA_RECEIPT_WINDOW_DAYS = 14;

/** A receipt older than this is "no recent receipt". Eight, not seven: in
 * summer the Monday digest (09:00 New York, 13:00 UTC) runs BEFORE that day's
 * routine (13:30 UTC) and reads last Monday's receipt, which is 7 days old.
 * This is an age threshold evaluated when the digest runs, not a promise to
 * notice a missed run within eight days. */
const OLLAMA_RECEIPT_MAX_AGE_DAYS = 8;

/** The one line the routine posts on the run-log issue at the end of every run
 * (workers/ollama-library-routine/routine-prompt.md, "Run receipt"). Fields are
 * exact and ordered: a new field is a new format, changed here and in the
 * prompt together. `result` is `none` or a link into this repository with a
 * bounded number, so the digest never prints an arbitrary URL and one receipt
 * can never push the payload over Discord's size limit. */
const OLLAMA_RECEIPT_RE =
  /^routine-run date=(\d{4}-\d{2}-\d{2}) scanned=(\d+) picked=([0-3]) mode=(issue|pr) outcome=(success|failure) result=(none|https:\/\/github\.com\/saurabhav88\/EnviousWispr\/(?:issues|pull)\/\d{1,7})$/;

/** The GitHub account the routine writes as (its GitHub tools act as the
 * founder's account; measured on the routine's own issue #3845). This names
 * the account, not exclusive routine authorship. */
const OLLAMA_RECEIPT_AUTHOR = "saurabhav88";

/** The attribution footer the cloud routines' GitHub tool appends below a
 * comment it writes ("\n\n---\n_Generated by ..._", measured on #4215
 * 2026-10-29). Both run logs accept it once, and nothing else in its place. */
const ROUTINE_TOOL_FOOTER = "---\n_Generated by [Claude Code](https://claude.ai/code)_";

/** One Ollama run-log comment body to a receipt, or null when it is not one.
 * The receipt is the FIRST line, matched whole. The routine's GitHub tool
 * appends its own attribution footer below it ("\n\n---\n_Generated by
 * ..._", measured on #4215 2026-10-29), so the rest of the body may be empty
 * or that footer and nothing else. */
function parseOllamaReceipt(body) {
  const [line, ...rest] = body.split(/\r?\n/);
  const tail = rest.join("\n").trim();
  if (tail !== "" && tail !== ROUTINE_TOOL_FOOTER) return null;
  const m = OLLAMA_RECEIPT_RE.exec(line);
  if (!m || m[0] !== line) return null;
  return { scanned: Number(m[2]), picked: Number(m[3]), mode: m[4], outcome: m[5], result: m[6] };
}

/**
 * The published Ollama list and the weekly routine's newest run receipt.
 *
 * Measures the routine's OWN activity, not the feed's age: the routine adds
 * nothing most weeks, so an old `updated` date is normal and would make a
 * healthy routine look dead. Same shape discipline as every other fetch here:
 * a malformed 200 throws and costs this section, never becomes a quiet answer.
 *
 * Configuration is a contract too. A missing or invalid var throws rather than
 * reading as "routine disabled", which would silence the warning this section
 * exists to give.
 */
export async function fetchOllamaListStatus(env, now, { fetchFn = fetch } = {}) {
  if (!/^\d+$/.test(env.OLLAMA_ROUTINE_LOG_ISSUE || "")) {
    throw new Error("OLLAMA_ROUTINE_LOG_ISSUE is missing or not an issue number");
  }
  if (typeof env.OLLAMA_LIBRARY_FEED_URL !== "string" || !env.OLLAMA_LIBRARY_FEED_URL.startsWith("https://")) {
    throw new Error("OLLAMA_LIBRARY_FEED_URL is missing or not https");
  }
  if (env.OLLAMA_ROUTINE_ENABLED !== "true" && env.OLLAMA_ROUTINE_ENABLED !== "false") {
    throw new Error('OLLAMA_ROUTINE_ENABLED must be exactly "true" or "false"');
  }

  const feedRes = await fetchFn(env.OLLAMA_LIBRARY_FEED_URL, {
    headers: { "User-Agent": "EnviousWispr-Digest-Worker" },
  });
  if (!feedRes.ok) throw new Error(`Ollama feed HTTP ${feedRes.status}`);
  const feed = await feedRes.json();
  if (
    feed === null || typeof feed !== "object" || feed.schema !== 1 ||
    !Array.isArray(feed.models) || typeof feed.updated !== "string" ||
    !/^\d{4}-\d{2}-\d{2}$/.test(feed.updated) ||
    // Date.parse rolls an impossible date over ("2026-02-30" reads as March 2),
    // so the round trip must give back exactly the date that was written.
    Number.isNaN(Date.parse(`${feed.updated}T00:00:00Z`)) ||
    new Date(`${feed.updated}T00:00:00Z`).toISOString().slice(0, 10) !== feed.updated
  ) {
    throw new Error("Ollama feed returned an unexpected shape");
  }
  const todayUTC = Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate());
  const rawFeedAge = Math.floor((todayUTC - Date.parse(`${feed.updated}T00:00:00Z`)) / DAY_MS);

  // Ollama's read policy, unchanged by the shared reader (#4353): one page of
  // comments updated in the last 14 days, a full page refused, and receipts
  // created more than 14 days ago ignored.
  const windowStartMs = now.getTime() - OLLAMA_RECEIPT_WINDOW_DAYS * DAY_MS;
  const newest = await readNewestReceipt({
    fetchFn,
    repo: env.GITHUB_REPO,
    issue: env.OLLAMA_ROUTINE_LOG_ISSUE,
    token: env.GITHUB_TOKEN,
    login: OLLAMA_RECEIPT_AUTHOR,
    now,
    oldestMs: windowStartMs,
    pages: { mode: "single", since: new Date(windowStartMs).toISOString() },
    parse: parseOllamaReceipt,
  });
  const lastRun = newest && {
    createdMs: newest.createdMs,
    date: new Date(newest.createdMs).toISOString().slice(0, 10),
    ...newest.receipt,
  };

  return {
    enabled: env.OLLAMA_ROUTINE_ENABLED === "true",
    feedRows: feed.models.length,
    feedUpdated: feed.updated,
    feedAgeDays: Math.max(rawFeedAge, 0),
    feedUpdatedInFuture: rawFeedAge < 0,
    lastRun: lastRun && { ...lastRun, ageMs: now.getTime() - lastRun.createdMs },
  };
}

// ----- Cloud model list (#4353 PR 5) ----------------------------------------

/** The cloud routine's run log can hold every run since activation, one
 * comment per run plus rare missing-run notices, and the newest receipt is on
 * the LAST page (GitHub lists oldest first). Twenty pages is 2,000 comments,
 * about 19 years of weekly runs; a longer log is refused, never truncated. */
const CLOUD_RUN_LOG_MAX_PAGES = 20;

/** Same threshold and reasoning as OLLAMA_RECEIPT_MAX_AGE_DAYS: evaluated when
 * the digest runs, not a promise to notice a missed run within eight days. */
const CLOUD_RECEIPT_MAX_AGE_DAYS = 8;

/** The receipt line Stage 2 writes as the first line of its one run-log comment
 * per run (workers/cloud-models-routine/README.md "Durable records" and
 * routine-prompt.md Step 6). Fields are exact and ordered. Counts are 0..9999
 * with no leading zero; the run ID is a positive integer checked as safe. */
const COUNT = "(0|[1-9]\\d{0,3})";
const CLOUD_RECEIPT_RE = new RegExp(
  "^cloud-routine-run date=(\\d{4}-\\d{2}-\\d{2}) run=([1-9]\\d{0,15}) providers=3 " +
    `candidates=${COUNT} added=${COUNT} failed=${COUNT} ` +
    "outcome=(success|partial|failure|nochange) result=(merged|review-blocked|none)$"
);

/** The comment's only other part: one hidden JSON state block. The digest
 * reads only its binding fields and never prints any of it. */
const CLOUD_RECORD_RE = /^<!-- cloud-routine-record (\{[\s\S]*\}) -->$/;

const GITHUB_LOGIN_RE = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})(?:\[bot\])?$/;
const GITHUB_REPO_RE = /^[A-Za-z0-9-]{1,39}\/[A-Za-z0-9._-]{1,100}$/;

function isCanonicalDay(day) {
  const ms = Date.parse(`${day}T00:00:00Z`);
  return !Number.isNaN(ms) && new Date(ms).toISOString().slice(0, 10) === day;
}

/** One cloud run-log comment body to a receipt.
 *
 * Returns null for a writer comment that is not a receipt at all (for example
 * Stage 2's `cloud-routine-missing` notice). THROWS for a comment that starts as
 * a receipt but breaks the contract: the writer is the one trusted identity, so
 * a malformed receipt from it is a broken contract, and skipping it could show
 * an older healthy run in place of a newer bad one. */
export function parseCloudReceipt(body, repo) {
  const newline = body.indexOf("\n");
  const line = (newline === -1 ? body : body.slice(0, newline)).replace(/\r$/, "");
  if (!line.startsWith("cloud-routine-run ")) return null;
  const m = CLOUD_RECEIPT_RE.exec(line);
  if (!m || m[0] !== line) throw new Error("cloud run log holds a malformed receipt line");
  const [, date, run, candidates, added, failed, outcome, result] = m;
  if (!isCanonicalDay(date)) throw new Error("cloud run log holds a receipt with an impossible date");
  if (!Number.isSafeInteger(Number(run))) throw new Error("cloud run log holds a receipt with an unsafe run ID");

  // Stage 2 writes through the same GitHub tool as the Ollama routine, so the
  // only things below the line are the one state block and, optionally, that
  // tool's footer once, after a blank line (founder decision 2026-11-05, #4353).
  let tail = newline === -1 ? "" : body.slice(newline + 1).trim();
  if (tail.endsWith("\n\n" + ROUTINE_TOOL_FOOTER)) {
    tail = tail.slice(0, -(ROUTINE_TOOL_FOOTER.length + 2)).trimEnd();
  }
  const block = CLOUD_RECORD_RE.exec(tail);
  if (!block) throw new Error("cloud run log holds a receipt without exactly one record block");
  let record;
  try {
    record = JSON.parse(block[1]);
  } catch (_) {
    throw new Error("cloud run log holds a record block that is not JSON");
  }
  if (
    record === null || typeof record !== "object" || Array.isArray(record) ||
    record.schema !== 1 || record.repository !== repo ||
    record.runID !== run || record.runDate !== date
  ) {
    throw new Error("cloud run log holds a record that does not match its receipt");
  }
  return {
    date,
    run,
    candidates: Number(candidates),
    added: Number(added),
    failed: Number(failed),
    outcome,
    result,
  };
}

/**
 * The cloud model routine's newest run receipt.
 *
 * Configuration is a contract, as for Ollama: a missing or invalid enabled
 * state throws rather than reading as "disabled". Disabled makes NO run-log
 * request: the routine is not activated, its issue and writer may not exist
 * yet, and the section says monitoring is off by configuration.
 */
export async function fetchCloudModelListStatus(env, now, { fetchFn = fetch } = {}) {
  const enabled = env.CLOUD_MODEL_ROUTINE_ENABLED;
  if (enabled !== "true" && enabled !== "false") {
    throw new Error('CLOUD_MODEL_ROUTINE_ENABLED must be exactly "true" or "false"');
  }
  if (enabled === "false") return { enabled: false };

  if (!/^[1-9]\d{0,8}$/.test(env.CLOUD_MODEL_ROUTINE_LOG_ISSUE || "")) {
    throw new Error("CLOUD_MODEL_ROUTINE_LOG_ISSUE is missing or not an issue number");
  }
  if (!GITHUB_LOGIN_RE.test(env.CLOUD_MODEL_ROUTINE_WRITER_LOGIN || "")) {
    throw new Error("CLOUD_MODEL_ROUTINE_WRITER_LOGIN is missing or not a GitHub login");
  }
  if (!GITHUB_REPO_RE.test(env.GITHUB_REPO || "")) {
    throw new Error("GITHUB_REPO is missing or not owner/name");
  }

  // No age window: the latest known outcome stays visible however old it is,
  // so an old failure is never read as "no outcome known".
  const newest = await readNewestReceipt({
    fetchFn,
    repo: env.GITHUB_REPO,
    issue: env.CLOUD_MODEL_ROUTINE_LOG_ISSUE,
    token: env.GITHUB_TOKEN,
    login: env.CLOUD_MODEL_ROUTINE_WRITER_LOGIN,
    now,
    oldestMs: null,
    pages: { mode: "all", maxPages: CLOUD_RUN_LOG_MAX_PAGES },
    parse: (body) => parseCloudReceipt(body, env.GITHUB_REPO),
  });

  return {
    enabled: true,
    repo: env.GITHUB_REPO,
    lastRun: newest && {
      ...newest.receipt,
      postedDay: new Date(newest.createdMs).toISOString().slice(0, 10),
      ageMs: now.getTime() - newest.createdMs,
    },
  };
}

// ----- PostHog SQL ----------------------------------------------------------

const hostFilter = `properties.$host IN (${SITE_HOSTS.map((h) => `'${h}'`).join(", ")})`;

/** App usage. The ONLY query carrying the production predicate.
 *
 * `uniqExactIf` over the whole window, replacing a TrendsQuery whose two weekly
 * buckets were summed.
 *
 * ACTIVE means one successful DICTATION, not a launch (founder definition
 * 2026-08-01: "I consider doing at least one successful dictation as a sign of
 * usage"). Counting launches would include everyone who opened the app and
 * never dictated, under a sentence that says they used it - and it would make
 * the weekly headline a different metric from the daily report's, which has
 * always counted successful dictators.
 *
 * FRESH is `onboarding.started`, emitted when the user starts Setup
 * (OnboardingTelemetryObserver.setupStarted). It replaced `is_fresh_install`, which
 * is a STATE - `onboardingState != .completed` - and therefore stayed true on
 * every launch until setup finished, re-counting anyone who never finished as a
 * new install every single day and week. Measured over 30 days: 21 ids were
 * re-counted under the flag, 2 under the event, and those 2 look like genuine
 * re-onboards. For the 2026-07-25..08-01 week it reads 43 rather than 46, and
 * 43 is exactly the number of ids whose first-ever launch fell in that window.
 *
 * An install therefore means "began onboarding" (founder definition
 * 2026-08-01), which is what the label now literally says - and no more than
 * that. The line deliberately does NOT say "for the first time": Diagnostics
 * has a "Restart Onboarding" action (DiagnosticsSettingsView.swift:106), so an
 * existing user can emit this event again. It proves setup BEGAN in the window,
 * not that it was ever a first time, and claiming otherwise would be the same
 * overclaiming that made is_fresh_install misleading.
 *
 * Both numbers come from ONE query over the two event types rather than two
 * round trips; `WHERE event IN (...)` keeps it scoped. app.launched is no
 * longer read at all here. */
export function appUsageSql(prod, win) {
  return `SELECT
      uniqExactIf(distinct_id, event = 'dictation.completed' AND properties.result = 'success') AS active,
      uniqExactIf(distinct_id, event = 'onboarding.started') AS fresh
    FROM events
    WHERE event IN ('dictation.completed', 'onboarding.started') AND ${prod} AND ${win}`;
}

/** Windows direct-download installs with at least one successful dictation in
 * the week: one install is one distinct_id. A population of its own, so it
 * names the Windows app itself and never uses the Mac clause. `packaging` is
 * the Windows client's own stamp (PostHogTelemetryClient.cs): `direct` for the
 * download from our site, `msix` for the Store. No dev-id exclusion: that list
 * is built from the Mac's `-dev` version suffix, which Windows builds do not
 * carry. Local Windows builds report `development` and stay out; our own PCs
 * running the released app are counted, and the digest line says so. */
export function windowsDirectSql(win) {
  return `SELECT uniqExact(distinct_id) AS installs
    FROM events
    WHERE event = 'dictation.completed' AND properties.result = 'success'
      AND properties.environment = 'production' AND properties.app = 'enviouswispr-windows'
      AND properties.packaging = 'direct' AND ${win}`;
}

/** The week's active-user population (successful dictators), used ONCE as an
 * IN-membership test inside onboardActivateSql's `activated` column.
 *
 * Deliberately ${MAC_PRODUCTION_CLAUSE}, not the full production predicate. The argument is
 * re-derived here rather than copied from the daily report's identical-looking
 * subquery, because that file states plainly that its version is local and a
 * new caller must not assume it: every row this set is tested against came from
 * onboardActivateSql's own outer `WHERE ... AND ${prod}` on
 * onboarding.completed, so a dev-tainted id can never appear on the OUTER side
 * to begin with. Whether this inner set is also dev-filtered therefore cannot
 * change which outer ids match. Applying the full predicate would evaluate the
 * unbounded dev-exclusion a SECOND time inside one query, which is exactly the
 * doubled-subquery shape that timed out production PostHog in #1655 and #1716.
 *
 * This argument is local to this one call site. */
function activeUsersSubquery(win) {
  return `SELECT DISTINCT distinct_id FROM events
    WHERE event = 'dictation.completed' AND properties.result = 'success'
      AND ${MAC_PRODUCTION_CLAUSE} AND ${win}`;
}

/** The onboarding funnel's second and third steps: who finished setup this
 * week, and how many of those went on to dictate successfully.
 *
 * Founder's definition (2026-08-01): an install is someone who has begun
 * onboarding, finishing setup is its own step, and ONE successful dictation is
 * what counts as really using the app. Same three levels the daily report
 * already reports per day. */
export function onboardActivateSql(prod, win) {
  return `SELECT
      uniqExact(distinct_id) AS onboarded,
      uniqExactIf(distinct_id, distinct_id IN (${activeUsersSubquery(win)})) AS activated
    FROM events
    WHERE event = 'onboarding.completed' AND ${prod} AND ${win}`;
}

/** #4355 PR B: echo cleanup across the week's `meeting.ended` rows, one row per
 * meeting ATTEMPT (a Retry repeats its recording's figures), production
 * population only. `known` counts rows that carry the echo fields at all;
 * older versions and attempts recovered after a relaunch carry none, and their
 * durations are left out of both sums, never read as zero. A week with no known row
 * sums to NULL in HogQL (measured 2026-11-04, the first production smoke), so each
 * sum is coalesced to 0; `known` = 0 is what tells the reader nothing was measured. */
export function meetingEchoSql(prod, win) {
  const known = "properties.aec_eligible_ms IS NOT NULL";
  return `SELECT
      count() AS attempts,
      countIf(${known}) AS known,
      countIf(properties.aec_init_outcome = 'ok') AS init_ok,
      countIf(properties.aec_init_outcome = 'failed') AS init_failed,
      countIf(properties.aec_init_outcome = 'no_reference') AS init_no_reference,
      coalesce(sumIf(toFloat(properties.aec_eligible_ms), ${known}), 0) AS eligible_ms,
      coalesce(sumIf(toFloat(properties.aec_passthrough_ms), ${known}), 0) AS passthrough_ms,
      coalesce(sumIf(toFloat(properties.aec_reset_count), ${known}), 0) AS resets,
      countIf(${known} AND properties.aec_reset_reason != 'none') AS attempts_with_resets
    FROM events
    WHERE event = 'meeting.ended' AND ${prod} AND ${win}`;
}

/** #4355 PR B: the reset reasons of attempts that reset (`multiple` is its own
 * value: an attempt with several causes). A GROUP BY of its own, like the
 * download sources, so zero rows is a legitimate week with no resets. */
export function meetingEchoResetReasonsSql(prod, win) {
  return `SELECT properties.aec_reset_reason AS bucket, count() AS n
    FROM events
    WHERE event = 'meeting.ended' AND properties.aec_eligible_ms IS NOT NULL
      AND properties.aec_reset_reason != 'none' AND ${prod} AND ${win}
    GROUP BY bucket
    ORDER BY n DESC
    LIMIT 12`;
}

/** #4355 PR C: live speaker labels across the week's `meeting.ended` rows, one row per
 * meeting ATTEMPT (a Transcribe again repeats its recording's figures), production only.
 * `known` counts rows carrying `live_speaker_state`; older versions and recovered attempts
 * carry none and are left out of every sum, never read as zero. `with_remote_words` counts
 * rows whose share exists (an attempt with no live call words has no share). Sums coalesce
 * to 0 because HogQL sums no rows to NULL; `known` = 0 is what says nothing was measured. */
export function meetingLiveSpeakersSql(prod, win) {
  const known = "properties.live_speaker_state IS NOT NULL";
  return `SELECT
      count() AS attempts,
      countIf(${known}) AS known,
      countIf(properties.live_speaker_state = 'ready') AS ready,
      countIf(properties.live_speaker_state = 'absent') AS absent,
      countIf(properties.live_speaker_state = 'loading') AS loading,
      countIf(properties.live_speaker_state = 'failed') AS failed,
      countIf(properties.live_attributed_share IS NOT NULL) AS with_remote_words,
      countIf(${known} AND toFloat(properties.live_named_speaker_count) > 0) AS named,
      countIf(${known} AND toFloat(properties.live_backlog_skipped_ms) > 0) AS skipped_attempts,
      coalesce(sumIf(toFloat(properties.live_backlog_skipped_ms), ${known}), 0) AS skipped_ms,
      coalesce(sumIf(toFloat(properties.live_update_drops), ${known}), 0) AS update_drops,
      coalesce(sumIf(toFloat(properties.live_unpositioned_ms), ${known}), 0) AS unpositioned_ms,
      coalesce(sumIf(toFloat(properties.live_words_unpositioned_ms), ${known}), 0) AS live_words_unpositioned_ms
    FROM events
    WHERE event = 'meeting.ended' AND ${prod} AND ${win}`;
}

/** #4355 PR C: attempts by attribution bucket (share of live call words shown under a
 * numbered speaker). Buckets are labels, never averaged. Zero rows is a legitimate week. */
export function meetingLiveShareSql(prod, win) {
  return `SELECT properties.live_attributed_share AS bucket, count() AS n
    FROM events
    WHERE event = 'meeting.ended' AND properties.live_attributed_share IS NOT NULL
      AND ${prod} AND ${win}
    GROUP BY bucket
    ORDER BY n DESC
    LIMIT 8`;
}

/** #4355 PR C: Speaker labels load checks (one row per completed check; a stopped check
 * sends nothing). */
export function speakerLabelsLoadCheckSql(prod, win) {
  return `SELECT
      countIf(properties.outcome = 'loaded') AS loaded,
      countIf(properties.outcome = 'failed') AS failed,
      count(DISTINCT if(properties.outcome = 'failed', distinct_id, NULL)) AS failed_installs
    FROM events
    WHERE event = 'speaker_labels.load_check' AND ${prod} AND ${win}`;
}

/** #4355 PR C: failed load checks by the macOS version each check itself reported (the
 * version can change between launches, so it rides the check; older rows say unknown). */
export function speakerLabelsFailedOsSql(prod, win) {
  return `SELECT coalesce(properties.os_version, 'unknown') AS bucket, count() AS n
    FROM events
    WHERE event = 'speaker_labels.load_check' AND properties.outcome = 'failed'
      AND ${prod} AND ${win}
    GROUP BY bucket
    ORDER BY n DESC
    LIMIT 8`;
}

/** #4355 PR C: installs with a failed load check this window, by the Mac model their
 * \`app.launched\` rows reported (fixed for an install; an install with no launch row in the
 * window is not listed). Counts installs, not checks. */
export function speakerLabelsFailedMachinesSql(prod, win) {
  return `SELECT coalesce(properties.device_model, 'unknown') AS bucket, count(DISTINCT distinct_id) AS n
    FROM events
    WHERE event = 'app.launched' AND ${prod} AND ${win}
      AND distinct_id IN (
        SELECT distinct_id FROM events
        WHERE event = 'speaker_labels.load_check' AND properties.outcome = 'failed'
          AND ${prod} AND ${win}
      )
    GROUP BY bucket
    ORDER BY n DESC
    LIMIT 8`;
}

/** Website traffic. NO production predicate, deliberately.
 *
 * `productionClauseFor` always begins `properties.environment = 'production'`,
 * and website events carry no environment property at all - the site's PostHog
 * init sets none. Applying it here returns ZERO, not "the same rows more
 * slowly". The host filter is what scopes this population, and it is what stops
 * EnviousStaging and localhost being counted as EnviousWispr visitors.
 *
 * This argument is LOCAL to the three website queries and must be re-derived by
 * anyone adding a fourth. */
export function websiteSql(win) {
  return `SELECT count() AS views, uniqExact(distinct_id) AS visitors
    FROM events
    WHERE event = '$pageview' AND ${hostFilter} AND ${win}`;
}

/** Download intents and excluded bot hits in ONE query.
 *
 * Same table, same window, differing only by predicate, so two countIf columns
 * replace two round trips. `WHERE event IN (...)` keeps the merged query scoped
 * to the two relevant event types. Intent qualification follows the shared rule.
 *
 * NO host filter, on measured evidence: download_clicked appears only from
 * enviouswispr.com, and download_redirect carries no $host at all because the
 * doorway worker emits it server-side. A host filter here would silently drop
 * every off-site redirect. */
export function downloadsSql(win) {
  // The intent predicate is owned by workers/shared/download-intent.js (#2953):
  // one on-site click produces a client event AND an on-site redirect, and
  // only the shared rule knows to count that once.
  return `SELECT
      countIf(${DOWNLOAD_INTENT_SQL}) AS intents,
      countIf(event = 'download_redirect'
              AND coalesce(properties.excluded_reason, '') != '') AS bots_excluded
    FROM events
    WHERE event IN ('download_clicked', 'download_redirect') AND ${win}`;
}

/** Off-site download sources by canonical bucket. Stays separate from
 * downloadsSql: it is a GROUP BY producing rows, and folding it in would need a
 * UNION - and a UNION in a query that also interpolates a predicate is the
 * doubled-subquery shape behind #1655 and #1716. */
export function downloadSourcesSql(win) {
  return `SELECT properties.source_bucket AS bucket, count() AS n
    FROM events
    WHERE ${OFFSITE_REDIRECT_SQL} AND ${win}
    GROUP BY bucket
    ORDER BY n DESC
    LIMIT 8`;
}

// ----- Presentation ---------------------------------------------------------

const UNAVAILABLE = "temporarily unavailable";

const n = (value) => Number(value).toLocaleString();

// Canonical source_bucket -> human label. Unknown/null -> "Other".
export const SOURCE_LABELS = {
  github_readme: "GitHub README",
  github_release: "GitHub",
  blog: "Blog",
  directory_alternativeto: "AlternativeTo",
  directory_macupdate: "MacUpdate",
  directory_other: "Directory listing",
  linkedin: "LinkedIn",
  reddit: "Reddit",
  x: "X",
  youtube: "YouTube",
  medium: "Medium",
  facebook: "Facebook",
  hackernews: "Hacker News",
  producthunt: "Product Hunt",
  discord: "Discord",
  ai_assistant: "AI assistant",
  newsletter: "Newsletter",
  direct_or_dark: "Direct / untracked",
  unknown_referrer: "Unrecognized site",
};
export function sourceLabel(bucket) {
  return (bucket && SOURCE_LABELS[bucket]) || "Other";
}

/** Renders the source breakdown. `null` (unavailable) and `[]` (a genuine zero)
 * render differently, so a telemetry outage never masquerades as a true
 * zero-source week. This one field already got the distinction right before
 * #1589; the rest of the digest now follows it. */
export function formatSourceBreakdown(rows) {
  if (rows == null || !Array.isArray(rows)) return "Sources unavailable";
  if (rows.length === 0) return "No off-site downloads yet";
  return rows.map((r) => `${sourceLabel(r.bucket)}: ${n(r.n)}`).join("\n");
}

function formatDayRange(window) {
  const fmt = (iso) => {
    const [y, m, d] = iso.split("-").map(Number);
    return new Intl.DateTimeFormat("en-US", {
      timeZone: "UTC", month: "long", day: "numeric",
    }).format(new Date(Date.UTC(y, m - 1, d, 12)));
  };
  return `${fmt(window.startDay)} to ${fmt(window.lastDay)}`;
}

/** Every section formatter returns LINES whose FIRST line titles its embed, so
 * the payload assembler never authors a sentence of its own. */
export function formatCloudflare(cf) {
  if (!cf) return ["All website traffic", `Traffic figures were ${UNAVAILABLE} when this digest ran.`];
  const lines = [
    "All website traffic",
    `${n(cf.totalPageViews)} page views, from ${n(cf.summedDailyUniques)} daily visits added up.`,
    "Someone who visits on three days counts three times in that second number.",
    `${n(cf.totalRequests)} requests reached the site in total.`,
  ];
  if (cf.topCountries.length) {
    lines.push("", `Busiest places: ${cf.topCountries.map(([c, r]) => `${c} ${n(r)}`).join(", ")}.`);
  }
  return lines;
}

export function formatWebsite(site, intents) {
  const lines = ["Tracked visitor activity"];
  lines.push(site
    ? `${n(site.visitors)} people viewed ${n(site.views)} pages on enviouswispr.com.`
    : `Visitor figures were ${UNAVAILABLE} when this digest ran.`);
  // NOT "of them". `intents` counts download EVENTS - on-site clicks plus
  // off-site doorway redirects - so it is neither a headcount nor a subset of
  // the visitors above, and it can legitimately exceed them. Saying "of them"
  // claimed both, and a sentence that overstates what a number means is the
  // same defect class as a wrong number.
  lines.push(intents == null
    ? `Downloads started was ${UNAVAILABLE}.`
    : `${n(intents)} downloads were started, counting on-site clicks and off-site links together.`);
  lines.push("", "The visitor figures count only people whose browser runs our analytics, so they read lower than the traffic figures above.");
  return lines;
}

export function formatDownloads(gh, brew, sources, botsExcluded) {
  const lines = ["Downloads"];
  lines.push(gh
    ? `GitHub Releases all time (${gh.latestVersion} latest): ${n(gh.directDownloads)} direct installer downloads (includes website and README links), plus ${n(gh.versionedDownloads)} versioned downloads (mostly in-app auto-updates and Homebrew).`
    : `All-time GitHub download figures were ${UNAVAILABLE} when this digest ran.`);
  lines.push(brew
    ? `Homebrew (official cask, opt-in analytics): ${n(brew.install30d)} installs in the last 30 days, ${n(brew.install365d)} in the last 365 days.`
    : `Homebrew install figures were ${UNAVAILABLE} when this digest ran.`);
  lines.push("", "Where this week's off-site downloads came from:", "```", formatSourceBreakdown(sources), "```");
  lines.push(botsExcluded == null
    ? `Bot downloads excluded: ${UNAVAILABLE}.`
    : `Bot downloads excluded this week: ${n(botsExcluded)}.`);
  return lines;
}

/** KNOWN LIMIT in the second line, stated in the digest rather than hidden.
 *
 * `is_fresh_install` is not what its name suggests. The app derives it as
 * `settings.onboardingState != .completed` (AppLifecycleCoordinator.swift:221),
 * so it stays TRUE on every launch until setup is finished - someone who
 * installs and never completes onboarding is flagged again every week they open
 * the app. Measured 2026-08-01: 21 ids carried the flag on more than one day
 * over 30 days, and this window reported 46 where 43 ids were genuinely
 * launching for the first time.
 *
 * The wording therefore describes the population the number ACTUALLY has rather
 * than claiming first-time installs. Changing WHICH metric is reported is a
 * product decision, raised with the founder separately; the daily report counts
 * the same property the same way (adoption.js:109) and carries the same
 * overstatement, so this is not a weekly-digest defect to fix in isolation. */
export function formatAppUsage(usage, funnel, windows = { installs: 0 }) {
  // `windows` null means its figure could not be read; a zero prints no line.
  if (!usage && !funnel && !(windows?.installs > 0)) {
    return ["App usage", `App usage figures were ${UNAVAILABLE} when this digest ran.`];
  }
  const lines = ["App usage"];
  lines.push(usage
    ? `${n(usage.active)} people used EnviousWispr this week.`
    : `The number of people who used the app was ${UNAVAILABLE}.`);
  lines.push(usage
    ? `${n(usage.fresh)} people began setting up.`
    : `The number of people who began setting up was ${UNAVAILABLE}.`);
  // The two steps after install, on the founder's definition (2026-08-01): an
  // install is someone who has begun onboarding, finishing setup is its own
  // step, and ONE successful dictation is what counts as really using it. Same
  // three levels the daily report gives per day.
  lines.push(funnel
    ? `${n(funnel.onboarded)} people finished setting up. Of those, ${n(funnel.activated)} also dictated.`
    : `Setup and first-dictation figures were ${UNAVAILABLE}.`);
  lines.push("", "Dev machines are excluded from every number above.");
  // Last, so no Mac-only figure can be read as including Windows.
  if (!windows) {
    lines.push(`The number of Windows direct installs that dictated was ${UNAVAILABLE}.`);
  } else if (windows.installs > 0) {
    lines.push(`${n(windows.installs)} Windows direct ${windows.installs === 1 ? "install" : "installs"} dictated this week, our own test PCs included.`);
  }
  return lines;
}

const MEETING_ECHO_TITLE = "Meeting echo cleanup";

const hoursOf = (ms) => (ms / 3_600_000).toFixed(1);

/** #4355 PR B. `echo` null: the figures could not be read. `reasons` null: only
 * the reason breakdown could not be read. Zero attempts, zero known rows and
 * zero eligible audio each say so in words; none of them reads as cleaning
 * that worked. */
export function formatMeetingEcho(echo, reasons) {
  if (!echo) return [MEETING_ECHO_TITLE, `Echo cleanup figures were ${UNAVAILABLE} when this digest ran.`];
  const lines = [MEETING_ECHO_TITLE];
  if (echo.attempts === 0) {
    lines.push("No meetings ended this week.");
    return lines;
  }
  const older = echo.attempts - echo.known;
  if (echo.known === 0) {
    lines.push(`${n(echo.attempts)} meetings ended; none reported echo cleanup (older app versions or not known).`);
    return lines;
  }
  lines.push(`${n(echo.known)} of ${n(echo.attempts)} meetings reported echo cleanup${older > 0 ? `; ${n(older)} came from older versions or were not known` : ""}.`);
  lines.push(`Echo cleaner start: ${n(echo.init_ok)} started, ${n(echo.init_failed)} failed, ${n(echo.init_no_reference)} had no call sound.`);
  if (echo.eligible_ms <= 0) {
    lines.push("No microphone audio was eligible for cleaning.");
  } else {
    const share = Math.min(100, Math.max(0, (100 * echo.passthrough_ms) / echo.eligible_ms));
    lines.push(`${hoursOf(echo.eligible_ms)} hours of microphone audio were eligible; ${share.toFixed(1)}% of it passed through uncleaned.`);
  }
  lines.push(echo.resets > 0
    ? `${n(echo.resets)} cleaner restarts in ${n(echo.attempts_with_resets)} meetings.`
    : "The cleaner never had to restart.");
  if (echo.resets > 0) {
    lines.push(reasons == null
      ? `Restart reasons were ${UNAVAILABLE}.`
      : `Restart reasons (meetings): ${reasons.map((r) => `${r.bucket ?? "unknown"} ${n(r.n)}`).join(", ")}.`);
  }
  lines.push("", "Counted per meeting attempt, so a Transcribe again repeats its recording. Dev machines are excluded.");
  return lines;
}

const LIVE_SPEAKERS_TITLE = "Live speaker labels";
const SHARE_ORDER = ["0", "<5%", "5-25%", "25-50%", "50-75%", "75%+"];

/** #4355 PR C. Any input null means that query could not be read; the section says which
 * part is unavailable rather than inventing a zero. */
export function formatLiveSpeakers(live, shares, checks, failedMachines, failedOs) {
  const lines = [LIVE_SPEAKERS_TITLE];
  if (!live) {
    lines.push(`Live speaker figures were ${UNAVAILABLE} when this digest ran.`);
  } else if (live.attempts === 0) {
    lines.push("No meetings ended this week.");
  } else if (live.known === 0) {
    lines.push(`${n(live.attempts)} meetings ended; none reported live speaker labels (older app versions or not known).`);
  } else {
    const older = live.attempts - live.known;
    lines.push(`${n(live.known)} of ${n(live.attempts)} meetings reported live speaker labels${older > 0 ? `; ${n(older)} came from older versions or were not known` : ""}.`);
    lines.push(`Speaker model at stop: ${n(live.ready)} ready, ${n(live.absent)} not downloaded or no call sound, ${n(live.loading)} still loading, ${n(live.failed)} failed.`);
    if (live.with_remote_words === 0) {
      lines.push("No meeting had live call words to label.");
    } else if (shares == null) {
      lines.push(`Call words under a numbered speaker were ${UNAVAILABLE}.`);
    } else {
      const byBucket = new Map(shares.map((r) => [r.bucket ?? "unknown", r.n]));
      const parts = SHARE_ORDER.filter((b) => byBucket.has(b)).map((b) => `${b} ${n(byBucket.get(b))}`);
      for (const [b, count] of byBucket) if (!SHARE_ORDER.includes(b)) parts.push(`${b} ${n(count)}`);
      lines.push(`Call words under a numbered speaker (meetings per range): ${parts.join(", ")}.`);
    }
    lines.push(`${n(live.named)} meetings showed at least one call-app name.`);
    lines.push(live.skipped_attempts > 0
      ? `${n(live.skipped_attempts)} meetings skipped ${secondsOf(live.skipped_ms)} s of call audio to keep up; ${n(live.update_drops)} model updates were dropped.`
      : `No call audio was skipped to keep up; ${n(live.update_drops)} model updates were dropped.`);
    lines.push(`Audio with no known position: ${secondsOf(live.unpositioned_ms)} s of call audio for speaker labels, ${secondsOf(live.live_words_unpositioned_ms)} s for live words (microphone and call).`);
  }
  if (!checks) {
    lines.push(`Load checks were ${UNAVAILABLE}.`);
  } else if (checks.loaded + checks.failed === 0) {
    lines.push("No Speaker labels load checks ran this week.");
  } else {
    lines.push(`Load checks: ${n(checks.loaded)} loaded, ${n(checks.failed)} failed.`);
    if (checks.failed > 0) {
      lines.push(failedOs == null
        ? `Failed checks by macOS version were ${UNAVAILABLE}.`
        : `Failed checks by macOS version: ${failedOs.map((r) => `${r.bucket ?? "unknown"} ${n(r.n)}`).join(", ")}.`);
      if (failedMachines == null) {
        lines.push(`Installs with a failed check, by Mac, were ${UNAVAILABLE}.`);
      } else {
        // Installs the breakdown does not list (no launch row this week, or past its eight
        // groups) stay counted, under a neutral label.
        const parts = failedMachines.map((r) => `${r.bucket ?? "unknown"} ${n(r.n)}`);
        const placed = failedMachines.reduce((sum, r) => sum + r.n, 0);
        const unplaced = Math.max(0, (checks.failed_installs ?? 0) - placed);
        if (unplaced > 0) parts.push(`Mac model not shown ${n(unplaced)}`);
        lines.push(`Installs with a failed check (${n(checks.failed_installs ?? placed)}), by Mac: ${parts.join(", ")}.`);
      }
    }
  }
  lines.push("", "Counted per meeting attempt, so a Transcribe again repeats its recording. Dev machines are excluded.");
  return lines;
}

function secondsOf(ms) {
  return (ms / 1000).toFixed(ms >= 10_000 ? 0 : 1);
}

const OLLAMA_TITLE = "Ollama model list";

/** `status` null means the section could not be measured. "Disabled" is what
 * the Worker's configuration says, not a live read of the scheduler, and the
 * sentence says so. */
export function formatOllamaList(status) {
  if (!status) {
    return [OLLAMA_TITLE, `Ollama list figures were ${UNAVAILABLE} when this digest ran.`];
  }
  const lines = [OLLAMA_TITLE];
  const age = status.feedUpdatedInFuture
    ? "(dated in the future: check the file)"
    : `(${n(status.feedAgeDays)} days ago)`;
  lines.push(`${n(status.feedRows)} extra models in the published list; it last changed on ${status.feedUpdated} ${age}.`);
  if (!status.enabled) {
    lines.push("Monitoring is configured as disabled; this is not a live scheduler-state check.");
    return lines;
  }
  const run = status.lastRun;
  if (run && run.ageMs <= OLLAMA_RECEIPT_MAX_AGE_DAYS * DAY_MS) {
    if (run.outcome === "failure") {
      lines.push(`WARNING: the weekly routine failed on ${run.date}. Details: ${run.result}`);
    } else if (run.picked === 0) {
      lines.push(`The weekly routine completed on ${run.date} and found nothing new to add.`);
    } else {
      lines.push(`The weekly routine completed on ${run.date} and proposed ${run.picked} models: ${run.result}`);
    }
  } else {
    const newest = run ? `the newest is from ${run.date}` : `none in the last ${OLLAMA_RECEIPT_WINDOW_DAYS} days`;
    lines.push(
      `WARNING: no recent receipt from the weekly routine (${newest}). ` +
        "It may have stopped. Check claude.ai/code/routines."
    );
  }
  return lines;
}

const CLOUD_TITLE = "Cloud model list";

/** `status` null means the section could not be measured. Disabled is what
 * the Worker's configuration says, not a live read of the scheduler.
 *
 * Every bad state is printed on its own line, so a stale receipt never replaces
 * a known failed or partial outcome: a stale failure shows both warnings. The
 * only link is built from the validated repository and run ID; nothing from
 * the record block is printed. */
export function formatCloudModelList(status) {
  if (!status) {
    return [CLOUD_TITLE, `Cloud model list figures were ${UNAVAILABLE} when this digest ran.`];
  }
  if (!status.enabled) {
    return [
      CLOUD_TITLE,
      "The cloud model routine is configured as not activated, so its run log was not read. " +
        "This is not a live scheduler-state check.",
    ];
  }
  const run = status.lastRun;
  if (!run) {
    return [
      CLOUD_TITLE,
      "WARNING: the cloud model routine has posted no run receipt. It may have stopped or never started.",
    ];
  }

  const lines = [CLOUD_TITLE];
  const runLink = `https://github.com/${status.repo}/actions/runs/${run.run}`;
  lines.push(`Newest run: ${run.date}, receipt posted ${run.postedDay}. Run: ${runLink}`);
  if (run.ageMs > CLOUD_RECEIPT_MAX_AGE_DAYS * DAY_MS) {
    lines.push(
      `WARNING: no recent receipt from the cloud model routine (the newest is ` +
        `${n(Math.floor(run.ageMs / DAY_MS))} days old). It may have stopped.`
    );
  }

  if (run.outcome === "failure") {
    lines.push("WARNING: this run failed.");
  } else if (run.outcome === "partial") {
    lines.push(`WARNING: this run was partial. New models that failed testing: ${n(run.failed)} of ${n(run.candidates)}.`);
  } else if (run.outcome === "nochange") {
    lines.push("The run completed and found no new models to add.");
  } else {
    lines.push(`The run completed. New models tested: ${n(run.candidates)}.`);
  }

  // `added` is a recorded proposal count. Only `result=merged` confirms the
  // list changed. Nothing here claims the opposite: Stage 2 also records
  // `review-blocked` for a PR that merged but failed its byte check, and a run
  // with unreadable evidence records zero counts without proving no proposal.
  if (run.result === "merged") {
    lines.push(`New models confirmed added to the list: ${n(run.added)}.`);
  } else if (run.result === "review-blocked") {
    lines.push(`This run is blocked. Recorded proposed additions: ${n(run.added)}; merge is not confirmed.`);
  } else {
    lines.push(`Recorded proposed additions: ${n(run.added)}; merge is not confirmed.`);
  }
  return lines;
}

/** One embed per section, and a REFUSAL of any shape Discord would reject,
 * while that failure still belongs to one section rather than the payload. */
function toEmbed(lines) {
  if (!Array.isArray(lines) || lines.length < 2) {
    throw new TypeError("section formatter must return a title and body as string lines");
  }
  const checked = [];
  for (let i = 0; i < lines.length; i += 1) {
    // Indexed and read exactly ONCE: Array#every skips holes, and two reads of
    // the same index let an accessor answer one value to the check and another
    // to the consumer.
    if (!Object.hasOwn(lines, i)) {
      throw new TypeError("section formatter must return a title and body as string lines");
    }
    const line = lines[i];
    if (typeof line !== "string") {
      throw new TypeError("section formatter must return a title and body as string lines");
    }
    checked.push(line);
  }
  const [title, ...body] = checked;
  const description = body.join("\n");
  if (title.length === 0 || description.length === 0) {
    throw new TypeError("section formatter must return a non-empty title and description");
  }
  return {
    title,
    description,
    color: 0x7c3aed, // brand purple
    footer: { text: "EnviousWispr Weekly Digest" },
  };
}

// ----- Orchestration --------------------------------------------------------

/** Best-effort fixed notice for a run that produced no digest at all. Carries
 * no error text, status code or response body: it goes to a Discord channel,
 * and the exception surfaces through the trigger's non-2xx status. */
async function postFailureNotice(env, label, { fetchFn = fetch } = {}) {
  if (!env.DISCORD_WEBHOOK_URL) return;
  try {
    await deliverReport(env.DISCORD_WEBHOOK_URL, {
      content:
        `EnviousWispr Weekly Digest for ${label} could not be generated. ` +
        `Nothing was measured, so this is not a report of zero.`,
    }, { fetchFn });
  } catch (_) {
    // The caller's rethrow is what surfaces the failure. A failure notice that
    // itself fails must not replace the original error.
  }
}

/** This digest always reports the same complete week for every section, so the
 * title needs no date of its own; the range is on the message's content line. */
const SENTRY_TITLE = "Errors, last 7 days";

/** Sentry's window, derived from the ONE resolved week and nothing else.
 *
 * Sentry's `start`/`end` are naive ISO instants read as UTC, and this worker's
 * week is already UTC, so it converts with no second timezone calculation. The
 * KNOWN LIMIT this file already records applies unchanged: the daily report
 * measures EASTERN days, so a week of daily Sentry sections and one weekly
 * Sentry section cover windows offset by the Eastern UTC offset and will not
 * reconcile to the exact person.
 *
 * There is no first-seen lookback to supply: the badge window is derived from
 * the reported window itself, so neither caller can get it wrong. */
export function sentryWindowFor(window) {
  const naiveISO = (date) => date.toISOString().slice(0, 19);
  const priorStart = new Date(window.start.getTime() - REPORT_DAYS * 86400000);
  return {
    startISO: naiveISO(window.start),
    endISO: naiveISO(window.end),
    priorStartISO: naiveISO(priorStart),
  };
}

/** Unwraps a settled outcome, returning `null` where the section failed, so a
 * formatter renders "temporarily unavailable" instead of a fabricated number. */
function valueOrNull(outcome, failures, name) {
  if (outcome.status === "fulfilled") return outcome.value;
  failures.push(`${name}: ${outcome.reason?.message || "failed"}`);
  return null;
}

/**
 * `deps` is a test-only injection seam; production passes nothing.
 * `deps.hogqlOpts` drives retry paths without sitting through real backoff,
 * `deps.fetchFn` intercepts Cloudflare/GitHub/Discord, `deps.now` pins the
 * window.
 */
export async function runDigest(env, deps = {}) {
  const hogqlOpts = { ...(deps.hogqlOpts || {}), workerLabel: WORKER_LABEL };
  const fetchFn = deps.fetchFn || fetch;
  const now = deps.now || new Date();

  // ---- Window. The ONLY whole-run fatal dependency: without it no section has
  // a period to measure, so there is nothing honest to post.
  let window;
  try {
    window = resolveWeekWindow(now);
  } catch (err) {
    await postFailureNotice(env, "the requested week", { fetchFn });
    throw err;
  }
  const label = formatDayRange(window);

  // ---- Dev-ID resolution. Needed ONLY by app usage, so its failure costs that
  // one section and nothing else. Daily-report makes this fatal to its whole
  // run and is right to, because both of its sections are app events measured
  // over the production population. Here, three sections never touch the dev
  // list, and this is the single most timeout-prone query in the run - an
  // unbounded whole-history scan. Inheriting the fatal contract would discard
  // three working sections for an app-only dependency.
  let prod = null;
  const failures = [];
  try {
    prod = productionClauseFor(await resolveDevIds(env, hogqlOpts));
  } catch (err) {
    failures.push(`dev_ids: ${err.message}`);
    console.log(`weekly_digest dev_ids failed, app usage unavailable: ${err.message}`);
  }

  // ---- Fan-out. PostHog work goes through the ONE limiter; Cloudflare and
  // GitHub are different APIs with no shared ceiling and run alongside it.
  const posthogTasks = [
    () => querySection(env, websiteSql(window.win), "website", hogqlOpts),
    () => querySection(env, downloadsSql(window.win), "downloads", hogqlOpts),
    () => querySection(env, downloadSourcesSql(window.win), "download_sources", hogqlOpts),
  ];
  if (prod) {
    posthogTasks.push(() => querySection(env, appUsageSql(prod, window.win), "app_usage", hogqlOpts));
    posthogTasks.push(() => querySection(env, onboardActivateSql(prod, window.win), "onboard_activate", hogqlOpts));
    posthogTasks.push(() => querySection(env, meetingEchoSql(prod, window.win), "meeting_echo", hogqlOpts));
    posthogTasks.push(() => querySection(env, meetingEchoResetReasonsSql(prod, window.win), "meeting_echo_reasons", hogqlOpts));
    posthogTasks.push(() => querySection(env, meetingLiveSpeakersSql(prod, window.win), "meeting_live_speakers", hogqlOpts));
    posthogTasks.push(() => querySection(env, meetingLiveShareSql(prod, window.win), "meeting_live_share", hogqlOpts));
    posthogTasks.push(() => querySection(env, speakerLabelsLoadCheckSql(prod, window.win), "speaker_labels_load_check", hogqlOpts));
    posthogTasks.push(() => querySection(env, speakerLabelsFailedMachinesSql(prod, window.win), "speaker_labels_failed_machines", hogqlOpts));
    posthogTasks.push(() => querySection(env, speakerLabelsFailedOsSql(prod, window.win), "speaker_labels_failed_os", hogqlOpts));
  }
  // Outside the block: it needs no Mac dev-id list, so a failed lookup costs the Mac figures only.
  const windowsDirectIndex = posthogTasks.length;
  posthogTasks.push(() => querySection(env, windowsDirectSql(window.win), "windows_direct", hogqlOpts));

  const [posthogOutcome, cfOutcome, ghOutcome, brewOutcome, sentryOutcome, ollamaOutcome, cloudOutcome] = await Promise.allSettled([
    runLimited(posthogTasks.map((task) => async () => {
      try {
        return { status: "fulfilled", value: await task() };
      } catch (reason) {
        return { status: "rejected", reason };
      }
    }), CONCURRENCY_LIMIT),
    fetchCloudflareStats(env, window, { fetchFn }),
    fetchGitHubDownloads(env, { fetchFn }),
    fetchHomebrewDownloads(env, { fetchFn }),
    // Sentry is a fourth API with no shared ceiling, so it runs alongside the
    // limiter exactly as Cloudflare and GitHub do rather than queueing behind
    // PostHog's 3-query allowance for work that is not PostHog's.
    fetchSentrySection(env, sentryWindowFor(window), { fetchFn, workerLabel: WORKER_LABEL }),
    // Our own public list file and the routine's public run log (#3837): a
    // fifth source with no shared ceiling, alongside the others.
    fetchOllamaListStatus(env, now, { fetchFn }),
    // The cloud model routine's run log (#4353): a sixth source, alongside.
    fetchCloudModelListStatus(env, now, { fetchFn }),
  ]);

  // A rejection here is a programming error in the limiter itself, not a query
  // failure: every task above already converts its own rejection to a settled
  // record. Fatal, and deliberately not absorbed as four unavailable sections.
  if (posthogOutcome.status === "rejected") {
    await postFailureNotice(env, label, { fetchFn });
    throw posthogOutcome.reason;
  }
  const settled = posthogOutcome.value;

  // EVERY EXTERNAL FIELD THIS WORKER READS, enumerated so the malformed-200
  // class stops being found an instance at a time. Whole-diff review raised it
  // in five consecutive rounds.
  //
  // The first version of this list enumerated the values that reach a
  // FORMATTER, and review immediately found two more instances inside it. That
  // was the wrong axis: `gh.totalDownloads` is validated, but it is DERIVED
  // from `rel.assets` and `asset.name`, and a malformed one of those silently
  // skipped a real asset and undercounted the total that was then checked and
  // found perfectly numeric. So the list is now of INPUT FIELDS, not output
  // values - every field parsed out of an external response, whether or not it
  // is printed:
  //
  //   PostHog rows      site.views/.visitors, downloads.intents/.bots_excluded,
  //                     usage.active/.fresh          readAggregate, finite numbers
  //                     windowsDirect.installs       readAggregate, finite number
  //                     meetingEcho.* (9 columns)    readAggregate, finite numbers
  //                     meetingEchoReasons[].n/.bucket  readGrouped, as sources
  //                     liveSpeakers.* (12 columns), loadChecks.*  readAggregate, finite numbers
  //                     liveShares[], failedMachines[], failedOs[]  readGrouped, as sources
  //                     sources[].n                  readGrouped, finite number
  //                     sources[].bucket             readGrouped, present, string or null
  //                     devIds[]                     shared resolveDevIds, non-empty strings
  //   Cloudflare        zone.totals, zone.byDay      arrays
  //                     g.sum.requests/.pageViews,
  //                     g.uniq.uniques               num()
  //                     c.clientCountryName          non-empty string
  //                     c.requests                   num()
  //   Ollama list       feed.schema/.models/.updated  1, array, YYYY-MM-DD
//                     comments                     array, under one page
//                     comment.body/.created_at     strings, readable time
//                     comment.user.login           compared, never trusted to exist
  //   Cloud model list  comments (every page)        arrays, bounded page count
  //                     comment.body/.created_at     strings, readable time (shared reader)
  //                     comment.user.login           exact writer login
  //                     receipt line                 exact grammar, real date, safe run ID
  //                     record block                 JSON object, schema/repository/runID/runDate
//   GitHub            releases                     array
  //                     rel.assets                   array (missing != empty)
  //                     asset.name                   string
  //                     asset.download_count         finite number >= 0
  //                     releases[0].tag_name         string
  //   Homebrew          body.token                   exact configured token
  //                     body.analytics.install       plain object
  //                     install["30d"][token],
  //                     install["365d"][token]       non-negative integers
  //
  // Two rules, both learned the hard way. Check the SHAPE, never the magnitude:
  // a zero is data, a missing field is a broken contract, and every check above
  // has a two-way control in the tests proving a genuine zero still reports
  // zero. And when adding a metric, add every field it READS, not just the
  // number it prints.
  const read = (index, name) => {
    if (index >= settled.length) return null;
    const outcome = settled[index];
    if (outcome.status === "rejected") {
      // querySection already absorbed every EXPECTED transient failure into a
      // degraded flag, so a rejection here is a contract failure: auth, bad
      // SQL, a malformed response shape, or a programming error. Those stay
      // loud rather than becoming a quietly missing section.
      throw outcome.reason;
    }
    if (outcome.value.degraded) {
      failures.push(`${name}: degraded after retries`);
      return null;
    }
    // Rows AND columns. A per-row shape check cannot fire on zero rows, so any
    // query where empty is legitimate must be checked on its column set - the
    // one part of the response that is present regardless of row count.
    const response = outcome.value.response;
    return { rows: rowsToObjects(response), columns: response.columns || [] };
  };

  /** An AGGREGATE query returns EXACTLY ONE row whose named columns are finite
   * numbers. `uniqExact` and `countIf` over an empty window still produce a row
   * of zeros, so anything else from a 200 is a malformed response, not a quiet
   * week.
   *
   * Checking the row COUNT alone is not enough, and this is the third review
   * round on one class - a 200 whose body is the wrong SHAPE. A response with
   * `columns: ["views"]` yields `{views: 226}`, `visitors` is `undefined`, and
   * the digest publishes "NaN people viewed 226 pages" while the run reports
   * SUCCESS. So the field names and their numeric-ness are checked here, at the
   * one place every aggregate passes through, rather than at each call site
   * where the next query would forget. */
  const readAggregate = (index, name, fields) => {
    const result = read(index, name);
    if (result === null) return null; // already degraded and recorded
    const { rows } = result;
    if (rows.length !== 1) {
      failures.push(`${name}: expected exactly 1 aggregate row, got ${rows.length}`);
      return null;
    }
    const row = rows[0];
    const bad = fields.filter((f) => typeof row[f] !== "number" || !Number.isFinite(row[f]));
    if (bad.length) {
      failures.push(`${name}: missing or non-numeric ${bad.join(", ")}`);
      return null;
    }
    return row;
  };

  /** The GROUP BY counterpart. Zero rows is a LEGITIMATE empty week here, which
   * is why it does not go through readAggregate - but each row still has to be
   * the exact shape the formatter will read.
   *
   * BOTH columns are checked, and the bucket check is the subtle one. `bucket`
   * may legitimately be NULL - PostHog returns null for an absent property, and
   * sourceLabel deliberately renders that as "Other". An OMITTED or RENAMED
   * column also arrives as undefined and would take the same "Other" branch,
   * publishing a confident attribution for a query whose shape had changed. So
   * the check is on PRESENCE plus type, never on truthiness, which cannot tell
   * "no source recorded" from "the column is gone". */
  const readGrouped = (index, name, columns) => {
    const result = read(index, name);
    if (result === null) return null;
    const { rows } = result;
    // Columns first: zero rows is a legitimate empty week here, so the row
    // check below is skipped exactly when a malformed empty response arrives.
    // Without this, a 200 with no rows and renamed columns reads as a confident
    // "No off-site downloads yet".
    if (!columns.every((c) => result.columns.includes(c))) {
      failures.push(`${name}: malformed column set`);
      return null;
    }
    const bad = rows.find(
      (r) =>
        typeof r.n !== "number" ||
        !Number.isFinite(r.n) ||
        !Object.hasOwn(r, "bucket") ||
        !(typeof r.bucket === "string" || r.bucket === null)
    );
    if (bad) {
      failures.push(`${name}: malformed row shape`);
      return null;
    }
    return rows;
  };

  let site, downloads, sources, usage, funnel, meetingEcho, meetingEchoReasons;
  let liveSpeakers, liveShares, loadChecks, failedMachines, failedOs, windowsDirect;
  try {
    site = readAggregate(0, "website", ["views", "visitors"]);
    downloads = readAggregate(1, "downloads", ["intents", "bots_excluded"]);
    sources = readGrouped(2, "download_sources", ["bucket", "n"]);
    usage = prod ? readAggregate(3, "app_usage", ["active", "fresh"]) : null;
    funnel = prod ? readAggregate(4, "onboard_activate", ["onboarded", "activated"]) : null;
    meetingEcho = prod
      ? readAggregate(5, "meeting_echo", [
          "attempts", "known", "init_ok", "init_failed", "init_no_reference",
          "eligible_ms", "passthrough_ms", "resets", "attempts_with_resets",
        ])
      : null;
    meetingEchoReasons = prod ? readGrouped(6, "meeting_echo_reasons", ["bucket", "n"]) : null;
    liveSpeakers = prod
      ? readAggregate(7, "meeting_live_speakers", [
          "attempts", "known", "ready", "absent", "loading", "failed", "with_remote_words",
          "named", "skipped_attempts", "skipped_ms", "update_drops", "unpositioned_ms",
          "live_words_unpositioned_ms",
        ])
      : null;
    liveShares = prod ? readGrouped(8, "meeting_live_share", ["bucket", "n"]) : null;
    loadChecks = prod
      ? readAggregate(9, "speaker_labels_load_check", ["loaded", "failed", "failed_installs"])
      : null;
    failedMachines = prod ? readGrouped(10, "speaker_labels_failed_machines", ["bucket", "n"]) : null;
    failedOs = prod ? readGrouped(11, "speaker_labels_failed_os", ["bucket", "n"]) : null;
    windowsDirect = readAggregate(windowsDirectIndex, "windows_direct", ["installs"]);
  } catch (err) {
    await postFailureNotice(env, label, { fetchFn });
    throw err;
  }

  const cf = valueOrNull(cfOutcome, failures, "cloudflare");
  const gh = valueOrNull(ghOutcome, failures, "github");
  const brew = valueOrNull(brewOutcome, failures, "homebrew");
  const sentry = valueOrNull(sentryOutcome, failures, "sentry");
  const ollama = valueOrNull(ollamaOutcome, failures, "ollama_list");
  const cloud = valueOrNull(cloudOutcome, failures, "cloud_model_list");

  // Rendered inside its own try, so a section that computes cleanly and formats
  // badly costs only itself. Validated at delivery it would fail the whole
  // payload and take the other seven sections down with it.
  let sentryLines;
  try {
    sentryLines = sentry === null
      ? formatSentryUnavailable(SENTRY_TITLE)
      : formatSentrySection(sentry, { title: SENTRY_TITLE });
  } catch (err) {
    failures.push(`sentry_format: ${err.message}`);
    sentryLines = formatSentryUnavailable(SENTRY_TITLE);
  }

  const payload = {
    content: `EnviousWispr Weekly Digest, ${label}`,
    embeds: [
      toEmbed(formatCloudflare(cf)),
      toEmbed(formatWebsite(site, downloads ? downloads.intents : null)),
      toEmbed(formatDownloads(gh, brew, sources, downloads ? downloads.bots_excluded : null)),
      toEmbed(formatAppUsage(usage, funnel, windowsDirect)),
      toEmbed(formatMeetingEcho(meetingEcho, meetingEchoReasons)),
      toEmbed(formatLiveSpeakers(liveSpeakers, liveShares, loadChecks, failedMachines, failedOs)),
      toEmbed(formatOllamaList(ollama)),
      toEmbed(formatCloudModelList(cloud)),
      toEmbed(sentryLines),
    ],
  };

  // Validated and sent as ONE object. An over-budget payload throws here with
  // zero requests made: the digest is sent whole or not at all.
  await deliverReport(env.DISCORD_WEBHOOK_URL, payload, { fetchFn });

  // The founder has the digest; the trigger still has to fail, or a section
  // that silently stopped working would look like a healthy run forever.
  if (failures.length) {
    throw new Error(`weekly digest delivered with unavailable sections - ${failures.join("; ")}`);
  }
  return payload.content;
}
