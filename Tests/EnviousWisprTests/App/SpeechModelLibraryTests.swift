import EnviousWisprCore
import EnviousWisprPipeline
@testable import EnviousWisprServices
import Foundation
import Observation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprModelDelivery
import EnviousWisprAppKitTestSupport

/// #4578: the speech-model owner's Whisper Remove, moved from `WhisperDeliveryWiring` unchanged.
/// When this fails, the user sees Remove leave the model on the Mac, download it again at the
/// next launch, or change the engine they picked.
@MainActor
@Suite(.tags(.productOutcome))
struct SpeechModelLibraryTests {
  private struct Fixture {
    let root: URL
    let library: SpeechModelLibrary
    let wired: WhisperDeliveryWiring.Wired
    let settings: SettingsManager
  }

  private func makeFixture(attach: Bool = true) throws -> Fixture {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4578-library-\(UUID().uuidString)", isDirectory: true)
    let home = ModelDeliveryHome(
      engineMutationScope: .alwaysAllowedForTesting,
      manifestBundle: try #require(
        Bundle(url: RepoRoot.url.appendingPathComponent("Sources/EnviousWispr/Resources"))),
      appSupportOverride: root,
      deliveryFlagDefaults: try #require(TestDefaults.suite("ew-4578-flags-\(UUID().uuidString)")))
    let settings = SettingsManager(
      defaults: try #require(TestDefaults.suite("ew-4578-settings-\(UUID().uuidString)")))
    settings.selectedBackend = .whisper
    settings.meetingTranscriptEngine = .whisper
    let library = SpeechModelLibrary(modelDelivery: home)
    let wired = WhisperDeliveryWiring.make(
      modelDelivery: home, settings: settings, engineMutationScope: .alwaysAllowedForTesting,
      removeModel: SpeechModelLibrary.whisperRemoveAction(library))
    if attach {
      library.attachWhisper(
        .init(setupService: wired.setupService, migration: wired.migration, removal: wired.removal))
    }
    return Fixture(root: root, library: library, wired: wired, settings: settings)
  }

  @Test("Remove records the decline, unloads before deleting, reopens after, and keeps both picks")
  func removeOrderAndOutcome() async throws {
    let f = try makeFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    var steps: [String] = []
    f.wired.removal.unloadForRemoval = {
      steps.append("unload:\(f.wired.migration.state(of: .dictation).map { "\($0)" } ?? "none")")
    }
    f.wired.removal.finishRemoval = { steps.append("finish") }
    f.library.onModelRemoved = { steps.append("removed:\($0)") }

    let notice = await f.library.removeWhisperModel()

    #expect(notice == nil)
    #expect(steps == ["unload:declined", "removed:whisper", "finish"])
    #expect(f.wired.migration.state(of: .dictation) == .declined)
    #expect(f.settings.selectedBackend == .whisper)
    #expect(f.settings.meetingTranscriptEngine == .whisper)
  }

  @Test("Remove pressed in Settings ends with no failure notice and keeps both picks")
  func removeThroughSettingsSucceeds() async throws {
    let f = try makeFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    let service = f.wired.setupService
    service.isDictationInFlight = { false }
    service.isMeetingActive = { false }

    service.removeModel()
    #expect(service.isRemoving)
    // The subject's own signal: `isRemoving` returns to false in the same main-actor turn
    // that publishes the notice.
    let done = BoundedWait.Signal()
    Task { @MainActor in
      while service.isRemoving {
        await withCheckedContinuation { continuation in
          withObservationTracking { _ = service.isRemoving } onChange: { continuation.resume() }
        }
      }
      done.fire()
    }
    try await BoundedWait.until(done)

    #expect(service.removeNotice == nil, "a completed removal must not show a failure")
    #expect(f.wired.migration.state(of: .dictation) == .declined)
    #expect(f.settings.selectedBackend == .whisper)
    #expect(f.settings.meetingTranscriptEngine == .whisper)
  }

  /// #4578 §3.1: an unknown fact is read, never guessed. When this fails, a press in the first
  /// instants after launch is refused as "not downloaded" (or let through) before any read.
  @Test("both facts start unknown and a fresh read settles them; nothing installed reads false")
  func freshReadSettlesUnknown() async throws {
    let f = try makeFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    #expect(f.library.installedSnapshot(.whisper) == nil, "Whisper is still checking")
    #expect(await f.library.freshInstalled(.whisper) == false)
    #expect(f.library.installedSnapshot(.whisper) == false)
    #expect(await f.library.freshInstalled(.parakeet) == false)
    #expect(f.library.installedSnapshot(.parakeet) == false)
    #expect(await f.library.freshInstalledEngines().isEmpty)
  }

  /// #4578 §3.9: the launch value is read from settled answers only. When this fails, the
  /// launch row reports a guessed set of speech models (an unknown read counted as "none").
  @Test("the launch value is omitted while a read is unknown and is the settled set once read")
  func launchInstalledLabel() async throws {
    let f = try makeFixture()
    defer { try? FileManager.default.removeItem(at: f.root) }
    #expect(f.library.installedSnapshot(.parakeet) == nil, "no Parakeet read has settled yet")
    #expect(f.library.launchInstalledLabel() == nil, "unknown is omitted, never none")
    _ = await f.library.freshInstalledEngines()
    #expect(f.library.launchInstalledLabel() == "none", "both reads settled: nothing installed")
  }

  /// Held Parakeet reads, answered by the test in order.
  @MainActor private final class HeldReads {
    private(set) var pending: [CheckedContinuation<Bool, Never>] = []
    var onPark: (() -> Void)?
    func read() async -> Bool {
      await withCheckedContinuation { pending.append($0); onPark?() }
    }
    func answer(_ index: Int, _ value: Bool) { pending[index].resume(returning: value) }
  }

  private func heldLibrary(_ reads: HeldReads) throws -> (SpeechModelLibrary, URL) {
    let (library, _, root) = try heldLibraryAndHome(reads)
    return (library, root)
  }

  private func heldLibraryAndHome(_ reads: HeldReads) throws
    -> (SpeechModelLibrary, ModelDeliveryHome, URL)
  {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4578-held-\(UUID().uuidString)", isDirectory: true)
    let home = ModelDeliveryHome(
      engineMutationScope: .alwaysAllowedForTesting,
      manifestBundle: try #require(
        Bundle(url: RepoRoot.url.appendingPathComponent("Sources/EnviousWispr/Resources"))),
      appSupportOverride: root,
      deliveryFlagDefaults: try #require(TestDefaults.suite("ew-4578-held-\(UUID().uuidString)")))
    return (
      SpeechModelLibrary(modelDelivery: home, readParakeetForTesting: { await reads.read() }),
      home, root
    )
  }

  private func parked(_ reads: HeldReads, count: Int) async throws {
    guard reads.pending.count < count else { return }
    let signal = BoundedWait.Signal()
    reads.onPark = { if reads.pending.count >= count { signal.fire() } }
    try await BoundedWait.until(signal)
    reads.onPark = nil
  }

  /// #4578 §3.1 (C2 r1 P1): a reader that joined a read an invalidation then replaced waits for
  /// the replacement. When this fails, a press during a delivery change reads an installed
  /// engine as missing and shows "not downloaded".
  @Test("overlapping readers across an invalidation all get the newest answer, never false")
  func overlappingReadersGetTheNewestAnswer() async throws {
    let reads = HeldReads()
    let (library, root) = try heldLibrary(reads)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = Task { await library.freshInstalled(.parakeet) }
    try await parked(reads, count: 1)
    library.invalidateParakeet()
    try await parked(reads, count: 2)
    let second = Task { await library.freshInstalled(.parakeet) }
    reads.answer(0, false)  // the superseded read: publishes nothing
    #expect(library.installedSnapshot(.parakeet) == nil)
    reads.answer(1, true)
    #expect(await first.value == true)
    #expect(await second.value == true)
    #expect(library.installedSnapshot(.parakeet) == true)
    #expect(reads.pending.count == 2, "joined, never a competing read")
  }

  /// #4578 (C2 r2 P1): an answer belongs to the delivery facts it was read against. When this
  /// fails, a press right after a download or failure acts on the old answer.
  @Test("a delivery change makes the answer unknown in the same turn; a read across one publishes nothing")
  func answersAreBoundToDeliveryFacts() async throws {
    let reads = HeldReads()
    let (library, home, root) = try heldLibraryAndHome(reads)
    defer { try? FileManager.default.removeItem(at: root) }
    let first = Task { await library.freshInstalled(.parakeet) }
    try await parked(reads, count: 1)
    reads.answer(0, true)
    #expect(await first.value == true)
    #expect(library.installedSnapshot(.parakeet) == true)

    home.applyParakeetStateForTesting(.preparing(validatingExistingCache: false))
    #expect(library.installedSnapshot(.parakeet) == nil, "unknown at once, before any task runs")

    // A read that starts now and sees the facts change before it ends publishes nothing; the
    // waiting reader then reads again for the new facts.
    let second = Task { await library.freshInstalled(.parakeet) }
    try await parked(reads, count: 2)
    home.applyParakeetStateForTesting(.notReady)
    reads.answer(1, true)
    try await parked(reads, count: 3)
    #expect(library.installedSnapshot(.parakeet) == nil)
    reads.answer(2, false)
    #expect(await second.value == false)
    #expect(library.installedSnapshot(.parakeet) == false)
  }

  /// #4578: the one call each job's owner makes. When this fails, a job starts on a missing
  /// engine (and loads or downloads it) or refuses an installed one.
  @Test("admits: a job may start only on an installed engine")
  func admitsFollowsTheFacts() async throws {
    for installed in [true, false] {
      let reads = HeldReads()
      let (library, root) = try heldLibrary(reads)
      defer { try? FileManager.default.removeItem(at: root) }
      let decision = Task { await library.admits(.dictation, requested: .parakeet) }
      try await parked(reads, count: 1)
      reads.answer(0, installed)
      #expect(await decision.value == installed)
    }
  }

  // MARK: - #4578 Parakeet Remove

  private func parakeetLibrary() throws -> (SpeechModelLibrary, ParakeetUpgradeCoordinator, URL) {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4578-premove-\(UUID().uuidString)", isDirectory: true)
    let home = ModelDeliveryHome(
      engineMutationScope: .alwaysAllowedForTesting,
      manifestBundle: try #require(
        Bundle(url: RepoRoot.url.appendingPathComponent("Sources/EnviousWispr/Resources"))),
      appSupportOverride: root,
      deliveryFlagDefaults: try #require(TestDefaults.suite("ew-4578-pr-\(UUID().uuidString)")))
    let upgrade = home.installParakeetUpgrade(
      parakeetSelection: ParakeetSelectionProvider(), isOnboardingComplete: { true })
    return (SpeechModelLibrary(modelDelivery: home), upgrade, root)
  }

  /// When this fails, Remove deletes Parakeet during a dictation or meeting, or a refused
  /// Remove still records the removal.
  @Test(
    "a refused Parakeet Remove says why and changes nothing",
    arguments: [WhisperRemoveNotice.refusedDictationInFlight, .refusedMeetingActive])
  func parakeetRemoveRefusal(refusal: WhisperRemoveNotice) async throws {
    let (library, upgrade, root) = try parakeetLibrary()
    defer { try? FileManager.default.removeItem(at: root) }
    var steps: [String] = []
    library.parakeetRemoval.refusal = { refusal }
    library.parakeetRemoval.unloadForRemoval = { steps.append("unload"); return true }
    #expect(library.removeParakeet() == nil)
    #expect(library.parakeetRemoveNotice == refusal)
    #expect(steps.isEmpty && !library.isRemovingParakeet)
    #expect(upgrade.isInstallWanted)
  }

  /// #5414: when this fails, Remove of a Cohere model never runs (it refused every time in the
  /// built app), or it deletes the model during a dictation or meeting.
  @Test("Cohere Remove is allowed and refused exactly as Parakeet Remove is")
  func cohereRemoveFollowsParakeetRefusal() throws {
    let (library, _, root) = try parakeetLibrary()
    defer { try? FileManager.default.removeItem(at: root) }
    for refusal in [nil, WhisperRemoveNotice.refusedDictationInFlight, .refusedMeetingActive] {
      library.parakeetRemoval.refusal = { refusal }
      #expect(library.cohere.removalRefusal() == refusal)
    }
  }

  /// When this fails, Remove waits for a load, records, unloads or reopens out of order, or a
  /// refused unload drops the record. The fixture seeds no model files, so this proves the order
  /// of the steps and the record, not that bytes are deleted or kept.
  @Test("Parakeet Remove settles a running load, then records, unloads and reopens in that order; a refused unload keeps the record")
  func parakeetRemoveOrder() async throws {
    for freed in [true, false] {
      let (library, upgrade, root) = try parakeetLibrary()
      defer { try? FileManager.default.removeItem(at: root) }
      var steps: [String] = []
      library.parakeetRemoval.refusal = { nil }
      // #4859: a running load finishes BEFORE the removal is recorded.
      library.parakeetRemoval.settleLoad = {
        steps.append("settle:wanted=\(upgrade.isInstallWanted)")
      }
      library.parakeetRemoval.unloadForRemoval = {
        steps.append("unload:wanted=\(upgrade.isInstallWanted)")
        // No job may start on Parakeet while it is being removed.
        steps.append("snapshot:\(library.installedSnapshot(.parakeet).map { "\($0)" } ?? "nil")")
        return freed
      }
      library.parakeetRemoval.finishRemoval = { steps.append("finish") }
      let task = try #require(library.removeParakeet())
      #expect(library.isRemovingParakeet)
      #expect(library.removeParakeet() == nil, "one Remove at a time")
      #expect(library.installParakeet() == nil, "no Set up model during a Remove")
      await task.value
      #expect(
        steps == ["settle:wanted=true", "unload:wanted=false", "snapshot:false", "finish"],
        "settle runs before the record; unload and the snapshot come after it")
      #expect(!library.isRemovingParakeet)
      #expect(library.parakeetRemoveNotice == (freed ? nil : .failed))
      #expect(upgrade.isInstallWanted == false, "only Set up model records wanted again")
      #expect(library.parakeetHasLeftovers == false)
    }
  }

