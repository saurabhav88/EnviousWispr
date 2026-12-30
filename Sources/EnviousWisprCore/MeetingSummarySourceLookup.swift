import Foundation

/// Deterministic, 100% local on-demand lookup for approximate `"Related passage"` links in AI
/// summaries across every engine (EG-M, Apple Intelligence, Ollama, cloud) without adding `[T#]`
/// prompt tags during generation (#5747).
///
/// This is NOT a verified citation check (`MeetingSummaryReferenceValidator` owns verified links).
/// It ranks transcript turns and note blocks locally when the user clicks `View source`, and fails
/// closed (`nil`) on weak overlap, polarity/negation contradictions, unit/currency/period conflicts
/// around shared numbers, and ambiguous close ties.
public enum MeetingSummarySourceLookup {
  public struct TurnCandidate: Sendable, Equatable {
    public let id: String
    public let speaker: String?
    public let text: String
    public let startMs: Int

    public init(id: String, speaker: String?, text: String, startMs: Int) {
      self.id = id
      self.speaker = speaker
      self.text = text
      self.startMs = startMs
    }
  }

  public struct NoteCandidate: Sendable, Equatable {
    public let blockID: UUID
    public let text: String
    public let startedAtMs: Int?

    public init(blockID: UUID, text: String, startedAtMs: Int?) {
      self.blockID = blockID
      self.text = text
      self.startedAtMs = startedAtMs
    }
  }

  public enum Target: Sendable, Equatable {
    case turn(String)
    case note(UUID)
  }

  public struct Match: Sendable, Equatable {
    public let target: Target
    public let score: Double

    public init(target: Target, score: Double) {
      self.target = target
      self.score = score
    }
  }

  private struct Candidate {
    let target: Target
    let text: String
    let tokens: [String]
    let tokenSet: Set<String>
    let bigrams: Set<String>
    let numbers: Set<String>
    let sortMs: Int
    let isTurn: Bool
  }

  private static let stopWords: Set<String> = [
    "a", "an", "and", "are", "as", "at", "be", "been", "being", "but", "by", "can", "could",
    "did", "do", "does", "for", "from", "had", "has", "have", "he", "her", "him", "his", "how",
    "i", "if", "in", "into", "is", "it", "its", "just", "like", "me", "more", "most", "my",
    "of", "on", "or", "our", "out", "she", "should", "so", "some", "such", "than", "that",
    "the", "their", "them", "then", "there", "these", "they", "this", "those", "to", "too",
    "up", "us", "very", "was", "we", "were", "what", "when", "where", "which", "who", "will",
    "with", "would", "you", "your", "also", "about", "after", "before", "discussed", "noted",
    "mentioned", "said", "agreed", "meeting", "call", "team", "plan", "planning", "next",
  ]

  private static let negationWords: Set<String> = [
    "not", "never", "no", "none", "neither", "nor", "nothing", "nobody", "nowhere",
    "cannot", "can't", "cant", "don't", "dont", "didn't", "didnt", "doesn't", "doesnt",
    "won't", "wont", "wouldn't", "wouldnt", "shouldn't", "shouldnt", "couldn't", "couldnt",
    "isn't", "isnt", "aren't", "arent", "wasn't", "wasnt", "weren't", "werent",
    "rejected", "canceled", "cancelled", "dropped", "declined", "refused", "opposed", "without",
  ]

  private static let periodGroups: [(name: String, tokens: Set<String>)] = [
    ("year", ["year", "yearly", "annual", "annually", "yr", "yrs"]),
    ("month", ["month", "monthly", "mo", "mos"]),
    ("week", ["week", "weekly", "wk", "wks"]),
    ("day", ["day", "daily"]),
    ("hour", ["hour", "hourly", "hr", "hrs"]),
  ]

