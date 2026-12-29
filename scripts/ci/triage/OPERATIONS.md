# macOS issue automation

## Day-to-day use

Start with the error triage run summary. Each row describes one error group, reporting method and app version. A Sentry identity may change between launches. Never add the identity counts across rows or count MetricKit and AppHang reports as separate people. Look up the group in Sentry to inspect the evidence. System frames and incomplete traces stay visible in the weekly table. A possible recurrence needs human confirmation. Removing the review label alone does not change the evidence.

The review follow-up trial starts on the UTC date in TOK_TRIAL_START and stops collecting after 30 days. It never files, comments on or reopens issues. Count unique, verified missed bugs from daily summaries, not repeated links or later edits to the same file. Check whether the maintainer reply, known limit or later commit deals with the actual finding. If fewer than two incremental bugs were found, retire the trial and its paused predecessor after the day-30 review.

## When an issue is opened

At most three new issues per run. A group that already has an open issue, or is named in another issue or in a maintainer comment on an open issue, never gets a second one.

- **Crash:** any crash on the newest version, except one identity on a known faulty macOS beta. On the version before it, 2 identities or 3 reports. On older versions, 3 identities.
- **Freeze:** all three of these: our code is in the stack of most reports, 3 identities, and a report on the newest version. This is the founder rule from #4908. Every other freeze stays in the weekly table only.
- **Error:** on the two newest versions, 2 identities or 3 reports.

Crash and freeze identities are counted over at least 14 days, across versions. A user who turned usage metrics off gets a new identity at each launch, so the count can be too high.

A closed issue is never reopened. It gets one comment for each close when the group returns, unless the report is from a version older than the fix. If no fix is recorded, any version counts. For a freeze, the comment needs our code in most stacks and 3 identities on one of the two newest versions. A freeze closed as not a bug gets no comment. A crash or freeze with 3 identities and several closed issues uses the issue that was closed last.

## Error triage rollout

1. Run `python3 -B -m unittest discover -s scripts/ci/triage` from a checkout with tags and full history. On a PR, only the offline replay runs. The credential is a dedicated personal token with event, project and organization read scopes in TIK_SENTRY_READONLY_TOKEN. Never use a release or administrator credential. The preflight verifies the organization event response before reading groups. Searches use the error category. Detail reads require a verified numeric macOS error group.
2. Pause the Claude TIK schedule, confirm the last run ended and record the verified UTC pause time in TIK_PAUSED_AT. Set TIK_MODE to `shadow` and dispatch issue-triage.yml on main. Inspect the read-only preview for missed bugs, private data, truncated reports, date gaps and request failures. Resolve discrepancies before promotion.
3. After a clean preview, set TIK_MODE to `live`. Dispatch from main. Verify the daily section on #5306 and the next Monday section on #4604. Audit the first seven days against the historical baseline. Keep #4604 open. Confirm the single-user cases appear individually before resolving #5302. No workflow ever reopens a closed issue. No change to Sentry notifications or reporting Workers.
4. For rollback, turn off TIK_MODE first, cancel or finish any active publisher, verify no publisher remains and only then resume the old schedule. Keep the paused schedule and its dependencies for 14 clean days. Do not remove the shared event parser while this job uses it.

## What replay measures

The fixture contains aggregate fields from the primary error group for each of 90 filings from November 20 through December 20, 2026. Two trackers are counted separately. Inputs use events created and received by filing time, a 25-hour lookback and the two stable versions published then. #4532 is a separate post-close challenge, with the release boundary verified against git. No event payloads or installation IDs are stored. The expected disposition is used only for scoring.

The score counts a concrete row in the rendered daily or weekly output as visible. Count immediate filings, manual checks and weekly rows separately. It tests routing, not human attention, delivery, complete sibling histories or the precision of label assignments. A noise case sent to manual review earns no savings credit. The disputed #5465 also receives no credit. Shadow runs measure the actual collection and delivery paths.
