import CryptoKit
import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation

/// Owns one concern: **one EG-1 size's installed bytes are superseded and a replacement is owed.**
/// Every size (#4473) has its own coordinator, keyed by its own `ModelIdentity`.
///
/// That obligation has exactly two sources, and one response path serves both (#2096 §3b):
///
/// 1. **An unsupported, app-owned monolith** — the original `eg-1-v1.gguf`. Detected by a pinned
///    size+digest, marked owed, then unlinked. This source, and only this source, deletes bytes.
///    Full size only: Mini and Micro were never shipped that way, so their coordinators are
///    built without a `TrustedArtifact` and never read, write or delete anything of it.
/// 2. **A superseded revision** — a prior revision of the SAME model was admitted, its bytes are
///    still on disk, and the manifest this app ships names a different revision. Deletes nothing;
///    the shared promotion path orphan-cleans the old shards once the new set is admitted.
///
/// The response is identical either way: owe, fetch through the adapter, then admit or decline.
/// The delete-first step stays gated behind the digest-pinned `TrustedArtifact` and is unreachable
/// from the revision trigger.
///
/// It still does not understand current shards, download them, verify them, or admit them. Those
/// responsibilities stay in EGOneDeliveryAdapter and ModelDeliveryController.
@MainActor
public final class EGOneUpgradeCoordinator {
  /// Which user action produced a decline. Cancel and Remove reach one hook but do NOT mean the
  /// same thing, and #2066's lesson is not to attach meaning to a state with several producers
  /// without distinguishing them. Remove is a statement about the MODEL; Cancel is a statement
  /// about THIS DOWNLOAD, and the settings row can start a download we did not.
  /// Internal on purpose. Both producers (`EGOneDeliveryAdapter.cancel` and `.remove`) and the
  /// hook that carries this live in this module, so widening it to `public` would enlarge the
  /// shipped surface for no consumer.
  enum DeclineSource: Sendable, Equatable {
    case cancel
    case remove
  }

  public struct TrustedArtifact: Sendable, Equatable {
    public let name: String
    public let sizeBytes: Int64
    public let sha256: String

    public init(name: String, sizeBytes: Int64, sha256: String) {
      self.name = name
      self.sizeBytes = sizeBytes
      self.sha256 = sha256
    }
  }

  public enum FailureReason: String, Sendable, Equatable {
    case markerWrite = "marker_write"
    case delete
    case unreadable
    case containment
  }

  /// Where an ELIGIBLE upgrade actually went. Emitted for every eligible install, including the
  /// ones that go nowhere, because the denominator is the point: an upgrade that never begins is
  /// the exact failure this whole path exists to prevent, and counting only started attempts
  /// would grade the successes and hide it.
  public enum UpgradeRouting: String, Sendable, Equatable {
    case started
    case declined
    case disabled
    case deferredOnboarding = "deferred_onboarding"
  }

  public enum Event: Sendable, Equatable {
    case legacyDetected
    case legacyRetired
    case legacyRetirementFailed(reason: FailureReason)
    case replacementCompleted
    case replacementDeclined
    case upgradeEligible(
      routing: UpgradeRouting, targetRevision: String,
      deliveryEnabled: Bool, onboardingComplete: Bool)
    case upgradeDeclined(targetRevision: String)
  }

  public static let shippedLegacyArtifact = TrustedArtifact(
    name: "eg-1-v1.gguf",
    sizeBytes: 2_889_511_680,
    sha256: "3343fc1a30a3e82df7499a4775ef73dd6e28dea1cc39bb58197ec0b66ec874f6"
  )

  public var onEvent: (@MainActor @Sendable (Event) -> Void)?

  /// EG-1's local vocabulary is now the shared one (#1386 PR-2a). The mechanism moved to
  /// `LegacyRetirement`; this policy did not. Kept as an alias so this file's call sites and
  /// its 29 tests read exactly as before.
  private typealias Fingerprint = LegacyRetirement.SetVerdict

  private let appSupportDirectory: URL
  private let defaults: UserDefaults
  /// The shipped monolith this size replaces; nil for a size that never had one (#4473). The
  /// monolith's owed marker is one file for the whole app, so only its owner may touch it.
  private let trustedArtifact: TrustedArtifact?

