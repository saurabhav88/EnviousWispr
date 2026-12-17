import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprStorage
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices
import EnviousWisprAppKitTestSupport

/// The host-side `RecoveryCoordinator` (#1063 PR2 / #1464): arms a recording's
/// encrypted spool with a DURABLY-stored key, and is the SOLE spool/key destructor
/// — it applies two exhaustive predicates (`shouldDeleteOnLiveEnding` for a live
/// non-saved ending, `shouldDeleteAfterReplay` for a launch replay outcome), so the
/// replayer no longer deletes. On launch it scans + recovers orphans behind a
/// blocking gate (single-flight, dedup, generation-guarded discard, `defer`-cleared
/// gate) and posts a success notice. A fake replayer drives the scan/gate/
/// generation logic; temp-dir stores keep the tests isolated.
@MainActor
@Suite("Recovery coordinator (#1063)")
struct RecoveryCoordinatorTests {

  private static func tempDir() -> URL {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-recovery-coord-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func freshSettings(crashRecoveryEnabled: Bool) -> SettingsManager {
    let name = "ew.recovery.coord.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: defaults)
    settings.crashRecoveryEnabled = crashRecoveryEnabled
    return settings
  }

  /// Records each replay and returns a scripted outcome. Optionally runs a hook on
  /// each replay (e.g. to fire a Discard mid-flight) and reports whether the
  /// coordinator's `isAborted` closure read true at that point.
  private final class FakeReplayer: RecoverySpoolReplaying {
    var replayedIDs: [String] = []
    var isRecoveringDuringReplay: [Bool] = []
    var abortedSeen: [Bool] = []
    var outcomeByDefault: RecoveryReplayOutcome = .recovered
    /// #1707 Phase 3 — per-id scripted outcome, taking precedence over
    /// `outcomeByDefault` when present (for multi-item scans where different
    /// orphans need different outcomes).
    var outcomeByID: [String: RecoveryReplayOutcome] = [:]
    var onReplay: ((String) -> Void)?
    /// When true, the FIRST replay suspends on a continuation until the test
    /// resumes it — so the test can run a second scan while one is genuinely
    /// in-flight (exercising single-flight).
    var suspendFirstReplay = false
    var gateContinuation: CheckedContinuation<Void, Never>?
    private let isRecoveringProbe: () -> Bool

    init(isRecoveringProbe: @escaping () -> Bool) {
      self.isRecoveringProbe = isRecoveringProbe
    }

    func replay(recoverySessionID id: String, isAborted: @MainActor () -> Bool) async
      -> RecoveryReplayOutcome
    {
      replayedIDs.append(id)
      isRecoveringDuringReplay.append(isRecoveringProbe())
      if suspendFirstReplay && replayedIDs.count == 1 {
        await withCheckedContinuation { gateContinuation = $0 }
      }
      onReplay?(id)
      let aborted = isAborted()
      abortedSeen.append(aborted)
      return aborted ? .aborted : (outcomeByID[id] ?? outcomeByDefault)
    }
  }

  private struct Harness {
    let coordinator: RecoveryCoordinator
    let keyStore: RecoveryKeyStore
    let spoolStore: RecoverySpoolStore
    let replayer: FakeReplayer
    let resetEngineCount: Box<Int>
    /// Exposed so a test can flip live-dictation-active state AFTER
    /// construction (e.g. from a concurrently-spawned Task simulating a live
    /// press that mints its own session mid-scan).
    let dictationActiveBox: Box<Bool>
    /// #2648: the real claim on the shared ASR-and-polish resource, so a row can
    /// hold it as another workload and assert a replay defers.
    let engineLease: EngineLease
  }

  /// `existing` and `dictationActive` are boxed so a test can mutate them after
  /// construction; the closures capture the boxes.
  private final class Box<T> {
    var value: T
    init(_ v: T) { value = v }
  }

  private static func makeHarness(
    existing: Set<String> = [],
    dictationActive: Bool = false,
    recoveryEngineClaim: RecoveryEngineClaim = .alwaysAllowedForTesting,
    spoolStoreProbe: (@Sendable () -> Void)? = nil
  ) -> Harness {
    let keyStore = RecoveryKeyStore(backend: .file, fileDirectory: tempDir())
    let spoolDir = tempDir()
    let existingBox = Box(existing)
    let activeBox = Box(dictationActive)
    let resetEngineCount = Box(0)
    // The probe needs the coordinator, set after construction.
    var coordinatorRef: RecoveryCoordinator?
    let replayer = FakeReplayer(isRecoveringProbe: { coordinatorRef?.isRecovering ?? false })
    let engineLease = EngineLease()
    let coordinator = RecoveryCoordinator(
      keyStore: keyStore,
      makeSpoolStore: {
        spoolStoreProbe?()
        return RecoverySpoolStore(directory: spoolDir)
      },
      replayer: replayer,
      existingRecoveryIDs: { existingBox.value },
      isDictationActive: { activeBox.value },
      recoveryEngineClaim: recoveryEngineClaim,
      // #2648: a real lease, so a row can hold it as a file import and watch a
      // replay item defer rather than run on top of one.
      engineAdmission: .live(lease: engineLease, as: .crashRecovery),
      resetEngine: { resetEngineCount.value += 1 })
    coordinatorRef = coordinator
    return Harness(
      coordinator: coordinator, keyStore: keyStore,
      spoolStore: RecoverySpoolStore(directory: spoolDir), replayer: replayer,
      resetEngineCount: resetEngineCount, dictationActiveBox: activeBox,
      engineLease: engineLease)
  }

  private static func writeSpool(_ store: RecoverySpoolStore, _ id: String) throws {
    try Data([1, 2, 3]).write(to: store.spoolURL(for: id))
  }

  /// #1807 (§C): real admission for destructor tests that predate the join.
  /// `requestDisposal`/`acknowledgeWriterQuiescent` refuse to manufacture a
  /// `pendingSessions` entry for an id they don't already recognize (round-2
  /// correction, Codex chunk-2 review finding 2) — so every test that reaches
  /// the join now needs a REAL admitted id, not an arbitrary unarmed one
  /// (§11's test contract). Writes no spool/key itself; callers still do that
  /// with the returned id, matching each test's own existing shape.
  private static func armRealSession(_ h: Harness) async throws -> String {
    try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    ).recoverySessionID
  }

  // MARK: - Arm + durable save (PR1 behavior, unchanged)

  /// #4930 phase 4: the launch scan prepares the spool folder and lists it off the main actor
  /// (that disk work froze the app at launch, ENVIOUSWISPR-CJ).
  @Test("the launch scan builds the spool store off the main actor")
  func scanPreparesTheSpoolFolderOffMain() async throws {
    let firstOnMain = OSAllocatedUnfairLock<Bool?>(initialState: nil)
    let h = Self.makeHarness(spoolStoreProbe: {
      let onMain = Thread.isMainThread
      firstOnMain.withLock { if $0 == nil { $0 = onMain } }
    })
    await h.coordinator.scanAndRecover()
    #expect(firstOnMain.withLock { $0 } == false)
  }

