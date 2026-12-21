// Tests for the Sentry transport (workers/shared/sentry.js) and the digest
// section policy (workers/reporting/sentry-section.js), issue #1965.
//
// They live in this package because workers/shared and workers/reporting have
// no test package of their own - the same arrangement posthog.js and discord.js
// already use, documented in workers/shared/README.md.
//
// Run: node --test (from workers/daily-report/)
import { test } from "node:test";
import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, resolve } from "node:path";

import {
  SentryQueryError,
  SentryShapeError,
  SentryDeadlineError,
  SentryNetworkError,
  discoverAggregate,
  issueList,
} from "../../shared/sentry.js";
import {
  ERROR_CATEGORIES,
  LOST,
  DEGRADED,
  SENTRY_CALLS_PER_DIGEST,
  DEFAULT_SECTION_BUDGET,
  classifyProblem,
  parseReleaseVersion,
  resolveReleaseLine,
  fetchSentrySection,
  formatSentrySection,
  formatSentryUnavailable,
  windowInstant,
} from "../../reporting/sentry-section.js";
import { DISCORD_LIMITS } from "../../shared/discord.js";

const ENV = {
  SENTRY_ORG: "envious-labs-llc",
  SENTRY_PROJECT_ID: "4511097112428544",
  SENTRY_PROJECT_SLUG: "enviouswispr",
  SENTRY_AUTH_TOKEN: "test-token",
};
const OPTS = { workerLabel: "test", sleepFn: async () => {} };
const WINDOW = {
  startISO: "2026-08-05T04:00:00",
  endISO: "2026-08-06T04:00:00",
  priorStartISO: "2026-08-04T04:00:00",
};

// ── Fake transport ──────────────────────────────────────────────────────────

/** Minimal Response stand-in. `body.cancel` is present because the real
 * transport cancels a failed body, and a double that omits it would make the
 * retry path throw for a reason production never sees. */
function response(status, payload, { headers = {} } = {}) {
  const lower = new Map(Object.entries(headers).map(([k, v]) => [k.toLowerCase(), v]));
  return {
    ok: status >= 200 && status < 300,
    status,
    headers: { get: (name) => lower.get(String(name).toLowerCase()) ?? null },
    body: { cancel: async () => {} },
    json: async () => {
      if (payload === "not-json") throw new SyntaxError("bad json");
      return payload;
    },
  };
}

/** Aggregate body carrying meta.fields, which the REAL endpoint returns on an
 * empty response too (measured 2026-08-06). A double thinner than that would
 * hide the defect the shape check exists to catch. */
function aggregate(rows, fields) {
  const names = fields ?? Object.keys(rows[0] ?? {});
  return { data: rows, meta: { fields: Object.fromEntries(names.map((f) => [f, "integer"])) } };
}

/** Records every URL requested, so a call-count assertion measures the real
 * outbound behaviour rather than a summary the code reports about itself. */
function recorder(handler) {
  const urls = [];
  return {
    urls,
    fetchFn: async (url) => {
      urls.push(url);
      return handler(url, urls.length);
    },
  };
}

const RELEASE_ROWS = [
  { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 8, "count()": 19 },
  { release: "com.enviouswispr.app@2.4.1", "count_unique(user)": 3, "count()": 12 },
  { release: "com.enviouswispr.app@2.3.1", "count_unique(user)": 2, "count()": 5 },
  { release: "com.enviouswispr.app@2.4.0", "count_unique(user)": 2, "count()": 7 },
];

function problemRow(issue, category, users, events, level = "error", errorType = []) {
  return {
    issue,
    "issue.id": 1,
    "error.type": errorType,
    "error.category": category,
    level,
    "count_unique(user)": users,
    "count()": events,
  };
}

const PROBLEM_FIELDS = ["error.type", "issue.id", "error.category", "level", "count_unique(user)", "count()"];

/** Routes each of the five calls by its query name, which is the only thing
 * that distinguishes them in the URL. */
function digestFetch({ releases = RELEASE_ROWS, problems = [], newIssues = [], people = 13, priorPeople = 12, headers = {} } = {}) {
  return recorder((url) => {
    if (url.includes("/issues/")) return response(200, newIssues);
    if (url.includes("field=release")) return response(200, aggregate(releases, ["release", "count_unique(user)", "count()"]));
    if (url.includes("field=issue")) {
      return response(200, aggregate(problems, PROBLEM_FIELDS), { headers });
    }
    // The two headline aggregates differ only by window.
    const isPrior = url.includes(encodeURIComponent(WINDOW.priorStartISO));
    return response(200, aggregate(
      [{ "count_unique(user)": isPrior ? priorPeople : people, "count()": 0 }],
      ["count_unique(user)", "count()"]
    ));
  });
}

// ── Classification completeness ─────────────────────────────────────────────

const HERE = dirname(fileURLToPath(import.meta.url));
const SWIFT_ENUM = resolve(HERE, "../../../Sources/EnviousWisprServices/SentryBreadcrumb.swift");

/** Every Swift source concatenated, so a producer search sees the whole app
 * rather than one declaration file. */
function readAllSwift(dir) {
  return readdirSync(dir, { recursive: true })
    .filter((name) => String(name).endsWith(".swift"))
    .map((name) => readFileSync(resolve(dir, String(name)), "utf8"))
    .join("\n");
}

