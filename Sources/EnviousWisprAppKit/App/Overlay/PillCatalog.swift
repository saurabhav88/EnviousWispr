import CoreGraphics
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprPipeline
import Foundation

/// The sole authority on what a pill IS: given a request and an identity, the
/// definition that occupies the slot and the sentence a screen reader speaks.
///
/// **AppKit-free and stateless, deliberately.** Everything here is a pure
/// function of its arguments, so the whole catalog is testable with no
/// windowing, no clock and no director present — the same property
/// `OverlayReducer` has and for the same reason.
///
/// **What it does NOT own, and the boundary is the point.** Admission,
/// arbitration, identity, staleness and the five same-id morphs stay on the
/// reducer: those are functions of `OverlayState`, not of a request. Geometry
/// overrides and capability stay on the director. This type answers one
/// question — what does this request look like and what does it say.
///
/// **Every value below was MEASURED at its shipped call site**, and was moved
/// here byte for byte rather than retyped. The comments citing those sites moved
/// with them, so the next reader can re-check rather than trust a summary. An
/// earlier port of this same table wrote it from the design instead and got
/// eleven of fifteen widths and six dwells wrong.
enum PillCatalogRequest: Equatable, Sendable {
  /// **The design rides on THIS case and no other.** A `design:` parameter on
  /// `entry` would force every import, Bluetooth, notice, language, recovery and
  /// `.hidden` lookup to supply a recording design that means nothing to them —
  /// an argument whose only correct value is "ignore me", which is the shape that
  /// later gets read by accident. Here the illegal call is unrepresentable.
  case recording(audioLevel: Float, design: RecordingPillDesign)
  case hidden
  case processing(phase: ProcessingPhase)
  case clipboardFallback
  case remoteClipboardFallback
  case screenSharingClipboardNotice(verifiedOff: Bool)
  case accessibilityToast
  /// #5005 §3.7: the toast for a Record and translate take that ended untranslated.
  case accessibilityToastUntranslated
  case warning(reason: RecordingWarningReason)
  case error(reason: TerminalNoticeReason)
  /// #2664: `hint` is a presentation-only fact `OverlayIntent` never carries.
  /// The intent conversions below drop it (`matchingIntent`) and supply nil
  /// (`init?(nonRecording:)`) BY DESIGN; the reducer re-attaches it from the
  /// `OverlayEvent.advisory(reason:hint:)` event.
  case advisory(reason: TerminalAdvisoryReason, hint: MultiInputAdvisoryHint? = nil)
  case interruption(reason: TerminalNoticeReason)
  case passiveChip(payload: LanguageChipPayload)
  case cachingModel(engineLabel: String)
  case engineReady
  case recoveringLastRecording
  case recoverySucceeded
  case bluetoothAwareness(deviceName: String?, confirmed: Bool = false)
  case escapeRecovery(transcriptID: UUID)

  /// The one request with no matching `OverlayIntent`. It is minted by a feature
  /// path rather than by the pipeline, which is why it announces nothing.
  case importStatus(message: String)
  case meetingSummaryLimit(LLMProvider)
  /// #996 auto-learn: the Undo pill (`.learned` phase only; results are
  /// reducer morphs) and its standalone save-error notice. Feature routes with
  /// no matching pipeline intent; unlike import status they ARE announced: the
  /// catalog supplies the sentence directly (2026-09-21 plan §3.1 step 9).
  case correctionLearned(LearnedCorrectionPillModel)
  case correctionLearnedSaveError(LearnedCorrectionSaveError)
  /// #3438: the AI polish setup card. A feature route with no pipeline intent, announced by the
  /// catalog directly (medium, like the Bluetooth card).
  case polishSetupCard(PolishSetupCardModel)
  /// #5073: the remote desktop paste discovery card. Feature route, announced directly (medium).
  case remoteDesktopDiscovery(RemoteDesktopDiscoveryCardModel)
  /// #3546 A3: the Parakeet Ultra upgrade pills. A feature route with no pipeline intent,
  /// announced by the catalog directly (medium).
  case parakeetUpgrade(ParakeetUpgradePillModel)
  /// #4845 LIFE-5: the AI polish download completion pill.
  case polishDownloadComplete(PolishDownloadPillModel)
  /// #5582: the one-time star card. Feature route, announced directly (medium).
  case starParty(StarPartyCardModel)

