import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation

/// Coordinates Apple Intelligence availability checks for the Settings UI.
/// Owns: UI state, stale-result protection, persistence, telemetry emission,
/// first-launch re-check, rolling history, support export, and the automatic repair of a
/// stale negative report after the user fixes Apple Intelligence (#3897: app activation and
/// successful Apple polish takes; eligibility, freshness and the retry budget live here).
/// The diagnostics service is pure computation — this coordinator owns the side effects.
@MainActor @Observable
final class AIAvailabilityCoordinator {

  /// Latest completed diagnostics report, or nil if never checked.
  private(set) var latestReport: AppleIntelligenceAvailabilityReport?

  var onboardingPolishNoticeForDisplay: AppleIntelligenceAvailabilityReport.OnboardingPolishNotice? {
    latestReport?.onboardingPolishNotice
  }

  /// Rolling history of recent checks (in-memory, last 20).
  private(set) var history: [AppleIntelligenceAvailabilityReport.HistoryEntry] = []

  /// Whether a check is currently in progress.
  private(set) var isChecking = false

  /// Request token incremented on each check — stale results are discarded.
  private var currentRequestToken: UInt = 0

  /// Debounce work item for re-check requests.
  private(set) var debounceTask: Task<Void, Never>?

  /// The trigger of the debounced check waiting to start, or nil. An automatic repair never
  /// replaces a pending check, so it can never cancel a manual re-check.
  private var pendingDebounceTrigger: String?
  private var pendingDebounceID: UInt = 0
  private var activeCheckCancel: (@MainActor () -> Void)?

  /// Moves every time a check stores a report. Automatic repair work captures it and is
  /// discarded when a newer report landed first (#3897).
  private(set) var reportGeneration: UInt64 = 0

  /// Diagnostics starts made by the automatic repairs in this recovery epoch (#3897). Shared by
  /// both triggers, capped by `AppleAvailabilityRepair.maxAutomaticStartsPerEpoch`. A new
  /// report never resets it; only a changed live sample or an available report does.
  private(set) var automaticStartsThisEpoch = 0

  /// #1454: `missed_take` checks started in this app launch. Separate from the epoch budget,
  /// which an available report resets: a model that keeps reading not-ready at dictation and
  /// available at the check would otherwise start one full check per missed take.
  private(set) var missedTakeStartsThisLaunch = 0
  static let maxMissedTakeStartsPerLaunch = 2

  /// The last live availability read on activation; the first one is the baseline.
  private var lastLiveSample: AppleIntelligenceLiveAvailability?

  /// The one in-flight activation read; later activations coalesce into it.
  private(set) var liveReadTask: Task<Void, Never>?

  /// While the report says the model is still downloading, re-reads the live answer on a
  /// timer, because nothing tells the app when macOS finishes (#3897 Live UAT, 2026-10-23:
  /// the status stayed "downloading" with the window in front until the next activation).
  private(set) var downloadWaitTask: Task<Void, Never>?

  private let repairDependencies: AppleAvailabilityRepairDependencies
  private let defaults: UserDefaults

  /// Configurable delayed re-check interval for first launch (seconds).
  private static let delayedRecheckSeconds: TimeInterval = 30

  /// UserDefaults keys.
  private static let snapshotKey = "aiDiagnosticsLatestReport"
  private static let historyKey = "aiDiagnosticsHistory"

  /// Caps.
  private static let maxHistoryInMemory = 20
  private static let maxHistoryPersisted = 5

  // MARK: - Initialization

  /// - Parameters:
  ///   - repairDependencies: what the automatic repair reads and runs (#3897). The default
  ///     never repairs automatically; the composition root passes the live eligibility.
  ///   - defaults: where the report and history persist.
  init(
    repairDependencies: AppleAvailabilityRepairDependencies = .init(),
    defaults: UserDefaults = .standard
  ) {
    self.repairDependencies = repairDependencies
    self.defaults = defaults
    loadCachedReport()
    loadCachedHistory()
  }

