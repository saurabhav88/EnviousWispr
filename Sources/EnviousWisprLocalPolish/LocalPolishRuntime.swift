import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation
import Observation
import os

/// Narrow seam the dictation pipeline reads at polish time. The pipeline
/// never sees the delivery/manager internals — only "is there a ready
/// endpoint right now" (fast, never boots or blocks).
@MainActor
public protocol EGOneEndpointProviding: AnyObject {
  func activeEndpoint() async -> LocalPolishEndpoint?
}

/// Only a process-owning runtime offers admission. Endpoint-only test doubles
/// still exercise routing without pretending to own the bundled server.
@MainActor
public protocol EGOneLeaseProviding: EGOneEndpointProviding {
  /// #5537: bring the engine up for a take's cleanup (restart one that something
  /// outside stopped, wake a sleeping EG-1). A requirement, not an extension
  /// default: a default would leave a conformer's engine asleep silently.
  func loadForTake() async
  func acquireLocalServerLease() async -> LocalPolishLeaseAdmission
  func releaseLocalServerLease(_ lease: LocalPolishServerLease) async
  /// #3988: admission, the endpoint and the outside-stop evidence behind a
  /// miss, decided together. A requirement, not an extension default: a
  /// default would drop the evidence silently for a conformer that forgot it.
  /// `takeID` is the live take, nil for imports and replays.
  func beginPolishAttempt(takeID: String?) async -> LocalPolishAttempt
  /// #5646: the app's own critical-memory pause that left no endpoint, asked after a request
  /// that was sent failed. A requirement, not an extension default, for the same reason.
  func memoryPauseMiss() async -> OutsideStopContext?
}

/// What a polish attempt met on a bundled engine (#3988). Content-free.
public struct LocalPolishAttempt: Sendable {
  public let admission: LocalPolishLeaseAdmission
  public let endpoint: LocalPolishEndpoint?
  /// Set only when there is no endpoint BECAUSE something outside the app
  /// stopped the server or the app paused it for critical memory (#5646,
  /// `cause`): the take's miss evidence.
  public let missedOutsideStop: OutsideStopContext?
  /// The stop whose recovery take this is, missed or recovered from.
  public let recoveryOutsideStop: OutsideStopContext?

  public init(
    admission: LocalPolishLeaseAdmission, endpoint: LocalPolishEndpoint?,
    missedOutsideStop: OutsideStopContext?, recoveryOutsideStop: OutsideStopContext?
  ) {
    self.admission = admission
    self.endpoint = endpoint
    self.missedOutsideStop = missedOutsideStop
    self.recoveryOutsideStop = recoveryOutsideStop
  }
}

/// Observable lifecycle events the AppKit layer forwards to telemetry.
///
/// #1348 Phase 3: EG-1's DOWNLOAD lifecycle telemetry now flows through the
/// shared delivery engine (`model_delivery.*` with `family=eg1`), so the old
/// `downloadStarted/Completed/Failed` cases are gone. What remains here is
/// server HEALTH — a runtime probe result with no delivery equivalent — and,
/// since #2109, PAUSED RESIDENCY, which likewise has no delivery equivalent:
/// the delivery funnel reports moments (a cancel happened), never how long a
/// user then sat unable to polish.
/// Transition-only, by two different mechanisms: health is guarded in its
/// `didSet` (a colour change or an unsuppressed same-colour reason change,
/// never the launch seed, #2966), paused residency by its projection tracker
/// in
/// `applyInstallState`. Naming both matters — a reader who assumes the didSet
/// guard covers everything would conclude paused telemetry is debounced by
/// construction, when it is debounced by a tracker that deliberately skips
/// `.verifying`.
public enum EGOneRuntimeEvent: Sendable, Equatable {
  /// `outsideStop` is set when the manager's one classification calls this accepted record an
  /// outside stop of a ready server (#3988), with the pressure the runtime sampled for that
  /// stop; nil for every crash-policy, startup, spawn and sweep failure.
  case childProcessFailed(ChildProcessFailure, outsideStop: OutsideStopContext?)
  case healthChanged(from: String, to: String, reason: String?)
  /// The user ENTERED or LEFT a paused install state (#2109). `nil` means
  /// they left one.
  ///
  /// Deliberately narrower than "the install state changed", and the narrowing
  /// is the whole design. A general state-changed event double-counts: the
  /// settings-open activation path runs `adoptIfPresent`, which CYCLES the
  /// state (`updatePaused → verifying → updatePaused`), so every visit to the
  /// AI settings panel would have emitted twice. The metric would have read as
  /// a growing population of affected users while actually counting panel
  /// visits — plausible, actionable, and wrong. Measured, not theorised: the
  /// observed sequence across three probes was update_paused, verifying,
  /// update_paused, verifying, update_paused, verifying, update_paused.
  ///
  /// `.verifying` is therefore IGNORED rather than mapped: it is an adoption
  /// probe artefact, not a state a user rests in. Every other non-paused state
  /// maps to `nil`, so entry and exit are both observable and nothing in
  /// between generates traffic.
  ///
  /// Named for the STATE, never a cause. An event called `upgrade_stalled` or
  /// `polish_silently_off` would be a causal claim about a state with more
  /// than one producer, and would count a deliberate decline as a malfunction
  /// — the #2066 defect, avoided at design time.
  case pausedInstallStateChanged(EGOnePausedInstallState?)
}

/// The closed vocabulary for paused-residency telemetry (#2109). A raw String
/// so the analytics value is declared HERE and cannot drift when a Swift case
/// is renamed — a silently changed value splits every historical query in two.
public enum EGOnePausedInstallState: String, Sendable, Equatable {
  case paused
  case updatePaused = "update_paused"
  case updatePausedResumable = "update_paused_resumable"

  /// The paused projection of an install state, or nil when the user is not in
  /// one. `.verifying` has no projection at all — see the event's own doc.
  static func projection(of state: EGOneInstallState) -> EGOnePausedInstallState? {
    switch state {
    case .paused: return .paused
    case .updatePaused(let resumable, _):
      // The target version is deliberately NOT projected: telemetry keeps a
      // closed property set, and a version string would make it unbounded.
      return resumable ? .updatePausedResumable : .updatePaused
    case .notInstalled, .downloading, .verifying, .installed, .failed: return nil
    }
  }
}

/// #4845 LIFE-5: what one dictation activation actually reached, reported by the activation
/// itself instead of inferred from its task finishing. Only `.ready` carries a passed health
/// check, and only for the endpoint it measured.
public enum DictationActivationOutcome: Sendable, Equatable {
  /// The server is up and the inference probe passed on this endpoint.
  case ready(LocalPolishEndpoint)
  /// The server is up but no verdict was taken or kept (the shared engine was busy, a summary
  /// holds the server, or another workload used the slot during the probe).
  case readyUnchecked
  /// Refused before starting: another engine's take pins the server, or the manifest blocks it.
  case skipped(DictationActivationSkip)
  /// Superseded while it ran (a switch away or a removal); it reports nothing.
  case deferred
  /// The server did not come up, or the probe did not pass (`health` is that verdict).
  case failed(health: EGOneHealth?)
}

public enum DictationActivationSkip: String, Sendable, Equatable {
  case otherEnginePinned, manifestBlocked
}

/// #4845 LIFE-5: "the model you downloaded is ready for dictation", earned only by a download that
/// completed in this process followed by a passed probe on the current dictation selection's live
/// server. In memory only. The presenter rechecks `isCurrent` before
/// showing it and spends it with `acknowledgeDownloadNotice(_:)` after the overlay presented it.
public struct PolishDownloadNotice: Sendable, Equatable {
  public let id: UUID
  public let model: LocalPolishModelID
  public let endpoint: LocalPolishEndpoint
}

/// Single owner of the EG-1 inference server and its delivery adapter (#1271,
/// #1348 Phase 3): exposes their state to the pipeline (endpoint) and the
/// settings UI (install/health/progress). Constructed ONCE by
/// `WisprBootstrapper` — a shared runtime consumed by both layers belongs at
/// the composition root (`state-ownership.md` shared-infra-homes rule).
///
/// The model bytes move through the shared `EnviousWisprModelDelivery` engine
/// via `EGOneDeliveryAdapter` (a limb: a delivery failure degrades polish to
/// raw text, never blocks dictation). This runtime keeps orchestrating install
/// state, health, and server activation; only the byte-moving relocated.
@Observable
@MainActor
public final class LocalPolishRuntime: EGOneLeaseProviding {

  // MARK: - Published state (settings UI reads these)

