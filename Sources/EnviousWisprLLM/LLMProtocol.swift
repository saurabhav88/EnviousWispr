import EnviousWisprCore
import Foundation

/// Protocol for LLM-based transcript polishing.
public protocol TranscriptPolisher: Sendable {
  /// Polish a transcript using the configured LLM provider.
  /// - Parameters:
  ///   - onToken: Optional streaming callback invoked with each text fragment as it arrives.
  ///              Pass `nil` for batch (non-streaming) behavior.
  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult

  /// Non-Apple results are transport-adapted, not yet source-checked. The caller
  /// owning the original transcript applies removingModelChatter before accepting
  /// the result. Apple performs its own source-aware filtering before its guards.
  ///
  /// Polish using a structured PromptEnvelope (new prompt planner path).
  /// Connectors map roles to their API format. Default implementation bridges
  /// to the legacy method for Apple Intelligence (which never uses this path).
  func polish(
    envelope: PromptEnvelope,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult
}

extension TranscriptPolisher {
  /// Default bridge: extract single-turn pair and delegate to legacy method.
  /// Apple Intelligence connector relies on this default (never uses envelope path).
  public func polish(
    envelope: PromptEnvelope,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    let pair = envelope.asSingleTurn()
    let instructions = PolishInstructions(systemPrompt: pair?.system ?? "")
    let text = pair?.user ?? ""
    return try await polish(
      text: text, instructions: instructions, config: config, onToken: onToken)
  }
}

// MARK: - Preamble Stripping

extension String {
  /// Remove recognized model chatter only when its opening was not dictated.
  /// Recognition remains the existing closed candidate set and shape heuristics.
  /// Source-prefix preservation wins even when another apparent wrapper follows:
  /// visible extra text is safer than silently deleting the user's opening (#3871).
  /// Prompt-specific tag adaptation belongs to the connector, not this decision.
  func strippingLLMPreamble(dictation: String) -> String {
    var result = self.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let sourceWords = Self.cleanupOpeningWords(dictation) else { return result }
    func wasDictated(_ candidate: String) -> Bool {
      guard let words = Self.cleanupOpeningWords(candidate) else { return true }
      return sourceWords.starts(with: words)
    }

    // Helper — does the first line look like an assistant-emitted preamble?
    // (short, ends with ":", starts with a wrapper phrase)
    func firstLineLooksLikePreamble(_ text: String) -> Bool {
      let firstNewline = text.firstIndex(of: "\n") ?? text.endIndex
      let firstLine = text[text.startIndex..<firstNewline]
      guard firstLine.count < 100, firstLine.hasSuffix(":"), !firstLine.isEmpty else {
        return false
      }
      let trimmedFirst = firstLine.trimmingCharacters(in: .whitespaces).lowercased()
      // #2795: "here"/"below" alone also match a dictated list lead-in
      // ("Here are the things we should do before lunch:"), which the model
      // correctly kept and this guard then deleted. A wrapper line has a CLOSED
      // shape: "Here is / Here's / Below is", an optional "the/your", an optional
      // editing adjective, then the thing it wraps. Anchored, so "conversion"
      // and "textile" inside a dictated lead-in cannot match (second-pass
      // review, Q7).
      let wrapperShape =
        #"^(?:here(?: is|'s|’s)|below is) (?:the |your )?"#
        + #"(?:(?:cleaned|corrected|polished|rewritten|edited|revised|updated|fixed|formatted|improved|final|new)(?: up)? )?(?:transcript|text|version):$"#
      let namesWrappedThing =
        trimmedFirst.range(of: wrapperShape, options: .regularExpression) != nil
      return
        namesWrappedThing
        || trimmedFirst.hasPrefix("the corrected")
        || trimmedFirst.hasPrefix("the cleaned")
        || trimmedFirst.hasPrefix("the polished")
        || trimmedFirst.hasPrefix("the rewritten")
        || trimmedFirst.hasPrefix("corrected version")
        || trimmedFirst.hasPrefix("cleaned")
        || trimmedFirst.hasPrefix("polished")
    }

    // Does the first sentence after the acknowledgment look like a short
    // standalone reply (few clauses, short), as cloud LLMs typically produce?
    // This discriminates from user dictation that flows into multi-clause prose.
    // e.g. "I can help with that." (0 commas, 21 chars) => standalone reply.
    //      "here is the plan, we launch the beta on Tuesday..." (multi-comma,
    //       70+ chars) => user prose, do not strip.
    func firstSentenceIsStandaloneReply(_ text: String) -> Bool {
      guard !text.isEmpty else { return false }
      // Find end of first sentence (first . ! ? or newline).
      let terminators: Set<Character> = [".", "!", "?", "\n"]
      var firstSentence = ""
      for ch in text {
        firstSentence.append(ch)
        if terminators.contains(ch) { break }
      }
      let commaCount = firstSentence.filter { $0 == "," }.count
      // Standalone reply: ≤ 60 chars and at most 1 comma. Adjustable.
      return firstSentence.count <= 60 && commaCount <= 1
    }

    // Acknowledgment prefixes. Stripped when followed by EITHER:
    //   a) preamble-line wrapper shape ("Here is the transcript:\n...")
    //   b) short standalone reply ("I can help with that.")
    // Preserved when followed by user prose that flows with commas.
    let acknowledgments = [
      "Certainly!",
      "Sure!",
      "Sure,",
      "Of course!",
      "Got it.",
      "Got it!",
      "Absolutely!",
      "Here you go:",
    ]
    for ack in acknowledgments {
      if result.hasPrefix(ack) {
        if wasDictated(ack) { return result }
        let afterAck = String(result.dropFirst(ack.count))
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if firstLineLooksLikePreamble(afterAck) || firstSentenceIsStandaloneReply(afterAck) {
          result = afterAck
        }
        break
      }
    }

    // Strip the first line if it looks like an assistant preamble.
    if firstLineLooksLikePreamble(result) {
      let firstNewline = result.firstIndex(of: "\n") ?? result.endIndex
      if !wasDictated(String(result[..<firstNewline])) {
        result = String(result[firstNewline...])
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }
    }

    return result
  }

