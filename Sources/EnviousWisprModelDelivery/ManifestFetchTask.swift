import CryptoKit
import EnviousWisprCore
import Foundation

/// One delivery attempt: fetch every file of the manifest's fetch list into
/// staging, per-file resume + ordered source failover, streaming SHA-256 per
/// file BEFORE any promotion (contract invariants 1, 5, 6, 7). Runs as the
/// identity's single active task under the controller's one-writer regime
/// (D4 §2); all state here is task-local.
struct ManifestFetchTask {
  struct Outcome {
    let sourcesUsed: Int
    let finalSourceID: String
    let bytesDownloaded: Int64
    /// #5266: what this attempt's GETs observed about the link (§3.5).
    let transfer: TransferSummary
  }

  /// #5266 (plan §3.5, D3 §4): the attempt's link observations, reduced to
  /// the values the completion event reports. Unknown values are nil, never
  /// defaulted.
  struct TransferSummary: Sendable, Equatable {
    /// Bytes accepted by file writers during this attempt, partials from failed
    /// requests included, bytes present before it excluded. Separate from the
    /// legacy `bytesDownloaded` counter, whose accounting is unchanged.
    let acceptedBytes: Int64
    /// `acceptedBytes` over the monotonic interval from the first GET start to
    /// the last body byte; nil without accepted bytes or a positive interval.
    let bytesPerSecond: Double?
    /// Most common network protocol over the GET transactions; ties go to the
    /// latest transaction by its own fetch start time. A transaction without
    /// one falls back to GET launch order and its position inside that GET
    /// (and sorts before timed ones), never to the order the GETs completed in.
    let httpProtocol: String?
    /// Medians over non-reused GET transactions with valid dates.
    let connectMilliseconds: Double?
    let firstByteMilliseconds: Double?
    /// Colo of the earliest accepted artifact response whose transfer succeeded.
    let edgeColo: String?

    static func make(from observations: [ChunkAppendDelegate.Observation]) -> TransferSummary {
      let accepted = observations.reduce(Int64(0)) { $0 + $1.acceptedBytes }
      var rate: Double?
      if accepted > 0, let start = observations.compactMap(\.requestStartedAt).min(),
        let end = observations.compactMap(\.lastBodyByteAt).max()
      {
        let interval = start.duration(to: end)
        let seconds =
          Double(interval.components.seconds) + Double(interval.components.attoseconds) / 1e18
        if seconds > 0 { rate = Double(accepted) / seconds }
      }
      // Stable sort by launch time; a GET that never launched (nil) sorts first.
      let launchOrdered = observations.enumerated().sorted { lhs, rhs in
        switch (lhs.element.requestStartedAt, rhs.element.requestStartedAt) {
        case (let l?, let r?) where l != r: return l < r
        case (nil, _?): return true
        case (_?, nil): return false
        default: return lhs.offset < rhs.offset
        }
      }.map(\.element)
      let transactions = launchOrdered.flatMap(\.transactions).enumerated().sorted {
        lhs, rhs in
        switch (lhs.element.startedAt, rhs.element.startedAt) {
        case (let l?, let r?) where l != r: return l < r
        case (nil, _?): return true
        case (_?, nil): return false
        default: return lhs.offset < rhs.offset
        }
      }.map(\.element)
      var counts: [String: Int] = [:]
      var latest: [String: Int] = [:]
      for (index, name) in transactions.enumerated().compactMap({ pair in
        pair.element.protocolName.map { (pair.offset, $0) }
      }) {
        counts[name, default: 0] += 1
        latest[name] = index
      }
      let httpProtocol = counts.max { lhs, rhs in
        lhs.value != rhs.value ? lhs.value < rhs.value : latest[lhs.key]! < latest[rhs.key]!
      }?.key
      let fresh = transactions.filter { !$0.reusedConnection }
      let colo =
        observations
        .filter { $0.transferSucceeded && $0.acceptedResponseAt != nil }
        .min { $0.acceptedResponseAt! < $1.acceptedResponseAt! }?
        .edgeColo
      return TransferSummary(
        acceptedBytes: accepted, bytesPerSecond: rate, httpProtocol: httpProtocol,
        connectMilliseconds: median(fresh.compactMap(\.connectMilliseconds)),
        firstByteMilliseconds: median(fresh.compactMap(\.firstByteMilliseconds)),
        edgeColo: colo)
    }

    private static func median(_ values: [Double]) -> Double? {
      guard !values.isEmpty else { return nil }
      let sorted = values.sorted()
      let middle = sorted.count / 2
      return sorted.count.isMultiple(of: 2)
        ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
  }

  /// #5266: collects one observation per GET, exactly once, from every path
  /// that issues one (whole files, parts, retries, failover). A lock rather
  /// than `inout` state so the concurrent file jobs of a later chunk can share
  /// it.
  final class TransferRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var observations: [ChunkAppendDelegate.Observation] = []

    func record(_ observation: ChunkAppendDelegate.Observation) {
      lock.lock()
      observations.append(observation)
      lock.unlock()
    }

    /// Marks a recorded GET's transfer succeeded once its object verified.
    func confirm(_ id: UUID) {
      lock.lock()
      if let index = observations.firstIndex(where: { $0.id == id }) {
        observations[index].transferSucceeded = true
      }
      lock.unlock()
    }

    func summary() -> TransferSummary {
      lock.lock()
      defer { lock.unlock() }
      return TransferSummary.make(from: observations)
    }
  }

  /// Recorded at download start per FILE; a changed remote object invalidates
  /// that file's resume (EG-1 `ResumeIdentity`, per-file generalized).
  struct ResumeIdentity: Codable {
    let etag: String?
    let contentLength: Int64?
  }

  /// #5266 (plan §3.1): how an attempt transfers its files, decided once by the
  /// controller after the staging containment check (`transferPath(...)`).
  enum TransferPath: Sendable, Equatable {
    /// Today's ordered, failover-capable loop, one file at a time.
    case serial
    /// Whole files as a bounded pool of concurrent jobs, then any files with
    /// parts on the serial path in the same attempt.
    case pooled
  }

  /// #5266: a pooled file job's local-log witness, named by the file's relative
  /// install path. `ended` carries `verified`, `cancelled` or `failed:<class>`.
  enum FileJobPhase: Sendable, Equatable {
    case started
    case ended(String)
  }

  /// #5266 (plan §3.1): the pooled path only when every condition is confirmed:
  /// one declared source, one effective source, no registered donor, fresh
  /// staging, and ASCII install names that stay distinct. Anything unknown is
  /// serial. Read-only.
  static func transferPath(
    manifest: DeliveryManifest, effectiveSources: [DeliveryManifest.Source],
    donorDirectory: URL?, staging: URL
  ) -> TransferPath {
    guard manifest.sources.count == 1, effectiveSources.count == 1, donorDirectory == nil,
      stagingIsFresh(staging) == true,
      // Name equivalence on a case-insensitive volume is only certain for
      // ASCII; any other install name keeps today's serial path, where no two
      // jobs write at once.
      (manifest.files + manifest.optionalFiles).allSatisfy({
        $0.resolvedInstallPath.unicodeScalars.allSatisfy(\.isASCII)
      }),
      namesAreDistinct((manifest.files + manifest.optionalFiles).map(\.resolvedInstallPath))
    else { return .serial }
    return .pooled
  }

  /// True when staging is confirmed absent, or is a real directory confirmed
  /// empty, hidden entries included; false when it holds anything; nil when
  /// neither can be established. Staged byte totals and the `resumed` flag are
  /// not evidence of emptiness.
  static func stagingIsFresh(_ staging: URL) -> Bool? {
    switch PathSafety.reachability(of: staging) {
    case .absent?: return true
    case .unreadable?, .indeterminate?: return nil
    case nil: break
    }
    guard
      let values = try? staging.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
      values.isDirectory == true, values.isSymbolicLink != true,
      let entries = try? FileManager.default.contentsOfDirectory(atPath: staging.path)
    else { return nil }
    return entries.isEmpty
  }

