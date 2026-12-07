import EnviousWisprASR
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprModelDelivery
@testable import EnviousWisprPipeline
import EnviousWisprAppKitTestSupport

// MARK: - URLProtocol stub (transport-semantics tests)

/// Scripted responses keyed by URL absoluteString. Each entry consumes once
/// (FIFO per URL) so resume/retry sequences can be scripted.
final class DeliveryStubProtocol: URLProtocol {
  struct Stub {
    let status: Int
    let headers: [String: String]
    let body: Data
    /// Phase 2 (#1405): script a transport-level failure (e.g. a timeout) so
    /// same-source retry can be exercised. When set, the stub fails instead of
    /// responding.
    var error: (any Error)?
    /// Phase 2 (#1371): after sending the response + body, leave the request
    /// in-flight (never finish) so an in-flight-download cancel can be exercised.
    var hangAfterBody: Bool
    /// #5266: a scoped, bounded start/release/stop signal for this request.
    var gate: StubGate?
    /// #5266: send the body in slices of this many bytes, so a test can watch
    /// progress arrive while one file is still downloading. nil sends it whole.
    var sliceSize: Int?

    init(
      status: Int, headers: [String: String], body: Data, error: (any Error)? = nil,
      hangAfterBody: Bool = false, gate: StubGate? = nil, sliceSize: Int? = nil
    ) {
      self.status = status
      self.headers = headers
      self.body = body
      self.error = error
      self.hangAfterBody = hangAfterBody
      self.gate = gate
      self.sliceSize = sliceSize
    }
  }

  nonisolated(unsafe) static var stubs: [String: [Stub]] = [:]
  nonisolated(unsafe) static var seenRangeHeaders: [String] = []
  /// #3546: every request as "METHOD absoluteURL", in arrival order, so a test
  /// can prove which source and which representation (part or whole) was asked for.
  nonisolated(unsafe) static var seenRequests: [String] = []
  static let lock = NSLock()
  /// #3546: path prefixes owned by one test rig. Their stubs survive a
  /// `reset()` from a suite running concurrently, and their requests are
  /// recorded apart from the shared list, so that rig counts only its own.
  nonisolated(unsafe) static var scopedPrefixes: Set<String> = []
  nonisolated(unsafe) static var scopedRequests: [String: [String]] = [:]
  /// #5266: hung requests by URL path, so a test can fail one after its body
  /// bytes were written (a failure sent straight after the body drops them).
  /// A request registers BEFORE its body is sent, so any progress the body
  /// causes can already find it.
  nonisolated(unsafe) static var hung: [String: DeliveryStubProtocol] = [:]

