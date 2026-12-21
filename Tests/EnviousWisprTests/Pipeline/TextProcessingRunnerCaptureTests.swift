import EnviousWisprCore
import EnviousWisprLLM
import Foundation
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// #945: the runner's classify -> composed-notice + telemetry path. These run a
/// REAL `LLMPolishStep` (with an injected throwing polisher) through the runner,
/// because the capture/compose path only fires for an actual polish step — the
/// runner snapshots `(step as? LLMPolishStep)?.llmProvider/.llmModel` to know the
/// provider and to exclude Apple Intelligence. A bare spy step has no provider,
/// so the existing `TextProcessingRunnerTests` (which use bare spies) keep their
/// legacy raw-message assertions and live in that suite.
@MainActor
@Suite("TextProcessingRunner telemetry + composed notice")
struct TextProcessingRunnerCaptureTests {

  /// A 16-word sentence that clears the polish step's <=3-word short-circuit
  /// (LLMPolishStep.minWordsForPolish) so the injected polisher actually runs.
  private static let longTranscript =
    "so i was thinking we could maybe ship the new thing some time next week or so"

  /// Records every runner capture so a test can assert exactly one fired with the
  /// right reason tag, provider, and metadata.
  @MainActor
  final class CaptureSpy {
    struct Call {
      let error: any Error
      let category: SentryBreadcrumb.ErrorCategory
      let stage: String
      let extra: [String: Any]?
      let tags: [String: String]
      let fingerprintDetail: String?
    }
    private(set) var calls: [Call] = []
    func sink(
      _ error: any Error, _ category: SentryBreadcrumb.ErrorCategory,
      _ stage: String, _ extra: [String: Any]?, _ tags: [String: String],
      _ fingerprintDetail: String?
    ) {
      calls.append(
        Call(
          error: error, category: category, stage: stage, extra: extra, tags: tags,
          fingerprintDetail: fingerprintDetail))
    }
  }

  /// Records every durable `llm.polish_failed` record the runner writes (#1446).
  /// Separate from `CaptureSpy` on purpose: the record fires for EVERY attempted
  /// failure while the alert fires only for the regression-capable subset, so a
  /// test can assert "the failure was counted AND nobody was paged."
  @MainActor
  final class RecordSpy {
    struct Call {
      let provider: String
      let model: String
      let reason: String
      let isTimeout: Bool
      /// #1846: which dictation this failure belongs to.
      let takeID: String?
      /// #4473: the frozen EG-1 size the runner reported (nil for any other provider).
      let modelSize: String?
      let openAIAuth: OpenAIAuthMode?
    }
    private(set) var calls: [Call] = []
    func sink(
      _ provider: String, _ model: String, _ reason: String, _ isTimeout: Bool,
      _ takeID: String?, _ modelSize: String?, _ openAIAuth: OpenAIAuthMode?
    ) {
      calls.append(
        Call(
          provider: provider, model: model, reason: reason, isTimeout: isTimeout,
          takeID: takeID, modelSize: modelSize, openAIAuth: openAIAuth))
    }
  }

  /// Records every `llm.polish_skipped` the runner writes — polish that was never
  /// ATTEMPTED (#1055 / #1271 / #1305). The third seam; it must be silenced under
  /// crash recovery alongside the other two (#1446, cloud review of PR #1460).
  @MainActor
  final class SkipSpy {
    private(set) var calls:
      [(provider: String, reason: String, takeID: String?, modelSize: String?)] = []
    func sink(_ provider: String, _ reason: String, _ takeID: String?, _ modelSize: String?) {
      calls.append((provider: provider, reason: reason, takeID: takeID, modelSize: modelSize))
    }
  }

  /// Polisher that always throws the supplied error. Implements only the legacy
  /// `text:` method; the planner path reaches it via the protocol's default
  /// `envelope:` bridge (same pattern as the reentrancy suite).
  private struct ThrowingPolisher: TranscriptPolisher {
    let makeError: @Sendable () -> any Error
    func polish(
      text: String,
      instructions: PolishInstructions,
      config: LLMProviderConfig,
      onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMResult {
      throw makeError()
    }
  }