  // MARK: - Public API

  /// Run a full diagnostics check. Emits telemetry and persists result.
  /// - Parameter trigger: What caused this check (for telemetry).
  func checkAvailability(trigger: String = "manual_refresh") async {
    debounceTask?.cancel()
    pendingDebounceID &+= 1
    pendingDebounceTrigger = nil
    currentRequestToken &+= 1
    await runCheck(trigger: trigger, token: currentRequestToken)
  }

  private func runCheck(trigger: String, token myToken: UInt) async {
    activeCheckCancel?()
    isChecking = true

    let run = repairDependencies.runDiagnostics
    let diagTask = Task { await run() }
    activeCheckCancel = { diagTask.cancel() }
    let report = await withTaskCancellationHandler {
      await diagTask.value
    } onCancel: {
      diagTask.cancel()
    }
    if myToken == currentRequestToken { activeCheckCancel = nil }

    // Discard if cancelled or if a newer check superseded this token (including manual debounce).
    guard !Task.isCancelled, myToken == currentRequestToken else {
      if myToken == currentRequestToken { isChecking = false }
      return
    }

    latestReport = report
    reportGeneration &+= 1
    isChecking = false
    // A confirmed available report ends the recovery epoch (#3897).
    if report.overallStatus == .available { automaticStartsThisEpoch = 0 }

    Self.log(
      "check done trigger=\(trigger) status=\(report.overallStatus.rawValue) "
        + "reasons=\(report.failureReasons.map(\.rawValue)) generation=\(reportGeneration) "
        + "automatic_starts=\(automaticStartsThisEpoch)")

    // Side effects: persist, history, Sentry, PostHog
    persistReport(report)
    appendHistory(report: report, trigger: trigger)
    repairDependencies.reportCompleted(report, trigger)
    armDownloadWait()
  }

  /// Debounced re-check — waits 500ms before starting. Cancels any pending debounce.
  /// - Parameters:
  ///   - trigger: what caused this check (for telemetry).
  ///   - admit: the automatic repairs' revalidation, run immediately before diagnostics
  ///     start; false drops the check. Nil (manual) always starts.
  func debouncedCheck(
    trigger: String = "manual_refresh", admit: (@MainActor () -> Bool)? = nil
  ) {
    debounceTask?.cancel()
    pendingDebounceID &+= 1
    let debounceID = pendingDebounceID
    pendingDebounceTrigger = trigger
    let manualToken: UInt?
    if admit == nil {
      activeCheckCancel?()
      activeCheckCancel = nil
      currentRequestToken &+= 1
      manualToken = currentRequestToken
      isChecking = true
    } else {
      manualToken = nil
    }
    let wait = repairDependencies.debounceWait
    debounceTask = Task {
      await wait()
      if debounceID == pendingDebounceID { pendingDebounceTrigger = nil }
      guard !Task.isCancelled else {
        if let manualToken, manualToken == currentRequestToken { isChecking = false }
        return
      }
      if let admit, !admit() { return }
      if let manualToken {
        guard manualToken == currentRequestToken else { return }
        await runCheck(trigger: trigger, token: manualToken)
      } else {
        currentRequestToken &+= 1
        await runCheck(trigger: trigger, token: currentRequestToken)
      }
    }
  }

  // MARK: - Automatic repair (#3897)

  /// App activation, forwarded on every activation. While the stored report is not available,
  /// reads the live answer off the main thread: a changed answer starts a new recovery epoch
  /// (so a report the budget gave up on can recover after an off/on), and a re-check starts
  /// only when the report says switched off or still downloading and the answer disagrees.
  func applicationDidBecomeActive() {
    guard repairDependencies.isRepairEligible(), let report = latestReport,
      AppleAvailabilityRepair.activationSamples(report: report),
      liveReadTask == nil
    else { return }
    let generation = reportGeneration
    let token = currentRequestToken
    let read = repairDependencies.readLiveAvailability
    liveReadTask = Task { [weak self] in
      let live = await read()
      self?.liveReadTask = nil
      self?.acceptLiveSample(
        live, capturedGeneration: generation, capturedToken: token, trigger: "app_active")
    }
  }

