import EnviousWisprCore
import Foundation
import Observation
import SwiftUI

/// Speech pick/Compare's facts and choice rules (#4528 D2, plan M76; #5414 four models). Every
/// fact comes from an existing owner: the flow's recommendation, `LanguageLockOptions` for
/// language support and `SpeechModelTable` for names, strengths, sizes, wait times and the
/// columns every model list shares.
enum SetupSpeech {
  /// The models Setup offers, in list order.
  static var models: [SpeechModelID] { SpeechModelTable.rows().map(\.model) }

  /// Whether `model` can dictate `language` (nil or Auto: every model can).
  static func supports(_ model: SpeechModelID, _ language: LanguageMode?) -> Bool {
    guard case .locked(let code)? = language else { return true }
    return LanguageLockOptions.knows(model, SpeechModelTable.baseCode(code))
  }

  /// The model the screen shows and "Use <model>" commits: the pending pick, else a compatible
  /// committed pick, else the recommendation, else the first model in list order; never a model
  /// the language rules out or `allowed` refuses (full-disk mode: one that does not fit).
  static func displayed(
    draft: SpeechModelID?, committed: SpeechModelID?, recommended: SpeechModelID,
    language: LanguageMode?, models: [SpeechModelID],
    allowed: (SpeechModelID) -> Bool = { _ in true }
  ) -> SpeechModelID {
    func usable(_ m: SpeechModelID) -> Bool {
      models.contains(m) && supports(m, language) && allowed(m)
    }
    for candidate in [draft, committed, recommended] {
      if let candidate, usable(candidate) { return candidate }
    }
    return models.first(where: usable) ?? .whisper
  }

  /// The model name a person sees: the Parakeet model this Mac presents, or the model's name.
  static func name(_ model: SpeechModelID, parakeetModel: String) -> String {
    model == .parakeet ? parakeetModel : model.displayName
  }

  /// The model's row in the shared table, with this Mac's Parakeet model.
  static func row(_ model: SpeechModelID, parakeetModel: String) -> SpeechModelTable.Row {
    SpeechModelTable.rows(parakeetModel: parakeetModel).first { $0.model == model }
      ?? SpeechModelTable.row(for: model)
  }

  /// The download size for the model the card names (manifest-pinned in the table).
  static func downloadBytes(_ model: SpeechModelID, parakeetModel: String) -> Int64 {
    row(model, parakeetModel: parakeetModel).downloadBytes
  }

  /// "632 MB", "1.4 GB".
  static func sizeText(_ model: SpeechModelID, parakeetModel: String) -> String {
    SpeechModelTable.sizeText(bytes: downloadBytes(model, parakeetModel: parakeetModel))
  }

  /// The wait column for the language chosen in Setup: with a set language, or on Automatic
  /// (also before a pick), where Whisper first works out the language.
  static func waitColumn(_ language: LanguageMode?) -> SpeechModelTable.TimeColumn {
    guard case .locked? = language else { return .wait(languageSet: false) }
    return .wait(languageSet: true)
  }

  /// The chosen language's name in the interface language, for a sentence, or nil under Auto or before a pick.
  static func languageName(_ language: LanguageMode?) -> String? {
    guard case .locked(let code)? = language else { return nil }
    return LanguageCatalog.entry(for: code).nameInSentence
  }

  /// #5508: Cohere's counted language limit for the Compare panel, or nil. Shown only while the
  /// language is Automatic (or not yet chosen) and a Cohere model is one of the rows.
  static func coverageSentence(language: LanguageMode?, rows: [CompareRow]) -> String? {
    guard languageName(language) == nil else { return nil }
    return rows.lazy.compactMap {
      DictationLanguageModels.automaticCoverageSentence(for: $0.model)
    }.first
  }

  // MARK: Compare rows

  /// Why a Compare row is not offered, or its warning when it is.
  enum RowNote: Equatable {
    /// The model cannot transcribe the chosen language (row disabled).
    case doesNotKnow(languageName: String)
    /// Full-disk mode: this model does not fit the free space either (row disabled).
    case notEnoughSpace
    /// Cohere Large where Small is suggested instead (`CohereSizeAdvice`; row still choosable).
    case slowOnThisMac
  }

