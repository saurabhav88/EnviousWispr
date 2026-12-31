import CryptoKit
import EnviousWisprCore
import Foundation

/// Live progress reported while writing a meeting summary.
public struct SummaryWriteProgress: Sendable, Equatable {
  public enum Stage: Sendable, Equatable {
    case startingEngine
    case readingTranscript(part: Int?, totalParts: Int?)
    case writingSummary(part: Int?, totalParts: Int?)
    case checkingDetails
  }

  public let stage: Stage
  public let fraction: Double

  public init(stage: Stage, fraction: Double) {
    self.stage = stage
    self.fraction = min(0.98, max(0.02, fraction))
  }
}

/// Writes a meeting summary with the user's own AI Polish provider (#3972 R39, R44). A task of
/// its own, never the dictation polish pipeline: its prompt, budgets and validators are for a
/// summary, and nothing here changes how dictation is polished. Text goes only to the provider
/// the user chose, under their key.
///
/// A long meeting is summarized in parts (map) and the part answers are combined (reduce), each
/// call sized in tokens to the window the provider runs with, with a bounded number of
/// attempts. No call silently loses words: every provider is asked to report a prompt too long
/// for its window rather than cut it (Ollama through `truncate: false`; the others always do),
/// so a plan is made with an estimate, re-made once with the stricter byte count when a model
/// reports an overflow, and refused as too long if the model reports one again. This is the
/// one retry owner for summary calls: connectors are
/// told not to retry (`LLMProviderConfig.maxRetries`), and failures the shared policy calls
/// retryable (`LLMRetryPolicy.isRetryable`) are tried again here, at most twice per call, each
/// attempt admitted on its own.
public enum MeetingSummary {
  /// Bumped whenever the prompt or the plan changes what a summary says; part of each summary's
  /// inputs, so an older summary shows as out of date.
  /// 2 (#3999): a long part answer is shortened by the model, never clipped.
  /// 3 (#4012 D8): the final answer starts with a "Title:" line naming the meeting.
  /// 4 (#4286): the final and combine calls carry the meeting facts block; new instructions.
  /// 5 (#4298): restores "never add" and says speaker labels are not linked to invitees.
  /// 6 (#3147 PR4A): reserved by `MeetingSummaryReferences.promptVersion` for qualified citations.
  /// 7 (#5745): natural 2-5 word titles, optional work-profile line, fact-first tone, adaptive Auto layout.
  /// 8 (#5769): dedicated Header (Title) and Subheader (Subtitle) output.
  public static let promptVersion = 8

  /// Whether the selected provider and model can write a summary, and why not (R44 capability
  /// matrix).
  public enum Capability: Equatable, Sendable {
    case supported(Execution)
    /// No AI Polish provider is selected.
    case noProvider
    /// The model is a small model trained to clean up dictation; it cannot summarize.
    case notForSummaries
  }

  /// Where the model runs: a local model competes with dictation for the Mac, a hosted one does
  /// not (R44: by execution location, never by name alone).
  public enum Execution: String, Equatable, Sendable {
    case local
    case hosted
  }

  /// `ollamaModelIsRemote`: the daemon's own fact for the selected Ollama model (a cloud model
  /// runs elsewhere). Unknown counts as LOCAL here, the opposite of Transcribe a File's privacy
  /// default, because the mistakes differ: treating a hosted model as local only makes the
  /// summary wait for dictation, while treating a local model as hosted would run it beside
  /// dictation. S1-mini, EG-1 (retired from summaries in favor of EG-M), and EG-1/S1-mini through
  /// Ollama are refused.
  public static func capability(
    _ provider: LLMProvider, model: String, ollamaModelIsRemote: Bool?,
    physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  ) -> Capability {
    switch provider {
    case .openAI, .gemini, .claude: return .supported(.hosted)
    case .ollama:
      if OllamaSetupService.isFirstPartyModel(model) || OllamaSetupService.isS1MiniModel(model) {
        return .notForSummaries
      }
      return .supported(ollamaModelIsRemote == true ? .hosted : .local)
    case .appleIntelligence: return .supported(.local)
    case .egM:
      return LLMProvider.isEGMSupported(physicalMemoryBytes: physicalMemoryBytes)
        ? .supported(.local) : .notForSummaries
    case .egOne, .s1Mini: return .notForSummaries
    case .none: return .noProvider
    }
  }

  /// The format requested for part and combined answers (#5041): `.words` is the word target
  /// every provider used before; `.bullets` asks Apple Intelligence for a bullet count.
  public enum ListTarget: Equatable, Sendable {
    case words
    case bullets
  }

  /// #5049: what a summary does when its model cannot write one. `.highlights` (EG-1 only)
  /// saves unchanged transcript lines instead of failing; `.none` keeps every failure.
  public enum Recovery: Equatable, Sendable {
    case none
    case highlights
  }

  /// The window and intermediate-answer format a provider uses.
  public struct Window: Equatable, Sendable {
    /// The model's context in tokens.
    public let contextTokens: Int
    /// Tokens kept free for the answer: visible text plus any thinking counted against it.
    /// Where a cap is sent, it is this value.
    public let outputReserveTokens: Int

    public let listTarget: ListTarget
    /// #5049: ends the single-call and part prompts with a reminder to summarize, not copy
    /// (EG-1 Mini and Micro, which otherwise rewrite the transcript).
    public let endReminder: Bool
    public let recovery: Recovery
    /// #5027: when true (Apple Intelligence), a call hitting its timeout or cancelled by the
    /// caller returns immediately without awaiting a stubborn child that ignores `Task.cancel()`.
    public let abandonsTimedOutCall: Bool
    public let usesEGMRecipe: Bool
    public var customVocabularyHint: String
    /// #5747: nil for `Auto` (byte-identical prompts and fingerprint).
    public var template: MeetingSummaryTemplateSpec?
    public var onProgress: (@Sendable (SummaryWriteProgress) -> Void)?

