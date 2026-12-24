import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation

/// The file names of one dictation, as the window writes them (#5556 part 3).
///
/// Made once, from the finished text and before the seam rules, and then written into each payload
/// those rules produce. So the rules run once and decide the same with or without it.
struct ScreenNameEdits: Sendable {
  /// The text without its first letter and its end mark: the part the seam rules never change. A code
  /// mark that goes with the last name still counts.
  private let core: String
  /// Places in `core`, in characters. -1 is the letter before it.
  private let places: [(range: Range<Int>, shown: String)]
  /// The next dictation must not take the last word from the text box into its own text.
  let changesLastWord: Bool

  /// How many places of the text change.
  var count: Int { places.count }

  /// `payload` with the spellings of the window, or nil when it does not hold the text as it was.
  func text(in payload: String) -> String? {
    text(in: payload, from: core.startIndex)
      // The seam rules take away a first word that the field already ends with.
      ?? core.firstIndex(where: \.isWhitespace)
      .flatMap { space in core[space...].firstIndex { !$0.isWhitespace } }
      .flatMap { text(in: payload, from: core.index(after: $0)) }
  }

  private func text(in payload: String, from start: String.Index) -> String? {
    let skipped = core.distance(from: core.startIndex, to: start)
    // The letter before `start` still counts: only its case can differ.
    let kept = places.filter { $0.range.lowerBound >= skipped - 1 }
    guard let last = kept.last, last.range.upperBound <= core.count,
      // From the end: a payload may begin with a word that is already in the field.
      let found = payload.range(of: core[start...], options: [.backwards, .literal])
    else { return nil }
    let offset = payload.distance(from: payload.startIndex, to: found.lowerBound) - skipped
    guard offset + skipped > 0 else { return nil }
    var letters = Array(payload)
    for place in kept.reversed() {
      letters.replaceSubrange(
        offset + place.range.lowerBound..<offset + place.range.upperBound, with: place.shown)
    }
    return String(letters)
  }

  // MARK: - Making them

  /// Nil when `rules` are not done by `deadline`: the paste never waits longer.
  static func make(
    for text: String, within deadline: Duration,
    rules: @escaping @Sendable () -> [(range: Range<String.Index>, shown: String)]
  ) async -> ScreenNameEdits? {
    await BoundedWordCheck.first(within: deadline, orLate: nil) {
      ScreenNameEdits(said: text, edits: rules())
    }
  }

  init(said: String, edits: [(range: Range<String.Index>, shown: String)]) {
    let end = said.lastIndex(where: \.isLetterOrNumber).map(said.index(after:)) ?? said.startIndex
    let last = edits.last?.range.upperBound ?? end
    core = String(said[..<max(end, last)].dropFirst())
    changesLastWord = last >= end && !edits.isEmpty
    places = edits.map { edit in
      let start = said.distance(from: said.startIndex, to: edit.range.lowerBound) - 1
      let length = said.distance(from: edit.range.lowerBound, to: edit.range.upperBound)
      return (start..<start + length, edit.shown)
    }
  }
}

extension Character {
  fileprivate var isLetterOrNumber: Bool { isLetter || isNumber }
}
