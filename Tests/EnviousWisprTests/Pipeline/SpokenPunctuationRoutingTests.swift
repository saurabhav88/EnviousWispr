import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPostProcessing
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #2450: which takes the start-word spoken-punctuation pass runs on, and what the cleanup step reports
/// about it.
///
/// **Product Outcome.** When these fail a German, French, Spanish or Italian speaker's command is
/// ignored or applied to the wrong take, an English speaker's dictation changes, a hung pass shows the
/// user partly-cleaned text, or a snippet the user saved is damaged. Expectations are literal.
///
/// The real-chain rows drive each step's `process` in the production order from `LimbSteps.orderedChain`
/// and deliberately NOT through the runner: the runner skips a step that misses its wall-clock budget,
/// which makes a chain-level assertion load-dependent (the same reasoning `SnippetChainPlacementTests`
/// records).
@MainActor
@Suite("Spoken punctuation routing (#2450)", .tags(.productOutcome))
struct SpokenPunctuationRoutingTests {

  private static let on = SpokenPunctuationSettings(enabled: true, startWordOverrides: [:], englishPeriodWord: true)
  private static let off = SpokenPunctuationSettings.off

  private func ctx(
    _ text: String, language: String?, vetoed: Bool = false,
    source: DictationLanguageResolver.Resolution.Source? = nil
  ) -> TextProcessingContext {
    var context = TextProcessingContext(text: text, language: language)
    context.englishRulesVetoed = vetoed
    context.languageSource = source
    return context
  }

  private func step(
    _ settings: SpokenPunctuationSettings, lid: Bool = true
  ) -> InverseTextNormalizationStep {
    let step = InverseTextNormalizationStep(deadlines: .unbounded)
    step.spokenPunctuation = settings
    step.backendSupportsLID = lid
    return step
  }

  // MARK: - The routing table, as one pure function

  @Test(
    "A take that is not attempted reports why",
    arguments: [
      // (switch on, veto, language, expected status)
      (false, false, "de" as String?, SpokenPunctuationStatus.disabled),
      (false, true, "de", .disabled),
      (false, false, nil, .disabled),
      (true, true, "de", .unresolved),
      (true, false, nil, .unresolved),
      (true, false, "", .unresolved),
      (true, false, "und", .unresolved),
      (true, false, "nl", .unsupported),
      (true, false, "sv", .unsupported),
      (true, false, "en", .unsupported),
    ])
  func notAttempted(
    enabled: Bool, vetoed: Bool, language: String?, expected: SpokenPunctuationStatus
  ) {
    let plan = InverseTextNormalizationStep.punctuationPlan(
      language: language, englishVetoed: vetoed,
      settings: SpokenPunctuationSettings(enabled: enabled, startWordOverrides: [:], englishPeriodWord: true))
    #expect(plan.attemptLanguage == nil)
    #expect(plan.startWord == nil)
    #expect(plan.notAttemptedStatus == expected)
  }

  @Test(
    "An eligible take is attempted under its base language and that language's default word",
    arguments: [
      ("de", "de", "Diktiere"), ("de-DE", "de", "Diktiere"), ("DE", "de", "Diktiere"),
      ("fr", "fr", "Place"), ("fr_FR", "fr", "Place"),
      ("es", "es", "Añade"), ("es-419", "es", "Añade"), ("it", "it", "Metti"),
    ])
  func eligible(language: String, base: String, word: String) {
    let plan = InverseTextNormalizationStep.punctuationPlan(
      language: language, englishVetoed: false, settings: Self.on)
    #expect(plan.attemptLanguage == base)
    #expect(plan.startWord == word)
    #expect(plan.notAttemptedStatus == nil)
  }

