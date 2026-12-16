import EnviousWisprCore
import EnviousWisprTranscribeCpp
import Foundation

extension TranscribeCppCohereBackend {
  /// #5414: the meeting decode on `handle` at preview priority, over the same speech groups
  /// Whisper's uses (`MeetingWhisperPreparation.decodeGroups`). Each group is decoded exactly as
  /// recorded: no silence is added, because Cohere can write words on digital silence.
  ///
  /// A group the model cut short or stopped for repetition keeps the text it wrote and the run
  /// goes on; the result says the worst reason any group gave. When no group wrote anything and
  /// one stopped, it throws `MeetingEngineStoppedEmpty`: never reported as silence. `segmentTimings` is never nil,
  /// so the result stays segment-timed when no word is timed; with word times, a segment that has
  /// none is one entry of its own time (`CohereWordTimes.map`). The language is the one the
  /// engine was given, never a guess.
  ///
  /// Every native exit is joined before this returns; errors as `meetingError` maps them.
  static func meetingDecode(
    driver: Driver, handle: Driver.Handle, model: SpeechModelID, samples: [Float],
    language: String?, route: String, detectSpeech: MeetingSpeechSpans,
    isAdmitted: @Sendable () async -> Bool
  ) async throws -> ASRResult {
    let start = ContinuousClock.now
    let hint = engineLanguage(language)
    var ending = TranscribeCppCompletion.complete
    // Beside every bound segment of `grouped`, in order.
    var words: [[CohereWordTimes.Word]] = []
    let grouped = try await MeetingWhisperPreparation.decodeGroups(
      samples: samples, route: route, log: .cohere, detectSpeech: detectSpeech,
      isAdmitted: isAdmitted
    ) { group in
      let run: TranscribeCppRunResult
      do {
        run = try await driver.transcribe(
          handle, samples: Array(samples[group]), language: hint, lane: .preview,
          wordTimes: CohereWordTimes.isEnabled, onInferenceEntered: nil)
      } catch {
        await driver.waitForDrain(handle)
        if Task.isCancelled { throw CancellationError() }
        throw meetingError(error)
      }
      switch (ending, run.completion) {
      case (_, .complete), (.repetition, _): break
      case (_, .truncated), (_, .repetition): ending = run.completion
      }
      let text = run.text.trimmingCharacters(in: .whitespacesAndNewlines)
      let segments = LiveTranscribeCppWhisperBackend.bindSegments(
        run.segments, text: text, envelope: group, originalSampleCount: samples.count)
      words += CohereWordTimes.words(of: run.segments, bound: segments, envelope: group)
      return (text, segments)
    }
    if grouped.text.isEmpty, let reason = incompleteReason(ending) {
      throw MeetingEngineStoppedEmpty(reason: reason)
    }
    let timed = CohereWordTimes.map(
      text: grouped.text, segments: grouped.segments, words: words, sampleCount: samples.count)
    return ASRResult(
      text: grouped.text, language: hint, duration: Double(samples.count) / Double(sampleRate),
      processingTime: Double((ContinuousClock.now - start) / .milliseconds(1)) / 1000,
      backendType: .cohere, wordTimings: timed?.words, wordTimingCoverage: timed?.coverage,
      segmentTimings: grouped.segments,
      meetingSpeechPreparation: grouped.preparation, incomplete: incompleteReason(ending),
      modelID: model)
  }

  /// A file or meeting run's error once it has ended (the caller was not cancelled).
  static func meetingError(_ error: any Error) -> any Error {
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
}

/// #5414: a Cohere model that is not dictation's: the copy one imported file, or one EnviousMeet
/// operation, runs on. Loaded and decoded at PREVIEW priority, so it never blocks dictation's
/// own engine work; it frees only the handle it loaded.
///
/// One size at a time. The lifecycle is `MeetingWhisperEngine`'s (an unload overtaking a load, a
/// load during Remove and a load refused by dictation's work all throw `MeetingEngineYield` and
/// leave nothing held); the decode conditioning and result mapping are the dictation backend's
/// (`TranscribeCppCohereBackend`), so a file gets the words dictation would. A file is decoded
/// whole (`transcribeWholeFile`); a meeting run by its speech groups (`transcribe`).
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
  /// The speech detector each meeting decode creates fresh; tests pass their own.
  private let detectSpeech: MeetingSpeechSpans

  package init(
    driver: Driver, detectSpeech: @escaping MeetingSpeechSpans = MeetingWhisperPreparation.bundled
  ) {
    self.driver = driver
    self.detectSpeech = detectSpeech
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

  /// Whether `handle` is still this engine's loaded model (no unload or Remove since).
  private func holds(_ handle: Driver.Handle) -> Bool {
    !isClosed && loaded?.handle == handle
  }

  /// One EnviousMeet run on the loaded size, decoded by its speech groups
  /// (`TranscribeCppCohereBackend.meetingDecode`). Throws `MeetingEngineYield` when nothing is
  /// loaded, when dictation's work comes first, and when the model goes away under it.
  package func transcribe(samples: [Float], language: String?) async throws -> ASRResult {
    guard let loaded else { throw MeetingEngineYield() }
    let handle = loaded.handle
    return try await TranscribeCppCohereBackend<Driver>.meetingDecode(
      driver: driver, handle: handle, model: loaded.model, samples: samples, language: language,
      route: "own_model", detectSpeech: detectSpeech, isAdmitted: { await self.holds(handle) })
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
        wordTimes: CohereWordTimes.isEnabled,
        onInferenceEntered: onInferenceEntered)
    } catch {
      await driver.waitForDrain(loaded.handle)
      if Task.isCancelled { throw CancellationError() }
      throw TranscribeCppCohereBackend<Driver>.meetingError(error)
    }
    let elapsed = ContinuousClock.now - start
    return TranscribeCppCohereBackend<Driver>.mapResult(
      run, language: hint, model: loaded.model, sampleCount: samples.count,
      processingTime: Double(elapsed / .milliseconds(1)) / 1000, timed: true)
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

  private func finishLoad() {
    loadsInFlight -= 1
    guard loadsInFlight == 0 else { return }
    let waiters = drainWaiters
    drainWaiters = []
    for waiter in waiters { waiter.resume() }
  }
}

package typealias LiveMeetingCohereEngine = MeetingCohereEngine<LiveCohereExecutorDriver>