  /// Fails the hung request for `url`. Returns false when no live hung request
  /// was there, so the caller can fail its test instead of waiting.
  @discardableResult
  static func failHung(url: String, with error: any Error) -> Bool {
    lock.lock()
    let request = hung[URL(string: url)!.path]
    lock.unlock()
    guard let request, request.claimTerminal() else { return false }
    request.client?.urlProtocol(request, didFailWithError: error)
    return true
  }

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    stubs = stubs.filter { entry in scopedPrefixes.contains { entry.key.hasPrefix($0) } }
    seenRangeHeaders = []
    seenRequests = []
  }

  static func beginScope(pathPrefix: String) {
    lock.lock()
    defer { lock.unlock() }
    scopedPrefixes.insert(pathPrefix)
    scopedRequests[pathPrefix] = []
  }

  static func requests(in pathPrefix: String) -> [String] {
    lock.lock()
    defer { lock.unlock() }
    return scopedRequests[pathPrefix, default: []]
  }

  static var requests: [String] {
    lock.lock()
    defer { lock.unlock() }
    return seenRequests
  }

  /// Keyed by URL PATH (host-agnostic and immune to encoding drift).
  static func enqueue(url: String, _ stub: Stub) {
    let key = URL(string: url)!.path
    lock.lock()
    stubs[key, default: []].append(stub)
    lock.unlock()
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  /// Guards against a double-completion when `stopLoading()` fires on an
  /// already-completed request (normal finish or scripted failure). Read and
  /// written only through `claimTerminal()`.
  private var didComplete = false
  /// #5266: the gate this request arrived through, told about its stop.
  private var arrivedThrough: StubGate?

  /// The one synchronized terminal claim: true for exactly one caller. It also
  /// removes this request from the hung registry.
  private func claimTerminal() -> Bool {
    Self.lock.lock()
    defer { Self.lock.unlock() }
    guard !didComplete else { return false }
    didComplete = true
    let key = request.url!.path
    if Self.hung[key] === self { Self.hung[key] = nil }
    return true
  }

  override func startLoading() {
    Self.lock.lock()
    let key = request.url!.path
    let recorded = "\(request.httpMethod ?? "GET") \(request.url!.absoluteString)"
    if let scope = Self.scopedPrefixes.first(where: { key.hasPrefix($0) }) {
      Self.scopedRequests[scope, default: []].append(recorded)
    } else {
      if let range = request.value(forHTTPHeaderField: "Range") {
        Self.seenRangeHeaders.append(range)
      }
      Self.seenRequests.append(recorded)
    }
    let stub = Self.stubs[key]?.isEmpty == false ? Self.stubs[key]!.removeFirst() : nil
    Self.lock.unlock()
    guard let stub else {
      if claimTerminal() {
        client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      }
      return
    }
    if let error = stub.error {
      if claimTerminal() { client?.urlProtocol(self, didFailWithError: error) }
      return
    }
    if let gate = stub.gate {
      Self.lock.lock()
      arrivedThrough = gate
      Self.lock.unlock()
      // A parking gate keeps the request here, before its response, until
      // `release` delivers it or a stop ends it.
      if gate.arrive(self, path: key, deliver: { [weak self] in self?.deliver(stub, key: key) }) {
        return
      }
    }
    deliver(stub, key: key)
  }

  /// Sends the stub's response and body, then finishes unless it hangs. A
  /// request that already reached its terminal (stopped while parked) sends
  /// nothing.
  private func deliver(_ stub: Stub, key: String) {
    Self.lock.lock()
    let ended = didComplete
    Self.lock.unlock()
    guard !ended else { return }
    if stub.hangAfterBody {
      Self.lock.lock()
      Self.hung[key] = self
      Self.lock.unlock()
    }
    let response = HTTPURLResponse(
      url: request.url!, statusCode: stub.status, httpVersion: "HTTP/1.1",
      headerFields: stub.headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if let slice = stub.sliceSize, slice > 0 {
      var offset = stub.body.startIndex
      while offset < stub.body.endIndex {
        let end = min(offset + slice, stub.body.endIndex)
        client?.urlProtocol(self, didLoad: stub.body.subdata(in: offset..<end))
        offset = end
      }
    } else if !stub.body.isEmpty {
      client?.urlProtocol(self, didLoad: stub.body)
    }
    if stub.hangAfterBody {
      return  // leave the request in-flight; stopLoading() completes it on cancel
    }

    if claimTerminal() { client?.urlProtocolDidFinishLoading(self) }
  }

  override func stopLoading() {
    // A hung request that is now being cancelled must complete, or the caller's
    // cancel drain barrier waits forever (#1371 test).
    Self.lock.lock()
    let gate = arrivedThrough
    Self.lock.unlock()
    // Only a real stop (not the call that follows a normal finish) counts.
    if claimTerminal() {
      client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
      gate?.stopped(self, path: request.url!.path)
    }
  }
}

/// #5266: a scoped, bounded signal for stubbed requests. Every request that
/// names this gate is recorded as started on arrival and as stopped when the
/// loading system stops it. A parking gate holds the request before its
/// response until `release(path:)`. Waits end after 5 s with `false`, so a
/// missed signal fails the test instead of hanging it.
final class StubGate: @unchecked Sendable {
  struct Snapshot: Sendable {
    let started: [String]
    let stopped: [String]
    let parked: [String]
  }

  let parks: Bool
  private let lock = NSLock()
  private var started: [String] = []
  private var stoppedPaths: [String] = []
  private var parked: [(path: String, deliver: () -> Void)] = []
  private var waiters: [UUID: (condition: @Sendable (Snapshot) -> Bool, resume: CheckedContinuation<Bool, Never>)] = [:]

  init(parks: Bool) {
    self.parks = parks
  }

  /// Records the arrival; returns true when the request is now parked.
  func arrive(_ request: DeliveryStubProtocol, path: String, deliver: @escaping () -> Void)
    -> Bool
  {
    lock.lock()
    started.append(path)
    if parks { parked.append((path, deliver)) }
    let ready = readyLocked()
    lock.unlock()
    ready.forEach { $0.resume(returning: true) }
    return parks
  }

  func stopped(_ request: DeliveryStubProtocol, path: String) {
    lock.lock()
    stoppedPaths.append(path)
    if let index = parked.firstIndex(where: { $0.path == path }) { parked.remove(at: index) }
    let ready = readyLocked()
    lock.unlock()
    ready.forEach { $0.resume(returning: true) }
  }

  /// Delivers the first parked request for `path`; false when none is parked.
  @discardableResult
  func release(path: String) -> Bool {
    lock.lock()
    guard let index = parked.firstIndex(where: { $0.path == path }) else {
      lock.unlock()
      return false
    }
    let entry = parked.remove(at: index)
    lock.unlock()
    entry.deliver()
    return true
  }

  var snapshot: Snapshot {
    lock.lock()
    defer { lock.unlock() }
    return snapshotLocked()
  }

  func wait(until condition: @escaping @Sendable (Snapshot) -> Bool) async -> Bool {
    let id = UUID()
    let timeout = Task {
      try? await Task.sleep(for: .seconds(5))
      self.resolve(id, false)
    }
    defer { timeout.cancel() }
    return await withCheckedContinuation { resume in
      lock.lock()
      if condition(snapshotLocked()) {
        lock.unlock()
        resume.resume(returning: true)
        return
      }
      waiters[id] = (condition, resume)
      lock.unlock()
    }
  }

  private func resolve(_ id: UUID, _ value: Bool) {
    lock.lock()
    let waiter = waiters.removeValue(forKey: id)
    lock.unlock()
    waiter?.resume.resume(returning: value)
  }

  private func snapshotLocked() -> Snapshot {
    Snapshot(started: started, stopped: stoppedPaths, parked: parked.map(\.path))
  }

  private func readyLocked() -> [CheckedContinuation<Bool, Never>] {
    let now = snapshotLocked()
    var ready: [CheckedContinuation<Bool, Never>] = []
    for (id, waiter) in waiters where waiter.condition(now) {
      ready.append(waiter.resume)
      waiters[id] = nil
    }
    return ready
  }
}

/// #5266: holds an async step (the assembly write) until released, and says
/// when it was entered. Waits are bounded like `StubGate`'s.
final class AsyncHold: @unchecked Sendable {
  private let lock = NSLock()
  private var entered = false
  private var released = false
  private var holders: [CheckedContinuation<Void, Never>] = []
  private var enteredWaiters: [CheckedContinuation<Bool, Never>] = []

  func pass() async {
    await withCheckedContinuation { resume in
      lock.lock()
      entered = true
      let waiting = enteredWaiters
      enteredWaiters = []
      if released {
        lock.unlock()
        waiting.forEach { $0.resume(returning: true) }
        resume.resume()
        return
      }
      holders.append(resume)
      lock.unlock()
      waiting.forEach { $0.resume(returning: true) }
    }
  }

  func release() {
    lock.lock()
    released = true
    let waiting = holders
    holders = []
    lock.unlock()
    waiting.forEach { $0.resume() }
  }

  func waitEntered() async -> Bool {
    let timeout = Task {
      try? await Task.sleep(for: .seconds(5))
      let waiting = self.lock.withLock {
        let current = self.enteredWaiters
        self.enteredWaiters = []
        return current
      }
      waiting.forEach { $0.resume(returning: false) }
    }
    defer { timeout.cancel() }
    return await withCheckedContinuation { resume in
      lock.lock()
      if entered {
        lock.unlock()
        resume.resume(returning: true)
        return
      }
      enteredWaiters.append(resume)
      lock.unlock()
    }
  }
}

/// Transport semantics of the generalized delegate + per-file fetch loop:
/// the EG-1-inherited behaviors (200-ignores-Range truncate, 416 discard,
/// non-success stop) plus the Phase 2 length gate. Signal-based — the stub
/// responds immediately; no clock waits (test-timing rule).
@Suite(.serialized, .tags(.productOutcome, .localParallel)) struct ManifestFetchTaskTests {
  private func makeStaging() throws -> URL {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("fetch-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private func withStubs<T>(_ body: () async throws -> T) async rethrows -> T {
    // Installed for the whole test process (never cleared): a concurrent
    // suite's fetch mid-flight must not fall back to real DNS. Only delivery
    // tests construct sessions through this seam.
    DeliveryStubProtocol.reset()
    ChunkAppendDelegate.protocolClassesForTesting = [DeliveryStubProtocol.self]
    return try await body()
  }

  private func task(
    manifest: DeliveryManifest, staging: URL, components: Set<String>? = nil,
    backoffSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in },
    jitter: @escaping @Sendable () -> Double = { 1.0 },
    onFailover: @escaping @Sendable (DeliveryFailureClass, String, String) -> Void = {
      _, _, _ in
    }
  ) -> ManifestFetchTask {
    ManifestFetchTask(
      manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
      componentsToFetch: components ?? Set(manifest.files.map(\.component)),
      verifiedInPlaceBytes: 0, onProgress: { _, _ in }, onSourceFailover: onFailover,
      backoffSleep: backoffSleep, jitterFraction: jitter)
  }

  @Test func happyPathFetchesVerifiesAllFiles() async throws {
    let files = ManifestFixture.smallFiles
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    try await withStubs {
      for f in files {
        DeliveryStubProtocol.enqueue(
          url: "https://mirror.invalid.example/base/\(f.path)",
          .init(
            status: 200, headers: ["Content-Length": String(f.content.count), "ETag": "\"e\""],
            body: f.content))
      }
      let outcome = try await task(manifest: manifest, staging: staging).run()
      #expect(outcome.sourcesUsed == 1)
      #expect(outcome.finalSourceID == "our_copy")
      #expect(outcome.bytesDownloaded == manifest.totalBytes)
      // Verified files must not leave resume sidecars behind — promotion
      // renames staged component dirs wholesale, so a surviving sidecar
      // would pollute the install dir (drill 12 follow-up, 2026-07-06).
      let leftovers = ((try? FileManager.default.subpathsOfDirectory(atPath: staging.path)) ?? [])
        .filter { $0.hasSuffix(".resume.json") }
      #expect(leftovers.isEmpty, "no resume sidecars after verified completion")
    }
  }

  @Test func checkerCancelDuringRetryThenAdmitsOnRetry() async throws {
    let bytes = Data("adapter".utf8)
    let manifest = try LearnedWordCheckerDeliveryTests.tinyChecker(bytes)
    let staging = try makeStaging()
    let install = staging.deletingLastPathComponent().appendingPathComponent(
      "checker-install-\(UUID().uuidString)")
    let metadata = staging.deletingLastPathComponent().appendingPathComponent(
      "checker-metadata-\(UUID().uuidString)")
    try await withStubs {
      let url = manifest.sources[0].baseURL
        .appendingPathComponent(manifest.files[0].path).absoluteString
      DeliveryStubProtocol.enqueue(
        url: url, .init(status: 200, headers: [:], body: Data(), error: URLError(.timedOut)))

      let (signal, announced) = AsyncStream<Void>.makeStream()
      let first = Task {
        try await task(
          manifest: manifest, staging: staging,
          backoffSleep: { _ in
            announced.yield(())
            try await Task.sleep(nanoseconds: .max)  // deadline-fallback: cancellation is the signal
          }
        ).run()
      }
      let reachedBackoff = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
          for await _ in signal { return true }
          return false
        }
        group.addTask {
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounded signal wait
          return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        announced.finish()
        return result
      }
      if !reachedBackoff {
        first.cancel()
        _ = try? await first.value
        Issue.record("checker never reached retry backoff")
        return
      }
      first.cancel()
      do {
        _ = try await first.value
        Issue.record("cancelled checker fetch unexpectedly completed")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cancelled)
      } catch is CancellationError {
        // Task cancellation is also a valid unwind from the injected sleep.
      }

      DeliveryStubProtocol.enqueue(
        url: url,
        .init(status: 200, headers: ["Content-Length": String(bytes.count)], body: bytes))
      let outcome = try await task(manifest: manifest, staging: staging).run()
      #expect(outcome.bytesDownloaded == Int64(bytes.count))
      let gate = CacheAdmission(
        manifest: manifest, installDirectory: install, metadataDirectory: metadata)
      let component = try #require(manifest.files.first?.component)
      try gate.promoteAndAdmit(
        stagedComponents: [component], stagingDirectory: staging, untouchedComponents: [])
      #expect(gate.isAdmitted())
    }
  }

  @Test func perFileFailoverToBackupIsSticky() async throws {
    let files = ManifestFixture.smallFiles
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    try await withStubs {
      // Mirror 404s the FIRST file; backup serves everything. After the
      // failover, remaining files go straight to backup (sticky).
      DeliveryStubProtocol.enqueue(
        url: "https://mirror.invalid.example/base/\(files[0].path)",
        .init(status: 404, headers: [:], body: Data()))
      for f in files {
        DeliveryStubProtocol.enqueue(
          url: "https://upstream.invalid.example/base/\(f.path)",
          .init(
            status: 200, headers: ["Content-Length": String(f.content.count)], body: f.content))
      }
      /// Records the whole failover, not just its reason (#2135). The source
      /// transition is the diagnostic — "a failover happened" cannot say which
      /// mirror fell over — and a value no test reads is a value that can be
      /// wrong without anything noticing.
      final class FailoverLog: @unchecked Sendable {
        struct Entry: Equatable {
          let reason: DeliveryFailureClass
          let from: String
          let to: String
        }
        private let lock = NSLock()
        private var entries: [Entry] = []
        func record(_ reason: DeliveryFailureClass, _ from: String, _ to: String) {
          lock.withLock { entries.append(Entry(reason: reason, from: from, to: to)) }
        }
        var all: [Entry] { lock.withLock { entries } }
        var reasons: [DeliveryFailureClass] { all.map(\.reason) }
      }
      let failovers = FailoverLog()
      let fetchTask = ManifestFetchTask(
        manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
        componentsToFetch: Set(manifest.files.map(\.component)), verifiedInPlaceBytes: 0,
        onProgress: { _, _ in },
        onSourceFailover: { failovers.record($0, $1, $2) })
      let outcome = try await fetchTask.run()
      #expect(outcome.sourcesUsed == 2)
      #expect(outcome.finalSourceID == "backup")
      #expect(failovers.reasons == [.source4xx])
      #expect(
        failovers.all == [
          FailoverLog.Entry(reason: .source4xx, from: "our_copy", to: "backup")
        ],
        "the failover must name the mirror it left and the one it moved to")
    }
  }

  @Test func hashMismatchFailsOverThenTerminalWhenBothBad() async throws {
    let files = [ManifestFixture.smallFiles[2]]
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    await withStubs {
      let wrong = Data("WRONG!!".utf8)  // same length as vocab content, wrong bytes
      for host in ["mirror", "upstream"] {
        DeliveryStubProtocol.enqueue(
          url: "https://\(host).invalid.example/base/vocab.json",
          .init(status: 200, headers: ["Content-Length": String(wrong.count)], body: wrong))
      }
      do {
        _ = try await task(manifest: manifest, staging: staging).run()
        Issue.record("expected integrity failure")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .integrityMismatch)
        // Never admitted, and the corrupt bytes never left staging.
      } catch {
        Issue.record("unexpected error type: \(error)")
      }
    }
  }

  @Test func aWholeFileBodyOfTheWrongSizeWithoutContentLengthFailsAtTheSizeGate() async throws {
    // #5266: no Content-Length, so the response's length gate cannot see the
    // extra byte; the staged size check refuses it before the hash.
    let files = [ManifestFixture.smallFiles[2]]
    let (manifest, mirror, upstream) = try Self.scopedTwoSourceManifest(files: files)
    let staging = try makeStaging()
    await withStubs {
      let long = files[0].content + Data("X".utf8)
      for base in [mirror, upstream] {
        DeliveryStubProtocol.enqueue(
          url: base + "vocab.json", .init(status: 200, headers: ["ETag": "\"v\""], body: long))
      }
      do {
        _ = try await task(manifest: manifest, staging: staging).run()
        Issue.record("expected a size failure")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .integrityMismatch)
        #expect(failure.detail == "size:vocab.json", "refused at the size gate, not the SHA")
      } catch {
        Issue.record("unexpected error type: \(error)")
      }
      let staged = staging.appendingPathComponent("vocab.json")
      #expect(!FileManager.default.fileExists(atPath: staged.path))
      #expect(!FileManager.default.fileExists(atPath: staged.path + ".resume.json"))
    }
  }

  @Test func anOversizedBodyBeforeFailoverNeverPushesProgressPastTheTotal() async throws {
    // #5266: the mirror sends 17 MiB without Content-Length for a 1 MiB file, so
    // the writer reports 16 MiB before the size gate refuses it; the backup then
    // serves the right bytes. Progress is bounded per file, so the bar (which
    // only rises) never shows more than the model's total.
    let content = Data(repeating: 7, count: 1 << 20)
    let (manifest, mirror, upstream) = try Self.scopedTwoSourceManifest(
      files: [("big.bin", content, "big.bin")])
    let staging = try makeStaging()
    let progress = ProgressLog()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: mirror + "big.bin",
        .init(status: 200, headers: [:], body: Data(repeating: 7, count: 17 << 20)))
      DeliveryStubProtocol.enqueue(
        url: upstream + "big.bin",
        .init(
          status: 200, headers: ["Content-Length": String(content.count)], body: content))
      let fetch = ManifestFetchTask(
        manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
        componentsToFetch: ["big.bin"], verifiedInPlaceBytes: 0,
        onProgress: { written, _ in progress.append(written) },
        onSourceFailover: { _, _, _ in }, backoffSleep: { _ in }, jitterFraction: { 1.0 })
      let outcome = try await fetch.run()
      #expect(outcome.finalSourceID == "backup")
      #expect(!progress.all.isEmpty)
      #expect(
        progress.all.allSatisfy { $0 <= manifest.totalBytes },
        "progress went past the total: \(progress.all.max() ?? 0) > \(manifest.totalBytes)")
    }
  }

  @Test func aWrongSizeBodyNeverNamesTheEdgeLocation() async throws {
    // #5266: the mirror's body has no Content-Length and one extra byte, so it
    // ends without a transport error and the size gate refuses it; the backup
    // then serves the right bytes. Only the backup's edge may be reported.
    let content = Data(repeating: 5, count: 4096)
    let (manifest, mirror, upstream) = try Self.scopedTwoSourceManifest(
      files: [("big.bin", content, "big.bin")])
    let staging = try makeStaging()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: mirror + "big.bin",
        .init(
          status: 200, headers: ["CF-Ray": "8a1b2c3d4e5f6a7b-LHR"],
          body: content + Data("X".utf8)))
      DeliveryStubProtocol.enqueue(
        url: upstream + "big.bin",
        .init(
          status: 200,
          headers: ["Content-Length": String(content.count), "CF-Ray": "9f8e7d6c5b4a3f2e-SIN"],
          body: content))
      let fetch = ManifestFetchTask(
        manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
        componentsToFetch: ["big.bin"], verifiedInPlaceBytes: 0,
        onProgress: { _, _ in },
        onSourceFailover: { _, _, _ in }, backoffSleep: { _ in }, jitterFraction: { 1.0 })
      let outcome = try await fetch.run()
      #expect(outcome.finalSourceID == "backup")
      #expect(outcome.transfer.edgeColo == "SIN", "the refused mirror response named the edge")
    }
  }

  @Test func bytesWrittenByAFailedRequestCountInTheTransferSummary() async throws {
    // #5266: the first GET writes 16 MiB of a 17 MiB file (one progress report
    // at the writer's 16 MiB dial), then its connection drops; the retry
    // resumes the last 1 MiB. The writer accepted 17 MiB this attempt; the
    // legacy counter keeps its accounting (only the successful tail).
    let full = Data(repeating: 3, count: 17 << 20)
    let files = [("big.bin", full, "big.bin")]
    let (manifest, mirror, _) = try Self.scopedTwoSourceManifest(files: files)
    let staging = try makeStaging()
    try await withStubs {
      let url = mirror + "big.bin"
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 200, headers: ["Content-Length": String(full.count), "ETag": "\"e\""],
          body: full.prefix(16 << 20), hangAfterBody: true))
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 200, headers: ["Content-Length": String(full.count), "ETag": "\"e\""],
          body: Data()))
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 206, headers: ["Content-Length": String(1 << 20)],
          body: full.suffix(1 << 20)))
      // The first progress report means 16 MiB are on disk: drop the connection.
      let dropped = DropOnce()
      let undelivered = DropOnce()
      let runner = CancelBox()
      let fetch = ManifestFetchTask(
        manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
        componentsToFetch: ["big.bin"], verifiedInPlaceBytes: 0,
        onProgress: { written, _ in
          if written >= 16 << 20, dropped.first(),
            !DeliveryStubProtocol.failHung(url: url, with: URLError(.networkConnectionLost))
          {
            // Fail fast: cancel the fetch, which completes the parked request
            // through stopLoading, instead of waiting for a production timeout.
            _ = undelivered.first()
            runner.cancel()
          }
        },
        onSourceFailover: { _, _, _ in }, backoffSleep: { _ in }, jitterFraction: { 1.0 })
      let task = Task { try await fetch.run() }
      runner.set(task)
      let result = await task.result
      #expect(!undelivered.fired, "the first GET was not hung when its drop was due")
      let outcome = try result.get()
      #expect(outcome.transfer.acceptedBytes == Int64(17 << 20))
      #expect(outcome.bytesDownloaded == Int64(1 << 20))
    }
  }

  /// Cancels a task that may not be stored yet: a cancel that arrives first is
  /// applied when the task is set.
  private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<ManifestFetchTask.Outcome, Error>?
    private var cancelled = false
    func set(_ task: Task<ManifestFetchTask.Outcome, Error>) {
      lock.lock()
      self.task = task
      let cancelNow = cancelled
      lock.unlock()
      if cancelNow { task.cancel() }
    }
    func cancel() {
      lock.lock()
      cancelled = true
      let current = task
      lock.unlock()
      current?.cancel()
    }
  }

  private final class DropOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var didFire = false
    var fired: Bool {
      lock.lock()
      defer { lock.unlock() }
      return didFire
    }
    func first() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      if didFire { return false }
      didFire = true
      return true
    }
  }

  @Test func theTransferSummaryReducesObservationsByItsStatedRules() {
    typealias Observation = ChunkAppendDelegate.Observation
    typealias Transaction = Observation.Transaction
    let t0 = ContinuousClock.now
    func transaction(
      _ name: String?, reused: Bool = false, connect: Double?, firstByte: Double?,
      at seconds: Double? = nil
    )
      -> Transaction
    {
      Transaction(
        protocolName: name, reusedConnection: reused, connectMilliseconds: connect,
        firstByteMilliseconds: firstByte,
        startedAt: seconds.map { Date(timeIntervalSinceReferenceDate: $0) })
    }
    var failed = Observation()  // earliest response, but its transfer failed
    failed.acceptedBytes = 1_000
    failed.requestStartedAt = t0
    failed.lastBodyByteAt = t0 + .seconds(1)
    failed.acceptedResponseAt = t0 + .milliseconds(10)
    failed.edgeColo = "LHR"
    failed.transactions = [transaction("h2", connect: 10, firstByte: 100)]
    var first = Observation()
    first.acceptedBytes = 3_000
    first.requestStartedAt = t0 + .milliseconds(5)
    first.lastBodyByteAt = t0 + .seconds(2)
    first.acceptedResponseAt = t0 + .milliseconds(20)
    first.edgeColo = "SIN"
    first.transferSucceeded = true
    first.transactions = [
      transaction("http/1.1", connect: 30, firstByte: 300),
      transaction("h2", reused: true, connect: 1, firstByte: 1),
    ]
    var later = Observation()
    later.acceptedBytes = 0
    later.requestStartedAt = t0 + .milliseconds(25)
    later.acceptedResponseAt = t0 + .milliseconds(30)
    later.edgeColo = "NRT"
    later.transferSucceeded = true
    later.transactions = [transaction("http/1.1", connect: nil, firstByte: nil)]

    let summary = ManifestFetchTask.TransferSummary.make(from: [failed, first, later])
    #expect(summary.acceptedBytes == 4_000)
    #expect(summary.bytesPerSecond == 2_000, "4,000 bytes from first start to last byte, 2 s")
    // h2 twice (one reused), http/1.1 twice: the tie goes to the latest.
    #expect(summary.httpProtocol == "http/1.1")
    #expect(summary.connectMilliseconds == 20, "median of 10 and 30; reused excluded")
    #expect(summary.firstByteMilliseconds == 200)
    #expect(summary.edgeColo == "SIN", "earliest accepted response whose transfer succeeded")
    // The recorder sees GETs in completion order; overlap can complete them in
    // any order. Every order gives the same summary.
    #expect(ManifestFetchTask.TransferSummary.make(from: [later, first, failed]) == summary)
    #expect(ManifestFetchTask.TransferSummary.make(from: [first, later, failed]) == summary)
    // Launch order alone decides the tie: launch `later` first and h2 wins.
    var earlyLater = later
    earlyLater.requestStartedAt = t0 - .milliseconds(1)
    #expect(ManifestFetchTask.TransferSummary.make(from: [failed, first, earlyLater]).httpProtocol == "h2")
    // Crossed order: GET A launched first but its redirected transaction is the
    // latest of all. Transaction time, not launch order, decides the tie.
    var getA = Observation()
    getA.requestStartedAt = t0
    getA.transactions = [
      transaction("h2", connect: nil, firstByte: nil, at: 10),
      transaction("http/1.1", connect: nil, firstByte: nil, at: 50),
    ]
    var getB = Observation()
    getB.requestStartedAt = t0 + .milliseconds(1)
    getB.transactions = [
      transaction("http/1.1", connect: nil, firstByte: nil, at: 20),
      transaction("h2", connect: nil, firstByte: nil, at: 30),
    ]
    #expect(ManifestFetchTask.TransferSummary.make(from: [getA, getB]).httpProtocol == "http/1.1")
    #expect(ManifestFetchTask.TransferSummary.make(from: [getB, getA]).httpProtocol == "http/1.1")

    let empty = ManifestFetchTask.TransferSummary.make(from: [later])
    #expect(empty.bytesPerSecond == nil, "no accepted bytes")
    #expect(empty.connectMilliseconds == nil && empty.firstByteMilliseconds == nil)
    #expect(empty.httpProtocol == "http/1.1")
    var instant = Observation()
    instant.acceptedBytes = 10
    instant.requestStartedAt = t0
    instant.lastBodyByteAt = t0
    #expect(ManifestFetchTask.TransferSummary.make(from: [instant]).bytesPerSecond == nil)
    #expect(ManifestFetchTask.TransferSummary.make(from: []).httpProtocol == nil)

    #expect(ChunkAppendDelegate.coloSuffix(fromCFRay: "8a1b2c3d4e5f6789-SIN") == "SIN")
    for bad in ["8a1b2c3d4e5f6789-sin", "8a1b2c3d4e5f6789-SINX", "SIN", "-SIN", "abc-S1N", nil] {
      #expect(ChunkAppendDelegate.coloSuffix(fromCFRay: bad) == nil)
    }
  }

  @Test func lengthMismatchFailsFastAsCaptivePortalSignature() async throws {
    let files = [ManifestFixture.smallFiles[2]]
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    await withStubs {
      let portal = Data("<html>sign in to hotel wifi</html>".utf8)
      for host in ["mirror", "upstream"] {
        DeliveryStubProtocol.enqueue(
          url: "https://\(host).invalid.example/base/vocab.json",
          .init(
            status: 200,
            headers: [
              "Content-Length": String(portal.count), "Content-Type": "text/html",
            ], body: portal))
      }
      do {
        _ = try await task(manifest: manifest, staging: staging).run()
        Issue.record("expected interception failure")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .integrityMismatch)
        #expect(failure.detail == "intercepted_network")
      } catch {
        Issue.record("unexpected error type: \(error)")
      }
    }
  }

  @Test func resumeSendsRangeAndCompletesFromPartial() async throws {
    let files = [ManifestFixture.smallFiles[0]]  // "encoder-bytes" (13 bytes)
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    try await withStubs {
      // Seed a 7-byte partial + matching resume identity.
      let full = files[0].content
      let partial = full.prefix(7)
      let stagedURL = staging.appendingPathComponent(files[0].path)
      try FileManager.default.createDirectory(
        at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try partial.write(to: stagedURL)
      let identity = ["etag": "\"e\"", "contentLength": files[0].content.count] as [String: Any]
      try JSONSerialization.data(withJSONObject: identity)
        .write(to: URL(fileURLWithPath: stagedURL.path + ".resume.json"))

      let url = "https://mirror.invalid.example/base/\(files[0].path)"
      // HEAD identity check answers 200 with matching identity...
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 200, headers: ["Content-Length": String(full.count), "ETag": "\"e\""],
          body: Data()))
      // ...then the ranged GET answers 206 with the tail.
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 206, headers: ["Content-Length": String(full.count - 7)],
          body: full.suffix(from: 7)))
      let outcome = try await task(manifest: manifest, staging: staging).run()
      #expect(outcome.bytesDownloaded == Int64(full.count - 7))
      #expect(DeliveryStubProtocol.seenRangeHeaders.contains("bytes=7-"))
    }
  }

  @Test func serverIgnoringRangeTruncatesAndRestarts() async throws {
    // 200 on a resumed request = whole object; the already-written prefix
    // must go (EG-1 semantics, inherited verbatim).
    let files = [ManifestFixture.smallFiles[0]]
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    try await withStubs {
      let full = files[0].content
      let stagedURL = staging.appendingPathComponent(files[0].path)
      try FileManager.default.createDirectory(
        at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("garbage".utf8).write(to: stagedURL)
      let identity = ["etag": "\"e\"", "contentLength": full.count] as [String: Any]
      try JSONSerialization.data(withJSONObject: identity)
        .write(to: URL(fileURLWithPath: stagedURL.path + ".resume.json"))

      let url = "https://mirror.invalid.example/base/\(files[0].path)"
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 200, headers: ["Content-Length": String(full.count), "ETag": "\"e\""],
          body: Data()))
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(status: 200, headers: ["Content-Length": String(full.count)], body: full))
      let outcome = try await task(manifest: manifest, staging: staging).run()
      #expect(outcome.bytesDownloaded >= Int64(full.count))
      let staged = try Data(contentsOf: stagedURL)
      #expect(staged == full, "prefix must be truncated when the server ignores Range")
    }
  }

  @Test func corruptFullSizeStagedFileSelfHealsFromSameSource() async throws {
    // A stale complete-size-but-corrupt staged file is a LOCAL problem: it
    // must be discarded and refetched from the SAME source, not blamed on
    // the source as integrity_mismatch (code-diff r6 P2).
    let files = [ManifestFixture.smallFiles[2]]
    let manifest = try ManifestFixture.manifest(files: files)
    let staging = try makeStaging()
    try await withStubs {
      let full = files[0].content
      let stagedURL = staging.appendingPathComponent(files[0].path)
      try FileManager.default.createDirectory(
        at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try Data("bad&&&&".utf8).write(to: stagedURL)  // full size, wrong bytes

      DeliveryStubProtocol.enqueue(
        url: "https://mirror.invalid.example/base/vocab.json",
        .init(status: 200, headers: ["Content-Length": String(full.count)], body: full))
      let outcome = try await task(manifest: manifest, staging: staging).run()
      #expect(outcome.sourcesUsed == 1, "self-heal must not fail over")
      #expect(outcome.finalSourceID == "our_copy")
      #expect(outcome.bytesDownloaded == Int64(full.count))
    }
  }

  // MARK: Pure decision tables

  @Test func resumeIdentityDiscardMatrix() throws {
    let manifest = try ManifestFixture.manifest(files: ManifestFixture.smallFiles)
    let fetchTask = ManifestFetchTask(
      manifest: manifest, stagingDirectory: TestTemporaryDirectory.url,
      sources: manifest.sources, componentsToFetch: [], verifiedInPlaceBytes: 0,
      onProgress: { _, _ in }, onSourceFailover: { _, _, _ in })
    // (recordedETag, recordedLength, headETag, headLength, existing, expected) -> discard?
    let cases: [(String??, Int64??, String?, Int64?, Int64, Int64, Bool, String)] = [
      (nil, nil, "\"e\"", 10, 5, 10, true, "no identity recorded"),
      ("\"e\"", 10, "\"e\"", 10, 5, 10, false, "matching identity resumes"),
      ("\"e\"", 10, "\"f\"", 10, 5, 10, true, "etag changed"),
      ("\"e\"", 10, "\"e\"", 12, 5, 10, true, "length changed"),
      ("\"e\"", 10, "\"e\"", 10, 11, 10, true, "impossibly large partial"),
      ("\"e\"", 10, nil, 10, 5, 10, true, "remote lost its etag"),
    ]
    for (rE, rL, hE, hL, existing, expected, discard, label) in cases {
      #expect(
        fetchTask.shouldDiscardPartial(
          recordedETag: rE, recordedLength: rL, headETag: hE, headLength: hL,
          existingBytes: existing, expectedSize: expected) == discard, "case: \(label)")
    }
  }

  /// Adversarial classification table (matcher-set rule): every class probed
  /// with a value from a NON-intended reading.
  @Test func transportErrorClassification() {
    func classify(_ error: Error) -> DeliveryFailureClass {
      ManifestFetchTask.classifyTransportError(error, sourceID: nil).reason
    }
    #expect(classify(URLError(.timedOut)) == .sourceTimeout)
    #expect(classify(URLError(.notConnectedToInternet)) == .sourceUnreachable)
    #expect(classify(URLError(.cannotFindHost)) == .sourceUnreachable)
    #expect(classify(URLError(.networkConnectionLost)) == .sourceUnreachable)
    #expect(classify(URLError(.cancelled)) == .cancelled)
    // Disk-write family must NOT read as network.
    #expect(
      classify(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError))
        == .insufficientDisk)
    #expect(
      classify(NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))) == .insufficientDisk)
    #expect(
      classify(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError))
        == .permissionDenied)
    // A read error is NOT a write error and must not claim disk.
    #expect(
      classify(NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)) == .unknown)
    #expect(classify(NSError(domain: "Custom", code: 1)) == .unknown)
  }

  /// Phase 2 (#1405) retry-gate truth table (adversarial matcher-set rule): the
  /// retryable partition must retry every transient code and NOT retry
  /// genuine-offline / disk / permission / unknown.
  @Test func transportRetryablePartition() {
    func retryable(_ error: Error) -> Bool {
      ManifestFetchTask.classifyTransportError(error, sourceID: nil).retryableTransient
    }
    // Retryable: timeout + transient-unreachable family.
    #expect(retryable(URLError(.timedOut)) == true)
    #expect(retryable(URLError(.networkConnectionLost)) == true)
    #expect(retryable(URLError(.cannotConnectToHost)) == true)
    #expect(retryable(URLError(.cannotFindHost)) == true)
    #expect(retryable(URLError(.dnsLookupFailed)) == true)
    // NOT retryable: genuinely offline (the critical boundary), disk, perm.
    #expect(retryable(URLError(.notConnectedToInternet)) == false)
    #expect(
      retryable(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError)) == false)
    #expect(retryable(NSError(domain: "Custom", code: 1)) == false)
  }

  @Test func httpStatusClassification() {
    #expect(ManifestFetchTask.classifyHTTPStatus(429) == .source5xx)  // throttle = retryable-ish
    #expect(ManifestFetchTask.classifyHTTPStatus(500) == .source5xx)
    #expect(ManifestFetchTask.classifyHTTPStatus(503) == .source5xx)
    #expect(ManifestFetchTask.classifyHTTPStatus(404) == .source4xx)
    #expect(ManifestFetchTask.classifyHTTPStatus(416) == .source4xx)
    #expect(ManifestFetchTask.classifyHTTPStatus(301) == .unknown)  // redirects are transport-level
  }

  /// Phase 2 (#1405): HTTP-status failures stamp retryability + `Retry-After`.
  @Test func httpStatusRetryabilityAndRetryAfter() {
    func failure(_ status: Int, retryAfter: String? = nil) -> DeliveryFailure {
      var headers: [String: String] = [:]
      if let retryAfter { headers["Retry-After"] = retryAfter }
      let response = HTTPURLResponse(
        url: URL(string: "https://x.invalid")!, statusCode: status, httpVersion: nil,
        headerFields: headers)!
      return ManifestFetchTask.httpStatusFailure(
        status: status, detail: "http_\(status)", response: response, sourceID: nil)
    }
    #expect(failure(503).retryableTransient == true)
    #expect(failure(429).retryableTransient == true)
    #expect(failure(500).retryableTransient == true)
    #expect(failure(404).retryableTransient == false)
    // 4xx never carries a Retry-After even if the header is present.
    #expect(failure(404, retryAfter: "5").retryAfter == nil)
    #expect(failure(503, retryAfter: "5").retryAfter == 5)
  }

  /// Phase 2 (#1405): `Retry-After` parsing — BOTH the delay-seconds and the
  /// HTTP-date forms (RFC 9110 §10.2.3).
  @Test func retryAfterParsesBothForms() {
    func parse(_ value: String) -> TimeInterval? {
      let response = HTTPURLResponse(
        url: URL(string: "https://x.invalid")!, statusCode: 503, httpVersion: nil,
        headerFields: ["Retry-After": value])!
      return ManifestFetchTask.retryAfterSeconds(from: response)
    }
    #expect(parse("5") == 5)
    #expect(parse("0") == 0)
    #expect(parse("garbage") == nil)
    #expect(parse("") == nil)
    // HTTP-date ~100 s in the future parses to a positive, bounded delay.
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    let dateForm = parse(formatter.string(from: Date().addingTimeInterval(100)))
    #expect(dateForm != nil)
    if let dateForm { #expect(dateForm > 90 && dateForm <= 100) }
  }

  // MARK: Phase 2 (#1405) same-source retry — integration

  private typealias FileSpec = (path: String, content: Data, component: String)

  private func single() throws -> (DeliveryManifest, FileSpec, URL) {
    let file = ManifestFixture.smallFiles[0]
    return (try ManifestFixture.manifest(files: [file]), file, try makeStaging())
  }
  private func mirrorURL(_ file: FileSpec) -> String {
    "https://mirror.invalid.example/base/\(file.path)"
  }
  private func backupURL(_ file: FileSpec) -> String {
    "https://upstream.invalid.example/base/\(file.path)"
  }
  private func timeoutStub() -> DeliveryStubProtocol.Stub {
    .init(status: 200, headers: [:], body: Data(), error: URLError(.timedOut))
  }
  private func okStub(_ file: FileSpec, status: Int = 200)
    -> DeliveryStubProtocol.Stub
  {
    .init(
      status: status, headers: ["Content-Length": String(file.content.count)], body: file.content)
  }

  /// (a) A transient timeout retries the SAME source (resume) and completes —
  /// no failover.
  @Test func retryThenSucceedsSameSourceNoFailover() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      DeliveryStubProtocol.enqueue(url: mirrorURL(file), timeoutStub())
      DeliveryStubProtocol.enqueue(url: mirrorURL(file), okStub(file))
      let failovers = FailoverBox()
      let outcome = try await task(
        manifest: manifest, staging: staging, onFailover: { failovers.record($0, $1, $2) }
      ).run()
      #expect(outcome.sourcesUsed == 1)
      #expect(outcome.finalSourceID == "our_copy")
      #expect(failovers.all.isEmpty, "a transient timeout retries same-source, never fails over")
    }
  }

  /// (b) N=4 attempts (1 + 3 retries) exhausted → fail over to backup once.
  @Test func retriesExhaustedThenFailover() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      for _ in 0..<4 { DeliveryStubProtocol.enqueue(url: mirrorURL(file), timeoutStub()) }
      DeliveryStubProtocol.enqueue(url: backupURL(file), okStub(file))
      let failovers = FailoverBox()
      let outcome = try await task(
        manifest: manifest, staging: staging, onFailover: { failovers.record($0, $1, $2) }
      ).run()
      #expect(outcome.sourcesUsed == 2)
      #expect(outcome.finalSourceID == "backup")
      #expect(failovers.all == [.sourceTimeout])
    }
  }

  /// (b2) The retry budget is PER SOURCE: after the mirror exhausts its budget
  /// and fails over, the backup gets its OWN retries (Codex r1 P2 regression).
  @Test func backupGetsItsOwnRetryBudgetAfterFailover() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      for _ in 0..<4 { DeliveryStubProtocol.enqueue(url: mirrorURL(file), timeoutStub()) }
      // Backup times out ONCE then succeeds — only possible if its budget reset.
      DeliveryStubProtocol.enqueue(url: backupURL(file), timeoutStub())
      DeliveryStubProtocol.enqueue(url: backupURL(file), okStub(file))
      let failovers = FailoverBox()
      let outcome = try await task(
        manifest: manifest, staging: staging, onFailover: { failovers.record($0, $1, $2) }
      ).run()
      #expect(outcome.sourcesUsed == 2)
      #expect(outcome.finalSourceID == "backup")
      #expect(
        failovers.all == [.sourceTimeout], "one failover; the backup then retried on its own budget"
      )
    }
  }

  /// (c) A genuinely-offline error (-1009) fails over IMMEDIATELY — it must not
  /// consume a same-source retry (the mirror's second stub stays untouched).
  @Test func offlineFailsOverWithoutSameSourceRetry() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: mirrorURL(file),
        .init(status: 200, headers: [:], body: Data(), error: URLError(.notConnectedToInternet)))
      // If offline WRONGLY retried, this success would be consumed on the mirror.
      DeliveryStubProtocol.enqueue(url: mirrorURL(file), okStub(file))
      DeliveryStubProtocol.enqueue(url: backupURL(file), okStub(file))
      let failovers = FailoverBox()
      let outcome = try await task(
        manifest: manifest, staging: staging, onFailover: { failovers.record($0, $1, $2) }
      ).run()
      #expect(outcome.sourcesUsed == 2, "offline must fail over, not retry the mirror")
      #expect(outcome.finalSourceID == "backup")
      #expect(failovers.all == [.sourceUnreachable])
    }
  }

  /// (e) Backoff is bounded by the full-jitter window `min(8, 2^n)`; jitter=1.0
  /// yields exactly [1, 2, 4] for the three retries.
  @Test func retryBackoffBoundedByFullJitterWindow() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      for _ in 0..<3 { DeliveryStubProtocol.enqueue(url: mirrorURL(file), timeoutStub()) }
      DeliveryStubProtocol.enqueue(url: mirrorURL(file), okStub(file))
      let delays = DelayBox()
      let outcome = try await task(
        manifest: manifest, staging: staging,
        backoffSleep: { delays.record($0) }, jitter: { 1.0 }
      ).run()
      #expect(delays.all == [1, 2, 4])
      #expect(outcome.sourcesUsed == 1)
    }
  }

  /// (f) A cancel landing during the backoff sleep unwinds as `.cancelled` —
  /// never a retry or failover.
  @Test func cancelDuringBackoffUnwindsAsCancelled() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      DeliveryStubProtocol.enqueue(url: mirrorURL(file), timeoutStub())
      let entered = TestSignal()
      let sleepSeam: @Sendable (TimeInterval) async throws -> Void = { _ in
        await entered.fire()
        try await Task.sleep(nanoseconds: .max)  // settle: suspends until the run task is cancelled (cancel is the signal)
      }
      let fetch = task(manifest: manifest, staging: staging, backoffSleep: sleepSeam)
      let runTask = Task { try await fetch.run() }
      await entered.wait()
      runTask.cancel()
      do {
        _ = try await runTask.value
        Issue.record("expected cancellation to propagate")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cancelled)
      } catch is CancellationError {
        // Also an acceptable cancelled unwind.
      }
    }
  }

  /// (g) `Retry-After` (≤ cap) is honored OVER the computed backoff.
  @Test func retryAfterHonoredOverComputedBackoff() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: mirrorURL(file),
        .init(status: 503, headers: ["Retry-After": "5"], body: Data()))
      DeliveryStubProtocol.enqueue(url: mirrorURL(file), okStub(file))
      let delays = DelayBox()
      let outcome = try await task(
        manifest: manifest, staging: staging,
        backoffSleep: { delays.record($0) }, jitter: { 1.0 }
      ).run()
      #expect(delays.all == [5], "server Retry-After overrides backoff(0)=1")
      #expect(outcome.sourcesUsed == 1)
    }
  }

  /// (h) The local-byte (416) retry and the network retry use INDEPENDENT
  /// budgets: a 416-local retry plus a full network-retry budget (3) all resolve
  /// on the SAME source. Shared budgets would fail over on the 3rd timeout.
  @Test func localAndNetworkRetryBudgetsAreIndependent() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      // Seed a partial + matching identity so the first attempt resumes.
      let stagedURL = staging.appendingPathComponent(file.path)
      try FileManager.default.createDirectory(
        at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try file.content.prefix(7).write(to: stagedURL)
      let identity = ["etag": "\"e\"", "contentLength": file.content.count] as [String: Any]
      try JSONSerialization.data(withJSONObject: identity)
        .write(to: URL(fileURLWithPath: stagedURL.path + ".resume.json"))

      let url = mirrorURL(file)
      // HEAD identity (200) → ranged GET 416 (local retry) → 3 timeouts (network
      // retries) → success. All on the mirror.
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(
          status: 200, headers: ["Content-Length": String(file.content.count), "ETag": "\"e\""],
          body: Data()))
      DeliveryStubProtocol.enqueue(url: url, .init(status: 416, headers: [:], body: Data()))
      for _ in 0..<3 { DeliveryStubProtocol.enqueue(url: url, timeoutStub()) }
      DeliveryStubProtocol.enqueue(url: url, okStub(file))
      let failovers = FailoverBox()
      let outcome = try await task(
        manifest: manifest, staging: staging, onFailover: { failovers.record($0, $1, $2) }
      ).run()
      #expect(outcome.sourcesUsed == 1, "independent budgets keep it on one source")
      #expect(failovers.all.isEmpty)
    }
  }

  /// (i) A `Retry-After` LONGER than the wedge-floor cap fails over instead of
  /// sitting in a silent wait (that would trip the stall guard).
  @Test func longRetryAfterFailsOverInsteadOfWaiting() async throws {
    let (manifest, file, staging) = try single()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: mirrorURL(file),
        .init(status: 503, headers: ["Retry-After": "60"], body: Data()))
      DeliveryStubProtocol.enqueue(url: backupURL(file), okStub(file))
      let delays = DelayBox()
      let outcome = try await task(
        manifest: manifest, staging: staging, backoffSleep: { delays.record($0) },
        onFailover: { _, _, _ in }
      ).run()
      #expect(delays.all.isEmpty, "a long Retry-After must not wait")
      #expect(outcome.sourcesUsed == 2)
      #expect(outcome.finalSourceID == "backup")
    }
  }

  /// #1405: a MODEL-LOAD wedge recovery must NOT cancel an in-flight delivery
  /// download — the download owns its own stall detection (the fetcher's request
  /// idle timeout) and the wedge guard stays parked during the download phase.
  /// This is the inverse of the reverted #1371 behavior: `recoverFromWedge()`
  /// leaves a running download untouched. Lives in THIS serialized suite (not
  /// the adapter's) so it does not race the shared `DeliveryStubProtocol` global.
  @MainActor
  @Test func recoverFromWedgeLeavesInFlightDeliveryRunning() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("wedge-\(UUID().uuidString)", isDirectory: true)
    let install = root.appendingPathComponent("install", isDirectory: true)
    let metadata = root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    let host = "https://wedge.invalid.example/\(UUID().uuidString)/"
    let files = ManifestFixture.smallFiles
    let manifest = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: files,
        sources: [["id": "our_copy", "baseURL": host], ["id": "backup", "baseURL": host]]))
    let registration = DeliveryRegistration(
      manifest: manifest, installDirectory: install, metadataDirectory: metadata)
    let suite = "test.wedge.\(UUID().uuidString)"
    let controller = ModelDeliveryController(
      defaults: TestDefaults.suite(suite)!, availableDiskBytes: { _ in .max })
    let handle = ParakeetDeliveryHandle(
      controller: controller, registration: registration,
      defaults: TestDefaults.suite(suite)!)
    let selection = ParakeetSelectionProvider()
    let adapter = ParakeetEngineAdapter(
      asrManager: StubParakeetASRManager(),
      parakeetUpgrade: ParakeetUpgradeCoordinator(parakeetSelection: selection, delivery: handle))

    DeliveryStubProtocol.reset()
    ChunkAppendDelegate.protocolClassesForTesting = [DeliveryStubProtocol.self]
    let firstURL = URL(string: host)!.appendingPathComponent(files[0].path).absoluteString
    // Real Content-Length + a PARTIAL body so the length gate ALLOWS the
    // response and the transfer stays genuinely in-flight (a mismatched length
    // would fast-fail before any hang, leaving the cancel to race retry churn
    // instead of a real hung download — code-diff r1 P2).
    DeliveryStubProtocol.enqueue(
      url: firstURL,
      .init(
        status: 200, headers: ["Content-Length": String(files[0].content.count)],
        body: Data([1, 2, 3]), hangAfterBody: true))

    let inflight = WedgeSignal()
    await controller.addStateObserver { _, state in
      if case .downloading = state { Task { await inflight.fire() } }
    }
    let warm = Task { @MainActor in try? await adapter.warmUp(modelReceipt: nil) }
    await inflight.wait()

    // A model-LOAD wedge recovery must leave the in-flight download alone.
    await adapter.recoverFromWedge()
    let state = await controller.state(of: registration.manifest.identity)
    guard case .downloading = state else {
      let detail =
        "recoverFromWedge must leave the in-flight download running "
        + "(delivery owns its own stall detection), got \(state)"
      Issue.record(Comment(rawValue: detail))
      _ = await controller.cancel(registration.manifest.identity)
      _ = await warm.value
      return
    }

    // Cleanup: the stub hangs forever, so cancel explicitly to unblock warmUp.
    _ = await controller.cancel(registration.manifest.identity)
    _ = await warm.value

    // #3546: with delivery on, the warm-up wrote ONE cache-only request for our
    // install directory before the download began, carrying this manifest's
    // revision and byte total. A cancel does not clear it.
    let request = try #require(selection.current)
    #expect(request.model == .v3)
    #expect(request.directory == install)
    #expect(request.cacheOnly)
    #expect(request.repairable)
    #expect(request.revision == manifest.identity.revision)
    #expect(request.displayBytes == manifest.totalBytes)
  }
}

