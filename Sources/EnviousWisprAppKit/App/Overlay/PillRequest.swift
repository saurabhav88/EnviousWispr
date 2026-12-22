import CoreGraphics
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

// The typed pill boundary (#2292 Phase 1, chunk C1). This file is the FINAL
// caller-facing surface: a request carries everything its presentation needs,
// including the callbacks for every button it draws, so a pill cannot reach the
// screen with a control bound to nobody.
//
// Chunk C1 was a semantic no-op port: `PillAction` and `PillEffect` moved here
// from the overlay's shared vocabulary file under new names with their behavior
// unchanged. That file was itself split and deleted by #2375 Phase 3; what
// remained of it now lives in `PillDefinition.swift`, `PillExpiry.swift` and
// `OverlayPlacementState.swift`.
// `OverlayRequest` stayed behind until C5c, which deleted it — the reducer now
// speaks one vocabulary rather than a pipeline enum and a feature enum that both
// declared `passiveChip` and `bluetoothAwareness`.

/// A named offer always includes both choices. A generic tip can never
/// turn into consent by acknowledging it.
enum FastBluetoothOffer {
  case choice(deviceName: String, enable: @MainActor () -> Void, notNow: @MainActor () -> Void)
  case confirmation(deviceName: String, undo: @MainActor () -> Void)

  var deviceName: String {
    switch self {
    case .choice(let name, _, _), .confirmation(let name, _): name
    }
  }

  var confirmed: Bool {
    if case .confirmation = self { return true }
    return false
  }

  @MainActor func enable() { if case .choice(_, let action, _) = self { action() } }
  @MainActor func notNow() { if case .choice(_, _, let action) = self { action() } }
  @MainActor func undo() { if case .confirmation(_, let action) = self { action() } }
}

// MARK: - What the user did

/// Something the USER did to a live presentation.
///
/// Every one of these is a button the shipped pill already offers. They are
/// gathered here because the director holds **exactly one** active action
/// binding for the current presentation, rather than the eight
/// `set*Handler` closure fields the panel keeps alive for the app's lifetime
/// whether or not the pill that uses them is showing.
/// **Every case here is a button the shipped pill offers, and every case carries
/// the fact its handler needs.** Three rounds of review each found one place
/// where a bare enum case had thrown away something the feature depends on, so
/// the whole surface was then enumerated at once rather than waiting for a
/// fourth. The panel's own handler fields are the authority
/// (`05411427:Sources/EnviousWisprAppKit/App/RecordingOverlayPanel.swift`); each row below names the field it
/// replaces.
enum PillAction: Equatable, Sendable {
  /// grantHandler.
  case grantAccessibility
  /// #2549: the "Open Settings" button on the microphone-permission-denied
  /// notice pill. Named for what it does (open the Microphone privacy pane, or
  /// re-request access if not yet asked — `PermissionsService.requestMicrophoneAccessOrOpenSettings()`
  /// decides which), not for the handler field, matching every other case here.
  case openMicrophoneSettings
  /// #4601: the "How to fix" button on the microphone-not-responding notice pill. Opens the
  /// help section (`DictationNarrator.microphoneNotRespondingHelpURL`); never the permission
  /// settings `openMicrophoneSettings` opens.
  case openMicrophoneHelp
  case chooseMeetingSummaryEngine
  /// #5043: Not now on the meeting summary limit card.
  case dismissMeetingSummaryLimit
  /// discardRecoveryHandler.
  case discardRecovery(RecoveryDiscardOffer?)
  /// onEscapeRecoveryPaste, which takes the `CancelUndoPayload`.
  ///
  /// **Carries the transcript id, and the first version did not.** The director
  /// holds the payload and compares this id against the one it took custody of
  /// when the pill was raised, so a press for a transcript it no longer holds
  /// forwards nothing. A bare case would have delivered "the user pressed Undo"
  /// with nothing to undo.
  case pasteEscapeRecovery(transcriptID: UUID)
  /// passiveChipLockHandler.
  case lockLanguage
  /// passiveChipDismissHandler.
  case dismissChip
  /// bluetoothAwarenessGotItHandler.
  ///
  /// **Distinct from `closeBluetoothAwareness`, and collapsing them lost real
  /// telemetry.** `BluetoothAwarenessPresenter` emits `.dismissed/.gotIt` versus
  /// `.dismissed/.closed`: acknowledging the card and closing it
  /// are different user answers and the dashboard reads them apart.
  case acknowledgeBluetoothAwareness
  /// bluetoothAwarenessCloseHandler.
  case closeBluetoothAwareness
  /// bluetoothAwarenessAdjustSettingsHandler.
  case openBluetoothSettings
  case enableFastBluetooth
  case deferFastBluetooth
  case undoFastBluetooth
  /// #996 auto-learn: the Undo pill's Undo button. Carries the pill's own UUID
  /// so a press on a pill the slot no longer shows undoes nothing.
  case undoLearnedCorrection(pillID: UUID)
  /// #4675: the Undo pill's × button. Closes the pill and keeps the word. Carries the pill's
  /// own UUID like Undo, so a press on a pill the slot no longer shows closes nothing. The
  /// pill still never takes keyboard focus; this is a click, not a key.
  case dismissLearnedCorrection(pillID: UUID)
  /// #3438: the AI polish setup card's "Finish setup".
  case finishPolishSetup
  /// #3438: the AI polish setup card's "Not now". Distinct from Finish setup: the two are
  /// different answers, reported apart (`polish_setup.prompt` card rows).
  case dismissPolishSetup
  /// #5073: the remote desktop paste discovery card's "Open Settings".
  case openRemoteDesktopSettings
  /// #5073: the remote desktop paste discovery card's "Don't show again".
  case dontShowRemoteDesktopDiscoveryAgain
  /// #1454: the AI polish setup card's secondary button ("Pick another model" on the Apple
  /// Intelligence card on macOS 26). Also the menu-bar choice for it.
  case choosePolishSetupModel
  /// #5582: the star card's "Star on GitHub".
  case starOnGitHub
  /// #5582: the star card's "No thanks".
  case dismissStarParty
}

