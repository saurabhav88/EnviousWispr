import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Drift guard (#4934): the three `@MainActor` pipeline files that build capture-failure and
/// lifecycle telemetry must read `audioCapture.cachedSystemDefaultInputDeviceUID` rather than
/// issuing direct CoreAudio / HAL hardware calls on `@MainActor`. When this fails, a synchronous
/// CoreAudio read has re-entered the pipeline capture or failure-reporting path.
@Suite("Pipeline @MainActor HAL call sites — #4934", .tags(.driftGuard))
struct PipelineMainActorHALCallSiteTests {

  static let guardedFiles = [
    "Sources/EnviousWisprPipeline/AudioCaptureFailureExtras.swift",
    "Sources/EnviousWisprPipeline/KernelLifecycleTelemetrySink.swift",
    "Sources/EnviousWisprPipeline/RecordingSessionKernel.swift",
  ]

  private static let modulePrefixes = [
    "EnviousWisprAudio.",
    "CoreAudio.",
    "AudioToolbox.",
  ]

  struct Site: CustomStringConvertible {
    let callee: String
    let line: Int
    var description: String { "\(callee) line \(line)" }
  }

  /// Normalizes a callee expression through SwiftSyntax identifiers so backticks, trivia, and
  /// module qualification (`EnviousWisprAudio.AudioDeviceEnumerator.defaultInputDeviceUID`) match
  /// identically to their bare spelling.
  static func normalizedCallee(_ expr: ExprSyntax) -> String {
    var parts: [String] = []
    var current = expr
    while let member = current.as(MemberAccessExprSyntax.self) {
      parts.append(stripBackticks(member.declName.baseName.text))
      if let base = member.base {
        current = base
      } else {
        parts.append("")
        return parts.reversed().joined(separator: ".")
      }
    }
    if let decl = current.as(DeclReferenceExprSyntax.self) {
      parts.append(stripBackticks(decl.baseName.text))
    } else {
      parts.append(current.trimmedDescription)
    }
    var joined = parts.reversed().joined(separator: ".")
    for prefix in modulePrefixes where joined.hasPrefix(prefix) {
      joined.removeFirst(prefix.count)
      break
    }
    return joined
  }

  private static func stripBackticks(_ text: String) -> String {
    if text.hasPrefix("`"), text.hasSuffix("`"), text.count >= 2 {
      return String(text.dropFirst().dropLast())
    }
    return text
  }

  final class Visitor: SyntaxVisitor {
    var halSites: [Site] = []
    var cachedUIDReads = 0
    let converter: SourceLocationConverter

    init(_ tree: SourceFileSyntax, file: String) {
      converter = SourceLocationConverter(fileName: file, tree: tree)
      super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
      let callee = PipelineMainActorHALCallSiteTests.normalizedCallee(node.calledExpression)
      let firstArgLabel = node.arguments.first?.label.map {
        PipelineMainActorHALCallSiteTests.stripBackticks($0.text)
      }
      if AudioUnitLaneCallSiteTests.isHardwareCall(callee, firstArgLabel: firstArgLabel) {
        let line = converter.location(for: node.positionAfterSkippingLeadingTrivia).line
        halSites.append(Site(callee: callee, line: line))
      }
      return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
      let name = PipelineMainActorHALCallSiteTests.stripBackticks(node.declName.baseName.text)
      if name == "cachedSystemDefaultInputDeviceUID" {
        cachedUIDReads += 1
      }
      return .visitChildren
    }
  }

  static func scan(source: String, file: String = "fixture.swift") -> (
    halSites: [Site], cachedUIDReads: Int
  ) {
    let tree = CachedSwiftParser.parse(source: source)
    let visitor = Visitor(tree, file: file)
    visitor.walk(tree)
    return (visitor.halSites, visitor.cachedUIDReads)
  }

  static func scan(path: String) throws -> (halSites: [Site], cachedUIDReads: Int) {
    let snapshot = try CachedSwiftParser.snapshot(at: RepoRoot.url.appending(path: path))
    let visitor = Visitor(snapshot.tree, file: path)
    visitor.walk(snapshot.tree)
    return (visitor.halSites, visitor.cachedUIDReads)
  }

  @Test("guarded pipeline files contain zero direct HAL calls and read the cached default UID")
  func pipelineFilesHaveZeroDirectHALCalls() throws {
    var totalCachedReads = 0
    for file in Self.guardedFiles {
      let result = try Self.scan(path: file)
      #expect(result.halSites.isEmpty, "\(file): direct HAL calls found: \(result.halSites)")
      #expect(result.cachedUIDReads >= 1, "\(file): expected cachedSystemDefaultInputDeviceUID read")
      totalCachedReads += result.cachedUIDReads
    }
    #expect(totalCachedReads == 4)
  }

  @Test("the guard flags direct, module-qualified, and backticked HAL calls while accepting cached reads")
  func guardFlagsDirectHALCallsAndAcceptsCachedReads() {
    let fixture = """
      @MainActor final class PipelineSample {
        func badPlain() -> String? { AudioDeviceEnumerator.defaultInputDeviceUID() }
        func badQualified() -> String? {
          EnviousWisprAudio.AudioDeviceEnumerator.defaultInputDeviceUID()
        }
        func badBackticked() -> String? {
          AudioDeviceEnumerator.`defaultInputDeviceUID`()
        }
        func badTransport(_ id: AudioDeviceID) -> String? {
          AudioDeviceEnumerator.transportLabel(for: id)
        }
        func badCoreAudio() {
          _ = AudioObjectGetPropertyData(0, nil, 0, nil, nil, nil)
        }
        func good(_ audioCapture: any AudioCaptureInterface) -> String? {
          _ = AudioDeviceEnumerator.transportLabel(forTransportType: nil)
          return audioCapture.cachedSystemDefaultInputDeviceUID
        }
      }
      """
    let result = Self.scan(source: fixture)
    #expect(
      result.halSites.map(\.callee) == [
        "AudioDeviceEnumerator.defaultInputDeviceUID",
        "AudioDeviceEnumerator.defaultInputDeviceUID",
        "AudioDeviceEnumerator.defaultInputDeviceUID",
        "AudioDeviceEnumerator.transportLabel",
        "AudioObjectGetPropertyData",
      ])
    #expect(result.cachedUIDReads == 1)
  }
}
