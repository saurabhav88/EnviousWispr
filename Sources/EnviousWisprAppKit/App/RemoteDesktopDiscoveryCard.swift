import EnviousWisprCore
import Foundation

/// Copy owner for the remote desktop paste discovery card (#5073).
///
/// Read by both the floating card (`OverlayRootView`) and the menu bar menu (`OverlayCardMenu`),
/// so the two surfaces never drift apart. Plain English, no em or en dashes.
enum RemoteDesktopDiscoveryCopy {
  static func title(appName: String) -> String {
    let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      return String(
        localized: "Copied for remote desktop",
        comment:
          "Remote desktop paste discovery card: fallback title when the remote desktop app name is unavailable."
      )
    }
    return String(
      localized: "Copied for \(trimmed)",
      comment:
        "Remote desktop paste discovery card: title when EnviousWispr copied text for a recognized remote desktop or virtual machine app."
    )
  }

  static var line: String {
    String(
      localized:
        "EnviousWispr copies instead of pasting in remote desktop apps by default. You can try experimental auto-paste in Settings.",
      comment:
        "Remote desktop paste discovery card: body explaining that copying is the default in remote desktop apps and auto-paste is available as an experimental option in Settings."
    )
  }

  static var openSettingsLabel: String {
    String(
      localized: "Open Settings",
      comment: "Button label to open Settings.")
  }

  static var dontShowAgainLabel: String {
    String(
      localized: "Don't show again",
      comment:
        "Remote desktop paste discovery card: button label to permanently mute the discovery card."
    )
  }
}

/// Frozen presentation model for one remote desktop discovery card (#5073).
struct RemoteDesktopDiscoveryCardModel: Hashable, Sendable {
  let title: String
  let line: String

  init(appName: String) {
    self.title = RemoteDesktopDiscoveryCopy.title(appName: appName)
    self.line = RemoteDesktopDiscoveryCopy.line
  }

  /// What VoiceOver reads when the card appears: the title and body it shows.
  var announcement: String { "\(title). \(line)" }
}

/// Presents the once-per-launch remote desktop paste discovery card (#5073) when a user dictates
/// into a recognized third-party remote desktop app while `remoteDesktopPasteMode == .off`.
///
/// Ownership matches `PolishSetupCardPresenter`: a request the overlay admitted but has not yet
/// rendered is PENDING; once rendered it is CURRENT. Only a rendered card (`.presented`) spends
/// the once-per-launch allowance. "Don't show again" persists per-build in `UserDefaults.standard`
/// so local dev builds never mute production.
@MainActor
final class RemoteDesktopDiscoveryPresenter {
  /// Stored on `UserDefaults.standard` (per-build domain) so dev testing never mutes production.
  static let dismissedDefaultsKey = "remoteDesktopPasteDiscoveryDismissed"

  enum Answer {
    case openSettings
    case dontShowAgain
  }

  private let overlay: any OverlayPresenting
  private let isEligibleSettingState: @MainActor () -> Bool
  private let openSettings: @MainActor () -> Void
  private let defaults: UserDefaults
  private let log: @MainActor (String) -> Void

  private var shownThisLaunch = false
  private var pending:
    (
      attempt: UInt64, model: RemoteDesktopDiscoveryCardModel, receipt: PillReceipt?,
      fallbackToCompactNotice: @MainActor () -> Void
    )?
  private var current: (attempt: UInt64, model: RemoteDesktopDiscoveryCardModel, receipt: PillReceipt)?
  private var attempts: UInt64 = 0
  private var reconciling = false

  init(
    overlay: any OverlayPresenting,
    isEligibleSettingState: @escaping @MainActor () -> Bool,
    openSettings: @escaping @MainActor () -> Void,
    defaults: UserDefaults = .standard,
    log: @escaping @MainActor (String) -> Void = RemoteDesktopDiscoveryPresenter.appLog
  ) {
    self.overlay = overlay
    self.isEligibleSettingState = isEligibleSettingState
    self.openSettings = openSettings
    self.defaults = defaults
    self.log = log
  }

  var isPermanentlyMuted: Bool {
    defaults.bool(forKey: Self.dismissedDefaultsKey)
  }

  /// Whether a new remote desktop clipboard-only fallback may offer the card right now.
  var canOffer: Bool {
    reconcile()
    return isEligibleSettingState() && !isPermanentlyMuted && !shownThisLaunch
      && pending == nil && current == nil
  }

