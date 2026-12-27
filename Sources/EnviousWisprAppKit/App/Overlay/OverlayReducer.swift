import CoreGraphics
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

// The sole authority for WHAT occupies the overlay slot (#2292, chunk C2).
//
// Deliberately free of AppKit. It decides; it never draws, never touches a
// window, and never schedules anything. That is what makes the arbitration
// rules — which are today spread across a shared `currentIntent` slot, an
// importStatusOwnsCurrentSlot computed property, a Bluetooth `isPresented`
// flag and a passive-chip generation counter — assertable in a plain unit test.

/// Everything that can ask for the overlay slot, in one union.
///
/// Five producers reach the overlay today and each arrived through its own
/// entry point on the panel. Naming them as one type is what makes
/// "which of these outranks which" a question with a single written answer.
enum OverlayEvent: Equatable {
  /// The dictation pipeline. Outranks every feature.
  case pipeline(OverlayIntent)
  /// #2664: a pipeline advisory carrying a presentation-only fact the intent
  /// vocabulary must not learn (the multi-input device's name). Reduced through
  /// the SAME arm as `.pipeline(.advisory(reason:))` — same admission, same
  /// priority, same dedup — with the hint threaded to the catalog request.
  case recoveryNotice(RecoveryDiscardOffer?)
  case advisory(reason: TerminalAdvisoryReason, hint: MultiInputAdvisoryHint)
  /// A bulk-import progress pill. A feature, so it takes the slot only while
  /// the pipeline is idle, and only from ITSELF.
  case importStatus(message: String)
  case meetingSummaryLimit(LLMProvider)
  /// The Bluetooth-microphone card. A feature, so it takes the slot only while
  /// the pipeline is idle, and persists until it is replaced.
  case bluetoothAwareness(deviceName: String?, confirmed: Bool = false)
  /// #3438: the AI polish setup card. A feature with the Bluetooth card's admission: idle
  /// pipeline, free slot, persists until replaced.
  case polishSetupCard(PolishSetupCardModel)
  /// #5073: the remote desktop paste discovery card. Same admission as `polishSetupCard`.
  case remoteDesktopDiscovery(RemoteDesktopDiscoveryCardModel)
  /// #3546 A3: a Parakeet Ultra upgrade pill. Idle pipeline only, and the slot empty or
  /// already holding an upgrade pill (which it replaces).
  case parakeetUpgrade(ParakeetUpgradePillModel)
  /// #3546 A3: new progress for the downloading pill. Morphs it in place, keeping its
  /// identity and its armed dwell; a no-op when the downloading pill is not current, so a
  /// late update can never bring back a pill that already left.
  case parakeetUpgradeProgress(fraction: Double)
  /// #4845 LIFE-5: the AI polish download completion pill. Idle pipeline and an empty slot only.
  case polishDownloadComplete(PolishDownloadPillModel)
  /// #5582: the one-time star card. Idle pipeline and an empty slot only.
  case starParty(StarPartyCardModel)
  /// A notice that morphs a LIVE recording pill rather than replacing it.
  case inPanelNotice(RecordingNoticeReason, dismissAfter: Double?)
  /// #4841: clear the live recording pill's notice only when it is of this kind.
  /// Never touches another kind's notice or its timer; a no-op otherwise.
  case clearInPanelNotice(RecordingNoticeKind)
  /// Hands-free lock engaged or released. updateLockState today; it
  /// morphs the live recording pill and does nothing otherwise. The first model
  /// carried `isLocked` on the presentation with no event able to change it.
  case lockStateChanged(Bool)
  /// The user pressed something on the presentation identified by this id.
  case action(PresentationID, PillAction)
  /// Hover began or ended on the presentation identified by this id.
  case hoverChanged(PresentationID, Bool)
  /// The expiry armed for this id fired.
  case expiryFired(PresentationID)
  /// The IN-PANEL NOTICE's dwell armed for this id fired. The pill stays.
  case inPanelNoticeExpiryFired(PresentationID)
  /// #996 auto-learn: the coordinator saved a word and offers Undo. A feature:
  /// idle pipeline, and the slot empty or holding ANOTHER learned pill (which
  /// it replaces); never displaces anything else. A result-phase model is
  /// refused: results are morphs of the pill on screen.
  case correctionLearned(LearnedCorrectionPillModel)
  /// #996 auto-learn: morph the still-`.undoPending` learned pill for `pillID` into a
  /// result phase (`.undone` 1.5 s, `.undoError` 3 s), same identity, button
  /// gone; a stale pair, or a pill that is not Pending, is a no-op.
  case correctionLearnedResult(pillID: UUID, presentation: PresentationID, phase: LearnedCorrectionPillModel.Phase)
  /// #996 auto-learn: close the still-current learned pill for `pillID`
  /// without a result line; a stale id is a no-op.
  case correctionLearnedClose(pillID: UUID)
  /// #996 auto-learn: `Couldn’t save “<word>”`, a three-second notice with no
  /// button; a feature route, admitted like the pill.
  case correctionLearnedSaveError(LearnedCorrectionSaveError)
  /// #3106 PR B: the late clipboard-fallback notice for a take whose paste went nowhere. Admitted
  /// ONLY on an idle pipeline with an EMPTY slot, except that it replaces a failed translation's
  /// warning for the same take with its untranslated words (#5005).
  /// #5005: `untranslated` picks the notice's untranslated words (an Escape Recovery Undo of a
  /// take whose translation failed).
  case retainedClipboardFallback(
    takeID: String, reason: ClipboardFallbackReason = .standard, untranslated: Bool = false,
    latestDictationTake: Bool = false)
  /// #5005: the translation warning after an Escape Recovery Undo pasted an untranslated take.
  /// Admitted exactly as `retainedClipboardFallback` is; it never replaces anything.
  case retainedTranslationWarning(takeID: String)
}

/// What the director should do to the single armed expiry.
///
/// **Three states, because two cannot express the difference between "leave the
/// timer alone" and "cancel it".** An optional would collapse them:
/// reading `nil` as cancel makes every stale or no-op
/// event kill a live timer, and reading it as unchanged leaves a hovered pill's
/// timer running so hover-pause does nothing at all. Cloud review named it, and
/// it is exactly the hazard I had flagged as my own least-confident change.
/// What the single armed timer is counting down.
///
/// **One timer, two things it can end.** A presentation's own dwell and the
/// #1060 in-panel notice's `dismissAfter` are both "arm a timer for this id",
/// and without this the director could not tell them apart — so the notice's
/// timer was never armed at all and `dismissAfter: 4.0` reached the model and
/// was never read. A dwell that never fires is a banner that stays until the
/// recording ends.
enum OverlayExpiryTarget: Equatable, Sendable {
  case presentation
  case inPanelNotice
}

enum OverlayExpiryCommand: Equatable {
  /// Leave whatever is armed alone. The correct answer for every dropped stale
  /// event, which is most of them.
  case unchanged
  /// Disarm and arm nothing: the presentation went away, or hover paused it.
  case cancel
  case arm(id: PresentationID, seconds: Double, target: OverlayExpiryTarget)
  /// Freeze the armed dwell and keep what was left (`HoverPolicy.resume`). Unlike
  /// `.cancel`, the remainder survives for a later `.resume`.
  case pause
  /// Start the frozen dwell again with `max(remaining, floorSeconds)` left. Like
  /// `.arm`, it begins only once the host has accepted the presentation.
  case resume(id: PresentationID, floorSeconds: Double)
  /// Undo was accepted: replace the running or frozen remainder of THIS presentation with
  /// `max(remaining, minimumSeconds)` (#4675, plan §3.2b.4). Unlike `.arm` and `.resume`, the
  /// director applies it only once the host has ACCEPTED the Pending morph and the slot still
  /// holds that morph, never at plan time.
  case enterPending(id: PresentationID, minimumSeconds: Double)
}

/// What the director must do to make reality match the reducer's decision.
///
/// A PLAN, not a mutation: the reducer returns it and the director performs it.
/// Keeping the decision and the effect apart is what lets a test drive a whole
/// dictation's worth of events and assert on the resulting sequence without a
/// window server, a run loop, or a clock.
struct OverlayPlan: Equatable {
  /// What should occupy the slot now. `nil` means the slot is empty.
  let presentation: PillDefinition?
  /// True when the host must apply `presentation`.
  ///
  /// False leaves the window's content unchanged; it does NOT mean the plan is
  /// empty. Expiry commands, delivered actions and effects all remain operative
  /// on a `didChange == false` plan — a hover cancels a timer without touching
  /// a pixel. The first version's comment said "the reducer deliberately ignored
  /// this event", which stopped being true the moment hover and action plans
  /// began carrying commands.
  let didChange: Bool
  /// What to do with the single armed expiry.
  let expiryCommand: OverlayExpiryCommand
  /// An action the director should forward to the feature that owns it. The
  /// director holds exactly ONE active binding, so this is at most one.
  let deliverAction: PillAction?
  /// Side effects for feature owners that keep their own state. Usually empty.
  let effects: [PillEffect]
  /// What a screen reader should say, and how loudly.
  ///
  /// **On the PLAN rather than on the presentation, because `.hidden` has no
  /// presentation and still announces "Recording complete".** Fifteen of the
  /// sixteen would sit naturally on the presentation and the sixteenth cannot,
  /// so the presentation is the wrong home for all of them.
  ///
  /// Not a `PillEffect` either: effects are delivered to the composition
  /// root's closure, and posting an accessibility notification is not the
  /// composition root's job — it is part of presenting, which the director does.
  let announcement: OverlayAnnouncement?

