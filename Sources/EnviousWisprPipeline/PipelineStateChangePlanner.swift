import EnviousWisprCore
import EnviousWisprLLM
import Foundation

/// Every side effect the state-change closure produces, as a value.
///
/// Executed in order by the caller. The caller owns stateful concerns
/// (the warning `Task`, the concrete telemetry service, the overlay panel);
/// the planner is a pure projection from inputs to this list.
enum PipelineStateSideEffect: Equatable, Sendable {
  /// Cancel any pending post-completion warning task. Emitted on every
  /// non-complete transition — mirrors the former root-state file behavior.
  case cancelPendingWarning

  /// Schedule the "Pasted without AI polish." warning 400 ms after
  /// completion. Emitted ONLY on `.complete` when a polish error was recorded
  /// AND the paste did not fall back to clipboard-only.
  case schedulePolishFailedWarning
  case scheduleClipboardPolishWarning(copied: Bool, reason: String)

  /// Render this intent on the overlay. Always emitted exactly once per call.
  case showOverlay(OverlayIntent)

  /// Refresh the just-completed take's row with its post-paste delivery metrics, and run the
  /// durable-save spool cleanup (#4930 phase 2). The row was already written AND shown by the
  /// finalizer's History commit before `.complete` fires, so this inserts nothing: it updates
  /// the metrics of that same live publication, and does nothing to a row Delete All, a
  /// deletion or a promotion has since removed or replaced. Emitted only when
  /// `hasCurrentTranscript` is true; `.complete` with `nil` transcript is treated as a
  /// transient stale-cache condition and nothing is emitted.
  case refreshCompletedTranscript

  /// Call `TelemetryService.shared.reportDictationCompleted(transcript:inputMode:)`
  /// using the caller's current transcript. Emitted only when `.complete` AND
  /// the pipeline has a current transcript — matches the former root state's `if let t`.
  case reportDictationCompleted

  // MARK: Escape Recovery (#2087)
  //
  // Value-only MARKERS. This plan is `Sendable`, and the pill's paste target is
  // not — `AXUIElement` and `NSRunningApplication` are main-actor handles. The
  // handler retains the real payload and requires it non-nil before presenting;
  // the plan only ever says THAT a pill is due, never what it points at.

  /// Refresh the just-saved PENDING row's delivery metrics (same live publication only) and
  /// run the durable-save spool cleanup.
  ///
  /// Distinct from `refreshCompletedTranscript`, and a saved Escape completion
  /// emits this one INSTEAD. They differ in what the row is: an ordinary
  /// completion is permanent History, while a pending row is temporary and
  /// separately presented (chunks 9 and 10 own its lifetime and its badge).
  /// Emitting both would run the cleanup twice and count one dictation under two
  /// identities — which is the reason the two are exclusive rather than ordered.
  /// The handler shows the Escape offer only while this refresh found its row live.
  case refreshPendingTranscript

  /// Emit `escape_recovery.completed` with its terminal outcome.
  ///
  /// Carries the outcome because `saved` / `empty` / `transcription_failed` /
  /// `save_failed` / `abandoned` are the question the feature exists to answer:
  /// whether people who opt in actually get their text back. A boolean would
  /// collapse a user's deliberate abandon into a failure of ours.
  case reportEscapeRecoveryCompleted(outcome: EscapeRecoveryTerminalOutcome)

  /// Call `TelemetryService.shared.pipelineFailed(...)` with the captured error
  /// code. The caller supplies the fixed `stage` / `errorCategory` / `backend`
  /// literals that today live in the former root state's closures.
  case reportPipelineFailed(errorCode: String)

  /// #1167: schedule the transient "Couldn't save to history: <reason>" pill
  /// ~400 ms after completion, concurrent with the (already-completed) paste.
  /// Emitted ONLY on `.complete` when the durable history save threw but
  /// delivery still ran (best-effort save). Reuses the single post-completion
  /// warning slot, so it is mutually exclusive with `schedulePolishFailedWarning`.
  case scheduleHistorySaveFailedWarning(reason: String)

