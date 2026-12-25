#!/usr/bin/env bash
# Generate THIRD-PARTY-NOTICES.txt from the resolved dependency checkouts.
#
# Why: EnviousWispr is GPLv3, but it bundles permissively-licensed third-party
# code (MIT / Apache-2.0 / BSD). Those licenses require their copyright +
# permission notice ship with the binary. This concatenates each bundled
# component's license text into a single notices file that build-release-dmg.sh
# drops into the release DMG (GPLv3 attribution is separate — see LICENSE).
#
# Usage:
#   scripts/ci/gen-third-party-notices.sh > THIRD-PARTY-NOTICES.txt   # (re)generate
#   scripts/ci/gen-third-party-notices.sh --check                     # release gate
#
# --check enforces freshness WITHOUT the SwiftPM checkouts (so it can run on the
# release path, where Xcode resolves packages into DerivedData not .build):
# it cross-checks the component list against Package.resolved AND verifies the
# committed THIRD-PARTY-NOTICES.txt actually names every covered component.
# Full generation requires the checkouts (run after a build/resolve).
set -euo pipefail

MODE="generate"
if [[ "${1:-}" == "--check" ]]; then MODE="check"; fi

PROJ_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CO="${PROJ_ROOT}/.build/checkouts"

# component | version | license | path-under-.build/checkouts | upstream URL | SwiftPM-identity
# The last field is the Package.resolved `identity` for DIRECT SwiftPM deps; it
# is empty for components vendored INSIDE another dep (not their own pin). The
# cross-check below hard-fails if Package.resolved gains/loses a direct dep that
# this list does not cover, so the notices can't silently go stale (Codex #2).
COMPONENTS=(
  # #3735: the WhisperKit engine is gone; the app still links Argmax OSS for the tokenizer
  # library the output classifier uses (ArgmaxOSS).
  "Argmax OSS (argmax-oss-swift)|1.1.1|MIT|argmax-oss-swift/LICENSE|https://github.com/argmaxinc/argmax-oss-swift|argmax-oss-swift"
  # Argmax OSS itself is MIT, but it incorporates Apache-2.0 swift-transformers
  # code (Sources/ArgmaxCore/External) and ships the required attribution in its
  # own NOTICES file. Apache §4(d) / good-faith attribution: carry that NOTICES
  # text too, not just Argmax's MIT LICENSE (Codex audit 2026-07-10). Empty
  # identity — it is vendored inside argmax-oss-swift, not its own SwiftPM pin.
  "swift-transformers (incorporated into Argmax OSS)|n/a|Apache-2.0|argmax-oss-swift/NOTICES|https://github.com/huggingface/swift-transformers|"
  "FluidAudio|8e64f574 (fork saurabhav88/FluidAudio)|Apache-2.0|FluidAudio/LICENSE|https://github.com/saurabhav88/FluidAudio|fluidaudio"
  "PostHog iOS|3.89.0|MIT|posthog-ios/LICENSE|https://github.com/PostHog/posthog-ios|posthog-ios"
  "Sentry Cocoa|9.35.0 + EnviousWispr patch (10950751)|MIT|sentry-cocoa/LICENSE.md|https://github.com/saurabhav88/sentry-cocoa|sentry-cocoa"
  "Sparkle|2.10.0|MIT (with bundled BSD/MIT components)|Sparkle/LICENSE|https://github.com/sparkle-project/Sparkle|sparkle"
  "swift-argument-parser|1.7.1|Apache-2.0|swift-argument-parser/LICENSE.txt|https://github.com/apple/swift-argument-parser|swift-argument-parser"
  # #4473: the EnviousDecode helper (EG-1) runs on MLX. Both pins are Envious Labs forks carrying small changes on top
  # of upstream (see Package.swift); the license texts are upstream's, unchanged. MLX core, mlx-c,
  # nlohmann/json and fmt are compiled into Cmlx; swift-numerics is MLX's own dependency.
  "mlx-swift|bedcf010 (fork saurabhav88/mlx-swift of 0.33.0)|MIT|mlx-swift/LICENSE|https://github.com/saurabhav88/mlx-swift|mlx-swift"
  "MLX core (bundled in mlx-swift)|n/a|MIT|mlx-swift/Source/Cmlx/mlx/LICENSE|https://github.com/ml-explore/mlx|"
  "mlx-c (bundled in mlx-swift)|n/a|MIT|mlx-swift/Source/Cmlx/mlx-c/LICENSE|https://github.com/ml-explore/mlx-c|"
  "nlohmann/json (bundled in mlx-swift)|n/a|MIT|mlx-swift/Source/Cmlx/json/LICENSE.MIT|https://github.com/nlohmann/json|"
  "fmt (bundled in mlx-swift)|n/a|MIT|mlx-swift/Source/Cmlx/fmt/LICENSE|https://github.com/fmtlib/fmt|"
  "mlx-swift-lm|eb7c7007 (fork saurabhav88/mlx-swift-lm)|MIT|mlx-swift-lm/LICENSE|https://github.com/saurabhav88/mlx-swift-lm|mlx-swift-lm"
  # #4473: SharpAI's SwiftLM (MIT), at the provenance commit below, is the source of the
  # mlx-swift-lm fork's gated-delta tape recording and of EnviousDecodeKit's DFlash tape kernels and
  # rollback cache. Empty identity: incorporated code, not a SwiftPM pin. The text is SwiftLM's own
  # LICENSE file, vendored unchanged.
  "SwiftLM (SharpAI; portions incorporated into mlx-swift-lm and EnviousDecodeKit)|8392f02b|MIT|repo:Sources/EnviousWispr/Resources/SwiftLM-LICENSE.txt|https://github.com/SharpAI/SwiftLM|"
  # #4473: SwiftLM's DFlash kernels are a port of bstnxbt's dflash-mlx, which SwiftLM does not
  # credit. The kernels came from its MIT period (commits 19303f67 and 3217e15b); the recurrent
  # state type handling follows c65a2c9e, published under Apache-2.0. Both texts are in the file.
  "dflash-mlx (bstnxbt; DFlash kernel code incorporated through SwiftLM)|19303f67 and 3217e15b (MIT); c65a2c9e (Apache-2.0)|MIT and Apache-2.0|repo:Sources/EnviousWispr/Resources/dflash-mlx-LICENSES.txt|https://github.com/bstnxbt/dflash-mlx|"
  # #4473: the DFlash method and its reference code (Z Lab, arXiv:2602.06036), which dflash-mlx ports.
  "DFlash (Z Lab; reference code of the method that dflash-mlx ports)|07ebd93d|MIT|repo:Sources/EnviousWispr/Resources/DFlash-LICENSE.txt|https://github.com/z-lab/dflash|"
  "swift-numerics|1.1.1|Apache-2.0|swift-numerics/LICENSE.txt|https://github.com/apple/swift-numerics|swift-numerics"
  # #1741: test-only — the freeze test's Swift parser. Never linked into the
  # shipped app (Package.swift depends on it solely from the EnviousWisprTests
  # test target). Credited anyway: the coverage cross-check keys off
  # Package.resolved, which cannot distinguish a test-only pin, and
  # over-attributing costs nothing while under-attributing is the real risk.
  "swift-syntax|603.0.2|Apache-2.0|swift-syntax/LICENSE.txt|https://github.com/swiftlang/swift-syntax|swift-syntax"
  "fastcluster (bundled in FluidAudio)|n/a|BSD-2-Clause|FluidAudio/ThirdPartyLicenses/fastcluster-LICENSE.md|https://github.com/dmuellner/fastcluster|"
  "VBx (bundled in FluidAudio)|n/a|Apache-2.0|FluidAudio/ThirdPartyLicenses/vbx-LICENSE.md|https://github.com/BUTSpeechFIT/VBx|"
  # #1981: at fork pin bf9fe27f, FluidAudio's target statically links the
  # prebuilt NemoTextProcessing xcframework (text-processing-rs v0.3.0). Its
  # aggregate license file carries the NVIDIA NeMo Text Processing, rustfst,
  # and Rust-crate attributions the binary embeds. Empty identity — a binary
  # target inside FluidAudio, not its own SwiftPM pin.
  # #3546: no longer linked. Package.swift declares FluidAudio with an explicit trait
  # list that leaves out `NemoTextProcessing` and its binary target, so the row is
  # removed. #4483: the list is `["Diarizer"]` (a trait since upstream v0.18.0); its
  # bundled fastcluster and VBx are the two rows above. The guard below fails if the
  # list becomes anything else, because `NemoTextProcessing` and `TTS` would link
  # components these notices do not carry.
  "PLCrashReporter + protobuf-c (bundled in PostHog)|n/a|MIT / Apache-2.0 / BSD-2-Clause|posthog-ios/vendor/PHPLCrashReporter/LICENSE|https://github.com/microsoft/plcrashreporter|"
  "libwebp (bundled in PostHog)|n/a|BSD-3-Clause|posthog-ios/vendor/libwebp/COPYING|https://chromium.googlesource.com/webm/libwebp|"
  # llama.cpp is NOT a SwiftPM dep — the bundled llama-server binary is built
  # from a pinned commit (see Sources/EnviousWispr/Resources/
  # llama-server-PROVENANCE.md); its MIT license text is vendored in-repo,
  # hence the repo: path scheme (#1271 Codex code-diff r6).
  "llama.cpp (bundled llama-server binary)|fdb1db87|MIT|repo:Sources/EnviousWispr/Resources/llama-server-LICENSE.txt|https://github.com/ggml-org/llama.cpp|"
  # #3735, #5414: transcribe.cpp is a SwiftPM BINARY target (CTranscribe.framework, built from
  # our fork saurabhav88/transcribe.cpp at d0755029, release ew-5414-v0.6.0.1), so it has no
  # .build/checkouts source; its MIT text and the texts of the three components it vendors
  # and links (ggml, miniz, Silero VAD) are copied verbatim from the fork beside the other
  # vendored licences (the repo: scheme, as for llama.cpp above); v0.6.0 left all four texts
  # byte-identical. Its compiled-in SLEEF ports are credited after this list (inline text).
  "transcribe.cpp (bundled CTranscribe.framework)|d0755029 (fork saurabhav88/transcribe.cpp of v0.6.0)|MIT|repo:Sources/EnviousWispr/Resources/transcribe-cpp-LICENSE.txt|https://github.com/saurabhav88/transcribe.cpp|"
  "ggml (bundled in CTranscribe.framework)|n/a|MIT|repo:Sources/EnviousWispr/Resources/transcribe-cpp-ggml-LICENSE.txt|https://github.com/ggml-org/ggml|"
  "miniz (bundled in CTranscribe.framework)|n/a|MIT|repo:Sources/EnviousWispr/Resources/transcribe-cpp-miniz-LICENSE.txt|https://github.com/richgel999/miniz|"
  "Silero VAD (bundled in CTranscribe.framework)|n/a|MIT|repo:Sources/EnviousWispr/Resources/transcribe-cpp-silero-vad-LICENSE.txt|https://github.com/snakers4/silero-vad|"
  # #4355: the meeting echo cleaner is a SwiftPM BINARY target (CWebRTCAEC.framework, built by
  # Vendor/webrtc-aec/build-xcframework.sh from upstream webrtc-audio-processing v2.1 846fe90 and
  # served from our R2 bucket), so it has no .build/checkouts source. Its BSD-3 text, the WebRTC
  # patent grant, abseil (Apache-2.0, statically linked) and the third-party code vendored in
  # the upstream tree are copied verbatim from that commit (the repo: scheme, as above).
  "webrtc-audio-processing (bundled CWebRTCAEC.framework)|v2.1 (846fe90a)|BSD-3-Clause|repo:Sources/EnviousWispr/Resources/webrtc-aec-LICENSE.txt|https://gitlab.freedesktop.org/pulseaudio/webrtc-audio-processing|"
  "WebRTC patent grant (bundled in CWebRTCAEC.framework)|n/a|Patent grant|repo:Sources/EnviousWispr/Resources/webrtc-aec-PATENTS.txt|https://webrtc.googlesource.com/src|"
  "Abseil (bundled in CWebRTCAEC.framework)|20240722.0|Apache-2.0|repo:Sources/EnviousWispr/Resources/webrtc-aec-abseil-LICENSE.txt|https://github.com/abseil/abseil-cpp|"
  "PFFFT (bundled in CWebRTCAEC.framework)|n/a|BSD-like|repo:Sources/EnviousWispr/Resources/webrtc-aec-pffft-LICENSE.txt|https://bitbucket.org/jpommier/pffft|"
  "RNNoise (bundled in CWebRTCAEC.framework)|n/a|BSD-3-Clause|repo:Sources/EnviousWispr/Resources/webrtc-aec-rnnoise-LICENSE.txt|https://github.com/xiph/rnnoise|"
  "Ooura FFT (bundled in CWebRTCAEC.framework)|n/a|Ooura licence|repo:Sources/EnviousWispr/Resources/webrtc-aec-ooura-LICENSE.txt|http://www.kurims.kyoto-u.ac.jp/~ooura/fft.html|"
  "spl_sqrt_floor (bundled in CWebRTCAEC.framework)|n/a|Public domain grant|repo:Sources/EnviousWispr/Resources/webrtc-aec-spl-sqrt-floor-LICENSE.txt|https://webrtc.googlesource.com/src|"
  "Olesen FFT (bundled in CWebRTCAEC.framework)|n/a|Permissive notice|repo:Sources/EnviousWispr/Resources/webrtc-aec-fft-LICENSE.txt|https://webrtc.googlesource.com/src|"
  # #1413: mediaremote-adapter is NOT a SwiftPM dep either — the framework is
  # built from the pinned upstream commit and committed at Vendor/ with its perl script
  # (Sources/EnviousWispr/Resources/mediaremote-adapter-PROVENANCE.md); its
  # BSD-3 text is vendored in-repo beside it.
  "mediaremote-adapter (bundled MediaRemoteAdapter.framework + mediaremote-adapter.pl)|v0.7.7 (e3ff5021)|BSD-3-Clause|repo:Sources/EnviousWispr/Resources/mediaremote-adapter-LICENSE.txt|https://github.com/ungive/mediaremote-adapter|"
  # #1224: the bundled Silero VAD CoreML model. Not a SwiftPM dep (a
  # committed binary asset, same as llama-server above) — MIT-licensed by
  # the Silero Team, converted to CoreML by FluidInference; vendored
  # license text is the canonical one from the upstream silero-vad repo
  # (the CoreML conversion repo itself ships no separate LICENSE file).
  "Silero VAD (bundled CoreML model, converted by FluidInference)|v6.0.0|MIT|repo:Sources/EnviousWispr/Resources/silero-vad-coreml-LICENSE.txt|https://huggingface.co/FluidInference/silero-vad-coreml|"
  # #2809: the four bundled offline speaker-diarization CoreML models
  # (Segmentation/FBank/Embedding/PldaRho) plus their PLDA parameters JSON.
  # Not a SwiftPM dep — a committed data asset, same shape as the Silero VAD
  # entry above. The parent models (pyannote,
  # WeSpeaker) are CC-BY-4.0, distinct from every other entry here (which are
  # all MIT/Apache-2.0), so the vendored file carries the CC-BY-4.0 text and
  # the required source/citation attribution, not just a bare license file.
  "Speaker diarization models (bundled CoreML, converted by FluidInference)|1ed7a662|CC-BY-4.0|repo:Sources/EnviousWispr/Resources/speaker-models-LICENSE.txt|https://huggingface.co/FluidInference/speaker-diarization-coreml|"
  # #3124: the bundled American-to-British spelling table (british-spelling.json) is
  # generated from VarCon by scripts/generate-british-spelling.py. Not a SwiftPM dep, a
  # committed data asset; VarCon's copyright and permission notices are vendored verbatim
  # beside the table.
  "VarCon (American/British spelling data, bundled as british-spelling.json)|2020.12.07|Permissive (Atkinson and Titze permission notices; Ispell BSD-style licence)|repo:Sources/EnviousWisprPostProcessing/Resources/varcon-LICENSE.txt|http://wordlist.aspell.net/|"
  # #5620: the ordinary English word list the spoken email rule reads (ordinary-words.txt) is
  # generated from SCOWL by scripts/generate-ordinary-words.py. Same project and same shape as
  # the VarCon entry above; SCOWL's copyright and permission notices are vendored verbatim.
  "SCOWL (ordinary English word list, bundled as ordinary-words.txt)|2020.12.07|Permissive (Atkinson permission notice and the notices of its sources)|repo:Sources/EnviousWisprPostProcessing/Resources/scowl-LICENSE.txt|http://wordlist.aspell.net/|"
  # #1677: the German number data in Sources/EnviousWisprPostProcessing/Generated/GermanNumberData.swift
  # is generated offline by scripts/itn/generate.py from these two pinned upstream data sets. Not
  # SwiftPM deps, committed data (no code from either is included); each upstream licence is kept
  # verbatim beside its pinned source files under scripts/itn/sources/.
  # #1677: phone-number validation and formatting for the language cleanup passes. The metadata
  # is Google libphonenumber's, shipped inside PhoneNumberKit and copied byte for byte into
  # EnviousWisprPostProcessing/Resources (LanguagePhoneMetadata); its Apache-2.0 text is vendored
  # beside that copy, hence the repo: path.
  "PhoneNumberKit|5.0.11|MIT|PhoneNumberKit/LICENSE|https://github.com/PhoneNumberKit/PhoneNumberKit|phonenumberkit"
  "libphonenumber phone-number metadata (bundled in PhoneNumberKit, copied into the app's cleanup resources)|v9.0.40 (9d77a671)|Apache-2.0|repo:Sources/EnviousWisprPostProcessing/Resources/libphonenumber-LICENSE.txt|https://github.com/google/libphonenumber|"
  "NeMo text-processing (German number word lists, lexical data only)|r1.2.0 (7efa127d)|Apache-2.0|repo:scripts/itn/sources/nemo/LICENSE|https://github.com/NVIDIA/NeMo-text-processing|"
  "Unicode CLDR (German rule-based number format data, lexical data only)|release-48-2 (11299982)|Unicode-3.0 (Unicode License v3)|repo:scripts/itn/sources/cldr/LICENSE|https://github.com/unicode-org/cldr|"
  # #4528: the Setup closing film's app logos (Resources/app-logo-*.png) are rendered from
  # SVGL's SVG files by scripts/design/fetch-app-logos.py at this pinned commit. The marks
  # belong to their owners; SVGL's MIT licence is vendored beside the pictures.
  "SVGL (brand logo SVGs, rendered as the Setup film's app logos; the marks belong to their owners)|90f6de70|MIT|repo:Sources/EnviousWisprAppKit/Resources/svgl-LICENSE.txt|https://github.com/pheralb/svgl|"
)

