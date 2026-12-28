import CryptoKit
import Foundation

/// Streaming download delegate for one manifest file — the generalized copy of
/// EG-1's delegate (#1271 Codex r1 P2 heritage; EG-1's own copy converges here
/// at Phase 3 per the epic plan): receives multi-KB chunks from URLSession's
/// serial delegate queue and appends them synchronously to the partial file —
/// constant memory, no per-byte iteration, and mid-download interruption keeps
/// every appended byte for the next resume.
///
/// Generalizations vs the EG-1 original: byte counts are reported ABSOLUTELY
/// (`onBytesWritten`) so a set-level aggregator can sum across files, and the
/// expected length gate (grounded r1 revision 6) fails a source FAST when a
/// validated response's Content-Length cannot produce the remaining expected
/// bytes — the captive-portal / intercepted-200 signature — instead of
/// streaming hundreds of MB to a guaranteed hash failure.
///
/// `@unchecked Sendable`: all mutable state is touched ONLY on URLSession's
/// serial delegate queue (single-touch by construction) plus the one-shot
/// continuation handoff guarded by `continuation`'s nil-out.
final class ChunkAppendDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  /// Why the delegate deliberately cancelled the task itself (vs a transport
  /// error, which must throw so the partial survives as a resume point).
  enum SelfCancelReason {
    case nonSuccessStatus
    case lengthMismatch(expected: Int64, contentLength: Int64, contentType: String?)
    /// The body ran past the expected size. The Content-Length gate cannot see a
    /// body sent without that header.
    case bodyTooLong
  }

  private let handle: FileHandle
  private let startingBytes: Int64
  private let expectedTotal: Int64
  private let onBytesWritten: @Sendable (Int64) -> Void
  /// The EG-1 dial: one report per ~16 MB on a serial attempt.
  static let defaultReportEvery: Int64 = 16 << 20
  /// Fired once when a 200/206 response is accepted, BEFORE body bytes stream —
  /// the fetcher persists the resume identity here so an interrupted first
  /// download still leaves a resumable pair (EG-1 Codex r2 lesson).
  private let onValidatedResponse: @Sendable (HTTPURLResponse) -> Void

  private var written: Int64
  private var bytesReceived: Int64 = 0
  private var lastReported: Int64
  /// Bytes between progress reports. #5266: a pooled job reports more often,
  /// so jobs sharing one link keep the attempt's bar moving.
  private let reportEvery: Int64
  private var response: HTTPURLResponse?
  private var writeError: Error?
  private var selfCancelReason: SelfCancelReason?
  /// The continuation + completion handoff is guarded by `handoffLock` (not the
  /// delegate queue): in the pre-start cancellation window `invalidateAndCancel()`
  /// can deliver `didCompleteWithError` BEFORE `run()` installs the continuation,
  /// so a completion that arrives first is stashed in `pendingCompletion` and the
  /// continuation picks it up — otherwise the awaiter (and any cancel drain)
  /// would hang forever (#1405 Codex r2).
  private let handoffLock = NSLock()
  private var continuation: CheckedContinuation<Completion, Never>?
  private var pendingCompletion: Completion?
  /// #5266 transfer observation, delegate-queue state like the fields above.
  private var lastBodyByteAt: ContinuousClock.Instant?
  private var acceptedResponseAt: ContinuousClock.Instant?
  private var edgeColo: String?
  private var transactions: [Observation.Transaction] = []
  /// #4443: when writing from byte 0, hash chunks inline to avoid a second full-file SSD read.
  private var streamedHasher: SHA256?

  struct Outcome {
    let response: HTTPURLResponse
    let selfCancelReason: SelfCancelReason?
    /// Body bytes actually received THIS run (truncate-aware — a 200 on a
    /// resumed request restarts the count with the restarted body), so the
    /// caller's telemetry byte accounting never undercounts.
    let bytesReceived: Int64
    /// Hex SHA-256 of the bytes written from offset 0 when no pre-existing partial contributed.
    let streamedSHA256: String?
  }

  /// #5266: what one request observed about the link, sanitized at capture
  /// (no URL, address, raw Ray ID or raw metrics object is kept). Returned with
  /// the request's one-shot result on success AND failure; optional metrics
  /// that have not arrived by completion are simply absent.
  struct Observation: Sendable {
    /// One network-loaded transaction of this GET.
    struct Transaction: Sendable, Equatable {
      let protocolName: String?
      let reusedConnection: Bool
      let connectMilliseconds: Double?
      let firstByteMilliseconds: Double?
      /// When this transaction's fetch started; used only to order
      /// transactions across overlapping GETs, never reported.
      var startedAt: Date? = nil
    }
    /// Body bytes the file writer accepted during this request; pre-existing
    /// bytes are excluded and a failed request still reports what it wrote.
    var acceptedBytes: Int64 = 0
    var requestStartedAt: ContinuousClock.Instant?
    var lastBodyByteAt: ContinuousClock.Instant?
    /// When a 200/206 artifact response was accepted (response order).
    var acceptedResponseAt: ContinuousClock.Instant?
    /// The anchored three-letter `CF-Ray` suffix of the accepted response.
    var edgeColo: String?
    /// Identifies this GET so the fetcher can confirm it after verification.
    var id = UUID()
    /// The delegate sets it when the request completed with its body written
    /// and no self-cancel; the fetcher records it false and confirms it only
    /// after the object passes size and SHA-256.
    var transferSucceeded = false
    var transactions: [Transaction] = []
  }

  /// The one-shot result plus its observation.
  struct Completion {
    let result: Result<Outcome, Error>
    var observation: Observation
  }

  /// `CF-Ray: <id>-<COLO>`: only an anchored suffix of exactly three ASCII
  /// capital letters is kept; anything else is absent. The Ray ID itself is
  /// never returned.
  static func coloSuffix(fromCFRay value: String?) -> String? {
    guard let value, let dash = value.lastIndex(of: "-") else { return nil }
    let suffix = value[value.index(after: dash)...]
    guard value.startIndex < dash, suffix.count == 3,
      suffix.unicodeScalars.allSatisfy({ ("A"..."Z").contains($0) })
    else { return nil }
    return String(suffix)
  }

  init(
    handle: FileHandle, startingBytes: Int64, expectedTotal: Int64,
    reportEvery: Int64 = ChunkAppendDelegate.defaultReportEvery,
    onBytesWritten: @escaping @Sendable (Int64) -> Void,
    onValidatedResponse: @escaping @Sendable (HTTPURLResponse) -> Void = { _ in }
  ) {
    self.reportEvery = reportEvery
    self.handle = handle
    self.startingBytes = startingBytes
    self.expectedTotal = expectedTotal
    self.onBytesWritten = onBytesWritten
    self.onValidatedResponse = onValidatedResponse
    self.written = startingBytes
    self.lastReported = startingBytes
    self.streamedHasher = startingBytes == 0 ? SHA256() : nil
  }

  func run(request: URLRequest) async -> Completion {
    // delegateQueue nil → URLSession creates its own SERIAL queue. The
    // delegate's single-touch state and in-order FileHandle appends depend on
    // serial delivery (EG-1 Codex r5 P1).
    let session = URLSession(configuration: Self.configuration, delegate: self, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    // Create the data task BEFORE installing the cancellation handler. If the
    // enclosing Task is already cancelled on arrival, `withTaskCancellationHandler`
    // may run `onCancel` (→ `invalidateAndCancel()`) before the operation body;
    // creating the task there would throw "Task created in a session that has
    // been invalidated" and crash. #1371's new cancel-on-wedge makes that window
    // reachable. Creating it up front means the task always exists before any
    // invalidation; a post-invalidation `resume()` is a safe no-op that completes
    // as cancelled.
    let dataTask = session.dataTask(with: request)
    // #5266: the throughput interval starts at the GET launch, not at session
    // or task construction. Nil when cancellation won before launch.
    var launchedAt: ContinuousClock.Instant?
    var completion = await withTaskCancellationHandler {
      await withCheckedContinuation { (cont: CheckedContinuation<Completion, Never>) in
        handoffLock.lock()
        // Completion already delivered (cancel won the pre-start window)? Take it
        // now instead of installing a continuation nothing will resume.
        if let pending = pendingCompletion {
          pendingCompletion = nil
          handoffLock.unlock()
          cont.resume(returning: pending)
          return
        }
        continuation = cont
        handoffLock.unlock()
        launchedAt = ContinuousClock.now
        dataTask.resume()
      }
    } onCancel: {
      session.invalidateAndCancel()
    }
    completion.observation.requestStartedAt = launchedAt
    return completion
  }

  /// Constrained/expensive network access is ALLOWED — a deliberate policy
  /// decision (contract §5a / D4 §6), not a default-by-omission: a first-run
  /// user on a hotspot chose to set up now; silently deferring the fetch
  /// strands onboarding, which is the #1339 UX by our own hand.
  static var configuration: URLSessionConfiguration {
    let config = URLSessionConfiguration.default
    config.allowsExpensiveNetworkAccess = true
    config.allowsConstrainedNetworkAccess = true
    // #5266: model bytes always come from the network and are hash-verified;
    // an HTTP cache would keep copies of model files on disk and replay an
    // old response (with its old CF-Ray) on a reinstall.
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    if let stubs = protocolClassesForTesting {
      config.protocolClasses = stubs
    }
    return config
  }

  /// Test seam: URLProtocol stubs for the transport-semantics tests
  /// (200-ignores-Range truncate, 416, length-mismatch fast fail). Never set
  /// in production. `nonisolated(unsafe)`: written once before a test's
  /// fetch, read at session construction.
  nonisolated(unsafe) static var protocolClassesForTesting: [AnyClass]?

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask,
    didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    guard let http = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      return
    }
    self.response = http
    // Server ignored the Range header (200 on a resumed request): the body is
    // the WHOLE object, so the already-written prefix must go.
    if http.statusCode == 200, startingBytes > 0 {
      do {
        try handle.truncate(atOffset: 0)
        written = 0
        lastReported = 0
        streamedHasher = SHA256()
      } catch {
        writeError = error
        streamedHasher = nil
        completionHandler(.cancel)
        return
      }
    } else if http.statusCode == 206, startingBytes > 0 {
      streamedHasher = nil
    }
    // Non-success statuses (416, 5xx) carry no useful body — stop here; the
    // caller maps the recorded status to its failure class.
    if http.statusCode != 200, http.statusCode != 206 {
      selfCancelReason = .nonSuccessStatus
      streamedHasher = nil
      completionHandler(.cancel)
      return
    }
    // Length gate (grounded r1 revision 6): a validated response whose
    // Content-Length cannot complete the file is a wrong object — captive
    // portal HTML, truncated CDN object — fail this source before streaming.
    let remaining = http.statusCode == 200 ? expectedTotal : expectedTotal - written
    if let lengthHeader = http.value(forHTTPHeaderField: "Content-Length"),
      let contentLength = Int64(lengthHeader), contentLength != remaining
    {
      selfCancelReason = .lengthMismatch(
        expected: remaining, contentLength: contentLength,
        contentType: http.value(forHTTPHeaderField: "Content-Type"))
      streamedHasher = nil
      completionHandler(.cancel)
      return
    }
    acceptedResponseAt = ContinuousClock.now
    edgeColo = Self.coloSuffix(fromCFRay: http.value(forHTTPHeaderField: "CF-Ray"))
    onValidatedResponse(http)
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    // #5266: arrival time is stamped on callback entry, even when the write then
    // fails, so the interval measures arrivals and excludes the synchronous disk
    // write. Bytes count only once they are written.
    lastBodyByteAt = ContinuousClock.now
    // A cancelled task can still deliver a queued chunk.
    guard selfCancelReason == nil else { return }
    do {
      // Never write past the expected size: a server could otherwise fill the disk
      // before the size and hash gates see the file. The partial is emptied, so the
      // caller's size gate refuses it however the network split the body.
      if written + Int64(data.count) > expectedTotal {
        selfCancelReason = .bodyTooLong
        streamedHasher = nil
        dataTask.cancel()
        try handle.truncate(atOffset: 0)
        return
      }
      try handle.write(contentsOf: data)
      streamedHasher?.update(data: data)
      written += Int64(data.count)
      bytesReceived += Int64(data.count)
      // Report every ~16 MB to keep the UI live without churn (EG-1 dial).
      if written - lastReported >= reportEvery {
        lastReported = written
        onBytesWritten(written)
      }
    } catch {
      writeError = error
      dataTask.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    transactions = metrics.transactionMetrics.compactMap { transaction in
      guard transaction.resourceFetchType == .networkLoad else { return nil }
      func milliseconds(_ start: Date?, _ end: Date?) -> Double? {
        guard let start, let end, end >= start else { return nil }
        return end.timeIntervalSince(start) * 1_000
      }
      return Observation.Transaction(
        protocolName: transaction.networkProtocolName,
        reusedConnection: transaction.isReusedConnection,
        connectMilliseconds: milliseconds(transaction.connectStartDate, transaction.connectEndDate),
        firstByteMilliseconds: milliseconds(
          transaction.requestStartDate, transaction.responseStartDate),
        startedAt: transaction.fetchStartDate)
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) {
    let result: Result<Outcome, Error>
    if let writeError {
      result = .failure(writeError)
    } else if let error, selfCancelReason == nil {
      // A REAL transport error mid-body must throw — the partial is a valid
      // resume point, and returning "success" here would route it into checksum
      // verification, which deletes it (EG-1 Codex r3). Only OUR deliberate
      // self-cancel returns the response for status/length mapping.
      result = .failure(error)
    } else if let response {
      onBytesWritten(written)
      let streamedSHA256: String?
      if error == nil, selfCancelReason == nil, written == expectedTotal,
        let hasher = streamedHasher
      {
        streamedSHA256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
      } else {
        streamedSHA256 = nil
      }
      streamedHasher = nil
      result = .success(
        Outcome(
          response: response, selfCancelReason: selfCancelReason, bytesReceived: bytesReceived,
          streamedSHA256: streamedSHA256))
    } else {
      result = .failure(error ?? URLError(.unknown))
    }
    var observation = Observation()
    observation.acceptedBytes = bytesReceived
    observation.lastBodyByteAt = lastBodyByteAt
    observation.acceptedResponseAt = acceptedResponseAt
    observation.edgeColo = edgeColo
    if case .success(let outcome) = result, outcome.selfCancelReason == nil {
      observation.transferSucceeded = true
    }
    observation.transactions = transactions
    let completion = Completion(result: result, observation: observation)
    // Hand off under the lock: if `run()` has not installed the continuation yet
    // (pre-start cancellation window), stash the result for it to pick up so the
    // completion is never dropped (#1405 Codex r2).
    handoffLock.lock()
    if let cont = continuation {
      continuation = nil
      handoffLock.unlock()
      cont.resume(returning: completion)
    } else {
      pendingCompletion = completion
      handoffLock.unlock()
    }
  }
}
