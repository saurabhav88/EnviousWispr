import Foundation
import SwiftParser
import SwiftSyntax
import Testing

/// Drift guard (#5167 G1): every call that can take an Apple language claim sits in one of four
/// written places. `LocaleClaims` reserves only for a keep download it admitted and for the launch
/// re-take of a kept language; Apple's installation request (which can reserve on its own) runs
/// only inside the catalogue's `install:` closure, which `LocaleClaims.confirmTransfer` gates; the
/// one direct `AssetInventory.reserve` is the live adapter behind `inventory.reserve`. When this
/// fails, someone added a claim path the sweep does not know about, which is how #5167 leaked
/// places ("no room" while the list showed "2 of 4").
///
/// Structural evidence only: it reads where calls are written, not what runs at runtime.
@Suite("Locale claim call sites — #5167", .tags(.driftGuard))
struct LocaleClaimCallSiteTests {

  /// One claim-capable call as written: its callee, where it sits, and its line.
  struct Site: Equatable, CustomStringConvertible {
    let callee: String
    let context: String
    let line: Int
    var description: String { "\(context) -> \(callee) (line \(line))" }
  }

  /// Calls that can take a claim. `inventory.reserve` is `LocaleClaims`' injected seam;
  /// `AssetInventory.reserve` and `.assetInstallationRequest` are Apple's.
  static func isClaimCall(_ callee: String) -> Bool {
    let watched: Set<String> = [
      "inventory.reserve", "self.inventory.reserve",
      "AssetInventory.reserve", "AssetInventory.assetInstallationRequest",
    ]
    return watched.contains(callee)
  }

  /// The approved places, as `file|context|callee`, one entry per call. The exact set, so a second
  /// call in an approved place fails as surely as a call somewhere new.
  static let approved: [String] = [
    "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift|ApplePackCatalog.Dependencies.live.install:|AssetInventory.assetInstallationRequest",
    "Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift|LocaleClaims.beginKeepDownload|inventory.reserve",
    "Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift|LocaleClaims.reconcileAtLaunch|inventory.reserve",
    "Sources/EnviousWisprLivePreview/Engines/LocaleInventoryLive.swift|LocaleInventory.live.reserve:|AssetInventory.reserve",
  ]

  /// Every claim call in `tree`, with its enclosing declarations and labeled closures. An
  /// unlabeled closure (a `Task {}`, a trailing closure) adds `{closure}`, so a call moved into one
  /// no longer matches its approved place.
  static func sites(in tree: SourceFileSyntax) -> [Site] {
    let converter = SourceLocationConverter(fileName: "", tree: tree)
    let visitor = CallVisitor(converter: converter)
    visitor.walk(tree)
    return visitor.found
  }

  private final class CallVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    var found: [Site] = []

    init(converter: SourceLocationConverter) {
      self.converter = converter
      super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
      let callee = node.calledExpression.trimmedDescription
      if LocaleClaimCallSiteTests.isClaimCall(callee) {
        found.append(
          Site(
            callee: callee, context: Self.context(of: Syntax(node)),
            line: node.startLocation(converter: converter).line))
      }
      return .visitChildren
    }

