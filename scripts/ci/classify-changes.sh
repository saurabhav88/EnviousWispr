#!/usr/bin/env bash
# scripts/ci/classify-changes.sh
# Decide whether a PR needs a full Xcode build, for pr-check.yml's two build
# lanes (issue #1151, follow-up to #825 / PR #1150). Writes needs_build=<bool>
# to $GITHUB_OUTPUT and emits ==> / ::warning:: / ::error:: annotations.
#
# Usage:
#   classify-changes.sh <BASE_SHA> <HEAD_SHA>   default: three-dot (merge-base)
#                                               diff + #825 fail-safe, classify
#   classify-changes.sh --push-diff <BEFORE> <AFTER>
#                                               main push: two-dot before..after
#                                               diff + fail-safe, classify
#   classify-changes.sh --classify-only         classify a newline file list
#                                               read from stdin (no git)
#   classify-changes.sh --self-test             run the verdict matrix; exit
#                                               non-zero on any mismatch
#
# Classify contract (lifted VERBATIM from the pre-#1151 inline step):
#   - a change to pr-check.yml / cache-warm.yml self-forces a full build
#     (#3729: cache-warm.yml replaced main-post-merge.yml in this list)
#   - so do the help article and the help clip files a Swift test reads (see the
#     comment above the first build-forcing grep)
#   - any path outside (website/ docs/ .github/ .claude/ CLAUDE.md) forces a
#     full build
#   - otherwise content-only -> skip
#   Empty input -> true: the here-string feeds grep one blank line, which is
#   NOT excluded, so the verbatim classifier over-builds. Preserved as-is; an
#   empty three-dot diff (PR head is an ancestor of base) is rare and a safe
#   over-build.
set -euo pipefail

