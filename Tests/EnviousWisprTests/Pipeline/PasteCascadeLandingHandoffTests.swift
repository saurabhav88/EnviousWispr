import AppKit
import Foundation
import SwiftParser
import SwiftSyntax
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// Product Outcome: the landing check a committed key paste hands its clipboard cleanup (#3106 PR B).
///
/// When this fails, a missed paste's words are restored away instead of kept, a route that must keep
/// today's timing waits for a decision, or AppKit is told about the wrong take (or twice).
///
/// The system-paste tiers are inert on the isolated boards tests use, so the cascade's routes are
/// covered twice: the check itself is built and exercised here, and the drift guard below proves
/// every route passes it to the one cleanup.
@Suite(
  "Paste cascade hands a committed paste's landing check to its cleanup (#3106 PR B)",
  .tags(.productOutcome))
@MainActor
struct PasteCascadeLandingHandoffTests {
  let ax = PastedRegionFakeAX()
  let scheduler = PastedRegionFakeScheduler()
  let pid: pid_t = 42

  init() {
    ax.focusedByApplication[pid] = .element(PastedRegionFakeAX.field(pid))
    ax.focused[pid] = .element(PastedRegionFakeAX.field(pid))
    ax.reads = [.text("Hi ")]
    ax.selectedRange = .range(location: 3, length: 0)
  }

  struct NotPrepared: Error {}

  /// Built through the executor's own context factory, so eligibility for the cleanup check is
  /// the production decision for `request` (#3305), never a value the fixture supplies.
  private func capture(
    tier: PasteTier = .cgEvent, bundle: String? = "com.apple.TextEdit",
    request: PasteDeliveryRequest? = nil, patience: PasteRevealPatience? = nil
  ) throws -> PasteArrivalCapture {
    guard
      let session = PasteArrivalCapture.prepare(
        PasteCascadeExecutor.arrivalContext(
          tier: tier, pid: pid, bundleID: bundle, payload: "Sarah ",
          request: request ?? self.request()),
        capturedTarget: nil, restoringCapturedTimeoutTo: 0, ax: ax, scheduler: scheduler,
        patience: patience, report: { _ in })
    else { throw NotPrepared() }
    return session
  }

  private func request(takeID: String? = "take-1") -> PasteDeliveryRequest {
    PasteDeliveryRequest(
      legacyText: "Sarah ", repairedText: nil, caretContext: nil,
      candidateDeletesDictatedText: false, targetApp: nil, targetElement: nil,
      targetElementIsRetried: false, restoreClipboardAfterPaste: true,
      keepDictationsOutOfClipboardHistory: false, terminalBudget: nil,
      takeID: takeID)
  }

  @MainActor
  final class Calls {
    var retained: [(String, Int)] = []
    var reports: [@MainActor (Bool) -> Void] = []
  }

  private func executor(_ calls: Calls) -> PasteCascadeExecutor {
    let board = NSPasteboard.withUniqueName()
    return PasteCascadeExecutor(
      pasteboard: board, policy: .baseline, revealPatience: nil,
      onRetained: { takeID, count, report in
        calls.retained.append((takeID, count))
        calls.reports.append(report)
      })
  }

