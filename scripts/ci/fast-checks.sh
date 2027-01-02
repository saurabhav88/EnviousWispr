#!/usr/bin/env bash
# scripts/ci/fast-checks.sh: the ONE list of quick, deterministic checks (#3524).
#
# Cloud CI and the local git `pre-push` hook run this same file, so the list of
# checks cannot drift between them. Before #3524 these commands lived inline in
# pr-check.yml's `build-check` job and nothing ran them before a push: 32 of the
# 60 failed cloud attempts audited for 2026-09-23..10-07 were checks that already
# existed in CI and never ran on the Mac first
# (docs/audits/2026-10-07-ci-failure-audit/README.md, gitignored).
#
# Usage:
#   fast-checks.sh [--ci] [--tree <dir>]   run every member; exit 1 if any FAILS
#   fast-checks.sh --changed-since <commit> [--tree <dir>]
#                                          run what the change since <commit> needs
#   fast-checks.sh --list [--ci]           print member names, one per line
#   fast-checks.sh --self-test             prove the runner's outcome contract
#
#   --tree <dir>  run every member with <dir> as its working directory (default:
#                 the checkout this script lives in). The pre-push hook passes a
#                 detached worktree of the pushed commit, so uncommitted and
#                 untracked files cannot change the verdict.
#   --ci          skip members whose CI home is another job (marked `other-job`
#                 below); pr-check.yml's quick-checks job passes it.
#   --changed-since <commit>  read every change since the checkout left <commit>
#                 (committed, staged, unstaged, untracked). When all of them are app
#                 content (APP_CONTENT), the members that only test our own scripts
#                 (marked `tool` below) do not run, and one line names them. Any other
#                 path, no change at all, or a question git cannot answer runs this
#                 script's --self-test and then every member. The pre-push hook and
#                 the full local run pass it; cloud CI never does, so every member
#                 still runs on every PR (founder 2026-12-21, #3729).
#
# Outcome contract, one line per member:
#   ==> <name>: PASS
#   ==> <name>: FAIL (exit <n>)          any nonzero exit, whatever the member's
#                                        own exit code means; the member's output
#                                        above the line says why
#   ==> <name>: SKIP (missing tool: <t>) a declared tool is not installed; the
#                                        member is not run. Cloud CI has every
#                                        tool, so a SKIP here is a local gap only.
# A member function that does not exist is a FAIL (runner fault), never a pass.
# There is no "could not run" outcome: every current member is local-only and
# key-free, so a nonzero exit is a defect in the tree.
#
# Portability: runs under macOS /bin/bash 3.2 and Ubuntu bash 5. No associative
# arrays, no EPOCHREALTIME, no mapfile.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_TREE="$(cd "$SCRIPT_DIR/../.." && pwd)"

# name | required tools (space-separated) | CI home (build-check or other-job) | reads
# reads: `app` when the member's verdict can depend on a file in APP_CONTENT, `tool`
# when it only tests our own scripts. Measured 2026-12-21 (#3729): with every
# APP_CONTENT file deleted, each `tool` member still passes with the same result
# count (language-data-generator-self-test excepted: its suite also runs the
# generator's --check, which the `app` member language-data-generator owns).
# Tools are declared transitively (what the member's scripts call), except the
# POSIX baseline every supported machine has: grep, sed, awk, find, cut, tr.
# Order is CI's step order, then the members whose CI home is another job.
MEMBERS=(
  "ci-self-tests|bash python3 git PyYAML|build-check|tool"
  "release-ci-self-tests|bash python3 git jq curl iconv|build-check|tool"
  "xcode-test-self-tests|bash python3 git ps|build-check|tool"
  "remote-self-tests|bash python3 git ps|build-check|tool"
  "dependency-direction|bash grep|build-check|app"
  "lane-verdict-self-test|bash python3|build-check|tool"
  "dev-app-lock-self-test|python3 ps|build-check|tool"
  "seed-cleanup-contracts|python3|build-check|tool"
  "download-link-lint|bash|build-check|app"
  "runtime-uat-self-tests|python3|build-check|app"
  "cloud-model-self-tests|python3 git PyYAML|build-check|tool"
  "judge-contracts|python3|build-check|tool"
  "eval-harness-self-tests|python3|build-check|app"
  "language-data-generator|python3|build-check|app"
  "language-data-generator-self-test|python3|build-check|tool"
  "l10n-receipt-self-test|bash python3 git|build-check|tool"
  "ci-action-pins|python3 yamllint|build-check|tool"
  "ci-script-refs|python3|build-check|app"
  "ci-yaml|python3 yamllint|build-check|tool"
  "release-notes-self-test|python3|build-check|app"
  "appcast-shellcheck|shellcheck|build-check|tool"
  "appcast-self-test|bash git jq sha256sum|build-check|app"
  "settings-map-catalog|python3|build-check|app"
  "ui-lookup|python3 git|build-check|app"
  "brand-lips|python3|build-check|app"
  "l10n-build-with-receipt-self-test|bash python3 git xcodebuild|other-job|tool"
  "third-party-notices|bash python3 perl|other-job|app"
  "worker-tests|node|other-job|app"
)

# App content, as repository paths: the places no `tool` member reads. That is the test, not
# the file type: a script under website/ or Tests/Fixtures/ belongs here, because an `app`
# member or another CI job checks it and every `tool` member prints the same text without it
# (measured 2026-12-21, #3729). A path that does not match runs everything, so a new place
# and Tests/RuntimeUAT do. A `tool` member that starts to read one of these places becomes
# an `app` member.
APP_CONTENT='^(Sources/|Tests/EnviousWispr[A-Za-z]*Tests/|Tests/Fixtures/|website/|design/|DESIGN\.md$|reference/settings-map\.(json|md)$)'

# ---------------------------------------------------------------------------
# Members. Bodies are the former pr-check.yml `run:` blocks, verbatim with their
# causal comments (minus `set -euo pipefail`, which the runner applies).
# ---------------------------------------------------------------------------

member_cloud_model_self_tests() {
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS
  python3 scripts/cloud-models/propose.py --self-test
  python3 scripts/cloud-models/workflow.py --self-test
}

# CI step: CI self-tests (classify-changes + fetch-depth + compile cache + cache paths + metrics)
member_ci_self_tests() {
  scripts/ci/classify-changes.sh --self-test
  scripts/ci/check-pr-check-fetch-depth.sh
  python3 scripts/ci/sentry-release-binding.py --self-test
  python3 scripts/ci/check-release-handoff.py --self-test
  # #3019: the metrics instrument is advisory in every lane, so a broken
  # parser would be invisible there; here it is red. (The schedule guard's
  # self-test ran here too until #3729 removed the hourly schedule and the
  # guard with it.)
  python3 scripts/ci/ci-metrics.py --self-test
  # The local full run reuses a passed eval compile only for identical inputs; a key that
  # missed an input would reuse a stale PASS with nothing red.
  PYTHONDONTWRITEBYTECODE=1 python3 scripts/lib/eval-compile-cache-test.py
  # #2580. `actions/cache` hashes the PATH LIST into a cache version, and
  # a restore matches on version BEFORE key — so two lists that differ in
  # any way describe caches that can never see each other, with nothing
  # red and every lane simply rebuilding forever. Measured: eight lines of
  # prose written inside a `path: |` block scalar became eight paths,
  # because YAML block scalars have no comments. Verified to fail against
  # that exact commit.
  python3 scripts/ci/check-cache-paths.py --self-test
  python3 scripts/ci/check-cache-paths.py
  # #2580. Runs here because the failure it catches is SILENT: a config
  # missing a setting, or written and never exported, leaves every lane
  # building correctly and slowly with nothing red. Needs no Xcode, so
  # this ubuntu aggregator can hold it.
  scripts/ci/configure-compilation-cache.sh --self-test
}