# --- Cross-check the DIRECT-dep coverage against Package.resolved (Codex #2) ---
# Hard-fail if Package.resolved lists a direct dependency this generator does not
# cover (a new/renamed dep would otherwise ship with no attribution), or if this
# list names a dep that is no longer resolved. Version drift is a soft warning
# (a bump rarely changes the license text, only the displayed version).
RESOLVED="${PROJ_ROOT}/Package.resolved"
test -f "$RESOLVED" || { echo "error: $RESOLVED not found." >&2; exit 1; }
# identity<TAB>version map from Package.resolved (version = semver or revision).
resolved_map="$(python3 -c "
import json
d=json.load(open('$RESOLVED'))
for p in d.get('pins',[]):
    st=p.get('state',{})
    v=st.get('version') or st.get('revision','')
    print(p['identity']+'\t'+v)
")"
resolved_ids="$(cut -f1 <<< "$resolved_map" | sort)"
covered_ids=""
for entry in "${COMPONENTS[@]}"; do
  IFS='|' read -r _ _ _ _ _ ident <<< "$entry"
  [[ -n "$ident" ]] && covered_ids+="${ident}"$'\n'
done
miss=0
# Coverage: every resolved direct dep must have an entry here (else it would
# ship with no attribution).
while IFS= read -r rid; do
  [[ -z "$rid" ]] && continue
  if ! grep -qxF "$rid" <<< "$covered_ids"; then
    echo "error: Package.resolved has direct dep '$rid' with NO entry in this generator — add its license + notice." >&2
    miss=1
  fi
