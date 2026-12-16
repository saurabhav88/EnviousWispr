import CryptoKit
import EnviousWisprCore
import EnviousWisprPostProcessing
@preconcurrency import FluidAudio
import Foundation
import Testing

@testable import EnviousWisprLLM
@testable import EnviousWisprModelDelivery

// MARK: - Fixture support

/// Builds a structurally-valid schema-v1 manifest JSON with a CORRECT
/// canonical digest using the same canonicalization the Swift loader recomputes
/// (sorted keys, compact separators — there is no Python authoring tool).
/// Fixture files carry REAL SHA-256s of their content so admission tests can
/// verify end to end.
enum ManifestFixture {
  static func sha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
  }

  static func manifestJSON(
    files: [(path: String, content: Data, component: String)],
    sources: [[String: String]] = [
      ["id": "our_copy", "baseURL": "https://mirror.invalid.example/base/"],
      ["id": "backup", "baseURL": "https://upstream.invalid.example/base/"],
    ],
    family: String = "parakeet",
    schemaVersion: Int = 1,
    mutate: ((inout [String: Any]) -> Void)? = nil
  ) throws -> Data {
    var object: [String: Any] = [
      "schemaVersion": schemaVersion,
      "identity": [
        "family": family, "name": "fixture-model", "revision": "rev1",
        "variant": "int8", "runtimeABI": "fluidAudio-test",
      ],
      "files": files.map {
        [
          "path": $0.path, "sizeBytes": $0.content.count,
          "sha256": sha256($0.content), "component": $0.component,
        ] as [String: Any]
      },
      "optionalFiles": [] as [Any],
      "totalBytes": files.reduce(0) { $0 + $1.content.count },
      "sources": sources,
      "admission": [
        "layout": "componentSet", "installLocation": "fixture",
        "diskHeadroomFactor": "2.2", "evictPreviousRevisions": false,
      ] as [String: Any],
    ]
    mutate?(&object)
    let canonical = try JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    object["manifestDigest"] = sha256(canonical)
    return try JSONSerialization.data(withJSONObject: object)
  }

  static func manifest(
    files: [(path: String, content: Data, component: String)]
  ) throws -> DeliveryManifest {
    try DeliveryManifest.load(from: manifestJSON(files: files))
  }

  static let smallFiles: [(path: String, content: Data, component: String)] = [
    ("Encoder.mlmodelc/coremldata.bin", Data("encoder-bytes".utf8), "Encoder.mlmodelc"),
    ("Encoder.mlmodelc/weights/weight.bin", Data("weights".utf8), "Encoder.mlmodelc"),
    ("vocab.json", Data("{\"a\":1}".utf8), "vocab.json"),
  ]
}

/// #4424: offline bytes must match the pinned runtime without replacing the admitted low set.
@Suite(.tags(.driftGuard)) struct SpeakerFinalManifestTests {
  private func load() throws -> DeliveryManifest {
    let url = ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/speaker-final-delivery-manifest.json")
    let data = try Data(contentsOf: url)
    let manifest = try DeliveryManifest.load(from: data)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == manifest.manifestDigest)
    return manifest
  }

  @Test func independentPinnedArtifact() throws {
    let final = try load()
    let live = try SpeakerLiveManifestTests.load().manifest
    #expect(final.identity.family == .speakerLive)
    #expect(final.identity.variant == "offline-v2")
    #expect(final.identity.revision == SpeakerLiveManifestTests.revision)
    #expect(final.identity.runtimeABI == live.identity.runtimeABI)
    #expect(final.identity != live.identity)
    #expect(final.totalBytes == 199_162_403)
    #expect(final.files.count == 5)
    #expect(final.sources.map(\.id) == live.sources.map(\.id))
    #expect(final.sources.map(\.baseURL) == live.sources.map(\.baseURL))
    #expect(
      live.manifestDigest == "24ad0a799afdc68cf0ce527389729f830f47482fbfffdabfedba8602000bef8c")
    #expect(
      final.files.first { $0.path.hasSuffix("weights/weight.bin") }?.sha256
        == "bab76e5f190d0e4a4e174e7fcb1e9beea58c6b2be56e665e2cac8fba6d10f7f1")
    // #4424: the real app reads Bundle.main; source-tree fixture loading cannot prove shipping.
    let project = try String(
      contentsOf: ParakeetShippedManifestTests.repoRoot
        .appendingPathComponent("Project.swift"), encoding: .utf8)
    let declarations = Set(
      project.split(separator: "\n").map {
        $0.trimmingCharacters(in: .whitespaces)
      })
    for leaf in ["speaker-live-delivery-manifest.json", "speaker-final-delivery-manifest.json"] {
      #expect(
        declarations.contains("\"Sources/EnviousWispr/Resources/\(leaf)\","),
        "\(leaf) must ship in the app target for Bundle.main registration")
    }
  }

  @Test func offlineLayoutMatchesPinnedRuntime() throws {
    let final = try load()
    let live = try SpeakerLiveManifestTests.load().manifest
    let config = Nemotron3Config.offline
    let model = config.modelFileName
    let expected = Set([
      "\(model)/analytics/coremldata.bin", "\(model)/coremldata.bin", "\(model)/model.mil",
      "\(model)/weights/weight.bin", ModelNames.Nemotron3.silenceEmbeddingFile,
    ])
    #expect(Set(final.files.map(\.resolvedInstallPath)) == expected)
    #expect(final.admission.entrypointFile == "\(model)/coremldata.bin")
    #expect(
      final.files.filter { $0.component == model }.allSatisfy {
        $0.path == "\(config.hubSubdirectory)/\($0.resolvedInstallPath)"
      })
    #expect(
      final.files.first { $0.path == ModelNames.Nemotron3.silenceEmbeddingFile }?.sha256
        == live.files.first {
          $0.path == ModelNames.Nemotron3.silenceEmbeddingFile
        }?.sha256)
  }
}

@Suite struct DeliveryManifestTests {
  @Test func validManifestLoadsAndGroupsComponents() throws {
    let manifest = try ManifestFixture.manifest(files: ManifestFixture.smallFiles)
    #expect(manifest.identity.family == .parakeet)
    #expect(manifest.files.count == 3)
    #expect(manifest.totalBytes == 27)
    let components = manifest.filesByComponent
    #expect(components.map(\.component) == ["Encoder.mlmodelc", "vocab.json"])
    #expect(components[0].files.count == 2)
  }

