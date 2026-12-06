import Foundation

public enum WordCategory: String, Codable, CaseIterable, Sendable {
  case general, person, brand, acronym, domain
}

/// The two named values of `CustomWord.minSimilarityOverride` (#634): what the word editor's
/// Loose and Strict choices store (nil is Standard). One owner, because the editor and the CSV
/// file (#1698), which writes them as the words `loose` and `strict`, must agree to the bit.
public enum CustomWordStrictness {
  public static let loose = 0.72
  public static let strict = 0.92
}

/// Origin of a `CustomWord`. Runtime-only — NOT persisted to disk.
///
/// Phase 0 (#640) introduces this enum so the corrector vs polish lane split
/// can be enforced: pack-sourced terms must reach `WordCorrector` only, never
/// the polish prompt (bible §2.2). The persisted JSON shape stays unchanged
/// because `source` is excluded from `CustomWord.CodingKeys`. Anything decoded
/// from `custom-words.json` is by definition `.user`.
public enum WordSource: String, Sendable, CaseIterable {
  case builtin  // ships in app bundle (CustomWordsManager.builtinDefaults)
  case user  // user-typed via Custom Terms UI; default for any decoded CustomWord
  // A learned word is `.user` too: what the app learned from an edit is
  // recorded on the word itself (`learnedAliases` / `learnedAt`, #996), never
  // as a runtime source tag, so the mark survives a relaunch.
  case pack  // installed vocabulary pack (ASR-mined alias dataset, #633 Phase 9).
  // Length-gated fuzzy in WordCorrector: pack terms match only after every
  // non-pack pass misses, so user/builtin words always win (#992). Corrector
  // lane only, never polish.
}

public struct CustomWord: Codable, Identifiable, Sendable, Hashable {
  public let id: UUID
  public var canonical: String
  public var aliases: [String]
  public var category: WordCategory
  public var priority: Int
  public var forceReplace: Bool
  public var caseSensitive: Bool
  /// Runtime origin tag. Excluded from on-disk serialization (see `CodingKeys`).
  /// Decoded values always have `source = .user`.
  public let source: WordSource
  /// Number of `WordCorrector` applications that replaced into this canonical's
  /// spelling. Phase 3a (#631) adds the field; Phase 3b ships the writer.
  /// Pre-Phase-3a entries decode as 0.
  public var frequencyUsed: Int
  /// Timestamp of the most recent `WordCorrector` application against this term.
  /// Phase 3a (#631) adds the field; Phase 3b ships the writer. Pre-Phase-3a
  /// entries decode as nil.
  public var lastUsed: Date?
  /// Per-term similarity threshold override. When non-nil, replaces the global
  /// `WordCorrector.threshold` for this term's fuzzy-pass acceptance check.
  /// Phase 2 (#638) adds the field; Phase 4 (#634) surfaces it as
  /// "Match strictness: Loose / Default / Strict" radio. Pre-Phase-2 entries
  /// decode as nil (use global threshold).
  public var minSimilarityOverride: Double?
  /// Durable bulk-import-enrichment queue flag (#1701 Chunk 2). `true` means
  /// "eligible and not yet durably checkpointed" — the entire durable work
  /// queue is a scan over this field, never a separate job list. Set only by
  /// `CustomWordsManager.commitImport`; cleared only by
  /// `CustomWordsManager.applyEnrichmentResults` or its Cancel sweep.
  /// Pre-#1701 entries decode as `false` (`decodeIfPresent(...) ?? false`).
  public var enrichmentPending: Bool
  /// The sound-alikes the app learned from the user's own edits (#996): the
  /// subset of `aliases` that Your Words marks with a sparkle. The manager's
  /// write-boundary normalization lands in Chunk 1b; no production path authors
  /// nonempty learned provenance before then. Persisted; pre-#996 entries decode
  /// as `[]`.
  public var learnedAliases: [String]
  /// When the app created this word from an edit (#996), nil for a word the
  /// user typed, imported or restored. Persisted; pre-#996 entries decode as nil.
  public var learnedAt: Date?

  /// The word or one of its sound-alikes is answered by the Learned Word Check
  /// rather than swapped. True for words learned from the user's edits and for
  /// the built-in Claude, whose "clod"/"clawed" are everyday words (#3339).
  public var hasCheckerAliases: Bool { learnedAt != nil || !learnedAliases.isEmpty }

  /// The one predicate behind the sparkle on a word row and the
  /// "Auto-learned" filter (#996): the USER's edits taught this word. A built-in
  /// that ships with checker aliases was not learned from anyone (#3339).
  public var isAutoLearned: Bool { source != .builtin && hasCheckerAliases }

  /// #3105: a learned sound-alike, or any alias of a word the app created from
  /// an edit, may only be applied by the learned-word checker.
  public func isCheckerOnly(alias: String) -> Bool {
    learnedAt != nil || hasLearnedAlias(alias)
  }

  package static func persistedSpellingKey(_ spelling: String) -> String {
    spelling.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
  }

  package var learnedAliasKeys: Set<String> {
    Set(learnedAliases.map(Self.persistedSpellingKey))
  }

  package func hasLearnedAlias(_ alias: String) -> Bool {
    let key = Self.persistedSpellingKey(alias)
    return learnedAliases.contains { Self.persistedSpellingKey($0) == key }
  }

