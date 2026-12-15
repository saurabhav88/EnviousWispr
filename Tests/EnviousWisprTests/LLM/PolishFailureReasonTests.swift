import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprLLM

/// #945: the closed `PolishFailureReason` catalog — the single adapter that owns
/// telemetry tag, lead-in, per-provider message, retryability, and the mapping
/// from the errors the runner sees directly to a reason.
@Suite("PolishFailureReason")
struct PolishFailureReasonTests {

  // MARK: - Telemetry tags

  @Test(
    "each reason has its stable low-cardinality telemetry tag",
    arguments: [
      (PolishFailureReason.apiKeyMissing, "api_key_missing"),
      (.apiKeyUnreadable, "api_key_unreadable"),
      (.apiKeyRejected, "api_key_rejected"),
      (.accessDenied, "access_denied"),
      (.outOfCredits, "out_of_credits"),
      (.rateLimited, "rate_limited"),
      (.rateLimitedOrQuota, "rate_or_quota"),
      (.modelUnavailable, "model_unavailable"),
      (.inputTooLong, "input_too_long"),
      (.contentBlocked, "content_blocked"),
      (.providerUnreachable, "provider_unreachable"),
      (.providerServerError, "provider_server_error"),
      (.badRequest, "bad_request"),
      (.emptyResponse, "empty_response"),
      (.timedOut, "timed_out"),
      (.unknown, "unknown"),
    ])
  func telemetryTags(reason: PolishFailureReason, expected: String) {
    #expect(reason.telemetryTag == expected)
  }

  @Test("telemetry tags are unique across all reasons")
  func telemetryTagsUnique() {
    let tags = PolishFailureReason.allCases.map(\.telemetryTag)
    #expect(Set(tags).count == tags.count)
  }

  // MARK: - Lead-in (skipped vs failed)

  @Test(
    "not-really-broken reasons lead with 'AI polish skipped:'",
    arguments: [
      PolishFailureReason.apiKeyMissing,
      PolishFailureReason.apiKeyUnreadable,
      PolishFailureReason.inputTooLong,
      PolishFailureReason.timedOut,
    ])
  func skippedLeadIn(reason: PolishFailureReason) {
    #expect(reason.leadIn == .skipped)
    #expect(reason.composedMessage(provider: .openAI).hasPrefix("AI polish skipped: "))
  }

  @Test(
    "real-error reasons lead with 'AI polish failed:'",
    arguments: [
      PolishFailureReason.apiKeyRejected,
      PolishFailureReason.accessDenied,
      PolishFailureReason.outOfCredits,
      PolishFailureReason.rateLimited,
      PolishFailureReason.rateLimitedOrQuota,
      PolishFailureReason.modelUnavailable,
      PolishFailureReason.contentBlocked,
      PolishFailureReason.providerUnreachable,
      PolishFailureReason.providerServerError,
      PolishFailureReason.badRequest,
      PolishFailureReason.emptyResponse,
      PolishFailureReason.unknown,
    ])
  func failedLeadIn(reason: PolishFailureReason) {
    #expect(reason.leadIn == .failed)
    #expect(reason.composedMessage(provider: .openAI).hasPrefix("AI polish failed: "))
  }

  // MARK: - Retryability

  @Test("only server-error and rate-limited are retryable")
  func retryability() {
    for reason in PolishFailureReason.allCases {
      let expected = reason == .providerServerError || reason == .rateLimited
      #expect(reason.isRetryable == expected, "\(reason) retryable should be \(expected)")
    }
  }

  // MARK: - Messages (copy)

  // MARK: - from(_:) mapping

  @Test("from unwraps the .classified carrier to its reason")
  func fromUnwrapsClassified() {
    for reason in PolishFailureReason.allCases {
      #expect(PolishFailureReason.from(LLMError.classified(reason)) == reason)
    }
  }

  @Test(
    "from maps the legacy LLMError cases connectors still throw on the polish path",
    arguments: [
      (LLMError.invalidAPIKey, PolishFailureReason.apiKeyRejected),
      (.rateLimited, .rateLimited),
      (.emptyResponse, .emptyResponse),
      (.providerUnavailable, .providerUnreachable),
      (.modelNotFound("llama3"), .modelUnavailable),
      (.requestFailed("Ollama server error (HTTP 503)"), .providerServerError),
      (.requestFailed("Invalid response"), .badRequest),
    ])
  func fromMapsLegacyCases(error: LLMError, expected: PolishFailureReason) {
    #expect(PolishFailureReason.from(error) == expected)
  }

