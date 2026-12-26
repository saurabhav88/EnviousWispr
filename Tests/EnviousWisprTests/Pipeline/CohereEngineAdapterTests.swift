import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprPipeline

// MARK: - CohereEngineAdapterTests (#5414)
//
// `CohereEngineAdapter` over a fake `CohereBackendDriving` actor, so no model loads. When these
// fail, a Cohere dictation pastes nothing where it kept text, retries a loop it cannot escape,
// reports "no speech" for a failed run, or keeps running after the user cancelled.

@MainActor
@Suite(.tags(.productOutcome)) struct CohereEngineAdapterTests {

  // MARK: Helpers

  private static let largeIdentity = ASRModelIdentity(
    name: "cohere-large-gguf", revision: "abcdef1234", variant: "q8")
  private static let smallIdentity = ASRModelIdentity(
    name: "cohere-small-gguf", revision: nil, variant: "q8")

  private func makeAdapter(
    _ backend: FakeCohereBackend, faults: BatchDecodeFaultController? = nil
  ) -> CohereEngineAdapter {
    CohereEngineAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting,
      modelIdentity: { model in
        switch model {
        case .cohereLarge: return Self.largeIdentity
        case .cohereSmall: return Self.smallIdentity
        default: return nil
        }
      },
      batchDecodeFaultController: faults)
  }

  /// One second of capture, and a different (shorter) conditioned buffer the adapter must ignore.
  private static let capture = [Float](repeating: 0.1, count: 16_000)
  private static let conditioned = [Float](repeating: 0.2, count: 4_000)

  private func beginWithCapture(_ adapter: CohereEngineAdapter) async throws -> SessionID {
    let session = SessionID()
    try await adapter.beginSession(session, options: .default, streaming: false)
    adapter.observeSpeechSegments([], rawCaptureSamples: Self.capture)
    return session
  }

  private static func result(
    _ text: String, incomplete: ASRIncompleteReason? = nil, model: SpeechModelID? = .cohereLarge
  ) -> ASRResult {
    ASRResult(
      text: text, language: "en", duration: 9, processingTime: 0.5, backendType: .cohere,
      incomplete: incomplete, modelID: model)
  }

  // MARK: Identity and capabilities

  @Test("Cohere declares its family, runs batch only, detects no language, decodes the raw capture")
  func identityAndCapabilities() {
    let adapter = makeAdapter(FakeCohereBackend())
    #expect(adapter.engineIdentity.backendType == .cohere)
    #expect(adapter.capabilities.supportsStreaming == false)
    #expect(adapter.capabilities.supportsLanguageDetection == false)
    #expect(adapter.capabilities.decodesConditionedBatchSamples == false)
  }

  // MARK: Partial text (plan §3.4)

  @Test(
    "kept text from a repeating or cut-short run is pasted as a transcript with its flag",
    arguments: [ASRIncompleteReason.repeated, .cutShort])
  func keptTextIsATranscript(reason: ASRIncompleteReason) async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result("  hello there  ", incomplete: reason))
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)

    let outcome = await adapter.finalize(batchSamples: Self.conditioned)

    guard case .transcript(let result) = outcome else {
      Issue.record("expected a transcript, got \(outcome)")
      return
    }
    #expect(result.text == "hello there")
    #expect(result.incomplete == reason)
    #expect(result.modelID == .cohereLarge)
    #expect(result.backendType == .cohere)
    #expect(result.duration == 1.0, "duration comes from the capture, not the backend")
    #expect(adapter.lastResult?.incomplete == reason)
    #expect(await backend.lastSampleCount == Self.capture.count, "decodes the raw capture")
    #expect(await backend.wordTimes == [false], "dictation asks for no word times")
  }

  // MARK: Digital silence at the ends (#5414 night tune)

  @Test("only the exact zeros at either end are dropped; interior zeros and silence stay")
  func trimmingDigitalSilenceValues() {
    #expect(
      CohereEngineAdapter.trimmingDigitalSilence([0, 0, 0.5, 0, -0.25, 0]) == [0.5, 0, -0.25])
    #expect(CohereEngineAdapter.trimmingDigitalSilence([0.5, 0.25]) == [0.5, 0.25])
    #expect(CohereEngineAdapter.trimmingDigitalSilence([0, 0, 0]) == [0, 0, 0])
    #expect(CohereEngineAdapter.trimmingDigitalSilence([]) == [])
    #expect(CohereEngineAdapter.trimmingDigitalSilence([1e-7, 0]) == [1e-7], "quiet sound is kept")
  }

  /// Half a second of device zeros, 1.25 s of sound, a quarter second of zeros.
  private static let zeroEdgedCapture =
    [Float](repeating: 0, count: 8_000) + [Float](repeating: 0.1, count: 20_000)
    + [Float](repeating: 0, count: 4_000)

  @Test(
    "Small decodes the capture without its zero ends; Large decodes it whole",
    arguments: [(SpeechModelID.cohereSmall, 20_000), (.cohereLarge, 32_000)])
  func digitalSilenceTrimmedForSmallOnly(model: SpeechModelID, expectedCount: Int) async throws {
    let backend = FakeCohereBackend()
    await backend.select(model)
    await backend.setResult(Self.result("hello there", model: model))
    let adapter = makeAdapter(backend)
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)
    adapter.observeSpeechSegments([], rawCaptureSamples: Self.zeroEdgedCapture)

    let outcome = await adapter.finalize(batchSamples: Self.conditioned)

    guard case .transcript(let result) = outcome else {
      Issue.record("expected a transcript, got \(outcome)")
      return
    }
    #expect(result.duration == 2.0, "duration still comes from the whole capture")
    let sent = await backend.lastSamples
    #expect(sent.count == expectedCount)
    #expect(sent.first == (model == .cohereSmall ? 0.1 : 0))
  }

  @Test("a Small retry decodes the same trimmed audio")
  func smallRetryTrimsToo() async throws {
    let backend = FakeCohereBackend()
    await backend.select(.cohereSmall)
    await backend.setResult(Self.result("hello there", model: .cohereSmall))
    let adapter = makeAdapter(backend)
    try await adapter.beginSession(SessionID(), options: .default, streaming: false)

    _ = await adapter.retryDecode(inputSamples: Self.zeroEdgedCapture)

    #expect(await backend.lastSamples.count == 20_000)
  }

  #if DEBUG
    @Test("an armed load fault fails one Cohere load, and the next load works")
    func loadFaultFailsOneLoad() async throws {
      let faults = BatchDecodeFaultController(whisperBackend: nil, asrManager: nil)
      let adapter = makeAdapter(FakeCohereBackend(), faults: faults)
      faults.cohereFaults.armLoadFailure()

      await #expect(throws: ASREngineError.self) { try await adapter.warmUp(modelReceipt: nil) }
      #expect(adapter.readiness == .notReady)
      try await adapter.warmUp(modelReceipt: nil)
      #expect(adapter.readiness == .ready)
    }

    @Test("an armed repeat fault marks one decode, text kept, and the next decode is clean")
    func repeatFaultMarksOneDecode() async throws {
      let faults = BatchDecodeFaultController(whisperBackend: nil, asrManager: nil)
      let backend = FakeCohereBackend()
      await backend.setResult(Self.result("hello there"))
      let adapter = makeAdapter(backend, faults: faults)
      faults.cohereFaults.armRepeatedResult()

      for expected in [ASRIncompleteReason.repeated, nil] {
        _ = try await beginWithCapture(adapter)
        guard case .transcript(let result) = await adapter.finalize(batchSamples: Self.conditioned)
        else {
          Issue.record("expected a transcript")
          return
        }
        #expect(result.text == "hello there")
        #expect(result.incomplete == expected)
      }
    }
  #endif

  @Test("a complete run keeps its text and carries no flag")
  func completeRunHasNoFlag() async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result("hello", model: .cohereSmall))
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)

    let outcome = await adapter.finalize(batchSamples: Self.conditioned)

    guard case .transcript(let result) = outcome else {
      Issue.record("expected a transcript, got \(outcome)")
      return
    }
    #expect(result.incomplete == nil)
    #expect(result.modelID == .cohereSmall)
  }

  @Test("no text left after a repeating run is a failure, and its retry does not decode again")
  func emptyIncompleteFailsAndRetryDoesNotDecode() async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result("   ", incomplete: .repeated))
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)

    let outcome = await adapter.finalize(batchSamples: Self.conditioned)
    guard case .failed(.decodeFailed) = outcome else {
      Issue.record("expected .failed(.decodeFailed), never \"no speech\"; got \(outcome)")
      return
    }
    #expect(adapter.lastResult == nil)

    let retry = await adapter.retryDecode(inputSamples: Self.capture)
    guard case .failed(.decodeFailed) = retry else {
      Issue.record("expected the same failure from the retry, got \(retry)")
      return
    }
    #expect(await backend.transcribeCount == 1, "the retry must not decode the same loop again")
  }

  @Test("an ordinary decode failure is retried with a real second decode")
  func ordinaryFailureRetriesForReal() async throws {
    let backend = FakeCohereBackend()
    await backend.setError(FakeCohereError.runFailed)
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)

    guard case .failed(.decodeFailed) = await adapter.finalize(batchSamples: Self.conditioned)
    else {
      Issue.record("expected the first decode to fail")
      return
    }
    await backend.setError(nil)
    await backend.setResult(Self.result("rescued"))

    let retry = await adapter.retryDecode(inputSamples: Self.capture)

    guard case .transcript(let result) = retry else {
      Issue.record("expected the retry to rescue the text, got \(retry)")
      return
    }
    #expect(result.text == "rescued")
    #expect(await backend.transcribeCount == 2)
  }

  @Test("a complete run with no text is \"empty\", not a failure")
  func completeEmptyIsEmpty() async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result(""))
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)

    let outcome = await adapter.finalize(batchSamples: Self.conditioned)

    guard case .empty(hadSpeechEvidence: true) = outcome else {
      Issue.record("expected .empty(hadSpeechEvidence: true), got \(outcome)")
      return
    }
  }

  // MARK: Cancel

  @Test("a cancel during the decode ends the session as cancelled")
  func cancelMidDecode() async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result("too late"))
    await backend.setHoldTranscribe(true)
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)

    let finalize = Task { await adapter.finalize(batchSamples: Self.conditioned) }
    await backend.waitForTranscribeCount(1)
    await adapter.cancel()
    await backend.releaseTranscribe()
    let outcome = await finalize.value

    guard case .cancelled = outcome else {
      Issue.record("expected .cancelled, got \(outcome)")
      return
    }
    #expect(adapter.lastResult == nil, "a cancelled session keeps no text")
  }

  // MARK: Engine switch and Remove

  @Test("the driver's park, unpark and Remove reach the Cohere backend")
  func parkUnparkAndRemoveForward() async throws {
    let backend = FakeCohereBackend()
    let adapter = makeAdapter(backend)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)

    let parking: any ASREngineParking = adapter
    #expect(await parking.parkEngine() == UnloadReceipt(freed: 1, remaining: 0))
    #expect(adapter.readiness == .notReady)
    await #expect(throws: (any Error).self) { try await adapter.warmUp(modelReceipt: nil) }

    await parking.unparkEngine()
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.readiness == .ready)

    await parking.unloadModel()
    #expect(adapter.readiness == .notReady)
    #expect(await backend.parkCount == 1)
    #expect(await backend.unparkCount == 1)
    #expect(await backend.unloadCount == 1)
  }

  // MARK: Model identity

  @Test("the reported model follows the size the backend serves")
  func modelIdentityFollowsSelectedSize() async throws {
    let backend = FakeCohereBackend()
    let adapter = makeAdapter(backend)
    #expect(adapter.servingModelIdentity == nil, "nothing is serving before a warm-up")

    let receipt = WarmUpModelReceipt()
    try await adapter.warmUp(modelReceipt: receipt)
    #expect(adapter.servingModelIdentity == Self.largeIdentity)
    #expect(receipt.attribution?.identity == Self.largeIdentity)
    #expect(receipt.attribution?.loaded == true)

    _ = await adapter.parkEngine()
    await backend.select(.cohereSmall)
    await adapter.unparkEngine()
    try await adapter.warmUp(modelReceipt: nil)
    #expect(adapter.servingModelIdentity == Self.smallIdentity)
    #expect(adapter.requestedModelIdentity() == Self.smallIdentity)
  }

  @Test("a press records while loading only after the app itself freed the model")
  func onlyAnAppUnloadAllowsRecordingWhileReloading() async throws {
    let adapter = makeAdapter(FakeCohereBackend())
    #expect(adapter.canRecordWhileReloading == false, "not loaded yet in this launch")
    try await adapter.warmUp(modelReceipt: nil)
    _ = await adapter.memoryPressureAuthorizer()({ true })
    #expect(adapter.canRecordWhileReloading)
    await adapter.unloadModel()
    #expect(adapter.canRecordWhileReloading == false, "the person removed the model")
    let badFile = TranscribeCppCohereError.loadFailed(status: 3)
    let otherFailure = TranscribeCppCohereError.loadFailed(status: 1)
    #expect(adapter.loadFailureNeedsUserAction(badFile))
    #expect(adapter.loadFailureNeedsUserAction(otherFailure) == false)
  }

  // MARK: Construction

  @Test("the factory builds a Cohere adapter and starts its memory-pressure binding")
  func factoryStartsMemoryPressureBinding() async throws {
    let backend = FakeCohereBackend()
    let adapter = KernelAdapterFactory.makeCohereAdapter(
      backend: backend, engineMutationScope: .alwaysAllowedForTesting,
      vendorDecodeOccupancy: VendorDecodeOccupancy(), modelIdentity: { _ in nil })
    #expect(adapter.engineIdentity.backendType == .cohere)
    let cohere = try #require(adapter as? CohereEngineAdapter)
    let binding = try #require(cohere.memoryPressureBinding, "bound at construction")
    await binding.value
    #expect(await backend.bindCount == 1)
  }

  // MARK: Adapter to History row

  /// The whole chain in one test: a flagged run decoded by the real adapter, then the production
  /// finalization `store` closure reading that same adapter, then the saved History row. The
  /// metadata-propagation suite checks the closure with a `FakeEngine`; this one proves the
  /// adapter's own `lastResult` is what reaches the row.
  @Test("a cut-short Cohere run saves its model and incomplete flag on the History row")
  func flaggedRunReachesTheSavedTranscript() async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result("kept words", incomplete: .cutShort, model: .cohereSmall))
    let adapter = makeAdapter(backend)
    _ = try await beginWithCapture(adapter)
    guard case .transcript = await adapter.finalize(batchSamples: Self.conditioned) else {
      Issue.record("expected a transcript from the adapter")
      return
    }

    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "kept words"
    let saved = CohereSavedTranscriptBox()
    let wiring = KernelFinalizationWiring(
      outcome: outcome,
      context: KernelSessionContext(),
      adapter: adapter,
      steps: LimbSteps(
        snippetExpansion: SnippetExpansionStep(),
        wordCorrection: WordCorrectionStep(),
        learnedWordCheck: LearnedWordCheckStep(),
        fillerRemoval: FillerRemovalStep(),
        emojiFormatter: EmojiFormatterStep(),
        inverseTextNormalization: InverseTextNormalizationStep(),
        englishSpelling: EnglishSpellingStep(target: .text),
        llmPolish: LLMPolishStep(
          keychainManager: KeychainManager(), localPolishers: .llamaForTests),
        englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
        emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep()),
      textProcessingRunner: TextProcessingRunner(),
      save: { transcript, _ in
        saved.transcript = transcript
        return nil
      },
      deliverPaste: { _ in
        PasteDeliveryResult(
          tier: .cgEvent, durationMs: 1,
          outcome: .delivered(tier: .cgEvent, durationMs: 1))
      },
      pasteCompletionRegistry: nil,
      copyToClipboard: { _, _ in true })

    try await wiring.store("kept words", UUID(), .ordinary)

    let transcript = try #require(saved.transcript)
    #expect(transcript.backendType == .cohere)
    #expect(transcript.speechModelRaw == "cohere-small")
    #expect(transcript.incompleteRaw == "cut_short")
    #expect(transcript.incomplete == .cutShort)
    #expect(transcript.duration == 1.0, "duration comes from the capture")
  }

  // MARK: H2 & H3 — abandonStuckLoad, unusedReload, and session-scoped cancel

  @Test("abandonStuckLoad unloads a stuck Cohere load, clears warming, and lets the next take load")
  func abandonStuckLoadUnloadsAndRecovers() async throws {
    let backend = FakeCohereBackend()
    let adapter = makeAdapter(backend)
    await backend.setHoldPrepare(true, checkCancellation: true)
    let warmTask = Task { try await adapter.warmUp(modelReceipt: nil) }
    await backend.waitForPrepareCount(1)
    #expect(adapter.readiness == .warming)

    await adapter.abandonStuckLoad()
    await backend.releasePrepare()
    await #expect(throws: (any Error).self) { try await warmTask.value }
    #expect(await backend.unloadCount == 1)
    #expect(adapter.readiness == .notReady)

    await backend.setHoldPrepare(false)
    try await adapter.warmUp(modelReceipt: nil)
    #expect(await backend.prepareCount == 2)
    #expect(adapter.readiness == .ready)
  }

  @Test("cancelSession preserves an in-flight Cohere reload when the app freed the model")
  func cancelSessionPreservesFreedModelReload() async throws {
    let backend = FakeCohereBackend()
    let adapter = makeAdapter(backend)
    try await adapter.warmUp(modelReceipt: nil)
    adapter.applyUnloadPolicy(.immediately)
    // deadline-fallback: Cohere's own unload is a detached task with no signal.
    for _ in 0..<500 where !adapter.canRecordWhileReloading {
      try await Task.sleep(for: .milliseconds(10))
    }
    #expect(adapter.canRecordWhileReloading)

    await backend.setHoldPrepare(true, checkCancellation: true)
    let sid = SessionID()
    try await adapter.beginSession(sid, options: .default, streaming: false)
    let warmTask = Task { try await adapter.warmUp(modelReceipt: nil) }
    await backend.waitForPrepareCount(2)

    await adapter.cancelSession(sid)
    await backend.releasePrepare()
    try await warmTask.value
    #expect(adapter.readiness == .ready)
    #expect(await backend.unloadCount == 1)
  }

  @Test("stale cancelSession(A) leaves session B intact; cancelSession(B) aborts B")
  func sessionScopedCancelProtectsNewerAndAbortsMatching() async throws {
    let backend = FakeCohereBackend()
    await backend.setResult(Self.result("session b text"))
    let adapter = makeAdapter(backend)
    try await adapter.warmUp(modelReceipt: nil)

    let sidA = SessionID()
    try await adapter.beginSession(sidA, options: .default, streaming: false)
    let cancelA = Task { await adapter.cancelSession(sidA) }
    let sidB = SessionID()
    try await adapter.beginSession(sidB, options: .default, streaming: false)
    await cancelA.value
    await adapter.cancelSession(sidA)

    adapter.observeSpeechSegments([], rawCaptureSamples: Self.capture)
    let outcomeB = await adapter.finalize(batchSamples: Self.conditioned)
    guard case .transcript(let result) = outcomeB else {
      Issue.record("expected transcript for session B, got \(outcomeB)")
      return
    }
    #expect(result.text == "session b text")

    let sidC = SessionID()
    try await adapter.beginSession(sidC, options: .default, streaming: false)
    await adapter.cancelSession(sidC)
    let outcomeC = await adapter.finalize(batchSamples: Self.conditioned)
    if case .cancelled = outcomeC {
    } else {
      Issue.record("expected .cancelled for session C, got \(outcomeC)")
    }
  }

  #if DEBUG
    @Test("makeForCohere builds a Cohere driver whose park reaches the Cohere backend")
    func makeForCohereBuildsACohereDriver() async throws {
      let backend = FakeCohereBackend()
      let audio = FakeAudioCapture()
      let vad = KernelDictationDriverFactory.makeSharedVADSignalSource(audioCapture: audio)
      let driver = KernelDictationDriverFactory.makeForCohere(
        inputs: KernelDictationDriverFactory.CohereInputs(
          audioCapture: audio, cohereBackend: backend, vadSignalSource: vad,
          historyCommit: DictationRuntimeFixtures.historyCommit(writingTo: TranscriptStore()),
          keychainManager: KeychainManager(), localPolishers: .llamaForTests,
          captureTelemetry: CaptureTelemetryState(),
          pasteCompletionRegistry: PasteCompletionRegistry(),
          engineMutationScope: .alwaysAllowedForTesting,
          vendorDecodeOccupancy: VendorDecodeOccupancy(), cohereModelIdentity: { _ in nil },
          revealPatience: PasteRevealPatience(), snippetStartup: .alreadyReady))
      #expect(driver.llmPolish.backend == .cohere)
      #expect(await backend.prepareCount == 0, "building the driver loads nothing")
      #expect(await driver.parkEngine() == UnloadReceipt(freed: 1, remaining: 0))
      #expect(await backend.parkCount == 1)
    }
  #endif
}

