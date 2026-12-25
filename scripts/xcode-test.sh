#!/usr/bin/env bash
set -euo pipefail

# xcode-test.sh — Run the EnviousWispr logic tests through the Xcode/Tuist engine
# (#913 PR7). Canonical replacement for the retired CLT-only `swift-test.sh`
# (whose header falsely claimed "Xcode is not installed").
#
# Relation to CI (#3013, #3729): pr-check.yml's single required lane builds and
# RUNS the Release suite (`build-for-testing` + `test-without-building`,
# scripts/lib/xcode-test-run.sh). No hosted job runs the Debug suite (#3729
# removed the post-merge Debug and Release runs), so Debug validation runs
# locally. The Debug lane below is the developer's everyday run.
# --configuration Release runs Release only; legacy --release runs both.
#
# Usage:
#   scripts/xcode-test.sh                 # everyday local Debug lane; this full run
#                                         # also compiles the eval packages and
#                                         # writes the validation receipt (run once before merge)
#   scripts/xcode-test.sh --filter Target/SuiteA --filter Target/SuiteB
#                                         # one Debug run for both suites
#   scripts/xcode-test.sh --configuration Release  # release-cut validation only
#   scripts/xcode-test.sh --release       # legacy: Debug AND Release
#   scripts/xcode-test.sh --serial        # previous full Debug execution order
#   scripts/xcode-test.sh --grouped       # explicit isolated local Debug groups
#   scripts/xcode-test.sh --filter Target/Suite --result-bundle-path build/foo.xcresult
#                                         # Debug receipt at an explicit path
#   scripts/xcode-test.sh --filter Target/Suite --rerun-reason "checking a flaky test"
#                                         # run again although this exact code already has a
#                                         # result (scripts/lib/run-memory.py answers a repeat)

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
if [ "${1:-}" = "--self-test" ]; then
  shift
  python3 "$PROJECT_ROOT/scripts/lib/prepare-toolchain-syntax.py" --self-test
  python3 "$PROJECT_ROOT/scripts/lib/settings-map-fingerprint.py" --self-test
  python3 "$PROJECT_ROOT/scripts/lib/test-run-log.py" --self-test
  bash "$PROJECT_ROOT/scripts/lib/ensure-generated-test.sh"
  bash "$PROJECT_ROOT/scripts/lib/pinned-xcode-test.sh"
  if [ "$#" -gt 0 ]; then
    # Extra arguments (such as --runner PATH) belong to xcode-test-self-test.py:
    # keep the old one-file-at-a-time order for that baseline comparison.
    python3 "$PROJECT_ROOT/scripts/xcode-test-self-test.py" "$@"
    python3 "$PROJECT_ROOT/scripts/local-test-groups-test.py"
    python3 "$PROJECT_ROOT/scripts/local-test-plan-test.py"
    python3 "$PROJECT_ROOT/scripts/lib/build-folder-lock-test.py"
    exec python3 "$PROJECT_ROOT/scripts/local-ci-queue-test.py"
  fi
  # The unittest cases each build their own private fixture, so they run side by
  # side (about 30 s instead of 2.5 minutes of every push preflight).
  python3 "$PROJECT_ROOT/scripts/lib/parallel-unittest.py" --self-test
  exec python3 "$PROJECT_ROOT/scripts/lib/parallel-unittest.py" \
    "$PROJECT_ROOT/scripts/xcode-test-self-test.py" \
    "$PROJECT_ROOT/scripts/local-test-groups-test.py" \
    "$PROJECT_ROOT/scripts/local-test-plan-test.py" \
    "$PROJECT_ROOT/scripts/lib/build-folder-lock-test.py" \
    "$PROJECT_ROOT/scripts/local-ci-queue-test.py"
fi
# Before the first use of Xcode: the backup Macs, the receipt and the build all read its version.
# shellcheck source=scripts/lib/pinned-xcode.sh
. "$PROJECT_ROOT/scripts/lib/pinned-xcode.sh"
ew_use_pinned_xcode
# #3524: keep the tracked pre-push hook switched on (scripts/githooks/install.sh owns the
# policy). Silent when it is on; never stops this run.
if [ -e "$PROJECT_ROOT/scripts/githooks/install.sh" ]; then
  if "$PROJECT_ROOT/scripts/githooks/install.sh" --ensure; then :; else
    echo "==> git hooks: not active for this checkout (see the line above); CI remains the check." >&2
  fi
