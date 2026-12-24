#!/usr/bin/env bash
# scripts/lib/pinned-xcode-test.sh: self-test for scripts/lib/pinned-xcode.sh, on a private home
# folder, a private pin file and a fake xcodebuild. Run: bash scripts/lib/pinned-xcode-test.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/ew-pinned-xcode.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/lib" "$TMP/bin"
cp "$HERE/pinned-xcode.sh" "$TMP/lib/"
printf '%s\n' '#!/bin/sh' '[ -n "$FAKE_SELECTED" ] || exit 1' 'echo "Xcode 1.0"; echo "Build version $FAKE_SELECTED"' > "$TMP/bin/xcodebuild"
chmod +x "$TMP/bin/xcodebuild"

pin() { printf 'PINNED_XCODE_BUILD = "%s"  # note\n' "$1" > "$TMP/lib/l10n-catalog-sync.sh"; }
xcode() {  # $1 = home, $2 = app name, $3 = build
  local app="$TMP/$1/Developer/Toolchains.noindex/$2"
  mkdir -p "$app/Contents/Developer"
  python3 -c 'import plistlib, sys; plistlib.dump({"ProductBuildVersion": sys.argv[2]}, open(sys.argv[1], "wb"))' \
    "$app/Contents/version.plist" "$3"
}
# The caller's own shell options, because every caller runs under them.
chosen() {  # $1 = home, $2 = selected build, then NAME=value settings; prints DEVELOPER_DIR
  local home="$1" selected="$2"; shift 2
  env -u CI -u DEVELOPER_DIR HOME="$TMP/$home" FAKE_SELECTED="$selected" PATH="$TMP/bin:$PATH" "$@" \
    bash -c 'set -euo pipefail; . "$1"; ew_use_pinned_xcode; echo "${DEVELOPER_DIR:-none}"' _ "$TMP/lib/pinned-xcode.sh" 2> "$TMP/err"
}
FAILED=0
check() {  # $1 = label, $2 = got, $3 = want
  if [ "$2" = "$3" ]; then echo "ok: $1"; else echo "FAIL: $1: got '$2', want '$3'"; FAILED=1; fi
}

pin 27B52
xcode both Xcode-new.app 27C47
xcode both Xcode-old.app 27B52
xcode other Xcode-new.app 27C47
mkdir -p "$TMP/empty"
PINNED="$TMP/both/Developer/Toolchains.noindex/Xcode-old.app/Contents/Developer"

check "another selected Xcode: the pinned copy is used" "$(chosen both 27C47)" "$PINNED"
check "no usable selected Xcode: the pinned copy is used" "$(chosen both '')" "$PINNED"
check "the pinned Xcode is already selected: no change" "$(chosen both 27B52)" none
check "an explicit DEVELOPER_DIR stays" "$(chosen both 27C47 DEVELOPER_DIR=/mine)" /mine
check "CI is left alone" "$(chosen both 27C47 CI=true)" none
check "only other builds in the folder: no change" "$(chosen other 27C47)" none
check "and it says so" "$(grep -c 'WARNING: this Mac selects 27C47' "$TMP/err")" 1
check "no folder: no change" "$(chosen empty 27C47)" none
pin 27C47
check "the pin decides, not the name" "$(chosen both 27B52)" "$TMP/both/Developer/Toolchains.noindex/Xcode-new.app/Contents/Developer"
: > "$TMP/lib/l10n-catalog-sync.sh"
check "an unreadable pin: no change" "$(chosen both 27C47)" none
check "the real pin can be read" "$(sed -n 's/^PINNED_XCODE_BUILD = "\([0-9A-Za-z]*\)".*/\1/p' "$HERE/l10n-catalog-sync.sh" | grep -c .)" 1
[ "$FAILED" = 0 ] && echo "pinned-xcode self-test: PASS"
exit "$FAILED"
