import EnviousWisprASR
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: the dictation language window for the model in use, its "needs another model" box and
/// the Language row. When this fails, the user sees the window offer a language the model in use
/// cannot transcribe as if it worked, a language that needs another model locked silently, a box
/// that names a model that does not know the language or says "on this Mac" about one that is
/// not, or a Language row that promises a language the model ignores.
@MainActor
@Suite("Dictation language window by model (#5414)", .tags(.productOutcome))
struct DictationLanguageChoiceTests {

  final class Record {
    var picked: [String?] = []
    var asked: [String] = []
  }

  static let allOffered: [SpeechModelID] = [.parakeet, .cohereLarge, .cohereSmall, .whisper]

  func models(
    _ inUse: SpeechModelID, installed: Set<SpeechModelID> = [],
    offered: [SpeechModelID] = allOffered
  ) -> DictationLanguageModels {
    DictationLanguageModels(inUse: inUse, installed: installed, offered: offered)
  }

  func window(
    _ inUse: SpeechModelID, mode: LanguageMode = .auto, query: String = "",
    offered: [SpeechModelID] = allOffered, recents: [LanguageCatalog.Entry] = [],
    record: Record = Record()
  ) -> LanguagePickerContent {
    LanguagePickerContent.dictation(
      models: models(inUse, offered: offered), mode: mode, stored: .american, query: query,
      recents: recents,
      select: { record.picked.append($0?.code) },
      askAnotherModel: { record.asked.append($0.code) })
  }

  func needsRows(_ content: LanguagePickerContent) -> [LanguagePickerRow] {
    content.extraSections.first { $0.id == "needsAnotherModel" }?.rows ?? []
  }

  // MARK: - Sections

  @Test("Whisper lists every language under ALL LANGUAGES and needs no other model")
  func whisperSections() {
    let content = window(.whisper)
    #expect(content.heading == "ALL LANGUAGES")
    #expect(content.rows.count == LanguageCatalog.pickerEntries.count)
    #expect(needsRows(content).isEmpty)
  }