fi
# #2157 chunk C: shared owner for conditional project generation.
# shellcheck source=scripts/lib/ensure-generated.sh
. "$PROJECT_ROOT/scripts/lib/ensure-generated.sh"
# shellcheck source=scripts/lib/spm-seed.sh
. "$PROJECT_ROOT/scripts/lib/spm-seed.sh"
# shellcheck source=scripts/lib/log-dir.sh
. "$PROJECT_ROOT/scripts/lib/log-dir.sh"
# shellcheck source=scripts/lib/lane-verdict.sh
. "$PROJECT_ROOT/scripts/lib/lane-verdict.sh"
# #4618: the String Catalog receipt wrapper, so the Debug lane's own Dev build leaves the
# receipt the catalog check (here and in scripts/githooks/pre-push) reads.
# shellcheck source=scripts/lib/l10n-build-with-receipt.sh
. "$PROJECT_ROOT/scripts/lib/l10n-build-with-receipt.sh"
# #3729 PR-C: a full, unfiltered Debug run (no --filter, Debug or both) is the
# pre-merge proof. Every run holds one per-checkout lock; a full run compiles the three eval packages
# after the suite, and publishes .derivedData/Test/ew-validation-receipt.json
# (owner: scripts/lib/validation-receipt.py) only when the index tree it tested
# is unchanged at the end. Pushes no longer require it (founder 2026-12-18).
RECEIPT_HELPER="$PROJECT_ROOT/scripts/lib/validation-receipt.py"
VALIDATION_LOCK="$PROJECT_ROOT/.derivedData/Test/.ew-validation.lock"
VALIDATION_LOCK_HELD=0
ew_validation_cleanup() {
  [ "$VALIDATION_LOCK_HELD" = 1 ] || return 0
  if [ "$(cat "$VALIDATION_LOCK/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -f "$VALIDATION_LOCK/pid" && rmdir "$VALIDATION_LOCK" 2>/dev/null || true
  fi
  VALIDATION_LOCK_HELD=0
}
# mkdir is the atomic step. An existing lock is never reclaimed automatically: two
# contenders that both read a dead owner could otherwise each remove the other's fresh
# lock. A run stopped by a signal releases it through the EXIT trap; only a killed run
# (SIGKILL, a crash) leaves one behind, and the refusal says how to remove it.
ew_validation_lock() {
  local holder
  mkdir -p "$(dirname "$VALIDATION_LOCK")" || return 1
  if ! mkdir "$VALIDATION_LOCK" 2>/dev/null; then
    holder="$(cat "$VALIDATION_LOCK/pid" 2>/dev/null || true)"
    echo "ERROR: validation lock exists: $VALIDATION_LOCK (pid ${holder:-unknown}). Wait for that run; if no such process is running, remove the lock with: rm -r '$VALIDATION_LOCK'" >&2
    return 1
  fi
  VALIDATION_LOCK_HELD=1
  if ! printf '%s\n' "$$" > "$VALIDATION_LOCK/pid"; then
    rm -f "$VALIDATION_LOCK/pid"
    rmdir "$VALIDATION_LOCK" 2>/dev/null || true
    VALIDATION_LOCK_HELD=0
    return 1
  fi
  return 0
}
# #4461/#4507: one verdict path for a step stopped after printing nothing for
# EW_NO_OUTPUT_LIMIT_SECS (default 1200). The watchdog (scripts/lib/output-watchdog.py)
# or the group supervisor writes the diagnostic to $EW_HUNG_MARKER; whatever branch
# then ends the run, it ends here with FAIL (hung) and exit 5, after the cleanup below.
ew_hung_exit() {
  [ -n "${EW_HUNG_MARKER:-}" ] && [ -s "$EW_HUNG_MARKER" ] || return 0
  ew_lane_verdict --outcome hung "$(cat "$EW_HUNG_MARKER")" || true
  return 5
}
# #5106: one line per run in the test-run log (scripts/lib/test-run-log.py), for the
# busy-Mac routing decision. Advice only: it never changes the exit status. A backup
# Mac's child run records nothing; the dispatching run records it with the fetched lane.
ew_record_run() {  # $1 = the exit status this run ends with
  [ -z "${EW_REMOTE_CHILD:-}" ] || return 0
  local kind=filtered args=() queue_wait="${EW_QUEUE_WAIT_SECONDS:-}"
  # A run that exits between winning its slot and reading the wait file still
  # records the wait the queue helper measured for it.
  if [ -z "$queue_wait" ] && [ -n "${EW_QUEUE_WAIT_TMP:-}" ]; then
    queue_wait="$(cat "$EW_QUEUE_WAIT_TMP" 2>/dev/null || true)"
  fi
  [ "${FULL_VALIDATION:-0}" = 1 ] && kind=full
  [ "${CONFIGURATION:-}" = Release ] && kind=release
  if [ -n "${EW_REMOTE_RESULTS_FILE:-}" ]; then
    args+=(--remote-file "$EW_REMOTE_RESULTS_FILE")
  elif [ -n "${LOG_DIR:-}" ]; then
    args+=(--lane-dir "$LOG_DIR")
  fi
  python3 "$PROJECT_ROOT/scripts/lib/test-run-log.py" record --run-id "${EW_TEST_RUN_ID:-unknown}" \
    --kind "$kind" --host "${SLOT_HOST:-none}" --started "${EW_TEST_RUN_STARTED:-}" --exit "$1" \
    "--queue-wait=$queue_wait" --state "${RUN_MEMORY_STATE:-}" \
    --receipt "$PROJECT_ROOT/.derivedData/Test/ew-validation-receipt.json" ${args[@]+"${args[@]}"} || true
  if [ -s "${RUN_MEMORY_STATE:-}" ] && [ "${#args[@]}" -gt 0 ]; then
    python3 "$RUN_MEMORY" record --state "$RUN_MEMORY_STATE" --host "${SLOT_HOST:-none}" --run-exit "$1" "${args[@]}" || true
  fi
  [ -z "${RUN_MEMORY_STATE:-}" ] || rm -f "$RUN_MEMORY_STATE" || true
  [ -z "${EW_REMOTE_RESULTS_FILE:-}" ] || rm -f "$EW_REMOTE_RESULTS_FILE" || true
}
ew_exit_trap() {
  local rc=$? hung=0
  ew_hung_exit || hung=$?
  if [ "$hung" -ne 0 ]; then ew_record_run "$hung" || true; else ew_record_run "$rc" || true; fi
  ew_validation_cleanup
  ew_seed_on_exit
  [ -z "${EW_HUNG_MARKER:-}" ] || rm -f "$EW_HUNG_MARKER"
  [ -z "${EW_QUEUE_WAIT_TMP:-}" ] || rm -f "$EW_QUEUE_WAIT_TMP" || true
  [ "$hung" -eq 0 ] || exit "$hung"
}
# #5106: this run's id (retry.json must carry it) and start time (the test-run log).
EW_TEST_RUN_ID="$(/usr/bin/uuidgen 2>/dev/null | tr '[:upper:]' '[:lower:]' || true)"
[ -n "$EW_TEST_RUN_ID" ] || EW_TEST_RUN_ID="run-$$-$(date +%s)"
EW_TEST_RUN_STARTED="$(date +%s)"
export EW_TEST_RUN_ID
# Only this run's group supervisor may supply retry evidence to the Debug judge, and only
# this run's remote dispatch names (and later removes) a remote-results note.
unset EW_LANE_RETRY_EVIDENCE EW_REMOTE_RESULTS_FILE EW_QUEUE_WAIT_TMP EW_QUEUE_WAIT_SECONDS
# scripts/lib/run-memory.py owns what is remembered, when it may answer, and the text of a
# failed run. This file holds the request between its lookup and its record.
RUN_MEMORY="$PROJECT_ROOT/scripts/lib/run-memory.py"
RUN_MEMORY_STATE=""
trap ew_exit_trap EXIT
# bash exits on a signal WITHOUT running the EXIT trap, which would strand a
# seed lock. Converting each signal into a normal exit makes EXIT run.
ew_validation_interrupt() {
  local code="$1" job
  trap '' HUP INT TERM
  # Only this shell's owned async jobs. Query the job table rather than a PID
  # variable: a signal can arrive after spawn but before `$!` is assigned.
  # Wait for supervisor cleanup BEFORE EXIT releases the validation lock.
  for job in $(jobs -pr); do
    # Async shell jobs can ignore INT before Python installs its handlers.
    # TERM is safe both before startup and after cleanup handlers are ready;
    # retain the original cancellation status for this top-level caller.
    kill -TERM "$job" 2>/dev/null || true
  done
  wait || true
  exit "$code"
}
trap 'ew_validation_interrupt 129 HUP' HUP
trap 'ew_validation_interrupt 130 INT' INT
trap 'ew_validation_interrupt 143 TERM' TERM
DERIVED_DATA="${DERIVED_DATA_PATH:-$PROJECT_ROOT/.derivedData/Test}"
PROJECT="EnviousWispr.xcodeproj"
DEBUG_SCHEME="EnviousWispr"
RELEASE_SCHEME="EnviousWispr-Release"
DEST='platform=macOS,arch=arm64'
TEST_ARGS=()
CONFIGURATION="Debug"
CONFIGURATION_SELECTED=0
RELEASE_GUT_CHECK=0
CLOUD_MODEL_ROUTINE=0
RESULT_BUNDLE_PATH=""
HOST_SELECTION="auto"
FORWARD_ARGS=()
# Default keeps the existing per-invocation log directory and lane filenames.
LOG_DIR=""
# The candidate default is validated in this worktree before it reaches main.
# Groups overlap read-only source checks with the remaining serial tests;
# filtered, Release and CI invocations retain the original execution path.
TEST_EXECUTION="grouped"
EXECUTION_SELECTED=0
# #4218: real-world tests (`.realBoundaryRun`: real models, microphone, GPU, live OS state, real
# apps) run only when asked, at feature validation and before a release; the everyday lane skips them.
REAL_BOUNDARY=0

# A value that looks like an option is a missing value: `--filter A --filter
# --release` must not select a suite named `--release` and drop the lane.
option_value() {  # $1=option $2=candidate value
  case "${2:-}" in
    ""|-*) echo "ERROR: $1 needs a value" >&2; exit 2 ;;
  esac
}

ORIGINAL_ARGS=("$@")
while [ "$#" -gt 0 ]; do
  case "$1" in
    # Always run, even when this exact code already has a saved result; the test-run log keeps the text.
    --rerun-reason)
      option_value "$1" "${2:-}"
      case "$2" in *[![:space:]]*) ;; *) echo "ERROR: --rerun-reason needs a reason in words" >&2; exit 2 ;; esac
      shift 2 ;;
    --filter)
      option_value "$1" "${2:-}"
      TEST_ARGS+=("-only-testing:$2")
      FORWARD_ARGS+=("$1" "$2")
      shift 2 ;;
    --serial|--grouped)
      if [ "$EXECUTION_SELECTED" = 1 ]; then
        echo "ERROR: choose one execution option (--serial or --grouped)" >&2; exit 2
      fi
      EXECUTION_SELECTED=1
      TEST_EXECUTION="${1#--}"
      FORWARD_ARGS+=("$1")
      shift ;;
    --configuration|--release)
      if [ "$CONFIGURATION_SELECTED" = 1 ]; then
        echo "ERROR: choose one configuration option" >&2; exit 2
      fi
      CONFIGURATION_SELECTED=1
      if [ "$1" = "--release" ]; then
        CONFIGURATION="both"; shift
      else
        option_value "$1" "${2:-}"
        CONFIGURATION="$2"
        shift 2
      fi
      case "$CONFIGURATION" in
        Debug|Release|both) ;;
        *) echo "ERROR: configuration must be Debug, Release or both" >&2; exit 2 ;;
      esac ;;
    --release-gut-check) RELEASE_GUT_CHECK=1; shift ;;
    --cloud-model-routine) CLOUD_MODEL_ROUTINE=1; shift ;;
    --help|-h)
      echo "usage: scripts/xcode-test.sh [--filter TARGET/SUITE ...] [--configuration Debug|Release|both | --release] [--release-gut-check] [--cloud-model-routine] [--serial | --grouped] [--real-boundary] [--log-dir DIR] [--result-bundle-path PATH] [--host auto|local|NAME] [--rerun-reason TEXT]"
      echo "--release-gut-check: reuse the hosted gut-check build profile with --configuration Release."
      echo "--cloud-model-routine: select the dedicated Release gut-check scheme with one bundle-qualified filter."
      echo "--host: auto (default) runs here, or on a backup Mac from ~/.config/enviouswispr/mac-hosts.json when this Mac's slot is taken; a remote setup failure exits 4, never a test result."
      echo "--rerun-reason: a repeat of a finished filtered run on unchanged code is answered from its saved result (24 hours); this runs it again and logs why."
      echo "Default: one Debug run with up to four measured-cost worker groups (EW_LOCAL_TEST_WORKERS=1-4 sets this Mac's budget). --serial restores the previous order. Batch related suites with repeated --filter. Release is for release-cut validation; --release retains legacy both-config behavior. --real-boundary also runs real-world tests (real models, microphone, GPU, live OS state), which the everyday lane skips: use it when validating a feature and before a release."
      exit 0 ;;
    --result-bundle-path) option_value "$1" "${2:-}"; RESULT_BUNDLE_PATH="$2"; shift 2 ;;
    --real-boundary) REAL_BOUNDARY=1; FORWARD_ARGS+=("$1"); shift ;;
    # #4507: which Mac runs this lane. auto (default) = this Mac first, then a
    # backup Mac from ~/.config/enviouswispr/mac-hosts.json when this Mac's slot is
    # taken; local = this Mac only; a host name = that backup Mac only.
    --host) option_value "$1" "${2:-}"; HOST_SELECTION="$2"; shift 2 ;;
    # #2165: a per-invocation log directory. `run_lane` SUMS every
    # `Test run with N test` line in its log, so two runs sharing one fixed path
    # inflate the count — 10806 observed against a real 5387 — and the guard
    # below rejects only `n < 1`, so it catches an EMPTY run and passes a DOUBLED
    # one. A caller running many lanes (a mutation battery, a matrix) needs its
    # own path per row or its counts are not its own.
    --log-dir) option_value "$1" "${2:-}"; LOG_DIR="$2"; shift 2 ;;
    *) echo "usage: scripts/xcode-test.sh [--filter TARGET/SUITE ...] [--configuration Debug|Release|both | --release] [--release-gut-check] [--cloud-model-routine] [--serial | --grouped] [--real-boundary] [--log-dir DIR] [--result-bundle-path PATH] [--host auto|local|NAME] [--rerun-reason TEXT]" >&2; exit 2 ;;
  esac