extension ManifestFetchTaskTests {
  /// #3546: two Parakeet preparations asked for together (a launch warm-up and a
  /// direct load) run the delivery stage ONCE and share its request; the
  /// selection point they were asked for is consumed. Lives in this serialized
  /// suite because it drives the shared `DeliveryStubProtocol`.
  @MainActor
  @Test func concurrentPreparationsShareOneDeliveryStage() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("prepare-\(UUID().uuidString)", isDirectory: true)
    let install = root.appendingPathComponent("install", isDirectory: true)
    let metadata = root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    let tag = UUID().uuidString
    let host = "https://prepare.invalid.example/\(tag)/"
    let files = ManifestFixture.smallFiles
    let manifest = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: files,
        sources: [["id": "our_copy", "baseURL": host], ["id": "backup", "baseURL": host]]))
    let registration = DeliveryRegistration(
      manifest: manifest, installDirectory: install, metadataDirectory: metadata)
    let suite = "test.prepare.\(UUID().uuidString)"
    let controller = ModelDeliveryController(
      defaults: TestDefaults.suite(suite)!, availableDiskBytes: { _ in .max })
    let handle = ParakeetDeliveryHandle(
      controller: controller, registration: registration, defaults: TestDefaults.suite(suite)!)
    let selection = ParakeetSelectionProvider()
    let coordinator = ParakeetUpgradeCoordinator(parakeetSelection: selection, delivery: handle)

    // Scoped to this rig: the shared request list is also written by suites that run
    // concurrently with this one.
    DeliveryStubProtocol.beginScope(pathPrefix: "/\(tag)/")
    ChunkAppendDelegate.protocolClassesForTesting = [DeliveryStubProtocol.self]
    for f in files {
      DeliveryStubProtocol.enqueue(
        url: URL(string: host)!.appendingPathComponent(f.path).absoluteString,
        .init(
          status: 200, headers: ["Content-Length": String(f.content.count), "ETag": "\"e\""],
          body: f.content))
    }

    coordinator.markSelectionPoint()
    #expect(coordinator.hasPendingSelectionPoint)
    async let first = coordinator.prepareLoad()
    async let second = coordinator.prepareLoad()
    let (a, b) = try await (first, second)
    #expect(a.selection == b.selection)
    let request = try #require(selection.current)
    #expect(request.generation == 1, "one delivery stage published one request")
    #expect(request.directory == install)
    #expect(request.cacheOnly)
    #expect(
      DeliveryStubProtocol.requests(in: "/\(tag)/").filter { $0.hasPrefix("GET ") }.count
        == files.count)
    #expect(coordinator.hasPendingSelectionPoint == false)
    #expect(await controller.isAdmitted(registration))
  }
}

