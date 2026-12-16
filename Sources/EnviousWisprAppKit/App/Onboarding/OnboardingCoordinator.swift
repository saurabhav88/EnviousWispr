import EnviousWisprCore
import EnviousWisprPipeline
import IOKit.pwr_mgt
import EnviousWisprServices
import Foundation
import Observation

/// A model Setup may download, for the disk preflight and the sleep assertion.
enum OnboardingModel: Hashable, Sendable {
  case speech(SpeechModelID)
  case polish(LocalPolishModelID)
}

/// #5414: one Setup download as Setup's telemetry tracks it. Speech names the MODEL, so Cohere
/// Large and Small are separate downloads; the telemetry row reports the engine family (the
/// `onboarding.download_finished` vocabulary is unchanged).
enum OnboardingDownloadRef: Hashable, Sendable {
  case speech(SpeechModelID)
  /// A local polish pick id (`SetupRules.registeredPolish`).
  case polish(String)

  var telemetry: OnboardingTelemetry.DownloadModel {
    switch self {
    case .speech(let model): .speech(model.family)
    case .polish(let id): .polish(id)
    }
  }
}

/// Why Setup's downloads are held, typed so the screens reuse existing failure presentation
/// (plan §3.4, M8). Retry clears it and starts the current picks again.
enum OnboardingDownloadBlock: Equatable, Sendable {
  /// The chosen pair needs `neededBytes` (manifest totals × 1.2) and the Mac has `freeBytes`.
  case insufficientDisk(neededBytes: Int64, freeBytes: Int64)
  case speechRefused(SpeechModelID)
  case polishRefused(String)
}

/// One engine's onboarding warm-up from its owner (`DictationRuntime.onboardingWarmup()`):
/// `run` warms through the owner's single flight; `cancel` cancels THAT engine's load only.
struct OnboardingWarmup {
  let run: @MainActor () async -> EngineWarmupOutcome
  let cancel: @MainActor () async -> Void
}

/// What the coordinator reports to Setup's telemetry at its existing execution points (#4528
/// chunk F2b, plan §3.8, M68). Observation only: nothing here changes the flow.
enum OnboardingObservation: Equatable {
  /// An accepted transition changed the picks (never a refusal, DEBUG positioning or restore),
  /// with the recommendation (and its rules version) the flow held at that moment.
  case choicesCommitted(
    before: OnboardingChoices, after: OnboardingChoices, recommended: OnboardingRecommended)
  /// A Setup download start is about to reach its owner (before any owner call can change the
  /// model's phase). `request` numbers it; its answer reports the same number.
  /// `ownerReportsEnd`: the owner answers only once the attempt ended (Parakeet).
  case downloadStarting(
    OnboardingDownloadRef, request: Int, at: Date, bytes: Int64?, ownerReportsEnd: Bool)
  /// The owner's answer for that start (an accepted attempt only when `.requested`), with the
  /// attempt's end when the owner reports it.
  case downloadAnswered(
    request: Int, OnboardingStartAnswer, ended: OnboardingTelemetry.DownloadResult?)
  /// Cancel on the download screen (or reset): the owners' explicit cancels were sent.
  case downloadsCancelled
  /// The typed download block changed.
  case blockChanged(OnboardingDownloadBlock?, step: OnboardingStep, choices: OnboardingChoices)
  /// Restart Onboarding: the picks start over.
  case reset
  /// The engine owner's warm-up for the current pick failed (P2); once per failure.
  case warmFailed(step: OnboardingStep)
  /// #4845: one Skip ahead row (the coordinator already latched it once per visit).
  case skipAhead(
    OnboardingTelemetry.SkipAheadAction, polish: String, secondsLeft: Double?,
    waitedSeconds: Double, visit: String)
  /// Completion is durable (SettingsManager already wrote `.completed`). `interrupted` is a
  /// completion finished on relaunch, with no visit shown. `rulesVersion`: the visit's captured
  /// recommendation's, or for an interrupted completion the rules in force when it finished.
  /// `polishDeferred`: the person chose Skip ahead for the polish pick they kept (#4845).
  case completed(
    OnboardingChoices, interrupted: Bool, rulesVersion: String, polishDeferred: Bool,
    skipAhead: OnboardingTelemetry.SkipAheadVisitSummary)
}

/// Owns the one live Setup flow (#4528 chunk C2b, plan §3.3-3.4, §5). It applies C1's reducer
/// (the only navigation authority), runs each transition's effects in order and orchestrates
/// the existing owners through C2a's adapters. Every async result carries the generation and
/// pick it was started for and is dropped once either changed.
/// Observable (plan M83) for the presentation facts only: `state`, `block`, `warmFailed` and the
/// queued local polish. Every other field is ignored, so observation never sees bookkeeping.
@MainActor
@Observable
final class OnboardingCoordinator {
  /// The narrow boundaries the coordinator uses. `live(...)` is assembled with the window and
  /// door wiring (C2c); tests inject every one.
  struct Dependencies {
    var downloads: OnboardingDownloads
    var readinessSources: OnboardingReadinessSources
    var legacyState: () -> OnboardingState
    var checkpointData: () -> Data?
    var writeCheckpoint: (Data) -> Void
    /// Writes the coarse projection for readers that still use it; never `.completed`.
    var writeLegacyState: (OnboardingState) -> Void
    /// `onboardingState = .completed` through SettingsManager (deletes the checkpoint, runs
    /// the completion migrations).
    var markCompleted: () -> Void
    /// `SettingsManager.restartOnboarding()`.
    var restartOnboarding: () -> Void
    /// Writes the dictation language pick through SettingsManager (`languageMode`).
    var writeLanguage: (LanguageMode) -> Void
    /// Writes an Apple Intelligence, cloud or off pick through SettingsManager.
    var writeNonLocalPolish: (OnboardingChoices) -> Void
    var savedChoices: () -> OnboardingChoices
    /// The recommendation for a dictation language, from one recommendation read (picks and
    /// rules version together). nil = not chosen yet: the language the app already uses.
    var recommended: (LanguageMode?) -> OnboardingRecommended
    /// `memoryGiB >= activeRules.parallelDownloadsMinMemoryGiB`.
    var downloadsInParallel: () -> Bool
    /// Manifest `totalBytes` for a model; nil when unknown (delivery's own checks still run).
    var downloadBytes: (OnboardingModel) -> Int64?
    /// #5414: the free bytes a speech download itself asks for. nil: its size × 1.2.
    var speechRequiredBytes: (SpeechModelID) -> Int64? = { _ in nil }
    var freeDiskBytes: () -> Int64?
    var availableDiskBytes: ((_ neededBytes: Int64, _ minGeneration: UInt64) -> Int64?)? = nil
    var refreshDiskSpace: () -> UInt64 = { 0 }
    var acquireSleepAssertion: () -> Void
    var releaseSleepAssertion: () -> Void
    var now: () -> Date
    /// #4845: a monotonic clock (seconds) for Skip ahead's waited time; never a calendar time.
    var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// The engine owner's warm-up for `engine`, or nil unless that engine is selected, active
    /// and not switching (P2). Tests inject it; the default never warms.
    var warmEngine: (SpeechModelID) -> OnboardingWarmup? = { _ in nil }
    /// Observers (telemetry and window wiring attach here; none emit from this file).
    var onPracticeOutcome: (OnboardingPracticeOutcome) -> Void = { _ in }
    var onCompleted: () -> Void = {}
    /// Bounded live permission verification on explicit Skip Ahead press (`#4973`).
    var freshPermissions:
      (@MainActor (_ deadline: ContinuousClock.Instant) async -> (
        microphone: Bool, accessibility: Bool
      )?)? = nil
    /// #4923: the permission owner's Accessibility decision counter. Skip ahead reads it before
    /// its fresh check and again at acceptance: a newer decision that blocks wins.
    var accessibilityDecisionMark: (@MainActor () -> UInt64)? = nil
  }

