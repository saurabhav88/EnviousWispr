#!/usr/bin/env bash
set -euo pipefail

# build-release-dmg.sh — Xcode-engine release build + sign + DMG (#913 PR6).
#
# Replaces the SwiftPM scripts/build-dmg.sh. Proven end-to-end in PR5
# (/tmp/pr5/proof3-embed.sh) including the #922 provisioning-profile embed and
# founder live dictation UAT on both ASR backends.
#
# Pipeline:
#   tuist generate
#   -> xcodebuild archive (signing OFF; PostHog/Sentry/feed stamped via -xcconfig
#      at archive time, because Xcode processes Info.plist during the archive)
#   -> pull the fully-assembled .app out of the archive's Products/Applications
#   -> plutil-stamp the semver into the app Info.plist
#   -> manual inside-out codesign that EMBEDS the Developer ID provisioning
#      profile at Contents/embedded.provisionprofile BEFORE the main-app signature
#      seals it (Apple TN3125 — keychain-access-groups is a restricted entitlement
#      AMFI authorizes from the embedded profile at launch)
#   -> hardened signature + profile-authorization + secret-stamp verification
#   -> create-dmg
#
# Notarization, stapling, Sparkle appcast signing, and Sentry dSYM upload remain
# separate release.yml steps. Outputs:
#   build/EnviousWispr-<version>.dmg
#   build/EnviousWispr.app
#   build/dSYMs/  (with sentry-release-binding.json)
#
# Phases (#5569): release.yml runs each on its own machine, so no signing secret is
# ever on a machine that ran Tuist, SwiftPM or xcodebuild.
#   --phase build    [0/9]-[4d/9]: generate, archive unsigned, stamp, check, collect dSYMs.
#                    Needs mise + tuist. Needs no signing identity.
#   --phase sign     [5/9]-[8/9]: inside-out codesign, verify, Sentry binding. Needs
#                    build/EnviousWispr.app + build/dSYMs from the build phase and
#                    CODESIGN_IDENTITY (fails closed without it).
#   --phase package  [9/9]: branded DMG with the vendored create-dmg (Vendor/create-dmg).
#                    Needs no keychain.
#   --phase all      (default) build, sign (skipped when CODESIGN_IDENTITY is unset),
#                    package, on one machine, for local use.
#
# Usage: ./scripts/build-release-dmg.sh [--phase build|sign|package|all] <version>
# Env to sign: CODESIGN_IDENTITY  (unset => phase all assembles unsigned, skips signing)
# Secret env stamped into Info.plist at archive time: POSTHOG_API_KEY, SENTRY_DSN
# Optional env: SU_FEED_URL  (defaults to the production appcast feed)

PHASE="all"
if [[ "${1:-}" == "--phase" ]]; then
    PHASE="${2:?Usage: $0 [--phase build|sign|package|all] <version>}"
    shift 2
fi
case "$PHASE" in
    build|sign|package|all) ;;
    *) echo "::error::unknown phase '$PHASE' (build|sign|package|all)"; exit 2 ;;
esac
VERSION="${1:?Usage: $0 [--phase build|sign|package|all] <version>}"
PROJ_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJ_ROOT"
run_phase() { [[ "$PHASE" == "$1" || "$PHASE" == "all" ]]; }
# #5556: the small model for code names from the screen, with its own word pieces. It is quiet when it is
# missing. The build phase asks this of the built app, the package phase of the app in the DMG.
require_code_name_check() {
    local resources="$1" file
    if [[ ! -d "$resources/CodeNameCheck.mlmodelc" && ! -d "$resources/CodeNameCheck.mlpackage" ]]; then
        echo "::error::Code name model missing: neither CodeNameCheck.mlmodelc nor CodeNameCheck.mlpackage in $resources (#5556)"; exit 1
    fi
    for file in tokenizer.json tokenizer_config.json config.json; do
        if [[ ! -f "$resources/CodeNameCheckWords/$file" ]]; then
            echo "::error::Code name word pieces missing: CodeNameCheckWords/$file in $resources (#5556)"; exit 1
        fi
    done
    echo "    code name model present in $resources"
}
if [[ "$PHASE" == "sign" && -z "${CODESIGN_IDENTITY:-}" ]]; then
    echo "::error::--phase sign needs CODESIGN_IDENTITY (#5569: never a silent unsigned build)"
    exit 1
fi
# The exact source this build is (SOURCE.txt, Sentry binding). Every phase runs from a
# checkout of the same commit; sign and package also check the app's SOURCE.txt names it.
COMMIT="$(git -C "$PROJ_ROOT" rev-parse HEAD)"
CREATE_DMG="$PROJ_ROOT/Vendor/create-dmg/create-dmg"

TEAM_ID="9UT54V24XG"
KEYCHAIN_GROUP="9UT54V24XG.com.enviouswispr.app"
FEED_URL="${SU_FEED_URL:-https://enviouswispr.com/appcast.xml}"

WORKSPACE="EnviousWispr.xcworkspace"
SCHEME="EnviousWispr"
CONFIGURATION="Release"
DERIVED_DATA="$PROJ_ROOT/build/DerivedData"
ARCHIVE_PATH="$PROJ_ROOT/build/EnviousWispr.xcarchive"
SECRETS_XCCONFIG="$PROJ_ROOT/build/ReleaseSecrets.xcconfig"

APP_NAME="EnviousWispr.app"
BUNDLE="build/${APP_NAME}"   # relative — notarize/create-dmg run with cwd = repo root
ENTITLEMENTS="$PROJ_ROOT/Sources/EnviousWispr/Resources/EnviousWispr.entitlements"
PROFILE="$PROJ_ROOT/signing/EnviousWispr_DeveloperID.provisionprofile"
DECODE_HELPER="$BUNDLE/Contents/MacOS/envious-decode"   # build checks it, sign phase signs it
DECODE_HELPER_ID="com.enviouswispr.envious-decode"

# --- DMG install-window layout (single source of truth; #1486) ---------------
# Branded background + real Finder icons in two "landing box" zones. The @2x
# asset is 1200x800 px; it is re-tagged to 144 dpi at build time so Finder maps
# 1200 px -> 600 pt, filling a 600x400-pt window exactly (1:1 point mapping is
# how Finder draws a DMG background — it does NOT scale the picture to the
# window). Icon coordinates are POINTS in that 600x400 window and were pinned to
# the artwork's landing-box centers by real mounted-DMG UAT — the visual layout
# is authoritative, so do not "recenter" these from the raw box math.
DMG_BACKGROUND="$PROJ_ROOT/assets/installer/EnviousWispr-DMG-Background@2x.png"
DMG_BG_W=1200            # required background pixel width  (2x of window width)
DMG_BG_H=800             # required background pixel height (2x of window height)
DMG_WINDOW_W=600         # Finder window width  (points)
DMG_WINDOW_H=400         # Finder window height (points)
DMG_ICON_SIZE=100        # Finder icon size (points)
DMG_APP_X=131            # app icon center X    (left landing box)
DMG_APP_Y=258            # app icon center Y
DMG_APPLICATIONS_X=469   # Applications alias center X (right landing box)
DMG_APPLICATIONS_Y=258   # Applications alias center Y

