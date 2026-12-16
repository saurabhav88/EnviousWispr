import EnviousWisprCore

/// #5414: the speech model and language of ONE imported file. Never read from or written to
/// dictation's settings: choosing another model for a file leaves dictation as it was.
struct FileSpeechChoice: Equatable, Sendable {
  var model: SpeechModelID
  /// Automatic until the person picks "Language of this file".
  var language: LanguageMode = .auto
  /// The English the person picked for this file; used only when `language` is English.
  var spelling: EnglishSpelling = .american

  var languageCode: String? {
    if case .locked(let code) = language { return code }
    return nil
  }
}

/// What one Transcribe a File run was started with. `copy` names the exact installed model the
/// run loads for itself, or is nil when the file uses dictation's own loaded model.
struct FileRunPlan: Equatable, Sendable {
  let choice: FileSpeechChoice
  let copy: ImportedASRSelection?
}

extension SpeechModelID {
  /// Whether this model's engine says how far a transcription is. Cohere does not, so its
  /// progress is shown as time passed, never as a percentage.
  var reportsTranscriptionProgress: Bool {
    switch self {
    case .parakeet, .whisper: true
    case .cohereLarge, .cohereSmall: false
    }
  }
}