  /// #4930 phase 4b: record start builds the spool store (preparing its folder) off main,
  /// before the directive hands out the spool path.
  @Test("record start builds the spool store off the main actor")
  func directivePreparesTheSpoolFolderOffMain() async throws {
    let threads = OSAllocatedUnfairLock(initialState: [Bool]())
    let h = Self.makeHarness(spoolStoreProbe: {
      let onMain = Thread.isMainThread
      threads.withLock { $0.append(onMain) }
    })
    // The harness prepared the folder already; remove it so the directive must create it.
    try FileManager.default.removeItem(at: h.spoolStore.directoryURL)
    let result = await h.coordinator.makeDirective(
      settings: Self.freshSettings(crashRecoveryEnabled: true),
      backendType: .parakeet, supportsLanguageDetection: false,
      polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    let armed = try #require(result)
    let directive = try JSONDecoder().decode(RecoverySpoolDirective.self, from: armed.payload)
    let folder = URL(fileURLWithPath: directive.spoolPath).deletingLastPathComponent()
    var isDirectory: ObjCBool = false
    #expect(FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory))
    #expect(isDirectory.boolValue)
    #expect(!threads.withLock { $0 }.isEmpty)
    #expect(threads.withLock { $0 }.allSatisfy { !$0 })
  }

  @Test("recovery off ⇒ no directive")
  func disabledReturnsNil() async {
    let h = Self.makeHarness()
    let result = await h.coordinator.makeDirective(
      settings: Self.freshSettings(crashRecoveryEnabled: false),
      backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    #expect(result == nil)
  }

  @Test("recovery on ⇒ directive whose key is durably stored BEFORE it returns")
  func armsAndStoresKeyBeforeReturning() async throws {
    let h = Self.makeHarness()
    let result = await h.coordinator.makeDirective(
      settings: Self.freshSettings(crashRecoveryEnabled: true),
      backendType: .whisper, supportsLanguageDetection: true,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    let armed = try #require(result)
    let directive = try JSONDecoder().decode(RecoverySpoolDirective.self, from: armed.payload)
    #expect(directive.enabled)
    #expect(directive.recoverySessionID == armed.recoverySessionID)
    #expect(directive.settingsSnapshot.backendType == .whisper)
    let storedKey = try h.keyStore.retrieve(for: armed.recoverySessionID)
    #expect(storedKey == directive.keyData)
  }

  /// #4473: the saved recording names the model the CALLER captured (provider, size and the
  /// request model name together), not what Settings says when recovery is armed.
  @Test("the directive records the captured polish model, not the live selection")
  func directiveRecordsTheCapturedPolishModel() async throws {
    let h = Self.makeHarness()
    let settings = Self.freshSettings(crashRecoveryEnabled: true)
    settings.llmProvider = .s1Mini
    let result = await h.coordinator.makeDirective(
      settings: settings, backendType: .parakeet, supportsLanguageDetection: false,
      polishModel: .egOne(.micro), polishWireModel: LLMProvider.egOneModelName,
      fixLearnedWords: false)
    let armed = try #require(result)
    let snapshot = try JSONDecoder().decode(RecoverySpoolDirective.self, from: armed.payload)
      .settingsSnapshot
    #expect(snapshot.llmProvider == LLMProvider.egOne.rawValue)
    #expect(snapshot.llmModel == LLMProvider.egOneModelName)
    #expect(snapshot.egOneSize == EGOneSize.micro.rawValue)
    #expect(snapshot.polishModelID == .egOne(.micro))
    #expect(snapshot.fixLearnedWords == false)
  }

  /// #2649: the record-time S1-mini picks ride in the spool, so a take
  /// recovered after a crash polishes under the tone the user had chosen when
  /// they spoke. A NON-default value, so a coordinator writing the default
  /// would fail here.
  @Test("the directive records the S1-mini picks the user had when recording")
  func directiveRecordsControlPicks() async throws {
    let h = Self.makeHarness()
    let settings = Self.freshSettings(crashRecoveryEnabled: true)
    settings.s1MiniStyling = .formal
    settings.s1MiniStructure = .prose
    settings.s1MiniContext = .email
    let result = await h.coordinator.makeDirective(
      settings: settings, backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    let armed = try #require(result)
    let directive = try JSONDecoder().decode(RecoverySpoolDirective.self, from: armed.payload)
    #expect(
      directive.settingsSnapshot.s1Control
        == S1ControlSettings(styling: .formal, structure: .prose, context: .email))
  }

  /// #5414: a crashed recording names the exact speech model it was made with.
  @Test("the directive records the speech model in use when recording")
  func directiveRecordsTheSpeechModel() async throws {
    let h = Self.makeHarness()
    h.coordinator.activeSpeechModel = { .cohereLarge }
    let result = await h.coordinator.makeDirective(
      settings: Self.freshSettings(crashRecoveryEnabled: true),
      backendType: .cohere, supportsLanguageDetection: false,
      polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    let armed = try #require(result)
    let snapshot = try JSONDecoder().decode(RecoverySpoolDirective.self, from: armed.payload)
      .settingsSnapshot
    #expect(snapshot.backendType == .cohere)
    #expect(snapshot.speechModelRaw == "cohere-large")
  }

  /// #3905: a crash replay must freeze the same language as the live take did.
  @Test("the directive records an unhonoured lock as Auto")
  func directiveRecordsEffectiveLanguage() async throws {
    let h = Self.makeHarness()
    let settings = Self.freshSettings(crashRecoveryEnabled: true)
    settings.languageMode = .locked("ja")
    func frozen(_ backend: ASRBackendType) async throws -> LanguageMode {
      let result = await h.coordinator.makeDirective(
        settings: settings, backendType: backend, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
      let armed = try #require(result)
      return try JSONDecoder().decode(RecoverySpoolDirective.self, from: armed.payload)
        .settingsSnapshot.languageMode
    }
    #expect(try await frozen(.parakeet) == .auto)
    #expect(try await frozen(.whisper) == .locked("ja"))
    settings.languageMode = .locked("de")
    #expect(try await frozen(.parakeet) == .locked("de"))
  }

  @Test("durable save deletes that session's spool + key")
  func durableSaveDeletes() async throws {
    let h = Self.makeHarness()
    // #1807 (§C): real admission — see `armRealSession`'s doc.
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleDurableSave(recoverySessionID: id).value
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  // MARK: - #2787 stop-waiting: retain, then destroy only after the writer is done

  /// #2787: a `.stoppedWaitingForDecode` ending keeps its spool (the user's
  /// rescue is a restart and a launch replay). If the abandoned decode then
  /// returns in this launch, the spool is destroyed — but only after the
  /// writer has confirmed it will never touch the file again. Here the vendor
  /// "returns" BEFORE the writer acknowledges, which is the ordering that
  /// would delete beneath an unfinished writer if destruction were direct.
  @Test("stop-waiting retains; a late decode return destroys only after writer quiescence")
  func stopWaitingRetainsThenDestroysAfterWriterAck() async throws {
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)

    // The live ending: retained, and excluded from same-launch replay.
    let retain = h.coordinator.handleRecordingEndedWithoutDurableSave(
      recoverySessionID: id, ending: .stoppedWaitingForDecode)
    #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "a retained stop-waiting spool is next-launch only")

    // The vendor returns while the writer has NOT yet acknowledged.
    let destroys = h.coordinator.handleAbandonedDecodeReturned()
    #expect(destroys.count == 1)
    // A NEGATIVE: destruction must not have happened yet. Yield gives it the
    // opportunity it must decline (a-test-that-proves-a-NEGATIVE-has-no-signal-to-park-on).
    for _ in 0..<20 { await Task.yield() }
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "the spool must survive until the writer is quiescent")

    // The writer finishes: the retain settles, and the deferred destroy runs.
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await retain?.value
    for task in destroys { await task.value }
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  /// Two-way control: a decode return with NOTHING retained destroys nothing.
  @Test("a decode return with no retained stop-waiting spool is inert")
  func decodeReturnWithNothingRetainedIsInert() async throws {
    let h = Self.makeHarness()
    let id = "healthy-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    #expect(h.coordinator.handleAbandonedDecodeReturned().isEmpty)
    #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect((try? h.keyStore.retrieve(for: id)) != nil)
  }

  // MARK: - #1740 live History-save failure destroys instead of deferring

  @Test("live History-save failure destroys the spool AND the key")
  func historySaveFailureDestroysSpoolAndKey() async throws {
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    let task = h.coordinator.handleHistorySaveFailed(recoverySessionID: id)
    await task?.value
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  /// Two-way control (`a-guard-nothing-arms-is-not-a-guard`): a handler that
  /// fired unconditionally would pass the test above while destroying a
  /// perfectly good take. A SUCCESSFUL save must route through
  /// `handleDurableSave`, never through this handler, and nil must be inert.
  @Test("live History-save failure: nil is a no-op and a healthy save is untouched")
  func historySaveFailureNilIsNoOp() async throws {
    let h = Self.makeHarness()
    let id = "healthy-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    #expect(h.coordinator.handleHistorySaveFailed(recoverySessionID: nil) == nil)
    // The unrelated healthy take is still on disk — nil destroyed nothing.
    #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect((try? h.keyStore.retrieve(for: id)) != nil)
  }

  /// PR #1761 invariant, ported to the new handler: the SAME terminal
  /// transition requests a recovery scan moments later, so a FAILED delete must
  /// not be rediscovered and replayed within this launch.
  @Test("live History-save failure suppresses same-launch rediscovery even when delete throws")
  func historySaveFailureSuppressesBeforeDestroying() async throws {
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    struct InjectedDeleteFailure: Error {}
    h.coordinator.destructionSpoolDeleteForTesting = { _ in throw InjectedDeleteFailure() }
    h.coordinator.destructionKeyDeleteForTesting = { _ in }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value
    // The spool survived the failed delete...
    #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    // ...but this launch must not replay it.
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "a survivor of a failed delete is suppressed")
  }

  // MARK: - #1740 cleanup telemetry (founder Gate 2: "light telemetry")

  /// Instance-scoped sink. Deliberately NOT the process-global
  /// `TelemetryService.testEventHook`: this suite runs in parallel, and a
  /// sibling test's `defer` clearing that global raced these emits, dropping
  /// the detached key result (whole-diff review P1). See
  /// `swift-patterns.md` RULE: tests-no-process-global-mutable-delegate.
  private final class CleanupSink: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [(source: String, component: String, succeeded: Bool)] = []
    func add(_ source: String, _ component: String, _ succeeded: Bool) {
      lock.withLock { stored.append((source, component, succeeded)) }
    }
    var all: [(source: String, component: String, succeeded: Bool)] { lock.withLock { stored } }
  }

  /// `a-guard-nothing-arms-is-not-a-guard`: the instrument must fire from the
  /// PRODUCTION path, and the two-way control is that a NON-spent source stays
  /// silent — an emitter firing for every source would pass a one-way test
  /// while swamping the signal it exists to provide.
  @Test("cleanup telemetry fires for spent-attempt sources and is SILENT for durable save")
  func cleanupTelemetryOnlyForSpentAttempts() async throws {
    let h = Self.makeHarness()
    let sink = CleanupSink()
    h.coordinator.cleanupTelemetryForTesting = { source, component, ok in
      sink.add(source, component, ok)
    }

    // Spent attempt: the live History-save-failure path.
    let spent = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, spent)
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: spent)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: spent)?.value

    // NOT a spent attempt: an ordinary successful dictation.
    let healthy = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, healthy)
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: healthy)
    await h.coordinator.handleDurableSave(recoverySessionID: healthy).value

