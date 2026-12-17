import EnviousWisprASR
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// #3147 PR3: one imported file transcribed again with the engine and model the user chose
/// (Transcribe again with), then cleaned by the file-import cleanup policy with settings frozen
/// for THAT engine. It produces the new content; `TranscriptRetranscription` decides whether it
/// may replace the row.
///
/// **It never touches the shared dictation engine or any global setting.** The chosen model runs
/// on a copy only this job uses (`ImportedASREngines`), so the model that runs is the selection
/// itself, never whatever dictation happens to serve; nothing is switched, and nothing is
/// downloaded (a model that is not installed now fails the run). The import wizard's
/// `choose`/`start` are not used: they read the shared engine selection and save a NEW row.
///
/// **One engine claim, released only after the physical work exits.** The claim is the same
/// `.fileImport` lease the wizard takes, so a dictation, a crash replay or a wizard run cannot
/// start while this one decodes or cleans, and an engine switch defers until it ends. The claim
/// goes back only after the engine copy has unloaded (its native call drained) and the cleanup
/// returned, on every exit, cancellation included, and exactly once.
@MainActor
final class ImportedFileTranscriber {

  /// Why a run produced no content. Every one leaves the History row as it was.
  enum Failure: Error, Equatable, Sendable {
    /// Another workload holds the engine.
    case busy
    /// The file read now is not the one identified before the run.
    case sourceChanged
    /// The chosen model is not installed or not usable now. Nothing is downloaded.
    case modelUnavailable
    /// The engine heard no words.
    case noSpeech
    /// #5414: the model stopped before the end of the file (cut short, or stopped for
    /// repetition). Its text never replaces a whole transcript.
    case incomplete
    case failed
    case cancelled
  }

  /// What a run froze when it claimed the engine: the cleanup settings for the chosen engine,
  /// and the run configuration derived from them.
  struct FrozenRun: Sendable, Equatable {
    let settings: RecordingSettingsSnapshot
    let configuration: FileImportCoordinator.RunConfiguration
  }

  /// The file-import cleanup primitives, wired to the same owners the wizard uses.
  struct Cleanup {
    /// Freezes the file-cleanup settings for the chosen model and the FILE's language (never
    /// dictation's), freezes the cleanup runner with them, and returns the run configuration.
    /// Called once, under the claim.
    let freeze: @MainActor (ImportedASRSelection, LanguageMode) -> FrozenRun
    /// Readies the bundled local polisher the configuration names, and holds it for this run.
    /// False refuses the cleanup; the transcription still stands.
    let prepareLocalPolish: @MainActor (FileImportCoordinator.RunConfiguration) async -> Bool
    /// Runs the pieces through the frozen chain in order (`FileImportRunner.process(parts:)`).
    let processParts: FileImportCoordinator.ProcessParts
    /// After the physical work: releases the polisher hold and the cleanup's cached selections.
    let release: @MainActor () -> Void
  }

  /// #4578: whether this exact model may run now (`SpeechModelLibrary.admits`), read fresh.
  private let admits: @MainActor (SpeechModelID) async -> Bool
  private let admission: EngineAdmissionAccess
  private let engines: any ImportedASREngines
  private let decode: @Sendable (URL) async throws -> AudioFileDecoder.Decoded
  private let readIdentity: @Sendable (URL) async throws -> ImportedSourceIdentity
  private let cleanup: Cleanup
  private let captureASRFailure: @MainActor (any Error, ASRBackendType) -> Void
  /// #4611: the wizard's speaker step (`SpeakerLabeler`), so Transcribe again with finds the
  /// speakers again and a one-voice file gets its paragraph times. Nil (tests) skips it, and
  /// the new text then carries no turns, as before.
  private let speakerLabeler: (@MainActor ([Float], TimeInterval) async -> SpeakerAnalysis)?

  /// The run holding the engine now, so the settings gates that defer tearing down a polisher
  /// or an Ollama model in use can see it (the wizard's `pinnedLocalPolishModel` twins). Nil
  /// once the claim is released.
  private(set) var heldRun: FrozenRun?
  /// Whether a run physically holds the engine claim (claim to release, which outlasts Cancel).
  private(set) var isEngineHeld = false
  /// Subtitle timing sidecars captured per completed transcription result ID (#5044), so a
  /// concurrent refused `.busy` request never wipes an active job's timing.
  private var timingSidecarsByResultID: [UUID: TranscriptTimingSidecar] = [:]
  private var timingSidecarOrder: [UUID] = []

