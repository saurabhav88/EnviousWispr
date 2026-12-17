import EnviousWisprASR
import EnviousWisprCore
import Foundation

/// #1707 Phase 2: the SOLE owner of every batch-decode fault command — DEBUG
/// test infrastructure for both the Live UAT fault-injection spec (§11.1:
/// `fail_batch_decode`/`fail_every_batch_decode`, adapter-boundary forced
/// failures, unchanged from round 3) and the shared-backend overlap oracle
/// (§3.2a-i: `hold_batch_decode`/`release_batch_decode`/
/// `query_batch_decode_fault`, real-engine-boundary). `DebugFaultEndpoint`
/// (the existing TCP command dispatcher Phase 1's own fault-injection UAT
/// already uses) routes every batch-decode command here; this controller
/// dispatches to whichever backend-specific mechanism it holds a reference
/// to — not two independently-wired seams.
///
/// Constructed once in `WisprBootstrapper`, threaded through both adapters'
/// driver input structs (for the adapter-boundary faults, via
/// `KernelAdapterFactory`) and into `RecordingSessionKernel` (for the
/// kernel-side retry-start/timeout-fired timestamps) and into
/// `AppLifecycleCoordinator`'s existing `DebugFaultEndpoint` construction
/// (for the real-engine-boundary hold/release/query).
@MainActor
package final class BatchDecodeFaultController {
  /// #3735: the Whisper route's transcribe.cpp backend (it replaced `WhisperKitBackend`).
  private let whisperBackend: LiveTranscribeCppWhisperBackend?
  // #1908: widened from the concrete `ASRManagerProxy?` to the shared
  // interface — a hard downcast to the proxy type went silently dark
  // (`nil`, no build error, no test failure) the moment the composition
  // root stopped constructing `ASRManagerProxy`. Both conformers implement
  // the three `#if DEBUG` batch-decode methods this type calls.
  private let asrManager: (any ASRManagerInterface)?

  package init(
    whisperBackend: LiveTranscribeCppWhisperBackend?, asrManager: (any ASRManagerInterface)?
  ) {
    self.whisperBackend = whisperBackend
    self.asrManager = asrManager
  }

  // MARK: Adapter-boundary forced failures (§11.1)

  private enum PendingFailure {
    case none
    case next
    case every
  }

  private var parakeetPendingFailure: PendingFailure = .none
  private var whisperPendingFailure: PendingFailure = .none
  private var coherePendingFailure: PendingFailure = .none

  package func failNextBatchDecode(backend: ASRBackendType) {
    setPendingFailure(.next, backend: backend)
  }

  package func failEveryBatchDecode(backend: ASRBackendType) {
    setPendingFailure(.every, backend: backend)
  }

  package func clearBatchDecodeFault(backend: ASRBackendType) {
    setPendingFailure(.none, backend: backend)
    clearAttemptSampleCounts(backend: backend)
    #if DEBUG
      switch backend {
      case .whisper: whisperStatus8Remaining = 0
      case .parakeet, .cohere: break
      }
    #endif
  }

  private func setPendingFailure(_ value: PendingFailure, backend: ASRBackendType) {
    switch backend {
    case .parakeet: parakeetPendingFailure = value
    case .whisper: whisperPendingFailure = value
    case .cohere: coherePendingFailure = value
    }
  }

  /// Consulted by each adapter's pure attempt helper immediately before
  /// issuing its real decode call — fires only AFTER the real retry input
  /// and decode-options snapshot have been prepared (§11.1), proving the
  /// retry genuinely re-decodes real, already-captured audio. Returns `true`
  /// (and consumes a one-shot `.next`) if this attempt should force-fail;
  /// `.every` fires on every subsequent call until explicitly cleared.
  ///
  /// `sampleCount` is unconditionally recorded as this backend's most recent
  /// attempt identity (Codex r4: a Live UAT test needs a content-free way to
  /// confirm the retry actually re-decoded the SAME captured audio as the
  /// failed attempt, not a synthetic stand-in — `lastAttemptSampleCount`
  /// exposes exactly that, for both the failed attempt and the retry, in
  /// call order).
  package func shouldForceFailBatchDecode(backend: ASRBackendType, sampleCount: Int) -> Bool {
    recordAttemptSampleCount(backend: backend, sampleCount: sampleCount)
    switch backend {
    case .parakeet:
      switch parakeetPendingFailure {
      case .none: return false
      case .next:
        parakeetPendingFailure = .none
        return true
      case .every: return true
      }
    case .whisper:
      switch whisperPendingFailure {
      case .none: return false
      case .next:
        whisperPendingFailure = .none
        return true
      case .every: return true
      }
    case .cohere:
      switch coherePendingFailure {
      case .none: return false
      case .next:
        coherePendingFailure = .none
        return true
      case .every: return true
      }
    }
  }

  /// Every real batch-decode attempt this backend has issued, oldest first —
  /// content-free (sample counts only, never transcript text). A Live UAT
  /// test compares the failed attempt's entry against the retry's to confirm
  /// they decoded the same audio.
  private var attemptSampleCounts: [ASRBackendType: [Int]] = [:]

  private func recordAttemptSampleCount(backend: ASRBackendType, sampleCount: Int) {
    attemptSampleCounts[backend, default: []].append(sampleCount)
  }

  /// This backend's recorded attempt sample counts, oldest first. Empty if
  /// `shouldForceFailBatchDecode` was never consulted for this backend.
  package func attemptSampleCounts(backend: ASRBackendType) -> [Int] {
    attemptSampleCounts[backend] ?? []
  }

  /// Clears the recorded attempt identity for a backend, so a forgotten
  /// trial cannot leak sample counts into the next.
  package func clearAttemptSampleCounts(backend: ASRBackendType) {
    attemptSampleCounts[backend] = nil
  }

  // MARK: Real-engine-boundary hold/release/query (§3.2a-i)
  //
  // DEBUG-only: `TranscribeCppWhisperBackend`'s and `ASRManagerProxy`'s hold/release/
  // clear methods are themselves declared inside `#if DEBUG` (they don't
  // exist in Release), and this controller is deliberately NOT gated at the
  // type level (§ file header) — so these four methods must be individually
  // gated, or a Release build fails to compile calling symbols that aren't
  // there. The only caller, `DebugFaultEndpoint`, is itself a `#if DEBUG`
  // file, so nothing outside DEBUG ever needs these.

  #if DEBUG
    private var whisperStatus8Remaining = 0
    package func failWhisperBackendStatus8(count: Int = 2) { whisperStatus8Remaining = count }
    package func shouldForceWhisperStatus8() -> Bool {
      guard whisperStatus8Remaining > 0 else { return false }
      whisperStatus8Remaining -= 1
      return true
    }

    /// Arms a one-shot hold on the NEXT real decode call the given backend
    /// issues (`TranscribeCppWhisperBackend.armBatchDecodeHold` in-process;
    /// `ParakeetBackend.armBatchDecodeHold` across XPC via `ASRManagerProxy`).
    package func holdBatchDecode(backend: ASRBackendType, trialID: String) async {
      switch backend {
      case .whisper:
        await whisperBackend?.armBatchDecodeHold(trialID: trialID)
      case .parakeet:
        await asrManager?.armBatchDecodeHold(trialID: trialID)
      case .cohere:
        break  // No hold seam on the Cohere backend.
      }
    }

    /// Releases a previously-armed hold, letting the held decode proceed.
    package func releaseBatchDecode(backend: ASRBackendType, trialID: String) async {
      switch backend {
      case .whisper:
        await whisperBackend?.releaseBatchDecode(trialID: trialID)
      case .parakeet:
        await asrManager?.releaseBatchDecode(trialID: trialID)
      case .cohere:
        break
      }
    }

    /// Merges this controller's own kernel-side timestamps with the
    /// backend-side timestamps — read directly from `TranscribeCppWhisperBackend`
    /// in-process, or from the shared `BatchDecodeFaultSnapshotFile` for
    /// Parakeet (never over XPC — XPC replies serialize behind a pending
    /// request, so a query cannot ask the service for progress while a
    /// `transcribeSamples` reply is held pending; this is the SAME reason
    /// `XPCOperationSignalFile` exists for progress queries). A one-shot
    /// atomic snapshot read, NOT an arrival barrier — the caller is
    /// responsible for polling with a bounded deadline until the required
    /// field predicate is satisfied (§11.2).
    package func queryBatchDecodeFault(
      backend: ASRBackendType, trialID: String
    ) async -> BatchDecodeFaultQueryResult {
      let kernel = kernelTimestamps
      let backendSnapshot: BatchDecodeFaultSnapshotState?
      switch backend {
      case .whisper:
        backendSnapshot = await whisperBackend?.queryBatchDecodeFault(trialID: trialID)
      case .parakeet:
        backendSnapshot = BatchDecodeFaultSnapshotFile.shared.read()
          .flatMap { $0.trialID == trialID ? $0 : nil }
      case .cohere:
        backendSnapshot = nil
      }
      return BatchDecodeFaultQueryResult(
        kernelRetryStartedAtEpochSec: kernel.retryStartedAtEpochSec,
        kernelRetryTimeoutFiredAtEpochSec: kernel.retryTimeoutFiredAtEpochSec,
        heldDecodeEntryEpochSec: backendSnapshot?.heldDecodeEntryEpochSec,
        heldDecodeCompletionEpochSec: backendSnapshot?.heldDecodeCompletionEpochSec,
        newSessionEntryEpochSec: backendSnapshot?.newSessionEntryEpochSec,
        newSessionCompletionEpochSec: backendSnapshot?.newSessionCompletionEpochSec
      )
    }

    /// Clears all armed/held state (both backends) and the kernel-side
    /// timestamps, so a forgotten trial from one Live UAT scenario cannot
    /// leak into the next. Both backends: Whisper in-process, Parakeet
    /// across XPC via `ASRManagerProxy` — a Parakeet-only trial that skipped
    /// this call would stay held until the 30-second safety release.
    package func clearBatchDecodeFault() async {
      kernelTimestamps = KernelTimestamps()
      cohereFaults.clear()
      await whisperBackend?.clearBatchDecodeFault()
      await asrManager?.clearBatchDecodeFault()
      BatchDecodeFaultSnapshotFile.shared.clear()
    }
  #endif

  #if DEBUG
    /// #5414: the Cohere engine's one-shot forced faults. The Cohere adapter asks this once per
    /// load and once per decode; Release builds have neither the type nor the asks.
    package let cohereFaults = CohereFaultSwitches()
  #endif

  // MARK: Kernel-side timestamps (§3.3)

  private struct KernelTimestamps {
    var retryStartedAtEpochSec: Double?
    var retryTimeoutFiredAtEpochSec: Double?
  }

  /// NOT keyed by `SessionID` — the kernel's internally-minted `SessionID`
  /// and a Live UAT test's externally-chosen trial ID are minted by
  /// different parties at different times and cannot be equated (an
  /// earlier revision of this file keyed a dictionary by `sessionID` on
  /// write and by `trialID` on read, so the lookup could never hit — this
  /// controller's own doc comment already establishes "one armed trial at a
  /// time by construction," so a single un-keyed slot is both correct and
  /// simpler than threading a shared identity that does not exist).
  private var kernelTimestamps = KernelTimestamps()

  /// Called from `RecordingSessionKernel` immediately before
  /// `withMainActorOrderedDeadline`.
  package func recordRetryStarted() {
    kernelTimestamps.retryStartedAtEpochSec = Date().timeIntervalSince1970
  }

  /// Called from `RecordingSessionKernel`'s `withMainActorOrderedDeadline` `onTimeout`
  /// closure — the kernel genuinely gave up waiting on the retry.
  package func recordRetryTimeoutFired() {
    kernelTimestamps.retryTimeoutFiredAtEpochSec = Date().timeIntervalSince1970
  }
}

