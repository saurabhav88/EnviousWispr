@preconcurrency import AVFoundation
import AppKit
import ApplicationServices
import EnviousWisprCore

/// Manages microphone and accessibility permission checks.
@MainActor
@Observable
public final class PermissionsService {
  public private(set) var microphoneStatus: AVAuthorizationStatus = .notDetermined
  /// #4017: calendar access, stored so the EnviousMeet page's rows redraw when it changes.
  /// Refreshed after each request and when the app becomes active.
  public private(set) var calendarStatus: CalendarAccess.Status = .notAsked
  public private(set) var accessibilityGranted: Bool = false {
    didSet {
      // Every writer (refresh, Grant, Smart Grant, simulation) lands here, so this is the one
      // place a real grant is noticed. Simulated values never count.
      guard !isSimulated, accessibilityGranted else { return }
      // #4532 D2: remember that Accessibility worked for this build on this Mac.
      markAccessibilityEverGranted()
      // #4532 D3: a real false-to-true edge, once.
      if !oldValue && !suppressGrantEdge { onAccessibilityGranted?() }
    }
  }

  /// #4532 D3: called once on each real false-to-true Accessibility edge, from a refresh, a Grant
  /// press or a Smart Grant repair; never for the initial read or a simulation change. The
  /// keyboard listener retries at once instead of on its 5 s timer. A separate slot because
  /// `onPermissionChange` is MenuBarController's single slot.
  public var onAccessibilityGranted: (() -> Void)?
  /// True while ending a DEBUG simulation re-reads the real value: that is not a grant edge.
  private var suppressGrantEdge = false

  /// #4532 D2: true once Accessibility has read granted for this build on this Mac (per-build key
  /// on `.standard`, like the warning dismissal, because TCC grants are per build). Never cleared.
  /// With `onboardingEverCompleted` it marks a returning user, the only kind Smart Grant resets.
  public private(set) var accessibilityEverGranted: Bool

  /// #4532: the Accessibility self-repair a Grant press may run. Pairs the app's own bundle id
  /// (allowlisted) with the resetter, so a test can never name a real id without also replacing
  /// the real reset.
  public struct AccessibilitySelfHeal: Sendable {
    /// tools-and-apps.md RULE: tccutil-bundle-id-scope: only our own two ids, never a bare reset.
    public static let allowedBundleIDs: Set<String> = [
      "com.enviouswispr.app", "com.enviouswispr.app.dev",
    ]
    /// What one reset did. `skippedTrusted`: Accessibility already worked again right before the
    /// launch, so nothing ran (a reset then would clear a working grant).
    public enum Outcome: Sendable { case reset, failed, skippedTrusted }

    public let bundleID: String
    public let reset: @Sendable (String) async -> Outcome
    /// Sends `permission.status context=self_heal` with the outcome and the attempt's `heal_id`.
    /// Injected so a test captures its own repair without the process-wide telemetry hook.
    public let report: @MainActor @Sendable (_ status: String, _ healID: String) -> Void

    /// Nil unless `bundleID` is one of `allowedBundleIDs` (test runners and renamed copies get no
    /// repair).
    public init?(
      bundleID: String?, reset: @escaping @Sendable (String) async -> Outcome,
      report: @escaping @MainActor @Sendable (_ status: String, _ healID: String) -> Void = {
        TelemetryService.shared.permissionStatus(
          permission: "accessibility", status: $0, context: "self_heal", healID: $1)
      }
    ) {
      guard let bundleID, Self.allowedBundleIDs.contains(bundleID) else { return nil }
      self.bundleID = bundleID
      self.reset = reset
      self.report = report
    }

    /// `tccutil` answers in well under a second; a stalled one is ended after this.
    static let resetDeadline: Duration = .seconds(5)

    /// The running app's own id with the real reset.
    public static var live: AccessibilitySelfHeal? {
      AccessibilitySelfHeal(bundleID: Bundle.main.bundleIdentifier, reset: liveReset)
    }