  private static let unitGroups: [(name: String, symbols: [String], words: Set<String>)] = [
    ("ms", [], ["ms", "msec", "msecs", "millisecond", "milliseconds"]),
    ("sec", [], ["sec", "secs", "second", "seconds"]),
    ("min", [], ["min", "mins", "minute", "minutes"]),
    ("percent", ["%"], ["percent", "percentage", "pct"]),
    ("kb", [], ["kb", "kilobyte", "kilobytes"]),
    ("mb", [], ["mb", "megabyte", "megabytes"]),
    ("gb", [], ["gb", "gigabyte", "gigabytes"]),
    ("tb", [], ["tb", "terabyte", "terabytes"]),
    ("px", [], ["px", "pixel", "pixels"]),
    ("pt", [], ["pt", "pts", "point", "points"]),
    ("celsius", ["°c"], ["celsius"]),
    ("fahrenheit", ["°f"], ["fahrenheit"]),
  ]

  private static let currencyMarkers: [(name: String, symbols: [String], words: Set<String>)] = [
    ("usd", ["$"], ["usd", "dollar", "dollars"]),
    ("gbp", ["£"], ["gbp", "pound", "pounds"]),
    ("eur", ["€"], ["eur", "euro", "euros"]),
    ("jpy", ["¥"], ["jpy", "yen"]),
  ]

