@preconcurrency import AVFoundation
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage
import EnviousWisprAppKitTestSupport

/// PR8 of #763 — shared spies for the three router unit tests. Identical
/// shape to the existing `SettableAudioCapture` / `NoOpASRManager` fixtures
/// used elsewhere; centralised here so the three router test files don't
/// each redeclare a 40-line stub.
@MainActor
class RouterTestAudioCapture: AudioCaptureInterface {
  var isCapturing: Bool = false
  var audioLevel: Float = 0
  var audioLevelSample: AudioLevelSample { AudioLevelSample(level: audioLevel, capturedAt: 0) }
  var capturedSamples: [Float] = []
  var currentAudioRoute: String = "built_in_mic"
  var currentResolvedRoute: ResolvedRouteTransports? = nil
  var onBufferCaptured: (@Sendable (AVAudioPCMBuffer) -> Void)?
  var onEngineInterrupted: ((EngineInterruptionCause) -> Void)?
  var onVADAutoStop: (() -> Void)?
  var onMaxDurationReached: (() -> Void)?
  var onCaptureStalled: ((CaptureStallContext) -> Void)?
  var onRouteResolved: ((CaptureRouteDecision, _ sourceTypeChanged: Bool) -> Void)?
  var currentCaptureSessionID: UInt64 = 0
  var isActivelyCapturing: Bool = false
  var captureSourceType: String = "hal_device_input"
  var selectedInputDeviceUID: String = ""
  var preferredInputDeviceIDOverride: String = ""
  var inputChannelByDeviceUID: [String: Int] = [:]
  var warmEnginePolicy: WarmEnginePolicy = .off
  var preWarmError: Error?
  /// #1063 PR1: counts `abortPreWarm()` so the release-during-recovery-arm guard
  /// (Codex code-diff r2 P2) can assert the prewarmed engine is torn down.
  private(set) var abortPreWarmCallCount = 0
  /// #4601: counts `abandonPendingStart()` (a release or cancel during a sessionless pre-warm).
  private(set) var abandonPendingStartCallCount = 0
  /// #4601: the microphone-start deadlines each start call received, in order.
  private(set) var preWarmDeadlines: [ContinuousClock.Instant] = []
  private(set) var startEnginePhaseDeadlines: [ContinuousClock.Instant] = []
  /// #4601: when set, `preWarm` waits here (so a test can release during it) and resumes with
  /// `CancellationError` once `abandonPendingStart()` runs, like the real manager.
  var holdPreWarmUntilAbandoned = false
  private var preWarmHold: CheckedContinuation<Void, Error>?
  /// Fired when `preWarm` starts waiting under `holdPreWarmUntilAbandoned`.
  var onPreWarmHeld: (() -> Void)?

  /// Fired by each `startEnginePhase` after it records its deadline (a subject-fired signal).
  var onStartEnginePhase: (() -> Void)?

  func startEnginePhase(startDeadline: ContinuousClock.Instant) async throws {
    startEnginePhaseDeadlines.append(startDeadline)
    onStartEnginePhase?()
  }
  func beginCapturePhase(recoveryPayload: Data?) async throws -> AsyncStream<AVAudioPCMBuffer> {
    // #1548 D2: the forward path reaches `.live` sequentially once this returns —
    // no first-buffer delivery needed to leave Arming.
    return AsyncStream { $0.finish() }
  }
  func startCapture() async throws -> AsyncStream<AVAudioPCMBuffer> {
    AsyncStream { $0.finish() }
  }
  func stopCapture(sessionID: UInt64) async -> CaptureResult { CaptureResult(samples: []) }
  func rebuildEngine() {}
  func retireCapturingSource(sessionID: UInt64) -> ZeroSignalRetireResult { .sourceNotRunning }
  func preWarm(startDeadline: ContinuousClock.Instant) async throws {
    preWarmDeadlines.append(startDeadline)
    if let preWarmError { throw preWarmError }
    if holdPreWarmUntilAbandoned {
      try await withCheckedThrowingContinuation { continuation in
        preWarmHold = continuation
        onPreWarmHeld?()
      }
    }
  }
  func abortPreWarm() { abortPreWarmCallCount += 1 }
  func abandonPendingStart() {
    abandonPendingStartCallCount += 1
    let hold = preWarmHold
    preWarmHold = nil
    hold?.resume(throwing: CancellationError())
  }
  func releaseUnstartedCapture() {}
  func waitForFormatStabilization(maxWait: TimeInterval, pollInterval: TimeInterval) async -> Bool {
    true
  }
  func configureVAD(autoStop: Bool, silenceTimeout: Double, sensitivity: Float, energyGate: Bool) {}
  func getSamplesSnapshot(fromIndex: Int) async -> (samples: [Float], totalCount: Int) {
    ([], 0)
  }
  func getVADSegments() async -> [SpeechSegment] { [] }
}