  @Test("from maps the runner's own TimeoutError to timedOut")
  func fromMapsTimeout() {
    #expect(PolishFailureReason.from(TimeoutError(seconds: 5)) == .timedOut)
  }

  @Test(
    "from maps connectivity URLErrors to providerUnreachable",
    arguments: [
      URLError.Code.notConnectedToInternet,
      URLError.Code.cannotFindHost,
      URLError.Code.cannotConnectToHost,
      URLError.Code.networkConnectionLost,
      URLError.Code.timedOut,
      URLError.Code.dnsLookupFailed,
    ])
  func fromMapsURLErrors(code: URLError.Code) {
    #expect(PolishFailureReason.from(URLError(code)) == .providerUnreachable)
  }

  @Test("from maps an unrecognized error to unknown")
  func fromMapsUnknown() {
    #expect(PolishFailureReason.from(NSError(domain: "x", code: 1)) == .unknown)
  }

  // MARK: - Adversarial (matcher-set-adversarial-tests)

  @Test("a rate limit is NOT classified as out-of-credits, and vice versa")
  func rateVsCreditsDistinct() {
    #expect(PolishFailureReason.rateLimited != .outOfCredits)
    #expect(
      PolishFailureReason.rateLimited.telemetryTag != PolishFailureReason.outOfCredits.telemetryTag)
    // The out-of-credits user must never be told to "try again in a moment".
    #expect(
      !PolishFailureReason.outOfCredits.composedMessage(provider: .openAI).lowercased().contains(
        "try again"))
  }

  // MARK: - Telemetry channel (#1446)

  /// OUR bugs, on any provider: a request we built wrong, a response we mis-parsed,
  /// an error we failed to classify, a key we stored and then could not read, and
  /// the polish budget WE set expiring. Spelled out longhand rather than derived
  /// from the production switch, so changing the policy forces a deliberate edit
  /// here too.
  private static let alwaysAlerting: Set<PolishFailureReason> = [
    .badRequest, .emptyResponse, .unknown, .apiKeyUnreadable, .timedOut,
    // #5394: a ChatGPT sign-in we saved and then could not read.
    .chatGPTSessionUnreadable,
  ]
  /// The one reason whose MEANING depends on where the provider runs: a model the
  /// user never pulled into Ollama is their setup; a cloud model our Picker offered
  /// and the provider then 404s is a dead id in our catalog.
  private static let alertingUnlessOllama: Set<PolishFailureReason> = [
    .modelUnavailable
  ]
  /// Everything the user or the provider owns: their network, machine, key, account,
  /// billing, quota, dictation length, and the provider's own outage and content
  /// rules. Counted, never paged — no code change of ours alters the outcome, so a
  /// GitHub issue would have nothing to fix. The COUNT is the point: it tells us
  /// which walls users hit, which we answer with guides, not commits.
  private static let neverAlerting: Set<PolishFailureReason> = [
    .providerUnreachable, .apiKeyMissing, .apiKeyRejected, .accessDenied,
    .outOfCredits, .rateLimited, .rateLimitedOrQuota, .providerServerError,
    .contentBlocked, .inputTooLong,
    // #1710: with no client ceiling (or Claude's generous fixed cap), a
    // truncation is the provider's own per-model limit — their condition.
    .outputTruncated,
    // #1914: either the user has not chosen a model, or we deliberately
    // declined to choose a hosted one for them. A configuration state, not a
    // defect, and the count is what tells us how often the refusal fires.
    .noModelSelected,
    // #5394: the person's ChatGPT sign-in and the limits of their own plan.
    .chatGPTSignInNeeded, .chatGPTSignedOut, .planLimitReached, .planNotEligible,
  ]

  @Test(
    "the three expectation sets above partition every reason (no case silently untested)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "user-environment polish failures fired alerting Sentry errors")
  )
  func channelExpectationSetsPartitionAllCases() {
    let union = Self.alwaysAlerting.union(Self.alertingUnlessOllama).union(Self.neverAlerting)
    #expect(union == Set(PolishFailureReason.allCases))
    let overlap =
      Self.alwaysAlerting.intersection(Self.alertingUnlessOllama)
      .union(Self.alwaysAlerting.intersection(Self.neverAlerting))
      .union(Self.alertingUnlessOllama.intersection(Self.neverAlerting))
    #expect(overlap.isEmpty)
  }

  @Test(
    "every (reason x provider) pair lands in its pinned channel",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "user-environment polish failures fired alerting Sentry errors"),
    arguments: PolishFailureReason.allCases, [LLMProvider.openAI, .gemini, .claude, .ollama]
  )
  func telemetryChannelMatrix(reason: PolishFailureReason, provider: LLMProvider) {
    let expected: PolishFailureTelemetryChannel
    if Self.alwaysAlerting.contains(reason) {
      expected = .alertingSentryError
    } else if Self.alertingUnlessOllama.contains(reason) {
      expected = provider == .ollama ? .nonAlertingAnalytics : .alertingSentryError
    } else {
      expected = .nonAlertingAnalytics
    }
    #expect(
      reason.telemetryChannel(provider: provider) == expected,
      "\(reason) on \(provider) should be \(expected)")
  }

  @Test("the provider-keyed reason is the whole point: same reason, opposite channels")
  func providerKeyedChannelsDiverge() {
    for reason in Self.alertingUnlessOllama {
      #expect(reason.telemetryChannel(provider: .ollama) == .nonAlertingAnalytics)
      #expect(reason.telemetryChannel(provider: .openAI) == .alertingSentryError)
      #expect(reason.telemetryChannel(provider: .gemini) == .alertingSentryError)
      #expect(reason.telemetryChannel(provider: .claude) == .alertingSentryError)
    }
  }

  /// A user on a plane, on a train, behind a corporate firewall, or with a VPN up
  /// must never page us — on ANY provider. `from(_:)` maps every one of these
  /// `URLError`s onto `.providerUnreachable`, so the channel must hold for all of
  /// them. This is the founder principle in `sentry-operations.md`
  /// RULE: sentry-for-bugs-posthog-for-behaviour, which names "network" outright.
  @Test(
    "a user network outage is counted, never paged, on every provider",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "cloud providerUnreachable alerted on the user's own network"),
    arguments: [
      URLError.Code.notConnectedToInternet,
      URLError.Code.networkConnectionLost,
      URLError.Code.dataNotAllowed,
      URLError.Code.internationalRoamingOff,
      URLError.Code.cannotFindHost,
      URLError.Code.cannotConnectToHost,
      URLError.Code.dnsLookupFailed,
      URLError.Code.timedOut,
    ]
  )
  func userNetworkOutagesNeverAlert(code: URLError.Code) {
    let reason = PolishFailureReason.from(URLError(code))
    #expect(reason == .providerUnreachable)
    for provider in [LLMProvider.openAI, .gemini, .claude, .ollama] {
      #expect(reason.telemetryChannel(provider: provider) == .nonAlertingAnalytics)
    }
  }

  /// The counterpart: OUR polish budget expiring is `TimeoutError`, not a `URLError`,
  /// and it stays alerting. A budget that shrank or a prompt that ballooned is our
  /// regression, and the two timeouts must not collapse into one channel.
  @Test("our own polish-budget timeout still pages us, unlike a network timeout")
  func ourBudgetTimeoutStillAlerts() {
    #expect(PolishFailureReason.from(TimeoutError(seconds: 5)) == .timedOut)
    #expect(
      PolishFailureReason.timedOut.telemetryChannel(provider: .openAI) == .alertingSentryError)
    #expect(
      PolishFailureReason.from(URLError(.timedOut)).telemetryChannel(provider: .openAI)
        == .nonAlertingAnalytics)
  }

  @Test("the user- and provider-owned reasons never page us, on any provider")
  func userEnvironmentReasonsNeverAlert() {
    for reason in Self.neverAlerting {
      for provider in [LLMProvider.openAI, .gemini, .claude, .ollama] {
        #expect(reason.telemetryChannel(provider: provider) == .nonAlertingAnalytics)
      }
    }
  }

  /// These reasons tell the user "AI polish skipped": nothing is broken. Three of them
  /// still page us, and all three are OURS despite the reassuring copy:
  ///   - `timedOut` — the deadline it blew is a budget WE chose, so a spike means our
  ///     budget shrank or our prompt ballooned.
  ///   - `apiKeyUnreadable` — we stored a key and then could not read it back. Its
  ///     copy is deliberately identical to `apiKeyMissing` (re-entering the key fixes
  ///     both), but only this one is a defect.
  ///   - `chatGPTSessionUnreadable`: the same defect for a saved ChatGPT sign-in (#5394).
  /// The rest are the user's own situation and are counted only. Pinned so a
  /// future tidy-up cannot collapse the notice and the channel into each other: they
  /// answer different questions — "is the user alarmed?" vs "is this our bug?"
  @Test("the only reassuring-looking reasons that still page us are the ones that are ours")
  func onlyOurOwnFailuresAlertAmongSkipNotices() {
    let skipNoticeReasons = PolishFailureReason.allCases.filter { $0.leadIn == .skipped }
    #expect(
      Set(skipNoticeReasons) == [
        .apiKeyMissing, .apiKeyUnreadable, .inputTooLong, .timedOut,
        // #1914: skip tone, deliberately. Declining to arm a hosted model for
        // the user is not a breakage to apologise for. This assertion is the
        // ONLY thing pinning that classification — the pill gets its skip
        // prefix from `ollamaPreflightSkipMessage` directly, so no runtime
        // test can catch a wrong `leadIn` here. Mutation-verified.
        .noModelSelected,
        // #5394: sign in, or the plan has no room; nothing broke.
        .chatGPTSignInNeeded, .chatGPTSignedOut, .chatGPTSessionUnreadable, .planLimitReached,
        .planNotEligible,
      ])

    let alertingSkipNotices = skipNoticeReasons.filter {
      $0.telemetryChannel(provider: .openAI) == .alertingSentryError
    }
    #expect(Set(alertingSkipNotices) == [.timedOut, .apiKeyUnreadable, .chatGPTSessionUnreadable])
  }

  /// The whole point, stated once: alerting is reserved for OUR bugs.
  @Test("nothing outside EnviousWispr's own defects can reach the alerting channel")
  func alertingSetIsExactlyOurBugs() {
    var alerting: Set<PolishFailureReason> = []
    for reason in PolishFailureReason.allCases {
      for provider in [LLMProvider.openAI, .gemini, .claude, .ollama] {
        if reason.telemetryChannel(provider: provider) == .alertingSentryError {
          alerting.insert(reason)
        }
      }
    }
    #expect(
      alerting == [
        .badRequest, .emptyResponse, .unknown, .apiKeyUnreadable, .timedOut,
        .chatGPTSessionUnreadable,
        .modelUnavailable,  // cloud only; Ollama's is the user's un-pulled model
      ])
  }

  // MARK: - The apiKeyMissing / apiKeyUnreadable split (#1446)

  @Test(
    "apiKeyUnreadable is byte-identical to apiKeyMissing everywhere the USER can see",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1446",
      "a Keychain-read defect hid behind a user-configuration state")
  )
  func unreadableKeyCopyParity() {
    let unreadable = PolishFailureReason.apiKeyUnreadable
    let missing = PolishFailureReason.apiKeyMissing
    for provider in [LLMProvider.openAI, .gemini, .claude, .ollama] {
      #expect(
        unreadable.composedMessage(provider: provider)
          == missing.composedMessage(provider: provider))
      // The completion planner keys the skip-vs-hard-failure toast off the notice's tone.
      #expect(unreadable.notice(provider: provider).leadIn == .skipped)
      #expect(
        unreadable.notice(provider: provider).text
          == unreadable.composedMessage(provider: provider))
    }
    #expect(unreadable.leadIn == missing.leadIn)
    #expect(unreadable.leadIn == .skipped)
    #expect(unreadable.isRetryable == missing.isRetryable)
    #expect(unreadable.isRetryable == false)
  }

  @Test("...and differs from apiKeyMissing in exactly the two ways that motivated the split")
  func unreadableKeyTelemetryDiverges() {
    // A distinct Sentry fingerprint...
    #expect(PolishFailureReason.apiKeyUnreadable.telemetryTag == "api_key_unreadable")
    #expect(
      PolishFailureReason.apiKeyUnreadable.telemetryTag
        != PolishFailureReason.apiKeyMissing.telemetryTag)
    // ...and the opposite channel: our defect pages, the user's config does not.
    for provider in [LLMProvider.openAI, .gemini, .claude, .ollama] {
      #expect(
        PolishFailureReason.apiKeyUnreadable.telemetryChannel(provider: provider)
          == .alertingSentryError)
      #expect(
        PolishFailureReason.apiKeyMissing.telemetryChannel(provider: provider)
          == .nonAlertingAnalytics)
    }
  }

  // MARK: - Output truncation (#1710) — RED-first against chunk-1 HEAD

  @Test("outputTruncated exists in the catalog with tag output_truncated")
  func outputTruncatedCaseExists() throws {
    // Written as a dynamic rawValue lookup during the RED phase (compiled
    // against pre-fix code, failed on nil); now also pinned to the typed case.
    let reason = try #require(PolishFailureReason(rawValue: "outputTruncated"))
    #expect(reason == .outputTruncated)
    #expect(reason.telemetryTag == "output_truncated")
    #expect(PolishFailureReason.allCases.contains(.outputTruncated))
  }

  @Test("outputTruncated tag stays unique in the catalog")
  func outputTruncatedTagUnique() {
    let tags = PolishFailureReason.allCases.map(\.telemetryTag)
    #expect(tags.filter { $0 == "output_truncated" }.count == 1)
  }

  @Test("outputTruncated leads with failed, never retries")
  func outputTruncatedLeadInAndRetry() {
    #expect(PolishFailureReason.outputTruncated.leadIn == .failed)
    #expect(PolishFailureReason.outputTruncated.isRetryable == false)
  }

  @Test("outputTruncated is non-alerting for every provider")
  func outputTruncatedChannelNonAlertingEverywhere() {
    for provider in LLMProvider.allCases {
      #expect(
        PolishFailureReason.outputTruncated.telemetryChannel(provider: provider)
          == .nonAlertingAnalytics)
    }
  }

  // MARK: - #3142: every notice, typed out

  /// Every reason and provider's notice, as the pre-catalog code composed it (captured from the
  /// old lead-in + fragment composition and typed out here, so the oracle is independent of the
  /// new whole-sentence code). The tone is checked beside the text: the words carry no state.
  static let englishNotices:
    [(PolishFailureReason, LLMProvider, PolishFailureReason.LeadIn, String)] = [
      (
        .apiKeyMissing, .openAI, .skipped,
        "AI polish skipped: no OpenAI API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .gemini, .skipped,
        "AI polish skipped: no Gemini API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .claude, .skipped,
        "AI polish skipped: no Claude API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .ollama, .skipped,
        "AI polish skipped: no Ollama API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .appleIntelligence, .skipped,
        "AI polish skipped: no Apple Intelligence API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .egOne, .skipped,
        "AI polish skipped: no EG-1 API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .egM, .skipped,
        "AI polish skipped: no EG-M API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .s1Mini, .skipped,
        "AI polish skipped: no S1-mini API key set yet. Add one in Settings."
      ),
      (
        .apiKeyMissing, .none, .skipped,
        "AI polish skipped: no None API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .openAI, .skipped,
        "AI polish skipped: no OpenAI API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .gemini, .skipped,
        "AI polish skipped: no Gemini API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .claude, .skipped,
        "AI polish skipped: no Claude API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .ollama, .skipped,
        "AI polish skipped: no Ollama API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .appleIntelligence, .skipped,
        "AI polish skipped: no Apple Intelligence API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .egOne, .skipped,
        "AI polish skipped: no EG-1 API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .egM, .skipped,
        "AI polish skipped: no EG-M API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .s1Mini, .skipped,
        "AI polish skipped: no S1-mini API key set yet. Add one in Settings."
      ),
      (
        .apiKeyUnreadable, .none, .skipped,
        "AI polish skipped: no None API key set yet. Add one in Settings."
      ),
      (
        .apiKeyRejected, .openAI, .failed,
        "AI polish failed: OpenAI rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .gemini, .failed,
        "AI polish failed: Gemini rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .claude, .failed,
        "AI polish failed: Claude rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .ollama, .failed,
        "AI polish failed: Ollama isn't signed in. Run ollama signin in Terminal, then try again."
      ),
      (
        .apiKeyRejected, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .egOne, .failed,
        "AI polish failed: EG-1 rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .egM, .failed,
        "AI polish failed: EG-M rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .s1Mini, .failed,
        "AI polish failed: S1-mini rejected your API key. Check or replace it in Settings."
      ),
      (
        .apiKeyRejected, .none, .failed,
        "AI polish failed: None rejected your API key. Check or replace it in Settings."
      ),
      (
        .accessDenied, .openAI, .failed,
        "AI polish failed: OpenAI denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .gemini, .failed,
        "AI polish failed: Gemini denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .claude, .failed,
        "AI polish failed: Claude denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .ollama, .failed,
        "AI polish failed: that Ollama model requires a subscription. Pick another model or check your Ollama plan."
      ),
      (
        .accessDenied, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .egOne, .failed,
        "AI polish failed: EG-1 denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .egM, .failed,
        "AI polish failed: EG-M denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .s1Mini, .failed,
        "AI polish failed: S1-mini denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .accessDenied, .none, .failed,
        "AI polish failed: None denied access. Check your provider billing, API access, region, or selected model."
      ),
      (
        .outOfCredits, .openAI, .failed,
        "AI polish failed: your OpenAI account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .gemini, .failed,
        "AI polish failed: your Gemini account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .claude, .failed,
        "AI polish failed: your Claude account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .ollama, .failed,
        "AI polish failed: your Ollama account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .appleIntelligence, .failed,
        "AI polish failed: your Apple Intelligence account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .egOne, .failed,
        "AI polish failed: your EG-1 account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .egM, .failed,
        "AI polish failed: your EG-M account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .s1Mini, .failed,
        "AI polish failed: your S1-mini account is out of credits. Check your provider billing."
      ),
      (
        .outOfCredits, .none, .failed,
        "AI polish failed: your None account is out of credits. Check your provider billing."
      ),
      (
        .rateLimited, .openAI, .failed,
        "AI polish failed: too many requests to OpenAI right now. It should work again in a moment."
      ),
      (
        .rateLimited, .gemini, .failed,
        "AI polish failed: too many requests to Gemini right now. It should work again in a moment."
      ),
      (
        .rateLimited, .claude, .failed,
        "AI polish failed: too many requests to Claude right now. It should work again in a moment."
      ),
      (
        .rateLimited, .ollama, .failed,
        "AI polish failed: too many requests to Ollama right now. It should work again in a moment."
      ),
      (
        .rateLimited, .appleIntelligence, .failed,
        "AI polish failed: too many requests to Apple Intelligence right now. It should work again in a moment."
      ),
      (
        .rateLimited, .egOne, .failed,
        "AI polish failed: too many requests to EG-1 right now. It should work again in a moment."
      ),
      (
        .rateLimited, .egM, .failed,
        "AI polish failed: too many requests to EG-M right now. It should work again in a moment."
      ),
      (
        .rateLimited, .s1Mini, .failed,
        "AI polish failed: too many requests to S1-mini right now. It should work again in a moment."
      ),
      (
        .rateLimited, .none, .failed,
        "AI polish failed: too many requests to None right now. It should work again in a moment."
      ),
      (
        .rateLimitedOrQuota, .openAI, .failed,
        "AI polish failed: OpenAI hit a rate or quota limit. Wait a moment, or check your OpenAI billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .gemini, .failed,
        "AI polish failed: Gemini hit a rate or quota limit. Wait a moment, or check your Gemini billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .claude, .failed,
        "AI polish failed: Claude hit a rate or quota limit. Wait a moment, or check your Claude billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .ollama, .failed,
        "AI polish failed: Ollama hit a rate or quota limit. Wait a moment, or check your Ollama billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence hit a rate or quota limit. Wait a moment, or check your Apple Intelligence billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .egOne, .failed,
        "AI polish failed: EG-1 hit a rate or quota limit. Wait a moment, or check your EG-1 billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .egM, .failed,
        "AI polish failed: EG-M hit a rate or quota limit. Wait a moment, or check your EG-M billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .s1Mini, .failed,
        "AI polish failed: S1-mini hit a rate or quota limit. Wait a moment, or check your S1-mini billing if it keeps happening."
      ),
      (
        .rateLimitedOrQuota, .none, .failed,
        "AI polish failed: None hit a rate or quota limit. Wait a moment, or check your None billing if it keeps happening."
      ),
      (
        .modelUnavailable, .openAI, .failed,
        "AI polish failed: the selected OpenAI model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .gemini, .failed,
        "AI polish failed: the selected Gemini model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .claude, .failed,
        "AI polish failed: the selected Claude model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .ollama, .failed,
        "AI polish failed: that Ollama model isn't downloaded yet. Pull it in Ollama or pick another in Settings."
      ),
      (
        .modelUnavailable, .appleIntelligence, .failed,
        "AI polish failed: the selected Apple Intelligence model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .egOne, .failed,
        "AI polish failed: the selected EG-1 model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .egM, .failed,
        "AI polish failed: the selected EG-M model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .s1Mini, .failed,
        "AI polish failed: the selected S1-mini model isn't available. Pick another in Settings."
      ),
      (
        .modelUnavailable, .none, .failed,
        "AI polish failed: the selected None model isn't available. Pick another in Settings."
      ),
      (
        .noModelSelected, .openAI, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .gemini, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .claude, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .ollama, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .appleIntelligence, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .egOne, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .egM, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .s1Mini, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .noModelSelected, .none, .skipped,
        "AI polish skipped: no polish model is selected. Pick one in Settings."
      ),
      (
        .inputTooLong, .openAI, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .gemini, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .claude, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .ollama, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .appleIntelligence, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .egOne, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .egM, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .s1Mini, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .inputTooLong, .none, .skipped,
        "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings."
      ),
      (
        .contentBlocked, .openAI, .failed,
        "AI polish failed: OpenAI blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .gemini, .failed,
        "AI polish failed: Gemini blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .claude, .failed,
        "AI polish failed: Claude blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .ollama, .failed,
        "AI polish failed: Ollama blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .egOne, .failed,
        "AI polish failed: EG-1 blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .egM, .failed,
        "AI polish failed: EG-M blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .s1Mini, .failed,
        "AI polish failed: S1-mini blocked this text. Pasted without AI polish."
      ),
      (
        .contentBlocked, .none, .failed,
        "AI polish failed: None blocked this text. Pasted without AI polish."
      ),
      (
        .providerUnreachable, .openAI, .failed,
        "AI polish failed: couldn't reach OpenAI. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .gemini, .failed,
        "AI polish failed: couldn't reach Gemini. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .claude, .failed,
        "AI polish failed: couldn't reach Claude. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .ollama, .failed,
        "AI polish failed: Ollama isn't reachable. Start Ollama and try again."
      ),
      (
        .providerUnreachable, .appleIntelligence, .failed,
        "AI polish failed: couldn't reach Apple Intelligence. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .egOne, .failed,
        "AI polish failed: couldn't reach EG-1. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .egM, .failed,
        "AI polish failed: couldn't reach EG-M. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .s1Mini, .failed,
        "AI polish failed: couldn't reach S1-mini. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerUnreachable, .none, .failed,
        "AI polish failed: couldn't reach None. Check your internet connection, VPN, or proxy."
      ),
      (
        .providerServerError, .openAI, .failed,
        "AI polish failed: OpenAI is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .gemini, .failed,
        "AI polish failed: Gemini is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .claude, .failed,
        "AI polish failed: Claude is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .ollama, .failed,
        "AI polish failed: Ollama is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .egOne, .failed,
        "AI polish failed: EG-1 is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .egM, .failed,
        "AI polish failed: EG-M is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .s1Mini, .failed,
        "AI polish failed: S1-mini is having problems right now. Try again shortly."
      ),
      (
        .providerServerError, .none, .failed,
        "AI polish failed: None is having problems right now. Try again shortly."
      ),
      (
        .badRequest, .openAI, .failed,
        "AI polish failed: OpenAI rejected the request. Pick another model in Settings."
      ),
      (
        .badRequest, .gemini, .failed,
        "AI polish failed: Gemini rejected the request. Pick another model in Settings."
      ),
      (
        .badRequest, .claude, .failed,
        "AI polish failed: Claude rejected the request. Pick another model in Settings."
      ),
      (
        .badRequest, .ollama, .failed,
        "AI polish failed: a configuration problem stopped it. Pasted without AI polish."
      ),
      (
        .badRequest, .appleIntelligence, .failed,
        "AI polish failed: a configuration problem stopped it. Pasted without AI polish."
      ),
      (
        .badRequest, .egOne, .failed,
        "AI polish failed: a configuration problem stopped it. Pasted without AI polish."
      ),
      (
        .badRequest, .egM, .failed,
        "AI polish failed: a configuration problem stopped it. Pasted without AI polish."
      ),
      (
        .badRequest, .s1Mini, .failed,
        "AI polish failed: a configuration problem stopped it. Pasted without AI polish."
      ),
      (
        .badRequest, .none, .failed,
        "AI polish failed: a configuration problem stopped it. Pasted without AI polish."
      ),
      (
        .emptyResponse, .openAI, .failed,
        "AI polish failed: OpenAI returned no polished text. Try again."
      ),
      (
        .emptyResponse, .gemini, .failed,
        "AI polish failed: Gemini returned no polished text. Try again."
      ),
      (
        .emptyResponse, .claude, .failed,
        "AI polish failed: Claude returned no polished text. Try again."
      ),
      (
        .emptyResponse, .ollama, .failed,
        "AI polish failed: Ollama returned no polished text. Try again."
      ),
      (
        .emptyResponse, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence returned no polished text. Try again."
      ),
      (
        .emptyResponse, .egOne, .failed,
        "AI polish failed: EG-1 returned no polished text. Try again."
      ),
      (
        .emptyResponse, .egM, .failed,
        "AI polish failed: EG-M returned no polished text. Try again."
      ),
      (
        .emptyResponse, .s1Mini, .failed,
        "AI polish failed: S1-mini returned no polished text. Try again."
      ),
      (
        .emptyResponse, .none, .failed,
        "AI polish failed: None returned no polished text. Try again."
      ),
      (
        .timedOut, .openAI, .skipped,
        "AI polish skipped: OpenAI did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .gemini, .skipped,
        "AI polish skipped: Gemini did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .claude, .skipped,
        "AI polish skipped: Claude did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .ollama, .skipped,
        "AI polish skipped: Ollama did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .appleIntelligence, .skipped,
        "AI polish skipped: Apple Intelligence did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .egOne, .skipped,
        "AI polish skipped: EG-1 did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .egM, .skipped,
        "AI polish skipped: EG-M did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .s1Mini, .skipped,
        "AI polish skipped: S1-mini did not answer in time. Pasted without AI polish."
      ),
      (
        .timedOut, .none, .skipped,
        "AI polish skipped: None did not answer in time. Pasted without AI polish."
      ),
      (
        .outputTruncated, .openAI, .failed,
        "AI polish failed: OpenAI ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .gemini, .failed,
        "AI polish failed: Gemini ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .claude, .failed,
        "AI polish failed: Claude ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .ollama, .failed,
        "AI polish failed: Ollama ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .appleIntelligence, .failed,
        "AI polish failed: Apple Intelligence ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .egOne, .failed,
        "AI polish failed: EG-1 ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .egM, .failed,
        "AI polish failed: EG-M ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .s1Mini, .failed,
        "AI polish failed: S1-mini ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .outputTruncated, .none, .failed,
        "AI polish failed: None ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation."
      ),
      (
        .unknown, .openAI, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .gemini, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .claude, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .ollama, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .appleIntelligence, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .egOne, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .egM, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .s1Mini, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .unknown, .none, .failed,
        "AI polish failed: an unexpected error stopped it. Pasted without AI polish."
      ),
      (
        .chatGPTSignInNeeded, .openAI, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .gemini, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .claude, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .ollama, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .appleIntelligence, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .egOne, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .egM, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .s1Mini, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignInNeeded, .none, .skipped,
        "AI polish skipped: sign in with ChatGPT in Settings."
      ),
      (
        .chatGPTSignedOut, .openAI, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .gemini, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .claude, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .ollama, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .appleIntelligence, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .egOne, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .egM, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .s1Mini, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSignedOut, .none, .skipped,
        "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .openAI, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .gemini, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .claude, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .ollama, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .appleIntelligence, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .egOne, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .egM, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .s1Mini, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .chatGPTSessionUnreadable, .none, .skipped,
        "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings."
      ),
      (
        .planLimitReached, .openAI, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .gemini, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .claude, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .ollama, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .appleIntelligence, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .egOne, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .egM, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .s1Mini, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planLimitReached, .none, .skipped,
        "AI polish skipped: your ChatGPT plan limit is reached."
      ),
      (
        .planNotEligible, .openAI, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .gemini, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .claude, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .ollama, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .appleIntelligence, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .egOne, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .egM, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .s1Mini, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
      (
        .planNotEligible, .none, .skipped,
        "AI polish skipped: this ChatGPT account can't use its plan here."
      ),
    ]

  @Test("every reason and provider keeps its English notice and its tone")
  func everyNoticeKeepsItsEnglish() {
    // Every reason and provider pair appears exactly once: a count alone would let one pair be
    // duplicated while another is missing.
    let expectedPairs = Set(
      PolishFailureReason.allCases.flatMap { reason in
        LLMProvider.allCases.map { "\(reason.rawValue)|\($0.rawValue)" }
      })
    let actualPairs = Set(Self.englishNotices.map { "\($0.0.rawValue)|\($0.1.rawValue)" })
    #expect(actualPairs == expectedPairs)
    #expect(Self.englishNotices.count == expectedPairs.count)
    for (reason, provider, leadIn, text) in Self.englishNotices {
      #expect(reason.composedMessage(provider: provider) == text, "\(reason) \(provider)")
      #expect(reason.notice(provider: provider).leadIn == leadIn, "\(reason) \(provider)")
      #expect(reason.notice(provider: provider).text == text, "\(reason) \(provider)")
    }
  }

  @Test("the three Ollama preflight notices keep their English and are skips")
  func preflightNoticesKeepTheirEnglish() {
    #expect(
      PolishFailureReason.modelUnavailable.ollamaPreflightSkipMessage
        == "AI polish skipped: the selected Ollama model isn't installed. Download it or pick another in Settings → AI Polish."
    )
    #expect(PolishFailureReason.modelUnavailable.ollamaPreflightSkipNotice?.leadIn == .skipped)
    #expect(
      PolishFailureReason.noModelSelected.ollamaPreflightSkipMessage
        == "AI polish skipped: no polish model selected. Pick one in Settings → AI Polish.")
    #expect(PolishFailureReason.noModelSelected.ollamaPreflightSkipNotice?.leadIn == .skipped)
    #expect(
      PolishFailureReason.providerUnreachable.ollamaPreflightSkipMessage
        == "AI polish skipped: Ollama isn't running. Start it in Settings → AI Polish.")
    #expect(PolishFailureReason.providerUnreachable.ollamaPreflightSkipNotice?.leadIn == .skipped)
    let others = PolishFailureReason.allCases.filter {
      ![.providerUnreachable, .modelUnavailable, .noModelSelected].contains($0)
    }
    #expect(others.allSatisfy { $0.ollamaPreflightSkipMessage == nil })
  }
}
