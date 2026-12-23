import AppKit
import EnviousWisprAppKitTestSupport
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #5613: the meeting card and the file card share one panel. When these fail, a customer loses
/// a meeting question behind a file card, or never sees that their file is ready.
@MainActor
@Suite(.tags(.productOutcome))
struct CallPromptPanelSeatTests {
  @MainActor
  final class Rig {
    let driver = RecordingOverlayPanelDriver()
    lazy var panel = CallPromptPanel(anchor: { nil }, makePanel: { [driver] in driver })
    private(set) var fileDraws = 0

    init() {
      panel.files.onDrawn = { [unowned self] in self.fileDraws += 1 }
    }

    /// The card the panel really draws.
    var drawn: CallPromptContent? {
      let host = driver.contentView?.subviews.compactMap { $0 as? NSHostingView<CallPromptView> }
      return driver.isVisible ? host?.first?.rootView.model.content : nil
    }
  }

  private let file = CallPromptContent.fileReady(name: "interview.m4a")

  @Test("a meeting card covers the file card, which comes back when the meeting card hides")
  func meetingCoversFile() {
    let rig = Rig()
    rig.panel.files.show(file, actions: CallPromptActions())
    #expect(rig.drawn == file)
    rig.panel.show(.firstTip, actions: CallPromptActions())
    #expect(rig.drawn == .firstTip)
    #expect(rig.panel.files.isShowing == false)
    #expect(rig.panel.files.content == file)
    rig.panel.hide()
    #expect(rig.drawn == file)
    #expect(rig.panel.files.isShowing)
    // The meeting seat does not see the file card, so hiding it again redraws nothing.
    #expect(rig.panel.isShowing == false)
    #expect(rig.panel.content == nil)
    rig.panel.hide()
    #expect(rig.fileDraws == 2)
  }

  @Test("a file card hidden while covered never appears")
  func hidingACoveredFileCard() {
    let rig = Rig()
    rig.panel.show(.firstTip, actions: CallPromptActions())
    rig.panel.files.show(file, actions: CallPromptActions())
    #expect(rig.drawn == .firstTip)
    rig.panel.files.hide()
    #expect(rig.drawn == .firstTip)
    rig.panel.hide()
    #expect(rig.drawn == nil)
    #expect(rig.fileDraws == 0)
  }
}