test("every ErrorCategory in the Swift enum is classified", () => {
  const source = readFileSync(SWIFT_ENUM, "utf8");
  // Scoped to the ErrorCategory declaration: the file contains other enums, and
  // a whole-file scan would demand classifications for cases that are not
  // error categories at all.
  const start = source.indexOf("public enum ErrorCategory: String");
  assert.ok(start !== -1, "ErrorCategory declaration not found - this test's parse is broken, not the map");
  const end = source.indexOf("\n  }", start);
  assert.ok(end !== -1, "ErrorCategory declaration has no closing brace - parse is broken");
  // Parses BOTH forms Swift allows, and proves it saw every one.
  //
  // Two rounds of review went into this line. `[a-z_]+` could not match a raw
  // value containing a hyphen or a digit. Widening to `[^"]+` fixed that and
  // still missed a case with an IMPLICIT raw value - `case newCategory`, whose
  // raw value is its own name - which is legal Swift and would have been
  // invisible while the 27 lower bound still passed.
  //
  // The count check is what makes this non-vacuous: it compares what the
  // detailed pattern matched against a plain count of `case` lines, so a third
  // unparsed form fails loudly instead of silently shrinking the enum.
  const enumBody = source.slice(start, end);
  const declarations = [...enumBody.matchAll(/^\s*case\s+(\w+)(?:\s*=\s*"([^"]+)")?\s*$/gm)];
  const caseLines = enumBody.match(/^\s*case\b/gm) || [];
  assert.equal(declarations.length, caseLines.length,
    "an ErrorCategory declaration was not parsed - the parser is incomplete, not the enum");
  const raws = declarations.map(([, name, explicitRaw]) => explicitRaw ?? name);

  // POSITIVE CONTROL. A regex that silently matches nothing would make this
  // whole test vacuous and it would pass forever. 27 is the measured count on
  // 2026-08-06; a genuine addition to the app should RAISE this, and the
  // assertion below is what forces this table to be updated with it.
  assert.ok(raws.length >= 27, `expected at least 27 categories, parsed ${raws.length}`);

  const missing = raws.filter((raw) => !Object.hasOwn(ERROR_CATEGORIES, raw));
  assert.deepEqual(missing, [], `unclassified ErrorCategory values: ${missing.join(", ")}`);

  const extra = Object.keys(ERROR_CATEGORIES).filter((k) => !raws.includes(k));
  assert.deepEqual(extra, [], `classified values that no longer exist in Swift: ${extra.join(", ")}`);
});

test("every classification declares a group, a label and a delivery claim", () => {
  for (const [raw, entry] of Object.entries(ERROR_CATEGORIES)) {
    assert.ok(entry.group === LOST || entry.group === DEGRADED, `${raw}: bad group`);
    assert.equal(typeof entry.label, "string", `${raw}: missing label`);
    assert.ok(entry.label.length > 0, `${raw}: empty label`);
    assert.equal(typeof entry.deliveryProven, "boolean", `${raw}: missing deliveryProven`);
    assert.equal(typeof entry.emitted, "boolean", `${raw}: missing emitted`);
    // A degraded row asserts the user still got their text. That claim is never
    // allowed to be the conservative default.
    if (entry.group === DEGRADED) {
      assert.equal(entry.deliveryProven, true, `${raw}: degraded requires proven delivery`);
    }
  }
});

test("the unemitted categories have no producer in the app, not just a flag saying so", () => {
  // Checking the hand-written `emitted` flag alone proves nothing: adding a
  // real producer in Swift would leave the flag lying and this test green. So
  // the claim is re-derived from the source every run.
  // The WHOLE source tree, not the enum's own file. Producers live in the
  // pipeline and services modules; the declaration file merely lists the cases.
  // Scoping this to SWIFT_ENUM made every assertion below vacuous, and the
  // positive control at the bottom is what caught it.
  const source = readAllSwift(resolve(HERE, "../../../Sources"));
  for (const raw of ["availability_check_failed", "fallback_failed"]) {
    assert.equal(ERROR_CATEGORIES[raw].emitted, false, raw);
    assert.equal(ERROR_CATEGORIES[raw].group, LOST, raw);
    const swiftCase = raw.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
    const uses = source.match(new RegExp(`\\.${swiftCase}\\b`, "g")) || [];
    assert.equal(uses.length, 0, `${raw} now has a producer; reclassify it and clear emitted:false`);
  }
  // POSITIVE CONTROL for the search itself. A search that matched nothing would
  // make every assertion above vacuous and would pass forever.
  assert.ok((source.match(/\.modelLoadFailed\b/g) || []).length > 0,
    "the producer search matched nothing at all - the search is broken, not the map");
});

test("grounded-review corrections stay corrected", () => {
  // Each of these was LOST in an earlier draft and was corrected against its
  // producer. A regression here is silent in production: it just moves a row
  // between two headings the founder reads as very different things.
  assert.equal(ERROR_CATEGORIES.recovery_key_store_failed.group, DEGRADED);
  assert.equal(ERROR_CATEGORIES.hotkey_registration_failed.group, DEGRADED);
  assert.equal(ERROR_CATEGORIES.paste_failed.group, DEGRADED);
  // Conservative, because their producers disagree and no indexed field splits them.
  assert.equal(ERROR_CATEGORIES.xpc_service_error.deliveryProven, false);
  assert.equal(ERROR_CATEGORIES.model_load_wedged.deliveryProven, false);
  assert.equal(ERROR_CATEGORIES.pipeline_dispatch_failed.deliveryProven, false);
});

test("classifyProblem: unknown, blank-fatal and blank-error are three different answers", () => {
  // Two-way: a known category must NOT take the unknown path.
  assert.equal(classifyProblem({ category: "paste_failed", level: "error" }).group, DEGRADED);

  const unknown = classifyProblem({ category: "brand_new_category", level: "error" });
  assert.equal(unknown.group, LOST);
  assert.equal(unknown.label, "brand_new_category", "an unknown category must show its raw name");
  assert.equal(unknown.deliveryProven, false);

  // The measured real shape: an unhandled crash carries no category at all, and
  // `error.type` arrives as an array.
  const crash = classifyProblem({ category: "", level: "fatal", type: ["EXC_BAD_ACCESS"] });
  assert.equal(crash.group, LOST);
  assert.equal(crash.label, "app crash (EXC_BAD_ACCESS)");
  assert.equal(crash.deliveryProven, false);

  // A blank category that is NOT fatal must not be called a crash.
  const blank = classifyProblem({ category: null, level: "error" });
  assert.equal(blank.group, LOST);
  assert.notEqual(blank.label, "app crash");
});

// ── Release line ────────────────────────────────────────────────────────────

test("parseReleaseVersion refuses anything that is not a three-part version", () => {
  assert.deepEqual(parseReleaseVersion("com.enviouswispr.app@2.4.3"), [2, 4, 3]);
  assert.deepEqual(parseReleaseVersion("2.4.3"), [2, 4, 3]);
  for (const bad of ["com.enviouswispr.app@2.4", "2.4.3.1", "v2.4.3", "2.4.x", "", null, 243]) {
    assert.equal(parseReleaseVersion(bad), null, `should refuse ${String(bad)}`);
  }
});

test("resolveReleaseLine picks the minor line of the release with the most people", () => {
  const line = resolveReleaseLine(RELEASE_ROWS);
  assert.equal(line.floor, "2.4.0");
  // 2.3.1 is the only release below the line, with 2 people.
  assert.equal(line.tailPeople, 2);
});

test("resolveReleaseLine does not cliff on release day", () => {
  // 2.5.0 just shipped and almost nobody is on it. The line must stay on 2.4,
  // or the section would report near-nothing exactly when a new build most
  // needs watching.
  const line = resolveReleaseLine([
    { release: "com.enviouswispr.app@2.5.0", "count_unique(user)": 1, "count()": 1 },
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 9, "count()": 30 },
  ]);
  assert.equal(line.floor, "2.4.0");
  assert.equal(line.tailPeople, 0, "a newer release is never part of the tail");
});

test("resolveReleaseLine breaks ties toward the newer version", () => {
  const line = resolveReleaseLine([
    { release: "com.enviouswispr.app@2.3.9", "count_unique(user)": 5, "count()": 5 },
    { release: "com.enviouswispr.app@2.4.0", "count_unique(user)": 5, "count()": 5 },
  ]);
  assert.equal(line.floor, "2.4.0");
});

test("resolveReleaseLine ignores malformed releases and returns null when none are usable", () => {
  const line = resolveReleaseLine([
    { release: "garbage", "count_unique(user)": 99, "count()": 99 },
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 1, "count()": 1 },
  ]);
  assert.equal(line.floor, "2.4.0", "a malformed release must not win the ranking");
  assert.equal(resolveReleaseLine([{ release: "garbage", "count_unique(user)": 5 }]), null);
  assert.equal(resolveReleaseLine([]), null);
});

// ── Transport ───────────────────────────────────────────────────────────────

test("discoverAggregate rejects a 200 whose meta.fields is missing", async () => {
  // THE case this check exists for: zero rows is a legitimate answer, so any
  // per-row validation is skipped exactly when a malformed empty body arrives,
  // and the section would print "no errors" for an unknown truth.
  const { fetchFn } = recorder(() => response(200, { data: [] }));
  await assert.rejects(
    () => discoverAggregate(ENV, {
      queryName: "q", fields: ["count()"], requiredFields: ["count()"], statsPeriod: "24h",
    }, { ...OPTS, fetchFn }),
    SentryShapeError
  );
});

test("discoverAggregate accepts a legitimately empty result that carries meta.fields", async () => {
  // The two-way control for the test above: without it, a check that rejected
  // EVERY empty response would pass the first test while breaking quiet days.
  const { fetchFn } = recorder(() => response(200, aggregate([], ["count()"])));
  const result = await discoverAggregate(ENV, {
    queryName: "q", fields: ["count()"], requiredFields: ["count()"], statsPeriod: "24h",
  }, { ...OPTS, fetchFn });
  assert.deepEqual(result.rows, []);
  assert.equal(result.truncated, false);
});

test("discoverAggregate rejects a missing required field, a non-array data and a non-object row", async () => {
  const cases = [
    aggregate([], ["count()"]),                       // requiredFields asks for more
    { data: "nope", meta: { fields: { "count_unique(user)": "integer" } } },
    { data: [null], meta: { fields: { "count_unique(user)": "integer" } } },
  ];
  for (const payload of cases) {
    const { fetchFn } = recorder(() => response(200, payload));
    await assert.rejects(
      () => discoverAggregate(ENV, {
        queryName: "q", fields: ["count_unique(user)"], requiredFields: ["count_unique(user)"], statsPeriod: "24h",
      }, { ...OPTS, fetchFn }),
      SentryShapeError
    );
  }
});

test("discoverAggregate retries a 429 and gives up as a query error, never a zero", async () => {
  let attempts = 0;
  const { fetchFn } = recorder(() => {
    attempts += 1;
    return response(429, {});
  });
  await assert.rejects(
    () => discoverAggregate(ENV, {
      queryName: "q", fields: ["count()"], statsPeriod: "24h",
    }, { ...OPTS, fetchFn }),
    (err) => err instanceof SentryQueryError && err.status === 429
  );
  assert.equal(attempts, 2, "two attempts total, bounded by Cloudflare's 50-subrequest cap");
});

