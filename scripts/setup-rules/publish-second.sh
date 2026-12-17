#!/bin/bash
# Prepare the second Setup rules file for the website (#5414). Run ONLY after the app release
# that bundles `setup-rules-2.json` is public (plan section 10 item 8): apps before it read
# `setup-rules.json`, which this script never touches.
#
#   scripts/setup-rules/publish-second.sh
#
# Copies the bundled file to website/public/setup-rules-2.json, signs it with the production key
# through get-key (the key never touches disk), then checks the signature with the key the app
# pins, that the copy is byte-identical to the bundled file, and that the first file still has
# the bytes old apps verify. It writes two files and publishes nothing: the website pull request
# that adds them is the publication. Exit 0 only when every check passes.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUNDLED="$ROOT/Sources/EnviousWisprServices/Resources/setup-rules-2.json"
WEB="$ROOT/website/public/setup-rules-2.json"
FIRST="$ROOT/website/public/setup-rules.json"
FIRST_SHA256="926cccedb5defff5b718a07e64f55e44e1a5a7b2bb9f3f915d78e088867d0186"
STORE="$ROOT/Sources/EnviousWisprServices/Setup/SetupRulesStore.swift"
SIGN="$ROOT/scripts/setup-rules/sign.py"

# The app's pinned key, read from the source the app compiles (one owner, no second copy here).
KEY="$(sed -n 's/.*pinnedPublicKeyBase64 = "\([^"]*\)".*/\1/p' "$STORE")"
if [ -z "$KEY" ] || [ "$(printf '%s\n' "$KEY" | wc -l | tr -d ' ')" != "1" ]; then
  echo "publish-second: could not read exactly one pinned key from $STORE" >&2
  exit 1
fi

actual_first="$(shasum -a 256 "$FIRST" | cut -d' ' -f1)"
if [ "$actual_first" != "$FIRST_SHA256" ]; then
  echo "publish-second: $FIRST changed ($actual_first); old apps must keep the pinned bytes" >&2
  exit 1
fi

cp "$BUNDLED" "$WEB"
~/.claude/bin/get-key launch setup-rules-signing-key SETUP_RULES_SIGNING_KEY -- \
  python3 "$SIGN" sign "$WEB"
python3 "$SIGN" verify "$KEY" "$WEB"
python3 "$SIGN" same "$BUNDLED" "$WEB"
echo "publish-second: ready: $WEB and $WEB.sig (signed, verified with the pinned key, identical to the bundled file)"
