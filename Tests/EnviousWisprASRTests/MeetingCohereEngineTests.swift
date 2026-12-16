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