  /// A dictation was polished by Apple Intelligence, forwarded for every accepted successful
  /// Apple take. A report that is not available is re-checked, within the retry budget.
  func appleIntelligencePolishSucceeded() {
    guard repairDependencies.isRepairEligible(), let report = latestReport,
      AppleAvailabilityRepair.polishedTakeWantsCheck(report: report)
    else { return }
    scheduleAutomaticRepair(
      trigger: "polished_take", capturedGeneration: reportGeneration,
      capturedToken: currentRequestToken)
  }

  /// #1454: an accepted Apple Intelligence take missed polish (`frameworkUnavailable` or
  /// `modelNotReady`) and the stored report did not confirm why. Asks for an automatic re-check
  /// through the same scheduler and shared budget as every other automatic trigger.
  func appleIntelligencePolishMissed() {
    guard repairDependencies.isRepairEligible() else { return }
    guard missedTakeStartsThisLaunch < Self.maxMissedTakeStartsPerLaunch else {
      Self.log("repair missed_take not scheduled: launch cap reached")
      return
    }
    scheduleAutomaticRepair(
      trigger: "missed_take", capturedGeneration: reportGeneration,
      capturedToken: currentRequestToken)
  }

  /// Re-reads the live answer every `downloadWait` while the report says still downloading,
  /// at most `AppleAvailabilityRepair.maxDownloadWaits` times; stops as soon as the report
  /// says anything else or repair stops being eligible.
  private func armDownloadWait() {
    guard downloadWaitTask == nil, repairDependencies.isRepairEligible(),
      let report = latestReport,
      AppleAvailabilityRepair.activationClaim(of: report) == .modelNotReady
    else { return }
    let wait = repairDependencies.downloadWait
    let read = repairDependencies.readLiveAvailability
    downloadWaitTask = Task { [weak self] in
      for _ in 0..<AppleAvailabilityRepair.maxDownloadWaits {
        await wait()
        guard !Task.isCancelled, let coordinator = self,
          coordinator.repairDependencies.isRepairEligible(),
          let report = coordinator.latestReport,
          AppleAvailabilityRepair.activationClaim(of: report) == .modelNotReady
        else { break }
        // An activation read already asks the same question.
        guard coordinator.liveReadTask == nil else { continue }
        let generation = coordinator.reportGeneration
        let token = coordinator.currentRequestToken
        let live = await read()
        coordinator.acceptLiveSample(
          live, capturedGeneration: generation, capturedToken: token, trigger: "download_wait")
      }
      self?.downloadWaitTask = nil
    }
  }

  /// Takes a live answer in only when nothing moved while it was read: a stale answer neither
  /// moves the baseline nor renews the budget.
  private func acceptLiveSample(
    _ live: AppleIntelligenceLiveAvailability, capturedGeneration: UInt64, capturedToken: UInt,
    trigger: String
  ) {
    guard isCurrent(generation: capturedGeneration, token: capturedToken) else {
      Self.log("\(trigger) live=\(live.rawValue) dropped: stale")
      return
    }
    let transition = AppleAvailabilityRepair.isTransition(from: lastLiveSample, to: live)
    if transition { automaticStartsThisEpoch = 0 }
    lastLiveSample = live
    let wants = latestReport.map {
      AppleAvailabilityRepair.activationWantsCheck(report: $0, live: live)
    } ?? false
    Self.log(
      "\(trigger) live=\(live.rawValue) report=\(latestReport?.overallStatus.rawValue ?? "nil") "
        + "new_epoch=\(transition) wants_check=\(wants)")
    guard wants else {
      armDownloadWait()
      return
    }
    scheduleAutomaticRepair(
      trigger: trigger, capturedGeneration: capturedGeneration, capturedToken: capturedToken)
  }