  private func recordTimingSidecar(_ sidecar: TranscriptTimingSidecar?, for resultID: UUID) {
    guard let sidecar else { return }
    if timingSidecarsByResultID[resultID] == nil {
      timingSidecarOrder.append(resultID)
      while timingSidecarOrder.count > 16 {
        let evicted = timingSidecarOrder.removeFirst()
        timingSidecarsByResultID.removeValue(forKey: evicted)
      }
    }
    timingSidecarsByResultID[resultID] = sidecar
  }

  func takeLastTimingSidecar(for transcript: Transcript) -> TranscriptTimingSidecar? {
    timingSidecarOrder.removeAll { $0 == transcript.id }
    guard let captured = timingSidecarsByResultID.removeValue(forKey: transcript.id),
      captured.textSHA256 == MeetingDocumentHash.sha256(transcript.text)
    else { return nil }
    return captured
  }

  init(
    admission: EngineAdmissionAccess,
    engines: any ImportedASREngines,
    cleanup: Cleanup,
    decode: @escaping @Sendable (URL) async throws -> AudioFileDecoder.Decoded = {
      try await AudioFileDecoder.decode(url: $0)
    },
    readIdentity: @escaping @Sendable (URL) async throws -> ImportedSourceIdentity = {
      try await ImportedSourceFingerprint.read(url: $0)
    },
    captureASRFailure: @escaping @MainActor (any Error, ASRBackendType) -> Void = { _, _ in },
    admits: @escaping @MainActor (SpeechModelID) async -> Bool = { _ in true },
    speakerLabeler: (@MainActor ([Float], TimeInterval) async -> SpeakerAnalysis)? = nil
  ) {
    self.admits = admits
    self.speakerLabeler = speakerLabeler
    self.admission = admission
    self.engines = engines
    self.cleanup = cleanup
    self.decode = decode
    self.readIdentity = readIdentity
    self.captureASRFailure = captureASRFailure
  }

  /// Transcribes the file at `url`, which must still be the file `identity` names, with
  /// `selection`, and cleans the words. The returned `Transcript` carries only the new
  /// transcription's fields (words, cleaned document, language, engine, polish credit); it has
  /// no turns, so no old speaker range can index the new words.
  ///
  /// `language` is the file's, already checked against the model (`SpeechLanguageQuestion`).
  /// `onProgress` gets the transcription's 0...1 fraction from a model that reports one, and
  /// nothing after the decode ended or the run was cancelled.
  func transcribe(
    url: URL, identity: ImportedSourceIdentity, selection: ImportedASRSelection,
    language: LanguageMode, onProgress: @escaping @MainActor @Sendable (Double) -> Void = { _ in }
  ) async -> Result<Transcript, Failure> {
    if Task.isCancelled { return .failure(.cancelled) }
    let token: EngineLease.Token
    switch admission.claim() {
    case .granted(let granted): token = granted
    case .refused: return .failure(.busy)
    }
    isEngineHeld = true
    var froze = false
    let outcome = await runHoldingClaim(
      url: url, identity: identity, selection: selection, language: language,
      onProgress: onProgress, froze: &froze)
    // Every path of the run has unloaded the engine copy and returned from the cleanup by now.
    // The guards clear BEFORE the release retries run (the wizard's order): a deferred Ollama
    // eviction or classifier release retried while this job still read as holding the engine
    // would only defer again.
    heldRun = nil
    isEngineHeld = false
    admission.release(token)
    if froze { cleanup.release() }
    return outcome
  }

