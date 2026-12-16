import Foundation

/// Failure taxonomy for delivery attempts — the closed set from contract §7 /
/// D3 §1 (delivery-owned classes only; `runtime_load_failed` /
/// `runtime_compile_failed` / `watchdog_fired` / `external_runtime_failed`
/// are emitted by backend adapters and the stall guard, never by this layer;
/// `constrained_network_deferred` is RESERVED and unbuilt in v1).
///
/// New classes require a D3 amendment, never an ad-hoc string.
public enum DeliveryFailureClass: String, Sendable, Equatable {
  case sourceUnreachable = "source_unreachable"
  case sourceTimeout = "source_timeout"
  case source5xx = "source_5xx"
  case source4xx = "source_4xx"
  case integrityMismatch = "integrity_mismatch"
  case insufficientDisk = "insufficient_disk"
  case permissionDenied = "permission_denied"
  case cacheRepairFailed = "cache_repair_failed"
  case cancelled = "cancelled"
  case unknown = "unknown"
}

/// A terminal delivery failure: exactly one class plus an optional
/// content-free detail (HTTP status, URLError code, component name,
/// `length_mismatch`, `intercepted_network`, `manifest_invalid` — never URLs
/// with user data, never content).
public struct DeliveryFailure: Error, Sendable, Equatable {
  public let reason: DeliveryFailureClass
  public let detail: String?
  /// The source whose failure terminated the attempt (nil when no source was
  /// involved, e.g. preflight rejection).
  public let failingSourceID: String?
  /// Phase 2 (#1405): true when this is a transient network/HTTP condition
  /// worth a bounded same-source retry (with Range-resume) before failover.
  /// Stamped at failure construction (transport classifier / HTTP-status sites)
  /// so the failover loop reads one structured flag, never re-parses `detail`.
  /// Not part of the D3/§7 telemetry taxonomy — a retry-policy hint only.
  public let retryableTransient: Bool
  /// Phase 2 (#1405): server-directed wait in seconds parsed from a 429/503
  /// `Retry-After` header, when present; nil otherwise.
  public let retryAfter: TimeInterval?
  /// #5414: for a preflight `insufficientDisk`, the free bytes the attempt asked for; nil
  /// otherwise. Screens subtract the live free space to say how much is still missing.
  public let requiredBytes: Int64?

  public init(
    reason: DeliveryFailureClass, detail: String? = nil, failingSourceID: String? = nil,
    retryableTransient: Bool = false, retryAfter: TimeInterval? = nil,
    requiredBytes: Int64? = nil
  ) {
    self.reason = reason
    self.detail = detail
    self.failingSourceID = failingSourceID
    self.retryableTransient = retryableTransient
    self.retryAfter = retryAfter
    self.requiredBytes = requiredBytes
  }
}

/// Observable per-identity delivery state (D6 states 1-5/7-11 map onto these;
/// rendering belongs to the app layer — one stream, two renderers).
public enum DeliveryState: Sendable, Equatable {
  case notReady
  /// Preflight + staging setup + existing-cache validation (D6 states 1 and 4
  /// share this phase; `validating` distinguishes copy).
  case preparing(validatingExistingCache: Bool)
  case downloading(fractionCompleted: Double, bytesWritten: Int64, totalBytes: Int64)
  case verifying
  case admitted
  case cancelled(resumable: Bool)
  case failed(DeliveryFailure)
}

/// Cooperative-cancel outcome (D4 §3): resolves only after the 5-point
/// guarantee holds (no partial in final cache, staging resumable-or-deleted,
/// no marker, session drained, exactly one cancel event).
public enum CancelOutcome: Sendable, Equatable {
  /// A live attempt was cancelled and drained.
  /// If superseded while draining, `resumable` describes what this attempt left in staging when it drained.
  case cancelled(resumable: Bool)
  /// Nothing was in flight for this identity.
  case nothingToCancel
}

/// #5266 (plan §3.5, D3): the speed fields `attempt_completed` adds. Every
/// optional is nil when the attempt did not observe it; nothing is defaulted.
public struct AttemptSpeed: Sendable, Equatable {
  /// under_1mbs / 1_5mbs / 5_20mbs / 20_50mbs / over_50mbs (MiB per second).
  public let throughputBucket: String?
  /// The most common `networkProtocolName` over the attempt's GET transactions.
  public let httpProtocol: String?
  /// under_50 / 50_150 / 150_400 / over_400 milliseconds.
  public let connectMsBucket: String?
  /// under_50 / 50_150 / 150_400 / over_400 milliseconds.
  public let ttfbMsBucket: String?
  /// The three-letter `CF-Ray` suffix only.
  public let edgeColo: String?
  /// The configured file-job cap read at the accepted fetch; not measured overlap.
  public let parallelFiles: Int
  /// The same value `attemptStarted` carried for this attempt.
  public let resumed: Bool

