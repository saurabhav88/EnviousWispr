#!/usr/bin/env python3
"""TIK Sentry-triage eligibility gates (issue #1143 reopen, #1218 create).

Two pure decision functions for the TIK Sentry-triage routine, sharing the
`is_development()` dev-detector and a fail-open-to-VISIBILITY philosophy
(anything unprovable stays visible, never silently suppressed):
  - `decide()` (#1143, revised #1431) -- the REOPEN-ELIGIBILITY gate. Given the
    post-close event set for a closed fingerprint plus the fix-version boundary,
    classify a recurrence as release-eligible for reopen (`reopen-eligible`),
    pre-fix-tail/dev-only/non-bug noise (`hold-*`), or unprovable (`ambiguous`).
    This module answers the OBJECTIVE, computable question (release math,
    dev-vs-production, severity from real events) -- it does NOT decide whether
    to actually reopen. That is a disposition-comparison judgment call the
    ROUTINE makes by reading the prior close/hold reasoning against the new
    events (#1431, 2026-07-15): a mechanical auto-reopen on release-relation
    alone repeatedly ignored prior evidence that this exact fingerprint was
    already proven benign (#980, three times), and a mechanical auto-reopen on
    `ambiguous` (unprovable release relation) caused a second false reopen
    (#1332, 2026-07-12) by mutating a closed issue's state on pure uncertainty.
  - `decide_create()` (#1218, duplicate guard #2194) -- the CREATE gate. Given the
    event list for a NEW fingerprint that has no GitHub issue, decide whether it becomes
    a ticket (create), is deliberate fault-injection noise (suppress), or is a dev-only
    self-healed error to list in the run digest (digest). Since #2194 it ALSO takes the
    routine's duplicate-check outcome as a REQUIRED input and can refuse (an open issue
    already tracks the fingerprint) or report that it could not decide (check absent or
    errored) -- neither of which is the fail-open `create` default. See its docstring.
  - `decide_freeze()` (#4908, `--freeze`; one-freeze-issue rule 2026-12-04) -- the
    FREEZE gate. Given the latest events of a new fingerprint that are ALL freezes:
    development builds only -> `digest-freeze` (no issue); production with no in-app
    frame, or with fewer than 3 production users -> `route-freeze` (comment on #4604,
    never above P3); otherwise, and on any doubt, `score` (its own issue). With
    `refs_ok` and `release_tags` in the input (founder 2026-12-15), a freeze that would
    get its own issue but was never seen on the newest release -> `digest-freeze`.
  - `policy_version: 3` (#5300, `--create` second call and `--link-route` only): after
    a Part 1 `create`, `hold-on-closed` (one earlier bot link to a closed issue whose
    fix no observed release contains; never a crash) and `digest-old-release` (no
    crash, every production event older than the second-newest tag). Both are
    digest lines; anything unknown keeps the Part 1 `create`.

DESIGN INVARIANTS (council 2026-06-21, 2 rounds; Codex grounded review 3 rounds;
family semantics revised #1431, 2026-07-15):
  - HOLD requires PROOF. Anything we cannot prove benign fails OPEN to VISIBLE
    triage -- but "visible" no longer means "reopen the issue" for every family.
    `reopen-eligible` means release-eligible, subject to the routine's own
    disposition-comparison judgment before it actually reopens. `ambiguous`
    (family `manual-review`) means flag for a human look WITHOUT mutating the
    closed issue's state -- state mutation is reserved for cases with actual
    evidence, never for pure uncertainty. We never silently suppress either way.
  - Severity is scored on the ELIGIBLE partition (post-close, production, on a
    release that actually contains the fix), never the Sentry lifetime aggregate.
  - Dev/dogfood events never count toward customer severity, but a dev build that
    DOES contain the fix is kept as an early-warning canary.
  - This module does NO network and NO git. The routine resolves the fix boundary
    (stamp or local-git-only derivation) and the event list, then pipes JSON here.
    Keeping it pure is what makes the gate unit-testable before it ships.
  - CREATE-GATE DUPLICATE AXIS (#2194, 2026-08): `decide_create` takes a REQUIRED
    `duplicate_check` input ("open_found" | "none_found" | "unknown"; anything else
    is "unknown"). "open_found" returns `refuse-duplicate` (family `refuse`): the
    fingerprint already has an open, visible ticket, so the refusal costs no
    visibility. "unknown" (absent / errored / skipped check) returns a distinct
    `undecidable` outcome -- NEITHER create nor suppress -- which the routine lists
    in the run digest. This is the one place the create gate does NOT fail open to
    `create`: failing open to create on a missing duplicate check is the mechanism
    of #2194 itself (the 2026-08-16/17 duplicate batches). Same invariant, different
    axis -- nothing is silently suppressed, and an unprovable duplicate state never
    mutates GitHub state.

Input (JSON on stdin): see EXPECTED_INPUT_SHAPE below.
Output (JSON on stdout): {"verdict", "family", "reason", "eligible_user_count",
  "eligible_count", "excluded_dev_count", "observed_production_releases",
  "dev_canary"}.
On any internal error: prints an `ambiguous` verdict (family `manual-review`,
fail open to visible-but-non-mutating) and exits 0, so a helper bug can never
become a silent hold NOR a silent reopen. Under `--create` the helper-error
verdict is `undecidable` instead (#2194): an input the gate cannot read cannot
have read the duplicate check, and an unreadable check must never become
`create` -- so a helper bug can never become a silent drop NOR a duplicate create.
"""

from __future__ import annotations

import json
import re
import urllib.parse
import sys
from datetime import datetime, timezone

EXPECTED_INPUT_SHAPE = {
    "events": "list of {release, environment, build_type, user_id, dateCreated}",
    "closed_at": "ISO8601 string",
    "close_class": "fixed|fixed-merged-unreleased|telemetry-noise|not-a-bug|by-design|duplicate|unknown",
    "fix_released_version": "vX.Y.Z or null",
    "fix_merged": "bool (true ONLY when the fix commit is proven present + ancestor of main)",
    "latest_release": "vX.Y.Z (current shipped release)",
    "events_truncated": "bool (true if the caller could NOT read every Sentry events page). "
                        "A HOLD that asserts 'all events are pre-fix/dev/none' is unsafe when "
                        "events may be missing -> downgrade those holds to ambiguous (fail open).",
}

# Every verdict that SUPPRESSES a customer reopen (does not reopen, does not route
# to a canonical). Each of these is only valid on complete, trustworthy input -- a
# truncated page or a malformed/missing field could hide a real regression, so any of
# them must fail OPEN (downgrade to ambiguous) when input completeness is in doubt.
# `hold-nonbug` is included: even a human "not a bug" close relies on the model being
# able to spot a NEW signature in the events, which it cannot do on broken/partial data.
# (route-to-canonical is excluded -- it is close-class-driven and events-independent.)
_HOLD_VERDICTS = {"hold-prefix-tail", "hold-nonbug", "hold-dev-only",
                  "no-postclose-activity", "dev-canary-postfix"}

# Verdict -> action family. The routine branches on `family`.
#   reopen        : release math proves this event set is ELIGIBLE for reopen
#                   consideration (production, on a release the fix should
#                   cover). The routine does not auto-reopen on this alone --
#                   #1431 (2026-07-15): a mechanical reopen on release-relation
#                   alone ignored prior evidence that this exact fingerprint's
#                   disposition was already proven benign (#980, three times).
#                   The routine reads the prior close/hold reasoning and the
#                   new events, and reopens only when it can articulate a real
#                   difference; otherwise it stays a hold, same as `hold`.
#   hold          : leave closed; post a throttled audit comment.
#   manual-review : we could NOT prove either direction (unresolvable release
#                   relation, missing fix info, or an incomplete/truncated
#                   fetch). Uncertainty stays VISIBLE (never silently
#                   suppressed) but must NOT mutate closed-issue state --
#                   #1431 (2026-07-15): the #1332 2026-07-12 false reopen came
#                   through exactly this path when it mapped to a mechanical
#                   reopen. Flag for a human look; the issue stays closed.
#   route         : duplicate -> apply policy on the canonical issue, never the dup.
#   canary        : do not reopen for customers; internal early-warning note only.
VERDICT_FAMILY = {
    "reopen-eligible": "reopen",
    "ambiguous": "manual-review",
    "hold-prefix-tail": "hold",
    "hold-nonbug": "hold",
    "hold-dev-only": "hold",
    "no-postclose-activity": "hold",
    "dev-canary-postfix": "canary",
    "route-to-canonical": "route",
}

# STRICT: MAJOR.MINOR.PATCH (no leading zeros) followed by ONLY end-of-string,
# +buildmeta, or our dev suffix (-N-gHASH[-dev] / -dev). Anything else (prerelease
# like -beta.1, a 4th component like .1) -> no match -> None -> relation unknown ->
# fail open. (Lenient parsing of a weird production version could mis-class -> hold.)
_SEMVER_RE = re.compile(
    r"^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)"
    r"(?:\+[0-9A-Za-z.\-]+|-\d+-g[0-9a-f]+(?:-dev)?|-dev)?$",
    re.IGNORECASE,
)
_DEV_SUFFIX_RE = re.compile(r"-\d+-g[0-9a-f]+", re.IGNORECASE)

DOCUMENTED_CLASSES = {
    "fixed", "fixed-merged-unreleased", "telemetry-noise",
    "not-a-bug", "by-design", "duplicate", "unknown",
}


def normalize_version(release: str | None):
    """Strip bundle prefix / leading v -> (major, minor, patch) or None (strict).

    Accepts: 'com.enviouswispr.app@2.1.0' -> (2,1,0); 'v2.1.10' -> (2,1,10);
    'com.enviouswispr.app@2.0.3-4-gabcdef-dev' -> (2,0,3); '2.1.0+build45' -> (2,1,0).
    Rejects (-> None -> unknown -> fail open): '2.1.5-beta.1', '2.1.5.1', '02.001.004'.
    """
    if not release or not isinstance(release, str):
        return None
    tail = release.split("@", 1)[1] if "@" in release else release
    tail = tail.strip()
    if tail[:1] in ("v", "V"):
        tail = tail[1:]
    m = _SEMVER_RE.match(tail)
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3)))


def is_development(event: dict) -> bool:
    """Dev/dogfood if build_type=debug, environment=development, or a -dev/-N-g release.

    app.build_type is the authoritative signal; environment + release suffix back it up.
    """
    bt = (event.get("build_type") or "").lower()
    if bt == "debug":
        return True
    if bt == "release":
        # explicit production build; release-suffix heuristic below is a backstop only
        env = (event.get("environment") or "").lower()
        rel = event.get("release") or ""
        return "development" in env or "-dev" in rel.lower() or bool(_DEV_SUFFIX_RE.search(rel))
    env = (event.get("environment") or "").lower()
    rel = event.get("release") or ""
    if "development" in env:
        return True
    if "-dev" in rel.lower() or _DEV_SUFFIX_RE.search(rel):
        return True
    return False


def _parse_iso(ts: str | None):
    """ISO8601 -> aware datetime, or None if unparseable.

    Must be a real datetime parse, NOT a string compare: Sentry stamps fractional
    seconds ('...06:00:00.500Z') while GitHub closed_at is whole seconds
    ('...06:00:00Z'), and lexicographically '.' < 'Z' would wrongly sort the
    fractional event BEFORE the close, dropping a real post-close event.
    """
    if not ts or not isinstance(ts, str):
        return None
    t = ts.strip()
    if t.endswith("Z"):
        t = t[:-1] + "+00:00"
    try:
        dt = datetime.fromisoformat(t)
    except ValueError:
        return None
    # A NAIVE timestamp (no tz) is NOT proof — assuming UTC could drop a real
    # post-close event recorded in another offset. Reject -> caller fails open.
    return dt if dt.tzinfo is not None else None