  /// #5266 (plan §3.1): true when the install leaves, their resume sidecars and
  /// their shared parents stay distinct when case is ignored, no two top-level
  /// roots differ only in case, and nothing sits at or under the transport
  /// root. Only ASCII names reach it, so `lowercased()` is exact. A clash keeps
  /// the serial path, which writes one file at a time. Creates nothing.
  static func namesAreDistinct(_ installPaths: [String]) -> Bool {
    let transportRoot = TransportLayout.rootName.lowercased()
    var parents: Set<String> = []
    var leaves: Set<String> = []
    var roots: [String: String] = [:]
    for path in installPaths {
      let pieces = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      let root = pieces[0]
      guard !pieces.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
        root.lowercased() != transportRoot, roots[root.lowercased(), default: root] == root
      else { return false }
      roots[root.lowercased()] = root
      for depth in 1..<max(1, pieces.count) {
        parents.insert(pieces[0..<depth].joined(separator: "/").lowercased())
      }
      for leaf in [path, path + ".resume.json"] {
        guard leaves.insert(leaf.lowercased()).inserted else { return false }
      }
    }
    return leaves.isDisjoint(with: parents)
  }

  /// #5266 (plan §3.1): the pooled attempt's terminal choice. The first observed
  /// non-cancellation failure stops refills; an `insufficient_disk` reported
  /// later, during the drain, replaces it; cancellations never count.
  struct PoolVerdict {
    private(set) var first: DeliveryFailure?
    private(set) var drainDiskFull: DeliveryFailure?
    var terminal: DeliveryFailure? { drainDiskFull ?? first }

    mutating func observe(_ failure: DeliveryFailure) {
      guard failure.reason != .cancelled else { return }
      if first == nil {
        first = failure
      } else if drainDiskFull == nil, failure.reason == .insufficientDisk,
        first?.reason != .insufficientDisk
      {
        drainDiskFull = failure
      }
    }
  }

  /// #5266 (plan §3.2): the pooled attempt's one shared-state owner: display
  /// progress, verified and legacy downloaded bytes, and the GET observations.
  /// The serial path keeps `inout AttemptState` and the transfer recorder.
  actor AttemptLedger {
    private let base: Int64
    private let total: Int64
    private let onProgress: @Sendable (_ bytesWritten: Int64, _ totalBytes: Int64) -> Void
    /// Bytes present per file (relative install path); a verified file holds
    /// its full size. Only ever raised, so display never moves backward.
    private var present: [String: Int64] = [:]
    private(set) var verifiedBytes: Int64 = 0
    private(set) var bytesDownloaded: Int64 = 0
    private(set) var observations: [ChunkAppendDelegate.Observation] = []
    private var closed = false

    init(
      base: Int64, total: Int64,
      onProgress: @escaping @Sendable (_ bytesWritten: Int64, _ totalBytes: Int64) -> Void
    ) {
      self.base = base
      self.total = total
      self.onProgress = onProgress
    }

    func noteWritten(_ file: String, bytes: Int64, size: Int64) {
      let value = min(max(0, bytes), size)
      guard value > present[file, default: 0] else { return }
      present[file] = value
      publish()
    }

    /// Called once per file, when its staged copy passed size and SHA-256.
    func markVerified(_ file: String, size: Int64) {
      present[file] = size
      verifiedBytes += size
      publish()
    }

    func addDownloaded(_ bytes: Int64) { bytesDownloaded += bytes }

    func record(_ observation: ChunkAppendDelegate.Observation) {
      observations.append(observation)
    }

    /// Marks a recorded GET's transfer succeeded once its file verified.
    func confirm(_ id: UUID) {
      if let index = observations.firstIndex(where: { $0.id == id }) {
        observations[index].transferSucceeded = true
      }
    }

    /// After the drain: late progress hops publish nothing.
    func close() { closed = true }

    private func publish() {
      guard !closed else { return }
      onProgress(min(total, base + present.values.reduce(0, +)), total)
    }
  }

  let manifest: DeliveryManifest
  let stagingDirectory: URL
  /// Ordered, flag-filtered sources (controller applies D5 sourceOrder /
  /// mirrorDisabled / backupDisabled before constructing the task).
  let sources: [DeliveryManifest.Source]
  /// Components that must be fetched (validation's failed set on repair; the
  /// full component list on a cold cache).
  let componentsToFetch: Set<String>
  /// Bytes already accounted verified (in-place components) — the progress
  /// denominator baseline so the UI fraction covers the WHOLE set honestly.
  let verifiedInPlaceBytes: Int64
  let onProgress: @Sendable (_ bytesWritten: Int64, _ totalBytes: Int64) -> Void
  /// AWAITED, not fire-and-forget (#2135 cloud review P2). Emitting this from
  /// an unstructured `Task` leaves it unordered against the continuation the
  /// controller is awaiting here, so a fast backup or a cancel could publish a
  /// TERMINAL event first — and a cancel that bumps the generation first makes
  /// the controller's own guard drop the failover entirely. Awaiting makes the
  /// notification part of the fetch path, which is where it already belonged:
  /// this is the slow branch by construction, since it runs only when a mirror
  /// has already failed and another is about to be tried.
  let onSourceFailover:
    @Sendable (_ reason: DeliveryFailureClass, _ fromSourceID: String, _ toSourceID: String)
      async -> Void
  /// #5266: this attempt's per-GET link observations (§3.5).
  let transferRecorder = TransferRecorder()
  /// #5266 (plan §3.1): set by the controller from its one path decision.
  /// `var` for the same memberwise-init reason as `backoffSleep`.
  var transferPath: TransferPath = .serial
  /// #5266 (plan §3.4): the controller's accepted-fetch cap snapshot.
  var maxConcurrentFiles = DeliveryFlags.defaultMaxConcurrentFiles
  /// #5266: pooled file-job witnesses for the local log. Awaited, so a job's
  /// `started` line precedes its `ended` line.
  var onFileJob: @Sendable (_ file: String, _ phase: FileJobPhase) async -> Void = { _, _ in }

  /// Phase 2 (#1405): the inter-attempt backoff sleep, injectable so tests
  /// advance it without wall-clock waits (`swift-patterns` timing-seam-shapes;
  /// `swift-testing-patterns` signal-based-test-waits). Throwing + cancellable —
  /// a cancel landing here unwinds as `.cancelled`, never a retry/failover.
  /// `var` (not `let`) so the synthesized memberwise init exposes it as a
  /// defaulted parameter for injection; never mutated after construction.
  var backoffSleep: @Sendable (_ seconds: TimeInterval) async throws -> Void = { seconds in
    try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
  }
  /// Phase 2 (#1405): full-jitter fraction in [0, 1]; injectable for
  /// deterministic backoff-bound tests. `var` for the same memberwise-init
  /// reason as `backoffSleep`.
  var jitterFraction: @Sendable () -> Double = { Double.random(in: 0...1) }
  /// #3546: the assembly write, injectable so tests can produce a disk-full
  /// error or a cancellation at the real assembly step. `var` for the same
  /// memberwise-init reason as `backoffSleep`.
  var assemblyWrite: @Sendable (_ handle: FileHandle, _ chunk: Data) async throws -> Void = {
    try $0.write(contentsOf: $1)
  }

  /// EG-1's shipped transport dials (`EGOneModelStore.swift:398,465`) — idle
  /// transport timeouts with shipped precedent, not new wall-clock deadlines.
  private static let requestTimeout: TimeInterval = 60
  private static let headTimeout: TimeInterval = 30

  // MARK: - Phase 2 (#1405) same-source retry dials

  /// Industry consensus (`download-resilience-standards.md` §1, HF-Hub-analog):
  /// N=4 attempts per source = 1 initial + `maxNetworkRetries`.
  private static let maxNetworkRetries = 3
  private static let backoffBaseSeconds: TimeInterval = 1
  private static let backoffCapSeconds: TimeInterval = 8
  /// Honor `Retry-After` only up to a bounded cap; a longer server-directed
  /// delay fails over to backup rather than parking the download on a broken or
  /// hostile server. (Transfer-stall itself is owned by the request idle
  /// timeout `requestTimeout`, not this cap — #1405.)
  private static let retryAfterCapSeconds: TimeInterval = 10