test("discoverAggregate does NOT retry a 403", async () => {
  // A 403 on the org events endpoint is a permanent scope problem, measured on
  // both worker tokens 2026-08-06. Retrying it burns the window and reports the
  // same thing three attempts later.
  let attempts = 0;
  const { fetchFn } = recorder(() => {
    attempts += 1;
    return response(403, {});
  });
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" }, { ...OPTS, fetchFn }),
    (err) => err instanceof SentryQueryError && err.status === 403
  );
  assert.equal(attempts, 1);
});

test("discoverAggregate refuses a 200 that is not JSON", async () => {
  const { fetchFn } = recorder(() => response(200, "not-json"));
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" }, { ...OPTS, fetchFn }),
    SentryShapeError
  );
});

test("discoverAggregate demands exactly one window form", async () => {
  const { fetchFn } = recorder(() => response(200, aggregate([], ["count()"])));
  for (const params of [
    { queryName: "q", fields: ["count()"] },                                             // neither
    { queryName: "q", fields: ["count()"], statsPeriod: "24h", start: "a", end: "b" },    // both
  ]) {
    await assert.rejects(() => discoverAggregate(ENV, params, { ...OPTS, fetchFn }), TypeError);
  }
});

test("discoverAggregate stops at the caller's deadline instead of sleeping past it", async () => {
  // The sleep THROWS rather than no-opping. With a no-op sleep, moving the
  // deadline check to after the sleep passes this test while burning the
  // caller's whole remaining budget in a wait that could not have helped.
  let slept = false;
  const sleepFn = async () => { slept = true; throw new Error("slept past the deadline"); };
  const { fetchFn } = recorder(() => response(429, {}));
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" },
      { ...OPTS, fetchFn, sleepFn, deadlineAt: Date.now() + 5 }),
    SentryDeadlineError
  );
  assert.equal(slept, false, "the deadline must be checked BEFORE the backoff sleep");
});

test("discoverAggregate refuses to run without configuration", async () => {
  const { fetchFn } = recorder(() => response(200, aggregate([], ["count()"])));
  for (const env of [{ ...ENV, SENTRY_AUTH_TOKEN: "" }, { ...ENV, SENTRY_ORG: "" }]) {
    await assert.rejects(
      () => discoverAggregate(env, { queryName: "q", fields: ["count()"], statsPeriod: "24h" }, { ...OPTS, fetchFn }),
      TypeError
    );
  }
});

test("discoverAggregate requires a workerLabel with no default", async () => {
  // A default would file one worker's Sentry reads under another's name.
  const { fetchFn } = recorder(() => response(200, aggregate([], ["count()"])));
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" }, { fetchFn }),
    TypeError
  );
});

test("issueList refuses a row without a shortId", async () => {
  const { fetchFn } = recorder(() => response(200, [{ firstSeen: "2026-08-06T00:00:00Z" }]));
  await assert.rejects(
    () => issueList(ENV, { queryName: "q" }, { ...OPTS, fetchFn }),
    SentryShapeError
  );
});

test("issueList suppresses the per-issue stats array it never reads", async () => {
  const { fetchFn, urls } = recorder(() => response(200, []));
  await issueList(ENV, { queryName: "q" }, { ...OPTS, fetchFn });
  assert.match(urls[0], /statsPeriod=(&|$)/, "statsPeriod must be empty to drop the stats payload");
});

// ── The section end to end ──────────────────────────────────────────────────

test("fetchSentrySection issues exactly the budgeted number of calls", async () => {
  const { fetchFn, urls } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 3, 4)] });
  await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(urls.length, SENTRY_CALLS_PER_DIGEST);
});

test("the problems query groups by exception type, never by title (#2023)", async () => {
  // The SOURCE of the #2023 split. Grouping on `title` returns one row per
  // distinct crash message, and a crash message embeds a per-event memory
  // address, so one issue arrives as many rows. The local collapse guarantees
  // the invariant downstream; this locks the query that stops it arising.
  //
  // It is also the privacy boundary: `title` is `<type>: <message>` and the
  // message half is the one place user-derived text could reach Discord. Not
  // requesting it is a stronger guarantee than discarding it correctly.
  const { fetchFn, urls } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 3, 4)] });
  await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  const problemsUrl = decodeURIComponent(urls.find((u) => u.includes("field=issue")));
  assert.ok(problemsUrl, "the problems aggregate must have been issued");
  assert.match(problemsUrl, /field=error\.type/, "the exception type is what separates two crashes");
  assert.doesNotMatch(problemsUrl, /field=title/, "requesting the title reintroduces the split and the message half");
});

test("the call count does not move with problem volume", async () => {
  // The constraint that actually matters: no path may fan out per issue. A
  // hundred problems must cost exactly what one costs.
  const many = Array.from({ length: 100 }, (_, i) => problemRow(`EW-${i}`, "paste_failed", 1, 1));
  const { fetchFn, urls } = digestFetch({ problems: many });
  await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(urls.length, SENTRY_CALLS_PER_DIGEST);
});

test("the badge marks only the genuinely-new issue", async () => {
  // The control that killed the original min(timestamp) design: a long-lived
  // issue that is ACTIVE in the window must not badge.
  const { fetchFn } = digestFetch({
    problems: [
      problemRow("EW-OLD", "paste_failed", 5, 9),
      problemRow("EW-NEW", "", 1, 4, "fatal"),
    ],
    // firstSeen INSIDE the reported window. The section re-checks the boundary
    // locally, so a fixture outside it would not badge however Sentry answered.
    newIssues: [{ shortId: "EW-NEW", firstSeen: "2026-08-05T12:07:21Z" }],
  });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(data.rows.find((r) => r.shortId === "EW-OLD").isNew, false);
  assert.equal(data.rows.find((r) => r.shortId === "EW-NEW").isNew, true);
});

test("the section scopes its problem query to the resolved release line", async () => {
  const { fetchFn, urls } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 1, 1)] });
  await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  const problemUrl = urls.find((u) => u.includes("field=issue"));
  assert.match(decodeURIComponent(problemUrl), /release\.version:>=2\.4\.0/);
});

test("total events is derived from the rows and matches their sum", async () => {
  const { fetchFn } = digestFetch({
    problems: [problemRow("EW-1", "paste_failed", 3, 19), problemRow("EW-2", "asr_failed", 2, 4)],
  });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(data.events, 23);
});

test("a non-numeric count is a defect, never a zero", async () => {
  const { fetchFn } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", "n/a", 4)] });
  await assert.rejects(() => fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn }), TypeError);
});

test("no usable release line reports a measurement failure, not good news", async () => {
  const { fetchFn } = digestFetch({ releases: [{ release: "garbage", "count_unique(user)": 4 }] });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(data.empty, true);
  assert.equal(data.reason, "no-release-line");
  const lines = formatSentrySection(data, { title: "Sentry" });
  assert.match(lines.join("\n"), /could not be matched to a release/);
  assert.doesNotMatch(lines.join("\n"), /No errors/);
});

test("every window field is required", async () => {
  const { fetchFn } = digestFetch();
  for (const key of ["startISO", "endISO", "priorStartISO"]) {
    const broken = { ...WINDOW, [key]: undefined };
    await assert.rejects(() => fetchSentrySection(ENV, broken, { ...OPTS, fetchFn }), TypeError, key);
  }
});

test("the badge window is ABSOLUTE and matches the reported window", async () => {
  // `firstSeen:-24h` is measured from NOW, and neither report runs at the
  // instant its window closes, so the relative form straddles the window in
  // both directions. Measured live: `firstSeen:-5d` returned 3 issues where the
  // equivalent absolute range returned 4.
  const { fetchFn, urls } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 1, 1)] });
  await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  const issuesUrl = new URL(urls.find((u) => u.includes("/issues/")));
  assert.equal(issuesUrl.searchParams.get("start"), WINDOW.startISO);
  assert.equal(issuesUrl.searchParams.get("end"), WINDOW.endISO);
  const query = issuesUrl.searchParams.get("query") || "";
  assert.match(query, /firstSeen:>=2026-08-05T04:00:00/);
  assert.match(query, /firstSeen:<2026-08-06T04:00:00/);
  assert.doesNotMatch(query, /firstSeen:-/, "the relative form must be gone");
});