// MARK: - What the director must tell a feature owner

/// A side effect the director must forward to a feature owner, beyond changing
/// what is on screen.
///
/// **These exist because a feature keeps state the overlay does not own, and
/// clearing only the overlay's copy leaves the feature's stale.**
/// `LanguageSuggestionPresenter.currentChip` is cleared by a
/// generation-gated call, and the escape-recovery payload is taken
/// by transcript id — neither is reachable from "the slot is now empty".
///
/// An array rather than a field per occasion: a field dedicated to expiry alone would
/// needed a sibling the moment the recording-intent observer was wired, and
/// accreting one field per occasion is how the type this migration deletes grew
/// its 33 stored properties. Usually empty; at most a couple, emitted in order.
enum PillEffect: Equatable, Sendable {
  /// passiveChipAutoDismissHandler, which takes the generation.
  case languageChipExpired(generation: UInt64)
  /// setRecordingIntentObserver. Fires when the recording pill
  /// arrives or leaves. Nothing in the first model expressed it at all.
  case recordingStateChanged(Bool)
  /// #996 auto-learn: an admitted Undo pill left the screen in its `.learned`
  /// phase without Undo being pressed (dwell fired, × pressed, replaced by another
  /// learned pill, or displaced). The director routes it to the pill's own
  /// binding, which tells the learned coordinator to drop its Undo record.
  /// Emitted at most once per presentation identity. A result phase leaving
  /// is not reported: there was no Undo left to offer.
  case correctionLearnedEnded(pillID: UUID, presentation: PresentationID)
  /// #5087: the 3-second remote desktop discovery card expired naturally, so its presenter
  /// clears its `current` receipt immediately without waiting for the next reconcile.
  case remoteDesktopDiscoveryExpired(presentation: PresentationID)
}

// MARK: - The typed request

/// The five values a recording pill needs, travelling together.
///
/// **They travel together because splitting them made a wrong first frame
/// expressible.** The shipped panel takes the lock in the same call that shows
/// the pill and commits it before drawing; supplying it separately afterwards
/// renders unlocked and morphs a frame later, which loses hands-free lock
/// silently when a caller forgets.
@MainActor
struct RecordingPillInput {
  let audioLevel: Float
  let levelSampleProvider: () -> AudioLevelSample
  let recordingElapsedProvider: () -> TimeInterval?
  let isLocked: Bool

