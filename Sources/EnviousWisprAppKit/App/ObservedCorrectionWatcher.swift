import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

// MARK: - Observed correction watcher (#996 §3.1 steps 1–7)
//
// One watch per paste. The synchronous registry callback does two constant-
// time checks and books the paste; everything else (gates, Accessibility
// capture, alignment, filtering, judging) runs in a deferred task on the main
// actor. There is no app blocklist (founder 2026-09-19: no restrictions on
// where we watch; nothing leaves the Mac); the only destination refusal is the
// system's own secure-field subrole, which is a capability limit. Nothing here
// writes vocabulary: judged corrections are handed to
// `LearnedCorrectionCoordinator`, which saves at once and offers Undo
// (2026-09-21 plan §3.1 steps 8 and 10).
//
// Three guards, kept separate on purpose:
//   generation  the paste. A new paste supersedes everything before it.
//   cancelled   the toggle went off, or capture never began. A new dictation
//               finishes a live observation but does not cancel evidence
//               already read from the previous paste.
//               Every pending suspension re-checks it before any side effect;
//               an observer ending (`.ended`) does NOT set it, because a
//               settled snapshot already sent to the judge is still evidence
//               about that paste.
//   revision    the edit. Bumped on every reported text change; a judge answer
//               about an older revision is `stale_result`.
//
// Generation × event:
//
//   event                      | guard                          | effect
//   ---------------------------|--------------------------------|---------------------------------
//   pasteCompleted, toggle off | (sync)                         | learn_skipped{toggle_off} (deferred)
//   pasteCompleted, watch on   | (sync)                         | learn_skipped{watch_active} (deferred)
//   pasteCompleted             | (sync)                         | generation+1, paste booked, task
//   begin: gates fail          | current, not cancelled         | learn_skipped{reason}, watch cleared
//   begin: capture ended       | current, not cancelled         | observation_ended{reason, 0}
//   begin: captured            | current, not cancelled         | observer.start
//   observer .changed          | current, not cancelled, live   | revision+1, remembered
//   observer .settled          | current, not cancelled, live,  | reserve burst n+1 → align → filter →
//                              |   bursts < 2, new snapshot     |   reserve call and pair keys → judge
//   observer .ended            | current, live                  | observation_ended{reason, bursts};
//                              |                                |   pending judge answers stay valid
//   judge answer               | current, not cancelled,        | learn_judged, vocabulary saves
//                              |   revision unchanged           |
//   judge answer               | otherwise                      | stale_result counted, dropped
//   recordingStarted           | live, observing                | observer.finish: pending fix
//                              |                                |   flushed as .settled, then .ended
//                              |                                |   {next_dictation}; answers stay valid
//   recordingStarted           | live, not yet observing        | cancelled, observer.stop,
//                              |                                |   observation_ended{next_dictation}
//   toggle off (next tick)     | live                           | cancelled, observer.stop,
//                              |                                |   learn_skipped{toggle_off}; no
//                              |                                |   observation row (closed set)
//   new paste while judging    | generation+1                   | old answers stale
//
// Interrupter × boundary. Five things can interrupt a watch: a new paste (P,
// generation), a new dictation (D, `recordingStarted`), the toggle going off
// (T, `learnFromEditsChanged` or a re-read of the setting), the observer ending
// on its own (E) and a text change (R, revision). Six places resume work after
// a queue or a suspension; each one re-checks every interrupter that applies:
//
//   boundary                     | P       | D        | T                    | E      | R
//   -----------------------------|---------|----------|----------------------|--------|-------
//   B1 begin entry (queued task) | drop    | drop     | skipped{toggle_off}  | n/a    | n/a
//   B2 after `await` the capture | drop    | drop     | skipped{toggle_off}  | n/a    | n/a
//   B3 observer event entry      | drop    | drop     | cancel: stop, count  | n/a    | n/a
//   B4 judge task start          | stale   | ask      | cancel + stale       | ask    | stale
//   B5 after `await judge`       | stale   | apply    | cancel + stale       | apply  | stale
//   B6 learn loop                | re-checked before EACH save: the sink and every
//                                |   `learn` can re-enter synchronously (the presenter,
//                                |   a setting observer); only a newer paste, toggle-off
//                                |   or revision change drops the rest of the answer as
//                                |   one stale result. A pill that replaces the previous
//                                |   pill does not stop later saves.
//
// Ordered settles (#4930 phase 6). Reading the learning memory never touches the disk on
// the main actor, so a settled snapshot is handled in two steps. At ingress, synchronously,
// `handle` books everything the snapshot decides: the dedupe and judge budget, strong
// promotion evidence, which settles are strong (what they release is taken in order, when
// they run) and (for an end) the row's data. The rest (weak release, burst filtering, repeat saves, the judge reservation) runs
// later, in ingress order, after a fresh read of the memory admitted at that point, so a
// later settle's read follows every earlier settle's refusals. A normal end closes ingress
// only: a settle accepted before it still runs, and its refusals are admitted even when a
// newer paste has taken the watch. Every step after a suspension rechecks generation,
// revision and cancellation; an unverified memory never authorizes a repeat or a learn.
//
// T sets `cancelled` even after E: the observation row was emitted once and
// is not repeated, and a pending answer about text the user asked us to stop
// watching is never applied. D no longer cancels (#996 cursor-aware settling,
// Codex r30): a settled snapshot is evidence about THAT paste whatever is
// dictated next, so a live observation finishes through the observer (flushing
// a pending fix like a send) and pending answers stay valid; accepted pairs
// save immediately, even when the Undo pill cannot claim the overlay slot.

/// The watcher's four telemetry events (#996 §4, #3975): why a paste was not
/// watched, how a watched paste ended, what the judge answered, and a pair
/// the user blocked being refused (#3975). Counts,
/// durations and closed enums only, never text. `TelemetryService` conforms in
/// the wiring; tests pass a spy. The learned coordinator's five events live on
/// `LearnedCorrectionTelemetrySink`; `LearnFromEditsRuntimeTelemetrySink` is
/// the union the runtime composes.
@MainActor
protocol LearnFromEditsTelemetrySink: AnyObject {
  typealias T = TelemetryService.LearnFromEditsTelemetry
  /// `takeID` (#3105) is the paste's take, the join key to its own rows; nil
  /// when the paste carried none (the wire row omits the key).
  func learnSkipped(reason: T.SkipReason, takeID: String?)
  /// `regionDetail` (#3105): the observer's counts-only loss shape for a watch
  /// that lost the text; nil for every other end.
  func learnObservationEnded(
    reason: PastedRegionEndReason, settledBursts: Int, appClass: T.AppClass, durationMs: Int,
    unfinishedEdits: Int, takeID: String?, regionDetail: PastedRegionEndDetail?)
  /// `evidence` (#3101): how strongly the observer knew the edit was finished.
  /// `judgeRevision` (#5673): the dictionary model that was asked.
  func learnJudged(
    arm: T.Arm, outcome: T.JudgeOutcome, candidates: Int, accepted: Int, latencyMs: Int,
    takeID: String?, evidence: SettleEvidence, judgeRevision: String)
  /// Once per distinct blocked pair per watched paste (#3975); `takeID` is
  /// that paste's take, kept even when the refusal comes after it ended.
  func learnBlockedSeen(takeID: String?)
}

@MainActor
struct ObservedCorrectionWatcherDependencies {
  let isLearnFromEditsOn: () -> Bool
  /// nil = `model_unavailable`: the bundled model did not load in this run of the app.
  let selectJudge: () -> (any CorrectionJudging)?
  /// The applications that may hold keyboard input, front first, then the confirmed focus owner
  /// (#3423), each sampled ONCE per gate pass so pid and bundle id describe the same process.
  /// Given the paste's destination bundle id.
  let activeApplications: (String?) -> [ActiveApplication]
  let observer: any PastedRegionObserving
  /// The observer scheduler's clock, so the paste deadline shares its domain.
  let nowMs: () -> Int
  let userWords: () -> [CustomWord]
  let packTerms: () -> [CustomWord]
  /// Saves an accepted correction at once and offers Undo (2026-09-21 plan).
  let coordinator: LearnedCorrectionCoordinator
  /// #5556: the "Use what's on screen" switch, and what says whether a heard word exists.
  let isScreenAwarenessOn: () -> Bool
  var screenWords: @Sendable () -> ScreenNames.WordKnowledge? = { ScreenWordKnowledge.english() }
  /// Per-pair learning memory (#3975): judge refusals, repeats, blocks.
  let memory: LearnMemory
  /// Bound on ONE judge call, the load of the model at the first question included: a
  /// Core ML `prediction` can wedge and nothing above it would ever answer. Tests shorten it.
  var judgeDeadlineSeconds: Double = 6
  let telemetry: any LearnFromEditsTelemetrySink
  /// Defects of the judge reach Sentry once per process per kind (#3105).
  var failureReporter: LearnJudgeFailureReporter = .shared
}

