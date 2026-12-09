import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// What a concluded Escape Recovery turns into, from the planner's decision to
/// the handler's calls (#2087, chunk 6).
///
/// The rule under test is an EXCLUSION, and exclusions are the kind that ship
/// broken: a saved recovery must take over the completion path, not run beside
/// it. Running beside it would put one dictation in History twice under two
/// identities and count a cancelled take as a delivered one — both visible to
/// the user, neither a crash.
@MainActor
/// Class: `.productOutcome` — one dictation appears twice in History under two identities.
@Suite("Escape Recovery plan routing (#2087)", .tags(.productOutcome))
struct EscapeRecoveryPlanRoutingTests {

  // MARK: Planner

  @Test("a saved recovery replaces the ordinary completion effects rather than joining them")
  func savedRecoveryReplacesOrdinaryCompletion() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      escapeRecoveryOutcome: .saved)

    #expect(plan.effects.contains(.refreshPendingTranscript))
    #expect(plan.effects.contains(.reportEscapeRecoveryCompleted(outcome: .saved)))
    #expect(
      !plan.effects.contains(.refreshCompletedTranscript),
      "the row lives in pending/, and a second append would show it twice")
    #expect(
      !plan.effects.contains(.reportDictationCompleted),
      "a cancelled take is not a delivered dictation")
  }

  /// The control for the exclusion above. Identical inputs minus the outcome
  /// must still produce today's completion effects — otherwise the test above
  /// would pass against a planner that had simply stopped emitting them.
  @Test("without a recovery outcome the completion path is untouched")
  func ordinaryCompletionIsUnchanged() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil)

    #expect(plan.effects.contains(.refreshCompletedTranscript))
    #expect(plan.effects.contains(.reportDictationCompleted))
    #expect(!plan.effects.contains(.refreshPendingTranscript))
  }

  /// Enumerated over the closed set rather than spot-checked, so a SIXTH
  /// outcome added later cannot quietly default into offering a pill.
  @Test("no outcome but saved appends a row or offers a pill")
  func onlySavedAppendsOrOffers() {
    for outcome in EscapeRecoveryTerminalOutcome.allCases where outcome != .saved {
      let plan = PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: .hidden,
        isClipboardFallback: false,
        isAccessibilityToast: false,
        lastPolishNotice: nil,
        hasCurrentTranscript: true,
        historySaved: true,
        historySaveReason: nil,
        escapeRecoveryOutcome: outcome)

      #expect(plan.effects.contains(.reportEscapeRecoveryCompleted(outcome: outcome)))
      #expect(
        !plan.effects.contains(.refreshPendingTranscript),
        "\(outcome.rawValue) wrote no row")
      #expect(!plan.effects.contains(.refreshCompletedTranscript))
      #expect(!plan.effects.contains(.reportDictationCompleted))
    }
  }

  /// A write that FAILED is the one silent outcome, so it is the one that speaks.
  ///
  /// The user pressed cancel EXPECTING this take to be kept and the disk refused.
  /// Without this the pill simply never appears and nothing else does either:
  /// silence reads as "it worked and I missed the offer", which is the worst
  /// available reading because it stops them looking in History, where there is
  /// also nothing. The other three outcomes each reach a terminal the user can
  /// already read — `empty` and `transcriptionFailed` show the ordinary no-text
  /// ending, and `abandoned` is the thing they just asked for.
  @Test("a failed pending write raises the save-failure warning")
  func saveFailedWarnsTheUser() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: false,
      historySaveReason: "disk full",
      escapeRecoveryOutcome: .saveFailed)

    #expect(plan.effects.contains(.scheduleHistorySaveFailedWarning(reason: "disk full")))
  }

  @Test("the other outcomes raise no save-failure warning")
  func onlySaveFailedWarns() {
    for outcome in EscapeRecoveryTerminalOutcome.allCases where outcome != .saveFailed {
      let plan = PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: .hidden,
        isClipboardFallback: false,
        isAccessibilityToast: false,
        lastPolishNotice: nil,
        hasCurrentTranscript: true,
        historySaved: false,
        historySaveReason: "disk full",
        escapeRecoveryOutcome: outcome)

      #expect(
        !plan.effects.contains(.scheduleHistorySaveFailedWarning(reason: "disk full")),
        "\(outcome.rawValue) did not fail to write, so it must not claim it did")
    }
  }

  /// Abandonment concludes on the `.idle` callback, not on `.complete`. The
  /// outcome must still be reported there — a user who deliberately discarded
  /// their text is the single most important thing this feature can learn, and
  /// gating the report on `.complete` would lose exactly that population.
  @Test("an abandoned recovery reports on a terminal that is not complete")
  func abandonedReportsOffTheCompletePath() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.idle,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: false,
      historySaveReason: nil,
      escapeRecoveryOutcome: .abandoned)

    #expect(plan.effects.contains(.reportEscapeRecoveryCompleted(outcome: .abandoned)))
  }

  /// #5005 (Codex whole-diff P2-3): a Record and translate take concluded by Escape Recovery
  /// whose translation failed (the model echoed the source, say) must plan exactly as the same
  /// take without the translation fact, so no translation warning replaces or cuts short the
  /// Undo offer. Enumerated over every warning-slot input the planner reads, because the
  /// regression was a warning the plan already held being rewritten, not a new one appearing.
  @Test("a failed translation never changes an Escape Recovery plan")
  func failedTranslationLeavesRecoveryPlanUnchanged() {
    enum Delivery: CaseIterable {
      case pasted, accessibility, copiedByPreference, copyNotConfirmed
      case standard, remoteCopied, screenSharingOff, screenSharingUnreadable, suppressed
    }
    let outcomes: [EscapeRecoveryTerminalOutcome] = [
      .saved, .empty, .transcriptionFailed, .saveFailed, .abandoned,
    ]
    #expect(outcomes.count == EscapeRecoveryTerminalOutcome.allCases.count)
    let tones: [PolishFailureReason.LeadIn] = [.failed, .skipped]
    let interruptions: [CompletionInterruptionDisclosure?] = [
      nil, .deviceRemoved, .otherInterruption,
    ]
    var compared = 0
    var heldAWarning = 0
    for outcome in outcomes {
      for tone in tones {
        for delivery in Delivery.allCases {
          for historySaved in [true, false] {
            for salvagedLead in [false, true] {
              for interruption in interruptions {
                for blocked in [false, true] {
                  func plan(_ notice: PolishNotice) -> PipelineStateChangePlan {
                    let fallbackReason: ClipboardFallbackReason? =
                      switch delivery {
                      case .standard: .standard
                      case .remoteCopied: .remoteCopied
                      case .screenSharingOff: .screenSharingClipboardOff
                      case .screenSharingUnreadable: .screenSharingClipboardUnreadable
                      case .suppressed: .suppressedByNewerWrite
                      default: nil
                      }
                    let copy: Bool? =
                      switch delivery {
                      case .copiedByPreference: true
                      case .copyNotConfirmed: false
                      default: nil
                      }
                    return PipelineStateChangePlanner.plan(
                      to: PipelineState.complete,
                      pipelineOverlayIntent: .hidden,
                      isClipboardFallback: fallbackReason != nil,
                      clipboardFallbackReason: fallbackReason ?? .standard,
                      isAccessibilityToast: delivery == .accessibility,
                      lastPolishNotice: notice,
                      hasCurrentTranscript: true,
                      historySaved: historySaved,
                      historySaveReason: historySaved ? nil : "disk full",
                      salvagedLead: salvagedLead,
                      interruptionDisclosure: interruption,
                      escapeRecoveryOutcome: outcome,
                      polishSetupBlocked: blocked,
                      clipboardCopy: copy,
                      clipboardPolishReason: copy == nil ? nil : "OpenAI timed out",
                      polishSetupReason: blocked ? "OpenAI needs an API key" : nil)
                  }
                  let translate = plan(
                    PolishNotice(
                      leadIn: tone, text: "Couldn’t translate.", isTranslationFailure: true))
                  let ordinary = plan(PolishNotice(leadIn: tone, text: "Couldn’t translate."))
                  #expect(
                    translate == ordinary,
                    "\(outcome.rawValue) \(tone) \(delivery) saved:\(historySaved) lead:\(salvagedLead) interrupted:\(String(describing: interruption)) blocked:\(blocked)"
                  )
                  #expect(!translate.schedulesTranslationWarning)
                  #expect(!translate.showsUntranslatedAccessibilityToast)
                  #expect(!translate.effects.contains {
                    if case .deferTranslationWarning = $0 { return true }
                    return false
                  })
                  if ordinary.effects.contains(where: {
                    switch $0 {
                    case .schedulePolishFailedWarning, .scheduleClipboardPolishWarning,
                      .scheduleHistorySaveFailedWarning, .scheduleInterruptionWarning,
                      .scheduleSalvagedLeadWarning:
                      true
                    default: false
                    }
                  }) {
                    heldAWarning += 1
                  }
                  compared += 1
                }
              }
            }
          }
        }
      }
    }
    // 5 outcomes x 2 tones x 9 deliveries x 2 saves x 2 leads x 3 interruptions x 2 = 2160.
    #expect(compared == 2160)
    // Control: the enumeration reaches plans that already hold a warning-slot effect, the case
    // the finding was about, so equality is not passing on warning-free plans only.
    #expect(heldAWarning > 0)
  }

  /// #5005 (Codex whole-diff round 2, P2-1): finalization now CREATES a notice for a translate
  /// take whose output was whitespace or an echo of the source, where main left the notice nil.
  /// An Escape Recovery completion must plan from main's notice, so the created notice gives the
  /// same plan as no notice at all, over every input the planner reads. Before the fix, Step 1
  /// scheduled the generic polish warning from it, which could replace the Undo offer.
  @Test("a notice created only for a failed translation plans like no notice on Escape Recovery")
  func createdTranslationNoticeEqualsNoNoticeOnRecovery() {
    enum Delivery: CaseIterable {
      case pasted, accessibility, copiedByPreference, copyNotConfirmed
      case standard, remoteCopied, screenSharingOff, screenSharingUnreadable, suppressed
    }
    let outcomes: [EscapeRecoveryTerminalOutcome] = [
      .saved, .empty, .transcriptionFailed, .saveFailed, .abandoned,
    ]
    #expect(outcomes.count == EscapeRecoveryTerminalOutcome.allCases.count)
    let interruptions: [CompletionInterruptionDisclosure?] = [
      nil, .deviceRemoved, .otherInterruption,
    ]
    var compared = 0
    for outcome in outcomes {
      for delivery in Delivery.allCases {
        for historySaved in [true, false] {
          for salvagedLead in [false, true] {
            for interruption in interruptions {
              for blocked in [false, true] {
                func plan(_ notice: PolishNotice?, recovery: Bool = true)
                  -> PipelineStateChangePlan
                {
                  let fallbackReason: ClipboardFallbackReason? =
                    switch delivery {
                    case .standard: .standard
                    case .remoteCopied: .remoteCopied
                    case .screenSharingOff: .screenSharingClipboardOff
                    case .screenSharingUnreadable: .screenSharingClipboardUnreadable
                    case .suppressed: .suppressedByNewerWrite
                    default: nil
                    }
                  let copy: Bool? =
                    switch delivery {
                    case .copiedByPreference: true
                    case .copyNotConfirmed: false
                    default: nil
                    }
                  return PipelineStateChangePlanner.plan(
                    to: PipelineState.complete,
                    pipelineOverlayIntent: .hidden,
                    isClipboardFallback: fallbackReason != nil,
                    clipboardFallbackReason: fallbackReason ?? .standard,
                    isAccessibilityToast: delivery == .accessibility,
                    lastPolishNotice: notice,
                    hasCurrentTranscript: true,
                    historySaved: historySaved,
                    historySaveReason: historySaved ? nil : "disk full",
                    salvagedLead: salvagedLead,
                    interruptionDisclosure: interruption,
                    escapeRecoveryOutcome: recovery ? outcome : nil,
                    polishSetupBlocked: blocked,
                    clipboardCopy: copy,
                    clipboardPolishReason: copy == nil ? nil : "OpenAI timed out",
                    polishSetupReason: blocked ? "OpenAI needs an API key" : nil)
                }
                // Whitespace output and an echoed source both end in exactly this notice
                // (pinned in `KernelFinalizationWiringTests.untranslatedTranslateTakeWarns`).
                let created = plan(.untranslatedOnly)
                let none = plan(nil)
                #expect(
                  created == none,
                  "\(outcome.rawValue) \(delivery) saved:\(historySaved) lead:\(salvagedLead) interrupted:\(String(describing: interruption)) blocked:\(blocked)"
                )
                #expect(!created.effects.contains(.schedulePolishFailedWarning))
                compared += 1
              }
            }
          }
        }
      }
    }
    // 5 outcomes x 9 deliveries x 2 saves x 2 leads x 3 interruptions x 2 = 1080.
    #expect(compared == 1080)
    // Control: the same created notice DOES change an ordinary (non-recovery) completion, so the
    // equality above is the recovery rule at work, not an input the planner ignores.
    let ordinaryCreated = PipelineStateChangePlanner.plan(
      to: PipelineState.complete, pipelineOverlayIntent: .hidden, isClipboardFallback: false,
      isAccessibilityToast: false, lastPolishNotice: .untranslatedOnly,
      hasCurrentTranscript: true, historySaved: true, historySaveReason: nil)
    let ordinaryNone = PipelineStateChangePlanner.plan(
      to: PipelineState.complete, pipelineOverlayIntent: .hidden, isClipboardFallback: false,
      isAccessibilityToast: false, lastPolishNotice: nil,
      hasCurrentTranscript: true, historySaved: true, historySaveReason: nil)
    #expect(ordinaryCreated != ordinaryNone)
  }

  /// The literal shapes the recovery rule maps notices to, from independent expectations.
  @Test("Escape Recovery plans from the notice without its translation fact")
  func noticeWithoutTranslationFactLiterals() {
    #expect(PipelineStateChangePlanner.noticeWithoutTranslationFact(nil) == nil)
    #expect(PipelineStateChangePlanner.noticeWithoutTranslationFact(.untranslatedOnly) == nil)
    let provider = PolishNotice(leadIn: .failed, text: "OpenAI timed out.")
    #expect(PipelineStateChangePlanner.noticeWithoutTranslationFact(provider) == provider)
    #expect(
      PipelineStateChangePlanner.noticeWithoutTranslationFact(
        PolishNotice(leadIn: .skipped, text: "OpenAI needs an API key.", isTranslationFailure: true))
        == PolishNotice(leadIn: .skipped, text: "OpenAI needs an API key."))
    // The created notice is the translation sentence with the failed tone, nothing else.
    #expect(
      PolishNotice.untranslatedOnly
        == PolishNotice(
          leadIn: .failed, text: "Couldn’t translate. Your original-language text was kept.",
          isTranslationFailure: true))
  }

  // MARK: Handler

  @Test("a saved recovery whose translate take echoed schedules no warning over the Undo offer")
  func handlerSchedulesNoWarningForCreatedTranslationNotice() {
    let recorder = Recorder()
    var warnings: [RecordingWarningReason] = []
    var overlays: [OverlayIntent] = []
    let handler = PipelineStateChangeHandler(
      showOverlay: { overlays.append($0) },
      cancelPendingWarning: {},
      schedulePolishFailedWarning: { warnings.append($0) },
      refreshCompletedTranscript: { t, _ in recorder.completedAppends.append(t) },
      reportDictationCompleted: { _ in },
      reportPipelineFailed: { _ in },
      scheduleHistorySaveFailedWarning: { _ in },
      refreshPendingTranscript: { t, _, onLive in recorder.pendingAppends.append(t); onLive?() },
      presentEscapeRecoveryPill: { recorder.pillPayloads.append($0) },
      reportEscapeRecoveryCompleted: { outcome, _ in recorder.outcomes.append(outcome) })
    let transcript = Transcript(text: "held, not pasted")
    let payload = CancelUndoPayload(
      transcriptID: transcript.id, targetApp: nil, targetElement: nil, targetWindow: nil,
      takeFacts: .testNone)

    let terms = handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: .untranslatedOnly,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      escapeRecoveryCompletion: .saved(payload),
      translationLeadSentence: { _ in "Lead." })

    #expect(warnings.isEmpty, "nothing may replace the Undo offer")
    #expect(overlays == [.hidden])
    #expect(recorder.pillPayloads.map(\.transcriptID) == [transcript.id])
    #expect(terms.withholdsSetupCard == false)
    #expect(terms.translationNotice == nil)
  }

  @Test("the handler routes a saved completion to the pending append, the pill and the report")
  func handlerRoutesSavedCompletion() {
    let recorder = Recorder()
    let handler = makeHandler(recorder)
    let transcript = Transcript(text: "held, not pasted")
    let payload = CancelUndoPayload(
      transcriptID: transcript.id, targetApp: nil, targetElement: nil, targetWindow: nil, takeFacts: .testNone)

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      escapeRecoveryCompletion: .saved(payload))

    #expect(recorder.pendingAppends.map(\.id) == [transcript.id])
    #expect(recorder.pillPayloads.map(\.transcriptID) == [transcript.id])
    #expect(recorder.outcomes == [.saved])
    #expect(recorder.completedAppends.isEmpty, "the ordinary append must not also fire")
  }

  @Test("the handler offers no pill for an outcome that saved nothing")
  func handlerOffersNoPillWithoutASavedRow() {
    let recorder = Recorder()
    let handler = makeHandler(recorder)

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: Transcript(text: "never written"),
      historySaved: false,
      historySaveReason: nil,
      escapeRecoveryCompletion: .nothingToRestore(.saveFailed))

    #expect(recorder.pillPayloads.isEmpty)
    #expect(recorder.pendingAppends.isEmpty)
    #expect(recorder.outcomes == [.saveFailed])
  }

  /// The handler's control: with no completion in hand it must behave exactly as
  /// it does today, including for callers that never pass the parameter at all.
  @Test("the handler is untouched when no recovery concluded")
  func handlerUnchangedWithoutACompletion() {
    let recorder = Recorder()
    let handler = makeHandler(recorder)
    let transcript = Transcript(text: "an ordinary dictation")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil)

    #expect(recorder.completedAppends.map(\.id) == [transcript.id])
    #expect(recorder.pendingAppends.isEmpty)
    #expect(recorder.pillPayloads.isEmpty)
    #expect(recorder.outcomes.isEmpty)
  }

  // MARK: Helpers

  private final class Recorder {
    var completedAppends: [Transcript] = []
    var pendingAppends: [Transcript] = []
    var pillPayloads: [CancelUndoPayload] = []
    var outcomes: [EscapeRecoveryTerminalOutcome] = []
  }

  private func makeHandler(_ r: Recorder) -> PipelineStateChangeHandler {
    PipelineStateChangeHandler(
      showOverlay: { _ in },
      cancelPendingWarning: {},
      schedulePolishFailedWarning: { _ in },
      refreshCompletedTranscript: { t, _ in r.completedAppends.append(t) },
      reportDictationCompleted: { _ in },
      reportPipelineFailed: { _ in },
      scheduleHistorySaveFailedWarning: { _ in },
      refreshPendingTranscript: { t, _, onLive in r.pendingAppends.append(t); onLive?() },
      presentEscapeRecoveryPill: { r.pillPayloads.append($0) },
      reportEscapeRecoveryCompleted: { outcome, _ in r.outcomes.append(outcome) })
  }
}