  /// Still eligible, no report landed and no check started since the work captured these.
  private func isCurrent(generation: UInt64, token: UInt) -> Bool {
    repairDependencies.isRepairEligible() && generation == reportGeneration
      && token == currentRequestToken && !isChecking
  }

  /// Whether the trigger's reason still holds against the current report and the newest
  /// accepted live answer, so a repair a newer sample contradicts never starts.
  private func stillWanted(_ trigger: String) -> Bool {
    // #1454: a missed take asks for a fresh answer whatever the stored report says (it may be
    // available, missing or degraded while polish is not working).
    if trigger == "missed_take" { return true }
    guard let report = latestReport else { return false }
    if trigger == "app_active" || trigger == "download_wait" {
      guard let live = lastLiveSample else { return false }
      return AppleAvailabilityRepair.activationWantsCheck(report: report, live: live)
    }
    return AppleAvailabilityRepair.polishedTakeWantsCheck(report: report)
  }

  private func scheduleAutomaticRepair(
    trigger: String, capturedGeneration: UInt64, capturedToken: UInt
  ) {
    // `debouncedCheck` cancels the debounce task, which may be the one running a check right
    // now (a manual re-check past its wait): cancelling it would cut that check short.
    guard pendingDebounceTrigger == nil, !isChecking,
      AppleAvailabilityRepair.budgetAdmits(startsThisEpoch: automaticStartsThisEpoch)
    else {
      Self.log(
        "repair \(trigger) not scheduled: pending=\(pendingDebounceTrigger ?? "none") "
          + "checking=\(isChecking) automatic_starts=\(automaticStartsThisEpoch)")
      return
    }
    debouncedCheck(trigger: trigger) { [weak self] in
      guard let self, self.isCurrent(generation: capturedGeneration, token: capturedToken),
        self.stillWanted(trigger),
        AppleAvailabilityRepair.budgetAdmits(startsThisEpoch: self.automaticStartsThisEpoch)
      else {
        Self.log("repair \(trigger) dropped before start")
        return false
      }
      if trigger == "missed_take" {
        guard self.missedTakeStartsThisLaunch < Self.maxMissedTakeStartsPerLaunch else {
          Self.log("repair missed_take dropped before start: launch cap reached")
          return false
        }
        self.missedTakeStartsThisLaunch += 1
      }
      self.automaticStartsThisEpoch += 1
      Self.log("repair \(trigger) starts automatic_starts=\(self.automaticStartsThisEpoch)")
      return true
    }
  }

  /// First-launch sequence: immediate check + delayed re-check after 30s.
  /// Call from AppDelegate on first launch only.
  func firstLaunchCheck() {
    Task {
      await checkAvailability(trigger: "app_launch")
      let firstReport = latestReport

      try? await Task.sleep(for: .seconds(Self.delayedRecheckSeconds))
      guard !Task.isCancelled else { return }

      await checkAvailability(trigger: "delayed_recheck")

      if let first = firstReport, let second = latestReport,
        first.hasMeaningfulDifference(from: second)
      {
        SentryBreadcrumb.add(
          stage: "ai_diagnostics",
          message: "First-launch re-check: availability changed",
          data: [
            "first_status": first.overallStatus.rawValue,
            "second_status": second.overallStatus.rawValue,
            "first_reasons": first.failureReasons.map(\.rawValue),
            "second_reasons": second.failureReasons.map(\.rawValue),
          ]
        )
      }
    }
  }

