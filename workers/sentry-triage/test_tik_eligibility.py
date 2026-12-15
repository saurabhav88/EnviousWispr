#!/usr/bin/env python3
"""Unit tests for tik_eligibility.decide (issue #1143).

Run: python3 -m pytest workers/sentry-triage/test_tik_eligibility.py
  or: python3 workers/sentry-triage/test_tik_eligibility.py   (self-runner, no pytest dep)

Each test is one council/Codex validation case. The whole point of this file is
that the reopen/hold/ambiguous boundary is PROVABLE before the gate ships to an
unattended daily cron. Since #2194 the file also proves the create gate's
duplicate boundary (open_found / none_found / unknown -> refuse / event logic /
undecidable) the same way.
"""

from __future__ import annotations

import json
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from tik_eligibility import (  # noqa: E402
    decide, decide_create, decide_freeze, FREEZE_VERDICT_FAMILY, _out_freeze,
    normalize_version, is_development, main,
    score_severity, decide_severity, _norm_event,
)

CLOSED = "2026-06-17T06:00:00Z"


def ev(release, *, env="production", build="release", user="u1", when="2026-06-20T00:00:00Z"):
    return {"release": release, "environment": env, "build_type": build,
            "user_id": user, "dateCreated": when}


# ---- normalize_version ------------------------------------------------------

def test_normalize_strips_bundle_and_v():
    assert normalize_version("com.enviouswispr.app@2.1.0") == (2, 1, 0)
    assert normalize_version("v2.1.10") == (2, 1, 10)
    assert normalize_version("2.1.0+build45") == (2, 1, 0)
    assert normalize_version("com.enviouswispr.app@2.0.3-4-gabcdef-dev") == (2, 0, 3)


def test_normalize_ordering_two_digit():
    # 2.1.10 must sort ABOVE 2.1.9 (numeric, not lexical)
    assert normalize_version("2.1.10") > normalize_version("2.1.9")


def test_normalize_unparseable_is_none():
    assert normalize_version("garbage") is None
    assert normalize_version("") is None
    assert normalize_version(None) is None


def test_is_development_signals():
    assert is_development(ev("x@2.1.0", build="debug")) is True
    assert is_development(ev("x@2.1.0", env="development")) is True
    assert is_development(ev("com.enviouswispr.app@2.0.3-4-gabcdef-dev")) is True
    assert is_development(ev("com.enviouswispr.app@2.1.0")) is False


# ---- council validation cases ----------------------------------------------

def test_case1_merged_but_unreleased_all_prefix_holds():
    # The #979 case: fix merged, in no release; all prod events on pre-fix builds.
    out = decide({"events": [ev("com.enviouswispr.app@2.1.0"), ev("com.enviouswispr.app@2.1.4", user="u2")],
                  "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4"})
    assert out["verdict"] == "hold-prefix-tail"
    assert out["family"] == "hold"


