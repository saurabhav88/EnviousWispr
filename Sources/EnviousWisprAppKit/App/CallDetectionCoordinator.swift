import AVFoundation
import AppKit
import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// CallDetectionCoordinator turns call-app microphone use into EnviousMeet prompts, starts and
/// stops (#4012 §3b). CallSourceDiscovery owns the shared microphone/evidence collection; this
/// layer translates: readings go into `CallDetectionPolicy`, the policy's commands are carried
/// out, and their results go back in as events. What the panel shows is the policy's
/// `interaction`, drawn here and nowhere else. Meetings themselves stay `MeetingCoordinator`'s,
/// and every Start goes through `MeetingStartFlow`. A limb: when anything here fails, manual
/// Start and Stop and dictation go on unchanged.
@MainActor
final class CallDetectionCoordinator {
  struct Dependencies {
    var settings: SettingsManager
    var meetingPhase: @MainActor () -> MeetingCoordinator.Phase
    /// `MeetingCoordinator.stop(reason:)`: the policy names the route (#4249).
    var stopMeeting: @MainActor (MeetingEndedTelemetry.StopReason) async -> Void
    /// A Start for a call (`MeetingStartFlow.requestStart(from: .detected, callApp:)`).
    var requestStart: @MainActor (CallAppFamily?) async -> MeetingStartFlow.Outcome
    /// The user's own Start from the panel (Start recording on the failed-switch card): the manual route, which
    /// may ask macOS or show the explainer because the user asked for it.
    var startByUser: @MainActor (CallAppFamily?) async -> MeetingStartFlow.Outcome
    /// Whether a detected Start would stop for setup, a macOS prompt or the explainer
    /// (`MeetingStartFlow.detectedStartIsBlocked`); a switch checks it before stopping.
    var detectedStartIsBlocked: @MainActor () -> Bool
    /// #4893: a fresh disk-space read off the main thread, so a switch Yes checks
    /// `detectedStartIsBlocked` against a current value (`MeetingCoordinator.refreshStartCapacity`).
    var refreshStartCapacity: @MainActor () async -> Void
    var dictationActive: @MainActor () -> Bool
    var showMeetingPage: @MainActor () -> Void
    /// #4578: EnviousMeet > Models, where a speech engine is downloaded.
    var showMeetingModels: @MainActor () -> Void
    var emit: @MainActor (MeetingCallPromptTelemetry) -> Void
    /// The evidence for one holder, read off the main actor with its own bound.
    var snapshot:
      @Sendable (CallAppCatalog.Rule, Int32, CallEvidenceReader.RetainedTarget?) async
        -> CallEvidenceReader.Snapshot = { rule, pid, retained in
          await CallEvidenceRead.boundedSnapshot(rule: rule, pid: pid, retained: retained)
        }
    /// Seconds since the Mac started, as a Date: the countdown and timeouts measure elapsed
    /// time, so changing the Mac's clock never moves them (review r15 F4).
    var now: @MainActor () -> Date = {
      Date(timeIntervalSinceReferenceDate: ProcessInfo.processInfo.systemUptime)
    }
    /// The panel under the menu bar (`CallPromptPanel` in the app); tests hand in a stand-in.
    var makePresenter: @MainActor () -> any CallPromptPresenting
    /// Tests can supply microphone frames without starting real hardware.
    var pollMicrophone: (@MainActor () -> Void)? = nil
    /// #4232: the attempt a recording will transcribe (`MeetingCoordinator.pendingAttemptID`),
    /// read before a call-flow stop so its notes card follows that attempt only.
    var pendingAttemptID: @MainActor (UUID) -> UUID? = { _ in nil }
    /// #4232: where the followed attempt's notes stand (`MeetingCoordinator.notesFollowUp`).
    var notesFollowUp: @MainActor (UUID, UUID) -> MeetingCoordinator.NotesFact = { _, _ in .ended }
    /// #4232: opens a meeting in History (the menu's Show in History route).
    var showMeeting: @MainActor (UUID) -> Void = { _ in }
    /// #4232: whether the Mac's sound is being captured for this recording now.
    var callSoundCaptured: @MainActor (UUID) -> Bool = { _ in false }
    /// #4249: the recording's live words (`MeetingCoordinator.liveTranscript`), read to hold a
    /// microphone-release countdown while the far side still speaks.
    var liveTranscript: @MainActor () -> MeetingLiveWords.Transcript? = { nil }
    /// #4249: the wall clock `MeetingCoordinator.Phase.recording(startedAt:)` is stamped with;
    /// only its difference to `startedAt` is used, mapped into `now`'s clock.
    var wallNow: @MainActor () -> Date = { Date() }
    /// #4249: `MeetingCoordinator.noteCallFacts`, for `meeting.ended`.
    var noteCallFacts: @MainActor (UUID, CallDetectionPolicy.CallFacts) -> Void = { _, _ in }
    /// Bounded off-main microphone check run for a switch Yes press.
    var checkSwitchMicrophone:
      (@MainActor () async -> PermissionQueryOutcome<AVAuthorizationStatus>)? = nil
    /// Non-microphone switch blocker check (setup, explainer, disk); mic authority comes from the press.
    var switchStartIsBlockedIgnoringMicrophone: (@MainActor () -> Bool)? = nil
    /// Starts a detected call carrying the confirmed switch microphone grant without a second read.
    var requestConfirmedStart:
      (
        @MainActor (CallAppFamily?, PermissionQueryOutcome<AVAuthorizationStatus>) async ->
          MeetingStartFlow.Outcome
      )? = nil
  }

  /// #4232 card lifetimes: the writing card's cap, the ready card, the menu-bar start card.
  nonisolated static let notesWritingCap: TimeInterval = 120
  nonisolated static let notesReadyLength: TimeInterval = 60
  nonisolated static let manualStartLength: TimeInterval = 2

  static let presentationTick: TimeInterval = 0.5