  @Test func unknownSchemaVersionIsRefused() throws {
    let data = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles, schemaVersion: 2)
    #expect(throws: DeliveryManifest.ManifestError.unsupportedSchemaVersion(2)) {
      try DeliveryManifest.load(from: data)
    }
  }

  @Test func tamperedDigestIsRefused() throws {
    var data = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles)
    var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    object["manifestDigest"] = String(repeating: "0", count: 64)
    data = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: data) }
  }

  @Test func tamperedHashIsRefusedByDigest() throws {
    // The trust root: mutating any byte of files[] after digest computation
    // fails the load — hashes are immutable outside a trusted app update.
    var data = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles)
    var object = try JSONSerialization.jsonObject(with: data) as! [String: Any]
    var files = object["files"] as! [[String: Any]]
    files[0]["sha256"] = String(repeating: "a", count: 64)
    object["files"] = files
    data = try JSONSerialization.data(withJSONObject: object)
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: data) }
  }

  @Test func structuralRefusals() throws {
    // sources[0] must be our_copy (source POLICY is manifest-authored).
    let badFirstSource = try ManifestFixture.manifestJSON(
      files: ManifestFixture.smallFiles,
      sources: [["id": "backup", "baseURL": "https://upstream.invalid.example/base/"]])
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: badFirstSource) }

    // Path traversal never loads.
    let traversal = try ManifestFixture.manifestJSON(
      files: [("../escape", Data("x".utf8), "c")])
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: traversal) }

    // totalBytes arithmetic is enforced.
    let badTotal = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles) { object in
      object["totalBytes"] = 999
    }
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: badTotal) }

    // v1.4 `runtimeIdentityDigest` (#996 phase D): optional, but when present it
    // is 64 LOWERCASE ASCII hex characters. Full-width digits are hex to
    // `Character.isHexDigit` and are refused here (round 17 control).
    let asciiDigest = String(repeating: "0a", count: 32)
    let good = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles) { object in
      object["runtimeIdentityDigest"] = asciiDigest
    }
    #expect(try DeliveryManifest.load(from: good).runtimeIdentityDigest == asciiDigest)
    let fullWidth = String(repeating: "\u{FF10}", count: 64)
    let badWidth = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles) { object in
      object["runtimeIdentityDigest"] = fullWidth
    }
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: badWidth) }
    let upper = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles) { object in
      object["runtimeIdentityDigest"] = asciiDigest.uppercased()
    }
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: upper) }
    let short = try ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles) { object in
      object["runtimeIdentityDigest"] = "abc"
    }
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: short) }
    // Absent stays fine (every pre-v1.4 manifest).
    #expect(
      try DeliveryManifest.load(
        from: ManifestFixture.manifestJSON(files: ManifestFixture.smallFiles)
      ).runtimeIdentityDigest == nil)
  }

  @Test func everyFamilyRequiresOurCopyFirst() throws {
    // Contract §7 mirror-first. #3735 removed the one exception (the retired WhisperKit
    // family's HF-pinned CoreML source), so a non-our_copy primary is refused everywhere.
    let hfOnly = [["id": "hugging_face", "baseURL": "https://hf.invalid.example/base/"]]
    for family in ["parakeet", "whisper", "cohere", "eg_one", "s1_mini"] {
      let hfFirst = try ManifestFixture.manifestJSON(
        files: ManifestFixture.smallFiles, sources: hfOnly, family: family)
      #expect(throws: (any Error).self, "\(family)") {
        try DeliveryManifest.load(from: hfFirst)
      }
    }
    // The retired family no longer decodes at all: an unknown family must fail.
    let retired = try ManifestFixture.manifestJSON(
      files: ManifestFixture.smallFiles, family: "whisper_kit")
    #expect(throws: (any Error).self) { try DeliveryManifest.load(from: retired) }
  }

  @Test func missingBundleResourceThrowsTyped() {
    #expect(throws: DeliveryManifest.ManifestError.resourceMissing("nope")) {
      _ = try DeliveryManifest.loadBundled(resource: "nope", bundle: .main)
    }
  }
}

// MARK: - Shipped manifests (golden fixtures)

/// #3735: the transcribe.cpp Whisper GGUF manifests. Bytes verified over the public copy
/// before bundling (`docs/audits/3735-swap/chunk2/public-verify.txt`); the turbo file is
/// served from our copy as three ordered transport parts (not loadable GGUF shards), the
/// small model as one object, each with the pinned Hugging Face revision as whole-file
/// backup. Digests regenerated with `scripts/regen-delivery-manifest-digest.py` and
/// reproduced by the Swift loader below.
@Suite(.tags(.driftGuard)) struct WhisperGGUFManifestTests {
  static let turboGoldenDigest = "2c273da9b3d15647afdf694b18f5d45bdb3353bf887bbfd1fd3fd9e7189e4913"
  static let previewGoldenDigest =
    "da2db7892d82cdd4c95bfef124e6af67cd181f4b9644410434f91ca874e28aa4"

  static func load(_ name: String) throws -> (manifest: DeliveryManifest, data: Data) {
    let data = try Data(
      contentsOf: ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
        "Sources/EnviousWispr/Resources/\(name).json"))
    return (try DeliveryManifest.load(from: data), data)
  }

  @Test func turboManifestPinsTheApprovedFileAsThreeOrderedParts() throws {
    let (manifest, data) = try Self.load("whisper-delivery-manifest")
    #expect(manifest.manifestDigest == Self.turboGoldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.turboGoldenDigest)
    #expect(manifest.identity.family == .whisper)
    #expect(manifest.identity.name == "whisper-large-v3-turbo-gguf")
    #expect(manifest.identity.revision == "5eaf945c7978e564bae5b28a5b1639dd93c2bfb1")
    #expect(manifest.identity.variant == "q8_0")
    #expect(manifest.identity.runtimeABI == "transcribecpp-ew-3735-v0.4.0.4")
    #expect(manifest.sources.map(\.id) == ["our_copy", "hf_pinned"])
    #expect(manifest.sources.first?.servesParts == true)
    #expect(manifest.files.count == 1)
    let file = try #require(manifest.files.first)
    #expect(file.path == "whisper-large-v3-turbo-Q8_0.gguf")
    #expect(file.sizeBytes == 886_381_760)
    #expect(file.sha256 == "b2e30cc286bc9f3aba4db9099fc7403543497c05ce7100d0d83091ddfd25a183")
    #expect(manifest.totalBytes == file.sizeBytes)
    let parts = try #require(file.parts)
    #expect(parts.map(\.path) == (1...3).map { "whisper-large-v3-turbo-Q8_0.gguf.part\($0)" })
    #expect(parts.reduce(0) { $0 + $1.sizeBytes } == file.sizeBytes)
    #expect(parts.allSatisfy { $0.sizeBytes <= 295_460_587 })
  }

  @Test func previewManifestPinsTheApprovedSmallModelAsOneObject() throws {
    let (manifest, data) = try Self.load("whisper-preview-delivery-manifest")
    #expect(manifest.manifestDigest == Self.previewGoldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.previewGoldenDigest)
    #expect(manifest.identity.family == .whisper)
    #expect(manifest.identity.name == "whisper-small-gguf")
    #expect(manifest.identity.revision == "a2073177cb69bd74b9ca9460b852d17fbfd5d68c")
    #expect(manifest.identity.variant == "q8_0")
    #expect(manifest.sources.map(\.id) == ["our_copy", "hf_pinned"])
    #expect(manifest.sources.contains { $0.servesParts == true } == false)
    let file = try #require(manifest.files.first)
    #expect(manifest.files.count == 1)
    #expect(file.sizeBytes == 269_751_136)
    #expect(file.sha256 == "9b9c8811bbcc82a7766f0fb0925614bdacb0923b2cc630daeac17108b655b860")
    #expect(file.parts == nil)
  }

  @Test func bothIdentitiesAreWhisperFamilyAndDistinct() throws {
    let turbo = try Self.load("whisper-delivery-manifest").manifest.identity
    let preview = try Self.load("whisper-preview-delivery-manifest").manifest.identity
    #expect(turbo.cacheKey != preview.cacheKey)
    #expect(turbo.family == .whisper && preview.family == .whisper)
  }

  @Test func bothManifestsAreDeclaredAsAppResources() throws {
    let project = try String(
      contentsOf: ParakeetShippedManifestTests.repoRoot.appendingPathComponent("Project.swift"),
      encoding: .utf8)
    for name in ["whisper-delivery-manifest.json", "whisper-preview-delivery-manifest.json"] {
      #expect(
        project.contains("Sources/EnviousWispr/Resources/\(name)"),
        "\(name) must be listed in the app target's resources")
    }
  }
}