    let emitted = sink.all
    #expect(
      Set(emitted.map { $0.source }) == ["history_save_failed"],
      "durable_save must NOT emit — it fires on every successful dictation")
    #expect(Set(emitted.map { $0.component }) == ["spool", "key"], "one result per component")
    #expect(emitted.allSatisfy { $0.succeeded }, "both components deleted cleanly here")
  }

  @Test("cleanup telemetry reports succeeded=false when the delete throws")
  func cleanupTelemetryReportsFailure() async throws {
    struct InjectedDeleteFailure: Error {}
    let h = Self.makeHarness()
    let sink = CleanupSink()
    h.coordinator.cleanupTelemetryForTesting = { source, component, ok in
      sink.add(source, component, ok)
    }
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    h.coordinator.destructionSpoolDeleteForTesting = { _ in throw InjectedDeleteFailure() }
    h.coordinator.destructionKeyDeleteForTesting = { _ in }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value

    let emitted = sink.all
    #expect(
      emitted.first(where: { $0.component == "spool" })?.succeeded == false,
      "a thrown spool delete reports failure")
    // #1807 §D2: a real armed session writes its discard marker durably, so
    // this is the decision table's RETAIN cell (marker committed, audio
    // removal failed) — the key delete is never attempted, so no "key"
    // event exists at all.
    #expect(
      emitted.first(where: { $0.component == "key" }) == nil,
      "marker committed + audio removal failed retains the key: no key attempt, no key telemetry")
  }

  @Test(
    "cleanup telemetry: key deletion is still attempted when the marker itself failed to persist (§D2 best-effort fallback)"
  )
  func cleanupTelemetryStillAttemptsKeyWhenMarkerFails() async throws {
    struct InjectedDeleteFailure: Error {}
    let h = Self.makeHarness()
    let sink = CleanupSink()
    h.coordinator.cleanupTelemetryForTesting = { source, component, ok in
      sink.add(source, component, ok)
    }
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    // Both audio removal AND the marker fail: with no durable discard
    // evidence at all, §D2 falls back to today's existing behavior — still
    // attempt the key delete best-effort, rather than leaving it retained
    // with nothing on disk to explain why.
    h.coordinator.destructionSpoolDeleteForTesting = { _ in throw InjectedDeleteFailure() }
    h.coordinator.destructionKeyDeleteForTesting = { _ in }
    h.coordinator.destructionMarkerWriteForTesting = { _ in throw InjectedDeleteFailure() }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value

    let emitted = sink.all
    #expect(
      emitted.first(where: { $0.component == "key" })?.succeeded == true,
      "no durable discard evidence exists: key delete still attempted and succeeds")
  }

  @Test(
    "§D2 regression: the key-only sweep must not erase a retained key when the audio unlink succeeded but the directory sync did not"
  )
  func keyOnlySweepRespectsRetainedKey() async throws {
    struct InjectedSyncFailure: Error {}
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    // Simulate "unlink succeeded, directory sync did not": the file is
    // genuinely gone from disk (so a fresh `listSpoolSessionIDs()` will not
    // see it) but the operation as a whole still reports failure, exactly
    // like a real `removeSpoolAudioDurably` whose `syncDirectory` throws
    // after the file is already removed.
    h.coordinator.destructionSpoolDeleteForTesting = { sessionID in
      try FileManager.default.removeItem(at: h.spoolStore.spoolURL(for: sessionID))
      throw InjectedSyncFailure()
    }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value

    // §D2 RETAIN cell: marker committed (real armed session), audio removal
    // failed — key and marker both survive the destructor itself.
    #expect((try? h.keyStore.retrieve(for: id)) != nil, "destructor retained the key")
    #expect(h.spoolStore.hasDiscardMarker(for: id) != .absent, "destructor retained the marker")

    // Now run the independent key-only sweep. The spool file is truly gone
    // from disk, so without the marker check this sweep would read the key
    // as an ordinary orphan and erase it out from under the retention the
    // destructor just chose.
    // Run the production key sweep alone: a simultaneous marker sweep could
    // legitimately sync absence and retire the evidence before the key check.
    await h.coordinator.startKeyOnlySweep().value

    #expect(
      (try? h.keyStore.retrieve(for: id)) != nil,
      "the key-only sweep must defer to the marker, not treat a synced-away spool as a plain orphan"
    )
  }

  @Test(
    "§D2 regression: sidecar cleanup is skipped (not attempted) when audio removal itself failed, preserving the replay-once evidence"
  )
  func sidecarsSurviveAFailedAudioRemoval() async throws {
    struct InjectedDeleteFailure: Error {}
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    try h.spoolStore.writeAttemptMarker(for: id)
    #expect(h.spoolStore.hasAttemptMarker(for: id))

    h.coordinator.destructionSpoolDeleteForTesting = { _ in throw InjectedDeleteFailure() }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value

    #expect(
      h.spoolStore.hasAttemptMarker(for: id),
      "audio removal failed: sidecar cleanup must not even attempt to run, or the last evidence a replay was already tried is lost"
    )
  }

  @Test(
    "cloud review PR #2717: RecoverySpoolStoreError's real errno survives telemetry bucketing, for all four cases"
  )
  func spoolStoreErrorsUnwrapToRealPosixCode() {
    let cases: [(RecoverySpoolStoreError, Int32)] = [
      (.attemptMarkerWriteFailed(EACCES), EACCES),
      (.readinessRetryMarkerWriteFailed(ENOSPC), ENOSPC),
      (.escapeMarkerWriteFailed(EISDIR), EISDIR),
      (.discardMarkerWriteFailed(EIO), EIO),
    ]
    for (error, expectedErrno) in cases {
      #expect(
        RecoveryCoordinator.errorDomainBucket(for: error) == "posix",
        "\(error) must bucket as posix, not fall through to 'other'")
      #expect(
        RecoveryCoordinator.errorCode(for: error) == Int(expectedErrno),
        "\(error) must report the real errno \(expectedErrno), not a synthesized enum case code")
    }
    // Two-way control: an error with no special-cased unwrap still falls
    // through to the ordinary bridged NSError reading, unchanged.
    struct PlainError: Error {}
    #expect(RecoveryCoordinator.errorDomainBucket(for: PlainError()) == "other")
  }

  @Test(
    "cloud review PR #2717: failing to WRITE the discard marker reports marker_persistence_failed, never deletion_failed"
  )
  func markerWriteFailureUsesItsOwnTelemetryEvent() async throws {
    struct InjectedMarkerWriteFailure: Error {}
    let h = Self.makeHarness()
    let log = CrumbLog()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    h.coordinator.destructionMarkerWriteForTesting = { _ in throw InjectedMarkerWriteFailure() }
    h.coordinator.deletionFailureBreadcrumbForTesting = { stage, message, data in
      log.crumbs.append(Crumb(stage: stage, message: message, data: data))
    }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value

    let crumbs = log.crumbs
    #expect(
      crumbs.contains(
        Crumb(
          stage: "recovery", message: "marker_persistence_failed",
          data: ["component": "marker", "source": "history_save_failed"])),
      "establishing evidence failed — the higher-severity event")
    #expect(
      !crumbs.contains(where: {
        $0.message == "deletion_failed" && $0.data["component"] == "marker"
      }),
      "a write failure must never be reported as a delete failure — they mean very different things"
    )
  }

  // MARK: - #1740 launch-replay save failure deletes

  @Test("launch-replay .failed(.save) destroys the spool AND the key")
  func launchReplaySaveFailureDestroysSpoolAndKey() async throws {
    let h = Self.makeHarness()
    let id = "replaysavefail-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.replayer.outcomeByID[id] = .failed(.save(.other))
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [id])
    await Self.awaitKeyDeleted(h.keyStore, id: id)
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  // MARK: - Non-saved terminal routing (#1464 live-ending predicate)

  @Test("EVERY concluded live ending physically deletes the spool + key (#1755 discard doctrine)")
  func everyLiveEndingDeletes() async throws {
    // #1755: an ending fired ⇒ the app was alive ⇒ the user witnessed the
    // outcome and re-dictates. All nine representable endings request
    // best-effort deletion; only the no-ending app-gone orphan retains.
    let h = Self.makeHarness()
    let allEndings: [RecordingRecoveryEnding] = [
      .discarded, .noSpeech, .failed, .asrRetryExhausted, .audioInterrupted,
      .asrInterrupted, .noTransport, .cancelled(.user(.shortcut)),
      .cancelled(.user(.cancelButton)), .cancelled(.systemOrFault),
    ]
    for ending in allEndings {
      let id = try await Self.armRealSession(h)
      try Self.writeSpool(h.spoolStore, id)
      h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
      let task = h.coordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: id, ending: ending)
      let unwrapped = try #require(task, "\(ending) must return the destruction work")
      await unwrapped.value
      #expect(
        !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
        "\(ending) must delete the spool")
      #expect(
        throws: RecoveryKeyStoreError.notFound, "\(ending) must delete the key"
      ) { try h.keyStore.retrieve(for: id) }
    }
  }

  @Test("non-saved cleanup is a no-op when id is nil")
  func endedWithoutSaveNoopWhenNil() async {
    let h = Self.makeHarness()
    #expect(
      h.coordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: nil, ending: .discarded) == nil)
  }

  // MARK: - #1464 delete/retain predicates (adversarial: every case in both classes)

  @Test("shouldDeleteOnLiveEnding: nine ending cells delete (#1755), stop-waiting retains (#2787)")
  func liveEndingPredicate() {
    // Unchanged cells (already deleted before #1755):
    #expect(RecoveryCoordinator.shouldDeleteOnLiveEnding(.discarded), "unchanged")
    #expect(RecoveryCoordinator.shouldDeleteOnLiveEnding(.noSpeech), "unchanged")
    #expect(RecoveryCoordinator.shouldDeleteOnLiveEnding(.cancelled(.user(.shortcut))), "unchanged")
    // #2087 adversarial cell: the trigger split must not move this decision.
    // Escape Recovery changes what happens to the TEXT; the audio is discarded
    // for BOTH triggers, so the #1755 doctrine is untouched by that change.
    #expect(
      RecoveryCoordinator.shouldDeleteOnLiveEnding(.cancelled(.user(.cancelButton))),
      "the cancel BUTTON still discards its spool, exactly like the shortcut")
    // FLIPPED by the founder's discard doctrine (#1755, Gate 2 2026-07-23):
    #expect(RecoveryCoordinator.shouldDeleteOnLiveEnding(.failed), "flipped: live failure discards")
    #expect(
      RecoveryCoordinator.shouldDeleteOnLiveEnding(.audioInterrupted),
      "flipped: in-session salvage already ran; discard on failure")
    #expect(
      RecoveryCoordinator.shouldDeleteOnLiveEnding(.asrInterrupted),
      "flipped: the live rescue is the Phase-2 retry; discard on failure")
    #expect(
      RecoveryCoordinator.shouldDeleteOnLiveEnding(.noTransport),
      "flipped: nothing recoverable by construction")
    #expect(
      RecoveryCoordinator.shouldDeleteOnLiveEnding(.cancelled(.systemOrFault)),
      "flipped: every producer is app-alive")
    // #1707 Phase 2: an exhausted Phase-2 retry deletes its spool (the
    // decode genuinely never produced anything); a pre-capture / never-
    // #1755: plain `.failed` (no retry consulted) ALSO deletes now — the
    // negative half of this same adversarial pair.
    #expect(RecoveryCoordinator.shouldDeleteOnLiveEnding(.asrRetryExhausted), "unchanged")
    // #2787: the ONE retaining cell. The user stopped waiting for a decode that
    // is still inside the vendor; their rescue is a restart and a launch
    // replay, so the audio must survive to that launch.
    #expect(
      RecoveryCoordinator.shouldDeleteOnLiveEnding(.stoppedWaitingForDecode) == false,
      "#2787: stop-waiting retains, because the user saw no outcome and the exit is a restart")
  }

  /// #1740: EVERY spent attempt deletes; only outcomes where ASR never ran
  /// retain. All SEVEN leaf outcomes are asserted — a new case is a compile
  /// error in the predicate's `default`-less switch, and an existing case
  /// silently flipping is caught here (`matcher-set-adversarial-tests`).
  @Test("shouldDeleteAfterReplay: every SPENT attempt deletes; only unspent attempts retain")
  func replayOutcomePredicate() {
    // Spent — ASR ran, or the attempt was already spent by a prior run.
    #expect(RecoveryCoordinator.shouldDeleteAfterReplay(.recovered))
    #expect(RecoveryCoordinator.shouldDeleteAfterReplay(.abandoned))
    #expect(RecoveryCoordinator.shouldDeleteAfterReplay(.failed(.unrecoverable)))
    #expect(
      RecoveryCoordinator.shouldDeleteAfterReplay(.failed(.save(.other))),
      "#1740: recovering the audio and failing only the History write is still a spent attempt")
    // Unspent — ASR never ran. Explicit negatives per matcher-set-adversarial-tests:
    // these are the rows a later 'consistency' edit would wrongly flip to delete.
    #expect(
      !RecoveryCoordinator.shouldDeleteAfterReplay(.aborted),
      "discardActiveRecovery already destroyed it; deleting again is not this predicate's job")
    #expect(
      !RecoveryCoordinator.shouldDeleteAfterReplay(.deferred),
      "the attempt marker was never written — the one attempt is unspent")
    #expect(
      !RecoveryCoordinator.shouldDeleteAfterReplay(.deferredMarkerClearFailed),
      "#1360: a transient Keychain failure must never trigger permanent deletion")
  }

  // MARK: - #1464 sole destructor: post-replay deletion + success notice + pre-start abort

  /// The key delete is detached; poll on the OBSERVABLE signal (key gone) with a
  /// bounded deadline — the same idiom the key-only-sweep tests below use. The loop
  /// condition IS the signal; the sleep is only the poll interval.
  private static func awaitKeyDeleted(_ keyStore: RecoveryKeyStore, id: String) async {
    for _ in 0..<200 where (try? keyStore.retrieve(for: id)) != nil {
      try? await Task.sleep(for: .milliseconds(5))  // settle: poll interval; loop cond is the signal
    }
  }

  /// #1807 round-2 (Codex chunk-3 review, finding 1): `destroySpoolAndKey`'s
  /// spool delete is no longer synchronous with its caller — it now waits for
  /// marker persistence to settle FIRST (crash-safety: the marker must be
  /// durable before a destructive delete that might fail partway). Same poll
  /// idiom as `awaitKeyDeleted`.
  private static func awaitSpoolGone(_ store: RecoverySpoolStore, id: String) async {
    for _ in 0..<200 where FileManager.default.fileExists(atPath: store.spoolURL(for: id).path) {
      try? await Task.sleep(for: .milliseconds(5))  // settle: poll interval; loop cond is the signal
    }
  }

  @Test("the coordinator deletes the spool + key after a .recovered replay")
  func recoveredReplayDeletes() async throws {
    let h = Self.makeHarness()
    let id = "rec-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.replayer.outcomeByDefault = .recovered
    await h.coordinator.scanAndRecover()
    await Self.awaitKeyDeleted(h.keyStore, id: id)
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  @Test("the coordinator deletes after an unrecoverable replay")
  func unrecoverableReplayDeletes() async throws {
    let h = Self.makeHarness()
    let id = "unrec-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.replayer.outcomeByDefault = .failed(.unrecoverable)
    await h.coordinator.scanAndRecover()
    await Self.awaitKeyDeleted(h.keyStore, id: id)
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  @Test("onRecoverySucceeded fires once per .recovered orphan, never on failure")
  func successCallbackFires() async throws {
    let h = Self.makeHarness()
    var successCount = 0
    h.coordinator.onRecoverySucceeded = { successCount += 1 }
    try Self.writeSpool(h.spoolStore, "s-\(UUID().uuidString)")
    h.replayer.outcomeByDefault = .recovered
    await h.coordinator.scanAndRecover()
    #expect(successCount == 1, "recovered ⇒ one success notice")

    let h2 = Self.makeHarness()
    var failCount = 0
    h2.coordinator.onRecoverySucceeded = { failCount += 1 }
    try Self.writeSpool(h2.spoolStore, "f-\(UUID().uuidString)")
    h2.replayer.outcomeByDefault = .failed(.unrecoverable)
    await h2.coordinator.scanAndRecover()
    #expect(failCount == 0, "a failed recovery posts no success notice")
  }

  @Test("pre-start abort deletes the just-armed spool + key")
  func preStartAbortDeletes() async throws {
    let h = Self.makeHarness()
    // #1807 (§C): real admission — see `armRealSession`'s doc.
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    await h.coordinator.handlePreStartAbort(recoverySessionID: id)?.value
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  @Test("pre-start abort is a no-op when id is nil")
  func preStartAbortNoopWhenNil() {
    let h = Self.makeHarness()
    #expect(h.coordinator.handlePreStartAbort(recoverySessionID: nil) == nil)
  }

  // MARK: - #1807 (§C) — session-keyed protection + writer-completion join

  /// The join's whole reason to exist: disposition alone must NOT destroy
  /// anything until the writer also confirms it can never write again. Uses
  /// REAL arming (`makeDirective`), not an arbitrary unarmed id — the test
  /// contract §11 requires this.
  @Test("disposition alone does not destroy — the writer's own ack is required too")
  func dispositionAloneDoesNotDestroy() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let id = armed.recoverySessionID
    try Self.writeSpool(h.spoolStore, id)

    // Disposition arrives, but the writer has not acked yet.
    let task = h.coordinator.handleDurableSave(recoverySessionID: id)
    // Give any accidental synchronous destruction a chance to run before
    // asserting it did not — a flaky pass here would hide a real defect.
    await Task.yield()
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "disposition alone must not destroy — the writer has not confirmed quiescence")

    // The writer confirms — NOW the join completes and cleanup runs.
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await task.value
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
  }

  /// The symmetric order: the writer's ack arrives FIRST, disposition second.
  /// Cleanup must still fire exactly once, only after both halves land.
  @Test("writer ack before disposition still joins correctly (order-independent)")
  func writerAckBeforeDispositionStillJoins() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let id = armed.recoverySessionID
    try Self.writeSpool(h.spoolStore, id)

    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await Task.yield()
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "an ack with no disposition yet must not destroy anything")

    await h.coordinator.handleDurableSave(recoverySessionID: id).value
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
  }

  /// Two sessions arming close together (the overlapping-arms race, Codex Q5)
  /// must BOTH stay protected — a single-slot `armedSessionID` could only
  /// guard one of them.
  @Test("two sessions arming close together both stay protected through the scan")
  func overlappingArmsBothProtected() async throws {
    let h = Self.makeHarness()
    let first = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let second = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    #expect(first.recoverySessionID != second.recoverySessionID)
    try Self.writeSpool(h.spoolStore, first.recoverySessionID)
    try Self.writeSpool(h.spoolStore, second.recoverySessionID)

    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "neither pending session is a scan-eligible orphan")
    #expect(
      FileManager.default.fileExists(
        atPath: h.spoolStore.spoolURL(for: first.recoverySessionID).path),
      "first arm's spool survives the scan")
    #expect(
      FileManager.default.fileExists(
        atPath: h.spoolStore.spoolURL(for: second.recoverySessionID).path),
      "second arm's spool survives the scan")
  }

  /// Two sessions arming close together, one fully disposed while the other
  /// stays pending — proves per-session state does not cross-contaminate (the
  /// central case §C exists for: a completion must resolve against the
  /// session it belongs to, never "whichever session is current").
  @Test("one session's completed join does not affect the other's pending protection")
  func independentSessionsDoNotCrossContaminate() async throws {
    let h = Self.makeHarness()
    let a = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let b = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    try Self.writeSpool(h.spoolStore, a.recoverySessionID)
    try Self.writeSpool(h.spoolStore, b.recoverySessionID)

    // A completes fully (both halves land).
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: a.recoverySessionID)
    await h.coordinator.handleDurableSave(recoverySessionID: a.recoverySessionID).value
    #expect(
      !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: a.recoverySessionID).path))

    // B never received either half — still fully protected.
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "B is still pending, not a scan-eligible orphan")
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: b.recoverySessionID).path),
      "B's spool must survive — A's completion must not have touched it")
  }

  /// A retain disposition (the future-proof branch in
  /// `handleRecordingEndedWithoutDurableSave`) also joins on the writer's ack
  /// before releasing protection — not just the destroy branch.
  @Test("a retain disposition also waits for the writer ack before releasing protection")
  func retainDispositionAlsoJoins() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let id = armed.recoverySessionID
    try Self.writeSpool(h.spoolStore, id)

    // Retain via `requestDisposal` directly (mirrors the currently-unreachable
    // retain branch in `handleRecordingEndedWithoutDurableSave` — see
    // `liveEndingPredicate` for why every real ending currently deletes).
    let task = h.coordinator.requestDisposal(recoverySessionID: id, disposition: .retain)
    await Task.yield()
    // Still protected — the scan must not touch it while the join is pending.
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "a still-pending retain must not be scan-eligible")

    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await task.value
    // Retained, not destroyed — the spool and key are both untouched.
    #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
    #expect((try? h.keyStore.retrieve(for: id)) != nil)
    // And now genuinely retired — a fresh scan treats it as an ordinary orphan.
    h.replayer.outcomeByDefault = .recovered
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [id], "once retired, ordinary scan eligibility applies")
  }

  // MARK: - #1807 (§D1) — durable discard marker: write, read, restart cleanup

  private static func awaitMarker(
    _ store: RecoverySpoolStore, id: String, expected: DiscardMarkerState
  ) async {
    for _ in 0..<200 where store.hasDiscardMarker(for: id) != expected {
      try? await Task.sleep(for: .milliseconds(5))  // settle: poll interval; loop cond is the signal
    }
  }

  @Test("a real disposal writes the discard marker, independently of the writer-quiescence join")
  func disposalWritesDiscardMarker() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let id = armed.recoverySessionID
    try Self.writeSpool(h.spoolStore, id)

    // Disposition arrives, but the writer has NOT acked yet — marker
    // persistence must still begin (§D2's ordering item 2, inherited by §D1:
    // "marker persistence begins as soon as final disposition arrives").
    let task = h.coordinator.requestDisposal(
      recoverySessionID: id, disposition: .destroy(.durableSave))
    await Self.awaitMarker(h.spoolStore, id: id, expected: .final)
    #expect(h.spoolStore.hasDiscardMarker(for: id) == .final)

    // Join still completes normally afterward.
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await task.value
    #expect(!FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
  }

  @Test("a .retain disposition never writes a discard marker")
  func retainDispositionWritesNoMarker() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let id = armed.recoverySessionID
    try Self.writeSpool(h.spoolStore, id)

    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.requestDisposal(recoverySessionID: id, disposition: .retain).value

    #expect(
      h.spoolStore.hasDiscardMarker(for: id) == .absent,
      "a marker means \"never replay\" — the opposite of retaining for a future launch")
  }

  @Test("scan excludes a .final-marked spool from replay and retries cleanup, not a fresh decision")
  func scanRetriesAMarkedForDiscardSurvivor() async throws {
    let h = Self.makeHarness()
    let id = "marked-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    try h.spoolStore.writeDiscardMarker(for: id)

    await h.coordinator.scanAndRecover()

    #expect(h.replayer.replayedIDs.isEmpty, "a committed discard decision vetoes replay")
    await Self.awaitKeyDeleted(h.keyStore, id: id)
    #expect(
      !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "the retry actually deletes — this is cleanup, not a stall")
  }

  @Test("scan excludes an .interruptedTemp-marked spool from replay too")
  func scanRetriesAnInterruptedMarkerSurvivor() async throws {
    let h = Self.makeHarness()
    let id = "interrupted-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    let tmp = h.spoolStore.directoryURL.appendingPathComponent(
      ".\(id).\(RecoveryConstants.discardMarkerFileExtension).tmp")
    try Data([0x31]).write(to: tmp)

    await h.coordinator.scanAndRecover()

    #expect(
      h.replayer.replayedIDs.isEmpty,
      "an interrupted marker write is evidence of a committed decision, not absence of one")
    await Self.awaitKeyDeleted(h.keyStore, id: id)
  }

  @Test("an unreadable discard marker defers a listed spool without deleting it")
  func unreadableDiscardMarkerDefersRealCandidate() async throws {
    let h = Self.makeHarness()
    let id = "unreadable-marker"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    let marker = h.spoolStore.directoryURL.appendingPathComponent("\(id).discard")
    try FileManager.default.createSymbolicLink(
      atPath: marker.path, withDestinationPath: marker.lastPathComponent)
    #expect(try h.spoolStore.listSpoolSessionIDs().contains(id))
    #expect(h.spoolStore.hasDiscardMarker(for: id) == .unreadable)
    await h.coordinator.scanAndRecover()
    await (try #require(h.coordinator.markerSweepForTesting)).value
    #expect(h.replayer.replayedIDs.isEmpty)
    #expect(try h.spoolStore.listSpoolSessionIDs().contains(id))
    #expect((try? h.keyStore.retrieve(for: id)) != nil)
  }

  @Test("a genuine unmarked crash-orphan still reaches recovery (positive control)")
  func unmarkedOrphanStillReplays() async throws {
    let h = Self.makeHarness()
    let id = "unmarked-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    h.replayer.outcomeByDefault = .recovered

    await h.coordinator.scanAndRecover()

    #expect(
      h.replayer.replayedIDs == [id],
      "the marker veto must not accidentally block ordinary recovery")
  }

  @Test("marker-only-survivor sweep retires an orphaned marker with no matching spool")
  func markerOnlySurvivorSweepRetires() async throws {
    let h = Self.makeHarness()
    let id = "orphan-marker-\(UUID().uuidString)"
    try h.spoolStore.writeDiscardMarker(for: id)
    // No `.ewrec` file for this id at all — a marker-only survivor.

    await h.coordinator.scanAndRecover()
    await (try #require(h.coordinator.markerSweepForTesting)).value

    #expect(h.spoolStore.hasDiscardMarker(for: id) == .absent)
  }

  @Test(
    "marker-only-survivor sweep SKIPS a session still pending in this launch (lifetime gate)")
  func markerOnlySurvivorSweepRespectsLifetimeGate() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    let id = armed.recoverySessionID
    // Disposition arrives (marker-write begins) but the writer never acks —
    // this session stays in `pendingSessions` indefinitely, exactly the
    // "pending writer, marker maybe written, no .ewrec yet" case the lifetime
    // gate exists to distinguish from a genuine survivor.
    let disposal = h.coordinator.requestDisposal(
      recoverySessionID: id, disposition: .destroy(.durableSave))
    await Self.awaitMarker(h.spoolStore, id: id, expected: .final)

    await h.coordinator.scanAndRecover()
    await (try #require(h.coordinator.markerSweepForTesting)).value

    #expect(
      h.spoolStore.hasDiscardMarker(for: id) == .final,
      "still pending in this launch — the sweep must not touch it")
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await disposal.value
  }

  @Test("a cleanup retry preserves a previously committed discard decision")
  func retryKeepsPreviouslyCommittedEvidence() async throws {
    struct UnlinkFailure: Error {}
    struct MarkerRewriteFailure: Error {}
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    h.coordinator.destructionSpoolDeleteForTesting = { _ in throw UnlinkFailure() }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value
    #expect(h.spoolStore.hasDiscardMarker(for: id) == .final)
    #expect((try? h.keyStore.retrieve(for: id)) != nil)

    h.coordinator.destructionMarkerWriteForTesting = { _ in throw MarkerRewriteFailure() }
    await h.coordinator.scanAndRecover()
    await h.coordinator.awaitDiscardOperationsForTesting()
    #expect(h.replayer.replayedIDs.isEmpty)
    #expect(
      (try? h.keyStore.retrieve(for: id)) != nil,
      "a failed refresh cannot erase the proof from the prior successful commit")
    #expect(h.spoolStore.hasDiscardMarker(for: id) == .final)
  }

  @Test("marker-only retry completes cleanup of sidecars retained after failed audio sync")
  func markerOnlyRetryFinishesRetainedSidecars() async throws {
    struct SyncFailure: Error {}
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    try h.spoolStore.writeAttemptMarker(for: id)
    h.coordinator.destructionSpoolDeleteForTesting = { sessionID in
      try FileManager.default.removeItem(at: h.spoolStore.spoolURL(for: sessionID))
      throw SyncFailure()
    }
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    await h.coordinator.handleHistorySaveFailed(recoverySessionID: id)?.value
    #expect(try h.spoolStore.listSpoolSessionIDs().isEmpty)
    #expect(h.spoolStore.hasAttemptMarker(for: id))
    #expect(h.spoolStore.hasDiscardMarker(for: id) == .final)
    #expect((try? h.keyStore.retrieve(for: id)) != nil)

    h.coordinator.destructionSpoolDeleteForTesting = nil
    await h.coordinator.scanAndRecover()
    await (try #require(h.coordinator.markerSweepForTesting)).value
    #expect(!h.spoolStore.hasAttemptMarker(for: id))
    #expect(h.spoolStore.hasDiscardMarker(for: id) == .absent)
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
    #expect(h.replayer.replayedIDs.isEmpty)
  }

  // MARK: - Launch scan + recover

  @Test("scan replays every recoverable orphan, gate ends cleared")
  func scanReplaysOrphans() async throws {
    let h = Self.makeHarness()
    let ids = ["a-\(UUID().uuidString)", "b-\(UUID().uuidString)"]
    for id in ids { try Self.writeSpool(h.spoolStore, id) }
    await h.coordinator.scanAndRecover()
    #expect(Set(h.replayer.replayedIDs) == Set(ids))
    #expect(h.replayer.isRecoveringDuringReplay.allSatisfy { $0 }, "gate held during each replay")
    #expect(!h.coordinator.isRecovering, "defer clears the gate on completion (R1)")
  }

  @Test("no orphans ⇒ no replay, gate never set")
  func scanNoOrphans() async {
    let h = Self.makeHarness()
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty)
    #expect(!h.coordinator.isRecovering)
  }

  @Test("dedup: an orphan already in History is deleted WITHOUT re-transcribing")
  func scanDedupsAlreadySaved() async throws {
    let saved = "saved-\(UUID().uuidString)"
    let fresh = "fresh-\(UUID().uuidString)"
    let h = Self.makeHarness(existing: [saved])
    try Self.writeSpool(h.spoolStore, saved)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: saved)
    try Self.writeSpool(h.spoolStore, fresh)
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [fresh], "saved id deduped, not replayed")
    // #1807 round-2: the delete now waits for marker persistence first (not
    // synchronous with `scanAndRecover()` returning) — poll for it.
    await Self.awaitSpoolGone(h.spoolStore, id: saved)
    #expect(
      !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: saved).path),
      "deduped orphan deleted")
  }

  @Test("scan PROTECTS the live armed session (never replays it)")
  func scanProtectsArmed() async throws {
    let h = Self.makeHarness()
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    try Self.writeSpool(h.spoolStore, armed.recoverySessionID)
    let orphan = "orphan-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, orphan)
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [orphan])
    #expect(
      FileManager.default.fileExists(
        atPath: h.spoolStore.spoolURL(for: armed.recoverySessionID).path),
      "armed live session's spool survives the scan")
  }

  @Test("contention guard: a live dictation defers recovery (no replay, gate stays off)")
  func scanDefersWhenDictationActive() async throws {
    let h = Self.makeHarness(dictationActive: true)
    try Self.writeSpool(h.spoolStore, "orphan-\(UUID().uuidString)")
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "never run the shared engine during a live take")
    #expect(!h.coordinator.isRecovering)
  }

  @Test("gate ends cleared even when every orphan fails (defer backstop, R1)")
  func scanGateClearedOnAllFailures() async throws {
    let h = Self.makeHarness()
    h.replayer.outcomeByDefault = .failed(.unrecoverable)
    try Self.writeSpool(h.spoolStore, "orphan-\(UUID().uuidString)")
    await h.coordinator.scanAndRecover()
    #expect(!h.coordinator.isRecovering)
  }

  // MARK: - #1707 Phase 3: nextLaunchOnlyRecoveryIDs

  // MARK: - #2648 the shared ASR-and-polish resource

  /// A replay runs the same polish server a file import does
  /// (`RecoveryTextProcessor.swift:62`), so recovery has to take the same
  /// one-workload claim. While an import holds it, the orphan stays on disk and
  /// the next scan retries — exactly what the two contention guards beside it
  /// already do for a live dictation and an engine switch.
  ///
  /// **When this fails, an import and a crash replay run on one inference slot
  /// at the same time**, and the user's recovered take comes back unpolished
  /// while the import's parts queue behind it.
  @Test("a replay defers while another workload holds the shared engine")
  func replayDefersWhileTheSharedEngineIsHeld() async throws {
    let h = Self.makeHarness()
    let orphanID = "held-engine-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, orphanID)
    guard case .granted(let importToken) = h.engineLease.admit(.fileImport) else {
      Issue.record("a fresh lease refused the first claim")
      return
    }

    await h.coordinator.scanAndRecover()

    #expect(h.replayer.replayedIDs.isEmpty, "no replay may start while the engine is held")
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: orphanID).path),
      "a deferred orphan stays on disk")

    // And it is a deferral, not a discard: once the import finishes, the next
    // scan picks the same orphan up.
    #expect(h.engineLease.release(importToken))
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [orphanID])
  }

  /// The claim is handed back when the item finishes, or the first crash replay
  /// after launch would block every dictation for the life of the app.
  @Test("a finished replay hands the shared engine back")
  func aFinishedReplayReleasesTheSharedEngine() async throws {
    let h = Self.makeHarness()
    let orphanID = "release-after-replay-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, orphanID)

    await h.coordinator.scanAndRecover()

    #expect(h.replayer.replayedIDs == [orphanID], "the fixture must actually replay")
    #expect(h.engineLease.isBusy == false, "a finished replay left the shared engine claimed")
  }

  /// #1740 narrowed this to ONE case: `.failed(.saveMarkerClearFailed)` no longer
  /// exists, and launch-replay `.failed(.save)` now DELETES and relies on its
  /// committed marker rather than on this set.
  @Test(".deferredMarkerClearFailed retains AND suppresses the same-launch rescan")
  func deferredMarkerClearFailedStillSuppressedWithinLaunch() async throws {
    let h = Self.makeHarness()
    let deferredID = "deferred-markerfail-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, deferredID)
    h.replayer.outcomeByID[deferredID] = .deferredMarkerClearFailed
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [deferredID])
    // RETAINS — no ASR ran, so the attempt is unspent.
    #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: deferredID).path))
    // A same-launch rescan (the SAME coordinator instance) must not re-attempt it.
    h.replayer.replayedIDs = []
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "id suppressed on this instance's rescan")
  }

  @Test("a live failure deletes its spool, so a same-launch scan finds nothing to replay (#1755)")
  func liveFailureDeletedNothingForSameSessionRescan() async throws {
    // #1755 rewrite of the PR #1732 retention test: `.failed` now DELETES —
    // the launch/wake scan has nothing left to replay, which removes the
    // same-launch race population at the source instead of suppressing it.
    let h = Self.makeHarness()
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    let task = h.coordinator.handleRecordingEndedWithoutDurableSave(
      recoverySessionID: id, ending: .failed)
    let unwrapped = try #require(task, ".failed now returns destruction work")
    await unwrapped.value
    #expect(
      !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "the live failure's spool is gone")
    // A direct same-launch scan attempts nothing — the population is empty.
    await h.coordinator.scanAndRecover()
    #expect(
      h.replayer.replayedIDs.isEmpty,
      "nothing remains for the same-launch scan to replay")
  }

  @Test("a FRESH coordinator instance (a genuine new launch) starts with an empty suppression set")
  func freshInstanceStartsEmpty() async throws {
    let h = Self.makeHarness()
    let id = "newlaunch-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    h.replayer.outcomeByID[id] = .deferredMarkerClearFailed
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [id])
    // A genuinely NEW launch constructs a fresh coordinator (and fresh
    // replayer) — the suppression set is per-instance, not persisted.
    let h2 = Self.makeHarness()
    try Self.writeSpool(h2.spoolStore, id)
    h2.replayer.outcomeByDefault = .recovered
    await h2.coordinator.scanAndRecover()
    #expect(
      h2.replayer.replayedIDs == [id], "a fresh instance re-attempts a previously-suppressed id")
  }

  // MARK: - #1707 Phase 3 §3.1: live-dictation-preempts-recovery-between-items

  @Test(
    "a pending live-start signal observed mid-scan yields the engine BETWEEN items — item 2 is never attempted"
  )
  func pendingLiveStartYieldsBetweenItems() async throws {
    let h = Self.makeHarness()
    let first = "first-\(UUID().uuidString)"
    let second = "second-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, first)
    try Self.writeSpool(h.spoolStore, second)
    // Simulate `RecordingStarter`'s refusal path firing WHILE item 1 replays.
    h.replayer.onReplay = { [coordinator = h.coordinator] id in
      if id == first { coordinator.pendingLiveStartSignal = true }
    }
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [first], "item 2 never attempted — the scan yielded first")
    #expect(!h.coordinator.isRecovering, "the gate is clear after yielding")
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: second).path),
      "the un-attempted second orphan stays on disk for the next trigger")
  }

  @Test(
    "a live-start signal observed during the LAST item's replay still yields — a concurrent wake-up does not immediately reclaim the engine"
  )
  func pendingLiveStartYieldsAfterFinalItem() async throws {
    // GitHub cloud review, PR #1732: the top-of-loop guard only catches a
    // live-start signal if there is a NEXT item to check it before. A signal
    // arriving during the LAST item's replay had no such checkpoint, so if an
    // UNRELATED wake-up cause also fires during that same window (setting
    // `pendingRescan`, coalesced since a scan is already in progress),
    // `drainPendingRescan()` would immediately run another pass — whose own
    // per-pass reset clears the signal and reclaims the engine right after
    // refusing the user's press, before their retry gets a chance.
    let h = Self.makeHarness()
    let first = "first-\(UUID().uuidString)"
    let second = "second-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, first)
    try Self.writeSpool(h.spoolStore, second)
    // `second` must stay on disk so an improper immediate re-pass could
    // (incorrectly) rediscover and re-attempt it. #1740 made `.failed(.save)`
    // DELETE, so this fixture now uses `.deferred` — an outcome where no ASR
    // ran, which is the only remaining class that retains.
    h.replayer.outcomeByID[second] = .deferred
    h.replayer.onReplay = { [coordinator = h.coordinator] id in
      if id == second {
        coordinator.pendingLiveStartSignal = true
        // Simulate an unrelated wake-up cause firing in the same window.
        coordinator.requestRecoveryRecheck()
      }
    }
    await h.coordinator.scanAndRecover()
    #expect(
      h.replayer.replayedIDs == [first, second],
      "each real orphan attempted exactly once — no improper immediate re-pass")
    #expect(!h.coordinator.isRecovering, "the gate is clear after yielding")
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: second).path),
      "the retained second orphan stays on disk for the next real trigger")
  }

  @Test(
    "a fresh record-press queued exactly at the item boundary gets a genuine scheduling turn before the next item re-claims the engine (GitHub cloud review, PR #1732)"
  )
  func freshPressAtItemBoundaryGetsScheduledBeforeNextClaim() async throws {
    // Between one item's `defer` (isRecovering -> false) and the next item's
    // own claim, nothing suspended in the OLD code — so a record-press Task
    // queued exactly then never got an actual scheduling turn to observe
    // `isRecovering == false` (Swift's MainActor only switches tasks at a
    // real suspension point). The fix adds `await Task.yield()` at the top
    // of each iteration so such a press gets its turn first. Modeled here as
    // a Task spawned during item 1's replay that flips `isDictationActive`
    // — simulating a live press that mints its own session — with NO
    // internal yield of its own, so it is immediately ready to run the
    // moment the coordinator's own Task next suspends.
    let h = Self.makeHarness()
    let first = "first-\(UUID().uuidString)"
    let second = "second-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, first)
    try Self.writeSpool(h.spoolStore, second)
    h.replayer.onReplay = { [dictationActiveBox = h.dictationActiveBox] id in
      if id == first {
        Task { @MainActor in
          dictationActiveBox.value = true
        }
      }
    }
    await h.coordinator.scanAndRecover()
    #expect(
      h.replayer.replayedIDs == [first],
      "item 2 must never be attempted — the queued press's Task got a real turn at the yield and minted its own session before item 2's claim"
    )
    #expect(!h.coordinator.isRecovering, "the gate is clear after deferring")
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: second).path),
      "the un-attempted second orphan stays on disk for the next trigger")
  }

  @Test("pendingLiveStartSignal is cleared entering the next fresh scan pass")
  func pendingLiveStartClearedOnNextPass() async throws {
    let h = Self.makeHarness()
    let first = "first-\(UUID().uuidString)"
    let second = "second-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, first)
    try Self.writeSpool(h.spoolStore, second)
    // `first` must still be on disk for pass 2, isolating the assertion to the
    // signal-clearing behaviour. #1740 made `.failed(.save)` DELETE, so this
    // fixture uses `.deferred` — no ASR ran, so it retains and is not
    // suppressed (only `.deferredMarkerClearFailed` is next-launch-only).
    h.replayer.outcomeByID[first] = .deferred
    h.replayer.onReplay = { [coordinator = h.coordinator] id in
      if id == first { coordinator.pendingLiveStartSignal = true }
    }
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs == [first])
    // A later wake-up (e.g. the live dictation ending) triggers a fresh pass.
    // The stale signal from the PRIOR pass must not spuriously yield this one.
    h.replayer.onReplay = nil
    h.replayer.replayedIDs = []
    await h.coordinator.scanAndRecover()
    #expect(
      Set(h.replayer.replayedIDs) == Set([first, second]),
      "a fresh pass re-attempts both remaining orphans — the prior signal is cleared, not stale")
  }

  // MARK: - #1707 Phase 3 §3.2: EngineRecoveryGate integration

  @Test("once the held mutation releases, requestRecoveryRecheck() lets the deferred scan succeed")
  func gateReleaseThenRequestRecheckSucceeds() async throws {
    let gate = EngineRecoveryGate()
    let h = Self.makeHarness(
      recoveryEngineClaim: .live(
        tryBegin: { gate.tryBeginRecovery() }, end: { gate.endRecovery() }))
    #expect(gate.tryBeginMutation())
    let id = "orphan-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    await h.coordinator.scanAndRecover()
    #expect(h.replayer.replayedIDs.isEmpty, "denied while the mutation is held")
    // The mutation releases — recovery was owed a retry (§3.2's `recoveryRetryOwed`).
    #expect(gate.endMutation() == true)
    h.coordinator.requestRecoveryRecheck()
    // `requestRecoveryRecheck()` spawns its drain asynchronously — poll the
    // real signal (`replayedIDs` becoming non-empty), backing off between
    // checks rather than waiting a fixed duration.
    for _ in 0..<200 where h.replayer.replayedIDs.isEmpty {
      try? await Task.sleep(for: .milliseconds(5))  // settle: bounded poll backoff, not a fixed wait
    }
    #expect(h.replayer.replayedIDs == [id], "the deferred scan succeeded once the gate opened")
  }

  @Test("single-flight: a scan started while another is in-flight is rejected")
  func scanSingleFlight() async throws {
    let h = Self.makeHarness()
    let id = "orphan-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    h.replayer.suspendFirstReplay = true
    // Start the first scan; it suspends mid-replay (gate held), so it is genuinely
    // in-flight when the second scan runs.
    let first = Task { await h.coordinator.scanAndRecover() }
    while h.replayer.gateContinuation == nil { await Task.yield() }
    // A second scan now must be rejected by the single-flight guard.
    await h.coordinator.scanAndRecover()
    // Release the first scan and let it finish.
    h.replayer.gateContinuation?.resume()
    await first.value
    #expect(h.replayer.replayedIDs == [id], "orphan replayed exactly once")
  }

  // MARK: - Discard

  /// **The WIRE, which nothing reached** (#2356).
  ///
  /// The two halves of Discard were both covered and the line between them was
  /// not. `discardDuringRecovery` below drives `discardActiveRecovery()`
  /// directly; `RecordingStarterStartPathTests.discardInvokesRecoveryOwner`
  /// builds its own `RecoveryAccess` with a probe closure. So the composition
  /// root's binding — the one line that joins the button to its owner — was the
  /// single site no test named, and replacing it with `{}` left every suite
  /// green.
  ///
  /// What that costs a user: crash recovery holds the engine, they press
  /// Discard, and nothing happens. The notice goes away and recovery does not.
  ///
  /// This enters through `RecoveryWiring.access`, which the app itself
  /// calls, rather than through a hand-built one. All five seams are asserted
  /// rather than only Discard, because the slot binds them together and any one
  /// of them could be cut the same way.
  @Test("the composition root binds all five recovery seams to the real coordinator")
  func theCompositionRootBindsTheRecoverySeams() async throws {
    let h = Self.makeHarness()
    let access = await RecoveryWiring.access(binding: h.coordinator)

    #expect(
      await !access.isRecovering(),
      "isRecovering is not reading the coordinator: nothing is recovering yet")

    // **makeDirective, taken BOTH ways**, because a seam replaced by a constant
    // `nil` passes an off-only check and a seam replaced by a constant directive
    // passes an on-only one. Off and on differ here, so neither constant survives.
    #expect(
      await access.makeDirective(
        Self.freshSettings(crashRecoveryEnabled: false), .parakeet, false,
        .singleModel(for: .none), "", true) == nil,
      "makeDirective is not reading the coordinator: recovery is off, so there is no directive")
    let armed = try #require(
      await access.makeDirective(
        Self.freshSettings(crashRecoveryEnabled: true), .whisper, true,
        .singleModel(for: .none), "", true),
      "makeDirective is not reading the coordinator: recovery is on and it armed nothing")
    #expect(
      try h.keyStore.retrieve(for: armed.recoverySessionID) != nil,
      "the armed directive's key was never stored, so this is not the coordinator's directive")

    // **cleanupArm, observed by its EFFECT**, since the seam discards the Task
    // the coordinator returns. The spool for an aborted arm must be gone.
    // #1807 (§C): reuses `armed.recoverySessionID` — the join now requires a
    // REAL admitted id (`requestDisposal`/`acknowledgeWriterQuiescent` refuse
    // to manufacture an entry for one they don't recognize, round-2
    // correction, Codex chunk-2 review finding 2) — see `armRealSession`'s
    // doc for the general pattern this test inlines against `armed` instead.
    let aborted = armed.recoverySessionID
    try Self.writeSpool(h.spoolStore, aborted)
    await access.cleanupArm(aborted)
    for _ in 0..<100_000
    where FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: aborted).path) {
      await Task.yield()
    }
    #expect(
      !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: aborted).path),
      "cleanupArm is not reaching the coordinator: the aborted arm's spool is still on disk")

    let id = "wire-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.replayer.suspendFirstReplay = true
    let scan = Task { await h.coordinator.scanAndRecover() }
    while h.replayer.gateContinuation == nil { await Task.yield() }

    #expect(
      await access.isRecovering(),
      "isRecovering is not reading the coordinator: a replay holds the engine")

    #expect(h.coordinator.offeredDiscard == nil)
    let control = try #require(await access.offerDiscardForBlockedStart())
    #expect(
      h.coordinator.pendingLiveStartSignal,
      "signalPendingLiveStart is not reaching the coordinator")

    #expect(await control.perform())
    #expect(await control.perform() == false)
    #expect(h.coordinator.offeredDiscard == nil)
    #expect(
      h.resetEngineCount.value == 1,
      "Discard reached nobody — the button is bound to something that is not the coordinator")

    h.replayer.gateContinuation?.resume()
    await scan.value
    #expect(!h.coordinator.isRecovering, "the gate never cleared after the discard")
  }

  @Test("Discard mid-recovery bumps the generation, frees the gate, and deletes the orphan")
  func discardDuringRecovery() async throws {
    let h = Self.makeHarness()
    let id = "orphan-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    // Simulate the user hitting Discard WHILE this orphan is mid-replay.
    h.replayer.onReplay = { [coordinator = h.coordinator] _ in
      let control = RecoveryWiring.access(binding: coordinator).offerDiscardForBlockedStart()
      #expect(control?.perform() == true)
    }
    await h.coordinator.scanAndRecover()
    // The replay saw the post-discard generation bump → reported aborted.
    #expect(h.replayer.abortedSeen == [true], "isAborted read true after Discard bumped generation")
    #expect(!h.coordinator.isRecovering, "gate cleared")
    #expect(h.resetEngineCount.value == 1, "Discard hard-reset the shared engine")
    // #1807 round-2: the delete now waits for marker persistence first (not
    // synchronous with `scanAndRecover()` returning) — poll for it.
    await Self.awaitSpoolGone(h.spoolStore, id: id)
    #expect(
      !FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "Discard deleted the orphan the user was waiting on")
  }

  @Test("Discard resets the engine; the gate clears when the replay returns (founder fix + r6 P2)")
  func discardResetsEngineAndClearsGateWhenReplayReturns() async throws {
    let h = Self.makeHarness()
    let id = "inflight-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    h.replayer.suspendFirstReplay = true
    // The replay is genuinely in flight (suspended) — modelling the shared engine
    // still busy (e.g. the in-process backend whose transcribe can't be killed).
    let first = Task { await h.coordinator.scanAndRecover() }
    while h.replayer.gateContinuation == nil { await Task.yield() }
    #expect(h.coordinator.isRecovering, "gate closed while the replay holds the engine")

    let control = try #require(RecoveryWiring.access(binding: h.coordinator).offerDiscardForBlockedStart())
    #expect(control.perform())

    // Discard hard-resets the engine immediately. The gate stays closed until the
    // replay returns — so a backend whose work the reset can't kill never contends
    // (r6 P2). (For the default out-of-process engine the reset kills the call, so
    // the replay returns almost at once and this window is ~instant in production.)
    #expect(h.resetEngineCount.value == 1, "Discard hard-reset the engine")
    #expect(h.coordinator.isRecovering, "gate stays closed until the engine is actually free")
    h.replayer.gateContinuation?.resume()
    await first.value
    #expect(!h.coordinator.isRecovering, "gate opens once the replay returns (engine free)")
  }

  @Test("scan sweeps a key-only orphan (a key whose spool was never written, P2)")
  func scanSweepsKeyOnlyOrphan() async throws {
    let h = Self.makeHarness()
    let id = "keyonly-\(UUID().uuidString)"
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: id)
    // No spool file for this id — the spool scan can't see it.
    await h.coordinator.scanAndRecover()
    // The sweep is detached; wait briefly for it to drain.
    for _ in 0..<200 where (try? h.keyStore.retrieve(for: id)) != nil {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: id) }
    #expect(h.replayer.replayedIDs.isEmpty, "no spool ⇒ nothing to replay")
  }

  @Test("the key-only sweep PROTECTS the live armed session's key (P2 race-safety)")
  func keySweepProtectsArmedKey() async throws {
    let h = Self.makeHarness()
    // A live recording armed but no spool yet (the helper hasn't written a frame).
    let armed = try #require(
      await h.coordinator.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true))
    // A genuine key-only orphan from a prior run.
    let orphan = "orphan-\(UUID().uuidString)"
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: orphan)
    await h.coordinator.scanAndRecover()
    for _ in 0..<200 where (try? h.keyStore.retrieve(for: orphan)) != nil {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: orphan) }
    #expect(
      (try? h.keyStore.retrieve(for: armed.recoverySessionID)) != nil,
      "the live armed recording's key must survive the sweep (else it's unrecoverable)")
  }

  @Test("key sweep protects a FAILURE spool that appeared AFTER the scan snapshot (r4 P2)")
  func keySweepProtectsLateFailureSpool() async throws {
    let h = Self.makeHarness()
    let recoverable = "orphan-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, recoverable)
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: recoverable)
    // A key-only orphan that the sweep WILL delete — its disappearance signals the
    // detached sweep has run, so the assertions below aren't racing it.
    let sentinel = "sentinel-\(UUID().uuidString)"
    try h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: sentinel)
    // During the recoverable orphan's replay, simulate a NEW recording that armed
    // and ended at a FAILURE terminal — its spool + key appear AFTER the scan's
    // spool snapshot. The stale-snapshot sweep would delete its key; the fresh
    // re-list must protect it.
    let lateFailure = "late-failure-\(UUID().uuidString)"
    h.replayer.onReplay = { _ in
      try? Data([9]).write(to: h.spoolStore.spoolURL(for: lateFailure))
      try? h.keyStore.store(keyData: RecoveryKeyStore.makeKey(), for: lateFailure)
    }
    await h.coordinator.scanAndRecover()
    for _ in 0..<200 where (try? h.keyStore.retrieve(for: sentinel)) != nil {
      try? await Task.sleep(for: .milliseconds(5))
    }
    #expect(throws: RecoveryKeyStoreError.notFound) { try h.keyStore.retrieve(for: sentinel) }
    #expect(
      (try? h.keyStore.retrieve(for: lateFailure)) != nil,
      "a failure spool retained after the scan snapshot keeps its key (else undecryptable)")
  }

  @Test("an old menu command cannot discard a later attempt on the very same spool")
  func discardOfferDoesNotFollowARetry() async throws {
    let h = Self.makeHarness()
    let id = "retry-\(UUID().uuidString)"
    try Self.writeSpool(h.spoolStore, id)
    h.replayer.outcomeByDefault = .deferred
    let access = RecoveryWiring.access(binding: h.coordinator)
    var controls: [RecoveryDiscardControl] = []
    var ended: [RecoveryDiscardOffer] = []
    h.coordinator.onDiscardOfferEnded = { ended.append($0) }
    h.replayer.onReplay = { _ in
      #expect(h.coordinator.offeredDiscard == nil)
      if let control = access.offerDiscardForBlockedStart() { controls.append(control) }
      if controls.count == 2 {
        #expect(controls[0].perform() == false)
        #expect(h.resetEngineCount.value == 0)
        #expect(FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path))
        #expect(controls[1].perform())
      }
    }
    await h.coordinator.scanAndRecover()
    let first = try #require(controls.first)
    #expect(first.perform() == false)
    await h.coordinator.scanAndRecover()
    #expect(controls.count == 2 && ended.count == 2)
    #expect(ended == controls.compactMap(\.offer))
    #expect(ended.first != ended.last)
    #expect(h.resetEngineCount.value == 1)
  }

  @Test("Discard is a no-op when nothing is recovering")
  func discardNoopWhenIdle() {
    let h = Self.makeHarness()
    #expect(RecoveryWiring.access(binding: h.coordinator).offerDiscardForBlockedStart() == nil)
    #expect(h.resetEngineCount.value == 0)
    #expect(h.coordinator.isRecovering == false)
  }

  @Test("a key-store failure leaves nothing armed")
  func storeFailureLeavesNothingArmed() async throws {
    let parentFile = TestTemporaryDirectory.url
      .appendingPathComponent("ew-key-parent-\(UUID().uuidString)")
    try Data([0]).write(to: parentFile)
    let unwritableDir = parentFile.appendingPathComponent("keys", isDirectory: true)
    let keyStore = RecoveryKeyStore(backend: .file, fileDirectory: unwritableDir)
    let spoolDir = Self.tempDir()
    let replayer = FakeReplayer(isRecoveringProbe: { false })
    let coordinator = RecoveryCoordinator(
      keyStore: keyStore,
      makeSpoolStore: { RecoverySpoolStore(directory: spoolDir) },
      replayer: replayer,
      existingRecoveryIDs: { [] },
      isDictationActive: { false },
      recoveryEngineClaim: .alwaysAllowedForTesting,
      // #2648: this row is about a failing key store, not admission.
      engineAdmission: .alwaysAllowedForTesting)
    let result = await coordinator.makeDirective(
      settings: Self.freshSettings(crashRecoveryEnabled: true),
      backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    #expect(result == nil, "a failed durable key store disables recovery for the take")
    #expect(
      coordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: nil, ending: .discarded) == nil)
  }
  // MARK: - #1755 chunk 4 — deletion-failure breadcrumb matrix

  /// The exact breadcrumb shape the deletion-failure seam records.
  struct Crumb: Equatable {
    let stage: String
    let message: String
    let data: [String: String]
  }

  private final class CrumbLog {
    var crumbs: [Crumb] = []
  }

  /// Lock-protected fired-or-waiting one-shot: whichever of signal()/wait()
  /// runs first, the waiter resumes exactly once. Race-safe by construction.
  private final class OneShotSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var waiter: CheckedContinuation<Void, Never>?
    func signal() {
      let resumable: CheckedContinuation<Void, Never>? = lock.withLock {
        if fired { return nil }
        fired = true
        let w = waiter
        waiter = nil
        return w
      }
      resumable?.resume()
    }
    func wait() async {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        let resumeNow: Bool = lock.withLock {
          if fired { return true }
          waiter = c
          return false
        }
        if resumeNow { c.resume() }
      }
    }
  }

  /// Lock-safe counter for the key-delete seam, which runs OFF the MainActor
  /// inside the detached destruction task. Awaiting that task proves the
  /// increment completed — no scheduling hops.
  private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  // Best-effort deletion stays best-effort (no retries, no escapes). §D2
  // changes what "best-effort" means for the key: a real armed session's
  // discard marker commits durably, so a spool (audio) failure now lands on
  // the RETAIN cell — the key delete is never even attempted — rather than
  // running unconditionally as it did before chunk 4.
  @Test(
    "live-ending destruction: 2×2 spool/key failure matrix — key retained (not attempted) exactly when audio removal fails with a committed marker",
    arguments: [false, true], [false, true])
  func deletionFailureMatrix(spoolFails: Bool, keyFails: Bool) async throws {
    let harness = Self.makeHarness()
    let coordinator = harness.coordinator
    let log = CrumbLog()
    let spoolAttempts = Box(0)
    let keyAttempts = AtomicCounter()
    struct InjectedDeleteFailure: Error {}
    coordinator.destructionSpoolDeleteForTesting = { _ in
      spoolAttempts.value += 1
      if spoolFails { throw InjectedDeleteFailure() }
    }
    coordinator.destructionKeyDeleteForTesting = { _ in
      keyAttempts.increment()
      if keyFails { throw InjectedDeleteFailure() }
    }
    coordinator.deletionFailureBreadcrumbForTesting = { stage, message, data in
      log.crumbs.append(Crumb(stage: stage, message: message, data: data))
    }

    // Drive the REAL live-ending destruction route with a delete-class ending.
    let matrixID = try await Self.armRealSession(harness)
    coordinator.acknowledgeWriterQuiescent(recoverySessionID: matrixID)
    let task = coordinator.handleRecordingEndedWithoutDurableSave(
      recoverySessionID: matrixID, ending: .discarded)
    let unwrapped = try #require(task, "a delete-class ending must return the detached work")
    // Awaiting the destruction task IS the completion proof: the key attempt
    // increments inline and the key-failure breadcrumb's MainActor emission is
    // awaited inside the task before it finishes.
    await unwrapped.value

    #expect(spoolAttempts.value == 1, "spool attempt exactly once")

    if spoolFails {
      // §D2 RETAIN cell: a real armed session's marker commits durably, so a
      // failed audio removal keeps the key rather than attempting its delete.
      #expect(
        keyAttempts.value == 0, "audio removal failed with a committed marker: key never attempted")
      #expect(
        log.crumbs.count == 1,
        "only the spool failure breadcrumb — keyFails is moot, no attempt was made")
      #expect(
        log.crumbs.contains(
          Crumb(
            stage: "recovery", message: "deletion_failed",
            data: ["component": "spool", "source": "live_ending"])),
        "exact spool failure breadcrumb")
    } else {
      #expect(keyAttempts.value == 1, "audio removal succeeded: key delete attempted normally")
      let expectedCount = keyFails ? 1 : 0
      #expect(
        log.crumbs.count == expectedCount, "a breadcrumb only if the key delete itself failed")
      if keyFails {
        #expect(
          log.crumbs.contains(
            Crumb(
              stage: "recovery", message: "deletion_failed",
              data: ["component": "key", "source": "live_ending"])),
          "exact key failure breadcrumb")
      }
    }
  }

  @Test("key-failure breadcrumb survives external coordinator ownership release")
  func keyFailureBreadcrumbSurvivesOwnershipRelease() async throws {
    // Finding r2-1/r3-1: prove the detached delete's STRONG capture delivers
    // the breadcrumb after every external reference is gone. Deterministic
    // protocol: gate the injected key delete AFTER it signals entry, await the
    // entry signal, nil every external strong reference, assert the weak
    // observer stays alive (the task owns the coordinator), release the gate
    // so the delete throws, await the task, assert the exact crumb.
    let log = CrumbLog()
    struct InjectedDeleteFailure: Error {}
    var harness: Harness? = Self.makeHarness()
    var coordinator: RecoveryCoordinator? = harness?.coordinator
    weak var observed = coordinator
    // Race-safe one-shot entry signal, created BEFORE destruction starts —
    // fired-or-waiting semantics make the ordering safe whichever thread wins
    // (r4 ordering).
    let entry = OneShotSignal()
    let gate = DispatchSemaphore(value: 0)
    coordinator?.destructionSpoolDeleteForTesting = { _ in }
    coordinator?.destructionKeyDeleteForTesting = { _ in
      entry.signal()
      gate.wait()  // released by the test after ownership is dropped — a signal, not a clock
      throw InjectedDeleteFailure()
    }
    coordinator?.deletionFailureBreadcrumbForTesting = { stage, message, data in
      log.crumbs.append(Crumb(stage: stage, message: message, data: data))
    }
    // #1807 (§C): real admission — see `armRealSession`'s doc. Armed directly
    // against `coordinator` (not via the helper) since this test tracks it as
    // a separately-nilled optional.
    let lifetimeID = try #require(
      await coordinator?.makeDirective(
        settings: Self.freshSettings(crashRecoveryEnabled: true),
        backendType: .parakeet, supportsLanguageDetection: false,
        polishModel: .singleModel(for: .none), polishWireModel: "", fixLearnedWords: true)
    ).recoverySessionID
    coordinator?.acknowledgeWriterQuiescent(recoverySessionID: lifetimeID)
    let task = try #require(coordinator).handleRecordingEndedWithoutDurableSave(
      recoverySessionID: lifetimeID, ending: .discarded)
    let unwrapped = try #require(task)
    await entry.wait()  // entry — resumes immediately if it already fired
    harness = nil
    coordinator = nil
    #expect(observed != nil, "the detached task must own the coordinator while running")
    gate.signal()
    await unwrapped.value
    #expect(
      log.crumbs == [
        Crumb(
          stage: "recovery", message: "deletion_failed",
          data: ["component": "key", "source": "live_ending"])
      ],
      "the strong capture must deliver the breadcrumb after ownership release")
  }

  #if DEBUG
    // MARK: - #1755 chunk 6 — crash-boundary hook lockstep (coordinator side)

    private static func makeBoundaryController() -> CrashBoundaryFaultController {
      let dir = TestTemporaryDirectory.url
        .appendingPathComponent("ew-cb-coord-\(UUID().uuidString)", isDirectory: true)
      try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      return CrashBoundaryFaultController(
        armFilePath: dir.appendingPathComponent("arm").path,
        reachedFilePath: dir.appendingPathComponent("reached").path)
    }

    @Test("before_spool_delete fires before the spool attempt; release lets deletion proceed")
    func beforeSpoolDeleteHook() async throws {
      let h = Self.makeHarness()
      let controller = Self.makeBoundaryController()
      h.coordinator.crashBoundaryController = controller
      defer { controller.clear() }
      let spoolAttempted = AtomicCounter()
      let attemptsAtBoundary = AtomicCounter()
      h.coordinator.destructionSpoolDeleteForTesting = { _ in spoolAttempted.increment() }
      h.coordinator.destructionKeyDeleteForTesting = { _ in }
      controller.onPublishForTesting = { _ in
        // Publication callback fires synchronously at the hook, BEFORE the
        // spool attempt; record and release immediately (no polling).
        for _ in 0..<spoolAttempted.value { attemptsAtBoundary.increment() }
        controller.releaseHeldForTesting()
      }
      #expect(controller.arm(trialID: "cb1", boundary: .beforeSpoolDelete))

      // #1807 (§C): real admission — see `armRealSession`'s doc.
      let cbSpoolID = try await Self.armRealSession(h)
      h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: cbSpoolID)
      let task = h.coordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: cbSpoolID, ending: .failed)
      let unwrapped = try #require(task)
      await unwrapped.value

      #expect(controller.isReached(trialID: "cb1", boundary: .beforeSpoolDelete))
      #expect(attemptsAtBoundary.value == 0, "the boundary sits BEFORE the spool attempt")
      #expect(spoolAttempted.value == 1, "release lets the real attempt proceed")
    }

    @Test("before_key_delete fires inside the detached task before the key attempt")
    func beforeKeyDeleteHook() async throws {
      let h = Self.makeHarness()
      let controller = Self.makeBoundaryController()
      h.coordinator.crashBoundaryController = controller
      defer { controller.clear() }
      let keyAttempted = AtomicCounter()
      let attemptsAtBoundary = AtomicCounter()
      h.coordinator.destructionSpoolDeleteForTesting = { _ in }
      h.coordinator.destructionKeyDeleteForTesting = { _ in keyAttempted.increment() }
      controller.onPublishForTesting = { _ in
        for _ in 0..<keyAttempted.value { attemptsAtBoundary.increment() }
        controller.releaseHeldForTesting()
      }
      #expect(controller.arm(trialID: "cb2", boundary: .beforeKeyDelete))

      // #1807 (§C): real admission — see `armRealSession`'s doc.
      let cbKeyID = try await Self.armRealSession(h)
      h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: cbKeyID)
      let task = h.coordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: cbKeyID, ending: .failed)
      let unwrapped = try #require(task)
      await unwrapped.value

      #expect(controller.isReached(trialID: "cb2", boundary: .beforeKeyDelete))
      #expect(attemptsAtBoundary.value == 0, "the boundary sits BEFORE the key attempt")
      #expect(keyAttempted.value == 1, "release lets the real attempt proceed")
    }

    @Test(
      "destruction_api_return: key deletion gated across the API return; caller hook publishes after"
    )
    func destructionAPIReturnHookOrdering() async throws {
      let h = Self.makeHarness()
      let controller = Self.makeBoundaryController()
      h.coordinator.crashBoundaryController = controller
      defer { controller.clear() }
      let keyAttempted = AtomicCounter()
      h.coordinator.destructionSpoolDeleteForTesting = { _ in }
      // The key-delete seam SIGNALS entry so the gated schedule is provable
      // without any polling: the gate parks BEFORE the seam runs, so entry
      // never fires while gated.
      let keyEntered = OneShotSignal()
      h.coordinator.destructionKeyDeleteForTesting = { _ in
        keyAttempted.increment()
        keyEntered.signal()
      }
      // Observe the real detached key path REACHING the gate — `keyAttempted ==
      // 0` alone could mean the detached task simply has not started yet.
      let gateDecision = OneShotSignal()
      let gateDecisionLock = NSLock()
      nonisolated(unsafe) var keyWasGated: Bool?
      controller.onKeyDeleteGateDecisionForTesting = { decision in
        gateDecisionLock.withLock {
          if keyWasGated == nil { keyWasGated = decision }
        }
        gateDecision.signal()
      }
      #expect(controller.arm(trialID: "cb3", boundary: .destructionAPIReturn))

      // #1807 (§C): real admission — see `armRealSession`'s doc.
      let cbAPIID = try await Self.armRealSession(h)
      h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: cbAPIID)
      // The API must return while the key path is gated.
      let task = h.coordinator.handleRecordingEndedWithoutDurableSave(
        recoverySessionID: cbAPIID, ending: .failed)
      let unwrapped = try #require(task, "the API returned while the key path is gated")
      await gateDecision.wait()
      #expect(
        gateDecisionLock.withLock { keyWasGated } == true,
        "the real detached key path reached the API-return gate")
      #expect(keyAttempted.value == 0, "key deletion has not passed its pre-point")
      #expect(
        !controller.isReached(trialID: "cb3", boundary: .destructionAPIReturn),
        "gating alone must not publish")

      // The caller-side hook (what DictationRuntime's closure runs after the
      // API returns) publishes and parks on a background thread; its
      // publication callback releases every hold, freeing the gated key path.
      let published = OneShotSignal()
      controller.onPublishForTesting = { _ in
        controller.releaseHeldForTesting()
        published.signal()
      }
      let callerDone = OneShotSignal()
      Thread.detachNewThread {
        controller.boundaryReached(.destructionAPIReturn)
        callerDone.signal()
      }
      await published.wait()
      await callerDone.wait()
      await keyEntered.wait()
      await unwrapped.value
      #expect(controller.isReached(trialID: "cb3", boundary: .destructionAPIReturn))
      #expect(keyAttempted.value == 1, "the gated key deletion completed after release")
    }

  #endif

  @Test(
    "a FAILED live-ending spool delete is suppressed from the same-launch rescan (PR #1761 cloud P2)"
  )
  func failedLiveDeleteSuppressedSameLaunch() async throws {
    let h = Self.makeHarness()
    struct InjectedDeleteFailure: Error {}
    h.coordinator.destructionSpoolDeleteForTesting = { _ in throw InjectedDeleteFailure() }
    h.coordinator.destructionKeyDeleteForTesting = { _ in }
    let id = try await Self.armRealSession(h)
    try Self.writeSpool(h.spoolStore, id)
    h.coordinator.acknowledgeWriterQuiescent(recoverySessionID: id)
    let task = h.coordinator.handleRecordingEndedWithoutDurableSave(
      recoverySessionID: id, ending: .failed)
    let unwrapped = try #require(task)
    await unwrapped.value
    #expect(
      FileManager.default.fileExists(atPath: h.spoolStore.spoolURL(for: id).path),
      "precondition: the spool survived the failed delete")
    // The same-launch scan must NOT rediscover/replay the survivor.
    await h.coordinator.scanAndRecover()
    #expect(
      h.replayer.replayedIDs.isEmpty,
      "the failed-delete survivor is suppressed until a genuine new launch")
  }

}
