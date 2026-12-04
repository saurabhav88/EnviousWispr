import Foundation
import os

/// Off-main cache for `volumeAvailableCapacityForImportantUsageKey` (#4893).
public final class VolumeSpaceCache: Sendable {
  public static let shared = VolumeSpaceCache()

  private struct Entry: Sendable {
    let bytes: Int64?
    let generation: UInt64
  }
  private struct Waiter: Sendable {
    let generation: UInt64
    let continuation: CheckedContinuation<Int64?, Never>
  }
  private struct State: Sendable {
    var nextGeneration: UInt64 = 0
    var inFlightPaths: Set<String> = []
    var latestRequestedGeneration: [String: UInt64] = [:]
    var entries: [String: Entry] = [:]
    var waiters: [String: [Waiter]] = [:]

    /// Mints a generation for `path`; true when no worker job for it is in flight yet.
    mutating func mint(_ path: String) -> (generation: UInt64, enqueue: Bool) {
      nextGeneration &+= 1
      latestRequestedGeneration[path] = nextGeneration
      return (nextGeneration, inFlightPaths.insert(path).inserted)
    }
  }

  private let readPlain: @Sendable (String) -> Int64?
  private let readImportant: @Sendable (String) -> Int64?
  private let queue = DispatchQueue(label: "com.enviouswispr.volume-space-cache", qos: .utility)
  private let state = OSAllocatedUnfairLock(initialState: State())
  #if DEBUG
    private let publishHook = OSAllocatedUnfairLock<(@Sendable (String, UInt64) -> Void)?>(initialState: nil)
    public func installPublishHookForTesting(_ hook: (@Sendable (String, UInt64) -> Void)?) { publishHook.withLock { $0 = hook } }
    private let waitHook = OSAllocatedUnfairLock<(@Sendable (String, UInt64) -> Void)?>(initialState: nil)
    public func installWaitHookForTesting(_ hook: (@Sendable (String, UInt64) -> Void)?) { waitHook.withLock { $0 = hook } }
  #endif

  public convenience init() {
    self.init(
      readPlain: { Self.resourceValues(at: $0, key: .volumeAvailableCapacityKey)?.volumeAvailableCapacity.map(Int64.init) },
      readImportant: {
        Self.resourceValues(at: Self.nearestExistingFolder($0), key: .volumeAvailableCapacityForImportantUsageKey)?
          .volumeAvailableCapacityForImportantUsage
      })
  }

  public init(readPlain: @escaping @Sendable (String) -> Int64?, readImportant: @escaping @Sendable (String) -> Int64?) {
    self.readPlain = readPlain
    self.readImportant = readImportant
  }

  public func plainBytes(at path: String) -> Int64? { readPlain(path) }

  @discardableResult
  public func requestRefresh(at path: String) -> UInt64 {
    let (gen, shouldEnqueue) = state.withLock { $0.mint(path) }
    if shouldEnqueue { enqueueWorker(for: path) }
    return gen
  }

  /// Requests a fresh important-usage read and suspends until the worker publishes one at least
  /// as new as this request (a nil result included). Never blocks the caller's thread, and has no
  /// timeout: a read that never returns leaves only this caller suspended (#4893).
  public func importantBytesAwaitingRefresh(at path: String) async -> Int64? {
    await withCheckedContinuation { (continuation: CheckedContinuation<Int64?, Never>) in
      // Minting and registering share one critical section, so no publish falls between them.
      let (gen, shouldEnqueue) = state.withLock { s in
        let minted = s.mint(path)
        s.waiters[path, default: []].append(Waiter(generation: minted.generation, continuation: continuation))
        return minted
      }
      #if DEBUG
        waitHook.withLock { $0 }?(path, gen)
      #endif
      if shouldEnqueue { enqueueWorker(for: path) }
    }
  }

  private func enqueueWorker(for path: String) {
    queue.async { [self] in
      guard let snapGen = self.state.withLock({ $0.latestRequestedGeneration[path] }) else {
        _ = self.state.withLock { $0.inFlightPaths.remove(path) }
        return
      }
      let bytes = self.readImportant(path)
      let (requeue, ready) = self.state.withLock { s -> (Bool, [Waiter]) in
        s.entries[path] = Entry(bytes: bytes, generation: snapGen)
        // Waiters minted after this job's snapshot stay for the follow-up job.
        let pending = s.waiters.removeValue(forKey: path) ?? []
        let ready = pending.filter { $0.generation <= snapGen }
        let later = pending.filter { $0.generation > snapGen }
        if !later.isEmpty { s.waiters[path] = later }
        if let latest = s.latestRequestedGeneration[path], latest > snapGen { return (true, ready) }
        s.inFlightPaths.remove(path)
        return (false, ready)
      }
      for waiter in ready { waiter.continuation.resume(returning: bytes) }
      #if DEBUG
        self.publishHook.withLock { $0 }?(path, snapGen)
      #endif
      if requeue { self.enqueueWorker(for: path) }
    }
  }

  public func importantBytes(at path: String, minGeneration: UInt64 = 0) -> Int64? {
    state.withLock { s in
      guard let entry = s.entries[path], entry.generation >= minGeneration else { return nil }
      return entry.bytes
    }
  }

  public func availableBytes(at path: String, neededBytes: Int64, minGeneration: UInt64 = 0) -> Int64? {
    if let plain = readPlain(path), plain >= neededBytes { return plain }
    return importantBytes(at: path, minGeneration: minGeneration)
  }

  /// The folder itself, or its nearest existing ancestor (a meeting store not created yet).
  /// Runs on the worker: `fileExists` can stall like the capacity query itself.
  private static func nearestExistingFolder(_ path: String) -> String {
    var probe = URL(filePath: path, directoryHint: .isDirectory).standardizedFileURL
    while !FileManager.default.fileExists(atPath: probe.path) {
      let parent = probe.deletingLastPathComponent()
      guard parent.path != probe.path else { break }
      probe = parent
    }
    return probe.path
  }

  private static func resourceValues(at path: String, key: URLResourceKey) -> URLResourceValues? {
    var url = URL(filePath: path, directoryHint: .isDirectory)
    url.removeAllCachedResourceValues()
    return try? url.resourceValues(forKeys: [key])
  }
}