test("an issue Sentry returns from OUTSIDE the window is still not badged", async () => {
  // The local boundary re-check. If Sentry's search semantics ever change, this
  // degrades to a MISSING badge rather than a wrong one.
  const { fetchFn } = digestFetch({
    problems: [problemRow("EW-OLD", "paste_failed", 1, 1)],
    newIssues: [{ shortId: "EW-OLD", firstSeen: "2026-07-02T00:00:00Z" }],
  });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(data.rows[0].isNew, false);
});

// ── Presentation ────────────────────────────────────────────────────────────

async function render(overrides, formatOpts = {}) {
  const { fetchFn } = digestFetch(overrides);
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  return { data, lines: formatSentrySection(data, { title: "Errors, yesterday", ...formatOpts }) };
}

test("the section groups lost from degraded and never prints a rate", async () => {
  const { lines } = await render({
    problems: [
      problemRow("EW-1", "audio_capture_stalled", 7, 19),
      problemRow("EW-2", "paste_failed", 1, 1),
    ],
  });
  const text = lines.join("\n");
  assert.match(text, /^Lost the dictation:$/m);
  assert.match(text, /^Worked, but worse:$/m);
  assert.match(text, /^  7 people: microphone capture stalled$/m);
  assert.match(text, /^  1 person: paste fell back to the clipboard$/m);
  // #2621: no rate, and no sentence about why there is no rate - the README
  // owns that. The headline is people and direction, nothing else.
  assert.doesNotMatch(text, /Impact rate|identity systems|errors across/);
  // The headline keeps its DATA SCOPE: the count covers the release line and
  // newer, and a bare count would read as the whole error population.
  assert.match(text, /^\d+ (person|people) hit an error on 2\.4\.0 or newer, /m);
  assert.doesNotMatch(text, /\d+(\.\d+)?%/, "the section must never print a percentage");
});

test("a conservative row says delivery is not proven and a proven one does not", async () => {
  const { lines } = await render({
    problems: [
      problemRow("EW-1", "xpc_service_error", 2, 2),
      problemRow("EW-2", "audio_capture_stalled", 2, 2),
    ],
  });
  const text = lines.join("\n");
  assert.match(text, /transcription helper failed, delivery not proven/);
  assert.match(text, /2 people: microphone capture stalled(\n|$)/);
});

test("the crash row reads as a crash exactly once", async () => {
  const { lines } = await render({ problems: [problemRow("EW-1", "", 1, 4, "fatal")] });
  const text = lines.join("\n");
  assert.match(text, /1 person: app crash, delivery not proven/);
  assert.equal(text.match(/delivery not proven/g).length, 1);
});

test("the people delta is stated in both directions and when flat", async () => {
  const up = await render({ problems: [problemRow("EW-1", "asr_failed", 1, 1)], people: 13, priorPeople: 12 });
  assert.match(up.lines.join("\n"), /^13 people hit an error on 2\.4\.0 or newer, up from 12\.$/m);

  const down = await render({ problems: [problemRow("EW-1", "asr_failed", 1, 1)], people: 10, priorPeople: 12 });
  assert.match(down.lines.join("\n"), /^10 people hit an error on 2\.4\.0 or newer, down from 12\.$/m);

  const flat = await render({ problems: [problemRow("EW-1", "asr_failed", 1, 1)], people: 12, priorPeople: 12 });
  assert.match(flat.lines.join("\n"), /^12 people hit an error on 2\.4\.0 or newer, the same as last time\.$/m);
});

test("the old-build tail is reported as an upper bound", async () => {
  const { lines } = await render({ problems: [problemRow("EW-1", "asr_failed", 1, 1)] });
  // Non-additive per-release counts, so it must not claim a distinct-person count.
  assert.match(lines.join("\n"), /^Up to 2 people hit an error on builds older than 2\.4\.0\.$/m);
});

test("a truncated release page drops the upper-bound claim it can no longer support", async () => {
  // A FULL PAGE, not a synthetic Link header: `hasMorePages` treats 100 rows as
  // "there may be more" on its own, so this exercises the real rule rather than
  // a fixture's idea of it.
  //
  // The winner stays 2.4.3 at 8 people; the other 99 are older, low-count rows
  // of exactly the kind a cut-off page would drop.
  const releases = [
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 8, "count()": 19 },
    ...Array.from({ length: 99 }, (_, i) => ({
      release: `com.enviouswispr.app@1.${i}.0`,
      "count_unique(user)": 1,
      "count()": 1,
    })),
  ];
  const { data, lines } = await render({
    releases,
    problems: [problemRow("EW-1", "asr_failed", 1, 1)],
  });
  const text = lines.join("\n");

  assert.equal(data.releasesTruncated, true);
  // NEITHER bound holds, so no number is printed at all. The sum overstates
  // (non-additive people) and the cut page understates, so "at least N" is
  // exactly as unsupported as "up to N" - swapping them only changes which
  // direction the sentence is wrong in.
  assert.match(text, /release list hit its 100-row limit, so people on builds older than 2\.4\.0 could not be counted/);
  assert.doesNotMatch(text, /up to \d+ (person|people) on builds older than/);
  assert.doesNotMatch(text, /at least \d+ (person|people) on builds older than/);

  // The FLOOR survives truncation and the tail does not — the reason one flag
  // cannot serve both. The query sorts by -count_unique(user), so the winner is
  // on the first page by construction.
  assert.equal(data.floor, "2.4.0");

  // Two-way: the problem list has its OWN truncation axis and this must not
  // have set it, or the section would claim a limit that did not happen.
  assert.equal(data.truncated, false);
});

test("a truncated page discloses even when the visible old-build subtotal is zero", async () => {
  // The case that most needs saying, and the one a `tailPeople > 0` guard hides:
  // every returned row is AT OR ABOVE the floor, so the tail sums to zero while
  // the page was still cut off. Silence here is indistinguishable from "nobody
  // is on an old build", which is the one conclusion this section must never
  // let a reader draw by accident.
  const releases = [
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 8, "count()": 19 },
    ...Array.from({ length: 99 }, (_, i) => ({
      release: `com.enviouswispr.app@2.4.${i + 4}`,
      "count_unique(user)": 1,
      "count()": 1,
    })),
  ];
  const { data, lines } = await render({
    releases,
    problems: [problemRow("EW-1", "asr_failed", 1, 1)],
  });

  assert.equal(data.releasesTruncated, true);
  assert.equal(data.tailPeople, 0, "nothing below the floor was returned");
  assert.match(lines.join("\n"), /could not be counted/, "silence would read as an all-clear");
});

test("an untruncated release page keeps the upper-bound wording", async () => {
  // The control for the test above. Without it, an implementation that always
  // printed the partial-list sentence would pass.
  const { data, lines } = await render({ problems: [problemRow("EW-1", "asr_failed", 1, 1)] });
  assert.equal(data.releasesTruncated, false);
  assert.doesNotMatch(lines.join("\n"), /partial release list/);
});

test("zero problems renders an explicit good-news line", async () => {
  const { data, lines } = await render({ problems: [] });
  assert.equal(data.empty, true);
  assert.equal(lines.length, 2);
  assert.match(lines[1], /No errors were recorded on current versions/);
});

test("unavailable copy says nothing was measured and leaks nothing technical", () => {
  const lines = formatSentryUnavailable("Errors, yesterday");
  assert.equal(lines.length, 2);
  assert.match(lines[1], /not a report of zero/);
  for (const line of lines) {
    assert.doesNotMatch(line, /http|token|401|403|sentry\.io/i);
  }
});

test("a formatter without a title is refused rather than silently untitled", () => {
  assert.throws(() => formatSentrySection({ empty: true }, {}), TypeError);
  assert.throws(() => formatSentryUnavailable(""), TypeError);
});

test("an over-budget section discloses what it omitted instead of truncating silently", async () => {
  const many = Array.from({ length: 60 }, (_, i) => problemRow(`EW-${i}`, "audio_capture_stalled", 2, 2));
  const { lines } = await render({ problems: many });
  const text = lines.join("\n");
  assert.match(text, /more problems are not listed here\. People affected by them are in the total above\./);
  // STRICT. A "near its budget" tolerance is what let a real 24-character
  // overrun pass: the disclosure line was appended after the budget was already
  // spent. The budget governs the DESCRIPTION, so the title is excluded.
  const description = lines.slice(1).join("\n");
  assert.ok(description.length <= DEFAULT_SECTION_BUDGET,
    `description ${description.length} exceeds the ${DEFAULT_SECTION_BUDGET} budget`);
});