  @Test("A valid override is the word that is matched")
  func overrideIsUsed() {
    let settings = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    #expect(
      InverseTextNormalizationStep.punctuationPlan(
        language: "de", englishVetoed: false, settings: settings
      ).startWord == "Sprich")
    #expect(
      InverseTextNormalizationStep.punctuationPlan(
        language: "fr", englishVetoed: false, settings: settings
      ).startWord == "Place", "another language keeps its default")
  }

  @Test(
    "An invalid override never widens matching: the default word is used instead",
    arguments: ["Punkt", "zwei Worte", "set3", "x", String(repeating: "a", count: 21)])
  func invalidOverrideFallsBackToTheDefault(word: String) {
    let settings = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": word], englishPeriodWord: true)
    let plan = InverseTextNormalizationStep.punctuationPlan(
      language: "de", englishVetoed: false, settings: settings)
    #expect(plan.attemptLanguage == "de")
    #expect(plan.startWord == "Diktiere")
  }

  @Test("A blank override is the choice of no start word and is planned as empty, not the default")
  func blankOverrideIsPlannedAsNoStartWord() {
    let settings = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": ""], englishPeriodWord: true)
    let plan = InverseTextNormalizationStep.punctuationPlan(
      language: "de", englishVetoed: false, settings: settings)
    #expect(plan.attemptLanguage == "de")
    #expect(plan.startWord == "")
    #expect(
      InverseTextNormalizationStep.punctuationPlan(
        language: "fr", englishVetoed: false, settings: settings
      ).startWord == "Place", "another language keeps its default")
  }

  @Test("The status vocabulary is closed and spelled as it is queried")
  func statusVocabulary() {
    #expect(
      Set(SpokenPunctuationStatus.allCases.map(\.rawValue)) == [
        "disabled", "unresolved", "unsupported", "ran_no_match", "rewrote", "timed_out",
      ])
  }

  @Test("Not attempted, matched nothing and abandoned stay three different answers")
  func outcomeMatrix() {
    let attempted = PunctuationPlan(
      attemptLanguage: "de", startWord: "Diktiere", notAttemptedStatus: nil)
    let skipped = PunctuationPlan(
      attemptLanguage: nil, startWord: nil, notAttemptedStatus: .unsupported)

    let notAttempted = InverseTextNormalizationStep.punctuationOutcome(
      plan: skipped, result: ITNWorkResult(text: "x", punctuationRulesFired: 3))
    #expect(notAttempted.status == .unsupported)
    #expect(notAttempted.rulesFired == nil)

    let none = InverseTextNormalizationStep.punctuationOutcome(
      plan: attempted, result: ITNWorkResult(text: "x", punctuationRulesFired: 0))
    #expect(none.status == .ranNoMatch)
    #expect(none.rulesFired == 0)

    let missing = InverseTextNormalizationStep.punctuationOutcome(
      plan: attempted, result: ITNWorkResult(text: "x", punctuationRulesFired: nil))
    #expect(missing.status == .ranNoMatch, "a pass that reported no count ran and matched nothing")
    #expect(missing.rulesFired == 0)

    let rewrote = InverseTextNormalizationStep.punctuationOutcome(
      plan: attempted, result: ITNWorkResult(text: "x", punctuationRulesFired: 2))
    #expect(rewrote.status == .rewrote)
    #expect(rewrote.rulesFired == 2)

    let abandoned = InverseTextNormalizationStep.punctuationOutcome(plan: attempted, result: nil)
    #expect(abandoned.status == .timedOut)
    #expect(abandoned.rulesFired == nil, "an abandoned run discards its count")

    let skippedAbandoned = InverseTextNormalizationStep.punctuationOutcome(
      plan: skipped, result: nil)
    #expect(skippedAbandoned.status == .unsupported, "no pass was attempted, so nothing timed out")
  }

  // MARK: - Through the step

  // #2450 integration contract: production routing must preserve this start-word rewrite and its
  // exact fired count when #1677 registers German. Move punctuation ownership exactly once;
  // do not weaken this test to accept a missed command when the selected route changes.
  @Test("A German take with the switch on rewrites the command and reports it")
  func germanRewrites() async throws {
    let step = step(Self.on)
    let out = try await step.process(
      ctx("Das ist gut Diktiere Punkt es geht weiter", language: "de-DE", source: .dictation))
    #expect(out.text == "Das ist gut. Es geht weiter")
    let run = try #require(step.lastRun)
    // #1677 registered German: the take runs the German language route, which owns the start-word
    // pass after its own passes; the rewrite and its count are unchanged.
    #expect(run.ran == true)
    #expect(run.skipReason == nil)
    #expect(run.changed == true)
    #expect(run.punctuationStatus == .rewrote)
    #expect(run.punctuationRulesFired == 1)
    #expect(run.punctuationLanguage == "de", "the base code, from the resolved language")
    #expect(run.punctuationResolutionSource == "dictation", "read from the context, never re-resolved")
  }

  @Test("The neutral subset runs first, then the commands")
  func neutralThenPunctuation() async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx("Frage B Bindestrich 2 Diktiere Punkt Code", language: "de"))
    #expect(out.text == "Frage B-2. Code")
    #expect(step.lastRun?.punctuationStatus == .rewrote)
  }

  @Test("With the switch off the neutral subset still runs and the command stays")
  func switchOffKeepsNeutralAndLeavesTheCommand() async throws {
    let step = step(Self.off)
    let out = try await step.process(ctx("Frage B Bindestrich 2 Diktiere Punkt Code", language: "de"))
    #expect(out.text == "Frage B-2 Diktiere Punkt Code")
    #expect(step.lastRun?.punctuationStatus == .disabled)
    #expect(step.lastRun?.punctuationRulesFired == nil)
  }

  @Test("A take with no command reports that it ran and matched nothing")
  func ranNoMatch() async throws {
    let step = step(Self.on)
    let input = "Das ist der springende Punkt und Punkt für Punkt"
    let out = try await step.process(ctx(input, language: "de"))
    #expect(out.text == input)
    #expect(step.lastRun?.punctuationStatus == .ranNoMatch)
    #expect(step.lastRun?.punctuationRulesFired == 0)
  }

  @Test(
    "Each language rewrites under its own word, and regional tags reach the same table",
    arguments: [
      ("fr", "c'est fini Place point", "c'est fini."),
      ("es", "hola Añade coma adiós", "hola, adiós"),
      ("it", "ciao Metti punto interrogativo", "ciao?"),
      ("de-DE", "alpha Diktiere Fragezeichen", "alpha?"),
      // #1677: pl and pt on their language route, ru on the neutral route. Each command word below is
      // also an address word the earlier neutral pass reads; `commandWordBesideAnAddress` pairs it.
      ("pl", "to koniec Dyktuj kropka", "to koniec."),
      ("pl", "lista Dyktuj dwukropek jabłka", "lista: jabłka"),
      ("ru", "это конец Вставить точка", "это конец."),
      ("ru", "список Вставить двоеточие яблоки", "список: яблоки"),
      ("ru", "как дела Вставить вопросительный знак", "как дела?"),
      ("pt-BR", "acabou Escreva ponto", "acabou."),
      ("pt", "a lista Escreva dois pontos maçãs", "a lista: maçãs"),
      ("pt", "tudo bem Escreva ponto de interrogação", "tudo bem?"),
    ])
  func languages(language: String, input: String, expected: String) async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx(input, language: language))
    #expect(out.text == expected)
    #expect(step.lastRun?.punctuationStatus == .rewrote)
  }

  /// #1677: an address that uses the same word as a command stays an address on the same route; a
  /// link that goes on in a spoken question mark is left whole, as the address pass leaves it.
  @Test(
    "A command word said inside an address stays an address",
    arguments: [
      ("pl", "adres jan kropka kowalski małpa gmail kropka com, a", "adres jan.kowalski@gmail.com, a", nil as String?),
      ("pl", "działa on na localhost dwukropek 3000 i", "działa on na localhost:3000 i", nil),
      ("ru", "теперь это olga собака mail точка ру, так что", "теперь это olga@mail.ru, так что", "non_english"),
      ("ru", "работает на localhost двоеточие 3000, и его", "работает на localhost:3000, и его", "non_english"),
      ("ru", "открой example точка ру слэш help вопросительный знак q", "открой example точка ру слэш help вопросительный знак q", "non_english"),
      ("pt", "agora é inês arroba exemplo ponto pt, por isso", "agora é inês@exemplo.pt, por isso", nil),
      ("pt", "ele corre em localhost dois pontos 3000 e podes", "ele corre em localhost:3000 e podes", nil),
      ("pt", "abre exemplo ponto pt barra ajuda ponto de interrogação q", "abre exemplo ponto pt barra ajuda ponto de interrogação q", nil),
    ])
  func commandWordBesideAnAddress(
    language: String, input: String, expected: String, skip: String?
  ) async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx(input, language: language))
    #expect(out.text == expected)
    #expect(step.lastRun?.skipReason == skip)
    #expect(step.lastRun?.punctuationStatus == .ranNoMatch)
  }

  @Test("A language with no table is reported unsupported and never given another table")
  func unsupportedLanguage() async throws {
    let step = step(Self.on)
    let input = "Dit is goed Diktiere Punkt maar period"
    let out = try await step.process(ctx(input, language: "nl", source: .engine))
    #expect(out.text == input)
    #expect(step.lastRun?.punctuationStatus == .unsupported)
    #expect(step.lastRun?.punctuationRulesFired == nil)
    #expect(step.lastRun?.punctuationLanguage == "nl")
    #expect(step.lastRun?.punctuationResolutionSource == "engine")
  }

  @Test("A vetoed take is unresolved, and a nil language on an LID engine is unresolved")
  func unresolved() async throws {
    let vetoed = step(Self.on, lid: false)
    _ = try await vetoed.process(ctx("alpha Diktiere Punkt beta", language: nil, vetoed: true))
    #expect(vetoed.lastRun?.punctuationStatus == .unresolved)
    #expect(vetoed.lastRun?.punctuationLanguage == nil, "an unresolved take names no language")

    let lidNil = step(Self.on, lid: true)
    let out = try await lidNil.process(ctx("alpha Diktiere Punkt beta", language: nil))
    #expect(out.text == "alpha Diktiere Punkt beta")
    #expect(lidNil.lastRun?.skipReason == "lid_backend_nil")
    #expect(lidNil.lastRun?.punctuationStatus == .unresolved)
  }

  @Test("A custom start word works and the default no longer does")
  func customWord() async throws {
    let settings = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    let custom = step(settings)
    let out = try await custom.process(ctx("alpha Sprich Punkt beta", language: "de"))
    #expect(out.text == "alpha. Beta")
    let old = try await custom.process(ctx("alpha Diktiere Punkt beta", language: "de"))
    #expect(old.text == "alpha Diktiere Punkt beta")
    #expect(custom.lastRun?.punctuationStatus == .ranNoMatch)
  }

  @Test("An invalid stored word is never matched: the default word works, the invalid one does not")
  func invalidStoredWordIsNeverMatched() async throws {
    let settings = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": "Punkt"], englishPeriodWord: true)
    let step = step(settings)
    let plain = try await step.process(ctx("alpha Punkt Punkt beta", language: "de"))
    #expect(
      plain.text == "alpha Punkt Punkt beta",
      "an override that collides with a command must not widen matching")
    let viaDefault = try await step.process(ctx("alpha Diktiere Punkt beta", language: "de"))
    #expect(viaDefault.text == "alpha. Beta")
  }

  // MARK: - English is not touched

  @Test("An English take takes the English route: no status, bare words as before")
  func englishRoute() async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx("hello period world", language: "en", source: .locked))
    #expect(out.text == "hello. World")
    let run = try #require(step.lastRun)
    #expect(run.ran == true)
    #expect(run.skipReason == nil)
    #expect(run.punctuationStatus == nil)
    #expect(run.punctuationRulesFired == nil)
    #expect(run.punctuationLanguage == "en")
    #expect(run.punctuationResolutionSource == "locked")
  }

  @Test("English output is byte-identical to the unchanged normalizer, switch on and off")
  func englishParity() async throws {
    let inputs = [
      "hello period world", "alpha comma beta new line gamma", "the code is two zero three",
      "what question mark", "Period.", "New paragraph.",
    ]
    for enabled in [true, false] {
      let step = step(SpokenPunctuationSettings(enabled: enabled, startWordOverrides: [:], englishPeriodWord: true))
      for input in inputs {
        let out = try await step.process(ctx(input, language: "en"))
        #expect(
          out.text == InverseTextNormalizer().normalize(input, spokenPunctuation: enabled),
          "enabled=\(enabled) input=\(input)")
      }
    }
  }

  /// #3594: `englishParity` compares the step to the normalizer it wraps, so it cannot see a change in the
  /// normalizer itself. These literals are written by hand: the engine's mark beside a spoken mark is gone
  /// with the switch on, and untouched with it off.
  @Test("English: the engine's mark beside a spoken mark is gone with the switch on, kept with it off")
  func englishEngineMarkBesideSpokenMark() async throws {
    let cases: [(input: String, on: String)] = [
      ("Period.", "."), ("hello period. World", "hello. World"), ("what question mark?", "what?"),
      ("New paragraph.", "."),
    ]
    for (input, expectedOn) in cases {
      let on = step(SpokenPunctuationSettings(enabled: true, startWordOverrides: [:], englishPeriodWord: true))
      #expect(try await on.process(ctx(input, language: "en")).text == expectedOn, "input=\(input)")
      let off = step(SpokenPunctuationSettings(enabled: false, startWordOverrides: [:], englishPeriodWord: true))
      #expect(try await off.process(ctx(input, language: "en")).text == input, "off, input=\(input)")
    }
  }

  @Test("A nil language on a non-LID engine still runs the English route, as before")
  func nilLanguageNonLIDIsEnglish() async throws {
    let step = step(Self.on, lid: false)
    let out = try await step.process(ctx("alpha period beta Diktiere Punkt gamma", language: nil))
    #expect(
      out.text.hasPrefix("alpha."), "the English table applies, exactly as before: \(out.text)")
    #expect(out.text.contains("Diktiere Punkt"), "the start-word pass does not run here")
    #expect(step.lastRun?.punctuationStatus == nil)
    // The English table ran while the resolved language is still nil, which is exactly why this
    // field is not just `cleanup_language`.
    #expect(step.lastRun?.punctuationLanguage == "en")
    #expect(step.lastRun?.punctuationResolutionSource == nil)
  }

  @Test("A later run never inherits the previous run's punctuation metadata")
  func nothingIsInherited() async throws {
    let step = step(Self.on)
    _ = try await step.process(ctx("alpha Diktiere Punkt beta", language: "de"))
    #expect(step.lastRun?.punctuationStatus == .rewrote)
    _ = try await step.process(ctx("hello period world", language: "en"))
    #expect(step.lastRun?.punctuationStatus == nil)
    #expect(step.lastRun?.punctuationRulesFired == nil)
    #expect(step.lastRun?.punctuationLanguage == "en")
  }

  // MARK: - The deadline

  /// Work that outlasts the 0.5 s floor. A cooperative sleep, so the abandoned branch frees its
  /// executor at the floor (the same shape `InverseTextNormalizationBudgetTests` uses).
  /// #3737: the final-spoken-full-stop flag reaches the context on every punctuation route, from the
  /// matcher that converted the command.
  @Test("Final spoken full stop reaches the context on every route")
  func finalStopTransport() async throws {
    let rows: [(String, String, [String: String], Bool)] = [
      ("see you period", "en", [:], true),
      ("see you Dictate period", "en", ["en": "Dictate"], true),
      ("Bis morgen Diktiere Punkt", "de", [:], true),
      ("Bis morgen Sprich Punkt", "de", ["de": "Sprich"], true),
      ("Bis morgen Punkt", "de", ["de": ""], true),
      ("see you period", "en", [:], false),
    ]
    for (text, language, words, enabled) in rows {
      let itn = step(SpokenPunctuationSettings(enabled: enabled, startWordOverrides: words, englishPeriodWord: true))
      let out = try await itn.process(ctx(text, language: language))
      #expect(out.spokenFinalFullStop == enabled, "\(text) [\(language)]")
    }
  }

  @Test("The selected cleanup route reaches the context on success and on timeout (#3737)")
  func routeReachesContext() async throws {
    let english = step(Self.off, lid: false)
    let out = try await english.process(ctx("see you at 5.", language: nil))
    #expect(out.cleanupRoute == .english)

    let timedOut = InverseTextNormalizationStep(requestWork: Self.slowWork)
    timedOut.spokenPunctuation = Self.off
    timedOut.backendSupportsLID = false
    let late = try await timedOut.process(ctx("see you at 5.", language: nil))
    #expect(late.text == "see you at 5.")
    #expect(late.cleanupRoute == .english, "a timeout keeps the routing decision")
  }

  @Test("Unchanged text still carries successful provenance (#3737)")
  func unchangedCarriesProvenance() async throws {
    let itn = InverseTextNormalizationStep(requestWork: { request in
      ITNWorkResult(text: request.input, punctuationRulesFired: 1, spokenFinalFullStop: true)
    }, deadlines: .unbounded)
    let out = try await itn.process(ctx("See you.", language: "en"))
    #expect(out.text == "See you.")
    #expect(out.spokenFinalFullStop == true)
  }

  private static func slowWork(_ request: ITNWorkRequest) async -> ITNWorkResult {
    try? await Task.sleep(for: .seconds(2.0))  // test-fixture-timer: the deadline itself is under test
    return ITNWorkResult(
      text: "PARTIAL:" + request.input, punctuationRulesFired: 5, spokenFinalFullStop: true)
  }

  @Test(
    "A hung non-English pass is abandoned, the whole pre-ITN text returns and it reports timed_out")
  func nonEnglishTimeout() async throws {
    var timeouts: [[String: Any]] = []
    let step = InverseTextNormalizationStep(
      requestWork: Self.slowWork, onTimeoutForTesting: { timeouts.append($0) })
    step.spokenPunctuation = Self.on
    step.backendSupportsLID = true
    let input = "Frage B Bindestrich 2 Diktiere Punkt Code"
    let out = try await step.process(ctx(input, language: "de"))

    #expect(out.text == input, "the entire pre-ITN text, never a neutral-only middle")
    #expect(out.spokenFinalFullStop == false, "#3737: an abandoned run never reports provenance")
    let run = try #require(step.lastRun)
    #expect(run.punctuationStatus == .timedOut)
    #expect(run.punctuationRulesFired == nil, "the abandoned run's count is discarded")
    #expect(run.changed == false)
    #expect(timeouts.count == 1)
    #expect(timeouts.first?["route"] as? String == "language:de", "German runs its language route (#1677)")
  }

  @Test("A hung non-English run with nothing attempted is not reported as a punctuation timeout")
  func nonEnglishTimeoutWithoutAnAttempt() async throws {
    let step = InverseTextNormalizationStep(requestWork: Self.slowWork)
    step.spokenPunctuation = Self.off
    step.backendSupportsLID = true
    let input = "Frage B Bindestrich 2 Diktiere Punkt Code"
    let out = try await step.process(ctx(input, language: "de"))
    #expect(out.text == input)
    #expect(step.lastRun?.punctuationStatus == .disabled)
  }

  @Test("A hung English run still falls back to the pre-ITN text and carries no punctuation status")
  func englishTimeout() async throws {
    var timeouts: [[String: Any]] = []
    let step = InverseTextNormalizationStep(
      requestWork: Self.slowWork, onTimeoutForTesting: { timeouts.append($0) })
    step.spokenPunctuation = Self.on
    let input = "meet at three thirty"
    let out = try await step.process(ctx(input, language: "en"))
    #expect(out.text == input)
    #expect(out.spokenFinalFullStop == false, "#3737: an abandoned run never reports provenance")
    #expect(step.lastRun?.punctuationStatus == nil)
    #expect(timeouts.count == 1)
    #expect(timeouts.first?["route"] as? String == "english", "the English breadcrumb names its route")
  }

  // MARK: - The snapshot is taken before the hop

  private actor Gate {
    private var entered = false
    private var released = false
    private var enterWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
      entered = true
      for waiter in enterWaiters { waiter.resume() }
      enterWaiters = []
      if !released { await withCheckedContinuation { releaseWaiters.append($0) } }
    }

    func waitUntilEntered() async {
      if entered { return }
      await withCheckedContinuation { enterWaiters.append($0) }
    }

    func release() {
      released = true
      for waiter in enterWaiters { waiter.resume() }
      enterWaiters = []
      for waiter in releaseWaiters { waiter.resume() }
      releaseWaiters = []
    }
  }

  private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [ITNWorkRequest] = []
    func add(_ request: ITNWorkRequest) { lock.withLock { requests.append(request) } }
    var all: [ITNWorkRequest] { lock.withLock { requests } }
  }

  @Test("A settings edit after the run entered its work cannot reach that run")
  func inFlightRunKeepsItsSnapshot() async throws {
    let gate = Gate()
    let seen = Seen()
    let step = InverseTextNormalizationStep(requestWork: { request in
      seen.add(request)
      await gate.enter()
      return ITNWorkResult(text: request.input, punctuationRulesFired: 0)
    }, deadlines: .unbounded)
    step.backendSupportsLID = true
    let original = SpokenPunctuationSettings(enabled: true, startWordOverrides: ["de": "Sprich"], englishPeriodWord: true)
    step.spokenPunctuation = original

    let context = ctx("alpha Sprich Punkt beta", language: "de")
    let task = Task { @MainActor in try await step.process(context) }
    // Bounded: a `process` that returned or threw before calling the work would otherwise leave this
    // wait suspended forever and hang the suite instead of failing the test.
    let entered = await withDeadline(seconds: 5) {
      await gate.waitUntilEntered()
      return true
    }
    if entered != true {
      task.cancel()
      await gate.release()
    }
    try #require(entered == true, "the normalization work never entered")

    // Both halves change after the work began.
    step.spokenPunctuation = SpokenPunctuationSettings(
      enabled: false, startWordOverrides: ["de": "Anders", "fr": "Mets"], englishPeriodWord: true)
    await gate.release()
    _ = try await task.value

    let request = try #require(seen.all.first)
    #expect(seen.all.count == 1)
    #expect(
      request.spokenPunctuation == original,
      "the whole value, both halves, as it stood at the start")
    #expect(request.punctuationLanguage == "de")
    #expect(request.startWord == "Sprich")
    #expect(step.lastRun?.punctuationStatus == .ranNoMatch)
  }

  @Test("The request carries the exact sentinels of the take")
  func requestCarriesSentinels() async throws {
    let seen = Seen()
    let step = InverseTextNormalizationStep(requestWork: { request in
      seen.add(request)
      return ITNWorkResult(text: request.input, punctuationRulesFired: 0)
    }, deadlines: .unbounded)
    step.spokenPunctuation = Self.on
    step.backendSupportsLID = true
    var context = ctx("alpha EWSNIPabc123 beta", language: "de")
    context.protectedExpansions = [
      SnippetExpansionRecord(sentinel: "EWSNIPabc123", expansion: "hello")
    ]
    _ = try await step.process(context)
    #expect(seen.all.first?.protectedSentinels == ["EWSNIPabc123"])
  }

  // MARK: - The real chain

  private func makeChain(
    candidateSource: @escaping SnippetExpander.CandidateSource = SnippetExpander.randomCandidate,
    snippets: [Snippet]
  ) -> LimbSteps {
    let expansion = SnippetExpansionStep(
      expander: SnippetExpander(candidateSource: candidateSource),
      now: { Date(timeIntervalSince1970: 1_789_584_300) },
      locale: { .current },
      clipboardText: { nil })
    expansion.snippetVocabulary = SnippetVocabulary(
      snippets: snippets, keyword: SnippetVocabulary.defaultKeyword, generation: 1)
    let steps = LimbSteps(
      snippetExpansion: expansion,
      wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(),
      fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(deadlines: .unbounded),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests),
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
    steps.inverseTextNormalization.spokenPunctuation = Self.on
    steps.inverseTextNormalization.backendSupportsLID = true
    return steps
  }

  /// Every enabled step in the production order, called directly (no runner budget).
  private func runChain(_ steps: LimbSteps, _ context: TextProcessingContext) async throws
    -> TextProcessingContext
  {
    var current = context
    for step in steps.orderedChain where step.isEnabled {
      // Polish and its siblings need a provider and the network; the deterministic limbs are the
      // subject, and ITN is the step that reads the sentinels.
      if step is LLMPolishStep { continue }
      current = try await step.process(current)
    }
    return current
  }

  @Test("The production chain order puts snippet expansion before inverse text normalization")
  func chainOrder() {
    let names = makeChain(snippets: []).orderedChain.map(\.name)
    let snippetIndex = names.firstIndex(of: "Snippet Expansion")
    let itnIndex = names.firstIndex(of: "Inverse Text Normalization")
    #expect(snippetIndex != nil && itnIndex != nil)
    #expect((snippetIndex ?? Int.max) < (itnIndex ?? Int.min))
  }

  @Test("A snippet before and after a command is carried through byte for byte and then restored")
  func snippetsAroundCommands() async throws {
    let snippets = [
      Snippet(trigger: "my sign off", expansion: "thanks, sam"),
      Snippet(trigger: "my address", expansion: "1 Main Street"),
    ]
    let steps = makeChain(snippets: snippets)
    let result = try await runChain(
      steps,
      ctx(
        "Bis morgen backslash my sign off Diktiere Punkt backslash my address Diktiere Komma danke",
        language: "de"))

    let sentinels = result.protectedExpansions.map(\.sentinel)
    #expect(sentinels.count == 2)
    for sentinel in sentinels {
      #expect(
        result.text.components(separatedBy: sentinel).count == 2,
        "sentinel appears exactly once: \(result.text)")
    }
    var finished = result
    SnippetFinalizer.finalize(&finished)
    #expect(finished.text == "Bis morgen thanks, sam. 1 Main Street, danke")
  }

  @Test(
    "A command phrase that is also a saved snippet trigger goes to the snippet, bare it goes to punctuation"
  )
  func snippetBeatsCommandWhenKeywordIsSpoken() async throws {
    let steps = makeChain(snippets: [Snippet(trigger: "diktiere punkt", expansion: "STOP")])
    let viaSnippet = try await runChain(
      steps, ctx("alpha backslash diktiere punkt beta", language: "de"))
    var finished = viaSnippet
    SnippetFinalizer.finalize(&finished)
    #expect(finished.text == "alpha STOP beta")

    let bare = try await runChain(steps, ctx("alpha Diktiere Punkt beta", language: "de"))
    #expect(bare.protectedExpansions.isEmpty)
    #expect(bare.text == "alpha. Beta")
  }

  @Test("The fallback sentinel shape survives the neutral subset and the punctuation pass")
  func fallbackSentinelSurvives() async throws {
    // A degenerate candidate source forces the second snippet onto the `EWSNIPfallback<n>` path.
    let steps = makeChain(
      candidateSource: { "EWSNIPcafe" },
      snippets: [
        Snippet(trigger: "one", expansion: "FIRST"), Snippet(trigger: "two", expansion: "SECOND"),
      ])
    let result = try await runChain(
      steps, ctx("a backslash one Diktiere Punkt backslash two Diktiere Komma b", language: "de"))
    let sentinels = result.protectedExpansions.map(\.sentinel)
    #expect(sentinels.count == 2)
    #expect(
      sentinels.contains { $0.hasPrefix("EWSNIPfallback") },
      "the fallback path was reached: \(sentinels)")
    for sentinel in sentinels {
      #expect(
        result.text.contains(sentinel),
        "\(sentinel) must reach the end of the chain intact: \(result.text)")
    }
    var finished = result
    SnippetFinalizer.finalize(&finished)
    #expect(finished.text == "a FIRST. SECOND, b")
  }

  @Test("Capitalisation next to a snippet never touches the sentinel")
  func capitalisationNextToASentinel() async throws {
    let steps = makeChain(
      candidateSource: { "EWSNIPcafe" },
      snippets: [Snippet(trigger: "my link", expansion: "example.com")])
    let result = try await runChain(
      steps, ctx("Schau hier Diktiere Punkt backslash my link Diktiere Komma dann", language: "de"))
    var finished = result
    SnippetFinalizer.finalize(&finished)
    #expect(finished.text == "Schau hier. example.com, dann")
  }

  // MARK: - The recogniser's marks beside a command, by route (#3594)

  /// A take with the engine's own mark glued after a spoken command, on each route the gate can choose.
  /// The expectations are literals, and the route metadata is asserted next to the complete text.
  private static let collision = "alpha comma. beta period."

  @Test("A take with no language on a non-LID engine takes the English route and is reconciled")
  func noLanguageNonLIDIsReconciled() async throws {
    let step = step(Self.on, lid: false)
    let out = try await step.process(ctx(Self.collision, language: nil))
    #expect(out.text == "alpha, beta.")
    let run = try #require(step.lastRun)
    #expect(run.ran == true)
    #expect(run.skipReason == nil)
    #expect(run.punctuationStatus == nil)
    #expect(run.punctuationLanguage == "en")
  }

  @Test("A take with no language on an LID engine, or with the English veto, keeps the neutral output")
  func noLanguageLIDOrVetoedIsNeutral() async throws {
    let lid = step(Self.on, lid: true)
    let lidOut = try await lid.process(ctx(Self.collision, language: nil))
    #expect(lidOut.text == Self.collision)
    #expect(lid.lastRun?.skipReason == "lid_backend_nil")
    #expect(lid.lastRun?.punctuationStatus == .unresolved)

    let vetoed = step(Self.on, lid: false)
    let vetoedOut = try await vetoed.process(ctx(Self.collision, language: nil, vetoed: true))
    #expect(vetoedOut.text == Self.collision)
    #expect(vetoed.lastRun?.skipReason == "language_vetoed")
    #expect(vetoed.lastRun?.punctuationStatus == .unresolved)
  }

  @Test(
    "A resolved language with no command table keeps the engine's marks byte for byte",
    arguments: [
      // Existing routing, asserted as it is: sv and uk take their language route (no skip reason), ja
      // is skipped as non-English. None has a command table, so all three report `unsupported`.
      ("sv", "Hej kommatecken. Punkt.", nil as String?),
      ("uk", "Привіт кома. Крапка.", nil),
      ("ja", "\u{3053}\u{3093}\u{306B}\u{3061}\u{306F}\u{3001}\u{53E5}\u{70B9}\u{3002}", "non_english"),
    ])
  func languageWithoutATableIsUntouched(language: String, input: String, skip: String?) async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx(input, language: language, source: .engine))
    #expect(out.text == input)
    #expect(step.lastRun?.skipReason == skip)
    #expect(step.lastRun?.punctuationStatus == .unsupported)
    #expect(step.lastRun?.punctuationLanguage == language)
  }

  @Test("With the switch off an English and a start-word take keep the commands and the engine's marks")
  func switchOffKeepsCommandsAndMarks() async throws {
    let english = step(Self.off)
    let englishOut = try await english.process(ctx("Hello. Period", language: "en"))
    #expect(englishOut.text == "Hello. Period")
    #expect(english.lastRun?.punctuationRulesFired == nil)

    let german = step(Self.off)
    let germanOut = try await german.process(
      ctx("Das ist toll. Diktiere Ausrufezeichen.", language: "de"))
    #expect(germanOut.text == "Das ist toll. Diktiere Ausrufezeichen.")
    #expect(german.lastRun?.punctuationStatus == .disabled)
    #expect(german.lastRun?.punctuationRulesFired == nil)
  }

  // MARK: - The real chain: a snippet beside an engine mark and a command (#3594)

  /// A sentinel is `EWSNIP` plus hex, so it ends in a digit about five times in eight. The start-word route
  /// protects a dot after a digit (a German ordinal); a snippet is not an ordinal, so the engine's dot
  /// after it must go all the same. The candidate here ends in a digit on purpose.
  @Test("English: the engine's mark after a snippet and before a spoken command is removed")
  func snippetBesideEngineMarkEnglish() async throws {
    let steps = makeChain(
      candidateSource: { "EWSNIPcafe0" },
      snippets: [Snippet(trigger: "my sign off", expansion: "thanks, sam")])
    let result = try await runChain(
      steps, ctx("Talk soon backslash my sign off. Period", language: "en"))
    #expect(result.protectedExpansions.map(\.sentinel) == ["EWSNIPcafe0"])
    #expect(result.text == "Talk soon EWSNIPcafe0.")
    #expect(result.text.components(separatedBy: "EWSNIPcafe0").count == 2, "exactly one sentinel")
    var finished = result
    SnippetFinalizer.finalize(&finished)
    #expect(finished.text == "Talk soon thanks, sam.")
  }

  @Test("German: the engine's mark after a snippet and before a command is removed, even after a digit")
  func snippetBesideEngineMarkGerman() async throws {
    let steps = makeChain(
      candidateSource: { "EWSNIPcafe0" },
      snippets: [Snippet(trigger: "my sign off", expansion: "thanks, sam")])
    let result = try await runChain(
      steps, ctx("Bis morgen backslash my sign off. Diktiere Komma danke", language: "de"))
    #expect(result.protectedExpansions.map(\.sentinel) == ["EWSNIPcafe0"])
    #expect(result.text == "Bis morgen EWSNIPcafe0, danke")
    #expect(result.text.components(separatedBy: "EWSNIPcafe0").count == 2, "exactly one sentinel")
    var finished = result
    SnippetFinalizer.finalize(&finished)
    #expect(finished.text == "Bis morgen thanks, sam, danke")
  }

  // MARK: - Filler removal cannot eat a command

  @Test(
    "No default start word or command form of any language is a filler the earlier step removes",
    arguments: SpokenPunctuationRules.supportedLanguages)
  func fillerRemovalLeavesCommandsAlone(language: String) async throws {
    let forms = try #require(SpokenPunctuationRules.spokenForms(for: language))
    let start = try #require(SpokenPunctuationRules.defaultStartWord(for: language))
    let filler = FillerRemovalStep()
    filler.fillerRemovalEnabled = true
    for form in forms {
      let sentence = "wir sagen \(start) \(form) und weiter"
      let out = try await filler.process(ctx(sentence, language: language))
      #expect(out.text == sentence, "language \(language), form \(form)")
    }
  }

  // MARK: - English with a start word

  private static let englishWord = SpokenPunctuationSettings(
    enabled: true, startWordOverrides: ["en": "Insert"], englishPeriodWord: true)

  @Test("English with a start word converts after it, and reports the pass")
  func englishStartWordConverts() async throws {
    let step = step(Self.englishWord)
    let out = try await step.process(ctx("alpha insert period beta", language: "en"))
    #expect(out.text == "alpha. Beta")
    #expect(step.lastRun?.punctuationStatus == .rewrote)
    #expect(step.lastRun?.punctuationRulesFired == 1)
    #expect(step.lastRun?.punctuationLanguage == "en")
  }

  @Test("English with a start word leaves the bare command words alone")
  func englishStartWordLeavesBareWords() async throws {
    let step = step(Self.englishWord)
    let input = "The grace period expires and alpha comma beta"
    let out = try await step.process(ctx(input, language: "en"))
    #expect(out.text == input)
    #expect(step.lastRun?.punctuationStatus == .ranNoMatch)
    #expect(step.lastRun?.punctuationRulesFired == 0)
  }

  @Test("English without a start word is the bare table with no status, as before")
  func englishWithoutStartWordIsUnchanged() async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx("alpha period beta", language: "en"))
    #expect(out.text.hasPrefix("alpha."), "\(out.text)")
    #expect(step.lastRun?.punctuationStatus == nil)
    #expect(step.lastRun?.punctuationRulesFired == nil)
  }

  @Test(
    "The English plan exists only with the switch on and a valid English start word",
    arguments: [
      (true, [("en", "Insert")], "Insert"),
      (true, [("en", "Mark"), ("de", "Sprich")], "Mark"),
    ])
  func englishPlanWithAStartWord(enabled: Bool, overrides: [(String, String)], word: String) {
    let plan = InverseTextNormalizationStep.englishPunctuationPlan(
      settings: SpokenPunctuationSettings(
        enabled: enabled, startWordOverrides: Dictionary(uniqueKeysWithValues: overrides), englishPeriodWord: true))
    #expect(plan?.attemptLanguage == "en")
    #expect(plan?.startWord == word)
  }

  @Test(
    "No English plan when the switch is off, nothing is set, or the word is invalid",
    arguments: [
      (false, ["en": "Insert"]), (true, [:]), (true, ["de": "Sprich"]), (true, ["en": ""]),
      (true, ["en": "period"]), (true, ["en": "new"]), (true, ["en": "two words"]),
    ])
  func noEnglishPlan(enabled: Bool, overrides: [String: String]) {
    #expect(
      InverseTextNormalizationStep.englishPunctuationPlan(
        settings: SpokenPunctuationSettings(enabled: enabled, startWordOverrides: overrides, englishPeriodWord: true))
        == nil)
  }
}

