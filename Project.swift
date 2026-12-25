import ProjectDescription

let appBundleId = "com.enviouswispr.app"
let shareGroup = "9UT54V24XG.com.enviouswispr.mac-share"

// The eight file formats advertised by Transcribe a File. The importer still decides
// whether a selected file contains readable audio.
let shareMediaTypes = [
  "com.apple.m4a-audio", "public.mp3", "com.microsoft.waveform-audio",
  "public.aiff-audio", "com.apple.coreaudio-format", "public.mpeg-4",
  "com.apple.quicktime-movie", "org.xiph.flac",
]
let shareTypeMatches = shareMediaTypes.map {
  "ANY $attachment.registeredTypeIdentifiers UTI-CONFORMS-TO \"\($0)\""
}.joined(separator: " OR ")
let shareActivation = """
  SUBQUERY(extensionItems, $item,
    $item.attachments.@count == 1 AND
    SUBQUERY($item.attachments, $attachment, \(shareTypeMatches)).@count == 1
  ).@count == 1 AND extensionItems.@count == 1
  """

let deploymentTargets: DeploymentTargets = .macOS("14.0")

// One stable Swift package-access identifier shared by every first-party
// module + app + XPC + test target. This is what lets Swift `package`-level
// symbols cross our native module boundaries (SE-0386). It is deliberately a
// fixed string, NOT derived from the checkout directory, so it is identical in
// the root checkout, side-worktrees, and CI. (#913 PR1 — decided by 3-way
// consensus: Codex + council GPT/Gemini; see learnings ledger.)
let packageAccessIdentifier = "enviouswispr"

let commonSettings: SettingsDictionary = [
  "ARCHS": "arm64",
  "VALID_ARCHS": "arm64",
  "ONLY_ACTIVE_ARCH": "NO",
  "MACOSX_DEPLOYMENT_TARGET": "14.0",
  "SWIFT_VERSION": "6.0",
  "SWIFT_STRICT_CONCURRENCY": "complete",
  "SUPPORTED_PLATFORMS": "macosx",
  "SWIFT_PACKAGE_NAME": SettingValue(stringLiteral: packageAccessIdentifier),
  "CODE_SIGNING_ALLOWED": "NO",
  "CODE_SIGNING_REQUIRED": "NO",
]

// Performance-correctness: optimization is set EXPLICITLY per configuration so
// it is never silently left at a default. Release must match `swift build -c
// release` (full whole-module optimization) so the Xcode-built app runs exactly
// as fast as today's hand-rolled build. (#913 — founder directive: optimize for
// performance, not convenience.)
let debugConfigSettings: SettingsDictionary = [
  "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
  "SWIFT_COMPILATION_MODE": "singlefile",
  "GCC_OPTIMIZATION_LEVEL": "0",
  "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "$(inherited) DEBUG",
  "GCC_PREPROCESSOR_DEFINITIONS": "$(inherited) DEBUG=1",
]

let releaseConfigSettings: SettingsDictionary = [
  "SWIFT_OPTIMIZATION_LEVEL": "-O",
  "SWIFT_COMPILATION_MODE": "wholemodule",
  "GCC_OPTIMIZATION_LEVEL": "s",
]

// Dev config: identical compiler flags to Debug (DEBUG defined → AppLogger file
// logging on, -Onone, fast incremental). It exists as a SEPARATE configuration
// so the dev-only self-signed signing + the `EnviousWispr Local` product naming
// live here and NEVER touch the CI-load-bearing Debug config (CI's hosted runner
// has no `EnviousWispr Dev` cert). (#913 PR4 — Codex-grounded reconciliation.)
let devConfigSettings: SettingsDictionary = debugConfigSettings.merging([
  "DEBUG_INFORMATION_FORMAT": "dwarf-with-dsym",
  "GCC_GENERATE_DEBUGGING_SYMBOLS": "YES",
]) { _, new in new }

// Dev-only manual signing with the self-signed `EnviousWispr Dev` cert. Merged
// ONLY into the Dev config of the 3 signable bundles (app + 2 XPC). Debug and
// Release inherit `CODE_SIGNING_ALLOWED=NO` from `commonSettings`, so CI (which
// builds Debug + Release) never depends on the local-only cert. (#913 PR4.)
let devSigningSettings: SettingsDictionary = [
  "CODE_SIGNING_ALLOWED": "YES",
  "CODE_SIGNING_REQUIRED": "YES",
  "CODE_SIGN_STYLE": "Manual",
  "CODE_SIGN_IDENTITY": "EnviousWispr Dev",
  "OTHER_CODE_SIGN_FLAGS": "--timestamp=none",
]

let projectSettings = Settings.settings(
  base: commonSettings,
  configurations: [
    .debug(name: "Debug", settings: debugConfigSettings),
    .debug(name: "Dev", settings: devConfigSettings),
    .release(name: "Release", settings: releaseConfigSettings),
  ]
)

// #3142: the compiler extracts every localizable literal into `.stringsdata` so
// `scripts/lib/l10n-catalog-sync.sh` can keep the app's String Catalog equal to
// the code. Set on the targets whose code SHIPS (the first-party libraries and
// the app), never project-wide or on the command line: test bundles and
// EnviousWisprAppKitTestSupport must not feed test-only strings into the catalog.
let stringExtractionSettings: SettingsDictionary = [
  "SWIFT_EMIT_LOC_STRINGS": "YES",
  "LOCALIZATION_PREFERS_STRING_CATALOGS": "YES",
]

// Per-target settings = the common base + per-config optimization + per-config
// identity overrides (bundle id / Sparkle feed). Debug carries the `.dev`
// identity (isolates TCC/Keychain and blanks the update feed); Release carries
// the production identity. The three Info.plists reference
// `$(PRODUCT_BUNDLE_IDENTIFIER)` and `$(SU_FEED_URL)` so these reach the signed
// products. (#913 PR2)
func targetSettings(
  baseExtra: SettingsDictionary = [:],
  debugExtra: SettingsDictionary = [:],
  devExtra: SettingsDictionary = [:],
  releaseExtra: SettingsDictionary = [:]
) -> Settings {
  Settings.settings(
    base: commonSettings.merging(baseExtra) { _, new in new },
    configurations: [
      .debug(
        name: "Debug",
        settings: debugConfigSettings.merging(debugExtra) { _, new in new }
      ),
      .debug(
        name: "Dev",
        settings: devConfigSettings.merging(devExtra) { _, new in new }
      ),
      .release(
        name: "Release",
        settings: releaseConfigSettings.merging(releaseExtra) { _, new in new }
      ),
    ]
  )
}