  private let deps: Dependencies
  private var policy = CallDetectionPolicy()
  #if DEBUG
    /// #4249: the last decision state written to `app.log`, without its changing age, so a quiet
    /// call writes nothing and a change writes one line.
    private var lastDecisionKey: String?
    var onDecisionLogForTesting: (@MainActor ([String]) -> Void)?
  #endif
  /// Shared with speaker capture, including recordings made with prompts Off.
  let discovery: CallSourceDiscovery
  private lazy var panel: any CallPromptPresenting = deps.makePresenter()
  /// Whether the real call pop-up is on screen; the Diagnostics preview steps aside for it.
  var isPromptShowing: Bool { panel.isShowing }
  private var timer: Timer?
  private var timerGeneration = 0
  private var started = false
  private var isInDecisionPass = false
  private var pendingDecisionStep = false
  private var pendingIdleCleanup = false
  private var lastObservedMeetingPhase: CallDetectionPolicy.Meeting = .idle
  private var cachedAppsOff: (raw: String, value: Set<String>)?
  private var cachedNoTimestamps: (raw: String, value: [String: [TimeInterval]])?
  private var watching: Bool { discovery.watching }
  private var wakeObserver: NSObjectProtocol?

  private var readEnabled: Bool?
  private var readStopped = false
  private typealias RefreshRequest = CallSourceDiscovery.RefreshRequest
  private struct PendingPress {
    let token: Int
    let button: CallDetectionPolicy.Button
    let request: RefreshRequest?
    /// #4893: a Yes on a switch question reads disk space before it can stop the recording.
    let readsCapacity: Bool
  }
  private var pressRefreshTask: Task<Void, Never>?
  private var activePress: PendingPress?
  private var queuedPress: PendingPress?
  private var pressMicOutcome: (token: Int, outcome: PermissionQueryOutcome<AVAuthorizationStatus>)?
  private var confirmedSwitchGrants: [Int: PermissionQueryOutcome<AVAuthorizationStatus>] = [:]
  /// What the panel was last drawn with: the policy token for a policy card, a presentation
  /// generation for the coordinator's own cards.
  private var drawnKey: DrawKey?
  private enum DrawKey: Equatable {
    case policy(Int)
    case own(Int)
  }
  /// #4232: a countdown the user closed with ×. Its token is never redrawn; the countdown goes on.
  private var hiddenToken: Int?
  /// #4232: the attempt each call-flow stop froze before awaiting the stop, by meeting.
  private var frozenAttempts: [UUID: UUID] = [:]
  /// #4232: the one recording whose notes the panel follows.
  private struct NotesFollow {
    let meetingID: UUID
    let attemptID: UUID
    /// New when Ready replaces Writing, so a Writing button can never act on Ready.
    var generation: Int
    var writingShownAt: Date?
    var writingHidden = false
    var readySince: Date?
  }
  private var follow: NotesFollow?
  /// #4232: the two-second menu-bar start card.
  private struct ManualCard {
    let recordingID: UUID
    /// The linked call, or nil for the microphone card (its Mac-sound line is read each draw).
    let call: CallAppIdentity?
    let until: Date
    let generation: Int
  }
  private var manualCard: ManualCard?
  private var ownGeneration = 0
  /// #4249: the call track's live-word progress for one recording: the furthest word end seen
  /// and when (in `now`'s clock) it last advanced. Reset when the recording changes.
  private struct CallWords {
    let meetingID: UUID
    /// The first running snapshot (even an empty one) only sets the baseline.
    var baselineSet = false
    var maxEndMs: Int?
    var advancedAt: Date?
    /// Any track, for the silence backstop: the furthest word end and when words last
    /// advanced (or, at the first sighting, when existing words were first seen).
    var anyBaselineSet = false
    var anyMaxEndMs: Int?
    var anyWordsAt: Date?
  }
  private var callWords: CallWords?
  /// #4249: the call facts last handed to the meeting, so only a change is sent.
  private var reportedFacts: (meetingID: UUID, facts: CallDetectionPolicy.CallFacts)?

  init(dependencies: Dependencies, discovery: CallSourceDiscovery? = nil) {
    deps = dependencies
    self.discovery =
      discovery
      ?? CallSourceDiscovery(
        dependencies: .init(
          snapshot: dependencies.snapshot, now: dependencies.now,
          pollMicrophone: dependencies.pollMicrophone))
    self.discovery.keepPolling = { [weak self] in self?.policy.isTrackingCalls ?? false }
    self.discovery.tracksRule = { [weak self] in self?.policy.isTracking($0) ?? false }
    self.discovery.tracksTarget = { [weak self] in self?.policy.isTracking($0) ?? false }
    self.discovery.isCurrentTarget = { [weak self] in
      guard let self, !self.readStopped else { return false }
      return self.policy.isCurrent($0)
    }
    self.discovery.hasQueuedPress = { [weak self] in self?.queuedPress != nil }
    self.discovery.onProjectionChange = { [weak self] in self?.observe() }
    self.discovery.onChange = { [weak self] in self?.step() }
    self.discovery.updateCustomCallApps(registeredCustomBundleIDs)
  }