  /// Copy a compact diagnostics JSON blob to the clipboard for support.
  func copyDiagnosticsToClipboard() {
    guard let report = latestReport else { return }

    let version =
      Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
    let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"

    var blob: [String: Any] = [
      "export_version": 1,
      "report_version": report.reportVersion,
      "app_version": version,
      "app_build": build,
      "os_version": report.osVersion,
      "hardware_class": report.hardwareClass,
      "overall_status": report.overallStatus.rawValue,
      "failure_reasons": report.failureReasons.map(\.rawValue),
      "check_duration_ms": report.checkDurationMs,
      "generated_at": ISO8601DateFormatter().string(from: report.generatedAt),
    ]

    for (name, result) in report.gates.allGates {
      let key = name.lowercased().replacingOccurrences(of: " ", with: "_")
      var gateData: [String: Any] = [
        "status": result.status.rawValue,
        "summary": result.summary,
      ]
      if let ms = result.durationMs { gateData["duration_ms"] = ms }
      if !result.reasons.isEmpty { gateData["reasons"] = result.reasons.map(\.rawValue) }
      blob["gate_\(key)"] = gateData
    }

    if let jsonData = try? JSONSerialization.data(
      withJSONObject: blob, options: [.prettyPrinted, .sortedKeys]),
      let jsonString = String(data: jsonData, encoding: .utf8)
    {
      NSPasteboard.general.clearContents()
      NSPasteboard.general.setString(jsonString, forType: .string)
    }
  }

  // MARK: - History

  private func appendHistory(report: AppleIntelligenceAvailabilityReport, trigger: String) {
    let entry = AppleIntelligenceAvailabilityReport.HistoryEntry(from: report, trigger: trigger)
    history.append(entry)
    if history.count > Self.maxHistoryInMemory {
      history.removeFirst(history.count - Self.maxHistoryInMemory)
    }
    persistHistory()
  }

  // MARK: - Persistence

  private func persistReport(_ report: AppleIntelligenceAvailabilityReport) {
    guard let data = try? JSONEncoder().encode(report) else { return }
    defaults.set(data, forKey: Self.snapshotKey)
  }

  private func loadCachedReport() {
    guard let data = defaults.data(forKey: Self.snapshotKey) else { return }
    latestReport = try? JSONDecoder().decode(AppleIntelligenceAvailabilityReport.self, from: data)
  }

  private func persistHistory() {
    // Persist the last 5 entries — payload is tiny (~1KB) so persisted for all builds.
    // UI display of history is gated to debug mode in Settings.
    let toPersist = Array(history.suffix(Self.maxHistoryPersisted))
    guard let data = try? JSONEncoder().encode(toPersist) else { return }
    defaults.set(data, forKey: Self.historyKey)
  }

  private func loadCachedHistory() {
    guard let data = defaults.data(forKey: Self.historyKey) else { return }
    history =
      (try? JSONDecoder().decode(
        [AppleIntelligenceAvailabilityReport.HistoryEntry].self, from: data)) ?? []
  }

  // MARK: - Telemetry

  /// Metadata only (statuses, reasons, counters); never user content.
  private static func log(_ message: String) {
    Task { await AppLogger.shared.log(message, level: .info, category: "AIAvailability") }
  }

  fileprivate static func recordCompleted(
    _ report: AppleIntelligenceAvailabilityReport, trigger: String
  ) {
    SentryBreadcrumb.attachAIDiagnostics(report)
    emitPerGateBreadcrumbs(report: report, trigger: trigger)
    TelemetryService.shared.aiDiagnosticsRunCompleted(report: report, trigger: trigger)
  }

  private static func emitPerGateBreadcrumbs(
    report: AppleIntelligenceAvailabilityReport, trigger: String
  ) {
    for (name, result) in report.gates.allGates {
      var data: [String: Any] = [
        "status": result.status.rawValue,
        "summary": result.summary,
        "trigger": trigger,
      ]
      if let ms = result.durationMs { data["duration_ms"] = ms }
      if !result.reasons.isEmpty { data["reasons"] = result.reasons.map(\.rawValue) }
      SentryBreadcrumb.add(
        stage: "ai_gate_\(name.lowercased().replacingOccurrences(of: " ", with: "_"))",
        message: "\(name): \(result.status.rawValue)",
        data: data
      )
    }
  }
}

