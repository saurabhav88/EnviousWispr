import Foundation

// MARK: - Detection Result

/// Outcome of a language detection call.
///
/// Produced by `LanguageDetector` and consumed by the pipeline and prompt layers.
/// When `abstained` is true (or `tier == .abstain`), `lang` is nil and the caller
/// should let the Whisper decode's own language detection run by passing `nil` into
/// `TranscriptionOptions.language`.
public struct LanguageDetectionResult: Sendable, Equatable {
  public let lang: String?  // ISO 639-1, nil if abstaining
  public let confidence: Double  // top-1 probability, 0 if abstained
  public let margin: Double  // top-1 minus top-2 probability
  public let tier: LanguageConfidenceTier
  public let voicedDuration: TimeInterval
  public let abstained: Bool
  public let usedSessionPrior: Bool

  public init(
    lang: String?,
    confidence: Double,
    margin: Double,
    tier: LanguageConfidenceTier,
    voicedDuration: TimeInterval,
    abstained: Bool,
    usedSessionPrior: Bool
  ) {
    self.lang = lang
    self.confidence = confidence
    self.margin = margin
    self.tier = tier
    self.voicedDuration = voicedDuration
    self.abstained = abstained
    self.usedSessionPrior = usedSessionPrior
  }

  /// Convenience: an abstain result with no detected language.
  public static func abstain(voicedDuration: TimeInterval) -> LanguageDetectionResult {
    LanguageDetectionResult(
      lang: nil,
      confidence: 0,
      margin: 0,
      tier: .abstain,
      voicedDuration: voicedDuration,
      abstained: true,
      usedSessionPrior: false
    )
  }
}

/// Confidence tier used to gate prompt injection (see spec § Prompt injection).
public enum LanguageConfidenceTier: String, Sendable, Equatable, Codable {
  case locked  // user pinned a specific language
  case highAuto  // prob >= 0.80 AND margin >= 0.25
  case mediumAuto  // prob >= 0.65 AND margin >= 0.20
  case lowAuto  // below medium thresholds (no lexical prompt)
  case abstain  // below short-clip thresholds or no voiced speech
}

// MARK: - Language Mode setting

/// Requested written language for dictation translation. Independent of the
/// spoken-language lock, which still controls recognition and source cleanup.
/// #5005: any language the app can dictate (`LanguageTypes.whisperSupportedLanguages`),
/// stored by its code. The pilot's three targets keep their saved values.
public struct DictationTranslationTarget: RawRepresentable, Hashable, Sendable {
  public let rawValue: String

  /// Nil for an empty or unknown code, so a stale saved value reads as "same as spoken".
  public init?(rawValue: String) {
    let code = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard LanguageTypes.whisperSupportedLanguages.contains(code) else { return nil }
    self.rawValue = code
  }

  public static let english = Self(rawValue: "en")!
  public static let german = Self(rawValue: "de")!
  public static let hindi = Self(rawValue: "hi")!

  /// The language's English name for the translate prompt. Whisper's `jw` is Javanese,
  /// whose ISO code is `jv`.
  package var promptName: String {
    Locale(identifier: "en")
      .localizedString(forLanguageCode: rawValue == "jw" ? "jv" : rawValue) ?? rawValue
  }

  /// True when the spoken language is already this target, so nothing needs translating.
  /// `LanguageNormalizer.baseCode` folds Cantonese into Chinese and Nynorsk into Norwegian;
  /// as translation targets those stay distinct languages.
  package func matchesSpokenLanguage(_ language: String?) -> Bool {
    guard let language else { return false }
    let subtag = language.trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first
    switch subtag {
    case "yue": return rawValue == "yue"
    case "nn": return rawValue == "nn"
    case "jv", "jw": return rawValue == "jw"
    default: return rawValue == LanguageNormalizer.baseCode(language)
    }
  }
}

extension LLMProvider {
  /// #5005: the cloud engines translate. For Ollama only a model that runs on Ollama's
  /// servers does; `LLMPolishStep` decides that per take from the prompt family.
  package var supportsDictationTranslation: Bool {
    switch self {
    case .claude, .openAI, .gemini, .ollama: return true
    case .appleIntelligence, .egOne, .egM, .s1Mini, .none: return false
    }
  }
}

/// Persisted user setting: auto-detect or locked to a specific ISO 639-1 code.
public enum LanguageMode: Codable, Sendable, Equatable {
  case auto
  case locked(String)

  // Manual Codable to avoid auto-synthesized discriminator formats, which are
  // awkward to migrate from existing defaults values. We encode as
  // `{"mode":"auto"}` or `{"mode":"locked","code":"xx"}`.
  private enum CodingKeys: String, CodingKey {
    case mode
    case code
  }