done <<< "$resolved_ids"
while IFS= read -r cid; do
  [[ -z "$cid" ]] && continue
  if ! grep -qxF "$cid" <<< "$resolved_ids"; then
    echo "warning: generator lists '$cid' but Package.resolved no longer has it — remove its entry." >&2
  fi
done <<< "$covered_ids"
# Version sync: a resolved direct dep that was bumped without updating this list
# (and the notices) is a hard fail, not just stale display (cloud review #2).
for entry in "${COMPONENTS[@]}"; do
  IFS='|' read -r _ cversion _ _ _ ident <<< "$entry"
  [[ -z "$ident" ]] && continue
  rv="$(awk -F'\t' -v id="$ident" '$1==id{print $2}' <<< "$resolved_map")"
  [[ -z "$rv" ]] && continue   # not resolved (handled by coverage above)
  if [[ "$cversion" != *"${rv:0:8}"* ]]; then
    echo "error: '$ident' version drift — Package.resolved has '${rv}' but generator lists '${cversion}'. Update the generator + regenerate the notices." >&2
    miss=1
  fi
done
# #3546: the NemoTextProcessing row was removed because Package.swift opts out of
# FluidAudio's default trait. If that opt-out is gone, the binary is linked again
# and would ship without its attribution.
if ! python3 - "$PROJ_ROOT" <<'PY'
import json
import subprocess
import sys

