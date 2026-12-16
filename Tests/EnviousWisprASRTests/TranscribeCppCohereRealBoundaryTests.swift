import EnviousWisprCore
@preconcurrency import FluidAudio
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprTranscribeCpp

/// #5414: the Cohere backend on the real Cohere Transcribe 2 models, through a private executor
/// on Metal, as dictation drives it.
///
/// **What the user sees when this fails:** a Cohere dictation pastes nothing or the wrong words,
/// a looping take loses the text it kept, switching size leaves both models in memory, or a
/// model that failed to load keeps Cohere broken until relaunch.
///
/// The models are not in the repository. Each case runs only in the real-boundary lane and only
/// when its paths are given from the shell (Xcode strips the `TEST_RUNNER_` prefix):
/// `TEST_RUNNER_EW_TRANSCRIBECPP_COHERE_LARGE_GGUF`, `TEST_RUNNER_EW_TRANSCRIBECPP_COHERE_SMALL_GGUF`,
/// and the #5414 benchmark loop clips `TEST_RUNNER_EW_TRANSCRIBECPP_COHERE_LOOP_SMALL_WAV`
/// (`edt-6-183`, loops on Small) and `TEST_RUNNER_EW_TRANSCRIBECPP_COHERE_LOOP_LARGE_WAV`
/// (`long-edt-3-102`, loops on Large).
@Suite("Cohere backend on the real models (Metal)", .serialized, .tags(.productOutcome))
struct TranscribeCppCohereRealBoundaryTests {
  typealias Backend = TranscribeCppCohereBackend<LiveCohereExecutorDriver>

  static func modelPath(_ model: SpeechModelID) -> String? {
    switch model {
    case .cohereLarge: CohereBackendRealFixture.existing("EW_TRANSCRIBECPP_COHERE_LARGE_GGUF")
    case .cohereSmall: CohereBackendRealFixture.existing("EW_TRANSCRIBECPP_COHERE_SMALL_GGUF")
    case .parakeet, .whisper: nil
    }
  }

  static var bothModels: Bool {
    modelPath(.cohereLarge) != nil && modelPath(.cohereSmall) != nil
  }

  static func makeBackend(
    _ executor: TranscribeCppExecutor, model: SpeechModelID,
    admittedModelPath: @escaping @Sendable (SpeechModelID) async -> String? = {
      TranscribeCppCohereRealBoundaryTests.modelPath($0)
    }
  ) async -> Backend {
    let backend = Backend(
      driver: LiveCohereExecutorDriver(executor: executor), initialModel: model,
      admittedModelPath: admittedModelPath)
    await backend.bindMemoryPressure(authorizer: { _ in false })
    return backend
  }

  static func words(_ text: String) -> String {
    text.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
      .joined(separator: " ")
  }

  @Test(
    "Large and Small each decode a short English clip, complete and warmed",
    .enabled(if: bothModels), .tags(.realBoundary), .realBoundaryRun,
    arguments: [SpeechModelID.cohereLarge, .cohereSmall])
  func decodesEnglish(model: SpeechModelID) async throws {
    let samples = try AudioConverter().resampleAudioFile(
      path: TranscribeCppRealBoundaryFixture.audioURL.path)
    let executor = TranscribeCppExecutor()
    let backend = await Self.makeBackend(executor, model: model)
    try await backend.prepare()
    #expect(await backend.isReady)
    #expect(await backend.lastWarmupInferenceMs != nil, "the 1 s silence warm-up completed")
    let entered = LockedCount()
    let result = try await backend.transcribe(
      audioSamples: samples, options: TranscriptionOptions(language: "en"),
      onInferenceEntered: { entered.increment() })
    await backend.unload()
    #expect(entered.value == 1)
    #expect(result.incomplete == nil)
    #expect(result.backendType == .cohere)
    #expect(result.modelID == model)
    #expect(result.language == "en")
    #expect(Self.words(result.text) == TranscribeCppRealBoundaryFixture.expectedWords)
  }