// MARK: - #4216 the English period switch, through the step's production closure

extension SpokenPunctuationRoutingTests {

  private static let periodOff = SpokenPunctuationSettings(
    enabled: true, startWordOverrides: [:], englishPeriodWord: false)
  private static let englishWordPeriodOff = SpokenPunctuationSettings(
    enabled: true, startWordOverrides: ["en": "Insert"], englishPeriodWord: false)

  @Test("Bare English, period switch OFF: the word stays and full stop still converts")
  func bareEnglishPeriodOff() async throws {
    let step = step(Self.periodOff)
    let out = try await step.process(
      ctx("We met over a period of weeks full stop", language: "en"))
    #expect(out.text == "We met over a period of weeks.")
  }

  @Test("Bare English, period switch ON: today's output")
  func bareEnglishPeriodOn() async throws {
    let step = step(Self.on)
    let out = try await step.process(ctx("alpha period beta", language: "en"))
    #expect(out.text == "alpha. Beta")
  }

  @Test("English start word, period switch OFF: insert period stays words, insert full stop converts")
  func englishStartWordPeriodOff() async throws {
    let step = step(Self.englishWordPeriodOff)
    let out = try await step.process(
      ctx("alpha insert period beta insert full stop", language: "en"))
    #expect(out.text == "alpha insert period beta.")
    #expect(step.lastRun?.punctuationRulesFired == 1)
  }

