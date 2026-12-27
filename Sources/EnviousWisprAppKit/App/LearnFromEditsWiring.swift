import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

// MARK: - Learn from edits: composition (#996 chunk 5h; auto-learn 2026-09-21)
//
// Everything the feature needs at runtime, built once at the composition root
// and retained for the app's lifetime: the vocabulary access over the real
// word list, the learned-correction coordinator (saves at once, offers Undo),
// the overlay presenter (the coordinator holds it WEAKLY, so this holder is
// what keeps it alive), the paste observer and the watcher (the paste
// registry holds subscribers WEAKLY, likewise). `WisprBootstrapper` constructs
// it with the app's one `DictionaryJudge` (#5673) and injects `availability`
// into the Settings environment. The word check (`LearnedWordCheckStep`) asks the
// same model whether a learned word was meant. After a failed load the watcher gets
// no judge (`model_unavailable`), the word check gets no checker (`no_checker`)
// and the Settings rows say Not available, all read from `availability`.
// The ask-first ledger (`correction-proposals.json`) is no longer read; its
// file is removed once at launch (plan §3.1 step 12).

/// `TelemetryService` carries the nine `learn*` emitters; the watcher and the
/// coordinator each talk to their own protocol so a spy can stand in.
extension TelemetryService: LearnFromEditsTelemetrySink {}

/// What the runtime composes: the watcher's four events and the learned
/// coordinator's five, one object. `TelemetryService` is it in production;
/// the Debug logging sink wraps it; tests pass one spy.
@MainActor
protocol LearnFromEditsRuntimeTelemetrySink: LearnFromEditsTelemetrySink,
  LearnedCorrectionTelemetrySink
{}

extension TelemetryService: LearnFromEditsRuntimeTelemetrySink {}

#if DEBUG
  /// Debug builds mirror every learn event into app.log as one
  /// `[LearnFromEdits]` line (shape only, the same fields the wire row
  /// carries), so a Live UAT reads its verdict from the log the way every
  /// other drill does (`code-tooling.md` RULE: uat-verdicts-from-app-log).
  /// Forwards everything to the real sink; Release has no such type.
  @MainActor
  final class LearnFromEditsLoggingSink: LearnFromEditsRuntimeTelemetrySink {
    private let inner: any LearnFromEditsRuntimeTelemetrySink
    init(_ inner: any LearnFromEditsRuntimeTelemetrySink) { self.inner = inner }

    private func log(_ line: String) {
      Task { await AppLogger.shared.log(line, category: "LearnFromEdits") }
    }

    func learnSkipped(reason: T.SkipReason, takeID: String?) {
      log("learn_skipped reason=\(reason.rawValue) take=\(takeID ?? "none")")
      inner.learnSkipped(reason: reason, takeID: takeID)
    }
    func learnObservationEnded(
      reason: PastedRegionEndReason, settledBursts: Int, appClass: T.AppClass, durationMs: Int,
      unfinishedEdits: Int, takeID: String?, regionDetail: PastedRegionEndDetail?
    ) {
      let detail = regionDetail.map {
        " region=\($0.region?.logLine ?? "none") edit_budget_ratio=\($0.editBudgetRatio.map { String($0) } ?? "-")"
      } ?? ""
      log("learn_observation_ended reason=\(reason.rawValue) settled_bursts=\(settledBursts) app_class=\(appClass.rawValue) duration_ms=\(durationMs) unfinished_edits=\(unfinishedEdits) take=\(takeID ?? "none")\(detail)")
      inner.learnObservationEnded(
        reason: reason, settledBursts: settledBursts, appClass: appClass, durationMs: durationMs,
        unfinishedEdits: unfinishedEdits, takeID: takeID, regionDetail: regionDetail)
    }
    func learnJudged(
      arm: T.Arm, outcome: T.JudgeOutcome, candidates: Int, accepted: Int, latencyMs: Int,
      takeID: String?, evidence: SettleEvidence, judgeRevision: String
    ) {
      log("learn_judged arm=\(arm.rawValue) outcome=\(outcome.rawValue) candidates=\(candidates) accepted=\(accepted) latency_ms=\(latencyMs) evidence=\(evidence.rawValue) take=\(takeID ?? "none") judge_revision=\(judgeRevision)")
      inner.learnJudged(arm: arm, outcome: outcome, candidates: candidates, accepted: accepted, latencyMs: latencyMs, takeID: takeID, evidence: evidence, judgeRevision: judgeRevision)
    }
    func learnSaveFailed(reason: T.SaveFailure) {
      log("learn_save_failed reason=\(reason.rawValue)")
      inner.learnSaveFailed(reason: reason)
    }
    func learnAdded(state: T.AddedState, via: T.LearnVia) {
      log("learn_added state=\(state.rawValue) via=\(via.rawValue)")
      inner.learnAdded(state: state, via: via)
    }
    func learnUndoShown() {
      log("learn_undo_shown")
      inner.learnUndoShown()
    }
    func learnUndone(kind: T.UndoKind, outcome: T.UndoOutcome, via: T.LearnVia, memory: T.UndoMemory?) {
      log("learn_undone kind=\(kind.rawValue) outcome=\(outcome.rawValue) via=\(via.rawValue) memory=\(memory?.rawValue ?? "none")")
      inner.learnUndone(kind: kind, outcome: outcome, via: via, memory: memory)
    }
    func learnRefusedByUser(source: T.RefusalSource, result: T.UndoMemory) {
      log("learn_refused_by_user source=\(source.rawValue) result=\(result.rawValue)")
      inner.learnRefusedByUser(source: source, result: result)
    }
    func learnBlockedSeen(takeID: String?) {
      log("learn_blocked_seen take=\(takeID ?? "none")")
      inner.learnBlockedSeen(takeID: takeID)
    }
  }
