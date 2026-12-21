import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit

/// #4528 D2 (plan M76): which speech engine Setup shows and commits, and the facts it shows.
///
/// **Product Outcome.** When this fails, a Japanese speaker is offered Parakeet, the button says
/// one engine and installs another, the card names one Parakeet model with the other's size,
/// or a comparison click becomes a choice.
@Suite(.tags(.productOutcome))
struct SetupSpeechTests {
  @Test("language support comes from the lock options: Japanese rules Parakeet out, German and Auto do not")
  func support() {
    #expect(!SetupSpeech.supports(.parakeet, .locked("ja")))
    #expect(SetupSpeech.supports(.whisper, .locked("ja")))
    #expect(SetupSpeech.supports(.parakeet, .locked("de")))
    #expect(SetupSpeech.supports(.parakeet, .auto) && SetupSpeech.supports(.parakeet, nil))
  }

  private static let all = SetupSpeech.models

  @Test("the shown model: a compatible pending pick, then a compatible committed pick, then the advice")
  func displayedPrecedence() {
    #expect(
      SetupSpeech.displayed(
        draft: .whisper, committed: .parakeet, recommended: .parakeet, language: .locked("de"),
        models: Self.all) == .whisper)
    #expect(
      SetupSpeech.displayed(
        draft: nil, committed: .cohereSmall, recommended: .parakeet, language: .locked("de"),
        models: Self.all) == .cohereSmall)
    #expect(
      SetupSpeech.displayed(
        draft: nil, committed: nil, recommended: .cohereLarge, language: nil, models: Self.all)
        == .cohereLarge)
    // An incompatible pending or committed pick is never shown, so it can never be committed.
    #expect(
      SetupSpeech.displayed(
        draft: .parakeet, committed: .parakeet, recommended: .whisper, language: .locked("ja"),
        models: Self.all) == .whisper)
    // Cohere does not know Hindi.
    #expect(
      SetupSpeech.displayed(
        draft: .cohereLarge, committed: nil, recommended: .whisper, language: .locked("hi"),
        models: Self.all) == .whisper)
    // Full-disk mode: the recommendation does not fit, so the first model that fits shows.
    #expect(
      SetupSpeech.displayed(
        draft: nil, committed: .parakeet, recommended: .parakeet, language: .locked("de"),
        models: Self.all, allowed: { $0 == .cohereSmall }) == .cohereSmall)
  }

  @Test("Compare lists all four models")
  func compareListsOfferedModels() {
    #expect(Self.all == [.parakeet, .cohereLarge, .cohereSmall, .whisper])
  }

  private static func rows(
    language: LanguageMode?, recommended: SpeechModelID = .parakeet, suggestsSmall: Bool = false,
    fits: ((SpeechModelID) -> Bool)? = nil
  ) -> [SetupSpeech.CompareRow] {
    SetupSpeech.compareRows(
      models: all, recommended: recommended, language: language,
      parakeetModel: ParakeetModel.ultra.displayName, suggestsSmall: suggestsSmall, fits: fits)
  }

  /// Founder 2026-12-17: Compare shows the model table's columns, words and order, without
  /// Accuracy and, in the 460-point window, without Size.
  @Test("Compare: the table's Wait time and Languages, with the table's values and best marks")
  func compareColumns() {
    #expect(SetupSpeech.compareColumns == [.time, .languages])
    let rows = Self.rows(language: .locked("en"))
    func column(_ column: SpeechModelTable.Column) -> [String] {
      rows.map { row in
        guard let cell = row.cells[column] else { return "-" }
        return cell.isBest ? "*" + cell.text : cell.text
      }
    }
    #expect(column(.time) == ["*0.2 s", "0.5 s", "0.3 s", "1.1 s"])
    // Automatic (and before a language is picked): Whisper's wait includes working out the
    // language.
    for language in [LanguageMode.auto, nil] {
      #expect(
        Self.rows(language: language).map { $0.cells[.time]?.text } == [
          "0.2 s", "0.5 s", "0.3 s", "2.7 s",
        ])
    }
    #expect(SetupSpeech.waitColumn(.locked("en")) == .wait(languageSet: true))
    #expect(SetupSpeech.waitColumn(.auto) == .wait(languageSet: false))
    #expect(SetupSpeech.waitColumn(nil) == .wait(languageSet: false))
    #expect(column(.languages) == ["25", "14", "14", "*99+"])
    #expect(
      SetupSpeech.compareColumns.map { String(localized: SpeechModelTable.heading($0, time: .wait(languageSet: true))) }
        == ["Wait time", "Languages"])
  }

  @Test("Compare: a model that does not know the language is greyed out with no values")
  func compareLanguageRules() {
    let hindi = Self.rows(language: .locked("hi"), recommended: .whisper)
    let byModel = Dictionary(uniqueKeysWithValues: hindi.map { ($0.model, $0) })
    for model: SpeechModelID in [.cohereLarge, .cohereSmall] {
      #expect(byModel[model]?.enabled == false && byModel[model]?.cells.isEmpty == true)
      if case .doesNotKnow? = byModel[model]?.note {} else { Issue.record("no Does not know note") }
    }
    #expect(byModel[.whisper]?.enabled == true && byModel[.whisper]?.recommended == true)
    #expect(byModel[.whisper]?.note == nil, "the recommended row carried a warning")
  }

  @Test("Cohere Large says Slower on this Mac where Small is suggested, and stays choosable")
  func largeSlowWarning() {
    let small = Self.rows(language: .locked("en"), suggestsSmall: true)
    let large = small.first { $0.model == .cohereLarge }
    #expect(
      large?.note == .slowOnThisMac && large?.enabled == true && large?.cells.isEmpty == false)
    let roomy = Self.rows(language: .locked("en"), suggestsSmall: false)
    #expect(roomy.first { $0.model == .cohereLarge }?.note == nil)
    #expect(small.filter { $0.note == .slowOnThisMac }.map(\.model) == [.cohereLarge])
  }

  @Test("full-disk Compare: only the models that fit stay choosable, and best marks count only them")
  func compareForSpace() {
    let rows = Self.rows(language: .locked("en"), fits: { $0 == .cohereSmall || $0 == .parakeet })
    let byModel = Dictionary(uniqueKeysWithValues: rows.map { ($0.model, $0) })
    #expect(byModel[.cohereLarge]?.note == .notEnoughSpace && byModel[.cohereLarge]?.enabled == false)
    #expect(byModel[.whisper]?.note == .notEnoughSpace && byModel[.whisper]?.cells.isEmpty == true)
    #expect(byModel[.cohereSmall]?.enabled == true && byModel[.parakeet]?.enabled == true)
    // Of the two that fit, Parakeet has the most languages; Whisper's 99+ does not count.
    let bestLanguages = rows.filter { $0.cells[.languages]?.isBest == true }.map(\.model)
    #expect(bestLanguages == [.parakeet])
    let bestWait = rows.filter { $0.cells[.time]?.isBest == true }.map(\.model)
    #expect(bestWait == [.parakeet])
  }

  @Test("the card's size belongs to the model it names")
  func sizesFollowTheNamedModel() {
    let v3 = ParakeetModel.v3.displayName
    let ultra = ParakeetModel.ultra.displayName
    #expect(SetupSpeech.downloadBytes(.parakeet, parakeetModel: v3) == ParakeetModel.v3ShippedBytes)
    #expect(
      SetupSpeech.downloadBytes(.parakeet, parakeetModel: ultra)
        == EngineChoicePresentation.parakeetUltraDownloadBytes)
    #expect(
      SetupSpeech.downloadBytes(.whisper, parakeetModel: v3)
        == EngineChoicePresentation.whisperDownloadBytes)
    #expect(SetupSpeech.name(.parakeet, parakeetModel: v3) == v3)
  }

  @Test("Whisper greets in the chosen language first, then the tour, without repeats")
  func worldGreetings() {
    let german = SetupSpeech.worldGreetings(for: .locked("de")).map(\.text)
    #expect(german.first == "Hallo!" && german.count == 8)
    let english = SetupSpeech.worldGreetings(for: .locked("en")).map(\.text)
    #expect(english.first == "Hello!" && english.count == 7)
  }

  @Test("Reduce Motion stops Whisper's greeting tour and turning it off restarts it on the same screen")
  @MainActor
  func greetingTourFollowsReduceMotion() async {
    let tour = SetupGreetingTour(interval: .milliseconds(20))
    // Motion on: the tour advances.
    let moving = Task { await tour.run(model: .whisper, reduceMotion: false) }
    #expect(await waitUntil { tour.index >= 2 }, "the tour never advanced with motion allowed")
    // Reduce Motion turned on: the screen's task restarts with the new key; the tour stops.
    moving.cancel()
    await tour.run(model: .whisper, reduceMotion: true)
    // `run` returned at once and nothing else drives the tour, so it stays on the first greeting.
    #expect(tour.index == 0, "the tour kept moving under Reduce Motion")
    // Turned off again: it starts over and advances.
    let again = Task { await tour.run(model: .whisper, reduceMotion: false) }
    #expect(await waitUntil { tour.index >= 1 }, "the tour did not restart when motion came back")
    again.cancel()
    // Parakeet never tours.
    await tour.run(model: .parakeet, reduceMotion: false)
    #expect(tour.index == 0)
  }

  @Test("#5508: Compare says Cohere's limit only on Automatic or before a language is chosen")
  func compareCoverageSentence() {
    let all = Self.rows(language: nil)
    let sentence = "Cohere supports 14 languages. Others may be transcribed incorrectly."
    #expect(SetupSpeech.coverageSentence(language: nil, rows: all) == sentence)
    #expect(SetupSpeech.coverageSentence(language: .auto, rows: all) == sentence)
    #expect(SetupSpeech.coverageSentence(language: .locked("de"), rows: all) == nil)
    let noCohere = all.filter { $0.model == .parakeet || $0.model == .whisper }
    #expect(SetupSpeech.coverageSentence(language: .auto, rows: noCohere) == nil)
  }
}
