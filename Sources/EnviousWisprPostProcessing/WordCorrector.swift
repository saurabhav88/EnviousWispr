import EnviousWisprCore
import Foundation
import os

/// Pure, Sendable word correction engine.
///
/// Literal Hard swaps reserve their spans first. The remaining text uses six passes:
/// 0. **N-gram compound match** -- concatenate 1-3 adjacent words, match against canonicals
///    with spaces removed. Catches "Chat G P T" -> "ChatGPT", "Open A I" -> "OpenAI".
/// 1. **Exact multi-word alias** -- O(1) lookup for multi-word aliases (longest match first).
/// 2. **Fuzzy multi-word alias** -- score phrase against same-token-count aliases when exact misses.
/// 3. **Exact single-word alias** -- O(1) lookup including canonical self-entries for casing fixes.
/// 4. **Fuzzy single-word alias** -- score token against all single-word aliases (error surfaces).
/// 5. **Fuzzy canonical fallback** -- score token against canonicals for words with no aliases.
///
/// Replacement acceptance requires: score >= threshold, ambiguity margin over second-best,
/// stricter threshold for short tokens (<= 4 chars).
public struct WordCorrector: Sendable {
  public static let threshold: Double = 0.82
  public static let multiWordThreshold: Double = 0.85
  public static let shortTokenThreshold: Double = 0.90
  public static let ambiguityMargin: Double = 0.05
  public static let shortTokenMaxLength = 4

  /// #992 pack fuzzy: a vocabulary-pack term participates in the fuzzy passes
  /// only when its scored surface is at least this many characters. Short pack
  /// terms stay exact-only (Pass 1/3) — short surfaces are where coincidental
  /// fuzzy collisions concentrate ("a sync" → async, "and jinx" → nginx).
  public static let packFuzzyMinLength = 7

  /// #992 pack fuzzy: additive stricter bar for pack-tier fuzzy acceptance,
  /// stacked on top of the #638 vocab-size + length-aware adjustments. Pack
  /// terms have LOWER authority than user/builtin terms — which are matched in a
  /// separate, earlier tier (see `correct(using:)`), so this bump is a second
  /// line of defense, not the precedence mechanism.
  public static let packFuzzyThresholdBump: Double = 0.05

  /// #341 EmojiFormatter trigger-word reservation. These literals cannot be
  /// substituted by custom-word correction even when a user has defined an
  /// alias for them. See plan §3.4 global-behavior caveat.
  static let emojiTriggerReservedWords: Set<String> = ["emoji", "emoticon"]

  /// An inert token carrying protected original text or a selected Hard swap.
  static func isProtectedToken(_ token: String) -> Bool {
    token.unicodeScalars.first == "\u{E000}" && token.unicodeScalars.last == "\u{E001}"
  }

  /// True if any token in the slice (after punctuation strip + lowercase) is a
  /// reserved trigger word or a protected token. Compound and multi-word
  /// correction must leave either intact.
  static func sliceContainsReservedTriggerWord(_ slice: ArraySlice<String>) -> Bool {
    for token in slice {
      if isProtectedToken(token) { return true }
      let core = stripPunctuationStatic(token).lowercased()
      if emojiTriggerReservedWords.contains(core) { return true }
    }
    return false
  }

  /// #3893: whether a multi-token span crosses dictated punctuation ("open. AI", "open, AI").
  /// Only whitespace may separate the tokens a multi-token pass joins or replaces: the first
  /// token may carry leading decoration and the last trailing decoration, and nothing else may.
  /// Uses the same edge decomposition the passes use to rebuild the span (`splitPunctuation`),
  /// so the punctuation it refuses is exactly the punctuation a replacement would delete.
  static func sliceCrossesPunctuation(_ slice: ArraySlice<String>) -> Bool {
    guard slice.count > 1 else { return false }
    for (offset, token) in slice.enumerated() {
      let (prefix, _, suffix) = splitPunctuationStatic(token)
      if offset > 0, !prefix.isEmpty { return true }
      if offset < slice.count - 1, !suffix.isEmpty { return true }
    }
    return false
  }

  /// #3893: whether a multi-token span contains a stopword ("a PI" must not become "API").
  /// Pass 0 only: it joins tokens with no alias saying the user ever spoke them apart, so an
  /// ordinary small word there is far more likely English than a split brand. A saved split
  /// alias ("A P I", "open A I") still matches through Pass 1's exact aliases.
  ///
  /// A one-letter stopword next to another single letter is a spelled letter, not a word:
  /// "open a i" spells OpenAI, while "a PI" is the article "a".
  static func sliceContainsStopword(_ slice: ArraySlice<String>) -> Bool {
    guard slice.count > 1 else { return false }
    let cores = slice.map { splitPunctuationStatic($0).core.lowercased() }
    return cores.indices.contains { index in
      guard stopwords.contains(cores[index]) else { return false }
      guard cores[index].count == 1 else { return true }
      let spelledNeighbour =
        (index > 0 && cores[index - 1].count == 1)
        || (index + 1 < cores.count && cores[index + 1].count == 1)
      return !spelledNeighbour
    }
  }

  /// The Pass 0 refusal: a stopword-bearing span may only become `canonical` when it already
  /// says the canonical's own words, so "bank of america" still becomes "Bank of America" (a
  /// casing fix) while "a PI" never becomes "API" (a join).
  static func joinsThroughStopword(_ slice: ArraySlice<String>, canonical: String) -> Bool {
    guard sliceContainsStopword(slice) else { return false }
    let words = slice.map { splitPunctuationStatic($0).core.lowercased() }
    return words != canonical.lowercased().split(separator: " ").map(String.init)
  }

  /// Static mirror of the instance-private `stripPunctuation` used inside the
  /// reserved-word check. Stays minimal: strips leading/trailing punctuation
  /// runs only (matches the instance method's contract for our purpose).
  /// `package` since #996 chunk 5b: `CorrectionCandidateFilter` uses the same
  /// boundary convention to separate sentence decoration from an edited run.
  /// The delimiter classes are enumerated ONCE here (`edgePunctuation`):
  /// sentence punctuation, dashes, brackets, and both straight and
  /// typographic quotation marks, because macOS smart quotes wrap a dictated
  /// name in “ ” or ‘ ’ and some keyboards in « ». Internal characters are
  /// never touched, so O’Reilly, co-operation and it’s keep their marks.
  package static func stripPunctuationStatic(_ token: String) -> String {
    guard !token.isEmpty else { return token }
    var s = token
    while let first = s.first, edgePunctuation.contains(first) { s.removeFirst() }
    while let last = s.last, edgePunctuation.contains(last) { s.removeLast() }
    return s
  }

  /// Sentence decoration a token may carry at its edges.
  package static let edgePunctuation: Set<Character> = [
    ".", ",", "!", "?", ";", ":", "…", "—", "–", "-", "(", ")", "[", "]", "{", "}",
    "\"", "'", "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}", "\u{201A}", "\u{201E}",
    "\u{00AB}", "\u{00BB}", "\u{2039}", "\u{203A}",
  ]

  private static let levenshteinWeight = 0.40
  private static let bigramWeight = 0.40
  private static let soundexWeight = 0.20

  private static let logger = Logger(subsystem: "com.enviouswispr", category: "WordCorrector")

  public init() {}

  // MARK: - Phase 2 (#638) hardening helpers — bible §8.2

  /// Common stopwords that lift the multi-word fuzzy threshold by +0.05 when
  /// they appear in a candidate span. Prevents "and we said" → "Andre",
  /// "at this" → "Matthew", "or who" → "Orhul" type degeneration as vocab
  /// grows past 100 terms.
  static let stopwords: Set<String> = [
    "the", "and", "or", "is", "to", "for", "in",
    "a", "at", "on", "of", "we", "you", "it",
  ]

  /// Lift threshold in proportion to candidate-pool density. The chance of a
  /// coincidental near-match grows roughly linearly with candidate density;
  /// this penalty restores precision-at-scale without changing the scoring
  /// shape. Bible §8.2 item 2.
  ///
  /// Pool size ≤ 100 → no penalty.
  /// Pool size 101-600 → +0.02.
  /// Pool size 601-1100 → +0.04.
  /// Pool size 1101+ → +0.06 (capped).
  public static func largeVocabPenalty(poolSize: Int) -> Double {
    guard poolSize > 100 else { return 0 }
    let bumps = (poolSize - 100) / 500
    return min(0.06, Double(bumps) * 0.02)
  }

  /// Loosen threshold for longer candidates. A one-character edit in a 5-char
  /// term costs 20% similarity; the same edit in a 20-char phrase costs 5%.
  /// Subtracts up to 0.04 from the threshold for terms longer than 8 chars.
  /// Bible §8.2 item 3.
  public static func lengthAwareAdjustment(candidateLength: Int) -> Double {
    return min(0.04, 0.005 * Double(max(0, candidateLength - 8)))
  }

  // MARK: - Phase 2b (#638) lookup-map cache

  /// Pre-built lookup structures for one `WordCorrector.correct(...)` call.
  /// Phase 2b (#638) extracts what was previously rebuilt on every call so
  /// `WordCorrectionStep` can cache it across calls of the same vocabulary
  /// generation. Bible §17 R19 (matcher rebuild risk).
  ///
  /// Sendable so callers can hop the value across actors (e.g. running
  /// `correct(...)` off MainActor inside the heart-path 10ms timeout).
  public struct Lookups: Sendable {
    public struct SurfaceCanonical: Sendable {
      public let surface: String
      public let canonical: String
    }
    public struct AliasCanonical: Sendable {
      public let alias: String
      public let canonical: String
    }
    public let singleAliasMap: [String: String]
    public let multiAliasMap: [String: String]
    public let nospaceCanonicalMap: [String: String]
    public let canonicalToID: [String: UUID]
    public let canonicalToWord: [String: CustomWord]
    public let canonicals: [String]
    public let lowercasedCanonicals: [String]
    public let singleFuzzyCandidates: [SurfaceCanonical]
    public let multiAliasByCount: [Int: [AliasCanonical]]
    /// #2406 review r6: the NON-pack multi-word alias keys, needed to answer
    /// "is this exact multi match a pack term" at Pass 1. `nonPackExactKeys`
    /// cannot answer it — that set is built from SINGLE alias keys and
    /// canonicals only (see its construction), so a multi-word phrase is absent
    /// from it whatever its authority.
    public let nonPackMultiAliasMap: [String: String]
    /// #992 pack fuzzy tier (LOWER authority than the non-pack pools above).
    /// Single-word pack ALIAS surfaces (lowercased, length ≥ packFuzzyMinLength)
    /// for the pack Pass-4 scan; pack CANONICALS (length ≥ packFuzzyMinLength)
    /// for the pack Pass-5 scan. Scored ONLY after every non-pack fuzzy pass
    /// misses, so a user/builtin match always wins.
    public let packSingleFuzzyCandidates: [SurfaceCanonical]
    public let packCanonicals: [String]
    public let packLowercasedCanonicals: [String]
    /// #992 precedence: lowercased keys of every NON-pack exact term (single
    /// alias keys + canonical self-entries + all non-pack canonicals). A token
    /// the user/builtin vocabulary already recognizes is "correct as-is", so the
    /// pack fuzzy tier must NEVER rewrite it — including the case where the
    /// non-pack tier made no replacement because no fix was needed.
    public let nonPackExactKeys: Set<String>
    /// #3105: lowercased surfaces that only the learned-word checker may change:
    /// single and multi-word keys whose winning claim is checker-only (a learned
    /// sound-alike, or a born-learned word's own spelling) plus every
    /// born-learned multi-word canonical (which has no exact self-entry).
    /// Deterministic correction leaves these surfaces intact except where an
    /// explicit Hard swap has already claimed part or all of the original span.
    public let checkerOnlyKeys: Set<String>
    let checkerOnlyMaxSpan: Int
    let learnedCanonicalKeys: Set<String>
    let learnedCanonicalMaxSpan: Int
    let hardSwaps: [String: TriggerOwner]
    let compoundOwners: [String: TriggerOwner]
    let hardSwapLengthsByFirstToken: [String: [Int]]

    /// #5177: scorer features for every fuzzy pool entry, computed once per lookup
    /// build instead of once per scored pair. Each array is index-parallel to the
    /// public pool it prepares (same order, same multiplicity); identical scoring
    /// surfaces share one prepared value. Exact-only maps are not prepared.
    let preparedSingleFuzzy: [ScoringSurface]
    let preparedCanonicals: [ScoringSurface]
    let preparedMultiAliasByCount: [Int: [ScoringSurface]]
    let preparedPackSingleFuzzy: [ScoringSurface]
    let preparedPackCanonicals: [ScoringSurface]
  }

  /// #5177: one scoring surface with the scorer's per-string features computed once.
  /// Immutable and Sendable, so it travels with its lookup snapshot.
  struct ScoringSurface: Sendable {
    let text: String
    let characters: [Character]
    let bigrams: Set<String>
    let soundex: String

    init(_ text: String) {
      self.text = text
      let characters = Array(text)
      self.characters = characters
      if characters.count >= 2 {
        self.bigrams = Set(
          (0..<characters.count - 1).map { String([characters[$0], characters[$0 + 1]]) })
      } else {
        self.bigrams = []
      }
      self.soundex = WordCorrector.soundexCode(text)
    }
  }

  /// #5177: the two Levenshtein rows one scoring invocation reuses across pairs.
  /// Invocation-local and never shared; rows only grow.
  struct LevenshteinScratch {
    var previous: [Int] = []
    var current: [Int] = []
  }

  /// #5177: prepares surfaces in pool order, sharing one value per byte-identical surface.
  /// String keys use canonical equivalence, so a bucket holds every spelling that collides.
  private struct SurfacePreparer {
    var interned: [String: [ScoringSurface]] = [:]

    mutating func prepare(_ text: String) -> ScoringSurface {
      if let existing = interned[text]?.first(where: { $0.text.utf8.elementsEqual(text.utf8) }) {
        return existing
      }
      let surface = ScoringSurface(text)
      interned[text, default: []].append(surface)
      return surface
    }
  }

  // MARK: - Exact-trigger authority (#1667)

  /// The one place that answers "what exact keys does this value claim, and at
  /// what precedence" (#1667).
  ///
  /// Import collision detection used to re-derive this by hand and mirrored only
  /// two of the surfaces. That partial mirror was found wrong three separate
  /// times — first-wins vs last-wins among two alias owners, canonical-first vs
  /// alias-first, then the no-space surface it never modelled at all. A fourth
  /// divergence was latent: the detector trimmed its keys, this does not, so on
  /// malformed or legacy data the two disagreed about what a key even was.
  ///
  /// The fix is not a fourth patch. `buildLookups` and `detectAliasCollisions`
  /// now BOTH construct claims here, so there is nothing left to drift.
  package enum ExactTriggerNamespace: Sendable, Equatable {
    case single
    case multi
    case nospace

    /// Correction-pass order, used to pick which owner a single collision
    /// receipt names when one alias is blocked on several surfaces at once.
    /// Pass 0 (no-space compound) runs before the ordinary exact passes.
    package var passPriority: Int {
      switch self {
      case .nospace: return 0
      case .multi: return 1
      case .single: return 3
      }
    }
  }

  package struct ExactTriggerClaim: Sendable, Equatable {
    package let key: String
    package let namespace: ExactTriggerNamespace
  }

  package struct TriggerOwner: Sendable, Equatable {
    package let wordID: UUID
    package let canonical: String
    /// Pack terms are a lower authority: they only ever gap-fill the ordinary
    /// namespaces, and the fuzzy pools must be built from non-pack owners alone.
    /// Carried here so `buildLookups` can separate the two populations without
    /// rebuilding either map.
    package let isPack: Bool
    /// The claim is an AUTOMATICALLY learned one (#3105): a sound-alike in the
    /// word's `learnedAliases`, or any claim of a word the app created from an
    /// edit (`learnedAt`). It still OWNS its key, so learning and import keep
    /// refusing a collision against it, but it never swaps text by itself: only
    /// the learned-word checker may change a learned word's spot. `buildLookups`
    /// projects deterministic claims only, from the same resolved winners, so a
    /// checker-only winner leaves its key with no swap rather than reviving the
    /// claim it shadowed.
    package var checkerOnly: Bool = false
    var literalAliasKey: String? = nil
    var isUserAlias: Bool = false
  }

  /// A key claimed twice in an ordinary namespace, recorded rather than logged.
  ///
  /// The builder stays pure so both consumers can call it freely — the import
  /// detector builds an index too, and a builder that logged would narrate a
  /// preview as if the vocabulary had just been rebuilt. `buildLookups` remains
  /// the one place these are reported.
  package struct ExactTriggerCollision: Sendable, Equatable {
    package let key: String
    package let existingCanonical: String
    package let winningCanonical: String
  }

  /// A canonical self-entry that yielded to an alias already owning its key.
  package struct ExactTriggerCanonicalSkip: Sendable, Equatable {
    package let key: String
    package let canonical: String
    package let existingCanonical: String
  }

  /// The three possible answers to "does this alias collide against a planned
  /// ownership index, and who wins" (#1672). Not persisted, not Codable — a
  /// pure in-memory decision value scoped to one compare/commit pass.
  package enum ExactAliasOwnershipResolution: Sendable, Equatable {
    /// The alias normalizes to no exact-trigger claims at all (e.g. empty).
    case noClaims
    /// Nothing intercepts this alias — every claim is either unheld, held
    /// only by the excluded owner, or held by a compound owner that
    /// declines to intercept. Carries the claims so the caller can gap-fill
    /// them under its own ownership if it decides to keep this alias.
    case available(claims: [ExactTriggerClaim])
    /// The earliest-intercepting held claim blocks this alias.
    case blocked(by: TriggerOwner)
  }