  /// The identity and install location of the manifest THIS app ships. Needed to recognise a
  /// marker belonging to a different revision of the same model, and to check whether that
  /// revision's files survive. Injected from the composition root, which already holds the
  /// registration, rather than widening the adapter's surface to expose it.
  private let identity: ModelIdentity
  private let installDirectory: URL

  /// True only while THIS coordinator is driving a fetch it started itself. It distinguishes an
  /// automatic upgrade from a download the user began in settings — the two reach the same
  /// adapter hooks and must not mean the same thing on cancel.
  ///
  /// How the controller reports its start-vs-join decision back to this type.
  /// `@MainActor` because the coordinator is, and the adapter hops it here.
  package typealias FetchDecisionHandler =
    @MainActor @Sendable (ModelDeliveryController.FetchDecision) -> Void

  /// Fired when an ensure is about to enter the controller — after preparation,
  /// before any join can happen. See `runLaunch` for why the two are separate.
  package typealias WillRequestFetchHandler = @MainActor @Sendable () -> Void

  /// What each in-flight automatic ensure turned out to BE, keyed per attempt.
  ///
  /// **A dictionary rather than a count, because the count could not express the
  /// question (#2110).** A count answers "is one of ours running", and a Cancel
  /// needs "is the download being cancelled ONE OF OURS". Those differ exactly
  /// when the controller single-flights: our ensure JOINS a download the user
  /// started, the count goes up, and their Cancel is recorded as us declining an
  /// automatic upgrade we never started.
  ///
  /// Keyed per attempt for the reason the count was keyed at all: `runLaunch()`
  /// is `public`, so concurrent calls are possible and a shared slot would let
  /// one attempt's decision overwrite another's.
  ///
  /// **Correcting the reason the old comment gave**, because it was wrong and a
  /// wrong reason at the code stops the next reader checking: it said the count
  /// existed because `runLaunch` is re-entered when onboarding completes, so two
  /// automatic attempts can overlap. They cannot, by that route.
  /// `onboardingDidComplete()` guards on `deferredForOnboarding`, which is set
  /// only when `runLaunch` returned at the onboarding gate — BEFORE fetching. The
  /// real reason is the `public` entry point above.
  private var automaticFetchDecisions: [UUID: AutomaticFetchDecision] = [:]

  /// Three states, and the third is the point.
  ///
  /// The controller reports start-vs-join on its own actor and the answer reaches
  /// this @MainActor type through a hop that is NOT bounded — during launch the
  /// main actor is running bootstrap composition, settings observation, runtime
  /// activation and UI. A Cancel already queued can arrive while the answer is
  /// still in flight.
  ///
  /// `.pending` refuses the Cancel rather than guessing. Both guesses are wrong:
  /// assuming ours writes a decline the user never made and suppresses future
  /// upgrades; assuming theirs drops a real decline and re-fetches up to 2.9 GB
  /// on the next launch, contradicting the Cancel just pressed. Refusing is the
  /// same fail-closed direction C14 already takes when a decline cannot be
  /// persisted.
  private enum AutomaticFetchDecision {
    /// Registered, but the ensure has NOT reached the controller yet — it is
    /// still in retirement preparation, which can hash a 2.9 GB monolith.
    ///
    /// **Present but not attributable, and the two are different questions.**
    /// Presence is what stops `prepareForEnsure()` clearing a decline another
    /// attempt recorded durably while this one was suspended in preparation
    /// (#2110 cloud review, round 3). Attribution is what a Cancel asks, and the
    /// honest answer here is "not ours": nothing has been joined or started yet,
    /// so the user's own cancel must go through.
    ///
    /// Round 2 of this change collapsed the two by leaving the attempt absent
    /// during preparation. That fixed attribution and broke presence.
    case preparing
    /// Inside the controller; the start-vs-join answer has not reached the main
    /// actor yet.
    case pending
    /// This automatic attempt STARTED the shared fetch. A Cancel is ours.
    case started
    /// It joined a download someone else started. A Cancel is not ours.
    case joined
  }

  /// Whether any automatic ensure is running, in ANY of the three states.
  ///
  /// Deliberately separate from the decision itself: `prepareForEnsure()` must not
  /// clear a decline merely because attribution has not arrived yet.
  private var automaticEnsureInProgress: Bool { !automaticFetchDecisions.isEmpty }