def _as_bool(v) -> bool:
    """Strict truthiness for shell-built JSON: only real `true` / "true" is True.

    bool("false") is True in Python, so a string boolean from the shell would wrongly
    'prove' a fix merged and silently hold. Anything not provably true -> False, which
    is the fail-OPEN direction (unproven -> ambiguous -> visible, non-mutating flag)."""
    if v is True:
        return True
    if isinstance(v, str):
        return v.strip().lower() == "true"
    return False


def is_post_close(event: dict, closed_at_key) -> bool:
    """Post-close if dateCreated > closed_at. Unparseable timestamp => INCLUDE
    (conservative: never silently drop potential evidence)."""
    if closed_at_key is None:
        return True
    ek = _parse_iso(event.get("dateCreated"))
    if ek is None:
        return True
    return ek > closed_at_key


def classify_relation(event: dict, fix_released_version, fix_merged: bool,
                       latest_release=None) -> str:
    """pre-fix | post-fix | unknown for a single production event."""
    ev = normalize_version(event.get("release"))
    if ev is None:
        return "unknown"
    if fix_released_version is not None:
        fv = normalize_version(fix_released_version)
        if fv is None:
            return "unknown"
        return "post-fix" if ev >= fv else "pre-fix"
    # No released version known. A PROVEN merged-but-unreleased fix means every
    # release <= the latest tag we know about is pre-fix. BUT an event on a build
    # NEWER than `latest_release` (stale/shallow tag fetch, or an untagged newer
    # build) might be on a release that SHIPPED the fix since -- we cannot prove it
    # pre-fix, so it is unknown -> fail open. (fix_merged is set true only after the
    # routine proved the commit exists + is an ancestor of main -- see plan 3.2.)
    if fix_merged:
        lr = normalize_version(latest_release)
        if lr is None:
            return "unknown"          # no trustworthy ceiling -> cannot prove pre-fix
        return "pre-fix" if ev <= lr else "unknown"
    return "unknown"


def _inputs_incomplete(data: dict) -> str | None:
    """Return a reason string if inputs cannot support a PROVABLE hold, else None.

    A hold asserts 'we saw every post-close event and none is post-fix'. That proof
    collapses if we can't trust the close boundary or the event timestamps. Any such
    gap must fail OPEN (downgrade holds to ambiguous), never silently hold.
    """
    if _parse_iso(data.get("closed_at")) is None:
        return "closed_at missing/invalid/naive (no tz)"
    events = data.get("events")
    if not isinstance(events, list):
        return "events not provided as a list (missing fetch != no activity)"
    for e in events:
        if not isinstance(e, dict) or _parse_iso(e.get("dateCreated")) is None:
            return "an event has a missing/invalid/naive dateCreated"
    return None


def decide(data: dict) -> dict:
    if _policy_v2(data):
        return _decide_v2(data)
    result = _decide_inner(data)
    # A hold is only valid if we saw every post-close event AND can trust the
    # boundary/timestamps. Truncated pages OR incomplete/untrustworthy inputs
    # both defeat that proof -> downgrade any hold-family verdict to ambiguous.
    if result["verdict"] in _HOLD_VERDICTS:
        reason = None
        if _as_bool(data.get("events_truncated")):
            reason = "event list truncated (unread pages)"
        else:
            reason = _inputs_incomplete(data)
        if reason:
            return _out("ambiguous",
                        f"cannot prove '{result['verdict']}' ({reason}); a hidden/post-fix "
                        f"event could be a real regression -> fail open",
                        excluded_dev_count=result.get("excluded_dev_count", 0),
                        observed=result.get("observed_production_releases", []),
                        dev_canary=result.get("dev_canary", {}))
    return result


def _decide_inner(data: dict) -> dict:
    close_class = (data.get("close_class") or "unknown").strip().lower()
    if close_class not in DOCUMENTED_CLASSES:
        close_class = "unknown"  # malformed/unrecognized class -> treat as unknown
    fix_released = data.get("fix_released_version")
    fix_merged = _as_bool(data.get("fix_merged"))
    latest_release = data.get("latest_release")
    closed_at_key = _parse_iso(data.get("closed_at"))
    events = data.get("events") if isinstance(data.get("events"), list) else []

    # 1. Duplicate: never reopen the dup; route to canonical.
    if close_class == "duplicate":
        return _out("route-to-canonical",
                    "closed as duplicate; apply recurrence policy on the canonical issue")

    # Partition post-close events by channel.
    post = [e for e in events if is_post_close(e, closed_at_key)]
    prod = [e for e in post if not is_development(e)]
    dev = [e for e in post if is_development(e)]
    excluded_dev_count = len(dev)

    # A fix-containing dogfood build still emitting is an early-warning canary,
    # surfaced even when production is a clean pre-fix tail (computed up front so
    # the prefix-tail return below does not hide it).
    dev_postfix = [e for e in dev
                   if classify_relation(e, fix_released, fix_merged, latest_release) == "post-fix"]
    canary = {"count": len(dev_postfix)} if dev_postfix else {}

    # 2. Closed not-a-bug / by-design: volume never reopens. A materially new
    #    signature can escalate, but that is the model's judgment, not this gate.
    if close_class in ("not-a-bug", "by-design"):
        return _out("hold-nonbug",
                    "closed as not-a-bug/by-design; volume growth alone does not reopen",
                    excluded_dev_count=excluded_dev_count, dev_canary=canary)

    # 3. Production relation partition.
    prod_rel = [(e, classify_relation(e, fix_released, fix_merged, latest_release)) for e in prod]
    observed = _summarize_releases(prod_rel)

    has_postfix = any(r == "post-fix" for _, r in prod_rel)
    has_unknown = any(r == "unknown" for _, r in prod_rel)

    if has_postfix:
        eligible = [e for e, r in prod_rel if r == "post-fix"]
        return _out("reopen-eligible",
                    "production event(s) on a release that contains the fix",
                    eligible_user_count=_distinct_users(eligible),
                    eligible_count=len(eligible),
                    excluded_dev_count=excluded_dev_count,
                    observed=observed, dev_canary=canary)

    if has_unknown:
        # Cannot prove pre-fix for at least one production event -> fail open.
        return _out("ambiguous",
                    "production event(s) with an unresolvable release relation; fail open",
                    excluded_dev_count=excluded_dev_count, observed=observed, dev_canary=canary)

    if prod_rel:  # non-empty and all pre-fix
        return _out("hold-prefix-tail",
                    "all post-close production events are on pre-fix releases",
                    excluded_dev_count=excluded_dev_count, observed=observed,
                    dev_canary=canary)

    # 4. No post-close PRODUCTION events. Consider the dev canary.
    if dev_postfix:
        return _out("dev-canary-postfix",
                    "fix-containing dev/dogfood build still emits; internal early warning",
                    excluded_dev_count=excluded_dev_count, dev_canary=canary)
    if dev:
        return _out("hold-dev-only",
                    "only dev/dogfood events post-close; no customer-facing signal",
                    excluded_dev_count=excluded_dev_count)

    # 5. Nothing fired post-close at all -> no regression to act on (provably safe).
    return _out("no-postclose-activity",
                "no post-close events (production or dev); not a recurrence")


def _summarize_releases(prod_rel):
    agg = {}
    for e, r in prod_rel:
        rel = e.get("release") or "unknown"
        a = agg.setdefault(rel, {"release": rel, "relation": r, "users": set(), "count": 0})
        a["count"] += 1
        uid = e.get("user_id")
        if uid:
            a["users"].add(uid)
    return [{"release": a["release"], "relation": a["relation"],
             "users": len(a["users"]), "count": a["count"]} for a in agg.values()]


def _distinct_users(events) -> int:
    """Distinct eligible users, counting each null/missing user_id as its OWN user.

    Severity must never be under-scored: 10 eligible events with null user_id could be
    10 distinct people, so counting them as 0 would hide a P0. Over-counting (treating
    each anonymous event as distinct) is the safe direction for severity.
    """
    known = {e.get("user_id") for e in events if e.get("user_id")}
    anon = sum(1 for e in events if not e.get("user_id"))
    return len(known) + anon


def _out(verdict, reason, eligible_user_count=0, eligible_count=0,
         excluded_dev_count=0, observed=None, dev_canary=None):
    return {
        "verdict": verdict,
        "family": VERDICT_FAMILY[verdict],
        "reason": reason,
        "eligible_user_count": eligible_user_count,
        "eligible_count": eligible_count,
        "excluded_dev_count": excluded_dev_count,
        "observed_production_releases": observed or [],
        "dev_canary": dev_canary or {},
    }


# ---- create-path decision (issue #1218) ------------------------------------
#
# Path A of the routine (a brand-new Sentry fingerprint with no GitHub issue) had
# NO environment gate -- it created a ticket for every new fingerprint, so dev-only,
# self-healed, single-event errors from the founder's dogfood machine became tracked
# issues (#1192-#1215). `decide_create` is the create-path sibling of `decide()`. It
# deliberately does NOT reuse `decide()`: that one is reopen-shaped (built around
# closed_at + post-close partitioning); a create decision has no close boundary and a
# different question ("should this exist at all"). Both share the `is_development()`
# dev-detector -- the single authority for "is this dev" -- and the same fail-open
# philosophy: anything we cannot PROVE is dev-only-and-self-healed becomes a VISIBLE
# create, never a silent drop.
#
# The #2194 duplicate gate is the documented exception, on a different axis
# (see decide_create): an unprovable DUPLICATE STATE never fails open to create --
# refusing a duplicate costs no visibility (the open ticket is already on the
# board), and an unverifiable check returns `undecidable` (run-digest line),
# which is neither a create nor a silent suppression.

# Create-path verdict -> action family. The routine Path A branches on `family`.
#   create  : file the GitHub issue (real production signal, untagged dev fatal, or
#             fail-open on unclassifiable input).
#   suppress: do NOT file; deliberate fault-injection noise (every event synthetic).
#   digest  : do NOT file; list the fingerprint in the run-summary DEV_DIGEST so the
#             founder still sees it at a glance (the dev-only self-healed class).
CREATE_VERDICT_FAMILY = {
    "create": "create",
    "create-dev-fatal": "create",
    "suppress-synthetic": "suppress",
    "digest-dev-only": "digest",
    # #2194 duplicate axis. `refuse`: an open issue already tracks this
    # fingerprint -- creating a second one IS the bug. `undecidable`: the
    # duplicate state was not established (check absent/errored/skipped) --
    # neither create nor suppress; surfaced in the run digest like every other
    # non-ticketed outcome, so a human sees it.
    "refuse-duplicate": "refuse",
    "undecidable": "digest",
    # #5299 (policy_version 2 only): a development-only crash is a run-digest line,
    # not an issue (founder 2026-12-09: "No issue, line in digest"). Replaces
    # `create-dev-fatal` under v2; the legacy path still returns `create-dev-fatal`.
    "digest-dev-fatal": "digest",
    # #5300 (policy_version 3, `--create` only, after a Part 1 `create`):
    # `hold-on-closed`: an earlier bot link names one closed issue whose fix commit no
    # observed production release contains yet; digest line plus a receipt comment on
    # that closed issue, no new issue (founder 2026-12-10). `digest-old-release`:
    # every production event is on a release older than the second-newest tag, no
    # crash; digest line only. Both end as digest lines the founder reads in #5306.
    "hold-on-closed": "digest",
    "digest-old-release": "digest",
}

# Create-path verdicts that SUPPRESS a ticket (do not create). On a truncated event
# list (the fetch hit the page cap with more pages pending) a hidden later page could
# carry a real production/fatal event, so any of these must fail OPEN (downgrade to
# create) when `events_truncated` is set -- mirrors the reopen gate's `_HOLD_VERDICTS`.
# The #2194 duplicate-axis verdicts are deliberately ABSENT from this set: they do
# not rest on the event list at all (decided before it is read), so `events_truncated`
# has no upgrade path into them -- in particular `undecidable` can never become
# `create`, by construction.
_CREATE_SUPPRESSING_VERDICTS = {"suppress-synthetic", "digest-dev-only", "digest-dev-fatal"}