  /// Slash is always on and backslash follows the bare switch only (it is not a start-word command), so on
  /// the English start-word route, where the bare commands are off for the take, a backslash stays words.
  @Test(
    "English start word, period switch OFF: slash and backslash beside period, through the step",
    arguments: [
      ("alpha slash period beta", "alpha/period beta"),
      ("alpha insert period slash beta", "alpha insert period/beta"),
      ("alpha backslash period beta", "alpha backslash period beta"),
    ])
  func englishStartWordSlashesPeriodOff(input: String, expected: String) async throws {
    let out = try await step(Self.englishWordPeriodOff).process(ctx(input, language: "en"))
    #expect(out.text == expected, "\(input)")
  }

  @Test("The routing probe ignores insert period with the switch OFF and still sees insert full stop")
  func probeUsesActiveVocabulary() {
    #expect(
      InverseTextNormalizer.hasStartWordCommand(
        in: "alpha insert period beta", language: "en", startWord: "insert",
        englishPeriodWord: false) == false)
    #expect(
      InverseTextNormalizer.hasStartWordCommand(
        in: "alpha insert period beta", language: "en", startWord: "insert",
        englishPeriodWord: true))
    #expect(
      InverseTextNormalizer.hasStartWordCommand(
        in: "alpha insert full stop", language: "en", startWord: "insert",
        englishPeriodWord: false))
  }

  @Test("Period stays an invalid English start word in both switch positions")
  func periodStartWordStillRefused() throws {
    let forms = try #require(SpokenPunctuationRules.startWordForms(for: "en"))
    #expect(
      SpokenPunctuationStartWord.validate("period", language: "en", spokenForms: forms)
        == .refused(.collidesWithCommand))
    // The plan is built from the validated word, which is independent of the switch.
    #expect(
      InverseTextNormalizationStep.englishPunctuationPlan(
        settings: SpokenPunctuationSettings(
          enabled: true, startWordOverrides: ["en": "period"], englishPeriodWord: false)) == nil)
  }

  @Test("German output is the same in both period switch positions")
  func germanIgnoresTheSwitch() async throws {
    let input = "wir sagen Diktiere Punkt und weiter"
    let on = try await step(Self.on).process(ctx(input, language: "de"))
    let off = try await step(Self.periodOff).process(ctx(input, language: "de"))
    #expect(off.text == on.text)
    #expect(on.text != input, "the German command must convert, or this row tests nothing")
  }
}
