import SwiftUI
import UniformTypeIdentifiers

// The picture of a video on History's transcript page (#5655). The place, the box and the way over
// the words are Transcribe a File's (`TranscribeFileVideo.swift`); what only History has is here.

enum HistoryTranscriptVideo {
  /// Whether the picture has its place before it is known to be there, so the words do not move
  /// when it comes: the original is a video by its name, and is still being checked. A video whose
  /// name does not say so gets its place with its first frame, as on Done.
  static func keepsPlace(
    fileName: String?, source: HistoryTranscriptPresentation.SourceLine,
    video: FileVideoFollower.Status?
  ) -> Bool {
    guard let fileName,
      UTType(filenameExtension: (fileName as NSString).pathExtension)?.conforms(to: .movie) == true
    else { return false }
    switch source {
    case .checking: return true
    // The player is there; its picture follows, and then needs its first frame.
    case .plays: return video == nil || video == .checking
    case .unavailable, .removed: return false
    }
  }

  /// The height of the player's card (`MeetingAfterPlayerBar`), which has its place too while the
  /// original is checked: it comes just before the picture and takes its height from the words. In
  /// one row, or in two where the page is too narrow for one.
  static func playerCardHeight(pageWidth: CGFloat) -> CGFloat {
    pageWidth >= 588 ? 64 : 87
  }
}

/// The column beside the words: the picture, and under it who is talking, in the room that is left.
/// It has no width until there is a picture or a place kept for one, and none on a page too low for
/// it, but holds the picture from the start: a video that is not on the page never gets its first
/// frame.
struct HistoryTranscriptVideoColumn<Speakers: View>: View {
  let video: FileVideoFollower?
  let isShown: Bool
  let isKept: Bool
  let hasSpeakers: Bool
  @ViewBuilder let speakers: Speakers

  var body: some View {
    VStack(spacing: DesignSpacing.xl) {
      if let video, isShown || video.status == .checking {
        TranscribeFileVideoBox(video: video, isKept: isKept)
          .id(ObjectIdentifier(video))
      } else if isKept {
        TranscribeFileVideoBox(keptInColumn: true)
      }
      if isShown, hasSpeakers {
        ScrollView { speakers }
          .scrollBounceBehavior(.basedOnSize)
      }
    }
    .frame(width: 300)
    .frame(maxHeight: .infinity, alignment: .top)
    .frame(width: isShown ? 300 : 0, alignment: .leading)
    .padding(.leading, isShown ? SettingsLayout.sectionSpacing : 0)
  }
}
