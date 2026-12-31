import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation

/// The file names, the code names and the other names of one dictation, as the window writes them
/// (#5556 part 3).
///
/// Made once, from the finished text and before the seam rules, and then written into each payload
/// those rules produce. So the rules run once and decide the same with or without it.
struct ScreenNameEdits: Sendable {
  typealias Edit = (range: Range<String.Index>, shown: String)

  /// What became of the questions. The raw value is the `screen_name_check` and
  /// `screen_code_name_check` telemetry value.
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
  private let places: [Place]
  /// One change in `core`. Only a change of the names step has a pair to learn (#5556): a file name
  /// or a code name is never saved.
  private typealias Place = (range: Range<Int>, shown: String, pair: ScreenPair?)
  /// The next dictation must not take the last word from the text box into its own text.
  let changesLastWord: Bool

  /// How many places take a file name, a code name and another name. Nil when the window showed none of
  /// that kind.
  private(set) var count: Int?
  private(set) var codeCount: Int?
  private(set) var codeQuestionCount = 0
  private(set) var codeCheck = Check.none
  private(set) var nameCount: Int?
  private(set) var questionCount = 0
  private(set) var check = Check.none

  /// `payload` with the spellings of the window, or nil when it does not hold the text as it was.
  func text(in payload: String) -> String? {
    guard let (offset, kept) = placed(in: payload) else { return nil }
    var letters = Array(payload)
    for place in kept.reversed() {
      letters.replaceSubrange(
        offset + place.range.lowerBound..<offset + place.range.upperBound, with: place.shown)
    }
    return String(letters)
  }

  /// The names that `text(in:)` really changes in `payload`, from left to right.
  func learnable(in payload: String) -> [ScreenPair] {
    placed(in: payload)?.kept.compactMap(\.pair) ?? []
  }

  /// Which places are in `payload`, and how far from its start they count.
  private func placed(in payload: String) -> (offset: Int, kept: [Place])? {
    placed(in: payload, from: core.startIndex)
      // The seam rules take away a first word that the field already ends with.
      ?? core.firstIndex(where: \.isWhitespace)
      .flatMap { space in core[space...].firstIndex { !$0.isWhitespace } }
      .flatMap { placed(in: payload, from: core.index(after: $0)) }
  }

  private func placed(in payload: String, from start: String.Index) -> (offset: Int, kept: [Place])?
  {
    let skipped = core.distance(from: core.startIndex, to: start)
    // The letter before `start` still counts: only its case can differ.
    let kept = places.filter { $0.range.lowerBound >= skipped - 1 }
    guard let last = kept.last, last.range.upperBound <= core.count,
      // From the end: a payload may begin with a word that is already in the field.
      let found = payload.range(of: core[start...], options: [.backwards, .literal])
    else { return nil }
    let offset = payload.distance(from: payload.startIndex, to: found.lowerBound) - skipped
    guard offset + skipped > 0 else { return nil }
    return (offset, kept)
  }

  // MARK: - Making them