/// #3546: per-rig stub scopes survive this suite's shared `reset()`. Lives in
/// the reset-owning suite so no other suite becomes a competing reset caller.
extension ManifestFetchTaskTests {
  @MainActor
  @Test("a rig's scoped stubs and request records survive a shared stub reset")
  func scopedStubsSurviveReset() async throws {
    let rig = try await ParakeetUpgradePolicyTests.rig(v3: false, ultra: false)
    ParakeetUpgradePolicyTests.enqueueUltra(rig)
    DeliveryStubProtocol.reset()
    let prepared = try await rig.coordinator.prepareLoad()
    #expect(prepared.selection?.model == .ultra, "the queued responses were still served")
    let fetched = ParakeetUpgradePolicyTests.ultraRequests(rig)
    #expect(fetched > 0)
    DeliveryStubProtocol.reset()
    #expect(
      ParakeetUpgradePolicyTests.ultraRequests(rig) == fetched, "the scoped record is not cleared")
  }
}

/// Minimal async signal for the #1371 in-flight-cancel test.
private actor WedgeSignal {
  private var fired = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func fire() {
    fired = true
    for waiter in waiters { waiter.resume() }
    waiters = []
  }
  func wait() async {
    if fired { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}

/// Minimal async signal for the cancel-during-backoff test.
private actor TestSignal {
  private var fired = false
  private var waiters: [CheckedContinuation<Void, Never>] = []
  func fire() {
    fired = true
    for waiter in waiters { waiter.resume() }
    waiters = []
  }
  func wait() async {
    if fired { return }
    await withCheckedContinuation { waiters.append($0) }
  }
}

/// Records source-failover reasons across the concurrent fetch.
private final class FailoverBox: @unchecked Sendable {
  /// `all` stays the REASON list so the assertions written against it keep their
  /// exact meaning; the transition is recorded alongside it for the cases that
  /// care which mirror was left (#2135).
  struct Entry: Equatable {
    let reason: DeliveryFailureClass
    let from: String
    let to: String
  }
  private let lock = NSLock()
  private var entries: [Entry] = []
  func record(_ reason: DeliveryFailureClass, _ from: String, _ to: String) {
    lock.withLock { entries.append(Entry(reason: reason, from: from, to: to)) }
  }
  var all: [DeliveryFailureClass] { lock.withLock { entries.map(\.reason) } }
  var transitions: [Entry] { lock.withLock { entries } }
}

/// Records the backoff delays the retry loop asked the (injected) sleep for.
private final class DelayBox: @unchecked Sendable {
  private let lock = NSLock()
  private var delays: [TimeInterval] = []
  func record(_ delay: TimeInterval) { lock.withLock { delays.append(delay) } }
  var all: [TimeInterval] { lock.withLock { delays } }
}

// MARK: - Contract §4d parts delivery (#3546)

extension ManifestFetchTaskTests {
  /// One 10-byte file. `our_copy` serves it as two 5-byte parts; `backup`
  /// serves it whole. Expected bytes and hashes are literal, independent of
  /// the fetcher.
  fileprivate static let partsContent = Data("0123456789".utf8)
  fileprivate static let partsFile = "weights.bin"
  fileprivate static let mirrorBase = "https://mirror.invalid.example/base/"
  fileprivate static let backupBase = "https://upstream.invalid.example/base/"

  fileprivate static func partsManifest(
    parts: [Data] = [Data("01234".utf8), Data("56789".utf8)],
    fileContent: Data = partsContent, withBackup: Bool = true, family: String = "parakeet",
    name: String = "fixture-model", sourceBaseURL: String = Self.mirrorBase
  ) throws -> DeliveryManifest {
    var sources = [["id": "our_copy", "baseURL": sourceBaseURL]]
    if withBackup { sources.append(["id": "backup", "baseURL": backupBase]) }
    return try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: [(partsFile, fileContent, partsFile)], sources: sources, family: family
      ) { object in
        var identity = object["identity"] as! [String: Any]
        identity["name"] = name
        object["identity"] = identity
        var files = object["files"] as! [[String: Any]]
        files[0]["parts"] = parts.enumerated().map {
          [
            "path": "\(partsFile).part-\($0.offset + 1)", "sizeBytes": $0.element.count,
            "sha256": ManifestFixture.sha256($0.element),
          ] as [String: Any]
        }
        object["files"] = files
        var list = object["sources"] as! [[String: Any]]
        list[0]["servesParts"] = true
        object["sources"] = list
      })
  }

  private func servePart(
    _ index: Int, _ body: Data, hang: Bool = false, baseURL: String = Self.mirrorBase
  ) {
    DeliveryStubProtocol.enqueue(
      url: "\(baseURL)\(Self.partsFile).part-\(index)",
      .init(
        status: 200, headers: ["Content-Length": String(body.count), "ETag": "\"p\(index)\""],
        body: body, hangAfterBody: hang))
  }

  private func stagePart(_ manifest: DeliveryManifest, staging: URL, index: Int, _ body: Data)
    throws -> URL
  {
    let url = ManifestFetchTask.TransportLayout.partURL(
      in: staging, file: manifest.files[0], index: index)
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try body.write(to: url)
    return url
  }

  private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []
    private let onAppend: (@Sendable (Int64) -> Void)?
    init(onAppend: (@Sendable (Int64) -> Void)? = nil) { self.onAppend = onAppend }
    func append(_ value: Int64) {
      lock.lock()
      values.append(value)
      lock.unlock()
      onAppend?(value)
    }
    var all: [Int64] {
      lock.lock()
      defer { lock.unlock() }
      return values
    }
  }

  private func partsTask(
    manifest: DeliveryManifest, staging: URL, progress: ProgressLog? = nil,
    assemblyWrite: (@Sendable (FileHandle, Data) async throws -> Void)? = nil
  ) -> ManifestFetchTask {
    var fetch = ManifestFetchTask(
      manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
      componentsToFetch: Set(manifest.files.map(\.component)), verifiedInPlaceBytes: 0,
      onProgress: { bytes, _ in progress?.append(bytes) }, onSourceFailover: { _, _, _ in },
      backoffSleep: { _ in }, jitterFraction: { 1.0 })
    if let assemblyWrite { fetch.assemblyWrite = assemblyWrite }
    return fetch
  }

  private func stagedFile(_ staging: URL) -> URL {
    staging.appendingPathComponent(Self.partsFile)
  }

  private func transportRoot(_ staging: URL) -> URL {
    ManifestFetchTask.TransportLayout.root(in: staging)
  }

  @Test func partsAreFetchedVerifiedAssembledAndLeaveNoResidueAfterPromotion() async throws {
    let scope = "/parts-\(UUID().uuidString)/"
    let partsBase = "https://mirror.invalid.example\(scope)"
    let manifest = try Self.partsManifest(sourceBaseURL: partsBase)
    let staging = try makeStaging()
    let progress = ProgressLog()
    try await withStubs {
      // Other delivery suites share this process-wide URLProtocol stub.
      DeliveryStubProtocol.beginScope(pathPrefix: scope)
      servePart(1, Data("01234".utf8), baseURL: partsBase)
      servePart(2, Data("56789".utf8), baseURL: partsBase)
      let outcome = try await partsTask(manifest: manifest, staging: staging, progress: progress)
        .run()
      #expect(outcome.finalSourceID == "our_copy")
      #expect(outcome.sourcesUsed == 1)
      #expect(outcome.bytesDownloaded == 10)
      #expect(try Data(contentsOf: stagedFile(staging)) == Self.partsContent)
      #expect(
        DeliveryStubProtocol.requests(in: scope) == [
          "GET \(partsBase)\(Self.partsFile).part-1",
          "GET \(partsBase)\(Self.partsFile).part-2",
        ])
      #expect(FileManager.default.fileExists(atPath: transportRoot(staging).path) == false)
      // Logical progress: never above the file's size, and ends exactly on it.
      #expect(progress.all.allSatisfy { $0 <= 10 })
      #expect(progress.all.last == 10)

      let install = staging.deletingLastPathComponent().appendingPathComponent(
        "parts-install-\(UUID().uuidString)")
      let metadata = staging.deletingLastPathComponent().appendingPathComponent(
        "parts-metadata-\(UUID().uuidString)")
      let gate = CacheAdmission(
        manifest: manifest, installDirectory: install, metadataDirectory: metadata)
      try gate.promoteAndAdmit(
        stagedComponents: [Self.partsFile], stagingDirectory: staging, untouchedComponents: [])
      #expect(gate.isAdmitted())
      #expect(try FileManager.default.contentsOfDirectory(atPath: install.path) == [Self.partsFile])
      #expect(
        try Data(contentsOf: install.appendingPathComponent(Self.partsFile)) == Self.partsContent)
    }
  }

  @Test func aFailingPartsSourceFailsOverToTheWholeFileOnBackup() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    let progress = ProgressLog()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: "\(Self.mirrorBase)\(Self.partsFile).part-1",
        .init(status: 404, headers: [:], body: Data()))
      DeliveryStubProtocol.enqueue(
        url: "\(Self.backupBase)\(Self.partsFile)",
        .init(status: 200, headers: ["Content-Length": "10"], body: Self.partsContent))
      let outcome = try await partsTask(manifest: manifest, staging: staging, progress: progress)
        .run()
      #expect(outcome.sourcesUsed == 2)
      #expect(outcome.finalSourceID == "backup")
      #expect(
        DeliveryStubProtocol.requests == [
          "GET https://mirror.invalid.example/base/weights.bin.part-1",
          "GET https://upstream.invalid.example/base/weights.bin",
        ])
      #expect(try Data(contentsOf: stagedFile(staging)) == Self.partsContent)
      #expect(progress.all.allSatisfy { $0 <= 10 })
      #expect(progress.all.last == 10)
    }
  }

  @Test func aCorruptPartIsNeverAssembled() async throws {
    let manifest = try Self.partsManifest(withBackup: false)
    let staging = try makeStaging()
    try await withStubs {
      servePart(1, Data("01234".utf8))
      servePart(2, Data("5678X".utf8))
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("a corrupt part completed the fetch")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .integrityMismatch)
        #expect(failure.detail == "sha256:weights.bin:part2")
      }
      #expect(FileManager.default.fileExists(atPath: stagedFile(staging).path) == false)
    }
  }

  @Test func anAssemblyThatDoesNotMatchTheWholeFileIsNeverStaged() async throws {
    // Each part matches its own hash, but together they are not the file the
    // manifest names: the whole-file check must refuse the result.
    let manifest = try Self.partsManifest(
      parts: [Data("01234".utf8), Data("5678X".utf8)], withBackup: false)
    let staging = try makeStaging()
    try await withStubs {
      servePart(1, Data("01234".utf8))
      servePart(2, Data("5678X".utf8))
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("a mismatched assembly completed the fetch")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .integrityMismatch)
        #expect(failure.detail == "sha256:weights.bin:assembled")
      }
      #expect(FileManager.default.fileExists(atPath: stagedFile(staging).path) == false)
      let assembling = ManifestFetchTask.TransportLayout.assemblyURL(
        in: staging, file: manifest.files[0])
      #expect(FileManager.default.fileExists(atPath: assembling.path) == false)
      // Parts that cannot be trusted together are not kept for a later attempt.
      for index in 0..<2 {
        let part = ManifestFetchTask.TransportLayout.partURL(
          in: staging, file: manifest.files[0], index: index)
        #expect(FileManager.default.fileExists(atPath: part.path) == false)
      }
    }
  }

  @Test func aTransportCleanupFailureEndsTheAttemptWithoutSuccess() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
      _ = try stagePart(manifest, staging: staging, index: 1, Data("56789".utf8))
      // An undeletable item in the transport area makes its removal fail.
      let stuck = transportRoot(staging).appendingPathComponent("stuck")
      try Data("x".utf8).write(to: stuck)
      try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: stuck.path)
      defer {
        try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: stuck.path)
      }
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("a failed transport cleanup reported success")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cacheRepairFailed)
        #expect(failure.detail == "transport_cleanup:.ew-transport")
      }
    }
  }

  @Test func accountingBudgetsEveryPermittedRepresentation() async throws {
    // Literal expectations for a 10-byte file served as 5 + 5 by our_copy.
    let manifest = try Self.partsManifest()
    let file = manifest.files[0]
    let ourCopy = manifest.sources[0]
    let backup = manifest.sources[1]
    let staging = try makeStaging()
    // Backup first, 4 whole bytes staged: progress starts at 4, but a failover
    // to parts could still need 10 parts + 10 assembly.
    try Data("0123".utf8).write(to: stagedFile(staging))
    let backupFirst = await ManifestFetchTask.stagedAccounting(
      of: file, sources: [backup, ourCopy], in: staging)
    #expect(backupFirst.logicalStaged == 4)
    // Parts would first delete the 4 staged whole bytes: 10 + 10 - 4.
    #expect(backupFirst.diskNeeded == 16)
    #expect(backupFirst.assemblyFloor == 10)
    // Backup only: the whole file is the only representation.
    let backupOnly = await ManifestFetchTask.stagedAccounting(
      of: file, sources: [backup], in: staging)
    #expect(backupOnly.logicalStaged == 4)
    #expect(backupOnly.diskNeeded == 6)
    #expect(backupOnly.assemblyFloor == 0)
    // Parts first with both parts staged: only the assembly output is left.
    try FileManager.default.removeItem(at: stagedFile(staging))
    _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
    _ = try stagePart(manifest, staging: staging, index: 1, Data("56789".utf8))
    let partsFirst = await ManifestFetchTask.stagedAccounting(
      of: file, sources: [ourCopy, backup], in: staging)
    #expect(partsFirst.logicalStaged == 10)
    #expect(partsFirst.diskNeeded == 10)
    #expect(partsFirst.assemblyFloor == 10)
  }

  @Test func fullSizePartsStagingSkipsBudgetOnlyWhenVerified() async throws {
    let manifest = try Self.partsManifest()
    let file = manifest.files[0]
    let staging = try makeStaging()

    try Data("XXXXXXXXXX".utf8).write(to: stagedFile(staging))
    let corrupt = await ManifestFetchTask.stagedAccounting(
      of: file, sources: manifest.sources, in: staging)
    #expect(corrupt.logicalStaged == 0)
    // The corrupt 10 bytes are deleted before the parts land: 10 + 10 - 10.
    #expect(corrupt.diskNeeded == 10)
    #expect(corrupt.assemblyFloor == 10)

    try Self.partsContent.write(to: stagedFile(staging))
    let verified = await ManifestFetchTask.stagedAccounting(
      of: file, sources: manifest.sources, in: staging)
    #expect(verified.logicalStaged == 10)
    #expect(verified.diskNeeded == 0)
    #expect(verified.assemblyFloor == 0)

    // A staged whole file that is a link outside staging is never read and
    // counts as nothing staged.
    try FileManager.default.removeItem(at: stagedFile(staging))
    let outside = try makeStaging()
    let outsideFile = outside.appendingPathComponent("elsewhere.bin")
    try Self.partsContent.write(to: outsideFile)
    try FileManager.default.createSymbolicLink(
      at: stagedFile(staging), withDestinationURL: outsideFile)
    let escaping = await ManifestFetchTask.stagedAccounting(
      of: file, sources: manifest.sources, in: staging)
    #expect(escaping.logicalStaged == 0)
    #expect(escaping.diskNeeded == 20)
  }

  @Test func eachPartHasItsOwnNetworkRetryBudget() async throws {
    // Two transient failures per part: within each part's own budget of three,
    // but over a single shared budget. No failover may happen.
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      for index in 1...2 {
        let url = "\(Self.mirrorBase)\(Self.partsFile).part-\(index)"
        for _ in 0..<2 {
          DeliveryStubProtocol.enqueue(
            url: url, .init(status: 200, headers: [:], body: Data(), error: URLError(.timedOut)))
        }
      }
      servePart(1, Data("01234".utf8))
      servePart(2, Data("56789".utf8))
      let outcome = try await partsTask(manifest: manifest, staging: staging).run()
      #expect(outcome.sourcesUsed == 1)
      #expect(outcome.finalSourceID == "our_copy")
      #expect(try Data(contentsOf: stagedFile(staging)) == Self.partsContent)
    }
  }

  @Test func aWholeFilePartialIsDiscardedBeforePartsAreFetched() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      try Data("0123".utf8).write(to: stagedFile(staging))
      servePart(1, Data("01234".utf8))
      servePart(2, Data("56789".utf8))
      let staged = stagedFile(staging)
      let observed = ProgressLog()
      let assemblyDone = ProgressLog()
      // Observed while transport bytes land AND during assembly. The file's
      // own completion report (after assembly put the new file in place) is
      // not an observation of the stale partial, so it is excluded.
      let fetch = ManifestFetchTask(
        manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
        componentsToFetch: Set(manifest.files.map(\.component)), verifiedInPlaceBytes: 0,
        onProgress: { _, _ in
          guard assemblyDone.all.isEmpty else { return }
          observed.append(FileManager.default.fileExists(atPath: staged.path) ? 1 : 0)
        },
        onSourceFailover: { _, _, _ in }, backoffSleep: { _ in },
        assemblyWrite: { handle, chunk in
          observed.append(FileManager.default.fileExists(atPath: staged.path) ? 1 : 0)
          try handle.write(contentsOf: chunk)
          assemblyDone.append(1)
        })
      _ = try await fetch.run()
      #expect(observed.all.count >= 3, "both part reports and the assembly step were observed")
      #expect(observed.all.allSatisfy { $0 == 0 }, "the stale partial was still on disk")
      #expect(try Data(contentsOf: staged) == Self.partsContent)
    }
  }

  @Test func aTransportAreaThatResolvesOutsideStagingIsRefused() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    let elsewhere = try makeStaging()
    try await withStubs {
      try FileManager.default.createSymbolicLink(
        at: transportRoot(staging), withDestinationURL: elsewhere)
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("a redirected transport area was used")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cacheRepairFailed)
        #expect(failure.detail == "unsafe_transport")
      }
      #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
      #expect(DeliveryStubProtocol.requests.isEmpty)
    }
  }

  @Test(
    "a part or sidecar that leads outside staging is refused before any request",
    arguments: [("part, existing target", true, false), ("sidecar, dangling target", false, true)])
  func transportLeavesThatLeaveStagingAreRefused(
    label: String, redirectPart: Bool, dangling: Bool
  ) async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    let outside = try makeStaging()
    let outsideFile = outside.appendingPathComponent("victim.bin")
    try Data("UNTOUCHED".utf8).write(to: outsideFile)
    try await withStubs {
      let partURL = ManifestFetchTask.TransportLayout.partURL(
        in: staging, file: manifest.files[0], index: 0)
      try FileManager.default.createDirectory(
        at: partURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      let leaf = redirectPart ? partURL : URL(fileURLWithPath: partURL.path + ".resume.json")
      let target = dangling ? outside.appendingPathComponent("missing.json") : outsideFile
      try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: target)
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("\(label): a redirected transport leaf was used")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cacheRepairFailed, "\(label)")
        #expect(failure.detail == "unsafe_transport", "\(label)")
      }
      #expect(DeliveryStubProtocol.requests.isEmpty, "\(label)")
      #expect(try Data(contentsOf: outsideFile) == Data("UNTOUCHED".utf8), "\(label)")
      #expect(
        FileManager.default.fileExists(atPath: outside.appendingPathComponent("missing.json").path)
          == false, "\(label)")
    }
  }

  @Test func aWholeFilePartialThatCannotBeDeletedEndsThePartsFetch() async throws {
    // The preflight credits staged whole-file bytes because the parts path
    // deletes them first; if that deletion fails, nothing may be downloaded
    // beside them.
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try Data("0123".utf8).write(to: stagedFile(staging))
    try FileManager.default.createDirectory(
      at: transportRoot(staging), withIntermediateDirectories: true)
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: staging.path)
    defer {
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: staging.path)
    }
    try await withStubs {
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("a parts fetch ran beside an undeletable whole-file partial")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cacheRepairFailed)
        #expect(failure.detail == "transport_cleanup:\(Self.partsFile)")
      }
      #expect(DeliveryStubProtocol.requests.isEmpty)
      #expect(try Data(contentsOf: stagedFile(staging)) == Data("0123".utf8))
    }
  }

  @Test func aStagedFileThatLeadsOutsideStagingIsNeitherDeletedNorPublishedInto() async throws {
    // The parts path deletes the staged file and later moves the assembled
    // output onto it; both must refuse a path that resolves outside staging.
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    let outside = try makeStaging()
    let victim = outside.appendingPathComponent("victim.bin")
    try Data("UNTOUCHED".utf8).write(to: victim)
    try FileManager.default.createSymbolicLink(at: stagedFile(staging), withDestinationURL: victim)
    try await withStubs {
      do {
        _ = try await partsTask(manifest: manifest, staging: staging).run()
        Issue.record("a staged file that leads outside staging was used")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cacheRepairFailed)
        #expect(failure.detail == "unsafe_transport")
      }
      #expect(DeliveryStubProtocol.requests.isEmpty)
      #expect(try Data(contentsOf: victim) == Data("UNTOUCHED".utf8))
      #expect(
        try FileManager.default.destinationOfSymbolicLink(atPath: stagedFile(staging).path)
          == victim.path)
    }
  }

  @Test func aWholeFileDiskFailureDoesNotTryBackup() async throws {
    let manifest = try ManifestFixture.manifest(
      files: [("weights.bin", Self.partsContent, "weights.bin")])
    let staging = try makeStaging()
    let failovers = FailoverBox()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: "\(Self.mirrorBase)weights.bin",
        .init(
          status: 200, headers: [:], body: Data(),
          error: NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))))
      DeliveryStubProtocol.enqueue(
        url: "\(Self.backupBase)weights.bin", .init(status: 404, headers: [:], body: Data()))
      do {
        _ = try await task(
          manifest: manifest, staging: staging, onFailover: { failovers.record($0, $1, $2) }
        ).run()
        Issue.record("a whole-file disk failure completed the fetch")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .insufficientDisk)
      }
      #expect(failovers.all.isEmpty)
      #expect(
        DeliveryStubProtocol.requests == ["GET https://mirror.invalid.example/base/weights.bin"])
    }
  }

  @Test func aPartResumesMidwayWithARangeRequest() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
      let partial = try stagePart(manifest, staging: staging, index: 1, Data("56".utf8))
      let identity = ["etag": "\"p2\"", "contentLength": 5] as [String: Any]
      try JSONSerialization.data(withJSONObject: identity)
        .write(to: URL(fileURLWithPath: partial.path + ".resume.json"))
      let url = "\(Self.mirrorBase)\(Self.partsFile).part-2"
      DeliveryStubProtocol.enqueue(
        url: url,
        .init(status: 200, headers: ["Content-Length": "5", "ETag": "\"p2\""], body: Data()))
      DeliveryStubProtocol.enqueue(
        url: url, .init(status: 206, headers: ["Content-Length": "3"], body: Data("789".utf8)))
      let outcome = try await partsTask(manifest: manifest, staging: staging).run()
      #expect(outcome.bytesDownloaded == 3)
      #expect(DeliveryStubProtocol.seenRangeHeaders == ["bytes=2-"])
      #expect(try Data(contentsOf: stagedFile(staging)) == Self.partsContent)
    }
  }

  @Test func anInterruptedAssemblyRestartsFromZeroAndReusesVerifiedParts() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
      _ = try stagePart(manifest, staging: staging, index: 1, Data("56789".utf8))
      // A previous assembly died after writing more than the whole file.
      let assembling = ManifestFetchTask.TransportLayout.assemblyURL(
        in: staging, file: manifest.files[0])
      try Data("STALE-STALE-STALE".utf8).write(to: assembling)
      let outcome = try await partsTask(manifest: manifest, staging: staging).run()
      #expect(outcome.bytesDownloaded == 0)
      #expect(DeliveryStubProtocol.requests.isEmpty)
      #expect(try Data(contentsOf: stagedFile(staging)) == Self.partsContent)
      #expect(FileManager.default.fileExists(atPath: transportRoot(staging).path) == false)
    }
  }

  @Test func cancellingDuringAssemblyStopsWithoutFailoverOrStagedFile() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
      _ = try stagePart(manifest, staging: staging, index: 1, Data("56789".utf8))
      let fetch = partsTask(
        manifest: manifest, staging: staging,
        assemblyWrite: { handle, chunk in
          // Cancel at the real assembly step, then let the write land: the
          // next cooperative check must stop the assembly.
          withUnsafeCurrentTask { $0?.cancel() }
          try handle.write(contentsOf: chunk)
        })
      do {
        _ = try await Task { try await fetch.run() }.value
        Issue.record("a cancelled assembly completed the fetch")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cancelled)
      }
      #expect(DeliveryStubProtocol.requests.isEmpty, "cancellation must not reach the backup")
      #expect(FileManager.default.fileExists(atPath: stagedFile(staging).path) == false)
      let assembling = ManifestFetchTask.TransportLayout.assemblyURL(
        in: staging, file: manifest.files[0])
      #expect(FileManager.default.fileExists(atPath: assembling.path) == false)
    }
  }

  @Test func aFullDiskDuringAssemblyIsReportedAsInsufficientDisk() async throws {
    // Backup kept and answering 404: a local failure must stay local, with no
    // failover that would replace it with the backup's answer.
    let manifest = try Self.partsManifest(withBackup: true)
    let staging = try makeStaging()
    try await withStubs {
      _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
      _ = try stagePart(manifest, staging: staging, index: 1, Data("56789".utf8))
      DeliveryStubProtocol.enqueue(
        url: "\(Self.backupBase)\(Self.partsFile)", .init(status: 404, headers: [:], body: Data()))
      let fetch = partsTask(
        manifest: manifest, staging: staging,
        assemblyWrite: { _, _ in throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) })
      do {
        _ = try await fetch.run()
        Issue.record("a full disk completed the fetch")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .insufficientDisk)
      }
      #expect(DeliveryStubProtocol.requests.isEmpty)
      #expect(FileManager.default.fileExists(atPath: stagedFile(staging).path) == false)
    }
  }

  @Test func aVerifiedStagedWholeFileSkipsTransportAndAssembly() async throws {
    let manifest = try Self.partsManifest()
    let staging = try makeStaging()
    try await withStubs {
      try Self.partsContent.write(to: stagedFile(staging))
      let outcome = try await partsTask(manifest: manifest, staging: staging).run()
      #expect(outcome.bytesDownloaded == 0)
      #expect(DeliveryStubProtocol.requests.isEmpty)
      #expect(FileManager.default.fileExists(atPath: transportRoot(staging).path) == false)
    }
  }

  // MARK: Controller accounting for parts

  private func partsRegistration(
    _ manifest: DeliveryManifest
  ) throws -> DeliveryRegistration {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("parts-controller-\(UUID().uuidString)", isDirectory: true)
    let install = root.appendingPathComponent("install", isDirectory: true)
    let metadata = root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    return DeliveryRegistration(
      manifest: manifest, installDirectory: install, metadataDirectory: metadata)
  }

  private func freshDefaults() -> UserDefaults {
    let suite = "test.parts.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(suite)!
    defaults.removePersistentDomain(forName: suite)
    return defaults
  }

  @Test(
    "preflight counts the missing parts plus the whole assembly output",
    arguments: [(Int64(32), true), (Int64(33), false)])
  func preflightCountsPartsAndAssembly(available: Int64, refused: Bool) async throws {
    // 10-byte file, part 1 (5 bytes) already staged: (10 - 5) parts + 10
    // assembly = 15 bytes, x 2.2 headroom = 33. Literal, not derived.
    let manifest = try Self.partsManifest()
    let registration = try partsRegistration(manifest)
    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    try await withStubs {
      _ = try stagePart(manifest, staging: staging, index: 0, Data("01234".utf8))
      // Past preflight, both sources answer 404 at once (no retry backoff).
      DeliveryStubProtocol.enqueue(
        url: "\(Self.mirrorBase)\(Self.partsFile).part-2",
        .init(status: 404, headers: [:], body: Data()))
      DeliveryStubProtocol.enqueue(
        url: "\(Self.backupBase)\(Self.partsFile)", .init(status: 404, headers: [:], body: Data()))
      let controller = ModelDeliveryController(
        defaults: freshDefaults(), availableDiskBytes: { _ in available })
      let outcome = await controller.ensureModelAvailable(registration)
      guard case .failed(let failure) = outcome else {
        Issue.record("expected a failure (no stubs are served), got \(outcome)")
        return
      }
      if refused {
        #expect(failure.reason == .insufficientDisk)
        #expect(failure.detail == "preflight:33")
      } else {
        #expect(failure.reason == .source4xx, "accepted by preflight, then failed on the 404s")
      }
    }
  }

  @Test func unsafeStagingIsRefusedBeforeAnyStagedFileIsRead() async throws {
    // Staging is a link to a directory outside metadata, holding a full-size
    // parts file. The refusal must come first: with a 1-byte disk, an attempt
    // that read or budgeted staging first would report insufficient_disk.
    let manifest = try Self.partsManifest()
    let registration = try partsRegistration(manifest)
    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    let outside = try makeStaging()
    // Full-size but corrupt: the old order hashed it, found it corrupt and
    // budgeted a download a 1-byte disk refuses.
    try Data(repeating: 0, count: Self.partsContent.count)
      .write(to: outside.appendingPathComponent(Self.partsFile))
    try FileManager.default.createDirectory(
      at: staging.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: staging, withDestinationURL: outside)
    try await withStubs {
      let controller = ModelDeliveryController(
        defaults: freshDefaults(), availableDiskBytes: { _ in 1 })
      let outcome = await controller.ensureModelAvailable(registration)
      guard case .failed(let failure) = outcome else {
        Issue.record("expected a refusal, got \(outcome)")
        return
      }
      #expect(failure.reason == .cacheRepairFailed)
      #expect(failure.detail == "unsafe_staging:outside_metadata")
      #expect(DeliveryStubProtocol.requests.isEmpty)
    }
  }

  enum AssemblyHoldCase: CaseIterable, Sendable { case partsFirst, wholeFirst, partialWhole }

  @Test(arguments: AssemblyHoldCase.allCases)
  func theAssemblyReservationOutlivesNetworkProgress(_ holdCase: AssemblyHoldCase) async throws {
    // A: 10-byte parts file. When its network bytes reach the total, assembly
    // is still owed: 10 x 2.2 = 22 stays reserved. B: a 20-byte whole file needs
    // 44. Disk 60: B fits only if A's reservation dropped to zero.
    // Parts-first retains assembly space in the disk base.
    // Whole-first with verified parts already staged needs only the assembly
    // output; after failover, logical progress would erase that reservation
    // without the explicit floor. B needs 44 bytes; A must retain 22.
    // #5266 partial whole: both parts staged plus a 3-byte partial whole file.
    // Missing = 10 - 3 = 7 -> 15 reserved, under which B fits (45 free); the
    // acceptance hold must take the assembly output (22) instead.
    let manifestA = try Self.partsManifest()
    let regA = try partsRegistration(manifestA)
    let manifestB = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: [("other-model.bin", Data(repeating: 7, count: 20), "other-model.bin")],
        sources: [["id": "our_copy", "baseURL": "https://other.invalid.example/b/"]]
      ) { object in
        var identity = object["identity"] as! [String: Any]
        identity["family"] = "eg_one"
        identity["name"] = "fixture-b"
        object["identity"] = identity
      })
    let regB = try partsRegistration(manifestB)
    try await withStubs {
      let defaults = freshDefaults()
      let staging = ModelDeliveryController.stagingDirectoryURL(for: regA)
      switch holdCase {
      case .wholeFirst:
        defaults.set(
          "backup,our_copy", forKey: DeliveryFlags.key("sourceOrder", family: .parakeet))
        _ = try stagePart(manifestA, staging: staging, index: 0, Data("01234".utf8))
        _ = try stagePart(manifestA, staging: staging, index: 1, Data("56789".utf8))
        DeliveryStubProtocol.enqueue(
          url: "\(Self.backupBase)\(Self.partsFile)",
          .init(status: 404, headers: [:], body: Data()))
      case .partsFirst:
        servePart(1, Data("01234".utf8))
        servePart(2, Data("56789".utf8))
      case .partialWhole:
        _ = try stagePart(manifestA, staging: staging, index: 0, Data("01234".utf8))
        _ = try stagePart(manifestA, staging: staging, index: 1, Data("56789".utf8))
        try Data("012".utf8).write(to: stagedFile(staging))
      }
      let controller = ModelDeliveryController(defaults: defaults, availableDiskBytes: { _ in 60 })
      // Hold A inside assembly, after its network bytes landed, until B has
      // preflighted. The gate is the subject's own assembly step.
      let (gate, open) = AsyncStream<Void>.makeStream()
      await controller.setAssemblyWriteForTesting { handle, chunk in
        for await _ in gate { break }
        try handle.write(contentsOf: chunk)
      }
      let (networkDone, signal) = AsyncStream<Void>.makeStream()
      await controller.addStateObserver { identity, state in
        if identity == manifestA.identity, case .downloading(_, let written, let total) = state,
          written == total
        {
          signal.yield(())
        }
      }
      let a = Task { await controller.ensureModelAvailable(regA) }
      let reached = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
          for await _ in networkDone { return true }
          return false
        }
        group.addTask {
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounded signal wait
          return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        signal.finish()
        return result
      }
      guard reached else {
        open.finish()
        _ = await controller.cancel(manifestA.identity)
        _ = await a.value
        Issue.record("A never reported its network bytes complete")
        return
      }
      let b = await controller.ensureModelAvailable(regB)
      open.yield(())
      open.finish()
      let outcomeA = await a.value
      #expect(outcomeA == .admitted, "A finishes its assembly once released")
      guard case .failed(let failure) = b else {
        Issue.record("B got past preflight while A still owed its assembly: \(b)")
        return
      }
      #expect(failure.reason == .insufficientDisk)
      #expect(failure.detail == "preflight:44")
    }
  }
}

