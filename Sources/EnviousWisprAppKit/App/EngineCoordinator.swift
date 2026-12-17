import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation
import Observation

/// Telemetry Bible Phase 2 (#1171) — the single App-owned owner of ASR-engine
/// selection, status, and switching.
///
/// Before this, "which engine is selected / active / ready / busy" and the
/// switch operation itself were scattered across 8+ sites with no owner; the
/// first #1171 fix piled three stored "want" copies onto `PipelineSettingsSync`
/// and drove them from five racing async triggers, which lost six review rounds
/// to timing bugs. The root causes (Codex architecture review + council): (a)
/// duplicate want-state that drifts, (b) too many racing triggers, (c) no owner
/// of engine status. `@MainActor` does NOT serialize across the `await` inside
/// `switchBackend` (it suspends to unload the old engine), so "one serial
/// worker" was never actually serial.
///
/// This coordinator fixes all three:
/// - It is the SOLE production caller of `asrManager.switchBackend(to:)`.
/// - The user's choice is read LIVE from `settings.selectedSpeechModel`; there is
///   no stored duplicate of the target (pending-switch is DERIVED as
///   `selected != active`).
/// - Switches are strictly single-in-flight via ONE consumer over an
///   `AsyncStream<PokeReason>` (`.bufferingNewest(1)`), so a flurry of pokes
///   coalesces into one re-evaluation and rapid toggles collapse to latest-wins.
/// - It holds `isSwitching` across the whole `await`, which recovery-start and
///   record-start both respect (heart-path safety).
///
/// Limb-adjacent control plane, not heart: if it fails, the active engine keeps
/// transcribing. Carries minimal state (the published `EngineStatus` snapshot +
/// a telemetry deferred-epoch marker); it orchestrates injected services and
/// builds nothing. Ownership rationale: `docs/feature-requests/issue-1171-…`.
@MainActor
@Observable
final class EngineCoordinator {

  /// Why the worker was poked. The reason is informational (every poke runs the
  /// same reconcile); it documents the trigger and keeps the poke-source set
  /// (status-invalidation contract, §5) auditable.
  enum PokeReason: Sendable {
    case settingsChanged
    case driverStateChanged
    case recoveryComplete
    case warmCompleted
    case setupStateChanged
    case launch
    /// #3546 A3: Ultra was admitted in the background while v3 serves.
    case parakeetUpgradeOwed
  }

  /// Injected reads + operations. Bundling them keeps the coordinator a thin
  /// policy object (it owns no drivers) and makes every race deterministically
  /// unit-testable with fakes (fake want / active / busy / recovering /
  /// installed / readiness, a recording-free switch fn, a programmable warm fn).
  struct Dependencies {
    /// The user's live selection (`settings.selectedSpeechModel`).
    let selectedModel: @MainActor () -> SpeechModelID
    /// The actually-active model (#5414): the manager's engine family and, for Cohere, the size
    /// its backend holds. Comparing models makes Large to Small a real switch.
    let activeModel: @MainActor () -> SpeechModelID
    /// A given engine's normalized readiness (the matching driver's).
    let readiness: @MainActor (ASRBackendType) -> ASREngineReadiness
    /// Whether a given engine's pipeline is recording/transcribing/polishing.
    let isEngineActive: @MainActor (ASRBackendType) -> Bool
    /// Whether crash recovery is replaying on the shared engine.
    let isRecovering: @MainActor () -> Bool

    /// #2648 — whether a file import is using the shared engine right now.
    ///
    /// A THIRD workload joined the set gate 5 and gate 6 were written for, and
    /// neither could see it: with both dictation drivers idle and recovery
    /// false, a switch proceeded and `asrManager.switchBackend` unloaded the
    /// backend the import's own `transcribe` call was executing on. A 40-minute
    /// file would fail after decoding. Found by cloud review.
    ///
    /// Defaults to "not running" so every existing construction keeps today's
    /// behaviour rather than silently gaining a new deferral.
    var isFileImportRunning: @MainActor () -> Bool = { false }
    /// #3546 A3: the shared `EngineLease` has a holder; read only by the Ultra activation gate.
    var isEngineHeld: @MainActor () -> Bool = { false }
    /// #3972: EnviousMeet's own Parakeet engine is loaded, or one of its pass units (speech,
    /// speakers, compose) is running. Read only by the Ultra activation gate: retiring the old
    /// install would wait on the meeting's model-use gate while this coordinator holds the
    /// switch gate, stalling dictation behind the meeting's work. The meeting pokes
    /// `.parakeetUpgradeOwed` when its engine is released and when its work ends.
    var isMeetingEngineResident: @MainActor () -> Bool = { false }
    /// #4052, #3973 C3: EnviousMeet's final pass holds its OWN copy of `model` (dictation was on
    /// another one). Read only by gate 6d. The meeting pokes `.parakeetUpgradeOwed` when
    /// it releases it.
    var isMeetingOwnModelResident: @MainActor (_ model: SpeechModelID) -> Bool = { _ in false }
    /// Whether the given model is on disk (gates a load attempt).
    let isInstalled: @MainActor (SpeechModelID) -> Bool
    /// #4578: whether `isInstalled` is a settled fact yet. While it is not, the coordinator
    /// neither switches to nor warms that engine (a warm of a missing Parakeet downloads it);
    /// the installation owner pokes when the fact settles. Defaults settled for tests.
    var isInstallationKnown: @MainActor (SpeechModelID) -> Bool = { _ in true }
    var automaticLoadStopPoint: @MainActor (ASRBackendType) -> UInt64? = { _ in nil }
    var awaitInstallation: @MainActor (SpeechModelID) async -> Void = { _ in }
    /// A telemetry label for the given engine's pipeline state.
    let stateLabel: @MainActor (ASRBackendType) -> String
    /// The mechanical, nonthrowing backend switch (`asrManager.switchBackend`).
    let performSwitch: @MainActor (SpeechModelID) async -> Void
    /// Background warm of the given engine (the matching driver's
    /// `ensureEngineWarm`). The ONLY place a load failure surfaces.
    let warm: @MainActor (ASRBackendType) async -> EngineWarmupOutcome
    /// #1707 Phase 3 (§3.2, row 4) / #1741 Chunk 7 — the shared
    /// `EngineMutationScope` constructed once by the composition root (this
    /// type never references `EngineRecoveryGate` by concrete type). Guards
    /// `startWarm()`'s background convenience warm — recovery must never race
    /// it. Required at construction (no default) — replaces the old defaulted
    /// `tryBeginEngineMutation`/`endEngineMutation`/`wakeRecoveryIfOwed`
    /// closure triplet; the scope's own `onRefused` closure now owns refusal
    /// telemetry.
    let engineMutationScope: EngineMutationScope