done

if [ "$RELEASE_GUT_CHECK" = 1 ] && [ "$CONFIGURATION" != Release ]; then
  echo "ERROR: --release-gut-check requires --configuration Release" >&2
  exit 2
fi

if [ "$CLOUD_MODEL_ROUTINE" = 1 ]; then
  if [ "$RELEASE_GUT_CHECK" != 1 ] || [ "${#TEST_ARGS[@]}" -ne 1 ]; then
    echo "ERROR: --cloud-model-routine requires Release gut-check and one suite filter" >&2
    exit 2
  fi
  case "${TEST_ARGS[0]}" in
    -only-testing:EnviousWisprCloudModelRoutineTests/?*)
      RELEASE_SCHEME="EnviousWispr-CloudModelRoutine" ;;
    *)
      echo "ERROR: --cloud-model-routine needs an EnviousWisprCloudModelRoutineTests filter" >&2
      exit 2 ;;
  esac
fi

if [ -n "$RESULT_BUNDLE_PATH" ] && [ "$CONFIGURATION" = "both" ]; then
  echo "ERROR: --result-bundle-path requires a single configuration" >&2
  exit 2
fi

# #4293: this block is the one owner of which Xcode configuration and folder the
# local Debug lane builds in. The lane keeps its logical name "Debug" (DEBUG
# compile conditions) everywhere: logs, verdicts, EW_EXPECTED_DEBUG_TESTS and the
# receipt's `configuration`. Locally it builds in the Dev configuration inside
# .derivedData/Dev, the dev app's own folder: Dev has Debug's compiler flags
# (Project.swift devConfigSettings), so the modules the dev app compiled are
# reused instead of compiled a second time (measured: 66 s off a fresh worktree's
# test build, 48 s after a public-API edit in EnviousWisprCore). Building the
# scheme in Dev also builds and signs the dev app, so this needs the self-signed
# "EnviousWispr Dev" identity; probed like scripts/build-dev-app.sh step 1, without
# `-v`, which hides a usable self-signed identity. An explicit DERIVED_DATA_PATH,
# CI mode and a machine without that identity keep the Debug configuration in
# $DERIVED_DATA. The Release lane never moves.
DEBUG_XCODE_CONFIG="Debug"
DEBUG_DERIVED_DATA="$DERIVED_DATA"
if [ "$CONFIGURATION" != "Release" ] && [ -z "${DERIVED_DATA_PATH:-}" ] && [ -z "${CI:-}" ]; then
  if SIGNING_IDENTITIES="$(security find-identity -p codesigning 2>&1)"; then
    if grep -qF '"EnviousWispr Dev"' <<<"$SIGNING_IDENTITIES"; then
      DEBUG_XCODE_CONFIG="Dev"
      DEBUG_DERIVED_DATA="$PROJECT_ROOT/.derivedData/Dev"
    else
      echo "==> no 'EnviousWispr Dev' signing identity: the Debug lane builds in the Debug configuration ($DERIVED_DATA) and does not reuse the dev app's build"
    fi
  else
    echo "ERROR: could not list code-signing identities to choose the Debug lane's build folder:" >&2
    printf '%s\n' "$SIGNING_IDENTITIES" >&2
    exit 2
  fi
fi

if [ "$TEST_EXECUTION" = "grouped" ] && {
  [ "$CONFIGURATION" != "Debug" ] || [ "${#TEST_ARGS[@]}" -gt 0 ] ||
  [ -n "${CI:-}" ] || [ -n "${EW_LANE_REQUIRED_BUNDLES+set}" ];
}; then
  if [ "$EXECUTION_SELECTED" = 1 ]; then
    echo "ERROR: --grouped requires unfiltered local Debug without a required-bundle override" >&2
    exit 2
  fi
  TEST_EXECUTION="serial"
fi

cd "$PROJECT_ROOT"

# Xcode forwards TEST_RUNNER_* to the test process without the prefix (see the xcodebuild call
# below); the grouped supervisor inherits this environment. Unset otherwise, so a stray export can
# never turn real-world tests on in the everyday lane.
if [ "$REAL_BOUNDARY" = 1 ]; then
  export TEST_RUNNER_EW_REAL_BOUNDARY=1
  echo "==> real-boundary run: real-world tests included"
else
  unset TEST_RUNNER_EW_REAL_BOUNDARY
fi
# #4926: the test home is this run's own (set below), never a caller's.
unset TEST_RUNNER_CFFIXED_USER_HOME TEST_RUNNER_HOME

# A repeat on unchanged code is answered here, before the lock, the receipt and the queue are
# touched. A backup Mac's child run never asks: the Mac that dispatched it owns the memory.
if [ -z "${EW_REMOTE_CHILD:-}" ] && RUN_MEMORY_STATE="$(mktemp "${TMPDIR:-/tmp}/ew-run-memory.XXXXXX")"; then
  if python3 "$RUN_MEMORY" lookup --state "$RUN_MEMORY_STATE" --root "$PROJECT_ROOT" \
      --lane "$DEBUG_XCODE_CONFIG" -- ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}; then :; else
    case "$?" in
      3) exit 0 ;;
      65) exit 65 ;;
      *) echo "WARNING: run memory could not be read; running the tests" >&2 ;;
    esac
  fi
fi

FULL_VALIDATION=0
NO_RECEIPT_REASON=""
START_IDENTITY=""
# Every run takes the lock and then invalidates the previous receipt: any attempt
# changes the build and test state the receipt describes. Taken before anything is
# invalidated, so a refused run cannot disturb the run that holds it. --log-dir and
# DERIVED_DATA_PATH do not move the lock.
ew_validation_lock || exit 2
if ! python3 "$RECEIPT_HELPER" invalidate --root "$PROJECT_ROOT"; then
  echo "ERROR: could not remove the previous validation receipt" >&2
  exit 1