  // **NINETEEN cases: `.recording`, the sixteen non-recording the migration
  // froze, and the two #996 auto-learn feature routes above.** C2 staged
  // `.recording` out because the catalog's recording arm needs a RESOLVED design
  // and no production caller could supply one before the recording transaction
  // existed. C3a builds that transaction, so the arm and its first caller land
  // together — no chunk ever contained an unimplemented case or a placeholder
  // design.
  //
  // **The migration's frozen non-recording set has sixteen cases.** The two
  // auto-learn feature routes above extend that set to eighteen; Bluetooth still
  // has two routes to one value and must not gain a duplicate request case.
  // `bluetoothAwareness` is a pipeline intent AND is minted a second time by
  // `reduceBluetoothAwareness`; those are two ROUTES to one VALUE, not two
  // requests. C0 froze both routes as separate rows and they are identical field
  // for field, which is the measurement that settles it. A second Bluetooth arm
  // would be G2's duplicate, reappearing inside the type built to remove it.
}

/// What one request resolves to.
///
/// **An ENTRY rather than a definition, because `.hidden` has neither.** It
/// empties the slot and still says "Recording complete", so a definition-only
/// return could not carry it — and `announcement(for:)` would have had to stay a
/// SECOND intent-to-value mapping on the reducer, which would make this type's
/// central claim false.
struct PillCatalogEntry: Equatable, Sendable {
  /// `nil` empties the slot.
  let definition: PillDefinition?
  /// `nil` says nothing. Only import status is silent.
  let announcement: OverlayAnnouncement?
}

enum PillCatalog {

  // MARK: - Which designs may be offered

  /// Whether a design may be OFFERED for a capability state (#2376 Phase 4, C4).
  ///
  /// **Defined in terms of `resolve`, and that definition IS the anti-drift
  /// mechanism.** A design the picker greys out is exactly a design `resolve`
  /// would substitute, so the two cannot disagree without `resolve` disagreeing
  /// with itself. The plan names catalog-versus-Settings drift as the risk to
  /// watch, and a parallel `allCases.filter { $0.canHoldWords == x }` would be a
  /// second derivation of the same rule even while it happened to agree.
  static func offers(_ design: RecordingPillDesign, capabilityHasWords: Bool) -> Bool {
    PillDesignSelections(withoutWords: design, withWords: design)
      .resolve(capabilityHasWords: capabilityHasWords)
      .substituted == false
  }

  /// The designs in one compatibility group, for the picker's ORDER only.
  ///
  /// **Every enabled-or-greyed decision goes through `offers`, never through
  /// this.** Grouping is presentation; offerability is policy, and keeping them
  /// separate is what stops the group list quietly becoming a second answer.
  static func designs(holdingWords: Bool) -> [RecordingPillDesign] {
    RecordingPillDesign.allCases.filter { $0.canHoldWords == holdingWords }
  }

  /// The one entry point.
  static func entry(for request: PillCatalogRequest, id: PresentationID) -> PillCatalogEntry {
    PillCatalogEntry(
      definition: definition(for: request, id: id),
      announcement: announcement(for: request))
  }

  /// The announcement alone, for the ONE caller that needs it before it has an
  /// identity to spend.
  ///
  /// **This is not a second entry point and must not be folded into `entry`.**
  /// The reducer decides whether to announce BEFORE its dedup guard and before
  /// the same-id morph path, and only allocates an id further down. Calling
  /// `entry` at the earlier site would burn a `PresentationID` on two paths that
  /// consume none today — invisible in production, where ids are UUIDs, and
  /// immediately wrong for every test that injects a deterministic id factory to
  /// assert on identity. There is still exactly one implementation: `entry`
  /// calls this.
  static func announcement(for request: PillCatalogRequest) -> OverlayAnnouncement? {
    // #2664: a hinted advisory would lose its hint through `matchingIntent`, so
    // VoiceOver reads the same sentence the pill shows. Same priority as the
    // `.advisory` arm below.
    if case .advisory(let reason, let hint?) = request {
      return .high(DictationNarrator.announcement(for: .advisory(reason: reason), hint: hint))
    }
    // #996 auto-learn: direct sentences for the two feature routes that must be
    // audible although no pipeline intent matches them. Medium, like the
    // Bluetooth card: the pill reads its sentence plus "Undo available" (the
    // word is saved either way), and the save error reads its own line
    // (nothing needs the high channel; the word simply was not saved).
    if case .correctionLearned(let model) = request {
      return .medium(CorrectionLearnedPillCopy.announcement(for: model))
    }
    if case .correctionLearnedSaveError(let error) = request {
      return .medium(CorrectionLearnedPillCopy.saveError(error))
    }
    if case .bluetoothAwareness(let name?, let confirmed) = request {
      let copy = BluetoothTipsCopy.self
      if confirmed {
        return .medium("\(copy.enabled(name)) \(copy.undo). \(OverlayCardMenu.menuHint)")
      }
      return .medium(
        "\(copy.offerIntro(name)) \(copy.preparation) \(copy.tradeoff) \(copy.media) \(OverlayCardMenu.menuHint)")
    }
    if case .polishSetupCard(let model) = request {
      return .medium("\(model.announcement) \(OverlayCardMenu.menuHint)")
    }
    if case .remoteDesktopDiscovery(let model) = request {
      return .medium(model.announcement)
    }
    if case .meetingSummaryLimit(let provider) = request {
      return .medium("\(MeetingSummaryLimitCopy.cardAnnouncement(provider)) \(OverlayCardMenu.menuHint)")
    }
    if case .parakeetUpgrade(let model) = request {
      return .medium(DictationNarrator.parakeetUpgradeAnnouncement(for: model.phase))
    }
    if case .polishDownloadComplete(let model) = request {
      return .medium(DictationNarrator.polishDownloadCompleteAnnouncement(modelName: model.modelName))
    }
    if case .starParty(let model) = request {
      return .medium("\(model.announcement) \(OverlayCardMenu.menuHint)")
    }
    guard let intent = request.matchingIntent else {
      // **Import status announces NOTHING, and that is preserved rather than
      // omitted.** It is the one presentation with no matching `OverlayIntent`,
      // so the shipped switch had no arm for it. A sentence here would be
      // inventing a notice.
      return nil
    }
    return announcement(for: intent)
  }

