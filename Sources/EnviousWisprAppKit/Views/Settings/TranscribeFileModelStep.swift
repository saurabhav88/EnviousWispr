import EnviousWisprCore
import Foundation

/// #5414: what the Transcription step of Transcribe a File shows and what each press does, as
/// values: the speech model and language for THIS file only, in the shared model table. Approved
/// screens: `other/final/app.js` (`filePage` step 2, `wantMsg`, the `lk` box).
///
/// Nothing here reads or writes a setting: the view hands in the facts and acts on the step.
enum TranscribeFileModelStep {
  typealias Install = SpeechModelChoice.Install

  struct Facts {
    /// The models the list shows, in list order.
    var rows: [SpeechModelTable.Row]
    /// The file's model and language.
    var choice: FileSpeechChoice
    /// The model dictation uses now ("Dictation keeps {model}").
    var dictationModel: SpeechModelID
    /// Where each model stands on this Mac. A missing entry is "not downloaded".
    var installs: [SpeechModelID: Install] = [:]
    /// The model a Download & use in this list waits for, if any.
    var downloadPick: SpeechModelID? = nil
    /// The language "Download & use anyway" was pressed for, if it was.
    var downloadAnyway: String? = nil
    /// The file's length, for the Time column.
    var audioSeconds: Double = 0
    /// Cohere Small is suggested over Large on this Mac (`SetupAdvice.suggestsCohereSmall`), for
    /// "Slower on this Mac" under Cohere Large.
    var suggestsSmall: Bool = false

    func row(_ model: SpeechModelID) -> SpeechModelTable.Row {
      rows.first { $0.model == model } ?? SpeechModelTable.row(for: model)
    }

    func name(_ model: SpeechModelID) -> String { row(model).name }

    func install(_ model: SpeechModelID) -> Install { installs[model] ?? .notDownloaded }

    /// The file's locked language (a lock code such as "el"), nil on Automatic.
    var language: String? { choice.languageCode }

    /// The file's language in a sentence ("Greek", "English (UK)"), "" on Automatic.
    var languageName: String {
      guard let language else { return "" }
      return LanguageCatalog.entry(forLockedCode: language, spelling: choice.spelling)
        .nameInSentence
    }

    /// Whether `model` can write the file's language. Automatic is always yes.
    func knows(_ model: SpeechModelID) -> Bool {
      guard let language else { return true }
      return LanguageLockOptions.knows(model, language)
    }

    /// The file's model is on this Mac.
    var isLive: Bool { install(choice.model) == .ready }

    /// Use is on: the file's model is on this Mac and knows the file's language.
    var canContinue: Bool { isLive && knows(choice.model) }
  }

  /// The installs this list shows. The model dictation uses counts as on this Mac while its
  /// install fact settles, and so does a model that still serves while its upgrade waits for
  /// Try Again (Parakeet v3 under a blocked Ultra): the file can use it now; Try Again stays on
  /// the Speech model page (#5414 final review).
  static func installs(
    _ live: [SpeechModelID: SpeechModelChoice.Install], unknown: Set<SpeechModelID>,
    stillServes: Set<SpeechModelID>, dictation: SpeechModelID
  ) -> [SpeechModelID: SpeechModelChoice.Install] {
    var installs = live
    if unknown.contains(dictation) { installs[dictation] = .ready }
    for model in stillServes { installs[model] = .ready }
    return installs
  }

  // MARK: - The list

  /// The rows. The file's model is the selected row when it is on this Mac (it reads
  /// "Selected"); a model that does not know the file's language says so and shows no time.
  static func items(_ facts: Facts) -> [SpeechModelChoice.Item] {
    let knowing = Set(facts.rows.map(\.model).filter(facts.knows))
    let cells = SpeechModelTable.cells(facts.rows, time: time(facts), timed: knowing)
    return facts.rows.map { row in
      var install = facts.install(row.model)
      if row.model == facts.choice.model, install == .ready { install = .inUse }
      var warning: SpeechModelChoice.Warning?
      if !facts.knows(row.model) {
        warning = .doesNotKnow(languageName: facts.languageName)
      } else if row.model == .cohereLarge, facts.suggestsSmall {
        warning = .slowOnThisMac
      }
      return SpeechModelChoice.Item(
        row: row, install: install, warning: warning, cells: cells[row.model] ?? [:])
    }
  }

