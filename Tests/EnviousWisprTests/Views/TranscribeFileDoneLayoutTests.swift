import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2817 items 6 and 7: on Done the document owns the scroll, and the view switch sits on
/// its own row above it at the regular control size.
///
/// The founder, on the Ariana Grande run (2026-09-13): "Copy everything, Save as and Share
/// are hidden at the bottom of the transcript, so unless you scroll all the way down you
/// can't see it. We need to make the transcript its own box separate from the action
/// buttons at the bottom." The wizard's page scrolled as one piece, so a 200-turn document
/// put the action row pages away.
///
/// **What these checks are, and what they are NOT.** They scan the SOURCE of
/// `TranscribeFileView.swift` for the shape the layout depends on: two `ScrollView`
/// constructions, one for the five page steps and one holding `doneDocument` inside
/// `doneLayout`, and the segmented picker living in `documentControls` rather than among the
/// header chips. They render nothing, so they cannot see whether the action row is on screen
/// at 750 px; that is the Live UAT row (scroll the 48-minute document to its end and confirm
/// the four buttons never moved). What they DO catch is the cheap regression: someone wraps
/// the whole Done step in the page scroll again, or drops the picker back into the chip run,
/// and every behavioural test still passes because every control still works.
///
/// The same source-scan shape as `TranscribeFileButtonTreatmentTests`, for the same reason
/// that file gives: the suite has no layout instrument for placement.
@Suite("Transcribe a File Done layout (#2817 items 6 and 7)", .tags(.driftGuard))
struct TranscribeFileDoneLayoutTests {
  /// Derived from this file rather than the working directory: a relative path would scan
  /// whichever checkout happens to be current, and this repo routinely has four open.
  static var viewSource: String? {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Views
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
      .appendingPathComponent("Sources/EnviousWisprAppKit/Views/Settings/TranscribeFileView.swift")
    return try? String(contentsOf: url, encoding: .utf8)
  }

  /// The text of one `private var <name>: some View {` body, from its declaration to the
  /// next member declaration at the same indentation. `nil` when the member is gone, which
  /// each row reports as a failure rather than a vacuous pass.
  static func member(_ name: String, in source: String) -> String? {
    guard let start = source.range(of: "private var \(name): some View {") else { return nil }
    let rest = source[start.upperBound...]
    // The next declaration at two-space indentation ends the member. Doc comments and
    // attributes on the following member begin with the same indent, so any of these closes it.
    let terminators = [
      "\n  private var ", "\n  private func ", "\n  @ViewBuilder\n", "\n  /// ", "\n  // MARK: ",
    ]
    let end =
      terminators
      .compactMap { rest.range(of: $0)?.lowerBound }
      .min() ?? rest.endIndex
    return String(rest[..<end])
  }

  /// The index of the `}` that closes the `{` at `open`, or `nil` when the braces do not
  /// balance before the end of `text`.
  static func closingBrace(of text: String, openingAt open: String.Index) -> String.Index? {
    guard text[open] == "{" else { return nil }
    var depth = 0
    var i = open
    while i < text.endIndex {
      switch text[i] {
      case "{": depth += 1
      case "}":
        depth -= 1
        if depth == 0 { return i }
      default: break
      }
      i = text.index(after: i)
    }
    return nil
  }