  /// The spoken announcement for a pipeline intent, and its priority.
  ///
  /// **Both halves come from the shipped `apply(intent:)` switch, read one arm
  /// at a time.** The TEXT is `DictationNarrator.announcement(for:)`, which is
  /// already the sole author (#1569 E4). The PRIORITY is the panel's own choice
  /// per case — nine `.high` and seven `.medium` — and it is not derivable from
  /// severity: `.recording` and `.engineReady` are high while `.warning` is
  /// medium, so it is enumerated rather than computed.
  static func announcement(for intent: OverlayIntent) -> OverlayAnnouncement {
    let text = DictationNarrator.announcement(for: intent)
    switch intent {
    case .recording, .clipboardFallback, .remoteClipboardFallback, .screenSharingClipboardNotice,
      .accessibilityToast, .accessibilityToastUntranslated, .error,
      .advisory, .interruption, .engineReady, .recoverySucceeded, .recoveringLastRecording:
      return .high(text)
    case .hidden, .processing, .warning, .passiveChip, .cachingModel, .escapeRecovery:
      return .medium(text)
    case .bluetoothAwareness:
      // #5047: a persistent card also tells VoiceOver where its choices are.
      return .medium("\(text) \(OverlayCardMenu.menuHint)")
    }
  }

  // MARK: - The shipped table