  /// The paste never waits longer than `limit`, whichever step is stuck. What is sure by then stays:
  /// without the names the file names, without the answers the sure names. Nil when the file rules
  /// themselves are not done.
  ///
  /// File names first, then code names, then the other names: a place that is taken stays taken.
  ///
  /// - Parameters:
  ///   - before: the same words before the AI polish.
  ///   - codeNames: the code names in the window, or nil when it showed none.
  ///   - codeChecker: answers the questions about them. Without its answers only a name that the AI
  ///     polish wrote in its own way changes.
  ///   - spelling: the other names in the window, or nil when it showed none.
  ///   - saved: the words the user added. Another name on screen never replaces one.
  ///   - checker: answers the questions about names that only sound alike. Nil: no such name changes.
  ///   - fileRules: finds the file names, or nil when the window showed none.
  ///   - blocked: the pairs the user blocked (`CorrectionPairKey`). The names step leaves them as heard.
  static func make(
    for text: String, before: String? = nil, within limit: Duration,
    codeNames: ScreenCodeNames? = nil, codeChecker: (any LearnedWordChecking)? = nil,
    spelling: ScreenSpelling? = nil, saved: [String] = [],
    checker: (any LearnedWordChecking)? = nil, blocked: Set<String> = [],
    fileRules: (@Sendable () -> [Edit])?
  ) async -> ScreenNameEdits? {
    let deadline = ContinuousClock.now + limit
    var files: [Edit] = []
    if let fileRules {
      guard let found = await BoundedWordCheck.first(within: limit, orLate: nil, { fileRules() })
      else { return nil }
      files = found
    }
    var code: Step?
    if let codeNames {
      let taken = files.map(\.range)
      code = await step(
        until: deadline, checker: codeChecker,
        draft: { codeNames.draft(text, before: before, saved: saved, protected: taken) },
        questions: { $0.questions }, finish: codeNames.finish)
    }
    var names: Step?
    if let spelling {
      let taken = files.map(\.range) + (code?.edits ?? []).map(\.range)
      names = await step(
        until: deadline, checker: checker,
        draft: { spelling.draft(text, saved: saved, protected: taken) },
        questions: { $0.questions }, finish: spelling.finish)
    }
    let allowedNames = (names?.edits ?? []).filter {
      !blocked.contains(CorrectionPairKey.make(original: $0.heard, corrected: $0.shown))
    }
    var edits = ScreenNameEdits(
      said: text,
      edits: (files + ((code?.edits ?? []) + allowedNames).map { ($0.range, $0.shown) })
        .sorted { $0.range.lowerBound < $1.range.lowerBound },
      names: allowedNames)
    edits.count = fileRules.map { _ in files.count }
    edits.codeCount = code?.edits.count
    edits.codeQuestionCount = code?.questionCount ?? 0
    edits.codeCheck = code?.check ?? .none
    edits.nameCount = names.map { _ in allowedNames.count }
    edits.questionCount = names?.questionCount ?? 0
    edits.check = names?.check ?? .none
    return edits
  }

  /// What one kind of names came to.
  private struct Step {
    var edits: [ScreenSpelling.Edit] = []
    var questionCount = 0
    var check = Check.late
  }

  /// Finds the places, asks about them and keeps what is sure.
  private static func step<Draft: Sendable>(
    until deadline: ContinuousClock.Instant, checker: (any LearnedWordChecking)?,
    draft: @escaping @Sendable () -> Draft, questions: (Draft) -> [LearnedWordCheckQuestion],
    finish: (Draft, [LearnedWordCheckDecision]) -> [ScreenSpelling.Edit]
  ) async -> Step {
    guard
      let draft = await BoundedWordCheck.first(
        within: deadline - .now, orLate: nil, { draft() })
    else { return Step() }
    let questions = questions(draft)
    let answers = await Self.answers(to: questions, from: checker, within: deadline - .now)
    return Step(
      edits: finish(draft, answers.decisions),
      questionCount: questions.count, check: answers.check)
  }

  /// No decision counts unless every question has exactly one: a checker that mixes up its answers
  /// would put a name in the wrong place.
  private static func answers(
    to questions: [LearnedWordCheckQuestion], from checker: (any LearnedWordChecking)?,
    within limit: Duration
  ) async -> (decisions: [LearnedWordCheckDecision], check: Check) {
    guard !questions.isEmpty else { return ([], .none) }
    guard let checker else { return ([], .unavailable) }
    switch await BoundedWordCheck.decide(checker, questions, within: limit) {
    case .decided(let decisions):
      let isComplete = decisions.map(\.questionID).sorted() == questions.map(\.id).sorted()
      return isComplete ? (decisions, .answered) : ([], .unavailable)
    case .late, .cancelled: return ([], .late)
    case .failed: return ([], .unavailable)
    }
  }

  /// - Parameter names: the changes of the names step among `edits`.
  init(said: String, edits: [Edit], names: [ScreenSpelling.Edit] = []) {
    let end = said.lastIndex(where: \.isLetterOrNumber).map(said.index(after:)) ?? said.startIndex
    let last = edits.last?.range.upperBound ?? end
    core = String(said[..<max(end, last)].dropFirst())
    changesLastWord = last >= end && !edits.isEmpty
    places = edits.map { edit in
      let start = said.distance(from: said.startIndex, to: edit.range.lowerBound) - 1
      let length = said.distance(from: edit.range.lowerBound, to: edit.range.upperBound)
      let heard = names.first { $0.range == edit.range }?.heard
      let pair = heard.map { ScreenPair(heard: $0, shown: edit.shown) }
      return (start..<start + length, edit.shown, pair)
    }
  }
}

extension Character {
  fileprivate var isLetterOrNumber: Bool { isLetter || isNumber }
}
