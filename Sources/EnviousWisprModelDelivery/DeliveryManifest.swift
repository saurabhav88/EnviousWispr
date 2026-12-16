import CryptoKit
import Foundation

/// Schema-v1 delivery manifest (contract §4, D2 §2): the exhaustive, closed
/// list of files one `ModelIdentity` needs, with per-file SHA-256 + size,
/// ordered sources, and admission rules. Bundled in the signed app — the
/// trust root (contract §4a): source ORDER is runtime-overridable (D5 flags);
/// expected hashes/sizes are immutable outside a trusted app update.
///
/// No listing call exists in the protocol at all (invariant 4): the fetcher
/// downloads exactly `sources[i].baseURL + files[j].path`.
public struct DeliveryManifest: Codable, Sendable, Equatable {
  public struct File: Codable, Sendable, Equatable {
    /// The FETCH locator (transport detail): appended to a `Source.baseURL` to
    /// build the download URL. NEVER trusted; the sha256 is (contract §4b).
    public let path: String
    public let sizeBytes: Int64
    public let sha256: String
    /// The repair/atomicity unit this file belongs to (a `.mlmodelc` dir name
    /// or the loose file itself) — the grain validation deletes and re-fetches
    /// at (D2 §2, parked-validator precedent). MUST equal the top path segment
    /// of `resolvedInstallPath` (validated below) so component-grain promotion
    /// lands on the right on-disk file.
    public let component: String
    /// The local RUNTIME install/adoption path (contract §4b, schema v1.1
    /// additive). When present it decouples the on-disk file name from the
    /// server object name (the #1363 EG-1 case: fetch `eg-1-v1-q5km.gguf`,
    /// install `eg-1-v1.gguf`). ABSENT ⇒ defaults to `path`, so every v1
    /// manifest is byte-identical and its digest is unchanged.
    public let installPath: String?
    /// Contract §4d (v1.5, #3546), optional and additive: the ordered TRANSPORT
    /// objects a parts-serving source delivers instead of the whole file, so
    /// an object over the edge-cache ceiling can still be served cached. The
    /// whole-file `path`/`sizeBytes`/`sha256` above stay the install identity;
    /// parts never reach the install directory. ABSENT ⇒ fetched whole from
    /// every source, and existing manifests and digests are unchanged.
    public let parts: [Part]?

    /// The single authority for every LOCAL operation (staging, marker,
    /// validation, admission, promotion, orphan roots, removal, runtime load).
    /// Fetch is the ONLY thing that uses `path` directly.
    public var resolvedInstallPath: String { installPath ?? path }
  }

  /// One transport object of a `File` (contract §4d). `path` is a fetch
  /// locator like `File.path`: never trusted; the sha256 is.
  public struct Part: Codable, Sendable, Equatable {
    public let path: String
    public let sizeBytes: Int64
    public let sha256: String
  }

  public struct Source: Codable, Sendable, Equatable {
    public let id: String
    public let baseURL: URL
    /// Contract §4d (v1.5, #3546), optional and additive: true when this
    /// source delivers a file's declared `parts`; ABSENT ⇒ false, so the
    /// source delivers every file whole, as before.
    public let servesParts: Bool?

    init(id: String, baseURL: URL, servesParts: Bool? = nil) {
      self.id = id
      self.baseURL = baseURL
      self.servesParts = servesParts
    }

    /// Whether this source delivers `file` as its parts rather than whole.
    func deliversParts(of file: File) -> Bool {
      servesParts == true && file.parts != nil
    }
  }

  public struct Admission: Codable, Sendable, Equatable {
    public let layout: String
    public let installLocation: String
    /// STRING in the schema, deliberately: JSON floats canonicalize
    /// differently across serializers (Python json.dumps "2.2" vs
    /// JSONSerialization "2.2000000000000002"), which would break the
    /// cross-implementation manifestDigest — the golden fixture test caught
    /// exactly this. Integers and strings are canonicalization-safe.
    public let diskHeadroomFactor: String
    public let evictPreviousRevisions: Bool
    /// Schema v1.2, additive (#1417): names the ONE `File.resolvedInstallPath`
    /// the runtime boots/loads from when a manifest lists multiple files (a
    /// `componentSet` layout with several shards, e.g. EG-1's split GGUF).
    /// ABSENT ⇒ every existing manifest (single-file, or Parakeet's
    /// componentSet with no single "the" entrypoint) is byte-identical and
    /// its digest unchanged.
    public let entrypointFile: String?

    public var headroomFactor: Double { Double(diskHeadroomFactor) ?? 2.2 }
  }

