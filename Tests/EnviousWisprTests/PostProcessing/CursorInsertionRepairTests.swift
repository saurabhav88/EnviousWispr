import Testing

@testable import EnviousWisprPostProcessing

// The deterministic cursor-insertion repair (#1785 Chunk 2).
//
// The 52-case matrix is 13 caret situations x 4 realistic payloads, GENERATED
// from the frozen prototype rather than transcribed, so a mistyped expectation
// cannot quietly bless wrong behaviour. It carries the four defects the matrix
// itself caught: a double period, the single-character comma-versus-period
// misclassification, a mid-word stray period, and the opening-quote path that
// previously reached the right answer for the wrong reason.
//
// Repair MECHANICS are tested against an injected oracle with fixed answers,
// so these cases never touch the system dictionary or the part-of-speech model
// and stay deterministic on every machine and CI image. `SeamCasingOracleTests`
// covers the live oracle's own behaviour (#1803).
@Suite("CursorInsertionRepair")
struct CursorInsertionRepairTests {

  struct MatrixCase: Sendable, CustomStringConvertible {
    let caret: String
    let left: String
    let right: String
    let payload: String
    let expectedRepaired: String?
    let expectedDocument: String?
    let expectedRules: [CursorInsertionRepair.AppliedRule]

    var description: String { "\(payload) @ \(caret)" }
  }

  /// An oracle with fixed answers, standing in for the system dictionary.
  ///
  /// `isRecognizedName` always returns false so these cases test repair MECHANICS
  /// exactly as they did against the old lexicon, which had no part-of-speech
  /// layer. The word-class filter has its own coverage in `SeamCasingOracleTests`;
  /// letting it fire here would silently change what these assertions mean.
  ///
  /// `isNoun` is unreachable from this suite — the veto runs only where
  /// `CasingPolicy.nounVeto` is set, which is German alone, and every case here
  /// is English. It answers `false` rather than the conservative `true` so that
  /// a future case which DOES reach it fails visibly instead of quietly keeping
  /// every capital and looking like a passing test of something else.
  static func oracle(_ words: Set<String>) -> SeamCasingOracle {
    SeamCasingOracle(
      unavailableReason: nil,
      dictionaryVerdict: { words.contains($0) ? .ordinary : .notOrdinary },
      isLearnedWord: { _ in false },
      isRecognizedName: { _, _ in false },
      isNoun: { _ in false })
  }

  /// The prototype's representative word set. Proves the SHAPE of the rule
  /// without depending on any real dictionary's membership decisions.
  static let prototypeOracle = oracle([
    "store", "the", "and", "but", "so", "then", "because", "which", "that",
    "what", "if", "when", "where", "while", "or", "just", "also", "really",
    "testing", "yesterday", "today", "tomorrow", "it", "this", "we", "they",
    "pricing", "integration", "legal", "next",
  ])

  static let protectedWords: Set<String> = ["TL;DR", "iPhone", "GitHub"]