  @Test(
    "Cohere lists its 14 languages under WORKS WITH and puts Hindi under NEEDS ANOTHER MODEL",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/4448", "Find Hindi while using Parakeet"))
  func cohereSections() throws {
    let record = Record()
    let content = window(.cohereSmall, record: record)
    #expect(content.heading == "WORKS WITH COHERE SMALL")
    #expect(Set(content.rows.map(\.code)) == CohereLanguages.codes)
    #expect(content.rows.map(\.id).contains("en-gb"), "English (UK) is offered where English is")
    let hindi = try #require(needsRows(content).first { $0.id == "hi" })
    #expect(!content.rows.contains { $0.id == "hi" })
    #expect(hindi.isSelected == false)
    hindi.action()
    #expect(record.asked == ["hi"], "a NEEDS ANOTHER MODEL row opens the box")
    #expect(record.picked.isEmpty, "and never locks a language the model in use does not know")
    // Every language is in exactly one of the two lists.
    let listed = content.rows.map(\.id) + needsRows(content).map(\.id)
    #expect(listed.count == Set(listed).count)
    #expect(Set(listed) == Set(LanguageCatalog.pickerEntries.map(\.code)))
  }

  @Test("a stored Hindi lock on Cohere is marked under NEEDS ANOTHER MODEL; its row still only asks")
  func storedLockMarkedInNeeds() throws {
    let record = Record()
    let content = window(.cohereLarge, mode: .locked("hi"), record: record)
    let hindi = try #require(needsRows(content).first { $0.id == "hi" })
    #expect(hindi.isSelected)
    #expect(content.autoRow?.isSelected == false)
    hindi.action()
    #expect(record.picked.isEmpty)
    #expect(record.asked == ["hi"])
  }

  @Test("Parakeet keeps Greek under WORKS WITH and puts Japanese under NEEDS ANOTHER MODEL")
  func parakeetSections() {
    let content = window(.parakeet)
    #expect(content.heading == "WORKS WITH PARAKEET")
    #expect(content.rows.contains { $0.id == "el" })
    #expect(needsRows(content).contains { $0.id == "ja" })
    #expect(!content.rows.contains { $0.id == "ja" })
  }

  @Test("a language no other offered model knows is not listed at all")
  func unknownToEveryOfferedModel() {
    let content = window(.cohereSmall, offered: [.cohereSmall, .cohereLarge])
    #expect(needsRows(content).isEmpty)
    #expect(!content.rows.contains { $0.id == "hi" })
  }

  @Test("search by code finds el; a search matching nothing says so under ALL LANGUAGES")
  func search() {
    let greek = window(.cohereLarge, query: "el")
    #expect(greek.rows.contains { $0.id == "el" })
    let none = window(.cohereLarge, query: "zzzz")
    #expect(none.rows.isEmpty)
    #expect(needsRows(none).isEmpty)
    #expect(none.heading == "ALL LANGUAGES")
    #expect(none.emptySearchText == "No language matches your search.")
  }

  @Test("Automatic is always offered, selected on Auto, and reports nil")
  func automaticFirst() throws {
    for model in Self.allOffered {
      let record = Record()
      let content = window(model, record: record)
      let auto = try #require(content.autoRow)
      #expect(auto.isSelected)
      auto.action()
      #expect(record.picked == [nil])
      #expect(try #require(window(model, mode: .locked("en")).autoRow).isSelected == false)
    }
  }

  @Test("Recent shows only languages the model in use knows")
  func recentsKnownOnly() {
    let recents = ["ja", "hi", "de"].map { LanguageCatalog.entry(for: $0) }
    #expect(window(.cohereSmall, recents: recents).recents.map(\.id) == ["ja", "de"])
    #expect(window(.parakeet, recents: recents).recents.map(\.id) == ["de"])
  }

  // MARK: - Needs another model box

  @Test("no other model on this Mac: the box names every model that knows it and offers See models")
  func promptNoneInstalled() throws {
    let japanese = LanguageCatalog.entry(for: "ja")
    let prompt = try #require(
      LanguageNeedsModelPrompt.make(language: japanese, models: models(.parakeet)))
    #expect(prompt.modelsThatKnow == [.cohereLarge, .cohereSmall, .whisper])
    #expect(prompt.title == "Japanese needs another model")
    #expect(
      prompt.message
        == "Parakeet does not know Japanese. Cohere Large, Cohere Small, and Whisper do.")
    #expect(prompt.primary == .seeModels)
    #expect(prompt.primaryTitle == "See models")
  }

  @Test("one model knows it and is not downloaded: 'does.', See models")
  func promptOneNotInstalled() throws {
    let hindi = LanguageCatalog.entry(for: "hi")
    let prompt = try #require(
      LanguageNeedsModelPrompt.make(language: hindi, models: models(.cohereLarge)))
    #expect(prompt.modelsThatKnow == [.whisper], "Parakeet and Cohere Small do not know Hindi")
    #expect(prompt.message == "Cohere Large does not know Hindi. Whisper does.")
    #expect(prompt.primary == .seeModels)
  }

  @Test("a model that knows it is on this Mac: 'on this Mac' and Use, first in list order")
  func promptInstalled() throws {
    let japanese = LanguageCatalog.entry(for: "ja")
    let prompt = try #require(
      LanguageNeedsModelPrompt.make(
        language: japanese,
        models: models(.parakeet, installed: [.parakeet, .whisper, .cohereSmall])))
    #expect(
      prompt.message == "Parakeet does not know Japanese. Cohere Small does, and it is on this Mac."
    )
    #expect(prompt.primary == .use(.cohereSmall))
    #expect(prompt.primaryTitle == "Use Cohere Small")
  }

  @Test("'on this Mac' is never said about an installed model that does not know the language")
  func promptInstalledButNotKnowing() throws {
    let hindi = LanguageCatalog.entry(for: "hi")
    let prompt = try #require(
      LanguageNeedsModelPrompt.make(
        language: hindi,
        models: models(.cohereSmall, installed: [.cohereSmall, .cohereLarge, .parakeet])))
    #expect(prompt.primary == .seeModels)
    #expect(!prompt.message.contains("on this Mac"))
  }

  @Test("the box names only the models the page lists")
  func promptOfferedOnly() throws {
    let japanese = LanguageCatalog.entry(for: "ja")
    let prompt = try #require(
      LanguageNeedsModelPrompt.make(
        language: japanese, models: models(.parakeet, offered: [.parakeet, .whisper])))
    #expect(prompt.modelsThatKnow == [.whisper])
    #expect(prompt.message == "Parakeet does not know Japanese. Whisper does.")
  }

  @Test("the page's model names are used in every sentence")
  func promptUsesPageNames() throws {
    let japanese = LanguageCatalog.entry(for: "ja")
    let named = DictationLanguageModels(
      inUse: .parakeet, installed: [.whisper], offered: Self.allOffered,
      name: { $0 == .parakeet ? "Parakeet Ultra" : $0.displayName })
    let prompt = try #require(LanguageNeedsModelPrompt.make(language: japanese, models: named))
    #expect(prompt.message.hasPrefix("Parakeet Ultra does not know Japanese."))
  }

  // MARK: - Language row

  @Test("the Language row on Automatic, with a known lock, and with a lock the model ignores")
  func languageRow() {
    let auto = DictationLanguageRow.make(
      mode: .auto, stored: .american, models: models(.cohereSmall))
    #expect(auto.title == "Spoken language")
    #expect(
      auto.shortLine == "Cohere supports 14 languages. Check yours here.",
      "#5508: Cohere sends no language hint on Automatic, so the line must not promise detection")
    #expect(auto.menuValue == "Automatic")
    #expect(
      auto.help
        == "Cohere Small knows 14 languages. If your language isn't supported, choose another speech model."
    )
    #expect(auto.resetSuggestionsTitle == "Reset suggestions")

    let german = DictationLanguageRow.make(
      mode: .locked("de"), stored: .american, models: models(.parakeet))
    #expect(german.shortLine == "Dictation and preview use this language.")
    #expect(german.menuValue == "German")

    let japanese = DictationLanguageRow.make(
      mode: .locked("ja"), stored: .american, models: models(.parakeet))
    #expect(japanese.shortLine == nil, "the model in use does not know Japanese")
    #expect(japanese.menuValue == "Japanese", "the stored lock is still named, never replaced")

    let british = DictationLanguageRow.make(
      mode: .locked("en"), stored: .british, models: models(.whisper))
    #expect(british.menuValue == "English (UK)")
    #expect(british.help.hasPrefix("Whisper knows 99+ languages."))
  }

  @Test("the help counts each model's languages from its lockable codes")
  func languageCounts() {
    let parakeetCount = ParakeetBackend.lockableLanguageCodes.count
    #expect(models(.parakeet).languageCount(of: .parakeet) == "\(parakeetCount) languages")
    #expect(models(.parakeet).languageCount(of: .cohereLarge) == "14 languages")
    #expect(models(.parakeet).languageCount(of: .whisper) == "99+ languages")
  }

  @Test("a language name inside a Spanish or French sentence starts with a small letter")
  func nameInSentence() {
    let uk = LanguageCatalog.Entry(
      code: "en-gb", nativeName: "English (UK)", verbatimEnglishName: "English (UK)",
      displayName: "Inglés (Reino Unido)")
    #expect(uk.nameInSentence(interface: "es") == "inglés (Reino Unido)")
    #expect(uk.nameInSentence(interface: "es-419") == "inglés (Reino Unido)")
    #expect(uk.nameInSentence(interface: "fr") == "inglés (Reino Unido)")
    #expect(uk.nameInSentence(interface: "de") == "Inglés (Reino Unido)")
    #expect(LanguageCatalog.entry(for: "hi").nameInSentence(interface: "en") == "Hindi")
  }

  // MARK: - Lock options by model

  @Test("knows reads each model's family codes: two Cohere sizes agree, Whisper knows all")
  func knowsByModel() {
    for code in LanguageCatalog.pickerEntries.map(\.lockCode) {
      #expect(
        LanguageLockOptions.knows(.cohereLarge, code)
          == LanguageLockOptions.knows(.cohereSmall, code))
      #expect(LanguageLockOptions.knows(.whisper, code))
      #expect(
        LanguageLockOptions.knows(.parakeet, code)
          == ParakeetBackend.lockableLanguageCodes.contains(code))
    }
    #expect(LanguageLockOptions.lockableCodes(forModel: .cohereSmall) == CohereLanguages.codes)
  }

  @Test("#5508: only the Cohere models owe an Automatic limit, and every other model keeps its line")
  func automaticCoverage() {
    for model in SpeechModelID.allCases {
      let expected: Int? = model.family == .cohere ? CohereLanguages.codes.count : nil
      #expect(DictationLanguageModels.automaticCoverage(for: model) == expected, "\(model)")
    }
    #expect(
      DictationLanguageModels.automaticCoverageSentence(for: .cohereLarge)
        == "Cohere supports 14 languages. Others may be transcribed incorrectly.")
    #expect(DictationLanguageModels.automaticCoverageSentence(for: .whisper) == nil)
    for model in [SpeechModelID.parakeet, .whisper] {
      let line = DictationLanguageRow.make(mode: .auto, stored: .american, models: models(model))
      #expect(line.shortLine == "Detects the language you speak.", "\(model)")
      #expect(line.help.hasSuffix("The app can suggest a language when it hears one often."), "\(model)")
    }
    let locked = DictationLanguageRow.make(
      mode: .locked("de"), stored: .american, models: models(.cohereLarge))
    #expect(locked.shortLine == "Dictation and preview use this language.")
  }
}