if run_phase build; then
# ============================ BUILD PHASE =====================================
# Resolve mise. GitHub Action `run:` steps are non-interactive, so the `mise`
# shell function from ~/.zshrc is absent — use an absolute binary path.
MISE_BIN="$(command -v mise || true)"
[[ -z "$MISE_BIN" && -x "$HOME/.local/bin/mise" ]] && MISE_BIN="$HOME/.local/bin/mise"
[[ -z "$MISE_BIN" && -x /opt/homebrew/bin/mise ]] && MISE_BIN="/opt/homebrew/bin/mise"
if [[ -z "$MISE_BIN" ]]; then
    echo "::error::mise not found (need mise + tuist@4.195.11)"
    exit 1
fi
TUIST=("$MISE_BIN" x tuist@4.195.11 -- tuist)

echo "==> [0/9] Generate project + secret xcconfig (v${VERSION})"
"${TUIST[@]}" generate --no-open
test -d "$WORKSPACE"
test -f "$ENTITLEMENTS"; test -f "$PROFILE"

mkdir -p "$PROJ_ROOT/build"
# POSTHOG_API_KEY has no `//`, so it survives the xcconfig substitution and is
# stamped at archive time. SENTRY_DSN and SU_FEED_URL both contain `://` — xcconfig
# treats `//` as a comment, so both are plutil-stamped post-archive (step 3) instead.
# The old `$(SLASH)` xcconfig escape for SENTRY_DSN was bash-version-fragile: the
# replacement `${...//:\/\//:\$(SLASH)\/}` keeps the `\` of `\/` on some bash builds
# (a hosted macos-26 runner's bash did, injecting a stray backslash into the DSN —
# `https:/\/…` — which the self-hosted Mac's bash stripped). plutil is deterministic
# and `//`-safe. (#1087)
# ${POSTHOG_API_KEY:-} guards set -u when the secret is intentionally absent (dev/unset).
( umask 077; cat > "$SECRETS_XCCONFIG" <<EOF
POSTHOG_API_KEY = ${POSTHOG_API_KEY:-}
EOF
)
[[ -z "${POSTHOG_API_KEY:-}" ]] && echo "::warning::POSTHOG_API_KEY not set — PostHog disabled in this build"
[[ -z "${SENTRY_DSN:-}" ]] && echo "::warning::SENTRY_DSN not set — Sentry disabled in this build"

echo "==> [1/9] Archive (signing OFF; PostHog stamped via xcconfig; Sentry+feed plutil-stamped post-archive)"
rm -rf "$DERIVED_DATA" "$ARCHIVE_PATH" "$PROJ_ROOT/build/dSYMs" "$BUNDLE"
xcodebuild archive \
    -workspace "$WORKSPACE" \
    -scheme "$SCHEME" \
    -configuration "$CONFIGURATION" \
    -destination 'generic/platform=macOS' \
    -archivePath "$ARCHIVE_PATH" \
    -derivedDataPath "$DERIVED_DATA" \
    -xcconfig "$SECRETS_XCCONFIG" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    ARCHS=arm64 \
    VALID_ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    SKIP_INSTALL=NO

echo "==> [2/9] Pull ${APP_NAME} out of the archive"
ARCHIVED_APP="$ARCHIVE_PATH/Products/Applications/EnviousWispr.app"
test -d "$ARCHIVED_APP"
ditto "$ARCHIVED_APP" "$BUNDLE"

echo "==> [3/9] Stamp semver + feed URL into the app Info.plist"
# No first-party XPC helper remains since #1908 (ASR in-process); Sparkle's own
# XPC services are signed in step 5 and never stamped here (#2981).
# SUFeedURL + SentryDSN stamped here (not via xcconfig) to avoid the `//` comment
# truncation and the bash-fragile $(SLASH) escape (#1087). plutil is `//`-safe.
# SentryDSN is stamped UNCONDITIONALLY (empty when the secret is unset) so the
# archive-time `$(SENTRY_DSN)` placeholder never survives into a built app and get
# mistaken for a real DSN by ObservabilityBootstrap (#1087 Codex P2).
plutil -replace SUFeedURL -string "$FEED_URL" "$BUNDLE/Contents/Info.plist"
plutil -replace SentryDSN -string "${SENTRY_DSN:-}" "$BUNDLE/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$BUNDLE/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$VERSION" "$BUNDLE/Contents/Info.plist"
SENTRY_PACKAGE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$BUNDLE/Contents/Info.plist")"
plutil -replace SentryReleaseName -string "${SENTRY_PACKAGE_ID}@${VERSION}" "$BUNDLE/Contents/Info.plist"

echo "==> [4/9] Verify stamped secrets + feed + versions (pre-sign)"
APP_PLIST="$BUNDLE/Contents/Info.plist"
if [[ -n "${POSTHOG_API_KEY:-}" ]]; then
    POSTHOG_VALUE="$(/usr/libexec/PlistBuddy -c 'Print :PostHogAPIKey' "$APP_PLIST")"
    test "$POSTHOG_VALUE" = "$POSTHOG_API_KEY"
    [[ "$POSTHOG_VALUE" != *'$('* ]]
    unset POSTHOG_VALUE
fi
if [[ -n "${SENTRY_DSN:-}" ]]; then
    SENTRY_VALUE="$(/usr/libexec/PlistBuddy -c 'Print :SentryDSN' "$APP_PLIST")"
    # Catches a mis-stamped DSN (plutil-stamped post-archive since #1087).
    test "$SENTRY_VALUE" = "$SENTRY_DSN"
    [[ "$SENTRY_VALUE" != *'$('* ]]
    unset SENTRY_VALUE
fi
FEED_VALUE="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$APP_PLIST")"
test "$FEED_VALUE" = "$FEED_URL"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_PLIST")" = "$VERSION"
test "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_PLIST")" = "$VERSION"
echo "    secrets + feed + versions stamped correctly"

echo "==> [4b/9] Bundle GPL + third-party notices + source pointer INSIDE the app"
# GPLv3 §6 / MIT / BSD / Apache: the license text and third-party notices must
# travel with the conveyed binary. We place them at Contents/Resources/Licenses/
# so they ride inside every installed and re-distributed copy while the DMG
# install window stays clean (app + Applications only, #1486). This runs BEFORE
# any signing so the main-app signature seals these files — adding them after
# signing would invalidate the signature (Gatekeeper "app is damaged").
# GPLv3 §6(d) source *directions* live on the download page; SOURCE.txt is kept
# here as a conservative in-bundle fallback until the web surface is versioned
# (see #1487). Codex-grounded audit: docs/audits/2026-07-10-dmg-license-relocation-audit.txt.
LICENSE_SRC="$PROJ_ROOT/LICENSE"
NOTICES_SRC="$PROJ_ROOT/THIRD-PARTY-NOTICES.txt"
LICENSES_DIR="$BUNDLE/Contents/Resources/Licenses"
test -f "$LICENSE_SRC" || { echo "::error::LICENSE missing at $LICENSE_SRC"; exit 1; }
test -f "$NOTICES_SRC" || { echo "::error::THIRD-PARTY-NOTICES.txt missing at $NOTICES_SRC (run scripts/ci/gen-third-party-notices.sh)"; exit 1; }
# Enforce notices freshness on the release path (a new dep with no notices entry,
# or stale committed notices, fails here). --check needs no SwiftPM checkouts.
"$PROJ_ROOT/scripts/ci/gen-third-party-notices.sh" --check

