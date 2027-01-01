/**
 * Weekly digest tests (#1243, #1589).
 *
 * The #1589 suites drive the REAL `runDigest` with fetch intercepted, rather
 * than re-assembling the digest from its parts. A harness that re-implements
 * the orchestration is a second authority: it passes happily while production
 * takes another path.
 */

import { test } from "node:test";
import assert from "node:assert/strict";

import worker, {
  isAuthorizedTrigger,
  runDigest,
  resolveWeekWindow,
  fetchCloudflareStats,
  fetchGitHubDownloads,
  fetchHomebrewDownloads,
  appUsageSql,
  onboardActivateSql,
  windowsDirectSql,
  websiteSql,
  downloadsSql,
  downloadSourcesSql,
  sourceLabel,
  formatSourceBreakdown,
  formatCloudflare,
  formatWebsite,
  formatDownloads,
  formatAppUsage,
  formatMeetingEcho,
  formatLiveSpeakers,
  fetchOllamaListStatus,
  formatOllamaList,
  fetchCloudModelListStatus,
  formatCloudModelList,
  parseCloudReceipt,
  SOURCE_LABELS,
} from "../src/index.js";
import { SENTRY_CALLS_PER_DIGEST } from "../../reporting/sentry-section.js";
import { productionClauseFor } from "../../shared/posthog.js";

// Every event-property reference must be qualified as properties.<name>: a bare
// name does not resolve in PostHog HogQL. This regex catches the regression
// Codex flagged twice on the pre-#1589 builders.
const BARE_PROP = /(?<!properties\.)\b(excluded_reason|source_bucket|app_version)\b/;

const ENV = {
  POSTHOG_PROJECT_ID: "354235",
  POSTHOG_PERSONAL_API_KEY: "k",
  CF_ZONE_ID: "zone",
  CF_ANALYTICS_TOKEN: "cft",
  GITHUB_REPO: "saurabhav88/EnviousWispr",
  DISCORD_WEBHOOK_URL: "https://discord.test/hook",
  TRIGGER_SECRET: "s3cret",
  // #1965. A deployment without these is a legitimate state (the secret has not
  // been installed on this Worker yet) and has its own test below.
  SENTRY_ORG: "envious-labs-llc",
  SENTRY_PROJECT_ID: "4511097112428544",
  SENTRY_PROJECT_SLUG: "enviouswispr",
  SENTRY_AUTH_TOKEN: "sentry-test-token",
  // #3837.
  OLLAMA_ROUTINE_LOG_ISSUE: "4215",
  OLLAMA_ROUTINE_ENABLED: "true",
  OLLAMA_LIBRARY_FEED_URL: "https://enviouswispr.com/ollama-library.json",
  // #4353 PR 5: the committed, not-activated state. Cloud tests opt in below.
  CLOUD_MODEL_ROUTINE_ENABLED: "false",
  CLOUD_MODEL_ROUTINE_LOG_ISSUE: "",
  CLOUD_MODEL_ROUTINE_WRITER_LOGIN: "",
  HOMEBREW_CASK_API_URL: "https://formulae.brew.sh/api/cask/enviouswispr.json",
  HOMEBREW_CASK_TOKEN: "enviouswispr",
};

// The real 2026-08-05 production release split, so the release line these tests
// resolve is the one the rule actually produces rather than a shape invented to
// match it. 2.4.3 has the most people, so the line is 2.4.0 and 2.3.1 is tail.
const SENTRY_RELEASE_ROWS = [
  { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 8, "count()": 19 },
  { release: "com.enviouswispr.app@2.4.1", "count_unique(user)": 3, "count()": 12 },
  { release: "com.enviouswispr.app@2.3.1", "count_unique(user)": 2, "count()": 5 },
];
// `error.type`, not `title`: #2023 changed what the section requests, and a
// double still carrying the old field would describe a response the live
// endpoint no longer returns. Empty on handled errors, which both of these are.
const SENTRY_PROBLEM_ROWS = [
  {
    issue: "ENVIOUSWISPR-2C", "issue.id": 1, "error.type": [],
    "error.category": "audio_capture_stalled", level: "error",
    "count_unique(user)": 25, "count()": 103,
  },
  {
    issue: "ENVIOUSWISPR-24", "issue.id": 2, "error.type": [],
    "error.category": "paste_failed", level: "error",
    "count_unique(user)": 13, "count()": 18,
  },
];

/** Carries `meta.fields`, which the LIVE endpoint returns even for an empty
 * result (measured 2026-08-06). A double that omitted it would hide the very
 * defect the shape check exists to catch. */
function sentryBody(rows, names) {
  return { data: rows, meta: { fields: Object.fromEntries(names.map((n) => [n, "integer"])) } };
}

function sentryAnswer(url, overrides) {
  if (overrides.sentry) {
    const custom = overrides.sentry(url);
    if (custom !== undefined) return custom;
  }
  if (url.includes("/issues/")) return ok([{ shortId: "ENVIOUSWISPR-4P", firstSeen: "2026-08-01T12:00:00Z" }]);
  if (url.includes("field=release")) {
    return ok(sentryBody(SENTRY_RELEASE_ROWS, ["release", "count_unique(user)", "count()"]));
  }
  if (url.includes("field=issue")) {
    return ok(sentryBody(SENTRY_PROBLEM_ROWS,
      ["error.type", "issue.id", "error.category", "level", "count_unique(user)", "count()"]));
  }
  // The prior window starts seven days before the reported one.
  const isPrior = url.includes(encodeURIComponent("2026-07-20T00:00:00"));
  return ok(sentryBody([{ "count_unique(user)": isPrior ? 30 : 38, "count()": 121 }],
    ["count_unique(user)", "count()"]));
}

// Pinned so the window is deterministic: Monday 2026-08-03 13:00 UTC ->
// window 2026-07-27 .. 2026-08-03 exclusive, last included day 2026-08-02.
const NOW = new Date("2026-08-03T13:00:00Z");

const ok = (body) => ({ ok: true, status: 200, json: async () => body });
const fail = (status) => ({ ok: false, status, json: async () => ({}), body: { cancel: async () => {} } });

const POSTHOG_ROWS = {
  dev_ids: { results: [["dev-a"], ["dev-b"]], columns: ["distinct_id"] },
  website: { results: [[226, 119]], columns: ["views", "visitors"] },
  downloads: { results: [[36, 11]], columns: ["intents", "bots_excluded"] },
  download_sources: { results: [["github_readme", 20], ["reddit", 8]], columns: ["bucket", "n"] },
  app_usage: { results: [[189, 51]], columns: ["active", "fresh"] },
  onboard_activate: { results: [[31, 24]], columns: ["onboarded", "activated"] },
  meeting_echo: {
    results: [[12, 10, 8, 1, 1, 7_200_000, 360_000, 5, 3]],
    columns: ["attempts", "known", "init_ok", "init_failed", "init_no_reference",
      "eligible_ms", "passthrough_ms", "resets", "attempts_with_resets"],
  },
  meeting_echo_reasons: { results: [["call_rebuild", 2], ["multiple", 1]], columns: ["bucket", "n"] },
  meeting_live_speakers: {
    results: [[12, 9, 6, 2, 0, 1, 6, 3, 1, 4_000, 2, 1_500, 6_000]],
    columns: ["attempts", "known", "ready", "absent", "loading", "failed", "with_remote_words",
      "named", "skipped_attempts", "skipped_ms", "update_drops", "unpositioned_ms",
      "live_words_unpositioned_ms"],
  },
  meeting_live_share: { results: [["75%+", 4], ["25-50%", 2]], columns: ["bucket", "n"] },
  speaker_labels_load_check: { results: [[7, 1, 1]], columns: ["loaded", "failed", "failed_installs"] },
  speaker_labels_failed_machines: { results: [["MacBookAir10,1", 1]], columns: ["bucket", "n"] },
  speaker_labels_failed_os: { results: [["14.6.1", 1]], columns: ["bucket", "n"] },
  windows_direct: { results: [[0]], columns: ["installs"] },
};

const CF_BODY = {
  data: { viewer: { zones: [{
    totals: [{ sum: { requests: 5000, pageViews: 900 }, uniq: { uniques: 300 } }],
    byDay: [{ dimensions: { date: "2026-07-27" }, sum: { pageViews: 100, countryMap: [
      { clientCountryName: "United States", requests: 3000 },
      { clientCountryName: "India", requests: 900 },
    ] } }],
  }] } },
};

// #3837. The routine's GitHub tool appends this footer to every comment it
// writes (measured on #4215, 2026-10-29), so the doubles carry it too.
const FOOTER = "\n\n---\n_Generated by [Claude Code](https://claude.ai/code)_";
const FEED_BODY = { schema: 1, updated: "2026-07-27", models: [{ name: "a" }, { name: "b" }, { name: "c" }] };
const receipt = (createdAt, fields = {}, { login = "saurabhav88", footer = FOOTER } = {}) => {
  const f = { date: createdAt.slice(0, 10), scanned: 146, picked: 0, mode: "pr", outcome: "success", result: "none", ...fields };
  return {
    user: { login },
    created_at: createdAt,
    body: `routine-run date=${f.date} scanned=${f.scanned} picked=${f.picked} mode=${f.mode} outcome=${f.outcome} result=${f.result}` + footer,
  };
};
// #4353 PR 5. Test-only values: the real issue and writer are activation values.
const CLOUD_ISSUE = "9001";
const CLOUD_WRITER = "cloud-routine-writer[bot]";
const CLOUD_LOG_PATH = `/repos/saurabhav88/EnviousWispr/issues/${CLOUD_ISSUE}/comments`;
// NOW is Monday 2026-08-03 13:00 UTC; last Monday's routine ran at 13:30 UTC.
const LAST_MONDAY = "2026-07-27T13:31:00Z";

const BREW_BODY = {
  token: "enviouswispr",
  analytics: {
    install: {
      "30d": { enviouswispr: 87 },
      "90d": { enviouswispr: 87 },
      "365d": { enviouswispr: 87 },
    },
  },
};

const RELEASES_PAGE = (count, startTag = 1) =>
  Array.from({ length: count }, (_, i) => ({
    tag_name: `v1.${startTag + i}.0`,
    assets: [
      { name: "EnviousWispr.dmg", download_count: 10 },
      { name: `EnviousWispr-1.${startTag + i}.0.dmg`, download_count: 25 },
    ],
  }));

/**
 * One harness driving the real runDigest. `overrides` replaces individual
 * PostHog query responses (keyed by the UNPREFIXED query name) or the
 * Cloudflare / GitHub / Homebrew behaviour.
 */
function harness(overrides = {}) {
  const state = { posts: [], queryNames: [], inFlight: 0, peakInFlight: 0, posthogCalls: 0, sentryCalls: 0, githubPages: [], homebrewCalls: 0, sql: [], cloudflareCalls: 0 };

  const fetchFn = async (url, init) => {
    if (String(url).includes("posthog.com")) {
      state.posthogCalls += 1;
      state.inFlight += 1;
      state.peakInFlight = Math.max(state.peakInFlight, state.inFlight);
      try {
        const body = JSON.parse(init.body);
        const name = body.name;
        state.queryNames.push(name);
        state.sql.push(body.query.query);
        assert.ok(name.startsWith("weekly_digest_"), `query name must carry the worker label, got ${name}`);
        const key = name.replace(/^weekly_digest_/, "");
        // Yield, so concurrent work actually overlaps and peakInFlight means
        // something rather than recording a sequence of instant resolutions.
        await new Promise((r) => setImmediate(r));
        const override = overrides.posthog?.[key];
        if (typeof override === "function") return override();
        return ok(POSTHOG_ROWS[key] ?? { results: [], columns: [] });
      } finally {
        state.inFlight -= 1;
      }
    }
    if (String(url).includes("api.cloudflare.com")) {
      state.cloudflareCalls += 1;
      return overrides.cloudflare ? overrides.cloudflare() : ok(CF_BODY);
    }
    if (String(url).startsWith("https://enviouswispr.com/ollama-library.json")) {
      state.feedCalls = (state.feedCalls || 0) + 1;
      return overrides.feed ? overrides.feed() : ok(FEED_BODY);
    }
    if (new URL(url).host === "api.github.com" && new URL(url).pathname === CLOUD_LOG_PATH) {
      state.cloudRequests = [...(state.cloudRequests || []), { url: String(url), headers: init?.headers || {} }];
      const page = Number(new URL(url).searchParams.get("page"));
      return overrides.cloud ? overrides.cloud(page) : ok([]);
    }
    if (new URL(url).host === "api.github.com" && new URL(url).pathname.includes("/issues/")) {
      state.commentUrls = [...(state.commentUrls || []), String(url)];
      return overrides.comments ? overrides.comments() : ok([receipt(LAST_MONDAY)]);
    }
    if (String(url).includes("api.github.com")) {
      const page = Number(new URL(url).searchParams.get("page"));
      state.githubPages.push(page);
      if (overrides.github) return overrides.github(page);
      return ok(page === 1 ? RELEASES_PAGE(100) : RELEASES_PAGE(45, 101));
    }
    if (String(url).startsWith("https://formulae.brew.sh/")) {
      state.homebrewCalls += 1;
      return overrides.homebrew ? overrides.homebrew() : ok(BREW_BODY);
    }
    if (String(url).includes("us.sentry.io")) {
      state.sentryCalls += 1;
      return sentryAnswer(String(url), overrides);
    }
    if (String(url).includes("discord.test")) {
      state.posts.push(JSON.parse(init.body));
      return { status: 204 };
    }
    throw new Error(`unexpected fetch to ${url}`);
  };

  const run = (env = ENV) =>
    runDigest(env, { fetchFn, now: NOW, hogqlOpts: { fetchFn, sleepFn: async () => {}, randomFn: () => 0 } });

  return { state, fetchFn, run };
}

// ---- Window ------------------------------------------------------------------

