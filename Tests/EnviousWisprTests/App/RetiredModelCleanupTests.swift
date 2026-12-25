import EnviousWisprAppKitTestSupport
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5673 plan §3.9, against temporary folders only.
/// When one of these fails, the user keeps an old model's dead files on disk, or loses files
/// that another model or app still needs.
@Suite("Retired model cleanup (#5673 §3.9)", .tags(.productOutcome))
struct RetiredModelCleanupTests {

  private actor Log {
    var lines: [String] = []
    func add(_ line: String) { lines.append(line) }
  }

  private struct Rig {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-5673-cleanup-\(UUID().uuidString)", isDirectory: true)
    var data: URL { root.appendingPathComponent("Support/EnviousWispr", isDirectory: true) }
    /// The second folder that `StorageRoot` can choose.
    var home: URL { root.appendingPathComponent("Home/EnviousWispr", isDirectory: true) }
    var caches: URL { root.appendingPathComponent("Caches", isDirectory: true) }
    let log = Log()

    static let oldItems = [
      "Support/EnviousWispr/ModelDelivery/edit_judge-xenc-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/edit_judge-xenc-r2/part.bin",
      "Support/EnviousWispr/Models/edit-judge/weight.bin",
      "Caches/EnviousWispr/EditJudge/abi/model.bin",
      "Support/EnviousWispr/ModelDelivery/word_check-old-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/word_check-old-r2/part.bin",
      "Support/EnviousWispr/Models/word-check/model.safetensors",
      "Support/EnviousWispr/ModelDelivery/eg_one_checker-eg1c-v3-mlx-f32.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/eg_one_checker-eg1c-v4-mlx-f32/part.bin",
      "Support/EnviousWispr/Models/eg-1-checker/adapters.safetensors",
      "Support/EnviousWispr/ModelDelivery/eg_one_mini_checker-eg1c-mini-v1-mlx-f32.admission.json",
      "Support/EnviousWispr/Models/eg-1-mini-checker/adapters.safetensors",
      "Support/EnviousWispr/ModelDelivery/eg_one_micro_checker-eg1c-micro-v1-mlx-f32.admission.json",
      "Support/EnviousWispr/Models/eg-1-micro-checker/adapters.safetensors",
      "Support/EnviousWispr/ModelDelivery/s1_mini_checker-s1c-v1-f16.admission.json",
      "Support/EnviousWispr/Models/s1-mini-checker/s1c.gguf",
      "Home/EnviousWispr/Models/word-check/model.safetensors",
    ]

    /// What must be gone once the old items are cleaned.
    static let removed = [
      "Support/EnviousWispr/ModelDelivery/edit_judge-xenc-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/edit_judge-xenc-r2",
      "Support/EnviousWispr/Models/edit-judge",
      "Caches/EnviousWispr/EditJudge",
      "Support/EnviousWispr/ModelDelivery/word_check-old-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/word_check-old-r2",
      "Support/EnviousWispr/Models/word-check",
      "Support/EnviousWispr/ModelDelivery/eg_one_checker-eg1c-v3-mlx-f32.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/eg_one_checker-eg1c-v4-mlx-f32",
      "Support/EnviousWispr/Models/eg-1-checker",
      "Support/EnviousWispr/ModelDelivery/eg_one_mini_checker-eg1c-mini-v1-mlx-f32.admission.json",
      "Support/EnviousWispr/Models/eg-1-mini-checker",
      "Support/EnviousWispr/ModelDelivery/eg_one_micro_checker-eg1c-micro-v1-mlx-f32.admission.json",
      "Support/EnviousWispr/Models/eg-1-micro-checker",
      "Support/EnviousWispr/ModelDelivery/s1_mini_checker-s1c-v1-f16.admission.json",
      "Support/EnviousWispr/Models/s1-mini-checker",
      "Home/EnviousWispr/Models/word-check",
    ]

    static let neighbours = [
      "Support/EnviousWispr/ModelDelivery/eg_one-eg-1-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/eg_one_mini-eg-1-mini-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/eg_one_micro-eg-1-micro-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/s1_mini-s1-mini-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/speaker_live-model-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/edit_judge-xenc-r1.legacy-migration.json",
      "Support/EnviousWispr/ModelDelivery/staging/eg_one-eg-1-r2/part.bin",
      "Support/EnviousWispr/Models/eg-1-mini/weight.bin",
      "Support/EnviousWispr/Models/eg-1-micro/weight.bin",
      "Support/EnviousWispr/Models/s1-mini/weight.bin",
      "Support/EnviousWispr/Models/edit-judge-next/weight.bin",
      "Support/EnviousWispr/Models/eg-1/weight.bin",
      "Caches/EnviousWispr/Other/file.bin",
      "Caches/EditJudge/file.bin",
    ]

    func make(_ relative: [String]) throws {
      for path in relative {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: url)
      }
    }

    func link(_ relative: String, to target: URL) throws {
      let url = root.appendingPathComponent(relative)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
    }