# Duplicate-check states (issue #2194) -- the REQUIRED `duplicate_check` input to
# `decide_create`, i.e. the outcome of the routine's Step 2 marker search for the
# shortId. This gate is pure and cannot see GitHub; the routine ran the search and
# must hand it the result. A skipped check is indistinguishable from an absent
# one, and both must be treated as "could not verify" -- never as "none found".
_DUP_CHECK_OPEN = "open_found"
_DUP_CHECK_NONE = "none_found"
_DUP_CHECK_UNKNOWN = "unknown"


def _duplicate_check_state(data: dict) -> str:
    """Normalise the REQUIRED `duplicate_check` input (#2194) to a state string.

    Only the three documented spellings are recognised, after strip().lower()
    (the same leniency `close_class` gets). Anything else -- absent, null,
    non-string, or a typo -- returns "unknown". That direction is deliberate:
    "unknown" is the one state that can never become `create`, so a broken,
    misspelt, or skipped check always lands in the safe direction.
    """
    v = data.get("duplicate_check")
    if not isinstance(v, str):
        return _DUP_CHECK_UNKNOWN
    v = v.strip().lower()
    if v in (_DUP_CHECK_OPEN, _DUP_CHECK_NONE, _DUP_CHECK_UNKNOWN):
        return v
    return _DUP_CHECK_UNKNOWN


def _effective_level(event: dict, issue_level) -> str | None:
    """Per-event `level`, falling back to the issue/latest-event level Path A reads.

    Returns the lowercased level string, or None when neither is present/usable. None
    means 'cannot classify' -> the caller fails OPEN to create, never digests."""
    for src in (event.get("level"), issue_level):
        if isinstance(src, str) and src.strip():
            return src.strip().lower()
    return None


def decide_create(data: dict) -> dict:
    """Create-path eligibility gate (#1218; duplicate guard #2194).

    Input (JSON): {events: [{environment, build_type, release, level, synthetic,
    user_id, dateCreated}], issue_level, events_truncated, duplicate_check}.
    `issue_level` is the aggregate/latest-event level Path A severity already reads --
    the per-event `level` fallback. Operates over the event LIST (not a scalar) so a
    multi-event fingerprint partitions correctly. `events_truncated` is the event-list
    completeness flag (REQUIRED by the #1218 logic).

    `duplicate_check` is REQUIRED since #2194 -- the outcome of the routine's Step 2
    marker search for this shortId, because this gate is pure and cannot see GitHub:
      "open_found"  an OPEN issue carrying the shortId's marker exists
      "none_found"  the check ran and found no open issue for this shortId
      "unknown"     the check errored or was not run (a skipped check is absent,
                    and an absent check must be treated like an errored one, because
                    both are "I could not verify")
    Anything else -- missing, null, non-string, a typo -- is treated as "unknown";
    that is the only state a mis-piped input can land in, and it never creates.

    Output: {verdict, family, reason, dev_count, event_count};
    family in {create, suppress, digest, refuse}. Fails OPEN (create) on
    empty/unclassifiable input AND on a truncated event list (unread pages could hide
    a real event) -- but only AFTER the duplicate check above has passed: the
    event-axis fail-open default is `create`, the duplicate-axis one is
    `undecidable`.
    """
    if _policy_v3(data):
        return _decide_create_v3(data)
    if _policy_v2(data):
        return _decide_create_v2(data)
    events = data.get("events") if isinstance(data.get("events"), list) else []
    dev_count = sum(1 for e in events if isinstance(e, dict) and is_development(e))

    # ---- duplicate gate (#2194) -- decided before, and independent of, the events --
    #
    # This module's invariant is "anything unprovable stays visible, never silently
    # suppressed", and every fail-open branch in this file protects VISIBILITY.
    # The two outcomes below do not contradict it -- they are a different axis:
    #
    #   open_found -> refuse. Refusing a duplicate COSTS NO VISIBILITY: the
    #   fingerprint already has an open, visible ticket; a second issue only buries
    #   the first (#2194: eight duplicates in two days, seven P0-labelled, read as
    #   seven emergencies when it was three fingerprints).
    #
    #   unknown -> undecidable. NEITHER create NOR suppress. Failing open to create
    #   here would reproduce #2194 exactly -- an agent that skips Step 2 supplies
    #   nothing and gets the fail-open default. Failing closed to suppress would
    #   silently swallow a genuinely new fingerprint, the one outcome this module
    #   exists to prevent. So it is listed in the run digest ("could not check
    #   duplicates for {shortId}"): nothing hidden, a person told. Fail open to
    #   VISIBILITY, literally.
    #
    # The field is REQUIRED precisely so the enforcement does not depend on the
    # routine choosing to comply: a skipped Step 2 reaches this gate with nothing to
    # read and gets `undecidable`, not `create`. The prompt already said "never
    # assume 'no GitHub issue exists' on an error"; the 2026-08-16/17 runs show that
    # an instruction is not self-enforcing while a required input is.
    check = _duplicate_check_state(data)
    if check == _DUP_CHECK_OPEN:
        return _out_create("refuse-duplicate",
                           "open GitHub issue already exists for this shortId; refusing "
                           "to create a duplicate (the fingerprint is already visible "
                           "on the board)",
                           dev_count=dev_count, event_count=len(events))
    if check != _DUP_CHECK_NONE:
        return _out_create("undecidable",
                           "could not check duplicates (duplicate_check absent or "
                           "errored); neither create nor suppress -- run digest: "
                           "could not check duplicates for this shortId",
                           dev_count=dev_count, event_count=len(events))

    result = _decide_create_inner(data)
    # A digest/suppress decision is only valid on a PROVABLY COMPLETE event list. The
    # `events_truncated` flag is REQUIRED on the input and is this gate's ONLY
    # completeness signal -- unlike the reopen gate, which ALSO has _inputs_incomplete
    # (closed_at + per-event timestamps) as a second guard. So treat a MISSING flag as
    # "not proven complete" (default True) and downgrade any suppressing verdict to a
    # visible create, exactly as an explicit `events_truncated=true` does. A hidden
    # later page could carry a production or fatal event; fail open, never silent-suppress.
    if (result["verdict"] in _CREATE_SUPPRESSING_VERDICTS
            and _as_bool(data.get("events_truncated", True))):
        return _out_create(
            "create",
            f"cannot {result['family']} on a truncated event list "
            f"(unread pages could hide a production/fatal event); fail open",
            dev_count=result.get("dev_count", 0),
            event_count=result.get("event_count", 0))
    return result


def _decide_create_inner(data: dict) -> dict:
    events = data.get("events") if isinstance(data.get("events"), list) else []
    issue_level = data.get("issue_level")

    # No events (empty list / missing fetch / unparseable) -> fail OPEN to create.
    # Never silently drop a potential real issue (mirrors the reopen gate's invariant).
    if not events:
        return _out_create("create",
                           "no events to classify (empty / missing / fetch failure); fail open")

    dev = [e for e in events if is_development(e)]

    # 1. Any production (non-dev) event -> create. Real customer signal; create as today.
    if len(dev) < len(events):
        return _out_create("create",
                           "at least one production event; real signal, create as today",
                           dev_count=len(dev), event_count=len(events))

    # All events are dev from here. A `synthetic=true` event is a DELIBERATE
    # fault-injection test -- it never justifies a ticket, so exclude every synthetic
    # event from the dev signal and classify on the non-synthetic remainder. Excluding
    # here (not just in the all-synthetic branch) is what stops a tagged synthetic fatal
    # mixed with an untagged handled error from creating a ticket for a crash test
    # (Codex #1218 review).
    nonsynthetic = [e for e in events if not _as_bool(e.get("synthetic"))]

    # 2. Every event synthetic (no real signal left) -> suppress. Deliberate test noise.
    if not nonsynthetic:
        return _out_create("suppress-synthetic",
                           "all events dev and synthetic=true (deliberate fault-injection test)",
                           dev_count=len(dev), event_count=len(events))

    # The issue/latest-event level fallback is EXACT only for a single-event fingerprint
    # (latest == the only event). In a multi-event list, copying the latest level onto a
    # DIFFERENT event whose own level is missing could mask a fatal -> allow the fallback
    # only when the whole list is one event; otherwise a missing per-event level is
    # unclassifiable (None) and fails open at branch 5 (Codex #1218 review).
    allow_level_fallback = len(events) == 1
    levels = [_effective_level(e, issue_level if allow_level_fallback else None)
              for e in nonsynthetic]

    # 3. A non-synthetic (untagged) dev fatal -> create (dev canary). An untagged dev
    #    crash could be a real new-crash; fail toward visible. Synthetic fatals were
    #    excluded above, so this catches only genuine dev crashes.
    if any(lvl == "fatal" for lvl in levels):
        return _out_create("create-dev-fatal",
                           "untagged dev fatal; a real dev crash is canary-worthy, create",
                           dev_count=len(dev), event_count=len(events))

    # 4. All non-synthetic dev events are handled errors -> digest. The #1192-#1215
    #    class: handled, self-healed, no customer signal. No ticket.
    if all(lvl == "error" for lvl in levels):
        return _out_create("digest-dev-only",
                           "all-dev handled error, self-healed, no customer signal; digest not ticket",
                           dev_count=len(dev), event_count=len(events))

    # 5. The non-synthetic level set is not provably all-handled-error (mixed / warning /
    #    info / unknown) -> fail OPEN to create. We stay silent ONLY when we can PROVE
    #    the dev-only-self-healed class; anything else stays visible.
    return _out_create("create",
                       "dev events but level set not provably all-handled-error; fail open",
                       dev_count=len(dev), event_count=len(events))


def _out_create(verdict, reason, dev_count=0, event_count=0):
    return {
        "verdict": verdict,
        "family": CREATE_VERDICT_FAMILY[verdict],
        "reason": reason,
        "dev_count": dev_count,
        "event_count": event_count,
    }


# ---- freeze (AppHang) gate (issue #4908; one-freeze-issue rule 2026-12-04) ----
#
# Path A scored severity from Sentry `userCount` alone, so a freeze report with no
# EnviousWispr code in it (#4892: 31 users) became a P0 and a new issue although the
# freeze volume is already owned by #4604 (#4908). Founder rule 2026-12-04: freezes
# live on ONE issue (#4604). A new fingerprint whose events are ALL freezes (AppHang,
# no crash) gets its own issue only when real customers keep hitting it:
#   - no production event at all (our own development builds) -> `freeze-dev-only`
#     (family `digest-freeze`: no issue, no #4604 comment, one run-digest line);
#   - production, no in-app frame anywhere -> `freeze-no-app-frame` (route-freeze,
#     any user count, as #4908 shipped);
#   - production, in-app frame, fewer than FREEZE_OWN_ISSUE_MIN_PROD_USERS distinct
#     production users -> `freeze-few-users` (route-freeze);
#   - production, in-app frame (or a stack we cannot read), at least that many
#     production users -> `freeze-many-users` (family `score`: its own issue, today's
#     scoring). It differs from `score-as-today` only so the routine's one-event
#     first look knows the user count, not the event, decided it. Likewise
#     `freeze-dev-only-unconfirmed` (family `score`): development freezes only, but
#     the sample is not explicitly complete (`events_truncated` is not `false`).
# Anything that is not provably a freeze (a crash, fatal level, a non-AppHang
# event, an unrecognised environment, an unreadable event or page) scores as today,
# so a real crash can never hide behind this rule. User counting over-counts on
# doubt (an event with no identity is its own user; a truncated sample also takes
# the Sentry aggregate), so doubt files rather than hides.
# Plans: docs/feature-requests/issue-4908-*.md; this change: PR body of the
# one-freeze-issue change (2026-12-04).

FREEZE_OWN_ISSUE_MIN_PROD_USERS = 3