  // GENERATED from docs/feature-requests/issue-1785-artifacts/
  // cursor_repair_v2.py by emit_matrix_fixture.py. The prototype is the
  // frozen contract; these rows are not hand-written, because a mistyped
  // expectation would bless wrong behaviour instead of catching it.
  //
  // The FOUR "mid-sentence, text right" rows were changed BY HAND on 2026-07-26,
  // deliberately, when the terminal-period rule was CUT on founder direction:
  // "polish takes care of the commas and periods; all the deterministic thing
  // needs to do is place the new sentence where it belongs." The prototype
  // dropped the user's full stop whenever content followed the caret — a
  // judgement about the SENTENCE, which polish already made, and the source of
  // six review findings that each deleted a dictated character. All four rows
  // now keep their punctuation. What survives is de-duplication only: the
  // "before a full stop" rows still drop ours, because two touching stops are a
  // placement artifact rather than a judgement.
  static let matrix: [MatrixCase] = [
    MatrixCase(
      caret: "empty field",
      left: "",
      right: "",
      payload: "Store today.",
      expectedRepaired: "Store today. ",
      expectedDocument: "Store today. ",
      expectedRules: [.caseKept(.nothingLeft), .trailingSpace]),
    MatrixCase(
      caret: "mid-word",
      left: "I went to the sto",
      right: "re today",
      payload: "Store today.",
      expectedRepaired: nil,
      expectedDocument: nil,
      expectedRules: [.refusedInsideWord]),
    MatrixCase(
      caret: "mid-sentence, text right",
      left: "I went to the ",
      right: "yesterday",
      payload: "Store today.",
      expectedRepaired: "store today. ",
      expectedDocument: "I went to the store today. yesterday",
      expectedRules: [.lowercasedFirst, .trailingSpace]),
    MatrixCase(
      caret: "after letter, no space",
      left: "I went to the",
      right: "",
      payload: "Store today.",
      expectedRepaired: " store today. ",
      expectedDocument: "I went to the store today. ",
      expectedRules: [.leadingSpace, .lowercasedFirst, .trailingSpace]),
    MatrixCase(
      caret: "after full stop + space",
      left: "I went home. ",
      right: "",
      payload: "Store today.",
      expectedRepaired: "Store today. ",
      expectedDocument: "I went home. Store today. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "after comma + space",
      left: "I went home, ",
      right: "",
      payload: "Store today.",
      expectedRepaired: "store today. ",
      expectedDocument: "I went home, store today. ",
      expectedRules: [.lowercasedFirst, .trailingSpace]),
    MatrixCase(
      caret: "after full stop, no space",
      left: "I went home.",
      right: "",
      payload: "Store today.",
      expectedRepaired: " Store today. ",
      expectedDocument: "I went home. Store today. ",
      expectedRules: [.leadingSpace, .caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "start of new line",
      left: "First line.\n",
      right: "",
      payload: "Store today.",
      expectedRepaired: "Store today. ",
      expectedDocument: "First line.\nStore today. ",
      expectedRules: [.caseKept(.lineStart), .trailingSpace]),
    MatrixCase(
      caret: "after opening quote",
      left: "He said \"",
      right: "",
      payload: "Store today.",
      expectedRepaired: "Store today. ",
      expectedDocument: "He said \"Store today. ",
      expectedRules: [.caseKept(.afterOpener), .trailingSpace]),
    MatrixCase(
      caret: "before a full stop",
      left: "I went to the ",
      right: ".",
      payload: "Store today.",
      expectedRepaired: "store today",
      expectedDocument: "I went to the store today.",
      expectedRules: [
        .lowercasedFirst, .droppedTerminalPeriod, .trailingSpaceSkipped(.rightIsPunctuation),
      ]),
    MatrixCase(
      caret: "after digit",
      left: "I bought 5",
      right: "",
      payload: "Store today.",
      expectedRepaired: " store today. ",
      expectedDocument: "I bought 5 store today. ",
      expectedRules: [.leadingSpace, .lowercasedFirst, .trailingSpace]),
    MatrixCase(
      caret: "after colon",
      left: "Note: ",
      right: "",
      payload: "Store today.",
      expectedRepaired: "store today. ",
      expectedDocument: "Note: store today. ",
      expectedRules: [.lowercasedFirst, .trailingSpace]),
    MatrixCase(
      caret: "multiple spaces after stop",
      left: "I went home.   ",
      right: "",
      payload: "Store today.",
      expectedRepaired: "Store today. ",
      expectedDocument: "I went home.   Store today. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "empty field",
      left: "",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "TL;DR. ",
      expectedRules: [.caseKept(.nothingLeft), .trailingSpace]),
    MatrixCase(
      caret: "mid-word",
      left: "I went to the sto",
      right: "re today",
      payload: "TL;DR.",
      expectedRepaired: nil,
      expectedDocument: nil,
      expectedRules: [.refusedInsideWord]),
    MatrixCase(
      caret: "mid-sentence, text right",
      left: "I went to the ",
      right: "yesterday",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "I went to the TL;DR. yesterday",
      expectedRules: [.caseSkipped(.protectedWord), .trailingSpace]),
    MatrixCase(
      caret: "after letter, no space",
      left: "I went to the",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: " TL;DR. ",
      expectedDocument: "I went to the TL;DR. ",
      expectedRules: [.leadingSpace, .caseSkipped(.protectedWord), .trailingSpace]),
    MatrixCase(
      caret: "after full stop + space",
      left: "I went home. ",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "I went home. TL;DR. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "after comma + space",
      left: "I went home, ",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "I went home, TL;DR. ",
      expectedRules: [.caseSkipped(.protectedWord), .trailingSpace]),
    MatrixCase(
      caret: "after full stop, no space",
      left: "I went home.",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: " TL;DR. ",
      expectedDocument: "I went home. TL;DR. ",
      expectedRules: [.leadingSpace, .caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "start of new line",
      left: "First line.\n",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "First line.\nTL;DR. ",
      expectedRules: [.caseKept(.lineStart), .trailingSpace]),
    MatrixCase(
      caret: "after opening quote",
      left: "He said \"",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "He said \"TL;DR. ",
      expectedRules: [.caseKept(.afterOpener), .trailingSpace]),
    MatrixCase(
      caret: "before a full stop",
      left: "I went to the ",
      right: ".",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR",
      expectedDocument: "I went to the TL;DR.",
      expectedRules: [
        .caseSkipped(.protectedWord), .droppedTerminalPeriod,
        .trailingSpaceSkipped(.rightIsPunctuation),
      ]),
    MatrixCase(
      caret: "after digit",
      left: "I bought 5",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: " TL;DR. ",
      expectedDocument: "I bought 5 TL;DR. ",
      expectedRules: [.leadingSpace, .caseSkipped(.protectedWord), .trailingSpace]),
    MatrixCase(
      caret: "after colon",
      left: "Note: ",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "Note: TL;DR. ",
      expectedRules: [.caseSkipped(.protectedWord), .trailingSpace]),
    MatrixCase(
      caret: "multiple spaces after stop",
      left: "I went home.   ",
      right: "",
      payload: "TL;DR.",
      expectedRepaired: "TL;DR. ",
      expectedDocument: "I went home.   TL;DR. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "empty field",
      left: "",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "I went there. ",
      expectedRules: [.caseKept(.nothingLeft), .trailingSpace]),
    MatrixCase(
      caret: "mid-word",
      left: "I went to the sto",
      right: "re today",
      payload: "I went there.",
      expectedRepaired: nil,
      expectedDocument: nil,
      expectedRules: [.refusedInsideWord]),
    MatrixCase(
      caret: "mid-sentence, text right",
      left: "I went to the ",
      right: "yesterday",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "I went to the I went there. yesterday",
      expectedRules: [.caseSkipped(.pronounI), .trailingSpace]),
    MatrixCase(
      caret: "after letter, no space",
      left: "I went to the",
      right: "",
      payload: "I went there.",
      expectedRepaired: " I went there. ",
      expectedDocument: "I went to the I went there. ",
      expectedRules: [.leadingSpace, .caseSkipped(.pronounI), .trailingSpace]),
    MatrixCase(
      caret: "after full stop + space",
      left: "I went home. ",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "I went home. I went there. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "after comma + space",
      left: "I went home, ",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "I went home, I went there. ",
      expectedRules: [.caseSkipped(.pronounI), .trailingSpace]),
    MatrixCase(
      caret: "after full stop, no space",
      left: "I went home.",
      right: "",
      payload: "I went there.",
      expectedRepaired: " I went there. ",
      expectedDocument: "I went home. I went there. ",
      expectedRules: [.leadingSpace, .caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "start of new line",
      left: "First line.\n",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "First line.\nI went there. ",
      expectedRules: [.caseKept(.lineStart), .trailingSpace]),
    MatrixCase(
      caret: "after opening quote",
      left: "He said \"",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "He said \"I went there. ",
      expectedRules: [.caseKept(.afterOpener), .trailingSpace]),
    MatrixCase(
      caret: "before a full stop",
      left: "I went to the ",
      right: ".",
      payload: "I went there.",
      expectedRepaired: "I went there",
      expectedDocument: "I went to the I went there.",
      expectedRules: [
        .caseSkipped(.pronounI), .droppedTerminalPeriod, .trailingSpaceSkipped(.rightIsPunctuation),
      ]),
    MatrixCase(
      caret: "after digit",
      left: "I bought 5",
      right: "",
      payload: "I went there.",
      expectedRepaired: " I went there. ",
      expectedDocument: "I bought 5 I went there. ",
      expectedRules: [.leadingSpace, .caseSkipped(.pronounI), .trailingSpace]),
    MatrixCase(
      caret: "after colon",
      left: "Note: ",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "Note: I went there. ",
      expectedRules: [.caseSkipped(.pronounI), .trailingSpace]),
    MatrixCase(
      caret: "multiple spaces after stop",
      left: "I went home.   ",
      right: "",
      payload: "I went there.",
      expectedRepaired: "I went there. ",
      expectedDocument: "I went home.   I went there. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "empty field",
      left: "",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "iPhone is nice. ",
      expectedRules: [.caseKept(.nothingLeft), .trailingSpace]),
    MatrixCase(
      caret: "mid-word",
      left: "I went to the sto",
      right: "re today",
      payload: "iPhone is nice.",
      expectedRepaired: nil,
      expectedDocument: nil,
      expectedRules: [.refusedInsideWord]),
    MatrixCase(
      caret: "mid-sentence, text right",
      left: "I went to the ",
      right: "yesterday",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "I went to the iPhone is nice. yesterday",
      expectedRules: [.caseSkipped(.alreadyLower), .trailingSpace]),
    MatrixCase(
      caret: "after letter, no space",
      left: "I went to the",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: " iPhone is nice. ",
      expectedDocument: "I went to the iPhone is nice. ",
      expectedRules: [.leadingSpace, .caseSkipped(.alreadyLower), .trailingSpace]),
    MatrixCase(
      caret: "after full stop + space",
      left: "I went home. ",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "I went home. iPhone is nice. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "after comma + space",
      left: "I went home, ",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "I went home, iPhone is nice. ",
      expectedRules: [.caseSkipped(.alreadyLower), .trailingSpace]),
    MatrixCase(
      caret: "after full stop, no space",
      left: "I went home.",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: " iPhone is nice. ",
      expectedDocument: "I went home. iPhone is nice. ",
      expectedRules: [.leadingSpace, .caseKept(.afterTerminator), .trailingSpace]),
    MatrixCase(
      caret: "start of new line",
      left: "First line.\n",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "First line.\niPhone is nice. ",
      expectedRules: [.caseKept(.lineStart), .trailingSpace]),
    MatrixCase(
      caret: "after opening quote",
      left: "He said \"",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "He said \"iPhone is nice. ",
      expectedRules: [.caseKept(.afterOpener), .trailingSpace]),
    MatrixCase(
      caret: "before a full stop",
      left: "I went to the ",
      right: ".",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice",
      expectedDocument: "I went to the iPhone is nice.",
      expectedRules: [
        .caseSkipped(.alreadyLower), .droppedTerminalPeriod,
        .trailingSpaceSkipped(.rightIsPunctuation),
      ]),
    MatrixCase(
      caret: "after digit",
      left: "I bought 5",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: " iPhone is nice. ",
      expectedDocument: "I bought 5 iPhone is nice. ",
      expectedRules: [.leadingSpace, .caseSkipped(.alreadyLower), .trailingSpace]),
    MatrixCase(
      caret: "after colon",
      left: "Note: ",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "Note: iPhone is nice. ",
      expectedRules: [.caseSkipped(.alreadyLower), .trailingSpace]),
    MatrixCase(
      caret: "multiple spaces after stop",
      left: "I went home.   ",
      right: "",
      payload: "iPhone is nice.",
      expectedRepaired: "iPhone is nice. ",
      expectedDocument: "I went home.   iPhone is nice. ",
      expectedRules: [.caseKept(.afterTerminator), .trailingSpace]),
  ]

  // MARK: - The frozen 52-case matrix

  @Test("Matrix row produces the frozen document and rule reasoning", arguments: matrix)
  func matrixRow(_ testCase: MatrixCase) {
    let payloads = CursorInsertionRepair.repair(
      text: testCase.payload,
      context: CursorInsertionRepair.CaretText(left: testCase.left, right: testCase.right),
      protectedWords: Self.protectedWords,
      oracle: Self.prototypeOracle)

    #expect(payloads.repairedText == testCase.expectedRepaired, "\(testCase)")
    if let expectedDocument = testCase.expectedDocument {
      #expect(
        (testCase.left + (payloads.repairedText ?? "") + testCase.right)
          == expectedDocument, "\(testCase)")
    } else {
      // Refused: no candidate, so §6 delivers legacyText and this layer
      // asserts only that nothing was invented.
      #expect(payloads.repairedText == nil, "\(testCase)")
    }
    #expect(payloads.candidateRules == testCase.expectedRules, "\(testCase)")
    // legacyText is independent of context in every row.
    #expect(
      payloads.legacyText
        == CursorInsertionRepair.legacyPayload(testCase.payload, usesWordSpacing: true))
  }

  // MARK: - The nine protected production cases

  /// Each must survive a continuation context — the one place the rule fires —
  /// with its capitalisation untouched, and each for a NAMED reason.
  static let protectedRegressions: [(word: String, reason: CursorInsertionRepair.CaseSkipReason)] =
    [
      ("PostHog", .mixedCaseOrAcronym),
      ("SwiftUI", .mixedCaseOrAcronym),
      ("GitHub", .protectedWord),
      ("NASA", .mixedCaseOrAcronym),
      ("iPhone", .alreadyLower),
      ("Monday", .alwaysCapitalized),
      ("TL;DR", .protectedWord),
      ("Kubernetes", .notOrdinaryWord),
      ("Lindsay", .notOrdinaryWord),
    ]

  @Test(
    "Protected word keeps its capital in a continuation context",
    arguments: protectedRegressions)
  func protectedWordSurvives(
    _ testCase: (word: String, reason: CursorInsertionRepair.CaseSkipReason)
  ) {
    let payloads = CursorInsertionRepair.repair(
      text: "\(testCase.word) is fine.",
      context: CursorInsertionRepair.CaretText(left: "I think ", right: ""),
      protectedWords: Self.protectedWords,
      oracle: Self.prototypeOracle)

    #expect(
      payloads.repairedText?.hasPrefix(testCase.word) == true,
      "\(testCase.word) must not be recased")
    #expect(payloads.candidateRules.contains(.caseSkipped(testCase.reason)))
    #expect(payloads.candidateRules.contains(.lowercasedFirst) == false)
  }

  // MARK: - legacyText is exactly today's rule

