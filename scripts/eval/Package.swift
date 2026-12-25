// swift-tools-version: 6.0
// EvalRunners — the three local eval CLIs as ONE package, so the root
// EnviousWispr graph compiles once for all of them (#4293). Before, each runner
// was its own package with its own `.build`, and a full local test run compiled
// the app's code three extra times (121-286 s, ~13 GB per worktree).
//
//   AppleIntelligenceRunner  issue #372 polish benchmark (shipped AppleIntelligenceConnector)
//   AliasRunner              issue #637 alias-suggestion benchmark
//   PromptRender             renders the real production polish prompt over a corpus
//
// Path-depends on the root package. NEVER built by root `swift build`. NEVER bundled.
// Build: `swift build -c release --package-path scripts/eval`. Binaries: the path
// printed by `swift build -c release --package-path scripts/eval --show-bin-path`;
// every gate resolves it through scripts/eval/eval_bin.py. CI compile check:
// scripts/ci/compile-eval-packages.sh.

import PackageDescription

let package = Package(
  name: "EvalRunners",
  platforms: [
    .macOS(.v14)
  ],
  dependencies: [
    .package(name: "EnviousWispr", path: "../.."),
  ],
  targets: [
    .executableTarget(
      name: "AppleIntelligenceRunner",
      dependencies: [
        .product(name: "EnviousWisprCore", package: "EnviousWispr"),
        .product(name: "EnviousWisprLLM", package: "EnviousWispr"),
        .product(name: "EnviousWisprPipeline", package: "EnviousWispr"),
        .product(name: "EnviousWisprPostProcessing", package: "EnviousWispr"),
      ],
      path: "apple_runner/Sources/AppleIntelligenceRunner"
    ),
    .executableTarget(
      name: "AliasRunner",
      dependencies: [
        .product(name: "EnviousWisprCore", package: "EnviousWispr"),
        .product(name: "EnviousWisprPostProcessing", package: "EnviousWispr"),
      ],
      path: "alias_runner/Sources/AliasRunner"
    ),
    .executableTarget(
      name: "PromptRender",
      dependencies: [
        .product(name: "EnviousWisprCore", package: "EnviousWispr"),
        .product(name: "EnviousWisprLLM", package: "EnviousWispr"),
      ],
      path: "prompt_render/Sources/PromptRender"
    ),
  ],
  swiftLanguageModes: [.v6]
)
