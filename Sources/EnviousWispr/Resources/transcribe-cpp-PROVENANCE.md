# CTranscribe.framework — provenance (#3735, #5414)

The transcribe.cpp engine framework embedded in the app (`Contents/Frameworks/CTranscribe.framework`).

| | |
|---|---|
| Source | https://github.com/saurabhav88/transcribe.cpp (fork of https://github.com/handy-computer/transcribe.cpp) |
| Branch / commit | `ew/5414-v0.6.0-cohere` at `d0755029b2ff3dd12866f7dd080d2977ef8b4452` (upstream v0.6.0 `fcdf11ce` plus the additive Whisper APIs `transcribe_whisper_detect_language` and `transcribe_whisper_set_progress_callback` carried from `ew/3735-v0.4.0-langprob`, the Cohere Transcribe 2 (`cohere_v2`) repeat guard, which ends a looping decode with `TRANSCRIBE_ERR_OUTPUT_REPETITION`, and the additive `transcribe_cohere_v2_set_progress_callback`) |
| Build | `MACOS_MIN_OS_VERSION=14.0 TRANSCRIBE_XCFRAMEWORK_SLICES=macos scripts/ci/build_xcframework.sh` (the unmodified upstream builder), `CC=/usr/bin/clang CXX=/usr/bin/clang++` |
| Binary | dynamic, arm64 + x86_64, minimum macOS 14.0, Metal library embedded; links only system frameworks and libc++ |
| Artifact | release `ew-5414-v0.6.0.1` (https://github.com/saurabhav88/transcribe.cpp/releases/tag/ew-5414-v0.6.0.1), `TranscribeCpp.xcframework.zip`, SwiftPM checksum `0f7b5e562ae8612096d178a7357b5063ce4967a86d1605fac73ff7b28e6cbda2`, the same pair as the `CTranscribe` binaryTarget in `Package.swift` (SwiftPM verifies the checksum on every resolve). The archive carries `LICENSE`, `LICENSE.ggml`, `LICENSE.miniz`, `LICENSE.silero_vad` at the xcframework root, byte-identical to the four files beside this one. Superseded: release `ew-3735-v0.4.0.5` (fork commit `da01aa11`, upstream v0.4.0) |
| Licences | `transcribe-cpp-LICENSE.txt`, `transcribe-cpp-ggml-LICENSE.txt`, `transcribe-cpp-miniz-LICENSE.txt`, `transcribe-cpp-silero-vad-LICENSE.txt` beside this file; listed in `THIRD-PARTY-NOTICES.txt` by `scripts/ci/gen-third-party-notices.sh`. The same three vendored folders as v0.4.0 (`ggml`, `src/third_party/miniz`, `src/third_party/silero_vad`). Since v0.6.0 the library also compiles in scalar ports of SLEEF functions (`src/arch/nemotron3_diar/torch_logf.h`, `src/arch/cohere_v2/align.cpp`; SLEEF is Boost Software License 1.0), credited in the same notices file |
| Release signing | re-signed inside-out with the Developer ID, hardened runtime and secure timestamp by `scripts/build-release-dmg.sh` step 5.7 |

To rebuild: check out the commit above, run the build line, then copy the four licence files into `bindings/swift/build-apple/TranscribeCpp.xcframework/` and zip it with `ditto -c -k --sequesterRsrc --keepParent`. A new archive needs a new release tag and a new `Package.swift` checksum.