  static func == (a: OverlayPlan, b: OverlayPlan) -> Bool {
    a.presentation == b.presentation && a.didChange == b.didChange
      && a.expiryCommand == b.expiryCommand && a.deliverAction == b.deliverAction
      && a.effects == b.effects && a.announcement == b.announcement
  }

  static let noChange = OverlayPlan(presentation: nil, didChange: false)

  init(
    presentation: PillDefinition?, didChange: Bool,
    expiryCommand: OverlayExpiryCommand = .unchanged,
    deliverAction: PillAction? = nil,
    effects: [PillEffect] = [],
    announcement: OverlayAnnouncement? = nil
  ) {
    self.presentation = presentation
    self.didChange = didChange
    self.expiryCommand = expiryCommand
    self.deliverAction = deliverAction
    self.effects = effects
    self.announcement = announcement
  }
}

/// The reducer's own memory. Small on purpose: if this grows a per-kind field
/// collection it has become the thing it replaced.
struct OverlayState: Equatable {
  /// What occupies the slot, or nil.
  private(set) var current: PillDefinition?
  /// The last presentation to leave by its own timer, until another presentation or hide.
  private(set) var lastNaturalExpiry: PresentationID?
  /// The last pipeline intent seen. A feature may take the slot only while this
  /// is `.hidden`, which is the arbitration rule the shipped code spells out
  /// separately at every feature.
  private(set) var pipelineIntent: OverlayIntent = .hidden
  /// True while the pointer is inside the current presentation. A hovered
  /// presentation does not expire.
  private(set) var isHovered = false
  /// Hands-free lock, which OUTLIVES any one presentation.
  ///
  /// Shipped updateLockState sets the shared lock channel
  /// unconditionally with no recording guard, and `show(...)` takes an
  /// `isRecordingLocked:` argument so a pill is born locked rather than
  /// rendering unlocked and morphing a frame later. The first model held
  /// `isLocked` only inside the presentation and always started it `false`,
  /// which loses both: a lock set between dictations was dropped, and a locked
  /// start would have flashed unlocked.
  private(set) var isLocked = false

  /// Whether a FEATURE may take the slot right now.
  ///
  /// **THE arbitration rule, stated once and owned by state** (#2292 C5c). It
  /// used to be re-derived at every feature — import status read
  /// `currentIntent == .hidden && …`, Bluetooth kept its own `isPresented` flag,
  /// the chip kept a generation counter — and nothing held those three to the
  /// same answer. Two conditions, both required: the pipeline is idle, and no
  /// other feature already holds the slot.
  ///
  /// The second half is not redundant. A feature does not touch `pipelineIntent`,
  /// so a card or a chip on screen leaves it `.hidden`, and idleness alone would
  /// let either be replaced by the next feature to ask.
  var featureSlotIsAvailable: Bool {
    guard pipelineIntent == .hidden else { return false }
    switch current?.content {
    case .bluetoothAwareness, .languageChip, .polishSetupCard, .remoteDesktopDiscovery,
      .starParty:
      return false
    // #996 auto-learn: the Undo pill's own route may replace it (another
    // learned pill or the save-error notice); no other feature may. It leaves
    // on its own dwell, an Undo, or the pipeline.
    case .correctionLearned: return false
    default: return true
    }
  }

  /// Whether the learned-word pill may show now: an idle pipeline and a place that is empty or
  /// already holds a learned pill. Narrower than `featureSlotIsAvailable`: this pill never
  /// displaces a notice. The reducer admits by this rule and a waiting offer asks it (#5708).
  var learnedPillMayShow: Bool {
    guard pipelineIntent == .hidden else { return false }
    guard let current else { return true }
    if case .correctionLearned = current.content { return true }
    return false
  }

  /// #5073: the remote desktop discovery card may take an idle feature slot OR replace the
  /// completing take's `.processing` pill in a single reducer transition, preserving the user's
  /// dragged pill placement without bypassing slot protection for other occupants.
  var canAdmitRemoteDesktopDiscovery: Bool {
    if case .processing = pipelineIntent { return true }
    return featureSlotIsAvailable
  }

  /// How many times the SLOT has changed hands (#2375 C3a).
  ///
  /// **A slot revision, not a whole-state one, and the narrowing is a product
  /// decision rather than an optimisation.** A prepared recording is discarded
  /// when this moves between PREPARE and COMMIT. Two of `set`'s eleven callers
  /// are a hover change and a lock-only change with no presentation; neither can
  /// conflict with committing a fresh recording, and discarding on either means a
  /// recording pill that never appears. `CLAUDE.md` puts "dictation works 100% of
  /// the time it physically can" above every other audio decision, so an
  /// over-eager invalidation is the more expensive error here.
  ///
  /// A lock morph on a LIVE recording changes `current` and therefore does
  /// advance this, so no real slot conflict is missed.
  private(set) var slotRevision: UInt64 = 0

  fileprivate mutating func set(
    current: PillDefinition?, pipelineIntent: OverlayIntent? = nil, isHovered: Bool? = nil,
    isLocked: Bool? = nil
  ) {
    // **Compare VALUES, never "was a parameter supplied".** `set(current:isHovered:)`
    // passes the EXISTING current straight through on a hover change, and
    // `set(current:isLocked:)` does the same on a lock-only change, so an
    // increment keyed on the presence of an argument would advance on every hover
    // and silently undo the narrowing above.
    if current != self.current || (pipelineIntent != nil && pipelineIntent != self.pipelineIntent) {
      slotRevision &+= 1
      lastNaturalExpiry = nil
    }
    self.current = current
    if let pipelineIntent { self.pipelineIntent = pipelineIntent }
    if let isHovered { self.isHovered = isHovered }
    if let isLocked { self.isLocked = isLocked }
  }

  fileprivate mutating func hide() {
    set(current: nil, pipelineIntent: .hidden, isHovered: false)
    lastNaturalExpiry = nil
  }

  fileprivate mutating func expire(_ id: PresentationID) {
    hide()
    lastNaturalExpiry = id
  }
}

struct OverlayReducer {
  private(set) var state = OverlayState()

  /// Injected so tests can assert on identity. Production passes the default.
  private let makeID: () -> PresentationID

  init(makeID: @escaping () -> PresentationID = { PresentationID() }) {
    self.makeID = makeID
  }

  mutating func reduce(_ event: OverlayEvent) -> OverlayPlan {
    switch event {
    case .pipeline(let intent):
      return reducePipeline(intent)
    case .recoveryNotice(let offer):
      return reducePipeline(.recoveringLastRecording, recoveryOffer: offer)
    case .advisory(let reason, let hint):
      return reducePipeline(.advisory(reason: reason), advisoryHint: hint)
    case .importStatus(let message):
      return reduceImportStatus(message: message)
    case .meetingSummaryLimit(let provider):
      guard state.pipelineIntent == .hidden, state.current == nil else { return .noChange }
      return admitEntry(PillCatalog.entry(for: .meetingSummaryLimit(provider), id: makeID()))
    case .bluetoothAwareness(let name, let confirmed):
      return reduceBluetoothAwareness(deviceName: name, confirmed: confirmed)
    case .polishSetupCard(let model):
      return reducePolishSetupCard(model)
    case .remoteDesktopDiscovery(let model):
      return reduceRemoteDesktopDiscovery(model)
    case .parakeetUpgrade(let model):
      return reduceParakeetUpgrade(model)
    case .parakeetUpgradeProgress(let fraction):
      return reduceParakeetUpgradeProgress(fraction)
    case .polishDownloadComplete(let model):
      // #4845: never displaces anything; a busy slot leaves the notice for a later attempt.
      guard state.pipelineIntent == .hidden, state.current == nil else { return .noChange }
      return admitEntry(PillCatalog.entry(for: .polishDownloadComplete(model), id: makeID()))
    case .starParty(let model):
      // #5582: never displaces anything; a busy slot leaves the card for a later dictation.
      guard state.pipelineIntent == .hidden, state.current == nil else { return .noChange }
      return admitEntry(PillCatalog.entry(for: .starParty(model), id: makeID()))
    case .inPanelNotice(let reason, let dismissAfter):
      return reduceInPanelNotice(reason, dismissAfter: dismissAfter)
    case .clearInPanelNotice(let kind):
      return reduceClearInPanelNotice(kind)
    case .lockStateChanged(let locked):
      return reduceLockState(locked)
    case .action(let id, let action):
      return reduceAction(id, action)
    case .hoverChanged(let id, let hovering):
      return reduceHover(id, hovering)
    case .expiryFired(let id):
      return reduceExpiry(id)
    case .inPanelNoticeExpiryFired(let id):
      return reduceInPanelNoticeExpiry(id)
    case .correctionLearned(let model):
      return reduceCorrectionLearned(model)
    case .correctionLearnedResult(let pillID, let presentation, let phase):
      return reduceCorrectionLearnedResult(pillID: pillID, presentation: presentation, phase: phase)
    case .correctionLearnedClose(let pillID):
      return reduceCorrectionLearnedClose(pillID: pillID)
    case .correctionLearnedSaveError(let error):
      return reduceCorrectionLearnedSaveError(error)
    case .retainedClipboardFallback(let takeID, let reason, let untranslated, let latest):
      return reduceRetainedClipboardFallback(
        takeID: takeID, reason: reason, untranslated: untranslated, latestDictationTake: latest)
    case .retainedTranslationWarning(let takeID):
      return reduceRetainedTranslationWarning(takeID: takeID)
    }
  }

