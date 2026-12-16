import EnviousWisprCore
import Foundation

/// What one model needs delivered: the manifest plus WHERE it installs and
/// where delivery bookkeeping lives. Built once per family by the app layer.
public struct DeliveryRegistration: Sendable {
  public let manifest: DeliveryManifest
  public let installDirectory: URL
  public let metadataDirectory: URL
  /// #2483: a directory that may already hold this model, which this process may
  /// only READ. Set for Parakeet, whose install directory moved out of
  /// FluidAudio's shared tree and whose users' bytes are still sitting in it.
  /// `nil` for every other family, none of which ever installed anywhere but its
  /// own directory. Never a write or delete target — see `LegacyDonorMigration`.
  public let legacyDonorDirectory: URL?

  public init(
    manifest: DeliveryManifest, installDirectory: URL, metadataDirectory: URL,
    legacyDonorDirectory: URL? = nil
  ) {
    self.manifest = manifest
    self.installDirectory = installDirectory
    self.metadataDirectory = metadataDirectory
    self.legacyDonorDirectory = legacyDonorDirectory
  }
}

/// D5's local override flags, snapshotted ONCE at fetch start (mutation
/// mid-attempt never re-read — actor-reentrancy discipline). Operational
/// support keys in the SHARED suite, not user settings.
public struct DeliveryFlags: Sendable {
  public let familyEnabled: Bool
  public let sourceOrder: String?
  public let mirrorDisabled: Bool
  public let backupDisabled: Bool
  public let forceRevalidate: Bool

  public static func key(_ leaf: String, family: ModelFamily?) -> String {
    if let family { return "modelDelivery.\(family.rawValue).\(leaf)" }
    return "modelDelivery.\(leaf)"
  }

  public static func snapshot(family: ModelFamily, defaults: UserDefaults) -> DeliveryFlags {
    DeliveryFlags(
      familyEnabled: defaults.object(forKey: key("enabled", family: family)) as? Bool ?? true,
      sourceOrder: defaults.string(forKey: key("sourceOrder", family: family)),
      mirrorDisabled: defaults.bool(forKey: key("mirrorDisabled", family: nil)),
      backupDisabled: defaults.bool(forKey: key("backupDisabled", family: nil)),
      forceRevalidate: defaults.bool(forKey: key("forceRevalidate", family: family)))
  }

  /// #5266 (D5 §1): the cap on whole-file jobs one eligible attempt runs at
  /// once, from `modelDelivery.<family>.maxConcurrentFiles`. Missing or not an
  /// integer means the family default (`8` for `eg_m`, `4` otherwise); integers
  /// clamp to 1...8. Read once per ACCEPTED fetch, not in `snapshot`, because
  /// `snapshot` runs before the cache-hit fast path and on no-fetch probes,
  /// where a cap has no effect to report.
  static let defaultMaxConcurrentFiles = 4

  static func defaultMaxConcurrentFiles(for family: ModelFamily) -> Int {
    family == .egM ? 8 : defaultMaxConcurrentFiles
  }

  static func maxConcurrentFiles(family: ModelFamily, defaults: UserDefaults) -> Int {
    let fallback = defaultMaxConcurrentFiles(for: family)
    guard
      let number = defaults.object(forKey: key("maxConcurrentFiles", family: family)) as? NSNumber,
      CFGetTypeID(number) != CFBooleanGetTypeID()
    else { return fallback }
    let value = number.doubleValue
    guard value.isFinite, value.rounded() == value else { return fallback }
    return Int(min(8, max(1, value)))
  }

  /// Non-default observations for `flag_active` proof (D5 §1). `enabled` is
  /// reported by the ADAPTER at its bypass site (this snapshot only runs when
  /// delivery is on).
  var activeOverrides: [(flag: String, value: String)] {
    var active: [(String, String)] = []
    if let sourceOrder { active.append(("sourceOrder", sourceOrder)) }
    if mirrorDisabled { active.append(("mirrorDisabled", "true")) }
    if backupDisabled { active.append(("backupDisabled", "true")) }
    if forceRevalidate { active.append(("forceRevalidate", "true")) }
    return active
  }

  /// Manifest sources reordered/restricted per flags. Order is the ONLY
  /// mutable thing — hashes never (trust root, contract §4a). An override
  /// that would empty the list falls back to the manifest order (a support
  /// flag must not brick delivery).
  func orderedSources(from manifest: DeliveryManifest) -> [DeliveryManifest.Source] {
    var sources = manifest.sources
    if let sourceOrder {
      let wanted = sourceOrder.split(separator: ",").map {
        $0.trimmingCharacters(in: .whitespaces)
      }
      // First-wins: a manifest with a duplicate source id must degrade, not
      // trap (#1671). Every other branch here is fail-soft on bad input; a
      // publishing typo on remote manifest data must not be the one line that
      // crashes the app.
      let byID = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
      let reordered = wanted.compactMap { byID[$0] }
      if !reordered.isEmpty { sources = reordered }
    }
    if mirrorDisabled { sources.removeAll { $0.id == "our_copy" } }
    if backupDisabled { sources.removeAll { $0.id == "backup" } }
    if sources.isEmpty { sources = manifest.sources }
    return sources
  }
}