  /// Whether first-run setup has finished. EG-1 polish is a LIMB; during onboarding the HEART's
  /// model (Parakeet or Whisper) is downloading, and dictation does not work at all until it
  /// lands. A limb must never compete with it for bandwidth or disk.
  private let isOnboardingComplete: @MainActor @Sendable () -> Bool

  /// Set when a launch was turned away by onboarding, and the only thing `onboardingDidComplete`
  /// acts on. Without it that entry point would be a second, unconditional launch trigger.
  private var deferredForOnboarding = false

  private let ensureCurrentModel:
    @MainActor @Sendable (@escaping WillRequestFetchHandler, @escaping FetchDecisionHandler)
      async -> ModelDeliveryController.DeliveryOutcome
  private let currentModelIsAdmitted: @MainActor @Sendable () async -> Bool

  /// nil in production: `LegacyRetirement` then hashes the descriptor it verified, so the
  /// digest and the identity provably describe one inode. Tests inject a closure.
  private let hashFile: (@Sendable (URL) async throws -> String)?
  private let writeMarker: @MainActor @Sendable (URL) -> Bool
  private let removeItem: @MainActor @Sendable (URL) throws -> Void

  /// This size's automatic download failed at the network and is still owed, so asking again
  /// later can finish it. Cleared by a new attempt, by the files arriving through any door, and by
  /// the user's Cancel or Remove.
  public private(set) var awaitsRetry = false

  private var preparationTask: Task<Bool, Never>?
  private var containmentRefused = false

  public convenience init(
    adapter: EGOneDeliveryAdapter,
    appSupportDirectory: URL,
    identity: ModelIdentity,
    installDirectory: URL,
    isOnboardingComplete: @escaping @MainActor @Sendable () -> Bool,
    defaults: UserDefaults? = nil,
    trustedArtifact: TrustedArtifact?
  ) {
    self.init(
      appSupportDirectory: appSupportDirectory,
      identity: identity,
      installDirectory: installDirectory,
      defaults: defaults
        ?? SettingsDefaults.store,
      trustedArtifact: trustedArtifact,
      isOnboardingComplete: isOnboardingComplete,
      ensureCurrentModel: { [weak adapter] onWillRequestFetch, onFetchDecision in
        guard let adapter else {
          return .failed(DeliveryFailure(reason: .unknown, detail: "adapter_released"))
        }
        return await adapter.ensureAvailable(
          onWillRequestFetch: onWillRequestFetch, onFetchDecision: onFetchDecision)
      },
      currentModelIsAdmitted: { [weak adapter] in
        guard let adapter else { return false }
        return await adapter.isAdmitted()
      }
    )

    // The adapter retains these closures, and therefore this coordinator.
    // The coordinator's adapter closures above are weak: no cycle.
    adapter.installLegacyUpgradeHooks(
      beforeEnsure: { [self] in await prepareForEnsure() },
      beforeDecline: { [self] source in recordUserDecline(source: source) },
      onAdmitted: { [self] in handleAdmission() }
    )
  }

  /// Internal test seam. It changes no production abstraction.
  init(
    appSupportDirectory: URL,
    identity: ModelIdentity,
    installDirectory: URL,
    defaults: UserDefaults,
    trustedArtifact: TrustedArtifact?,
    isOnboardingComplete: @escaping @MainActor @Sendable () -> Bool = { true },
    ensureCurrentModel:
      @escaping @MainActor @Sendable (
        @escaping WillRequestFetchHandler, @escaping FetchDecisionHandler
      ) async -> ModelDeliveryController.DeliveryOutcome,
    currentModelIsAdmitted: @escaping @MainActor @Sendable () async -> Bool,
    hashFile: (@Sendable (URL) async throws -> String)? = nil,
    writeMarker: (@MainActor @Sendable (URL) -> Bool)? = nil,
    removeItem: (@MainActor @Sendable (URL) throws -> Void)? = nil
  ) {
    self.appSupportDirectory = appSupportDirectory
    self.identity = identity
    self.installDirectory = installDirectory
    self.isOnboardingComplete = isOnboardingComplete
    self.defaults = defaults
    self.trustedArtifact = trustedArtifact
    self.ensureCurrentModel = ensureCurrentModel
    self.currentModelIsAdmitted = currentModelIsAdmitted
    self.hashFile = hashFile
    self.writeMarker = writeMarker ?? Self.atomicWriteMarker
    self.removeItem = removeItem ?? { try FileManager.default.removeItem(at: $0) }
  }