  @Test("No committed session, Tier 1 or an unnamed app: no check, so today's cleanup runs")
  func noCheckWithoutAKeyPasteSession() throws {
    let exec = executor(Calls())
    #expect(exec.landingCheck(for: nil, request: request()) == nil)
    let tier1 = PasteArrivalCapture.editOnly(
      pid: pid, bundleID: "com.apple.TextEdit", payload: "Sarah ", ax: ax, scheduler: scheduler)
    #expect(exec.landingCheck(for: tier1, request: request()) == nil)
    #expect(exec.landingCheck(for: try capture(bundle: nil), request: request()) == nil)
    #expect(
      exec.landingCheck(for: try capture(bundle: "com.microsoft.VSCode"), request: request())
        == nil)
  }

  @Test(
    "A recorded-window session never gets a check, so a dispatched paste is never kept (#3304)",
    arguments: [PasteTier.cgEvent, .appleScript, .menuPaste])
  func recordedWindowSessionGetsNoCheck(tier: PasteTier) throws {
    var recorded = request()
    recorded.recordedWindow = AXUIElementCreateApplication(5001)
    let recordedSession = try capture(tier: tier, request: recorded)
    #expect(recordedSession.context.landingCheckExpected == false)
    #expect(executor(Calls()).landingCheck(for: recordedSession, request: recorded) == nil)
    // An accepted same-window retry (chunk 2): a field present, still no check.
    var retried = PasteDeliveryRequest(
      legacyText: "Sarah ", repairedText: nil, caretContext: nil,
      candidateDeletesDictatedText: false, targetApp: nil,
      targetElement: PastedRegionFakeAX.field(pid), targetElementIsRetried: true,
      restoreClipboardAfterPaste: true, keepDictationsOutOfClipboardHistory: false,
      terminalBudget: nil, takeID: "take-1")
    retried.recordedWindow = AXUIElementCreateApplication(5001)
    let retriedSession = try capture(tier: tier, request: retried)
    #expect(retriedSession.context.landingCheckExpected == false)
    #expect(executor(Calls()).landingCheck(for: retriedSession, request: retried) == nil)
    // Control: the same route without a recorded window is eligible and gets its check.
    let session = try capture(tier: tier)
    #expect(session.context.landingCheckExpected)
    #expect(executor(Calls()).landingCheck(for: session, request: request()) != nil)
  }

  @Test(
    "An Antigravity recorded-window paste reads no markers; the eligible control takes its baseline",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3305"))
  func recordedWindowAntigravityReadsNoMarkers() throws {
    ax.role = kAXTextAreaRole as String
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("")]
    var recorded = request()
    recorded.recordedWindow = AXUIElementCreateApplication(5001)
    let blocked = try capture(
      bundle: "com.google.antigravity", request: recorded, patience: PasteRevealPatience())
    #expect(ax.markerStringCalls == 0)
    blocked.cancelUnlessCommitted()
    let eligible = try capture(bundle: "com.google.antigravity", patience: PasteRevealPatience())
    #expect(ax.markerStringCalls == 1, "the eligible control reads its baseline")
    eligible.cancelUnlessCommitted()
  }

  @Test(
    "The captured field's recorded window keeps the landing check (#3961, unlike #3304)",
    arguments: [PasteTier.cgEvent, .appleScript, .menuPaste])
  func capturedFieldWindowKeepsTheCheck(tier: PasteTier) throws {
    var withFieldWindow = request()
    withFieldWindow.capturedFieldWindow = AXUIElementCreateApplication(5001)
    let session = try capture(tier: tier, request: withFieldWindow)
    #expect(session.context.landingCheckExpected)
    #expect(executor(Calls()).landingCheck(for: session, request: withFieldWindow) != nil)
  }

  @Test(
    "Each key route gets a check carrying the legacy text and this app's permission",
    arguments: [PasteTier.cgEvent, .appleScript, .menuPaste])
  func keyRouteGetsACheck(tier: PasteTier) throws {
    let session = try capture(tier: tier)
    let check = try #require(executor(Calls()).landingCheck(for: session, request: request()))
    #expect(check.legacyText == "Sarah ")
    #expect(
      check.mayRetain(.absent)
        == PasteLandingPolicy.mayRetain(
          .absent, bundleID: "com.apple.TextEdit", appClass: session.appClass, tier: tier))
    #expect(check.mayRetain(.found(.sameField)) == false)
  }

  @Test(
    "The check waits for the late watch: a sighting at 500 ms is found, so the check forbids keeping it",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func checkAwaitsTheRetentionVerdict() async throws {
    let session = try capture()
    let check = try #require(executor(Calls()).landingCheck(for: session, request: request()))
    session.commit()
    scheduler.advance(ms: 475)
    #expect(session.landing == .absent, "the 300 ms observation alone would keep the dictation")
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    try #require(session.retentionSettled)
    let decision = await check.decision()
    #expect(decision == .found(.sameField))
    #expect(decision.map(check.mayRetain) == false, "a landed paste is never kept")
  }

  @Test(
    "The check decides an untouched miss only when the app's patience ends, and then allows keeping it",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func untouchedMissWaitsForPatience() async throws {
    let session = try capture()
    let check = try #require(executor(Calls()).landingCheck(for: session, request: request()))
    session.commit()
    scheduler.advance(ms: PasteRevealPatience.defaultMs - 1)
    #expect(session.landing == .absent)
    #expect(session.retentionSettled == false, "the verdict still waits for the late watch")
    scheduler.advance(ms: 1)
    try #require(session.retentionSettled)
    let decision = try #require(await check.decision())
    #expect(decision == .absent)
    #expect(check.mayRetain(decision))
    session.cancel()
  }

  @Test(
    "A cancelled watch gives the check no decision, which is never a miss",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func cancelledWatchReleasesTheCleanup() async throws {
    let session = try capture()
    let check = try #require(executor(Calls()).landingCheck(for: session, request: request()))
    session.commit()
    scheduler.advance(ms: 400)
    session.cancel()
    try #require(session.retentionSettled)
    #expect(await check.decision() == nil)
  }

  @Test("Only a retained outcome reaches AppKit, once, with this take and the board receipt")
  func onlyRetainedIsForwarded() throws {
    let calls = Calls()
    let check = try #require(executor(calls).landingCheck(for: try capture(), request: request()))
    check.onOutcome(.yielded)
    #expect(calls.retained.isEmpty)
    check.onOutcome(.retained(changeCount: 7))
    #expect(calls.retained.count == 1)
    #expect(calls.retained.first?.0 == "take-1")
    #expect(calls.retained.first?.1 == 7)
  }

  @Test("A delivery with no take id reports nothing: there is no take to show a pill for")
  func noTakeIDReportsNothing() throws {
    let calls = Calls()
    let check = try #require(
      executor(calls).landingCheck(for: try capture(), request: request(takeID: nil)))
    check.onOutcome(.retained(changeCount: 7))
    #expect(calls.retained.isEmpty)
  }

  #if DEBUG
    // MARK: paste.landing_retained, read through the DEBUG raw hook around synchronous calls

    @MainActor private final class RawBox { var rows: [[String: Any]] = [] }

    /// The raw `paste.landing_retained` dictionaries emitted during one synchronous call; the hook
    /// in place before is kept for every other event and put back after.
    private func retainedRows(_ emit: () -> Void) -> [[String: Any]] {
      let box = RawBox()
      let prior = TelemetryService.shared.testRawPropertiesHook
      TelemetryService.shared.testRawPropertiesHook = { @Sendable name, props in
        guard name == "paste.landing_retained" else {
          prior?(name, props)
          return
        }
        nonisolated(unsafe) let props = props
        MainActor.assumeIsolated { box.rows.append(props) }
      }
      defer { TelemetryService.shared.testRawPropertiesHook = prior }
      emit()
      return box.rows
    }

    @Test(
      "A retained row waits for the overlay's verdict, then is emitted once with exactly five keys")
    func retainedRowCarriesThePillVerdictOnce() throws {
      let calls = Calls()
      let session = try capture()
      let check = try #require(executor(calls).landingCheck(for: session, request: request()))
      let early = retainedRows { check.onOutcome(.retained(changeCount: 7)) }
      #expect(early.isEmpty, "no row before the overlay answers")
      let report = try #require(calls.reports.first)
      let rows = retainedRows {
        report(true)
        report(false)  // a second answer is ignored
      }
      #expect(rows.count == 1)
      let row = try #require(rows.first)
      #expect(Set(row.keys) == ["take_id", "tier", "app_class", "outcome", "pill_shown"])
      #expect(row["take_id"] as? String == "take-1")
      #expect(row["tier"] as? String == "cgevent")
      #expect(row["app_class"] as? String == session.appClass.rawValue)
      #expect(row["outcome"] as? String == "retained")
      #expect(row["pill_shown"] as? Bool == true)
    }

    @Test("A yielded miss is one row at once, pill_shown false, and never reaches AppKit")
    func yieldedRowIsImmediate() throws {
      let calls = Calls()
      let check = try #require(executor(calls).landingCheck(for: try capture(), request: request()))
      let rows = retainedRows { check.onOutcome(.yielded) }
      #expect(calls.retained.isEmpty)
      #expect(rows.count == 1)
      #expect(rows.first?["outcome"] as? String == "yielded")
      #expect(rows.first?["pill_shown"] as? Bool == false)
    }

    @Test(
      "An Undo restore's retained and yielded rows carry origin; the request's value is snapshotted (#3437)"
    )
    func undoRowsCarryOrigin() throws {
      var undo = request()
      undo.origin = .escapeRecoveryUndo
      let calls = Calls()
      let check = try #require(executor(calls).landingCheck(for: try capture(), request: undo))
      // Mutating the caller's copy after the check exists must not change what the row says.
      undo.origin = .dictation
      _ = retainedRows { check.onOutcome(.retained(changeCount: 7)) }
      let report = try #require(calls.reports.first)
      let retained = try #require(retainedRows { report(false) }.first)
      #expect(retained["origin"] as? String == "escape_recovery_undo")
      #expect(retained.count == 6)

      let yieldedCheck = try #require(
        executor(Calls()).landingCheck(
          for: try capture(),
          request: {
            var r = request()
            r.origin = .escapeRecoveryUndo
            return r
          }()))
      let yielded = try #require(retainedRows { yieldedCheck.onOutcome(.yielded) }.first)
      #expect(yielded["origin"] as? String == "escape_recovery_undo")
    }

    @Test(
      "A retained miss with no take id has no pill to show: one row, pill_shown false, no take id")
    func retainedWithoutTakeIDIsReportedNotShown() throws {
      let calls = Calls()
      let check = try #require(
        executor(calls).landingCheck(for: try capture(), request: request(takeID: nil)))
      let rows = retainedRows { check.onOutcome(.retained(changeCount: 7)) }
      #expect(calls.retained.isEmpty)
      #expect(rows.count == 1)
      #expect(rows.first?["take_id"] == nil)
      #expect(rows.first?["pill_shown"] as? Bool == false)
    }
  #endif

  @Test("A manual-accessibility answer learned during observation is the class the permission uses")
  func appClassIsReadAtDecisionTime() async throws {
    let slack = "com.tinyspeck.slackmacgap"
    ax.manualReadFails = [pid]
    let session = try capture(bundle: slack)
    #expect(session.appClass == .other, "unknown at prepare")
    // The host answers later, during the session's own reads, and turns out to be a manual host.
    ax.manualReadFails = []
    ax.manualHosts = [pid]
    let check = try #require(executor(Calls()).landingCheck(for: session, request: request()))
    session.commit()
    // #4426: the check's decision is the retention verdict, which a miss reaches only once its
    // late watch ends; run the fake clock past the whole watch so the await cannot wait forever.
    scheduler.advance(ms: PasteRevealPatience.capMs)
    try #require(session.retentionSettled)
    let landing = try #require(await check.decision())
    #expect(landing == .absent)
    #expect(session.appClass == .manualAccessibility)
    #expect(check.mayRetain(landing))
    session.cancel()
  }

  @Test("An uncommitted session's decision is nil, which the cleanup treats as not a miss")
  func uncommittedSessionDecidesNothing() async throws {
    let session = try capture()
    let check = try #require(executor(Calls()).landingCheck(for: session, request: request()))
    #expect(await check.decision() == nil)
    session.cancelUnlessCommitted()
  }
}

