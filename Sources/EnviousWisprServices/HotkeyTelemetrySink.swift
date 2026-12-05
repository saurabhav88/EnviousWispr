import EnviousWisprCore
import Foundation

/// Telemetry Bible Phase 6 (#1175): the injection seam for hotkey/input-silence
/// telemetry. `HotkeyService` reports input facts through these closures; the
/// `.live` sink composes the emit channels, the `.noop` default keeps non-app
/// construction (tests, legacy) inert.
///
/// Why a seam (not direct `TelemetryService.shared` calls): input-path unit tests
/// inject a synchronous spy and never touch a process-global hook, and the
/// PostHog/Sentry composition lives in one place (`.live`) so `TelemetryService`
/// stays PostHog-pure and `SentryBreadcrumb` stays Sentry-pure.
///
/// Heart path: in `.live` the `pressed` write is DEFERRED off the input turn via
/// `DispatchQueue.main.async` so a per-press PostHog sync-write never delays the
/// recording callback. `registrationFailed` is synchronous — it fires off the
/// latency-critical press path and we want the rare failure durable.
public struct HotkeyTelemetrySink: Sendable {
  /// A hotkey registration failed. `osStatus` is the Carbon `OSStatus` (nil for
  /// the keyboard listener's event tap). An event-tap failure arrives here only
  /// while the Accessibility grant is present (#3848); without it the failure goes
  /// to `listenerAwaitingAccessibility`. All args are metadata — never key codes.
  /// `listenerStartFailure` describes this report's failing attempt when its stage is known.
  public var registrationFailed:
    @MainActor (
      _ mechanism: String, _ hotkeyKind: String, _ osStatus: Int32?, _ keyShape: String,
      _ listenerStartFailure: String?
    ) -> Void
  /// A raw accepted hotkey keydown routed to a recording action.
  ///
  /// `keyIdentity` (#1987) is the content-free class of the key that produced this
  /// press: `globe` / `right_option` / `other_modifier` / `chord`. String-typed
  /// deliberately, because this sink is `public` and `HotkeyKeyIdentity` is
  /// `package`; callers pass `.rawValue`. Never a raw key code.
  ///
  /// `windowTiming` (#3534) is `rescued` / `on_time` on a hands-free lock intent,
  /// `after_stop_timer` on a Push-to-Talk `start` or `ignored_processing` press that was
  /// physically pressed before the lone-tap stop it lost to, and nil on every other row.
  ///
  /// `recordRole` (#5109) is `"record"` or `"record_unpolished"` on recording hotkey rows, and
  /// nil on cancel / quick-add / paste-last / copy-last rows.
  public var pressed:
    @MainActor (
      _ triggerSource: String, _ inputMode: String, _ keyShape: String, _ keyIdentity: String,
      _ pressAction: String, _ windowTiming: String?, _ recordRole: String?
    ) -> Void

  /// #1631 — a recorded hands-free intent reached a publication decision.
  /// Emitted exactly once per intent; a refusal that lands before any intent was
  /// recorded produces no decision and therefore no event. `reason` is one of
  /// `published` / `start_produced_no_recording` / `not_lockable_at_publication`
  /// / `publication_unavailable`. Metadata only — no session id, no key codes.
  public var lockResolved: @MainActor (_ committed: Bool, _ reason: String) -> Void

  /// #3544 P3 — the keyboard listener had trouble; a healthy launch sends nothing. Metadata only.
  public var listenerHealth: @MainActor (HotkeyListenerHealthReport) -> Void

  /// #3848 — the keyboard listener could not install while the process lacks the Accessibility
  /// grant: an OS permission condition, not a defect of ours. `HotkeyService` decides the
  /// route; a failure with the grant present still goes to `registrationFailed`. Metadata only.
  public var listenerAwaitingAccessibility:
    @MainActor (_ hotkeyKind: String, _ keyShape: String) -> Void

  public init(
    registrationFailed: @escaping @MainActor (String, String, Int32?, String, String?) -> Void,
    pressed: @escaping @MainActor (String, String, String, String, String, String?, String?) ->
      Void,
    lockResolved: @escaping @MainActor (Bool, String) -> Void = { _, _ in },
    listenerHealth: @escaping @MainActor (HotkeyListenerHealthReport) -> Void = { _ in },
    listenerAwaitingAccessibility: @escaping @MainActor (String, String) -> Void = { _, _ in }
  ) {
    self.registrationFailed = registrationFailed
    self.pressed = pressed
    self.lockResolved = lockResolved
    self.listenerHealth = listenerHealth
    self.listenerAwaitingAccessibility = listenerAwaitingAccessibility
  }