/// #5414: the Cohere Transcribe 2.0 GGUF manifests. Each pins a Hugging Face commit read from
/// the Hub API; size and SHA-256 of the pinned file equal the local benchmark file (checked
/// 2026-12-15 against the Hub's LFS record and `shasum -a 256`). Large is served from our copy
/// as five ordered transport parts of at most about 300 MB, Small as two (one object is over
/// the 300 MiB upload limit of our bucket's API). Digests were produced with `scripts/regen-delivery-manifest-digest.py`'s
/// `canonical_digest` and are reproduced by the Swift loader below.
@Suite(.tags(.driftGuard)) struct CohereGGUFManifestTests {
  static let largeGoldenDigest =
    "42c18aa4376e8ac303b64686e30450de6c5a92d4fe1c0199aa5c46a8c2ffe892"
  static let smallGoldenDigest =
    "aa65420ece1d3fe106a558b144efdd85cc5d44bee6639ca967f13fafe2934d19"

  static func load(_ name: String) throws -> (manifest: DeliveryManifest, data: Data) {
    let data = try Data(
      contentsOf: ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
        "Sources/EnviousWispr/Resources/\(name).json"))
    return (try DeliveryManifest.load(from: data), data)
  }

  static func registration(_ manifest: DeliveryManifest) -> DeliveryRegistration {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
      .appendingPathComponent("estimate-\(UUID().uuidString)", isDirectory: true)
    return DeliveryRegistration(
      manifest: manifest, installDirectory: root.appendingPathComponent("install"),
      metadataDirectory: root.appendingPathComponent("meta"))
  }

  static func freshEstimate(_ manifest: DeliveryManifest)
    -> ModelDeliveryController.DownloadEstimate
  {
    ModelDeliveryController.downloadEstimate(registration(manifest))
  }

  /// #5414: the numbers a stopped download leaves, as sparse files of the real part sizes.
  @Test func estimateCountsTheSavedPartsOfAStoppedDownload() throws {
    let (manifest, _) = try Self.load("cohere-large-delivery-manifest")
    let registration = Self.registration(manifest)
    let root = registration.metadataDirectory.deletingLastPathComponent()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = manifest.files[0]
    let parts = try #require(file.parts)
    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    func place(_ url: URL, _ bytes: Int64) throws {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      #expect(FileManager.default.createFile(atPath: url.path, contents: nil))
      let handle = try FileHandle(forWritingTo: url)
      try handle.truncate(atOffset: UInt64(bytes))
      try handle.close()
    }
    for index in 0..<4 {
      try place(
        ManifestFetchTask.TransportLayout.partURL(in: staging, file: file, index: index),
        parts[index].sizeBytes)
    }
    let saved = parts[0..<4].reduce(Int64(0)) { $0 + $1.sizeBytes }
    let stopped = ModelDeliveryController.downloadEstimate(registration)
    #expect(stopped.savedBytes == saved)
    // The last part plus the joined file, plus a tenth.
    #expect(
      stopped.requiredBytes == Int64(Double(parts[4].sizeBytes + 1_404_711_296) * 1.1))
    #expect(stopped.resumeBytes == saved)
    // A backup server's part of the whole file counts too: a removal frees both. A resume still
    // starts from the split parts.
    try place(staging.appendingPathComponent(file.resolvedInstallPath), 1_000)
    let both = ModelDeliveryController.downloadEstimate(registration)
    #expect(both.savedBytes == saved + 1_000)
    #expect(both.resumeBytes == saved)
    // The file itself in place: nothing left to make room for.
    try place(
      registration.installDirectory.appendingPathComponent(file.resolvedInstallPath), 1_404_711_296)
    #expect(ModelDeliveryController.downloadEstimate(registration).requiredBytes == 0)
  }

  @Test func largeManifestPinsTheApprovedFileAsFiveOrderedParts() throws {
    let (manifest, data) = try Self.load("cohere-large-delivery-manifest")
    #expect(manifest.manifestDigest == Self.largeGoldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.largeGoldenDigest)
    #expect(manifest.identity.family == .cohere)
    #expect(manifest.identity.name == "cohere-large-gguf")
    // The parts and the joined file at once, plus a tenth. Literal, not derived.
    #expect(Self.freshEstimate(manifest).requiredBytes == 3_090_364_851)
    #expect(manifest.identity.revision == "c5ee570b152bafdede71a08da15a10526d889209")
    #expect(manifest.identity.variant == "q4_k_m")
    #expect(manifest.identity.runtimeABI == "transcribecpp-ew-5414-v0.6.0.1")
    #expect(manifest.sources.map(\.id) == ["our_copy", "hf_pinned"])
    #expect(manifest.sources.first?.servesParts == true)
    #expect(
      manifest.sources.first?.baseURL.absoluteString
        == "https://models.enviouswispr.com/cohere/handy-computer/cohere-transcribe-2.0-gguf/c5ee570b152bafdede71a08da15a10526d889209/"
    )
    #expect(
      manifest.sources.last?.baseURL.absoluteString
        == "https://huggingface.co/handy-computer/cohere-transcribe-2.0-gguf/resolve/c5ee570b152bafdede71a08da15a10526d889209/"
    )
    let file = try #require(manifest.files.first)
    #expect(manifest.files.count == 1)
    #expect(file.path == "cohere-transcribe-2.0-Q4_K_M.gguf")
    #expect(file.sizeBytes == 1_404_711_296)
    #expect(file.sha256 == "27ce7f9d9a69bf00353e8d69a17a4a79f070fad993a3e836ab76514589da8890")
    #expect(manifest.totalBytes == file.sizeBytes)
    let parts = try #require(file.parts)
    #expect(parts.map(\.path) == (1...5).map { "cohere-transcribe-2.0-Q4_K_M.gguf.part\($0)" })
    #expect(
      parts.map(\.sha256) == [
        "7b622bd88555d59cf77bc604a0039eae3906ba30daca178122a0d8adce0f2adc",
        "e585261927514975142a0fb95ce53dc587197ccaa9b665cd45d97c0c5d00fa7a",
        "4b5c162179d28f434643784b063ed8587795fed95da4be606e596e06c367bff7",
        "c8e040b80e8aaa6a11ab6c9b8ff29f8b932cb1f1abd34ee535ebad75a2527ae7",
        "9b9c3cbaeec981f9919fa9af8df43105f04cab6ea8e3153f555d7b7bcb182660",
      ])
    #expect(parts.reduce(0) { $0 + $1.sizeBytes } == file.sizeBytes)
    #expect(parts.allSatisfy { $0.sizeBytes <= 300_000_000 })
  }

  @Test func smallManifestPinsTheApprovedFileAsTwoOrderedParts() throws {
    let (manifest, data) = try Self.load("cohere-small-delivery-manifest")
    #expect(manifest.manifestDigest == Self.smallGoldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.smallGoldenDigest)
    #expect(manifest.identity.family == .cohere)
    #expect(manifest.identity.name == "cohere-small-gguf")
    // The parts and the joined file at once, plus a tenth. Literal, not derived.
    #expect(Self.freshEstimate(manifest).requiredBytes == 848_735_712)
    #expect(manifest.identity.revision == "e964315c3683c5c767418452ccce0819f455ac11")
    #expect(manifest.identity.variant == "q5_k_m")
    #expect(manifest.identity.runtimeABI == "transcribecpp-ew-5414-v0.6.0.1")
    #expect(manifest.sources.map(\.id) == ["our_copy", "hf_pinned"])
    #expect(manifest.sources.first?.servesParts == true)
    #expect(
      manifest.sources.first?.baseURL.absoluteString
        == "https://models.enviouswispr.com/cohere/handy-computer/cohere-transcribe-2.0-nano-gguf/e964315c3683c5c767418452ccce0819f455ac11/"
    )
    #expect(
      manifest.sources.last?.baseURL.absoluteString
        == "https://huggingface.co/handy-computer/cohere-transcribe-2.0-nano-gguf/resolve/e964315c3683c5c767418452ccce0819f455ac11/"
    )
    let file = try #require(manifest.files.first)
    #expect(manifest.files.count == 1)
    #expect(file.path == "cohere-transcribe-2.0-nano-Q5_K_M.gguf")
    #expect(file.sizeBytes == 385_788_960)
    #expect(file.sha256 == "b4777c482d026ef4f9b9df26692e41abf0a214cf4324ebbee86756e97c16286f")
    #expect(manifest.totalBytes == file.sizeBytes)
    let parts = try #require(file.parts)
    #expect(
      parts.map(\.path) == (1...2).map { "cohere-transcribe-2.0-nano-Q5_K_M.gguf.part\($0)" })
    #expect(
      parts.map(\.sha256) == [
        "0d2c5fbdc54fa676d694264461d4a53b9c26bf2d75dc52fdf8f9e5059587f4af",
        "9453e235edc6c4d7a701a1c6de9fe365e3a2fdb689b717599e7740e822124d13",
      ])
    #expect(parts.reduce(0) { $0 + $1.sizeBytes } == file.sizeBytes)
    #expect(parts.allSatisfy { $0.sizeBytes <= 300_000_000 })
  }

  @Test func bothSizesAreCohereFamilyWithTheirOwnIdentityAndFolderToken() throws {
    let large = try Self.load("cohere-large-delivery-manifest").manifest
    let small = try Self.load("cohere-small-delivery-manifest").manifest
    #expect(large.identity.cacheKey != small.identity.cacheKey)
    #expect(large.identity.family == .cohere && small.identity.family == .cohere)
    #expect(large.admission.installLocation != small.admission.installLocation)
    #expect(large.files.first?.path != small.files.first?.path)
  }

  @Test func bothManifestsAreDeclaredAsAppResources() throws {
    let project = try String(
      contentsOf: ParakeetShippedManifestTests.repoRoot.appendingPathComponent("Project.swift"),
      encoding: .utf8)
    for name in ["cohere-large-delivery-manifest.json", "cohere-small-delivery-manifest.json"] {
      #expect(
        project.contains("Sources/EnviousWispr/Resources/\(name)"),
        "\(name) must be listed in the app target's resources")
    }
  }

  @Test func whisperAndParakeetManifestsKeepTheirDigests() throws {
    // A digest change makes every installed user re-verify; Cohere work must never move these.
    #expect(
      try Self.load("whisper-delivery-manifest").manifest.manifestDigest
        == WhisperGGUFManifestTests.turboGoldenDigest)
    #expect(
      try Self.load("whisper-preview-delivery-manifest").manifest.manifestDigest
        == WhisperGGUFManifestTests.previewGoldenDigest)
  }
}

