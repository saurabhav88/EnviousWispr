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
/// `TranscribeFileDonePage.swift` and `TranscribeFileDoneSide.swift` for the shape the layout
/// depends on: one `ScrollView` around the document, with the player, the buttons and the footer
/// outside it, and the view switch in `documentControls` rather than in the heading. They render
/// nothing, so they cannot see whether the action row is on screen at 750 px; that is the page
/// picture (`TranscribeFilePageRender`) and the Live UAT row. What they DO catch is the cheap
/// regression: someone wraps the whole Done step in the page scroll again, or moves the player
/// into the scroll, and every behavioural test still passes because every control still works.
///
/// The same source-scan shape as `TranscribeFileButtonTreatmentTests`, for the same reason
/// that file gives: the suite has no layout instrument for placement.
@Suite("Transcribe a File Done layout (#2817 items 6 and 7)", .tags(.driftGuard))
struct TranscribeFileDoneLayoutTests {
  /// Derived from this file rather than the working directory: a relative path would scan
  /// whichever checkout happens to be current, and this repo routinely has four open.
  static func source(_ file: String = "TranscribeFileDonePage.swift") throws -> String {
    let url = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Views
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .deletingLastPathComponent()  // repo root
      .appendingPathComponent("Sources/EnviousWisprAppKit/Views/Settings/\(file)")
    return try String(contentsOf: url, encoding: .utf8)
  }

  /// The body of one member, found by its braces, with whitespace collapsed so a check does not
  /// depend on indentation. Throws when the member is gone, never a vacuous pass.
  static func member(_ declaration: String, in source: String) throws -> String {
    let start = try #require(source.range(of: declaration), "`\(declaration)` is gone")
    let opening = try #require(
      source.range(
        of: "some View\\s*\\{\\n", options: .regularExpression,
        range: start.upperBound..<source.endIndex))
    let body = source.index(opening.upperBound, offsetBy: -2)
    let end = try #require(closingBrace(of: source, openingAt: body))
    return squashed(String(source[body...end]))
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