  private func runHoldingClaim(
    url: URL, identity: ImportedSourceIdentity, selection: ImportedASRSelection,
    language: LanguageMode, onProgress: @escaping @MainActor @Sendable (Double) -> Void,
    froze: inout Bool
  ) async -> Result<Transcript, Failure> {
    let backend = selection.backendType
    // #4578: the job decision first (the person picked this model by name: never a substitute).
    // The admission and model-identity checks under the install hold below still protect the
    // exact bytes.
    guard await admits(selection.modelID) else { return .failure(.modelUnavailable) }
    if Task.isCancelled { return .failure(.cancelled) }
    let frozen = cleanup.freeze(selection, language)
    froze = true
    heldRun = frozen

    var decoded: AudioFileDecoder.Decoded?
    do {
      decoded = try await decode(url)
    } catch {
      return .failure(Task.isCancelled ? .cancelled : .failed)
    }
    if Task.isCancelled { return .failure(.cancelled) }
    // The words must come from the identified file: read its identity after the decode, so a
    // file replaced since History looked it up is refused rather than transcribed.
    guard let after = try? await readIdentity(url), after == identity else {
      return .failure(Task.isCancelled ? .cancelled : .sourceChanged)
    }
    if Task.isCancelled { return .failure(.cancelled) }

    var languageCode: String?
    if case .locked(let code) = frozen.settings.languageMode { languageCode = code }
    let decoding = TranscriptionInFlight()
    let asr: ASRResult
    // Kept for the speaker step after the engine copy unloads (the wizard keeps the same PCM).
    let analysisSamples = speakerLabeler == nil ? [] : (decoded?.samples ?? [])
    let durationSeconds = decoded?.seconds ?? 0
    do {
      try await engines.load(selection)
      if Task.isCancelled { throw CancellationError() }
      asr = try await engines.transcribe(
        decoded?.samples ?? [], language: languageCode,
        onProgress: { if decoding.isCurrent { onProgress($0) } }, onInferenceEntered: nil)
      decoding.isCurrent = false
    } catch {
      decoding.isCurrent = false
      decoded = nil
      // Drains any native call still running, frees the copy and ends its model hold.
      await engines.unload()
      if Task.isCancelled || error is CancellationError { return .failure(.cancelled) }
      if error is ImportedModelUnavailable { return .failure(.modelUnavailable) }
      captureASRFailure(error, backend)
      return .failure(.failed)
    }
    decoded = nil
    await engines.unload()
    if Task.isCancelled { return .failure(.cancelled) }
    // Before the empty check: a run stopped early with no text did not hear silence.
    guard asr.incomplete == nil else { return .failure(.incomplete) }
    guard !asr.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      return .failure(.noSpeech)
    }
    let mediaEndMs = durationSeconds > 0 ? Int((durationSeconds * 1000.0).rounded()) : nil
    let capturedTiming = TranscriptTimingSidecar.build(
      from: asr, attemptID: nil, mediaEndMs: mediaEndMs)
    // #4611: who spoke, and the turns (speaker turns, or one voice's paragraphs) the cleanup
    // then runs per turn, as the wizard does. A failed or skipped step keeps one plain document.
    var speakers: FileImportTurnAssembly.Result?
    if let speakerLabeler {
      let outcome = await speakerLabeler(analysisSamples, durationSeconds)
      if Task.isCancelled { return .failure(.cancelled) }
      speakers = await FileImportTurnAssembly.assemble(
        outcome: outcome, words: asr.wordTimings, segments: asr.segmentTimings, rawText: asr.text)
      if Task.isCancelled { return .failure(.cancelled) }
    }
    return await clean(
      asr, language: asr.language ?? languageCode, selection: selection,
      configuration: frozen.configuration, speakers: speakers,
      timingSidecar: capturedTiming)
  }

  /// The wizard's cleanup policy (`FileImportCoordinator.polishAll`): the raw words are the
  /// floor, a refused polisher keeps them uncleaned, a part that could not be cleaned keeps its
  /// words, and a cancelled run produces nothing. With turns, each turn is cleaned as its own
  /// pieces and stored with the speaker analysis, as the wizard's final write does.
  private func clean(
    _ asr: ASRResult, language: String?, selection: ImportedASRSelection,
    configuration: FileImportCoordinator.RunConfiguration,
    speakers: FileImportTurnAssembly.Result? = nil,
    timingSidecar: TranscriptTimingSidecar? = nil
  ) async -> Result<Transcript, Failure> {
    let raw = asr.text
    let turns: [Turn]? = if case .turns(let t, _) = speakers { t } else { nil }
    let analysis: TranscriptSpeakerAnalysis? =
      switch speakers {
      case .turns(_, let a)?: a
      case .none(let a, _, _)?: a
      case nil: nil
      }
    /// The speaker fields with the turns as cleaned (or raw, when the cleanup never reached them).
    func withSpeakers(
      _ transcript: Transcript, parts: [FileImportCoordinator.Part], completed: Bool
    ) -> Transcript {
      guard let analysis else { return transcript }
      let final = turns.map {
        FileImportDocumentMath.finalTurns($0, parts: parts, cleanupCompleted: completed)
      }
      return transcript.mergingSpeakerFields(analysis: analysis, turns: final)
    }
    let base = Transcript(
      text: raw, language: language, processingTime: asr.processingTime,
      backendType: selection.backendType, speechModelRaw: selection.modelID.rawValue)
    let cut = FileImportDocumentMath.cleanupPieces(
      turns: turns, rawText: raw,
      maximumWords: FileImportDocumentMath.partCeiling(configuration))
    guard !cut.pieces.isEmpty else {
      let result = withSpeakers(
        base.withImportResult(
          raw, wasPolished: false, llmProvider: configuration.polishProvider.rawValue,
          llmModel: configuration.polishModel), parts: [], completed: true)
      recordTimingSidecar(timingSidecar, for: result.id)
      return .success(result)
    }
    let polisherReady = await cleanup.prepareLocalPolish(configuration)
    if Task.isCancelled { return .failure(.cancelled) }
    // The wizard keeps the transcription and refuses only the cleanup.
    guard polisherReady else {
      let result = withSpeakers(base, parts: [], completed: false)
      recordTimingSidecar(timingSidecar, for: result.id)
      return .success(result)
    }

    var parts: [FileImportCoordinator.Part] = []
    do {
      try await cleanup.processParts(cut.pieces, language) { index, outcome in
        guard !Task.isCancelled, index == parts.count, cut.pieces.indices.contains(index)
        else { return false }
        parts.append(
          FileImportCoordinator.Part(
            id: index, text: outcome.displayText, isUnpolished: outcome.isUnpolished,
            wasPolished: outcome.polishedText != nil,
            polishWasAttempted: outcome.wasPolishAttempted,
            turnID: cut.turnIDs.indices.contains(index) ? cut.turnIDs[index] : nil,
            trailingGap: cut.gaps.indices.contains(index) ? cut.gaps[index] : "",
            cloudSetup: outcome.cloudSetup))
        return true
      }
    } catch {
      // The processor could not finish its roster: accepted parts stand, the rest stay raw.
    }
    if Task.isCancelled { return .failure(.cancelled) }
    let completed = parts.count == cut.pieces.count
    for index in parts.count..<cut.pieces.count {
      parts.append(
        FileImportCoordinator.Part(
          id: index, text: cut.pieces[index], isUnpolished: true, wasPolished: false,
          turnID: cut.turnIDs.indices.contains(index) ? cut.turnIDs[index] : nil,
          trailingGap: cut.gaps.indices.contains(index) ? cut.gaps[index] : ""))
    }
    let result = withSpeakers(
      base.withImportResult(
        FileImportDocumentMath.joinedDocument(parts),
        wasPolished: parts.contains(where: \.wasPolished),
        llmProvider: configuration.polishProvider.rawValue, llmModel: configuration.polishModel),
      parts: parts, completed: completed)
    recordTimingSidecar(timingSidecar, for: result.id)
    return .success(result)
  }
}