def test_case2_fixed_release_regression_reopens():
    out = decide({"events": [ev("v2.1.5")],
                  "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "reopen-eligible"
    assert out["eligible_user_count"] == 1


def test_case3_mixed_prefix_and_postfix_reopens_eligible_counts_postfix_only():
    events = [ev("v2.1.0", user=f"old{i}") for i in range(100)] + [ev("v2.1.5", user="new1")]
    out = decide({"events": events, "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "reopen-eligible"
    # eligible counts ONLY the post-fix event, not the 100 pre-fix
    assert out["eligible_user_count"] == 1
    assert out["eligible_count"] == 1


def test_case4_dev_only_spike_excluded_no_customer_severity():
    # The #440 case: hundreds of events, one dev user.
    events = [ev("com.enviouswispr.app@2.0.3-4-gabcdef-dev", build="debug",
                 env="development", user="founder") for _ in range(259)]
    out = decide({"events": events, "closed_at": CLOSED, "close_class": "unknown",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["family"] == "hold"
    assert out["verdict"] == "hold-dev-only"
    assert out["excluded_dev_count"] == 259
    assert out["eligible_user_count"] == 0


def test_case5_dogfood_build_with_fix_is_canary():
    out = decide({"events": [ev("v2.1.5-2-gabc123-dev", build="debug", env="development", user="founder")],
                  "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "dev-canary-postfix"
    assert out["family"] == "canary"


def test_case6_notabug_volume_growth_holds():
    events = [ev("v2.1.4", user=f"u{i}") for i in range(20)]
    out = decide({"events": events, "closed_at": CLOSED, "close_class": "not-a-bug",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "hold-nonbug"


def test_case7_duplicate_routes_to_canonical():
    out = decide({"events": [ev("v2.1.4")], "closed_at": CLOSED, "close_class": "duplicate",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "route-to-canonical"
    assert out["family"] == "route"


def test_case8_unknown_close_current_release_event_fails_open():
    # No fix info at all + a production event we can't classify -> ambiguous.
    # #1431 (2026-07-15): family is manual-review, NOT reopen -- uncertainty stays
    # visible but must never mutate a closed issue's state on its own.
    out = decide({"events": [ev("v2.1.4")], "closed_at": CLOSED, "close_class": "unknown",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"
    assert out["family"] == "manual-review"


def test_reopen_eligible_family_is_reopen_not_auto_reopen():
    # #1431: reopen-eligible still means "release-eligible for consideration" --
    # the family name is unchanged; the routine (not this pure gate) decides
    # whether to actually reopen by comparing disposition against prior evidence.
    out = decide({"events": [ev("v2.1.5")], "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "reopen-eligible"
    assert out["family"] == "reopen"


def test_case9_malformed_release_never_prefix():
    out = decide({"events": [ev("not-a-version")], "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    # unparseable production release -> unknown relation -> ambiguous, never pre-fix/hold
    assert out["verdict"] == "ambiguous"


def test_case10_semver_normalization_postfix():
    out = decide({"events": [ev("com.enviouswispr.app@2.1.10")],
                  "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.9", "fix_merged": True, "latest_release": "v2.1.10"})
    assert out["verdict"] == "reopen-eligible"  # 2.1.10 >= 2.1.9


def test_case11_empty_events_no_activity_holds_safely():
    out = decide({"events": [], "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "no-postclose-activity"
    assert out["family"] == "hold"


def test_case12_preclose_events_ignored():
    out = decide({"events": [ev("v2.1.5", when="2026-06-01T00:00:00Z")],  # before CLOSED
                  "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    # the only event predates the close -> no post-close activity
    assert out["verdict"] == "no-postclose-activity"


# ---- fail-open guards (the Codex round-2/3 defect class) --------------------

def test_fix_merged_false_with_no_release_is_unknown_not_prefix():
    # If the routine could NOT prove the commit (fix_merged=False, fix_released=None),
    # a production event must NOT be classed pre-fix/hold -> ambiguous (fail open).
    out = decide({"events": [ev("v2.1.0")], "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"


def test_unparseable_timestamp_included_not_dropped():
    out = decide({"events": [ev("v2.1.5", when="not-a-date")],
                  "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    # bad timestamp is conservatively treated as post-close -> the event still counts
    assert out["verdict"] == "reopen-eligible"


def test_helper_errors_fail_open_via_cli():
    # Malformed stdin must yield ambiguous (fail open), exit 0.
    proc = subprocess.run([sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py")],
                          input="not json", capture_output=True, text=True)
    assert proc.returncode == 0
    assert json.loads(proc.stdout)["verdict"] == "ambiguous"


def test_truncated_events_downgrade_hold_to_ambiguous():
    # A prefix-tail hold is unsafe if we could not read every page -> fail open.
    base = {"events": [ev("v2.1.0")], "closed_at": CLOSED, "close_class": "telemetry-noise",
            "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4"}
    assert decide({**base, "events_truncated": False})["verdict"] == "hold-prefix-tail"
    assert decide({**base, "events_truncated": True})["verdict"] == "ambiguous"


def test_truncated_does_not_downgrade_reopen():
    # reopen-eligible already reopens -> truncation is irrelevant.
    reopen = decide({"events": [ev("v2.1.5")], "closed_at": CLOSED, "close_class": "fixed",
                     "fix_released_version": "v2.1.5", "fix_merged": True,
                     "latest_release": "v2.1.5", "events_truncated": True})
    assert reopen["verdict"] == "reopen-eligible"


def test_truncated_downgrades_nonbug_too():
    # not-a-bug still SUPPRESSES a reopen, and the new-signature check needs complete
    # data -> truncation must fail it open like every other hold.
    nonbug = decide({"events": [ev("v2.1.4")], "closed_at": CLOSED, "close_class": "not-a-bug",
                     "fix_released_version": None, "fix_merged": False,
                     "latest_release": "v2.1.4", "events_truncated": True})
    assert nonbug["verdict"] == "ambiguous"


def test_canary_surfaced_even_when_production_is_prefix_tail():
    # All prod pre-fix, but a fix-containing dogfood build still emits.
    events = [ev("v2.1.0", user="real"),
              ev("v2.1.5-2-gabc-dev", build="debug", env="development", user="founder")]
    out = decide({"events": events, "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "hold-prefix-tail"   # customers: still hold
    assert out["dev_canary"].get("count") == 1    # but the canary is not hidden


def test_mixed_dev_and_prefix_prod_excludes_dev_and_holds():
    events = [ev("v2.1.0", user="real"), ev("v2.1.0-1-gabc-dev", build="debug", user="founder")]
    out = decide({"events": events, "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4"})
    assert out["verdict"] == "hold-prefix-tail"
    assert out["excluded_dev_count"] == 1


def test_fractional_second_event_in_close_second_is_post_close():
    # Event 0.5s into the close second must count as post-close (not dropped by a
    # string compare where '.' < 'Z').
    out = decide({"events": [ev("v2.1.5", when="2026-06-17T06:00:00.500Z")],
                  "closed_at": "2026-06-17T06:00:00Z", "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "reopen-eligible"  # the event is post-close and post-fix


def test_string_false_fix_merged_does_not_prove_hold():
    # Shell-built JSON with fix_merged="false" must NOT be coerced to True.
    out = decide({"events": [ev("v2.1.0")], "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": None, "fix_merged": "false", "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"  # unproven -> fail open, NOT hold-prefix-tail


def test_string_true_fix_merged_is_honored():
    out = decide({"events": [ev("v2.1.0")], "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": "true", "latest_release": "v2.1.4"})
    assert out["verdict"] == "hold-prefix-tail"


def test_string_true_events_truncated_downgrades():
    out = decide({"events": [ev("v2.1.0")], "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4",
                  "events_truncated": "true"})
    assert out["verdict"] == "ambiguous"


# ---- comprehensive-sweep hardening (Codex final sweep, 9 findings) ----------

def test_missing_events_is_ambiguous_not_noactivity():
    # Missing fetch is NOT proof of no activity.
    out = decide({"closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "ambiguous"
    # but an explicitly-empty list IS a provable no-activity hold
    out2 = decide({"events": [], "closed_at": CLOSED, "close_class": "fixed",
                   "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out2["verdict"] == "no-postclose-activity"


def test_bad_closed_at_downgrades_hold():
    out = decide({"events": [ev("v2.1.0")], "closed_at": "not-a-date",
                  "close_class": "telemetry-noise", "fix_released_version": None,
                  "fix_merged": True, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"


def test_naive_closed_at_downgrades_hold():
    out = decide({"events": [ev("v2.1.0")], "closed_at": "2026-06-17T06:00:00",  # no tz
                  "close_class": "telemetry-noise", "fix_released_version": None,
                  "fix_merged": True, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"


def test_naive_event_timestamp_downgrades_hold():
    # Finding 4: malformed/naive event time must not be silently held as pre-fix.
    out = decide({"events": [ev("v2.1.0", when="2026-06-20T00:00:00")],  # no tz
                  "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"


def test_offset_timestamps_compared_correctly():
    # Event at 08:00+02:00 == 06:00Z, one hour after a 05:00Z close -> post-close, post-fix.
    out = decide({"events": [ev("v2.1.5", when="2026-06-17T08:00:00+02:00")],
                  "closed_at": "2026-06-17T05:00:00Z", "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "reopen-eligible"


def test_strict_semver_rejects_prerelease_4part_leading_zero():
    assert normalize_version("v2.1.5-beta.1") is None
    assert normalize_version("v2.1.5.1") is None
    assert normalize_version("v02.001.004") is None
    # but a real prod build that is all pre-fix-of-an-unparseable... stays safe:
    out = decide({"events": [ev("v2.1.5-beta.1")], "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.9", "fix_merged": True, "latest_release": "v2.1.9"})
    assert out["verdict"] == "ambiguous"  # unparseable prod release -> unknown -> fail open


def test_close_class_trailing_space_normalized():
    out = decide({"events": [ev("v2.1.4")], "closed_at": CLOSED, "close_class": "not-a-bug ",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "hold-nonbug"  # 'not-a-bug ' stripped to 'not-a-bug'


def test_merged_unreleased_event_newer_than_latest_tag_fails_open():
    # Fix merged-but-unreleased, but an event is on a build NEWER than the latest tag
    # we know (stale fetch / untagged build) -> can't prove pre-fix -> fail open.
    out = decide({"events": [ev("v2.1.6")], "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"
    # an event at-or-below the latest tag still holds as pre-fix
    held = decide({"events": [ev("v2.1.4")], "closed_at": CLOSED, "close_class": "telemetry-noise",
                   "fix_released_version": None, "fix_merged": True, "latest_release": "v2.1.4"})
    assert held["verdict"] == "hold-prefix-tail"


def test_merged_unreleased_missing_latest_release_fails_open():
    out = decide({"events": [ev("v2.1.0")], "closed_at": CLOSED, "close_class": "telemetry-noise",
                  "fix_released_version": None, "fix_merged": True, "latest_release": None})
    assert out["verdict"] == "ambiguous"  # no trustworthy ceiling -> cannot prove pre-fix


def test_nonbug_with_broken_input_fails_open():
    # not-a-bug + missing events -> cannot verify no new signature -> ambiguous.
    out = decide({"close_class": "not-a-bug", "closed_at": CLOSED,
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"


def test_garbage_close_class_becomes_unknown():
    out = decide({"events": [ev("v2.1.4")], "closed_at": CLOSED, "close_class": "frobnicated",
                  "fix_released_version": None, "fix_merged": False, "latest_release": "v2.1.4"})
    assert out["verdict"] == "ambiguous"  # unknown class + no fix info -> fail open


def test_null_user_ids_do_not_underscore_severity():
    # 10 eligible post-fix events with null user_id must count as 10 users, not 0.
    events = [ev("v2.1.5", user=None) for _ in range(10)]
    out = decide({"events": events, "closed_at": CLOSED, "close_class": "fixed",
                  "fix_released_version": "v2.1.5", "fix_merged": True, "latest_release": "v2.1.5"})
    assert out["verdict"] == "reopen-eligible"
    assert out["eligible_user_count"] == 10  # conservative: anon events each count


# ---- decide_create: create-path eligibility gate (issue #1218) --------------
#
# The create gate answers "should a brand-new fingerprint with no GitHub issue
# become a ticket". family in {create, suppress, digest}; the routine only branches
# on `family`. Fails OPEN (create) on anything not provably dev-only-self-healed.

def cev(*, env="development", build="debug",
        release="com.enviouswispr.app@2.2.0-3-gabc123-dev",
        level="error", synthetic=None, user="founder", when="2026-06-24T00:00:00Z"):
    """A DEV event by default (the #1192-#1215 class). Override fields per case."""
    e = {"release": release, "environment": env, "build_type": build,
         "user_id": user, "dateCreated": when, "level": level}
    if synthetic is not None:
        e["synthetic"] = synthetic
    return e


def pev(*, release="com.enviouswispr.app@2.2.0", level="error", user="u1"):
    """A PRODUCTION event (release build, production env)."""
    return {"release": release, "environment": "production", "build_type": "release",
            "user_id": user, "dateCreated": "2026-06-24T00:00:00Z", "level": level}


def dc_full(events, **kw):
    """decide_create over a PROVABLY COMPLETE event list (events_truncated=False)
    with the duplicate check ESTABLISHED (duplicate_check="none_found").

    The create gate REQUIRES `events_truncated` -- a MISSING flag fails open to create
    (Codex #1218 r3), since the flag is the gate's only completeness signal -- and,
    since #2194, it REQUIRES `duplicate_check`: a missing check is `undecidable`,
    never create. Branch tests that exercise the #1218 event logic must therefore
    supply both; this wrapper states that once instead of repeating it at every call
    site."""
    return decide_create({"events": events, "events_truncated": False,
                          "duplicate_check": "none_found", **kw})


def test_create_production_event_creates():
    out = decide_create({"events": [pev()], "duplicate_check": "none_found"})
    assert out["verdict"] == "create"
    assert out["family"] == "create"


def test_create_mixed_prod_and_dev_creates():
    # One real production event among dev noise still creates (real customer signal).
    out = decide_create({"events": [cev(), pev(user="real")], "duplicate_check": "none_found"})
    assert out["family"] == "create"
    assert out["dev_count"] == 1
    assert out["event_count"] == 2


def test_create_all_dev_all_synthetic_suppresses():
    # Deliberate fault-injection crash-test -> suppress, never a ticket.
    out = dc_full([cev(synthetic="true", level="fatal"),
                   cev(synthetic="true", level="fatal")])
    assert out["verdict"] == "suppress-synthetic"
    assert out["family"] == "suppress"


def test_create_all_dev_untagged_fatal_creates_canary():
    # An untagged dev crash could be a real new-crash -> create-visible.
    out = decide_create({"events": [cev(level="fatal")], "duplicate_check": "none_found"})
    assert out["verdict"] == "create-dev-fatal"
    assert out["family"] == "create"


def test_create_all_dev_handled_error_digests():
    # The target class: dev-only, handled, self-healed -> digest, NOT a ticket.
    out = dc_full([cev(level="error")])
    assert out["verdict"] == "digest-dev-only"
    assert out["family"] == "digest"


def test_create_empty_events_fails_open_to_create():
    out = decide_create({"events": [], "duplicate_check": "none_found"})
    assert out["family"] == "create"


def test_create_missing_events_fails_open_to_create():
    # Missing fetch is NOT proof of "nothing real" -> create (visible). The duplicate
    # check IS established here (none_found), so the #1218 event-axis fail-open holds.
    out = decide_create({"duplicate_check": "none_found"})
    assert out["family"] == "create"


def test_create_all_dev_warning_level_fails_open():
    # All-dev but not provably all-handled-error (warning) -> fail open to create.
    out = decide_create({"events": [cev(level="warning")], "duplicate_check": "none_found"})
    assert out["family"] == "create"
    assert out["verdict"] == "create"


def test_create_unknown_level_no_fallback_fails_open():
    # No per-event level AND no issue_level -> unclassifiable -> fail open.
    e = cev()
    del e["level"]
    out = decide_create({"events": [e], "duplicate_check": "none_found"})
    assert out["family"] == "create"


def test_create_synthetic_string_true_is_coerced():
    # Sentry tag value is the string "true"; it must coerce to a real suppress.
    out = dc_full([cev(synthetic="true")])
    assert out["family"] == "suppress"


def test_create_synthetic_absent_is_not_suppressed():
    # Absence of the tag means "unknown", never "known-synthetic" -> not suppressed.
    out = dc_full([cev(level="error")])  # no synthetic key
    assert out["family"] == "digest"  # falls to the handled-error class, not suppress


def test_create_per_event_level_overrides_issue_level():
    # event.level=fatal must win over issue_level=error -> create-dev-fatal.
    out = decide_create({"events": [cev(level="fatal")], "issue_level": "error",
                         "duplicate_check": "none_found"})
    assert out["verdict"] == "create-dev-fatal"


def test_create_issue_level_fallback_when_event_level_absent():
    # SINGLE-event fingerprint (latest == only event) -> the issue_level fallback is
    # exact -> digest (handled class).
    e = cev()
    del e["level"]
    out = dc_full([e], issue_level="error")
    assert out["verdict"] == "digest-dev-only"


def test_create_multi_event_missing_per_event_level_fails_open():
    # Codex P2 (#1218 review r4): in a MULTI-event list, a non-synthetic event missing
    # its OWN `level` is unclassifiable -- the issue/latest-level fallback (valid only
    # for a single-event fingerprint) must NOT mask it as 'error' and digest the whole
    # fingerprint; that event could have been a fatal. Fail open to create.
    e_no_level = cev()
    del e_no_level["level"]
    out = dc_full([cev(level="error"), e_no_level], issue_level="error")
    assert out["family"] == "create"


def test_create_untagged_fatal_mixed_with_synthetic_still_creates():
    # A genuine (untagged) dev fatal alongside a synthetic one is NOT all-synthetic,
    # so branch 2 fails and the untagged fatal surfaces (create-dev-fatal).
    out = decide_create({"events": [cev(synthetic="true", level="fatal"),
                                    cev(level="fatal")],
                         "duplicate_check": "none_found"})
    assert out["verdict"] == "create-dev-fatal"


def test_create_partial_synthetic_handled_errors_digest():
    # Some synthetic, some not, all handled errors -> not all-synthetic, no fatal,
    # all-error -> digest (no ticket either way; harmless).
    out = dc_full([cev(synthetic="true"), cev()])
    assert out["verdict"] == "digest-dev-only"


def test_create_synthetic_fatal_plus_untagged_handled_digests():
    # Codex P2 (#1218 review r1): a TAGGED fault-injection FATAL alongside an UNTAGGED
    # handled dev error must NOT create. The synthetic fatal is a deliberate crash-test
    # and is excluded from the dev signal; the only real signal is the handled error
    # (the digest class). Before the fix this filed a ticket for the crash-test.
    out = dc_full([cev(synthetic="true", level="fatal"), cev(level="error")])
    assert out["verdict"] == "digest-dev-only"
    assert out["family"] == "digest"


def test_create_cli_create_flag_dispatches_to_decide_create():
    # `--create` routes to decide_create; a digest fixture returns family=digest.
    payload = json.dumps({"events": [cev(level="error")], "events_truncated": False,
                          "duplicate_check": "none_found"})
    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py"), "--create"],
        input=payload, capture_output=True, text=True)
    assert proc.returncode == 0
    assert json.loads(proc.stdout)["family"] == "digest"


def test_create_cli_without_flag_is_reopen_gate():
    # No flag -> the existing reopen gate (decide) -> ambiguous on this fail-open input.
    # Proves the live Step 2.6.5 invocation is byte-for-byte unchanged.
    payload = json.dumps({"events": [ev("v2.1.4")], "closed_at": CLOSED,
                          "close_class": "unknown", "fix_released_version": None,
                          "fix_merged": False, "latest_release": "v2.1.4"})
    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py")],
        input=payload, capture_output=True, text=True)
    assert proc.returncode == 0
    assert json.loads(proc.stdout)["verdict"] == "ambiguous"


def test_dup_check_cli_bad_json_is_undecidable_not_create():
    # #2194 SUPERSEDES the old assertion here (which expected `create` on malformed
    # stdin): an input the gate cannot read cannot have read the duplicate check,
    # and an unreadable check must never become `create` -- it is `undecidable`
    # (run-digest line) instead. Still visible, still exit 0; just no duplicate.
    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py"), "--create"],
        input="not json", capture_output=True, text=True)
    assert proc.returncode == 0
    out = json.loads(proc.stdout)
    assert out["verdict"] == "undecidable"
    assert out["family"] != "create"


def test_create_8_fingerprint_regression_zero_creates():
    # The metric (plan 3a): decide_create over the 8 dev-only self-healed fingerprints
    # filed 2026-06-24 (ENVIOUSWISPR-1B/1C/1D/1E/1F/1G/1J/1K) returns NO create for any.
    # Each is modeled as its real class: a single dev, handled (level=error),
    # self-healed event from the founder's dogfood machine.
    shortids = ["1B", "1C", "1D", "1E", "1F", "1G", "1J", "1K"]
    for sid in shortids:
        out = dc_full([cev(level="error", user=f"founder-{sid}")])
        assert out["family"] in {"digest", "suppress"}, f"{sid} -> {out}"
        assert out["family"] != "create", f"{sid} wrongly created: {out}"


def test_create_missing_events_truncated_fails_open_on_suppress():
    # Codex P2 (#1218 review r3): events_truncated is REQUIRED. A digest/suppress with
    # NO events_truncated key cannot prove the list is complete -> fail open to create.
    # (Same events that digest/suppress WITH events_truncated=False, per dc_full above.)
    # The duplicate check is established (none_found), so the #1218 logic is reachable.
    assert decide_create({"events": [cev(level="error")],
                          "duplicate_check": "none_found"})["family"] == "create"
    assert decide_create({"events": [cev(synthetic="true")],
                          "duplicate_check": "none_found"})["family"] == "create"


def test_create_truncated_downgrades_digest_to_create():
    # Codex P2 (#1218 review r2): a digest on a TRUNCATED list is unsafe — an unread
    # page could hold a production/fatal event -> fail open to create.
    base = {"events": [cev(level="error")], "duplicate_check": "none_found"}
    assert decide_create({**base, "events_truncated": False})["family"] == "digest"
    assert decide_create({**base, "events_truncated": True})["family"] == "create"


def test_create_truncated_downgrades_suppress_to_create():
    base = {"events": [cev(synthetic="true")], "duplicate_check": "none_found"}
    assert decide_create({**base, "events_truncated": False})["family"] == "suppress"
    assert decide_create({**base, "events_truncated": True})["family"] == "create"


def test_create_truncated_does_not_change_create():
    # A create verdict is already visible -> truncation is irrelevant (like the reopen
    # gate's test_truncated_does_not_downgrade_reopen).
    base = {"events": [cev(level="fatal")], "duplicate_check": "none_found"}  # create-dev-fatal
    assert decide_create({**base, "events_truncated": True})["verdict"] == "create-dev-fatal"


def test_create_truncated_string_true_is_coerced():
    # Shell-built JSON passes "true"/"false" as strings; only a real true downgrades.
    out = decide_create({"events": [cev(level="error")], "events_truncated": "true",
                         "duplicate_check": "none_found"})
    assert out["family"] == "create"


# ---- decide_create: duplicate guard (issue #2194) ---------------------------
#
# The create gate takes a REQUIRED `duplicate_check` input -- the outcome of the
# routine's Step 2 marker search for the shortId. Three states, three outcomes:
#   "open_found"  -> refuse-duplicate (family refuse): never create a second issue
#   "none_found"  -> the #1218 event logic decides (create / digest / suppress)
#   absent / errored / skipped ("unknown") -> undecidable (family digest): neither
#     create nor suppress; the run digest says "could not check duplicates for X".
# The enforcement is the REQUIRED input, not an instruction: a caller that supplies
# nothing can never reach `create`.

def test_dup_check_open_found_refuses_create():
    # A production event that would otherwise create, plus a known open issue:
    # the gate refuses. The open ticket already makes the fingerprint visible.
    out = decide_create({"events": [pev()], "duplicate_check": "open_found"})
    assert out["verdict"] == "refuse-duplicate"
    assert out["family"] == "refuse"
    assert out["family"] != "create"


def test_dup_check_open_found_refuses_dev_fatal_too():
    # The duplicate state dominates the event logic: even an untagged dev fatal
    # (create-dev-fatal without the check) is refused when an open issue exists.
    out = decide_create({"events": [cev(level="fatal")], "duplicate_check": "open_found"})
    assert out["verdict"] == "refuse-duplicate"
    assert out["family"] == "refuse"


def test_dup_check_open_found_ignores_events_truncated():
    # refuse-duplicate does not rest on the event list, so the truncation downgrade
    # (which only upgrades suppressing verdicts to create) cannot reach it.
    out = decide_create({"events": [cev(level="error")], "duplicate_check": "open_found",
                         "events_truncated": True})
    assert out["verdict"] == "refuse-duplicate"
    assert out["family"] == "refuse"


def test_dup_check_none_found_reaches_event_logic():
    # "checked, none found" is the ONLY state that lets the #1218 event logic decide.
    out = decide_create({"events": [pev()], "duplicate_check": "none_found"})
    assert out["verdict"] == "create"
    assert dc_full([cev(level="error")])["verdict"] == "digest-dev-only"


def test_dup_check_missing_input_is_undecidable_never_create():
    # The enforcement (REQUIRED input): a caller that supplies nothing to read gets
    # the undecidable outcome, NOT the fail-open create default -- even when the
    # events would create.
    out = decide_create({"events": [pev()]})
    assert out["verdict"] == "undecidable"
    assert out["family"] == "digest"
    assert out["family"] != "create"


def test_dup_check_missing_everything_is_undecidable():
    # The empty caller (the 2026-08-16/17 shape: Step 2 skipped, gate reached with
    # nothing) must not create.
    out = decide_create({})
    assert out["verdict"] == "undecidable"
    assert out["family"] != "create"


def test_dup_check_unknown_value_is_undecidable():
    # The search errored -> the routine says "unknown" -> neither create nor suppress.
    out = decide_create({"events": [pev()], "duplicate_check": "unknown"})
    assert out["verdict"] == "undecidable"
    assert out["family"] != "create"


def test_dup_check_unrecognised_values_are_undecidable():
    # A typo or mis-pipe must land in the only state that cannot create.
    for bad in ("openfound", "none", "no duplicates", "", None, 1, ["none_found"]):
        out = decide_create({"events": [pev()], "duplicate_check": bad})
        assert out["verdict"] == "undecidable", f"{bad!r} -> {out}"
        assert out["family"] != "create"


def test_dup_check_strip_and_case_normalised():
    # strip/lower match the close_class leniency; the recognised spellings are the
    # exact three states, so normalisation can only ever produce the documented
    # outcomes (refuse / event logic), never a create the caller did not send.
    assert decide_create({"events": [pev()], "duplicate_check": " OPEN_FOUND "})["family"] == "refuse"
    assert decide_create({"events": [pev()], "duplicate_check": "None_Found"})["family"] == "create"
    assert decide_create({"events": [pev()], "duplicate_check": "None_fond"})["family"] != "create"


def test_dup_check_cli_missing_field_is_undecidable():
    # Valid JSON without the REQUIRED field: the GATE (not the routine's compliance)
    # returns undecidable. This is the enforcement end-to-end over the CLI the
    # routine actually uses.
    payload = json.dumps({"events": [pev()], "issue_level": "error",
                          "events_truncated": False})
    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py"), "--create"],
        input=payload, capture_output=True, text=True)
    assert proc.returncode == 0
    out = json.loads(proc.stdout)
    assert out["verdict"] == "undecidable"
    assert out["family"] != "create"


def test_dup_check_cli_open_found_refuses():
    payload = json.dumps({"events": [pev()], "issue_level": "error",
                          "events_truncated": False, "duplicate_check": "open_found"})
    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py"), "--create"],
        input=payload, capture_output=True, text=True)
    assert proc.returncode == 0
    out = json.loads(proc.stdout)
    assert out["verdict"] == "refuse-duplicate"
    assert out["family"] == "refuse"


# ---- decide_freeze: AppHang with no in-app frame (issue #4908) ----------------
#
# Fixtures are reduced from real stored Sentry events (frame lists cut to the decisive
# frames): ENVIOUSWISPR-93 (#4892, entry frames only), ENVIOUSWISPR-A6 (real app
# frames with NO filename), ENVIOUSWISPR-9F (dev build, unsymbolicated app frames),
# ENVIOUSWISPR-7F (fatal crash showing the same two entry frames).

def _sys(function):
    return {"package": "/System/Library/Frameworks/AppKit.framework/AppKit",
            "function": function, "inApp": False}


ENTRY_MAIN = {"filename": "EnviousWisprApp.swift",
              "absPath": "/Users/runner/work/EnviousWispr/EnviousWispr/Sources/EnviousWispr/EnviousWisprApp.swift",
              "function": "main", "inApp": True}
ENTRY_DOLLAR_MAIN = {**ENTRY_MAIN, "function": "EnviousWisprApp.$main"}
A6_APP_FRAME = {"filename": None, "absPath": None, "function": "SettingsSearchIndex.match",
                "package": "/Applications/EnviousWispr.app/Contents/MacOS/EnviousWispr",
                "inApp": True}
UNSYMBOLICATED_APP_FRAME = {"filename": None, "absPath": None, "function": None,
                            "package": "/Applications/EnviousWispr.app/Contents/MacOS/EnviousWispr",
                            "inApp": True}
FREEZE_FRAMES = [_sys("start"), ENTRY_MAIN, ENTRY_DOLLAR_MAIN, _sys("App.main"),
                 _sys("mach_msg2_trap")]


def fev(frames=None, *, mech=None, release="com.enviouswispr.app@2.6.1",
        env="production", build="release", level_tag="error", level=None,
        values=None, tags=None, user="u1"):
    """A production AppHang event shaped like Sentry's full event JSON (#4892)."""
    mech = mech if mech is not None else {"type": "AppHang"}
    if values is None:
        values = [{"type": "App Hanging", "mechanism": mech,
                   "stacktrace": {"frames": FREEZE_FRAMES if frames is None else frames}}]
    if tags is None:
        tags = [{"key": "release", "value": release}, {"key": "environment", "value": env},
                {"key": "app.build_type", "value": build}, {"key": "level", "value": level_tag}]
    e = {"entries": [{"type": "exception", "data": {"values": values}}], "tags": tags,
         "release": {"version": release}}
    if level is not None:
        e["level"] = level
    if user is not None:
        e["user"] = {"id": user}
    return e


def many(n=3, **kw):
    """n events of the same shape from n distinct production users."""
    return [fev(user=f"u{i}", **kw) for i in range(n)]


def df(events, **kw):
    return decide_freeze({"events": events, "events_truncated": False,
                          "events_unreadable": False, "issue_level": "error", **kw})


def test_freeze_all_entry_frames_only_is_routed_p3():
    out = df([fev() for _ in range(100)])
    assert out["verdict"] == "freeze-no-app-frame"
    assert out["family"] == "route-freeze"
    assert out["severity_cap"] == "P3"
    assert out["event_count"] == 100


def test_freeze_truncated_sample_still_routes():
    # decision: the latest-100 sample decides; "more events exist" does not block
    assert df([fev()], events_truncated=True)["family"] == "route-freeze"


def test_freeze_named_app_frame_without_filename_scores_as_today():
    # pins inApp-over-filename: ENVIOUSWISPR-A6's real app frames carry no filename
    out = df(many(3, frames=FREEZE_FRAMES + [A6_APP_FRAME]))
    assert out["family"] == "score" and out["severity_cap"] is None


def test_freeze_one_app_frame_event_among_100_scores_as_today():
    # qualified run, then one real in-app hang in the sample on the next run -> score
    events = ([fev(user=f"u{i % 3}") for i in range(99)]
              + [fev(FREEZE_FRAMES + [A6_APP_FRAME], user="u0")])
    assert df(events[:99])["family"] == "route-freeze"
    assert df(events)["family"] == "score"
    # the existing create gate then decides whether a ticket is filed (not a comment)
    gate = decide_create({"events": [{"release": "com.enviouswispr.app@2.6.1",
                                       "environment": "production",
                                       "build_type": "release", "level": "error",
                                       "user_id": "u1"}],
                          "duplicate_check": "none_found", "events_truncated": False})
    assert gate["family"] == "create"


def test_freeze_unsymbolicated_app_frames_in_production_score_as_today():
    # the 9F frames (inApp, no function), with production/release tags substituted
    out = df(many(3, frames=FREEZE_FRAMES + [UNSYMBOLICATED_APP_FRAME]))
    assert out["family"] == "score"


def test_freeze_9f_dev_build_fixture_is_digest_only():
    # one-freeze-issue rule: a freeze seen only on our own development builds is
    # never filed and never commented on #4604 (#5219/#5221 on 2026-12-04)
    out = df([fev(FREEZE_FRAMES + [UNSYMBOLICATED_APP_FRAME], env="development",
                  build="debug", release="com.enviouswispr.app@2.6.1-3-gabc123-dev")])
    assert out["family"] == "digest-freeze" and out["verdict"] == "freeze-dev-only"
    assert out["severity_cap"] is None
    # a production-tagged event with a -dev release string is development too
    assert df([fev(release="com.enviouswispr.app@2.6.1-3-gabc123-dev")])["family"] == "digest-freeze"
    # development environment on a Release-configuration dev build
    assert df([fev(env="development", build="release")])["family"] == "digest-freeze"
    # conflicting or partial tags are not development: they score
    assert df([fev(env="production", build="debug")])["verdict"] == "score-as-today"
    assert df([fev(env="development", build="")])["verdict"] == "score-as-today"
    assert df([fev(env="", build="debug")])["verdict"] == "score-as-today"
    # a truncated development-only sample may hide older production events
    dev1 = [fev(env="development", build="debug")]
    out = df(dev1, events_truncated=True, issue_user_count=1)
    assert out["verdict"] == "freeze-dev-only-unconfirmed" and out["family"] == "score"
    # completeness must be stated as false, never assumed
    for t in (None, "unknown", "false", 0):
        d = {"events": dev1, "events_unreadable": False, "issue_level": "error"}
        if t is not None:
            d["events_truncated"] = t
        assert decide_freeze(d)["verdict"] == "freeze-dev-only-unconfirmed", t


def test_freeze_dev_only_first_look_then_full_sample_digests():
    # the routine's two calls in sequence: the one-event first look is truncated and
    # must not be final; the complete page sample then digests (8Z/EP shape)
    dev = fev(FREEZE_FRAMES + [UNSYMBOLICATED_APP_FRAME], env="development", build="debug")
    first = df([dev], events_truncated=True, issue_user_count=1)
    assert first["verdict"] != "score-as-today"      # not final on first look
    full = df([dev] * 7, events_truncated=False)
    assert full["verdict"] == "freeze-dev-only" and full["family"] == "digest-freeze"


def test_freeze_dev_events_never_count_as_production_users():
    dev = [fev(FREEZE_FRAMES + [A6_APP_FRAME], env="development", build="debug",
               user=f"d{i}") for i in range(5)]
    assert df(dev)["family"] == "digest-freeze"
    # 5 dev users + 1 production user with an app frame -> few users, routed
    out = df(dev + [fev(FREEZE_FRAMES + [A6_APP_FRAME], user="p1")])
    assert out["verdict"] == "freeze-few-users" and out["prod_users"] == 1
    # a crash among dev freezes still scores
    assert df(dev + [fev(mech={"type": "nsexception"})])["family"] == "score"


def test_freeze_app_frame_under_three_production_users_is_routed():
    # #5050-#5058, #5163-#5166, #5189-#5193, #5222/#5223: one user each, own issues
    for n in (1, 2):
        out = df(many(n, frames=FREEZE_FRAMES + [A6_APP_FRAME]))
        assert out["verdict"] == "freeze-few-users", n
        assert out["family"] == "route-freeze" and out["severity_cap"] == "P3"
        assert out["prod_users"] == n
    # the same user many times is still one user
    out = df([fev(FREEZE_FRAMES + [A6_APP_FRAME], user="same") for _ in range(50)])
    assert out["verdict"] == "freeze-few-users" and out["prod_users"] == 1
    # three users -> its own issue (#5031: 6 users, fixed)
    out = df(many(3, frames=FREEZE_FRAMES + [A6_APP_FRAME]))
    assert out["family"] == "score" and out["verdict"] == "freeze-many-users"


def test_freeze_user_identity_prefers_join_tag_and_overcounts_anonymous():
    base = fev(FREEZE_FRAMES + [A6_APP_FRAME], user=None)
    # three events without any identity count as three users -> own issue
    assert df([base, base, base])["family"] == "score"
    # Sentry user.id wins over a shared PostHog join tag (never under-count)
    tagged = []
    for i in range(3):
        e = fev(FREEZE_FRAMES + [A6_APP_FRAME], user=f"machine{i}")
        e["tags"] = e["tags"] + [{"key": "analytics.distinct_id", "value": "ph1"}]
        tagged.append(e)
    assert df(tagged)["verdict"] == "freeze-many-users"
    # the join tag identifies events that carry no user.id
    for e in tagged:
        e.pop("user")
    out = df(tagged)
    assert out["verdict"] == "freeze-few-users" and out["prod_users"] == 1
    # malformed ids are anonymous (over-count), never a shared id
    odd = [fev(FREEZE_FRAMES + [A6_APP_FRAME], user=None) for _ in range(3)]
    for e, u in zip(odd, ({"id": ""}, {"id": True}, "x")):
        e["user"] = u
    assert df(odd)["family"] == "score"


def test_freeze_truncated_sample_uses_the_aggregate_user_count():
    one = [fev(FREEZE_FRAMES + [A6_APP_FRAME])]
    # not truncated: the sample decides
    assert df(one, issue_user_count=40)["verdict"] == "freeze-few-users"
    # truncated: the larger aggregate wins; a missing or bad aggregate files
    out = df(one, events_truncated=True, issue_user_count=2)
    assert out["verdict"] == "freeze-few-users"
    assert out["prod_users"] == 1          # the comment reports users actually seen
    # unstated completeness counts as truncated
    for t in ("unknown", None, "false", 0):
        d = {"events": one, "events_unreadable": False, "issue_level": "error",
             "issue_user_count": 3}
        if t is not None:
            d["events_truncated"] = t
        assert decide_freeze(d)["verdict"] == "freeze-many-users", t
    assert df(one, events_truncated=True, issue_user_count=3)["family"] == "score"
    for bad in (None, "5", -1, True, 2.5):
        assert df(one, events_truncated=True, issue_user_count=bad)["family"] == "score", bad
    # no app frame still routes at any user count (#4908)
    assert df([fev()], events_truncated=True, issue_user_count=500)["verdict"] == "freeze-no-app-frame"


def test_freeze_mixed_production_and_dev_without_app_frame_routes():
    dev = fev(env="development", build="debug")
    assert df([fev(), dev])["verdict"] == "freeze-no-app-frame"


def test_freeze_unrecognised_environment_with_ordinary_release_scores_as_today():
    # is_development() alone says "not dev" here; the positive production test must refuse
    out = df([fev(env="staging", build="beta")])
    assert out["family"] == "score"
    assert df([fev(env="production", build="")])["family"] == "score"
    assert df([fev(tags=[{"key": "release", "value": "com.enviouswispr.app@2.6.1"}])])["family"] == "score"
    # one unrecognised event among production freezes scores the whole set
    assert df([fev(), fev(env="staging", build="beta")])["family"] == "score"


def test_freeze_object_shaped_or_missing_release_scores_as_today():
    tags = [{"key": "release", "value": {"version": "2.6.1"}},
            {"key": "environment", "value": "production"},
            {"key": "app.build_type", "value": "release"}]
    assert df([fev(tags=tags)])["family"] == "score"
    dev_tags = [{"key": "environment", "value": "development"},
                {"key": "app.build_type", "value": "debug"}]
    assert df([fev(tags=dev_tags)])["family"] == "score"   # dev, but no release


def test_freeze_entry_frames_only_but_fatal_crash_scores_as_today():
    # ENVIOUSWISPR-7F: fatal nsexception crash with the same two entry frames
    crash = fev(mech={"type": "nsexception", "handled": False,
                      "meta": {"signal": {"name": "SIGABRT"}}}, level_tag="fatal")
    assert df([crash])["family"] == "score"
    # a development crash is not a dev freeze
    assert df([fev(mech={"type": "nsexception"}, env="development", build="debug")])["family"] == "score"


def test_freeze_mach_crash_scores_as_today():
    crash = fev([{"function": "closure in WordCheckRuntime.releaseForTermination",
                  "inApp": True}], mech={"type": "mach", "meta": {"mach_exception": {}}})
    assert df([crash])["family"] == "score"


def test_freeze_apphang_typed_value_with_crash_metadata_scores_as_today():
    assert df([fev(mech={"type": "AppHang", "meta": {"signal": {"name": "SIGSEGV"}}})])["family"] == "score"


def test_freeze_malformed_or_empty_crash_metadata_scores_as_today():
    assert df([fev(mech={"type": "AppHang", "meta": {"mach_exception": {}}})])["family"] == "score"
    assert df([fev(mech={"type": "AppHang", "meta": {"signal": None}})])["family"] == "score"
    assert df([fev(mech={"type": "AppHang", "meta": "x"})])["family"] == "score"
    assert df([fev(mech={"type": "AppHang", "meta": {}})])["family"] == "route-freeze"
    assert df([fev(mech={"type": "AppHang", "meta": None})])["family"] == "route-freeze"


def test_freeze_non_apphang_event_in_set_scores_as_today():
    assert df([fev(), fev(mech={"type": "nsexception"})])["family"] == "score"


def test_freeze_fatal_level_anywhere_scores_as_today():
    assert df([fev()], issue_level="fatal")["family"] == "score"
    assert df([fev(level="fatal")])["family"] == "score"
    assert df([fev(level_tag="fatal")])["family"] == "score"


def test_freeze_entry_exemption_is_exact():
    other_fn = {**ENTRY_MAIN, "function": "EnviousWisprApp.body.getter"}
    other_file = {"filename": "Other.swift", "absPath": "/x/Sources/EnviousWispr/Other.swift",
                  "function": "main", "inApp": True}
    assert df(many(3, frames=FREEZE_FRAMES + [other_fn]))["family"] == "score"
    assert df(many(3, frames=FREEZE_FRAMES + [other_file]))["family"] == "score"


def test_freeze_sources_path_with_inapp_false_scores_as_today():
    f = {"filename": "Thing.swift", "absPath": "/x/Sources/EnviousWisprPipeline/Thing.swift",
         "function": "Thing.run", "inApp": False}
    assert df(many(3, frames=FREEZE_FRAMES + [f]))["family"] == "score"


def test_freeze_handled_error_without_exception_entry_scores_as_today():
    # #4532 / ENVIOUSWISPR-7D shape: a handled message event, out of scope
    e = {"entries": [{"type": "message", "data": {}}], "tags": fev()["tags"]}
    assert df([e])["family"] == "score"


def test_freeze_unreadable_or_malformed_input_scores_as_today():
    good = fev()
    bad_inputs = [
        None, {}, "x", [], {"events": []}, {"events": None}, {"events": [None]},
        {"events": [{}]}, {"events": [{"entries": "x"}]},
        {"events": [good], "events_unreadable": True},
        {"events": [good], "events_unreadable": "true"},
    ]
    for data in bad_inputs:
        out = decide_freeze(data)
        assert out["family"] == "score" and out["severity_cap"] is None, data
    # shapes inside one event
    assert df([fev(values=[])])["family"] == "score"
    # an unreadable stack on a provable freeze counts as an app frame: it routes
    # under three production users and files at three
    for frames in ([], [{"function": "x"}], [{"function": "x", "inApp": "no"}], ["x"]):
        assert df([fev(frames)])["verdict"] == "freeze-few-users", frames
        assert df(many(3, frames=frames))["family"] == "score", frames
    assert df([{**good, "entries": good["entries"] + [None]}])["verdict"] == "score-as-today"
    assert df([{**good, "entries": good["entries"] + ["x"]}])["verdict"] == "score-as-today"
    two = good["entries"] + good["entries"]
    assert df([{**good, "entries": two}])["family"] == "score"            # two exceptions
    assert df([{**good, "entries": [{"type": "exception", "data": {"values": ["x"]}}]}])["family"] == "score"


def test_freeze_omitted_frames_score_as_today():
    # Sentry trimmed part of the stack: absence of app frames is not proven
    e = fev()
    e["entries"][0]["data"]["values"][0]["stacktrace"]["framesOmitted"] = [3, 9]
    assert df([e])["verdict"] == "freeze-few-users"
    trimmed = many(3)
    for t in trimmed:
        t["entries"][0]["data"]["values"][0]["stacktrace"]["framesOmitted"] = [3, 9]
    assert df(trimmed)["family"] == "score"
    e["entries"][0]["data"]["values"][0]["stacktrace"]["framesOmitted"] = None  # real 93 shape
    assert df([e])["verdict"] == "freeze-no-app-frame"


# founder 2026-12-15: a freeze earns its own issue only once the newest release has it.

TAGS_263 = ["v2.6.1", "v2.6.2", "v2.6.3"]


def appfreeze(release, user, **kw):
    return fev(FREEZE_FRAMES + [A6_APP_FRAME], release=f"com.enviouswispr.app@{release}",
               user=user, **kw)


def old_three():
    """The #5353 shape: three users, v2.6.1 and v2.6.2 only."""
    return [appfreeze("2.6.1", "a"), appfreeze("2.6.2", "b"), appfreeze("2.6.2", "c")]


def dfr(events, tags=TAGS_263, **kw):
    events = [{"eventID": f"e{i}", **e} for i, e in enumerate(events)]
    return df(events, **{"policy_version": 2, "refs_ok": True, "release_tags": tags,
                         "issue_event_count": len(events), **kw})


def test_freeze_not_on_the_newest_release_is_a_digest_line():
    out = dfr(old_three())
    assert (out["verdict"], out["family"]) == ("freeze-old-release", "digest-freeze")
    assert out["old_releases"] == ["v2.6.1", "v2.6.2"]
    assert out["newest_release"] == "v2.6.3"
    assert out["prod_users"] == 3 and out["severity_cap"] is None


def test_freeze_seen_on_the_newest_release_still_files():
    assert dfr(old_three() + [appfreeze("2.6.3", "d")])["verdict"] == "freeze-many-users"
    # before v2.6.3 existed the same reports were on the newest release
    assert dfr(old_three(), tags=["v2.6.1", "v2.6.2"])["verdict"] == "freeze-many-users"


def test_freeze_newest_release_is_numeric_not_text_order():
    ev10 = [appfreeze("2.6.10", u) for u in "abc"]
    assert dfr(ev10, tags=["v2.6.9", "v2.6.10"])["verdict"] == "freeze-many-users"
    ev9 = [appfreeze("2.6.9", u) for u in "abc"]
    assert dfr(ev9, tags=["v2.6.10", "v2.6.9"])["verdict"] == "freeze-old-release"


def test_freeze_old_release_needs_proof_or_it_files():
    for kw in ({"refs_ok": False}, {"refs_ok": "true"}, {"refs_ok": None},
               {"release_tags": []}, {"release_tags": None}, {"release_tags": ["v2.6.3", "junk"]},
               {"events_truncated": True, "issue_user_count": 3}, {"events_truncated": None}):
        assert dfr(old_three(), **kw)["verdict"] == "freeze-many-users", kw
    assert df(old_three())["verdict"] == "freeze-many-users"   # the old prompt sends neither
    # Sentry holds an event the pages did not return, or a page repeated one
    for count in (4, 2, None, True, "unknown"):
        assert dfr(old_three(), issue_event_count=count)["verdict"] == "freeze-many-users", count
    assert dfr(old_three(), issue_event_count="3")["verdict"] == "freeze-old-release"
    for bad in ("e0", None, ""):
        evs = old_three()
        evs[1]["eventID"] = bad
        assert dfr(evs)["verdict"] == "freeze-many-users", bad
    # a release with no tag, or two sources that disagree, is doubt
    assert dfr(old_three() + [appfreeze("2.5.0", "d")])["verdict"] == "freeze-many-users"
    clash = appfreeze("2.6.2", "d")
    clash["release"] = {"version": "com.enviouswispr.app@2.6.3"}
    assert dfr(old_three() + [clash])["verdict"] == "freeze-many-users"


def test_freeze_old_release_ignores_development_events():
    dev = appfreeze("2.6.3", "me", env="development", build="debug")
    assert dfr(old_three() + [dev])["verdict"] == "freeze-old-release"


def test_freeze_old_release_never_changes_crashes_or_4604_routing():
    crash = old_three()
    crash[0]["tags"][-1] = {"key": "level", "value": "fatal"}
    assert dfr(crash)["verdict"] == "score-as-today"
    assert dfr(old_three()[:2])["verdict"] == "freeze-few-users"
    assert dfr(many(3))["verdict"] == "freeze-no-app-frame"


def test_freeze_prompt_wires_the_newest_release_check():
    prompt = (Path(__file__).resolve().parent / "routine-prompt-tik-sentry.md").read_text()
    body = prompt.split("-->", 1)[1]
    step = body.split("**1.5. Freeze gate")[1].split("**2.")[0]
    for key in ('"refs_ok": refs_ok', '"release_tags": tags', "/tmp/tik-refs.txt",
                "/tmp/tik-release-tags.txt", "`freeze-old-release`", "`newest_release`",
                '"issue_event_count": int(count)', "re-read AFTER the last page"):
        assert key in step, key
    assert "`old release freeze {shortId}: {prod_users} users on" in body


def test_freeze_prompt_requires_duplicate_check_none_found_and_cheap_first_look():
    prompt = (Path(__file__).resolve().parent / "routine-prompt-tik-sentry.md").read_text()
    assert "`duplicate_check` is `none_found`" in prompt   # routing only after a clean Step 2
    assert "Run the helper on the latest event alone first" in prompt  # no 10-page fetch for crashes


def test_freeze_one_value_with_app_frame_among_two_scores_as_today():
    ok = {"type": "App Hanging", "mechanism": {"type": "AppHang"},
          "stacktrace": {"frames": FREEZE_FRAMES}}
    bad = {"type": "App Hanging", "mechanism": {"type": "AppHang"},
           "stacktrace": {"frames": FREEZE_FRAMES + [A6_APP_FRAME]}}
    assert df([fev(values=[ok, bad], user=f"u{i}") for i in range(3)])["family"] == "score"
    assert df([fev(values=[ok, bad])])["verdict"] == "freeze-few-users"


def test_freeze_output_family_is_always_a_known_family():
    assert set(FREEZE_VERDICT_FAMILY.values()) == {"score", "route-freeze", "digest-freeze"}
    # the routine's first look treats exactly this verdict as final
    assert [v for v, f in FREEZE_VERDICT_FAMILY.items() if f == "score"] == [
        "freeze-many-users", "freeze-dev-only-unconfirmed", "score-as-today"]
    for data in (None, {}, {"events": [fev()]}, {"events": [fev(), None]},
                 {"events": [fev(env="development", build="debug")]}):
        assert decide_freeze(data)["family"] in {"score", "route-freeze", "digest-freeze"}
    # only route-freeze carries a cap
    for v, fam in FREEZE_VERDICT_FAMILY.items():
        out = _out_freeze(v, "x")
        assert (out["severity_cap"] == "P3") == (fam == "route-freeze")


def _cli_freeze(payload: str):
    proc = subprocess.run(
        [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py"), "--freeze"],
        input=payload, capture_output=True, text=True)
    assert proc.returncode == 0
    return json.loads(proc.stdout)


def test_freeze_cli_caught_error_is_exit_zero_score_helper_error():
    for payload in ("not json", "", "{"):
        out = _cli_freeze(payload)
        assert out["family"] == "score"
        assert out["severity_cap"] is None
        assert out["reason"].startswith("helper-error")


def test_freeze_cli_routes_a_qualifying_set():
    out = _cli_freeze(json.dumps({"events": [fev()], "issue_level": "error",
                                  "events_truncated": False, "events_unreadable": False}))
    assert out["family"] == "route-freeze" and out["severity_cap"] == "P3"


def test_freeze_prompt_treats_an_invalid_family_as_score():
    # the invalid-family recovery is routine prose; bind the prompt to it so the
    # sentence cannot be dropped without this test failing
    prompt = (Path(__file__).resolve().parent / "routine-prompt-tik-sentry.md").read_text()
    assert "whose `family` is not `score`, `route-freeze` or `digest-freeze`" in prompt
    assert '"issue_user_count"' in prompt   # the truncated-sample guard needs the aggregate
    assert "dev-build freeze {shortId}" in prompt
    assert "only verdict `score-as-today` is final" in prompt   # first look
    assert "set `EVENTS_TRUNCATED=false`" in prompt
    assert "freeze check failed for {shortId}" in prompt
    assert "decide this BEFORE reading #4604" in prompt   # unknown duplicate check never reads #4604
    assert "all pages up to 10 (1000 comments" in prompt   # newest comments must be seen
    assert "--freeze" in prompt
    # large input goes through files and stdin, never a command-line argument
    assert "NEVER put event JSON in a command line" in prompt
    assert "--freeze < /tmp/tik-freeze-input.json" in prompt
    assert "echo '{\"events\":[...],\"events_truncated\"" not in prompt.split("**1.5.")[1].split("**3.")[0]


# ---- policy_version 2 (#5299) ------------------------------------------------
#
# Without the integer policy_version 2 every gate is the legacy gate (the routine
# clones main before the new prompt is deployed). With it: raw Sentry events,
# `digest-dev-fatal`, and the shared severity scorer.

V2 = {"policy_version": 2}
RECENT = ["v2.6.3", "v2.6.2"]


def rawev(*, release="com.enviouswispr.app@2.6.3", env="production", build="release",
          level="error", user="u1", synthetic=None, level_where="tag"):
    """A raw Sentry event: fields only in tags[] / user.id / release {"version"}."""
    tags = [{"key": "release", "value": release}, {"key": "environment", "value": env},
            {"key": "app.build_type", "value": build}]
    if level_where == "tag":
        tags.append({"key": "level", "value": level})
    if synthetic is not None:
        tags.append({"key": "synthetic", "value": synthetic})
    e = {"tags": tags, "release": {"version": release},
         "dateCreated": "2026-12-08T00:00:00Z", "entries": []}
    if level_where == "top":
        e["level"] = level
    if user is not None:
        e["user"] = {"id": user}
    return e


def dc2(events, **kw):
    return decide_create({**V2, "events": events, "events_truncated": False,
                          "duplicate_check": "none_found", "recent_releases": RECENT, **kw})


def test_v2_only_for_integer_two():
    base = {"events": [cev(level="fatal")], "events_truncated": False,
            "duplicate_check": "none_found"}
    for pv in (None, "2", True, False, 2.0, 1, "3", 3.0, "null"):
        data = dict(base) if pv is None else {**base, "policy_version": pv}
        out = decide_create(data)
        assert out["verdict"] == "create-dev-fatal" and "severity" not in out, pv
    assert decide_create({**base, **V2})["verdict"] == "digest-dev-fatal"


def test_v2_raw_tags_recognise_a_development_build():
    # a raw event whose environment lives only in tags[] is development, not production
    out = dc2([rawev(env="development", build="debug", level="error")])
    assert out["verdict"] == "digest-dev-only"


def test_v2_dev_only_fatal_is_digest_and_truncated_is_create():
    assert dc2([rawev(env="development", build="debug", level="fatal")])["verdict"] == \
        "digest-dev-fatal"
    assert dc2([rawev(env="development", build="debug", level="fatal")],
               events_truncated=True)["verdict"] == "create"


def test_v2_conflicting_build_fatal_is_created_not_digested():
    out = dc2([rawev(env="production", build="debug", level="fatal", user=u) for u in "abc"])
    assert out["verdict"] == "create"


def test_v2_conflicting_build_handled_error_is_created():
    assert dc2([rawev(env="production", build="debug")])["verdict"] == "create"


def test_v2_reopen_conflicting_build_is_manual_review():
    base = {**V2, "closed_at": CLOSED, "close_class": "fixed",
            "fix_released_version": "v2.6.2", "fix_merged": True,
            "latest_release": "v2.6.3", "events_truncated": False}
    conflict = rawev(env="production", build="debug")
    assert decide({**base, "events": [conflict]})["verdict"] == "ambiguous"
    # a proven production event on the fix release still goes to the PRIOR/NEW judgment
    assert decide({**base, "events": [rawev(), conflict]})["verdict"] == "reopen-eligible"
    # a pre-fix tail plus an uncertain event cannot prove the hold
    old = rawev(release="com.enviouswispr.app@2.6.0")
    assert decide({**base, "events": [old, conflict]})["verdict"] == "ambiguous"
    # class-driven verdicts stand
    assert decide({**base, "close_class": "duplicate", "events": [conflict]}
                  )["verdict"] == "route-to-canonical"


def _reopen_base():
    return {**V2, "closed_at": CLOSED, "close_class": "fixed",
            "fix_released_version": "v2.6.2", "fix_merged": True,
            "latest_release": "v2.6.3", "events_truncated": False, "recent_releases": RECENT}


def test_v2_reopen_synthetic_post_fix_is_not_a_recurrence():
    pre = rawev(release="com.enviouswispr.app@2.6.0")
    out = decide({**_reopen_base(), "events": [rawev(synthetic="true"), pre]})
    assert out["verdict"] == "hold-prefix-tail"


def test_v2_reopen_uncertain_event_does_not_erase_proven_recurrence():
    old_conflict = rawev(release="com.enviouswispr.app@2.6.0", env="production", build="debug")
    out = decide({**_reopen_base(), "events": [rawev(user="a"), old_conflict]})
    assert out["verdict"] == "reopen-eligible"
    assert out["eligible_count"] == 1 and out["prod_users_recent"] == 1
    # post-fix evidence only from an unproven build: manual review
    staging = rawev(env="staging", build="")
    assert decide({**_reopen_base(), "events": [staging]})["verdict"] == "ambiguous"


def test_v2_explicit_debug_build_without_env_is_development():
    e = {"build_type": "debug", "level": "error", "release": "com.enviouswispr.app@2.6.3",
         "user_id": "dev", "dateCreated": "2026-12-08T00:00:00Z"}
    assert dc2([e])["verdict"] == "digest-dev-only"


def test_v2_identity_validation_is_the_same_for_every_source():
    float_id = rawev(level="fatal", user=None)
    float_id["user_id"] = 1.5
    nested = rawev(level="fatal", user=None)
    nested["user"] = {"id": 2.5}
    assert sev([rawev(level="fatal", user="a"), rawev(level="fatal", user="b"),
                float_id]) == "P1"
    assert sev([rawev(level="fatal", user="a"), rawev(level="fatal", user="b"),
                nested]) == "P1"


def test_v2_synthetic_event_does_not_block_a_dev_only_digest():
    out = dc2([rawev(env="development", build="debug", level="fatal"),
               rawev(level="fatal", synthetic="true")])
    assert out["verdict"] == "digest-dev-fatal"


def test_v2_digest_needs_the_sample_stated_complete():
    for trunc in (None, "unknown", "true", True):
        for level in ("fatal", "error"):
            out = dc2([rawev(env="development", build="debug", level=level)],
                      events_truncated=trunc)
            assert out["verdict"] == "create", (trunc, level)
    data = {**V2, "events": [rawev(env="development", build="debug")],
            "duplicate_check": "none_found"}
    assert decide_create(data)["verdict"] == "create"   # flag missing


def test_v2_reopen_release_summary_counts_proven_production_only():
    out = decide({**_reopen_base(), "events": [rawev(user="a"),
                                               rawev(env="staging", build="", user="s")]})
    assert out["verdict"] == "reopen-eligible"
    assert sum(r["users"] for r in out["observed_production_releases"]) == 1


def test_v2_never_emits_create_dev_fatal():
    for env, build in (("development", "debug"), ("production", "debug"), ("", "debug")):
        for trunc in (True, False):
            out = dc2([rawev(env=env, build=build, level="fatal")], events_truncated=trunc)
            assert out["verdict"] != "create-dev-fatal", (env, build, trunc)


def test_severity_p0_needs_proven_production_and_known_recency():
    staging = [rawev(env="staging", build="", level="fatal", user=u) for u in "abc"]
    assert sev(staging) == "P2"   # visible, never counted as customer impact
    out = score_severity([_norm_event(e) for e in staging], RECENT)
    assert out["prod_users_recent"] == 0 and out["prod_users_all"] == 0
    # a recent unproven event does not displace older proven production fatals
    older = [rawev(release="com.enviouswispr.app@2.5.0", level="fatal", user=u) for u in "abc"]
    assert sev(older + [rawev(env="staging", build="", user="s")]) == "P2"
    # an invalid identity (tag value true) is no identity
    bad = rawev(level="fatal", user=None)
    bad["tags"].append({"key": "user.id", "value": True})
    assert sev([rawev(level="fatal", user="a"), rawev(level="fatal", user="b"), bad]) == "P1"
    prod = [rawev(level="fatal", user=u) for u in "abc"]
    out = score_severity([_norm_event(e) for e in prod], None)
    assert out["severity"] == "P2" and out["prod_users_recent"] is None
    # repeat ids count once
    assert sev([rawev(level="fatal", user="a") for _ in range(5)]) == "P1"


def test_v2_unknown_build_scores_as_today():
    # no environment / build tags at all: not provably development, so it is created
    e = {"tags": [{"key": "level", "value": "fatal"}], "user": {"id": "u1"}}
    assert dc2([e])["verdict"] == "create"


def test_v2_duplicate_gate_unchanged():
    assert decide_create({**V2, "events": [rawev()]})["verdict"] == "undecidable"
    assert decide_create({**V2, "events": [rawev()], "duplicate_check": "open_found"}
                         )["verdict"] == "refuse-duplicate"


def sev(events, recent=RECENT):
    return score_severity([_norm_event(e) for e in events], recent)["severity"]


def test_severity_rows():
    assert sev([rawev(level="fatal", user="a")]) == "P1"                       # 1-user fatal
    assert sev([rawev(level="fatal", user=u) for u in "abc"]) == "P0"          # 3-user fatal
    assert sev([rawev(level="fatal", user=u) for u in "ab"]
               + [rawev(level="fatal", user=None) for _ in range(5)]) == "P1"  # anon never P0
    assert sev([rawev(user=str(i)) for i in range(10)]) == "P0"                # 10 users
    assert sev([rawev(user=str(i)) for i in range(3)]) == "P1"
    assert sev([rawev(user="a"), rawev(user="b")]) == "P2"
    assert sev([rawev(user="a")]) == "P3"
    # zero recent users: all production scored, capped at P2
    old = [rawev(release="com.enviouswispr.app@2.5.0", level="fatal", user=u) for u in "abc"]
    assert sev(old) == "P2"
    # no recent list: every event, capped at P2 (unknown recency is never "recent")
    assert sev(old, recent=None) == "P2"


def test_severity_uses_each_events_own_level():
    # the fatal is on an old release; the recent cohort has no fatal
    evs = [rawev(release="com.enviouswispr.app@2.5.0", level="fatal", user="a"),
           rawev(user="b"), rawev(user="c")]
    assert sev(evs) == "P2"


def test_v2_create_outputs_severity_fields():
    out = dc2([rawev(level="fatal", user=u) for u in "abc"]
              + [rawev(env="development", build="debug", level="fatal", user="dev")])
    assert out["verdict"] == "create" and out["severity"] == "P0"
    assert out["prod_users_recent"] == 3 and out["prod_users_all"] == 3
    assert out["prod_events_recent"] == 3
    assert out["max_prod_release"] == "com.enviouswispr.app@2.6.3"


def _cli(mode, payload):
    args = [sys.executable, str(Path(__file__).resolve().parent / "tik_eligibility.py")]
    proc = subprocess.run(args + ([mode] if mode else []), input=payload,
                          capture_output=True, text=True)
    assert proc.returncode == 0
    return json.loads(proc.stdout)


def test_severity_mode_path_b_sample_and_failures():
    out = _cli("--severity", json.dumps({**V2, "recent_releases": RECENT,
                                         "events": [rawev(level="fatal", user=u)
                                                    for u in "ab"]}))
    assert out["severity"] == "P1" and out["prod_users_recent"] == 2
    # without the opt-in the flag is ignored (legacy reopen dispatch, no severity key)
    assert "severity" not in _cli("--severity", json.dumps({"events": []}))
    assert "severity" not in _cli("--severity", "not json")
    # Path A event list unavailable: provisional, never P0
    def prov(ev):
        return decide_severity({**V2, "events_unavailable": True, "latest_event": ev})["severity"]
    assert prov(rawev(level="fatal")) == "P1"
    assert prov(None) == "P2" and prov({}) == "P2"
    assert prov(rawev(level="error")) == "P2"
    assert prov(rawev(level="fatal", release="com.enviouswispr.app@2.6.3-4-gabc-dev")) == "P2"
    assert prov(rawev(level="fatal", env="development")) == "P2"
    assert decide_severity({**V2, "events_unavailable": True})["severity"] == "P2"


def test_v2_reopen_scores_eligible_partition_with_per_event_level():
    data = {**V2, "closed_at": CLOSED, "close_class": "fixed",
            "fix_released_version": "v2.6.2", "fix_merged": True,
            "latest_release": "v2.6.3", "events_truncated": False,
            "recent_releases": RECENT,
            "events": [dict(rawev(level="fatal", user=u), dateCreated="2026-12-08T00:00:00Z")
                       for u in "abc"]
                      + [dict(rawev(release="com.enviouswispr.app@2.6.0", user="old"),
                              dateCreated="2026-12-08T00:00:00Z")]}
    out = decide(data)
    assert out["verdict"] == "reopen-eligible" and out["severity"] == "P0"
    assert out["eligible_user_count"] == 3
    flat = {k: v for k, v in data.items() if k != "policy_version"}
    flat["events"] = [ev("com.enviouswispr.app@2.6.3", when="2026-12-08T00:00:00Z")]
    assert "severity" not in decide(flat)


# ---- v2 freeze gate: MetricKit hangs (#5299) ----------------------------------

MX = {"type": "mx_hang_diagnostic"}


def mxev(*, env="production", release="com.enviouswispr.app@2.6.3", user="u1",
         build=None, level_tag="error", when=None, meta=None):
    """A MetricKit hang event: SDK mechanism mx_hang_diagnostic; build tag optional."""
    mech = dict(MX, meta=meta) if meta is not None else dict(MX)
    tags = [{"key": "release", "value": release}, {"key": "level", "value": level_tag}]
    if env is not None:
        tags.append({"key": "environment", "value": env})
    if build is not None:
        tags.append({"key": "app.build_type", "value": build})
    e = fev(mech=mech, tags=tags, user=user, release=release)
    if when is not None:
        e["dateCreated"] = when
    return e


def df2(events, **kw):
    return df(events, policy_version=2, **kw)


def test_v2_metrickit_hang_few_users_routes_with_release():
    out = df2([mxev(user="a"), mxev(user="b")])
    assert out["family"] == "route-freeze" and out["verdict"] == "freeze-no-app-frame"
    assert out["release"] == "com.enviouswispr.app@2.6.3"


def test_metrickit_is_not_a_freeze_without_v2():
    assert df([mxev(build="release")])["verdict"] == "score-as-today"
    for pv in ("2", True, 2.0, None):
        assert df([mxev(build="release")], policy_version=pv)["verdict"] == "score-as-today"


def test_v2_metrickit_missing_build_type_by_environment():
    assert df2([mxev(env="development")])["family"] == "digest-freeze"
    assert df2([mxev(env=None)])["verdict"] == "score-as-today"
    assert df2([mxev(env="staging")])["verdict"] == "score-as-today"
    dev_rel = "com.enviouswispr.app@2.6.3-4-gabc123-dev"
    assert df2([mxev(release=dev_rel)])["verdict"] == "score-as-today"


def test_v2_metrickit_vetoes_still_apply():
    assert df2([mxev(level_tag="fatal")])["verdict"] == "score-as-today"
    assert df2([mxev(meta={"signal": {"number": 11}})])["verdict"] == "score-as-today"
    assert df2([mxev(), fev(mech={"type": "generic"})])["verdict"] == "score-as-today"
    assert df2([mxev()], events_unreadable=True)["verdict"] == "score-as-today"


def test_v2_apphang_does_not_get_the_missing_build_exception():
    tags = [{"key": "release", "value": "com.enviouswispr.app@2.6.3"},
            {"key": "environment", "value": "production"}, {"key": "level", "value": "error"}]
    assert df2([fev(tags=tags)])["verdict"] == "score-as-today"
    assert df2([fev()])["family"] == "route-freeze"   # normal AppHang control


def test_v2_metrickit_malformed_build_or_release_scores():
    bad_build = mxev()
    bad_build["tags"].append({"key": "app.build_type", "value": True})
    assert df2([bad_build])["verdict"] == "score-as-today"
    obj_build = mxev()
    obj_build["tags"].append({"key": "app.build_type", "value": {"x": 1}})
    assert df2([obj_build])["verdict"] == "score-as-today"
    num_rel = mxev()
    num_rel["tags"] = [t for t in num_rel["tags"] if t["key"] != "release"]
    num_rel["tags"].append({"key": "release", "value": 123})
    num_rel["release"] = {"version": 123}
    assert df2([num_rel])["verdict"] == "score-as-today"


def test_v2_freeze_release_comes_from_the_tag():
    e = mxev(release="com.enviouswispr.app@2.6.3")
    e["release"] = {"version": "com.enviouswispr.app@2.6.1"}
    assert df2([e])["release"] == "com.enviouswispr.app@2.6.3"


def test_v2_mixed_apphang_and_metrickit_sample():
    out = df2([fev(user="a"), mxev(user="b")])
    assert out["family"] == "route-freeze" and out["prod_users"] == 2


def test_v2_freeze_release_is_the_newest_event_not_the_highest_version():
    out = df2([mxev(release="com.enviouswispr.app@2.6.3", when="2026-12-01T00:00:00Z"),
               mxev(release="com.enviouswispr.app@2.6.2", when="2026-12-08T00:00:00Z",
                    user="b")])
    assert out["release"] == "com.enviouswispr.app@2.6.2"
    assert "release" not in df([fev()])


def test_v2_freeze_cli_first_look_and_sampled():
    one = _cli("--freeze", json.dumps({**V2, "events": [mxev()], "events_truncated": True,
                                       "issue_level": "error", "issue_user_count": 1}))
    assert one["family"] == "route-freeze"
    many = _cli("--freeze", json.dumps({**V2, "events": [mxev(user=u) for u in "abc"],
                                        "events_truncated": False, "issue_level": "error"}))
    assert many["family"] == "route-freeze" and many["release"] == "com.enviouswispr.app@2.6.3"
    assert _cli("--freeze", "not json")["family"] == "score"


# ---- checker modes: --link-route, --stamp-check (#5299) ------------------------

# Shapes of real TIK comments (gh reads 2026-12-09; ids/wording abridged). Each one
# links a fingerprint in a different wording; the marker plus the exact token is what
# they share.
MARK = "<!-- agent:sentry-triage v=4 fingerprint={fp} decision=updated severity=P3 -->"
HIST_2705 = ("**Linked from new Sentry fingerprint ENVIOUSWISPR-CR (via closed #5015, folded "
             "here on 2026-11-28):** ...\n\n" + MARK.format(fp="ENVIOUSWISPR-9R"))
HIST_4930 = ("**Linked from new Sentry fingerprints: this issue appears to track the same "
             "defect class** ...\n- ENVIOUSWISPR-AQ\n- ENVIOUSWISPR-AS\n- ENVIOUSWISPR-B3\n\n"
             + MARK.format(fp="ENVIOUSWISPR-AQ"))
HIST_4898 = ("**Sentry updates routed here, 2026-12-01:** - ENVIOUSWISPR-C9 ... "
             "- ENVIOUSWISPR-DS ...\n\n" + MARK.format(fp="ENVIOUSWISPR-C9"))


def lr(cands, **kw):
    for c in cands:
        if isinstance(c, dict) and "comments" not in c and "body" not in c:
            c["comments"] = [HIST_4898]
    return _cli("--link-route", json.dumps({**V2, "todays_match": "none",
                                            "short_id": "ENVIOUSWISPR-DS", "group_id": "7861",
                                            "extra_search_failed": False,
                                            "excluded": [4604, 9999], "candidates": cands,
                                            **kw}))


def cand(n, state="open", confirmed=True, same=True):
    return {"number": n, "state": state, "state_confirmed": confirmed, "same_defect": same}


def test_link_route_today_match_bypasses_extras():
    out = lr([cand(4898)], todays_match="clear")
    assert out["route"] == "today" and out["target"] is None


def test_link_route_one_confirmed_open_extra_is_path_b():
    out = lr([cand(4898), cand(4898)])   # the same issue found twice
    assert out["route"] == "path-b" and out["target"] == 4898


def test_link_route_closed_multiple_uncertain_stay_path_a():
    out = lr([cand(4898, "closed")])     # the DS / #5288 shape
    assert out["route"] == "path-a" and out["references"] == ["Previously linked to #4898 (closed)"]
    out = lr([cand(10, "open"), cand(11, "closed")])
    assert out["route"] == "path-a"
    assert out["references"] == ["Previously linked to #10", "Previously linked to #11 (closed)"]
    assert lr([cand(10), cand(11)])["route"] == "path-a"
    assert lr([cand(10, confirmed=False)])["route"] == "path-a"
    assert lr([cand(10, "open"), cand(10, "closed")])["route"] == "path-a"
    for failed in (True, None, "unknown", "false"):
        assert lr([cand(10)], extra_search_failed=failed)["route"] == "path-a", failed
    no_flag = _cli("--link-route", json.dumps({**V2, "todays_match": "none",
                                               "candidates": [cand(10)]}))
    assert no_flag["route"] == "path-a"
    assert lr([cand(10, same=False)]) == {"route": "path-a", "target": None, "references": [],
                                          "reason": "no clear extra target; normal filing"}
    assert lr([cand(4604), cand(9999)])["references"] == []   # trackers excluded
    assert lr([{"number": True, "state": "open", "state_confirmed": True,
                "same_defect": True}, None, 5])["route"] == "path-a"
    assert lr([cand(10)], todays_match=None)["route"] == "path-a"


def sc(**kw):
    return _cli("--stamp-check", json.dumps({**V2, **kw}))


STAMP = {"class": "fixed", "fix_commit": "abc1234", "fix_released": "v2.6.3", "canonical": None}


def test_stamp_check_states():
    assert sc(stamp=None)["status"] == "absent"
    assert sc()["status"] == "rejected"   # field omitted: not proof of "no stamp"
    ok = dict(stamp=STAMP, stamp_created_at="2026-12-05T00:00:00Z",
              latest_reopened_at="2026-12-01T00:00:00Z", timeline_readable=True,
              tag_contains_sha=True)
    assert sc(**ok)["status"] == "trusted"
    assert sc(**{**ok, "latest_reopened_at": None})["status"] == "trusted"
    assert sc(**{**ok, "latest_reopened_at": "2026-12-06T00:00:00Z"})["status"] == "rejected"
    # written in the same second as the reopen: not strictly before, trusted
    assert sc(**{**ok, "latest_reopened_at": "2026-12-05T00:00:00Z"})["status"] == "trusted"
    assert sc(**{**ok, "stamp_created_at": "garbage"})["status"] == "rejected"
    # unreadable timeline skips only the timing check
    assert sc(**{**ok, "latest_reopened_at": "2026-12-06T00:00:00Z",
                 "timeline_readable": False})["status"] == "trusted"
    assert sc(**{**ok, "timeline_readable": False, "tag_contains_sha": False}
              )["status"] == "rejected"
    assert sc(**{**ok, "tag_contains_sha": None})["status"] == "rejected"
    # no concrete release claimed: nothing to verify
    assert sc(**{**ok, "stamp": dict(STAMP, fix_released="none"),
                 "tag_contains_sha": None})["status"] == "trusted"
    assert sc(**{**ok, "stamp": "class=fixed"})["status"] == "rejected"
    for bad in ({}, dict(STAMP, fix_commit="none"), dict(STAMP, fix_commit="xyz"),
                dict(STAMP, fix_released="2.6.3"), dict(STAMP, fix_released=None),
                dict(STAMP, **{"class": "made-up"})):
        assert sc(**{**ok, "stamp": bad})["status"] == "rejected", bad
    unreleased = dict(STAMP, fix_released="none")
    assert sc(**{**ok, "stamp": unreleased, "tag_contains_sha": None})["status"] == "trusted"


def test_link_route_historical_comment_shapes():
    for sid, body in (("ENVIOUSWISPR-CR", HIST_2705), ("ENVIOUSWISPR-AS", HIST_4930),
                      ("ENVIOUSWISPR-DS", HIST_4898)):
        out = lr([dict(cand(1), comments=[body])], short_id=sid)
        assert out["route"] == "path-b", sid
    # exact token only: C2 is not C23 / C9 prefix
    assert lr([dict(cand(1), comments=[HIST_4898])], short_id="ENVIOUSWISPR-C")["route"] == "path-a"
    assert lr([dict(cand(1), comments=[HIST_4898])], short_id="ENVIOUSWISPR-D")["route"] == "path-a"
    # no marker (a human comment) and routed-freeze bookkeeping do not count
    human = "Duplicate of ENVIOUSWISPR-DS, closing."
    assert lr([dict(cand(1), comments=[human])])["route"] == "path-a"
    routed = HIST_4898.replace("decision=updated", "decision=routed-freeze")
    assert lr([dict(cand(1), comments=[routed])])["route"] == "path-a"
    # body URL evidence by group id or shortId; a different group id does not count
    url_body = "See https://envious-labs-llc.sentry.io/issues/7861/ for details"
    assert lr([dict(cand(1), comments=[], body=url_body)])["route"] == "path-b"
    other = "See https://envious-labs-llc.sentry.io/issues/78610/"
    assert lr([dict(cand(1), comments=[], body=other)])["route"] == "path-a"
    assert lr([cand(1)], short_id=None)["route"] == "path-a"
    # look-alike hosts and paths are not Sentry issue links
    for fake in ("https://notsentry.io/issues/7861/",
                 "https://envious-labs-llc.sentry.io/settings/?next=/issues/7861/",
                 "https://envious-labs-llc.sentry.io/issues/7861bogus/",
                 "https://sentry.io.evil.example/issues/7861/"):
        assert lr([dict(cand(1), comments=[], body=fake)])["route"] == "path-a", fake
    assert lr([dict(cand(1), comments=[],
                    body="https://sentry.io/organizations/envious/issues/ENVIOUSWISPR-DS/events/x/")]
              )["route"] == "path-b"
    # a broken marker is not the routine's marker
    broken = HIST_4898.replace("<!-- agent:sentry-triage v=4", "<!-- agent:sentry-triage")
    assert lr([dict(cand(1), comments=[broken])])["route"] == "path-a"
    unclosed = "ENVIOUSWISPR-DS <!-- agent:sentry-triage v=4 fingerprint=ENVIOUSWISPR-DS"
    assert lr([dict(cand(1), comments=[unclosed])])["route"] == "path-a"
    for weak in ("<!-- agent:sentry-triage v=4 -->", "<!-- agent:sentry-triage v=4 garbage -->",
                 "<!-- agent:sentry-triage v=4 decision=updated -->"):
        assert lr([dict(cand(1), comments=["ENVIOUSWISPR-DS " + weak])])["route"] == "path-a", weak
    assert lr([dict(cand(1), comments=[],
                    body="https://sentry.io/issues/7861events/x/")])["route"] == "path-a"


def _prompt() -> str:
    return (Path(__file__).resolve().parent / "routine-prompt-tik-sentry.md").read_text()


def test_v2_prompt_every_helper_call_opts_in():
    body = _prompt().split("-->", 1)[1]   # skip the history header comment
    lines = body.splitlines()
    calls = [i for i, l in enumerate(lines)
             if "tik_eligibility.py --" in l or "tik_eligibility.py <" in l]
    assert len(calls) >= 7, calls   # freeze, link-route, create x2, severity, stamp-check, reopen
    v3 = []
    for i in calls:
        window = "\n".join(lines[max(0, i - 8):i + 4])
        if "--link-route" in lines[i] or "$CREATE_INPUT_V3" in lines[i]:
            assert '"policy_version": 3' in window, lines[i]   # #5300: these two only
            v3.append(i)
        else:
            assert '"policy_version": 2' in window or "`policy_version: 2`" in window, lines[i]
    assert len(v3) == 2, v3


def test_v3_prompt_wiring_is_present():
    p = _prompt()
    assert "REFS_OK=true" in p and "sort -V" in p and "RECENT_RELEASES` below stays the severity input" in p
    assert "Ignore `tik-receipt` comments entirely (#5300)" in p
    assert "a receipt-only search hit is not a candidate" in p
    assert "**6.6. Closed-link hold and old-release wait (#5300" in p
    assert "every failure below uses it" in p and "go to Step 7 with the SAVED result" in p
    assert "re-read `#{closed_target}` state and `closed_at` now, even if the receipt will be throttled" in p
    assert "Never reopen, relabel or edit the closed issue." in p
    assert "<!-- tik-receipt key={shortId}|{receipt_key} -->" in p
    assert "Never put a `sentry-issue-id`, `agent:sentry-triage` or `tik-close` marker in a receipt." in p
    assert "held on closed #N {shortId}" in p and "old release only {shortId}" in p
    assert "DIGEST LINE: <line>" in p
    assert "/tmp/tik-refs.txt" in p and "/tmp/tik-release-tags.txt" in p and "Never rebuild them later in the run." in p
    assert "proceed to step 6.6 first" in p and "step 6.6 either did not apply or sent it here" in p
    assert "refs/heads/main:refs/remotes/origin/main" in p
    assert "Step 2.6's own search, when it ran, finished with no error" in p
    assert "`incomplete_results` was not `true`" in p
    assert '"trusted_comments": [<the same bodies, only for comments whose `author_association` is OWNER, MEMBER or COLLABORATOR>]' in p
    assert "Only a `tik-close` stamp counts here" in p and "`author_association` must be `OWNER`, `MEMBER` or `COLLABORATOR`" in p
    assert '"issue_event_count"' in p
    assert '"issue_level": <level>` (this replaces the step 6.5 value)' in p
    assert "skipped because the event has no search term" in p and "mv -f /tmp/tik-refs.new /tmp/tik-refs.txt" in p
    assert "a `tik-close` stamp no more than 15 seconds before `closed_at` and no more than 10 minutes after it" in p and "`state_reason` must be `completed`" in p
    assert "a tag missing from the saved list is unknown" in p and "the helper's canonical form only" in p
    assert "only when its `class` is `fixed` or `fixed-merged-unreleased`" in p and "receipt pending" in p
    assert "Set the receipts aside" in p and "one of the receipts set aside in item 1" in p
    receipt = p.split("Receipt comment (step 6.6 only", 1)[1].split("```", 2)[1]
    assert "agent:sentry-triage" not in receipt and "sentry-issue-id" not in receipt
    assert "\u2014" not in receipt and "\u2013" not in receipt


def test_v2_prompt_wiring_is_present():
    # sentences the scenario drivers below already bind through _rule are not repeated
    p = _prompt()
    # Step 0: history for Path C ancestry; recency list for severity
    assert "git fetch --unshallow --tags origin main" in p
    assert "RECENT_RELEASES" in p and "caps severity at P2" in p
    # Step 2 / 2.6b
    assert "Drop #4604 and the `TIK daily digest` tracker first" in p
    assert '--link-route < "$LINK_INPUT"' in p
    assert "does not contain `decision=routed-freeze`" in p
    assert "exactly `absent`, `trusted` or `rejected` → treat as `rejected`" in p
    # severity: Path A after the fetch, provisional on failure, Path B literal only
    assert '{"policy_version": 2, "events_unavailable": true' in p and "never P0" in p
    assert "A page that FAILS to load" in p and '"state_confirmed": false' in p
    assert "pass `null` (local tags may be stale" in p and "Step 2.6 search failed for {shortId}" in p
    assert "label update failed #N {shortId}" in p and "UNDELIVERED: <line>" in p
    assert "a nonzero exit is a failed lookup, never an empty one" in p
    assert "in the same update" not in p                         # one label-write order only
    assert "or whose `verdict` is missing or does not belong to that family" in p
    for branch in ("- **`manual-review`**", "  5. **UNKNOWN**"):   # receipt before any write
        line = next(l for l in p.splitlines() if l.startswith(branch))
        assert line.index("FIRST append") < min(line.index(w) for w in ("post", "add", "label") if w in line)
    assert "remove it as the LAST write" in p and "a failed comment leaves the label in place" in p
    assert p.count("`incomplete_results: true`") == 2                 # link search and digest lookup
    assert "label-remove (stale `tik-needs-review`, #5299), or comment-write failure" in p
    assert "a `{Pn}` LOWER than the current P label never replaces it" in p   # shared issue
    assert "a Path C duplicate redirect, when not every page" in p and "linked {shortId} →" not in p
    assert "only when that is exactly `P0`, `P1`, `P2` or `P3`" in p
    assert "keep the issue's actual P label" in p
    # digest delivery
    assert "TIK daily digest" in p and "DIGEST DELIVERY FAILED" in p
    assert "dev-build crash {shortId}" in p
    assert "freeze recurrence {shortId}: closed as duplicate of #4604" in p   # no Path B/C post
    assert "needs review #N {shortId}" in p


def test_v2_prompt_dropped_the_old_rules():
    p = _prompt()
    assert "P0 = `level=fatal` OR `userCount>=10`" not in p   # aggregate scoring, #4769
    assert "post the throttled comment below" not in p          # one #4604 post per fingerprint
    assert "write top-level helper fields" not in p             # hand-copied tags, #4981
    # bot-written templates carry no em or en dash
    inside, block = False, []
    for line in p.splitlines():
        if line.lstrip().startswith("```"):
            if inside:
                text = "\n".join(block)
                assert "\u2014" not in text and "\u2013" not in text, text[:60]
            inside, block = not inside, []
        elif inside:
            block.append(line)


# ---- scripted prompt scenarios (plan §11) -------------------------------------
#
# The routine is prose an agent follows, so these drivers replay the prompt's routing
# for Step 2.6b, Path C step 2a, the #4604 batch and the digest against the REAL helper
# CLI. Every branch first asserts that the prompt sentence it replays still exists, so
# deleting or rewording that sentence fails here. The live behaviour is checked by the
# shadow run, not by these drivers.

def _rule(text: str) -> None:
    assert text in _prompt(), f"prompt no longer says: {text[:70]}"


def _step26b(sid, gid, cands, *, throttled=False, write_error=None):
    out = _cli("--link-route", json.dumps({**V2, "todays_match": "none", "short_id": sid,
                                           "group_id": gid, "extra_search_failed": False,
                                           "excluded": [4604], "candidates": cands}))
    digest, writes = [], []
    route = out.get("route")
    if route not in ("today", "path-b", "path-a") or (
            route == "path-b" and not isinstance(out.get("target"), int)):
        _rule("treat as `path-a` with no references")
        return "path-a", [], digest, writes
    if route == "path-b":
        t = out["target"]
        _rule("Count the link as made only after that write succeeds")
        if throttled:
            _rule("proposed link {shortId} → #{target}: update throttled")
            digest.append(f"proposed link {sid} → #{t}: update throttled")
        elif write_error:
            _rule("proposed link {shortId} → #{target}: write failed (<error>)")
            digest.append(f"proposed link {sid} → #{t}: write failed ({write_error})")
        else:
            writes.append(t)
        return "path-b", t, digest, writes
    _rule("Add every entry of `references` as its own References line")
    return "path-a", out["references"], digest, writes


def test_scenario_earlier_link_open_target_routes_to_path_b():
    route, target, digest, writes = _step26b("ENVIOUSWISPR-DS", "7861",
                                             [dict(cand(4927), comments=[HIST_4898])])
    assert (route, target, digest, writes) == ("path-b", 4927, [], [4927])


def test_scenario_earlier_link_closed_target_files_with_reference():
    route, refs, digest, _ = _step26b(
        "ENVIOUSWISPR-DS", "7861", [dict(cand(4898, state="closed"), comments=[HIST_4898])])
    assert route == "path-a" and refs == ["Previously linked to #4898 (closed)"]
    _rule("A closed earlier target is never reopened")


def test_scenario_two_open_targets_file_with_two_references():
    route, refs, _, _ = _step26b("ENVIOUSWISPR-DS", "7861",
                                 [dict(cand(10), comments=[HIST_4898]),
                                  dict(cand(11), comments=[HIST_4898])])
    assert route == "path-a" and len(refs) == 2


def test_scenario_same_line_from_a_person_is_ignored():
    human = "**Sentry updates routed here, 2026-12-01:** - ENVIOUSWISPR-DS"
    route, refs, _, _ = _step26b("ENVIOUSWISPR-DS", "7861", [dict(cand(10), comments=[human])])
    assert route == "path-a" and refs == []
    _rule("the author login is NOT proof")


def test_scenario_link_throttled_or_failed_reaches_the_digest():
    c = [dict(cand(4927), comments=[HIST_4898])]
    assert _step26b("ENVIOUSWISPR-DS", "7861", c, throttled=True)[2] == [
        "proposed link ENVIOUSWISPR-DS → #4927: update throttled"]
    assert _step26b("ENVIOUSWISPR-DS", "7861", c, write_error="HTTP 502")[2] == [
        "proposed link ENVIOUSWISPR-DS → #4927: write failed (HTTP 502)"]


def _step4_manual_review(sid, reason):
    _rule("This step alone appends the digest line, once per issue")
    return [f"needs review #1 {sid}: {reason}; next: answer the PRIOR/NEW question"]


def test_scenario_step_2a_never_writes_its_own_digest_line():
    p = _prompt()
    step2a = p.split("- **Stamp check first (#5299).**")[1].split("**3. Run the helper.**")[0]
    assert "needs review #N" not in step2a
    for kw in ({"comments_complete": False}, {"tag_contains_sha": False}):
        assert len(_path_c_stamp("ENVIOUSWISPR-7D", STAMP, **kw)[1]) == 1


def _path_c_stamp(sid, stamp, *, comments_complete=True, tag_contains_sha=None):
    """Returns (outcome, digest lines, whether a SHA scan ran)."""
    if not comments_complete:
        _rule("with the reason `comments could not be read` (step 4 writes the one digest line)")
        return "manual-review", _step4_manual_review(sid, "comments could not be read"), False
    _rule('"latest_reopened_at": null, "timeline_readable": false')
    out = _cli("--stamp-check", json.dumps({**V2, "stamp": stamp,
                                            "stamp_created_at": "2026-12-05T00:00:00Z",
                                            "latest_reopened_at": None,
                                            "timeline_readable": False,
                                            "tag_contains_sha": tag_contains_sha}))
    status = out.get("status")
    if status not in ("absent", "trusted", "rejected"):
        status = "rejected"
    if status == "rejected":
        _rule("do NOT scan any comment for a SHA")
        _rule("step 4 writes the audit comment and the one digest line")
        return "manual-review", _step4_manual_review(
            sid, f"close stamp not trusted ({out.get('reason')})"), False
    if status == "absent":
        _rule("`absent` (no stamp at all")
        return "unstamped", [], True
    return "trusted", [], False


def test_scenario_stamp_release_missing_its_commit_goes_to_review_without_sha_scan():
    outcome, digest, scanned = _path_c_stamp("ENVIOUSWISPR-7D", STAMP, tag_contains_sha=False)
    assert outcome == "manual-review" and not scanned and len(digest) == 1
    assert "v2.6.3 does not contain fix commit abc1234" in digest[0]


def test_scenario_each_rejected_stamp_gets_one_digest_line():
    bad = [({}, None), (dict(STAMP, fix_commit="none"), None), (STAMP, None)]
    lines = [l for i, (st, tc) in enumerate(bad)
             for l in _path_c_stamp(f"ENVIOUSWISPR-X{i}", st, tag_contains_sha=tc)[1]]
    assert len(lines) == 3 and all(l.startswith("needs review #1 ENVIOUSWISPR-X") for l in lines)


def test_scenario_unreadable_comments_never_mean_no_stamp():
    outcome, digest, scanned = _path_c_stamp("ENVIOUSWISPR-7D", None, comments_complete=False)
    assert outcome == "manual-review" and not scanned and len(digest) == 1
    assert _path_c_stamp("ENVIOUSWISPR-7D", None) == ("unstamped", [], True)
    assert _path_c_stamp("ENVIOUSWISPR-7D", STAMP, tag_contains_sha=True)[0] == "trusted"


def test_scenario_path_a_fetch_failure_is_provisional_never_p0():
    _rule("Severity provisional: events unavailable.")
    def prov(ev):
        return _cli("--severity", json.dumps({**V2, "events_unavailable": True,
                                              "latest_event": ev}))["severity"]
    assert prov(rawev(level="fatal")) == "P1"
    assert prov(rawev(level="fatal", build="debug")) == "P2"
    assert prov(None) == "P2"


def _freeze_case(sample, *, dup="none_found", open_at_eval=True, open_at_flush=True,
                 post_ok=True):
    """Replays Step 1.5 (3)-(6) for one fingerprint. Returns (outcome, posts, digest)."""
    _rule("the FINAL verdict from the sampled step 2 call, never the first look")
    fam = df2(sample)["family"]
    if fam != "route-freeze":
        return "score", [], []
    if dup != "none_found":
        _rule("decide this BEFORE reading #4604")
        return "undecidable", [], []
    if not open_at_eval:
        _rule("#4604 confirmed closed → continue with steps 2-8 with severity capped")
        return "path-a-p3", [], []
    batch = ["ENVIOUSWISPR-F1"]
    _rule("post ONE comment")
    if open_at_flush and post_ok:
        return "routed", [batch], []
    _rule("freeze routing failed {shortId}` to `DEV_DIGEST` for EVERY fingerprint")
    return "failed", [], [f"freeze routing failed {fp}" for fp in batch]


def test_scenario_freeze_batch_outcomes():
    hangs = [mxev(user="a"), mxev(user="b")]
    assert _freeze_case(hangs)[0] == "routed"
    mixed = hangs + [rawev(level="error")]
    assert _freeze_case(mixed)[0] == "score"            # first look said freeze, sample did not
    assert _freeze_case(hangs, dup="unknown")[0] == "undecidable"
    assert _freeze_case(hangs, open_at_eval=False)[0] == "path-a-p3"
    assert _freeze_case(hangs, open_at_flush=False)[2] == ["freeze routing failed ENVIOUSWISPR-F1"]
    assert _freeze_case(hangs, post_ok=False)[2] == ["freeze routing failed ENVIOUSWISPR-F1"]


def _deliver(digest, trackers, *, post_ok=True, confirm_ok=True):
    """Returns (comments posted, run-log lines)."""
    if not digest:
        _rule("If `DEV_DIGEST` is empty, post nothing.")
        return [], []
    exact = [t for t in trackers if t == "TIK daily digest"]
    _rule("keep only an item whose title is exactly `TIK daily digest`")
    if len(exact) == 1 and post_ok and confirm_ok:
        return [digest], ["Step 6.5 not-ticketed digest:"]
    _rule("log `DIGEST DELIVERY FAILED: <error>` followed by the full block")
    return ([digest] if len(exact) == 1 and post_ok else []), \
        ["DIGEST DELIVERY FAILED: x"] + [f"  {l}" for l in digest]


def test_scenario_digest_delivery():
    assert _deliver([], ["TIK daily digest"]) == ([], [])
    assert _deliver(["dev-build crash X"], ["TIK daily digest"])[0] == [["dev-build crash X"]]
    for kw in ({"post_ok": False}, {"confirm_ok": False}):
        log = _deliver(["dev-build crash X"], ["TIK daily digest"], **kw)[1]
        assert log[0].startswith("DIGEST DELIVERY FAILED") and "  dev-build crash X" in log
    assert _deliver(["a"], ["TIK daily digest (old)"])[1][0].startswith("DIGEST DELIVERY FAILED")
    assert _deliver(["a"], ["TIK daily digest"] * 2)[1][0].startswith("DIGEST DELIVERY FAILED")


def test_v2_unreadable_build_evidence_proves_nothing():
    fatal3 = [rawev(level="fatal", user=u) for u in "abc"]
    assert dc2(fatal3)["severity"] == "P0"                    # control: real proof
    bad = [dict(e, tags=[t if t["key"] != "app.build_type" else dict(t, value=True)
                         for t in e["tags"]]) for e in fatal3]
    assert dc2(bad)["severity"] != "P0"                       # malformed tag is no proof
    clash = [dict(e, environment="development") for e in fatal3]  # top-level contradicts tag
    assert dc2(clash)["family"] == "create"
    mx = mxev(build="release", release="com.enviouswispr.app@2.6.3-4-gabc-dev")
    assert df2([mx])["family"] == "score"                     # contradiction is not a digest
    untagged = [dict(e, tags=[t for t in e["tags"] if t["key"] != "app.build_type"])
                for e in fatal3]
    assert dc2(untagged)["severity"] != "P0"                  # only MetricKit may lack it
    top_bad = [dict(e, build_type=True) for e in fatal3]
    assert dc2(top_bad)["severity"] != "P0"                   # malformed top-level value
    mx_prod = [mxev(env="production", user=u) for u in "abc"]
    for e in mx_prod:
        e["tags"] = [t for t in e["tags"] if t["key"] != "app.build_type"]
    assert decide_severity({**V2, "events": mx_prod})["prod_users_all"] == 3               # same MetricKit rule as --freeze
    for bad in ([], [None], [{}], [{"detail": "Service Unavailable"}],
                [{"eventID": "x", "dateCreated": "2026-12-08T00:00:00Z"}],
                [{"eventID": "x", "tags": [{"key": "environment", "value": None}]}]):
        assert decide_severity({**V2, "events": bad})["severity"] is None, bad             # Path B keeps its label
    meta_only = dc2([{"eventID": "x", "dateCreated": "2026-12-08T00:00:00Z"}])
    assert meta_only["severity_basis"].startswith("severity provisional")   # Path A too
    mx_clash = dict(mxev(env="development", build="debug"), environment="production")
    assert df2([mx_clash])["family"] == "score"
    assert sc(stamp=dict(STAMP, canonical="#0"), stamp_created_at="2026-12-05T00:00:00Z",
              latest_reopened_at=None, timeline_readable=False,
              tag_contains_sha=True)["status"] == "rejected"


def test_marker_parse_has_no_slow_input():
    # the input CodeQL named for the old nested regex; that regex never returns on it
    evil = "<!-- agent:sentry-triage v=0 fingerprint=- " + "!== " * 40
    assert lr([dict(cand(1), comments=[evil + "ENVIOUSWISPR-DS"])])["route"] == "path-a"


def test_link_and_stamp_edge_shapes():
    assert lr([dict(cand(1), comments=[HIST_4898.replace("ENVIOUSWISPR-DS", "ENVIOUSWISPR-DS-x")])]
              )["route"] == "path-a"
    assert lr([dict(cand(1), comments=[], body="See https://sentry.io/issues/7861/.")]
              )["route"] == "path-b"
    assert lr([dict(cand(1), comments=[], body="https://sentry.io:abc/issues/7861/")]
              )["route"] == "path-a"
    ok = dict(stamp_created_at="2026-12-05T00:00:00Z", latest_reopened_at=None,
              timeline_readable=False, tag_contains_sha=True)
    assert sc(stamp=dict(STAMP, canonical="not an issue"), **ok)["status"] == "rejected"
    for good in (None, "none", "#none", "#4604", 4604):
        assert sc(stamp=dict(STAMP, canonical=good), **ok)["status"] == "trusted", good


def test_checker_flags_without_opt_in_are_legacy():
    for flag in ("--link-route", "--stamp-check"):
        out = _cli(flag, json.dumps({"stamp": None, "candidates": []}))
        assert "route" not in out and "status" not in out and "verdict" in out
        assert "verdict" in _cli(flag, "not json")


# ---- self-runner (no pytest dependency in the routine sandbox) --------------

# ---- policy_version 3 (#5300): closed-link hold and old-release wait ----------

V3 = {"policy_version": 3}
TAGS = ["v2.5.5", "v2.6.0", "v2.6.1", "v2.6.2", "v2.6.3"]
SHA = "a17bd62be6a84d7d1827ddc9614adbbdb9215922"


def dc3(events, **kw):
    if isinstance(events, list):
        events = [dict(e, eventID=e.get("eventID", f"ev{i}")) if isinstance(e, dict) else e
                  for i, e in enumerate(events)]
    base = {**V3, "events": events, "events_truncated": False,
            "issue_event_count": len(events) if isinstance(events, list) else None,
            "issue_level": "error",
            "duplicate_check": "none_found", "recent_releases": RECENT,
            "refs_ok": True, "release_tags": TAGS, "link_disposition": "none"}
    base.update(kw)
    return _cli("--create", json.dumps(base))


def linked(contains, fix_tag=None, target=4898, sha=SHA):
    return {"link_disposition": "selected", "closed_target": target,
            "linked_fix": {"target": target, "fix_sha": sha, "fix_tag": fix_tag,
                           "contains": contains}}


def old(rel="2.5.5", **kw):
    return rawev(release=f"com.enviouswispr.app@{rel}", **kw)


def test_v3_old_release_waits_only_two_releases_behind():
    out = dc3([old("2.5.5"), old("2.6.0")])
    assert out["verdict"] == "digest-old-release" and out["family"] == "digest", out
    assert out["newest_two"] == ["v2.6.2", "v2.6.3"] and out["old_releases"] == ["v2.5.5", "v2.6.0"]
    assert "severity" in out   # Part 1 severity is still computed
    assert dc3([old("2.6.1")])["verdict"] == "digest-old-release"
    for rel in ("2.6.2", "2.6.3"):   # one of the two newest releases files
        assert dc3([old("2.5.5"), old(rel)])["verdict"] == "create", rel


def test_v3_old_release_flips_when_another_release_ships():
    # founder-accepted: the same unfixed report waits once it is two releases old
    ev = [old("2.6.2")]
    assert dc3(ev)["verdict"] == "create"
    assert dc3(ev, release_tags=TAGS + ["v2.6.4"])["verdict"] == "digest-old-release"


def test_v3_tag_order_is_numeric():
    tags = ["v2.9.0", "v2.10.0", "v2.11.0"]
    assert dc3([old("2.9.0")], release_tags=tags)["verdict"] == "digest-old-release"
    assert dc3([old("2.10.0")], release_tags=tags)["verdict"] == "create"


def test_v3_old_release_keeps_create_on_any_doubt():
    cases = {
        "fatal": [old(level="fatal")],
        "fatal at top level": [old(level="fatal", level_where="top")],
        "unknown tag": [old("2.4.9")],
        "no level": [old(level_where="none")],
    }
    for why, ev in cases.items():
        assert dc3(ev)["verdict"] == "create", why
    conflict = old()
    conflict["level"] = "error"
    conflict["tags"] = [t for t in conflict["tags"] if t["key"] != "level"] + [
        {"key": "level", "value": "fatal"}]
    assert dc3([conflict])["verdict"] == "create"
    numeric = old(level_where="none")
    numeric["level"] = 7
    assert dc3([numeric])["verdict"] == "create"
    rel_conflict = old()
    rel_conflict["release"] = {"version": "com.enviouswispr.app@2.6.3"}
    assert dc3([rel_conflict])["verdict"] == "create"
    assert dc3([old()], events_truncated=None)["verdict"] == "create"
    assert dc3([old()], events_truncated="false")["verdict"] == "create"
    assert dc3([old()], refs_ok=None)["verdict"] == "create"
    assert dc3([old()], release_tags=["v2.6.3"])["verdict"] == "create"
    assert dc3([old()], release_tags=None)["verdict"] == "create"
    for disp in ("ambiguous", None, "selected"):
        assert dc3([old()], link_disposition=disp)["verdict"] == "create", disp
    unknown_build = old(build="debug")   # production env with a debug build
    assert dc3([old(), unknown_build])["verdict"] == "create"


def test_v3_dev_and_synthetic_events_do_not_block_or_count():
    ev = [old(), rawev(env="development", build="debug"), old("2.6.3", synthetic="true")]
    assert dc3(ev)["verdict"] == "digest-old-release"


def test_v3_never_changes_a_part1_non_create():
    assert dc3([old()], duplicate_check="open_found")["verdict"] == "refuse-duplicate"
    assert dc3([old()], duplicate_check=None)["verdict"] == "undecidable"
    dev = [rawev(env="development", build="debug", level="fatal")]
    assert dc3(dev)["verdict"] == "digest-dev-fatal"


def test_v3_closed_link_hold_when_no_release_has_the_fix():
    out = dc3([old("2.6.2"), old("2.6.3")], **linked({"v2.6.2": False, "v2.6.3": False}))
    assert out["verdict"] == "hold-on-closed" and out["family"] == "digest", out
    assert out["closed_target"] == 4898 and out["fix_sha"] == SHA and out["fix_tag"] is None
    assert out["receipt_key"] == f"{SHA}|v2.6.2,v2.6.3|untagged"
    assert "severity" in out


def test_v3_closed_link_files_linked_when_a_release_has_the_fix():
    out = dc3([old("2.6.2"), old("2.6.3")],
              **linked({"v2.6.2": False, "v2.6.3": True}, fix_tag="v2.6.3"))
    assert out["verdict"] == "create" and out["link_outcome"] == "file-new-linked", out
    assert "still seen on v2.6.3" in out["link_reference"]


def test_v3_closed_link_released_fix_holds_only_strictly_before_it():
    ev = [old("2.6.1")]
    assert dc3(ev, **linked({"v2.6.1": False}, fix_tag="v2.6.2"))["verdict"] == "hold-on-closed"
    out = dc3([old("2.6.2")], **linked({"v2.6.2": False}, fix_tag="v2.6.2"))
    assert out["verdict"] == "create" and out["link_outcome"] == "file-new"


def test_v3_closed_link_crash_always_files():
    for fix_tag in (None, "v2.6.3"):
        out = dc3([old("2.6.1", level="fatal")], **linked({"v2.6.1": False}, fix_tag=fix_tag))
        assert out["verdict"] == "create" and out["link_outcome"] == "file-new", fix_tag


def test_v3_closed_link_keeps_create_on_bad_lookup_and_never_runs_old_release():
    ev = [old("2.5.5")]   # old enough for the old-release rule
    bad = [
        linked({"v2.5.5": None}),
        linked({"v2.5.5": "false"}),
        linked({"v2.5.5": 0}),
        linked({}),
        linked({"v2.5.5": False}, sha="a17bd62"),
        linked({"v2.5.5": False}, fix_tag="v9.9.9"),
        {"link_disposition": "selected", "closed_target": 4898},
        {"link_disposition": "selected", "closed_target": 4898, "linked_fix": None},
        {**linked({"v2.5.5": False}), "closed_target": 1224},
        {"link_disposition": "selected", "closed_target": None},
    ]
    for kw in bad:
        out = dc3(ev, **kw)
        assert out["verdict"] == "create" and "v3_note" in out, (kw, out)


def test_v3_is_create_and_link_route_only():
    # every other mode still reads integer 3 as legacy (byte-identical to no version)
    sev = {"events": [rawev()], "recent_releases": RECENT}
    assert _cli("--severity", json.dumps({**sev, **V3})) == _cli("--severity", json.dumps(sev))
    stamp = {"stamp": None}
    assert _cli("--stamp-check", json.dumps({**stamp, **V3})) == _cli("--stamp-check", json.dumps(stamp))


def lr3(cands, **kw):
    for c in cands:
        if isinstance(c, dict) and "comments" not in c and "body" not in c:
            c["comments"] = [HIST_4898]
        if isinstance(c, dict) and "trusted_comments" not in c and isinstance(c.get("comments"), list):
            c["trusted_comments"] = list(c["comments"])
    return _cli("--link-route", json.dumps({**V3, "todays_match": "none",
                                            "short_id": "ENVIOUSWISPR-DS", "group_id": "7861",
                                            "extra_search_failed": False,
                                            "excluded": [4604, 9999], "candidates": cands,
                                            **kw}))


def test_v3_link_route_selects_one_bot_linked_closed_issue():
    out = lr3([cand(4898, state="closed")])
    assert out["link_disposition"] == "selected" and out["closed_target"] == 4898
    assert out["route"] == "path-a" and out["references"] == ["Previously linked to #4898 (closed)"]


def test_v3_link_route_dispositions():
    assert lr3([])["link_disposition"] == "none"
    assert lr3([cand(4898, state="closed")], extra_search_failed=True)["link_disposition"] == "ambiguous"
    assert lr3([cand(4898, state="closed"), cand(4899)])["link_disposition"] == "ambiguous"
    assert lr3([cand(4898, state="closed", confirmed=False)])["link_disposition"] == "ambiguous"
    url_only = dict(cand(4898, state="closed"), comments=[],
                    body="https://envious-labs-llc.sentry.io/issues/7861/")
    out = lr3([url_only])
    assert out["link_disposition"] == "ambiguous" and out["closed_target"] is None
    assert out["references"] == ["Previously linked to #4898 (closed)"]
    assert lr3([cand(4898)])["route"] == "path-b"


def test_v3_receipt_comment_is_not_link_evidence():
    receipt = ("TIK receipt: Sentry ENVIOUSWISPR-DS (https://envious-labs-llc.sentry.io/issues/7861/) "
               "seen again on v2.6.2. Linked to this closed issue; fix a17bd62be not released yet. "
               "No new issue opened.\n<!-- tik-receipt key=ENVIOUSWISPR-DS|" + SHA + "|v2.6.2|untagged -->")
    only = dict(cand(4898, state="closed"), comments=[receipt])
    assert lr3([only])["link_disposition"] == "none"
    assert lr([dict(cand(4898), comments=[receipt])])["route"] == "path-a"
    both = dict(cand(4898, state="closed"), comments=[receipt, HIST_4898])
    assert lr3([both])["link_disposition"] == "selected"


def test_v3_link_route_v2_output_unchanged():
    out = lr([cand(4898, state="closed")])
    assert "link_disposition" not in out and "closed_target" not in out


def test_v3_native_crash_metadata_never_waits():
    mach = fev(release="com.enviouswispr.app@2.5.5", mech={"type": "mach", "meta": {"mach_exception": {}}})
    assert dc3([mach])["verdict"] == "create"
    assert dc3([mach], **linked({"v2.5.5": False}))["link_outcome"] == "file-new"
    for mech in ({"type": "generic", "handled": False}, {"type": "nsexception"},
                 {"type": "generic", "meta": {"signal": {"number": 6}}}, {"type": "generic", "meta": "x"}):
        assert dc3([fev(release="com.enviouswispr.app@2.5.5", mech=mech)])["verdict"] == "create", mech
    handled = fev(release="com.enviouswispr.app@2.5.5", mech={"type": "generic", "handled": True})
    assert dc3([handled])["verdict"] == "digest-old-release"
    bad = fev(release="com.enviouswispr.app@2.5.5")
    bad["entries"] = "x"
    assert dc3([bad])["verdict"] == "create"


def test_v3_malformed_release_source_is_not_absent():
    for rel in ({"version": None}, {"version": 5}, {}, 7):
        e = old("2.5.5")
        e["release"] = rel
        assert dc3([e])["verdict"] == "create", rel
        assert dc3([e], **linked({"v2.5.5": False}))["verdict"] == "create", rel


def test_v3_every_source_of_a_field_must_agree():
    def with_tags(*extra, rel="2.5.5"):
        e = old(rel)
        e["tags"] = e["tags"] + [{"key": k, "value": v} for k, v in extra]
        return e
    cases = {
        "second level tag fatal": with_tags(("level", "fatal")),
        "second level tag warning": with_tags(("level", "warning")),
        "release tag with dev suffix": with_tags(("release", "com.enviouswispr.app@2.5.5-dev")),
        "second environment tag": with_tags(("environment", "development")),
        "build_type tag disagrees": with_tags(("build_type", "debug")),
        "level tag not a string": with_tags(("level", 7)),
    }
    for why, e in cases.items():
        assert dc3([e])["verdict"] == "create", why
        assert dc3([e], **linked({"v2.5.5": False}))["verdict"] == "create", why
    dev_rel = old("2.5.5-3-gabc123")
    assert dc3([dev_rel])["verdict"] == "create"
    same = with_tags(("level", "ERROR"))   # agreeing duplicates are fine
    assert dc3([same])["verdict"] == "digest-old-release"


def test_v3_link_route_missing_candidates_is_ambiguous():
    for c in (None, "x", {}):
        out = _cli("--link-route", json.dumps({**V3, "todays_match": "none", "short_id": "ENVIOUSWISPR-DS",
                                               "group_id": "7861", "extra_search_failed": False,
                                               "excluded": [4604], "candidates": c}))
        assert out["link_disposition"] == "ambiguous", c


def test_v3_review_round3_doubt_keeps_filing():
    # an omitted fix_tag is not the answer "unreleased"
    lf = linked({"v2.5.5": False})
    del lf["linked_fix"]["fix_tag"]
    assert dc3([old("2.5.5")], **lf)["verdict"] == "create"
    # an unreadable candidate makes the link search ambiguous
    for bad in (None, "x", {"number": "abc", "state": "closed"}):
        out = _cli("--link-route", json.dumps({**V3, "todays_match": "none", "short_id": "ENVIOUSWISPR-DS",
                                               "group_id": "7861", "extra_search_failed": False,
                                               "excluded": [4604], "candidates": [bad]}))
        assert out["link_disposition"] == "ambiguous", bad


def test_v3_review_round4_unreadable_keeps_filing():
    for entries in (None, "x", [{"type": "exception", "data": {"values": []}}]):
        e = old("2.5.5")
        if entries is None:
            del e["entries"]
        else:
            e["entries"] = entries
        assert dc3([e])["verdict"] == "create", entries
        assert dc3([e], **linked({"v2.5.5": False}))["verdict"] == "create", entries
    good = {"number": 4898, "state": "closed", "state_confirmed": True, "same_defect": True,
            "comments": [], "body": ""}
    for bad in ({**good, "comments": [None]}, {**good, "comments": None}, {**good, "body": 5},
                {**good, "same_defect": "yes"}, {**good, "state_confirmed": "true"},
                {**good, "state": "gone"}):
        out = _cli("--link-route", json.dumps({**V3, "todays_match": "none", "short_id": "ENVIOUSWISPR-DS",
                                               "group_id": "7861", "extra_search_failed": False,
                                               "excluded": [4604], "candidates": [bad]}))
        assert out["link_disposition"] == "ambiguous", bad
    out = _cli("--link-route", json.dumps({**V3, "todays_match": "none", "short_id": "ENVIOUSWISPR-DS",
                                           "group_id": "7861", "extra_search_failed": False,
                                           "excluded": [4604], "candidates": [good]}))
    assert out["link_disposition"] == "none"


def test_v3_release_tag_list_must_be_clean():
    for tags in (TAGS + ["v2.7.0-beta"], TAGS + [None], TAGS + ["2.7.0"]):
        assert dc3([old("2.5.5")], release_tags=tags)["verdict"] == "create", tags


def test_v3_unreadable_mechanism_fields_keep_filing():
    for mech in ({"type": "generic", "handled": "false"}, {"type": "generic", "handled": 0},
                 {"type": 5}, {"type": "generic", "handled": None}):
        e = fev(release="com.enviouswispr.app@2.5.5", mech=mech)
        want = "digest-old-release" if mech.get("handled", 1) is None else "create"
        assert dc3([e])["verdict"] == want, mech
        if want == "create":
            assert dc3([e], **linked({"v2.5.5": False}))["verdict"] == "create", mech


def test_v3_untyped_entry_keeps_filing():
    for et in (None, 5):
        e = old("2.5.5")
        e["entries"] = [{"type": et, "data": {"values": [{"mechanism": {"type": "mach", "handled": False}}]}}]
        if et is None:
            del e["entries"][0]["type"]
        assert dc3([e])["verdict"] == "create", et
        assert dc3([e], **linked({"v2.5.5": False}))["verdict"] == "create", et
    e = old("2.5.5")
    e["entries"] = [{"type": "breadcrumbs", "data": {}}]
    assert dc3([e])["verdict"] == "digest-old-release"


def test_v3_release_version_must_be_canonical():
    for rel in ("02.5.5", "2.05.5", "2.5.05", "2.5.\u0665"):
        assert dc3([old(rel)])["verdict"] == "create", rel


def test_v3_sentry_count_must_match_events_read():
    evs = [old("2.5.5")]
    assert dc3(evs)["verdict"] == "digest-old-release"
    assert dc3(evs, issue_event_count="1")["verdict"] == "digest-old-release"
    for cnt in (2, "2", None, "x", True, 1.0):
        assert dc3(evs, issue_event_count=cnt)["verdict"] == "create", cnt
        assert dc3(evs, issue_event_count=cnt, **linked({"v2.5.5": False}))["verdict"] == "create", cnt


def test_v3_event_ids_must_be_present_and_unique():
    a, b = old("2.5.5"), old("2.5.5")
    a["eventID"] = b["eventID"] = "same"
    assert dc3([a, b])["verdict"] == "create"
    assert dc3([a, b], **linked({"v2.5.5": False}))["verdict"] == "create"
    for bad in ("", 5, None):
        e = old("2.5.5"); e["eventID"] = bad
        assert dc3([e])["verdict"] == "create", bad


def test_v3_every_crash_source_keeps_filing():
    def thr(crashed):
        e = old("2.5.5")
        e["entries"] = [{"type": "threads", "data": {"values": [{"crashed": False}, {"crashed": crashed}]}}]
        return e
    def tag(k, v):
        e = old("2.5.5"); e["tags"] = e["tags"] + [{"key": k, "value": v}]
        return e
    for e in (thr(True), thr("true"), thr(None), tag("handled", "no"), tag("handled", None),
              tag("mechanism", "signal"), tag("mechanism", 3)):
        assert dc3([e])["verdict"] == "create", e
        assert dc3([e], **linked({"v2.5.5": False}))["verdict"] == "create", e
    ok = thr(False)
    ok["tags"] = ok["tags"] + [{"key": "handled", "value": "yes"}, {"key": "mechanism", "value": "generic"}]
    assert dc3([ok])["verdict"] == "digest-old-release"


def test_v3_issue_level_fatal_or_unreadable_keeps_filing():
    for il in ("fatal", "FATAL", 7, "weird", None):
        assert dc3([old("2.5.5")], issue_level=il)["verdict"] == "create", il
        assert dc3([old("2.5.5")], issue_level=il, **linked({"v2.5.5": False}))["verdict"] == "create", il
    assert dc3([old("2.5.5")], issue_level="error")["verdict"] == "digest-old-release"


def test_v3_untrusted_comment_author_never_selects():
    out = lr3([dict(cand(4898, state="closed"), comments=[HIST_4898], trusted_comments=[])])
    assert out["link_disposition"] == "ambiguous" and out["closed_target"] is None
    out = lr3([dict(cand(4898, state="closed"), comments=[HIST_4898], trusted_comments=[5])])
    assert out["link_disposition"] == "ambiguous"


def _run_all():
    fns = [v for k, v in sorted(globals().items()) if k.startswith("test_") and callable(v)]
    failed = 0
    for fn in fns:
        try:
            fn()
            print(f"PASS {fn.__name__}")
        except AssertionError as e:
            failed += 1
            print(f"FAIL {fn.__name__}: {e}")
        except Exception as e:  # noqa: BLE001
            failed += 1
            print(f"ERROR {fn.__name__}: {type(e).__name__}: {e}")
    print(f"\n{len(fns) - failed}/{len(fns)} passed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(_run_all())