/// #996 phase D, #3105: the correction judge's delivery manifest, Judge 1 v31.
/// The byte-level constants were measured from the
/// STAGED folder (`scripts/build-edit-judge-delivery-manifest.py`, export
/// `20260925T232551Z-668f45b8` of run `20260925T221706Z-dbc928ac`, fp16), the
/// same bytes the mirror receives (every hosted object verified by download). The package's own tree digest (what
/// `CoreMLCorrectionJudge` binds at load) is asserted through the weights
/// file's SHA-256, which is the one file whose bytes decide the model.
///
/// QUALIFIED (2026-09-26) on founder decisions, not exam v2 (see
/// `CorrectionJudgeArmSelection.qualified`): macOS 27 by its conversion
/// receipt, 14/15/26 by the founder's "no need to test the judge on older
/// versions". Every row binds this manifest's `runtimeIdentityDigest`, which is
/// what turns the download on.
/// A re-export mints a new package digest even over identical weights (the
/// package carries a fresh model id), so the identity, the revision and the
/// golden digest move together and the weights digest need not. The manifest
/// digest also changes when license metadata changes.
@Suite(.tags(.driftGuard)) struct EditJudgeManifestTests {
  static var manifestURL: URL {
    ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/edit-judge-delivery-manifest.json")
  }

  static let goldenDigest = "468eb4ac88d37e534bd2195ceac83f6b74a72be91d5fbdc3be5cee200422a3d7"
  static let weightsSHA256 = "b43396668bcf616113fe2ecd4b2e2a6186a8105e0345c9c20f94d878683c65a9"

  @Test func editJudgeManifestLoadsAndMatchesGoldenDigest() throws {
    let data = try Data(contentsOf: Self.manifestURL)
    let manifest = try DeliveryManifest.load(from: data)
    #expect(manifest.manifestDigest == Self.goldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.goldenDigest)

    #expect(manifest.identity.family == .editJudge)
    #expect(manifest.identity.name == "xenc-mmbert-small")
    #expect(manifest.identity.revision == "dbc928ac-668f45b8")
    #expect(manifest.identity.variant == "fp16")
    #expect(manifest.identity.runtimeABI == "coreml-edit-judge-v1")
    #expect(manifest.files.count == 9)
    #expect(manifest.totalBytes == 319_801_618)
    #expect(manifest.optionalFiles.isEmpty)
    // The runtime identity the fetch policy checks a qualification against
    // BEFORE downloading: the loader's composite digest, computed from the
    // staged runtime manifest's own package, tokenizer and config SHA-256s.
    #expect(
      manifest.runtimeIdentityDigest
        == CoreMLCorrectionJudge.classifierIdentityDigest(
          packageSHA256: "984ac8f85c749e30ccebb1ecfc1170b7fd94d1c90d9ba80f4d3c02c09106013e",
          tokenizerSHA256: "a068687ff92c2c7d59523d2582f39ded9d12c02a0c0e6d34be29eef9ca93dfdd",
          configSHA256: "abd9df99745c60dcfe982fda982b25bd486966129893ae4a5f6f249439223f44"))
    #expect(
      manifest.runtimeIdentityDigest
        == "73d1c5147945dff0b7aa8ba0bd5de8669750955eaf4f51895c1741b4575adb2a")
    // Qualified (2026-09-26): the shipped table names exactly this digest, so
    // the fetch policy may start the download; the bundled manifest and the
    // qualification row cannot drift apart without this line going red.
    #expect(
      CorrectionJudgeArmSelection.classifierIsQualifiedSomewhere(
        digest: manifest.runtimeIdentityDigest, osMajor: 27) == true)
    // One row per supported major, every row naming the delivered bytes and
    // its own receipt (27: the conversion receipt on the founder's Mac; 26, 15
    // and 14: the founder's 2026-09-26 decision not to run older macOS).
    // Every classifier row is validated BEFORE any filtering, so a stray row
    // with a wrong digest or a second major cannot hide behind the good ones.
    let classifierRows = CorrectionJudgeArmSelection.qualified.filter { $0.arm == .classifier }
    #expect(classifierRows.count == 4)
    #expect(
      classifierRows.allSatisfy {
        $0.configDigest == manifest.runtimeIdentityDigest && $0.osMajors.count == 1
      })
    #expect(Set(classifierRows.compactMap { $0.osMajors.first }) == [14, 15, 26, 27])
    #expect(
      Set(classifierRows.map(\.receipt)).count == classifierRows.count,
      "each major cites its own receipt")
    #expect(
      classifierRows.first { $0.osMajors == [27] }?.receipt
        == "2026-09-25T23-25-51Z-xenc-mmbert-small-v31-spell-fp16-conversion-macos27")
    #expect(
      classifierRows.first { $0.osMajors == [26] }?.receipt
        == "founder-2026-09-26-no-older-macos-runs-v31-macos26")
    #expect(
      classifierRows.first { $0.osMajors == [15] }?.receipt
        == "founder-2026-09-26-no-older-macos-runs-v31-macos15")
    #expect(
      classifierRows.first { $0.osMajors == [14] }?.receipt
        == "founder-2026-09-26-no-older-macos-runs-v31-macos14")

    let byPath = Dictionary(uniqueKeysWithValues: manifest.files.map { ($0.path, $0) })
    // Everything `CoreMLCorrectionJudge.load` reads from a delivered folder.
    // Only what the loader reads: the export's `training-manifest.json` is not staged.
    #expect(byPath["training-manifest.json"] == nil)
    for required in [
      "training-manifest-shaped.json", "verification.json", "tokenizer-contract.json",
      "tokenizer/tokenizer.json", "tokenizer/tokenizer_config.json",
      "tokenizer/special_tokens_map.json",
      "xenc-mmbert-small-fp16.mlpackage/Manifest.json",
      "xenc-mmbert-small-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel",
      "xenc-mmbert-small-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
    ] {
      #expect(byPath[required] != nil, "missing file \(required)")
    }
    #expect(
      byPath["xenc-mmbert-small-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin"]?.sha256
        == Self.weightsSHA256)
    #expect(
      byPath["xenc-mmbert-small-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin"]?.sizeBytes
        == 281_038_400)
    // Fetch path and install path coincide: the staged folder IS the install layout,
    // and every file's component is its top path segment (contract §4c).
    for file in manifest.files {
      #expect(file.resolvedInstallPath == file.path)
      #expect(
        file.component == String(file.path.split(separator: "/")[0]), Comment(rawValue: file.path))
    }
    #expect(manifest.admission.entrypointFile == "training-manifest-shaped.json")
    #expect(manifest.admission.evictPreviousRevisions == true)
  }

  /// Our own weights, so our mirror is the ONLY source: there is no upstream to
  /// fall back to and no licence question about re-hosting.
  @Test func editJudgeSourceIsOurMirrorOnly() throws {
    let manifest = try DeliveryManifest.load(from: Data(contentsOf: Self.manifestURL))
    #expect(manifest.sources.count == 1)
    #expect(manifest.sources.first?.id == "our_copy")
    #expect(
      manifest.sources.first?.baseURL.absoluteString
        == "https://models.enviouswispr.com/edit-judge/dbc928ac-668f45b8/")
  }

  @Test func editJudgeManifestIsDeclaredAsAppResource() throws {
    let project = try String(
      contentsOf: ParakeetShippedManifestTests.repoRoot.appendingPathComponent("Project.swift"),
      encoding: .utf8)
    #expect(
      project.contains("Sources/EnviousWispr/Resources/edit-judge-delivery-manifest.json"),
      "edit-judge-delivery-manifest.json must be listed in the app target's resources")
  }
}

