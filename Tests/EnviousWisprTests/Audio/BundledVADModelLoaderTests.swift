import Foundation
import Testing

@testable import EnviousWisprAudio
import EnviousWisprAppKitTestSupport

/// #1224: `BundledVADModelLoader` resolves the VAD model file from a caller-supplied
/// bundle, so the detector never downloads it.
@Suite("BundledVADModelLoader")
struct BundledVADModelLoaderTests {

  @Test("resolves the model file at the top level of the bundle")
  func resolvesBundledModel() throws {
    let checkedIn = RepoRoot.sourceURL(
      "Sources/EnviousWispr/Resources/VAD/\(BundledVADModelLoader.pinnedModelName).bin")
    #expect(FileManager.default.fileExists(atPath: checkedIn.path))

    // Flat, no "VAD/" subdirectory — a plain resource lands at the top level of
    // Contents/Resources in a real built bundle.
    let fixtureRoot = TestTemporaryDirectory.url
      .appendingPathComponent("BundledVADModelLoaderTests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixtureRoot) }

    let copy = fixtureRoot.appendingPathComponent("\(BundledVADModelLoader.pinnedModelName).bin")
    try FileManager.default.copyItem(at: checkedIn, to: copy)

    let fixtureBundle = try #require(Bundle(path: fixtureRoot.path))
    let url = try BundledVADModelLoader.weightsURL(in: fixtureBundle)

    #expect(url.resolvingSymlinksInPath() == copy.resolvingSymlinksInPath())
  }

  @Test("throws resourceNotFound given a bundle that does not carry the asset")
  func throwsWhenResourceMissing() {
    // The test target's own `Bundle.main` never bundles this app-only asset.
    #expect(throws: BundledVADModelLoader.LoadError.self) {
      try BundledVADModelLoader.weightsURL(in: .main)
    }
  }
}
