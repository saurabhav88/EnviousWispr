#!/usr/bin/env bash
# scripts/lib/pinned-xcode.sh: build and test with the pinned Xcode, whatever Xcode this Mac
# has selected.
#
# The App Store can update the selected Xcode by itself. A run on another build is refused by
# the backup Macs (mac_hosts.py compares builds), so it waits for this Mac's one test slot.
#
# Sourced: ew_use_pinned_xcode exports DEVELOPER_DIR for the caller. It changes nothing in CI
# (the workflow selects Xcode), when DEVELOPER_DIR is already set, or when the selected Xcode is
# the pinned one. It never fails the caller. The pin is PINNED_XCODE_BUILD in l10n-catalog-sync.sh.

ew_use_pinned_xcode() {
  local lib pin current app build store="$HOME/Developer/Toolchains.noindex"
  [ -z "${CI:-}" ] && [ -z "${DEVELOPER_DIR:-}" ] || return 0
  lib="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  pin="$(sed -n 's/^PINNED_XCODE_BUILD = "\([0-9A-Za-z]*\)".*/\1/p' "$lib/l10n-catalog-sync.sh" 2>/dev/null)" || pin=""
  if [ -z "$pin" ]; then
    echo "==> Xcode: could not read PINNED_XCODE_BUILD from $lib/l10n-catalog-sync.sh; using the selected Xcode" >&2
    return 0
  fi
  current="$(xcodebuild -version 2>/dev/null | sed -n 's/^Build version //p')" || current=""
  [ "$current" != "$pin" ] || return 0
  for app in "$store"/Xcode*.app; do
    build="$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb"))["ProductBuildVersion"])' \
      "$app/Contents/version.plist" 2>/dev/null)" || build=""
    if [ "$build" = "$pin" ] && [ -d "$app/Contents/Developer" ]; then
      export DEVELOPER_DIR="$app/Contents/Developer"
      echo "==> Xcode: using the pinned $pin at $app (this Mac selects ${current:-none})" >&2
      return 0
    fi
  done
  echo "==> Xcode: WARNING: this Mac selects ${current:-none} and $store has no pinned $pin; backup Macs refuse this run" >&2
}