  /// #1434: schedule the transient "Beginning of dictation was unclear and was
  /// skipped" pill on a SALVAGED completion — the degraded-lead retry recovered
  /// the transcript by trimming a poisoned prefix, so the pasted text is
  /// missing its lead, and a trimmed lead can invert meaning invisibly. The
  /// disclosure never touches the pasted text. Shares the single
  /// post-completion warning slot: history-save-failed > disconnect >
  /// salvaged-lead > polish-failed (rank 2 inserted by #1408).
  case scheduleSalvagedLeadWarning

  /// #1408: schedule the transient interruption pill on a completion whose
  /// capture was interrupted mid-recording. The pasted text is what survived,
  /// so the user must be told it may be cut short BEFORE they send it. The
  /// disclosure picks the sentence family: `.deviceRemoved` may say
  /// "Microphone disconnected"; `.otherInterruption` gets the neutral
  /// "Recording interrupted" wording (grounded review A1 — a non-disconnect
  /// salvage must not paste truncated text silently).
  ///
  /// `alsoTrimmedLead` is true when this take ALSO lost its opening to the
  /// degraded-lead retry (#1434). One take can lose both ends, and a plain
  /// ranking would tell the user only about the tail — so the combined case gets
  /// its own copy rather than suppressing the lead notice. One effect carrying
  /// flags, not two effects: the difference is a message, not a mechanism.
  case scheduleInterruptionWarning(
    disclosure: CompletionInterruptionDisclosure, alsoTrimmedLead: Bool)

  /// #5005 §3.7: a Record and translate take ended with untranslated text. The ONE warning this
  /// completion schedules, replacing whichever warning-slot effect the planner chose, so the
  /// slot never holds two warnings. `primary` is the disclosure that would have won without the
  /// translation fact: a higher-priority warning (`.warning`, a data-loss disclosure) or the
  /// real delivery notice (clipboard or Accessibility fallback, an intentional copy). Nil means
  /// an ordinary paste, or a route that confirmed no copy, so nothing about delivery is claimed.
  /// `setupReason` is the confirmed unfinished setup's short reason, carried when no data-loss
  /// disclosure leads, because this warning replaces that take's setup card. The handler
  /// writes the sentence: primary first, then setup, then the translation sentence.
  case scheduleTranslationWarning(primary: OverlayIntent?, setupReason: String?)

  /// #5005 §3.7, §9: the translation warning a setup-blocked Record and translate take would
  /// schedule, HELD rather than scheduled, because that take's AI polish setup card can still
  /// show and carry the translation sentence itself. Not a warning-slot write: the overlay is
  /// the ordinary setup-blocked take's, and the handler hands this to the card presenter, which
  /// writes the slot once (same words as `scheduleTranslationWarning`) only if the card does
  /// not render and stay valid. Never emitted beside a data-loss disclosure or an intentional
  /// copy; those keep the one folded warning.
  case deferTranslationWarning(primary: OverlayIntent?, setupReason: String?)

  /// #5005 §3.7: a Record and translate take that ended with untranslated text and whose delivery
  /// fell back to the clipboard (clipboard fallback, remote clipboard fallback, Screen Sharing
  /// notice, or a confirmed copy by preference). Shown AT completion in place of the delivery
  /// notice `primary`, never through the delayed warning slot: one notice carrying the delivery
  /// fact and the translation sentence, so a dictation started within the slot's 400 ms cannot
  /// cancel either fact. `detail` is the setup reason or the provider's reason the delivery's own
  /// notice carried on main, so the take keeps its recovery advice. The handler writes the words
  /// (`primary`'s sentence, `detail`, then the translation sentence) and shows them as the
  /// overlay, exactly as the Accessibility fallback shows `.accessibilityToastUntranslated`.
  ///
  /// Also the take's one disclosure where there is no delivery notice to replace (an ordinary
  /// paste, a copy route that confirmed nothing): `primary` is nil and the notice takes the
  /// completion overlay's place, so a dictation started right after the paste cannot cancel the
  /// only sign the text was not translated (Codex whole-diff round 7).
  case showUntranslatedDeliveryNotice(primary: OverlayIntent?, detail: String?)
}