  /// Effective incumbent ownership, after every overwrite and gap-fill rule has
  /// already been applied. Consumers read winners; they never replay precedence.
  package struct ExactTriggerIndex: Sendable {
    package var single: [String: TriggerOwner] = [:]
    package var multi: [String: TriggerOwner] = [:]
    package var nospace: [String: TriggerOwner] = [:]
    /// Diagnostics only, in construction order. Never consulted for precedence.
    package var collisions: [ExactTriggerCollision] = []
    package var canonicalSkips: [ExactTriggerCanonicalSkip] = []

    package func owner(of claim: ExactTriggerClaim) -> TriggerOwner? {
      switch claim.namespace {
      case .single: return single[claim.key]
      case .multi: return multi[claim.key]
      case .nospace: return nospace[claim.key]
      }
    }

    /// Assign a claim unconditionally. For consumers that resolve ownership
    /// incrementally — the import commit path decides one word at a time, in
    /// the order the user approved — rather than over a whole vocabulary.
    package mutating func register(_ claim: ExactTriggerClaim, to owner: TriggerOwner) {
      switch claim.namespace {
      case .single: single[claim.key] = owner
      case .multi: multi[claim.key] = owner
      case .nospace: nospace[claim.key] = owner
      }
    }

    /// Apply a WORD'S OWN canonical claims to an incrementally-resolved index.
    ///
    /// The two per-namespace rules do not read the same: an ordinary self-entry
    /// yields to whoever already holds the key, while the compound form is
    /// written unconditionally and can overwrite an earlier alias. This is that
    /// rule stated once. Two import consumers — the compare screen and the
    /// commit path — used to restate it inline, and diverged when only one of
    /// them was corrected (grounded review r5/r6, #1667).
    package mutating func applyCanonical(_ canonical: String, owner: TriggerOwner) {
      for claim in WordCorrector.exactClaims(forCanonical: canonical) {
        switch claim.namespace {
        case .nospace: register(claim, to: owner)
        case .single, .multi: if self.owner(of: claim) == nil { register(claim, to: owner) }
        }
      }
    }

    /// Register every claim in `claims` that nobody already holds. Never
    /// overwrites: a claim already held — including by a compound owner that
    /// declines to intercept this exact surface — keeps its existing owner,
    /// because that is what the corrector's own gap-fill rule does at runtime.
    package mutating func gapFill(_ claims: [ExactTriggerClaim], owner: TriggerOwner) {
      for claim in claims where self.owner(of: claim) == nil {
        register(claim, to: owner)
      }
    }

    /// The single shared answer to "does this alias collide, and who wins" —
    /// called by BOTH the import preview
    /// (`CustomWordsImportCompareEngine.detectAliasCollisions`) and the import
    /// commit (`CustomWordsImportPolicy.enforceAliases`). Neither consumer may
    /// re-derive blocker detection or decisive-owner selection locally; both
    /// call this and branch only on the returned case (#1672).
    ///
    /// Read-only: does not mutate `self`. Registration (`gapFill`) remains the
    /// caller's explicit, separate responsibility in the `.available` branch —
    /// preserving the existing atomicity rule that a partially-registered
    /// alias must never be created (evaluate fully, THEN register).
    ///
    /// `excludingOwnerID` is the word/candidate whose own claim on a key must
    /// never count as blocking itself — an existing `CustomWord.id` for the
    /// commit path, a not-yet-saved `CustomWordsImportCandidate.id` for the
    /// preview path. Both are `UUID`; the exclusion semantics are identical
    /// either way ("this owner's own claim cannot block its own alias").
    /// `nil` excludes nobody (#996 chunk 5b: a proposal for a word that does
    /// not exist yet has no id, and every holder is another word).
    package func resolveAliasOwnership(
      for alias: String, excludingOwnerID: UUID?
    ) -> ExactAliasOwnershipResolution {
      let claims = WordCorrector.exactClaims(forAlias: alias)
      guard !claims.isEmpty else { return .noClaims }

      let blockers = claims.compactMap {
        claim -> (claim: ExactTriggerClaim, owner: TriggerOwner)? in
        guard let holder = owner(of: claim), holder.wordID != excludingOwnerID else { return nil }
        return WordCorrector.ownerIntercepts(claim: claim, rawSurface: alias, owner: holder)
          ? (claim, holder) : nil
      }
      if let decisive = blockers.min(by: {
        $0.claim.namespace.passPriority < $1.claim.namespace.passPriority
      }) {
        return .blocked(by: decisive.owner)
      }
      return .available(claims: claims)
    }

    /// The ordinary-namespace maps in `buildLookups`' shape, optionally limited
    /// to non-pack owners for the fuzzy pools that must exclude pack terms.
    func canonicalsByKey(
      _ namespace: ExactTriggerNamespace, nonPackOnly: Bool = false, deterministicOnly: Bool = false
    ) -> [String: String] {
      let source: [String: TriggerOwner]
      switch namespace {
      case .single: source = single
      case .multi: source = multi
      case .nospace: source = nospace
      }
      return source.reduce(into: [String: String]()) { result, entry in
        guard !nonPackOnly || !entry.value.isPack else { return }
        guard !deterministicOnly || !entry.value.checkerOnly else { return }
        result[entry.key] = entry.value.canonical
      }
    }
  }

  /// Whether an owner would actually INTERCEPT this surface, as opposed to
  /// merely holding the key.
  ///
  /// Pass 0 declines to substitute when the spoken text already spells the
  /// owner's own canonical (`alreadySpells`), so the text
  /// falls through to the ordinary passes and a DIFFERENT word corrects it. A
  /// consumer asking "who beats me here" has to know that, or it names a word
  /// that never touches the text: existing `Annie` and existing `Anika`/alias
  /// `annie`, spoken "Annie", is corrected by Anika even though `Annie` holds
  /// the no-space key. Empirically confirmed against the real corrector, not
  /// reasoned about (#1667).
  ///
  /// The ordinary namespaces have no such guard: holding the key is
  /// intercepting it.
  /// Every gate below is Pass 0's, in Pass 0's order. A first cut modelled only
  /// the "already correct" short-circuit and let unreachable surfaces outrank
  /// real ordinary claims — a four-token alias, a two-character one, a
  /// punctuated one, or one containing a reserved trigger word can never be
  /// consumed here, so a no-space holder is not blocking anything (grounded
  /// review, #1667).
  package static func ownerIntercepts(
    claim: ExactTriggerClaim, rawSurface: String, owner: TriggerOwner
  ) -> Bool {
    guard claim.namespace == .nospace else { return true }

    // Pass 0 only ever concatenates 1-3 adjacent tokens. Trim the ends, but do
    // NOT drop interior empty tokens: a doubled internal space really is an
    // extra token to the tokenizer, and "one   two" genuinely overflows the
    // three-token window. Filtering all empties said it fit (grounded review r2).
    let tokens =
      rawSurface
      .trimmingCharacters(in: .whitespaces)
      .components(separatedBy: .whitespaces)
    guard (1...3).contains(tokens.count) else { return false }

    let slice = tokens[...]
    guard !sliceContainsReservedTriggerWord(slice) else { return false }
    // #3893: Pass 0's boundary and stopword refusals, so a claim it can never consume is not
    // reported as intercepting.
    guard !sliceCrossesPunctuation(slice),
      !joinsThroughStopword(slice, canonical: owner.canonical)
    else { return false }

    let stripped = slice.map { stripPunctuationStatic($0) }
    let ngram = stripped.map { $0.lowercased() }.joined()
    // Below three characters Pass 0 skips the lookup entirely; and if the
    // stripped form is not this claim's key, this is not the surface that
    // would reach the owner.
    guard ngram.count >= 3, ngram == claim.key else { return false }

    // The "already correct" short-circuit, case-sensitive exactly as Pass 0
    // compares it.
    return !alreadySpells(stripped, canonical: owner.canonical)
  }

  /// Whether these words already read as the canonical: the same letters in the same case, and
  /// no extra word break. "Super Whisper" does not spell `SuperWhisper` (#5706). A missing break
  /// still counts as spelled ("ClaudeCode" for `Claude Code`), so another word's alias may
  /// claim that form. Tokens that are empty once punctuation is stripped are not words.
  private static func alreadySpells(_ words: [String], canonical: String) -> Bool {
    let canonicalWords = canonical.split(separator: " ")
    return words.joined() == canonicalWords.joined()
      && words.count(where: { !$0.isEmpty }) <= canonicalWords.count
  }

  /// Keys an ALIAS claims. Ordinary surface first, then its no-space form when
  /// that differs. Deduplicated, so a space-free alias yields one ordinary claim
  /// plus its identical-key no-space claim only when the namespaces differ.
  package static func exactClaims(forAlias alias: String) -> [ExactTriggerClaim] {
    let key = alias.lowercased()
    guard !key.isEmpty else { return [] }
    var claims = [
      ExactTriggerClaim(key: key, namespace: alias.contains(" ") ? .multi : .single)
    ]
    let nospaceKey = alias.replacingOccurrences(of: " ", with: "").lowercased()
    if !nospaceKey.isEmpty {
      claims.append(ExactTriggerClaim(key: nospaceKey, namespace: .nospace))
    }
    return claims
  }

  /// Keys a CANONICAL claims. The self-entry exists only for a space-free
  /// canonical; the no-space claim is unconditional.
  package static func exactClaims(forCanonical canonical: String) -> [ExactTriggerClaim] {
    let key = canonical.lowercased()
    guard !key.isEmpty else { return [] }
    var claims: [ExactTriggerClaim] = []
    if !key.contains(" ") { claims.append(ExactTriggerClaim(key: key, namespace: .single)) }
    let nospaceKey = canonical.replacingOccurrences(of: " ", with: "").lowercased()
    if !nospaceKey.isEmpty {
      claims.append(ExactTriggerClaim(key: nospaceKey, namespace: .nospace))
    }
    return claims
  }

  /// Resolve effective ownership across a whole vocabulary, applying the same
  /// rules `buildLookups` has always applied — which is why `buildLookups` now
  /// projects from this rather than repeating them.
  package static func buildExactTriggerIndex(words: [CustomWord]) -> ExactTriggerIndex {
    let packWords = words.filter { $0.source == .pack }
    let nonPackWords = words.filter { $0.source != .pack }
    var index = ExactTriggerIndex()
    let claimsByWord = nonPackWords.map { (word: $0, learnedKeys: $0.learnedAliasKeys) }
    func isCheckerOnly(_ alias: String, word: CustomWord, learnedKeys: Set<String>) -> Bool {
      word.learnedAt != nil || (!learnedKeys.isEmpty
        && learnedKeys.contains(CustomWord.persistedSpellingKey(alias)))
    }

    // Non-pack aliases: last writer wins in the ordinary namespaces.
    for (word, learnedKeys) in claimsByWord {
      // Empty keys are NOT filtered, here or below. The construction this
      // replaces inserted them, and a refactor that quietly drops entries is
      // not a refactor. They are inert at runtime (Pass 0 requires three
      // characters, and the ordinary passes only look up non-empty tokens), so
      // preserving them costs nothing and keeps the diagnostics identical
      // (grounded review, #1667).
      for alias in word.aliases {
        let key = alias.lowercased()
        let namespace: ExactTriggerNamespace = alias.contains(" ") ? .multi : .single
        if let existing = index.owner(of: ExactTriggerClaim(key: key, namespace: namespace)),
          existing.canonical != word.canonical
        {
          index.collisions.append(
            ExactTriggerCollision(
              key: key, existingCanonical: existing.canonical, winningCanonical: word.canonical))
        }
        let owner = TriggerOwner(
          wordID: word.id, canonical: word.canonical, isPack: false,
          checkerOnly: isCheckerOnly(alias, word: word, learnedKeys: learnedKeys),
          literalAliasKey: key, isUserAlias: word.source == .user)
        if namespace == .multi { index.multi[key] = owner } else { index.single[key] = owner }
      }
    }

    // Non-pack canonical self-entry: space-free only, and it YIELDS to an alias.
    for word in nonPackWords {
      let key = word.canonical.lowercased()
      guard !key.contains(" ") else { continue }
      if let existing = index.single[key] {
        if existing.canonical != word.canonical {
          index.canonicalSkips.append(
            ExactTriggerCanonicalSkip(
              key: key, canonical: word.canonical, existingCanonical: existing.canonical))
        }
        continue
      }
      index.single[key] = TriggerOwner(
        wordID: word.id, canonical: word.canonical, isPack: false,
        checkerOnly: word.learnedAt != nil)
    }

    // No-space namespace, non-pack only. Canonical is unconditional and last
    // writer wins; an alias fills only an empty slot. So alias-vs-alias is
    // FIRST-wins here while canonical-vs-canonical is last-wins, and a later
    // canonical can overwrite an earlier alias. Three rules, one map — the
    // reason a hand-rolled mirror kept getting this wrong.
    for (word, learnedKeys) in claimsByWord {
      let nospace = word.canonical.replacingOccurrences(of: " ", with: "").lowercased()
      index.nospace[nospace] = TriggerOwner(
        wordID: word.id, canonical: word.canonical, isPack: false,
        checkerOnly: word.learnedAt != nil)
      for alias in word.aliases {
        let aliasNospace = alias.replacingOccurrences(of: " ", with: "").lowercased()
        guard index.nospace[aliasNospace] == nil else { continue }
        index.nospace[aliasNospace] = TriggerOwner(
          wordID: word.id, canonical: word.canonical, isPack: false,
          checkerOnly: isCheckerOnly(alias, word: word, learnedKeys: learnedKeys),
          literalAliasKey: alias.lowercased(), isUserAlias: word.source == .user)
      }
    }

    // Pack aliases gap-fill the ordinary namespaces only, and never claim a key
    // any non-pack canonical owns. Pack canonicals get no self-entry, and pack
    // terms never enter the no-space namespace.
    let nonPackCanonicalKeys = Set(nonPackWords.map { $0.canonical.lowercased() })
    for word in packWords {
      let owner = TriggerOwner(wordID: word.id, canonical: word.canonical, isPack: true)
      for alias in word.aliases {
        let key = alias.lowercased()
        guard !nonPackCanonicalKeys.contains(key) else { continue }
        if alias.contains(" ") {
          if index.multi[key] == nil { index.multi[key] = owner }
        } else {
          if index.single[key] == nil { index.single[key] = owner }
        }
      }
    }

    return index
  }