  /// Inert sink — the default for tests and any non-app construction.
  public static let noop = HotkeyTelemetrySink(
    registrationFailed: { _, _, _, _, _ in }, pressed: { _, _, _, _, _, _, _ in },
    lockResolved: { _, _ in }, listenerHealth: { _ in }, listenerAwaitingAccessibility: { _, _ in })

  /// Production sink. Registration failure → PostHog breakdown + Sentry handled
  /// error (synchronous, durable). A listener waiting for Accessibility → the same
  /// PostHog row + a Sentry breadcrumb, never an alerting error (#3848). Press →
  /// PostHog, deferred to the next run loop so the input-press turn does zero
  /// telemetry I/O before the recording callback.
  public static let live = HotkeyTelemetrySink(
    registrationFailed: { mechanism, hotkeyKind, osStatus, keyShape, listenerStartFailure in
      TelemetryService.shared.hotkeyRegistration(
        mechanism: mechanism, hotkeyKind: hotkeyKind, osStatus: osStatus, keyShape: keyShape)
      var extra: [String: Any] = [
        "mechanism": mechanism, "hotkey_kind": hotkeyKind, "key_shape": keyShape,
      ]
      if let osStatus { extra["os_status"] = Int(osStatus) }
      var tags: [String: String] = [:]
      if mechanism == "event_tap",
        let listenerStartFailure,
        let value = KeyboardListenerStartFailure(rawValue: listenerStartFailure)?.sentryValue
      {
        tags["hotkey.listener_start_failure"] = value
      }
      SentryBreadcrumb.captureError(
        HotkeyRegistrationError(mechanism: mechanism, hotkeyKind: hotkeyKind, osStatus: osStatus),
        category: .hotkeyRegistrationFailed, stage: "input", extra: extra, tags: tags,
        // Cloud-review P3: a struct Error bridges to one stable NSError code, so
        // `structuredDescriptor` would group every registration failure into one
        // Sentry bin. Split by (mechanism, kind) — low cardinality — so a Carbon
        // toggle conflict and a dead NSEvent monitor are distinct issues.
        fingerprintDetail: "\(mechanism)/\(hotkeyKind)")
    },
    pressed: {
      triggerSource, inputMode, keyShape, keyIdentity, pressAction, windowTiming, recordRole in
      // `DispatchQueue.main.async` (NOT `Task { @MainActor }`, which may run on the
      // current cycle — gotchas-audio `dispatch-main-for-runloop-deferral`) defers
      // the PostHog enqueue-write to the next run loop so the input-press turn does
      // ZERO telemetry I/O before the recording callback. Telemetry lost to an
      // immediate quit is acceptable — heart path is sacred, this is a limb.
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          TelemetryService.shared.hotkeyPressed(
            triggerSource: triggerSource, inputMode: inputMode,
            keyShape: keyShape, keyIdentity: keyIdentity, pressAction: pressAction,
            windowTiming: windowTiming, recordRole: recordRole)
        }
      }
    },
    lockResolved: { committed, reason in
      // Same deferral as `pressed`, for the same reason: the publication decision
      // runs on the input turn and must not pay for a PostHog write.
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          TelemetryService.shared.hotkeyLockResolved(committed: committed, reason: reason)
        }
      }
    },
    listenerHealth: { report in
      // Deferred like the others: reported from listener install or teardown on main, which may
      // be a stop or resume on the input turn.
      DispatchQueue.main.async {
        MainActor.assumeIsolated { TelemetryService.shared.hotkeyListenerHealth(report) }
      }
    },
    listenerAwaitingAccessibility: { hotkeyKind, keyShape in
      // #3848: a missing Accessibility grant is an OS permission condition, not our defect
      // (founder 2026-10-17: Sentry carries our bugs; user and OS conditions are counted in
      // PostHog with Sentry context). The PostHog payload is the one
      // `registrationFailed("event_tap", ...)` sends; Sentry gets a breadcrumb, not an error.
      TelemetryService.shared.hotkeyRegistration(
        mechanism: "event_tap", hotkeyKind: hotkeyKind, osStatus: nil, keyShape: keyShape)
      SentryBreadcrumb.add(
        stage: "input", message: "Keyboard listener waiting for Accessibility",
        data: [
          "mechanism": "event_tap", "hotkey_kind": hotkeyKind, "key_shape": keyShape,
          "hotkey.failure_mode": "accessibility_not_granted",
        ])
    })
}