test("a full page of problems is disclosed as a limited breakdown", async () => {
  const many = Array.from({ length: 100 }, (_, i) => problemRow(`EW-${i}`, "asr_failed", 1, 1));
  const { lines } = await render({ problems: many });
  const text = lines.join("\n");
  assert.match(text, /more problems may exist/);
  // The people total is bounded differently from the list: it comes from an
  // ungrouped aggregate that is never paginated, while the list can be cut
  // short by the page and again by the Discord budget. Since #2621 the page
  // prints no error or problem count, so the line claims only that split.
  assert.match(text, /People affected by all of them are in the total above; the list above is incomplete\./);
  assert.doesNotMatch(text, /errors across|or more problems/, "no count is asserted");
});

test("a truncated page never claims more problems than it can count (#2023)", async () => {
  // Codex review r1, P2. A full 100-ROW page can carry fewer than 100 unique
  // issues once rows collapse, and the old wording hardcoded 100 - so the
  // section would have asserted a number nobody measured, in the one sentence
  // the founder reads first.
  const many = Array.from({ length: 100 }, (_, i) =>
    problemRow(`EW-${i % 40}`, "asr_failed", 1, 1));
  const { data, lines } = await render({ problems: many });
  const text = lines.join("\n");

  assert.equal(data.rows.length, 40, "100 rows over 40 issues must collapse to 40 problems");
  assert.equal(data.truncated, true, "a full page is still treated as possibly incomplete");
  // #2621: no problem count reaches the page at all, so nothing can assert a
  // number nobody measured. The truncation is still disclosed.
  assert.doesNotMatch(text, /\d+ or more problems|largest 100/);
  assert.match(text, /more problems may exist/);
  // The people total is unaffected by truncation and must keep saying so.
  assert.match(text, /People affected by all of them are in the total above/);
});

test("a full page issues no second Sentry request", async () => {
  const many = Array.from({ length: 100 }, (_, i) => problemRow(`EW-${i}`, "asr_failed", 1, 1));
  const { fetchFn, urls } = digestFetch({ problems: many, headers: { link: 'rel="next"; results="true"' } });
  await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(urls.length, SENTRY_CALLS_PER_DIGEST, "pagination must never buy another page");
});

test("the worst realistic section still fits Discord's per-embed limits", async () => {
  // Maximum-length labels, both groups populated, badges on, tail line present.
  const many = Array.from({ length: 100 }, (_, i) =>
    problemRow(`EW-${i}`, i % 2 ? "a_very_long_unknown_category_name_that_renders_raw" : "paste_failed", 999, 9999));
  const { fetchFn } = digestFetch({
    problems: many,
    newIssues: many.map((_, i) => ({ shortId: `EW-${i}`, firstSeen: "2026-08-06T00:00:00Z" })),
    people: 99999,
    priorPeople: 1,
  });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  const lines = formatSentrySection(data, { title: "Errors, last 7 days" });
  const [title, ...body] = lines;
  assert.ok(title.length <= DISCORD_LIMITS.embedTitle);
  assert.ok(body.join("\n").length <= DISCORD_LIMITS.embedDescription);
  // And well inside the shared 6000 budget, so it cannot crowd out the other
  // sections and take the whole report down with it.
  assert.ok(body.join("\n").length <= DEFAULT_SECTION_BUDGET);
});

test("a crash label carries the exception type and never the message", () => {
  // Two different crashes must not render as two identical rows. A live smoke
  // run printed exactly that before the type was included.
  const a = classifyProblem({ category: "", level: "fatal", type: ["EXC_BAD_ACCESS"] });
  const b = classifyProblem({ category: "", level: "fatal", type: ["NSInternalInconsistencyException"] });
  assert.notEqual(a.label, b.label);
  assert.equal(b.label, "app crash (NSInternalInconsistencyException)");

  // An exception CHAIN takes the first entry and ignores the rest.
  assert.equal(
    classifyProblem({ category: "", level: "fatal", type: ["EXC_BAD_ACCESS", "SecondaryError"] }).label,
    "app crash (EXC_BAD_ACCESS)");

  // Any shape this code does not recognise falls back to the plain label rather
  // than printing something unexamined. `title`-shaped values are in the list
  // because #2023 changed the field this reads: if a future edit points it back
  // at `title`, the message half must still not reach Discord.
  for (const type of [
    undefined, null, "", [], [null], [""], {},
    ["Type With Spaces"], [`${"A".repeat(60)}`], ["<script>"],
    "EXC_BAD_ACCESS:  timed out after  >", ["EXC_BAD_ACCESS:  timed out after  >"],
  ]) {
    const label = classifyProblem({ category: "", level: "fatal", type }).label;
    assert.ok(label === "app crash" || /^app crash \([A-Za-z_][A-Za-z0-9_.]*\)$/.test(label),
      `unexpected crash label for ${JSON.stringify(type)}: ${label}`);
    assert.doesNotMatch(label, /timed out/);
  }
});

test("one Sentry issue is one problem even when it returns several rows (#2023)", async () => {
  // The real shape: ENVIOUSWISPR-4B returned eight rows for one issue, one user
  // and nine events, because the crash message embeds a per-event address.
  // Every row rendered the same sentence and counted as its own problem.
  const { data, lines } = await render({
    problems: [
      problemRow("EW-2C", "audio_capture_stalled", 5, 9),
      problemRow("EW-4B", "", 1, 2, "fatal", ["EXC_BAD_ACCESS"]),
      problemRow("EW-4B", "", 1, 3, "fatal", ["EXC_BAD_ACCESS"]),
      problemRow("EW-4B", "", 1, 4, "fatal", ["EXC_BAD_ACCESS"]),
    ],
  });

  assert.equal(data.rows.length, 2, "three rows of one issue must collapse to one problem");
  const crash = data.rows.find((r) => r.shortId === "EW-4B");
  assert.equal(crash.events, 9, "events ARE additive across an issue's rows");
  assert.equal(crash.people, 1, "people are NOT additive: one person must not become three");
  // The derived event total still reconciles with the ungrouped aggregate.
  assert.equal(data.events, 18);

  // Exactly one rendered line for that issue, not three.
  const crashLines = lines.filter((l) => l.includes("app crash"));
  assert.equal(crashLines.length, 1, `expected one crash line, got ${JSON.stringify(crashLines)}`);
  assert.match(lines.join("\n"), /1 person: app crash \(EXC_BAD_ACCESS\)/);
});

test("a merged people count says it is a lower bound, an unmerged one does not", async () => {
  // Codex review r2. `Math.max` across a collapse understates whenever two rows
  // carry disjoint users, and neither max nor sum can recover the real union
  // from grouped counts — so a merged row must not print its number as exact.
  const { lines } = await render({
    problems: [
      problemRow("EW-4B", "", 2, 2, "fatal", ["EXC_BAD_ACCESS"]),
      problemRow("EW-4B", "", 3, 3, "fatal", ["EXC_BAD_ACCESS"]),
      problemRow("EW-2C", "audio_capture_stalled", 5, 9),
    ],
  });
  const text = lines.join("\n");

  assert.match(text, /at least 3 people: app crash \(EXC_BAD_ACCESS\)/);
  // The two-way control. Without it, a hedge applied to EVERY row would pass the
  // assertion above while quietly making every exact figure look uncertain.
  assert.match(text, /\n {2}5 people: microphone capture stalled/);
  assert.doesNotMatch(text, /at least 5 people/);
});

test("rows that could not be identified are never fused together (#2023)", async () => {
  // A missing shortId is not a group key. Merging on it would put unrelated
  // problems under one heading. BLANK strings count as missing: `""` is a
  // string, so a bare type check would make it a valid key and fuse every
  // malformed row into one problem (Codex review r3).
  const { data } = await render({
    problems: [
      { ...problemRow("EW-2C", "audio_capture_stalled", 5, 9), issue: null },
      { ...problemRow("EW-24", "paste_failed", 3, 4), issue: "" },
      { ...problemRow("EW-29", "xpc_service_error", 2, 2), issue: "   " },
      { ...problemRow("EW-32", "polish_provider_failed", 1, 1), issue: undefined },
    ],
  });
  assert.equal(data.rows.length, 4, "unidentifiable rows must stay separate");
  assert.deepEqual(data.rows.map((r) => r.shortId), [null, null, null, null]);
});