  private let deps: Dependencies
  private(set) var state = OnboardingFlowState()
  private(set) var block: OnboardingDownloadBlock? {
    didSet {
      if block != oldValue, !holdBlockObservation { reportBlock() }
    }
  }
  /// Retry clears the block and may set it again in the same call: telemetry sees one change.
  @ObservationIgnored private var holdBlockObservation = false
  /// The last refusal the reducer returned, for the screen to explain a disabled step.
  @ObservationIgnored private(set) var lastRefusal: String?
  /// Bumped by every pick change and by reset; readiness results from an older one drop.
  @ObservationIgnored private(set) var generation = 0
  /// Bumped only when the speech context (engine or language) changes, so a polish pick never
  /// supersedes a still-current speech start (plan M50).
  @ObservationIgnored private(set) var speechGeneration = 0
  /// Every transfer this flow requested, through pick changes, so reset and Cancel reach all
  /// unfinished ones (plan M18, M50).
  @ObservationIgnored private var ownedSpeech: Set<SpeechModelID> = []
  @ObservationIgnored private var ownedPolish: Set<String> = []
  private(set) var speechStartsInFlight = 0
  /// Per engine, bumped whenever a speech start takes ownership: a delayed Cancel decision
  /// (an `unknown` phase resolved later) only acts if no newer start owns that engine.
  @ObservationIgnored private var speechOwnershipStarts: [SpeechModelID: Int] = [:]
  /// Numbers each download start for telemetry's start/answer pairing (observation only).
  @ObservationIgnored private var downloadRequests = 0
  @ObservationIgnored private(set) var isActive = false
  /// True when this flow was restored from a checkpoint (the first screen shown is a resume, not
  /// a forward move). A narrow observation hook for telemetry (#4528 F2a); never navigation.
  @ObservationIgnored private(set) var resumedFromCheckpoint = false
  @ObservationIgnored private var startedAt: Date?
  /// P2: the warm-up context last requested (engine, speech generation, attempt), so a
  /// readiness pass requests at most once per context; and the owned request's cancel.
  private struct WarmContext: Equatable {
    let engine: SpeechModelID
    let speechGeneration: Int
    let attempt: Int
  }
  @ObservationIgnored private var warmRequested: WarmContext?
  /// The load this flow asked for, OWNED until its own `run()` returns (even when its answer
  /// has gone stale), so a later quit, reset, Cancel or engine change can still cancel it.
  @ObservationIgnored private var warmOwned: (request: Int, cancel: @MainActor () async -> Void)?
  /// The queued or running warm task (a queued one is cancelled before it reaches the owner).
  /// Historical rationale from the retired view model (its `setupTask` is gone):
  /// Owned HERE rather than in the view's `.task`, for the reason #1388
  /// established for `setupTask`: window churn cancels a view task, and an
  /// outcome landing in a cancelled context is dropped in silence.
  @ObservationIgnored private var warmTask: Task<Void, Never>?
  @ObservationIgnored private var warmRequests = 0
  @ObservationIgnored private var warmAttempt = 0
  /// The current pick's warm-up failed; only `retryWarmup()` asks again (no retry loop).
  private(set) var warmFailed = false
  private var queuedPolish: String?
  /// The local polish waiting for the speech download to finish (Downloads' "starts right
  /// after"), read by the presentation (M83).
  var queuedPolishID: String? { queuedPolish }
  @ObservationIgnored private var holdsSleepAssertion = false
  @ObservationIgnored private var speechTask: Task<Void, Never>?
  @ObservationIgnored private var readinessTask: Task<Void, Never>?
  /// Test fixtures opt in to retaining tasks for `settle()`. Production never accumulates them.
  @ObservationIgnored private var startedTasks: [Task<Void, Never>]?
  @ObservationIgnored private var minDiskGeneration: UInt64 = 0
  /// Fires after every published change, so the screens and tests read the new state.
  @ObservationIgnored var onChange: (() -> Void)?
  /// Telemetry's observation hook (F2b); `OnboardingTelemetryObserver.attach` sets it.
  @ObservationIgnored var onObservation: ((OnboardingObservation) -> Void)?
  /// #4845: this visit's Skip ahead rows, so each kind is sent at most once.
  private struct SkipAheadVisitLog {
    /// The polish pick the offer was shown for.
    var polish: String
    var offeredAt: TimeInterval
    var waitedAtOffer: Double
    var keptWaiting = false
    var ended = false
    /// The first practice take verified in the expected editor in this visit (monotonic).
    var firstDeliveryAt: TimeInterval?
  }
  @ObservationIgnored private var skipAheadLog: SkipAheadVisitLog?
  /// #4845 D-H: a random per-window-visit key on the Skip ahead rows and the visit's end row, so
  /// an offer is resolved only by its own visit's end. Metadata only; a new visit gets a new key.
  @ObservationIgnored private(set) var skipAheadVisitID = UUID().uuidString
  /// #4845: when this window visit first reached Getting ready (monotonic), set at the transition.
  @ObservationIgnored private var gettingReadyEnteredAt: TimeInterval?
  /// Single-flight guard for `acceptSkipAhead` while awaiting a bounded fresh permission check.
  @ObservationIgnored private var skipAheadInFlight = false

  init(dependencies: Dependencies, trackTasksForTests: Bool = false) {
    deps = dependencies
    startedTasks = trackTasksForTests ? [] : nil
  }

  // MARK: Restore and presentation