// TEST targets only. Identical to `projectSettings` in Debug; Dev differs only in
// `testDevSettings` below (no test-bundle dSYM, #4293); the Release configuration drops
// optimization for the unit-test bundles and nothing else.
//
// Why: `EnviousWisprTests` is one 128,735-line module, and compiling it at
// `-O`/`wholemodule` is the single most expensive thing in CI. Measured on PR run
// 31969994752, step `Build for testing (release, Xcode)`: the line
// `SwiftDriver Compilation EnviousWisprTests normal arm64` at 20:25:13 to the step
// end at 20:37:35 is 742 seconds — 12m22s optimizing test code that this step then
// throws away without executing. The whole PR wall clock was ~28 minutes.
//
// What the Release TEST build is for is a CONFIGURATION check, not an optimization
// one: a test file referencing a `#if DEBUG`-only Sources symbol without gating
// itself compiles in Debug and vanishes in Release (pr-check.yml's
// `Build for testing (release, Xcode)`; recurred twice in three days, #1358/#1498
// and #1536/#1538). `DEBUG` comes from SWIFT_ACTIVE_COMPILATION_CONDITIONS
// (`debugConfigSettings` above), never from SWIFT_OPTIMIZATION_LEVEL, so that
// entire failure class — plus type checking, Sendable, actor isolation, access
// control, `@testable` resolution, and test-bundle linking — is untouched here.
//
// Deliberately NOT set on the xcodebuild command line: a command-line
// `SETTING=value` has highest precedence and applies to EVERY target in the
// invocation, which would de-optimize the PRODUCT modules too. Per-target is what
// the intent actually is: unoptimized tests against fully optimized product code,
// so `#if DEBUG` divergences (#2070/#2083, `Parser.defaultMaximumNestingLevel` is
// 20 under `#if DEBUG` and 256 otherwise) stay visible to a Release test run.
//
// #4243 (founder 2026-10-30): the cloud PR check no longer runs the full Release
// suite. It builds the `gut-check` profile of scripts/ci/build-for-testing-release.sh,
// which DOES set -Onone on the command line for every target (product included, on
// purpose, for compile speed), and runs only `EnviousWisprCriticalTests`. `#if DEBUG`
// stays off there, so Debug/Release divergences in the critical files are still
// caught; optimizer-only product behaviour and divergences outside the critical set
// are not tested by any cloud job. The per-target setting below still governs a
// local `-scheme EnviousWispr-Release` run (scripts/xcode-test.sh --configuration Release).
//
// The one thing this gives up: optimization-sensitive behavior inside TEST code,
// the reachable case being a side effect inside `assert(...)`, which `-O` strips
// and `-Onone` keeps. Verified empty at the time of writing — `grep -rnE
// "(^|[^.A-Za-z])assert\(" Tests/` returns 0 hits and there is no
// `_isDebugAssertConfiguration` anywhere in the repo. Do not put a side effect
// inside an `assert` in a test; use `#expect` or `precondition`.
//
// DEBUGGING POINTER, and the honest cost of this setting. Debug and Release now
// compile TEST code differently in one more way than before, so a lane-specific
// failure has one more axis to hide along. #2070 is the cautionary case: a test
// passed in one configuration and failed in the other because
// `Parser.defaultMaximumNestingLevel` is 20 under `#if DEBUG` and 256 otherwise,
// costing ~40 minutes of red main (#2083). Ladder for a suspicious failure, in
// order, because "just re-run it" cannot tell these apart:
//   fails under load, passes isolated ....... machine contention (or app.log
//                                             corruption if it is an AppLogger
//                                             test: those write a marker to the
//                                             shared log and read it back, so a
//                                             second concurrent appender breaks
//                                             UTF-8 boundaries and the read
//                                             returns empty — #2080)
//   fails isolated in Debug, passes Release .. configuration divergence
//   fails isolated in BOTH ................... now it is the diff
// Measured when this landed, so a future reader has a reference point: Debug
// executed 5,631 tests and Release 5,197, a 434 gap. That gap is structural, not
// a regression — `#if DEBUG` tests do not exist in the Release binary at all.
// Compare Release against a Release baseline, never against Debug.
let testReleaseSettings: SettingsDictionary = [
  "SWIFT_OPTIMIZATION_LEVEL": "-Onone",
  "SWIFT_COMPILATION_MODE": "singlefile",
]
// #4293: local tests build in the Dev configuration so they reuse the dev app's compiled
// modules in .derivedData/Dev (scripts/xcode-test.sh). Dev's dwarf-with-dsym is for the app;
// a test bundle needs no dSYM, and making one for the 128k-line main bundle costs every run.
let testDevSettings: SettingsDictionary = [
  "DEBUG_INFORMATION_FORMAT": "dwarf"
]
let testTargetSettings = targetSettings(
  devExtra: testDevSettings, releaseExtra: testReleaseSettings)

// #4243: the ONLY tests the cloud PR check runs (scheme `EnviousWispr-Critical`).
// Each file also stays in `EnviousWisprTests`, so local and full runs are unchanged.
// FIXED LIST: never add a file here, or a new @Test to a file listed here, without
// Saurabh's explicit approval. New tests go in the normal bundles.
// Rule owner: .claude/rules/testing-philosophy.md RULE: cloud-critical-tests-are-fixed.
let criticalTestSources: SourceFilesList = [
  "Tests/EnviousWisprTests/Support/TestClassTags.swift",
  "Tests/EnviousWisprTests/Support/TestDefaults.swift",
  "Tests/EnviousWisprTests/Architecture/RepoRoot.swift",
  "Tests/EnviousWisprTests/Localization/InterfaceCatalogSourceTests.swift",
  "Tests/EnviousWisprTests/Pipeline/Simulator/FakeAudioCapture.swift",
  "Tests/EnviousWisprTests/Pipeline/StubWhisperBackend.swift",
  "Tests/EnviousWisprTests/Pipeline/TestSupport/PipelineSignalWaiters.swift",
  "Tests/EnviousWisprTests/Pipeline/WhisperEngineAdapter+TestInspectors.swift",
  "Tests/EnviousWisprTests/Pipeline/EGOneTestFixtures.swift",
  "Tests/EnviousWisprTests/Pipeline/RecordStartFocusPolicyTests.swift",
  "Tests/EnviousWisprTests/Pipeline/WhisperEngineAdapterLastResultLifecycleTests.swift",
  "Tests/EnviousWisprTests/Pipeline/InverseTextNormalizationRouteTests.swift",
  "Tests/EnviousWisprTests/PostProcessing/InverseTextNormalizerLanguageTests.swift",
  "Tests/EnviousWisprTests/Pipeline/FillerRemovalLanguageProtectionTests.swift",
  "Tests/EnviousWisprTests/Pipeline/PolishSymbolGuardTests.swift",
  "Tests/EnviousWisprTests/Pipeline/LLMPolishResultFinisherTests.swift",
  "Tests/EnviousWisprTests/Pipeline/SnippetFinalizerTests.swift",
  "Tests/EnviousWisprTests/Pipeline/PasteCascadeClipboardSeamTests.swift",
  "Tests/EnviousWisprTests/Pipeline/PasteCascadeAXOutcomeTests.swift",
  "Tests/EnviousWisprTests/Services/PasteLandingPolicyTests.swift",
  "Tests/EnviousWisprTests/Settings/PolishSettingsTests.swift",
  "Tests/EnviousWisprTests/Services/SpokenPunctuationSettingsPersistenceTests.swift",
  "Tests/EnviousWisprTests/Services/S1ControlPersistenceTests.swift",
  "Tests/EnviousWisprTests/Services/StoredTelemetrySwitchesTests.swift",
  "Tests/EnviousWisprTests/Settings/AIPolishKeychainFailureMessageTests.swift",
  "Tests/EnviousWisprTests/Settings/SettingsMapExportTests.swift",
  // #4402: the weekly cloud model routine merges list PRs on this check alone.
  "Tests/EnviousWisprTests/LLM/CloudModelListTests.swift",
]

// #4089: Xcode supplies optimized, compiler-matched parser libraries. Link them only in
// the source-scanning test bundle; first-party Debug modules remain -Onone (#3925).
let sourceAnalysisTestSettings = targetSettings(
  baseExtra: [
    "SWIFT_INCLUDE_PATHS": .array([
      "$(inherited)", "$(DEVELOPER_DIR)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host",
    ]),
    "LIBRARY_SEARCH_PATHS": .array([
      "$(inherited)", "$(DEVELOPER_DIR)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host",
    ]),
    "OTHER_LDFLAGS": .array([
      "$(inherited)", "-lSwiftParser", "-lSwiftSyntax",
      "-Wl,-rpath,$(DEVELOPER_DIR)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/host",
    ]),
  ],
  devExtra: testDevSettings,
  releaseExtra: testReleaseSettings
)