  @Test("Done has one scroll of the document; the player, the buttons and the footer never move")
  func pageScrollAndDoneScroll() throws {
    let source = try Self.source()
    let constructions = source.components(separatedBy: "ScrollView {").count - 1
    #expect(constructions == 1, "expected 1 `ScrollView {` construction, found \(constructions)")

    let transcript = try Self.member("func doneTranscript(", in: source)
    let scroll = try #require(transcript.range(of: "ScrollView {"), "the document's scroll is gone")
    let end = try #require(
      Self.closingBrace(of: transcript, openingAt: transcript.index(before: scroll.upperBound)))
    let inside = String(transcript[scroll.upperBound..<end])
    #expect(inside.contains("doneDocument(size"), "Done's scroll must hold the document")
    for pinned in ["donePlayer(", "doneSlimActions(", "doneSide(", "doneFooter("] {
      #expect(!inside.contains(pinned), "\(pinned) scrolls away with a long document")
    }
    // The header appears twice on purpose: above the scroll when the window is tall, inside it
    // when short; both are decided by `doneHeaderIsFixed`.
    let layout = try Self.member("func doneLayout(", in: source)
    #expect(
      layout.contains("if headerFixed { doneHeader(size)")
        && inside.contains("if !headerFixed { doneHeader(size) }")
        && transcript.contains("if headerFixed { documentControls(size, diffs: diffs) } ScrollView")
        && inside.contains("if !headerFixed { documentControls(size, diffs: diffs) } doneDocument("),
      "the header must be fixed OR scroll with the document, decided by `doneHeaderIsFixed`")
    // Copy, Save and Share are on screen exactly once: beside the document or pinned under it.
    #expect(
      layout.contains("if showsSide { doneSide(sound) }")
        && layout.contains("if !showsSide { doneSlimActions(size, sound) }"))
    // The player is on screen at every size, before and after anything plays; only its form
    // depends on the page.
    #expect(layout.contains("headerFixed: headerFixed) donePlayer(size, sound) }"))
    // Done opens at the top; only the turn being heard moves it.
    #expect(source.components(separatedBy: "scrollTo(").count == 2)
    #expect(!source.contains("scrollPosition"))
    #expect(transcript.contains("MeetingFollowDriver("))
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
      (CGFloat(300), false, false),  // the 400-point window floor, less the step bar and footer
      (CGFloat(599), false, false),
      (CGFloat(600), false, true),
      (CGFloat(549), true, false),
      (CGFloat(595), true, true),  // the window as it first opens, with no slim row to fit
    ])
  func headerIsFixedOnlyWithRoom(height: CGFloat, showsSide: Bool, fixed: Bool) {
    #expect(
      TranscribeFileView.doneHeaderIsFixed(availableHeight: height, showsSide: showsSide) == fixed)
    #expect(TranscribeFileView.doneFixedHeaderMinimumHeight == 600)
  }

  /// The cards beside the document need a wide page (#5613); a narrower one pins the slim row.
  @Test(
    "the cards stand beside the document only on a wide page",
    arguments: [
      (CGFloat(508), false),  // the smallest window
      (CGFloat(839), false),
      (CGFloat(858), true),  // the window as it first opens
      (CGFloat(1_198), true),  // a 1440-point window
    ])
  func sideOnlyOnAWidePage(width: CGFloat, side: Bool) {
    #expect(TranscribeFileView.doneShowsSide(pageWidth: width) == side)
  }

  /// Near the smallest window the player's two rows would leave no line of the transcript in
  /// sight, so it is one line, with Play, or Locate original for a missing file, in the slim row.
  @Test("only a page both low and narrow gets the small player, with its button in the slim row")
  func smallPlayerOnlyNearTheSmallestWindow() throws {
    #expect(TranscribeFileView.donePlayerIsSmall(TranscribeFilePageSize(width: 508, height: 333)))
    #expect(!TranscribeFileView.donePlayerIsSmall(TranscribeFilePageSize(width: 578, height: 553)))
    #expect(
      !TranscribeFileView.donePlayerIsSmall(TranscribeFilePageSize(width: 1_198, height: 400)))
    let side = try Self.source("TranscribeFileDoneSide.swift")
    #expect(
      try Self.member("func doneSlimButtons(", in: side)
        .hasPrefix("{ if Self.donePlayerIsSmall(size) { doneSoundButton(sound,"))
    let button = try Self.member("func doneSoundButton(", in: side)
    #expect(button.contains("player.play()") && button.contains("doneLocateButton(sound)"))
  }

  /// `room`: the height of the column, or of the words where the page has no column.
  @Test(
    "the video stands beside the words, over them, or nowhere, and only over them can it be hidden",
    arguments: [
      // The page of a 1440x840 window and of the window as it first opens, 1100x760.
      (width: 1198, height: 773, room: 600, wanted: .beside, unwanted: .beside),
      (width: 858, height: 693, room: 340, wanted: .beside, unwanted: .beside),
      (width: 858, height: 693, room: 339.5, wanted: .none, unwanted: .none),
      // 756x850: 150 points of words have to stay under the 166 of the picture.
      (width: 514, height: 783, room: 316, wanted: .above, unwanted: .hidden),
      (width: 514, height: 783, room: 315.5, wanted: .none, unwanted: .none),
      // 750x400, with the small player.
      (width: 508, height: 333, room: 900, wanted: .none, unwanted: .none),
    ] as [Page])
  func videoPlace(_ page: Page) {
    let size = TranscribeFilePageSize(width: page.width, height: page.height)
    #expect(place(size, page.room) == page.wanted)
    #expect(place(size, page.room, isWanted: false) == page.unwanted)
  }

  typealias Page = (
    width: CGFloat, height: CGFloat, room: CGFloat, wanted: TranscribeFileVideoPlace,
    unwanted: TranscribeFileVideoPlace
  )

  private func place(
    _ size: TranscribeFilePageSize, _ room: CGFloat, headerIsFixed: Bool = true,
    isWanted: Bool = true
  ) -> TranscribeFileVideoPlace {
    .on(size, headerIsFixed: headerIsFixed, room: room, isWanted: isWanted)
  }

  @Test("while the heading scrolls with the words, no video stands over them; the column keeps it")
  func videoPlaceUnderAScrollingHeading() {
    let half = TranscribeFilePageSize(width: 514, height: 640)
    #expect(place(half, 500, headerIsFixed: false) == .none)
    let wide = TranscribeFilePageSize(width: 858, height: 560)
    #expect(place(wide, 400, headerIsFixed: false) == .beside)
  }

  /// The pinned slim row is Copy, Save as and Share; New transcription, which clears the page, is
  /// in the footer with its words, so it is never one icon among the harmless ones. "Change the
  /// polish" is beside it at every width, as an icon where its words do not fit.
  @Test("the footer keeps both its buttons at every width; the slim row keeps its icon fallback")
  func footerButtonsAndIconFallbacks() throws {
    let source = try Self.source()
    #expect(try Self.member("func donePage(", in: source).contains("doneFooter(size)"))
    let footers = try Self.member("func doneFooter(", in: source)
      .components(separatedBy: "pageFooter(size) {").dropFirst()
    #expect(footers.count == 4)
    for footer in footers {
      #expect(
        footer.contains("changePolishButton(") || footer.contains("doneIconLabel(\"sparkles\""))
      #expect(footer.contains("newTranscriptionButton("))
    }
    #expect(
      source.components(separatedBy: "changePolishButton(").count == 5,
      "\"Change the polish\" is drawn outside the footer")
    let side = try Self.source("TranscribeFileDoneSide.swift")
    #expect(side.contains("newTranscriptionButton") == false)
    for file in [source, side].map(Self.squashed) {
      #expect(
        !file.contains("doneIconLabel(\"arrow.up\"")
          && !file.contains("doneIconLabel( \"arrow.up\""),
        "New transcription is an icon again")
    }
    let slim = try Self.member("func doneSlimActions(", in: side)
    #expect(
      slim.contains("ViewThatFits(in: .horizontal)") && slim.contains("iconsOnly: false")
        && slim.contains("iconsOnly: true"))
    let buttons = try Self.member("func doneSlimButtons(", in: side)
    let save = try Self.member("func saveMenu(", in: side)
    #expect(
      buttons.contains("saveMenu(iconOnly: iconsOnly)")
        && save.contains("if iconOnly { doneIconLabel( \"square.and.arrow.down\""),
      "Save as keeps the icon fallback")
    #expect(
      buttons.contains("if iconsOnly { doneIconLabel( \"square.and.arrow.up\""),
      "Share keeps the icon fallback")
    let icon = try Self.member("func doneIconLabel(", in: side)
    #expect(
      icon.contains(".accessibilityLabel(title)") && icon.contains(".help(title)"),
      "icon-only buttons lost their names")
  }

  /// The view switch and the Timestamps switch are in `documentControls`, not in the heading. The
  /// row is one line while both fit and stacks when they do not (#5528).
  @Test("the view switch is at the top of the document's card, not in the heading")
  func viewSwitchIsOnItsOwnRow() throws {
    let source = try Self.source()
    let controls = try Self.member("func documentControls(", in: source)
    let picker = try Self.member("var documentViewPicker:", in: source)
    let timestamps = try Self.member("var timestampsSwitch:", in: source)
    // Each control keeps its own gate (cloud review of PR #2908): the row shows for turns OR
    // parts, the picker needs a cleaned version (#5613), the switch needs turns.
    #expect(
      controls.contains("if !coordinator.parts.isEmpty || coordinator.turns != nil {")
        && picker.contains("if coordinator.hasCleanedVersion {")
        && timestamps.contains("if coordinator.turns != nil { Toggle("),
      "the picker and the Timestamps switch must keep their separate gates")
    // Three layouts: one line, the changes under it, everything stacked. Each holds each control
    // once, and the stacked one lets the picker give way to the page's width.
    #expect(
      controls.contains("ViewThatFits(in: .horizontal)")
        && controls.components(separatedBy: "documentViewPicker").count == 4
        && controls.components(separatedBy: "timestampsSwitch").count == 4
        && controls.contains("{ documentViewPicker timestampsSwitch"),
      "the row must choose between one line and a stack, with one picker and one switch in each")
    #expect(
      source.components(separatedBy: "BrandedSegmentedPicker(").count == 2,
      "expected one segmented picker")
    #expect(!picker.contains(".fixedSize()"), "the picker cannot give way in the stacked layout")
    #expect(
      timestamps.contains("\"Timestamps\"") && !source.contains("\"Times\""),
      "the switch is named Timestamps, as in History (#5528)")
    let heading = try Self.member("func doneTitle(", in: source)
    let credits = try Self.member("func doneCredits(", in: source)
    for chips in [heading, credits] {
      #expect(!chips.contains("Picker") && !chips.contains("timestampsSwitch"))
    }
    // Who made the words, and that dictation did not change (#5414), are read above them.
    let header = try Self.member("func doneHeader(", in: source)
    #expect(header.contains("doneCredits(size)"))
    for fact in ["speechModelChip(", "polishCredit", "documentDate", "doneDictationLine"] {
      #expect(credits.contains(fact), "\(fact) is not under the heading")
    }
  }
}