# classify: read a newline file list on stdin; write needs_build to
# $GITHUB_OUTPUT and echo a human-readable reason.
classify() {
  local changed website
  changed="$(cat)"

  # needs_website is emitted on EVERY path, including the fail-safe ones below.
  # A path that leaves it unset makes every heavy step in website-check skip
  # while the job still reports success — a silent pass, which is worse than a
  # failure because nothing looks wrong.
  # Self-force, mirroring the build lane above: a PR that only edits pr-check.yml
  # could otherwise break website-check and pass, because every website step
  # would skip and the job would still report success.
  #
  # THIS FILE is in the list for the same reason, and it is the easier one to
  # forget: the script deciding whether website validation runs is exactly the
  # script whose own breakage that validation would catch. Leaving it out meant
  # a PR editing only the classifier answered its own question with "no".
  #
  # #4353 D6: the cloud model list's offline check runs in website-check too, so its tool and
  # fixtures (scripts/cloud-models/) and the BUNDLED copy run it. The bundled copy is under
  # Sources/, which already forces the build, but the build does not compare it with the
  # website copy: only website-check's byte-equality step does, so a bundled-only edit must
  # reach website-check as well.
  if grep -qE '^(website/|\.github/workflows/pr-check\.yml$|scripts/ci/classify-changes\.sh$|scripts/ollama-library/|scripts/cloud-models/|Sources/EnviousWispr/Resources/cloud-models-v2\.json$)' <<<"$changed"; then
    website=true
  else
    website=false
  fi

  # `.github/actions/` is in the build self-force list for the SAME reason as
  # this script is in the website list above, and it was introduced by #1994:
  # the shared Xcode setup (toolchain, Tuist, DerivedData redirect, cache
  # restore, project generation) lives in a composite action that every macOS
  # lane calls. Everything under `.github/` is otherwise excluded from the build
  # decision two branches down, so without this line a change that rewrites the
  # entire build setup for both macOS jobs classifies as non-code and skips
  # every validation job — while the run still reports success. Measured, not
  # reasoned: before this line, `.github/actions/xcode-ci-setup/action.yml`
  # classified needs_build=false.
  #
  # Matched by DIRECTORY rather than by filename because the failure directions
  # are asymmetric: a needless full build costs CI minutes, whereas a skipped
  # one ships unvalidated build infrastructure. Any action added under that
  # directory is by construction used by a workflow here.
  #
  # A few help files are in the same list, each by exact path, because a Swift
  # test reads them. Everything under website/ is otherwise excluded from the
  # build decision below, so an edit to one of them alone classified as
  # needs_build=false and the test that guards it never ran:
  #   - website/src/content/help/spoken-punctuation-and-emoji.md (#2450):
  #     SpokenPunctuationHelpArticleParityTests compares its command tables
  #     with the rules the app really applies.
  #   - website/src/content/help/push-to-talk-mode.md and the two clip files
  #     website/public/help-media/push-to-talk-modes.mp4 and
  #     website/public/help-media/push-to-talk-modes-poster.jpg (#3703):
  #     RecordingModeHelpArticleParityTests reads the page the Recording mode
  #     "?" links to and the clip it declares.
  #   - website/public/ollama-library.json (#2778): OllamaLibraryFeedTests parses the
  #     committed file with the production parser, so a feed-only PR must run the Swift
  #     lane; a green build-check with Swift skipped is not parser evidence.
  #   - website/public/meet/talker-rules.json and website/scripts/talker-rules-fixtures.json
  #     (#4013): TalkerRulesTests decodes the hosted rules and the shared fixtures with the
  #     app's decoder, so a rules-only PR must run the Swift lane too.
  #   - workers/parakeet-mirror/expected-manifest.json: DeliveryManifestTests compares the
  #     retired v3 manifest against this exact Worker seed; other files under workers/ have
  #     no Swift build or test reader and run their Node tests unconditionally in Ubuntu
  #     `worker-tests`.
  # The match is the exact path, not the directory: every other help article or
  # non-manifest worker file stays out of the macOS Xcode build.
  if grep -qE '^(\.github/(workflows/(pr-check|cache-warm)\.yml$|actions/)|website/src/content/help/(spoken-punctuation-and-emoji|push-to-talk-mode)\.md$|website/public/help-media/push-to-talk-modes(-poster\.jpg|\.mp4)$|website/public/ollama-library\.json$|website/public/meet/talker-rules\.json$|website/scripts/talker-rules-fixtures\.json$|workers/parakeet-mirror/expected-manifest\.json$)' <<<"$changed"; then
    printf 'needs_build=true\n' >>"$GITHUB_OUTPUT"
    printf 'needs_website=%s\n' "$website" >>"$GITHUB_OUTPUT"
    echo "==> CI build workflow, composite action, help parity file, or Worker manifest seed changed — full Xcode build required (needs_website=$website)"
  # Content and non-Swift tooling that no app build or test reads skips the Xcode lanes
  # (founder 2026-10-08: content changes never pay for app tests; PR #3531, website + help +
  # README.md only, ran the 26-minute build because README.md was missing here). A path joins
  # this list only after checking Project.swift, Package.swift and Tests/ for a reader; a file
  # a test reads goes in the build-forcing list above instead. Checked 2026-10-08: README.md,
  # .mailmap and benchmark-results/ have no reader. The two README images are referenced only
  # there. Checked 2027-01-02: under workers/, only workers/parakeet-mirror/expected-manifest.json
  # has a Swift reader (DeliveryManifestTests); non-manifest workers/ edits run Ubuntu
  # worker-tests without a macOS build. Other assets stay build inputs (the release DMG
  # background and the app icon), LICENSE and THIRD-PARTY-NOTICES.txt (bundled by
  # Project.swift), reference/ (SettingsMapExportSyncTests).
  elif grep -qvE '^(website/|docs/|workers/|\.github/|\.claude/|CLAUDE\.md|README\.md$|assets/readme/(hero\.gif|icon\.svg)$|\.mailmap$|benchmark-results/)' <<<"$changed"; then
    printf 'needs_build=true\n' >>"$GITHUB_OUTPUT"
    printf 'needs_website=%s\n' "$website" >>"$GITHUB_OUTPUT"
    echo "==> Swift source changes detected — full Xcode build required (needs_website=$website)"
  else
    printf 'needs_build=false\n' >>"$GITHUB_OUTPUT"
    printf 'needs_website=%s\n' "$website" >>"$GITHUB_OUTPUT"
    echo "==> No Swift/build-workflow changes — skipping build (needs_website=$website)"
  fi
}

