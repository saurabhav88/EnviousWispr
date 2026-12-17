import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprTranscribeCpp

/// #5414: the Cohere backend over a fake executor driver.
///
/// **What the user sees when this fails:** both Cohere sizes sit in memory at once, a size
/// switch dictates with the old size, a failed load leaves Cohere unusable until relaunch, a
/// repeated or cut-short take loses its text, an unsupported language hint breaks the decode,
/// a cancelled take reads as finished while the engine still runs, or memory pressure frees
/// the model in the middle of a take.
@Suite("transcribe.cpp Cohere backend (#5414)", .serialized, .tags(.productOutcome))
struct TranscribeCppCohereBackendTests {

  fileprivate typealias Backend = TranscribeCppCohereBackend<FakeCohereDriver>

  static func path(_ model: SpeechModelID) -> String { "\(model.rawValue).gguf" }

  /// `bind`: install the pressure authorizer (refusing unless given), which `prepare()` waits for.
  fileprivate static func makeBackend(
    _ driver: FakeCohereDriver, model: SpeechModelID = .cohereLarge,
    admitted: Set<SpeechModelID> = [.cohereLarge, .cohereSmall],
    authorize: Backend.UnloadAuthorizer? = nil, bind: Bool = true,
    warmupDeadline: Double = 5, initiallyParked: Bool = false
  ) async -> Backend {
    let backend = Backend(
      driver: driver, initialModel: model,
      admittedModelPath: { admitted.contains($0) ? Self.path($0) : nil },
      modelIdentities: [:], scopeDelivery: nil, warmupDeadlineSeconds: warmupDeadline,
      initiallyParked: initiallyParked)
    await backend.setTestEventObserver { event in driver.record("event \(event)") }
    if bind { await backend.bindMemoryPressure(authorizer: authorize ?? { _ in false }) }
    return backend
  }

  static func run(_ text: String, _ completion: TranscribeCppCompletion = .complete)
    -> TranscribeCppRunResult
  {
    TranscribeCppRunResult(
      text: text, detectedLanguage: nil, segments: [], completion: completion)
  }

  static let speech = [Float](repeating: 0.1, count: 32_000)

  // MARK: - Load lifecycle

  @Test("concurrent prepares join one load and one warm-up of the selected size")
  func singleFlightLoad() async throws {
    let driver = FakeCohereDriver()
    driver.holdLoad(Self.path(.cohereLarge))
    let backend = await Self.makeBackend(driver)
    let first = Task { try await backend.prepare() }
    await driver.waitForLog("load cohere-large.gguf")
    let second = Task { try await backend.prepare() }
    #expect(await backend.isReady == false)
    driver.releaseLoad(Self.path(.cohereLarge))
    try await driver.bounded(first)
    try await driver.bounded(second)
    #expect(await backend.isReady)
    #expect(driver.log.filter { $0.hasPrefix("load ") } == ["load cohere-large.gguf"])
    #expect(driver.log.filter { $0.hasPrefix("enter ") } == ["enter 1 lang=nil samples=16000"])
    #expect(await backend.lastWarmupInferenceMs != nil)
  }

