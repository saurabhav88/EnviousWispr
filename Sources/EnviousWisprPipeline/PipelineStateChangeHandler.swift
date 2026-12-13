import EnviousWisprCore
import EnviousWisprLLM
import Foundation

/// #4930: enqueues the pending row's delivery refresh; the closure runs inside the History command
/// when the row is still live (the Escape offer).
package typealias PendingTranscriptRefresh = @MainActor (
  Transcript, FinishedTakePublication?, (@MainActor () -> Void)?
) -> Void

/// #5005 §3.7, §9: a setup-blocked Record and translate take's translation disclosure, handed
/// to the AI polish setup card. The card shows `sentence`; if the card does not render and stay
/// valid (declined, refused, withdrawn, cancelled while pending), its owner calls
/// `showFallbackWarning()`. One-shot: only the first call writes; later calls do nothing.
/// A decline in the completion's own turn (before `completionTurnEnded()`) shows the warning at
/// once (`immediate`), so a dictation started right after cannot cancel it (Codex whole-diff
/// round 8). A later one (a card withdrawn or cancelled after the completion) writes the take's
/// delayed warning slot (`fallback`), which shows only while that take is still the completed
/// one, so it never replaces a newer take's overlay.
@MainActor
public final class SetupCardTranslationNotice {
  /// The translation sentence the card adds to its body (`PolishNotice.translationFailureText`).
  public let sentence: String
  private var immediate: (@MainActor () -> Void)?
  private var fallback: (@MainActor () -> Void)?

  public init(
    sentence: String, immediate: (@MainActor () -> Void)? = nil,
    fallback: @escaping @MainActor () -> Void
  ) {
    self.sentence = sentence
    self.immediate = immediate
    self.fallback = fallback
  }

  /// The completion that made this notice has finished handing it on; a later decline uses the
  /// delayed slot.
  public func completionTurnEnded() { immediate = nil }

  /// Writes the held warning once. Nothing after the first call.
  public func showFallbackWarning() {
    let pending = immediate ?? fallback
    immediate = nil
    fallback = nil
    pending?()
  }
}

/// #5005: what one completion tells the AI polish setup card.
package struct PipelineCompletionCardTerms {
  /// #3438: a data-loss disclosure (or #5005 a scheduled translation warning, or the
  /// Accessibility toast or combined clipboard notice carrying the translation fact) replaces the
  /// card for this take.
  package let withholdsSetupCard: Bool
  /// #5005: set only when the completion held its translation warning for the card.
  package let translationNotice: SetupCardTranslationNotice?
}

/// Executes the side-effect plan produced by `PipelineStateChangePlanner`.
///
/// One instance per pipeline (Parakeet / Whisper). The handler holds no
/// pipeline reference itself — the caller passes the pipeline-scoped inputs
/// (`pipelineOverlayIntent`, `lastPolishError`, `currentTranscript`) for each
/// transition. the former root state remains the owner of cross-pipeline state (the
/// `postCompletionWarningTask`, the tiebreaker, the hotkey register/unregister
/// ordering), and the handler reaches back into those through narrow
/// callbacks.
///
/// Why the warning task is NOT owned by the handler: the current production
/// `schedulePostCompletionWarning` at the former root-state file treats
/// the WhisperKit driver's state at `.complete` (pre-Rung-5 also `.ready`)
/// delayed guard. That check crosses pipeline boundaries (the warning can be
/// scheduled from Parakeet's closure and still fire if Whisper is in
/// `.ready` when the 400 ms sleep wakes). Moving the task into a per-pipeline
/// handler would split that shared lifecycle across two owners — a behavior
/// change, not a refactor. Preserved verbatim via the `cancelPendingWarning`
/// and `schedulePolishFailedWarning` callbacks.
@MainActor
public final class PipelineStateChangeHandler {
  /// Overlay show is now a closure rather than a protocol existential. The
  /// caller wires this directly to the concrete `RecordingOverlayPanel.show(
  /// intent:levelSampleProvider:isRecordingLocked:)` so dispatch is static,
  /// matching commit-1's inline behavior exactly.
  public typealias ShowOverlay = @MainActor (OverlayIntent) -> Void

