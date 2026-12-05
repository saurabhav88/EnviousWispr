import AppKit
import ApplicationServices
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// Deterministic unit tests for AppleScript timeout parsing and `#2705` Finding 4 / Comment 10
/// unresolved-submission clipboard protection. Runs unconditionally in CI using an isolated
/// `NSPasteboard.withUniqueName()` board (compliant with `ClipboardIsolationFreezeTests`).
@MainActor
@Suite(
  "AppleScript paste bounds & unresolved-submission policy (#2705 Finding 4)",
  .tags(.productOutcome), .serialized, .clipboardCleanupExclusive)
struct PasteAppleScriptAndUnresolvedPolicyTests {

  @Test("pasteViaAppleScript wraps system-events click in `with timeout of 1 seconds` and distinguishes -1712 timeout from refusal")
  func appleScriptTimeoutWrapperAndOutcomeMapping() {
    var capturedScript = ""
    let timedOut = PasteService.pasteViaAppleScript(pid: 4242) { source in
      capturedScript = source
      return [NSAppleScript.errorNumber: NSNumber(value: Int(errAETimeout))]
    }
    #expect(timedOut == .timedOut)
    #expect(capturedScript.contains("with timeout of 1 seconds"))
    #expect(capturedScript.contains("end timeout"))
    #expect(capturedScript.contains("whose unix id is 4242"))

    let succeeded = PasteService.pasteViaAppleScript(pid: 4242) { _ in nil }
    #expect(succeeded == .succeeded)

    let refused = PasteService.pasteViaAppleScript(pid: 4242) { _ in
      [NSAppleScript.errorNumber: NSNumber(value: -1728)]
    }
    #expect(refused == .refused)

    #expect(PasteService.pasteViaAppleScript(pid: 0) { _ in nil } == .refused)
  }

  private static func writeBoard(_ text: String, to board: NSPasteboard, transient: Bool = false)
    -> Int
  {
    board.clearContents()
    board.setString(text, forType: .string)
    if transient {
      board.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }
    return board.changeCount
  }

  @Test("unresolved AppleScript timeout & AXPress possiblyApplied schedule zero restore/legacy-rewrite and preserve exact payload text")
  func unresolvedPolicyNeverRestoresAndPreservesExactText() {
    let board = NSPasteboard.withUniqueName()
    let priorCount = Self.writeBoard("repaired contextual text", to: board)
    ClipboardCleanup.resetPendingForTests()

    let submission = PasteCascadeExecutor.UnresolvedClipboardSubmission(
      text: "repaired contextual text",
      submittedKind: .repaired,
      submittedChangeCount: priorCount,
      markedTransient: false)

    var restoreCalls = 0
    var legacyRewriteCalls = 0
    let (action, unresolved) = PasteCascadeExecutor.applyPostAttemptPolicy(
      outcome: .unresolved,
      submission: submission,
      board: board,
      legacyText: "legacy raw text",
      scheduleRestore: { restoreCalls += 1 },
      scheduleLegacyRewrite: { legacyRewriteCalls += 1 })

    #expect(restoreCalls == 0, "must never restore user's old clipboard over an unresolved paste")
    #expect(legacyRewriteCalls == 0, "must never rewrite contextual text back to legacy after timeout")
    #expect(ClipboardCleanup.pendingTaskForTests() == nil)
    #expect(!ClipboardCleanup.isBoardHeldForManualWrite(board))
    #expect(unresolved == submission)
    #expect(
      action == .retainInPlace(changeCount: priorCount, submittedKind: .repaired),
      "unmarked exact contextual payload must stay in place with current receipt")