  public init(
    throughputBucket: String?, httpProtocol: String?, connectMsBucket: String?,
    ttfbMsBucket: String?, edgeColo: String?, parallelFiles: Int, resumed: Bool
  ) {
    self.throughputBucket = throughputBucket
    self.httpProtocol = httpProtocol
    self.connectMsBucket = connectMsBucket
    self.ttfbMsBucket = ttfbMsBucket
    self.edgeColo = edgeColo
    self.parallelFiles = parallelFiles
    self.resumed = resumed
  }
}

/// Telemetry vocabulary published by the controller and mapped 1:1 by the
/// AppKit bridge onto D3's `model_delivery.*` events. The controller never
/// imports Services (dependency direction); it speaks values, the bridge
/// speaks PostHog.
public enum DeliveryEvent: Sendable, Equatable {
  case attemptStarted(resumed: Bool)
  case attemptCompleted(
    durationBucket: String, bytesDownloadedBucket: String, sourcesUsed: Int,
    finalSourceID: String, repairedComponentsCount: Int, speed: AttemptSpeed)
  case attemptFailed(reason: DeliveryFailureClass, failingSourceID: String?, detail: String?)
  /// `fromSourceID`/`toSourceID` exist for the LOCAL log and nothing else
  /// (#2135). `reason` alone cannot say which mirror fell over or which took
  /// over, and "a mirror fell over" is the whole diagnostic value of this
  /// event — the values are discarded inside `ManifestFetchTask` before the
  /// event is built, so `emit` cannot recover them. The telemetry bridge
  /// deliberately ignores both, so no PostHog name or property changes.
  case sourceFailover(
    reason: DeliveryFailureClass, fromSourceID: String, toSourceID: String)
  case validationRepair(componentsCount: Int, trigger: ValidationTrigger)
  case cancel(phaseAtCancel: String, resumable: Bool)
  case flagActive(flag: String, value: String)
  /// A model became available WITHOUT a fetch (D6 rows 11/16 fast paths).
  /// `attemptCompleted` only fires after a real fetch+verify+promote, so
  /// without this the two no-fetch admission paths — a warm relaunch's marker
  /// fast path and the first-launch in-place adoption of an existing file —
  /// are invisible in the field, and "delivery success" would exclude exactly
  /// the cache-hit/adoption successes (#1363 Decision E). Deduped once per
  /// identity per process per reason so warm reopen/reselect/retry can't
  /// inflate an availability signal into an attempt count (16.3).
  case admittedWithoutFetch(reason: AdmissionReason)

  /// Why a model was available without fetching.
  public enum AdmissionReason: String, Sendable {
    /// A valid admission marker already existed (warm relaunch).
    case markerFastPath = "marker_fast_path"
    /// An unmarked but byte-correct existing file was verified + adopted in
    /// place (first launch of a build on an existing install — the #1363 EG-1
    /// migration case).
    case adoptedInPlace = "adopted_in_place"
  }

  /// D3 `validation_repair.trigger` values (`load_miss` added by the Phase 2
  /// grounded review — the adapter's one-shot repair after a cache-only load
  /// failure).
  public enum ValidationTrigger: String, Sendable {
    case firstAdmission = "first_admission"
    case markerMismatch = "marker_mismatch"
    case manual
    case loadMiss = "load_miss"
  }
}

/// Monotonic sequence for delivery-state PUBLICATION order (#1386 PR-2b).
/// Controller state observers run on the controller actor in publish order, but
/// re-hopping each update to MainActor in its own Task loses that order — a
/// delayed `.downloading` can overwrite a later `.admitted`. Mint a sequence
/// inside the observer (publish order), then drop MainActor applications older
/// than the last applied. One canonical type: `ModelDeliveryHome` (Parakeet/EG-1
/// projections, including Whisper's) uses it.
public final class DeliveryStateSequencer: @unchecked Sendable {
  private let lock = NSLock()
  private var value: UInt64 = 0

  public init() {}

  public func next() -> UInt64 {
    lock.withLock {
      value &+= 1
      return value
    }
  }
}
