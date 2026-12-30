import AppKit
import EnviousWisprAppKit

/// The real overlay window (#2455 C4).
///
/// Owns the `NSPanel` AND its delegate relationship. Before C4 the host was the
/// delegate, which forced `OverlayWindowHost` to inherit `NSObject` and made
/// `windowDidMove` `nonisolated`. Moving both here lets the host be an ordinary
/// `@MainActor` type that receives a plain callback.
@MainActor
package final class LiveOverlayPanelDriver: NSObject, OverlayPanelDriving, NSWindowDelegate {

  private let panel: NSPanel

  /// The real window, for `EnviousWisprDesktopEffectsTests` ONLY.
  ///
  /// A deliberate widening, and narrow: that target exists to assert what a real
  /// `NSPanel` does in response to the host's commands, which is unobservable
  /// through the protocol by design. Nothing else may reach it — the unit target
  /// does not link this module, and `check-dependency-direction.sh` says so.
  package var underlyingPanel: NSPanel { panel }

  package var onMove: (@MainActor (CGRect) -> Void)?

  package convenience override init() {
    self.init(canBecomeKey: false)
  }

  /// Creates the retained overlay panel. Pass `canBecomeKey: true` for interactive overlays
  /// such as the EnviousMeet Notes Overlay (#5746) so typing works without claiming main status.
  package init(canBecomeKey: Bool) {
    // Moved verbatim from `OverlayPanelFactory.live`. Borderless and
    // non-activating is what makes the pill appear without stealing focus; a
    // plain `NSWindow` here would take the keyboard from whatever the user is
    // typing in.
    let rect = NSRect(x: 0, y: 0, width: 185, height: 44)
    let mask: NSWindow.StyleMask = [.borderless, .nonactivatingPanel]
    panel =
      canBecomeKey
      ? KeyCapableOverlayPanel(contentRect: rect, styleMask: mask, backing: .buffered, defer: false)
      : NSPanel(contentRect: rect, styleMask: mask, backing: .buffered, defer: false)
    super.init()
    // A panel with the default `canHide = true` makes AppKit unhide the whole
    // app when it is ordered front, so a Cmd+H'd app brought its main window
    // back at the start of every dictation (#5197). `false` lets the pill (and
    // the call prompt, which uses this driver too) show on its own while the
    // rest of the app stays hidden.
    panel.canHide = false
    panel.delegate = self
  }

  // MARK: - Reads

  package var frame: CGRect { panel.frame }
  package var isVisible: Bool { panel.isVisible }
  package var windowNumber: Int { panel.windowNumber }

  // MARK: - Configuration

  package var backgroundColor: NSColor? {
    get { panel.backgroundColor }
    set { panel.backgroundColor = newValue }
  }
  package var collectionBehavior: NSWindow.CollectionBehavior {
    get { panel.collectionBehavior }
    set { panel.collectionBehavior = newValue }
  }
  package var contentView: NSView? {
    get { panel.contentView }
    set { panel.contentView = newValue }
  }
  package var hasShadow: Bool {
    get { panel.hasShadow }
    set { panel.hasShadow = newValue }
  }
  package var ignoresMouseEvents: Bool {
    get { panel.ignoresMouseEvents }
    set { panel.ignoresMouseEvents = newValue }
  }
  package var isMovableByWindowBackground: Bool {
    get { panel.isMovableByWindowBackground }
    set { panel.isMovableByWindowBackground = newValue }
  }
  package var isOpaque: Bool {
    get { panel.isOpaque }
    set { panel.isOpaque = newValue }
  }
  package var isReleasedWhenClosed: Bool {
    get { panel.isReleasedWhenClosed }
    set { panel.isReleasedWhenClosed = newValue }
  }
  package var level: NSWindow.Level {
    get { panel.level }
    set { panel.level = newValue }
  }
  package var sharingType: NSWindow.SharingType {
    get { panel.sharingType }
    set { panel.sharingType = newValue }
  }

  // MARK: - Commands

  package func orderFrontRegardless() { panel.orderFrontRegardless() }
  package func orderOut() { panel.orderOut(nil) }
  package func setAccessibilityIdentifier(_ identifier: String?) {
    panel.setAccessibilityIdentifier(identifier)
  }
  package func setFrame(_ frame: CGRect, display: Bool) {
    panel.setFrame(frame, display: display)
  }
  package func setFrame(_ frame: CGRect, display: Bool, animate: Bool) {
    panel.setFrame(frame, display: display, animate: animate)
  }

  // MARK: - NSWindowDelegate

  nonisolated package func windowDidMove(_ notification: Notification) {
    MainActor.assumeIsolated { [weak self] in
      guard let self else { return }
      onMove?(panel.frame)
    }
  }
}

/// The live Space-change subscription.
@MainActor
package final class LiveWorkspaceObserver: WorkspaceObserving {

  package init() {}

  package func observeActiveSpaceChanges(
    _ callback: @escaping @MainActor () -> Void
  ) -> any WorkspaceObservation {
    let token = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
    ) { _ in
      MainActor.assumeIsolated { callback() }
    }
    return Observation(token: token)
  }

  /// Owns the opaque token, so nothing outside this module ever holds one.
  ///
  /// `cancel()` and `deinit` are both idempotent: removing twice is a no-op, and
  /// the alternative — cancelling in only one place — is the leak that outlives
  /// the host.
  private final class Observation: WorkspaceObservation {
    private var token: (any NSObjectProtocol)?

    init(token: any NSObjectProtocol) { self.token = token }

    func cancel() {
      guard let token else { return }
      self.token = nil
      NSWorkspace.shared.notificationCenter.removeObserver(token)
    }

    deinit { cancel() }
  }
}

/// Borderless non-activating panel that accepts key focus for text editing without taking main
/// status from the window behind it (#5746).
private final class KeyCapableOverlayPanel: NSPanel {
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
}