# detect: default mode. Acquire the PR's OWN changed files with a three-dot
# (merge-base) diff, carrying the #825 fail-safe, then classify.
detect() {
  local base="${1:-}" head="${2:-}"
  # Fail closed on an unknown event shape: an empty SHA must never let
  # "${head}^{commit}" silently resolve to the checked-out HEAD.
  if [ -z "$base" ] || [ -z "$head" ]; then
    echo "::error title=classify-changes::BASE_SHA or HEAD_SHA is empty (base='$base' head='$head') — refusing to classify an unknown event shape."
    exit 1
  fi
  echo "==> Detecting changed files (three-dot): base=$base head=$head"
  local rc=0 err_file changed
  err_file="${RUNNER_TEMP:-/tmp}/classify_diff_err.txt"
  # --no-renames: rename detection lists only the destination, so a move from
  # Sources/ into an allowlisted folder would hide the deleted source path.
  changed="$(git diff --no-renames --name-only "${base}...${head}" 2>"$err_file")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    # #825 fail-safe: this detector is a build-skipping optimization, not a
    # gate. A diff that cannot resolve base/head must not red the required
    # build-check before any build runs. Branch on the RETURN CODE, not the
    # stderr text (three-dot's "Invalid symmetric difference expression" and
    # two-dot's "bad object" are handled identically).
    echo "::warning title=classify-changes::git diff failed (base=$base head=$head) rc=$rc."
    echo "::warning::git stderr: $(cat "$err_file" 2>/dev/null || true)"
    echo "==> is_shallow=$(git rev-parse --is-shallow-repository 2>/dev/null || echo unknown)"
    if git cat-file -e "${head}^{commit}" 2>/dev/null; then
      # Checkout is valid (current head present); only the base could not be
      # resolved. Fall back to a FULL build of correct code.
      echo "==> head present — failing safe to a full build and a full website check"
      printf 'needs_build=true\n' >>"$GITHUB_OUTPUT"
      printf 'needs_website=true\n' >>"$GITHUB_OUTPUT"
    else
      # Merge ref is STALE (current head absent): the working tree is the WRONG
      # code. Fail loud (no needs_build written) rather than green a stale tree.
      echo "::error title=stale-merge-ref::HEAD_SHA $head is not in the checkout — refs/pull/<N>/merge is stale. Close and reopen the PR so GitHub recomputes it, then re-run."
      exit 1
    fi
  else
    echo "==> Changed files:"
    echo "$changed"
    classify <<<"$changed"
  fi
}

# push_diff: main-push mode. Acquire the push's changed files with a TWO-dot
# before..after diff (the whole range the push introduced, not just the last
# commit), then classify. Used by cache-warm.yml. before..after is correct
# for a push (HEAD~1 HEAD missed every commit but the last -> under-build on a
# multi-commit push).
push_diff() {
  local before="${1:-}" after="${2:-}"
  if [ -z "$before" ] || [ -z "$after" ]; then
    echo "::error title=classify-changes::BEFORE or AFTER is empty (before='$before' after='$after') — refusing to classify an unknown push event."
    exit 1
  fi
  echo "==> Detecting changed files (push before..after): before=$before after=$after"
  # All-zeroes BEFORE = a new ref / first push / branch create with no prior
  # tip to diff against -> fail safe to a full build.
  if grep -qE '^0+$' <<<"$before"; then  # no pipe into grep -q under pipefail (#4817)
    echo "==> before is all-zeroes (new ref) — failing safe to a full build"
    printf 'needs_build=true\n' >>"$GITHUB_OUTPUT"
    printf 'needs_website=true\n' >>"$GITHUB_OUTPUT"
    return 0
  fi
  local rc=0 err_file changed
  err_file="${RUNNER_TEMP:-/tmp}/classify_push_err.txt"
  # --no-renames: rename detection lists only the destination, so a move from
  # Sources/ into an allowlisted folder would hide the deleted source path.
  changed="$(git diff --no-renames --name-only "$before" "$after" 2>"$err_file")" || rc=$?
  if [ "$rc" -ne 0 ]; then
    # BEFORE unreachable (e.g. a multi-commit push deeper than the shallow
    # clone). Fail safe to a full build rather than under-classify. Keyed on the
    # return code, not stderr text.
    echo "::warning title=classify-changes::git diff failed (before=$before after=$after) rc=$rc — failing safe to a full build."
    echo "::warning::git stderr: $(cat "$err_file" 2>/dev/null || true)"
    echo "==> is_shallow=$(git rev-parse --is-shallow-repository 2>/dev/null || echo unknown)"
    printf 'needs_build=true\n' >>"$GITHUB_OUTPUT"
    printf 'needs_website=true\n' >>"$GITHUB_OUTPUT"
  else
    echo "==> Changed files:"
    echo "$changed"
    classify <<<"$changed"
  fi
}

