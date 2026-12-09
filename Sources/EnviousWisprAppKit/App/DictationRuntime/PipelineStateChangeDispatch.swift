import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// Assembles the arguments for one `PipelineStateChangeHandler.handle(...)` call
/// from the driver that produced the transition.
///
/// Extracted from `DictationLifecycleCoordinator` (#2087). The Parakeet and
/// WhisperKit paths built this identical argument list twice, differing only in
/// which driver they read, so every field added to the contract had to be added
/// in two places and could be added correctly in one. That is a defect waiting
/// on the next contributor, not a style preference — `salvagedLead` and
/// `interruptionDisclosure` were each written twice before this one.
///
/// It shrinks the coordinator by REMOVING code rather than relocating a
/// symptom, and it adds no collaborator (a namespace with one static method
/// holds no state) and no import the coordinator did not already have.
@MainActor
enum PipelineStateChangeDispatch {

  /// Run one state-change handler against its driver's current readings.
  ///
  /// **The Escape Recovery completion is TAKEN here, and taking is destructive**
  /// (#2087). Today the take always answers nil — nothing produces a completion
  /// yet. This is the window such a producer has to aim at: the
  /// terminal cleanup nils the paste target before `onStateChange` fires, so a
  /// completion frozen after it would carry nothing, and one read later than
  /// here would find nothing. A second notification for the same session takes
  /// nil, which is what stops one cancelled dictation being offered back twice.
  static func run(
    _ handler: PipelineStateChangeHandler,
    driver: KernelDictationDriver,
    to newState: PipelineState
  ) {
    let clipboardCopy = driver.intentionalClipboardCopy
    let clipboardPolishReason = clipboardCopy.flatMap { _ in
      driver.lastPolishNotice?.text ?? driver.concludedPolishTake.flatMap {
        PolishSetupSurfaceCopy.shortReason(for: $0)
      }
    }
    // #5005: the setup reason a failed translation's warning carries in the card's place.
    let polishSetupReason =
      driver.lastPolishSetupBlocked
      ? driver.concludedPolishTake.flatMap { PolishSetupSurfaceCopy.translationSetupReason(for: $0) }
      : nil
    let cardTerms = handler.handle(
      to: newState,
      pipelineOverlayIntent: driver.overlayIntent,
      lastPolishNotice: driver.lastPolishNotice,
      currentTranscript: driver.currentTranscript,
      historySaved: driver.lastHistorySaved,
      historySaveReason: driver.lastHistorySaveReason,
      historyPublication: driver.lastHistoryPublication,
      salvagedLead: driver.lastSalvagedLeadTrimMs != nil,
      // #1408 (A1): the full typed disclosure, not a Bool. nil = normal
      // completion; `.deviceRemoved` = verified removal (may say "Microphone
      // disconnected"); `.otherInterruption` = salvaged with the mic, as far as
      // we know, still attached (neutral copy). The factory owns the sentences.
      // #4841: a silent tail after speech is a normal completion with no
      // disclosure; only a real interruption cause produces one.
      interruptionDisclosure: CompletionInterruptionDisclosure(cause: driver.lastAudioInterruptionCause),
      escapeRecoveryCompletion: driver.takeEscapeRecoveryCompletion(),
      // #3438: the concluded take's own typed outcome, read before planning, so a confirmed
      // setup problem replaces the failure pill with the setup card.
      polishSetupBlocked: driver.lastPolishSetupBlocked,
      clipboardCopy: clipboardCopy,
      clipboardPolishReason: clipboardPolishReason,
      polishSetupReason: polishSetupReason,
      translationLeadSentence: translationLeadSentence(for:),
      remoteDesktopDiscoveryAppName: driver.lastRemoteDesktopDiscoveryAppName)
    // #3438: after the completion is planned, the concluded take's polish outcome goes to the
    // AI polish setup warnings, once per take, from whichever backend ran it.
    // #5005: a scheduled translation warning, or the Accessibility toast carrying the translation
    // fact, withholds the card as a data-loss disclosure does. A setup-blocked translate take
    // whose card can show sends the held warning with it.
    driver.deliverPolishTakeOutcome(
      mayOfferCard: clipboardCopy == nil && !cardTerms.withholdsSetupCard,
      translation: cardTerms.translationNotice)
    // A card that declined above did so in this completion's turn and showed the warning now;
    // one that declines later uses the delayed slot.
    cardTerms.translationNotice?.completionTurnEnded()
  }

  /// #5005 §3.7: the words the overlay would have shown for the disclosure a failed
  /// translation's warning replaces, from the narrator and pill sentences that own them, so the
  /// one warning repeats them exactly. Nil for anything that is not such a disclosure. The
  /// Accessibility toast is not one: it keeps its own pill and carries the translation sentence.
  static func translationLeadSentence(for intent: OverlayIntent) -> String? {
    switch intent {
    case .clipboardFallback:
      return DictationNarrator.clipboardFallbackText
    case .remoteClipboardFallback:
      return DictationNarrator.remoteCopiedText
    case .screenSharingClipboardNotice(let verifiedOff):
      return DictationNarrator.screenSharingClipboardNoticeText(verifiedOff: verifiedOff)
    case .warning(let reason):
      return DictationNarrator.copy(for: reason)
    default:
      return nil
    }
  }
}
