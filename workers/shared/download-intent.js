/**
 * The ONE definition of a "download intent" (#2953).
 *
 * Two events describe a download: `download_clicked` (the browser, fired by the
 * on-site button handler in website/src/components/SiteServices.astro) and
 * `download_redirect` (the server, fired by the /download doorway in
 * website/functions/download.js). Every on-site button passes through the
 * doorway, so one on-site click produces BOTH events; the doorway tags those
 * `source_bucket = 'onsite'`. This file is where every consumer agrees to count
 * an intent exactly once:
 *
 *   - on-site: the CLICK counts. It carries the visit's origin (`$referring_domain`
 *     is Google, Reddit, direct: the tracker keeps the first referrer of the
 *     visit), which is what the founder reads. The on-site redirect is the
 *     click's server-side twin (cookie-bound ids, placement, country) and is
 *     NOT an intent: the doorway also receives fetches that never ran the page
 *     script (link checkers, previews, prefetchers; 18 of 27 on-site hits in the
 *     first two hours of 2026-09-15 carried no cookie), and the click is what
 *     filters those out. Founder decision 2026-09-15 after two hours the other
 *     way round.
 *   - off-site: the redirect counts, unless the doorway excluded it as a bot.
 *
 * Three consumers used to spell this predicate by hand (weekly digest SQL,
 * daily download-source SQL, the download-counter's qualification), and the
 * EnviousMarketing puller mirrors it (ops/tracker/lib/metrics-shared.mjs). A
 * rule that lives in several places drifts in one of them; import from here.
 */

export const DOWNLOAD_INTENT = Object.freeze({
  click: "download_clicked",
  redirect: "download_redirect",
  onsiteBucket: "onsite",
});

export const WINDOWS_DOWNLOAD_INTENT = Object.freeze({
  click: "windows_download_clicked",
  redirect: "windows_download_redirect",
  onsiteBucket: "onsite",
});

const p = DOWNLOAD_INTENT;

/** HogQL: robot rows recorded BEFORE the doorway learned to exclude them, so
 * they carry no `excluded_reason` (#4456). The same rule as `isLikelyBot` in
 * website/functions/download.js, so the history and the live doorway agree:
 * a non-empty User-Agent that does not start with "Mozilla/" is a program,
 * whatever its name, and one browser-disguised fetcher is named in full
 * (#5399). A row with no captured User-Agent (before #2993) keeps counting.
 * Plain string tests, no regex: HogQL `match` is RE2, which has no lookahead. */
export const DISGUISED_FETCHER_UA =
  "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/70.0.3538.67 Safari/537.36";
const RAW_UA = "coalesce(properties.$raw_user_agent, '')";
export const PRE_FILTER_BOT_UA_SQL =
  `NOT ((${RAW_UA} != '' AND NOT startsWith(${RAW_UA}, 'Mozilla/')) OR ${RAW_UA} = '${DISGUISED_FETCHER_UA}')`;

/** HogQL: an off-site redirect that counts. Null-safe on every property so a
 * pre-#2953 row (no `source_bucket`), a row with no `excluded_reason` and a
 * row with no captured User-Agent keep counting exactly as they did. */
export const OFFSITE_REDIRECT_SQL =
  `(event = '${p.redirect}' AND ` +
  `coalesce(properties.excluded_reason, '') = '' AND ` +
  `coalesce(properties.source_bucket, '') != '${p.onsiteBucket}' AND ` +
  `${PRE_FILTER_BOT_UA_SQL})`;

/** HogQL: every download intent, on-site or off-site, counted once. */
export const DOWNLOAD_INTENT_SQL = `(event = '${p.click}' OR ${OFFSITE_REDIRECT_SQL})`;

function qualifiesIntent(intent, { event, excludedReason, sourceBucket }) {
  return (
    event === intent.click ||
    (event === intent.redirect && (excludedReason ?? "") === "" && (sourceBucket ?? "") !== intent.onsiteBucket)
  );
}

function isOffsiteForIntent(intent, { event, sourceBucket }) {
  return event === intent.redirect && (sourceBucket ?? "") !== intent.onsiteBucket;
}

/** The same rule for a single relayed event (download-counter). It needs no
 * User-Agent check: every event relayed since #4453/#4455 already carries the
 * doorway's `excluded_reason`, and PRE_FILTER_BOT_UA_SQL only covers older rows. */
export function qualifiesDownloadIntent(fields) {
  return qualifiesIntent(DOWNLOAD_INTENT, fields);
}

/** Classify a relayed redirect as off-site; does not check bot exclusion (qualify first). */
export function isOffsiteRedirect(fields) {
  return isOffsiteForIntent(DOWNLOAD_INTENT, fields);
}

/** Windows twin of qualifiesDownloadIntent for windows_download_clicked / windows_download_redirect. */
export function qualifiesWindowsDownloadIntent(fields) {
  return qualifiesIntent(WINDOWS_DOWNLOAD_INTENT, fields);
}

/** Windows twin of isOffsiteRedirect (qualify first). */
export function isOffsiteWindowsRedirect(fields) {
  return isOffsiteForIntent(WINDOWS_DOWNLOAD_INTENT, fields);
}