struct PipelineStateChangePlan: Equatable, Sendable {
  let effects: [PipelineStateSideEffect]

  /// #3438: this completion schedules a disclosure that outranks a setup reminder (the History
  /// save failed, the tail was interrupted, the beginning was salvaged). Read from the effects
  /// the plan actually holds, so the planner's conditions are never restated.
  var schedulesDataLossDisclosure: Bool {
    effects.contains { effect in
      switch effect {
      case .scheduleHistorySaveFailedWarning, .scheduleSalvagedLeadWarning,
        .scheduleInterruptionWarning:
        return true
      case .scheduleTranslationWarning(let primary?, _):
        // #5005: a data-loss disclosure that also carries the translation fact is still one.
        return PipelineStateChangePlanner.isDataLossWarning(primary)
      default:
        return false
      }
    }
  }

  /// #5005: this completion schedules the translation warning. A take that schedules it either
  /// has a data-loss disclosure or an intentional copy (no card offered), or no confirmed setup
  /// problem (no card to offer), so the handler withholds the card. A setup-blocked take whose
  /// card can show holds the warning instead (`deferTranslationWarning`).
  var schedulesTranslationWarning: Bool {
    effects.contains { effect in
      if case .scheduleTranslationWarning = effect { return true }
      return false
    }
  }

  /// #5005 §3.7: this completion shows the Accessibility toast carrying the translation fact.
  /// That toast is the take's one disclosure (its Grant button is the action the user needs now),
  /// so the handler withholds the setup card for this take and its allowance waits, exactly as
  /// for a data-loss disclosure. No warning is held: the toast already says the translation fact.
  var showsUntranslatedAccessibilityToast: Bool {
    effects.contains(.showOverlay(.accessibilityToastUntranslated))
  }

  /// #5005 §3.7: this completion shows the combined delivery and translation notice at
  /// completion. Like the Accessibility toast it is the take's one disclosure, so the handler
  /// withholds the setup card for this take.
  var showsUntranslatedDeliveryNotice: Bool {
    effects.contains { effect in
      if case .showUntranslatedDeliveryNotice = effect { return true }
      return false
    }
  }
}

