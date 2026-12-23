import AVFoundation
import AppKit
import SwiftUI

/// The picture of the file on show, above "Take it with you" (#5634). The sound player's own
/// controls drive it; a press on it is Play or Pause.
///
/// It is on the page before there is anything to show, clear and out of the way of the pointer,
/// so that the video can make its first frame ready.
struct TranscribeFileVideoBox: View {
  static let size = CGSize(width: 300, height: 169)

  let video: FileVideoFollower

  var body: some View {
    let shows = video.status == .showing
    let shape = RoundedRectangle(cornerRadius: SettingsLayout.sectionRadius)
    TranscribeFileVideoLayer(layer: video.layer)
      .background(Color.black)
      .clipShape(shape)
      .overlay(shape.strokeBorder(Color.stDivider, lineWidth: 1).allowsHitTesting(false))
      .opacity(shows ? 1 : 0)
      .overlay { if shows { playButton } }
      .allowsHitTesting(shows)
      .frame(width: Self.size.width, height: Self.size.height)
  }

  private var playButton: some View {
    let action = HistoryTranscriptPresentation.playAction(for: video.sound.state)
    let label = HistoryTranscriptPresentation.playLabel(action)
    return Button {
      if action == .pause { video.sound.pause() } else { video.sound.play() }
    } label: {
      Color.clear.contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .help(label)
    .accessibilityLabel(label)
  }
}

private struct TranscribeFileVideoLayer: NSViewRepresentable {
  let layer: AVPlayerLayer

  func makeNSView(context: Context) -> TranscribeFileVideoLayerView {
    TranscribeFileVideoLayerView(layer)
  }

  func updateNSView(_ view: TranscribeFileVideoLayerView, context: Context) {}
}

/// Holds the video's own layer at the view's size. The button over it takes the press.
private final class TranscribeFileVideoLayerView: NSView {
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
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    video.frame = bounds
    CATransaction.commit()
  }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