  /// The shipped widths and dwells, gathered.
  ///
  /// **Every value here was MEASURED at its shipped call site, and the first
  /// version of this table was not.** It was written from the design and
  /// described in the commit as "carried over", which was false: eleven of the
  /// fifteen widths and six of the dwells were wrong. Cloud review caught it by
  /// opening the panel and reading them. The sites are cited per row so the next
  /// reader can re-check rather than trust this sentence.
  private static func definition(for request: PillCatalogRequest, id: PresentationID)
    -> PillDefinition?
  {
    switch request {

    case .hidden:
      return nil

    case .processing(phase: .loadingModel(let engineLabel)):
      // #5636: the `.cachingModel` look, but it stays until the load ends.
      return notice(
        id: id, kind: .warmingUp,
        text: DictationNarrator.copy(for: .loadingModel(engineLabel: engineLabel)),
        secondary: DictationNarrator.coldStartSubtitle(engineLabel: engineLabel),
        width: .fixed(messageWidth))

    case .processing(let phase):
      // `PolishingOverlayView` pins no width and that site passes `fitToContent: true`,
      // so the `230` at that call site is DISCARDED and the real width is the
      // view's `fittingSize`. Carrying the literal would have looked right.
      return notice(
        id: id, kind: .processing, text: DictationNarrator.copy(for: phase),
        width: .measured)

    case .clipboardFallback:
      // Shown at that site via transitionToPolishingNow; geometry and dwell live in the helper.
      return clipboardFallback(id: id, text: DictationNarrator.clipboardFallbackText)

    case .remoteClipboardFallback:
      return notice(
        id: id, kind: .processing, text: DictationNarrator.remoteCopiedText, width: .measured,
        expiry: .after(seconds: 2.5))

    case .screenSharingClipboardNotice(let verifiedOff):
      // #1070: multiline advisory notification so the actionable Screen Sharing instruction wraps
      // cleanly inside NotificationOverlayView.
      return notice(
        id: id, kind: .notification,
        text: DictationNarrator.screenSharingClipboardNoticeText(verifiedOff: verifiedOff),
        width: .fixed(messageWidth), expiry: .after(seconds: 4.0),
        severity: .advisory, isMultiline: true)

    case .accessibilityToast, .accessibilityToastUntranslated:
      // #5005: the untranslated toast is the same toast; only its words add the translation
      // sentence, so the pill grows taller and keeps its Grant button.
      return notice(
        id: id, kind: .accessibilityToast,
        text: request == .accessibilityToast
          ? DictationNarrator.accessibilityToastText
          : DictationNarrator.accessibilityToastUntranslatedText,
        // #3912: keeps its 300 width (the Grant button) and takes its height from the text.
        width: .fixed(300),  // was 300 x 56 (:859, :1118)
        expiry: .after(seconds: 6), isMultiline: true,
        action: NoticeAction(
          label: String(
            localized: "Grant",
            comment:
              "Button to grant a requested macOS permission, including microphone or Accessibility."
          ),
          action: .grantAccessibility))

    case .warning(let reason):
      return notice(
        id: id, kind: .notification, text: DictationNarrator.copy(for: reason),
        // #3912: wraps at `messageWidth` and takes its height from the text.
        width: .fixed(messageWidth),
        // NotificationStyle 2.5. #5005: a translation warning says two or three sentences, often
        // in place of the 4 s Screen Sharing notice, so it keeps that notice's reading time.
        expiry: .after(seconds: Self.isTranslationWarning(reason) ? 4 : 2.5), severity: .warning,
        isMultiline: true)

    case .meetingSummaryLimit(let provider):
      // #5043 (founder 2026-11-28): the AI Polish card's look and lifetime: persistent until
      // answered or replaced, a fixed 320 wide, height from its content.
      return PillDefinition(
        id: id, content: .meetingSummaryLimit(provider), expiry: .untilReplaced,
        requestedWidth: .fixed(320))

    case .error(let reason):
      // #2549: `.permissionDenied` gets the richer badge+title+subtitle+button
      // shape (founder-directed visual, matching the mockup he supplied) in a
      // wider, taller box than the other `.error` reasons' 280×44 single line —
      // the badge alone is 40pt tall. `accessibilityLabel` restates
      // `DictationNarrator.copy(for: reason)` so VoiceOver keeps saying the
      // shared, narrator-owned sentence even though the two on-screen lines
      // are this pill's own copy, not the narrator's.
      if reason == .permissionDenied {
        return notice(
          id: id, kind: .notification,
          text: String(
            localized: "Microphone access needed",
            comment: "Pill title when macOS microphone permission is off."),
          secondary: String(
            localized: "Turn it on to start dictating.",
            comment: "Pill line under Microphone access needed."),
          accessibilityLabel: DictationNarrator.copy(for: reason),
          // #3912: keeps its 400 width (badge and button) and takes its height from the text.
          width: .fixed(400),  // was 400 x 64
          expiry: .after(seconds: 6), severity: .error, isMultiline: true,
          action: NoticeAction(
            label: String(
              localized: "Open Settings",
              comment: "Pill button: opens the macOS microphone privacy settings."),
            action: .openMicrophoneSettings))
      }
      // #4601: the not-responding notice is the narrator's three-sentence sentence plus a
      // "How to fix" button, in the permission notice's 400 width (the button needs the room).
      // 8 s is reading time for three sentences and lets a pointer or keyboard reach the
      // button, the same reading-time figure the advisory below uses.
      if reason == .micNotResponding {
        return notice(
          id: id, kind: .notification, text: DictationNarrator.copy(for: reason),
          width: .fixed(400),
          expiry: .after(seconds: 8), severity: .error, isMultiline: true,
          action: NoticeAction(
            label: DictationNarrator.microphoneHelpButtonLabel,
            accessibilityLabel: DictationNarrator.microphoneHelpAccessibilityLabel,
            action: .openMicrophoneHelp))
      }
      return notice(
        id: id, kind: .notification, text: DictationNarrator.copy(for: reason),
        width: .fixed(messageWidth),
        expiry: .after(seconds: 3), severity: .error, isMultiline: true)  // NotificationStyle 3.0

    case .advisory(let reason, let hint):
      // #1891. A user-setup advisory draws the mic-slash glyph in the secondary
      // colour, not the red failure treatment, and `NotificationStyle` owns both
      // — so it needs a severity of its own rather than inheriting the helper's
      // `.neutral`, which `OverlayRootView.style(for:)` paints as a warning.
      //
      // **The ONLY notification that is content-sized**, because `showPanel` is
      // called with `fitToContent: style.isMultiline` and this is the one style
      // where that is true. No `fixedHeight` here is deliberate, not an omission.
      return notice(
        id: id, kind: .notification, text: DictationNarrator.copy(for: reason, hint: hint),
        width: .fixed(360),  // RecordingOverlayPanel.advisoryWidth
        // **The 8 seconds is READING TIME, and the reason moved here from the
        // dead table it used to live in** (#2376 C3). `NotificationStyle`
        // carried an `autoDismissSeconds` table with no reader at all, and its
        // #1891 note is the only place this number was ever justified: the
        // advisory sentence is ~23 words, which at roughly 200 wpm needs about
        // seven seconds to read, so the 3-second error dwell would show a
        // message the user physically cannot finish.
        expiry: .after(seconds: 8), severity: .advisory, isMultiline: true)

    case .interruption(let reason):
      return notice(
        id: id, kind: .notification, text: DictationNarrator.copy(for: reason),
        width: .fixed(messageWidth),
        expiry: .after(seconds: 2), severity: .distress, isMultiline: true)  // NotificationStyle 2.0

    case .passiveChip(let payload):
      return PillDefinition(
        id: id, content: .languageChip(payload: payload),
        expiry: .after(seconds: 6, hover: .restartFull),
        // #3912: the sentence wraps and the chip grows taller; its buttons stay put.
        requestedWidth: .fixed(340))  // :1410

    case .cachingModel(let engineLabel):
      return notice(
        id: id, kind: .warmingUp, text: DictationNarrator.coldStartTitle,
        secondary: DictationNarrator.coldStartSubtitle(engineLabel: engineLabel),
        width: .fixed(messageWidth),  // #3912; was 300 x 56 (:483)
        expiry: .after(seconds: 2))  // :642

    case .engineReady:
      return notice(
        id: id, kind: .ready, text: DictationNarrator.readyTitle,
        width: .fixed(messageWidth),  // #3912; was 240 x 44 (:498)
        expiry: .after(seconds: 1.5))  // :657

    case .recoveringLastRecording:
      return recoveryNotice(id: id, offer: nil)

    case .recoverySucceeded:
      // `.ready`, NOT `.notification`. The shipped site draws
      // `ColdStartNoticeView(title:subtitle:icon: .ready)` — the same green
      // success mark `.engineReady` uses — and routing it through
      // `NotificationOverlayView` would have painted a success message as a
      // warning, which is the exact failure this whole mapping exists to stop.
      return notice(
        id: id, kind: .ready, text: DictationNarrator.recoverySucceededTitle,
        secondary: DictationNarrator.recoverySucceededSubtitle,
        width: .fixed(messageWidth),  // #3912; was 300 x 56 (:516)
        expiry: .after(seconds: 3))  // :675

    case .bluetoothAwareness(let name, let confirmed):
      // Only the post-consent acknowledgement expires. The original prompt
      // remains until the user answers it or a recording replaces it.
      return PillDefinition(
        // that site calls `showPanel` with NO `scheduleAutoDismiss`: the card is
        // PERSISTENT until something replaces it. The first version gave it a
        // 6-second dwell, which would have made it vanish on its own.
        id: id, content: .bluetoothAwareness(deviceName: name, confirmed: confirmed),
        expiry: confirmed ? .after(seconds: 8, hover: .restartFull) : .untilReplaced,
        requestedWidth: .fixed(320))

    case .polishSetupCard(let model):
      // #3438: the Bluetooth card's shape and lifetime: persistent until answered or replaced,
      // a fixed 320 wide, height from its content.
      return PillDefinition(
        id: id, content: .polishSetupCard(model), expiry: .untilReplaced,
        requestedWidth: .fixed(320))

    case .remoteDesktopDiscovery(let model):
      // #5073/#5087: 320pt card chrome; auto-dismisses after 3s (hover pauses/restarts dwell).
      return PillDefinition(
        id: id, content: .remoteDesktopDiscovery(model),
        expiry: .after(seconds: 3, hover: .restartFull),
        requestedWidth: .fixed(320))

    case .parakeetUpgrade(let model):
      // #3546 A3: the cold-start pill's shape (title and subtitle; #3912 wraps it at
      // `messageWidth` with a content height, where it was 300 x 56). Downloading
      // stays six seconds while its progress line moves; installing waits for its replacement
      // (ready, or a dismissal when v3 serves again); ready leaves after three seconds, like
      // the recovery success pill.
      let expiry: OverlayExpiry
      switch model.phase {
      case .downloading: expiry = .after(seconds: 6)
      case .installing: expiry = .untilReplaced
      case .ready: expiry = .after(seconds: 3)
      }
      return PillDefinition(
        id: id, content: .parakeetUpgrade(model), expiry: expiry,
        requestedWidth: .fixed(messageWidth))

    case .polishDownloadComplete(let model):
      // #4845 LIFE-5: the upgrade ready pill's shape and three-second dwell.
      return PillDefinition(
        id: id, content: .polishDownloadComplete(model), expiry: .after(seconds: 3),
        requestedWidth: .fixed(messageWidth))

    case .starParty(let model):
      // #5582: the setup card's shape and lifetime.
      return PillDefinition(
        id: id, content: .starParty(model), expiry: .untilReplaced,
        requestedWidth: .fixed(320))

    case .correctionLearned(let model):
      // 2026-09-21 plan §3.1 step 9, widened to three seconds on 2026-09-22
      // (founder, live UAT: "the pill wasn't there long enough"), to four on
      // 2026-09-27 (founder, ENVIOUSWISPR-5E) alongside the countdown rail
      // `CorrectionLearnedPillView` draws, and to twelve on 2026-11-17/18
      // (founder, #4675). The 2026-09-27 decision that hover does NOT stop the
      // timer ("hovering over pill does not stop the timer") is RETIRED: hover
      // now freezes the countdown and leaving resumes it with at least two
      // seconds left. Measured width: the view pins none, and the sentence
      // shrinks to fit one line. The `Undone` / `Couldn’t undo` results re-arm
      // their own dwell in the reducer.
      return PillDefinition(
        id: id, content: .correctionLearned(model),
        expiry: .after(
          seconds: CorrectionLearnedPillCopy.learnedDwellSeconds,
          hover: .resume(floorSeconds: CorrectionLearnedPillCopy.hoverResumeFloorSeconds)),
        requestedWidth: .measured)

    case .correctionLearnedSaveError(let error):
      return PillDefinition(
        id: id, content: .correctionLearnedSaveError(error),
        expiry: .after(seconds: CorrectionLearnedPillCopy.errorDwellSeconds, hover: .ignore),
        requestedWidth: .measured)

    case .escapeRecovery(let transcriptID):
      return PillDefinition(
        // **THIS expiry is the only one. The director owns it; the view draws
        // it.** Three seconds, hover-pausable, exactly like any other dwell.
        //
        // The shipped panel could not do that -- it had no single owner of
        // expiry, so a panel-level timer could not be paused by a hover only the
        // view sees and the view kept its own. That reason died with the
        // retained window, and this comment used to LEAD with it as though it
        // were still true, correcting itself only at the end.
        //
        // It cost two independent three-second timers running side by side from
        // the cutover until cloud review found the rail finishing while the pill
        // was still on screen. The trap worth naming: a comment asserting a
        // FUTURE state ("a later chunk removes the view's task") is invisible to
        // every diff review, because nothing in a diff can contradict a promise.
        // C4 was recorded as doing it and did not; C18 did.
        id: id, content: .escapeRecovery(transcriptID: transcriptID),
        expiry: .after(seconds: 3, hover: .restartFull), requestedWidth: .measured)

    case .recording(let level, let design):
      // Moved from `OverlayReducer.presentation(for:id:)` in C3a with its own
      // comment, which is repaired rather than carried: the reducer's version
      // said the 92 was "the NON-preview answer" and that the DIRECTOR overrode
      // it to content-sized when preview was on. That was true and was the whole
      // of G3 — two authorities for one geometry, one of them ignored. There is
      // now one. The definition carries the RESOLVED design's own width and
      // height, so nothing downstream has anything left to override.
      //
      // #4841: every design is content-sized from the first frame. The Capsule
      // and Level Rail used to reserve a fixed 92-point box for the #1060 banner,
      // because they could not grow; their notice is now a separate bubble and
      // the window follows its measured height like the reading well's.
      return PillDefinition(
        id: id,
        content: .recording(audioLevel: level, isLocked: false, notice: nil, design: design),
        expiry: .untilReplaced, requestedWidth: .fixed(design.width),
        reservesFixedHeight: nil)

    case .importStatus(let message):
      // Lifted from `reduceImportStatus`, where it was minted inline. The
      // ADMISSION rule around it — that a status pill may only replace itself —
      // stays on the reducer, because admission is a function of `OverlayState`
      // and not of this value.
      return PillDefinition(
        id: id,
        content: .notice(NoticeModel(kind: .importStatus, text: message, isMultiline: true)),
        // `ImportStatusOverlayView` uses `.frame(maxWidth: 280)` — a BOUND, not a
        // width — under `fitToContent`, so this is measured too.
        expiry: .after(seconds: 3), requestedWidth: .measured)  // :1105, :1148

    }
  }