@MainActor
final class ObservedCorrectionWatcher: PasteCompletionObserver {

  /// Plan §3.1 step 4: at most two settled bursts are judged per paste.
  static let maxJudgeCallsPerPaste = 2
  /// #5281: look-alike detection lookups one paste may make, misses included; later fixes go to
  /// the judge as before (founder 2026-12-08). With both save re-checks a settle makes at most six
  /// lookups; six worst-case lookups (12,000-entry memory on one word, 40-character words) took
  /// at most 1.03 ms in Release on the M5 Max, inside the 2 ms settle limit (founder decision 8).
  static let maxLookAlikeLookupsPerPaste = 2

  /// A correction the judge called one, or a repeat of a pair it refused
  /// (#3975), held back only because the evidence that the edit was finished
  /// was weak (#3101).
  private struct HeldCorrection {
    /// Matched against the text at release time, which supplies the spelling.
    let pairKey: String
    let expectedTarget: LearnTargetState
    /// `.repeat` holds are re-checked against the shape guard at release, `.accent` holds against
    /// `AccentName.isPair` (#5716).
    let via: TelemetryService.LearnFromEditsTelemetry.LearnVia
    /// #5281: set exactly for `.repeatLookAlike`; carried into every re-check.
    var lookAlike: LookAlikeEvidence? = nil
  }

  /// #5281: what lets a look-alike fix learn without the judge, carried by value from the settle
  /// that found it: the memory as published at the paste's booking (only fixes in it can witness)
  /// and the Forget epoch the settle was accepted with. The baseline holds the booking epoch.
  private struct LookAlikeEvidence {
    let baseline: LearnMemory.WitnessBaseline
    let settleEpoch: Int
  }

  /// The watch's state that its ordered work reads and writes. A reference, so a settle (or the
  /// ended row) that runs after a newer paste took the watch still sees the final state.
  @MainActor private final class WatchBooks {
    /// Distinct runs withheld as deletion-only half-typed fixes (#3105), per paste: keyed by
    /// pair so a run still present in the second settled snapshot is not counted twice.
    var unfinishedPairKeys: Set<String> = []
    /// #3101: corrections the judge accepted but weak evidence held back. The next strong
    /// settle saves each one whose pair is still in the text (other words may have been edited
    /// since), with no new judge call.
    var weakHeld: [HeldCorrection] = []
    /// #3975: pairs the judge refused on weak evidence. The next strong settle remembers each
    /// refusal whose pair is still in the text, as a refusal on a finished edit.
    /// Each key carries the Forget epoch of the settle whose judge answer refused it.
    var weakRefusedKeys: [String: Int] = [:]
    /// Cancelled (toggle off, capture never began). Kept with the watch's own
    /// books, so a newer paste that replaces the `Watch` cannot hide it from a settle still running.
    /// Cancelling drops the look-alike holds and their baselines (#5281).
    var cancelled = false {
      didSet { if cancelled { dropLookAlikeHolds() } }
    }

    /// #5281: once no settle or replay can release them, look-alike holds go with their baselines.
    func dropLookAlikeHolds() {
      weakHeld.removeAll { $0.lookAlike != nil }
    }
    /// #5157: pairs already released once after the observation ended; kept again, they drop.
    var releasedAfterEnd: Set<String> = []
    /// #5791: most recent observed region for this watch so screen-name learning can drop reverted pairs.
    var latestRegion: String?

    /// Takes the holds and refusals for a release and clears them. After the end, only holds not
    /// yet released after the end are taken, and they are marked released.
    func takeWeakRelease(afterEnd: Bool = false) -> WeakRelease {
      let held =
        afterEnd ? weakHeld.filter { releasedAfterEnd.insert($0.pairKey).inserted } : weakHeld
      let release = WeakRelease(held: held, refusedKeys: weakRefusedKeys)
      weakHeld = []
      weakRefusedKeys = [:]
      return release
    }
  }

  /// What a strong settle releases, taken from the books when it runs.
  private struct WeakRelease {
    let held: [HeldCorrection]
    let refusedKeys: [String: Int]
  }

  /// One accepted settled snapshot, booked at ingress and run in order (see the header).
  private struct Settle {
    let generation: UInt64
    let region: String
    let evidence: SettleEvidence
    let revision: UInt64
    let target: PastedRegionTarget?
    /// nil: the text was judged already, only the release remains, or this settle only changed
    /// screen-applied tokens (#5791). Otherwise whether the snapshot is inside the judge budget.
    let judgeable: Bool?
    /// Pre-aligned and revert-filtered at settle admission (#5791) so screen-only settles never
    /// consume judge bursts and weak-hold releases reuse the same filtered view.
    let alignment: EditAlignment.Result?
    let filteredRuns: [EditAlignment.Run]
    let screenEdits: [ScreenAppliedEdit]
    /// The watch's books; a strong settle releases from them when it runs.
    let books: WatchBooks
    /// #5281: the paste's look-alike baseline, copied at acceptance so ending the watch never
    /// revokes work already accepted. Nil: this paste takes no look-alike shortcut.
    var witnessBaseline: LearnMemory.WitnessBaseline?
    /// `LearnMemory.forgetEpoch` when the settle was accepted: a Forget admitted since means the
    /// settle's refusals must not be written (they would recreate what the user cleared).
    let forgetEpoch: Int
  }

  private struct Watch {
    let generation: UInt64
    let event: PasteCompletionEvent
    let pastedAtMs: Int
    /// #5157: `LearnMemory.forgetEpoch` when the paste was booked. A Forget admitted since stops
    /// the release after the end.
    let bookedForgetEpoch: Int
    /// #5281: the memory as published when the paste was booked. Nil when it was unverified
    /// (this paste takes no look-alike shortcut) and once observation ended (accepted settles
    /// and holds keep their own copies).
    var witnessBaseline: LearnMemory.WitnessBaseline?
    /// #5157: the last settle accepted with strong evidence, the region of the last event, and
    /// whether the observer's end reason permits replay
    /// (`PastedRegionEndReason.flushesPendingEdit`).
    var lastStrong: Settle?
    var latestRegion: String?
    var releasesAfterEnd = false
    var judge: (any CorrectionJudging)?
    var target: PastedRegionTarget?
    var appClass: TelemetryService.LearnFromEditsTelemetry.AppClass = .other
    var revision: UInt64 = 0
    var settledSnapshots: Set<String> = []
    var settledBursts = 0
    let books = WatchBooks()
    var judgeCalls = 0
    /// #5281: look-alike detection lookups spent in this paste (`maxLookAlikeLookupsPerPaste`).
    var lookAlikeLookups = 0
    /// Pairs already reserved for the judge, or handled as a repeat, in this
    /// paste; a later burst never re-sends them.
    var sentPairKeys: Set<String> = []
    /// #3975: blocked pairs already counted as `learn_blocked_seen` in this paste.
    var blockedSeenKeys: Set<String> = []
    /// #3101: strong evidence that arrived for text a weak settle is still
    /// being judged on; a judge answer for that region and revision that
    /// arrives later is treated as strong.
    var strongRegion: String?
    var strongRevision: UInt64 = 0
    /// The observer finished (naturally). Judge answers may still arrive.
    var ended = false
    /// Cut short before or during observation by toggle-off, or a watch that
    /// never reached capture. A new dictation is not cancellation.
    var cancelled = false
    var isLive: Bool { !ended && !cancelled }
  }

