import EnviousWisprCore
import Foundation
import UserNotifications

/// #1019 — narrow seam over the local-notification mechanics so
/// `UpdateCoordinator` can own the *policy* (when to fire, once-per-version,
/// install guard) while the `UNUserNotificationCenter` *mechanics* (permission
/// request, posting, tap delegate) stay injectable and out of unit tests.
@MainActor
protocol UpdateNotifying: AnyObject {
  /// Invoked when the user taps the notification (or its Install action).
  /// `UpdateCoordinator` sets this and routes it through the active-dictation
  /// guard before triggering an install.
  var onInstallTapped: (() -> Void)? { get set }

  /// Version-aware notification tap callback carrying the offered displayVersion
  /// extracted from the notification request identifier (`""` when unrecognized).
  var onInstallVersionTapped: ((String?) -> Void)? { get set }

  /// Lazily request authorization (first time only) and post a single
  /// "update ready" notification. A no-op if the user denied permission.
  func post(displayVersion: String)

  /// #1029: register the tap delegate + category eagerly at launch, independent
  /// of posting. The app calls this once on launch so a tap on an
  /// already-delivered notification (or a cold launch *from* the notification)
  /// always routes, even when `post` is suppressed by the once-per-version guard.
  func activateTapRouting()
}

extension UpdateNotifying {
  var onInstallVersionTapped: ((String?) -> Void)? {
    get { nil }
    set {}
  }
}

/// Production `UNUserNotificationCenter` implementation. Construction is inert
/// (no `UNUserNotificationCenter.current()` touch) so unit tests that build an
/// `UpdateCoordinator` with the default notifier never reach into the
/// notification subsystem — only `post(displayVersion:)` does, and that path is
/// exercised only in the running app / Live UAT.
@MainActor
final class UpdateNotificationPresenter: NSObject, UpdateNotifying {
  var onInstallTapped: (() -> Void)?
  var onInstallVersionTapped: ((String?) -> Void)?

  /// Category + action identifiers for the "Install" affordance on the banner.
  nonisolated private static let categoryIdentifier = "com.enviouswispr.updateReady"
  private static let installActionIdentifier = "com.enviouswispr.updateReady.install"

  nonisolated static func offeredDisplayVersion(fromRequestIdentifier identifier: String) -> String {
    let prefix = "\(categoryIdentifier)."
    guard identifier.hasPrefix(prefix) else { return "" }
    return String(identifier.dropFirst(prefix.count))
  }

  private var delegateInstalled = false

  func post(displayVersion: String) {
    let center = UNUserNotificationCenter.current()
    installDelegateIfNeeded(center)
    // `requestAuthorization` is idempotent: after the user's first decision it
    // returns the existing grant without re-prompting. So this both lazily
    // requests permission the first time and gates on it thereafter. The
    // completion captures only Sendable values (`self`, `displayVersion`) — it
    // does NOT capture `center`, which is non-Sendable and would otherwise race.
    center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
      guard granted else { return }  // denied → limb degrades silently
      Task { @MainActor in self.deliver(displayVersion: displayVersion) }
    }
  }

  /// #3142: the notification body, from the app's String Catalog (Bundle.main).
  /// Internal so `UpdateNotificationCopyTests` exercises the exact expression
  /// `deliver` uses; `bundle` exists only so a test can inject a localized table.
  /// No em/en-dashes in user-facing copy (brand rule).
  static func body(displayVersion: String, bundle: Bundle = .main) -> String {
    String(
      localized: "notification.update.ready.body",
      defaultValue: "Version \(displayVersion) is ready. Click to install.",
      bundle: bundle
    )
  }

  /// The banner's Install button. Its title is translated (#3142); its identifier is not. Internal
  /// so a test pins both without touching the notification center.
  static func makeInstallAction() -> UNNotificationAction {
    UNNotificationAction(
      identifier: installActionIdentifier,
      title: String(
        localized: "notification.update.install",
        defaultValue: "Install",
        comment: "Update notification: the button that installs the new version."),
      options: [.foreground]
    )
  }

  private func deliver(displayVersion: String) {
    let content = UNMutableNotificationContent()
    content.title = AppConstants.appName
    content.body = Self.body(displayVersion: displayVersion)
    content.sound = nil
    content.categoryIdentifier = Self.categoryIdentifier

    let request = UNNotificationRequest(
      identifier: "\(Self.categoryIdentifier).\(displayVersion)",
      content: content,
      trigger: nil
    )
    UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
  }

  /// #1029: eager tap-routing activation. Touches `UNUserNotificationCenter`
  /// only when called (from the running app at launch), never at construction —
  /// so unit tests building an `UpdateCoordinator` with the default notifier stay
  /// inert. Idempotent via `installDelegateIfNeeded`'s `delegateInstalled` guard,
  /// so a later `post(...)` (or a repeat activation) is a no-op.
  func activateTapRouting() {
    installDelegateIfNeeded(UNUserNotificationCenter.current())
  }

  private func installDelegateIfNeeded(_ center: UNUserNotificationCenter) {
    guard !delegateInstalled else { return }
    delegateInstalled = true
    let installAction = Self.makeInstallAction()
    let category = UNNotificationCategory(
      identifier: Self.categoryIdentifier,
      actions: [installAction],
      intentIdentifiers: [],
      options: []
    )
    center.setNotificationCategories([category])
    center.delegate = self
  }
}

// MARK: - UNUserNotificationCenterDelegate

extension UpdateNotificationPresenter: UNUserNotificationCenterDelegate {
  /// Surface the banner even when the app is foregrounded.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    completionHandler([.banner])
  }

  /// Tap (body or Install action) → route through the install handler, which
  /// `UpdateCoordinator` guards on active dictation and version identity.
  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    let offeredVersion = Self.offeredDisplayVersion(
      fromRequestIdentifier: response.notification.request.identifier
    )
    Task { @MainActor [weak self] in
      guard let self else { return }
      if let onInstallVersionTapped = self.onInstallVersionTapped {
        onInstallVersionTapped(offeredVersion)
      } else {
        self.onInstallTapped?()
      }
    }
    completionHandler()
  }
}