  // MARK: - Shared shape

  static func offeredRecoveryAnnouncement() -> OverlayAnnouncement {
    let base = DictationNarrator.announcement(for: .recoveringLastRecording)
    return .high("\(base) \(OverlayCardMenu.menuHint)")
  }

  /// Discard carries the sampled engine admission only for a genuine blocked record request.
  static func recoveryNotice(id: PresentationID, offer: RecoveryDiscardOffer?) -> PillDefinition {
    return notice(
      id: id, kind: .recovery, text: DictationNarrator.recoveryTitle,
      secondary: DictationNarrator.recoverySubtitle,
      // Deliberately NOT the title. The spoken label drops the title's
      // ellipsis, and `DictationNarratorTests` pins the two as different
      // strings — the leaf used to read this constant itself, which is the
      // duplication this chunk removes.
      accessibilityLabel: DictationNarrator.recoveryAccessibilityLabel,
      width: .fixed(messageWidth),  // #3912; was 320 x 56 (:530)
      // that site gives it a 6-second dwell. The first version said `.untilReplaced`,
      // which would have left the recovery pill on screen forever.
      expiry: .after(seconds: 6), isMultiline: true,
      action: NoticeAction(
        label: String(
          localized: "Discard",
          comment:
            "Button to discard pending work, including a recovering recording or an uncommitted word or snippet import."
        ),
        accessibilityLabel: DictationNarrator.discardRecoveringRecordingLabel,
        action: .discardRecovery(offer)))
  }