# CI step: Release helper self-tests (#3729)
member_release_ci_self_tests() {
  # #3729: the release robot's helpers (notes body, probes, tag-on-merge, downloads,
  # summary). Each one decides something release.yml or release-tag.yml acts on.
  bash scripts/ci/compose-release-body.sh --self-test
  bash scripts/ci/check-release-probes.sh --self-test
  bash scripts/ci/release-tag-guard.sh --self-test
  bash scripts/ci/verify-release-downloads.sh --self-test
  bash scripts/ci/release-summary.sh --self-test
  bash scripts/ci/check-source-run.sh --self-test
}

# CI step: Xcode test runner & group/queue self-tests (#4056)
member_xcode_test_self_tests() {
  # #4056: local execution, result aggregation and the cross-worktree queue.
  # All boundaries are private fixtures; this neither builds nor runs the app.
  bash scripts/xcode-test.sh --self-test
}

# CI step: Remote Mac slot & snapshot shipping self-tests (#4507)
member_remote_self_tests() {
  # #4507: the Mac host list and the read-only slot status (private fixtures only).
  python3 scripts/lib/mac_hosts.py --self-test
  python3 scripts/mac-slots.py --self-test
  python3 scripts/remote-dev-app.py --self-test
  # #4507: a development snapshot reaches another checkout exactly; this one is untouched.
  python3 scripts/lib/remote-ship-test.py
}

# CI step: Dependency direction (#3095)
member_dependency_direction() {
  # The module graph does not enforce itself under Xcode (measured
  # 2026-08-26, recorded in the script): this grep IS the wall between
  # modules and between the unit suite and the desktop. PR #508 moved it
  # out of CI into the local push hook so the catch happens before the
  # push, with CI as the backstop; the backstop never landed. Measured
  # cost of that: the script was red on main from #2707 (2026-09-08)
  # until #3095, unnoticed: the hook only sees pushes made from one
  # tool on one machine, and its audit log holds none of the four
  # source PRs that landed last. Runs here, in the required aggregator,
  # because it needs only bash and grep and finishes in under a second.
  bash scripts/check-dependency-direction.sh
}

# CI step: Lane verdict self-test (#2401)
member_lane_verdict_self_test() {
  # The owner that decides whether a test lane counts as passing is
  # itself only as good as its own suite, and a suite nothing invokes
  # first fires in someone else's run. It lives HERE, inside the
  # required aggregator, because that is the gate this owner protects.
  #
  # Runs on Linux deliberately: every case either drives the judge
  # directly on a JSON payload or exercises a shell path that
  # short-circuits before `xcrun`, so it needs no Xcode. The sibling
  # scripts/lib suites are NOT wired in yet — a real gap, stated rather
  # than papered over by adding suites whose macOS assumptions have not
  # been checked on this runner.
  bash scripts/lib/lane-verdict-test.sh
}

# CI step: Dev-app lock self-test (#3400)
member_dev_app_lock_self_test() {
  # The shared dev-app claim every build takes. Its test runs a private
  # copy against a temp folder, so it touches no real lock, and needs
  # only python3, ps and flock, which this Linux runner has. This step
  # is the first Linux run of it; the suite was written on macOS.
  python3 scripts/lib/dev-app-lock-test.py
  python3 scripts/lib/dev-app-lock-antigravity-test.py
}

# Portable physical contracts use a fake filesystem; native Darwin fixtures
# remain local. Relative paths bind both fixture and helper to --tree.
member_seed_cleanup_contracts() {
  PYTHONDONTWRITEBYTECODE=1 python3 scripts/lib/remove-tree-test.py --portable
  # #4485: the stale-checkout drop deletes through that boundary. Its real
  # SwiftPM and xcodebuild cases need a Mac; they run in the default (no flag)
  # invocation on a dev machine.
  PYTHONDONTWRITEBYTECODE=1 python3 scripts/lib/drop-stale-package-checkouts-test.py --portable
}

# CI step: Download-link lint (doorway tagging + on-site /#download)
member_download_link_lint() {
  scripts/ci/check-download-link-utms.sh --self-test
  scripts/ci/check-download-link-utms.sh
}

# CI step: RuntimeUAT PTT binding policy + Swift/Python key parity + instance guard
member_runtime_uat_self_tests() {
  # #1997. The UAT harness resolves which key to hold for push-to-talk.
  # When it cannot, it must REFUSE — a harness that presses a guessed key
  # reports the resulting silence as a product failure, which is what
  # happened on 2026-08-10. These self-tests lock that policy, and the
  # parity case fails if Swift's standalone-modifier set and Python's
  # MODIFIER_KEYS drift apart in EITHER direction: an app-only key makes
  # the harness refuse (safe), but a Python-only key makes it post a
  # modifier event at a Carbon-registered hotkey and produce exactly that
  # false product FAIL.
  #
  # #2426 adds the third. The membership rule for this step is that a
  # module here imports nothing heavy: no Quartz, no PyObjC, so it can be
  # imported on the hosted runner without an untested assumption about
  # what that runner has. `ptt_binding` and `faultInjection` already met
  # it. `wispr_eyes` does not — it reaches ApplicationServices through
  # `ui_helpers` — so its single-instance guard was MOVED to
  # `instance_guard.py`, which imports only `os`, `subprocess` and `sys`.
  # That is what makes the third line safe to add: the rule was satisfied
  # rather than waived. The guard refuses a UAT verdict when a second
  # EnviousWispr is running, because every instance answers the same
  # global hotkey and writes the same `app.log`, so a marker count drawn
  # from that log is unattributable — measured 2026-08-25 as two real
  # recordings from one gesture, reading as the app double-counting.
  python3 Tests/RuntimeUAT/ptt_binding.py --self-test
  python3 Tests/RuntimeUAT/faultInjection.py --self-test
  python3 Tests/RuntimeUAT/instance_guard.py --self-test
  # #2775 UAT front door. These three are PyObjC-free by design (like the
  # instance guard, #2426) so they run on the hosted runner. uat_catalog's
  # self-test fails if a public wispr_eyes function has no trust-status row.
  python3 Tests/RuntimeUAT/uat_catalog.py --self-test
  python3 Tests/RuntimeUAT/log_verdict.py --self-test
  python3 Tests/RuntimeUAT/preflight.py --self-test
  python3 Tests/RuntimeUAT/local_speech.py --self-test
  # uat.py imports no PyObjC at module level, so its verdict-classifier
  # self-test (the contract Codex diff review hammered) runs here too.
  python3 Tests/RuntimeUAT/uat.py --self-test
  # #4312: one owner of the Mac's audio route at a time (PyObjC-free).
  python3 Tests/RuntimeUAT/audio_route_lease.py --self-test
  # #3764: audio take gate policy & paste-target checks (PyObjC-free).
  python3 Tests/RuntimeUAT/take_gate.py --self-test
}