# ---------------------------------------------------------------------------
# Self-test. Each case asserts $GITHUB_OUTPUT CONTENTS (not just exit code).
# ---------------------------------------------------------------------------
SELFTEST_FAILS=0

# _expect_classify <input> <expected:true|false> <label>
_expect_classify() {
  local input="$1" expected="$2" label="$3" expected_web="${4:-}"
  local out got got_web
  out="$(mktemp)"
  GITHUB_OUTPUT="$out"
  classify <<<"$input" >/dev/null
  got="$(grep -oE 'needs_build=(true|false)' "$out" | tail -n1 | cut -d= -f2 || true)"
  got_web="$(grep -oE 'needs_website=(true|false)' "$out" | tail -n1 | cut -d= -f2 || true)"
  rm -f "$out"
  local bad=0
  [ "$got" = "$expected" ] || bad=1
  # needs_website must be SET on every path, whether or not the row pins its
  # value: an unset flag makes website-check skip its work and report success.
  [ -n "$got_web" ] || bad=1
  [ -z "$expected_web" ] || [ "$got_web" = "$expected_web" ] || bad=1
  if [ "$bad" -eq 0 ]; then
    echo "ok   [$label] needs_build=$got needs_website=$got_web"
  else
    echo "FAIL [$label] expected needs_build=$expected needs_website=${expected_web:-<set>}; got needs_build='$got' needs_website='$got_web'"
    SELFTEST_FAILS=$((SELFTEST_FAILS + 1))
  fi
}

# _expect_detect <base> <head> <expected:true|false> <label>  (run in a repo)
_expect_detect() {
  local base="$1" head="$2" expected="$3" label="$4"
  local out got rc
  out="$(mktemp)"
  rc=0
  ( GITHUB_OUTPUT="$out"; detect "$base" "$head" >/dev/null 2>&1 ) || rc=$?
  got="$(grep -oE 'needs_build=(true|false)' "$out" | tail -n1 | cut -d= -f2 || true)"
  rm -f "$out"
  if [ "$got" = "$expected" ] && [ "$rc" -eq 0 ]; then
    echo "ok   [$label] needs_build=$expected rc=0"
  else
    echo "FAIL [$label] expected needs_build=$expected rc=0; got needs_build='$got' rc=$rc"
    SELFTEST_FAILS=$((SELFTEST_FAILS + 1))
  fi
}

# _expect_exit1 <base> <head> <label>  — expects non-zero exit AND no output
_expect_exit1() {
  local base="$1" head="$2" label="$3"
  local out lines rc
  out="$(mktemp)"
  rc=0
  ( GITHUB_OUTPUT="$out"; detect "$base" "$head" >/dev/null 2>&1 ) || rc=$?
  lines="$(grep -cE 'needs_build=' "$out" || true)"
  rm -f "$out"
  if [ "$rc" -ne 0 ] && [ "$lines" -eq 0 ]; then
    echo "ok   [$label] exit=$rc, no needs_build written"
  else
    echo "FAIL [$label] expected exit!=0 and no needs_build; got rc=$rc needs_build_lines=$lines"
    SELFTEST_FAILS=$((SELFTEST_FAILS + 1))
  fi
}

