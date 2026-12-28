import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing

/// #3105: the learned-word check changes only what an installed checker
/// approves, and leaves the text exactly as it arrived on every failure.
@Suite("Learned word check step (#3105)", .tags(.productOutcome))
@MainActor
struct LearnedWordCheckStepTests {
  private struct Checker: LearnedWordChecking {
    enum Mode {
      case approveWord(String)
      case approveNone, approveAll, fail, dropOne, cancelled, hangIgnoringCancellation
      /// Approves every place, this word with the higher score.
      case prefer(String)
    }
    let mode: Mode
    var armName: String { "fake" }
    var scoresAreComparable: Bool { if case .prefer = mode { true } else { false } }
    struct Failure: Error {}
    func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision]
    {
      switch mode {
      case .fail: throw Failure()
      case .cancelled: throw CancellationError()
      case .hangIgnoringCancellation:
        // Busy-waits two seconds and ignores cancellation, like a wedged model call.
        let end = Date().addingTimeInterval(2)
        while Date() < end { await Task.yield() }
        return questions.map { .init(questionID: $0.id, approved: true) }
      case .approveNone: return questions.map { .init(questionID: $0.id, approved: false) }
      case .approveAll: return questions.map { .init(questionID: $0.id, approved: true) }
      case .dropOne: return questions.dropFirst().map { .init(questionID: $0.id, approved: true) }
      case .approveWord(let spot):
        return questions.map {
          .init(questionID: $0.id, approved: String($0.sentence[$0.range]) == spot)
        }
      case .prefer(let word):
        return questions.map {
          .init(questionID: $0.id, approved: true, score: $0.word == word ? 2 : 1)
        }
      }
    }
  }

  private let tuist = CustomWord(
    canonical: "Tuist", aliases: ["toast"], learnedAliases: ["toast"],
    learnedAt: Date(timeIntervalSince1970: 1_790_000_000))
  private let twin = "The plot twist surprised me more than the day toast regenerated my project."

  private func step(_ mode: Checker.Mode?, words: [CustomWord]? = nil) -> LearnedWordCheckStep {
    let step = LearnedWordCheckStep()
    step.correctorVocabulary = CorrectorVocabulary(terms: words ?? [tuist], generation: 1)
    step.checker = { mode.map { Checker(mode: $0) } }
    step.wordCorrectionEnabled = true
    return step
  }

  private func run(_ step: LearnedWordCheckStep, _ text: String) async throws -> String {
    try await step.process(TextProcessingContext(text: text, language: "en")).text
  }

  @Test("turning learned fixes off keeps saved corrections and asks no checker")
  func fixingSwitchKeepsSavedCorrections() async throws {
    let saved = CustomWord(canonical: "Mise", aliases: ["meez", "mease"], learnedAliases: ["mease"])
    let microphone = CustomWord(canonical: "Microphone X", aliases: ["microphone"])
    let learnedMicrophones = CustomWord(
      canonical: "Stereo Array", aliases: ["microphones"], learnedAliases: ["microphones"],
      learnedAt: Date(timeIntervalSince1970: 1))
    let vocabulary = CorrectorVocabulary(terms: [tuist, saved, microphone, learnedMicrophones], generation: 1)
    let wordCorrection = WordCorrectionStep()
    wordCorrection.wordCorrectionEnabled = true
    wordCorrection.correctorVocabulary = vocabulary
    let learnedCheck = step(nil, words: vocabulary.terms)
    var asked = 0
    learnedCheck.checker = {
      asked += 1
      return Checker(mode: .approveAll)
    }
    let runner = TextProcessingRunner(telemetry: .silent)
    let input = "I checked toast and meez today."
    let steps: [any TextProcessingStep] = [wordCorrection, learnedCheck]

    let on = try await runner.run(
      rawText: input, evidence: .locked("en"), targetAppName: nil, steps: steps,
      frozenCorrectorVocabulary: vocabulary, fixLearnedWords: true)
    #expect(on.context.text == "I checked Tuist and Mise today.")
    #expect(asked == 1)

    let off = try await runner.run(
      rawText: input, evidence: .locked("en"), targetAppName: nil, steps: steps,
      frozenCorrectorVocabulary: vocabulary, fixLearnedWords: false)
    #expect(off.context.text == "I checked toast and Mise today.")
    #expect(asked == 1)
    #expect(off.context.frozenCorrectorVocabulary?.terms.first?.aliases == ["meez"])

    let protected = try await runner.run(
      rawText: "Two microphones on the desk.", evidence: .locked("en"), targetAppName: nil,
      steps: steps, frozenCorrectorVocabulary: vocabulary, fixLearnedWords: false)
    #expect(protected.context.text == "Two microphones on the desk.")
    #expect(asked == 1)
  }

  @Test("asks for the dictionary model once and reports its identity; without it the text stays")
  func identityAndNoChecker() async throws {
    let s = step(nil)
    var recorded: [LearnedCheckTerminalFacts] = []
    s.recordTerminalFacts = { _, facts in recorded.append(facts) }
    var context = TextProcessingContext(text: twin, language: "en")
    context.takeID = "take-1"
    #expect(try await s.process(context).text == twin)
    #expect(s.lastOutcome?.fallbackReason == .noChecker)
    var asked = 0
    // The real model's identity; with no model file it cannot answer, so the text stays too.
    let judge = DictionaryJudge(resourceURL: nil)
    s.checker = {
      asked += 1
      return judge
    }
    #expect(try await s.process(context).text == twin)
    #expect(asked == 1)
    #expect(recorded.map(\.checkerIdentity) == [nil, "dj-1"])
    #expect(recorded.map(\.checkerStatus) == ["no_checker", "ran"])
  }

  @Test("only the approved spot changes; the everyday twin stays")
  func approvedSpotOnly() async throws {
    let s = step(.approveWord("toast"))
    #expect(s.isEnabled)
    #expect(
      try await run(s, twin)
        == "The plot twist surprised me more than the day Tuist regenerated my project.")
    #expect(s.lastOutcome?.applied == 1 && s.lastOutcome?.fallbackReason == nil)
  }

  @Test("a checker that rejects everything changes nothing")
  func rejectAll() async throws {
    let s = step(.approveNone)
    #expect(try await run(s, twin) == twin)
    #expect(s.lastOutcome?.applied == 0 && (s.lastOutcome?.flagged ?? 0) >= 1)
  }

  @Test("a checker error leaves the text unchanged and says why")
  func checkerError() async throws {
    let s = step(.fail)
    #expect(try await run(s, twin) == twin)
    #expect(s.lastOutcome?.fallbackReason == .checkerError)
  }

  @Test("an answer missing a decision is not trusted at all")
  func malformedAnswer() async throws {
    let s = step(.dropOne)
    #expect(try await run(s, twin) == twin)
    #expect(s.lastOutcome?.fallbackReason == .malformedAnswer)
  }

  @Test("a vocabulary with no learned word keeps the step off")
  func noLearnedWords() async throws {
    let s = step(.approveWord("toast"), words: [CustomWord(canonical: "Tuist", aliases: ["toast"])])
    #expect(s.isEnabled == false)
  }

  /// #3339 (founder 2026-09-30): the shipped Claude entry answers "clod"/"clawed"
  /// through this step for every user from the first dictation, but only on a
  /// take whose text holds one of them.
  @Test("the shipped dictionary turns the step on only for a take with clawed or clod")
  func shippedClaudeIsAsked() async throws {
    let shipped = CustomWordsManager.builtinDefaults.map(\.word)
    let yes = step(.approveWord("clawed"), words: shipped)
    #expect(yes.isEnabled == false)
    #expect(yes.isEnabled(for: TextProcessingContext(text: "I asked clawed.", language: "en")))
    #expect(
      yes.isEnabled(for: TextProcessingContext(text: "I asked Claude.", language: "en")) == false)
    #expect(try await run(yes, "I asked clawed to write it.") == "I asked Claude to write it.")
    #expect(yes.lastOutcome?.applied == 1)

    let no = step(.approveNone, words: shipped)
    #expect(try await run(no, "The cat clawed the sofa.") == "The cat clawed the sofa.")
    #expect(no.lastOutcome?.flagged == 1)
  }

  @Test("the take's frozen vocabulary wins over a later broadcast")
  func frozenVocabularyWins() async throws {
    let s = step(.approveWord("toast"), words: [])
    var context = TextProcessingContext(text: twin, language: "en")
    context.frozenCorrectorVocabulary = CorrectorVocabulary(terms: [tuist], generation: 7)
    #expect(
      try await s.process(context).text
        == "The plot twist surprised me more than the day Tuist regenerated my project.")
  }

  @Test("the take's counts reach its terminal facts; no take id records nothing")
  func terminalFactsPerTake() async throws {
    let s = step(.approveWord("toast"))
    var recorded: [(String, LearnedCheckTerminalFacts)] = []
    s.recordTerminalFacts = { recorded.append(($0, $1)) }
    var context = TextProcessingContext(text: twin, language: "en")
    context.takeID = "take-1"
    _ = try await s.process(context)
    #expect(recorded.count == 1 && recorded.first?.0 == "take-1")
    #expect(recorded.first?.1.applied == 1 && recorded.first?.1.arm == "fake")
    #expect(recorded.first?.1.fallbackReason == nil)
    _ = try await s.process(TextProcessingContext(text: twin, language: "en"))
    #expect(recorded.count == 1, "recovery and file import have no take and record nothing")
  }

  @Test("a checker cancelled by the step cap is reported as a deadline, text unchanged")
  func deadlineIsItsOwnReason() async throws {
    let s = step(.cancelled)
    #expect(try await run(s, twin) == twin)
    #expect(s.lastOutcome?.fallbackReason == .deadline)
  }

  @Test("Dictionary off: the step is off even with a checker installed")
  func dictionaryOffDisablesTheStep() async throws {
    let s = step(.approveWord("toast"))
    s.wordCorrectionEnabled = false
    #expect(s.isEnabled == false)
  }

  @Test("a checker that ignores cancellation cannot hold the take past the step's deadline")
  func deadlineDoesNotWaitForTheChecker() async throws {
    let s = step(.hangIgnoringCancellation)
    s.answerDeadline = .milliseconds(100)
    let start = ContinuousClock.now
    #expect(try await run(s, twin) == twin)
    #expect(ContinuousClock.now - start < .milliseconds(1000))
    #expect(s.lastOutcome?.fallbackReason == .deadline)
  }

  /// #3518 (founder live test 2026-10-07): the word check turned "Sarab A V" into
  /// "Saurabh A V", the founder fixed it to "Saurabhav", and that fix never fired again
  /// because the recogniser keeps writing "Sarab A V".
  @Test("#3518: a learned phrase fires through a misspelling of the learned word inside it")
  func composedPhraseThroughTheStep() async throws {
    let learnedAt = Date(timeIntervalSince1970: 1_790_000_000)
    let words = [
      CustomWord(
        canonical: "Saurabh", aliases: ["Sarab", "Sarub"], learnedAliases: ["Sarab", "Sarub"],
        learnedAt: learnedAt),
      CustomWord(
        canonical: "Saurabhav", aliases: ["Saurabh A V"], learnedAliases: ["Saurabh A V"],
        learnedAt: learnedAt),
    ]
    let s = step(.approveAll, words: words)
    #expect(try await run(s, "My username is Sarab A V.") == "My username is Saurabhav.")
    #expect(s.lastOutcome?.applied == 1)
    #expect(s.lastOutcome?.composed == 1)
    #expect(try await run(s, "My username is Saurabh A V.") == "My username is Saurabhav.")
    #expect(try await run(s, "Sarab will review it.") == "Saurabh will review it.")
  }

  // MARK: - #5716: a name that only gains its letter marks

  private let jose = CustomWord(
    canonical: "José", aliases: ["Jose"], learnedAliases: ["Jose"],
    learnedAt: Date(timeIntervalSince1970: 1_790_000_000))

  private let muller = CustomWord(
    canonical: "Müller", aliases: ["Muller"], learnedAliases: ["Muller"],
    learnedAt: Date(timeIntervalSince1970: 1_790_000_000))

  /// The steps from the learned check to the accents, in the order of `LimbSteps.orderedChain`.
  private func accentChain(
    _ check: LearnedWordCheckStep, _ said: String, language: String = "en",
    accents: LearnedAccentStep = LearnedAccentStep(), takeID: String? = nil
  ) async throws -> String {
    let fillers = FillerRemovalStep()
    fillers.fillerRemovalEnabled = true
    let cleanup = InverseTextNormalizationStep(deadlines: .unbounded)
    cleanup.spokenPunctuation.enabled = true
    return try await TextProcessingRunner(telemetry: .silent).run(
      rawText: said, evidence: .locked(language), targetAppName: nil,
      steps: [check, fillers, cleanup, accents], takeID: takeID
    ).context.text
  }

  @Test(
    "an accent place changes whatever the model does; no model or another language, as before",
    arguments: [
      (Checker.Mode.approveNone, "en", "Ask José about toast."),
      (.hangIgnoringCancellation, "en", "Ask José about toast."),
      (.fail, "en", "Ask José about toast."), (.dropOne, "en", "Ask José about toast."),
      (.approveAll, "en", "Ask José about Tuist."), (.approveAll, "de", "Ask José about Tuist."),
      (.approveNone, "de", "Ask Jose about toast."), (nil, "en", "Ask Jose about toast."),
    ] as [(Checker.Mode?, String, String)])
  private func accentPlace(mode: Checker.Mode?, language: String, expected: String) async throws {
    let s = step(mode, words: [jose, tuist])
    s.answerDeadline = .milliseconds(100)
    #expect(try await accentChain(s, "Ask Jose about toast.", language: language) == expected)
  }

  @Test("accent places are not asked and are counted on their own")
  func accentCounts() async throws {
    let s = step(.approveNone, words: [jose, tuist])
    var recorded: LearnedCheckTerminalFacts?
    s.recordTerminalFacts = { _, facts in recorded = facts }
    let accents = LearnedAccentStep()
    var applied = 0
    accents.recordApplied = { _, count in applied = count }
    let said = String(repeating: "Ask Jose. ", count: 17) + String(repeating: "toast ", count: 20)
    _ = try await accentChain(s, said, accents: accents, takeID: "take-1")
    #expect(applied == 17 && recorded?.flagged == 16)
  }

  @Test("a word that a hard swap wrote gains no marks")
  func hardSwapKeepsItsSpelling() async throws {
    var context = TextProcessingContext(text: "Ask Jose about San Jose", language: "en")
    context.learnLanguage = "en"
    context.hardSwapRanges = [15..<23]
    context = try await step(.approveNone, words: [jose]).process(context)
    context.cleanupRoute = .english
    #expect(try await LearnedAccentStep().process(context).text == "Ask José about San Jose")
  }

  @Test(
    "a name inside an address, tag, handle or path stays plain, and only that one",
    arguments: [
      ("My email is Jose at Gmail.com", "My email is jose@gmail.com"),
      ("My email is Jose at Gmail dot com", "My email is Jose@Gmail.com"),
      ("My email is Jose at uh Gmail.com", "My email is jose@gmail.com"),
      ("and Jose underscoresmith at northwind.com", "and jose_smith@northwind.com"),
      ("Jose's email is jose at gmail dot com", "José's email is jose@gmail.com"),
      ("Visit Jose dot uh com", "Visit Jose.com"),
      ("Follow hash sign Jose", "Follow #Jose"),
      ("Open folder slash uh Jose", "Open folder/Jose"),
      ("My username is Jose underscore", "My username is Jose_"),
      ("Use Jose backslash", "Use Jose\\"),
      ("Ask Jose to post under #José", "Ask José to post under #José"),
      ("I met Jose, not @Jose", "I met José, not @Jose"),
      ("I met Jose at the office", "I met José at the office"),
      ("Ask Joan uh Miro to call", "Ask Joan Miró to call"),
    ])
  func addressChain(said: String, expected: String) async throws {
    let miro = CustomWord(
      canonical: "Joan Miró", aliases: ["Joan Miro"], learnedAliases: ["Joan Miro"],
      learnedAt: Date(timeIntervalSince1970: 1_790_000_000))
    #expect(try await accentChain(step(.approveNone, words: [jose, miro]), said) == expected)
  }

  @Test(
    "the model decides an unsure mark at its own place in the finished text, never in an address",
    arguments: [
      (.approveAll, "My address is jose at gmail.com", "My address is jose@gmail.com"),
      (.approveAll, "Ask Muller, muller at gmail.com", "Ask Müller, muller@gmail.com"),
      (.approveAll, "Say hi to jose.", "Say hi to José."),
      (.approveNone, "Ask Muller about it", "Ask Muller about it"),
      (.dropOne, "Ask Muller about it", "Ask Muller about it"),
      (.fail, "Ask Muller about Jose", "Ask Muller about José"),
    ] as [(Checker.Mode, String, String)])
  private func unsureMark(mode: Checker.Mode, said: String, expected: String) async throws {
    let s = step(mode, words: [jose, muller])
    #expect(try await accentChain(s, said) == expected)
    #expect(s.lastOutcome?.flagged == 0)
  }

  @Test("the model is asked about 16 unsure marks; a late model is not waited for twice")
  func unsureMarkLimits() async throws {
    let many = String(repeating: "Ask Muller. ", count: 17)
    let written = try await accentChain(step(.approveAll, words: [muller]), many)
    #expect(written.components(separatedBy: "Müller").count == 17)
    let late = step(.hangIgnoringCancellation, words: [muller, tuist])
    late.answerDeadline = .milliseconds(100)
    var context = TextProcessingContext(text: "Ask Muller about toast", language: "en")
    context.learnLanguage = "en"
    context = try await late.process(context)
    #expect(context.learnedAccents != nil && context.learnedAccents?.checker == nil)
  }

  @Test("without the English clean-up only the model writes marks")
  func marksWithoutCleanup() async throws {
    var context = TextProcessingContext(text: "Hi Jose", language: "en")
    context.learnLanguage = "en"
    for (mode, expected) in [(Checker.Mode.approveAll, "Hi José"), (.approveNone, "Hi Jose")] {
      let checked = try await step(mode, words: [jose]).process(context)
      #expect(try await LearnedAccentStep().process(checked).text == expected)
    }
  }

  @Test("a number clean-up that ran out of time leaves every name as heard")
  func marksAfterLateCleanup() async throws {
    let late = InverseTextNormalizationStep(
      deadlines: .init(probe: { _, probe in await probe() }, work: { _, _ in nil }))
    let said = "Hi Jose, visit Jose dot com"
    let written = try await TextProcessingRunner(telemetry: .silent).run(
      rawText: said, evidence: .locked("en"), targetAppName: nil,
      steps: [step(.approveAll, words: [jose]), late, LearnedAccentStep()])
    #expect(written.context.text == said)
  }

  @Test("of two saved names with the same letters the model's higher score wins")
  func twoNamesWithTheSameLetters() async throws {
    let other = CustomWord(
      canonical: "Jòse", aliases: ["Jose"], learnedAliases: ["Jose"],
      learnedAt: Date(timeIntervalSince1970: 1_790_000_000))
    for word in ["José", "Jòse"] {
      let s = step(.prefer(word), words: [jose, other])
      #expect(try await accentChain(s, "say hi to jose") == "say hi to \(word)")
    }
  }
}
