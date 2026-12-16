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

  private static let all = SetupSpeech.models(cohereOffered: true)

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
    // A model this Mac does not offer is never shown (macOS 14).
    #expect(
      SetupSpeech.displayed(
        draft: .cohereSmall, committed: nil, recommended: .parakeet, language: nil,
        models: SetupSpeech.models(cohereOffered: false)) == .parakeet)
    // Full-disk mode: the recommendation does not fit, so the first model that fits shows.
    #expect(
      SetupSpeech.displayed(
        draft: nil, committed: .parakeet, recommended: .parakeet, language: .locked("de"),
        models: Self.all, allowed: { $0 == .cohereSmall }) == .cohereSmall)
  }

  @Test("Compare lists all four models where Cohere is offered and only Parakeet and Whisper where it is not")
  func compareListsOfferedModels() {
    #expect(Self.all == [.parakeet, .cohereLarge, .cohereSmall, .whisper])
    #expect(SetupSpeech.models(cohereOffered: false) == [.parakeet, .whisper])
  }

  private static func rows(
    language: LanguageMode?, recommended: SpeechModelID = .parakeet, memoryGiB: Int = 16,
    fits: ((SpeechModelID) -> Bool)? = nil
  ) -> [SetupSpeech.CompareRow] {
    let numbersLanguage = SetupSpeech.numbersLanguage(language, macLanguage: "en")
    return SetupSpeech.compareRows(
      models: all, recommended: recommended, language: language,
      numbersLanguage: numbersLanguage, parakeetModel: ParakeetModel.ultra.displayName,
      memoryGiB: memoryGiB, fits: fits)
  }

  @Test("Compare: a model that does not know the language is greyed out with no numbers")
  func compareLanguageRules() {
    let hindi = Self.rows(language: .locked("hi"), recommended: .whisper)
    let byModel = Dictionary(uniqueKeysWithValues: hindi.map { ($0.model, $0) })
    for model: SpeechModelID in [.cohereLarge, .cohereSmall] {
      #expect(byModel[model]?.enabled == false && byModel[model]?.numbers == nil)
      if case .doesNotKnow? = byModel[model]?.note {} else { Issue.record("no Does not know note") }
    }
    #expect(byModel[.whisper]?.enabled == true && byModel[.whisper]?.recommended == true)
    #expect(byModel[.whisper]?.note == nil, "the recommended row carried a warning")
  }

  @Test("Cohere Large warns below 16 GB of memory and stays choosable")
  func largeSlowWarning() {
    let small = Self.rows(language: .locked("en"), memoryGiB: 8)
    let large = small.first { $0.model == .cohereLarge }
    #expect(large?.note == .maySlowDown && large?.enabled == true && large?.numbers != nil)
    let roomy = Self.rows(language: .locked("en"), memoryGiB: 16)
    #expect(roomy.first { $0.model == .cohereLarge }?.note == nil)
    #expect(small.filter { $0.note == .maySlowDown }.map(\.model) == [.cohereLarge])
  }

  @Test("full-disk Compare: only the models that fit stay choosable, and best marks count only them")
  func compareForSpace() {
    let rows = Self.rows(language: .locked("en"), fits: { $0 == .cohereSmall || $0 == .parakeet })
    let byModel = Dictionary(uniqueKeysWithValues: rows.map { ($0.model, $0) })
    #expect(byModel[.cohereLarge]?.note == .notEnoughSpace && byModel[.cohereLarge]?.enabled == false)
    #expect(byModel[.whisper]?.note == .notEnoughSpace && byModel[.whisper]?.numbers == nil)
    #expect(byModel[.cohereSmall]?.enabled == true && byModel[.parakeet]?.enabled == true)
    let bestAccuracy = rows.filter { $0.numbers?.isBestAccuracy == true }.map(\.model)
    #expect(bestAccuracy.allSatisfy { $0 == .cohereSmall || $0 == .parakeet })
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
}