  @Test("prepare waits for the memory-pressure binding before any load")
  func prepareWaitsForBinding() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver, bind: false)
    let prepare = Task { try await backend.prepare() }
    await driver.waitForLog("event waitingForPressureBinding")
    #expect(!driver.log.contains { $0.hasPrefix("load ") }, "no model before the binding")
    await backend.bindMemoryPressure(authorizer: { _ in false })
    try await driver.bounded(prepare)
    #expect(await backend.isReady)
  }

  @Test("a size that is not installed is not-ready and loads nothing")
  func notAdmitted() async {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver, model: .cohereSmall, admitted: [.cohereLarge])
    await #expect(throws: ASRError.self) { try await backend.prepare() }
    #expect(!driver.log.contains { $0.hasPrefix("load ") })
  }

  @Test("a forced load failure throws loadFailed with its own identity, and a later prepare works")
  func loadFailureThenRecovery() async throws {
    let driver = FakeCohereDriver()
    driver.failLoad = TranscribeCppError(rawStatus: 5)
    let backend = await Self.makeBackend(driver)
    await #expect(throws: TranscribeCppCohereError.loadFailed(status: 5)) {
      try await backend.prepare()
    }
    #expect(await backend.loadPhaseForTesting == .idle)
    #expect(await backend.isReady == false)
    driver.failLoad = nil
    try await backend.prepare()
    #expect(await backend.isReady)
  }

  @Test("Cohere failures group apart from Whisper's in Sentry")
  func sentryIdentities() {
    #expect(
      TranscribeCppCohereError.loadFailed(status: 5).sentryFingerprintDescriptor
        == "TranscribeCpp.cohere.load#5")
    #expect(
      TranscribeCppCohereError.loadFailed(status: 5).sentrySemanticID
        == "transcribecpp.cohere_load_failed")
    #expect(
      TranscribeCppCohereError.runFailed(status: 7).sentryFingerprintDescriptor
        == "TranscribeCpp.cohere.run#7")
    #expect(
      TranscribeCppCohereError.runFailed(status: 7).sentrySemanticID
        == "transcribecpp.cohere_run_failed")
  }

  // MARK: - Size selection

  @Test("selecting the other size frees the loaded one before the next load starts")
  func selectFreesLoadedSize() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    #expect(await backend.selectedModel == .cohereLarge)
    await backend.select(.cohereSmall)
    #expect(driver.log.last == "unload 1", "the Large model is freed before select returns")
    #expect(await backend.isReady == false)
    #expect(await backend.selectedModel == .cohereSmall)
    try await backend.prepare()
    let log = driver.log
    let freed = try #require(log.firstIndex(of: "unload 1"))
    let loadedSmall = try #require(log.firstIndex(of: "load cohere-small.gguf"))
    #expect(freed < loadedSmall)
    #expect(driver.liveCount == 1, "one size resident")
    let result = try await backend.transcribe(
      audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    #expect(result.modelID == .cohereSmall)
  }

  @Test("selecting the other size during a load in flight frees that load before it returns")
  func selectDuringLoadInFlight() async throws {
    let driver = FakeCohereDriver()
    driver.holdLoad(Self.path(.cohereLarge))
    let backend = await Self.makeBackend(driver)
    let prepare = Task { try await backend.prepare() }
    await driver.waitForLog("load cohere-large.gguf")
    let select = Task { await backend.select(.cohereSmall) }
    await #expect(throws: CancellationError.self) { try await driver.bounded(prepare) }
    await driver.waitForLog("settle-wait")
    #expect(!driver.log.contains("orphan-free 1"), "control: the native Large open still runs")
    driver.releaseLoad(Self.path(.cohereLarge))
    try await driver.bounded(select)
    #expect(driver.log.contains("orphan-free 1"), "the late Large model is freed, never leaked")
    #expect(driver.liveCount == 0)
    try await backend.prepare()
    let log = driver.log
    #expect(
      try #require(log.firstIndex(of: "orphan-free 1"))
        < (try #require(log.firstIndex(of: "load cohere-small.gguf"))))
    #expect(driver.liveCount == 1)
  }

  @Test("selecting the same size does nothing; selecting while idle frees nothing")
  func selectNoOps() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    await backend.select(.cohereLarge)
    #expect(await backend.isReady)
    #expect(!driver.log.contains { $0.hasPrefix("unload") })
    let idle = FakeCohereDriver()
    let fresh = await Self.makeBackend(idle)
    await fresh.select(.cohereSmall)
    #expect(idle.log.filter { !$0.hasPrefix("event") }.isEmpty)
  }

  // MARK: - Park

  @Test("a parked backend refuses prepare and loads nothing; unpark admits it")
  func parkedRefuses() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver, initiallyParked: true)
    await #expect(throws: ASRError.self) { try await backend.prepare() }
    #expect(!driver.log.contains { $0.hasPrefix("load ") })
    await backend.unpark()
    try await backend.prepare()
    #expect(await backend.isReady)
    #expect(await backend.park() == UnloadReceipt(freed: 1, remaining: 0))
    await #expect(throws: ASRError.self) { try await backend.prepare() }
  }

  @Test("parking a backend that never loaded does not wait on another engine's heart-lane model")
  func parkNeverLoadedDoesNotSettleTheLane() async throws {
    let driver = FakeCohereDriver()
    driver.addForeignLiveSession()
    let backend = await Self.makeBackend(driver)
    let park = Task { await backend.park() }
    #expect(try await driver.bounded(park) == UnloadReceipt(freed: 0, remaining: 0))
    #expect(!driver.log.contains("settle-wait"))
  }

  // MARK: - Transcription

  @Test(
    "a cut-short or repeated run keeps its text, even empty, with the reason",
    arguments: [
      (TranscribeCppCompletion.truncated, ASRIncompleteReason.cutShort),
      (TranscribeCppCompletion.repetition, ASRIncompleteReason.repeated),
    ])
  func incompleteKeepsText(completion: TranscribeCppCompletion, reason: ASRIncompleteReason)
    async throws
  {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    driver.runOutcome = { _, _ in Self.run("  Colleagues, college, co- ", completion) }
    let kept = try await backend.transcribe(
      audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    #expect(kept.text == "Colleagues, college, co-")
    #expect(kept.incomplete == reason)
    #expect(kept.backendType == .cohere)
    #expect(kept.modelID == .cohereLarge)
    driver.runOutcome = { _, _ in Self.run("", completion) }
    let empty = try await backend.transcribe(
      audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    #expect(empty.text.isEmpty)
    #expect(empty.incomplete == reason)
  }

  @Test("a complete run has no incomplete flag and decodes the raw capture unchanged")
  func completeRunIsRawCapture() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    let options = TranscriptionOptions(
      language: "en",
      speechSegments: [SpeechSegment(startSample: 8_000, endSample: 16_000)])
    let result = try await backend.transcribe(
      audioSamples: Self.speech, options: options, wordTimes: false, onInferenceEntered: nil)
    #expect(result.incomplete == nil)
    #expect(result.text == "ok")
    #expect(driver.lastSampleCount == Self.speech.count, "no speech cut and no padding")
    #expect(result.duration == 2)
    #expect(result.segmentTimings == nil)
    #expect(result.wordTimings == nil)
    #expect(driver.wordTimes == [false, false], "dictation asks for no word times")
  }

  @Test(
    "a file on dictation's model gets word and segment times, and is otherwise what dictation gets",
    arguments: [TranscribeCppCompletion.complete, .truncated, .repetition])
  func fileOnDictationsModel(completion: TranscribeCppCompletion) async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    driver.runOutcome = { _, _ in
      TranscribeCppRunResult(
        text: " One two", detectedLanguage: nil,
        segments: [
          TranscribeCppSegment(
            startMs: 0, endMs: 1_500, text: "One two",
            words: [
              TranscribeCppWord(startMs: 100, endMs: 400, text: "One"),
              TranscribeCppWord(startMs: 400, endMs: 900, text: "two"),
            ])
        ], completion: completion)
    }
    let options = TranscriptionOptions(language: "en")
    let dictation = try await backend.transcribe(
      audioSamples: Self.speech, options: options, wordTimes: false, onInferenceEntered: nil)
    let file = try await backend.transcribe(
      audioSamples: Self.speech, options: options, wordTimes: true, onInferenceEntered: nil)
    let off = try await CohereWordTimes.$isEnabled.withValue(false) {
      try await backend.transcribe(
        audioSamples: Self.speech, options: options, wordTimes: true, onInferenceEntered: nil)
    }
    #expect(
      driver.wordTimes == [false, false, true, false],
      "the warm-up, dictation, the file, and the file with the switch off")
    #expect(dictation.wordTimings == nil)
    #expect(dictation.segmentTimings == nil)
    #expect(file.wordTimings?.map(\.startMs) == [100, 400])
    #expect(file.wordTimingCoverage == ASRWordTimingCoverage(timed: 6, total: 6))
    #expect(file.segmentTimings == [ASRSegmentTiming(range: 0..<7, startMs: 0, endMs: 1_500)])
    #expect(off.segmentTimings == file.segmentTimings, "with the switch off segments remain")
    for result in [file, off] {
      #expect(result.text == dictation.text)
      #expect(result.incomplete == dictation.incomplete)
      #expect(result.language == dictation.language)
      #expect(result.modelID == dictation.modelID)
      #expect(result.duration == dictation.duration)
    }
  }

  @Test("an unsupported language reaches the engine as nil; a supported one is the hint")
  func languageHint() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    let unsupported = try await backend.transcribe(
      audioSamples: Self.speech, options: TranscriptionOptions(language: "hi"), wordTimes: false,
      onInferenceEntered: nil)
    #expect(driver.lastLanguage == nil)
    #expect(unsupported.language == nil)
    let supported = try await backend.transcribe(
      audioSamples: Self.speech, options: TranscriptionOptions(language: "de"), wordTimes: false,
      onInferenceEntered: nil)
    #expect(driver.lastLanguage == "de")
    #expect(supported.language == "de")
    _ = try await backend.transcribe(
      audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    #expect(driver.lastLanguage == nil)
  }

  @Test("a native run failure maps to runFailed; executor refusals to not-ready")
  func runErrors() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    driver.runOutcome = { _, _ in throw TranscribeCppError(rawStatus: 7) }
    await #expect(throws: TranscribeCppCohereError.runFailed(status: 7)) {
      try await backend.transcribe(
        audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    }
    driver.runOutcome = { _, _ in throw TranscribeCppExecutor.ExecutorError.heartBusy }
    await #expect(throws: ASRError.self) {
      try await backend.transcribe(
        audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    }
  }

  @Test("a decode before any load is not-ready and never enters the engine")
  func transcribeBeforeLoad() async {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    let entered = Counter()
    await #expect(throws: ASRError.self) {
      try await backend.transcribe(
        audioSamples: Self.speech, options: .default, wordTimes: false,
        onInferenceEntered: { entered.increment() })
    }
    #expect(entered.value == 0)
  }

  @Test("a cancelled decode throws only after the native run physically ended")
  func cancelWaitsForDrain() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    try await backend.prepare()
    let entered = Counter()
    driver.holdRuns()
    let take = Task {
      try await backend.transcribe(
        audioSamples: Self.speech, options: .default, wordTimes: false,
        onInferenceEntered: { entered.increment() })
    }
    await driver.waitForLog("enter 1 lang=nil samples=32000")
    take.cancel()
    await driver.waitForLog("drain-wait 1")
    let finished = Task {
      _ = await take.result
      driver.record("take returned")
    }
    #expect(!driver.log.contains("take returned"), "control: the native run still holds it")
    driver.releaseRuns()
    try await driver.bounded(finished)
    await #expect(throws: CancellationError.self) { try await driver.bounded(take) }
    let log = driver.log
    #expect(
      try #require(log.firstIndex(of: "native-end 1"))
        < (try #require(log.firstIndex(of: "take returned"))))
    #expect(entered.value == 1)
  }

  // MARK: - EnviousMeet on dictation's model

  /// 20 s of run with speech at 1-2 s and 12-13 s: two groups, 0-2 s and 12-20 s.
  static let meetingRun = [Float](repeating: 0.1, count: 320_000)
  static let twoGroups: MeetingSpeechSpans = { _ in [16_000..<32_000, 192_000..<208_000] }

  @Test("a meeting decodes on dictation's model at preview priority, by speech groups")
  func meetingOnDictationsModel() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    await backend.setMeetingSpeechSpans(Self.twoGroups)
    try await backend.prepare()
    let result = try await backend.transcribeForMeeting(
      model: .cohereLarge, audioSamples: Self.meetingRun, language: "en")
    #expect(result.text == "ok ok")
    #expect(result.modelID == .cohereLarge)
    #expect(result.meetingSpeechPreparation == .protectedSpeech)
    #expect(driver.lanes == [.heart, .preview, .preview], "the warm-up, then the two groups")
    #expect(
      driver.wordTimes == [false, true, true],
      "the silent warm-up asks for no word times; both meeting groups do")
    #expect(await backend.operationCountsForTesting.inFlight == 0)
  }

  @Test("a meeting for the other size, or with nothing loaded, yields and decodes nothing")
  func meetingForTheOtherSize() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver, model: .cohereSmall)
    await backend.setMeetingSpeechSpans(Self.twoGroups)
    await #expect(throws: MeetingEngineYield()) {
      _ = try await backend.transcribeForMeeting(
        model: .cohereSmall, audioSamples: Self.meetingRun, language: "en")
    }
    try await backend.prepare()
    await #expect(throws: MeetingEngineYield()) {
      _ = try await backend.transcribeForMeeting(
        model: .cohereLarge, audioSamples: Self.meetingRun, language: "en")
    }
    #expect(driver.lanes == [.heart], "only the warm-up ran")
  }

  @Test("dictation changing its size during a meeting decode ends that decode as a yield")
  func sizeChangeDuringMeeting() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver)
    await backend.setMeetingSpeechSpans(Self.twoGroups)
    try await backend.prepare()
    driver.holdRuns()
    let meeting = Task {
      try await backend.transcribeForMeeting(
        model: .cohereLarge, audioSamples: Self.meetingRun, language: "en")
    }
    await driver.waitForLog("enter 1 lang=en samples=32000")
    try await driver.bounded(Task { await backend.select(.cohereSmall) })
    await #expect(throws: MeetingEngineYield()) { try await driver.bounded(meeting) }
    #expect(
      !driver.log.contains("enter 1 lang=en samples=128000"), "no second group on the freed model")
  }

  // MARK: - Memory pressure

  @Test("memory pressure while idle unloads only through the authorizer")
  func pressureThroughAuthorizer() async throws {
    let driver = FakeCohereDriver()
    let claims = Counter()
    let backend = await Self.makeBackend(
      driver,
      authorize: { teardown in
        claims.increment()
        _ = await teardown()
        return true
      })
    try await backend.prepare()
    await backend.handleMemoryPressure()
    #expect(claims.value == 1)
    #expect(driver.log.last == "unload 1")
    #expect(await backend.isReady == false)
  }

  @Test("a refused authorization keeps the model ready and loaded")
  func pressureRefused() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(driver, authorize: { _ in false })
    try await backend.prepare()
    await backend.handleMemoryPressure()
    #expect(await backend.isReady)
    #expect(!driver.log.contains("unload 1"))
    #expect(await backend.operationCountsForTesting.pressurePending == false)
  }

  @Test("memory pressure during a decode waits until the decode ends, then unloads")
  func pressureNeverMidDecode() async throws {
    let driver = FakeCohereDriver()
    let backend = await Self.makeBackend(
      driver,
      authorize: { teardown in
        _ = await teardown()
        return true
      })
    try await backend.prepare()
    driver.holdRuns()
    let take = Task {
      try await backend.transcribe(
        audioSamples: Self.speech, options: .default, wordTimes: false, onInferenceEntered: nil)
    }
    await driver.waitForLog("enter 1 lang=nil samples=32000")
    let pressure = Task { await backend.handleMemoryPressure() }
    try await driver.bounded(pressure)
    #expect(!driver.log.contains("unloading 1"), "never while a decode runs")
    #expect(await backend.operationCountsForTesting.pressurePending)
    driver.releaseRuns()
    let result = try await driver.bounded(take)
    #expect(result.text == "ok", "the take finished with its text")
    await driver.waitForLog("unload 1")
    #expect(await backend.isReady == false)
  }
}

