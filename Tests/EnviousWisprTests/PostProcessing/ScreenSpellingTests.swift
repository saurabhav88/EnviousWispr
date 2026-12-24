import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing

extension ScreenNames.WordKnowledge {
  /// A small dictionary, so these tests say the same on every Mac.
  static let sample: Self = {
    let names: Set = [
      "Agnes", "Brian", "Daniela", "Danielle", "Gale", "Keller", "Naomi", "Neve", "Reyes",
    ]
    let ordinary = Set(
      """
      about am and are ask at be can free gale hi i is lunch me my new on page run shoes so spoke \
      strong table the today was with you
      """.split(whereSeparator: \.isWhitespace).map(String.init))
    return Self(
      isOrdinary: { ordinary.contains($0.lowercased()) },
      isKnownSpelling: { names.contains($0) || ordinary.contains($0.lowercased()) },
      nameWords: { text in
        Set(text.split { !$0.isLetter }.map(String.init).filter(names.contains))
      },
      placeWords: { _ in [] }, isFamous: { _, _ in false }, isOrdinaryPhrase: { _ in false })
  }()
}

/// #5556: when this fails, the user reads a name that they did not say, or the wrong spelling although the
/// right one is on their screen.
@Suite("Names are spelled as the window shows them (#5556)", .tags(.productOutcome))
struct ScreenSpellingTests {
  private static func spelling(_ items: [ScreenItem]) -> ScreenSpelling {
    ScreenSpelling(items: items, codingApp: false, words: .sample)
  }

  private static func text(_ names: String...) -> [ScreenItem] { names.map { .init(.text, $0) } }

  private static func chat(_ name: String) -> [ScreenItem] {
    [.init(.title, "\(name) (DM) - Acme - Slack")]
  }

  /// A chat of several people, with what two of them wrote.
  private static func group(_ title: String, _ writers: String...) -> [ScreenItem] {
    [.init(.title, title)] + writers.map { .init(.text, "\($0): the table is new") }
  }

  /// The said text with these changes in it.
  private static func written(_ said: String, _ edits: [ScreenSpelling.Edit]) -> String {
    edits.reversed().reduce(into: said) { $0.replaceSubrange($1.range, with: $1.shown) }
  }

  private static func yes(_ draft: ScreenSpelling.Draft, _ question: Int, _ score: Double?)
    -> LearnedWordCheckDecision
  {
    LearnedWordCheckDecision(questionID: draft.questions[question].id, approved: true, score: score)
  }

  @Test("Changes that need no question")
  func sureChanges() {
    let cases: [(items: [ScreenItem], said: String, shown: String)] = [
      // The greeted name is the receiver, also when it only sounds a little alike.
      (Self.chat("Mehwish Keller"), "Hi Mavis, are you free?", "Hi Mehwish, are you free?"),
      // Another real name was heard, but the engine cannot write the receiver's, and the two sound near.
      (Self.chat("Anaïs Keller"), "Hi Agnes, are you free?", "Hi Anaïs, are you free?"),
      // A group: its title is no person, so the people who wrote decide.
      (
        Self.group("Chat | Launch Team", "Wojciech Nowak", "Bryan Keller"),
        "Hi Woytek, are you free?", "Hi Wojciech, are you free?"
      ),
      // The same sound, anywhere in the text.
      (Self.text("Bryan Keller"), "Ask Brian about lunch.", "Ask Bryan about lunch."),
      (Self.text("The new HOKA shoes"), "My new Hoka shoes.", "My new HOKA shoes."),
      (Self.text("Look at k9s today"), "Open K nine s now.", "Open k9s now."),
      // Three people in one message.
      (
        Self.text("Bryan Keller", "Siobhan Reyes", "Wojciech Nowak"),
        "Ask Brian, Shivon and Voychek about lunch.",
        "Ask Bryan, Siobhan and Wojciech about lunch."
      ),
      // A mail to two people.
      (
        [.init(.to, "Niamh Reyes, Bryan Keller")], "Hi Neve and Brian, are you free?",
        "Hi Niamh and Bryan, are you free?"
      ),
    ]
    for item in cases {
      let spelling = Self.spelling(item.items)
      let edits = spelling.finish(spelling.draft(item.said, saved: []), [])
      #expect(Self.written(item.said, edits) == item.shown, "\(item.said)")
    }
  }

