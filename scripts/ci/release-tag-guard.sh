#!/usr/bin/env bash
# #3729 (founder Option A, 2026-10-16): merging the release PR is the "go". This script is
# the whole decision and action for .github/workflows/release-tag.yml.
#
#   release-tag-guard.sh resolve (PULLS_FILE, SHA, BASE_REPO; prints release=true|false and the
#                                 PR fields below as KEY=VALUE lines for $GITHUB_OUTPUT)
#   release-tag-guard.sh check   (env below; prints version=<V> for $GITHUB_OUTPUT)
#   release-tag-guard.sh tag     (env below; creates and pushes the annotated tag)
#   release-tag-guard.sh --self-test
#
# Env (event data arrives as environment, never interpolated into shell text):
#   PR_MERGED      "true" for a merged PR
#   HEAD_REPO      head repository full name; must equal BASE_REPO (no forks)
#   BASE_REPO      this repository
#   BASE_REF       must be "main"
#   HEAD_REF       must be release/vMAJOR.MINOR.PATCH (anchored)
#   MERGE_SHA      the recorded merge commit; the tag points here, never at current main
#   REPO_DIR       a checkout that contains MERGE_SHA (default .)
#   REMOTE         push remote for `tag` (default origin)
#
# resolve (#5333): the workflow runs on every push to main, because GitHub blocks
# pull_request_target on public repositories by default since 2026-12-02. PULLS_FILE holds the
# JSON of GET repos/{BASE_REPO}/commits/{SHA}/pulls. resolve keeps the PRs merged into main whose
# merge_commit_sha is SHA: none, one whose head branch is not release/v*, or one from another
# repository (a fork) prints release=false (an ordinary merge or a direct push; nothing to tag).
# Two or more fail. Otherwise it prints
# release=true and pr_merged, head_repo, base_ref, head_ref, merge_sha for check and tag, which
# re-check every field.
#
# check requires, AT MERGE_SHA: both Info.plist versions and currentContentVersion equal
# the branch version, .github/release-notes/v<V>.md filled in, and v<V>.probes valid
# (scripts/ci/check-release-probes.sh). tag: if v<V> exists on the remote and peels to
# MERGE_SHA, succeed without change (a rerun); if it points elsewhere, fail; otherwise
# create an annotated tag at MERGE_SHA and push only that tag, never with force.
#
# #5506: GitHub refused the bot's v2.6.4 tag push with a 403 once (run 50580485884), 0.4 s after
# the token was minted; the same bot pushed to main 16 minutes later. Cause not established.
# tag therefore first asks the remote whether the token may write (a --dry-run push of a probe
# ref; nothing is written), and retries that check and the real push a bounded number of times,
# printing every answer. The check only reports (a warning when every try is refused); the real
# push decides. RETRY_TRIES (default 4) and RETRY_WAIT_SECS (default 5, multiplied by the attempt
# number) are unmeasured bounds, not tuned values. On a rerun for an existing tag the check still
# runs, so a workflow_dispatch on main shows whether the token works. A tag whose push fails on
# every try is deleted from the local checkout again.
set -uo pipefail

SKELETON_MARK='<!-- release-notes: skeleton, replace before prepare -->'
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

fail() { echo "::error::release-tag: $*"; return 1; }

