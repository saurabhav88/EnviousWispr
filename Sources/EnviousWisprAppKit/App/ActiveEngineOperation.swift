import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// The ONE door for callers that need to load or transcribe on whichever speech
/// engine is currently active, without knowing which one that is (#1386 PR-2).
///
/// It exists because "load the active engine" used to mean one thing —
/// `ASRManagerInterface.loadModel()` — and that is no longer true. Parakeet still
/// loads through the manager (in-process or its XPC helper). Whisper must load
/// in-process through the backend the adapter drives, behind its relocation gate:
/// the manager's XPC route would have the helper build a second WhisperKit model
/// where the gate cannot reach it, and mapping a model whose bytes may still be
/// moving is exactly what that gate prevents.
///
/// Its callers are the ones that never went through the normal dictation doors:
/// crash recovery, the Diagnostics benchmark, and since #2648 file import, whose
/// Transcription step lets the user pick All Languages for one recording — a
/// direct `ASRManager.transcribe` there throws `ASRManagerNotOwnedError`, since
/// Whisper does not live in the manager. Streaming deliberately
/// stays on the manager — Whisper does not stream through it, and the manager
/// answers `activeBackendSupportsStreaming` false for a backend it does not own.
@MainActor
struct ActiveEngineOperation {

  #if DEBUG
    /// #2207 Live UAT seam. The readiness postcondition guards a race that
    /// CANNOT be staged by hand: a load must return normally and readiness must
    /// be false in the two-statement window before the check. In production that
    /// needs an unload, cancel or engine switch to land inside that window.
    ///
    /// Armed via `DebugFaultEndpoint`'s `force_readiness_lost`, which is itself
    /// gated behind `EW_FAULT_INJECTION=1`, so this cannot arm in a shipped app.
    /// Mirrors the #1707 batch-decode fault oracle: a DEBUG seam that exists so a
    /// Live UAT can prove behaviour at the real engine boundary.
    ///
    /// ONE-SHOT by construction. A sticky flag would fault every subsequent load
    /// in the session, including the retry, and the UAT would then be unable to
    /// tell "retried and succeeded" from "never retried".
    /// Seeded from the environment at first read, because the condition this
    /// seam exists to stage happens DURING LAUNCH RECOVERY — `scanAndRecover()`
    /// runs from `applicationDidFinishLaunching()`, seconds before a socket
    /// command could arrive. A socket-only arm could never reach the replay it
    /// is meant to fault, which would make the whole Live UAT prove nothing.
    /// `EW_FORCE_READINESS_LOST=1` arms it for the first load of that launch.
    static var forceNextReadinessLost =
      ProcessInfo.processInfo
      .environment["EW_FORCE_READINESS_LOST"] == "1"