  /// Build the lookup structures for a given vocabulary. Pure function.
  /// `WordCorrectionStep` calls this once per generation change and reuses
  /// the result across many `correct(...)` calls.
  public static func buildLookups(words: [CustomWord]) -> Lookups {
    // #633 Phase 9: pack-sourced terms are EXACT-MATCH ONLY. They participate
    // in the exact alias/canonical maps (Pass 1 multi-exact, Pass 3
    // single-exact) but are excluded from every fuzzy/compound pool
    // (Pass 0 nospace-compound, Pass 2 multi-fuzzy, Pass 4 single-fuzzy,
    // Pass 5 canonical-fuzzy). Non-pack (user/builtin) terms keep
    // their full behaviour. On any key clash, non-pack wins: the non-pack maps
    // are built first and authoritatively, then pack entries fill ONLY keys no
    // non-pack term claimed. This protects user terms from pack shadowing for
    // all clash shapes (user-alias vs pack-alias, user-canonical vs pack-alias,
    // user-alias vs pack-canonical).
    let packWords = words.filter { $0.source == .pack }
    let nonPackWords = words.filter { $0.source != .pack }

    var canonicalToID: [String: UUID] = [:]
    var canonicalToWord: [String: CustomWord] = [:]
    for word in nonPackWords {
      canonicalToID[word.canonical.lowercased()] = word.id
      canonicalToWord[word.canonical.lowercased()] = word
    }

    // The three exact maps are PROJECTED from the one authority rather than
    // rebuilt here (#1667). Every precedence rule they encode — alias last-wins,
    // canonical self-entry yielding to an alias, pack gap-fill only, and the
    // three-rules-in-one-map no-space namespace — now lives in exactly one
    // place, which the import collision detector reads too. It had drifted from
    // this construction three separate times, each time as a fresh instance
    // patch; the fix is that there is no longer a second construction to drift.
    let triggerIndex = buildExactTriggerIndex(words: words)

    #if DEBUG
      // The builder is pure so the detector can call it without narrating; the
      // reporting stays here, where a vocabulary rebuild actually happened.
      for (offset, collision) in triggerIndex.collisions.enumerated() {
        Self.logger.debug(
          "Alias collision #\(offset + 1): '\(collision.key)' claimed by '\(collision.existingCanonical)' and '\(collision.winningCanonical)', using '\(collision.winningCanonical)'"
        )
      }
      for skip in triggerIndex.canonicalSkips {
        Self.logger.debug(
          "Canonical '\(skip.canonical)' skipped: key '\(skip.key)' already maps to '\(skip.existingCanonical)'"
        )
      }
    #endif

    // #3105: only deterministic claims swap. Checker-only (learned) winners
    // stay in the index for ownership and are filtered here, never earlier, so
    // the claim a learned alias shadowed is not revived.
    let singleAliasMap = triggerIndex.canonicalsByKey(.single, deterministicOnly: true)
    let multiAliasMap = triggerIndex.canonicalsByKey(.multi, deterministicOnly: true)

    // The NON-PACK exact maps. The fuzzy/compound pools derive from these so
    // pack terms can never become fuzzy candidates.
    let nonPackSingleAliasMap = triggerIndex.canonicalsByKey(
      .single, nonPackOnly: true, deterministicOnly: true)
    let nonPackMultiAliasMap = triggerIndex.canonicalsByKey(
      .multi, nonPackOnly: true, deterministicOnly: true)

    // Every non-pack canonical key (INCLUDING multi-word canonicals, which get
    // no exact-map self-entry). A pack term must never claim one of these keys,
    // so a multi-word user canonical can't be hijacked by a pack alias even
    // though it isn't present in the alias maps. (Codex diff-review edge.)
    let nonPackCanonicalKeys = Set(nonPackWords.map { $0.canonical.lowercased() })

    // Pack exact entries are already in the projected maps: the authority fills
    // ONLY keys no non-pack term claimed, for every clash shape including
    // multi-word canonicals (#1667 moved that rule there). What remains here is
    // pack ATTRIBUTION, which is not trigger ownership and stays local.
    for word in packWords {
      // #992: pack canonical self-entries are NOT added to singleAliasMap. They
      // only ever normalized casing — unreliable for packs (lowercase
      // canonicals) and the source of the live casing harm (correct
      // "Ameritrade" → "ameritrade" via Pass 3). A pack canonical near-miss is
      // now handled by the Pass-5 pack fuzzy tier with the casing guard.
      let ck = word.canonical.lowercased()
      // Attribution: fill the pack id only when no non-pack term owns this
      // canonical. Known minor telemetry edge (accepted, #992 §6): if a user
      // term and a pack term SHARE a canonical, a pack correction is attributed
      // to the user id, so `hadPackTerm` under-counts that case. Counts-only
      // telemetry; corrected text is unaffected.
      if canonicalToID[ck] == nil { canonicalToID[ck] = word.id }
      if canonicalToWord[ck] == nil { canonicalToWord[ck] = word }
    }

    // Fuzzy + compound + canonical-fuzzy pools: NON-PACK words ONLY, and never a
    // word the app learned from an edit (#3105: the checker alone uses it).
    let canonicals = nonPackWords.filter { $0.learnedAt == nil }.map(\.canonical)
    let lowercasedCanonicals = canonicals.map { $0.lowercased() }
    let singleFuzzyCandidates = nonPackSingleAliasMap.map {
      Lookups.SurfaceCanonical(surface: $0.key, canonical: $0.value)
    }
    var multiAliasByCount: [Int: [Lookups.AliasCanonical]] = [:]
    for (alias, canonical) in nonPackMultiAliasMap {
      let count = alias.components(separatedBy: " ").count
      multiAliasByCount[count, default: []].append(
        Lookups.AliasCanonical(alias: alias, canonical: canonical))
    }

    // Projected too (#1667). This map is the one the detector missed entirely:
    // an imported alias equal to an existing multi-word canonical's space-free
    // form was reported collision-free, persisted, and then never fired,
    // because Pass 0 resolved the n-gram here first.
    let nospaceCanonicalMap = triggerIndex.canonicalsByKey(.nospace, deterministicOnly: true)

    // #992 pack fuzzy tier (LOWER authority). Single-word pack terms whose
    // scored surface length ≥ packFuzzyMinLength, built from the SAME lowercased
    // surfaces the scorer sees (normalization parity with the non-pack pools).
    // Multi-word pack terms and compounds stay out (deferred to the n-gram
    // follow-up). Scored only after every non-pack fuzzy pass misses.
    var packSingleFuzzyCandidates: [Lookups.SurfaceCanonical] = []
    for word in packWords {
      for alias in word.aliases where !alias.contains(" ") {
        let surface = alias.lowercased()
        if surface.count >= packFuzzyMinLength {
          packSingleFuzzyCandidates.append(
            Lookups.SurfaceCanonical(surface: surface, canonical: word.canonical))
        }
      }
    }
    // De-dupe by lowercased canonical: the same canonical can ship in two
    // enabled packs (e.g. "miralax" in medical+brands). Without de-duping, the
    // duplicate competes against itself in pack Pass 5 — both copies score
    // identically, driving the best-vs-second margin to 0 and wrongly rejecting
    // a valid fix (the Pass-5 loop, unlike Pass 4, has no same-canonical guard).
    var seenPackCanonicals = Set<String>()
    var packCanonicals: [String] = []
    for word in packWords {
      let canonical = word.canonical
      guard !canonical.contains(" "), canonical.count >= packFuzzyMinLength else { continue }
      if seenPackCanonicals.insert(canonical.lowercased()).inserted {
        packCanonicals.append(canonical)
      }
    }
    let packLowercasedCanonicals = packCanonicals.map { $0.lowercased() }

    // #992 precedence: every token the non-pack vocabulary already recognizes
    // as-is (single alias keys + canonical self-entries via nonPackSingleAliasMap,
    // plus all non-pack canonicals). The pack fuzzy tier is skipped for these.
    // Checker-only (learned) keys count too: a surface the user's own vocabulary
    // claims must never be handed to the pack fuzzy tier just because its own
    // claim no longer swaps deterministically (#3105).
    let nonPackExactKeys = Set(triggerIndex.canonicalsByKey(.single, nonPackOnly: true).keys)
      .union(nonPackCanonicalKeys)

    // #5177: prepare each fuzzy pool index-parallel to the pool it scores against.
    var preparer = SurfacePreparer()
    let preparedSingleFuzzy = singleFuzzyCandidates.map { preparer.prepare($0.surface) }
    let preparedCanonicals = lowercasedCanonicals.map { preparer.prepare($0) }
    let preparedMultiAliasByCount = multiAliasByCount.mapValues { pool in
      pool.map { preparer.prepare($0.alias) }
    }
    let preparedPackSingleFuzzy = packSingleFuzzyCandidates.map { preparer.prepare($0.surface) }
    let preparedPackCanonicals = packLowercasedCanonicals.map { preparer.prepare($0) }

    let learnedCanonicalKeys = Set(nonPackWords.filter { $0.learnedAt != nil }.map { $0.canonical.lowercased() })
    let checkerOnlyKeys = Set(triggerIndex.single.filter(\.value.checkerOnly).keys)
      .union(triggerIndex.multi.filter(\.value.checkerOnly).keys)
      .union(
        nonPackWords.filter { $0.learnedAt != nil && $0.canonical.contains(" ") }
          .map { $0.canonical.lowercased() })
    let hardSwaps = triggerIndex.single.merging(triggerIndex.multi) { _, multi in multi }
      .filter { $0.value.isUserAlias && !$0.value.checkerOnly }
    var lengths: [String: Set<Int>] = [:]
    for key in hardSwaps.keys {
      let parts = key.split(separator: " ", omittingEmptySubsequences: false)
      guard let first = parts.first, !first.isEmpty else { continue }
      lengths[String(first), default: []].insert(parts.count)
    }

    return Lookups(
      singleAliasMap: singleAliasMap,
      multiAliasMap: multiAliasMap,
      nospaceCanonicalMap: nospaceCanonicalMap,
      canonicalToID: canonicalToID,
      canonicalToWord: canonicalToWord,
      canonicals: canonicals,
      lowercasedCanonicals: lowercasedCanonicals,
      singleFuzzyCandidates: singleFuzzyCandidates,
      multiAliasByCount: multiAliasByCount,
      nonPackMultiAliasMap: nonPackMultiAliasMap,
      packSingleFuzzyCandidates: packSingleFuzzyCandidates,
      packCanonicals: packCanonicals,
      packLowercasedCanonicals: packLowercasedCanonicals,
      nonPackExactKeys: nonPackExactKeys,
      checkerOnlyKeys: checkerOnlyKeys,
      checkerOnlyMaxSpan: checkerOnlyKeys.map { $0.split(separator: " ").count }.max() ?? 0,
      learnedCanonicalKeys: learnedCanonicalKeys,
      learnedCanonicalMaxSpan: learnedCanonicalKeys.map { $0.split(separator: " ").count }.max() ?? 0,
      hardSwaps: hardSwaps,
      compoundOwners: triggerIndex.nospace.filter { !$0.value.checkerOnly },
      hardSwapLengthsByFirstToken: lengths.mapValues { $0.sorted(by: >) },
      preparedSingleFuzzy: preparedSingleFuzzy,
      preparedCanonicals: preparedCanonicals,
      preparedMultiAliasByCount: preparedMultiAliasByCount,
      preparedPackSingleFuzzy: preparedPackSingleFuzzy,
      preparedPackCanonicals: preparedPackCanonicals
    )
  }

  // MARK: - Replacement attribution (Phase 3a #631)

  /// Per-replacement attribution: which `CustomWord.id` this replacement
  /// originated from. Phase 3b consumes the list to bump `frequencyUsed` /
  /// `lastUsed` on each source. Phase 7 may extend with `pass: Int, span:
  /// Range<String.Index>` if needed (currently unused per bible §13).
  public struct Replacement: Sendable, Equatable {
    public let sourceID: UUID
    public init(sourceID: UUID) { self.sourceID = sourceID }
  }

  // MARK: - Main Correction

  /// Convenience overload — builds lookups inline. Use this when you only
  /// call `correct` once per vocabulary (legacy callers, tests).
  // periphery:ignore - test seam
  public func correct(_ text: String, against words: [CustomWord]) -> (
    corrected: String, replacements: [Replacement]
  ) {
    guard !words.isEmpty else { return (text, []) }
    let lookups = Self.buildLookups(words: words)
    return correct(text, using: lookups)
  }

  /// Phase 2b (#638) primary entry point. Accepts pre-built lookups so
  /// `WordCorrectionStep` can cache the build cost across calls of the same
  /// vocabulary generation. Pure function — safe to call off any actor.
  public func correct(_ text: String, using lookups: Lookups) -> (
    corrected: String, replacements: [Replacement]
  ) {
    let result = correctProtectingHardSwaps(text, using: lookups)
    return (result.corrected, result.replacements)
  }