  private let showOverlay: ShowOverlay
  private let cancelPendingWarning: @MainActor () -> Void
  private let schedulePolishFailedWarning: @MainActor (RecordingWarningReason) -> Void
  /// #4930 phase 2: refresh the delivered row's metrics for this take's live publication and
  /// run the durable-save spool cleanup. Inserts nothing; the History commit already did.
  private let refreshCompletedTranscript:
    @MainActor (Transcript, FinishedTakePublication?) -> Void
  private let reportDictationCompleted: @MainActor (Transcript) -> Void
  private let reportPipelineFailed: @MainActor (String) -> Void
  /// #1167: schedule the transient "Couldn't save to history: <reason>" pill.
  private let scheduleHistorySaveFailedWarning: @MainActor (String) -> Void
  /// #1434: schedule the transient salvaged-lead disclosure pill.
  private let scheduleSalvagedLeadWarning: @MainActor () -> Void
  /// #1408: schedule the transient interruption disclosure pill. The callback
  /// carries the two typed facts (disclosure + also-trimmed-lead) unchanged;
  /// #1567: `DictationNarrator` owns all four sentences.
  private let scheduleInterruptionWarning:
    @MainActor (_ disclosure: CompletionInterruptionDisclosure, _ alsoTrimmedLead: Bool) -> Void
  /// #2087: refresh the just-saved PENDING row (same live publication only) and run the
  /// durable-save spool cleanup. Distinct from the completed refresh because the row is
  /// temporary and separately presented; chunks 9 and 10 own its lifetime and its badge.
  /// #4930: enqueues the refresh as a History command; the Escape offer (`onLive`) runs inside
  /// it, only while the row is still live.
  private let refreshPendingTranscript: PendingTranscriptRefresh
  /// #2087: present the Escape Recovery pill for a durably saved row. Takes the
  /// payload the plan cannot carry, so a pill can never be raised pointing at
  /// nothing. Chunk 8 supplies the implementation and owns the dwell.
  private let presentEscapeRecoveryPill: @MainActor (CancelUndoPayload) -> Void
  /// #2087: emit `escape_recovery.completed` with its terminal outcome.
  /// #2087: takes the TRANSCRIPT alongside the outcome, because every number
  /// the completion event needs — ASR and polish latency, total processing
  /// time, backend, and the persisted take id — already lives on the row that
  /// was just written. Reaching back into the driver for them instead would
  /// read whatever it holds NOW, which after a fast follow-up recording is a
  /// different take. Nil for `.nothingToRestore`, which has no row by
  /// definition.
  private let reportEscapeRecoveryCompleted:
    @MainActor (EscapeRecoveryTerminalOutcome, Transcript?) -> Void
  /// #5073: offers the once-per-launch remote desktop discovery card instead of the compact
  /// remote clipboard fallback pill when eligible. Returns `true` if the card took the slot.
  private let presentRemoteDesktopDiscovery: @MainActor (String) -> Bool

  package init(
    showOverlay: @escaping ShowOverlay,
    cancelPendingWarning: @escaping @MainActor () -> Void,
    schedulePolishFailedWarning: @escaping @MainActor (RecordingWarningReason) -> Void,
    refreshCompletedTranscript: @escaping @MainActor (Transcript, FinishedTakePublication?) -> Void,
    reportDictationCompleted: @escaping @MainActor (Transcript) -> Void,
    reportPipelineFailed: @escaping @MainActor (String) -> Void,
    scheduleHistorySaveFailedWarning: @escaping @MainActor (String) -> Void,
    scheduleSalvagedLeadWarning: @escaping @MainActor () -> Void = {},
    scheduleInterruptionWarning: @escaping @MainActor (
      _ disclosure: CompletionInterruptionDisclosure, _ alsoTrimmedLead: Bool
    ) -> Void = { _, _ in },
    // #2087: no-op defaults, so a call site supplying none of the three behaves
    // exactly as it did. `PipelineStateChangeHandlerFactory` supplies all three.
    // Fails closed: a caller that supplies none never offers a row it cannot show is live.
    refreshPendingTranscript: @escaping PendingTranscriptRefresh = { _, _, _ in },
    presentEscapeRecoveryPill: @escaping @MainActor (CancelUndoPayload) -> Void = { _ in },
    reportEscapeRecoveryCompleted: @escaping @MainActor (
      EscapeRecoveryTerminalOutcome, Transcript?
    ) -> Void = { _, _ in },
    presentRemoteDesktopDiscovery: @escaping @MainActor (String) -> Bool = { _ in false }
  ) {
    self.showOverlay = showOverlay
    self.cancelPendingWarning = cancelPendingWarning
    self.schedulePolishFailedWarning = schedulePolishFailedWarning
    self.refreshCompletedTranscript = refreshCompletedTranscript
    self.reportDictationCompleted = reportDictationCompleted
    self.reportPipelineFailed = reportPipelineFailed
    self.scheduleHistorySaveFailedWarning = scheduleHistorySaveFailedWarning
    self.scheduleSalvagedLeadWarning = scheduleSalvagedLeadWarning
    self.scheduleInterruptionWarning = scheduleInterruptionWarning
    self.refreshPendingTranscript = refreshPendingTranscript
    self.presentEscapeRecoveryPill = presentEscapeRecoveryPill
    self.reportEscapeRecoveryCompleted = reportEscapeRecoveryCompleted
    self.presentRemoteDesktopDiscovery = presentRemoteDesktopDiscovery
  }

