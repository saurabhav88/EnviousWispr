import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation

/// The file names and the other names of one dictation, as the window writes them (#5556 part 3).
///
/// Made once, from the finished text and before the seam rules, and then written into each payload
/// those rules produce. So the rules run once and decide the same with or without it.
struct ScreenNameEdits: Sendable {
  typealias Edit = (range: Range<String.Index>, shown: String)

  /// What became of the questions. The raw value is the `screen_name_check` telemetry value.
  enum Check: String {
    /// There was no question.
    case none
    case answered
    case late
    case unavailable
  }

  /// The text without its first letter and its end mark: the part the seam rules never change. A code
  /// mark that goes with the last name still counts.
  private let core: String
  /// Places in `core`, in characters. -1 is the letter before it.
  private let places: [(range: Range<Int>, shown: String)]
  /// The next dictation must not take the last word from the text box into its own text.
  let changesLastWord: Bool

  /// How many places take a file name, and how many another name. Nil when the window showed none of
  /// that kind.
  private(set) var count: Int?
  private(set) var nameCount: Int?
  private(set) var questionCount = 0
  private(set) var check = Check.none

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

  /// The paste never waits longer than `limit`, whichever step is stuck. What is sure by then stays:
  /// without the names the file names, without the answers the sure names. Nil when the file rules
  /// themselves are not done.
  ///
  /// - Parameters:
  ///   - spelling: the names in the window, or nil when it showed none.
  ///   - saved: the words the user added. A name on screen never replaces one.
  ///   - checker: answers the questions about names that only sound alike. Nil: no such name changes.
  ///   - timer: runs out for a step that is stuck. Only a test gives another one.
  ///   - fileRules: finds the file names, or nil when the window showed none.
  static func make(
    for text: String, within limit: Duration, spelling: ScreenSpelling? = nil,
    saved: [String] = [], checker: (any LearnedWordChecking)? = nil,
    timer: @escaping BoundedWordCheck.Timer = BoundedWordCheck.realTime,
    fileRules: (@Sendable () -> [Edit])?
  ) async -> ScreenNameEdits? {
    let clock = ContinuousClock()
    let deadline = clock.now + limit
    var files: [Edit] = []
    if let fileRules {
      guard
        let found = await BoundedWordCheck.first(
          within: limit, orLate: nil, timer: timer, { fileRules() })
      else { return nil }
      files = found
    }
    var names: [Edit] = []
    var questionCount = 0
    var check = Check.none
    if let spelling {
      let places = files.map(\.range)
      let draft = await BoundedWordCheck.first(
        within: deadline - clock.now, orLate: nil, timer: timer
      ) {
        spelling.draft(text, saved: saved, protected: places)
      }
      if let draft {
        let answers = await Self.answers(
          to: draft.questions, from: checker, within: deadline - clock.now, timer: timer)
        names = spelling.finish(draft, answers.decisions).map { ($0.range, $0.shown) }
        questionCount = draft.questions.count
        check = answers.check
      } else {
        check = .late
      }
    }
    var edits = ScreenNameEdits(
      said: text, edits: (files + names).sorted { $0.range.lowerBound < $1.range.lowerBound })
    edits.count = fileRules.map { _ in files.count }
    edits.nameCount = spelling.map { _ in names.count }
    edits.questionCount = questionCount
    edits.check = check
    return edits
  }

  /// No decision counts unless every question has exactly one: a checker that mixes up its answers
  /// would put a name in the wrong place.
  private static func answers(
    to questions: [LearnedWordCheckQuestion], from checker: (any LearnedWordChecking)?,
    within limit: Duration, timer: @escaping BoundedWordCheck.Timer
  ) async -> (decisions: [LearnedWordCheckDecision], check: Check) {
    guard !questions.isEmpty else { return ([], .none) }
    guard let checker else { return ([], .unavailable) }
    switch await BoundedWordCheck.decide(checker, questions, within: limit, timer: timer) {
    case .decided(let decisions):
      let isComplete = decisions.map(\.questionID).sorted() == questions.map(\.id).sorted()
      return isComplete ? (decisions, .answered) : ([], .unavailable)
    case .late, .cancelled: return ([], .late)
    case .failed: return ([], .unavailable)
    }
  }

  init(said: String, edits: [Edit]) {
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
