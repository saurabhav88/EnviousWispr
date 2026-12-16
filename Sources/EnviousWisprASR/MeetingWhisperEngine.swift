import EnviousWisprCore
import EnviousWisprTranscribeCpp
import Foundation

extension TranscribeCppWhisperBackend {
  /// #3973 C3: the meeting decode on `handle` at preview priority, with dictation's batch
  /// conditioning (silence padding, the silent-tail filter, segment binding with timestamps).
  ///
  /// #4254 (plan §17): the speech groups of the run (`MeetingWhisperPreparation.decodeGroups`,
  /// which owns detection, order, admission and joining) are each decoded with the look-ahead;
  /// segment times stay group-relative, the silent-tail filter reads the ORIGINAL run with the
  /// group's offset and end, and binding applies the group's offset once.
  ///
  /// Every native exit is joined before this returns. A cancelled pass throws
  /// `CancellationError`; preemption, a refusal while dictation's work runs, an aborted run, a
  /// model gone under it and a lost admission throw `MeetingEngineYield`; any other native
  /// failure is a run failure the job counts.
  static func meetingDecode(
    driver: Driver, handle: Driver.Handle, samples: [Float], language: String?,
    route: String, detectSpeech: MeetingSpeechSpans,
    isAdmitted: @Sendable () async -> Bool
  ) async throws -> ASRResult {
    let start = ContinuousClock.now
    var dropped = 0
    var isFirstGroup = true
    var groupLanguage = language
    var reportedLanguage = language
    let grouped = try await MeetingWhisperPreparation.decodeGroups(
      samples: samples, route: route, log: .whisper, detectSpeech: detectSpeech,
      isAdmitted: isAdmitted
    ) { group in
      var input = Array(samples[group])
      input.append(contentsOf: [Float](repeating: 0, count: silencePaddingSamples))
      let run: TranscribeCppRunResult
      do {
        run = try await driver.transcribe(
          handle, samples: input, language: groupLanguage, lane: .preview, onInferenceEntered: nil,
          onProgress: nil)
      } catch {
        await driver.waitForDrain(handle)
        if Task.isCancelled { throw CancellationError() }
        throw meetingError(error)
      }
      // Times stay group-relative: the filter and binding each apply the group's offset once.
      let tail = WhisperSilentTailFilter.filter(
        run, statsSamples: samples, segmentOffsetSamples: group.lowerBound,
        realEndSample: group.upperBound)
      dropped += tail.dropped
      let part = mapResult(
        tail.result, languageHint: groupLanguage, envelope: group,
        originalSampleCount: samples.count, processingTime: 0, enableTimestamps: true)
      if isFirstGroup, language == nil, let detected = part.language {
        // One run keeps one language, as the single decode did. Only the first group decides;
        // when it detects none, later calls stay automatic and no language is reported.
        groupLanguage = detected
        reportedLanguage = detected
      }
      isFirstGroup = false
      return (part.text, part.segmentTimings ?? [])
    }
    await logSilentTail(dropped, route: "meeting")
    return ASRResult(
      text: grouped.text, language: reportedLanguage,
      duration: Double(samples.count) / Double(sampleRate),
      processingTime: Double((ContinuousClock.now - start) / .milliseconds(1)) / 1000,
      backendType: .whisper, segmentTimings: grouped.segments,
      // Nothing was decoded in confirmed silence, so nothing was filtered.
      silentTailDropped: grouped.preparation == .confirmedSilence ? nil : dropped,
      meetingSpeechPreparation: grouped.preparation)
  }

  /// A meeting decode's error once its run has ended (the caller was not cancelled).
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
      return TranscribeCppWhisperError.runFailed(status: native.status)
    default:
      return error
    }
  }
}