  /// Whether Setup should be shown. Completed installs never open it; an interrupted
  /// completion is finished here without showing Setup or repeating practice.
  @discardableResult
  func begin() -> Bool {
    if isActive {
      minDiskGeneration = deps.refreshDiskSpace()
      return true
    }  // Refocus or reopen: same flow, no restart.
    switch OnboardingRestore.resolve(
      legacyState: deps.legacyState(), checkpointData: deps.checkpointData(),
      recommend: deps.recommended,
      saved: deps.savedChoices())
    {
    case .completed:
      return false
    case .finishCompletion(let outcome):
      // The checkpoint's picks, read before `markCompleted` deletes it, for the summary.
      let saved = OnboardingCheckpoint.decode(deps.checkpointData())
      let choices = resolvedChoices(saved?.choices ?? OnboardingChoices())
      let deferred =
        saved.map { checkpoint in
          guard let polish = checkpoint.deferredPolish else { return false }
          return polish == checkpoint.choices.polish
            && OnboardingChoices.isRuntimeDownloadedPolish(polish)
        } ?? false
      if let outcome { deps.onPracticeOutcome(outcome) }
      deps.markCompleted()
      onObservation?(
        .completed(
          choices, interrupted: true,
          rulesVersion: deps.recommended(choices.languageMode).rulesVersion,
          polishDeferred: deferred, skipAhead: skipAheadVisitSummary()))
      deps.onCompleted()
      return false
    case .fresh:
      state = freshState()
      startedAt = deps.now()
      resumedFromCheckpoint = false
    case .resume(let restored, let restoredStart):
      state = restored
      startedAt = restoredStart ?? deps.now()
      resumedFromCheckpoint = true
    }
    minDiskGeneration = deps.refreshDiskSpace()
    isActive = true
    // #4923: a restored later step meets the cached Accessibility answer before it is shown, so
    // a Choose Apps grant saves and presents Permissions and a still-checking one blocks.
    applyCachedAccessibilityBlock()
    onChange?()
    return true
  }

  /// Completes when every task this coordinator started has finished: the subject's own
  /// completion signal for callers that must observe a result (tests, the door).
  func settle() async {
    while let tasks = startedTasks, !tasks.isEmpty {
      startedTasks?.removeAll()
      for task in tasks { await task.value }
    }
  }

  /// Practice is usable only once the CURRENT picks are re-measured ready (a resumed Practice
  /// starts with empty readiness).
  var isPracticeUsable: Bool { state.step == .practice && state.isReadyForPractice }

  // MARK: Events

  /// #4923: whether `send(event)` would move the flow now, decided like `send` on the owner's
  /// newest Accessibility answer. A screen whose press has an effect that must come first (a
  /// result report, a one-time exit) asks this at click time and acts only on true.
  func admits(_ event: OnboardingEvent) -> Bool {
    guard isActive else { return false }
    if case .readinessChanged = event {} else if applyCachedAccessibilityBlock() { return false }
    return OnboardingFlow.reduce(state, event).outcome == .moved
  }

  func send(_ event: OnboardingEvent) {
    guard isActive else { return }
    // #4923: a press decides on the owner's newest Accessibility answer, even before the
    // observation callback has re-measured readiness. A press made on a step that answer just
    // left is consumed, never replayed on Permissions.
    if case .readinessChanged = event {} else if applyCachedAccessibilityBlock() { return }
    let before = state
    var transition = OnboardingFlow.reduce(state, event)
    if case .refused(let why) = transition.outcome {
      lastRefusal = why
      onChange?()
      return
    }
    lastRefusal = nil
    // M73: an accepted language change re-forms the advice for that language before anything
    // reads it (Next defaults, the observation, telemetry). Picks already made stay as they are.
    if before.choices.languageMode != transition.state.choices.languageMode {
      transition.state.recommended = deps.recommended(transition.state.choices.languageMode)
    }
    // M77: entering AI polish (not returning from See all) checks Apple Intelligence again, so
    // the cards are ordered for what this Mac can run now. Only a changed state replaces the held
    // advice: a rules refresh alone never re-stamps the visit's recommendation (M71).
    if transition.state.step == .polishPick, before.step != .polishPick,
      before.step != .polishSeeAll
    {
      let advice = deps.recommended(transition.state.choices.languageMode)
      if advice.appleIntelligence != transition.state.recommended.appleIntelligence {
        transition.state.recommended = advice
      }
    }
    if before.choices != transition.state.choices {
      // Before effects, so a final transition's completion follows its picks.
      onObservation?(
        .choicesCommitted(
          before: before.choices, after: transition.state.choices,
          recommended: transition.state.recommended))
      generation &+= 1
      readinessTask?.cancel()
    }
    if before.choices.speech != transition.state.choices.speech
      || before.choices.languageMode != transition.state.choices.languageMode
    {
      speechGeneration &+= 1
      speechTask?.cancel()
      // A new engine ends the old engine's owned load; a language-only change only makes
      // the in-flight result stale (same engine).
      endWarm(cancelLoad: before.choices.speech != transition.state.choices.speech)
    }
    // #4845: the offered polish model itself got ready, opening Practice before any skip (never
    // a pick change or Continue without AI polish).
    if before.step == .gettingReady, transition.state.step == .practice,
      transition.state.deferredPolish == nil, var log = skipAheadLog, !log.ended,
      transition.state.choices.polish == log.polish, transition.state.readiness.polish == log.polish,
      transition.state.readiness.polishReady
    {
      log.ended = true
      skipAheadLog = log
      onObservation?(
        .skipAhead(
          .downloadWon, polish: transition.state.choices.polish ?? "", secondsLeft: nil,
          // The same clock Skip ahead and Keep waiting report: time on this Getting ready (a
          // Start over restarts it), not time since the visit's first offer.
          waitedSeconds: gettingReadyEnteredAt.map { max(0, deps.uptime() - $0) }
            ?? log.waitedAtOffer + max(0, deps.uptime() - log.offeredAt),
          visit: skipAheadVisitID))
    }
    apply(transition, after: before)
  }

  // MARK: Skip ahead (#4845)

  /// Every fact the Skip ahead offer and its buttons depend on, read synchronously from the
  /// owners now: never the last measured readiness, which a pending re-measure may have cleared.
  func skipAheadFacts(
    verifiedPermissions: (microphone: Bool, accessibility: Bool)? = nil
  ) -> OnboardingSkipOffer.Facts {
    let pick = state.choices.polish
    return skipAheadFacts(
      speechPhase: state.choices.speech.map { deps.downloads.speechPhase($0) },
      polishPhase: pick.flatMap { deps.downloads.polishPhase($0) },
      polishQueued: pick != nil && queuedPolish == pick,
      verifiedPermissions: verifiedPermissions)
  }

  /// The same facts for the runtime's poll, with both download phases and the queue taken from
  /// its download sample, so the offer and the time estimate agree. A sample for other picks than
  /// the current ones counts as unknown (the offer hides).
  func skipAheadFacts(sampled snapshot: OnboardingDownloadSnapshot?) -> OnboardingSkipOffer.Facts {
    let choices = state.choices
    let speechPick = snapshot?.speech.flatMap { sample in
      choices.speech.map { "speech:\($0.rawValue)" } == sample.id ? sample : nil
    }
    let polishPick = snapshot?.polish.flatMap { sample in
      choices.polish.map { "polish:\($0)" } == sample.id ? sample : nil
    }
    return skipAheadFacts(
      speechPhase: speechPick?.phase, polishPhase: polishPick?.phase,
      polishQueued: choices.polish != nil && snapshot?.queuedPolishID == choices.polish)
  }

