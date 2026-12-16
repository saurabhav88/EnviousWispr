import EnviousWisprCore
import EnviousWisprTranscribeCpp
import Foundation

/// #5414: a Cohere model that is not dictation's: the copy one imported file, or one EnviousMeet
/// operation, runs on. Loaded and decoded at PREVIEW priority, so it never blocks dictation's
/// own engine work; it frees only the handle it loaded.
///
/// One size at a time. The lifecycle is `MeetingWhisperEngine`'s (an unload overtaking a load, a
/// load during Remove and a load refused by dictation's work all throw `MeetingEngineYield` and
/// leave nothing held); the decode conditioning and result mapping are the dictation backend's
/// (`TranscribeCppCohereBackend`), so a file gets the words dictation would.
package actor MeetingCohereEngine<Driver: CohereExecutorDriving> {
  private struct Loaded {
    let handle: Driver.Handle
    let model: SpeechModelID
  }

  private let driver: Driver
  private var loaded: Loaded?
  /// Bumped by every unload, so a load in flight across it frees its own result instead of
  /// keeping a model the unload already promised was gone.
  private var generation = 0
  private var loadsInFlight = 0
  private var drainWaiters: [CheckedContinuation<Void, Never>] = []
  /// The latest model free, kept so every unload waits for one already running.
  private var teardown: Task<Void, Never>?
  /// Set by `closeForRemoval()` until `reopenAfterRemoval()`: no load starts while Remove
  /// deletes model files.
  private var isClosed = false

  package init(driver: Driver) {
    self.driver = driver
  }

  /// The size held now, or nil.
  package var loadedModel: SpeechModelID? { loaded?.model }
  package var isClosedForRemoval: Bool { isClosed }

  /// Loads `model` from the admitted file at `modelPath`. The size already held is kept; the
  /// other size is freed first, so two sizes never sit in memory together.
  package func load(model: SpeechModelID, modelPath: String) async throws {
    precondition(model.family == .cohere, "not a Cohere model: \(model)")
    if loaded?.model == model { return }
    if loaded != nil { await unload() }
    guard !isClosed else { throw MeetingEngineYield() }
    let startGeneration = generation
    loadsInFlight += 1
    defer { finishLoad() }
    let handle: Driver.Handle
    do {
      handle = try await driver.load(modelPath: modelPath, lane: .preview)
    } catch {
      // A cancelled load returns before its native read of the model file ends. Wait for that
      // read, so an unload (and Remove after it) never leaves one behind.
      _ = await driver.awaitSettled(openedOn: .preview)
      if Task.isCancelled { throw CancellationError() }
      switch error {
      case TranscribeCppExecutor.ExecutorError.preempted,
        TranscribeCppExecutor.ExecutorError.heartBusy,
        TranscribeCppExecutor.ExecutorError.cancelled:
        throw MeetingEngineYield()
      case let native as TranscribeCppError:
        throw TranscribeCppCohereError.loadFailed(status: native.status)
      default:
        throw error
      }
    }
    guard generation == startGeneration else {
      await driver.unload(handle)
      throw MeetingEngineYield()
    }
    if let held = loaded {
      // A load that overlapped this one finished first: keep that model. The caller may run on
      // it only when it is the size it asked for.
      await driver.unload(handle)
      guard held.model == model else { throw MeetingEngineYield() }
      return
    }
    loaded = Loaded(handle: handle, model: model)
  }

  /// Decodes the whole of `samples` (16 kHz mono) in one run, exactly as dictation does. A run
  /// the model cut short or stopped for repetition is returned with its text and its reason
  /// (`ASRResult.incomplete`); a cancelled one throws `CancellationError` after the native call
  /// has ended.
  package func transcribeWholeFile(
    samples: [Float], language: String?, onInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws -> ASRResult {
    guard let loaded else { throw MeetingEngineYield() }
    try Task.checkCancellation()
    let hint = TranscribeCppCohereBackend<Driver>.engineLanguage(language)
    let start = ContinuousClock.now
    let run: TranscribeCppRunResult
    do {
      run = try await driver.transcribe(
        loaded.handle, samples: samples, language: hint, lane: .preview,
        onInferenceEntered: onInferenceEntered)
    } catch {
      await driver.waitForDrain(loaded.handle)
      if Task.isCancelled { throw CancellationError() }
      throw Self.runError(error)
    }
    let elapsed = ContinuousClock.now - start
    return TranscribeCppCohereBackend<Driver>.mapResult(
      run, language: hint, model: loaded.model, sampleCount: samples.count,
      processingTime: Double(elapsed / .milliseconds(1)) / 1000)
  }

  /// Aborts and drains any run, frees the model, and waits until every free already running and
  /// every load in flight has ended (a late load frees its own result). Repeatable.
  package func unload() async {
    generation &+= 1
    if let held = loaded {
      loaded = nil
      let previous = teardown
      let driver = driver
      teardown = Task {
        await previous?.value
        await driver.unload(held.handle)
      }
    }
    await teardown?.value
    while loadsInFlight > 0 {
      await withCheckedContinuation { drainWaiters.append($0) }
    }
  }

  /// Remove's step before the model files go: no new load starts, and `unload()` has freed every
  /// copy, in flight or held.
  package func closeForRemoval() async {
    isClosed = true
    await unload()
  }

  /// Remove's step after the deletion (successful or not): loads may start again.
  package func reopenAfterRemoval() {
    isClosed = false
  }

  /// A run's error once it has ended (the caller was not cancelled).
  private static func runError(_ error: any Error) -> any Error {
    switch error {
    case TranscribeCppExecutor.ExecutorError.preempted,
      TranscribeCppExecutor.ExecutorError.heartBusy,
      TranscribeCppExecutor.ExecutorError.cancelled,
      TranscribeCppExecutor.ExecutorError.modelUnavailable,
      is CancellationError:
      return MeetingEngineYield()
    case let native as TranscribeCppError where native.isAborted:
      return MeetingEngineYield()
    case let native as TranscribeCppError:
      return TranscribeCppCohereError.runFailed(status: native.status)
    default:
      return error
    }
  }

  private func finishLoad() {
    loadsInFlight -= 1
    guard loadsInFlight == 0 else { return }
    let waiters = drainWaiters
    drainWaiters = []
    for waiter in waiters { waiter.resume() }
  }
}

package typealias LiveMeetingCohereEngine = MeetingCohereEngine<LiveCohereExecutorDriver>