root = sys.argv[1]
result = subprocess.run(
    ["swift", "package", "dump-package", "--package-path", root],
    check=True,
    capture_output=True,
    text=True,
)
package = json.loads(result.stdout)

def strings(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for child in value.values():
            yield from strings(child)
    elif isinstance(value, list):
        for child in value:
            yield from strings(child)

def trait_fields(value):
    if isinstance(value, dict):
        for key, child in value.items():
            if key == "traits":
                yield child
            else:
                yield from trait_fields(child)
    elif isinstance(value, list):
        for child in value:
            yield from trait_fields(child)

urls = {
    "https://github.com/saurabhav88/FluidAudio",
    "https://github.com/saurabhav88/FluidAudio.git",
}
dependencies = package["dependencies"]
matches = [
    dependency for dependency in dependencies
    if urls.intersection(strings(dependency))
]
if len(matches) != 1:
    raise SystemExit("expected exactly one FluidAudio fork dependency")
fields = list(trait_fields(matches[0]))
if fields != [[{"name": "Diarizer"}]]:
    raise SystemExit("FluidAudio traits must be exactly [\"Diarizer\"]")
PY
then
  echo "error: cannot verify FluidAudio's trait opt-out. Restore the opt-out or its notices attribution." >&2
  miss=1
fi
[[ "$miss" -eq 1 ]] && exit 1

# --check (release gate): verify the COMMITTED notices file actually carries each
# covered component's name + license + source URL (not just the name — cloud
# review #2). Needs no checkouts, so it runs on the release path.
if [[ "$MODE" == "check" ]]; then
  NOTICES="${PROJ_ROOT}/THIRD-PARTY-NOTICES.txt"
  test -f "$NOTICES" || { echo "error: $NOTICES missing — run the generator." >&2; exit 1; }
  stale=0
  for entry in "${COMPONENTS[@]}"; do
    IFS='|' read -r name cversion license _ url _ <<< "$entry"
    # Include the version: a dep bumped in this list (version-sync passes) but
    # NOT regenerated into the notices is caught here, because the committed
    # notices still carry the OLD version string (cloud review r2 #6).
    for needle in "$name" "$cversion" "$license" "$url"; do
      if ! grep -qF "$needle" "$NOTICES"; then
        echo "error: THIRD-PARTY-NOTICES.txt is missing '$needle' (component '$name') — regenerate it (scripts/ci/gen-third-party-notices.sh > THIRD-PARTY-NOTICES.txt)." >&2
        stale=1
      fi
    done
  done
  [[ "$stale" -eq 1 ]] && exit 1

  # The S1-mini section is appended after the COMPONENTS loop, so the loop
  # above cannot see it. Its naming term is a LICENCE REQUIREMENT, not a
  # nicety: the model must be identified as "S1-mini" by "Superwhisper" with
  # that exact capitalisation wherever it appears. Checked here so regenerating
  # without it fails the release gate rather than shipping quietly.
  # #3482: multilingual-e5-small's attribution is appended after the S1 section (same
  # reason), so the gate names it too; #5556 adds electra-small-discriminator's and
  # deberta-v3-xsmall's, #5673 the dictionary model's and its word list's.
  # #4355 PR C: OpenMDW-1.1 requires its text and the notices of origin with the
  # speaker model, so the gate names the model, NVIDIA's origin and the agreement.
  for needle in 'SLEEF by Naoki Shibata and contributors (functions ported into CTranscribe.framework)' 'Boost Software License - Version 1.0 - August 17th, 2003' 'https://github.com/shibatch/sleef' 'Qwen3.5 by Alibaba Cloud (base of the EG-1 polish models' 'z-lab/Qwen3.5-4B-DFlash' 'Moonlight556/Qwen3.5-0.8B-DFlash' 'Gemma 4 12B It by Google LLC (base of the EG-M meeting summary model' 'https://huggingface.co/google/gemma-4-12b-it' 'Unsloth' 'egm-12b-biz-dpo-v2-lora.gguf' 'S1-mini by Superwhisper' '"S1-mini" by "Superwhisper"' 'multilingual-e5-small by Microsoft Corporation (base of the Settings search encoder' 'multilingual-e5-small by Microsoft Corporation (base of the dictionary model and its tokenizer' 'words.bin, the word frequency list of the dictionary model' 'by Robyn Speer' 'electra-small-discriminator by Google LLC' 'deberta-v3-xsmall by Microsoft Corporation' 'nvidia/Nemotron-3-Diarization by NVIDIA, OpenMDW-1.1' 'OpenMDW License Agreement, version 1.1'; do
    if ! grep -qF "$needle" "$NOTICES"; then
      echo "error: THIRD-PARTY-NOTICES.txt is missing '$needle' — regenerate it (scripts/ci/gen-third-party-notices.sh > THIRD-PARTY-NOTICES.txt)." >&2
      stale=1
    fi
  done
  [[ "$stale" -eq 1 ]] && exit 1

  # #1487: EnviousWisprAppKit/Resources carries a SECOND copy of LICENSE +
  # THIRD-PARTY-NOTICES.txt (bundled via Bundle.module for the in-app Open
  # Source Licenses screen — the release DMG's Contents/Resources/Licenses
  # copy is a separate, release-only step and can't cover dev/CI builds).
  # Root stays the single generation source; this catches the mirror going
  # stale after either file is edited/regenerated without the copy following.
  APPKIT_RES="${PROJ_ROOT}/Sources/EnviousWisprAppKit/Resources"
  if ! diff -q "${PROJ_ROOT}/LICENSE" "${APPKIT_RES}/GPL-3.0.txt" >/dev/null 2>&1; then
    echo "error: ${APPKIT_RES}/GPL-3.0.txt is stale vs LICENSE — cp LICENSE ${APPKIT_RES}/GPL-3.0.txt" >&2
    stale=1
  fi
  if ! diff -q "$NOTICES" "${APPKIT_RES}/THIRD-PARTY-NOTICES.txt" >/dev/null 2>&1; then
    echo "error: ${APPKIT_RES}/THIRD-PARTY-NOTICES.txt is stale vs THIRD-PARTY-NOTICES.txt — cp THIRD-PARTY-NOTICES.txt ${APPKIT_RES}/THIRD-PARTY-NOTICES.txt" >&2
    stale=1
  fi
  [[ "$stale" -eq 1 ]] && exit 1

  echo "third-party notices verified (${#COMPONENTS[@]} components: coverage + version sync vs Package.resolved + name/license/url in committed notices; AppKit Resources mirror in sync)"
  exit 0
fi

# generation path needs the resolved checkouts to cat the license texts
if [[ ! -d "$CO" ]]; then
  echo "error: ${CO} not found — run a build/resolve first so the checkouts exist." >&2
  exit 1
fi

printf 'THIRD-PARTY NOTICES — EnviousWispr\n'
printf '==================================\n\n'
printf 'EnviousWispr itself is licensed under the GNU GPL version 3 (see LICENSE).\n'
printf 'It bundles the following third-party components, each under its own\n'
printf 'license. The required copyright and permission notices follow.\n'
printf 'None of these components is GPL/LGPL-licensed.\n\n'

for entry in "${COMPONENTS[@]}"; do
  IFS='|' read -r name version license relpath url _ident <<< "$entry"
  # repo:-prefixed paths resolve against the repo root (vendored license
  # texts for non-SwiftPM components, e.g. the built llama-server binary);
  # everything else resolves under .build/checkouts as before.
  if [[ "$relpath" == repo:* ]]; then
    lf="${PROJ_ROOT}/${relpath#repo:}"
  else
    lf="${CO}/${relpath}"
  fi
  if [[ ! -f "$lf" ]]; then
    echo "error: license file not found: ${lf}" >&2
    exit 1
  fi
  printf -- '--------------------------------------------------------------------------------\n'
  printf '%s\n' "$name"
  printf '  Version: %s\n' "$version"
  printf '  License: %s\n' "$license"
  printf '  Source:  %s\n' "$url"
  printf -- '--------------------------------------------------------------------------------\n\n'
  cat "$lf"
  printf '\n\n'
done

# #5414: transcribe.cpp v0.6.0 compiles in scalar ports of SLEEF's single-precision functions
# (src/arch/nemotron3_diar/torch_logf.h, whose header names SLEEF's copyright and licence, and
# src/arch/cohere_v2/align.cpp), so its results match PyTorch bit for bit. SLEEF is Boost
# Software License 1.0. The text below is SLEEF's own LICENSE.txt
# (https://github.com/shibatch/sleef, commit 7623d6cf), inline because it has no vendored copy.
# The licence excuses object code, but crediting compiled-in code is this file's rule.
cat <<'SLEEF_NOTICE'
--------------------------------------------------------------------------------
SLEEF by Naoki Shibata and contributors (functions ported into CTranscribe.framework)
  Version: n/a (scalar ports in transcribe.cpp v0.6.0)
  License: BSL-1.0
  Source:  https://github.com/shibatch/sleef
--------------------------------------------------------------------------------

Boost Software License - Version 1.0 - August 17th, 2003

Permission is hereby granted, free of charge, to any person or organization
obtaining a copy of the software and accompanying documentation covered by
this license (the "Software") to use, reproduce, display, distribute,
execute, and transmit the Software, and to prepare derivative works of the
Software, and to permit third-parties to whom the Software is furnished to
do so, all subject to the following:

The copyright notices in the Software and this entire statement, including
the above license grant, this restriction and the following disclaimer,
must be included in all copies of the Software, in whole or in part, and
all derivative works of the Software, unless such copies or derivative
works are solely in the form of machine-executable object code generated by
a source language processor.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE, TITLE AND NON-INFRINGEMENT. IN NO EVENT
SHALL THE COPYRIGHT HOLDERS OR ANYONE DISTRIBUTING THE SOFTWARE BE LIABLE
FOR ANY DAMAGES OR OTHER LIABILITY, WHETHER IN CONTRACT, TORT OR OTHERWISE,
ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
DEALINGS IN THE SOFTWARE.


SLEEF_NOTICE

printf -- '--------------------------------------------------------------------------------\n'
printf 'Speech recognition model (downloaded at runtime, NOT bundled in this DMG)\n'
printf -- '--------------------------------------------------------------------------------\n\n'
# #3546: Parakeet Ultra is CC-BY-4.0 and we SERVE its bytes (models.enviouswispr.com,
# Hugging Face as backup), so the attribution names every contributor in the chain,
# their sources and the licence, and says what our transport does to the bytes.
printf 'Parakeet Ultra (CoreML)\n'
printf '  Version: Hugging Face revision 95eaa59a (FluidInference/parakeet-ultra-coreml)\n'
printf '  License: CC-BY-4.0 (https://creativecommons.org/licenses/by/4.0/)\n'
printf '  Source:  https://huggingface.co/FluidInference/parakeet-ultra-coreml\n\n'
printf 'EnviousWispr downloads this speech model on first use, or in the background\n'
printf 'for existing users; it is not distributed inside this disk image. The files\n'
printf 'are served from models.enviouswispr.com, with the Hugging Face revision above\n'
printf 'as a backup source. Attribution:\n'
printf '  - Base model: nvidia/parakeet-tdt-0.6b-v3 by NVIDIA, CC-BY-4.0\n'
printf '    (https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3)\n'
printf '  - Post-training: moondream/parakeet-ultra by moondream, CC-BY-4.0\n'
printf '    (https://huggingface.co/moondream/parakeet-ultra)\n'
printf '  - Core ML conversion: FluidInference/parakeet-ultra-coreml by FluidInference,\n'
printf '    CC-BY-4.0 (https://huggingface.co/FluidInference/parakeet-ultra-coreml)\n'
printf 'Envious Labs did not modify the model. To fit our download cache, the encoder\n'
printf 'weights file is transferred in two pieces that the app joins back together;\n'
printf 'the installed file is byte-identical to the publisher'"'"'s file and is checked\n'
printf 'against its published SHA-256 before use.\n\n'
printf 'Earlier versions used Parakeet TDT 0.6B v3 (CoreML), CC-BY-4.0, from\n'
printf 'https://huggingface.co/FluidInference/parakeet-tdt-0.6b-v3-coreml (base model\n'
printf 'nvidia/parakeet-tdt-0.6b-v3 by NVIDIA). An existing copy keeps working until\n'
printf 'Parakeet Ultra is ready, and is then removed.\n'

# #3735: the transcribe.cpp Whisper models are SERVED by us (models.enviouswispr.com, the
# pinned Hugging Face revisions as backup). The weights are OpenAI's (MIT); the GGUF
# conversion repositories declare Apache-2.0, so both texts ship, cat'd from vendored files
# beside the other licences. Not active until the engine swap (#3735 PR-B) registers them.
WHISPER_MIT="${PROJ_ROOT}/Sources/EnviousWispr/Resources/whisper-openai-LICENSE.txt"
WHISPER_APACHE="${PROJ_ROOT}/Sources/EnviousWispr/Resources/whisper-gguf-conversion-APACHE-2.0.txt"
for f in "$WHISPER_MIT" "$WHISPER_APACHE"; do
  [[ -f "$f" ]] || { echo "error: missing $f" >&2; exit 1; }
done
printf '\n'
printf 'OpenAI Whisper large-v3-turbo and Whisper small (GGUF Q8_0)\n'
printf '  Version: handy-computer/whisper-large-v3-turbo-gguf revision 5eaf945c,\n'
printf '           handy-computer/whisper-small-gguf revision a2073177\n'
printf '  License: MIT (OpenAI Whisper weights); Apache-2.0 (GGUF conversion repositories)\n'
printf '  Source:  https://huggingface.co/handy-computer/whisper-large-v3-turbo-gguf\n'
printf '           https://huggingface.co/handy-computer/whisper-small-gguf\n\n'
printf 'EnviousWispr downloads these models when the multilingual Whisper engine or the\n'
printf 'Universal live preview is used; they are not distributed inside this disk image.\n'
printf 'The files are served from models.enviouswispr.com, with the Hugging Face\n'
printf 'revisions above as backup sources. Envious Labs did not modify the models. The\n'
printf 'large model is transferred in three pieces that the app joins back together;\n'
printf 'the installed file is byte-identical to the publisher'"'"'s file and is checked\n'
printf 'against its published SHA-256 before use.\n\n'
printf 'OpenAI Whisper licence:\n\n'
cat "$WHISPER_MIT"
printf '\nGGUF conversion repositories licence:\n\n'
cat "$WHISPER_APACHE"

# #5414: the two Cohere speech models are SERVED by us too, so Apache-2.0 section 4a owes the
# reader the licence text. It is the text printed just above for the Whisper conversions.
printf '\n'
printf 'Cohere Transcribe 2 and Cohere Transcribe 2 Nano (GGUF Q4_K_M and Q5_K_M)\n'
printf '  Version: handy-computer/cohere-transcribe-2.0-gguf revision c5ee570b,\n'
printf '           handy-computer/cohere-transcribe-2.0-nano-gguf revision e964315c\n'
printf '  License: Apache-2.0 (model weights and GGUF conversion repositories)\n'
printf '  Source:  https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf\n'
printf '           https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf\n\n'
printf 'EnviousWispr downloads a Cohere model when a person chooses it; neither is\n'
printf 'distributed inside this disk image. The files are served from\n'
printf 'models.enviouswispr.com, with the Hugging Face revisions above as backup\n'
printf 'sources. Original models: CohereLabs/cohere-transcribe-2.0 and\n'
printf 'CohereLabs/cohere-transcribe-2.0-nano by Cohere Labs. Envious Labs did not\n'
printf 'modify the models: each is transferred in pieces that the app joins back\n'
printf 'together, and the installed file is checked against its published SHA-256\n'
printf 'before use. The Apache License 2.0 text is the one printed directly above.\n'

# #4355 PR C: the live meeting speaker model is SERVED by us (models.enviouswispr.com, the
# pinned Hugging Face revision as backup). OpenMDW-1.1 requires a copy of the agreement and
# the notices of origin to travel with any distribution, so both ship here.
SPEAKER_LIVE_LICENSE="${PROJ_ROOT}/Sources/EnviousWispr/Resources/nemotron3-diarization-OpenMDW-1.1-LICENSE.txt"
[[ -f "$SPEAKER_LIVE_LICENSE" ]] || { echo "error: missing $SPEAKER_LIVE_LICENSE" >&2; exit 1; }
printf '\n'
printf 'Nemotron 3 Diarization (CoreML, live meeting speaker labels)\n'
printf '  Version: Hugging Face revision 25a90f97 (FluidInference/nemotron-3-diarization-coreml)\n'
printf '  License: OpenMDW-1.1 (https://github.com/OpenMDW/OpenMDW/blob/main/1.1/LICENSE.OpenMDW-1.1)\n'
printf '  Source:  https://huggingface.co/FluidInference/nemotron-3-diarization-coreml\n\n'
printf 'EnviousWispr downloads this speaker model for live speaker labels in EnviousMeet;\n'
printf 'it is not distributed inside this disk image. The files are served from\n'
printf 'models.enviouswispr.com, with the Hugging Face revision above as a backup\n'
printf 'source. Notices of origin:\n'
printf '  - Model: nvidia/Nemotron-3-Diarization by NVIDIA, OpenMDW-1.1\n'
printf '    (https://huggingface.co/nvidia/Nemotron-3-Diarization)\n'
printf '  - Core ML conversion: FluidInference/nemotron-3-diarization-coreml by Fluid\n'
printf '    Inference, OpenMDW-1.1\n'
printf 'Envious Labs did not modify the model. The installed files are byte-identical\n'
printf 'to the publisher'"'"'s files and are checked against their SHA-256 before use.\n\n'
cat "$SPEAKER_LIVE_LICENSE"
printf '\n'

# S1-mini is, like Parakeet Ultra above, SERVED by us from models.enviouswispr.com
# rather than by its publisher, which makes us a redistributor under
# Apache-2.0 section 4. That owes recipients a copy of the licence (4a) and the
# NOTICE attributions (4d). The text is CAT'd from the same bundled resources
# the app ships, never restated, so this section cannot drift away from them.
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'S1-mini by Superwhisper (polish model, downloaded at runtime from Envious Labs)\n'
printf '  Version: 1.0 (Hugging Face revision 34add00a)\n'
printf '  License: Apache-2.0, plus a naming term\n'
printf '  Source:  https://huggingface.co/superwhisper/s1-mini-GGUF\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'EnviousWispr downloads S1-mini only when a user selects it. The file is\n'
printf 'served from models.enviouswispr.com and is byte-identical to the publisher\n'
printf 'build; it is not distributed inside this disk image. Because Envious Labs\n'
printf 'serves those bytes, the full licence and notice follow.\n\n'
printf 'EnviousWispr also displays the Superwhisper logo to identify this model in\n'
printf 'its engine picker. That mark is a trademark of Superwhisper and is NOT\n'
printf 'covered by the Apache licence below, whose section 6 reserves trade names\n'
printf 'and marks. It is used only to say whose model this is, which is the\n'
printf 'reasonable and customary use that section 6 permits. The artwork is\n'
printf 'unmodified from the SVG Superwhisper publishes, rendered in a single\n'
printf 'colour to match the surrounding interface.\n\n'
S1_NOTICE="${PROJ_ROOT}/Sources/EnviousWispr/Resources/S1-MINI-NOTICE.txt"
S1_LICENSE="${PROJ_ROOT}/Sources/EnviousWispr/Resources/S1-MINI-LICENSE.txt"
for f in "$S1_NOTICE" "$S1_LICENSE"; do
  if [[ ! -f "$f" ]]; then
    echo "error: S1-mini licence text not found: ${f}" >&2
    exit 1
  fi
done
cat "$S1_NOTICE"
printf '\n'
cat "$S1_LICENSE"
printf '\n'

# #3482: the Settings search meaning model. Envious Labs fine-tuned it on the Settings search
# keywords, but its base is multilingual-e5-small (Microsoft; MIT), and its tokenizer vocabulary,
# normalizer table and segmentation scores ship inside this disk image (the compact tokenizer.unigram
# is built from the model's own tokenizer.json). The MIT text is reproduced here in full: the
# model card's license field is `mit` and the project that releases the E5 models
# (https://github.com/microsoft/unilm) carries this exact text and copyright line.
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'multilingual-e5-small by Microsoft Corporation (base of the Settings search encoder and its tokenizer, bundled in this disk image)\n'
printf '  License: MIT\n'
printf '  Source:  https://huggingface.co/intfloat/multilingual-e5-small\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'EnviousWispr bundles a small on-device model that matches what you type in\n'
printf 'Settings search to the right setting. Envious Labs fine-tuned it from\n'
printf 'multilingual-e5-small and converted it to Core ML; its tokenizer data (the\n'
printf 'vocabulary and normalization table) comes from the same model.\n\n'
printf 'The MIT License (MIT)\n\n'
printf 'Copyright (c) Microsoft Corporation\n\n'
printf 'Permission is hereby granted, free of charge, to any person obtaining a copy\n'
printf 'of this software and associated documentation files (the "Software"), to deal\n'
printf 'in the Software without restriction, including without limitation the rights\n'
printf 'to use, copy, modify, merge, publish, distribute, sublicense, and/or sell\n'
printf 'copies of the Software, and to permit persons to whom the Software is\n'
printf 'furnished to do so, subject to the following conditions:\n\n'
printf 'The above copyright notice and this permission notice shall be included in all\n'
printf 'copies or substantial portions of the Software.\n\n'
printf 'THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR\n'
printf 'IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,\n'
printf 'FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE\n'
printf 'AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER\n'
printf 'LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,\n'
printf 'OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE\n'
printf 'SOFTWARE.\n'

# #5673: the dictionary model and its word list, both inside this disk image. The model is
# fine-tuned from multilingual-e5-small (MIT), whose text is printed in the section above.
# `words.bin` (scripts/dictionary-judge/build.py) is an adapted table of CC BY-SA 4.0 data, so
# the table is under CC BY-SA 4.0 too. The credits under it are the ones wordfreq's NOTICE.md
# asks for (https://github.com/rspeer/wordfreq/blob/master/NOTICE.md).
cat <<'DICTIONARY_NOTICE'

--------------------------------------------------------------------------------
multilingual-e5-small by Microsoft Corporation (base of the dictionary model and its tokenizer, bundled in this disk image)
  License: MIT
  Source:  https://huggingface.co/intfloat/multilingual-e5-small
--------------------------------------------------------------------------------

EnviousWispr bundles a small on-device model that decides if a corrected word
is one to learn, and if a learned word was meant. Envious Labs changed
multilingual-e5-small for it: its tokenizer has fewer word pieces, the model is
trained for these two questions, its weights are stored in 8 bits and it is
converted to Core ML. Copyright (c) Microsoft Corporation. The MIT License text
is reproduced in full in the section directly above.

--------------------------------------------------------------------------------
words.bin, the word frequency list of the dictionary model (bundled in this disk image)
  License: CC BY-SA 4.0 (https://creativecommons.org/licenses/by-sa/4.0/)
  Source:  https://github.com/rspeer/wordfreq
           https://www.wikipedia.org
--------------------------------------------------------------------------------

The list is made from word frequency data of the Python package wordfreq
(https://github.com/rspeer/wordfreq, data under CC BY-SA 4.0, by Robyn Speer and
the contributors named there) and from word counts of Wikipedia articles
(CC BY-SA 4.0, by the Wikipedia contributors).

Changes: Envious Labs changed the data. It joined the counts, left out rare
words, rounded the counts and stored a hash in place of each word. The list
words.bin itself is licensed under CC BY-SA 4.0
(https://creativecommons.org/licenses/by-sa/4.0/).

wordfreq is Copyright 2022 Robyn Speer. Its notice file gives these credits
for its data:
  - Google Books Ngrams (http://books.google.com/ngrams) and Google Books
    Syntactic Ngrams
    (http://commondatastorage.googleapis.com/books/syntactic-ngrams/index.html)
  - The Leeds Internet Corpus, from the University of Leeds Centre for
    Translation Studies (http://corpus.leeds.ac.uk/list.html)
  - Wikipedia, the free encyclopedia (http://www.wikipedia.org)
  - ParaCrawl, a multilingual Web crawl (https://paracrawl.eu)
  - OPUS OpenSubtitles 2018 (http://opus.nlpl.eu/OpenSubtitles.php), whose data
    originates from the OpenSubtitles project (http://www.opensubtitles.org/)
  - SUBTLEX-US, SUBTLEX-UK, SUBTLEX-CH, SUBTLEX-DE and SUBTLEX-NL, created by
    Marc Brysbaert et al. and available at
    http://crr.ugent.be/programs-data/subtitle-frequencies. SUBTLEX is freely
    available data.
DICTIONARY_NOTICE

# #5556: the small model that checks a name from the screen. Envious Labs fine-tuned it from
# electra-small-discriminator (Google; Apache-2.0) and it ships inside this disk image, so
# section 4 owes the licence text and a change notice. The model card declares `apache-2.0`, the
# project (https://github.com/google-research/electra) has the copyright line and no NOTICE file.
# The licence text is the one printed above in the S1-mini section.
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'electra-small-discriminator by Google LLC (base of the model that checks names on screen, bundled in this disk image)\n'
printf '  License: Apache-2.0\n'
printf '  Source:  https://huggingface.co/google/electra-small-discriminator\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'EnviousWispr bundles a small on-device model that checks whether a name on\n'
printf 'your screen is the name you said. Copyright 2020 The Google Research Authors.\n\n'
printf 'Changes (Apache-2.0 section 4(b)): Envious Labs fine-tuned the model for this\n'
printf 'question, added its own final layers, stored its weights in 8 bits and\n'
printf 'converted it to Core ML. Licensed under the Apache License, Version 2.0,\n'
printf 'reproduced in full in the S1-mini section above.\n'

# #5556: the small model that checks a code name from the screen. Envious Labs fine-tuned it from
# deberta-v3-xsmall (Microsoft; MIT). The model card declares `mit`, and the project
# (https://github.com/microsoft/DeBERTa) carries the MIT text with the same copyright line as
# multilingual-e5-small above, where the text is printed in full.
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'deberta-v3-xsmall by Microsoft Corporation (base of the model that checks code names on screen and its word pieces, bundled in this disk image)\n'
printf '  License: MIT\n'
printf '  Source:  https://huggingface.co/microsoft/deberta-v3-xsmall\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'EnviousWispr bundles a small on-device model that checks whether a code name\n'
printf 'on your screen is the name you said. Envious Labs fine-tuned it from\n'
printf 'deberta-v3-xsmall, added its own final layers, kept 32,000 of its word\n'
printf 'pieces, stored its weights in 8 bits and converted it to Core ML.\n\n'
printf 'The MIT License (MIT)\n\n'
printf 'Copyright (c) Microsoft Corporation\n\n'
printf 'The permission notice is the one printed in full in the multilingual-e5-small\n'
printf 'section above.\n'

# #4473 BEGIN: the EG-1 family on the EnviousDecode engine (EG-1, EG-1 Mini, EG-1 Micro).
# Envious Labs trained these models, but each polish model is a fine-tune of a Qwen3.5 base
# (Alibaba Cloud; Apache-2.0), and two of the three draft models were trained further from
# third-party DFlash models (Apache-2.0). We SERVE the derived weights from
# models.enviouswispr.com, so the attribution travels with the notices as S1-mini's does.
# Each model folder also carries its own LICENSE and NOTICE. The learned-word adapters are
# delivered as two-file sets with no notice file of their own, so THIS section is where
# their recipients get the licence and the attribution. The Apache-2.0 text is reproduced
# above (S1-MINI-LICENSE.txt is the unmodified licence plus that publisher's naming term).
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'Qwen3.5 by Alibaba Cloud (base of the EG-1 polish models and learned-word adapters, downloaded at runtime from Envious Labs)\n'
printf '  License: Apache-2.0\n'
printf '  Source:  https://huggingface.co/Qwen/Qwen3.5-4B (revision 851bf6e806efd8d0a36b00ddf55e13ccb7b8cd0a)\n'
printf '           https://huggingface.co/Qwen/Qwen3.5-2B (revision 15852e8c16360a2fea060d615a32b45270f8a8fc)\n'
printf '           https://huggingface.co/Qwen/Qwen3.5-0.8B (revision 2fc06364715b967f1860aea9cf38778875588b17)\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'EnviousWispr downloads an EG-1 model only when a user selects it: EG-1\n'
printf '(from Qwen3.5-4B), EG-1 Mini (from Qwen3.5-2B) or EG-1 Micro (from\n'
printf 'Qwen3.5-0.8B). Envious Labs fine-tuned each base on dictation-polish data,\n'
printf 'merged the result into the weights and quantized them to 6 bits. With each\n'
printf 'model comes a learned-word adapter that Envious Labs trained on that\n'
printf 'model. The files are served from models.enviouswispr.com and are not\n'
printf 'distributed inside this disk image. Qwen3.5 is Copyright 2026 Alibaba\n'
printf 'Cloud, licensed under the Apache License, Version 2.0, reproduced in full\n'
printf 'in the S1-mini section above. Envious Labs'"'"' modifications and the combined\n'
printf 'models are offered under the EG-1 Community Model License\n'
printf '(https://models.enviouswispr.com/eg1/EG-1-MODEL-LICENSE.txt); nothing here\n'
printf 'removes rights granted directly by the upstream licences.\n'
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'DFlash draft models (speed helpers of the EG-1 models, downloaded at runtime from Envious Labs)\n'
printf '  License: Apache-2.0\n'
printf '  Source:  https://huggingface.co/z-lab/Qwen3.5-4B-DFlash (revision 9a1996ccf887b79ab3af4fcbf8c1d1f4b5658bcf)\n'
printf '           https://huggingface.co/Moonlight556/Qwen3.5-0.8B-DFlash (revision 0c2dde05fc9f75dfd259b4eb0028bf04fed3abd5)\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'Each EG-1 model comes with a small draft model that speeds it up. The\n'
printf 'draft model of EG-1 was trained further by Envious Labs from\n'
printf 'Qwen3.5-4B-DFlash by Z Lab (a joint retrain from Z-Lab and Modal). The\n'
printf 'draft model of EG-1 Micro was trained further by Envious Labs from\n'
printf 'Qwen3.5-0.8B-DFlash by Moonlight556, whose authors credit the SGLang\n'
printf 'team'"'"'s SpecForge / DFlash work and la-draftery, and whose training data\n'
printf 'credits the NVIDIA Nemotron post-training math corpus. The draft model of\n'
printf 'EG-1 Mini was trained by Envious Labs from random initialization and\n'
printf 'derives from no third-party weights. Both upstream models are licensed\n'
printf 'under the Apache License, Version 2.0, reproduced in full in the S1-mini\n'
printf 'section above. DFlash: arXiv:2602.06036.\n'
# #4473 END

# #4443 BEGIN: EG-M (EnviousMeet meeting summary model, downloaded at runtime from
# models.enviouswispr.com). Base weights are Gemma 4 12B It by Google LLC (Apache-2.0),
# quantized to IQ4_XS GGUF by Unsloth (Apache-2.0), paired with Envious Labs LLC's
# egm-12b-biz-dpo-v2 LoRA adapter (Apache-2.0). Apache-2.0 section 4(a) and 4(b)
# require reproducing the license (already included in full in the S1-mini section above)
# and carrying prominent modification notices for our sharded CDN distribution and LoRA.
printf '\n'
printf -- '--------------------------------------------------------------------------------\n'
printf 'Gemma 4 12B It by Google LLC (base of the EG-M meeting summary model, downloaded at runtime from Envious Labs)\n'
printf '  License: Apache-2.0\n'
printf '  Source:  https://huggingface.co/google/gemma-4-12b-it\n'
printf -- '--------------------------------------------------------------------------------\n\n'
printf 'EnviousWispr downloads EG-M for EnviousMeet meeting summaries from\n'
printf 'models.enviouswispr.com; it is not distributed inside this disk image.\n'
printf 'Attribution:\n'
printf '  - Base model weights: Gemma 4 12B It (google/gemma-4-12b-it),\n'
printf '    Copyright Google LLC, Apache-2.0\n'
printf '    (https://huggingface.co/google/gemma-4-12b-it)\n'
printf '  - Quantized GGUF conversion: gemma-4-12b-it-IQ4_XS.gguf (IQ4_XS GGUF\n'
printf '    quantization by Unsloth), Apache-2.0\n'
printf '  - LoRA summary adapter: egm-12b-biz-dpo-v2-lora.gguf (egm-12b-biz-dpo-v2\n'
printf '    by Envious Labs LLC), Apache-2.0\n\n'
printf 'Modifications (Apache-2.0 section 4(b)): Envious Labs LLC modified the\n'
printf 'distribution by splitting the Unsloth IQ4_XS GGUF base weights into 24\n'
printf 'shards (egm-base-00001..00024-of-00024.gguf, with shard 2 transferred in\n'
printf 'two parts) for CDN delivery and adding the egm-12b-biz-dpo-v2 LoRA\n'
printf 'adapter. Each file is verified against its published SHA-256 before use.\n'
printf 'Licensed under the Apache License, Version 2.0, reproduced in full in the\n'
printf 'S1-mini section above (and included beside the model files as\n'
printf 'LICENSE.txt); nothing here removes rights granted directly by the\n'
printf 'upstream licenses.\n'
# #4443 END
