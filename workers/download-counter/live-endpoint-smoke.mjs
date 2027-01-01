/**
 * Live-endpoint smoke test for workers/download-counter (#1691).
 *
 * Targets the ISOLATED `smoke` Wrangler environment deployment ONLY — never
 * the production Worker, and never before the real production seed step
 * (plan §3/§9: touching production before seeding would corrupt the real
 * tally and permanently lock out the real /seed call).
 *
 * Usage:
 *   DOWNLOAD_COUNTER_SMOKE_URL="https://enviouswispr-download-counter-smoke.saurabhav.workers.dev" \
 *   DOWNLOAD_COUNTER_SMOKE_SECRET="<smoke env TRIGGER_SECRET>" \
 *   node workers/download-counter/live-endpoint-smoke.mjs
 */

const BASE_URL = process.env.DOWNLOAD_COUNTER_SMOKE_URL;
const SECRET = process.env.DOWNLOAD_COUNTER_SMOKE_SECRET;

if (!BASE_URL || !SECRET) {
  console.error("Set DOWNLOAD_COUNTER_SMOKE_URL and DOWNLOAD_COUNTER_SMOKE_SECRET first.");
  process.exit(1);
}
if (BASE_URL.includes("download-counter.") && !BASE_URL.includes("download-counter-smoke")) {
  console.error(`Refusing to run against a non-smoke-looking URL: ${BASE_URL}`);
  process.exit(1);
}

let failures = 0;

function check(label, condition) {
  if (condition) {
    console.log(`  PASS  ${label}`);
  } else {
    console.log(`  FAIL  ${label}`);
    failures += 1;
  }
}

function uniqueId(label) {
  return `smoke-${label}-${process.pid}-${Math.floor(performance.now() * 1000)}`;
}

// The counter remembers a person for good, so every run needs people and
// addresses no earlier run has used. 2001:db8::/32 is the documentation range.
function newPerson() {
  const id = crypto.randomUUID();
  return { personId: `smoke-${id}`, ip: `2001:db8:${id.slice(0, 4)}:${id.slice(4, 8)}:${id.slice(9, 13)}::1` };
}

async function postCount(body) {
  const res = await fetch(`${BASE_URL}/count`, {
    method: "POST",
    headers: { "Content-Type": "application/json", "x-trigger-secret": SECRET },
    body: JSON.stringify(body),
  });
  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {
    // 502/503 responses have no body
  }
  return { status: res.status, json };
}

function smokeEvent(overrides = {}) {
  return {
    eventId: uniqueId("evt"),
    event: "download_clicked",
    city: "Nowhere",
    country: "Testland",
    countryCode: "US",
    referrer: "$direct",
    page: "/",
    browser: "SmokeTest",
    os: "Mac OS X",
    siteUrl: "https://enviouswispr.com/",
    lang: "",
    ...overrides,
  };
}