  package func correctProtectingHardSwaps(_ text: String, using lookups: Lookups) -> (
    corrected: String, replacements: [Replacement], hardSwapRanges: [Range<Int>]
  ) {
    let singleAliasMap = lookups.singleAliasMap
    let multiAliasMap = lookups.multiAliasMap
    let nonPackMultiAliasMap = lookups.nonPackMultiAliasMap
    let nospaceCanonicalMap = lookups.nospaceCanonicalMap
    let canonicalToID = lookups.canonicalToID
    let canonicalToWord = lookups.canonicalToWord
    let canonicals = lookups.canonicals
    let lowercasedCanonicals = lookups.lowercasedCanonicals
    let singleFuzzyCandidates = lookups.singleFuzzyCandidates
    let multiAliasByCount = lookups.multiAliasByCount
    let packSingleFuzzyCandidates = lookups.packSingleFuzzyCandidates
    let packCanonicals = lookups.packCanonicals
    let packLowercasedCanonicals = lookups.packLowercasedCanonicals
    let nonPackExactKeys = lookups.nonPackExactKeys

    var replacements: [Replacement] = []
    // #5177: one pair of Levenshtein rows for every fuzzy pair this call scores.
    var scratch = LevenshteinScratch()
    // Keep the legacy tokenization on either side of a format separator.
    // Only a priority match spanning that invisible separator is ineligible.
    let scalars = text.unicodeScalars
    let original = scalars.split(omittingEmptySubsequences: false) {
      CharacterSet.whitespaces.contains($0)
    }
    let invisibleBoundaries = Set(original.indices.dropLast().compactMap { index in
      scalars[original[index].endIndex] == "\u{200B}" ? index + 1 : nil
    })
    let prepared = Self.prepareProtectedTokens(
      original.map(String.init), invisibleBoundaries: invisibleBoundaries, lookups: lookups)
    var tokens = prepared.tokens
    // Ordinary passes still see each other's text. Keep literal provenance
    // index-parallel to tokens and discard it when a later pass consumes it.
    var literalTokens = Array(repeating: false, count: tokens.count)
    func replaceTokens(_ range: Range<Int>, with text: String, literal: Bool = false) {
      tokens.replaceSubrange(range, with: [text])
      literalTokens.replaceSubrange(range, with: [literal])
    }
    replacements.append(contentsOf: prepared.hardSwaps.compactMap { $0.replacement })
    // Phase 3a (#631) helper: append a Replacement for the given canonical.
    // Falls through silently if the canonical lookup misses (shouldn't happen
    // with valid input — defensive only).
    func appendReplacement(forCanonical canonical: String) {
      if let id = canonicalToID[canonical.lowercased()] {
        replacements.append(Replacement(sourceID: id))
      }
    }

    // Pass 0: match adjacent words against the no-space namespace.
    if !nospaceCanonicalMap.isEmpty {
      var i = 0
      while i < tokens.count {
        if let match = Self.compoundMatch(in: tokens, at: i, lookups: lookups) {
          let slice = tokens[match.range]
          let canonical = match.owner.canonical
          let (firstPrefix, _, _) = splitPunctuation(tokens[i])
          let (_, _, lastSuffix) = splitPunctuation(tokens[match.range.upperBound - 1])
          let literal = match.owner.isUserAlias
            && match.owner.literalAliasKey == slice.map { stripPunctuation($0).lowercased() }.joined(separator: " ")
          replaceTokens(match.range, with: firstPrefix + canonical + lastSuffix, literal: literal)
          appendReplacement(forCanonical: canonical)
          #if DEBUG
            Self.logger.debug(
              "WordCorrector: type=ngram-compound source='\(match.source)' target='\(canonical)' n=\(match.range.count)"
            )
          #endif
        }
        i += 1
      }
    }

    // Token ranges the multi-word passes declared ALREADY CORRECT (#2406 r7).
    //
    // Reserving a span stopped the multi-word scan walking back into it, and
    // stopped there: Passes 3-5 map over every token independently and knew
    // nothing about it, so a single-word alias could rewrite one token of a span
    // this pass had just certified. Protection that ends at the pass boundary is
    // not protection — the user sees the same corruption, one pass later.
    //
    // Recorded in FINAL array coordinates and safe to do so: a reserved span is
    // never replaced, so it keeps its N tokens, and every later iteration acts
    // only at positions at or beyond its end.
    var reservedTokenRanges: [Range<Int>] = []

    // Pass 1 + 2: multi-word (exact then fuzzy)
    if !multiAliasMap.isEmpty {
      let maxSpan = multiAliasMap.keys.reduce(0) { max($0, $1.components(separatedBy: " ").count) }
      var i = 0
      while i < tokens.count {
        // ONE state answers "is this position settled, and by how far"
        // (#2406 review r9).
        //
        // It was TWO: `matched` for a replacement and `reservedSpan` for an
        // already-correct span. Both mean Pass 2 must not touch this position,
        // and Pass 2's gate consulted only the first — so reserving a span left
        // `matched` false and the fuzzy pass ran on text Pass 1 had just
        // certified. A settled position expressed as two booleans that must both
        // be remembered is the shape that produces exactly this omission; a
        // single value has nothing to forget.
        //
        // #2406 review r2: how far to advance when a span is left ALONE.
        //
        // A MATCHED span collapses to one token, so `i += 1` steps past it. An
        // ALREADY-CORRECT span does not — it keeps its N tokens — so advancing by
        // one lands back INSIDE text just declared protected, where a shorter
        // overlapping alias can rewrite it. `Alpha Beta Gamma.com` is correct as a
        // three-token span, and a `beta gamma` alias then rewrote it to
        // `Alpha Wrong.com`. Reserve the whole span instead.
        // `.replaced` advances by ONE because the span collapsed to a single
        // token; `.reserved(n)` advances by N because the span kept all of them.
        enum SpanOutcome {
          case replaced
          case reserved(Int)

          var advance: Int {
            switch self {
            case .replaced: return 1
            case .reserved(let span): return span
            }
          }
        }
        var outcome: SpanOutcome?

        for span in stride(from: min(maxSpan, tokens.count - i), through: 2, by: -1) {
          let slice = tokens[i..<(i + span)]
          let phrase = slice.map { stripPunctuation($0).lowercased() }.joined(separator: " ")
          let rawPhrase = slice.map { stripPunctuation($0) }.joined(separator: " ")

          // #341 Pass 1 reserved-word guard (same rationale as Pass 0).
          if Self.sliceContainsReservedTriggerWord(slice) {
            continue
          }
          // #3893: an alias never matches across dictated punctuation.
          if Self.sliceCrossesPunctuation(slice) {
            continue
          }

          // The peel, computed once for both the unpeeled and peeled slots.
          // Peeling can EXPOSE a reserved trigger word this guard could not see:
          // `emoji.com` is not `emoji` until the suffix comes off, so a peel that
          // exposes one yields no peeled slot rather than a forbidden match.
          let strippedCores = slice.map { stripPunctuation($0) }
          let domainSplit = strippedCores.last.flatMap { Self.splitDomainSuffix($0) }
          var peeledRawPhrase: String?
          if let domainSplit {
            var peeledCores = strippedCores
            peeledCores[peeledCores.count - 1] = domainSplit.bare
            if !peeledCores.contains(where: {
              Self.emojiTriggerReservedWords.contains($0.lowercased())
            }) {
              peeledRawPhrase = peeledCores.joined(separator: " ")
            }
          }

          // PASS 1 IS THE ONE PLACE EXACT MULTI-WORD MATCHING HAPPENS
          // (#2406 review r8, and the reason rounds 6, 7 and 8 each found a new
          // leak).
          //
          // Those three rounds were one root, and it was not any of the
          // individual holes they named. Exact matching had been SPLIT across
          // two passes — unpeeled here, peeled in Pass 2 — so this pass could
          // only DECLINE and hope the right thing picked the span up. Every
          // round found another thing that picked it up first:
          //
          //   r6  a pack unpeeled exact accepted before the user's peeled exact
          //   r7  declining fell through to a SHORTER span in this same loop
          //   r8  `break` handed off to Pass 2, which restarts at maxSpan, so a
          //       LONGER fuzzy candidate preempted the deferred exact
          //
          // Declining is not a decision. A pass that hands work away has to name
          // the destination, and there is always one more route to it — which is
          // this repo's own "describing a set instead of enumerating one".
          //
          // So the split is removed. All four (attempt x authority) slots are
          // resolved HERE, in one fixed order, and Pass 2 is fuzzy only:
          //
          //   1. unpeeled non-pack   the user's own word, as dictated
          //   2. peeled   non-pack   the user's own word, suffix peeled
          //   3. unpeeled pack       a pack term, as dictated
          //   4. peeled   pack       a pack term, suffix peeled
          //
          // This is Pass 4's ladder (#2281 round 7) ported wholesale rather than
          // approximated, which is what the reviewer meant from round 5 on by
          // "as the single-word path already does". Slot 4 is no longer a known
          // limit: this pass holds the wide map, so it can be expressed here at
          // no extra cost, and leaving it out was only ever an artifact of the
          // split.
          //
          // Non-pack membership is decided by `nonPackMultiAliasMap`, not by
          // `nonPackExactKeys` — that set is built from SINGLE alias keys and
          // canonicals only, so a multi-word phrase is absent from it whatever
          // its authority.
          var exactHit: (canonical: String, source: String, peeled: Bool)?
          let peeledKey = peeledRawPhrase?.lowercased()

          if let canonical = nonPackMultiAliasMap[phrase] {
            exactHit = (canonical, rawPhrase, false)
          } else if let key = peeledKey, let raw = peeledRawPhrase,
            let canonical = nonPackMultiAliasMap[key]
          {
            exactHit = (canonical, raw, true)
          } else if let canonical = multiAliasMap[phrase] {
            exactHit = (canonical, rawPhrase, false)
          } else if let key = peeledKey, let raw = peeledRawPhrase,
            let canonical = multiAliasMap[key]
          {
            exactHit = (canonical, raw, true)
          }

          if let exactHit {
            // ALREADY CORRECT RESERVES THE SPAN. Previously this pass fell
            // through to a shorter span when the text already equalled its
            // canonical — round 3's defect, which was fixed in Pass 2 and left
            // standing here because nothing had reached it yet.
            if exactHit.source == exactHit.canonical {
              outcome = .reserved(span)
              break
            }
            let (firstPrefix, _, _) = splitPunctuation(tokens[i])
            let (_, _, lastSuffix) = splitPunctuation(tokens[i + span - 1])
            // Reattached UNLESS the canonical already specifies its own domain —
            // the same rule Pass 4 and Pass 2's accept branch apply.
            let reattach =
              exactHit.peeled && !Self.isDomainShaped(exactHit.canonical)
              ? (domainSplit?.suffix ?? "") : ""
            let value = firstPrefix + exactHit.canonical + reattach + lastSuffix
            let literal = !exactHit.peeled && lookups.hardSwaps[phrase] != nil
            replaceTokens(i..<(i + span), with: value, literal: literal)
            appendReplacement(forCanonical: exactHit.canonical)
            outcome = .replaced
            #if DEBUG
              Self.logger.debug(
                "WordCorrector: type=multi-word-exact source='\(exactHit.source)' target='\(exactHit.canonical)' peeled=\(exactHit.peeled)"
              )
            #endif
            break
          }
        }

        // Pass 2: fuzzy multi-word fallback (only if exact missed for all spans)
        if outcome == nil {
          spanLoop: for span in stride(from: min(maxSpan, tokens.count - i), through: 2, by: -1) {
            let slice = tokens[i..<(i + span)]
            let phrase = slice.map { stripPunctuation($0).lowercased() }.joined(separator: " ")
            let rawPhrase = slice.map { stripPunctuation($0) }.joined(separator: " ")

            // #341 Pass 2 reserved-word guard (same rationale as Pass 0/1).
            if Self.sliceContainsReservedTriggerWord(slice) {
              continue
            }
            // #3893: same boundary rule as Pass 1.
            if Self.sliceCrossesPunctuation(slice) {
              continue
            }

            if let candidates = multiAliasByCount[span] {
              let preparedCandidates = lookups.preparedMultiAliasByCount[span] ?? []
              // #2312: TWO attempts when the span's LAST token carries a glued
              // domain suffix, mirroring the single-word path's proven shape.
              //
              // The bug this fixes is not "the peeled form was never tried" — it
              // is that the UNPEELED form already scores above threshold and
              // wins. `international platforn.com` against the alias
              // `international platform` scores 0.890, clears 0.85, and the
              // accept branch then rebuilds the span from `lastSuffix`, which is
              // EMPTY because the token ends in a letter. The dictated `.com` is
              // destroyed by a correction meant only to fix a spelling.
              //
              // So a "try peeled only if unpeeled failed" rule would not fix
              // anything. Both attempts are scored, then compared.
              let strippedCores = slice.map { stripPunctuation($0) }
              let domainSplit = strippedCores.last.flatMap { Self.splitDomainSuffix($0) }

              // The peel is computed ONCE, above both the exact lookup and the
              // fuzzy attempts, because both need it. Peeling can EXPOSE a
              // reserved trigger word the slice guard above could not see:
              // `emoji.com` is not `emoji` until the suffix comes off. Re-check
              // what the peel actually produced.
              var peeledRawPhrase: String?
              if let domainSplit {
                var peeledCores = strippedCores
                peeledCores[peeledCores.count - 1] = domainSplit.bare
                let exposesReservedWord = peeledCores.contains {
                  Self.emojiTriggerReservedWords.contains($0.lowercased())
                }
                if !exposesReservedWord { peeledRawPhrase = peeledCores.joined(separator: " ") }
              }

              // Exact matching is entirely Pass 1's now (#2406 r8). This pass is
              // fuzzy only, so there is no exact answer here for a fuzzy
              // candidate to preempt and no span handed across a pass boundary.
              let unpeeledOutcome = multiWordFuzzyAttempt(
                phrase: phrase, rawPhrase: rawPhrase, candidates: candidates,
                preparedCandidates: preparedCandidates, canonicalToWord: canonicalToWord,
                scratch: &scratch,
                // Restricted only when a peel is available: with no suffix to
                // swallow there is nothing for the restriction to protect, and
                // narrowing the pool would silently drop today's ordinary matches.
                domainShapedOnly: domainSplit != nil)

              var peeledOutcome: MultiWordFuzzyAttemptOutcome = .noCandidate
              if let peeledRaw = peeledRawPhrase {
                peeledOutcome = multiWordFuzzyAttempt(
                  phrase: peeledRaw.lowercased(), rawPhrase: peeledRaw,
                  candidates: candidates, preparedCandidates: preparedCandidates,
                  canonicalToWord: canonicalToWord, scratch: &scratch,
                  domainShapedOnly: false)
              }

              let winner: (candidate: MultiWordFuzzyCandidate, peeled: Bool)
              switch (unpeeledOutcome, peeledOutcome) {
              case (.alreadyCorrect, _), (_, .alreadyCorrect):
                // Already right as dictated. RESERVE the span — not `continue`,
                // which only tries a shorter one and then lets the outer loop walk
                // back into it.
                outcome = .reserved(span)
                // Labelled: a bare `break` inside a `switch` exits the SWITCH, falling
                // through to code that reads an uninitialised `winner`.
                break spanLoop
              case (.ambiguous, _), (_, .ambiguous):
                // An ambiguous attempt is NOT "found nothing": letting the other
                // attempt decide a span this one already judged uncertain is the
                // defect PR #2298 round 17 fixed one pass over.
                continue
              case (.candidate(let unpeeled), .candidate(let peeled)):
                // Cross-attempt ambiguity, which neither attempt's own margin can
                // see: two internally-clear winners can still disagree with each
                // other by less than the margin.
                if unpeeled.canonical != peeled.canonical,
                  abs(unpeeled.score - peeled.score) < Self.ambiguityMargin
                {
                  continue
                }
                winner = unpeeled.score >= peeled.score ? (unpeeled, false) : (peeled, true)
              case (.candidate(let unpeeled), .noCandidate):
                winner = (unpeeled, false)
              case (.noCandidate, .candidate(let peeled)):
                winner = (peeled, true)
              case (.noCandidate, .noCandidate):
                continue
              }

              let (firstPrefix, _, _) = splitPunctuation(tokens[i])
              let (_, _, lastSuffix) = splitPunctuation(tokens[i + span - 1])
              // Reattached UNLESS the canonical already specifies its own domain,
              // the same rule Pass 4 applies — and BEFORE `lastSuffix`, so
              // `platforn.com!` becomes canonical + `.com` + `!`.
              let reattachedDomainSuffix =
                winner.peeled && !Self.isDomainShaped(winner.candidate.canonical)
                ? (domainSplit?.suffix ?? "") : ""

              replaceTokens(
                i..<(i + span),
                with: firstPrefix + winner.candidate.canonical + reattachedDomainSuffix + lastSuffix)
              appendReplacement(forCanonical: winner.candidate.canonical)
              outcome = .replaced
              #if DEBUG
                let winningSource = winner.peeled ? (peeledRawPhrase ?? rawPhrase) : rawPhrase
                Self.logger.debug(
                  "WordCorrector: type=multi-word-fuzzy source='\(winningSource)' target='\(winner.candidate.canonical)' alias='\(winner.candidate.alias)' score=\(winner.candidate.score, format: .fixed(precision: 3)) margin=\(winner.candidate.margin, format: .fixed(precision: 3)) threshold=\(winner.candidate.threshold, format: .fixed(precision: 3)) stopword=\(winner.candidate.hasStopword) peeled=\(winner.peeled)"
                )
              #endif
              break
            }
          }
        }

        if case .reserved(let span) = outcome {
          reservedTokenRanges.append(i..<(i + span))
        }
        i += outcome?.advance ?? 1
      }
    }

    // Passes 3-5: single-word (per token)
    var singleWordLiteralTokens = Set<Int>()
    let corrected = tokens.enumerated().map { index, token -> String in
      // A span the multi-word passes certified as already correct is not offered
      // to the single-word passes at all (#2406 r7). Returning the token
      // untouched is the whole mechanism: there is no correction to make to text
      // that is already what the vocabulary says it should be.
      if reservedTokenRanges.contains(where: { $0.contains(index) }) { return token }
      let (prefix, core, suffix) = splitPunctuation(token)
      guard !core.isEmpty, core.count >= 2 else { return token }

      let coreLower = core.lowercased()

      // #341 EmojiFormatter trigger-word reservation: "emoji" and "emoticon"
      // are reserved from custom-word substitution. The guard is unconditional
      // (applies even when EmojiFormatter is disabled in Settings) because the
      // trigger semantics belong to the deterministic post-processor downstream,
      // not the per-user vocabulary layer. See plan §3.4.
      if Self.emojiTriggerReservedWords.contains(coreLower) {
        return token
      }
      if Self.isProtectedToken(token) { return token }

      // Compute the peeled form up front (used by steps 2 and 4 below).
      // The trigger is purely structural -- a dot followed by a non-empty
      // run of letters/digits/hyphens -- deliberately not limited to any
      // curated TLD list: fuzzy scoring can silently swallow ANY glued
      // suffix that survives edge-punctuation stripping, not only a
      // hand-picked set (Codex review, PR for #2281, finding P1 round 3).
      // If nothing ever matches the peeled core, the untouched original
      // token is returned below, so a permissive trigger costs nothing
      // when the suffix isn't actually a domain.
      var matchCore = core
      var peeledSuffix = ""
      let hasPeelableSuffix: Bool
      // #3892: a possessive or plural ending of a word we know is kept, not eaten. Only when no
      // domain peel applies; the grammar peel is a second kind of peel in the SAME ladder.
      var grammarPeel = false
      var grammarAmbiguous = false
      if let split = Self.splitDomainSuffix(core) {
        matchCore = split.bare
        peeledSuffix = split.suffix
        hasPeelableSuffix = true
      } else {
        hasPeelableSuffix = false
        switch Self.chooseGrammarPeel(core: core, lookups: lookups) {
        case .peel(let stem, let ending):
          matchCore = stem
          // A dictated "SLACKS" gets the saved spelling plus a lowercase ending ("Slacks").
          peeledSuffix = ending.lowercased()
          grammarPeel = true
        case .ambiguous:
          grammarAmbiguous = true
        case .none:
          break
        }
      }
      let matchCoreLower = matchCore.lowercased()
      let matchCoreEligible =
        !Self.emojiTriggerReservedWords.contains(matchCoreLower) && matchCore.count >= 2

      // A peeled suffix, once a match is found, is reattached UNLESS the
      // matched canonical is itself domain-shaped -- it already fully
      // specifies its own domain, whatever suffix the user actually said
      // (Codex review, PR for #2281, finding P2, rounds 2-4).
      func reattached(_ canonical: String) -> String {
        // A grammar ending is always kept; only a domain suffix yields to a domain-shaped canonical.
        let reattach =
          peeledSuffix.isEmpty || (!grammarPeel && Self.isDomainShaped(canonical)) ? "" : peeledSuffix
        return prefix + canonical + reattach + suffix
      }

      // Step 1 + 2: EXACT match to completion -- unpeeled, then peeled --
      // before any fuzzy pass runs at all, AND non-pack outranks pack
      // across that same boundary. Exact equality always outranks fuzzy
      // scoring (finding P1 round 4). Within exact itself, "non-pack always
      // wins over pack" must ALSO hold across the peel boundary: an
      // unpeeled key can resolve to a pack alias while the peeled key
      // resolves to the user's own alias (pack "githib.com", user
      // "githib") -- accepting the unpeeled pack match immediately would
      // preempt the higher-authority user match one step away (Codex
      // review, PR for #2281, finding P1 round 7). So both attempts are
      // computed first, and priority runs across all FOUR (attempt x
      // authority) slots in a fixed order: unpeeled non-pack, peeled
      // non-pack, unpeeled pack, peeled pack.
      let unpeeledExact = exactSingleWordMatch(core: core, coreLower: coreLower, lookups: lookups)
      let peeledExact =
        matchCoreEligible
        ? exactSingleWordMatch(core: matchCore, coreLower: matchCoreLower, lookups: lookups)
        : ExactSingleWordOutcome.noMatch

      func acceptExact(unpeeled: Bool, canonical: String) -> String {
        appendReplacement(forCanonical: canonical)
        #if DEBUG
          Self.logger.debug(
            "WordCorrector: type=alias source='\(unpeeled ? core : matchCore)' target='\(canonical)'"
          )
        #endif
        let value = unpeeled ? prefix + canonical + suffix : reattached(canonical)
        if unpeeled, lookups.hardSwaps[coreLower] != nil { singleWordLiteralTokens.insert(index) }
        return value
      }

      // `.alreadyCorrect` carries its own isPack, exactly like `.replace`,
      // so it participates in the SAME four-slot priority order rather than
      // short-circuiting unconditionally the instant either attempt hits
      // it. A PACK's own self-alias (canonical "GitHub.com", alias
      // "GitHub.com") being byte-for-byte correct on the unpeeled attempt
      // does not get to outrank a higher-authority NON-PACK alias reachable
      // only by peeling ("github" -> "Other") -- "non-pack always wins over
      // pack" is exactly as absolute for "leave it alone" as it is for
      // "replace it" (Codex cloud review, PR #2298, round 13). Only a
      // NON-PACK `.alreadyCorrect` is the unconditional "stop here" signal:
      // a deliberate user registration confirming the token is already
      // correct outranks everything else in this retry by construction.
      //
      // Slot 1: unpeeled, non-pack.
      if case .alreadyCorrect(false) = unpeeledExact { return token }
      if case .replace(let canonical, false) = unpeeledExact {
        return acceptExact(unpeeled: true, canonical: canonical)
      }
      // Slot 2: peeled, non-pack.
      if case .alreadyCorrect(false) = peeledExact { return token }
      if case .replace(let canonical, false) = peeledExact {
        return acceptExact(unpeeled: false, canonical: canonical)
      }
      // Slot 3: unpeeled, pack.
      if case .alreadyCorrect = unpeeledExact { return token }
      if case .replace(let canonical, _) = unpeeledExact {
        return acceptExact(unpeeled: true, canonical: canonical)
      }
      // Slot 4: peeled, pack.
      if case .alreadyCorrect = peeledExact { return token }
      if case .replace(let canonical, _) = peeledExact {
        return acceptExact(unpeeled: false, canonical: canonical)
      }

      // Step 3 + 4: non-pack FUZZY to completion -- unpeeled (restricted to
      // domain-shaped candidates), then peeled (unrestricted) -- before the
      // pack tier gets a turn at all, so "non-pack always wins over pack"
      // holds across the peel boundary too, not only within one attempt
      // (Codex review, PR for #2281; same shape as finding P1 round 4, one
      // tier down). Step 3's domain restriction is necessary because fuzzy
      // scoring CAN cross threshold against a glued suffix, but only when
      // the CANDIDATE compared against is itself bare -- a candidate that
      // is ALSO domain-shaped makes the raw comparison apples-to-apples, so
      // a near-miss like "githib.com" needs to try this unpeeled (finding
      // P1 round 3).
      //
      // Step 3 only runs when the token ITSELF has a peelable suffix (Codex
      // review round 5, P1): without that guard it ran even for an ordinary
      // no-dot word, comparing it against domain-shaped candidates it has
      // no business being compared against and letting a weaker
      // domain-shaped match preempt the correct bare candidate reachable
      // only at step 4 -- "enviouswhisper" scoring against
      // "enviouswhisper.com" purely because the strings share a long
      // prefix, with no dot in the input at all.
      // Clearing threshold on the unpeeled (domain-restricted) attempt does
      // not mean it is the STRONGER match: the peeled attempt can score
      // higher against the user's actual saved alias while the unpeeled
      // attempt merely clears the bar against an unrelated domain-shaped
      // distractor. Compute both before accepting either, and take the
      // higher score -- a raw candidate scoring 0.91 must not preempt a
      // peeled candidate scoring 0.97 (Codex cloud review, PR #2298, round
      // 14). Ties favor unpeeled, consistent with the exact-match tier's
      // own unpeeled-before-peeled precedence.
      func acceptFuzzy(unpeeled: Bool, canonical: String) -> String {
        // #3892: the stem fuzzy-matched a canonical and the ending put it back: the token was
        // already correct, so nothing is replaced and no replacement is counted.
        if !unpeeled, grammarPeel, canonical + peeledSuffix == core { return token }
        // The canonical already carries the ending ("McDonald's" for the stem "macdonal"): apply it
        // as saved, once, instead of reattaching a second ending or dropping a valid correction.
        if !unpeeled, grammarPeel, Self.endsWithEnding(canonical, peeledSuffix) {
          appendReplacement(forCanonical: canonical)
          return prefix + canonical + suffix
        }
        appendReplacement(forCanonical: canonical)
        let value = unpeeled ? prefix + canonical + suffix : reattached(canonical)
        if unpeeled, lookups.hardSwaps[coreLower] != nil { singleWordLiteralTokens.insert(index) }
        return value
      }
      // `.ambiguous` and `.noCandidate` MUST stay distinguishable to the
      // caller (Codex cloud review, PR #2298, round 16): collapsing both to
      // `nil` let an ambiguous NON-PACK tie fall through into the
      // lower-authority PACK tier as if non-pack had found nothing at all,
      // letting a pack candidate win a token that "non-pack always outranks
      // pack" says should have been left untouched instead.
      enum FuzzyTierOutcome {
        case accepted(String)
        case ambiguous
        case noCandidate
      }
      func strongerOf(
        _ unpeeled: SingleAttemptFuzzyOutcome,
        _ peeled: SingleAttemptFuzzyOutcome
      ) -> FuzzyTierOutcome {
        switch (unpeeled, peeled) {
        // Either attempt being ambiguous ON ITS OWN (two different
        // candidates too close together WITHIN that attempt's scan) is
        // just as terminal as the two attempts' winners being too close to
        // EACH OTHER below -- round 17 extends round 15's cross-attempt
        // margin check down into the attempts themselves.
        case (.ambiguous, _), (_, .ambiguous):
          return .ambiguous
        case let (.candidate(uc, us), .candidate(pc, ps)):
          // Each attempt already enforces `ambiguityMargin` WITHIN its own
          // candidate pool, but that says nothing about the margin BETWEEN
          // the two attempts' winners -- two different canonicals scoring
          // 0.956 and 0.959 are each unambiguous alone yet nowhere near
          // 0.05 apart from each other. Picking the higher score outright
          // is exactly the "guess when uncertain" this file otherwise never
          // does (Codex cloud review, PR #2298, round 15). Neither attempt
          // is confident enough to override the other.
          guard uc != pc, abs(us - ps) < Self.ambiguityMargin else {
            // #3892: the same canonical reached with and without a grammar ending keeps the ending.
            // Unless the canonical already ends that way ("Databrics" is a misspelling of
            // "Databricks", not "Databrick" plus s): then the whole-token reading wins.
            let keepEnding =
              grammarPeel && uc == pc
              && !Self.endsWithEnding(pc, peeledSuffix)
            return .accepted(
              us >= ps && !keepEnding
                ? acceptFuzzy(unpeeled: true, canonical: uc)
                : acceptFuzzy(unpeeled: false, canonical: pc))
          }
          return .ambiguous
        case let (.candidate(uc, _), .noCandidate):
          return .accepted(acceptFuzzy(unpeeled: true, canonical: uc))
        case let (.noCandidate, .candidate(pc, _)):
          return .accepted(acceptFuzzy(unpeeled: false, canonical: pc))
        case (.noCandidate, .noCandidate):
          return .noCandidate
        }
      }

      // Step 3 + 4: non-pack FUZZY to completion -- unpeeled (restricted to
      // domain-shaped candidates), then peeled (unrestricted) -- before the
      // pack tier gets a turn at all, so "non-pack always wins over pack"
      // holds across the peel boundary too, not only within one attempt
      // (Codex review, PR for #2281; same shape as finding P1 round 4, one
      // tier down). Step 3's domain restriction is necessary because fuzzy
      // scoring CAN cross threshold against a glued suffix, but only when
      // the CANDIDATE compared against is itself bare -- a candidate that
      // is ALSO domain-shaped makes the raw comparison apples-to-apples, so
      // a near-miss like "githib.com" needs to try this unpeeled (finding
      // P1 round 3).
      //
      // Step 3 only runs when the token ITSELF has a peelable suffix (Codex
      // review round 5, P1): without that guard it ran even for an ordinary
      // no-dot word, comparing it against domain-shaped candidates it has
      // no business being compared against and letting a weaker
      // domain-shaped match preempt the correct bare candidate reachable
      // only at step 4 -- "enviouswhisper" scoring against
      // "enviouswhisper.com" purely because the strings share a long
      // prefix, with no dot in the input at all.
      // #3892: two stems both saved words ("es" versus "s" readings) leave the token as dictated.
      if grammarAmbiguous { return token }
      // #3892 (option B, founder away, decided 2026-10-31): outside Latin letters a token that
      // is a saved word plus a short ending (Иванову for Иванов) is an inflection, never a
      // mishearing, so fuzzy matching leaves it as dictated. Exact matches ran above.
      if !CorrectionCandidateFilter.isLatin(core), Self.extendsSavedWord(coreLower, lookups: lookups) {
        return token
      }
      let unpeeledNonPackFuzzy =
        hasPeelableSuffix
        ? nonPackFuzzySingleWordMatch(
          core: core, coreLower: coreLower, lookups: lookups, domainShapedOnly: true,
          scratch: &scratch)
        : (grammarPeel
          ? nonPackFuzzySingleWordMatch(
            core: core, coreLower: coreLower, lookups: lookups, domainShapedOnly: false,
            scratch: &scratch)
          : .noCandidate)
      let peeledNonPackFuzzy =
        matchCoreEligible
        ? nonPackFuzzySingleWordMatch(
          core: matchCore, coreLower: matchCoreLower, lookups: lookups, domainShapedOnly: false,
          scratch: &scratch)
        : .noCandidate
      // An ambiguous non-pack tie is terminal, not "try pack next": pack is
      // lower authority and must never get a turn just because non-pack
      // couldn't confidently pick between two of ITS OWN candidates.
      switch strongerOf(unpeeledNonPackFuzzy, peeledNonPackFuzzy) {
      case .accepted(let result):
        return result
      case .ambiguous:
        return token
      case .noCandidate:
        break
      }

      // Step 5 + 6: pack fuzzy, the same unpeeled-then-peeled shape (step 5
      // gated on `hasPeelableSuffix` for the same reason step 3 is), only
      // reached once every higher-authority attempt above has missed. Step
      // 4's peeled non-pack fuzzy fixes the originally reported bug for a
      // bare (non-domain-shaped) alias.
      let unpeeledPackFuzzy =
        hasPeelableSuffix
        ? packFuzzySingleWordMatch(
          core: core, coreLower: coreLower, lookups: lookups, domainShapedOnly: true,
          scratch: &scratch)
        : (grammarPeel
          ? packFuzzySingleWordMatch(
            core: core, coreLower: coreLower, lookups: lookups, domainShapedOnly: false,
            scratch: &scratch)
          : .noCandidate)
      let peeledPackFuzzy =
        matchCoreEligible
        ? packFuzzySingleWordMatch(
          core: matchCore, coreLower: matchCoreLower, lookups: lookups, domainShapedOnly: false,
          scratch: &scratch)
        : .noCandidate
      // Nothing follows the pack tier, so ambiguous and no-candidate both
      // resolve to the same "leave it alone" outcome here.
      if case .accepted(let result) = strongerOf(unpeeledPackFuzzy, peeledPackFuzzy) {
        return result
      }

      return token
    }

    if replacements.isEmpty {
      // Preserve original separators and spelling bytes in a no-op, including
      // a selected Hard swap whose canonical was already present.
      let ranges = prepared.hardSwaps.map { swap in
        let start = original[swap.range.lowerBound].startIndex
        let end = original[swap.range.upperBound - 1].endIndex
        let lower = text.utf8.distance(from: text.utf8.startIndex, to: start)
        let upper = text.utf8.distance(from: text.utf8.startIndex, to: end)
        return lower..<upper
      }
      return (text, [], ranges)
    }
    let finalLiteralTokens = Set(corrected.indices.filter { index in
      singleWordLiteralTokens.contains(index)
        || (literalTokens[index] && corrected[index].utf8.elementsEqual(tokens[index].utf8))
    })
    let restored = prepared.restore(corrected, literalTokens: finalLiteralTokens)
    return (restored.text, replacements, restored.hardSwapRanges)
  }

