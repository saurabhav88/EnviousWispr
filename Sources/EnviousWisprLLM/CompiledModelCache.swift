import CoreML
import CryptoKit
import Foundation

/// One owner for "compile an `.mlpackage` on device, once, and keep it".
/// `MLModel.compileModel(at:)` writes a fresh `<name>_<UUID>.mlmodelc` into the
/// process temporary directory on every call and never removes it, so a caller
/// that compiles per load leaks one model-sized folder per load. This cache
/// moves the compile out of the temporary directory under a caller-supplied
/// content key and serves it on every later load.
enum CompiledModelCache {
  /// Load a model that ships in the app. Xcode's CoreML build rule compiles the app-target
  /// `.mlpackage` into a `.mlmodelc` at BUILD time, so the normal path loads that directly (no
  /// on-device compile). Defensive fallback: if only the source `.mlpackage` shipped (SwiftPM
  /// builds and tests), compile it on-device once into `<caches>/EnviousWispr/<model name>/`,
  /// keyed by the package's tree digest. Compiling per load left one ~86 MB
  /// `OutputClassifier_<UUID>.mlmodelc` in the temporary directory each time.
  static func bundledModel(
    compiled: URL, package: URL, configuration: MLModelConfiguration
  ) async throws -> MLModel {
    let fm = FileManager.default
    do {
      if fm.fileExists(atPath: compiled.path) {
        return try MLModel(contentsOf: compiled, configuration: configuration)
      }
      guard fm.fileExists(atPath: package.path) else {
        throw OutputClassifierError.disabled(.missingFile)
      }
      let caches =
        fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
      let name = package.deletingPathExtension().lastPathComponent
      return try await model(
        package: package, key: try treeDigest(of: package),
        cacheDirectory: caches.appendingPathComponent("EnviousWispr/\(name)", isDirectory: true),
        configuration: configuration)
    } catch let error as OutputClassifierError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      throw OutputClassifierError.disabled(.modelLoadFailed)
    }
  }

  /// The content key of a package: every regular file under the folder in a fixed order,
  /// hashing the relative path bytes then the file bytes.
  static func treeDigest(of directory: URL) throws -> String {
    let fm = FileManager.default
    guard
      let enumerator = fm.enumerator(
        at: directory, includingPropertiesForKeys: [.isRegularFileKey])
    else { throw OutputClassifierError.disabled(.missingFile) }
    var files: [(components: [[UInt8]], relative: String, url: URL)] = []
    let base = directory.standardizedFileURL.path
    for case let url as URL in enumerator {
      guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
        continue
      }
      let full = url.standardizedFileURL.path
      guard full.hasPrefix(base + "/") else { continue }
      let relative = String(full.dropFirst(base.count + 1))
      files.append((relative.split(separator: "/").map { Array($0.utf8) }, relative, url))
    }
    files.sort { a, b in
      a.components.lexicographicallyPrecedes(b.components) { $0.lexicographicallyPrecedes($1) }
    }
    var hasher = SHA256()
    for file in files {
      hasher.update(data: Data(file.relative.utf8))
      hasher.update(data: try Data(contentsOf: file.url))
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  /// Load the compiled model from the cache, or compile the package into the
  /// cache first. Compile output lands in a temporary sibling and is moved
  /// into place atomically, so a crash mid-compile leaves no half cache.
  /// Throws the underlying error; callers map it to their own failure type.
  static func model(
    package: URL, key: String, cacheDirectory: URL, configuration: MLModelConfiguration
  ) async throws -> MLModel {
    let fm = FileManager.default
    let cached = cacheDirectory.appendingPathComponent("\(key).mlmodelc", isDirectory: true)
    if fm.fileExists(atPath: cached.path) {
      if let model = try? MLModel(contentsOf: cached, configuration: configuration) {
        pruneSuperseded(in: cacheDirectory, keeping: cached)
        return model
      }
      try? fm.removeItem(at: cached)
    }
    try fm.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    let compiled = try await MLModel.compileModel(at: package)
    let staging = cacheDirectory.appendingPathComponent(
      "\(key).\(UUID().uuidString).tmp", isDirectory: true)
    do {
      try fm.moveItem(at: compiled, to: staging)
    } catch {
      try? fm.removeItem(at: compiled)
      throw error
    }
    do {
      try fm.moveItem(at: staging, to: cached)
    } catch {
      // A concurrent load won the race; theirs is byte-equivalent.
      try? fm.removeItem(at: staging)
      guard fm.fileExists(atPath: cached.path) else { throw error }
    }
    let model = try MLModel(contentsOf: cached, configuration: configuration)
    pruneSuperseded(in: cacheDirectory, keeping: cached)
    return model
  }

  /// A new revision compiles beside the previous one; the superseded siblings
  /// are pruned once the new compile has LOADED (cloud review P2). A prune
  /// failure is logged by absence only: the next load tries again.
  private static func pruneSuperseded(in cacheDirectory: URL, keeping current: URL) {
    let fm = FileManager.default
    guard let entries = try? fm.contentsOfDirectory(atPath: cacheDirectory.path) else { return }
    for name in entries where name.hasSuffix(".mlmodelc") && name != current.lastPathComponent {
      try? fm.removeItem(at: cacheDirectory.appendingPathComponent(name, isDirectory: true))
    }
  }
}
