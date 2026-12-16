import EnviousWisprCore
import EnviousWisprServices
import EnviousWisprTranscribeCpp
import Foundation

// MARK: - Executor seam (#5414)

/// The executor operations the Cohere backend drives. Production uses
/// `LiveCohereExecutorDriver` (every call goes to `TranscribeCppExecutor.shared`); tests use a
/// fake with its own handle type. Unlike `WhisperExecutorDriving` there is no language detection
/// and no progress: both are refused by a Cohere session (engine trial REPORT.md), and the
/// transcription returns a run that was cut short or stopped for repetition as a result.
package protocol CohereExecutorDriving: Sendable {
  associatedtype Handle: Hashable & Sendable
  func load(modelPath: String, lane: TranscribeCppExecutor.Lane) async throws -> Handle
  /// `onInferenceEntered` is called synchronously immediately before the native run starts;
  /// never while the request only waits for the executor. A run with completion `.truncated`
  /// or `.repetition` returns its kept text; every other failure throws. With `wordTimes` the
  /// result's segments carry their words.
  func transcribe(
    _ handle: Handle, samples: [Float], language: String?,
    lane: TranscribeCppExecutor.Lane, wordTimes: Bool,
    onInferenceEntered: (@Sendable () -> Void)?
  ) async throws -> TranscribeCppRunResult
  /// Returns once no native work for `handle` is running. Never frees anything.
  func waitForDrain(_ handle: Handle) async
  /// Aborts and drains work on `handle`, then frees it. Unknown handles return at once.
  func unload(_ handle: Handle) async
  /// Returns once no load this driver asked for on `lane` is queued or running and no session
  /// such a load opened is still alive; returns the count left (0). Another engine's model on
  /// the same lane does not hold it.
  func awaitSettled(openedOn lane: TranscribeCppExecutor.Lane) async -> Int
}

/// The production driver: a thin forwarder to the one process-wide executor. It keeps the
/// partial text of a shortened run (no `requireComplete()`, which only Whisper consumers use).
package struct LiveCohereExecutorDriver: CohereExecutorDriving {
  package typealias Handle = TranscribeCppExecutor.ModelHandle

  private let executor: TranscribeCppExecutor
  /// One driver belongs to one engine: its teardown waits only for the models it opened.
  private let owner = TranscribeCppExecutor.LoadOwner()

  package init() { self.init(executor: .shared) }

  /// Test seam: a private executor. Production uses `init()`.
  init(executor: TranscribeCppExecutor) { self.executor = executor }

  package func load(modelPath: String, lane: TranscribeCppExecutor.Lane) async throws -> Handle {
    try await executor.load(modelPath: modelPath, lane: lane, owner: owner)
  }

  package func transcribe(
    _ handle: Handle, samples: [Float], language: String?,
    lane: TranscribeCppExecutor.Lane, wordTimes: Bool,
    onInferenceEntered: (@Sendable () -> Void)?
  ) async throws -> TranscribeCppRunResult {
    try await executor.transcribe(
      handle, samples: samples, language: language, lane: lane, wordTimes: wordTimes,
      onProgress: nil,
      onInferenceEntered: onInferenceEntered)
  }

  package func waitForDrain(_ handle: Handle) async {
    await executor.waitForDrain(handle)
  }

  package func unload(_ handle: Handle) async {
    await executor.unload(handle)
  }

  package func awaitSettled(openedOn lane: TranscribeCppExecutor.Lane) async -> Int {
    await executor.awaitSettled(openedOn: lane, owner: owner)
  }
}

/// #5414: the Cohere backend the app composes (transcribe.cpp over the shared executor).
package typealias LiveTranscribeCppCohereBackend = TranscribeCppCohereBackend<
  LiveCohereExecutorDriver
>

// MARK: - Errors

/// Stable Sentry identities for Cohere load and run failures, separate from Whisper's so the
/// two engines never group together. The status is the native `transcribe_status` value.
package enum TranscribeCppCohereError: LocalizedError, Sendable, Equatable {
  case loadFailed(status: Int32)
  case runFailed(status: Int32)

  package var errorDescription: String? {
    switch self {
    case .loadFailed(let status): return "Cohere model load failed (status \(status))"
    case .runFailed(let status): return "Cohere transcription failed (status \(status))"
    }
  }
}

extension TranscribeCppCohereError: StableSentryErrorIdentity {
  package var sentryFingerprintDescriptor: String {
    switch self {
    case .loadFailed(let status): return "TranscribeCpp.cohere.load#\(status)"
    case .runFailed(let status): return "TranscribeCpp.cohere.run#\(status)"
    }
  }

  package var sentrySemanticID: String {
    switch self {
    case .loadFailed: return "transcribecpp.cohere_load_failed"
    case .runFailed: return "transcribecpp.cohere_run_failed"
    }
  }
}

// MARK: - Backend

/// The loaded-model marker the shared load-state machine carries: the native handle and the
/// size it holds.
final class LoadedCohereModel<Handle: Hashable & Sendable>: LoadedASRModel, Sendable {
  let handle: Handle
  let model: SpeechModelID
  init(handle: Handle, model: SpeechModelID) {
    self.handle = handle
    self.model = model
  }
}