  /// Offer the discovery card for `appName`. Returns `true` when the card was admitted (rendered
  /// synchronously or pending its deferred first render); returns `false` when suppressed or
  /// refused synchronously so the caller falls back immediately to the compact
  /// `"Copied. Paste it yourself."` pill. When a deferred presentation later fails to render or is
  /// withdrawn by a setting change while this completion still owns the overlay,
  /// `fallbackToCompactNotice` runs once so the user still gets copy confirmation.
  @discardableResult
  func offer(
    appName: String,
    fallbackToCompactNotice: @escaping @MainActor () -> Void = {}
  ) -> Bool {
    guard canOffer else { return false }
    let model = RemoteDesktopDiscoveryCardModel(appName: appName)
    attempts &+= 1
    let attempt = attempts
    var isSynchronousCall = true
    var settled = false
    // Flipped inside `OverlayDirector.finishRender`'s pre-render check, which runs ONLY when this
    // queued presentation still owned the slot at first render. Explicit `dismissCurrent(.silent)`
    // and supersession never invoke `isStillWanted`, so deferred `.notPresented` only restores the
    // compact fallback pill for host refusal or pre-render ineligibility.
    var reachedFirstRender = false
    let admitted = overlay.present(
      .remoteDesktopDiscovery(
        model: model,
        isStillWanted: { [weak self] in
          reachedFirstRender = true
          guard let self else { return false }
          return self.isEligibleSettingState() && !self.isPermanentlyMuted && !self.shownThisLaunch
        },
        onOpenSettings: { [weak self] in self?.answer(.openSettings, attempt: attempt) },
        onDontShowAgain: { [weak self] in self?.answer(.dontShowAgain, attempt: attempt) },
        onExpire: { [weak self] in self?.expire(attempt: attempt) }),
      onResult: { [weak self] result in
        guard settled == false else { return }
        settled = true
        self?.settle(
          result, attempt: attempt, model: model, isSynchronous: isSynchronousCall,
          reachedFirstRender: reachedFirstRender,
          fallbackToCompactNotice: fallbackToCompactNotice)
      })
    isSynchronousCall = false
    if !settled {
      pending = (attempt, model, admitted, fallbackToCompactNotice)
      log("card admitted, waiting for its first render")
    }
    return current?.attempt == attempt || pending?.attempt == attempt
  }

  private func settle(
    _ result: PillPresentationResult,
    attempt: UInt64,
    model: RemoteDesktopDiscoveryCardModel,
    isSynchronous: Bool,
    reachedFirstRender: Bool,
    fallbackToCompactNotice: @MainActor () -> Void
  ) {
    if pending?.attempt == attempt { pending = nil }
    guard attempt == attempts else {
      if case .presented(let receipt) = result { overlay.dismissIfCurrent(receipt) }
      return
    }
    guard case .presented(let receipt) = result else {
      log("card refused by the overlay; the launch allowance is kept")
      // On synchronous refusal, `offer` returns `false` and the caller presents the compact pill.
      // On deferred refusal, restore the compact pill only when this attempt actually reached
      // first render (host refusal or pre-render ineligibility) and the slot is now empty — never
      // after an explicit dismissal or supersession.
      if !isSynchronous, reachedFirstRender, overlay.featureSlotIsAvailable {
        fallbackToCompactNotice()
      }
      return
    }
    guard isEligibleSettingState(), !isPermanentlyMuted, !shownThisLaunch else {
      let stillOwned = overlay.isCurrent(receipt)
      overlay.dismissIfCurrent(receipt)
      log("card withdrawn at first render: no longer eligible")
      // Redundant for OverlayDirector: reChecksOwnerBeforeRender runs isStillWanted before render
      // and enters the .notPresented fallback branch above.
      if !isSynchronous, stillOwned {
        fallbackToCompactNotice()
      }
      return
    }
    shownThisLaunch = true
    current = (attempt, model, receipt)
    log("card shown")
  }

  private func answer(_ answer: Answer, attempt: UInt64) {
    reconcile()
    guard let shown = current, shown.attempt == attempt else { return }
    current = nil
    overlay.dismissIfCurrent(shown.receipt)
    switch answer {
    case .openSettings:
      openSettings()
    case .dontShowAgain:
      defaults.set(true, forKey: Self.dismissedDefaultsKey)
    }
  }

  private func expire(attempt: UInt64) {
    if current?.attempt == attempt {
      current = nil
    }
  }

  /// Withdraw any pending or visible card if settings changed away from the eligible state or if
  /// the overlay already moved on.
  func reconcile() {
    guard !reconciling else { return }
    reconciling = true
    defer { reconciling = false }
    let stillEligible = isEligibleSettingState() && !isPermanentlyMuted
    if let waiting = pending, !stillEligible {
      pending = nil
      attempts &+= 1
      let stillOwned = waiting.receipt.map { overlay.isCurrent($0) } ?? false
      if let receipt = waiting.receipt { overlay.dismissIfCurrent(receipt) }
      log("pending card cancelled: no longer eligible")
      if stillOwned {
        waiting.fallbackToCompactNotice()
      }
    }
    if let shown = current {
      if !overlay.isCurrent(shown.receipt) {
        current = nil
      } else if !stillEligible {
        current = nil
        overlay.dismissIfCurrent(shown.receipt)
        log("shown card withdrawn: no longer eligible")
      }
    }
  }

  /// Called when a new recording starts or on teardown: cancels any pending card without spending
  /// its launch allowance and releases any currently shown card.
  func stop() {
    attempts &+= 1
    if let waiting = pending, let receipt = waiting.receipt { overlay.dismissIfCurrent(receipt) }
    if let shown = current { overlay.dismissIfCurrent(shown.receipt) }
    pending = nil
    current = nil
  }

  #if DEBUG
    var isPendingForTesting: Bool { pending != nil }
    var isShowingForTesting: Bool { current != nil }
    var hasShownThisLaunchForTesting: Bool { shownThisLaunch }
  #endif

  static func appLog(_ message: String) {
    Task {
      await AppLogger.shared.log(
        "remote desktop discovery card: \(message)", level: .info, category: "Paste")
    }
  }
}

/// Late-binding holder so `settings.onChange` in `WisprBootstrapper` can reach the presenter after
/// the overlay and navigation coordinators are constructed.
@MainActor
final class RemoteDesktopDiscoveryPresenterHolder {
  weak var presenter: RemoteDesktopDiscoveryPresenter?
}