  @Test("The text stays as it was said, and nothing is asked")
  func staysAsSaid() {
    let cases: [(items: [ScreenItem], said: String, saved: [String])] = [
      // A saved word: not changed, not even when it is greeted or was heard with its number as a word, and
      // not asked about.
      (Self.text("Bryan Keller"), "Ask Brian about lunch.", ["Brian"]),
      (Self.chat("Mehwish Keller"), "Hi Mavis, are you free?", ["Mavis"]),
      (Self.text("Look at k9s today"), "Open K nine s now.", ["K9s"]),
      (Self.text("Joaquin Keller"), "Ask Joakim about lunch.", ["Joakim"]),
      // Both spellings are visible, so the heard one may be meant.
      (Self.text("Bryan Keller", "Brian Reyes"), "Ask Brian about lunch.", []),
      // Another real name is another person.
      (Self.chat("Danielle Reyes"), "Hi Daniela, are you free?", []),
      (Self.text("Danielle Reyes"), "I spoke with Daniela today.", []),
      (Self.chat("Siobhan Reyes"), "Hi Sean, are you free?", []),
      // Also when the engine cannot write the receiver's name, but the two do not sound near.
      (Self.chat("Niamh Reyes"), "Hi Naomi, are you free?", []),
      // Two people who wrote in the group fit.
      (
        Self.group("launch (Channel) - Acme - Slack", "Sean Keller", "Shaun Reyes"),
        "Hi Shawn, are you free?", []
      ),
      // "page 90" sounds like Paige, and a yes would delete the number.
      (Self.text("Paige Keller"), "I am on page 90, so ask me today.", []),
      // A normal word in small letters, and more than one of a visible thing.
      (Self.text("Gayle Keller"), "The gale was strong today.", []),
      (Self.text("The new HOKA shoes"), "My new Hokas.", []),
    ]
    for item in cases {
      let spelling = Self.spelling(item.items)
      let draft = spelling.draft(item.said, saved: item.saved)
      #expect(draft.text == item.said, "\(item.said)")
      #expect(draft.questions.isEmpty, "\(item.said)")
      #expect(spelling.finish(draft, []).isEmpty, "\(item.said)")
    }
  }

  @Test("Two visible people fit: only a yes from the word check decides")
  func twoPeopleFit() {
    let spelling = Self.spelling(Self.text("Sean Keller", "Shaun Reyes"))
    let draft = spelling.draft("Ask Shawn about lunch.", saved: [])
    #expect(draft.text == "Ask Shawn about lunch.")
    #expect(Set(draft.questions.map(\.word)) == ["Sean", "Shaun"])
    #expect(spelling.finish(draft, []).isEmpty)
    // One yes, then two for the same place: the surest answer wins.
    for (sean, shaun, shown) in [(0.9, 0.5, "Sean"), (0.9, 0.95, "Shaun"), (0.95, 0.9, "Sean")] {
      let answers = draft.questions.indices.map {
        Self.yes(draft, $0, draft.questions[$0].word == "Sean" ? sean : shaun)
      }
      #expect(spelling.finish(draft, answers).map(\.shown) == [shown])
    }
  }

  @Test("How sure the word check must be")
  func limitsOfAnAnswer() throws {
    let cases: [(shown: String, said: String, heard: String, score: Double?, changes: Bool)] = [
      // Another sound.
      ("Joaquin Keller", "Ask Joakim about lunch.", "Joakim", 0.98, true),
      ("Joaquin Keller", "Ask Joakim about lunch.", "Joakim", 0.97, false),
      ("Joaquin Keller", "Ask Joakim about lunch.", "Joakim", nil, false),
      // The same sound, of a word that is also an ordinary one.
      ("Gayle Keller", "Ask Gale about lunch.", "Gale", 0.8, true),
      ("Gayle Keller", "Ask Gale about lunch.", "Gale", 0.79, false),
      // Several words that together sound like the name.
      ("Zedify is new", "Ask Zed if I can run it.", "Zed if I", 0.55, true),
      ("Zedify is new", "Ask Zed if I can run it.", "Zed if I", 0.54, false),
      // Another sound, but the other half of the full name was said.
      ("Bryan Kessler", "Ask Bryan Keller about lunch.", "Keller", 0.55, true),
      ("Bryan Kessler", "Ask Bryan Keller about lunch.", "Keller", 0.54, false),
    ]
    for item in cases {
      let spelling = Self.spelling(Self.text(item.shown))
      let draft = spelling.draft(item.said, saved: [])
      let question = try #require(draft.questions.first, "\(item.said)")
      #expect(draft.text[question.range] == item.heard)
      let edits = spelling.finish(draft, [Self.yes(draft, 0, item.score)])
      #expect(edits.map(\.heard) == (item.changes ? [item.heard] : []), "\(item.heard)")
    }
  }

  @Test("The same misspelling twice gets one spelling")
  func sameMisspellingTwice() throws {
    let spelling = Self.spelling(Self.text("Joaquin Keller"))
    let said = "Ask Joakim about lunch. Joakim is free."
    let draft = spelling.draft(said, saved: [])
    try #require(draft.questions.isEmpty == false)
    let edits = spelling.finish(draft, [Self.yes(draft, 0, 0.99)])
    #expect(Self.written(said, edits) == "Ask Joaquin about lunch. Joaquin is free.")
  }