  public let schemaVersion: Int
  public let identity: ModelIdentity
  public let files: [File]
  public let optionalFiles: [File]
  public let totalBytes: Int64
  public let sources: [Source]
  public let admission: Admission
  /// Schema v1.4 (#996 phase D), optional and additive: the RUNTIME identity
  /// the delivered bytes will present once loaded (for the correction judge,
  /// `CoreMLCorrectionJudge.classifierIdentityDigest` over its package,
  /// tokenizer and decision-config digests), so a qualification can be
  /// checked against the exact bytes BEFORE they are fetched. Inside the
  /// signed manifest digest like every other field. Absent for families whose
  /// runtime binds no such identity (Parakeet, EG-1, S1).
  public let runtimeIdentityDigest: String?
  /// #3105: signed-app, digest-covered checker qualification and exact-base pin.
  /// Required for the checker family; absent for every other model.
  public let checkerContract: LearnedWordCheckerContract?
  public let manifestDigest: String

  /// The only supported schema version. A manifest with any other version is
  /// REFUSED (fail closed — forward tolerance covers additive fields, never
  /// unknown versions; D2 §2.2).
  public static let supportedSchemaVersion = 1

  public enum ManifestError: Error, Equatable {
    case resourceMissing(String)
    case unsupportedSchemaVersion(Int)
    case digestMismatch(declared: String, computed: String)
    case structurallyInvalid(String)
  }

  /// Loads and VALIDATES a bundled manifest: decode, schema-version gate,
  /// structural checks, and canonical-digest recompute. Any failure throws —
  /// callers map to `unknown`/`manifest_invalid` (plan §14 Q1); the bundled
  /// resource is release-asserted by a unit test so this is a can't-happen
  /// guard, not a runtime feature.
  public static func loadBundled(resource: String, bundle: Bundle = .main) throws
    -> DeliveryManifest
  {
    guard let url = bundle.url(forResource: resource, withExtension: "json") else {
      throw ManifestError.resourceMissing(resource)
    }
    let data = try Data(contentsOf: url)
    return try load(from: data)
  }

  /// The free bytes a first download asks for, the controller's preflight with nothing staged: a
  /// file delivered in parts holds its parts and the joined file at once (`stagedAccounting`).
  public var freshDownloadRequiredBytes: Int64 {
    let peak = files.reduce(Int64(0)) { sum, file in
      let inParts = file.parts != nil && sources.contains { $0.deliversParts(of: file) }
      return sum + (inParts ? file.sizeBytes * 2 : file.sizeBytes)
    }
    return Int64(Double(peak) * admission.headroomFactor)
  }

  public static func load(from data: Data) throws -> DeliveryManifest {
    let manifest = try JSONDecoder().decode(DeliveryManifest.self, from: data)
    guard manifest.schemaVersion == supportedSchemaVersion else {
      throw ManifestError.unsupportedSchemaVersion(manifest.schemaVersion)
    }
    try manifest.validateStructure()
    let computed = try Self.canonicalDigest(of: data)
    guard computed == manifest.manifestDigest else {
      throw ManifestError.digestMismatch(declared: manifest.manifestDigest, computed: computed)
    }
    return manifest
  }

  /// The file a checker contract pins, when the manifest's files are exactly the set its
  /// format is made of. nil for a format this app does not load and for any other set of
  /// files: one file for `gguf-lora`; for `mlx-lora` the weights and the settings file, both
  /// by the names the loader reads, and nothing else.
  private static func checkerWeightsFile(in files: [File], format: String) -> File? {
    switch format {
    case LearnedWordCheckerContract.ggufLoRAFormat:
      return files.count == 1 ? files.first : nil
    case LearnedWordCheckerContract.mlxLoRAFormat:
      let weights = LearnedWordCheckerContract.mlxWeightsFileName
      let settings = LearnedWordCheckerContract.mlxSettingsFileName
      guard files.count == 2, Set(files.map(\.resolvedInstallPath)) == [weights, settings],
        files.allSatisfy({ $0.sizeBytes > 0 })
      else { return nil }
      return files.first { $0.resolvedInstallPath == weights }
    default:
      return nil
    }
  }

