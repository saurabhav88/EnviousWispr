import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprServices
import Foundation

// MARK: - CohereEngineAdapter (#5414)
//
// The kernel-facing `ASREngineAdapter` for Cohere Transcribe 2, both sizes, over one
// `CohereBackendDriving` actor (one backend holds at most one size in memory; the engine switch
// picks the size on the backend, not here). Batch only: no streaming, no language detection, no
// load progress. Like Whisper it decodes the kernel's raw capture handed in by
// `observeSpeechSegments` and ignores the VAD-conditioned `batchSamples`.
//
// Partial text (plan §3.4): the backend returns the text a cut-short or repeating run kept, with
// `ASRResult.incomplete` set. This adapter decides what the kernel sees, so the kernel stays
// engine-blind and unchanged:
// - kept text: an ordinary `.transcript`, the flag carried on the result;
// - no text left after an incomplete run: `.failed(.decodeFailed)`, never "no speech", and
//   `retryDecode` returns the same failure without decoding again (the same audio loops again);
// - a complete run with no text: `.empty`.

/// The kernel-facing `ASREngineAdapter` conformer for Cohere. Tests inject a fake backend.
@MainActor
final class CohereEngineAdapter: ASREngineAdapter {

  // MARK: Injected dependencies

  private let backend: any CohereBackendDriving
  /// The delivered identity of each Cohere model, read by AppKit from its manifest; nil when none
  /// is known. A closure because a size can be delivered after the adapter is built.
  private let modelIdentity: @MainActor (SpeechModelID) -> ASRModelIdentity?
  /// #2787: counts this adapter's vendor decode against the shared occupancy.
  private let vendorDecodeOccupancy: VendorDecodeOccupancy
  /// #1707 Phase 2: DEBUG fault-injection oracle; nil unless a caller opts in.
  private let batchDecodeFaultController: BatchDecodeFaultController?
  /// Guards the idle-timer and memory-pressure unloads, as Whisper's do.
  let engineMutationScope: EngineMutationScope
  /// #959 fail-open ceiling for the wedge-recovery unload; injectable for tests.
  private let wedgeRecoveryUnloadDeadlineSec: Double

  /// The memory-pressure binding the factory starts at construction (Whisper's §3.2a shape).
  private(set) var memoryPressureBinding: Task<Void, Never>?

  private let inferenceReceipts = InferenceReceiptBook()
  var onInferenceEntryRecorded: (@MainActor (SessionID) -> Void)?
  var onEngineInterrupted: (@MainActor () -> Void)?

  // MARK: Engine-session bookkeeping

  private var sessionID: SessionID?
  private var decodeOptions: TranscriptionOptions = .default
  private var isTerminal = false
  private var isCancelled = false
  /// #1707 Phase 2 retry commit gate, bumped by `beginSession`, `cancel` and
  /// `bumpRetryGeneration`.
  private var retryGeneration = 0
  /// The last decode of this session ended incomplete with no text left. A retry would decode
  /// the same audio into the same loop, so `retryDecode` answers the failure without decoding.
  /// Reset only by `beginSession`.
  private var lastDecodeLeftNoText = false
  /// The kernel's raw capture (`captureResult.samples`), handed in by `observeSpeechSegments`.
  private var batchCaptureSamples: [Float] = []

  private var cachedReadiness: ASREngineReadiness = .notReady
  private var cachedWarmupInferenceMs: Int?
  /// The backend's selected size, as last read; the model identity reports follow it.
  private var cachedSelectedModel: SpeechModelID?

  private var prepareTask: Task<Void, Error>?
  private var modelUnloadTask: Task<Void, Never>?
  private var pendingSessionCancelTask: Task<Void, Never>?
  private var pendingSessionCancelID: UInt64 = 0
  private var warmUpCancelEpoch = 0
  /// #5622: this app freed a loaded model. Cleared by any load result, Remove, park and wedge.
  private var freedByApp = false

  // MARK: Last-result + telemetry

  /// The result of the last decode that produced text; nil between sessions.
  private(set) var lastResult: ASRResult?
  private(set) var lastASRDiagnostics: KernelASRAdapterDiagnostics?
  private(set) var lastFailureError: (any Error)?

  // MARK: Init