  @Test("A protected place is never touched")
  func protectedPlace() throws {
    for (items, said, name) in [
      (Self.text("Bryan Keller"), "Ask Brian about lunch.", "Brian"),
      (Self.text("Joaquin Keller"), "Ask Joakim about lunch.", "Joakim"),
      (Self.chat("Mehwish Keller"), "Hi Mavis, are you free?", "Mavis"),
    ] {
      let place = try #require(said.range(of: name))
      let spelling = Self.spelling(items)
      let draft = spelling.draft(said, saved: [], protected: [place])
      #expect(draft.text == said)
      #expect(draft.questions.isEmpty, "\(said)")
      #expect(spelling.finish(draft, []).isEmpty, "\(said)")
    }
  }

  @Test("The ranges are places in the given text, also after an earlier change of another length")
  func rangesInTheGivenText() throws {
    let spelling = Self.spelling(Self.text("Siobhan Keller", "Joaquin Reyes"))
    let said = "👩‍👩‍👧 Ask Shivon and Joakim about lunch 🍜."
    let draft = spelling.draft(said, saved: [])
    #expect(draft.text == "👩‍👩‍👧 Ask Siobhan and Joakim about lunch 🍜.")
    try #require(draft.questions.count == 1)
    let edits = spelling.finish(draft, [Self.yes(draft, 0, 0.99)])
    #expect(edits.map(\.heard) == ["Shivon", "Joakim"])
    #expect(edits.map { String(said[$0.range]) } == ["Shivon", "Joakim"])
    #expect(Self.written(said, edits) == "👩‍👩‍👧 Ask Siobhan and Joaquin about lunch 🍜.")
  }

  @Test("A dictionary that is busy with the screen never holds the paste")
  func busyDictionary() {
    let answer = SpellingGate.ask(orAfter: 60, "not asked") {
      SpellingGate.ask(orAfter: 0, "went on") { "asked" }
    }
    #expect(answer == "went on")
    let verdict = SpellingGate.ask(orAfter: 60, nil) {
      SeamCasingOracleRuntime.verdict(base: "en") { true }
    }
    #expect(verdict == .unavailable(.oracleWarming))
  }

  /// Through the real deadline of the paste: a decision that runs into it turns seam casing off until the
  /// next launch.
  @MainActor
  @Test("While the screen holds the dictionary, a paste keeps the capital and seam casing stays on")
  func busyDictionaryAtThePaste() async throws {
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.installForTesting(
        SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in SeamCasingOracleRuntime.verdict(base: "en") { true } },
          isLearnedWord: { _ in SeamCasingOracleRuntime.isLearned { false } },
          isRecognizedName: { _, _ in false }, isNoun: { _ in false }))
      func paste() async -> CursorInsertionRepair.PreparedPayloads {
        await KernelFinalizationWiring.repairInsertion(
          text: "Go home.",
          caretContext: PasteService.CaretContext(
            leftWindow: "I can't wait to", rightWindow: "", selectionLocation: 15,
            selectionLength: 0, leftReachesDocumentStart: true),
          snippetFired: false, lockedLanguageCode: "en", engineDetectsLanguage: false,
          engineReportedLanguage: nil, protectedSpellings: [], seams: .live
        ).payloads
      }
      // A free dictionary lowers the word, so below only the busy one can keep the capital.
      #expect(await paste().repairedText?.contains("go home.") == true)

      let done = DispatchSemaphore(value: 0)
      let isBusy = await withCheckedContinuation { busy in
        DispatchQueue.global().async {
          let wasFree = SpellingGate.ask(orAfter: 5, false) {
            busy.resume(returning: true)
            // deadline-fallback: `done` is the signal; this bound only stops a defect hanging the suite
            _ = done.wait(timeout: .now() + 5)
            return true
          }
          if !wasFree { busy.resume(returning: false) }
        }
      }
      try #require(isBusy)
      let payloads = await paste()
      done.signal()
      #expect(payloads.repairedText?.contains("Go home.") == true)
      #expect(payloads.candidateRules.contains(.caseSkipped(.learnedWord)))
      #expect(SeamCasingOracleTests.probe().unavailableReason == nil)
    }
  }

  @Test("The sounds that the word check gets")
  func comparedSounds() {
    let same = ScreenNameSound.compare(heard: "zed if I", shown: "Zedify")
    #expect(same.likeness == 1)
    #expect(same.heard == same.shown)
    #expect(same.sameConsonants)
    let other = ScreenNameSound.compare(heard: "Marcus", shown: "Zedify")
    #expect(other.likeness < 0.5)
    #expect(other.sameConsonants == false)
  }
}