  // MARK: - The recording transaction

  /// What PREPARE decided, when it decided a fresh recording should start.
  ///
  /// **One-shot, and it publishes NO definition.** It carries only what RESOLVE
  /// and COMMIT need: the identity the pill will have, the effects the director
  /// must route before it may read capability, the sentence to speak, and the
  /// slot revision PREPARE observed. Nothing here has been applied to reducer
  /// state — that is the point of the split.
  struct PreparedRecordingTransition: Equatable, Sendable {
    let id: PresentationID
    let audioLevel: Float
    let effects: [PillEffect]
    let announcement: OverlayAnnouncement?
    /// The slot revision at PREPARE time. COMMIT refuses if it has moved.
    let observedSlotRevision: UInt64
  }

  /// The three things PREPARE can conclude.
  enum RecordingPreparation {
    /// The slot already holds a recording, so this is a same-id morph: the design
    /// is preserved from the live pill, RESOLVE is skipped entirely, and the plan
    /// is final and already applied.
    case morphed(OverlayPlan)
    /// Nothing to do.
    case refused(OverlayPlan)
    /// A fresh recording. Route `effects`, resolve a design, then COMMIT.
    case prepared(PreparedRecordingTransition)
  }

  /// PREPARE: decide admission, identity and effects for a recording WITHOUT
  /// minting a definition (#2375 C3a).
  ///
  /// **This exists because recording composition is not one transaction.** The
  /// shipped ordering routes the recording effect BEFORE reading whether Live
  /// Preview is on, and that ordering is load-bearing: `LivePreviewCoordinator`
  /// applies its model-removal suppression inside `setRecording`, so a capability
  /// read that beats the effect can pick the wide layout for a pill whose preview
  /// is about to resolve disabled — a preview-sized window with nothing in it.
  /// The catalog needs the resolved design as an INPUT to minting, so the mint
  /// has to happen after the effect, which means it cannot happen here.
  ///
  /// **Mutates nothing on the `prepared` path.** A caller that prepares and never
  /// commits leaves the reducer exactly as it found it.
  mutating func prepareRecording(audioLevel: Float) -> RecordingPreparation {
    let intent = OverlayIntent.recording(audioLevel: audioLevel)
    let isNewIntent = state.pipelineIntent != intent
    let announcement = isNewIntent ? PillCatalog.announcement(for: intent) : nil

    // A live recording keeps its identity across audio-level updates, and keeps
    // its DESIGN with it. An `NSPanel` cannot grow mid-recording without a
    // rebuild and a rebuild is the #930 flicker, so re-resolving here would
    // resize a live pill the moment the user changed the setting.
    if let current = state.current,
      case .recording(_, let isLocked, let notice, let design) = current.content
    {
      let updated = PillDefinition(
        id: current.id,
        content: .recording(
          audioLevel: audioLevel, isLocked: isLocked, notice: notice, design: design),
        expiry: current.expiry,
        requestedWidth: current.requestedWidth,
        reservesFixedHeight: current.reservesFixedHeight)
      state.set(current: updated, pipelineIntent: intent)
      return .morphed(
        OverlayPlan(presentation: updated, didChange: true, announcement: announcement))
    }

    // Fresh. `.recordingStateChanged(true)` is emitted here and routed by the
    // director BEFORE it reads capability; COMMIT emits no effects of its own.
    let wasRecording = Self.isRecording(state.current)
    return .prepared(
      PreparedRecordingTransition(
        id: makeID(), audioLevel: audioLevel,
        effects: wasRecording ? [] : [.recordingStateChanged(true)],
        announcement: announcement,
        observedSlotRevision: state.slotRevision))
  }

  /// COMMIT: install the definition the director obtained from the catalog.
  ///
  /// Returns `nil` when the token is stale, which means a newer overlay event
  /// reentered synchronously between PREPARE and COMMIT and is already
  /// authoritative. **A discarded transition is not an error and must not be
  /// retried** — retrying it would install an older pill over a newer one, which
  /// is the stale-first-presentation defect this phase must not introduce.
  ///
  /// **The born-locked rule reads the reducer's CURRENT lock, never one captured
  /// at PREPARE.** That is what makes the narrowed slot revision safe rather than
  /// merely defensible: a lock-only event arriving inside the window does not
  /// advance the slot revision, so it does not invalidate the transition — and
  /// because the lock is read here, its effect is preserved in the pill that
  /// commits rather than lost.
  mutating func commitRecording(
    _ token: PreparedRecordingTransition, definition: PillDefinition
  ) -> OverlayPlan? {
    guard state.slotRevision == token.observedSlotRevision else { return nil }

    var committed = definition
    if state.isLocked,
      case .recording(let level, _, let notice, let design) = definition.content
    {
      committed = PillDefinition(
        id: definition.id,
        content: .recording(audioLevel: level, isLocked: true, notice: notice, design: design),
        expiry: definition.expiry, requestedWidth: definition.requestedWidth,
        reservesFixedHeight: definition.reservesFixedHeight)
    }

    // #996: a learned pill the recording replaces ends here, at COMMIT, not
    // at PREPARE (which may never commit). The recording effect itself went out
    // at RESOLVE and is not repeated.
    let preempted = Self.learnedPillPreempted(by: committed, replacing: state.current)
    state.set(
      current: committed, pipelineIntent: .recording(audioLevel: token.audioLevel),
      isHovered: false)
    return OverlayPlan(
      presentation: committed, didChange: true,
      expiryCommand: Self.command(for: committed),
      // The recording effects went out at RESOLVE, before the capability read.
      // Emitting them again here would tell Live Preview a recording started
      // twice; only the card's end is new information at COMMIT.
      effects: preempted,
      announcement: token.announcement)
  }

  /// What the bridge reconciliation reads.
  ///
  /// **A snapshot rather than a bare boolean, because the exit condition is "did
  /// the world move", which a boolean cannot answer.** Reconciliation routes
  /// `.recordingStateChanged`, and routing calls back into the same boundary that
  /// created the prepare/commit hazard, so reading the answer before the call
  /// proves nothing about the answer after it.
  var recordingReconciliationSnapshot: (revision: UInt64, isRecording: Bool) {
    (state.slotRevision, Self.isRecording(state.current))
  }

  // MARK: - Pipeline