/// The complete six-field oracle result `query_batch_decode_fault` returns —
/// the first two honestly kernel-side, the remaining four honestly
/// backend-side, never conflated (Grounded Review r7).
package struct BatchDecodeFaultQueryResult: Sendable {
  package let kernelRetryStartedAtEpochSec: Double?
  package let kernelRetryTimeoutFiredAtEpochSec: Double?
  package let heldDecodeEntryEpochSec: Double?
  package let heldDecodeCompletionEpochSec: Double?
  package let newSessionEntryEpochSec: Double?
  package let newSessionCompletionEpochSec: Double?
}

#if DEBUG
  /// #5414: one-shot forced Cohere faults for Live UAT (a load that fails after a model switch,
  /// and a decode that reports a repeated result). Each switch is armed once and consumed by the
  /// first ask, so a forgotten arm costs one take, never a session. Values only, never text.
  @MainActor
  package final class CohereFaultSwitches {
    private var loadFailureArmed = false
    private var repeatedResultArmed = false

    package init() {}

    package func armLoadFailure() { loadFailureArmed = true }
    package func armRepeatedResult() { repeatedResultArmed = true }

    /// True once after `armLoadFailure()`: the Cohere load that asks must fail.
    package func consumeLoadFailure() -> Bool {
      guard loadFailureArmed else { return false }
      loadFailureArmed = false
      return true
    }

    /// True once after `armRepeatedResult()`: the Cohere decode that asks must report `.repeated`.
    package func consumeRepeatedResult() -> Bool {
      guard repeatedResultArmed else { return false }
      repeatedResultArmed = false
      return true
    }

    package func clear() {
      loadFailureArmed = false
      repeatedResultArmed = false
    }
  }
#endif