  /// Compare whole words, not punctuation or substrings. Unclassifiable source
  /// boundaries authorize no deletion; combining marks require an existing base.
  private static func cleanupOpeningWords(_ text: String) -> [String]? {
    let scalars = Array(text.precomposedStringWithCanonicalMapping.lowercased().unicodeScalars)
    var words: [String] = []
    var word = ""
    func isMark(_ scalar: Unicode.Scalar) -> Bool {
      switch scalar.properties.generalCategory {
      case .nonspacingMark, .spacingMark, .enclosingMark: true
      default: false
      }
    }
    for (index, scalar) in scalars.enumerated() {
      if isMark(scalar) {
        guard !word.isEmpty else { return nil }
        word.unicodeScalars.append(scalar)
      } else if CharacterSet.alphanumerics.contains(scalar) {
        word.unicodeScalars.append(scalar)
      } else if scalar == "'" || scalar == "’", !word.isEmpty,
        index + 1 < scalars.count,
        CharacterSet.alphanumerics.contains(scalars[index + 1]), !isMark(scalars[index + 1])
      {
        word.append("'")
      } else if !word.isEmpty {
        words.append(word)
        word = ""
      }
    }
    if !word.isEmpty { words.append(word) }
    return words.isEmpty ? nil : words
  }

  /// Strip <transcript> wrapper if echoed back (may be truncated at token limit).
  /// Case-insensitive so both <transcript> and <TRANSCRIPT> are handled. Skipped on
  /// the no-sandwich cloud path so literal dictated tags survive.
  /// Remove only the echoed transcript wrapper, retaining fences and content.
  package func strippingTranscriptTags() -> String {
    replacingOccurrences(
      of: "</?transcript>",
      with: "",
      options: [.regularExpression, .caseInsensitive]
    ).trimmingCharacters(in: .whitespacesAndNewlines)
  }
}

extension LLMResult {
  /// Finalize chatter only at a boundary holding the actual source (#3871).
  /// Apple has already filtered before its guards/classifier and must not run again.
  public func removingModelChatter(dictation: String, provider: LLMProvider) throws -> LLMResult {
    if provider == .appleIntelligence { return self }
    let cleaned = polishedText.strippingLLMPreamble(dictation: dictation)
    if cleaned.isEmpty {
      switch provider {
      case .egOne:
        throw LLMError.localEngineSkipped(.crashed, provider)
      case .s1Mini:
        if LocalPolishEmptyDisposition.classify(input: dictation) == .unexpectedEmpty {
          throw LLMError.localEngineSkipped(.crashed, provider)
        }
      case .none, .appleIntelligence, .egM, .openAI, .gemini, .claude, .ollama:
        break
      }
    }
    // Transport owns whitespace adaptation. An unchanged answer must reach
    // continuation byte-for-byte; this boundary only removes actual chatter.
    let transportTrimmed = polishedText.trimmingCharacters(in: .whitespacesAndNewlines)
    if !cleaned.isEmpty, cleaned.utf8.elementsEqual(transportTrimmed.utf8) { return self }
    return LLMResult(
      polishedText: cleaned, polishMetadata: polishMetadata, stoppedEarly: stoppedEarly,
      localDecode: localDecode, fastPolish: fastPolish)
  }
}

/// Why the on-device Apple Intelligence model cannot be used right now (#1080, #3142).
///
/// One case today, the only one the connector produces. The English sentence stays fixed for
/// logs (`diagnosticDescription`, read through `LLMError.errorDescription`); the screen reads
/// `displayMessage`, which is translated.
public enum ModelNotReadyReason: Sendable, Equatable {
  /// Still downloading, or restricted by the organization.
  case downloadingOrRestricted