test("the window is seven whole UTC days, half-open, with no shared day", () => {
  const w = resolveWeekWindow(NOW);
  assert.equal(w.startDay, "2026-07-27");
  assert.equal(w.lastDay, "2026-08-02");
  assert.equal(w.end.toISOString(), "2026-08-03T00:00:00.000Z");
  // Seven days, not the eight the shipped worker measured.
  assert.equal((w.end - w.start) / 86400000, 7);
  // Exclusive end: consecutive weeks must not share a day.
  const next = resolveWeekWindow(new Date("2026-08-10T13:00:00Z"));
  assert.equal(next.startDay, "2026-08-03");
  assert.equal(w.lastDay < next.startDay, true);
});

test("the SQL window clause is half-open, never an inclusive toDate range", () => {
  const w = resolveWeekWindow(NOW);
  assert.match(w.win, /timestamp >= '2026-07-27 00:00:00' AND timestamp < '2026-08-03 00:00:00'/);
  // An inclusive `<=` is what reintroduces the eighth day and the double count.
  assert.doesNotMatch(w.win, /<=/);
});

// ---- Query shape -------------------------------------------------------------

test("every event property is qualified as properties.<name>", () => {
  const win = "timestamp >= 'x' AND timestamp < 'y'";
  for (const sql of [appUsageSql("P", win), websiteSql(win), downloadsSql(win), downloadSourcesSql(win)]) {
    assert.doesNotMatch(sql, BARE_PROP);
  }
});

test("app usage carries the production predicate; website and downloads do NOT", () => {
  const prod = "properties.environment = 'production'\n    AND distinct_id NOT IN ('dev-a')";
  const win = "timestamp >= 'x' AND timestamp < 'y'";
  assert.match(appUsageSql(prod, win), /environment = 'production'/);
  assert.match(appUsageSql(prod, win), /distinct_id NOT IN/);
  // Website events carry no environment property at all, so the production
  // predicate would return ZERO rather than the same rows more slowly.
  for (const sql of [websiteSql(win), downloadsSql(win), downloadSourcesSql(win)]) {
    assert.doesNotMatch(sql, /environment = 'production'/);
    assert.doesNotMatch(sql, /distinct_id NOT IN/);
  }
});

test("only the pageview query is host-scoped; download queries must NOT be", () => {
  const win = "timestamp >= 'x' AND timestamp < 'y'";
  assert.match(websiteSql(win), /properties\.\$host IN \('enviouswispr\.com', 'www\.enviouswispr\.com'\)/);
  // download_redirect is emitted server-side with no $host, so a host filter
  // here would silently drop every off-site redirect.
  // #2953: one on-site click produces a client event AND an on-site redirect.
  // Both download queries must count through the shared rule that excludes
  // the on-site redirect, null-safely, so pre-#2953 rows still count.
  assert.equal(
    downloadsSql(win).includes("countIf((event = 'download_clicked' OR (event = 'download_redirect' AND coalesce(properties.excluded_reason, '') = '' AND coalesce(properties.source_bucket, '') != 'onsite' AND NOT ((coalesce(properties.$raw_user_agent, '') != '' AND NOT startsWith(coalesce(properties.$raw_user_agent, ''), 'Mozilla/')) OR coalesce(properties.$raw_user_agent, '') = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/70.0.3538.67 Safari/537.36')))) AS intents"),
    true,
  );
  assert.match(downloadSourcesSql(win), /coalesce\(properties\.source_bucket, ''\) != 'onsite'/);
  assert.doesNotMatch(downloadsSql(win), /\$host/);
  assert.doesNotMatch(downloadSourcesSql(win), /\$host/);
});

test("no query interpolates the production predicate more than once", () => {
  const prod = "properties.environment = 'production'";
  const win = "timestamp >= 'x' AND timestamp < 'y'";
  // Repeating an unbounded dev-exclusion predicate inside one query is the
  // shape that timed out production PostHog in #1655 and #1716.
  assert.equal(appUsageSql(prod, win).split(prod).length - 1, 1);
});

test("the merged downloads query preserves both original predicates", () => {
  const sql = downloadsSql("W");
  assert.match(sql, /event = 'download_clicked'/);
  assert.match(sql, /event = 'download_redirect' AND coalesce\(properties\.excluded_reason, ''\) = ''/);
  assert.match(sql, /coalesce\(properties\.excluded_reason, ''\) != ''/);
  // Scoped to the two relevant event types, or the merge scans everything.
  assert.match(sql, /WHERE event IN \('download_clicked', 'download_redirect'\)/);
});

test("app usage counts fresh installs by the app's own flag, not PostHog first-seen", () => {
  const sql = appUsageSql("P", "W");
  assert.match(sql, /uniqExactIf\(distinct_id, event = 'onboarding\.started'\) AS fresh/);
  // The STATE flag re-counted anyone who never finished setup, every window.
  assert.doesNotMatch(sql, /is_fresh_install/);
  // Single whole-window uniqExactIf counts, never per-bucket counts a caller
  // could sum into a double count.
  assert.doesNotMatch(sql, /interval/i);
});

// ---- Concurrency, retry, request count ---------------------------------------

test("never more than 2 PostHog requests in flight, and the cap is actually reached", async () => {
  const h = harness();
  await h.run();
  assert.equal(h.state.peakInFlight, 2, "cap must be reached, not merely never exceeded");
});

test("a clean run makes exactly 14 PostHog requests: 1 preflight + 13 metrics", async () => {
  const h = harness();
  await h.run();
  // Equality, so both an added query and a silently dropped one fail.
  assert.equal(h.state.posthogCalls, 14);
  assert.equal(h.state.queryNames.filter((q) => q === "weekly_digest_dev_ids").length, 1);
});

test("every query name carries the weekly_digest label, never daily_report", async () => {
  const h = harness();
  await h.run();
  assert.deepEqual(h.state.queryNames.slice().sort(), [
    "weekly_digest_app_usage",
    "weekly_digest_dev_ids",
    "weekly_digest_download_sources",
    "weekly_digest_downloads",
    "weekly_digest_meeting_echo",
    "weekly_digest_meeting_echo_reasons",
    "weekly_digest_meeting_live_share",
    "weekly_digest_meeting_live_speakers",
    "weekly_digest_onboard_activate",
    "weekly_digest_speaker_labels_failed_machines",
    "weekly_digest_speaker_labels_failed_os",
    "weekly_digest_speaker_labels_load_check",
    "weekly_digest_website",
    "weekly_digest_windows_direct",
  ]);
});

test("a 504 that then succeeds still produces a complete digest", async () => {
  let attempts = 0;
  const h = harness({ posthog: { website: () => {
    attempts += 1;
    return attempts === 1 ? fail(504) : ok(POSTHOG_ROWS.website);
  } } });
  const content = await h.run();
  assert.match(content, /EnviousWispr Weekly Digest/);
  assert.equal(attempts, 2);
  assert.equal(h.state.posts.length, 1);
  assert.match(h.state.posts[0].embeds[1].description, /119 people viewed 226 pages/);
});

// ---- Degrade: no number may appear when its query failed ----------------------

test("an exhausted section degrades, the others keep real numbers, one digest posts", async () => {
  const h = harness({ posthog: { website: () => fail(503) } });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.equal(h.state.posts.length, 1, "exactly one digest, never a second notice");
  const [digest] = h.state.posts;
  const website = digest.embeds[1].description;
  assert.match(website, /temporarily unavailable/);
  // The degraded section must not fabricate a zero.
  assert.doesNotMatch(website, /\b0 people\b/);
  // Every other section still carries its real figures.
  assert.match(digest.embeds[3].description, /189 people used EnviousWispr/);
  assert.match(digest.embeds[0].description, /900 page views/);
});

test("a healthy run says 'temporarily unavailable' nowhere and prints no question marks", async () => {
  const h = harness();
  await h.run();
  const text = JSON.stringify(h.state.posts[0]);
  // Two-way control: without this, a degrade-everything bug passes every
  // failure test above.
  assert.doesNotMatch(text, /temporarily unavailable/);
  assert.doesNotMatch(text, /\?/);
});

// ---- dev_ids is an app-usage dependency, NOT a whole-run gate -----------------

test("dev_ids exhausted: app usage degrades, three sections still deliver", async () => {
  const h = harness({ posthog: { dev_ids: () => fail(503) } });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.equal(h.state.posts.length, 1);
  const [digest] = h.state.posts;
  assert.match(digest.embeds[3].description, /temporarily unavailable/);
  assert.match(digest.embeds[0].description, /900 page views/);
  assert.match(digest.embeds[1].description, /119 people viewed/);
  // No app_usage query may be attempted without a resolved exclusion list.
  assert.equal(h.state.queryNames.includes("weekly_digest_app_usage"), false);
  // A partial digest was delivered, so the whole-run notice must NOT appear.
  assert.equal(h.state.posts.filter((p) => /could not be generated/.test(p.content || "")).length, 0);
});

test("dev_ids overflowing the id ceiling degrades app usage, never truncates the list", async () => {
  const many = { results: Array.from({ length: 5001 }, (_, i) => [`dev-${i}`]), columns: ["distinct_id"] };
  const h = harness({ posthog: { dev_ids: () => ok(many) } });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.equal(h.state.posts.length, 1);
  assert.match(h.state.posts[0].embeds[3].description, /temporarily unavailable/);
  assert.equal(h.state.queryNames.includes("weekly_digest_app_usage"), false);
});

test("a dev_ids 401 costs app usage only; a METRIC 401 fails the whole run", async () => {
  const devAuth = harness({ posthog: { dev_ids: () => fail(401) } });
  await assert.rejects(() => devAuth.run(), /unavailable sections/);
  assert.equal(devAuth.state.posts.length, 1, "a partial digest still posts");
  assert.equal(devAuth.state.posts[0].embeds.length, 9);
  // Sentry is a different vendor entirely, so a PostHog credential failure must
  // not cost it. A section that failed because an unrelated API failed would be
  // a coupling this design does not have.
  assert.doesNotMatch(devAuth.state.posts[0].embeds[8].title, /unavailable/);

  const metricAuth = harness({ posthog: { website: () => fail(401) } });
  await assert.rejects(() => metricAuth.run(), /HTTP 401/);
  // Contract failure: notice, no digest.
  assert.equal(metricAuth.state.posts.length, 1);
  assert.match(metricAuth.state.posts[0].content, /could not be generated/);
  assert.equal(metricAuth.state.posts[0].embeds, undefined);
});

test("a malformed metric response posts the failure notice and no digest", async () => {
  const h = harness({ posthog: { downloads: () => ok({ columns: ["intents"] }) } });
  await assert.rejects(() => h.run(), /returned no results array/);
  assert.equal(h.state.posts.length, 1);
  assert.match(h.state.posts[0].content, /could not be generated/);
  assert.equal(h.state.posts[0].embeds, undefined);
});

test("zero dev ids is a legitimate state and must not produce NOT IN ()", async () => {
  const h = harness({ posthog: { dev_ids: () => ok({ results: [], columns: ["distinct_id"] }) } });
  await h.run();
  const appUsage = h.state.sql.find((q) => q.includes("AS fresh"));
  assert.match(appUsage, /environment = 'production'/);
  assert.doesNotMatch(appUsage, /NOT IN \(\)/);
});

test("resolved dev ids reach the app-usage query as a literal exclusion list", async () => {
  const h = harness();
  await h.run();
  const appUsage = h.state.sql.find((q) => q.includes("AS fresh"));
  assert.match(appUsage, /distinct_id NOT IN \('dev-a', 'dev-b'\)/);
});

// ---- Trigger gate ------------------------------------------------------------

test("an unauthenticated trigger returns 401 and posts nothing", async () => {
  const res = await worker.fetch(new Request("https://w.dev/"), ENV);
  assert.equal(res.status, 401);
});

test("a wrong token is refused", async () => {
  const res = await worker.fetch(new Request("https://w.dev/?token=nope"), ENV);
  assert.equal(res.status, 401);
});

test("the query-string form is refused even when the value is CORRECT", async () => {
  // Header only: a secret in a URL survives in browser and shell history,
  // proxies and request logs, and leaking it restores the unauthenticated
  // Discord-posting access this gate closes.
  const res = await worker.fetch(new Request("https://w.dev/?token=s3cret"), ENV);
  assert.equal(res.status, 401);
});

test("the gate opens for the correct header, and only for that", () => {
  // Asserted on the gate FUNCTION, not by driving the handler. An earlier
  // version of this test called worker.fetch and checked for a non-401: with no
  // fetch injected it ran the real runDigest against production PostHog,
  // Cloudflare and GitHub on every CI run, and it would have passed on a 500.
  // A test that reaches production to prove a local branch is two defects.
  const req = (headers) => new Request("https://w.dev/", { headers });
  assert.equal(isAuthorizedTrigger(req({ "x-trigger-secret": "s3cret" }), ENV), true);
  assert.equal(isAuthorizedTrigger(req({ "x-trigger-secret": "wrong" }), ENV), false);
  assert.equal(isAuthorizedTrigger(req({}), ENV), false);
  // Fails closed with no secret configured, even when one is supplied.
  const { TRIGGER_SECRET, ...noSecret } = ENV;
  assert.equal(isAuthorizedTrigger(req({ "x-trigger-secret": "s3cret" }), noSecret), false);
  // And the query-string form is not a credential here at all.
  assert.equal(
    isAuthorizedTrigger(new Request("https://w.dev/?token=s3cret"), ENV), false);
});

test("an unset TRIGGER_SECRET refuses everything, including a supplied token", async () => {
  const { TRIGGER_SECRET, ...noSecret } = ENV;
  for (const url of ["https://w.dev/", "https://w.dev/?token=s3cret", "https://w.dev/?token="]) {
    const res = await worker.fetch(new Request(url), noSecret);
    assert.equal(res.status, 401, `${url} must fail closed`);
  }
  const withHeader = await worker.fetch(
    new Request("https://w.dev/", { headers: { "x-trigger-secret": "s3cret" } }), noSecret);
  assert.equal(withHeader.status, 401, "an unset secret must refuse the header form too");
});

test("a wrong header-form trigger secret is refused too", async () => {
  const res = await worker.fetch(
    new Request("https://w.dev/", { headers: { "x-trigger-secret": "wrong" } }),
    ENV
  );
  assert.equal(res.status, 401);
});

// ---- Cloudflare and GitHub ---------------------------------------------------