  private mutating func reducePipeline(
    _ intent: OverlayIntent, advisoryHint: MultiInputAdvisoryHint? = nil,
    recoveryOffer: RecoveryDiscardOffer? = nil
  ) -> OverlayPlan {
    // **Announce on a CHANGE of intent, which is the shipped dedup guard's own
    // condition.** The shipped post sits after `guard intent != currentIntent`,
    // so a repeated push is silent — and every production `.recording` push
    // carries `audioLevel: 0` (the real level is PULLED by the view through a
    // provider), so a live dictation announces once rather than per frame.
    //
    // ONE deliberate difference, recorded rather than inherited: the shipped
    // guard has a second clause letting a push through when only the LOCK
    // changed, which re-announces "Recording started" as the user engages
    // hands-free. The lock is its own event here, so that path does not exist,
    // and re-announcing a recording that never stopped is not behaviour worth
    // porting.
    let replacedRecovery = intent == .recoveringLastRecording
      && state.current?.content.recoveryDiscardAction != .discardRecovery(recoveryOffer)
    let isNewIntent = state.pipelineIntent != intent || replacedRecovery
    // #2664: a hinted advisory must be SPOKEN with the device name too, and the
    // intent alone cannot say it — so the announcement comes from the hinted
    // catalog request on that one path. Every other intent is unchanged.
    let announcement: OverlayAnnouncement?
    if !isNewIntent {
      announcement = nil
    } else if intent == .recoveringLastRecording, recoveryOffer != nil {
      announcement = PillCatalog.offeredRecoveryAnnouncement()
    } else if case .advisory(let reason) = intent, let advisoryHint {
      announcement = PillCatalog.announcement(
        for: PillCatalogRequest.advisory(reason: reason, hint: advisoryHint))
    } else {
      announcement = PillCatalog.announcement(for: intent)
    }

    // **The shipped dedup DROPS a repeated intent, it does not merely silence
    // it.** The first version returned a fresh presentation with a new ID and
    // re-armed the expiry, so a duplicate push restarted a notice's dwell and
    // reset SwiftUI identity — the #930 flicker arriving through the guard that
    // exists to prevent it. `.hidden` is exempt because emptying an already
    // empty slot is handled below and must stay a genuine no-op with its own
    // `didChange` accounting.
    if !isNewIntent, intent != .hidden, !Self.isRecordingIntent(intent) {
      return .noChange
    }

    // **A bare `.pipeline(.recording)` may MORPH a live recording and may not
    // START one.** The morph below preserves the current pill's design, so it
    // needs nothing resolved. Starting one does, and `presentation(for:)` returns
    // nil for `.recording`, so a fresh recording arriving here empties the slot
    // rather than minting — which is why the guard after the morph refuses it
    // loudly instead. Production never sends one: `OverlayDirector` uses
    // `prepareRecording`.
    //
    // A live recording pill must keep its identity across audio-level updates,
    // or every metering tick would look like a new presentation and re-arm
    // expiry, re-measure the frame and reset the in-panel notice.
    if case .recording(let level) = intent,
      let current = state.current,
      case .recording(_, let isLocked, let notice, let design) = current.content
    {
      let updated = PillDefinition(
        id: current.id,
        content: .recording(
          audioLevel: level, isLocked: isLocked, notice: notice, design: design),
        expiry: current.expiry,
        requestedWidth: current.requestedWidth,
        reservesFixedHeight: current.reservesFixedHeight)
      state.set(current: updated, pipelineIntent: intent)
      return OverlayPlan(presentation: updated, didChange: true, announcement: announcement)
    }

    if Self.isRecordingIntent(intent) {
      // Reached only when the slot does not already hold a recording, i.e. a
      // FRESH one. Refusing loudly beats emptying the slot, which is what falling
      // through to the nil branch below would do — a dictation that starts and
      // shows nothing, on the one path `CLAUDE.md` says must work every time it
      // physically can.
      assertionFailure(
        "a fresh recording cannot be started through reduce(.pipeline(.recording)); "
          + "use prepareRecording(audioLevel:) so a design can be resolved")
      return .noChange
    }

    guard
      var presentation = Self.presentation(
        for: intent, id: makeID(), advisoryHint: advisoryHint, recoveryOffer: recoveryOffer)
    else {
      // `.hidden`, and anything with no presentation, empties the slot.
      // `didChange` is read BEFORE the mutation: emptying an already-empty slot
      // is a genuine no-op and must not make the host re-apply nothing.
      let wasOccupied = state.current != nil
      let wasRecording = Self.isRecording(state.current)
      let preempted = Self.learnedPillPreempted(by: nil, replacing: state.current)
      if intent == .hidden {
        state.hide()
      } else {
        state.set(current: nil, pipelineIntent: intent, isHovered: false)
      }
      return OverlayPlan(
        presentation: nil, didChange: wasOccupied,
        expiryCommand: wasOccupied ? .cancel : .unchanged,
        effects: (wasRecording ? [.recordingStateChanged(false)] : []) + preempted,
        announcement: announcement)
    }

    // Born locked if the lock is on. `show(...isRecordingLocked:)`
    // exists precisely so this is applied in the SAME transaction rather than
    // rendered unlocked and morphed a frame later.
    if case .recording(let level, _, let notice, let design) = presentation.content, state.isLocked {
      presentation = PillDefinition(
        id: presentation.id,
        content: .recording(audioLevel: level, isLocked: true, notice: notice, design: design),
        expiry: presentation.expiry, requestedWidth: presentation.requestedWidth,
        reservesFixedHeight: presentation.reservesFixedHeight)
    }
    let wasRecording = Self.isRecording(state.current)
    let isRecording = Self.isRecording(presentation)
    let preempted = Self.learnedPillPreempted(by: presentation, replacing: state.current)
    state.set(current: presentation, pipelineIntent: intent, isHovered: false)
    return OverlayPlan(
      presentation: presentation, didChange: true,
      expiryCommand: Self.command(for: presentation),
      effects: (wasRecording == isRecording ? [] : [.recordingStateChanged(isRecording)])
        + preempted,
      announcement: announcement)
  }

  /// The accessibility notice, as ONE transition.
  ///
  /// **The eligibility decision changes what is DRAWN, not what the pipeline
  /// intent is.** Reducing `.accessibilityToast` and then `.clipboardFallback`
  /// as two transitions left the state saying `.clipboardFallback` — so a real
  /// clipboard-fallback push arriving next would be deduped away, and the
  /// arbitration rule that lets a feature take the slot only while the pipeline
  /// is idle would be reading the wrong intent. It also DISCARDED the first
  /// transition's effects, losing `.recordingStateChanged(false)` when this
  /// notice replaces a live recording, which is how Live Preview learns the
  /// dictation ended.
  ///
  /// The dedup guard is the shipped one: an identical intent is dropped, which
  /// is what stops a duplicate push spending a second eligibility ask and
  /// swapping a visible toast for the fallback.
  /// `showingToast` is a CLOSURE so the dedup guard below runs BEFORE the
  /// eligibility ask. Taking a `Bool` evaluates it at the call site, which spends
  /// the session's one showing on a push this method then drops — and the next
  /// genuine ask is refused, so the user is never told. My own guard caught that,
  /// which is the argument for the guard rather than for the parameter.
  ///
  /// #5005 §3.7: `untranslated` is a Record and translate take that ended untranslated. The
  /// toast keeps its Grant button and its words add the translation sentence; its fallback is
  /// the same clipboard-fallback pill, whose words add the translation sentence too. One
  /// transition and one pill, as for an ordinary take.
  mutating func reduceAccessibilityNotice(
    untranslated: Bool = false, showingToast: () -> Bool
  ) -> OverlayPlan {
    let intent: OverlayIntent = untranslated ? .accessibilityToastUntranslated : .accessibilityToast
    guard state.pipelineIntent != intent else { return .noChange }

    let showToast = showingToast()
    let toast = reducePipeline(intent)
    guard !showToast, let shown = toast.presentation,
      // The SECOND catalog request of this transition, with the SAME id. Neither
      // request carries or resolves a recording design. #5005: the untranslated take's is the
      // same clipboard-fallback pill with the translation sentence added.
      let fallback = untranslated
        ? PillCatalog.untranslatedClipboardFallback(id: shown.id)
        : PillCatalog.entry(for: .clipboardFallback, id: shown.id).definition
    else {
      return toast
    }

    // The picture AND the spoken sentence change (#2321, founder 2026-10-04): VoiceOver says
    // what the pill shows, "Copied. Press \u{2318}V to paste", and the permission sentence is
    // spoken only when the permission toast is really drawn. `reducePipeline` has already set
    // the intent to `.accessibilityToast` and that is the intent this IS; the fallback merely
    // draws in its place. Priority stays what the toast announced.
    state.set(current: fallback)

    return OverlayPlan(
      presentation: fallback, didChange: toast.didChange,
      expiryCommand: Self.command(for: fallback),
      deliverAction: toast.deliverAction, effects: toast.effects,
      announcement: toast.announcement.map {
        OverlayAnnouncement(
          text: untranslated
            ? DictationNarrator.clipboardFallbackUntranslatedText
            : DictationNarrator.clipboardFallbackText,
          isHighPriority: $0.isHighPriority)
      })
  }

  // MARK: - Features

  /// **Import status may only replace ITSELF.** Pipeline idleness alone is not
  /// the shipped rule: a status pill could otherwise take the slot from the
  /// Bluetooth card or the language chip, which the panel refused.
  ///
  /// **It announces nothing, and that is preserved rather than omitted.** It is
  /// the one presentation with no matching `OverlayIntent`, so the shipped
  /// switch had no arm for it. A sentence here would be inventing a notice.
  private mutating func reduceImportStatus(message: String) -> OverlayPlan {
    guard state.featureSlotIsAvailable else { return .noChange }
    // **REDUNDANT TODAY, and deliberately kept.** `featureSlotIsAvailable`
    // already refuses whenever the pipeline is not idle, and the only occupants a
    // feature route can install while it IS idle are the Bluetooth card, which
    // that guard also refuses, and an import-status notice, which this one
    // admits. So no reachable state distinguishes the two, and deleting either
    // line alone changes nothing observable — a single-line mutant here survives
    // by construction rather than for want of a test.
    //
    // Written down because that is exactly how a later tidy-up removes half of a
    // pair: run one mutation, see green, delete the line. The pair states a rule
    // the arbitration guard does not — a status pill may replace ITSELF and
    // nothing else — and it becomes load-bearing the moment a third feature route
    // installs a non-notice occupant.
    if let current = state.current {
      guard case .notice(let notice) = current.content, notice.kind == .importStatus else {
        return .noChange
      }
    }
    return admitEntry(PillCatalog.entry(for: .importStatus(message: message), id: makeID()))
  }

