import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage

/// PR9 of #763 — smoke + behavior tests for `DictationLifecycleCoordinator`.
///
/// Most lifecycle behavior is exercised end-to-end by the founder/automated
/// UAT (real audio drives real pipeline state transitions through the
/// installed `onStateChange` closures). These unit tests verify the
/// stand-alone helpers + construction + idempotent operations that don't
/// require driving pipeline state transitions from the test:
///   - construction does not crash
///   - `cancelPendingWarning()` is safe to call when no task is pending
///   - `activeCaptureBackend()` returns nil when both pipelines are idle
///   - `isCurrentSession(_:)` matches `audioCapture.currentCaptureSessionID`
@MainActor
@Suite struct DictationLifecycleCoordinatorTests {

  private static func makeCoordinator() -> (
    coordinator: DictationLifecycleCoordinator,
    audio: RouterTestAudioCapture,
    kernelDriver: KernelDictationDriver,
    whisperKernelDriver: KernelDictationDriver,
    recordingLocked: TestRecordingLockedBox,
    engineLease: EngineLease
  ) {
    makeCoordinator(audio: RouterTestAudioCapture())
  }

  /// The same coordinator over chosen doubles; #4841 rows pass `FakeAudioCapture` and a
  /// loadable Parakeet stub, so a real Parakeet take reaches live.
  private static func makeCoordinator<Audio: AudioCaptureInterface>(
    audio: Audio, asr: any ASRManagerInterface = RouterTestASRManager()
  ) -> (
    coordinator: DictationLifecycleCoordinator,
    audio: Audio,
    kernelDriver: KernelDictationDriver,
    whisperKernelDriver: KernelDictationDriver,
    recordingLocked: TestRecordingLockedBox,
    engineLease: EngineLease
  ) {
    let store = DictationRuntimeFixtures.tempStore()
    let pipeline = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audio, asrManager: asr, store: store)
    let whisperKernelDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audio, store: store)
    let settings = SettingsManager()
    let overlay = OverlayTestDouble.headlessDirector()
    let hotkey = HotkeyService(effects: RecordingDesktopHotkeyEffects())
    let settingsSync = PipelineSettingsSync(
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperKernelDriver),
      audioCapture: audio,
      asrManager: asr,
      hotkeyService: hotkey, cloudModelList: { nil },
      // #1914: required, no default. These suites do not exercise eviction, so
      // "absent from the catalog" is the honest answer — and it is the
      // fail-open one, preserving today's local-eviction behaviour.
      ollamaRemotenessLookup: { _ in nil }
    )
    let transcriptCoordinator = TranscriptCoordinator(store: store)
    let lastRecordingResult = LastRecordingResult()
    let lockBox = TestRecordingLockedBox()
    let engineLease = EngineLease()
    let coordinator = DictationLifecycleCoordinator(
      drivers: DictationDriverRoster(parakeet: pipeline, whisper: whisperKernelDriver),
      recordingOverlay: overlay,
      hotkeyService: hotkey,
      settingsSync: settingsSync,
      audioCapture: audio,
      transcriptCoordinator: transcriptCoordinator,
      settings: settings,
      lastRecordingResult: lastRecordingResult,
      languageSuggestionPresenter: nil,
      recordingLockedAccess: .init(
        get: { lockBox.isLocked },
        set: { lockBox.isLocked = $0 }
      ),
      // #2648: the real lease, so a row can hand the coordinator a live claim
      // and watch it come back on the session's terminal transition.
      releaseEngineClaim: { [engineLease] token in engineLease.release(token) },
      revealPatience: PasteRevealPatience()
    )
    return (coordinator, audio, pipeline, whisperKernelDriver, lockBox, engineLease)
  }

  @Test func cancelPendingWarningIsSafeWhenNoTaskPending() {
    let fixtures = Self.makeCoordinator()
    // No `install()`, no recording — nothing scheduled a warning Task.
    // Cancel should be a clean no-op.
    fixtures.coordinator.cancelPendingWarning()
    fixtures.coordinator.cancelPendingWarning()  // repeated calls also fine
  }

  @Test func activeCaptureBackendReturnsNilWhenBothPipelinesIdle() {
    let fixtures = Self.makeCoordinator()
    // Both pipelines start in `.idle`; no `install()` so no transitions fired.
    #expect(fixtures.kernelDriver.state.isActive == false)
    #expect(fixtures.whisperKernelDriver.state.isActive == false)
    #expect(fixtures.coordinator.activeCaptureBackend() == nil)
  }

  @Test func activeTelemetryTargetReturnsParakeetByDefaultWhenIdle() {
    let fixtures = Self.makeCoordinator()
    // Initial `lastCapturingBackend = .parakeet`; both pipelines idle →
    // helper resolves to "the backend that most recently owned a session,"
    // which is parakeet at first launch.
    let target = fixtures.coordinator.activeTelemetryTarget()
    #expect(target != nil)
    #expect(target as AnyObject === fixtures.kernelDriver as AnyObject)
  }

  @Test func isCurrentSessionMatchesAudioCaptureSessionID() {
    let fixtures = Self.makeCoordinator()
    fixtures.audio.currentCaptureSessionID = 42
    #expect(fixtures.coordinator.isCurrentSession(42) == true)
    #expect(fixtures.coordinator.isCurrentSession(7) == false)
    #expect(fixtures.coordinator.isCurrentSession(0) == false)
  }

  /// V2 Lane C invariant C4 (#291), relocated from `HandsFreeLockTests` as a
  /// behavioral test (#881 TO-2): the hands-free lock must clear on every
  /// terminal pipeline state so the next recording starts in normal PTT mode.
  /// The prior test only scanned the coordinator's source text for the
  /// `recordingLockedAccess.set(false)` literal — it stayed green if the call
  /// were guarded out, moved behind an early return, or no-op'd. This drives
  /// the real `install()`-wired `onStateChange` and asserts the lock actually
  /// flips false at runtime.
  @Test func parakeetTerminalStatesClearRecordingLock() {
    let fx = Self.makeCoordinator()
    fx.coordinator.install()
    for terminal in [PipelineState.idle, .complete, .error(.modelWedged)] {
      fx.recordingLocked.isLocked = true
      fx.kernelDriver.onStateChange?(terminal)
      #expect(
        fx.recordingLocked.isLocked == false,
        "Parakeet terminal state \(terminal) must clear the hands-free lock")
    }
  }

  @Test func whisperTerminalStatesClearRecordingLock() {
    let fx = Self.makeCoordinator()
    fx.coordinator.install()
    for terminal in [PipelineState.idle, .complete, .error(.modelWedged)] {
      fx.recordingLocked.isLocked = true
      fx.whisperKernelDriver.onStateChange?(terminal)
      #expect(
        fx.recordingLocked.isLocked == false,
        "Whisper terminal state \(terminal) must clear the hands-free lock")
    }
  }

  // MARK: - #2648 the running session's claim on the shared resource

  /// **The hand-off has to complete, or a file import can never run again.**
  /// `RecordingStarter` gives this coordinator the claim at the moment a session is minted, because both
  /// start methods return while the recording is still running. If the terminal never handed it back,
  /// one dictation would hold the shared engine for the life of the app.
  ///
  /// Driven through the KERNEL's accepted-terminal signal, for both backends. That signal is the release
  /// trigger, not the published state — see the row below for why.
  @Test func theAcceptedTerminalHandsTheEngineClaimBack() throws {
    for useWhisper in [false, true] {
      let fx = Self.makeCoordinator()
      fx.coordinator.install()
      guard case .granted(let token) = fx.engineLease.admit(.dictation) else {
        Issue.record("a fresh lease refused the first claim")
        return
      }
      fx.coordinator.acceptEngineToken(token, mintedBy: useWhisper ? .whisper : .parakeet)
      #expect(fx.engineLease.isBusy, "the claim must still be held while the session runs")

      let driver = useWhisper ? fx.whisperKernelDriver : fx.kernelDriver
      driver.onSessionTerminalAccepted?("take-1")

      #expect(
        fx.engineLease.isBusy == false,
        "\(useWhisper ? "Whisper" : "Parakeet")'s accepted terminal left the engine claimed")
    }
  }

  /// **The published state must NOT release it, and this is the row that says why the trigger moved.**
  ///
  /// An error can be published while the kernel is still finalizing — `RecordingSessionKernel.cancel()`
  /// deliberately ignores cancellation there — so the screen says the take ended while polish is still
  /// running. Releasing on that signal let crash recovery, which competes for the same claim, start a
  /// replay on top of a take that had not finished. Found by cloud review, which supplied the sequence.
  @Test func aPublishedTerminalDoesNotReleaseTheClaim() throws {
    let terminals: [PipelineState] = [
      .idle, .complete, .error(.modelWedged), .advisory(.zeroSignal),
    ]
    for terminal in terminals {
      let fx = Self.makeCoordinator()
      fx.coordinator.install()
      guard case .granted(let token) = fx.engineLease.admit(.dictation) else {
        Issue.record("a fresh lease refused the first claim")
        return
      }
      fx.coordinator.acceptEngineToken(token, mintedBy: .parakeet)

      fx.kernelDriver.onStateChange?(terminal)

      #expect(
        fx.engineLease.isBusy,
        "the published state \(terminal) released the claim; only the kernel's terminal may")
    }
  }

  /// **The idle engine reaches terminals too.** Both handlers read one stored claim, so without the
  /// backend pairing a signal from the engine that is NOT running this session releases the running
  /// session's claim — and the release looks entirely correct at the site performing it.
  ///
  /// When this fails, a file import starts in the middle of a live dictation and the dictation comes
  /// back unpolished.
  @Test func aTerminalFromTheOtherBackendLeavesTheClaimAlone() throws {
    for mintedByWhisper in [false, true] {
      let fx = Self.makeCoordinator()
      fx.coordinator.install()
      guard case .granted(let token) = fx.engineLease.admit(.dictation) else {
        Issue.record("a fresh lease refused the first claim")
        return
      }
      fx.coordinator.acceptEngineToken(
        token, mintedBy: mintedByWhisper ? .whisper : .parakeet)

      let idleEngine = mintedByWhisper ? fx.kernelDriver : fx.whisperKernelDriver
      idleEngine.onSessionTerminalAccepted?("someone-elses-take")

      #expect(
        fx.engineLease.isBusy,
        "a terminal from the engine that minted nothing released the running session's claim")

      let owner = mintedByWhisper ? fx.whisperKernelDriver : fx.kernelDriver
      owner.onSessionTerminalAccepted?("take-1")
      #expect(fx.engineLease.isBusy == false)
    }
  }

  /// A transition that is NOT terminal must not hand the claim back either: polish runs after
  /// `.transcribing` and inside `.polishing`, and releasing there would let a file import into the same
  /// inference slot mid-dictation.
  @Test func aRunningSessionKeepsItsEngineClaim() throws {
    let fx = Self.makeCoordinator()
    fx.coordinator.install()
    guard case .granted(let token) = fx.engineLease.admit(.dictation) else {
      Issue.record("a fresh lease refused the first claim")
      return
    }
    fx.coordinator.acceptEngineToken(token, mintedBy: .parakeet)

    for running in [PipelineState.recording, .transcribing, .polishing] {
      fx.kernelDriver.onStateChange?(running)
      #expect(fx.engineLease.isBusy, "\(running) is not the end of the session")
    }
  }

  /// #1063 PR1 (Codex code-diff r3 P1): a recording that ends WITHOUT a durable
  /// save (`.idle` from cancel / no-speech / too-short, or `.error` from a
  /// pipeline failure / helper-crash-while-alive) must fire the recovery cleanup
  /// so the armed spool + key are deleted in-session — not left to accumulate
  /// until the next launch on a long-running menu-bar app. `.complete` must NOT
  /// fire it: its save path owns deletion via `onDurableSave`. Drives the real
  /// `install()`-wired `onStateChange` for BOTH backends.
  /// #1063 PR2: `install()` wires the driver's kernel-terminal signal
  /// (`onSessionEndedWithoutSave`, carrying the recovery id + the narrow
  /// `RecordingRecoveryEnding`) to the coordinator's recovery-cleanup closure. (The
  /// "never for `.completed`" guard now lives in the driver — it simply never fires
  /// this signal for `.completed` — so it is covered by the driver's own projection
  /// test, not here.)
  @Test func sessionEndedWithoutSaveSignalRoutesToRecoveryCleanup() {
    for backend in ["parakeet", "whisper"] {
      let fx = Self.makeCoordinator()
      var calls: [(String?, RecordingRecoveryEnding)] = []
      fx.coordinator.onRecordingEndedWithoutDurableSave = { id, ending in
        calls.append((id, ending))
      }
      fx.coordinator.install()
      let driver = backend == "whisper" ? fx.whisperKernelDriver : fx.kernelDriver

      driver.onSessionEndedWithoutSave?("sid-1", .discarded)
      driver.onSessionEndedWithoutSave?(nil, .failed)
      #expect(calls.count == 2, "\(backend): both signals routed")
      #expect(calls[0].0 == "sid-1" && calls[0].1 == .discarded)
      #expect(calls[1].0 == nil && calls[1].1 == .failed)
    }
  }

  // MARK: - #4841 the silent-mic tracker follows actual recording, per engine

  /// Starts a real take on `driver` and returns once the coordinator has handled its
  /// published `.recording` state. The coordinator's installed handler keeps running first;
  /// this only listens after it.
  /// Reaching `.recording` needs the first captured buffer (the arming-to-live gate), so one
  /// is delivered after the start and again after every other state, as in
  /// `AudioEventRouterTests`.
  private static func startTake(
    _ driver: KernelDictationDriver, audio: FakeAudioCapture, warnings: Bool
  ) async throws {
    let coordinatorHandler = driver.onStateChange
    let (states, continuation) = AsyncStream.makeStream(of: PipelineState.self)
    driver.onStateChange = { state in
      coordinatorHandler?(state)
      continuation.yield(state)
    }
    defer { driver.onStateChange = coordinatorHandler }
    try await driver.handle(
      event: .toggleRecording(
        .testDefault(useStreamingASR: false, silentMicWarningsEnabled: warnings)))
    if driver.state == .recording { return }
    audio.deliverBuffer()
    for await state in states {
      if state == .recording { return }
      audio.deliverBuffer()
    }
  }

  private static func liveParakeetFixture() -> (
    coordinator: DictationLifecycleCoordinator, audio: FakeAudioCapture,
    kernelDriver: KernelDictationDriver,
    whisperKernelDriver: KernelDictationDriver,
    recordingLocked: TestRecordingLockedBox, engineLease: EngineLease
  ) {
    let asr = StubParakeetASRManager()
    asr.supportsStreaming = false
    let fx = makeCoordinator(audio: FakeAudioCapture(), asr: asr)
    fx.coordinator.install()
    return fx
  }

  /// A real Parakeet take: the caching pill and `.loadingModel` of a cold start never start the
  /// poll; the live `.recording` state does, bound to the take and to the recording pill the
  /// coordinator draws for that state. Cancel ends it.
  @Test(.timeLimit(.minutes(1)))
  func silentMicTrackerStartsAtRealRecordingAndCancelEndsIt() async throws {
    let fx = Self.liveParakeetFixture()
    let driver = fx.kernelDriver
    let overlay = fx.coordinator.recordingOverlay

    overlay.present(.cachingModel(engineLabel: "Test"))
    driver.onStateChange?(.loadingModel)
    #expect(fx.coordinator.silentMicTracker.binding == nil, "prewarm never binds")

    try await Self.startTake(driver, audio: fx.audio, warnings: true)
    let binding = fx.coordinator.silentMicTracker.binding
    #expect(binding?.takeID == driver.practiceTakeID)
    #expect(binding?.presentation != nil)
    #expect(binding?.presentation == overlay.currentRecordingPresentationID)

    await driver.cancelRecording()
    #expect(fx.coordinator.silentMicTracker.binding == nil, "cancel ends tracking")
  }

  @Test(.timeLimit(.minutes(1)))
  func silentMicTrackerStaysOffForATakeFrozenWithWarningsOff() async throws {
    let fx = Self.liveParakeetFixture()
    try await Self.startTake(fx.kernelDriver, audio: fx.audio, warnings: false)
    #expect(fx.kernelDriver.state == .recording)
    #expect(fx.coordinator.silentMicTracker.binding == nil, "frozen off shows nothing")
    await fx.kernelDriver.cancelRecording()
  }

  /// The Whisper engine's idle or complete never stops a running Parakeet take; Parakeet
  /// leaving `.recording` does.
  @Test(.timeLimit(.minutes(1)))
  func silentMicTrackerStopsOnlyForItsOwnEngineLeavingRecording() async throws {
    let fx = Self.liveParakeetFixture()
    try await Self.startTake(fx.kernelDriver, audio: fx.audio, warnings: true)
    let takeID = fx.kernelDriver.practiceTakeID
    #expect(takeID != fx.whisperKernelDriver.practiceTakeID)
    #expect(fx.coordinator.silentMicTracker.binding?.takeID == takeID)

    fx.whisperKernelDriver.onStateChange?(.idle)
    fx.whisperKernelDriver.onStateChange?(.complete)
    #expect(
      fx.coordinator.silentMicTracker.binding?.takeID == takeID,
      "the Whisper engine's terminal leaves the Parakeet take bound")

    await fx.kernelDriver.cancelRecording()
    #expect(fx.coordinator.silentMicTracker.binding == nil, "leaving recording ends tracking")
  }

  #if DEBUG
    /// Whisper's INSTALLED state callback drives the same tracker, keyed by Whisper's own take:
    /// with the kernel live (so the dispatch draws the recording pill) its published `.recording`
    /// starts tracking, Parakeet's idle leaves it bound, and Whisper leaving recording stops it.
    /// No loadable Whisper engine exists in unit tests, so the kernel's live state comes from its
    /// test seam; a real Whisper take is covered by Live UAT.
    @Test func whisperInstalledCallbackStartsAndStopsTheSameTracker() {
      let fx = Self.makeCoordinator()
      fx.coordinator.install()
      let whisper = fx.whisperKernelDriver
      whisper.contextForTesting.config = .testDefault()
      whisper.kernelForTesting.testForceState(.live)

      whisper.onStateChange?(.recording)
      #expect(fx.coordinator.recordingOverlay.currentRecordingPresentationID != nil)
      #expect(fx.coordinator.silentMicTracker.binding?.takeID == whisper.practiceTakeID)
      #expect(
        fx.coordinator.silentMicTracker.binding?.presentation
          == fx.coordinator.recordingOverlay.currentRecordingPresentationID)

      fx.kernelDriver.onStateChange?(.idle)
      #expect(
        fx.coordinator.silentMicTracker.binding?.takeID == whisper.practiceTakeID,
        "Parakeet's idle leaves the Whisper take bound")

      whisper.onStateChange?(.transcribing)
      #expect(fx.coordinator.silentMicTracker.binding == nil, "Whisper leaving recording stops it")
    }
  #endif

  #if DEBUG
    /// #3765: the dev control door's receipt hooks hear both callbacks for both engines,
    /// AFTER the existing consumers ran: the recovery cleanup first, the engine claim
    /// released before the receipt freezes. Removing a fan-out line, or wiring one engine
    /// only, leaves a door take pending forever.
    @Test func devControlHooksHearBothTerminalCallbacksAfterTheExistingConsumers() throws {
      for backend in [ASRBackendType.parakeet, .whisper] {
        let fx = Self.makeCoordinator()
        var order: [String] = []
        fx.coordinator.onRecordingEndedWithoutDurableSave = { _, _ in order.append("recovery") }
        fx.coordinator.devControlSessionEndedWithoutSave = { heard, ending in
          order.append("door-ending \(heard.rawValue) \(ending == .noSpeech)")
        }
        fx.coordinator.devControlSessionTerminalAccepted = { [lease = fx.engineLease] heard, take in
          order.append("door-terminal \(heard.rawValue) \(take) claimHeld=\(lease.isBusy)")
        }
        fx.coordinator.install()
        guard case .granted(let token) = fx.engineLease.admit(.dictation) else {
          Issue.record("a fresh lease refused the first claim")
          return
        }
        fx.coordinator.acceptEngineToken(
          token, mintedBy: backend == .whisper ? .whisper : .parakeet)
        let driver = backend == .whisper ? fx.whisperKernelDriver : fx.kernelDriver

        driver.onSessionEndedWithoutSave?("sid-1", .noSpeech)
        driver.onSessionTerminalAccepted?("take-1")

        #expect(order == [
          "recovery", "door-ending \(backend.rawValue) true",
          "door-terminal \(backend.rawValue) take-1 claimHeld=false",
        ])
      }
    }

    /// #1846 chunk 10: the cap-warning bridge, BEHAVIOURAL.
    ///
    /// `CapWarningTakeIDTests` proves the kernel and driver carry the key;
    /// `CapWarningTakeIDTelemetryTests` proves a supplied key reaches the payload.
    /// This covers the App-layer expression joining them — remove `takeID: takeID`
    /// from the coordinator's telemetry call and every one of those stays green
    /// while real cap warnings ship with no take key
    /// (`a-guard-nothing-arms-is-not-a-guard`).
    ///
    /// My first version froze the source text instead, justified by "the
    /// coordinator has no construction seam". That was false — `makeCoordinator`
    /// right above builds one, and the sibling tests already drive installed
    /// driver callbacks directly. Caught in review; an unchecked premise in a
    /// justification is the defect, not the test shape it produced.
    ///
    /// Both drivers are exercised because they share ONE closure: a regression
    /// that wired only Parakeet would otherwise pass.
    @Test("cap warnings from both drivers forward their take keys to telemetry")
    func capWarningsForwardTakeKeysToTelemetry() throws {
      let fixtures = Self.makeCoordinator()
      fixtures.coordinator.install()

      let box = CapturedEventBox()
      TelemetryService.shared.testEventHook = { @Sendable event in
        if event.name == "recording.cap_warning_shown" { box.append(event) }
      }
      defer { TelemetryService.shared.testEventHook = nil }

      let parakeetTakeID = "3c7e5a11-92d4-4f60-b8a7-51e0c6d3f284"
      let whisperTakeID = "8e1b67a4-3fa2-49dc-9478-962df325e10a"

      fixtures.kernelDriver.onApproachingMaxDuration?(45, parakeetTakeID)
      fixtures.whisperKernelDriver.onApproachingMaxDuration?(30, whisperTakeID)

      let events = box.values
      #expect(events.count == 2, "both installed driver callbacks must emit")
      #expect(
        events.compactMap { $0.stringProps["take_id"] } == [parakeetTakeID, whisperTakeID],
        "the coordinator must forward each callback's supplied key unchanged"
      )
    }
  #endif
}

#if DEBUG
  /// Thread-safe capture sink for `TelemetryService.testEventHook`, whose closure
  /// is `@Sendable`.
  final class CapturedEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [CapturedTelemetryEvent] = []
    func append(_ event: CapturedTelemetryEvent) { lock.withLock { stored.append(event) } }
    var values: [CapturedTelemetryEvent] { lock.withLock { stored } }
  }
#endif

/// PR9 of #763 — mutable lock-state stand-in used by the
/// `recordingLockedAccess` closure pair in tests. Lets the test verify both
/// the getter (read by `showOverlay`) and the setter (written by state-change
/// closures) round-trip through the same value.
@MainActor
final class TestRecordingLockedBox {
  var isLocked: Bool = false
}