  public private(set) var installState: EGOneInstallState = .notInstalled
  public private(set) var health: EGOneHealth = .red(reason: "not_running") {
    didSet {
      // #2966: a health TRANSITION is a colour change, or a same-colour reason
      // change whose new reason is not one of the three launch shapes in
      // `reasonsCountedElsewhere`. Measured 30d to 2026-09-15: 12,900 of
      // 20,192 rows were same-colour; 6,478 were the seed below resolving to
      // `red(download_required)` once per launch on every install without the
      // model, and 3,771 were `not_started`/`starting`, which every activation
      // walks. Every other same-colour change (a download phase, a probe
      // verdict, a memory-pressure pause, a removal failure) may be the only
      // record of that moment and still emits.
      //
      // Nothing before the INSTALL seed is a transition either: the
      // initialiser's `.red(not_running)` is a placeholder, and the two launch
      // observers (server state, install state) are separate unstructured
      // tasks with no ordering. If the server's `.stopped` seed lands first,
      // health resolves against the default `.notInstalled`, and the install
      // seed that follows would read as `red -> yellow` for an installed
      // model. So the gate opens when the install-state stream has delivered
      // its first value (`installSeedResolved`, set in `applyInstallState`),
      // never on the first health assignment (cloud review P1 on #2974).
      //
      // KNOWN RESIDUAL: a server result that lands BEFORE the install seed is
      // folded into the seed and earns no row. Reaching it needs a spawn and a
      // failure to outrun a disk stat scheduled at init (`observeInstallState`
      // seeds first, `startServerIfInstalled` awaits admission before
      // `bootServer`), so it is the narrow window of a launch, not a state.
      guard installSeedResolved else { return }
      let reason = Self.healthReason(health)
      let colourChanged = Self.healthLabel(oldValue) != Self.healthLabel(health)
      if !colourChanged {
        guard let reason, reason != Self.healthReason(oldValue),
          !Self.reasonsCountedElsewhere.contains(reason)
        else { return }
      }
      onEvent?(
        .healthChanged(
          from: Self.healthLabel(oldValue), to: Self.healthLabel(health), reason: reason))
    }
  }
  /// Same-colour destination reasons that never earn a row (#2966): the two
  /// launch shapes measured live. `download_required` is where every install
  /// without the model lands at launch; `not_started` then `starting` is every
  /// activation. Deliberately NOT "everything the delivery funnel covers":
  /// `verifying` has no entry event and a removal failure publishes no
  /// attempt row, so a wider set silenced moments with no other record
  /// (Codex r2 on this change). Membership here is a decision, not a claim
  /// that another event exists.
  static let reasonsCountedElsewhere: Set<String> = [
    "download_required", "not_started", "starting",
    // #3988: every activation now passes through it between ready and probe.
    "ready_unchecked",
  ]
  /// False until the install-state stream has delivered its first value
  /// (#2966). Set at the end of `applyInstallState`, AFTER that value's own
  /// health recompute, so the install seed and anything the server seed did
  /// before it are silent. See `health.didSet`.
  private var installSeedResolved = false
  /// Why the manifest cannot activate on this app build (empty = fine).
  /// Non-empty reads RED in the UI ("app update required" for an unknown
  /// prompt template).
  public private(set) var activationBlockers: [String] = []

  /// Telemetry forwarding hook, set by the composition root.
  public var onEvent: (@Sendable (EGOneRuntimeEvent) -> Void)?

  /// Live "is EG-1 the selected provider?" read, set by the composition
  /// root (#1271 Codex r2). The runtime cannot import Services to read
  /// settings; this closure lets a download that completes while EG-1 is
  /// selected auto-start the server instead of silently skipping until
  /// relaunch.
  public var isActiveProvider: (@MainActor () -> Bool)?

  /// Live "does any surface's saved choice select THIS model?" read (#4911), set by the
  /// composition root over dictation, Transcribe a File and meeting summaries. Remove Model's
  /// deletion asks it instead of `isActiveProvider` (dictation only in production), so a
  /// removal an import deferred does not delete a model the user picked again for imports
  /// while dictation uses another engine. Unset falls back to `isActiveProvider`.
  public var isSelectedOnAnySurface: (@MainActor () -> Bool)?

  /// Live "did an in-flight recording freeze .egOne?" read, set by the
  /// composition root (#1271 matrix gap 3; the authority is
  /// `PipelineSettingsSync.pinnedLocalProvider()`). Remove Model must not
  /// stop the server and delete the artifact underneath a recording that
  /// still needs it.
  public var isPinnedInFlight: (@MainActor () -> Bool)?

  /// Deletes this engine's learned-word checker adapter (#3105), set by the
  /// composition root. Remove Model calls it inside the same removal
  /// exclusion as the base, after the server stopped; the delivery layer
  /// drains an in-flight adapter fetch before deleting.
  public var removeLearnedWordAdapter:
    (@MainActor () async -> ModelDeliveryController.RemoveOutcome)?
  /// Live "did an in-flight recording freeze the OTHER local engine?" read,
  /// set by the composition root (#2649, cloud review P1). Two engines share
  /// one server, so starting this one evicts whichever is resident, and a
  /// recording that froze the other engine would then silently polish to raw.
  /// `PipelineSettingsSync` already defers its own reconciliation on this
  /// condition; this closure puts the same refusal on the two entry points
  /// that bypass it, the status card's refresh button and a completed
  /// download's auto-start. The deferred reconciliation retries once the
  /// recording ends, so a refused start is delayed, never lost.
  public var isBlockedByOtherPinnedSession: (@MainActor () -> Bool)?

  /// Live "is another workload using the one inference slot right now?" read,
  /// set by the composition root (#2648).
  ///
  /// **Suppresses the PROBE, never the activation.** The server launches with no
  /// `-np`, so it serves one request at a time. A probe issued while a file
  /// import is polishing a passage queues behind it for seconds and then reports
  /// `probe_slow` or `probe_failed` for an engine that is perfectly healthy —
  /// opening AI Polish mid-import was enough to do it. A health check that fails
  /// because something else is legitimately using the engine is worse than no
  /// health check. The engine still starts; only the verdict is skipped, and the
  /// next activation takes one.
  public var isSharedEngineBusy: (@MainActor () -> Bool)?

  /// How many workloads the shared lease has admitted, ever. Read before and
  /// after a health probe: any change means something occupied the one inference
  /// slot while the probe was in flight, whatever the instantaneous busy flag
  /// said at either end. See `EngineLease.admissionEpoch`.
  public var sharedEngineAdmissionEpoch: (@MainActor () -> Int)?

  /// Memory pressure at the moment of the call, or nil when unreadable (#3988). Sampled once
  /// per outside stop, when the main actor accepts that stop, and read again before a take
  /// starts a memory-paused server (#5537). Never read as a cause.
  public var memoryPressureLevel: (@MainActor () -> OutsideStopContext.MemoryPressure?)? = {
    SystemMemoryPressure.current()
  }

