import assert from "node:assert/strict";
import { test } from "node:test";

import {
  DOWNLOAD_INTENT,
  DOWNLOAD_INTENT_SQL,
  OFFSITE_REDIRECT_SQL,
  PRE_FILTER_BOT_UA_SQL,
  DISGUISED_FETCHER_UA,
  WINDOWS_DOWNLOAD_INTENT,
  isOffsiteRedirect,
  isOffsiteWindowsRedirect,
  qualifiesDownloadIntent,
  qualifiesWindowsDownloadIntent,
} from "../download-intent.js";

// One contract test for the one rule (#2953). The SQL and the functions are two
// renderings of the same predicate; both are pinned here so they cannot drift
// apart without this file noticing.

test("intent contract: clicks and non-excluded off-site redirects count", () => {
  // Client click always counts, whatever else is on the row.
  assert.equal(qualifiesDownloadIntent({ event: "download_clicked" }), true);
  assert.equal(qualifiesDownloadIntent({ event: "download_clicked", excludedReason: "bot_ua", sourceBucket: "onsite" }), true);
  // Off-site redirect counts when the doorway did not exclude it.
  assert.equal(qualifiesDownloadIntent({ event: "download_redirect", sourceBucket: "reddit" }), true);
  assert.equal(qualifiesDownloadIntent({ event: "download_redirect", excludedReason: "", sourceBucket: "github_readme" }), true);
  // A pre-#2953 redirect row carries no source_bucket at all and still counts.
  assert.equal(qualifiesDownloadIntent({ event: "download_redirect", excludedReason: null }), true);
  // Bot-excluded redirects never count.
  assert.equal(qualifiesDownloadIntent({ event: "download_redirect", excludedReason: "bot_ua", sourceBucket: "reddit" }), false);
  // The on-site redirect is the click's server-side twin, never a second intent.
  assert.equal(qualifiesDownloadIntent({ event: "download_redirect", sourceBucket: "onsite" }), false);
  // Anything else is not a Mac download at all.
  assert.equal(qualifiesDownloadIntent({ event: "windows_download_clicked" }), false);
  assert.equal(qualifiesDownloadIntent({ event: "windows_download_redirect", sourceBucket: "github_readme" }), false);
  assert.equal(qualifiesDownloadIntent({ event: "$pageview" }), false);
});

test("off-site split: onsite bucket is on-site, everything else (including no bucket) is off-site", () => {
  assert.equal(isOffsiteRedirect({ event: "download_redirect", sourceBucket: "onsite" }), false);
  assert.equal(isOffsiteRedirect({ event: "download_redirect", sourceBucket: "reddit" }), true);
  assert.equal(isOffsiteRedirect({ event: "download_redirect" }), true);
  assert.equal(isOffsiteRedirect({ event: "download_clicked", sourceBucket: "reddit" }), false);
});

test("Windows intent contract mirrors Mac without crossing event names", () => {
  assert.equal(WINDOWS_DOWNLOAD_INTENT.click, "windows_download_clicked");
  assert.equal(WINDOWS_DOWNLOAD_INTENT.redirect, "windows_download_redirect");
  assert.equal(WINDOWS_DOWNLOAD_INTENT.onsiteBucket, "onsite");

  assert.equal(qualifiesWindowsDownloadIntent({ event: "windows_download_clicked" }), true);
  assert.equal(
    qualifiesWindowsDownloadIntent({ event: "windows_download_clicked", excludedReason: "bot_ua", sourceBucket: "onsite" }),
    true,
  );
  assert.equal(
    qualifiesWindowsDownloadIntent({ event: "windows_download_redirect", excludedReason: "", sourceBucket: "github_readme" }),
    true,
  );
  assert.equal(
    qualifiesWindowsDownloadIntent({ event: "windows_download_redirect", excludedReason: "bot_ua", sourceBucket: "github_readme" }),
    false,
  );
  assert.equal(
    qualifiesWindowsDownloadIntent({ event: "windows_download_redirect", excludedReason: "", sourceBucket: "onsite" }),
    false,
  );
  assert.equal(qualifiesWindowsDownloadIntent({ event: "download_clicked" }), false);
  assert.equal(qualifiesWindowsDownloadIntent({ event: "download_redirect", sourceBucket: "reddit" }), false);

  assert.equal(isOffsiteWindowsRedirect({ event: "windows_download_redirect", sourceBucket: "onsite" }), false);
  assert.equal(isOffsiteWindowsRedirect({ event: "windows_download_redirect", sourceBucket: "github_readme" }), true);
  assert.equal(isOffsiteWindowsRedirect({ event: "windows_download_clicked", sourceBucket: "github_readme" }), false);
});

test("the SQL renderings are exactly the predicate, byte for byte", () => {
  assert.equal(DOWNLOAD_INTENT.onsiteBucket, "onsite");
  assert.equal(
    OFFSITE_REDIRECT_SQL,
    "(event = 'download_redirect' AND coalesce(properties.excluded_reason, '') = '' AND coalesce(properties.source_bucket, '') != 'onsite' AND NOT ((coalesce(properties.$raw_user_agent, '') != '' AND NOT startsWith(coalesce(properties.$raw_user_agent, ''), 'Mozilla/')) OR coalesce(properties.$raw_user_agent, '') = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/70.0.3538.67 Safari/537.36'))",
  );
  assert.equal(
    DOWNLOAD_INTENT_SQL,
    "(event = 'download_clicked' OR (event = 'download_redirect' AND coalesce(properties.excluded_reason, '') = '' AND coalesce(properties.source_bucket, '') != 'onsite' AND NOT ((coalesce(properties.$raw_user_agent, '') != '' AND NOT startsWith(coalesce(properties.$raw_user_agent, ''), 'Mozilla/')) OR coalesce(properties.$raw_user_agent, '') = 'Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/70.0.3538.67 Safari/537.36')))",
  );
});

test("pre-filter robot clause drops any non-browser UA and the named disguised fetcher, nothing else", () => {
  // Evaluate the clause's own two tests in JS on the same inputs as the doorway.
  const counts = (ua) => !((ua !== "" && !ua.startsWith("Mozilla/")) || ua === DISGUISED_FETCHER_UA);
  for (const ua of ["Click/1.0", "msh-pdfmin/1", "Anthill", "firstpage/0.1", "Google-Safety", DISGUISED_FETCHER_UA]) {
    assert.equal(counts(ua), false, ua);
  }
  for (const ua of [
    "",
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 Version/17.0 Safari/605.1.15",
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    `${DISGUISED_FETCHER_UA} Extra`,
  ]) {
    assert.equal(counts(ua), true, ua);
  }
  assert.ok(PRE_FILTER_BOT_UA_SQL.includes("NOT startsWith(coalesce(properties.$raw_user_agent, ''), 'Mozilla/')"));
  assert.ok(PRE_FILTER_BOT_UA_SQL.includes(`= '${DISGUISED_FETCHER_UA}'`));
  assert.ok(!DISGUISED_FETCHER_UA.includes("'"), "the UA is inlined in a SQL string literal");
  assert.ok(OFFSITE_REDIRECT_SQL.endsWith(`AND ${PRE_FILTER_BOT_UA_SQL})`));
});