  public var diagnosticDescription: String {
    switch self {
    case .downloadingOrRestricted:
      return
        "The on-device model is not ready. It may still be downloading or restricted by your organization. Try again later or use a different provider."
    }
  }

  public var displayMessage: String {
    switch self {
    case .downloadingOrRestricted:
      return String(
        localized:
          "The on-device model is not ready. It may still be downloading or restricted by your organization. Try again later or use a different provider.",
        comment:
          "AI polish error: Apple Intelligence's on-device model can't be used yet. Shown after 'AI polish failed:'."
      )
    }
  }
}

/// Errors that can occur during LLM operations.
public enum LLMError: LocalizedError, Sendable, Equatable {
  case invalidAPIKey
  case requestFailed(String)
  case rateLimited
  case emptyResponse
  case providerUnavailable
  case modelNotFound(String)
  case frameworkUnavailable(String)
  /// The selected on-device Apple Intelligence model is enabled but not usable
  /// right now — still downloading, or restricted by organization policy.
  /// Distinct from `frameworkUnavailable`, which is the PERMANENT "this Mac or
  /// build cannot run Apple Intelligence" state (pre-macOS-26, switched off,
  /// ineligible hardware, not compiled in). `modelNotReady` is TRANSIENT and may
  /// resolve on its own, so the live dictation path keeps surfacing it (the user
  /// learns why polish is temporarily unavailable) instead of silently degrading
  /// to raw text the way the permanent cases do. (#1080) The reason is typed (#3142) so the
  /// screen shows it translated while logs keep the fixed English.
  case modelNotReady(ModelNotReadyReason)
  /// Input language is not supported by the selected provider. Distinct from
  /// `frameworkUnavailable` (global provider state): this fires per-request
  /// when a specific detected language is outside the provider's supported
  /// set. Pipeline falls back to raw text.
  case unsupportedInputLanguage(String)
  /// Post-generation validator detected that the output language differs
  /// from the expected input language (e.g. German input polished as
  /// English). Pipeline falls back to raw text silently; this signal is
  /// kept distinct from `requestFailed` so it never surfaces as "AI polish
  /// failed" in the UI.
  case outputLanguageDrift(expected: String, actual: String)
  /// EG-1 (first-party local server) per-request unavailability (#1271).
  /// Semantics: BYPASS, exactly like the AFM silent-skip family — the user
  /// gets deterministic-cleaned raw text, no provider stamp, no "AI polish
  /// failed" pill. The runner adds this to `isSilentPolishSkip` and emits
  /// `llm.polish_skipped` with the carried reason. NON-retryable by
  /// `LLMRetryPolicy` (#4496: single attempt on `LocalPolishTransport`,
  /// immediate silent bypass on helper failure while background restart runs
  /// for subsequent dictations).
  case egOneSkipped(EGOneSkipReason)
  /// #2649 (cloud review): the same bypass, stamped with the ENGINE that
  /// produced it. Connectors throw `egOneSkipped` because they share one
  /// transport; `LLMPolishStep` wraps it with its own entry snapshot before
  /// the error leaves the step, so attribution never depends on a runner-side
  /// snapshot (#1448) and an S1-mini skip is never counted as EG-1's.
  case localEngineSkipped(EGOneSkipReason, LLMProvider)
  /// #1305: the Ollama readiness preflight found local polish not usable —
  /// server down (`.providerUnreachable`) or armed model not installed
  /// (`.modelUnavailable`). Thrown by the `LLMPolishStep` entry gate BEFORE any
  /// polisher construction or connector retry loop. Semantics: a SURFACED SKIP,
  /// the third class between Failure and Bypass — `polishedText` nil, no
  /// provider stamp, user notice YES (skipped tone, pinned copy in
  /// `PolishFailureReason.ollamaPreflightSkipMessage`), Sentry capture NO,
  /// PostHog `llm.polish_skipped` YES. Non-retryable by `LLMRetryPolicy`.
  case localPolishNotReady(PolishFailureReason)
  /// #4353 D3: a cloud provider (OpenAI, Gemini, Claude) is chosen but no model is. Thrown by the
  /// `LLMPolishStep` entry gate BEFORE any key read, connector or request. A SURFACED SKIP, the
  /// same class as `localPolishNotReady`: deterministic text kept, no provider stamp, a
  /// skipped-tone notice, `llm.polish_skipped` once, no Sentry capture, never retried. The
  /// provider is the step's entry snapshot.
  case cloudModelNotSelected(LLMProvider)
  /// A cloud/Ollama polish failure carrying its specific classified reason
  /// (#945). The single adapter that threads the rich `PolishFailureReason`
  /// catalog through the existing `throws LLMError` contract: connectors throw
  /// this on the polish path, and the runner unwraps it for the on-screen notice
  /// and the telemetry reason tag. The pre-existing specific cases stay for the
  /// Settings model-discovery path and backward compatibility.
  case classified(PolishFailureReason)