    /// #3546 A3: whether an in-session Parakeet Ultra activation is owed
    /// (`ParakeetUpgradeCoordinator.isActivationOwed`). Defaults to never, so every
    /// existing construction keeps today's behaviour.
    var isParakeetActivationOwed: @MainActor () -> Bool = { false }
    /// #3546 A3: the activation itself, run only from the quiet-moment gate below under the
    /// held switch gate and a mutation claim: mark the selection point, unload v3, warm. The
    /// existing load and failure plan decide whether Ultra or v3 serves afterwards.
    var activateParakeetUpgrade: @MainActor () async -> Void = {}

    /// #5414 §3.7: whether the model can write the language dictation is locked to. Automatic is
    /// always yes. Read when a held pick's download has ended.
    var knowsChosenLanguage: @MainActor (SpeechModelID) -> Bool = { _ in true }
    /// #5414 §3.7: saves a held pick as the selection, after its first good load.
    var saveSelection: @MainActor (SpeechModelID) -> Void = { _ in }
    /// #5414 §3.7: a held pick did not load and the person still wanted it; the previous model
    /// comes back. Called once per failed pick.
    var onHeldPickFailed: @MainActor (_ failed: SpeechModelID, _ kept: SpeechModelID) -> Void = {
      _, _ in
    }
    /// #5414: the language dictation is locked to (its code), nil on Automatic. Compared with the
    /// language a "Download & use anyway" accepted.
    var chosenLanguage: @MainActor () -> String? = { nil }
    /// #5414: sets dictation's language to Automatic. Called only when an accepted "anyway" pick
    /// is saved, in the same step.
    var setLanguageAutomatic: @MainActor () -> Void = {}
  }

  // MARK: - Published snapshot + gate

  /// The single read-source for every consumer. Recomputed + republished on
  /// every poke (status-invalidation contract, §5).
  private(set) var status: EngineStatus

  /// True for the whole duration of an in-flight switch (set synchronously
  /// before the `await`, cleared synchronously after). Recovery-start and
  /// record-start read it to mutually exclude with a switch (§3.4).
  private(set) var isSwitching = false

  /// #3546 A3: true while the in-session Ultra activation holds the switch gate (a subset of
  /// `isSwitching`), so a press during it shows the upgrade's own pills.
  private(set) var isActivatingParakeetUpgrade = false

  /// #1707 Phase 3 (§3.4 wake-up table) — fired when a warm completes, a
  /// setup/migration state change lands, or an engine switch completes: any
  /// of these may unblock a recovery pass that previously yielded. The
  /// composition root binds this to
  /// `RecoveryCoordinator.requestRecoveryRecheck`.
  var onEngineStateChangedForRecovery: (() -> Void)?

  /// #5414 §3.7: the model of a "Download & use" that has not loaded yet. The saved selection
  /// stays the old model until the first good load, so a failure or a restart undoes nothing.
  /// In memory only. Any pick the person makes afterwards replaces it.
  private(set) var heldPick: SpeechModelID?

  /// #5414: a "Download & use anyway": the model, and the locked language the person accepted it
  /// does not know.
  struct AcceptedAnyway: Equatable {
    let model: SpeechModelID
    let language: String
  }

  /// When the accepted model is saved while dictation is still locked to the accepted language,
  /// the language goes to Automatic in the same step. Any language or model choice since cancels
  /// it. A paused or failed download keeps it, so Resume and Try Again need no second question.
  private(set) var acceptedAnyway: AcceptedAnyway?

  /// #5414: a held pick that finished but does not know the language chosen since, so it was not
  /// used. The Speech model page says so while it is true: until the person picks a model,
  /// chooses a language it knows or removes it (`SpeechModelPage.languageNote`). No close button:
  /// it states a fact about the person's own pick that stays true until then, and hiding it
  /// would leave the unusable pick unexplained.
  private(set) var pickDroppedForLanguage: SpeechModelID?

  // MARK: - Wiring

  private let deps: Dependencies
  @ObservationIgnored private let pokeContinuation: AsyncStream<PokeReason>.Continuation
  @ObservationIgnored private let pokeStream: AsyncStream<PokeReason>
  @ObservationIgnored private var worker: Task<Void, Never>?

