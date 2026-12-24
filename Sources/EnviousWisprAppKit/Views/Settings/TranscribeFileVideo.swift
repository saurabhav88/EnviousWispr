import AVFoundation
import AppKit
import SwiftUI

// The picture of a video on step 4 of Transcribe a File (#5634) and on History's transcript page
// (#5655): where the page has a place for it, the box that shows it, and the place over the words
// with its Hide and Show video.

// MARK: - The place

/// Where the picture stands on the Done page and on History's transcript page.
enum TranscribeFileVideoPlace: Equatable {
  /// At the top of the column beside the words.
  case beside
  /// Over the words, on a page with no column.
  case above
  /// There too, but the person hid it: one quiet line brings it back.
  case hidden
  case none

  static let columnPictureHeight: CGFloat = 169
  /// The lowest form of the short "Take it with you" in its longest language.
  static let minimumTakeHeight: CGFloat = 135
  static let heightAboveWords: CGFloat = 166
  static let minimumWordsHeight: CGFloat = 150
  /// One row of the speakers' card.
  static let minimumSpeakersHeight: CGFloat = 32

  /// `room`: the height of the column beside the words, or the height that the words and a picture
  /// can have where there is none. `isWanted`: the person's own choice, which only the place over
  /// the words has. `hasSpeakers`: whether their card stands in the column too. `leastUnder`: the
  /// height that has to be left under the picture in the column; Done has "Take it with you" there
  /// (`minimumTakeHeight`), History nothing.
  ///
  /// Nothing stands over the words while the heading scrolls with them. The heading and the view
  /// switch then take from the same room, so a line or two would be left under the picture.
  static func on(
    _ page: TranscribeFilePageSize, headerIsFixed: Bool, room: CGFloat, isWanted: Bool,
    hasSpeakers: Bool, leastUnder: CGFloat
  ) -> Self {
    if TranscribeFileView.doneShowsSide(pageWidth: page.width) {
      return roomForTake(inColumn: room, hasSpeakers: hasSpeakers) < leastUnder ? .none : .beside
    }
    guard !TranscribeFileView.donePlayerIsSmall(page), headerIsFixed,
      room >= heightAboveWords + minimumWordsHeight
    else { return .none }
    return isWanted ? .above : .hidden
  }

  /// The most that the short "Take it with you" may take in place under the picture, so that a
  /// speaker can still be used below it.
  static func roomForTake(inColumn column: CGFloat, hasSpeakers: Bool) -> CGFloat {
    let gap = DesignSpacing.xl
    return column - columnPictureHeight - gap - (hasSpeakers ? gap + minimumSpeakersHeight : 0)
  }
}

/// What the parts above the words of a narrow page can do for a picture, which takes the place of
/// that many lines: a longer language or a long file name leaves too few.
struct TranscribeFileVideoSpare: Equatable {
  /// The line that says what the cleanup changed, while it is fixed above the words. It scrolls
  /// with them while a picture shows.
  var changes: CGFloat = 0
  /// How much lower the heading is in its form for a low page. Nil until it is measured on this
  /// narrow page: there is room till then, so a picture that comes from the column does not stop.
  var heading: CGFloat?
  /// Whether it has that form now: only while a picture shows that has no place without it.
  var headingIsLow = false

  /// The height that the words and a picture can have, when they have `words` now.
  func room(_ words: CGFloat) -> CGFloat {
    guard let heading else { return .infinity }
    return words + changes + (headingIsLow ? 0 : heading)
  }

  /// Whether a picture that shows needs the heading's lower form.
  func needsHeading(_ words: CGFloat) -> Bool {
    guard let heading else { return false }
    return room(words) - heading
      < TranscribeFileVideoPlace.heightAboveWords + TranscribeFileVideoPlace.minimumWordsHeight
  }
}

/// Whether the page has a place where the picture shows now. Told up to the page and not by each
/// place as it comes and goes: when the window is resized from one place to the other, the answer
/// stays yes, so the picture runs on.
struct TranscribeFileVideoPlaceKey: PreferenceKey {
  static let defaultValue = false
  static func reduce(value: inout Bool, nextValue: () -> Bool) { value = nextValue() || value }
}

/// How high the fixed line about the cleanup is; nothing while there is none.
struct TranscribeFileVideoChangesKey: PreferenceKey {
  static let defaultValue: CGFloat = 0
  static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
    value = max(value, nextValue())
  }
}

/// As high as its first view is higher than its second, at the same width. It draws neither: it
/// only tells how much a page gains with the second.
struct TranscribeFileHeightDifference: Layout {
  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let heights = subviews.map {
      $0.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil)).height
    }
    guard let first = heights.first, let second = heights.last else { return .zero }
    return CGSize(width: proposal.width ?? 0, height: max(0, first - second))
  }

  func placeSubviews(
    in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()
  ) {
    for view in subviews {
      view.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
  }
}

