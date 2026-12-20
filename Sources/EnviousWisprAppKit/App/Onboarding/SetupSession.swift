import EnviousWisprServices
import Foundation

/// The app's lazy Setup workflow. Window attachment and visits may end while the flow and its
/// downloads continue. Only the coordinator writes flow choices and checkpoints.
@MainActor
final class SetupSession {
  struct Components {
    let coordinator: OnboardingCoordinator
    let runtime: OnboardingRuntime
    /// Setup telemetry, attached to the runtime and mounted screen model.
    var telemetry: OnboardingTelemetryObserver? = nil
    /// The owners' download phase for the current picks, read for `status` only (I1).
    var downloadPhases: ((OnboardingChoices) -> (
      speech: OnboardingDownloadPhase?, polish: OnboardingDownloadPhase?
    ))? = nil
    /// Live owners used by the Setup screens.
    var screenSources = SetupScreenSources()
    /// Brings the app forward when the Setup screens show (`ApplicationActivating`, the
    /// desktop-effects owner); nil leaves activation alone (tests).
    var activateApp: (@MainActor () -> Void)? = nil
    /// Downloads and Getting ready's typed picture from the live owners (D4a, M83).
    var downloadsPresentation: (@MainActor () -> OnboardingDownloadsPresentation)? = nil
    /// Asks each speech engine's owner, read-only, whether it is installed (the same
    /// `speechInstalled` query Setup's readiness uses), so the catalog can answer Parakeet's
    /// upgrade-aware "installed" with no pick (I1, plan M69). Never selects or downloads.
    var resolveInstalled: (@MainActor () async -> Void)? = nil
  }

  private let makeComponents: (SetupSession) -> Components
  private let progress: OnboardingProgress?
  private let permissions: PermissionsService?
  private let everCompleted: () -> Bool
  private(set) var components: Components?
  private(set) var ownsVisit = false
  private var abandonTask: (id: UUID, task: Task<Void, Never>)?
  private var cancelledAbandonTasks: [UUID: Task<Void, Never>] = [:]
  private var pendingAbandonFlush: (() -> Void)?
  /// #5503: AppKit committed an automatic Accessibility repair restart, so the quit that follows
  /// is the app's own and the person comes back to Setup. In memory only: the next launch never
  /// inherits it.
  private var repairRestartCommitted = false
  let presenter = SetupWindowPresenter()
  var onCompleted: (() -> Void)?
  var onProgrammaticDismissal: (() -> Void)?
  #if DEBUG
    var onDebugEnd: (() -> Void)?
  #endif

  init(
    progress: OnboardingProgress? = nil, permissions: PermissionsService? = nil,
    everCompleted: @escaping () -> Bool = { false },
    makeComponents: @escaping (SetupSession) -> Components
  ) {
    self.progress = progress
    self.permissions = permissions
    self.everCompleted = everCompleted
    self.makeComponents = makeComponents
    presenter.onClose = { [weak self] in self?.endVisit(reason: "window_closed") }
  }

  @discardableResult
  func begin() -> Bool {
    let components = ensureComponents()
    guard components.coordinator.begin() else { return false }
    #if DEBUG
      if onDebugEnd != nil { beginVisit() }
    #endif
    components.runtime.start()
    return true
  }

  func reset() {
    let components = ensureComponents()
    components.screenSources.filmPlayback?.clear()
    components.screenSources.practiceProgress?.reset()
    if components.runtime.isRunning {
      components.runtime.reset()
    } else {
      components.coordinator.reset()
      components.runtime.start()
    }
    #if DEBUG
      if onDebugEnd != nil { beginVisit() }
    #endif
  }