  /// The current background warm Task + the engine it is warming, so a new
  /// switch cancels a stale warm and a repeated convergence poke does not churn
  /// the Task.
  @ObservationIgnored private var warmTask: Task<Void, Never>?
  @ObservationIgnored private var warmingModel: SpeechModelID?
  /// #1635. Identifies WHICH `startWarm` a completion belongs to, so a superseded warm's
  /// cleanup cannot clear the REPLACEMENT's `warmingModel`. Without it, `startWarm`
  /// cancels the prior Task and immediately reassigns the field, while the old Task's
  /// unconditional clear still runs when its awaited load finally returns — the row would
  /// then lose "Getting the model ready" while the engine is still loading.
  ///
  /// The window is narrow: once readiness reports `.warming`, gate 4b defers and JOINS
  /// rather than starting a second warm. It is the interval between the assignment and
  /// that readiness transition. `&+=` because a wrapping counter cannot trap, and a
  /// collision would need 2^64 warms while one Task is still in flight.
  @ObservationIgnored private var warmGeneration: UInt64 = 0
  /// The engine whose in-flight load gate 4b is currently joining (so repeated
  /// gate-4b pokes don't spawn duplicate join tasks).
  @ObservationIgnored private var joiningBackend: ASRBackendType?

  /// True while a record-start is minting a session (from the moment the start
  /// path commits — selected == active confirmed — through the kernel going
  /// active). The reconcile worker treats this exactly like a live recording and
  /// REFUSES to switch (gate 5), so the active engine cannot change out from under
  /// the start path. This is the SuperWhisper "Cannot switch in <starting> state"
  /// state-gate — the sibling of "don't switch while recording" — and it replaces
  /// the previous (fundamentally leaky) re-check-after-await guards.
  @ObservationIgnored private var isMinting = false

  // Coordinator-owned status fields (not derivable from live sources).
  @ObservationIgnored private var currentSwitchPhase: EngineStatus.SwitchPhase = .idle
  @ObservationIgnored private var currentBlockedReason: EngineStatus.BlockedReason?

  // Deferred-epoch bookkeeping for once-per-divergence telemetry + defer timing.
  @ObservationIgnored private var emittedBlocked: Set<EngineStatus.BlockedReason> = []
  @ObservationIgnored private var deferStart: ContinuousClock.Instant?

  // Record-start waiters (awaitable convergence; see `ensureSelectedReadyForPress`).
  @ObservationIgnored private var pressWaiters: [CheckedContinuation<Void, Never>] = []

  init(dependencies: Dependencies) {
    self.deps = dependencies
    self.status = EngineCoordinator.snapshot(
      deps: dependencies, switchPhase: .idle, blockedReason: nil, warmInFlight: nil)
    let (stream, continuation) = AsyncStream<PokeReason>.makeStream(
      bufferingPolicy: .bufferingNewest(1))
    self.pokeStream = stream
    self.pokeContinuation = continuation
  }

  /// Launch the single reconcile worker, begin observing the Whisper
  /// setup-state directly, and fire the initial reconcile. Called once by the
  /// composition root after construction (and by unit tests).
  func start() {
    guard worker == nil else { return }
    // Capture the stream strongly but `self` weakly: a strong `self` held across
    // the infinite `for await` would be a retain cycle (self → worker → self) that
    // never deallocates. When `self` is released, its `pokeContinuation` finishes
    // the stream, the loop ends, and the worker completes.
    let stream = pokeStream
    worker = Task { [weak self] in
      for await reason in stream {
        guard let self else { break }
        await self.reconcile(reason)
      }
    }
    lastInstalledAnswers = observeInstalledState()
    poke(.launch)
  }

  // MARK: - Public API

  /// Fire-and-forget reconcile trigger. Coalesced by the mailbox's
  /// `bufferingNewest(1)`, so a burst collapses to one re-evaluation.
  func poke(_ reason: PokeReason) {
    pokeContinuation.yield(reason)
  }

  // MARK: - Download & use (#5414 §3.7)

  /// The held pick whose download has not answered yet. It is not switched to before that: a
  /// model already on disk may be under repair by this very download.
  @ObservationIgnored private var pickBeingDownloaded: SpeechModelID?
  /// Counts the "Download & use" presses. Two presses can name the same model (Cancel, then the
  /// same model again), and only the newest one may clear the pick.
  @ObservationIgnored private var pickPress: UInt64 = 0

  /// Holds `model` as the pick to switch to once it is installed, and runs its download. The
  /// selected model keeps dictating meanwhile. A download that ends without the model drops the
  /// pick, unless the person has picked something else since.
  ///
  /// `anywayLanguage` is the locked language the person accepted the model does not know
  /// ("Download & use anyway"); nil for an ordinary pick.
  func useAfterDownload(
    _ model: SpeechModelID, anywayLanguage: String? = nil,
    download: @MainActor () async -> SpeechModelLibrary.DownloadRequest
  ) async {
    pickPress &+= 1
    let press = pickPress
    heldPick = model
    acceptedAnyway = anywayLanguage.map { AcceptedAnyway(model: model, language: $0) }
    pickDroppedForLanguage = nil
    pickBeingDownloaded = model
    let answer = await download()
    guard press == pickPress else { return }
    pickBeingDownloaded = nil
    switch answer {
    case .accepted, .ended(.admitted):
      poke(.settingsChanged)
    case .refused, .ended:
      if heldPick == model { heldPick = nil }
    }
  }

  /// The person picked a model directly. It replaces a held pick, also when it is the model
  /// already selected.
  func personPickedModel() {
    dropHeldPick()
    pickDroppedForLanguage = nil
    poke(.settingsChanged)
  }

  /// The person chose a language: an earlier "anyway" no longer speaks for it, also when the
  /// choice is the accepted language again.
  func personChoseLanguage() {
    acceptedAnyway = nil
  }

  /// The person paused `model`'s download, from any screen: its held pick drops, as when a
  /// download ends without the model. "Anyway" stays, so Resume does not ask again.
  func personPausedDownload(_ model: SpeechModelID) {
    if heldPick == model { heldPick = nil }
  }

