import EnviousWisprCore
import Foundation

/// Which telemetry channel a live polish failure earns (#1446).
///
/// `alertingSentryError` means "this is OUR bug." Nothing else earns it.
///
/// The predicate is ownership of the CAUSE, not the shape of the error: could a
/// change to EnviousWispr's own code have prevented this? A user with no key, an
/// exhausted quota, a revoked key, a blocked-content filter, a five-minute
/// dictation, an offline laptop, a provider having an outage — none of those are
/// defects, and none of them should page anyone. They are still worth counting:
/// the rate of each tells us which walls real users hit, which is a prompt to write
/// a guide or add in-app guidance, not to open a bug (founder directive
/// 2026-07-09; `sentry-operations.md` RULE: sentry-for-bugs-posthog-for-behaviour).
///
/// Two cases, not three: both are consumed at the single call site in
/// `TextProcessingRunner`. A third "aggregate alert candidate" state would have no
/// reader on the day it shipped.
public enum PolishFailureTelemetryChannel: Sendable, Equatable {
  /// An alerting Sentry `.error` event, plus the counted `llm.polish_failed`.
  /// Reserved for EnviousWispr's own defects.
  case alertingSentryError
  /// A breadcrumb and the counted `llm.polish_failed` event only. The cause belongs
  /// to the user or to the provider, so no code change of ours would alter the
  /// outcome — but the rate is a product signal worth watching.
  case nonAlertingAnalytics
}

/// The single catalog/adapter for a cloud or local AI-cleanup failure (#945).
///
/// One closed set of distinguishable failure reasons. Each reason owns everything
/// that downstream code needs for that failure:
///   - `telemetryTag` — the low-cardinality Sentry reason tag.
///   - `leadIn` — whether the on-screen notice reads "AI polish failed:" (a real
///     error) or "AI polish skipped:" (not-really-broken: no key yet, too long,
///     timed out).
///   - `message(provider:)` — the actionable, self-contained user sentence.
///   - `composedMessage(provider:)` — `<leadIn> <message>`, the full notice.
///   - `isRetryable` — whether a connector's retry loop should retry this.
///   - `telemetryChannel(provider:)` — whether a live failure pages us or is
///     merely counted (#1446).
///
/// Adding a future warning is a one-file change here: a new case plus its five
/// properties, and (only if it needs new detection) one branch in a provider's
/// `classify`. UI, telemetry, the runner, and `LLMError` are untouched. Note that
/// only `telemetryTag`, `message(provider:)`, and `telemetryChannel(provider:)`
/// are exhaustive switches the compiler will force you to update; `leadIn` and
/// `isRetryable` carry a `default:` and will silently absorb a new case, so read
/// them both before assuming the default is right (#1446).
///
/// `LLMError` carries this through the existing `throws LLMError` contract via the
/// single `LLMError.classified(_:)` case, so the type is `public` only because
/// that public case carries it. The per-connector `classify` functions stay
/// `internal`. The reason never holds raw provider text (privacy: telemetry and
/// the user message both use this closed set, never the provider's error body).
/// #4353 G5: the one reading of a cloud request failure as "the chosen model cannot be used",
/// shared by dictation, Transcribe a File and meeting summaries. True for a cloud provider's
/// model the provider says does not exist (`.modelUnavailable`, 404), and for a leftover
/// audio-input model's refusal of a text request (`.badRequest`, 400). An ordinary model's 400
/// and every key, billing, safety, length or transport failure keep their own meaning.
extension PolishFailureReason {
  public func meansCloudModelUnavailable(provider: LLMProvider, model: String) -> Bool {
    switch provider {
    case .openAI, .gemini, .claude: break
    case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none: return false
    }
    guard !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
    switch self {
    case .modelUnavailable: return true
    case .badRequest: return LLMModelDiscovery.isAudioInputModelID(model)
    default: return false
    }
  }
}