  private enum ModeTag: String, Codable {
    case auto
    case locked
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let tag = try container.decode(ModeTag.self, forKey: .mode)
    switch tag {
    case .auto:
      self = .auto
    case .locked:
      let code = try container.decode(String.self, forKey: .code)
      self = .locked(code)
    }
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    switch self {
    case .auto:
      try container.encode(ModeTag.auto, forKey: .mode)
    case .locked(let code):
      try container.encode(ModeTag.locked, forKey: .mode)
      try container.encode(code, forKey: .code)
    }
  }
}

// MARK: - Session memory

/// Recency-weighted per-session language memory with 24h UserDefaults cache.
///
/// Used by `LanguageDetector` to apply anti-flap rules:
/// - track the last 10 accepted languages in a rolling ring buffer,
/// - elevate a language to "session-preferred" after two consecutive high-confidence
///   accepts,
/// - require stronger evidence to switch away from the session-preferred language,
/// - clear session-preferred after 10 minutes of inactivity,
/// - persist a 24-hour usage-per-language cache for recency priors across app launches.
///
/// The type is a value-semantics struct so the owning actor stays the single source
/// of truth. Instances are `Sendable`.
public struct SessionLanguageMemory: Sendable, Codable, Equatable {
  /// Rolling window of the last N accepted languages (newest last).
  public var accepted: [AcceptedEntry]
  /// Language the session currently favors after two consecutive high-confidence
  /// accepts. Cleared on 10-minute inactivity.
  public var sessionPreferred: String?
  /// Per-language usage count for the last 24h, persisted to UserDefaults.
  public var usage24h: [String: UsageEntry]
  /// Most recent activity timestamp (accept OR abstain); used for 10-min timeout.
  public var lastActivity: Date?

  public static let rollingCapacity = 10
  public static let sessionInactivityTimeout: TimeInterval = 600  // 10 min
  public static let usageCacheTTL: TimeInterval = 24 * 60 * 60  // 24 hours
  public static let userDefaultsKey = "sessionLanguagePriors"

  public init(
    accepted: [AcceptedEntry] = [],
    sessionPreferred: String? = nil,
    usage24h: [String: UsageEntry] = [:],
    lastActivity: Date? = nil
  ) {
    self.accepted = accepted
    self.sessionPreferred = sessionPreferred
    self.usage24h = usage24h
    self.lastActivity = lastActivity
  }

  public struct AcceptedEntry: Sendable, Codable, Equatable {
    public let lang: String
    public let confidence: Double
    public let timestamp: Date

    public init(lang: String, confidence: Double, timestamp: Date) {
      self.lang = lang
      self.confidence = confidence
      self.timestamp = timestamp
    }
  }

  public struct UsageEntry: Sendable, Codable, Equatable {
    public var count: Int
    public var lastSeen: Date

    public init(count: Int, lastSeen: Date) {
      self.count = count
      self.lastSeen = lastSeen
    }
  }

  // MARK: State transitions

  /// Clears `sessionPreferred` if inactivity exceeded the timeout. Called before
  /// each decision so stale preferences do not contaminate a new utterance.
  public mutating func applyInactivityTimeout(now: Date = Date()) {
    guard let last = lastActivity else { return }
    if now.timeIntervalSince(last) > Self.sessionInactivityTimeout {
      sessionPreferred = nil
    }
  }

  /// Drops usage entries older than the 24h TTL.
  public mutating func pruneExpiredUsage(now: Date = Date()) {
    usage24h = usage24h.filter { now.timeIntervalSince($0.value.lastSeen) <= Self.usageCacheTTL }
  }

  /// Record an accepted detection. Updates rolling window, usage cache, and
  /// session-preferred language (elevates on two consecutive high-confidence
  /// accepts of the same language).
  public mutating func recordAccepted(lang: String, confidence: Double, now: Date = Date()) {
    let entry = AcceptedEntry(lang: lang, confidence: confidence, timestamp: now)
    accepted.append(entry)
    if accepted.count > Self.rollingCapacity {
      accepted.removeFirst(accepted.count - Self.rollingCapacity)
    }

    var usage = usage24h[lang] ?? UsageEntry(count: 0, lastSeen: now)
    usage.count += 1
    usage.lastSeen = now
    usage24h[lang] = usage

    lastActivity = now

    // Elevation: last two accepts are same lang AND both were high-confidence.
    if accepted.count >= 2 {
      let a = accepted[accepted.count - 1]
      let b = accepted[accepted.count - 2]
      if a.lang == b.lang,
        a.confidence >= LanguageDetectorThresholds.highProb,
        b.confidence >= LanguageDetectorThresholds.highProb
      {
        sessionPreferred = a.lang
      }
    }
  }

