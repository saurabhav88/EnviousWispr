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
  /// One change in `core`, carrying source kind, heard text, shown text, and any learnable person
  /// pair (#5556, #5791).
  private typealias Place = (
    range: Range<Int>, kind: ScreenEditKind, heard: String, shown: String, pair: ScreenPair?
  )
  private struct TypedEdit: Sendable {
    let range: Range<String.Index>
    let kind: ScreenEditKind
    let heard: String
    let shown: String
  }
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

  /// Every screen replacement applied in `payload`, projected onto `deliveredText` whitespace-split
  /// token coordinates (#5791). Returns empty when `payload` does not match `core`, `namesText`
  /// disagrees, or layout token alignment exceeds `EditAlignment.maxAlignmentCells`.
  func appliedEdits(
    inPlain payload: String, namesText: String, deliveredText: String
  ) -> [ScreenAppliedEdit] {
    guard let (offset, kept) = placed(in: payload) else { return [] }
    let source = Array(payload)
    var output: [Character] = []
    var cursor = 0
    var charSpans: [(charRange: Range<Int>, place: Place)] = []
    for place in kept {
      let origStart = offset + place.range.lowerBound
      let origEnd = offset + place.range.upperBound
      guard origStart >= cursor, origEnd <= source.count else { return [] }
      output.append(contentsOf: source[cursor..<origStart])
      let newStart = output.count
      output.append(contentsOf: place.shown)
      let newEnd = output.count
      charSpans.append((newStart..<newEnd, place))
      cursor = origEnd
    }
    output.append(contentsOf: source[cursor...])
    guard String(output) == namesText else { return [] }

    let tokenCharRanges = Self.tokenCharacterRanges(in: namesText)
    var editsInNames: [ScreenAppliedEdit] = []
    for (charRange, place) in charSpans {
      let overlapping = tokenCharRanges.enumerated().compactMap { index, tokenRange in
        tokenRange.overlaps(charRange) ? index : nil
      }
      guard let first = overlapping.first, let last = overlapping.last else { continue }
      editsInNames.append(
        ScreenAppliedEdit(
          kind: place.kind, heard: place.heard, shown: place.shown,
          tokenRange: first..<(last + 1), learnablePair: place.pair))
    }
    guard !editsInNames.isEmpty else { return [] }
    return Self.projectEdits(editsInNames, from: namesText, to: deliveredText)
  }

  /// Convenience form when no separate email layout rewrites `namesText`.
  func appliedEdits(in payload: String, deliveredText: String? = nil) -> [ScreenAppliedEdit] {
    guard let namesText = text(in: payload) else { return [] }
    return appliedEdits(
      inPlain: payload, namesText: namesText, deliveredText: deliveredText ?? namesText)
  }

  private static func tokenCharacterRanges(in text: String) -> [Range<Int>] {
    let slices = text.split(whereSeparator: { $0.isWhitespace })
    var ranges: [Range<Int>] = []
    ranges.reserveCapacity(slices.count)
    var cursor = text.startIndex
    var charPos = 0
    for slice in slices {
      charPos += text.distance(from: cursor, to: slice.startIndex)
      let length = slice.count
      ranges.append(charPos..<(charPos + length))
      charPos += length
      cursor = slice.endIndex
    }
    return ranges
  }

  private static func projectEdits(
    _ edits: [ScreenAppliedEdit], from namesText: String, to deliveredText: String
  ) -> [ScreenAppliedEdit] {
    let namesTokens = namesText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    let deliveredTokens = deliveredText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    if namesTokens == deliveredTokens { return edits }
    let normNames = namesTokens.map(layoutNormalizedToken)
    let normDelivered = deliveredTokens.map(layoutNormalizedToken)
    guard let steps = EditAlignment.alignTokenSteps(normNames, normDelivered) else { return [] }

    var deliveredIndexForNameToken = [Int?](repeating: nil, count: namesTokens.count)
    var ai = 0
    var bi = 0
    for step in steps {
      switch step.label {
      case .match, .casing, .substitute:
        if ai < namesTokens.count, bi < deliveredTokens.count {
          deliveredIndexForNameToken[ai] = bi
        }
        ai += 1
        bi += 1
      case .delete:
        ai += 1
      case .insert:
        bi += 1
      }
    }
    return edits.compactMap { edit in
      let mapped = edit.tokenRange.compactMap {
        $0 < deliveredIndexForNameToken.count ? deliveredIndexForNameToken[$0] : nil
      }
      guard let first = mapped.first, let last = mapped.last else { return nil }
      return ScreenAppliedEdit(
        kind: edit.kind, heard: edit.heard, shown: edit.shown, tokenRange: first..<(last + 1),
        learnablePair: edit.learnablePair)
    }
  }

  private static func layoutNormalizedToken(_ token: String) -> String {
    let trimmed = token.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",.;?"))
    return trimmed.isEmpty ? token.lowercased() : trimmed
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
      said: text, files: files, code: code?.edits ?? [], names: allowedNames)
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
    let typed = edits.map { edit in
      if let match = names.first(where: { $0.range == edit.range }) {
        return TypedEdit(
          range: edit.range, kind: .personName, heard: match.heard, shown: edit.shown)
      }
      return TypedEdit(
        range: edit.range, kind: .fileName, heard: String(said[edit.range]), shown: edit.shown)
    }
    self.init(said: said, typedEdits: typed)
  }

  /// Combines file, code, and person-name replacements in a single sorted `ScreenNameEdits` (#5791).
  init(
    said: String, files: [Edit] = [], code: [ScreenSpelling.Edit] = [],
    names: [ScreenSpelling.Edit] = []
  ) {
    let typed =
      files.map {
        TypedEdit(range: $0.range, kind: .fileName, heard: String(said[$0.range]), shown: $0.shown)
      }
      + code.map { TypedEdit(range: $0.range, kind: .codeName, heard: $0.heard, shown: $0.shown) }
      + names.map {
        TypedEdit(range: $0.range, kind: .personName, heard: $0.heard, shown: $0.shown)
      }
    self.init(said: said, typedEdits: typed)
  }

  private init(said: String, typedEdits: [TypedEdit]) {
    let sorted = typedEdits.sorted { $0.range.lowerBound < $1.range.lowerBound }
    let end = said.lastIndex(where: \.isLetterOrNumber).map(said.index(after:)) ?? said.startIndex
    let last = sorted.last?.range.upperBound ?? end
    core = String(said[..<max(end, last)].dropFirst())
    changesLastWord = last >= end && !sorted.isEmpty
    places = sorted.map { edit in
      let start = said.distance(from: said.startIndex, to: edit.range.lowerBound) - 1
      let length = said.distance(from: edit.range.lowerBound, to: edit.range.upperBound)
      let pair = edit.kind == .personName ? ScreenPair(heard: edit.heard, shown: edit.shown) : nil
      return (start..<start + length, edit.kind, edit.heard, edit.shown, pair)
    }
  }
}

extension Character {
  fileprivate var isLetterOrNumber: Bool { isLetter || isNumber }
}