@Suite struct ParakeetShippedManifestTests {
  /// Repo-relative path via #filePath — the ceilings-test house pattern for
  /// reading source-tree files from unit tests.
  static var repoRoot: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // (file)
      .deletingLastPathComponent()  // ModelDelivery
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
  }

  static var shippedManifestURL: URL {
    repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/parakeet-delivery-manifest.json")
  }

  /// #3546: the v3 manifest, kept byte-identical so an installed v3 can still
  /// be accepted while Ultra arrives.
  static var retiredV3ManifestURL: URL {
    repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/parakeet-v3-retired-manifest.json")
  }

  /// #3546 (2026-10-11): the shipped Parakeet is Ultra at the pinned upstream
  /// revision, served from our copy (the encoder in two parts) with the
  /// pinned Hugging Face revision as backup. The bytes were verified against
  /// the public copy (`docs/audits/3546-ship/chunk8-public-verify.json`).
  /// `runtimeABI` is fork pin fb506037 (the live inference-entry hook, requalified
  /// in `docs/audits/3546-ship/signal-requal/result.md`); regenerated with
  /// `scripts/regen-delivery-manifest-digest.py --write`, control OK.
  /// Updated 2026-11-10 (#4483): `runtimeABI` advanced to fork pin 8e64f574 (upstream
  /// v0.18.3 + the same three carries). Identical model bytes (`identity.revision`
  /// unchanged): existing installs revalidate once and are re-admitted without a download.
  /// Regenerated with the same script, control OK.
  static let shippedUltraGoldenDigest =
    "25c938573e75ed3089669ff45a34ed40855c01a68d021fe24708c5cd54a3ecd5"

  @Test func shippedManifestIsUltraAndMatchesGoldenDigest() throws {
    let data = try Data(contentsOf: Self.shippedManifestURL)
    let manifest = try DeliveryManifest.load(from: data)
    #expect(manifest.manifestDigest == Self.shippedUltraGoldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.shippedUltraGoldenDigest)
    #expect(manifest.identity.name == "parakeet-ultra-coreml")
    #expect(manifest.identity.revision == "95eaa59a39d4394f047a4dc5cce480388a60d1b6")
    // #3546 §3.7 T1: telemetry names the model with these Core literals.
    #expect(ParakeetModel.ultra.manifestName == manifest.identity.name)
    #expect(ParakeetModel.ultra.manifestVariant == manifest.identity.variant)
    #expect(manifest.files.count == 20)
    #expect(manifest.totalBytes == 632_314_500)
    #expect(manifest.sources.map(\.id) == ["our_copy", "backup"])
    let components = Set(manifest.files.map(\.component))
    for required in [
      "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
      "Preprocessor.mlmodelc", "parakeet_vocab.json",
    ] {
      #expect(components.contains(required), "missing component \(required)")
    }
  }

  /// The committed golden digest: the Python authoring validator and the
  /// Swift loader MUST both reproduce it (one canonicalization, two
  /// implementations — a drift here would reject a valid manifest at
  /// runtime).
  // Updated 2026-07-07 (#1405 Phase 2): `our_copy` baseURL repointed to the
  // edge-cached `/parakeet/` path; digest recomputed via the same canonicalization.
  // Updated 2026-07-25 (#1792): `identity.runtimeABI` bumped to the fork pin
  // carrying the finalization fix. `runtimeABI` participates in the canonical
  // JSON, so the digest moves with it — cloud review caught the stale value,
  // which would have made `loadBundled` reject the manifest on every launch.
  // Updated 2026-08-07 (#1981): `runtimeABI` advanced to fork pin a1767d86
  // (upstream catch-up). Identical model bytes; the digest change deliberately
  // invalidates the prior Parakeet admission marker, causing one full verification
  // pass and re-admission with no re-download (CacheAdmission.isAdmitted
  // digest equality; ModelIdentity invariant 9 keeps delivery runtime-agnostic).
  // Updated 2026-08-12 (#1678): `runtimeABI` advanced to fork pin bf9fe27f,
  // which scopes the decoder's English token blocklist to French so a language
  // lock stops corrupting German. Identical model bytes — the fork commit
  // touches only `TdtDecoderV3.swift` and its tests — so this is the same
  // re-admission-without-re-download case as #1981 above. Regenerated with
  // `scripts/regen-delivery-manifest-digest.py`, which reproduces a manifest's
  // existing digest before writing a new one; that control is what makes the
  // value below trustworthy rather than merely fresh.
  // Updated 2026-09-09 (#2693): `backup` repointed off the moving `resolve/main/`.
  // Source-only; file hashes, sizes and identity unchanged. The new digest invalidates
  // existing admission markers, so a clean writable install revalidates and re-admits
  // without downloading — re-admission still runs cleanup and rewrites the marker
  // (`CacheAdmission.promoteAndAdmit` 3 and 4), so a dirty or unwritable one can fetch.
  // Updated 2026-09-10 (#2788): `runtimeABI` advanced to fork pin b29591ad (upstream
  // v0.15.7 + carries; the French-blocklist carry dropped for upstream's own, the
  // chunk-text assembly half of the fresh-state carry retired). Identical model bytes
  // (`identity.revision` unchanged) — the same re-admission-without-re-download case.
  // Regenerated with `scripts/regen-delivery-manifest-digest.py --write`, control OK.
  // Updated 2026-10-11 (#3546): this digest now pins the retired v3 manifest,
  // a byte-identical copy of the last shipped v3 manifest.
  static let goldenDigest = "2564836e6f6e1eaffda0485d2bef49cc9bbcfb654a49737ae820320a9d3bdcc6"

  @Test func retiredV3ManifestLoadsAndMatchesGoldenDigest() throws {
    let data = try Data(contentsOf: Self.retiredV3ManifestURL)
    let manifest = try DeliveryManifest.load(from: data)
    #expect(manifest.manifestDigest == Self.goldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.goldenDigest)
    #expect(manifest.identity.name == "parakeet-tdt-0.6b-v3-coreml")
    #expect(manifest.identity.revision == "aed02740059203c4a87495924f685de3722ae9ce")
    #expect(ParakeetModel.v3.manifestName == manifest.identity.name)
    #expect(ParakeetModel.v3.manifestVariant == manifest.identity.variant)
    #expect(manifest.files.count == 23)
    #expect(manifest.totalBytes == 483_256_769)
    #expect(manifest.sources.map(\.id) == ["our_copy", "backup"])
    // The no-network handoff requires the full required set (D1 §12).
    let components = Set(manifest.files.map(\.component))
    for required in [
      "Encoder.mlmodelc", "Decoder.mlmodelc", "JointDecisionv3.mlmodelc",
      "Preprocessor.mlmodelc", "parakeet_vocab.json",
    ] {
      #expect(components.contains(required), "missing component \(required)")
    }
  }

  /// Presence gate at test time (grounded r1 revision 9): the manifest must
  /// ride the APP target's resource list — a unit test cannot inspect the
  /// built .app, so assert the build declaration (ceilings-test style).
  @Test func manifestIsDeclaredAsAppResource() throws {
    let project = try String(
      contentsOf: Self.repoRoot.appendingPathComponent("Project.swift"), encoding: .utf8)
    #expect(
      project.contains("Sources/EnviousWispr/Resources/parakeet-delivery-manifest.json"),
      "parakeet-delivery-manifest.json must be listed in the app target's resources")
    #expect(
      project.contains("Sources/EnviousWispr/Resources/parakeet-v3-retired-manifest.json"),
      "parakeet-v3-retired-manifest.json must be listed in the app target's resources")
  }

  /// Cross-artifact gate (PR-2a/PR-2b): every (path, size, sha256) in the
  /// v3 manifest matches the mirror Worker's byte-verified seed. #3546: the
  /// Worker still serves v3 to released builds and is unchanged, so its seed
  /// is checked against the retired v3 manifest, not the shipped Ultra one.
  @Test func retiredV3ManifestMatchesWorkerSeed() throws {
    let manifest = try DeliveryManifest.load(from: Data(contentsOf: Self.retiredV3ManifestURL))
    let seedData = try Data(
      contentsOf: Self.repoRoot.appendingPathComponent(
        "workers/parakeet-mirror/expected-manifest.json"))
    let seed = try JSONSerialization.jsonObject(with: seedData) as! [String: Any]
    let seedFiles = (seed["files"] as! [[String: Any]]).reduce(into: [String: (Int64, String)]()) {
      $0[$1["path"] as! String] = (Int64($1["size"] as! Int), $1["sha256"] as! String)
    }
    #expect(seedFiles.count == manifest.files.count)
    for file in manifest.files {
      let entry = seedFiles[file.path]
      #expect(entry != nil, "seed missing \(file.path)")
      #expect(entry?.0 == file.sizeBytes, "size drift for \(file.path)")
      #expect(entry?.1 == file.sha256, "sha drift for \(file.path)")
    }
    #expect(seed["revision"] as? String == manifest.identity.revision)
  }
}