  /// **The widest a message pill gets, and it never stretches past it (#3912).**
  /// Warnings, errors, interruptions and the two-line notices wrap at this width
  /// and take their height from the text, so a long translation adds lines and
  /// never ends in "…". A short message still draws its own compact capsule:
  /// `OverlayRootView.contentWidthProposal(for:)` proposes the width, and the
  /// leaf hugs its content inside it. Founder-approved design, 2026-10-17.
  static let messageWidth: CGFloat = 320

  /// #5005 §3.7: the clipboard-fallback pill drawn in the place of an Accessibility toast that
  /// is not shown this session, for a Record and translate take that ended untranslated. The
  /// SAME pill (look, width rule, dwell) as `.clipboardFallback`; only its words add the
  /// translation sentence. Minted only by `OverlayReducer.reduceAccessibilityNotice`, whose
  /// intent stays the untranslated toast's, so it has no request case of its own.
  static func untranslatedClipboardFallback(id: PresentationID) -> PillDefinition {
    clipboardFallback(id: id, text: DictationNarrator.clipboardFallbackUntranslatedText)
  }

  /// #5005: the translation warning's words for an Escape Recovery Undo of a take whose
  /// translation failed: `lead` (the copied sentence the delivery would show, if any), then the
  /// existing translation sentence. The words the completion's own warning uses,
  /// `PipelineStateChangeHandler.translationDisclosure(lead:setupReason:)` with no setup reason;
  /// that owner is main-actor and internal to the pipeline module, so the reducer cannot call it,
  /// and `PillCatalogRoundTripTests` pins this join equal to it for every lead the reducer
  /// passes.
  static func untranslatedDisclosure(lead: String?) -> String {
    let trimmed = lead?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !trimmed.isEmpty else { return PolishNotice.translationFailureText }
    guard let last = trimmed.last, !".!?。！？".contains(last) else {
      return "\(trimmed) \(PolishNotice.translationFailureText)"
    }
    return "\(trimmed). \(PolishNotice.translationFailureText)"
  }