/// Whether the decode a progress report belongs to is still running. Reports hop to the main
/// actor, so one can arrive after its decode ended.
@MainActor
private final class TranscriptionInFlight {
  var isCurrent = true
}

/// The chosen model is not installed, not admitted or not readable now. Nothing is downloaded.
struct ImportedModelUnavailable: Error, Equatable {}

/// The speech engine one file runs on when that is not dictation's loaded model (Transcribe
/// again, and Transcribe a File with another model): a copy only this run loads. The
/// `.fileImport` engine claim keeps two runs from using it at once.
@MainActor
protocol ImportedASREngines: AnyObject {
  /// Loads exactly `selection` from what is installed now; throws `ImportedModelUnavailable`
  /// when it is not installed or usable. The caller always calls `unload()` afterwards.
  func load(_ selection: ImportedASRSelection) async throws
  /// Transcribes 16 kHz mono samples on the loaded copy, whole. `onProgress` gets a 0...1
  /// fraction from a model that reports one; `onInferenceEntered` fires as the engine starts.
  func transcribe(
    _ samples: [Float], language: String?,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult
  /// Waits for any native call still running, frees the copy and ends the model hold.
  /// Repeatable.
  func unload() async
}

/// The production `ImportedASREngines`: the chosen Parakeet on its own backend (the meeting
/// engine's own-copy primitive, cache-only), or the chosen Whisper or Cohere size on its own
/// executor session (`MeetingWhisperEngine`, `MeetingCohereEngine`). None publishes a load as
/// dictation's, reads the selected engine, or downloads. Every copy decodes the whole file, as
/// dictation's own engine does for an import.
///
/// **Model removal.** A Parakeet copy holds the delivery controller's install-use gate for its
/// install directory from before the load until after the unload, so a Remove or replacement
/// of that install waits for the run (the meeting engine's contract, `MeetingModelUseGate`).
/// A Whisper or Cohere copy is freed by Remove itself: the composition closes the engine this
/// type is given (`closeForRemoval()`) before the model file goes, which makes a running decode
/// end as a failure that keeps the old row.
@MainActor
final class ImportedEngineCopies: ImportedASREngines {
  struct Parakeet {
    /// The process-wide offline-mode owner a cache-only load is admitted through.
    let offlineModeAdmission: ASRManager
    /// False while model delivery is off: an installed model may not be read.
    let isModelSourceUsable: @MainActor () -> Bool
    /// Whether the install in this directory is the admitted one now.
    let isInstallAdmitted: @MainActor (URL) async -> Bool
    let modelUseGate: MeetingModelUseGate
    var makeBackend: () -> any MeetingSpeechBackend = { ParakeetBackend() }
  }