  /// #3892: what to do with a possessive or plural ending on a single token.
  private enum GrammarPeel {
    case none
    case ambiguous
    case peel(stem: String, ending: String)
  }

  /// #3892: split "'s" / "’s" / "s" / "es" off a token when the stem is a word we know. The stem
  /// must be a CANONICAL self-entry (a saved or built-in word, never only an alias): an alias plus
  /// an ending is a different word, not a mishearing (#3339: "clods" is not "Claudes"). Without that
  /// evidence a single reading is still tried for fuzzy repair ("ChatGBT's"), on a stem of four or
  /// more letters. Two readings with evidence ("es" versus "s") are ambiguous: leave the token.
  private static func chooseGrammarPeel(core: String, lookups: Lookups) -> GrammarPeel {
    // A token with a space is a phrase an earlier pass already wrote ("Envious Labs"): not one word.
    guard !core.contains(where: \.isWhitespace) else { return .none }
    let lower = core.lowercased()
    // A token that already IS a saved or pack canonical ("Databricks") has nothing to peel. Pack
    // canonicals have no self-entry in `singleAliasMap`, so check the canonical lists directly.
    for variant in Self.apostropheVariants(lower)
    where lookups.canonicalToWord[variant] != nil || lookups.packLowercasedCanonicals.contains(variant) {
      return .none
    }
    var readings: [(stem: String, ending: String)] = []
    for apostrophe in ["'s", "\u{2019}s"] where lower.hasSuffix(apostrophe) {
      readings.append((String(core.dropLast(2)), String(core.suffix(2))))
    }
    if readings.isEmpty {
      if lower.hasSuffix("s") { readings.append((String(core.dropLast(1)), String(core.suffix(1)))) }
      if lower.hasSuffix("es") { readings.append((String(core.dropLast(2)), String(core.suffix(2)))) }
    }
    readings = readings.filter { $0.stem.count >= 2 && $0.stem.contains { $0.isLetter || $0.isNumber } }
    let known = readings.filter { reading in
      let key = reading.stem.lowercased()
      guard let canonical = lookups.singleAliasMap[key] else { return false }
      return canonical.lowercased() == key
    }
    if known.count == 1, let only = known.first { return .peel(stem: only.stem, ending: only.ending) }
    if known.count > 1 { return .ambiguous }
    // No saved stem: fuzzy repair only, and only for an apostrophe ending, which cannot be part of a
    // word ("ChatGBT's"). A plain final s on a misspelling may belong to the word ("Salesfors"), so it
    // keeps today's whole-token reading. A stem that is an alias is excluded, or the exact slots would
    // turn "clods" into "Claudes" (an alias plus an ending is another word, #3339).
    if readings.count == 1, let only = readings.first, only.ending.contains(where: { $0 == "'" || $0 == "\u{2019}" }),
      only.stem.count >= 4, lookups.singleAliasMap[only.stem.lowercased()] == nil
    {
      return .peel(stem: only.stem, ending: only.ending)
    }
    return .none
  }

  /// #3892: straight and curly apostrophes are one character for ending checks.
  private static func normalizedApostrophes(_ text: String) -> String {
    text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
  }

  /// #3892: the text with straight, then curly, apostrophes (a saved name may use either style).
  private static func apostropheVariants(_ lower: String) -> [String] {
    let straight = lower.replacingOccurrences(of: "\u{2019}", with: "'")
    return [straight, straight.replacingOccurrences(of: "'", with: "\u{2019}")]
  }

  /// #3892: the canonical already ends with this ending, in either apostrophe style.
  private static func endsWithEnding(_ canonical: String, _ ending: String) -> Bool {
    normalizedApostrophes(canonical).hasSuffix(normalizedApostrophes(ending))
  }

  /// #3892: the lowercased non-Latin token is a saved word followed by one to three more letters.
  private static func extendsSavedWord(_ lower: String, lookups: Lookups) -> Bool {
    let letters = Array(lower)
    guard letters.count >= 4 else { return false }
    // The prefix must be a saved CANONICAL (self-entry), never only an alias: Иваноф is a mishearing
    // of Иванов even when "иван" is an alias of something else.
    for tail in 1...3 where letters.count - tail >= 3 {
      let prefix = String(letters.dropLast(tail))
      if let canonical = lookups.singleAliasMap[prefix], canonical.lowercased() == prefix { return true }
    }
    return false
  }

  /// Pass 3 alone: exact single-word alias (includes canonical self-entries).
  /// Factored out so the outer single-word retry in `correct(using:)` can run
  /// EXACT matching to completion -- unpeeled, then peeled -- before trying
  /// any fuzzy pass. Exact equality always outranks fuzzy scoring and always
  /// respects the user/pack tiering baked into `singleAliasMap`, and that
  /// must hold even when a domain-shaped token is involved: a fuzzy match
  /// found via the unpeeled domain-restricted pass could otherwise preempt
  /// the user's own exact alias, reachable only by peeling first (Codex
  /// review, PR for #2281, finding P1 round 4).
  /// Returns the matched canonical AND whether it came from a pack term,
  /// but does NOT call `appendReplacement` or log -- the caller decides
  /// which of potentially several candidate exact matches (unpeeled vs
  /// peeled) actually wins before committing that side effect (Codex
  /// review, PR for #2281, finding P1 round 7: see the call site in
  /// `correct(using:)` for why the caller needs to see both before
  /// choosing).
  /// Three outcomes, not two, because the caller must react differently to
  /// "nothing registered for this key" than to "something IS registered and
  /// this token already IS that canonical" (Codex review, PR for #2281,
  /// finding P2 round 9): collapsing both into `nil` let the peeled attempt
  /// run even when the UNPEELED token was already letter-for-letter a real
  /// canonical -- e.g. core exactly equals canonical "GitHub.com", so no
  /// correction is needed at all, but an unrelated alias "github" (the
  /// peeled bare form) mapping to some OTHER canonical could still win,
  /// replacing text that was already correct. Exact self-identity is the
  /// strongest possible "leave this alone" signal there is; it must stop
  /// the whole single-word retry, not merely this one attempt.
  private enum ExactSingleWordOutcome {
    case replace(canonical: String, isPack: Bool)
    // Carries isPack too (Codex cloud review, PR #2298, round 13): a pack's
    // own self-alias being byte-for-byte correct must not outrank a
    // higher-authority non-pack alias reachable at a lower-priority slot --
    // "leave it alone" needs the same authority tag "replace it" already
    // has, or the caller has no way to arbitrate the two.
    case alreadyCorrect(isPack: Bool)
    case noMatch
  }

  private func exactSingleWordMatch(
    core: String, coreLower: String, lookups: Lookups
  ) -> ExactSingleWordOutcome {
    guard let canonical = lookups.singleAliasMap[coreLower] else { return .noMatch }
    // Authority comes from the matched KEY (`coreLower`), never from the
    // resulting canonical TEXT (Codex review, PR for #2281, finding P2
    // round 8): `canonicalToWord[canonical]` answers "who owns this
    // canonical STRING", which breaks when a pack alias and a user word
    // happen to share the same canonical text -- a pack alias "githib.com"
    // -> "Shared" would then be misattributed to the USER'S "Shared" word
    // and wrongly treated as non-pack. `singleAliasMap` is constructed so
    // non-pack always wins on a KEY collision, so `nonPackExactKeys`
    // (already the authority for exactly that construction) tells us
    // whether THIS key's mapping came from a non-pack term, unambiguously.
    // Computed before the already-correct check too (round 13): "already
    // correct" needs the same authority tag "replace" gets.
    let isPack = !lookups.nonPackExactKeys.contains(coreLower)
    guard core != canonical else { return .alreadyCorrect(isPack: isPack) }
    return .replace(canonical: canonical, isPack: isPack)
  }

  /// Pass 4-5 alone (non-pack fuzzy: aliases + canonical self-entries, then
  /// canonicals as fallback). Split from the pack tier so the outer
  /// single-word retry can run the FULL non-pack fuzzy tier -- unpeeled,
  /// then peeled -- before the pack tier gets a turn at all, the same way
  /// exact already runs to completion before any fuzzy pass. Without this
  /// split, a pack-tier fuzzy hit reachable unpeeled (domain-restricted)
  /// could preempt a non-pack fuzzy hit reachable only by peeling -- the
  /// identical shape of precedence violation Codex review round 4 found one
  /// tier up (exact vs. fuzzy), and "non-pack always wins over pack" is
  /// exactly as absolute an invariant in this file as "exact always wins
  /// over fuzzy" is.
  ///
  /// `domainShapedOnly` gates both loops: the unpeeled call site passes
  /// `true` (fuzzy is only safe unpeeled when comparing against an equally
  /// domain-shaped candidate -- both sides then carry a suffix, so nothing
  /// is silently swallowed); the peeled call site passes `false` (the
  /// ordinary, unrestricted pool).
  /// A single attempt's fuzzy result must distinguish "genuinely ambiguous"
  /// from "no candidate scored close at all" (Codex cloud review, PR #2298,
  /// round 17): collapsing both to the same `nil` let an in-pass ambiguity
  /// (two DIFFERENT candidates within `ambiguityMargin` of each other) read
  /// as "this attempt found nothing," which let a lower-authority pack
  /// match decide a token the non-pack tier had already found genuinely
  /// uncertain -- the identical shape round 16 fixed one layer up, for the
  /// cross-attempt (unpeeled vs. peeled) comparison instead of this
  /// within-attempt one.
  /// One Pass 2 fuzzy attempt's result (#2312).
  ///
  /// Mirrors `SingleAttemptFuzzyOutcome` deliberately, including its three-way
  /// shape: "genuinely ambiguous" must stay distinguishable from "nothing scored
  /// close", because collapsing them lets an in-attempt ambiguity read as "this
  /// attempt found nothing" and hands the decision to the other attempt — the
  /// defect round 17 of PR #2298 fixed one pass over.
  ///
  /// Carries more than the single-word version because Pass 2's debug line
  /// reports alias, margin, threshold and stopword state, and recomputing those
  /// at the call site would be a second place for them to drift.
  private struct MultiWordFuzzyCandidate {
    let canonical: String
    let alias: String
    let score: Double
    let margin: Double
    let threshold: Double
    let hasStopword: Bool
  }

