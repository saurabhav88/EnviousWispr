import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import EnviousWisprServices
@preconcurrency import FluidAudio
import Foundation
import os

/// App-owned home for the model-delivery layer (#1348 Phase 2): owns the
/// single `ModelDeliveryController`, the Parakeet registration built from the
/// bundled signed-app manifest (the trust root), the telemetry bridge onto
/// `model_delivery.*`, and the observable UI mirror the settings row renders
/// (one state stream, two renderers — D6). A narrow home in the #763
/// direction; the composition root holds it as one `let`.
@Observable @MainActor
final class ModelDeliveryHome {
  let controller: ModelDeliveryController = {
    #if DEBUG
      // #3546 T4: a DEBUG-only Live UAT seam. It reports a fixed free-disk figure to
      // every delivery preflight, so the deferred-disk upgrade outcome is staged
      // without filling a real disk. It is logged when used; Release compiles it out.
      if let raw = ProcessInfo.processInfo.environment["EW_UAT_DELIVERY_AVAILABLE_BYTES"],
        let bytes = Int64(raw)
      {
        Task {
          await AppLogger.shared.log(
            "UAT seam: available disk forced to \(bytes) bytes",
            level: .info, category: "Delivery")
        }
        return ModelDeliveryController(availableDiskBytes: { _ in bytes })
      }
    #endif
    return ModelDeliveryController()
  }()
  /// Nil when the bundled manifest failed to load — a can't-happen-in-release
  /// condition (unit-tested against the bundled resource); the Parakeet path
  /// then runs legacy delivery, never crashes.
  private(set) var parakeetHandle: ParakeetDeliveryHandle?
  private var parakeetIdentity: ModelIdentity?
  private var parakeetRegistration: DeliveryRegistration?
  /// #3546: the retired v3 manifest's handle. It never fetches; it accepts an
  /// existing v3 install (fast path, validation, read-only donor migration) so
  /// v3 keeps serving until Ultra activates. Nil when the shipped (Ultra)
  /// manifest or the retired one is unavailable: a missing retired manifest
  /// means no v3 acceptance, never an invented one.
  private(set) var parakeetRetiredV3Handle: ParakeetDeliveryHandle?
  private var parakeetRetiredV3Registration: DeliveryRegistration?
  /// #3546: the Ultra target the upgrade coordinator is built with.
  private var parakeetUpgradeTarget: ParakeetUpgradeCoordinator.UpgradeTarget?
  /// #4578: the person's Parakeet install choice, beside the upgrade state on the same disk.
  private var parakeetInstallIntent: ParakeetInstallIntentStore?
  /// #3546/#4997: the Parakeet launch migration (v3 donor adoption, then the in-place
  /// revalidation of a stale Ultra marker). The installation read awaits it; tests also wait
  /// on it to observe what construction started without starting it themselves.
  private(set) var parakeetLaunchMigration: Task<Void, Never>?

  /// #4578: waits for the Parakeet launch migration (if one started), so an installation read
  /// sees the adopted or re-admitted copy rather than its absence.
  func awaitLaunchMigration() async {
    await parakeetLaunchMigration?.value
  }

  /// #3546: what Settings presents for Parakeet, mirrored from the upgrade
  /// coordinator (it owns every decision; this only re-reads on its signal).
  private(set) var parakeetPresentedModel: ParakeetModel?
  private(set) var parakeetBackgroundUpgrade: ParakeetUpgradeCoordinator.BackgroundUpgradeState =
    .idle
  private(set) var parakeetNeedsExplicitRetry = false
  /// v3 failed to load in this launch (E19): its name may still show, but the
  /// download row belongs to the serving Ultra.
  private(set) var parakeetV3Rejected = false
  /// Bumped on every coordinator presentation signal, so Settings re-reads
  /// "Model ready" when the policy changed but no mirrored value did.
  private(set) var parakeetPresentationRevision: UInt64 = 0

  var parakeetAutomaticLoadStopPoint: UInt64? {
    // The coordinator is not observable; its existing presentation revision invalidates this read.
    _ = parakeetPresentationRevision
    return parakeetUpgrade?.automaticLoadStopPoint
  }
  /// Before any selection: accepted v3 when the retired v3 is admitted on disk,
  /// otherwise the new Ultra default. Read once at construction.
  private(set) var parakeetFallbackModel: ParakeetModel = .ultra

  /// The verbatim model name Settings, the sidebar and Transcribe a File show.
  /// Without an upgrade target (the shipped manifest is unavailable) the
  /// no-handle route serves v3, so it is named. A name never implies the
  /// model is loaded.
  var parakeetModelLabel: String {
    guard parakeetUpgrade?.hasUpgradeTarget == true else { return ParakeetModel.v3.displayName }
    return (parakeetPresentedModel ?? parakeetFallbackModel).displayName
  }

  /// Whether the background upgrade, not the serving model, owns the Settings
  /// download row: a target exists and the presented (or fallback) model is an
  /// unrejected v3, so dictation works while Ultra downloads, pauses or waits.
  var parakeetRowIsBackgroundUpgrade: Bool {
    parakeetUpgrade?.hasUpgradeTarget == true
      && !parakeetV3Rejected
      && (parakeetPresentedModel ?? parakeetFallbackModel) == .v3
  }

  private func refreshParakeetPresentation() {
    guard let parakeetUpgrade else { return }
    parakeetPresentedModel = parakeetUpgrade.presentedModel
    parakeetBackgroundUpgrade = parakeetUpgrade.backgroundUpgrade
    parakeetNeedsExplicitRetry = parakeetUpgrade.needsExplicitRetry
    parakeetV3Rejected = parakeetUpgrade.v3RejectedForPresentation
    parakeetPresentationRevision &+= 1
  }
  /// The Parakeet observer setup (first-run baseline, state mirror, telemetry bridge). #4997:
  /// the launch migration awaits it, so an in-place re-admission is mirrored and reported.
  private(set) var parakeetObserverSetup: Task<Void, Never>?

  func firstRunForTesting(_ identity: ModelIdentity) -> Bool? {
    firstRunByIdentity[identity]
  }
  /// #3546: the Parakeet selection-policy owner, built here because this home
  /// owns the Parakeet registration and handle (plan §3b, the
  /// precedent of the retired WhisperKit legacy upgrade coordinator). Set once by
  /// `installParakeetUpgrade(parakeetSelection:isOnboardingComplete:)`.
  private(set) var parakeetUpgrade: ParakeetUpgradeCoordinator?

  /// #3546: builds the Parakeet upgrade coordinator around THIS home's Parakeet
  /// handle and the request provider the caller also gives `ASRManager`.
  /// Its usability changes reach the same companion observers v3 admission
  /// does.
  func installParakeetUpgrade(
    parakeetSelection: ParakeetSelectionProvider,
    isOnboardingComplete: @escaping @MainActor () -> Bool
  ) -> ParakeetUpgradeCoordinator {
    if let parakeetUpgrade { return parakeetUpgrade }
    // With the Ultra target, `delivery` is the retired v3 handle (acceptance
    // only, or nil). Without one (the shipped manifest failed to load), the
    // no-handle legacy route, unchanged: the retired manifest is never
    // substituted for the shipped one.
    let coordinator = ParakeetUpgradeCoordinator(
      parakeetSelection: parakeetSelection,
      delivery: parakeetUpgradeTarget == nil ? parakeetHandle : parakeetRetiredV3Handle,
      target: parakeetUpgradeTarget,
      installIntent: parakeetInstallIntent,
      isOnboardingComplete: isOnboardingComplete)
    coordinator.onUsabilityMayHaveChanged = { [weak self] in self?.notifyParakeetUsable() }
    coordinator.onPresentationChanged = { [weak self] in self?.refreshParakeetPresentation() }
    // #3546 §3.7 T2: only with the Ultra target is there an upgrade to report.
    if parakeetUpgradeTarget != nil, let parakeetIdentity {
      let telemetry = ParakeetUpgradeTelemetry(target: parakeetIdentity)
      coordinator.onOutcome = { telemetry.observe($0) }
    }
    parakeetUpgrade = coordinator
    refreshParakeetPresentation()
    // #2697: START THE v3 MIGRATION AT LAUNCH, not at the first dictation (see
    // `installRetiredV3`). #4578: through the coordinator, which skips it when the person
    // removed Parakeet, so a donor copy is never adopted back. The coordinator is built at
    // launch by the bootstrapper, so this is still launch, not the first take.
    // #4997: also with only the Ultra target, whose stale marker the migration revalidates.
    // The observers attach first, so the re-admission's state and event reach Settings and
    // telemetry, and the first-run baseline is read before the migration changes it.
    if parakeetRetiredV3Handle != nil || parakeetUpgradeTarget != nil {
      let observerSetup = parakeetObserverSetup
      parakeetLaunchMigration = Task {
        await observerSetup?.value
        await coordinator.runLaunchMigration()
      }
    }
    return coordinator
  }

  /// #5414: the free bytes a download of `model` asks for now, less with a part saved. Nil
  /// without its manifest.
  func downloadRequiredBytes(_ model: SpeechModelID) -> Int64? {
    speechRegistration(model).map { ModelDeliveryController.downloadEstimate($0).requiredBytes }
  }

  /// #5414: how much of `model` a stopped download left on this Mac, from the disk, so it is
  /// right after a relaunch too. Nil with nothing saved; never 0 for a saved part. `percent` is
  /// where a resume starts; `bytes` is all a removal frees, which can be more after a server change.
  func savedPart(_ model: SpeechModelID) -> (percent: Int, bytes: Int64)? {
    guard let registration = speechRegistration(model) else { return nil }
    let estimate = ModelDeliveryController.downloadEstimate(registration)
    let total = registration.manifest.totalBytes
    guard estimate.savedBytes > 0, total > 0 else { return nil }
    return (min(99, max(1, Int(estimate.resumeBytes * 100 / total))), estimate.savedBytes)
  }

  private func speechRegistration(_ model: SpeechModelID) -> DeliveryRegistration? {
    switch model {
    case .parakeet: parakeetRegistration
    case .whisper: whisperRegistration
    case .cohereLarge: cohereLargeRegistration
    case .cohereSmall: cohereSmallRegistration
    }
  }

  /// #1386 PR-2; #3735: the transcribe.cpp Whisper turbo GGUF. Nil when the bundled
  /// manifest failed to load — unlike Parakeet there is NO legacy fallback behind
  /// it, so a nil handle means the multilingual engine honestly reports "not
  /// installed" rather than fetching by an unverified route. Unit-tested against
  /// the bundled resource.
  private(set) var whisperHandle: DeliveredModelHandle?
  private(set) var whisperRegistration: DeliveryRegistration?
  /// #5414: why the last Whisper download failed. `WhisperSetupState.error` carries words only;
  /// the Speech model page needs the reason. Written by the one Whisper state observer.
  var whisperFailure: DeliveryFailure?

  /// #2108 (epic #2077 chunk 4); #3735: the whisper-small GGUF. The SECOND artifact in
  /// the `whisper` family: the small multilingual model Live Preview offers as the universal
  /// alternative to Apple's engine, which needs macOS 26 and only recognises
  /// languages Apple has already installed.
  ///
  /// **Its install directory MUST differ from the transcription model's, and
  /// that directory — not the manifest's `installLocation` token — is what
  /// protects the data.** `CacheAdmission` treats an install directory as
  /// exhaustive truth and deletes every top-level entry the active manifest does
  /// not list, so pointing both registrations at one directory would make each
  /// admission delete the other model's files: a heart-path artifact destroyed
  /// from a limb. The manifest's token is documentary (`DeliveryManifest`
  /// decodes it as a free `String` and never resolves it to a path); this line
  /// is the authority.
  private(set) var whisperPreviewHandle: DeliveredModelHandle?
  private(set) var whisperPreviewRegistration: DeliveryRegistration?

  /// #5414: Cohere Transcribe 2.0 Large (Q4_K_M, five transport parts). Nil when the bundled
  /// manifest failed to load; no download can then start, and nothing falls back to an
  /// unverified route.
  private(set) var cohereLargeHandle: DeliveredModelHandle?
  private(set) var cohereLargeRegistration: DeliveryRegistration?

  /// #5414: Cohere Transcribe 2.0 Small (Q5_K_M, two parts). The SECOND artifact in the
  /// `cohere` family and its own install folder (`Models/cohere-small-gguf`), because
  /// admission treats an install folder as exhaustive: one shared folder would make each
  /// admission delete the other size's file, and Remove of one size would delete the other.
  private(set) var cohereSmallHandle: DeliveredModelHandle?
  private(set) var cohereSmallRegistration: DeliveryRegistration?

  /// #996 phase D: the correction judge (`edit_judge` family). Its install
  /// directory is its own sibling under `Models/`, for the same reason the
  /// preview model's is: admission is exhaustive per directory. Nil when the
  /// bundled manifest failed to load; the learner then reports
  /// `model_unavailable` and the Settings row says the model is unavailable in
  /// this build. No mutation claim, no `ProgressFile` bridge: a limb.
  private(set) var editJudgeHandle: DeliveredModelHandle?
  private(set) var editJudgeRegistration: DeliveryRegistration?
  /// #3242: the learned-word check for polish engines without their own (`word_check` family,
  /// Kev on MLX). Its own sibling under `Models/` for the reason the judge's is. Nil when the
  /// bundled manifest failed to load; `WordCheckRuntime` then reports the check unavailable.
  private(set) var wordCheckHandle: DeliveredModelHandle?
  private(set) var wordCheckRegistration: DeliveryRegistration?
  /// #3105: each local engine's learned-word checker, a sibling of that
  /// engine's shard directory with its own identity and admission marker.
  /// Registration alone starts no fetch; `ensureCheckerAdapter` does.
  private(set) var checkerRegistrations: [LearnedWordCheckerEngine: DeliveryRegistration] = [:]
  private let checkerDeliveryDefaults: UserDefaults?

  /// The one read of a checker family's delivery switch
  /// (`modelDelivery.<family>.enabled`), shared by the ensure path and the
  /// eligibility owner so they cannot disagree.
  func checkerDeliveryEnabled(_ engine: LearnedWordCheckerEngine) -> Bool {
    let defaults =
      checkerDeliveryDefaults
      ?? SettingsDefaults.store
    return DeliveryFlags.snapshot(family: engine.checkerFamily, defaults: defaults).familyEnabled
  }

  /// Our own model mirror, the host every bundled `our_copy` source names.
  /// #3271 moved it from `models.enviouslabs.co`, which stays live for
  /// installed older builds; `DeliveryManifestSourcePinningTests` pins the
  /// manifests to the same literal.
  static let ownedModelHost = "models.enviouswispr.com"

  /// #3735: the transcribe.cpp Whisper turbo registration, built by `init`. Installs into
  /// `Models/whisper-gguf`, a sibling of the retired CoreML `Models/whisper`, never that
  /// directory. Metadata shares the delivery directory: staging and markers key on the full
  /// `ModelIdentity.cacheKey`.
  static func whisperGGUFRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "whisper-delivery-manifest", directory: "whisper-gguf",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  /// #3735: the transcribe.cpp whisper-small registration for the Universal preview, built
  /// by `init`; installs into `Models/whisper-preview-gguf`.
  static func whisperPreviewGGUFRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "whisper-preview-delivery-manifest", directory: "whisper-preview-gguf",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  /// #5414: Cohere Large registration, built by `init`; installs into `Models/cohere-large-gguf`.
  static func cohereLargeRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "cohere-large-delivery-manifest", directory: "cohere-large-gguf",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  /// #5414: Cohere Small registration, built by `init`; installs into `Models/cohere-small-gguf`,
  /// a sibling of Large's folder, never that folder.
  static func cohereSmallRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "cohere-small-delivery-manifest", directory: "cohere-small-gguf",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  /// #4355 PR C: the live speaker model (speaker labels), built by `init`; installs into its own
  /// `Models/speaker-live`, a sibling of every other model's folder, because admission treats an
  /// install folder as exhaustive (see `whisperPreviewHandle`).
  static func speakerLiveDeliveryRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "speaker-live-delivery-manifest", directory: "speaker-live",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  static func speakerFinalDeliveryRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "speaker-final-delivery-manifest", directory: "speaker-final",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  /// #4443: EG-M meeting summary engine registration, built by `init`. Installs into its own
  /// `Models/eg-m` sibling directory (exhaustive per directory).
  static func egmDeliveryRegistration(
    manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    try bundledRegistration(
      resource: "egm-delivery-manifest", directory: "eg-m",
      manifestBundle: manifestBundle, appSupport: appSupport)
  }

  private static func bundledRegistration(
    resource: String, directory: String, manifestBundle: Bundle, appSupport: URL
  ) throws -> DeliveryRegistration {
    let manifest = try DeliveryManifest.loadBundled(resource: resource, bundle: manifestBundle)
    return DeliveryRegistration(
      manifest: manifest,
      installDirectory: appSupport.appendingPathComponent(
        "EnviousWispr/Models/\(directory)", isDirectory: true),
      metadataDirectory: appSupport.appendingPathComponent(
        "EnviousWispr/ModelDelivery", isDirectory: true))
  }