FREEZE_VERDICT_FAMILY = {
    "freeze-no-app-frame": "route-freeze",
    "freeze-few-users": "route-freeze",
    "freeze-dev-only": "digest-freeze",
    # founder 2026-12-15: a freeze earns its own issue only once the newest release has
    # it (#5351, #5352 and #5353 were filed from v2.6.1/v2.6.2 after v2.6.3 shipped).
    "freeze-old-release": "digest-freeze",
    "freeze-many-users": "score",
    "freeze-dev-only-unconfirmed": "score",
    "score-as-today": "score",
}

_ENTRY_BASENAME = "EnviousWisprApp.swift"
_ENTRY_FUNCTIONS = {"main", "EnviousWisprApp.$main"}


def _tag(event: dict, key: str):
    """Value of a Sentry `tags[]` entry (a list of {key,value}); None when absent."""
    tags = event.get("tags")
    if not isinstance(tags, list):
        return None
    for t in tags:
        if isinstance(t, dict) and t.get("key") == key:
            return t.get("value")
    return None


def _has_tag(event: dict, key: str) -> bool:
    tags = event.get("tags")
    return isinstance(tags, list) and any(isinstance(t, dict) and t.get("key") == key
                                          for t in tags)


def _is_entry_frame(frame: dict) -> bool:
    """The app entry point (`main` / `EnviousWisprApp.$main` in EnviousWisprApp.swift).

    Every main-thread hang and the SwiftUI app launch show these two frames, so they
    say nothing about which app code was running."""
    for key in ("filename", "absPath"):
        v = frame.get(key)
        if isinstance(v, str) and v.rsplit("/", 1)[-1] == _ENTRY_BASENAME:
            return frame.get("function") in _ENTRY_FUNCTIONS
    return False


def _has_app_evidence(frame: dict) -> bool:
    if _is_entry_frame(frame):
        return False
    if frame.get("inApp") is True:
        return True
    for key in ("filename", "absPath"):
        v = frame.get(key)
        if isinstance(v, str) and "Sources/" in v:
            return True
    return False


def _freeze_build(event, v2: bool = False, metrickit: bool = False) -> str | None:
    """'production', 'development', or None (unrecognised: scores as today).

    v2 (#5299): `v2_build`, the one v2 classifier; only a MetricKit hang may lack the
    build tag. Legacy (no opt-in) answers exactly as before."""
    release = _tag(event, "release")
    if not (isinstance(release, str) and release.strip()):
        return None
    if v2:
        # the same classifier as every other v2 gate; a contradiction scores as today
        return v2_build(_norm_event(event), metrickit=metrickit)
    env = _tag(event, "environment")
    build = _tag(event, "app.build_type")
    if env == "production" and build == "release":
        if is_development({"release": release, "environment": "production",
                           "build_type": "release"}):
            return "development"
        return "production"
    # Our development builds report environment=development (Debug or Release
    # configuration); a shipped app cannot. A production tag with a debug build is
    # conflicting evidence and scores as today.
    if env == "development" and build in ("debug", "release"):
        return "development"
    return None


def _freeze_user_key(event):
    """A stable identity for one production event, or None (counted as its own user).

    Prefers Sentry's `user.id` (the machine's installation id, or a random id per
    launch with usage metrics off: both can only over-count), then the PostHog join
    tag. The join tag is never preferred: two machines sharing one PostHog id would
    count as one user."""
    user = event.get("user")
    if isinstance(user, dict):
        uid = user.get("id")
        if isinstance(uid, (str, int)) and not isinstance(uid, bool) and str(uid).strip():
            return "u:" + str(uid).strip()
    v = _tag(event, "analytics.distinct_id")
    if isinstance(v, str) and v.strip():
        return "a:" + v.strip()
    return None


_METRICKIT_HANG = "mx_hang_diagnostic"


def _is_metrickit_hang(event) -> bool:
    """Every exception value carries the MetricKit hang mechanism (#5022, #5299)."""
    entries = event.get("entries") if isinstance(event, dict) else None
    if not isinstance(entries, list):
        return False
    for en in entries:
        if isinstance(en, dict) and en.get("type") == "exception":
            data = en.get("data")
            values = data.get("values") if isinstance(data, dict) else None
            if isinstance(values, list) and values:
                return all(isinstance(v, dict) and isinstance(v.get("mechanism"), dict)
                           and v["mechanism"].get("type") == _METRICKIT_HANG
                           for v in values)
    return False


def _freeze_event(event, issue_level, v2: bool = False):
    """Classify ONE event. Returns (reason, build, app_frame): `reason` is None when the
    event is provably a freeze (AppHang, no crash signal) from a recognised build;
    otherwise a short reason and the whole set scores as today. `app_frame` is True
    when an in-app frame is present OR the stack cannot prove its absence."""
    if not isinstance(event, dict):
        return "event is not an object", None, True
    hang_mechs = ("AppHang", _METRICKIT_HANG) if v2 else ("AppHang",)
    build = _freeze_build(event, v2=v2, metrickit=v2 and _is_metrickit_hang(event))
    if build is None:
        return "build is neither a recognised production nor development build", None, True
    # fatal anywhere means crash territory
    for lvl in (event.get("level"), _tag(event, "level"), issue_level):
        if isinstance(lvl, str) and lvl.strip().lower() == "fatal":
            return "fatal level", build, True
    entries = event.get("entries")
    if not isinstance(entries, list):
        return "no entries", build, True
    if not all(isinstance(e, dict) for e in entries):
        return "an entry is not an object", build, True
    exc = [e for e in entries if e.get("type") == "exception"]
    if len(exc) != 1:
        return "not exactly one exception entry", build, True
    data = exc[0].get("data")
    values = data.get("values") if isinstance(data, dict) else None
    if not isinstance(values, list) or not values:
        return "no exception values", build, True
    app_frame = False
    for v in values:
        if not isinstance(v, dict):
            return "exception value is not an object", build, True
        mech = v.get("mechanism")
        if not isinstance(mech, dict) or mech.get("type") not in hang_mechs:
            return "not an AppHang", build, True
        meta = mech.get("meta")
        if meta is not None:
            # crash metadata is judged by KEY PRESENCE; an unreadable `meta` cannot
            # prove the absence of a signal or Mach exception
            if not isinstance(meta, dict):
                return "mechanism meta is not an object", build, True
            if "signal" in meta or "mach_exception" in meta:
                return "crash metadata present", build, True
        # From here the value is a freeze. The stack only decides app_frame; a stack
        # we cannot read counts as an app frame (the visible part proves nothing).
        st = v.get("stacktrace")
        frames = st.get("frames") if isinstance(st, dict) else None
        if not isinstance(frames, list) or not frames or st.get("framesOmitted"):
            app_frame = True
            continue
        for f in frames:
            if not isinstance(f, dict) or not isinstance(f.get("inApp"), bool):
                app_frame = True
            elif _has_app_evidence(f):
                app_frame = True
    return None, build, app_frame


def _valid_count(v):
    return v if isinstance(v, int) and not isinstance(v, bool) and v >= 0 else None


def decide_freeze(data: dict) -> dict:
    """Freeze gate; see `_decide_freeze_core`. v2 (#5299) adds `release`: the newest
    event's release (by `dateCreated`; the first event when no time parses), or None
    when it has none (the routine then falls back to the issue's lastRelease, then
    the literal `unknown`)."""
    out = _decide_freeze_core(data)
    if _policy_v2(data):
        out["release"] = _newest_release(data.get("events"))
    return out


def _newest_release(events):
    if not isinstance(events, list):
        return None
    evs = [e for e in events if isinstance(e, dict)]
    if not evs:
        return None
    dated = [(_parse_iso(e.get("dateCreated")), i) for i, e in enumerate(evs)]
    known = [(d, i) for d, i in dated if d is not None]
    newest = evs[max(known)[1]] if known else evs[0]
    rel = _tag(newest, "release")  # the release TAG (plan §3.1); no other source
    return rel if isinstance(rel, str) and rel.strip() else None


def _decide_freeze_core(data: dict) -> dict:
    """Freeze gate (#4908; one-freeze-issue rule 2026-12-04). Input (JSON):
    {events: [<full Sentry event>...], events_truncated, events_unreadable,
    issue_level, issue_user_count}. Output: {verdict, family, severity_cap, reason,
    event_count, prod_users}. `prod_users` is the distinct production users SEEN in the
    events; the decision uses that count, raised on a truncated sample. `issue_user_count` is the Sentry aggregate `userCount`
    (lifetime, includes development); it is used only when the sample is truncated,
    and then only to raise the count."""
    if not isinstance(data, dict):
        return _out_freeze("score-as-today", "input is not an object")
    if _as_bool(data.get("events_unreadable", False)):
        return _out_freeze("score-as-today", "events unreadable (a page failed)")
    events = data.get("events")
    if not isinstance(events, list) or not events:
        return _out_freeze("score-as-today", "no events to classify")
    issue_level = data.get("issue_level")
    v2 = _policy_v2(data)
    prod_keys, prod_anon, prod_events, any_app = set(), 0, 0, False
    prod = []
    for i, e in enumerate(events):
        why, build, app_frame = _freeze_event(e, issue_level, v2=v2)
        if why is not None:
            return _out_freeze("score-as-today", f"event {i}: {why}", len(events))
        if build == "production":
            prod_events += 1
            prod.append(e)
            any_app = any_app or app_frame
            key = _freeze_user_key(e)
            if key is None:
                prod_anon += 1
            else:
                prod_keys.add(key)
    n = len(events)
    # completeness must be stated as JSON false; anything else is incomplete
    truncated = data.get("events_truncated") is not False
    if prod_events == 0:
        if truncated:
            # older events were not read (or completeness is not stated): a
            # production report may hide there. Not final on the routine's first look.
            return _out_freeze("freeze-dev-only-unconfirmed",
                               "development freezes only, but the sample is not known "
                               "to be complete", n)
        return _out_freeze("freeze-dev-only",
                           "every event is a freeze from a development build", n)
    users = seen = len(prod_keys) + prod_anon
    if truncated:
        agg = _valid_count(data.get("issue_user_count"))
        if agg is None:
            # more events exist and their users are unknown: assume enough users
            users = max(users, FREEZE_OWN_ISSUE_MIN_PROD_USERS)
        else:
            users = max(users, agg)
    if not any_app:
        return _out_freeze("freeze-no-app-frame",
                           "every production event is a freeze with no in-app frame "
                           "beyond the app entry point", n, seen)
    if users < FREEZE_OWN_ISSUE_MIN_PROD_USERS:
        return _out_freeze("freeze-few-users",
                           f"every event is a freeze; {users} production user(s), under "
                           f"{FREEZE_OWN_ISSUE_MIN_PROD_USERS}", n, seen)
    old = _freeze_old_releases(data, prod)
    if old:
        releases, newest = old
        out = _out_freeze("freeze-old-release",
                          f"freeze only on {', '.join(releases)}; files if seen on {newest}",
                          n, seen)
        out.update({"old_releases": releases, "newest_release": newest})
        return out
    return _out_freeze("freeze-many-users",
                       f"freeze with an in-app frame from {users} production users", n,
                       seen)


def _freeze_old_releases(data: dict, prod_events: list):
    """([release tags seen], newest tag) when EVERY production event is on a release
    older than the newest stable tag, else None (the freeze scores as before).

    Opt-in by input: without `refs_ok: true` and a readable `release_tags` list the
    gate answers as before, so a merged helper changes nothing until the prompt that
    sends them is deployed. An event list not proven complete, or a release that is
    missing, conflicting or not a known tag, is doubt, and doubt files."""
    if data.get("refs_ok") is not True or _incomplete_event_list(data) is not None:
        return None
    catalog = _tag_catalog(data.get("release_tags"))
    if not catalog:
        return None
    tags = {t for _, t in catalog}
    seen = set()
    for e in prod_events:
        rel = _v3_release(e, tags)
        if rel is None:
            return None
        seen.add(rel)
    newest = catalog[-1][1]
    if not seen or newest in seen:
        return None
    return sorted(seen, key=_vt), newest