  @Test(
    "legacyText matches today's trailing-space rule exactly",
    arguments: [
      ("", " "),
      ("hello", "hello "),
      ("hello ", "hello "),
      ("hello\n", "hello\n "),
      ("hello\t", "hello\t "),
      ("hello  ", "hello  "),
    ])
  func legacyPayloadIsExact(_ testCase: (input: String, expected: String)) {
    let payloads = CursorInsertionRepair.repair(
      text: testCase.input, context: nil, protectedWords: [],
      oracle: Self.prototypeOracle)
    #expect(payloads.legacyText == testCase.expected)
    // Only a single trailing space is ever appended, and never a second one.
    #expect(
      payloads.legacyText
        == (testCase.input.hasSuffix(" ")
          ? testCase.input : testCase.input + " "))
  }

  // MARK: - nil context

  @Test("nil context yields no candidate and claims no rule")
  func nilContextYieldsNoCandidate() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.", context: nil, protectedWords: [],
      oracle: Self.prototypeOracle)
    #expect(payloads.repairedText == nil)
    #expect(payloads.candidateRules.isEmpty)
    #expect(
      payloads.legacyText == "Store today. ",
      "nil context must still carry today's trailing space, NOT the raw input")
  }

  @Test("A readable context produces a candidate without choosing a route")
  func readableContextProducesCandidateOnly() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.repairedText != nil)
    #expect(payloads.legacyText == "Store today. ")
    // Both payloads are offered; nothing here selects one.
    #expect(payloads.repairedText != payloads.legacyText)
  }

  // MARK: - Guard 5: the first-person pronoun family

  @Test(
    "Pronoun family is protected by the guard itself, not by lexicon absence",
    arguments: [
      "I", "I'm", "I've", "I'll", "I'd", "I\u{2019}m", "I\u{2019}ve",
      "I\u{2019}ll", "I\u{2019}d",
    ])
  func pronounFamilyProtectedEvenWhenInjectedIntoLexicon(_ word: String) {
    // Deliberately poison the lexicon with every normalised pronoun spelling.
    // If the guard relied on absence, these would now lowercase.
    let poisoned = Self.oracle(["i", "i'm", "i've", "i'll", "i'd"])

    let payloads = CursorInsertionRepair.repair(
      text: "\(word) went there.",
      context: CursorInsertionRepair.CaretText(left: "and so ", right: ""),
      protectedWords: [], oracle: poisoned)

    #expect(
      payloads.repairedText?.hasPrefix(word) == true,
      "\(word) must keep its capital even when the lexicon says otherwise")
    #expect(payloads.candidateRules.contains(.caseSkipped(.pronounI)))
    #expect(payloads.candidateRules.contains(.lowercasedFirst) == false)
  }

  @Test("Guard 5 recognises the pronoun family directly")
  func pronounRecognitionIsDirect() {
    for word in ["I", "I'm", "I've", "I'll", "I'd", "I\u{2019}m"] {
      #expect(CursorInsertionRepair.isFirstPersonPronoun(word), "\(word)")
    }
    for word in ["Iowa", "Ideal", "If", "Instead", "i"] {
      #expect(CursorInsertionRepair.isFirstPersonPronoun(word) == false, "\(word)")
    }
  }

  // MARK: - Guard precedence

  @Test("Protected spelling beats lexicon membership")
  func protectedBeatsLexicon() {
    let lexicon = Self.oracle(["store"])
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: ["Store"], oracle: lexicon)
    #expect(payloads.candidateRules.contains(.caseSkipped(.protectedWord)))
  }

  @Test("A multi-word protected canonical wins before lexicon lookup")
  func multiWordProtectedCanonicalWins() {
    // Matching only the first token would compare "The", miss the protected set,
    // find `the` in the lexicon, and ship "the Who".
    let payloads = CursorInsertionRepair.repair(
      text: "The Who announced it.",
      context: CursorInsertionRepair.CaretText(left: "We discussed ", right: ""),
      protectedWords: ["The Who"],
      oracle: Self.oracle(["the"]))

    #expect(payloads.repairedText?.hasPrefix("The Who") == true)
    #expect(payloads.candidateRules.contains(.caseSkipped(.protectedWord)))
    #expect(payloads.candidateRules.contains(.lowercasedFirst) == false)
  }

  @Test(
    "Shipped multi-word builtins are protected by the rule, not by coincidence",
    arguments: [("Envious Labs", "envious"), ("VS Code", "vs")])
  func shippedMultiWordBuiltinsProtected(_ testCase: (canonical: String, firstWord: String)) {
    // These survive today only because their first words happen to be absent
    // from the lexicon. Poison the lexicon with those words to prove the
    // protection is the guard's doing.
    let payloads = CursorInsertionRepair.repair(
      text: "\(testCase.canonical) shipped it.",
      context: CursorInsertionRepair.CaretText(left: "I heard ", right: ""),
      protectedWords: [testCase.canonical],
      oracle: Self.oracle([testCase.firstWord]))

    #expect(payloads.repairedText?.hasPrefix(testCase.canonical) == true)
    #expect(payloads.candidateRules.contains(.caseSkipped(.protectedWord)))
  }

  @Test("A protected canonical does not shadow a longer word starting with it")
  func protectedDoesNotShadowLongerWord() {
    // "Store" is protected; "Storefront" is a different word and must not
    // inherit that protection.
    let payloads = CursorInsertionRepair.repair(
      text: "Storefront opened.",
      context: CursorInsertionRepair.CaretText(left: "I saw the ", right: ""),
      protectedWords: ["Store"],
      oracle: Self.oracle(["storefront"]))

    #expect(payloads.candidateRules.contains(.caseSkipped(.protectedWord)) == false)
    #expect(payloads.candidateRules.contains(.lowercasedFirst))
  }

  @Test("Acronym guard beats lexicon membership")
  func acronymBeatsLexicon() {
    let lexicon = Self.oracle(["nasa"])
    let payloads = CursorInsertionRepair.repair(
      text: "NASA said no.",
      context: CursorInsertionRepair.CaretText(left: "I think ", right: ""),
      protectedWords: [], oracle: lexicon)
    #expect(payloads.candidateRules.contains(.caseSkipped(.mixedCaseOrAcronym)))
  }

  @Test("Digit guard beats lexicon membership")
  func digitBeatsLexicon() {
    let lexicon = Self.oracle(["s3"])
    let payloads = CursorInsertionRepair.repair(
      text: "S3 is down.",
      context: CursorInsertionRepair.CaretText(left: "I think ", right: ""),
      protectedWords: [], oracle: lexicon)
    #expect(payloads.candidateRules.contains(.caseSkipped(.containsDigit)))
  }

  @Test("Weekday guard beats lexicon membership")
  func weekdayBeatsLexicon() {
    let lexicon = Self.oracle(["monday"])
    let payloads = CursorInsertionRepair.repair(
      text: "Monday works.",
      context: CursorInsertionRepair.CaretText(left: "I think ", right: ""),
      protectedWords: [], oracle: lexicon)
    #expect(payloads.candidateRules.contains(.caseSkipped(.alwaysCapitalized)))
  }

  @Test("An unknown word keeps today's capitalisation")
  func unknownWordKeepsCapital() {
    let payloads = CursorInsertionRepair.repair(
      text: "Zorbitrax launched.",
      context: CursorInsertionRepair.CaretText(left: "I think ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.hasPrefix("Zorbitrax") == true)
    #expect(payloads.candidateRules.contains(.caseSkipped(.notOrdinaryWord)))
  }

  // MARK: - An unusable lexicon disables case repair ONLY

  @Test("Unavailable lexicon still applies spacing, and touches no punctuation")
  func unavailableLexiconStillRepairsSpacing() {
    // CONTRACT CHANGED DELIBERATELY 2026-07-26 (Codex review r7). The plan
    // promised that missing resource data disabled leading-case repair ONLY,
    // leaving spacing AND the terminal-period rule running. That was written
    // before we knew the period rule is unsafe without word knowledge: it now
    // removes a full stop only when the final word is positively known to be
    // ordinary, and an unavailable lexicon knows nothing. Degrading to "leave
    // the user's punctuation exactly as dictated" is the correct failure for a
    // rule whose mistake DELETES a character they said. Spacing is unaffected
    // and still repairs, which is the part of the promise worth keeping.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      // Comma to the left, letter to the right: the leading-space rule fires,
      // and it is NOT mid-word, because a letter touching a letter would refuse
      // before any of this runs.
      context: CursorInsertionRepair.CaretText(left: "I went home,", right: "yesterday"),
      protectedWords: [], oracle: .unavailable(.dictionaryUnavailable))

    #expect(payloads.candidateRules.contains(.caseSkipped(.dictionaryUnavailable)))
    #expect(payloads.candidateRules.contains(.leadingSpace))
    #expect(payloads.candidateRules.contains(.trailingSpace))
    #expect(
      payloads.candidateRules.contains(.droppedTerminalPeriod) == false,
      "an unknown word keeps its period")
    #expect(payloads.repairedText == " Store today. ", "case and punctuation left alone")
  }

  // MARK: - Terminal punctuation

  @Test(
    "Only a terminal full stop is de-duplicated",
    arguments: [
      ("Store today.", true),
      ("Store today?", false),
      ("Store today!", false),
    ])
  func onlyFullStopIsRemoved(_ testCase: (payload: String, dropped: Bool)) {
    // The right side is a full stop, so only a payload ENDING in one can create
    // the doubled pair. A question or exclamation mark beside a full stop is the
    // user's own punctuation and is never ours to touch.
    let payloads = CursorInsertionRepair.repair(
      text: testCase.payload,
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "."),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(
      payloads.candidateRules.contains(.droppedTerminalPeriod) == testCase.dropped,
      "\(testCase.payload)")
  }

  // MARK: - Reconciled dictation reaches the repair (#3594)

  /// The engine writes its own period after a spoken "period"; the real normalizer (switch on) now removes
  /// it, so the payload the repair receives holds ONE period. The expectations are literals: the first is
  /// the frozen matrix row for the payload "Store today." at this caret, the second is that document with
  /// one full stop. The control (right side already a full stop) separates reconciliation from the repair's
  /// own seam de-duplication: without reconciliation the payload would end in two full stops, the repair
  /// would drop only one, and the document would still show two.
  @Test("A mid-sentence insertion of reconciled dictation holds one full stop")
  func reconciledDictationInsertsOneFullStop() {
    let normalized = InverseTextNormalizer().normalize(
      "Store today period.", spokenPunctuation: true)
    #expect(normalized == "Store today.")

    let beforeText = CursorInsertionRepair.repair(
      text: normalized,
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "yesterday"),
      protectedWords: Self.protectedWords, oracle: Self.prototypeOracle)
    #expect(beforeText.repairedText == "store today. ")

    let beforeStop = CursorInsertionRepair.repair(
      text: normalized,
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "."),
      protectedWords: Self.protectedWords, oracle: Self.prototypeOracle)
    #expect(beforeStop.candidateRules.contains(.droppedTerminalPeriod))
    #expect("I went to the " + (beforeStop.repairedText ?? "") + "." == "I went to the store today.")
  }

  // MARK: - The comma-versus-period case a single character could not express

  // MARK: - Adversarial input shapes

  @Test("Empty dictation yields today's payload and no contextual claim")
  func emptyTextIsSafe() {
    let payloads = CursorInsertionRepair.repair(
      text: "",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.legacyText == " ")
    #expect(payloads.candidateRules.isEmpty)
  }

  @Test(
    "Leading punctuation and quotes are not eligible for case repair",
    arguments: ["\"Store today.", "(Store today.", "'Store today."])
  func leadingPunctuationIsNotEligible(_ payload: String) {
    let payloads = CursorInsertionRepair.repair(
      text: payload,
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.caseSkipped(.alreadyLower)))
    #expect(payloads.candidateRules.contains(.lowercasedFirst) == false)
  }

  @Test("An emoji-leading payload is left alone")
  func emojiLeadingPayload() {
    let payloads = CursorInsertionRepair.repair(
      text: "🚀 Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.contains("🚀") == true)
    #expect(payloads.candidateRules.contains(.lowercasedFirst) == false)
  }

  @Test("A combining-mark first character is handled as one Character")
  func combiningMarkFirstCharacter() {
    // "É" as E + combining acute. Must not be split by any indexing.
    let payloads = CursorInsertionRepair.repair(
      text: "E\u{0301}cole opened.",
      context: CursorInsertionRepair.CaretText(left: "I saw ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.isEmpty == false)
    #expect(payloads.candidateRules.contains(.caseSkipped(.notOrdinaryWord)))
  }

  @Test("A tab to the left counts as separation")
  func tabIsSeparation() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the\t", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.leadingSpace) == false)
  }

  @Test("Right-side whitespace suppresses the trailing space")
  func rightWhitespaceSuppressesTrailingSpace() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: " yesterday"),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.rightIsSpace)))
  }

  @Test(
    "Closing brackets suppress the trailing space",
    arguments: [")", "]", "}", ",", ";", ":"])
  func closingPunctuationSuppressesTrailingSpace(_ right: String) {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: right),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(
      payloads.candidateRules.contains(.trailingSpaceSkipped(.rightIsPunctuation)),
      "\(right)")
  }

  @Test("A payload already ending in a space gains no second one")
  func noDoubleTrailingSpace() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today. ",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.hasSuffix("  ") == false)
  }

  @Test("Protected-word matching is exact, not case-insensitive")
  func protectedMatchingIsExact() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: ["store"], oracle: Self.prototypeOracle)
    #expect(
      payloads.candidateRules.contains(.caseSkipped(.protectedWord)) == false,
      "a lowercase protected entry must not shadow the capitalised token")
  }

  // MARK: - Quote direction and word connectors (Codex review r1)

  @Test(
    "A quote that CLOSES a quotation still gets its separating space",
    arguments: ["He said \"hello\"", "She said 'no'"])
  func closingQuoteStillSeparates(_ left: String) {
    // The character alone cannot tell an opening quote from a closing one, and
    // the two demand opposite spacing. Treating every straight quote as an
    // opener ran the next word straight into the quotation: `hello"Store`.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: left, right: ""),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.leadingSpace), "\(left)")
    #expect(payloads.repairedText?.hasPrefix(" ") == true, "\(left)")
  }

  // The COMPLETE quote-direction table. Two review rounds each found one wrong
  // cell of this decision one at a time, so the space is enumerated here rather
  // than sampled: every character class that can precede a straight quote, and
  // the direction it implies. A new class added to the rule without a row here
  // is the gap this table exists to close.
  @Test(
    "Quote direction is decided for every kind of preceding character",
    arguments: [
      // opening: nothing, whitespace, brackets, curly openers, introducers
      (left: "\"", opening: true),
      (left: "He said \"", opening: true),
      (left: "(\"", opening: true),
      (left: "\u{201C}\"", opening: true),
      (left: "He said:\"", opening: true),
      (left: "He said;\"", opening: true),
      (left: "He said\u{2014}\"", opening: true),
      (left: "He said\u{2013}\"", opening: true),
      (left: "He said-\"", opening: true),
      // closing: the quoted text, or terminal punctuation inside the quotation
      (left: "\"hello\"", opening: false),
      (left: "\"chapter 7\"", opening: false),
      (left: "\"Stop!\"", opening: false),
      (left: "\"Really?\"", opening: false),
      (left: "\"hello.\"", opening: false),
      (left: "\"hello,\"", opening: false),
      // unknown punctuation defaults to closing: adding an unwanted space is
      // cosmetic, omitting a needed one runs two words together
      (left: "path/\"", opening: false),
    ] as [(left: String, opening: Bool)])
  func quoteDirectionTable(_ testCase: (left: String, opening: Bool)) {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: testCase.left, right: ""),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    let addedSpace = payloads.candidateRules.contains(.leadingSpace)
    #expect(
      addedSpace == !testCase.opening,
      "\(testCase.left): an opening quote takes no space, a closing one needs one")
  }

  @Test(
    "A quote that OPENS a quotation still suppresses the space",
    arguments: ["He said \"", "She said '", "He said \u{201C}"])
  func openingQuoteStillSuppresses(_ left: String) {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: left, right: ""),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.leadingSpace) == false, "\(left)")
    #expect(payloads.candidateRules.contains(.caseKept(.afterOpener)), "\(left)")
  }

  @Test("No trailing space is added just inside a closing quotation")
  func noSpaceInsideAClosingQuote() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "He said \u{201C}", right: "\u{201D}"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.hasSuffix(" ") == false)
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.rightIsPunctuation)))
  }

  @Test(
    "A caret inside a contraction or hyphenated word is refused",
    arguments: [
      (left: "I can", right: "'t do it"),
      (left: "I can'", right: "t do it"),
      (left: "state", right: "-of-the-art"),
      (left: "state-", right: "of-the-art"),
      (left: "it\u{2019}", right: "s fine"),
    ] as [(left: String, right: String)])
  func connectorsAreWordInternal(_ testCase: (left: String, right: String)) {
    // One side is punctuation, so the plain letter-or-digit test called this
    // "between words" and inserted a space in the middle of one — the very
    // breakage the mid-word refusal exists to prevent, reached through a
    // character the guard did not recognise.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: testCase.left, right: testCase.right),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText == nil, "\(testCase)")
    #expect(payloads.candidateRules == [.refusedInsideWord], "\(testCase)")
  }

  @Test(
    "A connector that is not joining two words does not trigger the refusal",
    arguments: [
      (left: "the Joneses'", right: " house"),
      (left: "- ", right: "bullet item"),
    ] as [(left: String, right: String)])
  func connectorsOnlyJoinRealWords(_ testCase: (left: String, right: String)) {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: testCase.left, right: testCase.right),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(
      payloads.candidateRules.contains(.refusedInsideWord) == false, "\(testCase)")
  }

  // MARK: - Typed dash list marker (#5560)

  typealias DashCase = (left: String, docStart: Bool, screen: Bool, urlBar: Bool)

  static func dashPayloads(_ c: DashCase, text: String = "The store closed.")
    -> CursorInsertionRepair.PreparedPayloads
  {
    CursorInsertionRepair.repair(
      text: text,
      context: CursorInsertionRepair.CaretText(
        left: c.left, right: "", leftReachesDocumentStart: c.docStart,
        isScreenDerived: c.screen, isURLBarField: c.urlBar),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
  }

  @Test(
    "A dash typed as a list marker keeps the dictated case",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5560", "dash list marker case"),
    arguments: [
      (left: "Milk\n- ", docStart: false, screen: false, urlBar: false),
      (left: "Milk\n  - ", docStart: false, screen: false, urlBar: false),
      (left: "Milk\n-\t", docStart: false, screen: false, urlBar: false),
      (left: "- ", docStart: true, screen: false, urlBar: false),
      (left: "-" + String(repeating: " ", count: 19), docStart: true, screen: false, urlBar: false),
    ] as [DashCase])
  func dashListMarkerKeepsCase(_ c: DashCase) {
    let payloads = Self.dashPayloads(c)
    #expect(payloads.repairedText?.hasPrefix("The store") == true, "\(c)")
    #expect(payloads.candidateRules.contains(.caseKept(.other)), "\(c)")
    let lower = Self.dashPayloads(c, text: "the store closed.")
    #expect(lower.repairedText?.hasPrefix("the store") == true, "\(c)")
  }

  @Test(
    "A dash that does not prove a list marker still lowers mid-sentence",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5560", "dash list marker case"),
    arguments: [
      (left: "- ", docStart: false, screen: false, urlBar: false),
      (left: "-" + String(repeating: " ", count: 19), docStart: false, screen: false, urlBar: false),
      (left: "we need milk - ", docStart: false, screen: false, urlBar: false),
      (left: "erything is ready - ", docStart: false, screen: false, urlBar: false),
      (left: "Milk\n-", docStart: false, screen: false, urlBar: false),
      (left: "word-", docStart: false, screen: false, urlBar: false),
      (left: "Milk\n-- ", docStart: false, screen: false, urlBar: false),
      (left: "- ", docStart: true, screen: true, urlBar: false),
      (left: "- ", docStart: true, screen: false, urlBar: true),
    ] as [DashCase])
  func dashWithoutListProofLowers(_ c: DashCase) {
    let payloads = Self.dashPayloads(c)
    #expect(payloads.candidateRules.contains(.lowercasedFirst), "\(c)")
  }

  @Test("An ordinary star list marker keeps the capital, as before (#5560 control)")
  func starListMarkerKeepsCase() {
    let payloads = Self.dashPayloads(
      (left: "Milk\n* ", docStart: false, screen: false, urlBar: false))
    #expect(payloads.repairedText?.hasPrefix("The store") == true)
    #expect(payloads.candidateRules.contains(.caseKept(.other)))
  }

  // MARK: - Abbreviations and Unicode whitespace (Codex review r5)

  @Test(
    "Punctuation the user dictated is never removed",
    arguments: [
      "We need milk, eggs, etc.", "I spoke to Dr.", "Meet me on Jan.",
      "Turn onto Maple Ave.", "I live in the U.S.", "Reference No.",
      "Store today.", "The answer is no.",
    ])
  func dictatedPunctuationSurvives(_ payload: String) {
    // SCOPE, founder 2026-07-26: polish owns the sentence's punctuation; this
    // layer only places the sentence. Judging a trailing full stop redundant
    // produced six review findings, every one of them deleting a character the
    // user dictated. The judgement is gone, so every one of these survives —
    // ordinary words included, because it is not our call either way.
    let payloads = CursorInsertionRepair.repair(
      text: payload,
      context: CursorInsertionRepair.CaretText(left: "I said ", right: "yesterday"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    let delivered = payloads.repairedText ?? payloads.legacyText
    #expect(delivered.contains("."), "\(payload)")
    #expect(payloads.candidateRules.contains(.droppedTerminalPeriod) == false, "\(payload)")
  }

  @Test(
    "Two touching full stops are de-duplicated, whatever the words are",
    arguments: ["Store today.", "I live in the U.S.", "We need eggs, etc."])
  func doubledStopIsDeduplicated(_ payload: String) {
    // Not a judgement about the sentence: if our text ends in a full stop and
    // the very next character is another, the pair is a placement artifact we
    // would be creating. No lexicon, no language, no abbreviation question.
    let payloads = CursorInsertionRepair.repair(
      text: payload,
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "."),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.droppedTerminalPeriod), "\(payload)")
    #expect(payloads.repairedText?.hasSuffix("..") == false, "\(payload)")
  }

  @Test(
    "A caret inside an underscored identifier is refused",
    arguments: [
      (left: "rename foo", right: "_bar now"),
      (left: "rename foo_", right: "bar now"),
    ] as [(left: String, right: String)])
  func underscoreIsAWordConnector(_ testCase: (left: String, right: String)) {
    // RESTORED after I deleted it while rewriting this section (Codex review
    // r8). Dictating into code editors is a real target and `foo_|bar` was
    // being split by an inserted space; underscore handling has nothing to do
    // with the punctuation change that displaced this test.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: testCase.left, right: testCase.right),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules == [.refusedInsideWord], "\(testCase)")
  }

  @Test("A doubled full stop is removed whatever word carries it")
  func doubledStopIsAlwaysRemoved() {
    // `TL;DR.` inserted immediately before an existing `.` would read `TL;DR..`,
    // which is wrong for every word in every language.
    let payloads = CursorInsertionRepair.repair(
      text: "TL;DR.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "."),
      protectedWords: Self.protectedWords, language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.droppedTerminalPeriod))
    #expect(payloads.repairedText == "TL;DR")
  }

  @Test(
    "Unicode separators count as whitespace, not as an anchor",
    arguments: ["I went to the\u{00A0}", "I went to the\u{2009}", "I went to the\u{2007}"])
  func unicodeWhitespaceIsSkipped(_ left: String) {
    // A non-breaking space is ordinary in text copied from a web page. Treating
    // it as a real character made it an anchor, so the repair added a SECOND
    // separator beside it.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: left, right: ""),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(
      payloads.candidateRules.contains(.leadingSpace) == false, "\(left.debugDescription)")
    #expect(payloads.candidateRules.contains(.lowercasedFirst), "still a continuation")
  }

  @Test(
    "A caret between two characters of an unsegmented script is not mid-word",
    arguments: ["ja", "zh", "th"])
  func unsegmentedScriptsHaveNoMidWordRefusal(_ language: String) {
    // Japanese, Chinese and Thai run characters together, so the caret NORMALLY
    // sits between two "word characters". Refusing there fired on nearly every
    // position and sent every such dictation to a payload that appends an ASCII
    // space — making the no-spaces-in-CJK work unreachable in practice.
    let payloads = CursorInsertionRepair.repair(
      text: "\u{6674}\u{308C}",
      context: CursorInsertionRepair.CaretText(
        left: "\u{4ECA}\u{65E5}", right: "\u{306F}\u{3044}\u{3044}"),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.refusedInsideWord) == false, "\(language)")
    #expect(payloads.repairedText == "\u{6674}\u{308C}", "no space at either end")
  }

  @Test("A space-using language keeps its mid-word refusal")
  func segmentedScriptsStillRefuseMidWord() {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the sto", right: "re today"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules == [.refusedInsideWord])
  }

  @Test(
    "No trailing space is left inside a closing straight quote",
    arguments: ["\" and left", "\"", "\"."])
  func noSpaceBeforeAClosingStraightQuote(_ right: String) {
    // The mirror of the r2 enumeration, which settled which quotes take a space
    // BEFORE the insertion and said nothing about one sitting right after it.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "He said \"hello ", right: right),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.hasSuffix(" ") == false, "\(right.debugDescription)")
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.rightIsPunctuation)))
  }

  @Test("A quote OPENING the next quotation still takes its space")
  func spaceKeptBeforeAnOpeningStraightQuote() {
    // `"hello` after the caret is a new quotation starting, not one closing, so
    // the insertion still needs separating from it.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "\"hello\""),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.trailingSpace))
  }

  // MARK: - The right side, read two different ways (Codex review r3)

  @Test("Content on the NEXT line leaves the dictated full stop alone")
  func contentOnTheNextLineKeepsThePeriod() {
    // A new line is a new sentence. The period belongs to the one just dictated.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: "\nyesterday"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.droppedTerminalPeriod) == false)
    #expect(payloads.repairedText?.contains("today.") == true)
  }

  @Test("An existing space to the right still suppresses the trailing space")
  func spacingStillReadsTheImmediateCharacter() {
    // The spacing rule must keep seeing the space itself, or we would add a
    // second one — the two rules read the same window for different reasons.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: " yesterday"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.rightIsSpace)))
    #expect(payloads.repairedText?.hasSuffix(" ") == false)
  }

  // MARK: - An unverifiable caret

  // MEASURED in Ghostty, 2026-07-25: the character count grows as the user
  // types (42 -> 179 -> 198) while `AXSelectedTextRange` stays pinned at 0. The
  // reported caret is not the insertion point at all, so the "right window" is
  // the TOP of the terminal's scrollback rather than the text after the cursor.
  //
  // With nothing to the left there is nothing to repair — the capital stays and
  // no leading space is added either way — so the only rules that could still
  // act are the two that read the right window. Both would then be acting on
  // text that is not next to the caret, and one of them DELETES a character the
  // user dictated. That is why this refuses instead of trusting one side.
  @Test("Nothing to the left means no contextual claim at all")
  func noLeftAnchorRefusesTheCandidate() {
    let payloads = CursorInsertionRepair.repair(
      text: "Hello there.",
      context: CursorInsertionRepair.CaretText(left: "", right: "the store is closed."),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(
      payloads.repairedText == nil,
      "a caret we cannot place must not produce a contextual candidate")
    #expect(payloads.candidateRules == [.refusedNoLeftAnchor])
    #expect(payloads.legacyText == "Hello there. ", "today's payload is unchanged")
  }

  @Test("The user's full stop survives a caret that cannot be placed")
  func trailingPeriodSurvivesAnUnplaceableCaret() {
    // The concrete Ghostty failure: dictating a finished sentence into a
    // terminal used to arrive with its full stop removed, because the rule that
    // drops a redundant period believed the scrollback's first line was sitting
    // just after the caret.
    let payloads = CursorInsertionRepair.repair(
      text: "Deploy the release now.",
      context: CursorInsertionRepair.CaretText(
        left: "", right: "Last login: Fri Jul 25 on ttys004"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    let delivered = payloads.repairedText ?? payloads.legacyText
    #expect(delivered.contains("now."), "the dictated full stop must survive")
    #expect(delivered == "Deploy the release now. ")
  }

  @Test("A line start is still a caret we cannot place")
  func lineStartAlsoRefuses() {
    // Same shape, honestly reached: the user pressed Return and dictated. There
    // is nothing to continue, so today's payload is already the right answer.
    let payloads = CursorInsertionRepair.repair(
      text: "Second thought.",
      context: CursorInsertionRepair.CaretText(left: "First thought.\n", right: "trailing text"),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText == nil)
    #expect(payloads.candidateRules == [.refusedNoLeftAnchor])
  }

  // MARK: - Language coverage

  /// Five words that are ordinary English lowercase words AND German nouns,
  /// which German capitalises mid-sentence without exception. Each one is a
  /// wrong-case defect an English-only rule would produce in the language spoken
  /// by the largest single share of our users, so they are the proof the gate is
  /// load-bearing rather than theoretical.
  static let germanNounCollisions = ["See", "Start", "Test", "Team", "Most"]

  @Test(
    "A word that is English-lowercase and a German noun is recased only in English",
    arguments: germanNounCollisions)
  func germanNounsKeepTheirCapital(_ word: String) {
    // The best case in this file, and #1922 changed only WHY it passes.
    //
    // It used to pass because German was not a casing language at all. German now
    // is one, so the capital is kept by the noun VETO instead — which is a real
    // improvement, because the old mechanism kept the capital on every German
    // word and this one keeps it on the nouns.
    //
    // The oracle AGREES these are ordinary English words, which is what the real
    // dictionary says and what the deleted 799-word list said too, and calls them
    // nouns, which is what `NLTagger` answers in German. The contract under test
    // is that the two languages disagree; the English arm must lowercase, or the
    // German arm proves nothing.
    let agrees = SeamCasingOracle(
      unavailableReason: nil,
      dictionaryVerdict: {
        Set(Self.germanNounCollisions.map { $0.lowercased() }).contains($0)
          ? .ordinary : .notOrdinary
      },
      isLearnedWord: { _ in false },
      isRecognizedName: { _, _ in false },
      isNoun: { _ in true })

    let english = CursorInsertionRepair.repair(
      text: "\(word) is fine.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], language: "en", oracle: agrees)
    #expect(
      english.candidateRules.contains(.lowercasedFirst),
      "\(word) must still be recased in English, or this test proves nothing")

    let german = CursorInsertionRepair.repair(
      text: "\(word) ist gut.",
      context: CursorInsertionRepair.CaretText(left: "Ich gehe zum ", right: ""),
      protectedWords: [], language: "de", oracle: agrees)
    #expect(german.repairedText?.hasPrefix(word) == true, "\(word) must keep its capital")
    #expect(german.candidateRules.contains(.caseSkipped(.nounInNounCapitalisingLanguage)))
    #expect(german.candidateRules.contains(.lowercasedFirst) == false)
  }

  @Test(
    "A language with no casing policy keeps the capital it was given",
    arguments: ["pl", "cs", "hu", "ro", "el", "uk", "ja", "zh"])
  func unsupportedLanguageIsNeverRecased(_ language: String) {
    // This case used to list de/fr/es/nl/it/pt/ru/sv/tr and assert that ALL of
    // them kept the capital, under the title "Only English is recased". #1922 is
    // precisely the change that gives those nine a rule of their own, so leaving
    // the list alone would have frozen the defect. The eleven are covered by
    // `CursorInsertionRepairLanguagePairingTests` and `SeamCasingPolicyTests`.
    //
    // What survives unchanged, and still matters, is the abstain half: a language
    // we have not measured must keep doing exactly what the app did before this
    // feature existed. `ja` and `zh` also stand for the unsegmented set, which
    // has never had a casing rule to lose.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.caseSkipped(.languageNotSupported)))
    #expect(payloads.repairedText?.contains("Store") == true)
  }

  @Test(
    "A language WITH a casing policy is recased, which is the other half of the same gate",
    arguments: ["en", "de", "fr", "es", "nl", "it", "pt", "ru", "sv", "tr", "da", "fi"])
  func supportedLanguageIsRecased(_ language: String) {
    // The two-way control. Without it, the case above is satisfied by a build
    // where NOTHING is ever recased — including English, which would be the
    // largest regression this change could possibly ship.
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(
      payloads.candidateRules.contains(.lowercasedFirst),
      "\(language) has a policy, so it must act")
    #expect(payloads.repairedText?.contains("store") == true)
  }

  @Test("Region variants resolve to their base language", arguments: ["en-US", "en_GB", "EN"])
  func englishVariantsStillRecase(_ language: String) {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the ", right: ""),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.lowercasedFirst))
  }

  @Test("An unknown language spaces the seam but never recases", arguments: [nil, "", "und"])
  func unknownLanguageSpacesButDoesNotRecase(_ language: String?) {
    let payloads = CursorInsertionRepair.repair(
      text: "Store today.",
      context: CursorInsertionRepair.CaretText(left: "I went to the", right: ""),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.leadingSpace))
    #expect(payloads.candidateRules.contains(.caseSkipped(.languageNotSupported)))
  }

  @Test(
    "A script that writes without spaces gets no space at either end",
    arguments: ["ja", "zh", "yue", "th", "lo", "my", "km"])
  func unsegmentedScriptsGetNoSpaces(_ language: String) {
    let payloads = CursorInsertionRepair.repair(
      text: "\u{4ECA}\u{65E5}\u{306F}\u{6674}\u{308C}",
      context: CursorInsertionRepair.CaretText(left: "\u{79C1}\u{306F}", right: ""),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.leadingSpace) == false)
    #expect(payloads.candidateRules.contains(.trailingSpace) == false)
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.unsegmentedScript)))
    #expect(payloads.repairedText?.hasPrefix(" ") == false)
    #expect(payloads.repairedText?.hasSuffix(" ") == false)
  }

  @Test("Korean spaces its words, so it keeps the seam space")
  func koreanKeepsItsSpacing() {
    let payloads = CursorInsertionRepair.repair(
      text: "\u{C548}\u{B155}\u{D558}\u{C138}\u{C694}",
      context: CursorInsertionRepair.CaretText(left: "\u{C81C}\u{AC00}", right: ""),
      protectedWords: [], language: "ko", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.leadingSpace))
    #expect(payloads.candidateRules.contains(.trailingSpace))
  }

  @Test("An unreadable caret context yields today's payload, spaced only for a spaced language")
  func fallbackFollowsWordSpacing() {
    // #3876: a script written without spaces gets no trailing ASCII space here either.
    for (language, expected) in [
      ("en", "Store today. "), ("de", "Store today. "), ("ja", "Store today."),
      (nil, "Store today. "),
    ] as [(String?, String)] {
      let payloads = CursorInsertionRepair.repair(
        text: "Store today.",
        context: nil,
        protectedWords: [], language: language, oracle: Self.prototypeOracle)
      #expect(payloads.legacyText == expected, "\(language ?? "nil")")
      #expect(payloads.repairedText == nil, "\(language ?? "nil")")
    }
  }

  // MARK: - Seam de-duplication (#1803)

  /// One helper so every de-duplication case reads as document + dictation.
  private static func seam(
    left: String, right: String = "", payload: String, language: String? = "en",
    protectedWords: Set<String> = []
  ) -> CursorInsertionRepair.PreparedPayloads {
    CursorInsertionRepair.repair(
      text: payload,
      context: CursorInsertionRepair.CaretText(left: left, right: right),
      protectedWords: protectedWords, language: language, oracle: Self.prototypeOracle)
  }

  @Test("The founder's reported case emits one word, not two")
  func founderCaseDropsTheDuplicate() {
    let payloads = Self.seam(left: "I want to go to the", payload: "The store is closed today.")
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
    #expect(
      "I want to go to the" + (payloads.repairedText ?? "")
        == "I want to go to the store is closed today. ")
  }

  @Test("Both the casing decision and the drop are reported, in order")
  func recordsCasingAndDropTogether() {
    let payloads = Self.seam(left: "I want to go to the", payload: "The store is closed today.")
    let names = payloads.candidateRules.map(\.telemetryName)
    #expect(names.contains("lowercased_first"))
    #expect(names.contains("dropped_duplicate_word"))
    // AppliedRule records decisions TAKEN, not only effects visible in the final
    // payload, so the casing result is not suppressed by the later deletion.
    #expect(
      names.firstIndex(of: "lowercased_first")! < names.firstIndex(of: "dropped_duplicate_word")!)
  }

  /// The r1 defect, frozen. Dropping BEFORE the casing rule would retarget
  /// casing onto the second word: `Store` is in the lexicon, so the payload
  /// would have shipped as `store` and a title or name would be corrupted.
  @Test("Dropping the duplicate does not retarget the casing rule onto the next word")
  func dropDoesNotRetargetCasing() {
    let payloads = Self.seam(left: "Send me the", payload: "The Store is ready.")
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
    #expect(payloads.repairedText == " Store is ready. ")
  }

  /// The r2 defect, frozen. Exactly one side supplies the seam separator.
  @Test(
    "Separator ownership never yields a double or a missing space",
    arguments: [
      ("go to the", "The store.", " store. "),
      ("go to the", " The store.", " store. "),
      ("go to the ", "The store.", "store. "),
      ("go to the ", " The store.", "store. "),
    ])
  func separatorOwnershipMatrix(left: String, payload: String, expected: String) {
    let payloads = Self.seam(left: left, payload: payload)
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord), "\(left)|\(payload)")
    #expect(payloads.repairedText == expected, "\(left)|\(payload)")
  }

  @Test("The whole whitespace run after the duplicate goes, not one character")
  func removesTheWholeWhitespaceRun() {
    let payloads = Self.seam(left: "go to the", payload: "The   store is ready.")
    #expect(payloads.repairedText == " store is ready. ")
  }

  @Test(
    "A newline on either side of the candidate refuses",
    arguments: [
      ("go to the", "\nThe store is ready."),
      ("go to the", "The\nstore is ready."),
      ("go to the\n   ", "The store is ready."),
      // Cloud review, PR #1804: the separator's FIRST character is horizontal
      // and the run then ends at a newline. Checking only the first character
      // deleted the token across a line break.
      ("go to the", "The \nstore is ready."),
      ("go to the", "The\t\nstore is ready."),
      ("go to the", "The  \n  store is ready."),
    ])
  func newlineRefusesTheDrop(left: String, payload: String) {
    let payloads = Self.seam(left: left, payload: payload)
    #expect(!payloads.candidateRules.contains(.droppedDuplicateWord), "\(left)|\(payload)")
  }

  @Test(
    "Refusals that protect the user's own text",
    arguments: [
      // Nothing may survive an empty payload — the guard the deleted
      // terminal-period rule never had.
      ("go to the", "The"),
      ("go to the", "The."),
      // Token shape: deleting here would strand punctuation.
      ("go to the", "\"The store is ready."),
      ("go to the", "(The store is ready."),
      ("go to the", "The, store is ready."),
      // A sentence boundary is not a seam; the repeat is deliberate.
      ("I went home.", "Home is where it is."),
      // A comma between the words means the user wrote something on purpose.
      ("go to the,", "The store is ready."),
      // Not a duplicate at all.
      ("go to the", "Store is ready."),
    ])
  func refusesWhereIntentIsUnclear(left: String, payload: String) {
    let payloads = Self.seam(left: left, payload: payload)
    #expect(!payloads.candidateRules.contains(.droppedDuplicateWord), "\(left)|\(payload)")
  }

  @Test("A left token that fills a CUT window is unproven, so it refuses")
  func truncatedLeftTokenRefuses() {
    // No boundary inside the window and no document-start evidence: what we hold
    // may be the tail of a longer word, and matching a suffix would delete a word
    // on false evidence.
    let payloads = Self.seam(left: "the", payload: "The store is ready.")
    #expect(!payloads.candidateRules.contains(.droppedDuplicateWord))
  }

  @Test("The same token IS complete when the window began at the document start")
  func documentStartMakesTheLeftTokenComplete() {
    // Byte-identical left window to the test above; only the provenance differs.
    // A short field — the user typed `the ` and dictates the rest — is a common
    // Slack and search-box case that refusing here would never fix.
    let payloads = CursorInsertionRepair.repair(
      text: "The store is ready.",
      context: CursorInsertionRepair.CaretText(
        left: "the ", right: "", leftReachesDocumentStart: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
    #expect(payloads.repairedText == "store is ready. ")
  }

  @Test("Document-start evidence defaults to absent, so an unaware caller refuses")
  func documentStartDefaultsToRefusing() {
    let payloads = CursorInsertionRepair.repair(
      text: "The store is ready.",
      context: CursorInsertionRepair.CaretText(left: "the ", right: ""),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(!payloads.candidateRules.contains(.droppedDuplicateWord))
  }

  @Test("Apostrophe shape does not hide a duplicate")
  func foldsApostrophesBeforeComparing() {
    let payloads = Self.seam(left: "I said don\u{2019}t", payload: "Don't worry about it.")
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
  }

  @Test("A repeated number is a duplicate like any other token")
  func dropsRepeatedNumber() {
    let payloads = Self.seam(left: "on page 5", payload: "5 is missing.")
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
  }

  @Test("A word character to the RIGHT of the caret does not block the rule")
  func rightSideWordCharacterStillReachesTheRule() {
    // Premise B, corrected: `isInsideWord` refuses only when BOTH immediate
    // sides continue a word. Here the immediate left is whitespace, so the
    // contextual rules run with a word character on the right.
    let payloads = Self.seam(left: "go to the ", right: "store", payload: "The store is ready.")
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
  }

  @Test("An unsegmented script has no word to de-duplicate")
  func unsegmentedScriptRefuses() {
    let payloads = Self.seam(
      left: "\u{4ECA}\u{65E5}\u{306F}", payload: "\u{4ECA}\u{65E5} \u{6674}\u{308C}",
      language: "ja")
    #expect(!payloads.candidateRules.contains(.droppedDuplicateWord))
  }

  @Test("Another spacing language de-duplicates the same way English does")
  func spacingLanguageDropsDuplicate() {
    // German: spacing is universal, casing is not. The drop is placement only,
    // so it fires while the capital is left alone.
    let payloads = Self.seam(left: "Ich gehe zum", payload: "Zum Bahnhof.", language: "de")
    #expect(payloads.candidateRules.contains(.droppedDuplicateWord))
    #expect(payloads.repairedText == " Bahnhof. ")
  }

  // MARK: - The seam a terminal hides (#1926)

  /// An oracle that recognises a name ONLY when the left context ends with a
  /// separator, which is how the real one behaves.
  ///
  /// MEASURED on `NLTagger` over six names whose caret sits directly after a
  /// word: FUSED (`...withMark said`) recognised 1 of 6, SEPARATED
  /// (`...with Mark said`) recognised 5. A terminal renders a row up to its last
  /// VISIBLE character, so the trailing space the user typed is not on screen
  /// and the fused reading is the one the repair would otherwise get.
  private static let seamSensitiveOracle = SeamCasingOracle(
    unavailableReason: nil,
    dictionaryVerdict: { ["mark", "with", "and", "now"].contains($0) ? .ordinary : .notOrdinary },
    isLearnedWord: { _ in false },
    isRecognizedName: { left, _ in left.last?.isWhitespace == true },
    isNoun: { _ in false })

  @Test("A terminal seam asks the SEPARATED reading too, so a name keeps its capital")
  func screenDerivedSeamProtectsAName() {
    let payloads = CursorInsertionRepair.repair(
      text: "Mark said he would help ",
      context: CursorInsertionRepair.CaretText(
        left: "I had a long conversation with", right: "",
        leftReachesDocumentStart: true, isScreenDerived: true),
      protectedWords: [], oracle: Self.seamSensitiveOracle)
    // Asserted on the RULE as well as the text. In a terminal Rule 1 is
    // disabled, so a kept capital leaves the payload byte-identical — and an
    // assertion of the form `repairedText?.hasPrefix("Mark") ?? true` would
    // then pass whether the name check ran or not.
    #expect(
      payloads.candidateRules.contains(.caseSkipped(.recognizedName)),
      "the separated reading must be what refuses, by name")
    #expect(payloads.repairedText == "Mark said he would help ", "and the capital survives")
  }

  @Test("Control: the FUSED reading alone would have lowered that name")
  func fusedReadingAloneWouldLowerTheName() {
    // Without this, the test above passes for a repair that never lowers
    // anything. Asking the oracle the way the code asked it BEFORE this change
    // — one question, fused — permits the lowering, so the capital that
    // survives above can only have come from the second reading.
    #expect(
      Self.seamSensitiveOracle.mayLower(
        word: "Mark", left: "I had a long conversation with",
        payload: "Mark said he would help") == nil,
      "the fused seam reads as an ordinary word, which is the whole defect")
    #expect(
      Self.seamSensitiveOracle.mayLower(
        word: "Mark", left: "I had a long conversation with ",
        payload: "Mark said he would help") != nil,
      "and the separated seam recognises the name")
  }

  @Test("An ordinary field never needed this, because Rule 1 already separates")
  func caretDerivedSeamIsAlreadySeparated() {
    // Why the defect is terminal-only. Everywhere else Rule 1 prepends the
    // seam space, so the FIRST reading is already the separated one — and the
    // second question is not asked at all.
    let payloads = CursorInsertionRepair.repair(
      text: "Mark said he would help ",
      context: CursorInsertionRepair.CaretText(
        left: "I had a long conversation with", right: "",
        leftReachesDocumentStart: true, isScreenDerived: false),
      protectedWords: [], oracle: Self.seamSensitiveOracle)
    #expect(payloads.repairedText == " Mark said he would help ")
  }

  @Test("An ordinary continuation in a terminal still lowers — the point of the feature")
  func screenDerivedOrdinaryWordStillLowers() {
    // The founder's actual traffic. If the extra reading refused these too, the
    // change would have bought a name at the cost of the whole feature.
    let payloads = CursorInsertionRepair.repair(
      text: "And now I dictate the rest ",
      context: CursorInsertionRepair.CaretText(
        left: "I want to test if this works", right: "",
        leftReachesDocumentStart: true, isScreenDerived: true),
      protectedWords: [],
      oracle: SeamCasingOracle(
        unavailableReason: nil,
        dictionaryVerdict: { ["and", "now"].contains($0) ? .ordinary : .notOrdinary },
        isLearnedWord: { _ in false },
        isRecognizedName: { _, _ in false },
        isNoun: { _ in false }))
    #expect(payloads.repairedText?.hasPrefix("and now") == true)
  }

  @Test("A wrapped tail cannot authorise deleting a dictated word")
  func cutLeftWindowRefusesTheSeamDelete() {
    // A wrapped row's first token may be the tail of a word split at the wrap,
    // so it is not a complete token and cannot match the payload's first word.
    // The terminal path used to claim every line reached the document start,
    // because `leftWindow.utf16.count == selectionLocation` is trivially true
    // when both come from the same string.
    let cut = Self.seamCut(left: "the", payload: "The store is closed today.", reaches: false)
    #expect(!cut.candidateRules.contains(.droppedDuplicateWord))

    let whole = Self.seamCut(left: "the", payload: "The store is closed today.", reaches: true)
    #expect(
      whole.candidateRules.contains(.droppedDuplicateWord),
      "two-way control: a window known to reach the start still de-duplicates")
  }

  private static func seamCut(
    left: String, payload: String, reaches: Bool
  ) -> CursorInsertionRepair.PreparedPayloads {
    CursorInsertionRepair.repair(
      text: payload,
      context: CursorInsertionRepair.CaretText(
        left: left, right: "", leftReachesDocumentStart: reaches, isScreenDerived: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
  }

  // MARK: - #2258 URL bar: Rule 1 (leading space) is deliberately UNCHANGED

  @Test(
    "A URL-bar continuation still gains a leading space — the settled answer after two review rounds"
  )
  func urlBarContinuationStillGainsLeadingSpace() {
    // Round 1 asked for a leading-space exception too, reasoning from a URL
    // continuation ("github.com/|" then "issues" should join with no space).
    // Round 2 found that unconditional suppression corrupts a SEARCH
    // continuation the same way ("best|" then "restaurants" becomes
    // "bestrestaurants"), because the address bar is both a URL field and a
    // search field and plain text cannot tell which one is being continued.
    // Merging two dictated words is worse than one avoidable space, and
    // leaving Rule 1 alone here is not a regression — it is exactly the
    // behavior that existed before #2258.
    let payloads = CursorInsertionRepair.repair(
      text: "issues",
      context: CursorInsertionRepair.CaretText(left: "github.com/", right: "", isURLBarField: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText == " issues")
    #expect(payloads.candidateRules.contains(.leadingSpace))
  }

  @Test("A URL-bar search-query continuation is not corrupted — the case round 2 caught")
  func urlBarSearchContinuationIsNotMerged() {
    let payloads = CursorInsertionRepair.repair(
      text: "restaurants",
      context: CursorInsertionRepair.CaretText(left: "best", right: "", isURLBarField: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    // The separator survives — never "bestrestaurants".
    #expect(payloads.repairedText == " restaurants")
    #expect(payloads.candidateRules.contains(.leadingSpace))
  }

  // MARK: - #2258 URL bar: no trailing space on the CANDIDATE, legacy stays context-free

  @Test("A URL bar's contextual candidate carries no trailing space, empty caret")
  func urlBarCandidateHasNoTrailingSpace() {
    let payloads = CursorInsertionRepair.repair(
      text: "github.com",
      context: CursorInsertionRepair.CaretText(left: "", right: "", isURLBarField: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText == "github.com")
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.browserAddressBar)))
    // `legacyText` is DELIBERATELY context-free (cloud review r3, PR #2272):
    // it is the safe fallback Services reaches for when a commit-boundary
    // revalidation finds the destination may no longer be the URL bar this
    // candidate was computed for, so it must never itself carry the
    // suppression — see `legacyPayload`'s own doc comment.
    #expect(payloads.legacyText == "github.com ")
  }

  @Test(
    "A URL bar suppresses the trailing space regardless of what follows the caret",
    arguments: ["", " ", ".", "x"])
  func urlBarSuppressesTrailingSpaceForEveryRightContext(_ right: String) {
    // The guard must be UNCONDITIONAL — checked ahead of the right-anchor
    // rules, not merely added as one more case of them. An ordinary field
    // would append a space for the last two arguments here. `left` ends in a
    // non-word character (a slash, as after a URL path segment) so a
    // word-character `right` cannot instead trip the separate mid-word
    // refusal — that refusal is its own case, in `CursorInsertionRepairTests`
    // generally, and is orthogonal to this guard.
    let payloads = CursorInsertionRepair.repair(
      text: "github.com",
      context: CursorInsertionRepair.CaretText(left: "/", right: right, isURLBarField: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText?.hasSuffix(" ") == false)
    #expect(payloads.candidateRules.contains(.trailingSpaceSkipped(.browserAddressBar)))
  }

  @Test(
    "A URL bar with residual right-side text and no left anchor refuses; legacy is unaffected",
    arguments: [".", "x"])
  func urlBarNoLeftAnchorRefusesAndLegacyIsPlain(_ right: String) {
    // Caret at the very start of the field with existing text after it (e.g.
    // an autocomplete suggestion) is refused by an earlier, URL-bar-agnostic
    // guard — `repair`'s own "nothing real to the left, something real to the
    // right" rule — before Rule 3 is ever reached. There is no candidate to
    // revalidate here, so `legacyText` is exactly what it always is.
    let payloads = CursorInsertionRepair.repair(
      text: "github.com",
      context: CursorInsertionRepair.CaretText(left: "", right: right, isURLBarField: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules == [.refusedNoLeftAnchor])
    #expect(payloads.repairedText == nil)
    #expect(payloads.legacyText == "github.com ")
  }

  @Test("A URL bar's legacy fallback is plain when the contextual candidate is refused")
  func urlBarLegacyFallbackIsPlainOnRefusal() {
    // Caret sits inside a word ("gith|ub.com", both sides real word
    // characters) — the contextual candidate is refused, so the caller falls
    // back to `legacyText`, which never carries the URL-bar exception. The
    // narrower cost this accepts (mid-word caret in a URL bar keeps its
    // space, same as before #2258) is deliberate — see `legacyPayload`.
    let payloads = CursorInsertionRepair.repair(
      text: "-",
      context: CursorInsertionRepair.CaretText(left: "gith", right: "ub.com", isURLBarField: true),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.candidateRules == [.refusedInsideWord])
    #expect(payloads.repairedText == nil)
    #expect(payloads.legacyText == "- ")
  }

  @Test("A non-URL-bar field is unaffected — regression pin")
  func nonURLBarFieldStillGetsTrailingSpace() {
    let payloads = CursorInsertionRepair.repair(
      text: "github.com",
      context: CursorInsertionRepair.CaretText(left: "", right: "", isURLBarField: false),
      protectedWords: [], language: "en", oracle: Self.prototypeOracle)
    #expect(payloads.repairedText == "github.com ")
    #expect(payloads.candidateRules.contains(.trailingSpace))
    #expect(payloads.legacyText == "github.com ")
  }

  @Test("legacyOnly is always context-free, even for a URL-bar caller")
  func legacyOnlyIsAlwaysPlain() {
    // The deadline-bypass path (#1946) bypasses `repair` entirely and has no
    // revalidation opportunity of its own — it inherits the same
    // context-free contract every other `legacyText` carries.
    let payloads = CursorInsertionRepair.legacyOnly(
      text: "github.com", reason: .languageNotSupported, language: "en")
    #expect(payloads.legacyText == "github.com ")
  }

  // MARK: - #3876: no trailing ASCII space for a script written without spaces

  /// Every language `LanguageTypes.isUnsegmentedScript` names, listed literally so a change
  /// to that list cannot quietly change what this test asserts.
  nonisolated static let unsegmentedLanguages = ["ja", "zh", "yue", "th", "lo", "my", "km"]

  @Test(
    "Today's payload adds no trailing space for an unsegmented language",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3876", "stray space after CJK"),
    arguments: unsegmentedLanguages)
  func legacyPayloadSkipsSpaceForUnsegmentedLanguage(_ language: String) {
    let text = "今日は晴れです。"
    // Smart Insertion off or no readable caret: `repair` is called with no context.
    let repaired = CursorInsertionRepair.repair(
      text: text, context: nil, protectedWords: [], language: language,
      oracle: Self.prototypeOracle)
    #expect(repaired.legacyText == text)
    // The deadline path.
    let deadline = CursorInsertionRepair.legacyOnly(
      text: text, reason: .repairDeadlineMissed, language: language)
    #expect(deadline.legacyText == text)
    // A refusal inside `repair` still hands back today's payload, now without the space.
    let refused = CursorInsertionRepair.repair(
      text: text,
      context: CursorInsertionRepair.CaretText(left: "", right: "明日"),
      protectedWords: [], language: language, oracle: Self.prototypeOracle)
    #expect(refused.repairedText == nil)
    #expect(refused.legacyText == text)
  }

  @Test(
    "A region-tagged unsegmented language also gets no trailing space",
    arguments: ["ja-JP", "zh-Hans", "zh-TW"])
  func legacyPayloadSkipsSpaceForRegionTag(_ language: String) {
    let payloads = CursorInsertionRepair.legacyOnly(
      text: "你好。", reason: .repairDeadlineMissed, language: language)
    #expect(payloads.legacyText == "你好。")
  }

  @Test(
    "Spaced and unknown languages keep today's trailing space",
    arguments: ["en", "de", "fr", "ko", "ru", "", nil] as [String?])
  func legacyPayloadKeepsSpaceForSpacedOrUnknownLanguage(_ language: String?) {
    let repaired = CursorInsertionRepair.repair(
      text: "Hello there.", context: nil, protectedWords: [], language: language,
      oracle: Self.prototypeOracle)
    #expect(repaired.legacyText == "Hello there. ")
    let deadline = CursorInsertionRepair.legacyOnly(
      text: "Hello there.", reason: .repairDeadlineMissed, language: language)
    #expect(deadline.legacyText == "Hello there. ")
  }

  @Test("Empty text: an unsegmented language stays empty, a spaced one gets one space")
  func emptyTextFollowsTheLanguage() {
    #expect(
      CursorInsertionRepair.repair(
        text: "", context: nil, protectedWords: [], language: "ja",
        oracle: Self.prototypeOracle
      ).legacyText == "")
    #expect(
      CursorInsertionRepair.repair(
        text: "", context: nil, protectedWords: [], language: "en",
        oracle: Self.prototypeOracle
      ).legacyText == " ")
    // contextualPayload's empty-text arm, reached with a readable caret.
    let ctx = CursorInsertionRepair.CaretText(left: "前の文。", right: "")
    #expect(
      CursorInsertionRepair.repair(
        text: "", context: ctx, protectedWords: [], language: "ja",
        oracle: Self.prototypeOracle
      ).repairedText == "")
    #expect(
      CursorInsertionRepair.repair(
        text: "", context: CursorInsertionRepair.CaretText(left: "Before. ", right: ""),
        protectedWords: [], language: "en", oracle: Self.prototypeOracle
      ).repairedText == " ")
  }
}