// MARK: - #5266 pooled whole-file jobs

extension ManifestFetchTaskTests {
  /// Records file-job witnesses and a marker, in arrival order.
  private final class JobLog: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) {
      lock.lock()
      lines.append(line)
      lock.unlock()
    }
    var all: [String] {
      lock.lock()
      defer { lock.unlock() }
      return lines
    }
  }

  private static func fileContent(_ name: String) -> Data { Data("content-of-\(name)".utf8) }

  /// #5266: the default two-source manifest (mirror, then upstream) under a
  /// URL path no other suite's `reset()` can clear.
  private static func scopedTwoSourceManifest(
    files: [(path: String, content: Data, component: String)]
  ) throws -> (manifest: DeliveryManifest, mirror: String, upstream: String) {
    let scope = "/scoped-\(UUID().uuidString)/"
    DeliveryStubProtocol.beginScope(pathPrefix: scope)
    let mirror = "https://mirror.invalid.example\(scope)"
    let upstream = "https://upstream.invalid.example\(scope)"
    let manifest = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: files,
        sources: [["id": "our_copy", "baseURL": mirror], ["id": "backup", "baseURL": upstream]]))
    return (manifest, mirror, upstream)
  }

  /// A one-source manifest of whole files (and, optionally, one two-part file
  /// the source serves as parts), rooted at a scope no other suite resets.
  private static func pooledManifest(
    names: [String], partsFile: Bool = false, servesParts: Bool = true
  ) throws -> (manifest: DeliveryManifest, base: String, scope: String) {
    let scope = "/pool-\(UUID().uuidString)/"
    let base = "https://mirror.invalid.example\(scope)"
    DeliveryStubProtocol.beginScope(pathPrefix: scope)
    var files = names.map { ($0, fileContent($0), $0) }
    if partsFile { files.append((Self.partsFile, Self.partsContent, Self.partsFile)) }
    let manifest = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: files, sources: [["id": "our_copy", "baseURL": base]]
      ) { object in
        guard partsFile else { return }
        var list = object["files"] as! [[String: Any]]
        let index = list.count - 1
        list[index]["parts"] = [Data("01234".utf8), Data("56789".utf8)].enumerated().map {
          [
            "path": "\(Self.partsFile).part-\($0.offset + 1)", "sizeBytes": $0.element.count,
            "sha256": ManifestFixture.sha256($0.element),
          ] as [String: Any]
        }
        object["files"] = list
        var sources = object["sources"] as! [[String: Any]]
        sources[0]["servesParts"] = servesParts
        object["sources"] = sources
      })
    return (manifest, base, scope)
  }

  private func serveWhole(
    _ name: String, base: String, gate: StubGate? = nil, hang: Bool = false
  ) {
    let body = Self.fileContent(name)
    DeliveryStubProtocol.enqueue(
      url: base + name,
      .init(
        status: 200, headers: ["Content-Length": String(body.count), "ETag": "\"\(name)\""],
        body: body, hangAfterBody: hang, gate: gate))
  }

  /// #5266: runs the gated steps of a pool test against a started fetch. A
  /// required step that fails cancels and drains the fetch before the error
  /// surfaces, so a scheduling regression fails at the gate's 5 s deadline and
  /// never waits for a network timeout.
  private func failFast<T: Sendable>(
    _ run: Task<T, Error>, beforeDrain: () -> Void = {}, _ steps: () async throws -> Void
  ) async throws {
    do {
      try await steps()
    } catch {
      run.cancel()
      // A test hold that cancellation cannot end is released before the drain.
      beforeDrain()
      _ = await run.result
      throw error
    }
  }

  private func pooledTask(
    manifest: DeliveryManifest, staging: URL, cap: Int, jobs: JobLog? = nil,
    progress: ProgressLog? = nil,
    backoffSleep: @escaping @Sendable (TimeInterval) async throws -> Void = { _ in },
    assemblyWrite: (@Sendable (FileHandle, Data) async throws -> Void)? = nil
  ) -> ManifestFetchTask {
    var fetch = ManifestFetchTask(
      manifest: manifest, stagingDirectory: staging, sources: manifest.sources,
      componentsToFetch: Set(manifest.files.map(\.component)), verifiedInPlaceBytes: 0,
      onProgress: { bytes, _ in progress?.append(bytes) }, onSourceFailover: { _, _, _ in },
      backoffSleep: backoffSleep, jitterFraction: { 1.0 })
    fetch.transferPath = .pooled
    fetch.maxConcurrentFiles = cap
    fetch.onFileJob = { file, phase in
      switch phase {
      case .started: jobs?.append("start:\(file)")
      case .ended(let result): jobs?.append("end:\(file):\(result)")
      }
    }
    if let assemblyWrite { fetch.assemblyWrite = assemblyWrite }
    return fetch
  }

  @Test func transferPathIsPooledOnlyForAFreshSingleSourceAttempt() throws {
    let one = try Self.pooledManifest(names: ["a.bin"]).manifest
    let two = try ManifestFixture.manifest(files: [ManifestFixture.smallFiles[2]])
    let root = try makeStaging()
    let fm = FileManager.default
    func path(_ manifest: DeliveryManifest, _ staging: URL, donor: URL? = nil, effective: Int = 1)
      -> ManifestFetchTask.TransferPath
    {
      ManifestFetchTask.transferPath(
        manifest: manifest, effectiveSources: Array(manifest.sources.prefix(effective)),
        donorDirectory: donor, staging: staging)
    }
    let absent = root.appendingPathComponent("absent")
    #expect(path(one, absent) == .pooled)
    #expect(!fm.fileExists(atPath: absent.path), "the decision writes nothing")
    let empty = root.appendingPathComponent("empty")
    try fm.createDirectory(at: empty, withIntermediateDirectories: true)
    #expect(path(one, empty) == .pooled)

    let (unicode, _, _) = try Self.pooledManifest(names: ["\u{3C3}.bin", "b.bin"])
    #expect(
      ManifestFetchTask.transferPath(
        manifest: unicode, effectiveSources: unicode.sources, donorDirectory: nil,
        staging: absent) == .serial, "a non-ASCII install name keeps the serial path")
    #expect(path(two, absent, effective: 1) == .serial, "two declared, one effective")
    #expect(path(two, absent, effective: 2) == .serial)
    #expect(path(one, absent, donor: root.appendingPathComponent("donor")) == .serial)
    let sidecar = root.appendingPathComponent("sidecar")
    try fm.createDirectory(at: sidecar, withIntermediateDirectories: true)
    try Data("{}".utf8).write(to: sidecar.appendingPathComponent("a.bin.resume.json"))
    #expect(path(one, sidecar) == .serial, "inherited sidecar")
    let hidden = root.appendingPathComponent("hidden")
    try fm.createDirectory(at: hidden, withIntermediateDirectories: true)
    try Data().write(to: hidden.appendingPathComponent(".DS_Store"))
    #expect(path(one, hidden) == .serial, "a hidden entry is still an entry")
    let file = root.appendingPathComponent("file")
    try Data("x".utf8).write(to: file)
    #expect(path(one, file) == .serial, "not a directory")
    let link = root.appendingPathComponent("link")
    try fm.createSymbolicLink(at: link, withDestinationURL: empty)
    #expect(path(one, link) == .serial, "a link to an empty directory is not confirmed fresh")
  }

  @Test func aPooledInventoryCollisionRefusesBeforeAnyStagingWrite() async throws {
    func collision(_ paths: [String], insensitive: Bool = true) -> String? {
      ManifestFetchTask.inventoryCollision(installPaths: paths, caseInsensitive: insensitive)
    }
    #expect(collision(["Foo.bin", "foo.bin"]) == "staging_inventory:collision")
    #expect(collision(["Foo.bin", "foo.bin"], insensitive: false) == nil)
    #expect(collision(["a", "a/b"]) == "staging_inventory:collision", "a leaf is a parent")
    #expect(collision(["x", "x.resume.json"]) == "staging_inventory:collision", "a sidecar")
    #expect(
      collision(["caf\u{E9}.bin", "cafe\u{301}.bin"], insensitive: false)
        == "staging_inventory:collision", "one name in two Unicode forms")
    #expect(collision([".ew-transport"]) == "staging_inventory:collision")
    #expect(collision([".EW-Transport/x"]) == "staging_inventory:collision", "under the root")
    #expect(collision(["../x"]) == "staging_inventory:invalid_path")
    #expect(
      collision(["A/b", "a/c"]) == "staging_inventory:collision",
      "two spellings of one root are promoted as two roots")
    #expect(collision(["A/b", "a/c"], insensitive: false) == nil)
    #expect(collision(["X/A/b", "X/a/c", "d"]) == nil, "parents inside one root may be shared")
    #expect(collision(["\u{3C3}.bin", "\u{3C2}.bin"]) == "staging_inventory:collision", "σ and ς")
    #expect(collision(["\u{3C3}.bin", "\u{3C2}.bin"], insensitive: false) == nil)
    #expect(collision(["\u{DF}.bin", "SS.bin"]) == "staging_inventory:collision", "ß and SS")
    #expect(collision(["\u{130}.bin", "i.bin"]) == nil, "İ and i are two names")

    // The volume decides: on this test volume, the inventory must call two names
    // one file exactly when the filesystem resolves them to one file.
    let probe = TestTemporaryDirectory.url
      .appendingPathComponent("names-\(UUID().uuidString)", isDirectory: true)
    let insensitive = try #require(ManifestFetchTask.volumeIsCaseInsensitive(at: probe))
    for (index, pair) in [
      ("\u{3C3}", "\u{3C2}"), ("\u{DF}", "SS"), ("\u{130}", "i"), ("A", "a"),
      ("caf\u{E9}", "cafe\u{301}"),
    ].enumerated() {
      let folder = probe.appendingPathComponent("p\(index)", isDirectory: true)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      try Data().write(to: folder.appendingPathComponent(pair.0))
      let sameFile = FileManager.default.fileExists(
        atPath: folder.appendingPathComponent(pair.1).path)
      #expect(
        (collision([pair.0, pair.1], insensitive: insensitive) != nil) == sameFile,
        "\(pair.0) vs \(pair.1): the filesystem says same file = \(sameFile)")
    }

    // Through the pooled run: a collision on any volume, refused before staging exists.
    let (manifest, base, scope) = try Self.pooledManifest(names: ["x", "x.resume.json"])
    let staging = TestTemporaryDirectory.url.appendingPathComponent("pool-\(UUID().uuidString)")
    await withStubs {
      do {
        _ = try await pooledTask(manifest: manifest, staging: staging, cap: 4).run()
        Issue.record("expected an inventory refusal")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cacheRepairFailed)
        #expect(failure.detail == "staging_inventory:collision")
      } catch {
        Issue.record("unexpected error: \(error)")
      }
      #expect(!FileManager.default.fileExists(atPath: staging.path), "nothing written")
      #expect(DeliveryStubProtocol.requests(in: scope).isEmpty)
    }
  }

  @Test func theParkedBatchIsTheCapAndOneReleaseRefillsOneSlotInManifestOrder() async throws {
    let names = ["a.bin", "b.bin", "c.bin", "d.bin"]
    let (manifest, base, scope) = try Self.pooledManifest(names: names)
        let staging = try makeStaging()
    let gate = StubGate(parks: true)
    let progress = ProgressLog()
    try await withStubs {
      for name in names { serveWhole(name, base: base, gate: gate) }
      let fetch = pooledTask(manifest: manifest, staging: staging, cap: 2, progress: progress)
      let run = Task { try await fetch.run() }
      try await failFast(run) {
        try #require(await gate.wait { $0.started.count >= 2 }, "the first batch never arrived")
        #expect(Set(gate.snapshot.started) == [scope + "a.bin", scope + "b.bin"])
        try #require(gate.release(path: scope + "a.bin"))
        try #require(await gate.wait { $0.started.count >= 3 }, "no refill after one success")
        #expect(gate.snapshot.started.count == 3, "one success refills one slot")
        #expect(gate.snapshot.started.last == scope + "c.bin", "refill follows manifest order")
        for name in ["b.bin", "c.bin"] { try #require(gate.release(path: scope + name)) }
        try #require(await gate.wait { $0.started.count == 4 })
        try #require(gate.release(path: scope + "d.bin"))
      }
      let outcome = try await run.value
      #expect(outcome.sourcesUsed == 1)
      #expect(outcome.finalSourceID == "our_copy")
      let total = names.reduce(Int64(0)) { $0 + Int64(Self.fileContent($1).count) }
      #expect(outcome.transfer.acceptedBytes == total)
      for name in names {
        #expect(try Data(contentsOf: staging.appendingPathComponent(name)) == Self.fileContent(name))
      }
      let values = progress.all
      #expect(values == values.sorted(), "pooled display never moves backward")
      #expect(values.last == total && values.allSatisfy { $0 <= total })
    }
  }

  /// #5266 §3.5: attempt_completed carries the configured cap (a number, also
  /// on a serial attempt) and the same resumed value attempt_started carried.
  @Test func theCompletionCarriesTheConfiguredCapAndTheStartedResumedValue() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("pool-speed-\(UUID().uuidString)", isDirectory: true)
    let install = root.appendingPathComponent("install", isDirectory: true)
    let metadata = root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    let (manifest, base, _) = try Self.pooledManifest(names: ["a.bin", "b.bin"])
    let registration = DeliveryRegistration(
      manifest: manifest, installDirectory: install, metadataDirectory: metadata)
    let suiteName = "test.pool-speed.\(UUID().uuidString)"
    let capKey = DeliveryFlags.key("maxConcurrentFiles", family: manifest.identity.family)
    // A second handle on the same store: the controller owns its own handle.
    let writer = TestDefaults.suite(suiteName)!
    // Cap 1 runs a.bin before b.bin, so a.bin is staged when b.bin fails.
    writer.set(1, forKey: capKey)
    let controller = ModelDeliveryController(
      defaults: TestDefaults.suite(suiteName)!, availableDiskBytes: { _ in .max })
    final class Events: @unchecked Sendable {
      private let lock = NSLock()
      private var list: [DeliveryEvent] = []
      func append(_ event: DeliveryEvent) { lock.withLock { list.append(event) } }
      var all: [DeliveryEvent] { lock.withLock { list } }
    }
    let events = Events()
    await controller.addEventObserver { _, event in events.append(event) }
    try await withStubs {
      serveWhole("a.bin", base: base)
      DeliveryStubProtocol.enqueue(
        url: base + "b.bin", .init(status: 404, headers: [:], body: Data()))
      let first = await controller.ensureModelAvailable(registration)
      guard case .failed = first else {
        Issue.record("the first attempt did not fail: \(first)")
        return
      }
      serveWhole("b.bin", base: base)
      // The serial retry runs one job at a time, but must report the cap it read.
      writer.set(2, forKey: capKey)
      let second = await controller.ensureModelAvailable(registration)
      guard case .admitted = second else {
        Issue.record("the second attempt did not admit: \(second)")
        return
      }
    }
    let started = events.all.compactMap { event -> Bool? in
      guard case .attemptStarted(let resumed) = event else { return nil }
      return resumed
    }
    let completed = events.all.compactMap { event -> AttemptSpeed? in
      guard case .attemptCompleted(_, _, _, _, _, let speed) = event else { return nil }
      return speed
    }
    #expect(started == [false, true])
    #expect(completed.map(\.resumed) == [true], "completed must reuse the started value")
    #expect(completed.map(\.parallelFiles) == [2], "the configured cap, on a serial attempt")
  }

  @Test func aPooledJobReportsProgressBeforeItsFileCompletes() async throws {
    // #5266: one 9 MiB file in a cap-4 pool. Each pooled job reports every
    // 16 MiB / cap, so the bar moves before the file ends; at a flat 16 MiB a
    // large file reports only at its end, and four large files sharing one
    // link would leave Setup's bar still for the whole stride. The server
    // sends 5 MiB in 1 MiB slices and then stalls, so the only progress that
    // can appear is a mid-file report.
    let content = Data(repeating: 9, count: 9 << 20)
    let total = Int64(content.count)
    let scope = "/pool-\(UUID().uuidString)/"
    let base = "https://mirror.invalid.example\(scope)"
    DeliveryStubProtocol.beginScope(pathPrefix: scope)
    let manifest = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: [("big.bin", content, "big.bin")], sources: [["id": "our_copy", "baseURL": base]]))
    let staging = try makeStaging()
    let midFile = AsyncHold()
    let progress = ProgressLog { value in
      if value > 0 && value < total { Task { await midFile.pass() } }
    }
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: base + "big.bin",
        .init(
          status: 200, headers: ["Content-Length": String(content.count)],
          body: content.prefix(5 << 20), hangAfterBody: true, sliceSize: 1 << 20))
      let fetch = pooledTask(manifest: manifest, staging: staging, cap: 4, progress: progress)
      let run = Task { try await fetch.run() }
      try await failFast(run, beforeDrain: { midFile.release() }) {
        #expect(
          await midFile.waitEntered(), "no progress before the file completed: \(progress.all)")
      }
      run.cancel()
      midFile.release()
      _ = await run.result
    }
  }

  @Test func capOneRunsOneJobAtATimeInManifestOrder() async throws {
    let names = ["a.bin", "b.bin", "c.bin"]
    let (manifest, base, _) = try Self.pooledManifest(names: names)
    let staging = try makeStaging()
    let jobs = JobLog()
    try await withStubs {
      for name in names { serveWhole(name, base: base) }
      _ = try await pooledTask(manifest: manifest, staging: staging, cap: 1, jobs: jobs).run()
      #expect(
        jobs.all == names.flatMap { ["start:\($0)", "end:\($0):verified"] },
        "cap 1 is one job at a time, in manifest order")
    }
  }

  @Test func theFirstFailureStandsAndCancelsItsSiblings() async throws {
    let (manifest, base, scope) = try Self.pooledManifest(names: ["a.bin", "b.bin"])
    let staging = try makeStaging()
    let gate = StubGate(parks: true)
    let jobs = JobLog()
    try await withStubs {
      DeliveryStubProtocol.enqueue(
        url: base + "a.bin", .init(status: 404, headers: [:], body: Data(), gate: gate))
      serveWhole("b.bin", base: base, gate: gate)
      let fetch = pooledTask(manifest: manifest, staging: staging, cap: 2, jobs: jobs)
      let run = Task { try await fetch.run() }
      try await failFast(run) {
        try #require(await gate.wait { $0.parked.count == 2 })
        try #require(gate.release(path: scope + "a.bin"))
      }
      do {
        _ = try await run.value
        Issue.record("expected the first failure")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .source4xx)
        #expect(failure.detail == "http_404")
      } catch {
        Issue.record("unexpected error: \(error)")
      }
      #expect(jobs.all.contains("end:b.bin:cancelled"), "the sibling was cancelled and drained")
      #expect(gate.snapshot.stopped == [scope + "b.bin"])
    }
  }

  @Test func aDiskFullReportedDuringTheDrainReplacesTheFirstFailure() {
    // The rule, from literal inputs.
    let notFound = DeliveryFailure(reason: .source4xx, detail: "http_404")
    let diskFull = DeliveryFailure(reason: .insufficientDisk, detail: "write_640")
    let cancelled = DeliveryFailure(reason: .cancelled)
    var verdict = ManifestFetchTask.PoolVerdict()
    verdict.observe(cancelled)
    #expect(!verdict.stopped, "a cancellation is never the first failure")
    verdict.observe(notFound)
    verdict.observe(DeliveryFailure(reason: .source5xx, detail: "http_503"))
    #expect(verdict.terminal == notFound, "a later ordinary failure does not replace the first")
    verdict.observe(diskFull)
    #expect(verdict.terminal == diskFull)
    var diskFirst = ManifestFetchTask.PoolVerdict()
    diskFirst.observe(diskFull)
    diskFirst.observe(DeliveryFailure(reason: .insufficientDisk, detail: "write_other"))
    #expect(diskFirst.terminal == diskFull, "the first disk-full stands")

    // Not driven through the pool with stubs: after a cancel, URLSession reports
    // its own cancellation whatever a stopped URLProtocol says, so a stub cannot
    // make a drained job report disk-full. The pool feeds every child result
    // through this one verdict.
  }

  @Test func aRetryAfterOverTenSecondsEndsThePooledJob() async throws {
    let (manifest, base, scope) = try Self.pooledManifest(names: ["a.bin"])
    let staging = try makeStaging()
    let sleeps = DelayBox()
    await withStubs {
      DeliveryStubProtocol.enqueue(
        url: base + "a.bin", .init(status: 503, headers: ["Retry-After": "30"], body: Data()))
      let fetch = pooledTask(
        manifest: manifest, staging: staging, cap: 4, backoffSleep: { sleeps.record($0) })
      do {
        _ = try await fetch.run()
        Issue.record("expected the job to end")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .source5xx)
      } catch {
        Issue.record("unexpected error: \(error)")
      }
      #expect(sleeps.all.isEmpty, "a delay over 10 s is never waited")
      #expect(DeliveryStubProtocol.requests(in: scope).count == 1)
    }
  }

  @Test func cancelDrainsEveryStartedJobBeforeTheAttemptReturns() async throws {
    let (manifest, base, _) = try Self.pooledManifest(names: ["a.bin", "b.bin", "c.bin"])
    let staging = try makeStaging()
    let gate = StubGate(parks: false)
    let jobs = JobLog()
    try await withStubs {
      // a and b deliver their bodies, then hang inside the writer.
      serveWhole("a.bin", base: base, gate: gate, hang: true)
      serveWhole("b.bin", base: base, gate: gate, hang: true)
      serveWhole("c.bin", base: base, gate: gate)
      let fetch = pooledTask(manifest: manifest, staging: staging, cap: 2, jobs: jobs)
      let run = Task { try await fetch.run() }
      try await failFast(run) {
        try #require(await gate.wait { $0.started.count == 2 })
      }
      run.cancel()
      let result = await run.result
      jobs.append("returned")
      if case .failure(let failure as DeliveryFailure) = result {
        #expect(failure.reason == .cancelled)
      } else {
        Issue.record("expected a cancelled attempt, got \(result)")
      }
      let lines = jobs.all
      #expect(lines.last == "returned")
      #expect(
        Set(lines.dropLast()) == [
          "start:a.bin", "start:b.bin", "end:a.bin:cancelled", "end:b.bin:cancelled",
        ], "every started job ended (its writer closed) before the attempt returned")
      #expect(!lines.contains("start:c.bin"), "no new work after cancel")
    }
  }

  @Test func aMixedAttemptPoolsWholeFilesThenAssemblesPartsSerially() async throws {
    let (manifest, base, scope) = try Self.pooledManifest(names: ["a.bin", "b.bin"], partsFile: true)
        let staging = try makeStaging()
    let gate = StubGate(parks: true)
    let hold = AsyncHold()
    let progress = ProgressLog()
    try await withStubs {
      serveWhole("a.bin", base: base, gate: gate)
      serveWhole("b.bin", base: base)
      servePart(1, Data("01234".utf8), baseURL: base)
      servePart(2, Data("56789".utf8), baseURL: base)
      let fetch = pooledTask(
        manifest: manifest, staging: staging, cap: 4, progress: progress,
        assemblyWrite: { handle, chunk in
          await hold.pass()
          try handle.write(contentsOf: chunk)
        })
      let run = Task { try await fetch.run() }
      // A failed step releases the assembly hold before the drain, so a parts
      // phase that started early cannot park the drain there.
      try await failFast(run, beforeDrain: { hold.release() }) {
        try #require(await gate.wait { $0.parked == [scope + "a.bin"] })
        #expect(
          !DeliveryStubProtocol.requests(in: scope).contains { $0.contains(".part-") },
          "no part starts while a whole-file job is unverified")
        try #require(gate.release(path: scope + "a.bin"))
        try #require(await hold.waitEntered(), "assembly never started")
        #expect(
          progress.all.max() == manifest.totalBytes, "the bar is full while assembly runs")
      }
      hold.release()
      let outcome = try await run.value
      #expect(outcome.sourcesUsed == 1)
      #expect(progress.all.allSatisfy { $0 <= manifest.totalBytes })
      #expect(!FileManager.default.fileExists(atPath: transportRoot(staging).path))
      let install = staging.deletingLastPathComponent().appendingPathComponent(
        "pool-install-\(UUID().uuidString)")
      let metadata = staging.deletingLastPathComponent().appendingPathComponent(
        "pool-metadata-\(UUID().uuidString)")
      let admission = CacheAdmission(
        manifest: manifest, installDirectory: install, metadataDirectory: metadata)
      try admission.promoteAndAdmit(
        stagedComponents: Set(manifest.files.map(\.component)), stagingDirectory: staging,
        untouchedComponents: [])
      #expect(admission.isAdmitted())
      #expect(
        try Data(contentsOf: install.appendingPathComponent(Self.partsFile)) == Self.partsContent)
    }
  }

  @Test func aJobCancelledOnItsOwnNeverPassesAsAVerifiedFile() async throws {
    // a's request ends cancelled while the attempt itself is not cancelled; b
    // verifies. Every job was already scheduled, so only a positive count of
    // verified files can refuse success here.
    let (manifest, base, _) = try Self.pooledManifest(names: ["a.bin", "b.bin"])
    let staging = try makeStaging()
    await withStubs {
      DeliveryStubProtocol.enqueue(
        url: base + "a.bin",
        .init(status: 200, headers: [:], body: Data(), error: URLError(.cancelled)))
      serveWhole("b.bin", base: base)
      do {
        _ = try await pooledTask(manifest: manifest, staging: staging, cap: 2).run()
        Issue.record("an unverified file must not pass")
      } catch let failure as DeliveryFailure {
        #expect(failure.reason == .cancelled)
      } catch {
        Issue.record("unexpected error: \(error)")
      }
    }
  }

  @Test func aFileDeclaringPartsStaysSerialEvenWhenServedWhole() async throws {
    let (manifest, base, scope) = try Self.pooledManifest(
      names: ["a.bin"], partsFile: true, servesParts: false)
    let staging = try makeStaging()
    let gate = StubGate(parks: true)
    try await withStubs {
      serveWhole("a.bin", base: base, gate: gate)
      DeliveryStubProtocol.enqueue(
        url: base + Self.partsFile,
        .init(
          status: 200, headers: ["Content-Length": String(Self.partsContent.count)],
          body: Self.partsContent))
      let run = Task { try await pooledTask(manifest: manifest, staging: staging, cap: 4).run() }
      try await failFast(run) {
        try #require(await gate.wait { $0.parked == [scope + "a.bin"] })
        #expect(
          DeliveryStubProtocol.requests(in: scope) == ["GET \(base)a.bin"],
          "the parts-declared file waits for the pool even though it is served whole")
        try #require(gate.release(path: scope + "a.bin"))
      }
      _ = try await run.value
      #expect(
        try Data(contentsOf: staging.appendingPathComponent(Self.partsFile)) == Self.partsContent)
    }
  }

  #if DEBUG
    @Test func aSuccessorWaitsForEveryPooledWriterToCloseBeforeTouchingStaging() async throws {
      let root = TestTemporaryDirectory.url
        .appendingPathComponent("pool-successor-\(UUID().uuidString)", isDirectory: true)
      let install = root.appendingPathComponent("install", isDirectory: true)
      let metadata = root.appendingPathComponent("metadata", isDirectory: true)
      try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
      let (manifest, base, _) = try Self.pooledManifest(names: ["a.bin", "b.bin"])
      let registration = DeliveryRegistration(
        manifest: manifest, installDirectory: install, metadataDirectory: metadata)
      let identity = manifest.identity
      let controller = ModelDeliveryController(
        defaults: TestDefaults.suite("test.pool-successor.\(UUID().uuidString)")!,
        availableDiskBytes: { _ in .max })
      actor Lines {
        var all: [String] = []
        func record(_ line: String) { all.append(line) }
      }
      let lines = Lines()
      // The sink signals when b.bin's job ends verified.
      let bVerified = AsyncHold()
      await controller.setDeliveryLogSinkForTesting { line in
        await lines.record(line)
        if line.hasSuffix("file=b.bin result=verified") { Task { await bVerified.pass() } }
      }
      // a's first answer is a transient 503; its retry wait does not end on
      // cancel, so a's job stays inside the draining pool until released.
      let retryWait = AsyncHold()
      await controller.setBackoffSleepForTesting { _ in await retryWait.pass() }
      let checks = JobLog()
      let draining = AsyncHold()
      let decided = AsyncHold()
      try await withStubs {
        DeliveryStubProtocol.enqueue(
          url: base + "a.bin", .init(status: 503, headers: [:], body: Data()))
        serveWhole("b.bin", base: base)
        serveWhole("a.bin", base: base)  // the successor's request
        let first = Task { await controller.ensureModelAvailable(registration) }
        #expect(await retryWait.waitEntered(), "a never reached its retry wait")
        // b must be verified before the cancel, so the successor needs only a.
        let bEnded = await bVerified.waitEntered()
        bVerified.release()
        guard bEnded else {
          Issue.record("b never verified before the cancel")
          retryWait.release()
          await controller.cancel(identity)
          _ = await first.value
          return
        }
        await controller.setBeforeExistingCacheValidationForTesting {
          checks.append("successor entered the step before staging")
          await controller.flushDeliveryLogsForTesting()
          let ended = await lines.all.filter { $0.contains("file job ended") }
          checks.append("successor reached staging after \(ended.count) ended jobs")
        }
        await controller.setAfterMovedToDrainingForTesting { Task { await draining.pass() } }
        let cancel = Task { await controller.cancel(identity) }
        #expect(await draining.waitEntered(), "the predecessor never moved to draining")
        draining.release()
        let successor = Task {
          await controller.ensureModelAvailable(registration) { _ in
            Task { await decided.pass() }
          }
        }
        #expect(await decided.waitEntered(), "the successor never entered the controller")
        decided.release()
        // The successor entered while a's job is still held in the drain (its
        // retry wait is not released yet): it must not have reached the step
        // before staging.
        #expect(checks.all.isEmpty, "the successor ran ahead of a live pooled job")
        retryWait.release()
        _ = await cancel.value
        _ = await first.value
        let outcome = await successor.value
        guard case .admitted = outcome else {
          Issue.record("the successor did not admit: \(outcome)")
          return
        }
        #expect(
          checks.all == [
            "successor entered the step before staging",
            "successor reached staging after 2 ended jobs",
          ])
        #expect(await lines.all.contains { $0.hasSuffix("file=a.bin result=cancelled") })
      }
    }
  #endif
}
