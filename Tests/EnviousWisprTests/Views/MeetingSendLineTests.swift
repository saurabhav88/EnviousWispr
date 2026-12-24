import AppKit
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5652: when this fails, a button of a line under the meeting's title is cut off or cannot be
/// reached in the smallest window.
@MainActor
@Suite("Meeting send line layout (#5652)", .tags(.productOutcome))
struct MeetingSendLineTests {

  init() { _ = NSApplication.shared }

  /// The meeting page's width in the 750-point window.
  static let width: CGFloat = 460

  /// Forty percent longer, as German can be.
  static func longer(_ text: String) -> String {
    text + String(repeating: "m", count: (text.count * 2 + 4) / 5)
  }

  @Test("long words wrap and every button stays inside at the smallest window")
  func buttonsStayInside() {
    let content = MeetingSendLineContent(
      title: Self.longer("Not sent to Obsidian."),
      text: Self.longer("We could not confirm that this note was saved. Look in Notion first."),
      systemImage: "exclamationmark.triangle", tone: .error,
      buttons: [
        .init(action: .open, label: Self.longer("Send without transcript")),
        .init(action: .sendAgain, label: Self.longer("Open System Settings"), style: .quiet),
        .init(action: .closeUnclear, label: "Close", style: .close),
      ])
    var frames: [MeetingSendAction: CGRect] = [:]
    let host = NSHostingView(
      rootView: MeetingSendLineBody(content: content, perform: { _ in })
        .onPreferenceChange(MeetingSendButtonFrames.self) { found in
          MainActor.assumeIsolated { frames = found }
        }
        .frame(width: Self.width))
    host.frame = NSRect(x: 0, y: 0, width: Self.width, height: 600)
    host.layoutSubtreeIfNeeded()

    #expect(frames.count == 3, "the harness returned \(frames)")
    for (action, frame) in frames {
      #expect(frame.minX >= 0 && frame.maxX <= Self.width, "\(action) at \(frame)")
    }
    // They do not fit in one row, so they wrapped.
    #expect(Set(frames.values.map { $0.midY.rounded() }).count > 1, "\(frames)")
  }
}