  func present() {
    guard let components, components.coordinator.isActive else { return }
    // #4845: a window opened (not a refocus) starts a new Skip ahead visit.
    if !presenter.isVisible { components.runtime.beginOfferVisit() }
    components.runtime.offerIsOnScreen = { [weak presenter] in presenter?.windowIsOnScreen ?? false }
    presenter.onVisibilityChanged = { [weak runtime = components.runtime] in
      runtime?.offerVisibilityChanged()
    }
    beginVisit()
    var sources = components.screenSources
    let runtime = components.runtime
    let coordinator = components.coordinator
    sources.recheckAppleIntelligence = { [weak runtime] in runtime?.recheckAppleIntelligence() }
    sources.downloads = components.downloadsPresentation
    sources.closeSetup = { [weak self] in self?.closeWindow() }
    sources.downloadActions = SetupDownloadActions(
      retryDownloads: { [weak coordinator] in coordinator?.retryDownloads() },
      cancelDownloads: { [weak coordinator] in coordinator?.cancelDownloads() },
      retryWarmup: { [weak coordinator] in coordinator?.retryWarmup() },
      retryPolish: { [weak coordinator] in coordinator?.retryPolish() })
    sources.skipAhead = SetupSkipAheadSources(
      offer: { [weak runtime, weak coordinator] in
        guard let runtime, let coordinator else { return .hidden }
        // The estimate shows in the subtitle whether or not the offer does. The offer shows only
        // for the pick it was earned for; a pick change hides it until the runtime re-decides.
        let pick = runtime.skipOfferPick
        let current = pick != nil && pick == coordinator.state.choices.polish
        return SetupSkipAheadOffer(
          form: current ? runtime.skipOffer : .hidden, visit: runtime.offerVisit,
          pick: current ? pick : nil, secondsLeft: runtime.secondsLeft)
      },
      skip: { [weak runtime] visit, pick in
        Task { @MainActor in _ = await runtime?.skipAhead(visit: visit, pick: pick) }
      },
      keepWaiting: { [weak runtime] visit, pick in runtime?.keepWaiting(visit: visit, pick: pick) })
    sources.practiceDelivered = { [weak coordinator] in coordinator?.noteVerifiedPracticeDelivery() }
    presenter.show(
      coordinator: coordinator, telemetry: components.telemetry, sources: sources,
      activateApp: components.activateApp,
      downloadsVisible: { [weak runtime] in runtime?.setDownloadsScreenVisible($0) })
  }

  private func closeWindow() {
    presenter.dismiss()
    endVisit(reason: "window_closed")
    onProgrammaticDismissal?()
  }

  func stop(reason: String) {
    if reason == "app_quit" {
      flushPendingAbandon()
    }
    if let components, components.runtime.isRunning || components.coordinator.isActive {
      components.runtime.quit()
    }
    endVisit(reason: reason)
    let wasVisible = presenter.isVisible
    releasePresentation()
    if wasVisible, reason != "app_quit" { onProgrammaticDismissal?() }
    #if DEBUG
      onDebugEnd?()
    #endif
  }

  func complete() {
    components?.runtime.stop()
    if ownsVisit { progress?.markCompleted() }
    ownsVisit = false
    releasePresentation()
    #if DEBUG
      onDebugEnd?()
    #endif
    onCompleted?()
  }

  private func releasePresentation() {
    presenter.dismiss()
    components?.screenSources.practiceProgress?.reset()
  }

  /// #5503: called only from the repair restart's termination commit, which runs inside AppKit's
  /// termination callback once the quit is final. A waiting, refused or cancelled restart never
  /// calls it, so a later quit by the person is still counted.
  func noteRepairRestartCommitted() {
    repairRestartCommitted = true
  }

  /// #4923: before a limited repair restart quits, the coordinator saves Setup on Permissions,
  /// running or dormant (no window, no download). Completed Setup writes nothing.
  func saveForLimitedRestart() {
    ensureComponents().coordinator.saveForLimitedRestart()
  }

  private func ensureComponents() -> Components {
    if let components { return components }
    let built = makeComponents(self)
    components = built
    return built
  }