  struct Whisper {
    /// The admitted model file now, or nil when none is admitted.
    let admittedModelPath: @MainActor () async -> String?
    let isDeliveryEnabled: @MainActor () -> Bool
    let load: @MainActor (_ modelPath: String) async throws -> Void
    let transcribe:
      @MainActor (
        _ samples: [Float], _ language: String?, _ onProgress: @escaping @Sendable (Double) -> Void,
        _ onInferenceEntered: ASRInferenceEntryObserver?
      ) async throws -> ASRResult
    let unload: @MainActor () async -> Void

    /// Bound to an engine instance the composition also closes on Remove.
    static func live(
      engine: LiveMeetingWhisperEngine, admittedModelPath: @escaping @MainActor () async -> String?,
      isDeliveryEnabled: @escaping @MainActor () -> Bool
    ) -> Whisper {
      Whisper(
        admittedModelPath: admittedModelPath, isDeliveryEnabled: isDeliveryEnabled,
        load: { try await engine.load(modelPath: $0) },
        transcribe: {
          try await engine.transcribeWholeFile(
            samples: $0, language: $1, onProgress: $2, onInferenceEntered: $3)
        },
        unload: { await engine.unload() })
    }
  }

  struct Cohere {
    /// The admitted file of one size now, or nil when none is admitted.
    let admittedModelPath: @MainActor (SpeechModelID) async -> String?
    let load: @MainActor (_ model: SpeechModelID, _ modelPath: String) async throws -> Void
    let transcribe:
      @MainActor (
        _ samples: [Float], _ language: String?, _ onInferenceEntered: ASRInferenceEntryObserver?
      ) async throws -> ASRResult
    let unload: @MainActor () async -> Void

    /// Bound to an engine instance the composition also closes on Remove.
    static func live(
      engine: LiveMeetingCohereEngine,
      admittedModelPath: @escaping @MainActor (SpeechModelID) async -> String?
    ) -> Cohere {
      Cohere(
        admittedModelPath: admittedModelPath,
        load: { try await engine.load(model: $0, modelPath: $1) },
        transcribe: {
          try await engine.transcribeWholeFile(samples: $0, language: $1, onInferenceEntered: $2)
        },
        unload: { await engine.unload() })
    }