  /// **The card is announced at MEDIUM priority, read off the shipped switch.**
  /// `RecordingOverlayPanel.apply(intent:)` has a `.bluetoothAwareness` arm
  /// posting `DictationNarrator`'s sentence, reached because the wiring called
  /// `show(intent:)` for it. The cutover routed the card through the one
  /// presenting plan that carried no announcement, so it appeared in silence —
  /// and it is the worst pill for that, being the only one that persists until
  /// dismissed rather than expiring on its own.
  private mutating func reduceBluetoothAwareness(deviceName: String?, confirmed: Bool) -> OverlayPlan {
    guard state.featureSlotIsAvailable else { return .noChange }
    return admitEntry(
      PillCatalog.entry(
        for: .bluetoothAwareness(deviceName: deviceName, confirmed: confirmed), id: makeID()))
  }

  /// #3438: the Bluetooth card's admission, exactly. It never displaces another feature and
  /// any pipeline intent (a recording, a warning) replaces it.
  private mutating func reducePolishSetupCard(_ model: PolishSetupCardModel) -> OverlayPlan {
    guard state.featureSlotIsAvailable else { return .noChange }
    return admitEntry(PillCatalog.entry(for: .polishSetupCard(model), id: makeID()))
  }

  /// #5073: replaces `.processing` or takes an idle feature slot in a single transition,
  /// returning `pipelineIntent` to `.hidden` while preserving slot protection for other occupants.
  private mutating func reduceRemoteDesktopDiscovery(
    _ model: RemoteDesktopDiscoveryCardModel
  ) -> OverlayPlan {
    guard state.canAdmitRemoteDesktopDiscovery else { return .noChange }
    let entry = PillCatalog.entry(for: .remoteDesktopDiscovery(model), id: makeID())
    guard let definition = entry.definition else {
      assertionFailure("a feature request resolved to no definition")
      return .noChange
    }
    state.set(current: definition, pipelineIntent: .hidden, isHovered: false)
    return OverlayPlan(
      presentation: definition, didChange: true, expiryCommand: Self.command(for: definition),
      announcement: entry.announcement)
  }

  /// #3546 A3: an upgrade pill never displaces any other presentation, including the notices
  /// `featureSlotIsAvailable` lets a feature replace (a retained-clipboard notice holds the
  /// user's text); it may replace an upgrade pill (downloading, then installing, then ready).
  private mutating func reduceParakeetUpgrade(_ model: ParakeetUpgradePillModel) -> OverlayPlan {
    guard state.pipelineIntent == .hidden else { return .noChange }
    if case .parakeetUpgrade? = state.current?.content {
      return admitEntry(PillCatalog.entry(for: .parakeetUpgrade(model), id: makeID()))
    }
    guard state.current == nil else { return .noChange }
    return admitEntry(PillCatalog.entry(for: .parakeetUpgrade(model), id: makeID()))
  }

  /// Same identity, same armed dwell (`.unchanged`): only the progress line moves.
  private mutating func reduceParakeetUpgradeProgress(_ fraction: Double) -> OverlayPlan {
    guard let current = state.current, case .parakeetUpgrade(let shown) = current.content,
      case .downloading(let old) = shown.phase, old != fraction
    else { return .noChange }
    let updated = PillDefinition(
      id: current.id,
      content: .parakeetUpgrade(ParakeetUpgradePillModel(phase: .downloading(fraction: fraction))),
      expiry: current.expiry, requestedWidth: current.requestedWidth,
      reservesFixedHeight: current.reservesFixedHeight)
    state.set(current: updated)
    return OverlayPlan(presentation: updated, didChange: true, expiryCommand: .unchanged)
  }

  /// Admit a catalog entry.
  ///
  /// **The `nil` branch cannot be reached and is loud rather than silent.**
  /// `.hidden` is the only request whose entry carries no definition, and no
  /// feature path asks for it — but a `return .noChange` alone would turn a
  /// future mistake into a pill that quietly never appears, which is the hardest
  /// overlay defect to notice. Debug builds trap; release leaves the slot as it
  /// was.
  private mutating func admitEntry(_ entry: PillCatalogEntry) -> OverlayPlan {
    guard let definition = entry.definition else {
      assertionFailure("a feature request resolved to no definition")
      return .noChange
    }
    return admit(definition, announcement: entry.announcement)
  }

  /// The tail every feature shares: take the slot, arm the expiry, speak.
  private mutating func admit(
    _ presentation: PillDefinition, announcement: OverlayAnnouncement?
  ) -> OverlayPlan {
    state.set(current: presentation, isHovered: false)
    return OverlayPlan(
      presentation: presentation, didChange: true, expiryCommand: Self.command(for: presentation),
      announcement: announcement)
  }

  /// The effect a learned pill owes when something else takes its slot. Only
  /// a DIFFERENT presentation identity ends it; a same-id morph does not.
  private static func learnedPillPreempted(
    by incoming: PillDefinition?, replacing outgoing: PillDefinition?
  ) -> [PillEffect] {
    guard let outgoing, incoming?.id != outgoing.id else { return [] }
    switch outgoing.content {
    case .correctionLearned(let shown) where shown.phase == .learned:
      // #996 auto-learn: only an unanswered offer owes an end report; a
      // result phase had nothing left to offer.
      return [.correctionLearnedEnded(pillID: shown.id, presentation: outgoing.id)]
    default:
      return []
    }
  }

  // MARK: - Auto-learn Undo pill (#996, 2026-09-21 plan §3.1 step 9)
  //
  //   slot holds                 | event                              | result
  //   ---------------------------|------------------------------------|------------------------------------------
  //   pipeline busy              | learned                            | refused (noChange): the presenter keeps the offer and asks again (#5708)
  //   empty, idle                | learned (.learned phase)           | admitted: 12 s dwell, hover pauses and resumes it
  //   empty, idle                | learned (result phase)             | refused: a result cannot create a pill
  //   another feature/notice     | learned                            | refused, as above: never displace anything else
  //   this pill, .learned        | learned, same model                | noChange: identity, binding and dwell kept
  //   ANOTHER learned pill       | learned                            | replaced: new id, fresh 12 s, one end effect for the outgoing .learned
  //   this pill, .undoPending    | result(pillID, presentation)       | morph: fresh 1.5 s (undone) or 3 s (undoError), announced
  //   this pill, .learned        | result(pillID, presentation)       | noChange: a result only follows an accepted Undo
  //   this pill, result          | result / learned                   | noChange: a result never goes back
  //   this pill, any phase       | close(pillID)                      | slot emptied, expiry cancelled, no end effect
  //   anything else              | close(pillID)                      | noChange
  //   this pill, .learned        | expiry                             | slot emptied, one end effect
  //   this pill, result          | expiry                             | slot emptied, no end effect
  //   this pill, .learned        | hover in / out                     | pause / resume with at least 2 s left
  //   this pill, result          | hover                              | noChange: the dwell is not pausable
  //   this pill, .learned        | undo(pillID) action                | morph to .undoPending (hover cleared), delivered once; other ids dropped
  //   this pill, .learned        | dismiss(pillID) action             | slot emptied, expiry cancelled, hover cleared, one end effect; other ids dropped
  //   this pill, .undoPending    | undo or dismiss action             | dropped
  //   this pill, result          | undo or dismiss action             | dropped
  //   this pill, .undoPending    | expiry / learned / saveError / preempt | closes or is replaced with no end effect: the Undo record is already claimed, the write continues
  //   empty or a learned pill    | saveError                          | admitted / replaces the learned pill: 3 s notice, no button

  /// Admit the Undo pill, or replace the learned pill already showing.
  private mutating func reduceCorrectionLearned(_ model: LearnedCorrectionPillModel) -> OverlayPlan {
    guard state.learnedPillMayShow, case .learned = model.phase else { return .noChange }
    if let current = state.current {
      guard case .correctionLearned(let shown) = current.content else { return .noChange }
      if shown.id == model.id {
        // The same offer again: identity, binding and elapsed dwell are kept.
        return OverlayPlan(presentation: current, didChange: false)
      }
      guard case .learned = shown.phase else {
        // A result still on screen gives way: a fresh learn is newer news than
        // an old result, and a result owes no end report.
        return replaceLearnedPill(with: model, effects: [])
      }
      return replaceLearnedPill(
        with: model,
        effects: [.correctionLearnedEnded(pillID: shown.id, presentation: current.id)])
    }
    guard state.featureSlotIsAvailable else { return .noChange }
    return admitEntry(PillCatalog.entry(for: .correctionLearned(model), id: makeID()))
  }

  /// A different learned pill takes the slot with its own identity and a fresh
  /// learned dwell; the outgoing `.learned` offer is reported ended.
  private mutating func replaceLearnedPill(
    with model: LearnedCorrectionPillModel, effects: [PillEffect]
  ) -> OverlayPlan {
    let entry = PillCatalog.entry(for: .correctionLearned(model), id: makeID())
    guard let definition = entry.definition else {
      assertionFailure("the learned pill resolved to no definition")
      return .noChange
    }
    state.set(current: definition, isHovered: false)
    return OverlayPlan(
      presentation: definition, didChange: true, expiryCommand: Self.command(for: definition),
      effects: effects, announcement: entry.announcement)
  }

