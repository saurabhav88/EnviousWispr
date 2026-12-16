import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprTranscribeCpp

/// #5414: the Cohere copy an imported file or a meeting runs on.
///
/// **What the user sees when this fails:** both Cohere sizes sit in memory at once, a removed
/// model stays loaded (or loads while its file is being deleted), Stop answers while the engine
/// still works, a file transcribed with one size is recorded as the other, a meeting loses the
/// text before a stuck repeat or is told it was silent, or its words land at the wrong time.
@Suite("Cohere copy for files and meetings (#5414)", .tags(.productOutcome))
struct MeetingCohereEngineTests {
  private typealias Engine = MeetingCohereEngine<FakeCohereDriver>

  private static let large = "cohere-large.gguf"
  private static let small = "cohere-small.gguf"
  private static let speech = [Float](repeating: 0.1, count: 32_000)

  private static func yields(_ task: Task<Void, any Error>, _ driver: FakeCohereDriver) async {
    await #expect(throws: MeetingEngineYield()) { try await driver.bounded(task) }
  }

  @Test("the same size loads once; the other size frees it first")
  func oneSizeAtATime() async throws {
    let driver = FakeCohereDriver()
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereLarge, modelPath: Self.large)
    try await engine.load(model: .cohereLarge, modelPath: Self.large)
    #expect(driver.log == ["load cohere-large.gguf"])
    try await engine.load(model: .cohereSmall, modelPath: Self.small)
    #expect(
      driver.log == ["load cohere-large.gguf", "unloading 1", "unload 1", "load cohere-small.gguf"])
    #expect(await engine.loadedModel == .cohereSmall)
    #expect(driver.liveCount == 1)
  }

  @Test("an overlapping load of the other size frees itself and is refused")
  func overlappingOtherSize() async throws {
    let driver = FakeCohereDriver()
    driver.holdLoad(Self.large)
    let engine = Engine(driver: driver)
    let first = Task { try await engine.load(model: .cohereLarge, modelPath: Self.large) }
    await driver.waitForLog("load cohere-large.gguf")
    try await engine.load(model: .cohereSmall, modelPath: Self.small)
    driver.releaseLoad(Self.large)
    await Self.yields(first, driver)
    #expect(await engine.loadedModel == .cohereSmall)
    #expect(driver.liveCount == 1)
  }

  @Test("an unload that overtakes a load waits for it and leaves nothing loaded")
  func unloadOvertakesLoad() async throws {
    let driver = FakeCohereDriver()
    driver.holdLoad(Self.large)
    let engine = Engine(driver: driver)
    let load = Task { try await engine.load(model: .cohereLarge, modelPath: Self.large) }
    await driver.waitForLog("load cohere-large.gguf")
    let unload = Task { await engine.unload() }
    driver.releaseLoad(Self.large)
    // The unload may run after the load settled; either way nothing stays loaded.
    _ = try? await driver.bounded(load)
    try await driver.bounded(unload)
    #expect(await engine.loadedModel == nil)
    #expect(driver.liveCount == 0)
  }

  @Test("a stopped load ends only after the native read of the model file has ended")
  func cancelledLoadWaitsForTheRead() async throws {
    let driver = FakeCohereDriver()
    driver.holdLoad(Self.large)
    let engine = Engine(driver: driver)
    let load = Task {
      do { try await engine.load(model: .cohereLarge, modelPath: Self.large) } catch {
        driver.record("load ended")
        throw error
      }
    }
    await driver.waitForLog("load cohere-large.gguf")
    load.cancel()
    let unload = Task {
      await engine.unload()
      driver.record("unload ended")
    }
    for _ in 0..<200 { await Task.yield() }
    #expect(!driver.log.contains("load ended") && !driver.log.contains("unload ended"))
    driver.releaseLoad(Self.large)
    await #expect(throws: CancellationError.self) { try await driver.bounded(load) }
    try await driver.bounded(unload)
    #expect(driver.liveCount == 0)
  }

  @Test("Remove frees the copy and refuses loads until it has finished")
  func removal() async throws {
    let driver = FakeCohereDriver()
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereSmall, modelPath: Self.small)
    await engine.closeForRemoval()
    #expect(driver.liveCount == 0)
    await #expect(throws: MeetingEngineYield()) {
      try await engine.load(model: .cohereSmall, modelPath: Self.small)
    }
    await #expect(throws: MeetingEngineYield()) {
      _ = try await engine.transcribeWholeFile(samples: Self.speech, language: nil)
    }
    await engine.reopenAfterRemoval()
    try await engine.load(model: .cohereSmall, modelPath: Self.small)
    #expect(await engine.loadedModel == .cohereSmall)
  }

  @Test("a failed load keeps Cohere's own error and holds nothing")
  func loadFailure() async {
    let driver = FakeCohereDriver()
    driver.failLoad = TranscribeCppError(rawStatus: 5)
    let engine = Engine(driver: driver)
    await #expect(throws: TranscribeCppCohereError.loadFailed(status: 5)) {
      try await engine.load(model: .cohereLarge, modelPath: Self.large)
    }
    #expect(await engine.loadedModel == nil)
  }

  @Test(
    "the whole file is decoded once, with a language only when Cohere knows it",
    arguments: [("de", "de"), ("hi", nil), (nil, nil)] as [(String?, String?)])
  func wholeFile(requested: String?, sent: String?) async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { _, _ in TranscribeCppCohereBackendTests.run(" Guten Tag. ") }
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereSmall, modelPath: Self.small)
    let entered = EntryCounter()
    let result = try await engine.transcribeWholeFile(
      samples: Self.speech, language: requested, onInferenceEntered: { entered.add() })
    #expect(driver.log.contains("enter 1 lang=\(sent ?? "nil") samples=32000"))
    #expect(result.text == "Guten Tag.")
    #expect(result.language == sent)
    #expect(result.modelID == .cohereSmall)
    #expect(result.backendType == .cohere)
    #expect(result.duration == 2)
    #expect(result.incomplete == nil)
    #expect(entered.value == 1)
  }

  @Test(
    "a shortened run keeps its text and says why",
    arguments: [
      (TranscribeCppCompletion.truncated, ASRIncompleteReason.cutShort),
      (.repetition, .repeated),
    ])
  func shortened(completion: TranscribeCppCompletion, reason: ASRIncompleteReason) async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { _, _ in TranscribeCppCohereBackendTests.run("Half", completion) }
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereLarge, modelPath: Self.large)
    let result = try await engine.transcribeWholeFile(samples: Self.speech, language: "en")
    #expect(result.text == "Half")
    #expect(result.incomplete == reason)
  }

  @Test("a cancelled run ends only after the native call has ended")
  func cancellation() async throws {
    let driver = FakeCohereDriver()
    driver.holdRuns()
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereLarge, modelPath: Self.large)
    let run = Task { try await engine.transcribeWholeFile(samples: Self.speech, language: "en") }
    await driver.waitForLog("enter 1 lang=en samples=32000")
    run.cancel()
    await driver.waitForLog("drain-wait 1")
    #expect(!driver.log.contains("native-end 1"))
    driver.releaseRuns()
    await #expect(throws: CancellationError.self) { try await driver.bounded(run) }
    #expect(driver.log.contains("native-end 1"))
  }

  @Test("unload during a run stops it and frees only this copy")
  func unloadDuringRun() async throws {
    let driver = FakeCohereDriver()
    // Dictation's model stays loaded beside the copy: unload must not wait for it.
    driver.addForeignLiveSession()
    driver.holdRuns()
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereLarge, modelPath: Self.large)
    let run = Task { try await engine.transcribeWholeFile(samples: Self.speech, language: "en") }
    await driver.waitForLog("enter 1 lang=en samples=32000")
    try await driver.bounded(Task { await engine.unload() })
    _ = try? await driver.bounded(run)
    #expect(driver.log.contains("unload 1"))
    #expect(!driver.log.contains("settle-wait"))
    #expect(driver.liveCount == 1, "only dictation's model is left")
  }

  // MARK: - Meeting runs

  /// 20 s; with speech at 1-2 s and 12-13 s its groups are 0-2 s and 12-20 s.
  private static let meetingRun = [Float](repeating: 0.1, count: 320_000)
  private static let firstGroup = 32_000
  private static let secondGroup = 128_000

  /// An engine holding Large whose detector finds two groups in `meetingRun`.
  private static func meetingEngine(
    _ driver: FakeCohereDriver,
    detect: @escaping MeetingSpeechSpans = { _ in [16_000..<32_000, 192_000..<208_000] }
  ) async throws -> Engine {
    let engine = Engine(driver: driver, detectSpeech: detect)
    try await engine.load(model: .cohereLarge, modelPath: large)
    return engine
  }

  /// A native run whose one segment covers `text`.
  private static func timed(
    _ text: String, _ startMs: Int64, _ endMs: Int64, _ completion: TranscribeCppCompletion = .complete
  ) -> TranscribeCppRunResult {
    TranscribeCppRunResult(
      text: text, detectedLanguage: nil,
      segments: [TranscribeCppSegment(startMs: startMs, endMs: endMs, text: text)],
      completion: completion)
  }

  @Test("each speech group is decoded exactly as recorded; text and times join on the run's own clock")
  func groupsAreDecodedAsRecorded() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      samples.count == Self.firstGroup
        ? Self.timed(" Hello there.", 0, 2_000) : Self.timed(" Bye now.", 0, 8_000)
    }
    let engine = try await Self.meetingEngine(driver)
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(
      driver.log.filter { $0.hasPrefix("enter ") }
        == ["enter 1 lang=en samples=32000", "enter 1 lang=en samples=128000"],
      "two groups, nothing added, the 10 s silence left out")
    #expect(driver.lanes == [.preview, .preview])
    #expect(result.text == "Hello there. Bye now.")
    #expect(
      result.segmentTimings == [
        ASRSegmentTiming(range: 0..<12, startMs: 0, endMs: 2_000),
        ASRSegmentTiming(range: 13..<21, startMs: 12_000, endMs: 20_000),
      ])
    #expect(result.wordTimings == nil)
    #expect(result.language == "en")
    #expect(result.duration == 20)
    #expect(result.backendType == .cohere)
    #expect(result.modelID == .cohereLarge)
    #expect(result.meetingSpeechPreparation == .protectedSpeech)
    #expect(result.incomplete == nil)
  }

  @Test("Japanese pieces written without spaces between them keep their own times")
  func piecesWithoutSpaces() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { _, _ in
      TranscribeCppRunResult(
        text: "おはよう。元気です。", detectedLanguage: nil,
        segments: [
          TranscribeCppSegment(startMs: 0, endMs: 900, text: "おはよう。"),
          TranscribeCppSegment(startMs: 900, endMs: 2_000, text: "元気です。"),
        ])
    }
    let engine = try await Self.meetingEngine(driver) { _ in [0..<32_000] }
    let result = try await engine.transcribe(
      samples: Array(Self.meetingRun[0..<32_000]), language: "ja")
    #expect(result.text == "おはよう。元気です。")
    #expect(
      result.segmentTimings == [
        ASRSegmentTiming(range: 0..<5, startMs: 0, endMs: 900),
        ASRSegmentTiming(range: 5..<10, startMs: 900, endMs: 2_000),
      ])
  }

  @Test("text whose segments cannot be placed stays segment-timed, with none")
  func unboundSegments() async throws {
    let driver = FakeCohereDriver()
    let engine = try await Self.meetingEngine(driver)
    let result = try await engine.transcribe(samples: Self.meetingRun, language: nil)
    #expect(result.text == "ok ok")
    #expect(result.segmentTimings == [], "never nil: nil reads as one untimed word")
  }

  // MARK: - Word times

  /// A native segment with its words, as the library writes them.
  private static func segment(
    _ text: String, _ startMs: Int64, _ endMs: Int64, _ words: [(String, Int64, Int64)] = []
  ) -> TranscribeCppSegment {
    TranscribeCppSegment(
      startMs: startMs, endMs: endMs, text: text,
      words: words.map { TranscribeCppWord(startMs: $0.1, endMs: $0.2, text: $0.0) })
  }

  private static func native(_ text: String, _ segments: [TranscribeCppSegment])
    -> TranscribeCppRunResult
  {
    TranscribeCppRunResult(text: text, detectedLanguage: nil, segments: segments)
  }

  /// Decodes one 10 s file whose native run is `native`.
  private static func file(_ native: TranscribeCppRunResult, language: String?) async throws
    -> ASRResult
  {
    let driver = FakeCohereDriver()
    driver.runOutcome = { _, _ in native }
    let engine = Engine(driver: driver)
    try await engine.load(model: .cohereLarge, modelPath: large)
    let result = try await engine.transcribeWholeFile(
      samples: [Float](repeating: 0.1, count: 160_000), language: language)
    #expect(driver.wordTimes == [true], "a file asks for word times")
    return result
  }

  /// "word start-end" per entry, and that each entry's range is its word in the text.
  private static func summary(
    _ result: ASRResult, sourceLocation: SourceLocation = #_sourceLocation
  ) throws -> [String] {
    let utf16 = Array(result.text.utf16)
    return try #require(result.wordTimings, sourceLocation: sourceLocation).map { word in
      #expect(
        String(decoding: utf16[word.range], as: UTF16.self) == word.word,
        sourceLocation: sourceLocation)
      guard let start = word.startMs, let end = word.endMs else { return "\(word.word) untimed" }
      return "\(word.word) \(start)-\(end)"
    }
  }

  @Test("the words of every speech group land on the run's own clock and in the joined text")
  func groupWordsJoin() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      samples.count == Self.firstGroup
        ? Self.native(
          " Hello there.", [Self.segment("Hello there.", 0, 2_000, [("Hello", 300, 700), ("there.", 700, 1_200)])])
        : Self.native(
          "Bye - now.", [Self.segment("Bye - now.", 0, 8_000, [("Bye", 100, 400), ("now.", 900, 1_300)])])
    }
    let engine = try await Self.meetingEngine(driver)
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(driver.wordTimes == [true, true])
    #expect(result.text == "Hello there. Bye - now.")
    #expect(
      try Self.summary(result) == [
        "Hello 300-700", "there. 700-1200", "Bye 12100-12400", "- untimed", "now. 12900-13300",
      ], "the library times no word that is only punctuation, and none is guessed")
    #expect(result.wordTimingCoverage == ASRWordTimingCoverage(timed: 18, total: 19))
    #expect(
      result.segmentTimings == [
        ASRSegmentTiming(range: 0..<12, startMs: 0, endMs: 2_000),
        ASRSegmentTiming(range: 13..<23, startMs: 12_000, endMs: 20_000),
      ], "the segment times stay beside the word times")
  }

  @Test("with the word-time switch off, files and meetings ask for no words and are segment-timed")
  func switchOff() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { _, _ in Self.native("One two", [Self.segment("One two", 0, 1_000)]) }
    let engine = try await Self.meetingEngine(driver)
    let (file, meeting) = try await CohereWordTimes.$isEnabled.withValue(false) {
      (
        try await engine.transcribeWholeFile(samples: Self.meetingRun, language: "en"),
        try await engine.transcribe(samples: Self.meetingRun, language: "en")
      )
    }
    #expect(driver.wordTimes == [false, false, false], "the file and the meeting's two groups")
    for result in [file, meeting] {
      #expect(result.wordTimings == nil)
      #expect(result.wordTimingCoverage == nil)
    }
    #expect(file.segmentTimings?.count == 1)
    #expect(meeting.segmentTimings?.count == 2)
  }

  @Test("a group the engine could not align is one entry of its own segment time among the words")
  func groupWithoutWords() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      samples.count == Self.firstGroup
        ? Self.native("One two", [Self.segment("One two", 0, 2_000)])
        : Self.native("three", [Self.segment("three", 0, 8_000, [("three", 100, 400)])])
    }
    let engine = try await Self.meetingEngine(driver)
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(try Self.summary(result) == ["One two 0-2000", "three 12100-12400"])
    #expect(
      result.wordTimingCoverage == ASRWordTimingCoverage(timed: 5, total: 11),
      "a segment's time is never counted as word timing")
  }

  @Test("a run whose words are all missing or all outside the audio is timed by its segments")
  func noWordTimed() async throws {
    let missing = try await Self.file(
      Self.native("One two", [Self.segment("One two", 0, 9_000)]), language: "en")
    let outside = try await Self.file(
      Self.native("One two", [Self.segment("One two", 0, 9_000, [("One", 99_000, 99_500), ("two", -5, 3)])]),
      language: "en")
    for result in [missing, outside] {
      #expect(result.wordTimings == nil)
      #expect(result.wordTimingCoverage == nil)
      #expect(result.segmentTimings == [ASRSegmentTiming(range: 0..<7, startMs: 0, endMs: 9_000)])
    }
  }

  @Test("Japanese words keep their times across pieces written without a space, punctuation included")
  func japaneseFile() async throws {
    let result = try await Self.file(
      Self.native(
        " 私は「Claude」です。元気？",
        [
          Self.segment(
            "私は「Claude」です。", 0, 5_000,
            [("私", 100, 300), ("は", 300, 500), ("Cla", 600, 800), ("ude", 800, 1_000), ("です", 1_100, 1_500)]),
          Self.segment("元気？", 5_000, 9_000, [("元気", 5_200, 5_900)]),
        ]), language: "ja")
    #expect(result.text == "私は「Claude」です。元気？")
    #expect(
      try Self.summary(result) == [
        "私 100-300", "は 300-500", "「Cla 600-800", "ude」 800-1000", "です。 1100-1500",
        "元気？ 5200-5900",
      ])
    #expect(result.wordTimingCoverage == ASRWordTimingCoverage(timed: 16, total: 16))
  }

  @Test("a Japanese piece that could not be aligned does not cost its neighbours their times")
  func japanesePieceWithoutWords() async throws {
    let result = try await Self.file(
      Self.native(
        "はい。元気です。また。",
        [
          Self.segment("はい。", 0, 1_000, [("はい", 100, 400)]),
          Self.segment("元気です。", 1_000, 4_000),
          Self.segment("また。", 4_000, 5_000, [("ま", 4_100, 4_200), ("た", 4_200, 4_400)]),
        ]), language: "ja")
    #expect(
      try Self.summary(result) == [
        "はい。 100-400", "元気です。 1000-4000", "ま 4100-4200", "た。 4200-4400",
      ])
    #expect(result.wordTimingCoverage == ASRWordTimingCoverage(timed: 6, total: 11))
  }

  @Test("a Chinese sentence with a spaced Latin name keeps one time per word")
  func chineseFile() async throws {
    let result = try await Self.file(
      Self.native(
        "我用 iPhone 手机。",
        [
          Self.segment(
            "我用 iPhone 手机。", 0, 5_000,
            [("我", 100, 200), ("用", 200, 400), ("i", 500, 600), ("Phone", 600, 900), ("手机", 1_000, 1_400)])
        ]), language: "zh")
    #expect(
      try Self.summary(result) == [
        "我 100-200", "用 200-400", "iPhone 500-900", "手机。 1000-1400",
      ])
  }

  @Test("Korean words are its spaced words; a lone dash between them stays untimed")
  func koreanFile() async throws {
    let result = try await Self.file(
      Self.native(
        "안녕하세요. - 반갑습니다.",
        [
          Self.segment(
            "안녕하세요. - 반갑습니다.", 0, 5_000, [("안녕하세요.", 100, 900), ("반갑습니다.", 1_200, 2_000)])
        ]), language: "ko")
    #expect(
      try Self.summary(result) == ["안녕하세요. 100-900", "- untimed", "반갑습니다. 1200-2000"])
  }

  @Test("a character the library gives no word for is untimed, and every word around it keeps its time")
  func characterWithoutAWord() async throws {
    let japanese = try await Self.file(
      Self.native(
        "彼は「敵」だ、敵対的。",
        [
          Self.segment(
            "彼は「敵」だ、敵対的。", 0, 5_000,
            [("彼", 100, 300), ("は", 300, 500), ("だ", 900, 1_100), ("対", 1_500, 1_700), ("的", 1_700, 1_900)])
        ]), language: "ja")
    #expect(
      try Self.summary(japanese) == [
        "彼 100-300", "は 300-500", "「敵」 untimed", "だ、 900-1100", "敵 untimed", "対 1500-1700",
        "的。 1700-1900",
      ])
    let chinese = try await Self.file(
      Self.native(
        "篇章的结束,新篇章",
        [
          Self.segment(
            "篇章的结束,新篇章", 0, 5_000,
            [("的", 600, 700), ("结", 700, 800), ("束", 800, 900), ("新", 1_000, 1_100)])
        ]), language: "zh")
    #expect(
      try Self.summary(chinese) == [
        "篇章 untimed", "的 600-700", "结 700-800", "束, 800-900", "新 1000-1100", "篇章 untimed",
      ])
  }

  @Test("a word that fits the text in two places is not given either")
  func wordWithTwoPlaces() async throws {
    let result = try await Self.file(
      Self.native(
        "私の敵の家",
        [Self.segment("私の敵の家", 0, 5_000, [("私", 100, 300), ("の", 300, 500), ("家", 900, 1_200)])]),
      language: "ja")
    #expect(try Self.summary(result) == ["私 100-300", "の敵の untimed", "家 900-1200"])
  }

  @Test("a word the text does not hold times nothing it cannot be sure of")
  func wordsThatDoNotFollowTheText() async throws {
    let spaced = try await Self.file(
      Self.native(
        "One two three",
        [Self.segment("One two three", 0, 5_000, [("One", 100, 200), ("tow", 200, 300), ("three", 400, 600)])]),
      language: "en")
    #expect(try Self.summary(spaced) == ["One 100-200", "two untimed", "three 400-600"])
    let japanese = try await Self.file(
      Self.native("元気です。", [Self.segment("元気です。", 0, 5_000, [("元気", 100, 400), ("だ", 400, 500)])]),
      language: "ja")
    #expect(japanese.wordTimings == nil, "no run is guessed; the segment's time is used")
    #expect(japanese.segmentTimings == [ASRSegmentTiming(range: 0..<5, startMs: 0, endMs: 5_000)])
  }

  @Test(
    "a group that stopped early keeps its text, the next group still runs, and the worst reason is reported",
    arguments: [
      (TranscribeCppCompletion.repetition, TranscribeCppCompletion.complete, ASRIncompleteReason.repeated),
      (.complete, .truncated, .cutShort),
      (.repetition, .truncated, .repeated),
      (.truncated, .repetition, .repeated),
    ])
  func stoppedGroups(
    first: TranscribeCppCompletion, second: TranscribeCppCompletion, reason: ASRIncompleteReason
  ) async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      samples.count == Self.firstGroup
        ? Self.timed("One", 0, 2_000, first) : Self.timed("two", 0, 8_000, second)
    }
    let engine = try await Self.meetingEngine(driver)
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(result.text == "One two")
    #expect(result.incomplete == reason)
  }

  @Test("a stopped group without text adds nothing but is still reported")
  func stoppedGroupWithoutText() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      samples.count == Self.firstGroup
        ? TranscribeCppCohereBackendTests.run("", .repetition) : Self.timed("two", 0, 8_000)
    }
    let engine = try await Self.meetingEngine(driver)
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(result.text == "two")
    #expect(result.segmentTimings?.map(\.range) == [0..<3])
    #expect(result.incomplete == .repeated)
  }

  @Test("no text at all after a stop is a failure, never silence; no text without a stop is a success")
  func nothingWritten() async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      TranscribeCppCohereBackendTests.run(
        " ", samples.count == Self.firstGroup ? .repetition : .complete)
    }
    let engine = try await Self.meetingEngine(driver)
    await #expect(throws: TranscribeCppCohereError.runFailed(status: 19)) {
      _ = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    }
    driver.runOutcome = { _, _ in TranscribeCppCohereBackendTests.run("") }
    let empty = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(empty.text == "")
    #expect(empty.incomplete == nil)
    #expect(empty.meetingSpeechPreparation == .protectedSpeech)
  }

  @Test("a run with no speech is an empty success and the model is never run")
  func silentRun() async throws {
    let driver = FakeCohereDriver()
    let engine = try await Self.meetingEngine(driver) { _ in [] }
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(result.text == "")
    #expect(result.segmentTimings == [])
    #expect(result.meetingSpeechPreparation == .confirmedSilence)
    #expect(driver.lanes == [])
  }

  @Test("a speech detector that cannot run gives the whole run, marked so")
  func detectorUnavailable() async throws {
    struct Broken: Error {}
    let driver = FakeCohereDriver()
    let engine = try await Self.meetingEngine(driver) { _ in throw Broken() }
    let result = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    #expect(result.meetingSpeechPreparation == .detectionUnavailable)
    #expect(driver.lastSampleCount == 320_000)
  }

  @Test(
    "dictation's work, or a model taken away, yields the whole run; another failure keeps Cohere's error",
    arguments: [
      TranscribeCppExecutor.ExecutorError.preempted, .heartBusy, .modelUnavailable,
    ])
  func laterGroupGivesWay(error: TranscribeCppExecutor.ExecutorError) async throws {
    let driver = FakeCohereDriver()
    driver.runOutcome = { samples, _ in
      if samples.count == Self.secondGroup { throw error }
      return Self.timed("One", 0, 2_000)
    }
    let engine = try await Self.meetingEngine(driver)
    await #expect(throws: MeetingEngineYield()) {
      _ = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    }
    driver.runOutcome = { _, _ in throw TranscribeCppError(rawStatus: 5) }
    await #expect(throws: TranscribeCppCohereError.runFailed(status: 5)) {
      _ = try await engine.transcribe(samples: Self.meetingRun, language: "en")
    }
  }

  @Test("Remove during a meeting run stops it as a yield, before the next group")
  func removalDuringMeeting() async throws {
    let driver = FakeCohereDriver()
    driver.holdRuns()
    let engine = try await Self.meetingEngine(driver)
    let run = Task { try await engine.transcribe(samples: Self.meetingRun, language: "en") }
    await driver.waitForLog("enter 1 lang=en samples=32000")
    try await driver.bounded(Task { await engine.closeForRemoval() })
    await #expect(throws: MeetingEngineYield()) { try await driver.bounded(run) }
    #expect(driver.lanes.count == 1)
    #expect(driver.liveCount == 0)
  }

  @Test("a stopped pass is a cancellation, returned only after the native call has ended")
  func meetingCancellation() async throws {
    let driver = FakeCohereDriver()
    driver.holdRuns()
    let engine = try await Self.meetingEngine(driver)
    let run = Task { try await engine.transcribe(samples: Self.meetingRun, language: "en") }
    await driver.waitForLog("enter 1 lang=en samples=32000")
    run.cancel()
    await driver.waitForLog("drain-wait 1")
    #expect(!driver.log.contains("native-end 1"))
    driver.releaseRuns()
    await #expect(throws: CancellationError.self) { try await driver.bounded(run) }
    #expect(driver.log.contains("native-end 1"))
  }
}

private final class EntryCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func add() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}
