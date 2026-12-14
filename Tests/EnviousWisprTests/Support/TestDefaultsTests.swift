import Darwin
import Foundation
import Testing
import EnviousWisprAppKitTestSupport

/// Binds `TestDefaults` (#2998): a test suite's plist is written into this process's temporary
/// folder, never into the real `~/Library/Preferences`, and no test file mints a named suite any
/// other way.
@Suite("TestDefaults: test suites leave no plist behind (#2998)", .tags(.driftGuard, .localParallel))
struct TestDefaultsTests {
  /// The REAL preferences folder, from the account record: `homeDirectoryForCurrentUser` follows
  /// the runner's redirected home, which `cfprefsd` ignores (#2998).
  private static var realPreferences: URL {
    URL(fileURLWithPath: String(cString: getpwuid(getuid())!.pointee.pw_dir))
      .appendingPathComponent("Library/Preferences", isDirectory: true)
  }

  @Test("a suite's plist lands in the temporary folder and never in the real Preferences folder")
  func plistStaysInTemporaryFolder() throws {
    let name = "ew-2998-lands-\(UUID().uuidString)"
    let defaults = try #require(TestDefaults.suite(name))
    defaults.set(1, forKey: "k")
    #expect(defaults.synchronize())

    let temporary = TestDefaults.suitesDirectory.appendingPathComponent(name + ".plist")
    #expect(FileManager.default.fileExists(atPath: temporary.path), "positive control: \(temporary.path)")
    #expect(temporary.path.hasPrefix(TestTemporaryDirectory.url.path), "removed with the test's temp root")
    let real = Self.realPreferences.appendingPathComponent(name + ".plist")
    #expect(FileManager.default.fileExists(atPath: real.path) == false, "leaked: \(real.path)")
  }

  @Test("resetting a suite by the name the test chose clears its values")
  func resetByChosenNameClears() throws {
    let name = "ew-2998-reset-\(UUID().uuidString)"
    let defaults = try #require(TestDefaults.suite(name))
    defaults.set(1, forKey: "k")
    defaults.removePersistentDomain(forName: name)
    #expect(defaults.object(forKey: "k") == nil)
    defaults.set(2, forKey: "k")
    let reopened = try #require(TestDefaults.suite(name))
    #expect(reopened.integer(forKey: "k") == 2, "the same name opens the same suite")
    reopened.removePersistentDomain(forName: name)
    #expect(defaults.object(forKey: "k") == nil, "the reset reached the shared domain")
  }

  @Test(
    "names that are not a plain test file name are refused, ordinary test names are not",
    arguments: [
      ("com.apple.finder", false), ("com.apple.", false), ("NSGlobalDomain", false),
      ("com.enviouswispr.app", false), ("com.enviouswispr.app.dev", false), (".GlobalPreferences", false),
      ("../victim", false), ("a/b", false), ("a..b", false), ("", false), ("has space", false),
      ("ew-2998-classification-only", true), ("com.enviouswispr.tests.2123.absent.x", true),
      ("SM-2064-stuck-1", true), ("ew.settingsDefaultsTest.1", true),
    ])
  func unsafeNamesAreRefused(name: String, safe: Bool) {
    #expect(TestDefaults.isSafeSuiteName(name) == safe, "\(name)")
    if !safe { #expect(TestDefaults.suite(name) == nil, "an unsafe name must not make a suite") }
  }

  /// True when `source` calls a raw suite initializer (`UserDefaults` or the helper's
  /// `TestSuiteDefaults`) outside a comment line. Built in pieces so
  /// this file does not match its own pattern.
  private static func callsRawSuiteInitializer(_ source: String) -> Bool {
    let pattern = #"(User|TestSuite)Defaults(\.init)?\s*\(\s*"# + "suiteName\\s*:"
    let code = source.split(separator: "\n", omittingEmptySubsequences: false)
      .filter { !$0.drop(while: { $0 == " " || $0 == "\t" }).hasPrefix("//") }
      .joined(separator: "\n")
    return code.range(of: pattern, options: .regularExpression) != nil
  }

  // Typed and split out of the attribute: Xcode 27's type checker times out on the inline
  // array of concatenated-string tuples inside `@Test(arguments:)` (#3344).
  static let detectorCases: [(String, Bool)] = [
    ("let d = UserDefaults(" + "suiteName: \"x\")!", true),
    ("let d = UserDefaults.init(" + "suiteName: \"x\")!", true),
    ("let d = UserDefaults(\n      " + "suiteName: \"x\")!", true),
    ("/// uses UserDefaults(" + "suiteName: \"x\") in prose", false),
    ("  // UserDefaults(" + "suiteName: \"x\")", false),
    ("let d = UserDefaults (" + "suiteName : \"x\")!", true),
    ("\t// UserDefaults(" + "suiteName: \"x\")", false),
    ("let d = TestDefaults.suite(\"x\")!", false),
    ("let d = TestSuiteDefaults(" + "suiteName: \"x\")!", true),
  ]

  @Test(
    "the raw-initializer detector sees every spelling and ignores comments",
    arguments: detectorCases)
  func detectorControl(source: String, expected: Bool) {
    #expect(Self.callsRawSuiteInitializer(source) == expected, "\(source)")
  }

  @Test("no test file creates a named suite except through TestDefaults")
  func noRawSuiteInitializers() throws {
    // Both sides resolved (#3820): under /tmp, #filePath keeps the link while the enumerator
    // returns /private/tmp, and the prefix arithmetic below then cut the wrong characters.
    let testsRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .resolvingSymlinksInPath()
    // The only two files allowed to hold the raw call, by path (a same-named file elsewhere is not).
    let allowed: Set<String> = [
      "EnviousWisprTests/Support/TestDefaults.swift", "EnviousWisprASRTests/TestDefaults.swift",
    ]
    var holders: Set<String> = []
    var scanned = 0
    let files = try #require(
      FileManager.default.enumerator(at: testsRoot, includingPropertiesForKeys: nil))
    for case let url as URL in files where url.pathExtension == "swift" {
      scanned += 1
      if Self.callsRawSuiteInitializer(try String(contentsOf: url, encoding: .utf8)) {
        holders.insert(String(url.resolvingSymlinksInPath().path.dropFirst(testsRoot.path.count + 1)))
      }
    }
    #expect(scanned > 100, "fixture: the scan must see the test sources (saw \(scanned))")
    // Positive control: the two helper copies DO contain it, so a scan that finds nothing is broken.
    #expect(allowed.isSubset(of: holders), "the detector must see both helper copies: \(holders.sorted())")
    holders.subtract(allowed)
    #expect(
      holders.isEmpty,
      "use TestDefaults.suite(_:) so the suite's plist stays out of ~/Library/Preferences: \(holders.sorted())")
  }
}