  /// Full-jitter exponential backoff: `random(0, min(cap, base·2^attempt))`.
  static func backoffDelay(attempt: Int, jitter: Double) -> TimeInterval {
    let window = min(backoffCapSeconds, backoffBaseSeconds * pow(2, Double(attempt)))
    return jitter * window
  }

  /// URLError codes that are transient-unreachable and worth a same-source
  /// retry — connection lost / cannot-connect / cannot-find-host / DNS. NOT
  /// `.notConnectedToInternet` (-1009, genuinely offline: retry is futile).
  private static let transientUnreachableCodes: Set<Int> = [
    URLError.Code.networkConnectionLost.rawValue,
    URLError.Code.cannotConnectToHost.rawValue,
    URLError.Code.cannotFindHost.rawValue,
    URLError.Code.dnsLookupFailed.rawValue,
  ]

  /// Parse a `Retry-After` header (RFC 9110 §10.2.3): delay-seconds integer or
  /// an HTTP-date. Returns seconds-to-wait (≥ 0), or nil if absent/unparseable.
  static func retryAfterSeconds(from response: HTTPURLResponse) -> TimeInterval? {
    guard
      let raw = response.value(forHTTPHeaderField: "Retry-After")?
        .trimmingCharacters(in: .whitespaces), !raw.isEmpty
    else { return nil }
    if let seconds = TimeInterval(raw) { return max(0, seconds) }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(identifier: "GMT")
    formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    if let date = formatter.date(from: raw) { return max(0, date.timeIntervalSinceNow) }
    return nil
  }

  /// Build a non-success-HTTP `DeliveryFailure`, stamping retryability +
  /// `Retry-After` in one place for BOTH the GET and HEAD non-success sites
  /// (#1405 Codex r1/r2). 429/5xx are transient-retryable; 4xx are not.
  static func httpStatusFailure(
    status: Int, detail: String, response: HTTPURLResponse, sourceID: String?
  ) -> DeliveryFailure {
    let cls = classifyHTTPStatus(status)
    let retryable = cls == .source5xx
    return DeliveryFailure(
      reason: cls, detail: detail, failingSourceID: sourceID,
      retryableTransient: retryable,
      retryAfter: retryable ? retryAfterSeconds(from: response) : nil)
  }

  /// State one attempt carries ACROSS files: the progress numerator, the
  /// downloaded-bytes counter, and the sticky failover position (D3).
  private struct AttemptState {
    var completedBytes: Int64
    var bytesDownloaded: Int64 = 0
    var sourceIndex = 0
    var sourcesUsed = 1
    var sawHTMLInterception = false
  }

  func run() async throws -> Outcome {
    let fm = FileManager.default
    let pooled = transferPath == .pooled && sources.count == 1
    try fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)

    let fetchFiles = manifest.files.filter { componentsToFetch.contains($0.component) }
    // #3546: the §4d transport root must never be a component, or promotion
    // could carry parts into the install directory. Bundled manifests cannot
    // collide today; refuse rather than assume.
    // Compared case-insensitively: on the default Mac volume `.EW-TRANSPORT`
    // IS the transport directory.
    guard
      !(manifest.files + manifest.optionalFiles).contains(where: {
        $0.component.lowercased() == TransportLayout.rootName
      })
    else {
      throw DeliveryFailure(reason: .cacheRepairFailed, detail: "transport_root_collision")
    }
    var state = AttemptState(completedBytes: verifiedInPlaceBytes)
    var serialFiles = fetchFiles
    if pooled {
      // #5266 (plan §3.1, §3.3): whole files run as the pool; files with parts
      // follow on the serial path only after every pooled job verified and
      // drained, seeded with the pool's totals and observations.
      // Membership is what the manifest declares: a file that declares parts
      // stays serial even when this source serves it whole.
      serialFiles = fetchFiles.filter { $0.parts != nil }
      let ledger = AttemptLedger(
        base: verifiedInPlaceBytes, total: manifest.totalBytes, onProgress: onProgress)
      try await runPool(fetchFiles.filter { $0.parts == nil }, ledger: ledger)
      await ledger.close()
      state.completedBytes += await ledger.verifiedBytes
      state.bytesDownloaded += await ledger.bytesDownloaded
      for observation in await ledger.observations {
        transferRecorder.record(observation)
      }
    }

    for file in serialFiles {
      try Task.checkCancellation()
      // Stage under the RESOLVED INSTALL path (contract §4b), not the fetch
      // path, so staging↔promotion stay symmetric when the two names differ.
      let stagedURL = stagingDirectory.appendingPathComponent(file.resolvedInstallPath)
      try fm.createDirectory(
        at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try await fetchVerified(file, to: stagedURL, state: &state)
    }

    // #3546: every file verified, so nothing in the transport area is needed.
    // Transport residue must be removed before promotion; a cleanup failure
    // ends the attempt without admission.
    try Task.checkCancellation()
    try removeTransportItem(at: TransportLayout.root(in: stagingDirectory))

    return Outcome(
      sourcesUsed: state.sourcesUsed,
      finalSourceID: sources[state.sourceIndex].id,
      bytesDownloaded: state.bytesDownloaded,
      transfer: transferRecorder.summary())
  }

  // MARK: - Pool (#5266)

  /// Runs `files` as at most `maxConcurrentFiles` structured child jobs,
  /// launched and refilled one slot per success in manifest order. The first
  /// non-cancellation failure stops refills and cancels siblings; every started
  /// job drains (writer closed, any hash awaited) before this returns.
  private func runPool(_ files: [DeliveryManifest.File], ledger: AttemptLedger) async throws {
    let fm = FileManager.default
    // Shared parents are created once, here, before any child starts.
    for file in files {
      try Task.checkCancellation()
      try fm.createDirectory(
        at: stagingDirectory.appendingPathComponent(file.resolvedInstallPath)
          .deletingLastPathComponent(),
        withIntermediateDirectories: true)
    }
    let cap = max(1, maxConcurrentFiles)
    var pending = files[...]
    var verdict = PoolVerdict()
    var verified = 0
    await withTaskGroup(of: DeliveryFailure?.self) { group in
      for _ in 0..<cap {
        guard !Task.isCancelled, let file = pending.popFirst() else { break }
        group.addTask { await self.runJob(file, ledger: ledger) }
      }
      // Any job that did not verify, a cancelled one included, stops refills
      // and cancels its siblings; the verdict picks the reported failure.
      var stopped = false
      while let failure = await group.next() {
        if let failure {
          verdict.observe(failure)
          stopped = true
          group.cancelAll()
        } else {
          verified += 1
          if !stopped, !Task.isCancelled, let file = pending.popFirst() {
            group.addTask { await self.runJob(file, ledger: ledger) }
          }
        }
      }
    }
    if let terminal = verdict.terminal { throw terminal }
    // Success only when every pooled file positively verified: a job cancelled
    // on its own (parent not cancelled) must never pass as a staged file.
    guard verified == files.count else {
      throw DeliveryFailure(reason: .cancelled, failingSourceID: sources.first?.id)
    }
  }

  /// One pooled whole-file job: the serial per-file policy on the attempt's one
  /// source (so no failover), reporting through the ledger. Never throws: the
  /// pool reads its failure.
  private func runJob(_ file: DeliveryManifest.File, ledger: AttemptLedger) async
    -> DeliveryFailure?
  {
    let name = file.resolvedInstallPath
    // No transfer work starts after a cancel.
    guard !Task.isCancelled else {
      return DeliveryFailure(reason: .cancelled, failingSourceID: sources.first?.id)
    }
    await onFileJob(name, .started)
    var failure: DeliveryFailure?
    do {
      // A cancel that landed during the awaited witness stops the job here.
      try Task.checkCancellation()
      var local = AttemptState(completedBytes: 0)
      try await fetchVerified(
        file, to: stagingDirectory.appendingPathComponent(name), state: &local, ledger: ledger)
      await ledger.addDownloaded(local.bytesDownloaded)
    } catch let thrown as DeliveryFailure {
      failure = thrown
    } catch is CancellationError {
      failure = DeliveryFailure(reason: .cancelled, failingSourceID: sources.first?.id)
    } catch {
      failure = Self.classifyTransportError(error, sourceID: sources.first?.id)
    }
    let result =
      failure.map { $0.reason == .cancelled ? "cancelled" : "failed:\($0.reason.rawValue)" }
      ?? "verified"
    await onFileJob(name, .ended(result))
    return failure
  }