  init(
    backend: any CohereBackendDriving,
    engineMutationScope: EngineMutationScope,
    modelIdentity: @escaping @MainActor (SpeechModelID) -> ASRModelIdentity? = { _ in nil },
    vendorDecodeOccupancy: VendorDecodeOccupancy = VendorDecodeOccupancy(),
    batchDecodeFaultController: BatchDecodeFaultController? = nil,
    wedgeRecoveryUnloadDeadlineSec: Double = 2.0
  ) {
    self.backend = backend
    self.engineMutationScope = engineMutationScope
    self.modelIdentity = modelIdentity
    self.vendorDecodeOccupancy = vendorDecodeOccupancy
    self.batchDecodeFaultController = batchDecodeFaultController
    self.wedgeRecoveryUnloadDeadlineSec = wedgeRecoveryUnloadDeadlineSec
  }

  // MARK: Identity & capability

  var engineIdentity: ASREngineIdentity { ASREngineIdentity(backendType: .cohere) }

  /// Batch only; no engine language detection (the engine refuses its detection call), so the
  /// kernel's number formatting keeps its non-detecting path. Decodes the raw capture.
  var capabilities: ASREngineCapabilities {
    ASREngineCapabilities(
      supportsStreaming: false, supportsLanguageDetection: false,
      decodesConditionedBatchSamples: false)
  }

  var readiness: ASREngineReadiness { cachedReadiness }

  var canRecordWhileReloading: Bool { freedByApp }

  /// Native load status 3 to 6: file not found, bad file, unsupported architecture or variant.
  func loadFailureNeedsUserAction(_ error: any Error) -> Bool {
    guard case TranscribeCppCohereError.loadFailed(let status) = error else { return false }
    return (3...6).contains(status)
  }

  /// Whisper's formula (#1707 Phase 2). Not measured for Cohere.
  func retryDecodeTimeoutSeconds(forSampleCount sampleCount: Int) -> Double {
    let audioDurationSec = Double(sampleCount) / AudioConstants.sampleRate
    return 5.0 + audioDurationSec * 0.30
  }

  // MARK: Model attribution (#3546 §3.7 T1)

  var servingModelIdentity: ASRModelIdentity? {
    cachedReadiness == .ready ? requestedModelIdentity() : nil
  }

  func requestedModelIdentity() -> ASRModelIdentity? {
    cachedSelectedModel.flatMap(modelIdentity)
  }

  func inferenceEntry(for session: SessionID) -> ASRInferenceEntry? {
    inferenceReceipts.entry(for: session)
  }

  var lastWarmupInferenceMs: Int? { cachedWarmupInferenceMs }

  private func refreshSelectedModel() async {
    cachedSelectedModel = await backend.selectedModel
  }

  private func inferenceObserver(for session: SessionID?) -> ASRInferenceEntryObserver? {
    inferenceReceipts.observer(session: session, identity: servingModelIdentity) {
      [weak self] session in self?.onInferenceEntryRecorded?(session)
    }
  }

  private func warmUpAttribution(loaded: Bool) -> ASRModelAttribution? {
    requestedModelIdentity().map {
      ASRModelAttribution(identity: $0, loaded: loaded, inferenceReached: false)
    }
  }

  // MARK: Warm-up

  /// Idempotent, sessionless warm-up through the backend's single-flight `prepare()`. No load
  /// progress, so the kernel runs signal-free warm-up.
  func warmUp(modelReceipt: WarmUpModelReceipt?) async throws {
    let cancelEpoch = warmUpCancelEpoch
    try Task.checkCancellation()
    await refreshSelectedModel()
    guard cancelEpoch == warmUpCancelEpoch else { throw CancellationError() }
    if await backend.isReady {
      cachedReadiness = .ready
      freedByApp = false
      cachedWarmupInferenceMs = await backend.lastWarmupInferenceMs
      modelReceipt?.attribution = warmUpAttribution(loaded: true)
      return
    }
    guard cancelEpoch == warmUpCancelEpoch else { throw CancellationError() }
    #if DEBUG
      if batchDecodeFaultController?.cohereFaults.consumeLoadFailure() == true {
        cachedReadiness = .notReady
        freedByApp = false
        modelReceipt?.attribution = warmUpAttribution(loaded: false)
        throw ASREngineError.loadFailed
      }
    #endif
    cachedReadiness = .warming
    let captured = backend
    let task = Task<Void, Error> { try await captured.prepare() }
    prepareTask = task
    do {
      try await withTaskCancellationHandler {
        try await task.value
      } onCancel: {
        task.cancel()
      }
      if prepareTask == task { prepareTask = nil }
      guard cancelEpoch == warmUpCancelEpoch else { throw CancellationError() }
      let ready = await captured.isReady
      guard cancelEpoch == warmUpCancelEpoch else { throw CancellationError() }
      cachedReadiness = ready ? .ready : .notReady
      cachedWarmupInferenceMs = ready ? await captured.lastWarmupInferenceMs : nil
      modelReceipt?.attribution = warmUpAttribution(loaded: ready)
      guard ready else { throw ASRLoadSupersededError() }
      freedByApp = false
    } catch {
      if prepareTask == task { prepareTask = nil }
      if cancelEpoch == warmUpCancelEpoch {
        cachedReadiness = .notReady
        if !(error is CancellationError) { freedByApp = false }
      }
      modelReceipt?.attribution = warmUpAttribution(loaded: false)
      throw error
    }
  }

