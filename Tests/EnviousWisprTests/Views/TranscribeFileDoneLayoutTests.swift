import AVFoundation
import AppKit
import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprStorage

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
/// Only `controlsStayOnThePage` (#5634) lays the real page out and reads where its controls are.
///
/// The same source-scan shape as `TranscribeFileButtonTreatmentTests`.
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
        && transcript.contains(
          "if headerFixed { documentControls(size, diffs: diffs, showsChanges: !changesScroll) } ScrollView"
        )
        && inside.contains("if !headerFixed { documentControls(size, diffs: diffs) } doneDocument("),
      "the header must be fixed OR scroll with the document, decided by `doneHeaderIsFixed`")
    // Copy, Save and Share are on screen exactly once: beside the document or pinned under it.
    #expect(
      layout.contains("if showsSide { doneSide(sound) }")
        && layout.contains("if !showsSide { doneSlimActions(size, sound) }"))
    // The player is on screen at every size, before and after anything plays; only its form
    // depends on the page.
    #expect(layout.contains("headerFixed: headerFixed) donePlayer(size, sound) }"))
    // The picture runs only while the page says that it has a place (#5634).
    #expect(
      layout.contains(
        ".onPreferenceChange(TranscribeFileVideoPlaceKey.self) { sound.hasVideoPlace = $0 }"))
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

  /// Under the 169 of the picture: a gap of 12, the card, and for the speakers another gap and 44.
  @Test(
    "the card under the video stays in place while a speaker can still be used below it",
    arguments: [
      (column: 393, take: 156, hasSpeakers: true, isPinned: true),
      (column: 392.5, take: 156, hasSpeakers: true, isPinned: false),
      // The message about a saved file makes the card higher.
      (column: 393, take: 185, hasSpeakers: true, isPinned: false),
      (column: 337, take: 156, hasSpeakers: false, isPinned: true),
      (column: 336.5, take: 156, hasSpeakers: false, isPinned: false),
    ] as [(column: CGFloat, take: CGFloat, hasSpeakers: Bool, isPinned: Bool)])
  func takeIsPinned(_ row: (column: CGFloat, take: CGFloat, hasSpeakers: Bool, isPinned: Bool)) {
    #expect(
      TranscribeFileVideoPlace.pinsTake(
        ofHeight: row.take, inColumn: row.column, gap: 12, hasSpeakers: row.hasSpeakers)
        == row.isPinned)
  }

  /// The pages of 1440x840, 1100x760 and 756x850 windows. A look at Marked up must not take the
  /// video away; over the words only a notice may, which needs its room.
  /// Up to three seconds: a real video file, a finished run and the whole page, because no smaller
  /// part can show that all of them fit together.
  @MainActor
  @Test(
    "Copy, Save as, Share and the player stay whole on the page, with a video and with a notice",
    arguments: [false, true])
  func controlsStayOnThePage(hasNotice: Bool) async throws {
    let page = try await DonePage(hasNotice: hasNotice)
    defer { page.close() }
    func check(_ state: String, expecting count: Int, video: Bool) async throws {
      let isSettled = await settleUntilObserved {
        page.problems(expecting: count).isEmpty && page.showsVideo == video
      }
      try #require(
        isSettled, "\(state): video \(page.showsVideo), \(page.problems(expecting: count))")
    }
    for (width, height) in [(1198.0, 773.0), (858, 693), (514, 783)] {
      page.window.setContentSize(CGSize(width: width, height: height))
      let isNarrow = width < 840
      for view in [FileImportCoordinator.DocumentView.cleaned, .markedUp, .cleaned] {
        page.coordinator.documentView = view
        if view == .markedUp {
          let isCompared = await settleUntilObserved { page.hasComparedWords }
          try #require(isCompared, "Marked up has nothing to count")
        }
        // The player's five, Copy, Save as, Share and the footer's two; who is talking stands
        // with them only on a narrow page.
        try await check(
          "\(width) \(view)", expecting: isNarrow && !hasNotice ? 11 : 10,
          video: !(isNarrow && hasNotice))
      }
    }
    let lostItsPlace = page.toldPlaces.drop { !$0 }.contains(false)
    #expect(lostItsPlace == hasNotice, "from one place to the other the answer stays yes")
    for isWanted in hasNotice ? [] : [false, true] {
      page.settings.transcribeFileShowsVideo = isWanted
      try await check("wanted \(isWanted)", expecting: 11, video: isWanted)
      #expect(page.toldPlaces.last == isWanted)
    }
    #expect(page.videos.count == 1, "one picture through every size")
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

/// Done for a video that has just been transcribed, laid out in a window that is never shown.
@MainActor
private final class DonePage {
  let coordinator: FileImportCoordinator
  let settings: SettingsManager
  /// What the page said about a place for its picture, each time that changed.
  private(set) var toldPlaces: [Bool] = []
  private(set) var videos: Set<ObjectIdentifier> = []
  private let host = NSHostingView(rootView: AnyView(EmptyView()))
  let window: NSWindow