test("a Cloudflare failure degrades its section and never renders a zero", async () => {
  for (const bad of [
    () => fail(500),
    () => ok({ errors: [{ message: "boom" }] }),
    () => ok({ data: { viewer: { zones: [] } } }),
  ]) {
    const h = harness({ cloudflare: bad });
    await assert.rejects(() => h.run(), /unavailable sections/);
    const traffic = h.state.posts[0].embeds[0].description;
    assert.match(traffic, /temporarily unavailable/);
    // The shipped worker reported a confident 0 for each of these three.
    assert.doesNotMatch(traffic, /\b0 page views\b/);
  }
});

test("a genuine zero-traffic week still renders 0, not 'unavailable'", async () => {
  const empty = { data: { viewer: { zones: [{ totals: [], byDay: [] }] } } };
  const h = harness({ cloudflare: () => ok(empty) });
  await h.run();
  const traffic = h.state.posts[0].embeds[0].description;
  assert.match(traffic, /0 page views/);
  assert.doesNotMatch(traffic, /temporarily unavailable/);
});

test("fetchCloudflareStats sends trimmed Bearer auth and never legacy global-key headers", async () => {
  let seenHeaders = null;
  const w = resolveWeekWindow(NOW);
  await fetchCloudflareStats(
    {
      ...ENV,
      CF_ANALYTICS_TOKEN: "  scoped-cf-tok \n",
      CF_EMAIL: "legacy@example.com",
      CF_API_KEY: "legacy-global-key",
    },
    w,
    {
      fetchFn: async (_url, init) => {
        seenHeaders = init.headers;
        return ok(CF_BODY);
      },
    }
  );
  assert.equal(seenHeaders.Authorization, "Bearer scoped-cf-tok");
  assert.equal(seenHeaders["Content-Type"], "application/json");
  assert.equal("X-Auth-Key" in seenHeaders, false);
  assert.equal("X-Auth-Email" in seenHeaders, false);
});

test("missing or blank CF_ANALYTICS_TOKEN fails closed before fetching and degrades its section", async () => {
  const w = resolveWeekWindow(NOW);
  for (const token of [undefined, "", "   \n"]) {
    let calls = 0;
    await assert.rejects(
      () => fetchCloudflareStats({ ...ENV, CF_ANALYTICS_TOKEN: token }, w, {
        fetchFn: async () => {
          calls += 1;
          return ok(CF_BODY);
        },
      }),
      /Cloudflare Analytics token is missing/
    );
    assert.equal(calls, 0);

    const h = harness();
    await assert.rejects(() => h.run({ ...ENV, CF_ANALYTICS_TOKEN: token }), /unavailable sections/);
    assert.equal(h.state.cloudflareCalls, 0);
    const traffic = h.state.posts[0].embeds[0].description;
    assert.match(traffic, /temporarily unavailable/);
    assert.doesNotMatch(traffic, /\b0 page views\b/);
  }
});

test("all-time downloads reads every page, not just GitHub's first 30", async () => {
  const h = harness();
  await h.run();
  assert.deepEqual(h.state.githubPages, [1, 2]);
  // 100 releases on page 1 + 45 on page 2: 10 direct + 25 versioned each.
  const downloads = h.state.posts[0].embeds[2].description;
  assert.match(downloads, /1,450 direct installer downloads/);
  assert.match(downloads, /3,625 versioned downloads/);
  assert.match(downloads, /Homebrew \(official cask, opt-in analytics\): 87 installs in the last 30 days, 87 in the last 365 days\./);
});

test("one page is one request: a short first page must not fetch a second", async () => {
  const h = harness({ github: () => ok(RELEASES_PAGE(45)) });
  await h.run();
  assert.deepEqual(h.state.githubPages, [1]);
  const downloads = h.state.posts[0].embeds[2].description;
  assert.match(downloads, /450 direct installer downloads/);
  assert.match(downloads, /1,125 versioned downloads/);
});