  /// Morph the still-current Pending pill into `Undone` or `Couldn’t undo`:
  /// same identity, its own fresh dwell, and the result spoken once if the render lands.
  ///
  /// Gated on the matching `.undoPending` presentation, so a late result after the pill left
  /// (expiry, a newer learn, a preempt) finds `isCurrent` false and cannot reopen the slot.
  private mutating func reduceCorrectionLearnedResult(
    pillID: UUID, presentation: PresentationID, phase: LearnedCorrectionPillModel.Phase
  ) -> OverlayPlan {
    guard isCurrent(presentation), let current = state.current,
      case .correctionLearned(let shown) = current.content, shown.id == pillID,
      case .undoPending = shown.phase, phase == .undone || phase == .undoError
    else { return .noChange }
    let seconds =
      phase == .undone
      ? CorrectionLearnedPillCopy.undoneDwellSeconds : CorrectionLearnedPillCopy.errorDwellSeconds
    let result = LearnedCorrectionPillModel(
      id: shown.id, wordID: shown.wordID, canonical: shown.canonical, kind: shown.kind, phase: phase)
    let updated = PillDefinition(
      id: current.id, content: .correctionLearned(result),
      expiry: .after(seconds: seconds, hover: .ignore),
      requestedWidth: current.requestedWidth, reservesFixedHeight: current.reservesFixedHeight)
    state.set(current: updated, isHovered: false)
    return OverlayPlan(
      presentation: updated, didChange: true,
      expiryCommand: .arm(id: current.id, seconds: seconds, target: .presentation),
      announcement: .medium(CorrectionLearnedPillCopy.announcement(for: result)))
  }

  /// Empty the slot if it still holds the learned pill for `pillID`. No end
  /// effect: the caller (the coordinator, through its presenter) already knows.
  private mutating func reduceCorrectionLearnedClose(pillID: UUID) -> OverlayPlan {
    guard let current = state.current, case .correctionLearned(let shown) = current.content,
      shown.id == pillID
    else { return .noChange }
    state.set(current: nil, pipelineIntent: .hidden, isHovered: false)
    return OverlayPlan(presentation: nil, didChange: true, expiryCommand: .cancel)
  }

  /// The save-error notice: admitted on an idle, empty slot, and allowed to
  /// replace a learned pill (the person's newest action failed; that beats an
  /// older offer, which is reported ended).
  private mutating func reduceCorrectionLearnedSaveError(_ error: LearnedCorrectionSaveError)
    -> OverlayPlan
  {
    guard state.pipelineIntent == .hidden else { return .noChange }
    let entry = PillCatalog.entry(for: .correctionLearnedSaveError(error), id: makeID())
    guard let definition = entry.definition else {
      assertionFailure("the save-error notice resolved to no definition")
      return .noChange
    }
    if let current = state.current {
      guard case .correctionLearned = current.content else { return .noChange }
      let preempted = Self.learnedPillPreempted(by: definition, replacing: current)
      state.set(current: definition, isHovered: false)
      return OverlayPlan(
        presentation: definition, didChange: true, expiryCommand: Self.command(for: definition),
        effects: preempted, announcement: entry.announcement)
    }
    guard state.featureSlotIsAvailable else { return .noChange }
    return admit(definition, announcement: entry.announcement)
  }

  /// #3106 PR B: the late clipboard notice. **Not `featureSlotIsAvailable`**: its `default: true`
  /// would let this replace a notice or the Escape Recovery offer, and a notice about an older
  /// paste must never displace anything. The copy, width, dwell and sentence are the catalog's
  /// clipboard-fallback entry, unchanged; only the content case differs.
  ///
  /// #5005: `untranslated` (an Escape Recovery Undo of a take whose translation failed) keeps the
  /// admission and changes only the words: the standard notice is the untranslated clipboard
  /// notice; a remote or Screen Sharing notice is the combined warning the completion shows for
  /// such a take, its copied sentence first.
  ///
  /// #5005 (Codex whole-diff rounds 11 and 12): a failed translation's warning is shown at
  /// completion, so a checked paste miss reported after it finds the slot taken by that warning.
  /// An `untranslated` late notice (its requester confirmed its take's translation failed) then
  /// replaces that take's warning with words that say both facts and keep the warning's own
  /// detail (a setup reason, a history-save failure). Which warning is that take's: the
  /// completion's own (`pipelineIntent`), only for the dictation owner's latest take
  /// (`latestDictationTake`: the completed one while the pipeline is idle; never an Undo or
  /// Paste Last, round 13), or this take's own late notice. A
  /// newer take's recording or processing pill is never replaced: it changes `pipelineIntent`,
  /// and the requester's own check (latest take, board unchanged) runs again at first render.
  private mutating func reduceRetainedClipboardFallback(
    takeID: String, reason: ClipboardFallbackReason, untranslated: Bool,
    latestDictationTake: Bool
  ) -> OverlayPlan {
    guard reason != .suppressedByNewerWrite else { return .noChange }
    let replacesTranslationWarning =
      untranslated
      && shownTranslationNoticeIsReplaceable(
        byTake: takeID, latestDictationTake: latestDictationTake)
    guard retainedNoticeSlotIsAvailable || replacesTranslationWarning else { return .noChange }
    // The replaced completion warning's words before its translation sentence: a setup reason
    // or a data-loss sentence the clipboard words must keep.
    var keptDetail: String?
    if replacesTranslationWarning,
      case .warning(reason: .translationFailed(let message)) = state.pipelineIntent
    {
      keptDetail = PillCatalog.untranslatedDetail(of: message)
    }
    let catalogRequest: PillCatalogRequest
    let untranslatedLead: String
    switch reason {
    case .standard:
      catalogRequest = .clipboardFallback
      untranslatedLead = DictationNarrator.clipboardFallbackText
    case .remoteCopied:
      catalogRequest = .remoteClipboardFallback
      untranslatedLead = DictationNarrator.remoteCopiedText
    case .screenSharingClipboardOff:
      catalogRequest = .screenSharingClipboardNotice(verifiedOff: true)
      untranslatedLead = DictationNarrator.screenSharingClipboardNoticeText(verifiedOff: true)
    case .screenSharingClipboardUnreadable:
      catalogRequest = .screenSharingClipboardNotice(verifiedOff: false)
      untranslatedLead = DictationNarrator.screenSharingClipboardNoticeText(verifiedOff: false)
    case .suppressedByNewerWrite:
      return .noChange
    }
    let id = makeID()
    guard untranslated else {
      return admitRetainedNotice(PillCatalog.entry(for: catalogRequest, id: id), takeID: takeID)
    }
    if let keptDetail {
      return admitRetainedNotice(
        PillCatalog.entry(
          for: .warning(
            reason: .translationFailed(
              message: PillCatalog.untranslatedDisclosure(
                lead: PillCatalog.sentence(untranslatedLead) + " " + keptDetail))),
          id: id),
        takeID: takeID)
    }
    if reason == .standard {
      // The same pill the Accessibility path draws for an untranslated take; VoiceOver says the
      // words it shows, at the clipboard fallback's priority.
      let base = PillCatalog.entry(for: .clipboardFallback, id: id)
      return admitRetainedNotice(
        PillCatalogEntry(
          definition: PillCatalog.untranslatedClipboardFallback(id: id),
          announcement: base.announcement.map {
            OverlayAnnouncement(
              text: DictationNarrator.clipboardFallbackUntranslatedText,
              isHighPriority: $0.isHighPriority)
          }),
        takeID: takeID)
    }
    return admitRetainedNotice(
      PillCatalog.entry(
        for: .warning(
          reason: .translationFailed(
            message: PillCatalog.untranslatedDisclosure(lead: untranslatedLead))),
        id: id),
      takeID: takeID)
  }

  /// #5005: the translation warning after an Escape Recovery Undo pasted an untranslated take.
  /// The completion's own translation warning, admitted like the late clipboard notice.
  private mutating func reduceRetainedTranslationWarning(takeID: String) -> OverlayPlan {
    guard retainedNoticeSlotIsAvailable else { return .noChange }
    return admitRetainedNotice(
      PillCatalog.entry(
        for: .warning(
          reason: .translationFailed(message: PillCatalog.untranslatedDisclosure(lead: nil))),
        id: makeID()),
      takeID: takeID)
  }

  /// The late notices' one admission rule: an idle pipeline and an EMPTY slot.
  private var retainedNoticeSlotIsAvailable: Bool {
    state.pipelineIntent == .hidden && state.current == nil
  }

  /// #5005: the slot shows a failed translation's warning that a late clipboard notice for
  /// `takeID` may replace: the completion's own warning, or this take's own late notice.
  private func shownTranslationNoticeIsReplaceable(
    byTake takeID: String, latestDictationTake: Bool
  ) -> Bool {
    guard let current = state.current else { return false }
    if case .warning(reason: .translationFailed) = state.pipelineIntent {
      return latestDictationTake
    }
    guard state.pipelineIntent == .hidden,
      case .retainedClipboardFallback(_, let shownTake) = current.content
    else { return false }
    return shownTake == takeID
  }