  /// One file to a verified staged copy: skip when already staged and
  /// verified, else fetch with local/network retry and ordered failover,
  /// hash-gating before the file counts (invariant 1). With a `ledger` (#5266
  /// pooled job) progress, verified bytes and observations go there instead.
  private func fetchVerified(
    _ file: DeliveryManifest.File, to stagedURL: URL, state: inout AttemptState,
    ledger: AttemptLedger? = nil
  ) async throws {
    // Already fully staged + verified (resumed attempt): skip.
    if CacheAdmission.sizeMatches(url: stagedURL, expected: file.sizeBytes),
      await CacheAdmission.streamingSHA256(of: stagedURL) == file.sha256
    {
      if ledger != nil { try Task.checkCancellation() }
      discardResumeIdentity(at: stagedURL)
      if let ledger {
        await ledger.markVerified(file.resolvedInstallPath, size: file.sizeBytes)
      } else {
        state.completedBytes += file.sizeBytes
        onProgress(state.completedBytes, manifest.totalBytes)
      }
      return
    }

    // Per-file fetch with ordered failover. Failover is STICKY: once a
    // source is abandoned the remainder of the attempt stays on the next
    // source (D3: failover is inside one attempt; sources_used 1|2).
    // LOCAL problems never blame the source: any outcome tainted by
    // pre-existing staged bytes (complete-corrupt fast path, resumed-onto-
    // corrupt-prefix hash fail, 416 on a stale range) gets ONE clean
    // same-source retry after discarding the partial (r6 P2 + exhaustive
    // r7 findings 1/2).
    var fetched = false
    var localRetryUsed = false
    // Phase 2 (#1405): per-file network-retry budget, independent of the
    // local-byte retry above (a 416-local retry never consumes it).
    var networkRetriesUsed = 0
    while !fetched {
      // #5266: a pooled job starts no new try or retry after a cancel.
      if ledger != nil, Task.isCancelled {
        throw DeliveryFailure(reason: .cancelled, failingSourceID: sources[state.sourceIndex].id)
      }
      let source = sources[state.sourceIndex]
      do {
        if source.deliversParts(of: file), let parts = file.parts {
          // Contract §4d: this source serves the file as verified parts that
          // are assembled into the staged install file; local-byte retries
          // are per part inside, and any failure that blames the source
          // lands in the shared catch below (retry, then whole-file failover).
          try await fetchParts(
            file, parts, from: source, assembleInto: stagedURL,
            progressBase: state.completedBytes, bytesDownloaded: &state.bytesDownloaded)
        } else {
          let result = try await fetchOneFile(
            locator: file.path, sizeBytes: file.sizeBytes, from: source, to: stagedURL,
            progressBase: state.completedBytes, ledger: ledger,
            ledgerKey: file.resolvedInstallPath)
          // Accepted P3 (code-diff review): on the transient-retry-then-resume
          // path a FAILED attempt's partial bytes are staged but not added here
          // (only the successful tail's `bytesReceived` counts), so
          // `attemptCompleted(bytesDownloadedBucket:)` can under-count on a
          // mid-file recovery. This is coarse telemetry only (4 buckets spanning
          // 50MB–600MB+); a lost mid-file partial almost never crosses a bucket
          // boundary on the ~470MB model, and it never affects the download
          // itself. Not worth per-attempt byte plumbing on the hot fetch path.
          state.bytesDownloaded += result.bytesReceived

          // #5266: exact size BEFORE the hash. The response's length gate cannot
          // see a body sent without Content-Length, so a short or long body is
          // refused here with its own detail rather than at the SHA.
          try Task.checkCancellation()
          guard CacheAdmission.sizeMatches(url: stagedURL, expected: file.sizeBytes) else {
            discardPartial(at: stagedURL)
            if result.usedLocalBytes, !localRetryUsed {
              localRetryUsed = true
              continue
            }
            throw DeliveryFailure(
              reason: .integrityMismatch, detail: "size:\(file.component)",
              failingSourceID: source.id)
          }
          // Hash gate BEFORE this file counts (invariant 1).
          let actualSHA: String?
          if let streamed = result.streamedSHA256 {
            actualSHA = streamed
          } else {
            actualSHA = await CacheAdmission.streamingSHA256(of: stagedURL)
          }
          let hashMatches = actualSHA == file.sha256
          // #5266: a pooled job rechecks cancellation right after the awaited
          // verification, before a discard, a retry or a success mutation.
          if ledger != nil { try Task.checkCancellation() }
          guard hashMatches else {
            discardPartial(at: stagedURL)
            if result.usedLocalBytes, !localRetryUsed {
              localRetryUsed = true
              continue
            }
            throw DeliveryFailure(
              reason: .integrityMismatch, detail: "sha256:\(file.component)",
              failingSourceID: source.id)
          }
          if let id = result.edgeCandidate {
            if let ledger { await ledger.confirm(id) } else { transferRecorder.confirm(id) }
          }
        }
        fetched = true
        // The resume identity's job ends when the file verifies — clearing
        // it here keeps sidecars out of the promoted cache (the manifest
        // stays the exhaustive truth for the install dir).
        discardResumeIdentity(at: stagedURL)
        if let ledger {
          await ledger.markVerified(file.resolvedInstallPath, size: file.sizeBytes)
        } else {
          state.completedBytes += file.sizeBytes
          onProgress(state.completedBytes, manifest.totalBytes)
        }
      } catch let failure as DeliveryFailure where failure.reason != .cancelled {
        // #3546: a LOCAL failure (disk full, no permission, staging that cannot
        // be kept clean) is not the source's fault and another source cannot
        // fix it; failing over would only replace the true reason with the
        // backup's answer.
        switch failure.reason {
        case .insufficientDisk, .permissionDenied, .cacheRepairFailed:
          throw failure
        default:
          break
        }
        if failure.detail == "http_416_local", !localRetryUsed {
          // Stale-range 416: the partial is already discarded; one clean
          // same-source retry from byte zero (exhaustive r7 finding 2).
          localRetryUsed = true
          continue
        }
        if failure.detail?.hasPrefix("length_mismatch_html") == true {
          state.sawHTMLInterception = true
        }
        // Phase 2 (#1405): bounded same-source retry for transient network/
        // HTTP failures BEFORE advancing the source — keep the staged partial
        // so `fetchOneFile` resumes via Range (same source ⇒ same ETag ⇒
        // valid). Honor `Retry-After` up to a bounded cap so a broken/hostile
        // server-directed delay cannot park the download indefinitely; a
        // longer delay falls through to failover instead.
        let retryAfterTooLong = (failure.retryAfter ?? 0) > Self.retryAfterCapSeconds
        if failure.retryableTransient, networkRetriesUsed < Self.maxNetworkRetries,
          !retryAfterTooLong
        {
          let delay =
            failure.retryAfter
            ?? Self.backoffDelay(attempt: networkRetriesUsed, jitter: jitterFraction())
          networkRetriesUsed += 1
          do {
            try await backoffSleep(delay)
          } catch is CancellationError {
            // A cancel during backoff unwinds as .cancelled — never a retry
            // or failover (cooperative cancel, invariant 5).
            throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
          }
          // #5266: a pooled job rechecks cancellation after any wait.
          if ledger != nil, Task.isCancelled {
            throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
          }
          continue
        }
        guard state.sourceIndex + 1 < sources.count else {
          // All sources exhausted: terminal. The captive-portal signature
          // (both sources length/hash-failed with HTML observed) gets the
          // intercepted_network detail hint (grounded r1 revision 6).
          if failure.reason == .integrityMismatch, state.sawHTMLInterception {
            throw DeliveryFailure(
              reason: .integrityMismatch, detail: "intercepted_network",
              failingSourceID: failure.failingSourceID)
          }
          throw failure
        }
        let fromSourceID = sources[state.sourceIndex].id
        state.sourceIndex += 1
        state.sourcesUsed = 2
        // Retry budget is PER SOURCE (#1405 §6): the backup gets its own N
        // transient retries, so reset the counter on failover (Codex r1 P2).
        networkRetriesUsed = 0
        // In bounds: the guard above returns unless `sourceIndex + 1` is a
        // valid index, so reading AFTER the increment is safe (#2135).
        await onSourceFailover(failure.reason, fromSourceID, sources[state.sourceIndex].id)
      }
    }
  }