// MARK: - Flags (D5)

@Suite struct DeliveryFlagsTests {
  private func defaults() -> UserDefaults {
    let suite = "test.modelDelivery.\(UUID().uuidString)"
    let d = TestDefaults.suite(suite)!
    d.removePersistentDomain(forName: suite)
    return d
  }

  /// Key-spelling constants test (grounded r1 revision 9): the exact strings
  /// support will type into `defaults write`.
  @Test func flagKeySpellings() {
    #expect(DeliveryFlags.key("enabled", family: .parakeet) == "modelDelivery.parakeet.enabled")
    #expect(
      DeliveryFlags.key("sourceOrder", family: .parakeet) == "modelDelivery.parakeet.sourceOrder")
    #expect(
      DeliveryFlags.key("forceRevalidate", family: .parakeet)
        == "modelDelivery.parakeet.forceRevalidate")
    #expect(DeliveryFlags.key("mirrorDisabled", family: nil) == "modelDelivery.mirrorDisabled")
    #expect(DeliveryFlags.key("backupDisabled", family: nil) == "modelDelivery.backupDisabled")
  }

  @Test func defaultSnapshotHasNoOverrides() {
    let flags = DeliveryFlags.snapshot(family: .parakeet, defaults: defaults())
    #expect(flags.familyEnabled)
    #expect(flags.activeOverrides.isEmpty)
  }

  @Test func sourceOrderOverrideReordersAndRestricts() throws {
    let manifest = try ManifestFixture.manifest(files: ManifestFixture.smallFiles)
    let d = defaults()
    d.set("backup,our_copy", forKey: "modelDelivery.parakeet.sourceOrder")
    var flags = DeliveryFlags.snapshot(family: .parakeet, defaults: d)
    #expect(flags.orderedSources(from: manifest).map(\.id) == ["backup", "our_copy"])

    d.set("backup", forKey: "modelDelivery.parakeet.sourceOrder")
    flags = DeliveryFlags.snapshot(family: .parakeet, defaults: d)
    #expect(flags.orderedSources(from: manifest).map(\.id) == ["backup"])

    // Adversarial (matcher-set rule): garbage never empties the list.
    d.set("nonsense,alsobad", forKey: "modelDelivery.parakeet.sourceOrder")
    flags = DeliveryFlags.snapshot(family: .parakeet, defaults: d)
    #expect(flags.orderedSources(from: manifest).map(\.id) == ["our_copy", "backup"])
  }

  /// #1671: `orderedSources` indexed sources with a trapping
  /// `Dictionary(uniqueKeysWithValues:)`. A manifest with a duplicate source
  /// id must degrade (first-wins), not crash the app.
  @Test func duplicateSourceIDDoesNotCrashAndFirstWins() throws {
    let manifest = try ManifestFixture.manifest(
      files: ManifestFixture.smallFiles)
    let duplicated = DeliveryManifest(
      schemaVersion: manifest.schemaVersion,
      identity: manifest.identity,
      files: manifest.files,
      optionalFiles: manifest.optionalFiles,
      totalBytes: manifest.totalBytes,
      sources: [
        DeliveryManifest.Source(
          id: "our_copy", baseURL: try #require(URL(string: "https://first.invalid.example/"))),
        DeliveryManifest.Source(
          id: "our_copy", baseURL: try #require(URL(string: "https://second.invalid.example/"))),
        manifest.sources[1],
      ],
      admission: manifest.admission,
      runtimeIdentityDigest: manifest.runtimeIdentityDigest,
      checkerContract: manifest.checkerContract,
      manifestDigest: manifest.manifestDigest)
    let d = defaults()
    d.set("our_copy,backup", forKey: "modelDelivery.parakeet.sourceOrder")
    let flags = DeliveryFlags.snapshot(family: .parakeet, defaults: d)
    let ordered = flags.orderedSources(from: duplicated)
    #expect(ordered.map(\.id) == ["our_copy", "backup"])
    #expect(
      ordered.first(where: { $0.id == "our_copy" })?.baseURL.absoluteString
        == "https://first.invalid.example/")
  }

  @Test func mirrorAndBackupKillSwitches() throws {
    let manifest = try ManifestFixture.manifest(files: ManifestFixture.smallFiles)
    let d = defaults()
    d.set(true, forKey: "modelDelivery.mirrorDisabled")
    var flags = DeliveryFlags.snapshot(family: .parakeet, defaults: d)
    #expect(flags.orderedSources(from: manifest).map(\.id) == ["backup"])
    #expect(flags.activeOverrides.map(\.flag) == ["mirrorDisabled"])

    // Both kill switches on would brick delivery — fall back to manifest
    // order (support flags must not be able to zero the source list).
    d.set(true, forKey: "modelDelivery.backupDisabled")
    flags = DeliveryFlags.snapshot(family: .parakeet, defaults: d)
    #expect(flags.orderedSources(from: manifest).map(\.id) == ["our_copy", "backup"])
  }
}