  init(
    audioLevel: Float,
    levelSampleProvider: @escaping () -> AudioLevelSample,
    recordingElapsedProvider: @escaping () -> TimeInterval?,
    isLocked: Bool
  ) {
    self.audioLevel = audioLevel
    self.levelSampleProvider = levelSampleProvider
    self.recordingElapsedProvider = recordingElapsedProvider
    self.isLocked = isLocked
  }
}

/// A real notice keeps the attempt it offered. A preview has only a harmless local handler.
struct RecoveryDiscardControl {
  let offer: RecoveryDiscardOffer?
  let isStillWanted: (() -> Bool)?
  let perform: () -> Bool

  static func preview(_ action: @escaping () -> Void) -> Self {
    Self(offer: nil, isStillWanted: nil) {
      action()
      return true
    }
  }
}

/// One thing to put on screen, carrying everything that presentation needs.
///
/// **Interactive cases carry their callbacks as non-optional associated values,
/// which is the entire point of the type.** The binding used to arrive through a
/// separate `actions:` parameter that defaulted to nothing, so a caller that
/// should have passed one compiled silently without it and the pill rendered a
/// button that reached nobody. Here the omission does not compile.
///
/// **Not `Equatable` and not `Sendable`**, because the interactive cases hold
/// closures and erasing them to regain equality would be inventing a comparison
/// nothing needs: no site in `Sources` or `Tests` compares a request. Requests
/// stop at the director boundary, which translates them into the equatable
/// reducer events the reducer and its tests actually assert on.
@MainActor
enum PillRequest {

  // Pipeline-owned: raised by the dictation pipeline, no user controls.
  case recording(RecordingPillInput)
  case processing(phase: ProcessingPhase)
  case clipboardFallback
  case remoteClipboardFallback
  case screenSharingClipboardNotice(verifiedOff: Bool)
  case warning(reason: RecordingWarningReason)
  case error(reason: TerminalNoticeReason)
  /// #2664: `hint` is presentation-only (the device name for a multi-input
  /// interface). nil means "resolve it at admission through the director's
  /// `advisoryHint` closure"; a supplied hint wins, so a test can present a
  /// hinted advisory without a device list.
  case advisory(reason: TerminalAdvisoryReason, hint: MultiInputAdvisoryHint? = nil)
  case interruption(reason: TerminalNoticeReason)
  case cachingModel(engineLabel: String)
  case engineReady
  case recoverySucceeded
  case importStatus(message: String)