  private enum MultiWordFuzzyAttemptOutcome {
    case candidate(MultiWordFuzzyCandidate)
    case ambiguous
    /// The phrase ALREADY equals its canonical — correct as dictated, nothing to
    /// do. TERMINAL for the span, and distinct from `.noCandidate` for the same
    /// reason `.ambiguous` is (#2406 cloud review).
    ///
    /// Collapsing it into `.noCandidate` let the OTHER attempt win and replace
    /// text that was already right: with `International Platform.com` dictated,
    /// the peeled attempt matches its canonical perfectly while an unrelated
    /// domain-shaped distractor can clear the threshold unpeeled — and the
    /// switch would accept the distractor. A hazard this PR's two-attempt design
    /// created; the single-attempt version had no other branch to hand it to.
    case alreadyCorrect
    case noCandidate
  }

  /// Score one phrase against the Pass 2 pool, applying every gate this pass
  /// already applied — stopword penalty, per-term override, best-vs-second
  /// ambiguity margin — to THIS attempt independently (#2312).
  ///
  /// `domainShapedOnly` gates the pool exactly as it does for the single-word
  /// path: the UNPEELED attempt passes `true`, because fuzzy is only safe
  /// unpeeled when compared against an equally domain-shaped candidate — both
  /// sides then carry a suffix, so nothing is silently swallowed. The PEELED
  /// attempt passes `false` and sees the ordinary pool.
  ///
  /// The stopword check is recomputed per attempt rather than shared: peeling
  /// can CHANGE it. `alpha and.com` carries the token `and.com` unpeeled and
  /// `and` once peeled, and the check is exact token membership — so a shared
  /// value would apply the wrong threshold to one of the two attempts.
  private func multiWordFuzzyAttempt(
    phrase: String,
    rawPhrase: String,
    candidates: [Lookups.AliasCanonical],
    preparedCandidates: [ScoringSurface],
    canonicalToWord: [String: CustomWord],
    scratch: inout LevenshteinScratch,
    domainShapedOnly: Bool
  ) -> MultiWordFuzzyAttemptOutcome {
    var bestScore = 0.0
    var secondBest = 0.0
    var bestCanonical = ""
    var bestAlias = ""

    // A phrase that IS one of a word's aliases with an English ending added
    // ("envious whispering", "envious whispers" vs "envious whisper") is a
    // different phrase, not a mishearing: it scored above the threshold and was
    // swallowed whole (#3339). Excluded per canonical, before ranking, so a
    // sibling alias ("envious wisper") cannot pick it up instead. A typo with no
    // such ending ("envious whisperr") still matches. An excluded canonical still
    // counts as a competitor for the margin, so a close call stays ambiguous
    // rather than handing the phrase to another word.
    let inflectedOf = Set(
      candidates.lazy.filter { Self.isInflection(phrase, of: $0.alias) }.map(\.canonical))
    var excludedBest = 0.0

    // #5177: the phrase is prepared once, on the first admitted pair.
    var preparedPhrase: ScoringSurface?
    for (index, entry) in candidates.enumerated() {
      if domainShapedOnly, !Self.isDomainShaped(entry.alias) { continue }
      let input = preparedPhrase ?? ScoringSurface(phrase)
      preparedPhrase = input
      let candidateScore = Self.score(input, preparedCandidates[index], scratch: &scratch)
      if inflectedOf.contains(entry.canonical) {
        excludedBest = max(excludedBest, candidateScore)
        continue
      }
      if candidateScore > bestScore {
        if bestCanonical != entry.canonical { secondBest = bestScore }
        bestScore = candidateScore
        bestCanonical = entry.canonical
        bestAlias = entry.alias
      } else if candidateScore > secondBest, entry.canonical != bestCanonical {
        secondBest = candidateScore
      }
    }

    guard bestScore > 0 else { return .noCandidate }
    secondBest = max(secondBest, excludedBest)

    let phraseTokens = Set(phrase.components(separatedBy: " "))
    let hasStopword = !phraseTokens.isDisjoint(with: Self.stopwords)
    let stopwordPenalty = hasStopword ? 0.05 : 0.0
    let override = canonicalToWord[bestCanonical.lowercased()]?.minSimilarityOverride
    let threshold = override ?? (Self.multiWordThreshold + stopwordPenalty)
    let margin = bestScore - secondBest

    // SELF-IDENTITY FIRST, ahead of both gates (#2406 review r3).
    //
    // "This text is already the canonical" is a fact about the INPUT. The
    // threshold and margin gates describe a COMPETITION between candidates, and a
    // competition cannot make correct text incorrect.
    //
    // Ordered last, the margin gate reached it first: with `Alpha Beta Gamma.com`
    // dictated and a near-twin alias present, the attempt returned `.ambiguous`
    // rather than `.alreadyCorrect` — and `.ambiguous` does not reserve the span,
    // so an overlapping `beta gamma` alias rewrote text that was already right.
    //
    // Safe to hoist above the threshold too: an exact self-match scores ~1.0, so
    // it clears any threshold it could have been measured against.
    guard rawPhrase != bestCanonical else { return .alreadyCorrect }

    guard bestScore >= threshold else {
      #if DEBUG
        Self.logger.debug(
          "WordCorrector: REJECT pass=multi-word-fuzzy source='\(rawPhrase)' best_target='\(bestCanonical)' alias='\(bestAlias)' score=\(bestScore, format: .fixed(precision: 3)) threshold=\(threshold, format: .fixed(precision: 3)) stopword=\(hasStopword) domain_only=\(domainShapedOnly) reason=below_threshold"
        )
      #endif
      return .noCandidate
    }
    guard margin >= Self.ambiguityMargin else {
      #if DEBUG
        Self.logger.debug(
          "WordCorrector: REJECT pass=multi-word-fuzzy source='\(rawPhrase)' best_target='\(bestCanonical)' alias='\(bestAlias)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(margin, format: .fixed(precision: 3)) stopword=\(hasStopword) domain_only=\(domainShapedOnly) reason=below_margin"
        )
      #endif
      return .ambiguous
    }

    return .candidate(
      MultiWordFuzzyCandidate(
        canonical: bestCanonical, alias: bestAlias, score: bestScore,
        margin: margin, threshold: threshold, hasStopword: hasStopword))
  }

  /// English endings that turn an alias word into another real word. A closed
  /// list on purpose: any other extra letters stay eligible as a typo.
  private static let inflectionEndings = ["ing", "ers", "er", "ed", "es", "s"]

  /// True when `phrase` equals `alias` token for token, except ONE token that is
  /// the alias token plus an ending from `inflectionEndings` (#3339).
  static func isInflection(_ phrase: String, of alias: String) -> Bool {
    let heard = phrase.lowercased().split(separator: " ")
    let known = alias.lowercased().split(separator: " ")
    guard heard.count == known.count, heard != known else { return false }
    var inflected = 0
    for (h, k) in zip(heard, known) where h != k {
      guard inflectionEndings.contains(where: { h == k + $0 }) else { return false }
      inflected += 1
    }
    return inflected == 1
  }

  private enum SingleAttemptFuzzyOutcome {
    case candidate(canonical: String, score: Double)
    case ambiguous
    case noCandidate
  }

  private func nonPackFuzzySingleWordMatch(
    core: String, coreLower: String,
    lookups: Lookups,
    domainShapedOnly: Bool,
    scratch: inout LevenshteinScratch
  ) -> SingleAttemptFuzzyOutcome {
    let singleFuzzyCandidates = lookups.singleFuzzyCandidates
    let canonicalToWord = lookups.canonicalToWord
    let lowercasedCanonicals = lookups.lowercasedCanonicals
    let canonicals = lookups.canonicals
    let preparedSingleFuzzy = lookups.preparedSingleFuzzy
    let preparedCanonicals = lookups.preparedCanonicals

    // Skip fuzzy for very short tokens
    guard core.count >= 3 else { return .noCandidate }

    // Determine threshold based on token length
    let effectiveThreshold =
      core.count <= Self.shortTokenMaxLength
      ? Self.shortTokenThreshold
      : Self.threshold

    // Pass 4: fuzzy single-word against aliases + canonical self-entries
    let coreLen = coreLower.count
    var bestScore = 0.0
    var secondBest = 0.0
    var bestMatch = ""
    // Tracks whether EITHER pass found a genuine ambiguity (score cleared
    // its own threshold but not its own margin) that neither pass went on
    // to resolve -- the function's FINAL fallback, not an early exit,
    // because a confident Pass 5 canonical match must still be able to
    // override a Pass 4 alias ambiguity (round 19: two Pass 4 aliases
    // scoring 0.970/0.959 against each other is genuinely ambiguous, but
    // Pass 5's own candidate pool can independently and confidently
    // resolve the SAME input at 0.970 with nothing else within 0.05 of
    // it -- Pass 5 answers a different, unambiguous question and must get
    // the chance to).
    var anyPassWasAmbiguous = false
    // #5177: the token is prepared once, on the first admitted pair of either pass.
    var preparedCore: ScoringSurface?

    for (index, entry) in singleFuzzyCandidates.enumerated() {
      let surface = entry.surface
      let canonical = entry.canonical
      // Admission must key off `surface` alone, never `canonical` too: the
      // comparison two lines below is `coreLower` (the raw, unpeeled input)
      // against `surface` -- the apples-to-apples reasoning that makes raw
      // comparison safe only holds when the SURFACE being scored is itself
      // domain-shaped. Admitting on a domain-shaped CANONICAL with a bare
      // surface let a long bare alias absorb the glued suffix as scoring
      // noise, reproducing the original bug through this pass instead
      // (Codex cloud review, PR #2298, round 11).
      if domainShapedOnly, !Self.isDomainShaped(surface) {
        continue
      }
      // Length-ratio pruning: skip if lengths differ too much for threshold
      let prepared = preparedSingleFuzzy[index]
      let surfLen = prepared.characters.count
      let lenRatio = Double(min(coreLen, surfLen)) / Double(max(coreLen, surfLen))
      if lenRatio < 0.5 { continue }

      let input = preparedCore ?? ScoringSurface(coreLower)
      preparedCore = input
      let s = Self.score(input, prepared, scratch: &scratch)
      if s > bestScore {
        if bestMatch != canonical { secondBest = bestScore }
        bestScore = s
        bestMatch = canonical
      } else if s > secondBest && canonical != bestMatch {
        secondBest = s
      }
    }

    // Phase 2 (#638) §8.2: vocab-size penalty + length-aware adjustment
    // applied per-candidate. Per-term override wins absolutely if set.
    let pass4VocabPenalty = Self.largeVocabPenalty(poolSize: singleFuzzyCandidates.count)
    let pass4LengthAdj = Self.lengthAwareAdjustment(candidateLength: bestMatch.count)
    let pass4Override = canonicalToWord[bestMatch.lowercased()]?.minSimilarityOverride
    let pass4Threshold =
      pass4Override ?? (effectiveThreshold + pass4VocabPenalty - pass4LengthAdj)
    let pass4Margin = bestScore - secondBest
    if bestScore >= pass4Threshold, pass4Margin >= Self.ambiguityMargin, core != bestMatch {
      #if DEBUG
        Self.logger.debug(
          "WordCorrector: type=alias-fuzzy source='\(core)' target='\(bestMatch)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(pass4Margin, format: .fixed(precision: 3)) threshold=\(pass4Threshold, format: .fixed(precision: 3))"
        )
      #endif
      return .candidate(canonical: bestMatch, score: bestScore)
    } else if bestScore >= pass4Threshold, pass4Margin < Self.ambiguityMargin {
      // Score clears the bar but the margin over the runner-up does not --
      // a genuine ambiguity between two DIFFERENT candidates, not "nothing
      // scored close." Record it and continue to Pass 5 rather than
      // returning immediately (round 17 stopped here; round 19 found that
      // too aggressive): Pass 5's canonical pool answers a DIFFERENT
      // question, so it may still resolve confidently on its own terms
      // even though Pass 4 couldn't. Only if Pass 5 ALSO fails to produce
      // a confident candidate does this ambiguity become the function's
      // final answer.
      #if DEBUG
        Self.logger.debug(
          "WordCorrector: REJECT pass=alias-fuzzy source='\(core)' best_target='\(bestMatch)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(pass4Margin, format: .fixed(precision: 3)) threshold=\(pass4Threshold, format: .fixed(precision: 3)) reason=below_margin"
        )
      #endif
      anyPassWasAmbiguous = true
    } else if bestScore > 0 {
      #if DEBUG
        let reason = bestScore < pass4Threshold ? "below_threshold" : "same_as_input"
        Self.logger.debug(
          "WordCorrector: REJECT pass=alias-fuzzy source='\(core)' best_target='\(bestMatch)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(pass4Margin, format: .fixed(precision: 3)) threshold=\(pass4Threshold, format: .fixed(precision: 3)) reason=\(reason)"
        )
      #endif
    }

    // Pass 5: fuzzy single-word against canonicals as fallback
    bestScore = 0.0
    secondBest = 0.0
    bestMatch = ""

    for (idx, targetLower) in lowercasedCanonicals.enumerated() {
      if domainShapedOnly, !Self.isDomainShaped(targetLower) { continue }
      let prepared = preparedCanonicals[idx]
      let targetLen = prepared.characters.count
      let lenRatio = Double(min(coreLen, targetLen)) / Double(max(coreLen, targetLen))
      if lenRatio < 0.5 { continue }

      let input = preparedCore ?? ScoringSurface(coreLower)
      preparedCore = input
      let s = Self.score(input, prepared, scratch: &scratch)
      if s > bestScore {
        secondBest = bestScore
        bestScore = s
        bestMatch = canonicals[idx]
      } else if s > secondBest {
        secondBest = s
      }
    }

    // Phase 2 (#638) §8.2: same hardening for Pass 5.
    let pass5VocabPenalty = Self.largeVocabPenalty(poolSize: lowercasedCanonicals.count)
    let pass5LengthAdj = Self.lengthAwareAdjustment(candidateLength: bestMatch.count)
    let pass5Override = canonicalToWord[bestMatch.lowercased()]?.minSimilarityOverride
    let pass5Threshold =
      pass5Override ?? (effectiveThreshold + pass5VocabPenalty - pass5LengthAdj)
    let pass5Margin = bestScore - secondBest
    if bestScore >= pass5Threshold, pass5Margin >= Self.ambiguityMargin, core != bestMatch {
      #if DEBUG
        Self.logger.debug(
          "WordCorrector: type=canonical-fuzzy source='\(core)' target='\(bestMatch)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(pass5Margin, format: .fixed(precision: 3)) threshold=\(pass5Threshold, format: .fixed(precision: 3))"
        )
      #endif
      return .candidate(canonical: bestMatch, score: bestScore)
    } else if bestScore >= pass5Threshold, pass5Margin < Self.ambiguityMargin {
      #if DEBUG
        Self.logger.debug(
          "WordCorrector: REJECT pass=canonical-fuzzy source='\(core)' best_target='\(bestMatch)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(pass5Margin, format: .fixed(precision: 3)) threshold=\(pass5Threshold, format: .fixed(precision: 3)) reason=below_margin"
        )
      #endif
      anyPassWasAmbiguous = true
    } else if bestScore > 0 {
      #if DEBUG
        let reason = bestScore < pass5Threshold ? "below_threshold" : "same_as_input"
        Self.logger.debug(
          "WordCorrector: REJECT pass=canonical-fuzzy source='\(core)' best_target='\(bestMatch)' score=\(bestScore, format: .fixed(precision: 3)) margin=\(pass5Margin, format: .fixed(precision: 3)) threshold=\(pass5Threshold, format: .fixed(precision: 3)) reason=\(reason)"
        )
      #endif
    }

    // Neither pass produced a confident candidate. If either was
    // genuinely ambiguous (rather than simply empty), that ambiguity is
    // this attempt's answer, not "no candidate" -- preserves round 16/17's
    // invariant that an unresolved ambiguity blocks the pack tier, now
    // correctly scoped to "unresolved by EITHER pass" instead of
    // "Pass 4 alone" (round 19).
    return anyPassWasAmbiguous ? .ambiguous : .noCandidate
  }