// MARK: - Helpers

private final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

private struct CohereDeadlineExpired: Error {}

/// A one-shot async gate: `wait()` returns once `open()` has been called.
private final class Gate: @unchecked Sendable {
  private let lock = NSLock()
  private var isOpen = false
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(open: Bool) { isOpen = open }

  func open() {
    let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      isOpen = true
      defer { waiters = [] }
      return waiters
    }
    for waiter in ready { waiter.resume() }
  }

  func wait() async {
    await withCheckedContinuation { continuation in
      let proceed = lock.withLock { () -> Bool in
        if isOpen { return true }
        waiters.append(continuation)
        return false
      }
      if proceed { continuation.resume() }
    }
  }
}

/// A value set at most once; the first `fulfil` wins.
private final class Once<Value: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: Value?
  private var waiter: CheckedContinuation<Value, Never>?

  @discardableResult
  func fulfil(_ value: Value) -> Bool {
    let (won, waiting) = lock.withLock { () -> (Bool, CheckedContinuation<Value, Never>?) in
      guard stored == nil else { return (false, nil) }
      stored = value
      defer { waiter = nil }
      return (true, waiter)
    }
    waiting?.resume(returning: value)
    return won
  }

  func value() async -> Value {
    await withCheckedContinuation { continuation in
      let ready = lock.withLock { () -> Value? in
        if let stored { return stored }
        waiter = continuation
        return nil
      }
      if let ready { continuation.resume(returning: ready) }
    }
  }
}

