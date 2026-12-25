import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// Deletes what the retired on-device dictionary models left on disk (#5673 plan §3.9).
/// Best effort: a failure is logged and tried again at the next launch.
struct RetiredModelCleanup: Sendable {
  struct Model: Sendable {
    /// Folder name in `Models/`.
    let folder: String
    /// Name prefix of its admission markers and staging entries in `ModelDelivery/`.
    let prefix: String
    /// Folder name in the app's caches folder, if the model had one.
    let cacheFolder: String?
  }

  /// Literal names on purpose: they must outlive the code of the retired model.
  static let retired = [
    Model(folder: "edit-judge", prefix: "edit_judge-", cacheFolder: "EditJudge"),
    Model(folder: "word-check", prefix: "word_check-", cacheFolder: nil),
    Model(folder: "eg-1-checker", prefix: "eg_one_checker-", cacheFolder: nil),
    Model(folder: "eg-1-mini-checker", prefix: "eg_one_mini_checker-", cacheFolder: nil),
    Model(folder: "eg-1-micro-checker", prefix: "eg_one_micro_checker-", cacheFolder: nil),
    Model(folder: "s1-mini-checker", prefix: "s1_mini_checker-", cacheFolder: nil),
  ]

  static let overrideVariable = "EW_RETIRE_OLD_DICTIONARY_MODELS"

  /// The development app shares the data folder with the released app. Deleting from it would
  /// take away a model the released app still uses, which that app would then download again.
  static func shouldRun(bundleIdentifier: String?, environment: [String: String]) -> Bool {
    switch bundleIdentifier {
    case AppBundleIdentity.production: true
    case AppBundleIdentity.development: environment[overrideVariable] == "1"
    default: false
    }
  }

  /// Every `EnviousWispr` folder that can hold a retired model; none when no location may be
  /// written to. The app can keep its data in the home folder (`StorageRoot`), but it always
  /// installed the word checks of EG-1 and S1-mini in the standard folder.
  var dataDirectories: Set<URL> =
    StorageRoot.live.isUnavailable
    ? [] : [StorageRoot.live.dataDirectory, StorageRoot.standardDirectory]
  /// The system `<Caches>` folder.
  var cachesDirectory: URL? =
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
  var bundleIdentifier = Bundle.main.bundleIdentifier
  var environment = ProcessInfo.processInfo.environment
  var removeItem: @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) }
  var log: @Sendable (String) async -> Void = {
    await AppLogger.shared.log($0, level: .info, category: "Delivery")
  }

  @concurrent func runAtLaunch() async {
    guard Self.shouldRun(bundleIdentifier: bundleIdentifier, environment: environment) else {
      return
    }
    for model in Self.retired {
      for url in await leftovers(of: model) {
        do {
          try removeItem(url)
        } catch {
          await log("Retired model cleanup: could not delete \(url.lastPathComponent)")
        }
      }
    }
  }

  /// In deletion order, so a stop in the middle leaves only files that nothing reads.
  private func leftovers(of model: Model) async -> [URL] {
    var found: [URL] = []
    for data in dataDirectories {
      if let metadata = Self.realFolder(in: data, "ModelDelivery") {
        found += await entries(of: metadata) {
          $0.lastPathComponent.hasPrefix(model.prefix)
            && $0.lastPathComponent.hasSuffix(".admission.json") && Self.type($0) == .typeRegular
        }
      }
      if let staging = Self.realFolder(in: data, "ModelDelivery", "staging") {
        found += await entries(of: staging) {
          $0.lastPathComponent.hasPrefix(model.prefix) && Self.type($0) != .typeSymbolicLink
        }
      }
      if let folder = Self.realFolder(in: data, "Models", model.folder) { found.append(folder) }
    }
    if let caches = cachesDirectory, let name = model.cacheFolder,
      let folder = Self.realFolder(in: caches, AppConstants.appSupportDir, name)
    {
      found.append(folder)
    }
    return found
  }

  private func entries(of folder: URL, where matches: (URL) -> Bool) async -> [URL] {
    do {
      return try FileManager.default.contentsOfDirectory(atPath: folder.path)
        .map { folder.appendingPathComponent($0) }.filter(matches)
    } catch {
      await log("Retired model cleanup: could not list \(folder.lastPathComponent)")
      return []
    }
  }

  /// The type of the item itself: a symbolic link is reported as a link, never as its target.
  private static func type(_ url: URL) -> FileAttributeType? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
  }

  /// `base/names...`, only when every step below `base` is a real folder, not a link to one.
  private static func realFolder(in base: URL, _ names: String...) -> URL? {
    var url = base
    for name in names {
      url.appendPathComponent(name)
      guard type(url) == .typeDirectory else { return nil }
    }
    return url
  }
}