  /// `hasNotice`: the speakers were not found, which the page says above the words.
  init(hasNotice: Bool) async throws {
    let file = try await FileVideoFixture.write("call.mp4")
    let history = TranscriptCoordinator(
      store: TranscriptStore(directory: file.deletingLastPathComponent().appending(path: "history"))
    )
    let words = "Good evening, um, everyone. Thank you, um, all."
    var timings: [ASRWordTiming] = []
    for word in words.split(separator: " ") {
      let start = word.startIndex.utf16Offset(in: words)
      let ms = timings.count * 400
      timings.append(
        ASRWordTiming(
          word: String(word), range: start..<start + word.utf16.count, startMs: ms,
          endMs: ms + 350))
    }
    let speakers = [("1", 0), ("2", 1_600)].map {
      SpeakerSegment(speakerId: $0.0, startMs: $0.1, endMs: $0.1 + 1_600, quality: 1)
    }
    coordinator = FileImportCoordinator(
      decode: { _ in
        AudioFileDecoder.Decoded(
          samples: Array(repeating: 0.1, count: 51_200), seconds: 3.2, byteCount: 1_000,
          codec: "AAC", sampleRate: 44_100, channelCount: 1)
      },
      transcribe: { [timings] _, _, _, _ in
        ASRResult(
          text: words, language: "en", duration: 3.2, processingTime: 1, backendType: .parakeet,
          wordTimings: timings,
          wordTimingCoverage: .init(timed: timings.count, total: timings.count))
      },
      speakerLabeler: { _, _ in
        hasNotice ? .failed(.modelsUnavailable) : .labeled(count: 2, segments: speakers)
      },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      beginRun: { _ in
        .init(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne, ollamaModel: nil,
          polishModel: "eg-1", backendType: .parakeet)
      },
      saveToHistory: { try await history.saveAndShow($0) },
      updateHistoryRow: { try await history.updateExistingRow($0) },
      mergeSpeakerFields: { id, _, analysis, turns in
        try await history.mergeSpeakerFields(id: id, analysis: analysis, turns: turns)
      },
      currentHistoryRow: { history.currentRow(id: $0) },
      historyRowExists: { history.hasRow(id: $0) },
      processParts: { pieces, _, emit in
        for (index, piece) in pieces.enumerated() {
          let clean = piece.replacingOccurrences(of: "um, ", with: "")
          guard emit(index, .init(text: piece, polishedText: clean)) else { return }
        }
      })
    let (home, _, meetings) = try SettingsMapRenderingTests.meetingsEnvironment()
    settings = home.settings
    window = NSWindow(
      contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    host.rootView = meetings(
      AnyView(
        TranscribeFileView()
          .onPreferenceChange(TranscribeFileVideoPlaceKey.self) { [weak self] value in
            MainActor.assumeIsolated { self?.toldPlaces.append(value) }
          }
          .environment(coordinator).environment(history)
          .environment(ImportedSources(coordinator: history, arbiter: PlaybackArbiter()))
          .transaction { $0.disablesAnimations = true }))

    let run = coordinator
    run.choose(url: file)
    let isChosen = await settleUntilObserved { run.step == .setUp }
    try #require(isChosen, "the file is not ready to start")
    run.start()
    let isDone = await settleUntilObserved {
      run.step == .done && run.isSavedToHistory
        && (hasNotice ? run.speakerNoticeReason == .failed : run.turns?.isEmpty == false)
    }
    try #require(isDone, "the file is not done")
  }

  func close() {
    window.close()
    coordinator.stop()
  }

  var hasComparedWords: Bool {
    coordinator.turns == nil
      ? coordinator.markedUp != nil : coordinator.turnDiffs?.isEmpty == false
  }

  var showsVideo: Bool {
    let layers = views(TranscribeFileVideoLayerView.self).filter { $0.frame.height > 0 }
      .flatMap { $0.layer?.sublayers ?? [] }
    videos.formUnion(layers.map { ObjectIdentifier($0) })
    return !layers.isEmpty
  }

  /// What is wrong with the controls that stay in place below the top of the words. SwiftUI gives
  /// each control a view for its focus ring, so that is where they are read. A control inside a
  /// scroll view is not counted: it can be scrolled away.
  func problems(expecting count: Int) -> [String] {
    host.layoutSubtreeIfNeeded()
    let scrolls = views(NSScrollView.self)
    guard let words = scrolls.map(place).min(by: { $0.minX < $1.minX }) else { return ["no words"] }
    let controls = views(NSView.self)
      .filter { ring in
        "\(type(of: ring))".contains("FocusRingView")
          && !scrolls.contains { ring.isDescendant(of: $0) }
      }
      .map(place).filter { $0.minY >= words.minY }
    var problems = controls.filter { !host.bounds.contains($0) }.map { "off the page: \($0)" }
    for (index, control) in controls.enumerated() {
      problems += controls.dropFirst(index + 1).filter(control.intersects)
        .map { "\(control) covers \($0)" }
    }
    if controls.count != count { problems.append("\(controls.count) controls, not \(count)") }
    return problems
  }

  private func place(_ view: NSView) -> CGRect { view.convert(view.bounds, to: host) }

  private func views<V: NSView>(_ type: V.Type) -> [V] {
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    return all(host).compactMap { $0 as? V }
  }
}