guard_check() {
  local dir="${REPO_DIR:-.}" version
  [ "${PR_MERGED:-}" = "true" ] || { fail "PR was not merged"; return 1; }
  [ -n "${HEAD_REPO:-}" ] && [ "${HEAD_REPO}" = "${BASE_REPO:-}" ] \
    || { fail "head repository '${HEAD_REPO:-}' is not this repository '${BASE_REPO:-}'"; return 1; }
  [ "${BASE_REF:-}" = "main" ] || { fail "base branch is '${BASE_REF:-}', not main"; return 1; }
  if [[ "${HEAD_REF:-}" =~ ^release/v((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$ ]]; then
    version="${BASH_REMATCH[1]}"
  else
    fail "branch '${HEAD_REF:-}' is not release/vMAJOR.MINOR.PATCH"; return 1
  fi
  [[ "${MERGE_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || { fail "merge commit '${MERGE_SHA:-}' is not a full SHA"; return 1; }
  git -C "$dir" cat-file -e "${MERGE_SHA}^{commit}" 2>/dev/null || { fail "merge commit $MERGE_SHA is not in the checkout"; return 1; }
  local tmp plist short build content
  tmp="$(mktemp -d)"
  plist="$tmp/Info.plist"
  git -C "$dir" show "$MERGE_SHA:Sources/EnviousWispr/Resources/Info.plist" > "$plist" 2>/dev/null \
    || { rm -rf "$tmp"; fail "no Info.plist at $MERGE_SHA"; return 1; }
  short="$(plist_value "$plist" CFBundleShortVersionString)"
  build="$(plist_value "$plist" CFBundleVersion)"
  content="$(git -C "$dir" show "$MERGE_SHA:Sources/EnviousWisprCore/WhatsNewConstants.swift" 2>/dev/null \
    | sed -n 's/.*currentContentVersion = "\([0-9.]*\)".*/\1/p')"
  if [ "$short" != "$version" ] || [ "$build" != "$version" ] || [ "$content" != "$version" ]; then
    rm -rf "$tmp"
    fail "versions at $MERGE_SHA disagree with $HEAD_REF: CFBundleShortVersionString=$short CFBundleVersion=$build currentContentVersion=$content"
    return 1
  fi
  if ! git -C "$dir" show "$MERGE_SHA:.github/release-notes/v$version.md" > "$tmp/notes.md" 2>/dev/null \
     || [ ! -s "$tmp/notes.md" ] || grep -qF "$SKELETON_MARK" "$tmp/notes.md"; then
    rm -rf "$tmp"; fail "no filled-in .github/release-notes/v$version.md at $MERGE_SHA"; return 1
  fi
  if ! git -C "$dir" show "$MERGE_SHA:.github/release-notes/v$version.probes" > "$tmp/probes" 2>/dev/null \
     || ! bash "$HERE/check-release-probes.sh" --manifest "$tmp/probes"; then
    rm -rf "$tmp"; fail "no valid .github/release-notes/v$version.probes at $MERGE_SHA"; return 1
  fi
  rm -rf "$tmp"
  echo "version=$version"
}

guard_resolve() {
  [[ "${SHA:-}" =~ ^[0-9a-f]{40}$ ]] || { fail "commit '${SHA:-}' is not a full SHA"; return 1; }
  [ -n "${BASE_REPO:-}" ] || { fail "BASE_REPO is not set"; return 1; }
  [ -r "${PULLS_FILE:-}" ] || { fail "PULLS_FILE '${PULLS_FILE:-}' is not readable"; return 1; }
  python3 - "$PULLS_FILE" "$SHA" "$BASE_REPO" <<'RESOLVE'
import json, re, sys
path, sha, base_repo = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(path, encoding="utf-8") as f:
        pulls = json.load(f)
    if not isinstance(pulls, list):
        raise ValueError("not a JSON list")
    merged = [p for p in pulls
              if p.get("merged_at") and p.get("merge_commit_sha") == sha
              and (p.get("base") or {}).get("ref") == "main"]
    if len(merged) > 1:
        raise ValueError(f"{len(merged)} merged PRs claim commit {sha}")
    if (not merged or not str(merged[0]["head"]["ref"]).startswith("release/v")
            or ((merged[0]["head"].get("repo") or {}).get("full_name") or "") != base_repo):
        print("release=false")
        sys.exit(0)
    p = merged[0]
    fields = {
        "pr_merged": "true",
        "head_repo": (p["head"].get("repo") or {}).get("full_name") or "",
        "base_ref": p["base"]["ref"],
        "head_ref": p["head"]["ref"],
        "merge_sha": p["merge_commit_sha"],
    }
    for k, v in fields.items():
        if not re.fullmatch(r"[A-Za-z0-9._/-]*", str(v)):
            raise ValueError(f"unexpected characters in {k}")
except SystemExit:
    raise
except Exception as e:  # unreadable, wrong shape or ambiguous: refuse, never guess
    print(f"::error::release-tag: cannot resolve the release PR: {e}")
    sys.exit(1)
print("release=true")
for k, v in fields.items():
    print(f"{k}={v}")
RESOLVE
}

# Reads one string key from an XML plist without macOS tools (the job runs on ubuntu).
plist_value() {
  python3 - "$1" "$2" <<'PY'
import plistlib, sys
with open(sys.argv[1], "rb") as f:
    print(plistlib.load(f).get(sys.argv[2], ""))
PY
}

# label, command...: runs the command up to RETRY_TRIES times and prints each answer.
with_retry() {
  local label="$1" tries="${RETRY_TRIES:-4}" wait="${RETRY_WAIT_SECS:-5}" n=1
  shift
  [[ "$tries" =~ ^[1-9][0-9]?$ ]] || tries=4
  [[ "$wait" =~ ^[0-9]{1,2}$ ]] || wait=5
  while :; do
    if "$@"; then echo "==> $label: ok (attempt $n of $tries)"; return 0; fi
    echo "==> $label: refused (attempt $n of $tries)"
    [ "$n" -lt "$tries" ] || return 1
    sleep $((wait * n))
    n=$((n + 1))
  done
}

guard_tag() {
  local dir="${REPO_DIR:-.}" remote="${REMOTE:-origin}" out version tag existing
  out="$(guard_check)" || return 1
  version="${out#version=}"
  tag="v$version"
  with_retry "write access check" \
    git -C "$dir" push --dry-run "$remote" "$MERGE_SHA:refs/tags/release-tag-write-probe" \
    || echo "::warning::release-tag: the write access check was refused on every try (#5506)"
  existing="$(git -C "$dir" ls-remote "$remote" "refs/tags/$tag^{}" "refs/tags/$tag" 2>/dev/null)" \
    || { fail "could not read tags from $remote"; return 1; }
  if [ -n "$existing" ]; then
    local peeled
    peeled="$(printf '%s\n' "$existing" | awk -v t="refs/tags/$tag^{}" '$2==t {print $1}')"
    [ -n "$peeled" ] || peeled="$(printf '%s\n' "$existing" | awk -v t="refs/tags/$tag" '$2==t {print $1}')"
    if [ "$peeled" = "$MERGE_SHA" ]; then
      echo "==> $tag already exists at $MERGE_SHA; nothing to do"
      echo "version=$version"
      return 0
    fi
    fail "$tag already exists at $peeled, not at the merge commit $MERGE_SHA; not moving it"
    return 1
  fi
  git -C "$dir" -c user.name="enviouswispr-release-bot" -c user.email="release-bot@users.noreply.github.com" \
    tag -a "$tag" "$MERGE_SHA" -m "$tag: release PR merged (${HEAD_REF})" || { fail "could not create $tag"; return 1; }
  with_retry "push $tag" git -C "$dir" push "$remote" "refs/tags/$tag" \
    || { git -C "$dir" tag -d "$tag" >/dev/null 2>&1; fail "could not push $tag"; return 1; }
  echo "==> Tagged $tag at $MERGE_SHA"
  echo "version=$version"
}

# shellcheck disable=SC2163,SC2015,SC2016 # self-test: exports caller-supplied NAME=VALUE pairs; echo-only && || reporting; literal needles; literal hook text
self_test() {
  local tmp fails=0
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' RETURN
  local origin="$tmp/origin.git" repo="$tmp/repo"
  git init -q --bare "$origin"
  git init -q -b main "$repo"
  git -C "$repo" config user.name t; git -C "$repo" config user.email t@t
  mkdir -p "$repo/Sources/EnviousWispr/Resources" "$repo/Sources/EnviousWisprCore" "$repo/.github/release-notes"
  write_release() { # version, notes-mode (ok|skeleton|missing), probes-mode (ok|bad|missing)
    python3 - "$repo/Sources/EnviousWispr/Resources/Info.plist" "$1" <<'PY'
import plistlib, sys
with open(sys.argv[1], "wb") as f:
    plistlib.dump({"CFBundleShortVersionString": sys.argv[2], "CFBundleVersion": sys.argv[2]}, f)
PY
    printf 'enum W {\n  public static let currentContentVersion = "%s"\n}\n' "$1" > "$repo/Sources/EnviousWisprCore/WhatsNewConstants.swift"
    rm -f "$repo/.github/release-notes/"*
    case "$2" in ok) printf '## Notes\n- real\n' > "$repo/.github/release-notes/v$1.md" ;;
      skeleton) printf '%s\n' "$SKELETON_MARK" > "$repo/.github/release-notes/v$1.md" ;; esac
    case "$3" in ok) printf 'Keep dictations out of clipboard history apps\n' > "$repo/.github/release-notes/v$1.probes" ;;
      bad) printf 'short\n' > "$repo/.github/release-notes/v$1.probes" ;; esac
    git -C "$repo" add -A >/dev/null; git -C "$repo" commit -q -m "release $1"
    git -C "$repo" rev-parse HEAD
  }
  local good
  good="$(write_release 1.2.3 ok ok)"
  git -C "$repo" push -q "$origin" main
  run() { # name, want-rc, subcommand, env assignments...
    local name="$1" want="$2" sub="$3"; shift 3
    (export PR_MERGED=true HEAD_REPO=o/r BASE_REPO=o/r BASE_REF=main HEAD_REF=release/v1.2.3 \
       MERGE_SHA="$good" REPO_DIR="$repo" REMOTE="$origin" RETRY_WAIT_SECS=0; export "$@"; "guard_$sub") >"$tmp/log" 2>&1
    local got=$?
    if [ "$got" -eq "$want" ]; then echo "ok   $name"; else echo "FAIL $name (rc $got, want $want)"; sed 's/^/     /' "$tmp/log"; fails=$((fails + 1)); fi
  }
  run "good merge passes" 0 check PR_MERGED=true
  grep -q "version=1.2.3" "$tmp/log" && echo "ok   prints the version" || { echo "FAIL prints the version"; fails=$((fails + 1)); }
  run "closed without merge refused" 1 check PR_MERGED=false
  run "fork refused" 1 check HEAD_REPO=fork/r
  run "base not main refused" 1 check BASE_REF=dev
  run "branch with suffix refused" 1 check HEAD_REF=release/v1.2.3-rc1
  run "branch with v prefix missing refused" 1 check HEAD_REF=release/1.2.3
  run "feature branch refused" 1 check HEAD_REF=feat/x
  run "short SHA refused" 1 check MERGE_SHA=abc123
  run "branch version differs from plist refused" 1 check HEAD_REF=release/v1.2.4
  local skel badprobe noprobe
  skel="$(write_release 1.2.3 skeleton ok)"
  run "skeleton notes refused" 1 check MERGE_SHA="$skel"
  badprobe="$(write_release 1.2.3 ok bad)"
  run "invalid probes refused" 1 check MERGE_SHA="$badprobe"
  noprobe="$(write_release 1.2.3 ok missing)"
  run "missing probes refused" 1 check MERGE_SHA="$noprobe"
  pulls() { # writes a one-PR commits/{sha}/pulls reply: head-ref, merge-sha, merged(true|false), head-repo
    python3 - "$tmp/pulls.json" "$@" <<'PULLS'
import json, sys
out, ref, sha, merged, repo = sys.argv[1:6]
json.dump([{"number": 1, "merged_at": "2026-12-12T00:00:00Z" if merged == "true" else None,
            "merge_commit_sha": sha, "base": {"ref": "main"},
            "head": {"ref": ref, "repo": {"full_name": repo}}}], open(out, "w"))
PULLS
  }
  resolve() { # name, want-rc, want-line
    local name="$1" want="$2" line="$3"
    (export SHA="$good" BASE_REPO=o/r PULLS_FILE="$tmp/pulls.json"; guard_resolve) >"$tmp/log" 2>&1
    local got=$?
    if [ "$got" -eq "$want" ] && { [ -z "$line" ] || grep -qx "$line" "$tmp/log"; }; then echo "ok   $name"
    else echo "FAIL $name (rc $got, want $want, line '$line')"; sed 's/^/     /' "$tmp/log"; fails=$((fails + 1)); fi
  }
  pulls release/v1.2.3 "$good" true o/r
  resolve "resolve: merged release PR is a release" 0 "release=true"
  grep -qx "head_ref=release/v1.2.3" "$tmp/log" && grep -qx "merge_sha=$good" "$tmp/log" && grep -qx "head_repo=o/r" "$tmp/log" \
    && echo "ok   resolve: prints the PR fields" || { echo "FAIL resolve: prints the PR fields"; fails=$((fails + 1)); }
  pulls fix/x "$good" true o/r
  resolve "resolve: ordinary merge is not a release" 0 "release=false"
  pulls release/v1.2.3 "$good" false o/r
  resolve "resolve: unmerged PR is not a release" 0 "release=false"
  pulls release/v1.2.3 "$good" true fork/r
  resolve "resolve: fork PR is not a release" 0 "release=false"
  pulls release/v1.2.3 "$skel" true o/r
  resolve "resolve: PR merged as another commit is not a release" 0 "release=false"
  printf '[]' > "$tmp/pulls.json"
  resolve "resolve: direct push is not a release" 0 "release=false"
  python3 -c 'import json,sys; p={"merged_at":"x","merge_commit_sha":sys.argv[2],"base":{"ref":"main"},"head":{"ref":"release/v1.2.3","repo":{"full_name":"o/r"}}}; json.dump([p,p],open(sys.argv[1],"w"))' "$tmp/pulls.json" "$good"
  resolve "resolve: two PRs for one commit refused" 1 ""
  printf '{"message":"Not Found"}' > "$tmp/pulls.json"
  resolve "resolve: error reply refused" 1 ""
  pulls 'release/v1.2.3;x' "$good" true o/r
  resolve "resolve: odd characters refused" 1 ""
  # #5506: a remote that can be read but refuses every write (its push URL does not exist).
  git -C "$repo" remote add readonly "$origin"; git -C "$repo" config remote.readonly.pushurl "$tmp/missing.git"
  run "write refused on every try: nothing tagged" 1 tag REMOTE=readonly
  grep -q "write access check: refused (attempt 4 of 4)" "$tmp/log" && grep -q "push v1.2.3: refused (attempt 4 of 4)" "$tmp/log" \
    && [ -z "$(git -C "$repo" ls-remote "$origin" 'refs/tags/*')" ] && [ -z "$(git -C "$repo" tag -l)" ] \
    && echo "ok   refused write left no tag" || { echo "FAIL refused write left no tag"; fails=$((fails + 1)); }
  # #5506: the remote refuses the first two real pushes, then accepts.
  printf '#!/bin/sh\nn=$(($(cat "%s" 2>/dev/null || echo 0) + 1)); echo "$n" > "%s"; [ "$n" -gt 2 ]\n' \
    "$tmp/pushes" "$tmp/pushes" > "$origin/hooks/pre-receive"; chmod +x "$origin/hooks/pre-receive"
  run "tag created at the merge commit after two refused pushes" 0 tag
  grep -q "push v1.2.3: ok (attempt 3 of 4)" "$tmp/log" \
    && echo "ok   push retried until accepted" || { echo "FAIL push retried until accepted"; fails=$((fails + 1)); }
  local peeled
  peeled="$(git -C "$repo" ls-remote "$origin" 'refs/tags/v1.2.3^{}' | awk '{print $1}')"
  [ "$peeled" = "$good" ] && echo "ok   pushed tag peels to the merge commit" || { echo "FAIL pushed tag peels to the merge commit ($peeled)"; fails=$((fails + 1)); }
  [ "$(git -C "$repo" cat-file -t "$(git -C "$repo" rev-parse refs/tags/v1.2.3)")" = tag ] \
    && echo "ok   tag is annotated" || { echo "FAIL tag is annotated"; fails=$((fails + 1)); }
  run "rerun on the same commit succeeds without change" 0 tag
  run "rerun with write refused still succeeds" 0 tag REMOTE=readonly
  grep -q "^::warning::release-tag: the write access check was refused" "$tmp/log" \
    && echo "ok   rerun reports the refused write" || { echo "FAIL rerun reports the refused write"; fails=$((fails + 1)); }
  local other
  other="$(write_release 1.2.3 ok ok)"
  run "existing tag elsewhere refused, not moved" 1 tag MERGE_SHA="$other"
  [ "$(git -C "$repo" ls-remote "$origin" 'refs/tags/v1.2.3^{}' | awk '{print $1}')" = "$good" ] \
    && echo "ok   refused rerun left the tag alone" || { echo "FAIL refused rerun left the tag alone"; fails=$((fails + 1)); }
  echo "release-tag-guard self-test: failures=$fails"
  [ "$fails" -eq 0 ]
}

case "${1:-}" in
  resolve) guard_resolve ;;
  check) guard_check ;;
  tag) guard_tag ;;
  --self-test) self_test ;;
  *) echo "usage: release-tag-guard.sh resolve | check | tag | --self-test" >&2; exit 2 ;;
esac
