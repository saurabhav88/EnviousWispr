import EnviousWisprCore
import Testing

@testable import EnviousWisprAppKit

/// #4528 D1 (plan M75): what the Language screen resolves typed text to, and what it starts with.
///
/// **Product Outcome.** When this fails, a person who types their language in their own words is
/// told there is no match, is locked to the wrong language, sees English pre-filled on a Mac the
/// app cannot read, or loses a language they already chose when they come back to the screen.
@Suite(.tags(.productOutcome))
struct SetupLanguageTests {
  private func code(_ input: String) -> String? {
    if case .language(let entry)? = SetupLanguage.match(input) { return entry.code }
    return nil
  }

  @Test(
    "own names, English names, codes, prefixes and small typos resolve to the catalog's language")
  func resolves() {
    let cases: [(String, String)] = [
      ("Deutsch", "de"), ("german", "de"), ("de", "de"), ("Deutch", "de"),
      ("Japanese", "ja"), ("日本語", "ja"), ("Français", "fr"), ("francais", "fr"),
      ("Engl", "en"), ("español", "es"), ("Portugese", "pt"),
    ]
    for (input, expected) in cases {
      #expect(code(input) == expected, "\(input) resolved to \(code(input) ?? "nothing")")
    }
  }

  @Test("blank, too short or unknown text matches nothing and blocks Continue")
  func noMatch() {
    for input in ["", "   ", "x", "zzqx", "Klingon"] {
      #expect(SetupLanguage.match(input) == nil, "\(input) matched")
    }
    #expect(SetupLanguage.showsNoMatch("Klingon"))
    #expect(!SetupLanguage.showsNoMatch("zz"), "the hint must wait for three letters")
  }

  @Test("an existing Auto choice round-trips; a match locks the catalog's code")
  func modes() {
    #expect(SetupLanguage.match("auto") == .automatic)
    #expect(SetupLanguage.match(String(localized: SetupLanguage.automaticLabel)) == .automatic)
    #expect(SetupLanguage.match("Deutsch")?.mode == .locked("de"))
    #expect(SetupLanguage.match("auto")?.mode == .auto)
  }

  @Test("a committed language wins over the Mac's guess; an unknown Mac language starts blank")
  func initialText() {
    let committed = SetupLanguage.initialText(committed: .locked("de"), macCode: "fr")
    #expect(committed.text == "Deutsch" && !committed.guessed)
    let auto = SetupLanguage.initialText(committed: .auto, macCode: "fr")
    #expect(SetupLanguage.match(auto.text) == .automatic && !auto.guessed)
    let guess = SetupLanguage.initialText(committed: nil, macCode: "fr")
    #expect(guess.text == "Français" && guess.guessed)
    #expect(SetupLanguage.initialText(committed: nil, macCode: "xx") == ("", false))
    #expect(SetupLanguage.initialText(committed: nil, macCode: nil) == ("", false))
  }

  @Test("greetings keep their own language and timing; unknown codes greet nobody")
  func greetings() {
    let german = SetupLanguage.greeting(for: "de")
    #expect(german?.text == "Hallo!" && german?.beats == 2 && german?.seconds == 2.2)
    #expect(SetupLanguage.greeting(for: "ja")?.text == "こんにちは！")
    #expect(SetupLanguage.greeting(for: "xx") == nil)
  }

  @Test("the approved alias spellings resolve, and every alias belongs to a catalog language")
  func aliases() {
    for (input, expected) in [
      ("Mandarin", "zh"), ("Farsi", "fa"), ("castellano", "es"), ("nihongo", "ja"),
      ("Bangla", "bn"), ("Filipino", "tl"),
    ] {
      #expect(code(input) == expected, "\(input) resolved to \(code(input) ?? "nothing")")
    }
    let catalog = Set(LanguageCatalog.all.map(\.code))
    #expect(Set(SetupLanguage.aliases.keys).isSubset(of: catalog))
  }

  // MARK: - #5456 lips

  /// The greeting code the field's text matches, as the screen reads it.
  private func greetingCode(_ input: String) -> String? {
    SetupLanguage.match(input)?.greetingCode
  }