test("a mid-pagination failure degrades the section rather than reporting a partial sum", async () => {
  const h = harness({ github: (page) => (page === 1 ? ok(RELEASES_PAGE(100)) : fail(502)) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  const downloads = h.state.posts[0].embeds[2].description;
  assert.match(downloads, /All-time GitHub download figures were temporarily unavailable/);
  // 1,000 is page one's real direct total, and exactly the plausible wrong
  // number a partial sum would have shipped.
  assert.doesNotMatch(downloads, /1,000 direct installer downloads/);
});

test("GitHub non-2xx on the first page degrades instead of returning '?'", async () => {
  const h = harness({ github: () => fail(403) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.match(h.state.posts[0].embeds[2].description, /temporarily unavailable/);
});

// ---- Payload -----------------------------------------------------------------

test("the digest posts nine section embeds carrying the brand colour", async () => {
  const h = harness();
  await h.run();
  const [digest] = h.state.posts;
  assert.equal(digest.embeds.length, 9);
  assert.deepEqual(digest.embeds.map((e) => e.title), [
    "All website traffic", "Tracked visitor activity", "Downloads", "App usage",
    "Meeting echo cleanup", "Live speaker labels", "Ollama model list", "Cloud model list",
    "Errors, last 7 days",
  ]);
  for (const embed of digest.embeds) {
    assert.equal(embed.color, 0x7c3aed);
    assert.equal(embed.footer.text, "EnviousWispr Weekly Digest");
  }
  assert.match(digest.content, /EnviousWispr Weekly Digest, July 27 to August 2/);
});

test("the assembled payload passes the shared Discord validator at realistic size", async () => {
  const wide = {
    results: Array.from({ length: 8 }, (_, i) => ["unknown_referrer", 10_000_000 + i]),
    columns: ["bucket", "n"],
  };
  const h = harness({ posthog: { download_sources: () => ok(wide) } });
  await h.run();
  const [digest] = h.state.posts;
  const combined = digest.embeds.reduce(
    (sum, e) => sum + e.title.length + e.description.length + e.footer.text.length, 0);
  assert.ok(combined < 6000, `combined embed text ${combined} must stay under Discord's budget`);
});

test("the digest is sent exactly once, and nothing follows a successful delivery", async () => {
  const h = harness();
  await h.run();
  assert.equal(h.state.posts.length, 1);
});

// ---- Pure helpers ------------------------------------------------------------

test("sourceLabel: known maps, unknown/null -> Other", () => {
  assert.equal(sourceLabel("github_readme"), "GitHub README");
  assert.equal(sourceLabel("reddit"), "Reddit");
  assert.equal(sourceLabel("nope"), "Other");
  assert.equal(sourceLabel(null), "Other");
  assert.equal(sourceLabel(undefined), "Other");
  assert.equal(Object.keys(SOURCE_LABELS).length > 10, true);
});

test("formatSourceBreakdown: unavailable, genuine zero, and rows read differently", () => {
  assert.equal(formatSourceBreakdown(null), "Sources unavailable");
  assert.equal(formatSourceBreakdown(undefined), "Sources unavailable");
  assert.equal(formatSourceBreakdown([]), "No off-site downloads yet");
  assert.equal(
    formatSourceBreakdown([{ bucket: "reddit", n: 1234 }, { bucket: null, n: 2 }]),
    "Reddit: 1,234\nOther: 2"
  );
});

test("every formatter degrades to prose, never to a number, when its input is null", () => {
  for (const lines of [formatCloudflare(null), formatWebsite(null, null), formatDownloads(null, null, null, null), formatAppUsage(null, null)]) {
    assert.match(lines.join("\n"), /temporarily unavailable/);
  }
  // Title line must survive so the embed is still well-formed.
  assert.equal(formatAppUsage(null, null)[0], "App usage");
});

test("formatters produce a title line plus a non-empty body of strings", () => {
  const cases = [
    formatCloudflare({ totalPageViews: 1, summedDailyUniques: 2, totalRequests: 3, topCountries: [] }),
    formatWebsite({ views: 1, visitors: 2 }, 3),
    formatDownloads({ directDownloads: 1, versionedDownloads: 2, latestVersion: "v1" }, { install30d: 3, install365d: 4 }, [], 0),
    formatAppUsage({ active: 1, fresh: 2 }, { onboarded: 1, activated: 1 }),
  ];
  for (const lines of cases) {
    assert.ok(lines.length >= 2);
    assert.ok(lines[0].length > 0);
    assert.ok(lines.slice(1).join("\n").length > 0);
    for (const line of lines) assert.equal(typeof line, "string");
  }
});

test("the Cloudflare visitor line says what it counts, not 'unique visitors'", () => {
  const lines = formatCloudflare({ totalPageViews: 900, summedDailyUniques: 300, totalRequests: 5000, topCountries: [] });
  const text = lines.join("\n");
  assert.match(text, /daily visits added up/);
  assert.match(text, /counts three times/);
  // The old label claimed people; the arithmetic never supported that.
  assert.doesNotMatch(text, /Unique Visitors/i);
});

test("fetchCloudflareStats, fetchGitHubDownloads, and fetchHomebrewDownloads are callable in isolation", async () => {
  const w = resolveWeekWindow(NOW);
  const cf = await fetchCloudflareStats(ENV, w, { fetchFn: async () => ok(CF_BODY) });
  assert.equal(cf.totalPageViews, 900);
  assert.deepEqual(cf.topCountries[0], ["United States", 3000]);
  const gh = await fetchGitHubDownloads(ENV, { fetchFn: async () => ok(RELEASES_PAGE(2)) });
  assert.equal(gh.directDownloads, 20);
  assert.equal(gh.versionedDownloads, 50);
  assert.equal(gh.latestVersion, "v1.1.0");
  const brew = await fetchHomebrewDownloads(ENV, { fetchFn: async () => ok(BREW_BODY) });
  assert.deepEqual(brew, { install30d: 87, install365d: 87 });
});

// ---- Whole-diff review findings (#1589) --------------------------------------

test("an empty aggregate row is a failure, never a silently 'unavailable' success", async () => {
  // The trap this closes: the section renders "temporarily unavailable" while
  // the run RESOLVES, so a degraded digest reports success to the trigger and
  // broken telemetry looks healthy for as long as nobody reads the post.
  for (const [key, embedIndex] of [["website", 1], ["downloads", 2], ["app_usage", 3]]) {
    const h = harness({ posthog: { [key]: () => ok({ results: [], columns: [] }) } });
    // Message tightened in review round 2 from "returned no aggregate row" to
    // name the actual count; the CONTRACT is unchanged - it must fail the run.
    await assert.rejects(() => h.run(), /expected exactly 1 aggregate row, got 0/,
      `${key} returning no row must fail the run, not resolve it`);
    assert.equal(h.state.posts.length, 1);
    assert.match(h.state.posts[0].embeds[embedIndex].description, /temporarily unavailable/);
  }
});

test("download sources returning zero rows is a genuine empty week, not a failure", async () => {
  // The two-way control for the test above: a GROUP BY legitimately returns no
  // rows, and treating THAT as malformed would fail every quiet week.
  const h = harness({ posthog: { download_sources: () => ok({ results: [], columns: ["bucket", "n"] }) } });
  await h.run();
  assert.match(h.state.posts[0].embeds[2].description, /No off-site downloads yet/);
  assert.doesNotMatch(h.state.posts[0].embeds[2].description, /Sources unavailable/);
});

test("a Cloudflare 200 with a malformed zone degrades instead of reporting zeros", async () => {
  const malformed = [
    { data: { viewer: { zones: [{ byDay: [] }] } } },                       // no totals
    { data: { viewer: { zones: [{ totals: [] }] } } },                      // no byDay
    { data: { viewer: { zones: [{ totals: [{ sum: {} }], byDay: [] }] } } }, // no numbers
    { data: { viewer: { zones: [{ totals: [{ sum: { requests: "many", pageViews: 1 }, uniq: { uniques: 1 } }], byDay: [] }] } } },
  ];
  for (const body of malformed) {
    const h = harness({ cloudflare: () => ok(body) });
    await assert.rejects(() => h.run(), /unavailable sections/);
    const traffic = h.state.posts[0].embeds[0].description;
    assert.match(traffic, /temporarily unavailable/);
    assert.doesNotMatch(traffic, /\b0 page views\b/, "a malformed response must never render as zero");
  }
});

test("the download line does not claim to be a subset of tracked visitors", async () => {
  // `intents` counts EVENTS, including off-site redirects that never appeared
  // in the pageview population, so it can legitimately exceed the visitor
  // count. "N of them" claimed both a headcount and a subset.
  const h = harness({ posthog: {
    website: () => ok({ results: [[201, 105]], columns: ["views", "visitors"] }),
    downloads: () => ok({ results: [[400, 2]], columns: ["intents", "bots_excluded"] }),
  } });
  await h.run();
  const text = h.state.posts[0].embeds[1].description;
  assert.match(text, /400 downloads were started/);
  assert.doesNotMatch(text, /of them/);
  // The scenario that proves the point: more downloads than tracked visitors.
  assert.match(text, /105 people viewed/);
});

// ---- Whole-diff review round 2: a 200 with the wrong SHAPE ---------------------
// Third round on one class, so these enumerate every path where a successful
// response can still produce a number, not only the ones review named.

test("an aggregate row missing a column degrades instead of publishing NaN", async () => {
  const cases = [
    ["website", 1, { results: [[226]], columns: ["views"] }],                 // renamed/missing column
    ["downloads", 2, { results: [[36, null]], columns: ["intents", "bots_excluded"] }],
    ["app_usage", 3, { results: [["many", 51]], columns: ["active", "fresh"] }],
  ];
  for (const [key, embedIndex, body] of cases) {
    const h = harness({ posthog: { [key]: () => ok(body) } });
    await assert.rejects(() => h.run(), /missing or non-numeric/, `${key} must degrade`);
    const text = JSON.stringify(h.state.posts[0]);
    assert.doesNotMatch(text, /NaN/, "a malformed row must never reach the reader as NaN");
    assert.match(h.state.posts[0].embeds[embedIndex].description, /temporarily unavailable/);
  }
});

test("more than one aggregate row is malformed, not a first-row-wins guess", async () => {
  const h = harness({ posthog: { website: () => ok({ results: [[1, 2], [3, 4]], columns: ["views", "visitors"] }) } });
  await assert.rejects(() => h.run(), /expected exactly 1 aggregate row/);
  assert.match(h.state.posts[0].embeds[1].description, /temporarily unavailable/);
});

test("a non-numeric count in the sources breakdown degrades that section", async () => {
  const h = harness({ posthog: { download_sources: () => ok({ results: [["reddit", "lots"]], columns: ["bucket", "n"] }) } });
  // Message generalised in review round 4 when the bucket column joined the
  // same check; the CONTRACT is unchanged.
  await assert.rejects(() => h.run(), /malformed row shape/);
  assert.match(h.state.posts[0].embeds[2].description, /Sources unavailable/);
});

test("a GitHub asset with a non-numeric download_count degrades, never undercounts", async () => {
  const h = harness({ github: () => ok([{ tag_name: "v1.0.0", assets: [{ name: "a.dmg", download_count: null }] }]) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  const text = h.state.posts[0].embeds[2].description;
  assert.match(text, /All-time GitHub download figures were temporarily unavailable/);
  // `|| 0` would have silently reported this as a real zero-download release.
  assert.doesNotMatch(text, /0 versioned downloads/);
});

test("a genuine zero-download release still counts as zero, not as malformed", async () => {
  // Two-way control for the check above.
  const h = harness({ github: () => ok([{ tag_name: "v1.0.0", assets: [{ name: "EnviousWispr.dmg", download_count: 0 }, { name: "EnviousWispr-1.0.0.dmg", download_count: 0 }] }]) });
  await h.run();
  const text = h.state.posts[0].embeds[2].description;
  assert.match(text, /0 direct installer downloads/);
  assert.match(text, /0 versioned downloads/);
});

test("a malformed dev-ID row degrades app usage rather than claiming a false exclusion", async () => {
  // `results: [[]]` yields undefined, which sqlIdList renders as the literal
  // 'undefined': the query would exclude an id nobody has, INCLUDE every real
  // dev machine, and the section would still say they were excluded. A wrong
  // number whose caveat is also a lie.
  for (const body of [
    { results: [[]], columns: ["distinct_id"] },
    { results: [[null]], columns: ["distinct_id"] },
    { results: [[""]], columns: ["distinct_id"] },
    { results: [[42]], columns: ["distinct_id"] },
  ]) {
    const h = harness({ posthog: { dev_ids: () => ok(body) } });
    await assert.rejects(() => h.run(), /unavailable sections/);
    assert.match(h.state.posts[0].embeds[3].description, /temporarily unavailable/);
    // The false claim must not be printed beside an unavailable section.
    assert.doesNotMatch(h.state.posts[0].embeds[3].description, /Dev machines are excluded/);
    assert.equal(h.state.queryNames.includes("weekly_digest_app_usage"), false);
    assert.equal(h.state.sql.some((q) => q.includes("'undefined'")), false);
  }
});

test("a source row with a missing or renamed bucket column degrades", async () => {
  // A NULL bucket is legitimate (no source recorded -> "Other"). An OMITTED or
  // renamed column arrives as undefined and would take that same branch,
  // publishing a confident attribution for a query whose shape had changed.
  for (const body of [
    { results: [[20]], columns: ["n"] },                       // bucket column gone
    { results: [["reddit", 8]], columns: ["source", "n"] },    // renamed
    { results: [[42, 8]], columns: ["bucket", "n"] },          // wrong type
  ]) {
    const h = harness({ posthog: { download_sources: () => ok(body) } });
    // Either detector may fire first: a renamed column trips the COLUMN check,
    // a wrong-typed value trips the ROW check. Both must degrade the section.
    await assert.rejects(() => h.run(), /malformed (row shape|column set)/);
    assert.match(h.state.posts[0].embeds[2].description, /Sources unavailable/);
    assert.doesNotMatch(h.state.posts[0].embeds[2].description, /Other:/);
  }
});

test("a genuinely null bucket is data, not a malformed row", async () => {
  // Two-way control: PostHog returns null for an absent property, and that is a
  // real "we could not attribute this download", rendered as Other.
  const h = harness({ posthog: { download_sources: () => ok({ results: [[null, 3]], columns: ["bucket", "n"] }) } });
  await h.run();
  assert.match(h.state.posts[0].embeds[2].description, /Other: 3/);
  assert.doesNotMatch(h.state.posts[0].embeds[2].description, /Sources unavailable/);
});

test("a release with a missing assets array degrades, never undercounts", async () => {
  // `rel.assets || []` treated this as a release with no downloads, quietly
  // lowering an all-time total that then passed every numeric check.
  const h = harness({ github: () => ok([{ tag_name: "v1.0.0" }]) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.match(h.state.posts[0].embeds[2].description, /temporarily unavailable/);
});

test("an asset with a non-string name degrades rather than being skipped", async () => {
  const h = harness({ github: () => ok([{ tag_name: "v1.0.0", assets: [{ name: null, download_count: 5 }] }]) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.match(h.state.posts[0].embeds[2].description, /temporarily unavailable/);
});

test("a release that genuinely ships no dmg is data, not a malformed response", async () => {
  // Two-way control for both checks above: an EMPTY assets array, and a
  // non-dmg asset, are both legitimate.
  const h = harness({ github: () => ok([
    { tag_name: "v1.1.0", assets: [] },
    { tag_name: "v1.0.0", assets: [{ name: "notes.txt", download_count: 3 }, { name: "a.dmg", download_count: 7 }] },
  ]) });
  await h.run();
  const text = h.state.posts[0].embeds[2].description;
  assert.match(text, /0 direct installer downloads/);
  assert.match(text, /7 versioned downloads/);
});

test("a country entry without a name degrades instead of publishing 'undefined'", async () => {
  const body = { data: { viewer: { zones: [{
    totals: [{ sum: { requests: 10, pageViews: 5 }, uniq: { uniques: 3 } }],
    byDay: [{ sum: { countryMap: [{ requests: 10 }] } }],
  }] } } };
  const h = harness({ cloudflare: () => ok(body) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  const traffic = h.state.posts[0].embeds[0].description;
  assert.match(traffic, /temporarily unavailable/);
  assert.doesNotMatch(traffic, /undefined/);
});

test("a day with no country traffic is legitimate and still reports the totals", async () => {
  // Two-way control: an absent countryMap is normal for a quiet day.
  const body = { data: { viewer: { zones: [{
    totals: [{ sum: { requests: 10, pageViews: 5 }, uniq: { uniques: 3 } }],
    byDay: [{ sum: {} }],
  }] } } };
  const h = harness({ cloudflare: () => ok(body) });
  await h.run();
  assert.match(h.state.posts[0].embeds[0].description, /5 page views/);
});

test("the app-usage line does not claim first-time installs it cannot prove", async () => {
  // is_fresh_install is `onboardingState != .completed`, so it stays true on
  // every launch until setup finishes. Measured: 46 reported vs 43 genuinely
  // first-launching in the same window. The sentence must not overclaim.
  const h = harness();
  await h.run();
  const text = h.state.posts[0].embeds[3].description;
  assert.match(text, /51 people began setting up\./);
  assert.match(text, /31 people finished setting up\. Of those, 24 also dictated\./);
  // The install number is launches-without-completed-onboarding, so it must not
  // claim first-time installs it cannot prove.
  assert.doesNotMatch(text, /installed it for the first time/);
});

test("the onboarding funnel reads install, setup, then first dictation", async () => {
  const h = harness();
  await h.run();
  const text = h.state.posts[0].embeds[3].description;
  assert.match(text, /189 people used EnviousWispr this week\./);
  assert.match(text, /51 people began setting up\./);
  assert.match(text, /31 people finished setting up\. Of those, 24 also dictated\./);
});

test("the activation subquery is dev-filtered by environment ONLY, never twice", async () => {
  const h = harness();
  await h.run();
  const sql = h.state.sql.find((q) => q.includes("onboarding.completed"));
  // The outer WHERE carries the full predicate, including the dev-id list.
  assert.match(sql, /WHERE event = 'onboarding\.completed' AND properties\.environment = 'production'/);
  assert.match(sql, /distinct_id NOT IN \('dev-a', 'dev-b'\)/);
  // The inner membership set carries environment only. Evaluating the unbounded
  // dev-exclusion a second time inside one query is the doubled-subquery shape
  // that timed out production PostHog in #1655 and #1716.
  assert.equal(sql.split("distinct_id NOT IN").length - 1, 1, "dev exclusion must appear exactly once");
  assert.match(sql, /dictation\.completed' AND properties\.result = 'success'\s*\n\s*AND properties\.environment = 'production'/);
});

test("the funnel degrades with app usage when dev ids cannot be resolved", async () => {
  const h = harness({ posthog: { dev_ids: () => fail(503) } });
  await assert.rejects(() => h.run(), /unavailable sections/);
  const text = h.state.posts[0].embeds[3].description;
  assert.match(text, /temporarily unavailable/);
  assert.equal(h.state.queryNames.includes("weekly_digest_onboard_activate"), false);
});

test("a failed funnel query leaves the usage line intact, and vice versa", async () => {
  const funnelDown = harness({ posthog: { onboard_activate: () => fail(503) } });
  await assert.rejects(() => funnelDown.run(), /unavailable sections/);
  const a = funnelDown.state.posts[0].embeds[3].description;
  assert.match(a, /189 people used EnviousWispr/);
  assert.match(a, /Setup and first-dictation figures were temporarily unavailable/);

  const usageDown = harness({ posthog: { app_usage: () => fail(503) } });
  await assert.rejects(() => usageDown.run(), /unavailable sections/);
  const b = usageDown.state.posts[0].embeds[3].description;
  assert.match(b, /31 people finished setting up/);
  assert.match(b, /The number of people who began setting up was temporarily unavailable/);
});

test("an EMPTY response with a malformed column set degrades, not 'none yet'", async () => {
  // The axis this closes: every row-shape check is skipped when there are zero
  // rows, which is exactly when a malformed empty response arrives. The digest
  // would otherwise report "No off-site downloads yet" with full confidence.
  for (const body of [{ results: [], columns: [] }, { results: [], columns: ["source", "count"] }]) {
    const h = harness({ posthog: { download_sources: () => ok(body) } });
    await assert.rejects(() => h.run(), /malformed column set/);
    assert.match(h.state.posts[0].embeds[2].description, /Sources unavailable/);
    assert.doesNotMatch(h.state.posts[0].embeds[2].description, /No off-site downloads yet/);
  }
});

test("an EMPTY dev-id response with no columns degrades app usage, never assumes zero", async () => {
  // Same axis in the shared resolver: `{results: [], columns: []}` read as "no
  // dev accounts", so both reports would fall back to the environment filter
  // and include dev machines while printing that they were excluded.
  const h = harness({ posthog: { dev_ids: () => ok({ results: [], columns: [] }) } });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.match(h.state.posts[0].embeds[3].description, /temporarily unavailable/);
  assert.equal(h.state.queryNames.includes("weekly_digest_app_usage"), false);
});

test("a genuinely empty response WITH valid columns is still a real empty week", async () => {
  // Two-way control for both checks above.
  const h = harness({ posthog: {
    dev_ids: () => ok({ results: [], columns: ["distinct_id"] }),
    download_sources: () => ok({ results: [], columns: ["bucket", "n"] }),
  } });
  await h.run();
  assert.match(h.state.posts[0].embeds[2].description, /No off-site downloads yet/);
  assert.match(h.state.posts[0].embeds[3].description, /189 people used EnviousWispr/);
});

test("the usage headline counts successful DICTATORS, not launches", async () => {
  const h = harness();
  await h.run();
  const sql = h.state.sql.find((q) => q.includes("AS fresh"));
  // Founder definition: one successful dictation is what counts as using it.
  assert.match(sql, /uniqExactIf\(distinct_id, event = 'dictation\.completed' AND properties\.result = 'success'\) AS active/);
  assert.match(sql, /uniqExactIf\(distinct_id, event = 'onboarding\.started'\) AS fresh/);
  // One round trip over both event types, scoped so it does not scan everything.
  assert.match(sql, /WHERE event IN \('dictation\.completed', 'onboarding\.started'\)/);
});

test("dev ids are read by column NAME, not by position", async () => {
  // A response with distinct_id in a later column passed the name check and
  // then read the wrong column, excluding ids nobody has.
  const h = harness({ posthog: {
    dev_ids: () => ok({ results: [["2026-08-01", "dev-a"]], columns: ["day", "distinct_id"] }),
  } });
  await h.run();
  const sql = h.state.sql.find((q) => q.includes("AS fresh"));
  assert.match(sql, /NOT IN \('dev-a'\)/);
  assert.doesNotMatch(sql, /2026-08-01/);
});

test("the install line claims setup BEGAN, never that it was a first time", async () => {
  // Diagnostics has a "Restart Onboarding" action, so an existing user can emit
  // onboarding.started again. Claiming "for the first time" would be the same
  // overclaiming that made is_fresh_install misleading, in a new place.
  const h = harness();
  await h.run();
  const text = h.state.posts[0].embeds[3].description;
  assert.match(text, /51 people began setting up\./);
  assert.doesNotMatch(text, /first time/);
});

// ---- Sentry section (#1965) --------------------------------------------------

test("the weekly Sentry section spends the fixed call budget and scopes to the release line", async () => {
  const h = harness();
  await h.run();
  assert.equal(h.state.sentryCalls, SENTRY_CALLS_PER_DIGEST,
    "five fixed Sentry calls, never a per-issue fan-out");
  const [digest] = h.state.posts;
  const sentry = digest.embeds[8];
  assert.match(sentry.description, /25 people: microphone capture stalled/);
  assert.match(sentry.description, /13 people: paste fell back to the clipboard/);
  // 8 more people than the prior week (38 vs 30).
  assert.match(sentry.description, /^38 people hit an error on 2\.4\.0 or newer, up from 30\.$/m);
  // The tail line: 2.3.1 sits below the resolved 2.4.0 line.
  assert.match(sentry.description, /^Up to 2 people hit an error on builds older than 2\.4\.0\.$/m);
});

test("the weekly badge window is the reported week, absolutely, not a relative lookback", async () => {
  // The relative form was measured from NOW, and this worker runs 13 hours
  // after its window closes, so `firstSeen:-7d` straddled the window in both
  // directions. The window is now derived from the reported one.
  const urls = [];
  const h = harness({ sentry: (url) => { urls.push(url); return undefined; } });
  await h.run();
  const issuesUrl = new URL(urls.find((u) => u.includes("/issues/")));
  assert.equal(issuesUrl.searchParams.get("start"), "2026-07-27T00:00:00");
  assert.equal(issuesUrl.searchParams.get("end"), "2026-08-03T00:00:00");
  // Asserted EXACTLY. The negative form alone passed with an empty query, so it
  // could not tell a correct absolute filter from no filter at all.
  assert.equal(
    issuesUrl.searchParams.get("query"),
    "firstSeen:>=2026-07-27T00:00:00 firstSeen:<2026-08-03T00:00:00"
  );
});

test("a Sentry outage costs the Sentry section and nothing else", async () => {
  const h = harness({ sentry: () => fail(503) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  const [digest] = h.state.posts;
  assert.equal(digest.embeds.length, 9, "the digest still posts, whole");
  assert.match(digest.embeds[8].title, /unavailable today/);
  assert.match(digest.embeds[8].description, /not a report of zero/);
  // The other seven sections are untouched and REAL.
  assert.match(digest.embeds[0].title, /All website traffic/);
  for (const embed of digest.embeds.slice(0, 7)) {
    assert.doesNotMatch(embed.title, /unavailable/);
    // The DESCRIPTION too: these sections put their degraded wording in the
    // body, so a title-only check would pass a mutation that degraded all five.
    assert.doesNotMatch(embed.description, /temporarily unavailable|not a report of zero/);
  }
});

test("a worker without the Sentry credential degrades that section only", async () => {
  // A real deployment state: §12.1 installs the secret before deploying the
  // code, and between those two steps this is exactly what the digest looks
  // like. It must not be a whole-run failure.
  const { SENTRY_AUTH_TOKEN, ...noToken } = ENV;
  const h = harness();
  await assert.rejects(() => h.run(noToken), /unavailable sections/);
  const [digest] = h.state.posts;
  assert.equal(digest.embeds.length, 9);
  assert.match(digest.embeds[8].title, /unavailable today/);
  assert.equal(h.state.sentryCalls, 0, "a missing credential makes no request at all");
});

// ---- Ollama model list (#3837) -----------------------------------------------

const ollamaEmbed = (h) => h.state.posts[0].embeds.find((e) => e.title === "Ollama model list");

test("a fresh zero-pick receipt reads as completed, with the feed size and age", async () => {
  const h = harness();
  await h.run();
  const text = ollamaEmbed(h).description;
  assert.match(text, /^3 extra models in the published list; it last changed on 2026-07-27 \(7 days ago\)\.$/m);
  assert.match(text, /^The weekly routine completed on 2026-07-27 and found nothing new to add\.$/m);
  assert.doesNotMatch(text, /WARNING/);
  // One request for the feed, one for the comments, windowed to 14 days.
  assert.equal(h.state.feedCalls, 1);
  assert.equal(h.state.commentUrls.length, 1);
  const url = new URL(h.state.commentUrls[0]);
  assert.equal(url.pathname, "/repos/saurabhav88/EnviousWispr/issues/4215/comments");
  assert.equal(url.searchParams.get("since"), "2026-07-20T13:00:00.000Z");
});

test("a receipt with picks names the count and links its pull request", async () => {
  const pr = "https://github.com/saurabhav88/EnviousWispr/pull/9999";
  const h = harness({ comments: () => ok([receipt(LAST_MONDAY, { picked: 2, result: pr })]) });
  await h.run();
  const lines = ollamaEmbed(h).description.split("\n");
  assert.ok(lines.includes(`The weekly routine completed on 2026-07-27 and proposed 2 models: ${pr}`), lines.join(" | "));
});

test("a failure receipt is a warning, never a completion", async () => {
  const issue = "https://github.com/saurabhav88/EnviousWispr/issues/9998";
  const h = harness({ comments: () => ok([receipt(LAST_MONDAY, { outcome: "failure", result: issue })]) });
  await h.run();
  const text = ollamaEmbed(h).description;
  assert.match(text, /^WARNING: the weekly routine failed on 2026-07-27\./m);
  assert.doesNotMatch(text, /completed/);
});

test("no receipt in the window warns, and the run still succeeds", async () => {
  const h = harness({ comments: () => ok([]) });
  await h.run(); // the section rendered; a warning is data, not a failure
  assert.match(ollamaEmbed(h).description,
    /^WARNING: no recent receipt from the weekly routine \(none in the last 14 days\)\. It may have stopped\./m);
});

test("a receipt older than 8 days warns and names its date (winter and summer misses)", async () => {
  // Nine days old: one missed Monday, whichever side of the routine the digest ran.
  const h = harness({ comments: () => ok([receipt("2026-07-25T13:31:00Z")]) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /WARNING: no recent receipt from the weekly routine \(the newest is from 2026-07-25\)/);
});

test("exactly 7 days and a few minutes old still counts (summer: digest before routine)", async () => {
  // NOW 13:00 UTC; last week's run at 12:55 UTC is 7d 5m old.
  const h = harness({ comments: () => ok([receipt("2026-07-27T12:55:00Z")]) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /completed on 2026-07-27/);
});

test("freshness comes from GitHub's time, not the typed date, and the newest receipt wins", async () => {
  const h = harness({ comments: () => ok([
    receipt("2026-07-22T13:31:00Z", { date: "2026-08-02", picked: 3, result: "none" }),
    receipt(LAST_MONDAY, { date: "1999-01-01" }),
  ]) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /completed on 2026-07-27 and found nothing new/);
});

test("receipts from another account, with extra text or a foreign link are not receipts", async () => {
  const cases = [
    receipt(LAST_MONDAY, {}, { login: "someone-else" }),
    { ...receipt(LAST_MONDAY), user: null },
    receipt(LAST_MONDAY, {}, { footer: " trailing words" }),
    receipt(LAST_MONDAY, {}, { footer: "\n\nanything else" }),
    receipt(LAST_MONDAY, { result: "https://evil.example/pull/1" }),
    receipt(LAST_MONDAY, { result: "https://github.com/saurabhav88/EnviousWispr/pull/" + "9".repeat(5000) }),
    receipt(LAST_MONDAY, {}, { footer: "\n\n---\n_Generated by [Claude Code](https://evil.example)_" }),
    receipt(LAST_MONDAY, { picked: 4 }),
    receipt(LAST_MONDAY, { outcome: "ok" }),
  ];
  for (const c of cases) {
    const h = harness({ comments: () => ok([c]) });
    await h.run();
    assert.match(ollamaEmbed(h).description, /WARNING: no recent receipt/, JSON.stringify(c));
  }
});

test("a receipt with no footer, or only a trailing newline, is still a receipt", async () => {
  for (const footer of ["", "\n"]) {
    const h = harness({ comments: () => ok([receipt(LAST_MONDAY, {}, { footer })]) });
    await h.run();
    assert.match(ollamaEmbed(h).description, /completed on 2026-07-27/);
  }
});

test("a future-dated receipt is not accepted", async () => {
  const h = harness({ comments: () => ok([receipt("2026-08-04T13:31:00Z")]) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /WARNING: no recent receipt/);
});

test("monitoring configured as disabled says so and never warns", async () => {
  const h = harness({ comments: () => ok([]) });
  await h.run({ ...ENV, OLLAMA_ROUTINE_ENABLED: "false" });
  const text = ollamaEmbed(h).description;
  assert.match(text, /^Monitoring is configured as disabled; this is not a live scheduler-state check\.$/m);
  assert.doesNotMatch(text, /WARNING/);
});

test("a future feed date is flagged, never printed as negative days", async () => {
  const h = harness({ feed: () => ok({ ...FEED_BODY, updated: "2026-09-01" }) });
  await h.run();
  const text = ollamaEmbed(h).description;
  assert.match(text, /\(dated in the future: check the file\)/);
  assert.doesNotMatch(text, /-\d+ days/);
});

test("an empty published list is a genuine zero", async () => {
  const h = harness({ feed: () => ok({ schema: 1, updated: "2026-07-27", models: [] }) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /^0 extra models in the published list/m);
});

test("every broken Ollama input costs this section only, then fails the run after delivery", async () => {
  const broken = [
    ["feed 500", { feed: () => fail(500) }, ENV],
    ["feed wrong schema", { feed: () => ok({ ...FEED_BODY, schema: 2 }) }, ENV],
    ["feed models not an array", { feed: () => ok({ ...FEED_BODY, models: {} }) }, ENV],
    ["feed bad date", { feed: () => ok({ ...FEED_BODY, updated: "July 27" }) }, ENV],
    ["feed impossible February date", { feed: () => ok({ ...FEED_BODY, updated: "2026-02-30" }) }, ENV],
    ["feed impossible April date", { feed: () => ok({ ...FEED_BODY, updated: "2026-04-31" }) }, ENV],
    ["comments 403", { comments: () => fail(403) }, ENV],
    ["comments not an array", { comments: () => ok({ message: "x" }) }, ENV],
    ["comment without body", { comments: () => ok([{ created_at: LAST_MONDAY, user: { login: "saurabhav88" } }]) }, ENV],
    ["comment with unreadable time", { comments: () => ok([{ ...receipt(LAST_MONDAY), created_at: "soon" }]) }, ENV],
    ["comments fill a page", { comments: () => ok(Array.from({ length: 100 }, () => receipt(LAST_MONDAY))) }, ENV],
    ["log issue unset", {}, { ...ENV, OLLAMA_ROUTINE_LOG_ISSUE: undefined }],
    ["log issue not a number", {}, { ...ENV, OLLAMA_ROUTINE_LOG_ISSUE: "#4215" }],
    ["feed url unset", {}, { ...ENV, OLLAMA_LIBRARY_FEED_URL: undefined }],
    ["enabled unset", {}, { ...ENV, OLLAMA_ROUTINE_ENABLED: undefined }],
    ["enabled not exact", {}, { ...ENV, OLLAMA_ROUTINE_ENABLED: "TRUE" }],
  ];
  for (const [name, overrides, env] of broken) {
    const h = harness(overrides);
    await assert.rejects(() => h.run(env), /ollama_list/, name);
    assert.equal(h.state.posts.length, 1, `${name}: the digest still posts`);
    const [digest] = h.state.posts;
    assert.equal(digest.embeds.length, 9, name);
    assert.match(ollamaEmbed(h).description, /^Ollama list figures were temporarily unavailable when this digest ran\.$/, name);
    for (const embed of digest.embeds.filter((e) => e.title !== "Ollama model list")) {
      assert.doesNotMatch(embed.description, /temporarily unavailable/, `${name}: ${embed.title}`);
    }
  }
});

test("fetchOllamaListStatus and formatOllamaList work in isolation", async () => {
  const fetchFn = async (url) =>
    String(url).includes("/issues/") ? ok([receipt(LAST_MONDAY)]) : ok(FEED_BODY);
  const status = await fetchOllamaListStatus(ENV, NOW, { fetchFn });
  assert.equal(status.feedRows, 3);
  assert.equal(status.lastRun.picked, 0);
  assert.equal(status.lastRun.mode, "pr");
  assert.deepEqual(formatOllamaList(null), [
    "Ollama model list", "Ollama list figures were temporarily unavailable when this digest ran.",
  ]);
});

test("exactly 8 days old still counts; 8 days and a minute warns", async () => {
  const exact = harness({ comments: () => ok([receipt("2026-07-26T13:00:00Z")]) });
  await exact.run();
  assert.match(ollamaEmbed(exact).description, /completed on 2026-07-26/);
  const over = harness({ comments: () => ok([receipt("2026-07-26T12:59:00Z")]) });
  await over.run();
  assert.match(ollamaEmbed(over).description, /WARNING: no recent receipt/);
});

test("a receipt older than the 14-day window is ignored even if GitHub returns it", async () => {
  const h = harness({ comments: () => ok([receipt("2026-07-19T13:31:00Z")]) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /\(none in the last 14 days\)/);
});

test("issue mode with picks links the issue it filed", async () => {
  const issue = "https://github.com/saurabhav88/EnviousWispr/issues/9997";
  const h = harness({ comments: () => ok([receipt(LAST_MONDAY, { mode: "issue", picked: 3, result: issue })]) });
  await h.run();
  assert.match(ollamaEmbed(h).description, /proposed 3 models: https:\/\/github\.com\/saurabhav88\/EnviousWispr\/issues\/9997$/m);
});

// ----- #4355 PR B: meeting echo cleanup ------------------------------------

const ECHO_ROW = {
  attempts: 12, known: 10, init_ok: 8, init_failed: 1, init_no_reference: 1,
  eligible_ms: 7_200_000, passthrough_ms: 360_000, resets: 5, attempts_with_resets: 3,
};

test("meeting echo: populated week reports coverage, start outcomes, passthrough share and reasons", () => {
  const lines = formatMeetingEcho(ECHO_ROW, [{ bucket: "call_rebuild", n: 2 }, { bucket: "multiple", n: 1 }]);
  assert.equal(lines[0], "Meeting echo cleanup");
  const text = lines.join("\n");
  assert.match(text, /^10 of 12 meetings reported echo cleanup; 2 came from older versions or were not known\.$/m);
  assert.match(text, /^Echo cleaner start: 8 started, 1 failed, 1 had no call sound\.$/m);
  // 360,000 / 7,200,000 = 5.0%; 7,200,000 ms = 2.0 hours.
  assert.match(text, /^2\.0 hours of microphone audio were eligible; 5\.0% of it passed through uncleaned\.$/m);
  assert.match(text, /^5 cleaner restarts in 3 meetings\.$/m);
  assert.match(text, /^Restart reasons \(meetings\): call_rebuild 2, multiple 1\.$/m);
  assert.match(text, /a Transcribe again repeats its recording/);
});

test("meeting echo: unavailable, empty week, older-only and zero eligible are each said, never a confident zero", () => {
  assert.match(formatMeetingEcho(null, null).join("\n"), /temporarily unavailable/);
  assert.match(formatMeetingEcho({ ...ECHO_ROW, attempts: 0, known: 0 }, []).join("\n"), /^No meetings ended this week\.$/m);
  const older = formatMeetingEcho({ ...ECHO_ROW, attempts: 4, known: 0 }, []).join("\n");
  assert.match(older, /^4 meetings ended; none reported echo cleanup/m);
  assert.doesNotMatch(older, /passed through|hours/);
  const zero = formatMeetingEcho({ ...ECHO_ROW, eligible_ms: 0, passthrough_ms: 0 }, []).join("\n");
  assert.match(zero, /^No microphone audio was eligible for cleaning\.$/m);
  assert.doesNotMatch(zero, /% of it/);
  const noResets = formatMeetingEcho({ ...ECHO_ROW, resets: 0, attempts_with_resets: 0 }, null).join("\n");
  assert.match(noResets, /^The cleaner never had to restart\.$/m);
  assert.doesNotMatch(noResets, /Restart reasons/);
  assert.match(formatMeetingEcho(ECHO_ROW, null).join("\n"), /^Restart reasons were temporarily unavailable\.$/m);
});

test("meeting echo: both queries read meeting.ended over the production population, sums only over known rows", async () => {
  const h = harness();
  await h.run();
  const echo = h.state.sql.find((q) => q.includes("AS attempts_with_resets"));
  const reasons = h.state.sql.find((q) => q.includes("GROUP BY bucket") && q.includes("aec_reset_reason"));
  for (const sql of [echo, reasons]) {
    assert.ok(sql, "query sent");
    assert.match(sql, /event = 'meeting\.ended'/);
    assert.match(sql, /properties\.environment = 'production'/);
  }
  // Coalesced: a week with no known row sums to NULL in HogQL and the reader refuses NULL
  // (the 2026-11-04 production smoke failed this section exactly that way).
  assert.match(echo, /coalesce\(sumIf\(toFloat\(properties\.aec_eligible_ms\), properties\.aec_eligible_ms IS NOT NULL\), 0\) AS eligible_ms/);
  assert.match(echo, /coalesce\(sumIf\(toFloat\(properties\.aec_passthrough_ms\), properties\.aec_eligible_ms IS NOT NULL\), 0\) AS passthrough_ms/);
  assert.match(echo, /coalesce\(sumIf\(toFloat\(properties\.aec_reset_count\), properties\.aec_eligible_ms IS NOT NULL\), 0\) AS resets/);
  assert.match(reasons, /properties\.aec_reset_reason != 'none'/);
  const embed = h.state.posts[0].embeds.find((e) => e.title === "Meeting echo cleanup");
  assert.match(embed.description, /10 of 12 meetings reported echo cleanup/);
});

test("meeting echo: a failed or malformed echo query costs that section only, then fails the run after delivery", async () => {
  for (const [name, override] of [
    ["503", { meeting_echo: () => fail(503) }],
    ["missing column", { meeting_echo: () => ok({ results: [[1, 1]], columns: ["attempts", "known"] }) }],
    ["no row", { meeting_echo: () => ok({ results: [], columns: ECHO_COLUMNS }) }],
  ]) {
    const h = harness({ posthog: override });
    await assert.rejects(() => h.run(), /meeting_echo/, name);
    const [digest] = h.state.posts;
    assert.equal(digest.embeds.length, 9, name);
    const embed = digest.embeds.find((e) => e.title === "Meeting echo cleanup");
    assert.match(embed.description, /temporarily unavailable/, name);
    assert.match(digest.embeds.find((e) => e.title === "App usage").description, /189 people used/, name);
  }
});

const ECHO_COLUMNS = ["attempts", "known", "init_ok", "init_failed", "init_no_reference",
  "eligible_ms", "passthrough_ms", "resets", "attempts_with_resets"];

// ---- Live speaker labels (#4355 PR C) ----------------------------------------

const LIVE_ROW = {
  attempts: 12, known: 9, ready: 6, absent: 2, loading: 0, failed: 1, with_remote_words: 6,
  named: 3, skipped_attempts: 1, skipped_ms: 4_000, update_drops: 2, unpositioned_ms: 1_500,
  live_words_unpositioned_ms: 6_000,
};

test("live speakers: populated week reports states, share ranges, names, backlog and load checks", async () => {
  const lines = formatLiveSpeakers(
    LIVE_ROW, [{ bucket: "25-50%", n: 2 }, { bucket: "75%+", n: 4 }], { loaded: 7, failed: 1, failed_installs: 1 },
    [{ bucket: "MacBookAir10,1", n: 1 }], [{ bucket: "14.6.1", n: 1 }]).join("\n");
  assert.match(lines, /9 of 12 meetings reported live speaker labels; 3 came from older versions or were not known\./);
  assert.match(lines, /6 ready, 2 not downloaded or no call sound, 0 still loading, 1 failed/);
  assert.match(lines, /meetings per range\): 25-50% 2, 75%\+ 4\./, "ranges in order, never averaged");
  assert.match(lines, /3 meetings showed at least one call-app name/);
  assert.match(lines, /1 meetings skipped 4\.0 s of call audio to keep up; 2 model updates were dropped/);
  assert.match(lines, /Load checks: 7 loaded, 1 failed\.\nFailed checks by macOS version: 14\.6\.1 1\.\nInstalls with a failed check \(1\), by Mac: MacBookAir10,1 1\./);
  assert.match(lines, /Audio with no known position: 1\.5 s of call audio for speaker labels, 6\.0 s for live words/);
  const h = harness();
  await h.run();
  const sql = h.state.sql.find((q) => q.includes("AS unpositioned_ms"));
  assert.match(sql, /event = 'meeting\.ended'/);
  assert.match(sql, /properties\.environment = 'production'/);
  assert.match(sql, /coalesce\(sumIf\(toFloat\(properties\.live_backlog_skipped_ms\), properties\.live_speaker_state IS NOT NULL\), 0\) AS skipped_ms/);
  const embed = h.state.posts[0].embeds.find((e) => e.title === "Live speaker labels");
  assert.match(embed.description, /9 of 12 meetings reported live speaker labels/);
});

test("live speakers: empty week, older rows, no call words and unavailable parts stay distinct", () => {
  assert.match(formatLiveSpeakers({ ...LIVE_ROW, attempts: 0, known: 0 }, [], { loaded: 0, failed: 0 }, []).join("\n"),
    /^No meetings ended this week\.$[\s\S]*^No Speaker labels load checks ran this week\.$/m);
  assert.match(formatLiveSpeakers({ ...LIVE_ROW, known: 0 }, [], null, null).join("\n"),
    /none reported live speaker labels[\s\S]*Load checks were temporarily unavailable/);
  assert.match(formatLiveSpeakers({ ...LIVE_ROW, with_remote_words: 0 }, [], { loaded: 1, failed: 0 }, []).join("\n"),
    /No meeting had live call words to label\./);
  assert.match(formatLiveSpeakers(null, null, { loaded: 1, failed: 0 }, []).join("\n"),
    /Live speaker figures were temporarily unavailable/);
  assert.match(formatLiveSpeakers(LIVE_ROW, null, { loaded: 0, failed: 2 }, null, null).join("\n"),
    /numbered speaker were temporarily unavailable[\s\S]*by macOS version were temporarily unavailable[\s\S]*Installs with a failed check, by Mac, were temporarily unavailable/);
});

test("live speakers: a failed check is counted under the macOS version it reported itself", async () => {
  const h = harness();
  await h.run();
  const os = h.state.sql.find((q) => q.includes("properties.os_version, 'unknown') AS bucket"));
  assert.ok(os, "the macOS grouping reads the check's own os_version");
  assert.match(os, /event = 'speaker_labels\.load_check' AND properties\.outcome = 'failed'/);
  assert.doesNotMatch(os, /app\.launched/, "never a launch row that may predate an upgrade");
});

test("live speakers: a failed install with no launch row this week stays counted, not dropped", () => {
  const lines = formatLiveSpeakers(LIVE_ROW, [], { loaded: 0, failed: 3, failed_installs: 2 }, [],
    [{ bucket: "15.1", n: 3 }]).join("\n");
  assert.match(lines, /Installs with a failed check \(2\), by Mac: Mac model not shown 2\./);
});

test("live speakers: a failed query costs that section only, then fails the run after delivery", async () => {
  const h = harness({ posthog: { meeting_live_speakers: () => fail(503) } });
  await assert.rejects(() => h.run(), /meeting_live_speakers/);
  const [digest] = h.state.posts;
  assert.equal(digest.embeds.length, 9);
  const embed = digest.embeds.find((e) => e.title === "Live speaker labels");
  assert.match(embed.description, /Live speaker figures were temporarily unavailable/);
});

// ---- Cloud model list (#4353 PR 5) -------------------------------------------

const CLOUD_ENV = {
  ...ENV,
  CLOUD_MODEL_ROUTINE_ENABLED: "true",
  CLOUD_MODEL_ROUTINE_LOG_ISSUE: CLOUD_ISSUE,
  CLOUD_MODEL_ROUTINE_WRITER_LOGIN: CLOUD_WRITER,
};
const cloudEmbed = (h) => h.state.posts[0].embeds.find((e) => e.title === "Cloud model list");
const cloudText = (h) => cloudEmbed(h).description;

/** The real Stage 2 record shape (workers/cloud-models-routine/README.md
 * "Durable records"), bound to the line by repository, runID and runDate. */
const cloudRecord = (f) => ({
  schema: 1, repository: "saurabhav88/EnviousWispr", runID: f.run, runDate: f.date,
  runLogCommentID: 3400000001, state: f.result === "merged" ? "merged" : "pending",
  attempts: [{
    attempt: "1", artifact: `cloud-model-routine-evidence-${f.run}-1`,
    sourceSHA: "0123456789abcdef0123456789abcdef01234567",
    receiptSHA256: "9f2c0d1e4b5a69788796a5b4c3d2e1f00112233445566778899aabbccddeeff0",
    completedAt: `${f.date}T07:44:10Z`, firstPendingAt: `${f.date}T07:50:12Z`,
    runOutcome: f.outcome, evidenceOutcome: f.outcome,
    candidates: Number(f.candidates), added: Number(f.added), failed: Number(f.failed),
  }],
  pr: { attempt: "1", number: 4400, url: "https://github.com/saurabhav88/EnviousWispr/pull/4400",
    head: "89abcdef0123456789abcdef0123456789abcdef" },
});
const cloudLine = (f) =>
  `cloud-routine-run date=${f.date} run=${f.run} providers=3 candidates=${f.candidates} ` +
  `added=${f.added} failed=${f.failed} outcome=${f.outcome} result=${f.result}`;
/** One Stage 2 run-log comment: the receipt line, then its one state block. */
const cloudComment = (createdAt, fields = {}, { login = CLOUD_WRITER, line, record, tail, updatedAt } = {}) => {
  const f = { date: createdAt.slice(0, 10), run: "101", candidates: 2, added: 1, failed: 0,
    outcome: "success", result: "merged", ...fields };
  const rec = { ...cloudRecord(f), ...(record || {}) };
  return {
    user: login === null ? null : { login },
    created_at: createdAt,
    updated_at: updatedAt || createdAt,
    body: (line ?? cloudLine(f)) + (tail ?? `\n<!-- cloud-routine-record ${JSON.stringify(rec)} -->`),
  };
};
const cloudPages = (...pages) => (page) => ok(pages[page - 1] ?? []);
const CLOUD_RECENT = "2026-08-03T08:00:00Z"; // 5 hours before NOW

test("cloud: an exact receipt with its real state block renders the newest run", async () => {
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT)]) });
  await h.run(CLOUD_ENV);
  assert.deepEqual(cloudText(h).split("\n"), [
    "Newest run: 2026-08-03, receipt posted 2026-08-03. Run: https://github.com/saurabhav88/EnviousWispr/actions/runs/101",
    "The run completed. New models tested: 2.",
    "New models confirmed added to the list: 1.",
  ]);
  assert.equal(h.state.cloudRequests.length, 1);
  const url = new URL(h.state.cloudRequests[0].url);
  assert.equal(url.searchParams.get("per_page"), "100");
  assert.equal(url.searchParams.get("page"), "1");
  // No age window on the cloud read: the latest outcome is kept however old.
  assert.equal(url.searchParams.get("since"), null);
});

test("cloud: a malformed receipt line from the writer makes the section unavailable", async () => {
  const lines = {
    "impossible date": "cloud-routine-run date=2026-02-30 run=101 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "short date": "cloud-routine-run date=2026-8-01 run=101 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "run zero": "cloud-routine-run date=2026-08-03 run=0 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "run leading zero": "cloud-routine-run date=2026-08-03 run=0101 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "run not a number": "cloud-routine-run date=2026-08-03 run=abc providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "run unsafe": "cloud-routine-run date=2026-08-03 run=9999999999999999 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "count too big": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=10000 added=1 failed=0 outcome=success result=merged",
    "count leading zero": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=02 added=1 failed=0 outcome=success result=merged",
    "count negative": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=-1 failed=0 outcome=success result=merged",
    "count decimal": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=1 failed=0.5 outcome=success result=merged",
    "providers not 3": "cloud-routine-run date=2026-08-03 run=101 providers=2 candidates=2 added=1 failed=0 outcome=success result=merged",
    "unknown outcome": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=1 failed=0 outcome=ok result=merged",
    "unknown result": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=1 failed=0 outcome=success result=open",
    "field order": "cloud-routine-run run=101 date=2026-08-03 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
    "unknown field": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=1 failed=0 skipped=0 outcome=success result=merged",
    "missing field": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=1 outcome=success result=merged",
    "trailing text": "cloud-routine-run date=2026-08-03 run=101 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged extra",
    "double space": "cloud-routine-run date=2026-08-03  run=101 providers=3 candidates=2 added=1 failed=0 outcome=success result=merged",
  };
  for (const [name, line] of Object.entries(lines)) {
    const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, {}, { line })]) });
    await assert.rejects(() => h.run(CLOUD_ENV), /cloud_model_list/, name);
    assert.match(cloudText(h), /^Cloud model list figures were temporarily unavailable when this digest ran\.$/, name);
  }
});

test("cloud: the GitHub tool's footer once below the state block is still a receipt", async () => {
  // Stage 2 writes through the same GitHub tool as the Ollama routine, which
  // appends this footer (founder decision 2026-11-05, #4353).
  const f = { date: CLOUD_RECENT.slice(0, 10), run: "101", candidates: 2, added: 1, failed: 0, outcome: "success", result: "merged" };
  const tail = `\n<!-- cloud-routine-record ${JSON.stringify(cloudRecord(f))} -->` + FOOTER;
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, {}, { tail })]) });
  await h.run(CLOUD_ENV);
  assert.match(cloudText(h), /^Newest run: 2026-08-03, receipt posted 2026-08-03\./);
  assert.match(cloudText(h), /New models confirmed added to the list: 1\./);
});

test("cloud: a receipt whose state block is missing, extra or unbound is refused", async () => {
  const block = (rec) => `\n<!-- cloud-routine-record ${JSON.stringify(rec)} -->`;
  const f = { date: "2026-08-03", run: "101", candidates: 2, added: 1, failed: 0, outcome: "success", result: "merged" };
  const cases = {
    "no block": "",
    "Ollama footer instead": FOOTER,
    "footer twice": block(cloudRecord(f)) + FOOTER + FOOTER,
    "footer with no blank line": block(cloudRecord(f)) + FOOTER.slice(1),
    "lookalike footer": block(cloudRecord(f)) + "\n\n---\n_Generated by [Claude Code](https://evil.example)_",
    "text before the footer": block(cloudRecord(f)) + "\nmore" + FOOTER,
    "text after the footer": block(cloudRecord(f)) + FOOTER + "\nmore",
    "two blocks": block(cloudRecord(f)) + block(cloudRecord(f)),
    "not JSON": "\n<!-- cloud-routine-record {not json} -->",
    "JSON array": "\n<!-- cloud-routine-record [1] -->",
    "other run ID": block({ ...cloudRecord(f), runID: "102" }),
    "numeric run ID": block({ ...cloudRecord(f), runID: 101 }),
    "other repository": block({ ...cloudRecord(f), repository: "someone/else" }),
    "other run date": block({ ...cloudRecord(f), runDate: "2026-08-02" }),
    "schema 2": block({ ...cloudRecord(f), schema: 2 }),
    "text after the block": block(cloudRecord(f)) + "\nmore",
  };
  for (const [name, tail] of Object.entries(cases)) {
    const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, {}, { tail })]) });
    await assert.rejects(() => h.run(CLOUD_ENV), /cloud_model_list/, name);
    assert.match(cloudText(h), /temporarily unavailable/, name);
  }
});