/// #5414: Cohere Transcribe 2 on transcribe.cpp, one backend for both sizes. Every native call
/// goes through the driver to `TranscribeCppExecutor` (heart lane), which owns serialization,
/// abort and teardown order; this actor owns the model lifecycle: which size is selected, a
/// single-flight load with generation, warm-up readiness, the model scope, the result mapping
/// and the memory-pressure policy.
///
/// The load lifecycle reuses `WhisperLoadStateMachine` unchanged (its reasons are in that file),
/// as `TranscribeCppWhisperBackend` does. At most one size is ever resident: `select(_:)` frees
/// the other size before it returns.
///
/// The recording is decoded whole, as captured: no speech-range cut, no added trailing silence
/// (nothing measured says Cohere needs it; engine trial REPORT.md) and no silent-tail filter.
package actor TranscribeCppCohereBackend<Driver: CohereExecutorDriving>: CohereBackendDriving {
  package var isReady: Bool { loadState.isReady && !admissionClosed }
  package private(set) var selectedModel: SpeechModelID

  private let driver: Driver
  private var loadState: LoadState = .idle
  /// Bumped by every teardown BEFORE its transition (#1282), so a load or warm-up finishing
  /// later is recognizably stale.
  private var generation: UInt64 = 0
  private var loadSeq: UInt64 = 0
  /// The size the current (or last) load state was started for; scope reports name it.
  private var stateModel: SpeechModelID?
  /// Every handle the driver returned and this actor has not freed.
  private var liveHandles: Set<Driver.Handle> = []
  /// Native loads started since the last settle. A teardown with none has nothing to wait for;
  /// a cancelled load keeps this above zero until its session is closed.
  private var loadsSinceSettle = 0

  package private(set) var lastWarmupInferenceMs: Int?

  /// Resolves the ADMITTED GGUF file for a size, or nil when none is admitted. This backend
  /// never fetches.
  private let admittedModelPath: @Sendable (SpeechModelID) async -> String?
  private let warmupDeadlineSeconds: Double

  private let scopeIdentities: [SpeechModelID: ASRModelIdentity]
  typealias ScopeDelivery = @Sendable (UInt64, ASRModelScopeOwner.Snapshot) async -> Void
  private let deliverScope: ScopeDelivery?
  private var scopeSequence: UInt64 = 0
  private var scopeRequested: ASRModelIdentity?
  private var scopePhase: ASRModelScopeOwner.Phase?
  private var lastScopeReport: (sequence: UInt64, snapshot: ASRModelScopeOwner.Snapshot)?

  /// Runs `teardown` under the app's engine-mutation authorization and returns whether it ran
  /// it. `teardown` returns whether the model was actually unloaded.
  package typealias UnloadAuthorizer =
    @Sendable (_ teardown: @escaping @Sendable () async -> Bool) async -> Bool
  private var authorizeUnload: UnloadAuthorizer?
  /// `prepare()` waits until `bindMemoryPressure(authorizer:)` ran, so no model is resident
  /// before the pressure unload is authorized, whichever caller loads it.
  private var pressureBindingWaiters: [CheckedContinuation<Void, Never>] = []

  private var inFlight = 0
  private var admissionClosed = false
  /// The speech detector each meeting decode creates fresh; tests set their own.
  private var meetingSpeechSpans: MeetingSpeechSpans = MeetingWhisperPreparation.bundled
  /// Cohere may load only while it is the active heart engine. Set by `park()` or at
  /// construction; cleared only by `unpark()`.
  private var parked: Bool
  private var pressurePending = false
  private var pressureRunning = false
  private var pressureSource: (any DispatchSourceMemoryPressure)?

  package init(
    driver: Driver,
    initialModel: SpeechModelID,
    admittedModelPath: @escaping @Sendable (SpeechModelID) async -> String?,
    modelIdentities: [SpeechModelID: ASRModelIdentity] = [:],
    scopeOwner: ASRModelScopeOwner? = nil,
    initiallyParked: Bool = false
  ) {
    self.init(
      driver: driver, initialModel: initialModel, admittedModelPath: admittedModelPath,
      modelIdentities: modelIdentities, scopeDelivery: Self.delivery(to: scopeOwner),
      warmupDeadlineSeconds: 20, initiallyParked: initiallyParked)
  }

  /// Full initializer; tests shorten the warm-up ceiling and capture scope reports.
  init(
    driver: Driver,
    initialModel: SpeechModelID,
    admittedModelPath: @escaping @Sendable (SpeechModelID) async -> String?,
    modelIdentities: [SpeechModelID: ASRModelIdentity],
    scopeDelivery: ScopeDelivery?,
    warmupDeadlineSeconds: Double,
    initiallyParked: Bool = false
  ) {
    precondition(initialModel.family == .cohere, "not a Cohere model: \(initialModel)")
    self.driver = driver
    self.selectedModel = initialModel
    self.admittedModelPath = admittedModelPath
    self.scopeIdentities = modelIdentities
    self.deliverScope = scopeDelivery
    self.warmupDeadlineSeconds = warmupDeadlineSeconds
    self.parked = initiallyParked
  }

  private static func delivery(to owner: ASRModelScopeOwner?) -> ScopeDelivery? {
    guard let owner else { return nil }
    let deliver: ScopeDelivery = { (sequence: UInt64, snapshot: ASRModelScopeOwner.Snapshot) in
      await owner.observe(.cohere, sequence: sequence, snapshot: snapshot)
    }
    return deliver
  }

  var loadPhaseForTesting: LoadPhase { loadState.phase }

  // MARK: - Size

  package func select(_ model: SpeechModelID) async {
    precondition(model.family == .cohere, "not a Cohere model: \(model)")
    guard model != selectedModel else { return }
    // Set before the teardown's first suspension: a load starting after this reads the new size.
    selectedModel = model
    guard holdsOrOpensAModel else { return }
    let receipt = await unloadAndSettle()
    await AppLogger.shared.log(
      "Cohere size selected: \(model.rawValue) freed=\(receipt.freed)", level: .info,
      category: "TranscribeCppCohere")
  }

  /// Whether a teardown has anything to free or wait for.
  private var holdsOrOpensAModel: Bool {
    if unloading || !liveHandles.isEmpty || loadsSinceSettle > 0 { return true }
    if case .idle = loadState { return false }
    return true
  }

  // MARK: - Load

  /// Loads and warms the selected size, or throws `.notReady` when parked, during a teardown
  /// or when that size is not admitted. No download and no automatic repair: a download is the
  /// user's decision (as for Whisper, #1386 PR-2).
  package func prepare() async throws {
    while authorizeUnload == nil {
      await withCheckedContinuation {
        pressureBindingWaiters.append($0)
        testEventObserver?(.waitingForPressureBinding)
      }
    }
    guard !admissionClosed, !parked else { throw ASRError.notReady }
    let effects = await emit(.prepareRequested)
    for effect in effects {
      switch effect {
      case .joinLoad(let task):
        try await task.value
        return
      case .beginLoad:
        try await startLoad()
        return
      default:
        break
      }
    }
  }

  private func startLoad() async throws {
    let capturedGeneration = generation  // #1282: capture BEFORE any await
    let model = selectedModel
    loadSeq &+= 1
    let identity = LoadIdentity(generation: capturedGeneration, id: loadSeq)
    stateModel = model
    let task = Task<Void, Error> { try await self.runLoad(model: model, identity: identity) }
    await emit(.loadStarted(identity, task: task))
    try await task.value
  }

  private func runLoad(model: SpeechModelID, identity: LoadIdentity) async throws {
    let loaded: LoadedCohereModel<Driver.Handle>
    do {
      guard let path = await admittedModelPath(model) else { throw ASRError.notReady }
      await publishLoadingScope()
      guard identity.generation == generation else { throw ASRLoadSupersededError() }
      try Task.checkCancellation()
      let handle = try await loadHandle(path)
      liveHandles.insert(handle)
      loaded = LoadedCohereModel(handle: handle, model: model)
    } catch {
      await emit(.loadFailed(identity), failure: error)
      throw error
    }
    for effect in await emit(.loadSucceeded(kit: loaded, identity)) {
      switch effect {
      case .throwSuperseded:
        await release(loaded.handle)
        throw ASRLoadSupersededError()
      case .beginWarmup(let kit, let warmGeneration):
        do {
          try await runWarmupPhase(kit: kit, generation: warmGeneration)
        } catch {
          if !isCurrent(loaded.handle) { await release(loaded.handle) }
          throw error
        }
      default:
        break
      }
    }
  }

  private func loadHandle(_ path: String) async throws -> Driver.Handle {
    loadsSinceSettle += 1
    do {
      return try await driver.load(modelPath: path, lane: .heart)
    } catch let error as TranscribeCppError {
      throw TranscribeCppCohereError.loadFailed(status: error.status)
    } catch TranscribeCppExecutor.ExecutorError.cancelled {
      throw CancellationError()
    }
  }

  /// One silent 1 s warm-up decode before readiness flips, so the first press never pays the
  /// first-decode cost. Fail-open under the 20 s ceiling (#1275).
  private func runWarmupPhase(kit: any LoadedASRModel, generation warmGeneration: UInt64)
    async throws
  {
    lastWarmupInferenceMs = nil
    let warmupTask = Task<WarmupOutcome, Never> { await self.performWarmup(kit) }
    await emit(.warmupStarted(kit: kit, generation: warmGeneration, warmupTask: warmupTask))
    guard case .warming = loadState else { throw ASRLoadSupersededError() }
    if let outcome = await withDeadline(
      seconds: warmupDeadlineSeconds, operation: { await warmupTask.value })
    {
      await emit(.warmupResolved(outcome, generation: warmGeneration))
    } else {
      await emit(.warmupTimedOut(generation: warmGeneration))
      if let model = kit as? LoadedCohereModel<Driver.Handle> {
        let driver = driver
        Task {
          _ = await warmupTask.value
          await driver.waitForDrain(model.handle)
          await self.orphanWarmupDrained(warmGeneration)
        }
      }
    }
    guard warmGeneration == generation else { throw ASRLoadSupersededError() }
  }

  private func orphanWarmupDrained(_ orphanGeneration: UInt64) async {
    guard orphanGeneration == generation,
      case .ready(_, .some(let orphan)) = loadState, orphan.info.generation == orphanGeneration
    else { return }
    await emit(.drainResolved(didTimeOut: false, generation: orphanGeneration))
  }

  private func performWarmup(_ kit: any LoadedASRModel) async -> WarmupOutcome {
    guard let model = kit as? LoadedCohereModel<Driver.Handle> else {
      return .threw(desc: "warm-up skipped: unexpected model type")
    }
    let silence = [Float](repeating: 0, count: 16_000)  // 1 s at 16 kHz
    let start = ContinuousClock.now
    do {
      _ = try await driver.transcribe(
        model.handle, samples: silence, language: nil, lane: .heart, wordTimes: false,
        onInferenceEntered: nil)
      let elapsed = ContinuousClock.now - start
      return .completed(ms: Int(elapsed / .milliseconds(1)))
    } catch {
      return .threw(desc: error.localizedDescription)
    }
  }

  /// The vend gate: a clean ready model vends at once; an orphaned warm-up is drained under
  /// the same fail-open budget first.
  private func readyModelAfterWarmupDrain() async -> LoadedCohereModel<Driver.Handle>? {
    for effect in await emit(.vendRequested) {
      if case .beginDrain(let task, let drainGeneration) = effect {
        let outcome = await withDeadline(
          seconds: warmupDeadlineSeconds, operation: { await task.value })
        await emit(.drainResolved(didTimeOut: outcome == nil, generation: drainGeneration))
      }
    }
    return currentModel()
  }

  private func currentModel() -> LoadedCohereModel<Driver.Handle>? {
    guard case .ready(let kit, _) = loadState else { return nil }
    return kit as? LoadedCohereModel<Driver.Handle>
  }

  private func isCurrent(_ handle: Driver.Handle) -> Bool {
    switch loadState {
    case .warming(let kit, _, _, _), .ready(let kit, _):
      return (kit as? LoadedCohereModel<Driver.Handle>)?.handle == handle
    case .idle, .loading:
      return false
    }
  }

  @discardableResult
  private func release(_ handle: Driver.Handle) async -> Bool {
    guard liveHandles.remove(handle) != nil else { return false }
    await driver.unload(handle)
    return true
  }

  // MARK: - State machine plumbing

  @discardableResult
  private func emit(_ event: LoadEvent, failure: (any Error)? = nil) async -> [Effect] {
    let (next, effects) = WhisperLoadStateMachine.transition(
      loadState, on: event, generation: generation)
    let previous = loadState.phase
    loadState = next
    reportModelScope(from: previous, on: event, failure: failure)
    for effect in effects { await runSideEffect(effect) }
    if pressurePending, !pressureRunning, idleForPressure {
      Task { await self.servicePressure() }
    }
    return effects
  }

  /// The crash-report model tags, as `TranscribeCppWhisperBackend` reports them, naming the
  /// size this load state was started for.
  private func reportModelScope(
    from previous: LoadPhase, on event: LoadEvent, failure: (any Error)?
  ) {
    guard let deliverScope else { return }
    let current = loadState.phase
    let identity = stateModel.flatMap { scopeIdentities[$0] }
    var phase = scopePhase
    var requested = scopeRequested
    switch (previous, current) {
    case (.idle, .loading), (.ready, .loading):
      requested = identity
      phase = .loading
    case (.loading, .ready), (.warming, .ready):
      phase = .loaded
    case (.loading, .idle), (.warming, .idle):
      if case .loadFailed = event {
        if let failure,
          failure is CancellationError || failure is ASRLoadCancelledError
            || failure is ASRLoadSupersededError
        {
          phase = .cancelled
        } else {
          phase = .failed
        }
      } else {
        phase = .cancelled
      }
    default:
      break
    }
    let serving = loadState.isReady ? identity : nil
    let snapshot = ASRModelScopeOwner.Snapshot(
      requested: requested, phase: phase, serving: serving)
    let wasReady: Bool
    if case .ready = previous { wasReady = true } else { wasReady = false }
    let changed =
      phase != scopePhase || requested != scopeRequested || loadState.isReady != wasReady
    scopePhase = phase
    scopeRequested = requested
    guard changed else { return }
    scopeSequence &+= 1
    let sequence = scopeSequence
    lastScopeReport = (sequence, snapshot)
    Task { await deliverScope(sequence, snapshot) }
  }

  private func publishLoadingScope() async {
    guard let deliverScope, let report = lastScopeReport else { return }
    await deliverScope(report.sequence, report.snapshot)
  }

  private func runSideEffect(_ effect: Effect) async {
    switch effect {
    case .cancelLoadTask(let task): task.cancel()
    case .cancelWarmupTask(let task): task.cancel()
    case .cancelOrphanWarmupOnUnload(let task): task.cancel()
    case .recordWarmupMs(let ms):
      lastWarmupInferenceMs = ms
      await AppLogger.shared.log(
        "Cohere warm-up: completed(\(ms)ms)", level: .info, category: "TranscribeCppCohere")
    case .logWarmupThrew(let desc):
      await AppLogger.shared.log(
        "Cohere warm-up: threw(\(desc))", level: .info, category: "TranscribeCppCohere")
    case .logWarmupTimedOut:
      await AppLogger.shared.log(
        "Cohere warm-up: timed_out (fail-open ceiling)", level: .info,
        category: "TranscribeCppCohere")
    case .logBudgetExhaustedVend:
      await AppLogger.shared.log(
        "Cohere warm-up: budget already exhausted, vending without re-draining",
        level: .info, category: "TranscribeCppCohere")
    case .logDrainTimedOutVend:
      await AppLogger.shared.log(
        "Cohere warm-up: drain also timed_out, vending anyway", level: .info,
        category: "TranscribeCppCohere")
    case .beginLoad, .joinLoad, .beginWarmup, .beginDrain, .throwSuperseded:
      break
    }
  }

  // MARK: - Transcription

  static var sampleRate: Int { 16_000 }

  /// The language hint the engine receives: the caller's language only when Cohere was trained
  /// for it, otherwise none (the model decides).
  static func engineLanguage(_ requested: String?) -> String? {
    guard let requested, CohereLanguages.codes.contains(requested) else { return nil }
    return requested
  }

  package func transcribe(
    audioSamples: [Float], options: TranscriptionOptions, wordTimes: Bool,
    onInferenceEntered inferenceObserver: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    guard !admissionClosed else { throw ASRError.notReady }
    inFlight += 1
    defer { endOperation() }

    guard let model = await readyModelAfterWarmupDrain(), !admissionClosed else {
      throw ASRError.notReady
    }
    let language = Self.engineLanguage(options.language)
    let start = ContinuousClock.now
    try Task.checkCancellation()
    let run: TranscribeCppRunResult
    do {
      run = try await driver.transcribe(
        model.handle, samples: audioSamples, language: language, lane: .heart,
        wordTimes: wordTimes && CohereWordTimes.isEnabled, onInferenceEntered: inferenceObserver)
    } catch {
      let mapped = Self.mapRunError(error)
      if mapped is CancellationError {
        // Return only after the aborted native run physically ended, so occupancy never reads
        // idle while native work continues.
        await driver.waitForDrain(model.handle)
      }
      throw mapped
    }
    let elapsed = ContinuousClock.now - start
    return Self.mapResult(
      run, language: language, model: model.model, sampleCount: audioSamples.count,
      processingTime: Double(elapsed / .milliseconds(1)) / 1000, timed: wordTimes)
  }

  /// One EnviousMeet final-transcript decode on dictation's loaded model, at PREVIEW priority, as
  /// `TranscribeCppWhisperBackend.transcribeForMeeting`: dictation's own work preempts it, and
  /// that, or a model unloaded under it, throws `MeetingEngineYield` after the native run has
  /// ended. `model` is the size the meeting resolved to: when dictation holds the other size (it
  /// may have switched since the caller looked) this yields and decodes nothing, so one meeting
  /// never mixes two models.
  package func transcribeForMeeting(
    model: SpeechModelID, audioSamples: [Float], language: String?
  ) async throws -> ASRResult {
    guard !admissionClosed else { throw MeetingEngineYield() }
    inFlight += 1
    defer { endOperation() }
    guard let loaded = await readyModelAfterWarmupDrain(), !admissionClosed, loaded.model == model
    else { throw MeetingEngineYield() }
    let handle = loaded.handle
    return try await Self.meetingDecode(
      driver: driver, handle: handle, model: model, samples: audioSamples, language: language,
      route: "shared_model", detectSpeech: meetingSpeechSpans,
      isAdmitted: { await self.admitsMeetingDecode(on: handle) })
  }

  /// Whether `handle` is still the loaded model and admits a meeting decode's next native call.
  private func admitsMeetingDecode(on handle: Driver.Handle) -> Bool {
    !admissionClosed && currentModel()?.handle == handle
  }

  /// Tests give meeting decodes their own detector.
  func setMeetingSpeechSpans(_ spans: @escaping MeetingSpeechSpans) {
    meetingSpeechSpans = spans
  }

  static func mapRunError(_ error: any Error) -> any Error {
    switch error {
    case is CancellationError:
      return CancellationError()
    case TranscribeCppExecutor.ExecutorError.cancelled,
      TranscribeCppExecutor.ExecutorError.preempted:
      return CancellationError()
    case TranscribeCppExecutor.ExecutorError.modelUnavailable,
      TranscribeCppExecutor.ExecutorError.heartBusy:
      return ASRError.notReady
    case let native as TranscribeCppError where native.isAborted:
      return CancellationError()
    case let native as TranscribeCppError:
      return TranscribeCppCohereError.runFailed(status: native.status)
    default:
      return error
    }
  }

  /// Why a run stopped early, as the app stores it; nil for a complete run.
  static func incompleteReason(_ completion: TranscribeCppCompletion) -> ASRIncompleteReason? {
    switch completion {
    case .complete: nil
    case .truncated: .cutShort
    case .repetition: .repeated
    }
  }

  /// One native run over the whole input. A shortened run keeps its text (even empty) and
  /// says why; the reported language is the hint the engine received, never a guess. A file's
  /// result is `timed`: it carries its segment times and, when the engine gave any, its word
  /// times. Dictation's carries neither.
  static func mapResult(
    _ run: TranscribeCppRunResult, language: String?, model: SpeechModelID, sampleCount: Int,
    processingTime: TimeInterval, timed: Bool
  ) -> ASRResult {
    let text = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let segments =
      timed
      ? LiveTranscribeCppWhisperBackend.bindSegments(
        run.segments, text: text, envelope: 0..<sampleCount, originalSampleCount: sampleCount)
      : nil
    let words = segments.flatMap {
      CohereWordTimes.map(
        text: text, segments: $0,
        words: CohereWordTimes.words(of: run.segments, bound: $0, envelope: 0..<sampleCount),
        sampleCount: sampleCount)
    }
    return ASRResult(
      text: text, language: language,
      duration: Double(sampleCount) / Double(sampleRate),
      processingTime: processingTime, backendType: .cohere,
      wordTimings: words?.words, wordTimingCoverage: words?.coverage, segmentTimings: segments,
      incomplete: incompleteReason(run.completion), modelID: model)
  }

  // MARK: - Unload, park and memory pressure

  package func unload() async {
    await unloadAndSettle()
  }

  /// Engine switch away from Cohere: refuses every later load until `unpark()`, then unloads.
  /// `parked` is set before the first suspension.
  @discardableResult
  package func park() async -> UnloadReceipt {
    parked = true
    return await unloadAndSettle()
  }

  package func unpark() {
    parked = false
  }

  /// The one teardown behind `unload()`, `park()` and `select(_:)`. Returns only after every
  /// native session this backend's loads opened is closed. Coalesces concurrent callers.
  @discardableResult
  func unloadAndSettle() async -> UnloadReceipt {
    if unloading {
      return await withCheckedContinuation {
        unloadWaiters.append($0)
        testEventObserver?(.joinedUnload)
      }
    }
    unloading = true
    admissionClosed = true
    generation &+= 1
    let effects = await emit(.unloadRequested)
    for effect in effects {
      switch effect {
      case .cancelLoadTask(let task): _ = await task.result
      case .cancelWarmupTask(let task), .cancelOrphanWarmupOnUnload(let task): _ = await task.value
      default: break
      }
    }
    var freed = 0
    for handle in Array(liveHandles) {
      if await release(handle) { freed += 1 }
    }
    let remaining: Int
    if loadsSinceSettle > 0 {
      remaining = await driver.awaitSettled(openedOn: .heart)
      loadsSinceSettle = 0
    } else {
      remaining = 0
    }
    let receipt = UnloadReceipt(freed: freed, remaining: remaining)
    unloading = false
    admissionClosed = false
    let waiters = unloadWaiters
    unloadWaiters.removeAll()
    for waiter in waiters { waiter.resume(returning: receipt) }
    return receipt
  }

  private var unloading = false
  private var unloadWaiters: [CheckedContinuation<UnloadReceipt, Never>] = []

  /// Installs the unload authorizer, then starts the memory-pressure monitor, in one actor
  /// step; releases any `prepare()` waiting for it.
  package func bindMemoryPressure(authorizer: @escaping UnloadAuthorizer) {
    authorizeUnload = authorizer
    startMemoryPressureMonitoring()
    let waiters = pressureBindingWaiters
    pressureBindingWaiters = []
    for waiter in waiters { waiter.resume() }
  }

  private func startMemoryPressureMonitoring() {
    guard pressureSource == nil else { return }
    let source = DispatchSource.makeMemoryPressureSource(
      eventMask: [.warning, .critical], queue: .global(qos: .utility))
    source.setEventHandler { [weak self] in
      Task { await self?.handleMemoryPressure() }
    }
    source.resume()
    pressureSource = source
  }

  /// A memory-pressure event. Unloads through the authorized path only when no load, warm-up or
  /// decode runs; otherwise it is deferred until the last one ends. A refusal keeps the model.
  package func handleMemoryPressure() async {
    pressurePending = true
    await servicePressure()
  }

  private var idleForPressure: Bool {
    guard inFlight == 0 else { return false }
    switch loadState {
    case .idle: return true
    case .ready(_, let stale): return stale == nil
    case .loading, .warming: return false
    }
  }

  private func servicePressure() async {
    guard pressurePending, !pressureRunning, idleForPressure else { return }
    guard case .ready = loadState, let authorizeUnload else {
      pressurePending = false
      return
    }
    pressureRunning = true
    teardownRan = false
    let authorized = await authorizeUnload { [weak self] in await self?.pressureTeardown() ?? false
    }
    pressureRunning = false
    if !authorized || !teardownRan { pressurePending = false }
    if pressurePending, idleForPressure { Task { await self.servicePressure() } }
  }

  private var teardownRan = false

  private func pressureTeardown() async -> Bool {
    teardownRan = true
    guard case .ready = loadState else {
      pressurePending = false
      return false
    }
    guard idleForPressure else { return false }
    admissionClosed = true
    if let handle = currentModel()?.handle { await driver.waitForDrain(handle) }
    await unload()
    pressurePending = false
    await AppLogger.shared.log(
      "Cohere model unloaded for memory pressure (idle)", level: .info,
      category: "TranscribeCppCohere")
    return true
  }

  private func endOperation() {
    inFlight -= 1
    if pressurePending { Task { await self.servicePressure() } }
  }

  var operationCountsForTesting: (inFlight: Int, pressurePending: Bool) {
    (inFlight, pressurePending)
  }

  enum TestEvent: Sendable { case waitingForPressureBinding, joinedUnload }
  private var testEventObserver: (@Sendable (TestEvent) -> Void)?
  func setTestEventObserver(_ observer: (@Sendable (TestEvent) -> Void)?) {
    testEventObserver = observer
  }
}