# _expect_push <before> <after> <expected:true|false> <label>  (run in a repo)
_expect_push() {
  local before="$1" after="$2" expected="$3" label="$4"
  local out got rc
  out="$(mktemp)"
  rc=0
  ( GITHUB_OUTPUT="$out"; push_diff "$before" "$after" >/dev/null 2>&1 ) || rc=$?
  got="$(grep -oE 'needs_build=(true|false)' "$out" | tail -n1 | cut -d= -f2 || true)"
  rm -f "$out"
  if [ "$got" = "$expected" ] && [ "$rc" -eq 0 ]; then
    echo "ok   [$label] needs_build=$expected rc=0"
  else
    echo "FAIL [$label] expected needs_build=$expected rc=0; got needs_build='$got' rc=$rc"
    SELFTEST_FAILS=$((SELFTEST_FAILS + 1))
  fi
}

# _expect_push_exit1 <before> <after> <label>  — expects non-zero exit, no output
_expect_push_exit1() {
  local before="$1" after="$2" label="$3"
  local out lines rc
  out="$(mktemp)"
  rc=0
  ( GITHUB_OUTPUT="$out"; push_diff "$before" "$after" >/dev/null 2>&1 ) || rc=$?
  lines="$(grep -cE 'needs_build=' "$out" || true)"
  rm -f "$out"
  if [ "$rc" -ne 0 ] && [ "$lines" -eq 0 ]; then
    echo "ok   [$label] exit=$rc, no needs_build written"
  else
    echo "FAIL [$label] expected exit!=0 and no needs_build; got rc=$rc needs_build_lines=$lines"
    SELFTEST_FAILS=$((SELFTEST_FAILS + 1))
  fi
}