test("a collapse reconciles classification conservatively, never by sort order", async () => {
  // Codex review r3. An earlier comment claimed category/level/type are constant
  // within an issue; they are not — `level` is per-event. Keeping the first
  // row's classification would file fatal events under a degraded label and add
  // their events to it, understating severity in the list the founder acts on.
  const { data, lines } = await render({
    problems: [
      // Sorted first: more people, DEGRADED, delivery proven.
      problemRow("EW-9", "paste_failed", 5, 5),
      // Same issue, fatal: LOST, delivery NOT proven.
      problemRow("EW-9", "", 1, 1, "fatal", ["EXC_BAD_ACCESS"]),
    ],
  });

  assert.equal(data.rows.length, 1);
  const merged = data.rows[0];
  assert.equal(merged.group, LOST, "lost must win over degraded");
  assert.equal(merged.deliveryProven, false, "an unproven row makes the merge unproven");
  assert.equal(merged.events, 6, "events from both rows are still counted");
  assert.match(lines.join("\n"), /delivery not proven/);

  // THE LABEL MUST MOVE WITH THE GROUP. Keeping the degraded label would render
  // "paste fell back to the clipboard" — a sentence meaning the text survived —
  // under "LOST THE DICTATION" (Codex review r4).
  assert.equal(merged.label, "app crash (EXC_BAD_ACCESS)");
  const text = lines.join("\n");
  assert.doesNotMatch(text, /paste fell back to the clipboard/,
    "a degraded label must not survive into a lost row");

  // AND THE DISPLACED LABEL MUST STILL BE DISCLOSED. This assertion is the one
  // that was missing: an earlier version replaced the label before comparing
  // them, so the paste row was swallowed with no trace, and this test passed
  // anyway because it only checked that the old label was GONE (cloud review r2).
  assert.match(text, /app crash \(EXC_BAD_ACCESS\) and 1 other failure on the same issue/);
  assert.equal(merged.mergedLabels.size, 2);
});

test("a merge of two same-severity labels discloses what it does not name", async () => {
  // Cloud review r1, P2. Moving the label with the GROUP fixes the cross-severity
  // contradiction, but two `lost` rows with different labels still merge, and the
  // retained label would silently describe the other row's events too.
  const { data, lines } = await render({
    problems: [
      problemRow("EW-7", "asr_failed", 4, 4),
      problemRow("EW-7", "", 1, 6, "fatal", ["EXC_BAD_ACCESS"]),
    ],
  });

  assert.equal(data.rows.length, 1);
  assert.equal(data.rows[0].events, 10, "both rows' events are counted");
  // Named for the largest contributor, and honest that it covers more.
  assert.match(lines.join("\n"),
    /transcription failed and 1 other failure on the same issue/);
});

test("a merge of identical labels claims no hidden failures", async () => {
  // The two-way control. Without it, a disclosure appended to every merge would
  // pass the test above while adding a phantom "other failure" to the ordinary
  // duplicate-row collapse this issue was filed for.
  const { lines } = await render({
    problems: [
      problemRow("EW-4B", "", 1, 2, "fatal", ["EXC_BAD_ACCESS"]),
      problemRow("EW-4B", "", 1, 3, "fatal", ["EXC_BAD_ACCESS"]),
    ],
  });
  assert.doesNotMatch(lines.join("\n"), /other failure/);
});

test("a cut page marks every displayed row as partial (#2023)", async () => {
  // Codex review r4. Sentry sorts by affected users, so two rows of ONE issue
  // can straddle the 100-row boundary. The visible half would otherwise render
  // as a complete, exact figure while users and events sit on an unfetched page.
  const many = Array.from({ length: 100 }, (_, i) => problemRow(`EW-${i}`, "asr_failed", 2, 2));
  const { data, lines } = await render({ problems: many });

  assert.equal(data.truncated, true);
  assert.ok(data.rows.every((r) => r.peopleIsLowerBound),
    "every row on a cut page is potentially missing counts from the next page");
  assert.match(lines.join("\n"), /at least 2 people/);
});

test("an uncut page leaves exact rows unhedged (#2023)", async () => {
  // The two-way control for the rule above. Without it, hedging everything would
  // pass that test while making every ordinary exact figure read as uncertain —
  // and the ordinary day is every day the fleet has produced so far.
  const { data, lines } = await render({
    problems: [problemRow("EW-2C", "audio_capture_stalled", 5, 9)],
  });

  assert.equal(data.truncated, false);
  assert.ok(data.rows.every((r) => !r.peopleIsLowerBound));
  assert.doesNotMatch(lines.join("\n"), /at least/);
});

test("a collapse of uniformly degraded rows stays degraded", async () => {
  // The two-way control for the reconciliation above. Without it, a rule that
  // forced LOST on every merge would pass the previous test while quietly
  // reclassifying every merged problem as a lost dictation.
  const { data } = await render({
    problems: [
      problemRow("EW-24", "paste_failed", 5, 5),
      problemRow("EW-24", "paste_failed", 2, 2),
    ],
  });
  assert.equal(data.rows.length, 1);
  assert.equal(data.rows[0].group, DEGRADED);
  assert.equal(data.rows[0].deliveryProven, true);
});

test("two problems that would render identically are separated by their issue id", async () => {
  // The live-smoke defect: two distinct NSInternalInconsistencyException
  // fingerprints, one person each, rendering as two identical lines.
  const { lines } = await render({
    problems: [
      problemRow("EW-34", "", 1, 4, "fatal"),
      problemRow("EW-3V", "", 1, 1, "fatal"),
      problemRow("EW-2C", "audio_capture_stalled", 5, 9),
    ],
  });
  const text = lines.join("\n");
  // These fixtures carry no exception type, so both land on the bare "app
  // crash" label and the issue id is the ONLY thing separating them.
  assert.match(text, /1 person: app crash EW-34, delivery not proven/);
  assert.match(text, /1 person: app crash EW-3V, delivery not proven/);
  // The row that does NOT collide keeps its clean label, so the id is a
  // targeted disambiguation rather than noise on every line.
  assert.match(text, /5 people: microphone capture stalled(\n|$)/);
});

test("a collision straddling the two groups is still disambiguated", () => {
  // Applied before the groups split, because a per-group pass cannot see a
  // collision whose halves land under different headings. Contrived, since a
  // label maps to one group today, but the pass must not depend on that.
  const data = {
    empty: false, floor: "2.4.0", tailPeople: 0, people: 2, priorPeople: 2, events: 2, truncated: false,
    rows: [
      { shortId: "EW-A", people: 1, events: 1, group: LOST, label: "same thing", deliveryProven: true, isNew: false },
      { shortId: "EW-B", people: 1, events: 1, group: DEGRADED, label: "same thing", deliveryProven: true, isNew: false },
    ],
  };
  const text = formatSentrySection(data, { title: "Sentry" }).join("\n");
  assert.match(text, /same thing EW-A/);
  assert.match(text, /same thing EW-B/);
});

test("the description never exceeds its budget, at any problem count", async () => {
  // Swept rather than spot-checked: the overrun appeared only at counts where
  // the rows filled the budget exactly and the disclosure line then pushed past
  // it, which a single fixture size can miss entirely.
  for (const n of [1, 2, 3, 5, 8, 13, 21, 34, 40, 45, 50, 55, 60, 80, 100]) {
    const problems = Array.from({ length: n }, (_, i) =>
      problemRow(`EW-${i}`, i % 3 === 0 ? "audio_capture_stalled" : "paste_failed", 2, 2));
    const { lines } = await render({ problems });
    const description = lines.slice(1).join("\n");
    assert.ok(description.length <= DEFAULT_SECTION_BUDGET,
      `${n} problems produced a ${description.length}-character description`);
    assert.ok(description.length <= DISCORD_LIMITS.embedDescription);
  }
});

test("rows that share an issue id, or have none, are still told apart", () => {
  // The issue id is the meaningful separator, and it is NOT always sufficient.
  // Two rows with the same id and two with no id both rendered as identical
  // lines under the first version of this pass.
  const row = (shortId, label, group = LOST) =>
    ({ shortId, people: 1, events: 1, group, label, deliveryProven: true, isNew: false });
  const data = {
    empty: false, floor: "2.4.0", tailPeople: 0, people: 2, priorPeople: 1, events: 4, truncated: false,
    rows: [row("EW-X", "same"), row("EW-X", "same"), row(null, "none", DEGRADED), row(null, "none", DEGRADED)],
  };
  const body = formatSentrySection(data, { title: "Sentry" }).slice(1);
  const rendered = body.filter((l) => l.startsWith("  1 person"));
  assert.equal(rendered.length, 4, "all four rows render");
  assert.equal(new Set(rendered).size, 4, `four rows must render as four distinct lines, got ${JSON.stringify(rendered)}`);
});

