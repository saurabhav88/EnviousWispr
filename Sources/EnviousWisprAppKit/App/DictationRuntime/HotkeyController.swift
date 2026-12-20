import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// PR10 of #763 — wires `HotkeyService`'s six recording callbacks to
/// `RecordingStarter` + `RecordingFinalizer` and pushes the initial
/// key/modifier/mode configuration at install. Exposes `startIfEnabled()`
/// for the post-runloop launch path and `suspend()`/`resume()` for the
/// Settings + Onboarding hotkey-recorder UI.
///
/// **Does NOT own `HotkeyService`** — the service instance is owned by
/// `EnviousWisprApp` as `@State` and shared with `PipelineSettingsSync`
/// (live settings updates: recordingMode, key codes, modifiers,
/// hotkeyEnabled-driven start/stop) and `DictationLifecycleCoordinator`
/// (per-pipeline-state register/unregister of the cancel hotkey). A
/// single shared instance is required so live settings changes
/// propagate through PSS to the same service that HotkeyController
/// wired callbacks on. Single-owner alternatives were considered and
/// rejected during Codex grounded review (round 1).
///
/// Callback weak captures: `[weak starter]`/`[weak finalizer]` avoid a
/// retain cycle, but `DictationRuntime` strongly owns Starter +
/// Finalizer for the App lifetime. If a callback observes `nil` during
/// normal app lifetime, that is a fault — surface via
/// `SentryBreadcrumb.captureError`.
@MainActor
final class HotkeyController {
  let hotkeyService: HotkeyService
  let starter: RecordingStarter
  let finalizer: RecordingFinalizer
  let settings: SettingsManager
  /// The session a hotkey start joined rather than created (a recording already running from the
  /// menu or the main window), if any (#3544 P4). Other-key interference may only end a recording
  /// its own press started, never one it joined. The gesture engine decides this first, from the
  /// running-session signal at the press or `markExecutingStartJoined` once the start finds one,
  /// and keeps the press's stop; this check covers interference decided before either.
  private var joinedSessionID: String?
  /// #5005 §3.9: Record and translate eligibility as it stood when this controller was built,
  /// pushed by `install()` before the launch registration. Later changes arrive through
  /// `setRecordTranslatedEligible`.
  private let initialRecordTranslatedEligible: Bool
  /// #5005 §3.9 (R3-3): bumped each time this controller changes the service's Record and
  /// translate eligibility (the only writer outside tests), in the same main-actor step as the
  /// engine's own Translate revision. A Translate start takes it at the press callback, the
  /// instant the service has just found the press current, and `RecordingStarter` asks
  /// `translateStartIsCurrent` with it after a meeting wait and right before creating the session.
  private var translateEligibilityRevision: UInt64 = 0

  /// #3273: is `role`'s currently saved shortcut the one Carbon most recently refused with -9878
  /// (the cause is unknown)?
  func isCurrentBindingConflicted(_ role: ShortcutRole) -> Bool {
    hotkeyService.isCurrentBindingConflicted(role)
  }

  init(
    hotkeyService: HotkeyService,
    starter: RecordingStarter,
    finalizer: RecordingFinalizer,
    settings: SettingsManager,
    initialRecordTranslatedEligible: Bool = false
  ) {
    self.hotkeyService = hotkeyService
    self.starter = starter
    self.finalizer = finalizer
    self.settings = settings
    self.initialRecordTranslatedEligible = initialRecordTranslatedEligible
  }

  /// #5005 §3.9: the selected model's translation eligibility changed; the hotkey service arms or
  /// disarms Record and translate on it.
  func setRecordTranslatedEligible(_ eligible: Bool) {
    let changed = hotkeyService.recordTranslatedEligible != eligible
    if changed { translateEligibilityRevision &+= 1 }
    hotkeyService.recordTranslatedEligible = eligible
    // A Translate press still waiting for a meeting's engine turn is no longer the user's request
    // once its key changed: end it now, so the wait does not keep the Cancel shortcut (Escape)
    // armed for a recording that can never start. Other waits and running takes are untouched.
    if changed { starter.endStaleTranslateRequest() }
  }