  /// The time column: this file's speech-to-text time.
  static func time(_ facts: Facts) -> SpeechModelTable.TimeColumn {
    .file(audioSeconds: facts.audioSeconds)
  }

  // MARK: - The line above the page's buttons

  struct Footer: Equatable {
    let text: String
    let isWarning: Bool
    var isDownloading = false

    /// Shown only when it changes what the person can do or expects: why Use is off, or that a
    /// download runs while Use still takes the file's model.
    var isShown: Bool { isWarning || isDownloading }
  }

  static func footer(_ facts: Facts) -> Footer {
    if !facts.isLive {
      return Footer(
        text: String(
          localized: "Choose a model that is on this Mac, then press Use.",
          comment:
            "Transcribe a File, speech model page: above the buttons when the chosen model is not on this Mac. Use is the button."
        ),
        isWarning: true)
    }
    let model = facts.name(facts.choice.model)
    if !facts.knows(facts.choice.model) {
      return Footer(
        text: String(
          localized: "\(model) does not know \(facts.languageName). Choose another model.",
          comment:
            "Transcribe a File, speech model page: above the buttons. 1: model name, 2: language name."
        ), isWarning: true)
    }
    if let pick = facts.downloadPick, pick != facts.choice.model {
      let name = facts.name(pick)
      let stillUses = String(
        localized: "You can still press Use \(model).",
        comment:
          "Transcribe a File, speech model page: while another model downloads, the button still takes this one. %@ is a model name; Use is the button, followed by that name."
      )
      let first: String? =
        switch facts.install(pick) {
        case .downloading(let percent): SpeechModelPage.Copy.isDownloading(name, percent)
        case .paused(let percent): SpeechModelPage.Copy.isPausedAt(name, percent)
        case .failed: SpeechModelPage.Copy.didNotDownload(name)
        case .ready, .inUse, .notDownloaded: nil
        }
      if let first {
        let isDownloading = if case .downloading = facts.install(pick) { true } else { false }
        return Footer(
          text: "\(first) \(stillUses)", isWarning: false, isDownloading: isDownloading)
      }
    }
    return Footer(
      text: String(
        localized: "All models run on this Mac.",
        comment: "Transcribe a File, speech model page: every model runs on this Mac."),
      isWarning: false)
  }

  // MARK: - Presses

  indirect enum Step: Equatable {
    /// Ask first.
    case ask(LanguageDialog)
    /// The model is on this Mac: it becomes the file's model.
    case choose(SpeechModelID)
    /// "Use anyway": the file's model, with the file's language set to Automatic.
    case chooseWithAutomatic(SpeechModelID)
    /// Download (or resume) the model; it becomes the file's model when ready. `anyway`: the
    /// language the person accepted to lose; the file's language changes to Automatic then.
    case download(SpeechModelID, anyway: String?)
    case pause(SpeechModelID)
    /// Parakeet's Try Again after it stopped loading: a new round of tries, loaded now. The
    /// file's model does not change.
    case retryLoad(SpeechModelID)
    /// The press on the selected row, or a box's Keep: nothing changes.
    case nothing
  }

  /// A row's button (or a press on the row).
  static func press(_ action: SpeechModelChoice.Action, on model: SpeechModelID, _ facts: Facts)
    -> Step
  {
    switch action {
    case .use:
      return facts.knows(model) ? .choose(model) : .ask(languageDialog(model, facts))
    case .tryAgain where facts.install(model) == .failed(.couldNotLoad, saved: nil):
      return .retryLoad(model)
    case .download, .resume, .tryAgain:
      let freshStart: Bool =
        switch facts.install(model) {
        case .notDownloaded: true
        case .failed(_, let saved): (saved ?? 0) == 0
        default: false
        }
      // Resume and Try Again keep the yes given for this model and language.
      let accepted = facts.downloadPick == model && facts.downloadAnyway == facts.language
      if freshStart, !facts.knows(model), !accepted { return .ask(languageDialog(model, facts)) }
      return .download(
        model, anyway: accepted && !facts.knows(model) ? facts.language : nil)
    case .pause:
      return .pause(model)
    case .remove, .removeLeftovers:
      return .nothing
    }
  }