@MainActor
final class RouterTestASRManager: ASRManagerInterface {
  var activeBackendType: ASRBackendType = .parakeet
  var isModelLoaded: Bool = false
  let vendorDecodeOccupancy = VendorDecodeOccupancy()
  var onVendorDecodeChunkScheduled: (@MainActor @Sendable () -> Void)?
  var onTranscriptionProgress: (@MainActor @Sendable (Double) -> Void)?
  var isStreaming: Bool = false
  var onServiceInterrupted: (() -> Void)?
  var loadProgressTickReporter: (@MainActor @Sendable (Date?, String) -> Void)?

  func loadModel() async throws {}
  func unloadModel() async {}
  func setInitialBackendType(_ type: ASRBackendType) { activeBackendType = type }
  func switchBackend(to type: ASRBackendType) async { activeBackendType = type }

  var activeBackendSupportsStreaming: Bool { get async { false } }

  func transcribe(
    audioSamples: [Float], options: TranscriptionOptions,
    onInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws -> ASRResult {
    throw RouterTestError.unexpected
  }
  func startStreaming(
    options: TranscriptionOptions, attemptID: UUID,
    onWindowInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws {
    throw RouterTestError.unexpected
  }
  func feedAudio(_ buffer: AVAudioPCMBuffer) async throws {
    throw RouterTestError.unexpected
  }
  func finalizeStreaming() async throws -> ASRResult { throw RouterTestError.unexpected }
  func cancelStreaming() async {}
  func noteTranscriptionComplete(policy: ModelUnloadPolicy) {}
  func cancelIdleTimer() {}
  func cancelInFlightLoad() {}
}

enum RouterTestError: Error { case unexpected }

@MainActor
enum DictationRuntimeFixtures {
  /// A driver over a `FakeEngine` and its kernel, for a model the app freed (#5622).
  static func makeFakeEngineDriver(
    _ engine: FakeEngine, kernel: RecordingSessionKernel
  ) -> KernelDictationDriver {
    let steps = LimbSteps(
      snippetExpansion: SnippetExpansionStep(), wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(), fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests),
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
    let observer = KernelHeartPathTelemetryObserver(
      kernel: kernel, audioCapture: FakeAudioCapture(),
      emitter: HeartPathTelemetryEmitter(
        backend: .parakeet, captureTelemetry: CaptureTelemetryState()),
      emitLifecycleEvent: { _ in })
    let driver = KernelDictationDriver(
      kernel: kernel, observer: observer, outcome: KernelFinalizationOutcome(),
      context: KernelSessionContext(), steps: steps, adapter: engine,
      engineMutationScope: .alwaysAllowedForTesting)
    driver.start()
    return driver
  }

  /// #4930: a History commit that writes straight into `store` (no coordinator).
  @MainActor
  static func historyCommit(writingTo store: TranscriptStore) -> HistoryCommit {
    { transcript, pending in
      let publication = FinishedTakePublication(rowID: transcript.id, pending: pending, token: 1)
      do { try pending ? store.savePending(transcript) : store.save(transcript) } catch {
        return .failed(error)
      }
      return pending ? .savedPending(publication) : .saved(publication)
    }
  }

  static func tempStore() -> TranscriptStore {
    let tempDir = TestTemporaryDirectory.url
      .appendingPathComponent("router-tests-\(UUID().uuidString)")
    return TranscriptStore(directory: tempDir)
  }

  /// PR-4b.4 of #827: returns the kernel-backed driver (the Parakeet pipeline
  /// post-cutover). Callers update their stored variable type from
  /// the old Parakeet pipeline to `KernelDictationDriver`; the construction-site
  /// keyword-arg shape is otherwise unchanged.
  static func makeParakeetDriver(
    audioCapture: any AudioCaptureInterface,
    asrManager: any ASRManagerInterface,
    store: TranscriptStore,
    keychainManager: KeychainManager = KeychainManager()
  ) -> KernelDictationDriver {
    let vad = KernelDictationDriverFactory.makeSharedVADSignalSource(
      audioCapture: audioCapture)
    return KernelDictationDriverFactory.makeForParakeet(
      inputs: .init(
        audioCapture: audioCapture,
        asrManager: asrManager,
        parakeetUpgrade: .legacyForTesting(),
        vadSignalSource: vad,
        historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: store),
        keychainManager: keychainManager,
        localPolishers: .llamaForTests,
        captureTelemetry: CaptureTelemetryState(),
        pasteCompletionRegistry: PasteCompletionRegistry(),
        engineMutationScope: .alwaysAllowedForTesting, revealPatience: PasteRevealPatience(), snippetStartup: .alreadyReady, isSharedEngineHeldByOtherWorkload: { false }
      ))
  }

  /// PR-5 Rung 5 (#827): Whisper is a second kernel driver via the
  /// factory's `makeForWhisper(inputs:)`. The fixture function keeps its
  /// pipeline-era name (`makeWhisperPipeline`) so callers do not change;
  /// only the return type narrows to `KernelDictationDriver`.
  ///
  /// `sharedVAD` (#882): production builds ONE `CaptureVADSignalSource` and
  /// passes the same instance to both drivers (`WisprBootstrapper.swift:101-102`),
  /// so `audioCapture.onVADAutoStop` is bound exactly once. A test that builds
  /// both a Parakeet and a Whisper driver MUST share the source the same
  /// way, or this helper's own `makeSharedVADSignalSource` call re-binds (steals)
  /// the callback and orphans the first driver's VAD-stop path. Pass the
  /// Parakeet driver's source here to mirror production; default `nil` keeps the
  /// historical fresh-source behavior for single-driver callers.
  static func makeWhisperPipeline(
    audioCapture: any AudioCaptureInterface,
    store: TranscriptStore,
    sharedVAD: CaptureVADSignalSource? = nil,
    keychainManager: KeychainManager = KeychainManager()
  ) -> KernelDictationDriver {
    let vad =
      sharedVAD
      ?? KernelDictationDriverFactory.makeSharedVADSignalSource(
        audioCapture: audioCapture)
    let detector = LanguageDetector(onLanguageFlip: { _ in })
    return KernelDictationDriverFactory.makeForWhisper(
      inputs: .init(
        audioCapture: audioCapture,
        whisperBackend: LiveTranscribeCppWhisperBackend(
          driver: LiveWhisperExecutorDriver(), modelVariant: "q8_0", admittedModelPath: { nil }),
        languageDetector: detector,
        vadSignalSource: vad,
        historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: store),
        keychainManager: keychainManager,
        localPolishers: .llamaForTests,
        captureTelemetry: CaptureTelemetryState(),
        pasteCompletionRegistry: PasteCompletionRegistry(),
        engineMutationScope: .alwaysAllowedForTesting,
        vendorDecodeOccupancy: VendorDecodeOccupancy(),
        whisperModelIdentity: nil,
        revealPatience: PasteRevealPatience(), snippetStartup: .alreadyReady
      ))
  }