/// The FOURTH family (#2649): S1-mini, a third-party ASR-output normalizer
/// served by the same bundled llama-server as EG-1 and offered beside it in
/// the polish picker.
///
/// Nothing loads this manifest yet — the runtime, the prompt and the picker
/// row arrive in later chunks. It is registered and provable now so those
/// chunks build on a pinned, digest-locked artifact rather than authoring one
/// under deadline, exactly as the WhisperKit Preview manifest was.
///
/// Two sources here, unlike the retired WhisperKit manifest's single pinned source: the naming term
/// in the S1-mini licence restricts what we must CALL the model, not whether we
/// may re-host its bytes, so the mirror-first invariant applies unchanged and
/// `our_copy` leads.
@Suite("S1-mini shipped manifest (#2649)", .tags(.driftGuard))
struct S1MiniShippedManifestTests {
  static var shippedManifestURL: URL {
    ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/s1-delivery-manifest.json")
  }

  /// The committed golden digest: the Python authoring validator and the Swift
  /// loader must both reproduce it, or a valid manifest is rejected on every
  /// launch.
  static let goldenDigest = "f93dde3ffd3f87ec51c4b05b987d3520b06bbb9d53d62fcab876a01cb307a683"

  /// The byte constants were MEASURED, not transcribed: the file was hashed
  /// locally with `shasum -a 256` and the same value read back independently
  /// from the Hugging Face API's LFS oid for the pinned revision, which is the
  /// SHA-256 of the object. Both agree.
  ///
  /// A digest alone would lock whatever was authored, INCLUDING the wrong
  /// artifact — an internally consistent manifest for the f16 build (three
  /// times the size) would pass a digest-only test. These assertions are what
  /// make the digest mean "the model we chose".
  @Test func s1ManifestLoadsAndMatchesGoldenDigest() throws {
    let data = try Data(contentsOf: Self.shippedManifestURL)
    let manifest = try DeliveryManifest.load(from: data)
    #expect(manifest.manifestDigest == Self.goldenDigest)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == Self.goldenDigest)

    #expect(manifest.identity.family == .s1Mini)
    #expect(manifest.identity.name == "s1-mini")
    #expect(manifest.identity.variant == "q4km")
    #expect(manifest.identity.runtimeABI == "llamacpp-eg1-v1")
    #expect(manifest.files.count == 1, "one object, deliberately unsharded at 462 MB")
    #expect(manifest.totalBytes == 484_219_808)
    #expect(manifest.optionalFiles.isEmpty)

    let file = try #require(manifest.files.first)
    #expect(file.path == "s1-mini-q4_k_m.gguf")
    // The FETCH name and the INSTALL name differ on purpose: upstream ships a
    // quantisation-tagged filename, and on disk the artifact is versioned so a
    // pin bump is an atomic swap rather than an in-place rewrite. Component
    // promotion moves `staging/component -> install/component`, so `component`
    // tracks the INSTALL name; naming it after the fetch file is the mistake
    // this asserts against.
    #expect(file.resolvedInstallPath == "s1-mini-1.0.gguf")
    #expect(file.component == file.resolvedInstallPath)
    #expect(
      file.sha256 == "3b41ebe2502cbd03e811d5d16b022f5ab551eda58d62597d152f89535003c634")
    // The quantisation is load-bearing, not incidental: the f16 build at the
    // same revision is 1,509,347,232 bytes and would be a different product
    // decision. Asserting the size pins which one we ship.
    #expect(file.sizeBytes == 484_219_808)
  }

  /// The backup source is pinned to an immutable commit. Our own mirror leads,
  /// so a moved upstream ref could not change the bytes a user actually gets —
  /// but it could change what the FALLBACK serves, silently, on exactly the
  /// occasions the mirror is unreachable and nobody is watching.
  @Test func s1BackupSourceIsPinnedToAnImmutableCommitNotABranch() throws {
    let manifest = try DeliveryManifest.load(from: Data(contentsOf: Self.shippedManifestURL))
    #expect(manifest.sources.count == 2)
    #expect(manifest.sources.first?.id == "our_copy", "mirror-first invariant, contract §7")

    let revision = manifest.identity.revision
    #expect(revision.count == 40, "revision must be a full commit SHA, never a short ref or tag")
    #expect(revision.allSatisfy { $0.isHexDigit })
    #expect(revision == "34add00a48a2e5d24e5a4ee5405a99620a3a240c")
    #expect(manifest.sources.map(\.id) == ["our_copy", "backup"])

    let backup = try #require(manifest.sources.last?.baseURL.absoluteString)
    #expect(backup.hasPrefix("https://huggingface.co/superwhisper/s1-mini-GGUF/resolve/"))
    #expect(!backup.contains("/resolve/main/"), "a branch ref would let the bytes change")
    #expect(backup.contains(revision), "the fetch URL must pin the SAME commit the identity names")
    #expect(!backup.contains("@") && !backup.contains("token"))

    // Our own mirror is revision-scoped too, so a future pin bump is a NEW
    // object rather than an in-place replacement of the one users already
    // verified against a now-stale hash.
    let mirror = try #require(manifest.sources.first?.baseURL.absoluteString)
    #expect(mirror.contains(revision))
  }

  /// The two manifests name the same on-disk artifact through two different
  /// fields, in two different files, and nothing links them. `EGOneManifest`
  /// derives `artifactFileName` from `modelName`-`version`; the delivery
  /// manifest declares `installPath` and `entrypointFile`. If they disagree
  /// the download succeeds and the server is launched against a path that does
  /// not exist.
  @Test func theRuntimeAndDeliveryManifestsAgreeOnTheArtifactFilename() throws {
    let manifest = try DeliveryManifest.load(from: Data(contentsOf: Self.shippedManifestURL))
    let installPath = try #require(manifest.files.first).resolvedInstallPath

    let runtimeURL = ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/s1-manifest.json")
    let runtime = try JSONDecoder().decode(
      EGOneManifest.self, from: try Data(contentsOf: runtimeURL))

    // Exercise the SHIPPING accessor rather than restating its formula here.
    // Rebuilding the name from `modelName` and `version` would agree with a
    // broken `artifactFileName` and pass. Decoding does not call
    // `activationBlockers()`, so this type's EG-1-only model-name guard is not
    // in the way until a later chunk parameterises it.
    #expect(installPath == runtime.artifactFileName)
    #expect(manifest.admission.entrypointFile == installPath)
    #expect(runtime.modelName == manifest.identity.name)
  }

  /// The licence's ADDITIONAL TERM requires the exact string "S1-mini" by
  /// "Superwhisper" wherever the model is identified, so the text must ship
  /// with the app rather than only be linked. A link is not a copy, and a
  /// bundled resource that is not declared in `Project.swift` ships in no
  /// build — nothing globs `Resources/`.
  @Test func theLicenceAndNoticeShipAsDeclaredResources() throws {
    let root = ParakeetShippedManifestTests.repoRoot
    for leaf in ["S1-MINI-LICENSE.txt", "S1-MINI-NOTICE.txt"] {
      let url = root.appendingPathComponent("Sources/EnviousWispr/Resources/\(leaf)")
      let text = try String(contentsOf: url, encoding: .utf8)
      #expect(text.contains("Superwhisper"), "\(leaf) is not the S1-mini text")
    }
    let notice = try String(
      contentsOf: root.appendingPathComponent("Sources/EnviousWispr/Resources/S1-MINI-NOTICE.txt"),
      encoding: .utf8)
    #expect(
      notice.contains("\"S1-mini\" by \"Superwhisper\""),
      "the naming term is the clause every user-facing label is bound by")

    let project = try String(
      contentsOf: root.appendingPathComponent("Project.swift"), encoding: .utf8)
    // Match a DECLARATION LINE, not any substring. `contains` would be
    // satisfied by a comment that merely mentions the path, so deleting the
    // real entry could leave this green.
    let declarations = Set(
      project.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
    for leaf in [
      "s1-manifest.json", "s1-delivery-manifest.json", "S1-MINI-LICENSE.txt",
      "S1-MINI-NOTICE.txt",
    ] {
      #expect(
        declarations.contains("\"Sources/EnviousWispr/Resources/\(leaf)\","),
        "\(leaf) must be listed in the app target's resources or it ships in no build")
    }
  }

}