  /// Wraps a catalog notice in the late-notice content, which asks its owner before a deferred
  /// first render, and admits it. Look, width, dwell and sentence stay the catalog's.
  private mutating func admitRetainedNotice(
    _ entry: PillCatalogEntry, takeID: String
  ) -> OverlayPlan {
    guard let base = entry.definition, case .notice(let notice) = base.content else {
      assertionFailure("a late notice resolved to no notice")
      return .noChange
    }
    let definition = PillDefinition(
      id: base.id, content: .retainedClipboardFallback(notice, takeID: takeID),
      expiry: base.expiry, requestedWidth: base.requestedWidth,
      reservesFixedHeight: base.reservesFixedHeight)
    // Admitted on an idle pipeline, or in place of the completion's translation warning, which
    // it now carries: either way the pipeline has nothing left on screen.
    state.set(current: definition, pipelineIntent: .hidden, isHovered: false)
    return OverlayPlan(
      presentation: definition, didChange: true, expiryCommand: Self.command(for: definition),
      announcement: entry.announcement)
  }

  // **`announcement(forFeature:)` was DELETED with `OverlayRequest`** (#2292 C5c).
  // It existed to map a feature request onto the intent whose sentence it should
  // speak, and its own comment records what that duplication cost: `OverlayRequest`
  // and `OverlayIntent` both carried `.bluetoothAwareness` and `.passiveChip`, so a
  // bare `.bluetoothAwareness` resolved to that overload rather than the intent one
  // and recursed until the stack ended — compiling perfectly and crashing at
  // runtime, killing five tests before an annotation went in. With one vocabulary
  // there is no overload to resolve wrongly, and each feature names its own
  // sentence at the point it takes the slot.

  private static func isRecording(_ p: PillDefinition?) -> Bool {
    if case .recording? = p?.content { return true }
    return false
  }

  /// Hands-free lock.
  ///
  /// **The flag is recorded whether or not a pill is showing**, because shipped
  /// updateLockState has NO recording guard — it sets the
  /// shared lock channel unconditionally, and the next pill is then born
  /// locked through `show(...isRecordingLocked:)`. An earlier version of this
  /// comment claimed the shipped method guards on recording; it does not, and
  /// asserting a mechanism the code lacks is worse than saying nothing.
  /// Only the MORPH is conditional.
  private mutating func reduceLockState(_ locked: Bool) -> OverlayPlan {
    guard state.isLocked != locked else { return .noChange }
    guard let current = state.current,
      case .recording(let level, _, let notice, let design) = current.content
    else {
      state.set(current: state.current, isLocked: locked)
      return .noChange
    }

    let updated = PillDefinition(
      id: current.id,
      content: .recording(audioLevel: level, isLocked: locked, notice: notice, design: design),
      expiry: current.expiry, requestedWidth: current.requestedWidth,
      reservesFixedHeight: current.reservesFixedHeight)
    state.set(current: updated, isLocked: locked)
    return OverlayPlan(presentation: updated, didChange: true)
  }

  // MARK: - In-panel notice

  private mutating func reduceInPanelNotice(
    _ reason: RecordingNoticeReason, dismissAfter: Double?
  ) -> OverlayPlan {
    // An in-panel notice belongs to the live recording presentation and morphs
    // it in place; it does nothing when no recording holds the slot.
    guard let current = state.current,
      case .recording(let level, let isLocked, _, let design) = current.content
    else { return .noChange }

    let updated = PillDefinition(
      id: current.id,
      content: .recording(
        audioLevel: level, isLocked: isLocked,
        notice: InPanelNotice(reason: reason, dismissAfter: dismissAfter), design: design),
      expiry: current.expiry,
      requestedWidth: current.requestedWidth,
      reservesFixedHeight: current.reservesFixedHeight)
    state.set(current: updated)
    // #1060's `dismissAfter` is a real dwell and it must be ARMED. The
    // approaching-cap banner passes nil and is persistent until the recording
    // ends; `autoStopUnavailable` passes 4.0 and must clear itself.
    let expiry: OverlayExpiryCommand =
      dismissAfter.map { .arm(id: current.id, seconds: $0, target: .inPanelNotice) } ?? .cancel
    return OverlayPlan(presentation: updated, didChange: true, expiryCommand: expiry)
  }

  /// #4841: clear the notice only when it is of `kind`. The pill, its identity,
  /// its lock and any timer stay as they are (`.unchanged`): a persistent notice
  /// armed nothing, and another kind's timed notice keeps its own dwell.
  private mutating func reduceClearInPanelNotice(_ kind: RecordingNoticeKind) -> OverlayPlan {
    guard let current = state.current,
      case .recording(let level, let isLocked, let notice?, let design) = current.content,
      notice.reason.kind == kind
    else { return .noChange }

    let updated = PillDefinition(
      id: current.id,
      content: .recording(audioLevel: level, isLocked: isLocked, notice: nil, design: design),
      expiry: current.expiry,
      requestedWidth: current.requestedWidth,
      reservesFixedHeight: current.reservesFixedHeight)
    state.set(current: updated)
    return OverlayPlan(presentation: updated, didChange: true, expiryCommand: .unchanged)
  }

  /// The in-panel notice's dwell elapsed: clear the BANNER, keep the pill.
  ///
  /// Distinct from `reduceExpiry`, which ends a whole presentation. A recording
  /// outlives its banner. #4841: only a TIMED notice can expire, so a late timer
  /// can never clear a persistent notice that replaced the timed one.
  mutating func reduceInPanelNoticeExpiry(_ id: PresentationID) -> OverlayPlan {
    guard isCurrent(id), let current = state.current,
      case .recording(let level, let isLocked, let notice?, let design) = current.content,
      notice.dismissAfter != nil
    else { return .noChange }

    let updated = PillDefinition(
      id: current.id,
      content: .recording(audioLevel: level, isLocked: isLocked, notice: nil, design: design),
      expiry: current.expiry,
      requestedWidth: current.requestedWidth,
      reservesFixedHeight: current.reservesFixedHeight)
    state.set(current: updated)
    return OverlayPlan(presentation: updated, didChange: true, expiryCommand: .cancel)
  }

  // MARK: - Identity-gated events

  /// An action, a hover or an expiry that names an id which is no longer
  /// current is STALE and is dropped. One rule, one place — this is the whole
  /// job `PresentationID` was introduced for, and the reason it must never be
  /// compared for order: the question is only ever "is this still the one".
  private func isCurrent(_ id: PresentationID) -> Bool { state.current?.id == id }

  private mutating func reduceAction(_ id: PresentationID, _ action: PillAction) -> OverlayPlan {
    guard isCurrent(id), let current = state.current else { return .noChange }
    // #996 auto-learn: Undo and × are gated on the pill they show and on the `.learned`
    // phase; a press on a result or a Pending offer, or naming another pill, reaches nobody.
    // There is no keyboard dismiss: the pill never takes focus, so an unanswered pill
    // leaves on its dwell (`expiryFired`) or on a click on ×.
    if case .undoLearnedCorrection(let pillID) = action {
      guard case .correctionLearned(let shown) = current.content, shown.id == pillID,
        case .learned = shown.phase
      else { return .noChange }
      return acceptUndo(action, shown: shown, current: current)
    }
    if case .dismissLearnedCorrection(let pillID) = action {
      guard case .correctionLearned(let shown) = current.content, shown.id == pillID,
        case .learned = shown.phase
      else { return .noChange }
      return dismissLearned(shown: shown, current: current)
    }
    return OverlayPlan(presentation: current, didChange: false, deliverAction: action)
  }

  /// The ONE transition for an accepted Undo (#4675, plan §3.2b.2): the same presentation
  /// morphs to `.undoPending` (buttons hidden, hover ignored) and the press is delivered once.
  /// A second press finds `.undoPending` and is dropped by the phase gate in `reduceAction`.
  /// The dwell carried on the definition is the 3 s floor value; the live remainder is
  /// `.enterPending`, which the director applies only after the host accepts this morph.
  private mutating func acceptUndo(
    _ action: PillAction, shown: LearnedCorrectionPillModel, current: PillDefinition
  ) -> OverlayPlan {
    let pendingModel = LearnedCorrectionPillModel(
      id: shown.id, wordID: shown.wordID, canonical: shown.canonical, kind: shown.kind,
      phase: .undoPending)
    let minimum = CorrectionLearnedPillCopy.undoPendingMinimumSeconds
    let pending = PillDefinition(
      id: current.id, content: .correctionLearned(pendingModel),
      expiry: .after(seconds: minimum, hover: .ignore),
      requestedWidth: current.requestedWidth, reservesFixedHeight: current.reservesFixedHeight)
    // Hover flag cleared: a pointer that was resting on the offer must not leave a stale
    // "hovered" state that suppresses the Pending expiry.
    state.set(current: pending, isHovered: false)
    return OverlayPlan(
      presentation: pending, didChange: true,
      expiryCommand: .enterPending(id: current.id, minimumSeconds: minimum),
      deliverAction: action)
  }

