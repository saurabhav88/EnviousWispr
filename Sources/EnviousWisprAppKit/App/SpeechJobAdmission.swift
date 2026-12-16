import EnviousWisprCore

/// The one rule for which speech engine a job may use, decided before any work starts (#4578,
/// plan §3.3). Pure: it reads only its arguments. `SpeechModelLibrary` supplies the installed
/// set; each job's owner calls `decide` at its own start and renders a `.stop` through the
/// notice or terminal it already has. Only a meeting's transcript may run on another model than
/// the one asked for (`meetingModel`).
enum SpeechJobAdmission {
  /// A piece of work that needs a speech engine.
  enum Job: Equatable, Sendable {
    case dictation
    case fileImport
    case recoveryReplay
    case benchmark
    case meetingStart
    /// One model for a meeting's transcript; `meetingModel` decides which.
    case meetingTranscript
    /// "Transcribe again with" on an imported file: the person picked the model by name.
    case importedFileRetranscribe
  }

  enum StopReason: Equatable, Sendable {
    /// The requested engine is not on this Mac (the "isn't downloaded yet" notice).
    case engineNotDownloaded(ASRBackendType)
    /// No speech engine is on this Mac at all.
    case noEngineDownloaded
  }

  enum Decision: Equatable, Sendable {
    case use(ASRBackendType)
    case stop(StopReason)

    var engine: ASRBackendType? {
      switch self {
      case .use(let engine): engine
      case .stop: nil
      }
    }
  }

  static func decide(
    _ job: Job, requested: ASRBackendType, installed: Set<ASRBackendType>
  ) -> Decision {
    if installed.contains(requested) { return .use(requested) }
    let anyInstalled = !installed.isEmpty
    switch job {
    case .dictation, .fileImport, .benchmark, .recoveryReplay, .meetingTranscript:
      // Never a silent switch here. A meeting that needs another model asks `meetingModel`.
      return .stop(.engineNotDownloaded(requested))
    case .importedFileRetranscribe:
      // The person picked the model by name: never a substitute.
      return .stop(anyInstalled ? .engineNotDownloaded(requested) : .noEngineDownloaded)
    case .meetingStart:
      // Recording proceeds when any engine can write the transcript later.
      return anyInstalled ? .use(requested) : .stop(.noEngineDownloaded)
    }
  }

  // MARK: - The model a meeting's transcript runs on (#5414 §3.9)

  /// Whether a meeting may run on one model now.
  enum MeetingModelAvailability: Equatable, Sendable {
    case installed
    case notDownloaded
    /// Model delivery is off, so an installed model may not be read.
    case deliveryDisabled
    /// This Mac or this build does not offer the model.
    case modelUnavailable

    /// Why a meeting that asked for this model runs on another one; nil when it can run.
    var fallbackReason: MeetingTranscriptFallbackReason? {
      switch self {
      case .installed: nil
      case .notDownloaded: .notDownloaded
      case .deliveryDisabled: .deliveryDisabled
      case .modelUnavailable: .modelUnavailable
      }
    }
  }

  enum MeetingModelDecision: Equatable, Sendable {
    /// The chosen model, with the language it decodes in (nil is Auto).
    case use(SpeechModelID, language: String?)
    /// Another installed model, why, and the language it decodes in.
    case fallback(SpeechModelID, MeetingTranscriptFallbackReason, language: String?)
    /// No model can run: the audio is kept.
    case stop
  }

  /// The models tried, in order, when `chosen` is missing or does not know the language.
  static func meetingFallbackOrder(for chosen: SpeechModelID) -> [SpeechModelID] {
    switch chosen {
    case .cohereLarge: [.cohereSmall, .whisper, .parakeet]
    case .cohereSmall: [.cohereLarge, .whisper, .parakeet]
    case .parakeet: [.whisper, .cohereLarge, .cohereSmall]
    case .whisper: [.parakeet, .cohereLarge, .cohereSmall]
    }
  }

  /// The model one pass of a meeting runs on, for the model it asked for and the language set for
  /// it (nil is Auto, where no language check is possible).
  ///
  /// A set language comes first: the chosen model when it knows it, else the first installed
  /// model that does. When none does, a meeting still gets a transcript: the chosen model on Auto,
  /// or the first installed one.
  static func meetingModel(
    chosen: SpeechModelID, language: String?,
    availability: (SpeechModelID) -> MeetingModelAvailability,
    knows: (SpeechModelID, String) -> Bool
  ) -> MeetingModelDecision {
    let missing = availability(chosen).fallbackReason
    let installedOthers = meetingFallbackOrder(for: chosen).filter { availability($0) == .installed }
    if let language {
      if missing == nil, knows(chosen, language) { return .use(chosen, language: language) }
      if let other = installedOthers.first(where: { knows($0, language) }) {
        return .fallback(other, missing ?? .languageNotSupported, language: language)
      }
    }
    // On Auto, or no installed model knows the language: any installed model, on Auto.
    guard let missing else { return .use(chosen, language: nil) }
    guard let other = installedOthers.first else { return .stop }
    return .fallback(other, missing, language: nil)
  }
}

/// #4578: a job refused because its engine is not on this Mac, carried through a job's existing
/// load-failure path (crash replay's terminal refusal) rather than a new one.
struct SpeechEngineNotDownloadedError: Error, Equatable {
  let engine: ASRBackendType
}