    /// Does not follow a link, so a spared link is seen as present.
    func exists(_ relative: String) -> Bool {
      let path = root.appendingPathComponent(relative).path
      return (try? FileManager.default.attributesOfItem(atPath: path)) != nil
    }

    func cleanup(
      bundleIdentifier: String? = AppBundleIdentity.production,
      environment: [String: String] = [:],
      failing: Set<String> = []
    ) -> RetiredModelCleanup {
      RetiredModelCleanup(
        dataDirectories: [data, home],
        cachesDirectory: caches,
        bundleIdentifier: bundleIdentifier,
        environment: environment,
        removeItem: { url in
          if failing.contains(url.lastPathComponent) { throw CocoaError(.fileWriteNoPermission) }
          try FileManager.default.removeItem(at: url)
        },
        log: { [log] in await log.add($0) })
    }
  }

  @Test("deletes the old models' files and spares every name next to them")
  func deletesOldFilesOnly() async throws {
    let rig = Rig()
    try rig.make(Rig.oldItems + Rig.neighbours)

    await rig.cleanup().runAtLaunch()

    for path in Rig.removed { #expect(!rig.exists(path), "\(path)") }
    for path in Rig.neighbours { #expect(rig.exists(path), "\(path)") }
    #expect(rig.exists("Support/EnviousWispr/ModelDelivery/staging"))
    #expect(rig.exists("Support/EnviousWispr/Models"))
    #expect(await rig.log.lines.isEmpty)
  }

  @Test("spares a symbolic link and what it points at")
  func sparesLinks() async throws {
    let rig = Rig()
    try rig.make(["Outside/folder/keep.bin", "Outside/marker.json"])
    let folder = rig.root.appendingPathComponent("Outside/folder", isDirectory: true)
    let marker = rig.root.appendingPathComponent("Outside/marker.json")
    let links = [
      "Support/EnviousWispr/ModelDelivery/edit_judge-xenc-r1.admission.json",
      "Support/EnviousWispr/ModelDelivery/staging/edit_judge-xenc-r2",
      "Support/EnviousWispr/Models/edit-judge",
      "Caches/EnviousWispr/EditJudge",
    ]
    try rig.link(links[0], to: marker)
    for path in links.dropFirst() { try rig.link(path, to: folder) }

    await rig.cleanup().runAtLaunch()

    for path in links { #expect(rig.exists(path), "\(path)") }
    #expect(rig.exists("Outside/folder/keep.bin"))
    #expect(rig.exists("Outside/marker.json"))
  }

  @Test("deletes nothing through a parent folder that is a link")
  func sparesContentBehindLinkedParent() async throws {
    let rig = Rig()
    try rig.make(["Outside/edit-judge/keep.bin"])
    try rig.link(
      "Support/EnviousWispr/Models",
      to: rig.root.appendingPathComponent("Outside", isDirectory: true))

    await rig.cleanup().runAtLaunch()

    #expect(rig.exists("Outside/edit-judge/keep.bin"))
  }

  @Test("one item that cannot be deleted does not stop the others, and the next run finishes")
  func failureDoesNotStopTheRun() async throws {
    let rig = Rig()
    try rig.make(Rig.oldItems)

    await rig.cleanup(failing: ["edit-judge"]).runAtLaunch()

    #expect(rig.exists("Support/EnviousWispr/Models/edit-judge/weight.bin"))
    for path in Rig.removed where !path.hasSuffix("Models/edit-judge") {
      #expect(!rig.exists(path), "\(path)")
    }
    #expect(await rig.log.lines == ["Retired model cleanup: could not delete edit-judge"])

    await rig.cleanup().runAtLaunch()

    for path in Rig.removed { #expect(!rig.exists(path), "\(path)") }
  }

  @Test("the development app deletes only when the variable is 1")
  func developmentAppNeedsTheVariable() async throws {
    let rig = Rig()
    try rig.make(Rig.oldItems)

    await rig.cleanup(bundleIdentifier: AppBundleIdentity.development).runAtLaunch()

    for path in Rig.removed { #expect(rig.exists(path), "\(path)") }

    await rig.cleanup(
      bundleIdentifier: AppBundleIdentity.development,
      environment: [RetiredModelCleanup.overrideVariable: "1"]
    ).runAtLaunch()

    for path in Rig.removed { #expect(!rig.exists(path), "\(path)") }
  }

  @Test("an unknown or missing bundle identifier never deletes")
  func unknownAppNeverRuns() {
    let on = [RetiredModelCleanup.overrideVariable: "1"]
    #expect(!RetiredModelCleanup.shouldRun(bundleIdentifier: nil, environment: on))
    #expect(!RetiredModelCleanup.shouldRun(bundleIdentifier: "com.example.app", environment: on))
    #expect(
      RetiredModelCleanup.shouldRun(
        bundleIdentifier: AppBundleIdentity.production, environment: [:]))
  }
}
