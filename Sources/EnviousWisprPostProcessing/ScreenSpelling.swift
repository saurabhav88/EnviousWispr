import EnviousWisprCore
import Foundation

/// Spells the names in the finished text the way the window shows them (#5556). It runs after AI polish, so
/// no word of the screen reaches a polish engine.
///
/// Three steps, the surest first: the greeted receiver, the sure changes of `ScreenNames`, then one yes/no
/// question to the word check for each place that sounds a little like a visible name. Without a checker, or
/// with a late or missing answer, the first two steps stand alone. At the end, a word beside the right half
/// of a visible full name becomes the other half when it sounds like it.
package struct ScreenSpelling: Sendable {
  /// One change, in the text that was given to `draft`.
  package struct Edit: Sendable, Equatable {
    package let range: Range<String.Index>
    package let heard: String
    package let shown: String
  }

  package struct Draft: Sendable {
    /// The text after the first two steps. The questions point into it.
    package var text: String { applied.text }
    package let questions: [LearnedWordCheckQuestion]
    /// For each question, how sure the word check must be.
    let sureEnough: [Double]
    let applied: Applied
    let saved: ScreenNames.Saved
  }

  /// A text with edits in it.
  struct Applied: Sendable {
    /// The text that was given.
    let given: String
    let text: String
    /// The places that are decided, from left to right.
    let places: [Place]

    /// The edit that writes `shown` at a place of `text`. It holds no decided place, so its letters are the
    /// same in the given text, and it stands as far behind the last decided place.
    func edit(_ range: Range<String.Index>, to shown: String) -> Edit {
      let last = places.last { $0.drafted.upperBound <= range.lowerBound }
      let (from, to) =
        last.map { ($0.drafted.upperBound, $0.given.upperBound) }
        ?? (text.startIndex, given.startIndex)
      let lower = given.utf8.index(
        to, offsetBy: text.utf8.distance(from: from, to: range.lowerBound))
      let length = text.utf8.distance(from: range.lowerBound, to: range.upperBound)
      return Edit(
        range: lower..<given.utf8.index(lower, offsetBy: length), heard: String(text[range]),
        shown: shown)
    }
  }

  /// A place that no question and no later step touches. Without an edit it stays as it was given.
  struct Place: Sendable {
    let given: Range<String.Index>
    let drafted: Range<String.Index>
    let edit: Edit?
  }

  private let names: ScreenNames
  private let receiver: ScreenReceiver

  package init(items: [ScreenItem], codingApp: Bool, words: ScreenNames.WordKnowledge) {
    receiver = ScreenReceiver(items: items, words: words)
    names = ScreenNames(
      texts: items.map(\.text), codingApp: codingApp, words: words, receivers: receiver.names,
      isMail: receiver.isMail)
  }

  /// True when nothing in the window can change a text or raise a question.
  package var isEmpty: Bool { names.isEmpty && receiver.isEmpty }

  /// - Parameter protected: places that somebody else already changes (file names). No edit and no question
  ///   touches them.
  package func draft(
    _ text: String, saved: [String], protected: [Range<String.Index>] = []
  ) -> Draft {
    let saved = ScreenNames.Saved(saved)
    let titles = ScreenNames.pieces(text).filter { ScreenNames.isTitle($0.text) }.map(\.core)
    var kept = protected + saved.places(in: text) + titles
    var edits: [Edit] = []
    if let greeted = receiver.greeted(in: text),
      !kept.contains(where: { $0.overlaps(greeted.range) })
    {
      let heard = String(text[greeted.range])
      if heard == greeted.shown {
        kept.append(greeted.range)
      } else {
        edits.append(Edit(range: greeted.range, heard: heard, shown: greeted.shown))
      }
    }
    edits += names.changes(
      in: text, saved: saved, kept: kept + edits.map(\.range),
      onlySameSound: receiver.onlyWhenGreeted
    ).map { Edit(range: $0.range, heard: String(text[$0.range]), shown: $0.shown) }
    let applied = Self.apply(edits, to: text, kept: kept)
    let drafted = applied.text
    let alike = names.alike(in: drafted, saved: saved, kept: applied.places.map(\.drafted))
    return Draft(
      questions: alike.enumerated().map { id, like in
        LearnedWordCheckQuestion(
          id: id, sentence: drafted, range: like.range,
          contextRange: Self.sentence(in: drafted, around: like.range),
          word: like.shown)
      }, sureEnough: alike.map(\.sureEnough), applied: applied, saved: saved)
  }

  /// The sentence around a place. The greeting of a mail stands on a line of its own, but its comma does not
  /// end the sentence, and the word check is much less sure about "Hi Miss Zek Shaw," alone.
  private static func sentence(
    in text: String, around spot: Range<String.Index>
  ) -> Range<String.Index> {
    let line = LearnedWordCandidates.contextRange(in: text, around: spot)
    let rest = text[line.upperBound...]
    guard text[line].last == ",", rest.prefix(while: \.isWhitespace).contains(where: \.isNewline),
      let next = rest.firstIndex(where: { !$0.isWhitespace })
    else { return line }
    let following = LearnedWordCandidates.contextRange(in: text, around: next..<next)
    return line.lowerBound..<following.upperBound
  }

  /// The text with the edits, and where the edits and the kept places stand in it.
  private static func apply(
    _ edits: [Edit], to text: String, kept: [Range<String.Index>]
  ) -> Applied {
    var out = ""
    var end = text.startIndex
    var places: [(given: Range<String.Index>, drafted: Range<Int>, edit: Edit?)] = []
    let all = edits.map { ($0.range, Optional($0)) } + kept.map { ($0, nil) }
    for (range, edit) in all.sorted(by: { $0.0.lowerBound < $1.0.lowerBound }) {
      // Two protected places may overlap.
      guard range.upperBound > end else { continue }
      let given = max(range.lowerBound, end)..<range.upperBound
      out += text[end..<given.lowerBound]
      let start = out.utf8.count
      out += edit?.shown ?? String(text[given])
      places.append((given, start..<out.utf8.count, edit))
      end = given.upperBound
    }
    out += text[end...]
    func index(_ offset: Int) -> String.Index { out.utf8.index(out.startIndex, offsetBy: offset) }
    return Applied(
      given: text, text: out,
      places: places.map {
        Place(
          given: $0.given,
          drafted: index($0.drafted.lowerBound)..<index($0.drafted.upperBound), edit: $0.edit)
      }
    )
  }

  /// Two answers for the same words, with names that sound the same: "Shawn" beside Sean and Shaun.
  private static func nobodyKnows(
    _ one: LearnedWordCheckQuestion, _ other: LearnedWordCheckQuestion
  ) -> Bool {
    one.range.overlaps(other.range)
      && ScreenNameSound.plain(one.word) != ScreenNameSound.plain(other.word)
      && ScreenNameSound.similarity(one.word, other.word) >= 1
  }

  /// The changes from left to right, never overlapping. Without decisions: the sure ones only.
  package func finish(_ draft: Draft, _ decisions: [LearnedWordCheckDecision]) -> [Edit] {
    var edits = draft.applied.places.compactMap(\.edit)
    var taken = draft.applied.places.map(\.drafted)
    func change(_ range: Range<String.Index>, to shown: String) {
      guard !taken.contains(where: { $0.overlaps(range) }) else { return }
      taken.append(range)
      edits.append(draft.applied.edit(range, to: shown))
    }
    // The surest answer wins where two questions share a word.
    let scores = Dictionary(
      decisions.map { ($0.questionID, $0.score) }, uniquingKeysWith: { first, _ in first })
    let answers = draft.questions.compactMap { question -> (LearnedWordCheckQuestion, Double)? in
      guard let score = scores[question.id] ?? nil, score >= draft.sureEnough[question.id] else {
        return nil
      }
      return (question, score)
    }
    for (question, _) in answers.sorted(by: { $0.1 > $1.1 })
    where !answers.contains(where: { Self.nobodyKnows(question, $0.0) }) {
      let heard = ScreenNameSound.plain(String(draft.text[question.range]))
      if draft.saved.sounds(like: heard, insteadOf: question.word) {
        // The surest yes is for another name than the saved one that was said: no weaker yes wins.
        taken.append(question.range)
      } else {
        change(question.range, to: question.word)
      }
    }
    // The same misspelling again in this text is the same person.
    let spellings = Dictionary(grouping: edits, by: \.heard)
      .compactMapValues { same in
        same.allSatisfy { $0.shown == same[0].shown } ? same[0].shown : nil
      }
      .filter { !names.isOrdinary($0.key) }
    let tokens = spellings.isEmpty ? [] : ScreenNames.pieces(draft.text)
    for start in tokens.indices {
      for count in 1...3 where start + count <= tokens.count {
        let range = ScreenNames.span(tokens[start..<(start + count)], in: draft.text)
        if let shown = spellings[String(draft.text[range])] { change(range, to: shown) }
      }
    }
    // Last, because a step before may have written the half that tells the other one.
    let final = Self.apply(
      edits, to: draft.applied.given,
      kept: draft.applied.places.filter { $0.edit == nil }.map(\.given))
    edits += names.otherHalves(
      in: final.text, saved: draft.saved, kept: final.places.map(\.drafted)
    ).map { final.edit($0.range, to: $0.shown) }
    return edits.sorted { $0.range.lowerBound < $1.range.lowerBound }
  }
}