    /// Reads and DISARMS. Named for the consumption because the disarm is the
    /// load-bearing half.
    static func consumeForcedReadinessLoss() -> Bool {
      guard forceNextReadinessLost else { return false }
      forceNextReadinessLost = false
      return true
    }
  #endif
  /// Whether the active engine already has a model resident.
  let isLoaded: () async -> Bool
  /// Load the active engine's model through that engine's own safe door.
  ///
  /// POSTCONDITION (#2207): a non-throwing return means THE ENGINE IS READY, not
  /// merely that the load call returned. It previously meant only the latter —
  /// `ASRManager.loadModel()` records readiness rather than requiring it
  /// (`ASRManager.swift:175-177`) — while both callers already assumed the
  /// stronger meaning. `ASREngineNotReadyAfterLoadError` is thrown when the
  /// engine's own readiness projection is false after the loader returns.
  let load: () async throws -> Void
  /// Batch-transcribe on the active engine. #3546 §3.7 T1: the inference observation travels
  /// with this call to the backend's synchronous vendor-call boundary. `nil` for readerless
  /// recovery replay and benchmark calls.
  let transcribe:
    (
      _ audioSamples: [Float], _ options: TranscriptionOptions,
      _ onInferenceEntered: ASRInferenceEntryObserver?
    ) async throws -> ASRResult
  /// Thrown by an operation built without `fileDecode`; production always wires one.
  struct FileDecodeNotWired: Error {}
  /// The decode behind `transcribe(fileSamples:options:onInferenceEntered:)`. Only the production
  /// wiring sets it: an operation built by hand without one fails a file run loudly instead of
  /// handing back a result with no times.
  var fileDecode:
    (
      _ audioSamples: [Float], _ options: TranscriptionOptions,
      _ onInferenceEntered: ASRInferenceEntryObserver?
    ) async throws -> ASRResult = { _, _, _ in throw FileDecodeNotWired() }
  /// #5414: `transcribe` for an imported file, whose speaker names, paragraphs and subtitles need
  /// times. Cohere is asked for its word and segment times here and only here; the other engines
  /// answer both calls alike. A method named `transcribe`, so the engine inventory
  /// (`EngineMutationInventoryFreezeTests`) sees its callers.
  func transcribe(
    fileSamples: [Float], options: TranscriptionOptions,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    try await fileDecode(fileSamples, options, onInferenceEntered)
  }
  /// #2918: install a 0...1 transcription-progress observer on whichever engine the next
  /// `transcribe` drives (the backend clears it on exit). Defaulted to a no-op so the tests
  /// that build the operation by hand keep their shape; the production wiring routes it
  /// exactly as `transcribe` routes.
  var setTranscriptionProgressObserver:
    (_ observer: (@MainActor @Sendable (Double) -> Void)?) async -> Void = { _ in }
  /// Hard-cancel whatever the active engine holds in flight (#445 Discard).
  /// Best-effort by the same physics as the engines themselves: generation
  /// bumps + task drops land instantly; a running Core ML load/decode cannot
  /// be stopped cooperatively and finishes before the recovery gate opens.
  let hardCancel: () async -> Void

