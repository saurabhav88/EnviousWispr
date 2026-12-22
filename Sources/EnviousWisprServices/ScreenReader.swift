@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import Foundation
import os

/// The one owner of "may the app look at this screen now, and what did it see?" (#5556).
///
/// One take at a time. `begin` runs after the recording has started, refuses before any request when
/// the target is off limits, and otherwise reads on its own background lane. Delivery asks once and
/// never waits: an answer that is not there yet is an answer that is not used.
///
/// What it keeps is a yes or no and the text box it belongs to. A page address is looked at inside
/// the read and dropped there. Nothing from here is logged, saved or sent anywhere.
@MainActor
package final class ScreenReader {
  /// How a take's read ended. The raw value is the `screen_read` telemetry value.
  package enum Outcome: String, CaseIterable, Sendable {
    /// The user turned the setting off.
    case off
    /// A skipped app, a password app, a password box, a remote desktop, or our own app.
    case skipped
    case noAccess = "no_access"
    /// The app gave no text box to look at.
    case unreadable
    /// No answer by delivery.
    case late
    case ready
  }

  /// The take's target and the settings frozen for it.
  package struct Target: Sendable {
    package let pid: pid_t
    package let bundleID: String?
    /// A remote desktop or virtual machine: its screen belongs to another computer.
    package let isRemoteDesktop: Bool

    package init(pid: pid_t, bundleID: String?, isRemoteDesktop: Bool) {
      self.pid = pid
      self.bundleID = bundleID
      self.isRemoteDesktop = isRemoteDesktop
    }
  }

  /// The system questions, so a test can count them.
  package struct System: Sendable {
    package var isTrusted: @Sendable () -> Bool
    package var isSecureInputOn: @Sendable () -> Bool
    package var focusedElement: @Sendable (_ pid: pid_t, _ timeout: Float) -> AXUIElement?
    package var attribute:
      @Sendable (_ element: AXUIElement, _ name: String, _ timeout: Float) -> (AXError, CFTypeRef?)
    package var isSettable:
      @Sendable (_ element: AXUIElement, _ name: String, _ timeout: Float) -> Bool
    /// The one question put at delivery. It is bounded, and "no answer" means no layout.
    package var lineEdges: @Sendable (_ element: AXUIElement) -> LineEdges?
    package var wait: @Sendable (_ seconds: Double) -> Void

    package init(
      isTrusted: @escaping @Sendable () -> Bool,
      isSecureInputOn: @escaping @Sendable () -> Bool,
      focusedElement: @escaping @Sendable (pid_t, Float) -> AXUIElement?,
      attribute: @escaping @Sendable (AXUIElement, String, Float) -> (AXError, CFTypeRef?),
      isSettable: @escaping @Sendable (AXUIElement, String, Float) -> Bool,
      lineEdges: @escaping @Sendable (AXUIElement) -> LineEdges?,
      wait: @escaping @Sendable (Double) -> Void
    ) {
      self.isTrusted = isTrusted
      self.isSecureInputOn = isSecureInputOn
      self.focusedElement = focusedElement
      self.attribute = attribute
      self.isSettable = isSettable
      self.lineEdges = lineEdges
      self.wait = wait
    }
  }

  /// Crosses from the lane to the main actor. The element is only compared there, never messaged.
  private struct Reading: @unchecked Sendable {
    let outcome: Outcome
    var mailBody: AXUIElement?
  }

  private let system: System
  private let lane = DispatchQueue(label: "com.enviouswispr.screen-reader", qos: .utility)
  /// The current take. A read for an older one stops at its next request and its answer is dropped.
  private let generation = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  private var target: Target?
  private var reading: Reading?

  package init(system: System = .live) {
    self.system = system
  }

  /// Starts this take's read. Call after the recording has started. The task ends when the read does;
  /// it is for tests, and nil when nothing was read. Delivery never waits for it.
  @discardableResult
  package func begin(_ target: Target?, enabled: Bool, skippedApps: [String])
    -> Task<Void, Never>?
  {
    let take = advance()
    self.target = target
    if let refusal = refusal(target, enabled: enabled, skippedApps: skippedApps) {
      reading = Reading(outcome: refusal)
      return nil
    }
    guard let target, let bundleID = target.bundleID else { return nil }
    reading = nil
    let system = system
    let generation = generation
    let lane = lane
    return Task { [weak self] in
      let result = await withCheckedContinuation { continuation in
        lane.async {
          continuation.resume(
            returning: Self.read(
              pid: target.pid, bundleID: bundleID, system: system,
              isCurrent: { generation.withLock { $0 } == take }))
        }
      }
      self?.finish(result, take: take)
    }
  }

  /// The user turned the setting off or skipped an app. Only ever takes evidence away.
  package func settingsChanged(enabled: Bool, skippedApps: [String]) {
    guard let target else { return }
    if !enabled {
      drop(.off)
    } else if Self.isSkipped(target.bundleID, skippedApps) {
      drop(.skipped)
    }
  }

  /// The take is over, however it ended.
  package func end() {
    _ = advance()
    target = nil
    reading = nil
  }

  /// What this take's read came to, asked once at delivery.
  package var outcome: Outcome { reading?.outcome ?? .late }

  /// Whether `element` is the message of an email, as far as this take's read knows.
  package func isMailBody(_ element: AXUIElement) -> Bool {
    reading?.mailBody.map { CFEqual($0, element) } ?? false
  }

  /// Where the cursor is in `element`'s line, or nil when the app does not say.
  package func lineEdges(of element: AXUIElement) -> LineEdges? { system.lineEdges(element) }

  private func finish(_ result: Reading, take: UInt64) {
    guard generation.withLock({ $0 }) == take, target != nil else { return }
    reading = result
  }

  private func drop(_ outcome: Outcome) {
    _ = advance()
    reading = Reading(outcome: outcome)
  }

  private func advance() -> UInt64 {
    generation.withLock {
      $0 += 1
      return $0
    }
  }

  // MARK: - Before any request

  private func refusal(_ target: Target?, enabled: Bool, skippedApps: [String]) -> Outcome? {
    guard enabled else { return .off }
    guard system.isTrusted() else { return .noAccess }
    guard let target, let bundleID = target.bundleID else { return .unreadable }
    guard !AppBundleIdentity.isOurs(bundleID), !Self.isSkipped(bundleID, skippedApps),
      !PasswordApp.contains(bundleID), !target.isRemoteDesktop, !system.isSecureInputOn()
    else { return .skipped }
    return nil
  }

  private static func isSkipped(_ bundleID: String?, _ skippedApps: [String]) -> Bool {
    guard let bundleID else { return false }
    return skippedApps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
  }

  // MARK: - On the lane

  /// One request may take this long. Measured 2026-12-21: a whole walk takes 0.5 to 22 ms.
  private nonisolated static let requestTimeout: Float = 0.25
  private nonisolated static let deadlineSeconds = 2.0
  /// Measured depths were 8 to 31 (#5556, M2).
  private nonisolated static let maxDepth = 80

  private nonisolated static func read(
    pid: pid_t, bundleID: String, system: System, isCurrent: () -> Bool
  ) -> Reading {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(deadlineSeconds)
    func mayContinue() -> Bool { isCurrent() && clock.now < deadline }

    // Chromium and Electron apps can take a moment to build their accessibility tree.
    var focused: AXUIElement?
    for attempt in 0..<3 where focused == nil {
      if attempt > 0 { system.wait(0.3) }
      guard mayContinue() else { return Reading(outcome: .late) }
      focused = system.focusedElement(pid, requestTimeout)
    }
    guard let focused else { return Reading(outcome: .unreadable) }

    guard mayContinue() else { return Reading(outcome: .late) }
    let (error, value) = system.attribute(focused, kAXSubroleAttribute, requestTimeout)
    guard !SelectionReader.isSecureField(SelectionReader.resolveSubrole(error: error, value: value))
    else { return Reading(outcome: .skipped) }

    guard mayContinue() else { return Reading(outcome: .late) }
    guard let role = string(system.attribute(focused, kAXRoleAttribute, requestTimeout)) else {
      return Reading(outcome: .unreadable)
    }
    let settable =
      role == "AXWebArea" && mayContinue()
      && system.isSettable(focused, kAXValueAttribute, requestTimeout)
    guard MailDestination.isMessageBox(.init(role: role, isValueSettable: settable)) else {
      return Reading(outcome: .ready)
    }
    if MailDestination.isAppListed(bundleID) {
      return Reading(outcome: .ready, mailBody: focused)
    }

    var pages: [URL] = []
    var element = focused
    for _ in 0..<maxDepth {
      guard mayContinue() else { return Reading(outcome: .late) }
      let role = string(system.attribute(element, kAXRoleAttribute, requestTimeout))
      if role == kAXApplicationRole { break }
      if role == "AXWebArea" {
        guard mayContinue() else { return Reading(outcome: .late) }
        if let page = url(system.attribute(element, kAXURLAttribute, requestTimeout)) {
          pages.append(page)
        }
      }
      guard mayContinue() else { return Reading(outcome: .late) }
      let (error, parent) = system.attribute(element, kAXParentAttribute, requestTimeout)
      guard error == .success, let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else {
        break
      }
      element = unsafeDowncast(parent, to: AXUIElement.self)
    }
    return Reading(
      outcome: .ready, mailBody: MailDestination.isWebMail(pages: pages) ? focused : nil)
  }

  private nonisolated static func string(_ answer: (AXError, CFTypeRef?)) -> String? {
    answer.0 == .success ? answer.1 as? String : nil
  }

  private nonisolated static func url(_ answer: (AXError, CFTypeRef?)) -> URL? {
    guard answer.0 == .success, let value = answer.1 else { return nil }
    return value as? URL ?? (value as? String).flatMap(URL.init(string:))
  }
}