// MARK: - Word times (#5414)

/// The word times of a Cohere file or meeting. Dictation never asks for them.
enum CohereWordTimes {
  /// The one switch: false makes every file and meeting run ask for no word times, and their
  /// results are then timed by the engine's segments (pieces of up to 35 s). Task-local only so
  /// that a test can run with it off; the app never overrides it.
  @TaskLocal static var isEnabled = true

  /// One word on the recording's clock; nil times when the engine's were not inside the audio.
  typealias Word = (text: String, startMs: Int?, endMs: Int?)

  /// The words of each segment in `bound` (the result of binding `segments` to their text), on
  /// the clock of the recording that `envelope` is a part of. When a segment could not be bound,
  /// which words belong to which bound segment is not known, so none has any.
  static func words(
    of segments: [TranscribeCppSegment], bound: [ASRSegmentTiming], envelope: Range<Int>
  ) -> [[Word]] {
    let written = segments.filter {
      !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    guard written.count == bound.count else { return bound.map { _ in [] } }
    let sampleRate = Int64(AudioConstants.sampleRate)
    let endMs = Int64(envelope.count) * 1000 / sampleRate
    let offsetMs = Int64(envelope.lowerBound) * 1000 / sampleRate
    return written.map { segment in
      segment.words.map { word in
        guard word.startMs >= 0, word.endMs >= word.startMs, word.startMs < endMs else {
          return (word.text, nil, nil)
        }
        return (
          word.text, Int(word.startMs + offsetMs), Int(min(word.endMs, endMs) + offsetMs)
        )
      }
    }
  }

  /// Binds each segment's words to `text` through `WordTimingRangeMapper`.
  ///
  /// The rule for a recording where only some segments have word times: it stays word-timed. A
  /// segment with no timed word is one entry over its whole text with the segment's own time,
  /// which `coverage` counts as untimed. Nil when no segment has a timed word: the result is
  /// then timed by `segments` alone.
  static func map(
    text: String, segments: [ASRSegmentTiming], words: [[Word]], sampleCount: Int
  ) -> (words: [ASRWordTiming], coverage: ASRWordTimingCoverage)? {
    guard words.contains(where: { !$0.isEmpty }) else { return nil }
    let utf16 = text.utf16
    var pieces: [WordTimingRangeMapper.Piece] = []
    for (segment, spoken) in zip(segments, words) {
      let lower = utf16.index(utf16.startIndex, offsetBy: segment.range.lowerBound)
      let upper = utf16.index(utf16.startIndex, offsetBy: segment.range.upperBound)
      for piece in Self.pieces(
        of: spoken, in: text[lower..<upper], at: segment.range.lowerBound)
      {
        // Japanese and Chinese segments follow each other with no space, so one run of the text
        // can hold several: the mapper takes a run whole.
        if let last = pieces.last, last.span.upperBound == piece.span.lowerBound {
          pieces[pieces.count - 1] = WordTimingRangeMapper.Piece(
            span: last.span.lowerBound..<piece.span.upperBound, words: last.words + piece.words)
        } else {
          pieces.append(piece)
        }
      }
    }
    let mapped = WordTimingRangeMapper.map(
      text: text,
      audioDurationMs: Int(Int64(sampleCount) * 1000 / Int64(AudioConstants.sampleRate)),
      pieces: pieces)
    guard mapped.coverage.timed > 0 else { return nil }
    var next = 0
    var wordless: [ASRSegmentTiming] = []
    for segment in segments where segment.hasUsableBounds {
      while next < mapped.words.count,
        mapped.words[next].range.upperBound <= segment.range.lowerBound
      {
        next += 1
      }
      let inside = mapped.words[next...].prefix { $0.range.lowerBound < segment.range.upperBound }
      if !inside.contains(where: { $0.startMs != nil }) { wordless.append(segment) }
    }
    return (
      WordTimingRangeMapper.replacing(mapped.words, in: text, with: wordless), mapped.coverage
    )
  }

  /// One segment's `text` as mapper pieces, one per whitespace-separated run, with the words
  /// written as `text` has them.
  ///
  /// The library gives no word for punctuation that stands alone, nor for a Japanese or Chinese
  /// character its timing vocabulary does not hold. Such a character is an untimed word of its
  /// own (with those beside it). Punctuation joins the word before it (an opening bracket or
  /// quote, the word after it), as it does in a language with spaces. A run in another script
  /// that the engine split (a Latin name in a Japanese sentence) is one word.
  private static func pieces(of words: [Word], in text: Substring, at offset: Int)
    -> [WordTimingRangeMapper.Piece]
  {
    let characters = Array(text)
    var positions = [offset]
    positions.reserveCapacity(characters.count + 1)
    for character in characters {
      positions.append(positions[positions.count - 1] + character.utf16.count)
    }
    let placed = place(words, in: characters)
    if placed == nil, !words.isEmpty, !WordTimingRangeMapper.isSpaceFreeScript(text) {
      // The words do not follow the text. With spaces the mapper can still bind the ones that
      // fit one way only; without them it has nothing to go by.
      return [
        WordTimingRangeMapper.Piece(
          span: offset..<positions[characters.count],
          words: words.map { (word: $0.text, startMs: $0.startMs, endMs: $0.endMs) })
      ]
    }

    typealias Entry = (word: String, startMs: Int?, endMs: Int?)
    var pieces: [WordTimingRangeMapper.Piece] = []
    var remaining = (placed ?? [])[...]
    var start = 0
    while start < characters.count {
      guard !characters[start].isWhitespace else {
        start += 1
        continue
      }
      let end = characters[start...].firstIndex(where: \.isWhitespace) ?? characters.count
      let inside = remaining.prefix { $0.range.lowerBound < end }
      remaining = remaining.dropFirst(inside.count)
      let run = String(characters[start..<end])
      var entries: [Entry] = []
      if let first = inside.first, let last = inside.last,
        !WordTimingRangeMapper.isSpaceFreeScript(run[...])
      {
        entries = [(run, first.word.startMs, last.word.endMs)]
      } else {
        // `open` is the word being written; its text ends where the next entry begins.
        var open: (from: Int, word: Word?) = (start, nil)
        var gapStart = start
        for item in inside {
          let gap = gapStart..<item.range.lowerBound
          if let letter = characters[gap].firstIndex(where: isSpoken) {
            let untimed =
              characters[gap.lowerBound..<letter].firstIndex(where: opensQuoteOrBracket) ?? letter
            if open.word != nil {
              entries.append(
                (String(characters[open.from..<untimed]), open.word?.startMs, open.word?.endMs))
              open = (untimed, nil)
            }
            let lastLetter = characters[gap].lastIndex(where: isSpoken) ?? letter
            let next =
              characters[(lastLetter + 1)..<gap.upperBound].firstIndex(where: opensQuoteOrBracket)
              ?? gap.upperBound
            entries.append((String(characters[open.from..<next]), nil, nil))
            open = (next, item.word)
          } else if open.word != nil {
            let next = characters[gap].firstIndex(where: opensQuoteOrBracket) ?? gap.upperBound
            entries.append(
              (String(characters[open.from..<next]), open.word?.startMs, open.word?.endMs))
            open = (next, item.word)
          } else {
            open.word = item.word
          }
          gapStart = item.range.upperBound
        }
        if open.word != nil, let letter = characters[gapStart..<end].firstIndex(where: isSpoken) {
          let untimed =
            characters[gapStart..<letter].firstIndex(where: opensQuoteOrBracket) ?? letter
          entries.append(
            (String(characters[open.from..<untimed]), open.word?.startMs, open.word?.endMs))
          open = (untimed, nil)
        }
        entries.append((String(characters[open.from..<end]), open.word?.startMs, open.word?.endMs))
      }
      pieces.append(
        WordTimingRangeMapper.Piece(span: positions[start]..<positions[end], words: entries))
      start = end
    }
    return pieces
  }

  /// Where the words stand in `text`, in order; nil when they do not all fit. Only a word with
  /// one possible place is returned: its earliest place (every word as far left as it goes) and
  /// its latest are the same. The others could be either of two, so they are left out.
  private static func place(_ words: [Word], in text: [Character])
    -> [(range: Range<Int>, word: Word)]?
  {
    let spoken = words.map { Array($0.text.trimmingCharacters(in: .whitespacesAndNewlines)) }
    func holds(_ word: [Character], at index: Int) -> Bool {
      text[index..<(index + word.count)].elementsEqual(word)
    }
    var earliest: [Int] = []
    var cursor = 0
    for word in spoken {
      while cursor + word.count <= text.count, !holds(word, at: cursor) { cursor += 1 }
      guard cursor + word.count <= text.count else { return nil }
      earliest.append(cursor)
      cursor += word.count
    }
    var placed: [(range: Range<Int>, word: Word)] = []
    var limit = text.count
    for index in words.indices.reversed() {
      let word = spoken[index]
      var at = limit - word.count
      while at >= 0, !holds(word, at: at) { at -= 1 }
      guard at >= 0 else { return nil }
      limit = at
      if at == earliest[index], !word.isEmpty, !word.contains(where: \.isWhitespace) {
        placed.append((at..<(at + word.count), words[index]))
      }
    }
    return placed.reversed()
  }

  private static func isSpoken(_ character: Character) -> Bool {
    character.isLetter || character.isNumber
  }

  private static func opensQuoteOrBracket(_ character: Character) -> Bool {
    switch character.unicodeScalars.first?.properties.generalCategory {
    case .openPunctuation, .initialPunctuation: true
    default: false
    }
  }
}
