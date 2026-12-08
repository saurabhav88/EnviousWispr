import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// #1022: the too-short skip is a Bypass — it must leave NO polish output and
/// NO provider attribution, because `polishedText != nil` is the UI's signal
/// for "AI was applied" (history badge, Enhance visibility) and `llmProvider`
/// is its attribution (llm-contract FACT: llm-contract-signals).
///
/// Before the fix, both skip branches copied the raw text into `polishedText`,
/// so 1-3 word dictations showed the AI badge though AI never ran.
@MainActor
@Suite("LLMPolishStep short-circuit bypass")
struct LLMPolishStepShortCircuitTests {

  /// Counts polisher invocations on an actor so the read after `process()`
  /// returns is race-free (the polish call completes before process returns).
  private actor InvocationCounter {
    private(set) var count = 0
    private(set) var systemPrompt: String?
    private(set) var outputTokens: OutputTokenPolicy?

    func record(systemPrompt: String, outputTokens: OutputTokenPolicy? = nil) {
      count += 1
      self.systemPrompt = systemPrompt
      self.outputTokens = outputTokens
    }
  }

  /// Deterministic polisher: records the call, returns a fixed result.
  /// Implements the legacy `text:` method; the planner path reaches it via
  /// the protocol's default `envelope:` bridge.
  private struct SpyPolisher: TranscriptPolisher {
    let counter: InvocationCounter
    let result: String
    var stoppedEarly = false

    func polish(
      text: String,
      instructions: PolishInstructions,
      config: LLMProviderConfig,
      onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMResult {
      await counter.record(
        systemPrompt: instructions.systemPrompt, outputTokens: config.outputTokens)
      return LLMResult(polishedText: result, stoppedEarly: stoppedEarly)
    }
  }

  private func makeStep(
    counter: InvocationCounter,
    result: String = "unused",
    provider: LLMProvider = .openAI,
    stoppedEarly: Bool = false
  ) -> LLMPolishStep {
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: provider)
    step.llmModel = provider == .claude ? "claude-haiku-4-5" : "gpt-4o-mini"
    step.makePolisher = { _, _, _, _ in
      SpyPolisher(counter: counter, result: result, stoppedEarly: stoppedEarly)
    }
    return step
  }

  private func expectBypass(
    _ ctx: TextProcessingContext,
    sourceLocation: SourceLocation = #_sourceLocation
  ) {
    #expect(ctx.polishedText == nil, sourceLocation: sourceLocation)
    #expect(ctx.llmProvider == nil, sourceLocation: sourceLocation)
    #expect(ctx.llmModel == nil, sourceLocation: sourceLocation)
  }

  // MARK: English word-count gate (skip at <= 3 words, polish at 4+)