    static func context(of node: Syntax) -> String {
      var parts: [String] = []
      var current = node.parent
      while let syntax = current {
        if let closure = syntax.as(ClosureExprSyntax.self) {
          if let labeled = closure.parent?.as(LabeledExprSyntax.self), let label = labeled.label {
            parts.append(label.text + ":")
          } else {
            parts.append("{closure}")
          }
        } else if let function = syntax.as(FunctionDeclSyntax.self) {
          parts.append(function.name.text)
        } else if let initializer = syntax.as(InitializerDeclSyntax.self) {
          parts.append(initializer.initKeyword.text)
        } else if let variable = syntax.as(VariableDeclSyntax.self),
          variable.parent?.is(MemberBlockItemSyntax.self) == true,
          let binding = variable.bindings.first
        {
          // Stored or static members only: a local `let x = try await ...` is not a place.
          parts.append(binding.pattern.trimmedDescription)
        } else if let type = syntax.asProtocol(NamedDeclSyntax.self),
          syntax.is(ActorDeclSyntax.self) || syntax.is(StructDeclSyntax.self)
            || syntax.is(ClassDeclSyntax.self) || syntax.is(EnumDeclSyntax.self)
        {
          parts.append(type.name.text)
        } else if let extensionDecl = syntax.as(ExtensionDeclSyntax.self) {
          parts.append(extensionDecl.extendedType.trimmedDescription)
        }
        current = syntax.parent
      }
      return parts.reversed().joined(separator: ".")
    }
  }

  /// `file|context|callee` keys for `sites` that are not approved, plus the approved keys that
  /// never appeared, both as readable lines.
  static func compare(_ found: [(file: String, site: Site)]) -> (
    unexpected: [String], missing: [String]
  ) {
    var remaining = approved
    var unexpected: [String] = []
    for (file, site) in found.sorted(by: { ($0.file, $0.site.line) < ($1.file, $1.site.line) }) {
      let key = "\(file)|\(site.context)|\(site.callee)"
      if let index = remaining.firstIndex(of: key) {
        remaining.remove(at: index)
      } else {
        unexpected.append("\(file):\(site.line) \(site.context) -> \(site.callee)")
      }
    }
    return (unexpected, remaining)
  }

  // MARK: - The real sources

  @Test("Every claim call in Sources sits in exactly one approved place")
  func claimCallsAreExactlyTheApprovedSet() throws {
    let root = RepoRoot.url
    let sources = root.appending(path: "Sources")
    guard
      let walker = FileManager.default.enumerator(
        at: sources, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    else {
      Issue.record("could not list \(sources.path)")
      return
    }
    var scanned: Set<String> = []
    var found: [(file: String, site: Site)] = []
    for case let url as URL in walker where url.pathExtension == "swift" {
      let relative = String(url.path.dropFirst(root.path.count + 1))
      scanned.insert(relative)
      let snapshot = try CachedSwiftParser.snapshot(at: url)
      for site in Self.sites(in: snapshot.tree) { found.append((relative, site)) }
    }

    // The population: every approved file was read, and the scan is the whole app, not a corner.
    for file in Set(Self.approved.map { String($0.split(separator: "|")[0]) }) {
      #expect(scanned.contains(file), "\(file) was not scanned; the walk or the path is wrong")
    }
    #expect(scanned.count > 500, "only \(scanned.count) Swift files under Sources were scanned")

    let result = Self.compare(found)
    #expect(
      result.unexpected.isEmpty,
      "claim calls outside the approved places (the sweep cannot see them):\n\(result.unexpected.joined(separator: "\n"))"
    )
    #expect(
      result.missing.isEmpty,
      "approved places with no call (moved or renamed; update the list on purpose):\n\(result.missing.joined(separator: "\n"))"
    )
  }

  // MARK: - Fixtures: the detector itself

  @Test("Comments and string text are not calls")
  func proseIsIgnored() {
    let tree = CachedSwiftParser.parse(
      source: """
        actor LocaleClaims {
          // inventory.reserve(locale) used to run here
          /// `AssetInventory.assetInstallationRequest(supporting:)` can reserve on its own.
          func beginKeepDownload() {
            let note = "AssetInventory.reserve(locale: x)"
            print(note)
          }
        }
        """)
    #expect(Self.sites(in: tree).isEmpty)
  }

  @Test("The approved install closure is found and accepted")
  func approvedClosureIsAccepted() throws {
    let tree = CachedSwiftParser.parse(
      source: """
        package actor ApplePackCatalog {
          package struct Dependencies {
            package static func live() -> Self {
              .init(
                supportedTags: { [] },
                install: { tag in
                  _ = try await AssetInventory.assetInstallationRequest(supporting: [])
                })
            }
          }
        }
        """)
    let sites = Self.sites(in: tree)
    #expect(sites.map(\.context) == ["ApplePackCatalog.Dependencies.live.install:"])
    let file = "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift"
    let result = Self.compare(sites.map { (file, $0) })
    #expect(result.unexpected.isEmpty)
  }

  @Test("A call assigned to a local name inside an approved method is still that method's")
  func localNameIsNotAPlace() {
    let tree = CachedSwiftParser.parse(
      source: """
        package actor LocaleClaims {
          func beginKeepDownload() async throws {
            for _ in 0..<2 {
              let newly = try await inventory.reserve(locale)
              print(newly)
            }
          }
        }
        """)
    #expect(Self.sites(in: tree).map(\.context) == ["LocaleClaims.beginKeepDownload"])
  }

  @Test(
    "A claim call in a preview entry point, the wrong closure, or a Task inside an approved method fails",
    arguments: [
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func prepare() async throws {
            _ = try await AssetInventory.assetInstallationRequest(supporting: [])
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift",
        """
        package actor ApplePackCatalog {
          package struct Dependencies {
            package static func live() -> Self {
              .init(
                supportedTags: {
                  _ = try await AssetInventory.assetInstallationRequest(supporting: [])
                  return []
                },
                install: { _ in })
            }
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift",
        """
        package actor LocaleClaims {
          func beginKeepDownload() async throws {
            Task { _ = try await inventory.reserve(locale) }
          }
        }
        """
      ),
    ])
  func misplacedCallsFail(file: String, source: String) {
    let sites = Self.sites(in: CachedSwiftParser.parse(source: source))
    #expect(sites.count == 1, "the detector must see the call")
    #expect(Self.compare(sites.map { (file, $0) }).unexpected.count == 1)
  }
}