fi
if [ "${#TEST_ARGS[@]}" -eq 0 ] && [ "$CONFIGURATION" != "Release" ]; then
  FULL_VALIDATION=1
  if [ -n "${CI:-}" ]; then
    NO_RECEIPT_REASON="CI mode"
  elif [ -n "${EW_LANE_REQUIRED_BUNDLES+set}" ]; then
    NO_RECEIPT_REASON="EW_LANE_REQUIRED_BUNDLES overrides the required bundles"
  fi
  if [ -z "$NO_RECEIPT_REASON" ]; then
    # Captured BEFORE generation. Exit 3 is an ineligible tree (reason printed).
    if START_IDENTITY="$(python3 "$RECEIPT_HELPER" capture --root "$PROJECT_ROOT")"; then CAPTURE_RC=0; else CAPTURE_RC=$?; fi
    if [ "$CAPTURE_RC" -ne 0 ]; then
      NO_RECEIPT_REASON="the input tree is not eligible at the start (see the line above)"
      START_IDENTITY=""
      # #3729: a full local run that cannot issue push proof used to spend ~15 minutes and
      # say so only at the end. Exit 3 is an ineligible tree (fixable now: stage or remove the
      # named files); any other code is an operational failure and keeps the old behaviour.
      if [ "$CAPTURE_RC" -eq 3 ] && [ "${EW_ALLOW_NO_RECEIPT:-}" != "1" ]; then
        echo "ERROR: this full run could not issue a validation receipt (reason above), so a push of build inputs would be refused." >&2
        echo "       Stage or remove the named files and run again, or set EW_ALLOW_NO_RECEIPT=1 to run the tests without push proof." >&2
        exit 2
      fi
    fi
  fi
fi
# #4618: a run that would issue push proof first runs the cheap checks a push would
# fail on, so a 15-minute lane is never spent on a tree the pre-push hook or CI
# build-check refuses. fast-checks.sh is the one list both of them run; the
# settings-map string check is SettingsMapExportSyncTests' staleness test, compared
# string by string for the strings the map exports (#5106). The
# catalog check needs the Debug build, so it runs after that build (run_lane). A
# backup Mac's child run skips this: the dispatching run already did it here, on the
# same tree. Before the queue, so a failing tree never holds a slot.
ew_push_preflight_fail() {  # $1 = what failed
  if [ "${EW_ALLOW_NO_RECEIPT:-}" = "1" ]; then
    echo "==> push preflight: $1 failed; EW_ALLOW_NO_RECEIPT=1, so the tests run without push proof"
    NO_RECEIPT_REASON="the push preflight failed ($1)"
    return 0
  fi
  echo "ERROR: push preflight: $1 failed (output above), so a push of this tree would be refused." >&2
  echo "       Fix it and run again; nothing long has run yet. EW_ALLOW_NO_RECEIPT=1 runs the tests without push proof." >&2
  exit 1
}
if [ "$FULL_VALIDATION" = 1 ] && [ -z "$NO_RECEIPT_REASON" ] && [ -z "${EW_REMOTE_CHILD:-}" ]; then
  PREFLIGHT_START=$SECONDS
  echo "==> push preflight: scripts/ci/fast-checks.sh (the pre-push and build-check list)"
  # The hook's call (check_fast_checks): the runner reads the change and decides what it
  # needs (#3729). No fetch here: an old origin/main can only make the change look larger.
  bash "$PROJECT_ROOT/scripts/ci/fast-checks.sh" --changed-since origin/main &
  PREFLIGHT_PID=$!
  if wait "$PREFLIGHT_PID"; then PREFLIGHT_RC=0; else PREFLIGHT_RC=$?; fi
  [ "$PREFLIGHT_RC" -eq 0 ] || ew_push_preflight_fail "scripts/ci/fast-checks.sh (exit $PREFLIGHT_RC)"
  if python3 "$PROJECT_ROOT/scripts/lib/settings-map-fingerprint.py" check --root "$PROJECT_ROOT"; then PREFLIGHT_RC=0; else PREFLIGHT_RC=$?; fi
  case "$PREFLIGHT_RC" in
    0) ;;
    1) ew_push_preflight_fail "the settings-map string check" ;;
    *) echo "==> push preflight: settings-map strings could not be checked; the full run's SettingsMapExportSyncTests still will" ;;
  esac
  echo "==> phase push preflight: $((SECONDS - PREFLIGHT_START))s"
fi
# #4056: every worktree shares one local CI slot. A short Python child acquires
# flock on Bash's inherited descriptor; this shell keeps it open through setup,
# tests and eval compilation. No stale ownership record or reclaim is needed.
# Acquiring is an owned async job so the existing interrupt handler can cancel a
# queued runner's PID before EXIT releases its checkout lock. Never unlink the
# shared file or explicitly unlock from the child.
CI_QUEUE_PATH="$(python3 "$PROJECT_ROOT/scripts/local-ci-queue.py" prepare)"
exec 9<>"$CI_QUEUE_PATH"
# #4089/#4090: a filtered run is short and goes before a queued full run.
CI_QUEUE_KIND="full"
[ "${#TEST_ARGS[@]}" -gt 0 ] && CI_QUEUE_KIND="short"
# #4507: the local Mac host list (scripts/lib/mac_hosts.py). No file is today's
# single-Mac behavior; an invalid file stops the run here rather than guessing.
# The holder card it labels is informational: the flock below decides ownership.
if ! MAC_HOSTS_SHA="$(python3 "$PROJECT_ROOT/scripts/lib/mac_hosts.py" sha)"; then
  exit 2
fi
# #4507: backup Macs this run may use. Only a local Debug lane with no output
# path of its own routes (CI, Release, DERIVED_DATA_PATH, --log-dir and
# --result-bundle-path stay here), never from a remote runner, and never with a
# setting that only means something on this Mac (remote-lane.py env-check).
REMOTE_CANDIDATES=()
if [ "$HOST_SELECTION" != "local" ] && [ -z "${EW_REMOTE_CHILD:-}" ] && [ -z "${CI:-}" ] &&
   [ -z "${DERIVED_DATA_PATH:-}" ] && [ "$CONFIGURATION" = "Debug" ] && [ -z "$LOG_DIR" ] &&
   [ -z "$RESULT_BUNDLE_PATH" ] && python3 "$PROJECT_ROOT/scripts/lib/remote-lane.py" env-check; then
  ELIGIBLE_ARGS=()
  # A real-boundary run needs a host with real audio unless every filter names a suite
  # that needs no live audio device (scripts/real-boundary-audio-free.json, checked
  # against the suites' `.audioDeviceFree` tags by TestInventoryFreezeTests).
  [ "$REAL_BOUNDARY" = 1 ] && ELIGIBLE_ARGS+=(--real ${TEST_ARGS[@]+"${TEST_ARGS[@]}"})
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$HOST_SELECTION" = "auto" ] || [ "$HOST_SELECTION" = "$name" ]; then
      REMOTE_CANDIDATES+=("$name")
    fi
  done < <(python3 "$PROJECT_ROOT/scripts/lib/mac_hosts.py" eligible-ci ${ELIGIBLE_ARGS[@]+"${ELIGIBLE_ARGS[@]}"} || true)
fi
# A --host auto run that stays here only because of an option that keeps it local says so
# once, so a long queue wait is not mistaken for no backup Mac being free.
if [ "$HOST_SELECTION" = "auto" ] && [ -z "${EW_REMOTE_CHILD:-}" ] && [ -z "${CI:-}" ]; then
  LOCAL_ONLY=()
  [ -n "${DERIVED_DATA_PATH:-}" ] && LOCAL_ONLY+=("DERIVED_DATA_PATH")
  [ "$CONFIGURATION" = "Debug" ] || LOCAL_ONLY+=("--configuration $CONFIGURATION")
  [ -n "$LOG_DIR" ] && LOCAL_ONLY+=("--log-dir")
  [ -n "$RESULT_BUNDLE_PATH" ] && LOCAL_ONLY+=("--result-bundle-path")
  if [ "${#LOCAL_ONLY[@]}" -gt 0 ]; then
    echo "==> remote routing off for this run: $(IFS=,; echo "${LOCAL_ONLY[*]}" | sed 's/,/, /g') only apply on this Mac"
  fi
fi
if [ "$HOST_SELECTION" != "auto" ] && [ "$HOST_SELECTION" != "local" ] && [ "${#REMOTE_CANDIDATES[@]}" -eq 0 ]; then
  echo "==> remote run SETUP FAILED: host '$HOST_SELECTION' cannot take this run (see the lines above)" >&2
  exit 4