  /// The production wiring. Lives beside the type rather than in the composition
  /// root: the root names subsystems, it does not spell out their routing.
  /// Whisper resolves to the same in-process backend the adapter drives, so
  /// the relocation gate always runs, and the backend's single-flight makes a
  /// recovery load and an adapter warm-up ONE load rather than two models.
  /// - Parameter afterLoadForTesting: invoked ONLY when non-nil, after the
  ///   selected loader returns and before the readiness postcondition is read.
  ///   Optional-and-nil rather than a default no-op closure, so production adds
  ///   no suspension point at all.
  ///
  ///   It exists because the Whisper branch cannot produce the postcondition's
  ///   failure naturally: `prepare()` DELIBERATELY throws superseded when an
  ///   unload races its warm-up, precisely so it never "reports success while the
  ///   backend is actually unloaded" (`WhisperLoadStateMachine`'s `throwSuperseded`). Without
  ///   a seam the test would either race a concurrent unload — timing-dependent,
  ///   which this repo forbids — or substitute a fake loader, which would stop
  ///   testing this factory at all.
  /// - Parameter parakeetUpgrade: #3546, the Parakeet selection-policy owner.
  ///   A Parakeet load here first settles a pending selection point through it,
  ///   so this door never loads the request an earlier selection published.
  static func live(
    asrManager: any ASRManagerInterface, parakeetUpgrade: ParakeetUpgradeCoordinator,
    whisperBackend: LiveTranscribeCppWhisperBackend,
    cohereBackend: any CohereBackendDriving,
    afterLoadForTesting: (@MainActor () async -> Void)? = nil
  ) -> ActiveEngineOperation {
    let readiness: @MainActor () async -> Bool = {
      switch asrManager.activeBackendType {
      case .whisper: return await whisperBackend.isReady
      case .parakeet: return asrManager.isModelLoaded
      case .cohere: return await cohereBackend.isReady
      }
    }
    // Both routes are this one decode; they differ only in what Cohere is asked for.
    let decode:
      @MainActor (
        _ samples: [Float], _ options: TranscriptionOptions, _ wordTimes: Bool,
        _ onInferenceEntered: ASRInferenceEntryObserver?
      ) async throws -> ASRResult = { samples, options, wordTimes, onInferenceEntered in
        switch asrManager.activeBackendType {
        case .whisper:
          return try await whisperBackend.transcribe(
            audioSamples: samples, options: options, onInferenceEntered: onInferenceEntered)
        case .parakeet:
          return try await asrManager.transcribe(
            audioSamples: samples, options: options, onInferenceEntered: onInferenceEntered)
        case .cohere:
          return try await cohereBackend.transcribe(
            audioSamples: samples, options: options, wordTimes: wordTimes,
            onInferenceEntered: onInferenceEntered)
        }
      }
    var operation = ActiveEngineOperation(
      isLoaded: readiness,
      load: {
        switch asrManager.activeBackendType {
        case .whisper:
          try await whisperBackend.prepare()
        case .parakeet:
          // #3546: every Parakeet load here runs the same load and failure
          // sequence a warm-up does. A pending selection settles first (A-fail,
          // E19, bounded repair); a frozen reload keeps the identity already
          // serving but still takes the bounded repair, so an import, a recovery
          // replay or a Diagnostics run is not left failing on damaged files.
          let prepared = try await parakeetUpgrade.prepareLoad()
          try await parakeetUpgrade.loadPrepared(
            prepared,
            checkCaller: { try Task.checkCancellation() },
            load: { try await asrManager.loadModel() })
        case .cohere:
          try await cohereBackend.prepare()
        }
        if let afterLoadForTesting { await afterLoadForTesting() }
        // The SAME projection `isLoaded` vends, deliberately: a postcondition
        // read from a different source could disagree with what every caller
        // then consults, which would trade one false success for another.
        var ready = await readiness()
        #if DEBUG
          // #2207 Live UAT: fault the READ, not the throw. The production
          // `guard` below and the production error both still run, so the UAT
          // exercises the real guard rather than proving the seam works.
          if ActiveEngineOperation.consumeForcedReadinessLoss() { ready = false }
        #endif
        guard ready else { throw ASREngineNotReadyAfterLoadError() }
      },
      transcribe: { samples, options, onInferenceEntered in
        try await decode(samples, options, false, onInferenceEntered)
      },
      hardCancel: {
        // Mirrors load/transcribe's routing. Whisper's `unload()` supersedes
        // the in-flight load/warm-up (generation bump + task drop) so a joined
        // recovery `prepare()` aborts instead of blocking dictation until the
        // model finishes loading (Codex 2b-r2 P1). Engine switches defer while
        // recovery replays, so the routing read here is stable.
        switch asrManager.activeBackendType {
        case .whisper:
          await whisperBackend.unload()
        case .parakeet:
          asrManager.cancelInFlightLoad()
        case .cohere:
          await cohereBackend.unload()
        }
      })
    operation.fileDecode = { samples, options, onInferenceEntered in
      try await decode(samples, options, true, onInferenceEntered)
    }
    // #2918: routed exactly as `transcribe` is. The file path calls Whisper directly, so
    // the observer goes straight on that backend (hopping to the MainActor here, as
    // `ASRManager.transcribe` does for its own backends); every other engine goes through
    // the manager, which installs it per call.
    operation.setTranscriptionProgressObserver = { observer in
      switch asrManager.activeBackendType {
      case .whisper:
        var hopped: (@Sendable (Double) -> Void)? = nil
        if let observer {
          hopped = { @Sendable fraction in Task { @MainActor in observer(fraction) } }
        }
        await whisperBackend.setTranscriptionProgressObserver(hopped)
      case .parakeet:
        asrManager.onTranscriptionProgress = observer
      case .cohere:
        // The engine reports no progress for Cohere.
        break
      }
    }
    return operation
  }
}
