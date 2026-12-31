import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing

extension ScreenNames.WordKnowledge {
  /// A small dictionary, so these tests say the same on every Mac.
  static let sample: Self = {
    let names: Set = [
      "Agnes", "Brian", "Cheng", "Dada", "Daniela", "Danielle", "Don", "Gale", "Golan", "Keller",
      "Lee", "Naomi", "Shane", "Neve", "Reyes",
    ]
    let ordinary = Set(
      """
      about am and are ask at be can free gale hi i is lunch me my new on page run shoes sir so spoke \
      strong table the today was will with you
      """.split(whereSeparator: \.isWhitespace).map(String.init))
    return Self(
      isOrdinary: { ordinary.contains($0.lowercased()) },
      isKnownSpelling: { names.contains($0) || ordinary.contains($0.lowercased()) },
      nameWords: { text in
        (Set(text.split { !$0.isLetter }.map(String.init).filter(names.contains)), [])
      },
      isFamous: { _, _ in false }, isOrdinaryPhrase: { _ in false })
  }()
}

/// #5556: when this fails, the user reads a name that they did not say, or the wrong spelling although the
/// right one is on their screen.
@Suite("Names are spelled as the window shows them (#5556)", .tags(.productOutcome))
struct ScreenSpellingTests {
  private static func spelling(_ items: [ScreenItem]) -> ScreenSpelling {
    ScreenSpelling(items: items, codingApp: false, words: .sample)
  }