/// Drift Guard: every clipboard cleanup a committed key paste schedules carries its landing check,
/// and both driver factories pass the two AppKit callbacks through (#3106 PR B).
///
/// Parsed with `SwiftParser`, so comments and strings can never satisfy it. Shape only.
@Suite("Paste cascade and factory landing wiring (#3106 PR B)", .tags(.driftGuard))
struct PasteCascadeLandingWiringTests {

  /// Every call named `name` in `source`, with its syntax node and `(label, expression)` syntax pairs.
  private static func callsWithSyntax(named name: String, in source: String) -> [(
    node: FunctionCallExprSyntax, args: [(label: String, expr: ExprSyntax)]
  )] {
    final class Finder: SyntaxVisitor {
      let name: String
      var found: [(node: FunctionCallExprSyntax, args: [(label: String, expr: ExprSyntax)])] = []
      init(name: String) {
        self.name = name
        super.init(viewMode: .sourceAccurate)
      }
      override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        let callee = node.calledExpression.trimmedDescription
        if callee == name || callee.hasSuffix(".\(name)") {
          found.append((node, node.arguments.map { ($0.label?.text ?? "_", $0.expression) }))
        }
        return .visitChildren
      }
    }
    let finder = Finder(name: name)
    finder.walk(CachedSwiftParser.parse(source: source))
    return finder.found
  }

  /// Every call named `name` in `source`, with its argument labels.
  private static func calls(named name: String, in source: String) -> [[String]] {
    callsWithSyntax(named: name, in: source).map { $0.args.map(\.label) }
  }

  /// Whether `body` declares any binding named `name` (to rule out shadowing an enclosing `if let`).
  private static func bodyBindsIdentifier(_ name: String, in body: CodeBlockSyntax) -> Bool {
    final class BindingFinder: SyntaxVisitor {
      let name: String
      var found = false
      init(name: String) {
        self.name = name
        super.init(viewMode: .sourceAccurate)
      }
      override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        if node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name {
          found = true
        }
        return .visitChildren
      }
      override func visit(_ node: OptionalBindingConditionSyntax) -> SyntaxVisitorContinueKind {
        if node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name {
          found = true
        }
        return .visitChildren
      }
    }
    let finder = BindingFinder(name: name)
    finder.walk(body)
    return finder.found
  }

  /// Whether `node` contains a direct assignment `tier = <tierCase>`.
  private static func containsTierAssignment(_ tierCase: String, in node: CodeBlockSyntax) -> Bool
  {
    final class AssignmentFinder: SyntaxVisitor {
      let tierCase: String
      var found = false
      init(tierCase: String) {
        self.tierCase = tierCase
        super.init(viewMode: .sourceAccurate)
      }
      override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = node.elements.map(\.trimmedDescription)
        if elements == ["tier", "=", tierCase] {
          found = true
        }
        return .visitChildren
      }
      override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        if node.leftOperand.trimmedDescription == "tier",
          node.operator.trimmedDescription == "=",
          node.rightOperand.trimmedDescription == tierCase
        {
          found = true
        }
        return .visitChildren
      }
    }
    let finder = AssignmentFinder(tierCase: tierCase)
    finder.walk(node)
    return finder.found
  }

  /// First enclosing `CodeBlockSyntax` above `node`.
  private static func enclosingCodeBlock(above node: Syntax) -> CodeBlockSyntax? {
    var current = node.parent
    while let syntax = current {
      if let block = syntax.as(CodeBlockSyntax.self) { return block }
      current = syntax.parent
    }
    return nil
  }

  /// Conditions of every enclosing gate (`if`/`else`, `#if`, `switch` case, earlier `guard`,
  /// closure, `do`, or loop) from `node` up to the enclosing `FunctionDeclSyntax`.
  private static func enclosingGateConditions(above node: Syntax) -> [String] {
    var result: [String] = []
    var child = node
    var current = node.parent
    while let syntax = current {
      if syntax.is(FunctionDeclSyntax.self) { break }
      if let ifExpr = syntax.as(IfExprSyntax.self),
        ifExpr.body.id == child.id || ifExpr.elseBody?.id == child.id
      {
        let branch = ifExpr.body.id == child.id ? "if" : "else"
        result.append(
          contentsOf: ifExpr.conditions.map { "\(branch): \($0.condition.trimmedDescription)" })
      } else if let clause = syntax.as(IfConfigClauseSyntax.self) {
        result.append("#if: \(clause.condition?.trimmedDescription ?? "else")")
      } else if let switchCase = syntax.as(SwitchCaseSyntax.self) {
        result.append(switchCase.label.trimmedDescription)
      } else if syntax.is(ClosureExprSyntax.self) {
        result.append("closure")
      } else if syntax.is(DoStmtSyntax.self) {
        result.append("do")
      } else if syntax.is(ForStmtSyntax.self) || syntax.is(WhileStmtSyntax.self)
        || syntax.is(RepeatStmtSyntax.self)
      {
        result.append("loop")
      } else if let block = syntax.as(CodeBlockSyntax.self) {
        let cutoff = child.positionAfterSkippingLeadingTrivia
        for item in block.statements where item.positionAfterSkippingLeadingTrivia < cutoff {
          if let guardStmt = item.item.as(GuardStmtSyntax.self) {
            result.append(
              contentsOf: guardStmt.conditions.map { "guard: \($0.condition.trimmedDescription)" })
          }
        }
      }
      child = syntax
      current = syntax.parent
    }
    return result
  }

  /// Validates every key-paste clipboard cleanup in `source`, returning descriptive failures.
  private static func cleanupWiringIssues(in source: String) -> [String] {
    var issues: [String] = []
    let restores = callsWithSyntax(named: "ClipboardCleanup.scheduleRestore", in: source)
    if restores.count != 3 {
      issues.append("expected 3 scheduleRestore calls, got \(restores.count)")
    }
    var matchedRoutes: [String] = []
    for call in restores {
      guard let landingExpr = call.args.first(where: { $0.label == "landing" })?.expr else {
        issues.append("missing landing arg on scheduleRestore: \(call.node.trimmedDescription)")
        continue
      }
      let allGates = enclosingGateConditions(above: Syntax(call.node))
      guard let snapshotIfBlock = enclosingCodeBlock(above: Syntax(call.node)),
        let snapshotIf = snapshotIfBlock.parent?.as(IfExprSyntax.self),
        snapshotIf.body.id == snapshotIfBlock.id
      else {
        issues.append("scheduleRestore not directly inside snapshot if: \(allGates)")
        continue
      }
      if snapshotIf.conditions.contains(where: { $0.condition.trimmedDescription == "tier == .cgEvent" })
      {
        matchedRoutes.append(".cgEvent")
        let expectedGates = [
          "if: let snapshot",
          "if: tier == .cgEvent",
          "else: !chromiumOmniboxStillFocused",
          "else: let windowRefusal = dispatchRefusal",
          "if: activated",
          "else: let windowRefusal = activation.windowRefusal",
          "if: tier == .clipboardOnly",
          "if: axAllowsRetry",
          "if: canAttemptKeyPaste",
          "if: systemPasteCanReachOurText",
          "if: let app = request.targetApp",
          "if: !app.isTerminated",
        ]
        if allGates != expectedGates {
          issues.append(".cgEvent gate mismatch: \(allGates)")
        }
        if landingExpr.trimmedDescription != "landingCheck(for: arrivalCapture, request: request)" {
          issues.append(".cgEvent landing mismatch: \(landingExpr.trimmedDescription)")
        }
      } else {
        guard let routeBlock = enclosingCodeBlock(above: Syntax(snapshotIf)) else {
          issues.append("missing enclosing routeBlock for \(call.node.trimmedDescription)")
          continue
        }
        let hasAppleScript = containsTierAssignment(".appleScript", in: routeBlock)
        let hasMenuPaste = containsTierAssignment(".menuPaste", in: routeBlock)
        if hasAppleScript, !hasMenuPaste {
          matchedRoutes.append(".appleScript")
          let expectedGates = [
            "if: let snapshot",
            "else: !chromiumOmniboxStillFocusedForAppleScript",
            "else: let windowRefusal = dispatchRefusal",
            "if: !isRemoteDesktopTarget",
            "else: activated",
            "else: let windowRefusal = activation.windowRefusal",
            "if: tier == .clipboardOnly",
            "if: axAllowsRetry",
            "if: canAttemptKeyPaste",
            "if: systemPasteCanReachOurText",
            "if: let app = request.targetApp",
            "if: !app.isTerminated",
          ]
          if allGates != expectedGates {
            issues.append(".appleScript gate mismatch: \(allGates)")
          }
          let statements = Array(routeBlock.statements)
          let asIfExpr: (CodeBlockItemSyntax) -> IfExprSyntax? = { item in
            item.item.as(ExpressionStmtSyntax.self)?.expression.as(IfExprSyntax.self)
              ?? item.item.as(IfExprSyntax.self)
          }
          let appleScriptIfIdx = statements.firstIndex { item in
            guard let ifStmt = asIfExpr(item) else { return false }
            return ifStmt.conditions.map(\.condition.trimmedDescription) == ["appleScriptSucceeded"]
              && containsTierAssignment(".appleScript", in: ifStmt.body)
          }
          let snapshotIfIdx = statements.firstIndex { asIfExpr($0)?.id == snapshotIf.id }
          if let appleScriptIfIdx, let snapshotIfIdx {
            if snapshotIfIdx != appleScriptIfIdx + 1 {
              issues.append(".appleScript restore not immediately after appleScriptSucceeded")
            }
          } else {
            issues.append(".appleScript restore missing appleScriptSucceeded ordering")
          }
          if let seq = landingExpr.as(SequenceExprSyntax.self) {
            let elements = Array(seq.elements)
            if elements.count != 5
              || elements.prefix(3).map(\.trimmedDescription) != ["tier", "==", ".appleScript"]
              || elements[3].as(UnresolvedTernaryExprSyntax.self)?.thenExpression.trimmedDescription
                != "landingCheck(for: arrivalCapture, request: request)"
              || !elements[4].is(NilLiteralExprSyntax.self)
            {
              issues.append(".appleScript ternary mismatch: \(seq.trimmedDescription)")
            }
          } else {
            issues.append(".appleScript landing not ternary: \(landingExpr.trimmedDescription)")
          }
        } else if hasMenuPaste, !hasAppleScript {
          matchedRoutes.append(".menuPaste")
          let expectedGates = [
            "if: let snapshot",
            "if: PasteService.pressMenuItem(menuItem)",
            "else: let windowRefusal = dispatchRefusal",
            "case .enabled:",
            "case .found(let menuItem):",
            "if: activation.activated",
            "else: let windowRefusal = activation.windowRefusal",
            "if: tier == .clipboardOnly",
            "if: classification == .nonText",
            "if: axTrusted",
            "if: !isRemoteDesktopTarget",
            "if: systemPasteCanReachOurText",
            "if: let app = request.targetApp",
            "if: !app.isTerminated",
          ]
          if allGates != expectedGates {
            issues.append(".menuPaste gate mismatch: \(allGates)")
          }
          if landingExpr.trimmedDescription != "landingCheck(for: arrivalCapture, request: request)" {
            issues.append(".menuPaste landing mismatch: \(landingExpr.trimmedDescription)")
          }
        } else {
          issues.append("unexpected route for scheduleRestore")
        }
      }
    }
    if matchedRoutes != [".cgEvent", ".appleScript", ".menuPaste"] {
      issues.append("matchedRoutes mismatch: \(matchedRoutes)")
    }

    let rewrites = callsWithSyntax(named: "ClipboardCleanup.scheduleLegacyRewrite", in: source)
    if rewrites.count != 2 {
      issues.append("expected 2 scheduleLegacyRewrite calls, got \(rewrites.count)")
    }
    let checkedRewrites = rewrites.filter { $0.args.contains { $0.label == "landing" } }
    if checkedRewrites.count != 1 {
      issues.append("expected 1 checked scheduleLegacyRewrite, got \(checkedRewrites.count)")
    }
    if let checked = checkedRewrites.first {
      if checked.args.first(where: { $0.label == "landing" })?.expr.trimmedDescription != "landing" {
        issues.append("checked rewrite landing arg mismatch")
      }
      let rewriteGates = enclosingGateConditions(above: Syntax(checked.node))
      let expectedRewriteGates = [
        "if: classification != .remoteSession",
        "if: !request.restoreClipboardAfterPaste",
        "if: let submitted = submittedClipboardChangeCount",
        "if: let landing = landingCheck(for: committedArrivalCapture, request: request)",
        "else: tier == .clipboardOnly",
      ]
      if rewriteGates != expectedRewriteGates {
        issues.append("checked rewrite gate mismatch: \(rewriteGates)")
      }
      if let block = enclosingCodeBlock(above: Syntax(checked.node)),
        let ifExpr = block.parent?.as(IfExprSyntax.self),
        bodyBindsIdentifier("landing", in: ifExpr.body)
      {
        issues.append("checked rewrite shadows landing binding")
      }
    }
    return issues
  }

  private static func source(_ path: String) throws -> String {
    try String(contentsOf: RepoRoot.sourceURL(path), encoding: .utf8)
  }

  /// Every argument labelled one of `labels`, as its expression text, in source order.
  private static func arguments(labelled labels: Set<String>, in source: String) -> [String] {
    final class Finder: SyntaxVisitor {
      let labels: Set<String>
      var found: [String] = []
      init(labels: Set<String>) {
        self.labels = labels
        super.init(viewMode: .sourceAccurate)
      }
      override func visit(_ node: LabeledExprSyntax) -> SyntaxVisitorContinueKind {
        if let label = node.label?.text, labels.contains(label) {
          found.append(node.expression.trimmedDescription)
        }
        return .visitChildren
      }
    }
    let finder = Finder(labels: labels)
    finder.walk(CachedSwiftParser.parse(source: source))
    return finder.found
  }

  /// Every call to `PasteRevealPatience()` (a new estimator) in `source`.
  private static func estimatorConstructions(in source: String) -> Int {
    calls(named: "PasteRevealPatience", in: source).count
  }

  @Test(
    "One paste-patience estimate is built at launch and forwarded, never replaced, to every paste (#4426)",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func onePatienceEstimateReachesEveryPaste() throws {
    // Each hop's file, and the exact expressions its forwarding arguments must be. A fresh
    // `PasteRevealPatience()` anywhere on the path, or a dropped hop, changes these lists.
    let hops: [(path: String, label: String, expected: [String])] = [
      (
        "Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift", "revealPatience",
        ["revealPatience", "revealPatience", "revealPatience"]
      ),
      (
        "Sources/EnviousWisprPipeline/KernelDictationDriverFactory.swift", "revealPatience",
        ["inputs.revealPatience", "inputs.revealPatience", "revealPatience"]
      ),
      (
        "Sources/EnviousWisprAppKit/App/DictationRuntime/DictationLifecycleCoordinator.swift",
        "revealPatience", ["self.revealPatience"]
      ),
      (
        "Sources/EnviousWisprAppKit/App/EscapeRecoveryWiring.swift", "revealPatience",
        ["revealPatience"]
      ),
      (
        "Sources/EnviousWisprPipeline/HeldTextDelivery.swift", "revealPatience",
        ["revealPatience"]
      ),
      ("Sources/EnviousWisprPipeline/PasteCascadeExecutor.swift", "patience", ["revealPatience"]),
    ]
    var constructions = 0
    for hop in hops {
      let text = try Self.source(hop.path)
      #expect(
        Self.arguments(labelled: [hop.label], in: text) == hop.expected, "\(hop.path)")
      constructions += Self.estimatorConstructions(in: text)
    }
    #expect(constructions == 1, "exactly one estimator, built at launch")
    let boot = try Self.source("Sources/EnviousWisprAppKit/App/WisprBootstrapper.swift")
    #expect(boot.contains("let revealPatience = PasteRevealPatience()"))
    // Undo's positional hand-off to the held delivery passes the same value last.
    let wiring = try Self.source("Sources/EnviousWisprAppKit/App/EscapeRecoveryWiring.swift")
    #expect(wiring.contains("settings, onRetained, revealPatience)"))
  }

  @Test("All three restore-ON key-paste cleanups and the restore-OFF one carry a landing check")
  func cascadeCleanupsCarryTheCheck() throws {
    let text = try Self.source("Sources/EnviousWisprPipeline/PasteCascadeExecutor.swift")
    #expect(Self.cleanupWiringIssues(in: text).isEmpty, "\(Self.cleanupWiringIssues(in: text))")

    // Negative controls: moving a restore behind `#if DEBUG` or `recordedWindow == nil`,
    // flipping `tier == .appleScript`, or dropping `!request.restoreClipboardAfterPaste` must fail.
    let cgRestore = """
                if let snapshot, tier == .cgEvent {
                  // Scheduled, not awaited (#2197). Only when Tier 2 actually dispatched; a pre-post
                  // abort or creation failure falls through to Tier 3 and must not leave a stale restore.
                  ClipboardCleanup.scheduleRestore(
                    snapshot, changeCountAfterPaste: dispatchResult.changeCount,
                    markTransient: request.keepDictationsOutOfClipboardHistory, tier: tier,
                    landing: landingCheck(for: arrivalCapture, request: request))
                }
      """
    let debugOnlyRestore = text.replacingOccurrences(
      of: "ClipboardCleanup.scheduleRestore(\n              snapshot, changeCountAfterPaste: dispatchResult.changeCount,",
      with: "#if DEBUG\n            ClipboardCleanup.scheduleRestore(\n              snapshot, changeCountAfterPaste: dispatchResult.changeCount,")
      .replacingOccurrences(
        of: "landing: landingCheck(for: arrivalCapture, request: request))\n          }",
        with: "landing: landingCheck(for: arrivalCapture, request: request))\n            #endif\n          }")
    #expect(debugOnlyRestore != text && !Self.cleanupWiringIssues(in: debugOnlyRestore).isEmpty)

    let recordedWindowGated = text.replacingOccurrences(
      of: cgRestore,
      with: "          if request.recordedWindow == nil {\n\(cgRestore)\n          }")
    #expect(
      recordedWindowGated != text && !Self.cleanupWiringIssues(in: recordedWindowGated).isEmpty)

    let flippedAppleScript = text.replacingOccurrences(
      of: "landing: tier == .appleScript\n                ? landingCheck(for: arrivalCapture, request: request) : nil)",
      with: "landing: tier != .appleScript\n                ? landingCheck(for: arrivalCapture, request: request) : nil)")
    #expect(
      flippedAppleScript != text && !Self.cleanupWiringIssues(in: flippedAppleScript).isEmpty)

    let restoreOnRewrite = text.replacingOccurrences(
      of: "else if classification != .remoteSession, !request.restoreClipboardAfterPaste,",
      with: "else if classification != .remoteSession,")
    #expect(restoreOnRewrite != text && !Self.cleanupWiringIssues(in: restoreOnRewrite).isEmpty)
  }

  @Test("The factory hands onRetained to the cascade and tells AppKit of each accepted take")
  func factoryWiresBothCallbacks() throws {
    let text = try Self.source("Sources/EnviousWisprPipeline/KernelDictationDriverFactory.swift")
    let executors = Self.calls(named: "PasteCascadeExecutor", in: text)
    #expect(executors.count == 1)
    #expect(executors.first?.contains("onRetained") == true, "\(executors)")
    let assembled = Self.calls(named: "assembleDriver", in: text)
    #expect(assembled.count == 2)
    #expect(
      assembled.allSatisfy { $0.contains("onTakeAccepted") && $0.contains("onRetained") },
      "\(assembled)")
    // Order inside the acceptance relay: the sink first, then AppKit.
    let accept = try #require(
      text.range(of: "lifecycleSink.acceptSession(takeID: takeID, model: model)"))
    let told = try #require(text.range(of: "onTakeAccepted(takeID)"))
    #expect(accept.upperBound <= told.lowerBound)
  }
}