    public init(
      contextTokens: Int, outputReserveTokens: Int, listTarget: ListTarget = .words,
      endReminder: Bool = false, recovery: Recovery = .none,
      abandonsTimedOutCall: Bool = false, usesEGMRecipe: Bool = false,
      customVocabularyHint: String = "",
      template: MeetingSummaryTemplateSpec? = nil,
      onProgress: (@Sendable (SummaryWriteProgress) -> Void)? = nil
    ) {
      self.contextTokens = contextTokens
      self.outputReserveTokens = outputReserveTokens
      self.listTarget = listTarget
      self.endReminder = endReminder
      self.recovery = recovery
      self.abandonsTimedOutCall = abandonsTimedOutCall
      self.usesEGMRecipe = usesEGMRecipe
      self.customVocabularyHint = customVocabularyHint
      self.template = template
      self.onProgress = onProgress
    }

    public static func == (lhs: Window, rhs: Window) -> Bool {
      lhs.contextTokens == rhs.contextTokens
        && lhs.outputReserveTokens == rhs.outputReserveTokens
        && lhs.listTarget == rhs.listTarget
        && lhs.endReminder == rhs.endReminder
        && lhs.recovery == rhs.recovery
        && lhs.abandonsTimedOutCall == rhs.abandonsTimedOutCall
        && lhs.usesEGMRecipe == rhs.usesEGMRecipe
        && lhs.customVocabularyHint == rhs.customVocabularyHint
        && lhs.template == rhs.template
    }
  }

  /// Visible output tokens one call asks for.
  public static let outputTokens = 1_500
  /// Tokens kept beside the counted instructions and framing: the framing words this file adds
  /// around a part and any special tokens a chat template adds, plus a margin like the Apple
  /// Intelligence preflight's.
  static let framingTokens = 200
  static let safetyMarginTokens = 128
  /// A window with fewer tokens than this for transcript and notes is refused, never enlarged.
  static let minimumInputTokens = 1_000
  /// The most logical calls per plan, including shortening. Retries and re-planning
  /// share the separate attempt limit.
  public static let maxCalls = 64
  /// The most attempts one summary may make, retries and the re-plan included.
  public static let maxAttempts = 80

  public enum Failure: Error, Equatable {
    /// The meeting needs more calls than `maxCalls` on this window, or the model still said
    /// its window was exceeded when planned with the byte count.
    case tooLong
    /// The window leaves too little room for any transcript.
    case windowTooSmall
    /// Every retry failed, the failure was not retryable, or the attempt limit was reached.
    case providerFailed
    /// The provider answered with nothing.
    case empty
    /// The provider stopped before the answer was finished, or a part or combined answer
    /// exceeded the accepted limit and could not be shortened to fit (#3999, #5041).
    case truncated
    case cancelled
    /// One call took longer than its time limit; not tried again.
    case timedOut
    /// #4353 D9: the provider refused the request outright, as "this model does not exist"
    /// (`.modelUnavailable`) or a bad request (`.badRequest`); not tried again. The caller reads
    /// it with its frozen provider and model through `meansCloudModelUnavailable`: a cloud model
    /// that cannot be used (including a leftover audio-input model's 400) is a model problem,
    /// anything else an ordinary failure.
    case rejected(PolishFailureReason)
  }

  /// Thrown when the provider reports a context overflow during a call. `write` re-plans
  /// with the byte count and maps a second reported overflow to `.tooLong`.
  struct ContextExceeded: Error {}

  /// The instructions every call carries.
  static let instructions = """
    Write plain, fact-first notes in the transcript's language. Lead bullets with facts, not \
    "You noted"; address the user as "You" only when needed (never third-person by name or \
    "the user"/"the host"), and use verified names for others. Use only the transcript and \
    notes; never invent facts, names, decisions or owners. "Speaker 1" is not linked to \
    invitees; "You" is the user. Facts only spell names and match calendar titles.
    """

  /// Shared Header + Subheader instruction across final writers and auditor (#5769).
  static func headerSubtitleInstruction(languagePhrase: String) -> String {
    "Start with 2 lines \(languagePhrase) (keep labels in English): "
      + "\"Title: \" (call type and who/client if known, e.g. \"Therapy with Edward\"; no dates) and "
      + "\"Subtitle: \" (1-2 sentence takeaway on what was discussed, decided, or planned)."
  }

  /// #3147 PR4A (D5): the instructions of every call, with the source-tag clause on a route
  /// that writes summary references.
  static func systemInstructions(referencing: Bool) -> String {
    referencing ? "\(instructions)\n\(MeetingSummaryReferences.instructions)" : instructions
  }

  /// The final shape, asked for in the last call.
  static let finalShape = """
    \(headerSubtitleInstruction(languagePhrase: "in the transcript's language")) Markdown (or one brief \
    paragraph if very short), omitting empty sections:
    ## Overview (2-3 crisp sentences)
    ## Key points (bullets)
    ## Decisions (bullets)
    ## Action items (bullets; owner if stated)
    ## Open questions (bullets)
    """

  /// #5747: returns byte-identical `finalShape` for Auto (`template == nil`).
  static func finalShapePrompt(for template: MeetingSummaryTemplateSpec?) -> String {
    guard let template else { return finalShape }
    let sectionLines = template.sections.map { section -> String in
      if section.caseInsensitiveCompare("Overview") == .orderedSame {
        return "## \(section) (two or three crisp, fact-first sentences)"
      }
      if let action = template.actionSectionTitle,
        section.caseInsensitiveCompare(action) == .orderedSame
      {
        return
          "## \(section) (bullets using \"- [ ] \"; name the owner only when someone said they would do it)"
      }
      return "## \(section) (bullets)"
    }.joined(separator: "\n")
    let focus =
      template.guidance.isEmpty
      ? ""
      : "\n\nTEMPLATE FOCUS (\(template.name), subordinate to the grounding rules above): \(template.guidance)"
    return """
      \(headerSubtitleInstruction(languagePhrase: "in the language of the transcript")) Then write the \
      summary in Markdown using only these sections, leaving out a section that has nothing:
      \(sectionLines)\(focus)
      """
  }

  /// #5049: the reminders `Window.endReminder` appends (measured on EG-1 Mini and Micro).
  static let transcriptReminder =
    "\n\nEnd of transcript. Now write the Title, Subtitle, and summary sections described above. Do not copy the transcript."