  private var oldStoreDirectory: URL {
    appSupportDirectory.appendingPathComponent(
      "EnviousWispr/PolishModels", isDirectory: true)
  }

  private func legacyURL(_ artifact: TrustedArtifact) -> URL {
    oldStoreDirectory.appendingPathComponent(artifact.name)
  }

  private var metadataDirectory: URL {
    appSupportDirectory.appendingPathComponent(
      "EnviousWispr/ModelDelivery", isDirectory: true)
  }

  private var owedMarkerURL: URL {
    metadataDirectory.appendingPathComponent("eg1-v1-replacement-owed")
  }

  private var isReplacementOwed: Bool {
    trustedArtifact != nil && FileManager.default.fileExists(atPath: owedMarkerURL.path)
  }

  /// Revision-scoped, so declining THIS model never suppresses the NEXT one. Keyed by
  /// `cacheKey`, which is documented filesystem-safe and already carries family, name,
  /// revision and variant.
  private var revisionDeclineMarkerURL: URL {
    metadataDirectory.appendingPathComponent("eg1-revision-decline-\(identity.cacheKey)")
  }

  private var isRevisionDeclined: Bool {
    FileManager.default.fileExists(atPath: revisionDeclineMarkerURL.path)
  }

  /// D2 + D2b + D3 of plan §3.2. **D1 (the current manifest is not admitted) is deliberately NOT
  /// here** — `runLaunch` already computes it asynchronously, and keeping this property
  /// synchronous is what lets the decline path consult it.
  ///
  /// D2 is "a prior revision was admitted", never "the install directory has files in it".
  /// `remove()` deletes only the roots the CURRENT manifest claims
  /// (`ModelDeliveryController.remove`), so a previous revision's shards outlive it — testing
  /// for files would resurrect a model the user deliberately deleted.
  /// D2 + D2b ALONE — a prior revision was admitted and its bytes survive. Deliberately separate
  /// from the decline check so eligibility can be classified BEFORE any gate: a declined or
  /// disabled install is still an install that could have upgraded, and it belongs in the
  /// denominator.
  private var hasSupersededInstall: Bool {
    PriorRevisionAdmission.supersededInstallSurvives(
      identity: identity,
      metadataDirectory: metadataDirectory,
      installDirectory: installDirectory)
  }

  /// Which gate an eligible upgrade will actually meet, evaluated in the order the gates are
  /// taken so the reported reason is the OUTERMOST one that stops it. `.started` is a statement
  /// about routing, not about success: the fetch can still fail, and that failure is reported by
  /// the shared `model_delivery.*` funnel rather than duplicated here.
  /// Evaluated in the order `runLaunch` ACTUALLY takes the gates — disabled, then onboarding,
  /// then decline — so the reported reason is the one that really stopped this install. An
  /// earlier draft checked decline before onboarding and would have reported `.declined` for an
  /// install that was in fact waiting on first-run setup.
  ///
  /// Both facts are passed in rather than re-read, so the routing cannot disagree with the gates
  /// the same launch then takes.
  private func currentRouting(
    deliveryEnabled: Bool, onboardingComplete: Bool
  ) -> UpgradeRouting {
    if !deliveryEnabled { return .disabled }
    if !onboardingComplete { return .deferredOnboarding }
    if isRevisionDeclined { return .declined }
    return .started
  }

  private var isRevisionUpgradeOwed: Bool {
    guard !isRevisionDeclined else { return false }
    return PriorRevisionAdmission.supersededInstallSurvives(
      identity: identity,
      metadataDirectory: metadataDirectory,
      installDirectory: installDirectory)
  }

  @discardableResult
  private func writeRevisionDecline() -> Bool {
    guard !isRevisionDeclined else { return true }
    return writeMarker(revisionDeclineMarkerURL)
  }

  private func clearRevisionDecline() {
    guard isRevisionDeclined else { return }
    try? removeItem(revisionDeclineMarkerURL)
  }