  /// #5005 §3.9: a Translate start admitted under `revision` may still create its take only while
  /// Translate is armed and its eligibility has not changed since (off then on included).
  func translateStartIsCurrent(_ revision: UInt64) -> Bool {
    hotkeyService.recordTranslatedEligible && translateEligibilityRevision == revision
  }

  /// Push the initial key/modifier/mode configuration and wire the six
  /// recording callbacks. Called once from `DictationRuntime.init` as
  /// the last init step. Subsequent live settings changes flow through
  /// `PipelineSettingsSync` to the same shared `HotkeyService`.
  func install() {
    hotkeyService.recordingMode = settings.recordingMode
    hotkeyService.cancelKeyCode = settings.cancelKeyCode
    hotkeyService.cancelModifiers = settings.cancelModifiers
    // #2381. Pushed here as well as through `PipelineSettingsSync`, for the same reason the other
    // two are: the sync path carries CHANGES, and without an initial push the service would
    // register its own compiled-in default until the user happened to edit the shortcut.
    hotkeyService.quickAddKeyCode = settings.quickAddKeyCode
    hotkeyService.quickAddModifiers = settings.quickAddModifiers
    // #3106, same reason: without these the two chords would run on their shipped defaults until
    // the user edited them, whatever they had saved.
    hotkeyService.pasteLastKeyCode = settings.pasteLastKeyCode
    hotkeyService.pasteLastModifiers = settings.pasteLastModifiers
    hotkeyService.copyLastKeyCode = settings.copyLastKeyCode
    hotkeyService.copyLastModifiers = settings.copyLastModifiers
    hotkeyService.toggleKeyCode = settings.toggleKeyCode
    hotkeyService.toggleModifiers = settings.toggleModifiers
    hotkeyService.stickyKeysModifierTap = settings.stickyKeysModifierTap
    hotkeyService.recordUnpolishedBinding = settings.recordUnpolishedBinding
    // #5005: eligibility first, so the saved Record and translate binding is never armed for a
    // model that cannot translate, even for the moment between the two assignments.
    setRecordTranslatedEligible(initialRecordTranslatedEligible)
    hotkeyService.recordTranslatedBinding = settings.recordTranslatedBinding
    // #5005 §3.9 (Codex whole-diff P2-1): a Translate press that waits (a meeting holding the
    // engine) is rechecked against the revision it carries, so a model switch while it waits
    // starts nothing. Fails closed if this controller is gone.
    starter.isTranslateStartCurrent = { [weak self] revision in
      self?.translateStartIsCurrent(revision) ?? false
    }
    hotkeyService.onToggleRecording = { [weak self, weak starter] intent in
      guard let starter else {
        Self.reportNilCollaborator(callback: "onToggleRecording")
        return
      }
      // Read before any await: the service has just found this press current. Nil for every
      // other intent, which ignores eligibility.
      let revision: UInt64? = intent == .translate ? (self?.translateEligibilityRevision ?? 0) : nil
      // #5331: the Carbon press behind this toggle, also read before any await.
      let stopToken = self?.hotkeyService.takeExecutingToggleStopToken()
      await starter.toggle(
        source: .toggleHotkey, polishIntent: intent, translateEligibilityRevision: revision,
        stopToken: stopToken)
    }
    hotkeyService.onStartRecording = { [weak self, weak starter] intent in
      guard let starter else {
        Self.reportNilCollaborator(callback: "onStartRecording")
        return .noRecording
      }
      // Read before any await: the service has just found this press current. Nil for every
      // other intent, which ignores eligibility.
      let revision: UInt64? = intent == .translate ? (self?.translateEligibilityRevision ?? 0) : nil
      // #5331 Phase B: read before any await. A handed-off press ended the previous take's
      // pending held-key paste: a fresh take, never a join of the one still delivering.
      let handoff = self?.hotkeyService.takeExecutingStartHandoff() ?? false
      // A start while a recording is already running joins that session (`RecordingStarter.start`).
      let alreadyRunning = !handoff && starter.activeDriver.state.isActive
      if alreadyRunning { self?.hotkeyService.markExecutingStartJoined() }
      let outcome = await starter.start(
        polishIntent: intent, translateEligibilityRevision: revision, handoff: handoff)
      if case .recording(let sessionID) = outcome {
        self?.joinedSessionID = alreadyRunning ? sessionID : nil
      }
      return outcome
    }
    hotkeyService.onJoinRecording = { [weak self, weak starter] in
      guard let starter else {
        Self.reportNilCollaborator(callback: "onJoinRecording")
        return .noRecording
      }
      // The session this press found may have ended before main ran it: never start a new one.
      guard starter.activeDriver.state.isActive else { return .noRecording }
      let outcome = await starter.start()
      if case .recording(let sessionID) = outcome { self?.joinedSessionID = sessionID }
      return outcome
    }
    hotkeyService.onStopRecording = { [weak finalizer] in
      guard let finalizer else {
        Self.reportNilCollaborator(callback: "onStopRecording")
        return
      }
      await finalizer.userStop()
    }
    // #5005 §3.9 R3-4: Translate stopped being armed during a take its own press started. The same
    // normal stop, but only while THAT session is still the running one and was not joined, so a
    // take started from the menu or by another key is never ended by it.
    hotkeyService.onStopOwnedRecording = { [weak self, weak starter, weak finalizer] sessionID in
      guard let starter, let finalizer else {
        Self.reportNilCollaborator(callback: "onStopOwnedRecording")
        return
      }
      guard starter.activeDriver.continuingSessionID == sessionID,
        self?.joinedSessionID != sessionID
      else { return }
      await finalizer.userStop()
    }
    // #2087 weak `hotkeyService`: this closure is stored on it. Disarm-on-
    // abandonment rationale: `CancelAffordancePolicy.isAbandonment`.
    hotkeyService.onCancelRecording = { [weak finalizer, weak hotkeyService] in
      guard let finalizer else {
        Self.reportNilCollaborator(callback: "onCancelRecording")
        return
      }
      // #5331 Phase B: Escape during a held-key paste wait ends only that paste; the take is
      // already in History and nothing else is cancelled.
      if HeldKeyPasteWait.shared.end(.escape) { return }
      if await finalizer.cancel(trigger: .shortcut) { hotkeyService?.setCancelHotkeyEnabled(false) }
    }
    // #3544 P4 (D2): another key within 1000 ms of a bare push-to-talk press dismisses the take.
    // Destructive by its trigger (never Escape Recovery, never an abandonment), so no disarm here:
    // the recording's own ending disarms cancel as for any stop. Only the session that press
    // started, and only while it is still the one running, as for the lock (#1631): a dismissal
    // must never end a newer take or one still transcribing.
    hotkeyService.onDismissRecording = { [weak self, weak starter, weak finalizer] sessionID in
      guard let starter, let finalizer else {
        Self.reportNilCollaborator(callback: "onDismissRecording")
        return
      }
      guard starter.activeDriver.continuingSessionID == sessionID,
        self?.joinedSessionID != sessionID
      else { return }
      await finalizer.cancel(trigger: .otherKeyInterference)
    }
    // #3544 P4 (D4): Secure Input paused the other-key rule for this dictation. Shown inside the
    // live recording panel (no focus change, no sound), only on the session that start produced.
    hotkeyService.onSecureInputPausedKeyFeatures = { [weak starter, weak finalizer] sessionID in
      guard let starter, let finalizer else {
        Self.reportNilCollaborator(callback: "onSecureInputPausedKeyFeatures")
        return false
      }
      guard starter.activeDriver.continuingSessionID == sessionID else { return false }
      return finalizer.recordingOverlay.showInPanelNotice(.secureInputActive, dismissAfter: 5.0)
    }
    // #3973 C1: a press waiting for its engine turn, or starting up after it, has no recording
    // yet, so the lifecycle coordinator's per-state arming leaves cancel off; arm it for that
    // time, and on the way out hand the decision back to the policy for whatever the driver is
    // doing now.
    starter.pendingRequests.onWaitingChanged = { [weak starter, weak hotkeyService] waiting in
      guard let starter else { return }
      hotkeyService?.setCancelHotkeyEnabled(
        waiting || CancelAffordancePolicy.isShortcutEnabled(state: starter.activeDriver.state))
    }
    hotkeyService.onIsProcessing = { [weak starter] in
      starter?.isProcessing ?? false
    }
    // #5331 Phase B: the held-key paste wait. A record press during it ends it and starts a new
    // take; cancel stays armed while it or a waiting press stands; quit admission ends it.
    let heldKeyWait = HeldKeyPasteWait.shared
    hotkeyService.onProcessingPressMayHandOff = { heldKeyWait.end(.newPress) }
    hotkeyService.extraCancelArming = { [weak starter] in
      heldKeyWait.isActive || (starter?.pendingRequests.isActive ?? false)
    }
    heldKeyWait.onActiveChanged = { [weak starter, weak hotkeyService] active in
      // The old take has stopped recording: its gesture (a hands-free lock that auto-stopped)
      // retires, so the next record press is a fresh start, not a stop of the old take.
      if active { hotkeyService?.setRecordingActive(false) }
      guard let starter else { return }
      hotkeyService?.setCancelHotkeyEnabled(
        CancelAffordancePolicy.isShortcutEnabled(state: starter.activeDriver.state))
    }
    heldKeyWait.cancelKeyIsDown = { [weak hotkeyService] in
      hotkeyService?.cancelKeyReadsDown() ?? false
    }
    heldKeyWait.admissionClosed = { [weak starter] in starter?.pendingRequests.isClosed ?? false }
    // #1631: publish the hands-free lock only when the session the press started
    // is still the one running. Services owns the press bookkeeping but cannot
    // see pipeline state, so AppKit answers this one fact. A mismatched or nil id
    // means the accepted session is gone (ended, or replaced by one a toolbar
    // press started), and a lock for it would be a lie.
    hotkeyService.onLockRequested = { [weak starter, weak finalizer] sessionID in
      guard let starter, let finalizer else {
        Self.reportNilCollaborator(callback: "onLockRequested")
        return .unavailable
      }
      guard starter.activeDriver.continuingSessionID == sessionID else { return .notLockable }
      finalizer.markLocked()
      return .published
    }
  }