  private func skipAheadFacts(
    speechPhase: OnboardingDownloadPhase?, polishPhase: OnboardingDownloadPhase?,
    polishQueued: Bool,
    verifiedPermissions: (microphone: Bool, accessibility: Bool)? = nil
  ) -> OnboardingSkipOffer.Facts {
    let choices = state.choices
    var speechReady = false
    if let speech = choices.speech, speechPhase == .installed {
      let engine = deps.readinessSources.engine()
      let grants = verifiedPermissions ?? deps.readinessSources.permissions()
      speechReady =
        engine.selected == speech && engine.readiness == .ready && grants.microphone
        && grants.accessibility
    }
    return OnboardingSkipOffer.Facts(
      onGettingReady: state.step == .gettingReady, speechReady: speechReady,
      polishPick: choices.polish, polishPhase: polishPhase, polishQueued: polishQueued,
      gettingReadyEnteredAt: gettingReadyEnteredAt)
  }

  /// A new window visit: Skip ahead's rows and Getting ready's entry time start over. A visit
  /// that opens on Getting ready (a reopened window) enters it now.
  func beginSkipAheadVisit() {
    skipAheadLog = nil
    skipAheadVisitID = UUID().uuidString
    gettingReadyEnteredAt = state.step == .gettingReady ? deps.uptime() : nil
  }

  /// #4845 D-H: a practice take reached the expected editor (the route's verified receipt). Only
  /// the first one of an offered visit is kept; a later or unoffered one changes nothing.
  func noteVerifiedPracticeDelivery() {
    guard var log = skipAheadLog, log.firstDeliveryAt == nil else { return }
    log.firstDeliveryAt = deps.uptime()
    skipAheadLog = log
  }

  /// This window visit's Skip ahead summary for its end row (completed or abandoned).
  func skipAheadVisitSummary() -> OnboardingTelemetry.SkipAheadVisitSummary {
    guard let log = skipAheadLog else {
      return .init(visit: skipAheadVisitID, offered: false, offerToFirstDeliverySeconds: nil)
    }
    return .init(
      visit: skipAheadVisitID, offered: true,
      offerToFirstDeliverySeconds: log.firstDeliveryAt.map { max(0, $0 - log.offeredAt) })
  }

  /// The offer's card is showing (the runtime calls it on every tick it shows; sent once per visit).
  /// One log per window visit, never restarted inside it (a changed pick, Start over), so a visit
  /// sends at most three rows: offered, kept_waiting, and one of skipped or download_won.
  func noteSkipAheadOffered(polish: String, secondsLeft: Double?, waitedSeconds: Double) {
    guard isActive else { return }
    if var log = skipAheadLog {
      // A card for another pick (the person went back and chose again) is the same visit's
      // offer: no new row, and the visit's last row names the pick it acted on.
      if !log.ended, log.polish != polish {
        log.polish = polish
        skipAheadLog = log
      }
      return
    }
    skipAheadLog = SkipAheadVisitLog(
      polish: polish, offeredAt: deps.uptime(), waitedAtOffer: waitedSeconds)
    onObservation?(
      .skipAhead(
        .offered, polish: polish, secondsLeft: secondsLeft, waitedSeconds: waitedSeconds,
        visit: skipAheadVisitID))
  }

  /// Keep waiting was pressed on a current offer (the runtime checked the visit and the form).
  func noteSkipAheadKeptWaiting(polish: String, secondsLeft: Double?, waitedSeconds: Double) {
    // A press on a card the poll had not yet counted proves it was seen: offered comes first.
    noteSkipAheadOffered(polish: polish, secondsLeft: secondsLeft, waitedSeconds: waitedSeconds)
    guard isActive, var log = skipAheadLog, !log.keptWaiting, !log.ended else { return }
    log.keptWaiting = true
    skipAheadLog = log
    onObservation?(
      .skipAhead(
        .keptWaiting, polish: polish, secondsLeft: secondsLeft, waitedSeconds: waitedSeconds,
        visit: skipAheadVisitID))
  }

  /// Skip ahead was pressed on a current offer for `pick` (the runtime checked the visit and the
  /// form). Re-reads every fact now and refuses without any side effect unless the offer is still
  /// valid; on acceptance grants the Practice bypass and starts a queued polish download.
  @discardableResult
  func acceptSkipAhead(
    pick: String, secondsLeft: Double?, waitedSeconds: Double,
    stillCurrent: @MainActor () -> Bool = { true }
  ) async -> Bool {
    guard isActive, !skipAheadInFlight else { return false }
    skipAheadInFlight = true
    defer { skipAheadInFlight = false }
    let startGeneration = generation
    let startStep = state.step
    let startSpeech = state.choices.speech
    let startPolish = state.choices.polish
    let preFacts = skipAheadFacts()
    guard preFacts.polishPick == pick, OnboardingSkipOffer.isEligible(preFacts),
      let speech = startSpeech
    else {
      lastRefusal = "the Skip ahead offer is no longer current"
      onChange?()
      return false
    }
    let markBefore = deps.accessibilityDecisionMark?()
    let grants: (microphone: Bool, accessibility: Bool)
    if let freshCheck = deps.freshPermissions {
      guard let checked = await freshCheck(.now + .seconds(2)) else {
        if isActive {
          lastRefusal = "the Skip ahead offer is no longer current"
          onChange?()
        }
        return false
      }
      grants = checked
    } else {
      grants = deps.readinessSources.permissions()
    }
    guard isActive, stillCurrent(), generation == startGeneration,
      state.step == .gettingReady, state.step == startStep,
      state.choices.speech == speech, state.choices.polish == startPolish,
      state.choices.polish == pick
    else {
      if isActive {
        lastRefusal = "the Skip ahead offer is no longer current"
        onChange?()
      }
      return false
    }
    // #4923: checked at acceptance, after every await: an Accessibility decision published since
    // the fresh check began that is not full (turned off, Choose Apps, checking) wins over it.
    if let markBefore, deps.accessibilityDecisionMark?() != markBefore,
      let read = deps.readinessSources.accessibility, read() != .full
    {
      lastRefusal = "the Skip ahead offer is no longer current"
      onChange?()
      return false
    }
    let postFacts = skipAheadFacts(verifiedPermissions: grants)
    guard postFacts.polishPick == pick, OnboardingSkipOffer.isEligible(postFacts) else {
      lastRefusal = "the Skip ahead offer is no longer current"
      onChange?()
      return false
    }
    // A press on a card the poll had not yet counted (the window came on screen between ticks)
    // proves the person saw it: the offered row comes first.
    noteSkipAheadOffered(polish: pick, secondsLeft: secondsLeft, waitedSeconds: waitedSeconds)
    // The transition decides on these fresh facts, not on a re-measure still in flight.
    var fresh = state.readiness
    fresh.speech = speech
    fresh.speechInstalled = true
    fresh.engineWarm = true
    fresh.microphoneGranted = true
    fresh.accessibilityGranted = true
    fresh.accessibilityLimited = false
    fresh.accessibilityChecking = false
    send(.readinessChanged(fresh))
    // The polish model may itself have become ready in that pass: Practice opened with polish.
    guard state.step == .gettingReady else { return false }
    send(.skipAheadAccepted)
    guard state.step == .practice, state.deferredPolish == pick else { return false }
    if var log = skipAheadLog, !log.ended {
      log.ended = true
      skipAheadLog = log
      onObservation?(
        .skipAhead(
          .skipped, polish: pick, secondsLeft: secondsLeft, waitedSeconds: waitedSeconds,
          visit: skipAheadVisitID))
    }
    // The person keeps this pick through Practice and completion, so it is the selection now,
    // whatever happens to its download (a queued start refused for disk, a transfer that began
    // under an earlier pick of the same model).
    deps.downloads.selectPolish(pick)
    // Speech is installed (the offer requires it), so a polish waiting behind it starts now. A
    // refusal (disk) sets the block Practice's note reads; Practice itself stays open.
    startQueuedPolishIfSpeechInstalled()
    onChange?()
    return true
  }