  /// Record an abstention (touches `lastActivity` only so the 10-min inactivity
  /// timer resets during an active session).
  public mutating func recordAbstain(now: Date = Date()) {
    lastActivity = now
  }
}

// MARK: - Thresholds

/// Single source of truth for the numeric gates defined in the spec.
/// Kept as a public nested namespace so tests can reference the exact values.
public enum LanguageDetectorThresholds {
  // Layer 1: speech gate (voiced duration, seconds)
  public static let shortClipMinSec: TimeInterval = 1.0  // below this: abstain, no LID
  public static let confidentMinSec: TimeInterval = 2.5  // below this: provisional/stricter
  public static let singleWindowMaxSec: TimeInterval = 3.0  // below this: one LID window

  // Layer 2 normal thresholds (voicedDuration >= 2.5s)
  public static let normalProb: Double = 0.65
  public static let normalMargin: Double = 0.20

  // Layer 2 strict thresholds (1.0s <= voicedDuration < 2.5s)
  public static let strictProb: Double = 0.80
  public static let strictMargin: Double = 0.25

  // Layer 3 high-confidence bar (for session-preferred elevation and switch-away)
  public static let highProb: Double = 0.80
  public static let highMargin: Double = 0.25

  // Session-prior boost for low-confidence decisions
  public static let sessionPriorBoost: Double = 0.10

  // Anti-flap single-shot switch: when all multi-window LID calls return the
  // SAME language with mean exp(logProb) >= this value, bypass the two-
  // utterance "pending candidate" requirement and switch immediately. Keeps
  // the anti-flap protection for ambiguous cases while preventing first-
  // switch hallucination on clean non-preferred audio. Aligned with
  // `normalProb`: if the classifier accepts a unanimous detection as
  // mediumAuto or highAuto, the single-shot path lets it through too.
  // Avoids leaving low-confidence-but-consistent languages (e.g., Tamil on
  // short clips) stuck behind the session prior indefinitely.
  public static let unanimousSingleShotProb: Double = 0.65

  // Multi-window configuration (seconds)
  public static let windows: [(start: TimeInterval, end: TimeInterval)] = [
    (0, 3),
    (1, 4),
    (2, 6),
  ]
  public static let fullWindowMaxSec: TimeInterval = 12.0
  public static let sampleRate: Int = 16_000
}

// MARK: - Language identifier normalization

/// Normalizes language identifiers (ISO 639-1 or BCP-47) to lowercased base
/// codes, so every consumer speaks one language vocabulary.
///
/// Lives in Core rather than beside any one consumer: Apple Intelligence
/// preflight, the polish output validator and the cursor-insertion repair
/// (#1785) all have to agree on what `"de-DE"` means, and a second copy of
/// these rules is exactly how two of them would come to disagree.
public enum LanguageNormalizer {
  /// Normalize an incoming language identifier to a lowercased ISO 639-1 base
  /// code. Returns nil for empty, whitespace-only, `und`, or unrecognized
  /// inputs. Collapses Chinese variants (`cmn`, `yue`, `zh-Hans/Hant`) to
  /// `"zh"` and Norwegian variants (`nb`, `nn`) to `"no"`.
  public static func baseCode(_ raw: String?) -> String? {
    guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else { return nil }
    let lower = trimmed.lowercased()
    if lower == "und" { return nil }
    if lower.hasPrefix("zh") || lower.hasPrefix("cmn") || lower.hasPrefix("yue") {
      return "zh"
    }
    if lower.hasPrefix("nb") || lower.hasPrefix("nn") {
      return "no"
    }
    let separator = lower.firstIndex(where: { $0 == "-" || $0 == "_" })
    let prefix = separator.map { String(lower[..<$0]) } ?? lower
    return (prefix.count == 2 || prefix.count == 3) ? prefix : nil
  }

  #if canImport(FoundationModels)
    /// Map `Set<Locale.Language>` (as returned by
    /// `SystemLanguageModel.default.supportedLanguages`) to normalized base
    /// codes via `baseCode(_:)`.
    @available(macOS 26.0, *)
    public static func baseCodes(_ languages: Set<Locale.Language>) -> Set<String> {
      Set(
        languages.compactMap { lang in
          baseCode(lang.maximalIdentifier)
        })
    }
  #endif
}

// MARK: - Script guardrail