@MainActor
private final class CohereSavedTranscriptBox {
  var transcript: Transcript?
}

// MARK: - FakeCohereBackend

private enum FakeCohereError: Error { case runFailed }

/// The `CohereBackendDriving` double: configurable result or error, an optional hold inside
/// `transcribe` for cancel tests, and call counters. A parked fake refuses `prepare()`.
actor FakeCohereBackend: CohereBackendDriving {
  var isReady = false
  var selectedModel: SpeechModelID = .cohereLarge
  var lastWarmupInferenceMs: Int?

  private var result = ASRResult(
    text: "fake", language: "en", duration: 1, processingTime: 0.1, backendType: .cohere,
    modelID: .cohereLarge)
  private var error: (any Error)?
  private var holdTranscribe = false
  private var held: CheckedContinuation<Void, Never>?
  private var parked = false
  private var transcribeWaiters = CountWaiters("transcribeCount")

  private(set) var transcribeCount = 0
  private(set) var lastSampleCount: Int?
  private(set) var lastSamples: [Float] = []
  /// Per decode, whether the caller asked for word times.
  private(set) var wordTimes: [Bool] = []
  private(set) var prepareCount = 0
  private(set) var parkCount = 0
  private(set) var unparkCount = 0
  private(set) var unloadCount = 0
  private(set) var bindCount = 0

  func setResult(_ value: ASRResult) { result = value }
  func setError(_ value: (any Error)?) { error = value }
  func setHoldTranscribe(_ value: Bool) { holdTranscribe = value }

  func releaseTranscribe() {
    held?.resume()
    held = nil
  }

  /// Signal wait on `transcribeCount`, with a timeout net that records a failure.
  func waitForTranscribeCount(_ target: Int, timeout: Duration = .seconds(5)) async {
    if transcribeCount >= target { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)  // deadline-fallback: net around the count signal
      await self?.resumeTranscribeWaiter(id)
    }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      transcribeWaiters.install(id: id, target: target, continuation)
    }
    timeoutTask.cancel()
  }

  private func resumeTranscribeWaiter(_ id: UUID) { transcribeWaiters.resume(id: id) }

  func select(_ model: SpeechModelID) async {
    guard model != selectedModel else { return }
    isReady = false
    selectedModel = model
  }

  private var holdPrepare = false
  private var checkCancelOnPrepare = false
  private var prepareWaiters = CountWaiters("prepareCount")
  private var heldPrepares: [CheckedContinuation<Void, Never>] = []
  func setHoldPrepare(_ value: Bool = true, checkCancellation: Bool = false) {
    holdPrepare = value
    checkCancelOnPrepare = checkCancellation
  }
  func releasePrepare() { if !heldPrepares.isEmpty { heldPrepares.removeFirst().resume() } }

  func waitForPrepareCount(_ target: Int, timeout: Duration = .seconds(5)) async {
    if prepareCount >= target { return }
    let id = UUID()
    let timeoutTask = Task { [weak self] in
      try? await Task.sleep(for: timeout)  // deadline-fallback: net around the count signal
      await self?.resumePrepareWaiter(id)
    }
    await withCheckedContinuation { prepareWaiters.install(id: id, target: target, $0) }
    timeoutTask.cancel()
  }

  private func resumePrepareWaiter(_ id: UUID) { prepareWaiters.resume(id: id) }

  func prepare() async throws {
    prepareCount += 1
    prepareWaiters.notify(reached: prepareCount)
    if parked { throw ASRError.notReady }
    if holdPrepare { await withCheckedContinuation { heldPrepares.append($0) } }
    if checkCancelOnPrepare { try Task.checkCancellation() }
    isReady = true
  }

  func transcribe(
    audioSamples: [Float], options: TranscriptionOptions, wordTimes: Bool,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    transcribeCount += 1
    self.wordTimes.append(wordTimes)
    lastSampleCount = audioSamples.count
    lastSamples = audioSamples
    onInferenceEntered?()
    transcribeWaiters.notify(reached: transcribeCount)
    if holdTranscribe {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        held = continuation
      }
    }
    if let error { throw error }
    return result
  }

  func unload() async {
    unloadCount += 1
    isReady = false
  }

  func park() async -> UnloadReceipt {
    parkCount += 1
    parked = true
    isReady = false
    return UnloadReceipt(freed: 1, remaining: 0)
  }

  func unpark() async {
    unparkCount += 1
    parked = false
  }

  func bindMemoryPressure(
    authorizer: @escaping @Sendable (_ teardown: @escaping @Sendable () async -> Bool) async -> Bool
  ) async {
    bindCount += 1
  }
}