  /// #5414: the Cohere driver over a backend with no model.
  static func makeCohereDriver(
    audioCapture: any AudioCaptureInterface, store: TranscriptStore
  ) -> KernelDictationDriver {
    KernelDictationDriverFactory.makeForCohere(
      inputs: .init(
        audioCapture: audioCapture,
        cohereBackend: makeCohereBackendWithoutModel(),
        vadSignalSource: KernelDictationDriverFactory.makeSharedVADSignalSource(
          audioCapture: audioCapture),
        historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: store),
        keychainManager: KeychainManager(),
        localPolishers: .llamaForTests,
        captureTelemetry: CaptureTelemetryState(),
        pasteCompletionRegistry: PasteCompletionRegistry(),
        engineMutationScope: .alwaysAllowedForTesting,
        vendorDecodeOccupancy: VendorDecodeOccupancy(),
        cohereModelIdentity: { _ in nil },
        revealPatience: PasteRevealPatience(), snippetStartup: .alreadyReady
      ))
  }

  static func captureStallContext(sessionID: UInt64) -> CaptureStallContext {
    CaptureStallContext(
      sessionID: sessionID,
      armedAtUptimeNs: 1_000,
      firedAtUptimeNs: 2_000,
      route: "built_in_mic",
      sourceType: "hal_device_input",
      engineStartedSuccessfully: true,
      tapInstalled: true,
      formatMismatchObserved: false,
      inputDeviceUIDPreferred: nil,
      inputDeviceUIDSystemDefault: nil,
      failureMode: .noBuffers
    )
  }

}

/// #3546: a Parakeet upgrade coordinator with no delivery handle (the legacy
/// route), for fixtures that build a Parakeet adapter around a mock manager.
/// Production builds one in `ModelDeliveryHome.installParakeetUpgrade`.
extension ParakeetUpgradeCoordinator {
  @MainActor
  static func legacyForTesting(
    selection: ParakeetSelectionProvider = ParakeetSelectionProvider(),
    delivery: ParakeetDeliveryHandle? = nil
  ) -> ParakeetUpgradeCoordinator {
    ParakeetUpgradeCoordinator(parakeetSelection: selection, delivery: delivery)
  }
}