  /// A checker downloads only from our own mirror, under the prefix its base
  /// model already uses: one `our_copy` source on `ownedModelHost`.
  static func checkerHostIsConfigured(
    _ manifest: DeliveryManifest, engine: LearnedWordCheckerEngine
  ) -> Bool {
    guard manifest.identity.family == engine.checkerFamily,
      manifest.sources.count == 1,
      let source = manifest.sources.first,
      source.id == "our_copy"
    else { return false }
    return source.baseURL.scheme == "https"
      && source.baseURL.host == ownedModelHost
      && source.baseURL.path.hasPrefix(engine.hostPathPrefix)
  }

  enum CheckerEnsureOutcome: Sendable, Equatable {
    case baseNotAdmitted
    case manifestUnavailable
    case incompatible(LearnedWordCheckerRefusal)
    case hostNotConfigured
    case deliveryDisabled
    case delivery(ModelDeliveryController.DeliveryOutcome)
  }

  /// Observable mirror of the Parakeet delivery state for SwiftUI renderers.
  private(set) var parakeetState: DeliveryState = .notReady

  /// Render-test seam (#3482): shows a Fast delivery state without a running controller, so the
  /// Settings Map render matrix can draw the Cancel control. Internal; the app never calls it.
  // periphery:ignore - render-test seam (#3482 chunk 3): SettingsMapRenderingTests stages a Fast download
  func applyParakeetStateForTesting(_ state: DeliveryState) {
    parakeetState = state
  }

  /// #996 phase D: fired on every Parakeet `.admitted` (including the launch
  /// replay of an already-admitted copy), so a companion model's fetch policy can
  /// run "after Parakeet" without polling the mirror. A list because two owners
  /// wait on it (`LearnFromEditsWiring` for the edit judge, `WordCheckRuntime` for
  /// the word check, #3242); a single slot let the later assignment silently
  /// replace the earlier one. #3546: also fired when the upgrade coordinator
  /// reports that usability may have changed (admission, activation,
  /// fallback, rejection, exhaustion, Retry, Resume). Observers re-read
  /// `isParakeetUsable()`; a notification grants nothing.
  private var parakeetUsableObservers: [@MainActor () -> Void] = []

  func addParakeetUsableObserver(_ observer: @escaping @MainActor () -> Void) {
    parakeetUsableObservers.append(observer)
  }

  private func notifyParakeetUsable() {
    for observer in parakeetUsableObservers { observer() }
    speechModelUsabilityMayHaveChanged()
  }

  /// #5414 §3.10: the Word Check and Learn-from-edits downloads wait for a usable speech model,
  /// whichever it is. Observers re-read `isSpeechModelUsable()`; a notification grants nothing.
  private var speechModelUsableObservers: [@MainActor () -> Void] = []

  func addSpeechModelUsableObserver(_ observer: @escaping @MainActor () -> Void) {
    speechModelUsableObservers.append(observer)
  }

  /// Every input of `isSpeechModelUsable()` reports here: Parakeet's usability (above), and an
  /// installation or selection change (the bootstrapper).
  func speechModelUsabilityMayHaveChanged() {
    for observer in speechModelUsableObservers { observer() }
  }

  /// Whether the SELECTED speech model is installed, assigned by the bootstrapper from the
  /// speech-model library and the settings. False for Parakeet: `isParakeetUsable()` is its only
  /// answer, because an installed Parakeet that cannot load is not usable.
  var isSelectedSpeechModelInstalled: @MainActor () async -> Bool = { false }

  /// Parakeet is usable, or another selected speech model is installed.
  func isSpeechModelUsable() async -> Bool {
    if await isParakeetUsable() { return true }
    return await isSelectedSpeechModelInstalled()
  }

  /// #3546 E12/E13: Pause and Resume for the BACKGROUND Ultra download while v3 serves. #5414:
  /// the speech model list's Parakeet row offers them (`SpeechModelPage.upgrade`), as 2.6.3's
  /// engine card did. The pause is remembered across launches until Resume.
  func cancelParakeetUpgradeDownload() {
    Task { [weak self] in try? await self?.parakeetUpgrade?.cancelBackgroundUpgrade() }
  }

  /// Answers false when the resume was refused or threw.
  @discardableResult
  func resumeParakeetUpgradeDownload() -> Task<Bool, Never> {
    Task { [weak self] in
      guard let upgrade = self?.parakeetUpgrade else { return false }
      do {
        return try await upgrade.resumeBackgroundUpgrade()
      } catch {
        return false
      }
    }
  }

  /// #3546 row T: the explicit Retry. The coordinator must persist a fresh
  /// bounded cycle first; if that write fails nothing starts, the failure row
  /// stays and this returns false. It is not gated on the owned-download kill
  /// switch: with delivery off the load goes through the permitted vendor
  /// route. Two callers load after a granted cycle: Settings' Try again warms
  /// through `retryParakeetUpgradeAndWarm`, and onboarding's warming retry
  /// re-runs its own warm-up.
  /// Onboarding's warming retry: the explicit Retry only when the policy is
  /// the reason loading stopped; every other failure retries as before.
  @discardableResult
  func retryParakeetUpgradeIfBlocked() -> Bool {
    guard parakeetNeedsExplicitRetry else { return true }
    return retryParakeetUpgrade()
  }

  @discardableResult
  func retryParakeetUpgrade() -> Bool {
    guard let parakeetUpgrade else { return false }
    do {
      try parakeetUpgrade.retry()
      return true
    } catch {
      Task {
        await AppLogger.shared.log(
          "Parakeet Retry refused: the upgrade state could not be written (\(error))",
          level: .info, category: "Delivery")
      }
      return false
    }
  }

  /// #3546 row T: the warm-up Settings' Try again runs after a granted cycle.
  /// Set by the bootstrapper to the Parakeet driver's guarded warm-up.
  var warmParakeetAfterExplicitRetry: (@MainActor () async -> Void)?

  /// #4837: the load that follows an admitted Parakeet download (Settings' Set up model and
  /// Resume, Setup, the dev door), so the engine is not left waiting for the next hotkey press or
  /// relaunch. Set by the bootstrapper to the Parakeet driver's guarded warm-up, which also
  /// holds the Parakeet-selected-and-active and Setup-finished conditions. Single-flight: a
  /// caller that warms itself (Setup) overlaps harmlessly.
  var warmParakeetAfterAdmission: (@MainActor () async -> Void)?

  /// Settings' Try again: grant the bounded cycle, then load now, so the row
  /// does not clear into a model that waits for the next dictation to load.
  /// Returns the warm-up it started, nil when nothing started.
  @discardableResult
  func retryParakeetUpgradeAndWarm() -> Task<Void, Never>? {
    guard let warm = warmParakeetAfterExplicitRetry, retryParakeetUpgrade() else { return nil }
    return Task { await warm() }
  }

  /// #996 phase D: whether Parakeet is usable NOW, from the persisted marker,
  /// not the in-process mirror. A returning user's Parakeet was admitted in a
  /// previous process, and `parakeetState` stays `.notReady` until the first
  /// dictation calls `ensureAvailable()` (cloud review P2); the judge's "after
  /// Parakeet" gate must not wait for that. #3546: with an upgrade target the
  /// coordinator answers (serving readiness, accepted v3, or loadable Ultra);
  /// without one the answer is the v3 mirror and marker, as before.
  func isParakeetUsable() async -> Bool {
    if let parakeetUpgrade, parakeetUpgrade.hasUpgradeTarget {
      return await parakeetUpgrade.isParakeetUsable()
    }
    if case .admitted = parakeetState { return true }
    guard let registration = parakeetRegistration else { return false }
    return await controller.isAdmitted(registration)
  }

  /// #996 phase D: fired once the judge's launch probe (baseline + adopt-only
  /// admission) has finished, so the automatic fetch never races the
  /// first-run baseline (round 16 finding 1). Replays if set after the fact.
  /// No state mirror lives here: `LearnFromEditsWiring` observes the handle
  /// directly and owns the Settings picture.
  var onEditJudgeLaunchProbeFinished: (@MainActor () -> Void)? {
    didSet { if editJudgeLaunchProbeDidFinishForTests { onEditJudgeLaunchProbeFinished?() } }
  }
  package private(set) var editJudgeLaunchProbeDidFinishForTests = false

  /// #3242: the word check's launch probe finished (same contract as the judge's above).
  var onWordCheckLaunchProbeFinished: (@MainActor () -> Void)? {
    didSet { if wordCheckLaunchProbeDidFinishForTests { onWordCheckLaunchProbeFinished?() } }
  }
  package private(set) var wordCheckLaunchProbeDidFinishForTests = false

  /// Observable mirror of the PREVIEW model's delivery state (#2123).
  ///
  /// Lives here rather than on the settings page because the page is destroyed
  /// during navigation — the Apple-pack model is window-owned for exactly that
  /// reason — and a 270 MB download must not lose its progress because someone
  /// looked at another tab.
  private(set) var whisperPreviewState: DeliveryState = .notReady

  /// **A SEPARATE apply guard, not a share of the Parakeet one.** Each mirror
  /// has its own sequencer, each starting at zero, so one shared "last applied"
  /// counter would let whichever model published first suppress the other's
  /// updates — a download that silently stopped reporting progress, which looks
  /// exactly like a stalled download.
  private var lastAppliedPreviewStateSeq: UInt64 = 0

  /// How many updates each mirror has APPLIED. Test seams, because "the mirror
  /// is wired to the right identity" is otherwise unobservable: both mirrors
  /// start `.notReady`, so comparing values cannot tell a working observer from
  /// a deleted one or one filtered on the wrong identity.
  package private(set) var previewStateUpdatesForTests = 0
  package private(set) var parakeetStateUpdatesForTests = 0

  /// The launch probe above has RUN TO COMPLETION.
  ///
  /// A test seam, and the only honest one for this question. A test that needs a
  /// baseline of `previewStateUpdatesForTests` must know the probe is finished,
  /// because the probe is what moves that counter — and it runs in an
  /// unstructured `Task` whose publish can land at any yield.
  ///
  /// **A quiet period is not a completion signal, which is what the first fix for
  /// this got wrong.** Waiting for the counter to stop changing looks like
  /// stability and is still a count: the counter is equally quiet when the task
  /// has not STARTED, or is suspended inside `attachPreviewObserver` or
  /// `recordFirstRunBaseline`, neither of which touches it. Set on the probe's
  /// exit path, this is a claim by the SUBJECT about the subject.
  package private(set) var previewLaunchProbeDidFinishForTests = false

  /// #4325: the preview launch probe finished (same replaying contract as the word check's): set
  /// late, it fires at once; set early, it fires on the probe's exit path.
  var onPreviewLaunchProbeFinished: (@MainActor () -> Void)? {
    didSet { if previewLaunchProbeDidFinishForTests { onPreviewLaunchProbeFinished?() } }
  }

  /// How many times the Parakeet Resume door has REFUSED on the family kill
  /// switch, from EITHER of its two checks. A test seam, and specifically a
  /// POSITIVE one: without it the flag-OFF arm could only assert two absences —
  /// no claim taken, no delivery reached — and an absence cannot distinguish
  /// "the guard refused" from "the door has not run yet", which is the vacuity
  /// this counter exists to remove.
  ///
  /// A flag that is off when the button is pressed takes the SYNCHRONOUS check,
  /// which returns before any `Task` is created, so the count is already correct
  /// when `resumeParakeetDownload()` returns and the flag-OFF arm needs no wait.
  /// The second check can only fire on a flag that flipped inside the window
  /// between the two, which no test stages today.
  package private(set) var parakeetResumeRefusalsForTests = 0
  /// Monotonic apply guard (EG-1 `installStateSeqApplied` precedent, made
  /// REAL per exhaustive r7 finding 7): the sequence is minted at observer-
  /// receive time (controller actor, in publish order) and a MainActor hop
  /// that lands out of order is dropped.
  private var lastAppliedStateSeq: UInt64 = 0
  /// D3 base prop, PER IDENTITY (#1363 §16.2): whether NO admitted cache
  /// existed at launch for each model — computed once during that model's
  /// observer wiring (before any warm-up can run) and flipped false on its
  /// first admission this session. Keyed by identity because EG-1 and Parakeet
  /// share ONE controller and ONE telemetry bridge; a single Bool would stamp
  /// EG-1's events with Parakeet's first-run truth. Missing key ⇒ false (a
  /// model whose baseline was never recorded is treated as not-first-run).
  private var firstRunByIdentity: [ModelIdentity: Bool] = [:]

  /// #1707 Phase 3 (§3.2, row 17) / #1741 Chunk 6 — the shared
  /// `EngineMutationScope` constructed once by the composition root (this
  /// type never references `EngineRecoveryGate` by concrete type). Guards
  /// Parakeet's Settings Download/Cancel — a separate guarded site from
  /// `ensureEngineWarm()`, since Parakeet delivery admission does not always
  /// route through it. Required at construction (no default) — replaces the
  /// old defaulted `tryBeginEngineMutation`/`endEngineMutation`/
  /// `wakeRecoveryIfOwed` closure triplet; the scope's own `onRefused`
  /// closure now owns refusal telemetry, so this home no longer emits it.
  let engineMutationScope: EngineMutationScope