  /// #992 PACK FUZZY TIER — LOWER authority. Split from the non-pack fuzzy
  /// passes so the outer single-word retry can call this ONLY after BOTH
  /// non-pack fuzzy attempts (unpeeled, then peeled) have already missed --
  /// see `nonPackFuzzySingleWordMatch`'s doc comment for why that ordering,
  /// not merely "non-pack pool before pack pool within one call", is what
  /// this tier's whole reason for existing depends on. Pack matches
  /// additionally clear a stricter bar (`packFuzzyThresholdBump`) and a
  /// casing guard (a case-only change is never an improvement for the
  /// lowercase pack canonicals).
  private func packFuzzySingleWordMatch(
    core: String, coreLower: String,
    lookups: Lookups,
    domainShapedOnly: Bool,
    scratch: inout LevenshteinScratch
  ) -> SingleAttemptFuzzyOutcome {
    let packSingleFuzzyCandidates = lookups.packSingleFuzzyCandidates
    let packCanonicals = lookups.packCanonicals
    let packLowercasedCanonicals = lookups.packLowercasedCanonicals
    let nonPackExactKeys = lookups.nonPackExactKeys

    guard core.count >= 3 else { return .noCandidate }
    let effectiveThreshold =
      core.count <= Self.shortTokenMaxLength
      ? Self.shortTokenThreshold
      : Self.threshold
    let coreLen = coreLower.count

    // #992 precedence guard: if the token is already a recognized non-pack
    // term (user/builtin canonical or alias), it is correct as-is — packs
    // must not rewrite it. This covers the case where non-pack matching
    // produced no replacement precisely because no fix was needed.
    if nonPackExactKeys.contains(coreLower) {
      return .noCandidate
    }

    // Same "final answer, not an early exit" tracking as the non-pack
    // twin above (round 19): a Pack Pass 4 ambiguity must still let Pack
    // Pass 5 try to resolve confidently on its own terms.
    var anyPassWasAmbiguous = false
    // #5177: the token is prepared once, on the first admitted pair of either pack pass.
    var preparedCore: ScoringSurface?

    // Pack Pass 4: single-word pack aliases.
    if !packSingleFuzzyCandidates.isEmpty {
      var pBest = 0.0
      var pSecond = 0.0
      var pMatch = ""
      for (index, entry) in packSingleFuzzyCandidates.enumerated() {
        // Same fix as the non-pack Pass 4 above: admission keys off the
        // SURFACE alone, since that is what's actually scored against
        // `coreLower` below (Codex cloud review, PR #2298, round 11).
        if domainShapedOnly, !Self.isDomainShaped(entry.surface) {
          continue
        }
        let prepared = lookups.preparedPackSingleFuzzy[index]
        let surfLen = prepared.characters.count
        let lenRatio = Double(min(coreLen, surfLen)) / Double(max(coreLen, surfLen))
        if lenRatio < 0.5 { continue }
        let input = preparedCore ?? ScoringSurface(coreLower)
        preparedCore = input
        let s = Self.score(input, prepared, scratch: &scratch)
        if s > pBest {
          if pMatch != entry.canonical { pSecond = pBest }
          pBest = s
          pMatch = entry.canonical
        } else if s > pSecond && entry.canonical != pMatch {
          pSecond = s
        }
      }
      let vocabPenalty = Self.largeVocabPenalty(poolSize: packSingleFuzzyCandidates.count)
      let lengthAdj = Self.lengthAwareAdjustment(candidateLength: pMatch.count)
      let packThreshold =
        effectiveThreshold + vocabPenalty - lengthAdj + Self.packFuzzyThresholdBump
      let pMargin = pBest - pSecond
      if pBest >= packThreshold, pMargin >= Self.ambiguityMargin, core != pMatch {
        if coreLower == pMatch.lowercased() {
          // Casing guard: case-only change — suppress, fall through.
          #if DEBUG
            Self.logger.debug(
              "WordCorrector: SUPPRESS pass=pack-alias-fuzzy reason=case_only source='\(core)' target='\(pMatch)'"
            )
          #endif
        } else {
          #if DEBUG
            Self.logger.debug(
              "WordCorrector: type=pack-alias-fuzzy source='\(core)' target='\(pMatch)' score=\(pBest, format: .fixed(precision: 3)) margin=\(pMargin, format: .fixed(precision: 3)) threshold=\(packThreshold, format: .fixed(precision: 3))"
            )
          #endif
          return .candidate(canonical: pMatch, score: pBest)
        }
      } else if pBest >= packThreshold, pMargin < Self.ambiguityMargin {
        // Genuinely ambiguous, not merely absent (round 17) -- but record
        // and continue rather than return, so Pack Pass 5 still gets its
        // chance (round 19).
        #if DEBUG
          Self.logger.debug(
            "WordCorrector: REJECT pass=pack-alias-fuzzy source='\(core)' best_target='\(pMatch)' score=\(pBest, format: .fixed(precision: 3)) margin=\(pMargin, format: .fixed(precision: 3)) threshold=\(packThreshold, format: .fixed(precision: 3)) reason=below_margin"
          )
        #endif
        anyPassWasAmbiguous = true
      }
    }

    // Pack Pass 5: single-word pack canonicals.
    if !packLowercasedCanonicals.isEmpty {
      var pBest = 0.0
      var pSecond = 0.0
      var pMatch = ""
      for (idx, targetLower) in packLowercasedCanonicals.enumerated() {
        if domainShapedOnly, !Self.isDomainShaped(targetLower) { continue }
        let prepared = lookups.preparedPackCanonicals[idx]
        let targetLen = prepared.characters.count
        let lenRatio = Double(min(coreLen, targetLen)) / Double(max(coreLen, targetLen))
        if lenRatio < 0.5 { continue }
        let input = preparedCore ?? ScoringSurface(coreLower)
        preparedCore = input
        let s = Self.score(input, prepared, scratch: &scratch)
        if s > pBest {
          pSecond = pBest
          pBest = s
          pMatch = packCanonicals[idx]
        } else if s > pSecond {
          pSecond = s
        }
      }
      let vocabPenalty = Self.largeVocabPenalty(poolSize: packLowercasedCanonicals.count)
      let lengthAdj = Self.lengthAwareAdjustment(candidateLength: pMatch.count)
      let packThreshold =
        effectiveThreshold + vocabPenalty - lengthAdj + Self.packFuzzyThresholdBump
      let pMargin = pBest - pSecond
      if pBest >= packThreshold, pMargin >= Self.ambiguityMargin, core != pMatch {
        if coreLower == pMatch.lowercased() {
          #if DEBUG
            Self.logger.debug(
              "WordCorrector: SUPPRESS pass=pack-canonical-fuzzy reason=case_only source='\(core)' target='\(pMatch)'"
            )
          #endif
        } else {
          #if DEBUG
            Self.logger.debug(
              "WordCorrector: type=pack-canonical-fuzzy source='\(core)' target='\(pMatch)' score=\(pBest, format: .fixed(precision: 3)) margin=\(pMargin, format: .fixed(precision: 3)) threshold=\(packThreshold, format: .fixed(precision: 3))"
            )
          #endif
          return .candidate(canonical: pMatch, score: pBest)
        }
      } else if pBest >= packThreshold, pMargin < Self.ambiguityMargin {
        #if DEBUG
          Self.logger.debug(
            "WordCorrector: REJECT pass=pack-canonical-fuzzy source='\(core)' best_target='\(pMatch)' score=\(pBest, format: .fixed(precision: 3)) margin=\(pMargin, format: .fixed(precision: 3)) threshold=\(packThreshold, format: .fixed(precision: 3)) reason=below_margin"
          )
        #endif
        anyPassWasAmbiguous = true
      }
    }

    return anyPassWasAmbiguous ? .ambiguous : .noCandidate
  }

  // MARK: - Scoring

  /// Convenience entry for independent callers. Prepares both strings and uses its own
  /// short-lived scratch; the arithmetic is the prepared scorer's.
  public func score(_ candidate: String, against target: String) -> Double {
    var scratch = LevenshteinScratch()
    return Self.score(ScoringSurface(candidate), ScoringSurface(target), scratch: &scratch)
  }

  /// #5177: the one scoring implementation. Same three terms, weights and sum order as
  /// before the prepared-surface refactor.
  static func score(
    _ candidate: ScoringSurface, _ target: ScoringSurface, scratch: inout LevenshteinScratch
  ) -> Double {
    let lev =
      levenshteinSimilarity(candidate.characters, target.characters, scratch: &scratch)
      * levenshteinWeight
    let bigram = bigramDice(candidate, target) * bigramWeight
    let sdx = (candidate.soundex == target.soundex ? 1.0 : 0.0) * soundexWeight
    return lev + bigram + sdx
  }

  // MARK: - Levenshtein

  /// Two-row form of the full-grid recurrence: row `i` depends only on row `i - 1`, so the
  /// final distance is the same integer. A non-empty candidate against an empty target still
  /// traps on the inner `1...n` range, exactly as the full grid did.
  private static func levenshteinSimilarity(
    _ a: [Character], _ b: [Character], scratch: inout LevenshteinScratch
  ) -> Double {
    let m = a.count
    let n = b.count
    if m == 0 { return n == 0 ? 1.0 : 0.0 }
    // Taken out of the scratch so each row stays uniquely referenced while written.
    var previous = scratch.previous
    var current = scratch.current
    scratch.previous = []
    scratch.current = []
    if previous.count < n + 1 {
      previous = Array(repeating: 0, count: n + 1)
      current = Array(repeating: 0, count: n + 1)
    }
    for j in 0...n { previous[j] = j }
    for i in 1...m {
      current[0] = i
      for j in 1...n {
        current[j] =
          a[i - 1] == b[j - 1]
          ? previous[j - 1]
          : 1 + min(previous[j], current[j - 1], previous[j - 1])
      }
      swap(&previous, &current)
    }
    let dist = previous[n]
    scratch.previous = previous
    scratch.current = current
    return 1.0 - Double(dist) / Double(max(m, n))
  }

  // MARK: - Bigram Dice

  private static func bigramDice(_ a: ScoringSurface, _ b: ScoringSurface) -> Double {
    let ba = a.bigrams
    let bb = b.bigrams
    guard !ba.isEmpty || !bb.isEmpty else { return a.text == b.text ? 1.0 : 0.0 }
    // Counted, not materialized: |A ∩ B| by probing the larger set with the smaller.
    let (small, large) = ba.count <= bb.count ? (ba, bb) : (bb, ba)
    var intersection = 0
    for bigram in small where large.contains(bigram) { intersection += 1 }
    return 2.0 * Double(intersection) / Double(ba.count + bb.count)
  }

  // MARK: - Soundex

  private static let soundexMap: [Character: Character] = [
    "b": "1", "f": "1", "p": "1", "v": "1",
    "c": "2", "g": "2", "j": "2", "k": "2", "q": "2", "s": "2", "x": "2", "z": "2",
    "d": "3", "t": "3", "e": "0", "i": "0", "o": "0", "u": "0", "y": "0", "h": "0", "w": "0",
    "l": "4", "m": "5", "n": "5", "r": "6",
  ]

  static func soundexCode(_ s: String) -> String {
    let lower = s.lowercased()
    guard let first = lower.first else { return "0000" }

    var code = String(first.uppercased())
    var last = Self.soundexMap[first] ?? "0"

    for ch in lower.dropFirst() {
      guard let digit = Self.soundexMap[ch] else { continue }
      if digit != "0" && digit != last {
        code.append(digit)
        if code.count == 4 { break }
      }
      last = digit
    }

    while code.count < 4 { code.append("0") }
    return code
  }

  // MARK: - Helpers

  /// Splits `s` at its FIRST dot into (bare, suffix) when everything after
  /// that dot is a non-empty run of letters/digits/hyphens/dots (with no
  /// leading, trailing, or doubled dot) -- a purely STRUCTURAL definition of
  /// "looks like it ends in a domain suffix", deliberately not limited to
  /// any curated TLD list. One shared definition, used for BOTH questions
  /// this fix has to ask: is an INPUT token worth peeling, and is a saved
  /// ALIAS/CANONICAL domain-shaped.
  ///
  /// FIRST dot, not last: many countries' everyday domains are two-part
  /// suffixes -- ".co.jp", ".co.uk", ".com.au", ".co.in" -- not the single
  /// ".com" this app's own San-Francisco-built URL vetting was written
  /// around. Peeling only the LAST label left "GitHub.co.jp" reattaching as
  /// "GitHub.co" with the ".jp" silently eaten, and a bare alias "githab"
  /// glued to "githab.co.jp" never matched at all, because the leftover
  /// ".co" was still noise on the comparison. Peeling from the first dot
  /// takes the WHOLE suffix as one unit, whatever shape it has, which is
  /// what makes a brand name recoverable in a domain-suffix style this app
  /// was not built around by default.
  ///
  /// Codex review, PR for #2281, rounds 3-4: an earlier version reused
  /// `InverseTextNormalizer.urlTLDAlt` (the closed, ten-item TLD set
  /// `matcher-set-adversarial-tests` argues for reusing elsewhere) for BOTH
  /// questions, then for only ONE of them, and each split answer left a
  /// suffix outside that list unprotected somewhere -- `Enviousvisper.us`
  /// dropped its ".us" when the list gated the peel trigger; "GitHub.us"
  /// grew a duplicate suffix when the list gated only the dedup check.
  /// `urlTLDAlt` asserts semantic meaning ("this specific string IS a
  /// TLD"), which is the right bar for a POSITIVE identification (deciding
  /// spoken text represents a real URL). Here the bar is lower and
  /// symmetric: "is this worth trying as a suffix", never asserted as fact.
  /// It is not free to be wrong, though (Codex review round 5, P2 --
  /// correcting an earlier version of this comment that claimed it was): a
  /// peeled bare form can coincidentally EXACT-match a real, unrelated
  /// alias, so an over-permissive trigger produces a real wrong correction,
  /// not merely a harmless miss -- alias "v1" turned input "v1.2" into
  /// "VersionOne.2" before a first guard existed, and a looser
  /// "not all-digit" version of that guard still let "v1.2beta" and
  /// "v1.2.3rc1" through (Codex review round 6, P2: a rejected label needs
  /// to catch ALPHANUMERIC version/build tails, not only purely-numeric
  /// ones). The exclusion this function makes is therefore the strictest
  /// one that still matches real DNS policy rather than an arbitrary
  /// tightening: a real TLD label is ALL LETTERS -- current ICANN policy
  /// bars digits and hyphens from the TLD position entirely (unlike an
  /// ordinary hostname label, which permits both) -- so a final label
  /// carrying so much as one digit marks a version number, decimal, or
  /// IP-like token rather than a domain. A purely structural check
  /// otherwise generalizes to every user's vocabulary rather than the ten
  /// TLDs this app happens to vet for URL recognition elsewhere.
  ///
  /// KNOWN LIMIT, third face of the same tradeoff `knownDedupTLDs`'s own
  /// doc comment names (founder call, Codex cloud review round 17): an
  /// ALL-LETTERS suffix that is NOT a version number still passes this
  /// trigger even when it is an ordinary file extension or dotted
  /// identifier rather than a domain -- ".swift", ".py", ".js" are all
  /// structurally indistinguishable from a real TLD by this check alone.
  /// If a saved word's bare text coincidentally equals a dictated
  /// filename's stem, the peeled match can fire and silently reattach the
  /// extension to the wrong replacement ("config.swift" -- a saved
  /// "config" -> "Configuration" alias -- becomes "Configuration.swift").
  /// TRIED AND REJECTED: gating this trigger on `knownDedupTLDs`
  /// (mirroring `isDomainShaped`'s bar) closes that gap but empirically
  /// breaks real, already-shipped behavior this exact suite tests for --
  /// ".zzz" (round 3's own test, proving the trigger deliberately works
  /// OUTSIDE any curated list), ".technology" (round 12, a real TLD this
  /// list simply does not carry), and native-script IDN dedup
  /// suppression (".рф", non-ASCII and therefore uncurated by
  /// construction) all regressed when tried. The permissiveness this
  /// function documents above as necessary for THOSE cases is the same
  /// permissiveness that makes this one possible -- there is no purely
  /// structural or curated-list rule that admits one and excludes the
  /// other, because both are "an all-letters string after a dot" and
  /// nothing about the TEXT distinguishes a domain suffix from a file
  /// extension -- the same irreducible ambiguity `knownDedupTLDs` already
  /// accepts for dedup-suppression and fuzzy admission, surfacing at a
  /// THIRD site through a different signal (structural shape here, a
  /// curated word list there). Closing it needs the same two
  /// real, feature-sized mechanisms named there: a maintained
  /// public-suffix authority, or letting a word's OWNER mark it as a
  /// domain explicitly.
  private struct HardSwap {
    let range: Range<Int>
    let text: String
    let replacement: Replacement?
  }

  private struct ProtectedTokens {
    struct Payload {
      let text: String
      let hardSwap: Bool
    }

    var tokens: [String] = []
    var payloads: [String: Payload] = [:]
    var hardSwaps: [HardSwap] = []

    let inputTokens: Set<String>
    private var sequence = 0

    init(tokens: [String], hardSwaps: [HardSwap] = []) {
      self.inputTokens = Set(tokens)
      self.hardSwaps = hardSwaps
    }

    // Never reuse an identity already present in the input. Restore only full
    // marker tokens, so text resembling a marker remains literal.
    mutating func protect(_ value: String, hardSwap: Bool) -> String {
      var marker: String
      repeat {
        marker = "\u{E000}"
        var digits = sequence
        repeat {
          marker.unicodeScalars.append(Unicode.Scalar(0xE100 + UInt32(digits % 256))!)
          digits /= 256
        } while digits > 0
        marker += "\u{E001}"
        sequence += 1
      } while inputTokens.contains(marker)
      payloads[marker] = .init(text: value, hardSwap: hardSwap)
      return marker
    }

    func restore(_ tokens: [String], literalTokens: Set<Int>) -> (text: String, hardSwapRanges: [Range<Int>]) {
      guard !payloads.isEmpty || !literalTokens.isEmpty else { return (tokens.joined(separator: " "), []) }
      var text = ""
      var offset = 0
      var ranges: [Range<Int>] = []
      for (index, token) in tokens.enumerated() {
        if index > 0 {
          text += " "
          offset += 1
        }
        let payload = payloads[token]
        let value = payload?.text ?? token
        let end = offset + value.utf8.count
        if payload?.hardSwap == true || literalTokens.contains(index) { ranges.append(offset..<end) }
        text += value
        offset = end
      }
      return (text, ranges)
    }
  }

  private static func prepareProtectedTokens(
    _ tokens: [String], invisibleBoundaries: Set<Int>, lookups: Lookups
  ) -> ProtectedTokens {
    let needsProtectedPositions = lookups.checkerOnlyMaxSpan > 0 || lookups.learnedCanonicalMaxSpan > 0
    let cores = needsProtectedPositions ? tokens.map { stripPunctuationStatic($0).lowercased() } : []
    let learned = protectedPositions(cores, keys: lookups.checkerOnlyKeys, maxSpan: lookups.checkerOnlyMaxSpan)
    let learnedNames = protectedPositions(
      cores, keys: lookups.learnedCanonicalKeys, maxSpan: lookups.learnedCanonicalMaxSpan)
    let swaps = selectHardSwaps(
      tokens, learned: learned, learnedNames: learnedNames,
      invisibleBoundaries: invisibleBoundaries, lookups: lookups)
    var prepared = ProtectedTokens(tokens: tokens, hardSwaps: swaps)
    guard !learned.isEmpty || !swaps.isEmpty else {
      prepared.tokens = tokens
      return prepared
    }

    var index = 0
    var nextSwap = 0
    while index < tokens.count {
      if nextSwap < swaps.count, swaps[nextSwap].range.lowerBound == index {
        let swap = swaps[nextSwap]
        let marker = prepared.protect(swap.text, hardSwap: true)
        prepared.tokens.append(marker)
        index = swap.range.upperBound
        nextSwap += 1
      } else {
        if learned.contains(index) {
          let marker = prepared.protect(tokens[index], hardSwap: false)
          prepared.tokens.append(marker)
        } else {
          prepared.tokens.append(tokens[index])
        }
        index += 1
      }
    }
    return prepared
  }

