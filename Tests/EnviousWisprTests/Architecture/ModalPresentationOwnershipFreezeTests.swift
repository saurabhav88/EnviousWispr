import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Structural ownership guard (#5194, #4898): every AppKit app-modal presentation in `Sources/`
/// must flow through `MainRunLoopModal` (`Sources/EnviousWisprAppKit/App/MainRunLoopModal.swift`).
/// Raw `runModal`, `runModalSession`, `beginModalSession`, and `endModalSession` calls/references
/// elsewhere in `Sources/` are forbidden so no dialog or panel can block Swift concurrency's
/// main-queue job or break single-flight modal serialization.
@Suite("Modal presentation ownership (#5194, #4898)", .tags(.driftGuard))
struct ModalPresentationOwnershipFreezeTests {
  private static let permittedOwnerPath = "Sources/EnviousWisprAppKit/App/MainRunLoopModal.swift"

  private static let bannedNames: Set<String> = [
    "runModal",
    "runModalSession",
    "beginModalSession",
    "endModalSession",
  ]

  private final class Visitor: SyntaxVisitor {
    var hits: [(name: String, line: Int)] = []
    private var seenPositions: Set<AbsolutePosition> = []
    private let converter: SourceLocationConverter

    init(tree: SourceFileSyntax, filePath: String) {
      self.converter = SourceLocationConverter(fileName: filePath, tree: tree)
      super.init(viewMode: .sourceAccurate)
    }

    private static func stripBackticks(_ text: String) -> String {
      text.hasPrefix("`") && text.hasSuffix("`") && text.count >= 2
        ? String(text.dropFirst().dropLast()) : text
    }

    private func recordIfBanned(_ rawName: String, at position: AbsolutePosition) {
      let name = Self.stripBackticks(rawName)
      guard ModalPresentationOwnershipFreezeTests.bannedNames.contains(name) else { return }
      guard seenPositions.insert(position).inserted else { return }
      let loc = converter.location(for: position)
      hits.append((name: name, line: loc.line))
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
      recordIfBanned(node.declName.baseName.text, at: node.declName.positionAfterSkippingLeadingTrivia)
      return .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
      // Avoid double-reporting MemberAccessExprSyntax's declName (DeclReference isn't a child of MemberAccess,
      // but bare references inside #if or local closures are DeclReferenceExprSyntax).
      recordIfBanned(node.baseName.text, at: node.positionAfterSkippingLeadingTrivia)
      return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
      recordIfBanned(node.name.text, at: node.name.positionAfterSkippingLeadingTrivia)
      return .visitChildren
    }
  }

  private static func scan(source: String, path: String, preparedTree: SourceFileSyntax? = nil)
    -> [(name: String, line: Int)]
  {
    let tree = preparedTree ?? CachedSwiftParser.parse(source: source)
    let visitor = Visitor(tree: tree, filePath: path)
    visitor.walk(tree)
    return visitor.hits
  }

  @Test("Sources/ contains zero non-MainRunLoopModal AppKit modal-loop references")
  func noRawModalCallsOutsideOwner() throws {
    let sourcesRoot = RepoRoot.url.appendingPathComponent("Sources", isDirectory: true)
    let enumerator = try #require(
      FileManager.default.enumerator(
        at: sourcesRoot,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
      )
    )
    var violations: [String] = []
    let rootPrefix = RepoRoot.url.standardizedFileURL.path + "/"

    while let item = enumerator.nextObject() as? URL {
      guard item.pathExtension == "swift" else { continue }
      let fullPath = item.standardizedFileURL.path
      let relative =
        fullPath.hasPrefix(rootPrefix) ? String(fullPath.dropFirst(rootPrefix.count)) : fullPath
      guard relative != Self.permittedOwnerPath else { continue }

      let snapshot = try CachedSwiftParser.snapshot(at: item)
      let hits = Self.scan(source: snapshot.source, path: relative, preparedTree: snapshot.tree)
      for hit in hits {
        violations.append("\(relative):\(hit.line):\(hit.name)")
      }
    }

    #expect(
      violations.isEmpty,
      "Found raw AppKit modal references outside \(Self.permittedOwnerPath): \(violations.joined(separator: ", "))"
    )
  }

  @Test("AST scanner detects direct, member, bare, backticked, optional, multiline, and #if references")
  func scannerCatchesAllSyntacticVariants() {
    let sample = """
      func probe(panel: AnyObject?, app: AnyObject) {
        _ = panel.runModal()
        _ = panel?.runModal(for: panel)
        _ = panel
          .`runModal`()
        let ref = beginModalSession
        _ = app.runModalSession(ref)
        #if SOME_UNUSED_FLAG
        app.endModalSession(ref)
        #endif
      }
      """
    let hits = Self.scan(source: sample, path: "SyntheticProbe.swift")
    #expect(hits.map(\.name) == [
      "runModal",
      "runModal",
      "runModal",
      "beginModalSession",
      "runModalSession",
      "endModalSession",
    ])
  }
}