  /// #1741 Chunk 6 — the ONLY seam this type exposes for the two bundled
  /// manifest loads below. Production ALWAYS passes `.main` (the signed
  /// app's own bundle stays the trust root, contract §4a — unchanged);
  /// `WisprBootstrapper` is the sole production construction site and does
  /// so explicitly. A unit-test process's own `Bundle.main` cannot see these
  /// resources (they ride the app target, not any framework/test bundle),
  /// so tests pass a bundle pointed at the SAME committed manifest files
  /// instead of a divergent fixture. Internal, not public — no other
  /// consumer needs it.
  /// - Parameter appSupportOverride: roots the metadata and EVERY model install
  ///   directory somewhere other than the user's real Application Support.
  ///   Production never passes it. Tests do, because construction now runs a
  ///   no-fetch launch probe against those directories, and a suite that reads
  ///   the real ones has a fixture that changes depending on whether the machine
  ///   running it has ever used the feature.
  ///
  ///   **#2483 changed this parameter's reach.** It previously said Parakeet's
  ///   cache was "deliberately NOT rerouted", which was true only because that
  ///   cache was `AsrModels.defaultCacheDirectory` — FluidAudio's shared tree,
  ///   which no override of ours could or should move. Parakeet now installs
  ///   beneath this root like the other two families, so the override reroutes
  ///   it as well and a suite passing one no longer reads or writes the real
  ///   FluidAudio directory at all.
  /// - Parameter deliveryFlagDefaults: where the delivery kill switches are read
  ///   from. Production never passes it, so both handles fall back to the shared
  ///   suite exactly as before. Tests pass an in-memory suite, because the guard
  ///   in `startPreviewDownload` reads this and the only alternative way to
  ///   exercise it would be writing an operational kill switch into the real
  ///   store on a developer's machine.
  init(
    engineMutationScope: EngineMutationScope, manifestBundle: Bundle,
    appSupportOverride: URL? = nil, deliveryFlagDefaults: UserDefaults? = nil,
    retiredV3Progress: ParakeetDeliveryHandle.ProgressSink = .shared
  ) {
    self.engineMutationScope = engineMutationScope
    self.checkerDeliveryDefaults = deliveryFlagDefaults
    // #2695: ONE owner answers "where may we write". `dataDirectory` already
    // includes `EnviousWispr`, so nothing here appends it.
    let storage =
      appSupportOverride.map {
        // Through the REAL resolver, not a hand-built value: a test that
        // constructs its own resolution is testing a struct rather than the
        // thing production runs, and would not notice the resolver changing
        // under it.
        // DISTINCT candidates. Passing one URL as both aliases them: the first
        // resolution records `.standard` for that directory, and the next one
        // examines the same directory as `.homeFallback` first and rejects the
        // mismatch. A fixture that cannot resolve twice is not exercising the
        // resolver, it is exercising an accident.
        StorageRoot.resolve(
          systemApplicationSupport: $0.appendingPathComponent("AppSupport", isDirectory: true),
          home: $0.appendingPathComponent("Home", isDirectory: true))
      } ?? StorageRoot.live
    let appSupportRoot = storage.dataDirectory.deletingLastPathComponent()

    // #2697 release gate, P1: AN UNAVAILABLE RESOLUTION REGISTERS NOTHING.
    //
    // Refusing inside `ensureModelLocationReady()` closed the LOAD path and left
    // two others open, which is the shape of a refusal that can be walked
    // around: the startup staging sweep below deletes without asking anything,
    // and the Settings Resume button reaches `ensureAvailable()` directly. Both
    // mutate. Declining to build the registration at all is the only version of
    // this refusal that every path inherits, because there is nothing left to
    // call.
    //
    // The adapter then finds no handle and asks
    // `ParakeetInstallLocation.directoryFromSystemApplicationSupport()`, which
    // consults the same flag and returns `nil`, so the load refuses rather than
    // resolving a path nobody may write to.
    //
    // SCOPE, counted from the registrations below rather than remembered: this
    // `return` skips the THREE this initializer builds — Parakeet (:219),
    // Whisper transcription and Whisper preview. All three
    // would otherwise carry the same startup sweep and the same Resume path into
    // a location nobody may write to, so refusing all three is correct rather
    // than merely convenient. It is still wider than the finding that prompted
    // it, which is why it is named here instead of left in the control flow.
    //
    // EG-1 is NOT one of them and is not protected by this line. It is
    // constructed separately (`WisprBootstrapper`), and whether it needs the
    // same refusal is UNVERIFIED here. An earlier version of this comment said
    // "every family" and named EG-1; that was wrong, and a wrong scope claim in
    // a comment is worse than none because the next reader stops counting.
    //
    // Moving the Whisper pair onto the resolver is #2695's PR 2. This only
    // stops them registering when storage is already known to be unusable.
    guard !storage.isUnavailable else {
      speakerLiveLaunchProbeTaskDone = true
      speakerFinalLaunchProbeTaskDone = true
      maybeFinishSpeakerLaunchProbes()
      egmLaunchProbeTaskDone = true
      maybeFinishEGMLaunchProbe()
      Task {
        await AppLogger.shared.log(
          "Model delivery: storage is unavailable, so Parakeet and both Whisper "
            + "registrations are skipped and nothing will be written or deleted for them",
          level: .info, category: "Delivery")
      }
      return
    }

    do {
      let manifest = try DeliveryManifest.loadBundled(
        resource: "parakeet-delivery-manifest", bundle: manifestBundle)
      let identity = manifest.identity
      let metadataDirectory = storage.dataDirectory
        .appendingPathComponent("ModelDelivery", isDirectory: true)
      // #3546: the shipped manifest is Parakeet Ultra, in its own owned
      // directory beside v3's. No shared donor exists for it.
      let registration = DeliveryRegistration(
        manifest: manifest,
        installDirectory: ParakeetInstallLocation.directory(
          for: .ultra, dataDirectory: storage.dataDirectory),
        metadataDirectory: metadataDirectory)
      parakeetIdentity = identity
      parakeetRegistration = registration
      // #2119: reclaim staging abandoned by a superseded revision of THIS model.
      Task { await controller.sweepSupersededStaging(registration) }

      // The kill-switch store is INJECTED, exactly as its two siblings below
      // are (`:whisperHandle`, `:whisperPreviewHandle`). Omitting it made
      // this handle resolve `nil` to the real operational suite, so no test
      // could exercise the family flag without writing a live delivery kill
      // switch onto a developer's machine (#2139). Production is unchanged:
      // the only caller that passes a non-nil value is the test suite.
      // #3546: `.scoped`, because background upgrade work on this identity
      // must never write the foreground warm-up's progress.
      let handle = ParakeetDeliveryHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults,
        progressOwnership: .scoped, progress: .shared)
      parakeetHandle = handle
      parakeetUpgradeTarget = ParakeetUpgradeCoordinator.UpgradeTarget(
        delivery: handle,
        store: ParakeetUpgradeStateStore(
          metadataDirectory: metadataDirectory, targetCacheKey: identity.cacheKey),
        ownedModelsRoot: storage.dataDirectory.appendingPathComponent("Models", isDirectory: true))
      parakeetInstallIntent = ParakeetInstallIntentStore(metadataDirectory: metadataDirectory)
      installRetiredV3(
        dataDirectory: storage.dataDirectory, metadataDirectory: metadataDirectory,
        legacyDonorDirectory: storage.systemApplicationSupport.map {
          ParakeetInstallLocation.legacySharedDonor(appSupport: $0)
        },
        manifestBundle: manifestBundle, deliveryFlagDefaults: deliveryFlagDefaults,
        progress: retiredV3Progress)
      wireObservers(identity: identity)
    } catch {
      Task {
        await AppLogger.shared.log(
          "Model delivery manifest unavailable — Parakeet stays on the legacy path: \(error)",
          level: .info, category: "Delivery")
      }
    }

    // The multilingual (Whisper) registration, built beside the shared
    // controller (#1386 PR-2; #3735: the transcribe.cpp GGUF). It needs NO second
    // telemetry observer: the observers wired above are per-identity for
    // Parakeet's mirror only, and the event bridge below them is already generic
    // across every identity.
    do {
      let registration = try Self.whisperGGUFRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      whisperRegistration = registration
      Task { await controller.sweepSupersededStaging(registration) }
      whisperHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let home = self
      Task { await home.recordFirstRunBaseline(for: registration) }
    } catch {
      Task {
        await AppLogger.shared.log(
          "Multilingual delivery manifest unavailable — the engine will report not-installed: "
            + "\(error)",
          level: .info, category: "Delivery")
      }
    }

    // #2108: the Live Preview universal model. Registered here, beside the two
    // above, because this type is the single owner of "which models exist and
    // where they install"; a second home would create two answers to one
    // question. No telemetry observer for the same reason the block above needs
    // none — the observers are Parakeet-mirror-specific and the event bridge
    // below them is already generic across every identity.
    //
    // The first-run baseline IS recorded, like its siblings.
    //
    // An earlier version skipped it, reasoning that the call exists to notice a
    // model a user already had before delivery managed it — and nothing has ever
    // put this artifact on a user's disk. That reasoning was about the wrong
    // question. The field answers "was there NO admitted cache at launch", which
    // on a fresh install is TRUE and worth recording; and the read side treats a
    // MISSING key as `false`, so skipping does not leave the answer unknown, it
    // leaves it silently wrong. Every event from a user's first install would
    // have been stamped not-first-run. Cloud review caught it.
    do {
      // `whisper-preview-gguf`, deliberately a SIBLING of `whisper-gguf` and never
      // that directory. See the property's own doc for what sharing one would do.
      // The SHARED metadata directory is safe: staging paths and admission markers
      // key on the full `ModelIdentity.cacheKey`, and the two manifests differ by
      // name. Only the install directory is exhaustive.
      let registration = try Self.whisperPreviewGGUFRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      let manifest = registration.manifest
      whisperPreviewRegistration = registration
      Task { await controller.sweepSupersededStaging(registration) }
      whisperPreviewHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let previewHome = self
      let previewIdentity = manifest.identity
      // The launch PROBE (#2123 whole-diff review).
      //
      // A model admitted in a PREVIOUS app session leaves this controller with no
      // in-memory entry, so there is nothing for a fresh observer to be told
      // about and the card reports "Not downloaded yet" — hiding Remove — for a
      // model that is on disk. `recordFirstRunBaseline` cannot fix that: it
      // records whether this is a first run, it does not publish a state. So the
      // launch path has to probe, and `admitIfComplete` is the safe one: it
      // reaches `startAttempt` with `fetchIfMissing: false`, so it can adopt what
      // is already complete and can never start a download.
      //
      // ONE ordered task because ONE ordering is load-bearing: the baseline must
      // be taken BEFORE the probe, since it records `!admitted` and the probe is
      // what changes `admitted`.
      //
      // Attach-before-probe is NOT load-bearing, and the first version of this
      // comment claimed it was. `ModelDeliveryController.addStateObserver`
      // replays the current state of every existing entry to a newly attached
      // observer, so a probe that publishes first is still delivered. Verified by
      // mutation: reversing these two lines leaves the suite green. Sequencing
      // them anyway costs nothing and reads in the order it happens.
      Task {
        await previewHome.attachPreviewObserver(identity: previewIdentity)
        await previewHome.recordFirstRunBaseline(for: registration)
        _ = await previewHome.controller.admitIfComplete(registration)
        previewHome.previewLaunchProbeDidFinishForTests = true
        previewHome.onPreviewLaunchProbeFinished?()
      }
    } catch {
      Task {
        await AppLogger.shared.log(
          "Live Preview model manifest unavailable — the universal preview engine will report "
            + "unavailable-in-this-build (#2123: NOT not-installed, since no download can "
            + "supply what this build never shipped): \(error)",
          level: .info, category: "Delivery")
      }
    }

    // #5414: the two Cohere models. Registration only: the launch probe and installed reads
    // live in `CohereModels.swift`, the download door in `CohereDeliveryWiring.swift`. Each size
    // has its own install folder (admission is exhaustive per folder), and each registration
    // is independent, so one failing to load never removes the other.
    do {
      let registration = try Self.cohereLargeRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      cohereLargeRegistration = registration
      Task { await controller.sweepSupersededStaging(registration) }
      cohereLargeHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let home = self
      Task { await home.recordFirstRunBaseline(for: registration) }
    } catch {
      Task {
        await AppLogger.shared.log(
          "Cohere Large delivery manifest unavailable, it cannot be downloaded: \(error)",
          level: .info, category: "Delivery")
      }
    }
    do {
      let registration = try Self.cohereSmallRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      cohereSmallRegistration = registration
      Task { await controller.sweepSupersededStaging(registration) }
      cohereSmallHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let home = self
      Task { await home.recordFirstRunBaseline(for: registration) }
    } catch {
      Task {
        await AppLogger.shared.log(
          "Cohere Small delivery manifest unavailable, it cannot be downloaded: \(error)",
          level: .info, category: "Delivery")
      }
    }

    // #996 phase D: the correction judge, registered beside its siblings for
    // the reason the preview model is (one owner of "which models exist and
    // where they install"). Same launch sequence: observer, first-run
    // baseline, then the adopt-only probe that can never start a download.
    // Whether a download STARTS is `EditJudgeFetchPolicy`'s decision, made in
    // `LearnFromEditsWiring` from qualification, onboarding, Parakeet admission
    // and the kill switch; this block only makes the registration exist.
    do {
      let manifest = try DeliveryManifest.loadBundled(
        resource: "edit-judge-delivery-manifest", bundle: manifestBundle)
      let appSupport = appSupportRoot
      let registration = DeliveryRegistration(
        manifest: manifest,
        installDirectory: appSupport.appendingPathComponent(
          "EnviousWispr/Models/edit-judge", isDirectory: true),
        metadataDirectory: appSupport.appendingPathComponent(
          "EnviousWispr/ModelDelivery", isDirectory: true))
      editJudgeRegistration = registration
      Task { await controller.sweepSupersededStaging(registration) }
      editJudgeHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let judgeHome = self
      Task {
        await judgeHome.recordFirstRunBaseline(for: registration)
        _ = await judgeHome.controller.admitIfComplete(registration)
        judgeHome.editJudgeLaunchProbeDidFinishForTests = true
        judgeHome.onEditJudgeLaunchProbeFinished?()
      }
    } catch {
      Task {
        await AppLogger.shared.log(
          "Correction judge delivery manifest unavailable — learn-from-edits will report "
            + "model_unavailable and no download can supply what this build never shipped: "
            + "\(error)",
          level: .info, category: "Delivery")
      }
    }

    // #3242: the word check for polish engines without their own. Same launch sequence as
    // the judge above; whether a download STARTS is `WordCheckFetchPolicy`'s decision, made in
    // `WordCheckRuntime`.
    do {
      let manifest = try DeliveryManifest.loadBundled(
        resource: "word-check-delivery-manifest", bundle: manifestBundle)
      let appSupport = appSupportRoot
      let registration = DeliveryRegistration(
        manifest: manifest,
        installDirectory: appSupport.appendingPathComponent(
          "EnviousWispr/Models/word-check", isDirectory: true),
        metadataDirectory: appSupport.appendingPathComponent(
          "EnviousWispr/ModelDelivery", isDirectory: true))
      wordCheckRegistration = registration
      Task { await controller.sweepSupersededStaging(registration) }
      wordCheckHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let wordCheckHome = self
      Task {
        await wordCheckHome.recordFirstRunBaseline(for: registration)
        _ = await wordCheckHome.controller.admitIfComplete(registration)
        wordCheckHome.wordCheckLaunchProbeDidFinishForTests = true
        wordCheckHome.onWordCheckLaunchProbeFinished?()
      }
    } catch {
      Task {
        await AppLogger.shared.log(
          "Word check delivery manifest unavailable: engines without their own check stay "
            + "unchecked and no download can supply what this build never shipped: \(error)",
          level: .info, category: "Delivery")
      }
    }

    // #4355 PR C: the live speaker model. Same launch sequence as the preview model's (observer,
    // first-run baseline, then the adopt-only probe that can never start a download). A download
    // starts only through `requestLiveSpeakerModel(meetingActive:)` or, for the final half alone,
    // `decideMissingFinalSpeakerModel()`.
    do {
      let registration = try Self.speakerLiveDeliveryRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      speakerLiveRegistration = registration
      speakerLiveHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let speakerHome = self
      let speakerIdentity = registration.manifest.identity
      Task {
        defer { speakerHome.markSpeakerLiveLaunchProbeDone() }
        await speakerHome.controller.sweepSupersededStaging(registration)
        await speakerHome.attachSpeakerLiveObserver(identity: speakerIdentity)
        await speakerHome.recordFirstRunBaseline(for: registration)
        _ = await speakerHome.controller.admitIfComplete(registration)
      }
    } catch {
      speakerLiveLaunchProbeTaskDone = true
      maybeFinishSpeakerLaunchProbes()
      Task {
        await AppLogger.shared.log(
          "Speaker labels model manifest unavailable: live speaker labels stay off and no "
            + "download can supply what this build never shipped: \(error)",
          level: .info, category: "Delivery")
      }
    }

    // #4424: a sibling exhaustive install, never a revision of the working live model.
    // Registration and adoption are local-only; the speaker download door owns both artifacts and
    // remains the only fetch owner (#4936: it may also start the missing final half by itself).
    do {
      let registration = try Self.speakerFinalDeliveryRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      speakerFinalRegistration = registration
      speakerFinalHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      Task {
        defer { self.markSpeakerFinalLaunchProbeDone() }
        await controller.sweepSupersededStaging(registration)
        await self.attachSpeakerLiveObserver(
          identity: registration.manifest.identity, finished: true)
        await self.recordFirstRunBaseline(for: registration)
        _ = await controller.admitIfComplete(registration)
      }
    } catch {
      speakerFinalLaunchProbeTaskDone = true
      maybeFinishSpeakerLaunchProbes()
      Task {
        await AppLogger.shared.log(
          "Finished-call speaker model manifest unavailable; existing speaker analysis remains available",
          level: .info, category: "Delivery")
      }
    }