test("a count that is not a non-negative integer is refused, never coerced", async () => {
  // Number() is far too permissive to validate with: null, "", false and []
  // are all 0, and ["7"] is 7. A single-element array reading as a person
  // count is the dangerous one, because it is silent and plausible.
  for (const bad of [null, "", false, [], ["7"], "  ", 1.5, -1, "3", {}]) {
    const { fetchFn } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", bad, 4)] });
    await assert.rejects(() => fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn }), TypeError,
      `people count ${JSON.stringify(bad)} must be refused`);
  }
  // Two-way: a genuine zero is a real answer and must NOT be refused.
  const { fetchFn } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 0, 0)] });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(data.rows[0].people, 0);
});

test("a release row with a junk user count cannot win the release-line ranking", () => {
  // Number(["7"]) is 7, so an array once out-ranked a real release.
  const line = resolveReleaseLine([
    { release: "com.enviouswispr.app@2.2.0", "count_unique(user)": ["99"] },
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 1 },
  ]);
  assert.equal(line.floor, "2.4.0");
  assert.equal(line.tailPeople, 0, "and cannot contribute to the tail either");
});

// ── Privacy, retries and shapes the reviewer found untested ─────────────────

test("a raw network error never carries its message across the privacy boundary", async () => {
  // Both digest workers put `err.message` into their HTTP trigger response, and
  // the weekly one also records it in its failure summary. A fetch or runtime
  // error carrying a URL fragment would escape there, and the URL is the one
  // part of a Sentry request that contains search terms.
  const leaked = "https://us.sentry.io/api/0/x?query=release:secret-thing token=abcd1234";
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" },
      { ...OPTS, fetchFn: async () => { throw new Error(leaked); } }),
    (err) =>
      err instanceof SentryNetworkError &&
      !err.message.includes("sentry.io") &&
      !err.message.includes("secret-thing") &&
      !err.message.includes("abcd1234")
  );
});

test("a retry that then succeeds returns the real answer", async () => {
  // The retry path was only ever tested to exhaustion, so a bug that dropped a
  // successful second attempt would not have shown up.
  let attempt = 0;
  const { fetchFn } = recorder(() => {
    attempt += 1;
    return attempt === 1 ? response(503, {}) : response(200, aggregate([{ "count()": 7 }], ["count()"]));
  });
  const result = await discoverAggregate(ENV, {
    queryName: "q", fields: ["count()"], requiredFields: ["count()"], statsPeriod: "24h",
  }, { ...OPTS, fetchFn });
  assert.equal(attempt, 2);
  assert.deepEqual(result.rows, [{ "count()": 7 }]);
});

test("issueList refuses a non-array body and an unusable firstSeen", async () => {
  for (const body of [{ issues: [] }, "nope", null, [{ shortId: "EW-1" }], [{ shortId: "EW-1", firstSeen: "soon" }]]) {
    const { fetchFn } = recorder(() => response(200, body));
    await assert.rejects(
      () => issueList(ENV, { queryName: "q" }, { ...OPTS, fetchFn }),
      SentryShapeError,
      `body ${JSON.stringify(body)} must be refused`
    );
  }
});

test("issueList demands start and end together, never one alone", async () => {
  const { fetchFn } = recorder(() => response(200, []));
  for (const params of [
    { queryName: "q", start: "2026-08-05T00:00:00" },
    { queryName: "q", end: "2026-08-06T00:00:00" },
  ]) {
    await assert.rejects(() => issueList(ENV, params, { ...OPTS, fetchFn }), TypeError);
  }
});

test("an unusable release line stops after the two stage-one calls", async () => {
  // The remaining three cannot be scoped honestly, and an unscoped answer would
  // silently re-admit every fixed bug on every old build.
  const { fetchFn, urls } = digestFetch({ releases: [{ release: "garbage", "count_unique(user)": 4 }] });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  assert.equal(data.empty, true);
  assert.equal(urls.length, 2, "stage two must not run without a resolved floor");
});

test("a truncated page never claims the people total includes the omitted rows", async () => {
  // `events` is summed from the returned rows, so on a truncated page it
  // EXCLUDES everything past the first hundred. Since #2621 no error count is
  // printed, so the only claim left to get wrong is the omission notice's
  // "includes them", which must not appear when the page was cut.
  const many = Array.from({ length: 100 }, (_, i) => problemRow(`EW-${i}`, "asr_failed", 1, 1));
  const { lines } = await render({ problems: many });
  const text = lines.join("\n");
  assert.doesNotMatch(text, /People affected by them are in the total above/);
  assert.match(text, /People affected by all of them are in the total above/);
});

test("an untruncated section still says the people total includes the omitted rows", async () => {
  // Two-way control: the qualifier above must apply ONLY when truncated, or the
  // section would hedge a number it knows exactly.
  const many = Array.from({ length: 60 }, (_, i) => problemRow(`EW-${i}`, "asr_failed", 1, 1));
  const { lines } = await render({ problems: many });
  const text = lines.join("\n");
  assert.match(text, /People affected by them are in the total above/);
  assert.doesNotMatch(text, /at least/);
});

// A test asserting only `DISCORD_LIMITS.embedDescription === 4096` used to sit
// here. It claimed to stop the section's own copy of that number drifting from
// the transport's, and did nothing of the sort: it never read the section's
// cap at all, so it would pass while the two diverged. The 300-row test below
// is what actually proves the cap holds.

test("a budget that is not a positive safe integer is refused, never obeyed", async () => {
  // NaN makes every `> budget` comparison FALSE, so it disabled every check
  // silently: review rendered a 21,824-character description that way.
  const { fetchFn } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 1, 1)] });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  for (const bad of [Number.NaN, Infinity, -1, 0, 1.5, "1200", null]) {
    assert.throws(() => formatSentrySection(data, { title: "Sentry", budget: bad }), TypeError,
      `budget ${String(bad)} must be refused`);
  }
});

// ── Gaps a mutation sweep found, each with the mutation it now kills ────────

test("window instants are read as UTC, whatever the machine's timezone", () => {
  // Tested on the HELPER, not through the section: a boundary fixture driven
  // end to end passes trivially on a UTC runner and can only fail on a
  // developer's machine, which is the wrong way round. Sentry reads these
  // strings as UTC; Date.parse without a zone reads them as LOCAL time.
  assert.equal(windowInstant("2026-08-05T04:00:00"), Date.UTC(2026, 7, 5, 4, 0, 0));
  assert.equal(windowInstant("2026-01-01T00:00:00"), Date.UTC(2026, 0, 1, 0, 0, 0));
  assert.throws(() => windowInstant("not a date"), TypeError);
});

test("a release component too large to be exact is refused, not ordered", () => {
  // Past 2^53 a component loses precision and compares equal to its
  // neighbours, so the ordering would be arbitrary rather than merely odd.
  assert.equal(parseReleaseVersion("app@9007199254740993.0.0"), null);
  assert.equal(parseReleaseVersion("app@1.99999999999999999.0"), null);
  // Two-way: an ordinary large-but-exact version still parses.
  assert.deepEqual(parseReleaseVersion("app@2.40.100"), [2, 40, 100]);

  // And such a release cannot win the ranking or join the tail.
  const line = resolveReleaseLine([
    { release: "app@9007199254740993.0.0", "count_unique(user)": 99 },
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": 1 },
  ]);
  assert.equal(line.floor, "2.4.0");
  assert.equal(line.tailPeople, 0);
});

test("a generous caller cannot push the description past Discord's own limit", async () => {
  // The cap only bites when there is enough content to exceed 4096, so this
  // renders enough rows to get there. An uncapped budget would be obeyed and
  // the whole payload refused at delivery.
  const many = Array.from({ length: 300 }, (_, i) =>
    problemRow(`EW-${i}`, `a_long_category_name_number_${i}_${"x".repeat(30)}`, 3, 3));
  const { fetchFn } = digestFetch({ problems: many });
  const data = await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
  const description = formatSentrySection(data, { title: "Sentry", budget: 99999 }).slice(1).join("\n");
  assert.ok(description.length > DEFAULT_SECTION_BUDGET, "the fixture must actually exceed the default budget");
  assert.ok(description.length <= DISCORD_LIMITS.embedDescription,
    `description ${description.length} exceeds Discord's ${DISCORD_LIMITS.embedDescription} limit`);
});