  @Test(
    "3-word English input bypasses: no polish output, no provider stamp, no LLM call",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1022",
      "AI badge on short dictations AI never touched"
    )
  )
  func threeWordEnglishBypasses() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter)
    let ctx = try await step.process(
      TextProcessingContext(text: "hey running late", language: "en"))
    expectBypass(ctx)
    #expect(ctx.text == "hey running late")
    #expect(await counter.count == 0)
  }

  @Test("founder repro: \"Other apps.\" (2 words, punctuation kept) bypasses")
  func founderReproBypasses() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter)
    let ctx = try await step.process(TextProcessingContext(text: "Other apps.", language: "en"))
    expectBypass(ctx)
    #expect(await counter.count == 0)
  }

  @Test("4-word English input polishes: output set, provider stamped (no over-suppression)")
  func fourWordEnglishPolishes() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter, result: "Hey, I am late.")
    let ctx = try await step.process(TextProcessingContext(text: "hey i am late", language: "en"))
    #expect(ctx.polishedText == "Hey, I am late.")
    #expect(ctx.llmProvider == LLMProvider.openAI.rawValue)
    #expect(ctx.llmModel == "gpt-4o-mini")
    #expect(await counter.count == 1)
  }

  // MARK: Unsegmented-script char-count gate (skip at < 10 chars, polish at 10+)

  @Test("9-char Japanese input bypasses via the char-count branch")
  func nineCharJapaneseBypasses() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter)
    // 9 non-whitespace scalars.
    let ctx = try await step.process(TextProcessingContext(text: "こんにちは元気です", language: "ja"))
    expectBypass(ctx)
    #expect(await counter.count == 0)
  }

  @Test("10-char Japanese input polishes")
  func tenCharJapanesePolishes() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter, result: "こんにちは、元気ですか。")
    // 10 non-whitespace scalars.
    let ctx = try await step.process(TextProcessingContext(text: "こんにちは元気ですか", language: "ja"))
    #expect(ctx.polishedText == "こんにちは、元気ですか。")
    #expect(ctx.llmProvider == LLMProvider.openAI.rawValue)
    #expect(await counter.count == 1)
  }

  @Test("short Thai input routes to the char-count branch and bypasses")
  func shortThaiBypasses() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter)
    // 6 non-whitespace scalars — would be 1 "word" by whitespace split either
    // way; the char-count branch is what makes the gate honest for Thai.
    let ctx = try await step.process(TextProcessingContext(text: "สวัสดี", language: "th"))
    expectBypass(ctx)
    #expect(await counter.count == 0)
  }

  @Test(
    "Translation keeps the existing word and character cutoffs",
    arguments: [
      ("please call today", "en", false),
      ("please call me today", "en", true),
      ("こんにちは元気です", "ja", false),
      ("こんにちは元気ですか", "ja", true),
    ])
  func translationKeepsCutoff(text: String, language: String, expectsCall: Bool) async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter, result: "Ruf mich bitte heute an.", provider: .claude)
    var input = TextProcessingContext(text: text, language: language)
    input.requestedTranslationTarget = .german

    let result = try await step.process(input)

    #expect(await counter.count == (expectsCall ? 1 : 0))
    #expect(result.acceptedTranslationTarget == (expectsCall ? .german : nil))
    #expect(result.text == text)
  }

  @Test(
    "#5005: only the too-short skip carries the short-bypass receipt",
    arguments: [
      ("please call today", "en"),
      ("こんにちは元気です", "ja"),
    ])
  func shortSkipCarriesReceipt(text: String, language: String) async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter, provider: .claude)
    var input = TextProcessingContext(text: text, language: language)
    input.requestedTranslationTarget = .german

    let result = try await step.process(input)

    #expect(await counter.count == 0)
    #expect(result.polishWasBypassed)
    #expect(result.polishShortBypassed, "finalization reads this to skip the translation warning")
  }

  @Test("#5005: a polished take carries no short-bypass receipt")
  func polishedTakeCarriesNoShortReceipt() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter, result: "Ruf mich bitte heute an.", provider: .claude)
    var input = TextProcessingContext(text: "please call me today", language: "en")
    input.requestedTranslationTarget = .german

    let result = try await step.process(input)

    #expect(await counter.count == 1)
    #expect(result.polishShortBypassed == false)
  }

  @Test("A valid translated opening survives the existing provider call")
  func translationKeepsOpening() async throws {
    let counter = InvocationCounter()
    let reply = "Sure, I’ll bring the key."
    let step = makeStep(counter: counter, result: reply, provider: .claude)
    var input = TextProcessingContext(text: "Klar, ich bringe den Schlüssel mit.", language: "de")
    input.requestedTranslationTarget = .english

    let result = try await step.process(input)

    #expect(await counter.count == 1)
    let systemPrompt = try #require(await counter.systemPrompt)
    #expect(systemPrompt.contains("Translate this dictation into English."))
    #expect(result.polishedText == reply)
    #expect(result.acceptedTranslationTarget == .english)
  }

  @Test("A translated command survives, and the same-language question check still applies")
  func translationDoesNotTreatCommandsAsQuestions() async throws {
    let source = "Do not send that email until Friday."
    let command = "Schick diese E-Mail erst am Freitag."
    let translated = makeStep(counter: InvocationCounter(), result: command, provider: .claude)
    var input = TextProcessingContext(text: source, language: "en")
    input.requestedTranslationTarget = .german
    let translatedResult = try await translated.process(input)
    #expect(translatedResult.polishedText == command)
    #expect(translatedResult.acceptedTranslationTarget == .german)

    let english = makeStep(
      counter: InvocationCounter(), result: "Wait until Friday to send that email.",
      provider: .claude)
    input.text = source
    input.requestedTranslationTarget = nil
    let ordinary = try await english.process(input)
    input.requestedTranslationTarget = .english
    let sameLanguage = try await english.process(input)
    #expect(ordinary.polishValidatorGuard == "question_flip")
    #expect(sameLanguage.polishValidatorGuard == ordinary.polishValidatorGuard)
    #expect(
      (sameLanguage.polishedText ?? sameLanguage.text).utf8.elementsEqual(
        (ordinary.polishedText ?? ordinary.text).utf8))
  }

  @Test("A translation can exceed the usual length ceiling, while ordinary polish cannot")
  func translationKeepsNaturalExpansion() async throws {
    let source = "明早九点在北门集合。带护照、雨衣、水和车票。下雨就去车站咖啡馆等。别忘了告诉李娜改到周五。"
    let reply =
      "Meet at the north gate at nine tomorrow morning. Bring your passport, a raincoat, "
      + "some water, and your train ticket. If it rains, wait at the café inside the train station. "
      + "Remember to tell Li Na that we moved it to Friday."
    #expect(reply.count > max(3 * source.count, 200))
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .claude)
    var input = TextProcessingContext(text: source, language: "zh")
    input.requestedTranslationTarget = .english

    let translated = try await step.process(input)
    #expect(translated.polishedText == reply)
    #expect(translated.acceptedTranslationTarget == .english)

    input.requestedTranslationTarget = nil
    let ordinaryChinese = try await step.process(input)
    #expect(ordinaryChinese.polishValidatorGuard == "expansion")
    #expect(ordinaryChinese.polishedText?.utf8.elementsEqual(source.utf8) == true)

    let englishSource = "Meet at the north gate tomorrow morning."
    input = TextProcessingContext(text: englishSource, language: "en")
    let ordinaryEnglish = try await step.process(input)
    input.requestedTranslationTarget = .english
    let sameLanguage = try await step.process(input)
    #expect(ordinaryEnglish.polishValidatorGuard == "expansion")
    #expect(sameLanguage.polishValidatorGuard == ordinaryEnglish.polishValidatorGuard)
    #expect(
      (sameLanguage.polishedText ?? sameLanguage.text).utf8.elementsEqual(
        (ordinaryEnglish.polishedText ?? ordinaryEnglish.text).utf8))
  }

  @Test("A known matching target keeps ordinary Polish and removes undictated chatter")
  func matchingTargetUsesOrdinaryPolish() async throws {
    let counter = InvocationCounter()
    let cleaned = "Leave the spare key at reception."
    let step = makeStep(
      counter: counter, result: "Here is the corrected text:\n\n" + cleaned, provider: .claude)
    var input = TextProcessingContext(text: "leave the spare key at reception", language: "en-GB")
    input.requestedTranslationTarget = .english

    let result = try await step.process(input)

    let systemPrompt = try #require(await counter.systemPrompt)
    #expect(systemPrompt.contains("Never translate it"))
    #expect(result.polishedText == cleaned)
    #expect(result.acceptedTranslationTarget == nil)
  }

  @Test("OpenAI translates into any dictation language and reports the target it sent")
  func openAITranslatesIntoSpanish() async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let counter = InvocationCounter()
    let reply = "Claro, traigo la llave."
    let step = makeStep(counter: counter, result: reply)
    var input = TextProcessingContext(text: "Klar, ich bringe den Schlüssel mit.", language: "de")
    input.requestedTranslationTarget = spanish
    var reported: [DictationTranslationTarget?] = []

    let result = try await step.process(input, reportTranslationAdmission: { reported.append($0) })

    let systemPrompt = try #require(await counter.systemPrompt)
    #expect(systemPrompt.contains("Translate this dictation into Spanish."))
    #expect(result.polishedText == reply)
    #expect(result.acceptedTranslationTarget == spanish)
    #expect(reported == [spanish])
  }

  private func makeOllamaStep(
    counter: InvocationCounter, result: String, remote: Bool, stoppedEarly: Bool = false
  ) -> LLMPolishStep {
    let step = makeStep(
      counter: counter, result: result, provider: .ollama, stoppedEarly: stoppedEarly)
    step.llmModel = remote ? "gpt-oss:20b-cloud" : "llama3.2:3b"
    step.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: remote, thinks: false))
    }
    return step
  }

  @Test("A local Ollama model keeps ordinary same-language polish with a saved target")
  func localOllamaIgnoresTranslationTarget() async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let cleaned = "Leave the spare key at reception."
    let counter = InvocationCounter()
    let step = makeOllamaStep(
      counter: counter, result: "Here is the corrected text:\n\n" + cleaned, remote: false)
    var input = TextProcessingContext(text: "leave the spare key at reception", language: "en")
    let ordinary = try await step.process(input)
    let ordinaryPrompt = try #require(await counter.systemPrompt)
    input.requestedTranslationTarget = spanish
    var reported: [DictationTranslationTarget?] = []

    let result = try await step.process(input, reportTranslationAdmission: { reported.append($0) })

    let systemPrompt = try #require(await counter.systemPrompt)
    #expect(systemPrompt.utf8.elementsEqual(ordinaryPrompt.utf8))
    #expect(systemPrompt.contains("Translate this dictation") == false)
    // The same-language chatter strip ran, which a translation skips.
    #expect(result.polishedText == cleaned)
    #expect(result.polishedText == ordinary.polishedText)
    #expect(result.polishValidatorGuard == nil)
    #expect(result.acceptedTranslationTarget == nil)
    #expect(reported == [nil])
  }

  @Test("A hosted Ollama model gets the cloud translate prompt and reports its target")
  func hostedOllamaTranslates() async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let reply = "Claro, traigo la llave."
    let counter = InvocationCounter()
    let step = makeOllamaStep(counter: counter, result: reply, remote: true)
    var input = TextProcessingContext(text: "Klar, ich bringe den Schlüssel mit.", language: "de")
    input.requestedTranslationTarget = spanish
    var reported: [DictationTranslationTarget?] = []

    let result = try await step.process(input, reportTranslationAdmission: { reported.append($0) })

    let systemPrompt = try #require(await counter.systemPrompt)
    #expect(systemPrompt.contains("Translate this dictation into Spanish."))
    #expect(result.polishedText == reply)
    #expect(result.acceptedTranslationTarget == spanish)
    #expect(reported == [spanish])
  }

  @Test("A hosted Ollama translation asks for a reply budget sized for another script")
  func hostedOllamaTranslationGetsTranslationBudget() async throws {
    let japanese = try #require(DictationTranslationTarget(rawValue: "ja"))
    let text = String(repeating: "Please review the budget before the meeting. ", count: 20)
    let counter = InvocationCounter()
    let step = makeOllamaStep(counter: counter, result: "unused", remote: true)
    var input = TextProcessingContext(text: text, language: "en")
    input.requestedTranslationTarget = japanese

    _ = try await step.process(input)

    #expect(await counter.outputTokens == .capped(text.count * 2))
  }

  @Test("A local Ollama model keeps the same-language reply budget with a saved target")
  func localOllamaKeepsSameLanguageBudget() async throws {
    let japanese = try #require(DictationTranslationTarget(rawValue: "ja"))
    let text = String(repeating: "Please review the budget before the meeting. ", count: 20)
    let counter = InvocationCounter()
    let step = makeOllamaStep(counter: counter, result: "unused", remote: false)
    var input = TextProcessingContext(text: text, language: "en")
    input.requestedTranslationTarget = japanese

    _ = try await step.process(input)

    #expect(await counter.outputTokens == .capped(text.count / 3 + 100))
  }

  @Test("An unfinished Gemini translation is rejected, not pasted")
  func unfinishedGeminiTranslationThrows() async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let step = makeStep(
      counter: InvocationCounter(), result: "Por favor", provider: .gemini, stoppedEarly: true)
    step.llmModel = "gemini-2.5-flash"
    var input = TextProcessingContext(
      text: "Please send the quarterly report to the marketing team before Friday.", language: "en")
    input.requestedTranslationTarget = spanish

    await #expect(throws: LLMError.self) { try await step.process(input) }
  }

  @Test("Same-language Gemini polish still accepts a reply marked unfinished")
  func unfinishedGeminiPolishKeepsTodaysBehavior() async throws {
    let reply = "Please send the quarterly report to the marketing team before Friday."
    let step = makeStep(
      counter: InvocationCounter(), result: reply, provider: .gemini, stoppedEarly: true)
    step.llmModel = "gemini-2.5-flash"
    let input = TextProcessingContext(
      text: "please send the quarterly report to the marketing team before friday", language: "en")

    let result = try await step.process(input)

    #expect(result.polishedText == reply)
  }

  @Test("A hosted Ollama translation cut off by the token cap is rejected, not pasted")
  func hostedOllamaTruncatedTranslationThrows() async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let step = makeOllamaStep(
      counter: InvocationCounter(), result: "Claro, traigo", remote: true, stoppedEarly: true)
    var input = TextProcessingContext(text: "Klar, ich bringe den Schlüssel mit.", language: "de")
    input.requestedTranslationTarget = spanish

    await #expect(throws: LLMError.self) { try await step.process(input) }
  }

  @Test("A Japanese translation with no spaces is kept, not dropped as lost content")
  func japaneseTranslationSurvivesWordCount() async throws {
    let japanese = try #require(DictationTranslationTarget(rawValue: "ja"))
    let source = "Please send the revised document to the whole team before tomorrow morning."
    let reply = "明日の朝までに修正した資料をチーム全員に送ってください。"
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .claude)
    var input = TextProcessingContext(text: source, language: "en")
    input.requestedTranslationTarget = japanese

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == nil)
    #expect(result.polishedText == reply)
    #expect(result.acceptedTranslationTarget == japanese)
  }

  @Test("An Arabic question keeps its Arabic question mark and is not called an answer")
  func arabicQuestionIsStillAQuestion() async throws {
    let arabic = try #require(DictationTranslationTarget(rawValue: "ar"))
    let reply = "أين يمكنني العثور على أقرب محطة قطار؟"
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .gemini)
    var input = TextProcessingContext(
      text: "Where can I find the nearest train station?", language: "en")
    input.requestedTranslationTarget = arabic

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == nil)
    #expect(result.acceptedTranslationTarget == arabic)
  }

  @Test("A Greek question ending in the Greek question mark (a semicolon) is not called an answer")
  func greekQuestionIsStillAQuestion() async throws {
    let greek = try #require(DictationTranslationTarget(rawValue: "el"))
    let reply = "Πού μπορώ να βρω τον πλησιέστερο σιδηροδρομικό σταθμό;"
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .openAI)
    var input = TextProcessingContext(
      text: "Where can I find the nearest train station?", language: "en")
    input.requestedTranslationTarget = greek

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == nil)
    #expect(result.acceptedTranslationTarget == greek)
  }

  @Test(
    "Translations are not measured against the source by length, words or question marks",
    arguments: [
      // Korean → English: four faithful sentences are far longer than the Korean.
      (
        "ko", "en", String(repeating: "재발 방지책을 마련했습니다. ", count: 4),
        String(
          repeating: "We have put measures in place to prevent this from happening again. ",
          count: 4)
      ),
      // Vietnamese → English: 11 spaced syllables become three words.
      ("vi", "en", "Bây giờ tôi không còn có khả năng thanh toán nữa.", "I’m now insolvent."),
      // English → Japanese: a question ends with 。 in Japanese.
      ("en", "ja", "Where is the train station please?", "駅はどこですか。"),
      // Undetected source, English opening "Do not" → Spanish.
      (
        "", "es", "Do not send the file to the client today.",
        "No envíes el archivo al cliente hoy."
      ),
    ])
  func translationsSkipSameLanguageChecks(
    source: String, target: String, text: String, reply: String
  ) async throws {
    let wanted = try #require(DictationTranslationTarget(rawValue: target))
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .claude)
    var input = TextProcessingContext(text: text, language: source.isEmpty ? nil : source)
    input.requestedTranslationTarget = wanted

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == nil)
    #expect(result.polishedText == reply)
    #expect(result.acceptedTranslationTarget == wanted)
  }

  @Test("A URL kept inside a Japanese translation counts as kept")
  func japaneseTranslationKeepsURL() async throws {
    let japanese = try #require(DictationTranslationTarget(rawValue: "ja"))
    let reply = "「https://example.com/docs」を開いてください。"
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .openAI)
    var input = TextProcessingContext(
      text: "Please open the documentation at https://example.com/docs.", language: "en")
    input.requestedTranslationTarget = japanese

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == nil)
    #expect(result.acceptedTranslationTarget == japanese)
  }

  @Test("A translation that drops a URL is still rejected")
  func translationDroppingURLIsRejected() async throws {
    let japanese = try #require(DictationTranslationTarget(rawValue: "ja"))
    let step = makeStep(
      counter: InvocationCounter(), result: "ドキュメントを開いてください。", provider: .openAI)
    var input = TextProcessingContext(
      text: "Please open the documentation at https://example.com/docs.", language: "en")
    input.requestedTranslationTarget = japanese

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == "symbol_drop")
    #expect(result.acceptedTranslationTarget == nil)
  }

  @Test(
    "A translation must keep each command and path exactly",
    arguments: [
      ("Run /clear, then /clear-all.", "Ejecuta /clear-all.", "symbol_drop"),
      ("Please run /clear right now.", "Por favor ejecuta //clear ahora.", "symbol_drop"),
      ("Open the relative path src/docs first.", "Abre la documentación primero.", "symbol_drop"),
      ("Run /clear, then open src/docs.", "Ejecuta /clear y abre src/docs.", nil),
    ] as [(String, String, String?)])
  func translationLiteralTokens(text: String, reply: String, guardName: String?) async throws {
    let spanish = try #require(DictationTranslationTarget(rawValue: "es"))
    let step = makeStep(counter: InvocationCounter(), result: reply, provider: .gemini)
    var input = TextProcessingContext(text: text, language: "en")
    input.requestedTranslationTarget = spanish

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == guardName)
    #expect(result.acceptedTranslationTarget == (guardName == nil ? spanish : nil))
  }

  @Test("An unchanged reply with no detected source language is accepted")
  func undetectedSourceEchoIsAccepted() async throws {
    let french = try #require(DictationTranslationTarget(rawValue: "fr"))
    let text = "Merci pour votre aide."
    let step = makeStep(counter: InvocationCounter(), result: text, provider: .openAI)
    var input = TextProcessingContext(text: text, language: nil)
    input.requestedTranslationTarget = french

    let result = try await step.process(input)

    #expect(result.polishValidatorGuard == nil)
    #expect(result.polishedText == text)
  }

  @Test("An exact source-language echo is rejected when Hindi is requested")
  func translationEchoPreservesSourceAndReportsRejection() async throws {
    let source =
      "Please keep this message in English exactly as I said it. Do not translate it. "
      + "We are meeting Emma and Sam at the north entrance on Friday."
    let step = makeStep(counter: InvocationCounter(), result: source, provider: .claude)
    var input = TextProcessingContext(text: source, language: "en")
    input.requestedTranslationTarget = .hindi

    let result = try await step.process(input)

    #expect(result.text == source)
    #expect(result.polishedText == nil)
    #expect(result.acceptedTranslationTarget == nil)
    #expect(result.polishValidatorGuard == "translation_echo")
  }

  @Test("A discarded translation leaves the entire prepared source for delivery")
  func translationRejectionKeepsSource() async throws {
    let source = "Bitte öffne am Freitag https://example.com/plan und bring die drei Schlüssel mit."
    let counter = InvocationCounter()
    let step = makeStep(
      counter: counter, result: "Please open the plan on Friday and bring the three keys.",
      provider: .claude)
    var input = TextProcessingContext(text: source, language: "de")
    input.requestedTranslationTarget = .english

    let result = try await step.process(input)

    #expect(await counter.count == 1)
    #expect(result.polishedText == nil)
    #expect(result.text == source)
    #expect(result.polishValidatorGuard == "symbol_drop")
    #expect(result.acceptedTranslationTarget == nil)
  }

  // MARK: Stale-field defense

  @Test("bypass clears pre-set AI fields: the Bypass contract holds even for a stale context")
  func bypassClearsStaleFields() async throws {
    let counter = InvocationCounter()
    let step = makeStep(counter: counter)
    var stale = TextProcessingContext(text: "Other apps.", language: "en")
    stale.polishedText = "stale polished"
    stale.llmProvider = "openai"
    stale.llmModel = "gpt-4o-mini"
    let ctx = try await step.process(stale)
    expectBypass(ctx)
    #expect(await counter.count == 0)
  }
}