/// One `hotkey.listener_health` row (#3544 P3, P6).
///
/// Sent only when something happened, so a quiet launch sends none: when an installation
/// ends after the OS disabled its tap at least once (`terminal` `removed` / `disable_storm` /
/// `access_revoked` (#4532), `reason` `stop` / `suspend` / `storm` / `reinstall` /
/// `access_revoked`, with that installation's
/// `disableEpisodes` and confirmed `reenables`); when an install succeeds after failed
/// attempts (`terminal` `none`, `reason` `installed_after_failures`, episode counts 0); and when
/// shortcuts stop or suspend while installs are still failing (`terminal` `start_failed`,
/// `reason` `stop` / `suspend`, episode counts 0). Each failure episode reports once. P6 adds three
/// event-time rows, all `terminal` `none` with episode counts 0: `reason` `tap_reenabled`, at most
/// once per installation, when macOS disabled its tap and it was re-enabled (the teardown row above
/// is often produced only at quit, when its capture may not leave); `reason` `stale_key_cleared` with
/// `staleKind` `modifier` / `ordinary`, at most once per installation per kind, when a key-state
/// reading removed a key the events still held; and `reason` `secure_input_notice`, when the
/// Secure Input notice was shown (at most once per observed Secure Input period). They are sent
/// when they happen, not at teardown: a capture queued at quit is not guaranteed to leave.
/// #5234 adds one more event-time row of that shape, `reason` `unseen_key_ignored`, for the
/// listener's `KeyboardListenerIngress.Observation.unseenKeyIgnored` (at most once per
/// installation).
/// `installAttempts`, `installFailures` and `installs` are this launch's totals so far: adapter
/// install calls, the ones that returned no listener, and the ones that did. Counts and closed
/// strings only; never a key.
public struct HotkeyListenerHealthReport: Sendable, Equatable {
  public var terminal: String
  public var reason: String
  public var disableEpisodes: Int
  public var reenables: Int
  public var installAttempts: Int
  public var installFailures: Int
  public var installs: Int
  /// `modifier` or `ordinary` on a `stale_key_cleared` row; nil (omitted) on every other row.
  public var staleKind: String?

  public init(
    terminal: String, reason: String, disableEpisodes: Int, reenables: Int,
    installAttempts: Int, installFailures: Int, installs: Int, staleKind: String? = nil
  ) {
    self.terminal = terminal
    self.reason = reason
    self.disableEpisodes = disableEpisodes
    self.reenables = reenables
    self.installAttempts = installAttempts
    self.installFailures = installFailures
    self.installs = installs
    self.staleKind = staleKind
  }
}

/// The error captured to Sentry when a hotkey registration fails. Carries only
/// metadata (mechanism / kind / OSStatus) — never the key codes.
package struct HotkeyRegistrationError: Error, CustomStringConvertible {
  package let mechanism: String
  package let hotkeyKind: String
  package let osStatus: Int32?

  package init(mechanism: String, hotkeyKind: String, osStatus: Int32?) {
    self.mechanism = mechanism
    self.hotkeyKind = hotkeyKind
    self.osStatus = osStatus
  }

  package var description: String {
    let status = osStatus.map { String($0) } ?? "nil"
    return
      "hotkey registration failed: mechanism=\(mechanism) kind=\(hotkeyKind) os_status=\(status)"
  }
}

// MARK: - Sentry identity

/// Pins the Sentry grouping key to the exact string this type has been
/// sending in production (#1525 PR H), mirroring `HeartPathError`'s shipped
/// pattern (#1524). One shape today (a struct, not an enum), so there is no
/// ordinal-reorder risk yet — this pin closes the latent risk before a second
/// shape is ever added. Fresh 90-day Sentry search found no matching issue, so
/// this pin carries zero re-grouping risk against that window.
extension HotkeyRegistrationError: StableSentryErrorIdentity {
  public var sentryFingerprintDescriptor: String {
    "EnviousWisprServices.HotkeyRegistrationError#1"
  }
  public var sentrySemanticID: String { "hotkey.registration_failed" }
}