# CI step: Judge receipt + billing contracts (#2007/#2008)
member_judge_contracts() {
  # Also carries the judge BILLING gate: grading on a personal vendor API key is
  # banned. Routing and the billing classification both derive from one route
  # table, and an unrecognised id is refused before either funded transport can
  # run — the personal-key transports were deleted outright, so there is nothing
  # for a typo to fall through to.
  #
  # A judge run that dropped work must never read as a complete receipt.
  # Three layers have to agree: behavior_judge.py detects the gap,
  # judge_ollama_bench.sh refuses to cache a partial receipt, and
  # report_ollama_bench.py refuses to rank one. Before #2007 an
  # adjudication pass that returned NOTHING produced a CLEAR receipt
  # advertising a recheck it never ran, and the benchmark then cached that
  # receipt and skipped the model forever while the report refused it.
  #
  # Wired into build-check because that is the only REQUIRED check — a
  # suite no gate invokes reports nothing, so nothing ever looks wrong
  # (#1965, #2013). Pure stdlib, no network, no judge calls; the suite
  # asserts its own exact test count, because the runner it borrows from
  # exits 0 when it discovers zero tests.
  python3 scripts/eval/behavior_judge_test.py
  # Grade reuse and the staged stop rule: a wrong key would copy a wrong grade.
  python3 scripts/eval/judge_memory_test.py
}

# #3524 PR 3: the String Catalog receipt helper (fingerprints, schema, publication, the changed-input
# query the pre-push catalog check gates on). Git fixtures and a stub catalog script only: no
# Xcode, so the Ubuntu aggregator holds it. Its build wrapper's suite needs Xcode and runs in the
# macOS build-and-test job instead.
member_l10n_receipt_self_test() {
  python3 scripts/lib/l10n-build-receipt.py --self-test
}

# #3524 PR 3 / #4490: the Dev-build catalog receipt wrapper self-test. Its CI home is the
# macOS build-and-test job (needs xcodebuild -version); pre-push runs it locally via other-job.
member_l10n_build_with_receipt_self_test() {
  python3 scripts/lib/l10n-build-with-receipt-test.py
}

# CI step: Eval harness self-tests (#2013)
member_eval_harness_self_tests() {
  # These two suites were TRACKED and had NEVER been executed by any CI
  # job — 25 cases whose green status meant nothing, and which anyone
  # reading the repo would reasonably assume were guarding something.
  # Same class as #1965: a suite no gate invokes reports nothing, so
  # nothing ever looks wrong. Worse than `0 tests`, which prints a zero.
  #
  # Neither subject imports outside the stdlib (alias_suggestion_gate:
  # argparse difflib json os re subprocess sys; v4_adversarial_runner:
  # argparse json os sys time datetime pathlib), so both run here under
  # bare python3 with no pytest install. Each asserts its own exact test
  # count, because both runners exit 0 on ZERO discovered tests.
  #
  # test_custom_vocab_mirror (#2609) joins them under the same rule: it
  # pins the gate's CUSTOM VOCABULARY block to production's
  # (priority, canonical) sort order. Importing acceptance_gate pulls in
  # only the stdlib and reads no key, so it runs here on the same terms.
  python3 scripts/eval/tests/test_alias_scorer.py
  python3 scripts/eval/tests/test_v4_adversarial_runner.py
  # The registry rebuild's history-loss guards (#2581): a deleted or
  # renamed ARMS row must be REFUSED, not silently dropped. Same runner
  # shape and exact-count assertion as the two above.
  python3 scripts/eval/tests/test_rebuild_model_registry.py
  python3 scripts/eval/tests/test_custom_vocab_mirror.py
  # #2851 phase 2: the pack-mode section envelope (wrap/unwrap/accept mirror)
  # and the runner's --pack/--dry-run plumbing, driven with a fake call_once.
  # Same runner shape and exact-count assertion; imports nothing outside the
  # stdlib and reads no key.
  python3 scripts/eval/tests/test_section_envelope.py
  # #996: the eval-package pin seeding (compile-eval-packages.sh) merges
  # a runner's tracked runner-only pins into the app's pins and refuses
  # a pin that would shadow an app pin. Stdlib only; same count rule.
  python3 scripts/eval/tests/test_seed_eval_package_pins.py
  # #2789: the one key-free check the retired cloud polish workflow carried.
  # Compares the canonical cloud prompt file, its Python mirror and the Swift
  # builder's text after stripping outer whitespace; exit 2 on drift. Imports
  # only the stdlib and reads no key, so it runs here on the same terms.
  python3 scripts/eval/acceptance_gate.py --mode selftest
}

# CI step: Language data generator (#1677)
member_language_data_generator() {
  # The committed German data files under Sources/EnviousWisprPostProcessing/Generated/
  # are OUTPUT of scripts/itn/generate.py from pinned local sources. Without this
  # step a hand edit, a source change or a generator change that no longer
  # reproduces a committed file would pass every other lane, because the Swift
  # tests read the committed bytes, not the generator. --check regenerates all four
  # outputs in a temp dir and byte-compares them. Normal generation and --check
  # use local inputs. Needs only python3 and the stdlib.
  python3 scripts/itn/generate.py --check
}

# The generator's own unit tests (split from the check above by #3729: they take most
# of its time and test scripts/itn, not the app).
member_language_data_generator_self_test() {
  # The suite's --refresh rejection test fails on an unpinned fixture before any
  # network request. Narrow discovery selects generator tests, not corpus-validator
  # tests. Needs only python3 and the stdlib.
  python3 -m unittest discover -s scripts/itn/tests -p 'test_generate.py'
}

# #3729: the six checks below ran only in ci-drift-check.yml, weekly on a
# schedule, so a floating action ref or a deleted script could sit on main for up
# to a week before anything said so (founder 2026-10-13: no timed runs). They run
# here now, once each, in the required build-check and before every push. The
# three CI-file checks share one file list: check-cache-paths.py's discover().

# #1994 + the drift job: an external action pinned by tag can be moved to new code
# after review; a full commit SHA cannot. The helper's own self-test runs first,
# once, here (it drives the real yamllint too, so this member declares it).
member_ci_action_pins() {
  python3 scripts/ci/check-ci-drift.py --self-test
  python3 scripts/ci/check-ci-drift.py --check pins
}

# A workflow or composite action that names a deleted script fails at run time,
# after merge. deploy-blog's website-relative path counts (see the helper).
member_ci_script_refs() {
  python3 scripts/ci/check-ci-drift.py --check scripts
}

# The drift job's yamllint config, over every enumerated definition file.
member_ci_yaml() {
  python3 scripts/ci/check-ci-drift.py --check yaml
}

# Catches drift between the Swift What's New format and the parser the release
# workflow relies on, before it silently falls back to auto-notes.
member_release_notes_self_test() {
  python3 scripts/ci/render-release-notes.py --self-test
}

# The appcast delivery owner (release.yml's dry-run rehearsal runs both of these
# too; that is the release lifecycle's own check and stays). ShellCheck with -x,
# so a sourced file is followed rather than reported.
member_appcast_shellcheck() {
  shellcheck -x scripts/ci/appcast-delivery.sh
}

# Its deterministic self-test: gh, curl and timeout are replaced by its own mocks
# on PATH, so it needs no token and contacts nothing; git, jq and sha256sum are real.
member_appcast_self_test() {
  bash scripts/ci/appcast-delivery.sh --self-test
}

# scripts/design/ui.py answers "where is this screen, part or setting" for agents (#4506).
# --check fails when design/atlas/atlas.json or an Approved part in DESIGN.md names Swift code that was
# renamed or removed; --self-test proves the reader finds known answers and that failure.
member_ui_lookup() {
  python3 scripts/design/ui.py --check && python3 scripts/design/ui.py --self-test
}

member_brand_lips() {
  python3 scripts/design/generate-lips.py --check
  python3 scripts/design/generate-lips.py --self-test
}

member_settings_map_catalog() {
  python3 scripts/settings-map/publish-catalog.py --self-test
  python3 scripts/settings-map/publish-catalog.py --check-mapping
}

