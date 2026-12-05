import ApplicationServices
import Testing

@testable import EnviousWisprServices

// #729 Tier 2c: the language-agnostic Edit > Paste matcher and bounded menu-bar probe (#5015).
@Suite("PasteService.isPasteShortcut and bounded menu probe")
struct PasteMenuProbeTests {

  @Test("⌘V (cmdChar v, no extra modifiers) matches")
  func commandVMatches() {
    #expect(PasteService.isPasteShortcut(cmdChar: "v", modifiers: 0))
  }

  @Test("uppercase V from AXMenuItemCmdChar still matches (case-insensitive)")
  func uppercaseVMatches() {
    #expect(PasteService.isPasteShortcut(cmdChar: "V", modifiers: 0))
  }

  @Test("⇧⌘V (Shift bit set) does NOT match — that's Paste and Match Style")
  func shiftCommandVRejected() {
    // kAXMenuItemModifierShift = 1 << 0
    #expect(!PasteService.isPasteShortcut(cmdChar: "v", modifiers: 1))
  }

  @Test("NoCommand bit set (1<<3) does NOT match — that shortcut has no ⌘")
  func noCommandRejected() {
    // kAXMenuItemModifierNoCommand = 1 << 3 = 8
    #expect(!PasteService.isPasteShortcut(cmdChar: "v", modifiers: 8))
  }

  @Test("a different command key (⌘C) does NOT match")
  func commandCRejected() {
    #expect(!PasteService.isPasteShortcut(cmdChar: "c", modifiers: 0))
  }

  @Test("nil cmdChar (item has no shortcut) does NOT match")
  func nilCmdCharRejected() {
    #expect(!PasteService.isPasteShortcut(cmdChar: nil, modifiers: 0))
  }

  @Test("missing-modifiers sentinel (-1) does NOT match")
  func missingModifiersRejected() {
    #expect(!PasteService.isPasteShortcut(cmdChar: "v", modifiers: -1))
  }

  // MARK: - Bounded menu probe (#5015 ENVIOUSWISPR-B9 / #2705 Child G)

  private static func handle(_ pid: pid_t) -> AXUIElement {
    AXUIElementCreateApplication(pid)
  }

  private static func pidOf(_ element: AXUIElement) -> pid_t {
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    return pid
  }

  @MainActor
  private final class FakeMenuOps {
    var now = 0
    var timeoutResult: [pid_t: Bool] = [:]
    var timeoutsRecorded: [(pid_t, Double)] = []
    var children: [pid_t: [AXUIElement]] = [:]
    var childrenErrors: [pid_t: AXError] = [:]
    var cmdChars: [pid_t: (AXError, String?)] = [:]
    var enabledStates: [pid_t: (AXError, Bool?)] = [:]
    var advanceOnCopyMs = 0
    var copyCount = 0

    var operations: PasteService.MenuProbeOperations {
      PasteService.MenuProbeOperations(
        isTrusted: { true },
        applicationElement: { handle($0) },
        setMessagingTimeout: { el, seconds in
          let p = pidOf(el)
          self.timeoutsRecorded.append((p, seconds))
          return self.timeoutResult[p] ?? true
        },
        copyAttribute: { el, attr in
          self.copyCount += 1
          let p = pidOf(el)
          if attr as String == kAXMenuBarAttribute as String {
            self.now += self.advanceOnCopyMs
            return (.success, handle(100))
          }
          if attr as String == kAXChildrenAttribute as String {
            self.now += self.advanceOnCopyMs
            if let err = self.childrenErrors[p] { return (err, nil) }
            if let list = self.children[p] { return (.success, list as CFArray) }
            return (.noValue, nil)
          }
          if attr as String == "AXMenuItemCmdChar" {
            self.now += self.advanceOnCopyMs
            if let scripted = self.cmdChars[p] { return (scripted.0, scripted.1 as CFTypeRef?) }
            return (.noValue, nil)
          }
          if attr as String == "AXMenuItemCmdModifiers" {
            self.now += self.advanceOnCopyMs
            return (.success, 0 as CFNumber)
          }
          if attr as String == kAXEnabledAttribute as String {
            self.now += self.advanceOnCopyMs
            if let scripted = self.enabledStates[p] { return (scripted.0, scripted.1 as CFTypeRef?) }
            return (.success, true as CFTypeRef)
          }
          return (.noValue, nil)
        },
        nowMs: { self.now })
    }
  }

