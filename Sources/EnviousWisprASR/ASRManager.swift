@preconcurrency import AVFoundation
import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// Manages ASR backend selection and delegates transcription calls.
@MainActor
@Observable
public final class ASRManager: ASRManagerInterface {
  public private(set) var activeBackendType: ASRBackendType = .parakeet
  public private(set) var isModelLoaded = false {
    // #3546 §3.7: a model that is no longer loaded no longer serves.
    didSet {
      if isModelLoaded {
        modelFreedByIdleUnload = false
      } else {
        publishedSelection = nil
      }
    }
  }
  /// #5626: nothing is loaded because "Unload model after" freed it, so a press may record
  /// while it loads again. Any other unload, a switch or a failed load clears it.
  public private(set) var modelFreedByIdleUnload = false
  /// #3546 §3.7 T1: the Parakeet request the current READY model was loaded
  /// from, set at the same publish that reports `didPublishLoad`. `nil` while
  /// nothing is loaded, after an unload or backend switch, and for a backend
  /// that loads without a request (an injected mock).
  package private(set) var publishedSelection: ParakeetModelSelection? {
    // #3546 §3.7 T3: publish, failed publish, unload and switch all pass through here.
    didSet { if publishedSelection != oldValue { reportModelScope() } }
  }

  /// #3546 §3.7 T3: Parakeet's crash-report model tags, owned by `ASRModelScopeOwner`.
  /// `scopeRequested` and `scopePhase` describe the latest physical load; the serving
  /// model is always `publishedModelIdentity`.
  package var modelScopeOwner: ASRModelScopeOwner = .shared
  private var scopeSequence: UInt64 = 0
  private var scopeRequested: ASRModelIdentity?
  private var scopePhase: ASRModelScopeOwner.Phase?

  private func reportModelScope() {
    scopeSequence &+= 1
    modelScopeOwner.observe(
      .parakeet, sequence: scopeSequence,
      snapshot: .init(requested: scopeRequested, phase: scopePhase, serving: publishedModelIdentity)
    )
  }

  /// A cancelled, superseded or user-cancelled load is `cancelled`; anything else failed.
  static func scopePhase(after error: any Error) -> ASRModelScopeOwner.Phase {
    error is CancellationError || error is ASRLoadCancelledError
      || error is ASRLoadSupersededError ? .cancelled : .failed
  }

  public var publishedModelIdentity: ASRModelIdentity? { publishedSelection?.modelIdentity }

  public private(set) var isStreaming = false

  // Download progress — updated in-process during loadModel().
  /// #1707 Phase 3 (§3.2, row 7) / #1741 Chunk 3 — the mutation-side capability
  /// guarding `unloadModel()`'s idle-timer unload, a background actor unrelated
  /// to any active session, so recovery must never race it. Required at
  /// construction (no default) — replaces the old defaulted
  /// `tryBeginEngineMutation`/`endEngineMutation`/`wakeRecoveryIfOwed` closure
  /// triplet. `package`, not `public`: `EnviousWisprASR` is an exported
  /// library product and `EngineMutationScope` is itself only
  /// `package`-visible, so a wider property could not hold it.
  package let engineMutationScope: EngineMutationScope
  /// Issue #445: in-process variant, fed from `loadModel()`'s progress
  /// callback on the same event-driven basis `ASRManagerProxy`'s XPC round
  /// trip already uses — never a fixed cadence (#1908: forwarding a timer
  /// tick here would manufacture progress the kernel counts as real).
  public var loadProgressTickReporter: (@MainActor @Sendable (Date?, String) -> Void)?
  /// #3546: the Parakeet load request, one snapshot per physical load. It
  /// replaced the two settable members below (reasons kept verbatim):
  ///
  /// `parakeetCacheOnly`, from `ASRManagerInterface`:
  /// #1348 Phase 2: when true, Parakeet loads are delivery-managed cache-only
  /// (the host admits verified bytes first; the load layer may never
  /// download). Set by `ParakeetEngineAdapter` from the delivery flag before
  /// each warm-up. Both conformers honor it on their Parakeet prepare path.
  ///
  /// `parakeetModelDirectory`, from `ASRManagerInterface`:
  /// #2483: the Parakeet install directory the HOST selected. Set by
  /// `ParakeetEngineAdapter` alongside `parakeetCacheOnly` before each warm-up.
  /// Both conformers pass it to their Parakeet prepare path; neither resolves a
  /// directory of its own, because every default they could reach is
  /// FluidAudio's shared cache, which EnviousWispr does not own.
  ///
  /// **OPTIONAL, and that is the enforcement (#2697).** It was non-optional with
  /// a default, and the default silently answered an assumed location — so a
  /// caller that never reached the host's assignment got a working-looking path
  /// instead of an error, and a REFUSAL by the location seam was indistinguishable
  /// from a missing manifest. `nil` means nobody has said where the model is, and
  /// both conformers refuse to load rather than guess. A non-optional URL would
  /// only have forced initialisation, not prevented initialisation with another
  /// guess.
  ///
  /// `parakeetModelDirectory`, from this class:
  /// #2483: see `ASRManagerProxy.parakeetModelDirectory`. The default is OUR
  /// directory, never the vendor's, so an entry point that loads without going
  /// through `ParakeetEngineAdapter` — `ActiveEngineOperation.load` does exactly
  /// that — cannot reach FluidAudio's shared tree by omission.
  ///
  /// The provider is the same instance the adapter writes, so that entry point
  /// reads the same request the adapter's warm-up chose. `package`, not
  /// `public`, for the same reason as `engineMutationScope`.
  package let parakeetSelection: ParakeetSelectionProvider
  /// #1908: this manager's `loadModel()` progress also lands in the shared
  /// file, matching `ASRManagerProxy`'s existing opt-in — the sessionless
  /// warm-up wedge guard depends on it regardless of transport.
  public var feedsSharedProgressFile: Bool { true }
  private var idleTimer: Timer?
  private var lastTranscriptionTime: Date?
  /// Single-flight guard: if a load is already in progress, callers await it instead of starting a new one.
  private var inFlightLoadTask: Task<Void, any Error>?

  /// #959 readiness-integrity token (see `ASRManagerProxy.loadGeneration`).
  private var loadGeneration: UInt64 = 0