  private func beginVisit() {
    flushPendingAbandon()
    guard let progress, !ownsVisit, !progress.isInFlight else { return }
    progress.begin(source: everCompleted() ? "diagnostics_restart" : "first_run")
    ownsVisit = true
  }

  func settleAbandonTelemetry() async {
    let pending = Array(cancelledAbandonTasks.values) + (abandonTask.map { [$0.task] } ?? [])
    for task in pending {
      await task.value
    }
  }

  private func flushPendingAbandon() {
    if let active = abandonTask {
      active.task.cancel()
      cancelledAbandonTasks[active.id] = active.task
    }
    abandonTask = nil
    let flush = pendingAbandonFlush
    pendingAbandonFlush = nil
    flush?()
  }

  private func cachedMicStatusString() -> String {
    guard let permissions, permissions.resolvedMicrophoneStatus != nil else { return "unknown" }
    return permissions.microphoneStatusString
  }

  private func cachedAccessibilityStatusString() -> String {
    switch permissions?.resolvedAccessibilityGranted {
    case true?: "granted"
    case false?: "denied"
    case nil: "unknown"
    }
  }

  private func endVisit(reason: String) {
    // #4845: the Skip ahead offer ends with the window, whoever owns the telemetry visit.
    components?.runtime.endOfferVisit()
    guard ownsVisit else { return }
    // Telemetry observer gates `visitEnded()` on `SetupSession.ownsVisit`, so finalize it BEFORE
    // relinquishing ownership (`#4973` PR 2B R1).
    components?.telemetry?.visitEnded()
    ownsVisit = false
    guard let progress, let snapshot = progress.takeAbandonIfInFlight() else { return }
    let micStatus = cachedMicStatusString()
    let skipAhead = components?.coordinator.skipAheadVisitSummary()

    #if DEBUG
      let simulatedAX = permissions?.simulated?.accessibility
    #else
      let simulatedAX: Bool? = nil
    #endif

    flushPendingAbandon()
    // #5503: the app's own repair restart is not an abandonment. The visit is consumed and its
    // choices were sent above; a close already waiting for its Accessibility read was flushed.
    if reason == "app_quit", repairRestartCommitted { return }
    if let simulatedAX {
      progress.emitAbandonSnapshot(
        snapshot, reason: reason, micStatus: micStatus,
        accessibilityStatus: simulatedAX ? "granted" : "denied", skipAhead: skipAhead)
      return
    }
    if reason == "app_quit" || permissions == nil {
      progress.emitAbandonSnapshot(
        snapshot, reason: reason, micStatus: micStatus,
        accessibilityStatus: cachedAccessibilityStatusString(), skipAhead: skipAhead)
      return
    }
    guard let permissions else { return }
    pendingAbandonFlush = { [weak progress, weak permissions] in
      let fallbackAX: String =
        switch permissions?.resolvedAccessibilityGranted {
        case true?: "granted"
        case false?: "denied"
        case nil: "unknown"
        }
      progress?.emitAbandonSnapshot(
        snapshot, reason: reason, micStatus: micStatus,
        accessibilityStatus: fallbackAX, skipAhead: skipAhead)
    }
    let taskID = UUID()
    let task = Task { @MainActor [weak self, weak progress] in
      defer {
        self?.cancelledAbandonTasks.removeValue(forKey: taskID)
        if self?.abandonTask?.id == taskID {
          self?.abandonTask = nil
        }
      }
      let outcome = await permissions.liveAccessibilityGranted(deadline: .now + .seconds(2))
      guard !Task.isCancelled else { return }
      self?.pendingAbandonFlush = nil
      let axStatus: String =
        switch outcome {
        case .value(true): "granted"
        case .value(false): "denied"
        case .unavailable, .cancelled: "unknown"
        }
      progress?.emitAbandonSnapshot(
        snapshot, reason: reason, micStatus: micStatus,
        accessibilityStatus: axStatus, skipAhead: skipAhead)
    }
    abandonTask = (taskID, task)
  }
}