  /// While AI polish is on screen, a changed Apple Intelligence state re-forms the held advice
  /// (plan M77): the cards follow what the Mac can run now. The runtime's samples and rechecks
  /// (M53) arrive here through `refreshReadiness`. Nothing else re-forms it here, so a background
  /// rules adoption alone never rewrites the cards on screen, and picks are never touched.
  private func refreshPolishAdviceIfAppleIntelligenceChanged() {
    guard [.polishIntro, .polishPick, .polishSeeAll].contains(state.step) else { return }
    let advice = deps.recommended(state.choices.languageMode)
    guard advice.appleIntelligence != state.recommended.appleIntelligence else { return }
    state.recommended = advice
    onChange?()
  }

  /// Re-measures readiness for the current picks and feeds it to the flow. Live producers
  /// (polling, owner observers) call this; a result for an older generation or pick drops.
  func refreshReadiness() {
    guard isActive else { return }
    refreshPolishAdviceIfAppleIntelligenceChanged()
    let generation = generation
    let choices = state.choices
    readinessTask?.cancel()
    readinessTask = Task { [weak self] in
      guard let self else { return }
      let readiness = await OnboardingReadinessReader.measure(
        choices, from: self.deps.readinessSources)
      guard !Task.isCancelled, self.isActive, self.generation == generation,
        self.state.choices == choices
      else { return }
      self.startQueuedPolishIfSpeechInstalled()
      self.updateSleepAssertion()
      self.send(.readinessChanged(readiness))
      self.requestWarmIfNeeded(readiness)
    }
    if let readinessTask { startedTasks?.append(readinessTask) }
  }

  /// A readiness-relevant fact changed: clear the facts first, so an old pass (a replaced key, a
  /// revoked grant, an unloaded model) can never stand while the re-measure is pending, then
  /// re-measure. Clearing never moves the flow backward, except #4923: a committed Choose Apps
  /// grant is carried into the cleared facts, so Setup returns to Permissions (and writes that
  /// checkpoint) in this same main-actor turn, before any later Accessibility sample can ask for
  /// the limited repair restart.
  func invalidateReadiness() {
    guard isActive else { return }
    readinessTask?.cancel()
    var cleared = OnboardingReadiness()
    seedAccessibilityFacts(&cleared)
    send(.readinessChanged(cleared))
    refreshReadiness()
  }

  /// #4923: records a blocking Accessibility fact (limited, checking) that the cached
  /// classification has and the current readiness lacks. A limited fact moves unfinished Setup
  /// back to Permissions and saves that checkpoint (reducer), in this main-actor turn.
  /// Returns whether it moved Setup to another step.
  @discardableResult
  func applyCachedAccessibilityBlock() -> Bool {
    var readiness = state.readiness
    seedAccessibilityFacts(&readiness)
    let adds =
      (readiness.accessibilityLimited && !state.readiness.accessibilityLimited)
      || (readiness.accessibilityChecking && !state.readiness.accessibilityChecking)
    guard adds else { return false }
    readiness.accessibilityGranted = false
    let step = state.step
    send(.readinessChanged(readiness))
    return state.step != step
  }

  /// #4923: called before a limited repair restart quits. Running Setup moves through `send`;
  /// dormant Setup rewrites its saved checkpoint through the same reducer, with no window and
  /// no download. Completed Setup and a checkpoint already on Permissions are left alone.
  func saveForLimitedRestart() {
    if isActive {
      applyCachedAccessibilityBlock()
      return
    }
    if let data = OnboardingCheckpoint.movedForLimitedAccessibility(
      legacyState: deps.legacyState(), data: deps.checkpointData(), now: deps.now())
    {
      deps.writeCheckpoint(data)
    }
  }

  /// #4923: the blocking Accessibility facts (limited, checking) from the owner's cached
  /// classification. Readiness itself (granted) waits for the next measure.
  private func seedAccessibilityFacts(_ readiness: inout OnboardingReadiness) {
    guard let read = deps.readinessSources.accessibility else { return }
    readiness.setAccessibilityBlockingFacts(read())
  }

  // MARK: Downloads

  /// Retry after a block: clears it and starts the current picks again.
  func retryDownloads() {
    guard isActive else { return }
    minDiskGeneration = deps.refreshDiskSpace()
    let previous = block
    holdBlockObservation = true
    block = nil
    if let speech = state.choices.speech { startSpeech(speech, retry: true) }
    if let polish = state.choices.polish { startPolish(polish, retry: true) }
    holdBlockObservation = false
    if block != previous { reportBlock() }
    onChange?()
  }

  /// Cancel on the download screen: the OWNERS' explicit cancels (a coordinator task
  /// cancellation never stops a transfer), then the coordinator's own work.
  func cancelDownloads() {
    endWarm(cancelLoad: true)
    cancelOwnedTransfers()
    onObservation?(.downloadsCancelled)
    queuedPolish = nil
    speechTask?.cancel()
    generation &+= 1
    speechGeneration &+= 1
    updateSleepAssertion()
    onChange?()
  }

  // MARK: Lifecycle

  /// Restart Onboarding: cancels this flow's downloads (installed models and stored keys
  /// stay), invalidates pending work and readiness, deletes the checkpoint through
  /// SettingsManager and starts at Welcome.
  func reset() {
    cancelDownloads()
    readinessTask?.cancel()
    block = nil
    lastRefusal = nil
    deps.restartOnboarding()
    state = freshState()
    // #4845: Start over begins again at Welcome, so the next Getting ready starts a new minute.
    // The window visit goes on (no end row is sent), so its Skip ahead log and key stay: a visit
    // sends at most three rows.
    gettingReadyEnteredAt = nil
    startedAt = deps.now()
    resumedFromCheckpoint = false
    minDiskGeneration = deps.refreshDiskSpace()
    isActive = true
    onObservation?(.reset)
    onChange?()
  }