  /// Loads nothing: `prepare()` is the one load path. Refreshes the cached readiness.
  func warmUpFromCache() async throws {
    await refreshSelectedModel()
    let ready = await backend.isReady
    cachedReadiness = ready ? .ready : .notReady
    cachedWarmupInferenceMs = ready ? await backend.lastWarmupInferenceMs : nil
  }

  var loadProgress: AsyncStream<ASRLoadProgressTick>? { nil }
  var finalizeProgress: AsyncStream<ASRFinalizeProgressTick>? { nil }
  var isVendorDecodeInFlight: Bool { !vendorDecodeOccupancy.isIdle }

  // MARK: Session lifecycle

  /// Begins a batch session. `streaming` is never true for an engine that does not advertise
  /// it; a request is answered with batch anyway.
  func beginSession(_ id: SessionID, options: TranscriptionOptions, streaming: Bool) async throws {
    sessionID = id
    inferenceReceipts.open(id)  // #3546: before any suspension
    decodeOptions = options
    isTerminal = false
    isCancelled = false
    retryGeneration &+= 1
    lastDecodeLeftNoText = false
    lastResult = nil
    lastASRDiagnostics = nil
    lastFailureError = nil
    batchCaptureSamples.removeAll(keepingCapacity: true)
    modelUnloadTask?.cancel()
    modelUnloadTask = nil
    if let pending = pendingSessionCancelTask {
      await pending.value
    }
    guard sessionID == id, !isCancelled else { return }
    await refreshSelectedModel()
    guard sessionID == id, !isCancelled else { return }
    let ready = await backend.isReady
    guard sessionID == id, !isCancelled else { return }
    cachedReadiness = ready ? .ready : .notReady
    let languageForLog = options.language ?? "auto"
    Task {
      await AppLogger.shared.log(
        "Cohere recording started (batch, language: \(languageForLog))",
        level: .info, category: "CohereEngineAdapter")
    }
  }

  /// Batch sessions keep nothing here: the decode reads the capture `observeSpeechSegments`
  /// hands in.
  func acceptAudio(_ buffer: AudioBufferHandoff) {}

  func observeSpeechSegments(_ segments: [SpeechSegment], rawCaptureSamples: [Float]) {
    guard sessionID != nil, !isTerminal, !isCancelled else { return }
    batchCaptureSamples = rawCaptureSamples
  }

  /// One batch decode of the raw capture. `batchSamples` (VAD-conditioned) is ignored.
  func finalize(batchSamples: [Float]) async -> ASREngineOutcome {
    _ = batchSamples
    lastFailureError = nil
    if isCancelled {
      isTerminal = true
      batchCaptureSamples.removeAll()
      return .cancelled
    }
    guard let session = sessionID, !isTerminal else { return .empty(hadSpeechEvidence: false) }

    let rawSamples = batchCaptureSamples
    let asrSamples = decodeInput(rawSamples)
    var diagnostics = KernelASRAdapterDiagnostics()
    diagnostics.rawSampleCount = rawSamples.count
    diagnostics.streamingEffective = false
    diagnostics.streamingDegradeReason = "disabled"
    diagnostics.streamingFinalPath = "clean_batch"
    diagnostics.batchRescueAttempted = false

    let decodeStart = CFAbsoluteTimeGetCurrent()
    let outcome = await runBatchDecode(samples: asrSamples)
    let latencySec = CFAbsoluteTimeGetCurrent() - decodeStart
    // Stale guard: a cancel, or a new session, during the decode await must not let this
    // finalize write the newer session's state.
    guard sessionID == session, !isCancelled else {
      return isCancelled ? .cancelled : .empty(hadSpeechEvidence: true)
    }
    isTerminal = true
    batchCaptureSamples.removeAll()
    switch outcome {
    case .cancelled:
      return .cancelled
    case .failed(let error):
      lastFailureError = error
      diagnostics.streamingFinalPath = "failed"
      lastASRDiagnostics = diagnostics
      return .failed(.decodeFailed)
    case .success(let result):
      let settled = settle(
        result, audioSampleCount: rawSamples.count, processingTime: latencySec)
      if case .failed = settled { diagnostics.streamingFinalPath = "failed" }
      diagnostics.batchRescueResultChars = settled.textCharacterCount
      lastASRDiagnostics = diagnostics
      return settled
    }
  }