  // C1 - One real switch for adapter and coordinator. #2649: read through THIS
  // coordinator's own identity, so the pair still share one switch and it is
  // still the right one now that a second family exists.
  private var isEnabled: Bool {
    EGOneDeliveryAdapter.isDeliveryEnabled(defaults: defaults, family: identity.family)
  }

  // C2 - Prepare before the admitted return so an exact reintroduced monolith
  // is still retired.
  /// Returns whether the files of the revision this app ships are in.
  @discardableResult
  public func runLaunch() async -> Bool {
    // C16 - Classify ELIGIBILITY before every gate, and emit it before taking any of them.
    //
    // This is the denominator, and it must count the installs that go nowhere. #1386's ship
    // criterion counted from `attempt_started`, which grades only the upgrades that began — but an
    // upgrade that never begins is the exact failure this path exists to prevent, so that shape
    // would have reported success while hiding it. Reading admission while the kill switch is off
    // is a read, never a mutation, and matches what `adoptIfPresent` already does when disabled.
    //
    // A retry is the same owed upgrade, already counted when it first failed.
    let isRetry = awaitsRetry
    awaitsRetry = false
    let admitted = await currentModelIsAdmitted()
    let deliveryEnabled = isEnabled
    let onboardingComplete = isOnboardingComplete()
    if !isRetry, !admitted, hasSupersededInstall {
      emit(
        .upgradeEligible(
          routing: currentRouting(
            deliveryEnabled: deliveryEnabled, onboardingComplete: onboardingComplete),
          targetRevision: identity.revision,
          deliveryEnabled: deliveryEnabled,
          onboardingComplete: onboardingComplete))
    }

    guard deliveryEnabled else { return admitted }

    // C15 - Defer the WHOLE launch while first-run setup is unfinished, before preparation and
    // before any obligation is classified. Preparation can hash a 2.9 GB monolith, so gating only
    // the fetch would still put a limb in the heart's way. Nothing is lost by waiting: this is
    // re-entered the moment onboarding completes, in the same session.
    guard onboardingComplete else {
      deferredForOnboarding = true
      return admitted
    }

    // C11 - Classify the REVISION obligation BEFORE preparation runs.
    //
    // Preparation can latch `containmentRefused` on a legacy-store topology that a revision
    // upgrade neither reads nor deletes. Deciding afterwards would let that refusal suppress
    // every future model upgrade permanently and silently, on a machine layout the user cannot
    // know is the cause. Fail-closed is correct for deleting bytes; it is not correct for
    // declining to fetch them.
    //
    // The attempt that failed may have deleted every older file, so a retry does not look for one.
    let revisionUpgradeOwed =
      !admitted && (isRevisionUpgradeOwed || (isRetry && !isRevisionDeclined))

    // C3 - Preparation still runs on EVERY enabled launch, unconditionally. It is not merely a
    // check: it is where an unmarked monolith is discovered, fingerprinted, marked owed, and
    // unlinked. Gating it on a known obligation would mean a first-encounter monolith is never
    // retired at all.
    let prepared = await prepareForDownload()

    if admitted {
      handleAdmission()
      return true
    }

    // The LEGACY obligation keeps both of its original guards: preparation must have succeeded
    // and containment must not have been refused. Only its scope narrowed.
    let legacyOwed = prepared && !containmentRefused && isReplacementOwed

    guard legacyOwed || revisionUpgradeOwed else { return false }

    // C7 - The existing adapter/controller is the only download door.
    //
    // Marked in-flight across the fetch so a Cancel arriving through the adapter's shared
    // decline hook is attributable to US rather than to the settings row.
    // Registered as `.pending` when the call ENTERS the controller, never before
    // (#2110 cloud review). The adapter first awaits retirement preparation,
    // which can hash a 2.9 GB monolith; registering ahead of that would refuse a
    // user's cancel of their OWN unrelated download for the whole hash, on the
    // strength of a join that had not happened and could not yet have happened.
    //
    // Before the signal arrives this attempt is simply absent, which reads as
    // "not ours" — correct, because it is not: nothing has been joined or
    // started. `.pending` covers only the genuine unknown, between entering the
    // controller and its answer landing here.
    let attemptID = UUID()
    // Registered as `.preparing` from HERE, so presence is true across the whole
    // ensure — including retirement preparation — and `prepareForEnsure()` will
    // not clear a decline recorded meanwhile. Attribution starts later, at the
    // controller boundary, because only then can anything have been joined.
    automaticFetchDecisions[attemptID] = .preparing
    let outcome = await ensureCurrentModel(
      { [weak self] in self?.automaticFetchDecisions[attemptID] = .pending },
      { [weak self] decision in
        guard let self, self.automaticFetchDecisions[attemptID] != nil else { return }
        switch decision {
        case .started: self.automaticFetchDecisions[attemptID] = .started
        case .joined: self.automaticFetchDecisions[attemptID] = .joined
        }
      })
    automaticFetchDecisions.removeValue(forKey: attemptID)

    switch outcome {
    case .admitted:
      handleAdmission()
      return true
    case .failed(let failure):
      awaitsRetry = Self.waitingCanCure(failure.reason)
      return false
    case .cancelled:
      return false
    }
  }