# SOURCE.txt: pin the exact corresponding source for this build (GPLv3 §6).
# COMMIT is read at the top of the script.
# If the advertised tag already exists, the build commit MUST be that tag's
# commit, else SOURCE.txt would point at the wrong corresponding source. On a
# tag-triggered release HEAD == tag commit by construction; this guards the
# workflow_dispatch path where the checkout ref can differ from the tag input.
# Fetch the tag first so a shallow clone that didn't pull it can't bypass the
# guard; a non-existent tag (pre-tag rehearsal) fetches nothing and skips.
git -C "$PROJ_ROOT" fetch --quiet origin "refs/tags/v${VERSION}:refs/tags/v${VERSION}" >/dev/null 2>&1 || true
if git -C "$PROJ_ROOT" rev-parse -q --verify "refs/tags/v${VERSION}^{commit}" >/dev/null 2>&1; then
    TAG_COMMIT="$(git -C "$PROJ_ROOT" rev-parse "refs/tags/v${VERSION}^{commit}")"
    if [[ "$TAG_COMMIT" != "$COMMIT" ]]; then
        echo "::error::build commit ${COMMIT} != tag v${VERSION} commit ${TAG_COMMIT}; SOURCE.txt would advertise the wrong corresponding source."; exit 1
    fi
fi

mkdir -p "$LICENSES_DIR"
cp "$LICENSE_SRC" "$LICENSES_DIR/GPL-3.0.txt"
cp "$NOTICES_SRC" "$LICENSES_DIR/THIRD-PARTY-NOTICES.txt"
cat > "$LICENSES_DIR/SOURCE.txt" <<SOURCE_EOF
EnviousWispr Corresponding Source

This copy of EnviousWispr is object code for version ${VERSION},
released as tag v${VERSION}, built from commit ${COMMIT}.

The Corresponding Source for this binary is exactly commit ${COMMIT}, available
at no charge. These commit-pinned URLs resolve for any pushed commit regardless
of tag timing:
  Source (tar):  https://github.com/saurabhav88/EnviousWispr/archive/${COMMIT}.tar.gz
  Browse:        https://github.com/saurabhav88/EnviousWispr/tree/${COMMIT}
  Git:           git clone https://github.com/saurabhav88/EnviousWispr.git && git checkout ${COMMIT}
  Release page:  https://github.com/saurabhav88/EnviousWispr/releases/tag/v${VERSION}

EnviousWispr is licensed under the GNU GPL version 3 (see GPL-3.0.txt beside this
file). Build instructions: README.md and scripts/build-release-dmg.sh in the
source. Third-party component licenses: see THIRD-PARTY-NOTICES.txt beside this file.
SOURCE_EOF

# Content checks so an empty/stale/substituted file fails before signing.
if ! { grep -q "GNU GENERAL PUBLIC LICENSE" "$LICENSES_DIR/GPL-3.0.txt" && grep -q "Version 3" "$LICENSES_DIR/GPL-3.0.txt"; }; then
    echo "::error::Bundled GPL-3.0.txt missing or wrong"; exit 1
fi
if ! { grep -q "THIRD-PARTY NOTICES" "$LICENSES_DIR/THIRD-PARTY-NOTICES.txt" \
        && grep -q "swift-transformers" "$LICENSES_DIR/THIRD-PARTY-NOTICES.txt" \
        && grep -q "FluidAudio" "$LICENSES_DIR/THIRD-PARTY-NOTICES.txt" \
        && grep -q "llama.cpp" "$LICENSES_DIR/THIRD-PARTY-NOTICES.txt" \
        && grep -q "Silero" "$LICENSES_DIR/THIRD-PARTY-NOTICES.txt"; }; then
    echo "::error::Bundled THIRD-PARTY-NOTICES.txt incomplete or stale"; exit 1
fi
if ! { grep -q "${VERSION}" "$LICENSES_DIR/SOURCE.txt" && grep -q "${COMMIT}" "$LICENSES_DIR/SOURCE.txt"; }; then
    echo "::error::Bundled SOURCE.txt not pinned to v${VERSION}/${COMMIT}"; exit 1
fi
echo "    license material sealed in Contents/Resources/Licenses (GPL-3.0.txt, THIRD-PARTY-NOTICES.txt, SOURCE.txt @ ${COMMIT:0:8})"

echo "==> [4c/9] Verify the bundled VAD model rode the archive into the app bundle (#1224)"
# The fix for #1224 (VAD model downloads at record-start) bundles the model as
# a Tuist folder-reference resource on the main app target (Project.swift; the
# audio XPC target it also covered went in-process in #1543), instead of it
# being fetched from the network at runtime. A packaging mistake here (a dropped resources: entry, a
# Tuist glob regression) would silently reintroduce the network dependency in
# a shipped build with no functional-test signal until users hit it — same
# shape of gate as the EG-1 llama-server check below, run pre-sign so a
# missing asset fails the build before any signature is applied.
# No "VAD/" segment: Tuist's `.folderReference` embeds the referenced folder
# directly at the top level of Contents/Resources, flattening away its
# source-tree parent directories (confirmed against a real built bundle;
# Codex code-diff review r1 P1 caught the original path assuming otherwise).
VAD_MODEL_REL="Contents/Resources/silero-vad-unified-256ms-v6.0.0.mlmodelc"
test -d "$BUNDLE/$VAD_MODEL_REL" || {
    echo "::error::VAD model missing from app bundle at $VAD_MODEL_REL (#1224)"; exit 1;
}
echo "    VAD model present in the app bundle"

# The output-safety classifier had no packaging gate at all until #1226, so a
# dropped resource would have shipped silently: the classifier fails OPEN, so
# the app keeps working and the only symptom is that the safety net is gone.
# Mirror the runtime's own requirement (CoreMLOutputClassifier.load) rather than
# a stricter one — it loads the build-compiled .mlmodelc when present and falls
# back to compiling the source .mlpackage on-device, so either form is valid and
# demanding only the compiled one would fail a bundle that works.
CLASSIFIER_TOKENIZER_REL="Contents/Resources/OutputClassifierTokenizer"
for CLASSIFIER_FILE in tokenizer.json tokenizer_config.json tokenizer-contract.json; do
    test -f "$BUNDLE/$CLASSIFIER_TOKENIZER_REL/$CLASSIFIER_FILE" || {
        echo "::error::Output-safety classifier tokenizer file missing from app bundle at $CLASSIFIER_TOKENIZER_REL/$CLASSIFIER_FILE (#1226)"; exit 1;
    }
done
if [[ -d "$BUNDLE/Contents/Resources/OutputClassifier.mlmodelc" ]]; then
    echo "    output-safety classifier present in the app bundle (compiled .mlmodelc + tokenizer)"
