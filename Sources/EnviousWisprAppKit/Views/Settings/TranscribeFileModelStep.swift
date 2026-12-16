import EnviousWisprCore
import Foundation

/// #5414: what the Transcription step of Transcribe a File shows and what each press does, as
/// values: the speech model and language for THIS file only. Approved screens:
/// `other/final/app.js` (`filePage` step 2, `mrow`, `nums`, `tcell`, `wantMsg`, the `lk` box).
///
/// Nothing here reads or writes a setting: the view hands in the facts and acts on the step.
enum TranscribeFileModelStep {
  typealias Install = SpeechModelChoice.Install

  struct Facts {
    /// The models this Mac offers, in list order.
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
    /// This Mac's memory, for "May slow down this Mac" under Cohere Large.
    var memoryGiB: Double = 16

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

    /// Continue is on: the file's model is on this Mac and knows the file's language.
    var canContinue: Bool { isLive && knows(choice.model) }
  }

  // MARK: - The list

  /// The rows. The file's model shows "Selected" when it is on this Mac (the list's in-use
  /// state); a model that does not know the file's language shows so and no numbers.
  static func items(_ facts: Facts) -> [SpeechModelChoice.Item] {
    let knowing = facts.rows.filter { facts.knows($0.model) }
    let numbers = SpeechModelTable.numbers(language: numbersLanguage(facts), rows: knowing)
    let times = fileTimes(facts, rows: knowing)
    return facts.rows.map { row in
      var install = facts.install(row.model)
      if row.model == facts.choice.model, install == .ready { install = .inUse }
      var warning: SpeechModelChoice.Warning?
      if !facts.knows(row.model) {
        warning = .doesNotKnow(languageName: facts.languageName)
      } else if row.model == .cohereLarge, facts.memoryGiB <= 8 {
        warning = .slowOnThisMac
      }
      var item = SpeechModelChoice.Item(row: row, install: install, warning: warning)
      if facts.knows(row.model), let base = numbers[row.model], let time = times[row.model] {
        item.numbers = SpeechModelTable.Numbers(
          accuracy: base.accuracy, waitSeconds: time.seconds,
          isBestAccuracy: base.isBestAccuracy, isBestWait: time.isBest,
          waitDisplay: fileTimeText(seconds: time.seconds))
      }
      return item
    }
  }

  /// The language the accuracy column is for: the file's, or on Automatic the Mac's language.
  static func numbersLanguage(_ facts: Facts) -> String {
    SpeechModelTable.numbersLanguage(
      locked: facts.language, macLanguage: SpeechModelTable.macLanguage)
  }

  /// Each knowing model's speech-to-text time for this file, and the shortest one marked when
  /// at least two rows have a time (a tie goes to the first in list order).
  private static func fileTimes(_ facts: Facts, rows: [SpeechModelTable.Row])
    -> [SpeechModelID: (seconds: Double, isBest: Bool)]
  {
    let seconds = rows.map {
      (
        $0.model,
        FileImportCoordinator.transcriptionSeconds(
          audioSeconds: facts.audioSeconds, model: $0.model)
      )
    }
    let shortest = seconds.map(\.1).min()
    let best = seconds.count > 1 ? seconds.first { $0.1 == shortest }?.0 : nil
    var result: [SpeechModelID: (seconds: Double, isBest: Bool)] = [:]
    for (model, value) in seconds { result[model] = (value, model == best) }
    return result
  }

  /// The Time cell: whole seconds under 50 seconds ("31 s", never 0), else whole minutes ("4 min").
  static func fileTimeText(seconds: Double) -> String {
    guard seconds >= 50 else { return EngineChoicePresentation.seconds(max(1, seconds.rounded())) }
    let minutes = Int((seconds / 60).rounded())
    return String(
      localized: "\(minutes) min",
      comment: "Speech model list in Transcribe a File: a time in minutes.")
  }

  // MARK: - The line beside Continue

  struct Footer: Equatable {
    let text: String
    let isWarning: Bool
  }

  static func footer(_ facts: Facts) -> Footer {
    if !facts.isLive {
      return Footer(
        text: String(
          localized: "Choose a model to continue.",
          comment:
            "Transcribe a File, Transcription step: beside Continue when no model is ready."),
        isWarning: true)
    }
    let model = facts.name(facts.choice.model)
    if !facts.knows(facts.choice.model) {
      return Footer(
        text: String(
          localized: "\(model) does not know \(facts.languageName). Choose another model.",
          comment:
            "Transcribe a File, Transcription step: beside Continue. 1: model name, 2: language name."
        ), isWarning: true)
    }
    if let pick = facts.downloadPick, pick != facts.choice.model {
      let name = facts.name(pick)
      let continueUses = String(
        localized: "Continue uses \(model).",
        comment:
          "Transcribe a File, Transcription step: while another model downloads, Continue still uses this one. %@ is a model name; Continue is the button."
      )
      let first: String? =
        switch facts.install(pick) {
        case .downloading(let percent): SpeechModelPage.Copy.isDownloading(name, percent)
        case .paused(let percent): SpeechModelPage.Copy.isPausedAt(name, percent)
        case .failed: SpeechModelPage.Copy.didNotDownload(name)
        case .ready, .inUse, .notDownloaded: nil
        }
      if let first { return Footer(text: "\(first) \(continueUses)", isWarning: false) }
    }
    return Footer(
      text: String(
        localized: "All models run on this Mac.",
        comment: "Transcribe a File, Transcription step: beside Continue."),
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
    case .remove:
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
      other = String(
        localized: "Use \(facts.name(keep))",
        comment: "Speech model list: switches to the named model. %@ is a model name.")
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
      accept: installed
        ? String(
          localized: "Use anyway",
          comment:
            "Transcribe a File and EnviousMeet, language warning box: uses the model already on this Mac although it cannot transcribe the language."
        )
        : SpeechModelPage.Copy.downloadAnyway,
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