    /// Runs `/usr/bin/tccutil reset Accessibility <id>` off the main actor as the logged-in user
    /// (no admin). It clears only this app's Accessibility entry, so the switch shows off and
    /// the user turns it on once. `.reset` only for a clean exit 0. Trust is read once more
    /// right before the launch; what remains is the OS race between that read and the launch.
    /// A reset that has not exited after `resetDeadline` is ended and counts as `.failed`, so a
    /// stalled `tccutil` still reaches the failure path (the pane opens) and frees the repair.
    @Sendable static func liveReset(_ bundleID: String) async -> Outcome {
      await Task.detached(priority: .userInitiated) {
        if AXIsProcessTrusted() { return .skippedTrusted }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "Accessibility", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return .failed }
        let deadline = ContinuousClock.now + resetDeadline
        while process.isRunning {
          guard ContinuousClock.now < deadline else {
            process.terminate()
            return .failed
          }
          try? await Task.sleep(for: .milliseconds(50))
        }
        return process.terminationReason == .exit && process.terminationStatus == 0
          ? .reset : .failed
      }.value
    }
  }

  private let selfHeal: AccessibilitySelfHeal?
  private let onboardingEverCompleted: @MainActor () -> Bool
  private let flagStore: UserDefaults
  private let now: () -> Date
  static let accessibilityEverGrantedKey = "ew.accessibility.everGranted"
  /// One reset at a time; a press while one runs takes today's prompt path.
  private var selfHealInFlight = false
  /// #4532 §16: after a reset the app can be missing from the Accessibility list until a later
  /// prompt re-adds it. Set after a repair; the next monitor tick prompts once more if still
  /// untrusted, then clears.
  private var promptRetryPending = false

  /// Called when either permission's status changes — set by AppDelegate/MenuBarController for
  /// icon and menu updates. #2549: renamed from `onAccessibilityChange`; the monitor below now
  /// observes both permissions, so a single accessibility-only name would be misleading.
  public var onPermissionChange: (() -> Void)?

  /// #4532 W1'': Accessibility reads granted, but the shortcut listener cannot make a tap (two
  /// trusted tap-creation failures in a row, from `HotkeyService`). In memory only.
  public private(set) var accessibilityStuck = false

  public func setAccessibilityStuck(_ stuck: Bool) {
    guard stuck != accessibilityStuck else { return }
    accessibilityStuck = stuck
    if stuck { stuckEpisode += 1 }
    if stuck, !isSimulated, let selfHeal {
      // A new repair episode, unless this launch is settling a repair restart: then the restart
      // did not fix it (stuck is the confirmed failure) and the episode keeps its id.
      let healID = awaitingRelaunchOutcome ?? UUID().uuidString
      stuckHealID = healID
      selfHeal.report("stuck", healID)
      resolveRelaunchOutcome(fixed: false)
    }
    if stuck {
      restartMonitoringIfNeeded()  // keeps the cached read live while stuck
    } else {
      stuckHealID = nil  // the episode ended; a later one gets its own id
      // Stuck also clears when a retry finds Accessibility switched off; read it now (polling may
      // be stopped) so the not-allowed warning takes over and monitoring watches for the grant.
      refreshAccessibilityStatus()
      restartMonitoringIfNeeded()
    }
    onPermissionChange?()
  }

  /// #4532 W2'': restarts the app once to repair a stuck listener; wired by AppKit, nil = none.
  /// `commit` runs inside AppKit's termination callback; `notRelaunched` when no quit happened.
  public var requestRepairRelaunch:
    (
      @MainActor (
        _ commit: @escaping @MainActor () -> Void,
        _ notRelaunched: @escaping @MainActor (_ cancelled: Bool) -> Void,
        _ stillWanted: @escaping @MainActor () -> Bool
      ) -> Void
    )?
  /// One restart request at a time; a repeat click shares the first request's outcome.
  private var repairRelaunchPending = false
  /// A repair restart ran this episode: Grant opens the pane until a real install succeeds.
  private var repairRestartSpent = false
  /// The current stuck episode's id: set on the stuck transition, ended when stuck clears or a
  /// real install succeeds.
  private var stuckHealID: String?
  /// Set at launch by a valid marker while trusted: the restart's id, until a real install
  /// (fixed) or the stuck confirmation (still stuck) settles it.
  private var awaitingRelaunchOutcome: String?
  /// A real listener install happened this launch (it can come before the marker is read).
  private var listenerInstalledThisLaunch = false
  public static let healAfterRelaunchKey = "ew.accessibility.healAfterRelaunch"
  /// A marker older than this (or from the future) is discarded, never acted on.
  static let healMarkerLifetime: TimeInterval = 120

  private var permissionMonitorTask: Task<Void, Never>?

  /// Whether the user has explicitly dismissed the accessibility warning banner.
  /// Stored property so @Observable tracks changes and SwiftUI re-renders.
  /// Synced to UserDefaults in didSet so it survives restarts.
  public private(set) var accessibilityWarningDismissed: Bool = UserDefaults.standard.bool(
    forKey: "accessibilityWarningDismissed")
  {
    didSet {
      UserDefaults.standard.set(
        accessibilityWarningDismissed, forKey: "accessibilityWarningDismissed")
    }
  }

  /// #4532 W1'': which Accessibility warning the menu, the History banner and the Permissions row
  /// show. The stuck kinds name what Grant does now.
  public enum AccessibilityWarning: Equatable, Sendable {
    /// Accessibility is not allowed: paste needs it.
    case notAllowed
    /// Allowed, but the shortcut listener cannot start: Grant restarts the app once.
    case stuckWillRestart
    /// Stuck after the repair restart (or no restart is available): Grant opens the pane.
    case stuckOpensSettings
  }

  /// The one warning projection, ignoring dismissal; nil when nothing is wrong. Stuck wins over
  /// not allowed because `requestAccessibilityAccess()` repairs the stuck state first, under the
  /// same eligibility as here (not simulated, a repair available, Accessibility still read
  /// allowed); otherwise Grant takes the ordinary path and no stuck wording is shown.
  public var accessibilityProblem: AccessibilityWarning? {
    if accessibilityStuck, !isSimulated, selfHeal != nil, accessibilityGranted {
      let restarts = selfHeal != nil && !repairRestartSpent && requestRepairRelaunch != nil
      return restarts ? .stuckWillRestart : .stuckOpensSettings
    }
    return accessibilityGranted ? nil : .notAllowed
  }

  /// The warning to show now: `accessibilityProblem` minus a dismissal. A not-allowed dismissal
  /// is remembered until the next revocation; a stuck dismissal hides the History banner for that
  /// stuck episode only (the menu ignores it: `menuAccessibilityWarning`).
  public var accessibilityWarning: AccessibilityWarning? {
    guard let problem = accessibilityProblem else { return nil }
    if problem == .notAllowed {
      return accessibilityWarningDismissed ? nil : problem
    }
    return dismissedStuckEpisode == stuckEpisode ? nil : problem
  }

  /// The menu bar's warning: a stuck shortcut stays in the menu after the History banner is
  /// dismissed (that dismissal is History's only); a not-allowed warning keeps today's dismissal.
  public var menuAccessibilityWarning: AccessibilityWarning? {
    guard let problem = accessibilityProblem else { return nil }
    return problem == .notAllowed ? accessibilityWarning : problem
  }

  /// True when the accessibility warning should be shown in the UI.
  public var shouldShowAccessibilityWarning: Bool {
    accessibilityWarning != nil
  }

  /// Counts stuck transitions this launch; a History dismissal names the episode it hid.
  private var stuckEpisode = 0
  private var dismissedStuckEpisode: Int?

  /// Injected so tests can drive a grant/revoke flip deterministically; defaults
  /// to the live no-prompt system check in production.
  private let accessibilityReader: () -> Bool

  /// Injected mirror of `accessibilityReader` for the microphone status, so the
  /// start-path error router (#1558) is testable; defaults to the live
  /// no-prompt system check.
  private let microphoneReader: () -> AVAuthorizationStatus

  /// #3960: injected so tests can answer the microphone prompt without TCC;
  /// defaults to Apple's request, which shows the system prompt only while
  /// macOS has never asked.
  private let microphoneRequester: () async -> Bool

  /// #2549: injected so tests can observe/intercept the System Settings
  /// deep-link without a real window opening; defaults to the real
  /// `NSWorkspace` call.
  private let openMicrophoneSettings: @MainActor (URL) -> Void

  /// #4528 M81: injected so tests can count the real Accessibility prompt (and prove a simulated
  /// request never reaches it); defaults to the system call that shows the macOS alert and lists
  /// the app in Privacy & Security, Accessibility.
  private let accessibilityPrompter: () -> Bool

  /// #2549: injected so tests can drive the monitor loop through several real
  /// ticks in milliseconds instead of `TimingConstants.accessibilityPollIntervalSec`;
  /// defaults to that same production value.
  private let permissionPollIntervalNanoseconds: UInt64

  public init(
    accessibilityReader: @escaping () -> Bool = { AXIsProcessTrusted() },
    microphoneReader: @escaping () -> AVAuthorizationStatus = {
      AVCaptureDevice.authorizationStatus(for: .audio)
    },
    microphoneRequester: @escaping () async -> Bool = {
      await AVCaptureDevice.requestAccess(for: .audio)
    },
    openMicrophoneSettings: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
    accessibilityPrompter: @escaping () -> Bool = {
      AXIsProcessTrustedWithOptions(
        ["AXTrustedCheckOptionPrompt" as CFString: true as CFBoolean] as CFDictionary)
    },
    calendarReader: @escaping () -> CalendarAccess.Status = { CalendarAccess.status() },
    permissionPollIntervalNanoseconds: UInt64 = UInt64(
      TimingConstants.accessibilityPollIntervalSec * 1_000_000_000),
    selfHeal: AccessibilitySelfHeal? = .live,
    onboardingEverCompleted: @escaping @MainActor () -> Bool = { false },
    flagStore: UserDefaults = .standard,
    now: @escaping () -> Date = Date.init
  ) {
    self.accessibilityReader = accessibilityReader
    self.microphoneReader = microphoneReader
    self.microphoneRequester = microphoneRequester
    self.openMicrophoneSettings = openMicrophoneSettings
    self.accessibilityPrompter = accessibilityPrompter
    self.calendarReader = calendarReader
    self.permissionPollIntervalNanoseconds = permissionPollIntervalNanoseconds
    self.selfHeal = selfHeal
    self.onboardingEverCompleted = onboardingEverCompleted
    self.flagStore = flagStore
    self.now = now
    accessibilityEverGranted = flagStore.bool(forKey: Self.accessibilityEverGrantedKey)
    microphoneStatus = microphoneReader()
    accessibilityGranted = accessibilityReader()
    calendarStatus = calendarReader()
    // Property observers do not run in init; record the initial trusted read here.
    if accessibilityGranted { markAccessibilityEverGranted() }
  }

  private func markAccessibilityEverGranted() {
    guard !accessibilityEverGranted else { return }
    accessibilityEverGranted = true
    flagStore.set(true, forKey: Self.accessibilityEverGrantedKey)
  }

  private let calendarReader: () -> CalendarAccess.Status

  #if DEBUG
    /// #4528 M5: simulated permissions for CLI UAT (the door's `onboarding permissions`). While
    /// set, every read answers the simulated value, requests show no system prompt and open no
    /// System Settings pane, and no permission telemetry is sent. A nil field reads the real
    /// value. Switchable on the already-built service; clearing it re-reads the real values.
    public struct SimulatedPermissions: Equatable, Sendable {
      public var microphone: AVAuthorizationStatus?
      public var accessibility: Bool?

      public init(microphone: AVAuthorizationStatus? = nil, accessibility: Bool? = nil) {
        self.microphone = microphone
        self.accessibility = accessibility
      }
    }

    public var simulated: SimulatedPermissions? {
      didSet {
        microphoneStatus = readMicrophone()
        suppressGrantEdge = true
        accessibilityGranted = readAccessibility()
        suppressGrantEdge = false
        onPermissionChange?()
      }
    }
  #endif

  /// True while DEBUG simulation is on: no prompt, no settings pane, no telemetry.
  private var isSimulated: Bool {
    #if DEBUG
      return simulated != nil
    #else
      return false
    #endif
  }

  private func readMicrophone() -> AVAuthorizationStatus {
    #if DEBUG
      if let microphone = simulated?.microphone { return microphone }
    #endif
    return microphoneReader()
  }

  private func readAccessibility() -> Bool {
    #if DEBUG
      if let accessibility = simulated?.accessibility { return accessibility }
    #endif
    return accessibilityReader()
  }

  /// #4017: reads calendar access again (after a request, or back from System Settings).
  public func refreshCalendarStatus() {
    let now = calendarReader()
    if now != calendarStatus { calendarStatus = now }
  }

  /// #1558: live microphone-denied check for the start-path error router. A
  /// prewarm failure while permission is denied or restricted must map to the
  /// actionable "Microphone access is off." notice, not the generic retry.
  /// Reads live (not the cached snapshot) so a mid-session revoke is honored.
  public var microphonePermissionIsDenied: Bool {
    switch readMicrophone() {
    case .denied, .restricted: return true
    default: return false
    }
  }

  /// #4017: microphone access read now, for a screen that must not show the polled copy.
  public var microphoneStatusLive: AVAuthorizationStatus { readMicrophone() }

  /// #3972: macOS has never been asked for the microphone. Read live, like
  /// `microphonePermissionIsDenied`.
  public var microphoneNeedsAsking: Bool {
    readMicrophone() == .notDetermined
  }

  /// Request microphone access. Returns true if granted.
  public func requestMicrophoneAccess() async -> Bool {
    if isSimulated {
      microphoneStatus = readMicrophone()
      return microphoneStatus == .authorized
    }
    let granted = await microphoneRequester()
    microphoneStatus = readMicrophone()
    // Simulation may have started while the real request waited: answer the simulated value and
    // send no telemetry, never a mix of a real result and a simulated status (plan M60).
    if isSimulated { return microphoneStatus == .authorized }
    TelemetryService.shared.permissionStatus(
      permission: "microphone", status: granted ? "granted" : "denied", context: "request")
    return granted
  }

  /// #2549: request microphone access when not yet asked, or send the user to
  /// System Settings when access is already denied. Apple's `requestAccess`
  /// API only ever shows the system dialog once, from the "not yet asked"
  /// state — after an explicit deny it returns `false` immediately with no
  /// dialog, every time. Single shared owner for both Settings → Permissions
  /// and onboarding, so the branch is not copied at each call site.
  public func requestMicrophoneAccessOrOpenSettings() async {
    if microphonePermissionIsDenied {
      if isSimulated { return }
      if let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
      {
        openMicrophoneSettings(url)
      }
    } else {
      _ = await requestMicrophoneAccess()
    }
  }

  /// #3972: opens System Settings on Privacy & Security, Screen & System Audio Recording, where
  /// EnviousMeet's call-sound capture is allowed. Only on an explicit user action; it grants
  /// nothing by itself. Through the same injected opener as the microphone pane.
  /// NOT VERIFIED on hardware: the pane anchor is checked in #3972 C6 Live UAT.
  public func openSystemAudioRecordingSettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    else { return }
    openMicrophoneSettings(url)
  }

  /// #4528 M81: opens System Settings on Privacy & Security, Accessibility, where the switch for
  /// EnviousWispr lives. Only on an explicit user action (Setup's second Open Settings press); it
  /// grants nothing by itself. Opens nothing while simulated. NOT VERIFIED on hardware until #4528
  /// Live UAT checks the pane anchor.
  public func openAccessibilitySettings() {
    if isSimulated { return }
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    else { return }
    openMicrophoneSettings(url)
  }

  /// #4017: opens System Settings on Privacy & Security, Calendars, where EnviousMeet's calendar
  /// access is allowed. Only on an explicit user action. NOT VERIFIED on hardware until #4017
  /// Live UAT checks the pane anchor.
  public func openCalendarSettings() {
    guard
      let url = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")
    else { return }
    openMicrophoneSettings(url)
  }

  /// Whether microphone permission has been granted.
  public var hasMicrophonePermission: Bool {
    microphoneStatus == .authorized
  }

  /// Microphone authorization as a stable, content-free telemetry string.
  /// Telemetry Bible Phase 3 (#1172): fed into the launch `settings.snapshot`.
  public var microphoneStatusString: String {
    switch microphoneStatus {
    case .authorized: return "authorized"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "not_determined"
    @unknown default: return "unknown"
    }
  }

  /// Prompt the user to grant Accessibility permission in System Settings.
  /// Only called from explicit user action (e.g., Settings button). Never called automatically.
  /// Returns true if already granted; otherwise opens the System Settings prompt.
  ///
  /// #4532 Smart Grant: a returning user whose app is not trusted usually has a stale entry (the
  /// switch shows on, macOS no longer matches it, and the prompt does nothing). Then the press
  /// clears only this app's entry, prompts so the app is listed, and opens the Accessibility
  /// pane, where one switch turn fixes it. Returns false at once; the repair finishes async. A
  /// new user, a press while a repair runs, or a build without an allowlisted id takes today's
  /// prompt.
  public func requestAccessibilityAccess() -> Bool {
    if isSimulated {
      accessibilityGranted = readAccessibility()
      return accessibilityGranted
    }
    // #4532: read live first, then act on the same projection the warnings show, so the click
    // always does what the (now refreshed) wording says. A denial first seen here is a real
    // revocation: the read re-arms the warning and reports the flip.
    refreshAccessibilityStatus()
    if let selfHeal, let problem = accessibilityProblem, problem != .notAllowed {
      repairStuck(selfHeal)
      return false
    }
    if !selfHealInFlight, let selfHeal, !accessibilityGranted,
      accessibilityEverGranted || onboardingEverCompleted()
    {
      runSelfHeal(selfHeal)
      return false
    }
    let trusted = accessibilityPrompter()
    applyAccessibilityRead(trusted)
    TelemetryService.shared.permissionStatus(
      permission: "accessibility", status: trusted ? "granted" : "denied", context: "request")
    return trusted
  }

  /// #4532 W2'': Grant while stuck. One restart per episode; after it, the pane only.
  private func repairStuck(_ selfHeal: AccessibilitySelfHeal) {
    guard !repairRestartSpent, let requestRepairRelaunch else {
      openAccessibilitySettings()
      return
    }
    guard !repairRelaunchPending else { return }
    repairRelaunchPending = true
    let healID = stuckHealID ?? UUID().uuidString
    stuckHealID = healID
    requestRepairRelaunch(
      { [weak self] in self?.commitRepairRelaunch(healID) },
      { [weak self] cancelled in
        self?.repairRelaunchPending = false
        // cancelled: no longer wanted while it waited (recovered, switched off, new episode).
        // Refused (the helper failed or the quit was refused): nothing restarted, so the restart
        // stays available to retry, and the Accessibility pane opens now as the other way out.
        guard let self, !self.isSimulated else { return }  // a debug simulation reports nothing
        if !cancelled { self.openAccessibilitySettings() }
        selfHeal.report(cancelled ? "relaunch_cancelled" : "relaunch_refused", healID)
      },
      // Read right before the quit: the episode that asked must still be stuck, and Accessibility
      // must still read allowed (switched off, the ordinary repair applies instead).
      { [weak self] in
        guard let self else { return false }
        // A debug simulation that started while it waited never turns into a real restart.
        return !isSimulated && accessibilityStuck && stuckHealID == healID && readAccessibility()
      })
  }

  /// Inside AppKit's termination callback: synchronous, before teardown.
  private func commitRepairRelaunch(_ healID: String) {
    flagStore.set(
      ["t": now().timeIntervalSince1970, "id": healID], forKey: Self.healAfterRelaunchKey)
    selfHeal?.report("relaunch", healID)
  }

  /// #4532 W3'': at launch, read and delete the marker before acting, so a crash cannot loop.
  private func consumeRepairMarker() {
    let raw = flagStore.object(forKey: Self.healAfterRelaunchKey)
    flagStore.removeObject(forKey: Self.healAfterRelaunchKey)
    guard let marker = raw as? [String: Any], let stamp = marker["t"] as? Double,
      let healID = marker["id"] as? String, UUID(uuidString: healID) != nil
    else { return }
    let age = now().timeIntervalSince1970 - stamp
    guard age >= 0, age <= Self.healMarkerLifetime, !isSimulated else { return }
    repairRestartSpent = true
    if !readAccessibility() {
      // Not listed or switched off after the restart: Smart Grant, under the same id.
      if let selfHeal, !selfHealInFlight {
        accessibilityGranted = false
        runSelfHeal(selfHeal, healID: healID)
      }
      return
    }
    awaitingRelaunchOutcome = healID
    if listenerInstalledThisLaunch {
      resolveRelaunchOutcome(fixed: true)
    } else if accessibilityStuck {
      resolveRelaunchOutcome(fixed: false)
    }
  }

  /// #4532 W3'': a real keyboard listener install succeeded (from `HotkeyService`). Ends the stuck
  /// episode, re-arms the restart, and settles a pending restart as fixed.
  public func noteListenerInstalled() {
    listenerInstalledThisLaunch = true
    repairRestartSpent = false
    stuckHealID = nil
    resolveRelaunchOutcome(fixed: true)
  }

  private func resolveRelaunchOutcome(fixed: Bool) {
    guard let healID = awaitingRelaunchOutcome else { return }
    awaitingRelaunchOutcome = nil
    // Fixed: the restart is re-armed, whichever of the install and the marker read came first.
    if fixed { repairRestartSpent = false }
    selfHeal?.report(fixed ? "relaunch_fixed" : "relaunch_still_stuck", healID)
  }

  private func runSelfHeal(_ selfHeal: AccessibilitySelfHeal, healID: String = UUID().uuidString) {
    selfHealInFlight = true
    // A restart still waiting for its outcome did not fix the shortcut on its own: settle it now,
    // so a later install is not credited to that restart.
    resolveRelaunchOutcome(fixed: false)
    Task { [weak self] in
      guard let self else { return }
      defer { self.selfHealInFlight = false }
      // The press set the cached grant to false. If the user turned the switch on since then, a
      // reset would clear a working grant: skip it, send no outcome, and show the real state.
      guard !self.isSimulated else { return }
      guard !self.readAccessibility() else { return self.refreshAccessibilityStatus() }
      let outcome = await selfHeal.reset(selfHeal.bundleID)
      // Simulation may have started while the reset ran: no prompt, pane or telemetry then.
      guard !self.isSimulated else { return }
      guard outcome != .skippedTrusted else { return self.refreshAccessibilityStatus() }
      selfHeal.report(outcome == .reset ? "reset" : "reset_failed", healID)
      _ = self.accessibilityPrompter()
      self.openAccessibilitySettings()
      self.refreshAccessibilityStatus()
      // One more prompt on the next poll, only while still untrusted; the monitor runs then.
      if !self.accessibilityGranted {
        self.promptRetryPending = true
        self.restartMonitoringIfNeeded()
      }
    }
  }

  /// Live Accessibility read for a telemetry SEAM that must observe the RESOLVED
  /// value, not the lagging `accessibilityGranted` cache (Telemetry Bible Phase 7,
  /// cloud Codex review r3). A pure `AXIsProcessTrusted()` read (no prompt) with NO
  /// side effects — unlike `refreshAccessibilityStatus()`, it does not mutate the
  /// cache, re-arm the warning, or emit a `permission.status` flip event. Use it at
  /// emit points (e.g. the onboarding-abandon posture) where the cache may still be
  /// false in the ~2 s window after a grant but before the next poll/launch/pre-record
  /// refresh. Injectable via the same `accessibilityReader` the init/refresh use.
  public var accessibilityGrantedLive: Bool { readAccessibility() }

  /// Re-check Accessibility permission using `AXIsProcessTrusted()` (no prompt).
  /// Detects revocation transitions (granted → revoked) and re-arms the warning.
  public func refreshAccessibilityStatus() {
    applyAccessibilityRead(readAccessibility())
  }

  /// Store one Accessibility answer and report a flip, if any (#4532: also the retry prompt's).
  private func applyAccessibilityRead(_ nowGranted: Bool) {
    let wasGranted = accessibilityGranted
    accessibilityGranted = nowGranted

    guard wasGranted != nowGranted else { return }

    // Revocation detected: re-arm the warning so it shows again.
    if wasGranted && !nowGranted {
      resetAccessibilityWarningDismissal()
      // #4532: a restart still waiting for its outcome did not fix the shortcut on its own; any
      // later recovery needs a new grant, so it is not credited to that restart.
      resolveRelaunchOutcome(fixed: false)
      // Whoever observed the denial (a listener retry, Grant's first read), polling resumes so a
      // later re-grant made outside the app is seen; a no-op inside a running monitor tick.
      restartMonitoringIfNeeded()
    }
    // #4532: the single writer tells the menu bar on every flip, whichever path read it.
    onPermissionChange?()

    // Telemetry Bible Phase 3 (#1172): record the grant/revoke flip wherever the
    // app already re-checks (background poll / onboarding / launch / pre-record).
    // Limb: fire-and-forget metadata only, never blocks the heart path.
    guard !isSimulated else { return }
    TelemetryService.shared.permissionStatus(
      permission: "accessibility",
      status: nowGranted ? "granted" : "denied",
      context: "changed")
  }

  /// Mark the accessibility warning as dismissed by the user. While a stuck warning shows, only
  /// this stuck episode's History banner is dismissed (#4532 W1''): a later episode warns again.
  public func dismissAccessibilityWarning() {
    if let problem = accessibilityProblem, problem != .notAllowed {
      dismissedStuckEpisode = stuckEpisode
    } else {
      accessibilityWarningDismissed = true
    }
  }

  /// Re-arm the accessibility warning (e.g., after permission is revoked).
  public func resetAccessibilityWarningDismissal() {
    accessibilityWarningDismissed = false
  }

  /// Whether Accessibility permission has been granted.
  public var hasAccessibilityPermission: Bool {
    accessibilityGranted
  }

  /// Check Accessibility permission on launch (no prompt, no polling side-effects).
  /// If denied, reset warning dismissal (binary may have been rebuilt, invalidating TCC grant).
  public func refreshOnLaunch() {
    refreshAccessibilityStatus()
    if !accessibilityGranted {
      resetAccessibilityWarningDismissal()
    }
    consumeRepairMarker()
  }

  /// #2549: true while EITHER permission still needs the monitor watching it.
  /// Shared by `startMonitoring()` and `restartMonitoringIfNeeded()` so they
  /// can never disagree about when the monitor is needed.
  ///
  /// **Round-1 cloud-review finding: this must read "not yet AUTHORIZED", not
  /// "denied".** `.notDetermined` — the ordinary state before the user has
  /// ever been asked — is neither granted nor denied, so a denied-only check
  /// never starts the monitor for it. A user whose very first system prompt
  /// is a DENY is then watched by nothing: the monitor never ran, so nothing
  /// notices the transition into denied, and nothing notices a later grant
  /// via Open Settings either.
  private var permissionMonitoringStillNeeded: Bool {
    permissionMonitoringStillNeeded(microphoneAuthorized: readMicrophone() == .authorized)
  }

  /// #4532: also while the shortcut is stuck, so a switch-off is read within one poll.
  private func permissionMonitoringStillNeeded(microphoneAuthorized: Bool) -> Bool {
    !accessibilityGranted || !microphoneAuthorized || accessibilityStuck
  }

  /// Start smart polling for Accessibility AND Microphone permission (#2549:
  /// generalized from Accessibility-only).
  /// Polls every `permissionPollIntervalNanoseconds` (production: `TimingConstants.accessibilityPollIntervalSec`),
  /// but ONLY while at least one permission is outstanding. Exits once BOTH are granted.
  public func startMonitoring() {
    guard permissionMonitorTask == nil || permissionMonitorTask?.isCancelled == true else {
      return
    }
    guard permissionMonitoringStillNeeded else { return }

    // Accessibility flips notify from `applyAccessibilityRead`; only the microphone is compared here.
    var lastMicrophoneStatus = readMicrophone()
    let pollInterval = permissionPollIntervalNanoseconds

    permissionMonitorTask = Task { [weak self] in
      while true {
        try? await Task.sleep(nanoseconds: pollInterval)
        guard let self, !Task.isCancelled else { return }
        self.refreshAccessibilityStatus()
        if self.promptRetryPending {
          self.promptRetryPending = false
          // A retry prompt that answers trusted is applied like a refresh read (one `changed`
          // flip), so the grant edge and the listener install happen on this tick.
          if !self.accessibilityGranted && !self.isSimulated && self.accessibilityPrompter() {
            self.applyAccessibilityRead(true)
          }
        }
        // #2549: read the mic status ONCE this tick and reuse the single
        // snapshot for the assignment, the change-notification comparison,
        // and the exit decision — never a second, independent
        // `microphoneReader()` read in the same tick, which would be a
        // separate OS call that could in principle disagree.
        //
        // Round-2 cloud-review finding: change-notification must compare the
        // FULL STATUS VALUE, not a collapsed boolean. Round 1 fixed the
        // LIFECYCLE question (keep running through `.notDetermined`) by
        // tracking "authorized or not" — but that same boolean, reused for
        // NOTIFICATION, is blind to a `.notDetermined` → `.denied` transition:
        // both sides read `false`, so nothing looked like it changed, even
        // though `microphonePermissionIsDenied` (what the warning reads) flips
        // from false to true right there. Comparing the raw status closes the
        // whole class at once — any transition between any two of the four
        // states is caught, not just the ones that cross the authorized line.
        let microphoneStatusNow = self.readMicrophone()
        self.microphoneStatus = microphoneStatusNow
        let microphoneAuthorizedNow = microphoneStatusNow == .authorized

        if microphoneStatusNow != lastMicrophoneStatus {
          lastMicrophoneStatus = microphoneStatusNow
          self.onPermissionChange?()
        }

        if !self.permissionMonitoringStillNeeded(microphoneAuthorized: microphoneAuthorizedNow) {
          self.promptRetryPending = false
          self.permissionMonitorTask = nil
          return
        }
      }
    }
  }

  /// Restart monitoring if not running and either permission is still missing.
  public func restartMonitoringIfNeeded() {
    let taskDone = permissionMonitorTask == nil || permissionMonitorTask?.isCancelled == true
    guard taskDone && permissionMonitoringStillNeeded else { return }
    startMonitoring()
  }
}
