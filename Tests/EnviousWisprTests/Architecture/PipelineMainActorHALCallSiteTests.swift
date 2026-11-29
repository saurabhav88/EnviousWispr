import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Drift guard (#4934): the three `@MainActor` pipeline files must read
/// `audioCapture.cachedSystemDefaultInputDeviceUID` rather than calling CoreAudio / HAL directly.
@Suite("Pipeline @MainActor HAL call sites — #4934", .tags(.driftGuard))
struct PipelineMainActorHALCallSiteTests {
  static let guardedFiles = [
    "Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift",
    "Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift",
    "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
  ]
  private static let modulePrefixes = ["EnviousWisprAudio.", "CoreAudio.", "AudioToolbox."]
  private static func strip(_ s: String) -> String {
    s.hasPrefix("`") && s.hasSuffix("`") && s.count >= 2 ? String(s.dropFirst().dropLast()) : s
  }
  private static func unwrapOneParen(_ expr: ExprSyntax) -> ExprSyntax? {
    guard let t = expr.as(TupleExprSyntax.self), t.elements.count == 1,
      let only = t.elements.first, only.label == nil else { return nil }
    return only.expression
  }
  private static func calleeInfo(_ expr: ExprSyntax) -> (name: String, declLabel: String?) {
    var parts: [String] = []
    var cur = expr
    while let inner = unwrapOneParen(cur) { cur = inner }
    var declLabel: String?
    while let m = cur.as(MemberAccessExprSyntax.self) {
      declLabel = declLabel ?? m.declName.argumentNames?.arguments.first.map { strip($0.name.text) }
      parts.append(strip(m.declName.baseName.text))
      guard let base = m.base else { return (([""] + parts.reversed()).joined(separator: "."), declLabel) }
      cur = base
      while let inner = unwrapOneParen(cur) { cur = inner }
    }
    if let d = cur.as(DeclReferenceExprSyntax.self) {
      declLabel = declLabel ?? d.argumentNames?.arguments.first.map { strip($0.name.text) }
      parts.append(strip(d.baseName.text))
    } else { parts.append(cur.trimmedDescription) }
    var joined = parts.reversed().joined(separator: ".")
    if let p = modulePrefixes.first(where: { joined.hasPrefix($0) }) { joined.removeFirst(p.count) }
    return (joined, declLabel)
  }

  final class Visitor: SyntaxVisitor {
    var halSites: [String] = []
    var cachedUIDReads = 0
    private var directCalleeIDs: Set<SyntaxIdentifier> = []
    init() { super.init(viewMode: .sourceAccurate) }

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

    private func check(_ expr: ExprSyntax, callLabel: String?) {
      let info = PipelineMainActorHALCallSiteTests.calleeInfo(expr)
      let label = callLabel ?? info.declLabel
      if AudioUnitLaneCallSiteTests.isHardwareCall(info.name, firstArgLabel: label)
        || (info.name == "AudioDeviceEnumerator.transportLabel" && label == nil)
      { halSites.append(info.name) }
    }

    private func checkRef(_ node: some ExprSyntaxProtocol) {
      guard !directCalleeIDs.contains(node.id), !Self.isBaseOfOuterMember(Syntax(node)) else { return }
      check(ExprSyntax(node), callLabel: nil)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
      var cur: ExprSyntax? = node.calledExpression
      while let c = cur {
        directCalleeIDs.insert(c.id)
        cur = PipelineMainActorHALCallSiteTests.unwrapOneParen(c)
      }
      let callLabel = node.arguments.first?.label.map { PipelineMainActorHALCallSiteTests.strip($0.text) }
      check(node.calledExpression, callLabel: callLabel)
      return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
      if PipelineMainActorHALCallSiteTests.strip(node.declName.baseName.text) == "cachedSystemDefaultInputDeviceUID" {
        cachedUIDReads += 1
      }
      checkRef(node)
      return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
      checkRef(node)
      return .visitChildren
    }
  }

  @Test("guarded pipeline files contain zero direct HAL calls and read the cached default UID")
  func pipelineFilesHaveZeroDirectHALCalls() throws {
    var totalCachedReads = 0
    for file in Self.guardedFiles {
      let v = Visitor()
      v.walk(try CachedSwiftParser.snapshot(at: RepoRoot.url.appending(path: file)).tree)
      #expect(v.halSites.isEmpty, "\(file): direct HAL calls found: \(v.halSites)")
      #expect(v.cachedUIDReads >= 1, "\(file): expected cachedSystemDefaultInputDeviceUID read")
      totalCachedReads += v.cachedUIDReads
    }
    #expect(totalCachedReads == 4)
  }

  @Test("guard flags direct, qualified, backticked, parenthesized, overload, and local-binding HAL refs while accepting pure formatting and cached reads")
  func guardFlagsDirectHALCallsAndAcceptsCachedReads() {
    let fixture = """
      @MainActor final class S {
        func bad(_ id: AudioDeviceID) -> String? {
          _ = AudioDeviceEnumerator.defaultInputDeviceUID()
          _ = EnviousWisprAudio.AudioDeviceEnumerator.defaultInputDeviceUID()
          _ = AudioDeviceEnumerator.`defaultInputDeviceUID`()
          _ = (AudioDeviceEnumerator.defaultInputDeviceUID)()
          let readDefault = AudioDeviceEnumerator.defaultInputDeviceUID
          let coreGetter = AudioObjectGetPropertyData
          _ = (AudioDeviceEnumerator.transportLabel(for:))(id)
          _ = AudioDeviceEnumerator.transportLabel(for: id)
          _ = AudioObjectGetPropertyData(0, nil, 0, nil, nil, nil)
          return coreGetter != nil ? readDefault() : nil
        }
        func good(_ c: any AudioCaptureInterface) -> String? {
          let fmt = AudioDeviceEnumerator.transportLabel(forTransportType:)
          _ = fmt(nil) ?? AudioDeviceEnumerator.transportLabel(forTransportType: nil)
          return c.cachedSystemDefaultInputDeviceUID
        }
      }
      """
    let v = Visitor()
    v.walk(CachedSwiftParser.parse(source: fixture))
    #expect(
      v.halSites
        == Array(repeating: "AudioDeviceEnumerator.defaultInputDeviceUID", count: 5) + [
          "AudioObjectGetPropertyData", "AudioDeviceEnumerator.transportLabel",
          "AudioDeviceEnumerator.transportLabel", "AudioObjectGetPropertyData",
        ])
    #expect(v.cachedUIDReads == 1)
  }
}