  // MARK: - One file

  /// What one file-fetch did — the caller's self-heal policy needs to know
  /// whether LOCAL bytes participated (exhaustive r7 findings 1/2: a hash
  /// mismatch on a run that consumed a local partial is retried on the SAME
  /// source after discarding, never blamed on the source first).
  struct FileFetchResult {
    let bytesReceived: Int64
    /// True when pre-existing staged bytes fed the verify (complete-partial
    /// fast path or a ranged resume).
    let usedLocalBytes: Bool
    /// #5266: this GET's observation, when the request itself succeeded; the
    /// caller confirms it only after the object passes size and SHA-256, so
    /// a refused response can never name the edge.
    var edgeCandidate: UUID? = nil
    /// #4443: SHA-256 streamed during a full from-zero transfer; nil when resumed or incomplete.
    var streamedSHA256: String? = nil
  }

  /// One transport object (a whole file, or one §4d part) from `locator` on
  /// `source` into `stagedURL`, resuming any partial there.
  private func fetchOneFile(
    locator: String, sizeBytes: Int64, from source: DeliveryManifest.Source, to stagedURL: URL,
    progressBase: Int64, transportObject: Bool = false, ledger: AttemptLedger? = nil,
    ledgerKey: String = ""
  ) async throws -> FileFetchResult {
    let fm = FileManager.default
    let fileURL = source.baseURL.appendingPathComponent(locator)
    let identityURL = resumeIdentityURL(for: stagedURL)
    if transportObject {
      try checkTransportDestination(stagedURL)
      try checkTransportDestination(identityURL)
    }
    var existingBytes =
      ((try? fm.attributesOfItem(atPath: stagedURL.path)[.size] as? Int64) ?? nil) ?? 0

    // A COMPLETE partial goes straight back to the caller's verify — a
    // `bytes=<size>-` request answers 416 and would strand retries (EG-1
    // Codex r1 P2; the checksum is the authority for a complete file).
    if existingBytes == sizeBytes {
      return FileFetchResult(bytesReceived: 0, usedLocalBytes: true)
    }

    // Validate resume identity: if the remote object changed under the URL,
    // the partial is garbage — discard and restart (EG-1 semantics).
    if existingBytes > 0 {
      let head = try await headIdentity(url: fileURL, sourceID: source.id)
      // #5266: a pooled job reads no sidecar and touches no staging after a
      // cancel that landed during the awaited HEAD.
      if ledger != nil, Task.isCancelled {
        throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
      }
      let recorded = try? JSONDecoder().decode(
        ResumeIdentity.self, from: Data(contentsOf: identityURL))
      if shouldDiscardPartial(
        recordedETag: recorded?.etag, recordedLength: recorded?.contentLength,
        headETag: head.etag, headLength: head.contentLength,
        existingBytes: existingBytes, expectedSize: sizeBytes)
      {
        discardPartial(at: stagedURL)
        existingBytes = 0
      }
    }

    // Re-checked after the awaited HEAD: the transport area may have changed.
    if transportObject {
      try checkTransportDestination(stagedURL)
      try checkTransportDestination(identityURL)
    }
    var request = URLRequest(url: fileURL)
    if existingBytes > 0 {
      request.setValue("bytes=\(existingBytes)-", forHTTPHeaderField: "Range")
    }
    request.timeoutInterval = Self.requestTimeout

    if !fm.fileExists(atPath: stagedURL.path) {
      fm.createFile(atPath: stagedURL.path, contents: nil)
    }
    let handle = try FileHandle(forWritingTo: stagedURL)
    defer { try? handle.close() }
    try handle.seekToEnd()

    let expectedSize = sizeBytes
    let onProgressCallback = onProgress
    let totalBytes = manifest.totalBytes
    // #5266: pooled jobs split the serial dial by the cap, so the attempt's
    // combined reporting rate stays what one serial stream gives (floor 1 MiB).
    let reportEvery =
      ledger == nil
      ? ChunkAppendDelegate.defaultReportEvery
      : max(1 << 20, ChunkAppendDelegate.defaultReportEvery / Int64(max(1, maxConcurrentFiles)))
    let delegate = ChunkAppendDelegate(
      handle: handle, startingBytes: existingBytes, expectedTotal: expectedSize,
      reportEvery: reportEvery,
      onBytesWritten: { written in
        if let ledger {
          // #5266: the ledger orders nothing by arrival; it only raises.
          Task { await ledger.noteWritten(ledgerKey, bytes: written, size: expectedSize) }
        } else {
          // #5266: bounded by this file's (or part's) size, so an oversized
          // body the size gate later refuses cannot raise the higher-only bar
          // past the total.
          onProgressCallback(progressBase + min(written, expectedSize), totalBytes)
        }
      },
      onValidatedResponse: { http in
        // Persist the resume identity AS SOON AS HEADERS ARRIVE, before any
        // body byte streams (EG-1 Codex r2): an interrupted FIRST download
        // must leave a resumable pair.
        let identity = ResumeIdentity(
          etag: http.value(forHTTPHeaderField: "ETag"), contentLength: expectedSize)
        try? JSONEncoder().encode(identity).write(to: identityURL)
      })

    let completion = await delegate.run(request: request)
    // #5266: recorded unconfirmed; the caller confirms it after the object
    // verifies, so only a verified transfer may name the edge.
    var observation = completion.observation
    let edgeCandidate = observation.transferSucceeded ? observation.id : nil
    observation.transferSucceeded = false
    // #5266: one observation per GET, on success and on failure; a pooled job's
    // goes to the attempt ledger, the pool's one shared-state owner.
    if let ledger {
      await ledger.record(observation)
    } else {
      transferRecorder.record(observation)
    }
    let outcome: ChunkAppendDelegate.Outcome
    do {
      outcome = try completion.result.get()
    } catch let urlError as URLError where urlError.code == .cancelled {
      // Session teardown from cooperative cancel surfaces as URLError.cancelled
      // (EG-1 Codex r4) — never a network failure.
      throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
    } catch is CancellationError {
      throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
    } catch {
      throw Self.classifyTransportError(error, sourceID: source.id)
    }

    switch outcome.selfCancelReason {
    case .none, .bodyTooLong:
      // An overlong body left an empty partial, so the caller's size gate refuses it
      // and owns the discard, the local retry and the failover.
      break
    case .lengthMismatch(_, _, let contentType):
      let html = contentType?.contains("text/html") == true
      throw DeliveryFailure(
        reason: .integrityMismatch,
        detail: html ? "length_mismatch_html" : "length_mismatch",
        failingSourceID: source.id)
    case .nonSuccessStatus:
      let status = outcome.response.statusCode
      if status == 416 {
        // #5266: a cancel that won while the observation was recorded keeps
        // the partial; the clean retry that justifies the discard never runs.
        if Task.isCancelled {
          throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
        }
        // A 416 on a ranged resume is healed by discarding the partial and
        // retrying the SAME source from byte zero (exhaustive r7 finding 2)
        // — the caller's local-retry policy handles it via usedLocalBytes;
        // discard here so the retry starts clean (EG-1 seam review).
        discardPartial(at: stagedURL)
        throw DeliveryFailure(
          reason: .source4xx, detail: "http_416_local", failingSourceID: source.id)
      }
      throw Self.httpStatusFailure(
        status: status, detail: "http_\(status)", response: outcome.response,
        sourceID: source.id)
    }

    return FileFetchResult(
      bytesReceived: outcome.bytesReceived,
      usedLocalBytes: existingBytes > 0 && outcome.streamedSHA256 == nil,
      edgeCandidate: edgeCandidate,
      streamedSHA256: outcome.streamedSHA256)
  }

  // MARK: - Parts (contract §4d)