test("cloud: another account, a similar login or no user is never a receipt", async () => {
  for (const login of ["cloud-routine-writer", "Cloud-Routine-Writer[bot]", "cloud-routine-writer[bot]x", "saurabhav88", null]) {
    const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, { outcome: "failure" }, { login })]) });
    await h.run(CLOUD_ENV);
    assert.equal(cloudText(h),
      "WARNING: the cloud model routine has posted no run receipt. It may have stopped or never started.", String(login));
  }
});

test("cloud: a writer comment that is not a receipt, such as a missing-run notice, is ignored", async () => {
  const notice = { user: { login: CLOUD_WRITER }, created_at: CLOUD_RECENT, body: "cloud-routine-missing date=2026-08-03 last-run=101" };
  const h = harness({ cloud: cloudPages([cloudComment("2026-07-27T08:00:00Z", { run: "100" }), notice]) });
  await h.run(CLOUD_ENV);
  assert.match(cloudText(h), /actions\/runs\/100$/m);
});

test("cloud: the newest receipt is chosen by GitHub's creation time, not the typed date", async () => {
  const h = harness({ cloud: cloudPages([
    cloudComment("2026-07-27T08:00:00Z", { run: "100", date: "2026-08-02", outcome: "failure" }),
    cloudComment("2026-08-02T08:00:00Z", { run: "102", date: "2026-07-01" }),
    cloudComment("2026-07-30T08:00:00Z", { run: "101" }),
  ]) });
  await h.run(CLOUD_ENV);
  assert.match(cloudText(h), /^Newest run: 2026-07-01, receipt posted 2026-08-02\. Run: .*\/runs\/102$/m);
  assert.doesNotMatch(cloudText(h), /WARNING/);
});