/// The single delivery authority (epic #1348, D4): owns manifest-pinned
/// fetch, verification, admission, cancellation, and the disk reservation
/// ledger for every registered model identity. One writer per cache;
/// single-flight join per identity; downloads live in the HOST process and
/// end at a verified cache (invariant 9 — this type never loads models).
///
/// Born from `EGOneModelStore` (#1271/#1287): generation token, drain
/// barrier, resume identity, verify-then-atomic-promote, disk preflight —
/// generalized from one file to manifest component sets. EG-1's own store
/// converges here at Phase 3.
public actor ModelDeliveryController {
  /// Terminal outcome of `ensureModelAvailable`.
  public enum DeliveryOutcome: Sendable, Equatable {
    case admitted
    case failed(DeliveryFailure)
    case cancelled(resumable: Bool)
  }

  /// Terminal outcome of `remove` (#1363 §16.1).
  public enum RemoveOutcome: Sendable, Equatable {
    case removed
    case failed(DeliveryFailure)
  }

  private struct Entry {
    var state: DeliveryState = .notReady
    var activeTask: Task<DeliveryOutcome, Never>?
    /// Whether the in-flight `activeTask` will FETCH a missing/incomplete cache
    /// (an explicit download door) vs. being a NO-FETCH probe (`admitIfComplete`,
    /// the activation path). A fetch-wanting caller must never join a no-fetch
    /// probe — the probe bails `not_present_no_fetch`, which would silently
    /// no-op a user's Download click (cloud-review P2, PR #1363).
    var activeTaskFetches = true
    var generation = 0
    /// Cancelled/superseded task possibly still draining its URLSession
    /// delegate queue; task completion IS the drain signal (EG-1 #1287).
    var drainingTask: Task<DeliveryOutcome, Never>?
    /// Bytes reserved on this volume while the fetch runs (D4 §2 ledger).
    /// Set once at acceptance and held unchanged until the attempt's terminal
    /// release (#5266): progress never writes it, so concurrent file jobs
    /// reporting out of order cannot hand disk credit to another identity.
    var reservedBytes: Int64 = 0
    /// Bytes already on disk at acceptance, and the assembly part of the
    /// reservation. Another identity's preflight credits back only the bytes
    /// this attempt has since written (the volume's free space already shows
    /// them), never below the floor; `reservedBytes` itself stays unchanged.
    var progressBaseline: Int64 = 0
    var reservedFloor: Int64 = 0
    /// First-wins cancel latch: ties the cancel EVENT to the winning exit so
    /// a racing failure can't double-emit (audit-all-terminal-paths rule).
    var cancelLatched = false
  }

  private var entries: [ModelIdentity: Entry] = [:]
  /// #3546 test seam: replaces the §4d assembly write for every attempt this
  /// controller starts, so a test can hold an attempt INSIDE assembly (after its
  /// network bytes landed) and observe the reservation ledger there. Internal;
  /// nothing in production sets it.
  private(set) var assemblyWriteForTesting:
    (@Sendable (_ handle: FileHandle, _ chunk: Data) async throws -> Void)?

  func setAssemblyWriteForTesting(
    _ write: (@Sendable (_ handle: FileHandle, _ chunk: Data) async throws -> Void)?
  ) {
    assemblyWriteForTesting = write
  }
  /// #3750 test seam: replaces the inter-attempt backoff sleep for every attempt this
  /// controller starts, so a test that fails against unreachable sources does not wait out
  /// production backoff (about 6 s per test). Internal; nothing in production sets it.
  private(set) var backoffSleepForTesting:
    (@Sendable (_ seconds: TimeInterval) async throws -> Void)?

  func setBackoffSleepForTesting(
    _ sleep: (@Sendable (_ seconds: TimeInterval) async throws -> Void)?
  ) {
    backoffSleepForTesting = sleep
  }
  private var stateObservers: [@Sendable (ModelIdentity, DeliveryState) -> Void] = []
  private var eventObservers: [@Sendable (ModelIdentity, DeliveryEvent) -> Void] = []
  /// Events emitted before the first event observer attaches (see
  /// `addEventObserver` — the launch-window race). Bounded in `emit`.
  private var pendingEvents: [(ModelIdentity, DeliveryEvent)] = []
  /// `admittedWithoutFetch` dedupe (#1363 §16.3): once per identity per reason
  /// per process, keyed `cacheKey|reason`. Warm reopen / provider-reselect /
  /// retry all re-hit the fast path — without this they would inflate an
  /// availability signal into an attempt count. Process-scoped by design.
  private var admittedWithoutFetchSeen: Set<String> = []
  private let defaults: UserDefaults
  /// Test seam for disk capacity (production reads the volume).
  private let availableDiskBytes: @Sendable (URL) -> Int64?

  public init(
    defaults: UserDefaults? = nil,
    availableDiskBytes: @escaping @Sendable (URL) -> Int64? = ModelDeliveryController
      .volumeAvailableBytes
  ) {
    self.defaults = defaults ?? SettingsDefaults.store
    self.availableDiskBytes = availableDiskBytes
  }

  // MARK: - EnviousMeet model-use gate (#3972 R26)

  /// The gate EnviousMeet's own Parakeet engine holds for a whole after-recording pass. Every
  /// place this controller deletes or replaces a Parakeet install (validation removal,
  /// promotion, legacy migration, retirement, Remove) takes it as a MUTATION first, so a model
  /// file can never change under a meeting load or decode. Speaker-model readers use the same
  /// directory-keyed contract (#4424); unrelated families are not gated.
  /// Owned here from construction, so no mutation can run before the gate exists; the
  /// composition root hands the same instance to EnviousMeet's engine.
  public nonisolated let meetingModelUseGate = MeetingModelUseGate()

  /// Acquires the meeting gate for one mutation of `registration`'s install; nil when no gate
  /// applies (not Parakeet, speaker or Cohere models). Keyed by install directory, so reading one model never
  /// delays a change to another. Throws `CancellationError` when the caller is cancelled while
  /// a meeting holds the model. Acquiring is an await, so every caller re-checks cancellation,
  /// generation and terminal-winner conditions after it, before mutating. The caller releases
  /// with an awaited `endInstallMutation` after the mutation (never across a network fetch).
  private func beginInstallMutation(_ registration: DeliveryRegistration) async throws -> String? {
    let family = registration.manifest.identity.family
    guard family == .parakeet || family == .speakerLive || family == .cohere else { return nil }
    let key = MeetingModelUseGate.key(forInstallDirectory: registration.installDirectory)
    try await meetingModelUseGate.beginMutation(key)
    return key
  }

  private func endInstallMutation(_ key: String?) async {
    guard let key else { return }
    await meetingModelUseGate.endMutation(key)
  }

  // MARK: - Observation (one stream, two renderers — D6)

  /// Attach-time replay: observers register from `Task`s after init, so a
  /// fast first attempt (a preflight reject takes milliseconds) can reach a
  /// terminal state before anyone listens. Without replay the UI mirror
  /// stays `.notReady` forever — a dead engine with no failure copy and no
  /// Try Again (drill 12, 2026-07-06). Each new observer immediately sees
  /// the current state of every known identity.
  public func addStateObserver(
    _ observer: @escaping @Sendable (ModelIdentity, DeliveryState) -> Void
  ) {
    stateObservers.append(observer)
    for (identity, entry) in entries {
      observer(identity, entry.state)
    }
  }

  /// Events emitted before the FIRST observer attaches are buffered and
  /// drained to it in order (telemetry for a launch-window failure must not
  /// be lost — same race as the state replay above). Observers attaching
  /// after the first see only future events: replaying history to a second
  /// renderer would double-count telemetry.
  public func addEventObserver(
    _ observer: @escaping @Sendable (ModelIdentity, DeliveryEvent) -> Void
  ) {
    let isFirst = eventObservers.isEmpty
    eventObservers.append(observer)
    if isFirst {
      for (identity, event) in pendingEvents {
        observer(identity, event)
      }
      pendingEvents.removeAll()
    }
  }

  public func state(of identity: ModelIdentity) -> DeliveryState {
    entries[identity]?.state ?? .notReady
  }

  /// Whether the identity's cache is currently admitted (marker fast path;
  /// no events, no rehash — D7 rows 11/16).
  public func isAdmitted(_ registration: DeliveryRegistration) -> Bool {
    admission(for: registration).isAdmitted()
  }

  /// #4578: bytes of this identity remain on disk although it is not admitted: a component
  /// root of the manifest in the install directory, or a staged partial. An interrupted
  /// removal leaves these; Remove runs again to sweep them.
  public func hasLeftoverBytes(_ registration: DeliveryRegistration) -> Bool {
    guard !admission(for: registration).isAdmitted() else { return false }
    let fm = FileManager.default
    for root in CacheAdmission.componentRoots(of: registration.manifest)
    where fm.fileExists(atPath: registration.installDirectory.appendingPathComponent(root).path) {
      return true
    }
    return Self.hasStagedPartialsOnDisk(registration)
  }

  /// Whether the install directory is somewhere we may safely create, replace and
  /// delete (#2697).
  ///
  /// `false` when it resolves into the legacy donor — a pathname assumption
  /// everywhere else in this layer, and the one that would put our own deletes
  /// and the vendor's downloads back inside another app's tree. Answered against
  /// the nearest EXISTING ancestor, so asking costs nothing and creates nothing.
  ///
  /// **A `false` here must reach every load path as a refusal.** The reason it is
  /// public: a caller that cannot see this verdict resolves a directory of its
  /// own, and then the refusal is indistinguishable from a working location.
  public nonisolated static func installLocationIsSafe(_ registration: DeliveryRegistration) -> Bool
  {
    guard let donor = registration.legacyDonorDirectory,
      let donorPath = PathSafety.resolvedPath(donor)
    else { return true }
    guard let anchor = PathSafety.nearestExistingAncestor(of: registration.installDirectory),
      let anchorPath = PathSafety.resolvedPath(anchor)
    else { return true }
    return !PathSafety.contained(anchorPath, in: donorPath)
  }

  /// Bring the install directory up to the manifest from bytes the user already
  /// has, before anything reads that directory (#2697).
  ///
  /// **Actor-isolated on purpose.** Publication must not interleave with
  /// `remove()`, `repair()` or an attempt's validation, all of which live on this
  /// actor. That shared isolation IS the exclusion; a free function would have
  /// needed a second lock that could disagree with this one.
  ///
  /// **Single-flight.** Concurrent callers await one migration rather than
  /// racing two into the same candidate directory.
  @discardableResult
  public func ensureLegacyMigration(
    _ registration: DeliveryRegistration, onProgress: (@Sendable () -> Void)? = nil
  ) async -> LegacyDonorMigration.Outcome {
    let identity = registration.manifest.identity
    // Plain single-flight. Every caller here is an ORDINARY one — launch and
    // warm-up, both through `ParakeetDeliveryHandle` — so joining an in-flight
    // run and returning its result is the whole requirement.
    //
    // This was a chain with a forced-repair variant, a join cap and an ownership
    // protocol, because repair used to come through here too. Three review
    // rounds found three defects in that machinery, every one in the HANDOFF
    // rather than in the work. Repair now reads the donor into the attempt's own
    // staging (`LegacyDonorMigration.stageFromDonor`), shares nothing with this
    // path, and the machinery it needed is deleted rather than fixed a fourth
    // time.
    if let existing = migrationsInFlight[identity] { return await existing.value }
    let meetingGate = meetingModelUseGate
    // #3972 R26: only a migration that may still publish into the install takes the gate. One
    // already recorded, or over an admitted install, returns before writing any install byte
    // (`LegacyDonorMigration.migrate`'s early returns), so warm-up never waits behind a meeting
    // for nothing.
    let gateKey: String? =
      identity.family == .parakeet
        && LegacyDonorMigration.recordedState(
          metadataDirectory: registration.metadataDirectory, manifest: registration.manifest) == nil
        && !admission(for: registration).isAdmitted()
      ? MeetingModelUseGate.key(forInstallDirectory: registration.installDirectory) : nil
    // The gate is taken INSIDE the task, before the migration writes, so no copy into the
    // install can start while a meeting uses it, and joiners share the same single flight. A
    // drain that cancels the task while it waits ends it with nothing done.
    let task = Task {
      if let gateKey {
        do {
          try await meetingGate.beginMutation(gateKey)
        } catch {
          return LegacyDonorMigration.Outcome.none
        }
      }
      let outcome = await LegacyDonorMigration.migrate(
        registration: registration, onProgress: onProgress)
      if let gateKey { await meetingGate.endMutation(gateKey) }
      return outcome
    }
    migrationsInFlight[identity] = task
    let outcome = await task.value
    migrationsInFlight[identity] = nil
    if outcome.didAnything {
      await AppLogger.shared.log(
        "Model delivery migrated \(outcome.componentsPublished) component(s), "
          + "\(outcome.filesReproduced) file(s), \(outcome.bytesReproduced) bytes "
          + "from the legacy shared directory (cloned: \(outcome.clonedThroughout))",
        level: .info, category: "Delivery")
    }
    return outcome
  }

  /// One live migration per identity. See `ensureLegacyMigration`.
  private var migrationsInFlight: [ModelIdentity: Task<LegacyDonorMigration.Outcome, Never>] = [:]

  /// Emit a `flag_active` proof for a flag whose effect lives OUTSIDE an
  /// attempt (the `enabled=false` legacy bypass never reaches `runAttempt`,
  /// so its one taking site reports through here — D5 §1).
  public func noteFlagActive(identity: ModelIdentity, flag: String, value: String) {
    emit(identity, .flagActive(flag: flag, value: value))
  }

  // MARK: - The single door

  /// Ensure the model's cache is admitted, fetching/repairing as needed.
  /// Single-flight JOIN: a second caller while one runs awaits the SAME
  /// task's outcome (D4 §2 — two windows, onboarding + cold-press).
  /// - Parameter onFetchDecision: reports START-vs-JOIN at the instant this
  ///   controller decides it, which is the only instant the answer exists and is
  ///   still useful (#2110). A caller that needs to know whether the download
  ///   running is ITS OWN cannot learn it from the outcome: by then the download
  ///   is over, and the question is asked while it runs, when Cancel arrives.
  ///
  ///   Deliberately a callback rather than a return value or an owner the
  ///   controller stores. An owner field would let a caller ASK later, which
  ///   reads as the safer design and is not: between the question and the cancel
  ///   the observed task can finish and another can start, so the answer is
  ///   stale exactly when it matters. Reporting the decision leaves ownership
  ///   where it belongs — with the caller who made the call.
  ///
  ///   Fired synchronously on this actor, so it must not block; every caller
  ///   hops it onward itself.
  public func ensureModelAvailable(
    _ registration: DeliveryRegistration,
    onFetchDecision: (@Sendable (FetchDecision) -> Void)? = nil
  ) async -> DeliveryOutcome {
    await joinOrStartFetch(registration, trigger: nil, onFetchDecision: onFetchDecision)
  }

  /// Whether a call to an explicit-fetch door STARTED the shared fetch or JOINED
  /// one already running.
  public enum FetchDecision: Sendable, Equatable {
    case started
    case joined
  }

  /// Shared join logic for the two EXPLICIT-fetch doors (`ensureModelAvailable`,
  /// `repair`). A fetch-wanting caller joins an in-flight FETCH attempt (true
  /// single-flight), but must NEVER coalesce into an in-flight NO-FETCH probe
  /// (`admitIfComplete`): for a missing/incomplete cache the probe bails with
  /// `.notReady` / `.failed(not_present_no_fetch)`, so joining it would make a
  /// user's explicit Download click silently no-op (cloud-review P2, PR #1363).
  /// When only a probe is in flight, supersede it via the PROVEN cancel/drain
  /// path — hand it to the drain slot and cancel it; `startAttempt` then bumps
  /// the generation (so the probe self-cancels at its next generation check)
  /// and the new fetch task awaits the probe's teardown before touching disk.
  /// A second fetch caller in the same wave sees the fetch task installed
  /// synchronously by `startAttempt` and joins it (no double-start, no spin).
  private func joinOrStartFetch(
    _ registration: DeliveryRegistration, trigger: DeliveryEvent.ValidationTrigger?,
    onFetchDecision: (@Sendable (FetchDecision) -> Void)? = nil
  ) async -> DeliveryOutcome {
    let identity = registration.manifest.identity
    if let active = entries[identity, default: Entry()].activeTask,
      entries[identity]?.activeTaskFetches == true
    {
      onFetchDecision?(.joined)
      return await active.value
    }
    if let probe = entries[identity]?.activeTask {
      // No-fetch probe in flight (activeTaskFetches == false): supersede it.
      // activeTask non-nil implies drainingTask nil (startAttempt nulls it when
      // it installs the task), so this never clobbers a live drain.
      entries[identity]?.drainingTask = probe
      entries[identity]?.activeTask = nil
      probe.cancel()
    }
    // Superseding a no-fetch probe still STARTS this caller's fetch.
    onFetchDecision?(.started)
    return await startAttempt(registration, trigger: trigger)
  }

  /// Adopt an already-complete cache WITHOUT fetching (the activation path,
  /// grounded r4 P2): marker fast path, or validate + admit-in-place if every
  /// component is already present and valid. Returns `true` when the cache is
  /// now admitted; `false` when a fetch would be required — in which case
  /// NOTHING is fetched and NO failure event fires (the state settles at
  /// `.notReady`, i.e. "not installed"). This is what a backend adapter calls
  /// on launch / provider-switch / settings-open so those paths never start a
  /// multi-GB download behind the user's back; the EXPLICIT download door is
  /// `ensureModelAvailable`. Joins an in-flight fetch if one is already running
  /// (a user-initiated download in progress legitimately admits it).
  public func admitIfComplete(_ registration: DeliveryRegistration) async -> Bool {
    let identity = registration.manifest.identity
    if let active = entries[identity, default: Entry()].activeTask {
      if case .admitted = await active.value { return true }
      return false
    }
    if case .admitted = await startAttempt(registration, trigger: nil, fetchIfMissing: false) {
      return true
    }
    return false
  }

  /// #5414: an admitted cache whose marker no longer matches (an app update changed the manifest)
  /// is checked once and admitted in place, without fetching. A cache with no marker is left
  /// alone: Remove deletes the marker first, so a half-removed model never comes back here.
  public func readmitMarkedCache(_ registration: DeliveryRegistration) async -> Bool {
    let admission = admission(for: registration)
    if admission.isAdmitted() { return true }
    guard FileManager.default.fileExists(atPath: admission.markerURL.path) else { return false }
    return await admitIfComplete(registration)
  }

  /// The load-miss repair path (grounded r1 revision 7): identical pipeline
  /// with forced revalidation semantics; emits `validation_repair` with
  /// trigger `load_miss` when components were repaired.
  public func repair(_ registration: DeliveryRegistration) async -> DeliveryOutcome {
    await joinOrStartFetch(registration, trigger: .loadMiss)
  }

  /// Cooperative cancel (D4 §3): resolves only after the live attempt fully
  /// drained (no partial in final cache is structural — staging-only writes;
  /// marker not written; handles closed via task completion).
  public func cancel(_ identity: ModelIdentity) async -> CancelOutcome {
    guard var entry = entries[identity], let task = entry.activeTask else {
      return .nothingToCancel
    }
    // Snapshot the phase THIS press cancelled: a newer attempt can take the entry
    // during the drain below, and its phase is not this press's (#4911).
    let cancelledPhase = phaseAtCancel(identity: identity)
    // #4911: the drain reads what the cancelled attempt left in staging, for every
    // outcome but admitted, before any retry queued behind it can touch staging
    // (contract §3 point 2).
    let drain = Task { () -> DeliveryOutcome in
      let outcome = await task.value
      if case .admitted = outcome { return outcome }
      return .cancelled(resumable: self.hasStagedPartials(identity: identity))
    }
    entry.generation += 1
    entry.cancelLatched = true
    entry.drainingTask = drain
    entry.activeTask = nil
    entries[identity] = entry
    // The move to draining has LANDED here, so this is the only honest place to
    // announce it. Fired before `task.cancel()` because a test that wants to
    // observe the live draining window must be released while the window is
    // open, not after the drain has been asked to end (#2119 test support).
    afterMovedToDrainingForTesting?()
    task.cancel()
    // Drain barrier: the attempt task finishes only after its URLSession
    // delegate delivered terminal completion and file handles closed —
    // signal-based, no timer (EG-1 #1287).
    let outcome = await drain.value
    // The generation bump above orphaned the attempt's own clearTask, so
    // release the ledger here — a cancelled download must not keep blocking
    // other identities' disk preflight (code-diff r5 P2).
    //
    // Clear `drainingTask` for the same reason, and it matters more since
    // #2119 (found by review of that chunk). It used to be cleared ONLY by the
    // next `startAttempt`, so an identity cancelled and never resumed kept a
    // non-nil `drainingTask` for the process lifetime. The staging sweep reads
    // that field as "work in flight", so it would have protected exactly the
    // abandoned downloads it exists to reclaim — a no-op for the feature's
    // primary population.
    //
    // Safe here and not earlier: the `await drain.value` above IS the drain
    // barrier, so by this line there is nothing left for a later
    // `startAttempt` to wait on. Generation-guarded so a NEW attempt that
    // started during the await keeps its own draining task.
    let ownsEntry = entries[identity]?.generation == entry.generation
    if ownsEntry {
      entries[identity]?.drainingTask = nil
      entries[identity]?.reservedBytes = 0
    }
    if case .admitted = outcome {
      // Completion won the race (its terminal slice ran before our bump was
      // observed): the cache IS admitted — no cancel event, no cancelled
      // state (exhaustive r7 P1: one terminal event per attempt). Never
      // overwrite a newer owner.
      if ownsEntry {
        entries[identity]?.cancelLatched = false
        setState(identity, .admitted)
      }
      return .nothingToCancel
    }
    // The drain read staging when the cancelled attempt ended, before any newer attempt ran.
    let resumable: Bool
    if case .cancelled(let drained) = outcome {
      resumable = drained
    } else {
      resumable = hasStagedPartials(identity: identity)
    }
    if ownsEntry { setState(identity, .cancelled(resumable: resumable)) }
    emit(identity, .cancel(phaseAtCancel: cancelledPhase, resumable: resumable))
    return .cancelled(resumable: resumable)
  }

  /// Evict a model (#1363 §16.1): cancel + drain any live attempt, delete the
  /// admission marker FIRST (after which nothing reports admitted), remove the
  /// manifest's component roots from the install dir, clear staging, then set
  /// `.notReady`. File-deletion authority stays in the layer that owns the
  /// marker + orphan rules (this actor + `CacheAdmission`), never a backend
  /// adapter. Generic — Parakeet has no first-class evict either; EG-1's
  /// adapter calls it after stopping its server.
  /// 2c: whether a cancelled download left resumable partials in this
  /// identity's staging area — the disk truth behind the "paused" presentation
  /// (it survives relaunches, unlike any in-memory flag).
  ///
  /// Cloud review (PR #1637, two rounds): a metadata-only staging shell must
  /// not read as resumable. Round 1 excluded `.resume.json` sidecars but
  /// still counted directory entries as "content" — a nested model layout
  /// (e.g. `Encoder.mlmodelc/` holding only its own sidecar) walked via
  /// `subpathsOfDirectory` yields the directory name itself as an entry,
  /// which passes the suffix filter and reads as resumable even though it
  /// holds zero real bytes. This walks with resource values instead and
  /// requires an actual REGULAR FILE with positive size — a directory or an
  /// empty file proves nothing was downloaded.
  public func hasStagedPartials(_ registration: DeliveryRegistration) -> Bool {
    Self.hasStagedPartialsOnDisk(registration)
  }

  /// The same disk truth, callable WITHOUT the actor (#2109).
  ///
  /// EG-1's install-state mapper is a synchronous `nonisolated static func`
  /// running inside a state-observer callback, so it cannot `await` an actor
  /// method — and making it await would put a suspension inside the window the
  /// install-state sequencer exists to protect. The read was always pure; only
  /// the incidental registration-cache write in the old `stagingDirectory`
  /// made it isolated, and that write now lives in `startAttempt`.
  ///
  /// A `.resume.json` sidecar proves nothing was downloaded, and neither does
  /// a directory or an empty file: this requires a REGULAR FILE of positive
  /// size (PR #1637, two cloud-review rounds — a nested model layout walked
  /// via `subpathsOfDirectory` yields directory names that pass a suffix
  /// filter while holding zero real bytes).
  nonisolated package static func hasStagedPartialsOnDisk(_ registration: DeliveryRegistration)
    -> Bool
  {
    let staging = stagingDirectoryURL(for: registration)
    guard
      let enumerator = FileManager.default.enumerator(
        at: staging, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
    else { return false }
    for case let url as URL in enumerator {
      guard !url.lastPathComponent.hasSuffix(".resume.json") else { continue }
      guard
        let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
        values.isRegularFile == true, let size = values.fileSize, size > 0
      else { continue }
      return true
    }
    return false
  }

  /// #5414: what a screen says about a download before it starts, from file sizes on disk.
  public struct DownloadEstimate: Equatable, Sendable {
    /// The progress a resumed download starts from, on the first source's path.
    public let resumeBytes: Int64
    /// Bytes of the model a stopped download left on disk, from either source.
    public let savedBytes: Int64
    /// The free bytes the preflight will ask for now: parts already saved, and files already in
    /// the install or donor directory, need no room.
    public let requiredBytes: Int64
  }

  nonisolated public static func downloadEstimate(_ registration: DeliveryRegistration)
    -> DownloadEstimate
  {
    let manifest = registration.manifest
    let staging = stagingDirectoryURL(for: registration)
    // An unsafe staging path is never read; the attempt itself refuses it.
    let safe = StagingSafety.isSafe(
      staging: staging, metadataDirectory: registration.metadataDirectory)
    var resume: Int64 = 0
    var saved: Int64 = 0
    var needed: Int64 = 0
    for file in manifest.files {
      let present = [registration.installDirectory, registration.legacyDonorDirectory]
        .compactMap { $0?.appendingPathComponent(file.resolvedInstallPath) }
        .contains { CacheAdmission.sizeMatches(url: $0, expected: file.sizeBytes) }
      if present { continue }
      guard safe else {
        let inParts = file.parts != nil && manifest.sources.contains { $0.deliversParts(of: file) }
        needed += inParts ? file.sizeBytes * 2 : file.sizeBytes
        continue
      }
      let staged = ManifestFetchTask.stagedEstimate(
        of: file, sources: manifest.sources, in: staging)
      resume += staged.logicalStaged
      saved += staged.saved
      needed += staged.diskNeeded
    }
    return DownloadEstimate(
      resumeBytes: resume, savedBytes: saved,
      requiredBytes: Int64(Double(needed) * manifest.admission.headroomFactor))
  }

  /// #3546: automatic retirement of an owned install (v3 after Ultra activated,
  /// or an Ultra target the upgrade policy gave up on). Unlike `remove`, it
  /// records NO deliberate decline (nobody asked for it); the migration record
  /// is left as it is, so a completed one keeps the donor from being copied
  /// again (founder 2026-10-12). It removes EVERY byte in the exact install directory,
  /// including unlisted or invalid remnants, plus the marker and staging.
  ///
  /// Refuses (returns false, deletes nothing) unless the install directory
  /// resolves strictly inside `ownedModelsRoot`, the marker and staging resolve
  /// inside the metadata directory, and the install directory neither is nor
  /// contains the legacy donor. Checked at deletion time. Drains a live attempt
  /// and a live migration first, as `remove` does. A cancelled caller deletes
  /// nothing, before or after that drain: its decision may no longer hold.
  package func retireOwnedInstall(
    _ registration: DeliveryRegistration, ownedModelsRoot: URL
  ) async -> Bool {
    guard !Task.isCancelled else { return false }
    // #3972 R26: taken before the drain. Mutations never exclude each other, so an attempt the
    // drain waits on can still take the gate for its own promote.
    let gateKey: String?
    do {
      gateKey = try await beginInstallMutation(registration)
    } catch {
      return false  // cancelled while a meeting held the model: deletes nothing
    }
    let retired = await retireOwnedInstallUnderGate(registration, ownedModelsRoot: ownedModelsRoot)
    await endInstallMutation(gateKey)
    return retired
  }

  private func retireOwnedInstallUnderGate(
    _ registration: DeliveryRegistration, ownedModelsRoot: URL
  ) async -> Bool {
    let identity = registration.manifest.identity
    guard !Task.isCancelled else { return false }
    await drainForDeletion(identity)
    guard !Task.isCancelled else { return false }
    let admission = admission(for: registration)
    let staging = stagingDirectory(for: registration)
    let install = registration.installDirectory
    let fm = FileManager.default
    guard
      Self.ownedStrictly(install, by: ownedModelsRoot),
      PathSafety.resolvedPath(registration.metadataDirectory) != nil,
      PathSafety.resolvesInside(admission.markerURL, root: registration.metadataDirectory),
      PathSafety.resolvesInside(staging, root: registration.metadataDirectory),
      Self.installLocationIsSafe(registration),
      registration.legacyDonorDirectory.map({
        !PathSafety.resolvesInside($0, root: install)
      }) ?? true
    else {
      await AppLogger.shared.log(
        "Model delivery refused to retire \(identity.cacheKey): location not owned",
        level: .info, category: "Delivery")
      return false
    }
    do {
      // Remove, then treat only "no such file" as already gone: an existence
      // probe first would read a failed lookup as absence and skip a dangling
      // link, and the retirement would report success over residue.
      for url in [admission.markerURL, install, staging] {
        do {
          try fm.removeItem(at: url)
        } catch {
          let ns = error as NSError
          guard ns.domain == NSCocoaErrorDomain,
            ns.code == NSFileNoSuchFileError || ns.code == NSFileReadNoSuchFileError
          else { throw error }
        }
      }
    } catch {
      await AppLogger.shared.log(
        "Model delivery could not retire \(identity.cacheKey): \(error.localizedDescription)",
        level: .info, category: "Delivery")
      return false
    }
    setState(identity, .notReady)
    await AppLogger.shared.log(
      "Model delivery retired \(identity.cacheKey)", level: .info, category: "Delivery")
    return true
  }

  /// Positive containment for automatic deletion (#3546): the owned root must
  /// EXIST and resolve, and the install directory (or, when absent, its parent)
  /// must resolve strictly inside it. Unlike `PathSafety.resolvesInside`, a
  /// root that does not exist yet is not answered by its nearest ancestor:
  /// nothing gets deleted against a root that is not really there.
  /// Only a real absence counts as absent: an install that cannot be looked
  /// up, or that exists but does not resolve, refuses.
  nonisolated static func ownedStrictly(_ install: URL, by ownedRoot: URL) -> Bool {
    guard let rootPath = PathSafety.resolvedPath(ownedRoot) else { return false }
    switch PathSafety.reachability(of: install) {
    case nil:
      guard let installPath = PathSafety.resolvedPath(install) else { return false }
      return installPath != rootPath && PathSafety.contained(installPath, in: rootPath)
    case .absent?:
      guard let parentPath = PathSafety.resolvedPath(install.deletingLastPathComponent())
      else { return false }
      return parentPath == rootPath || PathSafety.contained(parentPath, in: rootPath)
    case .unreadable?, .indeterminate?:
      return false
    }
  }

  /// Test seam (internal): awaited inside the deletion drain, so a test can act
  /// while a deletion is held there.
  private var retirementDrainGateForTesting: (@Sendable () async -> Void)?

  func setRetirementDrainGateForTesting(_ gate: (@Sendable () async -> Void)?) {
    retirementDrainGateForTesting = gate
  }

  /// The drain both deleters share: a live attempt (the cancel drain barrier; a
  /// nothing-in-flight cancel is a no-op), then a live migration.
  private func drainForDeletion(_ identity: ModelIdentity) async {
    _ = await cancel(identity)
    if let retirementDrainGateForTesting { await retirementDrainGateForTesting() }
    if let live = migrationsInFlight[identity] {
      live.cancel()
      _ = await live.value
      migrationsInFlight[identity] = nil
    }
  }

  public func remove(_ registration: DeliveryRegistration) async -> RemoveOutcome {
    // #3972 R26: taken before the drain, as in `retireOwnedInstall`.
    let gateKey: String?
    do {
      gateKey = try await beginInstallMutation(registration)
    } catch {
      return .failed(DeliveryFailure(reason: .cancelled, detail: "remove:cancelled"))
    }
    let outcome = await removeUnderGate(registration)
    await endInstallMutation(gateKey)
    return outcome
  }

  private func removeUnderGate(_ registration: DeliveryRegistration) async -> RemoveOutcome {
    let identity = registration.manifest.identity
    // Drain any live attempt first (reuses the cancel drain barrier); a
    // nothing-in-flight cancel is a no-op.
    _ = await cancel(identity)
    let admission = admission(for: registration)
    let fm = FileManager.default
    // #2697: record the deliberate removal BEFORE deleting anything, and refuse
    // to delete if it cannot be recorded. Migration resurrects a model whose
    // install directory is empty, so without this line the next launch would
    // helpfully undo the removal the user just asked for. Written first because
    // the failure that matters is "deleted but not recorded"; the reverse leaves
    // a model that is present and simply never migrated again, which validation
    // and repair already handle.
    //
    // Review B3: scoped to families that HAVE a donor. Only those can be
    // resurrected by migration, and requiring a new file to be written before a
    // deletion is allowed would otherwise refuse the user who is deleting a
    // model precisely BECAUSE the disk is full — for families where nothing
    // could have brought it back anyway.
    if registration.legacyDonorDirectory != nil {
      guard
        LegacyDonorMigration.record(
          .declined, metadataDirectory: registration.metadataDirectory,
          manifest: registration.manifest)
      else {
        let failure = DeliveryFailure(reason: .cacheRepairFailed, detail: "remove:record_declined")
        setState(identity, .failed(failure))
        return .failed(failure)
      }
    }
    // #2697: then DRAIN any live migration before deleting. `migrate` is a
    // nonisolated async function, so it releases this actor at every await and a
    // publish can otherwise land between the deletions below — putting a
    // component back moments after the user asked for it to go. Cancelling is
    // not enough on its own; the wait is what makes the deletion the last write.
    if let live = migrationsInFlight[identity] {
      live.cancel()
      _ = await live.value
      migrationsInFlight[identity] = nil
    }
    // #3972: the drains above are awaits; a caller cancelled during them deletes nothing.
    guard !Task.isCancelled else {
      return .failed(DeliveryFailure(reason: .cancelled, detail: "remove:cancelled"))
    }
    do {
      // (1) Marker first: the admission truth. After this isAdmitted() is false.
      if fm.fileExists(atPath: admission.markerURL.path) {
        try fm.removeItem(at: admission.markerURL)
      }
      // (2) The model files: every top-level install root the manifest claims.
      for root in CacheAdmission.componentRoots(of: registration.manifest) {
        let url = registration.installDirectory.appendingPathComponent(root)
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
      }
      // (3) Staging for this identity (any resumable partials).
      let staging = stagingDirectory(for: registration)
      if fm.fileExists(atPath: staging.path) { try fm.removeItem(at: staging) }
    } catch {
      let failure = DeliveryFailure(reason: .cacheRepairFailed, detail: "remove")
      setState(identity, .failed(failure))
      return .failed(failure)
    }
    setState(identity, .notReady)
    await AppLogger.shared.log(
      "Model delivery removed \(identity.cacheKey)", level: .info, category: "Delivery")
    return .removed
  }

  // MARK: - Attempt lifecycle

  private func startAttempt(
    _ registration: DeliveryRegistration, trigger: DeliveryEvent.ValidationTrigger?,
    fetchIfMissing: Bool = true
  ) async -> DeliveryOutcome {
    let identity = registration.manifest.identity
    // Cache the registration HERE, before the attempt task exists and before
    // any suspension (#2109). It used to be written as a side effect of
    // `stagingDirectory(for:)`, which is only reached AFTER the suspending
    // existing-cache validation — so a cancel arriving in that window found no
    // registration and `hasStagedPartials(identity:)` returned false, reporting
    // a resumable download as non-resumable on all three cancel/terminal paths.
    // Every door lands here: `ensureModelAvailable` and `repair` route through
    // `joinOrStartFetch`, and `admitIfComplete` calls `startAttempt` directly.
    registrationsByIdentity[identity] = registration
    var entry = entries[identity, default: Entry()]
    entry.generation += 1
    entry.cancelLatched = false
    entry.activeTaskFetches = fetchIfMissing
    let generation = entry.generation
    let drain = entry.drainingTask
    entry.drainingTask = nil
    entries[identity] = entry

    let task = Task<DeliveryOutcome, Never> { [weak self] in
      if let drain {
        _ = await drain.value
        await self?.releaseInheritedReservation(identity, generation: generation)
      }
      guard let self else { return .failed(DeliveryFailure(reason: .unknown, detail: "gone")) }
      return await self.runAttempt(
        registration, generation: generation, trigger: trigger, fetchIfMissing: fetchIfMissing)
    }
    entries[identity]?.activeTask = task
    let outcome = await task.value
    clearTask(identity: identity, generation: generation)
    return outcome
  }

  /// #4911: the drained predecessor's reservation is released at the handoff;
  /// this attempt reserves its own bytes later in preflight.
  private func releaseInheritedReservation(_ identity: ModelIdentity, generation: Int) {
    guard entries[identity]?.generation == generation else { return }
    entries[identity]?.reservedBytes = 0
  }

  private func clearTask(identity: ModelIdentity, generation: Int) {
    guard var entry = entries[identity], entry.generation == generation else { return }
    entry.activeTask = nil
    entry.reservedBytes = 0
    entries[identity] = entry
  }

  private func runAttempt(
    _ registration: DeliveryRegistration, generation: Int,
    trigger: DeliveryEvent.ValidationTrigger?, fetchIfMissing: Bool = true
  ) async -> DeliveryOutcome {
    let identity = registration.manifest.identity
    let manifest = registration.manifest
    // Post-drain staleness stop (EG-1 #1287): a superseded attempt must not
    // touch disk.
    guard entries[identity]?.generation == generation else {
      return .failed(DeliveryFailure(reason: .cancelled))
    }
    let flags = DeliveryFlags.snapshot(family: identity.family, defaults: defaults)
    for (flag, value) in flags.activeOverrides {
      emit(identity, .flagActive(flag: flag, value: value))
    }
    let forceRevalidate = flags.forceRevalidate || trigger == .loadMiss
    if flags.forceRevalidate {
      // One-shot: self-clears after the pass it forced (D5 §1).
      defaults.removeObject(forKey: DeliveryFlags.key("forceRevalidate", family: identity.family))
    }

    let admission = admission(for: registration)

    // Marker fast path: admitted and not forced → done, no fetch (D7 row 11).
    // Emit the deduped availability signal (#1363 Decision E) so a warm
    // relaunch's cache hit is not invisible in the field.
    if !forceRevalidate, admission.isAdmitted() {
      // Emit BEFORE publishing `.admitted` (grounded r3 P2): an app-layer
      // observer flips its per-identity first_run baseline to false on
      // `.admitted`, so the availability event must be captured with the
      // pre-admission baseline. Enqueuing the event observer's work before the
      // state observer's preserves first_run=true for a genuine first run.
      emitAdmittedWithoutFetch(identity, reason: .markerFastPath)
      setState(identity, .admitted, ifGeneration: generation)
      return .admitted
    }

    // Existing-cache validation (D2 §4): one full hash pass, component grain.
    setState(identity, .preparing(validatingExistingCache: true), ifGeneration: generation)
    // Test-only barrier (#2109). Production is nil and this is a no-op.
    //
    // It exists because the ordering guarantee below it cannot be tested any
    // other way: in production this hash pass runs for SECONDS over gigabytes,
    // and a cancel landing inside it is the real defect. With unit fixtures the
    // same window is microseconds wide, so a polled test cannot land in it —
    // mutation-proved, a timing-based attempt passed against the pre-fix code
    // and would have shipped as coverage that detects nothing.
    await beforeExistingCacheValidationForTesting?()
    // Per-file liveness ticks: each validated file republishes the state so
    // the app-layer bridge advances the progress channel's mtime — the
    // sessionless wedge guard reads silence as a wedge, and a multi-second
    // hash pass must not be silent (D6 state 4).
    let controllerForTicks = self
    let validation = await admission.validateExistingCache(onFileValidated: { _ in
      Task { await controllerForTicks.tickValidating(identity, generation: generation) }
    })
    guard entries[identity]?.generation == generation, !Task.isCancelled else {
      return .cancelled(resumable: true)
    }

    let componentsToFetch = Set(manifest.filesByComponent.map(\.component))
      .subtracting(validation.verifiedComponents)

    // Repair means something WAS there and got replaced — a cold install's
    // all-missing components are a normal first download, not a repair
    // (code-diff r1 P3: first-run metrics must not read as repair storms).
    let repairedCount = validation.failedComponents.filter {
      admission.componentHasAnyFile($0)
    }.count

    // Everything already valid in place → admit without any fetch (legacy
    // migration path). No attempt events: no fetch sequence existed (D3).
    if componentsToFetch.isEmpty {
      // #3972 R26: the gate is released with an await before returning, in order.
      var gateKey: String?
      let result: DeliveryOutcome = await { () async -> DeliveryOutcome in
        do {
          gateKey = try await beginInstallMutation(registration)
        } catch {
          return .cancelled(resumable: true)
        }
        // The gate wait is a new await: a cancel or a newer attempt that arrived during it wins.
        guard entries[identity]?.generation == generation, !Task.isCancelled else {
          return .cancelled(resumable: true)
        }
        do {
          try admission.promoteAndAdmit(
            stagedComponents: [], stagingDirectory: stagingDirectory(for: registration),
            untouchedComponents: validation.verifiedComponents)
        } catch let failure as DeliveryFailure {
          // #2691: pass CacheAdmission's own failure through, exactly as the
          // post-fetch promote below already does. This arm used to replace every
          // throw with the fixed detail "admit_in_place", discarding the two
          // details that say WHICH half failed — `orphan_cleanup` and
          // `post_promote_stamp:<component>`. #2690's reporter could therefore
          // only ever see one generic word for a failure that had a specific
          // cause, and neither he nor the telemetry could tell an unremovable
          // entry from a bad post-promote stamp.
          return await finishFailed(identity, failure, generation: generation)
        } catch {
          // Everything else is a Cocoa error from one of the FIVE untyped `try`
          // sites this call can actually reach, and until #2691's follow-up they all
          // arrived as the bare word `admit_in_place`: removing the marker, creating
          // the install directory, reading attributes for the stamp, creating the
          // METADATA directory, and writing the marker.
          //
          // Five, not seven: this arm passes `stagedComponents: []`, so the
          // component loop at `CacheAdmission.swift:245-252` never iterates and its
          // remove/move throws belong to the post-fetch call alone. Counted by
          // reading what THIS call site reaches rather than what the function
          // contains, which is the distinction a first draft of this comment got
          // wrong. #2690's reporter throws at the metadata directory — his
          // `Application Support` is root-owned, so it cannot be created — and the
          // typed pass-through above does not reach him, because `FileManager` does
          // not mint `DeliveryFailure`.
          //
          // So carry the underlying error's identity. Domain and code ONLY: they
          // name EACCES in one word without putting a path, a home directory or a
          // user name into telemetry or a log line, and they are a closed set, so
          // this cannot become unbounded cardinality.
          let underlying = error as NSError
          let failure = DeliveryFailure(
            reason: .cacheRepairFailed,
            detail: "admit_in_place:\(underlying.domain):\(underlying.code)")
          return await finishFailed(identity, failure, generation: generation)
        }
        // No fetch happened (existing file adopted in place — the #1363 EG-1
        // migration path). Emit the deduped availability signal so this success
        // is not invisible; it is distinct from `attemptCompleted` (Decision E).
        // Emit BEFORE `.admitted` (grounded r3 P2) so a migration adoption is
        // captured with first_run=true — the app-layer observer flips the
        // baseline false on `.admitted`.
        emitAdmittedWithoutFetch(identity, reason: .adoptedInPlace)
        setState(identity, .admitted, ifGeneration: generation)
        return .admitted
      }()
      await endInstallMutation(gateKey)
      return result
    }

    // No-fetch adopt path (grounded r4 P2): components are missing/incomplete
    // and the caller (activation / settings-open) forbids an implicit fetch.
    // Settle at `.notReady` (→ "not installed", the Download button) with NO
    // fetch and NO failure event — a fresh download is the user's explicit
    // choice via `ensureModelAvailable`, never a side effect of selecting EG-1.
    if !fetchIfMissing {
      setState(identity, .notReady, ifGeneration: generation)
      return .failed(DeliveryFailure(reason: .unknown, detail: "not_present_no_fetch"))
    }

    // Repair prep: failed components leave the install dir before re-fetch.
    if !validation.failedComponents.isEmpty {
      let gateKey: String?
      do {
        gateKey = try await beginInstallMutation(registration)
      } catch {
        return .cancelled(resumable: true)
      }
      // The gate wait is a new await: a cancel or a newer attempt that arrived during it wins.
      guard entries[identity]?.generation == generation, !Task.isCancelled else {
        await endInstallMutation(gateKey)
        return .cancelled(resumable: true)
      }
      for component in validation.failedComponents {
        admission.removeComponent(component)
      }
      await endInstallMutation(gateKey)
    }

    // Disk preflight against the reservation ledger (D4 §2) — BEFORE any
    // network or staging write; a rejected attempt emits attempt_failed
    // WITHOUT attempt_started (D3).
    let staging = stagingDirectory(for: registration)
    let fetchFiles = manifest.files.filter { componentsToFetch.contains($0.component) }

    // #2697: the staging directory a fetch writes THROUGH must be somewhere we
    // own. This check used to be a side effect of the donor importer that ran
    // here; the importer moved out (`LegacyDonorMigration`, which runs before an
    // attempt and writes into the install directory, not staging), and the check
    // had to survive on its own terms rather than as somebody else's by-product.
    // `ManifestFetchTask` below writes into staging with no containment check of
    // its own, and promotion then moves component roots out of whatever staging
    // resolves to.
    // #3546: checked BEFORE the disk accounting below, which reads (and may
    // hash) staged files; an unsafe staging path is never read.
    guard StagingSafety.isSafe(staging: staging, metadataDirectory: registration.metadataDirectory)
    else {
      let failure = DeliveryFailure(
        reason: .cacheRepairFailed, detail: "unsafe_staging:outside_metadata")
      return await finishFailed(identity, failure, generation: generation)
    }

    // #5266 (plan §3.1): one source snapshot and one transfer-path decision,
    // after containment and before staged accounting, writing nothing. The same
    // snapshot goes to the fetcher.
    let sources = flags.orderedSources(from: manifest)
    let transferPath = ManifestFetchTask.transferPath(
      manifest: manifest, effectiveSources: sources,
      donorDirectory: registration.legacyDonorDirectory, staging: staging)

    // #3546 (contract §4d): one accounting per file, from the transport layout
    // the fetcher writes. `logicalStaged` feeds progress; `diskNeeded` feeds the
    // refusal and the reservation as the worst case over every permitted
    // source, which for a parts-capable file includes the whole assembly output
    // on top of the missing parts.
    var accounting:
      [(
        file: DeliveryManifest.File,
        staged: (logicalStaged: Int64, diskNeeded: Int64, assemblyFloor: Int64)
      )] =
        []
    for file in fetchFiles {
      let staged = await ManifestFetchTask.stagedAccounting(
        of: file, sources: sources, in: staging)
      accounting.append((file: file, staged: staged))
    }
    // The accounting may hash a full-size staged parts file: a cancel or a
    // superseding attempt that landed meanwhile wins, before any reservation.
    guard entries[identity]?.generation == generation, !Task.isCancelled else {
      return finishCancelled(identity, generation: generation)
    }
    let stagedBytes = accounting.reduce(Int64(0)) { $0 + $1.staged.logicalStaged }
    let verifiedInPlaceBytes = manifest.totalBytes - fetchFiles.reduce(0) { $0 + $1.sizeBytes }
    // #2697: bytes the DONOR can supply are not bytes we have to make room to
    // download. This is a stat-only reckoning — nothing is read, copied or
    // written here — so the D3 rule that no staging or network write precedes
    // the preflight still holds.
    //
    // Without it, a user whose model is complete in the legacy shared directory
    // and whose disk is nearly full is refused with `insufficientDisk` while
    // every byte they need sits on the same volume, one clone away. That was
    // the defect this issue opened on.
    let donorSuppliableBytes: Int64 = {
      guard let donor = registration.legacyDonorDirectory else { return 0 }
      // #3546: a donor-suppliable file saves ALL of its disk need, which for a
      // parts file includes the assembly output, not just its size.
      return accounting.reduce(Int64(0)) { sum, entry in
        let candidate = donor.appendingPathComponent(entry.file.resolvedInstallPath)
        return CacheAdmission.sizeMatches(url: candidate, expected: entry.file.sizeBytes)
          ? sum + entry.staged.diskNeeded : sum
      }
    }()
    // Cloud review P2: the donor subtraction decides the REFUSAL and must not
    // decide the RESERVATION, because it rests on a SIZE match and a size match
    // is not a correctness check. A donor file of the right size and the wrong
    // bytes is staged, fails its hash inside `ManifestFetchTask`, and is
    // downloaded after all — so a reservation that had already discounted it
    // leaves a nearly-full disk to discover the shortfall as ENOSPC mid-fetch.
    //
    // Split, because the two numbers answer different questions. REFUSING asks
    // "might this user already have the bytes", and refusing someone whose model
    // is complete one clone away is the defect this issue opened on. RESERVING
    // asks "how much must I hold back from other families", and the honest
    // answer there is the worst case, where the donor turns out to be stale.
    //
    // The residue is stated rather than argued away: a user with a STALE donor
    // AND a nearly-full disk now reaches the fetch and can hit ENOSPC, where a
    // pessimistic refusal would have stopped earlier with a cleaner message.
    // That trade is deliberate — the optimistic half is common and the stale
    // half is rare, and today's code refuses the common one.
    let missingBytes = accounting.reduce(Int64(0)) { $0 + $1.staged.diskNeeded }
    let remainingBytes = max(0, missingBytes - donorSuppliableBytes)
    let required = Int64(Double(remainingBytes) * manifest.admission.headroomFactor)
    let reservedRequirement = Int64(
      Double(max(0, missingBytes)) * manifest.admission.headroomFactor)
    let otherReservations = entries.reduce(Int64(0)) { sum, kv in
      // A released entry (reservedBytes == 0) holds nothing, floor included.
      guard kv.key != identity, kv.value.reservedBytes > 0 else { return sum }
      var written: Int64 = 0
      if case .downloading(_, let shown, _) = kv.value.state {
        written = max(0, shown - kv.value.progressBaseline)
      }
      return sum + max(kv.value.reservedFloor, kv.value.reservedBytes - written)
    }
    let available = availableDiskBytes(registration.installDirectory) ?? .max
    // Staged partials are NOT reclaimable headroom here: `remainingBytes`
    // already excludes them (they are kept and resumed, not re-downloaded),
    // so adding them to `available` would double-count and let a resumed
    // attempt start into ENOSPC (code-diff r2 P2). EG-1's reclaimable rule
    // applied to a REQUIRED computed from the full artifact size; ours nets
    // staged bytes out of required instead.
    if available - otherReservations < required {
      let failure = DeliveryFailure(
        reason: .insufficientDisk, detail: "preflight:\(required)", requiredBytes: required)
      return await finishFailed(identity, failure, generation: generation)
    }
    if var entry = entries[identity] {
      // The pessimistic figure: what this attempt could still need if every
      // donor file turns out to be stale.
      // #3546: the assembly output a parts-capable file can still allocate
      // after its network bytes land stays reserved too. #5266: the larger of
      // the two is held unchanged until the attempt's ordinary
      // success/failure/cancel release; progress never shrinks it.
      let assemblyFloor = accounting.reduce(Int64(0)) { $0 + $1.staged.assemblyFloor }
      entry.reservedFloor = Int64(Double(assemblyFloor) * manifest.admission.headroomFactor)
      entry.reservedBytes = max(reservedRequirement, entry.reservedFloor)
      entry.progressBaseline = verifiedInPlaceBytes + stagedBytes
      entries[identity] = entry
    }

    // #2697: REPAIR FROM THE DONOR BEFORE THE NETWORK, and it is a plain read
    // into the staging directory the fetcher is about to write into.
    //
    // Measured on the founder's machine: corrupting ONE file in the owned
    // installation used to repair by downloading 483 MB with a complete donor
    // copy on disk the whole time. Offline that is not a slower repair, it is no
    // model.
    //
    // Nothing here decides anything. `ManifestFetchTask` below verifies every
    // staged file's size and SHA-256 and skips the ones that pass, and
    // `promoteAndAdmit` moves only what verified — so a donor file that is
    // stale, truncated or from another revision costs one clone and falls
    // through to a normal download. This is the same shape #2483 shipped, kept
    // deliberately dumb: the coordinator, chain and shared candidate directory
    // that a smarter version needed produced three defects in three review
    // rounds, all in the handoff rather than in the work.
    var donorStagedFiles = 0
    if let donor = registration.legacyDonorDirectory, !componentsToFetch.isEmpty {
      let staged = await LegacyDonorMigration.stageFromDonor(
        manifest: manifest, components: componentsToFetch, donor: donor, staging: staging)
      guard entries[identity]?.generation == generation, !Task.isCancelled else {
        return finishCancelled(identity, generation: generation)
      }
      donorStagedFiles = staged.files
      if staged.files > 0 {
        await AppLogger.shared.log(
          "Model delivery staged \(staged.files) file(s), \(staged.bytes) bytes from the "
            + "legacy shared directory before any network use", level: .info, category: "Delivery")
      }
    }

    // Accepted: this is the attempt_started line (accept-gated, EG-1
    // discipline; resumed truth from disk).
    // Cloud review P2: donor-staged files count. `stagedBytes` is measured
    // BEFORE `stageFromDonor` runs, so a repair that took every byte from the
    // donor and downloaded nothing was reporting `resumed: false` — describing a
    // cold fetch that did not happen. The removed importer counted its own
    // reproduced files here for exactly this reason.
    let resumed = stagedBytes > 0 || donorStagedFiles > 0
    emit(identity, .attemptStarted(resumed: resumed))
    // #5266: the file-job cap is read once here, at the accepted fetch, and
    // reported only when it differs from the family default (D5 §1).
    let maxConcurrentFiles = DeliveryFlags.maxConcurrentFiles(
      family: identity.family, defaults: defaults)
    if maxConcurrentFiles != DeliveryFlags.defaultMaxConcurrentFiles(for: identity.family) {
      emit(identity, .flagActive(flag: "maxConcurrentFiles", value: String(maxConcurrentFiles)))
    }
    let startedAt = ContinuousClock.now
    setState(
      identity,
      .downloading(
        fractionCompleted: Double(verifiedInPlaceBytes + stagedBytes) / Double(manifest.totalBytes),
        bytesWritten: verifiedInPlaceBytes + stagedBytes, totalBytes: manifest.totalBytes),
      ifGeneration: generation)

    let controller = self
    var fetchTask = ManifestFetchTask(
      manifest: manifest, stagingDirectory: staging,
      sources: sources,
      componentsToFetch: componentsToFetch,
      verifiedInPlaceBytes: verifiedInPlaceBytes,
      onProgress: { bytes, total in
        Task {
          await controller.applyProgress(
            identity, bytes: bytes, total: total, generation: generation)
        }
      },
      onSourceFailover: { reason, fromSourceID, toSourceID in
        // Awaited rather than spawned. See `onSourceFailover`'s own doc: a
        // detached Task here is unordered against the `fetchTask.run()`
        // continuation below, which can publish a terminal event first or let a
        // cancel bump the generation so this call's guard drops the failover.
        // Re-entering the actor is safe: the controller is SUSPENDED at that
        // await, so it is not held.
        await controller.noteFailover(
          identity, reason: reason, fromSourceID: fromSourceID, toSourceID: toSourceID,
          generation: generation)
      })
    fetchTask.transferPath = transferPath
    fetchTask.maxConcurrentFiles = maxConcurrentFiles
    fetchTask.onFileJob = { file, phase in
      await controller.noteFileJob(identity, file: file, phase: phase)
    }
    if let assemblyWriteForTesting { fetchTask.assemblyWrite = assemblyWriteForTesting }
    if let backoffSleepForTesting { fetchTask.backoffSleep = backoffSleepForTesting }

    // #3972 R26: the gate is released with an await after the attempt's terminal outcome, in
    // order, on every exit (a cancelled gate wait is caught as `CancellationError` below).
    var gateKey: String?
    let result: DeliveryOutcome = await { () async -> DeliveryOutcome in
      do {
        let outcome = try await fetchTask.run()
        // #3972 R26: the meeting gate is taken BEFORE the terminal-winner check, so the check and
        // the promote below remain one synchronous slice after the only new await.
        gateKey = try await beginInstallMutation(registration)
        // Terminal-winner gate (exhaustive r7 P1): from here through the
        // completed emit there is NO await, so this is one synchronous actor
        // slice — a racing cancel() either bumped the generation BEFORE this
        // check (cancellation wins; no promote, no completed event) or runs
        // AFTER the slice (completion won; cancel() sees .admitted and emits
        // nothing). completed + cancel can never both fire for one attempt.
        guard entries[identity]?.generation == generation, !Task.isCancelled else {
          return finishCancelled(identity, generation: generation)
        }
        setState(identity, .verifying)
        try admission.promoteAndAdmit(
          stagedComponents: componentsToFetch, stagingDirectory: staging,
          untouchedComponents: validation.verifiedComponents)
        // Repair visibility (one event per validation pass, D3): only when an
        // EXISTING cache lost components — a cold first install repairs nothing.
        if repairedCount > 0 {
          emit(
            identity,
            .validationRepair(componentsCount: repairedCount, trigger: trigger ?? .markerMismatch))
        }
        emit(
          identity,
          .attemptCompleted(
            durationBucket: Self.durationBucket(since: startedAt),
            bytesDownloadedBucket: Self.bytesBucket(outcome.bytesDownloaded),
            sourcesUsed: outcome.sourcesUsed, finalSourceID: outcome.finalSourceID,
            repairedComponentsCount: repairedCount,
            speed: Self.attemptSpeed(
              outcome.transfer, parallelFiles: maxConcurrentFiles, resumed: resumed)))
        setState(identity, .admitted)
        try? FileManager.default.removeItem(at: staging)
        // Post-admission reclamation (#2119). The bootstrap call catches staging
        // abandoned before this launch; this one catches anything superseded by
        // the admission that just happened.
        sweepSupersededStaging(registration)
        // The local line is written by the `.attemptCompleted` arm of
        // `deliveryLogLine` (#2135). An ad-hoc call here as well would print TWO
        // lines for one admission, and a doubled line invites reading one
        // occurrence as two — the misreading this issue exists to prevent.
        return .admitted
      } catch let failure as DeliveryFailure where failure.reason == .cancelled {
        return finishCancelled(identity, generation: generation)
      } catch is CancellationError {
        return finishCancelled(identity, generation: generation)
      } catch let failure as DeliveryFailure {
        return await finishFailed(identity, failure, generation: generation)
      } catch {
        let failure = ManifestFetchTask.classifyTransportError(error, sourceID: nil)
        return await finishFailed(identity, failure, generation: generation)
      }
    }()
    await endInstallMutation(gateKey)
    return result
  }

  /// The ONE terminal-failure exit: state, event, and the app.log line move
  /// together — a failure class that skips any of the three is invisible to
  /// one of its consumers (drill 12 found the preflight reject silent in
  /// app.log while the catch path logged, 2026-07-06).
  private func finishFailed(
    _ identity: ModelIdentity, _ failure: DeliveryFailure, generation: Int
  ) async -> DeliveryOutcome {
    // Terminal-winner gate, failure side (code-diff r9 P2 — twin of the
    // completed path's no-await slice, exhaustive r7 P1): a racing cancel()
    // or a superseding startAttempt() bumped the generation, so that winner
    // owns the terminal event — a stale attempt must not emit or log a
    // second one (attempt_failed + cancel for one attempt). It only reports
    // the stale outcome, without publishing state or an event.
    guard entries[identity]?.generation == generation else {
      return .cancelled(resumable: hasStagedPartials(identity: identity))
    }
    setState(identity, .failed(failure), ifGeneration: generation)
    emit(
      identity,
      .attemptFailed(
        reason: failure.reason, failingSourceID: failure.failingSourceID, detail: failure.detail))
    // The local line is written by the `.attemptFailed` arm of
    // `deliveryLogLine` (#2135), from the emit two statements above. It carries
    // the failing source id as well, which this call could not.
    return .failed(failure)
  }

  /// Cancel exit: an explicit `cancel()` owns its event, and a stale generation's
  /// terminal belongs to whoever bumped it. A still-current, unlatched attempt
  /// reports its own cancellation, never a paired attempt_failed(cancelled)
  /// (D3 sequencing invariant; #4911).
  private func finishCancelled(_ identity: ModelIdentity, generation: Int) -> DeliveryOutcome {
    let resumable = hasStagedPartials(identity: identity)
    if entries[identity]?.generation == generation, entries[identity]?.cancelLatched != true {
      // Task cancellation without a cancel() call: still one cancel event.
      setState(identity, .cancelled(resumable: resumable))
      emit(identity, .cancel(phaseAtCancel: "downloading", resumable: resumable))
    }
    return .cancelled(resumable: resumable)
  }

  // MARK: - Progress + state plumbing

  /// Display only (#5266): the disk reservation is held from acceptance to
  /// terminal release and is never touched here. Each progress callback hops
  /// onto the actor in its own `Task`, so callbacks can arrive out of order;
  /// only a strictly higher count for the live downloading generation is
  /// published, which keeps the bar from moving backward.
  func applyProgress(_ identity: ModelIdentity, bytes: Int64, total: Int64, generation: Int) {
    guard entries[identity]?.generation == generation,
      case .downloading(_, let shown, _) = entries[identity]?.state, bytes > shown
    else { return }
    setState(
      identity,
      .downloading(
        fractionCompleted: Double(bytes) / Double(total), bytesWritten: bytes, totalBytes: total),
      ifGeneration: generation)
  }

  private func tickValidating(_ identity: ModelIdentity, generation: Int) {
    guard entries[identity]?.generation == generation,
      case .preparing = entries[identity]?.state
    else { return }
    setState(identity, .preparing(validatingExistingCache: true))
  }

  /// **The local log and telemetry legitimately disagree here, and only here.**
  ///
  /// Awaiting this call orders it against the `fetchTask.run()` continuation. It
  /// does NOT order it against a concurrent `cancel()`: both enter this actor,
  /// and a cancel serviced first bumps the generation, after which the guard
  /// below discards the event (#2135 cloud review, round 2).
  ///
  /// Dropping it is CORRECT for telemetry and WRONG for the log, because the two
  /// answer different questions. **A telemetry event is a claim about an
  /// attempt**, so an event belonging to a superseded generation must not be
  /// attributed to the live one — that is exactly what the guard is for.
  /// **A log line is a record of an occurrence**, and the failover genuinely
  /// happened, before the cancel, whatever the generation did afterwards.
  /// Suppressing it makes the log lie by omission about a real event — and a
  /// missing line reads as "it did not happen", which is the direction that
  /// produces confidently wrong conclusions.
  ///
  /// So the line is written unconditionally and the EMIT stays guarded. This is
  /// the one place these two channels diverge; everywhere else the switch inside
  /// `emit` serves both. Do not "tidy" this by moving the log back below the
  /// guard, and do not fix it by relaxing the guard — the guard is right about
  /// its own question.
  /// #5266: a pooled file job's start/end witness. Local log only, never a
  /// telemetry event, and written whatever the generation did since, like the
  /// failover line above: a log line records an occurrence.
  func noteFileJob(
    _ identity: ModelIdentity, file: String, phase: ManifestFetchTask.FileJobPhase
  ) {
    #if DEBUG
      enqueueDeliveryLogLine { sequence in
        Self.fileJobLogLine(identity: identity, file: file, phase: phase, sequence: sequence)
      }
    #endif
  }

  private func noteFailover(
    _ identity: ModelIdentity, reason: DeliveryFailureClass, fromSourceID: String,
    toSourceID: String, generation: Int
  ) {
    let event = DeliveryEvent.sourceFailover(
      reason: reason, fromSourceID: fromSourceID, toSourceID: toSourceID)
    guard entries[identity]?.generation == generation else {
      #if DEBUG
        enqueueDeliveryLog(identity, event)
      #endif
      return
    }
    emit(identity, event)
  }

  private func setState(
    _ identity: ModelIdentity, _ state: DeliveryState, ifGeneration generation: Int
  ) {
    guard entries[identity]?.generation == generation else { return }
    setState(identity, state)
  }

  private func setState(_ identity: ModelIdentity, _ state: DeliveryState) {
    entries[identity, default: Entry()].state = state
    for observer in stateObservers { observer(identity, state) }
  }

  /// Emit `admittedWithoutFetch` at most once per identity per reason per
  /// process (#1363 §16.3). Called only from no-await slices (both no-fetch
  /// admission points), so no generation gate is needed here.
  private func emitAdmittedWithoutFetch(
    _ identity: ModelIdentity, reason: DeliveryEvent.AdmissionReason
  ) {
    let key = "\(identity.cacheKey)|\(reason.rawValue)"
    guard admittedWithoutFetchSeen.insert(key).inserted else { return }
    emit(identity, .admittedWithoutFetch(reason: reason))
  }

  private func emit(_ identity: ModelIdentity, _ event: DeliveryEvent) {
    #if DEBUG
      enqueueDeliveryLog(identity, event)
    #endif
    guard !eventObservers.isEmpty else {
      // Pre-attach buffer (drained by the first `addEventObserver`). Bounded:
      // a launch window emits a handful of events; if something pathological
      // floods before attach, keep the EARLIEST — attempt_started/failed at
      // the front are the ones the funnel cannot lose.
      if pendingEvents.count < 64 { pendingEvents.append((identity, event)) }
      return
    }
    for observer in eventObservers { observer(identity, event) }
  }

  // MARK: - Local log (#2135)

  #if DEBUG

    /// Emit order, minted on this actor. Present in every line so a reader can
    /// see a gap, and so a residual reordering is legible rather than silently
    /// wrong.
    private var deliveryLogSequence: UInt64 = 0

    /// The tail of a chain of writes. Each write awaits its predecessor, so the
    /// FILE order matches emit order. Separate unstructured `Task`s are not
    /// FIFO, and this log's whole value is that a sequence can be read top to
    /// bottom — a sequence number alone would make disorder auditable, never
    /// readable.
    ///
    /// Best-effort at process termination, stated rather than hidden:
    /// `applicationWillTerminate` is synchronous and cannot await this tail, so
    /// a rapid quit or a `kill -9` can discard unwritten lines. Guaranteeing a
    /// drain needs a wider asynchronous-termination design, which is not
    /// justified for a debug diagnostic.
    private var deliveryLogTail: Task<Void, Never>?

    /// Test seam. A recorder installed HERE observes the production enqueue
    /// path — the same rendering, the same chain, the same call site — rather
    /// than a substitute renderer, which would prove a stub instead of the
    /// production body.
    private var deliveryLogSinkForTesting: (@Sendable (String) async -> Void)?

    package func setDeliveryLogSinkForTesting(_ sink: (@Sendable (String) async -> Void)?) {
      deliveryLogSinkForTesting = sink
    }

    /// Await the write chain. Tests need this because the assertion is about
    /// what LANDED, and the chain is the thing that decides when that is true.
    package func flushDeliveryLogsForTesting() async {
      await deliveryLogTail?.value
    }

    /// Render on the actor, in emit order, then hand the finished string off.
    /// The string is therefore correct whatever the writer does.
    private func enqueueDeliveryLog(_ identity: ModelIdentity, _ event: DeliveryEvent) {
      enqueueDeliveryLogLine { sequence in
        Self.deliveryLogLine(identity: identity, event: event, sequence: sequence)
      }
    }

    /// #5266: the one sequenced, chained write; every local line goes through it.
    private func enqueueDeliveryLogLine(_ render: (UInt64) -> String) {
      deliveryLogSequence &+= 1
      let line = render(deliveryLogSequence)
      let previous = deliveryLogTail
      let sink = deliveryLogSinkForTesting
      deliveryLogTail = Task {
        await previous?.value
        if let sink {
          await sink(line)
        } else {
          await AppLogger.shared.log(line, level: .info, category: "Delivery")
        }
      }
    }

    /// The ONE place a `DeliveryEvent` becomes a local log line.
    ///
    /// A `switch` rather than a list of call sites, and that is the mechanism
    /// rather than a preference: the compiler owns exhaustiveness, so a ninth
    /// event fails to BUILD here until someone decides its line. A hand-written
    /// list is a convention, and a convention with a comment claiming it is
    /// exhaustive is how a new enum member gets silently dropped (#2207).
    ///
    /// `Model delivery admitted` and `Model delivery failed` reproduce the
    /// wording of the two ad-hoc lines this replaces, verbatim, because those
    /// are what someone greps for today.
    ///
    /// THE STRING RETURNED HERE IS NOT THE LINE A READER SEES. `AppLogger`
    /// prefixes a timestamp, a level and the CATEGORY before writing
    /// (`AppLogger.swift`, `writeRendered`), and this event's category is
    /// `Delivery` — see the `AppLogger.shared.log(... category: "Delivery")`
    /// call a few lines above. So the composed line reads:
    ///
    ///     [2026-08-25T01:14:02-0400] [INFO] [Delivery] [#1] Model delivery admitted …
    ///
    /// The sequence prefix is therefore `[#N]` and not `[delivery #N]`: the
    /// category token already says Delivery, and the longer form stuttered the
    /// word three times in two adjacent bracketed tokens (#2399). Anyone
    /// editing this prefix is editing the middle of that composed line, which
    /// nothing at this declaration would otherwise say — the unit test below
    /// pins THIS string and is downstream of the wrapper, so it cannot see the
    /// composed form at all.
    package static func deliveryLogLine(
      identity: ModelIdentity, event: DeliveryEvent, sequence: UInt64
    ) -> String {
      let prefix = "[#\(sequence)]"
      let key = identity.cacheKey
      switch event {
      case .attemptStarted(let resumed):
        return "\(prefix) Model delivery attempt started \(key): resumed=\(resumed)"
      case .attemptCompleted(
        let durationBucket, let bytesDownloadedBucket, let sourcesUsed, let finalSourceID,
        let repairedComponentsCount, let speed):
        // #5266: unknown speed fields add nothing to the line.
        let optional: [(String, String?)] = [
          ("throughput", speed.throughputBucket), ("protocol", speed.httpProtocol),
          ("connect", speed.connectMsBucket), ("ttfb", speed.ttfbMsBucket),
          ("colo", speed.edgeColo),
        ]
        let speedFields = optional.compactMap { name, value in value.map { " \(name)=\($0)" } }
          .joined()
        return
          "\(prefix) Model delivery admitted \(key): duration=\(durationBucket) "
          + "bytes=\(bytesDownloadedBucket) sources=\(sourcesUsed) "
          + "final_source=\(finalSourceID) repaired=\(repairedComponentsCount)"
          + speedFields + " parallel_files=\(speed.parallelFiles) resumed=\(speed.resumed)"
      case .attemptFailed(let reason, let failingSourceID, let detail):
        let detailSuffix = detail.map { " (\($0))" } ?? ""
        let sourceSuffix = failingSourceID.map { " source=\($0)" } ?? ""
        return
          "\(prefix) Model delivery failed \(key): \(reason.rawValue)\(detailSuffix)"
          + sourceSuffix
      case .sourceFailover(let reason, let fromSourceID, let toSourceID):
        return
          "\(prefix) Model delivery source failover \(key): \(fromSourceID) -> "
          + "\(toSourceID), reason=\(reason.rawValue)"
      case .validationRepair(let componentsCount, let trigger):
        return
          "\(prefix) Model delivery validation repair \(key): "
          + "components=\(componentsCount) trigger=\(trigger.rawValue)"
      case .cancel(let phaseAtCancel, let resumable):
        return
          "\(prefix) Model delivery cancelled \(key): phase=\(phaseAtCancel) "
          + "resumable=\(resumable)"
      case .flagActive(let flag, let value):
        return "\(prefix) Model delivery flag active \(key): \(flag)=\(value)"
      case .admittedWithoutFetch(let reason):
        return
          "\(prefix) Model delivery admitted \(key) without fetch: reason=\(reason.rawValue)"
      }
    }

    /// #5266: a pooled file job's witness line. `file` is the relative install
    /// path; no URL or absolute path is written.
    static func fileJobLogLine(
      identity: ModelIdentity, file: String, phase: ManifestFetchTask.FileJobPhase,
      sequence: UInt64
    ) -> String {
      let prefix = "[#\(sequence)] Model delivery file job"
      switch phase {
      case .started:
        return "\(prefix) started \(identity.cacheKey): file=\(file)"
      case .ended(let result):
        return "\(prefix) ended \(identity.cacheKey): file=\(file) result=\(result)"
      }
    }

  #endif

  // MARK: - Paths + disk

  /// Reclaim staging directories for superseded revisions of this
  /// registration's model (#2109, #2119).
  ///
  /// A partially-downloaded revision that is later superseded is otherwise
  /// never deleted: staging is keyed by `cacheKey`, a successful admission
  /// removes only its OWN directory, and nothing enumerates the rest. Up to a
  /// full model's worth of bytes per abandoned revision, permanently.
  ///
  /// NOT gated on `admission.evictPreviousRevisions`, deliberately, and the
  /// divergence from the superseded-MARKER cleanup is the point. That flag
  /// protects a legitimate choice: keeping a previous revision installed and
  /// usable. Staging is not an install — it is resume CACHE, and the marker is
  /// what makes an install real. The worst case of deleting it is refetched
  /// bytes if a later build re-pins that revision, never a broken or unusable
  /// model. Gating it would inherit the defect #2109's own comments name:
  /// three of four shipped manifests carry that flag's value copied from a
  /// sibling, so for most artefacts it encodes nobody's decision.
  ///
  /// SAME VARIANT is part of the match, not a detail. Whisper transcription
  /// and Live Preview deliberately SHARE this one metadata directory while
  /// keeping separate install directories, on the stated grounds that
  /// `cacheKey` includes the variant so their staging and markers cannot
  /// collide. If this match ever loosened to family+name it would delete
  /// across two models designed to coexist here, and the symptom would be a
  /// preview download losing its staging for no visible reason (framing from
  /// the session building #2123, who owns that pair).
  ///
  /// LIVENESS IS BUILT FORWARD. Identity → URL is total; URL → identity is
  /// not, because `cacheKey` flattens name and revision. So the protected set
  /// is derived from entries that actually have work in flight, mapped to
  /// their URLs through the pure path helper, and candidates are compared
  /// against it. Nothing parses a directory name back into an identity.
  ///
  /// A retained entry is NOT liveness: entries survive `clearTask`, so keying
  /// on their presence would protect long-dead revisions forever and quietly
  /// defeat the sweep. Only a non-nil `activeTask` or `drainingTask` counts.
  ///
  /// Best-effort per entry, and the whole method is suspension-free between
  /// building the protected set and deleting, so no attempt can start in the
  /// gap.
  public func sweepSupersededStaging(_ registration: DeliveryRegistration) {
    let identity = registration.manifest.identity

    // THE KILL SWITCH REFUSES THE WHOLE SWEEP, before any read or unlink.
    //
    // Every other byte-mutating path into this controller is gated by the
    // ADAPTER, which returns early while delivery is disabled
    // (`EGOneDeliveryAdapter` line ~93: "delivery is disabled (§16.6): no
    // mutation"). That is why the flag snapshot in `startAttempt` does not
    // check `familyEnabled` and its comment can say the snapshot "only runs
    // when delivery is on" — nothing reaches it otherwise.
    //
    // This method is a PUBLIC door the adapter does not stand in front of:
    // four bootstrap sites call it directly. Without this guard, launching
    // during an incident freeze deletes superseded staging — resumable
    // multi-GB partials — at the exact moment nothing is permitted to
    // re-fetch them. The retired WhisperKit legacy upgrade coordinator's step 0 gated its
    // own deletion run for this reason and names the harm: deleting while
    // disabled strands a user with neither the old copy nor a fetchable
    // replacement.
    //
    // Gated HERE rather than at the four call sites, so a fifth caller
    // cannot reintroduce it by omission.
    //
    // This does not weaken #2109's cleanup guarantee: the key defaults to
    // TRUE, so every ordinary user still sweeps. Only an operator who has
    // deliberately frozen delivery defers cleanup, and it resumes on the
    // next launch after the switch returns.
    guard DeliveryFlags.snapshot(family: identity.family, defaults: defaults).familyEnabled
    else { return }

    let candidates = PriorRevisionAdmission.supersededStagingURLs(
      for: identity, metadataDirectory: registration.metadataDirectory)
    guard !candidates.isEmpty else { return }

    // Compare RESOLVED PATHS, never URL objects. A URL from
    // `contentsOfDirectory` and one built with `appendingPathComponent` can
    // denote the same directory and still differ as values: macOS temp roots
    // resolve `/var/...` to `/private/var/...`, and directory URLs may or may
    // not carry a trailing slash. Set membership on the raw URLs therefore
    // silently never matched, and the protection failed OPEN — the sweep
    // deleted staging for a download that was actively running. Caught by
    // `sweepNeverDeletesStagingForAnAttemptInFlight`.
    func key(_ url: URL) -> String {
      url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    var protectedKeys: Set<String> = []
    for (liveIdentity, entry) in entries where entry.activeTask != nil || entry.drainingTask != nil
    {
      guard let liveRegistration = registrationsByIdentity[liveIdentity] else { continue }
      protectedKeys.insert(key(Self.stagingDirectoryURL(for: liveRegistration)))
    }

    let fm = FileManager.default
    for candidate in candidates where !protectedKeys.contains(key(candidate)) {
      try? fm.removeItem(at: candidate)
    }
  }

  /// Whether the identity is in the LIVE DRAINING window (#2119 test support).
  ///
  /// Both halves are required. "No active task" alone is also true AFTER the
  /// drain finishes, so a test parking on it could sweep once draining had
  /// already completed and miss the very window it claims to cover — the
  /// draining branch would go unexercised while the test read green.
  func isDrainingForTesting(_ identity: ModelIdentity) -> Bool {
    guard let entry = entries[identity] else { return false }
    return entry.activeTask == nil && entry.drainingTask != nil
  }

  /// Test-only barrier awaited after `.preparing` publishes and BEFORE the
  /// existing-cache validation suspends (#2109). Never set in production.
  ///
  /// Deliberately `internal`, not `package` or `public`: the test target uses
  /// `@testable import`, so internal is reachable, and widening it would put a
  /// test hook on the delivery API that other modules could call. Matches the
  /// module's existing seam precedent (`ChunkAppendDelegate.protocolClassesForTesting`),
  /// which is likewise internal and not `#if DEBUG` — keeping it out of a DEBUG
  /// guard means the covering test compiles and runs in the Release lane too,
  /// rather than silently vanishing from it.
  var beforeExistingCacheValidationForTesting: (@Sendable () async -> Void)?

  /// Cross-actor setter for the barrier above; an actor's stored property
  /// cannot be assigned from outside its isolation.
  func setBeforeExistingCacheValidationForTesting(_ hook: (@Sendable () async -> Void)?) {
    beforeExistingCacheValidationForTesting = hook
  }

  /// Fired the instant `cancel` moves an attempt from `activeTask` to
  /// `drainingTask` (#2119 test support). Never set in production.
  ///
  /// Exists because the alternative is POLLING, and polling this particular
  /// transition starves it: every probe is a hop onto this actor, so a tight
  /// `Task.yield()` loop keeps the controller answering "are you draining yet"
  /// instead of draining. That test passed locally and timed out on post-merge
  /// main, where the runner has fewer cores — a signal removes the race rather
  /// than betting against it (test-timing.md: wait on a signal, use a deadline
  /// only as the fallback AROUND it).
  ///
  /// Synchronous and non-async on purpose: it runs inside the actor-isolated
  /// window between the move landing and `task.cancel()`, so it must not
  /// suspend and let that window close before the waiter is released.
  var afterMovedToDrainingForTesting: (@Sendable () -> Void)?

  /// Cross-actor setter; see `setBeforeExistingCacheValidationForTesting`.
  func setAfterMovedToDrainingForTesting(_ hook: (@Sendable () -> Void)?) {
    afterMovedToDrainingForTesting = hook
  }

  private func admission(for registration: DeliveryRegistration) -> CacheAdmission {
    CacheAdmission(
      manifest: registration.manifest, installDirectory: registration.installDirectory,
      metadataDirectory: registration.metadataDirectory)
  }

  private var registrationsByIdentity: [ModelIdentity: DeliveryRegistration] = [:]

  /// The staging path authority. `nonisolated` and `static` deliberately: it
  /// is a pure function of the registration and touches no actor state, which
  /// is what lets a SYNCHRONOUS caller off the actor derive the same path
  /// (#2109 — the EG-1 install-state mapper cannot await).
  ///
  /// Identity → URL is total. The reverse is NOT: `cacheKey` flattens name and
  /// revision without an injective boundary, so a URL cannot be parsed back
  /// into a `ModelIdentity`. Anything needing to know which identity owns a
  /// directory must map forward from a known identity and compare, never parse.
  nonisolated package static func stagingDirectoryURL(for registration: DeliveryRegistration) -> URL
  {
    registration.metadataDirectory
      .appendingPathComponent("staging", isDirectory: true)
      .appendingPathComponent(registration.manifest.identity.cacheKey, isDirectory: true)
  }

  private func stagingDirectory(for registration: DeliveryRegistration) -> URL {
    // No longer caches the registration: that write moved to `startAttempt`,
    // where it cannot be outrun by a cancel. Deriving a path is not a lifetime
    // concern and should never have owned one.
    Self.stagingDirectoryURL(for: registration)
  }

  private func hasStagedPartials(identity: ModelIdentity) -> Bool {
    guard let registration = registrationsByIdentity[identity] else { return false }
    return hasStagedPartials(registration)
  }

  private func phaseAtCancel(identity: ModelIdentity) -> String {
    // A cancel during REPAIR is `downloading` (repair IS a download, D6
    // state 5 / D3 r2 finding 4); verify-phase cancels report verifying.
    if case .verifying = entries[identity]?.state { return "verifying" }
    return "downloading"
  }

  /// Production disk probe — same key EG-1 ships (`EGOneModelStore`), but
  /// walked to the NEAREST EXISTING ancestor: on a fresh install the install
  /// dir does not exist yet, and a nil probe treated as "unknown" would
  /// bypass the insufficient-disk preflight entirely (code-diff r1 P2).
  public static let volumeAvailableBytes: @Sendable (URL) -> Int64? = { url in
    var probe = url.standardizedFileURL
    let fm = FileManager.default
    while !fm.fileExists(atPath: probe.path) {
      let parent = probe.deletingLastPathComponent()
      guard parent.path != probe.path else { break }
      probe = parent
    }
    let values = try? probe.resourceValues(
      forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
  }

  // MARK: - Telemetry buckets (EG-1's shipped dials)

  static func durationBucket(since start: ContinuousClock.Instant) -> String {
    let seconds = Double((ContinuousClock.now - start).components.seconds)
    switch seconds {
    case ..<60: return "under_1m"
    case ..<300: return "1m_5m"
    case ..<1200: return "5m_20m"
    default: return "over_20m"
    }
  }

  /// #5266 (plan §3.5): the completion's speed fields from the attempt's
  /// transfer summary, as reduced by the fetch task. Unknown stays nil.
  static func attemptSpeed(
    _ transfer: ManifestFetchTask.TransferSummary, parallelFiles: Int, resumed: Bool
  ) -> AttemptSpeed {
    AttemptSpeed(
      throughputBucket: transfer.bytesPerSecond.map(throughputBucket),
      httpProtocol: transfer.httpProtocol,
      connectMsBucket: transfer.connectMilliseconds.map(timingBucket),
      ttfbMsBucket: transfer.firstByteMilliseconds.map(timingBucket),
      edgeColo: transfer.edgeColo, parallelFiles: parallelFiles, resumed: resumed)
  }

  /// MiB per second, lower bound inclusive.
  static func throughputBucket(_ bytesPerSecond: Double) -> String {
    switch bytesPerSecond / Double(1 << 20) {
    case ..<1: return "under_1mbs"
    case ..<5: return "1_5mbs"
    case ..<20: return "5_20mbs"
    case ..<50: return "20_50mbs"
    default: return "over_50mbs"
    }
  }

  /// Milliseconds, lower bound inclusive.
  static func timingBucket(_ milliseconds: Double) -> String {
    switch milliseconds {
    case ..<50: return "under_50"
    case ..<150: return "50_150"
    case ..<400: return "150_400"
    default: return "over_400"
    }
  }

  static func bytesBucket(_ bytes: Int64) -> String {
    switch bytes {
    case ..<(50 << 20): return "under_50mb"
    case ..<(200 << 20): return "50mb_200mb"
    case ..<(600 << 20): return "200mb_600mb"
    default: return "over_600mb"
    }
  }
}
