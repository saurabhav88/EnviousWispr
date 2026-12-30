import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprServices
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #3147 PR4A: when these fail, the meeting dock grows past the 88 pt the transcript area is
/// laid out against (the transcript is pushed off screen), the transcript does not redraw when
/// View source or playback moves the highlight (the user loses where they are), or a summary
/// item offers View source the validator never accepted, or the left pane covers the page margin
/// and the transcript pane.
@MainActor
@Suite("Meeting after view parts", .tags(.productOutcome))
struct HistoryMeetingAfterViewTests {
  final class Silence: PlaybackWindowAudio, @unchecked Sendable {
    func window(startMs: Int, count: Int) throws -> [Float] {
      [Float](repeating: 0, count: count * 16)
    }
  }

  static func player(durationMs: Int = 90_000) -> MeetingPlaybackController {
    MeetingPlaybackController(
      media: .transcript(Silence()), durationMs: durationMs,
      output: MeetingPlaybackControllerTests.FakeOutput())
  }

  /// The notes owner as the after view consumes it; never a production implementation.
  final class FakeNotes: MeetingNotesAccessing {
    var document = MeetingNotesDocument(blocks: [])
    var revision = 0
    var applied: [MeetingNotesEdit] = []

    func snapshot(for meetingID: UUID) -> MeetingNotesSnapshot {
      MeetingNotesSnapshot(document: document, revision: revision, canEdit: true, saveState: .saved)
    }

    func apply(
      _ edit: MeetingNotesEdit, to meetingID: UUID, expectedRevision: Int, atMs: Int?
    ) -> Bool {
      guard expectedRevision == revision else { return false }
      applied.append(edit)
      revision += 1
      return true
    }

    func flush(_ meetingID: UUID) async -> Bool { true }
  }

  /// The reference owner with a structured summary but no validated source: what an edited,
  /// stale or unqualified summary looks like to the view.
  final class FakeReferences: MeetingSummaryReferencing {
    var summary: MeetingSummaryDocument?
    func document(for meetingID: UUID) -> MeetingSummaryDocument? { summary }
    func validatedSource(for itemID: UUID, meetingID: UUID) -> ValidatedMeetingSummarySource? {
      nil
    }
  }