elif [[ -d "$BUNDLE/Contents/Resources/OutputClassifier.mlpackage" ]]; then
    echo "    WARNING: output-safety classifier ships as an uncompiled .mlpackage — the app will compile it on-device at prewarm"
else
    echo "::error::Output-safety classifier model missing from app bundle: neither OutputClassifier.mlmodelc nor OutputClassifier.mlpackage in Contents/Resources (#1226)"; exit 1
fi

# #5556: the small model that checks a name from the screen. It is quiet when it is missing
# (only the sure fixes are left), so the release checks for it. Either form is valid, as for the
# classifier above, and it reads with the classifier's tokenizer, which is checked there.
if [[ -d "$BUNDLE/Contents/Resources/ScreenNameCheck.mlmodelc" ]]; then
    echo "    screen name model present in the app bundle (compiled .mlmodelc)"
elif [[ -d "$BUNDLE/Contents/Resources/ScreenNameCheck.mlpackage" ]]; then
    echo "    WARNING: screen name model ships as an uncompiled .mlpackage; the app will compile it on-device at first use"
else
    echo "::error::Screen name model missing from app bundle: neither ScreenNameCheck.mlmodelc nor ScreenNameCheck.mlpackage in Contents/Resources (#5556)"; exit 1
fi

# #5556: the same for the code name model, which has its own word pieces.
require_code_name_check "$BUNDLE/Contents/Resources"
# #5673: the dictionary model and its two data files. A missing file is quiet (the app then
# learns no words), so the release checks for all three. Either model form is valid, as above.
if [[ -d "$BUNDLE/Contents/Resources/DictionaryJudge.mlmodelc" ]]; then
    echo "    dictionary model present in the app bundle (compiled .mlmodelc)"
elif [[ -d "$BUNDLE/Contents/Resources/DictionaryJudge.mlpackage" ]]; then
    echo "    WARNING: dictionary model ships as an uncompiled .mlpackage; the app will compile it on-device at first use"
else
    echo "::error::Dictionary model missing from app bundle: neither DictionaryJudge.mlmodelc nor DictionaryJudge.mlpackage in Contents/Resources (#5673)"; exit 1
fi
for DICTIONARY_FILE in pieces.unigram words.bin; do
    test -f "$BUNDLE/Contents/Resources/DictionaryJudgeData/$DICTIONARY_FILE" || {
        echo "::error::Dictionary model file missing from app bundle: DictionaryJudgeData/$DICTIONARY_FILE (#5673)"; exit 1
    }
done

# #2123: the universal preview engine's two bundled resources, same gate shape
# and same reasoning as the VAD model above. Packaged ONLY by Project.swift —
# Package.swift ships the manifest never (the app target excludes Resources) and
# the tokenizer never (its ASR target declares no resources at all) — so a
# dropped entry there still compiles, still passes every test, and produces an
# app where choosing the Universal engine reports "unavailable in this build"
# with nothing the user can do. Pre-sign, so a missing asset fails before any
# signature is applied.
#
# Delegated to a script rather than inlined because it is also the only way to
# check this at all: a unit test's `Bundle.main` is the test runner, so a test
# here would inspect committed source files and pass while the shipped app was
# broken.
"$PROJ_ROOT/scripts/check-preview-engine-resources.sh" "$BUNDLE"

# #4473: the EnviousDecode helper (EG-1) runs on MLX, which loads its Metal shaders from the Cmlx
# resource bundle at first use. A build without the Metal toolchain, or a packaging change that drops
# the bundle (the app copies it in a build phase of its own, #5673), still links and launches; EG-1
# then fails at load for every user. Refuse the release instead.
MLX_METALLIB="$BUNDLE/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
if [[ ! -s "$MLX_METALLIB" ]]; then
    echo "::error::MLX Metal library missing or empty at $MLX_METALLIB (the EnviousDecode helper would fail to load)"
    exit 1
fi
echo "==> MLX Metal library present ($(stat -f %z "$MLX_METALLIB") bytes)"

# #4473 P2: the EnviousDecode helper serves EG-1 polish as its own process. It ships at
# Contents/MacOS/envious-decode and, from that folder, finds the MLX Metal library checked above
# through the main bundle (it has no copy of its own). A helper that is missing, built for a
# newer macOS than the app, or linked to a library outside the system starts for nobody or only
# on some Macs, while the app still launches and polish silently does not run. Refuse the
# release instead. These checks need no signature, so an unsigned assembly runs them too.
if [[ ! -f "$DECODE_HELPER" || ! -x "$DECODE_HELPER" ]]; then
    echo "::error::EnviousDecode helper missing or not executable at $DECODE_HELPER (#4473)"
    exit 1
fi
APP_MIN_OS="$(plutil -extract LSMinimumSystemVersion raw "$BUNDLE/Contents/Info.plist")"
HELPER_BUILD="$(xcrun vtool -show-build "$DECODE_HELPER")"
HELPER_MIN_OS="$(awk '$1 == "minos" { print $2 }' <<<"$HELPER_BUILD" | sort -u)"
if [[ -z "$APP_MIN_OS" || "$HELPER_MIN_OS" != "$APP_MIN_OS" ]]; then
    echo "::error::EnviousDecode helper minimum macOS '$HELPER_MIN_OS' is not the app's '$APP_MIN_OS' (#4473)"
    exit 1
fi
# Dependency lines of `otool -L` start with a tab; the first field is the library's path.
HELPER_LINKS="$(otool -L "$DECODE_HELPER")"
HELPER_LIBS="$(awk '/^\t/ { print $1 }' <<<"$HELPER_LINKS")"
if ! grep -qx '/usr/lib/libSystem.B.dylib' <<<"$HELPER_LIBS"; then
    echo "::error::could not read the EnviousDecode helper's linked libraries (#4473)"
    exit 1
fi
HELPER_FOREIGN_LIBS="$(grep -Ev '^(/usr/lib/|/System/Library/)' <<<"$HELPER_LIBS" || true)"
if [[ -n "$HELPER_FOREIGN_LIBS" ]]; then
    echo "::error::EnviousDecode helper links libraries outside the system (#4473):"
    echo "$HELPER_FOREIGN_LIBS"
    exit 1
fi
echo "==> EnviousDecode helper present (minimum macOS $HELPER_MIN_OS, system libraries only)"

echo "==> [4d/9] Collect dSYMs"
# Hard-fail if the archive lacks the main-app dSYM — a missing dSYM silently
# strips Sentry symbolication for the release (proof3 PHASE 7).
test -d "$ARCHIVE_PATH/dSYMs/EnviousWispr.app.dSYM"
mkdir -p "$PROJ_ROOT/build/dSYMs"
cp -R "$ARCHIVE_PATH/dSYMs/." "$PROJ_ROOT/build/dSYMs/"
fi
# ========================== END BUILD PHASE ===================================