  /// Starts call detection, waking its presentation clock only on demand.
  func start() {
    guard !started else { return }
    started = true
    readStopped = false
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in
      MainActor.assumeIsolated {
        self?.handleWake()
      }
    }
    tick()
  }

  /// App quit: listeners and timers go away; a detected meeting is the meeting coordinator's.
  func shutDown() {
    started = false
    readStopped = true
    readEnabled = false
    pendingDecisionStep = false
    pendingIdleCleanup = false
    lastObservedMeetingPhase = .idle
    policy.invalidateAcceptedStart()
    queuedPress = nil
    discovery.promptDemand = false
    disarmClock()
    if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
    wakeObserver = nil
    follow = nil
    manualCard = nil
    panel.hide()
  }

  /// Re-evaluates call-detection settings immediately when `SettingsManager` changes a relevant key.
  func settingsChanged() {
    step()
  }

  /// #5750: single normalized custom call-app registration set shared by discovery, policy, and
  /// the debug call simulator.
  var registeredCustomBundleIDs: Set<String> {
    Set(
      CallAppCatalog.normalizedCustomBundleIDs(
        deps.settings.meetingCustomCallApps, ownBundleID: Bundle.main.bundleIdentifier))
  }

  /// #5750: syncs user-added custom call-app bundle IDs into discovery and re-evaluates policy.
  func customCallAppsChanged() {
    discovery.updateCustomCallApps(registeredCustomBundleIDs)
    step()
  }

  /// Updates clock demand when `MeetingCoordinator.phase` transitions; leaves policy evaluation to
  /// normal ticks or decision ingresses so start/stop completions keep their original ordering.
  func meetingPhaseChanged() {
    guard !readStopped else { return }
    let phase = Self.policyMeeting(from: deps.meetingPhase())
    if lastObservedMeetingPhase != .idle, phase == .idle {
      pendingIdleCleanup = true
    }
    lastObservedMeetingPhase = phase
    reconcileClock(meetingPhase: phase)
  }

  private func disarmClock() {
    guard timer != nil else { return }
    timerGeneration += 1
    timer?.invalidate()
    timer = nil
  }

  private func shouldRunClock(meetingPhase: CallDetectionPolicy.Meeting) -> Bool {
    #if DEBUG
      if discovery.simulation != nil { return true }
    #endif
    if manualCard != nil || follow != nil || policy.needsClock || pendingIdleCleanup {
      return true
    }
    return readEnabled == true && meetingPhase != .idle
  }

  private func reconcileClock(meetingPhase: CallDetectionPolicy.Meeting) {
    guard started, !readStopped, shouldRunClock(meetingPhase: meetingPhase) else {
      disarmClock()
      return
    }
    guard timer == nil else { return }
    timerGeneration += 1
    let generation = timerGeneration
    // Common modes: an open menu must not stop the prompt and countdown clocks (r6 F7).
    let clock = Timer(timeInterval: Self.presentationTick, repeats: true) { [weak self] _ in
      Task { @MainActor in self?.timerFired(generation: generation) }
    }
    RunLoop.main.add(clock, forMode: .common)
    timer = clock
  }

  private func timerFired(generation: Int) {
    guard started, !readStopped, generation == timerGeneration, timer != nil else { return }
    tick()
  }

  private static func policyMeeting(from phase: MeetingCoordinator.Phase)
    -> CallDetectionPolicy.Meeting
  {
    switch phase {
    case .idle: .idle
    case .starting, .stopping: .busy
    case .recording(let id, _): .recording(meetingID: id)
    }
  }

  /// Runs one synchronous `@MainActor` decision block, coalescing nested `step()` /
  /// `settingsChanged()` calls across lifetime refresh, policy mutation, drawing, and commands,
  /// then reconciles clock demand once the synchronous pass finishes.
  @discardableResult
  private func runDecision<Result>(
    _ body: () -> (result: Result, phase: CallDetectionPolicy.Meeting)
  ) -> Result {
    isInDecisionPass = true
    let out = body()
    var latestPhase = out.phase
    while pendingDecisionStep, !readStopped {
      pendingDecisionStep = false
      latestPhase = executeStep(refreshLifetime: true)
    }
    pendingDecisionStep = false
    isInDecisionPass = false
    reconcileClock(meetingPhase: latestPhase)
    return out.result
  }

  private func preflightDrainAndContext(
    forPress: Bool = false, refreshLifetime: Bool
  ) -> CallDetectionPolicy.Context {
    if refreshLifetime { updateReadLifetime() }
    while pendingDecisionStep, !readStopped {
      pendingDecisionStep = false
      _ = executeStep(refreshLifetime: false)
    }
    return context(forPress: forPress, refreshLifetime: false)
  }

  private var mode: CallDetectionPolicy.Mode {
    CallDetectionPolicy.Mode(rawValue: deps.settings.meetingCallDetection) ?? .ask
  }

  private func handleWake() {
    guard !readStopped else { return }
    if isInDecisionPass {
      policy.invalidateAcceptedStart()
      queuedPress = nil
      policy.noteWakeOrRestart(at: deps.now())
      discovery.noteWake()
      pendingDecisionStep = true
      return
    }
    runDecision {
      updateReadLifetime()
      policy.invalidateAcceptedStart()
      queuedPress = nil
      policy.noteWakeOrRestart(at: deps.now())
      discovery.noteWake()
      return ((), executeStep(refreshLifetime: false))
    }
  }

  @discardableResult
  private func updateReadLifetime() -> Bool {
    // Explicit test readings remain usable on hosts without the live CoreAudio API.
    let wanted = !readStopped && deps.settings.meetingOnboardingComplete && mode != .off
    if readEnabled != wanted {
      readEnabled = wanted
      policy.invalidateAcceptedStart()
      queuedPress = nil
      discovery.promptDemand = wanted
    }
    return wanted
  }

  private func tick() {
    guard !readStopped else { return }
    if isInDecisionPass {
      pendingDecisionStep = true
      return
    }
    runDecision {
      updateReadLifetime()
      #if DEBUG
        if discovery.simulation != nil { discovery.repeatSimulation() }
      #endif
      return ((), executeStep(refreshLifetime: false))
    }
  }

  private func observe(at decisionTime: Date? = nil) {
    policy.observe(discovery.policyReading(at: decisionTime))
  }

  private func refreshRequest(_ target: CallDetectionPolicy.RefreshTarget?) -> RefreshRequest? {
    discovery.refreshRequest(target)
  }

  private func refreshNow(_ request: RefreshRequest?) async {
    let allowed = runDecision {
      let wanted = updateReadLifetime()
      while pendingDecisionStep, !readStopped {
        pendingDecisionStep = false
        _ = executeStep(refreshLifetime: false)
      }
      return (wanted && !readStopped, lastObservedMeetingPhase)
    }
    guard allowed else { return }
    await discovery.refreshNow(request)
  }

  // MARK: - Policy

  /// Flow publishes synchronously before its recording dependency can suspend or finish.
  /// Only Policy selects/fixes the historical candidate; this layer transports fresh facts.
  func acceptedStart(_ request: CallDetectionPolicy.AcceptedStart) {
    guard !readStopped else { return }
    runDecision {
      let current = preflightDrainAndContext(refreshLifetime: true)
      guard !readStopped else { return ((), current.meeting) }
      let commands = policy.acceptedStart(request, current)
      consumeLaterLinks()
      draw()
      run(commands)
      discovery.reconcilePollSchedule()
      return ((), current.meeting)
    }
  }

  /// #4578: a hand-started meeting found no speech engine: the "No speech engine downloaded"
  /// card. False after quit, when no card can show.
  @discardableResult
  func showNoTranscriptionEngine() -> Bool {
    guard !readStopped else { return false }
    return runDecision {
      // Drain any lifetime-triggered step first so the note remains visible on return and clears on
      // the next normal policy step even when the presentation clock was parked.
      let current = preflightDrainAndContext(refreshLifetime: true)
      policy.noteNoTranscriptionEngine(current)
      draw()
      return (true, current.meeting)
    }
  }

  func settledStart(_ request: CallDetectionPolicy.AcceptedStart, recordingID: UUID?) {
    guard !readStopped else { return }
    runDecision {
      let current = preflightDrainAndContext(refreshLifetime: true)
      guard !readStopped else { return ((), current.meeting) }
      let matching = recordingID.flatMap { id in
        current.meeting == .recording(meetingID: id) ? id : nil
      }
      let commands = policy.settledStart(request, recordingID: matching, current)
      #if DEBUG
        logManualLink(request)
      #endif
      // #4249: the link outcome is known now; a menu Stop before the next tick must carry it.
      reportCallFacts(current)
      // The failed-switch card's own Start recording rides the menu route but is no menu-bar
      // start; the flow marks it, also across the call-sound explainer.
      if request.route == .menu, !request.fromCallPanel, let matching {
        // #4232: a menu-bar Start says what it records, for two seconds. Only for the recording
        // that still runs; the call is named only when the policy linked this start to one.
        ownGeneration += 1
        manualCard = ManualCard(
          recordingID: matching, call: policy.linkedCall(matching).map(CallAppIdentity.init),
          until: current.now.addingTimeInterval(Self.manualStartLength), generation: ownGeneration)
      }
      consumeLaterLinks()
      draw()
      run(commands)
      discovery.reconcilePollSchedule()
      return ((), current.meeting)
    }
  }

  private func currentAppsOff(from raw: String) -> Set<String> {
    if let cachedAppsOff, cachedAppsOff.raw == raw { return cachedAppsOff.value }
    let parsed = CallAppCatalog.appsOff(from: raw)
    cachedAppsOff = (raw, parsed)
    return parsed
  }

  private func currentNoTimestamps(from raw: String) -> [String: [TimeInterval]] {
    if let cachedNoTimestamps, cachedNoTimestamps.raw == raw { return cachedNoTimestamps.value }
    let parsed = CallDismissalWindow.decode(raw)
    cachedNoTimestamps = (raw, parsed)
    return parsed
  }

  private func currentNoCounts(from raw: String, now: Date) -> [String: Int] {
    CallDismissalWindow.counts(currentNoTimestamps(from: raw), now: now)
  }

  private func context(
    forPress: Bool = false, refreshLifetime: Bool = true
  ) -> CallDetectionPolicy.Context {
    if refreshLifetime { updateReadLifetime() }
    let now = deps.now()
    // All decision ingresses use one time for proof projection and policy freshness.
    // This updates no microphone timestamp or completed continuity observation.
    observe(at: now)
    let rawPhase = deps.meetingPhase()
    let meeting = Self.policyMeeting(from: rawPhase)
    lastObservedMeetingPhase = meeting
    let settings = deps.settings
    var switchAnswered = false
    if forPress, case .switchCall = policy.interaction { switchAnswered = true }
    let startBlocked: Bool
    if switchAnswered {
      if let active = activePress, let mic = pressMicOutcome, mic.token == active.token {
        let nonMicBlocked = deps.switchStartIsBlockedIgnoringMicrophone?() ?? false
        startBlocked = nonMicBlocked || mic.outcome != .value(.authorized)
      } else if deps.checkSwitchMicrophone != nil {
        startBlocked = true
      } else {
        startBlocked = deps.detectedStartIsBlocked()
      }
    } else {
      startBlocked = false
    }
    var recordingSince: Date?
    if case .recording(_, let startedAt) = rawPhase {
      // Wall-clock age, placed on `now`'s (uptime) clock.
      recordingSince = now.addingTimeInterval(-max(0, deps.wallNow().timeIntervalSince(startedAt)))
    }
    let transcript = deps.liveTranscript()
    return .init(
      now: now, meeting: meeting, dictationActive: deps.dictationActive(), mode: mode,
      appsOff: currentAppsOff(from: settings.meetingCallAppsOff),
      customBundleIDs: registeredCustomBundleIDs,
      setUp: settings.meetingOnboardingComplete,
      startBlocked: startBlocked,
      firstTipShown: settings.meetingCallFirstTipShown,
      noCounts: currentNoCounts(from: settings.meetingCallNoTimestamps, now: deps.wallNow()),
      callWordsAt: projectCallWords(meeting, now, transcript: transcript),
      recordingSince: recordingSince,
      anyWordsAt: callWords?.anyWordsAt,
      wordsHealthy: wordsHealthy(meeting, transcript: transcript))
  }

  /// #4249 silence backstop health (Wispr Flow `isPipelineHealthy`, a CURRENT state): live words
  /// run on EVERY captured track. One dead track (the call sound's live words stopped while the
  /// far side talks) must not let a quiet microphone read as silence. `droppedAudio` is a latch
  /// (once any audio was ever dropped) and says nothing about now, so it is not used: in Live UAT
  /// 2026-11-02 both tracks latched it early and the question could never come.
  private func wordsHealthy(
    _ meeting: CallDetectionPolicy.Meeting, transcript: MeetingLiveWords.Transcript?
  ) -> Bool {
    guard case .recording(let meetingID) = meeting, let transcript,
      transcript.meetingID == meetingID
    else { return false }
    var hasCaptured = false
    for track in transcript.tracks.values where track.status != .off(.notCaptured) {
      hasCaptured = true
      if track.status != .running { return false }
    }
    return hasCaptured
  }

  /// #4249: when the call track's live words last advanced for the current recording, or nil
  /// when that track's live words do not run. Advancing means the furthest word end moved
  /// forward (a new or extended line); a text-only correction does not count. The first sighting
  /// of a recording only sets the baseline.
  private func projectCallWords(
    _ meeting: CallDetectionPolicy.Meeting, _ now: Date, transcript: MeetingLiveWords.Transcript?
  ) -> Date? {
    guard case .recording(let meetingID) = meeting else {
      callWords = nil
      return nil
    }
    if callWords?.meetingID != meetingID { callWords = CallWords(meetingID: meetingID) }
    guard let transcript, transcript.meetingID == meetingID else { return nil }
    let callRunning = transcript.tracks[.callSound]?.status == .running
    var furthestAny: Int?
    var furthestCall: Int?
    // Any track (silence backstop): new or extended CONFIRMED words (Wispr Flow counts finals);
    // never a text-only edit, and never a provisional line, which in Live UAT kept extending a
    // lone "." through ten minutes of silence.
    for line in transcript.lines where line.kind == .confirmed {
      if let prev = furthestAny {
        if line.endMs > prev { furthestAny = line.endMs }
      } else {
        furthestAny = line.endMs
      }
      if callRunning, line.track == .callSound {
        if let prev = furthestCall {
          if line.endMs > prev { furthestCall = line.endMs }
        } else {
          furthestCall = line.endMs
        }
      }
    }
    if var words = callWords {
      if !words.anyBaselineSet {
        words.anyBaselineSet = true
        words.anyMaxEndMs = furthestAny
        if furthestAny != nil { words.anyWordsAt = now }
      } else if let furthestAny, furthestAny > (words.anyMaxEndMs ?? Int.min) {
        words.anyMaxEndMs = furthestAny
        words.anyWordsAt = now
      }
      if callRunning {
        if !words.baselineSet {
          words.baselineSet = true
          words.maxEndMs = furthestCall
        } else if let furthestCall, furthestCall > (words.maxEndMs ?? Int.min) {
          // Includes an empty snapshot's first words.
          words.maxEndMs = furthestCall
          words.advancedAt = now
        }
      }
      callWords = words
    }
    guard callRunning else { return nil }
    return callWords?.advancedAt
  }

  private func step() {
    guard !readStopped else { return }
    if isInDecisionPass {
      pendingDecisionStep = true
      return
    }
    runDecision { ((), executeStep(refreshLifetime: true)) }
  }

  private func executeStep(refreshLifetime: Bool) -> CallDetectionPolicy.Meeting {
    if refreshLifetime { updateReadLifetime() }
    pendingDecisionStep = false
    guard !readStopped else { return lastObservedMeetingPhase }
    let current = context(refreshLifetime: false)
    let commands = policy.step(current)
    if current.meeting == .idle { pendingIdleCleanup = false }
    #if DEBUG
      logDecision(current, commands)
    #endif
    reportCallFacts(current)
    consumeLaterLinks()
    draw()
    run(commands)
    discovery.pruneTrackedCalls()
    discovery.reconcilePollSchedule()
    return current.meeting
  }

  private func deliver(_ event: CallDetectionPolicy.Event) {
    guard !readStopped else { return }
    runDecision {
      var press = false
      if case .pressed = event { press = true }
      let current = preflightDrainAndContext(forPress: press, refreshLifetime: true)
      let commands = policy.handle(event, current)
      if current.meeting == .idle { pendingIdleCleanup = false }
      #if DEBUG
        logDecision(current, commands)
      #endif
      reportCallFacts(current)
      consumeLaterLinks()
      draw()
      run(commands)
      discovery.reconcilePollSchedule()
      return ((), current.meeting)
    }
  }

  #if DEBUG
    /// #4249: content-free decision lines (states and counts only) so a call whose end never
    /// started the countdown can be diagnosed from `app.log`. Written on a change, plus every
    /// command.
    private func logDecision(
      _ current: CallDetectionPolicy.Context, _ commands: [CallDetectionPolicy.Command]
    ) {
      let key = policy.diagnosticKey(current)
      var lines: [String] = []
      if key != lastDecisionKey {
        lastDecisionKey = key
        lines.append("state \(policy.diagnosticLine(current))")
      }
      for command in commands {
        switch command {
        case .start(_, let family): lines.append("command start app=\(family.rawValue)")
        case .startByUser(_, let family):
          lines.append("command start_by_user app=\(family.rawValue)")
        case .stop: lines.append("command stop")
        default: break
        }
      }
      guard !lines.isEmpty else { return }
      onDecisionLogForTesting?(lines)
      Task {
        for line in lines {
          await AppLogger.shared.log(line, level: .info, category: "CallDetection")
        }
      }
    }
  #endif

  /// #4249: hands the recording's call facts to the meeting when they change, before any stop
  /// can freeze its `meeting.ended` row.
  private func reportCallFacts(_ current: CallDetectionPolicy.Context) {
    guard case .recording(let meetingID) = current.meeting else { return }
    let facts = policy.callFacts(for: meetingID)
    if let reportedFacts, reportedFacts.meetingID == meetingID, reportedFacts.facts == facts {
      return
    }
    reportedFacts = (meetingID, facts)
    deps.noteCallFacts(meetingID, facts)
  }

  #if DEBUG
    /// #4249: one content-free line per hand start (menu bar or History) naming the check that
    /// linked it to a call or refused to. An unlinked recording is never stopped by its call ending.
    private func logManualLink(_ request: CallDetectionPolicy.AcceptedStart) {
      guard request.route == .menu || request.route == .history,
        let link = policy.manualLink, link.generation == request.generation
      else { return }
      let line = "manual_link route=\(request.route.rawValue) outcome=\(link.reason.rawValue)"
      Task { await AppLogger.shared.log(line, level: .info, category: "CallDetection") }
    }
  #endif

  /// #4342: a hand-started recording the policy linked to a call after its start. The start card
  /// names that call once and the link is logged once; a recording that already stopped gets
  /// neither.
  private func consumeLaterLinks() {
    for link in policy.drainLaterLinks() {
      guard case .recording(link.recordingID, _) = deps.meetingPhase() else { continue }
      ownGeneration += 1
      manualCard = ManualCard(
        recordingID: link.recordingID,
        call: policy.linkedCall(link.recordingID).map(CallAppIdentity.init),
        until: deps.now().addingTimeInterval(Self.manualStartLength), generation: ownGeneration)
      #if DEBUG
        let reason = CallDetectionPolicy.ManualLinkReason.linkedLater.rawValue
        let line = "manual_link route=\(link.route.rawValue) outcome=\(reason)"
        Task { await AppLogger.shared.log(line, level: .info, category: "CallDetection") }
      #endif
    }
  }

  private func run(_ commands: [CallDetectionPolicy.Command]) {
    for command in commands {
      switch command {
      case .start(let operation, let family):
        let grant = confirmedSwitchGrants.removeValue(forKey: operation)
        Task {
          let outcome: MeetingStartFlow.Outcome
          if let grant, let requestConfirmedStart = self.deps.requestConfirmedStart {
            outcome = await requestConfirmedStart(family, grant)
          } else {
            outcome = await self.deps.requestStart(family)
          }
          self.deliver(.startFinished(operation: operation, Self.result(outcome)))
        }
      case .startByUser(let operation, let family):
        Task {
          // The user's own Start: the manual route handles its explainer and prompts itself.
          let outcome = await self.deps.startByUser(family)
          self.deliver(.startFinished(operation: operation, Self.result(outcome)))
        }
      case .stop(let operation, let meetingID, let reason):
        let target = refreshRequest(policy.refreshTarget(operation: operation))
        let expectedTarget =
          reason == .callSwitch ? policy.refreshTarget(operation: operation) : nil
        if reason == .callSwitch, let active = activePress, let mic = pressMicOutcome,
          mic.token == active.token, case .value(.authorized) = mic.outcome
        {
          confirmedSwitchGrants[operation] = mic.outcome
        }
        // #4232: frozen before the stop can suspend, so the notes card follows this recording's
        // attempt and never one that replaced it meanwhile.
        if let attempt = deps.pendingAttemptID(meetingID) { frozenAttempts[meetingID] = attempt }
        Task {
          let shouldStop = self.runDecision {
            let current = self.preflightDrainAndContext(refreshLifetime: true)
            let switchValid: Bool
            if reason == .callSwitch {
              let targetCurrent =
                expectedTarget != nil
                && self.policy.refreshTarget(operation: operation) == expectedTarget
              switchValid = targetCurrent && self.deps.settings.meetingOnboardingComplete
            } else {
              switchValid = true
            }
            if switchValid, case .recording(meetingID, _) = self.deps.meetingPhase() {
              // The facts first: a Keep in the same step must reach the row this stop freezes.
              self.reportCallFacts(current)
              return (true, current.meeting)
            }
            return (false, current.meeting)
          }
          if !shouldStop {
            self.confirmedSwitchGrants.removeValue(forKey: operation)
          }
          // Only the recording the policy meant: one started since (from the menu) is never
          // stopped by a late command.
          if shouldStop {
            await self.deps.stopMeeting(reason)
          }
          // Fresh readings first: a switch checks the new call against them.
          await self.refreshNow(target)
          self.deliver(.stopFinished(operation: operation))
          self.confirmedSwitchGrants.removeValue(forKey: operation)
          self.frozenAttempts[meetingID] = nil
        }
      case .emit(let family, let answer):
        deps.emit(.init(family: family, answer: answer, mode: mode.rawValue))
      case .countNo(let switchID):
        let updated = CallDismissalWindow.record(
          switchID: switchID,
          in: currentNoTimestamps(from: deps.settings.meetingCallNoTimestamps),
          now: deps.wallNow())
        let encoded = CallDismissalWindow.encode(updated)
        cachedNoTimestamps = (encoded, updated)
        deps.settings.meetingCallNoTimestamps = encoded
      case .disableApp(let switchID):
        var off = currentAppsOff(from: deps.settings.meetingCallAppsOff)
        off.insert(switchID)
        let encodedOff = CallAppCatalog.encodeAppsOff(off)
        cachedAppsOff = (encodedOff, off)
        deps.settings.meetingCallAppsOff = encodedOff
        var history = currentNoTimestamps(from: deps.settings.meetingCallNoTimestamps)
        if history.removeValue(forKey: switchID) != nil {
          let encodedHistory = CallDismissalWindow.encode(history)
          cachedNoTimestamps = (encodedHistory, history)
          deps.settings.meetingCallNoTimestamps = encodedHistory
        }
      case .markFirstTipShown:
        deps.settings.meetingCallFirstTipShown = true
      case .openMeetingPage:
        deps.showMeetingPage()
      case .openMeetingModels:
        deps.showMeetingModels()
      case .followNotes(let meetingID, _):
        // No frozen attempt: nothing is known to follow, so no card (plan §3.5).
        guard let attempt = frozenAttempts.removeValue(forKey: meetingID) else { continue }
        ownGeneration += 1
        follow = NotesFollow(meetingID: meetingID, attemptID: attempt, generation: ownGeneration)
        draw()
      }
    }
  }

  static func result(_ outcome: MeetingStartFlow.Outcome) -> CallDetectionPolicy.StartResult {
    switch outcome {
    case .started(.recording(let id)): .recording(meetingID: id)
    case .started(.refused), .started(.failed): .couldNotStart
    case .started(.superseded): .superseded
    case .needsAttention: .needsAttention
    case .noTranscriptionEngine: .noTranscriptionEngine
    case .started(.notIdle), .waitingForExplainer, .joinedMicrophonePrompt, .cancelled, .notIdle,
      .setupRequired:
      .notStarted
    }
  }

  /// Asked by the meeting start after each of its waits (review r4 F1, r12 F1).
  func detectedStartStillWanted() async -> Bool {
    let check:
      (wanted: Bool, target: CallDetectionPolicy.RefreshTarget?, request: RefreshRequest?) =
        runDecision {
          let current = preflightDrainAndContext(refreshLifetime: true)
          guard policy.isStartWanted(current) else { return ((false, nil, nil), current.meeting) }
          guard let target = policy.automaticGuestStartRefreshTarget() else {
            return ((true, nil, nil), current.meeting)
          }
          return ((true, target, refreshRequest(target)), current.meeting)
        }
    guard check.wanted else { return false }
    guard let target = check.target else { return true }
    await refreshNow(check.request)
    return runDecision {
      let current = preflightDrainAndContext(refreshLifetime: true)
      return (policy.isCurrent(target) && policy.isStartWanted(current), current.meeting)
    }
  }

  // MARK: - Panel

  /// Draws the one card the panel shows. Priority: the policy's card, then the menu-bar start
  /// card, then the notes follow-up (#4232). Every card's clock runs whether or not it is drawn,
  /// and a card that expired while covered never comes back.
  private func draw() {
    guard !readStopped else {
      panel.hide()
      return
    }
    let now = deps.now()
    let followed = followContent(now)
    if let card = manualCard {
      // It says a recording is running: gone the moment that recording is not.
      let running: Bool
      if case .recording(card.recordingID, _) = deps.meetingPhase() {
        running = true
      } else {
        running = false
      }
      if now >= card.until || !running { manualCard = nil }
    }
    if let content = content(policy.interaction) {
      if policy.token == hiddenToken {
        hidePanel()
        return
      }
      show(content, key: .policy(policy.token)) {
        self.actions(token: self.policy.token, for: content)
      }
    } else if let card = manualCard {
      let identity =
        card.call ?? .microphone(withCallSound: deps.callSoundCaptured(card.recordingID))
      show(.manualStart(identity), key: .own(card.generation)) { CallPromptActions() }
    } else if let followed {
      show(followed.content, key: .own(followed.generation)) {
        self.followActions(generation: followed.generation)
      }
    } else {
      hidePanel()
    }
  }

  private func show(
    _ content: CallPromptContent, key: DrawKey, actions: () -> CallPromptActions
  ) {
    if key != drawnKey || panel.content != content || !panel.isShowing {
      panel.show(content, actions: actions())
    }
    drawnKey = key
    if case .own = key, case .notesWriting = content, follow?.writingShownAt == nil {
      follow?.writingShownAt = deps.now()
    }
  }

  private func hidePanel() {
    if panel.isShowing || panel.content != nil { panel.hide() }
    drawnKey = nil
  }

  /// The notes follow-up's card now, with its generation; retires the follow-up when its
  /// recording ended, was replaced, or its card expired. Its deadlines are stored once.
  private func followContent(_ now: Date) -> (content: CallPromptContent, generation: Int)? {
    guard var current = follow else { return nil }
    if case .recording(let id, _) = deps.meetingPhase(), id != current.meetingID {
      follow = nil
      return nil
    }
    switch deps.notesFollowUp(current.meetingID, current.attemptID) {
    case .ended:
      follow = nil
      return nil
    case .ready:
      if current.readySince == nil {
        ownGeneration += 1
        current.generation = ownGeneration
      }
      let since = current.readySince ?? now
      current.readySince = since
      guard now < since.addingTimeInterval(Self.notesReadyLength) else {
        follow = nil
        return nil
      }
      follow = current
      return (.notesReady(meetingID: current.meetingID), current.generation)
    case .writing:
      if let shown = current.writingShownAt,
        now >= shown.addingTimeInterval(Self.notesWritingCap)
      {
        current.writingHidden = true
      }
      follow = current
      return current.writingHidden ? nil : (.notesWriting, current.generation)
    }
  }

  private func followActions(generation: Int) -> CallPromptActions {
    func current() -> NotesFollow? {
      guard let follow, follow.generation == generation else { return nil }
      return follow
    }
    return CallPromptActions(
      open: { [weak self] in
        guard let self, let followed = current() else { return }
        // Checked again now: the meeting may have been deleted or transcribed again since the
        // card was drawn.
        guard self.followContent(self.deps.now())?.generation == generation,
          self.deps.notesFollowUp(followed.meetingID, followed.attemptID) == .ready
        else {
          self.draw()
          return
        }
        self.follow = nil
        self.deps.showMeeting(followed.meetingID)
        self.draw()
        self.reconcileClock(meetingPhase: Self.policyMeeting(from: self.deps.meetingPhase()))
      },
      dismiss: { [weak self] in
        guard let self, let followed = current() else { return }
        // × on Writing only hides it; × on Ready ends the follow-up.
        if followed.readySince == nil {
          self.follow?.writingHidden = true
        } else {
          self.follow = nil
        }
        self.draw()
        self.reconcileClock(meetingPhase: Self.policyMeeting(from: self.deps.meetingPhase()))
      })
  }

  private func identity(episode: Int, family: CallAppFamily) -> CallAppIdentity {
    policy.call(episode: episode).map(CallAppIdentity.init) ?? .app(family, bundleID: nil)
  }

  /// Named by the switch the user can turn off: a browser meeting's is "Meetings in a
  /// browser", not the meeting service (review r15 F6).
  private func switchDisplayName(for rule: CallAppCatalog.Rule, family: CallAppFamily) -> String {
    switch rule {
    case .browser: String(localized: MeetingsCopy.browserMeetings)
    case .customApp(let bundleID): SkippedApps.name(of: bundleID)
    case .callApp, .callWindow: family.displayName
    }
  }

  private func content(_ interaction: CallDetectionPolicy.Interaction) -> CallPromptContent? {
    switch interaction {
    case .none:
      return nil
    case .ask(let e, let family, _):
      var disableAppName: String?
      if let rule = policy.call(episode: e)?.rule {
        let switchID = CallAppCatalog.switchID(for: rule)
        let recentCount = currentNoCounts(
          from: deps.settings.meetingCallNoTimestamps, now: deps.wallNow())[switchID, default: 0]
        if recentCount >= 2 {
          disableAppName = switchDisplayName(for: rule, family: family)
        }
      }
      return .ask(identity(episode: e, family: family), disableAppName: disableAppName)
    case .switchCall(let e, let family, _, _):
      return .switchMeeting(identity(episode: e, family: family))
    case .endConfirmation(let e, let family):
      return .endConfirmation(identity(episode: e, family: family))
    case .countdown(let e, let deadline):
      return .countdown(
        policy.call(episode: e).map(CallAppIdentity.init),
        secondsLeft: max(1, Int(ceil(deadline.timeIntervalSince(deps.now())))))
    case .switchNotConfirmed(let family, _):
      return .switchNotConfirmed(.app(family, bundleID: nil))
    case .note(.firstTip, _):
      return .firstTip
    case .note(.lastTip(let rule, let family), _):
      return .lastTip(appName: switchDisplayName(for: rule, family: family))
    case .note(.needsAttention, _):
      return .needsAttention
    case .note(.couldNotStart, _):
      return .couldNotStart
    case .note(.noTranscriptionEngine, _):
      return .noTranscriptionEngine
    case .stillInMeeting(_, let deadline):
      return .stillInMeeting(secondsLeft: max(1, Int(ceil(deadline.timeIntervalSince(deps.now())))))
    }
  }

  private func actions(token: Int, for content: CallPromptContent) -> CallPromptActions {
    func press(_ button: CallDetectionPolicy.Button) -> @MainActor () -> Void {
      { [weak self] in self?.pressed(button, token: token) }
    }
    var actions = CallPromptActions(
      yes: press(.yes), no: press(.no), stopRecording: press(.stopRecording),
      keepRecording: press(.keepRecording), endRecording: press(.endRecording),
      startNewRecording: press(.startNewRecording), openSettings: press(.openSettings),
      disableApp: press(.disableApp), dismiss: press(.close))
    if content.hasTimer {
      // #4232, #4249: × hides a timer card and changes nothing else; the recording still stops.
      actions.dismiss = { [weak self] in
        guard let self, self.policy.token == token else { return }
        self.hiddenToken = token
        self.draw()
      }
    }
    return actions
  }

  private func pressed(_ button: CallDetectionPolicy.Button, token: Int) {
    guard button == .yes else {
      step()
      deliver(.pressed(token: token, button))
      return
    }
    guard let target = policy.refreshTarget(token: token),
      activePress?.token != token, queuedPress?.token != token
    else { return }
    var readsCapacity = false
    if case .switchCall = policy.interaction { readsCapacity = true }
    let request = PendingPress(
      token: token, button: button, request: refreshRequest(target), readsCapacity: readsCapacity)
    // Claimed now, answered after the fresh read: a Yes in time is never lost to the timeout.
    policy.claim(token: token)
    if pressRefreshTask != nil {
      // One newer answer, not another task. Its claim survives the obsolete request's boundary.
      queuedPress = request
      return
    }
    beginPress(request)
  }

  private func abandonPressIfCurrent(token: Int) {
    guard policy.refreshTarget(token: token) != nil else { return }
    step()
    if policy.refreshTarget(token: token) != nil {
      deliver(.pressed(token: token, .close))
    }
  }

  private func beginPress(_ press: PendingPress) {
    activePress = press
    if pressMicOutcome?.token == press.token { pressMicOutcome = nil }
    pressRefreshTask = Task {
      defer {
        if self.pressMicOutcome?.token == press.token { self.pressMicOutcome = nil }
        self.finishPress(press.token)
      }
      // Fresh readings for a Yes: the call may have ended or moved since the last read (r4 F3).
      // A question replaced meanwhile has a new token, so this press then answers nothing.
      // #4893: disk space first, so the call readings are not aged by a slow disk read.
      if press.readsCapacity {
        if let checkSwitchMicrophone = self.deps.checkSwitchMicrophone {
          async let capacityRefresh: Void = self.deps.refreshStartCapacity()
          async let micCheck = checkSwitchMicrophone()
          let (_, micOutcome) = await (capacityRefresh, micCheck)
          guard !Task.isCancelled, micOutcome != .cancelled, self.activePress?.token == press.token
          else {
            if self.activePress?.token == press.token,
              Task.isCancelled || micOutcome == .cancelled
            {
              self.abandonPressIfCurrent(token: press.token)
            }
            return
          }
          self.pressMicOutcome = (press.token, micOutcome)
        } else {
          await self.deps.refreshStartCapacity()
          guard !Task.isCancelled, self.activePress?.token == press.token else {
            if self.activePress?.token == press.token, Task.isCancelled {
              self.abandonPressIfCurrent(token: press.token)
            }
            return
          }
        }
      }
      await self.refreshNow(press.request)
      guard !Task.isCancelled, self.activePress?.token == press.token else {
        if self.activePress?.token == press.token, Task.isCancelled {
          self.abandonPressIfCurrent(token: press.token)
        }
        return
      }
      // The rules see this moment's settings first: a question whose app was switched off
      // since it showed is withdrawn.
      self.step()
      // An obsolete answer must not clear the newer question's claimed token in Policy.handle.
      if self.policy.refreshTarget(token: press.token) != nil {
        self.deliver(.pressed(token: press.token, press.button))
      }
    }
  }

  private func finishPress(_ token: Int) {
    guard activePress?.token == token else { return }
    pressRefreshTask = nil
    activePress = nil
    let next = queuedPress
    queuedPress = nil
    if let next, !readStopped, policy.refreshTarget(token: next.token) != nil {
      beginPress(next)
    } else {
      discovery.resumeReads()
    }
  }

  // MARK: - Dev control (DEBUG)

  #if DEBUG
    typealias SimulatedHolder = CallSourceDiscovery.SimulatedHolder
    var simulation: [SimulatedHolder]? { discovery.simulation }

    func simulate(_ list: [SimulatedHolder]?) {
      policy.invalidateAcceptedStart()
      queuedPress = nil
      discovery.simulate(list)
      step()
    }

    /// What the panel shows, for the dev-control reply.
    var panelContent: CallPromptContent? { panel.isShowing ? panel.content : nil }

    /// The panel's buttons, pressed through dev control when a click cannot reach them.
    func press(_ button: String) -> Bool {
      guard panel.isShowing, let content = panel.content,
        let action = panel.actions.action(named: button, for: content)
      else { return false }
      action()
      return true
    }

    var isWatching: Bool { watching }

    /// A negative reader-selection assertion must wait for the actual async batch to settle.
    var evidenceReadPendingForTesting: Bool { discovery.evidenceReadPending }

    /// The policy's consumed frame, not an observer of the injected reader or its cache.
    var inputForTesting: CallDetectionPolicy.Reading? { policy.inputForTesting }
    var refreshPendingForTesting: Bool { discovery.refreshPending || pressRefreshTask != nil }
    func enablePollingForTesting() {
      updateReadLifetime()
      discovery.enablePollingForTesting()
    }
    func wakeForTesting() { handleWake() }

    /// Hands the coordinator a watcher reading (nil: the read failed), through the same path
    /// as the real watcher, evidence reads included. Tests only.
    func deliverWatcherReading(
      _ list: [CallMicrophoneWatcher.Holder]?, ambiguous: Bool = false
    ) {
      updateReadLifetime()
      discovery.deliverWatcherReading(list, ambiguous: ambiguous)
    }

    /// The once-a-second check, for tests that move the clock.
    func tickForTesting() {
      updateReadLifetime()
      discovery.tickForTesting()
      tick()
    }

    /// Exercise the same decision ingress without starting a real microphone watcher.
    func stepForTesting() { step() }
    var isClockRunningForTesting: Bool { timer != nil }
    func fireClockForTesting(stale: Bool = false) {
      timerFired(generation: stale ? timerGeneration - 1 : timerGeneration)
    }
    func logCommandOnCurrentStateForTesting(_ command: CallDetectionPolicy.Command) {
      logDecision(context(refreshLifetime: false), [command])
    }
  #endif
}