  /// Fetches every part of `file` from a parts-serving `source` into the
  /// transport area, verifying each before it counts, then assembles them into
  /// `stagedURL`. Progress is reported in the file's logical bytes, so parts and
  /// the assembled output are never counted twice.
  private func fetchParts(
    _ file: DeliveryManifest.File, _ parts: [DeliveryManifest.Part],
    from source: DeliveryManifest.Source, assembleInto stagedURL: URL,
    progressBase: Int64, bytesDownloaded: inout Int64
  ) async throws {
    // A whole-file partial from an earlier source would sit on disk beside the
    // parts and the assembly output for the whole transfer, beyond what the
    // preflight budgets; the parts path never resumes it, so it goes first.
    // The preflight credits these bytes, so a deletion that fails ends the
    // attempt rather than downloading beside them.
    try removeTransportItem(at: stagedURL)
    try removeTransportItem(at: resumeIdentityURL(for: stagedURL))
    let transportRoot = TransportLayout.root(in: stagingDirectory)
    try checkTransportDestination(transportRoot)
    try FileManager.default.createDirectory(at: transportRoot, withIntermediateDirectories: true)
    try checkTransportDestination(transportRoot)
    if transferPath == .pooled, sources.count == 1, maxConcurrentFiles > 1, parts.count > 1 {
      try await fetchPartsConcurrently(
        file, parts, from: source, progressBase: progressBase,
        bytesDownloaded: &bytesDownloaded)
    } else {
      try await fetchPartsSerially(
        file, parts, from: source, progressBase: progressBase,
        bytesDownloaded: &bytesDownloaded)
    }
    try await assemble(file, parts, into: stagedURL, sourceID: source.id)
  }

  private func fetchPartsSerially(
    _ file: DeliveryManifest.File, _ parts: [DeliveryManifest.Part],
    from source: DeliveryManifest.Source, progressBase: Int64, bytesDownloaded: inout Int64
  ) async throws {
    var partBase = progressBase
    for (index, part) in parts.enumerated() {
      try Task.checkCancellation()
      let partURL = TransportLayout.partURL(in: stagingDirectory, file: file, index: index)
      try checkTransportDestination(partURL)
      try checkTransportDestination(resumeIdentityURL(for: partURL))
      let result = try await fetchSingleVerifiedPart(
        file: file, part: part, index: index, from: source, to: partURL, progressBase: partBase)
      bytesDownloaded += result.downloaded
      if let id = result.edgeCandidate { transferRecorder.confirm(id) }
      discardResumeIdentity(at: partURL)
      partBase += part.sizeBytes
      onProgress(partBase, manifest.totalBytes)
    }
  }

  private func fetchPartsConcurrently(
    _ file: DeliveryManifest.File, _ parts: [DeliveryManifest.Part],
    from source: DeliveryManifest.Source, progressBase: Int64, bytesDownloaded: inout Int64
  ) async throws {
    for index in parts.indices {
      try Task.checkCancellation()
      let partURL = TransportLayout.partURL(in: stagingDirectory, file: file, index: index)
      try checkTransportDestination(partURL)
      try checkTransportDestination(resumeIdentityURL(for: partURL))
    }
    let ledger = AttemptLedger(
      base: progressBase, total: manifest.totalBytes, onProgress: onProgress)
    let cap = min(max(1, maxConcurrentFiles), parts.count)
    var pending = parts.enumerated().map { ($0.offset, $0.element) }[...]
    var verdict = PoolVerdict()
    var verified = 0
    await withTaskGroup(of: DeliveryFailure?.self) { group in
      for _ in 0..<cap {
        guard !Task.isCancelled, let (index, part) = pending.popFirst() else { break }
        group.addTask {
          await self.runPartJob(file: file, part: part, index: index, from: source, ledger: ledger)
        }
      }
      var stopped = false
      while let failure = await group.next() {
        if let failure {
          verdict.observe(failure)
          stopped = true
          group.cancelAll()
        } else {
          verified += 1
          if !stopped, !Task.isCancelled, let (index, part) = pending.popFirst() {
            group.addTask {
              await self.runPartJob(
                file: file, part: part, index: index, from: source, ledger: ledger)
            }
          }
        }
      }
    }
    await ledger.close()
    bytesDownloaded += await ledger.bytesDownloaded
    for observation in await ledger.observations {
      transferRecorder.record(observation)
    }
    if let terminal = verdict.terminal { throw terminal }
    guard verified == parts.count else {
      throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
    }
  }

  private func runPartJob(
    file: DeliveryManifest.File, part: DeliveryManifest.Part, index: Int,
    from source: DeliveryManifest.Source, ledger: AttemptLedger
  ) async -> DeliveryFailure? {
    guard !Task.isCancelled else {
      return DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
    }
    let partURL = TransportLayout.partURL(in: stagingDirectory, file: file, index: index)
    let key = "part-\(index + 1)"
    do {
      try Task.checkCancellation()
      let result = try await fetchSingleVerifiedPart(
        file: file, part: part, index: index, from: source, to: partURL,
        progressBase: 0, ledger: ledger, ledgerKey: key)
      await ledger.addDownloaded(result.downloaded)
      if let id = result.edgeCandidate { await ledger.confirm(id) }
      discardResumeIdentity(at: partURL)
      await ledger.markVerified(key, size: part.sizeBytes)
      return nil
    } catch let thrown as DeliveryFailure {
      return thrown
    } catch is CancellationError {
      return DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
    } catch {
      return Self.classifyTransportError(error, sourceID: source.id)
    }
  }

  private func fetchSingleVerifiedPart(
    file: DeliveryManifest.File, part: DeliveryManifest.Part, index: Int,
    from source: DeliveryManifest.Source, to partURL: URL, progressBase: Int64,
    ledger: AttemptLedger? = nil, ledgerKey: String = ""
  ) async throws -> (downloaded: Int64, edgeCandidate: UUID?) {
    var localRetryUsed = false
    var networkRetriesUsed = 0
    var downloaded: Int64 = 0
    if await Self.isVerified(partURL, sizeBytes: part.sizeBytes, sha256: part.sha256) {
      if ledger != nil { try Task.checkCancellation() }
      return (0, nil)
    }
    while true {
      if ledger != nil, Task.isCancelled {
        throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
      }
      let result: FileFetchResult
      do {
        result = try await fetchOneFile(
          locator: part.path, sizeBytes: part.sizeBytes, from: source, to: partURL,
          progressBase: progressBase, transportObject: true, ledger: ledger, ledgerKey: ledgerKey)
      } catch let failure as DeliveryFailure
        where failure.detail == "http_416_local" && !localRetryUsed
      {
        localRetryUsed = true
        continue
      } catch let failure as DeliveryFailure
        where failure.reason != .cancelled && failure.retryableTransient
      {
        let retryAfterTooLong = (failure.retryAfter ?? 0) > Self.retryAfterCapSeconds
        guard networkRetriesUsed < Self.maxNetworkRetries, !retryAfterTooLong else {
          throw DeliveryFailure(
            reason: failure.reason, detail: failure.detail,
            failingSourceID: failure.failingSourceID)
        }
        let delay =
          failure.retryAfter
          ?? Self.backoffDelay(attempt: networkRetriesUsed, jitter: jitterFraction())
        networkRetriesUsed += 1
        do {
          try await backoffSleep(delay)
        } catch is CancellationError {
          throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
        }
        if ledger != nil, Task.isCancelled {
          throw DeliveryFailure(reason: .cancelled, failingSourceID: source.id)
        }
        continue
      }
      downloaded += result.bytesReceived
      try Task.checkCancellation()
      let actualSHA: String?
      if let streamed = result.streamedSHA256 {
        actualSHA = streamed
      } else {
        actualSHA = await CacheAdmission.streamingSHA256(of: partURL)
      }
      let matches =
        CacheAdmission.sizeMatches(url: partURL, expected: part.sizeBytes)
        && actualSHA == part.sha256
      if ledger != nil { try Task.checkCancellation() }
      guard matches else {
        discardPartial(at: partURL)
        if result.usedLocalBytes, !localRetryUsed {
          localRetryUsed = true
          continue
        }
        throw DeliveryFailure(
          reason: .integrityMismatch, detail: "sha256:\(file.component):part\(index + 1)",
          failingSourceID: source.id)
      }
      return (downloaded, result.edgeCandidate)
    }
  }