  private let deps: ObservedCorrectionWatcherDependencies
  /// Accepted settles and ended rows, run one at a time in ingress order.
  private let settles = SerialCommandDrain()
  private var watch: Watch?
  private var generation: UInt64 = 0
  /// Diagnostics: reserved judge calls not asked, or answers dropped, because
  /// a newer paste, toggle-off, or edit superseded them.
  private(set) var staleResults = 0
  /// Diagnostics: watches cut short because the toggle went off mid-watch.
  private(set) var toggledOffMidWatch = 0
  /// Diagnostics: decided corrections kept for the next strong settle or the end release (#5157).
  private(set) var keptForNextSettle = 0
  /// Diagnostics (#5281): held corrections a strong settle dropped (gone, or no current
  /// occurrence passes the shape check).
  private(set) var weakHoldsDropped = 0
  /// Diagnostics (#5281): accepted settles fully processed, and judge requests whose answer (or
  /// non-answer) was fully handled.
  private(set) var settlesFinished = 0
  private(set) var judgeAnswersFinished = 0
  /// `learn_skipped{model_unavailable}` is reported ONCE per launch. A failed load
  /// stays failed for the process, so a row per paste would add one contentless event to
  /// every dictation of that user; the first row already says it.
  private var reportedModelUnavailable = false

  init(dependencies: ObservedCorrectionWatcherDependencies) {
    self.deps = dependencies
  }

  var isWatching: Bool { watch?.isLive ?? false }

  // MARK: Step 1: the synchronous callback

  func pasteCompleted(_ event: PasteCompletionEvent) {
    guard deps.isLearnFromEditsOn() else {
      Task { @MainActor [deps] in deps.telemetry.learnSkipped(reason: .toggleOff, takeID: event.takeID) }
      return
    }
    var startedBooks: WatchBooks?
    if isWatching {
      Task { @MainActor [deps] in deps.telemetry.learnSkipped(reason: .watchActive, takeID: event.takeID) }
    } else {
      // Reserve the watch BEFORE scheduling: a second paste arriving before the
      // task runs sees `watch_active`, never a duplicate deferred start.
      generation &+= 1
      let gen = generation
      let newWatch = Watch(
        generation: gen, event: event, pastedAtMs: deps.nowMs(),
        bookedForgetEpoch: deps.memory.forgetEpoch, witnessBaseline: deps.memory.witnessBaseline())
      startedBooks = newWatch.books
      watch = newWatch
      Task { @MainActor [weak self] in
        await self?.begin(generation: gen)
      }
    }
    // #5791: save learnable screen names concurrently once proven without stopping edit watching.
    if event.screenNamesApplied {
      Task { @MainActor [weak self] in
        await self?.learnScreenNames(from: event, books: startedBooks)
      }
    }
  }

  /// #5556: saves one surviving name the screen fixed, once the paste is proven to be in the field.
  /// Edit watching runs alongside this (#5791), so nothing here emits `screen_spelling`.
  private func learnScreenNames(from event: PasteCompletionEvent, books: WatchBooks?) async {
    let isWanted: @MainActor () -> Bool = { [deps] in
      deps.isLearnFromEditsOn() && deps.isScreenAwarenessOn()
    }
    guard isWanted(), !event.screenPairs.isEmpty, await event.editCapture?.arrivalProven() == true
    else { return }
    let worthSaving = await ScreenNameLearning.worthSaving(event.screenPairs, words: deps.screenWords)
    guard !worthSaving.isEmpty else { return }
    let survivingPairs: @MainActor () -> [ScreenPair] = {
      guard let latest = books?.latestRegion else { return worthSaving }
      let allowed = ScreenEditRevertGuard.survivingScreenPairs(
        in: event.screenEdits, pastedText: event.pastedText, latestRegion: latest)
      let allowedKeys = Set(
        allowed.map { CorrectionPairKey.make(original: $0.heard, corrected: $0.shown) })
      return worthSaving.filter {
        allowedKeys.contains(CorrectionPairKey.make(original: $0.heard, corrected: $0.shown))
      }
    }
    _ = await deps.coordinator.learnScreenNames(survivingPairs, stillWanted: isWanted)
  }

  /// A new dictation started. A LIVE observation finishes through the
  /// observer, which flushes a fix typed before the recording the way a send
  /// does (Wispr Flow's second stop signal; Codex r30) and delivers
  /// `.ended(.nextDictationStarted)` through `handle`, so that burst's answer
  /// stays valid like any other observer end. A watch that never reached
  /// observation is cancelled outright (no capture, one row below); one that
  /// already ended keeps its row and its pending answers untouched.
  func recordingStarted() {
    guard let w = watch, !w.cancelled else { return }
    guard !w.ended else { return }
    if deps.observer.isObserving {
      deps.observer.finish(.nextDictationStarted)
      return
    }
    watch?.cancelled = true
    watch?.books.cancelled = true
    watch?.witnessBaseline = nil
    w.event.editCapture?.cancelEditWatchCapture()
    deps.observer.stop()
    emitEnded(reason: .nextDictationStarted, generation: w.generation)
  }

  /// The setting changed (wired from the settings observer). Off cancels the
  /// current watch and every pending answer; on changes nothing in flight.
  func learnFromEditsChanged(isOn: Bool) {
    guard !isOn, let w = watch else { return }
    cancelForToggleOff(generation: w.generation)
  }

  /// One accounting for the toggle going off wherever it is noticed (B3, B4,
  /// B5 or the setting observer): a LIVE watch is cut, capture stops and the
  /// paste is counted as learn_skipped{toggle_off} (the observation vocabulary
  /// has no reason for it, so it is counted rather than dropped from the
  /// funnel); a watch whose observation already ended is only voided, its
  /// pending answers drop as stale. Idempotent per watch.
  private func cancelForToggleOff(generation gen: UInt64) {
    guard let w = watch, w.generation == gen, !w.cancelled else { return }
    watch?.cancelled = true
    watch?.books.cancelled = true
    watch?.witnessBaseline = nil
    guard !w.ended else { return }
    // A pending capture stops reading for a watch that no longer exists.
    w.event.editCapture?.cancelEditWatchCapture()
    deps.observer.stop()
    toggledOffMidWatch += 1
    deps.telemetry.learnSkipped(reason: .toggleOff, takeID: w.event.takeID)
  }

  // MARK: Steps 2–3: the deferred gates and capture

  /// The one application a watch may observe (#3423): among `candidates` whose bundle id is
  /// `bundleID`, the confirmed keyboard-focus owner first, otherwise the first (front) one.
  static func selectDestination(_ candidates: [ActiveApplication], bundleID: String?)
    -> ActiveApplication?
  {
    let matching = candidates.filter { $0.bundleID == bundleID }
    return matching.first(where: \.isFocusOwner) ?? matching.first
  }

