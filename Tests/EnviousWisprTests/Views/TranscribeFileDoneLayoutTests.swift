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
      layout.contains("if headerFixed { doneHeader(size, isLow:")
        && inside.contains("if !headerFixed { doneHeader(size) }")
        && transcript.contains(
          "if headerFixed { documentControls(size, diffs: diffs, showsChanges: !hasPictureAbove) } ScrollView"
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
    // The line about the cleanup leaves its place only while the picture stands there (#5634).
    #expect(
      transcript.contains(
        "let hasPictureAbove = headerFixed && !Self.doneShowsSide(pageWidth: size.width) && sound.showsVideo"
      ))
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
      (width: 858, height: 693, room: 360, wanted: .beside, unwanted: .beside),
      (width: 858, height: 693, room: 359.5, wanted: .none, unwanted: .none),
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
    isWanted: Bool = true, hasSpeakers: Bool = true
  ) -> TranscribeFileVideoPlace {
    .on(
      size, headerIsFixed: headerIsFixed, room: room, isWanted: isWanted, hasSpeakers: hasSpeakers,
      leastUnder: TranscribeFileVideoPlace.minimumTakeHeight)
  }

  @Test("without the speakers' card the column has room for the video in a lower window")
  func videoPlaceWithoutSpeakers() {
    let size = TranscribeFilePageSize(width: 858, height: 693)
    #expect(place(size, 316, hasSpeakers: false) == .beside)
    #expect(place(size, 315.5, hasSpeakers: false) == .none)
  }

  @Test("the heading takes its low form only for a video that has no place without it")
  func headingGivesWay() {
    var spare = TranscribeFileVideoSpare(heading: 40)
    #expect(!spare.needsHeading(316) && spare.needsHeading(315.5))
    spare.headingIsLow = true
    #expect(!spare.needsHeading(356) && spare.needsHeading(355.5))
  }

  @Test("while the heading scrolls with the words, no video stands over them; the column keeps it")
  func videoPlaceUnderAScrollingHeading() {
    let half = TranscribeFilePageSize(width: 514, height: 640)
    #expect(place(half, 500, headerIsFixed: false) == .none)
    let wide = TranscribeFilePageSize(width: 858, height: 560)
    #expect(place(wide, 400, headerIsFixed: false) == .beside)
  }

  @Test(
    "a button's longer words break into two lines where both are short",
    arguments: [
      ("Save cleaned as…", "Save\ncleaned as…"), ("Sichern unter…", "Sichern\nunter…"),
      ("Share…", "Share…"),
    ])
  func wordsInTwoLines(title: String, lines: String) {
    #expect(TranscribeFileShortButtons.inTwoLines(title) == lines)
  }

  /// The pages of 1440x840, 1100x760 and 756x850 windows, and of one 570 high, whose column is
  /// hardly higher than the video needs. A look at Marked up must not take the video away; over the
  /// words only a notice may, which needs its room.
  /// Up to three seconds: a real video file, a finished run and the whole page, because no smaller
  /// part can show that all of them fit together.
  @MainActor
  @Test(
    "Copy, Save as, Share and the player stay whole on the page, with a video and with a notice",
    arguments: [false, true])
  func controlsStayOnThePage(hasNotice: Bool) async throws {
    let page = try await DonePage(hasNotice: hasNotice, name: Self.longName)
    defer { page.close() }
    for (width, height) in [(1198.0, 773.0), (858, 693), (858, 503), (514, 783)] {
      page.window.setContentSize(CGSize(width: width, height: height))
      let isNarrow = width < 840
      for view in [FileImportCoordinator.DocumentView.cleaned, .markedUp, .cleaned] {
        page.coordinator.documentView = view
        if view == .markedUp {
          let isCompared = await settleUntilObserved { page.hasComparedWords }
          try #require(isCompared, "Marked up has nothing to count")
        }
        // The player's five, Copy, Save as, Share and the footer's two. With them stand who is
        // talking on a narrow page, and the video where the heading scrolls with the words.
        try await page.check(
          "\(width)x\(height) \(view)",
          expecting: isNarrow && !hasNotice || height == 503 ? 11 : 10,
          video: !(isNarrow && hasNotice))
        if !isNarrow {
          let (save, share) = try page.saveAndShare()
          #expect(save.width == share.width && share.width > 120, "\(save) \(share)")
        }
      }
    }
    let lostItsPlace = page.toldPlaces.drop { !$0 }.contains(false)
    #expect(lostItsPlace == hasNotice, "from one place to the other the answer stays yes")
    for isWanted in hasNotice ? [] : [false, true] {
      try page.pressVideoLink()
      try await page.check("wanted \(isWanted)", expecting: 11, video: isWanted)
      #expect(page.settings.transcribeFileShowsVideo == isWanted, "Hide and Show video")
      #expect(page.toldPlaces.last == isWanted)
    }
    #expect(page.videos.count == 1, "one picture through every size")
    // Wide, but too low for the video and the buttons under it.
    page.window.setContentSize(CGSize(width: 858, height: 443))
    let isLeftOut = await settleUntilObserved { !page.showsVideo && page.toldPlaces.last == false }
    #expect(isLeftOut, "\(page.toldPlaces)")
  }

  /// The controls outside the words and the column: on a wide page the player's five and the
  /// footer's two, because the column of a sound file scrolls as one.
  @MainActor
  @Test("a file with only sound has no picture, no place for one and no Show video")
  func soundFileHasNoVideo() async throws {
    let page = try await DonePage(hasNotice: false, name: "memo.m4a")
    defer { page.close() }
    for (width, height, count) in [(1198.0, 773.0, 7), (858, 693, 7), (514, 783, 11)] {
      page.window.setContentSize(CGSize(width: width, height: height))
      for isWanted in [false, true] {
        page.settings.transcribeFileShowsVideo = isWanted
        try await page.check("\(width)x\(height) \(isWanted)", expecting: count, video: false)
        #expect(!page.offersVideo && page.toldPlaces.last != true, "\(page.toldPlaces)")
      }
    }
  }

  /// A heading with this name takes one line more than the video leaves it, as every heading does
  /// in German, Spanish and French, so it has to give way.
  private static let longName = "NASA MAVEN pre-launch news conference, all questions, day two.mp4"

  /// The video is offered only after its first frame, which it has to get without being shown.
  @MainActor
  @Test("a half screen opened with its video hidden offers it, and a long heading gives way to it")
  func hiddenVideoIsOffered() async throws {
    let page = try await DonePage(
      hasNotice: false, name: Self.longName, size: CGSize(width: 514, height: 783),
      showsVideo: false)
    defer { page.close() }
    let isOffered = await settleUntilObserved { page.offersVideo }
    try #require(isOffered, "no Show video on the words")
    #expect(!page.showsVideo && !page.toldPlaces.contains(true), "a hidden video does not run")

    page.settings.transcribeFileShowsVideo = true
    try await page.check("shown", expecting: 11, video: true)
    #expect(!page.offersVideo)
    page.coordinator.noteSaveSucceeded(fileName: "conference.txt")
    try await page.check("saved", expecting: 11, video: true)
    let told = page.toldPlaces.count
    page.window.setContentSize(CGSize(width: 858, height: 693))
    try await page.check("beside", expecting: 10, video: true)
    page.window.setContentSize(CGSize(width: 514, height: 783))
    try await page.check("above again", expecting: 11, video: true)
    #expect(page.toldPlaces.count == told, "the picture rested on its way: \(page.toldPlaces)")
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
    #expect(try Self.member("func doneHeader(", in: source).contains("doneHeading("))
    #expect(try Self.member("func doneHeading(", in: source).contains("doneCredits(size)"))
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
  let host = NSHostingView(rootView: AnyView(EmptyView()))
  let window: NSWindow

  /// `hasNotice`: the speakers were not found, which the page says above the words.
  init(
    hasNotice: Bool, name: String = "call.mp4", size: CGSize = .zero, showsVideo: Bool = true
  ) async throws {
    let file =
      name.hasSuffix(".m4a")
      ? try await FileVideoFixture.write(name, .m4a, frames: 0)
      : try await FileVideoFixture.write(name)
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
    settings.transcribeFileShowsVideo = showsVideo
    window = NSWindow(
      contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered,
      defer: false)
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

  func check(_ state: String, expecting count: Int, video: Bool) async throws {
    let isSettled = await settleUntilObserved {
      self.problems(expecting: count).isEmpty && self.showsVideo == video
    }
    try #require(isSettled, "\(state): video \(showsVideo), \(problems(expecting: count))")
  }

  /// What is wrong with the controls that stay in place below the top of the words.
  func problems(expecting count: Int) -> [String] {
    guard let words else { return ["no words"] }
    let controls = controls.filter { $0.minY >= words.minY }
    var problems = controls.filter { !host.bounds.contains($0) }.map { "off the page: \($0)" }
    for (index, control) in controls.enumerated() {
      problems += controls.dropFirst(index + 1).filter(control.intersects)
        .map { "\(control) covers \($0)" }
    }
    if controls.count != count { problems.append("\(controls.count) controls, not \(count)") }
    return problems
  }

  /// Show video: the one small control that stands on the top of the words.
  var offersVideo: Bool {
    guard let words else { return false }
    return controls.contains { abs($0.maxY - words.minY) < 1 && $0.height < 40 }
  }

  /// A click on Hide or Show video, through the window as a person's click goes: the lowest small
  /// control over the words.
  func pressVideoLink() throws {
    let words = try #require(words)
    let link = try #require(
      controls.filter { $0.height < 40 && $0.maxY < words.minY + 1 }.max { $0.maxY < $1.maxY })
    // SwiftUI takes a press only in a window that is on, so this one is, far off every screen.
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.orderFrontRegardless()
    defer { window.orderOut(nil) }
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: type, location: host.convert(CGPoint(x: link.midX, y: link.midY), to: nil),
          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
          pressure: 1))
      window.sendEvent(event)
    }
  }

  /// The two buttons under Copy, in the column beside the words.
  func saveAndShare() throws -> (save: CGRect, share: CGRect) {
    let words = try #require(words)
    let column = controls.filter { $0.minX > words.maxX && $0.minY > words.minY }
      .sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    try #require(column.count > 2)
    return (column[1], column[2])
  }

  private var words: CGRect? {
    host.layoutSubtreeIfNeeded()
    return views(NSScrollView.self).map(place).min { $0.minX < $1.minX }
  }

  /// SwiftUI gives each control a view for its focus ring, so that is where they are read. A
  /// control inside a scroll view is not counted: it can be scrolled away.
  private var controls: [CGRect] {
    let scrolls = views(NSScrollView.self)
    return views(NSView.self)
      .filter { ring in
        "\(type(of: ring))".contains("FocusRingView")
          && !scrolls.contains { ring.isDescendant(of: $0) }
      }
      .map(place)
  }

  private func place(_ view: NSView) -> CGRect { view.convert(view.bounds, to: host) }

  private func views<V: NSView>(_ type: V.Type) -> [V] {
    func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
    return all(host).compactMap { $0 as? V }
  }
}