// Per-config IDENTITY (bundle id + Sparkle feed) is set on every config. The
// `.dev` identity lives on BOTH Debug (PR2, kept for CI's unsigned debug build)
// AND Dev (the local signed bundle). Dev additionally carries self-signed manual
// signing + the `EnviousWispr Local` product name. Release carries production
// identity (signing handled at archive/export time in PR5/PR6, NOT here). (#913)
let appSettings = targetSettings(
  baseExtra: stringExtractionSettings.merging(["EW_SHARED_MEDIA_GROUP": ""]) { _, new in new },
  debugExtra: [
    "PRODUCT_BUNDLE_IDENTIFIER": "com.enviouswispr.app.dev",
    "SU_FEED_URL": "",
    // #913: Debug carries the `.dev` bundle id and is unsigned
    // (CODE_SIGNING_ALLOWED=NO), but the base target entitlements are the PROD
    // file (which now carries application-identifier/team-identifier for the
    // embedded provisioning profile). Route Debug to the Dev entitlements too so
    // the unsigned CI build never carries a prod application-identifier under a
    // `.dev` bundle id. Inert today, prevents a future signed-Debug trap.
    "CODE_SIGN_ENTITLEMENTS": "Sources/EnviousWispr/Resources/EnviousWispr-Dev.entitlements",
  ],
  devExtra: devSigningSettings.merging([
    "PRODUCT_BUNDLE_IDENTIFIER": "com.enviouswispr.app.dev",
    "SU_FEED_URL": "",
    // The local dev app is named "EnviousWispr Local.app" (distinct from the
    // prod "EnviousWispr.app"), but the executable + CFBundleExecutable stay
    // "EnviousWispr" so hook/process checks (`pgrep -x EnviousWispr`) match.
    "PRODUCT_NAME": "EnviousWispr Local",
    "WRAPPER_NAME": "EnviousWispr Local.app",
    "EXECUTABLE_NAME": "EnviousWispr",
    // Dev signs with the self-signed cert (no team), so it CANNOT carry the
    // team-prefixed keychain-access-groups entitlement (that forces a
    // provisioning profile). The dev build uses the file-storage keychain
    // backend anyway, so a Dev entitlements file without the group is correct.
    "CODE_SIGN_ENTITLEMENTS": "Sources/EnviousWispr/Resources/EnviousWispr-Dev.entitlements",
  ]) { _, new in new },
  releaseExtra: [
    "PRODUCT_BUNDLE_IDENTIFIER": "com.enviouswispr.app",
    "SU_FEED_URL": "https://enviouswispr.com/appcast.xml",
    "EW_SHARED_MEDIA_GROUP": SettingValue(stringLiteral: shareGroup),
  ]
)

// The installed release uses a same-team group. A self-signed Dev build stays
// usable with its existing identity and does not register a second Share action.
let inactiveShareSettings: SettingsDictionary = [
  "PRODUCT_BUNDLE_IDENTIFIER": "com.enviouswispr.app.dev.share",
  "EW_SHARE_ACTIVATION": "FALSEPREDICATE",
  "EW_SHARED_MEDIA_GROUP": "",
  "CODE_SIGN_ENTITLEMENTS": "Sources/EnviousWisprShare/Share-Dev.entitlements",
]
let shareExtensionSettings = targetSettings(
  baseExtra: [
    "APPLICATION_EXTENSION_API_ONLY": "YES",
    "ENABLE_DEBUG_DYLIB": "NO",
    "SKIP_INSTALL": "YES",
    "SWIFT_EMIT_LOC_STRINGS": "NO",
  ],
  debugExtra: inactiveShareSettings,
  devExtra: devSigningSettings.merging(inactiveShareSettings) { _, new in new },
  releaseExtra: [
    "EW_SHARE_ACTIVATION": SettingValue(
      stringLiteral: shareActivation.split(separator: "\n").joined(separator: " ")),
    "EW_SHARED_MEDIA_GROUP": SettingValue(stringLiteral: shareGroup),
  ]
)

// #4473 P2: the EnviousDecode helper, a second executable that ships inside the app at
// Contents/MacOS/envious-decode. It links its own static copy of MLX. From that folder MLX finds
// the app's mlx-swift_Cmlx.bundle through the main bundle, so no second Metal library is copied
// (measured with a probe executable: Contents/Helpers fails that lookup, Contents/MacOS does not).
// Its code ships, so its strings are extracted like every shipped target's. Dev signs it with the
// app's self-signed identity when the app's copy phase embeds it; Debug and Release stay unsigned
// like every other target, and the release script signs inside-out. It carries no entitlements.
// ENABLE_DEBUG_DYLIB=NO keeps it one Mach-O file: a stub plus a debug dylib is not one product
// the copy phase can embed, and MLX resolves its Metal library relative to its own image.
let decodeHelperSettings = targetSettings(
  baseExtra: stringExtractionSettings.merging([
    "ENABLE_DEBUG_DYLIB": "NO",
    "SKIP_INSTALL": "YES",
  ]) { _, new in new },
  devExtra: devSigningSettings
)

// First-party modules are NATIVE Tuist targets, statically linked. The app
// gets its own copy of the code it needs (no runtime @rpath dependency on
// internal frameworks) — matching the current SwiftPM behavior. #1908: the
// last XPC helper (ASR) collapsed in-process; no XPC target remains.
func firstPartyLibrary(
  _ name: String,
  dependencies: [TargetDependency],
  hasResources: Bool = false,
  shipsInApp: Bool = true
) -> Target {
  .target(
    name: name,
    destinations: .macOS,
    product: .staticFramework,
    bundleId: "com.enviouswispr.\(name)",
    deploymentTargets: deploymentTargets,
    infoPlist: .default,
    // A module's Resources/ is data, never compile sources — exclude it from
    // the source glob unconditionally. (#913 PR8: EnviousWisprLLM/Resources now
    // holds a .mlpackage whose inner model.mlmodel would otherwise be swept in
    // as a CoreML source of this static-framework target, which has no CoreML
    // build phase. Those files ride the APP target's resources instead.)
    sources: [.glob("Sources/\(name)/**", excluding: ["Sources/\(name)/Resources/**"])],
    resources: hasResources ? ["Sources/\(name)/Resources/**"] : [],
    dependencies: dependencies,
    settings: shipsInApp ? targetSettings(baseExtra: stringExtractionSettings) : projectSettings
  )
}

let firstPartyTargetDeps: [TargetDependency] = [
  .target(name: "EnviousWisprCore"),
  .target(name: "EnviousWisprStorage"),
  .target(name: "EnviousWisprModelDelivery"),
  .target(name: "EnviousWisprLocalPolish"),
  .target(name: "EnviousWisprPostProcessing"),
  .target(name: "EnviousWisprAudio"),
  .target(name: "EnviousWisprServices"),
  .target(name: "EnviousWisprASR"),
  .target(name: "EnviousWisprTranscribeCpp"),
  .target(name: "EnviousWisprLLM"),
  .target(name: "EnviousWisprLlamaEngine"),
  .target(name: "EnviousWisprPipeline"),
  .target(name: "EnviousWisprWordCheck"),
]