  // Feature-owned: raised by a feature that owns the buttons it draws.
  case meetingSummaryLimit(
    provider: LLMProvider, isStillWanted: @MainActor () -> Bool,
    onChooseEngine: @MainActor () -> Void
  )
  case accessibilityNotice
  /// #5005 §3.7: the same notice for a Record and translate take that ended untranslated: the
  /// toast (or its copied fallback) also says the translation fact.
  case accessibilityNoticeUntranslated
  case recoveryNotice(RecoveryDiscardControl)
  case languageChip(
    payload: LanguageChipPayload,
    onLock: () -> Void,
    onDismiss: () -> Void,
    onExpire: () -> Void
  )
  case bluetoothAwareness(
    onAcknowledge: () -> Void,
    onClose: () -> Void,
    onOpenSettings: () -> Void,
    offer: FastBluetoothOffer? = nil
  )
  /// #3546 A3: a Parakeet Ultra upgrade pill. No buttons; the reducer admits it only on an
  /// idle pipeline with an empty slot or one already holding an upgrade pill. `isStillWanted`
  /// is read immediately before a deferred first render: false (the download stopped, the
  /// switch already settled) rolls it back unrendered and unannounced.
  case parakeetUpgrade(ParakeetUpgradePillModel, isStillWanted: () -> Bool)
  /// #4845 LIFE-5: "AI polish download complete". The upgrade pill's admission (idle pipeline,
  /// empty slot) and the same pre-render question: false (the selection or the server changed)
  /// rolls it back unrendered and unannounced.
  case polishDownloadComplete(PolishDownloadPillModel, isStillWanted: () -> Bool)
  /// #3438: the card after a dictation whose AI polish did not run because its chosen model is
  /// not set up. A feature: the slot only while the pipeline is idle, never displacing another
  /// feature, persisting until answered or replaced.
  case polishSetupCard(
    model: PolishSetupCardModel,
    onFinishSetup: () -> Void,
    onNotNow: () -> Void,
    onChooseModel: () -> Void = {}
  )
  /// #5073/#5087: the once-per-launch card shown when dictating into a recognized third-party
  /// remote desktop app while `remoteDesktopPasteMode == .off`. Auto-dismisses after 3 seconds.
  case remoteDesktopDiscovery(
    model: RemoteDesktopDiscoveryCardModel,
    isStillWanted: @MainActor () -> Bool,
    onOpenSettings: () -> Void,
    onDontShowAgain: () -> Void,
    onExpire: () -> Void
  )
  /// #5582: the one-time card that celebrates the person's words and asks for a GitHub star.
  /// Admitted only on an idle, EMPTY slot; stays until answered or replaced. `isStillWanted` is
  /// read once, immediately before the draw, and its owner saves "shown" there.
  case starParty(
    model: StarPartyCardModel,
    isStillWanted: @MainActor () -> Bool,
    onStar: () -> Void,
    onNoThanks: () -> Void
  )
  case escapeRecovery(
    payload: CancelUndoPayload,
    onPaste: (CancelUndoPayload) -> Void
  )
  /// #996 auto-learn: the three-second Undo pill for a word just saved.
  /// `isStillWanted` is read immediately before a deferred first render
  /// commits (the coordinator may have replaced its Undo record meanwhile):
  /// false means the offer is rolled back unrendered and unannounced.
  /// `onUndo` fires at most once, for the pill's own id; `onEnded` fires once
  /// when the `.learned` phase leaves the screen without Undo.
  case correctionLearned(
    model: LearnedCorrectionPillModel,
    isStillWanted: () -> Bool,
    onUndo: () -> Void,
    onEnded: () -> Void
  )
  /// #996 auto-learn: `Couldn’t save “<canonical>”`, three seconds, no button.
  case correctionLearnedSaveError(LearnedCorrectionSaveError)
  /// #3106 PR B: the clipboard-fallback notice for `takeID`, whose paste went nowhere and whose
  /// words the cleanup kept. Admitted only on an idle, EMPTY slot. `isStillWanted` is read
  /// immediately before a deferred first render: false (a newer take, or the user copied) rolls
  /// it back unrendered and unannounced.
  /// #5005: `untranslated` is an Escape Recovery Undo of a Record and translate take whose
  /// translation failed: the same notice, its words adding the translation sentence.
  /// `latestDictationTake` (#5005): raised by the dictation owner for the latest accepted take,
  /// the only requester whose take owns a completion warning on screen; an Undo or Paste Last
  /// never is.
  case retainedClipboardFallback(
    takeID: String, reason: ClipboardFallbackReason = .standard, untranslated: Bool = false,
    latestDictationTake: Bool = false, isStillWanted: () -> Bool)
  /// #5005: the translation warning after an Escape Recovery Undo pasted a Record and translate
  /// take whose translation failed. The completion kept its Undo offer instead of warning, so the
  /// warning comes when Undo delivers. Admitted exactly as `retainedClipboardFallback` is (idle
  /// pipeline, EMPTY slot, `isStillWanted` before a deferred first render), never through
  /// `.warning`, which would replace a live recording or processing pill.
  case retainedTranslationWarning(takeID: String, isStillWanted: () -> Bool)
}

// MARK: - What a caller gets back, and what it may change afterwards

/// Proof that a specific presentation was accepted, and the only safe way to ask
/// about it later.
///
/// A feature owner that presented a pill and then wants to dismiss "its" pill
/// must not dismiss whatever is on screen now — a successor may have replaced
/// it. The receipt names the presentation it was issued for, so
/// `dismissIfCurrent` is a no-op once the slot has moved on. `present` returns
/// nil when the request was refused, which is itself the answer to "did mine
/// get shown".
struct PillReceipt: Hashable, Sendable {
  let presentationID: PresentationID
}