test("cloud: a recent no-change run reads as completed with nothing new", async () => {
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, { candidates: 0, added: 0, outcome: "nochange", result: "none" })]) });
  await h.run(CLOUD_ENV);
  assert.deepEqual(cloudText(h).split("\n").slice(1), [
    "The run completed and found no new models to add.",
    "Recorded proposed additions: 0; merge is not confirmed.",
  ]);
});

test("cloud: a recent partial run stays a warning and names the failed count", async () => {
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, { candidates: 3, added: 2, failed: 1, outcome: "partial" })]) });
  await h.run(CLOUD_ENV); // a warning is data, not a section failure
  const text = cloudText(h);
  assert.match(text, /^WARNING: this run was partial\. New models that failed testing: 1 of 3\.$/m);
  assert.match(text, /^New models confirmed added to the list: 2\.$/m);
  assert.doesNotMatch(text, /no recent receipt/);
});

test("cloud: a recent failed run stays a warning, never a completion", async () => {
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, { candidates: 0, added: 0, outcome: "failure", result: "none" })]) });
  await h.run(CLOUD_ENV);
  const text = cloudText(h);
  assert.match(text, /^WARNING: this run failed\.$/m);
  assert.doesNotMatch(text, /completed/);
});

test("cloud: only a merged result says models were added", async () => {
  const cases = [
    [{ added: 2, result: "merged" }, "New models confirmed added to the list: 2."],
    [{ added: 2, result: "review-blocked" }, "This run is blocked. Recorded proposed additions: 2; merge is not confirmed."],
    [{ added: 2, result: "none" }, "Recorded proposed additions: 2; merge is not confirmed."],
    [{ added: 0, result: "none" }, "Recorded proposed additions: 0; merge is not confirmed."],
  ];
  for (const [fields, expected] of cases) {
    const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, { candidates: 2, ...fields })]) });
    await h.run(CLOUD_ENV);
    const lines = cloudText(h).split("\n");
    assert.equal(lines.at(-1), expected, JSON.stringify(fields));
    if (fields.result !== "merged") assert.doesNotMatch(cloudText(h), /added to the list/);
  }
});