/// #3242: the word check (Kev on MLX). Loading the bundled manifest through the real loader is the
/// check that matters: its structural rules (each file's component is its own install root, the
/// entrypoint is listed) run at launch, and a manifest that fails them silently disables the check
/// for every engine that needs it. The first build shipped exactly that ("component model !=
/// install root"), caught only by a live run.
@Suite(.tags(.driftGuard)) struct WordCheckManifestTests {
  static var manifestURL: URL {
    ParakeetShippedManifestTests.repoRoot.appendingPathComponent(
      "Sources/EnviousWispr/Resources/word-check-delivery-manifest.json")
  }

  @Test func wordCheckManifestLoadsWithItsIdentityAndHostedSource() throws {
    let data = try Data(contentsOf: Self.manifestURL)
    let manifest = try DeliveryManifest.load(from: data)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == manifest.manifestDigest)
    #expect(manifest.identity.family == .wordCheck)
    #expect(manifest.identity.name == "kev-wc")
    #expect(manifest.identity.revision == "kev-wc-2-bf2af137")
    #expect(manifest.identity.variant == "mlx-q5-embed-q4")
    #expect(manifest.identity.runtimeABI == "mlx-kev-v1")
    #expect(manifest.checkerContract == nil)
    #expect(manifest.files.count == 10)
    #expect(manifest.totalBytes == 501_240_383)
    #expect(
      manifest.sources.map(\.baseURL.absoluteString) == [
        "https://models.enviouswispr.com/kev/kev-wc-2-bf2af137/"
      ])
    // The runtime reads these by name; a manifest that drops one admits a folder the loader refuses.
    let names = Set(manifest.files.map(\.path))
    for required in [
      "config.json", "head.safetensors", "kev-contract.json", "model.safetensors.index.json",
      "tokenizer.json", "tokenizer_config.json", "LICENSE", "NOTICE",
    ] {
      #expect(names.contains(required), "word check manifest is missing \(required)")
    }
  }
}

/// #4443: EG-M meeting summary model manifest (base shards + LoRA + Apache-2.0 LICENSE.txt).
@Suite(.tags(.driftGuard)) struct EGMManifestTests {
  @Test func egmManifestLoadsWithExpectedIdentitySizeAndAppTargetResource() throws {
    let root = ParakeetShippedManifestTests.repoRoot
    let data = try Data(
      contentsOf: root.appendingPathComponent(
        "Sources/EnviousWispr/Resources/egm-delivery-manifest.json"))
    let manifest = try DeliveryManifest.load(from: data)
    #expect(try DeliveryManifest.canonicalDigest(of: data) == manifest.manifestDigest)
    #expect(manifest.identity.family == .egM)
    #expect(manifest.identity.name == "eg-m")
    #expect(manifest.files.count == 26)
    #expect(manifest.totalBytes == 6_506_932_110)
    let names = Set(manifest.files.map(\.path))
    #expect(names.contains("egm-base-00001-of-00024.gguf"))
    #expect(names.contains("egm-12b-biz-dpo-v2-lora.gguf"))
    #expect(names.contains("LICENSE.txt"))

    let project = try String(
      contentsOf: root.appendingPathComponent("Project.swift"), encoding: .utf8)
    let declarations = Set(
      project.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
    #expect(
      declarations.contains("\"Sources/EnviousWispr/Resources/egm-delivery-manifest.json\","),
      "egm-delivery-manifest.json must be listed in Project.swift resources")
  }
}