    // Even when the initial write carried the transient marker, Tier 3 retains in place without
    // calling `clearContents()` or downgrading to `request.legacyText` (#2705).
    let transientCount = Self.writeBoard("repaired contextual text", to: board, transient: true)
    let transientSubmission = PasteCascadeExecutor.UnresolvedClipboardSubmission(
      text: "repaired contextual text",
      submittedKind: .repaired,
      submittedChangeCount: transientCount,
      markedTransient: true)
    var transientRestoreCalls = 0
    var transientRewriteCalls = 0
    let (transientAction, _) = PasteCascadeExecutor.applyPostAttemptPolicy(
      outcome: .unresolved,
      submission: transientSubmission,
      board: board,
      legacyText: "legacy raw text",
      scheduleRestore: { transientRestoreCalls += 1 },
      scheduleLegacyRewrite: { transientRewriteCalls += 1 })
    #expect(transientRestoreCalls == 0)
    #expect(transientRewriteCalls == 0)
    #expect(
      transientAction == .retainInPlace(changeCount: transientCount, submittedKind: .repaired),
      "unresolved transient submission must retain in place without clearContents/re-write")
    #expect(board.changeCount == transientCount, "board must not be cleared or re-written")
    #expect(board.string(forType: .string) == "repaired contextual text")
  }

  @Test("newer user clipboard write during an unresolved attempt is left completely untouched")
  func unresolvedPolicyYieldsToNewerClipboardWrite() {
    let board = NSPasteboard.withUniqueName()
    let submittedCount = Self.writeBoard("repaired contextual text", to: board)
    _ = Self.writeBoard("user copied this", to: board)

    let submission = PasteCascadeExecutor.UnresolvedClipboardSubmission(
      text: "repaired contextual text",
      submittedKind: .repaired,
      submittedChangeCount: submittedCount,
      markedTransient: false)

    var restoreCalls = 0
    var rewriteCalls = 0
    let (action, _) = PasteCascadeExecutor.applyPostAttemptPolicy(
      outcome: .unresolved,
      submission: submission,
      board: board,
      legacyText: "legacy raw text",
      scheduleRestore: { restoreCalls += 1 },
      scheduleLegacyRewrite: { rewriteCalls += 1 })

    #expect(restoreCalls == 0)
    #expect(rewriteCalls == 0)
    #expect(action == .suppressedByNewerWrite)
    #expect(board.string(forType: .string) == "user copied this")
  }

  @Test("tier3FallbackDecision distinguishes refused kept-Tier2 from unresolved vs clean legacy fallback")
  func tier3FallbackDecisionMatrix() {
    #expect(
      PasteCascadeExecutor.tier3FallbackDecision(
        unresolved: nil,
        legacyText: "legacy raw text",
        clipboardAlreadyKeptByTier2: true,
        submittedClipboardChangeCount: 77,
        currentBoardChangeCount: 77)
        == .keepExistingTier2(changeCount: 77))

    #expect(
      PasteCascadeExecutor.tier3FallbackDecision(
        unresolved: nil,
        legacyText: "legacy raw text",
        clipboardAlreadyKeptByTier2: false,
        submittedClipboardChangeCount: nil,
        currentBoardChangeCount: 77)
        == .publishKept(text: "legacy raw text", submittedKind: .legacy))

    // Tier 2a/2b/2c wrote changeCount 77 without restoring (e.g., menu probe exhausted after
    // user copied 78): Tier 3 must suppress instead of overwriting the newer user copy (#2705).
    #expect(
      PasteCascadeExecutor.tier3FallbackDecision(
        unresolved: nil,
        legacyText: "legacy raw text",
        clipboardAlreadyKeptByTier2: false,
        submittedClipboardChangeCount: 77,
        currentBoardChangeCount: 78)
        == .suppressedByNewerWrite)
    #expect(
      PasteCascadeExecutor.tier3FallbackDecision(
        unresolved: nil,
        legacyText: "legacy raw text",
        clipboardAlreadyKeptByTier2: true,
        submittedClipboardChangeCount: 77,
        currentBoardChangeCount: 78)
        == .suppressedByNewerWrite)

    #expect(PasteCascadeExecutor.shouldRunLegacyRewrite(unresolved: nil))
    let shouldRewrite = PasteCascadeExecutor.shouldRunLegacyRewrite(
      unresolved: PasteCascadeExecutor.UnresolvedClipboardSubmission(
        text: "repaired contextual text",
        submittedKind: .repaired,
        submittedChangeCount: 77,
        markedTransient: false))
    #expect(!shouldRewrite)

    #expect(
      PasteCascadeExecutor.tier3FallbackDecision(
        unresolved: PasteCascadeExecutor.UnresolvedClipboardSubmission(
          text: "repaired contextual text",
          submittedKind: .repaired,
          submittedChangeCount: 88,
          markedTransient: true),
        legacyText: "legacy raw text",
        clipboardAlreadyKeptByTier2: false,
        submittedClipboardChangeCount: 88,
        currentBoardChangeCount: 88)
        == .retainInPlace(changeCount: 88, submittedKind: .repaired))
  }

  @Test("live PasteCascadeExecutor.deliver routes AppleScript/AXPress outcomes and Tier 3/legacy rewrite through the tested policy (#2705)")
  func liveCascadeMatchesUnresolvedSubmissionPolicy() throws {
    final class Visitor: SyntaxVisitor {
      var deliver: FunctionDeclSyntax?
      var switches: [SwitchExprSyntax] = []
      var labeledBlocks: [String: LabeledStmtSyntax] = [:]
      override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        if node.name.text == "deliver" {
          deliver = node
          return .visitChildren
        }
        return .visitChildren
      }
      override func visit(_ node: SwitchExprSyntax) -> SyntaxVisitorContinueKind {
        switches.append(node)
        return .visitChildren
      }
      override func visit(_ node: LabeledStmtSyntax) -> SyntaxVisitorContinueKind {
        labeledBlocks[node.label.text] = node
        return .visitChildren
      }
    }

    let url = RepoRoot.sourceURL("Sources/EnviousWisprPipeline/PasteCascadeExecutor.swift")
    let source = try String(contentsOf: url, encoding: .utf8)
    let tree = CachedSwiftParser.parse(source: source)
    let rootVisitor = Visitor(viewMode: .sourceAccurate)
    rootVisitor.walk(tree)
    let deliver = try #require(rootVisitor.deliver)

    let deliverVisitor = Visitor(viewMode: .sourceAccurate)
    deliverVisitor.walk(deliver)
    let switches = deliverVisitor.switches
    let appleScriptSwitch = try #require(
      switches.first(where: { $0.subject.trimmedDescription == "appleScriptOutcome" }))
    let pressSwitch = try #require(
      switches.first(where: { $0.subject.trimmedDescription == "pressOutcome" }))
    let tier2bBlock = try #require(deliverVisitor.labeledBlocks["tier2bCommit"])
    let tier2cBlock = try #require(deliverVisitor.labeledBlocks["tier2cCommit"])

    func cases(in sw: SwitchExprSyntax) -> [(label: String, body: String)] {
      sw.cases.compactMap { elem in
        guard let sc = elem.as(SwitchCaseSyntax.self) else { return nil }
        return (sc.label.trimmedDescription, sc.statements.trimmedDescription)
      }
    }
    func occurrences(of needle: String, in haystack: String) -> Int {
      haystack.components(separatedBy: needle).count - 1
    }

    let asCases = cases(in: appleScriptSwitch)
    let asSucceeded = try #require(asCases.first(where: { $0.label.contains(".succeeded") }))
    let asTimedOut = try #require(asCases.first(where: { $0.label.contains(".timedOut") }))
    let asRefused = try #require(asCases.first(where: { $0.label.contains(".refused") }))
    #expect(!asTimedOut.body.contains("scheduleRestore"))
    #expect(!asRefused.body.contains("scheduleRestore"))
    #expect(asTimedOut.body.contains("unresolvedSubmissionForAttempt"))
    #expect(asRefused.body.contains("unresolvedSubmissionForAttempt"))
    #expect(asSucceeded.body.contains("ClipboardCleanup.scheduleRestore"))
    #expect(asSucceeded.body.contains("didScheduleRestore = true"))
    #expect(
      occurrences(of: "ClipboardCleanup.scheduleRestore", in: tier2bBlock.trimmedDescription) == 1,
      "tier2bCommit must never schedule restore outside case .succeeded")
    #expect(
      occurrences(of: "didScheduleRestore = true", in: tier2bBlock.trimmedDescription) == 1,
      "tier2bCommit must never set didScheduleRestore = true outside case .succeeded")

    let pressCases = cases(in: pressSwitch)
    let pressSucceeded = try #require(pressCases.first(where: { $0.label.contains(".succeeded") }))
    let pressPossiblyApplied = try #require(
      pressCases.first(where: { $0.label.contains(".possiblyApplied") }))
    let pressRefused = try #require(pressCases.first(where: { $0.label.contains(".refused") }))
    #expect(!pressPossiblyApplied.body.contains("scheduleRestore"))
    #expect(!pressRefused.body.contains("scheduleRestore"))
    #expect(pressPossiblyApplied.body.contains("unresolvedSubmissionForAttempt"))
    #expect(pressRefused.body.contains("unresolvedSubmissionForAttempt"))
    #expect(pressSucceeded.body.contains("ClipboardCleanup.scheduleRestore"))
    #expect(pressSucceeded.body.contains("didScheduleRestore = true"))
    #expect(
      occurrences(of: "ClipboardCleanup.scheduleRestore", in: tier2cBlock.trimmedDescription) == 1,
      "tier2cCommit must never schedule restore outside case .succeeded")
    #expect(
      occurrences(of: "didScheduleRestore = true", in: tier2cBlock.trimmedDescription) == 1,
      "tier2cCommit must never set didScheduleRestore = true outside case .succeeded")

    let deliverText = deliver.trimmedDescription
    #expect(deliverText.contains("Self.tier3FallbackDecision("))
    #expect(deliverText.contains("unresolved: unresolvedSubmission"))
    #expect(deliverText.contains("submittedClipboardChangeCount: submittedClipboardChangeCount"))
    #expect(deliverText.contains("Self.shouldRunLegacyRewrite(unresolved: unresolvedSubmission)"))
    #expect(deliverText.contains("if preWriteCount != decisionBoardCount"))
  }
}