  /// UAT (PR4A): a summary shown read-only (no validated structure, or out of date) drew its raw
  /// Markdown markers. It is drawn as headings, bullets and paragraphs instead.
  @Test("a read-only summary's lines become headings, bullets and paragraphs, markers removed")
  func readableBlocks() {
    let markdown = "\n## Overview\nThe report went out.\n\n\n## Key points\n- Budget *needs* review\n* Hiring plan\n#hashtag stays text\n  + Agenda today  \n\n"
    #expect(
      MeetingReadableSummary.readableBlocks(markdown) == [
        .heading("Overview"), .paragraph("The report went out."), .gap,
        .heading("Key points"), .bullet("Budget *needs* review"), .bullet("Hiring plan"),
        .paragraph("#hashtag stays text"), .bullet("Agenda today"),
      ])
    #expect(MeetingReadableSummary.readableBlocks("") == [])
  }

  @Test("task markers parse only inside task-list items and preserve non-task brackets", .bug("https://github.com/saurabhav88/EnviousWispr/issues/5738", "summary task checkboxes"))
  func taskMarkers() {
    let markdown = "[ ] Plain paragraph\n- [ ] Send **report**\n* [x] Approve budget\n+ [X] Ship v2\n-  [x] Double space\n- [note] Keep bullet\n- [ ]nospace"
    #expect(
      MeetingReadableSummary.readableBlocks(markdown) == [
        .paragraph("[ ] Plain paragraph"),
        .task(done: false, "Send **report**", lineIndex: 1),
        .task(done: true, "Approve budget", lineIndex: 2),
        .task(done: true, "Ship v2", lineIndex: 3),
        .task(done: true, "Double space", lineIndex: 4),
        .bullet("[note] Keep bullet"),
        .bullet("[ ]nospace"),
      ])
    #expect(MeetingAfterSummarySections.displayItem("[ ] Draft") == .task(done: false, "Draft"))
    #expect(MeetingAfterSummarySections.displayItem("[x] Done") == .task(done: true, "Done"))
    #expect(MeetingAfterSummarySections.displayItem("[X] Also done") == .task(done: true, "Also done"))
    #expect(MeetingAfterSummarySections.displayItem("[note] Note") == .bullet("[note] Note"))
  }

  @Test("summary credit requires a saved generated model summary with no unsaved edits")
  func summaryProviderCredit() {
    let inputs = SummaryInputs(
      transcriptSHA256: "t", notesRevision: 0, speakerNamesSHA256: "s", promptVersion: 1,
      providerID: "egM", configurationSHA256: "c")
    let generated = MeetingDocumentsManifest.Summary(
      sha256: "h", origin: .generated, inputs: inputs, writer: .model)
    let legacyWriter = MeetingDocumentsManifest.Summary(
      sha256: "h", origin: .generated, inputs: inputs, writer: nil)
    let edited = MeetingDocumentsManifest.Summary(
      sha256: "h", origin: .userEdited, inputs: inputs, writer: .model)
    let excerpts = MeetingDocumentsManifest.Summary(
      sha256: "h", origin: .generated, inputs: inputs, writer: .excerpts)
    let expected = MeetingAfterPresentation.summaryByLine(LLMProvider.egM.displayName)
    #expect(MeetingAfterPresentation.summaryProviderCredit(summary: generated, hasUnsavedEdit: false) == expected)
    #expect(MeetingAfterPresentation.summaryProviderCredit(summary: legacyWriter, hasUnsavedEdit: false) == expected)
    #expect(MeetingAfterPresentation.summaryProviderCredit(summary: edited, hasUnsavedEdit: false) == nil)
    #expect(MeetingAfterPresentation.summaryProviderCredit(summary: excerpts, hasUnsavedEdit: false) == nil)
    #expect(MeetingAfterPresentation.summaryProviderCredit(summary: generated, hasUnsavedEdit: true) == nil)
    #expect(MeetingAfterPresentation.summaryProviderCredit(providerID: nil) == nil)
    #expect(MeetingAfterPresentation.summaryProviderCredit(providerID: "unknown") == nil)
  }

  /// #4611 D10: the player is one card; it keeps one height whether it plays or says why nothing
  /// can play, so the panes above it never jump.
  @Test("the player card keeps one height, playing or not")
  func dockHeight() {
    let heights = [
      MeetingAfterPlayerBar.Content.player(Self.player()),
      .unavailable(.recordingDeleted), .unavailable(.nothingRecorded),
    ].map { content in
      NSHostingView(rootView: MeetingAfterPlayerBar(content: content).frame(width: 750))
        .fittingSize.height
    }
    #expect(Set(heights).count == 1, "heights: \(heights)")
  }

  @Test("the transcript redraws when the highlight or playback turn moves, and only then")
  func turnListEquality() {
    let turns = [
      Turn(
        id: "t1", speakerId: "mic:you", startMs: 0, endMs: 1_000, originalTextRange: 0..<2,
        wasPolished: false)
    ]
    let player = Self.player()
    func list(highlighted: String? = nil, active: String? = nil, player: MeetingPlaybackController?)
      -> MeetingAfterTurnList
    {
      MeetingAfterTurnList(
        rowID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, turns: turns,
        rawText: "hi", speakerNames: ["mic:you": "You"], player: player,
        renameSuggestions: .none, highlightedTurnID: highlighted, activeTurnID: active)
    }
    #expect(list(player: player) == list(player: player))
    #expect(list(highlighted: "t1", player: player) != list(player: player))
    #expect(list(active: "t1", player: player) != list(player: player))
    #expect(list(player: player) != list(player: Self.player()))
    #expect(list(player: nil) != list(player: player))
  }

  @Test("a summary item with no validated source offers no View source and no notes tag")
  func noGuessedSource() throws {
    let note = MeetingNoteBlock(startedAtMs: 2_000, text: "Send the brief")
    let notes = FakeNotes()
    notes.document = MeetingNotesDocument(blocks: [note])
    let references = FakeReferences()
    let item = MeetingSummaryItem(
      id: UUID(), text: "Send the brief",
      citations: [
        MeetingSummaryCitation(
          source: .note(blockID: note.id, textSHA256: "x"), quote: "Send the brief",
          rangeUTF16: 0..<14)
      ])
    // Candidate citations exist, but only the validator may turn them into a link.
    let sources = references.validatedSource(for: item.id, meetingID: UUID())?.sources ?? []
    #expect(
      MeetingAfterPresentation.sourceTarget(
        sources, visibleTurnIDs: [], noteBlockIDs: [note.id]) == nil)
    #expect(MeetingAfterPresentation.isFromNotes(sources) == false)
  }

  @Test("a summary shown without validated sources carries no link, whatever its Markdown says")
  func readableSummaryHasNoLinks() {
    let text = MeetingReadableSummary.readable(
      "Ship it. [View source](https://example.com) and **bold**\nNext line")
    #expect(text.runs.allSatisfy { $0.link == nil })
    #expect(String(text.characters) == "Ship it. View source and bold\nNext line")
    #expect(text.runs.allSatisfy { $0.font == nil })
  }

  /// #4506: Edit and Copy pushed the left pane over its margin and onto the transcript pane.
  @Test("the left pane's header shortens its buttons, then stacks them, and never gets wider")
  func leftHeaderStaysInsideItsPane() {
    // The short form is the taller one here, so the height tells which form was drawn.
    func header(offered: CGFloat, tabs: CGFloat, words: CGFloat, short: CGFloat) -> CGSize {
      let row = MeetingPaneHeaderLayout(spacing: 8, lineSpacing: 6) {
        Color.clear.frame(width: tabs, height: 37)
        ViewThatFits(in: .horizontal) {
          Color.clear.frame(width: words, height: 33)
          Color.clear.frame(width: short, height: 50)
        }
      }
      return NSHostingController(rootView: row).sizeThatFits(in: CGSize(width: offered, height: 500))
    }
    // English in a wide window, English at the default window, German at the default window.
    #expect(header(offered: 500, tabs: 208, words: 169, short: 120) == CGSize(width: 500, height: 37))
    #expect(header(offered: 379, tabs: 208, words: 169, short: 120) == CGSize(width: 379, height: 50))
    #expect(header(offered: 379, tabs: 298, words: 228, short: 167) == CGSize(width: 379, height: 76))
  }

  @Test("custom summary templates sheet lays out within its 620pt width")
  func templatesSheetLaysOutCleanly() {
    let defaults = TestDefaults.suite("templatesSheetLaysOutCleanly")
    let settings = SettingsManager(defaults: defaults)
    let view = MeetingSummaryTemplatesSheet().environment(settings)
    let size = NSHostingController(rootView: view).sizeThatFits(
      in: CGSize(width: 620, height: 800))
    #expect(size.width <= 621)
    #expect(size.height >= 310)
  }
}