/// A fake executor driver, the shape of the Whisper suite's: native work runs in its own task;
/// a cancelled caller is released at once with `.cancelled` while the "native" call keeps
/// running until the test releases it, and `waitForDrain` waits for that return. A native open
/// whose caller left is freed when it returns ("orphan-free"), and `awaitSettled` waits until no
/// open runs and no opened model is alive on the lane, whoever opened it.
final class FakeCohereDriver: CohereExecutorDriving, @unchecked Sendable {
  typealias Handle = Int

  private let lock = NSLock()
  private var _log: [String] = []
  private var nextHandle = 1
  private var loadGates: [String: Gate] = [:]
  private var opening = 0
  private var live: Set<Int> = []
  private var settleWaiters: [CheckedContinuation<Int, Never>] = []
  private var runGate = Gate(open: true)
  private var nativeRunning: [Int: Int] = [:]
  private var drainWaiters: [Int: [CheckedContinuation<Void, Never>]] = [:]
  private var logWaiters: [(String, CheckedContinuation<Void, Never>)] = []
  private var _lastLanguage: String??
  private var _lastSampleCount = 0
  private var _lanes: [TranscribeCppExecutor.Lane] = []
  private var _wordTimes: [Bool] = []

  var failLoad: (any Error)? {
    get { lock.withLock { _failLoad } }
    set { lock.withLock { _failLoad = newValue } }
  }
  private var _failLoad: (any Error)?