  /// #4578 (cloud review, local adjudication): with no Parakeet delivery handle (the bundled
  /// manifest failed to load, or storage is unavailable) no owned copy can be named. When this
  /// fails, Remove unloads dictation's model and reports success after deleting nothing.
  @Test("Parakeet Remove without delivery handles fails before recording or unloading anything")
  func parakeetRemoveWithoutHandles() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4578-nohandle-\(UUID().uuidString)", isDirectory: true)
    let emptyBundle = root.appendingPathComponent("EmptyBundle", isDirectory: true)
    try FileManager.default.createDirectory(at: emptyBundle, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = ModelDeliveryHome(
      engineMutationScope: .alwaysAllowedForTesting,
      manifestBundle: try #require(Bundle(url: emptyBundle)),
      appSupportOverride: root.appendingPathComponent("Support", isDirectory: true),
      deliveryFlagDefaults: try #require(TestDefaults.suite("ew-4578-nh-\(UUID().uuidString)")))
    #expect(home.parakeetHandle == nil && home.parakeetRetiredV3Handle == nil, "precondition: no manifest")
    let upgrade = home.installParakeetUpgrade(
      parakeetSelection: ParakeetSelectionProvider(), isOnboardingComplete: { true })
    let library = SpeechModelLibrary(modelDelivery: home)
    var steps: [String] = []
    library.parakeetRemoval.refusal = { nil }
    library.parakeetRemoval.unloadForRemoval = { steps.append("unload"); return true }
    library.parakeetRemoval.finishRemoval = { steps.append("finish") }
    let task = try #require(library.removeParakeet())
    await task.value
    #expect(steps.isEmpty, "nothing unloaded or finished")
    #expect(library.parakeetRemoveNotice == .failed)
    #expect(upgrade.isInstallWanted, "no removal recorded")
  }

  @Test("Remove before the Whisper parts exist fails and touches nothing")
  func removeWithoutPartsFails() async throws {
    let f = try makeFixture(attach: false)
    defer { try? FileManager.default.removeItem(at: f.root) }
    var steps: [String] = []
    f.wired.removal.unloadForRemoval = { steps.append("unload") }
    f.wired.removal.finishRemoval = { steps.append("finish") }

    let notice = await f.library.removeWhisperModel()

    #expect(notice == .failed)
    #expect(steps.isEmpty)
    #expect(f.wired.migration.state(of: .dictation) != .declined)
  }
}

/// #4578 §3.9: the `app.launched` `speech_models_installed` schema. When this fails, the PostHog
/// insight "installs by speech models present" groups by a value outside its closed vocabulary,
/// or the launch row loses or renames one of its existing properties.
@Suite(.tags(.observabilityContract))
struct SpeechModelsLaunchPropertyTests {
  @Test("the closed vocabulary: both, parakeet, whisper, none")
  func vocabulary() {
    #expect(SpeechModelLibrary.launchLabel([.parakeet, .whisper]) == "both")
    #expect(SpeechModelLibrary.launchLabel([.parakeet]) == "parakeet")
    #expect(SpeechModelLibrary.launchLabel([.whisper]) == "whisper")
    #expect(SpeechModelLibrary.launchLabel([]) == "none")
    #expect(SpeechModelLibrary.launchLabel([.parakeet, .cohereSmall]) == "parakeet+cohere-small")
    #expect(
      SpeechModelLibrary.launchLabel([.cohereSmall, .cohereLarge])
        == "none+cohere-large+cohere-small")
  }