  @Test("the scanner can see its subject")
  func theScannerCanSeeItsSubject() {
    let source = Self.viewSource
    #expect(source != nil, "TranscribeFileView.swift is unreadable, so the rows below are vacuous")
    #expect(
      source.flatMap { Self.member("doneLayout", in: $0) } != nil,
      "`doneLayout` is gone, so the checks below no longer mean anything")
  }

  /// One page scroll for the five steps.
  @Test("the page scroll is for the five steps, and Done's scroll holds the document")
  func pageScrollAndDoneScroll() {
    guard let source = Self.viewSource else { return }
    let constructions = source.components(separatedBy: "ScrollView {").count - 1
    #expect(constructions == 2, "expected 2 `ScrollView {` constructions, found \(constructions)")

    guard let stepPage = Self.member("stepPage", in: source),
      let doneLayout = Self.member("doneLayout", in: source)
    else {
      Issue.record("`stepPage` or `doneLayout` is gone")
      return
    }
    #expect(stepPage.contains("ScrollView {"), "the five page steps lost their scroll")
    guard let scroll = doneLayout.range(of: "ScrollView {"),
      let actions = doneLayout.range(of: "doneActions("),
      let blockEnd = Self.closingBrace(
        of: doneLayout, openingAt: doneLayout.index(before: scroll.upperBound))
    else {
      Issue.record("Done's ScrollView, its closing brace, or its action row is gone")
      return
    }
    // The ScrollView's BODY is the text up to its matching brace (found by brace matching,
    // never by slicing to the first `doneActions`: that slice could never contain the word it
    // was asserting the absence of; found by the #2906 night battery).
    let inside = Self.squashed(String(doneLayout[scroll.upperBound..<blockEnd]))
    let flat = Self.squashed(doneLayout)
    #expect(inside.contains("doneDocument"), "Done's scroll must hold the document")
    // The action row is drawn once, after the scroll as a sibling, pinned; a short window gets
    // the slim one.
    #expect(
      actions.lowerBound > blockEnd && !inside.contains("doneActions")
        && flat.components(separatedBy: "doneActions(").count == 2
        && flat.contains("doneActions(slim: slim)"),
      "the action row must be drawn exactly once, pinned, after the scroll, never inside it")
    // The header appears twice on purpose: above the scroll when the window is tall, inside it
    // when short; both are decided by `doneHeaderIsFixed`. The scroll never moves by itself.
    #expect(
      flat.contains("if headerFixed { doneFixedTop }")
        && inside.contains("if !headerFixed { doneFixedTop }"),
      "the header must be fixed OR scroll with the document, decided by `doneHeaderIsFixed`")
    #expect(!flat.contains("scrollTo") && !flat.contains("scrollPosition"), "Done opens at the top")
  }

  /// Whitespace runs collapsed to one space, so a check does not depend on indentation.
  static func squashed(_ text: String) -> String {
    text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
  }

  /// The threshold is a pure rule: a short window scrolls the header with the document so
  /// the action row can never be pushed off the bottom (Codex, review round 1).
  @Test(
    "the header is fixed only when the layout has room for it",
    arguments: [
      (CGFloat(300), false),  // the 400-point window floor, less the step bar and footer
      (CGFloat(599), false),
      (CGFloat(600), true),
      (CGFloat(650), true),  // a 750-point window, the size the evidence screenshots use
    ])
  func headerIsFixedOnlyWithRoom(height: CGFloat, fixed: Bool) {
    #expect(TranscribeFileView.doneHeaderIsFixed(availableHeight: height) == fixed)
    #expect(TranscribeFileView.doneFixedHeaderMinimumHeight == 600)
  }

  /// Same threshold as the header: a short window pins the slim action row.
  @Test(
    "the slim action row is used only in a short window",
    arguments: [
      (CGFloat(300), true),  // 750x440, the smallest window
      (CGFloat(599), true),
      (CGFloat(600), false),
      (CGFloat(650), false),  // 1100x760
    ])
  func slimOnlyInAShortWindow(height: CGFloat, slim: Bool) {
    #expect(TranscribeFileView.doneUsesSlimActions(availableHeight: height) == slim)
  }

  /// A short window pins only Copy, Save as and Share with their words; New transcription,
  /// with its words, scrolls after the transcript, with or without the dictation line.
  @Test("the slim row holds no New transcription; it scrolls after the transcript")
  func newTranscriptionScrollsInAShortWindow() {
    guard let source = Self.viewSource,
      let buttons = source.range(of: "private func doneButtons(style: DoneButtonStyle)"),
      let tail = Self.member("doneDictationTail", in: source),
      let layout = Self.member("doneLayout", in: source)
    else {
      Issue.record("`doneButtons`, `doneDictationTail` or `doneLayout` is gone")
      return
    }
    let rest = source[buttons.upperBound...]
    let end = rest.range(of: "\n  /// The \"Dictation still uses\"")?.lowerBound ?? rest.endIndex
    let body = Self.squashed(String(rest[..<end]))
    #expect(
      body.contains("if style == .spread || style == .wrapped {")
        && body.contains("newTranscriptionButton"),
      "New transcription must be drawn only in the full action box styles")
    #expect(!body.contains("doneIconLabel(\"arrow.up\""), "New transcription is an icon again")
    #expect(
      body.contains("doneIconLabel( \"square.and.arrow.down\"")
        && body.contains("shareButton(iconOnly: style == .slimIcons)"),
      "Save as and Share keep the icon fallback")
    #expect(body.contains(".accessibilityLabel("), "icon-only buttons lost their VoiceOver names")
    #expect(Self.squashed(layout).contains("if slim { doneDictationTail }"))
    // Outside the `if let`, so it shows with no dictation line too.
    #expect(Self.squashed(tail).contains("} newTranscriptionButton }"))
    // Every slim style is without New transcription: the pinned row is Copy, Save as, Share.
    let actions = Self.squashed(
      source[
        (source.range(of: "private func doneActions(slim:")?.lowerBound ?? source.startIndex)...
      ].prefix(1800).description)
    #expect(
      actions.contains("doneButtons(style: .slim) }")
        && actions.contains("doneButtons(style: .slimIcons) }"))
  }

  /// `body` routes Done to its own layout; the page scroll never draws it.
  @Test("body sends Done to doneLayout and every other step to the page scroll")
  func bodyRoutesDoneToItsOwnLayout() {
    guard let source = Self.viewSource else { return }
    #expect(
      source.contains(
        "if coordinator.step == .done {\n        doneLayout\n      } else {\n        stepPage\n      }"
      ),
      "the step routing in `body` changed shape")
    guard let stepPage = Self.member("stepPage", in: source) else { return }
    #expect(
      stepPage.contains("case .done: EmptyView()"),
      "the page scroll must not draw Done; it belongs to `doneLayout`")
  }

  /// The segmented control and the Timestamps switch are in `documentControls`, regular size,
  /// and not among the chips. The row is one line while both fit and stacks (#5528).
  @Test("the view switch is on its own row at regular size, not in the chip run")
  func viewSwitchIsOnItsOwnRow() {
    guard let source = Self.viewSource else { return }
    let pickers = source.components(separatedBy: ".pickerStyle(.segmented)").count - 1
    #expect(pickers == 1, "expected one segmented picker, found \(pickers)")

    guard let controls = Self.member("documentControls", in: source),
      let picker = Self.member("documentViewPicker", in: source),
      let timestamps = Self.member("timestampsSwitch", in: source),
      let metadata = Self.member("doneMetadata", in: source)
    else {
      Issue.record("`documentControls`, its picker or switch, or `doneMetadata` is gone")
      return
    }
    #expect(picker.contains("Picker(\n        \"View\""), "the picker left `documentViewPicker`")
    // Each control keeps its own gate (cloud review of PR #2908): the row shows for turns OR
    // parts, the picker needs parts, the switch needs turns.
    #expect(
      controls.contains("if !coordinator.parts.isEmpty || coordinator.turns != nil {")
        && picker.contains("if !coordinator.parts.isEmpty {")
        && timestamps.contains("if coordinator.turns != nil {\n      Toggle("),
      "the picker and the Timestamps switch must keep their separate gates")
    // One row when both fit, the switch under the picker when they do not; each control is
    // built once and used by both layouts.
    #expect(
      controls.contains("ViewThatFits(in: .horizontal)")
        && controls.components(separatedBy: "documentViewPicker").count == 3
        && controls.components(separatedBy: "timestampsSwitch").count == 3,
      "the row must choose between one line and a stack, using one picker and one switch")
    #expect(
      picker.contains(".controlSize(.regular)") && timestamps.contains(".controlSize(.regular)"),
      "a control left the regular size")
    #expect(!picker.contains(".fixedSize()"), "the picker takes its natural width")
    #expect(
      timestamps.contains("\"Timestamps\"") && !source.contains("\"Times\""),
      "the switch is named Timestamps, as in History (#5528)")
    #expect(!metadata.contains("Picker("), "the picker is back among the header chips")
    #expect(!metadata.contains("Toggle("), "the Timestamps switch is back among the header chips")

    guard let top = Self.member("doneFixedTop", in: source) else { return }
    #expect(
      top.hasSuffix("documentControls\n  }\n") || top.contains("documentControls\n  }"),
      "`documentControls` must be the last thing above the document")
  }

  /// #3399: the note and both buttons share a line only while they fit at their own sizes. A
  /// source scan, like its siblings: it cannot see the 578 pt page, so the Live UAT row is the
  /// refusal screen at the 820 pt window. It does catch the cheap regression of the note, Back
  /// and Try again going back into one plain `HStack` that squeezes the buttons.
  @Test("the action row stacks the note above the buttons when they do not fit (#3399)")
  func actionRowAdaptsToNarrowWidths() {
    guard let source = Self.viewSource else { return }
    guard let start = source.range(of: "private func actionRow(") else {
      Issue.record("`actionRow` is gone")
      return
    }
    let rest = source[start.upperBound...]
    let end = rest.range(of: "\n  // MARK: ")?.lowerBound ?? rest.endIndex
    let row = String(rest[..<end])
    #expect(row.contains("ViewThatFits(in: .horizontal)"), "the row no longer adapts to its width")
    #expect(row.contains(".fixedSize()"), "the buttons can be squeezed below their own size again")
    #expect(
      row.contains("VStack(alignment: .leading, spacing: 10)"),
      "the narrow layout lost its note-above-buttons stack")
  }
}
