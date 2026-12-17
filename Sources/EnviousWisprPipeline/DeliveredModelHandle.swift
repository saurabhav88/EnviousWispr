import EnviousWisprCore
import EnviousWisprModelDelivery
import Foundation

/// Pipeline-side handle for one delivery-managed model whose transfer does
/// not use Parakeet's `ProgressFile` bridge: the multilingual Whisper engine
/// (#1386 PR-2), the Live Preview model (#2108) and the correction judge (#996
/// phase D) all hold one. The ONE object their wiring talks to. A THIN facade over the shared
/// `ModelDeliveryController` — it owns the D5 kill-switch read for the
/// registration's family and forwards the controller calls; it holds NO
/// durable state. Built once by `ModelDeliveryHome` beside the shared
/// controller, one per registration.
///
/// Unlike `ParakeetDeliveryHandle` this handle does NOT bridge to the shared
/// `ProgressFile`: each model's download progress surfaces in its own settings
/// row via the injected delivery-state projection (§3d), not the cold-press
/// wedge-guard channel that watches the SELECTED engine's warm-up.
///
/// Was `WhisperKitDeliveryHandle` until #996 phase D; the only WhisperKit-shaped
/// line was the kill-switch family, which now comes from the registration.
@MainActor
public final class DeliveredModelHandle {
  private let controller: ModelDeliveryController
  private let registration: DeliveryRegistration
  private let defaults: UserDefaults

  public init(
    controller: ModelDeliveryController, registration: DeliveryRegistration,
    defaults: UserDefaults? = nil
  ) {
    self.controller = controller
    self.registration = registration
    self.defaults = defaults ?? SettingsDefaults.store
  }

  /// Register a delivery-state observer scoped to THIS family — the injected
  /// projection (§3d) that maps `DeliveryState` into the ASR-local setup state.
  ///
  /// Sequenced (Codex 2b-r4 P2): each update re-hops to MainActor in its own
  /// task, whose execution order is not guaranteed — a delayed `.downloading`
  /// could overwrite a later `.admitted` and leave Settings reporting a
  /// finished model as unavailable. Mint in the observer (publish order on the
  /// controller actor), drop stale applications on MainActor — the same
  /// contract `ModelDeliveryHome` applies to the other families.
  public func observeState(_ handler: @escaping @MainActor @Sendable (DeliveryState) -> Void) {
    let identity = registration.manifest.identity
    let sequencer = DeliveryStateSequencer()
    let gate = AppliedStateGate()
    Task {
      await controller.addStateObserver { [identity] observedIdentity, state in
        guard observedIdentity == identity else { return }
        let seq = sequencer.next()
        Task { @MainActor in
          guard gate.admit(seq) else { return }
          handler(state)
        }
      }
    }
  }

  /// The D5 kill-switch for THIS registration's family, read fresh per
  /// attempt (relaunch-free legacy fallback). Two registrations in one family
  /// (the Whisper pair) share one flag on purpose.
  public func isEnabled() -> Bool {
    let family = registration.manifest.identity.family
    return defaults.object(forKey: DeliveryFlags.key("enabled", family: family)) as? Bool ?? true
  }

  /// Whether the owned cache is currently admitted (marker fast path, no fetch).
  public func isAdmitted() async -> Bool {
    await controller.isAdmitted(registration)
  }

  /// Adopt an already-complete owned cache WITHOUT fetching (launch / settings
  /// open) — never starts a multi-GB download behind the user's back.
  public func adoptIfPresent() async -> Bool {
    await controller.admitIfComplete(registration)
  }

  /// #5414: the launch read: admits a complete cache an app update left with an old marker, never
  /// fetches and never brings back a removed model (`readmitMarkedCache`).
  public func isAdmittedAtLaunch() async -> Bool {
    guard isEnabled() else { return await isAdmitted() }
    return await controller.readmitMarkedCache(registration)
  }

  /// The download door: fetches the pinned source into the owned folder. Callers own whether a
  /// download may start: a user's press, or an automatic start the delivery contract names. For
  /// the Finished calls speaker model the founder said "Yes to auto update." (2026-11-25, #4936,
  /// contract §5d; `SpeakerFinalFetchPolicy`).
  public func ensureAvailable() async -> ModelDeliveryController.DeliveryOutcome {
    await controller.ensureModelAvailable(registration)
  }

  /// No `repair()` here, unlike the Parakeet and EG-1 handles (#1386 PR-2, Codex
  /// code-diff r6). The shared primitive re-fetches what it could not verify, and
  /// a download of one of these models starts only by the user's choice (#1339) or by a
  /// named automatic start (contract §5b, §5d; the fetch policies). A load that fails is
  /// neither. Not an omission to fix later: the absence IS the policy.

  /// User Cancel during the download — cooperative; resolves after the live
  /// attempt fully drains.
  public func cancelActiveFetch() async {
    _ = await controller.cancel(registration.manifest.identity)
  }

  /// 2c: resumable partials on disk (the paused-row truth).
  public func hasStagedPartials() async -> Bool {
    await controller.hasStagedPartials(registration)
  }

  /// #5414: bytes of this model remain on disk although it is not installed (a removal or
  /// download that stopped part way), so Remove a model offers to delete them.
  public func hasLeftoverBytes() async -> Bool {
    await controller.hasLeftoverBytes(registration)
  }

  /// 2c: the user's explicit Remove — marker + files + staging via the shared
  /// primitive. Kill-switch gated like every delivery mutation (EG-1 §16.6
  /// precedent: the flag stands down the WHOLE delivery layer, deletions
  /// included).
  public func remove() async -> Bool {
    guard isEnabled() else { return false }
    if case .removed = await controller.remove(registration) { return true }
    return false
  }

}

/// MainActor-serialized "apply only if newer" gate for the sequenced state
/// projection above (and `ParakeetDeliveryHandle.observeState`, #3546).
@MainActor final class AppliedStateGate {
  private var last: UInt64 = 0

  func admit(_ seq: UInt64) -> Bool {
    guard seq > last else { return false }
    last = seq
    return true
  }
}