self_test() {
  echo "== classify contract (--classify-only path) =="
  _expect_classify ".github/workflows/pr-check.yml" true "self-force pr-check" true
  _expect_classify "Sources/Foo.swift" true "swift source" false
  _expect_classify $'docs/x.md\nwebsite/y.astro' false "docs+website only" true
  # FLIPPED by #1994, deliberately, and worth reading before flipping it back.
  # This row asserted `false` because when it was written `.github/actions/`
  # held nothing that affected the build. The shared Xcode setup now lives
  # there as a composite action, so a change to that path rewrites how every
  # macOS job builds. The old expectation was correct for the
  # old world and became a silent hole in the new one: the classifier would
  # answer "non-code" about the build's own setup and every validation job
  # would skip while the run reported success.
  _expect_classify ".github/actions/foo/action.yml" true "composite action self-forces build" false
  _expect_classify ".github/actions/xcode-ci-setup/action.yml" true "the real composite action self-forces" false
  # Two-way control: the widening is scoped to `.github/actions/`, so the rest
  # of `.github/` must still be excluded. Without this pair, a regex that
  # accidentally matched all of `.github/` would pass the rows above.
  _expect_classify ".github/dependabot.yml" false "dependabot still excluded" false
  _expect_classify ".github/ISSUE_TEMPLATE/bug.md" false "issue templates still excluded" false
  _expect_classify ".github/workflows/release.yml" false "other workflows still excluded" false
  # #3729: the cache warmer builds what the PR gate builds, so a change to it alone
  # must warm (and its PR self-proof must build). Two-way: the retired post-merge
  # name and a near-miss spelling are ordinary excluded workflows now.
  _expect_classify ".github/workflows/cache-warm.yml" true "cache-warm self-forces build" false
  _expect_classify ".github/workflows/main-post-merge.yml" false "retired post-merge name no longer forces" false
  _expect_classify ".github/workflows/cache-warm.yaml" false "near-miss cache-warm spelling excluded" false
  # This file self-forces the website lane: it decides whether that lane runs,
  # so it must not be able to answer "no" about its own change. The row below
  # keeps the original coverage — an ORDINARY scripts/ path still builds
  # without dragging the website checks along.
  _expect_classify "scripts/ci/classify-changes.sh" true "classifier self-forces website" true
  _expect_classify "scripts/build-dev-app.sh" true "ordinary scripts path: build only" false
  _expect_classify ".gitignore" true "gitignore not excluded" false
  _expect_classify "" true "empty input -> over-build (verbatim quirk)" false
  _expect_classify $'docs/a.md\nSources/B.swift' true "mixed docs+swift" false
  _expect_classify "website/src/pages/help/index.astro" false "website only -> website check, no build" true
  _expect_classify $'website/a.astro\nSources/B.swift' true "website+swift -> both" true
  _expect_classify ".github/workflows/pr-check.yml" true "workflow only -> self-forces website too" true
  _expect_classify $'website/x.md\n.github/workflows/pr-check.yml' true "workflow+website -> both" true
  # #2450: the spoken-punctuation help article is read by a Swift parity test, so an article-only
  # change must build. Two-way controls: a near-miss filename and another help article stay
  # website-only, so the match is the exact path and not the help directory.
  _expect_classify "website/src/content/help/spoken-punctuation-and-emoji.md" true "parity article alone -> build and website" true
  _expect_classify $'docs/x.md\nwebsite/src/content/help/spoken-punctuation-and-emoji.md' true "parity article plus docs -> build and website" true
  _expect_classify "website/src/content/help/spoken-punctuation-and-emojis.md" false "near-miss article name -> website only" true
  _expect_classify "website/src/content/help/using-snippets.md" false "another help article -> website only" true
  # #3703: the Push to Talk page and its clip are read by RecordingModeHelpArticleParityTests. Each of
  # the three exact paths alone builds; so does each with another content file; a near-miss page name,
  # a later German clip and another file in the folder stay website-only.
  _expect_classify "website/src/content/help/push-to-talk-mode.md" true "ptt article alone -> build and website" true
  _expect_classify "website/public/help-media/push-to-talk-modes.mp4" true "ptt clip alone -> build and website" true
  _expect_classify "website/public/help-media/push-to-talk-modes-poster.jpg" true "ptt poster alone -> build and website" true
  _expect_classify $'docs/x.md\nwebsite/public/help-media/push-to-talk-modes.mp4' true "ptt clip plus docs -> build and website" true
  _expect_classify "website/src/content/help/push-to-talk-mode-2.md" false "near-miss ptt article name -> website only" true
  _expect_classify "website/public/help-media/push-to-talk-modes-de.mp4" false "later German clip -> website only" true
  _expect_classify "website/public/help-media/other-clip.mp4" false "another clip file -> website only" true
  # #2778: the Ollama library feed is read by a Swift parser test, so a feed-only change builds. Two-way
  # controls: a near-miss filename, a file beside it, and the feed plus docs.
  _expect_classify "website/public/ollama-library.json" true "ollama feed alone -> build and website" true
  _expect_classify $'docs/x.md\nwebsite/public/ollama-library.json' true "ollama feed plus docs -> build and website" true
  _expect_classify "website/public/ollama-library.json.bak" false "near-miss feed name -> website only" true
  _expect_classify "website/public/ollama-library-notes.json" false "another file beside the feed -> website only" true
  # #4013: the hosted talker rules and the shared fixtures are read by TalkerRulesTests.
  _expect_classify "website/public/meet/talker-rules.json" true "talker rules alone -> build and website" true
  _expect_classify "website/scripts/talker-rules-fixtures.json" true "talker rule fixtures -> build and website" true
  _expect_classify "website/public/meet/talker-rules.json.bak" false "near-miss rules name -> website only" true
  _expect_classify "website/scripts/check-talker-rules.mjs" false "website rules check -> website only" true
  # The feed tools run in the website-check job, so a change to them must run it too.
  _expect_classify "scripts/ollama-library/library.py" true "feed helpers run website validation" true
  _expect_classify "scripts/ollama-library/validate-feed.py" true "feed validator validates itself" true
  _expect_classify "scripts/ollama-library/name-fixtures.json" true "shared feed fixtures run both lanes" true
  _expect_classify "scripts/ollama-library-other/tool.py" true "near-miss tooling directory is not website" false
  # #4353 D6: the cloud model list. The website copy alone is website-only (its offline check and
  # the byte-equality step run there; a valid list change also edits the bundled copy, which
  # builds). The bundled copy, the validator and its fixtures run both lanes. Near misses do not
  # reach website-check.
  # #5393: the bundled copy is schema 2 (`cloud-models-v2.json`); the website keeps both files.
  _expect_classify "website/public/cloud-models.json" false "cloud list alone -> website check" true
  _expect_classify "website/public/cloud-models-v2.json" false "schema-2 list alone -> website check" true
  _expect_classify $'website/public/cloud-models-v2.json\nwebsite/public/cloud-models.json\nSources/EnviousWispr/Resources/cloud-models-v2.json' true "all three list files -> build and website" true
  _expect_classify "Sources/EnviousWispr/Resources/cloud-models-v2.json" true "bundled list alone -> build and website" true
  _expect_classify "scripts/cloud-models/validate-list.py" true "list validator validates itself" true
  _expect_classify "scripts/cloud-models/fixtures/invalid/not-json.json" true "shared list fixtures run both lanes" true
  _expect_classify "website/public/cloud-models.json.bak" false "near-miss list name -> website only" true
  _expect_classify "Sources/EnviousWispr/Resources/cloud-models-v2.json.bak" true "near-miss bundled name -> build only" false
  _expect_classify "Sources/EnviousWispr/Resources/other.json" true "another bundled resource -> build only" false
  _expect_classify "scripts/cloud-models-other/tool.py" true "near-miss list tooling directory is not website" false
  # 2026-10-08: content no app build or test reads skips the build. Two-way controls: the
  # same names elsewhere, a near-miss name, and the kept-out neighbours still build.
  _expect_classify $'README.md
website/src/content/help/using-snippets.md
website/src/pages/index.astro' false "PR #3531 shape: README + help + pages -> website only" true
  _expect_classify $'README.md\nassets/readme/hero.gif\nassets/readme/icon.svg' false "README and its images -> no build" false
  _expect_classify ".mailmap" false "mailmap alone -> no build" false
  _expect_classify "benchmark-results/eval/x.json" false "benchmark results -> no build" false
  _expect_classify "Sources/EnviousWispr/README.md" true "a README under Sources still builds" false
  _expect_classify "README.md.orig" true "near-miss root name still builds" false
  _expect_classify "assets/installer/EnviousWispr-DMG-Background@2x.png" true "assets feed the release build" false
  _expect_classify "THIRD-PARTY-NOTICES.txt" true "bundled notices still build" false
  _expect_classify "reference/settings-map.json" true "settings map is read by a test" false
  _expect_classify $'README.md
Sources/B.swift' true "README plus swift -> build" false
  # Non-manifest workers/ edits run Ubuntu worker-tests unconditionally and skip the macOS
  # build; only workers/parakeet-mirror/expected-manifest.json is read by DeliveryManifestTests.
  _expect_classify "workers/daily-report/src/index.js" false "non-manifest workers alone -> no build, no website" false
  _expect_classify $'workers/shared/download-intent.js\nworkers/parakeet-mirror/README.md' false "multiple non-manifest workers files -> no build, no website" false
  _expect_classify "workers/parakeet-mirror/expected-manifest.json" true "worker manifest seed alone -> build only" false
  _expect_classify $'workers/daily-report/src/index.js\nworkers/parakeet-mirror/expected-manifest.json' true "non-manifest worker plus manifest seed -> build only" false
  _expect_classify "workers/parakeet-mirror/expected-manifest.json.bak" false "near-miss manifest name -> no build" false
  _expect_classify $'workers/daily-report/src/index.js\nSources/B.swift' true "non-manifest workers plus swift -> build only" false
  _expect_classify "workers-other/src/index.js" true "near-miss workers-other prefix -> build" false

  echo "== three-dot diff + #825 fail-safe (temp repos) =="
  local sb orig head head2 maintip
  orig="$(pwd)"
  sb="$(mktemp -d)"
  cd "$sb"
  git init -q -b main
  git config user.email t@t.co
  git config user.name t
  mkdir -p docs
  echo v1 >app.swift
  echo d1 >docs/note.md
  git add -A
  git commit -qm base
  git switch -qc pr
  echo d2 >>docs/note.md
  git add -A
  git commit -qm "pr docs"
  head="$(git rev-parse HEAD)"
  git switch -q main
  echo v2 >>app.swift
  git add -A
  git commit -qm "main swift"
  maintip="$(git rev-parse main)"
  # base = current main tip (what GitHub sends), head = PR head: three-dot must
  # ignore main's post-branch app.swift and see only the PR's excluded docs/
  # change -> needs_build=false (the over-classification fix). Two-dot here
  # would also surface main's app.swift -> a wrong true.
  _expect_detect "$maintip" "$head" false "content-only behind moved main"
  git switch -q pr
  echo prswift >pr.swift
  git add -A
  git commit -qm "pr swift"
  head2="$(git rev-parse HEAD)"
  _expect_detect "$maintip" "$head2" true "swift change on PR side"
  # A move from app code into an allowlisted folder must still build: the
  # deleted source path has to stay visible to the classifier.
  git switch -qc pr-mv "$maintip"
  mkdir -p benchmark-results
  git mv app.swift benchmark-results/app.swift
  git commit -qm "pr move swift into benchmark-results"
  _expect_detect "$maintip" "$(git rev-parse HEAD)" true "source moved into benchmark-results -> build"
  git switch -q pr
  # unreachable base, head present -> fail-safe full build (#825).
  _expect_detect "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "$head2" true "unreachable base -> fail-safe full build"
  # absent head (stale merge ref) -> exit 1, no output.
  _expect_exit1 "$maintip" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "absent head -> stale-merge-ref exit 1"
  # empty SHA precondition -> exit 1.
  _expect_exit1 "" "$head2" "empty base -> exit 1"
  _expect_exit1 "$maintip" "" "empty head -> exit 1"

  echo "== push-diff before..after (main push) =="
  git switch -q main
  local pushbase pushhead sbase
  pushbase="$(git rev-parse HEAD)"
  echo morecode >more.swift
  git add -A
  git commit -qm "push c1 swift"
  echo notes >>docs/note.md
  git add -A
  git commit -qm "push c2 docs"
  pushhead="$(git rev-parse HEAD)"
  # Multi-commit push: an EARLIER commit is swift, the LAST is docs. before..after
  # surfaces BOTH -> true. HEAD~1 HEAD would have seen only the last (docs) -> a
  # wrong false. This is the under-build the push-diff mode fixes.
  _expect_push "$pushbase" "$pushhead" true "multi-commit push (swift then docs) -> true"
  sbase="$(git rev-parse HEAD)"
  echo more >>docs/note.md
  git add -A
  git commit -qm "push docs only"
  _expect_push "$sbase" "$(git rev-parse HEAD)" false "single content-only push -> false"
  sbase="$(git rev-parse HEAD)"
  mkdir -p benchmark-results
  git mv more.swift benchmark-results/more.swift
  git commit -qm "push move swift into benchmark-results"
  _expect_push "$sbase" "$(git rev-parse HEAD)" true "push: source moved into benchmark-results -> build"
  _expect_push "0000000000000000000000000000000000000000" "$pushhead" true "all-zeroes before -> full build"
  _expect_push "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "$pushhead" true "unreachable before -> fail-safe full build"
  _expect_push_exit1 "" "$pushhead" "empty before -> exit 1"

  cd "$orig"
  rm -rf "$sb"

  if [ "$SELFTEST_FAILS" -eq 0 ]; then
    echo "== classify-changes self-test PASS =="
  else
    echo "== classify-changes self-test FAIL ($SELFTEST_FAILS) =="
    return 1
  fi
}

main() {
  case "${1:-}" in
    --classify-only) classify ;;
    --push-diff) push_diff "${2:-}" "${3:-}" ;;
    --self-test) self_test ;;
    *) detect "${1:-}" "${2:-}" ;;
  esac
}

main "$@"