// No cloud line may claim nothing was added or proposed: those are claims the
// receipt cannot support (Stage 2 routine-prompt.md Step 5 and Step 2.3).
const NEGATIVE_CLAIM = /none (were|are) added|nothing (was|is) (added|proposed)|no additions|not added/i;

test("cloud: a merged PR that failed verification (review-blocked) never says nothing was added", async () => {
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT, { candidates: 2, added: 2, result: "review-blocked" })]) });
  await h.run(CLOUD_ENV);
  const text = cloudText(h);
  assert.match(text, /^This run is blocked\. Recorded proposed additions: 2; merge is not confirmed\.$/m);
  assert.doesNotMatch(text, NEGATIVE_CLAIM);
  assert.doesNotMatch(text, /confirmed added/);
});

test("cloud: a failed run with unreadable evidence and zero counts never says nothing was proposed", async () => {
  for (const result of ["none", "review-blocked"]) {
    const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT,
      { candidates: 0, added: 0, failed: 0, outcome: "failure", result })]) });
    await h.run(CLOUD_ENV);
    const text = cloudText(h);
    assert.match(text, /^WARNING: this run failed\.$/m, result);
    assert.match(text, /Recorded proposed additions: 0; merge is not confirmed\.$/m, result);
    assert.doesNotMatch(text, NEGATIVE_CLAIM, result);
  }
});

test("cloud: exactly 8 days old is recent; 8 days and a minute warns", async () => {
  const exact = harness({ cloud: cloudPages([cloudComment("2026-07-26T13:00:00Z")]) });
  await exact.run(CLOUD_ENV);
  assert.doesNotMatch(cloudText(exact), /WARNING/);
  const over = harness({ cloud: cloudPages([cloudComment("2026-07-26T12:59:00Z")]) });
  await over.run(CLOUD_ENV);
  assert.match(cloudText(over), /^WARNING: no recent receipt from the cloud model routine \(the newest is 8 days old\)\. It may have stopped\.$/m);
});

test("cloud: a stale partial or failed run shows the stale warning AND its outcome", async () => {
  for (const [outcome, warning] of [["partial", /^WARNING: this run was partial/m], ["failure", /^WARNING: this run failed\.$/m]]) {
    const h = harness({ cloud: cloudPages([cloudComment("2026-07-20T08:00:00Z", { outcome, failed: 1 })]) });
    await h.run(CLOUD_ENV);
    const text = cloudText(h);
    assert.match(text, /^WARNING: no recent receipt from the cloud model routine \(the newest is 14 days old\)/m, outcome);
    assert.match(text, warning, outcome);
  }
});

test("cloud: an old receipt edited today is still stale", async () => {
  const h = harness({ cloud: cloudPages([cloudComment("2026-07-20T08:00:00Z", {}, { updatedAt: "2026-08-03T12:00:00Z" })]) });
  await h.run(CLOUD_ENV);
  assert.match(cloudText(h), /^WARNING: no recent receipt/m);
});

test("cloud: a receipt created in the future is not accepted", async () => {
  const alone = harness({ cloud: cloudPages([cloudComment("2026-08-04T08:00:00Z")]) });
  await alone.run(CLOUD_ENV);
  assert.match(cloudText(alone), /has posted no run receipt/);
  const withOlder = harness({ cloud: cloudPages([
    cloudComment("2026-07-30T08:00:00Z", { run: "100" }),
    cloudComment("2026-08-04T08:00:00Z", { run: "101", outcome: "failure" }),
  ]) });
  await withOlder.run(CLOUD_ENV);
  assert.match(cloudText(withOlder), /actions\/runs\/100$/m);
});

test("cloud: the newest receipt beyond page one is found by reading every page", async () => {
  const filler = (i) => ({ user: { login: "someone" }, created_at: "2026-07-01T00:00:00Z", body: `note ${i}` });
  const page1 = Array.from({ length: 100 }, (_, i) => filler(i));
  page1[0] = cloudComment("2026-07-01T08:00:00Z", { run: "90", outcome: "failure" });
  const page2 = [cloudComment("2026-07-30T08:00:00Z", { run: "100" })];
  const h = harness({ cloud: cloudPages(page1, page2) });
  await h.run(CLOUD_ENV);
  assert.deepEqual(h.state.cloudRequests.map((r) => new URL(r.url).searchParams.get("page")), ["1", "2"]);
  assert.match(cloudText(h), /actions\/runs\/100$/m);
  assert.doesNotMatch(cloudText(h), /failed/);
});

test("cloud: a failed second page makes the section unavailable, never a page-one answer", async () => {
  const page1 = Array.from({ length: 100 }, () => cloudComment("2026-07-30T08:00:00Z", { run: "100" }));
  const h = harness({ cloud: (page) => (page === 1 ? ok(page1) : fail(502)) });
  await assert.rejects(() => h.run(CLOUD_ENV), /cloud_model_list: GitHub run-log comments HTTP 502/);
  assert.match(cloudText(h), /temporarily unavailable/);
  assert.doesNotMatch(cloudText(h), /runs\/100/);
});

test("cloud: a log longer than 20 full pages is refused after exactly 20 requests", async () => {
  const full = Array.from({ length: 100 }, () => ({ user: { login: "someone" }, created_at: "2026-07-01T00:00:00Z", body: "x" }));
  const h = harness({ cloud: () => ok(full) });
  await assert.rejects(() => h.run(CLOUD_ENV), /cloud_model_list: GitHub run-log comments exceeded 20 pages/);
  assert.equal(h.state.cloudRequests.length, 20);
  assert.match(cloudText(h), /temporarily unavailable/);
});

test("cloud: a malformed comment or page shape makes the section unavailable", async () => {
  const cases = {
    "not an array": () => ok({ message: "x" }),
    "comment without body": cloudPages([{ user: { login: CLOUD_WRITER }, created_at: CLOUD_RECENT }]),
    "unreadable created_at": cloudPages([{ ...cloudComment(CLOUD_RECENT), created_at: "soon" }]),
    "403": () => fail(403),
  };
  for (const [name, cloud] of Object.entries(cases)) {
    const h = harness({ cloud });
    await assert.rejects(() => h.run(CLOUD_ENV), /cloud_model_list/, name);
    assert.match(cloudText(h), /temporarily unavailable/, name);
  }
});

test("cloud: the latest known failure is kept even when older than 14 days", async () => {
  const h = harness({ cloud: cloudPages([cloudComment("2026-07-03T08:00:00Z", { outcome: "failure", result: "none", added: 0 })]) });
  await h.run(CLOUD_ENV);
  const text = cloudText(h);
  assert.match(text, /^Newest run: 2026-07-03/m);
  assert.match(text, /the newest is 31 days old/);
  assert.match(text, /^WARNING: this run failed\.$/m);
});

test("cloud: disabled configuration makes zero cloud reads and says it is not activated", async () => {
  const h = harness({ cloud: () => { throw new Error("must not be read"); } });
  await h.run(); // ENV carries the committed disabled state with empty activation values
  assert.equal(h.state.cloudRequests, undefined);
  assert.equal(cloudText(h),
    "The cloud model routine is configured as not activated, so its run log was not read. " +
      "This is not a live scheduler-state check.");
  assert.doesNotMatch(cloudText(h), /WARNING|temporarily unavailable/);
});