  /// Whether a spelling added to this word can be a hard swap (#5075). Every alias of a word
  /// the app created from an edit is checker-only (`isCheckerOnly(alias:)`), so a spelling
  /// added to it is always checked first, whatever the person asked for.
  public var acceptsHardSwap: Bool { learnedAt == nil }

  public init(
    id: UUID = UUID(),
    canonical: String,
    aliases: [String] = [],
    category: WordCategory = .general,
    priority: Int = 0,
    forceReplace: Bool = false,
    caseSensitive: Bool = false,
    source: WordSource = .user,
    frequencyUsed: Int = 0,
    lastUsed: Date? = nil,
    minSimilarityOverride: Double? = nil,
    enrichmentPending: Bool = false,
    learnedAliases: [String] = [],
    learnedAt: Date? = nil
  ) {
    self.id = id
    self.canonical = canonical
    self.aliases = aliases
    self.category = category
    self.priority = priority
    self.forceReplace = forceReplace
    self.caseSensitive = caseSensitive
    self.source = source
    self.frequencyUsed = frequencyUsed
    self.lastUsed = lastUsed
    self.minSimilarityOverride = minSimilarityOverride
    self.enrichmentPending = enrichmentPending
    self.learnedAliases = learnedAliases
    self.learnedAt = learnedAt
  }

  /// The same word, re-tagged as user-authored (#1680).
  ///
  /// `source` is a `let`, so re-tagging means reconstructing. Needed where a
  /// built-in becomes a user override — editing one, or replacing one through
  /// import — because the value still carries `.builtin` from `builtinDefaults`
  /// until a relaunch decodes it as `.user`. Export filters on `source ==
  /// .user`, so without this an override would be missing from its own backup
  /// until the app restarted.
  public func ownedByUser() -> CustomWord {
    guard source != .user else { return self }
    return CustomWord(
      id: id,
      canonical: canonical,
      aliases: aliases,
      category: category,
      priority: priority,
      forceReplace: forceReplace,
      caseSensitive: caseSensitive,
      source: .user,
      frequencyUsed: frequencyUsed,
      lastUsed: lastUsed,
      minSimilarityOverride: minSimilarityOverride,
      enrichmentPending: enrichmentPending,
      learnedAliases: learnedAliases,
      learnedAt: learnedAt
    )
  }

  // `source` deliberately omitted — keeps persisted JSON byte-equivalent to the
  // pre-Phase-0 schema for the source field. Bible §6.5.
  // `frequencyUsed` + `lastUsed` ARE persisted (Phase 3a, bible §9.2). Forward-
  // compatible: older app versions ignore the new keys; backward-compatible:
  // pre-Phase-3a JSON files decode the new fields via `decodeIfPresent`.
  // `minSimilarityOverride` is persisted (Phase 2, bible §8.2 item 4). Same
  // additive forward/backward-compat semantics.
  // `learnedAliases` + `learnedAt` are persisted (#996). Same additive
  // semantics for READS; a pre-#996 build that WRITES the shared file drops
  // both keys for every word (the plan's stated downgrade limit).
  private enum CodingKeys: String, CodingKey {
    case id, canonical, aliases, category, priority, forceReplace, caseSensitive
    case frequencyUsed, lastUsed, minSimilarityOverride, enrichmentPending
    case learnedAliases, learnedAt
  }

  public init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try c.decode(UUID.self, forKey: .id)
    self.canonical = try c.decode(String.self, forKey: .canonical)
    self.aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
    self.category = try c.decodeIfPresent(WordCategory.self, forKey: .category) ?? .general
    self.priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 0
    self.forceReplace = try c.decodeIfPresent(Bool.self, forKey: .forceReplace) ?? false
    self.caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
    self.frequencyUsed = try c.decodeIfPresent(Int.self, forKey: .frequencyUsed) ?? 0
    self.lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed)
    self.minSimilarityOverride = try c.decodeIfPresent(Double.self, forKey: .minSimilarityOverride)
    self.enrichmentPending = try c.decodeIfPresent(Bool.self, forKey: .enrichmentPending) ?? false
    self.learnedAliases = try c.decodeIfPresent([String].self, forKey: .learnedAliases) ?? []
    self.learnedAt = try c.decodeIfPresent(Date.self, forKey: .learnedAt)
    self.source = .user
  }

  public func encode(to encoder: Encoder) throws {
    var c = encoder.container(keyedBy: CodingKeys.self)
    try c.encode(id, forKey: .id)
    try c.encode(canonical, forKey: .canonical)
    try c.encode(aliases, forKey: .aliases)
    try c.encode(category, forKey: .category)
    try c.encode(priority, forKey: .priority)
    try c.encode(forceReplace, forKey: .forceReplace)
    try c.encode(caseSensitive, forKey: .caseSensitive)
    try c.encode(frequencyUsed, forKey: .frequencyUsed)
    try c.encodeIfPresent(lastUsed, forKey: .lastUsed)
    try c.encodeIfPresent(minSimilarityOverride, forKey: .minSimilarityOverride)
    try c.encode(enrichmentPending, forKey: .enrichmentPending)
    try c.encode(learnedAliases, forKey: .learnedAliases)
    try c.encodeIfPresent(learnedAt, forKey: .learnedAt)
    // source intentionally NOT encoded.
  }
}