/// Pure projection from a state transition's observable inputs to the ordered
/// list of side effects the former root state's `onStateChange` closures must perform.
///
/// **What lives here:**
/// - Three-way overlay priority on `.complete`
///   (clipboardFallback > polish-failed-warning > success).
/// - Warning-task cancellation on any non-complete transition.
/// - Telemetry + history-reload emission for `.complete` / `.error`.
///
/// **What does NOT live here** (stays with the caller / future handler):
/// - Stateful `Task` ownership for the delayed polish-failed warning.
/// - The `.ready`-as-completion-equivalent guard inside the delayed warning
///   closure (that guard fires at 400 ms, not at plan time).
/// - Hotkey register/unregister, `isRecordingLocked = false` reset, the
///   inactive→active tiebreaker, the `onPipelineStateChange?` fan-out.
///   All four are root-state-only concerns that the bible (§7) keeps inline.
///
/// Kept `internal` to `EnviousWisprPipeline`: only the handler in this
/// module calls `plan(...)`; tests reach it through `@testable import`.
@MainActor
enum PipelineStateChangePlanner {
  static func plan(
    to newState: any PipelineStateProtocol,
    pipelineOverlayIntent: OverlayIntent,
    isClipboardFallback: Bool,
    clipboardFallbackReason: ClipboardFallbackReason = .standard,
    isAccessibilityToast: Bool,
    lastPolishNotice: PolishNotice?,
    hasCurrentTranscript: Bool,
    historySaved: Bool,
    historySaveReason: String?,
    salvagedLead: Bool = false,
    interruptionDisclosure: CompletionInterruptionDisclosure? = nil,
    // #2087: non-nil means this transition concludes an Escape Recovery, and it
    // takes over the completion path entirely (Step 2b). Sendable by
    // construction — the pill's paste target travels beside the plan, never in
    // it. Nil is the ordinary-dictation value and leaves the resulting plan
    // byte-identical, so no existing caller changes by a single effect.
    escapeRecoveryOutcome: EscapeRecoveryTerminalOutcome? = nil,
    // #3438: the concluded take's polish was skipped by a CONFIRMED unfinished setup
    // (`PolishTakeOutcome.setupProblem` for that take). Its card replaces the failure pill, so
    // the pill is not scheduled, whether or not the card can show. False keeps today's plan.
    polishSetupBlocked: Bool = false,
    clipboardCopy: Bool? = nil,
    clipboardPolishReason: String? = nil,
    // #5005: the confirmed unfinished setup's short reason for the concluded take, read only
    // when `lastPolishNotice` reports a failed translation. Nil keeps today's plan.
    polishSetupReason: String? = nil
  ) -> PipelineStateChangePlan {
    var effects: [PipelineStateSideEffect] = []
    let interrupted = interruptionDisclosure != nil
    // #5005 §3.7: an Escape Recovery completion owns its moment (its Undo offer pill), so it plans
    // from the notice main would have produced for this take: a notice finalization created only
    // to say the translation failed counts as no notice, and a provider notice loses the flag.
    // Without this, Step 1 below would schedule the generic polish warning from a notice main
    // never had, and that warning could replace the offer 400 ms later.
    let lastPolishNotice =
      escapeRecoveryOutcome == nil
      ? lastPolishNotice : Self.noticeWithoutTranslationFact(lastPolishNotice)

    // #1167: a degraded-save completion (delivery ran, history write threw).
    // Only meaningful on `.complete` with a transcript in hand.
    let historySaveFailed = hasCurrentTranscript && !historySaved

    // Step 1 — overlay resolution + warning scheduling / cancellation.
    // Order mirrors the production closures at the former root-state file: resolve intent, schedule warning iff applicable, then show.
    let resolvedOverlayIntent: OverlayIntent
    switch newState.activity {
    case .complete:
      if isAccessibilityToast {
        resolvedOverlayIntent = .accessibilityToast
      } else if let copied = clipboardCopy {
        if let reason = clipboardPolishReason, !historySaveFailed, !interrupted, !salvagedLead {
          effects.append(.scheduleClipboardPolishWarning(copied: copied, reason: reason))
          resolvedOverlayIntent = .hidden
        } else {
          resolvedOverlayIntent = copied ? .clipboardFallback : pipelineOverlayIntent
        }
      } else if isClipboardFallback {
        switch clipboardFallbackReason {
        case .standard:
          resolvedOverlayIntent = .clipboardFallback
        case .remoteCopied:
          resolvedOverlayIntent = .remoteClipboardFallback
        case .screenSharingClipboardOff:
          resolvedOverlayIntent = .screenSharingClipboardNotice(verifiedOff: true)
        case .screenSharingClipboardUnreadable:
          resolvedOverlayIntent = .screenSharingClipboardNotice(verifiedOff: false)
        case .suppressedByNewerWrite:
          resolvedOverlayIntent = .hidden
        }
      } else if let polishNotice = lastPolishNotice {
        resolvedOverlayIntent = pipelineOverlayIntent
        // #945: skipped notices did not schedule the former hard-failure pill,
        // which incorrectly described intentional skips as failures.
        // #3438 preserves that suppression policy while changing the pill's
        // wording to "Pasted without AI polish." Real failures (and the
        // unchanged Apple Intelligence / legacy strings) still schedule the
        // warning.
        // #3142: decided by the notice's typed tone, never by its text, which
        // is translated and need not start with the translated lead-in.
        // #1167: a history-save failure takes the single post-completion
        // warning slot (its pill is scheduled in Step 2), so suppress the
        // polish-failed pill when both fired this session.
        // #1434: a salvaged-lead completion also takes the single warning
        // slot ahead of the polish pill (data-loss disclosure beats a
        // formatting notice) — scheduled below, outside this branch.
        // #1408: so does a mid-recording disconnect, for the same reason.
        // #3438: a confirmed unfinished setup (a rejected key) is the setup card's to tell,
        // read from the take's typed outcome, never from the notice text.
        if !historySaveFailed, !interrupted, !salvagedLead,
          polishNotice.leadIn != .skipped, !polishSetupBlocked
        {
          effects.append(.schedulePolishFailedWarning)
        }
      } else {
        resolvedOverlayIntent = pipelineOverlayIntent
      }
      // Disclosure priority within the single post-completion warning slot:
      // history-save-failed (scheduled in Step 2) > disconnect > salvaged-lead >
      // polish-failed (suppressed above). Encoded as explicit suppression
      // conditions, NOT as array order — `schedulePostCompletionWarning` is
      // last-writer-wins, so position in this list decides nothing.
      //
      // #1408: a take can lose its opening (lead trimmed) AND its ending (mic
      // died). Suppressing the lead notice under a plain ranking would tell the
      // user only that the text is cut short, hiding the dropped opening — so
      // the both-fired case carries its own copy instead.
      if let disclosure = interruptionDisclosure, !historySaveFailed {
        effects.append(
          .scheduleInterruptionWarning(disclosure: disclosure, alsoTrimmedLead: salvagedLead))
      }
      if salvagedLead, !historySaveFailed, !interrupted {
        effects.append(.scheduleSalvagedLeadWarning)
      }
    default:
      effects.append(.cancelPendingWarning)
      resolvedOverlayIntent = pipelineOverlayIntent
    }
    effects.append(.showOverlay(resolvedOverlayIntent))

    // Step 2 — complete-path: refresh the delivered row's metrics + telemetry.
    // Storage is BEST-EFFORT (#1167): a successful save means the row is already on disk and
    // already shown (the History commit publishes it, #4930 phase 2), and the failure branch
    // below deliberately skips the refresh because there is no row.
    //
    // #2087: an Escape Recovery takes this path over completely (Step 2b). The
    // two are mutually exclusive rather than additive — the row is written to
    // `pending/`, not to History, so emitting the ordinary refresh as well would
    // put one dictation in the list twice under two identities, and
    // `reportDictationCompleted` would count a cancelled take as a delivered one.
    if case .complete = newState.activity, escapeRecoveryOutcome == nil {
      if hasCurrentTranscript {
        // #1167: skip the refresh on a save failure, because there is no row. Skipping it also
        // skips the `onDurableSave` spool cleanup wired inside that handler; the failed save's
        // own cleanup is `handleHistorySaveFailed`, which DESTROYS the spool (#1740), so
        // nothing is retained for a later launch to recover. Instead, schedule the reason
        // pill. Telemetry still fires.
        if historySaved {
          effects.append(.refreshCompletedTranscript)
        } else if let reason = historySaveReason {
          effects.append(.scheduleHistorySaveFailedWarning(reason: reason))
        }
        effects.append(.reportDictationCompleted)
      }
    }

    // Step 2b — Escape Recovery (#2087). Deliberately NOT gated on
    // `newState.activity`: the outcomes conclude on different terminals — a
    // saved recovery on `.complete`, an abandoned one on the `.idle` callback —
    // and the caller has already decided that this transition is the one that
    // ends the recovery. Re-deriving that from the state here would be a second
    // authority disagreeing with the first.
    //
    // Only `.saved` produces a row and an offer. `empty`, `transcriptionFailed`
    // and `saveFailed` have nothing to give back, and `abandoned` is a user who
    // asked for nothing to be given back — all four report and stop.
    if let outcome = escapeRecoveryOutcome {
      if outcome == .saved {
        effects.append(.refreshPendingTranscript)
      }
      // A FAILED WRITE has to say so, and it is the only one of the four that
      // does (cloud review). `empty`, `transcriptionFailed` and `abandoned` all
      // reach a terminal the user can already read: the first two show the
      // ordinary no-text ending, and the third is the thing they just asked for.
      // `saveFailed` is different — the user pressed cancel EXPECTING this take
      // to be kept, the disk refused, and without this the pill simply never
      // appears. Silence there reads as "it worked and I missed the offer",
      // which is the worst available reading because it stops them looking in
      // History, where there is also nothing.
      //
      // Reuses the ordinary path's single post-completion warning slot rather
      // than inventing a second failure surface; a recovery cannot collide with
      // the polish or interruption pills, because Step 2b replaces the ordinary
      // completion effects entirely.
      if outcome == .saveFailed, let reason = historySaveReason {
        effects.append(.scheduleHistorySaveFailedWarning(reason: reason))
      }
      effects.append(.reportEscapeRecoveryCompleted(outcome: outcome))
    }

    // Step 3 — error-path telemetry. #1558: the payload is now a typed
    // `TerminalNoticeReason`; its stable `rawValue` is the PostHog
    // `pipeline.failed.error_code`. String only at the telemetry boundary — no
    // customer copy, no user payload.
    if case .error(let reason) = newState.activity {
      effects.append(.reportPipelineFailed(errorCode: reason.rawValue))
    }
    // #1891/#1923/#1925: `.zeroSignal` and `.noTransport` moved from `.error`
    // to `.advisory` for PRESENTATION only. Their telemetry must not move
    // with them — `zero_signal` and `no_audio_captured` are existing series
    // (`zero_signal`: 340 events / 50 users per 30d, the baseline the whole
    // Phase 2 analysis rests on) that keep emitting under their unchanged
    // codes. Splitting or renaming either would be the #1813 retired-
    // vocabulary trap, self-inflicted. An exhaustive switch (not a second
    // freestanding `if case`) so a FUTURE fourth advisory case is a compile
    // error here, not a silently skipped telemetry record.
    //
    // `.vadGateNoSpeech` emits NOTHING here on purpose: it is already counted
    // by `audio.vad_gate_no_speech` (#1845), and a second record would both
    // double-count that population and inflate total `pipeline.failed` volume
    // with takes that were never a pipeline failure.
    if case .advisory(let reason) = newState.activity {
      switch reason {
      case .zeroSignal:
        effects.append(
          .reportPipelineFailed(errorCode: TerminalNoticeReason.zeroSignal.rawValue))
      case .noTransport:
        effects.append(
          .reportPipelineFailed(errorCode: TerminalNoticeReason.noAudioCaptured.rawValue))
      case .vadGateNoSpeech:
        break
      }
    }

    // Step 4 — #5005 §3.7: a Record and translate take that ended with untranslated text gets
    // exactly one disclosure carrying that fact: an immediate notice where the take fell back to
    // the clipboard, otherwise one warning. Applied after every other step so it folds into
    // whichever disclosure already won, rather than restating their priority rules.
    // An Escape Recovery completion owns its moment (its Undo offer pill), so this step does
    // nothing there, and the notice it planned from above has no translation fact: the plan is
    // exactly main's for that take, so no translation disclosure replaces or cuts short the
    // offer. The pending row still holds the untranslated text.
    if case .complete = newState.activity, escapeRecoveryOutcome == nil,
      lastPolishNotice?.isTranslationFailure == true
    {
      effects = foldTranslationWarning(
        into: effects,
        setupBlocked: polishSetupBlocked,
        setupReason: polishSetupBlocked ? polishSetupReason : nil)
    }

    return PipelineStateChangePlan(effects: effects)
  }

