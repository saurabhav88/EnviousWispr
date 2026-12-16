import EnviousWisprAudio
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
/// The word-time cases also need `TEST_RUNNER_EW_TRANSCRIBECPP_COHERE_TURNS_DIR`, the folder that
/// holds the #5414 word-time trial's `turns-<language>.wav` recordings.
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
      audioSamples: samples, options: TranscriptionOptions(language: "en"), wordTimes: false,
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
      audioSamples: samples, options: TranscriptionOptions(language: "en"), wordTimes: false,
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
      audioSamples: samples, options: TranscriptionOptions(language: "en"), wordTimes: false,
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

  // MARK: - Word times

  static func turns(_ language: String) throws -> [Float] {
    let folder = try #require(
      CohereBackendRealFixture.existing("EW_TRANSCRIBECPP_COHERE_TURNS_DIR"),
      "EW_TRANSCRIBECPP_COHERE_TURNS_DIR names the folder of turns-<language>.wav")
    return try AudioConverter().resampleAudioFile(path: "\(folder)/turns-\(language).wav")
  }

  static var turnsGiven: Bool {
    bothModels && CohereBackendRealFixture.existing("EW_TRANSCRIBECPP_COHERE_TURNS_DIR") != nil
  }

  /// Every entry is its own stretch of the text, in order; the times rise and lie inside the
  /// audio; and the letters left untimed are the ones the library itself gave no word for
  /// (`leftOut`: characters outside its timing vocabulary, most often Chinese ones), with one
  /// letter in a hundred more for words that fit the text in two places. An entry over a whole
  /// segment carries the segment's time, so its letters count as untimed.
  static func expectWordTimes(
    _ result: EnviousWisprCore.ASRResult, durationMs: Int, leftOut: Int, label: String,
    sourceLocation: SourceLocation = #_sourceLocation
  ) throws {
    let words = try #require(result.wordTimings, "\(label)", sourceLocation: sourceLocation)
    let coverage = try #require(result.wordTimingCoverage, sourceLocation: sourceLocation)
    let utf16 = Array(result.text.utf16)
    #expect(
      words.allSatisfy { String(decoding: utf16[$0.range], as: UTF16.self) == $0.word },
      "\(label): every entry is its word in the text", sourceLocation: sourceLocation)
    #expect(
      zip(words, words.dropFirst()).allSatisfy { $0.range.upperBound <= $1.range.lowerBound },
      sourceLocation: sourceLocation)
    let timed = words.filter { $0.startMs != nil && $0.endMs != nil }
    #expect(
      timed.allSatisfy { $0.startMs! >= 0 && $0.endMs! > $0.startMs! && $0.endMs! <= durationMs },
      "\(label): inside the audio", sourceLocation: sourceLocation)
    #expect(
      zip(timed, timed.dropFirst()).allSatisfy { $0.endMs! <= $1.startMs! },
      "\(label): no word starts before the one before it ended", sourceLocation: sourceLocation)
    let segments = Set((result.segmentTimings ?? []).map(\.range))
    let untimed = words.filter { $0.startMs == nil || segments.contains($0.range) }
      .reduce(0) { $0 + letters($1.word) }
    #expect(
      untimed >= leftOut && untimed <= leftOut + letters(result.text) / 100,
      "\(label): \(untimed) letters untimed, \(leftOut) left out by the library",
      sourceLocation: sourceLocation)
    let longest = timed.map { $0.endMs! - $0.startMs! }.max() ?? 0
    print(
      "COHERE_WORD_TIMES \(label) entries=\(words.count)",
      "timed=\(coverage.timed)/\(coverage.total) untimed_letters=\(untimed) library_left_out=\(leftOut)",
      "segments=\(result.segmentTimings?.count ?? -1) longest_ms=\(longest)"
    )
  }

  static func letters(_ text: String) -> Int {
    text.count { $0.isLetter || $0.isNumber }
  }

  /// The letters of each recording's text that the library gives no word for, read straight from
  /// its own words, before any of the app's mapping.
  static func lettersLeftOut(model: SpeechModelID, clips: [(language: String, samples: [Float])])
    async throws -> [Int]
  {
    let executor = TranscribeCppExecutor()
    let handle = try await executor.load(
      modelPath: try #require(Self.modelPath(model)), lane: .heart)
    var counts: [Int] = []
    for clip in clips {
      let run = try await executor.transcribe(
        handle, samples: clip.samples, language: clip.language, lane: .heart, wordTimes: true)
      let spoken = run.segments.flatMap(\.words).reduce(0) { $0 + letters($1.text) }
      counts.append(letters(run.text) - spoken)
    }
    await executor.unload(handle)
    return counts
  }

  @Test(
    "a whole file carries a time for its words, in spaced and unspaced languages",
    .enabled(if: turnsGiven), .tags(.realBoundary), .realBoundaryRun,
    arguments: [SpeechModelID.cohereLarge, .cohereSmall])
  func fileWordTimes(model: SpeechModelID) async throws {
    let clips = try ["en", "fr", "ja", "zh", "ko"].map {
      (language: $0, samples: try Self.turns($0))
    }
    let leftOut = try await Self.lettersLeftOut(model: model, clips: clips)
    let engine = MeetingCohereEngine(
      driver: LiveCohereExecutorDriver(executor: TranscribeCppExecutor()))
    try await engine.load(model: model, modelPath: try #require(Self.modelPath(model)))
    for (clip, leftOut) in zip(clips, leftOut) {
      let result = try await engine.transcribeWholeFile(
        samples: clip.samples, language: clip.language)
      try Self.expectWordTimes(
        result, durationMs: clip.samples.count / 16, leftOut: leftOut,
        label: "file \(model.rawValue) \(clip.language)")
    }
    await engine.unload()
  }

  @Test(
    "a meeting's words are on the meeting's own clock, after the silence its groups leave out",
    .enabled(if: turnsGiven), .tags(.realBoundary), .realBoundaryRun,
    arguments: [SpeechModelID.cohereLarge, .cohereSmall])
  func meetingWordTimes(model: SpeechModelID) async throws {
    let clip = try AudioConverter().resampleAudioFile(
      path: TranscribeCppRealBoundaryFixture.audioURL.path)
    let japanese = try Self.turns("ja")
    let silence = [Float](repeating: 0, count: 20 * 16_000)
    // The pinned detector through its production loader: this test process has no app bundle.
    let vad = try MeetingVADFixture.modelBundle
    let engine = MeetingCohereEngine(
      driver: LiveCohereExecutorDriver(executor: TranscribeCppExecutor()),
      detectSpeech: { try await MeetingSpeechDetector.spans(in: $0, modelBundle: vad) })
    try await engine.load(model: model, modelPath: try #require(Self.modelPath(model)))
    let leftOut = try await Self.lettersLeftOut(
      model: model, clips: [(language: "en", samples: clip), (language: "ja", samples: japanese)])
    for (language, speech, leftOut) in [("en", clip, leftOut[0]), ("ja", japanese, leftOut[1])] {
      let samples = speech + silence + speech
      let result = try await engine.transcribe(samples: samples, language: language)
      #expect(result.meetingSpeechPreparation == .protectedSpeech)
      try Self.expectWordTimes(
        result, durationMs: samples.count / 16, leftOut: 2 * leftOut,
        label: "meeting \(model.rawValue) \(language)")
      // No word is in the silence, and both sides of it have some.
      let quiet = (speech.count / 16 + 1_000)..<((speech.count + silence.count) / 16 - 1_000)
      let starts = (result.wordTimings ?? []).compactMap(\.startMs)
      #expect(!starts.contains { quiet.contains($0) })
      #expect(starts.contains { $0 < quiet.lowerBound } && starts.contains { $0 >= quiet.upperBound })
    }
    await engine.unload()
  }

  @Test(
    "asking for word times never changes what a run writes",
    .enabled(if: turnsGiven), .tags(.realBoundary), .realBoundaryRun,
    arguments: [SpeechModelID.cohereLarge, .cohereSmall])
  func wordTimesLeaveTheTextAlone(model: SpeechModelID) async throws {
    let executor = TranscribeCppExecutor()
    let handle = try await executor.load(
      modelPath: try #require(Self.modelPath(model)), lane: .heart)
    var clips = [
      ("en", try AudioConverter().resampleAudioFile(path: TranscribeCppRealBoundaryFixture.audioURL.path))
    ]
    for language in ["en", "fr", "ja", "zh", "ko"] { clips.append((language, try Self.turns(language))) }
    for (language, samples) in clips {
      let plain = try await executor.transcribe(
        handle, samples: samples, language: language, lane: .heart)
      let timed = try await executor.transcribe(
        handle, samples: samples, language: language, lane: .heart, wordTimes: true)
      #expect(plain.text == timed.text)
      #expect(plain.completion == timed.completion)
      #expect(plain.segments.map(\.text) == timed.segments.map(\.text))
      #expect(plain.segments.map(\.endMs) == timed.segments.map(\.endMs))
      #expect(plain.segments.allSatisfy { $0.words.isEmpty })
      #expect(timed.segments.contains { !$0.words.isEmpty })
    }
    await executor.unload(handle)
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
