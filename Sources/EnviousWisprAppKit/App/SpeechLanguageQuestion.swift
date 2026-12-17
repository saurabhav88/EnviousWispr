import EnviousWisprCore

/// #5414: the one language check before a file is transcribed, for Transcribe a File and for
/// History's Transcribe again. A model asked for a language it does not know writes wrong words,
/// so the person is asked before any job exists.
struct SpeechLanguageQuestion: Equatable, Sendable {
  /// The model that does not know the language.
  let model: SpeechModelID
  let languageCode: String
  /// A model ready on this Mac that knows it, or nil when none is.
  let other: SpeechModelID?

  enum Answer: Equatable, Sendable {
    case run(LanguageMode)
    case ask(SpeechLanguageQuestion)
  }

  /// `ready`: the installed models in the order the screen lists them; the first that knows the
  /// language is named. Automatic never asks: no model is told a language then.
  static func answer(
    model: SpeechModelID, language: LanguageMode, ready: [SpeechModelID]
  ) -> Answer {
    guard case .locked(let code) = language, !LanguageLockOptions.knows(model, code) else {
      return .run(language)
    }
    return .ask(
      SpeechLanguageQuestion(
        model: model, languageCode: code,
        other: ready.first { $0 != model && LanguageLockOptions.knows($0, code) }))
  }
}
