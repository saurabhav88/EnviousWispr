# macOS issue automation

## Day-to-day use

Start with the error triage run summary. Each row describes one error group, reporting method and app version. A Sentry identity may change between launches. Never add the identity counts across rows or count MetricKit and AppHang reports as separate people. Look up the group in Sentry to inspect the evidence. System frames and incomplete traces stay visible in the weekly table. A possible recurrence needs human confirmation. Removing the review label alone does not change the evidence.

The review follow-up trial starts on the UTC date in TOK_TRIAL_START and stops collecting after 30 days. It never files, comments on or reopens issues. Count unique, verified missed bugs from daily summaries, not repeated links or later edits to the same file. Check whether the maintainer reply, known limit or later commit deals with the actual finding. If fewer than two incremental bugs were found, retire the trial and its paused predecessor after the day-30 review.

## Error triage rollout

1. Run `python3 -B -m unittest discover -s scripts/ci/triage` from a checkout with tags and full history. On a PR, only the offline replay runs. The credential is a dedicated personal token with event, project and organization read scopes in TIK_SENTRY_READONLY_TOKEN. Never use a release or administrator credential. The preflight verifies the organization event response before reading groups. Searches use the error category. Detail reads require a verified numeric macOS error group.
2. Set repository variable TIK_MODE to `shadow` and dispatch issue-triage.yml on main. The read-only job publishes only an Actions summary. Keep the current writer running. Compare seven daily results with its actual filings, reopenings, digest and freeze routing. Check for missed bugs, private data, truncated reports, date gaps and request failures. Exercise the Monday report. Investigate any discrepancy before promotion.
3. After a clean comparison and approval, pause the Claude TIK schedule. Verify no prior run is still writing. Set TIK_PAUSED_AT to the verified pause time in UTC, then set TIK_MODE to `live`. Dispatch from main. Verify the daily section on #5306 and the next Monday section on #4604. Keep #4604 open. Confirm the single-user cases appear individually before resolving #5302. No workflow ever reopens a closed issue. No change to Sentry notifications or reporting Workers.
4. For rollback, turn off TIK_MODE first, cancel or finish any active publisher, verify no publisher remains and only then resume the old schedule. Keep the paused schedule and its dependencies for 14 clean days. Do not remove the shared event parser while this job uses it.

## What replay measures

The fixture contains aggregate fields from the primary error group for each of 90 filings from November 20 through December 20, 2026. Two trackers are counted separately. Inputs use events created and received by filing time, a 25-hour lookback and the two stable versions published then. #4532 is a separate post-close challenge, with the release boundary verified against git. No event payloads or installation IDs are stored. The expected disposition is used only for scoring.

The score counts a concrete row in the rendered daily or weekly output as visible. Count immediate filings, manual checks and weekly rows separately. It tests routing, not human attention, delivery, complete sibling histories or the precision of label assignments. A noise case sent to manual review earns no savings credit. The disputed #5465 also receives no credit. Shadow runs measure the actual collection and delivery paths.