  /// The server or the way to it failed: no verified byte is lost, and it can work later. The rest
  /// needs the user (disk, permission) or would download the same bytes again (verification).
  private static func waitingCanCure(_ reason: DeliveryFailureClass) -> Bool {
    switch reason {
    case .sourceUnreachable, .sourceTimeout, .source5xx, .source4xx: true
    case .integrityMismatch, .insufficientDisk, .permissionDenied, .cacheRepairFailed, .cancelled,
      .unknown:
      false
    }
  }

  /// Re-entry when first-run setup finishes, WITHOUT waiting for a relaunch.
  ///
  /// `runLaunch()` runs once at bootstrap, so a deferral with no re-arm would not mean "later" —
  /// it would mean "never, until the app is restarted", and the user would sit on a superseded
  /// model with nothing to tell them why. Guarded on `deferredForOnboarding` so this is a
  /// RESUMPTION of a turned-away launch rather than a second unconditional trigger: an app whose
  /// onboarding was already complete at launch does nothing here.
  /// Returns whether a deferred launch was actually resumed. The caller needs that answer: the
  /// bootstrap launch path is `runLaunch()` FOLLOWED BY `activateAfterAutomaticReplacementIfNeeded()`,
  /// and a resumption that ran only the first half would admit the model and never boot the server,
  /// leaving polish silently unavailable until some other activation path happened to run.
  @discardableResult
  public func onboardingDidComplete() async -> Bool {
    guard deferredForOnboarding else { return false }
    deferredForOnboarding = false
    await runLaunch()
    return true
  }

  /// The adapter's `beforeEnsure` door, and the ONLY caller that may clear a decline.
  ///
  /// Reached by both an automatic upgrade and a user pressing Download / Try Again. Only the
  /// second clears: pressing Download is the clearest possible statement of intent, while our
  /// own fetch must not erase the record of a refusal it is about to act against. `runLaunch`
  /// calls `prepareForDownload()` directly rather than coming through here, so a launch can
  /// never clear a decline on its way past.
  ///
  /// This lives on the coordinator rather than inside the composition root's closure so it is
  /// reachable from the test seam; logic that only exists in a wiring closure cannot be tested.
  func prepareForEnsure() async -> Bool {
    if !automaticEnsureInProgress { clearRevisionDecline() }
    return await prepareForDownload()
  }

  // C3 - Launch and a simultaneous Download click share one fingerprint/delete.
  func prepareForDownload() async -> Bool {
    guard isEnabled else { return false }

    if let preparationTask {
      return await preparationTask.value
    }

    let task = Task { @MainActor [self] in
      await prepareOnce()
    }
    preparationTask = task
    let result = await task.value
    preparationTask = nil
    return result
  }