  private static func mail(_ names: String) -> [ScreenItem] { [.init(.to, names)] }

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
      // Two receivers with one sound: the last name says who is meant.
      (
        [.init(.to, "Sean Keller, Shaun Reyes")], "Hi Shawn Reyes, are you free?",
        "Hi Shaun Reyes, are you free?"
      ),
      // The last name of a receiver, with and without a title. The title stays.
      (
        Self.mail("Vincenzo Cipollina"), "Dear Mr. Kipolina, are you free?",
        "Dear Mr. Cipollina, are you free?"
      ),
      (
        Self.mail("Vincenzo Cipollina"), "Hi Miss Kipolina, are you free?",
        "Hi Miss Cipollina, are you free?"
      ),
      (
        Self.mail("Vincenzo Cipollina"), "Hi Kipolina, are you free?",
        "Hi Cipollina, are you free?"
      ),
      (
        Self.mail("Vincenzo Cipollina"), "I spoke with Mister Kipolina today.",
        "I spoke with Mister Cipollina today."
      ),
      // One half of the full name was said right.
      (
        Self.text("Rohan Datta"), "I spoke with Rohan Dada today.",
        "I spoke with Rohan Datta today."
      ),
      (
        Self.mail("Leigh Anne Reyes"), "I spoke with Lee Reyes today.",
        "I spoke with Leigh Reyes today."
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
      // No part of a saved phrase either: greeted, with the same sound, or only a little alike.
      (Self.chat("Bryan Keller"), "Hi Brian Keller, are you free?", ["Brian Keller"]),
      (Self.text("Bryan Kessler"), "Ask Brian Keller about lunch.", ["Brian Keller"]),
      (Self.text("Joaquin Reyes"), "Ask Joakim Keller about lunch.", ["Joakim Keller"]),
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
      // Two receivers fit equally well.
      ([.init(.to, "Sean Keller, Shaun Reyes")], "Hi Shawn, are you free?", []),
      // "page 90" sounds like Paige, and a yes would delete the number.
      (Self.text("Paige Keller"), "I am on page 90, so ask me today.", []),
      (Self.chat("Paige Keller"), "My new table, 90 page, is with you.", []),
      // A normal word in small letters, and more than one of a visible thing.
      (Self.text("Gayle Keller"), "The gale was strong today.", []),
      (Self.text("The new HOKA shoes"), "My new Hokas.", []),
      // Somebody else, with a title.
      (Self.mail("James Price"), "Hi Miss Brown, are you free?", []),
      (Self.mail("Maria Keller"), "Dear Mr. Rogers, are you free?", []),
      // One half was said right, but the other one is another person, a saved word, or fits two people.
      (Self.text("Rohan Datta"), "I spoke with Rohan Keller today.", []),
      (Self.text("Rohan Datta"), "I spoke with Rohan Dada today.", ["Dada"]),
      (Self.text("Rohan Datta", "Rowan Dada"), "I spoke with Rohan Dada today.", []),
      (Self.text("Daniela Reyes"), "I spoke with Danielle Reyes today.", []),
      (Self.text("Shawn Keller"), "I spoke with Shane Keller today.", []),
    ]
    for item in cases {
      let spelling = Self.spelling(item.items)
      let draft = spelling.draft(item.said, saved: item.saved)
      #expect(draft.text == item.said, "\(item.said)")
      #expect(draft.questions.isEmpty, "\(item.said)")
      #expect(spelling.finish(draft, []).isEmpty, "\(item.said)")
    }
  }

  @Test("A saved word that the window shows is written like any other name (#5772)")
  func savedAndVisible() {
    let caoimhe = Self.text("Caoimhe Gallagher", "Wojciech Nowak")
    let cases: [(items: [ScreenItem], said: String, saved: [String], shown: String)] = [
      (caoimhe, "Hi Quiva. The table is new.", ["Caoimhe"], "Hi Caoimhe. The table is new."),
      (Self.text("Look at k9s today"), "Open K nine s now.", ["k9s"], "Open k9s now."),
      // The whole name is saved, and both halves or only one were heard wrong.
      (
        Self.text("Siobhan Kessler"), "Ask Shivon Kesler today.", ["Siobhan Kessler"],
        "Ask Siobhan Kessler today."
      ),
      (
        Self.text("Rohan Datta"), "I spoke with Rohan Dada today.", ["Rohan Datta"],
        "I spoke with Rohan Datta today."
      ),
      (
        Self.text("Rohan Datta"), "I spoke with Rohan Dada today.", ["Datta"],
        "I spoke with Rohan Datta today."
      ),
      // The saved word is not on screen, alone or beside one that is.
      (caoimhe, "Hi Quiva. The table is new.", ["Queeva"], "Hi Quiva. The table is new."),
      (
        caoimhe, "Hi Quiva. The table is new.", ["Caoimhe", "Queeva"],
        "Hi Quiva. The table is new."
      ),
    ]
    for item in cases {
      let spelling = Self.spelling(item.items)
      let edits = spelling.finish(spelling.draft(item.said, saved: item.saved), [])
      #expect(Self.written(item.said, edits) == item.shown, "\(item.said) \(item.saved)")
    }
  }

  @Test("Beside another visible name, only a yes for the saved one alone writes it (#5772)")
  func savedBesideAnother() {
    let spelling = Self.spelling(Self.text("Sean Keller", "Shaun Reyes"))
    let draft = spelling.draft("Ask Shawn about lunch.", saved: ["Sean"])
    #expect(Set(draft.questions.map(\.word)) == ["Sean", "Shaun"])
    for (sean, shaun, shown) in [(0.9, 0.5, ["Sean"]), (0.5, 0.9, []), (0.9, 0.95, [])] {
      let answers = draft.questions.indices.map {
        Self.yes(draft, $0, draft.questions[$0].word == "Sean" ? sean : shaun)
      }
      #expect(spelling.finish(draft, answers).map(\.shown) == shown)
    }
  }

  @Test("Two visible people with one sound: only a yes for just one of them decides")
  func twoPeopleFit() {
    let spelling = Self.spelling(Self.text("Sean Keller", "Shaun Reyes"))
    let draft = spelling.draft("Ask Shawn about lunch.", saved: [])
    #expect(draft.text == "Ask Shawn about lunch.")
    #expect(Set(draft.questions.map(\.word)) == ["Sean", "Shaun"])
    #expect(spelling.finish(draft, []).isEmpty)
    for (sean, shaun, shown) in [(0.9, 0.5, ["Sean"]), (0.5, 0.9, ["Shaun"]), (0.9, 0.95, [])] {
      let answers = draft.questions.indices.map {
        Self.yes(draft, $0, draft.questions[$0].word == "Sean" ? sean : shaun)
      }
      #expect(spelling.finish(draft, answers).map(\.shown) == shown)
    }
  }

  @Test("Two yes answers for the same words: the surest one wins")
  func surestAnswerWins() throws {
    let spelling = Self.spelling(Self.text("Joaquin Keller", "Joachim Reyes"))
    let draft = spelling.draft("Ask Joakin about lunch.", saved: [])
    try #require(Set(draft.questions.map(\.word)) == ["Joaquin", "Joachim"])
    for (joaquin, joachim, shown) in [(0.98, 0.99, "Joachim"), (0.99, 0.98, "Joaquin")] {
      let answers = draft.questions.indices.map {
        Self.yes(draft, $0, draft.questions[$0].word == "Joaquin" ? joaquin : joachim)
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

  @Test("A receiver of the mail needs a less sure yes")
  func receiverOfTheMail() throws {
    let zeqja = Self.mail("Angela Zeqja")
    let cases: [(items: [ScreenItem], said: String, heard: String, sure: Double)] = [
      // Heard in pieces, but only for a receiver.
      (zeqja, "I spoke with Zek Shaw today.", "Zek Shaw", 0.95),
      (Self.text("Angela Zeqja"), "I spoke with Zek Shaw today.", "Zek Shaw", 0.9734),
      // After a title a word that nobody knows is a name. The title alone changes nothing.
      (zeqja, "I spoke with Miss Zexua today.", "Zexua", 0.8),
      (zeqja, "Hi, Miss Zek Shaw. Are you free?", "Zek Shaw", 0.8),
      (Self.text("Angela Zeqja"), "I spoke with Miss Zexua today.", "Zexua", 0.9734),
      // "Sir" can also be the first piece of a name.
      (Self.chat("Serdar Keller"), "Hi Sir Dar, are you free?", "Sir Dar", 0.9734),
    ]
    for item in cases {
      let spelling = Self.spelling(item.items)
      let draft = spelling.draft(item.said, saved: [])
      #expect(draft.text == item.said)
      let question = try #require(
        draft.questions.firstIndex { draft.text[$0.range] == item.heard }, "\(item.said)")
      for (score, heard) in [(item.sure, [item.heard]), (item.sure - 0.001, [])] {
        let edits = spelling.finish(draft, [Self.yes(draft, question, score)])
        #expect(edits.map(\.heard) == heard, "\(item.said) \(score)")
      }
    }
  }

  @Test("The check reads on after the comma of a greeting, and stops at the end of a sentence")
  func greetingOnItsOwnLine() throws {
    let spelling = Self.spelling(Self.mail("Angela Zeqja"))
    for (said, context) in [
      (
        "Hi Miss Zek Shaw,\n\nthank you for your help. See you soon.",
        "Hi Miss Zek Shaw,\n\nthank you for your help."
      ),
      ("Hi, Miss Zek Shaw.\n\nThank you for your help.", "Hi, Miss Zek Shaw."),
      ("Hi Miss Zek Shaw,", "Hi Miss Zek Shaw,"),
      ("Thanks to Miss Zek Shaw\nand her team.", "Thanks to Miss Zek Shaw"),
    ] {
      let question = try #require(spelling.draft(said, saved: []).questions.first, "\(said)")
      #expect(question.contextText == context)
    }
  }

  @Test("Only a title makes the check of a receiver easier, not the verb")
  func missIsAVerbToo() throws {
    let spelling = Self.spelling(Self.mail("Angela Zeqja"))
    func limit(_ said: String) throws -> Double {
      try #require(spelling.draft(said, saved: []).sureEnough.first)
    }
    #expect(try limit("I spoke with Miss Zexua today.") < limit("I miss Zexua today."))
  }

  @Test("A greeting is no piece of a name")
  func greetingStays() {
    let spelling = Self.spelling(Self.mail("Peter Hyosung"))
    for said in ["Hi Yosung, thank you.", "Hi Yosung,\n\nthank you."] {
      let draft = spelling.draft(said, saved: [])
      #expect(!draft.questions.contains { said[$0.range].hasPrefix("Hi") }, "\(said)")
    }
  }

  @Test("One half was said right, but the other half stays without a yes")
  func otherHalfStays() {
    let datta = Self.text("Rohan Datta")
    for (items, said, saved) in [
      // Two visible people fit, a saved name, and two entries of a list.
      (Self.text("Rohan Datta", "Rohan Dhata"), "I spoke with Rohan Dada today.", []),
      (datta, "I spoke with Rohan Dada today.", ["Rohan Dadda"]), (datta, "Rohan\nDada", []),
      // The verb opens a sentence or a line.
      (Self.text("Will Datta"), "Will Dada come?", []),
      (Self.text("Will Datta"), "Hi Angela,\n\nWill Dada come?", []),
      (Self.text("Will Datta"), "Hi Angela, Will Dada come?", []),
      (Self.text("Will Datta"), "Hi Angela - Will Dada come?", []),
      (Self.text("Rohan Sear"), "I spoke with Rohan Sir today.", []),
    ] {
      let spelling = Self.spelling(items)
      #expect(spelling.finish(spelling.draft(said, saved: saved), []).isEmpty, "\(said) \(saved)")
    }
  }

  @Test("A yes about one half also decides the other half")
  func otherHalfAfterYes() {
    for (receiver, said) in [
      ("Dawn Golon", "I spoke with Don Golan today."),
      ("Dawn Hendricks", "I spoke with Don Hen Drix today."),
    ] {
      let spelling = Self.spelling(Self.mail(receiver))
      let draft = spelling.draft(said, saved: [])
      let answers = draft.questions.indices.filter { draft.questions[$0].word != "Dawn" }
        .map { Self.yes(draft, $0, 0.99) }
      let edits = spelling.finish(draft, answers)
      #expect(Self.written(said, edits) == "I spoke with \(receiver) today.")
    }
  }

  @Test("A real first name was not misread")
  func realNameIsNotMisread() {
    let spelling = Self.spelling(Self.text("Cemal Reyes"))
    let draft = spelling.draft("Ask Kemal about lunch.", saved: [])
    #expect(draft.text == "Ask Kemal about lunch.")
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

  /// #5556: when this fails, a visible name that sounds like the heard one is missed, or another one is
  /// written. These words use every letter rule at least once. The readings are those of the first version.
  @Test("Each word has the readings that the limits were chosen with")
  func readingsStayTheSame() {
    let table = """
      Adobe: adObE adOb; \
      Agnieszka: agnyeSka agnEeSka agnEszka agnESka anEszka anESka aJnEszka aJnESka agnEstska anEstska; \
      Aoi: owE aOE E; Ashley: aSlE aSlI; Ashling: aSlin aSliN aSlinJ; Augh: o oJ Og OJ; Aye: Ae Ie I; \
      Ayşe: AS IS As Is; Becker: beker betsker beCker; \
      Björk: byork bJurk bEurk burk bzurk bJork bEork bork bzork; Cate: kAt tsAt CAt; \
      Christopher: kristofer Sristofer tSristofer Cristofer; Dhruv: drUv druv; Doughty: dOtE dUJtE; \
      Dvořák: dvorZak dvorzak vorzak dvozak dvorJak dvoJak dvortSak dvotSak dvorak; Eau: O eO; \
      Eigh: A Eg Ag EJ AJ Ig IJ; Eli: ElI; Erdoğan: erdOn erdowan erdogan erdoJan; Fitch: fiC fitS fitk; \
      Genevieve: Jen@vEv zonvEev JenevEv; Ghosh: gOS goS JoS; Gli: glE lE JlE; Heidi: hEdE hAdE hIdE; \
      Huawei: wowA huoI huavI huoE huavE huoA huavA; Hussain: husAn husIn; Iew: U Ev Ew; \
      Ivaň: Evan ivanE ivan; Izaak: Iz@k izak itsak izok itsok; Joanna: yOna JOana yOana hOana zOana; \
      João: Zow zwow Jwow JOnO yOnO hOnO zOnO JO yO hO zO; \
      Jůza: JUza yUza hUza zUza JUtsa yUtsa hUtsa tSUtsa Juza yuza huza zuza; \
      Kamińska: kaminiska kaminska; Knightley: knItlE kniJtlE nItlE niJtlE knItlI kniJtlI nItlI niJtlI; \
      Kovačić: kovaCiC kovaSiS kovakik kovatSitS kovasik kovatsits; Maeve: mAv maEv; \
      Monroe: monrO monru; Muñoz: mUnEoz munEoz munEots munoz munots; Müller: mUler mUyer muler muyer; \
      Mądry: mondrE madrE; Niamh: nEv nEam nEav; Nkosi: nkosE enkosE; Phelps: felps fels; \
      Phoebe: fEbE fOEb fUb; Qiu: CU CEo kEu CEu; Quinn: kwin Cuin; \
      Siobhan: Siv@n sEoban Soban sEovan Sovan; Søren: sor@n sern suren soren; Thryve: TrIv trIv; \
      Tsch: tsC tS C tsS S tsk k tstS; Txt: tkst tSt tzt Tt; Věra: vEera vera; \
      Wałęsa: woensa vavensa walesa valesa; White: wIt vIt; Wright: rIt vrIt riJt vriJt; Yves: Ev ives; \
      Åsa: Osa osa asa; Þór: TUr tUr Tor tor; Đorđe: JorJ yorEe hor zorz dord; Œuvre: Oeuvr uvr Uivr; \
      Światek: SwEatek SvEatek swEatek svEatek; Šárka: Sarka sarka; \
      Ţurcanu: tsurkanu tsurtsanu tsurCanu turkanu turtsanu turCanu; \
      Źrebak: zrebak Jrebak tSrebak tsrebak; Żuk: zuk Juk tSuk tsuk; Žižek: zizek JiJek tSitSek tsitsek; \
      Țepeș: tsepeS tepes
      """
    let words = table.split(separator: "; ").map { $0.split(separator: ": ") }
    #expect(words.count == 67)
    for word in words {
      let readings = ScreenNameSound.readings(String(word[0])).map(\.text)
      #expect(readings.joined(separator: " ") == word[1], "\(word[0])")
    }
  }
}
