import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Drift guard (#4973 / #4974): PR 1 UI/activation/menu-bar/Settings/overlay/snapshot owners
/// and PR 2A Dictation (`RecordingStarter`, `RecordingSessionKernel`,
/// `KernelDictationDriverFactory`) & `HistoryPaste` owners must read cached or async
/// `PermissionsService` state rather than calling synchronous OS permission checks
/// (`AXIsProcessTrusted`, `AVCaptureDevice.authorizationStatus`, `EKEventStore.authorizationStatus`,
/// `CalendarAccess.status`, `CalendarAccess.request`) or temporary `*Live` / `microphoneNeedsAsking`
/// / `microphonePermissionIsDenied` bridges on `@MainActor`.
@Suite("PR 1 + PR 2A + PR 2B off-main permission call sites — #4973 / #4974", .tags(.driftGuard))
struct PermissionOffMainCallSiteTests {
  static let guardedAppKitFiles = [
    "Sources/EnviousWisprAppKit/App/AppLifecycleCoordinator.swift",
    "Sources/EnviousWisprAppKit/App/MenuBarController.swift",
    "Sources/EnviousWisprAppKit/Views/Settings/PermissionsSettingsView.swift",
    "Sources/EnviousWisprAppKit/App/MeetingOnboardingModel.swift",
    "Sources/EnviousWisprAppKit/Views/Settings/MeetingControls.swift",
    "Sources/EnviousWisprAppKit/App/Overlay/OverlayWindowHost.swift",
    "Sources/EnviousWisprAppKit/App/StandingSnapshotBuilder.swift",
    "Sources/EnviousWisprAppKit/App/DictationRuntime/RecordingStarter.swift",
    "Sources/EnviousWisprAppKit/Views/Main/HistoryPaste.swift",
    "Sources/EnviousWisprAppKit/App/OnboardingProgress.swift",
    "Sources/EnviousWisprAppKit/App/Onboarding/OnboardingCoordinator+Live.swift",
    "Sources/EnviousWisprAppKit/App/Onboarding/OnboardingCoordinator.swift",
    "Sources/EnviousWisprAppKit/App/Onboarding/OnboardingRuntime.swift",
    "Sources/EnviousWisprAppKit/App/Onboarding/SetupSession+Live.swift",
    "Sources/EnviousWisprAppKit/App/Onboarding/SetupSession.swift",
    "Sources/EnviousWisprAppKit/App/Debug/DevControl/DevControlOnboarding.swift",
    "Sources/EnviousWisprAppKit/Views/Onboarding/SetupWindowRoot.swift",
    "Sources/EnviousWisprAppKit/Views/Onboarding/SetupPracticeRoute.swift",
    "Sources/EnviousWisprAppKit/Views/Onboarding/SetupPermissions.swift",
    "Sources/EnviousWisprAppKit/Views/Onboarding/SetupPermissionsScreen.swift",
    "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
    "Sources/EnviousWisprPipeline/KernelDictationDriverFactory.swift",
  ]

  static let permissionsServiceFile = "Sources/EnviousWisprServices/PermissionsService.swift"

  private static let modulePrefixes = [
    "ApplicationServices.", "AVFoundation.", "EventKit.", "EnviousWisprServices.",
  ]

  private static let forbiddenOSPrimitives: Set<String> = [
    "AXIsProcessTrusted",
    "AVCaptureDevice.authorizationStatus",
    "EKEventStore.authorizationStatus",
    "CalendarAccess.status",
    "CalendarAccess.request",
  ]

  private static let forbiddenAppKitBridges: Set<String> = [
    "microphoneStatusLive",
    "microphoneNeedsAsking",
    "accessibilityGrantedLive",
    "microphonePermissionIsDenied",
  ]

  private static func strip(_ s: String) -> String {
    s.hasPrefix("`") && s.hasSuffix("`") && s.count >= 2 ? String(s.dropFirst().dropLast()) : s
  }

  private static func unwrapOneParen(_ expr: ExprSyntax) -> ExprSyntax? {
    guard let t = expr.as(TupleExprSyntax.self), t.elements.count == 1,
      let only = t.elements.first, only.label == nil
    else { return nil }
    return only.expression
  }

  private static func calleeName(_ expr: ExprSyntax) -> String {
    var parts: [String] = []
    var cur = expr
    while let inner = unwrapOneParen(cur) { cur = inner }
    while let m = cur.as(MemberAccessExprSyntax.self) {
      parts.append(strip(m.declName.baseName.text))
      guard let base = m.base else { return ([""] + parts.reversed()).joined(separator: ".") }
      cur = base
      while let inner = unwrapOneParen(cur) { cur = inner }
    }
    if let d = cur.as(DeclReferenceExprSyntax.self) {
      parts.append(strip(d.baseName.text))
    } else {
      parts.append(cur.trimmedDescription)
    }
    var joined = parts.reversed().joined(separator: ".")
    if let p = modulePrefixes.first(where: { joined.hasPrefix($0) }) { joined.removeFirst(p.count) }
    return joined
  }

  final class Visitor: SyntaxVisitor {
    var forbiddenSites: [String] = []
    private var directCalleeIDs: Set<SyntaxIdentifier> = []
    private let checkBridges: Bool
    private var skipSubtreeDepth = 0

    init(checkBridges: Bool) {
      self.checkBridges = checkBridges
      super.init(viewMode: .sourceAccurate)
    }

    private static func isBaseOfOuterMember(_ node: Syntax) -> Bool {
      var cur = node
      while let p = cur.parent {
        if let e = p.as(LabeledExprSyntax.self), e.label == nil,
          let list = e.parent?.as(LabeledExprListSyntax.self), list.count == 1,
          let tuple = list.parent?.as(TupleExprSyntax.self)
        {
          cur = Syntax(tuple)
          continue
        }
        return p.as(MemberAccessExprSyntax.self)?.base?.id == cur.id
      }
      return false
    }

    private static func isParameterDefaultClause(_ node: Syntax) -> Bool {
      var cur: Syntax? = node
      while let current = cur {
        if current.is(InitializerClauseSyntax.self),
          current.parent?.is(FunctionParameterSyntax.self) == true
        {
          return true
        }
        if current.is(CodeBlockSyntax.self) {
          return false
        }
        cur = current.parent
      }
      return false
    }

    private static func isTemporaryPR1BridgeDeclaration(_ node: Syntax) -> Bool {
      var cur: Syntax? = node
      while let current = cur {
        if let v = current.as(VariableDeclSyntax.self),
          let binding = v.bindings.first,
          let id = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
          forbiddenAppKitBridges.contains(strip(id))
        {
          return true
        }
        cur = current.parent
      }
      return false
    }

    private func recordIfForbidden(_ expr: ExprSyntax) {
      guard skipSubtreeDepth == 0 else { return }
      let syntax = Syntax(expr)
      if !checkBridges,
        Self.isParameterDefaultClause(syntax) || Self.isTemporaryPR1BridgeDeclaration(syntax)
      {
        return
      }
      let name = PermissionOffMainCallSiteTests.calleeName(expr)
      if forbiddenOSPrimitives.contains(name) {
        forbiddenSites.append(name)
        return
      }
      if checkBridges {
        let leaf = name.split(separator: ".").last.map(String.init) ?? name
        if forbiddenAppKitBridges.contains(leaf) {
          forbiddenSites.append(leaf)
        }
      }
    }

    private func checkRef(_ node: some ExprSyntaxProtocol) {
      guard !directCalleeIDs.contains(node.id),
        !Self.isBaseOfOuterMember(Syntax(node)),
        !(node.is(DeclReferenceExprSyntax.self)
          && node.parent?.is(MemberAccessExprSyntax.self) == true)
      else {
        return
      }
      recordIfForbidden(ExprSyntax(node))
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
      var cur: ExprSyntax? = node.calledExpression
      while let c = cur {
        directCalleeIDs.insert(c.id)
        cur = PermissionOffMainCallSiteTests.unwrapOneParen(c)
      }
      recordIfForbidden(node.calledExpression)
      return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
      checkRef(node)
      return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
      checkRef(node)
      return .visitChildren
    }
  }

  @Test("PR 1 guarded AppKit files have zero sync OS permission calls or *Live bridges")
  func guardedAppKitFilesAreClean() throws {
    for file in Self.guardedAppKitFiles {
      let visitor = Visitor(checkBridges: true)
      visitor.walk(try CachedSwiftParser.snapshot(at: RepoRoot.url.appending(path: file)).tree)
      #expect(
        visitor.forbiddenSites.isEmpty,
        "\(file): forbidden sync permission calls found: \(visitor.forbiddenSites)")
    }
  }

  @Test("PermissionsService methods/init bodies never execute sync OS status primitives directly")
  func permissionsServiceMethodsAreOffMainClean() throws {
    let visitor = Visitor(checkBridges: false)
    visitor.walk(
      try CachedSwiftParser.snapshot(
        at: RepoRoot.url.appending(path: Self.permissionsServiceFile)
      ).tree)
    #expect(
      visitor.forbiddenSites.isEmpty,
      "\(Self.permissionsServiceFile): forbidden sync OS calls in method/init bodies: \(visitor.forbiddenSites)")
  }

  @Test("AST guard flags direct, qualified, backticked, parenthesized, and un-invoked permission refs while accepting cached reads")
  func astGuardFlagsAllVariantsAndAcceptsCached() {
    let fixture = """
      @MainActor final class S {
        func bad(_ p: PermissionsService) {
          _ = AXIsProcessTrusted()
          _ = ApplicationServices.`AXIsProcessTrusted`()
          _ = (AXIsProcessTrusted)()
          let fn = AVCaptureDevice.authorizationStatus
          _ = fn(.audio)
          _ = EKEventStore.authorizationStatus(for: .event)
          _ = CalendarAccess.status()
          _ = p.microphoneStatusLive
          _ = p.microphoneNeedsAsking
          _ = p.accessibilityGrantedLive
          _ = p.microphonePermissionIsDenied
        }
        func good(_ p: PermissionsService) {
          _ = p.microphoneStatus
          _ = p.calendarStatus
          _ = p.accessibilityGranted
          _ = p.cachedMicrophonePermissionIsDenied
          _ = p.liveMicrophonePermissionIsDenied
          _ = p.liveAccessibilityGranted
        }
      }
      @MainActor final class KernelCheck {
        let checkMicrophonePermissionDenied:
          @MainActor (ContinuousClock.Instant) async -> PermissionQueryOutcome<Bool>
        init(
          checkMicrophonePermissionDenied:
            @escaping @MainActor (ContinuousClock.Instant) async -> PermissionQueryOutcome<Bool>
        ) {
          self.checkMicrophonePermissionDenied = checkMicrophonePermissionDenied
        }
        func probe() async {
          _ = await checkMicrophonePermissionDenied(.now)
        }
      }
      """
    let visitor = Visitor(checkBridges: true)
    visitor.walk(CachedSwiftParser.parse(source: fixture))
    #expect(
      visitor.forbiddenSites
        == [
          "AXIsProcessTrusted",
          "AXIsProcessTrusted",
          "AXIsProcessTrusted",
          "AVCaptureDevice.authorizationStatus",
          "EKEventStore.authorizationStatus",
          "CalendarAccess.status",
          "microphoneStatusLive",
          "microphoneNeedsAsking",
          "accessibilityGrantedLive",
          "microphonePermissionIsDenied",
        ])
  }
}