public enum PolishFailureReason: String, Sendable, Equatable, CaseIterable {
  /// No API key configured for the selected cloud provider. A user-configuration
  /// state, not a defect.
  case apiKeyMissing
  /// A key IS configured but the stored value could not be read (corrupt or
  /// inaccessible Keychain entry, entitlement change, migration bug). This is an
  /// EnviousWispr defect and keeps its own alerting fingerprint, which is the
  /// whole reason it is split from `apiKeyMissing` (#1446). The user-facing copy
  /// is deliberately identical: re-entering the key in Settings fixes both.
  case apiKeyUnreadable
  /// The provider rejected the supplied key (401; Gemini `API_KEY_INVALID`).
  case apiKeyRejected
  /// 403: permissions / billing-disabled / API-disabled / region.
  case accessDenied
  /// OpenAI 429 `insufficient_quota` — the account is out of credits.
  case outOfCredits
  /// OpenAI 429 rate limit (transient).
  case rateLimited
  /// Gemini 429 `RESOURCE_EXHAUSTED` — rate OR quota; Gemini does not cleanly
  /// split the two, so the message names both honestly.
  case rateLimitedOrQuota
  /// 404 / model not found / Ollama model not pulled. The user HAS a selection
  /// and it is not installed.
  case modelUnavailable
  /// #1914: no polish model is armed at all. Ollama-only today: it is produced
  /// solely by the readiness preflight seeing an empty model string, which is
  /// the state the never-auto-arm-a-hosted-model refusal creates deliberately.
  /// Never produced by `from(_:)` — no provider error means this, and inventing
  /// one from a 404 would put "you have not chosen a model" in front of a user
  /// who has.
  case noModelSelected
  /// 400 `context_length_exceeded` / token budget — the dictation is too long.
  case inputTooLong
  /// Provider blocked the text (content filter / safety). Best-effort detection.
  case contentBlocked
  /// Offline / DNS / connection lost / Ollama daemon down.
  case providerUnreachable
  /// 500 / 503 — the provider is having problems (transient).
  case providerServerError
  /// Residual 4xx the app constructed wrong (rare).
  case badRequest
  /// A 200 with no usable cleanup text.
  case emptyResponse
  /// Our polish budget was exceeded (the runner's timeout).
  case timedOut
  /// The provider reported it stopped generating at ITS OWN output limit
  /// (#1710: OpenAI `finish_reason=length`, Gemini `finishReason=MAX_TOKENS`,
  /// Claude `stop_reason=max_tokens`). The content is a PARTIAL rewrite;
  /// pasting it would silently delete the tail of the dictation, so the
  /// connectors reject it and the complete pre-polish text falls through.
  /// Under the no-client-ceiling request policy this is a provider/model
  /// condition, not an EnviousWispr defect: counted, never paged.
  case outputTruncated
  /// #5394: "ChatGPT plan" is chosen and no account is signed in, or the account did not grant
  /// plan use. The plan's `apiKeyMissing`.
  case chatGPTSignInNeeded
  /// #5394: OpenAI ended the ChatGPT session. The plan's `apiKeyRejected`.
  case chatGPTSignedOut
  /// #5394: the saved ChatGPT sign-in could not be read. Ours, like `apiKeyUnreadable`.
  case chatGPTSessionUnreadable
  /// #5394: the ChatGPT plan's usage limit is reached.
  case planLimitReached
  /// #5394: OpenAI said this ChatGPT account may not use its plan here.
  case planNotEligible
  /// Unclassified.
  case unknown

  /// Whether the on-screen notice reports a real error ("AI polish failed: ...") or a
  /// not-really-broken skip ("AI polish skipped: ..."). The words themselves live in each
  /// notice's whole sentence (#3142); this is the tone the completion planner reads.
  public enum LeadIn: Sendable, Equatable {
    case failed
    case skipped
  }

  /// Low-cardinality Sentry reason tag (`polish.error_case`).
  public var telemetryTag: String {
    switch self {
    case .apiKeyMissing: return "api_key_missing"
    case .apiKeyUnreadable: return "api_key_unreadable"
    case .apiKeyRejected: return "api_key_rejected"
    case .accessDenied: return "access_denied"
    case .outOfCredits: return "out_of_credits"
    case .rateLimited: return "rate_limited"
    case .rateLimitedOrQuota: return "rate_or_quota"
    case .modelUnavailable: return "model_unavailable"
    case .noModelSelected: return "no_model_selected"
    case .inputTooLong: return "input_too_long"
    case .contentBlocked: return "content_blocked"
    case .providerUnreachable: return "provider_unreachable"
    case .providerServerError: return "provider_server_error"
    case .badRequest: return "bad_request"
    case .emptyResponse: return "empty_response"
    case .timedOut: return "timed_out"
    case .outputTruncated: return "output_truncated"
    case .chatGPTSignInNeeded: return "chatgpt_sign_in_needed"
    case .chatGPTSignedOut: return "chatgpt_signed_out"
    case .chatGPTSessionUnreadable: return "chatgpt_session_unreadable"
    case .planLimitReached: return "plan_limit_reached"
    case .planNotEligible: return "plan_not_eligible"
    case .unknown: return "unknown"
    }
  }

