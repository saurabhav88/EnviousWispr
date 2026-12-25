import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprEG1Engine
@testable import EnviousWisprModelDelivery

/// #4473 P4: the bundled delivery manifests of the published EG-1 sizes on the EnviousDecode
/// engine (full, Micro and Mini), read from the committed resources
/// through the real loader.
///
/// When this fails, a user who picks a size cannot get it or gets a broken one: the app
/// refuses its own manifest at launch (a wrong digest), the download asks an address that
/// does not hold the file, or the engine is handed a folder without the draft model.
/// Encounter: every download of a size. Owner: plan #4473 P4.
@Suite("The bundled EG-1 MLX manifests are the published sizes (#4473)", .tags(.driftGuard))
struct EGOneMLXBundledManifestTests {
  private static func manifest(_ name: String) throws -> DeliveryManifest {
    try DeliveryManifest.load(
      from: Data(
        contentsOf: RepoRoot.sourceURL("Sources/EnviousWispr/Resources/\(name).json")))
  }

  /// One published size, pinned by value against what was uploaded and verified.
  struct Published: Sendable, CustomTestStringConvertible {
    let size: EGOneSize
    let model: String
    let revision: String
    let modelDigest: String
    let fileCount: Int
    let totalBytes: Int64
    /// Files that travel as transport parts.
    let partedFiles: [String]
    var testDescription: String { model }
  }

  static let published = [
    Published(
      size: .full, model: "eg1-mlx-delivery-manifest",
      revision: "eg1-1.3-intl-1c-20261109",
      modelDigest: "baabe5aa20c1a7a8c36345b4afa50df013e1e63d7db2adbbf255b2e9ad66afb7",
      fileCount: 21, totalBytes: 4_707_411_269,
      partedFiles: ["model-00007-of-00008.safetensors"]),
    Published(
      size: .micro, model: "eg1-micro-delivery-manifest",
      revision: "eg1-micro-1.0-g3d",
      modelDigest: "c7124d669db301629fa6e9e3a795c84ac9a178f34c258e1f263892f423856a58",
      fileCount: 12, totalBytes: 805_133_748,
      partedFiles: []),
    Published(
      size: .mini, model: "eg1-mini-delivery-manifest",
      revision: "eg1-mini-1.0-g3onestage",
      modelDigest: "3824476c5c4f321d267024624754a3fdc9e28abcf1f3a9d07bbdc314d75ca235",
      fileCount: 16, totalBytes: 2_074_163_194,
      partedFiles: []),
  ]

  private static let appSupport = URL(fileURLWithPath: "/tmp/eg1-mlx-bundled/app-support")

  @Test(arguments: published)
  func theModelManifestIsThePublishedSizeAndHandsTheEngineItsFolders(_ item: Published) throws {
    let manifest = try Self.manifest(item.model)
    #expect(manifest.manifestDigest == item.modelDigest)
    #expect(manifest.identity.revision == item.revision)
    #expect(manifest.identity.variant == EGOneArtifactCatalog.modelVariant)
    #expect(manifest.identity.runtimeABI == EGOneArtifactCatalog.runtimeABI)
    #expect(manifest.files.count == item.fileCount)
    #expect(manifest.totalBytes == item.totalBytes)
    #expect(manifest.admission.entrypointFile == "config.json")
    #expect(manifest.admission.evictPreviousRevisions)

    // One address: our model host (no bundled manifest names the pre-#3271 host).
    #expect(manifest.sources.map(\.id) == ["our_copy"])
    #expect(
      manifest.sources.map(\.baseURL.absoluteString) == [
        "https://models.enviouswispr.com/eg1/\(item.revision)/",
      ])

    // No single download is larger than the limit; a larger file travels as parts, and then
    // every address must serve the parts (the whole file is not uploaded).
    let parted = manifest.files.filter { $0.parts != nil }
    #expect(parted.map(\.path) == item.partedFiles)
    for file in manifest.files {
      let fetched = file.parts?.map(\.sizeBytes) ?? [file.sizeBytes]
      #expect(
        fetched.allSatisfy { $0 <= 450_000_000 }, "\(file.path) has a download over the limit")
    }
    #expect(manifest.sources.allSatisfy { ($0.servesParts == true) == !parted.isEmpty })

    // The licence and notice files travel with the model.
    #expect(manifest.files.contains { $0.path == "LICENSE" })
    #expect(manifest.files.contains { $0.path == "NOTICE" })
    // The prompt form the helper reads from the folder is part of the pinned files.
    #expect(manifest.files.contains { $0.path == "chat_template.jinja" })

    // The catalog takes it as this size and as no other.
    let registration = try EGOneArtifactCatalog.modelRegistration(
      item.size, manifest: manifest, appSupport: Self.appSupport)
    for other in [EGOneSize.full, .mini, .micro] where other != item.size {
      #expect(throws: EGOneArtifactCatalog.Refusal.self) {
        try EGOneArtifactCatalog.modelRegistration(
          other, manifest: manifest, appSupport: Self.appSupport)
      }
    }
    let folders = try #require(EGOneArtifactCatalog.launchFolders(for: registration))
    #expect(folders.model == registration.installDirectory)
    #expect(folders.draft == registration.installDirectory.appendingPathComponent("helper", isDirectory: true))
    #expect(manifest.files.contains { $0.path == "helper/config.json" && $0.component == "helper" })
    #expect(manifest.files.contains { $0.path == "config.json" })
  }

  @Test func everyPublishedManifestIsAnAppResource() throws {
    let project = try String(contentsOf: RepoRoot.sourceURL("Project.swift"), encoding: .utf8)
    for item in Self.published {
      #expect(
        project.contains("\"Sources/EnviousWispr/Resources/\(item.model).json\""),
        "\(item.model).json must be listed in the app target's resources")
    }
  }
}