    // #4443: EG-M meeting summary model. Same launch sequence: observer, first-run baseline,
    // then the adopt-only probe that never starts a download. Automatic download is decided by
    // `decideAutomaticEGMDownload()` via `EGMAutoFetchPolicy` once the launch probe settles.
    do {
      let registration = try Self.egmDeliveryRegistration(
        manifestBundle: manifestBundle, appSupport: appSupportRoot)
      egmRegistration = registration
      egmHandle = DeliveredModelHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults)
      let egmHome = self
      let egmIdentity = registration.manifest.identity
      Task {
        defer { egmHome.markEGMLaunchProbeDone() }
        await egmHome.controller.sweepSupersededStaging(registration)
        await egmHome.attachEGMObserver(identity: egmIdentity)
        await egmHome.recordFirstRunBaseline(for: registration)
        _ = await egmHome.controller.admitIfComplete(registration)
      }
    } catch {
      egmLaunchProbeTaskDone = true
      maybeFinishEGMLaunchProbe()
      Task {
        await AppLogger.shared.log(
          "EG-M delivery manifest unavailable; EG-M downloads disabled in this build: \(error)",
          level: .info, category: "Delivery")
      }
    }

    // #3105: each engine's checker is a separate ModelIdentity and install
    // directory. The base registrations stay in WisprBootstrapper.
    let checkerDataDirectory =
      appSupportOverride == nil
      ? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("EnviousWispr", isDirectory: true)
      : storage.dataDirectory
    // #4473: the PUBLISHED checkers only. A model whose checker is not published has no
    // registration, so nothing downloads or selects it.
    for engine in LearnedWordCheckerEngine.published {
      guard
        let manifest = try? DeliveryManifest.loadBundled(
          resource: engine.manifestResource, bundle: manifestBundle),
        manifest.identity.family == engine.checkerFamily
      else { continue }
      checkerRegistrations[engine] = DeliveryRegistration(
        manifest: manifest,
        installDirectory: checkerDataDirectory.appendingPathComponent(
          engine.installFolder, isDirectory: true),
        metadataDirectory: checkerDataDirectory.appendingPathComponent(
          "ModelDelivery", isDirectory: true))
    }
  }

  /// Fetch an engine's checker when its base is admitted, whether or not that
  /// engine is selected (founder 2026-09-26: every installed engine gets its
  /// word check). Callers: launch, the base's own admission, and the
  /// Dictionary's "Try again". Admission truth comes from the controller.
  func ensureCheckerAdapter(
    engine: LearnedWordCheckerEngine, baseRegistration: DeliveryRegistration,
    promptTemplateID: String
  ) async -> CheckerEnsureOutcome {
    guard baseRegistration.manifest.identity.family == engine.checkerFamily.checkerBaseFamily,
      await controller.isAdmitted(baseRegistration)
    else { return .baseNotAdmitted }
    guard let checker = checkerRegistrations[engine],
      let contract = checker.manifest.checkerContract
    else { return .manifestUnavailable }
    let admittedBase = AdmittedCheckerBase(
      manifest: baseRegistration.manifest, promptTemplateID: promptTemplateID)
    if case .refused(let reason) = compatibility(
      contract: contract, checkerFamily: engine.checkerFamily, admittedBase: admittedBase)
    {
      return .incompatible(reason)
    }
    guard Self.checkerHostIsConfigured(checker.manifest, engine: engine) else {
      return .hostNotConfigured
    }
    guard checkerDeliveryEnabled(engine) else { return .deliveryDisabled }
    await recordFirstRunBaseline(for: checker)
    await controller.sweepSupersededStaging(checker)
    // Read again after the awaits above: the switch can turn off while they run.
    guard checkerDeliveryEnabled(engine) else { return .deliveryDisabled }
    let outcome = await controller.ensureModelAvailable(checker)
    // Remove Model may have removed the base while this ensure was suspended
    // before its fetch began; removal only drains a fetch already running. An
    // adapter with no base never serves, so it is not left on disk.
    guard await controller.isAdmitted(baseRegistration) else {
      _ = await removeCheckerAdapter(engine)
      return .baseNotAdmitted
    }
    return .delivery(outcome)
  }

  /// Remove Model's second half: the engine's checker goes with its base.
  /// The controller drains an in-flight fetch before deleting. Nothing
  /// registered means nothing on disk to remove. The family's delivery switch
  /// gates every mutation, deletion included, as it does for the base
  /// (`EGOneDeliveryAdapter.remove`, §16.6): switched off, nothing is removed.
  func removeCheckerAdapter(
    _ engine: LearnedWordCheckerEngine
  ) async -> ModelDeliveryController.RemoveOutcome {
    guard let checker = checkerRegistrations[engine] else { return .removed }
    guard checkerDeliveryEnabled(engine) else {
      return .failed(DeliveryFailure(reason: .unknown, detail: "delivery_disabled"))
    }
    return await controller.remove(checker)
  }

  /// Read-only boot source. A file path alone cannot supply an adapter:
  /// both admission markers and the signed compatibility pin must agree.
  func admittedCompatibleCheckerURL(
    engine: LearnedWordCheckerEngine, baseRegistration: DeliveryRegistration,
    promptTemplateID: String
  ) async -> URL? {
    guard let checker = checkerRegistrations[engine],
      let contract = checker.manifest.checkerContract,
      await controller.isAdmitted(baseRegistration),
      await controller.isAdmitted(checker),
      compatibility(
        contract: contract, checkerFamily: engine.checkerFamily,
        admittedBase: AdmittedCheckerBase(
          manifest: baseRegistration.manifest, promptTemplateID: promptTemplateID)) == .compatible
    else { return nil }
    return checker.installDirectory.appendingPathComponent(contract.adapterFileName)
  }

  // MARK: - #996 phase D: the correction judge's own controls

  /// Start, resume or retry the judge download. Kill-switch guarded like the
  /// preview's door (`ensureAvailable` does not enforce the flag itself).
  /// Callers: `EditJudgeFetchPolicy` (automatic) and the Settings row (manual).
  func startEditJudgeDownload() {
    guard let handle = editJudgeHandle else { return }
    guard handle.isEnabled() else {
      Task {
        await AppLogger.shared.log(
          "Correction judge download refused: the edit_judge delivery kill switch is off "
            + "(modelDelivery.edit_judge.enabled = false)",
          level: .info, category: "Delivery")
      }
      return
    }
    Task { _ = await handle.ensureAvailable() }
  }

  /// #3242: start, resume or retry the word check download. Kill-switch guarded like the judge's.
  func startWordCheckDownload() {
    guard let handle = wordCheckHandle else { return }
    guard handle.isEnabled() else {
      Task {
        await AppLogger.shared.log(
          "Word check download refused: the word_check delivery kill switch is off "
            + "(modelDelivery.word_check.enabled = false)",
          level: .info, category: "Delivery")
      }
      return
    }
    Task { _ = await handle.ensureAvailable() }
  }

  /// #3242: stop an in-flight word check download (the Dictionary went off, or no chosen engine
  /// needs it any more). Resumable partials stay; the next start resumes.
  func cancelWordCheckDownload() {
    guard let handle = wordCheckHandle else { return }
    Task { await handle.cancelActiveFetch() }
  }

  func cancelEditJudgeDownload() {
    guard let handle = editJudgeHandle else { return }
    Task { await handle.cancelActiveFetch() }
  }

  /// Awaited BEFORE the judge's files are deleted: the loaded Core ML model must
  /// be released first, for the reason `drainPreviewHoldersBeforeRemoval`
  /// records (unlinking an open mapping reclaims nothing). Set by
  /// `LearnFromEditsWiring`.
  /// Returns whether the runtime side (loaded judge, compiled cache) was fully
  /// released; a false makes the whole removal report failure even when the
  /// delivered bytes went (round 17).
  var drainEditJudgeHoldersBeforeRemoval: (() async -> Bool)?
  package private(set) var editJudgeRemovalStepsForTests: [String] = []
  private var editJudgeRemovalTask: Task<EditJudgeRemovalOutcome, Never>?
  var isRemovingEditJudge: Bool { editJudgeRemovalTask != nil }
  package var deleteEditJudgeOverrideForTests: (() async -> Bool)?

  /// Why a removal did not fully remove (round 18): each outcome renders as
  /// its own truthful row, never as "paused by Envious Labs" for a failed delete.
  enum EditJudgeRemovalOutcome: Equatable, Sendable {
    case removed
    case killSwitchOff
    /// The loaded judge or its compiled cache could not be released/deleted.
    case runtimeCleanupFailed
    /// The delivery layer could not delete the delivered bytes.
    case deliveryRemovalFailed
    case notRegistered
  }

  /// Delete the judge's delivered bytes. Refused BEFORE the drain when the
  /// family kill switch is off, so a stood-down delivery layer never releases
  /// a loaded judge for nothing (round 16 finding 4). Single-flight: a second
  /// call joins the first.
  func removeEditJudge() async -> EditJudgeRemovalOutcome {
    guard let handle = editJudgeHandle else { return .notRegistered }
    guard handle.isEnabled() else {
      editJudgeRemovalStepsForTests.append("refused")
      Task {
        await AppLogger.shared.log(
          "Correction judge removal refused: the edit_judge delivery kill switch "
            + "is off (modelDelivery.edit_judge.enabled = false)",
          level: .info, category: "Delivery")
      }
      return .killSwitchOff
    }
    if let task = editJudgeRemovalTask { return await task.value }
    editJudgeRemovalStepsForTests = []
    let task = Task<EditJudgeRemovalOutcome, Never> { [weak self] in
      let runtimeRemoved = await self?.drainEditJudgeHoldersBeforeRemoval?() ?? true
      self?.editJudgeRemovalStepsForTests.append(runtimeRemoved ? "drain" : "drain_failed")
      var deliveredOutcome: EditJudgeRemovalOutcome? = nil
      if let substitute = self?.deleteEditJudgeOverrideForTests {
        deliveredOutcome = await substitute() ? nil : .deliveryRemovalFailed
      } else {
        // The flag is read fresh per attempt by `remove()`, so a false after
        // the drain is EITHER a failed delete OR the switch flipping off during
        // the drain (round 19); re-read it to say which.
        let removed = await handle.remove()
        deliveredOutcome =
          removed ? nil : (handle.isEnabled() ? .deliveryRemovalFailed : .killSwitchOff)
      }
      self?.editJudgeRemovalStepsForTests.append(
        deliveredOutcome == nil ? "delete" : "delete_failed")
      if !runtimeRemoved { return .runtimeCleanupFailed }
      return deliveredOutcome ?? .removed
    }
    editJudgeRemovalTask = task
    let outcome = await task.value
    editJudgeRemovalTask = nil
    return outcome
  }

  /// Mirror the PREVIEW model's delivery state (#2123).
  ///
  /// **Called from the preview's own registration block, never from Parakeet's.**
  /// The first version nested this inside `wireObservers`, which only runs when
  /// the PARAKEET manifest loads — so a build where Parakeet failed to register
  /// and the preview succeeded would leave this mirror permanently unwired, and
  /// the picker would show a download that never appears to start. Two
  /// registrations, two independent wirings.
  ///
  /// `async` rather than spawning its own detached task, so the registration
  /// block reads as the sequence it is. NOT because a late attach would lose a
  /// publish — `addStateObserver` replays each existing entry's current state to
  /// a new observer, which is what makes attach order safe either way.
  private func attachPreviewObserver(identity: ModelIdentity) async {
    let home = self
    let sequencer = DeliveryStateSequencer()
    await controller.addStateObserver { observedIdentity, state in
      guard observedIdentity == identity else { return }
      // Minted on the controller actor in publish order, applied on the main
      // actor only if newer — the same discipline as the Parakeet mirror, with
      // its OWN counter. See `lastAppliedPreviewStateSeq`.
      let seq = sequencer.next()
      Task { @MainActor in
        guard seq > home.lastAppliedPreviewStateSeq else { return }
        home.lastAppliedPreviewStateSeq = seq
        home.whisperPreviewState = state
        home.previewStateUpdatesForTests += 1
      }
    }
  }

  /// #3546: the retired v3 manifest, for acceptance only (plan §3.4 "v3
  /// accepted"). Built only after the shipped manifest loaded, so a failure of
  /// either never substitutes one identity for the other.
  private func installRetiredV3(
    dataDirectory: URL, metadataDirectory: URL, legacyDonorDirectory: URL?,
    manifestBundle: Bundle, deliveryFlagDefaults: UserDefaults?,
    progress: ParakeetDeliveryHandle.ProgressSink
  ) {
    do {
      let manifest = try DeliveryManifest.loadBundled(
        resource: "parakeet-v3-retired-manifest", bundle: manifestBundle)
      let registration = DeliveryRegistration(
        manifest: manifest,
        // #2483: our own directory, a sibling of `Models/whisper` below. This
        // was `AsrModels.defaultCacheDirectory(for: .v3)` — FluidAudio's SHARED
        // per-repo cache — from #1348 Phase 2 until now, which is what deleted
        // other apps' files (#2483) and blocked installs we could not sweep
        // (#2690). `ParakeetInstallLocation` owns the name, including why the
        // last path component must stay `parakeet-tdt-0.6b-v3-coreml`.
        installDirectory: ParakeetInstallLocation.directory(dataDirectory: dataDirectory),
        metadataDirectory: metadataDirectory,
        // #2483: where this model USED to live, offered read-only so an existing
        // copy — ours from before the move, or another FluidAudio app's — is
        // reproduced instead of re-downloaded. Rooted at `appSupportRoot` so a
        // suite passing an override never reads the real shared directory.
        // The donor is resolved from the SYSTEM lookup every time, independently
        // of which candidate won for our data. `nil` means there is no such
        // directory — never "could not ask" — which is what makes recording its
        // absence safe.
        legacyDonorDirectory: legacyDonorDirectory)
      parakeetRetiredV3Registration = registration
      // Acceptance never fetches, so it never owns download progress; its
      // validation and migration ticks are the foreground's (selection points).
      let handle = ParakeetDeliveryHandle(
        controller: controller, registration: registration, defaults: deliveryFlagDefaults,
        progressOwnership: .always, progress: progress)
      parakeetRetiredV3Handle = handle
      // #2697: START THE MIGRATION AT LAUNCH, not at the first dictation.
      //
      // The seam that guarantees it has run lives in the engine adapter's
      // warm-up, and warm-up is driven by a recording session — so without this
      // the whole migration, including a hash of 483 MB, is paid by the user's
      // FIRST TAKE after updating. Starting it at launch moves that cost to where
      // nobody is waiting on it. Measured on the founder's machine: the
      // migration itself is ~1s.
      //
      // Through the HANDLE rather than the controller (review A, P2). The handle
      // supplies the progress tick; the controller call takes one and launch had
      // none to give, so a warm-up that JOINED the launch migration inherited a
      // run reporting nothing — and the sessionless wedge guard reads silence as
      // a wedge. One door, one tick, whoever arrives first.
      //
      // It does not race the seam: every migration now goes through the
      // controller's single-flight coordinator, so a warm-up arriving mid-run
      // joins this task rather than starting a second on the same candidate.
      //
      // THE RESULT IS DISCARDED THERE, AND ONLY THERE, DELIBERATELY. Every other
      // caller of this seam ACTS on the location and must honour a refusal:
      // `ParakeetUpgradeCoordinator.resumeDownloadInForeground` and its no-target
      // delivery stage. The launch run acts on nothing — a refusal means the
      // migration inside simply did not run, which is the outcome we want.
      //
      // #4578: started by `installParakeetUpgrade` through the coordinator's
      // `runLaunchMigration()`, which first reads the install intent: after a
      // Remove the donor copy must not be adopted back.
    } catch {
      Task {
        await AppLogger.shared.log(
          "Retired Parakeet v3 manifest unavailable — an existing v3 install is not accepted: \(error)",
          level: .info, category: "Delivery")
      }
    }
  }

  private func wireObservers(identity: ModelIdentity) {
    let home = self
    let registration = parakeetRegistration
    let retiredV3 = parakeetRetiredV3Registration
    let sequencer = DeliveryStateSequencer()
    parakeetObserverSetup = Task {
      if let registration {
        // #3546: a user upgrading from an admitted v3 is not on a first run.
        var admitted = await controller.isAdmitted(registration)
        var v3Admitted = false
        if let retiredV3 { v3Admitted = await controller.isAdmitted(retiredV3) }
        if !admitted, retiredV3 != nil { admitted = v3Admitted }
        await MainActor.run { home.parakeetFallbackModel = v3Admitted ? .v3 : .ultra }
        await MainActor.run { home.firstRunByIdentity[identity] = !admitted }
      }
      await controller.addStateObserver { observedIdentity, state in
        guard observedIdentity == identity else { return }
        // Mint the sequence HERE (publish order on the controller actor);
        // apply on MainActor only if newer than the last applied.
        let seq = sequencer.next()
        Task { @MainActor in
          guard seq > home.lastAppliedStateSeq else { return }
          home.lastAppliedStateSeq = seq
          home.parakeetState = state
          home.parakeetStateUpdatesForTests += 1
          if case .admitted = state {
            home.firstRunByIdentity[observedIdentity] = false
            home.notifyParakeetUsable()
          }
        }
      }
      // First-run flip for EVERY identity (grounded r1 P3): the observer above
      // is Parakeet-filtered for its state mirror, so EG-1's `.admitted` would
      // never flip EG-1's first-run flag and EG-1 events would report
      // first_run=true for the whole process. This dedicated observer flips any
      // identity's flag on admission — idempotent and order-independent (once
      // false it stays false; `attempt_completed` is emitted before `.admitted`,
      // so the fetch-path funnel events still read the true baseline).
      await controller.addStateObserver { observedIdentity, state in
        guard case .admitted = state else { return }
        Task { @MainActor in home.firstRunByIdentity[observedIdentity] = false }
      }
      await controller.addEventObserver { observedIdentity, event in
        Task { @MainActor in
          ModelDeliveryTelemetryBridge.capture(
            event, identity: observedIdentity,
            firstRun: home.firstRunByIdentity[observedIdentity] ?? false)
        }
      }
    }
  }

  /// Record a model's first-run baseline BEFORE its first warm-up (#1363
  /// §16.2). EG-1 shares this home's controller + telemetry bridge, so its
  /// runtime calls this once at construction to seed its own first-run truth;
  /// the shared event observer above then stamps EG-1's `model_delivery.*`
  /// events with EG-1's baseline, never Parakeet's. Idempotent; a later
  /// `.admitted` for the identity flips it false via the state observer.
  func recordFirstRunBaseline(for registration: DeliveryRegistration) async {
    let admitted = await controller.isAdmitted(registration)
    firstRunByIdentity[registration.manifest.identity] = !admitted
  }

  /// Settings-row Cancel (D6 state 11: acknowledgment is instant by design —
  /// the controller's cancel resolves only after the drain).
  func cancelParakeetDownload() {
    guard let identity = parakeetIdentity else { return }
    Task { [weak self] in
      guard let self else { return }
      // #1707 Phase 3 (§3.2, row 17): hold a mutation claim for the FULL
      // cancel-drain.
      _ = await self.engineMutationScope.withClaim(site: "parakeetCancelDownload") {
        // #3546: with an upgrade target the foreground fetch is the
        // coordinator's, so its foreground Cancel owns the drain (no decline).
        if let upgrade = self.parakeetUpgrade, upgrade.hasUpgradeTarget {
          await upgrade.cancelActiveFetch()
        } else {
          _ = await self.controller.cancel(identity)
        }
      }
    }
  }

  // MARK: - #2123: the preview model's own controls

  /// Start, resume or retry the preview model's download — one method, because
  /// from the delivery layer's side those are the same operation and only the
  /// user-facing verb differs (the card decides which word to show).
  ///
  /// **No mutation claim, unlike Parakeet's.** That claim serializes changes to
  /// the ENGINE the heart transcribes with; this model is a display-only limb
  /// that the heart never loads, so taking the claim would let a preview
  /// download block a dictation from switching engines — the limb interfering
  /// with the heart, which is the one thing this feature must never do.
  /// **Honours the Whisper family kill switch** (#2137 cloud review). The
  /// primary Whisper download door guards `handle.isEnabled()` immediately
  /// before `ensureAvailable()` (`WhisperDeliveryWiring.swift`), because
  /// `ensureAvailable` does NOT enforce the flag itself. This door did not, so
  /// with `modelDelivery.whisper.enabled` set false an operator had disabled
  /// the whole family and this path would still start a 270 MB fetch — bypassing
  /// the relaunch-free delivery rollback that flag exists to provide.
  ///
  /// The preview model IS in that family (same `whisper` registration family,
  /// differing by model name), so one flag correctly covers both.
  ///
  /// Adds a guard only to THIS door, because the other two doors already carry
  /// the family's answer and they do not agree with each other:
  ///
  /// - `cancelActiveFetch()` is NOT gated (`DeliveredModelHandle.swift (cancelActiveFetch)`),
  ///   so Cancel stays reachable with the flag off. That is the right shape — a
  ///   kill switch on delivery must not strand a user mid-download with no way
  ///   to stop it, and cancelling starts no network work.
  /// - `remove()` IS gated and returns `false` without touching the controller
  ///   (`DeliveredModelHandle.swift (remove)`). That is deliberate and owned
  ///   there: the flag stands down the WHOLE delivery layer, deletions included
  ///   (EG-1 §16.6 precedent). So with the flag off the user genuinely CANNOT
  ///   remove the model, and the model staying on disk is the intended
  ///   consequence of an operator freezing delivery, not a defect here.
  ///
  /// Do not "fix" that asymmetry from this file. Changing `remove()` would
  /// change a shared primitive the main transcription model also uses, against
  /// its owner's stated intent.
  /// #3735: the preview artifact's replacement record (`WhisperModelMigration`), bound by
  /// `WhisperDeliveryWiring`. Every preview command goes through it and refuses while it is
  /// unbound: a Cancel or Remove that bypassed it would leave the record owed, and the next
  /// launch would download the model again.
  struct PreviewReplacementCommands {
    /// Records owed, then fetches. False when the record could not be read or written.
    let download: @MainActor () async -> Bool
    /// Records declined. False when the record could not be read or written; the caller then
    /// does nothing else.
    let decline: @MainActor () -> Bool
  }

  var previewReplacement: PreviewReplacementCommands?

  /// Bumped by every ACCEPTED Cancel or Remove. A Download press captures it when scheduled
  /// and drops its work if it changed before the work runs, so a Cancel pressed right after
  /// Download is never undone by the queued Download clearing the decline.
  private var previewDownloadIntentEpoch = 0

  private func logPreviewRefusal(_ command: String) {
    Task {
      await AppLogger.shared.log(
        "Preview \(command) refused: the Whisper replacement record is unbound or unwritable",
        level: .info, category: "Delivery")
    }
  }

  /// #4325: what a request for the Universal preview model did. Both Settings pages (dictation's
  /// Live Preview and EnviousMeet's Models tab) ask through `requestPreviewDownload`, so picking
  /// Universal and pressing Download are one door with one answer.
  enum PreviewDownloadRequestOutcome: Equatable {
    /// Already on this Mac; nothing to fetch.
    case alreadyAvailable
    /// A download was scheduled now, or one is already scheduled or transferring.
    case started
    /// A meeting is active; the download starts by itself when it ends (`meetingBecameIdle`).
    case queuedUntilMeetingEnds
    /// Refused before any work (no delivery, unbound record, kill switch off).
    case refused
  }

  /// #4325: what a Remove press for the Universal preview model did.
  enum PreviewRemovalOutcome: Equatable {
    case started
    /// A meeting is active; nothing was recorded, drained or deleted.
    case refusedMeetingActive
    /// No delivery, a removal already running, or the decline record could not be written.
    case refused
  }

  /// #4325: a Universal request made while a meeting was active, waiting for it to end. In memory
  /// only: a quit drops it and the card shows the model as not downloaded on the next launch,
  /// which never starts a download the user cannot see.
  private(set) var previewDownloadQueued = false

  /// #4325: the intent epoch of a download that was scheduled and has not finished. Reserved
  /// SYNCHRONOUSLY before its task exists, so a page that switches back to Apple right after
  /// picking Universal sees the request as pending and cancels it before it records owed or
  /// fetches (Codex grounded review round 2). Cleared only by its own task or an accepted Cancel
  /// or Remove, never by a newer request's.
  private var previewScheduledEpoch: Int?

  /// #4325: whether a meeting is active (recording, stopping, or its final pass running or
  /// queued). Bound by the bootstrapper to `MeetingCoordinator.isMeetingActive`; removal reads it.
  var isMeetingActive: @MainActor () -> Bool = { false }

  private var previewTransferIsActive: Bool {
    switch whisperPreviewState {
    case .preparing, .downloading, .verifying: true
    case .notReady, .admitted, .cancelled, .failed: false
    }
  }

  /// #4325: a Universal download the user asked for has not finished: scheduled, transferring,
  /// or waiting for the meeting to end.
  var previewDownloadIsPending: Bool {
    previewScheduledEpoch != nil || previewTransferIsActive || previewDownloadQueued
  }

  /// #4325: the one door for "the user wants Universal", from picking the card or pressing
  /// Download, on either page. `meetingActive` is passed by the caller so the decision is made on
  /// the same read the page shows.
  @discardableResult
  func requestPreviewDownload(meetingActive: Bool) -> PreviewDownloadRequestOutcome {
    // Deduplicated on OUR scheduled request only, never on a busy delivery state: the launch
    // probe publishes `.preparing` while it checks an incomplete cache and never fetches, so a
    // pick then must still schedule a download (Codex whole-diff review). A fetch already running
    // is joined by the controller's own single flight.
    if meetingActive {
      if whisperPreviewState == .admitted { return .alreadyAvailable }
      if previewScheduledEpoch != nil { return .started }
      previewDownloadQueued = true
      Task {
        await AppLogger.shared.log(
          "PREVIEW_DOWNLOAD queued until meeting ends", level: .info, category: "Delivery")
      }
      return .queuedUntilMeetingEnds
    }
    // Not in a meeting: this request also answers any queued one, so the meeting-ended signal
    // that may arrive next finds nothing left to start (Codex chunk 1 review: queued, then a
    // click, then the idle signal must download once).
    previewDownloadQueued = false
    if whisperPreviewState == .admitted { return .alreadyAvailable }
    if previewScheduledEpoch != nil { return .started }
    return startPreviewDownload() ? .started : .refused
  }

  /// #4325: the meeting is no longer active. Starts each queued request (the Universal preview
  /// model's and, #4355 PR C, the speaker labels model's) exactly once.
  func meetingBecameIdle() {
    if speakerLiveDownloadQueued {
      // Not the user's entry: a replay never clears a recorded Cancel or Remove.
      let outcome = scheduleSpeakerRequest(meetingActive: false)
      Task {
        await AppLogger.shared.log(
          "SPEAKER_LIVE_DOWNLOAD meeting ended, queued request outcome=\(outcome)", level: .info,
          category: "Delivery")
      }
    }
    if previewDownloadQueued {
      let outcome = requestPreviewDownload(meetingActive: false)
      Task {
        await AppLogger.shared.log(
          "PREVIEW_DOWNLOAD meeting ended, queued request outcome=\(outcome)", level: .info,
          category: "Delivery")
      }
    }
    // #4936: after both user queues, so a user's own speaker request wins.
    decideMissingFinalSpeakerModel()
    decideAutomaticEGMDownload()
  }

  /// #4325: a page's Live Preview engine changed. When NEITHER page still wants Universal, a
  /// pending download stops (founder decision 7); when the other page still wants it, it keeps
  /// going.
  func previewChoiceChanged(dictationWantsUniversal: Bool, meetingWantsUniversal: Bool) {
    guard !dictationWantsUniversal, !meetingWantsUniversal, previewDownloadIsPending else { return }
    cancelPreviewDownload()
  }

  /// The last preview Download press was refused, now or once its work ran (no delivery, an
  /// unbound or unwritable replacement record, the kill switch off). Cleared by the next press
  /// that is scheduled, so a retry after the cause is fixed works (#4105: the Live words row says
  /// so instead of showing a Download that did nothing).
  private(set) var previewDownloadRefused = false

  /// Whether the download was scheduled; false when it was refused before any work.
  @discardableResult
  func startPreviewDownload() -> Bool {
    guard let handle = whisperPreviewHandle else {
      previewDownloadRefused = true
      return false
    }
    guard let previewReplacement else {
      logPreviewRefusal("download")
      previewDownloadRefused = true
      return false
    }
    guard handle.isEnabled() else {
      // Logged rather than silent: a Download button that does nothing is
      // otherwise indistinguishable from a broken one, and the flag is remote,
      // so whoever debugs this will not know it was set.
      Task {
        await AppLogger.shared.log(
          "Preview download refused: the whisper delivery kill switch is off "
            + "(modelDelivery.whisper.enabled = false)",
          level: .info, category: "Delivery")
      }
      previewDownloadRefused = true
      return false
    }
    previewDownloadRefused = false
    let epoch = previewDownloadIntentEpoch
    previewScheduledEpoch = epoch
    previewDownloadTaskForTests = Task { [weak self] in
      guard let self else { return }
      defer { if self.previewScheduledEpoch == epoch { self.previewScheduledEpoch = nil } }
      guard self.previewDownloadIntentEpoch == epoch else { return }
      if await previewReplacement.download() == false {
        self.logPreviewRefusal("download")
        self.previewDownloadRefused = true
      }
    }
    return true
  }

  /// #4325: sets the preview mirror the way the delivery observer does, for tests that need a
  /// state the fake commands cannot produce (admitted). Call after the launch probe finished.
  package func applyPreviewStateForTests(_ state: DeliveryState) {
    whisperPreviewState = state
  }

  /// The last Download press's work, so a test can wait for it to end.
  package private(set) var previewDownloadTaskForTests: Task<Void, Never>?

  /// Called BEFORE the preview model's files are deleted, so whoever holds the
  /// loaded model can let go of it first.
  ///
  /// **Unlinking an open file does not reclaim its blocks.** macOS lets the
  /// delete succeed while a mapping is alive, and the space only returns when the
  /// last handle closes — so deleting under a loaded engine frees nothing until
  /// something drops it, and nothing would, if the user never records again.
  /// Reclaiming the disk is the entire point of this control, so the release is
  /// part of removal rather than a consequence of it.
  /// Awaited before the files are deleted, and its completion is the promise that
  /// nothing still holds the model. Async on purpose: a synchronous hook can only
  /// REQUEST a release, and a live session owns the engine until its own
  /// asynchronous teardown finishes.
  var drainPreviewHoldersBeforeRemoval: (() async -> Void)?

  /// Called once the files are gone, so previews can run again.
  var previewRemovalDidFinish: (() -> Void)?

  /// Delete the preview model and reclaim its ~270 MB.
  ///
  /// The controller's `remove` is already thorough and ordered correctly: it
  /// cancels anything in flight, deletes the admission MARKER FIRST so
  /// `isAdmitted()` goes false immediately, then the component roots, then
  /// staging. Nothing here re-implements that.
  ///
  /// **Two earlier versions of this comment were wrong, and the second was worse
  /// than the first, so the reasoning is recorded rather than the conclusion.**
  ///
  /// First it claimed the next recording would release the cached engine via
  /// `modelNotInstalled`. The bound is real — every recording resolves before it
  /// can reuse a cached engine, and the blocked path releases on ANY refusal —
  /// but naming one reason was wrong: the resolver checks heart contention FIRST,
  /// so a recording starting while the transcription engine streams refuses with
  /// `heartIsStreaming` instead.
  ///
  /// Then it claimed the disk space returns immediately. It does not. Unlinking
  /// a file that is open or memory-mapped succeeds, but its BLOCKS are not
  /// reclaimed until the last handle closes — and "the next recording" may never
  /// come, so a user who removes the model and stops using the app would free
  /// nothing at all. Reclaiming space is the whole point of this control, so it
  /// cannot depend on a later event.
  ///
  /// Hence `drainPreviewHoldersBeforeRemoval`, AWAITED before the delete: every
  /// holder lets go, then the files go. Awaited rather than merely called,
  /// because a synchronous hook can only request a release — a live session owns
  /// its engine until its own asynchronous teardown completes.
  /// The order removal actually executed in, for tests.
  ///
  /// A seam because the ORDER is the contract and nothing else can observe it.
  /// Asserting that removal "finished after the drain" stays green with the
  /// delete moved first, since the finish callback trails both either way —
  /// cloud review demonstrated exactly that against an earlier test of mine.
  package private(set) var removalStepsForTests: [String] = []

  /// The removal in flight, so a second press joins nothing rather than starting
  /// a competing delete.
  private var removalTask: Task<Void, Never>?

  /// The actual deletion, replaceable by tests.
  ///
  /// **Because the registration points at the REAL Application Support
  /// directory.** `manifestBundle` redirects only where manifests are READ from;
  /// the install root and the shared admission metadata are the user's own. A
  /// test that calls the real removal therefore deletes a developer's installed
  /// preview model when the suite runs — which is why the observer test above
  /// deliberately uses a non-destructive trigger, and why the removal tests must
  /// substitute this. Cloud review caught the regression.
  package var deletePreviewModelOverrideForTests: (() async -> Void)?

  @discardableResult
  func removePreviewModel() -> PreviewRemovalOutcome {
    // #4325: refused while a meeting is active, BEFORE the decline record or any other change,
    // from either page: removal would stop the meeting's live words mid-recording.
    guard !isMeetingActive() else {
      Task {
        await AppLogger.shared.log(
          "Preview removal refused: a meeting is active", level: .info, category: "Delivery")
      }
      return .refusedMeetingActive
    }
    guard let handle = whisperPreviewHandle else { return .refused }
    // **Single-flight the WHOLE operation, not just the drain.** Guarding only
    // the coordinator's drain let two presses share it and then run two deletes
    // and two finish callbacks — and one finish lifts the suppression while the
    // other removal is still going, reopening the window it exists to close.
    // The button stays on screen throughout, so a second press is ordinary.
    guard removalTask == nil else { return .refused }
    // #3735: the decline is recorded BEFORE anything is drained or deleted, and a failed
    // record refuses the whole removal, so the next launch never fetches a model the user
    // removed.
    guard let previewReplacement, previewReplacement.decline() else {
      logPreviewRefusal("removal")
      return .refused
    }
    previewDownloadQueued = false
    previewScheduledEpoch = nil
    previewDownloadIntentEpoch += 1
    removalStepsForTests = []
    let task = Task { [weak self] in
      // AWAIT the drain, do not merely request it. Every holder must be gone
      // before the unlink, or the blocks stay allocated behind an open mapping.
      await self?.drainPreviewHoldersBeforeRemoval?()
      self?.removalStepsForTests.append("drain")
      if let substitute = self?.deletePreviewModelOverrideForTests {
        await substitute()
      } else if await handle.remove() == false {
        // `remove()` refuses when the family kill switch is off and deletes
        // nothing (`DeliveredModelHandle.swift (remove)`, deliberate). Logged for
        // the same reason the download refusal is: the flag is set remotely, so
        // whoever reads the "Remove does nothing" report cannot otherwise tell a
        // stood-down delivery layer from a broken button.
        //
        // KNOWN LIMIT, deliberately not widened here: the user still sees no
        // explanation, only a Remove that leaves the model in place. Surfacing
        // one needs new user-facing copy and a new card state, which is a
        // product decision rather than a review fix.
        self?.removalStepsForTests.append("refused")
        await AppLogger.shared.log(
          "Preview removal deleted nothing: the whisper delivery kill switch "
            + "is off (modelDelivery.whisper.enabled = false)",
          level: .info, category: "Delivery")
      }
      self?.removalStepsForTests.append("delete")
      // Only now may a preview run again: until the marker is deleted, a
      // resolution would still read the model as admitted.
      //
      // Runs UNCONDITIONALLY, including on the refusal above, and that is not an
      // oversight. This signal means "no longer removing", never "removal
      // succeeded" — it clears `isRemovingModel` in the coordinator. Skipping it
      // on a refusal would leave that suppression latched forever and kill Live
      // Preview for the rest of the launch, trading a model that will not delete
      // for a feature that will not run.
      self?.previewRemovalDidFinish?()
      self?.removalStepsForTests.append("finish")
      self?.removalTask = nil
    }
    removalTask = task
    return .started
  }

  /// Stop a download in flight. Safe when nothing is running: the controller
  /// reports `nothingToCancel` and no state moves.
  func cancelPreviewDownload() {
    guard let handle = whisperPreviewHandle else { return }
    // #3735: recorded first, so the next launch does not restart a cancelled download.
    guard let previewReplacement, previewReplacement.decline() else {
      logPreviewRefusal("cancel")
      return
    }
    // #4325: only after the decline is recorded, so a refused Cancel leaves the request as it was.
    previewDownloadQueued = false
    previewScheduledEpoch = nil
    previewDownloadIntentEpoch += 1
    Task { await handle.cancelActiveFetch() }
  }

  // MARK: - #4355 PR C: the live speaker model (speaker labels)

  /// Nil when the bundled manifest failed to load (or storage is unavailable): the Speaker labels
  /// card then says it is unavailable in this build and nothing can download it.
  private(set) var speakerLiveHandle: DeliveredModelHandle?
  private(set) var speakerLiveRegistration: DeliveryRegistration?
  private(set) var speakerFinalHandle: DeliveredModelHandle?
  private(set) var speakerFinalRegistration: DeliveryRegistration?

  /// Observable mirror of the speaker model's delivery state, kept here (not on the card) so a
  /// download survives Settings closing. Its own apply guard, for the reason
  /// `lastAppliedPreviewStateSeq` gives.
  private(set) var speakerLiveState: DeliveryState = .notReady
  private var lastAppliedSpeakerLiveStateSeq: UInt64 = 0
  private let publishedSpeakerLiveSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  private(set) var speakerFinalState: DeliveryState = .notReady
  private var lastAppliedSpeakerFinalStateSeq: UInt64 = 0
  private let publishedSpeakerFinalSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  private var speakerLiveLaunchProbeTaskDone = false
  private var speakerFinalLaunchProbeTaskDone = false
  /// Both launch probes ended and their published states are applied here, so "missing" is real
  /// and not "not read yet" (#4936 decides on it).
  private var speakerLaunchProbesDidFinish = false
  var onSpeakerLaunchProbesFinished: (@MainActor () -> Void)? {
    didSet { if speakerLaunchProbesDidFinish { onSpeakerLaunchProbesFinished?() } }
  }

  private func markSpeakerLiveLaunchProbeDone() {
    speakerLiveLaunchProbeTaskDone = true
    maybeFinishSpeakerLaunchProbes()
  }

  private func markSpeakerFinalLaunchProbeDone() {
    speakerFinalLaunchProbeTaskDone = true
    maybeFinishSpeakerLaunchProbes()
  }

  private func maybeFinishSpeakerLaunchProbes() {
    guard !speakerLaunchProbesDidFinish,
      speakerLiveLaunchProbeTaskDone,
      speakerFinalLaunchProbeTaskDone,
      lastAppliedSpeakerLiveStateSeq >= publishedSpeakerLiveSeq.withLock({ $0 }),
      lastAppliedSpeakerFinalStateSeq >= publishedSpeakerFinalSeq.withLock({ $0 })
    else { return }
    speakerLaunchProbesDidFinish = true
    decideMissingFinalSpeakerModel()
    onSpeakerLaunchProbesFinished?()
  }

  /// The download size the card shows, from the bundled manifest.
  var speakerLiveDownloadBytes: Int64? {
    speakerLiveRegistration?.manifest.files.reduce(0) { $0 + $1.sizeBytes }
  }

  /// Missing components only: a working low install is not offered as another download.
  var speakerModelsDownloadBytes: Int64? {
    guard speakerLiveRegistration != nil else { return nil }
    return (speakerLiveState == .admitted ? 0 : speakerLiveDownloadBytes ?? 0)
      + (speakerFinalState == .admitted ? 0 : speakerFinalRegistration?.manifest.totalBytes ?? 0)
  }

  private func attachSpeakerLiveObserver(identity: ModelIdentity, finished: Bool = false) async {
    let home = self
    let sequencer = DeliveryStateSequencer()
    await controller.addStateObserver { observedIdentity, state in
      guard observedIdentity == identity else { return }
      let seq = sequencer.next()
      if finished {
        home.publishedSpeakerFinalSeq.withLock { $0 = max($0, seq) }
      } else {
        home.publishedSpeakerLiveSeq.withLock { $0 = max($0, seq) }
      }
      Task { @MainActor in
        if finished {
          guard seq > home.lastAppliedSpeakerFinalStateSeq else { return }
          home.lastAppliedSpeakerFinalStateSeq = seq
          home.applySpeakerFinalState(state)
          home.maybeFinishSpeakerLaunchProbes()
          return
        }
        guard seq > home.lastAppliedSpeakerLiveStateSeq else { return }
        home.lastAppliedSpeakerLiveStateSeq = seq
        home.applySpeakerLiveState(state)
        home.maybeFinishSpeakerLaunchProbes()
      }
    }
  }

  private func applySpeakerLiveState(_ state: DeliveryState) {
    speakerLiveState = state
    cancelStaleSpeakerLiveTransfer(on: state)
  }

  private func applySpeakerFinalState(_ state: DeliveryState) {
    speakerFinalState = state
    cancelStaleSpeakerLiveTransfer(on: state)
  }

  /// Applies a state as the delivery observer does, for tests that need one the fake fetch
  /// cannot produce.
  package func applySpeakerLiveStateForTests(_ state: DeliveryState) {
    applySpeakerLiveState(state)
  }

  package func applySpeakerFinalStateForTests(_ state: DeliveryState) {
    applySpeakerFinalState(state)
  }

  // The handoffs of this door, in order, and what orders each one (enumerated after two review
  // rounds on the same class):
  // 1. Request -> scheduled task: the scheduled epoch is reserved synchronously; a Cancel or
  //    Remove before the task runs bumps the intent epoch and the task does nothing.
  // 2. Scheduled task -> controller door: the task first waits for every cancellation already
  //    sent (`speakerLivePendingCancel`), then re-checks its epoch, so a cancellation sent before
  //    a retry always reaches the controller before the retry does.
  // 3. Inside the door, before the controller registered the attempt: a Cancel's controller call
  //    can find nothing. When that attempt then shows a transfer state, it is cancelled here, but
  //    only while no newer request is scheduled and no cancellation is still running. A newer
  //    request wants the download and joins that attempt instead.
  // 4. Attempt registered: Cancel drains it (`cancelActiveFetch` returns after the drain).
  // 5. Remove: requests are refused while it runs; the shared removal stops any attempt.

  /// Stops an attempt whose request was cancelled before the controller registered it (handoff 3).
  private func cancelStaleSpeakerLiveTransfer(on state: DeliveryState) {
    guard speakerLiveFetchIsStale else { return }
    // Check only the incoming update so an unrelated handle's `.notReady` replay cannot fire a
    // second cancel from the other handle's transfer state (#4540).
    switch state {
    case .preparing, .downloading, .verifying:
      if speakerLiveCancelRunning {
        speakerLiveStaleTransferSeen = true
      } else {
        cancelSpeakerLiveTransfer()
      }
    case .notReady, .admitted, .cancelled, .failed: break
    }
  }

  /// A cancelled request is still inside the fetch door and no newer one is scheduled.
  private var speakerLiveFetchIsStale: Bool {
    guard let epoch = speakerLiveFetchEpoch else { return false }
    return epoch != speakerLiveIntentEpoch && speakerLiveScheduledEpoch == nil
  }

  /// Sends one cancellation, after any earlier one. A later request waits for it (handoff 2).
  ///
  /// #4936: the stop takes no main-actor turn between the press and the controller. On a Mac whose
  /// main thread was busy drawing, a stop that came back to the main actor between the two halves
  /// reached the transfer after it had finished.
  private func cancelSpeakerLiveTransfer() {
    speakerLiveCancelRequestsForTests += 1
    speakerLiveCancelSerial += 1
    let serial = speakerLiveCancelSerial
    let previous = speakerLivePendingCancel
    speakerLiveCancelRunning = true
    if let substitute = speakerLiveCancelOverrideForTests {
      speakerLivePendingCancel = Task { [weak self] in
        await previous?.value
        await substitute()
        self?.speakerLiveCancelFinished(serial)
      }
      return
    }
    let controller = controller
    let identities = [speakerLiveRegistration, speakerFinalRegistration].compactMap {
      $0?.manifest.identity
    }
    speakerLivePendingCancel = Task.detached(priority: .userInitiated) { [weak self] in
      await previous?.value
      for identity in identities { _ = await controller.cancel(identity) }
      await self?.speakerLiveCancelFinished(serial)
    }
  }

  private func speakerLiveCancelFinished(_ serial: Int) {
    guard speakerLiveCancelSerial == serial else { return }
    speakerLiveCancelRunning = false
    // A transfer that showed up while this cancellation ran may have registered behind it.
    guard speakerLiveStaleTransferSeen else { return }
    speakerLiveStaleTransferSeen = false
    if speakerLiveFetchIsStale { cancelSpeakerLiveTransfer() }
  }

  /// What a request for the speaker labels model did (the `requestPreviewDownload` shape).
  enum LiveSpeakerModelRequestOutcome: Equatable {
    case alreadyAvailable
    /// Scheduled now, or one is already scheduled or transferring.
    case started
    /// A meeting is active; the download starts by itself when it ends (`meetingBecameIdle`).
    case queuedUntilMeetingEnds
    /// Refused before any work (not in this build, or the delivery kill switch is off).
    case refused
  }

  enum LiveSpeakerModelRemovalOutcome: Equatable {
    case started
    /// A meeting is active; nothing was drained or deleted.
    case refusedMeetingActive
    /// Not in this build, or a removal is already running.
    case refused
  }

  /// A user's request made during a meeting, waiting for it to end. In memory only: a quit drops
  /// it. The automatic start (#4936) never queues here; it decides again when the meeting ends,
  /// and each launch decides for itself.
  private(set) var speakerLiveDownloadQueued = false
  /// The intent epoch of a scheduled download that has not finished; reserved synchronously so a
  /// Cancel pressed right after Download stops it before it fetches.
  private var speakerLiveScheduledEpoch: Int?
  /// Bumped by every Cancel and Remove; a scheduled download whose epoch moved does nothing.
  private var speakerLiveIntentEpoch = 0
  /// The epoch of the request now inside the controller's fetch door (nil when none).
  private var speakerLiveFetchEpoch: Int?
  /// The last cancellation sent; each new one and each new download waits for it.
  private var speakerLivePendingCancel: Task<Void, Never>?
  private var speakerLiveCancelSerial = 0
  /// A cancellation has been sent and has not finished.
  private var speakerLiveCancelRunning = false
  /// A cancelled request's transfer published a state while a cancellation was running.
  private var speakerLiveStaleTransferSeen = false
  package var speakerLivePendingCancelForTests: Task<Void, Never>? { speakerLivePendingCancel }
  /// The last request was refused (kill switch off). Cleared by the next scheduled request.
  private(set) var speakerLiveDownloadRefused = false
  package private(set) var speakerLiveDownloadTaskForTests: Task<Void, Never>?
  /// Replaces the network fetch in tests (the registration points at a temporary folder, and a
  /// test must not download 199 MB).
  package var speakerLiveFetchOverrideForTests: (() async -> Void)?
  /// A second controlled transfer when a test exercises the handoff between the pair.
  package var speakerFinalFetchOverrideForTests: (() async -> Void)?
  /// Replaces the controller cancel in tests, so the handoff-window repair is observable.
  package var speakerLiveCancelOverrideForTests: (() async -> Void)?
  /// Cancel requests sent to the controller (counted when decided, before the cancel runs).
  package private(set) var speakerLiveCancelRequestsForTests = 0
  /// Replaces the admission-marker read in tests (the temporary folder is never admitted).
  package var speakerLiveAdmittedOverrideForTests: (() async -> Bool)?

  /// #4355 PR C: the one door for "the user wants speaker labels", from setup's last step and the
  /// Models card. A download already running continues through a meeting; a request made during
  /// one waits for it to end. A live model that arrives during a meeting is first used by the next
  /// one (the meeting reads the admitted folder once, at its start); the final pass uses what is
  /// admitted when that pass starts.
  ///
  /// #4936: the user's entry. An accepted request clears a recorded Cancel or Remove; one refused
  /// at once (not in this build, a removal running, the kill switch) changes nothing.
  @discardableResult
  func requestLiveSpeakerModel(meetingActive: Bool) -> LiveSpeakerModelRequestOutcome {
    let outcome = scheduleSpeakerRequest(meetingActive: meetingActive)
    if outcome != .refused { finalSpeakerModelDeclined = false }
    return outcome
  }

  private func scheduleSpeakerRequest(meetingActive: Bool) -> LiveSpeakerModelRequestOutcome {
    guard speakerLiveHandle != nil else {
      speakerLiveDownloadRefused = true
      return .refused
    }
    // A removal in flight owns the files until it finishes; a press then is a no-op.
    guard speakerLiveRemovalTask == nil else { return .refused }
    if speakerLiveState == .admitted,
      speakerFinalHandle == nil || speakerFinalState == .admitted
    {
      if !meetingActive { speakerLiveDownloadQueued = false }
      return .alreadyAvailable
    }
    if speakerLiveScheduledEpoch != nil { return .started }
    if meetingActive {
      speakerLiveDownloadQueued = true
      Task {
        await AppLogger.shared.log(
          "SPEAKER_LIVE_DOWNLOAD queued until meeting ends", level: .info, category: "Delivery")
      }
      return .queuedUntilMeetingEnds
    }
    // Not in a meeting: this request also answers a queued one, so the idle signal that may come
    // next finds nothing left to start.
    speakerLiveDownloadQueued = false
    return startSpeakerLiveDownload() ? .started : .refused
  }

  // MARK: - #4936: the missing Finished calls model, by itself

  /// Set by the bootstrapper once `isMeetingActive` is bound: EnviousMeet setup is done.
  private var isMeetingSetUp: (@MainActor () -> Bool)?
  /// This launch made its decision (a hold too). A decision put off by a meeting is not made.
  private var finalSpeakerModelDecided = false

  /// The user's Cancel or Remove of speaker labels, kept until an accepted press. Beside the kill
  /// switch, in the store both builds share, because they share the model files too.
  private var finalSpeakerModelDeclined: Bool {
    get { speakerDefaults.bool(forKey: Self.finalSpeakerModelDeclinedKey) }
    set {
      if newValue {
        speakerDefaults.set(true, forKey: Self.finalSpeakerModelDeclinedKey)
      } else {
        speakerDefaults.removeObject(forKey: Self.finalSpeakerModelDeclinedKey)
      }
    }
  }
  package static let finalSpeakerModelDeclinedKey = DeliveryFlags.key(
    "automaticDeclined", family: .speakerLive)
  private var speakerDefaults: UserDefaults { checkerDeliveryDefaults ?? SettingsDefaults.store }

  /// Downloads the Finished calls model by itself when this Mac has the live half and lacks it
  /// (`SpeakerFinalFetchPolicy`). At most one handoff per launch; a failed one waits for the next
  /// launch. Decided when both launch probes have finished.
  func startMissingFinalSpeakerModel(isSetUp: @escaping @MainActor () -> Bool) {
    isMeetingSetUp = isSetUp
    decideMissingFinalSpeakerModel()
  }

  private func decideMissingFinalSpeakerModel() {
    guard let isMeetingSetUp, speakerLaunchProbesDidFinish, !finalSpeakerModelDecided else {
      return
    }
    guard !isMeetingActive() else {
      logFinalSpeakerModel("wait reason=meeting")
      return
    }
    finalSpeakerModelDecided = true
    let decision = SpeakerFinalFetchPolicy.decide(
      .init(
        inThisBuild: speakerFinalHandle != nil, meetingSetUp: isMeetingSetUp(),
        liveState: speakerLiveState, killSwitchOn: speakerFinalHandle?.isEnabled() ?? false,
        declined: finalSpeakerModelDeclined,
        requestBusy: speakerLiveDownloadQueued || speakerLiveScheduledEpoch != nil
          || speakerLiveRemovalTask != nil,
        finalState: speakerFinalState))
    switch decision {
    case .hold(let reason): logFinalSpeakerModel("hold reason=\(reason.rawValue)")
    case .start:
      logFinalSpeakerModel("start")
      _ = startSpeakerLiveDownload(finalOnly: true)
    }
  }

  private func logFinalSpeakerModel(_ decision: String) {
    Task {
      await AppLogger.shared.log(
        "SPEAKER_LIVE_DOWNLOAD automatic finished-calls decision=\(decision)", level: .info,
        category: "Delivery")
    }
  }

  /// The automatic request's last look, right before the final fetch: a meeting puts the decision
  /// off; the kill switch or a "no" from the other build ends it. Nothing is shown on the card.
  private func automaticFinalFetchMayBegin(_ final: DeliveredModelHandle) -> Bool {
    if isMeetingActive() {
      finalSpeakerModelDecided = false
      logFinalSpeakerModel("wait reason=meeting")
      return false
    }
    guard final.isEnabled() else {
      logFinalSpeakerModel("hold reason=killSwitchOff")
      return false
    }
    guard !finalSpeakerModelDeclined else {
      logFinalSpeakerModel("hold reason=declined")
      return false
    }
    return true
  }

  /// `finalOnly` is the automatic request: it never asks for the live half.
  private func startSpeakerLiveDownload(finalOnly: Bool = false) -> Bool {
    guard let handle = speakerLiveHandle else { return false }
    // The automatic request checks the kill switch at its handoff and shows nothing on the card.
    guard finalOnly || handle.isEnabled() else {
      Task {
        await AppLogger.shared.log(
          "Speaker labels download refused: the speaker_live delivery kill switch is off "
            + "(modelDelivery.speaker_live.enabled = false)",
          level: .info, category: "Delivery")
      }
      speakerLiveDownloadRefused = true
      return false
    }
    if !finalOnly { speakerLiveDownloadRefused = false }
    let epoch = speakerLiveIntentEpoch
    speakerLiveScheduledEpoch = epoch
    speakerLiveDownloadTaskForTests = Task { [weak self] in
      guard let self else { return }
      defer { if self.speakerLiveScheduledEpoch == epoch { self.speakerLiveScheduledEpoch = nil } }
      guard self.speakerLiveIntentEpoch == epoch else { return }
      // Every cancellation sent before this request reaches the controller first.
      await self.speakerLivePendingCancel?.value
      guard self.speakerLiveIntentEpoch == epoch else { return }
      self.speakerLiveFetchEpoch = epoch
      defer { if self.speakerLiveFetchEpoch == epoch { self.speakerLiveFetchEpoch = nil } }
      if finalOnly {
        guard let final = self.speakerFinalHandle, self.automaticFinalFetchMayBegin(final) else {
          return
        }
        if let fetch = self.speakerFinalFetchOverrideForTests {
          await fetch()
        } else if self.speakerLiveFetchOverrideForTests == nil {
          // A fixture that replaces the live transfer never reaches the network here either.
          _ = await final.ensureAvailable()
        }
        return
      }
      if let fetch = self.speakerLiveFetchOverrideForTests {
        await fetch()
        // Existing single-transfer fixtures replace the whole request. Paired fixtures opt in
        // to observing the second handoff without ever reaching the network.
        guard self.speakerFinalFetchOverrideForTests != nil else { return }
      } else {
        let outcome = await handle.ensureAvailable()
        guard case .admitted = outcome, self.speakerLiveIntentEpoch == epoch else { return }
      }
      guard self.speakerLiveIntentEpoch == epoch else { return }
      guard let final = self.speakerFinalHandle else { return }
      guard final.isEnabled() else {
        self.speakerLiveDownloadRefused = true
        return
      }
      if let fetch = self.speakerFinalFetchOverrideForTests {
        await fetch()
      } else {
        _ = await final.ensureAvailable()
      }
    }
    return true
  }

  /// Cancel: clears a queued or scheduled request and stops a transfer in flight (resumable
  /// partials stay). Ungated by the kill switch, like every delivery Cancel.
  /// #4936: recorded first, so a later launch never restarts what the user stopped.
  func cancelLiveSpeakerModelDownload() {
    finalSpeakerModelDeclined = true
    speakerLiveDownloadQueued = false
    speakerLiveScheduledEpoch = nil
    speakerLiveIntentEpoch += 1
    cancelSpeakerLiveTransfer()
  }

  /// Awaited before the files are deleted: the speaker labels check must have released the model
  /// (an open mapping keeps the blocks allocated). Set by the bootstrapper to
  /// `MeetingSpeakerLabelsModel.releaseForRemoval`.
  var drainLiveSpeakerHoldersBeforeRemoval: (() async -> Void)?
  private var speakerLiveRemovalTask: Task<Void, Never>?
  package private(set) var speakerLiveRemovalStepsForTests: [String] = []
  package var speakerLiveRemovalTaskForTests: Task<Void, Never>? { speakerLiveRemovalTask }
  package var deleteSpeakerLiveModelOverrideForTests: (() async -> Bool)?

  /// Remove: refused while a meeting is active, before any change. Otherwise the queued request is
  /// cleared, the check releases the model, then the shared delivery removal deletes the files
  /// (it also stops a transfer in flight). Single flight.
  @discardableResult
  func removeLiveSpeakerModel() -> LiveSpeakerModelRemovalOutcome {
    guard !isMeetingActive() else {
      Task {
        await AppLogger.shared.log(
          "Speaker labels removal refused: a meeting is active", level: .info, category: "Delivery")
      }
      return .refusedMeetingActive
    }
    guard let handle = speakerLiveHandle, speakerLiveRemovalTask == nil else { return .refused }
    // #4936: recorded first; the user's no stands even if the deletion is then refused or fails.
    finalSpeakerModelDeclined = true
    speakerLiveDownloadQueued = false
    speakerLiveScheduledEpoch = nil
    speakerLiveIntentEpoch += 1
    speakerLiveRemovalStepsForTests = []
    speakerLiveRemovalTask = Task { [weak self] in
      await self?.drainLiveSpeakerHoldersBeforeRemoval?()
      self?.speakerLiveRemovalStepsForTests.append("drain")
      let removed: Bool
      if let substitute = self?.deleteSpeakerLiveModelOverrideForTests {
        removed = await substitute()
      } else {
        // False only when the kill switch is off (`DeliveredModelHandle.remove`, deliberate).
        let liveRemoved = await handle.remove()
        let finalRemoved = await self?.speakerFinalHandle?.remove() ?? true
        removed = liveRemoved && finalRemoved
      }
      self?.speakerLiveRemovalStepsForTests.append(removed ? "delete" : "refused")
      self?.speakerLiveRemovalTask = nil
    }
    return .started
  }

  /// The admitted speaker model folder, or nil. Reads the admission marker; never fetches.
  /// Read once when a meeting starts, so a model admitted mid-meeting waits for the next one.
  /// Nil for the whole of an accepted removal (checked again after the suspended read), so no
  /// check or meeting loads files that are being deleted.
  func admittedLiveSpeakerModelDirectory() async -> URL? {
    guard let handle = speakerLiveHandle, let registration = speakerLiveRegistration,
      speakerLiveRemovalTask == nil
    else { return nil }
    let admitted: Bool
    if let substitute = speakerLiveAdmittedOverrideForTests {
      admitted = await substitute()
    } else {
      admitted = await handle.isAdmitted()
    }
    guard admitted, speakerLiveRemovalTask == nil else { return nil }
    return registration.installDirectory
  }

  func admittedFinalSpeakerModelDirectory() async -> URL? {
    guard let handle = speakerFinalHandle, let registration = speakerFinalRegistration,
      speakerLiveRemovalTask == nil
    else { return nil }
    let admitted = await handle.isAdmitted()
    guard admitted, speakerLiveRemovalTask == nil else { return nil }
    return registration.installDirectory
  }

  /// A byte-use scope, not a runtime loader. Call inside the labeler-owned worker for final
  /// analysis so waiting for this claim is included in that worker's deadline and cancellation.
  func withSpeakerModelUse<T: Sendable>(
    finished: Bool, work: @Sendable (URL) async throws -> T
  ) async throws -> T? {
    let handle = finished ? speakerFinalHandle : speakerLiveHandle
    let registration = finished ? speakerFinalRegistration : speakerLiveRegistration
    guard let handle, let registration, speakerLiveRemovalTask == nil else { return nil }
    let gate = controller.meetingModelUseGate
    let key = MeetingModelUseGate.key(forInstallDirectory: registration.installDirectory)
    try await gate.beginUse(key)
    do {
      let admitted = await handle.isAdmitted()
      guard admitted, speakerLiveRemovalTask == nil else {
        await gate.endUse(key)
        return nil
      }
      try Task.checkCancellation()
      let result = try await work(registration.installDirectory)
      await gate.endUse(key)
      return result
    } catch {
      await gate.endUse(key)
      throw error
    }
  }

  // MARK: - #4443: EG-M meeting summary model

  private(set) var egmHandle: DeliveredModelHandle?
  private(set) var egmRegistration: DeliveryRegistration?
  private(set) var egmState: DeliveryState = .notReady

  /// Render-test seam (#4443): sets the observable EG-M state without a running transfer.
  // periphery:ignore - render-test seam (#4443): SettingsMapRenderingTests stages EG-M states
  func applyEGMStateForTesting(_ state: DeliveryState) {
    lastAppliedEGMStateSeq = .max
    applyEGMState(state)
  }
  var egmDirectory: URL? { egmRegistration?.installDirectory }

  private var lastAppliedEGMStateSeq: UInt64 = 0
  private let publishedEGMSeq = OSAllocatedUnfairLock<UInt64>(initialState: 0)
  private var egmLaunchProbeTaskDone = false
  private(set) var egmLaunchProbeDidFinish = false
  var onEGMLaunchProbeFinished: (@MainActor () -> Void)? {
    didSet { if egmLaunchProbeDidFinish { onEGMLaunchProbeFinished?() } }
  }
  /// Fired when `egmState` transitions to `.admitted`, so owed meeting summaries resume automatically.
  var onEGMAdmitted: (@MainActor () -> Void)?
  /// Fired on any `egmState` update so `PolishSetupMonitor` refreshes readiness.
  var onEGMStateChanged: (@MainActor () -> Void)?
  /// Awaited before deleting EG-M files so active summary attempts and child processes exit first.
  var drainEGMHoldersBeforeRemoval: (() async -> Bool)?

  private var isEGMSetUp: (@MainActor () -> Bool)?
  private var isEGMSummaryProviderSelected: (@MainActor () -> Bool)?
  private var egmAutoAttemptDecidedThisLaunch = false
  private var egmScheduledEpoch: Int?
  private var egmIntentEpoch = 0
  private var egmFetchEpoch: Int?
  private var egmPendingCancel: Task<Void, Never>?
  private var egmCancelSerial = 0
  private var egmCancelRunning = false
  private var egmStaleTransferSeen = false
  private var egmRemovalTask: Task<Void, Never>?
  var isRemovingEGM: Bool { egmRemovalTask != nil }
  private(set) var egmDownloadRefused = false
  private(set) var egmRemovalFailed = false

  package static let egmAutomaticDeclinedKey = DeliveryFlags.key("automaticDeclined", family: .egM)
  private var egmDefaults: UserDefaults { checkerDeliveryDefaults ?? SettingsDefaults.store }
  private var egmAutomaticDeclined: Bool {
    get { egmDefaults.bool(forKey: Self.egmAutomaticDeclinedKey) }
    set {
      if newValue {
        egmDefaults.set(true, forKey: Self.egmAutomaticDeclinedKey)
      } else {
        egmDefaults.removeObject(forKey: Self.egmAutomaticDeclinedKey)
      }
    }
  }

  /// True when EG-M is actively downloading/preparing/verifying or is queued for automatic
  /// background download (so owed meeting summaries stay pending instead of failing).
  var isEGMWaitingForDownload: Bool {
    if egmScheduledEpoch != nil { return true }
    switch egmState {
    case .preparing, .downloading, .verifying:
      return true
    case .admitted, .cancelled:
      return false
    case .notReady, .failed:
      guard let handle = egmHandle, handle.isEnabled(), !egmAutomaticDeclined else {
        return false
      }
      return !egmAutoAttemptDecidedThisLaunch
    }
  }

  private func markEGMLaunchProbeDone() {
    egmLaunchProbeTaskDone = true
    maybeFinishEGMLaunchProbe()
  }

  private func maybeFinishEGMLaunchProbe() {
    guard !egmLaunchProbeDidFinish,
      egmLaunchProbeTaskDone,
      lastAppliedEGMStateSeq >= publishedEGMSeq.withLock({ $0 })
    else { return }
    egmLaunchProbeDidFinish = true
    decideAutomaticEGMDownload()
    onEGMLaunchProbeFinished?()
  }

  private func attachEGMObserver(identity: ModelIdentity) async {
    let home = self
    let sequencer = DeliveryStateSequencer()
    await controller.addStateObserver { observedIdentity, state in
      guard observedIdentity == identity else { return }
      let seq = sequencer.next()
      home.publishedEGMSeq.withLock { $0 = max($0, seq) }
      Task { @MainActor in
        guard seq > home.lastAppliedEGMStateSeq else { return }
        home.lastAppliedEGMStateSeq = seq
        home.applyEGMState(state)
        home.maybeFinishEGMLaunchProbe()
      }
    }
  }

  private func applyEGMState(_ state: DeliveryState) {
    let previous = egmState
    egmState = state
    switch state {
    case .notReady, .preparing, .downloading, .verifying, .admitted:
      egmRemovalFailed = false
    case .cancelled, .failed:
      break
    }
    cancelStaleEGMTransfer(on: state)
    onEGMStateChanged?()
    if state == .admitted, previous != .admitted {
      onEGMAdmitted?()
    }
  }

  private func cancelStaleEGMTransfer(on state: DeliveryState) {
    guard egmFetchIsStale else { return }
    switch state {
    case .preparing, .downloading, .verifying:
      if egmCancelRunning {
        egmStaleTransferSeen = true
      } else {
        cancelEGMTransfer()
      }
    case .notReady, .admitted, .cancelled, .failed:
      break
    }
  }

  private var egmFetchIsStale: Bool {
    guard let epoch = egmFetchEpoch else { return false }
    return epoch != egmIntentEpoch && egmScheduledEpoch == nil
  }

  private func cancelEGMTransfer() {
    egmCancelSerial += 1
    let serial = egmCancelSerial
    let previous = egmPendingCancel
    egmCancelRunning = true
    let controller = controller
    let identity = egmRegistration?.manifest.identity
    egmPendingCancel = Task.detached(priority: .userInitiated) { [weak self] in
      await previous?.value
      if let identity { _ = await controller.cancel(identity) }
      await self?.egmCancelFinished(serial)
    }
  }

  private func egmCancelFinished(_ serial: Int) {
    guard egmCancelSerial == serial else { return }
    egmCancelRunning = false
    guard egmStaleTransferSeen else { return }
    egmStaleTransferSeen = false
    if egmFetchIsStale { cancelEGMTransfer() }
  }

  func startEGMAutoDownload(
    isSetUp: @escaping @MainActor () -> Bool,
    isSummaryProviderEGM: @escaping @MainActor () -> Bool
  ) {
    isEGMSetUp = isSetUp
    isEGMSummaryProviderSelected = isSummaryProviderEGM
    decideAutomaticEGMDownload()
  }

  func refreshEGMAutoDownload() {
    egmAutoAttemptDecidedThisLaunch = false
    decideAutomaticEGMDownload()
  }

  func decideAutomaticEGMDownload() {
    guard let isEGMSetUp, let isEGMSummaryProviderSelected, egmLaunchProbeDidFinish,
      !egmAutoAttemptDecidedThisLaunch
    else { return }
    guard !isMeetingActive() else {
      logEGMAutoDownload("wait reason=meeting")
      return
    }
    let decision = EGMAutoFetchPolicy.decide(
      .init(
        inThisBuild: egmHandle != nil,
        supportedMac: LLMProvider.isEGMSupported(),
        meetingSetUp: isEGMSetUp(),
        summaryProviderIsEGM: isEGMSummaryProviderSelected(),
        killSwitchOn: egmHandle?.isEnabled() ?? false,
        declined: egmAutomaticDeclined,
        requestBusy: egmScheduledEpoch != nil || egmRemovalTask != nil,
        egmState: egmState))
    switch decision {
    case .hold(let reason):
      switch reason {
      case .setupIncomplete, .providerNotEGM, .inFlight:
        break
      case .notInThisBuild, .unsupportedMac, .killSwitchOff, .declined, .alreadyAdmitted:
        egmAutoAttemptDecidedThisLaunch = true
      }
      logEGMAutoDownload("hold reason=\(reason.rawValue)")
    case .start:
      egmAutoAttemptDecidedThisLaunch = true
      logEGMAutoDownload("start")
      _ = startEGMDownload(automatic: true)
    }
  }

  private func logEGMAutoDownload(_ decision: String) {
    Task {
      await AppLogger.shared.log(
        "EGM_DOWNLOAD automatic decision=\(decision)", level: .info, category: "Delivery")
    }
  }

  @discardableResult
  func startEGMDownload(automatic: Bool = false) -> Bool {
    guard let handle = egmHandle, egmRemovalTask == nil else {
      if !automatic { egmDownloadRefused = true }
      return false
    }
    guard LLMProvider.isEGMSupported() else {
      Task {
        await AppLogger.shared.log(
          "EG-M download refused: requires at least 16 GB of memory",
          level: .info, category: "Delivery")
      }
      if !automatic { egmDownloadRefused = true }
      return false
    }
    guard handle.isEnabled() else {
      Task {
        await AppLogger.shared.log(
          "EG-M download refused: the eg_m delivery kill switch is off "
            + "(modelDelivery.eg_m.enabled = false)",
          level: .info, category: "Delivery")
      }
      if !automatic { egmDownloadRefused = true }
      return false
    }
    if !automatic {
      egmAutomaticDeclined = false
      egmDownloadRefused = false
      egmRemovalFailed = false
    }
    if egmState == .admitted { return true }
    if egmScheduledEpoch != nil { return true }
    let epoch = egmIntentEpoch
    egmScheduledEpoch = epoch
    Task { [weak self] in
      guard let self else { return }
      defer { if self.egmScheduledEpoch == epoch { self.egmScheduledEpoch = nil } }
      guard self.egmIntentEpoch == epoch else { return }
      await self.egmPendingCancel?.value
      guard self.egmIntentEpoch == epoch else { return }
      if automatic {
        if self.isMeetingActive() {
          self.egmAutoAttemptDecidedThisLaunch = false
          return
        }
        guard !self.egmAutomaticDeclined, handle.isEnabled() else { return }
      }
      self.egmFetchEpoch = epoch
      defer { if self.egmFetchEpoch == epoch { self.egmFetchEpoch = nil } }
      _ = await handle.ensureAvailable()
    }
    return true
  }

  func cancelEGMDownload() {
    egmAutomaticDeclined = true
    egmScheduledEpoch = nil
    egmIntentEpoch += 1
    cancelEGMTransfer()
  }

  func removeEGMModel() {
    guard let handle = egmHandle, egmRemovalTask == nil else { return }
    egmRemovalFailed = false
    egmAutomaticDeclined = true
    egmScheduledEpoch = nil
    egmIntentEpoch += 1
    cancelEGMTransfer()
    egmRemovalTask = Task { [weak self] in
      defer { self?.egmRemovalTask = nil }
      await self?.egmPendingCancel?.value
      while self?.egmCancelRunning == true, let pending = self?.egmPendingCancel {
        await pending.value
      }
      let drained = await self?.drainEGMHoldersBeforeRemoval?() ?? true
      guard drained else {
        self?.egmRemovalFailed = true
        self?.onEGMStateChanged?()
        await AppLogger.shared.log(
          "EG-M removal aborted: helper process is still running",
          level: .info, category: "Delivery")
        return
      }
      let removed = await handle.remove()
      if !removed {
        self?.egmRemovalFailed = true
        self?.onEGMStateChanged?()
        await AppLogger.shared.log(
          "EG-M removal failed",
          level: .info, category: "Delivery")
      }
    }
  }

  /// Settings-row Resume / Try Again: re-enters the single door (resume-aware
  /// by construction — staged partials survive a cancel).
  ///
  /// **Honours the parakeet family kill switch** (#2139). `ensureAvailable()` does
  /// NOT enforce the flag — it is a straight pass-through to
  /// `ModelDeliveryController.ensureModelAvailable`, and the controller's flag
  /// snapshot drives revalidation, source selection and telemetry, never a
  /// refusal. So for FETCH the enforcement is caller-owned, and a door that omits
  /// the check does not weaken the flag, it ignores it. (Deletion is different and
  /// is guarded centrally inside `sweepSupersededStaging` — do not read this
  /// comment as a claim about the whole controller.)
  ///
  /// **Three delivery-managed doors reach a Parakeet fetch, and this was the only
  /// unguarded one.** Automatic warm-up checks `isEnabled()` immediately before
  /// its own `ensureAvailable()`; the one-shot load-miss `repair()` in the same
  /// warm-up runs under that call's own already-taken answer, deliberately, so it
  /// is not re-checked here or there; this door checked nothing at all, so an
  /// operator who had frozen delivery could still start a multi-gigabyte fetch
  /// from Settings.
  ///
  /// **What the flag does NOT do**, so nobody reads this guard as more than it is:
  /// it stands owned delivery down and hands Parakeet back to the legacy
  /// FluidAudio path, which fetches on its own (a load request with `cacheOnly`
  /// false; before #3546, `parakeetCacheOnly = false`). It
  /// also does not stop an attempt already in flight — the controller snapshots
  /// flags once per attempt — so flipping it mid-download leaves the Settings row
  /// showing progress and Cancel, exactly as before.
  ///
  /// **Checked TWICE, and the pair is deliberate.**
  ///
  /// The synchronous check is the one that matters for the ordinary case: it
  /// refuses before any `Task` exists, so a refused download never takes an
  /// engine mutation claim and never serialises against a dictation's engine
  /// switch — the limb interfering with the heart, for work that was never going
  /// to happen.
  ///
  /// The re-read inside the `Task`, immediately before the claim, closes what the
  /// synchronous check alone leaves open: the flag is read on the main actor and
  /// the `Task` runs later, so an operator flip landing in that window would
  /// otherwise start the fetch on a stale answer. It NARROWS rather than closes —
  /// the controller snapshots flags once per attempt, so some window always
  /// remains between the last read and the bytes moving, and there is no site
  /// that removes it. It is here because it is three lines and the failure is
  /// SILENT: a fetch begins that an operator asked to stop, and nothing says so.
  ///
  /// `cancelParakeetDownload` is deliberately NOT gated, and must stay that way: a
  /// delivery kill switch must never strand someone mid-download with no way to
  /// stop it, and cancelling starts no network work. Same shape as
  /// `DeliveredModelHandle.cancelActiveFetch()`
  /// (`DeliveredModelHandle.swift (cancelActiveFetch)`), which is ungated for that stated reason.
  ///
  /// #4528 M49: returns the request's own answer for a caller that must tell a refusal from a
  /// download (Setup). Nil = refused before any work; the task's value is `.refused` for every
  /// later refusal (kill switch re-read, claim, location, attempt budget) or `.attempted` with
  /// the attempt's outcome. Settings ignores it, as before.
  @discardableResult
  func resumeParakeetDownload() -> Task<ParakeetDownloadAnswer, Never>? {
    parakeetDownload(explicitInstall: false)
  }

  /// #4578: "Set up model": the person's explicit install, which also records that Parakeet is
  /// wanted again and grants a fresh bounded cycle (`installExplicitly`). Same kill-switch,
  /// claim and answer contract as Resume.
  @discardableResult
  func installParakeetExplicitly() -> Task<ParakeetDownloadAnswer, Never>? {
    parakeetDownload(explicitInstall: true)
  }

  private func parakeetDownload(explicitInstall: Bool) -> Task<ParakeetDownloadAnswer, Never>? {
    guard let handle = parakeetHandle else { return nil }
    guard handle.isEnabled() else {
      parakeetResumeRefusalsForTests += 1
      // A DEBUG diagnostic, and it is worth being exact about that rather than
      // calling it "logging the refusal": `AppLogger.log` compiles to a no-op in
      // release, so this reaches a developer reproducing the report and never a
      // shipping user. It earns its place anyway — the flag is set remotely, so
      // whoever debugs this would otherwise have no way to tell a refused Resume
      // from a broken one.
      //
      // KNOWN LIMIT, deliberately not fixed here: in a shipping build the row
      // still offers Resume and pressing it now does nothing visible. Giving the
      // row a disabled state would be a user-facing change to a surface whose
      // whole point is that the flag ships absent, so it belongs to whoever
      // decides that, not to this internal rollback fix.
      Task {
        await AppLogger.shared.log(
          "Parakeet resume refused: the parakeet delivery kill switch is off "
            + "(modelDelivery.parakeet.enabled = false)",
          level: .info, category: "Delivery")
      }
      return nil
    }
    return Task { [weak self] in
      guard let self else { return .refused }
      // The re-read (see the doc comment above). Still BEFORE the claim, for the
      // same reason the synchronous one is: a refusal must not take the claim.
      guard handle.isEnabled() else {
        self.parakeetResumeRefusalsForTests += 1
        await AppLogger.shared.log(
          "Parakeet resume refused: the parakeet delivery kill switch went off "
            + "between the button and the download starting "
            + "(modelDelivery.parakeet.enabled = false)",
          level: .info, category: "Delivery")
        return .refused
      }
      // #1707 Phase 3 (§3.2, row 17): hold a mutation claim for the FULL
      // download.
      let claim = await self.engineMutationScope.withClaim(site: "parakeetResumeDownload") {
        () async -> ParakeetDownloadAnswer in
        // Cloud review P2: JOIN the launch migration before the attempt. Resume
        // called `ensureAvailable()` straight through, so pressing it while the
        // launch migration was still publishing put an attempt — which deletes
        // failed components — alongside a migration that publishes them.
        // `ensureModelLocationReady()` is the single-flight door, so this waits
        // for that run rather than racing it, and `nil` from it is a refusal
        // this path must honour like any other. #4578: the join now runs inside
        // `ParakeetUpgradeCoordinator.resumeDownloadInForeground()`.
        // #3546: with an upgrade target the coordinator runs the fetch as a
        // counted foreground operation (progress, location, budget, Cancel).
        // #4578: one consent-aware coordinator command for both branches; a removal the
        // person recorded refuses it (Set up model is the explicit install).
        guard let upgrade = self.parakeetUpgrade else { return .refused }
        let outcome: ModelDeliveryController.DeliveryOutcome?
        if explicitInstall {
          // A store that cannot record "wanted" starts nothing.
          outcome = (try? await upgrade.installExplicitly()) ?? nil
        } else {
          outcome = await upgrade.resumeDownloadInForeground()
        }
        guard let outcome else { return .refused }
        return .attempted(outcome)
      }
      guard case .completed(let answer) = claim else { return .refused }
      // #4837: after the claim ends (the warm-up takes its own), an admitted download loads
      // the engine now, on its own task so the download's answer (Setup, Settings' busy flag,
      // the dev door) never waits for the load. A failed, cancelled or refused one loads nothing.
      if case .attempted(.admitted) = answer, let warm = self.warmParakeetAfterAdmission {
        Task { await warm() }
      }
      return answer
    }
  }
}