  private func begin(generation gen: UInt64) async {
    guard var w = watch, w.generation == gen, w.isLive else { return }
    guard deps.isLearnFromEditsOn() else {
      skip(.toggleOff, generation: gen)
      return
    }
    guard let judge = deps.selectJudge() else {
      skip(.modelUnavailable, generation: gen, report: !reportedModelUnavailable)
      reportedModelUnavailable = true
      return
    }
    // #3423: among the active applications with the destination's bundle, the confirmed focus
    // owner wins (a launcher panel whose app is also running in front is the same bundle); ONE
    // pid is selected and must still be the destination after the capture.
    guard
      let selectedApp = Self.selectDestination(
        deps.activeApplications(w.event.destinationBundleID), bundleID: w.event.destinationBundleID)
    else {
      skip(.destinationMismatch, generation: gen)
      return
    }
    w.judge = judge
    // #3106 PR A: the paste's own arrival session reads the field and owns the retries (its capture
    // grace runs from THIS request, however long the gates above took). The watcher only asks.
    guard let editCapture = w.event.editCapture else {
      watch = w
      watch?.ended = true
      // #5281: no observation will follow, so nothing will use the booking copy.
      watch?.witnessBaseline = nil
      emitEnded(reason: .captureUnsupported, generation: gen)
      return
    }
    let outcome = await editCapture.editWatchCapture(pastedAtMs: w.pastedAtMs)
    // B2: anything can have happened during the await: a new paste, a dictation,
    // the toggle. Re-read the watch; a stale answer never starts a watch on a later take.
    guard let live = watch, live.generation == gen, live.isLive else { return }
    guard deps.isLearnFromEditsOn() else {
      skip(.toggleOff, generation: gen)
      return
    }
    guard
      deps.activeApplications(w.event.destinationBundleID).contains(where: {
        $0.pid == selectedApp.pid
      })
    else {
      skip(.destinationMismatch, generation: gen)
      return
    }
    switch outcome {
    case .skipped(let reason):
      switch reason {
      case .secureField: skip(.secureField, generation: gen)
      case .noFocusedElement: skip(.noFocusedElement, generation: gen)
      case .destinationMismatch: skip(.destinationMismatch, generation: gen)
      }
    case .ended(let reason):
      watch = w
      watch?.ended = true
      // #5281: no observation will follow, so nothing will use the booking copy.
      watch?.witnessBaseline = nil
      emitEnded(reason: reason, generation: gen)
    case .captured(let target):
      // The field was read from the selected application, not another process of its bundle.
      guard target.pid == selectedApp.pid else {
        skip(.destinationMismatch, generation: gen)
        return
      }
      w.target = target
      // A recognised browser (Safari, or a Chromium family member, which is
      // also a manual-accessibility host) is counted as `browser` so the
      // funnel can be read per destination class; other Electron hosts are
      // `manual_accessibility`; everything else `native`.
      w.appClass = PasteLandingAppClass.classify(
        bundleIdentifier: w.event.destinationBundleID,
        isManualAccessibilityHost: target.isManualAccessibilityHost)
      watch = w
      deps.observer.start(target) { [weak self] event in
        self?.handle(event, generation: gen)
      }
    }
  }

  private func skip(
    _ reason: TelemetryService.LearnFromEditsTelemetry.SkipReason, generation gen: UInt64,
    report: Bool = true
  ) {
    guard let w = watch, w.generation == gen else { return }
    watch = nil
    if report { deps.telemetry.learnSkipped(reason: reason, takeID: w.event.takeID) }
  }

  // MARK: Step 4: observation events

  private func handle(_ event: PastedRegionEvent, generation gen: UInt64) {
    guard let w = watch, w.generation == gen, w.isLive else { return }
    // B3: toggle-off mid-watch is noticed at this tick.
    guard deps.isLearnFromEditsOn() else {
      cancelForToggleOff(generation: gen)
      return
    }
    switch event {
    case .changed(let region):
      watch?.revision &+= 1
      watch?.strongRegion = nil
      watch?.latestRegion = region
      watch?.books.latestRegion = region
    case .settled(let region, let evidence):
      watch?.latestRegion = region
      watch?.books.latestRegion = region
      let alignment = w.target.map { EditAlignment.align(pasted: $0.pastedText, edited: region) }
      let filteredRuns =
        alignment.map {
          ScreenEditRevertGuard.filterRuns($0.runs, screenEdits: w.event.screenEdits)
        } ?? []
      // #3101: strong evidence for text a weak settle already judged saves
      // what the weak evidence held back; no second judge call.
      // Strong evidence first releases what weak evidence held back (when it runs, in order,
      // for what is still in this text); for text already judged it is also remembered, so an
      // answer still on its way counts as strong.
      if evidence == .strong, w.settledSnapshots.contains(region) {
        watch?.strongRegion = region
        watch?.strongRevision = w.revision
        accept(
          Settle(
            generation: gen, region: region, evidence: evidence, revision: w.revision,
            target: w.target, judgeable: nil, alignment: alignment, filteredRuns: filteredRuns,
            screenEdits: w.event.screenEdits, books: w.books,
            witnessBaseline: w.witnessBaseline, forgetEpoch: deps.memory.forgetEpoch))
        return
      }
      guard !w.settledSnapshots.contains(region) else { return }
      watch?.settledSnapshots.insert(region)
      // #5791: when screen edits are present, a settle that changes ONLY screen-applied
      // tokens (or hits alignment bounds) must not consume the paste's two judge bursts.
      let screenOnly =
        !w.event.screenEdits.isEmpty
        && ((alignment?.limitExceeded ?? false) || filteredRuns.isEmpty)
      if screenOnly {
        let hasPendingRelease =
          evidence == .strong
          && (!w.books.weakHeld.isEmpty || !w.books.weakRefusedKeys.isEmpty || w.judgeCalls > 0)
        guard hasPendingRelease else { return }
        accept(
          Settle(
            generation: gen, region: region, evidence: evidence, revision: w.revision,
            target: w.target, judgeable: nil, alignment: alignment, filteredRuns: [],
            screenEdits: w.event.screenEdits, books: w.books,
            witnessBaseline: w.witnessBaseline, forgetEpoch: deps.memory.forgetEpoch))
        return
      }
      // #3975: snapshot admission is separate from the judge budget. The
      // first two distinct settled snapshots are judged as today; later ones
      // reach repeat handling only, so neither two bursts nor two judge calls
      // hide a repeat, and ordinary learning is unchanged.
      let judgeable = w.settledBursts < Self.maxJudgeCallsPerPaste
      if judgeable { watch?.settledBursts += 1 }
      accept(
        Settle(
          generation: gen, region: region, evidence: evidence, revision: w.revision,
          target: w.target, judgeable: judgeable, alignment: alignment, filteredRuns: filteredRuns,
          screenEdits: w.event.screenEdits, books: w.books,
          witnessBaseline: w.witnessBaseline, forgetEpoch: deps.memory.forgetEpoch))
    case .ended(let reason):
      watch?.ended = true
      // #5281: intake is closed; settles and holds already accepted keep their own copies.
      watch?.witnessBaseline = nil
      watch?.releasesAfterEnd = reason.flushesPendingEdit
      // Only an end the OBSERVER delivered carries its loss detail; a
      // capture-time end never started an observation (#3105). The row follows every settle
      // accepted before it, so its counts are final.
      emitEndedInOrder(
        reason: reason, watch: w, detail: Self.lossDetail(reason, from: deps.observer))
      enqueueEndRelease(generation: gen)
    }
  }

  /// Queues an accepted settle behind the earlier ones; they run after the end of the
  /// observation too.
  private func accept(_ settle: Settle) {
    if settle.evidence == .strong {
      // #5281: replay metadata only; the queued settle below carries the baseline.
      var replay = settle
      replay.witnessBaseline = nil
      watch?.lastStrong = replay
    }
    _ = settles.enqueue { [weak self] in await self?.process(settle) }
  }

  /// The ordered half of a settle: a fresh read of the memory admitted now, then the weak
  /// release and the burst. A second read follows a release that admitted refusals, so the
  /// burst sees them as repeats, as it did when they were recorded in place.
  private func process(_ settle: Settle) async {
    defer { settlesFinished += 1 }
    var fresh = false
    let books = settle.books
    // A strong settle reads first and looks at the books after: a learn still in flight can give
    // its correction back while this read is waiting.
    if settle.evidence == .strong, let target = settle.target,
      settle.judgeable != nil || !books.weakHeld.isEmpty || !books.weakRefusedKeys.isEmpty
    {
      _ = await deps.memory.admitRefresh().result()
      fresh = true
      if !deps.isLearnFromEditsOn() { cancelForToggleOff(generation: settle.generation) }
      // The holds and refusals are taken only when the release really runs against the text
      // this settle saw. If the user edited meanwhile, they stay booked (with their
      // reservations) for the next strong settle.
      let textMoved = watch?.generation == settle.generation && watch?.revision != settle.revision
      // A newer paste does not drop what this settle decided; the settle's own watch being
      // cancelled does, whoever holds the watch now.
      if deps.isLearnFromEditsOn(), !books.cancelled, !textMoved,
        !books.weakHeld.isEmpty || !books.weakRefusedKeys.isEmpty
      {
        let release = books.takeWeakRelease()
        if releaseWeakHeld(release, presentIn: settle, target: target) { fresh = false }
      }
    }
    guard let judgeable = settle.judgeable else { return }
    if !fresh { _ = await deps.memory.admitRefresh().result() }
    judgeBurst(
      region: settle.region, evidence: settle.evidence, judgeable: judgeable,
      generation: settle.generation, revision: settle.revision, forgetEpoch: settle.forgetEpoch,
      witnessBaseline: settle.witnessBaseline, alignment: settle.alignment,
      filteredRuns: settle.filteredRuns)
  }