  private func chainSessionCancel(_ body: @escaping @MainActor () async -> Void) async {
    let prior = pendingSessionCancelTask
    pendingSessionCancelID &+= 1
    let myID = pendingSessionCancelID
    let handle = Task { @MainActor [weak self] in
      await prior?.value
      await body()
      if let self, self.pendingSessionCancelID == myID {
        self.pendingSessionCancelTask = nil
      }
    }
    pendingSessionCancelTask = handle
    await handle.value
  }

  private func cancelInFlightPrepare() {
    warmUpCancelEpoch &+= 1
    prepareTask?.cancel()
    prepareTask = nil
  }

  private func latchCancelState() {
    isCancelled = true
    isTerminal = true
    retryGeneration &+= 1
    lastResult = nil
    if !freedByApp {
      warmUpCancelEpoch &+= 1
      prepareTask?.cancel()
      prepareTask = nil
    }
    batchCaptureSamples.removeAll()
    modelUnloadTask?.cancel()
    modelUnloadTask = nil
  }

  /// Idempotent discard.
  func cancel() async {
    let expectedSession = sessionID
    latchCancelState()
    let capturedBackend = backend
    await chainSessionCancel { [weak self] in
      let ready = await capturedBackend.isReady
      guard let self, self.sessionID == expectedSession else { return }
      self.cachedReadiness = ready ? .ready : .notReady
    }
  }

  func cancelSession(_ id: SessionID) async {
    guard sessionID == id else { return }
    latchCancelState()
    let capturedBackend = backend
    await chainSessionCancel { [weak self] in
      let ready = await capturedBackend.isReady
      guard let self, self.sessionID == id else { return }
      self.cachedReadiness = ready ? .ready : .notReady
    }
  }

  /// #5626: the take's limit ran out with the load still running.
  func abandonStuckLoad() async {
    await recoverFromWedge()
  }

  /// #959 heavy wedge recovery: discard, then a deadline-bounded unload (fail-open). Called only
  /// by the kernel's wedge detectors, inside a live session.
  func recoverFromWedge() async {
    cancelInFlightPrepare()
    await cancel()
    warmUpCancelEpoch &+= 1
    let captured = backend
    _ = await withDeadline(seconds: wedgeRecoveryUnloadDeadlineSec) {
      await captured.unload()
    }
    cachedReadiness = .notReady
    freedByApp = false
  }

  /// Cohere has no out-of-process connection to lose; confirm readiness from the backend.
  func recoverFromASRInterruption() async -> ASRInterruptionRecoveryOutcome {
    let ready = await backend.isReady
    cachedReadiness = ready ? .ready : .notReady
    return ready ? .readyForBatchDecode : .failed
  }

  // MARK: Remove and engine switch

  /// The explicit user-Remove unload: cancels session and load work, then awaits a full unload.
  package func unloadModel() async {
    cancelInFlightPrepare()
    await cancel()
    cancelPendingUnload()
    await backend.unload()
    cachedReadiness = .notReady
    freedByApp = false
  }

  /// The engine switch away from Cohere (or a size change): the backend refuses loads until
  /// `unparkEngine()` and frees the model. Returns the backend's receipt.
  package func parkEngine() async -> UnloadReceipt {
    cancelInFlightPrepare()
    await cancel()
    cancelPendingUnload()
    let receipt = await backend.park()
    cachedReadiness = .notReady
    freedByApp = false
    return receipt
  }

  /// Cohere is active again; the next warm may load. Readiness is unchanged.
  package func unparkEngine() async {
    await backend.unpark()
  }

  // MARK: Cleanup