  private func validateStructure() throws {
    guard !files.isEmpty else { throw ManifestError.structurallyInvalid("files[] empty") }
    if identity.family.checkerBaseFamily != nil {
      guard let checkerContract, checkerContract.version == 1,
        let file = Self.checkerWeightsFile(in: files, format: checkerContract.format),
        checkerContract.adapterFileName == file.resolvedInstallPath,
        checkerContract.adapterSizeBytes == file.sizeBytes,
        checkerContract.adapterSHA256 == file.sha256,
        // The signed contract, not this parser, names the threshold a checker
        // revision is qualified at, so a new threshold is a manifest change.
        // The parser only refuses values no checker can mean.
        let threshold = Double(checkerContract.qualifiedThreshold), threshold.isFinite,
        threshold > 0, threshold <= 1,
        checkerContract.adapterSizeBytes > 0,
        !checkerContract.base.revision.isEmpty,
        !checkerContract.base.variant.isEmpty,
        !checkerContract.base.promptTemplateID.isEmpty,
        checkerContract.base.runtimeABI == identity.runtimeABI,
        !checkerContract.base.shardSHA256.isEmpty,
        checkerContract.base.shardSHA256.allSatisfy({
          $0.count == 64 && $0.allSatisfy({ "0123456789abcdef".contains($0) })
        })
      else { throw ManifestError.structurallyInvalid("invalid learned-word checker contract") }
    } else if checkerContract != nil {
      throw ManifestError.structurallyInvalid("checker contract on non-checker model")
    }
    if let runtimeIdentityDigest {
      // ASCII only: `Character.isHexDigit` also accepts full-width digits, a
      // documented failure class in this repository (round 17).
      let lowercaseHex = Set("0123456789abcdef")
      guard runtimeIdentityDigest.count == 64,
        runtimeIdentityDigest.allSatisfy(lowercaseHex.contains)
      else {
        throw ManifestError.structurallyInvalid(
          "runtimeIdentityDigest is not 64 lowercase ASCII hex characters")
      }
    }
    guard totalBytes == files.reduce(0, { $0 + $1.sizeBytes }) else {
      throw ManifestError.structurallyInvalid("totalBytes != sum(files)")
    }
    // The mirror-first invariant (contract §7): sources[0] is our_copy for every
    // family. #3735 removed the one exception, the retired WhisperKit family's
    // HF-pinned CoreML source. The https-ending-in-slash check below still applies
    // to every source.
    guard let first = sources.first else {
      throw ManifestError.structurallyInvalid("sources[] empty")
    }
    guard first.id == "our_copy" else {
      throw ManifestError.structurallyInvalid("sources[0] must be our_copy")
    }
    var seenInstallPaths = Set<String>()
    for file in files {
      guard file.sha256.count == 64, file.sha256.allSatisfy({ "0123456789abcdef".contains($0) })
      else { throw ManifestError.structurallyInvalid("bad sha256 for \(file.path)") }
      guard !file.path.hasPrefix("/"), !file.path.split(separator: "/").contains("..") else {
        throw ManifestError.structurallyInvalid("unsafe path \(file.path)")
      }
      // Schema v1.1 (contract §4b): the resolved INSTALL path is a local
      // filesystem path — traversal-check it exactly like the fetch path.
      let installPath = file.resolvedInstallPath
      guard !installPath.hasPrefix("/"), !installPath.split(separator: "/").contains("..") else {
        throw ManifestError.structurallyInvalid("unsafe installPath \(installPath)")
      }
      // Two files resolving to the same on-disk name is a corrupt manifest
      // (they would clobber each other) — fail closed.
      guard seenInstallPaths.insert(installPath).inserted else {
        throw ManifestError.structurallyInvalid("duplicate resolved install path \(installPath)")
      }
      guard !file.component.isEmpty else {
        throw ManifestError.structurallyInvalid("missing component for \(file.path)")
      }
      // Component-grain promotion moves `staging/component → install/component`,
      // so the component name MUST be the top segment of the resolved install
      // path (a loose file is its own component root). Making this explicit
      // turns a silent promotion assumption into a fail-closed check (#1363).
      let installRoot =
        installPath.contains("/") ? String(installPath.split(separator: "/")[0]) : installPath
      guard file.component == installRoot else {
        throw ManifestError.structurallyInvalid(
          "component \(file.component) != install root \(installRoot) for \(installPath)")
      }
    }
    try validateParts()
    for source in sources {
      guard source.baseURL.scheme == "https", source.baseURL.absoluteString.hasSuffix("/") else {
        throw ManifestError.structurallyInvalid("source \(source.id) must be https ending in /")
      }
    }
    guard let factor = Double(admission.diskHeadroomFactor), factor >= 1.0 else {
      throw ManifestError.structurallyInvalid("diskHeadroomFactor must parse as a number >= 1.0")
    }
    // #1417: a declared entrypointFile must resolve to a real files[] entry —
    // fail closed at manifest-validation time (authoring/build), never at
    // runtime boot. Duplicate resolvedInstallPath values are already rejected
    // above, so "more than one match" cannot happen here.
    if let entrypointFile = admission.entrypointFile {
      guard files.contains(where: { $0.resolvedInstallPath == entrypointFile }) else {
        throw ManifestError.structurallyInvalid(
          "admission.entrypointFile \(entrypointFile) does not match any files[].resolvedInstallPath"
        )
      }
    }
  }