  @MainActor
  @Test("cumulative 500 ms budget exhausts cleanly across slow siblings and returns .depthLimited")
  func cumulativeBudgetExhaustsToDepthLimited() {
    let fake = FakeMenuOps()
    fake.advanceOnCopyMs = 150
    // 5 children under menu bar (100): 150 ms per copy -> budget (500 ms) runs out cleanly without
    // returning `.confirmedAbsent`.
    fake.children[100] = (201...205).map { Self.handle($0) }

    let result = PasteService.findPasteMenuItem(
      pid: 42, budget: nil, maxNodes: 256, operations: fake.operations)
    switch result {
    case .depthLimited: break
    default: Issue.record("expected .depthLimited when cumulative budget exhausted, got \(result)")
    }
    #expect(fake.now <= 650)
    // Shrinking messaging timeouts were installed on each step.
    let childTimeouts = fake.timeoutsRecorded.filter { $0.0 >= 201 }.map(\.1)
    #expect(childTimeouts.first == 0.2 || childTimeouts.allSatisfy { $0 <= 0.5 && $0 > 0 })
  }

  @MainActor
  @Test("node cap permits node 256 and stops before node 257 with .depthLimited")
  func nodeCapBoundary256vs257() {
    let ops256 = FakeMenuOps()
    ops256.children[100] = (1001...1256).map { Self.handle($0) }
    let res256 = PasteService.findPasteMenuItem(
      pid: 42, budget: nil, maxNodes: 256, operations: ops256.operations)
    switch res256 {
    case .confirmedAbsent: break
    default: Issue.record("256 leaf nodes should complete as .confirmedAbsent, got \(res256)")
    }

    let ops257 = FakeMenuOps()
    ops257.children[100] = (1001...1257).map { Self.handle($0) }
    let res257 = PasteService.findPasteMenuItem(
      pid: 42, budget: nil, maxNodes: 256, operations: ops257.operations)
    switch res257 {
    case .depthLimited: break
    default: Issue.record("257 nodes must stop at 256 and return .depthLimited, got \(res257)")
    }
  }

  @MainActor
  @Test("failed setMessagingTimeout fails closed as .unreadable without calling copyAttribute")
  func timeoutInstallFailureIsUnreadable() {
    let fake = FakeMenuOps()
    fake.timeoutResult[42] = false
    let res = PasteService.findPasteMenuItem(
      pid: 42, budget: nil, maxNodes: 256, operations: fake.operations)
    switch res {
    case .unreadable: break
    default: Issue.record("expected .unreadable when setMessagingTimeout fails, got \(res)")
    }
    #expect(fake.copyCount == 0)
  }

  @MainActor
  @Test(".unreadable branch outranks .depthLimited when no Paste item was found")
  func unreadableOutranksDepthLimited() {
    let fake = FakeMenuOps()
    fake.children[100] = [Self.handle(201), Self.handle(202), Self.handle(203), Self.handle(204)]
    fake.childrenErrors[201] = .cannotComplete
    fake.advanceOnCopyMs = 100  // reaches 201 (.cannotComplete) at 400ms, then hits 500ms budget limit on 202

    let res = PasteService.findPasteMenuItem(
      pid: 42, budget: nil, maxNodes: 256, operations: fake.operations)
    switch res {
    case .unreadable: break
    default: Issue.record("expected .unreadable to outrank .depthLimited, got \(res)")
    }
  }

