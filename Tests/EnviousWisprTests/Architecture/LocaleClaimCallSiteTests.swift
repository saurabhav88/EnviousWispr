import Foundation
import SwiftParser
import SwiftSyntax
import Testing
import os

/// Drift guard (#5167 G1): every call or reference that can take an Apple language claim sits in one of four
/// written places. `LocaleClaims` reserves only for a keep download it admitted and for the launch
/// re-take of a kept language; Apple's installation request (which can reserve on its own) runs
/// only inside the catalogue's `install:` closure, which `LocaleClaims.confirmTransfer` gates; the
/// one direct `AssetInventory.reserve` is the live adapter behind `inventory.reserve`. When this
/// fails, someone added a claim path the sweep does not know about, which is how #5167 leaked
/// places ("no room" while the list showed "2 of 4").
///
/// Two paths are closed by the compiler instead: the catalogue's raw installer closure and the
/// live adapter `LocaleInventory.live` are `fileprivate`, so no code elsewhere can call
/// `Dependencies.live(...).install` or hold the live adapter (this guard follows no values).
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

  /// Whether a normalized name chain can take a claim: any `assetInstallationRequest`, and any
  /// `reserve` reached through an inventory (`inventory`, `AssetInventory`, `LocaleInventory.live`,
  /// so the live adapter cannot be called around `LocaleClaims`). Other `reserve`s (credential
  /// turns, status item placement) have no inventory in their chain.
  static func isWatched(_ callee: String) -> Bool {
    let parts = callee.split(separator: ".").map(String.init)
    guard let last = parts.last else { return false }
    if last == "assetInstallationRequest" { return true }
    guard last == "reserve" else { return false }
    return parts.dropLast().contains { $0.lowercased().hasSuffix("inventory") }
  }

  /// The callee read from syntax nodes, not printed text, for a member access whose member could
  /// take a claim. The receiver is read as ALL its identifier tokens, whatever wraps them
  /// (parentheses, `?`/`!`, `.self`, `try`/`await`, generic arguments, nested calls), so no receiver
  /// spelling hides an inventory; keywords such as `self` are not identifiers, and a leading
  /// `Speech` module qualifier is dropped. Canonical names (`identifier?.name`) strip backticks;
  /// trivia (comments, line breaks) is never read. Nil for any other member.
  static func normalizedCallee(_ node: MemberAccessExprSyntax) -> String? {
    let member = node.declName.baseName.identifier?.name ?? node.declName.baseName.text
    guard member == "reserve" || member == "assetInstallationRequest" else { return nil }
    var names: [String] =
      node.base?.tokens(viewMode: .sourceAccurate).compactMap { token in
        guard case .identifier = token.tokenKind else { return nil }
        return token.identifier?.name ?? token.text
      } ?? []
    while names.first == "Speech", names.count > 1 { names.removeFirst() }
    names.append(member)
    return names.joined(separator: ".")
  }

  /// The approved places, as `file|context|callee`, one entry per call. The exact set, so a second
  /// call in an approved place fails as surely as a call somewhere new.
  static let approved: [String] = [
    "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift|ApplePackCatalog.Dependencies.live.install:|AssetInventory.assetInstallationRequest",
    // The inventory's own initializer stores the closure (`self.reserve = reserve`); it takes no claim.
    "Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift|LocaleInventory.init|reserve",
    "Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift|LocaleClaims.beginKeepDownload|inventory.reserve",
    "Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift|LocaleClaims.retakeMissingKeptLocked|inventory.reserve",
    "Sources/EnviousWisprLivePreview/Engines/LocaleInventoryLive.swift|LocaleInventory.live.reserve:|AssetInventory.reserve",
  ]

  /// Every claim call in `tree`, with its enclosing declarations and labeled closures. An
  /// unlabeled closure (a `Task {}`, a trailing closure) adds `{closure}`, so a call moved into one
  /// no longer matches its approved place.
  ///
  /// In a file that names the `LocaleInventory` type or Apple's `AssetInventory` (the claim owner,
  /// the adapter and the catalogue files), EVERY `reserve` reference counts whatever its receiver
  /// is called, so copying the inventory into a local (`let table = inventory; table.reserve(locale)`
  /// or `let assets = AssetInventory.self; assets.reserve(locale:)`) cannot hide a claim. Elsewhere
  /// only an inventory chain counts, because other features have their own unrelated `reserve` calls.
  static func sites(in tree: SourceFileSyntax) -> [Site] { scan(tree).sites }

  /// One walk of `tree` for both rules: the claim calls (`sites`) and the `AssetInventory` names
  /// (`appleNames`).
  static func scan(_ tree: SourceFileSyntax) -> (sites: [Site], appleNames: [Site]) {
    let converter = SourceLocationConverter(fileName: "", tree: tree)
    let visitor = CallVisitor(converter: converter)
    visitor.walk(tree)
    let sites = visitor.candidates.filter { candidate in
      isWatched(candidate.callee)
        || ((visitor.namesInventoryType || !visitor.appleNames.isEmpty)
          && candidate.callee.split(separator: ".").last == "reserve")
    }
    return (sites, visitor.appleNames)
  }

  /// Every token that names Apple's claim API (`AssetInventory`), with its context. Any use, alias
  /// (`typealias Assets = AssetInventory`) or call has to write that name somewhere, so this rule
  /// does not depend on how a receiver is spelled later.
  static func appleNames(in tree: SourceFileSyntax) -> [Site] { scan(tree).appleNames }

  /// Where `AssetInventory` may be named: the live adapter file, and the catalogue's `install:`
  /// closure (Apple's installation request).
  static func appleNameAllowed(file: String, context: String) -> Bool {
    if file == "Sources/EnviousWisprLivePreview/Engines/LocaleInventoryLive.swift" { return true }
    return file == "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift"
      && context == "ApplePackCatalog.Dependencies.live.install:"
  }

  private final class CallVisitor: SyntaxVisitor {
    let converter: SourceLocationConverter
    var candidates: [Site] = []
    var appleNames: [Site] = []
    var namesInventoryType = false

    override func visit(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
      if case .identifier = token.tokenKind, (token.identifier?.name ?? token.text) == "LocaleInventory" {
        namesInventoryType = true
      }
      if case .identifier = token.tokenKind, (token.identifier?.name ?? token.text) == "AssetInventory" {
        appleNames.append(
          Site(
            callee: "AssetInventory", context: Self.context(of: Syntax(token)),
            line: token.startLocation(converter: converter).line))
      }
      return .visitChildren
    }

    init(converter: SourceLocationConverter) {
      self.converter = converter
      super.init(viewMode: .sourceAccurate)
    }

    /// Every REFERENCE, not only calls: a call's callee is itself a member access, and a bare
    /// reference (`let take = AssetInventory.reserve(locale:)`) would let code elsewhere take a
    /// claim through an alias. Inner links of a chain (`self.inventory`) never match.
    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
      if let callee = LocaleClaimCallSiteTests.normalizedCallee(node) {
        candidates.append(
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
          parts.append(function.name.identifier?.name ?? function.name.text)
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
    // Any directory the walk cannot read fails the test: a skipped subtree could hold a new call.
    let errors = OSAllocatedUnfairLock<[String]>(initialState: [])
    guard
      let walker = FileManager.default.enumerator(
        at: sources, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles],
        errorHandler: { url, error in
          errors.withLock { $0.append("\(url.path): \(error)") }
          return true
        })
    else {
      Issue.record("could not list \(sources.path)")
      return
    }
    var scanned: Set<String> = []
    var found: [(file: String, site: Site)] = []
    var misplacedNames: [String] = []
    for case let url as URL in walker where url.pathExtension == "swift" {
      let relative = String(url.path.dropFirst(root.path.count + 1))
      scanned.insert(relative)
      let snapshot = try CachedSwiftParser.snapshot(at: url)
      let fileScan = Self.scan(snapshot.tree)
      for site in fileScan.sites { found.append((relative, site)) }
      for name in fileScan.appleNames
      where !Self.appleNameAllowed(file: relative, context: name.context) {
        misplacedNames.append("\(relative):\(name.line) \(name.context)")
      }
    }
    #expect(
      misplacedNames.isEmpty,
      "AssetInventory named outside the live adapter and the catalogue's install closure:\n\(misplacedNames.joined(separator: "\n"))"
    )

    #expect(errors.withLock { $0 }.isEmpty, "the walk skipped what it could not read: \(errors.withLock { $0 })")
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

  @Test("Naming AssetInventory anywhere else fails, including through a type alias")
  func appleNameOutsideItsPlacesFails() {
    let file = "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift"
    let tree = CachedSwiftParser.parse(
      source: """
        typealias Assets = Speech.`AssetInventory`
        actor ApplePreviewRecognizer {
          // AssetInventory in a comment is fine
          func prepare() async throws {
            let note = "AssetInventory"
            _ = try await Assets.reserve(locale: locale)
          }
        }
        """)
    let names = Self.appleNames(in: tree)
    #expect(names.count == 1, "only the alias names it: \(names)")
    #expect(names.allSatisfy { !Self.appleNameAllowed(file: file, context: $0.context) })
    let approved = CachedSwiftParser.parse(
      source: """
        package actor ApplePackCatalog {
          package struct Dependencies {
            package static func live() -> Self {
              .init(install: { _ in _ = try await AssetInventory.assetInstallationRequest(supporting: []) })
            }
          }
        }
        """)
    #expect(
      Self.appleNames(in: approved).allSatisfy {
        Self.appleNameAllowed(file: "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift", context: $0.context)
      })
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

  @Test("A copy of the inventory under another name still counts in the claim owner's file")
  func inventoryAliasIsCaught() {
    let owner = CachedSwiftParser.parse(
      source: """
        package actor LocaleClaims {
          private let inventory: LocaleInventory
          func warmUp() async throws {
            let table = inventory
            _ = try await table.reserve(locale)
          }
        }
        """)
    let sites = Self.sites(in: owner)
    #expect(sites.map(\.context) == ["LocaleClaims.warmUp"], "\(sites)")
    let result = Self.compare(sites.map { ("Sources/EnviousWisprLivePreview/Engines/LocaleClaims.swift", $0) })
    #expect(result.unexpected.count == 1)
    // A file that never names the inventory type keeps its own unrelated `reserve` calls.
    let other = CachedSwiftParser.parse(
      source: """
        struct CredentialWriter {
          func write() { let turn = access.reserve(); print(turn) }
        }
        """)
    #expect(Self.sites(in: other).isEmpty)
    // The catalogue names Apple's type, so an alias of it inside the approved installer closure
    // counts as a second claim call there.
    let catalogue = CachedSwiftParser.parse(
      source: """
        extension ApplePackCatalog.Dependencies {
          static func live() -> Self {
            Self(install: { locale in
              let assets = AssetInventory.self
              _ = try await assets.reserve(locale: locale)
              _ = try await AssetInventory.assetInstallationRequest(supporting: [])
            })
          }
        }
        """)
    let catalogueSites = Self.sites(in: catalogue)
    #expect(catalogueSites.map(\.callee).contains("assets.reserve"), "\(catalogueSites)")
    let catalogueResult = Self.compare(
      catalogueSites.map { ("Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift", $0) })
    #expect(catalogueResult.unexpected.count == 1, "\(catalogueResult)")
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
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func prepare() async throws {
            _ = try await Speech.AssetInventory.reserve(locale: locale)
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func openSession() async throws {
            _ = try await AssetInventory /* claim */
              .reserve(locale: locale)
            _ = try await self.inventory.reserve(locale)
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func prepare() async throws {
            _ = try await `AssetInventory`.`reserve`(locale: locale)
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func prepare() async throws {
            _ = try await (AssetInventory).reserve(locale: locale)
            _ = try await AssetInventory.self.reserve(locale: locale)
            _ = try await claims?.inventory!.reserve(locale)
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func prepare() async throws {
            _ = try await LocaleInventory.live.reserve(locale)
          }
        }
        """
      ),
      (
        "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift",
        """
        actor ApplePreviewRecognizer {
          func prepare() async throws {
            let take = AssetInventory.reserve(locale:)
            _ = try await take(locale)
          }
        }
        """
      ),
    ])
  func misplacedCallsFail(file: String, source: String) {
    let sites = Self.sites(in: CachedSwiftParser.parse(source: source))
    let plain = source.replacingOccurrences(of: "`", with: "")
    let calls = plain.components(separatedBy: ".reserve(").count - 1
      + plain.components(separatedBy: ".assetInstallationRequest(").count - 1
    #expect(sites.count == calls, "the detector must see every call: \(sites)")
    #expect(Self.compare(sites.map { (file, $0) }).unexpected.count == calls)
  }
}