extension ModelDeliveryHome {
  /// #4578: deletes both owned Parakeet copies (Ultra and the retired v3). The caller
  /// (`SpeechModelLibrary.removeParakeet`) has already recorded the removal and unloaded every
  /// holder. The v3 registration records its donor decline before deleting (the controller),
  /// so the legacy FluidAudio folder is never adopted again; that folder itself is not ours
  /// and is never touched. Each deletion waits for a meeting's model claim to end.
  func removeParakeetCopies() async -> Bool {
    var removed = true
    for registration in [parakeetRegistration, parakeetRetiredV3Registration].compactMap({ $0 }) {
      if case .failed = await controller.remove(registration) {
        removed = false
        continue
      }
      // The owned folder itself goes too, but only when it is empty: `rmdir` never deletes a
      // file, so anything this app did not put there stays.
      _ = rmdir(registration.installDirectory.path)
    }
    return removed
  }

  /// #4578: Parakeet bytes remain on disk without an admitted install (an interrupted
  /// removal or download), so Settings offers to remove the leftover files.
  func parakeetHasLeftovers() async -> Bool {
    for registration in [parakeetRegistration, parakeetRetiredV3Registration].compactMap({ $0 })
    where await controller.hasLeftoverBytes(registration) {
      return true
    }
    return false
  }