  /// "skipped" for the not-really-broken cases (no usable key yet, too long, timed
  /// out); "failed" for the rest.
  ///
  /// `apiKeyUnreadable` shares `apiKeyMissing`'s arm on purpose: the user sees the
  /// same actionable sentence and the same not-broken tone, because re-entering
  /// the key fixes both. Only the telemetry channel differs (#1446). The shared
  /// arm makes that parity structural rather than something a `default:` could
  /// silently break.
  public var leadIn: LeadIn {
    switch self {
    case .apiKeyMissing, .apiKeyUnreadable, .inputTooLong, .timedOut: return .skipped
    // #1914: explicit, because `default:` here returns `.failed` and would have
    // silently classified "you have not picked a model" as a breakage of ours.
    //
    // Scope of the arm, stated precisely because it is easy to overclaim: the
    // PILL the user actually sees does NOT come through here. It comes from
    // `ollamaPreflightSkipNotice`, which carries `.skipped` itself — so the skip
    // tone on screen survives even without this arm. `notice(provider:)` reads
    // `leadIn` (`composedMessage` builds only the displayed text), and the
    // runner never reaches it for this reason (`TextProcessingRunner`'s
    // `ollamaPreflightSkipNotice ?? notice(provider:)` short-circuits). Verified by mutation: deleting this arm leaves every
    // pill and gate test GREEN and fails only the classification test.
    //
    // It stays because the classification must be true for the next consumer,
    // not because today's screen depends on it.
    case .noModelSelected: return .skipped
    // #1710: a real failure the user should see, explicitly — not left to
    // the default: arm the file header warns about.
    case .outputTruncated: return .failed
    // #5394: nothing broke: the person signs in, or the plan has no room right now.
    case .chatGPTSignInNeeded, .chatGPTSignedOut, .chatGPTSessionUnreadable, .planLimitReached,
      .planNotEligible:
      return .skipped
    default: return .failed
    }
  }

  /// Whether a connector retry loop should retry this failure. Preserves today's
  /// behavior: transient server errors and rate limits retry; everything else
  /// (out-of-credits, key problems, the Gemini rate-or-quota ambiguity, etc.)
  /// fails fast so the actionable notice surfaces immediately.
  public var isRetryable: Bool {
    switch self {
    case .providerServerError, .rateLimited: return true
    // #1710: same-budget retry recovery is unmeasured — no unknown-benefit
    // retry cost on the user's key. Explicit, not default-absorbed.
    case .outputTruncated: return false
    // #1914: explicit though the default already says false. Retrying cannot
    // make a selection appear, and the arm records that this was decided.
    case .noModelSelected: return false
    default: return false
    }
  }

