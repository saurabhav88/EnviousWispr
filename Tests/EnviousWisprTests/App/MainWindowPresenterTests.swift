import AppKit
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #4842: the main window as an AppKit window. When this fails, the user sees the main window not
/// open, open at the wrong size or place, lose their saved size, keep stale content after a
/// reopen, or the Dock icon not update when it closes.
@MainActor
@Suite(.tags(.productOutcome))
struct MainWindowPresenterTests {
  init() { _ = NSApplication.shared }

  /// A presenter whose content counts how many roots it built, with no saved frame.
  private func presenter(builds: Counter) -> MainWindowPresenter {
    let presenter = MainWindowPresenter()
    presenter.makeContent = {
      builds.value += 1
      return AnyView(Text("main"))
    }
    presenter.restoreSavedFrame = { _, _ in false }
    presenter.frameName = Self.throwawayFrameName()
    return presenter
  }

  private final class Counter { var value = 0 }

  /// Never `main`: a test must not read or overwrite the user's saved main-window frame. An empty
  /// name turns AppKit's frame saving off, so no test leaves a saved frame behind.
  private static func throwawayFrameName() -> String { "" }

  /// Closes the window the way the red button does (AppKit calls the presenter as delegate).
  private func close(_ presenter: MainWindowPresenter, _ window: NSWindow) {
    window.performClose(nil)
    window.orderOut(nil)
  }

  @Test("the first open is the app's window: titled, sized, resizable, saved under main")
  func firstOpenShape() throws {
    let builds = Counter()
    let sut = presenter(builds: builds)
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    #expect(window.isVisible)
    #expect(window.title == AppConstants.appName)
    #expect(window.frameAutosaveName.isEmpty)
    #expect(MainWindowLayout.frameName == "main")
    #expect(window.styleMask.contains([.titled, .closable, .miniaturizable, .resizable]))
    #expect(window.contentLayoutRect.size == NSSize(width: 1100, height: 760))
    // After the SwiftUI host lays out, the window keeps its size: the host must not resize its
    // window to the content's ideal size (it shrank it to this tiny Text's size before).
    window.contentView?.layoutSubtreeIfNeeded()
    #expect(window.contentLayoutRect.size == NSSize(width: 1100, height: 760))
    #expect(window.tabbingMode == .disallowed)
    #expect(window.isRestorable == false)
    #expect(window.isExcludedFromWindowsMenu)
    #expect(window.toolbarStyle == .unifiedCompact)
    #expect(builds.value == 1)
  }

  @Test("the window stops at its minimum size, and a smaller saved window opens at it on screen")
  func minimumSizeHolds() throws {
    let sut = MainWindowPresenter()
    // A toolbar, as in the real window: SwiftUI rewrites the window's size limits with it.
    sut.makeContent = { AnyView(NavigationStack { Text("main").toolbar { Text("bar") } }) }
    // Saved in the screen's bottom right corner, so growing in place would leave the screen.
    let visible = try #require(NSScreen.main?.visibleFrame)
    sut.restoreSavedFrame = { window, _ in
      let saved = NSRect(x: visible.maxX - 220, y: visible.minY, width: 220, height: 200)
      window.setFrame(saved, display: false)
      return true
    }
    sut.frameName = Self.throwawayFrameName()
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    window.contentView?.layoutSubtreeIfNeeded()
    // #5452: the content runs up under the titlebar (Sunlit), so the 400 is the area below it.
    let titlebar = window.frame.height - window.contentLayoutRect.height
    #expect(window.contentMinSize == NSSize(width: 750, height: 400 + titlebar))
    #expect(window.contentLayoutRect.size == NSSize(width: 750, height: 400))
    #expect(visible.contains(window.frame))
  }

  @Test("with no saved frame the first open is centered on the screen")
  func firstOpenCentered() throws {
    let sut = presenter(builds: Counter())
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    let visible = try #require(window.screen?.visibleFrame)
    // AppKit's `center()` puts the window slightly above the middle; within a quarter screen.
    #expect(abs(window.frame.midX - visible.midX) < 1)
    #expect(abs(window.frame.midY - visible.midY) < visible.height / 4)
  }

  @Test("a saved frame from an earlier launch wins over the first-open size")
  func savedFrameWins() throws {
    let sut = MainWindowPresenter()
    sut.makeContent = { AnyView(Text("main")) }
    let name = Self.throwawayFrameName()
    sut.frameName = name
    // Inside the screen's visible area, so AppKit has no reason to move it on show.
    let visible = try #require(NSScreen.main?.visibleFrame)
    let saved = NSRect(x: visible.minX + 40, y: visible.minY + 60, width: 900, height: 600)
    var askedFor: String?
    sut.restoreSavedFrame = { window, name in
      askedFor = name
      window.setFrame(saved, display: false)
      return true
    }
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    #expect(askedFor == name)
    #expect(window.frame == saved)
  }