  /// Contract §4d: every declared `parts` list, on required AND optional
  /// files, is non-empty, ordered as listed, made of positive sizes and
  /// lowercase-hex SHA-256 values at safe locators unique across the
  /// manifest's fetch locators, and sums exactly (overflow-checked) to its
  /// file's size. A malformed declaration throws; it never traps.
  private func validateParts() throws {
    let lowercaseHex = Set("0123456789abcdef")
    let allFiles = files + optionalFiles
    var seenLocators = Set(allFiles.map(\.path))
    for file in allFiles {
      guard let parts = file.parts else { continue }
      guard !parts.isEmpty else {
        throw ManifestError.structurallyInvalid("empty parts for \(file.path)")
      }
      var sum: Int64 = 0
      for part in parts {
        guard part.sizeBytes > 0 else {
          throw ManifestError.structurallyInvalid("non-positive part size \(part.path)")
        }
        guard part.sha256.count == 64, part.sha256.allSatisfy(lowercaseHex.contains) else {
          throw ManifestError.structurallyInvalid("bad part sha256 \(part.path)")
        }
        guard !part.path.isEmpty, !part.path.hasPrefix("/"),
          !part.path.split(separator: "/").contains("..")
        else { throw ManifestError.structurallyInvalid("unsafe part path \(part.path)") }
        guard seenLocators.insert(part.path).inserted else {
          throw ManifestError.structurallyInvalid("duplicate part locator \(part.path)")
        }
        let (next, overflow) = sum.addingReportingOverflow(part.sizeBytes)
        guard !overflow else {
          throw ManifestError.structurallyInvalid("part sizes overflow for \(file.path)")
        }
        sum = next
      }
      guard sum == file.sizeBytes else {
        throw ManifestError.structurallyInvalid("parts sum \(sum) != sizeBytes for \(file.path)")
      }
    }
  }

  /// Canonical digest per D2 §2: SHA-256 over the canonical JSON (sorted keys,
  /// no insignificant whitespace) of the manifest EXCLUDING `manifestDigest`.
  ///
  /// This Swift implementation is the canonical digest authority (there is no
  /// `scripts/validate-delivery-manifest.py` — that tool was never built; the
  /// golden-fixture test locks the digest instead). Canonicalization
  /// re-serializes the raw JSON object (not this Codable struct) so unknown
  /// ADDITIVE fields (e.g. schema-v1.1 `installPath`) still participate in the
  /// digest exactly as the authoring tool computed it.
  static func canonicalDigest(of rawJSON: Data) throws -> String {
    guard var object = try JSONSerialization.jsonObject(with: rawJSON) as? [String: Any] else {
      throw ManifestError.structurallyInvalid("top level is not an object")
    }
    object.removeValue(forKey: "manifestDigest")
    let canonical = try JSONSerialization.data(
      withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
    return SHA256.hash(data: canonical).map { String(format: "%02x", $0) }.joined()
  }

  /// The single owner of "which file does the runtime boot/load from" (#1417):
  /// `admission.entrypointFile` matched to its `resolvedInstallPath` when
  /// present, else `files.first?.resolvedInstallPath` (the pre-existing
  /// single-file behavior, unchanged). `nil` only if `files` is empty, which
  /// cannot happen for a structurally-valid (already-admitted) manifest.
  /// Consumers (e.g. `EGOneDeliveryAdapter.installedArtifactURL`) read this
  /// property rather than re-deriving the fallback rule themselves.
  public var resolvedEntrypointPath: String? {
    if let entrypointFile = admission.entrypointFile,
      let match = files.first(where: { $0.resolvedInstallPath == entrypointFile })
    {
      return match.resolvedInstallPath
    }
    return files.first?.resolvedInstallPath
  }

  /// Files grouped by their repair/atomicity component, in stable path order.
  public var filesByComponent: [(component: String, files: [File])] {
    var order: [String] = []
    var groups: [String: [File]] = [:]
    for file in files {
      if groups[file.component] == nil { order.append(file.component) }
      groups[file.component, default: []].append(file)
    }
    return order.map { ($0, groups[$0]!) }
  }
}