  /// The ONE place a watcher refusal is admitted to the memory. `epoch` is the Forget epoch of
  /// the settle that decided it: a Forget admitted since comes first, so the refusal is dropped
  /// rather than recreating what the user cleared. A settle accepted after the Forget records.
  private func admitRefusal(_ pairKey: String, epoch: Int) {
    guard deps.memory.forgetEpoch == epoch else { return }
    _ = deps.memory.admitJudgeRefusal(pairKey)
  }

  /// The ended row, run in order with the settles before it. Its data is taken now, so a newer
  /// paste cannot drop it.
  private func emitEndedInOrder(
    reason: PastedRegionEndReason, watch w: Watch, detail: PastedRegionEndDetail?
  ) {
    let durationMs = max(0, deps.nowMs() - w.pastedAtMs)
    let telemetry = deps.telemetry
    let emit: @MainActor () -> Void = {
      telemetry.learnObservationEnded(
        reason: reason, settledBursts: w.settledBursts, appClass: w.appClass,
        durationMs: durationMs, unfinishedEdits: w.books.unfinishedPairKeys.count, takeID: w.event.takeID,
        regionDetail: detail)
    }
    // Nothing accepted before it is still running: the row goes out now, as it always did.
    guard settles.isBusy else { return emit() }
    _ = settles.enqueue { emit() }
  }

  private func emitEnded(
    reason: PastedRegionEndReason, generation gen: UInt64, detail: PastedRegionEndDetail? = nil
  ) {
    guard let w = watch, w.generation == gen else { return }
    deps.telemetry.learnObservationEnded(
      reason: reason, settledBursts: w.settledBursts, appClass: w.appClass,
      durationMs: max(0, deps.nowMs() - w.pastedAtMs), unfinishedEdits: w.books.unfinishedPairKeys.count,
      takeID: w.event.takeID, regionDetail: detail)
  }

  /// The observer's loss detail belongs only to the ends the observer itself
  /// decided from a read (a watcher-decided end such as a new dictation has none).
  static func lossDetail(
    _ reason: PastedRegionEndReason, from observer: any PastedRegionObserving
  ) -> PastedRegionEndDetail? {
    switch reason {
    case .regionRemoved, .anchorAmbiguous, .editDistanceExceeded: observer.lastEndDetail
    default: nil
    }
  }

  // MARK: Steps 5–7: align, filter, judge

  /// Synchronous up to the reservation: alignment, filtering, repeat saves
  /// and the reservation of the call count and pair keys all happen before
  /// any suspension, so two bursts cannot both submit the same pair.
  /// `judgeable` false (a third or later settled snapshot) handles repeats
  /// only (#3975).
  private func judgeBurst(
    region: String, evidence: SettleEvidence, judgeable: Bool, generation gen: UInt64,
    revision: UInt64, forgetEpoch: Int, witnessBaseline: LearnMemory.WitnessBaseline?,
    alignment precomputedAlignment: EditAlignment.Result?,
    filteredRuns precomputedRuns: [EditAlignment.Run]
  ) {
    // Not `isLive`: a settle accepted before the observer ended still runs (see the header).
    guard let w = watch, w.generation == gen, !w.cancelled, let judge = w.judge,
      let target = w.target
    else { return }
    let alignment =
      precomputedAlignment ?? EditAlignment.align(pasted: target.pastedText, edited: region)
    #if DEBUG
      // Local debug log only: a settled edit that teaches nothing says why (#3953).
      if alignment.limitExceeded {
        LearnedCorrectionCoordinator.debugLog("not judged: text too long to align")
      }
      for d in alignment.dropped {
        LearnedCorrectionCoordinator.debugLog(
          "not judged \"\(d.run.original)\" -> \"\(d.run.replacement)\" reason=\(d.reason.rawValue)")
      }
    #endif
    let activeRuns =
      precomputedAlignment != nil
      ? precomputedRuns
      : ScreenEditRevertGuard.filterRuns(alignment.runs, screenEdits: w.event.screenEdits)
    guard !alignment.limitExceeded, !activeRuns.isEmpty else { return }
    // The live words and the pairs the user blocked (#3975); no open-proposal
    // ledger any more (2026-09-21 plan §3.1 step 11).
    let inputs = CorrectionCandidateFilter.Inputs(
      userWords: deps.userWords(), packTerms: deps.packTerms(),
      blockedPairKeys: deps.memory.blockedKeys)
    var filtered = CorrectionCandidateFilter.filter(runs: activeRuns, inputs: inputs)
    #if DEBUG
      for f in filtered {
        if case .candidate = f.disposition { continue }
        LearnedCorrectionCoordinator.debugLog(
          "not judged \"\(f.run.coreOriginal)\" -> \"\(f.run.coreReplacement)\" reason=\(f.disposition)")
      }
    #endif
    filtered.removeAll { w.sentPairKeys.contains($0.pairKey) }
    for run in filtered where run.disposition == .ineligible(.blockedByUser) {
      countBlocked(run.pairKey, generation: gen)
    }
    if judgeable {
      for run in filtered where run.disposition == .ineligible(.unfinishedEdit) {
        w.books.unfinishedPairKeys.insert(run.pairKey)
      }
    }
    let eligible = filtered.filter {
      if case .candidate = $0.disposition { return true }
      return false
    }
    guard !eligible.isEmpty else { return }
    // #3975: a pair the judge refused on a finished edit, fixed the same way
    // again and shaped like a name, brand or term, is learned without a judge
    // call, before any judge reservation, and never spends the judge budget.
    // #5281: so is a fix of a different misheard word that looks like one refused or said no to
    // before this paste, to the same word (the exact pair keeps precedence).
    // #5716: and so is an English fix that only adds a name's letter marks, with no look-alike
    // lookup and no shape check: the judge reads text and cannot tell such a pair apart.
    var judged: [CorrectionCandidateFilter.Filtered] = []
    // #5281: one lookup per pair in this burst; the same fix made twice spends one check.
    var lookedUp: [String: LookAlikeEvidence?] = [:]
    // The paste's sentence starts, read once for every shape check in this burst.
    var starts: Set<Int>?
    func atSentenceStart(_ token: Int) -> Bool {
      if starts == nil { starts = RepeatShapeGuard.sentenceStarts(in: target.pastedText) }
      return starts?.contains(token) == true
    }
    for f in eligible {
      // A pair this burst already saved or reserved (the same fix made twice) spends nothing.
      if watch?.sentPairKeys.contains(f.pairKey) == true { continue }
      guard case .candidate(let expectedTarget) = f.disposition, deps.memory.isVerified else {
        judged.append(f)
        continue
      }
      let isRepeat = deps.memory.isRepeat(f.pairKey)
      let isAccent =
        w.event.isEnglish
        && AccentName.isPair(heard: f.run.coreOriginal, shown: f.run.coreReplacement)
      // A strong settle whose text moved is skipped below; it must not spend the allowance the
      // current settle needs (a weak hold is kept and rechecked at release, so it may).
      let staleStrong = evidence == .strong && watch?.revision != revision
      let allowanceLeft =
        (watch?.lookAlikeLookups ?? Self.maxLookAlikeLookupsPerPaste) < Self.maxLookAlikeLookupsPerPaste
      let lookAlikeBaseline =
        !isAccent && !isRepeat && !staleStrong && (allowanceLeft || lookedUp[f.pairKey] != nil)
        ? witnessBaseline : nil
      // The shape scan reads the paste from its start, so only a fix that can take a shortcut
      // pays for it, and a fix that fails it spends no look-alike check.
      let shaped =
        (isRepeat || lookAlikeBaseline != nil)
        && RepeatShapeGuard.passes(
          corrected: f.run.coreReplacement,
          atSentenceStart: { atSentenceStart(f.run.originalRange.lowerBound) })
      guard shaped || isAccent else {
        judged.append(f)
        continue
      }
      let via: TelemetryService.LearnFromEditsTelemetry.LearnVia
      var lookAlike: LookAlikeEvidence?
      if let earlier = lookedUp[f.pairKey] {
        lookAlike = earlier
      } else if let baseline = lookAlikeBaseline, let spent = watch?.lookAlikeLookups {
        watch?.lookAlikeLookups = spent + 1
        let evidence = LookAlikeEvidence(baseline: baseline, settleEpoch: forgetEpoch)
        if hasWitness(evidence, original: f.run.coreOriginal, corrected: f.run.coreReplacement) {
          lookAlike = evidence
        }
        lookedUp[f.pairKey] = .some(lookAlike)
      }
      if isRepeat && shaped {
        via = .repeat
      } else if isAccent {
        via = .accent
      } else if lookAlike != nil {
        via = .repeatLookAlike
      } else {
        judged.append(f)
        continue
      }
      // The text may have changed since this settle was accepted: its holds and reservations
      // stand (as they did when they were made in place); a save asks `stillWanted` itself.
      guard stillWatching(generation: gen) else { return }
      // A save for stale text would drop; reserving the pair first would hide it from the
      // settle that is current. A weak hold is kept (it is rechecked at release).
      if evidence == .strong, watch?.revision != revision { continue }
      guard watch?.sentPairKeys.contains(f.pairKey) == false else { continue }
      watch?.sentPairKeys.insert(f.pairKey)
      switch evidence {
      case .strong:
        save(
          original: f.run.coreOriginal, corrected: f.run.coreReplacement,
          expectedTarget: expectedTarget, via: via, lookAlike: lookAlike, generation: gen,
          revision: revision)
      case .weak:
        w.books.weakHeld.append(
          HeldCorrection(
            pairKey: f.pairKey, expectedTarget: expectedTarget, via: via, lookAlike: lookAlike))
      }
    }
    // A pair one of its occurrences saved or held above is not also sent to the judge.
    judged.removeAll { watch?.sentPairKeys.contains($0.pairKey) == true }
    guard judgeable, !judged.isEmpty else { return }
    // Each pair carries its own question (#5673): its place in the PASTED text, because the
    // judge was trained on the sentence as it was dictated; the edit reaches it only as the new
    // word. A pair is asked once (a second edit of the same pair is the same correction), and
    // an edit whose place is not found is not asked.
    var places: [String: Range<String.Index>] = [:]
    var waiting = judged.filter { f in
      guard places[f.pairKey] == nil,
        let place = EditAlignment.coreSpan(of: f.run, in: target.pastedText)
      else { return false }
      places[f.pairKey] = place
      return true
    }
    // The first four pairs go in one call and the next four in a second. Pairs beyond the
    // per-paste call budget are left unreserved.
    while !waiting.isEmpty {
      guard let live = watch, live.generation == gen, !live.cancelled,
        live.judgeCalls < Self.maxJudgeCallsPerPaste, live.revision == revision
      else { return }
      let prepared = CorrectionCandidateFilter.prepare(waiting)
      waiting = prepared.overflow
      let questions = prepared.candidates.compactMap { candidate in
        prepared.byID[candidate.id].flatMap { places[$0.pairKey] }.map { place in
          LearnedWordCheckQuestion(
            id: candidate.id, sentence: target.pastedText, range: place,
            contextRange: LearnedWordCandidates.contextRange(
              in: target.pastedText, around: place),
            word: candidate.replacement)
        }
      }
      let request: CorrectionJudgeRequest
      do {
        request = try CorrectionJudgeRequest(candidates: prepared.candidates, questions: questions)
      } catch {
        // A request the watcher built and the judge contract refused is our
        // defect, not the user's edit: report its closed cause, no text.
        deps.failureReporter.report(
          .requestBuildFailed,
          cause: (error as? CorrectionJudgeRequestError)?.causeCode ?? "other")
        continue
      }
      // Reservation, atomically with the checks above (no suspension so far).
      watch?.judgeCalls += 1
      for key in prepared.byID.values.map(\.pairKey) { watch?.sentPairKeys.insert(key) }
      Task { @MainActor [weak self] in
        await self?.ask(
          judge, request: request, prepared: prepared, region: region,
          evidence: evidence, generation: gen, revision: revision, forgetEpoch: forgetEpoch)
      }
    }
  }