  /// #1908 round 11: real overlap IS reachable — a deadline-abandoned
  /// `startStreaming()` attempt's underlying vendor call is NOT serialized
  /// against a fresh recording that starts right after (cancel-then-restart),
  /// and `BenchmarkSuite`'s "Run Pipeline Benchmark" diagnostic calls
  /// `startStreaming()` directly, bypassing the kernel's session serialization
  /// entirely. Four rounds of generation-comparison patches each closed one
  /// interleaving and left the next; the closed-form fix is ADMISSION, not
  /// comparison: `streamingStartInFlight` stays `true` from the moment a
  /// start is accepted until the underlying attempt actually unwinds —
  /// through its deadline firing AND past it, all the way to the vendor call
  /// itself returning — not just until the deadline expires. A second
  /// attempt while admission is held is refused outright (throws
  /// `CancellationError()`, caller falls back to batch) rather than raced
  /// against the first; there is no "which one is newer" question left to
  /// get wrong.
  private var streamingStartInFlight = false
  /// #2787: is a vendor decode call running right now, whoever is waiting.
  public let vendorDecodeOccupancy = VendorDecodeOccupancy()
  /// #2787: observation only — fired once per vendor chunk the active backend
  /// reports as scheduled during a batch `transcribe`. The adapter turns it
  /// into an `.observation` finalize tick for the kernel's checkpoint.
  public var onVendorDecodeChunkScheduled: (@MainActor @Sendable () -> Void)?
  /// #2918: the active backend's 0...1 transcription progress for the NEXT `transcribe` call,
  /// installed per call beside the chunk observer and cleared by the backend on exit. The
  /// file import's Working card is the consumer; dictation installs none.
  public var onTranscriptionProgress: (@MainActor @Sendable (Double) -> Void)?
  /// This attempt's identity, supplied by the caller (`ParakeetEngineAdapter`
  /// mints a fresh one per `beginSession()`) rather than an internal counter,
  /// so `cancelInFlightStreamingStart(attemptID:)` can name exactly the
  /// attempt it means to abandon.
  private var streamingStartID: UUID?
  /// #1908 round 8: the current in-flight attempt's PARAKEET-BACKEND-level
  /// identity, captured synchronously before entering the vendor call so
  /// `cancelInFlightStreamingStart()` can invalidate that specific backend
  /// generation too if the caller gives up while this is still suspended
  /// there — closing the gap where an abandoned attempt's late vendor
  /// completion still passed `ParakeetBackend`'s OWN generation check
  /// (nothing had told it the manager gave up) and leaked a live streaming
  /// session. `nil` for a non-Parakeet backend. Kept addressable past a
  /// successful publish too (round 10): the outer `withMainActorOrderedDeadline` can
  /// still resolve in the timeout's favor just after the backend publishes,
  /// and that late invalidation still needs a target to reclaim.
  private var streamingStartBackendAttempt: (backend: ParakeetBackend, generation: UInt64)?

  /// #959 single-flight identity (see `ASRManagerProxy.loadTaskSeq`).
  private var loadTaskSeq: UInt64 = 0
  private var activeLoadTaskID: UInt64 = 0

  /// #1908: the pending `loadModel()` caller(s)' escape hatch. `loadModel()`
  /// races the real vendor work against this continuation; `cancelInFlightLoad()`
  /// resumes it directly with `ASRLoadCancelledError` so a caller is released
  /// even when the underlying vendor call does not observe `Task.isCancelled`
  /// (confirmed it does not — FluidAudio's loader ignores cancellation).
  /// Ports `ASRManagerProxy.pendingLoadCompletion`'s exact contract: resumed
  /// on EVERY exit path, never left dangling. `OneShotContinuationASR` also
  /// lives in this module so it survives `ASRManagerProxy`'s eventual deletion.
  private var pendingLoadCompletion: OneShotContinuationASR<Void>?

  /// Bump the load generation so an in-flight load completion is superseded, and
  /// log the `ready → notReady` transition tagged with cause. Called before any
  /// supersession early-return. Ordinary session discard never calls this.
  private func invalidateCurrentLoadGeneration(cause: String) {
    loadGeneration &+= 1
    // #3546 §3.7 T3: the load in flight no longer counts.
    if scopePhase == .loading {
      scopePhase = .cancelled
      reportModelScope()
    }
    if isModelLoaded {
      Task {
        await AppLogger.shared.log(
          "[ASRManager] readiness ready→notReady (cause=\(cause)) backend=\(activeBackendType.rawValue)",
          level: .info, category: "ASR"
        )
      }
    }
  }

  // Phase G5: existential-typed for test injection. Production callers pass
  // nothing; the default factory preserves today's wiring exactly. Tests pass
  // a factory returning a fake that reports `isReady=true` without a real
  // model load, unblocking reset-branch coverage in `setInitialBackendType`
  // and `switchBackend`.
  //
  // #1908: a FACTORY, not a stored instance — every `loadModel()` attempt
  // constructs a FRESH backend and only publishes it into `parakeetBackend`
  // on success, mirroring `ASRServiceHandler.swift:58-89`'s existing
  // fresh-backend-per-load behavior across XPC helper respawns. An abandoned
  // or wedged attempt's candidate is therefore never the instance any other
  // caller (`transcribe`, `startStreaming`, `unloadModel`, …) can reach —
  // closing the race a shared single instance would otherwise have. Tests
  // that inject a factory returning the SAME fake every call keep their
  // existing sequential-behavior assertions unchanged (identity comparisons
  // in `loadModel()` below become no-ops for them); a test proving the
  // abandon-then-retry race must inject a factory returning DISTINCT fakes.
  private let parakeetBackendFactory: () -> any ASRBackend
  private var parakeetBackend: any ASRBackend

  /// #1908: FluidAudio's `ModelHub.offlineMode` (`ParakeetBackend.configureOfflineMode`)
  /// is a process-global static, NOT scoped to any one backend instance —
  /// fresh-backend-per-attempt does not isolate it (grounded review round 2).
  /// Serialize admission so a load attempt whose vendor call has not yet
  /// returned holds this value until it does; a conflicting-mode attempt is
  /// refused before it can race the write, a same-mode attempt proceeds
  /// (writing the identical value again is harmless — order cannot change
  /// what a concurrent reader observes when every writer agrees on the value).
  private var offlineModeAdmittedValue: Bool?
  private var offlineModeAdmissionCount = 0

  /// `internal`, not `private`, only so a test can hold a conflicting mode
  /// (#3546: a refused attempt must spend no Ultra load attempt).
  func admitOfflineMode(cacheOnly: Bool) throws {
    if let admitted = offlineModeAdmittedValue {
      guard admitted == cacheOnly else {
        throw ParakeetOfflineModeConflictError()
      }
      offlineModeAdmissionCount += 1
      return
    }
    offlineModeAdmittedValue = cacheOnly
    offlineModeAdmissionCount = 1
  }

