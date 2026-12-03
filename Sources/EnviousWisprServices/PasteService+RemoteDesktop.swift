import AppKit
import ApplicationServices
import EnviousWisprCore
import Foundation

extension PasteService {

  /// State of Apple Screen Sharing's `Edit > Use Shared Clipboard` menu item (#1070).
  public enum ScreenSharingClipboardState: Equatable, Sendable {
    case on
    case off
    case unreadable
  }

  /// Resource key for `Edit > Use Shared Clipboard` in Screen Sharing's `MainMenu.loctable`.
  private static let screenSharingSharedClipboardLoctableKey = "100521.title"
  private static let screenSharingSharedClipboardFallbackTitle = "Use Shared Clipboard"

  /// Pure helper: interpret `AXMenuItemMarkChar` read outcome for the Shared Clipboard menu item.
  public static func screenSharingClipboardState(
    markCharRead: AXError,
    markChar: String?,
    itemFound: Bool
  ) -> ScreenSharingClipboardState {
    guard itemFound else { return .unreadable }
    switch markCharRead {
    case .success:
      guard let markChar else { return .unreadable }
      let trimmed = markChar.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? .off : .on
    case .noValue:
      return .off
    default:
      return .unreadable
    }
  }

  /// Pure helper: collect every localized title for `Edit > Use Shared Clipboard` from Screen
  /// Sharing's `MainMenu.loctable` plist data so per-app language overrides still match cleanly.
  public static func sharedClipboardTitles(fromLoctableData data: Data?) -> Set<String> {
    var titles: Set<String> = [screenSharingSharedClipboardFallbackTitle]
    guard
      let data,
      let plist = try? PropertyListSerialization.propertyList(
        from: data, options: [], format: nil) as? [String: Any]
    else { return titles }
    for (_, localeValue) in plist {
      guard let entries = localeValue as? [String: Any],
        let raw = entries[screenSharingSharedClipboardLoctableKey] as? String
      else { continue }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, trimmed != screenSharingSharedClipboardLoctableKey else { continue }
      titles.insert(trimmed)
    }
    return titles
  }

  /// Resolve localized `Edit > Use Shared Clipboard` titles from Screen Sharing's bundle.
  private static func sharedClipboardTitles(for bundleURL: URL?) -> Set<String> {
    let loctableURL =
      bundleURL?
      .appendingPathComponent("Contents/Resources/MainMenu.loctable")
    let data = loctableURL.flatMap { try? Data(contentsOf: $0) }
    return sharedClipboardTitles(fromLoctableData: data)
  }

  /// Remaining seconds on a monotonic deadline, or nil once expired.
  private static func remainingSeconds(until deadline: ContinuousClock.Instant) -> Float? {
    let remaining = ContinuousClock.now.duration(to: deadline)
    guard remaining > .zero else { return nil }
    let seconds =
      Double(remaining.components.seconds)
      + Double(remaining.components.attoseconds) / 1_000_000_000_000_000_000.0
    guard seconds > 0 else { return nil }
    return Float(seconds)
  }

  /// Install the remaining cumulative timeout on a fresh handle before an AX call.
  private static func admitFreshHandle(
    _ element: AXUIElement, deadline: ContinuousClock.Instant
  ) -> Bool {
    guard let timeout = remainingSeconds(until: deadline) else { return false }
    return AXUIElementSetMessagingTimeout(element, timeout) == .success
  }

  /// Bounded Accessibility probe of Apple Screen Sharing's `Edit > Use Shared Clipboard` state.
  ///
  /// Uses a single monotonic cumulative deadline (`budgetMs`) across every AX call on fresh
  /// handles, locates the Edit menu by its language-independent `⌘V` shortcut first, and matches
  /// `Use Shared Clipboard` against all localizations in `MainMenu.loctable`. Fails closed
  /// (`.unreadable`) on budget exhaustion, late responses past deadline, or any AX failure.
  @MainActor
  public static func screenSharingSharedClipboardState(
    pid: pid_t,
    bundleURL: URL?,
    budgetMs: Int = 250
  ) -> ScreenSharingClipboardState {
    guard AXIsProcessTrusted(), budgetMs > 0 else { return .unreadable }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(budgetMs))
    let titles = sharedClipboardTitles(for: bundleURL)