  private func ask(
    _ judge: any CorrectionJudging, request: CorrectionJudgeRequest,
    prepared: CorrectionCandidateFilter.Prepared, region: String, evidence: SettleEvidence,
    generation gen: UInt64, revision: UInt64, forgetEpoch: Int
  ) async {
    defer { judgeAnswersFinished += 1 }
    // B4: the queued call may run after the watch moved on. A reserved call
    // that is no longer about the current text is not asked at all.
    guard stillWanted(generation: gen, revision: revision) else {
      giveBack(prepared, generation: gen, refundCall: true)
      return
    }
    let started = deps.nowMs()
    let outcome =
      await withDeadline(seconds: deps.judgeDeadlineSeconds) { await judge.judge(request) }
      ?? .bypass(.deadline)
    let latency = max(0, deps.nowMs() - started)
    // B5: the paste, the watch, the toggle or the text may have moved on while
    // the judge thought; a superseded, cancelled or revised watch drops the answer.
    guard stillWanted(generation: gen, revision: revision) else {
      giveBack(prepared, generation: gen, refundCall: false)
      return
    }
    // #3101: strong evidence for this same text may have arrived while the
    // judge thought (a send inside the judge's ~40 ms).
    let evidence: SettleEvidence =
      (evidence == .weak && watch?.strongRegion == region && watch?.strongRevision == revision)
      ? .strong : evidence
    let accepted: Int
    switch outcome {
    case .verdict(let decisions):
      accepted = decisions.filter { Self.accepts($0, evidence: evidence) }.count
    case .bypass: accepted = 0
    }
    deps.telemetry.learnJudged(
      arm: .classifier, outcome: .init(outcome), candidates: prepared.candidates.count,
      accepted: accepted, latencyMs: latency, takeID: watch?.event.takeID, evidence: evidence,
      judgeRevision: DictionaryJudge.revision)
    guard case .verdict(let decisions) = outcome else { return }
    // #3975: a refusal on a FINISHED edit (effective strong evidence, after
    // the weak-to-strong promotion above) is remembered so the same fix in a
    // later dictation can be learned without asking again. Bypasses, weak
    // answers and accepted pairs record nothing.
    // A refusal on weak evidence waits for the next strong settle
    // (`releaseWeakHeld`), which remembers it only if the pair is still there.
    for decision in decisions where !decision.isCorrection {
      guard let f = prepared.byID[decision.id], case .candidate = f.disposition else { continue }
      switch evidence {
      case .strong: admitRefusal(f.pairKey, epoch: forgetEpoch)
      case .weak: watch?.books.weakRefusedKeys[f.pairKey] = forgetEpoch
      }
    }
    #if DEBUG
      // Local debug log only (plan §11 UAT tokens): what the judge was asked and
      // what it answered, pair by pair, so a Live UAT can read a refusal from
      // app.log the way it reads a save. Release logs no user text.
      for decision in decisions {
        let pair =
          prepared.byID[decision.id].map { "\"\($0.run.coreOriginal)\" -> \"\($0.run.coreReplacement)\"" }
          ?? "id \(decision.id)"
        LearnedCorrectionCoordinator.debugLog(
          "judged \(pair) verdict=\(decision.isCorrection ? "correction" : "notCorrection") "
            + "p=\(String(format: "%.4f", decision.probability)) evidence=\(evidence.rawValue) "
            + "accepted=\(Self.accepts(decision, evidence: evidence))")
      }
    #endif
    if evidence == .weak {
      let held = decisions.compactMap { decision -> HeldCorrection? in
        guard decision.isCorrection, !Self.accepts(decision, evidence: .weak),
          let f = prepared.byID[decision.id], case .candidate(let target) = f.disposition
        else { return nil }
        return HeldCorrection(pairKey: f.pairKey, expectedTarget: target, via: .judge)
      }
      if !held.isEmpty { watch?.books.weakHeld += held }
    }
    var toSave = decisions.filter { Self.accepts($0, evidence: evidence) }[...]
    while let decision = toSave.popFirst() {
      guard let f = prepared.byID[decision.id], case .candidate(let expectedTarget) = f.disposition
      else {
        continue
      }
      // B6: the emission above and each save below run injected callbacks
      // synchronously (the presenter, the words coordinator); any of them may
      // have cancelled or superseded the watch, and a stale watch saves no
      // more. A save that merely replaced the previous pill is not a reason
      // to stop: the settled evidence for the next pair is still valid.
      guard stillWanted(generation: gen, revision: revision) else {
        // Not saved, and not decided: this pair and the rest wait for the next strong settle.
        for rest in [decision] + toSave {
          if let g = prepared.byID[rest.id], case .candidate(let target) = g.disposition {
            keepForNextSettle(
              HeldCorrection(pairKey: g.pairKey, expectedTarget: target, via: .judge),
              generation: gen)
          }
        }
        return
      }
      save(
        original: f.run.coreOriginal, corrected: f.run.coreReplacement,
        expectedTarget: expectedTarget, via: .judge, generation: gen, revision: revision)
    }
  }