  /// #5005 §3.7: the notice a take would carry without its translation fact, which is the notice
  /// main produces for it. Unflagged notices pass through unchanged. The notice finalization
  /// creates only to report the failed translation (`PolishNotice.untranslatedOnly`) becomes nil;
  /// a provider notice finalization flagged keeps its tone and words without the flag.
  nonisolated static func noticeWithoutTranslationFact(_ notice: PolishNotice?) -> PolishNotice? {
    guard let notice, notice.isTranslationFailure else { return notice }
    if notice == .untranslatedOnly { return nil }
    return PolishNotice(leadIn: notice.leadIn, text: notice.text)
  }

  /// #5005: the higher-priority warnings that keep the slot and gain the translation sentence.
  nonisolated static func isDataLossWarning(_ intent: OverlayIntent) -> Bool {
    guard case .warning(let reason) = intent else { return false }
    switch reason {
    case .historySaveFailed, .salvagedBeginning, .interruptedTail: return true
    default: return false
    }
  }

  /// The delivery notices a completion can show instead of an ordinary paste.
  private static func isDeliveryNotice(_ intent: OverlayIntent) -> Bool {
    switch intent {
    case .clipboardFallback, .remoteClipboardFallback, .screenSharingClipboardNotice,
      .accessibilityToast:
      return true
    default:
      return false
    }
  }