  @MainActor
  @Test("findPasteMenuItem and isMenuItemEnabled share one cumulative 500 ms budget")
  func enabledCheckSharesWalkBudget() {
    let fake = FakeMenuOps()
    // Build 3 dummy top-level menus + Edit (204) -> Paste (205, ⌘V).
    // At 20 ms per copyAttribute: 12 copies = 240 ms spent inside findPasteMenuItem!
    fake.children[100] = [Self.handle(201), Self.handle(202), Self.handle(203), Self.handle(204)]
    fake.children[204] = [Self.handle(205)]
    fake.cmdChars[205] = (.success, "v")
    fake.enabledStates[205] = (.success, true)
    fake.advanceOnCopyMs = 20

    // Create budget at t=0, THEN advance fake.now to 240ms BEFORE calling findPasteMenuItem:
    // if findPasteMenuItem created a fresh 500ms budget inside, it would leave ~260ms instead of 20ms.
    let budget = PasteService.makeMenuProbeBudget(operations: fake.operations)
    fake.now = 240
    let probe = PasteService.findPasteMenuItem(
      pid: 42, budget: budget, maxNodes: 256, operations: fake.operations)
    switch probe {
    case .found: break
    default: Issue.record("expected .found before 500ms budget ran out, got \(probe)")
    }
    #expect(fake.now == 480)

    // isMenuItemEnabled inherits ONLY the remaining 20 ms (~0.02 s) from `budget`.
    let firstEnabled = PasteService.isMenuItemEnabled(
      Self.handle(205), budget: budget, operations: fake.operations)
    #expect(firstEnabled == .enabled)
    let enabledTimeouts = fake.timeoutsRecorded.filter { $0.0 == 205 }.map(\.1)
    #expect(
      enabledTimeouts.last == 0.02, "enabled check must admit only remaining 0.02s, got \(enabledTimeouts)")

    // Now 500 ms >= 500 ms has elapsed: another shared-budget enabled read refuses without AX copy.
    let copiesBeforeRefusal = fake.copyCount
    let secondEnabled = PasteService.isMenuItemEnabled(
      Self.handle(205), budget: budget, operations: fake.operations)
    #expect(secondEnabled == .unreadable)
    #expect(fake.copyCount == copiesBeforeRefusal)

    // Also prove findPasteMenuItem itself honors prior elapsed budget time before walking:
    // starting at 300ms leaves 200ms (10 copies < 12 needed), so the walk stops as .depthLimited.
    let fakeShort = FakeMenuOps()
    fakeShort.children[100] = [
      Self.handle(201), Self.handle(202), Self.handle(203), Self.handle(204),
    ]
    fakeShort.children[204] = [Self.handle(205)]
    fakeShort.cmdChars[205] = (.success, "v")
    fakeShort.advanceOnCopyMs = 20
    let shortBudget = PasteService.makeMenuProbeBudget(operations: fakeShort.operations)
    fakeShort.now = 300
    let shortProbe = PasteService.findPasteMenuItem(
      pid: 42, budget: shortBudget, maxNodes: 256, operations: fakeShort.operations)
    switch shortProbe {
    case .depthLimited: break
    default:
      Issue.record("expected .depthLimited when caller budget only had 200ms left, got \(shortProbe)")
    }
  }

  @MainActor
  @Test("standalone isMenuItemEnabled refuses when setMessagingTimeout fails")
  func standaloneEnabledRefusesUnbounded() {
    let fake = FakeMenuOps()
    fake.timeoutResult[201] = false
    let enabled = PasteService.isMenuItemEnabled(
      Self.handle(201), budget: nil, operations: fake.operations)
    switch enabled {
    case .unreadable: break
    default: Issue.record("expected .unreadable on timeout install failure, got \(enabled)")
    }
    #expect(fake.copyCount == 0)
  }

  @MainActor
  @Test("pressMenuItem maps .success -> .succeeded, .cannotComplete -> .possiblyApplied, and failed timeout install -> .refused")
  func pressMenuItemOutcomes() {
    let item = Self.handle(201)
    #expect(
      PasteService.pressMenuItem(
        item, messagingTimeout: 0.5, isTrusted: { true }, setMessagingTimeout: { _, _ in true },
        performAction: { _ in .success }) == .succeeded)
    #expect(
      PasteService.pressMenuItem(
        item, messagingTimeout: 0.5, isTrusted: { true }, setMessagingTimeout: { _, _ in true },
        performAction: { _ in .cannotComplete }) == .possiblyApplied)
    #expect(
      PasteService.pressMenuItem(
        item, messagingTimeout: 0.5, isTrusted: { true }, setMessagingTimeout: { _, _ in true },
        performAction: { _ in .actionUnsupported }) == .refused)
    var performed = false
    #expect(
      PasteService.pressMenuItem(
        item, messagingTimeout: 0.5, isTrusted: { true }, setMessagingTimeout: { _, _ in false },
        performAction: { _ in
          performed = true
          return .success
        }) == .refused)
    #expect(!performed, "must never press without a bounding timeout installed")
  }

}