  // MARK: Reservations are consumed only by a terminal outcome
  //
  // A pair reserved for a settle (and a weak hold) ends only by a terminal outcome: learned,
  // already covered, a failed or refused save the person was told about, blocked, refused by the
  // judge, a judge bypass (bounded by the judge budget), the pair gone from the text, or the
  // watch cancelled. Anything else (the text or revision moved, an unverified read, a Quit that
  // released the wait) gives the reservation or the hold back, so the next settle can process
  // the pair.
  //
  // After the end no settle follows (#5157). A correction kept just before or after `.ended` is
  // released once by replaying the watch's own last strong settle (`releaseKeptAfterEnd`), only
  // while that settle's revision and region are still the final text, the end reason permits
  // replay and no Forget was admitted since the paste. The replay asks no judge; each refusal
  // keeps the Forget epoch it was decided with. A judge request given back around the end is not
  // judged again, as a release-only settle on the same text would not judge it.

  /// A decided-but-unsaved correction stays held for the next strong settle, or for the release
  /// after the end (its reservation stands).
  private func keepForNextSettle(_ held: HeldCorrection, generation gen: UInt64) {
    guard let w = watch, w.generation == gen, !w.cancelled, !w.books.cancelled,
      !w.books.releasedAfterEnd.contains(held.pairKey),
      !w.books.weakHeld.contains(where: { $0.pairKey == held.pairKey })
    else { return }
    w.books.weakHeld.append(held)
    keptForNextSettle += 1
    if w.ended { enqueueEndRelease(generation: gen) }
  }

  /// #5157: queued behind every settle accepted before it, like the ended row.
  private func enqueueEndRelease(generation gen: UInt64) {
    _ = settles.enqueue { [weak self] in await self?.releaseKeptAfterEnd(generation: gen) }
  }

  /// #5157: the watch's last strong settle while a release after the end may act for `gen`: the
  /// same paste, ended for a reason that permits replay, not cancelled, no Forget since the paste,
  /// and that settle's text still the final text. Otherwise nil.
  private func endReleaseSnapshot(generation gen: UInt64) -> Settle? {
    guard deps.isLearnFromEditsOn() else {
      cancelForToggleOff(generation: gen)
      return nil
    }
    guard let w = watch, w.generation == gen, w.ended, w.releasesAfterEnd,
      !w.cancelled, !w.books.cancelled, w.bookedForgetEpoch == deps.memory.forgetEpoch,
      let last = w.lastStrong, last.target != nil,
      last.revision == w.revision, last.region == w.latestRegion
    else { return nil }
    return last
  }

  /// #5157: the release a strong settle runs, for corrections kept when no settle will follow,
  /// after the verified read a learn makes. Each pair is released at most once after the end.
  private func releaseKeptAfterEnd(generation gen: UInt64) async {
    // #5281: the replay is the last chance for a look-alike hold; any exit before it takes the
    // holds drops them (and their baselines). Exact repeats and judge holds are unchanged.
    let books = watch?.generation == gen ? watch?.books : nil
    guard let initial = endReleaseSnapshot(generation: gen),
      initial.books.weakHeld.contains(where: {
        !initial.books.releasedAfterEnd.contains($0.pairKey)
      })
    else {
      books?.dropLookAlikeHolds()
      return
    }
    guard await deps.memory.wait(for: deps.memory.admitRefresh()) == true,
      deps.memory.isVerified, let last = endReleaseSnapshot(generation: gen),
      let target = last.target
    else {
      initial.books.dropLookAlikeHolds()
      return
    }
    releaseWeakHeld(
      last.books.takeWeakRelease(afterEnd: true), presentIn: last, target: target, afterEnd: true)
  }

  /// A judge request that was not asked or whose answer was dropped: its pairs may be judged
  /// again by the next settle.
  private func giveBack(
    _ prepared: CorrectionCandidateFilter.Prepared, generation gen: UInt64, refundCall: Bool
  ) {
    guard let w = watch, w.generation == gen, !w.books.cancelled else { return }
    for key in prepared.byID.values.map(\.pairKey) { watch?.sentPairKeys.remove(key) }
    if refundCall, w.judgeCalls > 0 { watch?.judgeCalls -= 1 }
  }

