import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// The video on History's transcript page (#5655).
///
/// When these fail, the words jump while someone starts to read them, a file with only sound has a
/// black hole beside its words, or a window that has room for the video does not show it.
@MainActor
@Suite("History transcript video (#5655)", .tags(.productOutcome))
struct HistoryTranscriptVideoTests {
  typealias Page = (
    width: CGFloat, height: CGFloat, room: CGFloat, hasSpeakers: Bool,
    place: TranscribeFileVideoPlace
  )

  /// `room`: the height of the pane, or of its words where the page has no column.
  @Test(
    "the video stands beside the words, over them, or nowhere",
    arguments: [
      // The page of the window as it first opens, 1100x760.
      (width: 858, height: 732, room: 520, hasSpeakers: true, place: .beside),
      // Wide and low: the picture with a line of who is talking under it, or the picture alone.
      (width: 1198, height: 420, room: 225, hasSpeakers: true, place: .beside),
      (width: 1198, height: 420, room: 224.5, hasSpeakers: true, place: .none),
      (width: 1198, height: 420, room: 181, hasSpeakers: false, place: .beside),
      // A transcript's own window as it first opens, and the smallest main window.
      (width: 720, height: 612, room: 330, hasSpeakers: true, place: .above),
      (width: 508, height: 372, room: 900, hasSpeakers: true, place: .none),
    ] as [Page])
  func place(_ page: Page) {
    #expect(
      TranscribeFileVideoPlace.on(
        TranscribeFilePageSize(width: page.width, height: page.height), headerIsFixed: true,
        room: page.room, isWanted: true, hasSpeakers: page.hasSpeakers, leastUnder: 0)
        == page.place)
  }

  typealias File = (
    name: String?, source: HistoryTranscriptPresentation.SourceLine,
    video: FileVideoFollower.Status?, keeps: Bool
  )

  @Test(
    "the video's place is kept only while a file with a video's name is still being checked",
    arguments: [
      ("call.mp4", .checking, nil, true), ("call.MOV", .plays, nil, true),
      ("call.mp4", .plays, .checking, true), ("call.mp4", .plays, .showing, false),
      ("call.mp4", .plays, FileVideoFollower.Status.none, false),
      ("call.mp4", .unavailable(.missing), nil, false), ("call.mp4", .removed, nil, false),
      ("memo.m4a", .checking, nil, false), ("call.zzz", .checking, nil, false),
      ("call", .checking, nil, false), (nil, .checking, nil, false),
    ] as [File])
  func keepsPlace(_ file: File) {
    #expect(
      HistoryTranscriptVideo.keepsPlace(
        fileName: file.name, source: file.source, video: file.video) == file.keeps)
  }

  @Test("the player's card takes the place that was kept for it", arguments: [520, 587, 588, 1198])
  func playerCardHeight(pageWidth: CGFloat) {
    let player = MeetingPlaybackController(
      media: .transcript(TranscriptPlaybackContractTests.Tone()), durationMs: 60_000,
      output: MeetingPlaybackControllerTests.FakeOutput(), sourceID: .transcript(UUID()),
      arbiter: PlaybackArbiter())
    let card = NSHostingView(
      rootView: MeetingAfterPlayerBar(content: .player(player))
        .frame(width: pageWidth - 2 * SettingsLayout.contentH)
        .fixedSize(horizontal: false, vertical: true))
    #expect(
      card.fittingSize.height == HistoryTranscriptVideo.playerCardHeight(pageWidth: pageWidth))
  }
}