# CI home: build-and-test, step "Verify third-party notices are in sync", which
# runs it before any macOS work. Here so the Mac runs it before a push. The
# causal comment below is that step's, verbatim.
#
# #1778: the notices gate used to run ONLY during release packaging, so a
# dependency bump that forgot the generator sat green on main until someone
# tried to ship - v2.4.1 lost two release runs to exactly that (Sparkle
# 2.9.4 via #1733, swift-syntax via #1741). `--check` reads only committed
# files (no .build/checkouts), so it is seconds and runs unconditionally:
# a paths filter here would be one more thing that can drift out of sync.
member_third_party_notices() {
  scripts/ci/gen-third-party-notices.sh --check
}

# CI home: the worker-tests job (pr-check.yml), which sets up Node 22 and runs
# exactly this loop unconditionally. Here so the Mac runs it before a push.
member_worker_tests() {
  for w in daily-report weekly-digest download-counter shared; do
    echo "==> $w"
    ( cd "workers/$w" && node --test )
  done
}

# ---------------------------------------------------------------------------
# Runner
#
# Every step that can fail says so: a runner fault is a FAIL with the step named,
# never a silent pass. Steps and their self-test controls (all below):
#   runner tool check (pgrep) ............ "a missing runner tool is a FAIL"
#   create the log directory ............. "a log directory that cannot be created"
#   select members (record, write) ....... "a malformed member record", "a selection
#                                          that cannot be written", "an empty selection"
#   open the selection ................... "an unreadable selection"
#   read each record ..................... "a blank selection line"
#   write each name / launch / wait ...... status-versus-log cases, "SIGKILL" cases
#   read the name, the log, the outcome .. "an unreadable name file", "an unreadable log"
#   print the verdict .................... "a closed standard output"
#   remove the logs ...................... "logs that cannot be removed"
#   interruption, descendant probe ....... "interrupted run" cases (real entrypoint),
#                                          "a failing descendant probe"
# "no members launched" is a defensive guard with no control: the selection check
# and the blank-line check reject every input that could reach it.
# ---------------------------------------------------------------------------

RUNNER_LOGS=""
ACTIVE_PIDS=""
FAILED_NAMES_FILE="" # where a real run also writes the failed names (main sets it)

# A member's whole process tree is stopped by stop_tree (scripts/ci/process-tree.sh,
# shared with the pre-push hook).
# shellcheck source=scripts/ci/process-tree.sh
. "$SCRIPT_DIR/process-tree.sh" || { echo "fast-checks: cannot load $SCRIPT_DIR/process-tree.sh" >&2; exit 2; }

stop_members() {
  local pid
  for pid in $ACTIVE_PIDS; do
    stop_tree "$pid"
  done
  for pid in $ACTIVE_PIDS; do
    wait "$pid" 2> /dev/null
  done
  ACTIVE_PIDS=""
}

on_interrupt() {
  stop_members
  [ -n "$RUNNER_LOGS" ] && rm -rf "$RUNNER_LOGS"
  if [ -n "$PROCESS_TREE_INCOMPLETE" ]; then
    echo "==> fast-checks: FAIL (interrupted; cleanup incomplete: $PROCESS_TREE_INCOMPLETE)"
  else
    echo "==> fast-checks: FAIL (interrupted)"
  fi
  exit 130
}

have_tool() {
  case "$1" in
    PyYAML) python3 -c 'import yaml' > /dev/null 2>&1 ;;
    xcodebuild) xcodebuild -version > /dev/null 2>&1 ;;
    *) command -v "$1" > /dev/null 2>&1 ;;
  esac
}

# run_member <name> <tools> <function> <tree>; prints the outcome line.
# Returns 0 for PASS and SKIP, 1 for FAIL.
run_member() {
  local name="$1" tools="$2" fn="$3" tree="$4" tool rc started elapsed
  for tool in $tools; do
    if ! have_tool "$tool"; then
      echo "==> $name: SKIP (missing tool: $tool)"
      return 0
    fi
  done
  if ! declare -F "$fn" > /dev/null; then
    echo "==> $name: FAIL (runner fault: no function $fn)"
    return 1
  fi
  started=$SECONDS
  ( cd "$tree" && set -euo pipefail && "$fn" )
  rc=$?
  elapsed=$((SECONDS - started))
  if [ "$rc" -eq 0 ]; then
    echo "==> $name: PASS (${elapsed}s)"
    return 0
  fi
  echo "==> $name: FAIL (exit $rc, ${elapsed}s)"
  return 1
}

# selected_members <ci 0|1> [all|app]: prints the records this mode runs. A malformed
# record (not four fields) is a fault, not a member to skip.
selected_members() {
  local ci="$1" scope="${2:-all}" record name tools home reads
  # ${a[@]+...}: bash 3.2 treats an empty array as unset under `set -u`.
  for record in ${MEMBERS[@]+"${MEMBERS[@]}"}; do
    IFS='|' read -r name tools home reads <<< "$record" || return 1
    case "$home" in build-check | other-job) ;; *) return 1 ;; esac
    case "$reads" in app | tool) ;; *) return 1 ;; esac
    [ -n "$name" ] || return 1
    if [ "$ci" -eq 1 ] && [ "$home" = "other-job" ]; then continue; fi
    if [ "$scope" = app ] && [ "$reads" = tool ]; then continue; fi
    printf '%s\n' "$record" || return 1
  done
}

# read_change <tree> <commit>: sets SCOPE to `app` when every change since the checkout
# left <commit> is app content, else to `all` with the reason in SCOPE_REASON. Every
# question git cannot answer is `all`.
SCOPE=all
SCOPE_REASON=""
read_change() {
  local tree="$1" since="$2" list base path seen=0
  SCOPE=all
  SCOPE_REASON=""
  list="$(mktemp)" || { SCOPE_REASON="cannot create a temp file"; return 0; }
  # The merge base is its own step: nested in the diff, a failure would leave a plain
  # working-tree diff that says nothing committed has changed.
  if ! base="$(git -C "$tree" merge-base "$since" HEAD 2> /dev/null)" || [ -z "$base" ]; then
    SCOPE_REASON="cannot find where this change left $since"
  # The index and the working tree are read apart: a staged edit whose working copy was
  # put back shows in no single comparison with the base. --no-renames names both ends
  # of a move, so a script moved under Sources/ is still a script change.
  elif ! { git -C "$tree" diff --cached --name-only --no-renames -z "$base" -- \
    && git -C "$tree" diff --name-only --no-renames -z -- \
    && git -C "$tree" ls-files --others --exclude-standard -z; } > "$list" 2> /dev/null; then
    SCOPE_REASON="git could not list the changed files"
  else
    while IFS= read -r -d '' path; do
      seen=1
      [[ "$path" =~ $APP_CONTENT ]] || { SCOPE_REASON="$path is not app content"; break; }
    done < "$list"
    if [ "$seen" -eq 0 ]; then SCOPE_REASON="no file differs from $since"; fi
    if [ -z "$SCOPE_REASON" ]; then SCOPE=app; fi
  fi
  rm -f "$list"
}

