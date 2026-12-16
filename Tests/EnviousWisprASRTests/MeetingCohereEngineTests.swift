import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprTranscribeCpp

/// #5414: the Cohere copy an imported file or a meeting runs on.
///
/// **What the user sees when this fails:** both Cohere sizes sit in memory at once, a removed
/// model stays loaded (or loads while its file is being deleted), Stop answers while the engine
/// still works, or a file transcribed with one size is recorded as the other.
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
}

private final class EntryCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func add() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}