async function main() {
  console.log(`Smoke-testing ${BASE_URL}\n`);

  console.log("1. A real new event posts to Discord and returns a total");
  const first = await postCount(smokeEvent(newPerson()));
  check("status 200", first.status === 200);
  check("counted true", first.json?.counted === true);
  check("total is a number", typeof first.json?.total === "number");

  console.log("\n2. Retrying the SAME event resumes instead of re-incrementing");
  const eventId = uniqueId("retry");
  const original = smokeEvent({ eventId, ...newPerson() });
  const attempt1 = await postCount(original);
  const attempt2 = await postCount(original);
  check("first attempt counted", attempt1.json?.counted === true);
  check("retry reuses the same total", attempt2.json?.total === attempt1.json?.total);
  check("retry reason is already-delivered", attempt2.json?.reason === "already-delivered");

  console.log("\n3. A repeat from the same person is suppressed, also on a new network or in a new browser");
  const ada = newPerson();
  const dupA = await postCount(smokeEvent({ eventId: uniqueId("dup-a"), ...ada }));
  const dupB = await postCount(smokeEvent({ eventId: uniqueId("dup-b"), ...ada, ip: newPerson().ip }));
  const dupC = await postCount(smokeEvent({ eventId: uniqueId("dup-c"), ...ada, personId: newPerson().personId }));
  check("first counts", dupA.json?.counted === true);
  check("same browser on a new network is a duplicate", dupB.json?.reason === "duplicate");
  check("new browser on the same network is a duplicate", dupC.json?.reason === "duplicate");

  console.log("\n4. A phone and a preview site never count or post");
  const phone = await postCount(smokeEvent({ ...newPerson(), os: "iOS" }));
  const preview = await postCount(smokeEvent({ ...newPerson(), siteUrl: "https://smoke.enviouswispr.pages.dev/" }));
  check("phone is left out", phone.json?.counted === false && phone.json?.reason === "not-mac");
  check("preview site is left out", preview.json?.counted === false && preview.json?.reason === "preview-site");

  console.log("\n5. Two genuinely concurrent requests for the SAME event never both post");
  const concurrentId = uniqueId("concurrent");
  const concurrentPerson = newPerson();
  const [concA, concB] = await Promise.all([
    postCount(smokeEvent({ eventId: concurrentId, ...concurrentPerson })),
    postCount(smokeEvent({ eventId: concurrentId, ...concurrentPerson })),
  ]);
  const statuses = [concA.status, concB.status].sort();
  check(
    "exactly one of the two succeeded (200) and the other was told to back off (503)",
    (statuses[0] === 200 && statuses[1] === 503) || (statuses[0] === 200 && statuses[1] === 200),
  );
  if (statuses[0] === 200 && statuses[1] === 200) {
    const reasons = [concA.json?.reason, concB.json?.reason].sort();
    check(
      "if both returned 200, exactly one is the original delivery and the other reused it (never two independent posts)",
      concA.json?.total === concB.json?.total && reasons[0] === "already-delivered" && reasons[1] === undefined,
    );
  }

  console.log("\n6. Windows download event posts, deduplicates, and filters non-Windows/onsite-redirect");
  const winPerson = newPerson();
  const winFirst = await postCount(
    smokeEvent({
      ...winPerson,
      event: "windows_download_clicked",
      os: "Windows",
      page: "/windows/",
      siteUrl: "https://enviouswispr.com/windows/",
    }),
  );
  const winDup = await postCount(
    smokeEvent({
      ...winPerson,
      ip: newPerson().ip,
      event: "windows_download_clicked",
      os: "Windows",
      page: "/windows/",
      siteUrl: "https://enviouswispr.com/windows/",
    }),
  );
  const winMacOs = await postCount(
    smokeEvent({
      ...newPerson(),
      event: "windows_download_clicked",
      os: "Mac OS X",
      page: "/windows/",
      siteUrl: "https://enviouswispr.com/windows/",
    }),
  );
  const winTwin = await postCount(
    smokeEvent({
      ...newPerson(),
      event: "windows_download_redirect",
      excludedReason: "",
      sourceBucket: "onsite",
      os: "Windows",
    }),
  );
  check("Windows download counted", winFirst.status === 200 && winFirst.json?.counted === true);
  check("Windows download duplicate suppressed", winDup.json?.counted === false && winDup.json?.reason === "duplicate");
  check("Mac OS rejected on Windows download", winMacOs.json?.counted === false && winMacOs.json?.reason === "not-windows");
  check("Windows onsite redirect twin excluded", winTwin.json?.counted === false && winTwin.json?.reason === "excluded");

  console.log("\n7. Windows first-open event posts with rolling counts, deduplicates, and filters dev/non-fresh");
  const winInstallId = `smoke-install-${crypto.randomUUID()}`;
  const foFirst = await postCount({
    eventId: uniqueId("win-fo"),
    event: "app.launched",
    personId: winInstallId,
    app: "enviouswispr-windows",
    environment: "production",
    isFreshInstall: true,
    appVersion: "1.0.1",
    osVersion: "10.0.26300.0",
    packaging: "direct",
    cpuVendor: "intel",
    gpuVendors: "nvidia",
    ramGbBucket: "32",
  });
  const foDup = await postCount({
    eventId: uniqueId("win-fo-dup"),
    event: "app.launched",
    personId: winInstallId,
    app: "enviouswispr-windows",
    environment: "production",
    isFreshInstall: true,
    appVersion: "1.0.1",
  });
  const foDev = await postCount({
    eventId: uniqueId("win-fo-dev"),
    event: "app.launched",
    personId: `smoke-install-${crypto.randomUUID()}`,
    app: "enviouswispr-windows",
    environment: "production",
    isFreshInstall: true,
    appVersion: "1.0.0-rc.1",
  });
  check("Windows first-open counted with rolling counts", foFirst.status === 200 && foFirst.json?.counted === true && typeof foFirst.json?.last24h === "number" && typeof foFirst.json?.last7d === "number");
  check("Windows first-open duplicate install suppressed", foDup.json?.counted === false && foDup.json?.reason === "duplicate");
  check("Windows prerelease version excluded", foDev.json?.counted === false && foDev.json?.reason === "excluded");

  console.log(`\n${failures === 0 ? "ALL CHECKS PASSED" : `${failures} CHECK(S) FAILED`}`);
  process.exit(failures === 0 ? 0 : 1);
}

main().catch((err) => {
  console.error("Smoke test crashed:", err);
  process.exit(1);
});