/// What the coordinator's checks and automatic repair read and run (#3897). Production uses
/// the defaults; tests replace them to count diagnostics starts.
struct AppleAvailabilityRepairDependencies {
  /// Whether automatic repair may run now: the dictation provider is Apple Intelligence, or
  /// onboarding is not finished (its card reads the report). Default: never.
  var isRepairEligible: @MainActor () -> Bool = { false }
  /// The typed live answer, read off the main thread (the eligibility read's cold cost on the
  /// main thread is not provable-safe; see `AppLifecycleCoordinator.runDidFinishLaunching`).
  var readLiveAvailability: @Sendable () async -> AppleIntelligenceLiveAvailability = {
    await Task.detached(priority: .utility) {
      AppleIntelligenceDiagnosticsService.launchSnapshot().liveAvailability
    }.value
  }
  var runDiagnostics: @Sendable () async -> AppleIntelligenceAvailabilityReport = {
    await AppleIntelligenceDiagnosticsService.runDiagnostics()
  }
  var reportCompleted: @MainActor (AppleIntelligenceAvailabilityReport, String) -> Void = {
    AIAvailabilityCoordinator.recordCompleted($0, trigger: $1)
  }
  /// The pause between live reads while the model downloads.
  var downloadWait: @Sendable () async -> Void = {
    try? await Task.sleep(for: .seconds(30))
  }
  /// The debounce before a re-check starts.
  var debounceWait: @Sendable () async -> Void = {
    try? await Task.sleep(for: .milliseconds(500))
  }
}

/// The automatic repair's pure policy (#3897). The coordinator owns the state; these answer.
enum AppleAvailabilityRepair {
  /// Automatic diagnostics starts allowed per recovery epoch, across all automatic triggers.
  static let maxAutomaticStartsPerEpoch = 2

  /// Live reads while the model downloads: 20 x 30 s, ten minutes.
  static let maxDownloadWaits = 20

  /// Automatic repair runs only while a reader can show the report: dictation's provider is
  /// Apple Intelligence, or onboarding (whose card reads it) is not finished.
  static func isEligible(provider: LLMProvider, onboardingComplete: Bool) -> Bool {
    provider == .appleIntelligence || !onboardingComplete
  }

  /// Activation reads the live answer while the report is not available: the read is the
  /// only way a changed answer can renew an exhausted budget (a report stuck degraded).
  static func activationSamples(report: AppleIntelligenceAvailabilityReport) -> Bool {
    report.overallStatus != .available
  }

  /// What a stored report claims about the live answer, when it is a claim activation can
  /// test: switched off, or still downloading. Nil for every other report.
  static func activationClaim(
    of report: AppleIntelligenceAvailabilityReport
  ) -> AppleIntelligenceLiveAvailability? {
    guard report.overallStatus == .unavailable else { return nil }
    if report.failureReasons.contains(.appleIntelligenceDisabled) { return .disabled }
    if report.failureReasons.contains(.modelNotReady) { return .modelNotReady }
    return nil
  }

  /// Activation re-checks when the live answer is one of the three the report can be about
  /// and differs from the report's claim (including switched off -> still downloading).
  static func activationWantsCheck(
    report: AppleIntelligenceAvailabilityReport, live: AppleIntelligenceLiveAvailability
  ) -> Bool {
    guard let claim = activationClaim(of: report) else { return false }
    switch live {
    case .available, .disabled, .modelNotReady: return live != claim
    case .notEligible, .unsupported, .unknown: return false
    }
  }

  /// A successful Apple take proves the model answers; any report that is not available is
  /// then worth a re-check.
  static func polishedTakeWantsCheck(report: AppleIntelligenceAvailabilityReport) -> Bool {
    report.overallStatus != .available
  }

  /// A changed live answer starts a new recovery epoch; the first answer is only a baseline.
  static func isTransition(
    from previous: AppleIntelligenceLiveAvailability?, to current: AppleIntelligenceLiveAvailability
  ) -> Bool {
    guard let previous else { return false }
    return previous != current
  }

  static func budgetAdmits(startsThisEpoch: Int) -> Bool {
    startsThisEpoch < maxAutomaticStartsPerEpoch
  }
}