    /// No Cohere model can be loaded (tests that never use one).
    static let none = Cohere(
      admittedModelPath: { _ in nil }, load: { _, _ in throw ImportedModelUnavailable() },
      transcribe: { _, _, _ in throw ImportedModelUnavailable() }, unload: {})
  }

  /// Bounded so an offline mode that keeps changing hands fails the run instead of spinning.
  static let maxContentionAttempts = 3

  private let parakeet: Parakeet
  private let whisper: Whisper
  private let cohere: Cohere
  private let parakeetEngine: MeetingParakeetEngine
  /// The family `load` was last asked for, so `unload` frees that engine even after a failed load.
  private var attempted: ASRBackendType?
  private var heldUseKey: String?

  init(parakeet: Parakeet, whisper: Whisper, cohere: Cohere = .none) {
    self.parakeet = parakeet
    self.whisper = whisper
    self.cohere = cohere
    self.parakeetEngine = MeetingParakeetEngine(
      offlineModeAdmission: parakeet.offlineModeAdmission, makeBackend: parakeet.makeBackend,
      isModelSourceUsable: parakeet.isModelSourceUsable)
  }

  /// The Parakeet selection the copy holds now (nil when none), for tests and receipts.
  var loadedParakeetSelection: ParakeetModelSelection? { parakeetEngine.loadedSelection }

  func load(_ selection: ImportedASRSelection) async throws {
    attempted = selection.backendType
    switch selection {
    case .parakeet(let request, _):
      guard request.cacheOnly else { throw ImportedModelUnavailable() }
      let key = MeetingModelUseGate.key(forInstallDirectory: request.directory)
      try await parakeet.modelUseGate.beginUse(key)
      heldUseKey = key
      // Asked under the hold: no Remove or replacement can start on this install after this.
      guard await parakeet.isInstallAdmitted(request.directory) else {
        throw ImportedModelUnavailable()
      }
      try await loadParakeet(request)
    case .whisper(let file, _):
      guard whisper.isDeliveryEnabled(), let path = await whisper.admittedModelPath(),
        URL(fileURLWithPath: path).standardizedFileURL == file.standardizedFileURL
      else { throw ImportedModelUnavailable() }
      try await whisper.load(path)
    case .cohere(let model, let file, _):
      guard let path = await cohere.admittedModelPath(model),
        URL(fileURLWithPath: path).standardizedFileURL == file.standardizedFileURL
      else { throw ImportedModelUnavailable() }
      try await cohere.load(model, path)
    }
  }

  private func loadParakeet(_ request: ParakeetModelSelection) async throws {
    for attempt in 1...Self.maxContentionAttempts {
      do {
        try await parakeetEngine.load(selection: request)
        return
      } catch MeetingParakeetEngine.EngineError.notCacheOnly {
        throw ImportedModelUnavailable()
      } catch MeetingParakeetEngine.EngineError.modelSourceUnavailable {
        throw ImportedModelUnavailable()
      } catch
        where MeetingParakeetEngine.isTemporaryContention(error)
        && attempt < Self.maxContentionAttempts
      {
        try await parakeetEngine.waitUntilOfflineModeAvailable()
      }
    }
  }

  func transcribe(
    _ samples: [Float], language: String?,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    let progress: @Sendable (Double) -> Void = { fraction in
      Task { @MainActor in onProgress(fraction) }
    }
    switch attempted {
    case .parakeet:
      return try await parakeetEngine.transcribe(
        samples: samples, language: language, onProgress: progress,
        onInferenceEntered: onInferenceEntered)
    case .whisper:
      return try await whisper.transcribe(samples, language, progress, onInferenceEntered)
    case .cohere: return try await cohere.transcribe(samples, language, onInferenceEntered)
    case nil: throw ImportedModelUnavailable()
    }
  }

  func unload() async {
    switch attempted {
    case .parakeet: await parakeetEngine.unload()
    case .whisper: await whisper.unload()
    case .cohere: await cohere.unload()
    case nil: break
    }
    attempted = nil
    // The hold ends only after the copy is gone.
    if let key = heldUseKey {
      heldUseKey = nil
      await parakeet.modelUseGate.endUse(key)
    }
  }
}
