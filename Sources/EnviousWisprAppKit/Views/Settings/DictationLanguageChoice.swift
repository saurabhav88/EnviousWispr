import EnviousWisprCore
import Foundation

/// #5414: the speech models the dictation language window reasons about, as values. The window
/// never reads the model library and never switches a model itself: the Speech model page builds
/// this value and acts on the window's closures.
struct DictationLanguageModels {
  /// The model dictation uses now.
  let inUse: SpeechModelID
  /// Models whose files are on this Mac.
  let installed: Set<SpeechModelID>
  /// The models the page lists, in list order.
  let offered: [SpeechModelID]
  /// A model's name in product text. Defaults to `SpeechModelID.displayName`; the page passes the
  /// model table's name (for example "Parakeet Ultra").
  let name: (SpeechModelID) -> String

  init(
    inUse: SpeechModelID, installed: Set<SpeechModelID>, offered: [SpeechModelID],
    name: @escaping (SpeechModelID) -> String = { $0.displayName }
  ) {
    self.inUse = inUse
    self.installed = installed
    self.offered = offered
    self.name = name
  }

  /// How many languages `model` knows, as the model list says it: "25 languages", or
  /// "99+ languages" for a model with no restriction.
  func languageCount(of model: SpeechModelID) -> String {
    guard let codes = LanguageLockOptions.lockableCodes(forModel: model) else {
      return String(
        localized: "99+ languages", comment: "Speech model list: Whisper's language count.")
    }
    return String(
      localized: "\(codes.count) languages",
      comment:
        "Speech model list: how many languages a model knows, as in 25 languages or 14 languages.")
  }

  /// #5508: how many languages Automatic covers for `model`, or nil when Automatic needs no
  /// warning. Only the Cohere models: they send no language hint on Automatic and write wrong
  /// text for a language outside their list. The one owner of this question for every surface.
  static func automaticCoverage(for model: SpeechModelID) -> Int? {
    guard model.family == .cohere else { return nil }
    return LanguageLockOptions.lockableCodes(forModel: model)?.count
  }

  /// #5508: the counted sentence above the model lists and under Automatic in the language window.
  static func automaticCoverageSentence(for model: SpeechModelID) -> String? {
    guard let count = automaticCoverage(for: model) else { return nil }
    return String(
      localized: "Cohere supports \(count) languages. Others may be transcribed incorrectly.",
      comment:
        "Speech model list, Setup compare and the Automatic language row: Cohere's language limit. %lld is its language count, such as 14."
    )
  }
}

/// #5414: the box shown after picking a language the model in use does not know
/// (approved "needs another model" box). Built only from values, so a test reads every word.
struct LanguageNeedsModelPrompt: Identifiable {
  enum Primary: Equatable {
    /// A model on this Mac knows the language: "Use {O}" switches to it with that language.
    case use(SpeechModelID)
    /// None on this Mac does: "See models" opens the model list.
    case seeModels
  }

  var id: String { language.code }
  let language: LanguageCatalog.Entry
  let title: String
  let message: String
  let primary: Primary
  let primaryTitle: String
  /// The offered models other than the one in use that know the language, in list order.
  let modelsThatKnow: [SpeechModelID]