  /// × on the unanswered offer (#4675, plan §3.4): the slot empties exactly as expiry empties it,
  /// the dwell is cancelled (a paused remainder with it), hover is cleared, and the offer is
  /// reported ended once so the coordinator drops its Undo record. The word stays: nothing here
  /// touches the dictionary. A second press, or an expiry already in flight, finds no current
  /// presentation and is dropped by `isCurrent`.
  private mutating func dismissLearned(
    shown: LearnedCorrectionPillModel, current: PillDefinition
  ) -> OverlayPlan {
    state.set(current: nil, pipelineIntent: .hidden, isHovered: false)
    return OverlayPlan(
      presentation: nil, didChange: true, expiryCommand: .cancel,
      effects: [.correctionLearnedEnded(pillID: shown.id, presentation: current.id)])
  }

  private mutating func reduceHover(_ id: PresentationID, _ hovering: Bool) -> OverlayPlan {
    guard isCurrent(id), let current = state.current else { return .noChange }
    // **Only a presentation whose policy reacts to hover records hover at all.**
    // The first version set `isHovered` unconditionally and only then checked
    // whether the dwell was pausable, so a stray hover over an ordinary notice suppressed its
    // expiry permanently — it would sit on screen until something replaced it.
    // Cloud review found it; no test reached it because every hover case in the
    // suite used a kind that reacts to hover.
    guard case .after(let seconds, let policy) = current.expiry, state.isHovered != hovering
    else { return .noChange }
    switch policy {
    case .ignore:
      return .noChange
    case .restartFull:
      state.set(current: current, isHovered: hovering)
      // Hover-enter CANCELS the armed timer; leaving re-arms from FULL rather
      // than resuming the remainder, matching both shipped hover-restarting
      // pills (`EscapeRecoveryPillView.swift`, `LanguageChipView`).
      return hovering
        ? OverlayPlan(presentation: current, didChange: false, expiryCommand: .cancel)
        : OverlayPlan(
          presentation: current, didChange: false,
          expiryCommand: .arm(id: current.id, seconds: seconds, target: .presentation))
    case .resume(let floorSeconds):
      state.set(current: current, isHovered: hovering)
      // Hover-enter FREEZES the remainder and leaving continues it, with at
      // least `floorSeconds` left. `PillExpiryClock` owns the arithmetic.
      return hovering
        ? OverlayPlan(presentation: current, didChange: false, expiryCommand: .pause)
        : OverlayPlan(
          presentation: current, didChange: false,
          expiryCommand: .resume(id: current.id, floorSeconds: floorSeconds))
    }
  }

  private mutating func reduceExpiry(_ id: PresentationID) -> OverlayPlan {
    guard isCurrent(id), let current = state.current else { return .noChange }
    // A `.untilReplaced` presentation has no timer, so an expiry naming it is
    // by definition stale — a timer armed for a PREVIOUS occupant that happened
    // to reuse this id, or a caller bug. The first version dismissed it, which
    // would silently close the recording pill mid-dictation.
    guard case .after = current.expiry else { return .noChange }
    // A hovered presentation does not expire. Re-arming happens on hover exit.
    guard !state.isHovered else { return .noChange }
    // A feature that keeps its OWN copy of this presentation must be told, or
    // clearing the slot leaves its state stale — `currentChip` survives, and the
    // escape-recovery payload is never released. Enumerated from the panel's
    // handler fields rather than found one at a time.
    var effects: [PillEffect] = []
    switch current.content {
    case .languageChip(let payload):
      effects.append(.languageChipExpired(generation: payload.generation))
    case .escapeRecovery:
      // **No effect since C4a.** The director holds the payload and clears it
      // itself when the slot changes hands, so there is no owner outside to
      // tell. The row stays in History under its own expiry.
      break
    case .recording:
      effects.append(.recordingStateChanged(false))
    case .notice, .meetingSummaryLimit, .bluetoothAwareness, .polishSetupCard,
      .parakeetUpgrade,
      .polishDownloadComplete, .correctionLearnedSaveError, .retainedClipboardFallback,
      .starParty:
      break
    case .remoteDesktopDiscovery:
      effects.append(.remoteDesktopDiscoveryExpired(presentation: current.id))
    case .correctionLearned(let shown):
      // #996 auto-learn: only an unanswered offer owes an end report; a result
      // phase timing out had nothing left to offer.
      if case .learned = shown.phase {
        effects.append(.correctionLearnedEnded(pillID: shown.id, presentation: current.id))
      }
    }
    // **The pipeline returns to idle, and the first version did not do this.**
    // Shipped `hide()` sets `currentIntent = .hidden`, so
    // once a warning or error notice auto-dismisses the pipeline is idle again
    // and features may take the slot. Without it, `pipelineIntent` stayed at
    // `.warning` forever and EVERY feature pill was blocked for the rest of the
    // session — the arbitration rule this reducer exists to state, failing open
    // in the direction nothing would ever report.
    state.expire(id)
    return OverlayPlan(
      presentation: nil, didChange: true, expiryCommand: .cancel, effects: effects)
  }

  // MARK: - Intent and request to presentation

  /// A new occupant always replaces the armed expiry: `.arm` when it has a
  /// dwell, `.cancel` when it is persistent. Never `.unchanged` — leaving the
  /// previous occupant's timer running is how a stale dismissal reaches a live
  /// pill, which is the whole defect `PresentationID` exists to close.
  private static func command(for p: PillDefinition) -> OverlayExpiryCommand {
    guard case .after(let seconds, _) = p.expiry else { return .cancel }
    return .arm(id: p.id, seconds: seconds, target: .presentation)
  }

  /// What a pipeline intent occupies the slot with.
  ///
  /// **The table this used to hold now lives in `PillCatalog`**, moved byte for
  /// byte with the comments citing the call sites each value was read off.
  ///
  ///
  /// Listing the other fifteen rather than writing `default` is deliberate: a new
  /// pipeline intent must fail to compile here as well as in the catalog.
  private static func presentation(
    for intent: OverlayIntent, id: PresentationID, advisoryHint: MultiInputAdvisoryHint? = nil,
    recoveryOffer: RecoveryDiscardOffer? = nil
  )
    -> PillDefinition?
  {
    switch intent {
    case .hidden, .processing, .clipboardFallback, .remoteClipboardFallback,
      .screenSharingClipboardNotice,
      .accessibilityToast, .accessibilityToastUntranslated, .warning, .error, .advisory,
      .interruption, .passiveChip, .cachingModel, .engineReady, .recoverySucceeded,
      .bluetoothAwareness, .escapeRecovery:
      guard var request = PillCatalogRequest(nonRecording: intent) else {
        // Unreachable: the initialiser refuses `.recording` only, and that arm
        // returns above without reaching here.
        assertionFailure("PillCatalogRequest(nonRecording:) refused a non-recording intent")
        return nil
      }
      // #2664: the intent conversion supplies no hint by design; re-attach the
      // one the event carried. Only an advisory can carry one.
      if let advisoryHint, case .advisory(let reason, _) = request {
        request = .advisory(reason: reason, hint: advisoryHint)
      }
      return PillCatalog.entry(for: request, id: id).definition

    case .recoveringLastRecording:
      return PillCatalog.recoveryNotice(id: id, offer: recoveryOffer)

    case .recording:
      // **The reducer no longer mints a recording pill, and this is the whole of
      // G3 closing.** The old arm here emitted 185x92 and said so in its own
      // comment: "the 92 below is the NON-preview answer, and the director
      // overrides it to content-sized when the render model says preview is on".
      // Two authorities for one geometry, one of them ignored, documented as
      // though it were a design.
      //
      // **`.recording` is deliberately not minted here.** C3a moved its factory
      // into `PillCatalog`, and a fresh recording goes through
      // `prepareRecording(audioLevel:)` — it needs a RESOLVED design, which needs
      // a capability read, which must happen after the recording effect is
      // routed. Nothing holding only an intent has resolved one.
      return nil
    }
  }

  // **`presentation(for request:id:)` was DELETED with `OverlayRequest`**
  // (#2292 C5c). Two of its four arms — `.passiveChip` and `.accessibilityToast`
  // — went entirely, as unreachable duplicates of the pipeline presentations this
  // reducer already built: the chip travels as `.pipeline(.passiveChip)` and the
  // toast through `reduceAccessibilityNotice`.
  //
  // The other two, import status and Bluetooth, were minted INLINE in their own
  // reducers until #2375 C2 moved them into `PillCatalog` with everything else.
  // Stated in the past tense on purpose: this note is history, and an earlier
  // revision of it said "inline in their own reducers above", which C2 made false
  // on the same day it stopped being true.

  private static func isRecordingIntent(_ intent: OverlayIntent) -> Bool {
    if case .recording = intent { return true }
    return false
  }
}
