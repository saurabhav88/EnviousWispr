import EnviousWisprCore
import EnviousWisprLocalPolish
import EnviousWisprModelDelivery
import EnviousWisprServices
import Foundation

/// #4473, #2096: moves every installed EG-1 size to the revision this app ships, at launch and
/// when Setup completes.
///
/// Each size has its OWN `EGOneUpgradeCoordinator`, which keeps that size's Cancel and decides
/// whether it owes a download at all. This type owns only the order: one size at a time, the
/// size in use first. The delivery controller runs every download it is asked for at once and
/// reserves disk for each, so asking for all of them together would slow the size in use, or
/// refuse it on a nearly full disk, for a size nobody is waiting on.
///
/// The old files are gone once a download starts, so a size whose download failed at the network
/// has no polish until it is finished. Those sizes are asked again when the network comes back,
/// and on a slow timer too: a server that refuses the Mac does not change its network path.
@MainActor
final class EGOneSizeUpgrades {
  /// One size as the composition root wired it.
  struct Install {
    let size: EGOneSize
    let registration: DeliveryRegistration
    let adapter: EGOneDeliveryAdapter
    /// The size's runtime decides whether the new files start a server.
    let activate: @MainActor () -> Void
  }

  private let sizes: [(install: Install, coordinator: EGOneUpgradeCoordinator)]
  private let sizeInUse: @MainActor () -> EGOneSize
  private let sleep: @Sendable (Duration) async throws -> Void

  /// The waits between retries; the last one repeats.
  private static let retryDelays: [Duration] = [
    .seconds(60), .seconds(5 * 60), .seconds(15 * 60), .seconds(30 * 60),
  ]
  /// The pass running now. There is never a second one.
  private var pass: Task<Void, Never>?
  private var nextRetry: Task<Void, Never>?
  private var retriesScheduled = 0

  init(
    installs: [Install], appSupportDirectory: URL, settings: SettingsManager,
    defaults: UserDefaults? = nil,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.sleep = sleep
    sizes = installs.map { install in
      let coordinator = EGOneUpgradeCoordinator(
        adapter: install.adapter,
        appSupportDirectory: appSupportDirectory,
        identity: install.registration.manifest.identity,
        installDirectory: install.registration.installDirectory,
        isOnboardingComplete: { [weak settings] in settings?.onboardingState == .completed },
        defaults: defaults,
        // Only the full size was ever shipped as the single file (#1386).
        trustedArtifact: install.size == .full
          ? EGOneUpgradeCoordinator.shippedLegacyArtifact : nil)
      // `selected_provider` attaches here (settings in scope); the coordinator stays
      // provider-ignorant.
      coordinator.onEvent = EGOneTelemetryBridge.upgradeHandler(
        size: install.size,
        selectedProvider: { [weak settings] in settings?.llmProvider == .egOne })
      return (install, coordinator)
    }
    sizeInUse = { [weak settings] in settings?.preferredEGOneSize ?? .full }
  }

  func runLaunch() async {
    await runPass {
      await $0.runLaunch()
      return true
    }
  }

  /// Resumes the sizes whose launch Setup turned away; the others do nothing.
  func onboardingDidComplete() async {
    await runPass { await $0.onboardingDidComplete() }
  }

  /// The network is back, or the Mac woke up on one. While a pass runs, its own end decides
  /// whether a retry is still needed, and that wait starts short again.
  func networkDidReturn() async {
    retriesScheduled = 0
    await retryFailedSizes()
  }

  private func retryFailedSizes() async {
    guard pass == nil, sizes.contains(where: \.coordinator.awaitsRetry) else { return }
    // Only new files wake the size's runtime: its check of a missing model would replace the
    // reason of a failure that now needs the user.
    await runPass {
      guard $0.awaitsRetry else { return false }
      return await $0.runLaunch()
    }
  }

  /// One pass at a time: Setup completing during the launch pass takes its turn after it.
  private func runPass(_ attempt: @escaping @MainActor (EGOneUpgradeCoordinator) async -> Bool)
    async
  {
    while let pass { await pass.value }
    nextRetry?.cancel()
    let running = Task {
      await forEachSize(attempt)
      pass = nil
      scheduleRetry()
    }
    pass = running
    await running.value
  }

  private func scheduleRetry() {
    guard sizes.contains(where: \.coordinator.awaitsRetry) else {
      retriesScheduled = 0
      return
    }
    let delay = Self.retryDelays[min(retriesScheduled, Self.retryDelays.count - 1)]
    retriesScheduled += 1
    nextRetry = Task { [weak self, sleep] in
      guard (try? await sleep(delay)) != nil else { return }
      await self?.retryFailedSizes()
    }
  }

  /// `attempt` returns whether the size's launch ran, and so whether its runtime is asked.
  private func forEachSize(_ attempt: @MainActor (EGOneUpgradeCoordinator) async -> Bool) async {
    var waiting = sizes
    while !waiting.isEmpty {
      // Read again for each turn: the user can change size while another one downloads.
      let inUse = sizeInUse()
      let next = waiting.remove(at: waiting.firstIndex { $0.install.size == inUse } ?? 0)
      if await attempt(next.coordinator) { next.install.activate() }
    }
  }
}