  @Test("the prefilled language stays calm; only a change to another language greets, once")
  func lipsGreetOnlyAChange() throws {
    // Entering on an English Mac: the prefill is the baseline, so matching it stays calm.
    var lips = SetupLanguageLips()
    lips.start(baseline: greetingCode("English"))
    lips.matched(try #require(greetingCode("English")), beats: 2)
    #expect(lips.state == .calm, "the prefill greeted on entry")

    // Back to a saved language: the same, calm.
    var back = SetupLanguageLips()
    back.start(baseline: greetingCode("Deutsch"))
    back.matched(try #require(greetingCode("Deutsch")), beats: 3)
    #expect(back.state == .calm, "the saved language greeted on return")

    // Typing a different language greets once.
    lips.matched(try #require(greetingCode("Français")), beats: 3)
    #expect(lips.state == .greeting(beats: 3, take: 1))
    // Matching the same language again (an edit that drops and regains the match) stays put.
    lips.matched(try #require(greetingCode("francais")), beats: 3)
    #expect(lips.state == .greeting(beats: 3, take: 1), "the same language greeted twice")
    // Another change greets again, with a new take.
    lips.matched(try #require(greetingCode("English")), beats: 2)
    #expect(lips.state == .greeting(beats: 2, take: 2))
  }
}

/// #5462: Practice's line follows the dictation language picked on the Language page.
///
/// **Product Outcome.** When this fails, a person who dictates in French, Japanese or any other
/// offered language is asked to say an English line, or a language the page offers shows nothing.
@Suite(.tags(.productOutcome))
struct SetupPracticeLineTests {
  private func line(_ mode: LanguageMode?, mac: String? = nil) -> SetupLanguage.PracticeLine {
    SetupLanguage.practiceLine(for: mode, macCode: mac)
  }

  @Test("every language the Language page offers has its own non-empty line")
  func coversEveryLanguage() {
    let offered = Set(LanguageCatalog.all.map(\.code))
    #expect(offered.count == 100)
    #expect(Set(SetupLanguage.practiceLines.keys).union(["en"]) == offered)
    for (code, text) in SetupLanguage.practiceLines {
      #expect(!text.trimmingCharacters(in: .whitespaces).isEmpty, "\(code) has a blank line")
      #expect(text != SetupLanguage.englishPracticeLine.text, "\(code) shows the English line")
    }
  }

  @Test("locking a language shows that language's line, English (UK) included")
  func lockedShowsItsLanguage() {
    for entry in LanguageCatalog.all {
      #expect(line(.locked(entry.lockCode)).code == entry.code, "\(entry.code)")
    }
    #expect(line(.locked(LanguageCatalog.englishUK.lockCode)) == SetupLanguage.englishPracticeLine)
    #expect(line(.locked("fr")).text.contains("demain matin"))
    #expect(line(.locked("ja")).text.contains("明日の朝"))
    #expect(line(.locked("de")).text.contains("morgen früh"))
    #expect(
      SetupLanguage.englishPracticeLine.text
        == "“Um, I think we should, uh, meet tomorrow morning.”")
  }

  @Test("Automatic or no choice uses the Mac's language, else English")
  func automaticFollowsTheMac() {
    #expect(line(.auto, mac: "fr").code == "fr")
    #expect(line(nil, mac: "ja").code == "ja")
    #expect(line(.auto, mac: "nb").code == "no", "a Bokmål Mac reports nb")
    #expect(line(.auto, mac: "nn").code == "nn", "Nynorsk keeps its own line")
    #expect(line(.auto, mac: "fil").code == "tl", "macOS calls Filipino fil")
    #expect(line(.auto, mac: "jv").code == "jw", "macOS calls Javanese jv")
    #expect(line(.auto, mac: "xx") == SetupLanguage.englishPracticeLine)
    #expect(line(.auto, mac: nil) == SetupLanguage.englishPracticeLine)
    #expect(line(nil) == SetupLanguage.englishPracticeLine)
  }

  @Test("a locked code the table lacks shows English")
  func unknownLockedIsEnglish() {
    #expect(line(.locked("xx")) == SetupLanguage.englishPracticeLine)
    #expect(line(.locked("")) == SetupLanguage.englishPracticeLine)
  }
}