/// Measures one of the two places and hands its content the height and what stands there.
struct TranscribeFileVideoRoom<Content: View>: View {
  /// A file with no picture has no place for one.
  let video: FileVideoFollower?
  let isColumn: Bool
  var hasSpeakers = false
  var leastUnder = TranscribeFileVideoPlace.minimumTakeHeight
  /// History has the place from the start, while it is not known yet whether the file has a
  /// picture (`HistoryTranscriptVideo.keepsPlace`).
  var keepsPlace = false
  var headerIsFixed = true
  var isWanted = true
  var spare = TranscribeFileVideoSpare()
  @ViewBuilder let content: (CGFloat, TranscribeFileVideoPlace) -> Content

  @Environment(\.transcribeFilePageSize) private var page

  var body: some View {
    GeometryReader { area in
      let isUsed =
        (keepsPlace || video.map { $0.status != .none } == true)
        && isColumn == TranscribeFileView.doneShowsSide(pageWidth: page.width)
      let place: TranscribeFileVideoPlace =
        isUsed
        ? .on(
          page, headerIsFixed: headerIsFixed,
          room: isColumn ? area.size.height : spare.room(area.size.height), isWanted: isWanted,
          hasSpeakers: hasSpeakers, leastUnder: leastUnder)
        : .none
      // Added to what the content says: on History's page the place over the words is inside the
      // room of the column.
      content(area.size.height, place)
        .transformPreference(TranscribeFileVideoPlaceKey.self) {
          $0 = $0 || place == .beside || place == .above
        }
    }
  }
}

/// The place over the words: the picture, or the line that brings it back, above what scrolls.
/// The words stay the same view with and without it, so the reader's place in them is kept.
struct TranscribeFileVideoAboveWords: ViewModifier {
  let video: FileVideoFollower?
  let headerIsFixed: Bool
  @Binding var isWanted: Bool
  @Binding var spare: TranscribeFileVideoSpare
  /// See `TranscribeFileVideoRoom`: an empty box, or room for the line, till the picture comes.
  var keepsPlace = false

  @Environment(\.transcribeFilePageSize) private var page

  func body(content: Content) -> some View {
    TranscribeFileVideoRoom(
      video: video, isColumn: false, keepsPlace: keepsPlace, headerIsFixed: headerIsFixed,
      isWanted: isWanted, spare: spare
    ) { height, place in
      let isShown = place == .above && video?.status == .showing
      let isKept = place == .above && keepsPlace
      // Until its first frame it is here, clear, hidden or without a place too: only with a frame
      // is there something to bring back.
      let isChecked =
        video?.status == .checking && !TranscribeFileView.doneShowsSide(pageWidth: page.width)
      VStack(spacing: 0) {
        if let video, isShown || isChecked {
          TranscribeFileVideoBox(video: video, isKept: isKept, onHide: { isWanted = false })
            .id(ObjectIdentifier(video))
        } else if isKept {
          TranscribeFileVideoBox(keptInColumn: false)
        }
        if place == .hidden, video?.status == .showing || keepsPlace {
          let isOffered = video?.status == .showing
          showLine
            .opacity(isOffered ? 1 : 0)
            .disabled(!isOffered)
            .accessibilityHidden(!isOffered)
        }
        content
      }
      .onChange(of: isShown && spare.needsHeading(height), initial: true) { _, isLow in
        spare.headingIsLow = isLow
      }
    }
  }

  private var showLine: some View {
    HStack(spacing: 0) {
      Spacer(minLength: 0)
      Button {
        isWanted = true
      } label: {
        TranscribeFileVideoLinkLabel(
          title: Text(
            "Show video",
            comment:
              "Transcribe a File, Done step: shows the video of the file above the transcript again."
          ))
      }
      .buttonStyle(.plain)
    }
    .padding(.horizontal, DesignSpacing.md)
    .padding(.top, DesignSpacing.xs)
  }
}

private struct TranscribeFileVideoLinkLabel: View {
  let title: Text

  var body: some View {
    title
      .font(.stRowLabel)
      .foregroundStyle(Color.stAccent)
      .padding(.horizontal, DesignSpacing.md)
      .frame(minHeight: 28)
      .settingsHoverQuiet(inset: 0)
      .contentShape(Rectangle())
  }
}

// MARK: - The box

/// The picture of the file on show. The sound player's own controls drive it; a press on it is
/// Play or Pause, and a Play sign in its middle says so while it stands still. In the column it is
/// a card of its own; over the words, where it can be hidden, it is as wide as their card, with
/// black at its sides.
///
/// It is on the page before there is anything to show, clear, out of the way of the pointer and
/// taking no room, so the video's layer has its place and size when the first frame comes. Where
/// its place is kept till then (History), it is that place: black, empty and with nothing to press.
struct TranscribeFileVideoBox<Picture: View>: View {
  let isShown: Bool
  var isKept = false
  let state: MeetingPlaybackController.State
  let onPress: () -> Void
  /// Nil in the column, which always shows it.
  var onHide: (() -> Void)?
  @ViewBuilder let picture: Picture