  /// Concatenates verified parts, in declared order, into a freshly truncated
  /// temporary output; only an output of the exact size and whole-file SHA-256
  /// replaces the staged install file. An interrupted assembly therefore never
  /// leaves a suffix behind: the next attempt truncates and starts at byte zero,
  /// reusing the parts that already verified.
  private func assemble(
    _ file: DeliveryManifest.File, _ parts: [DeliveryManifest.Part], into stagedURL: URL,
    sourceID: String
  ) async throws {
    let fm = FileManager.default
    let output = TransportLayout.assemblyURL(in: stagingDirectory, file: file)
    do {
      try checkTransportDestination(output)
      try removeTransportItem(at: output)
      // `write` (not `createFile`) so a quota or permission failure keeps its
      // real error for classification.
      try Data().write(to: output)
      let writer = try FileHandle(forWritingTo: output)
      defer { try? writer.close() }
      for index in parts.indices {
        let reader = try FileHandle(
          forReadingFrom: TransportLayout.partURL(in: stagingDirectory, file: file, index: index))
        defer { try? reader.close() }
        while true {
          try Task.checkCancellation()
          guard let chunk = try reader.read(upToCount: Self.assemblyChunkBytes), !chunk.isEmpty
          else { break }
          try await assemblyWrite(writer, chunk)
        }
      }
    } catch is CancellationError {
      try? fm.removeItem(at: output)
      throw DeliveryFailure(reason: .cancelled, failingSourceID: sourceID)
    } catch let failure as DeliveryFailure {
      try? fm.removeItem(at: output)
      throw failure
    } catch {
      try? fm.removeItem(at: output)
      throw Self.classifyTransportError(error, sourceID: sourceID)
    }
    guard await Self.isVerified(output, sizeBytes: file.sizeBytes, sha256: file.sha256) else {
      // Every part verified yet the whole does not: none of these bytes can be
      // trusted together, so the output, the parts and their sidecars all go.
      try removeTransportItem(at: output)
      for index in parts.indices {
        let partURL = TransportLayout.partURL(in: stagingDirectory, file: file, index: index)
        try removeTransportItem(at: partURL)
        try removeTransportItem(at: resumeIdentityURL(for: partURL))
      }
      throw DeliveryFailure(
        reason: .integrityMismatch, detail: "sha256:\(file.component):assembled",
        failingSourceID: sourceID)
    }
    do {
      // Checked removals: the publish destination must resolve inside staging.
      try removeTransportItem(at: stagedURL)
      try removeTransportItem(at: resumeIdentityURL(for: stagedURL))
      try fm.moveItem(at: output, to: stagedURL)
    } catch let failure as DeliveryFailure {
      try? fm.removeItem(at: output)
      throw failure
    } catch {
      try? fm.removeItem(at: output)
      throw Self.classifyTransportError(error, sourceID: sourceID)
    }
    for index in parts.indices {
      discardPartial(at: TransportLayout.partURL(in: stagingDirectory, file: file, index: index))
    }
  }

  private static func isVerified(_ url: URL, sizeBytes: Int64, sha256: String) async -> Bool {
    guard CacheAdmission.sizeMatches(url: url, expected: sizeBytes) else { return false }
    return await CacheAdmission.streamingSHA256(of: url) == sha256
  }

  /// Copy granularity for assembly: bounded memory, with a cancellation check
  /// between chunks.
  static let assemblyChunkBytes = 4 * 1024 * 1024

  /// Contract §4d transport layout: the ONE authority for where a file's parts,
  /// their resume sidecars and its assembly output live, read by the fetcher
  /// and by the controller's disk accounting. Everything sits under one root
  /// that is never a manifest component; promotion moves component roots only,
  /// so transport bytes can never reach the install directory.
  enum TransportLayout {
    static let rootName = ".ew-transport"

    static func root(in staging: URL) -> URL {
      staging.appendingPathComponent(rootName, isDirectory: true)
    }

    /// Keyed by a digest of the file's resolved install path (unique per
    /// manifest, contract §4b) plus the part index, so no two parts of any
    /// files can share a name.
    static func partURL(in staging: URL, file: DeliveryManifest.File, index: Int) -> URL {
      root(in: staging).appendingPathComponent("\(key(file)).part\(index + 1)")
    }

    static func assemblyURL(in staging: URL, file: DeliveryManifest.File) -> URL {
      root(in: staging).appendingPathComponent("\(key(file)).assembling")
    }

    private static func key(_ file: DeliveryManifest.File) -> String {
      SHA256.hash(data: Data(file.resolvedInstallPath.utf8)).map { String(format: "%02x", $0) }
        .joined()
    }
  }

  /// Disk accounting for one file across every source this attempt may use
  /// (contract §4d), read by the controller's preflight. `logicalStaged` is what
  /// progress will report as already present on the FIRST source's path;
  /// `diskNeeded` is the worst case over the representations the permitted
  /// sources can serve (a parts source needs the remaining parts PLUS a whole
  /// assembly output; a whole-file source needs only the remaining file);
  /// `assemblyFloor` is the assembly output a parts-capable file can still
  /// allocate after its network bytes land.
  ///
  /// Whole-file-only sources retain their existing size-based accounting.
  /// For a parts-capable file, full-size staging skips allocation only after
  /// its whole-file hash verifies; corrupt staging still needs a parts budget.
  static func stagedAccounting(
    of file: DeliveryManifest.File, sources: [DeliveryManifest.Source], in staging: URL
  ) async -> (logicalStaged: Int64, diskNeeded: Int64, assemblyFloor: Int64) {
    // Staged files live under the resolved install path (contract §4b).
    // A path that leads outside staging is never read here (not even a stat or
    // a hash); it counts as nothing staged, and the fetcher refuses it later.
    let wholeURL = staging.appendingPathComponent(file.resolvedInstallPath)
    let whole =
      isContained(wholeURL, in: staging) ? min(stagedSize(wholeURL), file.sizeBytes) : 0
    guard let parts = file.parts, sources.contains(where: { $0.deliversParts(of: file) }) else {
      return (whole, file.sizeBytes - whole, 0)
    }
    if whole == file.sizeBytes,
      await isVerified(wholeURL, sizeBytes: file.sizeBytes, sha256: file.sha256)
    {
      return (whole, 0, 0)
    }
    let staged = stagedPartsAccounting(
      of: file, parts: parts, whole: whole, sources: sources, in: staging)
    return (staged.logicalStaged, staged.diskNeeded, file.sizeBytes)
  }

  /// `stagedAccounting` from file sizes alone, for a screen: a full-size staged file counts as
  /// good without the hash. The controller's preflight stays the last word. `logicalStaged`
  /// is the progress a resume starts from; `saved` is every byte held for the file, from either
  /// kind of source: what a removal frees.
  static func stagedEstimate(
    of file: DeliveryManifest.File, sources: [DeliveryManifest.Source], in staging: URL
  ) -> (logicalStaged: Int64, saved: Int64, diskNeeded: Int64) {
    let wholeURL = staging.appendingPathComponent(file.resolvedInstallPath)
    let whole =
      isContained(wholeURL, in: staging) ? min(stagedSize(wholeURL), file.sizeBytes) : 0
    guard whole < file.sizeBytes, let parts = file.parts,
      sources.contains(where: { $0.deliversParts(of: file) })
    else { return (whole, whole, file.sizeBytes - whole) }
    let staged = stagedPartsAccounting(
      of: file, parts: parts, whole: whole, sources: sources, in: staging)
    return (staged.logicalStaged, whole + staged.partStaged, staged.diskNeeded)
  }