/// #3973 C3: EnviousMeet's own Whisper Large v3 Turbo, used only while dictation runs another
/// engine (when dictation runs Whisper the meeting decodes on dictation's loaded model instead,
/// so one copy is resident). Loaded and decoded at PREVIEW priority, so it never blocks
/// dictation's Whisper teardown, which waits only for sessions opened on the heart lane.
///
/// The route loads it for one engine operation and unloads it after, so a switch of dictation
/// into Whisper waits for one operation, never the whole pass. Every session goes through the
/// one process-wide executor, so quit's executor teardown frees it whatever state it is in.
package actor MeetingWhisperEngine<Driver: WhisperExecutorDriving> {
  private let driver: Driver
  private var handle: Driver.Handle?
  /// Bumped by every unload, so a load that was in flight across it frees its own result
  /// instead of keeping a model the unload already promised was gone.
  private var generation = 0
  private var loadsInFlight = 0
  private var drainWaiters: [CheckedContinuation<Void, Never>] = []
  /// The latest model free, kept so every unload waits for one already running (the route's
  /// own unload, then Remove's) instead of returning while the model is still being freed.
  private var teardown: Task<Void, Never>?
  /// Closed by `closeForRemoval()` until `reopenAfterRemoval()`: no load starts while Remove
  /// deletes the model files.
  private var isClosed = false
  /// Tests only: told, on the engine, the moment `closeForRemoval()` is about to return.
  private var removalObserver: (@Sendable () -> Void)?

  /// #4254: the speech detector each decode creates fresh; tests pass their own.
  private let detectSpeech: MeetingSpeechSpans

  package init(driver: Driver, detectSpeech: @escaping MeetingSpeechSpans = MeetingWhisperPreparation.bundled) {
    self.driver = driver
    self.detectSpeech = detectSpeech
  }

  package var isLoaded: Bool { handle != nil }

  /// Whether `handle` is still this engine's loaded model (no unload or Remove since).
  private func holds(_ loaded: Driver.Handle) -> Bool {
    !isClosed && handle.map { $0 == loaded } == true
  }
  package var isClosedForRemoval: Bool { isClosed }

  /// Loads the model at `modelPath`. A load refused or preempted because dictation's engine
  /// work came first, a load during Remove, and a load an unload overtook throw
  /// `MeetingEngineYield`; nothing is then held.
  package func load(modelPath: String) async throws {
    guard handle == nil else { return }
    guard !isClosed else { throw MeetingEngineYield() }
    let startGeneration = generation
    loadsInFlight += 1
    defer { finishLoad() }
    let loaded: Driver.Handle
    do {
      loaded = try await driver.load(modelPath: modelPath, lane: .preview)
    } catch {
      // A cancelled load returns before its native read of the model file ends. Wait for that
      // read, so an unload (and Remove after it) never leaves one behind.
      _ = await driver.awaitSettled(openedOn: .preview)
      if Task.isCancelled { throw CancellationError() }
      switch error {
      case TranscribeCppExecutor.ExecutorError.preempted,
        TranscribeCppExecutor.ExecutorError.heartBusy:
        throw MeetingEngineYield()
      default:
        throw error
      }
    }
    guard generation == startGeneration else {
      await driver.unload(loaded)
      throw MeetingEngineYield()
    }
    // A second load that overlapped this one already holds a model: keep that one.
    guard handle == nil else {
      await driver.unload(loaded)
      return
    }
    handle = loaded
  }

  package func transcribe(samples: [Float], language: String?) async throws -> ASRResult {
    guard let handle else { throw MeetingEngineYield() }
    return try await TranscribeCppWhisperBackend<Driver>.meetingDecode(
      driver: driver, handle: handle, samples: samples, language: language, route: "own_model",
      detectSpeech: detectSpeech, isAdmitted: { await self.holds(handle) })
  }

  /// #5414: one imported file decoded whole, exactly as dictation's own Whisper decodes it
  /// (`TranscribeCppWhisperBackend.decodeWhole`), at preview priority and with progress.
  package func transcribeWholeFile(
    samples: [Float], language: String?, onProgress: (@Sendable (Double) -> Void)? = nil,
    onInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws -> ASRResult {
    guard let handle else { throw MeetingEngineYield() }
    var options = TranscriptionOptions.default
    options.language = language
    do {
      return try await TranscribeCppWhisperBackend<Driver>.decodeWhole(
        driver: driver, handle: handle, samples: samples, options: options, lane: .preview,
        onProgress: onProgress, onInferenceEntered: onInferenceEntered, route: "file_copy")
    } catch {
      if Task.isCancelled { throw CancellationError() }
      throw TranscribeCppWhisperBackend<Driver>.meetingError(error)
    }
  }

  /// Aborts and drains any run, frees the model, and waits until every free already running
  /// and every load in flight has ended (a late load frees its own result). Repeatable.
  package func unload() async {
    generation &+= 1
    if let handle {
      self.handle = nil
      let previous = teardown
      let driver = driver
      teardown = Task {
        await previous?.value
        await driver.unload(handle)
      }
    }
    await teardown?.value
    while loadsInFlight > 0 {
      await withCheckedContinuation { drainWaiters.append($0) }
    }
  }

  /// Remove's step before the model files go: no new load starts, and `unload()` has freed
  /// every copy, in flight or held.
  package func closeForRemoval() async {
    isClosed = true
    await unload()
    removalObserver?()
  }

  package func setRemovalObserver(_ observer: (@Sendable () -> Void)?) {
    removalObserver = observer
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

package typealias LiveMeetingWhisperEngine = MeetingWhisperEngine<LiveWhisperExecutorDriver>