def _out_freeze(verdict, reason, event_count=0, prod_users=0):
    return {
        "verdict": verdict,
        "family": FREEZE_VERDICT_FAMILY[verdict],
        "severity_cap": "P3" if FREEZE_VERDICT_FAMILY[verdict] == "route-freeze" else None,
        "reason": reason,
        "event_count": event_count,
        "prod_users": prod_users,
    }


# ---- policy_version 2 (issue #5299) ------------------------------------------
#
# The TIK routine clones the default branch on every run, so a merged helper is
# live before the matching prompt is deployed (plan #5299 §2.5 premise P1, not
# verified). Every #5299 behavior is therefore opt-in: a caller that does not pass
# the integer `policy_version: 2` reaches the legacy functions above unchanged,
# before any v2 normalization, and gets byte-identical output. The new prompt
# passes it on every call. Rollback = re-save the old prompt.
#
# What v2 adds:
#   - `_field`: reads raw Sentry events (tags[], user.id, release {"version"}), so
#     the routine no longer hand-copies tags into top-level fields (audit class N3:
#     development builds filed because a hand-copied field was missing).
#   - `digest-dev-fatal`: a development-only crash is a digest line, not an issue.
#   - `score_severity`: one scorer for Path A, B and C (audit class N6: P0 from a
#     single user because `level=fatal` alone made P0).

POLICY_V2 = 2
# #5300 Part 2. Accepted ONLY by `--create` (a second call after a Part 1 `create`)
# and `--link-route`; every other mode keeps reading 3 as legacy. Version 3 always
# computes the exact version 2 result first and can change only a `create`.
POLICY_V3 = 3

# Severity thresholds (founder 2026-12-09: "P0 needs 3+ people"). Identities are
# distinct observed `user.id` values; an event with no identity is counted as its
# own person for P1/P2 (over-count on doubt, as `_distinct_users` does) but never
# toward P0, so a missing id can never manufacture an emergency.
P0_FATAL_MIN_IDENTITIES = 3
P0_ANY_MIN_IDENTITIES = 10
P1_MIN_PEOPLE = 3
P1_MIN_EVENTS = 20
P2_MIN_PEOPLE = 2
P2_MIN_EVENTS = 5

_TAG_ALIASES = {"build_type": "app.build_type", "user_id": "user.id"}


def _policy_v2(data) -> bool:
    """True only for the integer 2 (not True, not "2", not 2.0)."""
    if not isinstance(data, dict):
        return False
    v = data.get("policy_version")
    return type(v) is int and v == POLICY_V2


def _policy_v3(data) -> bool:
    """True only for the integer 3 (#5300)."""
    if not isinstance(data, dict):
        return False
    v = data.get("policy_version")
    return type(v) is int and v == POLICY_V3


def _nonempty(v) -> bool:
    return v is not None and not (isinstance(v, str) and not v.strip())


_BUILD_KEYS = ("environment", "build_type")
_UNREADABLE = "<unreadable>"   # matches no proof: the event is unclassified


def _field(event: dict, key: str):
    """Build evidence (`environment`, `build_type`) is checked across both sources: a
    tag that is present but not a string, or a top-level value that contradicts the
    tag, reads as `_UNREADABLE`, never as absent, so it proves neither production nor
    development."""
    v = _field_value(event, key)
    if key in _BUILD_KEYS and isinstance(event, dict):
        raw = event.get(key)
        if raw is not None and not isinstance(raw, str):
            return _UNREADABLE   # a malformed top-level value is never erased to absent
        name = _TAG_ALIASES.get(key, key)
        if _has_tag(event, name):
            t = _tag(event, name)
            if not (isinstance(t, str) and t.strip()):
                return _UNREADABLE
            if v is not None and str(v).strip().lower() != t.strip().lower():
                return _UNREADABLE
    return v


def _field_value(event: dict, key: str):
    """Top-level value if set, else the Sentry `tags[]` value (v2 only).

    `build_type` falls back to the `app.build_type` tag; `user_id` to `user.id` (the
    event's `user` object, then the tag); `release` accepts the full event's
    `{"version": ...}` object."""
    if not isinstance(event, dict):
        return None
    v = event.get(key)
    if key == "release" and isinstance(v, dict):
        v = v.get("version")
    if key != "synthetic" and not _scalar(v):
        v = None  # one validation for every source: a string or an integer, nothing else
    if key == "user_id" and not _nonempty(v):
        user = event.get("user")
        if isinstance(user, dict) and _scalar(user.get("id")):
            v = user.get("id")
    if _nonempty(v):
        return str(v).strip() if _scalar(v) else v
    t = _tag(event, _TAG_ALIASES.get(key, key))
    if t is None and key in _TAG_ALIASES:
        t = _tag(event, key)
    if key != "synthetic" and not (isinstance(t, (str, int)) and not isinstance(t, bool)):
        return None  # a tag value of true/false/null/object is no value
    return str(t).strip() if _nonempty(t) else None


def _scalar(v) -> bool:
    return isinstance(v, (str, int)) and not isinstance(v, bool)


def _norm_event(event) -> dict:
    """A raw or reshaped event as the flat dict the legacy gates read."""
    if not isinstance(event, dict):
        return {}
    out = {k: _field(event, k) for k in
           ("release", "environment", "build_type", "user_id", "level", "synthetic")}
    out["dateCreated"] = event.get("dateCreated")
    # carried so every v2 gate applies the same MetricKit build-tag exception
    out["metrickit"] = event.get("metrickit") is True or _is_metrickit_hang(event)
    return out


def v2_build(e: dict, metrickit: bool = False) -> str | None:
    """The ONE v2 build classifier (#5299): 'production', 'development' or None.

    Input is a flat event from `_norm_event`, where malformed or contradicting build
    evidence already reads `_UNREADABLE`. Production needs environment=production, an
    explicit release build and no dev release string; a missing build tag is allowed
    only for a MetricKit hang (the SDK sends none). Every real crash event in the
    2026-12-10 backtest (872 of 872) carried the tag. Development needs
    environment=development, or no environment with a debug build or dev release.
    Anything else, including any contradiction, is None: it proves nothing."""
    env = (e.get("environment") or "").strip().lower()
    bt = (e.get("build_type") or "").strip().lower()
    rel = e.get("release")
    rel = rel.lower() if isinstance(rel, str) else ""
    if _UNREADABLE in (env, bt):
        return None
    dev_rel = "-dev" in rel or bool(_DEV_SUFFIX_RE.search(rel))
    if env == "production":
        if not dev_rel and (bt == "release" or (bt == "" and metrickit)):
            return "production"
        return None
    if env == "development":
        return "development" if bt in ("debug", "release") or (bt == "" and metrickit) else None
    if env == "" and bt != "release" and (bt == "debug" or dev_rel):
        return "development"
    return None


def _proven_production(e: dict) -> bool:
    return v2_build(e, metrickit=e.get("metrickit") is True) == "production"


def _proven_development(e: dict) -> bool:
    return v2_build(e, metrickit=e.get("metrickit") is True) == "development"


def _recent_set(recent_releases):
    """Normalized versions of the recent release tags, or None when not supplied."""
    if not isinstance(recent_releases, list):
        return None
    vs = {normalize_version(r) for r in recent_releases if isinstance(r, str)}
    vs.discard(None)
    return vs or None


def score_severity(events, recent_releases=None) -> dict:
    """One severity scorer for Path A, B and C (#5299).

    `events` are non-development, non-synthetic flat events (`release`, `user_id`,
    `level`, `environment`, `build_type`). Each event's OWN level is used; an aggregate
    level is never copied onto events.
    Cohort and every `prod_*` counter use PROVEN production events only
    (`_proven_production`). Cohort = proven production on a recent release; with none
    there, all proven production capped at P2 (an old-release tail is not an emergency
    on today's build); unknown recency is never called recent (capped P2, recent
    counters null). With no proven production event at all, the unproven events are
    scored capped at P2 so they stay visible without counting as customer impact."""
    events = [e for e in events if isinstance(e, dict)]
    proven = [e for e in events if _proven_production(e)]
    recent = _recent_set(recent_releases)
    recent_ev = ([e for e in proven if normalize_version(e.get("release")) in recent]
                 if recent is not None else None)
    if not proven:
        cohort, basis, cap = events, "no proven production events; capped P2", "P2"
    elif recent is None:
        cohort, basis, cap = proven, "recent releases unknown; all production, capped P2", "P2"
    elif recent_ev:
        cohort, basis, cap = recent_ev, "production events on recent releases", None
    else:
        cohort, basis, cap = proven, "no recent-release events; all production, capped P2", "P2"
    ids = {e.get("user_id") for e in cohort if _nonempty(e.get("user_id"))}
    anon = sum(1 for e in cohort if not _nonempty(e.get("user_id")))
    people = len(ids) + anon
    n = len(cohort)
    fatal = any(_is_fatal(e) for e in cohort)
    if ((fatal and len(ids) >= P0_FATAL_MIN_IDENTITIES)
            or len(ids) >= P0_ANY_MIN_IDENTITIES):
        sev = "P0"
    elif fatal or people >= P1_MIN_PEOPLE or n >= P1_MIN_EVENTS:
        sev = "P1"
    elif people >= P2_MIN_PEOPLE or n >= P2_MIN_EVENTS:
        sev = "P2"
    else:
        sev = "P3"
    if cap == "P2" and sev in ("P0", "P1"):
        sev = "P2"
    rel = [(normalize_version(e.get("release")), e.get("release")) for e in proven]
    rel = [r for r in rel if r[0] is not None]
    return {
        "severity": sev,
        "severity_basis": basis,
        "prod_users_recent": _distinct_users(recent_ev) if recent_ev is not None else None,
        "prod_events_recent": len(recent_ev) if recent_ev is not None else None,
        "prod_users_all": _distinct_users(proven),
        "max_prod_release": max(rel)[1] if rel else None,
    }


def _is_fatal(e: dict) -> bool:
    lvl = e.get("level")
    return isinstance(lvl, str) and lvl.strip().lower() == "fatal"


def decide_severity(data: dict) -> dict:
    """`--severity` (#5299): score a production event sample. Path B uses only this.

    Input: {policy_version: 2, events: [raw or flat events], recent_releases: [...]}
    or, when the event list could not be fetched, {policy_version: 2,
    events_unavailable: true, latest_event: <the raw latest event, or null>}: severity
    is then provisional, P1 only when that one event is a PROVEN production fatal
    (same proof as the scorer: production env, release build, no dev release) and P2
    otherwise, never P0 (P0 is never inferred from missing evidence)."""
    if not _policy_v2(data):
        return {"severity": None, "reason": "policy_version 2 required"}
    if _as_bool(data.get("events_unavailable")):
        latest = _norm_event(data.get("latest_event"))
        sev = "P1" if latest and _proven_production(latest) and _is_fatal(latest) \
            and not _as_bool(latest.get("synthetic")) else "P2"
        return {"severity": sev, "severity_basis": "severity provisional: events unavailable",
                "prod_users_recent": None, "prod_events_recent": None,
                "prod_users_all": None, "max_prod_release": None}
    events = data.get("events")
    if not isinstance(events, list):
        return {"severity": None, "reason": "events not provided as a list"}
    if not _usable_sample(events):
        # an empty or unreadable sample never replaces an existing priority
        return {"severity": None, "reason": "event sample empty or unreadable"}
    out = score_severity(_severity_input([_norm_event(e) for e in events]),
                         data.get("recent_releases"))
    out["reason"] = out["severity_basis"]
    return out


def _usable_sample(events) -> bool:
    """A non-empty list whose every event carries a readable release, environment,
    build type or level (#5299). An unreadable marker is not evidence."""
    return isinstance(events, list) and bool(events) and all(
        isinstance(e, dict) and any(
            _norm_event(e).get(k) not in (None, _UNREADABLE)
            for k in ("release", "environment", "build_type", "level"))
        for e in events)