  private func prepareOnce() async -> Bool {
    guard isEnabled else { return false }

    containmentRefused = false

    // No monolith ever existed for this size: nothing to retire before its download.
    guard let artifact = trustedArtifact else { return true }

    // C4 - Compare resolved candidate to a tree built from the resolved root.
    let resolvedRoot =
      appSupportDirectory.resolvingSymlinksInPath().standardizedFileURL
    let canonicalTree = resolvedRoot.appendingPathComponent(
      "EnviousWispr", isDirectory: true
    ).standardizedFileURL
    let resolvedOldStore =
      oldStoreDirectory.resolvingSymlinksInPath().standardizedFileURL
    guard resolvedOldStore.path.hasPrefix(canonicalTree.path + "/") else {
      containmentRefused = true
      emit(.legacyRetirementFailed(reason: .containment))
      return true
    }

    sweepExactRetiredSidecars(of: artifact)

    if isReplacementOwed {
      return await retireMarkerBacked(artifact)
    }

    // C4 - Exact path + regular file + size + digest.
    switch await fingerprint(artifact) {
    case .absent, .mismatch:
      return true

    case .unreadable:
      emit(.legacyRetirementFailed(reason: .unreadable))
      return true

    case .match:
      emit(.legacyDetected)

      // C5 - Marker is the linearization point and precedes unlink.
      guard writeMarker(owedMarkerURL) else {
        emit(.legacyRetirementFailed(reason: .markerWrite))
        return false
      }

      do {
        // No suspension occurs between successful marker persistence and unlink.
        try removeItem(legacyURL(artifact))
      } catch {
        // C6 - Keep the marker and block the replacement.
        emit(.legacyRetirementFailed(reason: .delete))
        return false
      }

      emit(.legacyRetired)
      cleanRetiredStoreMetadataAfterProvenOwnership(of: artifact)
      return true
    }
  }

  private func retireMarkerBacked(_ artifact: TrustedArtifact) async -> Bool {
    switch await fingerprint(artifact) {
    case .absent:
      cleanRetiredStoreMetadataAfterProvenOwnership(of: artifact)
      return true

    case .match:
      emit(.legacyDetected)
      do {
        try removeItem(legacyURL(artifact))
      } catch {
        emit(.legacyRetirementFailed(reason: .delete))
        return false
      }
      emit(.legacyRetired)
      cleanRetiredStoreMetadataAfterProvenOwnership(of: artifact)
      return true

    case .mismatch:
      // The marker proves a replacement is owed, but no longer proves these
      // changed bytes are ours. Preserve them and continue the replacement.
      return true

    case .unreadable:
      // It may still be the trusted artifact. Refuse to delete or duplicate it
      // until it can be classified.
      emit(.legacyRetirementFailed(reason: .unreadable))
      return false
    }
  }

  /// Delegates to the shared mechanism (#1386 PR-2a). EG-1's artifact is a single flat file,
  /// so it passes a one-element set and reads the roll-up.
  ///
  /// A thrown error here is a cancellation and nothing else: `LegacyRetirement.fingerprint`
  /// classifies every other failure into a verdict and rethrows only `CancellationError`.
  /// EG-1 exposes no cancellation path for its preparation task today, so this branch is
  /// unreachable from EG-1 — but it must stay honest rather than fold a cancel into
  /// `.unreadable`, which would write a permanent decline for a user who asked us to stop.
  private func fingerprint(_ artifact: TrustedArtifact) async -> Fingerprint {
    let file = LegacyRetirement.TrustedFile(
      relativePath: artifact.name,
      sizeBytes: artifact.sizeBytes,
      sha256: artifact.sha256)
    do {
      let verdicts = try await LegacyRetirement.fingerprint(
        root: oldStoreDirectory, files: [file], hashFile: hashFile)
      return LegacyRetirement.rollUp(verdicts)
    } catch {
      return .unreadable
    }
  }