test("the prior aggregate ends exactly where the reported window begins", () => {
  // Asserted against the REAL request rather than by restating the window
  // object back to itself. The version this replaces assigned the value it then
  // compared, so it could not fail for any input.
  return (async () => {
    const { fetchFn, urls } = digestFetch({ problems: [problemRow("EW-1", "paste_failed", 1, 1)] });
    await fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn });
    const parsed = urls.map((u) => new URL(u));
    const prior = parsed.find((u) => u.searchParams.get("start") === WINDOW.priorStartISO);
    assert.ok(prior, "no request was made over the prior window");
    assert.equal(prior.searchParams.get("end"), WINDOW.startISO,
      "the prior window must end where the reported one starts");
    // And the reported window is the one everything else measures.
    const current = parsed.filter((u) => u.searchParams.get("start") === WINDOW.startISO);
    assert.ok(current.length >= 2, "the reported window is used by more than one call");
    for (const u of current) assert.equal(u.searchParams.get("end"), WINDOW.endISO);
    // Sentry 410s an events request without a dataset (#5564); the issues endpoint takes none.
    for (const u of parsed) {
      assert.equal(u.searchParams.get("dataset"), u.pathname.endsWith("/events/") ? "errors" : null);
    }
  })();
});

test("an incomplete badge set is disclosed rather than left silent", async () => {
  // A full page of genuinely-new issues means some NEW marks are missing, and
  // an absent badge is indistinguishable from a problem that is not new.
  // Disclosed rather than thrown: reaching 100 new issues in one window means a
  // catastrophic release, which is exactly when the ranked list is most worth
  // reading.
  const newIssues = Array.from({ length: 100 }, (_, i) => ({
    shortId: `EW-${i}`, firstSeen: "2026-08-05T12:00:00Z",
  }));
  const { lines } = await render({ problems: [problemRow("EW-1", "paste_failed", 1, 1)], newIssues });
  assert.match(lines.join("\n"), /the NEW marks below may not be complete/);
});

test("a normal badge set says nothing about completeness", async () => {
  // Two-way control: the disclosure must appear ONLY when the page was full.
  const { lines } = await render({
    problems: [problemRow("EW-1", "paste_failed", 1, 1)],
    newIssues: [{ shortId: "EW-1", firstSeen: "2026-08-05T12:00:00Z" }],
  });
  assert.doesNotMatch(lines.join("\n"), /not complete/);
});

test("a generated ordinal never collides with a label that already exists", () => {
  // The exact shape review proved: counting duplicates first and numbering them
  // produces `same (1)` twice when a row is ALREADY called `same (1)`.
  const row = (shortId, label) =>
    ({ shortId, people: 1, events: 1, group: LOST, label, deliveryProven: true, isNew: false });
  // TWO shapes, because they defeat different wrong implementations and the
  // first alone left a mutation alive:
  //   a) three identical labels - a single bump produces `same (1)` twice,
  //      since it cannot advance past an ordinal it has already used;
  //   b) a duplicate plus a row already NAMED `same (1)` - a count-then-number
  //      pass collides with the pre-existing label.
  for (const labels of [
    ["same", "same", "same"],
    ["same", "same", "same (1)"],
    ["same", "same", "same", "same (1)", "same (2)"],
  ]) {
    const data = {
      empty: false, floor: "2.4.0", tailPeople: 0,
      people: labels.length, priorPeople: labels.length, events: labels.length, truncated: false,
      rows: labels.map((label) => row(null, label)),
    };
    const rendered = formatSentrySection(data, { title: "Sentry" }).filter((l) => l.startsWith("  1 person"));
    assert.equal(rendered.length, labels.length, `all rows render for ${JSON.stringify(labels)}`);
    assert.equal(new Set(rendered).size, labels.length,
      `rows must render distinctly for ${JSON.stringify(labels)}, got ${JSON.stringify(rendered)}`);
  }
});

test("even the fixed empty-section copy is checked against the budget", () => {
  // The two empty paths return short fixed text, which is exactly why it was
  // tempting to let them skip the final check. A guard with exceptions is not a
  // guard, and a budget small enough proves the check is actually applied.
  for (const data of [{ empty: true, reason: "no-errors" }, { empty: true, reason: "no-release-line" }]) {
    assert.throws(() => formatSentrySection(data, { title: "Sentry", budget: 10 }), RangeError,
      `${data.reason} must be budget-checked too`);
    // Two-way: it renders normally at a sane budget.
    assert.ok(formatSentrySection(data, { title: "Sentry" }).length === 2);
  }
});

test("a people total too large to be exact is refused, never published", () => {
  // Each addend is a validated safe integer; their SUM need not be. An earlier
  // version returned a fabricated ZERO here, which reads as "nobody is on an
  // old build" - the one answer this line must never give.
  const huge = Number.MAX_SAFE_INTEGER;
  assert.throws(() => resolveReleaseLine([
    // All three tie on people, so the NEWEST wins and the floor is 2.4.0.
    { release: "com.enviouswispr.app@2.4.3", "count_unique(user)": huge },
    { release: "com.enviouswispr.app@2.3.1", "count_unique(user)": huge },
    { release: "com.enviouswispr.app@2.2.0", "count_unique(user)": huge },
  ]), TypeError);
});

test("an event total too large to be exact is refused, never published", async () => {
  const huge = Number.MAX_SAFE_INTEGER;
  const { fetchFn } = digestFetch({
    problems: [problemRow("EW-1", "asr_failed", 1, huge), problemRow("EW-2", "paste_failed", 1, huge)],
  });
  await assert.rejects(() => fetchSentrySection(ENV, WINDOW, { ...OPTS, fetchFn }), TypeError);
});

test("a stalled response BODY is bounded by the same deadline as the headers", async () => {
  // Headers arriving in time say nothing about the body. An earlier version
  // cleared the abort timer as soon as the response object existed, so a server
  // that stalled mid-stream hung the `json()` read with no bound at all,
  // overrunning both the per-request timeout and the caller's absolute
  // deadline. In the triage worker that deadline is a hard Cloudflare
  // cancellation, so the overrun is a silently dropped post, not a slow one.
  const fetchFn = async (_url, init) => ({
    ok: true,
    status: 200,
    headers: { get: () => null },
    body: { cancel: async () => {} },
    // Never resolves on its own; only the abort signal ends it.
    json: () => new Promise((_resolve, reject) => {
      init.signal.addEventListener("abort", () => reject(new Error("aborted")));
    }),
  });

  const started = Date.now();
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" },
      { ...OPTS, fetchFn, requestTimeoutMs: 50 }),
    SentryDeadlineError
  );
  // Bounded in fact, not merely in intent: without the fix this never returns.
  assert.ok(Date.now() - started < 5000, "the body read must be abandoned at the timeout");
});

test("a failed response still has its body drained inside the bounded region", async () => {
  // The drain protects Cloudflare's outbound-connection ceiling across retries.
  // It moved inside the timer with the rest of the response handling, so this
  // asserts it did not get lost in the move.
  let cancelled = 0;
  const fetchFn = async () => ({
    ok: false,
    status: 500,
    headers: { get: () => null },
    body: { cancel: async () => { cancelled += 1; } },
  });
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" },
      { ...OPTS, fetchFn }),
    SentryQueryError
  );
  assert.equal(cancelled, 2, "every failed attempt drains its body exactly once");
});

test("a shape error is not relabelled as a network error on its way out", async () => {
  // The consumer now runs inside the transport's catch, so a deliberate
  // classification it raises must pass through rather than being sanitized into
  // SentryNetworkError and losing its cause.
  const { fetchFn } = recorder(() => response(200, "not-json"));
  await assert.rejects(
    () => discoverAggregate(ENV, { queryName: "q", fields: ["count()"], statsPeriod: "24h" }, { ...OPTS, fetchFn }),
    (err) => err instanceof SentryShapeError && !(err instanceof SentryNetworkError)
  );
});