  /// #4578: the dictation Whisper model's bytes remain on disk without an admitted install (an
  /// interrupted removal), so Settings offers to remove the leftover files.
  func whisperHasLeftovers() async -> Bool {
    guard let registration = whisperRegistration else { return false }
    return await controller.hasLeftoverBytes(registration)
  }
}

/// #4528 M49: what an explicit Parakeet download request came to.
enum ParakeetDownloadAnswer: Sendable {
  case refused
  case attempted(ModelDeliveryController.DeliveryOutcome)
}

/// The ONE authority for user-facing delivery-failure copy (D6 states
/// 7/8/10/11 + the captive-portal sentence) — onboarding's friendly-error
/// mapping and the settings row both render from here, so the two surfaces
/// can never drift.
enum ModelDeliveryCopy {
  static func message(reason: DeliveryFailureClass, detail: String?) -> String {
    switch reason {
    case .sourceUnreachable, .sourceTimeout, .source5xx, .source4xx:
      return String(
        localized: "Can't reach the download server. Check your connection and try again.",
        comment: "Speech model download: why it failed. Shown in setup and in Settings.")
    case .insufficientDisk:
      return String(
        localized:
          "Not enough free space to install the speech model. Free up about 1 GB and try again.",
        comment: "Speech model download: why it failed. Shown in setup and in Settings.")
    case .integrityMismatch, .cacheRepairFailed:
      if detail == "intercepted_network" {
        return String(
          localized:
            "If you are on hotel or public Wi-Fi, finish signing in to the network, then try again.",
          comment: "Speech model download: why it failed. Shown in setup and in Settings.")
      }
      return String(
        localized:
          "The download couldn't be verified. Try again, and if this keeps happening, contact support.",
        comment: "Speech model download: why it failed. Shown in setup and in Settings.")
    case .cancelled:
      return String(
        localized: "Download paused. Resume anytime.",
        comment: "Speech model download: why it failed. Shown in setup and in Settings.")
    case .permissionDenied, .unknown:
      return String(
        localized:
          "The download couldn't finish. Try again, and if this keeps happening, contact support.",
        comment: "Speech model download: why it failed. Shown in setup and in Settings.")
    }
  }
}