fi
SLOT_HOST=local
# The queue helper writes its monotonic slot wait here, for the test-run log's queue_wait_seconds.
# The EXIT trap removes this file when the run is cancelled while queued.
EW_QUEUE_WAIT_TMP="$(mktemp "${TMPDIR:-/tmp}/ew-queue-wait.XXXXXX" 2>/dev/null || true)"
EW_QUEUE_WAIT_FILE="$EW_QUEUE_WAIT_TMP"
export EW_QUEUE_WAIT_FILE
if [ "${#REMOTE_CANDIDATES[@]}" -eq 0 ]; then
  python3 "$PROJECT_ROOT/scripts/local-ci-queue.py" acquire 9 --kind "$CI_QUEUE_KIND" \
    --label "$(basename "$PROJECT_ROOT")" --worktree "$PROJECT_ROOT" --config-sha256 "$MAC_HOSTS_SHA" &
  CI_QUEUE_PID=$!
  if wait "$CI_QUEUE_PID"; then :; else exit "$?"; fi
else
  # The parent opens one descriptor per candidate slot (9 = this Mac, 10+ the
  # backups, in host order); the helper locks the inherited ones and writes which
  # won. Only the winner stays open, for the whole run.
  SLOTS=""
  [ "$HOST_SELECTION" = "auto" ] && SLOTS="local=9"
  [ "$HOST_SELECTION" = "auto" ] || exec 9>&-
  slot_fd=10
  for name in "${REMOTE_CANDIDATES[@]}"; do
    [ "$slot_fd" -le 17 ] || break
    # shellcheck disable=SC2034  # read by the eval below (bash 3.2 has no {fd} syntax)
    slot_path="$(python3 "$PROJECT_ROOT/scripts/local-ci-queue.py" prepare-host "$name")"
    eval "exec $slot_fd<>\"\$slot_path\""
    SLOTS="${SLOTS:+$SLOTS,}$name=$slot_fd"
    slot_fd=$((slot_fd + 1))
  done
  SLOT_WON_FILE="$(mktemp "${TMPDIR:-/tmp}/ew-slot.XXXXXX")"
  python3 "$PROJECT_ROOT/scripts/local-ci-queue.py" acquire-any --kind "$CI_QUEUE_KIND" --slots "$SLOTS" \
    --label "$(basename "$PROJECT_ROOT")" --worktree "$PROJECT_ROOT" --config-sha256 "$MAC_HOSTS_SHA" \
    --won-file "$SLOT_WON_FILE" &
  CI_QUEUE_PID=$!
  # Keep the helper's status: cleanup must never turn a failed claim into exit 0.
  if wait "$CI_QUEUE_PID"; then queue_rc=0; else queue_rc=$?; fi
  SLOT_HOST="$(cat "$SLOT_WON_FILE" 2>/dev/null || true)"
  rm -f "$SLOT_WON_FILE"
  [ "$queue_rc" -eq 0 ] || exit "$queue_rc"
  if [ -z "$SLOT_HOST" ]; then
    echo "==> Local CI queue: the slot helper named no winning slot; refusing to run" >&2
    exit 2
  fi
  # Close every losing descriptor (fd 9 too when a backup won).
  [ "$SLOT_HOST" = "local" ] || exec 9>&-
  slot_fd=10
  for name in "${REMOTE_CANDIDATES[@]}"; do
    [ "$slot_fd" -le 17 ] || break
    [ "$name" = "$SLOT_HOST" ] || eval "exec $slot_fd>&-"
    slot_fd=$((slot_fd + 1))
  done
fi
EW_QUEUE_WAIT_SECONDS=""
if [ -n "$EW_QUEUE_WAIT_FILE" ]; then
  EW_QUEUE_WAIT_SECONDS="$(cat "$EW_QUEUE_WAIT_FILE" 2>/dev/null || true)"
  rm -f "$EW_QUEUE_WAIT_FILE" 2>/dev/null || true
fi
unset EW_QUEUE_WAIT_FILE EW_QUEUE_WAIT_TMP
# #4461/#4507: from here on, every build and test step runs under the no-output
# watchdog. Waiting for a lock above is not a step and is never timed.
WATCHDOG="$PROJECT_ROOT/scripts/lib/output-watchdog.py"
EW_HUNG_MARKER="$(mktemp "${TMPDIR:-/tmp}/ew-hung.XXXXXX")"
# #4507: a run that stays here uses this Mac's own worker budget from the host
# list unless EW_LOCAL_TEST_WORKERS is set (a backup Mac gets its own from the
# dispatcher).
if [ "$SLOT_HOST" = "local" ] && [ -z "${EW_LOCAL_TEST_WORKERS:-}" ]; then
  if EW_LOCAL_TEST_WORKERS="$(python3 "$PROJECT_ROOT/scripts/lib/mac_hosts.py" local-workers)"; then
    export EW_LOCAL_TEST_WORKERS
  else
    exit 2
  fi
fi
EW_RUNNER_PID=$$
EW_CARD_HOST="$SLOT_HOST"
export EW_HUNG_MARKER EW_RUNNER_PID EW_CARD_HOST
ew_watch() { local phase="$1"; shift; python3 "$WATCHDOG" run --phase "$phase" -- "$@"; }
# #4507: a backup Mac won the slot. This shell stays alive (its EXIT trap still
# releases the checkout lock and reports a hang) and holds that Mac's slot
# descriptor until remote-lane.py has stopped the remote job and fetched results.
# A full eligible run ships the captured index tree; anything else ships a
# development snapshot, which is never push proof. A passing full run's receipt is
# adopted by remote-lane.py through validation-receipt.py adopt.
if [ "$SLOT_HOST" != "local" ]; then
  REMOTE_START=""
  [ -n "$START_IDENTITY" ] && [ -z "$NO_RECEIPT_REASON" ] && REMOTE_START="$START_IDENTITY"
  # #5106: remote-lane.py names the fetched results folder here, for the test-run log.
  # Best effort: no file means no remote details in the log, never a failed dispatch.
  EW_REMOTE_RESULTS_FILE="$(mktemp "${TMPDIR:-/tmp}/ew-remote-results.XXXXXX" 2>/dev/null || true)"
  if [ -n "$EW_REMOTE_RESULTS_FILE" ]; then export EW_REMOTE_RESULTS_FILE; else unset EW_REMOTE_RESULTS_FILE; fi
  python3 "$PROJECT_ROOT/scripts/lib/remote-lane.py" run --host "$SLOT_HOST" --start "$REMOTE_START" \
    -- ${FORWARD_ARGS[@]+"${FORWARD_ARGS[@]}"} &
  REMOTE_PID=$!
  if wait "$REMOTE_PID"; then exit 0; else exit "$?"; fi
fi
# #4293: this checkout's build lock (scripts/lib/build-folder-lock.py), held on
# descriptor 8 until exit, so scripts/build-dev-app.sh and scripts/build-dev-only.sh
# wait for this run instead of building in the shared .derivedData/Dev beside it.
# Taken after the account queue and before toolchain preparation, generation and
# seeding; the same owned-async-job pattern as the queue above.
BUILD_LOCK_PATH="$(python3 "$PROJECT_ROOT/scripts/lib/build-folder-lock.py" prepare "$PROJECT_ROOT")"
exec 8<>"$BUILD_LOCK_PATH"
python3 "$PROJECT_ROOT/scripts/lib/build-folder-lock.py" acquire 8 "$PROJECT_ROOT" &
BUILD_LOCK_PID=$!
if wait "$BUILD_LOCK_PID"; then :; else exit "$?"; fi
PHASE_START=$SECONDS
# Owner: scripts/lib/log-dir.sh, which has its own two-way suite. Creating the
# directory is deliberately the caller's job — a resolver with a side effect
# cannot be tested without one.
USING_DEFAULT_LOG_DIR=0
[ -z "$LOG_DIR" ] && USING_DEFAULT_LOG_DIR=1
LOG_DIR="$(ew_resolve_log_dir "$PROJECT_ROOT" "$LOG_DIR")"
# Owner: scripts/lib/log-dir.sh ew_take_default_lane, which has its own rows. A
# default lane is TAKEN atomically rather than assumed unique — the reasoning,
# and the review finding that produced it, live at the function.
if [ "$USING_DEFAULT_LOG_DIR" = "1" ]; then
  ew_take_default_lane "$LOG_DIR" || exit 2
else
  # `-p` stays right for an explicit `--log-dir`: that directory belongs to the
  # caller, who may be deliberately filling it across several runs.
  mkdir -p "$LOG_DIR"