    let app = AXUIElementCreateApplication(pid)
    guard admitFreshHandle(app, deadline: deadline) else { return .unreadable }
    var menuBarRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &menuBarRef) == .success,
      ContinuousClock.now <= deadline,
      let menuBarElement = asAXUIElement(menuBarRef)
    else { return .unreadable }

    guard admitFreshHandle(menuBarElement, deadline: deadline) else { return .unreadable }
    var topItemsRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(
        menuBarElement, kAXChildrenAttribute as CFString, &topItemsRef) == .success,
      ContinuousClock.now <= deadline,
      let topItems = topItemsRef as? [AXUIElement]
    else { return .unreadable }

    // Locate the Edit menu by its language-independent ⌘V Paste item first, falling back to any
    // top-level menu that directly contains a matching Use Shared Clipboard title.
    var fallbackMatchedItem: AXUIElement?
    var editMenuMatchedItem: AXUIElement?

    for topItem in topItems {
      guard admitFreshHandle(topItem, deadline: deadline) else { return .unreadable }
      var topChildrenRef: CFTypeRef?
      let subErr = AXUIElementCopyAttributeValue(
        topItem, kAXChildrenAttribute as CFString, &topChildrenRef)
      guard ContinuousClock.now <= deadline else { return .unreadable }
      guard subErr == .success, let menus = topChildrenRef as? [AXUIElement] else { continue }

      for menu in menus {
        guard admitFreshHandle(menu, deadline: deadline) else { return .unreadable }
        var itemsRef: CFTypeRef?
        let itemsErr = AXUIElementCopyAttributeValue(
          menu, kAXChildrenAttribute as CFString, &itemsRef)
        guard ContinuousClock.now <= deadline else { return .unreadable }
        guard itemsErr == .success, let menuItems = itemsRef as? [AXUIElement] else { continue }

        var menuHasPasteShortcut = false
        var matchedInThisMenu: AXUIElement?

        for item in menuItems {
          guard admitFreshHandle(item, deadline: deadline) else { return .unreadable }
          var titleRef: CFTypeRef?
          if AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleRef)
            == .success,
            let title = titleRef as? String,
            titles.contains(title.trimmingCharacters(in: .whitespacesAndNewlines))
          {
            matchedInThisMenu = item
          }
          guard ContinuousClock.now <= deadline else { return .unreadable }

          if !menuHasPasteShortcut {
            guard admitFreshHandle(item, deadline: deadline) else { return .unreadable }
            var cmdRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(item, "AXMenuItemCmdChar" as CFString, &cmdRef)
              == .success,
              let cmd = cmdRef as? String, cmd.lowercased() == "v"
            {
              guard ContinuousClock.now <= deadline, admitFreshHandle(item, deadline: deadline)
              else { return .unreadable }
              var modRef: CFTypeRef?
              if AXUIElementCopyAttributeValue(
                item, "AXMenuItemCmdModifiers" as CFString, &modRef) == .success,
                let mod = modRef as? Int, isPasteShortcut(cmdChar: cmd, modifiers: mod)
              {
                menuHasPasteShortcut = true
              }
            }
            guard ContinuousClock.now <= deadline else { return .unreadable }
          }
        }

        if let matchedInThisMenu {
          if menuHasPasteShortcut {
            editMenuMatchedItem = matchedInThisMenu
            break
          } else if fallbackMatchedItem == nil {
            fallbackMatchedItem = matchedInThisMenu
          }
        }
      }
      if editMenuMatchedItem != nil { break }
    }

    guard let targetItem = editMenuMatchedItem ?? fallbackMatchedItem else { return .unreadable }
    guard admitFreshHandle(targetItem, deadline: deadline) else { return .unreadable }
    var markRef: CFTypeRef?
    let markErr = AXUIElementCopyAttributeValue(
      targetItem, "AXMenuItemMarkChar" as CFString, &markRef)
    guard ContinuousClock.now <= deadline else { return .unreadable }
    return screenSharingClipboardState(
      markCharRead: markErr, markChar: markRef as? String, itemFound: true)
  }

  /// Read the `AXIdentifier` of `element`'s owning window (`AXWindow`), or of `element` itself
  /// when `element` is already a window, without permanently mutating `element`'s timeout.
  @MainActor
  public static func windowIdentifier(
    of element: AXUIElement?,
    timeout: Double = 0.25
  ) -> PasteFocusWindowIdentifier {
    guard AXIsProcessTrusted(), let element, timeout > 0 else { return .unreadable }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
    // Reset the caller-owned handle's messaging timeout back to 0 (system default) on exit so a
    // late read leaving a few milliseconds on `deadline` never leaves a tiny bound behind.
    defer { _ = AXUIElementSetMessagingTimeout(element, 0) }
    guard admitFreshHandle(element, deadline: deadline) else { return .unreadable }
    var windowRef: CFTypeRef?
    let winErr = AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &windowRef)
    guard ContinuousClock.now <= deadline else { return .unreadable }

    let windowElement: AXUIElement
    if winErr == .success, let w = asAXUIElement(windowRef) {
      windowElement = w
    } else if winErr == .noValue || winErr == .attributeUnsupported {
      // `element` might itself be the window (e.g. `AXStandardWindow`).
      var roleRef: CFTypeRef?
      guard admitFreshHandle(element, deadline: deadline),
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
        ContinuousClock.now <= deadline,
        (roleRef as? String) == (kAXWindowRole as String)
      else { return .unreadable }
      windowElement = element
    } else {
      return .unreadable
    }

    return windowIdentifier(ofWindow: windowElement, deadline: deadline)
  }

  /// Read `AXIdentifier` of a known window element under a monotonic deadline.
  @MainActor
  public static func windowIdentifier(
    ofWindow window: AXUIElement?,
    timeout: Double = 0.25
  ) -> PasteFocusWindowIdentifier {
    guard AXIsProcessTrusted(), let window, timeout > 0 else { return .unreadable }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
    return windowIdentifier(ofWindow: window, deadline: deadline)
  }

  @MainActor
  private static func windowIdentifier(
    ofWindow window: AXUIElement,
    deadline: ContinuousClock.Instant
  ) -> PasteFocusWindowIdentifier {
    defer { _ = AXUIElementSetMessagingTimeout(window, 0) }
    guard admitFreshHandle(window, deadline: deadline) else { return .unreadable }
    var idRef: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(window, kAXIdentifierAttribute as CFString, &idRef)
    guard ContinuousClock.now <= deadline else { return .unreadable }
    switch err {
    case .success:
      guard let raw = idRef as? String else { return .unreadable }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? .absent : .value(trimmed)
    case .noValue, .attributeUnsupported:
      return .absent
    default:
      return .unreadable
    }
  }

  /// Read `AXWindow` of a focused element (used by manual paste to pin both field and window).
  @MainActor
  public static func windowOfElement(
    _ element: AXUIElement?,
    timeout: Double = 0.25
  ) -> AXUIElement? {
    guard AXIsProcessTrusted(), let element, timeout > 0 else { return nil }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(Int(timeout * 1000)))
    defer { _ = AXUIElementSetMessagingTimeout(element, 0) }
    guard admitFreshHandle(element, deadline: deadline) else { return nil }
    var winRef: CFTypeRef?
    guard
      AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef) == .success,
      ContinuousClock.now <= deadline,
      let win = asAXUIElement(winRef)
    else { return nil }
    return win
  }

  /// Read an application's current `AXFocusedUIElement` and `AXFocusedWindow` under one monotonic
  /// deadline, returning nil if unreadable or expired.
  @MainActor
  public static func focusedElementAndWindow(
    pid: pid_t,
    budgetMs: Int = 150
  ) -> (element: AXUIElement?, window: AXUIElement?)? {
    guard AXIsProcessTrusted(), budgetMs > 0 else { return nil }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(budgetMs))
    let app = AXUIElementCreateApplication(pid)
    guard admitFreshHandle(app, deadline: deadline) else { return nil }
    var elemRef: CFTypeRef?
    let elemErr = AXUIElementCopyAttributeValue(
      app, kAXFocusedUIElementAttribute as CFString, &elemRef)
    guard ContinuousClock.now <= deadline else { return nil }
    let element: AXUIElement?
    if elemErr == .success {
      guard let e = asAXUIElement(elemRef) else { return nil }
      element = e
    } else if elemErr == .noValue || elemErr == .attributeUnsupported {
      element = nil
    } else {
      return nil
    }

    guard admitFreshHandle(app, deadline: deadline) else { return nil }
    var winRef: CFTypeRef?
    let winErr = AXUIElementCopyAttributeValue(
      app, kAXFocusedWindowAttribute as CFString, &winRef)
    guard ContinuousClock.now <= deadline else { return nil }
    let window: AXUIElement?
    if winErr == .success {
      guard let w = asAXUIElement(winRef) else { return nil }
      window = w
    } else if winErr == .noValue || winErr == .attributeUnsupported {
      window = nil
    } else {
      return nil
    }
    return (element, window)
  }

  /// Sample an application's focused element, window, diagnostics, and text-field role under ONE
  /// shared monotonic cumulative deadline, resetting every caller/element messaging timeout on exit
  /// (#1070). Returns nil if the client does not answer within `budgetMs`.
  @MainActor
  public static func sampleManualFocus(
    pid: pid_t,
    overrideElement: AXUIElement? = nil,
    budgetMs: Int = 150
  ) -> (
    element: AXUIElement?, window: AXUIElement?, diagnostics: PasteElementDiagnostics,
    roleIsTextField: Bool
  )? {
    guard AXIsProcessTrusted(), budgetMs > 0 else { return nil }
    let deadline = ContinuousClock.now.advanced(by: .milliseconds(budgetMs))
    let app = AXUIElementCreateApplication(pid)

    var sampledElement: AXUIElement?
    var sampledWindow: AXUIElement?

    if overrideElement == nil {
      guard admitFreshHandle(app, deadline: deadline) else { return nil }
      var elemRef: CFTypeRef?
      let elemErr = AXUIElementCopyAttributeValue(
        app, kAXFocusedUIElementAttribute as CFString, &elemRef)
      guard ContinuousClock.now <= deadline else { return nil }
      if elemErr == .success {
        guard let e = asAXUIElement(elemRef) else { return nil }
        sampledElement = e
      } else if elemErr != .noValue && elemErr != .attributeUnsupported {
        return nil
      }
    }

    let element = overrideElement ?? sampledElement
    guard let element else {
      return (nil, nil, .missing, false)
    }

    defer { _ = AXUIElementSetMessagingTimeout(element, 0) }

    // 1. Read owning window of `element` first, falling back to `app`'s focused window under the
    //    same monotonic deadline.
    guard admitFreshHandle(element, deadline: deadline) else { return nil }
    var winRef: CFTypeRef?
    let winErr = AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &winRef)
    guard ContinuousClock.now <= deadline else { return nil }
    if winErr == .success, let w = asAXUIElement(winRef) {
      sampledWindow = w
    } else if winErr == .noValue || winErr == .attributeUnsupported {
      guard admitFreshHandle(app, deadline: deadline) else { return nil }
      var appWinRef: CFTypeRef?
      let appWinErr = AXUIElementCopyAttributeValue(
        app, kAXFocusedWindowAttribute as CFString, &appWinRef)
      guard ContinuousClock.now <= deadline else { return nil }
      if appWinErr == .success {
        sampledWindow = asAXUIElement(appWinRef)
      } else if appWinErr != .noValue && appWinErr != .attributeUnsupported {
        return nil
      }
    } else {
      return nil
    }

    // 2. Read role ONCE (used for both `diagnostics.role` and `roleIsTextField`).
    guard admitFreshHandle(element, deadline: deadline) else { return nil }
    var roleRef: CFTypeRef?
    let roleErr = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
    guard ContinuousClock.now <= deadline else { return nil }
    guard roleErr == .success,
      let rawRole = roleRef as? String,
      let sanitizedRole = PasteElementDiagnostics.sanitizedAXAttribute(rawRole)
    else {
      return (element, sampledWindow, .unavailable, false)
    }
    let isTextField = textRoles.contains(rawRole)

    // 3. Read subrole under the same deadline.
    guard admitFreshHandle(element, deadline: deadline) else { return nil }
    var subroleRef: CFTypeRef?
    let subroleErr = AXUIElementCopyAttributeValue(
      element, kAXSubroleAttribute as CFString, &subroleRef)
    guard ContinuousClock.now <= deadline else { return nil }
    let subroleRead = PasteElementDiagnostics.classifySubroleRead(
      error: subroleErr, value: subroleRef)
    let subrole =
      subroleErr == .success
      ? PasteElementDiagnostics.sanitizedAXAttribute(subroleRef as? String) : nil

    let subroleStatus: String =
      subroleErr == .success
      ? (subrole == nil ? "missing" : "present")
      : "unavailable"
    let diagnostics = PasteElementDiagnostics(
      role: sanitizedRole,
      subrole: subrole,
      roleSource: "captured_target",
      subroleStatus: subroleStatus,
      subroleRead: subroleRead)
    return (element, sampledWindow, diagnostics, isTextField)
  }

  /// Safe type-checked cast from `CFTypeRef` to `AXUIElement` so malformed cross-process AX
  /// responses never trap (#1070).
  private static func asAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
    guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
    return (ref as! AXUIElement)
  }

  /// Explicitly verify BOTH the focused element AND the focused window of `pid` still match the
  /// sampled handles under one monotonic deadline (#1070). Used after Screen Sharing's focus bounce
  /// and before manual remote paste so switching to a second remote window is always caught.
  @MainActor
  public static func focusedElementAndWindowMatch(
    pid: pid_t,
    expectedElement: AXUIElement?,
    expectedWindow: AXUIElement?,
    budgetMs: Int = 150
  ) -> Bool {
    focusedElementAndWindowMatch(expectedElement: expectedElement, expectedWindow: expectedWindow) {
      focusedElementAndWindow(pid: pid, budgetMs: budgetMs)
    }
  }

  @MainActor
  static func focusedElementAndWindowMatch(
    expectedElement: AXUIElement?,
    expectedWindow: AXUIElement?,
    sampleFocus: () -> (element: AXUIElement?, window: AXUIElement?)?
  ) -> Bool {
    guard let expectedElement, let expectedWindow else { return false }
    guard let current = sampleFocus() else { return false }
    guard let currentElement = current.element,
      let currentWindow = current.window,
      CFEqual(currentElement, expectedElement),
      CFEqual(currentWindow, expectedWindow)
    else {
      return false
    }
    return true
  }

  /// Cooperatively bounce activation away from Apple Screen Sharing and immediately back so
  /// Screen Sharing runs `applicationDidBecomeActive:` and pushes the newly written local clipboard
  /// to the remote Mac (#1070, measured 19-34 ms).
  ///
  /// Uses one monotonic cancellable deadline:
  /// 1. Only runs while `targetApp` is alive and frontmost.
  /// 2. Installs a `defer` handback guard BEFORE the first activation request so ANY early exit
  ///    (timeout, cancellation, AX stall, or late focus arrival) returns focus to Screen Sharing
  ///    whenever Screen Sharing is still alive and EnviousWispr is frontmost.
  /// 3. Confirms EnviousWispr actually becomes active before yielding back, and yields back only
  ///    while EnviousWispr still owns activation.
  /// 4. Requires the remaining budget to accommodate the full `settleMs` BEFORE sleeping, and
  ///    re-checks the deadline AFTER waking.
  /// 5. Returns `true` only if Screen Sharing is alive and frontmost when the settle finishes.
  @MainActor
  public static func bounceFocusForScreenSharing(
    targetApp: NSRunningApplication,
    totalBudgetMs: Int = TimingConstants.screenSharingClipboardSyncBudgetMs,
    settleMs: Int = TimingConstants.screenSharingClipboardSyncSettleMs
  ) async -> Bool {
    let targetPID = targetApp.processIdentifier
    let ownPID = ProcessInfo.processInfo.processIdentifier
    return await bounceFocusForScreenSharing(
      targetPID: targetPID,
      ownPID: ownPID,
      totalBudgetMs: totalBudgetMs,
      settleMs: settleMs,
      now: { ContinuousClock.now },
      sleep: { duration in try await Task.sleep(for: duration) },
      frontmostPID: { NSWorkspace.shared.frontmostApplication?.processIdentifier },
      isTargetTerminated: { targetApp.isTerminated },
      activateSelfAX: { timeout in _ = forceActivateApp(pid: ownPID, messagingTimeout: timeout) },
      activateSelfAppKit: { _ = NSRunningApplication.current.activate() },
      yieldToTarget: { NSApp.yieldActivation(to: targetApp) },
      activateTargetAX: { timeout in
        _ = forceActivateApp(pid: targetPID, messagingTimeout: timeout)
      },
      activateTargetAppKit: { _ = targetApp.activate() }
    )
  }

  /// Seam-testable core of `bounceFocusForScreenSharing(targetApp:totalBudgetMs:settleMs:)`.
  @MainActor
  package static func bounceFocusForScreenSharing(
    targetPID: pid_t,
    ownPID: pid_t,
    totalBudgetMs: Int,
    settleMs: Int,
    now: () -> ContinuousClock.Instant,
    sleep: (Duration) async throws -> Void,
    frontmostPID: () -> pid_t?,
    isTargetTerminated: () -> Bool,
    activateSelfAX: (Double) -> Void,
    activateSelfAppKit: () -> Void,
    yieldToTarget: () -> Void,
    activateTargetAX: (Double) -> Void,
    activateTargetAppKit: () -> Void
  ) async -> Bool {
    guard !Task.isCancelled, !isTargetTerminated(), frontmostPID() == targetPID else {
      return false
    }

    let deadline = now().advanced(by: .milliseconds(totalBudgetMs))

    func remainingSecondsFrom(_ instant: ContinuousClock.Instant) -> Double? {
      let remaining = instant.duration(to: deadline)
      guard remaining > .zero else { return nil }
      let seconds =
        Double(remaining.components.seconds)
        + Double(remaining.components.attoseconds) / 1_000_000_000_000_000_000.0
      return seconds > 0 ? seconds : nil
    }

    func returnFocusIfOwned(axTimeout: Double?) {
      guard !isTargetTerminated(), frontmostPID() == ownPID else { return }
      yieldToTarget()
      if let axTimeout, axTimeout > 0, !isTargetTerminated(), frontmostPID() == ownPID {
        activateTargetAX(axTimeout)
      }
      if !isTargetTerminated(), frontmostPID() == ownPID {
        activateTargetAppKit()
      }
    }

    // Installed BEFORE the first activation request so no timeout, cancellation, or late
    // activation arrival can strand EnviousWispr frontmost over the user's remote window.
    defer {
      returnFocusIfOwned(axTimeout: 0.1)
    }

    // Step 1: Briefly activate EnviousWispr using the macOS 14+ AX frontmost path first (since
    // `.activateIgnoringOtherApps` is ignored on macOS 14+ when Screen Sharing has not yielded
    // activation), falling back to `NSRunningApplication.current.activate()` only if budget
    // remains, the task is live, and Screen Sharing still owns focus.
    if let remaining = remainingSecondsFrom(now()) {
      activateSelfAX(remaining)
    }
    if !Task.isCancelled, !isTargetTerminated(), remainingSecondsFrom(now()) != nil,
      frontmostPID() == targetPID
    {
      activateSelfAppKit()
    }
    var becameActive = false
    while now() < deadline {
      if isTargetTerminated() || Task.isCancelled { return false }
      if frontmostPID() == ownPID {
        becameActive = true
        break
      }
      do {
        try await sleep(.milliseconds(5))
      } catch {
        return false
      }
    }
    guard becameActive, !Task.isCancelled, !isTargetTerminated() else { return false }

    // Step 2: Yield activation back to Screen Sharing ONLY while we still own activation.
    guard frontmostPID() == ownPID else { return false }
    returnFocusIfOwned(axTimeout: remainingSecondsFrom(now()))

    // Step 3: Wait for Screen Sharing to return frontmost.
    var targetReturned = false
    while now() < deadline {
      if Task.isCancelled || isTargetTerminated() { return false }
      if frontmostPID() == targetPID {
        targetReturned = true
        break
      }
      do {
        try await sleep(.milliseconds(5))
      } catch {
        return false
      }
    }
    guard targetReturned, !Task.isCancelled, !isTargetTerminated() else { return false }

    // Step 4: Require full settle budget BEFORE sleeping, then verify deadline AFTER waking.
    let settleDuration: Duration = .milliseconds(settleMs)
    guard now().duration(to: deadline) >= settleDuration else { return false }
    do {
      try await sleep(settleDuration)
    } catch {
      return false
    }
    guard now() <= deadline, !Task.isCancelled, !isTargetTerminated() else {
      return false
    }
    return frontmostPID() == targetPID
  }
}