  /// Which telemetry channel a LIVE polish failure earns (#1446).
  ///
  /// `provider` is consulted for exactly ONE reason — `modelUnavailable` — because
  /// that is the only reason whose MEANING changes with where the provider runs:
  /// a model the user never pulled into Ollama is their setup, while a cloud model
  /// our Picker offered and the provider then 404s is a dead id in OUR catalog.
  /// The gate is `.ollama` specifically, not "any local provider": EG-1's server is
  /// one WE spawn and manage. (Today EG-1 reaches the runner only through its own
  /// silent-skip path, so that arm is a guarantee for a future throw, not a live
  /// one.)
  ///
  /// `providerUnreachable` is NOT provider-keyed, though it is tempting. On a cloud
  /// provider it arrives as `URLError.notConnectedToInternet` / `.dataNotAllowed` /
  /// `.internationalRoamingOff` / `.networkConnectionLost` — the user's own network,
  /// VPN, or firewall. Alerting on it would page us for every user who dictates on
  /// a plane. A genuinely broken base URL or ATS setting is not lost with it: that
  /// breaks EVERY cloud user at once and shows up as a `llm.polish_failed` rate
  /// cliff, which is what the durable event exists to make queryable. The same
  /// argument retires the whole "a spike here MIGHT mean we regressed" school of
  /// alerting: a real regression moves the rate, and the rate is now measured.
  ///
  /// Exhaustive on purpose — no `default:`. A future reason is a compile error
  /// until it chooses a channel, which is the only completeness guarantee this
  /// classification gets for free. (Correctness of the choice is a test's job;
  /// see `PolishFailureReasonTests`.)
  public func telemetryChannel(provider: LLMProvider) -> PolishFailureTelemetryChannel {
    switch self {
    // OUR code: we built the request wrong, mis-parsed the response, failed to
    // classify the error, could not read a key we had stored, or blew the polish
    // budget WE set (`timedOut` is our own `TimeoutError`, never a network one).
    case .badRequest, .emptyResponse, .unknown, .apiKeyUnreadable, .chatGPTSessionUnreadable,
      .timedOut:
      return .alertingSentryError
    // A cloud model id our catalog offered but the provider rejects is a dead id
    // we shipped; an Ollama model the user never pulled is their setup.
    case .modelUnavailable:
      return provider == .ollama ? .nonAlertingAnalytics : .alertingSentryError
    // Everything the user or the provider owns: their network, machine, key,
    // account, billing, quota, dictation length, or the provider's own outage and
    // content rules. No code change of ours alters any of these outcomes.
    //
    // These are NOT defects, and treating them as such filed GitHub issues about
    // nothing (#1421 / #1424 / #1423 / #1422 / #1318). They ARE valuable: the
    // `llm.polish_failed` rate per reason tells us which walls real users hit, so
    // we can answer with guides and in-app education (founder directive
    // 2026-07-09). Analytics is where that question gets answered; Sentry is not.
    //
    // (`rateLimitedOrQuota` is the documented blind spot: it would also cover a
    // retry storm of ours. #1446 §14.2.)
    case .providerUnreachable, .apiKeyMissing, .apiKeyRejected, .accessDenied,
      .outOfCredits, .rateLimited, .rateLimitedOrQuota, .providerServerError,
      .contentBlocked, .inputTooLong, .chatGPTSignInNeeded, .chatGPTSignedOut,
      .planLimitReached, .planNotEligible:
      return .nonAlertingAnalytics
    // #1914: a configuration state, not a defect — either the user has not
    // chosen a model yet, or we deliberately declined to choose a hosted one.
    // Counted so the rate is answerable; never paged.
    case .noModelSelected:
      return .nonAlertingAnalytics
    // #1710: with no client ceiling on OpenAI/Gemini and a generous fixed
    // Claude cap, a truncation is the provider's own per-model limit —
    // their condition, counted for the post-ship metric, never paged.
    case .outputTruncated:
      return .nonAlertingAnalytics
    }
  }