  var body: some View {
    let isCard = onHide == nil
    let height =
      isCard
      ? TranscribeFileVideoPlace.columnPictureHeight : TranscribeFileVideoPlace.heightAboveWords
    let shape = RoundedRectangle(cornerRadius: isCard ? SettingsLayout.sectionRadius : 0)
    let takesPlace = isShown || isKept
    picture
      .opacity(isShown ? 1 : 0)
      .frame(maxWidth: isCard ? 300 : .infinity)
      .frame(height: height)
      // A filled shape: a plain color here is drawn with the round corners of the card around it.
      .background(Color.black, in: shape)
      .clipShape(shape)
      .overlay(
        shape.strokeBorder(isCard ? Color.stDivider : Color.clear, lineWidth: 1)
          .allowsHitTesting(false)
      )
      .opacity(takesPlace ? 1 : 0)
      .overlay { if isShown { playButton } }
      .overlay(alignment: .topTrailing) {
        if isShown, let onHide { hideButton(onHide) }
      }
      .allowsHitTesting(isShown)
      .accessibilityHidden(!isShown)
      .frame(height: takesPlace ? height : 0, alignment: .top)
  }

  private var playButton: some View {
    let action = HistoryTranscriptPresentation.playAction(for: state)
    return Button(action: onPress) {
      Color.clear
        .overlay {
          if let symbol = HistoryTranscriptPresentation.stillPictureSymbol(for: state) {
            playSign(symbol)
          }
        }
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(HistoryTranscriptPresentation.playLabel(action))
    .accessibilityLabel(
      Text(
        "Video",
        comment:
          "Transcribe a File, Done step, VoiceOver: the picture of the video, a button that plays and pauses it."
      )
    )
    .accessibilityValue(
      action == .pause
        ? Text(
          "Playing",
          comment:
            "Transcribe a File, Done step, VoiceOver: state of the video. The other is Paused."
        )
        : Text(
          "Paused",
          comment:
            "Transcribe a File, Done step, VoiceOver: state of the video. The other is Playing."
        ))
  }

  /// The player's own round Play button, larger.
  private func playSign(_ symbol: String) -> some View {
    Image(systemName: symbol)
      .font(.stPageTitleShort)
      .foregroundStyle(.white)
      .frame(width: 44, height: 44)
      .background(Color.stAccentSolid, in: Circle())
      .accessibilityHidden(true)
  }

  /// On black in both appearances, so it takes the dark colors. A very wide picture reaches under
  /// it, so it brings that black with it.
  private func hideButton(_ onHide: @escaping () -> Void) -> some View {
    let name = Text(
      "Hide video",
      comment:
        "Transcribe a File, Done step: tooltip and VoiceOver name of the Hide link on the video.")
    return Button(action: onHide) {
      TranscribeFileVideoLinkLabel(
        title: Text(
          "Hide", comment: "Transcribe a File, Done step: link on the video that hides it.")
      )
      .background(Color.black, in: Capsule())
    }
    .buttonStyle(.plain)
    .help(name)
    .accessibilityLabel(name)
    .padding(DesignSpacing.md)
    .environment(\.colorScheme, .dark)
  }
}

extension TranscribeFileVideoBox where Picture == Color {
  /// The kept place before there is a player, and so no picture to wait for either.
  init(keptInColumn: Bool) {
    self.init(
      isShown: false, isKept: true, state: .idle, onPress: {}, onHide: keptInColumn ? nil : {}
    ) { Color.clear }
  }
}

extension TranscribeFileVideoBox where Picture == TranscribeFileVideoLayer {
  init(video: FileVideoFollower, isKept: Bool = false, onHide: (() -> Void)? = nil) {
    let sound = video.sound
    self.init(
      isShown: video.status == .showing, isKept: isKept, state: sound.state,
      onPress: {
        if HistoryTranscriptPresentation.playAction(for: sound.state) == .pause {
          sound.pause()
        } else {
          sound.play()
        }
      },
      onHide: onHide
    ) { TranscribeFileVideoLayer(layer: video.layer) }
  }
}

struct TranscribeFileVideoLayer: NSViewRepresentable {
  let layer: AVPlayerLayer

  func makeNSView(context: Context) -> TranscribeFileVideoLayerView {
    TranscribeFileVideoLayerView(layer)
  }

  func updateNSView(_ view: TranscribeFileVideoLayerView, context: Context) {}
}

/// Holds the video's own layer at the view's size. The button over it takes the press.
///
/// When the page moves the picture to its other place, a new one of these takes the layer over.
/// The old one can still be laid out before it goes, and must not size a layer it has lost.
final class TranscribeFileVideoLayerView: NSView {
  private let video: AVPlayerLayer

  init(_ video: AVPlayerLayer) {
    self.video = video
    super.init(frame: .zero)
    wantsLayer = true
    layer?.addSublayer(video)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

  override func layout() {
    super.layout()
    guard video.superlayer === layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    video.frame = bounds
    CATransaction.commit()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
