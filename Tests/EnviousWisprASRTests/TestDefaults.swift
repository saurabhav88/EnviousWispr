import Darwin
import Foundation

/// The one way a test makes a named `UserDefaults` suite (#2998).
///
/// A suite named with a plain name lives at `~/Library/Preferences/<name>.plist`, and a test cannot
/// get that file to go away: `removePersistentDomain(forName:)` leaves an empty plist, and an unlink
/// at process exit is undone a few seconds later when `cfprefsd` flushes the domain it still caches
/// (measured 2026-12-14, macOS 27.3: 300 of 300 unlinked plists came back). With a fresh UUID per
/// test that left 608,000 files on the founder's Mac. `homeDirectoryForCurrentUser` does not help
/// either: `scripts/xcode-test.sh` redirects it (#4952) but `cfprefsd` ignores the redirect.
///
/// So every suite is opened by an ABSOLUTE PATH inside this process's own temporary folder, which
/// `cfprefsd` honours: the plist is written there, never into `~/Library/Preferences`, and the folder
/// goes away with `TestTemporaryDirectory` at exit (or the next process's dead-pid sweep after a
/// crash). A late `cfprefsd` write into a removed folder does not recreate it (measured, same day).
///
/// `TestDefaultsTests` (main test target) fails if a test file calls the raw initializer instead.
/// This is the ASR test target's copy of `Tests/EnviousWisprTests/Support/TestDefaults.swift`; keep
/// the two identical apart from where the folder comes from.
enum TestDefaults {
  /// Same contract as `UserDefaults(suiteName:)`, but the suite lives in this process's temporary
  /// folder. Returns nil for a name that is not a plain file name (see `isSafeSuiteName`).
  static func suite(_ name: String) -> UserDefaults? {
    guard let domain = domainName(for: name) else { return nil }
    return TestSuiteDefaults(suiteName: domain)
  }

  /// The domain `suite(name)` opens. Pass it to a `UserDefaults` subclass that must open the SAME
  /// suite (`super.init(suiteName:)`); nil for an unsafe name.
  static func domainName(for name: String) -> String? {
    guard isSafeSuiteName(name) else { return nil }
    return suitesDirectory.appendingPathComponent(name).path
  }

  /// A plain file name: no path separator, no `..`, and never an Apple domain, the global domain or
  /// one of the app's own bundle IDs (a test must not look like it owns those).
  static func isSafeSuiteName(_ name: String) -> Bool {
    guard !name.isEmpty,
      name.range(of: #"^[A-Za-z0-9_-][A-Za-z0-9._-]*$"#, options: .regularExpression) != nil,
      !name.contains("..")
    else { return false }
    let lowered = name.lowercased()
    let reservedPrefixes = ["com.apple.", "nsglobaldomain"]
    let reservedNames: Set<String> = ["com.enviouswispr.app", "com.enviouswispr.app.dev"]
    return !reservedPrefixes.contains { lowered.hasPrefix($0) } && !reservedNames.contains(lowered)
  }

  /// Where every suite of this process lives. This target does not link
  /// `EnviousWisprAppKitTestSupport`, so it makes its root with the same name
  /// `TestTemporaryDirectory` uses (`<system temp>/EnviousWisprTests-<pid>`): removed here at exit,
  /// and by the main test target's dead-pid sweep if this process dies without running `atexit`.
  static let suitesDirectory: URL = {
    let root = FileManager.default.temporaryDirectory
      .appendingPathComponent("EnviousWisprTests-\(getpid())", isDirectory: true)
    let url = root.appendingPathComponent("defaults", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    rootPathForExit = strdup(root.path)
    atexit {
      guard let path = rootPathForExit else { return }
      try? FileManager.default.removeItem(atPath: String(cString: path))
    }
    return url
  }()

  /// `atexit` takes a C function that cannot capture, so the root's path is parked here once.
  nonisolated(unsafe) private static var rootPathForExit: UnsafeMutablePointer<CChar>?
}

/// The suite `TestDefaults.suite(_:)` returns. Tests and the code under test address a suite's
/// domain by the plain name the test chose (`removePersistentDomain(forName:)`, and
/// `persistentDomain(forName:)` in `AppLanguagePreference`); these send that name to the suite's
/// real domain in the temporary folder, so they still read and clear the suite (and can never reach
/// a real domain of the same name in `~/Library/Preferences`).
/// `@unchecked Sendable` as for `UserDefaults` itself: this subclass adds no stored state.
final class TestSuiteDefaults: UserDefaults, @unchecked Sendable {
  private static func mapped(_ name: String) -> String { TestDefaults.domainName(for: name) ?? name }

  override func removePersistentDomain(forName domainName: String) {
    super.removePersistentDomain(forName: Self.mapped(domainName))
  }

  override func persistentDomain(forName domainName: String) -> [String: Any]? {
    super.persistentDomain(forName: Self.mapped(domainName))
  }

  override func setPersistentDomain(_ domain: [String: Any], forName domainName: String) {
    super.setPersistentDomain(domain, forName: Self.mapped(domainName))
  }
}