  @Test("app.launched carries speech_models_installed only when it is known")
  func appLaunchedProperty() {
    func properties(_ value: String?) -> [String: Any] {
      TelemetryService.appLaunchedProperties(
        version: "1", build: "1", osVersion: "26.0.0", hardware: "arm64", deviceModel: "Mac16,8",
        isFreshInstall: false, aiCapable: true, aiEnabled: true, speechModelsInstalled: value,
        physicalMemoryBytes: 0)
    }
    #expect(properties(nil)["speech_models_installed"] == nil)
    #expect(properties("both")["speech_models_installed"] as? String == "both")
    #expect(
      Set(properties(nil).keys)
        == ["version", "build", "os_version", "hardware", "device_model", "is_fresh_install",
          "ai_capable", "ai_enabled"],
      "the eight existing properties are unchanged")
  }

  @Test("#5375: app.launched carries the Mac's memory in whole GB, and omits a zero read")
  func appLaunchedMemory() {
    func memoryGB(_ bytes: UInt64) -> Any? {
      TelemetryService.appLaunchedProperties(
        version: "1", build: "1", osVersion: "26.0.0", hardware: "arm64", deviceModel: "Mac14,3",
        isFreshInstall: false, aiCapable: true, aiEnabled: true, speechModelsInstalled: nil,
        physicalMemoryBytes: bytes)["memory_gb"]
    }
    #expect(memoryGB(8_589_934_592) as? Int == 8)  // Sentry's memory_size for an 8 GB Mac14,3
    #expect(memoryGB(25_769_803_776) as? Int == 24)
    #expect(memoryGB(0) == nil)
  }
}