  /// Returns the single best non-contradictory, unambiguous `"Related passage"` for `claimText`,
  /// or `nil` when evidence is weak, contradictory, or ambiguous.
  public static func bestMatch(
    for claimText: String,
    turns: [TurnCandidate],
    notes: [NoteCandidate]
  ) -> Match? {
    let cleanedClaim = stripMarkdown(claimText)
    let claimTokens = tokenize(cleanedClaim)
    let claimInformative = informativeTokens(claimTokens)
    guard !claimInformative.isEmpty else { return nil }
    let claimSet = Set(claimInformative)
    let claimBigrams = makeBigrams(claimTokens)
    let claimNumbers = extractNumbers(cleanedClaim)
    let claimNegated = hasNegation(claimTokens)
    let claimPeriods = matchedPeriods(in: claimTokens)
    let claimCurrencies = matchedCurrencies(raw: cleanedClaim, tokens: claimTokens)
    let claimUnits = matchedUnits(raw: cleanedClaim, tokens: claimTokens)

    var candidates: [Candidate] = []
    candidates.reserveCapacity(turns.count + notes.count)
    for turn in turns {
      let text = turn.text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !text.isEmpty else { continue }
      let toks = tokenize(text)
      let info = informativeTokens(toks)
      guard !info.isEmpty else { continue }
      candidates.append(
        Candidate(
          target: .turn(turn.id), text: text, tokens: toks, tokenSet: Set(info),
          bigrams: makeBigrams(toks), numbers: extractNumbers(text),
          sortMs: turn.startMs, isTurn: true))
    }
    for note in notes {
      let text = stripMarkdown(note.text)
      guard !text.isEmpty else { continue }
      let toks = tokenize(text)
      let info = informativeTokens(toks)
      guard !info.isEmpty else { continue }
      candidates.append(
        Candidate(
          target: .note(note.blockID), text: text, tokens: toks, tokenSet: Set(info),
          bigrams: makeBigrams(toks), numbers: extractNumbers(text),
          sortMs: note.startedAtMs ?? Int.max, isTurn: false))
    }
    guard !candidates.isEmpty else { return nil }

    // Document frequency across candidates for IDF weighting.
    var df: [String: Int] = [:]
    for c in candidates {
      for tok in c.tokenSet {
        df[tok, default: 0] += 1
      }
    }
    let docCount = Double(candidates.count)
    func tokenWeight(_ tok: String) -> Double {
      let base: Double
      if isNumericToken(tok) {
        base = 3.0
      } else if tok.count >= 4 {
        base = 1.5
      } else {
        base = 1.0
      }
      let freq = Double(df[tok] ?? 1)
      let idf = log((docCount + 1.0) / (freq + 0.5)) + 1.0
      return base * max(0.5, idf)
    }

    var claimWeights: [String: Double] = [:]
    var totalClaimWeight = 0.0
    for tok in claimSet {
      let w = tokenWeight(tok)
      claimWeights[tok] = w
      totalClaimWeight += w
    }
    guard totalClaimWeight > 0 else { return nil }

    var ranked: [(candidate: Candidate, score: Double)] = []
    for c in candidates {
      let overlap = claimSet.intersection(c.tokenSet)
      guard !overlap.isEmpty else { continue }

      let sharedNumbers = claimNumbers.intersection(c.numbers)
      let hasMultiDigitAnchor = sharedNumbers.contains(where: { $0.count >= 2 })

      // Require >= 2 distinct informative matches including at least 1 non-numeric token so a
      // shared dollar amount alone never links an unrelated topic (#5747 Codex R1).
      guard overlap.count >= 2, overlap.contains(where: { !isNumericToken($0) }) else { continue }

      // Reject clear polarity/negation contradictions on anchored claims.
      if hasNegation(c.tokens) != claimNegated {
        continue
      }

      // Reject numeric/period/currency conflicts (e.g. "$120/year" vs "$120/month", "$50" vs "£50",
      // or "Q3 ... 25 percent" vs "Q3 ... 10 percent").
      if !claimNumbers.isEmpty, !c.numbers.isEmpty, !claimNumbers.isSubset(of: c.numbers) {
        continue
      }
      if !claimPeriods.isEmpty {
        let candPeriods = matchedPeriods(in: c.tokens)
        if !candPeriods.isEmpty, candPeriods.isDisjoint(with: claimPeriods) {
          continue
        }
      }
      if !claimCurrencies.isEmpty {
        let candCurrencies = matchedCurrencies(raw: c.text, tokens: c.tokens)
        if !candCurrencies.isEmpty, candCurrencies.isDisjoint(with: claimCurrencies) {
          continue
        }
      }
      if !claimUnits.isEmpty {
        let candUnits = matchedUnits(raw: c.text, tokens: c.tokens)
        if !candUnits.isEmpty, candUnits.isDisjoint(with: claimUnits) {
          continue
        }
      }

      var matchedWeight = 0.0
      for tok in overlap {
        matchedWeight += claimWeights[tok] ?? 1.0
      }
      let coverage = matchedWeight / totalClaimWeight
      guard coverage >= 0.30 else { continue }

      let bigramHits = claimBigrams.intersection(c.bigrams).count
      let bigramBonus = min(0.25, Double(bigramHits) * 0.06)
      let anchorBonus = hasMultiDigitAnchor ? 0.15 : 0.0
      let score = coverage + bigramBonus + anchorBonus
      ranked.append((c, score))
    }

    guard !ranked.isEmpty else { return nil }
    ranked.sort { a, b in
      if abs(a.score - b.score) > 1e-6 { return a.score > b.score }
      if a.candidate.isTurn != b.candidate.isTurn { return a.candidate.isTurn }
      if a.candidate.sortMs != b.candidate.sortMs { return a.candidate.sortMs < b.candidate.sortMs }
      return a.candidate.text < b.candidate.text
    }

    let best = ranked[0]
    // Fail closed on ambiguous close ties pointing to a different turn/note.
    if ranked.count >= 2 {
      let second = ranked[1]
      if best.score > 0, (best.score - second.score) / best.score < 0.10 {
        return nil
      }
    }
    return Match(target: best.candidate.target, score: best.score)
  }

  // MARK: - Text normalization helpers