  /// The person removed a model: a later download of it is a new choice and asks again.
  func personRemovedModel(_ model: SpeechModelID) {
    if acceptedAnyway?.model == model { acceptedAnyway = nil }
  }

  private func dropHeldPick() {
    heldPick = nil
    acceptedAnyway = nil
  }

  /// Whether the held pick may be used with the language chosen now: it knows it, or the person
  /// accepted "anyway" for exactly this language.
  private func heldPickAcceptsLanguage(_ model: SpeechModelID) -> Bool {
    if deps.knowsChosenLanguage(model) { return true }
    guard let accepted = acceptedAnyway, accepted.model == model else { return false }
    return accepted.language == deps.chosenLanguage()
  }

  /// The model the engine should run: a held pick that is installed, else the saved selection.
  /// A held pick that does not know the chosen language is dropped (its download is kept).
  private func wantedModel() -> SpeechModelID {
    let selected = deps.selectedModel()
    guard let held = heldPick, held != pickBeingDownloaded, deps.isInstallationKnown(held),
      deps.isInstalled(held)
    else {
      return selected
    }
    guard heldPickAcceptsLanguage(held) else {
      dropHeldPick()
      pickDroppedForLanguage = held
      return selected
    }
    return held
  }

  /// Whether the selected model is the active one. False during a switch that is owed or held
  /// back, size changes inside one engine included.
  var isSelectedModelActive: Bool { deps.selectedModel() == deps.activeModel() }

  private var isAnyEngineActive: Bool {
    SpeechModelID.families.contains { deps.isEngineActive($0) }
  }

  /// Called by the record-start path the instant it commits to minting a session
  /// (after it has confirmed selected == active and no switch is in flight). While
  /// held, the worker refuses to switch engines (gate 5), so the active engine the
  /// start path captured cannot change under it. Synchronous and re-entrancy-free
  /// (record-start is single-flight on the MainActor). Pairs with `endMinting()`.
  func beginMinting() { isMinting = true }

  /// #1386 PR-2c: the Remove refusal's second read. `currentSessionConfig`
  /// materializes only at kernel-active, so a start that has committed but not
  /// yet frozen its config reads as "no session" — this gate covers exactly
  /// that window (the same gate 5 uses to refuse engine switches mid-start).
  /// Scoped to Whisper: a Parakeet start does not block removing the
  /// multilingual model.
  var isMintingWhisperSession: Bool { isMinting && status.active == .whisper }

  /// GitHub cloud review, PR #1732: backend-agnostic twin of
  /// `isMintingWhisperSession`, for `RecoveryCoordinator`'s
  /// `isDictationActive` check. A record-press that has called
  /// `beginMinting()` but not yet reached an active kernel session (still
  /// suspended in `preWarm`/the recovery-arm await) does not yet make
  /// `LiveRecordingState.isDictationActive` true — without this, recovery's
  /// per-item scan could reclaim the engine for the next orphan during
  /// exactly that window, and the in-flight press would abort when its own
  /// stale-gate re-check catches up, defeating the "yield between items"
  /// promise for this narrow start-window race.
  var isMintingAnySession: Bool { isMinting }

  /// Called when the record-start path finishes (via `defer`, so it runs on every
  /// exit). Re-pokes so an engine switch deferred during the start window applies
  /// now (or stays deferred behind the live recording, which gate 5 still covers).
  func endMinting() {
    isMinting = false
    poke(.driverStateChanged)
    onMintingEnded?()
  }

  /// #3972 C4a: EnviousMeet's dictation-idle wait reads `isMintingAnySession`, which is not
  /// observable; this tells it the start window closed (a start that failed changes no
  /// observable state).
  @ObservationIgnored var onMintingEnded: (@MainActor () -> Void)?

  /// #5414 §3.10: an installation fact of any model changed. The library's own callback does not
  /// cover a Whisper download, which only this observation sees; the Word Check and
  /// Learn-from-edits downloads wait for it.
  @ObservationIgnored var onInstalledFactsChanged: (@MainActor () -> Void)?

  /// The outcome of a record-start readiness drive, so the caller shows the
  /// correct pill for EVERY cell of (press × selected-engine state) rather than
  /// only the ready cell.
  enum PressReadiness: Sendable, Equatable {
    /// Selected engine is active + warmed → record-ready (the user re-presses).
    case ready
    /// Selected model is not on disk → direct the user to download it.
    case notInstalled
    /// Switched but not ready (a failed warm, or an unexpected block) → the next
    /// press retries via the cold-press path.
    case notReady
  }

  private func selectedLoadStopPoint(for backend: ASRBackendType) -> UInt64? {
    // A selection not yet switched to Parakeet can still find a usable fallback.
    guard deps.selectedModel().family == backend, isSelectedModelActive,
      deps.readiness(backend) != .ready
    else { return nil }
    return deps.automaticLoadStopPoint(backend)
  }

  func selectedEngineRequiresRetry(_ backend: ASRBackendType) -> Bool {
    let model = deps.selectedModel()
    return selectedLoadStopPoint(for: backend) != nil
      && deps.isInstallationKnown(model) && deps.isInstalled(model)
  }

  func confirmSelectedEngineRequiresRetry(_ backend: ASRBackendType) async -> Bool {
    guard let point = selectedLoadStopPoint(for: backend) else { return false }
    let model = deps.selectedModel()
    // Publishing the stop can invalidate the cached install read in the same turn.
    if !deps.isInstallationKnown(model) {
      await deps.awaitInstallation(model)
    }
    return !Task.isCancelled && selectedLoadStopPoint(for: backend) == point
      && deps.selectedModel() == model
      && deps.isInstallationKnown(model) && deps.isInstalled(model)
  }