  @Test(
    "a looping clip returns the text it kept, marked repeated",
    .enabled(if: bothModels), .tags(.realBoundary), .realBoundaryRun,
    arguments: [
      (SpeechModelID.cohereSmall, "EW_TRANSCRIBECPP_COHERE_LOOP_SMALL_WAV"),
      (SpeechModelID.cohereLarge, "EW_TRANSCRIBECPP_COHERE_LOOP_LARGE_WAV"),
    ])
  func loopKeepsText(model: SpeechModelID, clipVariable: String) async throws {
    let clip = try #require(
      CohereBackendRealFixture.existing(clipVariable), "\(clipVariable) names the loop clip")
    let samples = try AudioConverter().resampleAudioFile(path: clip)
    let executor = TranscribeCppExecutor()
    let backend = await Self.makeBackend(executor, model: model)
    try await backend.prepare()
    let result = try await backend.transcribe(
      audioSamples: samples, options: TranscriptionOptions(language: "en"),
      onInferenceEntered: nil)
    await backend.unload()
    #expect(result.incomplete == .repeated)
    #expect(!result.text.isEmpty, "the kept text reaches dictation")
    #expect(result.modelID == model)
  }

  @Test(
    "switching size frees the first model before the second loads",
    .enabled(if: bothModels), .tags(.realBoundary), .realBoundaryRun)
  func sizeSwitchFreesFirst() async throws {
    let samples = try AudioConverter().resampleAudioFile(
      path: TranscribeCppRealBoundaryFixture.audioURL.path)
    let events = SessionEvents()
    let executor = TranscribeCppExecutor(makeSession: { path in
      let session = try TranscribeCppSession(modelPath: path)
      events.append("open \(path)")
      return RecordingSession(session, path: path, events: events)
    })
    let backend = await Self.makeBackend(executor, model: .cohereLarge)
    try await backend.prepare()
    let large = try #require(Self.modelPath(.cohereLarge))
    let small = try #require(Self.modelPath(.cohereSmall))
    await backend.select(.cohereSmall)
    #expect(events.values == ["open \(large)", "close \(large)"], "freed before select returned")
    #expect(await backend.isReady == false)
    try await backend.prepare()
    let result = try await backend.transcribe(
      audioSamples: samples, options: TranscriptionOptions(language: "en"),
      onInferenceEntered: nil)
    #expect(result.modelID == .cohereSmall)
    #expect(!result.text.isEmpty)
    await backend.unload()
    #expect(
      events.values == ["open \(large)", "close \(large)", "open \(small)", "close \(small)"])
  }

  @Test(
    "a model that fails to load throws loadFailed, and the next prepare loads the real one",
    .enabled(if: bothModels), .tags(.realBoundary), .realBoundaryRun)
  func loadFailureThenRecovery() async throws {
    let broken = FileManager.default.temporaryDirectory
      .appending(path: "cohere-broken-\(UUID().uuidString).gguf")
    try Data(repeating: 0x41, count: 4_096).write(to: broken)
    defer { try? FileManager.default.removeItem(at: broken) }
    let useBroken = LockedFlag(true)
    let executor = TranscribeCppExecutor()
    let backend = await Self.makeBackend(
      executor, model: .cohereSmall,
      admittedModelPath: { model in
        useBroken.value ? broken.path : TranscribeCppCohereRealBoundaryTests.modelPath(model)
      })
    do {
      try await backend.prepare()
      Issue.record("a non-model file loaded")
    } catch let error as TranscribeCppCohereError {
      guard case .loadFailed = error else {
        Issue.record("expected loadFailed, got \(error)")
        return
      }
    }
    #expect(await backend.isReady == false)
    useBroken.value = false
    try await backend.prepare()
    #expect(await backend.isReady)
    await backend.unload()
  }
}

/// Paths given from the shell; nil when unset or missing.
enum CohereBackendRealFixture {
  static func existing(_ name: String) -> String? {
    guard let path = ProcessInfo.processInfo.environment[name], !path.isEmpty,
      FileManager.default.fileExists(atPath: path)
    else { return nil }
    return path
  }
}

private final class LockedCount: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func increment() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

private final class LockedFlag: @unchecked Sendable {
  private let lock = NSLock()
  private var flag: Bool
  init(_ flag: Bool) { self.flag = flag }
  var value: Bool {
    get { lock.withLock { flag } }
    set { lock.withLock { flag = newValue } }
  }
}

private final class SessionEvents: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String] = []
  func append(_ item: String) { lock.withLock { items.append(item) } }
  var values: [String] { lock.withLock { items } }
}

/// The real native session, recording when the executor closes it.
private final class RecordingSession: TranscribeCppEngineSession, @unchecked Sendable {
  private let base: TranscribeCppSession
  private let path: String
  private let events: SessionEvents

  init(_ base: TranscribeCppSession, path: String, events: SessionEvents) {
    self.base = base
    self.path = path
    self.events = events
  }

  var capabilities: TranscribeCppModelCapabilities { base.capabilities }
  func requestAbort() { base.requestAbort() }
  func clearAbort() { base.clearAbort() }
  func detectLanguage(samples: [Float]) throws -> TranscribeCppLanguageObservation {
    try base.detectLanguage(samples: samples)
  }
  func run(
    samples: [Float], language: String?, wordTimes: Bool, onProgress: ((Int64, Int64) -> Void)?,
    onInferenceEntered: (() -> Void)?, shouldStop: (() -> Bool)?
  ) throws -> TranscribeCppRunResult {
    try base.run(
      samples: samples, language: language, wordTimes: wordTimes, onProgress: onProgress,
      onInferenceEntered: onInferenceEntered, shouldStop: shouldStop)
  }
  func close() {
    base.close()
    events.append("close \(path)")
  }
}