  #if DEBUG
    /// DEBUG positioning for the door's `onboarding goto` (plan §3.9): never evidence that a
    /// prerequisite passed. It ends pending speech and readiness work, clears readiness (re-
    /// measured live), then saves the checkpoint and the legacy projection like any move.
    /// `done` is refused by the door: finishing goes through the real events.
    func debugGoto(_ step: OnboardingStep) {
      guard isActive, step != .done else { return }
      speechTask?.cancel()
      readinessTask?.cancel()
      generation &+= 1
      speechGeneration &+= 1
      endWarm(cancelLoad: false)  // positioning: the result is stale, the load may continue
      var target = state
      target.step = step
      target.downloadsReturn = nil
      target.recoveringReadiness = false
      target.readiness = OnboardingReadiness()
      apply(
        OnboardingTransition(state: target, outcome: .moved, effects: [.persistCheckpoint]),
        after: state)
    }
  #endif

  /// App quit: the checkpoint is already written. This ends the coordinator's work and
  /// releases its sleep assertion. Delivery keeps partial bytes. If Setup's AI polish
  /// download is paused after relaunch, the user can press Resume (#4845).
  func quit() {
    endWarm(cancelLoad: true)
    isActive = false
    speechTask?.cancel()
    readinessTask?.cancel()
    generation &+= 1
    speechGeneration &+= 1
    updateSleepAssertion()
  }

  // MARK: Private

  // MARK: Warm-up (P2)

  /// Getting ready's Try again after a local polish model failed to load (plan M83): the
  /// selected model's activation and probe through its owner, then a fresh readiness pass for
  /// the current picks. A result for another pick drops in `refreshReadiness`.
  func retryPolish() {
    guard isActive, let polish = state.choices.polish, state.readiness.polish == polish,
      state.readiness.polishFailed
    else { return }
    deps.downloads.retryPolishLoad(polish)
    invalidateReadiness()
  }

  /// The screen's Try again after a warm-up failure: the next readiness pass asks once more.
  func retryWarmup() {
    guard isActive, warmFailed else { return }
    warmFailed = false
    warmAttempt += 1
    onChange?()
    refreshReadiness()
  }

  private static let warmSteps: Set<OnboardingStep> = [
    .downloads, .permissions, .key, .gettingReady, .practice,
  ]

  /// Asks the engine owner to warm the current pick once per context, when a readiness pass
  /// for that pick reads installed and not warm. Never per poll; never after a failure.
  private func requestWarmIfNeeded(_ readiness: OnboardingReadiness) {
    // The pick read warm: its request is fulfilled. A later cold read for the same pick is an
    // unload (the unload-after-each-take policy after a Practice take), so it asks once more
    // instead of waiting forever on a context that already succeeded.
    if readiness.engineWarm, readiness.speech == state.choices.speech,
      warmRequested == currentWarmContext
    {
      warmRequested = nil
    }
    guard isActive, !warmFailed, Self.warmSteps.contains(state.step),
      let speech = state.choices.speech, readiness.speech == speech, readiness.speechInstalled,
      !readiness.engineWarm
    else { return }
    let context = WarmContext(
      engine: speech, speechGeneration: speechGeneration, attempt: warmAttempt)
    guard warmRequested != context, let warmup = deps.warmEngine(speech) else { return }
    warmRequested = context
    warmRequests &+= 1
    let request = warmRequests
    let task = Task { [weak self] in
      // Queued work invalidated before it starts never reaches the owner.
      guard let self, !Task.isCancelled, self.isActive, self.warmRequested == context,
        self.currentWarmContext == context
      else { return }
      self.warmOwned = (request, warmup.cancel)
      let outcome = await warmup.run()
      // The load ended: this request no longer owns anything, stale or not.
      if self.warmOwned?.request == request { self.warmOwned = nil }
      guard self.isActive, self.warmRequested == context, self.currentWarmContext == context
      else { return }  // a stale answer: another pick, reset or quit since
      switch outcome {
      case .ready:
        self.refreshReadiness()  // live readiness decides; a warm answer opens nothing
      case .failed:
        self.warmFailed = true
        self.onObservation?(.warmFailed(step: self.state.step))
        self.onChange?()
      case .cancelled:
        break  // not a failure; not asked again in this context
      }
    }
    warmTask = task
    startedTasks?.append(task)
  }

  private var currentWarmContext: WarmContext? {
    state.choices.speech.map {
      WarmContext(engine: $0, speechGeneration: speechGeneration, attempt: warmAttempt)
    }
  }

  /// Ends warm work. Always: the context is cleared, so an answer still to come is stale and
  /// a new context may ask again. With `cancelLoad`: a queued task is cancelled before it
  /// reaches the owner, and a running load is cancelled through its OWN captured driver. Without
  /// it (a language-only change, DEBUG positioning) the running load keeps its owned handle.
  private func endWarm(cancelLoad: Bool) {
    if cancelLoad {
      // Only a QUEUED task is cancelled: a running one awaits the owner's single flight, which
      // other callers may share, so a running load is ended through the owner's cancel instead.
      if warmOwned == nil { warmTask?.cancel() }
      warmTask = nil
      if let owned = warmOwned {
        warmOwned = nil
        let cancel = owned.cancel
        let cancellation = Task { await cancel() }
        startedTasks?.append(cancellation)
      }
    }
    warmRequested = nil
    warmFailed = false
  }

  private func nextDownloadRequest() -> Int {
    downloadRequests &+= 1
    return downloadRequests
  }

  private func reportBlock() {
    onObservation?(.blockChanged(block, step: state.step, choices: state.choices))
  }

  private func freshState() -> OnboardingFlowState {
    var s = OnboardingFlowState()
    s.recommended = deps.recommended(nil)
    return s
  }

  /// Explicit owner cancels for every unfinished transfer this flow requested; installed
  /// models are left alone (a cancel records a decline for some owners).
  private func cancelOwnedTransfers() {
    // Never for an installed model. An `unknown` one is resolved through the owner first and
    // cancelled only if it is not installed and no newer start owns that engine since (P1).
    for engine in ownedSpeech {
      switch deps.downloads.speechPhase(engine) {
      case .installed:
        continue
      case .unknown:
        let owner = speechOwnershipStarts[engine, default: 0]
        let cancellation = Task { [weak self] in
          guard let self else { return }
          let installed = await self.deps.downloads.resolveSpeechInstalled(engine)
          guard !installed, self.speechOwnershipStarts[engine, default: 0] == owner else { return }
          self.deps.downloads.cancelSpeech(engine)
        }
        startedTasks?.append(cancellation)
      default:
        deps.downloads.cancelSpeech(engine)
      }
    }
    let cancellable: (OnboardingDownloadPhase?) -> Bool = { $0 != .installed && $0 != .unknown }
    for id in ownedPolish where cancellable(deps.downloads.polishPhase(id)) {
      deps.downloads.cancelPolish(id)
    }
    ownedSpeech.removeAll()
    ownedPolish.removeAll()
  }