#endif

/// Plan §3.1 step 12: the ask-first ledger's files are removed once at
/// launch so nothing from the old design can revive. `remove` deletes the
/// primary file and every archived sibling under `directory` by NAME (never
/// read or decoded), returns how many it removed, and throws on the first
/// failure; absence is success. Tests inject both closures.
struct LegacyProposalLedgerCleanup: Sendable {
  static let primaryFileName = "correction-proposals.json"
  static let archivePrefix = "correction-proposals.untrusted-"

  let remove: @MainActor (URL) throws -> Int
  let log: @MainActor (String) -> Void

  static let live = LegacyProposalLedgerCleanup(
    remove: { directory in
      let fm = FileManager.default
      var removed = 0
      let primary = directory.appendingPathComponent(primaryFileName)
      if fm.fileExists(atPath: primary.path) {
        try fm.removeItem(at: primary)
        removed += 1
      }
      // A directory that cannot be listed is a failure to report, not "no
      // archives": a stale ledger must not survive silently.
      let names = try fm.contentsOfDirectory(atPath: directory.path)
      for name in names where name.hasPrefix(archivePrefix) && name.hasSuffix(".json") {
        try fm.removeItem(at: directory.appendingPathComponent(name))
        removed += 1
      }
      return removed
    },
    log: { line in Task { await AppLogger.shared.log(line, category: "LearnFromEdits") } })
}

@MainActor
final class LearnFromEditsWiring {
  let coordinator: LearnedCorrectionCoordinator
  // periphery:ignore - lifetime: the wiring keeps the presenter alive
  let presenter: LearnedCorrectionOverlayPresenter
  // periphery:ignore - lifetime: the wiring keeps the observer alive
  let observer: any PastedRegionObserving
  let watcher: ObservedCorrectionWatcher
  /// Whether the model can still answer: the Settings row and `selectJudge` read this one value.
  let availability: LearnFromEditsAvailability
  private let judge: DictionaryJudge

  init(
    settings: SettingsManager,
    customWords: CustomWordsCoordinator,
    packs: VocabularyPackManager,
    overlay: OverlayDirector,
    pasteCompletionRegistry: PasteCompletionRegistry,
    judge: DictionaryJudge,
    availability: LearnFromEditsAvailability,
    telemetry: any LearnFromEditsRuntimeTelemetrySink,
    /// Where the ask-first ledger used to live; cleaned once at launch.
    legacyLedgerDirectory: URL = AppConstants.appSupportURL,
    legacyCleanup: LegacyProposalLedgerCleanup = .live,
    // Test seams, all defaulted to the live objects: a scripted observer and
    // active-applications supplier so a composition test can walk a paste to a card without
    // the accessibility API.
    observer: (any PastedRegionObserving)? = nil,
    scheduler: (any PastedRegionScheduling)? = nil,
    activeApplications: (@MainActor (String?) -> [ActiveApplication])? = nil
  ) {
    let vocabulary = Self.vocabulary(
      customWords: customWords, packTerms: { [weak packs] in packs?.enabledPackTerms() ?? [] })
    // #3975: the one learning memory is the words coordinator's, so Undo,
    // Settings deletes and the watcher share one store.
    let learnMemory = customWords.learnMemory
    customWords.onLearnRefusedByUser = { source, result in
      telemetry.learnRefusedByUser(source: source, result: result)
    }
    let coordinator = LearnedCorrectionCoordinator(
      vocabulary: vocabulary, memory: learnMemory, telemetry: telemetry)
    let presenter = LearnedCorrectionOverlayPresenter(host: overlay, coordinator: coordinator)
    coordinator.attach(presenter: presenter)

    // One scheduler for the observer and the watcher's paste clock, so the
    // deadline and the observation share a time base.
    let scheduler = scheduler ?? TaskPastedRegionScheduler()
    let observer =
      observer
      ?? PastedRegionObserver(
        ax: LivePastedRegionAXOperations(), scheduler: scheduler,
        log: { line in Task { await AppLogger.shared.log(line, category: "LearnFromEdits") } })
    let watcher = ObservedCorrectionWatcher(
      dependencies: ObservedCorrectionWatcherDependencies(
        isLearnFromEditsOn: { [weak settings] in settings?.learnFromEdits ?? false },
        selectJudge: { availability.isAvailable ? judge : nil },
        activeApplications: activeApplications ?? {
          LivePastedRegionAXOperations.activeApplications(destinationBundleID: $0)
        },
        observer: observer,
        nowMs: { scheduler.nowMs },
        userWords: { [weak customWords] in customWords?.customWords ?? [] },
        packTerms: { [weak packs] in packs?.enabledPackTerms() ?? [] },
        coordinator: coordinator,
        isScreenAwarenessOn: { [weak settings] in settings?.screenAwareness ?? false },
        memory: learnMemory,
        telemetry: telemetry))
    pasteCompletionRegistry.subscribe(watcher)

    // Plan §3.1 step 12: the words coordinator has done its launch load by
    // the time this is composed (the bootstrapper builds it first), so the
    // old ledger can go. Once, by name, and never a reason to stop composing.
    do {
      let removed = try legacyCleanup.remove(legacyLedgerDirectory)
      if removed > 0 { legacyCleanup.log("learn_legacy_ledger_removed files=\(removed)") }
    } catch {
      legacyCleanup.log("learn_legacy_ledger_removal_failed")
    }

    self.coordinator = coordinator
    self.presenter = presenter
    self.observer = observer
    self.watcher = watcher
    self.availability = availability
    self.judge = judge
  }