  /// #5005: the words of a failed translation's warning before its translation sentence (a
  /// setup reason, a data-loss sentence), or nil when it says the translation sentence alone.
  static func untranslatedDetail(of message: String) -> String? {
    let sentence = PolishNotice.translationFailureText
    guard message.hasSuffix(sentence) else { return nil }
    let detail = message.dropLast(sentence.count).trimmingCharacters(in: .whitespacesAndNewlines)
    return detail.isEmpty ? nil : detail
  }

  /// `text` ending in a full stop, as the disclosures join their parts.
  static func sentence(_ text: String) -> String {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let last = trimmed.last, !".!?。！？".contains(last) else { return trimmed }
    return trimmed + "."
  }

  /// #5005: whether a warning carries the translation fact, which reads longer than one sentence.
  private static func isTranslationWarning(_ reason: RecordingWarningReason) -> Bool {
    if case .translationFailed = reason { return true }
    return false
  }

  /// The clipboard-fallback pill, one owner for both wordings.
  private static func clipboardFallback(id: PresentationID, text: String) -> PillDefinition {
    // `PolishingOverlayView` pins no width, so the pill is measured from its text; it keeps the
    // 2.5 s dwell the clipboard-fallback pill has always had.
    notice(
      id: id, kind: .processing, text: text, width: .measured,
      expiry: .after(seconds: 2.5))
  }

  /// `fixedHeight` is the shipped `showPanel(height:)` for this notice, and
  /// omitting it means CONTENT-SIZED, which is what `fitToContent: true` does at
  /// the shipped site.
  ///
  /// **It defaults to nil and that default is a trap worth naming.** Every
  /// notice in the first port took it, so eight pills that reserve a fixed box
  /// became content-sized — a geometry change with no compiler error, no test
  /// failure and no mention in any diff. `noticeGeometryIsPinned` sweeps the
  /// closed set against the shipped call sites so a new row cannot inherit the
  /// default silently.
  private static func notice(
    id: PresentationID, kind: NoticeModel.Kind, text: String, secondary: String? = nil,
    accessibilityLabel: String? = nil,
    width: OverlayWidth, fixedHeight: CGFloat? = nil,
    expiry: OverlayExpiry = .untilReplaced, severity: NoticeModel.Severity = .neutral,
    isMultiline: Bool = false, action: NoticeAction? = nil
  ) -> PillDefinition {
    PillDefinition(
      id: id,
      content: .notice(
        NoticeModel(
          kind: kind, text: text, secondaryText: secondary,
          accessibilityLabel: accessibilityLabel, severity: severity,
          isMultiline: isMultiline, action: action)),
      expiry: expiry, requestedWidth: width, reservesFixedHeight: fixedHeight)
  }
}