  /// The clock behind the comeback spacing (#5537); tests inject their own.
  var currentInstant: @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }
  /// When a take last started this engine again after a memory pause (#5537).
  private var lastMemoryComebackStartedAt: ContinuousClock.Instant?
  /// At most one comeback load in this long, so a Mac too small for the model does not load it
  /// and lose it at every dictation. Counted from the load's start: a pause during the load
  /// means the server never became ready.
  private static let memoryComebackSpacing: Duration = .seconds(600)

  /// The outside stop this engine has not yet recovered from (#3988), a
  /// projection of the coordinator's lifecycle, never a second authority. Kept
  /// through the recovery start and a failed recovery; cleared when the server
  /// is ready again or the engine is torn down.
  public private(set) var unresolvedOutsideStop: OutsideStopContext?
  /// The last stop sampled, kept after recovery so a take that meets it later
  /// reads the SAME pressure, never a new sample (#3988).
  private var lastSampledOutsideStop: OutsideStopContext?
  private var removalPending = false
  private var activeRemovalCount = 0
  /// Whether a Remove is outstanding (#4911): deferred for in-flight work, or its task has
  /// started and not finished. Such a model may still have files, but it is never a size to
  /// move a selection to. `removalPending` alone clears when the task starts.
  public var isRemovalOutstanding: Bool { removalPending || activeRemovalCount > 0 }

  public let manifest: LocalPolishManifestFacts?
  private let delivery: EGOneDeliveryAdapter?
  /// The SHARED process owner (#2649). Previously each runtime constructed its
  /// own `LocalPolishProcessManager`, so a second model meant a second manager, a
  /// second llama-server and 3.4 GB resident. One-at-a-time is a property of
  /// the SET of local models, and a property of a set cannot be enforced by
  /// members that cannot see each other.
  private let server: LocalPolishServerCoordinator

  /// #2649: the composition root reads this to hand the SAME coordinator to the
  /// second model's runtime. Exposed read-only and named for what it is, rather
  /// than letting the root construct two — two coordinators mean two processes,
  /// which is the regression one-model-at-a-time exists to prevent.
  public var serverCoordinator: LocalPolishServerCoordinator { server }
  /// Which model this runtime speaks for. The coordinator refuses to hand an
  /// endpoint or a health verdict to a model that is not the resident one, so
  /// this value is what stops a polish being answered by other weights.
  private let provider: LLMProvider
  /// Which local model this runtime serves (#4473): for EG-1, one exact size. The coordinator
  /// holds residency, leases and reservations for this identity, and the lookup in
  /// `LocalPolishRuntimeSet` matches on it, so one size never answers for another.
  public let modelID: LocalPolishModelID
  /// #4473: where the engine is told the admitted model is, when that is not delivery's
  /// entrypoint file (an engine that loads a FOLDER). Supplied by the composition root, which
  /// knows the artifact's layout; this type knows no engine and guesses no path. Not supplied:
  /// the admitted entrypoint file, as before. Supplied and answering nil: the model is not
  /// started (it is never started from the file as a fallback).
  private let launchLocation: (@MainActor () -> URL?)?
  /// The engine this runtime's model runs on (#4473). Two operations come from it.
  ///
  /// Builds this runtime's health probe from its own model identity and the manifest's prompt
  /// family (#4473). The engine supplies it; the runtime never names a prompt or a connector,
  /// and the identity it passes is its own `modelID`, so a caller cannot pair this runtime
  /// with another model's probe.
  ///
  /// Builds this runtime's launch configuration from its own model identity and the admitted
  /// values of its delivery (#4473). The engine supplies it; the runtime names no engine's
  /// command line.
  private let engine: any LocalPolishEngine
  private let serverBinaryURL: URL?
  /// Called for each EG-1 boot, after base admission, not cached at launch.
  private let learnedWordAdapterProvider: @MainActor () async -> URL?

  // MARK: - Init

  /// Production init: the composition root builds the shared delivery adapter
  /// (over the one `ModelDeliveryController`) and injects it FIRST, so the
  /// adapter exists before launch activation calls it (#1348 §Decision A
  /// construction-order fix). A nil adapter (bundled-manifest load failure)
  /// is a RED limb state, never a crash.
  /// `coordinator` is optional ONLY so existing tests that construct a runtime
  /// in isolation keep working; production passes the app's single instance.
  /// Two runtimes constructed with nil would each own a process again, which is
  /// why `WisprBootstrapper` builds one coordinator and injects it.
  public init(
    manifest: LocalPolishManifestFacts?, serverBinaryURL: URL?, delivery: EGOneDeliveryAdapter?,
    engine: any LocalPolishEngine,
    defaults: UserDefaults? = nil,
    coordinator: LocalPolishServerCoordinator? = nil,
    modelID: LocalPolishModelID = .egOne(.full),
    launchLocation: (@MainActor () -> URL?)? = nil,
    learnedWordAdapterProvider: @escaping @MainActor () async -> URL? = { nil }
  ) {
    self.launchLocation = launchLocation
    let provider = modelID.provider
    self.provider = provider
    // Derived from the provider rather than taken as a parameter: the two must
    // agree, and a caller free to pair `.s1Mini` with EG-1's probe would
    // recreate the defect this replaced.
    //
    // EXHAUSTIVE rather than a ternary, deliberately. `provider == .egOne ? ... :
    // ...` gave every OTHER provider S1-mini's identity silently, which is the
    // same fail-open default this file exists to remove — a third bundled model
    // would have been health-checked as S1-mini with nothing failing. The switch
    // makes a new case a compile error here.
    //
    // #4473: the probe's identity is now selected the same way by the injected factory, from
    // this runtime's `modelID`; this switch still owns the persisted key and the refusal.
    let keyPrefix: String
    switch provider {
    case .egOne:
      // The full size keeps the key EG-1 always had, so a paused download recorded before sizes
      // existed is still read. Each other size has its own key: two sizes never share state.
      switch modelID.size {
      case .mini: keyPrefix = "eg1.mini."
      case .micro: keyPrefix = "eg1.micro."
      case .full, .none: keyPrefix = "eg1."
      }
    case .s1Mini:
      keyPrefix = "s1."
    case .openAI, .gemini, .claude, .ollama, .appleIntelligence, .egM, .none:
      preconditionFailure("EGOneRuntime serves a bundled local model; \(provider) is not one")
    }
    self.pausedProjectionKey = "\(keyPrefix)pausedInstallProjection"
    self.modelID = modelID
    self.engine = engine
    self.manifest = manifest
    self.serverBinaryURL = serverBinaryURL
    self.learnedWordAdapterProvider = learnedWordAdapterProvider
    self.delivery = delivery
    self.defaults = defaults ?? SettingsDefaults.store
    // Restore the paused projection from the last launch (#2109, whole-diff
    // review). Without this the tracker is in-memory only, so a user who
    // leaves an upgrade paused and quits emits a fresh ENTRY on every launch
    // with no matching exit — the eventual exit then has several candidate
    // starts and the duration this event exists to measure is uncomputable.
    self.lastPausedProjection = (self.defaults.string(forKey: self.pausedProjectionKey))
      .flatMap(EGOnePausedInstallState.init(rawValue:))
    self.server = coordinator ?? LocalPolishServerCoordinator()
    if let manifest {
      self.activationBlockers = manifest.activationBlockers
    } else {
      self.activationBlockers = ["manifest_missing"]
    }
    wireObservers()
  }

  /// Last applied server-lifecycle order (#1271 enumeration pass, #3988): the
  /// hops between the manager and here are unstructured Tasks with NO ordering
  /// guarantee. The coordinator stamps each event in emission order before its
  /// first hop, so a stale event is refused however late it lands. The
  /// install-state stream is ordered by the adapter itself.
  private var serverStateOrderApplied = 0

  private func wireObservers() {
    // Install-state stream from the shared delivery engine, mapped to the
    // EG-1 UI vocabulary and ORDERED by the adapter (it mints the sequence on
    // the controller actor and replays the current state on registration — so
    // this also seeds the initial UI state; no separate refresh needed).
    delivery?.observeInstallState { [weak self] state in
      self?.applyInstallState(state)
    }
    delivery?.observeCompletedTransfers { [weak self] in self?.transferCompleted() }
    Task { [weak self] in
      guard let self else { return }
      await self.registerProcessFailureObserver()
      await self.server.setStateObserver(for: self.modelID) { [weak self] event in
        Task { @MainActor [weak self] in self?.receive(event) }
      }
      // #4845 LIFE-5: the shared server became free (any model's release).
      await self.server.setReleaseObserver(for: self.modelID) { [weak self] in
        Task { @MainActor [weak self] in
          self?.scheduleDownloadConfirmation()
          self?.sharedServerReleases &+= 1
          self?.onReleaseObservedForTesting?()
        }
      }
    }
  }

  private func registerProcessFailureObserver() async {
    await server.setProcessFailureObserver(for: modelID) { [weak self] failure in
      Task { @MainActor [weak self] in self?.reportChildProcessFailure(failure) }
    }
  }

  /// Test seam for the residency tracker (#2109). Internal: the cross-launch
  /// behaviour cannot be driven through the adapter, because the defect is
  /// about a NEW process seeing persisted state.
  func applyInstallStateForTesting(_ state: EGOneInstallState) {
    applyInstallState(state)
  }

  /// Test seam for the server-lifecycle leg of `recomputeHealth` (#2966): a
  /// same-colour change into a runtime diagnosis is reachable only through
  /// the server state, and no delivery fixture produces one.
  /// #3988: an accepted child failure, classified by the manager's one rule on this same record.
  /// An outside stop of this engine's ready server shares the lifecycle projection's single
  /// pressure sample, whichever of the two reaches the main actor first. Reporting never touches
  /// live recovery state.
  func reportChildProcessFailure(_ failure: ChildProcessFailure) {
    var outsideStop: OutsideStopContext?
    if LocalPolishProcessManager.classify(failure) == .outsideStop,
      let generation = failure.generation,
      failure.provider == provider
    {
      outsideStop = acceptOutsideStop(generation: generation)
    }
    onEvent?(.childProcessFailed(failure, outsideStop: outsideStop))
  }

  /// The one place a stop's pressure is sampled, once per stop (#3988). A stop older than the
  /// one already sampled is reported with unknown pressure: sampling now would describe a later
  /// moment, and recording it would overwrite the newer stop's context.
  private func acceptOutsideStop(generation: Int) -> OutsideStopContext {
    if let sampled = lastSampledOutsideStop {
      if sampled.generation == generation { return sampled }
      if sampled.generation > generation {
        return OutsideStopContext(provider: provider, generation: generation, memoryPressure: nil)
      }
    }
    let sampled = OutsideStopContext(
      provider: provider, generation: generation, memoryPressure: memoryPressureLevel?())
    lastSampledOutsideStop = sampled
    return sampled
  }

  /// One delivered lifecycle event. Internal so tests can deliver events out
  /// of order, which the real hops do only by scheduling luck.
  func receive(_ event: LocalPolishLifecycleEvent) {
    // `>=`: a coordinator notice repeats the revision of the manager's own
    // stop, and both say the same thing.
    guard event.order >= serverStateOrderApplied else { return }
    serverStateOrderApplied = event.order
    applyLifecycle(event.lifecycle)
    onLifecycleAppliedForTesting?(event.lifecycle)
  }

  /// Fires after each applied lifecycle event: the subject's own completion
  /// signal for tests that must wait for the main-actor projection.
  var onLifecycleAppliedForTesting: (@MainActor (LocalPolishProcessManager.Lifecycle) -> Void)?
  /// Tests (#4845): a release of the shared server reached this runtime on the main actor.
  var onReleaseObservedForTesting: (@MainActor () -> Void)?

  func applyServerStateForTesting(_ state: LocalPolishProcessManager.ServerState) {
    applyLifecycle(LocalPolishProcessManager.Lifecycle(state: state))
  }

  /// #3988: a whole lifecycle, as the coordinator delivers it.
  func applyLifecycleForTesting(_ lifecycle: LocalPolishProcessManager.Lifecycle) {
    applyLifecycle(lifecycle)
  }

  /// Display version of an upgrade whose download is currently in flight, or
  /// nil when the download in flight is a FIRST install (#2109, founder
  /// 2026-08-17).
  ///
  /// Deliberately process-scoped and NOT persisted, which is the opposite
  /// choice from `lastPausedProjection` one screen down, so the difference is
  /// worth stating. That one measures a DURATION that outlives the process, so
  /// forgetting it across launches makes an exit unpairable. This one describes
  /// bytes moving right now: a download does not survive a quit, and a stale
  /// value read back at launch would label a fresh first install as an upgrade.
  /// Forgetting is the correct behaviour here.
  private var upgradeDownloadInFlight: EGOneUpgradeContext?

  private func applyInstallState(_ rawState: EGOneInstallState) {
    // #2966: the first install-state value is the launch seed; the health
    // gate opens once it has been applied (the dedupe guard below may skip
    // the recompute for a seed equal to the default, so this runs on exit,
    // not inside the guarded path).
    defer { installSeedResolved = true }
    // ENRICH BEFORE ANYTHING ELSE READS THE STATE, including the dedupe guard
    // below — otherwise the first tick and the enriched second tick differ only
    // in a field the guard does not compare, and the row keeps the unenriched
    // copy for the whole download.
    //
    // Upgrade-ness is a property of where we CAME FROM: `updatePaused` means a
    // working older revision is installed, so a download starting from there
    // replaces it. The adapter maps each tick statelessly and cannot see that.
    var state = rawState
    switch rawState {
    case .updatePaused(_, let targetVersion):
      // An upgrade is owed. Record it EVEN WITHOUT A VERSION: a manifest with
      // no `displayVersion` still means an upgrade, and storing a bare nil here
      // erased that fact entirely, so the row fell back to the FIRST-INSTALL
      // sentence mid-upgrade (cloud review P2 on 5fdd0d53).
      upgradeDownloadInFlight = EGOneUpgradeContext(displayVersion: targetVersion)
    case .downloading(let fraction, _):
      if let upgrade = upgradeDownloadInFlight {
        state = .downloading(fractionCompleted: fraction, upgrade: upgrade)
      }
    case .installed, .notInstalled, .paused:
      // Cleared only where the upgrade is genuinely OVER or was never running.
      // `.paused` and `.notInstalled` are first-install states by construction:
      // `notServingState` checks a surviving older revision FIRST, so a
      // cancelled UPGRADE maps to `.updatePaused` and never lands here.
      upgradeDownloadInFlight = nil
    case .failed:
      // DELIBERATELY NOT CLEARED (cloud review P2 on 5fdd0d53). `.failed`
      // accepts `startDownload()`, so Try Again after a network blip re-enters
      // `.downloading` — and clearing here made that retry render as a first
      // install, dropping the upgrade label exactly when a user is already
      // having a bad time. Harmless for a genuine first install, where nothing
      // was ever set.
      break
    case .verifying:
      // Sits between the last download tick and admission; clearing would drop
      // the label for the final stretch.
      break
    }
    applyEnrichedInstallState(state)
  }

  private func applyEnrichedInstallState(_ state: EGOneInstallState) {
    // PAUSED-RESIDENCY RECONCILIATION RUNS FIRST, before the UI dedupe below.
    //
    // The order matters and is not cosmetic (whole-diff review). At launch
    // `installState` starts `.notInstalled`, and a user who resolved their
    // pause while the app was closed gets a seed of `.notInstalled` too — the
    // same value. The UI guard would early-return on that equality and the
    // persisted pause would never close, leaving an entry with no exit for the
    // life of the install. Reconciling above the guard lets a non-paused
    // launch close a pause carried over from a previous one.
    //
    // `.verifying` is skipped entirely rather than mapped to nil: the
    // settings-open probe cycles updatePaused → verifying → updatePaused, and
    // treating the middle leg as a real value would emit an exit and a
    // re-entry on every visit to the panel. Measured behaviour, not a guess.
    if case .verifying = state {
      // Deliberately not `return`: the UI still needs the state below.
    } else {
      let projection = EGOnePausedInstallState.projection(of: state)
      if projection != lastPausedProjection {
        // Only when a paused state is involved on one side or the other. Two
        // non-paused states in succession are none of this event's business.
        if projection != nil || lastPausedProjection != nil {
          onEvent?(.pausedInstallStateChanged(projection))
        }
        lastPausedProjection = projection
      }
    }

    // Pure UI projection: the install-state stream drives the settings row and
    // health only. Server activation is triggered by EXPLICIT actions — launch
    // (`startIfActiveProvider`), provider switch, settings-open, and a
    // completed user download (`startDownload`) — never reactively from this
    // stream. Reactively re-activating here would loop: an in-flight
    // activation's own `ensureAvailable()` republishes `.admitted` → `.installed`
    // while the server is still `.stopped` (grounded r2 P1).
    //
    // #2109: the single UI-state owner. The adapter has TWO publication sites
    // — the launch seed and the observer replay — so neither is the authority;
    // both converge here. This guard makes a republish of the SAME state a
    // no-op for the UI, and that is ALL it does. Telemetry above deliberately
    // sits outside it.
    guard installState != state else {
      // #2966: a seed equal to the default still has to resolve health, or a
      // manifest blocker stays on the placeholder until the server seed lands
      // and that lands as a `not_running -> app_update_required` row.
      if !installSeedResolved { recomputeHealth() }
      return
    }
    installState = state
    recomputeHealth()
  }

  /// Last paused projection reported to telemetry (#2109). Tracked separately
  /// from `installState` because `.verifying` deliberately does not update it,
  /// and PERSISTED because a pause outlives the process: the whole point is a
  /// duration, and a tracker that resets on launch cannot pair an exit with
  /// the entry it belongs to.
  private var lastPausedProjection: EGOnePausedInstallState? {
    didSet {
      if let raw = lastPausedProjection?.rawValue {
        defaults.set(raw, forKey: self.pausedProjectionKey)
      } else {
        defaults.removeObject(forKey: self.pausedProjectionKey)
      }
    }
  }

  /// #2649: per-model, because two runtimes writing one key would each read the
  /// other's paused upgrade and emit an entry with no matching exit — the exact
  /// defect #2109 added this projection to fix. EG-1 keeps `eg1.` verbatim, so
  /// no persisted value moves and there is no migration.
  private let pausedProjectionKey: String
  private let defaults: UserDefaults

  private var serverState: LocalPolishProcessManager.ServerState = .stopped

  /// #4525: whether this engine's helper process is starting, running or not running, for the
  /// EG-1 size cards' memory bar. A read-only projection of `serverState`, never a second
  /// authority and never derived from `health`: a running helper can be yellow
  /// (`ready_unchecked`) or carry a failed probe and still hold its memory.
  public enum ServerActivity: Sendable, Equatable {
    case inactive, starting, ready
  }

  public var serverActivity: ServerActivity {
    switch serverState {
    case .starting: .starting
    case .ready: .ready
    case .stopped, .pausedForMemoryPressure, .failed, .stoppedOutside: .inactive
    }
  }
  /// The probe verdict and the endpoint it was measured on (#3988). Ordered
  /// delivery may skip a replacement's intermediate events, so the verdict is
  /// bound to the server it tested, never to "ready" in general.
  private var readyProbeVerdict: (endpoint: LocalPolishEndpoint, health: EGOneHealth)?
  private func applyLifecycle(_ lifecycle: LocalPolishProcessManager.Lifecycle) {
    serverState = lifecycle.state
    var sameServer = false
    if case .ready(let endpoint) = lifecycle.state {
      sameServer = readyProbeVerdict?.endpoint == endpoint
    }
    if !sameServer { readyProbeVerdict = nil }
    // #4845: a notice measured on a server that is gone waits for the new one's probe; the
    // completed download it belongs to is kept.
    if let notice = pendingDownloadNotice, lifecycle.state != .ready(notice.endpoint) {
      confirmedDownload = nil
    }
    // A new server came up that no activation of ours is about to probe (a start the coordinator
    // ran after a summary or a take): confirm a waiting download on it.
    if case .ready = lifecycle.state, !sameServer, dictationActivationsInFlight == 0 {
      scheduleDownloadConfirmation()
    }
    if let generation = lifecycle.outsideStopGeneration {
      // One sample per stop: a repeat of the same stop keeps its context.
      if unresolvedOutsideStop?.generation != generation {
        unresolvedOutsideStop = acceptOutsideStop(generation: generation)
      }
    } else {
      unresolvedOutsideStop = nil
    }
    recomputeHealth()
  }

  /// Cheap health projection from install + server state. The EXPENSIVE
  /// probe (`runHealthProbe`) upgrades yellow→green on demand only
  /// (on-activation + on-settings-open; no background polling).
  private func recomputeHealth() {
    if !activationBlockers.isEmpty {
      health = .red(
        reason: activationBlockers.contains("unknown_prompt_template")
          ? "app_update_required" : activationBlockers.joined(separator: ","))
      return
    }
    switch installState {
    case .notInstalled: health = .red(reason: "download_required")
    // #2109: an interrupted first install is not a failure — the user chose
    // it, and their progress is kept. Yellow, not red.
    case .paused: health = .yellow(reason: "download_paused")
    // A working older revision is on disk but the pinned one is not, so polish
    // is genuinely unavailable. RED is correct and deliberate: this is exactly
    // the silently-off state #2109 exists to stop hiding.
    case .updatePaused: health = .red(reason: "update_required")
    case .downloading: health = .yellow(reason: "downloading")
    case .verifying: health = .yellow(reason: "verifying")
    case .failed(let failure): health = .red(reason: failure.rawValue)
    case .installed:
      switch serverState {
      case .stopped: health = .yellow(reason: "not_started")
      case .starting: health = .yellow(reason: "starting")
      case .pausedForMemoryPressure: health = .yellow(reason: "paused_for_memory")
      // #3988: yellow, not red. The next dictation starts it again.
      case .stoppedOutside: health = .yellow(reason: "stopped_outside")
      case .failed(let reason): health = .red(reason: reason)
      // The probe verdict for THIS ready server, or an honest "ready, not yet
      // checked" (#3988): a probe skipped because a take holds the engine must
      // not leave "Starting" on a running server, nor claim a check passed.
      case .ready: health = readyProbeVerdict?.health ?? .yellow(reason: "ready_unchecked")
      }
    }
  }

  // MARK: - UI actions

  /// Start (or resume) the EG-1 download. Idempotent by construction: the
  /// shared controller single-flights per identity, so a double-tap joins the
  /// same attempt. Download telemetry (`attempt_started/completed`) flows
  /// through the shared engine now, not from here.
  public func startDownload() {
    guard let delivery else { return }
    // #2109: the decision lives on the state itself, exhaustively, so a future
    // case cannot silently render a button that does nothing when pressed.
    guard installState.acceptsDownloadStart else { return }
    Task {
      let outcome = await delivery.ensureAvailable()
      // A user-initiated download that completes while EG-1 is the selected
      // provider boots the server now, not at next relaunch (#1271 Codex r2).
      // Explicit here (not reactive from the state stream) so it fires exactly
      // once per completed download.
      if case .admitted = outcome, isActiveProvider?() == true {
        activateAndProbe()
      }
    }
  }

  public func cancelDownload() {
    guard let delivery else { return }
    Task { await delivery.cancel() }
  }

  /// Delete the model. Caller (settings) owns reverting the provider.
  /// Defers while a recording froze `.egOne` in its session config — the
  /// terminal pipeline transition retries via `retryPendingRemoval()`
  /// (#1271 matrix gap 3; same defer shape as switch-away deactivation).
  /// Returns the removal's task; nil when it deferred or had nothing to remove.
  @discardableResult
  public func removeModel() -> Task<Void, Never>? {
    guard let delivery else { return nil }
    if isPinnedInFlight?() == true {
      removalPending = true
      return nil
    }
    removalPending = false
    activationGeneration += 1
    lastMemoryComebackStartedAt = nil
    clearDownloadNotice()
    // Keep the user's Remove in the same intent order as provider switches.
    let intent = server.claimIntent()
    activeRemovalCount += 1
    return Task {
      defer { self.activeRemovalCount -= 1 }
      // The prior stop/delete split established why selection, rather than an
      // intent stamp, must still decide deletion after the awaited exclusion.
      // The stop can be superseded, and the two halves of this task do NOT
      // deserve the same guard. A superseded stop is harmless — the server is
      // running because somebody newer asked for it. A superseded DELETE
      // removes bytes, and if the newer intent was a switch to this very
      // engine it removes the model the user just picked.
      //
      // Intent is the wrong authority for that question, which is why this is
      // not the stamp check the stop uses: a newer intent about the OTHER
      // engine must not abandon this removal, or the model stays on disk with
      // nothing saying so. Selection is the question that decides whether
      // deleting is right, so selection is what is asked: every surface's saved
      // choice, not only dictation's (#4911, `isStillSelectedForRemoval`).
      //
      // Unset reads as "not selected" and the deletion proceeds: the user
      // asked for this explicitly, and refusing on a missing closure would
      // make removal unreachable rather than safe.
      // #3105: the coordinator now owns the entire stop-to-delete exclusion.
      // A lease that appears after the old MainActor refusal waits here; a
      // take that arrives later sees changing before it freezes.
      let claimed = await self.server.beginRemoval(for: self.modelID, intent: intent) {
        @MainActor [weak self] in self?.isStillSelectedForRemoval != true
      }
      // A saved selection vetoed the claim. No server was stopped by this removal.
      guard claimed else { return }
      if !self.isStillSelectedForRemoval {
        let base = await delivery.remove()
        // The adapter runs only on this base, so it goes with it, whether or
        // not the base's own deletion succeeded; each failure is its own line.
        let adapter = await self.removeLearnedWordAdapter?()
        let parts: [(String, ModelDeliveryController.RemoveOutcome?)] = [
          ("model", base), ("learned-word checker", adapter),
        ]
        for (part, outcome) in parts {
          if case .failed(let failure)? = outcome {
            await AppLogger.shared.log(
              "\(self.provider.displayName) Remove Model: \(part) removal failed: \(failure)",
              level: .info, category: "LLM")
          }
        }
      } else if self.isActiveProvider?() == true {
        // Reselection while the removal waited on a lease keeps the bytes.
        // Re-issue activation because the exclusive stop may have won after
        // the earlier activation; the coordinator defers it until endRemoval.
        // Only dictation's selection re-activates here: an import or a summary
        // starts its own engine when its work starts (#4911).
        self.activateAndProbe()
      }
      await self.server.endRemoval()
    }
  }

  /// Called on terminal pipeline states (alongside the deactivation retry).
  /// Idempotent: no-op unless a removal is actually pending. Returns the
  /// removal's task, if one started.
  @discardableResult
  public func retryPendingRemoval() -> Task<Void, Never>? {
    guard removalPending else { return nil }
    return removeModel()
  }

  /// #4911: the selection Remove Model's deletion asks, read before the claim and
  /// again after it. Dictation's alone when the composition root has not wired
  /// every surface (a closure that returns false is an answer, not unset).
  private var isStillSelectedForRemoval: Bool {
    isSelectedOnAnySurface?() ?? isActiveProvider?() ?? false
  }

  /// Monotonic activation token (#1271 Codex r5): ONLY `deactivate()` /
  /// `removeModel()` bump it, so an activation task that was suspended when
  /// the user switched away aborts instead of booting a multi-GB server for
  /// a provider that is no longer selected. `activateAndProbe()` itself must
  /// NOT bump it: concurrent activations are harmless (idempotent start,
  /// last probe wins), and cancelling the earlier one strands the launch
  /// probe when settings opens mid-start (#1271 Codex r6).
  private var activationGeneration = 0

  /// Full activation-probe pass: ensure the model is delivered + server
  /// running, then run the real inference probe. Called on provider
  /// activation and on settings-open. Safe to call concurrently: server start
  /// is idempotent (no-ops if starting/ready) and the last probe wins (#1271
  /// Codex r6); the generation token handles switch-away. The returned task is
  /// discardable in production and gives tests the exact completion signal.
  @discardableResult
  public func activateAndProbe(retriesAdapterFallback: Bool = false) -> Task<Void, Never>? {
    guard case .started(let activation) = beginDictationActivation(retriesAdapterFallback)
    else { return nil }
    return Task {
      await withTaskCancellationHandler {
        _ = await activation.value
      } onCancel: {
        activation.cancel()
      }
    }
  }

  /// #4845 LIFE-5: `activateAndProbe` with its outcome. A refusal before any work (the same
  /// refusals `activateAndProbe` answers with nil) is `.skipped`.
  @discardableResult
  public func activateForDictation(retriesAdapterFallback: Bool = false)
    -> Task<DictationActivationOutcome, Never>
  {
    switch beginDictationActivation(retriesAdapterFallback) {
    case .started(let activation): return activation
    case .refused(let skip): return Task { .skipped(skip) }
    }
  }

  private enum DictationActivationStart {
    case started(Task<DictationActivationOutcome, Never>)
    case refused(DictationActivationSkip)
  }

  private struct ProbeObservation: Sendable {
    enum Verdict: Sendable {
      case unchecked
      case measured(EGOneHealth, epoch: Int?)
    }

    let endpoint: LocalPolishEndpoint
    let verdict: Verdict
  }

  private enum ActivationCompletion: Sendable {
    case deferred
    case startupFailed(EGOneHealth?)
    case probe(ProbeObservation)
  }

  /// Use the same publication decision for the activation reply, download notice,
  /// and presenter. A live helper can be busy; an unavailable one is never ready.
  private func probeOutcome(
    _ observation: ProbeObservation, intent: Int?
  ) -> DictationActivationOutcome {
    guard !Task.isCancelled else { return .deferred }
    let busy = isSharedEngineBusy?() == true
    let epoch = sharedEngineAdmissionEpoch?()
    let admission = server.probeAdmission(
      for: modelID, endpoint: observation.endpoint, intent: intent)
    guard admission != .unavailable else { return .deferred }
    switch observation.verdict {
    case .unchecked: return .readyUnchecked
    case .measured(let health, let measuredEpoch):
      guard admission == .open, !busy, epoch == measuredEpoch else { return .readyUnchecked }
      return health == .green ? .ready(observation.endpoint) : .failed(health: health)
    }
  }

  /// The activation can suspend again after the probe to settle repair ownership,
  /// qualify a notice, and deliver the result to an awaiting caller.
  private func activationOutcome(
    _ completion: ActivationCompletion, generation: Int, intent: Int
  ) -> DictationActivationOutcome {
    guard !Task.isCancelled, generation == activationGeneration else { return .deferred }
    switch completion {
    case .deferred: return .deferred
    case .startupFailed(let health):
      return server.canPublishStartupFailure(for: modelID, intent: intent)
        ? .failed(health: health) : .deferred
    case .probe(let observation): return probeOutcome(observation, intent: intent)
    }
  }

  private func beginDictationActivation(_ retriesAdapterFallback: Bool)
    -> DictationActivationStart
  {
    // Choosing EG-1 cancels any deferred removal FIRST, even if activation
    // itself then bails on a blocker — otherwise remove-during-recording
    // followed by re-selecting EG-1 still deletes the model the user just
    // re-picked once the recording ends (#1271 seam review P1).
    removalPending = false
    // Refused, not deferred here: the sync layer owns the retry and already
    // has one pending for exactly this situation (a switch that arrived while
    // the other engine's take was in flight).
    if isBlockedByOtherPinnedSession?() == true { return .refused(.otherEnginePinned) }
    guard let manifest, activationBlockers.isEmpty else {
      // Blocked manifest = spawn will never run this session, so its
      // pre-spawn sweep never reaps a crash orphan; reap here (idle-gated
      // on the server actor, so it cannot touch a live child) (#1271 r11).
      sweepStaleServersAtLaunch()
      return .refused(.manifestBlocked)
    }
    let generation = activationGeneration
    let intent = server.claimActivationIntent(
      for: modelID, retriesAdapterFallback: retriesAdapterFallback)
    dictationActivationsInFlight += 1
    let (outcomes, reply) = AsyncStream<ActivationCompletion>.makeStream(
      bufferingPolicy: .bufferingOldest(1))
    // The task observing activation is disposable. The accepted selection owns the boot,
    // repair and probe across a hold, even if the observer returns deferred or is cancelled.
    Task {
      let outcome = await self.runDictationActivation(
        manifest: manifest, generation: generation, intent: intent,
        retriesAdapterFallback: retriesAdapterFallback,
        onHold: {
          reply.yield(.deferred)
          reply.finish()
        })
      // Complete the handoff in the same main-actor turn as the final liveness check.
      // Repair bookkeeping can leave this actor only after handing off the result.
      reply.yield(outcome)
      reply.finish()
      #if DEBUG
        self.onDictationActivationSettledForTesting?(
          self.activationOutcome(outcome, generation: generation, intent: intent))
      #endif
      await self.server.dictationSelectionFinished(intent: intent)
    }
    return .started(
      Task {
        for await completion in outcomes {
          return self.activationOutcome(completion, generation: generation, intent: intent)
        }
        return .deferred
      })
  }

  #if DEBUG
    var onDictationActivationSettledForTesting: (@MainActor (DictationActivationOutcome) -> Void)?
    var beforeProbePublicationForTesting: (@MainActor (LocalPolishEndpoint) async -> Void)?
  #endif

  private func runDictationActivation(
    manifest: LocalPolishManifestFacts, generation: Int, intent: Int,
    retriesAdapterFallback: Bool, onHold: @escaping @Sendable () -> Void
  ) async -> ActivationCompletion {
    defer {
      self.dictationActivationsInFlight -= 1
      if self.dictationActivationsInFlight == 0, self.downloadConfirmationRequestedAgain {
        self.downloadConfirmationRequestedAgain = false
        self.scheduleDownloadConfirmation()
      }
    }
    if let confirmation = self.downloadConfirmation {
      self.downloadConfirmationRequestedAgain = true
      confirmation.cancel()
      await confirmation.value
    }
    guard !Task.isCancelled, generation == self.activationGeneration else { return .deferred }
    let start = await self.startServerIfInstalled(
      generation: generation, intent: intent, retriesAdapterFallback: retriesAdapterFallback,
      onHold: onHold)
    guard !Task.isCancelled, generation == self.activationGeneration else { return .deferred }
    let endpoint: LocalPolishEndpoint?
    switch start {
    case .deferred: return .deferred
    case .failed: return .startupFailed(self.health)
    case .probe(let event):
      if case .ready(let live) = event.lifecycle.state { endpoint = live } else { endpoint = nil }
      receive(event)
    }
    guard let family = manifest.promptFamily else {
      guard let endpoint else { return .deferred }
      return .probe(.init(endpoint: endpoint, verdict: .unchecked))
    }
    while !Task.isCancelled, generation == activationGeneration {
      // The completed download this probe may confirm is the one known BEFORE it runs.
      let download = completedDownload
      guard
        let outcome = await probeForDictation(
          family: family, endpoint: endpoint, intent: intent, onHold: onHold,
          downloadID: download?.id,
          stillCurrent: { generation == self.activationGeneration && !Task.isCancelled }
        )
      else { return .deferred }
      await qualifyDownloadNotice(outcome, for: download, intent: intent)
      guard !Task.isCancelled, generation == activationGeneration else { return .deferred }
      switch server.probeAdmission(for: modelID, endpoint: outcome.endpoint, intent: intent) {
      case .held:
        onHold()
        await server.waitForSelectionProbe(modelID, intent: intent)
        continue
      case .unavailable:
        // Only the selection gate decides whether the replacement still owes a check.
        continue
      case .open: break
      }
      // A download that completed while this activation ran gets its own confirmation.
      if completedDownload != nil, completedDownload != download {
        scheduleDownloadConfirmation()
      }
      return .probe(outcome)
    }
    return .deferred
  }

  /// Nonexclusive inference. Keep the endpoint and admission epoch with the result until
  /// publication. The epoch detects work that claimed and released the engine mid-probe.
  private func probeForDictation(
    family: PromptFamily, endpoint: LocalPolishEndpoint?, intent: Int? = nil,
    onHold: (@Sendable () -> Void)? = nil, downloadID: UUID? = nil,
    stillCurrent: @MainActor () -> Bool
  ) async -> ProbeObservation? {
    let unchecked = endpoint.map { ProbeObservation(endpoint: $0, verdict: .unchecked) }
    let operation = engine.makeHealthProbe(modelID, family)
    while stillCurrent(), !Task.isCancelled {
      let busy = isSharedEngineBusy?() == true
      let epochBefore = sharedEngineAdmissionEpoch?()
      let result: EGOneHealth
      let tested: LocalPolishEndpoint
      if let intent, let onHold {
        switch await server.attemptSelectionProbe(
          modelID, intent: intent, engineBusy: busy, epoch: epochBefore, downloadID: downloadID,
          operation: operation
        ) {
        case .waiting:
          onHold()
          await server.waitForSelectionProbe(modelID, intent: intent)
          continue
        case .retry: continue
        case .busy(let live): return ProbeObservation(endpoint: live, verdict: .unchecked)
        case .unavailable: return nil
        case .measured(let event, let health):
          guard stillCurrent(), case .ready(let live) = event.lifecycle.state else { return nil }
          tested = live
          result = health
          receive(event)
        }
      } else {
        guard !busy, let endpoint else { return unchecked }
        guard
          let health = await server.probeHealth(modelID, expecting: endpoint, operation: operation)
        else { return stillCurrent() ? unchecked : nil }
        tested = endpoint
        result = health
      }
      #if DEBUG
        if let beforeProbePublicationForTesting {
          await beforeProbePublicationForTesting(tested)
        }
      #endif
      guard stillCurrent() else { return nil }

      let observed = ProbeObservation(
        endpoint: tested, verdict: .measured(result, epoch: epochBefore))
      let stillServingUnchecked = ProbeObservation(endpoint: tested, verdict: .unchecked)
      switch probeOutcome(observed, intent: intent) {
      case .ready, .failed: break
      case .readyUnchecked: return stillServingUnchecked
      case .deferred:
        if intent != nil { continue }
        return nil
      case .skipped: return nil
      }
      acceptProbeResult(result, for: tested)
      guard readyProbeVerdict?.endpoint == tested, readyProbeVerdict?.health == result else {
        return stillServingUnchecked
      }
      return observed
    }
    return nil
  }

  // MARK: - #4845 LIFE-5: the download-complete notice

  /// A download this process completed for the current selection, not yet confirmed ready: its
  /// id and the exact artifact (revision) delivery admitted.
  private struct CompletedDownload: Equatable {
    let id: UUID
    let artifact: ModelIdentity
  }
  private var completedDownload: CompletedDownload?
  private var completedDownloadID: UUID? { completedDownload?.id }
  /// Dictation activations running now; each probes the server it starts, so a server they bring
  /// up needs no separate confirmation.
  private var dictationActivationsInFlight = 0
  /// #4845: counts the shared server becoming free (any model's valid release), so the pill's
  /// presenter can try again when admission reopens without the notice itself changing.
  public private(set) var sharedServerReleases = 0
  private struct ConfirmedDownload {
    let notice: PolishDownloadNotice
    let observation: ProbeObservation
  }

  /// The notice and the exact probe that qualified it, waiting for the presenter.
  private var confirmedDownload: ConfirmedDownload?
  public var pendingDownloadNotice: PolishDownloadNotice? { confirmedDownload?.notice }
  /// The one confirmation in flight. A request while it runs is remembered and run once after it.
  private var downloadConfirmation: Task<Void, Never>?
  private var downloadConfirmationRequestedAgain = false

  /// #4845 LIFE-5: delivery fetched, verified and promoted this model's bytes in this process
  /// (`EGOneDeliveryAdapter.observeCompletedTransfers`). For the current selection that is the
  /// one completed download a notice can belong to; it qualifies only on a probe that passes
  /// after this point, never on a verdict taken before it (an upgrade's older server).
  func transferCompleted(artifact: ModelIdentity? = nil) {
    guard isActiveProvider?() == true, let artifact = artifact ?? delivery?.modelIdentity else {
      return
    }
    completedDownload = CompletedDownload(id: UUID(), artifact: artifact)
    confirmedDownload = nil
    // The activation `startDownload` begins probes after it boots; if a server is already ready
    // (an activation that finished first), confirm on it now.
    scheduleDownloadConfirmation()
  }

  /// A green probe turns `download` (the completed download known before that probe ran) into a
  /// notice only if it is still the current one, the selection is unchanged, and the probed server
  /// runs exactly the artifact that download admitted (an upgrade's older revision never does).
  /// Every fact is read again after the coordinator hop, and the notice is set with no suspension
  /// after that read. A notice measured on a replaced server gives way to the new verdict.
  private func qualifyDownloadNotice(
    _ observation: ProbeObservation, for download: CompletedDownload?, intent: Int? = nil
  ) async {
    guard case .ready(let endpoint) = probeOutcome(observation, intent: intent),
      let download, completedDownload == download,
      !hasCurrentDownloadNotice, isActiveProvider?() == true
    else { return }
    let artifact = await server.residentArtifact(for: modelID, endpoint: endpoint)
    guard artifact == download.artifact, completedDownload == download,
      case .ready = probeOutcome(observation, intent: intent),
      !hasCurrentDownloadNotice, isActiveProvider?() == true,
      case .ready(let live) = serverState, live == endpoint,
      readyProbeVerdict?.endpoint == endpoint, readyProbeVerdict?.health == .green
    else { return }
    confirmedDownload = ConfirmedDownload(
      notice: PolishDownloadNotice(id: download.id, model: modelID, endpoint: endpoint),
      observation: observation)
  }

  private func clearDownloadNotice() {
    completedDownload = nil
    confirmedDownload = nil
  }

  /// The presenter's check just before showing `notice`: still this selection's model, on the
  /// same live server with its passed verdict, and dictation can use the server (no summary holds
  /// it).
  public func isCurrent(_ notice: PolishDownloadNotice) async -> Bool {
    isLive(notice)
  }

  /// The synchronous check before rendering uses the original probe, including its epoch.
  public func isLive(_ notice: PolishDownloadNotice) -> Bool {
    noticeHasCurrentProbe(notice)
      && server.dictationAdmissionOpenNow(for: modelID, endpoint: notice.endpoint)
  }

  private func noticeHasCurrentProbe(_ notice: PolishDownloadNotice) -> Bool {
    guard let confirmedDownload, confirmedDownload.notice == notice,
      isActiveProvider?() == true,
      case .ready(let endpoint) = serverState, endpoint == notice.endpoint,
      readyProbeVerdict?.endpoint == endpoint, readyProbeVerdict?.health == .green
    else { return false }
    return probeOutcome(confirmedDownload.observation, intent: nil) == .ready(endpoint)
  }

  private var hasCurrentDownloadNotice: Bool {
    pendingDownloadNotice.map { noticeHasCurrentProbe($0) } ?? false
  }

  /// The overlay presented `notice`: spend it. A stale or repeated acknowledgment (another id)
  /// changes nothing.
  public func acknowledgeDownloadNotice(_ id: UUID) {
    guard pendingDownloadNotice?.id == id, completedDownloadID == id else { return }
    clearDownloadNotice()
  }

  /// After a summary reservation or the final lease is released: one probe on the server that is
  /// already running, for a completed download still waiting for its confirmation. Never boots,
  /// never waits for a take, and runs at most once at a time.
  private func scheduleDownloadConfirmation() {
    if dictationActivationsInFlight > 0 || downloadConfirmation != nil {
      downloadConfirmationRequestedAgain = completedDownload != nil
      return
    }
    guard let download = completedDownload,
      !hasCurrentDownloadNotice,
      isActiveProvider?() == true, let family = manifest?.promptFamily, activationBlockers.isEmpty
    else { return }
    let generation = activationGeneration
    let epochAtSchedule = sharedEngineAdmissionEpoch?()
    let quiet = downloadConfirmationQuietPeriod
    downloadConfirmationRequestedAgain = false
    downloadConfirmation = Task {
      // A take often follows the moment the engine frees up; the probe waits for a quiet
      // period first, and stands aside when a take used the engine meanwhile (the next release
      // asks again). A claim during the probe cancels it (`standDownDownloadConfirmation`), so a
      // confirmation never makes a take wait for it.
      if quiet > .zero { try? await Task.sleep(for: quiet) }
      // Read again after the wait: an activation may have confirmed and spent this download.
      let stillWaiting =
        self.completedDownload == download
        && !self.hasCurrentDownloadNotice
      let quietHeld =
        !Task.isCancelled && self.isSharedEngineBusy?() != true
        && self.sharedEngineAdmissionEpoch?() == epochAtSchedule
      if stillWaiting, quietHeld, self.dictationActivationsInFlight == 0,
        case .ready(let endpoint) = self.serverState
      {
        let outcome = await self.probeForDictation(family: family, endpoint: endpoint) {
          generation == self.activationGeneration && self.completedDownload == download
            && self.isActiveProvider?() == true
        }
        if let outcome { await self.qualifyDownloadNotice(outcome, for: download) }
      }
      self.downloadConfirmation = nil
      if self.downloadConfirmationRequestedAgain {
        self.downloadConfirmationRequestedAgain = false
        self.scheduleDownloadConfirmation()
      }
    }
  }

  /// How long a confirmation waits for the engine to stay free before probing (tests: zero).
  var downloadConfirmationQuietPeriod: Duration = .seconds(5)

  /// #4845: the shared engine was released (any holder, any ending, including a cancelled or
  /// too-short take that never held the polish server): a completed download still waiting for
  /// its confirmation asks now.
  public func confirmPendingDownload() { scheduleDownloadConfirmation() }

  /// #4845: the shared engine was just claimed. The confirmation in flight is cancelled (its
  /// request to the helper ends at the next generation round) and asks again at the next release.
  public func standDownDownloadConfirmation() {
    guard let confirmation = downloadConfirmation else { return }
    confirmation.cancel()
    downloadConfirmationRequestedAgain = false
  }

  /// Tests: waits for the confirmation in flight and any one it scheduled after itself.
  func awaitDownloadConfirmationForTesting() async {
    while let confirmation = downloadConfirmation { await confirmation.value }
  }

  /// Tests: the download this process completed and has not yet spent, if any.
  var completedDownloadIDForTesting: UUID? { completedDownloadID }

  /// A probe verdict lands only on the server it measured (#3988).
  func acceptProbeResult(_ result: EGOneHealth, for endpoint: LocalPolishEndpoint) {
    guard case .ready(let current) = serverState, current == endpoint else { return }
    readyProbeVerdict = (endpoint, result)
    health = result
  }

  /// Brings this engine up for a take's cleanup. The chain calls it once the words
  /// exist, never at the key press: a model load beside the capture froze a full Mac
  /// for 9 to 19 s and lost the first words (#5537). The caller bounds the wait.
  ///
  /// #3988: if something outside the app stopped this engine's server, start it
  /// again, so the dictation is polished. #5537: the same for a server a critical
  /// memory event stopped, under the rules of `comeBackFromMemoryPause`. A crash
  /// give-up and a deliberate stop keep their own owners.
  ///
  /// #3853: then ask a sleeping EG-1 helper to load its model, so the take's polish
  /// and learned-word check find it ready. A helper that is not running or already
  /// awake costs one quick answer, and every failure is silent (the polish request
  /// wakes the helper by itself, only later).
  ///
  /// The take's engine may no longer be the selected one, so a take that
  /// pinned it still counts (same rule as `adapterAvailabilityDidChange`). The
  /// decision reads the coordinator's lifecycle, not this runtime's display
  /// copy, which can still say ready when the stop has not reached it yet.
  public func loadForTake() async {
    guard isActiveProvider?() == true || isPinnedInFlight?() == true else { return }
    let generation = activationGeneration
    switch await server.lifecycle(for: modelID).state {
    case .stoppedOutside:
      // A switch away while the lifecycle was read cancels the recovery. So does a removal
      // waiting for this take: any start cancels it (`beginDictationActivation`).
      guard generation == activationGeneration, !removalPending else { return }
      await activateAndProbe()?.value
    case .pausedForMemoryPressure:
      await comeBackFromMemoryPause(generation: generation)
    case .stopped, .starting, .ready, .failed:
      break
    }
    // A caller that stopped waiting asks for no load.
    guard !Task.isCancelled, provider == .egOne, let endpoint = await activeEndpoint() else {
      return
    }
    await LocalPolishWake.send(to: endpoint)
  }

  /// #5537: starts a memory-paused server for a take when memory reads normal now, nothing
  /// holds the engine, and no comeback load started in the last 10 minutes. A held engine is
  /// skipped, not queued: a queued start would run later, maybe during a recording. Each
  /// skip writes one log line with its reason.
  private func comeBackFromMemoryPause(generation: Int) async {
    let held = await server.wouldQueueStart
    // A switch away while the coordinator was asked cancels the comeback, and so does a
    // removal waiting for this take: any start cancels it (`beginDictationActivation`).
    guard generation == activationGeneration, !removalPending else { return }
    let level = memoryPressureLevel?()
    let now = currentInstant()
    let skip: String? =
      if level != .normal {
        "memory level \(level?.rawValue ?? "unreadable")"
      } else if held {
        "the engine is held or changing"
      } else if let last = lastMemoryComebackStartedAt,
        last.duration(to: now) < Self.memoryComebackSpacing
      {
        "a comeback started less than 10 minutes ago"
      } else {
        nil
      }
    if let skip {
      logMemoryComeback("skipped: \(skip)")
      return
    }
    // Nil is a refusal before anything started, so it must not use up the 10 minutes.
    guard let activation = activateAndProbe() else {
      logMemoryComeback("skipped: the start was refused")
      return
    }
    lastMemoryComebackStartedAt = now
    logMemoryComeback("starting, memory level normal")
    await activation.value
  }

  /// Not awaited: nothing may suspend between the decision above and the start.
  private func logMemoryComeback(_ outcome: String) {
    let line = "\(provider.displayName) comeback after a memory pause \(outcome)"
    Task { await AppLogger.shared.log(line, level: .info, category: "LLM") }
  }

  /// Launch-time entry: called by the composition root when the persisted
  /// provider is EG-1 — the server must come up without the settings view
  /// ever opening.
  public func startIfActiveProvider() {
    activateAndProbe()
  }

  /// Automatic legacy replacement completed (#1386 PR-1, PR #1500 cloud P1):
  /// an explicit activation trigger parallel to a completed user download
  /// (`startDownload`'s admitted branch). The runtime owns the policy and
  /// starts only when EG-1 is the live effective provider. Never called
  /// reactively from the install-state stream (activation-loop precedent
  /// above). Non-admitted cancellation, failure, or decline boots nothing;
  /// admission-winning races retain the trusted model and may activate
  /// normally. Returns the activation task when the live-provider guard passes.
  @discardableResult
  public func activateAfterAutomaticReplacementIfNeeded() -> Task<Void, Never>? {
    guard isActiveProvider?() == true else { return nil }
    return activateAndProbe()
  }

  /// Orphan reap for no-spawn paths (#1271 confirm round + r11): a crash
  /// bypasses `applicationWillTerminate`, and when nothing spawns this
  /// session (provider not EG-1, model missing, manifest blocked) the
  /// in-spawn sweep never runs — the orphaned multi-GB child would live
  /// until EG-1 next activates. Routed through the server actor's
  /// idle-gated reap, so it can never race or kill a live/starting child.
  /// Composition-root + internal activation paths only (tests construct
  /// with fake binary paths a pkill must never see).
  public func sweepStaleServersAtLaunch() {
    guard let serverBinaryURL else { return }
    let path = serverBinaryURL.path
    Task {
      await self.registerProcessFailureObserver()
      await self.server.reapOrphansIfIdle(binaryPath: path, initiator: self.provider)
    }
  }

  /// Provider switched away: free the RAM (isolate-limbs).
  public func deactivate() {
    activationGeneration += 1
    // #5537: the user changed the choice, so the next pause starts fresh.
    lastMemoryComebackStartedAt = nil
    // #4845: "on for your next dictation" is no longer true once the user switched away.
    clearDownloadNotice()
    // The switch-away and the matching switch-to are separate tasks, and Swift
    // does not order them. Claiming both stamps here, on the main actor, is
    // what makes the later request win regardless of which task runs first.
    let intent = server.claimIntent()
    Task { await self.server.transition(to: .idle(self.modelID), intent: intent) }
  }

  /// Delivery calls this when admission changes. The coordinator compares the
  /// new boot request with the resident process and defers if a take pins it.
  @discardableResult
  public func adapterAvailabilityDidChange() -> Task<Void, Never>? {
    guard isActiveProvider?() == true || isPinnedInFlight?() == true
    else { return nil }
    return activateAndProbe(retriesAdapterFallback: true)
  }

  /// Called by the existing take/import release path, after its pin clears.
  public func retryPendingAdapterReconfiguration() {
    Task { await server.retryDeferredReconfiguration() }
  }

  public func checkerFailureReason() async -> LocalPolishProcessManager.CheckerFailureReason? {
    await server.checkerFailureReason(for: modelID)
  }

  /// App-quit path (#1271 Codex r1 P1): `applicationWillTerminate` cannot
  /// await into the server actor, and `Process` children are NOT killed
  /// when the parent exits — kill synchronously or orphan a multi-GB
  /// server. Crash orphans are reaped by the stale-sweep on next start.
  public func terminateServerForAppQuit() {
    server.terminateForAppQuit()
  }

  /// Adopt-if-present THEN boot (#1348 §16.4, refined grounded r4 P2): a legacy
  /// byte-correct `.gguf` has NO shared admission marker until it is validated
  /// + admitted in place, so a pure marker check would never boot an existing
  /// user's EG-1 on the first launch of this build — `adoptIfPresent()` does
  /// that in-place admission. Crucially it NEVER fetches: activation (launch /
  /// provider-switch / settings-open) must not start a multi-GB download behind
  /// the user's back — only the explicit Download button (`startDownload`)
  /// fetches. Delivery may continue after a provider switch-away, but the boot
  /// is generation-gated.
  private func startServerIfInstalled(
    generation: Int, intent: Int, retriesAdapterFallback: Bool,
    onHold: @escaping @Sendable () -> Void
  ) async -> LocalPolishServerCoordinator.StartResult {
    guard let manifest, let delivery, let serverBinaryURL else { return .failed(repair: nil) }
    let admitted = await delivery.adoptIfPresent()
    guard generation == activationGeneration, !Task.isCancelled else { return .deferred }
    guard admitted else {
      if let live = await server.reuseResidentSelection(modelID, intent: intent) { return live }
      await registerProcessFailureObserver()
      await server.reapOrphansIfIdle(binaryPath: serverBinaryURL.path, initiator: provider)
      return .failed(repair: nil)
    }
    func boot(canRepair: Bool) async -> LocalPolishServerCoordinator.StartResult {
      // An admitted model whose location no longer resolves still earns one validation, but
      // only once the coordinator has accepted that selection.
      guard let modelURL = admittedLaunchLocation(delivery) else {
        guard await server.acceptSelectionWithoutLaunch(modelID, intent: intent),
          generation == activationGeneration
        else { return .deferred }
        return .failed(repair: canRepair ? .admittedLocationMissing : nil)
      }
      await registerProcessFailureObserver()
      let configuration = await makeServerConfiguration(
        serverBinaryURL: serverBinaryURL, modelURL: modelURL, contextTokens: manifest.contextTokens,
        artifactIdentity: delivery.modelIdentity)
      guard generation == activationGeneration, !Task.isCancelled else { return .deferred }
      return await server.startForDictation(
        LocalPolishTarget(
          configuration: configuration, retriesAdapterFallback: retriesAdapterFallback),
        intent: intent, canRepair: canRepair, onHold: onHold)
    }
    let first = await boot(canRepair: true)
    guard case .failed(let evidence?) = first else { return first }
    switch await server.claimCacheRepair(modelID, intent: intent, evidence: evidence) {
    case .stale: return .deferred
    case .spent: return first
    case .granted: break
    }
    guard generation == activationGeneration, !Task.isCancelled else {
      await server.cacheRepairReadFinished(intent: intent, admitted: nil)
      return .deferred
    }
    let repair = await delivery.repair()
    let repaired: Bool
    if case .admitted = repair { repaired = true } else { repaired = false }
    await server.cacheRepairReadFinished(intent: intent, admitted: repaired)
    guard await server.ownsSelection(modelID, intent: intent),
      generation == activationGeneration, !Task.isCancelled
    else { return .deferred }
    guard repaired else { return first }
    return await boot(canRepair: false)  // Same user intent and spent repair budget.
  }

  /// The location the engine launches the admitted model from: the composition root's answer
  /// when it gave one, else delivery's entrypoint file.
  private func admittedLaunchLocation(_ delivery: EGOneDeliveryAdapter) -> URL? {
    guard let launchLocation else { return delivery.installedArtifactURL }
    return launchLocation()
  }

  /// Internal seam tests can use without staging a multi-shard base model.
  func makeServerConfiguration(
    serverBinaryURL: URL, modelURL: URL, contextTokens: Int, artifactIdentity: ModelIdentity
  ) async -> LocalPolishProcessManager.Configuration {
    // Each bundled engine's runtime owns its own adapter provider (#3105: EG-1's
    // eg1c, S1-mini's D5); a runtime built without one boots without an adapter.
    let adapterURL = await learnedWordAdapterProvider()
    // #4473: the engine builds the configuration; this runtime supplies its own identity and
    // the admitted values, once.
    let configuration = engine.makeLaunchConfiguration(
      modelID, artifactIdentity, serverBinaryURL, modelURL, contextTokens, adapterURL)
    // A path the server cannot take boots the engine without its checker, and
    // the endpoint must then not claim an adapter the requests would name.
    if adapterURL != nil, configuration.spec.learnedWordAdapterURL == nil {
      await AppLogger.shared.log(
        "Learned-word checker adapter not loaded: its path holds ',' or ':'",
        level: .info, category: "LLM")
    }
    return configuration
  }

  // MARK: - EGOneEndpointProviding (pipeline seam)

  public func activeEndpoint() async -> LocalPolishEndpoint? {
    await server.endpoint(for: modelID)
  }

  public func beginPolishAttempt(takeID: String?) async -> LocalPolishAttempt {
    let (admission, availability) = await server.admitPolish(for: modelID, takeID: takeID)
    return LocalPolishAttempt(
      admission: admission, endpoint: availability.endpoint,
      missedOutsideStop: availability.outstandingOutsideStop.map(outsideStopContext(generation:))
        ?? availability.outstandingMemoryPause.map(memoryPauseContext(generation:)),
      recoveryOutsideStop: availability.recoveryOutsideStop.map(outsideStopContext(generation:)))
  }

  public func memoryPauseMiss() async -> OutsideStopContext? {
    let attempt = await beginPolishAttempt(takeID: nil)
    if case .granted(let lease) = attempt.admission { await releaseLocalServerLease(lease) }
    return attempt.missedOutsideStop?.cause == .pausedForMemory ? attempt.missedOutsideStop : nil
  }

  /// #5646: only a critical event pauses the server, so the level needs no sample.
  private func memoryPauseContext(generation: Int) -> OutsideStopContext {
    OutsideStopContext(
      provider: provider, generation: generation, memoryPressure: .critical,
      cause: .pausedForMemory)
  }

  /// The stop's context with the pressure sampled when the main actor accepted
  /// it, or unknown when that has not happened yet. Never a new sample.
  func outsideStopContext(generation: Int) -> OutsideStopContext {
    OutsideStopContext(
      provider: provider, generation: generation,
      memoryPressure: lastSampledOutsideStop?.generation == generation
        ? lastSampledOutsideStop?.memoryPressure : nil)
  }

  /// A hold for requests: a learned-word check (#3105). Polish takes its own through
  /// `beginPolishAttempt`.
  public func acquireLocalServerLease() async -> LocalPolishLeaseAdmission {
    await server.acquireLease(for: modelID, purpose: .inference)
  }

  /// #4319: a file import's whole-run hold. It sends nothing itself, so a summary never drains
  /// it; it waits for the import to end instead.
  public func acquireLocalServerResidency() async -> LocalPolishLeaseAdmission {
    await server.acquireLease(for: modelID, purpose: .residency)
  }

  #if DEBUG
    /// #4319 DEBUG: this engine's server slots (Live UAT evidence only).
    public func observeServerSlotsForDebug() async -> EGOneSlotObservation {
      await server.observeSlotsForDebug(
        for: modelID, operation: engine.inspectSlots)
    }
  #endif

  // MARK: - #4319: lending the server to an EnviousMeet summary

  /// Closes the shared server to every other request and waits for admitted ones to finish.
  public func reserveServerForSummary() async -> LocalPolishReservationOutcome {
    await server.reserveForSummary(modelID)
  }

  public func releaseServerReservation(_ reservation: LocalPolishSummaryReservation) async {
    await server.releaseSummaryReservation(reservation)
    retryPendingRemoval()
  }

  /// Loads this runtime's model for the summary holding `reservation`, evicting the other
  /// bundled model if it is resident, and returns the endpoint, or nil when the model is not
  /// installed, blocked, or did not come up. Independent of the dictation selection and its
  /// activation generation: a provider switch during the summary is deferred by the
  /// reservation, not raced here. No health probe (the reservation would refuse it) and no
  /// repair pass: a failed start fails this summary, which the user can write again.
  public func activateForSummary(
    _ reservation: LocalPolishSummaryReservation
  ) async -> LocalPolishEndpoint? {
    guard reservation.model == modelID, let manifest, let delivery,
      let serverBinaryURL, activationBlockers.isEmpty
    else { return nil }
    let intent = server.claimIntent()
    guard await delivery.adoptIfPresent(), let modelURL = admittedLaunchLocation(delivery) else {
      return nil
    }
    await registerProcessFailureObserver()
    let configuration = await makeServerConfiguration(
      serverBinaryURL: serverBinaryURL, modelURL: modelURL,
      contextTokens: manifest.contextTokens, artifactIdentity: delivery.modelIdentity)
    await server.transition(
      to: .run(LocalPolishTarget(configuration: configuration)),
      intent: intent, reservation: reservation)
    return await server.endpoint(for: modelID)
  }

  public func releaseLocalServerLease(_ lease: LocalPolishServerLease) async {
    await server.releaseLease(lease)
    retryPendingRemoval()
  }

  // MARK: - Helpers

  static func healthLabel(_ health: EGOneHealth) -> String {
    switch health {
    case .green: return "green"
    case .yellow: return "yellow"
    case .red: return "red"
    }
  }

  static func healthReason(_ health: EGOneHealth) -> String? {
    switch health {
    case .green: return nil
    case .yellow(let reason), .red(let reason): return reason
    }
  }
}