  static func partReminder(_ part: Int, of total: Int) -> String {
    "\n\nEnd of part \(part) of \(total). Now write only the bullets. Do not copy the transcript."
  }

  /// The longest AI title kept; a longer one is no title.
  public static let maxTitleLength = 80
  /// The longest AI subheader kept (#5769); a longer one is dropped while its prefix line is still removed.
  public static let maxSubtitleLength = 240

  /// Result of parsing leading Header ("Title:") and Subheader ("Subtitle:") lines (#5769).
  public struct HeaderSplit: Equatable, Sendable {
    public let title: String?
    public let subtitle: String?
    public let summary: String
  }

  private enum HeaderLineKind {
    case title
    case subtitle
  }

  private static func parseLeadingHeaderLine(_ rawLine: String) -> (kind: HeaderLineKind, value: String?)? {
    var line = rawLine.trimmingCharacters(in: .whitespaces)
    // A model may head, bullet, or bold the line ("# Title: ...", "**Subtitle:** ...",
    // "Meeting Title: ...", "- Title: ...", "Subheader - ..."): only those outer markers go,
    // never characters of the value itself ("C#", "*nix", "Yahoo!", review r11 F5, #5745, #5769).
    while line.hasPrefix("#") { line.removeFirst() }
    line = line.trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("- ") || line.hasPrefix("* ") {
      line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }
    for mark in ["**", "__"] where line.count > 4 && line.hasPrefix(mark) && line.hasSuffix(mark) {
      line = String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
    }
    if line.hasPrefix("**") || line.hasPrefix("__") { line.removeFirst(2) }
    let lowered = line.lowercased()
    let titlePrefixes = ["meeting title:", "title:", "meeting title - ", "title - "]
    let subtitlePrefixes = [
      "meeting subtitle:", "subtitle:", "meeting subheader:", "subheader:", "sub-header:",
      "meeting subtitle - ", "subtitle - ", "meeting subheader - ", "subheader - ",
    ]
    let matched: (kind: HeaderLineKind, prefix: String)?
    if let p = titlePrefixes.first(where: { lowered.hasPrefix($0) }) {
      matched = (.title, p)
    } else if let p = subtitlePrefixes.first(where: { lowered.hasPrefix($0) }) {
      matched = (.subtitle, p)
    } else {
      matched = nil
    }
    guard let matched else { return nil }
    var value = String(line.dropFirst(matched.prefix.count)).trimmingCharacters(in: .whitespaces)
    if value.hasPrefix("**") || value.hasPrefix("__") {
      value = String(value.dropFirst(2)).trimmingCharacters(in: .whitespaces)
    }
    for (open, close) in [
      ("\"", "\""), ("“", "”"), ("„", "“"), ("«", "»"), ("'", "'"), ("**", "**"),
    ] {
      if value.count > open.count + close.count, value.hasPrefix(open), value.hasSuffix(close) {
        value = String(value.dropFirst(open.count).dropLast(close.count))
          .trimmingCharacters(in: .whitespaces)
      }
    }
    switch matched.kind {
    case .title:
      while value.hasSuffix(".") || value.hasSuffix(":") {
        value.removeLast()
        value = value.trimmingCharacters(in: .whitespaces)
      }
      let valid = !value.isEmpty && value.count <= maxTitleLength && !value.contains("\n")
      return (.title, valid ? value : nil)
    case .subtitle:
      while value.hasSuffix(":") {
        value.removeLast()
        value = value.trimmingCharacters(in: .whitespaces)
      }
      let valid = !value.isEmpty && value.count <= maxSubtitleLength && !value.contains("\n")
      return (.subtitle, valid ? value : nil)
    }
  }

  /// Single shared leading-header consumer used by both `splitHeader` and `withReferences` (#5769),
  /// guaranteeing identical line removal on tag-stripped and raw tagged inputs.
  private static func extractLeadingHeaders(
    from pairs: [(raw: String, stripped: String)]
  ) -> (title: String?, subtitle: String?, remaining: [(raw: String, stripped: String)]) {
    var title: String?
    var subtitle: String?
    var seenTitle = false
    var seenSubtitle = false
    var removedIndices: Set<Int> = []
    var index = 0
    while index < pairs.count && (!seenTitle || !seenSubtitle) {
      let stripped = pairs[index].stripped
      if stripped.trimmingCharacters(in: .whitespaces).isEmpty {
        index += 1
        continue
      }
      guard let parsed = parseLeadingHeaderLine(stripped) else { break }
      switch parsed.kind {
      case .title:
        guard !seenTitle else { index = pairs.count; continue }
        seenTitle = true
        title = parsed.value
        removedIndices.insert(index)
      case .subtitle:
        guard !seenSubtitle else { index = pairs.count; continue }
        seenSubtitle = true
        subtitle = parsed.value
        removedIndices.insert(index)
      }
      index += 1
    }
    let remaining = pairs.enumerated().compactMap { offset, pair in
      removedIndices.contains(offset) ? nil : pair
    }
    return (title, subtitle, remaining)
  }

  /// The final answer split into its optional "Title:" and "Subtitle:" lines and summary body
  /// (R6, #5769). Matched header lines are removed unconditionally whether usable or not, so
  /// raw prefixes never leak into the saved summary.
  public static func splitHeader(_ answer: String) -> HeaderSplit {
    // Windows line ends ("\r\n") and lone "\r" are line ends too (review r16 F4).
    let normalized = answer.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.components(separatedBy: "\n")
    let pairs = lines.map { (raw: $0, stripped: $0) }
    let extracted = extractLeadingHeaders(from: pairs)
    let summary = extracted.remaining.map(\.stripped).joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return HeaderSplit(title: extracted.title, subtitle: extracted.subtitle, summary: summary)
  }

  // MARK: - Counting

  /// How a plan counts tokens. Neither is a proof that a call fits: a tokenizer can expand a
  /// character on normalization (U+FDFA is 3 bytes and 4 tokens in one), and a chat template
  /// adds its own text. What keeps words from being lost is that every provider reports an
  /// overflow; the counts only decide how often that happens.
  enum Counting: Equatable {
    /// A per-script planning estimate (`Tally.estimate`), the first plan.
    case estimate
    /// UTF-8 bytes, the plan after a reported overflow: never below the estimate for any
    /// scalar, and at or above the real count for byte-level and byte-fallback tokenizers on
    /// text they do not expand.
    case bytes
  }