/// The pipeline intent a request mirrors, where one exists.
///
/// **This and `PillCatalogRequest(pipeline:)` are one bijection written twice,
/// which is a duplicate-authority risk and is therefore CHECKED rather than
/// intended.** `PillCatalogRoundTripTests` walks every `OverlayIntent` arm and
/// every `PillCatalogRequest` case and requires both directions to agree, so a
/// case added to one side and forgotten on the other fails a test rather than
/// silently resolving to the wrong pill.
extension PillCatalogRequest {
  var matchingIntent: OverlayIntent? {
    switch self {
    case .recording(let level, _): return .recording(audioLevel: level)
    case .hidden: return .hidden
    case .processing(let phase): return .processing(phase: phase)
    case .clipboardFallback: return .clipboardFallback
    case .remoteClipboardFallback: return .remoteClipboardFallback
    case .screenSharingClipboardNotice(let verifiedOff):
      return .screenSharingClipboardNotice(verifiedOff: verifiedOff)
    case .accessibilityToast: return .accessibilityToast
    case .accessibilityToastUntranslated: return .accessibilityToastUntranslated
    case .warning(let reason): return .warning(reason: reason)
    case .error(let reason): return .error(reason: reason)
    // #2664: the hint is dropped here by design — `OverlayIntent` is reason-only.
    case .advisory(let reason, _): return .advisory(reason: reason)
    case .interruption(let reason): return .interruption(reason: reason)
    case .passiveChip(let payload): return .passiveChip(payload: payload)
    case .cachingModel(let engineLabel): return .cachingModel(engineLabel: engineLabel)
    case .engineReady: return .engineReady
    case .recoveringLastRecording: return .recoveringLastRecording
    case .recoverySucceeded: return .recoverySucceeded
    case .bluetoothAwareness: return .bluetoothAwareness
    case .escapeRecovery(let transcriptID): return .escapeRecovery(transcriptID: transcriptID)
    case .importStatus, .meetingSummaryLimit, .correctionLearned, .correctionLearnedSaveError,
      .polishSetupCard, .remoteDesktopDiscovery, .parakeetUpgrade, .polishDownloadComplete,
      .starParty:
      return nil
    }
  }

  /// The request a NON-RECORDING pipeline intent resolves to.
  ///
  /// **`nil` for `.recording` and only for `.recording`, and since C3a that is a
  /// permanent fact rather than a staging one.** A recording pill cannot be
  /// requested without a resolved design; a caller holding only an intent has not
  /// resolved one and has no business minting one. The recording request is built
  /// from its case directly, at the one site that has a design to give it.
  ///
  /// The name says `nonRecording` rather than `pipeline` so the refusal is
  /// legible at the call site instead of looking like a failure that might mean
  /// something else.
  init?(nonRecording intent: OverlayIntent) {
    switch intent {
    case .recording: return nil
    case .hidden: self = .hidden
    case .processing(let phase): self = .processing(phase: phase)
    case .clipboardFallback: self = .clipboardFallback
    case .remoteClipboardFallback: self = .remoteClipboardFallback
    case .screenSharingClipboardNotice(let verifiedOff):
      self = .screenSharingClipboardNotice(verifiedOff: verifiedOff)
    case .accessibilityToast: self = .accessibilityToast
    case .accessibilityToastUntranslated: self = .accessibilityToastUntranslated
    case .warning(let reason): self = .warning(reason: reason)
    case .error(let reason): self = .error(reason: reason)
    case .advisory(let reason): self = .advisory(reason: reason)
    case .interruption(let reason): self = .interruption(reason: reason)
    case .passiveChip(let payload): self = .passiveChip(payload: payload)
    case .cachingModel(let engineLabel): self = .cachingModel(engineLabel: engineLabel)
    case .engineReady: self = .engineReady
    case .recoveringLastRecording: self = .recoveringLastRecording
    case .recoverySucceeded: self = .recoverySucceeded
    case .bluetoothAwareness: self = .bluetoothAwareness(deviceName: nil)
    case .escapeRecovery(let transcriptID): self = .escapeRecovery(transcriptID: transcriptID)
    }
  }
}