  @Test("a resized window saves its frame under the presenter's name")
  func resizeIsSaved() throws {
    let sut = presenter(builds: Counter())
    // A throwaway key, removed below: never `main`, the user's own saved frame.
    let name = "ew-4842-test-\(UUID().uuidString)"
    sut.frameName = name
    let key = "NSWindow Frame \(name)"
    defer { UserDefaults.standard.removeObject(forKey: key) }
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    #expect(window.frameAutosaveName == name)
    window.setFrame(window.frame.insetBy(dx: 20, dy: 20), display: false)
    // The saved value is the resized frame, not the opening one.
    #expect(UserDefaults.standard.string(forKey: key) == window.frameDescriptor)
  }

  private static func textBox(in view: NSView?) -> NSTextField? {
    guard let view else { return nil }
    if let field = view as? NSTextField, field.isEditable { return field }
    return view.subviews.lazy.compactMap { textBox(in: $0) }.first
  }

  @Test("the window opens with the cursor in no text box, the first time and after a close")
  func opensWithNoBoxFocused() throws {
    let sut = MainWindowPresenter()
    sut.makeContent = { AnyView(TextField("Search", text: .constant(""))) }
    sut.restoreSavedFrame = { _, _ in false }
    sut.frameName = Self.throwawayFrameName()
    for _ in 0..<2 {
      sut.show()
      let window = try #require(sut.window)
      #expect(!(window.firstResponder is NSText))
      // The window holds a text box that can take the cursor, so the line above did not pass on a
      // window with no box. Tab is not used here: how many steps it needs from the window depends
      // on the macOS version and on a running app.
      window.contentView?.layoutSubtreeIfNeeded()
      let box = try #require(Self.textBox(in: window.contentView))
      #expect(window.makeFirstResponder(box))
      #expect(window.firstResponder is NSText)
      close(sut, window)
    }
  }

  @Test("a second show brings back the same window without rebuilding it")
  func secondShowRefocuses() throws {
    let builds = Counter()
    let sut = presenter(builds: builds)
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    window.miniaturize(nil)
    sut.show()
    #expect(sut.window === window)
    #expect(builds.value == 1)
  }

  @Test("after a close the next show is a new window with fresh content, and the close is reported")
  func reopenIsFresh() throws {
    let builds = Counter()
    let sut = presenter(builds: builds)
    var reported: [ObjectIdentifier] = []
    sut.onMainWindowClosed = { reported.append(ObjectIdentifier($0)) }
    sut.show()
    let first = try #require(sut.window)
    let firstContent = first.contentViewController
    close(sut, first)
    #expect(sut.window == nil)
    #expect(reported == [ObjectIdentifier(first)])
    sut.show()
    let second = try #require(sut.window)
    defer { close(sut, second) }
    #expect(second !== first)
    #expect(second.contentViewController !== firstContent)
    #expect(builds.value == 2)
  }

  @Test("a close notification for another window changes nothing")
  func otherWindowCloseIgnored() throws {
    let sut = presenter(builds: Counter())
    var reported = 0
    sut.onMainWindowClosed = { _ in reported += 1 }
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    let other = NSWindow(
      contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
    sut.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: other))
    #expect(sut.window === window)
    #expect(reported == 0)
  }

  @Test(
    "the window's content learns when it leaves and returns to the screen",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5174", "Hidden window pulse"))
  func onScreenFollowsTheWindow() throws {
    let sut = presenter(builds: Counter())
    var visible = true
    sut.isOnScreen = { _ in visible }
    sut.show()
    let window = try #require(sut.window)
    defer { close(sut, window) }
    #expect(sut.onScreen.isOnScreen)
    visible = false
    sut.windowDidChangeOcclusionState(Notification(name: NSWindow.didChangeOcclusionStateNotification))
    #expect(sut.onScreen.isOnScreen == false)
    visible = true
    sut.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))
    #expect(sut.onScreen.isOnScreen)
  }

  /// #5655: the same for a transcript in its own window, or its video runs on under other windows.
  @Test(
    "a transcript's own window learns when it is covered, minimized or hidden, and when it is back")
  func transcriptWindowFollowsItsWindow() async throws {
    let (own, other) = (NSWindow(), NSWindow())
    let (onScreen, host) = (WindowOnScreen(), WeakWindow())
    var visible = true
    var read: [NSWindow] = []
    host.window = own
    own.contentView = NSHostingView(
      rootView: Color.clear.modifier(
        TranscriptWindowSight(onScreen: onScreen, hostWindow: host) {
          read.append($0)
          return visible
        }))
    own.contentView?.layoutSubtreeIfNeeded()
    for (leaves, returns) in [
      (NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeOcclusionStateNotification),
      (NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification),
      (NSApplication.didHideNotification, NSApplication.didUnhideNotification),
    ] {
      for (name, isSeen) in [(leaves, false), (returns, true)] {
        visible = isSeen
        NotificationCenter.default.post(name: name, object: other)
        NotificationCenter.default.post(name: name, object: own)
        let isTold = await settleUntilObserved { onScreen.isOnScreen == isSeen }
        #expect(isTold, "\(name.rawValue)")
      }
    }
    #expect(read.allSatisfy { $0 === own }, "another window says nothing about this one")
  }
}