  /// Awaitable record-start path: ensure the SELECTED engine is switched-to and
  /// warm before a recording is minted, returning the outcome so the caller
  /// surfaces an honest pill and mints no session. Drives the work THROUGH the
  /// single switcher (it pokes and awaits convergence), so it can never race the
  /// worker into a double switch.
  @discardableResult
  func ensureSelectedReadyForPress() async -> PressReadiness {
    // Refresh from live deps FIRST: an immediate press right after a picker change
    // can arrive before the worker drains the `.settingsChanged` poke, leaving
    // `status` a stale converged snapshot. Recomputing here makes the ready/terminal
    // short-circuit see the real (diverged) state, so it registers a waiter instead
    // of returning early and stranding the caching pill without a Ready announcement.
    publishStatus()
    if !isSelectedReadyOrTerminal() {
      poke(.settingsChanged)
      await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        pressWaiters.append(cont)
      }
    }
    // Recompute from the now-settled status + LIVE install state (consistent with
    // `isSelectedReadyOrTerminal`, which reads live deps rather than the cached block).
    let s = status
    if s.selected == s.active && s.selectedReadiness == .ready { return .ready }
    if deps.isInstallationKnown(s.selected), !deps.isInstalled(s.selected) { return .notInstalled }
    return .notReady
  }

  // MARK: - The reconcile worker (single mailbox consumer)

  private func reconcile(_ reason: PokeReason) async {
    // Every exit resumes any record-start waiter whose condition is now met.
    defer { resumePressWaitersIfReady() }

    // #1707 Phase 3 (§3.4 wake-up table): either of these may unblock a
    // recovery pass that previously yielded because the engine wasn't ready
    // or a migration was in flight.
    if reason == .warmCompleted || reason == .setupStateChanged {
      onEngineStateChangedForRecovery?()
    }

    let want = wantedModel()
    let actual = deps.activeModel()

    // 3. Converged — nothing owed.
    if want == actual {
      currentBlockedReason = nil
      var justLeftSwitchingPhase = false
      if deps.readiness(actual.family) == .ready, case .switching = currentSwitchPhase {
        currentSwitchPhase = .idle
        justLeftSwitchingPhase = true
      }
      clearEpoch()
      publishStatus()
      // GitHub cloud review, PR #1732 (round 2 — the round-1 fix here was
      // itself a real self-inflicted regression, caught by a later review
      // round rather than shipped): a recovery pass that deferred because
      // `isEngineSwitching()` was true can reach a genuinely converged engine
      // through a `reason` this function doesn't otherwise wake recovery for
      // (e.g. `.settingsChanged` looping back here after a superseded switch
      // re-settled to the id it started from) — without a wake here, such a
      // pass stays stranded until an unrelated wake-up or the next launch.
      // MUST be gated on `justLeftSwitchingPhase`, not unconditional: this
      // fast path is ALSO reached via `.recoveryComplete` itself (fired after
      // EVERY replayed item, retained or not) — an unconditional wake here
      // creates a closed loop for any RETAINED outcome (e.g. persistent
      // marker-write or History-save failure): replay → onRecoveryComplete →
      // poke(.recoveryComplete) → this fast path → wake → requestRecheck →
      // re-discover the SAME still-retained spool → replay again, forever.
      // Gating on the phase transition breaks the cycle: `currentSwitchPhase`
      // is already `.idle` by the second iteration, so the condition is false.
      if justLeftSwitchingPhase {
        onEngineStateChangedForRecovery?()
      }
      // #3546 A3: a converged Parakeet that owes the Ultra activation takes it at the first
      // quiet moment, behind the same gates a switch waits for. A warm-up someone else
      // started need not poke this coordinator when it settles, so join it (the same join
      // gate 4b uses) and the join's completion poke re-offers the activation.
      if actual == .parakeet, deps.isParakeetActivationOwed() {
        if deps.readiness(actual.family) == .warming {
          joinInFlightWarm(actual)
        } else if isQuietForActivation() {
          await activateParakeetUpgrade()
        }
      }
      // #5414: a held pick is active but not saved yet. Loaded: save it now. Not loaded (its
      // warm was refused while recovery held the engine): this poke tries the load again.
      if heldPick == actual {
        if deps.readiness(actual.family) == .ready {
          commitHeldPick(actual)
        } else if warmingModel == nil {
          startWarm(for: actual)
        }
      }
      return
    }

    // 4. #4578: the installation fact is not settled yet — wait for it (its owner pokes).
    if !deps.isInstallationKnown(want) {
      markBlocked(.loading)
      return
    }
    // Selected model not on disk — never attempt to load a missing model.
    if !deps.isInstalled(want) {
      markBlocked(.notInstalled)
      return
    }

    // 4b. Active engine's load is in flight — defer so `switchBackend` only ever
    // runs against a SETTLED active engine. This closes the XPC stale
    // in-flight-load race: a switch mid-load could leave the OLD backend
    // resident service-side (the service routes by backend ref, not
    // activeBackendType). The in-flight load may be a COORDINATOR-owned warm OR
    // an external one (launch preload, cold-press warm) that does NOT poke us —
    // so we join it (`ensureEngineWarm` is single-flight: this coalesces with the
    // in-flight load and returns when it settles, no second load, no timer) and
    // re-poke, re-arming the deferred switch regardless of who started the load.
    if deps.readiness(actual.family) == .warming {
      markBlocked(.loading)
      joinInFlightWarm(actual)
      return
    }

    // 5. A pipeline is recording/transcribing/polishing — OR a record-start is
    // minting a session on the active engine — defer to its terminal. The
    // `isMinting` gate closes the start-window race race-free (the active engine
    // can't be switched out mid-startup), replacing the leaky re-check-after-await guards.
    if isAnyEngineActive || isMinting {
      markBlocked(.pipelineActive)
      return
    }

    // 6. Crash recovery is replaying on the shared engine — defer to completion.
    if deps.isRecovering() {
      markBlocked(.recovery)
      return
    }

    // 6b. #2648 — a file import is using the shared engine. Same reason as gate
    // 5 and gate 6: switching now unloads the engine underneath work that is
    // already running. The import releases its claim on every exit, and the
    // release re-pokes this coordinator, so a switch deferred here applies as
    // soon as the run ends rather than waiting for another trigger.
    if deps.isFileImportRunning() {
      markBlocked(.pipelineActive)
      return
    }

    // 6c. #3849 — the shared engine lease is held (a Diagnostics speed test, or a decode still
    // finishing for an abandoned take). Switching now would unload the engine under it. The
    // lease's release pokes this coordinator, which re-runs every gate.
    if deps.isEngineHeld() {
      markBlocked(.pipelineActive)
      return
    }

    // 6d. #4052, #3973 C3 — EnviousMeet's final pass is transcribing on its own copy of the
    // model dictation is switching INTO. Switching now
    // would load dictation's copy beside it; it waits until the meeting releases its copy,
    // whose release pokes this coordinator. A switch into another model, the other Cohere size
    // included, is not held.
    if deps.isMeetingOwnModelResident(want) {
      markBlocked(.pipelineActive)
      return
    }

    // 7. Perform the (mechanical, nonthrowing) switch under the held gate.
    let deferred = deferStart != nil
    let deferMs = deferStart.map { Self.elapsedMs(since: $0) } ?? 0
    isSwitching = true
    currentBlockedReason = nil
    currentSwitchPhase = .switching
    publishStatus()
    let switchStart = ContinuousClock.now
    await deps.performSwitch(want)
    let switchMs = Self.elapsedMs(since: switchStart)
    isSwitching = false

    // Re-read the live selection: a flip during the `await` supersedes this.
    let wantNow = wantedModel()
    if wantNow != want {
      TelemetryService.shared.engineSwitchSuperseded(from: want.rawValue, to: wantNow.rawValue)
      currentSwitchPhase = .idle
      publishStatus()
      // GitHub cloud review, PR #1732: `isSwitching` just cleared (line 325)
      // — a recovery pass that deferred behind THIS switch may now be able to
      // proceed even though this particular switch was superseded rather than
      // cleanly completed. The queued `.settingsChanged` poke below re-drives
      // the engine toward the new target but is not itself a recovery-wake
      // reason (line ~254), so without this call a pass deferred here has no
      // guaranteed wake-up.
      onEngineStateChangedForRecovery?()
      poke(.settingsChanged)  // loop to the latest target
      return
    }

    TelemetryService.shared.settingsChangeApplied(
      setting: "selected_backend", from: actual.rawValue, to: want.rawValue,
      deferred: deferred, deferMs: deferMs, switchMs: switchMs)
    currentSwitchPhase = .idle
    clearEpoch()
    publishStatus()
    // #1707 Phase 3 (§3.4 wake-up table): a completed switch may unblock a
    // recovery pass that previously yielded because a switch was in flight.
    onEngineStateChangedForRecovery?()

    // 8. Warm the now-active engine in the background (never awaited here).
    startWarm(for: want)
  }

  // MARK: - In-session Parakeet upgrade (#3546 A3)

  /// The switch gates, applied to the activation: nothing loading, recording, transcribing,
  /// polishing, minting, recovering or importing, no meeting engine loaded, no coordinator warm
  /// or join in flight, and
  /// the shared engine lease free (a Diagnostics speed test or a decode still finishing for
  /// an abandoned take holds it). Synchronous, so the check and `isSwitching` going true
  /// share one MainActor turn. The lease's release pokes this coordinator.
  private func isQuietForActivation() -> Bool {
    deps.readiness(.parakeet) != .warming
      && !isAnyEngineActive && !isMinting
      && !deps.isRecovering() && !deps.isFileImportRunning() && !deps.isEngineHeld()
      && !deps.isMeetingEngineResident()
      && warmingModel == nil && joiningBackend == nil
  }

  /// Holds the switch gate (record-start and recovery both respect it) and a mutation claim
  /// (recovery cannot begin) for the whole activation. A refused claim activates nothing and
  /// the next poke tries again.
  private func activateParakeetUpgrade() async {
    isSwitching = true
    isActivatingParakeetUpgrade = true
    currentSwitchPhase = .switching
    publishStatus()
    _ = await deps.engineMutationScope.withClaim(site: "parakeetUpgradeActivation") {
      await self.deps.activateParakeetUpgrade()
    }
    isSwitching = false
    isActivatingParakeetUpgrade = false
    currentSwitchPhase = .idle
    publishStatus()
    onEngineStateChangedForRecovery?()
  }

  // MARK: - Background warm (the only place a load FAILURE surfaces)

  private func startWarm(for model: SpeechModelID) {
    let backend = model.family
    // Never load a model that isn't on disk; never warm one already ready;
    // never warm during an active recording (the record path warms its own).
    guard deps.isInstallationKnown(model), deps.isInstalled(model) else { return }
    guard deps.readiness(backend) != .ready else { return }
    guard !isAnyEngineActive else { return }
    if warmingModel == model, warmTask != nil { return }

    warmTask?.cancel()
    // #1635: stamp this warm BEFORE the field is reassigned, so a superseded task's
    // cleanup can recognise that the field no longer belongs to it.
    warmGeneration &+= 1
    let generation = warmGeneration
    warmingModel = model
    // #1635: publish HERE. This is the only moment a Settings row can learn a warm has
    // begun. The switch published immediately before this call, and the next publication is
    // the `.warmCompleted` poke roughly 27 seconds later (WhisperKit engine-swap p50).
    publishStatus()
    warmTask = Task(priority: .utility) { [weak self] in
      guard let self else { return }
      // #1707 Phase 3 (§3.2, row 4): hold a mutation claim for the FULL
      // awaited warm — recovery must never race a background warm. A denied
      // claim (recovery holds the engine) skips this attempt; the next
      // natural trigger (a future switch landing here, or a press's own
      // cold-press warm) re-attempts — no bespoke retry machinery for a
      // background convenience warm.
      let claimOutcome = await self.deps.engineMutationScope.withClaim(site: "startWarm") {
        let start = ContinuousClock.now
        let outcome = await self.deps.warm(backend)
        // #1635: clear only if this warm still owns the field. Guarding the ASSIGNMENT
        // rather than returning early deliberately preserves the cancellation check and
        // the outcome telemetry below, which an early return would skip.
        if self.warmGeneration == generation { self.warmingModel = nil }
        if Task.isCancelled { return }
        let ms = Self.elapsedMs(since: start)
        switch outcome {
        case .ready:
          TelemetryService.shared.engineWarm(
            engine: model.rawValue, durationMs: ms, outcome: "ready")
          self.commitHeldPick(model)
          if case .failed = self.currentSwitchPhase { self.currentSwitchPhase = .idle }
        case .failed:
          // switchBackend itself cannot fail; a load failure is a WARM outcome.
          // Honor the user's choice (active stays the newly-selected engine) and
          // surface honestly — the next press takes the cold-press path. No tight
          // retry; the next genuine poke/press re-attempts.
          //
          // #5414 §3.7: a HELD pick was never saved, so the previous model comes back instead:
          // dropping the pick makes it the wanted model again and the poke below switches.
          let goesBack = self.heldPick == model && self.deps.selectedModel() != model
          TelemetryService.shared.engineWarm(
            engine: model.rawValue, durationMs: ms, outcome: "failed")
          TelemetryService.shared.engineSwitchFailed(
            engine: model.rawValue, reason: "warm_failed",
            switchedBack: goesBack ? true : nil)
          if goesBack {
            self.dropHeldPick()
            self.deps.onHeldPickFailed(model, self.deps.selectedModel())
          } else {
            self.currentSwitchPhase = .failed(reason: "warm_failed")
          }
        case .cancelled:
          // #1388: a deliberate cancel (user Cancel during the onboarding
          // install, which shares the single-flighted load this warm joined) is
          // a choice, not a failure — no failed switch phase, no
          // engine_switch_failed. The next genuine poke/press re-attempts.
          if self.heldPick == model { self.dropHeldPick() }
          TelemetryService.shared.engineWarm(
            engine: model.rawValue, durationMs: ms, outcome: "cancelled")
        }
        // Readiness changed with NO kernel state transition, so `onStateChange`
        // would miss it — self-poke so the published status reflects it AND any
        // gate-4b-deferred switch re-arms (REV-4).
        self.poke(.warmCompleted)
      }
      if case .refused = claimOutcome {
        // #1635: a refusal has no `.warmCompleted` poke to publish for it, so it must
        // publish its own clear — otherwise the row keeps showing "Getting the model
        // ready" until some unrelated poke happens to republish.
        guard self.warmGeneration == generation else { return }
        self.warmingModel = nil
        self.publishStatus()
      }
    }
  }

  /// #5414 §3.7: the held pick loaded, so it becomes the saved selection. Cleared first: saving
  /// notifies this coordinator like any pick. A language chosen while it loaded that it does not
  /// know drops it instead; the caller's poke then brings the saved model back. An accepted
  /// "anyway" for the language still chosen sets Automatic in the same step as the save.
  private func commitHeldPick(_ model: SpeechModelID) {
    guard heldPick == model, deps.activeModel() == model else { return }
    let accepted = heldPickAcceptsLanguage(model)
    let switchesToAutomatic = accepted && !deps.knowsChosenLanguage(model)
    dropHeldPick()
    guard accepted else {
      pickDroppedForLanguage = model
      return
    }
    if switchesToAutomatic { deps.setLanguageAutomatic() }
    if deps.selectedModel() != model { deps.saveSelection(model) }
    publishStatus()
  }

  /// Gate 4b helper: join the active engine's in-flight load and re-poke when it
  /// settles, so a switch deferred because the active engine is mid-load is
  /// re-armed even when the load was started OUTSIDE the coordinator (launch
  /// preload, cold-press warm) and therefore never self-pokes. `ensureEngineWarm`
  /// is single-flight, so this coalesces with the in-flight load (no second load)
  /// and resolves on settle — a signal, not a timer. Guarded so repeated gate-4b
  /// pokes don't spawn duplicate joiners.
  private func joinInFlightWarm(_ model: SpeechModelID) {
    let backend = model.family
    guard joiningBackend != backend else { return }
    joiningBackend = backend
    Task(priority: .utility) { [weak self] in
      guard let self else { return }
      _ = await self.deps.warm(backend)
      self.joiningBackend = nil
      self.poke(.warmCompleted)
    }
  }

  // MARK: - Status publication + epoch bookkeeping

  private func publishStatus() {
    status = Self.snapshot(
      deps: deps, switchPhase: currentSwitchPhase, blockedReason: currentBlockedReason,
      warmInFlight: warmingModel)
  }

  private static func snapshot(
    deps: Dependencies,
    switchPhase: EngineStatus.SwitchPhase,
    blockedReason: EngineStatus.BlockedReason?,
    warmInFlight: SpeechModelID?
  ) -> EngineStatus {
    let sel = deps.selectedModel()
    let act = deps.activeModel()
    return EngineStatus(
      selected: sel,
      active: act,
      selectedReadiness: deps.readiness(sel.family),
      activeReadiness: deps.readiness(act.family),
      switchPhase: switchPhase,
      selectedInstalled: deps.isInstalled(sel),
      blockedReason: blockedReason,
      warmInFlight: warmInFlight)
  }

  /// Record a deferral, emit `change_blocked` once per reason per epoch, publish.
  private func markBlocked(_ reason: EngineStatus.BlockedReason) {
    if deferStart == nil { deferStart = ContinuousClock.now }
    currentBlockedReason = reason
    if !emittedBlocked.contains(reason) {
      emittedBlocked.insert(reason)
      let want = wantedModel()
      let active = deps.activeModel()
      TelemetryService.shared.settingsChangeBlocked(
        setting: "selected_backend", requested: want.rawValue, activeBackend: active.rawValue,
        reason: reason.rawValue,
        parakeetState: deps.stateLabel(.parakeet), whisperState: deps.stateLabel(.whisper),
        cohereState: want.family == .cohere || active.family == .cohere
          ? deps.stateLabel(.cohere) : nil)
    }
    publishStatus()
  }

  /// Reset the divergence epoch (telemetry dedup + defer timer) on convergence.
  private func clearEpoch() {
    emittedBlocked.removeAll()
    deferStart = nil
  }

  // MARK: - Installation observation (direct, not via SetupCoordinator)

  /// Observe every model's installation fact DIRECTLY (#5414: a held pick switches when its
  /// download lands, whichever model it is). For Whisper: `SetupCoordinator`'s observer
  /// bails unless Whisper is the active backend, so a Settings-initiated
  /// download completing while Fast is active would otherwise never flip
  /// `selectedInstalled`. Reading `isInstalled` inside the tracking
  /// block registers the dependency on `whisperSetup.setupState` (REV-4). In
  /// unit tests the fake reader touches no `@Observable` source, so this is inert.
  ///
  /// The observed sources also change on every step of a download, so only a changed answer wakes
  /// anyone (#5414: each step used to start a recovery scan).
  private func observeInstalledState() -> [Bool?] {
    withObservationTracking {
      SpeechModelID.allCases.map { deps.isInstallationKnown($0) ? deps.isInstalled($0) : nil }
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        let after = self.observeInstalledState()  // re-arm (one-shot per fire)
        guard after != self.lastInstalledAnswers else { return }
        self.lastInstalledAnswers = after
        self.poke(.setupStateChanged)
        self.onInstalledFactsChanged?()
      }
    }
  }

  @ObservationIgnored private var lastInstalledAnswers: [Bool?] = []

  // MARK: - Record-start convergence waiters

  /// Whether a record-start wait should STOP (the selected engine is ready, or it
  /// has reached a state where waiting longer is pointless). Derived from first
  /// principles over the full coordinator state so a press never reports Ready
  /// early or hangs:
  ///
  /// 1. ANY work in flight — a switch (`isSwitching`), a gate-4b load-join
  ///    (`joiningBackend`), or a post-switch warm (`warmingModel`) — means
  ///    "keep waiting": each re-pokes on completion, and reporting Ready now could
  ///    race a superseded switch that has not settled (Codex r5).
  /// 2. Settled + the selected engine is active and ready → READY.
  /// 3. Settled terminal-for-press: not installed (→ download), a failed warm, or
  ///    a standing block (pipeline/recovery — the press cannot proceed now).
  ///    `.loading` is NOT terminal here: while it holds, the gate-4b join is in
  ///    flight, so case 1 already returned false.
  /// 4. Settled + converged but not ready → let the cold-press path take over
  ///    (the coordinator only warms after a switch; defensive no-hang).
  /// 5. Settled + still diverged with no terminal block → the switch is pending
  ///    (we always poked before waiting); keep waiting.
  ///
  /// Terminal blocks are read from LIVE deps, not the cached `blockedReason` (which
  /// lags a reconcile and can be stale right after a recording/recovery clears),
  /// so a press never gives up early on a block that has already lifted.
  private func isSelectedReadyOrTerminal() -> Bool {
    if isSwitching || joiningBackend != nil || warmingModel != nil { return false }
    let s = status
    if s.selected == s.active && s.selectedReadiness == .ready { return true }
    // Model absent (on-disk fact). #4578: an unknown fact is not absence; keep waiting for it
    // (the installation owner pokes when it settles) unless a busy/recovery exit below applies.
    if deps.isInstallationKnown(s.selected), !deps.isInstalled(s.selected) { return true }
    if case .failed = s.switchPhase { return true }  // warm genuinely failed
    // Genuinely busy/recovering RIGHT NOW (live, not a stale cached reason): the
    // press cannot proceed, so give up rather than hang.
    if isAnyEngineActive { return true }
    if deps.isRecovering() { return true }
    // #3546 Chunk 12: a switch deferred behind a file import (gate 6b) cannot converge until
    // the import releases, and the import may be the very caller waiting here (its readiness
    // drive under its own claim), so waiting would never end.
    if s.selected != s.active, deps.isFileImportRunning() { return true }
    if s.selected == s.active { return true }  // converged steady not-ready → cold-press
    return false  // diverged + free → the switch is pending; keep waiting
  }

  private func resumePressWaitersIfReady() {
    guard !pressWaiters.isEmpty, isSelectedReadyOrTerminal() else { return }
    let waiters = pressWaiters
    pressWaiters.removeAll()
    for w in waiters { w.resume() }
  }

  private static func elapsedMs(since instant: ContinuousClock.Instant) -> Int {
    let (s, a) = (ContinuousClock.now - instant).components
    return Int(s) * 1000 + Int(a / 1_000_000_000_000_000)
  }
}