  /// Carbon `RegisterEventHotKey` only delivers events while the
  /// `NSApplication` event loop is running. AppDelegate calls this from
  /// `applicationDidFinishLaunching` once that is the case. Unconditional
  /// behavior preserved from the former root state —
  /// no onboarding gate (the `:221` onboarding check in AppDelegate is
  /// for the `settingsSnapshot` telemetry event, not for hotkey start).
  func startIfEnabled() {
    if settings.hotkeyEnabled { hotkeyService.start() }
  }

  /// Pause Carbon hotkey delivery so the Settings / Onboarding hotkey
  /// recorder can capture raw key combos without firing dictation.
  func suspend() { hotkeyService.suspend() }

  /// Resume Carbon hotkey delivery after a recorder UI closes.
  func resume() { hotkeyService.resume() }

  private static func reportNilCollaborator(callback: String) {
    SentryBreadcrumb.captureError(
      NilCollaboratorError(callback: callback),
      category: .pipelineDispatchFailed, stage: "recording",
      extra: ["callback": callback])
  }

  // `internal` (widened from `private` in #1525 PR H, only after measuring —
  // widening first would have corrupted the baseline). A `private`-or-narrower
  // type's bridged domain falls back to the bare simple type name
  // (`SentryBreadcrumb.structuredDescriptor`'s `(unknown context at ...)`
  // branch), never the module- or class-qualified name — so this widening
  // never changes what was already shipping.
  internal struct NilCollaboratorError: Error, CustomStringConvertible {
    let callback: String
    var description: String {
      "HotkeyController callback \(callback) observed nil collaborator during app lifetime"
    }
  }
}

// MARK: - Sentry identity

/// Pins the Sentry grouping key to the exact string this type has been
/// sending in production (#1525 PR H), mirroring `HeartPathError`'s shipped
/// pattern (#1524). Fresh 90-day Sentry search found no matching issue, so
/// this pin carries zero re-grouping risk against that window.
extension HotkeyController.NilCollaboratorError: StableSentryErrorIdentity {
  var sentryFingerprintDescriptor: String { "NilCollaboratorError#1" }
  var sentrySemanticID: String { "hotkey.nil_collaborator" }
}