  /// Drive the full state-change behavior contract for one pipeline.
  ///
  /// Step 1 — delegate plan derivation to the pure planner (tested
  /// comprehensively in `PipelineStateChangePlannerTests`).
  /// Step 2 — execute each side effect through the injected dependencies.
  /// No decision logic beyond translating typed effects into calls.
  ///
  /// #3438: answers whether the executed plan scheduled a data-loss disclosure, so the AI
  /// polish setup card does not spend its one showing on a moment that disclosure replaces.
  /// #5005: also withheld when it scheduled the translation warning, or showed the Accessibility
  /// toast or the combined clipboard notice carrying the translation fact. A setup-blocked translate take whose card can show
  /// instead returns the held warning as `translationNotice`.
  @discardableResult
  package func handle(
    to newState: any PipelineStateProtocol,
    pipelineOverlayIntent: OverlayIntent,
    lastPolishNotice: PolishNotice?,
    currentTranscript: Transcript?,
    historySaved: Bool,
    historySaveReason: String?,
    // #4930 phase 2: the publication this take's History commit made (nil when it failed).
    historyPublication: FinishedTakePublication? = nil,
    salvagedLead: Bool = false,
    interruptionDisclosure: CompletionInterruptionDisclosure? = nil,
    // #2087: this session's completion, taken from the driver moments earlier.
    // It splits here and only here: the sendable outcome goes into the plan, the
    // paste target stays behind. `PipelineStateChangePlan` is `Sendable` and
    // `AXUIElement` is a main-actor handle, so the plan can say THAT a pill is
    // due and never what it points at. Nil for every user with the setting off,
    // which is the default. Being wired is not the same as being able to fire,
    // and conflating the two is how a dormant path gets read as a live one.
    escapeRecoveryCompletion: EscapeRecoveryCompletion? = nil,
    // #3438: the concluded take's polish met a confirmed unfinished setup; see the planner.
    polishSetupBlocked: Bool = false,
    clipboardCopy: Bool? = nil,
    clipboardPolishReason: String? = nil,
    // #5005: the concluded take's confirmed unfinished setup, as its short reason; read only
    // for a failed translation, whose warning replaces the setup card.
    polishSetupReason: String? = nil,
    // #5005: the sentence the overlay shows for a delivery notice or a warning, so the one
    // translation warning can lead with the disclosure it replaces. AppKit's narrator owns
    // those words; this module cannot reach them. The only production caller
    // (`PipelineStateChangeDispatch`) supplies it. Nil drops only that lead sentence: the
    // translation sentence itself is always shown.
    translationLeadSentence: @MainActor (OverlayIntent) -> String? = { _ in nil },
    // #5073: non-nil when this take copied only because a third-party remote desktop app was
    // targeted while `remoteDesktopPasteMode == .off`.
    remoteDesktopDiscoveryAppName: String? = nil
  ) -> PipelineCompletionCardTerms {
    let plan = PipelineStateChangePlanner.plan(
      to: newState,
      pipelineOverlayIntent: pipelineOverlayIntent,
      isClipboardFallback: currentTranscript?.metrics?.pasteTier == "clipboard_only"
        || currentTranscript?.metrics?.pasteTier == "clipboard_only_ax_denied"
        || currentTranscript?.metrics?.deliveryOutcome == ExecutionMetrics.automaticPasteDisabledDelivery,
      clipboardFallbackReason: currentTranscript?.metrics?.clipboardFallbackReason
        .flatMap(ClipboardFallbackReason.init(rawValue:)) ?? .standard,
      isAccessibilityToast: currentTranscript?.metrics?.pasteTier == "clipboard_only_ax_denied",
      lastPolishNotice: lastPolishNotice,
      hasCurrentTranscript: currentTranscript != nil,
      historySaved: historySaved,
      historySaveReason: historySaveReason,
      salvagedLead: salvagedLead,
      interruptionDisclosure: interruptionDisclosure,
      escapeRecoveryOutcome: escapeRecoveryCompletion?.outcome,
      polishSetupBlocked: polishSetupBlocked,
      clipboardCopy: clipboardCopy,
      clipboardPolishReason: clipboardPolishReason,
      polishSetupReason: polishSetupReason
    )
    var translationNotice: SetupCardTranslationNotice?
    for effect in plan.effects {
      switch effect {
      case .cancelPendingWarning:
        cancelPendingWarning()
      case .schedulePolishFailedWarning:
        schedulePolishFailedWarning(.polishFailed)
      case .scheduleTranslationWarning(let primary, let setupReason):
        // #5005 §3.7: one warning, through the same single slot, its lead first.
        let lead = primary.flatMap { translationLeadSentence($0) }
        schedulePolishFailedWarning(
          .translationFailed(
            message: Self.translationDisclosure(lead: lead, setupReason: setupReason)))
      case .deferTranslationWarning(let primary, let setupReason):
        // #5005 §9: the same words, written once by the card's owner only if the card does not
        // render and stay valid.
        let lead = primary.flatMap { translationLeadSentence($0) }
        let message = Self.translationDisclosure(lead: lead, setupReason: setupReason)
        translationNotice = SetupCardTranslationNotice(
          sentence: PolishNotice.translationFailureText,
          immediate: { [showOverlay] in
            showOverlay(.warning(reason: .translationFailed(message: message)))
          }
        ) { [schedulePolishFailedWarning] in
          schedulePolishFailedWarning(.translationFailed(message: message))
        }
      case .showUntranslatedDeliveryNotice(let primary, let detail):
        // #5005 §3.7: the delivery fact and the translation sentence, shown now as one notice,
        // never through the delayed slot. A remote clipboard fallback does not offer the remote
        // desktop discovery card on this take: the card cannot carry either fact, and it is
        // offered again on the next such take, while the facts belong to this one.
        showOverlay(
          .warning(
            reason: .translationFailed(
              message: Self.translationDisclosure(
                lead: primary.flatMap { translationLeadSentence($0) }, setupReason: detail))))
      case .scheduleClipboardPolishWarning(let copied, let reason):
        schedulePolishFailedWarning(.clipboardPolishFailed(copied: copied, reason: reason))
      case .showOverlay(let intent):
        if intent == .remoteClipboardFallback,
          !plan.schedulesDataLossDisclosure,
          let appName = remoteDesktopDiscoveryAppName,
          presentRemoteDesktopDiscovery(appName)
        {
          break
        }
        showOverlay(intent)
      case .refreshCompletedTranscript:
        if let t = currentTranscript {
          refreshCompletedTranscript(t, historyPublication)
        }
      case .reportDictationCompleted:
        if let t = currentTranscript {
          reportDictationCompleted(t)
        }
      case .reportPipelineFailed(let msg):
        reportPipelineFailed(msg)
      case .scheduleHistorySaveFailedWarning(let reason):
        scheduleHistorySaveFailedWarning(reason)
      case .scheduleSalvagedLeadWarning:
        scheduleSalvagedLeadWarning()
      case .scheduleInterruptionWarning(let disclosure, let alsoTrimmedLead):
        scheduleInterruptionWarning(disclosure, alsoTrimmedLead)
      case .refreshPendingTranscript:
        if let t = currentTranscript {
          let payload = escapeRecoveryCompletion?.payload
          refreshPendingTranscript(t, historyPublication) { [presentEscapeRecoveryPill] in
            if let payload { presentEscapeRecoveryPill(payload) }
          }
        }
      case .reportEscapeRecoveryCompleted(let outcome):
        reportEscapeRecoveryCompleted(outcome, currentTranscript)
      }
    }
    // #5005: a scheduled translation warning, the Accessibility toast carrying the translation
    // fact, or the combined clipboard notice replaces this take's setup card too, so the caller
    // withholds the card exactly as it does for a data-loss disclosure.
    return PipelineCompletionCardTerms(
      withholdsSetupCard: plan.schedulesDataLossDisclosure || plan.schedulesTranslationWarning
        || plan.showsUntranslatedAccessibilityToast || plan.showsUntranslatedDeliveryNotice,
      translationNotice: translationNotice)
  }

  /// #5005 §3.7: the translation warning's words: the disclosure it replaces, then the setup
  /// reason, then the existing translation sentence, each ending as a sentence.
  static func translationDisclosure(lead: String?, setupReason: String?) -> String {
    let parts = [lead, setupReason].compactMap { part -> String? in
      let trimmed = part?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      guard !trimmed.isEmpty else { return nil }
      guard let last = trimmed.last, !".!?。！？".contains(last) else { return trimmed }
      return trimmed + "."
    }
    return (parts + [PolishNotice.translationFailureText]).joined(separator: " ")
  }
}
