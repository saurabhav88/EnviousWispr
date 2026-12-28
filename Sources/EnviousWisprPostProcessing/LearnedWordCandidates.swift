import EnviousWisprCore
import Foundation

public struct LearnedWord: Sendable, Equatable {
  public let canonical: String
  public let observedMisspellings: [String]

  public init(canonical: String, observedMisspellings: [String]) {
    self.canonical = canonical
    self.observedMisspellings = observedMisspellings
  }
}

public enum LearnedWordCandidates: Sendable {
  // Keep each checker prompt near its one-sentence training shape and within shared KV.
  private static let maxContextCharacters = 400
  private static let contextSideCharacters = 200
  private static let maxBoundaryOverhang = 20
  /// #3518: spellings searched per learned phrase, the phrase as taught first.
  private static let maxVariantsPerAlias = 32
  /// #3518: a learned phrase longer than this is searched only as taught (Judge 1 learns 1 to 4
  /// words per side; this bounds the boundary-pair lookups).
  private static let maxExpandedAliasScalars = 120

  private struct Candidate {
    let range: Range<String.Index>
    let word: String
    var composed: Bool
    /// #5716: a sure accent place, which no model is asked about.
    let accent: Bool
  }

  /// One spelling searched for a learned phrase: the phrase as taught, or (#3518) the phrase
  /// with a learned word inside it written as one of that word's own misspellings.
  /// `retained` holds the unicode-scalar offsets of the learned words left as written: the
  /// only places a spelling the user already has may sit inside a match.
  struct Variant {
    let text: String
    let retained: [Range<Int>]
    let composed: Bool
  }

  /// The questions plus the counts the step logs (#3518).
  package struct Search: Sendable {
    package let questions: [LearnedWordCheckQuestion]
    /// Questions whose spot matched a spelling the expansion built, not a phrase as taught.
    package let composed: Int
    /// Eligible candidates collected but cut by `maxSpots`. Not a count of every spot left
    /// unsearched: per-spelling scanning limits and the 32-spelling cap are not counted.
    package let truncated: Int
    /// #5716: the ids of the sure accent places (`AccentName.isSure`), in neither limit.
    package var accentIDs: Set<Int> = []
  }

  private struct CandidateKey: Hashable {
    let range: Range<String.Index>
    let wordUTF8: Data
  }

  public static func learnedWords(from vocabulary: [CustomWord]) -> [LearnedWord] {
    vocabulary.compactMap { entry in
      guard entry.source != .pack, entry.hasCheckerAliases else { return nil }
      let observed = entry.learnedAt == nil ? entry.learnedAliases : entry.aliases
      return LearnedWord(canonical: entry.canonical, observedMisspellings: observed)
    }
  }

  /// Whether the checker would ever be asked about `spelling` once it is saved as a learned
  /// spelling of `canonical` in `vocabulary` (#5075). Runs the real search over the spelling
  /// alone, with the same learned words and known spellings the step passes, so its answers
  /// follow the #3105 rule: a spelling that is, or contains, one of the user's own words is
  /// settled and never asked about, which makes a Self-Learning save of it a no-op. Also false
  /// (#5620) for a pair of addresses that is not a mishearing: the search never looks for it.
  package static func checkerWouldAsk(
    about spelling: String, for canonical: String, in vocabulary: [CustomWord]
  ) -> Bool {
    let text = spelling.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !text.isEmpty else { return false }
    // Not asked: the clean-up owns this spelling (#5643).
    if isRepairedLostSign(text, of: SavedEmailAddress(canonical)) { return true }
    let learned =
      learnedWords(from: vocabulary)
      + [LearnedWord(canonical: canonical, observedMisspellings: [text])]
    let known = vocabulary.filter { $0.source != .pack }.map(\.canonical) + [canonical]
    // A question on the WHOLE spelling: a shorter learned spelling of the same word inside it
    // ("axons" in "GitHub axons") can be asked while the phrase itself is settled. No question
    // limit: the per-dictation budget is not the settled rule, and many words sharing one
    // spelling must not make it look settled.
    return search(for: text, learned: learned, maxSpots: .max, knownSpellings: known).questions
      .contains { $0.word == canonical && String($0.sentence[$0.range]) == text }
  }