  var runOutcome: @Sendable ([Float], String?) throws -> TranscribeCppRunResult {
    get { lock.withLock { _runOutcome } }
    set { lock.withLock { _runOutcome = newValue } }
  }
  private var _runOutcome: @Sendable ([Float], String?) throws -> TranscribeCppRunResult = {
    _, _ in TranscribeCppRunResult(text: "ok", detectedLanguage: nil, segments: [])
  }

  var log: [String] { lock.withLock { _log } }
  var lastLanguage: String? { lock.withLock { _lastLanguage ?? nil } }
  var lastSampleCount: Int { lock.withLock { _lastSampleCount } }
  /// Whether every native run was asked for word times, in order.
  var wordTimes: [Bool] { lock.withLock { _wordTimes } }
  /// The lane of every native run, in order.
  var lanes: [TranscribeCppExecutor.Lane] { lock.withLock { _lanes } }
  var liveCount: Int { lock.withLock { live.count } }

  func holdLoad(_ path: String) { lock.withLock { loadGates[path] = Gate(open: false) } }
  func releaseLoad(_ path: String) { lock.withLock { loadGates[path] }?.open() }
  func holdRuns() { lock.withLock { runGate = Gate(open: false) } }
  func releaseRuns() { lock.withLock { runGate }.open() }