  private func sweepExactRetiredSidecars(of artifact: TrustedArtifact) {
    for name in [
      "\(artifact.name).partial",
      "\(artifact.name).resume.json",
    ] {
      let url = oldStoreDirectory.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: url.path) {
        try? removeItem(url)
      }
    }
    removeOldStoreIfEmpty()
  }

  private func cleanRetiredStoreMetadataAfterProvenOwnership(of artifact: TrustedArtifact) {
    for name in [
      "installed-manifest.json",
      "\(artifact.name).partial",
      "\(artifact.name).resume.json",
    ] {
      let url = oldStoreDirectory.appendingPathComponent(name)
      if FileManager.default.fileExists(atPath: url.path) {
        try? removeItem(url)
      }
    }
    removeOldStoreIfEmpty()
  }

  private func removeOldStoreIfEmpty() {
    guard
      let entries = try? FileManager.default.contentsOfDirectory(
        at: oldStoreDirectory,
        includingPropertiesForKeys: nil
      ),
      entries.isEmpty
    else {
      return
    }
    try? removeItem(oldStoreDirectory)
  }

  // C8 - Admission clears the marker only while model delivery is enabled and
  // preparation did not refuse the old-store topology.
  private func handleAdmission() {
    awaitsRetry = false
    guard isEnabled else { return }

    // C12 - A successful admission settles the REVISION decline regardless of legacy
    // containment. Containment describes the old PolishModels store, which this obligation
    // never touched; leaving a decline behind after the model demonstrably installed would
    // suppress the NEXT revision for no reason the user could discover.
    clearRevisionDecline()

    guard !containmentRefused else { return }
    let wasOwed = isReplacementOwed
    guard clearOwedMarker() else { return }
    if wasOwed {
      emit(.replacementCompleted)
    }
  }

  // C9 - Explicit Cancel/Remove records decline even while delivery is off.
  //
  // C13 - The two producers are separated rather than inferred. **Remove** is a statement about
  // the MODEL and always declines while an upgrade is owed — without it, `remove()` leaves the
  // previous revision's marker and shards untouched, so the next launch would re-fetch 2.9 GB of
  // the very thing the user just deleted. **Cancel** is a statement about THIS DOWNLOAD, so it
  // declines only when the download was ours; the settings row's own Cancel must not poison the
  // automatic path.
  // C14 - A decline that could not be PERSISTED must block the action, exactly as the legacy
  // marker write does. Ignoring a failed write would let Cancel/Remove succeed while the refusal
  // existed only in memory, and the next launch would automatically re-fetch the model the user
  // just declined — the failure being silent is precisely what makes it worth failing closed.
  // Written before the owed marker is cleared, so a failure leaves BOTH markers in their
  // pre-decline state rather than a half-applied one.
  // C16 (#2110) - A Cancel declines the REVISION only when one of OUR automatic
  // attempts started the download being cancelled. The controller single-flights,
  // so an automatic ensure can JOIN a download the user started themselves; before
  // this, that user's Cancel wrote a revision decline and suppressed the next
  // automatic upgrade they had never refused.
  //
  // `.remove` is unaffected and deliberately still reads `isRevisionUpgradeOwed`:
  // it is a refusal of the MODEL, from durable admission state, not a statement
  // about whichever task happens to be running.
  func recordUserDecline(source: DeclineSource) -> Bool {
    let declinesRevision: Bool
    switch source {
    case .remove:
      declinesRevision = isRevisionUpgradeOwed
    case .cancel:
      if automaticFetchDecisions.values.contains(.started) {
        declinesRevision = true
      } else if automaticFetchDecisions.values.contains(.pending) {
        // NOTE `.preparing` deliberately does NOT reach here: it is present for
        // the presence question and not attributable for this one.
        // Fail closed. The start-vs-join answer has not landed, and both guesses
        // are wrong in a way the user would notice. Returning false blocks the
        // action, exactly as a failed decline WRITE does (C14) — the caller sees
        // "could not record your decision", not a silent mis-attribution.
        return false
      } else {
        declinesRevision = false
      }
    }
    guard !declinesRevision || writeRevisionDecline() else { return false }
    awaitsRetry = false
    // Emitted only after the decline is DURABLE. An event for a refusal that failed to persist
    // would report an outcome the next launch is about to contradict.
    if declinesRevision { emit(.upgradeDeclined(targetRevision: identity.revision)) }

    let wasOwed = isReplacementOwed
    guard clearOwedMarker() else { return false }
    if wasOwed {
      emit(.replacementDeclined)
    }
    return true
  }

  @discardableResult
  private func clearOwedMarker() -> Bool {
    guard isReplacementOwed else { return true }
    do {
      try removeItem(owedMarkerURL)
      return true
    } catch {
      return false
    }
  }

  // C10 - Typed, bounded, content-free events.
  private func emit(_ event: Event) {
    onEvent?(event)
  }

  private static func atomicWriteMarker(_ url: URL) -> Bool {
    LegacyRetirement.writeMarkerAtomically(url)
  }

}