  /// `lucia.verbena.com` for `lucia@verbena.com` (#5643): `lostAtSignAddresses` writes it, because
  /// it checks that the text is not a website.
  private static func isRepairedLostSign(
    _ spelling: String, of address: SavedEmailAddress?
  ) -> Bool {
    address?.isWrittenWithoutSign(spelling) == true
      && InverseTextNormalizer.canReadLostSign(spelling)
  }

  /// One question per place a misspelling the user has actually fixed before appears
  /// again (founder 2026-09-25: known aliases only). No sound-alike search: the checker
  /// cannot hear the audio, so a correctly heard word that merely sounds like a learned
  /// word ("Envious Labs" / "EnviousSales") must never be offered to it.
  public static func questions(
    for text: String, learned: [LearnedWord], maxSpots: Int = 16,
    knownSpellings: [String] = []
  ) -> [LearnedWordCheckQuestion] {
    search(for: text, learned: learned, maxSpots: maxSpots, knownSpellings: knownSpellings)
      .questions
  }

  /// `questions(for:learned:maxSpots:knownSpellings:)` with the counts the step logs.
  ///
  /// #3518 founder rule (2026-10-07): when a learned phrase contains another learned word,
  /// that word's own misspellings count there too. Judge 1 learns from the text on screen,
  /// which this check may already have changed ("Sarab" -> "Saurabh"), so the user's fix
  /// "Saurabh A V" -> "Saurabhav" is saved in a spelling the recogniser never writes; it
  /// writes "Sarab A V". Every spelling built this way is still only a question.
  package static func search(
    for text: String, learned: [LearnedWord], maxSpots: Int = 16,
    knownSpellings: [String] = [], hardSwapRanges: [Range<Int>] = [], accentNames: Bool = false
  ) -> Search {
    guard text.isEmpty == false, learned.isEmpty == false else {
      return Search(questions: [], composed: 0, truncated: 0)
    }
    var candidates = [Candidate]()
    var seen = [CandidateKey: Int]()
    // #3105 founder live test: "EnviousWispr" (already right, from the user's own word)
    // was asked about and swapped for the learned "EnviousSales". Text already spelled
    // exactly as one of the user's words is final: no spot overlapping it is asked.
    let settled = settledRanges(in: text, knownSpellings: knownSpellings)
    // The corrector emits ordered, disjoint UTF-8 ranges for this exact text.
    // Advance through the UTF-8 view once, including on bridged strings.
    var hardSwapEnd = text.utf8.startIndex
    var hardSwapEndOffset = 0
    let hardSwaps = hardSwapRanges.map { span in
      let start = text.utf8.index(hardSwapEnd, offsetBy: span.lowerBound - hardSwapEndOffset)
      hardSwapEnd = text.utf8.index(start, offsetBy: span.count)
      hardSwapEndOffset = span.upperBound
      return start..<hardSwapEnd
    }
    func overlapsHardSwap(_ range: Range<String.Index>) -> Bool {
      var lower = 0
      var upper = hardSwaps.count
      while lower < upper {
        let middle = lower + (upper - lower) / 2
        if hardSwaps[middle].upperBound <= range.lowerBound {
          lower = middle + 1
        } else {
          upper = middle
        }
      }
      return lower < hardSwaps.count && hardSwaps[lower].overlaps(range)
    }

    // One budget for every question the checker is asked (Codex PR-3 review: a
    // common alias repeated through a long dictation must not turn into hundreds
    // of questions). The budget keeps the EARLIEST spots in the text, whichever
    // entry they belong to: each alias contributes at most `maxSpots` matches,
    // enough to cover its share of the first `maxSpots`, and the cut is made
    // after sorting.
    // #3518: a settled spelling inside a longer match is final unless it is a learned word
    // the phrase itself contains, left as written. Text the expansion substituted earns no
    // exemption, and a spelling equal to the whole match or only partly inside it never does.
    // True for a new spot that counts toward the limits (#5716: an accent place does not).
    func add(_ range: Range<String.Index>, word: String, variant: Variant) -> Bool {
      guard !overlapsHardSwap(range) else { return false }
      let retained = retainedRanges(of: variant, matchedAt: range, in: text)
      guard
        settled.allSatisfy({ !$0.overlaps(range) || ($0 != range && retained.contains($0)) })
      else { return false }
      guard text[range].unicodeScalars.elementsEqual(word.unicodeScalars) == false else {
        return false
      }
      let key = CandidateKey(range: range, wordUTF8: Data(word.utf8))
      if let existing = seen[key] {
        // The same spot reached as taught and as built counts as taught, whichever came
        // first (second-pass review: the count followed alias order).
        if variant.composed == false { candidates[existing].composed = false }
        return false
      }
      seen[key] = candidates.count
      let accent = accentNames && AccentName.isSure(heard: String(text[range]), saved: word)
      candidates.append(
        Candidate(range: range, word: word, composed: variant.composed, accent: accent))
      return !accent
    }

    let misspellings = misspellingsByWord(learned)
    for entry in learned {
      // #3953: a learned name is also found before a possessive ("Quentin's"); the span stays
      // on the name, so the ending is kept. Not for a word whose own spelling ends in 's
      // ("Nando's" taught for "Nano"): that would write "Nando's's".
      let possessiveAllowed = EditAlignment.possessiveStem(entry.canonical) == nil
      let address = SavedEmailAddress(entry.canonical)
      for observed in entry.observedMisspellings
      where !observed.isEmpty && !isRepairedLostSign(observed, of: address) {
        // #5620: an old address is also found in its other written forms ("@", " at "), and
        // is not searched when it reads as a different receiver rather than a mishearing.
        var spellings = [observed]
        // Also one that lost its sign and that the clean-up cannot read.
        var isOldAddress = address?.isWrittenWithoutSign(observed) == true
        if let address, let heard = SavedEmailAddress(observed) {
          let isMishearing = heard.looksLikeMishearing(of: address)
          // #5632: the engine writes a full name as separate words, never as the fixed address.
          // The fix can also keep only the initial of the first name.
          for match in reMatches(heard.spacedPattern, text).prefix(maxSpots) {
            guard let range = Range(match.result.range, in: text),
              !continuesAddress(around: range, in: text),
              isMishearing
                || heard.withInitial(asSaid: match.whole)?.looksLikeMishearing(of: address) == true
            else { continue }
            _ = add(
              range, word: entry.canonical,
              variant: Variant(text: match.whole, retained: [], composed: false))
          }
          guard isMishearing else { continue }
          spellings = heard.writtenForms
          isOldAddress = true
        }
        for variant in spellings.flatMap({
          variants(of: $0, owner: entry.canonical, misspellings: misspellings)
        }) {
          var searchStart = text.startIndex
          var added = 0
          while added < maxSpots, searchStart < text.endIndex,
            let range = text.range(
              of: variant.text, options: .caseInsensitive, range: searchStart..<text.endIndex)
          {
            let matched = text[range]
            let sameLettersIgnoringCase = matched.lowercased().unicodeScalars.elementsEqual(
              variant.text.lowercased().unicodeScalars)
            if sameLettersIgnoringCase
              && isWholeWord(range, in: text, allowPossessive: possessiveAllowed),
              !(isOldAddress && continuesAddress(around: range, in: text)),
              add(range, word: entry.canonical, variant: variant)
            {
              added += 1
            }
            searchStart = text.unicodeScalars.index(after: range.lowerBound)
          }
        }
      }
    }

    // #3518: at one start, words are ranked by the span that survives the applier: one word's
    // shorter span wins over its longer one (#3105), so a word is ranked by its SHORTEST span
    // here, longest such span first ("Sarab A V" -> "Saurabhav" before "Sarab" -> "Saurabh").
    // Within one word the shorter span comes first. A discarded longer alias therefore never
    // crowds out a containing fix at the budget (Codex diff reviews r4 and r5). One key per
    // candidate, so the order is total.
    struct StartWord: Hashable {
      let start: String.Index
      let word: String
    }
    var survivingEnd = [StartWord: String.Index]()
    for candidate in candidates {
      let key = StartWord(start: candidate.range.lowerBound, word: candidate.word)
      survivingEnd[key] = min(
        survivingEnd[key] ?? candidate.range.upperBound, candidate.range.upperBound)
    }
    candidates.sort {
      if $0.range.lowerBound != $1.range.lowerBound {
        return $0.range.lowerBound < $1.range.lowerBound
      }
      let left = survivingEnd[StartWord(start: $0.range.lowerBound, word: $0.word)]!
      let right = survivingEnd[StartWord(start: $1.range.lowerBound, word: $1.word)]!
      if left != right { return left > right }
      if $0.word != $1.word { return $0.word < $1.word }
      return $0.range.upperBound < $1.range.upperBound
    }
    var asked = 0
    let kept = candidates.filter { candidate in
      if candidate.accent { return true }
      asked += 1
      return asked <= maxSpots
    }
    return Search(
      questions: kept.enumerated().map { id, candidate in
        LearnedWordCheckQuestion(
          id: id, sentence: text, range: candidate.range,
          contextRange: contextRange(in: text, around: candidate.range), word: candidate.word)
      },
      composed: kept.filter(\.composed).count,
      truncated: candidates.count - kept.count,
      accentIDs: Set(kept.enumerated().filter(\.element.accent).map(\.offset)))
  }