  /// The idle model-unload timer, session-keyed and claimed like Whisper's.
  func applyUnloadPolicy(_ policy: ModelUnloadPolicy) {
    modelUnloadTask?.cancel()
    modelUnloadTask = nil
    guard sessionID == nil || isTerminal else { return }
    let delay: TimeInterval
    switch policy {
    case .never:
      return
    case .immediately:
      delay = 0
    case .twoMinutes, .fiveMinutes, .tenMinutes, .fifteenMinutes, .sixtyMinutes:
      guard let interval = policy.interval else { return }
      delay = interval
    }
    let armedSession = sessionID
    modelUnloadTask = Task { [backend, engineMutationScope, weak self] in
      if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
      guard !Task.isCancelled else { return }
      let shouldUnload = await MainActor.run { [weak self] () -> Bool in
        self?.sessionID == armedSession && (self?.isTerminal == true || self?.sessionID == nil)
      }
      guard shouldUnload, !Task.isCancelled else { return }
      _ = await engineMutationScope.withClaim(site: "cohereIdleUnload") { [weak self] in
        // The claim's hop onto the main actor is a window a new session can cancel this in.
        guard !Task.isCancelled else { return }
        await backend.unload()
        guard !Task.isCancelled else { return }
        self?.cachedReadiness = .notReady
        self?.freedByApp = true
      }
    }
  }

  func cancelPendingUnload() {
    modelUnloadTask?.cancel()
    modelUnloadTask = nil
  }

  // MARK: Retry (#1707 Phase 2)

  func bumpRetryGeneration() {
    retryGeneration &+= 1
  }

  /// A second decode of the raw capture after a failed one. When that failure was an
  /// incomplete run with no text left, the same audio would loop again: answer the same
  /// failure without decoding.
  func retryDecode(inputSamples: [Float]) async -> ASREngineOutcome {
    if lastDecodeLeftNoText { return .failed(.decodeFailed) }
    let session = sessionID
    let generation = retryGeneration
    let asrSamples = decodeInput(inputSamples)
    let decodeStart = CFAbsoluteTimeGetCurrent()
    let outcome = await runBatchDecode(samples: asrSamples)
    let latencySec = CFAbsoluteTimeGetCurrent() - decodeStart
    guard sessionID == session, retryGeneration == generation else { return .cancelled }
    switch outcome {
    case .success(let result):
      return settle(result, audioSampleCount: inputSamples.count, processingTime: latencySec)
    case .cancelled:
      return .cancelled
    case .failed(let error):
      lastFailureError = error
      return .failed(.decodeFailed)
    }
  }

  // MARK: Decode

  /// The samples one decode receives: the capture, short clips padded to the engine's minimum.
  /// For Cohere Small the exact digital zeros at either end (an input device's first or last
  /// buffers) go first: on two FLEURS sets they cost Small 3.7% and 2.7% more mistakes
  /// (98.75% paired intervals above zero). Large showed no gain on the same sets, so it
  /// decodes the capture as it is (#5414 night tune).
  private func decodeInput(_ capture: [Float]) -> [Float] {
    let input =
      cachedSelectedModel == .cohereSmall ? Self.trimmingDigitalSilence(capture) : capture
    return WhisperPipelineSpeechRouting.paddedASRSamples(rawSamples: input)
  }

  /// `samples` without its leading and trailing exact zeros; interior zeros stay. All-zero or
  /// empty input comes back unchanged, so a silent capture still decodes as silence.
  nonisolated static func trimmingDigitalSilence(_ samples: [Float]) -> [Float] {
    guard let first = samples.firstIndex(where: { $0 != 0 }),
      let last = samples.lastIndex(where: { $0 != 0 })
    else { return samples }
    if first == samples.startIndex, last == samples.index(before: samples.endIndex) {
      return samples
    }
    return Array(samples[first...last])
  }

  private enum BatchDecodeOutcome {
    case success(ASRResult)
    case cancelled
    case failed(any Error)
  }