  /// A session another engine opened on the heart lane and still holds.
  func addForeignLiveSession() { lock.withLock { _ = live.insert(-1) } }

  func record(_ line: String) {
    let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      _log.append(line)
      let matched = logWaiters.filter { _log.contains($0.0) }.map(\.1)
      logWaiters.removeAll { _log.contains($0.0) }
      return matched
    }
    for waiter in ready { waiter.resume() }
  }

  func waitForLog(_ line: String, sourceLocation: SourceLocation = #_sourceLocation) async {
    let task = Task {
      await withCheckedContinuation { continuation in
        let present = lock.withLock { () -> Bool in
          if _log.contains(line) { return true }
          logWaiters.append((line, continuation))
          return false
        }
        if present { continuation.resume() }
      }
    }
    do {
      try await bounded(task, sourceLocation: sourceLocation)
    } catch {
      let parked = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        defer { logWaiters.removeAll { $0.0 == line } }
        return logWaiters.filter { $0.0 == line }.map(\.1)
      }
      for waiter in parked { waiter.resume() }
    }
  }

  // MARK: CohereExecutorDriving

  // `isolation: nil` on every cancellation handler, as in the Whisper suite's fake (#3925).

  func load(modelPath: String, lane: TranscribeCppExecutor.Lane) async throws -> Int {
    let gate = lock.withLock { () -> Gate? in
      opening += 1
      return loadGates[modelPath]
    }
    record("load \(modelPath)")
    let result = Once<Result<Int, any Error>>()
    Task {
      if let gate { await gate.wait() }
      let opened: Result<Int, any Error> = lock.withLock {
        opening -= 1
        if let failure = _failLoad { return .failure(failure) }
        defer { nextHandle += 1 }
        live.insert(nextHandle)
        return .success(nextHandle)
      }
      if !result.fulfil(opened), case .success(let handle) = opened {
        lock.withLock { _ = live.remove(handle) }
        self.record("orphan-free \(handle)")
      }
      self.lifetimeChanged()
    }
    return try await withTaskCancellationHandler(
      operation: { try await result.value().get() },
      onCancel: { result.fulfil(.failure(TranscribeCppExecutor.ExecutorError.cancelled)) },
      isolation: nil)
  }

  func transcribe(
    _ handle: Int, samples: [Float], language: String?, lane: TranscribeCppExecutor.Lane,
    wordTimes: Bool, onInferenceEntered: (@Sendable () -> Void)?
  ) async throws -> TranscribeCppRunResult {
    if Task.isCancelled { throw TranscribeCppExecutor.ExecutorError.cancelled }
    onInferenceEntered?()
    let (gate, outcome) = lock.withLock { () -> (Gate, _) in
      _lastLanguage = .some(language)
      _lastSampleCount = samples.count
      _lanes.append(lane)
      _wordTimes.append(wordTimes)
      nativeRunning[handle, default: 0] += 1
      return (runGate, _runOutcome)
    }
    record("enter \(handle) lang=\(language ?? "nil") samples=\(samples.count)")
    let result = Once<Result<TranscribeCppRunResult, any Error>>()
    Task {
      await gate.wait()
      let value = Result { try outcome(samples, language) }
      self.record("native-end \(handle)")
      self.endNative(handle)
      result.fulfil(value)
    }
    return try await withTaskCancellationHandler(
      operation: { try await result.value().get() },
      onCancel: { result.fulfil(.failure(TranscribeCppExecutor.ExecutorError.cancelled)) },
      isolation: nil)
  }

  private func endNative(_ handle: Int) {
    let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      nativeRunning[handle, default: 1] -= 1
      guard nativeRunning[handle] == 0 else { return [] }
      nativeRunning[handle] = nil
      return drainWaiters.removeValue(forKey: handle) ?? []
    }
    for waiter in ready { waiter.resume() }
  }

  func waitForDrain(_ handle: Int) async {
    await withCheckedContinuation { continuation in
      let idle = lock.withLock { () -> Bool in
        guard nativeRunning[handle, default: 0] > 0 else { return true }
        drainWaiters[handle, default: []].append(continuation)
        return false
      }
      if idle {
        continuation.resume()
      } else {
        record("drain-wait \(handle)")
      }
    }
  }

  func unload(_ handle: Int) async {
    record("unloading \(handle)")
    if lock.withLock({ nativeRunning[handle, default: 0] > 0 }) {
      record("abort \(handle)")
      releaseRuns()
    }
    await waitForDrain(handle)
    lock.withLock { _ = live.remove(handle) }
    record("unload \(handle)")
    lifetimeChanged()
  }

  func awaitSettled(openedOn lane: TranscribeCppExecutor.Lane) async -> Int {
    await withCheckedContinuation { continuation in
      let settled = lock.withLock { () -> Bool in
        if opening == 0, live.isEmpty { return true }
        settleWaiters.append(continuation)
        return false
      }
      if settled {
        continuation.resume(returning: 0)
      } else {
        record("settle-wait")
      }
    }
  }

  private func lifetimeChanged() {
    let ready = lock.withLock { () -> [CheckedContinuation<Int, Never>] in
      guard opening == 0, live.isEmpty else { return [] }
      defer { settleWaiters = [] }
      return settleWaiters
    }
    for waiter in ready { waiter.resume(returning: 0) }
  }

  // MARK: Bounded waits

  /// Awaits a task with a deadline that does not depend on the task finishing.
  func bounded<T: Sendable, F: Error>(
    _ task: Task<T, F>, deadline: Duration = .seconds(5),
    sourceLocation: SourceLocation = #_sourceLocation
  ) async throws -> T {
    let first = Once<Result<T, any Error>>()
    let watch = Task { first.fulfil(await task.result.mapError { $0 as any Error }) }
    let timeout = Task {
      try? await Task.sleep(for: deadline)  // deadline-fallback: bounds the subject's own completion
      first.fulfil(.failure(CohereDeadlineExpired()))
    }
    let outcome = await first.value()
    watch.cancel()
    timeout.cancel()
    if case .failure(let error) = outcome, error is CohereDeadlineExpired {
      Issue.record("the task never completed", sourceLocation: sourceLocation)
      releaseRuns()
      for gate in lock.withLock({ Array(loadGates.values) }) { gate.open() }
      // A test that parked on a foreign session must not hang the suite.
      let waiters = lock.withLock { () -> [CheckedContinuation<Int, Never>] in
        defer { settleWaiters = [] }
        return settleWaiters
      }
      for waiter in waiters { waiter.resume(returning: 0) }
    }
    return try outcome.get()
  }
}
