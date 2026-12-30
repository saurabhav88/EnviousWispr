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

  init(
    installs: [Install], appSupportDirectory: URL, settings: SettingsManager,
    defaults: UserDefaults? = nil
  ) {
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
    await forEachSize {
      await $0.runLaunch()
      return true
    }
  }

  /// Resumes the sizes whose launch Setup turned away; the others do nothing.
  func onboardingDidComplete() async {
    await forEachSize { await $0.onboardingDidComplete() }
  }

  /// `attempt` returns whether the size's launch ran, and so whether its runtime is asked.
  private func forEachSize(_ attempt: (EGOneUpgradeCoordinator) async -> Bool) async {
    var waiting = sizes
    while !waiting.isEmpty {
      // Read again for each turn: the user can change size while another one downloads.
      let inUse = sizeInUse()
      let next = waiting.remove(at: waiting.firstIndex { $0.install.size == inUse } ?? 0)
      if await attempt(next.coordinator) { next.install.activate() }
    }
  }
}