  private func runBatchDecode(samples: [Float]) async -> BatchDecodeOutcome {
    if batchDecodeFaultController?.shouldForceFailBatchDecode(
      backend: engineIdentity.backendType, sampleCount: samples.count) == true
    {
      return .failed(ASREngineError.decodeFailed)
    }
    let observer = inferenceObserver(for: sessionID)
    let options = decodeOptions
    do {
      let result = try await vendorDecodeOccupancy.track {
        try Task.checkCancellation()
        return try await backend.transcribe(
          audioSamples: samples, options: options, wordTimes: false, onInferenceEntered: observer)
      }
      #if DEBUG
        if batchDecodeFaultController?.cohereFaults.consumeRepeatedResult() == true {
          return .success(
            ASRResult(
              text: result.text, language: result.language, duration: result.duration,
              processingTime: result.processingTime, backendType: result.backendType,
              incomplete: .repeated, modelID: result.modelID))
        }
      #endif
      return .success(result)
    } catch is CancellationError {
      return .cancelled
    } catch {
      let description = error.localizedDescription
      Task {
        await AppLogger.shared.log(
          "Cohere batch decode failed: \(description)", level: .info,
          category: "CohereEngineAdapter")
      }
      return .failed(error)
    }
  }

  /// Turns one decode's result into the kernel's outcome (plan §3.4) and records it. Kept text
  /// is a transcript, flag and model carried; an incomplete run with no text left is a decode
  /// failure that no retry repeats; a complete run with no text is "empty".
  private func settle(
    _ result: ASRResult, audioSampleCount: Int, processingTime: TimeInterval
  ) -> ASREngineOutcome {
    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let incompleteLabel = result.incomplete?.rawValue ?? "complete"
    Task { [chars = text.count] in
      await AppLogger.shared.log(
        "Cohere batch decode complete: chars=\(chars) completion=\(incompleteLabel)",
        level: .info, category: "CohereEngineAdapter")
    }
    if text.isEmpty {
      guard result.incomplete != nil else { return .empty(hadSpeechEvidence: true) }
      lastDecodeLeftNoText = true
      lastFailureError = ASREngineError.decodeFailed
      return .failed(.decodeFailed)
    }
    let audioDurationSec = Double(audioSampleCount) / AudioConstants.sampleRate
    let unchanged = text == result.text
    let settled = ASRResult(
      text: text, language: result.language, duration: audioDurationSec,
      processingTime: processingTime, backendType: engineIdentity.backendType,
      tokenTimingSummary: unchanged ? result.tokenTimingSummary : nil,
      wordTimings: unchanged ? result.wordTimings : nil,
      wordTimingCoverage: unchanged ? result.wordTimingCoverage : nil,
      segmentTimings: unchanged ? result.segmentTimings : nil,
      incomplete: result.incomplete, modelID: result.modelID)
    lastResult = settled
    if audioDurationSec > 0 {
      TelemetryService.shared.trackTranscriptionLatency(
        lang: settled.language,
        model: result.modelID?.rawValue ?? engineIdentity.rawValue,
        durationSeconds: processingTime,
        msPerAudioSecond: (processingTime * 1000.0) / audioDurationSec)
    }
    return .transcript(settled)
  }
}

extension ASREngineOutcome {
  /// Characters of a transcript outcome's text, for diagnostics; nil for every other outcome.
  fileprivate var textCharacterCount: Int? {
    if case .transcript(let result) = self { return result.text.count }
    return nil
  }
}

extension CohereEngineAdapter: ASREngineTelemetryProviding {}
extension CohereEngineAdapter: ASREngineParking {}

// MARK: - Memory-pressure unload binding (Whisper's #3735 §3.2a shape)

extension CohereEngineAdapter {
  /// Starts the binding once, at construction (`KernelAdapterFactory`). Until it ran the
  /// backend's `prepare()` waits, so no model is resident without the authorized unload.
  func startMemoryPressureBinding() {
    guard memoryPressureBinding == nil else { return }
    let captured = backend
    let authorizer = memoryPressureAuthorizer()
    memoryPressureBinding = Task { await captured.bindMemoryPressure(authorizer: authorizer) }
  }

  /// The authorization the backend runs its teardown under: the same EngineMutationScope claim
  /// as the idle unload, refused while a session is live.
  func memoryPressureAuthorizer()
    -> @Sendable (_ teardown: @escaping @Sendable () async -> Bool) async -> Bool
  {
    { [engineMutationScope, weak self] teardown in
      let outcome = await engineMutationScope.withClaim(site: "cohereMemoryPressureUnload") {
        [weak self] () async -> Bool in
        guard let self, self.sessionID == nil || self.isTerminal else { return false }
        let unloaded = await teardown()
        if unloaded {
          self.cachedReadiness = .notReady
          self.freedByApp = true
        }
        return true
      }
      guard case .completed(let ran) = outcome else { return false }
      return ran
    }
  }
}
