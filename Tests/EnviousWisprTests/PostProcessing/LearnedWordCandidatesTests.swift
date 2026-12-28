import Foundation
import Testing

@testable import EnviousWisprCore
@testable import EnviousWisprPostProcessing

@Suite("Learned word candidates (#3105)", .tags(.productOutcome))
struct LearnedWordCandidatesTests {
  @Test("only a misspelling the user fixed before is asked; a sound-alike never is")
  func aliasesOnly() {
    // Founder 2026-09-25: known aliases only. The checker cannot hear the audio, so a
    // correctly heard word that sounds like a learned one must never reach it.
    let tuist = [LearnedWord(canonical: "Tuist", observedMisspellings: ["Twoist"])]
    #expect(
      LearnedWordCandidates.questions(
        for: "The plot twist surprised me.", learned: tuist
      ).isEmpty)
    let sales = [LearnedWord(canonical: "EnviousSales", observedMisspellings: ["Envious Sales"])]
    #expect(
      LearnedWordCandidates.questions(
        for: "Expense tracking for Envious Labs and EnviousWispr.", learned: sales
      ).isEmpty)
    let kotlin = [LearnedWord(canonical: "Kotlin", observedMisspellings: [])]
    #expect(LearnedWordCandidates.questions(for: "rewrote it in cotton", learned: kotlin).isEmpty)
    let asked = LearnedWordCandidates.questions(
      for: "I code in Twoist every day", learned: tuist)
    #expect(asked.map(\.word) == ["Tuist"])
  }

  @Test("an exact common-word alias is still asked")
  func exactCommonWordAlias() {
    let text = "Please go home"
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["home"])]
    #expect(
      LearnedWordCandidates.questions(for: text, learned: learned)
        .contains { String(text[$0.range]) == "home" && $0.word == "Tuist" })
  }

  @Test("#5075: a spelling that is, or holds, one of the user's words would never be asked about")
  func checkerWouldAskFollowsTheSettledRule() {
    let library = [CustomWord(canonical: "GitHub"), CustomWord(canonical: "GitHub Actions")]
    #expect(LearnedWordCandidates.checkerWouldAsk(about: "get up", for: "GitHub", in: library))
    #expect(
      LearnedWordCandidates.checkerWouldAsk(about: "GitHub axons", for: "GitHub Actions", in: library)
        == false)
    #expect(
      LearnedWordCandidates.checkerWouldAsk(about: "GitHub", for: "GitHub Actions", in: library) == false)
    #expect(LearnedWordCandidates.checkerWouldAsk(about: " ", for: "GitHub", in: library) == false)
    // A shorter learned spelling inside the phrase is asked, but the phrase itself is not.
    let withAxons = [
      library[0], CustomWord(canonical: "GitHub Actions", aliases: ["axons"], learnedAliases: ["axons"]),
    ]
    #expect(
      LearnedWordCandidates.checkerWouldAsk(about: "GitHub axons", for: "GitHub Actions", in: withAxons)
        == false)
    // The per-dictation question limit is not the settled rule: many words sharing a spelling
    // must not make it look settled.
    let crowded = (1...16).map {
      CustomWord(canonical: "A\($0)", aliases: ["marmot"], learnedAliases: ["marmot"])
    }
    #expect(LearnedWordCandidates.checkerWouldAsk(about: "marmot", for: "Zword", in: crowded))
  }

  @Test("text already spelled as one of the user's words is never asked about")
  func settledSpellingsAreNotAsked() {
    // Founder live test 2026-09-25: a correct dictionary word was swapped for a learned
    // one. If a fix ever taught a real dictionary word as an alias ("Envious Labs" ->
    // "EnviousSales"), that word as dictated is still final.
    let sales = [LearnedWord(canonical: "EnviousSales", observedMisspellings: ["Envious Labs"])]
    let text = "Another session is updating expense tracking for Envious Labs."
    #expect(
      LearnedWordCandidates.questions(for: text, learned: sales).count == 1,
      "control: without the known spellings the alias is asked")
    let known = ["EnviousWispr", "EnviousStaging", "Envious Labs", "EnviousSales"]
    #expect(
      LearnedWordCandidates.questions(
        for: text, learned: sales, knownSpellings: known
      ).isEmpty,
      "a sentence-final period still ends the settled word")
    // #3953: a saved word before a possessive is still settled.
    let possessive = "Check the pricing for Envious Labs\u{2019}s team and Envious Labs's plan."
    #expect(
      LearnedWordCandidates.questions(for: possessive, learned: sales).count == 2,
      "control: without the known spellings both possessive spots are asked")
    #expect(
      LearnedWordCandidates.questions(
        for: possessive, learned: sales, knownSpellings: known
      ).isEmpty)
    // Only exact, whole-word, exact-case text is settled: a lowercase mishearing is asked.
    let misheard = "Another session is updating expense tracking for envious labs today"
    #expect(
      LearnedWordCandidates.questions(
        for: misheard, learned: sales, knownSpellings: known
      ).count == 1)
  }

  @Test("learned correction cannot consume a Hard swap, even with a tight question budget")
  func hardSwapProtectionExcludesCrossingQuestions() {
    let manual = CustomWord(canonical: "Tour", aliases: ["twoer"])
    let result = WordCorrector().correctProtectingHardSwaps(
      "Café grand twoer then dock", using: WordCorrector.buildLookups(words: [manual]))
    #expect(result.corrected == "Café grand Tour then dock" && result.hardSwapRanges == [12..<16])
    let learned = [
      LearnedWord(canonical: "Paris", observedMisspellings: ["grand Tour"]),
      LearnedWord(canonical: "Docker", observedMisspellings: ["dock"]),
    ]
    let search = LearnedWordCandidates.search(
      for: result.corrected, learned: learned, maxSpots: 1, hardSwapRanges: result.hardSwapRanges)
    #expect(search.questions.map(\.word) == ["Docker"])
  }
  @Test("learned provenance supplies only user and builtin words")
  func learnedProvenance() {
    let vocabulary = [
      CustomWord(
        canonical: "Tuist", aliases: ["day toast"], learnedAliases: ["day toast"],
        learnedAt: Date(timeIntervalSince1970: 1)),
      CustomWord(
        canonical: "Audi", aliases: ["manually typed"],
        learnedAliases: ["Awdy"]),
      CustomWord(canonical: "Queen", aliases: ["Qwen"]),
      CustomWord(
        canonical: "Posthog", aliases: ["post hoc"], source: .pack,
        learnedAliases: ["post hoc"], learnedAt: Date(timeIntervalSince1970: 1)),
    ]

    #expect(
      LearnedWordCandidates.learnedWords(from: vocabulary) == [
        LearnedWord(canonical: "Tuist", observedMisspellings: ["day toast"]),
        LearnedWord(canonical: "Audi", observedMisspellings: ["Awdy"]),
      ])
  }

  @Test("an alias beside an already-correct Tuist is one question")
  func twistAndTuist() throws {
    let text = "The plot twist made Tuist famous."
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["twist"])]
    let questions = LearnedWordCandidates.questions(
      for: text, learned: learned, knownSpellings: ["Tuist"])
    let twist = try #require(
      questions.first { String(text[$0.range]) == "twist" && $0.word == "Tuist" })
    #expect(twist.sentence == "The plot twist made Tuist famous.")
    #expect(twist.rewritten == "The plot Tuist made Tuist famous.")
    #expect(questions.count == 1)
  }

  @Test("a multi-word observed misspelling is found")
  func observedMisspelling() throws {
    let text = "Please run coffee mug today."
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["coffee mug"])]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    let observed = try #require(questions.first { String(text[$0.range]) == "coffee mug" })
    #expect(observed.word == "Tuist")
    #expect(observed.rewritten == "Please run Tuist today.")
  }

  @Test("the same alias listed twice makes one question for the span")
  func duplicateCandidate() {
    let text = "day toast"
    let learned = [
      LearnedWord(canonical: "Tuist", observedMisspellings: ["day toast", "Day Toast"])
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(
      questions.filter { String(text[$0.range]) == "day toast" && $0.word == "Tuist" }.count == 1)
  }

  @Test("an alias in another alphabet is found with whole-word boundaries")
  func nonLatinAlias() {
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["туист"])]
    #expect(
      LearnedWordCandidates.questions(for: "я пишу в туист каждый день", learned: learned).count
        == 1)
    #expect(LearnedWordCandidates.questions(for: "я пишу в туисте", learned: learned).isEmpty)
  }

  @Test("observed spelling is case insensitive but needs whole-token boundaries")
  func observedBoundaries() {
    let text = "DAY TOAST day toast-like day toasting"
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["day toast"])]
    let actual = LearnedWordCandidates.questions(for: text, learned: learned)
      .filter { $0.word == "Tuist" && String(text[$0.range]).lowercased() == "day toast" }
      .map { String(text[$0.range]) }
    #expect(actual == ["DAY TOAST"])
  }

  @Test("#3953: a learned name is found before a possessive ending, which stays outside the span")
  func learnedNameBeforePossessive() {
    let learned = [LearnedWord(canonical: "Qwen", observedMisspellings: ["Quentin"])]
    for text in ["rate Quentin's model", "rate Quentin\u{2019}s.", "RATE QUENTIN'S MODEL", "Quentin's"] {
      let spans = LearnedWordCandidates.questions(for: text, learned: learned).map {
        String(text[$0.range])
      }
      #expect(spans.map { $0.lowercased() } == ["quentin"], "\(text)")
    }
    for text in ["rate Quentin'd go", "rate Quentin'sx", "rate Quentinx", "rate Quentin'"] {
      #expect(LearnedWordCandidates.questions(for: text, learned: learned).isEmpty, "\(text)")
    }
  }

  @Test("#3953: a word whose own spelling ends in 's is never asked about before an 's")
  func ownPossessiveSpellingIsNotDoubled() {
    let learned = [LearnedWord(canonical: "Nando's", observedMisspellings: ["Nano"])]
    #expect(LearnedWordCandidates.questions(for: "dinner at Nano tonight", learned: learned).count == 1)
    #expect(LearnedWordCandidates.questions(for: "dinner at Nano's tonight", learned: learned).isEmpty)
  }

  @Test("empty inputs have no questions")
  func emptyInputs() {
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["day toast"])]
    #expect(LearnedWordCandidates.learnedWords(from: []) == [])
    #expect(LearnedWordCandidates.questions(for: "", learned: learned) == [])
    #expect(LearnedWordCandidates.questions(for: "day toast", learned: []) == [])
    #expect(LearnedWordCandidates.questions(for: "day toast", learned: learned, maxSpots: 0) == [])
    let exactOnly = LearnedWordCandidates.questions(for: "day toast", learned: learned, maxSpots: 1)
    #expect(exactOnly.count == 1)
    #expect(exactOnly.first?.id == 0)
    #expect(exactOnly.first?.rewritten == "Tuist")
  }

  @Test("the question budget keeps the earliest spots, whichever word they belong to")
  func budgetKeepsEarliestSpots() {
    // The first entry's alias repeats past the budget; the second entry's alias
    // comes first in the text and must still be asked.
    let learned = [
      LearnedWord(canonical: "Tuist", observedMisspellings: ["twist"]),
      LearnedWord(canonical: "Kotlin", observedMisspellings: ["cotton"]),
    ]
    let text = "cotton " + Array(repeating: "twist", count: 20).joined(separator: " ")
    let questions = LearnedWordCandidates.questions(for: text, learned: learned, maxSpots: 4)
    #expect(questions.map(\.word) == ["Kotlin", "Tuist", "Tuist", "Tuist"])
    #expect(questions.map(\.id) == [0, 1, 2, 3])
    #expect(questions.first.map { String(text[$0.range]) } == "cotton")
  }

  @Test("#5716: accent places are a list of their own and count toward neither limit")
  func accentPlacesAreOutsideTheLimit() {
    let learned = [
      LearnedWord(canonical: "José", observedMisspellings: ["Jose"]),
      LearnedWord(canonical: "Tuist", observedMisspellings: ["twist"]),
    ]
    // First word, possessive, comma, "at the office", then the other word and two unsure ones.
    let text = "Jose met Jose's aunt, Jose, and " + String(repeating: "Jose at the office ", count: 3)
      + "twist twist jose JOSE"
    let found = LearnedWordCandidates.search(
      for: text, learned: learned, maxSpots: 1, isAccent: AccentName.isSure)
    #expect(found.accents.map(\.id) == Array(0...5))
    #expect(found.questions.map(\.id) == [0] && found.truncated == 1)
    #expect(LearnedWordCandidates.search(for: text, learned: learned).accents.isEmpty)
  }

  @Test("a sentence-ending period is a boundary; a dotted term is not (Codex PR-3 review)")
  func sentencePeriodIsABoundary() {
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["coffee mug"])]
    let text = "I left it on the coffee mug. Then coffee mug.io loaded."
    let spans = LearnedWordCandidates.questions(for: text, learned: learned)
      .filter { $0.word == "Tuist" && String(text[$0.range]) == "coffee mug" }
    #expect(spans.count == 1)
    #expect(spans.first.map { text[..<$0.range.lowerBound].hasSuffix("on the ") } == true)
  }

  @Test("each spot gets its own sentence while full-text spans stay intact")
  func sentenceContexts() throws {
    let text = "We use cotton daily. The plot twist surprised me."
    let learned = [
      LearnedWord(canonical: "Kotlin", observedMisspellings: ["cotton"]),
      LearnedWord(canonical: "Tuist", observedMisspellings: ["twist"]),
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    let cotton = try #require(
      questions.first { $0.word == "Kotlin" && String(text[$0.range]) == "cotton" })
    let twist = try #require(
      questions.first { $0.word == "Tuist" && String(text[$0.range]) == "twist" })
    #expect(cotton.contextText == "We use cotton daily.")
    #expect(cotton.contextRewritten == "We use Kotlin daily.")
    #expect(twist.contextText == "The plot twist surprised me.")
    #expect(twist.contextRewritten == "The plot Tuist surprised me.")
    #expect(twist.sentence == text)
    #expect(twist.rewritten == "We use cotton daily. The plot Tuist surprised me.")
  }

  @Test("a pasted accented word keeps the complete checker sentence", .bug("https://github.com/saurabhav88/EnviousWispr/issues/5124"))
  func bridgedAccentedWordKeepsSentenceEnding() throws {
    // JSONSerialization supplies a Foundation-backed word, as pasting into a text editor can.
    let decoded = try JSONSerialization.jsonObject(with: Data(#"["Jesús"]"#.utf8))
    let word = try #require((decoded as? [String])?.first)
    let learned = [LearnedWord(canonical: word, observedMisspellings: ["Jesus"])]
    for (text, expected) in [
      ("Jesus was here. Later we spoke.", "Jesús was here."),
      ("Jesus met Rene\u{301}. Later we spoke.", "Jesús met Rene\u{301}."),
    ] {
      let questions = LearnedWordCandidates.questions(for: text, learned: learned)
      try #require(questions.count == 1)
      #expect(questions[0].contextRewritten.utf8.elementsEqual(expected.utf8))
      #expect(questions[0].rewritten.utf8.elementsEqual((expected + " Later we spoke.").utf8))
    }
  }

  @Test("a dotted term stays in the spot's sentence")
  func dottedTermContext() throws {
    let text = "We opened mug.io with toast today. Then we left."
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["toast"])]
    let question = try #require(
      LearnedWordCandidates.questions(for: text, learned: learned)
        .first { $0.word == "Tuist" && String(text[$0.range]) == "toast" })
    #expect(question.contextText == "We opened mug.io with toast today.")
  }

  @Test("an initialism's final period does not end the sentence")
  func initialismContext() throws {
    let text = "I joined the U.S. arm me last year. Then I left."
    let learned = [LearnedWord(canonical: "Army", observedMisspellings: ["arm me"])]
    let question = try #require(
      LearnedWordCandidates.questions(for: text, learned: learned)
        .first { $0.word == "Army" && String(text[$0.range]) == "arm me" })
    #expect(question.contextText == "I joined the U.S. arm me last year.")
  }

  @Test("exclamation marks and ellipses end sentence context")
  func otherSentenceEnds() throws {
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["toast"])]
    for (text, expected) in [
      ("Please say toast! Then leave.", "Please say toast!"),
      ("Please say toast… Then leave.", "Please say toast…"),
    ] {
      let question = try #require(
        LearnedWordCandidates.questions(for: text, learned: learned)
          .first { $0.word == "Tuist" && String(text[$0.range]) == "toast" })
      #expect(question.contextText == expected)
    }
  }

  @Test("question marks and newlines end sentence context")
  func questionMarkAndNewlineContexts() throws {
    let text = "Did you say toast?\nThe plot twist surprised me."
    let learned = [
      LearnedWord(canonical: "Tuist", observedMisspellings: ["toast"]),
      LearnedWord(canonical: "Kotlin", observedMisspellings: ["twist"]),
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    let toast = try #require(
      questions.first { $0.word == "Tuist" && String(text[$0.range]) == "toast" })
    let twist = try #require(
      questions.first { $0.word == "Kotlin" && String(text[$0.range]) == "twist" })
    #expect(toast.contextText == "Did you say toast?")
    #expect(twist.contextText == "The plot twist surprised me.")

    let newlineOnly = "Please say toast\nThen leave."
    let newlineQuestion = try #require(
      LearnedWordCandidates.questions(
        for: newlineOnly, learned: [learned[0]]
      )
      .first { $0.word == "Tuist" && String(newlineOnly[$0.range]) == "toast" })
    #expect(newlineQuestion.contextText == "Please say toast")
  }

  @Test("a long run-on take keeps a bounded context containing the spot")
  func longRunOnContext() throws {
    let filler = Array(repeating: "filler", count: 80).joined(separator: " ")
    let text = filler + " toast " + filler
    #expect(text.count > 1_000)
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["toast"])]
    let question = try #require(
      LearnedWordCandidates.questions(for: text, learned: learned)
        .first { $0.word == "Tuist" && String(text[$0.range]) == "toast" })
    #expect(question.contextText.count <= 420)
    #expect(question.contextText.contains("toast"))
    #expect(question.contextRewritten.contains("Tuist"))
    #expect(question.contextRange.lowerBound <= question.range.lowerBound)
    #expect(question.range.upperBound <= question.contextRange.upperBound)
  }

  @Test("one budget bounds every question, however often an alias repeats")
  func totalBudget() {
    let learned = [LearnedWord(canonical: "Tuist", observedMisspellings: ["toast"])]
    let text = Array(repeating: "a toast", count: 200).joined(separator: " and ")
    #expect(LearnedWordCandidates.questions(for: text, learned: learned).count == 16)
  }

  @Test(
    "#5620: a misheard saved address is asked in every written form, another receiver never",
    arguments: [
      ("hello@nbslabs.co", "hello@enviouslabs.co", true),
      ("cameal@northwind.com", "kamil@northwind.com", true),
      ("hello@acme.co", "hello@acme.com", true),
      ("john@acme.com", "jane@acme.com", false),
      ("sales@acme.com", "support@acme.com", false),
      ("hello@acme.co", "hello@zenith.co", false),
      ("priya@hotmail.com", "priya@gmail.com", false),
    ])
  func savedAddress(old: String, new: String, asked: Bool) {
    let forms = ["@", " at ", " at the rate "].map { old.replacingOccurrences(of: "@", with: $0) }
    for saved in forms {
      let learned = [LearnedWord(canonical: new, observedMisspellings: [saved])]
      for heard in forms {
        for text in [heard, "Write to \(heard).", "Write to \(heard), today"] {
          let questions = LearnedWordCandidates.questions(for: text, learned: learned)
          #expect(Self.spots(text, questions) == (asked ? ["\(heard)->\(new)"] : []))
        }
      }
      #expect(
        LearnedWordCandidates.checkerWouldAsk(about: saved, for: new, in: []) == asked)
    }
  }

  @Test(
    "#5620: the end of a longer mailbox is someone else's address and is never asked",
    arguments: [
      "john_hello@nbslabs.co", "john+hello@nbslabs.co", "john_hello at nbslabs.co",
      "john dot hello at nbslabs.co", "john Underscore hello at nbslabs.co",
      "john hyphen hello at nbslabs.co", "john dash hello at nbslabs.co",
    ])
  func longerMailbox(heard: String) {
    let learned = [
      LearnedWord(canonical: "hello@enviouslabs.co", observedMisspellings: ["hello@nbslabs.co"])
    ]
    #expect(LearnedWordCandidates.questions(for: heard, learned: learned).isEmpty)
  }

  @Test(
    "#5632: a fixed address is also found where its name is written as separate words",
    arguments: [
      ("Write to John Smith at gmail.com today", ["John Smith at gmail.com"]),
      ("my email is john smith at gmail dot com", ["john smith at gmail dot com"]),
      ("John Smith at the rate gmail.com", ["John Smith at the rate gmail.com"]),
      // someone else's address, or another host
      ("Write to Bob John Smith-Lee at gmail.com", []),
      ("Write to John Smithson at gmail.com", []),
      ("Write to Lee dot John Smith at gmail.com", []),
      ("Write to John Smith at gmail.com.br", []),
      ("Write to John Smith at northwind.com", []),
      ("Write to Smith at gmail.com", []),
    ])
  func fixedFullName(text: String, asked: [String]) {
    let learned = [
      LearnedWord(canonical: "jsmith@gmail.com", observedMisspellings: ["johnsmith@gmail.com"])
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(Self.spots(text, questions) == asked.map { "\($0)->jsmith@gmail.com" })
  }

  @Test(
    "#5643: a fixed address is found where the engine lost its @, unless it can be a website",
    arguments: [
      ("Escribe a juanperes.gmail.com mañana", "juanperes", ["juanperes.gmail.com"]),
      ("Scrivi a juanperes-gmail.com", "juanperes", ["juanperes-gmail.com"]),
      ("Escribe a eva.juanperes.gmail.com", "juanperes", []),
      ("Open support.gmail.com", "support", []),
      ("Abre https://juanperes.gmail.com", "juanperes", []),
    ])
  func fixedAddressWithoutItsSign(text: String, old: String, asked: [String]) {
    let learned = [
      LearnedWord(canonical: "\(old)x@gmail.com", observedMisspellings: ["\(old)@gmail.com"])
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(Self.spots(text, questions) == asked.map { "\($0)->\(old)x@gmail.com" })
  }

  /// The clean-up writes that address, after it has checked that the text is not a website. It
  /// cannot read a plus, so the check keeps that one, but not inside a web link.
  @Test(
    "#5643: a spelling that lost only its @ is not asked about when the clean-up can write it",
    arguments: [("", "support", 0), ("", "ana+taller", 1), ("https://", "ana+taller", 0)])
  func lostSignIsNotAsked(before: String, mailbox: String, asked: Int) {
    let (word, spelling) = ("\(mailbox)@verbena.com", "\(mailbox).verbena.com")
    let learned = [LearnedWord(canonical: word, observedMisspellings: [spelling])]
    let text = "Open \(before)\(spelling)"
    #expect(LearnedWordCandidates.questions(for: text, learned: learned).count == asked)
    #expect(LearnedWordCandidates.checkerWouldAsk(about: spelling, for: word, in: []))
  }

  @Test(
    "#5632: a full name cut to its initial is found, also when the surname was misheard",
    arguments: [
      ("Write to Priya Shaw at northwind.com", "priyashaw", "pshah", true),
      ("Write to Christopher Lee at northwind.com", "christopherlee", "clee", true),
      ("Write to Christopher Lee at northwind.com", "christopherlee", "c.lee", true),
      // another person
      ("Write to Priya Shaw at northwind.com", "priyashaw", "bruno", false),
      ("Write to Christopher Lee at northwind.com", "christopherlee", "csilva", false),
    ])
  func fixedToTheInitial(text: String, old: String, new: String, isAsked: Bool) {
    let learned = [
      LearnedWord(
        canonical: new + "@northwind.com", observedMisspellings: [old + "@northwind.com"])
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(questions.map(\.word) == (isAsked ? [new + "@northwind.com"] : []))
  }

  @Test(
    "#5632: a fixed full name is found as each engine and language writes it",
    arguments: [
      ("Write to John O'Brien at gmail.com", "johnobrien", "jobrien"),
      ("Write to Mary Smith-Jones at gmail.com", "marysmith-jones", "mjones"),
      ("Escribe a John Smith arroba gmail punto com", "johnsmith", "jsmith"),
      ("Escribe a José Núñez arroba gmail.com", "josenunez", "jnunez"),
      ("Schreib an Lena Müller ät gmail.com", "lenamueller", "lmueller"),
      ("Escribe a ventas arroba gmail punto com", "ventas", "venta"),
      // the second fix of one address
      ("Write to John Smith at gmail.com", "john.smith", "jsmith"),
    ])
  func fixedNameInEachForm(text: String, old: String, new: String) {
    let learned = [
      LearnedWord(canonical: new + "@gmail.com", observedMisspellings: [old + "@gmail.com"])
    ]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(questions.map(\.word) == [new + "@gmail.com"])
  }

  @Test(
    "#5632: a full name fixed to its initial is found after the at-word of every language",
    arguments: InverseTextNormalizer.addressWordPairs.keys.sorted())
  func fixedInitialAfterEachAtWord(atWord: String) {
    let learned = [
      LearnedWord(
        canonical: "vnovak@seznam.cz", observedMisspellings: ["vladimirnovak@seznam.cz"])
    ]
    let questions = LearnedWordCandidates.questions(
      for: "Piši Vladimír Novák \(atWord) seznam.cz", learned: learned)
    #expect(questions.map(\.word) == ["vnovak@seznam.cz"])
  }

  @Test(
    "#5632: an old address inside a longer name or a longer website is another address",
    arguments: [
      ("Write to Bob John Smith at gmail.com", "johnsmith", false),
      ("Write to John Q. Smith at gmail.com", "smith", false),
      ("Write to Bruno van Smith at gmail.com", "smith", false),
      ("Write to John Smith at gmail dot com dot br", "johnsmith", false),
      ("Write to johnsmith@gmail.com dot br", "johnsmith", false),
      ("Write to Bob, John Smith at gmail.com", "johnsmith", true),
      ("Write to Bob johnsmith@gmail.com", "johnsmith", true),
      ("Will John Smith at gmail.com reply?", "johnsmith", true),
      ("Send it to Will John Smith at gmail.com", "johnsmith", false),
      ("Escribe a juan punto smith arroba gmail.com", "smith", false),
      ("With John Smith at gmail.com point your cursor there", "johnsmith", true),
      ("Escreva para John Smith arroba gmail.com ponto de interrogação", "johnsmith", true),
    ])
  func oldAddressInsideALongerOne(text: String, old: String, isAsked: Bool) {
    let fixed = String(old.dropLast(2)) + "yth@gmail.com"
    let learned = [LearnedWord(canonical: fixed, observedMisspellings: [old + "@gmail.com"])]
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(questions.map(\.word) == (isAsked ? [fixed] : []))
  }

  @Test("#5620: an address after the word plus is still asked about")
  func addressAfterPlus() {
    let learned = [
      LearnedWord(canonical: "hello@enviouslabs.co", observedMisspellings: ["hello@nbslabs.co"])
    ]
    let text = "send it to John plus hello at nbslabs.co"
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(Self.spots(text, questions) == ["hello at nbslabs.co->hello@enviouslabs.co"])
  }

  @Test("#5620: a misspelling of an address that is not itself an address is still searched")
  func wordsTaughtForAnAddress() {
    let learned = [
      LearnedWord(canonical: "kamil@northwind.com", observedMisspellings: ["northwind mail"])
    ]
    let text = "send it to northwind mail today"
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(Self.spots(text, questions) == ["northwind mail->kamil@northwind.com"])
  }

  @Test("#5620: a saved fix to an ordinary word is searched only as it was taught")
  func addressAliasOfAnOrdinaryWord() {
    let learned = [LearnedWord(canonical: "Northwind", observedMisspellings: ["north@wind.co"])]
    let text = "north at wind.co or north@wind.co"
    let questions = LearnedWordCandidates.questions(for: text, learned: learned)
    #expect(Self.spots(text, questions) == ["north@wind.co->Northwind"])
  }

  // MARK: - #3518: a learned phrase that contains another learned word

  /// The founder's dictionary on 2026-10-07: `Saurabh` learned from several misspellings, then
  /// `Saurabhav` learned from `Saurabh A V`, the text the word check itself had produced.
  private static let founder = [
    LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab", "Sarub", "Sorob"]),
    LearnedWord(canonical: "Saurabhav", observedMisspellings: ["Saurabh A V", "Sarov A V"]),
  ]
  private static let founderKnown = ["Saurabh", "Saurabhav"]

  private static func spots(_ text: String, _ questions: [LearnedWordCheckQuestion]) -> [String] {
    questions.map { "\(text[$0.range])->\($0.word)" }
  }

  @Test("#3518: a misspelling of the inner word inside a learned phrase is asked about")
  func composedAliasIsAsked() {
    let text = "My username is Sarab A V."
    let questions = LearnedWordCandidates.questions(
      for: text, learned: Self.founder, knownSpellings: Self.founderKnown)
    #expect(Self.spots(text, questions) == ["Sarab A V->Saurabhav", "Sarab->Saurabh"])
  }

  @Test("#3518: the learned phrase spelled with the user's own word is asked about")
  func literalPhraseContainingKnownWord() {
    let text = "My username is Saurabh A V."
    let questions = LearnedWordCandidates.questions(
      for: text, learned: Self.founder, knownSpellings: Self.founderKnown)
    #expect(Self.spots(text, questions) == ["Saurabh A V->Saurabhav"])
  }

  @Test("#3518: the inner word alone still gets only its own fix")
  func innerWordAlone() {
    let text = "Sarab will review it."
    let questions = LearnedWordCandidates.questions(
      for: text, learned: Self.founder, knownSpellings: Self.founderKnown)
    #expect(Self.spots(text, questions) == ["Sarab->Saurabh"])
    #expect(
      LearnedWordCandidates.questions(
        for: "Saurabh will review it.", learned: Self.founder, knownSpellings: Self.founderKnown
      ).isEmpty)
  }

  @Test("#3518: different spacing around the phrase is not the learned phrase")
  func spacingMustMatch() {
    let text = "My username is Sarab AV."
    let questions = LearnedWordCandidates.questions(
      for: text, learned: Self.founder, knownSpellings: Self.founderKnown)
    #expect(Self.spots(text, questions) == ["Sarab->Saurabh"])
  }

  @Test("#3518: punctuation and repeated spaces inside the phrase are kept exactly")
  func punctuationAndSpacingKept() {
    let learned = [
      LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab"]),
      LearnedWord(canonical: "SaurabhTeam", observedMisspellings: ["Saurabh, team", "Saurabh  crew"]),
    ]
    let comma = "Thanks Sarab, team."
    #expect(
      Self.spots(comma, LearnedWordCandidates.questions(for: comma, learned: learned))
        == ["Sarab, team->SaurabhTeam", "Sarab->Saurabh"])
    let doubled = "Thanks Sarab  crew."
    #expect(
      Self.spots(doubled, LearnedWordCandidates.questions(for: doubled, learned: learned))
        == ["Sarab  crew->SaurabhTeam", "Sarab->Saurabh"])
    let single = "Thanks Sarab crew."
    #expect(
      Self.spots(single, LearnedWordCandidates.questions(for: single, learned: learned))
        == ["Sarab->Saurabh"])
  }

  @Test("#3518: a two-word learned word inside a phrase works, overlapping words never both change")
  func multiWordAndOverlappingInnerWords() {
    let learned = [
      LearnedWord(canonical: "Envious", observedMisspellings: ["envy us"]),
      LearnedWord(canonical: "Envious Labs", observedMisspellings: ["envious laps"]),
      LearnedWord(canonical: "EnviousLabsStudio", observedMisspellings: ["Envious Labs studio"]),
    ]
    let multi = "Made by envious laps studio."
    #expect(
      Self.spots(multi, LearnedWordCandidates.questions(for: multi, learned: learned))
        == ["envious laps studio->EnviousLabsStudio", "envious laps->Envious Labs"])
    let inner = "Made by envy us Labs studio."
    #expect(
      Self.spots(inner, LearnedWordCandidates.questions(for: inner, learned: learned))
        == ["envy us Labs studio->EnviousLabsStudio", "envy us->Envious"])
    let both = "Made by envy us laps studio."
    #expect(
      Self.spots(both, LearnedWordCandidates.questions(for: both, learned: learned))
        == ["envy us laps->Envious Labs", "envy us->Envious"],
      "the phrase needs both words changed at once, which never happens; Envious Labs' own alias composes")
  }

  @Test("#3518: text the expansion put there earns no exemption, and partial overlaps stay blocked")
  func exemptionNeedsTheRetainedInnerWord() {
    // Replacing Alpha by its learned alias Beta must not exempt a settled Beta.
    let learned = [
      LearnedWord(canonical: "Alpha", observedMisspellings: ["Beta"]),
      LearnedWord(canonical: "AlphaX", observedMisspellings: ["Alpha X"]),
    ]
    #expect(
      LearnedWordCandidates.questions(
        for: "We ship Beta X today.", learned: learned, knownSpellings: ["Beta"]
      ).isEmpty)
    #expect(
      Self.spots(
        "We ship Beta X today.",
        LearnedWordCandidates.questions(for: "We ship Beta X today.", learned: learned))
        == ["Beta X->AlphaX", "Beta->Alpha"],
      "control: without the settled Beta the composed phrase is asked")
    // A known word that only partly overlaps the phrase still blocks it.
    let partial = "My username is Saurabh A V Corp."
    #expect(
      Self.spots(
        partial,
        LearnedWordCandidates.questions(
          for: partial, learned: Self.founder, knownSpellings: Self.founderKnown + ["V Corp"]))
        == [])
    // The whole phrase spelled as a known word is final, as before (#3105).
    #expect(
      LearnedWordCandidates.questions(
        for: "My username is Saurabh A V.", learned: Self.founder,
        knownSpellings: Self.founderKnown + ["Saurabh A V"]
      ).isEmpty)
  }

  @Test("#3518: with a budget of one the longer fix is the one asked")
  func budgetPrefersTheLongerFix() {
    let text = "My username is Sarab A V."
    let questions = LearnedWordCandidates.questions(
      for: text, learned: Self.founder, maxSpots: 1, knownSpellings: Self.founderKnown)
    #expect(Self.spots(text, questions) == ["Sarab A V->Saurabhav"])
    let search = LearnedWordCandidates.search(
      for: text, learned: Self.founder, maxSpots: 1, knownSpellings: Self.founderKnown)
    #expect(search.composed == 1)
    #expect(search.truncated == 1)
  }

  @Test("#3518: at most 32 spellings per phrase, chosen the same way whatever the word order")
  func variantCapIsDeterministic() {
    let aliases = (0..<40).map { String(format: "a%02d", $0) }
    let inner = LearnedWord(canonical: "Inner", observedMisspellings: aliases.reversed())
    let outer = LearnedWord(canonical: "InnerX", observedMisspellings: ["Inner X"])
    for learned in [[inner, outer], [outer, inner]] {
      // The phrase as taught, then 31 replacements in byte order: a00 ... a30.
      #expect(
        LearnedWordCandidates.questions(for: "say a30 X now", learned: learned)
          .contains { $0.word == "InnerX" })
      #expect(
        !LearnedWordCandidates.questions(for: "say a31 X now", learned: learned)
          .contains { $0.word == "InnerX" })
    }
  }

  @Test("#3518: two entries for one word pool their misspellings")
  func duplicateCanonicalsMerge() {
    let learned = [
      LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab"]),
      LearnedWord(canonical: "saurabh", observedMisspellings: ["Sorob"]),
      LearnedWord(canonical: "Saurabhav", observedMisspellings: ["Saurabh A V"]),
    ]
    for text in ["Hi Sarab A V.", "Hi Sorob A V."] {
      #expect(
        LearnedWordCandidates.questions(for: text, learned: learned)
          .contains { $0.word == "Saurabhav" })
    }
  }

  @Test("#3518: a phrase found only as taught counts as not composed")
  func composedCount() {
    let search = LearnedWordCandidates.search(
      for: "Hi Saurabh A V and Sarab A V.", learned: Self.founder,
      knownSpellings: Self.founderKnown)
    #expect(search.questions.filter { $0.word == "Saurabhav" }.count == 2)
    #expect(search.composed == 1)
    #expect(search.truncated == 0)
  }

  @Test("#3518: a learned word with punctuation inside a learned phrase is found (Codex diff review r1)")
  func punctuatedInnerWord() {
    let learned = [
      LearnedWord(canonical: "C++", observedMisspellings: ["see plus plus"]),
      LearnedWord(canonical: "cppav", observedMisspellings: ["C++ A V"]),
    ]
    let misheard = "Ping see plus plus A V today."
    #expect(
      Self.spots(misheard, LearnedWordCandidates.questions(for: misheard, learned: learned))
        == ["see plus plus A V->cppav", "see plus plus->C++"])
    let literal = "Ping C++ A V today."
    #expect(
      Self.spots(
        literal, LearnedWordCandidates.questions(for: literal, learned: learned, knownSpellings: ["C++"]))
        == ["C++ A V->cppav"])
  }

  @Test("#3518: a phrase of many overlapping learned words builds at most 32 spellings (Codex diff review r1)")
  func overlappingWordsStayBounded() {
    let phrase = Array(repeating: "ha", count: 28).joined(separator: " ")
    let variants = LearnedWordCandidates.variants(
      of: phrase, owner: "Laugh", misspellings: ["ha ha": ["ha"], "laugh": [phrase]])
    #expect(variants.count == 32)
    #expect(variants.first?.text == phrase)
  }

  @Test("#3518: inner learned words are found by the matcher's own word edges (Codex diff review r2)")
  func innerWordsUseTheMatchersWordEdges() {
    // A word joined to the next by punctuation, not a space.
    let slash = [
      LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab"]),
      LearnedWord(canonical: "TeamHandle", observedMisspellings: ["Saurabh/team A V"]),
    ]
    let misheard = "Ping Sarab/team A V now."
    #expect(
      Self.spots(misheard, LearnedWordCandidates.questions(for: misheard, learned: slash))
        == ["Sarab/team A V->TeamHandle", "Sarab->Saurabh"])
    let literal = "Ping Saurabh/team A V now."
    #expect(
      Self.spots(
        literal,
        LearnedWordCandidates.questions(for: literal, learned: slash, knownSpellings: ["Saurabh"]))
        == ["Saurabh/team A V->TeamHandle"])
    // Two learned words that overlap inside the phrase: both are kept, so both settled
    // spellings are exempt where the phrase holds them as written.
    let overlap = [
      LearnedWord(canonical: "C", observedMisspellings: ["see"]),
      LearnedWord(canonical: "C++", observedMisspellings: ["see plus plus"]),
      LearnedWord(canonical: "cppav", observedMisspellings: ["C++ A V"]),
    ]
    let text = "Ping C++ A V today."
    #expect(
      Self.spots(
        text,
        LearnedWordCandidates.questions(for: text, learned: overlap, knownSpellings: ["C", "C++"]))
        == ["C++ A V->cppav"])
  }

  @Test("#3518: a phrase that is itself another learned word is not rebuilt from that word")
  func wholePhraseIsNotAnInnerWord() {
    let learned = [
      LearnedWord(canonical: "Envious Labs", observedMisspellings: ["envious laps"]),
      LearnedWord(canonical: "EnviousSales", observedMisspellings: ["Envious Labs"]),
    ]
    let text = "Invoices for envious laps today."
    #expect(
      Self.spots(text, LearnedWordCandidates.questions(for: text, learned: learned))
        == ["envious laps->Envious Labs"])
    #expect(
      LearnedWordCandidates.questions(
        for: "Invoices for Envious Labs today.", learned: learned,
        knownSpellings: ["Envious Labs", "EnviousSales"]
      ).isEmpty)
  }

  @Test("#3518: a phrase with no space expands; a phrase holding its own word does not (second-pass review)")
  func phrasesWithoutSpacesAndSelfWords() {
    let slash = [
      LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab"]),
      LearnedWord(canonical: "TeamName", observedMisspellings: ["Saurabh/team"]),
    ]
    #expect(
      Self.spots("Ping Sarab/team.", LearnedWordCandidates.questions(for: "Ping Sarab/team.", learned: slash))
        == ["Sarab/team->TeamName", "Sarab->Saurabh"])
    // Two fixes to one word keep the shorter span (#3105), so the phrase taught for its own
    // word is not rebuilt: the answer does not depend on the question budget.
    let selfWord = [LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab", "Saurabh A V"])]
    for budget in [1, 16] {
      #expect(
        Self.spots(
          "Hi Sarab A V.",
          LearnedWordCandidates.questions(for: "Hi Sarab A V.", learned: selfWord, maxSpots: budget))
          == ["Sarab->Saurabh"])
    }
  }

  @Test("#3518: a spot reachable as taught counts as taught whatever the alias order (second-pass review)")
  func composedCountIgnoresAliasOrder() {
    for outer in [["Saurabh A V", "Sarab A V"], ["Sarab A V", "Saurabh A V"]] {
      let learned = [
        LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab"]),
        LearnedWord(canonical: "Saurabhav", observedMisspellings: outer),
      ]
      let search = LearnedWordCandidates.search(for: "Hi Sarab A V.", learned: learned)
      #expect(search.questions.contains { $0.word == "Saurabhav" })
      #expect(search.composed == 0)
    }
  }

  @Test("#3518: at the budget, a same-word phrase never displaces that word's shorter fix (Codex diff review r4)")
  func sameWordShorterFixKeepsItsPlace() {
    let learned = [LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab", "Sarab A V"])]
    let text = "Hi Sarab A V."
    for budget in [1, 16] {
      #expect(
        Self.spots(text, LearnedWordCandidates.questions(for: text, learned: learned, maxSpots: budget))
          .first == "Sarab->Saurabh")
    }
  }

  @Test("#3518: a word's discarded longer alias never crowds out a containing fix (Codex diff review r5)")
  func wordsRankBySurvivingSpan() {
    let learned = [
      LearnedWord(canonical: "Saurabh", observedMisspellings: ["Sarab", "Sarab A V account"]),
      LearnedWord(canonical: "Handle", observedMisspellings: ["Sarab A V"]),
    ]
    let text = "Hi Sarab A V account."
    #expect(
      Self.spots(text, LearnedWordCandidates.questions(for: text, learned: learned, maxSpots: 1))
        == ["Sarab A V->Handle"])
  }
}