# Sign and package read the build phase's app, which may come from another machine:
# it must exist, carry exactly this version, and name this checkout's commit in SOURCE.txt.
if [[ "$PHASE" == "sign" || "$PHASE" == "package" ]]; then
    test -d "$BUNDLE" || { echo "::error::$BUNDLE missing (run --phase build first)"; exit 1; }
    for KEY in CFBundleShortVersionString CFBundleVersion; do
        GOT="$(/usr/libexec/PlistBuddy -c "Print :$KEY" "$BUNDLE/Contents/Info.plist")"
        [[ "$GOT" == "$VERSION" ]] || { echo "::error::$BUNDLE has $KEY $GOT, not $VERSION"; exit 1; }
    done
    grep -Fqx "released as tag v${VERSION}, built from commit ${COMMIT}." "$BUNDLE/Contents/Resources/Licenses/SOURCE.txt" \
        || { echo "::error::$BUNDLE was not built as v${VERSION} from this checkout's commit ${COMMIT}"; exit 1; }
fi
if [[ "$PHASE" == "sign" ]]; then
    test -d "$PROJ_ROOT/build/dSYMs/EnviousWispr.app.dSYM" || { echo "::error::build/dSYMs missing the main-app dSYM (run --phase build first)"; exit 1; }
fi

if run_phase sign; then
# ============================= SIGN PHASE =====================================
if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
    echo "==> CODESIGN_IDENTITY not set — skipping signing (unsigned assembly only)"