  private static func stagedPartsAccounting(
    of file: DeliveryManifest.File, parts: [DeliveryManifest.Part], whole: Int64,
    sources: [DeliveryManifest.Source], in staging: URL
  ) -> (logicalStaged: Int64, partStaged: Int64, diskNeeded: Int64) {
    // `wholeStaged` is for progress only (a corrupt full-size file is not
    // progress); disk accounting credits every staged whole byte.
    let wholeStaged = whole == file.sizeBytes ? 0 : whole
    let wholeNeed = file.sizeBytes - whole
    let partStaged = parts.indices.reduce(Int64(0)) { sum, index in
      let partURL = TransportLayout.partURL(in: staging, file: file, index: index)
      guard isContained(partURL, in: staging) else { return sum }
      return sum + min(stagedSize(partURL), parts[index].sizeBytes)
    }
    // The parts path deletes whatever whole-file bytes are staged before it
    // downloads (`fetchParts`), and the volume's free space already excludes
    // them, so they are credited back.
    let partsNeed = max(0, (file.sizeBytes - partStaged) + file.sizeBytes - whole)
    let startsWithParts = sources.first?.deliversParts(of: file) == true
    return (
      startsWithParts ? partStaged : wholeStaged, partStaged, max(wholeNeed, partsNeed)
    )
  }

  private static func stagedSize(_ url: URL) -> Int64 {
    ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil) ?? 0
  }

  // MARK: - Helpers

  /// The transport area must resolve inside this attempt's staging directory
  /// (the controller already proved staging itself safe): a symlink planted at
  /// `.ew-transport` must not redirect part writes or cleanup deletes.
  /// Every transport write and delete destination passes through here: the
  /// root, each part, each part's resume sidecar, the assembly output and the
  /// staged file the parts path deletes and publishes into. An
  /// item that exists must resolve (a dangling symlink is refused, because
  /// `fileExists` would call it absent and a write would follow it), and it
  /// must resolve inside staging.
  private func checkTransportDestination(_ url: URL) throws {
    guard Self.isContained(url, in: stagingDirectory) else {
      throw DeliveryFailure(reason: .cacheRepairFailed, detail: "unsafe_transport")
    }
  }

  /// The one containment answer for staged and transport paths: absent is
  /// fine; an existing item must resolve (a dangling link is refused) and must
  /// resolve inside `staging`.
  static func isContained(_ url: URL, in staging: URL) -> Bool {
    switch PathSafety.reachability(of: url) {
    case .absent?:
      break
    case nil:
      guard PathSafety.resolvedPath(url) != nil else { return false }
    case .unreadable?, .indeterminate?:
      return false
    }
    return PathSafety.resolvesInside(url, root: staging)
  }

  /// Removes a transport-area item; an item that is already gone is not a
  /// failure, any other error is (contract §4d: residue never reaches promotion).
  /// The path must resolve inside staging first, so no delete follows a link out.
  private func removeTransportItem(at url: URL) throws {
    try checkTransportDestination(url)
    do {
      try FileManager.default.removeItem(at: url)
    } catch {
      let ns = error as NSError
      if ns.domain == NSCocoaErrorDomain,
        ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError
      {
        return
      }
      throw DeliveryFailure(
        reason: .cacheRepairFailed, detail: "transport_cleanup:\(url.lastPathComponent)")
    }
  }

  private func resumeIdentityURL(for stagedURL: URL) -> URL {
    // Key the resume sidecar off the resolved install path so it sits beside
    // the staged file (which stages under resolvedInstallPath, contract §4b).
    // `discardResumeIdentity(at: stagedURL)` below is already stagedURL-relative
    // and needs no change.
    // #3546: keyed off the staged URL itself, which for a whole file IS
    // `stagingDirectory/resolvedInstallPath` (the same sidecar path as before)
    // and for a §4d part is its transport file, so a part's sidecar sits beside
    // the part, outside every promotable component root.
    URL(fileURLWithPath: stagedURL.path + ".resume.json")
  }

  private func discardPartial(at stagedURL: URL) {
    try? FileManager.default.removeItem(at: stagedURL)
    discardResumeIdentity(at: stagedURL)
  }

  private func discardResumeIdentity(at stagedURL: URL) {
    try? FileManager.default.removeItem(
      at: URL(fileURLWithPath: stagedURL.path + ".resume.json"))
  }

  /// Pure resume-validity decision — EG-1's `shouldDiscardPartial` verbatim
  /// (internal for tests): discard when no identity was recorded, the remote
  /// identity changed, or the partial is impossibly large.
  func shouldDiscardPartial(
    recordedETag: String??, recordedLength: Int64??,
    headETag: String?, headLength: Int64?,
    existingBytes: Int64, expectedSize: Int64
  ) -> Bool {
    guard let etag = recordedETag, let length = recordedLength else { return true }
    if etag != headETag || length != headLength { return true }
    return existingBytes > expectedSize
  }

  private func headIdentity(url: URL, sourceID: String) async throws -> (
    etag: String?, contentLength: Int64?
  ) {
    var request = URLRequest(url: url)
    request.httpMethod = "HEAD"
    request.timeoutInterval = Self.headTimeout
    let (_, response): (Data, URLResponse)
    do {
      // Same configuration as the body fetches: constrained-network
      // allowance applies to the HEAD too, and tests stub one seam.
      let session = URLSession(configuration: ChunkAppendDelegate.configuration)
      defer { session.finishTasksAndInvalidate() }
      (_, response) = try await session.data(for: request)
    } catch {
      throw Self.classifyTransportError(error, sourceID: sourceID)
    }
    guard let http = response as? HTTPURLResponse else {
      throw DeliveryFailure(
        reason: .sourceUnreachable, detail: "head_no_http", failingSourceID: sourceID)
    }
    // A non-success HEAD carries an error page's headers, NOT the artifact's
    // identity — treating it as identity deletes a resumable partial (EG-1
    // Codex r15). Throw instead: the partial survives, retry re-validates.
    guard (200...299).contains(http.statusCode) else {
      throw Self.httpStatusFailure(
        status: http.statusCode, detail: "head_\(http.statusCode)", response: http,
        sourceID: sourceID)
    }
    let length = http.value(forHTTPHeaderField: "Content-Length").flatMap { Int64($0) }
    return (http.value(forHTTPHeaderField: "ETag"), length)
  }

  /// D3 §1 mapping duties, exhaustively unit-tested (adversarial table per
  /// matcher-set rule).
  static func classifyTransportError(_ error: Error, sourceID: String?) -> DeliveryFailure {
    let ns = error as NSError
    if ns.domain == NSURLErrorDomain {
      switch URLError.Code(rawValue: ns.code) {
      case .timedOut:
        return DeliveryFailure(
          reason: .sourceTimeout, detail: "urlerror_\(ns.code)", failingSourceID: sourceID,
          retryableTransient: true)
      case .cancelled:
        return DeliveryFailure(reason: .cancelled, failingSourceID: sourceID)
      default:
        // Transient-unreachable codes (conn lost / cannot-connect / no-host /
        // DNS) retry; genuine-offline (-1009) and other codes fail over (#1405).
        return DeliveryFailure(
          reason: .sourceUnreachable, detail: "urlerror_\(ns.code)", failingSourceID: sourceID,
          retryableTransient: Self.transientUnreachableCodes.contains(ns.code))
      }
    }
    if Self.isDiskWriteError(ns) {
      return DeliveryFailure(
        reason: .insufficientDisk, detail: "write_\(ns.code)", failingSourceID: sourceID)
    }
    if ns.domain == NSCocoaErrorDomain, ns.code == NSFileWriteNoPermissionError {
      return DeliveryFailure(
        reason: .permissionDenied, detail: "write_perm", failingSourceID: sourceID)
    }
    return DeliveryFailure(
      reason: .unknown, detail: "\(ns.domain)_\(ns.code)", failingSourceID: sourceID)
  }

  static func classifyHTTPStatus(_ status: Int) -> DeliveryFailureClass {
    switch status {
    case 429, 500...599: return .source5xx
    case 400...499: return .source4xx
    default: return .unknown
    }
  }

  /// Cocoa file-WRITE family + POSIX out-of-space/quota — "your disk, not
  /// your network" (EG-1's shipped classifier).
  static func isDiskWriteError(_ ns: NSError) -> Bool {
    if ns.domain == NSCocoaErrorDomain {
      // NSFileWriteNoPermissionError is carved out above as permission_denied.
      return ns.code == NSFileWriteOutOfSpaceError || ns.code == NSFileWriteVolumeReadOnlyError
        || ns.code == NSFileWriteUnknownError
    }
    if ns.domain == NSPOSIXErrorDomain {
      return ns.code == Int(ENOSPC) || ns.code == Int(EDQUOT)
    }
    return false
  }
}