  public var errorDescription: String? {
    switch self {
    case .invalidAPIKey: return "Invalid API key."
    case .requestFailed(let msg): return "LLM request failed: \(msg)"
    case .rateLimited: return "Rate limited. Please try again later."
    case .emptyResponse: return "LLM returned an empty response."
    case .providerUnavailable: return "LLM provider is unavailable."
    case .modelNotFound(let model):
      return "Ollama model '\(model)' is not pulled. Run: ollama pull \(model)"
    case .frameworkUnavailable(let reason):
      return reason
    case .modelNotReady(let reason):
      return reason.diagnosticDescription
    case .unsupportedInputLanguage(let code):
      return
        "Apple Intelligence does not support the input language '\(code)' for on-device polishing."
    case .outputLanguageDrift(let expected, let actual):
      return "LLM polish output drifted from expected language '\(expected)' to '\(actual)'."
    case .egOneSkipped(let reason):
      // Silent bypass — never an on-screen notice; log/debug reads only.
      return "EG-1 polish skipped (\(String(describing: reason)))."
    case .localEngineSkipped(let reason, let provider):
      return "\(provider.displayName) polish skipped (\(String(describing: reason)))."
    case .localPolishNotReady(let reason):
      // Surfaced skip (#1305) — the on-screen notice is the pinned copy in
      // `PolishFailureReason.ollamaPreflightSkipMessage`, composed by the
      // runner. This generic description exists only for logs.
      return "Local polish not ready (\(reason.telemetryTag))."
    case .cloudModelNotSelected(let provider):
      // Surfaced skip; the on-screen notice is composed by the runner. Logs only.
      return "No \(provider.rawValue) model selected."
    case .classified(let reason):
      // The user-facing, provider-specific notice is composed by the runner via
      // `reason.composedMessage(provider:)`. This generic description exists only
      // for logs / incidental `localizedDescription` reads where no provider is
      // known — it is never the on-screen notice.
      return "AI polish failed (\(reason.telemetryTag))."
    }
  }