  /// Every watcher save goes through here: a pair blocked since it was
  /// filtered is refused by the coordinator and counted once (#3975).
  ///
  /// The learn is one dictionary command (#4086), so it runs in a task and may wait
  /// behind an earlier command: the watch is checked again when the command starts,
  /// and the command's own block check sees every refusal an earlier command committed.
  private func save(
    original: String, corrected: String, expectedTarget: LearnTargetState,
    via: TelemetryService.LearnFromEditsTelemetry.LearnVia, lookAlike: LookAlikeEvidence? = nil,
    generation gen: UInt64, revision: UInt64, afterEnd: Bool = false
  ) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      let lookAlikeGone = Flag()
      let closures = deps.memory.admissionClosures
      let outcome = await deps.coordinator.learn(
        original: original, corrected: corrected, expectedTarget: expectedTarget, via: via,
        stillWanted: { [weak self] in
          // Asked again after the learn's final read of the memory: a repeat is learned without
          // a judge only while that read still says the judge refused it.
          guard let self else { return false }
          // #5281 plan §3.5: a Forget, a replaced store or a verified memory without the witness
          // is terminal, so it is classified before a moved text puts the save back on hold. An
          // unverified read is retryable.
          if via == .repeatLookAlike, deps.memory.isVerified {
            guard let lookAlike, hasWitness(lookAlike, original: original, corrected: corrected)
            else {
              lookAlikeGone.value = true
              return false
            }
          }
          guard stillWanted(generation: gen, revision: revision),
            !afterEnd || endReleaseSnapshot(generation: gen) != nil
          else { return false }
          switch via {
          case .judge, .screen: return true
          case .accent: return deps.memory.isVerified
          case .repeat:
            return deps.memory.isRepeat(CorrectionPairKey.make(original: original, corrected: corrected))
          case .repeatLookAlike: return deps.memory.isVerified
          }
        })
      let pairKey = CorrectionPairKey.make(original: original, corrected: corrected)
      switch outcome {
      case .blocked: countBlocked(pairKey, generation: gen)
      // Rejected without a decision (text moved, unverified read, Quit): an ordinary save is kept
      // for another release. A rejected after-end replay is dropped. A look-alike whose witness
      // is gone, one with a Forget admitted since its settle (even when the final read failed and
      // `stillWanted` was not asked), or one rejected while Quit closes the memory, is dropped
      // (#5281).
      case .noLongerWanted:
        if via == .repeatLookAlike,
          lookAlikeGone.value || lookAlike?.settleEpoch != deps.memory.forgetEpoch
            || deps.memory.admissionClosures != closures || !deps.memory.isAcceptingCommands
        {
          break
        }
        keepForNextSettle(
          HeldCorrection(pairKey: pairKey, expectedTarget: expectedTarget, via: via, lookAlike: lookAlike),
          generation: gen)
      default: break
      }
    }
  }

  /// #5281: the one look-alike check, at detection and in both save re-checks: no Forget admitted
  /// since the settle was accepted, and `LearnMemory.lookAlikeWitness` (which owns the booking
  /// epoch, store identity, verification and witness rules) still finds a witness.
  private func hasWitness(_ evidence: LookAlikeEvidence, original: String, corrected: String) -> Bool {
    evidence.settleEpoch == deps.memory.forgetEpoch
      && deps.memory.lookAlikeWitness(
        original: original, corrected: corrected, baseline: evidence.baseline) != nil
  }

  /// A mutable flag a `@MainActor` callback can set for its caller.
  @MainActor private final class Flag {
    var value = false
  }

  /// `learn_blocked_seen` once per distinct blocked pair per paste, with that
  /// paste's take, even when the refusal lands after observation ended.
  private func countBlocked(_ pairKey: String, generation gen: UInt64) {
    guard let w = watch, w.generation == gen, !w.blockedSeenKeys.contains(pairKey) else { return }
    watch?.blockedSeenKeys.insert(pairKey)
    deps.telemetry.learnBlockedSeen(takeID: w.event.takeID)
  }

  /// #3101: the judge score weak completion evidence must reach. A half-typed
  /// retype ("Tipu" -> "Tippecan") and a finished fix followed by an app switch
  /// look the same to the observer, so weak evidence is not refused, it is
  /// held to a higher score. `DictionaryJudge.learnWeakEvidence` was chosen on the
  /// practice half of the real-speech bench (#5673 plan §3.6): there 8 of 401
  /// half-typed edits are learned (17 at the normal cutoff) and 823 of 1,122 finished
  /// fixes (954 at the normal cutoff). Founder 2026-09-22: missing a word is cheaper
  /// than learning junk. Revisit with the `evidence` field on learn_judged.
  nonisolated static let weakEvidenceThreshold = DictionaryJudge.probability(
    DictionaryJudge.learnWeakEvidence)

  /// A decision saves only when the judge calls it a correction and, on weak
  /// evidence, its score reaches `weakEvidenceThreshold`.
  nonisolated static func accepts(
    _ decision: CorrectionJudgeDecision, evidence: SettleEvidence
  ) -> Bool {
    guard decision.isCorrection else { return false }
    switch evidence {
    case .strong: return true
    case .weak: return decision.probability >= weakEvidenceThreshold && decision.probability <= 1
    }
  }

  /// #3101: save the corrections weak evidence held back whose pair is still
  /// in `settle.region`, now that the text ended in a strong way. Each is saved once;
  /// a held pair the text no longer contains (the user undid it) is dropped.
  /// #3975: weak refusals still in the region are remembered here too (admitted, receipt
  /// discarded). Returns whether a refusal was admitted.
  @discardableResult
  private func releaseWeakHeld(
    _ release: WeakRelease, presentIn settle: Settle, target: PastedRegionTarget,
    afterEnd: Bool = false
  ) -> Bool {
    let (gen, region) = (settle.generation, settle.region)
    let alignment =
      settle.alignment ?? EditAlignment.align(pasted: target.pastedText, edited: region)
    // Save the spelling the text holds NOW (a later case fix wins), matched by
    // pair key: whole changed runs first, then single-word steps, so an edit to
    // a neighbouring word that merges into the same run does not hide the fix.
    // Each occurrence keeps its own spelling and `start`, the first pasted token, for the
    // repeat shape guard's sentence-start test (#3975); one occurrence that passes on its
    // own is enough, and its spelling is the one saved.
    typealias Occurrence = (original: String, corrected: String, start: Int)
    var current: [String: [Occurrence]] = [:]
    func record(_ key: String, _ original: String, _ corrected: String, _ start: Int) {
      current[key, default: []].append((original, corrected, start))
    }
    var pastedToken = 0
    for step in alignment.steps {
      let start = pastedToken
      if step.original != nil { pastedToken += 1 }
      guard
        !ScreenEditRevertGuard.isSuppressedStep(
          pastedTokenIndex: start, screenEdits: settle.screenEdits),
        step.label == .substitute || step.label == .casing,
        let o = step.original, let e = step.edited
      else { continue }
      // The same pair rule the run used (#3953), so a held "Quentin" -> "Qwen" is found here.
      let (original, corrected) = EditAlignment.learnCores(original: o, replacement: e)
      guard !original.isEmpty, !corrected.isEmpty else { continue }
      record(CorrectionPairKey.make(original: original, corrected: corrected), original, corrected, start)
    }
    let blocked = deps.memory.blockedKeys
    let runs =
      settle.alignment != nil
      ? settle.filteredRuns
      : ScreenEditRevertGuard.filterRuns(alignment.runs, screenEdits: settle.screenEdits)
    for f in CorrectionCandidateFilter.filter(
      runs: runs,
      inputs: .init(
        userWords: deps.userWords(), packTerms: deps.packTerms(), blockedPairKeys: blocked))
    {
      record(f.pairKey, f.run.coreOriginal, f.run.coreReplacement, f.run.originalRange.lowerBound)
    }
    // #3975: a pair blocked meanwhile is dropped from both maps; a repeat
    // hold saves only if its CURRENT spelling and position still pass the
    // shape guard ("CENIT" retyped as "cenit" is not saved).
    for h in release.held where blocked.contains(h.pairKey) && current[h.pairKey] != nil {
      countBlocked(h.pairKey, generation: gen)
    }
    current = current.filter { !blocked.contains($0.key) }
    // #3975: the text ended in a strong way, so a weak refusal whose pair is
    // still here was a refusal of a finished edit.
    var admitted = false
    // A Forget admitted since a refusal was decided goes first (see `admitRefusal`).
    for (key, decidedAt) in release.refusedKeys where current[key] != nil {
      admitRefusal(key, epoch: decidedAt)
      admitted = admitted || deps.memory.forgetEpoch == decidedAt
    }
    let starts = RepeatShapeGuard.sentenceStarts(in: target.pastedText)
    let held: [(HeldCorrection, Occurrence)] = release.held.compactMap { h in
      guard let occurrences = current[h.pairKey], let last = occurrences.last else { return nil }
      if h.via == .judge { return (h, last) }
      if h.via == .accent {
        return occurrences.last { AccentName.isPair(heard: $0.original, shown: $0.corrected) }
          .map { (h, $0) }
      }
      return occurrences.last { run in
        RepeatShapeGuard.passes(corrected: run.corrected, atSentenceStart: { starts.contains(run.start) })
      }.map { (h, $0) }
    }
    weakHoldsDropped += release.held.count - held.count
    // A look-alike or accent hold whose fix is still here but no longer passes its check gives its
    // pair back, so this settle's burst can send it to the judge like any other lowercase fix. (An
    // exact repeat's pair was already refused by the judge, so it is not asked again, #3975.)
    let kept = Set(held.map(\.0.pairKey))
    for h in release.held
    where (h.via == .repeatLookAlike || h.via == .accent) && current[h.pairKey] != nil
      && !kept.contains(h.pairKey)
    {
      if watch?.generation == gen { watch?.sentPairKeys.remove(h.pairKey) }
    }
    #if DEBUG
      LearnedCorrectionCoordinator.debugLog(
        "learn_weak_released pairs=\(held.count) dropped=\(release.held.count - held.count)")
    #endif
    for (index, (h, run)) in held.enumerated() {
      guard stillWanted(generation: gen, revision: settle.revision) else {
        for (rest, _) in held[index...] { keepForNextSettle(rest, generation: gen) }
        return admitted
      }
      save(
        original: run.original, corrected: run.corrected, expectedTarget: h.expectedTarget,
        via: h.via, lookAlike: h.lookAlike, generation: gen, revision: settle.revision,
        afterEnd: afterEnd)
    }
    return admitted
  }

  /// `stillWanted` without the revision: the toggle, the paste and cancellation only.
  private func stillWatching(generation gen: UInt64) -> Bool {
    if !deps.isLearnFromEditsOn() { cancelForToggleOff(generation: gen) }
    guard let w = watch, w.generation == gen, !w.cancelled else {
      staleResults += 1
      return false
    }
    return true
  }

  /// The B4/B5 check: the toggle is re-read first (off cancels through the
  /// one toggle-off accounting), then the watch must be the same paste, not
  /// cancelled and at the revision the request described. Anything else counts
  /// one stale result.
  private func stillWanted(generation gen: UInt64, revision: UInt64) -> Bool {
    if !deps.isLearnFromEditsOn() { cancelForToggleOff(generation: gen) }
    guard let w = watch, w.generation == gen, !w.cancelled, w.revision == revision else {
      staleResults += 1
      return false
    }
    return true
  }
}