  struct Tally {
    var ascii = 0
    var digits = 0
    var latin = 0
    var other = 0
    var bytes = 0

    mutating func add(_ scalar: Unicode.Scalar) {
      bytes += scalar.utf8.count
      switch scalar.value {
      case 0x30...0x39: digits += 1
      case 0..<0x80: ascii += 1
      case 0x80..<0x250: latin += 1
      default: other += 1
      }
    }

    /// One token per scalar outside Latin, one per ASCII digit, one per two accented Latin
    /// scalars, one per three other ASCII scalars (English averages about four).
    var estimate: Int { (ascii + 2) / 3 + digits + (latin + 1) / 2 + other }

    func tokens(_ counting: Counting) -> Int {
      counting == .bytes ? bytes : estimate
    }
  }

  static func tokens(_ text: String, _ counting: Counting) -> Int {
    var tally = Tally()
    for scalar in text.unicodeScalars { tally.add(scalar) }
    return tally.tokens(counting)
  }

  /// The longest head of `text` that fits `limit`, never splitting a character, except a single
  /// character larger than `limit` (many combining marks), which is cut between its scalars so
  /// the cut always moves forward and loses nothing. Non-empty for a non-empty `text` and a
  /// `limit` of at least four (one scalar is at most four bytes).
  static func prefix(_ text: String, tokens limit: Int, _ counting: Counting) -> String {
    var tally = Tally()
    var end = text.startIndex
    for index in text.indices {
      var next = tally
      for scalar in text[index].unicodeScalars { next.add(scalar) }
      guard next.tokens(counting) <= limit else { break }
      tally = next
      end = text.index(after: index)
    }
    if end > text.startIndex || text.isEmpty { return String(text[..<end]) }
    var scalars = String.UnicodeScalarView()
    for scalar in text.unicodeScalars {
      var next = tally
      next.add(scalar)
      guard next.tokens(counting) <= limit || scalars.isEmpty else { break }
      tally = next
      scalars.append(scalar)
    }
    return String(scalars)
  }

  // MARK: - Plan

  /// Tokens of transcript, notes or part answers one call may carry in `window`, beside the
  /// counted instructions, final shape, framing and margin. Refused, never enlarged, when too
  /// small.
  /// #4286: the facts block, when there is one, is reserved here too, so every call that
  /// carries it (single, final, combine) and every cap and count derived from the budget leaves
  /// room for it.
  static func inputBudget(
    _ window: Window, _ counting: Counting, facts: String = "", referencing: Bool = false
  ) throws -> Int {
    // #5049: both part numbers are bounded by maxCalls; reserve the larger suffix.
    let reminderTokens =
      window.endReminder
      ? max(
        tokens(transcriptReminder, counting),
        tokens(partReminder(maxCalls, of: maxCalls), counting))
      : 0
    let budget =
      window.contextTokens - window.outputReserveTokens
      - tokens(systemInstructions(referencing: referencing), counting)
      - tokens(finalShapePrompt(for: window.template), counting) - framingTokens
      - safetyMarginTokens
      - factsTokens(facts, counting) - reminderTokens
    guard budget >= minimumInputTokens else { throw Failure.windowTooSmall }
    return budget
  }

  /// The facts block's cost in a call: its text and the blank line that separates it.
  static func factsTokens(_ facts: String, _ counting: Counting) -> Int {
    facts.isEmpty ? 0 : tokens(facts, counting) + factsFramingTokens
  }

  static let factsFramingTokens = 4

  /// The quarter-budget target used to ask for short bullets and to size a shortening request.
  static func partialCap(_ budget: Int) -> Int { budget / 4 }

  /// Upper bound in either counting mode on the header and separator `joined` adds per answer.
  static let answerHeaderTokens = 16

  /// The largest part or combined answer we can carry forward (#5041). With its header it
  /// uses at most half a combine budget and fits beside any notes kept for the final call.
  static func acceptedAnswerCap(_ budget: Int) -> Int { budget / 2 - answerHeaderTokens }