let project = Project(
  name: "EnviousWispr",
  organizationName: "Envious Labs",
  packages: [
    // Brings the root SwiftPM package so external products (ArgmaxOSS,
    // CTranscribe, FluidAudio, Sparkle, PostHog, Sentry) resolve through its pinned
    // dependencies. First-party libs are NOT consumed as products — they are
    // the native targets below.
    .local(path: ".")
  ],
  settings: projectSettings,
  targets: [
    // ---- first-party modules (native static frameworks) ----
    firstPartyLibrary("EnviousWisprCore", dependencies: []),
    // Sentry-only privacy + crash-reporting leaf (#1174). The single home for
    // the event sanitizer + the Sentry bootstrap, shared by the app (via
    // Services) — so the redactor has one source of truth and the Sentry SDK
    // stays contained to exactly the modules that need it.
    firstPartyLibrary(
      "EnviousWisprObservabilityCore",
      dependencies: [
        .package(product: "Sentry")
      ]),
    firstPartyLibrary(
      "EnviousWisprStorage",
      dependencies: [
        .target(name: "EnviousWisprCore")
      ]),
    // #1348 Phase 2: owned model-delivery layer. Leaf: Core only (D4
    // placement — never imports ASR/LLM/Pipeline; consumers import it).
    firstPartyLibrary(
      "EnviousWisprModelDelivery",
      dependencies: [
        .target(name: "EnviousWisprCore")
      ]),
    // #4473: engine-neutral local polish contracts. Core and ModelDelivery only: never LLM,
    // never an engine module, never MLX (see Package.swift).
    firstPartyLibrary(
      "EnviousWisprLocalPolish",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprModelDelivery"),
      ]),
    firstPartyLibrary(
      "EnviousWisprPostProcessing",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        // #1677: phone-number metadata for the language cleanup passes (pinned in Package.swift).
        .package(product: "PhoneNumberKit"),
      ], hasResources: true),
    firstPartyLibrary(
      "EnviousWisprAudio",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .package(product: "FluidAudio"),
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner (WebRTC AEC3 binary framework)
      ]),
    firstPartyLibrary(
      "EnviousWisprServices",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprObservabilityCore"),
        .package(product: "PostHog"),
        .package(product: "Sentry"),
      ],
      // #4013: Resources/talker-rules.json through Bundle.module (Package.swift declares it too).
      hasResources: true),
    // #1525 PR I-B: isolates FluidAudio's raw error-classification behind a
    // small, internal-only leaf. Consumed only by EnviousWisprASR and its
    // test target, so it is declared explicitly there rather than added to
    // the shared `firstPartyTargetDeps` engine set (same pattern as
    // EnviousWisprContacts above).
    firstPartyLibrary(
      "EnviousWisprFluidAudioBridge",
      dependencies: [
        .package(product: "FluidAudio")
      ]),
    // #3735: thin Swift boundary over the transcribe.cpp binary framework
    // (mechanism only, no app policy). See Package.swift for the binary pin.
    firstPartyLibrary(
      "EnviousWisprTranscribeCpp",
      dependencies: [
        .package(product: "CTranscribe")
      ]),
    firstPartyLibrary(
      "EnviousWisprASR",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprAudio"),
        .target(name: "EnviousWisprFluidAudioBridge"),
        // #1707 Phase 3: TelemetryService (recoveryEngineActionDeferred) for
        // the EngineRecoveryGate mutation-claim guards on the idle-unload path.
        .target(name: "EnviousWisprServices"),
        // #3735: the transcribe.cpp boundary for the Whisper engine.
        .target(name: "EnviousWisprTranscribeCpp"),
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
      ]),
    firstPartyLibrary(
      "EnviousWisprLLM",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        // #1348 Phase 3: EG-1 polish delivery converges onto the shared engine.
        // Downward edge (both sit above Core; ModelDelivery is a leaf).
        .target(name: "EnviousWisprModelDelivery"),
        // #4473: the engine-neutral local polish contracts (downward edge).
        .target(name: "EnviousWisprLocalPolish"),
        // #832/#913 PR8: public Argmax tokenizer surface (AutoTokenizerWrapper /
        // TokenizerWrapper) for the output-safety classifier's pair-encoder seam.
        .package(product: "ArgmaxOSS"),
      ]),
    // #4473: the llama-server engine. Above LLM and LocalPolish; imported only by the app
    // shell and the unit tests (see Package.swift).
    firstPartyLibrary(
      "EnviousWisprLlamaEngine",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprModelDelivery"),
        .target(name: "EnviousWisprLocalPolish"),
        .target(name: "EnviousWisprLLM"),
      ]),
    // #4473 P2: the EnviousDecode engine adapter for EG-1 (helper launch spec, health probe,
    // connector). Same edges as the llama engine and no MLX or EnviousDecodeKit edge; imported
    // only by the app shell and the unit tests (see Package.swift). Not in the shared
    // `firstPartyTargetDeps`: the app library and the full unit bundle name it themselves.
    firstPartyLibrary(
      "EnviousWisprEG1Engine",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprModelDelivery"),
        .target(name: "EnviousWisprLocalPolish"),
        .target(name: "EnviousWisprLLM"),
      ]),
    // #3242: Kev learned-word check on MLX (leaf over Core; see Package.swift).
    firstPartyLibrary(
      "EnviousWisprWordCheck",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .package(product: "MLX"),
        .package(product: "MLXNN"),
        .package(product: "MLXLLM"),
        .package(product: "MLXLMCommon"),
        .package(product: "ArgmaxOSS"),
      ]),
    firstPartyLibrary(
      "EnviousWisprPipeline",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprASR"),
        .target(name: "EnviousWisprAudio"),
        .target(name: "EnviousWisprLLM"),
        // #4473: the engine-neutral local polish lifecycle (endpoint, runtime handles).
        .target(name: "EnviousWisprLocalPolish"),
        .target(name: "EnviousWisprModelDelivery"),
        .target(name: "EnviousWisprPostProcessing"),
        .target(name: "EnviousWisprServices"),
        .target(name: "EnviousWisprStorage"),
        // Transitive: Audio/ASR import FluidAudio, whose plain C-target modules
        // (FastClusterWrapper, MachTaskSelfWrapper) only land on a DIRECT
        // depender's module search path. Xcode (unlike SwiftPM) doesn't
        // propagate them transitively, so any module importing Audio/ASR must
        // re-declare FluidAudio for the .swiftmodule import-closure to resolve.
        .package(product: "FluidAudio"),
        // Same for PostHog: EnviousWisprServices imports it, and at 3.89.0 its
        // PHPLCrashReporter and PostHogObjCExceptionSupport C modules only reach a
        // DIRECT depender (a clean Dev build failed in EnviousWisprASR without
        // this). Every library and test target above Services re-declares it; the
        // app shell does not, because it reaches Services only through AppLive.
        .package(product: "PostHog"),
      ]),

    // App-layer-scoped leaf (Core only): the Contacts-framework shim for #636.
    // Consumed only by EnviousWisprAppKit + the test bundle, so it is added to
    // those targets explicitly rather than to the shared `firstPartyTargetDeps`
    // engine set.
    firstPartyLibrary(
      "EnviousWisprContacts",
      dependencies: [
        .target(name: "EnviousWisprCore")
      ]),

    // #5652: meeting notes in other apps. Core only; same placement as Contacts above.
    firstPartyLibrary(
      "EnviousWisprNoteApps",
      dependencies: [
        .target(name: "EnviousWisprCore")
      ]),

    // The live preview limb (#1988, #2077). Same rationale as the SPM target:
    // the short dependency list IS the limb boundary, so no preview engine can
    // reach capture, ASR, the kernel or the paste path. Added to AppKit and the
    // test bundle explicitly, NOT to `firstPartyTargetDeps`, which would hand it
    // to unrelated targets that have no business seeing it.
    firstPartyLibrary(
      "EnviousWisprLivePreview",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprPostProcessing"),
      ]),

    // #2108 (epic #2077 chunk 4). The Live Preview engine backed by the
    // downloadable universal model. Its dependency list is the point: it needs
    // ASR, which is exactly why it cannot live in
    // EnviousWisprLivePreview above — and it must NOT gain Audio, Pipeline,
    // Services or AppKit. Added explicitly to AppKit and the test bundle rather
    // than to `firstPartyTargetDeps`, for the same reason LivePreview is.
    firstPartyLibrary(
      "EnviousWisprWhisperPreviewAdapter",
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprPostProcessing"),
        .target(name: "EnviousWisprLivePreview"),
        .target(name: "EnviousWisprASR"),
        // #3735: the transcribe.cpp boundary for the Universal preview engine.
        .target(name: "EnviousWisprTranscribeCpp"),
        .package(product: "CTranscribe"),
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        // NO `.target(name: "EnviousWisprModelDelivery")`. The limb receives
        // resolved paths and an admission ANSWER as values; giving it the
        // delivery module would let a future edit import a fetch-capable API
        // here with no check failing (cloud review r8).
        // FluidAudio, declared even though this module never references it.
        // Xcode does not propagate package products transitively (same reason
        // AppKit declares FluidAudio/Sparkle directly), and linking
        // EnviousWisprASR pulls FluidAudio's C wrapper targets —
        // `FastClusterWrapper` and `MachTaskSelfWrapper` — which fail to resolve
        // without this. SwiftPM needs no such edge; only the Xcode graph does.
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
      ]),

    // #919: app-shell library (homes + views + composition root + the
    // WisprBootstrapper front door). The unit-test target links THIS, so
    // `xcodebuild test` never launches the app. CTranscribe/FluidAudio/Sparkle
    // declared directly because Xcode doesn't propagate them transitively.
    firstPartyLibrary(
      "EnviousWisprAppKit",
      dependencies: firstPartyTargetDeps + [
        .target(name: "EnviousWisprEG1Engine"),  // #4473 P2: the app shell composes both engines
        .target(name: "EnviousWisprContacts"),
        .target(name: "EnviousWisprNoteApps"),
        .target(name: "EnviousWisprLivePreview"),
        .target(name: "EnviousWisprWhisperPreviewAdapter"),
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242: Cmlx/_NumericsShims via EnviousWisprWordCheck, as FluidAudio above
        .package(product: "Sparkle"),
      ],
      // #1487: bundled GPL-3.0.txt + THIRD-PARTY-NOTICES.txt for the in-app
      // Open Source Licenses screen, read via Bundle.module at runtime.
      hasResources: true),

    // #2455 C1 (#2458): the PRODUCTION composition root. The app target imports
    // ONLY this, and the unit-test target does not link it.
    //
    // Not a forwarding shim: `WisprBootstrapper` takes a required, non-defaulted
    // `makeHotkeyEffects`, so EnviousWisprAppKit contains no IMPLICIT production
    // assembly path — every caller must state its hotkey-service choice
    // explicitly — and this module is the only production-choice site.
    //
    // It is NOT yet unlinkability. EnviousWisprTests still links
    // EnviousWisprServices in C1 and can construct the same live HotkeyService
    // itself. C2 (#2459) removes the live implementation from the test link
    // graph; that is the chunk that earns the word.
    //
    // The direct EnviousWisprServices edge is TEMPORARY — C2 (#2459) replaces the
    // concrete HotkeyService construction with a live adapter from
    // EnviousWisprDesktopEffects and drops this edge.
    // #2455 C2 (#2459): the ONLY module holding Carbon and NSEvent calls. Neither
    // test target declares it — but Xcode still exposes a built module to every
    // target in the project, so that absence enforces nothing on its own.
    // `scripts/check-dependency-direction.sh` is the enforcing wall: it rejects the
    // import from the test targets, and rejects the OS calls themselves anywhere
    // outside this module.
    // #2455 C4: non-shipping fakes shared by both test targets.
    firstPartyLibrary(
      "EnviousWisprAppKitTestSupport",
      dependencies: [
        .target(name: "EnviousWisprAppKit"),
        .target(name: "EnviousWisprCore"),
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242: Cmlx/_NumericsShims via EnviousWisprWordCheck, as FluidAudio above
        .package(product: "Sparkle"),
      ],
      shipsInApp: false),

    firstPartyLibrary(
      "EnviousWisprDesktopEffects",
      dependencies: [
        .target(name: "EnviousWisprAppKit"),
        .target(name: "EnviousWisprNoteApps"),
        .target(name: "EnviousWisprServices"),
        // Same transitive-propagation reason as AppLive below.
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242: Cmlx/_NumericsShims via EnviousWisprWordCheck, as FluidAudio above
        .package(product: "Sparkle"),
      ]),

    firstPartyLibrary(
      "EnviousWisprAppLive",
      dependencies: [
        .target(name: "EnviousWisprAppKit"),
        .target(name: "EnviousWisprDesktopEffects"),
        // Declared directly for the same reason EnviousWisprAppKit declares
        // them: Xcode does not propagate a static framework's package products
        // transitively, so a module importing AppKit must resolve AppKit's
        // vendor modules itself. Without these, AppLive fails to build with
        // "unable to resolve module dependency: 'FastClusterWrapper'" — a
        // FluidAudio internal named nowhere in this project's source.
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242: Cmlx/_NumericsShims via EnviousWisprWordCheck, as FluidAudio above
        .package(product: "Sparkle"),
      ]),

    // ---- EnviousDecode kit (#4473 P2) ----
    // The engine's own code on MLX. Deliberately NOT in `firstPartyTargetDeps`: no app library
    // may link it. Only the helper below and the unit tests depend on it.
    firstPartyLibrary(
      "EnviousDecodeKit",
      dependencies: [
        .package(product: "MLX"),
        .package(product: "MLXNN"),
        .package(product: "MLXLMCommon"),
        .package(product: "MLXLLM"),  // the Qwen3.5 polish model the draft pairs with
      ]),

    // ---- EnviousDecode helper (#4473 P2) ----
    // A command-line tool, not a first-party library: nothing links it. The app depends on it for
    // build order only and embeds the built product (see the app's copyFiles).
    .target(
      name: "EnviousDecodeHelper",
      destinations: .macOS,
      product: .commandLineTool,
      productName: "envious-decode",
      bundleId: "com.enviouswispr.envious-decode",
      deploymentTargets: deploymentTargets,
      infoPlist: nil,
      sources: ["Sources/EnviousDecodeHelper/**"],
      dependencies: [
        .target(name: "EnviousDecodeKit"),
        .package(product: "MLX"),
        // The model folder's tokenizer, through the public Argmax surface the word check uses.
        .package(product: "ArgmaxOSS"),
      ],
      settings: decodeHelperSettings
    ),

    // ---- Share extension ----
    .target(
      name: "EnviousWisprShare",
      destinations: .macOS,
      product: .appExtension,
      bundleId: "\(appBundleId).share",
      deploymentTargets: deploymentTargets,
      infoPlist: .extendingDefault(with: [
        "CFBundleDisplayName": "Transcribe with EnviousWispr",
        "CFBundleIconFile": "AppIcon",
        "EWSharedMediaGroup": "$(EW_SHARED_MEDIA_GROUP)",
        "EWSharedMediaTypes": .array(shareMediaTypes.map { .string($0) }),
        "NSExtension": [
          "NSExtensionPointIdentifier": "com.apple.share-services",
          "NSExtensionPrincipalClass": "$(PRODUCT_MODULE_NAME).ShareViewController",
          "NSExtensionAttributes": [
            "NSExtensionActivationRule": "$(EW_SHARE_ACTIVATION)"
          ],
        ],
      ]),
      sources: [
        "Sources/EnviousWisprShare/*.swift",
        "Sources/EnviousWisprAppKit/App/SharedMediaTransfer.swift",
      ],
      resources: [
        "Sources/EnviousWispr/Resources/AppIcon.icns",
        "Sources/EnviousWisprShare/*.lproj/*.strings",
      ],
      entitlements: .file(path: "Sources/EnviousWisprShare/Share.entitlements"),
      settings: shareExtensionSettings
    ),

    // ---- App ----
    .target(
      name: "EnviousWispr",
      destinations: .macOS,
      product: .app,
      productName: "EnviousWispr",
      bundleId: appBundleId,
      deploymentTargets: deploymentTargets,
      infoPlist: .file(path: "Sources/EnviousWispr/Resources/Info.plist"),
      sources: ["Sources/EnviousWispr/**"],
      // #832/#913 PR8: the on-device output-safety classifier rides the APP
      // target so its files land in EnviousWispr.app/Contents/Resources and
      // resolve at runtime via Bundle.main — NOT a SwiftPM module bundle.
      // Both are FOLDER REFERENCES: Tuist 4.195.11 recurses into a globbed
      // .mlpackage and fails to place its inner model.mlmodel in a build phase.
      // Xcode's Core ML build rule still compiles the referenced .mlpackage, so
      // what actually ships is OutputClassifier.mlmodelc and NOT the package —
      // verified against a built bundle (#1226, 2026-07-28). The on-device
      // MLModel.compileModel(at:) path in CoreMLOutputClassifier is therefore a
      // fallback that does not run in a normal build, not the normal route.
      // The tokenizer folder reference preserves the OutputClassifierTokenizer/
      // subdirectory verbatim. EnviousWisprLLM stays hasResources:false to
      // avoid double-bundling the same files into Bundle.module.
      resources: [
        "Sources/EnviousWispr/Resources/AppIcon.icns",
        // #3142: the interface String Catalog rides the APP target so every
        // SwiftUI `Text("literal")` and bundle-less `String(localized:)` in the
        // static-framework modules resolves it through Bundle.main, their
        // default lookup bundle (measured 2026-09-24).
        "Sources/EnviousWispr/Resources/Localizable.xcstrings",
        // #3142 Phase 3: permission prompts. Info.plist stays their English source;
        // scripts/lib/l10n-catalog-sync.sh writes these from it, and they compile to
        // InfoPlist.strings (measured 2026-09-25).
        "Sources/EnviousWispr/Resources/InfoPlist.xcstrings",
        .folderReference(path: "Sources/EnviousWisprLLM/Resources/OutputClassifier.mlpackage"),
        .folderReference(path: "Sources/EnviousWisprLLM/Resources/OutputClassifierTokenizer"),
        // #5556: the small model that checks a name from the screen (`ScreenNameCheck`), on the
        // same route as the classifier. It reads with the classifier's tokenizer above.
        .folderReference(path: "Sources/EnviousWisprLLM/Resources/ScreenNameCheck.mlpackage"),
        // #5673: the dictionary model (`DictionaryJudge`), on the same route, with its word
        // pieces and its word table in their own folder.
        .folderReference(path: "Sources/EnviousWisprLLM/Resources/DictionaryJudge.mlpackage"),
        .folderReference(path: "Sources/EnviousWisprLLM/Resources/DictionaryJudgeData"),
        // #1271: EG-1 native polish — the model manifest and the bundled
        // llama-server inference binary ride the APP target (Bundle.main,
        // Contents/Resources), same route as the classifier above. The
        // binary is a nested Mach-O: build-dev-app.sh and
        // build-release-dmg.sh sign it in the inside-out order.
        "Sources/EnviousWispr/Resources/eg1-manifest.json",
        // #4473: one runtime manifest per published EG-1 size (the full size is the file above).
        "Sources/EnviousWispr/Resources/eg1-micro-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-mini-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-size-facts.json",
        // #1348 Phase 2: Parakeet delivery manifest — the bundled trust root
        // (contract 4a). Same Bundle.main route as eg1-manifest.json.
        "Sources/EnviousWispr/Resources/parakeet-delivery-manifest.json",
        // #3546: the retired v3 manifest, for accepting an existing v3 install only.
        "Sources/EnviousWispr/Resources/parakeet-v3-retired-manifest.json",
        // #3735: the transcribe.cpp GGUF models (Whisper turbo Q8_0 as verified parts,
        // and whisper-small Q8_0 for the Universal preview). Listed individually because
        // this array is the only thing that bundles a manifest; nothing globs Resources/.
        "Sources/EnviousWispr/Resources/whisper-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/whisper-preview-delivery-manifest.json",
        // #5414: the two Cohere Transcribe 2.0 GGUF models (Large as verified parts, Small whole).
        "Sources/EnviousWispr/Resources/cohere-large-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/cohere-small-delivery-manifest.json",
        // #1348 Phase 3: EG-1 delivery manifest — the DELIVERY trust root for
        // EG-1's convergence onto the shared engine (the runtime trust root
        // stays eg1-manifest.json). Same Bundle.main route.
        // #4473 P4: the published EG-1 sizes on the EnviousDecode engine (MLX folders with
        // the draft model under `helper`, and each size's checker adapter), registered at
        // launch. Mini joins when it is published. The llama (GGUF) EG-1 manifests left with
        // the llama EG-1 path; copies live under the tests' Fixtures as the old revision.
        "Sources/EnviousWispr/Resources/eg1-mlx-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-mlx-checker-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-micro-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-micro-checker-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-mini-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/eg1-mini-checker-delivery-manifest.json",
        "Sources/EnviousWispr/Resources/s1-checker-delivery-manifest.json",
        // #2649: S1-mini — the third-party normalizer that sits beside EG-1 in
        // the polish picker. Same Bundle.main route and the same two trust
        // roots as EG-1: s1-manifest.json is the RUNTIME root (what to launch
        // and which prompt it was trained with), s1-delivery-manifest.json is
        // the DELIVERY root (bytes, hashes, sources). The licence text rides
        // along because its ADDITIONAL TERM binds us to show the model's exact
        // name wherever it appears, and a link is not a copy.
        "Sources/EnviousWispr/Resources/s1-manifest.json",
        "Sources/EnviousWispr/Resources/s1-delivery-manifest.json",
        // #996 phase D: the correction judge's DELIVERY root (bytes, hashes,
        // our mirror). The RUNTIME root travels inside the delivered folder
        // (`training-manifest-shaped.json`, bound to the package by digest),
        // so there is no second bundled file. Same Bundle.main route.
        "Sources/EnviousWispr/Resources/edit-judge-delivery-manifest.json",
        // #3242: Kev learned-word check (MLX) for polish engines without their own checker.
        "Sources/EnviousWispr/Resources/word-check-delivery-manifest.json",
        // #4355 PR C: the live meeting speaker model (Nemotron3 diarizer, preset low).
        "Sources/EnviousWispr/Resources/speaker-live-delivery-manifest.json",
        // #4424: the independent finished-call speaker model shares the explicit download.
        "Sources/EnviousWispr/Resources/speaker-final-delivery-manifest.json",
        // #4443: EG-M meeting summary model (24-shard Gemma 4 12B IQ4_XS + DPO LoRA).
        "Sources/EnviousWispr/Resources/egm-delivery-manifest.json",
        // #4353 D6: the bundled cloud model list, the offline fallback (Bundle.main).
        // #5393: schema 2, the same bytes as `website/public/cloud-models-v2.json`.
        "Sources/EnviousWispr/Resources/cloud-models-v2.json",
        "Sources/EnviousWispr/Resources/S1-MINI-LICENSE.txt",
        "Sources/EnviousWispr/Resources/S1-MINI-NOTICE.txt",
        "Sources/EnviousWispr/Resources/llama-server",
        // #1224 (#1543): the bundled VAD model for `CaptureVADSignalSource`'s
        // in-process VAD loop. Relocated into the app target's own resources
        // when audio capture came in-process and the separate capture helper
        // was deleted. Folder-referenced so Tuist embeds the `.mlmodelc` verbatim.
        .folderReference(
          path:
            "Sources/EnviousWispr/Resources/VAD/silero-vad-unified-256ms-v6.0.0.mlmodelc"
        ),
        // #2809 chunk 2: the four bundled offline speaker-diarization models,
        // loaded by hand in `BundledSpeakerModelLoader` (never through
        // `ModelHub`, which would download). Folder-referenced for the same
        // reason as the VAD model above — Tuist embeds each `.mlmodelc`
        // verbatim, flattened to the top level of `Contents/Resources`.
        .folderReference(
          path: "Sources/EnviousWispr/Resources/SpeakerModels/Segmentation.mlmodelc"
        ),
        .folderReference(
          path: "Sources/EnviousWispr/Resources/SpeakerModels/FBank.mlmodelc"
        ),
        .folderReference(
          path: "Sources/EnviousWispr/Resources/SpeakerModels/Embedding.mlmodelc"
        ),
        .folderReference(
          path: "Sources/EnviousWispr/Resources/SpeakerModels/PldaRho.mlmodelc"
        ),
        "Sources/EnviousWispr/Resources/speaker-plda-parameters.json",
        "Sources/EnviousWispr/Resources/speaker-models-LICENSE.txt",
        // #3482 PR B chunk 3: the Settings search meaning assets (precompiled Core ML query
        // encoder, its tokenizer, the place vectors and manifest.json). A folder reference, so
        // the folder lands as Contents/Resources/SettingsSearchMeaning verbatim. They cannot ride
        // EnviousWisprAppKit's resource bundle: its glob would recurse into the model (see the
        // output classifier above). Read through Bundle.main by SettingsSearchMeaningAssets.
        .folderReference(path: "Sources/EnviousWispr/Resources/SettingsSearchMeaning"),
        // #1413 v1.1: the perl half of the community mediaremote-adapter (BSD-3;
        // provenance and the fragility statement in the PROVENANCE file). A
        // script is a resource; its framework is nested CODE and rides
        // `copyFiles` below into Contents/Frameworks (Apple TN2206 placement),
        // never a resource, so the release signature seals it as code.
        "Sources/EnviousWispr/Resources/mediaremote-adapter.pl",
        "Sources/EnviousWispr/Resources/mediaremote-adapter-LICENSE.txt",
      ],
      // #1413 v1.1: MediaRemoteAdapter.framework is bundled, NEVER linked: the
      // app spawns /usr/bin/perl to load it (see LiveMediaRemoteAdapter.swift).
      // It lives under Vendor/, not Sources/: a framework bundle carries
      // Versions/Current symlinks, and the #2987 emitter scanner refuses any
      // symlink under Sources/. Folder-referenced so that layout survives
      // verbatim. codeSignOnCopy signs it with the build's identity in the dev
      // build; build-release-dmg.sh re-signs it inside-out with the Developer ID.
      copyFiles: [
        .frameworks(
          name: "Embed mediaremote-adapter",
          files: [
            .folderReference(
              path: "Vendor/MediaRemoteAdapter.framework",
              codeSignOnCopy: true)
          ]),
        // #4473 P2: the built EnviousDecode helper into Contents/MacOS (Xcode's Executables
        // destination), signed on copy with the build's identity like the framework above.
        .executables(
          name: "Embed envious-decode",
          files: [.buildProduct(name: "EnviousDecodeHelper", codeSignOnCopy: true)]),
      ],
      entitlements: .file(path: "Sources/EnviousWispr/Resources/EnviousWispr.entitlements"),
      // #919: the thin shell links ONLY the kit (the kit static-links the
      // engine modules + FluidAudio). Sparkle stays a direct app
      // dep so Tuist embeds Sparkle.framework into the .app. #1908: no XPC
      // helper remains — ASR collapsed in-process, following #1543's audio
      // capture collapse.
      dependencies: [
        // #2455 C1: AppLive, not AppKit. The shell reaches the kit only THROUGH
        // the module that chooses live implementations.
        .target(name: "EnviousWisprAppLive"),
        .target(name: "EnviousWisprShare"),
        // #4473 P2: build order only, so the copy phase above has a product to embed. The app
        // does not link the helper.
        .target(name: "EnviousDecodeHelper"),
        .package(product: "Sparkle"),
        // #3735: dynamic framework, a direct app dep so Tuist embeds
        // CTranscribe.framework into the .app (same reason as Sparkle).
        .package(product: "CTranscribe"),
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
      ],
      settings: appSettings
    ),

    // ---- Test bundles ----
    // This bundle's graph is intentionally BROADER than Package.swift's
    // testTarget list. SwiftPM let the test target name only a subset and
    // propagated the rest transitively. Xcode does not propagate, so every
    // module a test imports DIRECTLY must be a declared edge. Verified: tests
    // import all 8 first-party modules + EnviousWisprAppKit + FluidAudio +
    // Sparkle directly, so the full first-party set + the kit + those two
    // externals is the exact, minimal set.
    // #919: depends on EnviousWisprAppKit (the app-shell library), NOT the app
    // target — Tuist therefore wires NO test host, so `xcodebuild test` runs
    // hermetically without launching EnviousWispr.app.
    // #2455 C4: the only test target the dep-direction gate permits to construct a
    // live desktop effect. Nothing in the module graph enforces that — the gate does.
    // Three suites: `LiveOverlayPanelDriverTests`,
    // `OverlayRetainedWindowRealPanelTests`, `RecordingPollingRealPanelTests`.
    // Each needs REAL AppKit behaviour — panel construction, window retention
    // across hide/show, and view-hierarchy teardown cancelling a SwiftUI task —
    // none of which a recorder can reproduce.
    .target(
      name: "EnviousWisprDesktopEffectsTests",
      destinations: .macOS,
      product: .unitTests,
      bundleId: "com.enviouswispr.desktopeffects.tests",
      deploymentTargets: deploymentTargets,
      infoPlist: .default,
      sources: ["Tests/EnviousWisprDesktopEffectsTests/**"],
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprAppKit"),
        .target(name: "EnviousWisprAppKitTestSupport"),
        .target(name: "EnviousWisprDesktopEffects"),
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242: Cmlx/_NumericsShims via EnviousWisprWordCheck, as FluidAudio above
        .package(product: "Sparkle"),
      ],
      settings: testTargetSettings
    ),

    .target(
      name: "EnviousWisprTests",
      destinations: .macOS,
      product: .unitTests,
      bundleId: "com.enviouswispr.tests",
      deploymentTargets: deploymentTargets,
      infoPlist: .default,
      sources: ["Tests/EnviousWisprTests/**"],
      dependencies: firstPartyTargetDeps + [
        .target(name: "EnviousWisprAppKit"),
        .target(name: "EnviousWisprAppKitTestSupport"),
        .target(name: "EnviousWisprContacts"),
        .target(name: "EnviousWisprNoteApps"),
        .target(name: "EnviousWisprLivePreview"),
        // #2108: the preview-engine tests import the adapter directly. Xcode
        // test targets need every direct import as a declared edge (#1174).
        .target(name: "EnviousWisprWhisperPreviewAdapter"),
        // SentryEventSanitizerTests / TelemetryJoinKeyTests import the module
        // directly; Xcode test targets need every direct import as a declared edge (#1174).
        .target(name: "EnviousWisprObservabilityCore"),
        // #1525 PR I-B (Codex cloud review): ParakeetTranscriptionSentryErrorTests /
        // ParakeetModelLoadSentryErrorTests import this directly.
        .target(name: "EnviousWisprFluidAudioBridge"),
        // #4473 P2: DFlashTapeRollbackTests import the kit and MLXLMCommon directly. The kit is
        // added here, not to `firstPartyTargetDeps` and not to the critical bundle.
        .target(name: "EnviousDecodeKit"),
        // #4473 P2: EnviousDecodeEngineTests import the EG-1 engine adapter directly.
        .target(name: "EnviousWisprEG1Engine"),
        .package(product: "MLXLMCommon"),
        .package(product: "MLXLLM"),  // DFlashDraftingTests build a tiny Qwen3.5 model directly
        .package(product: "ArgmaxOSS"),  // EnviousDecodeRequestMapperTests load a real tokenizer
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242: Cmlx/_NumericsShims via EnviousWisprWordCheck, as FluidAudio above
        .package(product: "Sparkle"),
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        // #1741 Chunk 10: EngineMutationInventoryFreezeTests's real Swift
        // parser. Test-target-only — never reaches the app or XPC targets
        // above (see Package.swift for the matching SPM dependency).
        // `SwiftOperators` was removed in the council-approved contract
        // pivot (no longer resolving callees, so no folding needed).
      ],
      settings: sourceAnalysisTestSettings
    ),
    // #4732: compile the weekly sweep and its keyless fixtures without the app test suite.
    .target(
      name: "EnviousWisprCloudModelRoutineTests",
      destinations: .macOS,
      product: .unitTests,
      bundleId: "com.enviouswispr.cloud-model-routine-tests",
      deploymentTargets: deploymentTargets,
      infoPlist: .default,
      sources: [
        "Tests/EnviousWisprTests/Architecture/RepoRoot.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineCallAccounting.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineHarness.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineHarnessTests.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineReceipt.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineSearch.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineSupport.swift",
        "Tests/EnviousWisprTests/LLM/CloudModelRoutineSweepTests.swift",
        "Tests/EnviousWisprTests/LLM/LiveSweepSupport.swift",
        "Tests/EnviousWisprTests/Support/CloudModelListSeed.swift",
        "Tests/EnviousWisprTests/Support/TestClassTags.swift",
      ],
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprLLM"),
        .target(name: "EnviousWisprPipeline"),
        // Xcode needs direct declarations for the C modules used below Pipeline.
        .package(product: "CTranscribe"),
        .package(product: "CWebRTCAEC"),
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
      ],
      settings: testTargetSettings
    ),
    // #4243: the cloud PR gut check compiles only criticalTestSources.
    // Dependencies cover its imports and required static-link dependencies; no parser libraries.
    .target(
      name: "EnviousWisprCriticalTests",
      destinations: .macOS,
      product: .unitTests,
      bundleId: "com.enviouswispr.criticaltests",
      deploymentTargets: deploymentTargets,
      infoPlist: .default,
      sources: criticalTestSources,
      dependencies: firstPartyTargetDeps + [
        .target(name: "EnviousWisprAppKit"),
        .target(name: "EnviousWisprContacts"),
        .target(name: "EnviousWisprNoteApps"),
        .target(name: "EnviousWisprLivePreview"),
        .target(name: "EnviousWisprObservabilityCore"),
        .target(name: "EnviousWisprFluidAudioBridge"),
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
        .package(product: "MLX"),  // #3242, as EnviousWisprTests
        .package(product: "Sparkle"),
        .package(product: "CTranscribe"),  // #3735, as EnviousWisprTests
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
      ],
      settings: testTargetSettings
    ),
    .target(
      name: "EnviousWisprASRTests",
      destinations: .macOS,
      product: .unitTests,
      bundleId: "com.enviouswispr.asrtests",
      deploymentTargets: deploymentTargets,
      infoPlist: .default,
      sources: ["Tests/EnviousWisprASRTests/**"],
      dependencies: [
        .target(name: "EnviousWisprCore"),
        .target(name: "EnviousWisprASR"),
        // #1525 PR I-B: the bridge classification tests import this
        // directly, not transitively through EnviousWisprASR.
        .target(name: "EnviousWisprFluidAudioBridge"),
        // #3735: TranscribeCppRealBoundaryTests import the boundary directly.
        .target(name: "EnviousWisprTranscribeCpp"),
        // #3147: SpeechAudioCodecRealBoundaryTests measure the production SpeechAudioEncoder.
        .target(name: "EnviousWisprAudio"),
        .package(product: "CTranscribe"),  // #3735: transcribe.cpp; Xcode does not propagate it transitively
        .package(product: "CWebRTCAEC"),  // #4355: meeting echo cleaner; Xcode does not propagate it transitively
        // Static-link FluidAudio: the test bundle links EnviousWisprASR (a
        // static framework that uses FluidAudio), so its symbols must be
        // resolved here too (Xcode doesn't propagate transitive static-link).
        .package(product: "FluidAudio"),
        .package(product: "PostHog"),
      ],
      settings: testTargetSettings
    ),
  ],
  schemes: [
    .scheme(
      name: "EnviousWispr",
      shared: true,
      buildAction: .buildAction(
        targets: ["EnviousWispr"],
        findImplicitDependencies: true
      ),
      testAction: .targets(
        ["EnviousWisprTests", "EnviousWisprDesktopEffectsTests", "EnviousWisprASRTests"],
        configuration: "Debug"
      )
    ),
    // PR4: dev scheme — builds the app in the `Dev` config (self-signed
    // `EnviousWispr Local.app`). `scripts/build-dev-app.sh` + the dev rebuild
    // skills drive this; CI never selects it (CI uses `EnviousWispr`/Debug +
    // `EnviousWispr-Release`/Release). Test action runs in Dev (unsigned logic
    // tests, same DEBUG flags as Debug).
    .scheme(
      name: "EnviousWispr-Dev",
      shared: true,
      buildAction: .buildAction(
        targets: ["EnviousWispr"],
        findImplicitDependencies: true
      ),
      testAction: .targets(
        ["EnviousWisprTests", "EnviousWisprDesktopEffectsTests", "EnviousWisprASRTests"],
        configuration: "Dev"
      )
    ),
    .scheme(
      name: "EnviousWispr-Release",
      shared: true,
      buildAction: .buildAction(
        targets: ["EnviousWispr"],
        findImplicitDependencies: true
      ),
      // PR3: release-config test action, added so the old post-merge job could
      // run `xcodebuild test -scheme EnviousWispr-Release -configuration Release`
      // (#3729 retired that workflow).
      //
      // #3013 used this scheme for full hosted Release tests.
      // #4243 retains it for explicit full Release runs; PR CI uses EnviousWispr-Critical.
      //
      // STILL SERIAL, measured. `.testableTarget(…, parallelization:
      // .swiftTestingOnly)` was tried on 2026-09-16 (local M5 Max, Release):
      // the main bundle never reached its summary line, 79 cases failed across
      // LivePreviewPacksModelTests (6), BulkImportEnrichmentCoordinatorTests
      // (5, `Task timed out after 5.0s`), KernelFinalizationWiringTests (3),
      // RecoveryTextProcessorTests, SupersededStagingSweepTests,
      // SnippetImportReviewCeilingTests, OverlayDirectorTests and
      // EGOneInstallStateTelemetryTests, against 0 failures serial
      // (docs/audits/ci-test-burden-2026-09-16/parallel-release-failures.txt).
      // Shared state, not the flag, is the defect; each of those suites needs its
      // seam fixed before the flag can return (testing-philosophy.md
      // RULE: a-flaky-suite-earns-no-new-cases-until-its-wait-seam-is-fixed).
      testAction: .targets(
        ["EnviousWisprTests", "EnviousWisprDesktopEffectsTests", "EnviousWisprASRTests"],
        configuration: "Release"
      )
    ),
    .scheme(
      name: "EnviousWispr-CloudModelRoutine",
      shared: true,
      buildAction: .buildAction(
        targets: ["EnviousWisprCloudModelRoutineTests"],
        findImplicitDependencies: true
      ),
      testAction: .targets(
        ["EnviousWisprCloudModelRoutineTests"],
        configuration: "Release"
      )
    ),
    // #4243: the cloud PR gut check runs only this scheme's test action. Not part of the
    // three schemes above, whose bundles already contain the same files.
    .scheme(
      name: "EnviousWispr-Critical",
      shared: true,
      buildAction: .buildAction(
        targets: ["EnviousWispr"],
        findImplicitDependencies: true
      ),
      testAction: .targets(
        ["EnviousWisprCriticalTests"],
        configuration: "Release"
      )
    ),
  ]
)