def _unclassified(e: dict) -> bool:
    """Neither proven production nor proven development (unknown or conflicting)."""
    return not _proven_production(e) and not _proven_development(e)


def _decide_create_v2(data: dict) -> dict:
    """v2 create gate: raw events, `digest-dev-fatal`, and severity outputs.

    The legacy gate runs on normalized events; its development-only outcomes stand
    only when every non-synthetic event is PROVEN development. Unknown or conflicting
    build evidence (e.g. a production environment with a debug build) never proves a
    digest: the report is created, as today."""
    raw = data.get("events") if isinstance(data.get("events"), list) else []
    flat = dict(data)
    flat.pop("policy_version", None)
    flat["events"] = [_norm_event(e) for e in raw]
    events = flat["events"]
    nonsynthetic = [e for e in events if not _as_bool(e.get("synthetic"))]
    gate_in = dict(flat)
    if nonsynthetic and len(nonsynthetic) < len(events):
        # synthetic (fault-injection) events never decide whether real events are
        # development-only: the legacy gate classifies the non-synthetic remainder;
        # the latest-event level fallback is exact only for a one-event fingerprint
        gate_in["events"] = nonsynthetic
        if len(events) != 1:
            gate_in["issue_level"] = None
    result = decide_create(gate_in)  # legacy gate on normalized events
    if result["verdict"] not in ("refuse-duplicate", "undecidable"):
        result["dev_count"] = sum(1 for e in events if _proven_development(e))
        result["event_count"] = len(events)
    complete = data.get("events_truncated") is False or (
        isinstance(data.get("events_truncated"), str)
        and data["events_truncated"].strip().lower() == "false")
    dev_only = result["verdict"] in ("digest-dev-only", "create-dev-fatal")
    if dev_only and not all(_proven_development(e) for e in nonsynthetic):
        result = _out_create("create",
                             "build evidence unknown or conflicting; not proven "
                             "development-only, create",
                             dev_count=result["dev_count"], event_count=result["event_count"])
    elif dev_only and not complete:
        # a digest needs the sample stated complete (JSON false); null, "unknown" or a
        # missing flag is not proof, so the report stays visible
        result = _out_create(
            "create",
            "cannot digest: the event list is not stated complete (unread pages could "
            "hide a production/fatal event); fail open",
            dev_count=result["dev_count"], event_count=result["event_count"])
    elif result["verdict"] == "create-dev-fatal":
        # every non-synthetic event PROVEN development, at least one fatal
        result = _out_create("digest-dev-fatal",
                             "development-only crash; run-digest line, not an issue",
                             dev_count=result["dev_count"], event_count=result["event_count"])
    if not _usable_sample(raw):
        # same check as --severity: unreadable events never set a real severity
        result.update({"severity": "P2",
                       "severity_basis": "severity provisional: event sample unreadable",
                       "prod_users_recent": None, "prod_events_recent": None,
                       "prod_users_all": None, "max_prod_release": None})
        return result
    result.update(score_severity(_severity_input(flat["events"]),
                                 data.get("recent_releases")))
    return result


# ---- policy_version 3: closed-link hold and old-release wait (#5300) ----------
#
# Founder 2026-12-10: "The goal is less GitHub issues. Especially the type of GitHub
# issues that would be immediately closed. I think we can add comment on already
# closed issues. If it's a new issue or if a solution is pending release then it
# shouldn't be re-opening things. It should know to wait till the new launch." Two
# leads decide here, as the founder chose ("Keep my idea", 2026-12-10): one earlier
# bot link to a closed issue, and release age. Every held report is a digest line.
# Anything unknown, conflicting or incomplete keeps the Part 1 `create`.

_CANONICAL_TAG_RE = re.compile(r"^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$")
_FULL_SHA_RE = re.compile(r"^[0-9a-f]{40}$")
_KNOWN_LEVELS = {"fatal", "error", "warning", "info", "debug"}


def _tag_catalog(tags):
    """Distinct canonical `vMAJOR.MINOR.PATCH` tags in NUMERIC order, as
    [(version tuple, tag)], or None when not a list or any entry is not one."""
    if not isinstance(tags, list):
        return None
    seen = {}
    for t in tags:
        m = _CANONICAL_TAG_RE.match(t) if isinstance(t, str) else None
        if not m:
            return None   # step 0 passes only stable tags; anything else is a broken list
        seen[tuple(int(x) for x in m.groups())] = t
    return sorted(seen.items())


_MISSING = object()
_BAD = object()
# Every source v3 reads for one field: the top-level key and EVERY tag of these
# names (a tag list can repeat a key). Codex review r1-r2 found the same class three
# times (a second tag, a malformed top-level value, a suffix stripped before the
# comparison), so v3 checks the whole class once: all sources present for a field
# must be readable strings and must agree, before any normalization (#5300).
_V3_SOURCES = {"level": ("level",), "release": ("release",), "environment": ("environment",),
               "build_type": ("app.build_type", "build_type"), "synthetic": ("synthetic",)}


def _v3_field(raw: dict, key: str):
    """The one agreed raw string for `key`, `_MISSING` when no source has it, or
    `_BAD` when a present source is not a nonempty string or two sources disagree
    (compared after strip; case-insensitively except the release)."""
    vals = []
    top = raw.get(key)
    if key == "release" and isinstance(top, dict):
        top = top.get("version")
        top = _BAD if top is None else top   # a release object without a version
    if top is not None:
        vals.append(top)
    tags = raw.get("tags")
    if tags is not None and not isinstance(tags, list):
        return _BAD
    for t in tags or []:
        if not isinstance(t, dict):
            return _BAD
        if t.get("key") in _V3_SOURCES[key]:
            vals.append(t.get("value"))
    if not vals:
        return _MISSING
    if any(not (isinstance(v, str) and v.strip()) for v in vals):
        return _BAD
    norm = {v.strip() if key == "release" else v.strip().lower() for v in vals}
    return norm.pop() if len(norm) == 1 else _BAD


def _v3_consistent(raw: dict) -> bool:
    return all(_v3_field(raw, k) is not _BAD for k in _V3_SOURCES)


def _v3_level(raw: dict):
    """The event's own level, or None when missing, conflicting or unrecognized."""
    v = _v3_field(raw, "level")
    return v if isinstance(v, str) and v in _KNOWN_LEVELS else None


_STABLE_RELEASE_RE = re.compile(
    r"^(?:com\.enviouswispr\.app@)?v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$")


_CRASH_MECHANISMS = {"mach", "signal", "nsexception", "cpp_exception"}


def _v3_crash_signal(raw: dict) -> bool:
    """True when the event is, or may be, a crash: a fatal level anywhere, a
    `handled` tag other than yes, a crash `mechanism` tag, a crashed thread, an
    exception value with `handled: false`, a crash mechanism type, or `signal` /
    `mach_exception` crash metadata (judged by key presence, as the freeze gate does).
    Unreadable exception data counts as a crash: it cannot prove the absence of one."""
    lvls = [raw.get("level")] + [t.get("value") for t in raw.get("tags") or []
                                 if isinstance(t, dict) and t.get("key") == "level"]
    if any(isinstance(v, str) and v.strip().lower() == "fatal" for v in lvls):
        return True
    # Every place Sentry records a crash, checked together (codex review r1-r12
    # found them one at a time): event and tag level, the `handled` and `mechanism`
    # tags, each exception mechanism, and each thread's `crashed` flag. In the 872
    # saved backtest events `crashed: true` and tag `handled: no` matched exactly.
    for t in raw.get("tags") or []:
        if not isinstance(t, dict):
            return True
        k, v = t.get("key"), t.get("value")
        if k == "handled" and not (isinstance(v, str) and v.strip().lower() == "yes"):
            return True
        if k == "mechanism" and (not isinstance(v, str) or v.strip().lower() in _CRASH_MECHANISMS):
            return True
    entries = raw.get("entries")
    if not isinstance(entries, list):
        return True   # missing or unreadable entries cannot rule out a crash
    for e in entries:
        if not isinstance(e, dict):
            return True
        et = e.get("type")
        if not isinstance(et, str):
            return True   # an untyped entry may hold crash data we cannot place
        if et == "threads":
            data = e.get("data")
            threads = data.get("values") if isinstance(data, dict) else None
            if not isinstance(threads, list):
                return True
            for th in threads:
                if not isinstance(th, dict) or th.get("crashed", False) is not False:
                    return True   # crashed, or an unreadable flag
            continue
        if et != "exception":
            continue
        data = e.get("data")
        values = data.get("values") if isinstance(data, dict) else None
        if not isinstance(values, list) or not values:
            return True
        for v in values:
            if not isinstance(v, dict):
                return True
            mech = v.get("mechanism")
            if mech is None:
                continue
            if not isinstance(mech, dict):
                return True
            h = mech.get("handled")
            if h is False or (h is not None and not isinstance(h, bool)):
                return True   # unhandled, or an unreadable answer
            t = mech.get("type")
            if t is not None and not isinstance(t, str):
                return True
            if isinstance(t, str) and t.strip().lower() in _CRASH_MECHANISMS:
                return True
            meta = mech.get("meta")
            if meta is not None and (not isinstance(meta, dict)
                                     or "signal" in meta or "mach_exception" in meta):
                return True
    return False


def _v3_release(raw: dict, catalog_tags: set):
    """The event's release as its catalog tag `vA.B.C`, or None when missing,
    conflicting, not a plain stable version (a `-dev` or `-N-g<hash>` build is not
    one), or not a tag in the catalog."""
    v = _v3_field(raw, "release")
    m = _STABLE_RELEASE_RE.match(v) if isinstance(v, str) else None
    if not m:
        return None
    tag = "v%d.%d.%d" % tuple(int(x) for x in m.groups())
    return tag if tag in catalog_tags else None


def _incomplete_event_list(data: dict) -> str | None:
    """Why `events` is not proven to be EVERY event of the Sentry issue, or None when it
    is. Shared by step 6.6 and the freeze gate's newest-release check."""
    if data.get("events_truncated") is not False:
        return "event list not stated complete (JSON false)"
    raw = data.get("events")
    if not isinstance(raw, list) or not raw:
        return "no readable events"
    # Reading the last page does not prove Sentry returned every event; the Sentry
    # issue's own `count` must equal the events we hold (codex review r10).
    cnt = data.get("issue_event_count")
    if isinstance(cnt, str) and cnt.strip().isascii() and cnt.strip().isdigit():
        cnt = int(cnt.strip())
    ids = [e.get("eventID") if isinstance(e, dict) else None for e in raw]
    if not all(isinstance(i, str) and i.strip() for i in ids) or len(set(ids)) != len(ids):
        # offset pages can repeat one event and drop another (codex review r11)
        return "an event id is missing or repeated"
    if not (isinstance(cnt, int) and not isinstance(cnt, bool)) or cnt != len(raw):
        return "Sentry's event count does not match the events read"
    return None


def _v3_cohort(data: dict, catalog):
    """[(level, release tag)] for every proven-production non-synthetic event, or
    (None, reason) when the shared v3 eligibility fails (plan §3.0)."""
    why = _incomplete_event_list(data)
    if why is not None:
        return None, why
    raw = data["events"]
    tags = {t for _, t in catalog}
    cohort = []
    for e in raw:
        if not isinstance(e, dict):
            return None, "an event is unreadable"
        if not _v3_consistent(e):
            return None, "an event's level, release, build or synthetic sources conflict"
        flat = _norm_event(e)
        if _as_bool(flat.get("synthetic")) or _proven_development(flat):
            continue
        if not _proven_production(flat):
            return None, "an event's build is unknown or conflicting"
        level, rel = _v3_level(e), _v3_release(e, tags)
        if level is None:
            return None, "an event's level is missing or conflicting"
        if rel is None:
            return None, "an event's release is missing, conflicting or not a known tag"
        if _v3_crash_signal(e):
            level = "fatal"   # any crash signal is treated as a crash
        cohort.append((level, rel))
    if not cohort:
        return None, "no production events"
    return cohort, ""


