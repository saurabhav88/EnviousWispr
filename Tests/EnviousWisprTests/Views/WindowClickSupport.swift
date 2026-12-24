import AppKit
import Testing

/// Sends one left click to `window` at `location` (window coordinates).
///
/// macOS 26 backs some SwiftUI buttons with an AppKit control that stays inside the press until it
/// reads the release from the app's event queue. A release sent only after the press returns never
/// arrives, and the test hangs. So the release is put at the front of the queue first; when nothing
/// in the press took it, it is still there, and it is taken back and sent by hand. A release that
/// belongs to another window stays in the queue.
@MainActor
func sendClick(at location: NSPoint, in window: NSWindow) throws {
  func event(_ type: NSEvent.EventType) throws -> NSEvent {
    try #require(
      NSEvent.mouseEvent(
        with: type, location: location, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
  }
  let app = NSApplication.shared
  func firstRelease(dequeue: Bool) -> NSEvent? {
    app.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: dequeue)
  }
  let press = try event(.leftMouseDown)
  app.postEvent(try event(.leftMouseUp), atStart: true)
  window.sendEvent(press)
  if firstRelease(dequeue: false)?.windowNumber == window.windowNumber,
    let release = firstRelease(dequeue: true)
  {
    window.sendEvent(release)
  }
}