/// Script classification helper. The set of non-Latin-script Whisper languages
/// is fixed per spec § Layer 4.
enum LanguageScriptGuardrail {
  /// ISO 639-1 codes whose dominant script is non-Latin.
  /// Sourced verbatim from the spec.
  static let nonLatinScriptLanguages: Set<String> = [
    "ar", "bg", "bn", "el", "gu", "he", "hi", "ja", "ka", "km", "kn",
    "ko", "lo", "ml", "mr", "my", "ne", "pa", "ru", "sa", "si", "sr",
    "ta", "te", "th", "uk", "ur", "yi", "yue", "zh",
  ]

  /// True if the ISO 639-1 language code's dominant script is not Latin.
  /// Used by the prompt layer to decide whether to strip untagged Latin terms.
  static func isNonLatinScript(_ lang: String) -> Bool {
    nonLatinScriptLanguages.contains(lang.lowercased())
  }

  /// Scripts that do not segment words with whitespace. Policy gates that
  /// use word-count (e.g. LLM polish minimum-length short-circuit) must
  /// switch to character-count for these. Note: Korean DOES use whitespace
  /// between Eojeol word units, so it stays on the word-count path. Arabic,
  /// Hebrew, Cyrillic, and Indic scripts also use whitespace.
  static let unsegmentedScriptLanguages: Set<String> = [
    "ja", "zh", "yue", "th", "lo", "my", "km",
  ]

  /// True if the language uses a script that does not separate words with
  /// whitespace. See `unsegmentedScriptLanguages`.
  static func isUnsegmentedScript(_ lang: String) -> Bool {
    unsegmentedScriptLanguages.contains(lang.lowercased())
  }
}

// Top-level helper so other modules can call `LanguageTypes.isNonLatinScript(...)`
// per the spec's naming. `LanguageTypes` is a namespace (not a value type).
public enum LanguageTypes {
  public static func isNonLatinScript(_ lang: String) -> Bool {
    LanguageScriptGuardrail.isNonLatinScript(lang)
  }

  /// True for scripts that do not whitespace-segment words (CJK, Thai, Lao,
  /// Burmese, Khmer). Use character count, not word count, for length gates
  /// on these languages.
  public static func isUnsegmentedScript(_ lang: String) -> Bool {
    LanguageScriptGuardrail.isUnsegmentedScript(lang)
  }

  /// Accepted language codes for the Whisper path: ISO 639-1, plus the ISO
  /// 639-3 entries `haw` and `yue`. A validation set for persisted session
  /// priors, not a count of languages the vendor claims to support.
  public static let whisperSupportedLanguages: Set<String> = [
    "af", "am", "ar", "as", "az", "ba", "be", "bg", "bn", "bo", "br",
    "bs", "ca", "cs", "cy", "da", "de", "el", "en", "es", "et", "eu",
    "fa", "fi", "fo", "fr", "gl", "gu", "ha", "haw", "he", "hi", "hr",
    "ht", "hu", "hy", "id", "is", "it", "ja", "jw", "ka", "kk", "km",
    "kn", "ko", "la", "lb", "ln", "lo", "lt", "lv", "mg", "mi", "mk",
    "ml", "mn", "mr", "ms", "mt", "my", "ne", "nl", "nn", "no", "oc",
    "pa", "pl", "ps", "pt", "ro", "ru", "sa", "sd", "si", "sk", "sl",
    "sn", "so", "sq", "sr", "su", "sv", "sw", "ta", "te", "tg", "th",
    "tk", "tl", "tr", "tt", "uk", "ur", "uz", "vi", "yi", "yo", "yue", "zh",
  ]

  /// True if `lang` is an accepted Whisper code. Used to defensively skip
  /// stale/unrecognized session priors rather than crashing.
  public static func isSupported(_ lang: String) -> Bool {
    whisperSupportedLanguages.contains(lang.lowercased())
  }
}

// MARK: - Apple Intelligence capabilities

/// Fallback allowlist for Apple Intelligence on-device Foundation Models polish.
///
/// The runtime `SystemLanguageModel.default.supportedLanguages` query is the
/// authoritative source; this set is used only when that query returns an
/// empty result. Sourced from Apple's documented 2026-04 supported languages.
public enum AppleIntelligenceCapabilities {
  /// ISO 639-1 base codes Apple documents as supported for on-device
  /// Foundation Models generation as of 2026-04. Used only as a safety net
  /// when the runtime framework query returns an empty set.
  public static let documentedSupportedLanguages: Set<String> = [
    "en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh",
    "nl", "sv", "tr", "da", "no", "vi",
  ]
}