# run_since <ci> <tree> <commit>: the --changed-since run.
run_since() {
  local ci="$1" tree="$2" since="$3" left_out rc
  read_change "$tree" "$since"
  if [ "$SCOPE" = app ]; then
    left_out="$(selected_members "$ci" | awk -F'|' '$4 == "tool" { printf "%s%s", sep, $1; sep = " " }')"
    echo "==> fast-checks: app-only change; not run here, because they test only our own scripts: $left_out"
    run_all "$ci" "$tree" app
    return
  fi
  echo "==> fast-checks: the whole list runs ($SCOPE_REASON)"
  # The runner's own self-test, as a child so an interruption stops it like a member.
  trap on_interrupt INT TERM
  "$BASH" "$0" --self-test &
  ACTIVE_PIDS=" $!"
  if wait "$!"; then rc=0; else rc=$?; fi
  ACTIVE_PIDS=""
  trap - INT TERM
  if [ "$rc" -ne 0 ]; then
    [ -z "$FAILED_NAMES_FILE" ] || echo "fast-checks --self-test" > "$FAILED_NAMES_FILE"
    echo "==> fast-checks: FAIL (the runner's own --self-test exited $rc)"
    return 1
  fi
  run_all "$ci" "$tree"
}

without_pid() { # without_pid <pid> <space-separated pids>
  local p kept=""
  for p in $2; do [ "$p" = "$1" ] || kept="$kept $p"; done
  printf '%s' "$kept"
}

runner_fault() { # prints the FAIL line, removes the logs, returns 1
  echo "==> fast-checks: FAIL (runner fault: $1)"
  stop_members
  [ -n "$RUNNER_LOGS" ] && rm -rf "$RUNNER_LOGS"
  RUNNER_LOGS=""
  return 1
}

# run_all runs every selected member AT THE SAME TIME, each into its own log,
# then prints the logs and outcome lines in member order. In sequence they took
# 43 s on the Mac (2026-10-07), too slow for a pre-push hook; in parallel the wait
# is about the slowest member. Members do not share writes (audit:
# docs/audits/2026-10-07-ci-failure-audit/, gitignored).
run_all() { # run_all <ci> <tree> [all|app]
  local ci="$1" tree="$2" scope="${3:-all}" record name tools home reads fn failed=0 skipped=0 out i n child_rc
  local pids_by_index="" output_ok=1 failed_names=""
  have_tool pgrep || { runner_fault "missing runner tool: pgrep"; return 1; }
  RUNNER_LOGS="$(mktemp -d)" || { RUNNER_LOGS=""; runner_fault "cannot create a log directory"; return 1; }
  trap on_interrupt INT TERM
  selected_members "$ci" "$scope" > "$RUNNER_LOGS/selected" || { runner_fault "cannot select members"; return 1; }
  [ -s "$RUNNER_LOGS/selected" ] || { runner_fault "no members selected"; return 1; }
  exec 3< "$RUNNER_LOGS/selected" || { runner_fault "cannot open the member selection"; return 1; }

  i=0
  while IFS='|' read -r name tools home reads <&3; do
    [ -n "$name" ] || { exec 3<&-; runner_fault "blank line in the member selection"; return 1; }
    i=$((i + 1))
    fn="member_${name//-/_}"
    printf '%s\n' "$name" > "$RUNNER_LOGS/$i.name" || { exec 3<&-; runner_fault "cannot write $RUNNER_LOGS/$i.name"; return 1; }
    run_member "$name" "$tools" "$fn" "$tree" > "$RUNNER_LOGS/$i.log" 2>&1 &
    pids_by_index="$pids_by_index $!"
    ACTIVE_PIDS="$ACTIVE_PIDS $!"
  done
  exec 3<&-
  [ "$i" -gt 0 ] || { runner_fault "no members launched"; return 1; }

  n=0
  for pid in $pids_by_index; do
    n=$((n + 1))
    # The exit status is the verdict; the log only explains it. A nonzero status
    # fails the member even if its log ends in PASS; a zero status needs a PASS or
    # SKIP outcome line.
    if wait "$pid"; then child_rc=0; else child_rc=$?; fi
    ACTIVE_PIDS="$(without_pid "$pid" "$ACTIVE_PIDS")"
    name="$(cat "$RUNNER_LOGS/$n.name")" || { runner_fault "cannot read $RUNNER_LOGS/$n.name"; return 1; }
    echo "::group::$name" || output_ok=0
    cat "$RUNNER_LOGS/$n.log" || { echo "::endgroup::"; runner_fault "cannot read the log of $name"; return 1; }
    echo "::endgroup::" || output_ok=0
    out="$(tail -1 "$RUNNER_LOGS/$n.log")" || { runner_fault "cannot read the outcome of $name"; return 1; }
    case "$child_rc|$out" in
      "0|==> $name: PASS"*) ;;
      "0|==> $name: SKIP"*) skipped=$((skipped + 1)) ;;
      "0|"*) failed=$((failed + 1)); out="==> $name: FAIL (runner fault: exit 0 with no outcome line)" ;;
      *"==> $name: FAIL"*) failed=$((failed + 1)) ;;
      *) failed=$((failed + 1)); out="==> $name: FAIL (runner fault: exit $child_rc, last line: ${out:-none})" ;;
    esac
    case "$out" in "==> $name: FAIL"*) failed_names="$failed_names $name" ;; esac
    # The outcome line again, outside the group, so a folded CI log still shows it.
    echo "$out" || output_ok=0
  done
  trap - INT TERM
  rm -rf "$RUNNER_LOGS" || { runner_fault "cannot remove $RUNNER_LOGS"; return 1; }
  RUNNER_LOGS=""
  # pr-check.yml matches the passing line to its end, so only a failing one grows.
  echo "==> fast-checks: $i members, $failed failed, $skipped skipped${failed_names:+; failed:$failed_names}" || output_ok=0
  [ -z "$FAILED_NAMES_FILE" ] || [ -z "$failed_names" ] || printf 'fast-checks:%s\n' "$failed_names" > "$FAILED_NAMES_FILE"
  # A verdict nobody could read is not a pass.
  [ "$output_ok" -eq 1 ] || return 1
  [ "$failed" -eq 0 ]
}

# ---------------------------------------------------------------------------
# Self-test: drives run_member and run_all with stub members, in this process.
# No environment switch changes what a real run does.
# ---------------------------------------------------------------------------

# The member list, frozen independently of MEMBERS. Adding or removing a member
# is a deliberate edit to both.
EXPECTED_MEMBERS="ci-self-tests release-ci-self-tests xcode-test-self-tests remote-self-tests dependency-direction lane-verdict-self-test dev-app-lock-self-test seed-cleanup-contracts download-link-lint runtime-uat-self-tests cloud-model-self-tests judge-contracts eval-harness-self-tests language-data-generator language-data-generator-self-test l10n-receipt-self-test ci-action-pins ci-script-refs ci-yaml release-notes-self-test appcast-shellcheck appcast-self-test settings-map-catalog ui-lookup brand-lips l10n-build-with-receipt-self-test third-party-notices worker-tests"

member_names() { local r; for r in "$@"; do printf '%s ' "${r%%|*}"; done; }

inventory_matches() { # inventory_matches <expected words> <record>...
  local expected="$1"; shift
  [ "$(member_names "$@" | sed 's/ $//')" = "$expected" ]
}

