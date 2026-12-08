import EnviousWisprAppKitTestSupport
import EnviousWisprLlamaEngine
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprLocalPolish

/// #4443: when these fail, EG-M uses the wrong memory budget on 8 GB vs 16 GB+ Macs, puts its
/// helper symlink inside `Models/eg-m` where `CacheAdmission` prunes it, refuses cold preparation,
/// or reports ready when not admitted.
@MainActor
@Suite("EG-M summary engine", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct EGMSummaryEngineTests {
  @Test("uses 16K context below 16 GiB RAM and 48K context at 16 GiB or more")
  func dynamicContextBudget() {
    let gib: UInt64 = 1_073_741_824
    #expect(EGMSummaryEngine.contextTokens(physicalMemoryBytes: 8 * gib) == 16_384)
    #expect(EGMSummaryEngine.contextTokens(physicalMemoryBytes: 16 * gib - 1) == 16_384)
    #expect(EGMSummaryEngine.contextTokens(physicalMemoryBytes: 16 * gib) == 49_152)
    #expect(EGMSummaryEngine.contextTokens(physicalMemoryBytes: 64 * gib) == 49_152)
  }

  @Test(
    "places llama-server-egm symlink under Runtime/eg-m outside CacheAdmission-managed Models/eg-m")
  func symlinkLivesOutsideModelFolder() {
    let modelsDir = EGMSummaryEngine.defaultModelDirectory.standardizedFileURL.path + "/"
    let symlinkPath = EGMSummaryEngine.serverSymlinkURL.standardizedFileURL.path
    #expect(!symlinkPath.hasPrefix(modelsDir))
    #expect(symlinkPath.hasSuffix("/Runtime/eg-m/llama-server-egm"))
  }

  @Test("preparation checks admission, directory files, and termination cleanly")
  func preparationGuards() async throws {
    let fm = FileManager.default
    let dir = TestTemporaryDirectory.url.appendingPathComponent(
      "egm-engine-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    fm.createFile(
      atPath: dir.appendingPathComponent(EGMSummaryEngine.modelEntrypointFilename).path,
      contents: Data("gguf".utf8))
    fm.createFile(
      atPath: dir.appendingPathComponent(EGMSummaryEngine.loraFilename).path,
      contents: Data("lora".utf8))

    var admitted = true
    let engine = EGMSummaryEngine(
      modelDirectory: { dir },
      isAdmitted: { admitted })

    if EGMSummaryEngine.bundledLlamaServerURL != nil, LLMProvider.isEGMSupported() {
      guard case .success(let prepared) = engine.prepare() else {
        Issue.record(
          "expected EGMSummaryEngine.prepare() to succeed when bundled server and admitted files exist"
        )
        return
      }
      guard case .local = prepared.execution else {
        Issue.record("expected .local execution")
        return
      }
      #expect(prepared.window.usesEGMRecipe)
      await prepared.finish()

      admitted = false
      if case .success = engine.prepare() {
        Issue.record("expected EGMSummaryEngine.prepare() to fail when not admitted")
      }

      admitted = true
      engine.beginTermination()
      if case .success = engine.prepare() {
        Issue.record("expected EGMSummaryEngine.prepare() to fail after beginTermination()")
      }
    } else {
      // Unbundled test hosts have no bundled llama-server resource; `isInstalled` must fail closed.
      #expect(!engine.isInstalled)
    }
  }
}