  private func makeStep(
    provider: LLMProvider,
    model: String,
    throwing makeError: @escaping @Sendable () -> any Error
  ) -> LLMPolishStep {
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: provider)
    step.llmModel = model
    step.makePolisher = { _, _, _, _ in ThrowingPolisher(makeError: makeError) }
    // #1305: the .ollama entry gate consults a readiness probe before the
    // polisher. These are MID-FLIGHT-path tests (failure on a running server),
    // so the probe reports ready — and never touches a real network.
    // #1914: this suite is about capture/telemetry, not about the daemon's
    // per-model facts, so it arms the readiness gate with unknown facts —
    // today's behaviour for a payload carrying neither field.
    step.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: false, thinks: false))
    }
    return step
  }

  private func makeRunner(
    _ spy: CaptureSpy, _ records: RecordSpy = RecordSpy(), _ skips: SkipSpy = SkipSpy()
  ) -> TextProcessingRunner {
    // throwBelowSeconds 0.0 -> the executor runs every step (never injects a
    // timeout); the polisher's own throw drives the failure.
    let executor = FakeTimeoutExecutor(throwBelowSeconds: 0.0)
    return TextProcessingRunner(
      telemetry: .init(
        captureError: spy.sink, recordPolishFailed: records.sink,
        recordPolishSkipped: skips.sink),
      timeoutExecutor: executor.run)
  }

  // MARK: - Cloud / local classified failures

  @Test(
    "cloud rejected key -> 'rejected' notice, counted, no alert (the user's own key)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "a revoked or mistyped user key is not an EnviousWispr defect")
  )
  func cloudKeyRejected() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") { LLMError.invalidAPIKey }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(
      result.polishError
        == "AI polish failed: OpenAI rejected your API key. Check or replace it in Settings.")
    #expect(spy.calls.isEmpty)
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "api_key_rejected")
    #expect(records.calls.first?.provider == "openAI")
    #expect(records.calls.first?.model == "gpt-4o-mini")
    #expect(records.calls.first?.isTimeout == false)
    #expect(records.calls.first?.modelSize == nil, "a cloud failure never carries an EG-1 size (#4473)")
  }

  /// The five reasons downgraded by founder directive 2026-07-09: each is caused by
  /// the user or the provider, so a GitHub issue would have nothing to fix. Their
  /// COUNT is the product signal (which walls do users hit), never an alert.
  nonisolated static let userAndProviderOwnedFailures: [(PolishFailureReason, String)] = [
    (.providerServerError, "provider_server_error"),
    (.accessDenied, "access_denied"),
    (.contentBlocked, "content_blocked"),
    (.inputTooLong, "input_too_long"),
    (.apiKeyRejected, "api_key_rejected"),
  ]

  @Test(
    "a user- or provider-caused failure is counted and never paged",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "these five filed GitHub issues about nothing"),
    arguments: userAndProviderOwnedFailures
  )
  func userAndProviderFailuresAreCountedNotPaged(
    reason: PolishFailureReason, tag: String
  ) async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      LLMError.classified(reason)
    }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.isEmpty, "\(reason) must never page us")
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == tag)
  }

  @Test(
    "cloud missing key -> skipped notice, counted, and NOBODY is paged",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "user-environment polish failures fired alerting Sentry errors")
  )
  func cloudKeyMissing() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .gemini, model: "gemini-2.0-flash") {
      LLMError.classified(.apiKeyMissing)
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    // The notice the user reads is untouched by the downgrade.
    #expect(
      result.polishError == "AI polish skipped: no Gemini API key set yet. Add one in Settings.")
    #expect(result.polishNotice?.leadIn == .skipped)
    #expect(spy.calls.isEmpty)
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "api_key_missing")
    #expect(records.calls.first?.provider == "gemini")
    #expect(records.calls.first?.model == "gemini-2.0-flash")
  }

  @Test(
    "cloud out-of-credits -> billing notice, counted, no alert (71 of 130 events)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "user-environment polish failures fired alerting Sentry errors")
  )
  func cloudOutOfCredits() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      LLMError.classified(.outOfCredits)
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(
      result.polishError
        == "AI polish failed: your OpenAI account is out of credits. Check your provider billing.")
    #expect(spy.calls.isEmpty)
    #expect(records.calls.first?.reason == "out_of_credits")
  }

  @Test(
    "Ollama unreachable -> Ollama notice, counted, no alert (the user's own machine)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "user-environment polish failures fired alerting Sentry errors")
  )
  func ollamaUnreachable() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .ollama, model: "llama3.2") {
      LLMError.classified(.providerUnreachable)
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(
      result.polishError == "AI polish failed: Ollama isn't reachable. Start Ollama and try again.")
    #expect(result.polishNotice?.leadIn == .failed)
    #expect(spy.calls.isEmpty)
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "provider_unreachable")
    #expect(records.calls.first?.provider == "ollama")
    #expect(records.calls.first?.model == "llama3.2")
  }

  // MARK: - Provider-awareness: the SAME reason, opposite channels

  @Test(
    "an offline user on a CLOUD provider is counted, never paged",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "cloud providerUnreachable alerted on the user's own network")
  )
  func cloudUnreachableIsCountedNotPaged() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    // What a real offline dictation throws, not a hand-made `.classified`.
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      URLError(.notConnectedToInternet)
    }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.isEmpty)
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "provider_unreachable")
    #expect(records.calls.first?.provider == "openAI")
  }

  @Test(
    "a CLOUD model our catalog offered but the provider 404s pages us; the same on Ollama does not",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "model_unavailable conflated our dead catalog id with a model the user never pulled")
  )
  func cloudModelUnavailableAlertsButOllamaDoesNot() async throws {
    let cloudSpy = CaptureSpy()
    let cloudRecords = RecordSpy()
    let cloudStep = makeStep(provider: .gemini, model: "gemini-retired-model") {
      LLMError.classified(.modelUnavailable)
    }
    _ = try await makeRunner(cloudSpy, cloudRecords).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [cloudStep])

    #expect(cloudSpy.calls.count == 1)
    #expect(cloudSpy.calls.first?.fingerprintDetail == "model_unavailable")
    #expect(cloudRecords.calls.count == 1)

    let localSpy = CaptureSpy()
    let localRecords = RecordSpy()
    let localStep = makeStep(provider: .ollama, model: "never-pulled") {
      LLMError.classified(.modelUnavailable)
    }
    _ = try await makeRunner(localSpy, localRecords).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [localStep])

    #expect(localSpy.calls.isEmpty)
    #expect(localRecords.calls.count == 1)
    #expect(localRecords.calls.first?.reason == "model_unavailable")
  }

  @Test("a stored-but-unreadable key pages us with its own fingerprint")
  func apiKeyUnreadableAlerts() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .gemini, model: "gemini-2.0-flash") {
      LLMError.classified(.apiKeyUnreadable)
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    // Same sentence the no-key user reads; a different fingerprint for us.
    #expect(
      result.polishError == "AI polish skipped: no Gemini API key set yet. Add one in Settings.")
    #expect(result.polishNotice?.leadIn == .skipped)
    #expect(spy.calls.count == 1)
    #expect(spy.calls.first?.fingerprintDetail == "api_key_unreadable")
    #expect(records.calls.first?.reason == "api_key_unreadable")
  }

  @Test("a malformed request pages us with an unchanged fingerprint")
  func badRequestAlerts() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      LLMError.classified(.badRequest)
    }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.count == 1)
    let call = try #require(spy.calls.first)
    #expect(call.category == .polishProviderFailed)
    #expect(call.stage == "polish")
    #expect(call.fingerprintDetail == "bad_request")
    #expect(records.calls.first?.reason == "bad_request")
  }

  @Test(
    "an unrecognized URLError pages us with a stable fingerprint through the real capture path (#1525 PR I-C)"
  )
  func unrecognizedURLErrorAlertsWithStableFingerprint() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    // .badURL is not in PolishFailureReason.from's recognized connectivity-code
    // set (PolishFailureReason.swift:345-352), so it falls to `.unknown` — the
    // alerting channel, unlike .notConnectedToInternet's `.providerUnreachable`
    // in `cloudUnreachableIsCountedNotPaged` above.
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") { URLError(.badURL) }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.count == 1)
    let call = try #require(spy.calls.first)
    #expect(call.category == .polishProviderFailed)
    #expect(call.fingerprintDetail == "unknown")
    #expect(records.calls.first?.reason == "unknown")

    // Runtime proof on the supported macOS Swift/Foundation toolchain (#1525 PR I-C):
    // boxing `URLError` as `any Error` produces an `NSError` dynamic value, so a
    // `StableSentryErrorIdentity` conformance is unreachable through this path.
    // The existing `NSError` fallback already produces the stable descriptor.
    //
    // #1525 PR J-1: `makeHandledErrorEvent` is now narrowed, so the spy-captured
    // raw error must go through the SAME normalization the runner's `.live` seam
    // applies before calling it — proving the boundary preserves this exact
    // historical fingerprint, not a fresh assumption about what it does.
    let normalized = SentryCaptureBoundaryError.normalizingGenerationFailure(call.error)
    let event = SentryBreadcrumb.makeHandledErrorEvent(
      normalized, category: call.category, stage: call.stage, extra: call.extra,
      tags: call.tags, fingerprintDetail: call.fingerprintDetail, environment: "test")
    #expect(
      event.fingerprint == [
        "handled_error", "polish_provider_failed", "NSURLErrorDomain#-1000", "unknown", "test",
      ])
    #expect(event.tags?["error.identity"] == "polish.external_url_transport")
  }

  @Test(
    "an unrecognized non-URLError error normalizes to .unexpectedGenerationFailure (#1525 PR J-1)"
  )
  func unrecognizedNonURLErrorNormalizesToUnexpectedGenerationFailure() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    struct OpaqueError: Error {}
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") { OpaqueError() }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.count == 1)
    let call = try #require(spy.calls.first)
    let normalized = SentryCaptureBoundaryError.normalizingGenerationFailure(call.error)
    #expect(normalized.sentrySemanticID == "boundary.unexpected_generation_failure")
  }

  // MARK: - Timeout

  @Test("runner polish-budget timeout -> timed_out tag + is_timeout=true")
  func polishTimeout() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    // The polish step's cloud budget is 15s + 1s per 500 chars (#2093), which is
    // 15.154s for this 77-character fixture; throwing below 16s injects a
    // TimeoutError for it (the executor short-circuits before calling the
    // polisher).
    //
    // #2093: this was 6.0, tuned to the old 5s budget. When the budget moved to
    // 15s the discriminator silently stopped firing — the fake polisher's
    // `requestFailed` ran instead and the test asserted `bad_request` against a
    // name that says `timed_out`. It went RED, which is the good outcome, but the
    // coupling is invisible from the assertion: **any discriminator here is tied
    // to the real cloud budget and must move with it.** Same trap in
    // `HeartPathIntegrationTests.polishTimeoutFallsBackToRawASR`.
    let executor = FakeTimeoutExecutor(throwBelowSeconds: 16.0)
    let runner = TextProcessingRunner(
      telemetry: .init(
        captureError: spy.sink, recordPolishFailed: records.sink,
        recordPolishSkipped: { _, _, _, _ in }),
      timeoutExecutor: executor.run)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      LLMError.requestFailed("unused")
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.count == 1)
    #expect(spy.calls.first?.tags["polish.error_case"] == "timed_out")
    #expect(spy.calls.first?.tags["polish.is_timeout"] == "true")
    #expect(result.polishError?.hasPrefix("AI polish skipped:") == true)
    #expect(result.polishNotice?.leadIn == .skipped)
    // #1446: `is_timeout` reaches the durable record too, not only the alert.
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "timed_out")
    #expect(records.calls.first?.isTimeout == true)
  }

  // MARK: - Apple Intelligence is excluded

  @Test("Apple Intelligence keeps today's exact wording and fires NO runner capture")
  func appleIntelligenceExcluded() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .appleIntelligence, model: "apple-intelligence") {
      LLMError.requestFailed("boom")
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(result.polishError == "AI polish failed: LLM request failed: boom")
    #expect(result.polishNotice?.leadIn == .failed)
    // The alerting capture for on-device polish is owned by the polish step
    // (`captureAFMPolishError`), never by the runner.
    #expect(spy.calls.isEmpty)
    // #1446: ...but the durable COUNT is the runner's, or `llm.polish_failed`
    // would not partition live polish outcomes (AFM successes emit
    // `llm.polish_completed`).
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.provider == "appleIntelligence")
    #expect(records.calls.first?.model == "apple-intelligence")
    #expect(records.calls.first?.reason == "bad_request")
  }

  @Test(
    "an Apple Intelligence model-not-ready failure is counted as model_unavailable",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "surfaced Apple Intelligence failures were absent from llm.polish_failed")
  )
  func appleIntelligenceModelNotReadyIsCounted() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .appleIntelligence, model: "apple-intelligence") {
      LLMError.modelNotReady(.downloadingOrRestricted)
    }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.isEmpty)
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "model_unavailable")
  }

  /// The on-device skips that degrade quietly to raw text (#1080, #1055): a Mac
  /// that cannot run Apple Intelligence at all, and the per-request language gates.
  /// #1448: all three now ALSO emit a `llm.polish_skipped` tag (they previously
  /// emitted nothing at all — the exact gap #1448 fixes).
  nonisolated static let silentAFMSkips: [(LLMError, String)] = [
    (.frameworkUnavailable("pre-macOS-26"), "framework_unavailable"),
    (.unsupportedInputLanguage("de"), "unsupported_input_language"),
    (.outputLanguageDrift(expected: "en", actual: "de"), "output_language_drift"),
  ]

  @Test(
    "a SILENT Apple Intelligence skip is counted as a failure by nothing, but now emits its skip tag",
    arguments: silentAFMSkips)
  func appleIntelligenceSilentSkipsAreNotCounted(error: LLMError, tag: String) async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let skips = SkipSpy()
    let runner = makeRunner(spy, records, skips)
    let step = makeStep(provider: .appleIntelligence, model: "apple-intelligence") { error }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    // Raw deterministic text, no pill, and no FAILURE reported: these degrade
    // quietly by design (#1080, #1055). Counting them as failures would inflate
    // the failure rate.
    #expect(result.polishError == nil)
    #expect(spy.calls.isEmpty)
    #expect(records.calls.isEmpty)
    // #1448: but a skip tag now DOES fire, so the previously-null
    // `dictation.completed.llm_provider` for these dictations gets a reason.
    #expect(skips.calls.count == 1)
    #expect(skips.calls.first?.provider == "appleIntelligence")
    #expect(skips.calls.first?.reason == tag)
  }

  @Test(
    "provider attribution comes from PolishSkipReason, never a stale runner-side snapshot",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1448",
      "a runner-side provider snapshot taken before the step's own, later snapshot could diverge from it"
    )
  )
  func providerAttributionSurvivesRunnerToStepHandoff() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let skips = SkipSpy()
    let runner = makeRunner(spy, records, skips)
    // Configured as .openAI when the runner takes its pre-await snapshot
    // (`polishProviderAtStart`); `onWillProcess` then flips it to `.egOne`
    // BEFORE the step takes its OWN, later snapshot inside `process()`. With
    // `egOneRuntime` nil, the step throws `.egOneSkipped(.notReady)`. If the
    // emitted provider still came from the runner's stale snapshot, this would
    // wrongly report "openAI" instead of "egOne".
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      LLMError.egOneSkipped(.notReady)
    }
    step.setPolish(provider: .openAI)
    step.onWillProcess = { step.setPolish(provider: .egOne) }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(spy.calls.isEmpty)
    #expect(records.calls.isEmpty)
    #expect(skips.calls.count == 1)
    #expect(skips.calls.first?.provider == "egOne")
    #expect(skips.calls.first?.reason == "local_polish_not_ready")
  }

  // MARK: - Existing 11 tags unchanged after consolidation

  @Test(
    "context-window and Ollama-preflight skip tags are byte-identical after routing through PolishSkipReason"
  )
  func existingSkipTagsUnchanged() async throws {
    // Context-window predicted / caught (#1055).
    for (stage, tag) in [
      (AFMContextWindowExceeded.Stage.predicted, "context_window_predicted"),
      (.caught, "context_window_caught"),
    ] {
      let skips = SkipSpy()
      let runner = makeRunner(CaptureSpy(), RecordSpy(), skips)
      let step = makeStep(provider: .appleIntelligence, model: "apple-intelligence") {
        AFMContextWindowExceeded(stage: stage)
      }
      _ = try await runner.run(
        rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])
      #expect(skips.calls.count == 1)
      #expect(skips.calls.first?.provider == "appleIntelligence")
      #expect(skips.calls.first?.reason == tag)
    }

    // Ollama preflight not-ready (#1305): server down / model missing.
    for (readiness, tag) in [
      (OllamaReadiness.serverDown, "local_polish_ollama_server_down"),
      (.modelMissing, "local_polish_ollama_model_missing"),
    ] {
      let skips = SkipSpy()
      let runner = makeRunner(CaptureSpy(), RecordSpy(), skips)
      let step = makeStep(provider: .ollama, model: "llama3.2") {
        LLMError.requestFailed("unused")
      }
      step.ollamaReadinessProbe = { _ in readiness }
      _ = try await runner.run(
        rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])
      #expect(skips.calls.count == 1)
      #expect(skips.calls.first?.provider == "ollama")
      #expect(skips.calls.first?.reason == tag)
    }
  }

  // #3904: the on-device timeout stays silent for dictation, and it is not counted as a bypass,
  // so a file import marks the timed-out section "Not fully polished".
  @Test(
    "an on-device polish timeout routes its skip through the seam, stays silent, and is not a bypass",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "llm.polish_skipped bypassed the seams and leaked from crash recovery"),
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3904"),
    arguments: [
      (LLMProvider.appleIntelligence, "context_window_timeout"),
      (LLMProvider.egOne, "local_polish_timeout"),
      (LLMProvider.s1Mini, "local_polish_timeout"),
    ]
  )
  func appleIntelligenceTimeoutSkipRoutesThroughTheSeam(
    provider: LLMProvider, reason: String
  ) async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let skips = SkipSpy()
    // Every on-device polish budget is far below this, so the executor injects a TimeoutError.
    let executor = FakeTimeoutExecutor(throwBelowSeconds: 10_000)
    let runner = TextProcessingRunner(
      telemetry: .init(
        captureError: spy.sink, recordPolishFailed: records.sink,
        recordPolishSkipped: skips.sink),
      timeoutExecutor: executor.run)
    let step = makeStep(provider: provider, model: provider.rawValue) {
      LLMError.requestFailed("unused")
    }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step],
      takeID: Self.takeA)

    // An on-device timeout on a long dictation degrades quietly to the deterministic text.
    #expect(result.polishError == nil)
    #expect(spy.calls.isEmpty)
    #expect(records.calls.isEmpty)  // no llm.polish_failed record; it was skipped
    #expect(skips.calls.count == 1)
    #expect(
      skips.calls.first?.takeID == Self.takeA,
      "the runner-owned llm.polish_skipped route must carry the frozen take key")
    #expect(skips.calls.first?.provider == provider.rawValue)
    #expect(skips.calls.first?.reason == reason)
    #expect(result.context.polishWasBypassed == false, "a timeout was asked and did not answer")
  }

  @Test(
    "a deliberate silent skip is still counted as a bypass",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3904"),
    arguments: ["contextWindow", "cancellation", "egOneNotReady"]
  )
  func aDeliberateSilentSkipIsStillABypass(arm: String) async throws {
    let spy = CaptureSpy()
    let provider: LLMProvider = arm == "egOneNotReady" ? .egOne : .appleIntelligence
    let step = makeStep(provider: provider, model: provider.rawValue) {
      switch arm {
      case "contextWindow": return AFMContextWindowExceeded(stage: .predicted)
      case "cancellation": return CancellationError()
      default: return LLMError.egOneSkipped(.notReady)
      }
    }
    let result = try await makeRunner(spy).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])
    #expect(result.polishError == nil)
    #expect(spy.calls.isEmpty)
    #expect(result.context.polishWasBypassed == true)
  }

  // MARK: - #4473: the frozen EG-1 size rides the skip and failure seams

  // Loses the per-size split of `llm.polish_skipped` if the runner stops reporting the size.
  @Test("an EG-1 take that is skipped reports its frozen size; an unknown size reports none")
  func eg1SkipReportsTheFrozenSize() async throws {
    let cases: [(LocalPolishModelID?, String?)] = [
      (.egOne(.full), "full"), (.egOne(.mini), "mini"), (.egOne(.micro), "micro"), (nil, nil),
    ]
    for (model, expected) in cases {
      let skips = SkipSpy()
      let runner = makeRunner(CaptureSpy(), RecordSpy(), skips)
      let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
        LLMError.egOneSkipped(.notReady)
      }
      // No runtime for any size: the step skips the take as not ready.
      step.setPolish(provider: .egOne, model: model)
      _ = try await runner.run(
        rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])
      let why = Comment(rawValue: "\(String(describing: model))")
      #expect(skips.calls.count == 1, why)
      #expect(skips.calls.first?.provider == "egOne", why)
      #expect(skips.calls.first?.reason == "local_polish_not_ready", why)
      #expect(skips.calls.first?.modelSize == expected, why)
    }
  }

  // An EG-1 size leaking onto another engine's skip row would mislabel it in every size split.
  @Test("a skipped S1-mini, Ollama or cloud take reports no model size")
  func otherProvidersSkipWithoutASize() async throws {
    let s1Skips = SkipSpy()
    let s1Step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      LLMError.egOneSkipped(.notReady)
    }
    s1Step.setPolish(provider: .s1Mini, model: .s1Mini)
    _ = try await makeRunner(CaptureSpy(), RecordSpy(), s1Skips).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [s1Step])
    #expect(s1Skips.calls.count == 1)
    #expect(s1Skips.calls.first?.provider == "s1Mini")
    #expect(s1Skips.calls.first?.modelSize == nil)

    let ollamaSkips = SkipSpy()
    let ollamaStep = makeStep(provider: .ollama, model: "llama3.2") {
      LLMError.requestFailed("unused")
    }
    ollamaStep.ollamaReadinessProbe = { _ in .serverDown }
    _ = try await makeRunner(CaptureSpy(), RecordSpy(), ollamaSkips).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [ollamaStep])
    #expect(ollamaSkips.calls.count == 1)
    #expect(ollamaSkips.calls.first?.provider == "ollama")
    #expect(ollamaSkips.calls.first?.modelSize == nil)

    let cloudSkips = SkipSpy()
    let cloudStep = makeStep(provider: .openAI, model: "") { LLMError.requestFailed("unused") }
    _ = try await makeRunner(CaptureSpy(), RecordSpy(), cloudSkips).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [cloudStep])
    #expect(cloudSkips.calls.count == 1, "an openAI take with no model is skipped")
    #expect(cloudSkips.calls.first?.provider == "openAI")
    #expect(cloudSkips.calls.first?.modelSize == nil)
  }

  // MARK: - #4287 PR 3: the same local engine writing an EnviousMeet summary

  @Test("a summary on the same local engine or the shared bundled server skips polish with a notice naming the summary engine, counted once, nobody paged")
  func summaryOnSameLocalEngineSkips() async throws {
    // #4319: S1-mini dictation during an EG-1 summary shares the bundled server; the notice and
    // the skip name EG-1, the engine writing the summary.
    for (provider, summary) in [
      (LLMProvider.appleIntelligence, LLMProvider.appleIntelligence),
      (.egOne, .egOne),
      (.ollama, .ollama),
      (.s1Mini, .egOne),
    ] {
      let spy = CaptureSpy()
      let records = RecordSpy()
      let skips = SkipSpy()
      let runner = makeRunner(spy, records, skips)
      // The polisher would throw if it were ever asked: a failure record proves a request ran.
      let step = makeStep(provider: provider, model: "m") { LLMError.requestFailed("asked") }
      step.runningLocalSummary = { summary }

      let result = try await runner.run(
        rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step],
        takeID: Self.takeA)

      #expect(result.polishNotice == SummaryEngineBusy(provider: summary).notice, "\(provider)")
      #expect(result.polishNotice?.leadIn == .skipped)
      #expect(
        result.polishError
          == "AI polish skipped: \(summary.displayName) is writing your EnviousMeet summary.")
      #expect(result.context.polishedText == nil, "\(provider): the deterministic text is delivered")
      #expect(result.context.llmProvider == nil, "\(provider): no provider stamp")
      #expect(spy.calls.isEmpty, "\(provider): no Sentry capture")
      #expect(records.calls.isEmpty, "\(provider): no request ran, nothing failed")
      #expect(skips.calls.count == 1)
      #expect(skips.calls.first?.provider == summary.rawValue)
      #expect(skips.calls.first?.reason == "summary_busy")
      #expect(skips.calls.first?.takeID == Self.takeA)
    }
  }

  @Test("different engines, a hosted Ollama dictation, and an unwired step never skip for a summary")
  func summaryOnAnotherEngineDoesNotSkip() async throws {
    // A summary on Apple Intelligence never touches an OpenAI dictation.
    var cases: [(LLMProvider, LLMProvider?, Bool?)] = [
      (.openAI, .appleIntelligence, nil), (.appleIntelligence, .ollama, nil),
      (.egOne, .appleIntelligence, nil), (.ollama, .egOne, false),
      // A hosted Ollama model is not local, even while a local Ollama summary runs.
      (.ollama, .ollama, true),
    ]
    // The default (file import, re-polish, recovery): nothing running is reported.
    cases.append((.appleIntelligence, nil, nil))
    for (dictation, summary, remote) in cases {
      let records = RecordSpy()
      let skips = SkipSpy()
      let runner = makeRunner(CaptureSpy(), records, skips)
      let step = makeStep(provider: dictation, model: "m") { LLMError.requestFailed("asked") }
      if dictation == .ollama {
        step.ollamaReadinessProbe = { _ in
          .ready(facts: OllamaModelFacts(isRemote: remote ?? false, thinks: false))
        }
      }
      if let summary { step.runningLocalSummary = { summary } }
      _ = try await runner.run(
        rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])
      #expect(
        !skips.calls.contains { $0.reason == "summary_busy" },
        "dictation \(dictation), summary \(String(describing: summary)), remote \(String(describing: remote))")
    }
  }

  @Test("the clash rule, case by case: the same local engine or the shared bundled server")
  func clashRule() {
    let cases: [(LLMProvider, Bool?, LLMProvider?, LLMProvider?)] = [
      // dictation, its Ollama remoteness, running local summary, expected busy engine
      (.appleIntelligence, nil, .appleIntelligence, .appleIntelligence),
      (.egOne, nil, .egOne, .egOne),
      (.ollama, false, .ollama, .ollama),
      (.ollama, true, .ollama, nil),
      (.ollama, nil, .ollama, nil),
      // #4319: both bundled models share one server; an EG-1 summary holds it, so S1-mini
      // dictation skips and the notice names EG-1.
      (.s1Mini, nil, .egOne, .egOne),
      (.egOne, nil, .s1Mini, nil),
      (.egOne, nil, .ollama, nil),
      (.appleIntelligence, nil, .egOne, nil),
      (.openAI, nil, .openAI, nil),
      (.gemini, nil, .gemini, nil),
      (.claude, nil, .claude, nil),
      (.none, nil, .none, nil),
      (.appleIntelligence, nil, nil, nil),
    ]
    for (dictation, remote, summary, expected) in cases {
      #expect(
        SummaryEngineClash.busyEngine(
          dictation: dictation, dictationOllamaRemote: remote, runningLocalSummary: summary)
          == expected,
        "\(dictation) \(String(describing: remote)) \(String(describing: summary))")
    }
  }

  // MARK: - No-false-positive boundary

  @Test("a cancelled cloud request fires no telemetry and surfaces no notice")
  func cancellationLikeIgnored() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") { URLError(.cancelled) }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(result.polishError == nil)
    #expect(spy.calls.isEmpty)
    // A torn-down request is not an attempted-and-failed polish.
    #expect(records.calls.isEmpty)
  }

  @Test("a successful polish fires neither runner-owned skip nor failure telemetry")
  func successNoCapture() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let skips = SkipSpy()
    let runner = makeRunner(spy, records, skips)
    let step = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    step.setPolish(provider: .openAI)
    step.llmModel = "gpt-4o-mini"
    step.makePolisher = { _, _, _, _ in SucceedingPolisher() }

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step])

    #expect(result.polishError == nil)
    #expect(spy.calls.isEmpty)
    #expect(records.calls.isEmpty)
    #expect(skips.calls.isEmpty)
  }

  /// Polisher that returns clean text (no throw) for the success-path test.
  private struct SucceedingPolisher: TranscriptPolisher {
    func polish(
      text: String,
      instructions: PolishInstructions,
      config: LLMProviderConfig,
      onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMResult {
      LLMResult(polishedText: "So I was thinking we could ship the new thing next week.")
    }
  }

  // MARK: - Output truncation contract (#1710) — RED-first against chunk-1 HEAD

  @Test("truncated cloud polish -> complete pre-polish text, one count, no alert")
  func outputTruncatedContract() async throws {
    // Written with a dynamic rawValue lookup during the RED phase; now the
    // typed case is injected directly (per chunk-2 review).
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .gemini, model: "gemini-2.5-flash") {
      LLMError.classified(.outputTruncated)
    }
    // Downstream recorder: proves the COMPLETE pre-polish text continues to
    // the next step after the rejected polish (plan §11 contract).
    let downstream = RecordingStep()

    let result = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [step, downstream])

    // Complete pre-polish text retained exactly; no partial output accepted.
    #expect(result.context.text == Self.longTranscript)
    #expect(downstream.receivedText == Self.longTranscript)
    #expect(result.context.polishedText == nil)
    #expect(result.context.llmProvider == nil)
    #expect(result.context.llmModel == nil)
    // Exact composed notice.
    #expect(
      result.polishError
        == "AI polish failed: Gemini ended the response before AI polish finished. "
        + "Pasted without AI polish. If this keeps happening, "
        + "choose another model or use a shorter dictation.")
    // Exactly one durable count with the right attribution; zero alerts.
    #expect(spy.calls.isEmpty)
    #expect(records.calls.count == 1)
    #expect(records.calls.first?.reason == "output_truncated")
    #expect(records.calls.first?.provider == "gemini")
    #expect(records.calls.first?.model == "gemini-2.5-flash")
    #expect(records.calls.first?.isTimeout == false)
  }

  /// Pass-through step that records the text it receives, proving the
  /// pipeline continues downstream with the complete pre-polish text after
  /// a rejected polish (#1710).
  private final class RecordingStep: TextProcessingStep {
    let name = "Downstream Recorder"
    let isEnabled = true
    let maxDuration: Duration = .seconds(5)
    private(set) var receivedText: String?

    func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
      receivedText = context.text
      return context
    }
  }

  // MARK: - Take key on the polish outcome events (#1846 chunk 7)

  private static let takeA = "9f2c1d84-6b3a-4e07-9c51-0a7d2e6f1b33"

  /// `llm.polish_failed` must name the dictation whose polish failed.
  /// `polish_provider_failed` is one of our highest-volume Sentry issues, so this is
  /// the join that turns "N failures" into "N failures across M people's dictations".
  @Test("a polish failure carries the take key of the dictation being polished")
  func polishFailureCarriesTheTakeKey() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let runner = makeRunner(spy, records)
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") { LLMError.invalidAPIKey }

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step],
      takeID: Self.takeA)

    #expect(records.calls.count == 1)
    #expect(records.calls.first?.takeID == Self.takeA)
  }

  /// The runner FREEZES the key into the context at the start of the chain rather
  /// than reading session state at each emit. A chain can span an await during which
  /// the session moves on, and an emission that read live state then would name a
  /// different dictation than the one whose text it is describing.
  @Test("the take key is frozen into the processing context, so every step sees the same one")
  func takeKeyIsFrozenIntoTheContext() async throws {
    let spy = CaptureSpy()
    let observer = ContextObservingStep()
    let runner = makeRunner(spy)

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [observer],
      takeID: Self.takeA)

    #expect(observer.callCount == 1, "the observer must run exactly once")
    #expect(observer.observedTakeID == Self.takeA)
  }

  /// Absent, never a placeholder — the re-polish and recovery paths legitimately have
  /// no take, and a sentinel would be indistinguishable from a real id in a query.
  @Test("omitting the take key leaves it nil through the whole chain")
  func omittedTakeKeyStaysNil() async throws {
    let spy = CaptureSpy()
    let records = RecordSpy()
    let observer = ContextObservingStep()
    let runner = makeRunner(spy, records)

    _ = try await runner.run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [observer])

    #expect(observer.callCount == 1, "the observer must run exactly once")
    #expect(observer.observedTakeID == nil)
  }

  /// Reads the take key off the context the runner hands each step. Same shape as
  /// `RecordingStep` above, which is this file's established conformer pattern.
  private final class ContextObservingStep: TextProcessingStep {
    let name = "Take Key Observer"
    let isEnabled = true
    let maxDuration: Duration = .seconds(5)
    /// #1846: `observedTakeID` STARTS nil, so a test asserting nil would pass if the
    /// runner never invoked this step at all — a check that cannot reach its subject.
    /// The call count is what makes the nil assertion mean something.
    private(set) var callCount = 0
    private(set) var observedTakeID: String?

    func process(_ context: TextProcessingContext) async throws -> TextProcessingContext {
      callCount += 1
      observedTakeID = context.takeID
      return context
    }
  }

  // MARK: - #3142: the Apple Intelligence notice

  /// One frame around the error's sentence. A translated display message is used when the error
  /// has one; any other error keeps its description, and the log's reason is untouched.
  @Test("The Apple Intelligence notice keeps its English for selected error kinds")
  func appleIntelligenceNoticeEnglish() {
    #expect(
      TextProcessingRunner.appleIntelligenceFailureNotice(for: LLMError.emptyResponse)
        == "AI polish failed: LLM returned an empty response.")
    #expect(
      TextProcessingRunner.appleIntelligenceFailureNotice(for: LLMError.requestFailed("boom"))
        == "AI polish failed: LLM request failed: boom")
    #expect(
      TextProcessingRunner.appleIntelligenceFailureNotice(
        for: LLMError.modelNotReady(.downloadingOrRestricted))
        == "AI polish failed: The on-device model is not ready. It may still be downloading or restricted by your organization. Try again later or use a different provider."
    )
  }

  // MARK: - The take's polish outcome (#3438 chunk 4)

  private struct FixedPolisher: TranscriptPolisher {
    let text: String
    func polish(
      text: String, instructions: PolishInstructions, config: LLMProviderConfig,
      onToken: (@Sendable (String) -> Void)?
    ) async throws -> LLMResult {
      LLMResult(polishedText: self.text)
    }
  }

  @MainActor
  final class ProbeLog {
    var classified: [PolishSetupEvidence] = []
    var recorded: [(String, PolishSetupProblemTag)] = []
    var answer: PolishSetupProblemTag?
    let observedAt = ContinuousClock.now
  }

  private static let take = PolishSetupTakeContext(
    provider: .openAI, model: "gpt-4o-mini", configurationRevision: 7, episode: 3)

  private static func probe(_ log: ProbeLog) -> PolishSetupTakeProbe {
    PolishSetupTakeProbe(
      takeID: "take-A", context: take,
      classify: { log.classified.append($0); return log.answer },
      recordTerminalProblem: { log.recorded.append(($0, $1)) },
      now: { log.observedAt })
  }

  nonisolated static let errorOutcomes:
    [(String, @Sendable () -> any Error, PolishTakeResult, PolishSetupEvidence?)] = [
      ("missing key", { LLMError.classified(.apiKeyMissing) }, .skippedWithNotice, .cloudKeyMissing),
      ("unreadable key", { LLMError.classified(.apiKeyUnreadable) }, .skippedWithNotice, .cloudKeyUnreadable),
      ("rejected key (401)", { LLMError.invalidAPIKey }, .failed, .cloudKeyRejected),
      ("rejected key (classified)", { LLMError.classified(.apiKeyRejected) }, .failed, .cloudKeyRejectedClassified),
      ("out of credits", { LLMError.classified(.outOfCredits) }, .failed, nil),
      ("server error", { LLMError.classified(.providerServerError) }, .failed, nil),
      // #4353: a cloud model the provider says does not exist is typed evidence.
      ("cloud model gone (404)", { LLMError.classified(.modelUnavailable) }, .failed, .cloudModelUnavailable),
      ("local engine not ready", { LLMError.localEngineSkipped(.notReady, .egOne) }, .skippedSilently, .localEngineNotReady),
      ("local engine download pending", { LLMError.egOneSkipped(.downloadPending) }, .skippedSilently, .localEngineDownloadPending),
      ("local engine crashed", { LLMError.localEngineSkipped(.crashed, .egOne) }, .skippedSilently, nil),
      ("Ollama not running", { LLMError.localPolishNotReady(.providerUnreachable) }, .skippedWithNotice, .ollamaUnreachable),
      ("Ollama model missing", { LLMError.localPolishNotReady(.modelUnavailable) }, .skippedWithNotice, .ollamaModelUnavailable),
      ("no Ollama model", { LLMError.localPolishNotReady(.noModelSelected) }, .skippedWithNotice, .ollamaNoModel),
      ("Apple Intelligence missing", { LLMError.frameworkUnavailable("pre-26") }, .skippedSilently, nil),
      ("torn-down request", { URLError(.cancelled) }, .cancelled, nil),
    ]

  @Test(
    "each polish error becomes one outcome with typed evidence, and the notice is unchanged",
    arguments: errorOutcomes)
  func errorOutcome(
    label: String, makeError: @escaping @Sendable () -> any Error, result: PolishTakeResult,
    evidence: PolishSetupEvidence?
  ) async throws {
    let plain = try await makeRunner(CaptureSpy()).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [makeStep(provider: .openAI, model: "gpt-4o-mini", throwing: makeError)])
    let log = ProbeLog()
    let probed = try await makeRunner(CaptureSpy()).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [makeStep(provider: .openAI, model: "gpt-4o-mini", throwing: makeError)],
      polishSetup: Self.probe(log), takeID: "take-A")

    let outcome = try #require(probed.polishTakeOutcome, "\(label)")
    #expect(outcome.result == result, "\(label)")
    #expect(outcome.evidence == evidence, "\(label)")
    #expect(outcome.takeID == "take-A")
    #expect(outcome.context == Self.take)
    // Stamped where the step observed it; never before the run began.
    #expect(outcome.observedAt >= log.observedAt)
    // The app is asked exactly when there is evidence.
    #expect(log.classified == (evidence.map { [$0] } ?? []), "\(label)")
    // What the person reads and the text that ships are untouched by the outcome.
    #expect(probed.polishNotice == plain.polishNotice, "\(label)")
    #expect(probed.context.text == plain.context.text, "\(label)")
    #expect(plain.polishTakeOutcome == nil, "no probe, no outcome")
  }

  /// #1454: Apple Intelligence's two availability errors are evidence for the Apple provider
  /// only. `frameworkUnavailable` stays a silent skip with no notice (no failure pill is added);
  /// `modelNotReady` stays a surfaced failure.
  @Test("#1454: Apple availability errors give Apple-only evidence and keep the silent contract")
  func appleAvailabilityEvidencePreservesFallback() async throws {
    let appleProbe = PolishSetupTakeContext(
      provider: .appleIntelligence, model: "apple", configurationRevision: 7, episode: 3)
    func run(
      provider: LLMProvider, _ makeError: @escaping @Sendable () -> any Error
    ) async throws -> (TextProcessingRunResult, ProbeLog) {
      let log = ProbeLog()
      let probe = PolishSetupTakeProbe(
        takeID: "take-A", context: appleProbe,
        classify: { log.classified.append($0); return log.answer },
        recordTerminalProblem: { log.recorded.append(($0, $1)) },
        now: { log.observedAt })
      let result = try await makeRunner(CaptureSpy()).run(
        rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
        steps: [makeStep(provider: provider, model: "apple", throwing: makeError)],
        polishSetup: probe, takeID: "take-A")
      return (result, log)
    }

    let (unavailable, unavailableLog) = try await run(provider: .appleIntelligence) {
      LLMError.frameworkUnavailable("pre-26")
    }
    let silent = try #require(unavailable.polishTakeOutcome)
    #expect(silent.evidence == .appleUnavailable)
    #expect(silent.result == .skippedSilently)
    #expect(unavailable.polishNotice == nil, "the silent skip adds no notice")
    #expect(unavailableLog.classified == [.appleUnavailable])
    #expect(unavailable.context.text == Self.longTranscript, "the text ships unpolished")

    let (notReady, _) = try await run(provider: .appleIntelligence) {
      LLMError.modelNotReady(.downloadingOrRestricted)
    }
    let failed = try #require(notReady.polishTakeOutcome)
    #expect(failed.evidence == .appleModelNotReady)
    #expect(failed.result == .failed)

    // The same errors from any other provider are not Apple evidence.
    for error in [
      LLMError.frameworkUnavailable("pre-26"), LLMError.modelNotReady(.downloadingOrRestricted),
    ] {
      for provider in [LLMProvider.openAI, .ollama, .egOne] {
        #expect(
          TextProcessingRunner.setupEvidence(from: error, provider: provider, model: "m") == nil,
          "\(provider)")
      }
    }
    #expect(
      TextProcessingRunner.setupEvidence(
        from: LLMError.frameworkUnavailable("x"), provider: .appleIntelligence, model: "apple")
        == .appleUnavailable)
  }

  @Test("a confirmed problem is written on the take's terminal row at classification; unconfirmed is not")
  func confirmedProblemIsRecorded() async throws {
    let log = ProbeLog()
    log.answer = .cloudKeyMissing
    let confirmed = try await makeRunner(CaptureSpy()).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [
        makeStep(provider: .openAI, model: "gpt-4o-mini") { LLMError.classified(.apiKeyMissing) }
      ],
      polishSetup: Self.probe(log), takeID: "take-A")
    #expect(confirmed.polishTakeOutcome?.setupProblem == .cloudKeyMissing)
    #expect(log.recorded.count == 1)
    #expect(log.recorded.first?.0 == "take-A")
    #expect(log.recorded.first?.1 == .cloudKeyMissing)

    let unconfirmedLog = ProbeLog()
    let unconfirmed = try await makeRunner(CaptureSpy()).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil,
      steps: [
        makeStep(provider: .openAI, model: "gpt-4o-mini") { LLMError.localEngineSkipped(.notReady, .egOne) }
      ],
      polishSetup: Self.probe(unconfirmedLog), takeID: "take-A")
    #expect(unconfirmedLog.classified == [.localEngineNotReady])
    #expect(unconfirmed.polishTakeOutcome?.setupProblem == nil)
    #expect(unconfirmedLog.recorded.isEmpty)
  }

  @Test("polished, too short and polish off each have their own outcome, with no evidence")
  func nonErrorOutcomes() async throws {
    func run(_ step: LLMPolishStep, _ text: String) async throws -> PolishTakeOutcome? {
      let log = ProbeLog()
      let result = try await makeRunner(CaptureSpy()).run(
        rawText: text, evidence: .locked("en"), targetAppName: nil, steps: [step],
        polishSetup: Self.probe(log), takeID: "take-A")
      #expect(log.classified.isEmpty)
      #expect(log.recorded.isEmpty)
      return result.polishTakeOutcome
    }
    let polishing = makeStep(provider: .openAI, model: "gpt-4o-mini") { LLMError.emptyResponse }
    polishing.makePolisher = { _, _, _, _ in FixedPolisher(text: "Polished.") }
    #expect(try await run(polishing, Self.longTranscript)?.result == .polished)

    let short = makeStep(provider: .openAI, model: "gpt-4o-mini") { LLMError.emptyResponse }
    #expect(try await run(short, "too short")?.result == .bypassed)

    let off = makeStep(provider: .none, model: "") { LLMError.emptyResponse }
    #expect(try await run(off, Self.longTranscript)?.result == .notRequested)
  }

  @Test("typed errors map to evidence; messages never do")
  func evidenceIsTyped() {
    #expect(
      TextProcessingRunner.setupEvidence(from: LLMError.requestFailed("invalid api key"), provider: .openAI, model: "gpt-x") == nil)
    #expect(TextProcessingRunner.setupEvidence(from: LLMError.classified(.accessDenied), provider: .openAI, model: "gpt-x") == nil)
    #expect(TextProcessingRunner.setupEvidence(from: LLMError.modelNotFound("x"), provider: .openAI, model: "gpt-x") == nil)
    #expect(TextProcessingRunner.setupEvidence(from: URLError(.notConnectedToInternet), provider: .openAI, model: "gpt-x") == nil)
    #expect(
      TextProcessingRunner.setupEvidence(from: LLMError.egOneSkipped(.notReady), provider: .openAI, model: "gpt-x")
        == .localEngineNotReady)
  }

  final class Stamps: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ContinuousClock.Instant?
    func mark() { lock.withLock { value = .now } }
    var marked: ContinuousClock.Instant? { lock.withLock { value } }
  }

  private func outcome(_ step: LLMPolishStep) async throws -> PolishTakeOutcome {
    let result = try await makeRunner(CaptureSpy()).run(
      rawText: Self.longTranscript, evidence: .locked("en"), targetAppName: nil, steps: [step],
      polishSetup: PolishSetupTakeProbe(
        takeID: "take-A", context: Self.take, classify: { _ in nil },
        recordTerminalProblem: { _, _ in }, now: { .now }),
      takeID: "take-A")
    return try #require(result.polishTakeOutcome)
  }

  @Test("an Ollama failure seen after a service update is stamped after it, not at step start")
  func ollamaFailureStampedWhereObserved() async throws {
    let serviceCommit = Stamps()
    let step = makeStep(provider: .ollama, model: "qwen3:4b") { LLMError.emptyResponse }
    step.ollamaReadinessProbe = { _ in
      serviceCommit.mark()  // the service answers while this take's check is in flight
      return .serverDown
    }
    let polish = try await outcome(step)
    #expect(polish.evidence == .ollamaUnreachable)
    #expect(polish.observedAt > (try #require(serviceCommit.marked)))
  }

  @Test("an Ollama success seen after a service update is stamped after it")
  func ollamaSuccessStampedWhereObserved() async throws {
    let serviceCommit = Stamps()
    let step = makeStep(provider: .ollama, model: "qwen3:4b") { LLMError.emptyResponse }
    step.makePolisher = { _, _, _, _ in
      serviceCommit.mark()
      return FixedPolisher(text: "Polished text for the take.")
    }
    let polish = try await outcome(step)
    #expect(polish.result == .polished)
    #expect(polish.observedAt > (try #require(serviceCommit.marked)))
  }

  @Test("a missing key is stamped when the request read it, before anything later in the request")
  func missingKeyStampedAtTheRead() async throws {
    let editorRead = Stamps()
    let step = makeStep(provider: .openAI, model: "gpt-4o-mini") {
      editorRead.mark()  // the editor reads the key again while the request is in flight
      return LLMError.classified(.apiKeyMissing)
    }
    let polish = try await outcome(step)
    #expect(polish.evidence == .cloudKeyMissing)
    #expect(polish.observedAt < (try #require(editorRead.marked)))
    // The request's key read is carried for the saved-key owner to order.
    #expect(polish.keyReadAt == polish.observedAt)
  }

}