  /// The sentence a screen shows for this error, in the app's language (#3142), or nil when the
  /// error has no translated display copy. `errorDescription` stays fixed English because logs
  /// read it (TextProcessingRunner's failure reason, for one). `.emptyResponse` reaches the Apple Intelligence polish
  /// notice and `.requestFailed` the Settings key check (its detail is provider or system text
  /// and passes through as is).
  /// `.modelNotReady` reaches the Apple Intelligence notice too, through its typed reason.
  public var localizedDisplayMessage: String? {
    switch self {
    case .emptyResponse:
      return String(
        localized: "LLM returned an empty response.",
        comment: "AI polish error: the model returned no text. Shown after 'AI polish failed:'.")
    case .requestFailed(let detail):
      return String(
        localized: "LLM request failed: \(detail)",
        comment:
          "AI Polish settings: checking the API key failed. %@ is technical detail from the provider or the system, such as HTTP 500; keep it as is."
      )
    case .modelNotReady(let reason):
      return reason.displayMessage
    default:
      return nil
    }
  }

  public static func == (lhs: LLMError, rhs: LLMError) -> Bool {
    switch (lhs, rhs) {
    case (.invalidAPIKey, .invalidAPIKey),
      (.rateLimited, .rateLimited),
      (.emptyResponse, .emptyResponse),
      (.providerUnavailable, .providerUnavailable):
      return true
    case (.requestFailed(let a), .requestFailed(let b)),
      (.modelNotFound(let a), .modelNotFound(let b)),
      (.frameworkUnavailable(let a), .frameworkUnavailable(let b)),
      (.unsupportedInputLanguage(let a), .unsupportedInputLanguage(let b)):
      return a == b
    case (.modelNotReady(let a), .modelNotReady(let b)):
      return a == b
    case (.outputLanguageDrift(let le, let la), .outputLanguageDrift(let re, let ra)):
      return le == re && la == ra
    case (.egOneSkipped(let a), .egOneSkipped(let b)):
      return a == b
    case (.localEngineSkipped(let a, let pa), .localEngineSkipped(let b, let pb)):
      return a == b && pa == pb
    case (.localPolishNotReady(let a), .localPolishNotReady(let b)):
      return a == b
    case (.cloudModelNotSelected(let a), .cloudModelNotSelected(let b)):
      return a == b
    case (.classified(let a), .classified(let b)):
      return a == b
    default:
      return false
    }
  }
}

// MARK: - Sentry identity

/// Pins each case's Sentry grouping key to the exact string it has been
/// sending in production, so the identity survives any future add/remove of
/// a case (#1525 PR E; mirrors `HeartPathError`/`OutputClassifierError`).
///
/// The 13 descriptors below are NOT derived — they were MEASURED against
/// shipping code (both a throwaway `swift test` and the canonical
/// `scripts/xcode-test.sh` Xcode-engine run agree) and cross-checked against
/// live Sentry issue titles (`docs/audits/2026-07-14-1525-pr-e-preflight.md`).
/// The bridged codes do NOT follow source declaration order — they group by
/// associated-value payload shape, sequential by declaration order within
/// each shape group. Live data proves this has already drifted release to
/// release for `.classified` (`#6` on dist 2.2.1, `#8` on dist 2.3.1) — this
/// pin freezes it going forward.
///
/// NEVER change any of these shipped `sentryFingerprintDescriptor` values:
/// doing so would split an existing production Sentry issue's history in
/// two. A NEW case gets a fresh unused number, never a reused one. Both
/// switches are exhaustive, so a new case cannot compile until it declares
/// its own identity here.
extension LLMError: StableSentryErrorIdentity {
  public var sentryFingerprintDescriptor: String {
    switch self {
    case .requestFailed: return "EnviousWisprLLM.LLMError#0"
    case .modelNotFound: return "EnviousWisprLLM.LLMError#1"
    case .frameworkUnavailable: return "EnviousWisprLLM.LLMError#2"
    case .modelNotReady: return "EnviousWisprLLM.LLMError#3"
    case .unsupportedInputLanguage: return "EnviousWisprLLM.LLMError#4"
    case .outputLanguageDrift: return "EnviousWisprLLM.LLMError#5"
    case .egOneSkipped: return "EnviousWisprLLM.LLMError#6"
    case .localEngineSkipped: return "EnviousWisprLLM.LLMError#13"
    case .localPolishNotReady: return "EnviousWisprLLM.LLMError#7"
    case .classified: return "EnviousWisprLLM.LLMError#8"
    case .invalidAPIKey: return "EnviousWisprLLM.LLMError#9"
    case .rateLimited: return "EnviousWisprLLM.LLMError#10"
    case .emptyResponse: return "EnviousWisprLLM.LLMError#11"
    case .providerUnavailable: return "EnviousWisprLLM.LLMError#12"
    // #4353: a fresh number. Never captured today (a surfaced skip), pinned anyway.
    case .cloudModelNotSelected: return "EnviousWisprLLM.LLMError#14"
    }
  }