/// Real frozen-target boundary tests for `#2705` / `#5015` (PR 7B), using `FrozenAppHelper.swift`.
@Suite(
  "Paste AX & AppleScript frozen-target bounds (#2705 / #5015)",
  .tags(.productOutcome, .realBoundary), .realBoundaryRun)
struct PasteAppleScriptAndBoundaryTests {

  static var runsOnThisMachine: Bool {
    AXIsProcessTrusted() && (ProcessInfo.processInfo.environment["CI"] ?? "").isEmpty
  }

  private static var fixtureURL: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()  // Services
      .deletingLastPathComponent()  // EnviousWisprTests
      .deletingLastPathComponent()  // Tests
      .appendingPathComponent("Fixtures/frozen-app/FrozenAppHelper.swift")
  }

  @MainActor
  private static func launchHelper(arguments: [String]) throws -> (Process, Pipe) {
    let process = Process()
    let stdout = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    process.arguments = ["swift", fixtureURL.path] + arguments
    process.standardOutput = stdout
    try process.run()

    var registered = false
    for _ in 0..<40 {
      Thread.sleep(forTimeInterval: 0.1)  // deadline-fallback: poll interval; loop exits on AX registration
      let axApp = AXUIElementCreateApplication(process.processIdentifier)
      var roleRef: CFTypeRef?
      if AXUIElementCopyAttributeValue(axApp, kAXRoleAttribute as CFString, &roleRef) == .success {
        if arguments.contains("--with-editor") {
          if case .found = PasteService.findPasteMenuItem(pid: process.processIdentifier) {
            registered = true
            break
          }
        } else if arguments.contains("--no-paste-menu") {
          var menuBarRef: CFTypeRef?
          if AXUIElementCopyAttributeValue(axApp, kAXMenuBarAttribute as CFString, &menuBarRef)
            == .success
          {
            registered = true
            break
          }
        } else {
          registered = true
          break
        }
      }
    }
    guard registered else {
      process.terminate()
      throw HelperError.neverRegistered
    }
    return (process, stdout)
  }

  private static func freeze(_ process: Process) throws {
    guard kill(process.processIdentifier, SIGSTOP) == 0 else {
      throw HelperError.couldNotFreeze
    }
  }

  private static func unfreeze(_ process: Process) {
    _ = kill(process.processIdentifier, SIGCONT)
  }

  private static func killHelper(_ process: Process) {
    kill(process.processIdentifier, SIGCONT)
    kill(process.processIdentifier, SIGKILL)
    process.waitUntilExit()
  }

  private enum HelperError: Error {
    case neverRegistered
    case couldNotFreeze
  }

  @MainActor
  @Test(
    "findPasteMenuItem, isMenuItemEnabled, and pressMenuItem bound cleanly against a real frozen target (#2705)",
    .enabled(if: runsOnThisMachine))
  func menuProbeAndPressBoundsAgainstFrozenTarget() throws {
    // 1. Multi-menu walk without Paste item bounds < 1.0s when frozen.
    let (noPasteProc, _) = try Self.launchHelper(arguments: ["--no-paste-menu"])
    defer { Self.killHelper(noPasteProc) }
    try Self.freeze(noPasteProc)

    let walkStart = Date()
    let probe = PasteService.findPasteMenuItem(pid: noPasteProc.processIdentifier)
    let walkElapsed = Date().timeIntervalSince(walkStart)
    if case .found = probe { Issue.record("--no-paste-menu helper has no Paste menu item") }
    #expect(walkElapsed < 1.0, "findPasteMenuItem took \(walkElapsed)s against frozen helper")

    // 2. Acquire known Edit > Paste item while responsive, then freeze and test enabled + press bounds.
    let (editorProc, _) = try Self.launchHelper(arguments: ["--with-editor"])
    defer { Self.killHelper(editorProc) }
    guard case .found(let pasteItem) = PasteService.findPasteMenuItem(pid: editorProc.processIdentifier) else {
      Issue.record("expected live Paste menu item on --with-editor helper")
      return
    }
    #expect(PasteService.isMenuItemEnabled(pasteItem) == .enabled)
    try Self.freeze(editorProc)

    let enabledStart = Date()
    let enabled = PasteService.isMenuItemEnabled(pasteItem)
    let enabledElapsed = Date().timeIntervalSince(enabledStart)
    #expect(enabled == .unreadable)
    #expect(enabledElapsed < 1.0, "isMenuItemEnabled took \(enabledElapsed)s against frozen target")

    let pressStart = Date()
    let pressed = PasteService.pressMenuItem(pasteItem)
    let pressElapsed = Date().timeIntervalSince(pressStart)
    #expect(pressed == .possiblyApplied)
    #expect(pressElapsed < 1.0, "pressMenuItem took \(pressElapsed)s against frozen target")
  }

  @MainActor
  @Test(
    "pasteViaAppleScript times out cleanly (< 2.0s) and late click lands once after SIGCONT (#2705 Finding 4)",
    .enabled(if: runsOnThisMachine))
  func appleScriptBoundsAndLateDeliveryAfterResume() throws {
    let (process, stdout) = try Self.launchHelper(arguments: ["--with-editor"])
    defer { Self.killHelper(process) }
    try Self.freeze(process)

    let pid = process.processIdentifier
    let safetyCont = DispatchWorkItem { _ = kill(pid, SIGCONT) }
    DispatchQueue.global().asyncAfter(deadline: .now() + 3.0, execute: safetyCont)
    defer { safetyCont.cancel() }

    let started = Date()
    let outcome = PasteService.pasteViaAppleScript(pid: pid)
    let elapsed = Date().timeIntervalSince(started)

    #expect(outcome == .timedOut)
    #expect(elapsed < 2.0, "pasteViaAppleScript took \(elapsed)s (expected < 2.0s)")

    // Resume target and verify the in-flight AppleScript click executes once (never twice).
    Self.unfreeze(process)
    let handle = stdout.fileHandleForReading
    final class StdoutLatch: @unchecked Sendable {
      let lock = NSLock()
      var buffer = ""
      var matched = false
      var eofOrDuplicate = false
      let firstDone = DispatchSemaphore(value: 0)
      let drainDone = DispatchSemaphore(value: 0)
    }
    let latch = StdoutLatch()
    handle.readabilityHandler = { fh in
      let data = fh.availableData
      if data.isEmpty {
        fh.readabilityHandler = nil
        latch.lock.lock()
        latch.eofOrDuplicate = true
        latch.lock.unlock()
        latch.firstDone.signal()
        latch.drainDone.signal()
        return
      }
      if let text = String(data: data, encoding: .utf8) {
        latch.lock.lock()
        latch.buffer += text
        let hitFirst = latch.buffer.contains("PASTE_INVOKED count=1")
        let hitSecond = latch.buffer.contains("PASTE_INVOKED count=2")
        var signalFirst = false
        var signalDrain = false
        if hitFirst && !latch.matched {
          latch.matched = true
          signalFirst = true
        }
        if hitSecond && !latch.eofOrDuplicate {
          latch.eofOrDuplicate = true
          signalDrain = true
        }
        latch.lock.unlock()
        if signalFirst { latch.firstDone.signal() }
        if signalDrain { latch.drainDone.signal() }
      }
    }
    defer { handle.readabilityHandler = nil }
    if latch.firstDone.wait(timeout: .now() + 2.0) == .success {
      _ = latch.drainDone.wait(timeout: .now() + 0.25)
    }
    handle.readabilityHandler = nil
    latch.lock.lock()
    let sawPasteInvoked = latch.matched
    let outputBuffer = latch.buffer
    latch.lock.unlock()
    #expect(sawPasteInvoked, "expected late AppleScript click after SIGCONT; output=\(outputBuffer)")
    #expect(!outputBuffer.contains("PASTE_INVOKED count=2"), "late AppleScript click must not fire twice; output=\(outputBuffer)")
  }

  @MainActor
  @Test(
    "observer frozen setup enters create+add (unbudgeted bounded) and cumulative budget caps total duration, plus teardown <0.2s + concurrent restart (#5015 ENVIOUSWISPR-BX)",
    .enabled(if: runsOnThisMachine))
  func observerSetupAndPreRegisteredTeardownAgainstFrozenTarget() throws {
    // Case 1a: Unbudgeted frozen setup still installs `axMessagingTimeoutSeconds` and bounds cleanly.
    let (frozenSetupProc, _) = try Self.launchHelper(arguments: ["--with-editor"])
    defer { Self.killHelper(frozenSetupProc) }
    let frozenApp = AXUIElementCreateApplication(frozenSetupProc.processIdentifier)
    var createEntered = false
    var addEntered = false
    let frozenAX = LivePastedRegionAXOperations(
      observerOperations: .init(
        onCreateAttempt: { createEntered = true },
        onAddAttempt: { addEntered = true }))
    guard case .element(let frozenFocus) = frozenAX.focusedElement(pid: frozenSetupProc.processIdentifier)
    else {
      Issue.record("expected live focused element before freeze")
      return
    }
    try Self.freeze(frozenSetupProc)
    let setupStart = Date()
    let frozenReg = frozenAX.register(
      pid: frozenSetupProc.processIdentifier, element: frozenFocus, application: frozenApp
    ) { _ in }
    let setupElapsed = Date().timeIntervalSince(setupStart)
    frozenReg?.invalidate()
    #expect(createEntered && addEntered, "frozen setup test must enter both create and add")
    #expect(setupElapsed < 1.3, "bounded unbudgeted observer setup against frozen host took \(setupElapsed)s")

    // Case 1b: Budgeted `PasteLandingPrepareBudget` overload stops before AXObserverCreate once focus read spends 500ms.
    let budget = PasteLandingPrepareBudget(
      scheduler: TaskPastedRegionScheduler(), ax: frozenAX)
    let budgetedStart = Date()
    let budgetedReg = frozenAX.register(
      pid: frozenSetupProc.processIdentifier, element: frozenFocus, application: frozenApp,
      admit: budget.admit
    ) { _ in }
    let budgetedElapsed = Date().timeIntervalSince(budgetedStart)
    #expect(budgetedReg == nil, "budgeted registration must fail closed after frozen focus read spends budget")
    #expect(budgetedElapsed < 0.8, "budgeted observer setup against frozen host took \(budgetedElapsed)s")

    // Case 2: Pre-registered -> freeze -> invalidate() <0.2s -> teardownQueue paused -> SIGCONT -> concurrent restart.
    let (process, _) = try Self.launchHelper(arguments: ["--with-editor"])
    defer { Self.killHelper(process) }
    let pid = process.processIdentifier
    let teardownEntered = DispatchSemaphore(value: 0)
    let releaseTeardown = DispatchSemaphore(value: 0)
    let ops = LivePastedRegionAXOperations(
      observerOperations: .init(
        beforeRemoveHook: {
          teardownEntered.signal()
          releaseTeardown.wait()
        }))
    let app = ops.applicationElement(pid: pid)
    guard case .element(let focused) = ops.focusedElement(pid: pid) else {
      Issue.record("expected live focused element")
      return
    }
    guard let reg = ops.register(pid: pid, element: focused, application: app, handler: { _ in }),
      !reg.registeredNotifications.isEmpty
    else {
      Issue.record("expected live registration notifications before freeze")
      return
    }

    try Self.freeze(process)
    let stopStart = Date()
    reg.invalidate()
    let stopElapsed = Date().timeIntervalSince(stopStart)
    #expect(stopElapsed < 0.2, "invalidate() stalled @MainActor for \(stopElapsed)s")
    reg.invalidate()  // Repeated invalidation must be inert.

    #expect(teardownEntered.wait(timeout: .now() + 1.0) == .success, "teardownQueue never entered")

    // Unfreeze helper and verify a new Registration succeeds BEFORE releasing the old teardown latch.
    Self.unfreeze(process)
    let restartAX = LivePastedRegionAXOperations()
    let restartReg = restartAX.register(pid: pid, element: focused, application: app) { _ in }
    #expect(restartReg != nil, "fresh registration must succeed while prior teardown is blocked")
    releaseTeardown.signal()
    restartReg?.invalidate()
  }
}