  /// #3105: preserve the parts of learned surfaces not claimed by a Hard swap
  /// for the contextual checker. Detect them against the same unmodified input.
  private static func protectedPositions(_ cores: [String], keys: Set<String>, maxSpan: Int) -> Set<Int> {
    guard maxSpan > 0 else { return [] }
    var protected = Set<Int>()
    for i in cores.indices where !cores[i].isEmpty {
      for n in 1...min(maxSpan, cores.count - i) {
        if keys.contains(cores[i..<(i + n)].joined(separator: " ")) {
          protected.formUnion(i..<(i + n))
        }
      }
      if let split = splitDomainSuffix(cores[i]), keys.contains(split.bare) { protected.insert(i) }
    }
    return protected
  }

  /// Give priority to literal Hard swaps that overlap a learned spelling or
  /// compete at the same start. Unrelated different-start matches stay in the
  /// existing passes. An earlier verbatim swap can still block a later
  /// learned-overlap promotion if the two would consume the same token.
  private static func selectHardSwaps(
    _ tokens: [String], learned: Set<Int>, learnedNames: Set<Int>,
    invisibleBoundaries: Set<Int>, lookups: Lookups
  ) -> [HardSwap] {
    guard !lookups.hardSwaps.isEmpty else { return [] }
    let parts = tokens.map(splitPunctuationStatic)
    let cores = parts.map { $0.core.lowercased() }
    typealias Candidate = (range: Range<Int>, key: String, owner: TriggerOwner, overlapsLearned: Bool)
    var candidates: [(match: Candidate, competesAtStart: Bool)] = []
    for start in tokens.indices {
      guard let lengths = lookups.hardSwapLengthsByFirstToken[cores[start]] else { continue }
      var longest: Candidate?
      var competesAtStart = false
      for count in lengths where count <= tokens.count - start {
        let range = start..<(start + count)
        guard !range.dropFirst().contains(where: invisibleBoundaries.contains),
          !range.contains(where: learnedNames.contains)
        else { continue }
        let key = cores[range].joined(separator: " ")
        guard let owner = lookups.hardSwaps[key] else { continue }
        let last = parts[range.upperBound - 1]
        let slice = tokens[range]
        guard !cores[range].contains(where: emojiTriggerReservedWords.contains),
          !sliceCrossesPunctuation(slice)
        else { continue }
        let first = parts[start]
        // Only normal sentence-edge punctuation may be detached. In
        // particular, keycaps and enclosed letters are symbols even where a
        // Character reports them as a digit or a letter.
        guard first.prefix.allSatisfy(isLiteralEdgePunctuation),
          last.suffix.allSatisfy(isLiteralEdgePunctuation),
          parts[range].allSatisfy({ part in
            guard let first = part.core.unicodeScalars.first,
              let last = part.core.unicodeScalars.last
            else { return false }
            return isLiteralWordEdge(first) && isLiteralWordEdge(last)
          }),
          count > 1 || first.core.count >= 2
        else { continue }


        if longest != nil {
          competesAtStart = true
          break
        }
        longest = (range, key, owner, range.contains(where: learned.contains))
      }
      if let longest { candidates.append((longest, competesAtStart)) }
    }

    var nextLearnedStart = Array(repeating: tokens.count, count: candidates.count)
    var laterLearnedStart = tokens.count
    for index in candidates.indices.reversed() {
      nextLearnedStart[index] = laterLearnedStart
      if candidates[index].match.overlapsLearned {
        laterLearnedStart = candidates[index].match.range.lowerBound
      }
    }

    var selected: [HardSwap] = []
    var nextStart = 0
    var compoundCursor = 0
    for (index, candidate) in candidates.enumerated() {
      let (range, key, initialOwner, overlapsLearned) = candidate.match
      guard range.lowerBound >= nextStart,
        overlapsLearned || candidate.competesAtStart || nextLearnedStart[index] < range.upperBound
      else { continue }

      if !overlapsLearned {
        while compoundCursor < range.lowerBound {
          compoundCursor = compoundMatch(
            in: tokens, at: compoundCursor, avoiding: learned, lookups: lookups
          )?.range.upperBound ?? compoundCursor + 1
        }
        if compoundCursor > range.lowerBound { continue }
      }

      // Probe the actual first compound at this start, including its
      // already-correct stop, before adopting the owner of a shared spelling.
      // The literal priority can lift learned masks only inside its own span.
      var owner = initialOwner
      if let compound = compoundMatch(
        in: tokens, at: range.lowerBound, avoiding: learned, allowing: range, lookups: lookups)
      {
        // The ordinary compound pass may include an empty trailing token
        // from doubled whitespace. That is still the same literal claim.
        let coversLiteral = compound.range.upperBound >= range.upperBound
        let sameSpan = coversLiteral
          && tokens[range.upperBound..<compound.range.upperBound].allSatisfy(\.isEmpty)
        if sameSpan, compound.owner.literalAliasKey == key {
          owner = compound.owner
        } else if !overlapsLearned, coversLiteral, !sameSpan || !candidate.competesAtStart {
          // A compound cannot veto the longest literal at this start if a
          // disjoint learned-overlap swap will take some of its remaining input.
          // A compound is at most three tokens, so the lookahead is bounded.
          let interrupted = candidate.competesAtStart && candidates
            .dropFirst(index + 1)
            .prefix { $0.match.range.lowerBound < compound.range.upperBound }
            .contains { $0.match.overlapsLearned && $0.match.range.lowerBound >= range.upperBound }
          if !interrupted {
            compoundCursor = compound.range.upperBound
            continue
          }
        }
      }

      let corrected = parts[range.lowerBound].prefix + owner.canonical + parts[range.upperBound - 1].suffix
      let original = tokens[range].joined(separator: " ")
      selected.append(HardSwap(
        range: range, text: corrected,
        replacement: original.utf8.elementsEqual(corrected.utf8)
          ? nil : Replacement(sourceID: owner.wordID)))
      nextStart = range.upperBound
      compoundCursor = nextStart
    }
    return selected
  }

  private static func isLiteralEdgePunctuation(_ character: Character) -> Bool {
    edgePunctuation.contains(character) || character == "¿" || character == "¡"
  }

  private struct CompoundMatch {
    let range: Range<Int>
    let owner: TriggerOwner
    let source: String
  }

  /// The ordinary compound pass and the priority decision use one probe. A
  /// no-op at this start stops the compound attempt, leaving exact matching
  /// available. Protected text is either a marker or an original token index.
  private static func compoundMatch(
    in tokens: [String], at start: Int, avoiding protected: Set<Int> = [],
    allowing visible: Range<Int>? = nil, lookups: Lookups
  ) -> CompoundMatch? {
    for count in (1...min(3, tokens.count - start)).reversed() {
      let range = start..<(start + count)
      let slice = tokens[range]
      guard !range.contains(where: { protected.contains($0) && visible?.contains($0) != true }),
        !sliceContainsReservedTriggerWord(slice)
      else { continue }
      // Match the legacy split: its compound pass uses splitPunctuationStatic,
      // while the saved-claim probe for imports uses its own narrower edge set.
      let raw = slice.map { splitPunctuationStatic($0).core }
      let key = raw.map { $0.lowercased() }.joined()
      guard key.count >= 3, let owner = lookups.compoundOwners[key],
        !sliceCrossesPunctuation(slice), !joinsThroughStopword(slice, canonical: owner.canonical)
      else { continue }
      let source = raw.joined()
      if alreadySpells(raw, canonical: owner.canonical) { return nil }
      return CompoundMatch(range: range, owner: owner, source: source)
    }
    return nil
  }

  private static func isLiteralWordEdge(_ scalar: Unicode.Scalar) -> Bool {
    switch scalar.properties.generalCategory {
    case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
      .decimalNumber, .spacingMark, .nonspacingMark:
      return scalar != "\u{FE0E}" && scalar != "\u{FE0F}"
    default:
      return false
    }
  }

  private static func splitDomainSuffix(_ s: String) -> (bare: String, suffix: String)? {
    guard let firstDot = s.firstIndex(of: "."), firstDot > s.startIndex else { return nil }
    let tail = s[s.index(after: firstDot)...]
    guard !tail.isEmpty, tail.first != ".", tail.last != ".",
      tail.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "." })
    else {
      return nil
    }
    let labels = tail.split(separator: ".", omittingEmptySubsequences: false)
    guard labels.allSatisfy({ !$0.isEmpty }), let lastLabel = labels.last,
      Self.isPlausibleTLDLabel(lastLabel)
    else {
      return nil
    }
    return (String(s[s.startIndex..<firstDot]), String(s[firstDot...]))
  }

  /// True for an all-letters label (the ordinary case), OR a punycode
  /// A-label -- the ASCII-only form DNS actually carries for an
  /// internationalized TLD, always written as `xn--` followed by
  /// alphanumerics and hyphens (Russia's `.рф` is `.xn--p1ai`, e.g.). Real
  /// TLDs are never purely numeric or mixed-alphanumeric OUTSIDE this one
  /// prefixed shape, so accepting punycode here does not reopen the
  /// version-string/IP exclusions (Codex review, PR for #2281, finding P2
  /// round 8): "xn--p1ai" and "v1" are structurally distinguishable by the
  /// `xn--` prefix alone, and nothing that isn't real punycode happens to
  /// start with it.
  private static func isPlausibleTLDLabel(_ label: Substring) -> Bool {
    label.allSatisfy({ $0.isLetter }) || Self.isPunycodeTLDLabel(label)
  }

  /// The punycode-shape half of `isPlausibleTLDLabel`, factored out so
  /// `isDomainShaped` can require it WITHOUT also admitting arbitrary
  /// all-letters labels ("js", "academy", ...) the way the peel trigger
  /// does -- those two questions need different bars for the reasons
  /// `knownDedupTLDs`'s own doc comment gives (Codex review, PR for #2281,
  /// finding P2 round 9: a canonical whose domain is itself an
  /// internationalized name, written in its ASCII punycode form, was not
  /// recognized as domain-shaped at all -- `splitDomainSuffix` peeled it
  /// correctly, but the DEDUP check that decides whether to suppress a
  /// mismatched reattach only consulted the curated real-word TLD list,
  /// which can never contain an `xn--...` string).
  private static func isPunycodeTLDLabel(_ label: Substring) -> Bool {
    let lower = label.lowercased()
    guard lower.hasPrefix("xn--") else { return false }
    let rest = lower.dropFirst(4)
    return !rest.isEmpty && rest.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" })
  }

  /// A curated (not exhaustive) set of real TLDs, deliberately much broader
  /// than `InverseTextNormalizer.urlTLDAlt`'s original ten entries so common
  /// ccTLDs (`.us`, `.uk`, `.jp`, ...) are covered, but still a REAL,
  /// vetted list rather than "any letters after a dot". Read ONLY by
  /// `isDomainShaped` -- never by `splitDomainSuffix`'s peel trigger, which
  /// stays purely structural on purpose (see that function's doc comment).
  ///
  /// Why two different bars for what looks like the same question (Codex
  /// review round 6, P1): "is this worth TRYING to peel" tolerates being
  /// wrong for free -- nothing matches, the untouched token comes back.
  /// "Should a peeled suffix be SUPPRESSED because the matched canonical is
  /// already a domain" does not: a purely structural check here means any
  /// dotted brand name with a plausible-looking suffix -- "Node.js",
  /// "D3.js", "Vue.js", "Chart.js" are all real, common product names in
  /// exactly this shape -- gets misclassified as a domain and silently
  /// swallows a suffix the user actually said ("nodejs.com" -> "Node.js").
  /// A real TLD list is the only mechanical way to tell "GitHub.com" (a
  /// domain) from "Node.js" (a product name that happens to end in a
  /// dot-suffix): both are ALL-LETTERS after the dot, so no structural rule
  /// -- however tightened -- can separate them.
  /// KNOWN LIMIT, accepted rather than chased further (founder call,
  /// Codex review round 7, P2; reconfirmed round 16 against two MORE
  /// consequences of the same root cause): this list is CURATED, not
  /// exhaustive -- ICANN's real root zone has 1,500+ entries, and any
  /// hand-picked subset will always be missing one (round 7 named
  /// "GitHub.academy" as a real gTLD this list omits). `isDomainShaped`
  /// is the ONLY consumer, but it backs TWO different decisions that both
  /// inherit this same limit:
  /// - Dedup suppression (this function's own purpose): a saved domain
  ///   using a real TLD absent from this list is not recognized as
  ///   already-a-domain, so a peeled suffix can get appended to it a
  ///   second time.
  /// - Domain-restricted fuzzy ADMISSION (Pass 4/5 and their pack
  ///   equivalents' `domainShapedOnly` gate, round 16): a saved alias
  ///   using a real TLD absent from this list is excluded from the raw
  ///   (unpeeled) fuzzy scan entirely, so a near-miss like
  ///   "githib.photography" for a saved "githab.photography" never
  ///   matches, because ".photography" is not in this set.
  /// Round 16 also found the CONVERSE failure: a real TLD present in this
  /// list ("io") is simultaneously a common non-domain product-name
  /// suffix ("Socket.IO"), so a canonical like "Socket.IO" is
  /// misclassified as domain-shaped and silently drops a dictated ".com"
  /// -- the exact ambiguity this comment already names for "Node.js"
  /// (".js" is NOT curated) now shows up for a curated TLD too. Canonical
  /// text alone cannot resolve either direction: `matcher-set-adversarial-
  /// tests`'s generalisation gate is right that a hand-authored set is a
  /// prediction about users we haven't met -- the two mechanisms that
  /// would actually close it are bundling a maintained public-suffix
  /// authority, or letting a word's OWNER mark it as a domain explicitly
  /// rather than the app guessing from its text -- and both are real
  /// feature-sized additions, not a fix for this bug. The failure mode
  /// this list still has is narrow: it needs a saved word shaped like a
  /// domain (or ambiguously shaped like one) that is missing from, or
  /// collides with, this curated set, AND a separately-dictated domain
  /// suffix interacting with it, and (measured against the shipped pack
  /// and this founder's own live vocabulary while building this fix) zero
  /// words anywhere in this app are shaped like a domain at all today.
  private static let knownDedupTLDs: Set<String> = [
    "com", "org", "net", "edu", "gov", "mil", "int", "info", "biz", "name",
    "pro", "coop", "museum", "aero", "jobs", "mobi", "travel", "tel", "asia", "cat", "xxx",
    "io", "co", "dev", "app", "xyz", "me", "tv", "cc", "ai", "tech",
    "online", "site", "store", "shop", "cloud", "live", "life", "world", "media", "news",
    "agency", "studio", "design", "digital", "email", "expert", "guide", "help",
    "network", "software", "systems", "tools", "works", "so", "academy",
    "us", "uk", "ca", "au", "de", "fr", "jp", "cn", "in", "br",
    "ru", "es", "it", "nl", "se", "no", "dk", "fi", "pl", "ch",
    "at", "be", "pt", "gr", "ie", "nz", "sg", "hk", "tw", "kr",
    "mx", "ar", "za", "il", "ae", "sa", "tr", "id", "my", "th",
    "ph", "vn", "eu", "uy", "cl", "pe", "ec", "ve", "cr",
  ]

  /// True when `s` itself ends in a REAL domain-shaped suffix -- used to
  /// decide whether a saved alias/canonical is a domain in its own right,
  /// in which case a peeled suffix must never be appended to it a second
  /// time (Codex review, PR for #2281, finding P2 rounds 2-4, 6, 9). A
  /// punycode label (an internationalized domain's ASCII form) counts even
  /// though it can never appear in `knownDedupTLDs` -- that list holds
  /// real WORDS, and no curated word list can contain every possible
  /// `xn--...` string, but the `xn--` shape itself is unambiguous evidence
  /// on its own (round 9).
  ///
  /// A NATIVE-SCRIPT internationalized label (a real ccTLD written in its
  /// own Unicode form, never converted to punycode -- ".рф" as literal
  /// Cyrillic, not ".xn--p1ai") also counts, for a reason the curated-list
  /// exclusion for "Node.js" does NOT apply to here (local Codex sweep of
  /// PR #2298's cloud findings, same day): the false-positive risk that
  /// keeps this function from accepting "any all-letters label" is
  /// specifically an ENGLISH product-name risk (".js", ".io" as common
  /// English computing suffixes on real brand names). No ordinary English
  /// or Latin-script brand name coincidentally ends in a run of Cyrillic,
  /// CJK, or Arabic-script characters, so accepting "all-letters AND
  /// contains at least one non-ASCII character" here carries none of that
  /// risk while closing the gap for any real IDN this app cannot curate by
  /// string (there is no bounded list of "real internationalized domains"
  /// any more than there is of ASCII ones).
  private static func isDomainShaped(_ s: String) -> Bool {
    guard let split = Self.splitDomainSuffix(s) else { return false }
    guard let lastLabelSub = split.suffix.split(separator: ".").last else { return false }
    if Self.isPunycodeTLDLabel(lastLabelSub) { return true }
    if lastLabelSub.allSatisfy({ $0.isLetter }), lastLabelSub.contains(where: { !$0.isASCII }) {
      return true
    }
    return Self.knownDedupTLDs.contains(lastLabelSub.lowercased())
  }

  private func stripPunctuation(_ token: String) -> String {
    splitPunctuation(token).core
  }

  private func splitPunctuation(_ token: String) -> (prefix: String, core: String, suffix: String) {
    Self.splitPunctuationStatic(token)
  }

  static func splitPunctuationStatic(_ token: String) -> (
    prefix: String, core: String, suffix: String
  ) {
    var prefix = ""
    var core = token
    var suffix = ""
    while let first = core.first, !first.isLetter && !first.isNumber {
      prefix.append(first)
      core = String(core.dropFirst())
    }
    while let last = core.last, !last.isLetter && !last.isNumber {
      suffix = String(last) + suffix
      core = String(core.dropLast())
    }
    return (prefix, core, suffix)
  }
}