  public var sentrySemanticID: String {
    switch self {
    case .requestFailed: return "llm.request_failed"
    case .modelNotFound: return "llm.model_not_found"
    case .frameworkUnavailable: return "llm.framework_unavailable"
    case .modelNotReady: return "llm.model_not_ready"
    case .unsupportedInputLanguage: return "llm.unsupported_input_language"
    case .outputLanguageDrift: return "llm.output_language_drift"
    case .egOneSkipped: return "llm.eg_one_skipped"
    case .localEngineSkipped: return "llm.local_engine_skipped"
    case .localPolishNotReady: return "llm.local_polish_not_ready"
    case .classified: return "llm.classified"
    case .invalidAPIKey: return "llm.invalid_api_key"
    case .rateLimited: return "llm.rate_limited"
    case .emptyResponse: return "llm.empty_response"
    case .providerUnavailable: return "llm.provider_unavailable"
    case .cloudModelNotSelected: return "llm.cloud_model_not_selected"
    }
  }
}

/// Why an EG-1 polish was silently bypassed (#1271). This enum carries domain
/// meaning only; `PolishSkipReason` in `EnviousWisprPipeline` solely owns
/// telemetry serialization (#1448/#1461 — it used to double as the
/// `llm.polish_skipped` reason string via `String` rawValue, which made it a
/// second serialization authority alongside `PolishSkipReason`).
public enum EGOneSkipReason: Sendable, Equatable {
  /// Provider selected but no runtime handle / server not ready (booting,
  /// paused for memory pressure, or failed).
  case notReady
  /// Model artifact not downloaded/verified yet.
  case downloadPending
  /// Server unreachable mid-request (crashed; connector already retried
  /// once to cover the restart window).
  case crashed
  /// Input exceeds the manifest context budget — polish whole or not at
  /// all, never a silent truncation.
  case inputTooLong
  /// The server stopped generation at the max_tokens cap
  /// (finish_reason == length): the content is a PARTIAL rewrite, and
  /// pasting it would be exactly the silent truncation the contract
  /// forbids (#1271 cloud review). Skip whole → raw fallback.
  case outputTruncated
}