  struct CompareRow: Equatable, Identifiable {
    let model: SpeechModelID
    let enabled: Bool
    let recommended: Bool
    /// Shown under the name instead of the strength; never on the recommended row.
    let note: RowNote?
    /// The values under `compareColumns`; empty for a disabled row.
    let cells: [SpeechModelTable.Column: SpeechModelTable.Cell]

    var id: SpeechModelID { model }
  }

  /// Compare's columns: the model table's, in its order and words, without Size. The 460-point
  /// window leaves the names too little room for three columns in German and Spanish
  /// (`SetupSpeechScreenLayoutTests`); the pick card above names the size instead.
  static let compareColumns: [SpeechModelTable.Column] = [.time, .languages]

  /// Compare's rows in list order. Values and the best marks count only the enabled rows.
  static func compareRows(
    models: [SpeechModelID], recommended: SpeechModelID, language: LanguageMode?,
    parakeetModel: String, suggestsSmall: Bool, fits: ((SpeechModelID) -> Bool)?
  ) -> [CompareRow] {
    let notes: [SpeechModelID: RowNote?] = Dictionary(
      uniqueKeysWithValues: models.map { model in
        let note: RowNote? =
          if !supports(model, language) {
            .doesNotKnow(languageName: languageName(language) ?? "")
          } else if let fits, !fits(model) {
            .notEnoughSpace
          } else if model == .cohereLarge, suggestsSmall {
            .slowOnThisMac
          } else {
            nil
          }
        return (model, note)
      })
    func enabled(_ model: SpeechModelID) -> Bool {
      switch notes[model] ?? nil {
      case .doesNotKnow?, .notEnoughSpace?: false
      case .slowOnThisMac?, nil: true
      }
    }
    let enabledRows = models.filter(enabled).map { row($0, parakeetModel: parakeetModel) }
    let cells = SpeechModelTable.cells(
      enabledRows, time: waitColumn(language), timed: Set(enabledRows.map(\.model)))
    return models.map { model in
      let isEnabled = enabled(model)
      let isRecommended = isEnabled && model == recommended
      return CompareRow(
        model: model, enabled: isEnabled, recommended: isRecommended,
        note: isRecommended ? nil : (notes[model] ?? nil),
        cells: isEnabled ? cells[model] ?? [:] : [:])
    }
  }

  /// Whisper's cycling greeting (mockup `worldGreets`): the language's own hello first, then a
  /// fixed tour of languages, each once.
  static func worldGreetings(for language: LanguageMode?) -> [SetupLanguage.Greeting] {
    var codes: [String] = []
    if case .locked(let code)? = language { codes.append(code) }
    codes += ["en", "ja", "hi", "es", "ar", "ko", "fr"].filter { !codes.contains($0) }
    return codes.compactMap(SetupLanguage.greeting(for:))
  }

  /// Seconds each world greeting stays (mockup `startModelTicker`).
  static let worldGreetingSeconds: Double = 1.4
}

/// Whisper's greeting tour on the speech screens: which greeting shows, advanced every
/// `interval` while the task runs. The screen restarts `run` whenever the model or Reduce Motion
/// changes (its task id), so turning Reduce Motion on stops the tour and turning it off restarts it
/// on the same mounted screen.
@MainActor
@Observable
final class SetupGreetingTour {
  private(set) var index = 0
  @ObservationIgnored let interval: Duration

  init(interval: Duration = .seconds(SetupSpeech.worldGreetingSeconds)) {
    self.interval = interval
  }

  /// Shows the first greeting, then (Whisper, motion allowed) advances until cancelled.
  func run(model: SpeechModelID, reduceMotion: Bool) async {
    index = 0
    switch model {
    case .whisper: break
    case .parakeet, .cohereLarge, .cohereSmall: return
    }
    guard !reduceMotion else { return }
    while !Task.isCancelled {
      try? await Task.sleep(for: interval)
      guard !Task.isCancelled else { return }
      index += 1  // mockup: the text swaps in place; only the bubble's first appearance fades
    }
  }
}