fi
APP_LOG_DIR="$LOG_DIR/app-logger"
mkdir -p "$APP_LOG_DIR"
# #5106: where this run's tests execute and how busy that Mac is now. Kept in the lane
# folder, so a backup Mac's line comes home with its fetched results.
RUN_KIND=filtered
[ "$FULL_VALIDATION" = 1 ] && RUN_KIND=full
python3 "$PROJECT_ROOT/scripts/lib/test-run-log.py" host-line --kind "$RUN_KIND" | tee "$LOG_DIR/run-host.txt" || true
if [ "$REAL_BOUNDARY" != 1 ]; then  # #4926: an ordinary run never reaches the real History
  TEST_HOME_DIR="$(mktemp -d "$LOG_DIR/test-home.XXXXXX")"  # new even when --log-dir is reused
  export TEST_RUNNER_CFFIXED_USER_HOME="$TEST_HOME_DIR" TEST_RUNNER_HOME="$TEST_HOME_DIR"
fi

# Both owned by scripts/lib/log-dir.sh, which has its own two-way suite. Neither
# runs for an explicit `--log-dir`: that caller asked for a durable receipt at an
# address it already knows, and moving a shared pointer or pruning on its behalf
# would make a battery's rows fight over it.
if [ "$USING_DEFAULT_LOG_DIR" = "1" ]; then
  # Both are conveniences and neither may abort the lane under `set -e`: a link
  # that cannot be repointed and a sweep that will not run through a symlink are
  # both worth saying out loud and neither is worth refusing to test over.
  if ! ew_publish_latest_lane "$PROJECT_ROOT" "$LOG_DIR"; then
    echo "==> could not publish build/latest-lane; the lane itself is unaffected" >&2
  fi
  if ! ew_prune_stale_lanes "$PROJECT_ROOT" "$LOG_DIR"; then
    echo "==> not pruning old lanes; build/lanes will grow until this is resolved" >&2
  fi
fi

# Generate the Xcode project (gitignored, never committed) — only when a
# generation input actually changed (#2157 chunk C).
# #4089: source-built package interfaces otherwise shadow the optimized compiler libraries.
# The folders this run's lanes build in (#4293: Debug may use .derivedData/Dev).
LANE_DERIVED_DATA=()
[ "$CONFIGURATION" != "Release" ] && LANE_DERIVED_DATA+=("$DEBUG_DERIVED_DATA")
if [ "$CONFIGURATION" != "Debug" ] && [ "${LANE_DERIVED_DATA[*]:-}" != "$DERIVED_DATA" ]; then
  LANE_DERIVED_DATA+=("$DERIVED_DATA")
fi
for lane_dd in "${LANE_DERIVED_DATA[@]}"; do
  python3 "$PROJECT_ROOT/scripts/lib/prepare-toolchain-syntax.py" "$lane_dd"
done
# #4485: before generation, which is the first package resolve. The lane folders
# are named because DERIVED_DATA_PATH can put one outside this checkout.
ew_drop_stale_package_checkouts "$PROJECT_ROOT" "${LANE_DERIVED_DATA[@]}"
# shellcheck disable=SC2016  # the inner shell expands $1/$2, by design
ew_watch generate bash -c '. "$1"; ew_ensure_generated "$2"' ew-generate \
  "$PROJECT_ROOT/scripts/lib/ensure-generated.sh" "$PROJECT_ROOT"
echo "==> phase generate: $((SECONDS - PHASE_START))s"

printf "==> Test plan: %s; %s filter(s); incremental build data: %s\n" "$CONFIGURATION" "${#TEST_ARGS[@]}" "${LANE_DERIVED_DATA[*]}"
[ "$CONFIGURATION" != "Release" ] && printf "==> Debug lane: Xcode configuration %s in %s\n" "$DEBUG_XCODE_CONFIG" "$DEBUG_DERIVED_DATA"
# EVERY lane now names its result bundle, because the verdict is read from it
# (#2401). `-resultBundlePath` does not CREATE the artifact — `xcodebuild test`
# writes one into `<derivedData>/Logs/Test/` on every run regardless, measured at
# 4.5s against 4.6s without the flag — it only puts it somewhere addressable.
# Naming it also avoids that directory's "newest wins" hazard, which is the same
# shared-path problem `--log-dir` exists for one artifact over.
DEBUG_RESULT_BUNDLE="${RESULT_BUNDLE_PATH:-$LOG_DIR/xcode-test-debug.xcresult}"
RELEASE_RESULT_BUNDLE="${RESULT_BUNDLE_PATH:-$LOG_DIR/xcode-test-release.xcresult}"

# Run one test lane and hand its verdict to the shared owner.
#
# The zero-test guard this used to inline is PRESERVED inside
# `ew_lane_verdict` and its reasoning is unchanged: xcodebuild prints
# suite-level "passed" even for an empty bundle, so a presence-grep would green
# a run where nothing executed and a positive executed count is required.
#
# What is ADDED beside it is the truncated-run refusal, because a positive count
# cannot prove the lane finished — a crashed bundle was measured reporting
# `** TEST SUCCEEDED **` at 2,557 of 6,664 tests with exit 0. That owner is
# shared with the PR gate's test step (pr-check.yml, through
# scripts/lib/xcode-test-run.sh) so the rule cannot hold in one place and lapse
# in another.
# A batch sums every selected suite into one positive count, so a mistyped
# filter beside a real one would still pass. Require every selection to appear
# in the result bundle's node identifiers (`test://.../<Target>/<Suite>[/<test>]`).
require_selected_ran() {  # $1=bundle $2=label
  local bundle="$1" label="$2" payload missing
  payload="$(mktemp "${TMPDIR:-/tmp}/ew-selected.XXXXXX")"
  if ! xcrun xcresulttool get test-results tests --path "$bundle" >"$payload" 2>/dev/null; then
    rm -f "$payload"
    echo "ERROR: $label could not read $bundle to confirm the selected tests ran" >&2
    echo "==> $label verdict: FAIL"
    exit 1
  fi
  if ! missing="$(python3 - "$payload" "${TEST_ARGS[@]}" <<'PY'
import json, re, sys
from urllib.parse import unquote

urls = []
def walk(node):
    if node.get("nodeIdentifierURL"):
        url = unquote(node["nodeIdentifierURL"])
        urls.append(url)
        # A test filter may omit the signature: `Suite/test` for `Suite/test()`.
        urls.append(re.sub(r"\([^/]*\)$", "", url))
    for child in node.get("children") or []:
        walk(child)
for plan in json.load(open(sys.argv[1])).get("testNodes", []):
    walk(plan)
for arg in sys.argv[2:]:
    selected = "/" + arg[len("-only-testing:"):]
    if not any(u.endswith(selected) or selected + "/" in u for u in urls):
        print(selected[1:])
PY
)"; then
    rm -f "$payload"
    echo "ERROR: $label could not parse $bundle to confirm the selected tests ran" >&2
    echo "==> $label verdict: FAIL"
    exit 1
  fi
  rm -f "$payload"
  if [ -n "$missing" ]; then
    echo "ERROR: $label never ran these selections (check TARGET/SUITE spelling; a Swift Testing test needs its ()):" >&2
    printf '%s\n' "$missing" | sed 's/^/  /' >&2
    echo "==> $label verdict: FAIL"
    exit 1
  fi
  echo "==> $label ran all ${#TEST_ARGS[@]} selection(s)"
}

# #4618: the pre-push hook's String Catalog check (check_catalog), against this run's
# own Dev build, between the build and the first test. Drift stops the run with the fix
# command; anything the check cannot prove leaves it to the hook and CI, as the hook does.
ew_catalog_preflight() {  # $1 = the Dev derived-data folder this run just built
  local derived="$1" digest rc
  digest="$(python3 "$PROJECT_ROOT/scripts/lib/l10n-build-receipt.py" input-digest --repo "$PROJECT_ROOT" \
    --configuration Dev | python3 -c 'import json, sys; print(json.load(sys.stdin)["input_digest"])')" || digest=""
  case "$digest" in
    *[!0-9a-f]* | "")
      echo "==> push preflight: String Catalog check COULD NOT RUN (no input digest); the pre-push hook and CI still check"
      return 0
      ;;
  esac
  echo "==> push preflight: String Catalog check against this run's Dev build"
  if bash "$PROJECT_ROOT/scripts/lib/l10n-catalog-sync.sh" --check --configuration Dev \
      --derived-data "$derived" --expect-inputs "$digest"; then rc=0; else rc=$?; fi
  case "$rc" in
    0) ;;
    1)
      echo "       Fix: bash scripts/lib/l10n-catalog-sync.sh --update --configuration Dev --derived-data \"$derived\" --expect-inputs $digest" >&2
      echo "       After translations are final, run: python3 scripts/lib/settings-map-fingerprint.py check" >&2
      echo "       If exported text or the Settings Map changed, run and commit: scripts/settings-map/export.sh" >&2
      echo "       If the check is inconclusive, verify with: scripts/settings-map/export.sh --check" >&2
      echo "       What the check covers: \"Export and reference\" in scripts/settings-map/README.md" >&2
      ew_push_preflight_fail "the String Catalog check"
      ;;
    *) echo "==> push preflight: String Catalog check COULD NOT RUN (exit $rc, reason above); the pre-push hook and CI still check" ;;
  esac
}