  /// "{M} does not know {Lang}": before Use or Download & use on a model that cannot write the
  /// file's language (`lk`). The second button keeps the file's model when it knows the
  /// language and is on this Mac, else offers the first model on this Mac that does, else
  /// Cancel.
  struct LanguageDialog: Equatable, Identifiable {
    let model: SpeechModelID
    let title: String
    let message: String
    let accept: String
    let acceptStep: Step
    let other: String
    let otherStep: Step

    var id: String { model.rawValue }
  }

  static func languageDialog(_ model: SpeechModelID, _ facts: Facts) -> LanguageDialog {
    let installed = facts.install(model) == .ready
    let lang = facts.languageName
    let keep: SpeechModelID? =
      facts.knows(facts.choice.model) && facts.isLive
      ? facts.choice.model
      : facts.rows.map(\.model).first { facts.install($0) == .ready && facts.knows($0) }
    let other: String
    let otherStep: Step
    if let keep, keep == facts.choice.model {
      other = SpeechModelPage.Copy.keep(facts.name(keep))
      otherStep = .nothing
    } else if let keep {
      other = SpeechModelPage.Copy.use(facts.name(keep))
      otherStep = .choose(keep)
    } else {
      other = SpeechModelPage.Copy.cancel
      otherStep = .nothing
    }
    return LanguageDialog(
      model: model,
      title: SpeechModelPage.Copy.doesNotKnowTitle(facts.name(model), lang),
      message: String(
        localized:
          "If people speak \(lang) in this file, the text will be wrong. The file's language changes to Automatic.",
        comment:
          "Transcribe a File, language warning box. %@ is a language name; Automatic is the in-app label."
      ),
      accept: installed ? SpeechModelPage.Copy.useAnyway : SpeechModelPage.Copy.downloadAnyway,
      acceptStep: installed ? .chooseWithAutomatic(model) : .download(model, anyway: facts.language),
      other: other, otherStep: otherStep)
  }

  // MARK: - Words

  /// "Only for this file. Dictation keeps Parakeet Ultra."
  static func onlyThisFile(dictation: String) -> String {
    String(
      localized: "Only for this file. Dictation keeps \(dictation).",
      comment:
        "Transcribe a File, Transcription step: line under the heading. %@ is the dictation model's name."
    )
  }

  /// "Dictation still uses Parakeet Ultra.", on Done after a file ran on another model.
  static func dictationStillUses(_ dictation: String) -> String {
    String(
      localized: "Dictation still uses \(dictation).",
      comment:
        "Transcribe a File, Done step: beside the buttons. %@ is the dictation model's name.")
  }

  /// "Language: Greek" or "Language: Automatic", under the model on Review.
  static func languageLine(_ choice: FileSpeechChoice) -> String {
    let name: String
    if let code = choice.languageCode {
      name = LanguageCatalog.entry(forLockedCode: code, spelling: choice.spelling).nameInSentence
    } else {
      name = automatic
    }
    return String(
      localized: "Language: \(name)",
      comment:
        "Transcribe a File, Review step: under the model in the processing path. %@ is a language name or Automatic."
    )
  }

  /// The language button's text: "Automatic" or the language's name.
  static func languageButtonText(_ choice: FileSpeechChoice) -> String {
    guard let code = choice.languageCode else { return automatic }
    return LanguageCatalog.entry(forLockedCode: code, spelling: choice.spelling).displayName
  }

  static var automatic: String {
    String(
      localized: "Automatic",
      comment: "Transcribe a File: the file's language when none is set; the in-app label.")
  }

  static var heading: String {
    String(
      localized: "Choose a speech model",
      comment: "Transcribe a File, Transcription step: heading.")
  }

  static var languageTitle: String {
    String(
      localized: "Language of this file",
      comment:
        "Transcribe a File, Transcription step: row name; also the language list title.")
  }

  static var languageShortLine: String {
    String(
      localized: "The main language that people speak.",
      comment: "Transcribe a File, Transcription step: short line under Language of this file.")
  }

  static var languageHelp: String {
    String(
      localized: "Leave it on Automatic if you do not know. Dictation keeps its own language.",
      comment:
        "Transcribe a File, Transcription step: help for Language of this file. Automatic is the in-app label."
    )
  }

  static var noLanguageSet: String {
    String(
      localized: "No language is set.",
      comment: "Transcribe a File, language list: the line under Automatic.")
  }
}