  private func apply(_ transition: OnboardingTransition, after before: OnboardingFlowState) {
    var deferred: [OnboardingEffect] = []
    for effect in transition.effects {
      switch effect {
      case .persistCheckpoint:
        // Before the new step is published (plan §5 pre-terminal ordering).
        let checkpoint = OnboardingCheckpoint(
          state: transition.state, startedAt: startedAt ?? deps.now(), savedAt: deps.now())
        if let data = try? checkpoint.encoded() { deps.writeCheckpoint(data) }
      default:
        deferred.append(effect)
      }
    }
    state = transition.state
    if state.step == .gettingReady, before.step != .gettingReady, gettingReadyEnteredAt == nil {
      gettingReadyEnteredAt = deps.uptime()
    }
    let picksChanged = before.choices != state.choices
    let resubmittingDownload = deferred.contains {
      if case .startSpeechDownload = $0 { return true }
      if case .startPolishDownload = $0 { return true }
      return false
    }
    if picksChanged || resubmittingDownload {
      if case .insufficientDisk = block {
        minDiskGeneration = deps.refreshDiskSpace()
        if !picksChanged { self.block = preflightBlock() }
      } else if picksChanged {
        _ = deps.refreshDiskSpace()
      }
    }
    updateDownloadBlock(after: before.choices, effects: &deferred)
    if let language = state.choices.languageMode, language != before.choices.languageMode {
      // Before any speech work that depends on it.
      deps.writeLanguage(language)
    }
    let legacy = state.legacyState
    if legacy != before.legacyState, legacy != .completed { deps.writeLegacyState(legacy) }
    if before.choices.polish != state.choices.polish
      || before.choices.cloudProvider != state.choices.cloudProvider
      || before.choices.cloudModel != state.choices.cloudModel,
      let polish = state.choices.polish, OnboardingDownloads.localModel(forPolish: polish) == nil
    {
      deps.writeNonLocalPolish(state.choices)
      queuedPolish = nil
    }
    for effect in deferred {
      switch effect {
      case .persistCheckpoint: break
      case .startSpeechDownload(let engine): startSpeech(engine, retry: false)
      case .startPolishDownload(let id): startPolish(id, retry: false)
      case .recordPracticeOutcome(let outcome): deps.onPracticeOutcome(outcome)
      case .markCompleted: complete()
      }
    }
    onChange?()
  }

  private func updateDownloadBlock(
    after previous: OnboardingChoices, effects: inout [OnboardingEffect]
  ) {
    let picks = state.choices
    guard let block, previous.speech != picks.speech || previous.polish != picks.polish else {
      return
    }
    switch block {
    case .speechRefused(let engine):
      if engine != picks.speech { self.block = nil }
    case .polishRefused(let id):
      if id != picks.polish { self.block = nil }
    case .insufficientDisk:
      self.block = preflightBlock()
      // A disk refusal never reached the owner. If the new picks fit and the speech choice
      // did not change, the reducer has no speech-start effect to retry that missing model.
      if self.block == nil, let speech = picks.speech, speech == previous.speech,
        speechStartsInFlight == 0, deps.downloads.speechPhase(speech) == .notStarted
      {
        effects.insert(.startSpeechDownload(speech), at: 0)
      }
      // The same full disk stopped the polish start; a smaller speech model made room for it.
      if self.block == nil, let polish = picks.polish, polish == previous.polish,
        OnboardingDownloads.localModel(forPolish: polish) != nil,
        deps.downloads.polishPhase(polish) == .notStarted
      {
        effects.append(.startPolishDownload(polish))
      }
    }
  }

  private func complete() {
    speechTask?.cancel()
    readinessTask?.cancel()
    queuedPolish = nil
    isActive = false
    updateSleepAssertion()
    deps.markCompleted()
    // After the durable write, before completion hands Setup back.
    onObservation?(
      .completed(
        resolvedChoices(state.choices), interrupted: false,
        rulesVersion: state.recommended.rulesVersion,
        polishDeferred: state.deferredPolish != nil && state.deferredPolish == state.choices.polish,
        skipAhead: skipAheadVisitSummary()))
    deps.onCompleted()
  }

  /// The picks for the completion summary: any pick the flow never set reads the saved setting.
  private func resolvedChoices(_ choices: OnboardingChoices) -> OnboardingChoices {
    let saved = deps.savedChoices()
    var c = choices
    if c.languageMode == nil { c.languageMode = saved.languageMode }
    if c.speech == nil { c.speech = saved.speech }
    if c.polish == nil {
      c.polish = saved.polish
      c.cloudProvider = saved.cloudProvider
      c.cloudModel = saved.cloudModel
    }
    return c
  }

  /// The selected pair still to download against free space (plan M8): the speech download's own
  /// requirement (#5414: below it the download is refused), the polish model × 1.2. Installed
  /// models add nothing; unknown sizes or free space skip the check (delivery checks again).
  private func preflightBlock() -> OnboardingDownloadBlock? {
    preflightBlock(speech: state.choices.speech)
  }

  /// #5414: whether choosing `model` instead of the current speech pick would pass the same
  /// live disk check (with the current polish pick). Downloads offers "Choose another speech
  /// model" and Compare enables a row only when this is true.
  func fitsOnDisk(_ model: SpeechModelID) -> Bool {
    preflightBlock(speech: model) == nil
  }

  private func preflightBlock(speech: SpeechModelID?) -> OnboardingDownloadBlock? {
    var needed: Int64 = 0
    // Only a model KNOWN to be missing counts; `unknown` is never missing (P1).
    let missing: (OnboardingDownloadPhase?) -> Bool = { $0 != .installed && $0 != .unknown }
    if let speech, missing(deps.downloads.speechPhase(speech)) {
      // With a part saved the download needs less than a first one; it credits the part itself
      // and stays the last word, so only a first download is held to its full requirement.
      let first = deps.downloads.speechPhase(speech) == .notStarted
      needed +=
        (first ? deps.speechRequiredBytes(speech) : nil)
        ?? deps.downloadBytes(.speech(speech)).map { $0 + $0 / 5 } ?? 0
    }
    if let polish = state.choices.polish,
      let model = OnboardingDownloads.localModel(forPolish: polish),
      missing(deps.downloads.polishPhase(polish))
    {
      let bytes = deps.downloadBytes(.polish(model)) ?? 0
      needed += bytes + bytes / 5
    }
    guard needed > 0 else { return nil }
    guard let free = deps.availableDiskBytes?(needed, minDiskGeneration) ?? deps.freeDiskBytes()
    else { return nil }
    return free < needed ? .insufficientDisk(neededBytes: needed, freeBytes: free) : nil
  }