# The finished lane in one file (run-result.json: counts, seconds, failures), which also comes
# home from a backup Mac. For a failure it first prints every failing test, or the compile
# errors, and the log. It never changes the lane's exit status.
ew_lane_result() {  # $1=label $2=log $3=bundle $4=start (epoch seconds) $5=exit status
  python3 "$RUN_MEMORY" summarize --root "$PROJECT_ROOT" --label "$1" --log "$2" --bundle "$3" \
    --started "$4" --run-exit "$5" --out "$LOG_DIR/run-result.json" || true
  [ "$5" = 0 ] || echo "==> log: $2"
}

run_lane() {  # $1=scheme $2=lane label (Debug|Release) $3=Xcode configuration $4=derived data $5=logfile $6=bundle $7...=extra build settings
  local scheme="$1" config="$2" xcode_config="$3" derived="$4" log="$5" bundle="$6"; shift 6
  # xcodebuild refuses to overwrite an existing bundle. Scoped to a path that
  # actually names one: `--result-bundle-path` is caller-supplied, and an
  # unscoped `rm -rf` on a caller-supplied path is a sharp edge nobody needs.
  case "$bundle" in
    *.xcresult) rm -rf "$bundle" ;;
    *) echo "ERROR: result bundle path must end in .xcresult: $bundle" >&2; exit 2 ;;
  esac
  set -o pipefail
  local lane_started test_rc=0
  lane_started="$(date +%s)"
  rm -f "$LOG_DIR/run-result.json"
  # #4243: compile the cloud critical bundle (scheme EnviousWispr-Critical) first, so a
  # listed test file that starts using a helper outside Project.swift criticalTestSources
  # fails here, not first in the cloud PR check (PR #4253's first run, ReadyEGOneRuntime).
  # It is only built, never run: the executed bundles and the receipt stay unchanged, and
  # the production scheme's archive graph never contains test code.
  # Full unfiltered runs only: a --filter run is a development loop, and the full
  # run before merge still compiles this bundle (it cost 6-39 s on every filtered run; 2026-10-31).
  if [ "$config" = Debug ] && [ "$FULL_VALIDATION" = 1 ]; then
    ew_watch "critical build" xcodebuild build-for-testing \
      -project "$PROJECT" -scheme EnviousWispr-Critical \
      -configuration "$xcode_config" \
      -derivedDataPath "$derived" -destination "$DEST" \
      -onlyUsePackageVersionsFromResolvedFile \
      ARCHS=arm64 VALID_ARCHS=arm64 ONLY_ACTIVE_ARCH=YES "$@" \
      2>&1 | tee "$LOG_DIR/xcode-build-critical-debug.log" || return "$?"
  fi
  if [ "$TEST_EXECUTION" = "grouped" ]; then
    local build_start=$SECONDS supervisor rc
    # The grouped runner needs exactly one `<scheme>_*.xctestrun` (xcode-test-run.sh
    # fails closed on two). Xcode names the file after the SDK, so after an Xcode
    # update the old file stays beside the new one (macosx27.0 next to macosx27.2,
    # 2026-11-13) and every later run refused. The file is a build output that
    # build-for-testing rewrites, so drop this scheme's copies first: the build
    # leaves only the current one, and a failed build leaves none to run stale.
    rm -f -- "$derived/Build/Products/${scheme}"_*.xctestrun
    # #4618: a run that would issue push proof, building in this checkout's own
    # .derivedData/Dev, builds inside the catalog-receipt wrapper and then checks the
    # String Catalog against that build before any test runs.
    local build_wrapper=() catalog_preflight=0
    if [ "$config" = Debug ] && [ "$FULL_VALIDATION" = 1 ] && [ -z "$NO_RECEIPT_REASON" ] &&
       [ "$derived" = "$PROJECT_ROOT/.derivedData/Dev" ]; then
      build_wrapper=(ew_l10n_build_with_receipt "$PROJECT_ROOT" "$derived")
      catalog_preflight=1
    fi
    ${build_wrapper[@]+"${build_wrapper[@]}"} ew_watch "$config build" xcodebuild build-for-testing \
      -project "$PROJECT" -scheme "$scheme" -configuration "$xcode_config" \
      -derivedDataPath "$derived" -destination "$DEST" \
      -onlyUsePackageVersionsFromResolvedFile \
      ARCHS=arm64 VALID_ARCHS=arm64 ONLY_ACTIVE_ARCH=YES "$@" \
      2>&1 | tee "$LOG_DIR/xcode-build-debug.log"
    echo "==> phase debug build: $((SECONDS - build_start))s"
    [ "$catalog_preflight" = 0 ] || ew_catalog_preflight "$derived"
    # Background only inside this supervised runner so the shell can handle a
    # signal to its OWN PID while waiting, forward it, and wait for cleanup.
    python3 "$PROJECT_ROOT/scripts/local-test-groups.py" \
      --products "$derived/Build/Products" --scheme "$scheme" \
      --log "$log" --result-bundle "$bundle" &
    supervisor=$!
    if wait "$supervisor"; then rc=0; else rc=$?; fi
    [ "$rc" -eq 0 ] || return "$rc"
    # #5106: the supervisor passed only because a retry was accepted; the lane judge
    # checks that record again before it accepts the original failures.
    if [ -f "$(dirname "$log")/retry.json" ]; then
      EW_LANE_RETRY_EVIDENCE="$(dirname "$log")/retry.json"
      export EW_LANE_RETRY_EVIDENCE
    fi
  else
  # Xcode forwards TEST_RUNNER_* variables to the test process after removing
  # the prefix. This keeps AppLogger tests away from the running dev app's
  # ~/Library/Logs/EnviousWispr/app.log (#2279).
  #
  # `CI` is forwarded the same way and for the same reason: an INHERITED variable
  # does not reach the test process at all. Measured 2026-08-25 two ways on one
  # suite — with `CI=true` exported into this script a gate reading it still ran,
  # and with `TEST_RUNNER_CI=true` the same gate skipped. So a suite asking "am I
  # on a hosted runner" cannot read the runner's own variable, and a gate written
  # against it fails OPEN, which is how a machine-dependent assertion reaches CI
  # while its author believes it is gated (#2376 Phase 4).
  TEST_RUNNER_EW_APP_LOG_DIRECTORY="$APP_LOG_DIR" \
  TEST_RUNNER_CI="${CI:-}" ew_watch "$config tests" xcodebuild test \
    -project "$PROJECT" \
    -scheme "$scheme" \
    -configuration "$xcode_config" \
    -derivedDataPath "$derived" \
    -destination "$DEST" \
    -onlyUsePackageVersionsFromResolvedFile \
    ARCHS=arm64 \
    VALID_ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=YES \
    "$@" \
    -resultBundlePath "$bundle" \
    "${TEST_ARGS[@]}" | tee "$log" || test_rc=$?
  # Without this branch errexit ended a failed run here, before anything said why. A hung step
  # is reported by the EXIT trap instead.
  if [ "$test_rc" -ne 0 ]; then
    [ -s "$EW_HUNG_MARKER" ] || ew_lane_result "$config lane" "$log" "$bundle" "$lane_started" "$test_rc"
    return "$test_rc"
  fi
  fi

  # The expected count is a FLAG, never a gate: it warns on a mismatch and
  # cannot decide the lane either way. Unset by default, because a count is a
  # parameter and a borrowed parameter builds a check that cannot fire.
  local expected=""
  [ "$config" = "Debug" ] && expected="${EW_EXPECTED_DEBUG_TESTS:-}"
  [ "$config" = "Release" ] && expected="${EW_EXPECTED_RELEASE_TESTS:-}"

  # #2455 C5: a --filter run executes selected suites on purpose, so the
  # required-bundle check must not fire. An empty list disables it; a full run
  # leaves it at the default.
  if [ "${#TEST_ARGS[@]}" -gt 0 ]; then
    EW_LANE_REQUIRED_BUNDLES="" ew_lane_verdict "$log" "$bundle" "$config lane" "$expected" || {
      ew_lane_result "$config lane" "$log" "$bundle" "$lane_started" 1
      exit 1
    }
    require_selected_ran "$bundle" "$config lane"
  else
    ew_lane_verdict "$log" "$bundle" "$config lane" "$expected" || exit 1
  fi
  # #5106: the evidence answers for this lane only.
  if [ -n "${EW_LANE_RETRY_EVIDENCE:-}" ]; then
    DEBUG_RETRY_EVIDENCE="$EW_LANE_RETRY_EVIDENCE"
    unset EW_LANE_RETRY_EVIDENCE
  fi
  ew_lane_result "$config lane" "$log" "$bundle" "$lane_started" 0
}