  func releaseOfflineModeAdmission() {
    guard offlineModeAdmissionCount > 0 else { return }
    offlineModeAdmissionCount -= 1
    if offlineModeAdmissionCount == 0 {
      offlineModeAdmittedValue = nil
      let waiters = offlineModeWaiters
      offlineModeWaiters.removeAll()
      waiters.values.forEach { $0.resume() }
    }
  }

  /// #3972: EnviousMeet's engine, refused by `admitOfflineMode` because another load holds
  /// the other mode, waits here for that load's release instead of failing its meeting. The
  /// signal is the release itself; nothing polls. Dictation never calls this and its admission
  /// is unchanged. Returns once `cacheOnly` would be admitted; throws `CancellationError` if
  /// the caller is cancelled while waiting (its waiter is removed).
  func waitUntilOfflineModeAdmissible(cacheOnly: Bool) async throws {
    while let admitted = offlineModeAdmittedValue, admitted != cacheOnly {
      try Task.checkCancellation()
      let id = UUID()
      await withTaskCancellationHandler {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          if Task.isCancelled {
            continuation.resume()
            return
          }
          offlineModeWaiters[id] = continuation
          offlineModeWaiterRegisteredForTesting?()
        }
      } onCancel: {
        Task { @MainActor [weak self] in self?.offlineModeWaiters.removeValue(forKey: id)?.resume() }
      }
    }
    try Task.checkCancellation()
  }

  private var offlineModeWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]

  /// Called each time a waiter parks in `waitUntilOfflineModeAdmissible`, so a test knows it is
  /// parked without polling.
  var offlineModeWaiterRegisteredForTesting: (@MainActor () -> Void)?

  /// Waiters parked in `waitUntilOfflineModeAdmissible`, for tests.
  var offlineModeWaiterCount: Int { offlineModeWaiters.count }

  package init(
    engineMutationScope: EngineMutationScope,
    parakeetSelection: ParakeetSelectionProvider,
    parakeetBackendFactory: @escaping () -> any ASRBackend = { ParakeetBackend() }
  ) {
    self.engineMutationScope = engineMutationScope
    self.parakeetSelection = parakeetSelection
    self.parakeetBackendFactory = parakeetBackendFactory
    self.parakeetBackend = parakeetBackendFactory()
  }

  /// The active backend WHEN THIS MANAGER OWNS IT — nil for Whisper.
  ///
  /// #1386 PR-2 made this manager Parakeet-only. It used to construct its own
  /// WhisperKit backend, which was never the instance real dictation used: the
  /// kernel driver builds its own and drives it through `WhisperEngineAdapter`
  /// (`WisprBootstrapper.swift:282`). So this was a duplicate model owner reachable
  /// only from crash recovery and Diagnostics — and under the default
  /// `ASRManagerProxy` those two crossed XPC and had the helper build a THIRD one
  /// (`ASRServiceHandler.swift:77`), where no in-process relocation gate can reach
  /// it. A model mapped behind the gate's back is exactly what PR-2 forbids, so
  /// the Whisper engine is gone from here entirely and both callers route through the
  /// gated adapter instead. XPC stays Parakeet-only, as the architecture intends.
  ///
  /// `activeBackendType` still tracks BOTH engines: it is this manager's
  /// bookkeeping/reporting answer (`EngineCoordinator`, `BackendMetadata`,
  /// telemetry), not a claim of ownership.
  private var activeBackend: (any ASRBackend)? {
    activeBackendType == .parakeet ? parakeetBackend : nil
  }

  /// Whether the active backend supports streaming ASR. False when the active
  /// engine is not this manager's — the honest answer to "can I stream through
  /// YOU", which is what every caller here is actually asking.
  public var activeBackendSupportsStreaming: Bool {
    get async {
      guard let activeBackend else { return false }
      return await activeBackend.supportsStreaming
    }
  }

  /// Set the backend type synchronously at app startup. No unload (nothing loaded yet).
  /// Must be called before any loadModel() or warmup task.
  public func setInitialBackendType(_ type: ASRBackendType) {
    activeBackendType = type
    isModelLoaded = false
    isStreaming = false
  }

  /// Switch to a different backend. Unloads the previous one if it is ours.
  public func switchBackend(to type: ASRBackendType) async {
    // #959: same-backend no-op guard FIRST so it never supersedes a valid load.
    guard type != activeBackendType else { return }
    invalidateCurrentLoadGeneration(cause: "switch")
    // #959 (Codex code-diff P2): retire the old backend's in-flight load task so
    // a later `loadModel()` for the new backend starts fresh, not joins the stale.
    inFlightLoadTask?.cancel()
    inFlightLoadTask = nil
    // #1908: deliberately NOT resuming `pendingLoadCompletion` here — that
    // early-release is scoped to `cancelInFlightLoad()` only (matching
    // `ASRManagerProxy`, which never touches `pendingLoadCompletion` from its
    // own switch/unload paths either). A switch is an ORDINARY lifecycle
    // transition, not a hung load recovery; a caller still awaiting the
    // superseded load keeps its existing, tested contract — it observes the
    // real work finish and gets `ASRLoadSupersededError()` from the
    // generation check in `performLoad`, unchanged.
    //
    // Switching AWAY from Whisper unloads nothing here: the adapter owns that
    // model's lifecycle, and the instance this manager used to unload was never
    // the one holding real weights.
    await activeBackend?.unload()
    activeBackendType = type
    isModelLoaded = false
    modelFreedByIdleUnload = false
    isStreaming = false
  }

  /// Load the active backend's model. Single-flight: concurrent callers await the same task.
  public func loadModel() async throws {
    // If a load is already in progress, await it instead of starting a new one.
    if let existing = inFlightLoadTask {
      try await existing.value
      return
    }

    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      try await self.performLoadRacingCancellation()
    }
    loadTaskSeq &+= 1
    let myTaskID = loadTaskSeq
    inFlightLoadTask = task
    activeLoadTaskID = myTaskID
    // #959 (Codex code-diff P1): identity-guarded cleanup — only retire the
    // handle if it is still ours, so a superseded load can't clear a retry's task.
    defer { if activeLoadTaskID == myTaskID { inFlightLoadTask = nil } }
    try await task.value
  }

  /// #1908: races the real vendor load against an early-release signal so
  /// `cancelInFlightLoad()` can unblock every awaiting caller even when the
  /// vendor call itself never observes cancellation (confirmed it does not).
  ///
  /// The continuation is registered before the real work is started — once
  /// THIS closure starts running, nothing can interleave before
  /// `self.pendingLoadCompletion = completion` (synchronous code, no
  /// suspension point). (An earlier draft raced two task-group children
  /// instead, which left a real window where the fast-throwing child could
  /// resume-and-clear the completion before the continuation-registering
  /// child had even run, leaking an unresumed `CheckedContinuation` — a
  /// Swift runtime fatal error. This shape cannot do that: exactly one path
  /// ever calls the underlying `cont.resume`, guarded by
  /// `OneShotContinuationASR`'s resume-once lock, whichever of "cancel" or
  /// "real work finished" gets there first.)
  ///
  /// #1908 round 9 (cloud review P2): that guarantee is about THIS
  /// function's own synchronous prefix, not about the gap BEFORE it starts.
  /// `loadModel()` publishes `inFlightLoadTask` and returns control to the
  /// scheduler before the freshly-created task's body (this function) ever
  /// runs — actor scheduling gives no FIFO guarantee, so
  /// `cancelInFlightLoad()` can win that race, cancel the task, and bump
  /// `loadGeneration` while `pendingLoadCompletion` is still nil. The
  /// `Task.isCancelled` check at the top of the closure below closes that
  /// earlier window too.
  private func performLoadRacingCancellation() async throws {
    let gen = loadGeneration
    try await withCheckedThrowingContinuation {
      [weak self] (cont: CheckedContinuation<Void, any Error>) in
      guard let self else {
        cont.resume()
        return
      }
      // #1908 round 9 (cloud review P2): `cancelInFlightLoad()` can run
      // between `loadModel()` publishing this task's handle and this
      // closure running (actor scheduling gives no FIFO guarantee) — it
      // cancels the task and bumps `loadGeneration` before
      // `pendingLoadCompletion` exists to resume, so without this check
      // this closure would go on to register a completion and start a real
      // vendor load anyway, capturing the ALREADY-bumped generation as if
      // nothing had happened. The caller then never gets cancellation's
      // promised EARLY release — it waits for the real load, and if that
      // vendor call never returns, it never returns at all. Checking the
      // task's own cancellation flag here, before registering anything,
      // closes that window; cancellation arriving AFTER registration still
      // goes through `pendingLoadCompletion` below as before.
      guard !Task.isCancelled else {
        cont.resume(throwing: ASRLoadCancelledError())
        return
      }
      let completion = OneShotContinuationASR(cont)
      self.pendingLoadCompletion = completion
      // The real work runs in its own unstructured Task so it can keep
      // running orphaned in the background if `cancelInFlightLoad()` beats
      // it to resuming `completion` — matching the accepted risk this
      // plan documents for a vendor call that will not cooperate.
      Task { @MainActor [weak self] in
        guard let self else { return }
        do {
          try await self.performLoad(generation: gen)
          completion.resume()
        } catch {
          completion.resume(throwing: error)
        }
        // Only clear if this attempt's completion is still the current one —
        // a cancel that already cleared it (or a newer attempt's own
        // registration) must not be clobbered by a late-finishing orphan.
        if self.pendingLoadCompletion === completion {
          self.pendingLoadCompletion = nil
        }
      }
    }
  }

  private func performLoad(generation gen: UInt64) async throws {
    // #1908 Codex review: clear any stale shared-progress entry (e.g. a
    // `validatingCachePhase` write left by delivery's legacy-migration check,
    // `ParakeetModelDelivery.ensureModelLocationReady`) before this attempt's
    // own event-driven writes begin. Ported from `ASRManagerProxy.loadModel`,
    // itself tracking a prior Codex finding (2026-05-07) on the same class:
    // a stale phase left in the file mis-arms/mis-parks the SESSIONLESS wedge
    // guard (`SessionlessLoadWedgeGuard`, which reads this file directly, not
    // the kernel-facing tick stream) if the vendor then hangs before its
    // first real progress callback.
    ProgressFile.shared.clear()

    guard activeBackendType == .parakeet else {
      // #1386 PR-2: Whisper does not load here. Callers that reach this
      // with Whisper active are on the retired route and must go through
      // the gated adapter (`ASRManagerNotOwnedError` says so out loud rather
      // than silently loading nothing or, worse, mapping past the gate).
      throw ASRManagerNotOwnedError(backend: activeBackendType)
    }

    // #1908: a FRESH candidate for this attempt — never published until it
    // succeeds, so an abandoned attempt can never mutate the instance a
    // successor or any other caller is using.
    let candidate = parakeetBackendFactory()
    do {
      try await prepareAndPublish(candidate, generation: gen)
    } catch {
      // Any exit that never published `candidate` — superseded, cancelled,
      // or a thrown error — must still release whatever resources its own
      // `prepare()` may have allocated. Dropping the reference alone does
      // NOT run FluidAudio's `cleanup()` (no `deinit` performs it), so this
      // is the ONLY thing that frees a superseded attempt's real resources.
      // `prepareAndPublish` publishes only on its success path, so every
      // throw is unpublished.
      // #3546: awaited, not detached, so the caller's fallback (a failed Ultra load
      // falling back to v3) cannot start while this candidate still holds a model. This
      // runs in `performLoadRacingCancellation`'s own task, so a cancelled caller is
      // already released and does not wait here.
      await candidate.unload()
      throw error
    }
  }

  /// The body of one physical load: prepares `candidate` and publishes it only on success.
  private func prepareAndPublish(_ candidate: any ASRBackend, generation gen: UInt64)
    async throws
  {
    let progress: ProgressCallback = { [weak self] fraction, phase, detail in
      Task { @MainActor [weak self] in
        guard let self, gen == self.loadGeneration, !self.isModelLoaded else { return }
        // #1908: event-driven only — never a fixed cadence. A timer-driven
        // write here would manufacture a fresh timestamp during a genuine
        // hang and hide the wedge from the sessionless guard, which reads
        // this file's mtime as its stale-progress baseline.
        ProgressFile.shared.write(fraction: fraction, phase: phase, detail: detail)
        self.loadProgressTickReporter?(Date(), phase)
      }
    }

    // #1348 Phase 2: cache-only is Parakeet+FluidAudio-concrete behavior
    // (the offline switch lives in that library), so the delivery mode
    // downcasts to the concrete backend this manager itself constructed —
    // not a kernel-side identity gate (capability rule applies to
    // adapters/kernel; injected test mocks keep the legacy path).
    //
    // #2483 second-pass finding 1/2/5: the downcast is no longer gated on
    // `parakeetCacheOnly`. It used to be, and the `else` then reached
    // `prepare(progressCallback:)`, whose convenience overload resolves
    // FluidAudio's SHARED directory — so switching delivery off sent the
    // in-process path straight back to the tree this whole change exists to
    // stop touching, with downloading enabled. The XPC path never had that
    // hole because the proxy passes the directory on every load. Only a
    // non-`ParakeetBackend` backend (an injected mock, which loads nothing)
    // takes the protocol overload now.
    // (#3546: `parakeetCacheOnly` is now the request's `cacheOnly`.)
    var loadedSelection: ParakeetModelSelection?
    if let parakeet = candidate as? ParakeetBackend {
      // #2697: refuse rather than resolve one of our own. `nil` means the
      // location seam either has not run or REFUSED, and both must fail
      // loudly here instead of loading from an assumed directory.
      // #3546: ONE snapshot. Mode and directory below both come from it, so
      // they cannot disagree.
      guard let selection = parakeetSelection.current else {
        throw ParakeetModelDirectoryUnsetError()
      }
      // #1908: process-global offline-mode exclusion — see the property docs
      // above. Refuses a conflicting-mode attempt BEFORE `prepare()` ever
      // reaches FluidAudio's shared static; a same-mode attempt proceeds.
      try admitOfflineMode(cacheOnly: selection.cacheOnly)
      defer { releaseOfflineModeAdmission() }
      // #3546: one count per PHYSICAL load (joined callers never get here),
      // after admission and immediately before the vendor boundary, so a
      // refused attempt spends nothing and a crash inside the loader still
      // leaves the attempt spent. A persistence failure releases admission
      // through the defer and enters no vendor code. An Ultra request with
      // nothing to count it fails closed.
      if let beforePhysicalLoad = parakeetSelection.beforePhysicalLoad {
        try beforePhysicalLoad(selection)
      } else if selection.model != .v3 {
        throw ParakeetLoadAccountingUnavailableError()
      }
      loadedSelection = selection
      // #3546 §3.7 T3: tagged after admission and accounting, before the vendor load.
      scopeRequested = selection.modelIdentity
      scopePhase = .loading
      reportModelScope()
      do {
        try await parakeet.prepare(selection: selection, progressCallback: progress)
      } catch {
        // A superseded load's phase belongs to the load that replaced it.
        if gen == loadGeneration {
          scopePhase = Self.scopePhase(after: error)
          reportModelScope()
        }
        throw error
      }
    } else {
      try await candidate.prepare(progressCallback: progress)
    }

    // #959: read readiness first, THEN guard, so a cancel/unload/switch that
    // landed during the `isReady` await can't be overwritten by a stale write.
    let ready = await candidate.isReady
    guard gen == loadGeneration else { throw ASRLoadSupersededError() }

    // #1908: publish — retire whatever was previously current, then adopt
    // the freshly-loaded instance as the ONLY thing anything else will
    // touch. Retiring calls `.unload()` (not a bare drop) because
    // `ParakeetBackend.unload()` awaits FluidAudio's own `cleanup()`, which
    // ARC deallocation alone does not run.
    let retiring = parakeetBackend
    parakeetBackend = candidate
    isModelLoaded = ready
    if !(retiring === (candidate as AnyObject)) {
      Task.detached(priority: .utility) { await retiring.unload() }
    }
    // #3546: only a READY publish for the current generation (the superseded
    // case threw above) reports success, whoever asked for the load.
    publishedSelection = ready ? loadedSelection : nil
    if loadedSelection != nil {
      scopePhase = ready ? .loaded : .failed
      reportModelScope()
    }
    if ready, let loadedSelection {
      parakeetSelection.didPublishLoad?(loadedSelection)
    }
  }

  // #879: the launch/onboarding warm-up entry (formerly `loadModelSilently` +
  // the `launchPreloadReporter` callback) moved to the shared
  // `KernelDictationDriver.ensureEngineWarm(reason:)`, which drives this
  // `loadModel()` via the adapter and owns the `launch.model_preload_completed`
  // telemetry for the `.launch` reason. The single-flight (`inFlightLoadTask`)
  // still makes a press landing during a launch warm-up join the in-flight load.

  /// Transcribe raw audio samples (16kHz mono Float32).
  /// #3546: `onInferenceEntered` per the protocol docs.
  public func transcribe(
    audioSamples: [Float], options: TranscriptionOptions = .default,
    onInferenceEntered inferenceObserver: ASRInferenceEntryObserver? = nil
  ) async throws -> ASRResult {
    guard let activeBackend else { throw ASRManagerNotOwnedError(backend: activeBackendType) }
    // #2787: counted for the whole vendor call, so a session that stops
    // waiting (cancel during transcribing) leaves the engine visibly BUSY
    // until Core ML actually returns. The observation-only chunk observer is
    // installed INSIDE the tracked region: installing it first would open a
    // suspension before occupancy begins, during which a cancel could see an
    // idle engine and release the lease under a decode about to start. The
    // backend forwards reports only while its own `transcribe` runs, so the
    // observer needs no clearing here.
    //
    // A decode must not START in a task the kernel has already cancelled
    // (second-pass review): the session terminal drains its task bag, so a
    // finalize suspended before this call — the streaming batch rescue awaits
    // a log line first — resumes cancelled AFTER the lease was released on an
    // idle count, and its decode would then run under a new take's session.
    try Task.checkCancellation()
    let chunkObserver = onVendorDecodeChunkScheduled
    let progressObserver = onTranscriptionProgress
    return try await vendorDecodeOccupancy.track {
      await activeBackend.setDecodeChunkObserver { Task { @MainActor in chunkObserver?() } }
      // #2918: installed unconditionally (nil clears a stale one) and cleared again if the
      // decode never starts, so a cancelled call cannot leave it for the next caller.
      var sink: (@Sendable (Double) -> Void)?
      if let progressObserver {
        sink = { fraction in Task { @MainActor in progressObserver(fraction) } }
      }
      await activeBackend.setTranscriptionProgressObserver(sink)
      do {
        try Task.checkCancellation()
        // #3546: passed through; the backend commits it at its own vendor boundary.
        return try await activeBackend.transcribe(
          audioSamples: audioSamples, options: options, onInferenceEntered: inferenceObserver)
      } catch {
        await activeBackend.setTranscriptionProgressObserver(nil)
        throw error
      }
    }
  }

  // MARK: - Streaming ASR

  /// Start streaming ASR on the active backend. Falls back silently if unsupported.
  ///
  /// #1908 round 11: ADMISSION, not comparison. `streamingStartInFlight`
  /// stays held from acceptance until the underlying attempt actually
  /// unwinds — through its deadline firing and past it, to the vendor call
  /// itself returning — not just until the caller stops waiting. A second
  /// call while admission is held is refused outright (`CancellationError()`,
  /// caller falls back to batch) instead of racing generation numbers
  /// against the first: there is no "which one is newer" comparison left to
  /// get wrong, because a second attempt never runs concurrently with the
  /// first at all. `attemptID` is the caller's own identity (not an internal
  /// counter) so `cancelInFlightStreamingStart(attemptID:)` can name exactly
  /// which attempt it means to abandon, never an unrelated later one.
  public func startStreaming(
    options: TranscriptionOptions = .default, attemptID: UUID = UUID(),
    onWindowInferenceEntered: ASRInferenceEntryObserver? = nil
  ) async throws {
    try Task.checkCancellation()
    guard !streamingStartInFlight, !isStreaming else { throw CancellationError() }
    streamingStartInFlight = true
    if let previous = streamingStartID {
      cancelInFlightStreamingStart(attemptID: previous)
    }
    streamingStartID = attemptID
    isStreaming = false
    streamingStartBackendAttempt = nil
    var succeeded = false
    // Admission releases only here, on every exit path — success, throw, or
    // an early return below. A caller that gives up (deadline) still holds
    // admission until THIS defer runs, i.e. until the vendor call itself
    // unwinds; `cancelInFlightStreamingStart` never releases it early.
    defer {
      if !succeeded { cancelInFlightStreamingStart(attemptID: attemptID) }
      streamingStartInFlight = false
    }

    guard let activeBackend else { return }
    let parakeet = activeBackend as? ParakeetBackend
    // #1908 round 8: reserve the BACKEND-level generation synchronously,
    // before entering the vendor call — `cancelInFlightStreamingStart()`
    // needs this to invalidate exactly this attempt if the caller gives up
    // while this is still suspended below.
    let backendGen = parakeet?.reserveStreamingGeneration()
    if let parakeet, let backendGen {
      streamingStartBackendAttempt = (parakeet, backendGen)
    }
    // Reserved before this suspension so a concurrent invalidation cannot
    // land in the gap. Parakeet's own `startStreaming` drains any existing
    // stream itself; calling `cancelStreaming()` here first (the pre-round-11
    // shape) would invalidate the reservation just taken.
    let supported = await activeBackend.supportsStreaming
    guard streamingStartID == attemptID, self.activeBackend === activeBackend, !Task.isCancelled
    else { throw CancellationError() }
    guard supported else { return }

    if let parakeet, let backendGen {
      try await parakeet.startStreaming(
        options: options, generation: backendGen,
        onWindowInferenceEntered: onWindowInferenceEntered)
    } else {
      // Non-Parakeet (or an injected test backend): no backend-level
      // generation to coordinate, same as before #1908 round 8.
      try await activeBackend.startStreaming(options: options)
    }
    guard streamingStartID == attemptID, self.activeBackend === activeBackend, !Task.isCancelled
    else {
      if let parakeet, let backendGen {
        parakeet.invalidateStreamingGeneration(backendGen)
        await parakeet.reclaimIfPublished(generation: backendGen)
      } else {
        // Admission is still held (we have not returned yet), so nothing
        // newer can have started — this can only be cancelling our own
        // stream, never a replacement's.
        await activeBackend.cancelStreaming()
      }
      throw CancellationError()
    }
    isStreaming = true
    succeeded = true
  }

  /// Feed an audio buffer to the streaming ASR session.
  public func feedAudio(_ buffer: AVAudioPCMBuffer) async throws {
    guard isStreaming, let activeBackend else { return }
    try await activeBackend.feedAudio(buffer)
  }

  /// Finalize streaming and return the transcript. Throws `ASRError.streamingNotSupported` if no streaming session is active.
  public func finalizeStreaming() async throws -> ASRResult {
    guard isStreaming, let activeBackend else {
      throw ASRError.streamingNotSupported
    }
    // #1908 Codex review: clear BEFORE branching on success/failure, ported
    // from `ASRManagerProxy.finalizeStreaming` (unconditional `isStreaming =
    // false` right after the vendor call returns, before its error is even
    // inspected). Clearing only after a successful `try await` left the flag
    // `true` on a thrown error — the adapter's own batch rescue can still
    // recover the transcript, but `unloadModel()` refuses while `isStreaming`
    // is true, so the model stayed resident forever after a session that hit
    // this leg, with nothing left to clear it (the session is already closed
    // by the time this returns).
    let attemptID = streamingStartID
    do {
      // #2787: see `transcribe` — the streaming finalize is a vendor decode too.
      let result = try await vendorDecodeOccupancy.track {
        try await activeBackend.finalizeStreaming()
      }
      // Identity-checked, not unconditional: a reclaim task or a newer
      // start's own admission could have moved `streamingStartID` on during
      // this suspension (round 9/10's lesson, applied here too).
      if streamingStartID == attemptID { isStreaming = false }
      return result
    } catch {
      if streamingStartID == attemptID { isStreaming = false }
      throw error
    }
  }

  /// Cancel an active streaming session, discarding partial results.
  ///
  /// #1908 round 12 (cloud review P2): awaits `cancelInFlightStreamingStart`'s
  /// OWN reclaim task rather than separately calling `reclaimIfPublished`
  /// itself — two independent calls to reclaim the same generation are
  /// individually harmless (idempotent), but racing them meant this method
  /// could see "nothing left to reclaim" and return immediately while the
  /// OTHER one (the detached task `cancelInFlightStreamingStart` fires for
  /// the synchronous-`onTimeout` caller) was still mid-`manager.cancel()` —
  /// so this returned believing cancellation was complete while a live
  /// microphone/CoreML session was still tearing down in the background.
  public func cancelStreaming() async {
    guard isStreaming, let activeBackend else { return }
    let hadBackendAttempt = streamingStartBackendAttempt != nil
    var reclaimTask: Task<Void, Never>?
    if let attemptID = streamingStartID {
      reclaimTask = cancelInFlightStreamingStart(attemptID: attemptID)
    }
    isStreaming = false
    if let reclaimTask {
      await reclaimTask.value
    } else if !hadBackendAttempt {
      await activeBackend.cancelStreaming()
    }
    // else: a Parakeet attempt existed but `cancelInFlightStreamingStart`
    // returned nil — already invalidated by something else in the same
    // synchronous prefix (cannot happen in practice; nothing interleaves
    // before this method's own first suspension), so there is nothing left
    // to reclaim.
  }

  /// #1908 round 11: synchronously abandon ONLY the attempt named by
  /// `attemptID` — never release admission here (`streamingStartInFlight`
  /// stays `true`; only `startStreaming()`'s own `defer` releases it, once
  /// the vendor call itself unwinds). Vendor work can still be running in
  /// the background; releasing admission early would let a second attempt
  /// start and race it, which is the whole class round 8-10 kept rediscovering
  /// one interleaving at a time. This is a no-op if `attemptID` is not the
  /// currently tracked attempt — a caller invalidating a STALE id (e.g. a
  /// deadline that fires after a newer attempt already replaced this one)
  /// must never touch the newer attempt's state.
  ///
  /// SYNCHRONOUS on purpose: called from `withMainActorOrderedDeadline`'s non-async
  /// `onTimeout`, which GUARANTEES this runs before the timed-out caller
  /// resumes — the ordering bare `withDeadline` cannot provide.
  ///
  /// #1908 round 8: reaches into the backend narrowly —
  /// `invalidateStreamingGeneration(_:)` only bumps if the backend's counter
  /// still matches the exact generation reserved for THIS attempt.
  ///
  /// #1908 round 12: returns the backend's own reclaim task (or `nil` if
  /// there was nothing to invalidate) so an `async` caller that can await —
  /// `cancelStreaming()`, unlike the synchronous `onTimeout` this method
  /// primarily exists for — can wait for the SAME cancellation rather than
  /// racing a redundant one of its own. `@discardableResult` so `onTimeout`
  /// (which cannot await regardless) keeps compiling unchanged.
  @discardableResult
  public func cancelInFlightStreamingStart(attemptID: UUID) -> Task<Void, Never>? {
    guard streamingStartID == attemptID else { return nil }
    streamingStartID = nil
    isStreaming = false
    guard let attempt = streamingStartBackendAttempt else { return nil }
    streamingStartBackendAttempt = nil
    return attempt.backend.invalidateStreamingGeneration(attempt.generation)
  }

  /// Unload the active backend, freeing model RAM.
  /// Refuses to unload if a streaming session is active — cancel streaming first.
  public func unloadModel() async {
    modelFreedByIdleUnload = false
    // #3546 A3: one unload at a time. A second caller (the in-session Ultra activation, while
    // an idle unload is already running) waits for the running one instead of starting its
    // own, so it never returns while the first is still releasing the model.
    if let running = inFlightUnloadTask {
      await running.value
      return
    }
    let task = Task { @MainActor in await self.unloadModelOnce() }
    inFlightUnloadTask = task
    defer { inFlightUnloadTask = nil }
    await task.value
  }

  /// #4859: Parakeet Remove waits here, BEFORE it records the removal, for a load that is
  /// running (the same single-flight join `loadModel()` gives a second caller). A load started
  /// while it waited is joined too; a handle already joined once is not joined again, so a
  /// finished load whose owner has not yet cleared its handle cannot spin this loop. It never
  /// starts a load and never touches the load generation. Only Remove asks for this wait: the
  /// idle unload and the Ultra activation keep `unloadModel()`, since a vendor call that never
  /// returns must not stall them. A wedge release (`cancelInFlightLoad()`) resumes the joined
  /// task early; its error is ignored here.
  package func awaitInFlightLoad() async {
    var last: Task<Void, any Error>?
    while let load = inFlightLoadTask, load != last {
      last = load
      _ = try? await load.value
    }
  }

  private var inFlightUnloadTask: Task<Void, Never>?

  /// #4052: whether this manager's own load or unload of the Parakeet backend is running now.
  /// EnviousMeet reads it in the same main-actor step that takes the engine lease, so it never
  /// starts decoding on a backend that is being replaced or released. Reads the task state
  /// itself, not a copy.
  package var isLoadOrUnloadInFlight: Bool {
    inFlightLoadTask != nil || inFlightUnloadTask != nil
  }

  private func unloadModelOnce() async {
    // #959: a live streaming session means the model is in use and there is no
    // in-flight load to supersede — refuse FIRST, before bumping the generation,
    // so the readiness `ready→notReady` log never falsely fires on a refusal
    // (Codex code-diff P2 note). The model stays loaded.
    if isStreaming {
      Task {
        await AppLogger.shared.log(
          "unloadModel() refused — streaming session is active. Cancel streaming first.",
          level: .info, category: "ASR"
        )
      }
      return
    }
    // #1707 Phase 3 (§3.2, row 7) / #1741 Chunk 3: hold a mutation claim BEFORE
    // touching anything below — including the load-generation bump and
    // in-flight-load cancel, which would otherwise cancel a load RECOVERY is
    // currently running under its own recovery claim (Codex code-diff round 1
    // P1: the original ordering let an idle-unload fire mid-recovery-load,
    // invalidate its generation, and have recovery treat the resulting throw
    // as an unrecoverable failure — deleting a recoverable spool). A denied
    // claim (recovery holds the engine) skips this attempt entirely, touching
    // NOTHING; the next genuine idle-unload trigger re-attempts — no bespoke
    // retry machinery for a background convenience unload.
    _ = await engineMutationScope.withClaim(site: "asrManagerUnload") {
      // Bump before the loaded-guard so an in-flight load (flag still false) is
      // superseded too, not just a resident model.
      self.invalidateCurrentLoadGeneration(cause: "unload")
      // #959 (Codex re-review P2): retire the superseded in-flight load task the
      // same way `switchBackend()` / `cancelInFlightLoad()` do — otherwise a retry
      // that joins via single-flight before the doomed task finishes propagates
      // `ASRLoadSupersededError` instead of starting a fresh load. Must run BEFORE
      // the loaded-guard, because the in-flight case is exactly when `isModelLoaded`
      // is still false and the guard would early-return with the stale handle live.
      self.inFlightLoadTask?.cancel()
      self.inFlightLoadTask = nil
      // #1908: deliberately NOT resuming `pendingLoadCompletion` here — see
      // the matching note in `switchBackend()`. Scoped to `cancelInFlightLoad()`
      // only, matching `ASRManagerProxy`'s exact contract.
      guard self.isModelLoaded, let activeBackend = self.activeBackend else { return }
      await activeBackend.unload()
      self.isModelLoaded = false
    }
  }

  /// Issue #445: in-process variant of the watchdog recovery. CHEAP and
  /// non-blocking: resumes any pending waiter, supersedes the current load
  /// generation, and cancels the host-side task. The next press triggers a
  /// fresh load. Does NOT itself attempt a backend unload — that is the
  /// separate, deadline-bounded `attemptWedgeRecoveryUnload()` below, called
  /// only by the kernel's HEAVY wedge-recovery path so ordinary cheap
  /// cancellation (a user-cancelled recording) is never blocked by it.
  public func cancelInFlightLoad() {
    // #959: supersede the current load first so a stale completion can't resurrect it.
    invalidateCurrentLoadGeneration(cause: "recoverFromWedge")
    inFlightLoadTask?.cancel()
    inFlightLoadTask = nil
    // #1908: release any caller awaiting `loadModel()` even though the
    // underlying vendor call keeps running orphaned in the background —
    // it does not observe `Task.isCancelled` and cannot be interrupted from
    // outside. `performLoad`'s own `defer` would otherwise be the only
    // resumer, and it may never run if the vendor call itself never returns.
    pendingLoadCompletion?.resume(throwing: ASRLoadCancelledError())
    pendingLoadCompletion = nil
    isModelLoaded = false
  }

  /// #1908 issue #445 in-process HEAVY wedge recovery: a deadline-bounded,
  /// fail-open attempt to unload the currently-published backend, so a load
  /// wedged inside a vendor call that will not cooperate with cancellation
  /// cannot block recovery indefinitely. Ports
  /// `WhisperEngineAdapter.recoverFromWedge()`'s exact pattern (2.0s
  /// default, `wedgeRecoveryUnloadDeadlineSec`-equivalent) rather than
  /// inventing a new one. Call `cancelInFlightLoad()` FIRST to release any
  /// waiter; this method targets the PUBLISHED backend only — an in-flight
  /// load's freshly-constructed candidate (§`performLoad`) is never
  /// reachable from outside the load task by design, so its own vendor call
  /// may continue running in the background until it completes or the app
  /// quits, matching the Whisper engine's already-accepted risk for the identical
  /// case. `ASRManagerProxy` relies on its own XPC connection invalidation
  /// instead and does not override the protocol's no-op default.
  public func attemptWedgeRecoveryUnload() async {
    let captured = parakeetBackend
    _ = await withDeadline(seconds: 2.0) {
      await captured.unload()
    }
  }

  /// Called by pipeline after a transcript is saved.
  /// Records the timestamp and schedules/resets the idle timer.
  public func noteTranscriptionComplete(policy: ModelUnloadPolicy) {
    lastTranscriptionTime = Date()
    if policy == .immediately {
      cancelIdleTimer()
      enqueueIdleUnload()
      return
    }
    scheduleIdleTimer(policy: policy)
  }

  /// Cancel any pending idle timer (called when recording starts), and any idle unload
  /// already queued but not yet started. An unload already running is not stopped.
  public func cancelIdleTimer() {
    idleTimer?.invalidate()
    idleTimer = nil
    idleUnloadGeneration &+= 1
  }

  /// Bumped by `cancelIdleTimer()`. #3546 A3: the Timer callback and the `.immediately`
  /// policy each queue an unload task; invalidating the Timer does not reach a task it
  /// already queued, which would then unload the model an in-session activation is loading.
  private var idleUnloadGeneration: UInt64 = 0

  private var queuedIdleUnloadTask: Task<Void, Never>?

  private func enqueueIdleUnload() {
    let generation = idleUnloadGeneration
    queuedIdleUnloadTask = Task { @MainActor [weak self] in
      guard let self, generation == self.idleUnloadGeneration else { return }
      let wasLoaded = self.isModelLoaded
      await self.unloadModel()
      if wasLoaded, !self.isModelLoaded { self.modelFreedByIdleUnload = true }
    }
  }

  public func forgetIdleUnload(after error: any Error) {
    if Self.scopePhase(after: error) == .failed { modelFreedByIdleUnload = false }
  }

  /// The last queued idle unload, run or dropped, so a test waits for the subject itself. Not
  /// DEBUG-only: the Release test build (CI's build-for-testing) compiles the test that calls it.
  // periphery:ignore - test seam
  func waitForQueuedIdleUnloadForTesting() async {
    await queuedIdleUnloadTask?.value
  }

  /// Schedule (or reset) the idle timer for timed policies.
  private func scheduleIdleTimer(policy: ModelUnloadPolicy) {
    guard let interval = policy.interval else { return }
    cancelIdleTimer()
    // Timer fires on the main run loop — safe for @MainActor ASRManager.
    idleTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.enqueueIdleUnload()
      }
    }
  }

  #if DEBUG
    // MARK: #1908 — #1707 Phase 2 batch-decode fault oracle forwarding.
    // Reconnects the DEBUG fault-injection path `BatchDecodeFaultController`
    // needs once it stops downcasting to the concrete `ASRManagerProxy` type
    // (`WisprBootstrapper.swift`). Mirrors `ASRServiceHandler`'s existing
    // `#if DEBUG` block exactly, minus the XPC reply plumbing.
    public func armBatchDecodeHold(trialID: String) async {
      await (parakeetBackend as? ParakeetBackend)?.armBatchDecodeHold(trialID: trialID)
    }

    public func releaseBatchDecode(trialID: String) async {
      await (parakeetBackend as? ParakeetBackend)?.releaseBatchDecode(trialID: trialID)
    }

    public func clearBatchDecodeFault() async {
      await (parakeetBackend as? ParakeetBackend)?.clearBatchDecodeFault()
    }
  #endif
}

/// #1908: relocated from the now-deleted `ASRManagerProxy.swift` — this
/// manager's own `performLoadRacingCancellation()` is its sole user, so it
/// moves with it rather than gaining a new file of its own.
final class OneShotContinuationASR<T: Sendable>: @unchecked Sendable {
  private var continuation: CheckedContinuation<T, any Error>?
  private let lock = NSLock()

  init(_ continuation: CheckedContinuation<T, any Error>) {
    self.continuation = continuation
  }

  func resume(returning value: T) {
    lock.lock()
    let cont = continuation
    continuation = nil
    lock.unlock()
    cont?.resume(returning: value)
  }

  func resume(throwing error: any Error) {
    lock.lock()
    let cont = continuation
    continuation = nil
    lock.unlock()
    cont?.resume(throwing: error)
  }
}

extension OneShotContinuationASR where T == Void {
  func resume() { resume(returning: ()) }
}
