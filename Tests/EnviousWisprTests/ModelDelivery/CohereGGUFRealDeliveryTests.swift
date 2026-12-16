import CryptoKit
import Foundation
import Testing

@testable import EnviousWisprModelDelivery
import EnviousWisprAppKitTestSupport

/// #5414 real-byte receipt for the two Cohere Transcribe 2.0 manifests: the production
/// controller downloads each from the real sources (Large as five parts from our copy),
/// assembles and admits it, and the admitted file equals the manifest's size and SHA-256.
/// Decoding is a later chunk; this proves delivery only.
///
/// **What the user sees when this fails:** a Cohere model never finishes downloading or admits
/// wrong bytes.
///
/// It downloads about 1.8 GB into a private temporary directory, never the app's own data, so
/// it runs only when `EW_REAL_COHERE_DELIVERY=1` (shell: prefix `TEST_RUNNER_`) and reports
/// skipped otherwise. A skipped receipt is not a passed one. It needs the files uploaded to
/// models.enviouswispr.com first, so it was NOT run in the chunk that added it. Run it alone
/// with `--filter`: a delivery suite elsewhere in the process stubs URLs.
@Suite("Cohere Transcribe 2.0 delivery on real bytes (#5414)", .serialized, .tags(.productOutcome))
struct CohereGGUFRealDeliveryTests {
  static var enabled: Bool {
    ProcessInfo.processInfo.environment["EW_REAL_COHERE_DELIVERY"] == "1"
  }

  static let repoRoot = URL(filePath: #filePath)
    .deletingLastPathComponent()  // ModelDelivery
    .deletingLastPathComponent()  // EnviousWisprTests
    .deletingLastPathComponent()  // Tests
    .deletingLastPathComponent()  // repo root

  static func sha256(of url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Downloads, assembles and admits one bundled manifest in a private root, then checks the
  /// admitted file against the manifest.
  static func deliver(manifestName: String, expectedParts: Int?, installFolder: String) async throws {
    try #require(
      ChunkAppendDelegate.protocolClassesForTesting == nil,
      "run this row alone (--filter): the delivery URL stub is installed in this process")
    let manifest = try DeliveryManifest.load(
      from: try Data(
        contentsOf: repoRoot.appendingPathComponent(
          "Sources/EnviousWispr/Resources/\(manifestName).json")))
    let file = try #require(manifest.files.first)
    #expect(manifest.files.count == 1)
    #expect(file.parts?.count == expectedParts)

    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-5414-cohere-real-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let data = root.appendingPathComponent("EnviousWispr", isDirectory: true)
    let registration = DeliveryRegistration(
      manifest: manifest,
      installDirectory: data.appendingPathComponent("Models/\(installFolder)", isDirectory: true),
      metadataDirectory: data.appendingPathComponent("ModelDelivery", isDirectory: true))
    let controller = ModelDeliveryController(
      defaults: try #require(TestDefaults.suite("test.cohere-real.\(UUID().uuidString)")))

    final class Events: @unchecked Sendable {
      let lock = NSLock()
      var all: [DeliveryEvent] = []
    }
    let events = Events()
    let identity = manifest.identity
    await controller.addEventObserver { observed, event in
      guard observed == identity else { return }
      events.lock.withLock { events.all.append(event) }
    }
    let outcome = await controller.ensureModelAvailable(registration)
    #expect(outcome == .admitted, "delivery outcome: \(outcome)")
    let seen = events.lock.withLock { events.all }
    #expect(
      seen.contains { if case .attemptCompleted(_, _, 1, "our_copy", _, _) = $0 { true } else { false } },
      "events: \(seen)")
    #expect(seen.contains { if case .sourceFailover = $0 { true } else { false } } == false)
    #expect(await controller.isAdmitted(registration))

    let installed = registration.installDirectory.appendingPathComponent(file.path)
    #expect(
      (try FileManager.default.attributesOfItem(atPath: installed.path)[.size] as? NSNumber)?
        .int64Value == file.sizeBytes)
    #expect(try sha256(of: installed) == file.sha256)
    let residue = try FileManager.default.subpathsOfDirectory(
      atPath: registration.installDirectory.path
    ).filter { $0.contains(".part") || $0.hasSuffix(".resume.json") || $0.contains("assembl") }
    #expect(residue.isEmpty, "transport residue in the install: \(residue)")
  }

  @Test(
    "the Large manifest downloads five parts from our copy, assembles and admits",
    .enabled(if: CohereGGUFRealDeliveryTests.enabled),
    .tags(.realBoundary),
    .timeLimit(.minutes(30)), .realBoundaryRun)
  func largeDelivers() async throws {
    try await Self.deliver(
      manifestName: "cohere-large-delivery-manifest", expectedParts: 5,
      installFolder: "cohere-large-gguf")
  }

  @Test(
    "the Small manifest downloads one object from our copy and admits",
    .enabled(if: CohereGGUFRealDeliveryTests.enabled),
    .tags(.realBoundary),
    .timeLimit(.minutes(30)), .realBoundaryRun)
  func smallDelivers() async throws {
    try await Self.deliver(
      manifestName: "cohere-small-delivery-manifest", expectedParts: nil,
      installFolder: "cohere-small-gguf")
  }
}