self_test() {
  local tmp fails=0 cases=0 out rc name pid killed_rc
  tmp="$(mktemp -d)" || { echo "self-test: cannot create a temp dir"; return 1; }

  check() { # check <label> <actual> <expected>
    cases=$((cases + 1))
    if [ "$2" = "$3" ]; then echo "ok    $1"; else echo "FAIL  $1: got [$2] want [$3]"; fails=$((fails + 1)); fi
  }
  last_outcome() { printf '%s\n' "$1" | grep '^==> ' | tail -2 | head -1; }

  # --- run_member
  stub_pass() { echo "stub ran"; }
  stub_exit1() { return 1; }
  stub_exit7() { return 7; }
  stub_touch() { touch "$tmp/invoked"; }
  stub_seterr() { false; echo "not reached"; }

  out="$(run_member a "bash" stub_pass "$tmp" 2>&1)"; rc=$?
  check "a passing member prints PASS and returns 0" "$rc|$(printf '%s' "$out" | tail -1 | cut -d' ' -f1-3)" "0|==> a: PASS"
  out="$(run_member b "bash" stub_exit1 "$tmp" 2>&1)"; rc=$?
  check "exit 1 is FAIL" "$rc|$(printf '%s' "$out" | tail -1 | cut -d, -f1)" "1|==> b: FAIL (exit 1"
  out="$(run_member c "bash" stub_exit7 "$tmp" 2>&1)"; rc=$?
  check "any other nonzero is FAIL too, never a softer outcome" "$rc|$(printf '%s' "$out" | tail -1 | cut -d, -f1)" "1|==> c: FAIL (exit 7"
  out="$(run_member d "bash definitely-not-a-tool-3524" stub_touch "$tmp" 2>&1)"; rc=$?
  check "a missing tool is SKIP and the member is not run" "$rc|$out|$([ -e "$tmp/invoked" ] && echo invoked || echo not-invoked)" "0|==> d: SKIP (missing tool: definitely-not-a-tool-3524)|not-invoked"
  out="$(run_member e "bash" member_does_not_exist_3524 "$tmp" 2>&1)"; rc=$?
  check "a missing member function is a runner fault FAIL" "$rc|$out" "1|==> e: FAIL (runner fault: no function member_does_not_exist_3524)"
  out="$(run_member f "bash" stub_seterr "$tmp" 2>&1)"; rc=$?
  check "errexit applies inside a member (a failing command stops it)" "$rc|$(printf '%s' "$out" | grep -c 'not reached')" "1|0"

  # --- inventory and selection
  check "the member list equals the frozen inventory" "$(inventory_matches "$EXPECTED_MEMBERS" ${MEMBERS[@]+"${MEMBERS[@]}"} && echo match || echo drift)" "match"
  check "a dropped member is detected as drift" "$(inventory_matches "$EXPECTED_MEMBERS" "${MEMBERS[@]:1}" && echo match || echo drift)" "drift"
  for name in $EXPECTED_MEMBERS; do
    check "member function exists for $name" "$(declare -F "member_${name//-/_}" > /dev/null && echo yes || echo no)" "yes"
  done
  check "default selection has exactly twenty-eight members" "$(selected_members 0 | wc -l | tr -d ' ')" "28"
  check "--ci leaves out exactly the other-job members" "$(selected_members 1 | cut -d'|' -f1 | grep -c -e l10n-build-with-receipt-self-test -e third-party-notices -e worker-tests)|$(selected_members 1 | wc -l | tr -d ' ')" "0|25"
  # Frozen apart from the records: moving a member between the two kinds is a deliberate
  # edit to both, after checking what it reads.
  check "the app selection is exactly the members that read app content" "$(selected_members 0 app | cut -d'|' -f1 | tr '\n' ' ')" \
    "dependency-direction download-link-lint runtime-uat-self-tests eval-harness-self-tests language-data-generator ci-script-refs release-notes-self-test appcast-self-test settings-map-catalog ui-lookup brand-lips third-party-notices worker-tests "

  # Exercise the real entrypoint and member body against a distinct tree. A
  # checkout-absolute fixture or helper path could still pass its own suite;
  # independent receipts make that wrong-tree success fail this control.
  local selected="$tmp/selected-tree" selected_copy="$tmp/selected-runner.sh"
  mkdir -p "$selected/scripts/lib"
  cat > "$selected/scripts/lib/remove-tree.py" <<'PYHELPER'
from pathlib import Path
def receipt():
    with Path("selected-helper").open("a") as stream:
        stream.write("helper-from-selected-tree\n")
PYHELPER
  cat > "$selected/scripts/lib/remove-tree-test.py" <<'PYFIXTURE'
import importlib.util
from pathlib import Path
import sys
assert sys.argv[1:] == ["--portable"]
spec = importlib.util.spec_from_file_location("selected_helper", Path(__file__).with_name("remove-tree.py"))
helper = importlib.util.module_from_spec(spec)
spec.loader.exec_module(helper)
helper.receipt()
with Path("selected-fixture").open("a") as stream:
    stream.write("fixture-from-selected-tree\n")
print("GROUP selected-binding: executed=1 skipped=0")
sys.exit(23 if Path("fail-selected-control").exists() else 0)
PYFIXTURE
  # #4485: the member's second command; the selected tree must supply it too.
  cat > "$selected/scripts/lib/drop-stale-package-checkouts-test.py" <<'PYFIXTURE'
import sys
assert sys.argv[1:] == ["--portable"]
PYFIXTURE
  if [ "$(grep -cx 'main "$@"' "$0")" != 1 ]; then
    check "selected-tree runner copy has one checked entrypoint" "invalid" "valid"
  else
    {
      sed '/^main "\$@"$/d' "$0"
      printf '%s\n' 'MEMBERS=("seed-cleanup-contracts|python3|build-check|tool")' 'main "$@"'
    } > "$selected_copy"
    cp "$SCRIPT_DIR/process-tree.sh" "$tmp/process-tree.sh"
    out="$("$BASH" "$selected_copy" --tree "$selected" 2>&1)"; rc=$?
    check "selected-tree portable member succeeds and completes exactly once" "$rc|$(printf '%s' "$out" | grep -c '^GROUP selected-binding: executed=1 skipped=0$')|$(printf '%s' "$out" | tail -1)" "0|1|==> fast-checks: 1 members, 0 failed, 0 skipped"
    check "selected tree supplies its own fixture receipt" "$(cat "$selected/selected-fixture" 2>/dev/null)" "fixture-from-selected-tree"
    check "selected tree supplies its own helper receipt" "$(cat "$selected/selected-helper" 2>/dev/null)" "helper-from-selected-tree"
    touch "$selected/fail-selected-control"
    out="$("$BASH" "$selected_copy" --tree "$selected" 2>&1)"; rc=$?
    check "selected-tree nonzero fixture fails the named member and aggregate" "$rc|$(printf '%s' "$out" | grep -c '^==> seed-cleanup-contracts: FAIL (exit 23')|$(printf '%s' "$out" | tail -1)" "1|2|==> fast-checks: 1 members, 1 failed, 0 skipped; failed: seed-cleanup-contracts"
    check "failing control also executes fixture and helper exactly once" "$(wc -l < "$selected/selected-fixture" | tr -d ' ')|$(wc -l < "$selected/selected-helper" | tr -d ' ')" "2|2"
  fi

  local saved_members=("${MEMBERS[@]}")
  MEMBERS=("bad-record-without-fields")
  out="$(run_all 0 "$tmp" 2>/dev/null)"; rc=$?
  check "a malformed member record is a selection fault" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: cannot select members)"
  MEMBERS=("p|bash|build-check")
  out="$(run_all 0 "$tmp" 2>/dev/null)"; rc=$?
  check "a record that does not say what it reads is a selection fault" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: cannot select members)"
  MEMBERS=()
  out="$(run_all 0 "$tmp" 2>/dev/null)"; rc=$?
  check "an empty selection is a FAIL, never a pass" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: no members selected)"

  # --- aggregation
  MEMBERS=("p|bash|build-check|tool" "q|bash|build-check|tool")
  member_p() { return "${STUB_P_RC:-0}"; }
  member_q() { return 3; }
  out="$(run_all 0 "$tmp" 2>/dev/null)"; rc=$?
  check "one failing member fails the run and is named last" "$rc|$(printf '%s' "$out" | tail -1)" "1|==> fast-checks: 2 members, 1 failed, 0 skipped; failed: q"
  out="$(STUB_P_RC=1; FAILED_NAMES_FILE="$tmp/names"; run_all 0 "$tmp" 2>/dev/null)"; rc=$?
  check "two failing members are both named, on the last line and in the names file" \
    "$rc|$(printf '%s' "$out" | tail -1)|$(cat "$tmp/names" 2> /dev/null)" \
    "1|==> fast-checks: 2 members, 2 failed, 0 skipped; failed: p q|fast-checks: p q"

  # --- runner faults (log directory)
  out="$( mktemp() { return 1; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a log directory that cannot be created is a FAIL" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: cannot create a log directory)"

  # --- status and log must agree (stub run_member in a subshell so the real one is untouched)
  MEMBERS=("r|bash|build-check|tool")
  out="$( run_member() { echo "==> r: PASS (0s)"; return 1; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a nonzero child status fails even when its log says PASS" "$rc|$(last_outcome "$out")" "1|==> r: FAIL (runner fault: exit 1, last line: ==> r: PASS (0s))"
  out="$( run_member() { echo "something else"; return 0; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a zero child status with no outcome line fails" "$rc|$(last_outcome "$out")" "1|==> r: FAIL (runner fault: exit 0 with no outcome line)"

  # --- a child that really dies of SIGKILL
  /bin/bash -c 'kill -KILL "$$"' 2> /dev/null &
  pid=$!
  if wait "$pid" 2> /dev/null; then killed_rc=0; else killed_rc=$?; fi
  check "the control child really died of SIGKILL" "$killed_rc" "137"
  out="$( run_member() { echo "==> r: PASS (0s)"; /bin/bash -c 'kill -KILL "$PPID"'; sleep 5; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a member killed by SIGKILL fails the run" "$rc|$(last_outcome "$out")" "1|==> r: FAIL (runner fault: exit 137, last line: ==> r: PASS (0s))"

  # --- every other runner fault, each with its own control
  out="$( have_tool() { [ "$1" != pgrep ]; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a missing runner tool is a FAIL" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: missing runner tool: pgrep)"
  MEMBERS=("p|bash|build-check|tool")
  out="$( selected_members() { command printf 'p|bash|build-check|tool\n'; return 1; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a selection that cannot be written is a FAIL" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: cannot select members)"
  if [ "$(id -u)" -eq 0 ]; then
    check "an unreadable selection is a FAIL (skipped as root)" "skip" "skip"
  else
    out="$( selected_members() { command printf 'p|bash|build-check|tool\n'; chmod 000 "$RUNNER_LOGS/selected"; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
    check "an unreadable selection is a FAIL" "$rc|$(printf '%s' "$out" | grep -c 'cannot open the member selection')" "1|1"
  fi
  out="$( selected_members() { command printf '\n'; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "a blank selection line is a FAIL" "$rc|$out" "1|==> fast-checks: FAIL (runner fault: blank line in the member selection)"
  out="$( cat() { case "$1" in (*.name) return 1 ;; (*) command cat "$@" ;; esac; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "an unreadable name file is a FAIL" "$rc|$(printf '%s' "$out" | grep -c 'runner fault: cannot read .*1.name')" "1|1"
  out="$( cat() { case "$1" in (*.log) return 1 ;; (*) command cat "$@" ;; esac; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "an unreadable log is a FAIL" "$rc|$(printf '%s' "$out" | grep -c 'runner fault: cannot read the log of p')" "1|1"
  out="$( rm() { case "$*" in (*-rf*) return 1 ;; (*) command rm "$@" ;; esac; }; run_all 0 "$tmp" 2>/dev/null )"; rc=$?
  check "logs that cannot be removed are a FAIL" "$rc|$(printf '%s' "$out" | grep -c 'runner fault: cannot remove')" "1|1"
  ( run_all 0 "$tmp" >&- 2> /dev/null ); rc=$?
  check "a closed standard output is a FAIL, never a pass nobody saw" "$rc" "1"

  # --- interruption stops the member's whole process tree, through the REAL
  # entrypoint: a private copy of this script whose only change is one stub
  # member appended before `main`. The copy fails closed if that edit misses.
  local copy="$tmp/fast-checks-copy.sh" marker='main "$@"'
  if [ "$(grep -cx "$marker" "$0")" != 1 ]; then
    check "the interruption copy can be made" "no single main line" "made"
  else
    {
      sed "/^main \"\$@\"\$/d" "$0"
      printf '%s\n' 'MEMBERS=("s|bash|build-check|tool")'
      printf 'member_s() { sleep 30 & echo $! > "%s/grandchild"; wait; }\n' "$tmp"
      printf '%s\n' "$marker"
    } > "$copy"
    cp "$SCRIPT_DIR/process-tree.sh" "$tmp/process-tree.sh"
    "$BASH" "$copy" --tree "$tmp" > "$tmp/interrupted.out" 2>&1 &
    pid=$!
    local waited=0
    while [ ! -s "$tmp/grandchild" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
    kill -TERM "$pid"
    if wait "$pid"; then rc=0; else rc=$?; fi
    local gc; gc="$(cat "$tmp/grandchild" 2> /dev/null)"
    sleep 0.2
    check "an interrupted run exits 130 and says so" "$rc|$(tail -1 "$tmp/interrupted.out")" "130|==> fast-checks: FAIL (interrupted)"
    check "precondition: the member started its own child before the interrupt" "$([ -n "$gc" ] && echo started || echo none)" "started"
    check "interruption stops the member's own child process" "$([ -n "$gc" ] && kill -0 "$gc" 2> /dev/null && echo still-running || echo stopped)" "stopped"
    # Clean up only this test's own child, by its recorded PID, if it survived.
    [ -n "$gc" ] && kill "$gc" 2> /dev/null

    # The same interruption with a descendant probe that fails: the runner must say
    # the cleanup is incomplete, never claim it stopped everything.
    rm -f "$tmp/grandchild"
    {
      sed "/^main \"\$@\"\$/d" "$0"
      printf '%s\n' 'MEMBERS=("s|bash|build-check|tool")'
      printf 'member_s() { sleep 30 & echo $! > "%s/grandchild"; wait; }\n' "$tmp"
      printf '%s\n' 'pgrep() { return 2; }'
      printf '%s\n' "$marker"
    } > "$copy"
    "$BASH" "$copy" --tree "$tmp" > "$tmp/interrupted.out" 2>&1 &
    pid=$!
    waited=0
    while [ ! -s "$tmp/grandchild" ] && [ "$waited" -lt 50 ]; do sleep 0.1; waited=$((waited + 1)); done
    kill -TERM "$pid"
    if wait "$pid"; then rc=0; else rc=$?; fi
    gc="$(cat "$tmp/grandchild" 2> /dev/null)"
    check "a failing descendant probe is reported as incomplete cleanup" "$rc|$(tail -1 "$tmp/interrupted.out" | grep -c '^==> fast-checks: FAIL (interrupted; cleanup incomplete: could not list the child processes')" "130|1"
    [ -n "$gc" ] && kill "$gc" 2> /dev/null
  fi

  # --- what a change needs (#3729). First the list of app places, both ways.
  local path
  is_app() { [[ "$1" =~ $APP_CONTENT ]] && echo app || echo other; }
  for path in Sources/a Tests/EnviousWisprTests/T.swift Tests/EnviousWisprASRTests/T.swift Tests/Fixtures/f.json website/p.md design/atlas/a.html DESIGN.md reference/settings-map.json reference/settings-map.md; do
    check "$path is app content" "$(is_app "$path")" "app"
  done
  for path in Sources2/a x/Sources/a Tests/EnviousWispr/a Tests/Other/a Tests/RuntimeUAT/u.py DESIGN.md.sh docs/DESIGN.md reference/other.json scripts/a.sh .github/workflows/w.yml workers/w.ts Package.swift; do
    check "$path is not app content" "$(is_app "$path")" "other"
  done

  # Then read_change against a real repository whose branch `base` holds one app file and
  # one script; each case edits a fresh checkout of it.
  local g="$tmp/change" state
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  g_() { git -C "$g" -c user.name=t -c user.email=t@example.invalid "$@" > /dev/null 2>&1; }
  put() { mkdir -p "$g/$(dirname "$1")" && echo "$2" >> "$g/$1"; }
  back() { g_ checkout -f -q --detach base && g_ clean -fdxq; }
  scope_since() { read_change "$g" "$1"; echo "$SCOPE|$SCOPE_REASON"; }
  mkdir -p "$g" && g_ init -q
  put Sources/A.swift base; put scripts/tool.sh base
  g_ add -A; g_ commit -q -m base; g_ branch base
  check "precondition: the fixture repository has its base commit" "$(g_ rev-parse --verify -q 'base^{commit}' && echo yes || echo no)" "yes"

  for state in committed staged unstaged untracked; do
    back
    case "$state" in untracked) path=Sources/New.swift ;; *) path=Sources/A.swift ;; esac
    put "$path" edit
    case "$state" in committed) g_ commit -q -am edit ;; staged) g_ add -A ;; esac
    check "a $state app edit is an app-only change" "$(scope_since base)" "app|"
    back
    case "$state" in untracked) path=scripts/new.sh ;; *) path=scripts/tool.sh ;; esac
    put Sources/A.swift edit; put "$path" edit
    case "$state" in committed) g_ commit -q -am edit ;; staged) g_ add -A ;; esac
    check "a $state script edit beside an app edit runs everything" "$(scope_since base)" "all|$path is not app content"
  done
  back; g_ rm -q scripts/tool.sh; g_ commit -q -m gone
  check "a deleted script runs everything" "$(scope_since base)" "all|scripts/tool.sh is not app content"
  back; g_ mv scripts/tool.sh Sources/tool.sh; g_ commit -q -m move
  check "a script moved under Sources/ is still a script change" "$(scope_since base)" "all|scripts/tool.sh is not app content"
  back; put Sources/A.swift edit; put scripts/tool.sh edit; g_ add -A; echo base > "$g/scripts/tool.sh"
  check "a staged script edit whose working copy was put back is still seen" "$(scope_since base)" "all|scripts/tool.sh is not app content"
  back; path="$(printf 'x\nSources/a')"; put "$path" new
  check "a line break in a path does not make it app content" "$(scope_since base)" "all|$path is not app content"
  back
  check "no change at all runs everything" "$(scope_since base)" "all|no file differs from base"
  put Sources/A.swift edit
  check "an unknown commit runs everything" "$(scope_since no-such-ref)" "all|cannot find where this change left no-such-ref"
  out="$( git() { case "$*" in (*ls-files*) return 1 ;; (*) command git "$@" ;; esac; }; scope_since base )"
  check "a list git cannot finish runs everything" "$out" "all|git could not list the changed files"
  back; g_ checkout -q --orphan alone; g_ commit -q -m alone
  check "no shared history runs everything" "$(scope_since base)" "all|cannot find where this change left base"
  # main moves on after the branch left it: only the branch's own change counts.
  back; put scripts/tool.sh moved; g_ commit -q -am moved; g_ branch moved-main
  back; put Sources/A.swift edit; g_ commit -q -am edit
  check "a script change only main has does not count" "$(scope_since moved-main)" "app|"

  # The same through the real entrypoint, with one stub member of each kind and a stub
  # self-test (the real one would start itself again).
  local since_copy="$tmp/since-runner.sh"
  {
    sed '/^main "\$@"$/d' "$0"
    printf '%s\n' 'MEMBERS=("a|bash|build-check|app" "t|bash|build-check|tool")'
    printf '%s\n' 'member_a() { echo "ran a"; }' 'member_t() { echo "ran t"; }'
    printf '%s\n' 'self_test() { echo "ran self-test"; return "${SELF_TEST_RC:-0}"; }' 'main "$@"'
  } > "$since_copy"
  ran() { printf '%s\n' "$1" | grep '^ran ' | cut -d' ' -f2 | tr '\n' ' '; }
  back; put Sources/A.swift edit
  out="$("$BASH" "$since_copy" --tree "$g" --changed-since base 2>&1)"; rc=$?
  check "an app-only run leaves out the tool member and names it" "$rc|$(ran "$out")|$(printf '%s\n' "$out" | head -1)|$(printf '%s\n' "$out" | tail -1)" \
    "0|a |==> fast-checks: app-only change; not run here, because they test only our own scripts: t|==> fast-checks: 1 members, 0 failed, 0 skipped"
  out="$("$BASH" "$since_copy" --tree "$g" 2>&1)"; rc=$?
  check "the same tree without --changed-since runs every member" "$rc|$(ran "$out")" "0|a t "
  put scripts/tool.sh edit
  out="$("$BASH" "$since_copy" --tree "$g" --changed-since base 2>&1)"; rc=$?
  check "a script change runs the self-test and then every member" "$rc|$(ran "$out")|$(printf '%s\n' "$out" | head -1)" \
    "0|self-test a t |==> fast-checks: the whole list runs (scripts/tool.sh is not app content)"
  out="$(SELF_TEST_RC=1 "$BASH" "$since_copy" --tree "$g" --changed-since base 2>&1)"; rc=$?
  check "a failing self-test stops the run before any member" "$rc|$(ran "$out")|$(printf '%s\n' "$out" | tail -1)" \
    "1|self-test |==> fast-checks: FAIL (the runner's own --self-test exited 1)"
  out="$("$BASH" "$since_copy" --changed-since 2>&1)"; rc=$?
  check "--changed-since with no commit is a usage error" "$rc|$out" "2|fast-checks: --changed-since needs a commit"

  MEMBERS=("${saved_members[@]}")
  rm -rf "$tmp"
  echo "self-test: $cases cases, $fails failure(s)"
  [ "$fails" -eq 0 ]
}

main() {
  local mode=run ci=0 tree="$DEFAULT_TREE" since=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --ci) ci=1 ;;
      --tree) [ $# -ge 2 ] || { echo "fast-checks: --tree needs a directory" >&2; exit 2; }; tree="$2"; shift ;;
      --changed-since) [ $# -ge 2 ] && [ -n "$2" ] || { echo "fast-checks: --changed-since needs a commit" >&2; exit 2; }; since="$2"; shift ;;
      --list) mode=list ;;
      --self-test) mode=self-test ;;
      *) echo "fast-checks: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
  done
  case "$mode" in
    self-test) self_test ;;
    list) selected_members "$ci" | cut -d'|' -f1 ;;
    run)
      [ -n "$tree" ] && [ -d "$tree" ] || { echo "fast-checks: no such tree: '${tree}' (could not resolve this checkout?)" >&2; exit 2; }
      # Kept in this process only: a member that runs this script must not write the caller's file.
      FAILED_NAMES_FILE="${EW_FAILED_CHECKS_FILE:-}"
      unset EW_FAILED_CHECKS_FILE
      if [ -n "$since" ]; then run_since "$ci" "$tree" "$since"; else run_all "$ci" "$tree"; fi
      ;;
  esac
}

main "$@"