def _keep(result: dict, why: str) -> dict:
    result["v3_note"] = f"Part 1 create kept: {why}"
    return result


def _vt(tag: str):
    return tuple(int(x) for x in _CANONICAL_TAG_RE.match(tag).groups())


def _decide_create_v3(data: dict) -> dict:
    """v3 create gate (#5300). Computes the exact v2 result first; only a `create`
    can become `hold-on-closed` or `digest-old-release`.

    Extra input: refs_ok (true only after Step 0's verified refresh), release_tags
    (stable tags), link_disposition ("selected" | "none" | "ambiguous", from
    `--link-route` v3), closed_target, linked_fix {target, fix_sha (40 hex), fix_tag
    (catalog tag or null), contains {tag: true | false} for every observed release}.
    A selected link never falls through to the old-release rule."""
    base = dict(data)
    base["policy_version"] = POLICY_V2
    result = _decide_create_v2(base)
    if result.get("verdict") != "create":
        return result
    if data.get("refs_ok") is not True:
        return _keep(result, "git refs not verified fresh")
    disp = data.get("link_disposition")
    if disp not in ("selected", "none"):
        return _keep(result, "earlier-link search ambiguous or incomplete")
    catalog = _tag_catalog(data.get("release_tags"))
    if not catalog:
        return _keep(result, "release tags unreadable")
    cohort, why = _v3_cohort(data, catalog)
    if cohort is None:
        return _keep(result, why)
    releases = sorted({r for _, r in cohort}, key=_vt)
    il = data.get("issue_level")
    if not (isinstance(il, str) and il.strip().lower() in _KNOWN_LEVELS):
        return _keep(result, "Sentry issue level missing or unreadable")
    # the Sentry issue's own level counts as crash evidence too, as in the freeze gate
    fatal = any(level == "fatal" for level, _ in cohort) or (
        isinstance(il, str) and il.strip().lower() == "fatal")
    if disp == "selected":
        return _linked_outcome(result, data, releases, fatal, catalog)
    if fatal:
        return _keep(result, "a crash never waits for a newer release")
    if len(catalog) < 2:
        return _keep(result, "fewer than two release tags")
    cutoff = catalog[-2][0]
    if not all(_vt(r) < cutoff for r in releases):
        return _keep(result, "seen on one of the two newest releases")
    newest_two = [catalog[-2][1], catalog[-1][1]]
    out = _out_create("digest-old-release",
                      f"only on old releases {', '.join(releases)}; files if seen on "
                      f"{' or '.join(newest_two)}",
                      dev_count=result.get("dev_count", 0),
                      event_count=result.get("event_count", 0))
    out.update({k: v for k, v in result.items() if k not in out})
    out.update({"old_releases": releases, "newest_two": newest_two})
    return out


def _linked_outcome(result, data, releases, fatal, catalog) -> dict:
    target = _issue_number(data.get("closed_target"))
    fix = data.get("linked_fix")
    if target is None:
        return _keep(result, "no closed target")
    if not isinstance(fix, dict) or _issue_number(fix.get("target")) != target:
        return _keep(result, f"fix lookup for #{target} missing or for another issue")
    sha = fix.get("fix_sha")
    if not (isinstance(sha, str) and _FULL_SHA_RE.match(sha)):
        return _keep(result, f"no verified fix commit for #{target}")
    if "fix_tag" not in fix:
        return _keep(result, "fix tag lookup result missing")
    fix_tag = fix.get("fix_tag")   # null only as the explicit answer "no tag contains it"
    tags = {t for _, t in catalog}
    if fix_tag is not None and fix_tag not in tags:
        return _keep(result, f"fix tag {fix_tag!r} is not a known release tag")
    contains = fix.get("contains")
    if not isinstance(contains, dict) or any(
            type(contains.get(r)) is not bool for r in releases):
        return _keep(result, "release-contains-fix answer missing for a release")
    result["closed_target"] = target
    if any(contains[r] for r in releases):
        seen = [r for r in releases if contains[r]]
        result["link_outcome"] = "file-new-linked"
        result["link_reference"] = (
            f"Previously linked to #{target} (closed; fix {sha[:9]} in "
            f"{fix_tag or 'a release'}, still seen on {', '.join(seen)})")
        return _keep(result, f"seen on a release that contains the fix for #{target}")
    if fatal:
        result["link_outcome"] = "file-new"
        return _keep(result, "a crash never waits on a closed issue's fix")
    if fix_tag is not None and any(_vt(r) >= _vt(fix_tag) for r in releases):
        result["link_outcome"] = "file-new"
        return _keep(result, f"a release at or after {fix_tag} lacks the fix; "
                             "not provably before the fix")
    state = f"in {fix_tag}" if fix_tag else "not released yet"
    out = _out_create("hold-on-closed",
                      f"linked to closed #{target}; fix {sha[:9]} {state}; seen only "
                      f"on {', '.join(releases)}",
                      dev_count=result.get("dev_count", 0),
                      event_count=result.get("event_count", 0))
    out.update({k: v for k, v in result.items() if k not in out})
    out.update({"closed_target": target, "fix_sha": sha, "fix_tag": fix_tag,
                "releases": releases,
                "receipt_key": f"{sha}|{','.join(releases)}|{fix_tag or 'untagged'}"})
    return out


def _severity_input(events):
    """Every non-synthetic event not PROVEN development (the scorer separates proven
    production from unknown evidence itself)."""
    return [e for e in events if isinstance(e, dict) and e
            and not _proven_development(e) and not _as_bool(e.get("synthetic"))]


_V2_EVIDENCE_VERDICTS = {"hold-prefix-tail", "hold-dev-only", "dev-canary-postfix",
                         "no-postclose-activity", "reopen-eligible"}


def _decide_v2(data: dict) -> dict:
    """v2 reopen gate: raw events, severity on the eligible (post-fix) partition.

    A hold or a reopen-eligible verdict that rests on the event partition needs every
    post-close event classified: an unknown or conflicting build can be neither proof
    of a development-only tail nor a customer recurrence, so it is `ambiguous`
    (manual review, issue stays closed). Class-driven verdicts (duplicate,
    not-a-bug/by-design) do not read the partition and stand."""
    raw = data.get("events") if isinstance(data.get("events"), list) else None
    flat = dict(data)
    flat.pop("policy_version", None)
    if raw is not None:
        # synthetic (fault-injection) events are never recurrence evidence
        flat["events"] = [_norm_event(e) if isinstance(e, dict) else e for e in raw
                          if not (isinstance(e, dict) and _as_bool(_field(e, "synthetic")))]
    result = decide(flat)
    sev = {"severity": None, "severity_basis": "not reopen-eligible",
           "prod_users_recent": None, "prod_events_recent": None,
           "prod_users_all": None, "max_prod_release": None}
    events = flat.get("events") if isinstance(flat.get("events"), list) else []
    closed_at_key = _parse_iso(flat.get("closed_at"))
    post = [e for e in events if isinstance(e, dict) and is_post_close(e, closed_at_key)]
    rel_of = lambda e: classify_relation(e, flat.get("fix_released_version"),  # noqa: E731
                                         _as_bool(flat.get("fix_merged")),
                                         flat.get("latest_release"))
    proven_rel = [(e, rel_of(e)) for e in post if _proven_production(e)]
    eligible = [e for e, r in proven_rel if r == "post-fix"]
    if result.get("observed_production_releases"):
        # the release summary counts the same proven production evidence as everything else
        result["observed_production_releases"] = _summarize_releases(proven_rel)
    # Uncertain evidence blocks a hold and an unsupported recurrence; it never erases
    # a proven production event on a fix-containing release (that one goes on to the
    # routine's PRIOR/NEW judgment as today).
    unsupported = (result["verdict"] in _V2_EVIDENCE_VERDICTS
                   and not (result["verdict"] == "reopen-eligible" and eligible))
    if unsupported and any(_unclassified(e) for e in post):
        out = _out("ambiguous",
                   f"cannot prove '{result['verdict']}': a post-close event has unknown "
                   f"or conflicting build evidence; manual review",
                   excluded_dev_count=result.get("excluded_dev_count", 0),
                   observed=_summarize_releases(proven_rel),
                   dev_canary=result.get("dev_canary", {}))
        out.update(sev)
        return out
    if result["verdict"] == "reopen-eligible":
        if not eligible:
            # legacy eligibility came from evidence v2 does not count as production
            out = _out("ambiguous",
                       "post-fix events exist but none is a proven production build; "
                       "manual review",
                       excluded_dev_count=result.get("excluded_dev_count", 0),
                       observed=_summarize_releases(proven_rel),
                       dev_canary=result.get("dev_canary", {}))
            out.update(sev)
            return out
        result["eligible_count"] = len(eligible)
        result["eligible_user_count"] = _distinct_users(eligible)
        sev = score_severity(eligible, data.get("recent_releases"))
    result.update(sev)
    return result


# ---- checker modes (#5299; founder 2026-12-09 "Move to checker") ----------------
#
# Two routing rules the routine used to apply from prose alone. The routine still
# does every GitHub read and write; these pure functions only decide.

def _issue_number(v):
    return v if isinstance(v, int) and not isinstance(v, bool) and v > 0 else None


# The routine's own marker: version, then fingerprint= and decision= fields. Parsed
# token by token, never by one nested regex (CodeQL: exponential backtracking, #5299).
_TIK_MARKER_SPAN_RE = re.compile(r"<!-- agent:sentry-triage ([^<>]*)-->")


def _tik_marker_decisions(text: str) -> list:
    """The decision of every well-formed routine marker in `text`: `v=N`, then
    single-space `key=value` fields including `fingerprint=<id>`, then
    `decision=<word>` (anything may follow it)."""
    found = []
    for m in _TIK_MARKER_SPAN_RE.finditer(text):
        inner = m.group(1)
        toks = inner.split(" ")
        if not toks or not re.fullmatch(r"v=\d+", toks[0]):
            continue
        fp = False
        for tok in toks[1:]:
            d = re.match(r"decision=([a-z-]+)", tok)
            if d and fp:
                found.append(d.group(1))
                break
            if not tok or tok.startswith("=") or "=" not in tok:
                break
            if re.fullmatch(r"fingerprint=[A-Za-z0-9-]+", tok):
                fp = True
    return found
_SENTRY_ISSUE_PATH_RE = re.compile(r"/(?:organizations/[^/]+/)?issues/([^/?#]+)(?:/(?:events/[^?#]*)?)?")


def _names_short_id(text: str, short_id: str) -> bool:
    return bool(re.search(r"(?<![0-9A-Za-z-])" + re.escape(short_id) + r"(?![0-9A-Za-z-])",
                          text))


def _candidate_readable(c) -> bool:
    """v3 (#5300): every evidence field a candidate offers is readable. A field the
    helper cannot read cannot rule a candidate in or out, so the search is not
    provably empty or single."""
    if not isinstance(c, dict) or _issue_number(c.get("number")) is None:
        return False
    comments = c.get("comments")
    if not (isinstance(comments, list) and all(isinstance(x, str) for x in comments)):
        return False
    if c.get("body") is not None and not isinstance(c.get("body"), str):
        return False
    tc = c.get("trusted_comments")
    if tc is not None and not (isinstance(tc, list) and all(isinstance(x, str) for x in tc)):
        return False
    if not isinstance(c.get("same_defect"), bool):
        return False
    sc = c.get("state_confirmed")
    if sc is not None and not isinstance(sc, bool):
        return False
    return not (sc is True and c.get("state") not in ("open", "closed"))


def _comment_link_evidence(c: dict, short_id: str) -> bool:
    """An earlier comment of this routine naming the shortId (marker plus exact
    token, not routed-freeze). A `tik-receipt` comment carries no routine marker, so
    it never counts (#5300)."""
    # v3 reads only comments whose author GitHub reports as OWNER, MEMBER or
    # COLLABORATOR (the routine posts as the founder); anyone can type a marker
    # into a public comment (codex review r16).
    comments = c.get("trusted_comments") if isinstance(c.get("trusted_comments"), list) else []
    for body in comments:
        if isinstance(body, str):
            decisions = _tik_marker_decisions(body)
            if (decisions and "routed-freeze" not in decisions
                    and _names_short_id(body, short_id)):
                return True
    return False