/// Maps controller `DeliveryEvent`s 1:1 onto D3's `model_delivery.*` PostHog
/// events with the base properties (family/model_name/revision/variant come
/// from the identity; `schema_version`/`app_version` are constants of this
/// build). Sibling of `EGOneTelemetryBridge`.
@MainActor
enum ModelDeliveryTelemetryBridge {
  static func capture(_ event: DeliveryEvent, identity: ModelIdentity, firstRun: Bool) {
    var props: [String: String] = [
      "family": identity.family.rawValue,
      "model_name": identity.name,
      "revision": identity.revision,
      "variant": identity.variant,
      "first_run": String(firstRun),
      // D3 base prop; refined per event below (n/a where no source applies —
      // exhaustive r7 finding 8).
      "source_id": "n/a",
      "schema_version": "1",
    ]
    // #5266: numeric properties stay numbers in PostHog.
    var intProps: [String: Int] = [:]
    let name: String
    switch event {
    case .attemptStarted(let resumed):
      name = "attempt_started"
      props["resumed"] = String(resumed)
    case .attemptCompleted(
      let durationBucket, let bytesBucket, let sourcesUsed, let finalSourceID, let repaired,
      let speed):
      name = "attempt_completed"
      props["duration_bucket"] = durationBucket
      props["bytes_downloaded_bucket"] = bytesBucket
      props["sources_used"] = String(sourcesUsed)
      props["final_source_id"] = finalSourceID
      props["source_id"] = finalSourceID
      props["repaired_components_count"] = String(repaired)
      // #5266 (plan §3.5): unknown speed fields are omitted, never defaulted.
      if let value = speed.throughputBucket { props["throughput_bucket"] = value }
      if let value = speed.httpProtocol { props["http_protocol"] = value }
      if let value = speed.connectMsBucket { props["connect_ms_bucket"] = value }
      if let value = speed.ttfbMsBucket { props["ttfb_ms_bucket"] = value }
      if let value = speed.edgeColo { props["edge_colo"] = value }
      props["resumed"] = String(speed.resumed)
      intProps["parallel_files"] = speed.parallelFiles
    case .attemptFailed(let reason, let failingSourceID, let detail):
      name = "attempt_failed"
      props["reason"] = reason.rawValue
      if let failingSourceID {
        props["failing_source_id"] = failingSourceID
        props["source_id"] = failingSourceID
      }
      if let detail { props["detail"] = detail }
    // The two source ids are LOCAL-LOG ONLY (#2135) and are deliberately
    // dropped here: adding them would change this event's PostHog shape,
    // which this issue's subject is not.
    case .sourceFailover(let reason, _, _):
      name = "source_failover"
      props["reason"] = reason.rawValue
    case .validationRepair(let componentsCount, let trigger):
      name = "validation_repair"
      props["components_count"] = String(componentsCount)
      props["trigger"] = trigger.rawValue
    case .cancel(let phaseAtCancel, let resumable):
      name = "cancel"
      props["phase_at_cancel"] = phaseAtCancel
      props["resumable"] = String(resumable)
    case .flagActive(let flag, let value):
      name = "flag_active"
      props["flag"] = flag
      props["value"] = value
    case .admittedWithoutFetch(let reason):
      // #1363 Decision E: a model became available with no fetch (warm-relaunch
      // marker fast path or existing-file adoption). Distinct from
      // attempt_completed; "available in the field" = attempt_completed OR
      // admitted_without_fetch.
      name = "admitted_without_fetch"
      props["reason"] = reason.rawValue
    }
    TelemetryService.shared.modelDeliveryEvent(
      name: name, properties: props, intProperties: intProps)
  }
}

/// Lock-protected monotonic counter for the state observer's apply guard —
/// minted on the controller actor's publish path, compared on MainActor.
// State-publication sequencing: canonical `DeliveryStateSequencer` lives in
// EnviousWisprModelDelivery (one type, all family projections).
