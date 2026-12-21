import AppKit
import EnviousWisprCore
import SwiftUI

/// Presents one window for the app's Setup session (#4528 M85).
///
/// Lifecycle, decided before wiring:
/// - show: one window; a second show only refocuses it (the flow is never restarted);
/// - close: detach the screen model and notify the session; a later show reattaches;
/// - stop, quit and completion: the session dismisses without a user-close notification;
/// - on-screen state (telemetry M67): every transition re-reads `isOnScreen` and hands it to the
///   model: show and refocus (`makeKeyAndOrderFront`), the system's occlusion changes (covered,
///   another Space, app hidden or unhidden), miniaturize and deminiaturize, and close (off for
///   good). Signals only, no polling; a screen mounted while off screen reports nothing until it
///   is on screen again, and then once (the observer's own dedup).
/// It owns no flow, timer, settings writer or recommendation: it renders the coordinator the
/// session already built.
@MainActor
final class SetupWindowPresenter: NSObject, NSWindowDelegate {
  private var window: NSWindow?
  /// #5452: keeps the titlebar see-through in Sunlit light mode.
  private var sunlitTitlebar: SunlitTitlebar?
  private var model: SetupScreenModel?
  var onClose: (() -> Void)?
  /// #4845: every on-screen transition, so a Skip ahead card that comes into view is counted
  /// then, not at the next poll.
  var onVisibilityChanged: (() -> Void)?

  var isVisible: Bool { window?.isVisible ?? false }
  /// #4845: the same on-screen reading the screen telemetry uses, for the Skip ahead offer row.
  var windowIsOnScreen: Bool { window.map(isOnScreen) ?? false }
  /// The live screen model, for tests.
  var screenModel: SetupScreenModel? { model }
  /// Whether the window is actually on screen. Injected in tests, which have no window server
  /// occlusion; production asks the window and the app.
  var isOnScreen: (NSWindow) -> Bool = { window in
    window.isVisible && !window.isMiniaturized && !NSApp.isHidden
      && window.occlusionState.contains(.visible)
  }

  /// The visible area (below the menu bar, above the Dock) of the screen the window opens on, or
  /// nil for no cap (#5444). Injected in tests; production reads the window's screen, else the
  /// main screen, else the first one.
  var visibleFrame: (NSWindow) -> NSRect? = { window in
    (window.screen ?? NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
  }

  /// The content height (below the titlebar) Setup gets: the design height, or less when the
  /// visible area cannot hold it. nil, or an area no taller than the titlebar, means no cap.
  static func contentHeight(in visible: NSRect?, titlebarHeight: CGFloat) -> CGFloat {
    guard let visible, visible.height > titlebarHeight else { return SetupLayout.contentHeight }
    return min(SetupLayout.contentHeight, visible.height - titlebarHeight)
  }

  /// `frame` moved (never resized) to lie inside `visible`; a frame already inside is unchanged.
  static func fitted(_ frame: NSRect, in visible: NSRect) -> NSRect {
    var fitted = frame
    fitted.origin.x = max(visible.minX, min(frame.minX, visible.maxX - frame.width))
    fitted.origin.y = max(visible.minY, min(frame.minY, visible.maxY - frame.height))
    return fitted
  }

  /// Hands the window's current on-screen state to the model (every transition calls this).
  func updateVisibility() {
    guard let window, let model else { return }
    model.setWindowVisible(isOnScreen(window))
    onVisibilityChanged?()
  }

  /// Shows (or refocuses) the Setup screens for `coordinator`. A real screen on screen is
  /// reported to the session's telemetry observer (M67); nil sends nothing.
  func show(
    coordinator: OnboardingCoordinator, telemetry: OnboardingTelemetryObserver?,
    sources: SetupScreenSources = SetupScreenSources(),
    activateApp: (@MainActor () -> Void)? = nil,
    downloadsVisible: (@MainActor (Bool) -> Void)? = nil
  ) {
    if let window {
      activateApp?()
      window.makeKeyAndOrderFront(nil)
      updateVisibility()
      return
    }
    let model = SetupScreenModel(coordinator: coordinator)
    model.sources = sources
    model.onDownloadsVisible = downloadsVisible
    model.onPresented = { [weak telemetry] step, resumed in
      telemetry?.screenPresented(step, resumed: resumed)
    }
    model.onFilmEnded = { [weak telemetry] result, scene in
      telemetry?.filmEnded(result, lastScene: scene)
    }
    let window = NSWindow(
      contentRect: NSRect(
        x: 0, y: 0, width: SetupLayout.windowWidth, height: SetupLayout.contentHeight),
      styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.identifier = NSUserInterfaceItemIdentifier(LaunchWindowIdentity.onboardingID)
    window.title = AppConstants.onboardingWindowTitle
    window.isReleasedWhenClosed = false
    window.delegate = self
    // #5452: the Sunlit picture runs up under the titlebar; the size below adds the titlebar back.
    let titlebar = SunlitTitlebar(window: window)
    sunlitTitlebar = titlebar
    // #5444: on a short screen the whole window, titlebar included, must fit the screen's visible
    // area (below the menu bar, above the Dock). The page then scrolls under the step strip.
    let visible = visibleFrame(window)
    let contentHeight = Self.contentHeight(in: visible, titlebarHeight: titlebar.titlebarHeight)
    window.contentViewController = NSHostingController(
      rootView: SetupWindowRoot(model: model, availableHeight: contentHeight))
    // Assigning the hosting controller shrinks the window to the hosting view's not-yet-laid-out
    // size (zero), and `center()` reads the frame as it is: a zero-size window centers on the
    // screen's midpoint, then grows right and up to 460 by 734 (seen on a fresh launch, its left
    // edge at the screen's middle). Set the real size first, as QuickAddPanelHost does.
    window.setContentSize(
      NSSize(width: SetupLayout.windowWidth, height: contentHeight + titlebar.titlebarHeight))
    window.center()
    if let visible { window.setFrame(Self.fitted(window.frame, in: visible), display: false) }
    self.model = model
    self.window = window
    // Bring the app forward through the desktop-effects owner (dependency direction:
    // live desktop calls live only in EnviousWisprDesktopEffects).
    activateApp?()
    window.makeKeyAndOrderFront(nil)
    updateVisibility()
  }

  /// Takes the window down, if any (stop, quit and completion call this). It orders the window
  /// out and releases it rather than calling `close()`: this module never closes a window
  /// (OverlayRetainedWindowTests' guard), and the cleanup is the one the close button runs.
  func dismiss() {
    window?.orderOut(nil)
    release()
  }

  func windowDidChangeOcclusionState(_ notification: Notification) { updateVisibility() }
  func windowDidMiniaturize(_ notification: Notification) { updateVisibility() }
  func windowDidDeminiaturize(_ notification: Notification) { updateVisibility() }

  /// The person's close button.
  func windowWillClose(_ notification: Notification) {
    release()
    onClose?()
  }

  private func release() {
    model?.detach()
    model = nil
    window?.delegate = nil
    window = nil
    sunlitTitlebar = nil
  }
}