  private static func stripMarkdown(_ raw: String) -> String {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    for prefix in [
      "- [ ] ", "- [x] ", "- [X] ", "* [ ] ", "* [x] ", "* [X] ", "+ [ ] ", "+ [x] ", "+ [X] ",
      "- ", "* ", "+ ", "[ ] ", "[x] ", "[X] ",
    ] {
      if text.hasPrefix(prefix) {
        text = String(text.dropFirst(prefix.count))
        break
      }
    }
    return
      text
      .replacingOccurrences(of: "**", with: "")
      .replacingOccurrences(of: "__", with: "")
      .replacingOccurrences(of: "`", with: "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static func tokenize(_ text: String) -> [String] {
    let normalized = text
      .replacingOccurrences(of: "\u{2019}", with: "'")
      .replacingOccurrences(of: "\u{2018}", with: "'")
      .replacingOccurrences(of: "\u{02BC}", with: "'")
    var tokens: [String] = []
    var current = ""
    func flush() {
      if !current.isEmpty {
        tokens.append(current.lowercased())
        current.removeAll(keepingCapacity: true)
      }
    }
    for ch in normalized {
      if ch.isLetter || ch.isNumber || ch == "'" {
        current.append(ch)
      } else if (ch == "," || ch == ".") && current.last?.isNumber == true {
        // Keep internal decimal/thousands separators temporarily; normalized in extractNumbers.
        current.append(ch)
      } else {
        flush()
      }
    }
    flush()
    return tokens.map { tok in
      var s = tok
      while s.hasSuffix(".") || s.hasSuffix(",") { s.removeLast() }
      return s
    }.filter { !$0.isEmpty }
  }

  private static func informativeTokens(_ tokens: [String]) -> [String] {
    tokens.compactMap { tok -> String? in
      if isNumericToken(tok) {
        return normalizeNumber(tok)
      }
      let stripped = tok.replacingOccurrences(of: "'", with: "")
      if stopWords.contains(tok) || stopWords.contains(stripped) { return nil }
      if negationWords.contains(tok) || negationWords.contains(stripped) { return nil }
      // Drop pure period nouns? Keep them so coverage reflects specific schedule wording.
      guard tok.count >= 2 else { return nil }
      return tok
    }
  }

  private static func makeBigrams(_ tokens: [String]) -> Set<String> {
    guard tokens.count >= 2 else { return [] }
    var set = Set<String>()
    for i in 0..<(tokens.count - 1) {
      let a = tokens[i]
      let b = tokens[i + 1]
      if !stopWords.contains(a) || !stopWords.contains(b) {
        set.insert("\(a) \(b)")
      }
    }
    return set
  }

  private static func isNumericToken(_ token: String) -> Bool {
    token.contains(where: \.isNumber)
      && token.allSatisfy { $0.isNumber || $0 == "," || $0 == "." }
  }

  private static func normalizeNumber(_ token: String) -> String {
    let stripped = token.replacingOccurrences(of: ",", with: "")
    if stripped.hasSuffix(".0") || stripped.hasSuffix(".00") {
      return String(stripped.split(separator: ".")[0])
    }
    return stripped
  }

  private static func extractNumbers(_ text: String) -> Set<String> {
    Set(tokenize(text).filter(isNumericToken).map(normalizeNumber))
  }

  private static func hasNegation(_ tokens: [String]) -> Bool {
    tokens.contains { tok in
      negationWords.contains(tok)
        || negationWords.contains(tok.replacingOccurrences(of: "'", with: ""))
    }
  }

  private static func matchedPeriods(in tokens: [String]) -> Set<String> {
    let set = Set(tokens)
    var found = Set<String>()
    for group in periodGroups where !set.isDisjoint(with: group.tokens) {
      found.insert(group.name)
    }
    return found
  }

  private static func matchedUnits(raw: String, tokens: [String]) -> Set<String> {
    let lower = raw.lowercased()
    let set = Set(tokens)
    var found = Set<String>()
    for group in unitGroups {
      if group.symbols.contains(where: { lower.contains($0) }) || !set.isDisjoint(with: group.words) {
        found.insert(group.name)
      }
    }
    return found
  }

  private static func matchedCurrencies(raw: String, tokens: [String]) -> Set<String> {
    let set = Set(tokens)
    var found = Set<String>()
    for cur in currencyMarkers {
      if cur.symbols.contains(where: { raw.contains($0) }) || !set.isDisjoint(with: cur.words) {
        found.insert(cur.name)
      }
    }
    return found
  }
}