  private func startSpeech(_ engine: SpeechModelID, retry: Bool) {
    if let blocked = preflightBlock() {
      block = blocked
      return
    }
    let speechGeneration = speechGeneration
    speechTask?.cancel()
    speechStartsInFlight += 1
    updateSleepAssertion()
    let bytes = deps.downloadBytes(.speech(engine))
    speechTask = Task { [weak self] in
      guard let self else { return }
      defer {
        self.speechStartsInFlight -= 1
        self.updateSleepAssertion()
      }
      // A cancelled task still enters its body: do nothing (not even the pick write) once it
      // was cancelled or superseded before it ran.
      guard !Task.isCancelled, self.speechGeneration == speechGeneration else { return }
      // The owner's installed fact first: an unanswered model reads `unknown`, which the
      // synchronous preflight above does not count, so check again once it is answered.
      _ = await self.deps.downloads.resolveSpeechInstalled(engine)
      guard !Task.isCancelled, self.isActive, self.speechGeneration == speechGeneration else {
        return
      }
      if let blocked = self.preflightBlock() {
        self.block = blocked
        self.onChange?()
        return
      }
      // Owned only once a request will really be sent (Cancel then reaches the owner).
      self.ownedSpeech.insert(engine)
      self.speechOwnershipStarts[engine, default: 0] &+= 1
      // Parakeet answers only after its attempt, so the attempt starts here, before the owner
      // (a retry clears the old failure) can change the phase.
      let request = self.nextDownloadRequest()
      self.onObservation?(
        .downloadStarting(
          .speech(engine), request: request, at: self.deps.now(), bytes: bytes,
          ownerReportsEnd: self.deps.downloads.speechReportsEnd(engine)))
      let start =
        retry
        ? await self.deps.downloads.retrySpeech(engine)
        : await self.deps.downloads.startSpeech(engine)
      // Every answer, even when the pick has since changed (a late answer keeps its own start).
      self.onObservation?(.downloadAnswered(request: request, start.answer, ended: start.ended))
      // Re-check after the (possibly whole-attempt) await before publishing anything.
      guard !Task.isCancelled, self.isActive, self.speechGeneration == speechGeneration,
        self.state.choices.speech == start.id
      else { return }
      switch start.answer {
      case .refused: self.block = .speechRefused(engine)
      case .superseded, .noDownload: break
      case .requested, .alreadyInstalled: self.startQueuedPolishIfSpeechInstalled()
      }
      self.onChange?()
    }
    if let speechTask { startedTasks?.append(speechTask) }
  }

  private func startPolish(_ id: String, retry: Bool) {
    guard OnboardingDownloads.localModel(forPolish: id) != nil else { return }
    if let blocked = preflightBlock() {
      block = blocked
      return
    }
    // Below the memory threshold polish waits for speech to be on the Mac (plan §3.4).
    if !deps.downloadsInParallel(), let speech = state.choices.speech,
      deps.downloads.speechPhase(speech) != .installed
    {
      queuedPolish = id
      return
    }
    queuedPolish = nil
    let request = nextDownloadRequest()
    let bytes = OnboardingDownloads.localModel(forPolish: id).flatMap {
      deps.downloadBytes(.polish($0))
    }
    onObservation?(
      .downloadStarting(
        .polish(id), request: request, at: deps.now(), bytes: bytes, ownerReportsEnd: false))
    let start = retry ? deps.downloads.retryPolish(id) : deps.downloads.startPolish(id)
    if start.answer == .requested { ownedPolish.insert(id) }
    onObservation?(.downloadAnswered(request: request, start.answer, ended: start.ended))
    guard state.choices.polish == start.id else { return }
    if start.answer == .refused { block = .polishRefused(id) }
    updateSleepAssertion()
  }

  /// Starts the queued polish only if it is still the current pick and speech is installed.
  private func startQueuedPolishIfSpeechInstalled() {
    guard let queued = queuedPolish else { return }
    guard state.choices.polish == queued else {
      queuedPolish = nil
      return
    }
    guard let speech = state.choices.speech, deps.downloads.speechPhase(speech) == .installed
    else { return }
    startPolish(queued, retry: false)
  }

  /// Holds the idle-sleep assertion while a speech start is being decided or any transfer
  /// this flow requested is downloading or verifying (plan M30). A queued polish waiting on a
  /// failed speech download holds nothing (M50). Never held once the flow is inactive.
  private func updateSleepAssertion() {
    let active: (OnboardingDownloadPhase?) -> Bool = { phase in
      switch phase {
      case .downloading, .verifying: true
      default: false
      }
    }
    let running =
      isActive
      && (speechStartsInFlight > 0
        || ownedSpeech.contains { active(deps.downloads.speechPhase($0)) }
        || ownedPolish.contains { active(deps.downloads.polishPhase($0)) })
    if running, !holdsSleepAssertion {
      deps.acquireSleepAssertion()
      holdsSleepAssertion = true
    } else if !running, holdsSleepAssertion {
      deps.releaseSleepAssertion()
      holdsSleepAssertion = false
    }
  }
}

extension OnboardingCoordinator {
  /// Writes an Apple Intelligence, cloud or off pick through SettingsManager: the provider,
  /// then the cloud model (after the provider, whose setter canonicalizes the model).
  static func writeNonLocalPolish(_ choices: OnboardingChoices, to settings: SettingsManager) {
    switch choices.polish {
    case OnboardingChoices.polishOff?:
      settings.llmProvider = .none
    case OnboardingChoices.polishCloud?:
      guard let provider = choices.cloudProvider else { return }
      settings.llmProvider = provider
      // #5394: Setup's cloud choice is a saved key, so OpenAI polish must use that key.
      if provider == .openAI { settings.openAIAuthMode = .apiKey }
      if let model = choices.cloudModel { settings.llmModel = model }
    case let id? where SetupRules.registeredPolish[id]?.provider == .appleIntelligence:
      settings.llmProvider = .appleIntelligence
    default:
      return
    }
  }
}

/// The idle-sleep assertion Setup holds while its downloads run (plan M30), the same IOKit
/// assertion and reason the old onboarding view model used. Acquire and release are idempotent.
@MainActor
final class OnboardingSleepAssertion {
  private var assertionID: IOPMAssertionID = 0
  private var held = false

  func acquire() {
    guard !held else { return }
    let reason = "EnviousWispr is downloading the speech model" as CFString
    held =
      IOPMAssertionCreateWithName(
        kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
        IOPMAssertionLevel(kIOPMAssertionLevelOn), reason, &assertionID) == kIOReturnSuccess
  }

  func release() {
    guard held else { return }
    IOPMAssertionRelease(assertionID)
    held = false
  }
}