/// A change to the presentation already on screen, distinct from replacing it.
///
/// Both cases are morphs of a live recording pill rather than new
/// presentations, which is why they are not `PillRequest` cases: a new request
/// would take a new identity and re-run placement.
enum PillUpdate: Equatable, Sendable {
  case recordingLock(Bool)
  case inPanelNotice(RecordingNoticeReason, dismissAfter: Double?)
  /// #4841: clear the live recording pill's notice only if it is of this kind.
  case clearInPanelNotice(RecordingNoticeKind)
  /// #3546 A3: new download progress for the Parakeet Ultra downloading pill, if current.
  case parakeetUpgradeProgress(fraction: Double)
}

/// Whether dismissing speaks.
///
/// **Silent is not a convenience, it is a correctness case.** Chip dismissal
/// bypasses the "Recording complete" screen-reader announcement that the hidden
/// intent otherwise posts, because nothing was recording.
enum PillDismissal: Equatable, Sendable {
  case announced
  case silent
}

/// Whether a request reached the screen.
///
/// **A receipt cannot answer this, and that is a fact about time rather than a
/// design choice** (#2292, PR #2370). `present` returns synchronously; the FIRST
/// presentation of a launch is handed to the host a run loop later, because
/// building the hosting view inside the status-item menu's dismiss animation
/// causes a re-entrant layout cycle and SIGABRT. So at the moment `present`
/// returns there is nothing truthful it can say about a host call that has not
/// happened.
///
/// The receipt still means what it always meant: the request was ADMITTED and
/// the caller OWNS that presentation. A caller that also needs to know the pill
/// was SEEN — because it is about to spend a once-per-launch allowance, or
/// record that the user was shown something — takes this instead.
enum PillPresentationResult: Equatable, Sendable {
  case presented(PillReceipt)
  case notPresented
}

// MARK: - The façade

/// The whole overlay surface, as its callers see it.
///
/// **Narrow on purpose.** Callers reach a pill through `present` and nothing
/// else: there is no generic event ingress, no way to read what is currently on
/// screen and decide from it, and no separate step that installs a handler after
/// the pill already exists.
@MainActor
protocol OverlayPresenting: AnyObject {

  /// Whether a feature-owned pill would be admitted right now.
  ///
  /// **Never use this to admit a presentation. `present(_:)` is the
  /// authoritative admission transaction** (#2292 C3), and it performs this
  /// same check inside itself, beside the state change. Asking here and then
  /// presenting gives one decision two authorities, which is the defect this
  /// phase removes — not a timing window, since both are synchronous on the
  /// MainActor.
  ///
  /// It survives for exactly one caller: Bluetooth's tips-disabled
  /// `suppressed_by_setting` metric, which counts users who would OTHERWISE
  /// have qualified and had a clear slot. That is an eligibility snapshot for a
  /// dashboard, not an admission.
  var featureSlotIsAvailable: Bool { get }

  /// Show `request`, returning its receipt, or nil when it was refused.
  @discardableResult
  func present(_ request: PillRequest) -> PillReceipt?

  /// Present, and hear exactly once whether it reached the screen.
  ///
  /// `onResult` fires exactly once per call, on every path: admission refused,
  /// host refused, a deferred presentation superseded before it rendered, or
  /// presented. **Commit anything a user would notice inside the `.presented`
  /// arm, never on the receipt alone** — a Bluetooth card that spends its
  /// once-per-launch allowance on a pill the host refused is a tip nobody sees
  /// and a telemetry row saying they did.
  @discardableResult
  func present(
    _ request: PillRequest,
    onResult: @escaping (PillPresentationResult) -> Void
  ) -> PillReceipt?

  /// Change the presentation already on screen.
  func update(_ update: PillUpdate)

  /// Dismiss whatever is on screen.
  func dismissCurrent(_ mode: PillDismissal)

  /// Dismiss only if `receipt` still names the current presentation.
  func dismissIfCurrent(_ receipt: PillReceipt)

  /// Whether `receipt` still names the current presentation.
  func isCurrent(_ receipt: PillReceipt) -> Bool
}
