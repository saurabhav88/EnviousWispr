import AppKit
import SwiftUI

/// One temporary companion for the current Permissions screen. Only macOS can approve
/// access. This reads window geometry, never window titles, pixels or control contents.
@MainActor
@Observable
final class SetupAccessibilityPanel {
  private(set) var inline = false
  // Both hosts belong to the same request. A weak binding keeps the floating
  // hosting controller from retaining the panel that owns it.
  private var step = SetupAccessibilityGuide.Step.add
  var selection: Binding<SetupAccessibilityGuide.Step> {
    Binding(get: { [weak self] in self?.step ?? .add }, set: { [weak self] in self?.step = $0 })
  }
  @ObservationIgnored private var tracking: Task<Void, Never>?
  @ObservationIgnored private var panel: NSPanel?

  func dismiss() {
    endPresentation()
    step = .add
  }

  private func endPresentation() {
    tracking?.cancel()
    tracking = nil
    panel?.orderOut(nil)
    panel = nil
    inline = false
  }

  func showInline() {
    endPresentation()
    inline = true
  }

  func show(dictationKey: String) {
    endPresentation()
    tracking = Task { [weak self] in
      while !Task.isCancelled {
        let target = await Self.settingsWindow()
        guard !Task.isCancelled, let self else { return }
        self.position(beside: target, dictationKey: dictationKey)
        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
      }
    }
  }

  /// Settings presents the Applications picker at modal level while active, normal
  /// level when inactive. Its Add button can extend beyond the main pane (#5501).
  struct Footprint {
    let pane: CGRect
    let occupied: CGRect

    nonisolated init?(pid: pid_t, windows: [[String: Any]]) {
      var normal: [CGRect] = []
      var sheets: [CGRect] = []
      for entry in windows {
        guard entry[kCGWindowOwnerPID as String] as? pid_t == pid,
          let layer = entry[kCGWindowLayer as String] as? Int,
          let bounds = entry[kCGWindowBounds as String] as? NSDictionary,
          let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary), !rect.isEmpty
        else { continue }
        switch layer {
        case NSWindow.Level.normal.rawValue: normal.append(rect)
        case NSWindow.Level.modalPanel.rawValue: sheets.append(rect)
        default: continue  // Menus and transient decoration are not approval windows.
        }
      }
      guard let main = normal.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
      pane = main
      occupied = (normal + sheets).reduce(main) { area, rect in
        main.intersects(rect) ? area.union(rect) : area
      }
    }
  }

  /// LaunchServices can block on bundle IDs (#4604). Keep the system query off main.
  @concurrent private static func settingsWindow() async -> (pid_t, Footprint)? {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
    guard let pid = apps.first(where: { !$0.isTerminated })?.processIdentifier,
      let list = CGWindowListCopyWindowInfo(
        [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]],
      let footprint = Footprint(pid: pid, windows: list)
    else { return nil }
    return (pid, footprint)
  }

  private func position(beside target: (pid_t, Footprint)?, dictationKey: String) {
    guard let (pid, footprint) = target else {
      // The pane can launch after the press. Once seen, closing it ends this presentation.
      if panel != nil { dismiss() }
      return
    }
    let screens = NSScreen.screens
    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, !NSApp.isHidden,
      let primary = screens.first
    else {
      panel?.orderOut(nil)
      return
    }
    var occupied = footprint.occupied
    occupied.origin.y = primary.frame.maxY - occupied.maxY
    guard let frame = Self.placement(settings: occupied, displays: screens.map(\.visibleFrame)) else {
      // Keep the current step while a sheet temporarily crowds out the panel.
      if footprint.occupied != footprint.pane { panel?.orderOut(nil) } else { showInline() }
      return
    }
    let window = panel ?? makePanel(dictationKey: dictationKey)
    panel = window
    if window.frame != frame { window.setFrame(frame, display: true) }
    if !window.isVisible { window.orderFrontRegardless() }
  }

  /// AppKit points. Leave the user's Settings window alone, including on a second display.
  static func placement(settings: CGRect, displays: [CGRect]) -> CGRect? {
    func area(_ frame: CGRect) -> CGFloat {
      let intersection = settings.intersection(frame)
      return intersection.isNull ? 0 : intersection.width * intersection.height
    }
    guard let screen = displays.max(by: { area($0) < area($1) }), area(screen) > 0 else { return nil }
    let gap = DesignSpacing.xl
    let safe = screen.insetBy(dx: gap, dy: gap)
    let height = min(644, safe.height)
    guard height >= 520 else { return nil }
    let y = min(max(safe.minY, settings.midY - height / 2), safe.maxY - height)
    let right = settings.maxX + gap
    let left = settings.minX - gap
    if safe.maxX - right >= 340 {
      return CGRect(x: right, y: y, width: min(396, safe.maxX - right), height: height)
    }
    if left - safe.minX >= 340 {
      let width = min(396, left - safe.minX)
      return CGRect(x: left - width, y: y, width: width, height: height)
    }
    return nil
  }

  private func makePanel(dictationKey: String) -> NSPanel {
    let window = GuideWindow(
      contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
      backing: .buffered, defer: false)
    window.title = String(localized: "Accessibility")
    window.isReleasedWhenClosed = false
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = true
    window.level = .floating
    window.hidesOnDeactivate = false
    window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    let hide: () -> Void = { [weak self] in self?.dismiss() }
    window.hideGuide = hide
    let host = NSHostingController(
      rootView: SetupAccessibilityGuide(dictationKey: dictationKey, hide: hide, step: selection))
    host.sizingOptions = []
    window.contentViewController = host
    return window
  }
}

private final class GuideWindow: NSPanel {
  var hideGuide: (() -> Void)?
  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { false }
  override func cancelOperation(_ sender: Any?) { hideGuide?() }
}