  /// #5005 §3.7: replaces every warning-slot effect with one translation disclosure.
  ///
  /// - A data-loss disclosure (history save failed, interrupted tail, salvaged lead) stays
  ///   primary; the delivery overlay before it is left as today.
  /// - A confirmed copy by preference shows, at completion, the combined copied and translation
  ///   notice (`showUntranslatedDeliveryNotice`) carrying the reason main's copy warning gave,
  ///   with no warning, setup-blocked or not. A copy route that confirmed no write claims
  ///   nothing: there is no delivery notice to replace, so its reason and the translation
  ///   sentence take the warning slot.
  /// - The Accessibility fallback keeps its actionable toast (its Grant button) and the toast
  ///   carries the translation sentence (`.accessibilityToastUntranslated`): no warning, so no
  ///   second pill replaces it.
  /// - A delivery notice (clipboard, remote clipboard or Screen Sharing fallback) is replaced AT
  ///   completion by the combined notice (`showUntranslatedDeliveryNotice`), with the setup
  ///   reason when setup is unfinished, and no warning, so a dictation started within 400 ms
  ///   cannot cancel either fact.
  /// - Otherwise a confirmed unfinished setup (`setupBlocked`) keeps the ordinary setup-blocked
  ///   overlay and holds the would-be warning for the setup card (`deferTranslationWarning`).
  /// - The provider's own sentence is not repeated in the pill: "without AI polish" is false
  ///   for a take that polished in the spoken language. It stays on the notice the take keeps.
  /// - Never called for an Escape Recovery completion (the caller's gate).
  private static func foldTranslationWarning(
    into effects: [PipelineStateSideEffect], setupBlocked: Bool, setupReason: String?
  ) -> [PipelineStateSideEffect] {
    var dataLoss: RecordingWarningReason?
    var copiedByPreference: Bool?
    var copyReason: String?
    var slotIndex: Int?
    var kept: [PipelineStateSideEffect] = []
    for effect in effects {
      let replaced: Bool
      switch effect {
      case .scheduleHistorySaveFailedWarning(let reason):
        dataLoss = .historySaveFailed(reason: reason)
        replaced = true
      case .scheduleInterruptionWarning(let disclosure, let alsoTrimmedLead):
        dataLoss = dataLoss ?? .interruptedTail(disclosure: disclosure, alsoTrimmedLead: alsoTrimmedLead)
        replaced = true
      case .scheduleSalvagedLeadWarning:
        dataLoss = dataLoss ?? .salvagedBeginning
        replaced = true
      case .scheduleClipboardPolishWarning(let copied, let reason):
        copiedByPreference = copied
        // The provider's or setup's reason main's copy warning carried. The notice finalization
        // created only to say the translation failed is not a reason: its sentence is already
        // the disclosure's last sentence.
        copyReason = reason == PolishNotice.translationFailureText ? nil : reason
        replaced = true
      case .schedulePolishFailedWarning:
        replaced = true
      default:
        replaced = false
      }
      if replaced {
        slotIndex = slotIndex ?? kept.count
      } else {
        kept.append(effect)
      }
    }
    let deliveryIndex = kept.firstIndex(where: {
      if case .showOverlay(let intent) = $0 { return isDeliveryNotice(intent) }
      return false
    })
    var deliveryNotice: OverlayIntent?
    if let deliveryIndex, case .showOverlay(let intent) = kept[deliveryIndex] {
      deliveryNotice = intent
    }
    let disclosure: PipelineStateSideEffect
    if let dataLoss {
      disclosure = .scheduleTranslationWarning(
        primary: .warning(reason: dataLoss), setupReason: nil)
    } else if copiedByPreference == true,
      let overlayIndex = kept.firstIndex(where: {
        if case .showOverlay = $0 { return true }
        return false
      })
    {
      // Step 1 hid the overlay for the copy's own polish warning; the combined notice takes its
      // place at completion instead, carrying that warning's reason, and the warning is dropped.
      kept[overlayIndex] = .showUntranslatedDeliveryNotice(
        primary: .clipboardFallback, detail: copyReason ?? setupReason)
      return kept
    } else if copiedByPreference != nil {
      // A copy route that confirmed no write claims no copy; main's warning said its reason. Shown
      // at completion in the overlay's place.
      return replacingCompletionOverlay(
        in: kept, with: .showUntranslatedDeliveryNotice(
          primary: nil, detail: copyReason ?? setupReason))
    } else if let deliveryIndex, deliveryNotice == .accessibilityToast {
      // The toast keeps its Grant button and says the translation fact itself. This wins over a
      // confirmed unfinished setup too: the handler withholds that take's card
      // (`showsUntranslatedAccessibilityToast`), so no second pill replaces the toast.
      kept[deliveryIndex] = .showOverlay(.accessibilityToastUntranslated)
      return kept
    } else if let deliveryIndex, let deliveryNotice {
      // Clipboard, remote clipboard or Screen Sharing fallback: one combined notice at
      // completion, in the delivery notice's place, with the setup reason on a confirmed
      // unfinished setup. The replaced polish warning is dropped. The delivery notice would
      // occupy the overlay and refuse the setup card anyway, so the card is not held for it.
      kept[deliveryIndex] = .showUntranslatedDeliveryNotice(
        primary: deliveryNotice, detail: setupReason)
      return kept
    } else if setupBlocked {
      // The card can carry the fact; the overlay stays the ordinary setup-blocked take's.
      disclosure = .deferTranslationWarning(primary: nil, setupReason: setupReason)
    } else {
      // An ordinary paste (or a write a newer one replaced): the translation sentence alone, at
      // completion in the overlay's place.
      return replacingCompletionOverlay(
        in: kept, with: .showUntranslatedDeliveryNotice(primary: nil, detail: setupReason))
    }
    // Position decides nothing (the slot is last-writer-wins and holds this one warning); it
    // keeps the effect where the replaced one sat, so existing order expectations read the same.
    kept.insert(disclosure, at: slotIndex ?? kept.firstIndex(where: {
      if case .showOverlay = $0 { return true }
      return false
    }) ?? kept.count)
    return kept
  }

  /// `effects` with its completion overlay replaced by `notice`, or `notice` appended where the
  /// plan shows no overlay.
  private static func replacingCompletionOverlay(
    in effects: [PipelineStateSideEffect], with notice: PipelineStateSideEffect
  ) -> [PipelineStateSideEffect] {
    var effects = effects
    if let index = effects.firstIndex(where: {
      if case .showOverlay = $0 { return true }
      return false
    }) {
      effects[index] = notice
    } else {
      effects.append(notice)
    }
    return effects
  }
}