extension ScreenReader.System {
  /// Fresh handles only: a timeout set here must never reach a handle the paste path holds.
  package static let live = ScreenReader.System(
    isTrusted: { AXIsProcessTrusted() },
    isSecureInputOn: { IsSecureEventInputEnabled() },
    focusedElement: { pid, timeout in
      // Chrome shows no text box until it is asked for its role. The question asked when the app
      // came to the front goes unanswered while Chrome is still opening, so each read asks again.
      _ = AccessibilityWake.requestRole(ofAppWithPID: pid, messagingTimeout: Double(timeout))
      let app = AXUIElementCreateApplication(pid)
      AXUIElementSetMessagingTimeout(app, timeout)
      var value: CFTypeRef?
      guard
        AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &value)
          == .success,
        let value, CFGetTypeID(value) == AXUIElementGetTypeID()
      else { return nil }
      return unsafeDowncast(value, to: AXUIElement.self)
    },
    attribute: { element, name, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var value: CFTypeRef?
      let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
      return (error, value)
    },
    isSettable: { element, name, timeout in
      AXUIElementSetMessagingTimeout(element, timeout)
      var settable: DarwinBoolean = false
      return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success
        && settable.boolValue
    },
    lineEdges: { LineEdges.read(from: $0) },
    wait: { Thread.sleep(forTimeInterval: $0) })
}