  /// The full self-contained notice, one whole sentence per reason and provider (#3142).
  ///
  /// The lead-in is part of each sentence rather than spliced in front of a fragment, because a
  /// translation can reorder the whole thing. The notice's tone travels separately as `leadIn`
  /// (`notice(provider:)`); nothing reads it back out of this text. Always rendered with a
  /// concrete provider by the runner; `name` is the hardcoded display name, never a user host URL.
  public func composedMessage(provider: LLMProvider, claimsPaste: Bool = true) -> String {
    let name = provider.displayName
    let isOllama = provider == .ollama
    switch self {
    case .apiKeyMissing, .apiKeyUnreadable:
      // One arm, not two: copy parity between the two key reasons is a contract
      // (#1446), and a shared arm cannot drift the way two arms can.
      return String(
        localized:
          "AI polish skipped: no \(name) API key set yet. Add one in Settings.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    // #1914: Ollama 401 means the user is signed out and 403 means the selected
    // model requires a subscription. Local Ollama has no authentication layer,
    // so these measured responses need provider-specific guidance without a
    // remoteness fact.
    case .apiKeyRejected:
      return isOllama
        ? String(
          localized:
            "AI polish failed: Ollama isn't signed in. Run ollama signin in Terminal, then try again.",
          comment:
            "Dictation notice: AI polish failed and the original text was used. Keep the command ollama signin as is."
        )
        : String(
          localized:
            "AI polish failed: \(name) rejected your API key. Check or replace it in Settings.",
          comment:
            "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
        )
    case .accessDenied:
      return isOllama
        ? String(
          localized:
            "AI polish failed: that Ollama model requires a subscription. Pick another model or check your Ollama plan.",
          comment: "Dictation notice: AI polish failed and the original text was used.")
        : String(
          localized:
            "AI polish failed: \(name) denied access. Check your provider billing, API access, region, or selected model.",
          comment:
            "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
        )
    case .outOfCredits:
      return String(
        localized:
          "AI polish failed: your \(name) account is out of credits. Check your provider billing.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    case .rateLimited:
      return String(
        localized:
          "AI polish failed: too many requests to \(name) right now. It should work again in a moment.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    case .rateLimitedOrQuota:
      return String(
        localized:
          "AI polish failed: \(name) hit a rate or quota limit. Wait a moment, or check your \(name) billing if it keeps happening.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. Both placeholders are the AI provider's name, such as Gemini; keep them as is."
      )
    case .modelUnavailable:
      return isOllama
        ? String(
          localized:
            "AI polish failed: that Ollama model isn't downloaded yet. Pull it in Ollama or pick another in Settings.",
          comment: "Dictation notice: AI polish failed and the original text was used.")
        : String(
          localized:
            "AI polish failed: the selected \(name) model isn't available. Pick another in Settings.",
          comment:
            "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
        )
    case .noModelSelected:
      return String(
        localized:
          "AI polish skipped: no polish model is selected. Pick one in Settings.",
        comment: "Dictation notice: AI polish was skipped, not broken; the original text was used."
      )
    case .inputTooLong:
      return String(
        localized:
          "AI polish skipped: this dictation is too long for the selected model. Try a shorter one or a larger model in Settings.",
        comment: "Dictation notice: AI polish was skipped, not broken; the original text was used."
      )
    case .contentBlocked:
      if !claimsPaste {
        return String(localized: "AI polish failed: \(name) blocked this text.")
      }
      return String(
        localized:
          "AI polish failed: \(name) blocked this text. Pasted without AI polish.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    case .providerUnreachable:
      return isOllama
        ? String(
          localized:
            "AI polish failed: Ollama isn't reachable. Start Ollama and try again.",
          comment: "Dictation notice: AI polish failed and the original text was used.")
        : String(
          localized:
            "AI polish failed: couldn't reach \(name). Check your internet connection, VPN, or proxy.",
          comment:
            "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
        )
    case .providerServerError:
      return String(
        localized:
          "AI polish failed: \(name) is having problems right now. Try again shortly.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    // #2884: every retrievable production Gemini 400 carried a model the picker
    // let through that cannot polish text (gemini-3.5-transcribe). Name who
    // rejected it and the fix for the three key-holding providers. The sentence
    // does not blame the model: `.badRequest` also covers any unclassified 4xx
    // and the legacy `.requestFailed` shapes below, which prove no model choice.
    // #2884 measured Gemini only, so the other arms keep the prior sentence.
    case .badRequest:
      switch provider {
      case .openAI, .gemini, .claude:
        return String(
          localized:
            "AI polish failed: \(name) rejected the request. Pick another model in Settings.",
          comment:
            "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
        )
      case .ollama, .appleIntelligence, .egOne, .egM, .s1Mini, .none:
        if !claimsPaste {
          return String(localized: "AI polish failed: a configuration problem stopped it.")
        }
        return String(
          localized:
            "AI polish failed: a configuration problem stopped it. Pasted without AI polish.",
          comment: "Dictation notice: AI polish failed and the original text was used.")
      }
    case .emptyResponse:
      return String(
        localized:
          "AI polish failed: \(name) returned no polished text. Try again.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    // #2093: was "the dictation took too long", which blamed the user's input for
    // something the data says it did not cause. Measured across 121 production
    // timeouts: median dictation 106 characters, 26 of 54 Gemini cases under 100,
    // smallest 18. The dictation was almost never long; the provider did not
    // answer inside the budget. A user-facing sentence is a claim like any
    // other, and this one was refuted by our own telemetry.
    case .timedOut:
      if !claimsPaste {
        return String(localized: "AI polish skipped: \(name) did not answer in time.")
      }
      return String(
        localized:
          "AI polish skipped: \(name) did not answer in time. Pasted without AI polish.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    case .unknown:
      if !claimsPaste {
        return String(localized: "AI polish failed: an unexpected error stopped it.")
      }
      return String(
        localized:
          "AI polish failed: an unexpected error stopped it. Pasted without AI polish.",
        comment: "Dictation notice: AI polish failed and the original text was used.")
    case .chatGPTSignInNeeded:
      return String(
        localized: "AI polish skipped: sign in with ChatGPT in Settings.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. ChatGPT is a product name; keep it."
      )
    case .chatGPTSignedOut:
      return String(
        localized: "AI polish skipped: you were signed out of ChatGPT. Sign in again in Settings.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. ChatGPT is a product name; keep it."
      )
    case .chatGPTSessionUnreadable:
      return String(
        localized:
          "AI polish skipped: your ChatGPT sign-in could not be read. Sign in again in Settings.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. ChatGPT is a product name; keep it."
      )
    case .planLimitReached:
      return String(
        localized: "AI polish skipped: your ChatGPT plan limit is reached.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. ChatGPT is a product name; keep it."
      )
    case .planNotEligible:
      return String(
        localized: "AI polish skipped: this ChatGPT account can't use its plan here.",
        comment:
          "Dictation notice: AI polish was skipped, not broken; the original text was used. ChatGPT is a product name; keep it."
      )
    case .outputTruncated:
      if !claimsPaste {
        return String(
          localized:
            "AI polish failed: \(name) ended the response before AI polish finished. Try a shorter dictation or another model."
        )
      }
      return String(
        localized:
          "AI polish failed: \(name) ended the response before AI polish finished. Pasted without AI polish. If this keeps happening, choose another model or use a shorter dictation.",
        comment:
          "Dictation notice: AI polish failed and the original text was used. %@ is the AI provider's name, such as OpenAI; keep it as is."
      )
    }
  }

  /// #1305: the pinned surfaced-skip notice for the Ollama readiness PREFLIGHT
  /// path only (server down / model missing found before any attempt started).
  /// Nil for every other reason. Deliberately distinct from the mid-flight
  /// `composedMessage` copy: at preflight time no attempt failed, so the tone
  /// is the skip lead-in (`ollamaPreflightSkipNotice` carries `.skipped`, which
  /// the completion planner reads), and the "no model is installed" wording never implies
  /// a visible selection the picker may honestly not show. Mid-flight failures
  /// on a running server keep today's `composedMessage(provider:)` copy.
  public var ollamaPreflightSkipMessage: String? {
    switch self {
    case .providerUnreachable:
      return String(
        localized: "AI polish skipped: Ollama isn't running. Start it in Settings → AI Polish.",
        comment:
          "Dictation notice: AI polish was skipped because Ollama is not ready; the original text was used. Settings → AI Polish names a settings page."
      )
    case .modelUnavailable:
      // #1914: was "no model is installed in Ollama", which is false whenever
      // models ARE installed and the armed one simply is not among them — the
      // ordinary case after a delete or rename. It also collided with the empty
      // selection, which now has its own arm below.
      return String(
        localized:
          "AI polish skipped: the selected Ollama model isn't installed. Download it or pick another in Settings → AI Polish.",
        comment:
          "Dictation notice: AI polish was skipped because Ollama is not ready; the original text was used. Settings → AI Polish names a settings page."
      )
    case .noModelSelected:
      return String(
        localized:
          "AI polish skipped: no polish model selected. Pick one in Settings → AI Polish.",
        comment:
          "Dictation notice: AI polish was skipped because Ollama is not ready; the original text was used. Settings → AI Polish names a settings page."
      )
    default:
      return nil
    }
  }

  /// The notice for this reason: its text and its tone, built together so they cannot drift.
  public func notice(provider: LLMProvider, claimsPaste: Bool = true) -> PolishNotice {
    PolishNotice(
      leadIn: leadIn, text: composedMessage(provider: provider, claimsPaste: claimsPaste))
  }

  /// `ollamaPreflightSkipMessage` as a notice. Always skip-toned: that copy is written with
  /// the skipped lead-in.
  public var ollamaPreflightSkipNotice: PolishNotice? {
    ollamaPreflightSkipMessage.map { PolishNotice(leadIn: .skipped, text: $0) }
  }

  /// Maps every error the runner sees directly to a reason: the `.classified`
  /// carrier (unwrap), the legacy `LLMError` cases connectors still throw on the
  /// polish path (empty response, provider-unavailable, model-not-found,
  /// ambiguous invalid-key, rate-limited, request-failed), the runner's own
  /// `TimeoutError`, and a raw `URLError` from a cloud connector whose internal
  /// retries were exhausted. Cancellation-like errors are excluded by the runner
  /// before this is called.
  public static func from(_ error: any Error) -> PolishFailureReason {
    if let llmError = error as? LLMError {
      switch llmError {
      case .classified(let reason):
        return reason
      case .invalidAPIKey:
        // Legacy ambiguous case: read as "key present but rejected". The
        // connectors now disambiguate the no-key path via `.classified(.apiKeyMissing)`.
        return .apiKeyRejected
      case .rateLimited:
        return .rateLimited
      case .emptyResponse:
        return .emptyResponse
      case .providerUnavailable:
        return .providerUnreachable
      case .modelNotFound:
        return .modelUnavailable
      case .requestFailed(let msg):
        return msg.contains("server error") ? .providerServerError : .badRequest
      case .localPolishNotReady(let reason):
        // #1305: the runner handles this case on its dedicated surfaced-skip
        // arm before reaching here. Defensive unwrap for any other caller.
        return reason
      case .cloudModelNotSelected:
        // #4353: the runner handles this on its surfaced-skip arm too. Defensive.
        return .noModelSelected
      case .modelNotReady:
        // The on-device model is not usable yet (still downloading, or
        // org-restricted). Reached since #1446: an Apple Intelligence failure is
        // surfaced, not silently skipped, and the runner now classifies it to
        // count `llm.polish_failed`. `.modelUnavailable` is the truthful reason —
        // it means exactly "the selected model isn't available".
        return .modelUnavailable
      case .frameworkUnavailable,
        .unsupportedInputLanguage, .outputLanguageDrift, .egOneSkipped, .localEngineSkipped:
        // Silent-skip cases the runner never routes here (permanent AFM
        // incapability, language gates, and EG-1 bypasses, #1271). Defensive.
        return .unknown
      }
    }
    if error is TimeoutError { return .timedOut }
    if let urlError = error as? URLError {
      switch urlError.code {
      case .timedOut, .notConnectedToInternet, .cannotFindHost,
        .cannotConnectToHost, .networkConnectionLost, .dnsLookupFailed,
        .dataNotAllowed, .internationalRoamingOff:
        return .providerUnreachable
      default:
        return .unknown
      }
    }
    return .unknown
  }
}

/// The polish notice a dictation ends with: the sentence the user reads and whether it reports a
/// skip or a failure (#3142).
///
/// The completion planner decides whether to show the transient "Polish failed" warning from
/// `leadIn`, never from `text`: the text is translated, and a translated sentence need not start
/// with the translated lead-in. One value carries both so the two cannot disagree.
public struct PolishNotice: Equatable, Sendable {
  public let leadIn: PolishFailureReason.LeadIn
  public let text: String
  package let isTranslationFailure: Bool

  public init(leadIn: PolishFailureReason.LeadIn, text: String) {
    self.init(leadIn: leadIn, text: text, isTranslationFailure: false)
  }

  package init(leadIn: PolishFailureReason.LeadIn, text: String, isTranslationFailure: Bool) {
    self.leadIn = leadIn
    self.text = text
    self.isTranslationFailure = isTranslationFailure
  }

  package static var translationFailureText: String {
    String(localized: "Couldn’t translate. Your original-language text was kept.")
  }
}

/// #4353 D4: the sentence for a chosen cloud model the provider says no longer exists, naming
/// the model the take asked for. One owner below AppKit, so the dictation notice and the
/// Settings surfaces read the same words.
public enum CloudModelNoticeCopy {
  public static func noLongerWorks(_ model: String, provider: LLMProvider) -> String {
    String(
      localized: "\(ModelDisplayName.name(for: model, provider: provider)) no longer works. Select a new cloud model.",
      comment:
        "Notice: the chosen cloud AI model stopped working; the person picks another one. %@ is a model name, such as GPT-4o mini; keep it as is."
    )
  }
}