  /// Every learned word's misspellings by lowercased canonical. Entries spelled alike are
  /// merged, and each list is deduplicated and sorted by UTF-8 bytes, so the spellings built
  /// from them do not depend on vocabulary order.
  private static func misspellingsByWord(_ learned: [LearnedWord]) -> [String: [String]] {
    var merged = [String: Set<String>]()
    for entry in learned {
      merged[entry.canonical.lowercased(), default: []].formUnion(
        entry.observedMisspellings.filter { $0.isEmpty == false })
    }
    return merged.mapValues { $0.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) } }
  }

  /// The spellings searched for one learned phrase, the phrase as taught first, at most
  /// `maxVariantsPerAlias` of them. A phrase is expanded only where ANOTHER learned word sits
  /// strictly inside it as a whole word, found in the phrase as taught ("Saurabh/team" counts:
  /// no space is needed). A phrase is not expanded through the word it is taught for
  /// ("Saurabh A V" -> "Saurabh"): two fixes to one word keep the shorter span (#3105), so that
  /// question could never win, and the winner would follow the question budget.
  /// Overlapping learned words ("Envious" and "Envious Labs") are alternatives: one
  /// spelling never replaces both.
  static func variants(
    of alias: String, owner: String, misspellings: [String: [String]]
  ) -> [Variant] {
    struct Occurrence {
      let range: Range<Int>
      let key: String
    }
    let scalars = Array(alias.unicodeScalars)
    // Every stretch of the phrase that starts and ends on a word boundary, by the same rule
    // the matcher and the settled check use (`isWholeWord`), looked up as a learned word: one
    // dictionary lookup per stretch, so a large vocabulary costs no more here, and every
    // learned word the matcher would see inside the phrase is found ("Saurabh" in
    // "Saurabh/team", both "C" and "C++" in "C++ A V"). Overlaps are kept; variant
    // building never replaces two overlapping words at once. A learned phrase is 1 to 4
    // words (Judge 1), so the stretches are few; a long one is not expanded.
    guard scalars.count <= maxExpandedAliasScalars else {
      return [Variant(text: alias, retained: [], composed: false)]
    }
    let ownerKey = owner.lowercased()
    let starts = scalars.indices.filter {
      scalars[$0].properties.isWhitespace == false
        && ($0 == 0 || isWordScalar(scalars[$0 - 1]) == false)
    }
    let ends = (1...scalars.count).filter { end in
      scalars[end - 1].properties.isWhitespace == false
        && (end == scalars.count || isWordScalar(scalars[end]) == false
          || isSentencePeriod(in: alias, at: alias.unicodeScalars.index(
            alias.unicodeScalars.startIndex, offsetBy: end))
          || endsBeforePossessive(
            in: alias, at: alias.unicodeScalars.index(alias.unicodeScalars.startIndex, offsetBy: end)))
    }
    // Only a word INSIDE the phrase: a phrase that is itself another learned word (#3105's
    // "Envious Labs" taught as a misspelling of "EnviousSales") is never rebuilt from that
    // word's misspellings.
    var occurrences = [Occurrence]()
    for start in starts {
      for end in ends where end > start && (start > 0 || end < scalars.count) {
        let key = String(String.UnicodeScalarView(scalars[start..<end])).lowercased()
        if key != ownerKey, misspellings[key] != nil {
          occurrences.append(Occurrence(range: start..<end, key: key))
        }
      }
    }
    guard occurrences.isEmpty == false else {
      return [Variant(text: alias, retained: [], composed: false)]
    }
    occurrences.sort {
      if $0.range.lowerBound != $1.range.lowerBound {
        return $0.range.lowerBound < $1.range.lowerBound
      }
      if $0.range.count != $1.range.count { return $0.range.count > $1.range.count }
      return $0.key < $1.key
    }

    func build(_ replaced: [(occurrence: Int, with: String)]) -> Variant {
      var text = String.UnicodeScalarView()
      var retained = [Range<Int>]()
      var cursor = 0
      let replacedRanges = replaced.map { occurrences[$0.occurrence].range }
      for occurrence in occurrences
      where replacedRanges.contains(where: { $0.overlaps(occurrence.range) }) == false {
        // A kept learned word: its place in the built spelling, after earlier replacements.
        let shift = replaced.reduce(0) { total, item in
          let range = occurrences[item.occurrence].range
          guard range.upperBound <= occurrence.range.lowerBound else { return total }
          return total + item.with.unicodeScalars.count - range.count
        }
        retained.append(
          (occurrence.range.lowerBound + shift)..<(occurrence.range.upperBound + shift))
      }
      for item in replaced.sorted(by: {
        occurrences[$0.occurrence].range.lowerBound < occurrences[$1.occurrence].range.lowerBound
      }) {
        let range = occurrences[item.occurrence].range
        text.append(contentsOf: scalars[cursor..<range.lowerBound])
        text.append(contentsOf: item.with.unicodeScalars)
        cursor = range.upperBound
      }
      text.append(contentsOf: scalars[cursor...])
      return Variant(text: String(text), retained: retained, composed: replaced.isEmpty == false)
    }

    // The cap counts spellings built, including one spelling reached two ways (each keeps its
    // own exemptions), so a phrase of many overlapping learned words stays bounded (Codex
    // diff review r1: "ha ha" learned from "ha", in a phrase of 28 "ha", took 2.85 s).
    var result = [Variant]()
    func visit(_ index: Int, _ replaced: [(occurrence: Int, with: String)]) {
      guard result.count < maxVariantsPerAlias else { return }
      guard index < occurrences.count else {
        result.append(build(replaced))
        return
      }
      visit(index + 1, replaced)
      let occurrence = occurrences[index]
      guard
        replaced.contains(where: { occurrences[$0.occurrence].range.overlaps(occurrence.range) })
          == false
      else { return }
      for spelling in misspellings[occurrence.key] ?? [] {
        visit(index + 1, replaced + [(index, spelling)])
      }
    }
    visit(0, [])
    return result
  }

  /// The text ranges of a variant's kept learned words in one match, or none when the match
  /// is not scalar-for-scalar the variant (a case mapping that changes length).
  private static func retainedRanges(
    of variant: Variant, matchedAt range: Range<String.Index>, in text: String
  ) -> [Range<String.Index>] {
    guard variant.retained.isEmpty == false else { return [] }
    let scalars = text.unicodeScalars
    guard
      scalars.distance(from: range.lowerBound, to: range.upperBound)
        == variant.text.unicodeScalars.count
    else { return [] }
    return variant.retained.map {
      scalars.index(range.lowerBound, offsetBy: $0.lowerBound)
        ..< scalars.index(range.lowerBound, offsetBy: $0.upperBound)
    }
  }

  /// Whether an address found at `range` is only a part of a longer one, so someone else's: its
  /// name began earlier ("Bob John Smith at gmail.com") or its website goes on ("gmail dot com dot
  /// br") (#5632).
  private static func continuesAddress(around range: Range<String.Index>, in text: String) -> Bool {
    let atWord = text[range].lowercased().split(separator: " ").first {
      InverseTextNormalizer.addressWordPairs[String($0)] != nil
    }
    if continuesMailbox(before: range.lowerBound, atWord: String(atWord ?? "at"), in: text) {
      return true
    }
    // A web link: "https://juanperes.gmail.com".
    if text[..<range.lowerBound].last == "/" || text[range.upperBound...].first == "/" {
      return true
    }
    // Where the engine wrote the "@" itself, the mailbox is whole. "Will John Smith at gmail.com
    // reply?" opens with a verb.
    let start = NSRange(range, in: text).location
    if !text[range].contains("@"),
      let given = InverseTextNormalizer.givenName(text as NSString, before: start),
      InverseTextNormalizer.firstNames.contains(given.text.lowercased()),
      !(given.opensSentence && InverseTextNormalizer.nameVerbs.contains(given.text.lowercased()))
    {
      return true
    }
    // A website ending, not any word: "at gmail.com point your cursor there".
    return firstMatch(
      #"^\s+"# + InverseTextNormalizer.neutralAddressDotAlt + #"\s+(?:"#
        + InverseTextNormalizer.neutralDottedTLDAlt + #")(?![\p{L}\p{M}\p{N}])"#,
      String(text[range.upperBound...].prefix(48))) != nil
  }

  /// #5620: whether an address found at `index` is only the end of a longer mailbox, so
  /// someone else's: "john_hello@…", "john+hello@…", or the separator said as a word
  /// ("john dot hello at …"), in the language of `atWord`.
  private static func continuesMailbox(
    before index: String.Index, atWord: String, in text: String
  ) -> Bool {
    let head = text[..<index]
    guard let last = head.last else { return false }
    if last == "_" || last == "+" { return true }
    guard last.isWhitespace else { return false }
    let word = String(
      head.reversed().drop(while: \.isWhitespace).prefix { !$0.isWhitespace }.reversed()
    ).lowercased()
    // Not "plus": said aloud it is as often "and also" ("send it to Lena plus hello at …").
    return ["dot", "underscore", "hyphen", "dash"].contains(word)
      || InverseTextNormalizer.isPairedAddressWording(atWord, word)
  }

  /// Whole word in `text`: nothing word-like right before or after, or a sentence-ending
  /// period after. With `allowPossessive` (#3953), also a word followed by a possessive
  /// ending ("Quentin" in "Quentin's team"); the ending stays outside the range.
  private static func isWholeWord(
    _ range: Range<String.Index>, in text: String, allowPossessive: Bool
  ) -> Bool {
    let startsAtBoundary =
      range.lowerBound == text.startIndex
      || isWordScalar(
        text.unicodeScalars[text.unicodeScalars.index(before: range.lowerBound)]) == false
    let endsAtBoundary =
      range.upperBound == text.endIndex
      || isWordScalar(text.unicodeScalars[range.upperBound]) == false
      || Self.isSentencePeriod(in: text, at: range.upperBound)
      || (allowPossessive && endsBeforePossessive(in: text, at: range.upperBound))
    return startsAtBoundary && endsAtBoundary
  }

  /// #3953: at `index` a complete "'s"/"’s" (either case of s) follows, then the end, a
  /// non-word character or a sentence-ending period. True for "Quentin|'s team", false for
  /// "Quentin|'d" and "Quentin|'sx".
  static func endsBeforePossessive(in text: String, at index: String.Index) -> Bool {
    let scalars = text.unicodeScalars
    guard index < scalars.endIndex, scalars[index] == "'" || scalars[index] == "\u{2019}" else {
      return false
    }
    let s = scalars.index(after: index)
    guard s < scalars.endIndex, scalars[s] == "s" || scalars[s] == "S" else { return false }
    let after = scalars.index(after: s)
    return after == scalars.endIndex || isWordScalar(scalars[after]) == false
      || isSentencePeriod(in: text, at: after)
  }

  /// Every whole-word, exact-case occurrence in `text` of a spelling the user already has.
  static func settledRanges(in text: String, knownSpellings: [String]) -> [Range<String.Index>] {
    var ranges = [Range<String.Index>]()
    for spelling in Set(knownSpellings) where spelling.isEmpty == false {
      var searchStart = text.startIndex
      while searchStart < text.endIndex,
        let range = text.range(of: spelling, options: .literal, range: searchStart..<text.endIndex)
      {
        // A saved word before a possessive is still the user's word ("EnviousWispr's").
        if isWholeWord(range, in: text, allowPossessive: true) { ranges.append(range) }
        searchStart = text.unicodeScalars.index(after: range.lowerBound)
      }
    }
    return ranges
  }

  /// A letter or digit in any script, an apostrophe, a period or a hyphen: the
  /// characters that continue a word for boundary checks (`U.S.`, `co-op`, `don't`).
  static func isWordScalar(_ scalar: Unicode.Scalar) -> Bool {
    CharacterSet.alphanumerics.contains(scalar)
      || scalar.value == 39 || scalar.value == 0x2019 || scalar.value == 46 || scalar.value == 45
  }

  /// The whole sentence around `spot`, without the space around it.
  package static func sentenceRange(
    in text: String, around spot: Range<String.Index>
  ) -> Range<String.Index> {
    let scalars = text.unicodeScalars
    var lower = text.startIndex
    var cursor = text.startIndex
    while cursor < spot.lowerBound {
      if isSentenceEnd(in: text, at: cursor) {
        lower = scalars.index(after: cursor)
      }
      cursor = scalars.index(after: cursor)
    }

    var upper = text.endIndex
    cursor = spot.upperBound
    while cursor < text.endIndex {
      if isSentenceEnd(in: text, at: cursor) {
        upper =
          scalars[cursor] == "\n" || scalars[cursor] == "\r"
          ? cursor : scalars.index(after: cursor)
        break
      }
      cursor = scalars.index(after: cursor)
    }
    while lower < spot.lowerBound && scalars[lower].properties.isWhitespace {
      lower = scalars.index(after: lower)
    }
    while upper > spot.upperBound {
      let previous = scalars.index(before: upper)
      guard scalars[previous].properties.isWhitespace else { break }
      upper = previous
    }
    return lower..<upper
  }

  /// The sentence around `spot`, cut to a window that every word check can read.
  package static func contextRange(
    in text: String, around spot: Range<String.Index>
  ) -> Range<String.Index> {
    let scalars = text.unicodeScalars
    let sentence = sentenceRange(in: text, around: spot)
    var (lower, upper) = (sentence.lowerBound, sentence.upperBound)
    guard text[sentence].count > maxContextCharacters else { return sentence }
    let available = max(0, maxContextCharacters - text[spot].count)
    let leftCount = min(contextSideCharacters, available / 2)
    let rightCount = min(contextSideCharacters, available - leftCount)
    lower =
      text.index(spot.lowerBound, offsetBy: -leftCount, limitedBy: sentence.lowerBound)
      ?? sentence.lowerBound
    upper =
      text.index(spot.upperBound, offsetBy: rightCount, limitedBy: sentence.upperBound)
      ?? sentence.upperBound
    let unsnapped = lower..<upper
    // Include whole edge words when a 200-character cut lands inside them.
    while lower > sentence.lowerBound, lower < spot.lowerBound,
      isWordScalar(scalars[lower]),
      isWordScalar(scalars[scalars.index(before: lower)])
    {
      lower = text.index(before: lower)
    }
    while upper < sentence.upperBound, upper > spot.upperBound,
      isWordScalar(scalars[upper]),
      isWordScalar(scalars[scalars.index(before: upper)])
    {
      upper = text.index(after: upper)
    }
    // A single overlong token has no nearby word boundary; keep the bounded
    // window rather than sending the full run-on take to the shared KV.
    if text[lower..<upper].count > maxContextCharacters + maxBoundaryOverhang {
      return unsnapped
    }
    return lower..<upper
  }

  private static func isSentenceEnd(in text: String, at index: String.Index) -> Bool {
    let scalars = text.unicodeScalars
    let scalar = scalars[index]
    if scalar == "\n" || scalar == "\r" { return true }
    if scalar == "." { return isSentencePeriod(in: text, at: index) }
    guard scalar == "!" || scalar == "?" || scalar == "…" else { return false }
    let next = scalars.index(after: index)
    return next == scalars.endIndex || scalars[next].properties.isWhitespace
  }

  /// A period that ends a sentence ("... my coffee mug."), not one inside a dotted
  /// term ("mug.io"): followed by the end of the text or by whitespace.
  static func isSentencePeriod(in text: String, at index: String.Index) -> Bool {
    let scalars = text.unicodeScalars
    guard index < scalars.endIndex, scalars[index] == "." else { return false }
    // The last period of an initialism ("U.S. Army") ends no sentence: an uppercase
    // letter right after another period.
    if index > scalars.startIndex {
      let letter = scalars.index(before: index)
      if letter > scalars.startIndex,
        CharacterSet.uppercaseLetters.contains(scalars[letter]),
        scalars[scalars.index(before: letter)] == "."
      {
        return false
      }
    }
    let next = scalars.index(after: index)
    return next == scalars.endIndex || scalars[next].properties.isWhitespace
  }
}