  /// What a failed load means for learning, for this run of the app: one Sentry report, no
  /// more questions, and Not available in Settings. Pass it as `DictionaryJudge.onUnavailable`.
  static func judgeUnavailableHandler(
    availability: LearnFromEditsAvailability, reporter: LearnJudgeFailureReporter = .shared
  ) -> @Sendable (OutputClassifierDisabledReason) -> Void {
    { reason in
      reporter.report(.modelLoadFailed, cause: reason.rawValue)
      Task { @MainActor in availability.judgeBecameUnavailable() }
    }
  }

  /// The learn path's vocabulary in production: every read and write goes to the words
  /// coordinator, and `perform` runs one learn or Undo as one dictionary command (#4086).
  /// A function so a test drives this exact wiring over a temp-file coordinator.
  static func vocabulary(
    customWords: CustomWordsCoordinator, packTerms: @escaping () -> [CustomWord]
  ) -> LearnedCorrectionVocabularyAccess {
    LearnedCorrectionVocabularyAccess(
      userWords: { [weak customWords] in customWords?.customWords ?? [] },
      packTerms: packTerms,
      save: { [weak customWords] word, expecting in
        guard let customWords else { return .refused("Couldn't save") }
        return await customWords.saveLearned(word, expecting: expecting)
      },
      remove: { [weak customWords] id, expecting in
        guard let customWords else { return .failed("Couldn't undo") }
        return await customWords.remove(id: id, expecting: expecting)
      },
      update: { [weak customWords] word, expecting in
        guard let customWords else { return .failed("Couldn't undo") }
        return await customWords.update(word, expecting: expecting)
      },
      removeOverride: { [weak customWords] id, expecting in
        guard let customWords else { return .failed("Couldn't undo") }
        return await customWords.removeUserOverride(id: id, expecting: expecting)
      },
      restoreBuiltinAndLearn: { [weak customWords] canonical, alias in
        guard let customWords else { return .failed }
        switch await customWords.restoreBuiltinAndLearn(canonical: canonical, alias: alias) {
        case .restored(let outcome): return .restored(outcome)
        case .notFound: return .notFound
        case .failed: return .failed
        }
      },
      redeleteRestoredBuiltin: { [weak customWords] id, expecting in
        guard let customWords else { return .failed("Couldn't undo") }
        return await customWords.redeleteRestoredBuiltin(id: id, expecting: expecting)
      },
      classify: { WordSuggestionService.classifyByHeuristic($0) },
      perform: { [weak customWords] action in
        guard let customWords else { return await action() }
        await customWords.performAction(closing: (), action)
      })
  }

  /// `SettingsManager.onChange` fan-out: the edit watch follows its own switch, and the model is
  /// let go when no switch uses it any more (#5673). A switch turned on loads nothing: the next
  /// recording or question does.
  func settingChanged(_ key: SettingsManager.SettingKey, settings: SettingsManager) {
    if key == .learnFromEdits { watcher.learnFromEditsChanged(isOn: settings.learnFromEdits) }
    switch key {
    case .learnFromEdits, .wordCorrectionEnabled, .fixLearnedWords:
      if !settings.usesDictionaryJudge { judge.release() }
    default: break
    }
  }

  /// Each real transition into `.recording` (the pipeline-state owner calls it).
  func recordingStarted() {
    watcher.recordingStarted()
  }
}

extension SettingsManager {
  /// Whether a switch uses the dictionary model (#5673): learning, or fixing learned words.
  var usesDictionaryJudge: Bool { learnFromEdits || (wordCorrectionEnabled && fixLearnedWords) }
}