test("cloud: the committed wrangler.toml turns the routine on with valid activation values", async () => {
  const { readFileSync } = await import("node:fs");
  const toml = readFileSync(new URL("../wrangler.toml", import.meta.url), "utf8");
  const read = (name) => new RegExp(`^${name} = "([^"]*)"$`, "m").exec(toml)?.[1];
  // On since activation (#4353 PR 5; workers/cloud-models-routine/README.md "Activation values").
  assert.equal(read("CLOUD_MODEL_ROUTINE_ENABLED"), "true");
  assert.equal(read("CLOUD_MODEL_ROUTINE_LOG_ISSUE"), "4384");
  assert.equal(read("CLOUD_MODEL_ROUTINE_WRITER_LOGIN"), "saurabhav88");
  const vars = {
    CLOUD_MODEL_ROUTINE_LOG_ISSUE: read("CLOUD_MODEL_ROUTINE_LOG_ISSUE"),
    CLOUD_MODEL_ROUTINE_WRITER_LOGIN: read("CLOUD_MODEL_ROUTINE_WRITER_LOGIN"),
  };
  // The committed values read issue #4384.
  const on = harness({ comments: () => ok([]) });
  await on.run({ ...ENV, ...vars, CLOUD_MODEL_ROUTINE_ENABLED: read("CLOUD_MODEL_ROUTINE_ENABLED") });
  const reads = (on.state.commentUrls || []).filter((u) => new URL(u).pathname === "/repos/saurabhav88/EnviousWispr/issues/4384/comments");
  assert.equal(reads.length, 1);
  assert.doesNotMatch(cloudText(on), /temporarily unavailable|not activated/);
  // The same values with the switch off read nothing, so flipping only ENABLED disables it.
  const off = harness();
  await off.run({ ...ENV, ...vars, CLOUD_MODEL_ROUTINE_ENABLED: "false" });
  assert.equal(off.state.cloudRequests, undefined);
  assert.equal((off.state.commentUrls || []).filter((u) => new URL(u).pathname.endsWith("/issues/4384/comments")).length, 0);
});

test("cloud: a missing or inexact enabled state fails the section instead of disabling it", async () => {
  for (const value of [undefined, "", "TRUE", "1", "no"]) {
    const h = harness();
    await assert.rejects(() => h.run({ ...ENV, CLOUD_MODEL_ROUTINE_ENABLED: value }), /cloud_model_list: CLOUD_MODEL_ROUTINE_ENABLED/, String(value));
    assert.match(cloudText(h), /temporarily unavailable/);
    assert.equal(h.state.cloudRequests, undefined);
  }
});

test("cloud: enabled with a missing or invalid issue or writer fails with zero reads", async () => {
  const cases = [
    [{ CLOUD_MODEL_ROUTINE_LOG_ISSUE: "" }, /LOG_ISSUE/],
    [{ CLOUD_MODEL_ROUTINE_LOG_ISSUE: "#9001" }, /LOG_ISSUE/],
    [{ CLOUD_MODEL_ROUTINE_LOG_ISSUE: "0" }, /LOG_ISSUE/],
    [{ CLOUD_MODEL_ROUTINE_WRITER_LOGIN: "" }, /WRITER_LOGIN/],
    [{ CLOUD_MODEL_ROUTINE_WRITER_LOGIN: "bad login" }, /WRITER_LOGIN/],
    [{ CLOUD_MODEL_ROUTINE_WRITER_LOGIN: "-leading" }, /WRITER_LOGIN/],
    [{ GITHUB_REPO: "saurabhav88/EnviousWispr/../x" }, /GITHUB_REPO/],
  ];
  for (const [patch, message] of cases) {
    const h = harness();
    await assert.rejects(() => h.run({ ...CLOUD_ENV, ...patch }), message, JSON.stringify(patch));
    assert.match(cloudText(h), /temporarily unavailable/);
    assert.equal(h.state.cloudRequests, undefined, JSON.stringify(patch));
  }
});

test("cloud: a broken cloud source costs only its section, then fails the run after delivery", async () => {
  const h = harness({ cloud: () => fail(500) });
  await assert.rejects(() => h.run(CLOUD_ENV), (err) => {
    assert.match(err.message, /^weekly digest delivered with unavailable sections - cloud_model_list: GitHub run-log comments HTTP 500$/);
    return true;
  });
  assert.equal(h.state.posts.length, 1);
  const [digest] = h.state.posts;
  assert.equal(digest.embeds.length, 9);
  for (const embed of digest.embeds.filter((e) => e.title !== "Cloud model list")) {
    assert.doesNotMatch(embed.description, /temporarily unavailable/, embed.title);
  }
  assert.match(ollamaEmbed(h).description, /completed on 2026-07-27 and found nothing new/);
});

test("cloud: the Ollama section keeps its own log, author, window and request with cloud enabled", async () => {
  // An Ollama-shaped receipt by the Ollama account in the cloud log, and a
  // cloud receipt in the Ollama log, are each ignored by the other section.
  const h = harness({
    cloud: cloudPages([receipt(LAST_MONDAY)]),
    comments: () => ok([receipt(LAST_MONDAY), cloudComment(CLOUD_RECENT, {}, { login: "saurabhav88" })]),
  });
  await h.run(CLOUD_ENV);
  assert.equal(h.state.commentUrls.length, 1);
  const url = new URL(h.state.commentUrls[0]);
  assert.equal(url.pathname, "/repos/saurabhav88/EnviousWispr/issues/4215/comments");
  assert.equal(url.searchParams.get("since"), "2026-07-20T13:00:00.000Z");
  assert.equal(url.searchParams.get("per_page"), "100");
  assert.equal(url.searchParams.get("page"), null);
  assert.match(ollamaEmbed(h).description, /completed on 2026-07-27 and found nothing new/);
  assert.match(cloudText(h), /has posted no run receipt/);
});

test("cloud: the GitHub token is sent only on the run-log request", async () => {
  const h = harness({ cloud: cloudPages([cloudComment(CLOUD_RECENT)]) });
  await h.run({ ...CLOUD_ENV, GITHUB_TOKEN: "gh-test-token" });
  assert.equal(h.state.cloudRequests[0].headers.Authorization, "token gh-test-token");
  assert.equal(new URL(h.state.cloudRequests[0].url).host, "api.github.com");
});

test("cloud: record text and URLs are never printed, and the payload stays in budget", async () => {
  const hostile = {
    pr: { url: "https://evil.example/pull/1", number: 1 },
    review: { evidence: "@everyone https://evil.example " + "x".repeat(5000) },
  };
  const h = harness({ cloud: cloudPages([cloudComment("2026-06-01T08:00:00Z",
    { run: "999999999999999", candidates: 9999, added: 9999, failed: 9999, outcome: "partial", result: "review-blocked" },
    { record: hostile })]) });
  await h.run(CLOUD_ENV);
  const text = cloudText(h);
  assert.doesNotMatch(text, /evil|@everyone|pull\/4400|x{20}/);
  const urls = text.match(/https:\/\/\S+/g);
  assert.deepEqual(urls, ["https://github.com/saurabhav88/EnviousWispr/actions/runs/999999999999999"]);
  const [digest] = h.state.posts;
  const combined = digest.embeds.reduce(
    (sum, e) => sum + e.title.length + e.description.length + e.footer.text.length, 0);
  assert.ok(combined < 6000, `combined embed text ${combined} must stay under Discord's budget`);
});

test("cloud: fetch, parse and format work in isolation", async () => {
  assert.deepEqual(formatCloudModelList(null), [
    "Cloud model list", "Cloud model list figures were temporarily unavailable when this digest ran.",
  ]);
  assert.equal(parseCloudReceipt("routine-run date=2026-08-03", "saurabhav88/EnviousWispr"), null);
  const body = cloudComment(CLOUD_RECENT).body;
  assert.deepEqual(parseCloudReceipt(body, "saurabhav88/EnviousWispr"), {
    date: "2026-08-03", run: "101", candidates: 2, added: 1, failed: 0, outcome: "success", result: "merged",
  });
  assert.deepEqual(await fetchCloudModelListStatus(ENV, NOW, { fetchFn: async () => { throw new Error("no"); } }), { enabled: false });
});

// ---- Mac-only populations, and the Windows direct-install line ----------------

const MAC_ONLY = /coalesce\(properties\.app, 'enviouswispr'\) = 'enviouswispr'/;
const windowsAnswer = (installs) => ({ windows_direct: () => ok({ results: [[installs]], columns: ["installs"] }) });

test("the Mac clause reaches the app queries, the inner active-user subquery included", () => {
  const prod = productionClauseFor(["dev-a"]);
  const sql = onboardActivateSql(prod, "W");
  const inner = sql.match(/distinct_id IN \(([\s\S]*?)\)\) AS activated/)?.[1];
  assert.ok(inner, "inner subquery");
  assert.match(inner, MAC_ONLY);
  assert.match(appUsageSql(prod, "W"), MAC_ONLY);
});

test("the Windows query names the Windows direct population and never the Mac clause", async () => {
  const sql = windowsDirectSql("W");
  assert.match(sql, /event = 'dictation\.completed' AND properties\.result = 'success'/);
  assert.match(sql, /properties\.environment = 'production'/);
  assert.match(sql, /properties\.app = 'enviouswispr-windows'/);
  assert.match(sql, /properties\.packaging = 'direct'/);
  assert.doesNotMatch(sql, MAC_ONLY);
  assert.doesNotMatch(sql, BARE_PROP);
  // The same week as the Mac query, as sent.
  const h = harness();
  await h.run();
  const sent = h.state.sql.find((q) => q.includes("enviouswispr-windows"));
  assert.ok(sent.includes(resolveWeekWindow(NOW).win), sent);
});

test("the Windows line reads for 3 and for 1, and is absent for 0", async () => {
  for (const [installs, line] of [
    [3, "3 Windows direct installs dictated this week, our own test PCs included."],
    [1, "1 Windows direct install dictated this week, our own test PCs included."],
  ]) {
    const h = harness({ posthog: windowsAnswer(installs) });
    await h.run();
    const text = h.state.posts[0].embeds[3].description;
    assert.ok(text.endsWith(`Dev machines are excluded from every number above.\n${line}`), text);
  }
  const h = harness({ posthog: windowsAnswer(0) });
  await h.run();
  assert.doesNotMatch(h.state.posts[0].embeds[3].description, /Windows/);
});

test("a failed Windows query says so on its own line and the rest of the digest is sent", async () => {
  const h = harness({ posthog: { windows_direct: () => fail(503) } });
  await assert.rejects(() => h.run(), /windows_direct/);
  assert.equal(h.state.posts.length, 1);
  const text = h.state.posts[0].embeds[3].description;
  assert.match(text, /^The number of Windows direct installs that dictated was temporarily unavailable\.$/m);
  assert.match(text, /189 people used EnviousWispr this week\./);
});

test("a failed Mac dev-id lookup does not hide the Windows line", async () => {
  const h = harness({ posthog: { ...windowsAnswer(3), dev_ids: () => fail(503) } });
  await assert.rejects(() => h.run(), /dev_ids/);
  const text = h.state.posts[0].embeds[3].description;
  assert.match(text, /The number of people who used the app was temporarily unavailable\./);
  assert.ok(text.endsWith("3 Windows direct installs dictated this week, our own test PCs included."), text);
});

// ---- GitHub negative check & Homebrew Cask analytics -----------------------

test("a GitHub asset with a negative download_count degrades rather than lowering the sum", async () => {
  const h = harness({
    github: () => ok([{
      tag_name: "v1.0.0",
      assets: [
        { name: "EnviousWispr.dmg", download_count: 10 },
        { name: "EnviousWispr-1.0.0.dmg", download_count: -1 },
      ],
    }]),
  });
  await assert.rejects(() => h.run(), /unavailable sections/);
  assert.match(h.state.posts[0].embeds[2].description, /All-time GitHub download figures were temporarily unavailable/);
});

test("Homebrew genuine zero install counts still report 0, not unavailable", async () => {
  const h = harness({
    homebrew: () => ok({
      token: "enviouswispr",
      analytics: { install: { "30d": { enviouswispr: 0 }, "365d": { enviouswispr: 0 } } },
    }),
  });
  await h.run();
  const text = h.state.posts[0].embeds[2].description;
  assert.match(text, /Homebrew \(official cask, opt-in analytics\): 0 installs in the last 30 days, 0 in the last 365 days\./);
  assert.doesNotMatch(text, /Homebrew install figures were temporarily unavailable/);
});

test("Homebrew HTTP failure degrades only the Homebrew line and keeps GitHub and off-site breakdown intact", async () => {
  const h = harness({ homebrew: () => fail(502) });
  await assert.rejects(() => h.run(), /unavailable sections/);
  const text = h.state.posts[0].embeds[2].description;
  assert.match(text, /1,450 direct installer downloads/);
  assert.match(text, /Homebrew install figures were temporarily unavailable when this digest ran\./);
  assert.match(text, /GitHub README: 20/);
});

test("Homebrew malformed 200 shapes degrade rather than publishing zero or undefined", async () => {
  const malformedPayloads = [
    [],
    { token: "other-cask", analytics: { install: { "30d": { enviouswispr: 1 }, "365d": { enviouswispr: 1 } } } },
    { token: "enviouswispr", analytics: {} },
    { token: "enviouswispr", analytics: { install: { "30d": {}, "365d": { enviouswispr: 1 } } } },
    { token: "enviouswispr", analytics: { install: { "30d": { enviouswispr: "87" }, "365d": { enviouswispr: 87 } } } },
    { token: "enviouswispr", analytics: { install: { "30d": { enviouswispr: null }, "365d": { enviouswispr: 87 } } } },
    { token: "enviouswispr", analytics: { install: { "30d": { enviouswispr: 1.5 }, "365d": { enviouswispr: 87 } } } },
    { token: "enviouswispr", analytics: { install: { "30d": { enviouswispr: -1 }, "365d": { enviouswispr: 87 } } } },
  ];
  for (const payload of malformedPayloads) {
    const h = harness({ homebrew: () => ok(payload) });
    await assert.rejects(() => h.run(), /unavailable sections/);
    assert.match(h.state.posts[0].embeds[2].description, /Homebrew install figures were temporarily unavailable/);
  }
});

test("missing or invalid Homebrew configuration degrades cleanly", async () => {
  for (const badEnv of [
    { ...ENV, HOMEBREW_CASK_API_URL: "" },
    { ...ENV, HOMEBREW_CASK_API_URL: "http://formulae.brew.sh/api/cask/enviouswispr.json" },
    { ...ENV, HOMEBREW_CASK_API_URL: "https://" },
    { ...ENV, HOMEBREW_CASK_TOKEN: "" },
    { ...ENV, HOMEBREW_CASK_TOKEN: "../bad" },
  ]) {
    const h = harness();
    await assert.rejects(() => h.run(badEnv), /unavailable sections/);
    assert.match(h.state.posts[0].embeds[2].description, /Homebrew install figures were temporarily unavailable/);
  }
});