# #2157 chunk A: seed before the first lane resolves anything, in every folder a
# lane builds in (#4293: the Debug lane may use .derivedData/Dev).
# Same fallback as the dev-app script: a seeded tree proves it resolves before
# either lane depends on it, so a damaged clone degrades to a slow run instead of
# a wedged DerivedData nobody can clear without deleting it by hand.
for lane_dd in "${LANE_DERIVED_DATA[@]}"; do
  ew_seed_consume "$PROJECT_ROOT" "$lane_dd"
  if [ "$CONFIGURATION" != "Release" ] && [ "$lane_dd" = "$DEBUG_DERIVED_DATA" ]; then
    RESOLVE_SCHEME="$DEBUG_SCHEME"
  else
    RESOLVE_SCHEME="$RELEASE_SCHEME"
  fi
  ew_seed_resolve_or_unseed "$lane_dd" \
    ew_watch "package resolution" xcodebuild -resolvePackageDependencies \
      -project "$PROJECT" \
      -scheme "$RESOLVE_SCHEME" \
      -derivedDataPath "$lane_dd"
done

DEBUG_EXECUTED=0
DEBUG_BUNDLES=""
DEBUG_RETRY_EVIDENCE=""
if [ "$CONFIGURATION" != "Release" ]; then
  PHASE_START=$SECONDS
  run_lane "$DEBUG_SCHEME" Debug "$DEBUG_XCODE_CONFIG" "$DEBUG_DERIVED_DATA" \
    "$LOG_DIR/xcode-test-debug.log" "$DEBUG_RESULT_BUNDLE"
  echo "==> phase debug build+test: $((SECONDS - PHASE_START))s"
  DEBUG_EXECUTED="${EW_LANE_EXECUTED_COUNT:-0}"
  DEBUG_BUNDLES="${EW_LANE_JUDGED_BUNDLES:-}"
fi
FLAKY_FIELDS=()
if [ -n "$DEBUG_RETRY_EVIDENCE" ]; then
  # #5106: a pass that needed a retry says so loudly, and its receipt names the cases.
  FLAKY_CASES="$(python3 -c 'import json, sys; print(" ".join(c["bundle"] + "/" + c["node_identifier"] for c in json.load(open(sys.argv[1]))["cases"]))' "$DEBUG_RETRY_EVIDENCE")" || {
    echo "ERROR: the accepted retry record cannot be read: $DEBUG_RETRY_EVIDENCE" >&2
    exit 1
  }
  echo "==> WARNING: FLAKY: passed only after one isolated retry: $FLAKY_CASES"
  echo "    File or update a flaky-test issue for each (testing-philosophy.md); the retry never fixes them."
  FLAKY_FIELDS=(--field "flaky_cases=$FLAKY_CASES" --field "flaky_run_id=$EW_TEST_RUN_ID")
fi
if [ "$CONFIGURATION" != "Debug" ]; then
  release_settings=(ENABLE_TESTABILITY=YES)
  if [ "$RELEASE_GUT_CHECK" = 1 ]; then
    profile_settings="$("$PROJECT_ROOT/scripts/ci/build-for-testing-release.sh" --print-profile-settings gut-check)"
    release_settings=()
    while IFS= read -r setting; do
      release_settings+=("$setting")
    done <<< "$profile_settings"
  fi
  run_lane "$RELEASE_SCHEME" Release Release "$DERIVED_DATA" \
    "$LOG_DIR/xcode-test-release.log" "$RELEASE_RESULT_BUNDLE" "${release_settings[@]}"
fi
# A retained package tree may predate the current lockfile; the seed resolver
# only runs for a freshly consumed snapshot. Publish after the selected test
# build refreshed packages and passed, never before a Release-only run (#3044).
for lane_dd in "${LANE_DERIVED_DATA[@]}"; do
  ew_seed_publish "$PROJECT_ROOT" "$lane_dd"
done

[ "$FULL_VALIDATION" = 1 ] || exit 0
# The standalone eval packages compile only here (the PR check stopped in #3729 PR-B):
# serially, Release, each in its own persistent .build directory, held to tracked pins.
PHASE_START=$SECONDS
# A compile is a pure function of its inputs: when every input is committed and the same
# inputs already compiled and passed on this Mac, that PASS is reused and named in the
# receipt (scripts/lib/eval-compile-cache.py owns the key; no key means compile).
EVAL_CACHE="$PROJECT_ROOT/scripts/lib/eval-compile-cache.py"
EVAL_KEY="$(python3 "$EVAL_CACHE" key --root "$PROJECT_ROOT" 2>/dev/null || true)"
EVAL_REUSED_FIELDS=()
if [ -n "$EVAL_KEY" ] && EVAL_PASSED_AT="$(python3 "$EVAL_CACHE" check "$EVAL_KEY" 2>/dev/null)"; then
  echo "==> eval packages: inputs identical to a compile that passed on this Mac at $EVAL_PASSED_AT (key ${EVAL_KEY:0:12}); not compiled again"
  echo "==> phase eval compile: $((SECONDS - PHASE_START))s"
  echo "==> eval packages verdict: PASS (reused from $EVAL_PASSED_AT)"
  EVAL_REUSED_FIELDS=(--field "eval_reused_from=$EVAL_PASSED_AT")
elif echo "==> eval packages: compiling the eval runner package scripts/eval (Release)" &&
  ew_watch "eval compile" bash "$PROJECT_ROOT/scripts/ci/compile-eval-packages.sh" 2>&1 | tee "$LOG_DIR/eval-packages.log"; then
  echo "==> phase eval compile: $((SECONDS - PHASE_START))s"
  echo "==> eval packages verdict: PASS"
  # Record only when the inputs still match the key taken before the compile: an input
  # edited mid-compile must not leave a PASS recorded for the version that was not built.
  EVAL_KEY_AFTER="$(python3 "$EVAL_CACHE" key --root "$PROJECT_ROOT" 2>/dev/null || true)"
  if [ -n "$EVAL_KEY" ] && [ "$EVAL_KEY_AFTER" = "$EVAL_KEY" ]; then
    python3 "$EVAL_CACHE" record "$EVAL_KEY" ||
      echo "==> could not record the eval compile pass; the next run compiles again" >&2
  elif [ -n "$EVAL_KEY" ]; then
    echo "==> eval inputs changed during the compile; the pass is not recorded"
  fi
else
  echo "==> eval packages verdict: FAIL (log: $LOG_DIR/eval-packages.log)"
  exit 1
fi

if [ -n "$NO_RECEIPT_REASON" ]; then
  echo "==> validation receipt: NOT issued ($NO_RECEIPT_REASON); a push of build inputs will be refused"
  exit 0
fi
if python3 "$RECEIPT_HELPER" publish --root "$PROJECT_ROOT" --start "$START_IDENTITY" \
    --field configuration=Debug --field "xcode_configuration=$DEBUG_XCODE_CONFIG" \
    --field "scheme=$DEBUG_SCHEME" \
    --field "bundles=$DEBUG_BUNDLES" --field "executed_tests=$DEBUG_EXECUTED" \
    --field debug_verdict=PASS --field eval_verdict=PASS \
    --field "result_bundle=$DEBUG_RESULT_BUNDLE" ${FLAKY_FIELDS[@]+"${FLAKY_FIELDS[@]}"} \
    ${EVAL_REUSED_FIELDS[@]+"${EVAL_REUSED_FIELDS[@]}"} >/dev/null; then
  echo "==> validation receipt: issued ($(python3 "$RECEIPT_HELPER" path --root "$PROJECT_ROOT"))"
else
  rc=$?
  if [ "$rc" = 3 ]; then
    echo "==> validation receipt: NOT issued (an input changed during the run); a push of build inputs will be refused"
    exit 0
  fi
  echo "ERROR: the validation receipt could not be published (exit $rc)" >&2
  exit 1
fi