else
    test -f "$ENTITLEMENTS"; test -f "$PROFILE"
    echo "==> [5/9] Inside-out manual codesign (Developer ID + hardened runtime + secure timestamp)"
    SPARKLE_CONTENTS="$BUNDLE/Contents/Frameworks/Sparkle.framework/Versions/B"
    SIGN_FLAGS=(--force --options runtime --timestamp --sign "$CODESIGN_IDENTITY")
    xattr -cr "$BUNDLE"

    # 1. Sparkle nested apps (Updater.app)
    for NESTED_APP in "$SPARKLE_CONTENTS"/*.app; do
        [[ -d "$NESTED_APP" ]] || continue
        echo "    [1/6] nested app: $(basename "$NESTED_APP")"
        codesign "${SIGN_FLAGS[@]}" "$NESTED_APP"
    done
    # 2. Sparkle nested XPC services (Downloader.xpc, Installer.xpc)
    if [[ -d "$SPARKLE_CONTENTS/XPCServices" ]]; then
        for XPC_SVC in "$SPARKLE_CONTENTS/XPCServices"/*.xpc; do
            [[ -d "$XPC_SVC" ]] || continue
            echo "    [2/6] sparkle xpc: $(basename "$XPC_SVC")"
            codesign "${SIGN_FLAGS[@]}" "$XPC_SVC"
        done
    fi
    # 3. Sparkle bare Mach-O (Autoupdate)
    for BARE_BIN in "$SPARKLE_CONTENTS"/Autoupdate; do
        [[ -f "$BARE_BIN" ]] || continue
        echo "    [3/6] bare: $(basename "$BARE_BIN")"
        codesign "${SIGN_FLAGS[@]}" "$BARE_BIN"
    done
    # 4. Sparkle framework
    echo "    [4/6] Sparkle.framework"
    codesign "${SIGN_FLAGS[@]}" "$SPARKLE_CONTENTS"
    # 5. App XPC services. #1543: audio capture went in-process; #1908: the
    # last one (the ASR helper) followed it. No app-level XPC service remains
    # to discover or sign — `Contents/XPCServices` no longer exists in the
    # bundle at all.
    # 5.5. EG-1 inference server (#1271) — a bare Mach-O in Contents/Resources,
    # signed like Sparkle's Autoupdate (a missed bare Mach-O is exactly the
    # class that failed v1.5.2/v1.5.3 notarization). Must be sealed BEFORE the
    # main-app signature covers the bundle.
    EG1_SERVER="$BUNDLE/Contents/Resources/llama-server"
    if [[ -f "$EG1_SERVER" ]]; then
        echo "    [5.5/6] eg-1 server: llama-server"
        codesign "${SIGN_FLAGS[@]}" "$EG1_SERVER"
    else
        echo "::error::EG-1 llama-server missing from Contents/Resources (#1271)"
        exit 1
    fi
    # 5.55. #4473 P2: the EnviousDecode helper, a bare Mach-O in Contents/MacOS (its presence
    # was checked above). Signed like llama-server, before the main-app signature seals the
    # bundle, with an explicit identifier: without one codesign names it after its file. It
    # gets NO entitlements: it needs none, and the app's keychain group is the app's alone.
    echo "    [5.55/6] envious-decode helper"
    codesign "${SIGN_FLAGS[@]}" --identifier "$DECODE_HELPER_ID" "$DECODE_HELPER"
    HELPER_SIGNATURE="$(codesign -dv --verbose=4 "$DECODE_HELPER" 2>&1)"
    if [[ "$HELPER_SIGNATURE" != *$'\n'"Identifier=${DECODE_HELPER_ID}"$'\n'* ]]; then
        echo "::error::EnviousDecode helper is not signed as $DECODE_HELPER_ID (#4473)"
        exit 1
    fi
    codesign --verify --strict --verbose=2 "$DECODE_HELPER"
    HELPER_ENTITLEMENTS="$(codesign -d --entitlements - --xml "$DECODE_HELPER" 2>/dev/null || true)"
    if [[ -n "$HELPER_ENTITLEMENTS" ]]; then
        echo "::error::EnviousDecode helper carries entitlements; it must carry none (#4473)"
        exit 1
    fi
    # 5.6. #1413 v1.1: the bundled mediaremote-adapter framework. Nested CODE in
    # Contents/Frameworks that the app never links (perl loads it), so no build
    # phase signs it with the Developer ID: seal it here, before the main-app
    # signature, like Sparkle above. Its perl script is a resource and needs no
    # signature of its own. Missing either half is a broken build, not a
    # degraded feature: fail closed.
    MRA_FRAMEWORK="$BUNDLE/Contents/Frameworks/MediaRemoteAdapter.framework"
    if [[ -f "$MRA_FRAMEWORK/Versions/A/MediaRemoteAdapter" && -f "$BUNDLE/Contents/Resources/mediaremote-adapter.pl" ]]; then
        echo "    [5.6/6] mediaremote-adapter: MediaRemoteAdapter.framework"
        codesign "${SIGN_FLAGS[@]}" "$MRA_FRAMEWORK/Versions/A"
    else
        echo "::error::MediaRemoteAdapter.framework or mediaremote-adapter.pl missing from the bundle (#1413)"
        exit 1
    fi
    # 5.7. #3735: the transcribe.cpp engine framework (dynamic, linked by the app).
    # Built and ad-hoc signed upstream, so it is re-sealed here with the Developer
    # ID, hardened runtime and secure timestamp before the main-app signature.
    # Missing is a broken build (no Whisper engine, no Universal preview): fail closed.
    CT_FRAMEWORK="$BUNDLE/Contents/Frameworks/CTranscribe.framework"
    if [[ -f "$CT_FRAMEWORK/Versions/A/CTranscribe" ]]; then
        echo "    [5.7/6] transcribe.cpp: CTranscribe.framework"
        codesign "${SIGN_FLAGS[@]}" "$CT_FRAMEWORK/Versions/A"
    else
        echo "::error::CTranscribe.framework missing from the bundle (#3735)"
        exit 1
    fi
    # 5.8. #4355: the meeting echo cleaner framework (WebRTC AEC3, dynamic, linked by
    # the app). Built and ad-hoc signed by Vendor/webrtc-aec/build-xcframework.sh, so it
    # is re-sealed here like CTranscribe. Missing is a broken build (the app links it and
    # would not launch): fail closed.
    AEC_FRAMEWORK="$BUNDLE/Contents/Frameworks/CWebRTCAEC.framework"
    if [[ -f "$AEC_FRAMEWORK/Versions/A/CWebRTCAEC" ]]; then
        echo "    [5.8/6] echo cleaner: CWebRTCAEC.framework"
        codesign "${SIGN_FLAGS[@]}" "$AEC_FRAMEWORK/Versions/A"
    else
        echo "::error::CWebRTCAEC.framework missing from the bundle (#4355)"
        exit 1
    fi
    SHARE_EXTENSION="$BUNDLE/Contents/PlugIns/EnviousWisprShare.appex"
    if [[ ! -d "$SHARE_EXTENSION" ]]; then
        echo "::error::EnviousWispr Share extension missing from the bundle"
        exit 1
    fi
    echo "    [5.9/6] sign EnviousWispr Share extension"
    codesign "${SIGN_FLAGS[@]}" --entitlements \
      "$PROJ_ROOT/Sources/EnviousWisprShare/Share.entitlements" "$SHARE_EXTENSION"

    # 6. Embed the Developer ID provisioning profile, THEN the main app bundle.
    # keychain-access-groups is a RESTRICTED entitlement; AMFI requires the embedded
    # profile to authorize it at launch (TN3125). The profile is sealed by the
    # signature, so it must be in place BEFORE the main-app codesign. Copy first,
    # then clear xattrs (the copy can re-add iCloud detritus), then sign.
    echo "    [6/6] embed provisioning profile + sign main app"
    cp "$PROFILE" "$BUNDLE/Contents/embedded.provisionprofile"
    xattr -cr "$BUNDLE"
    codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS" "$BUNDLE"

    echo "==> [6/9] Verify signatures + provisioning-profile authorization"
    codesign --verify --deep --strict --verbose=2 "$BUNDLE"

    EMBEDDED="$BUNDLE/Contents/embedded.provisionprofile"
    test -f "$EMBEDDED"
    PROFILE_PLIST="$(security cms -D -i "$EMBEDDED" 2>/dev/null)"
    # profile team matches
    PROFILE_TEAM="$(echo "$PROFILE_PLIST" | plutil -extract TeamIdentifier.0 raw - 2>/dev/null || true)"
    if [[ "$PROFILE_TEAM" != "$TEAM_ID" ]]; then
        echo "::error::Profile TeamIdentifier '$PROFILE_TEAM' != expected '$TEAM_ID'"
        exit 1
    fi
    # profile authorizes our keychain group (literal or team wildcard).
    # Substring tests, not `grep -q`: a piped grep -q SIGPIPEs the writer and trips pipefail.
    PROFILE_KAG="$(echo "$PROFILE_PLIST" | plutil -extract Entitlements.keychain-access-groups xml1 -o - - 2>/dev/null || true)"
    if [[ "$PROFILE_KAG" != *"${TEAM_ID}.*"* && "$PROFILE_KAG" != *"$KEYCHAIN_GROUP"* ]]; then
        echo "::error::Profile keychain-access-groups does not authorize $KEYCHAIN_GROUP"
        echo "$PROFILE_KAG"
        exit 1
    fi
    # the signed bundle actually carries all three required entitlement keys
    SIGNED_ENTS="$(codesign -d --entitlements - --xml "$BUNDLE" 2>/dev/null || true)"
    for KEY in "com.apple.application-identifier" "com.apple.developer.team-identifier" "keychain-access-groups"; do
        if [[ "$SIGNED_ENTS" != *"$KEY"* ]]; then
            echo "::error::Signed bundle missing entitlement key: $KEY"
            exit 1
        fi
    done
    # the signed leaf cert must be one of the embedded profile's authorized
    # DeveloperCertificates. Catches a same-team cert NOT in the profile — e.g. a
    # rotated Developer ID Application cert (same common name, new fingerprint) the
    # profile was not regenerated for: it passes the team + entitlement checks above
    # but is rejected at first launch (taskgated -> amfid -413). Team identity alone
    # cannot catch this; only a leaf-vs-profile fingerprint comparison can. (#925)
    der_sha256() {
        # SHA-256 of a DER cert file, normalized (no label, no colons, uppercase).
        # Ends in `|| true` so a pipefail abort cannot escape the command substitution;
        # empty output is the failure signal the caller checks.
        openssl x509 -inform DER -in "$1" -noout -fingerprint -sha256 2>/dev/null \
            | sed 's/.*Fingerprint=//; s/://g' | tr 'a-f' 'A-F' || true
    }
    CERT_TMP="$(mktemp -d)"
    # cleanup is explicit on every exit path below (empty-leaf, post-loop success, and
    # unauthorized exit) — no EXIT trap, which would clobber none-exists-today but is
    # fragile to add for a mid-script block.
    # codesign --extract-certificates writes <prefix>N RELATIVE TO CWD, honoring only the
    # prefix BASENAME (it ignores any leading directory in the prefix), and the
    # space-separated prefix form silently writes nothing. So run it in a subshell cd'd
    # into CERT_TMP with the `=basename` form, and pass an ABSOLUTE bundle path
    # ($BUNDLE is "build/$APP_NAME", relative to $PROJ_ROOT) so the cd doesn't break it.
    # leaf_0 is the leaf signing cert. (#925 — extract form empirically pinned 2026-05-31;
    # the other forms are flaky / CWD-relative.)
    ( cd "$CERT_TMP" && codesign -d --extract-certificates=leaf_ "$PROJ_ROOT/$BUNDLE" ) >/dev/null 2>&1 || true
    LEAF_FP="$(der_sha256 "$CERT_TMP/leaf_0")"
    if [[ -z "$LEAF_FP" ]]; then
        echo "::error::Could not read the signed leaf certificate from $BUNDLE (signing/extract failed?)"
        rm -rf "$CERT_TMP"
        exit 1
    fi
    LEAF_AUTHORIZED=0
    CERT_IDX=0
    # while-condition form: the natural end-of-array plutil failure terminates the
    # loop without tripping `set -e`.
    while CERT_B64="$(plutil -extract "DeveloperCertificates.$CERT_IDX" raw -o - - <<<"$PROFILE_PLIST" 2>/dev/null)"; do
        printf '%s' "$CERT_B64" | base64 -D > "$CERT_TMP/auth$CERT_IDX.der" 2>/dev/null || true
        AUTH_FP="$(der_sha256 "$CERT_TMP/auth$CERT_IDX.der")"
        if [[ -n "$AUTH_FP" && "$LEAF_FP" == "$AUTH_FP" ]]; then
            LEAF_AUTHORIZED=1
            break
        fi
        CERT_IDX=$((CERT_IDX + 1))
    done
    rm -rf "$CERT_TMP"
    if [[ "$LEAF_AUTHORIZED" -ne 1 ]]; then
        echo "::error::Signed leaf cert ($LEAF_FP) is not among the embedded profile's DeveloperCertificates."
        echo "::error::The signing certificate and the embedded provisioning profile disagree — regenerate"
        echo "::error::signing/EnviousWispr_DeveloperID.provisionprofile for the current Developer ID cert"
        echo "::error::(see distribution.md 'embed-provisioning-profile'). A same-team but unauthorized cert"
        echo "::error::passes the team check yet is rejected at launch (amfid -413)."
        exit 1
    fi
    echo "    signed leaf cert authorized by embedded profile (sha256 $LEAF_FP)"
    # profile expiry warning (soft — never hard-fail a release on a soft deadline)
    PROFILE_EXP="$(echo "$PROFILE_PLIST" | plutil -extract ExpirationDate raw - 2>/dev/null || true)"
    if [[ -n "$PROFILE_EXP" ]]; then
        EXP_EPOCH="$(date -j -f "%Y-%m-%dT%H:%M:%SZ" "$PROFILE_EXP" "+%s" 2>/dev/null || echo 0)"
        NOW_EPOCH="$(date "+%s")"
        if [[ "$EXP_EPOCH" -gt 0 ]]; then
            DAYS_LEFT=$(( (EXP_EPOCH - NOW_EPOCH) / 86400 ))
            if [[ "$DAYS_LEFT" -lt 60 ]]; then
                echo "::warning::Provisioning profile expires in ${DAYS_LEFT} days ($PROFILE_EXP) — regenerate (see distribution.md)"
            else
                echo "    profile valid for ${DAYS_LEFT} more days (expires $PROFILE_EXP)"
            fi
        fi
    fi
    echo "    profile team=$PROFILE_TEAM authorizes $KEYCHAIN_GROUP"

    echo "==> [7/9] Per-Mach-O signature inventory (team / hardened / timestamp)"
    SIGN_FAIL=0
    while IFS= read -r -d '' BIN; do
        file "$BIN" | grep -q "Mach-O" || continue
        DETAILS="$(codesign -dv --verbose=4 "$BIN" 2>&1 || true)"
        codesign --verify --strict --verbose=2 "$BIN" || { echo "  FAIL verify: $BIN"; SIGN_FAIL=1; }
        [[ "$DETAILS" == *"TeamIdentifier=${TEAM_ID}"* ]] || { echo "  FAIL team: $BIN"; SIGN_FAIL=1; }
        [[ "$DETAILS" == *"Runtime Version"* ]] || { echo "  FAIL hardened: $BIN"; SIGN_FAIL=1; }
        [[ "$DETAILS" == *"Timestamp="* ]] || { echo "  FAIL timestamp: $BIN"; SIGN_FAIL=1; }
    done < <(find "$BUNDLE" -type f -print0)
    if [[ "$SIGN_FAIL" -ne 0 ]]; then
        echo "::error::One or more binaries failed signature/team/hardened/timestamp checks"
        exit 1
    fi
    # Gatekeeper assessment on the signed app (DMG is notarized+stapled separately).
    spctl --assess --type exec --verbose=2 "$BUNDLE" || echo "::warning::spctl assess non-zero pre-notarization (expected before stapling)"
    echo "    all Mach-O: team ${TEAM_ID}, hardened runtime, secure timestamp"
fi

echo "==> [8/9] Sentry release binding (the final app + its dSYMs)"
python3 "$PROJ_ROOT/scripts/ci/sentry-release-binding.py" --create "$BUNDLE" \
    --version "$VERSION" --source "$COMMIT" --dsyms "$PROJ_ROOT/build/dSYMs"
find "$PROJ_ROOT/build/dSYMs" -maxdepth 2 -name '*.dSYM' -print | sort
fi
# =========================== END SIGN PHASE ===================================

run_phase package || exit 0
# ============================ PACKAGE PHASE ===================================
echo "==> [9/9] Create branded DMG (app + Applications only; #1486)"
DMG_PATH="build/EnviousWispr-${VERSION}.dmg"
rm -f "$DMG_PATH"

# Branded install window: real app icon in the left landing box, Applications
# alias in the right box, arrow between, on the committed @2x background. The
# GPL / notices / source files ride INSIDE the app now ([4b/9]), so nothing
# loose clutters the window. Legal payload presence is re-asserted post-mount.
test -f "$DMG_BACKGROUND" || { echo "::error::DMG background missing at $DMG_BACKGROUND (assets/installer/EnviousWispr-DMG-Background@2x.png)"; exit 1; }
BG_W="$(sips -g pixelWidth  "$DMG_BACKGROUND" | awk '/pixelWidth/  {print $2}')"
BG_H="$(sips -g pixelHeight "$DMG_BACKGROUND" | awk '/pixelHeight/ {print $2}')"
if [[ "$BG_W" != "$DMG_BG_W" || "$BG_H" != "$DMG_BG_H" ]]; then
    echo "::error::DMG background must be exactly ${DMG_BG_W}x${DMG_BG_H} px; got ${BG_W}x${BG_H}"; exit 1
fi
# Normalize the background to 144 dpi on a BUILD COPY so Finder maps 1200 px ->
# 600 pt (retina). We tag a copy — never the committed asset — so an optimizer
# that strips the committed file's dpi (ImageOptim/TinyPNG drop it to 72) can't
# blow out the window; the build always re-establishes 144 dpi deterministically.
DMG_BG_BUILD="$PROJ_ROOT/build/dmg-background-144.png"
cp "$DMG_BACKGROUND" "$DMG_BG_BUILD"
sips -s dpiWidth 144 -s dpiHeight 144 "$DMG_BG_BUILD" >/dev/null
BG_DPI="$(sips -g dpiWidth "$DMG_BG_BUILD" | awk '/dpiWidth/ {print $2}')"
[[ "$BG_DPI" == "144.000" ]] || { echo "::error::failed to tag DMG background as 144 dpi (got $BG_DPI)"; exit 1; }

# #5569: the vendored, byte-pinned copy (Vendor/create-dmg/PROVENANCE.md), never an install.
test -x "$CREATE_DMG" || { echo "::error::vendored create-dmg missing at $CREATE_DMG"; exit 1; }
"$CREATE_DMG" \
    --volname "EnviousWispr ${VERSION}" \
    --background "$DMG_BG_BUILD" \
    --window-pos 200 120 \
    --window-size "$DMG_WINDOW_W" "$DMG_WINDOW_H" \
    --text-size 12 \
    --icon-size "$DMG_ICON_SIZE" \
    --icon "${APP_NAME}" "$DMG_APP_X" "$DMG_APP_Y" \
    --hide-extension "${APP_NAME}" \
    --app-drop-link "$DMG_APPLICATIONS_X" "$DMG_APPLICATIONS_Y" \
    --no-internet-enable \
    "$DMG_PATH" \
    "$BUNDLE"
test -f "$DMG_PATH"

# Fail-fast: mount the DMG and confirm EnviousWispr.app + all four Sparkle
# auto-update helpers are present (proof3 PHASE 9; #957 helper-presence guard).
PRECHECK_MOUNT="$PROJ_ROOT/build/precheck-mount"
rm -rf "$PRECHECK_MOUNT"; mkdir -p "$PRECHECK_MOUNT"
# #957: trap so a failed assertion below still unmounts — under `set -e` the
# script would otherwise exit before the explicit detach and leak the mount.
trap 'hdiutil detach "$PRECHECK_MOUNT" 2>/dev/null || true; rm -rf "$PRECHECK_MOUNT"' EXIT
hdiutil attach "$DMG_PATH" -mountpoint "$PRECHECK_MOUNT" -nobrowse -readonly
test -d "$PRECHECK_MOUNT/EnviousWispr.app"
# #957: assert all four Sparkle helpers (wrapper AND inner Mach-O) ship in the
# app. The pre-package per-Mach-O loop ([7/9]) verifies only the binaries it
# FINDS; a dropped helper would ship silently and break auto-update on user
# machines. Checking each inner executable with `-f` covers both the wrapper dir
# and its Mach-O in one test.
SPARKLE_B="$PRECHECK_MOUNT/EnviousWispr.app/Contents/Frameworks/Sparkle.framework/Versions/B"
for HELPER in \
    "$SPARKLE_B/Updater.app/Contents/MacOS/Updater" \
    "$SPARKLE_B/XPCServices/Installer.xpc/Contents/MacOS/Installer" \
    "$SPARKLE_B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader" \
    "$SPARKLE_B/Autoupdate"; do
    if [[ ! -f "$HELPER" ]]; then
        echo "::error::Sparkle update helper missing from shipped app: ${HELPER#"$PRECHECK_MOUNT/"}"
        exit 1
    fi
done
echo "    all 4 Sparkle update helpers present (Updater, Installer, Downloader, Autoupdate)"

# #1226: re-assert the classifier from the consumer's side. The pre-sign check
# above proves it was assembled; this proves it survived signing and packaging
# into what a user actually mounts.
APP_IN_DMG="$PRECHECK_MOUNT/EnviousWispr.app"
for CLASSIFIER_FILE in tokenizer.json tokenizer_config.json tokenizer-contract.json; do
    if [[ ! -f "$APP_IN_DMG/Contents/Resources/OutputClassifierTokenizer/$CLASSIFIER_FILE" ]]; then
        echo "::error::Output-safety classifier tokenizer file missing from shipped app: OutputClassifierTokenizer/$CLASSIFIER_FILE (#1226)"; exit 1
    fi
done
if [[ ! -d "$APP_IN_DMG/Contents/Resources/OutputClassifier.mlmodelc" \
    && ! -d "$APP_IN_DMG/Contents/Resources/OutputClassifier.mlpackage" ]]; then
    echo "::error::Output-safety classifier model missing from shipped app (#1226)"; exit 1
fi
echo "    output-safety classifier present in the shipped app (model + tokenizer)"
if [[ ! -d "$APP_IN_DMG/Contents/Resources/ScreenNameCheck.mlmodelc" \
    && ! -d "$APP_IN_DMG/Contents/Resources/ScreenNameCheck.mlpackage" ]]; then
    echo "::error::Screen name model missing from shipped app (#5556)"; exit 1
fi
echo "    screen name model present in the shipped app"
require_code_name_check "$APP_IN_DMG/Contents/Resources"
if [[ ! -d "$APP_IN_DMG/Contents/Resources/DictionaryJudge.mlmodelc" \
    && ! -d "$APP_IN_DMG/Contents/Resources/DictionaryJudge.mlpackage" ]]; then
    echo "::error::Dictionary model missing from shipped app (#5673)"; exit 1
fi
for DICTIONARY_FILE in pieces.unigram words.bin; do
    if [[ ! -f "$APP_IN_DMG/Contents/Resources/DictionaryJudgeData/$DICTIONARY_FILE" ]]; then
        echo "::error::Dictionary model file missing from shipped app: DictionaryJudgeData/$DICTIONARY_FILE (#5673)"; exit 1
    fi
done
echo "    dictionary model present in the shipped app (model + data)"

# GPLv3 §6 / MIT / BSD / Apache: assert the license material travels INSIDE the
# signed app bundle (content checks, not just presence) — a stale/empty/wrong
# file fails before publish. The files are sealed by the main-app signature, so
# this also proves signing didn't drop them.
APP_LICENSES="$PRECHECK_MOUNT/EnviousWispr.app/Contents/Resources/Licenses"
GPL_IN_APP="$APP_LICENSES/GPL-3.0.txt"
SOURCE_IN_APP="$APP_LICENSES/SOURCE.txt"
NOTICES_IN_APP="$APP_LICENSES/THIRD-PARTY-NOTICES.txt"
if ! { [[ -f "$GPL_IN_APP" ]] && grep -q "GNU GENERAL PUBLIC LICENSE" "$GPL_IN_APP" && grep -q "Version 3" "$GPL_IN_APP"; }; then
    echo "::error::GPLv3 license missing or wrong in shipped app ($GPL_IN_APP)"; exit 1
fi
if ! { [[ -f "$SOURCE_IN_APP" ]] && grep -Fqx "released as tag v${VERSION}, built from commit ${COMMIT}." "$SOURCE_IN_APP"; }; then
    echo "::error::SOURCE.txt missing or not pinned to ${VERSION}/${COMMIT} in shipped app"; exit 1
fi
if ! { [[ -f "$NOTICES_IN_APP" ]] && grep -q "THIRD-PARTY NOTICES" "$NOTICES_IN_APP" \
        && grep -q "None of these components is GPL/LGPL" "$NOTICES_IN_APP" \
        && grep -q "swift-transformers" "$NOTICES_IN_APP" \
        && grep -q "FluidAudio" "$NOTICES_IN_APP" \
        && grep -q "Silero" "$NOTICES_IN_APP"; }; then
    echo "::error::THIRD-PARTY-NOTICES.txt missing or incomplete in shipped app ($NOTICES_IN_APP)"; exit 1
fi
# The DMG root must stay clean: only the app + the Applications alias, no loose
# legal files (the whole point of #1486). Fail if any reappear.
for LOOSE in LICENSE SOURCE.txt THIRD-PARTY-NOTICES.txt GPL-3.0.txt; do
    if [[ -e "$PRECHECK_MOUNT/$LOOSE" ]]; then
        echo "::error::Unexpected loose file in DMG install window: $LOOSE (license material belongs inside the app, #1486)"; exit 1
    fi
done
echo "    license material sealed in app (GPL-3.0.txt, THIRD-PARTY-NOTICES.txt, SOURCE.txt [v${VERSION} @ ${COMMIT:0:8}]); DMG window clean"

hdiutil detach "$PRECHECK_MOUNT"; rm -rf "$PRECHECK_MOUNT"
trap - EXIT

echo "==> DMG created: ${DMG_PATH} ($(stat -f%z "$DMG_PATH") bytes)"