  /// The parts of `text` for one call, cut at line ends where possible. Every iteration of the
  /// inner loop consumes at least one scalar (`prefix`), so it always ends.
  static func parts(of text: String, budget: Int, _ counting: Counting) -> [String] {
    guard tokens(text, counting) > budget else { return [text] }
    var parts: [String] = []
    var current = ""
    var currentTokens = 0
    func flush() {
      if !current.isEmpty { parts.append(current) }
      current = ""
      currentTokens = 0
    }
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
      var line = Substring(line)
      // A line longer than a part is split on its own.
      while tokens(String(line), counting) > budget {
        flush()
        let head = prefix(String(line), tokens: budget, counting)
        parts.append(head)
        line = Substring(line.unicodeScalars.dropFirst(head.unicodeScalars.count))
      }
      // Per-line counts round up and count the newline, so their sum bounds the part's.
      let lineTokens = tokens(String(line), counting) + 1
      if currentTokens + lineTokens > budget { flush() }
      current += current.isEmpty ? String(line) : "\n" + line
      currentTokens += lineTokens
    }
    flush()
    return parts
  }

  /// One input of the map step: a part of the transcript, or a part of notes too long to go
  /// whole into the final call.
  struct Piece: Equatable {
    enum Source: Equatable {
      case transcript
      case notes
    }
    let source: Source
    let text: String
  }

  /// How a summary is written in one window.
  struct Plan: Equatable {
    let counting: Counting
    /// Nil: the meeting fits one call with its notes.
    let pieces: [Piece]?
    /// Notes that go whole into the final call ("" when none, or when they are in `pieces`).
    let inlineNotes: String
    /// Tokens of part answers the final call may carry beside `inlineNotes`.
    let finalBudget: Int
    /// Tokens of part answers one combine call may carry.
    let budget: Int
    /// An upper bound on map, combine and final calls before any shortening or retries.
    let worstCaseCalls: Int
  }

  static func plan(
    transcript: String, notes: String, facts: String = "", window: Window, counting: Counting,
    referencing: Bool = false
  ) throws -> Plan {
    let budget = try inputBudget(window, counting, facts: facts, referencing: referencing)
    let notesTokens = tokens(notes, counting)
    if tokens(transcript, counting) + notesTokens <= budget {
      return Plan(
        counting: counting, pieces: nil, inlineNotes: notes, finalBudget: budget,
        budget: budget, worstCaseCalls: 1)
    }
    // Notes up to half the budget go whole into the final call; longer notes are summarized
    // in parts like the transcript, so the final call always has room for part answers.
    let inlineNotes = notesTokens <= budget / 2 ? notes : ""
    var pieces = parts(of: transcript, budget: budget, counting).map {
      Piece(source: .transcript, text: $0)
    }
    if inlineNotes.isEmpty, !notes.isEmpty {
      pieces += parts(of: notes, budget: budget, counting).map { Piece(source: .notes, text: $0) }
    }
    let finalBudget = budget - tokens(inlineNotes, counting)
    let worst = worstCaseCalls(pieces: pieces.count, budget: budget, finalBudget: finalBudget)
    guard worst <= maxCalls else { throw Failure.tooLong }
    return Plan(
      counting: counting, pieces: pieces, inlineNotes: inlineNotes, finalBudget: finalBudget,
      budget: budget, worstCaseCalls: worst)
  }

  /// An upper bound for map, combine and final calls using the largest accepted answer.
  /// Each non-final group fits at least `perGroup` answers, and the final group may be smaller.
  /// A single answer fits the final budget even when notes use half the input budget.
  static func worstCaseCalls(pieces: Int, budget: Int, finalBudget: Int) -> Int {
    let answer = acceptedAnswerCap(budget) + answerHeaderTokens
    let perGroup = budget / answer
    var calls = pieces
    var count = pieces
    while count * answer > finalBudget {
      count = (count + perGroup - 1) / perGroup
      calls += count
    }
    return calls + 1
  }

  static func joined(_ answers: [String]) -> String {
    answers.enumerated().map { "Part \($0.offset + 1):\n\($0.element)" }
      .joined(separator: "\n\n")
  }

  /// A bound on `tokens(joined(answers))`: each answer plus its header.
  static func answerTokens(_ answers: [String], _ counting: Counting) -> Int {
    answers.reduce(0) { $0 + tokens($1, counting) + answerHeaderTokens }
  }

  /// SHA-256 of what decides a summary besides its inputs: provider, model, output cap and
  /// prompt version (never a key), so a model change makes an older summary out of date.
  /// `artifactRevision` (#4319): the weights' revision for an engine whose model name is fixed
  /// while its weights change (EG-1 sends the literal `eg-1` for every release), so new weights
  /// make an older summary out of date. Nil leaves the fingerprint exactly as before, so every
  /// other provider's saved summaries keep their identity.
  public static func configurationFingerprint(
    provider: LLMProvider, model: String, artifactRevision: String? = nil,
    template: MeetingSummaryTemplateSpec? = nil
  ) -> String {
    var canonical = "\(provider.rawValue)|\(model)|\(outputTokens)|\(promptVersion)"
    if let artifactRevision { canonical += "|\(artifactRevision)" }
    if let template { canonical += "|template:\(template.key):\(template.fingerprintSHA256)" }
    return SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
  }

  /// Whether `error` is a cancellation, from the task or from the transport.
  static func isCancellation(_ error: Error) -> Bool {
    if error is CancellationError { return true }
    if let error = error as? URLError, error.code == .cancelled { return true }
    return false
  }

  // MARK: - Run

  /// The text and whether the successful plan summarized transcript or notes in parts.
  /// Retries and overflow attempts do not determine `inParts`.
  public struct Written: Equatable, Sendable {
    public let text: String
    public let inParts: Bool
    /// #3147 PR4A (D5): the structured summary with its candidate citations, when the summary
    /// was written with `ReferenceRequest`; nil otherwise. `text` then has no tags left, and
    /// the document describes the summary that remains once its title line is split off.
    public let document: MeetingSummaryDocument?
    /// #4443: failure reason caught when Highlights recovery stood in for a failed model run.
    public let recoveryReason: MeetingSummaryFinishedTelemetry.FailureReason?
    /// #5652: who wrote `text`, saved with the summary.
    public var writer: MeetingDocumentsManifest.Writer {
      recoveryReason == nil ? .model : .excerpts
    }

    public init(
      text: String, inParts: Bool, document: MeetingSummaryDocument? = nil,
      recoveryReason: MeetingSummaryFinishedTelemetry.FailureReason? = nil
    ) {
      self.text = text
      self.inParts = inParts
      self.document = document
      self.recoveryReason = recoveryReason
    }
  }

  /// #3147 PR4A (D5): what a summary with references is written from. `sources` are the tagged
  /// turns and note blocks the transcript and notes texts were made from; `inputs` are the
  /// summary inputs its document records.
  public struct ReferenceRequest: Equatable, Sendable {
    public let sources: MeetingSummaryReferenceSources
    public let inputs: SummaryInputs

    public init(sources: MeetingSummaryReferenceSources, inputs: SummaryInputs) {
      self.sources = sources
      self.inputs = inputs
    }
  }

  /// One model call: the system instructions and the user prompt in, the answer out.
  public typealias Complete = @Sendable (_ instructions: String, _ prompt: String) async throws
    -> String
  /// Runs before every attempt; a local model waits here for dictation to be idle (R44).
  public typealias Admit = @Sendable () async throws -> Void

  /// Writes the summary, one call after another (each finished before the next): one call for
  /// a meeting that fits; otherwise a call per part, rounds that combine the answers until they
  /// fit, and the final call. Each plan is refused before its first call if its window is too
  /// small or its map, combine and final calls could exceed `maxCalls`.
  /// Returns the text and whether the successful plan used parts. If an overflow causes
  /// a byte-count re-plan, the returned flag describes that re-plan.
  /// `facts` (#4286) is the rendered facts block (`factsBlock`), or "" for none: the exact text
  /// the summary's inputs record, used unchanged in every call that carries it, through retries,
  /// shortening and a byte-count re-plan. It is reserved in every budget; a window too small for
  /// it and the minimum input fails as `windowTooSmall`, never by dropping it.
  /// #3147 PR4A (D5): with `references`, `transcript` and `notes` are the tagged texts of its
  /// sources, every call is told to keep the tags through parts, combining and the final
  /// answer, and the returned text has its tags removed with the document built from them.
  /// Without it, every prompt and the result are exactly as before.
  public static func write(
    transcript: String, notes: String, facts: String, window: Window,
    callTimeoutSeconds: Double, references: ReferenceRequest? = nil, admit: Admit,
    complete: @escaping Complete
  ) async throws -> Written {
    try await write(
      transcript: transcript, notes: notes, facts: facts, window: window,
      callTimeoutSeconds: callTimeoutSeconds, references: references, waitForDeadline: nil,
      admit: admit, complete: complete)
  }

  package static func write(
    transcript: String, notes: String, facts: String, window: Window,
    callTimeoutSeconds: Double, references: ReferenceRequest? = nil,
    waitForDeadline: (@Sendable () async throws -> Void)? = nil, admit: Admit,
    complete: @escaping Complete
  ) async throws -> Written {
    let attempts = AttemptCounter()
    let block = facts
    let referencing = references != nil
    func run(_ counting: Counting) async throws -> Written {
      let written = try await write(
        plan(
          transcript: transcript, notes: notes, facts: block, window: window, counting: counting,
          referencing: referencing),
        transcript: transcript, facts: block, referencing: referencing,
        listTarget: window.listTarget,
        endReminder: window.endReminder, template: window.template,
        timeoutSeconds: callTimeoutSeconds,
        abandonsTimedOutCall: window.abandonsTimedOutCall, waitForDeadline: waitForDeadline,
        attempts: attempts, admit: admit, complete: complete)
      guard let references else { return written }
      return withReferences(written, references)
    }
    func runWithReplan() async throws -> Written {
      if window.usesEGMRecipe {
        return try await EGMSummaryRecipe.write(
          transcript: transcript, notes: notes, facts: block, window: window,
          callTimeoutSeconds: callTimeoutSeconds, admit: admit, complete: complete)
      }
      do { return try await run(.estimate) } catch is ContextExceeded {}
      do { return try await run(.bytes) } catch is ContextExceeded { throw Failure.tooLong }
    }
    guard window.recovery == .highlights, !referencing else {
      return try await runWithReplan()
    }
    // #5049: a model that cannot write the summary leaves Highlights, never a failure. No
    // model call: the lines are the transcript's own words.
    do {
      let written = try await runWithReplan()
      if Task.isCancelled { throw Failure.cancelled }
      guard !splitHeader(written.text).summary.isEmpty else { throw Failure.empty }
      return written
    } catch let failure as Failure {
      if Task.isCancelled { throw Failure.cancelled }
      let recoveryReason: MeetingSummaryFinishedTelemetry.FailureReason
      switch failure {
      case .truncated: recoveryReason = .truncated
      case .tooLong: recoveryReason = .tooLong
      case .empty: recoveryReason = .empty
      case .providerFailed: recoveryReason = .providerFailed
      case .timedOut: recoveryReason = .timedOut
      case .windowTooSmall: recoveryReason = .windowTooSmall
      case .cancelled, .rejected:
        throw failure
      }
      let lines = MeetingSummaryHighlights.select(from: transcript)
      guard !lines.isEmpty else { throw failure }
      return Written(
        text: MeetingSummaryHighlights.markdown(lines), inParts: false,
        recoveryReason: recoveryReason)
    }
  }

  /// The answer without its tags, and the document its tags describe. The document is built
  /// from the exact line sequence `splitHeader` leaves after removing leading "Title:" and
  /// "Subtitle:" lines (#5769), guaranteeing byte equality across tag-only lines and prefixed tags.
  static func withReferences(_ written: Written, _ references: ReferenceRequest) -> Written {
    let normalized = written.text.replacingOccurrences(of: "\r\n", with: "\n")
      .replacingOccurrences(of: "\r", with: "\n")
    var pairs: [(raw: String, stripped: String)] = []
    for raw in normalized.components(separatedBy: "\n") {
      let (lineStripped, tags) = MeetingSummaryReferences.strip(raw)
      if !tags.isEmpty, lineStripped.trimmingCharacters(in: .whitespaces).isEmpty { continue }
      pairs.append((raw: raw, stripped: lineStripped))
    }
    let stripped = pairs.map(\.stripped).joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let extracted = extractLeadingHeaders(from: pairs)
    let summary = extracted.remaining.map(\.stripped).joined(separator: "\n")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let tagged = extracted.remaining.map(\.raw).joined(separator: "\n")
    let document = MeetingSummaryReferences.document(
      taggedSummary: tagged, summary: summary, sources: references.sources,
      inputs: references.inputs)
    return Written(
      text: stripped, inParts: written.inParts, document: document,
      recoveryReason: written.recoveryReason)
  }

  private static func write(
    _ plan: Plan, transcript: String, facts: String, referencing: Bool, listTarget: ListTarget,
    endReminder: Bool, template: MeetingSummaryTemplateSpec?, timeoutSeconds: Double,
    abandonsTimedOutCall: Bool,
    waitForDeadline: (@Sendable () async throws -> Void)? = nil,
    attempts: AttemptCounter, admit: Admit, complete: @escaping Complete
  ) async throws -> Written {
    let counting = plan.counting
    let system = systemInstructions(referencing: referencing)
    let partClause = referencing ? MeetingSummaryReferences.partClause : ""
    let keepClause = referencing ? MeetingSummaryReferences.keepClause : ""
    func ask(_ prompt: String) async throws -> String {
      try await call(
        prompt, instructions: system, timeoutSeconds: timeoutSeconds,
        abandonsTimedOutCall: abandonsTimedOutCall, waitForDeadline: waitForDeadline,
        attempts: attempts, admit: admit, complete: complete)
    }
    guard let pieces = plan.pieces else {
      // The whole transcript, which `plan` has just measured against the budget.
      let prompt = finalPrompt(
        notes: plan.inlineNotes, facts: facts, template: template,
        body: "Transcript:\n\(transcript)")
      let text = try await ask(prompt + (endReminder ? transcriptReminder : ""))
      return Written(text: text, inParts: false)
    }
    let cap = partialCap(plan.budget)
    // About three-quarters of a word per estimated token, or one word per six bytes when the
    // plan counts bytes (an English word and its space).
    let words = counting == .bytes ? cap / 6 : cap * 3 / 4
    let acceptedCap = acceptedAnswerCap(plan.budget)
    // Reserve the worst-case map, combine and final calls. Shortening can use only the
    // remaining calls so the plan stays within `maxCalls` (#3999).
    var headroom = maxCalls - plan.worstCaseCalls
    /// Keep a part or combined answer within `acceptedCap` as written. Clipping silently dropped
    /// later decisions and action items (#3999). Ask once to shorten an over-limit answer if the
    /// request fits and there is a spare call. If either check fails or the answer is still too
    /// long, fail the summary as `.truncated`.
    func fitted(_ answer: String) async throws -> String {
      let size = tokens(answer, counting)
      guard size > acceptedCap else { return answer }
      // A target measured from this answer, so an answer that already kept the word limit is
      // still asked for less; a share of its length holds in every script (#3999).
      let percent = max(1, cap * 80 / size)
      let request = """
        Shorten these bullets to at most \(percent)% of their length. Keep every decision and \
        action item, with its owner when stated.\(keepClause)

        \(answer)
        """
      guard headroom > 0, tokens(request, counting) <= plan.budget else {
        throw Failure.truncated
      }
      headroom -= 1
      let shorter = try await ask(request)
      guard tokens(shorter, counting) <= acceptedCap else { throw Failure.truncated }
      return shorter
    }
    // Estimate an entire bullet line, including any tags. The actual answer checks below
    // still decide whether to combine: wording, tags and the three-bullet floor can exceed it.
    func bulletTarget(for answerCount: Int) -> Int {
      let perBullet = counting == .bytes ? 120 : 40
      let finalShare = plan.finalBudget / answerCount - answerHeaderTokens
      return min(12, max(3, min(acceptedCap, finalShare) / perBullet))
    }
    let partFormat =
      listTarget == .bullets
      ? "as at most \(bulletTarget(for: pieces.count)) bullets, one line each, under 20 words each."
      : "as short bullets, at most \(words) words."
    var answers: [String] = []
    for (index, piece) in pieces.enumerated() {
      let what = piece.source == .transcript ? "a meeting transcript" : "the user's own notes"
      let prompt = """
        This is part \(index + 1) of \(pieces.count) of \(what). List its key points, decisions \
        and action items (with owners when stated) \(partFormat)\(partClause)

        Part:
        \(piece.text)
        """
      let suffix = endReminder ? partReminder(index + 1, of: pieces.count) : ""
      let answer = try await ask(prompt + suffix)
      answers.append(try await fitted(answer))
    }
    while answerTokens(answers, counting) > plan.finalBudget {
      var groups: [[String]] = [[]]
      for answer in answers {
        if !groups[groups.count - 1].isEmpty,
          answerTokens(groups[groups.count - 1] + [answer], counting) > plan.budget
        {
          groups.append([])
        }
        groups[groups.count - 1].append(answer)
      }
      let combineFormat =
        listTarget == .bullets
        ? "at most \(bulletTarget(for: groups.count)) bullets, one line each, under 20 words each; "
          + "keep every decision and action item; drop repeats."
        : "one list of short bullets, at most \(words) words; drop repeats."
      var combined: [String] = []
      for group in groups {
        let answer = try await ask(
          factsPrefix(facts)
            + """
            Below are the key points of consecutive parts of a meeting, in order. Combine them \
            into \(combineFormat)\(keepClause)

            \(joined(group))
            """)
        combined.append(try await fitted(answer))
      }
      answers = combined
    }
    let text = try await ask(
      finalPrompt(
        notes: plan.inlineNotes, facts: facts, template: template,
        body: """
          Below are the key points of each part of the meeting, in order. Join them into one \
          summary; drop repeats.

          \(joined(answers))
          """))
    return Written(text: text, inParts: true)
  }

  private static func finalPrompt(
    notes: String, facts: String, template: MeetingSummaryTemplateSpec? = nil, body: String
  ) -> String {
    let factsSection = facts.isEmpty ? "" : "\n\n\(facts)"
    let notesBlock = notes.isEmpty ? "" : "\n\nThe user's own notes:\n\(notes)"
    return "\(finalShapePrompt(for: template))\(factsSection)\(notesBlock)\n\n\(body)"
  }

  private static func factsPrefix(_ facts: String) -> String {
    facts.isEmpty ? "" : "\(facts)\n\n"
  }

  // MARK: - Meeting facts (#4286)

  /// The longest facts block, in characters, whatever the window.
  public static let factsMaxCharacters = 1_200
  /// The most invited people listed by name; the rest are counted.
  public static let factsMaxPeople = 25

  /// The facts block the summary is told, framed so the model reads it as metadata. Lines for
  /// unknown facts are left out. At most `factsMaxPeople` people are named and the block is at
  /// most `factsMaxCharacters` characters: people are dropped from the end and counted ("and N
  /// more") until it fits. Times are the Mac's local time (`timeZone`), 24-hour ISO form.
  public static func factsBlock(_ facts: MeetingPromptFacts, timeZone: TimeZone = .current)
    -> String
  {
    var head = ["Meeting facts (from the user's calendar and the app, not from the conversation):"]
    var started = "Started: \(isoMinute(facts.startedAt, timeZone))"
    if facts.recordedDurationMs > 0 {
      let minutes = max(1, (facts.recordedDurationMs + 30_000) / 60_000)
      started += ", recorded \(minutes) minute\(minutes == 1 ? "" : "s")"
    }
    if let scheduled = facts.scheduledDurationMinutes, scheduled > 0 {
      started += ", scheduled \(scheduled) minute\(scheduled == 1 ? "" : "s")"
    }
    head.append(started)
    if let app = facts.callAppName { head.append("Call app: \(app)") }
    // #5466: the other party's name a calling site showed; never a phone number.
    if !facts.callPartyNames.isEmpty {
      head.append(
        "Call with: " + facts.callPartyNames.prefix(5).map { clip($0, 80) }.joined(separator: ", "))
    }
    if let title = facts.calendarTitle {
      head.append("Calendar event: \(clip(title, 200))")
    }
    if facts.userName != nil || facts.selfEmailDomain != nil || facts.selfIsOrganizer {
      var selfMarks: [String] = []
      if let domain = facts.selfEmailDomain, !domain.isEmpty { selfMarks.append(domain) }
      if facts.selfIsOrganizer { selfMarks.append("organizer") }
      let nameBase =
        facts.userName.flatMap {
          let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
          return t.isEmpty ? nil : clip(t, 80)
        } ?? "you, the user"
      let identity =
        selfMarks.isEmpty ? nameBase : "\(nameBase) (\(selfMarks.joined(separator: ", ")))"
      head.append("About you: \(identity)")
    }
    // #5745: keep optional day-job background separate from speaker identity so personal or
    // unrelated calls do not pick up corporate framing.
    if let ctx = facts.userContext.flatMap({
      let t = $0.trimmingCharacters(in: .whitespacesAndNewlines)
      return t.isEmpty ? nil : clip(t, 160)
    }) {
      head.append(
        "Optional work profile (ignore completely unless corroborated by this conversation): \(ctx)"
      )
    }
    let people = facts.participants.map(personText)
    func render(named count: Int) -> String {
      guard !people.isEmpty else { return head.joined(separator: "\n") }
      var listed = Array(people.prefix(count))
      let more = people.count - listed.count
      if more > 0 { listed.append(count == 0 ? "\(more) people" : "and \(more) more") }
      return (head + ["Invited: " + listed.joined(separator: ", ")]).joined(separator: "\n")
    }
    var named = min(people.count, factsMaxPeople)
    while true {
      let block = render(named: named)
      // The header is at most about 330 characters (title clipped at 200), so a block naming
      // nobody always fits.
      if block.count <= factsMaxCharacters || named == 0 { return block }
      named -= 1
    }
  }

  private static func personText(_ person: MeetingParticipant) -> String {
    if person.isSelf {
      return person.status == .declined ? "you, the user (declined)" : "you, the user"
    }
    let label = clip(person.name ?? person.email ?? "", 80)
    var marks: [String] = []
    if person.name != nil, let domain = person.emailDomain { marks.append(domain) }
    if person.isOrganizer { marks.append("organizer") }
    if person.status == .declined { marks.append("declined") }
    return marks.isEmpty ? label : "\(label) (\(marks.joined(separator: ", ")))"
  }

  private static func clip(_ text: String, _ limit: Int) -> String {
    text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
  }

  private static func isoMinute(_ date: Date, _ timeZone: TimeZone) -> String {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = timeZone
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
    return String(
      format: "%04d-%02d-%02d %02d:%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
      parts.hour ?? 0, parts.minute ?? 0)
  }

  /// Attempts made by one summary, retries and the re-plan included. Touched only by the
  /// summary's own calls, which run one after another.
  final class AttemptCounter: @unchecked Sendable {
    var count = 0
  }

  /// One call with its retries. Each attempt counts against `maxAttempts` and is admitted on
  /// its own, and cancellation is checked after the wait for admission and after the answer.
  /// The time limit covers the model call only, never the wait in `admit`. Non-Apple providers
  /// cancel and wait for the call (`withThrowingTimeout`, R44). When `abandonsTimedOutCall` is
  /// true (Apple Intelligence on macOS 26, #5027), `withCancellableDeadlineImpl` returns at the
  /// deadline or cancellation without awaiting a model call that ignores `Task.cancel()`.
  private static func call(
    _ prompt: String, instructions: String, timeoutSeconds: Double, abandonsTimedOutCall: Bool,
    waitForDeadline: (@Sendable () async throws -> Void)? = nil,
    attempts: AttemptCounter, admit: Admit, complete: @escaping Complete
  ) async throws -> String {
    var retries = 0
    while true {
      do {
        try Task.checkCancellation()
        try await admit()
        try Task.checkCancellation()
        attempts.count += 1
        guard attempts.count <= maxAttempts else { throw Failure.providerFailed }
        let rawAnswer: String
        if abandonsTimedOutCall {
          rawAnswer = try await callWithinDeadline(
            seconds: timeoutSeconds, waitForDeadline: waitForDeadline
          ) {
            try await complete(instructions, prompt)
          }
        } else {
          rawAnswer = try await withThrowingTimeout(seconds: timeoutSeconds) {
            try await complete(instructions, prompt)
          }
        }
        let answer = rawAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        try Task.checkCancellation()
        guard !answer.isEmpty else { throw Failure.empty }
        return answer
      } catch let failure as Failure {
        throw failure
      } catch let exceeded as ContextExceeded {
        throw exceeded
      } catch LLMError.classified(.inputTooLong) {
        throw ContextExceeded()
      } catch LLMError.classified(.outputTruncated) {
        throw Failure.truncated
      } catch LLMError.classified(.modelUnavailable) {
        throw Failure.rejected(.modelUnavailable)
      } catch LLMError.classified(.badRequest) {
        throw Failure.rejected(.badRequest)
      } catch is TimeoutError {
        throw Failure.timedOut
      } catch let error where isCancellation(error) {
        throw Failure.cancelled
      } catch {
        retries += 1
        guard retries <= 2, LLMRetryPolicy.isRetryable(error) else {
          throw Failure.providerFailed
        }
      }
    }
  }

  private static func callWithinDeadline(
    seconds: Double,
    waitForDeadline: (@Sendable () async throws -> Void)? = nil,
    operation: @escaping @Sendable () async throws -> String
  ) async throws -> String {
    switch await withCancellableDeadlineImpl(
      seconds: seconds, waitForDeadline: waitForDeadline,
      operation: { () -> Result<String, any Error> in
        do {
          try Task.checkCancellation()
          return .success(try await operation())
        } catch {
          return .failure(error)
        }
      })
    {
    case .completed(let result):
      return try result.get()
    case .timedOut:
      throw TimeoutError(seconds: seconds)
    case .cancelled:
      throw CancellationError()
    }
  }
}