def _link_evidence(c: dict, short_id: str, group_id: str | None) -> bool:
    """Does the candidate carry real earlier-link evidence for this fingerprint?

    Comment evidence: a comment with this routine's hidden marker (the author login is
    no proof: the routine posts as the founder's account), naming the shortId as an
    exact token, and not a #4604 routed-freeze bookkeeping comment. Historical wording
    varied (one fingerprint, several, "routed here"), so the marker and the token are
    the rule. Body evidence: a sentry.io issue URL naming the group id or shortId."""
    comments = c.get("comments") if isinstance(c.get("comments"), list) else []
    for body in comments:
        if not isinstance(body, str):
            continue
        decisions = _tik_marker_decisions(body)
        if (decisions and "routed-freeze" not in decisions
                and _names_short_id(body, short_id)):
            return True
    body = c.get("body")
    if isinstance(body, str):
        for m in re.finditer(r"https?://[^\s)>\]\"']+", body):
            try:
                u = urllib.parse.urlsplit(m.group(0).rstrip(".,;:!?"))
                host = (u.hostname or "").lower()
                u.port   # raises ValueError on a malformed port
            except ValueError:
                continue
            if not (host == "sentry.io" or host.endswith(".sentry.io")):
                continue
            pm = _SENTRY_ISSUE_PATH_RE.fullmatch(u.path)
            if pm and (pm.group(1) == short_id or (group_id and pm.group(1) == group_id)):
                return True
    return False


def _link_route_v3(data, seen, by_comment, failed, refs) -> dict:
    """v3 (#5300): Part 1's `path-a` route plus `closed_target` and
    `link_disposition`. `selected` needs a complete search, exactly one eligible
    candidate overall, confirmed closed, with an earlier BOT COMMENT naming this
    shortId (a Sentry URL alone nominates under Part 1 but never selects). `none`:
    a complete search found no eligible candidate. Everything else `ambiguous`."""
    out = {"route": "path-a", "target": None, "references": refs,
           "closed_target": None, "link_disposition": "ambiguous"}
    if failed:
        out["reason"] = "extra search incomplete; normal filing"
    elif not isinstance(data.get("candidates"), list):
        out["reason"] = "candidate list missing; normal filing"
    elif not seen:
        out.update(link_disposition="none",
                   reason="no clear extra target; normal filing")
    elif len(seen) == 1:
        (n, st), = seen.items()
        if st == "closed" and n in by_comment:
            out.update(closed_target=n, link_disposition="selected",
                       reason=f"one earlier bot link to closed #{n}; check its fix")
        else:
            out["reason"] = ("the extra target is closed but linked only by URL"
                             if st == "closed" else
                             "the extra target's state is not confirmed") + "; normal filing"
    else:
        out["reason"] = "several clear extra targets; normal filing"
    return out


def decide_link_route(data: dict) -> dict:
    """`--link-route`: Step 2.6 extra candidates (G1).

    Input: {policy_version: 2, todays_match: "clear" | "none", extra_search_failed,
    short_id, group_id, excluded: [N...], candidates: [{number, state,
    state_confirmed, same_defect, comments: [body...], body}]}. Candidates are issues
    the routine found by searching comments and bodies, re-judged fresh for the same
    defect; the helper keeps only those with real link evidence (`_link_evidence`). Output: {route, target, references,
    reason}; route "today" (today's Step 2.6 clear match stands, untouched),
    "path-b" (exactly one clear extra target, confirmed open, search complete) or
    "path-a" (normal filing, with `Previously linked to #N` reference lines). A closed
    extra target never routes: the earlier link does not prove its fix covers this
    report (#5300 owns that question)."""
    today = data.get("todays_match")
    if today == "clear":
        return {"route": "today", "target": None, "references": [],
                "reason": "today's Step 2.6 search found a clear match"}
    if today != "none":
        return {"route": "path-a", "target": None, "references": [],
                "reason": "today's Step 2.6 result not stated; normal filing"}
    excluded = {n for n in (data.get("excluded") or []) if _issue_number(n)} \
        if isinstance(data.get("excluded"), list) else set()
    short_id = data.get("short_id")
    gid = data.get("group_id")
    gid = str(gid) if _scalar(gid) and str(gid).strip().isdigit() else None
    if not (isinstance(short_id, str) and short_id.strip()):
        return {"route": "path-a", "target": None, "references": [],
                "reason": "short_id missing; normal filing"}
    short_id = short_id.strip()
    cands = data.get("candidates") if isinstance(data.get("candidates"), list) else []
    seen = {}
    by_comment = set()
    unreadable = False
    for c in cands:
        if not _candidate_readable(c):
            unreadable = True
        if not isinstance(c, dict):
            continue
        n = _issue_number(c.get("number"))
        if (n is None or n in excluded or c.get("same_defect") is not True
                or not _link_evidence(c, short_id, gid)):
            continue
        if _comment_link_evidence(c, short_id):
            by_comment.add(n)
        st = c.get("state") if c.get("state_confirmed") is True else None
        st = st if st in ("open", "closed") else None
        if n in seen and seen[n] != st:
            st = None  # the same issue reported in two states: uncertain
        seen[n] = st
    label = {"open": "", "closed": " (closed)", None: " (state unknown)"}
    refs = [f"Previously linked to #{n}{label[st]}" for n, st in sorted(seen.items())]
    # only an explicit JSON false proves the extra search completed
    failed = data.get("extra_search_failed") is not False
    if len(seen) == 1 and not failed:
        (n, st), = seen.items()
        if st == "open":
            return {"route": "path-b", "target": n, "references": [],
                    "reason": f"one clear extra target #{n}, confirmed open"}
    if _policy_v3(data):
        if unreadable and not failed:
            failed = True   # an unreadable candidate cannot prove an empty search
        return _link_route_v3(data, seen, by_comment, failed, refs)
    why = ("extra search incomplete" if failed else
           "no clear extra target" if not seen else
           "several clear extra targets" if len(seen) > 1 else
           "the extra target is closed" if next(iter(seen.values())) == "closed" else
           "the extra target's state is not confirmed")
    return {"route": "path-a", "target": None, "references": refs,
            "reason": f"{why}; normal filing"}


_RELEASE_TAG_RE = re.compile(r"^v\d+\.\d+\.\d+$")
_SHA_RE = re.compile(r"^[0-9a-f]{7,40}$", re.IGNORECASE)


def decide_stamp_check(data: dict) -> dict:
    """`--stamp-check`: may Path C trust a present `tik-close` stamp (G5)?

    Input: {policy_version: 2, stamp: null | {class, fix_commit, fix_released,
    canonical}, stamp_created_at, latest_reopened_at (null when never reopened),
    timeline_readable, tag_contains_sha (true | false | null: `git tag --contains`
    lists / does not list / could not run for fix_released)}.
    Output: {status: absent | trusted | rejected, reason}. `rejected` sends the issue
    straight to manual review: the caller must not rediscover a SHA from the stamp or
    its comment (Codex r5 R5-3). An unreadable timeline skips only the timing check."""
    if "stamp" not in data:
        # only an explicit null says "no stamp"; a malformed request must never open
        # the unstamped SHA-rediscovery path
        return {"status": "rejected", "reason": "stamp field missing from the request"}
    stamp = data.get("stamp")
    if stamp is None:
        return {"status": "absent", "reason": "no tik-close stamp"}
    if not isinstance(stamp, dict):
        return {"status": "rejected", "reason": "stamp present but unreadable"}
    if data.get("timeline_readable") is True:
        reopened = data.get("latest_reopened_at")
        if reopened is not None:
            r = _parse_iso(reopened)
            c = _parse_iso(data.get("stamp_created_at"))
            if r is None or c is None:
                return {"status": "rejected",
                        "reason": "stamp or reopen time unreadable; cannot order them"}
            if c < r:
                return {"status": "rejected",
                        "reason": "stamp was written before the latest reopen"}
    canon = stamp.get("canonical")
    if not (canon is None or (isinstance(canon, str) and re.fullmatch(r"#?(none|0*[1-9]\d*)", canon.strip()))
            or _issue_number(canon)):
        return {"status": "rejected", "reason": "stamp canonical missing or malformed"}
    cls = stamp.get("class")
    rel = stamp.get("fix_released")
    sha = stamp.get("fix_commit")
    rel = rel.strip() if isinstance(rel, str) else rel
    sha = sha.strip() if isinstance(sha, str) else sha
    if not (isinstance(cls, str) and cls.strip().lower() in DOCUMENTED_CLASSES):
        return {"status": "rejected", "reason": "stamp class missing or not documented"}
    if not (rel == "none" or (isinstance(rel, str) and _RELEASE_TAG_RE.match(rel))):
        return {"status": "rejected", "reason": "stamp fix-released missing or malformed"}
    if not (sha == "none" or (isinstance(sha, str) and _SHA_RE.match(sha))):
        return {"status": "rejected", "reason": "stamp fix-commit missing or malformed"}
    if rel != "none":
        if sha == "none":
            return {"status": "rejected",
                    "reason": f"stamp claims {rel} with no fix commit to verify"}
        proof = data.get("tag_contains_sha")
        if proof is False:
            return {"status": "rejected",
                    "reason": f"{rel} does not contain fix commit {sha}"}
        if proof is not True:
            return {"status": "rejected",
                    "reason": f"could not verify that {rel} contains {sha}"}
    return {"status": "trusted", "reason": "stamp after the latest reopen; release "
            "verified or not claimed"}


def main(argv=None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    create_mode = "--create" in argv  # default (no flag) stays the reopen gate -> decide()
    freeze_mode = "--freeze" in argv  # #4908 freeze severity gate -> decide_freeze()
    # #5299 shared scorer. Only with policy_version 2; otherwise the flag is ignored and
    # the legacy dispatch below runs, byte-identical to the base helper. A helper error
    # gets the legacy error shape, which carries no `severity`, so Path B keeps its
    # existing label (the prompt accepts only P0-P3 in `severity`).
    severity_mode = "--severity" in argv
    # #5299 checker modes: same opt-in and legacy fallthrough as --severity
    link_mode = "--link-route" in argv
    stamp_mode = "--stamp-check" in argv
    try:
        raw = sys.stdin.read()
        data = json.loads(raw)
        if link_mode and (_policy_v2(data) or _policy_v3(data)):
            result = decide_link_route(data)
        elif stamp_mode and _policy_v2(data):
            result = decide_stamp_check(data)
        elif severity_mode and _policy_v2(data):
            result = decide_severity(data)
        elif freeze_mode:
            result = decide_freeze(data)
        else:
            result = decide_create(data) if create_mode else decide(data)
    except Exception as exc:  # noqa: BLE001 -- fail CLOSED-to-VISIBLE on helper error
        if freeze_mode:
            # a helper error can only ever mean "score as today" (never a cap)
            print(json.dumps(_out_freeze(
                "score-as-today",
                f"helper-error: {type(exc).__name__}: {exc}")))
            return 0
        # Helper-error shape differs per gate: reopen-gate -> ambiguous (family
        # manual-review: visible flag, closed issue stays closed, #1431); create ->
        # undecidable (#2194: an input the gate cannot read cannot have read the
        # duplicate check, and an unreadable check must never become `create`; the
        # run digest surfaces it). Neither can become a silent drop.
        result = (_out_create(
                      "undecidable",
                      f"helper error: {type(exc).__name__}: {exc} -- the duplicate "
                      f"check could not be read, so neither create nor suppress; "
                      f"run digest: could not check duplicates")
                  if create_mode
                  else _out("ambiguous", f"helper error: {type(exc).__name__}: {exc}"))
    print(json.dumps(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
