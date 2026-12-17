import EnviousWisprCore
import Foundation

/// What `MeetingParakeetEngine` needs from a speech backend. `ParakeetBackend` in production; a
/// fake in tests.
package protocol MeetingSpeechBackend: Actor {
  func prepareMeeting(selection: ParakeetModelSelection) async throws
  func transcribeMeeting(samples: [Float], language: String?) async throws -> ASRResult
  /// #5414: one whole file, with progress (a 0...1 fraction) and the moment the engine starts.
  func transcribeFile(
    samples: [Float], language: String?, onProgress: (@Sendable (Double) -> Void)?,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult
  func unload() async
}

extension ParakeetBackend: MeetingSpeechBackend {
  package func prepareMeeting(selection: ParakeetModelSelection) async throws {
    try await prepare(selection: selection, progressCallback: nil)
  }

  package func transcribeMeeting(samples: [Float], language: String?) async throws -> ASRResult {
    var options = TranscriptionOptions.default
    options.language = language
    return try await transcribe(audioSamples: samples, options: options)
  }

  package func transcribeFile(
    samples: [Float], language: String?, onProgress: (@Sendable (Double) -> Void)?,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    var options = TranscriptionOptions.default
    options.language = language
    await setTranscriptionProgressObserver(onProgress)
    do {
      let result = try await transcribe(
        audioSamples: samples, options: options, onInferenceEntered: onInferenceEntered)
      await setTranscriptionProgressObserver(nil)
      return result
    } catch {
      await setTranscriptionProgressObserver(nil)
      throw error
    }
  }
}

/// The Parakeet engine EnviousMeet transcribes with when it does not share dictation's
/// (#3972 §3.4, R4, R13, R17, R24): the live preview, and the final pass while dictation runs
/// Whisper. When dictation runs Parakeet, the final pass instead borrows dictation's loaded
/// Parakeet under the shared engine lease, so the Mac holds one copy and dictation waits until
/// the transcript is written (#4052, `MeetingParakeetRoute`, founder 2026-10-24).
///
/// Its OWN `ParakeetBackend` instance, never dictation's or recovery's: one backend actor shared
/// by two callers is not safe across its awaits (Codex consult r1 Q3; #4052 shares only under the
/// lease, which keeps every other caller out). It is resident only while a meeting pass runs, and it never
/// claims `EngineLease`, spends dictation's load accounting or publishes a load as dictation's
/// serving model (`ParakeetSelectionProvider` is never touched).
///
/// **Offline mode.** FluidAudio's `ModelHub.offlineMode` is process-global, so a second backend
/// does not isolate it; the existing owner (`ASRManager.admitOfflineMode`) still decides. A
/// meeting load is cache-only. When another load holds the other mode the load throws
/// `offlineModeBusy` at once (no vendor call, nothing spent); the caller waits on
/// `waitUntilOfflineModeAvailable()`, which ends on that load's release, and tries again.
///
/// **One operation at a time.** Load, transcribe and unload run strictly in order: each waits
/// for the previous one to return. An operation is an unstructured task, so a cancelled caller
/// never starts a second native call over one still running (R13); unload therefore waits for
/// an in-flight load or decode to finish before it frees the model.
@MainActor
package final class MeetingParakeetEngine {
  package enum EngineError: Error, Equatable {
    case notCacheOnly
    case notLoaded
    /// Another load holds the other offline mode; wait and retry.
    case offlineModeBusy
    /// The installed model may not be read now (model delivery is off).
    case modelSourceUnavailable
  }

  private let admission: ASRManager
  private let makeBackend: () -> any MeetingSpeechBackend
  private let isModelSourceUsable: @MainActor () -> Bool
  nonisolated(unsafe) private var backend: (any MeetingSpeechBackend)?

  deinit {
    if Thread.isMainThread {
      OffMainModelTeardown.release(&backend)
    } else {
      backend = nil
    }
  }
  private(set) package var loadedSelection: ParakeetModelSelection?
  /// The last queued operation; the next one starts after it.
  private var tail: Task<Void, Never>?

  /// `isModelSourceUsable`: false while model delivery is off. Read in the same MainActor turn
  /// as the offline-mode admission, so a delivery switch cannot slip between the two.
  package convenience init(
    offlineModeAdmission: ASRManager, isModelSourceUsable: @escaping @MainActor () -> Bool
  ) {
    self.init(
      offlineModeAdmission: offlineModeAdmission, makeBackend: { ParakeetBackend() },
      isModelSourceUsable: isModelSourceUsable)
  }

  /// `makeBackend` is the meeting's own backend factory; `package` so the meeting wiring's
  /// tests can count constructions (#4052: the shared route must build none).
  package init(
    offlineModeAdmission: ASRManager, makeBackend: @escaping () -> any MeetingSpeechBackend,
    isModelSourceUsable: @escaping @MainActor () -> Bool = { true }
  ) {
    self.admission = offlineModeAdmission
    self.makeBackend = makeBackend
    self.isModelSourceUsable = isModelSourceUsable
  }

  package var isLoaded: Bool { loadedSelection != nil }

  /// Whether `error` means "another load holds the other offline mode": temporary, never a
  /// missing or broken model.
  package nonisolated static func isTemporaryContention(_ error: Error) -> Bool {
    (error as? EngineError) == .offlineModeBusy
  }

  /// Loads the installed model `selection` names, from the admitted cache only. A load of the
  /// selection already loaded does nothing; a different selection replaces it.
  package func load(selection: ParakeetModelSelection) async throws {
    try await serialized { try await self.loadNow(selection) }
  }

  /// Transcribes one bounded piece. `samples` are 16 kHz mono; word times are relative to the
  /// piece's first sample.
  package func transcribe(samples: [Float], language: String?) async throws -> ASRResult {
    try await serialized {
      guard let backend = self.backend else { throw EngineError.notLoaded }
      return try await backend.transcribeMeeting(samples: samples, language: language)
    }
  }

  /// #5414: one whole file. The vendor call cannot be stopped, so a cancelled caller gets its
  /// answer when the call has ended.
  package func transcribe(
    samples: [Float], language: String?, onProgress: (@Sendable (Double) -> Void)?,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    try await serialized {
      guard let backend = self.backend else { throw EngineError.notLoaded }
      return try await backend.transcribeFile(
        samples: samples, language: language, onProgress: onProgress,
        onInferenceEntered: onInferenceEntered)
    }
  }

  /// Frees the model, after any operation already running has returned.
  package func unload() async {
    _ = try? await serialized { await self.unloadNow() }
  }

  /// Returns once a cache-only load would be admitted (the conflicting load released).
  /// Throws `CancellationError` when the caller is cancelled while waiting.
  package func waitUntilOfflineModeAvailable() async throws {
    try await admission.waitUntilOfflineModeAdmissible(cacheOnly: true)
  }

  private func loadNow(_ selection: ParakeetModelSelection) async throws {
    guard selection.cacheOnly else { throw EngineError.notCacheOnly }
    if loadedSelection == selection { return }
    if backend != nil { await unloadNow() }
    // No await between this check and the admission below.
    guard isModelSourceUsable() else { throw EngineError.modelSourceUnavailable }
    do {
      try admission.admitOfflineMode(cacheOnly: true)
    } catch is ParakeetOfflineModeConflictError {
      throw EngineError.offlineModeBusy
    }
    defer { admission.releaseOfflineModeAdmission() }
    var fresh: (any MeetingSpeechBackend)? = makeBackend()
    do {
      try await fresh!.prepareMeeting(selection: selection)
    } catch {
      // Whatever the failed prepare built is released before this throws, and the emptied
      // wrapper is dropped off-main after unload completes inside serialized.
      await fresh?.unload()
      OffMainModelTeardown.release(&fresh)
      throw error
    }
    backend = fresh
    fresh = nil
    loadedSelection = selection
  }

  private func unloadNow() async {
    guard backend != nil else { return }
    var retiring: (any MeetingSpeechBackend)? = nil
    swap(&retiring, &self.backend)
    loadedSelection = nil
    await retiring?.unload()
    OffMainModelTeardown.release(&retiring)
  }

  package var onSerializedWaitForTests: (@MainActor () -> Void)?

  private func serialized<T: Sendable>(
    _ operation: @escaping @MainActor () async throws -> T
  ) async throws -> T {
    let previous = tail
    let onWait = onSerializedWaitForTests
    let task = Task { @MainActor in
      if let previous {
        onWait?()
        await previous.value
      }
      return try await operation()
    }
    tail = Task { _ = await task.result }
    return try await task.value
  }
}