  /// The box for `language`, or nil when no other offered model knows it (the window never lists
  /// such a language under NEEDS ANOTHER MODEL).
  static func make(language: LanguageCatalog.Entry, models: DictationLanguageModels) -> Self? {
    let knowing = models.offered.filter {
      $0 != models.inUse && LanguageLockOptions.knows($0, language.lockCode)
    }
    guard !knowing.isEmpty else { return nil }
    let lang = language.nameInSentence
    let use = models.name(models.inUse)
    let onMac = knowing.first { models.installed.contains($0) }
    let first = String(
      localized: "\(use) does not know \(lang).",
      comment:
        "Language list, needs another model box: first sentence. 1: model in use, 2: language name."
    )
    let second: String
    if let onMac {
      second = String(
        localized: "\(models.name(onMac)) does, and it is on this Mac.",
        comment:
          "Language list, needs another model box: a model that knows the language is already downloaded. %@ is a model name."
      )
    } else if knowing.count == 1 {
      second = String(
        localized: "\(models.name(knowing[0])) does.",
        comment:
          "Language list, needs another model box: one model that knows the language, not downloaded. %@ is a model name."
      )
    } else {
      let names = ListFormatter.localizedString(byJoining: knowing.map(models.name))
      second = String(
        localized: "\(names) do.",
        comment:
          "Language list, needs another model box: two or more models that know the language, none downloaded. %@ is their names joined as a list, such as Cohere Large, Cohere Small and Whisper."
      )
    }
    return LanguageNeedsModelPrompt(
      language: language,
      title: String(
        localized: "\(lang) needs another model",
        comment:
          "Language list: title of the box after picking a language the model in use cannot transcribe. %@ is a language name."
      ),
      message: "\(first) \(second)",
      primary: onMac.map { .use($0) } ?? .seeModels,
      primaryTitle: onMac.map {
        String(
          localized: "Use \(models.name($0))",
          comment: "Speech model list: switches to the named model. %@ is a model name.")
      }
        ?? String(
          localized: "See models",
          comment: "Language list, needs another model box: opens the model list."),
      modelsThatKnow: knowing)
  }
}

/// #5414: what the Speech model page's one Language row shows (approved row). The page draws it
/// with `SettingsRow`; this value owns every word.
struct DictationLanguageRow: Equatable {
  let title: String
  /// The grey line under the title, or nil when the model in use does not know the set language
  /// (the model card says why).
  let shortLine: String?
  /// The menu button's text: "Automatic" or the set language's name.
  let menuValue: String
  /// The "?" help, without its link.
  let help: String
  /// The link inside the help.
  let resetSuggestionsTitle: String

  static func make(
    mode: LanguageMode, stored: EnglishSpelling, models: DictationLanguageModels
  ) -> Self {
    let model = models.inUse
    let shortLine: String?
    let menuValue: String
    switch mode {
    case .auto:
      shortLine =
        DictationLanguageModels.automaticCoverage(for: model).map { count in
          String(
            localized: "Cohere supports \(count) languages. Check yours here.",
            comment:
              "Dictation Settings, Engine: short line under Language on Automatic when Cohere is in use. %lld is its language count, such as 14."
          )
        }
        ?? String(
          localized: "Detects the language you speak.",
          comment: "Dictation Settings, Engine: short line under Language on Automatic.")
      menuValue = String(
        localized: "Automatic",
        comment: "Dictation Settings, Engine: language menu when no language is set.")
    case .locked(let code):
      shortLine =
        LanguageLockOptions.knows(model, code)
        ? String(
          localized: "Dictation and preview use this language.",
          comment: "Dictation Settings, Engine: short line under Language when a language is set.")
        : nil
      menuValue = LanguageCatalog.entry(forLockedCode: code, spelling: stored).displayName
    }
    // #5508: Cohere on Automatic cannot promise suggestions; it says what to do instead.
    let cohereOnAuto = mode == .auto && DictationLanguageModels.automaticCoverage(for: model) != nil
    return DictationLanguageRow(
      title: String(
        localized: "Spoken language", comment: "Dictation Settings, Engine: the language row's name; the language you dictate in."),
      shortLine: shortLine,
      menuValue: menuValue,
      help: cohereOnAuto
        ? String(
          localized:
            "\(models.name(model)) knows \(models.languageCount(of: model)). If your language isn't supported, choose another speech model.",
          comment:
            "Dictation Settings, Engine: Language help on Automatic when Cohere is in use. 1: model name, 2: its language count, such as 14 languages."
        )
        : String(
          localized:
            "\(models.name(model)) knows \(models.languageCount(of: model)). The app can suggest a language when it hears one often.",
          comment:
            "Dictation Settings, Engine: Language help. 1: model name, 2: its language count, such as 14 languages."
        ),
      resetSuggestionsTitle: String(
        localized: "Reset suggestions",
        comment: "Dictation Settings, Engine: link in the Language help."))
  }
}
