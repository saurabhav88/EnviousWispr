import EnviousWisprAudio
import EnviousWisprCore
import EnviousWisprLLM
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// Characterization tests pinning the current behavior of the state-change
/// closures at the former root-state file (Parakeet) and `:409-463` (WhisperKit).
///
/// The planner is a pure projection — tests drive each state case with every
/// clipboardFallback / polishError / hasTranscript combination that the
/// production closures exercise, and pin the resulting effect list.
///
/// Before commit 2 (handler extraction) these tests fail on any behavior
/// change. After commit 2 these same tests remain the source of truth for
/// the handler's plan-level contract.
@MainActor
@Suite("PipelineStateChangePlanner — characterization")
struct PipelineStateChangePlannerTests {

  // MARK: - Shared fixtures

  private static let recordingIntent: OverlayIntent = .recording(audioLevel: 0)
  private static let hiddenIntent: OverlayIntent = .hidden

  // MARK: - Three-way .complete overlay priority

  @Test("complete + clipboard_only fallback -> .clipboardFallback wins, no warning scheduled")
  func completeClipboardFallbackWinsOverPolishWarning() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: true,
      isAccessibilityToast: false,
      lastPolishNotice: PolishNotice(leadIn: .failed, text: "polish failed for some reason"),
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.showOverlay(.clipboardFallback)))
    #expect(!plan.effects.contains(.schedulePolishFailedWarning))
    // Clipboard fallback still reports telemetry + reloads history.
    #expect(plan.effects.contains(.refreshCompletedTranscript))
    #expect(plan.effects.contains(.reportDictationCompleted))
    #expect(!plan.effects.contains(.cancelPendingWarning))
  }

  @Test("complete + accessibility toast + clipboard fallback -> accessibilityToast wins")
  func completeAccessibilityToastWinsOverClipboardFallback() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: true,
      isAccessibilityToast: true,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.showOverlay(.accessibilityToast)))
    #expect(!plan.effects.contains(.showOverlay(.clipboardFallback)))
  }

  @Test("complete + clipboard fallback without accessibility toast -> clipboardFallback")
  func completeClipboardFallbackWithoutAccessibilityToast() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: true,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.showOverlay(.clipboardFallback)))
    #expect(!plan.effects.contains(.showOverlay(.accessibilityToast)))
  }

  @Test("complete + accessibility toast without clipboard fallback -> accessibilityToast")
  func completeAccessibilityToastStandalone() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: true,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.showOverlay(.accessibilityToast)))
    #expect(!plan.effects.contains(.showOverlay(.clipboardFallback)))
  }

  @Test("non-complete + accessibility toast input does not emit accessibilityToast")
  func nonCompleteAccessibilityToastInputDoesNotEmitToast() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.recording,
      pipelineOverlayIntent: Self.recordingIntent,
      isClipboardFallback: true,
      isAccessibilityToast: true,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(!plan.effects.contains(.showOverlay(.accessibilityToast)))
    #expect(plan.effects.contains(.showOverlay(Self.recordingIntent)))
  }

  @Test(
    "complete + SKIPPED polish notice -> overlay shows but NO failure warning (#945)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/945",
      "the transient 'Polish failed' overlay must not contradict an 'AI cleanup skipped:' banner"
    )
  )
  func completeSkippedPolishSuppressesWarning() {
    // A real skip reason's composed notice ("AI polish skipped: no OpenAI API
    // key set yet. ...") must NOT schedule the hard-failure overlay.
    let skipNotice = PolishFailureReason.apiKeyMissing.notice(provider: .openAI)
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: skipNotice,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.showOverlay(.hidden)))
    #expect(!plan.effects.contains(.schedulePolishFailedWarning))
    // Still a completed dictation: telemetry + history append are unaffected.
    #expect(plan.effects.contains(.refreshCompletedTranscript))
    #expect(plan.effects.contains(.reportDictationCompleted))
  }

  @Test("complete + real (failed) polish notice -> failure warning still fires (#945)")
  func completeFailedPolishStillSchedulesWarning() {
    // A real hard-failure reason's composed notice ("AI polish failed: your
    // OpenAI account is out of credits. ...") must still schedule the overlay —
    // the skip detector must not over-match the "AI polish failed:" lead-in.
    let failNotice = PolishFailureReason.outOfCredits.notice(provider: .openAI)
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: failNotice,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.schedulePolishFailedWarning))
  }

  /// #3142: the notice's text is translated, and a translated sentence need not start with the
  /// translated lead-in. The warning follows the typed tone alone: a skip whose text does not
  /// start with the English lead-in stays quiet, and a failure whose text happens to start with
  /// the English skip lead-in still warns.
  @Test(
    "complete + polish notice -> the warning follows the typed tone, never the text (#3142)",
    arguments: [
      (
        PolishNotice(leadIn: .skipped, text: "KI-Bereinigung übersprungen: kein API-Schlüssel."),
        false
      ),
      (PolishNotice(leadIn: .failed, text: "AI cleanup skipped: this text says skip."), true),
    ])
  func completePolishWarningFollowsTypedTone(notice: PolishNotice, warns: Bool) {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: notice,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(plan.effects.contains(.schedulePolishFailedWarning) == warns)
  }

  @Test("complete without current transcript -> neither append nor telemetry fires (Phase C)")
  func completeWithoutTranscriptSkipsBothAppendAndTelemetry() {
    // Phase C (#428) contract change: when `.complete` arrives with no
    // currentTranscript, the planner emits neither `.refreshCompletedTranscript`
    // nor `.reportDictationCompleted`. This is an accepted transient
    // stale-cache condition — finalizer already persisted, so the row is on
    // disk; the in-memory cache is stale until next `load()`. Previously
    // (Phase A) an unconditional disk reload fired even without a transcript.
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(!plan.effects.contains(.refreshCompletedTranscript))
    #expect(!plan.effects.contains(.reportDictationCompleted))
  }

  // MARK: - Warning cancellation on non-complete transitions

  @Test("non-complete transitions cancel pending warning")
  func nonCompleteTransitionsCancelWarning() {
    let nonCompleteStates: [PipelineState] = [
      .idle, .loadingModel, .recording, .transcribing, .polishing, .error(.modelWedged),
    ]
    for state in nonCompleteStates {
      let plan = PipelineStateChangePlanner.plan(
        to: state,
        pipelineOverlayIntent: Self.recordingIntent,
        isClipboardFallback: false,
        isAccessibilityToast: false,
        lastPolishNotice: nil,
        hasCurrentTranscript: false,
        historySaved: true,
        historySaveReason: nil
      )
      #expect(
        plan.effects.first == .cancelPendingWarning,
        "Expected cancelPendingWarning first for state \(state); got \(plan.effects)"
      )
      #expect(
        !plan.effects.contains(.schedulePolishFailedWarning),
        "Non-complete state \(state) must not schedule warning; got \(plan.effects)"
      )
    }
  }

  // PR-5 Rung 5 (#827) deleted: the bespoke WhisperKit `.ready` case is gone.
  // The kernel driver's state mapping projects WhisperKit's pre-Rung-5 `.ready`
  // onto `PipelineState.idle`; the equivalent assertion is now the .idle row
  // in `parakeetActivityMapping`.

  // MARK: - Overlay intent pass-through (no label flattening)

  @Test("pipeline overlay intent passes through verbatim for non-complete states")
  func pipelineOverlayIntentPassesThroughVerbatim() {
    // #1564 (E2): the intent now carries a typed `ProcessingPhase`. This is a
    // pass-through identity test — the state need not correspond to the intent;
    // all three phases are exercised to prove the planner forwards distinct
    // phases distinctly (no flattening).
    let pairs: [(PipelineState, OverlayIntent)] = [
      (.loadingModel, .processing(phase: .transcribingMaxDurationReached)),
      (.transcribing, .processing(phase: .transcribing)),
      (.polishing, .processing(phase: .polishing)),
      (.recording, .recording(audioLevel: 0)),
      (.error(.modelWedged), .error(reason: .modelWedged)),
    ]
    for (state, intent) in pairs {
      let plan = PipelineStateChangePlanner.plan(
        to: state,
        pipelineOverlayIntent: intent,
        isClipboardFallback: false,
        isAccessibilityToast: false,
        lastPolishNotice: nil,
        hasCurrentTranscript: false,
        historySaved: true,
        historySaveReason: nil
      )
      #expect(
        plan.effects.contains(.showOverlay(intent)),
        "Expected overlay intent \(intent) preserved for \(state); got \(plan.effects)"
      )
    }
  }

  // PR-5 Rung 5 (#827) deleted: WhisperKit's `.startingUp` + `.loadingModel`
  // bespoke states are gone. The kernel driver's overlay intent now emits
  // "Preparing dictation..." for both `.preparing` and `.warmingUp` (Gate 2:
  // founder accepted the collapsed copy, matching Parakeet's PR-4b.4 shape).

  // MARK: - Error path telemetry

  @Test("error state emits reportPipelineFailed with error code")
  func errorStateEmitsReportPipelineFailed() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.error(.deviceRemoved),
      pipelineOverlayIntent: .error(reason: .deviceRemoved),
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects.contains(
        .reportPipelineFailed(errorCode: TerminalNoticeReason.deviceRemoved.rawValue)))
    #expect(plan.effects.contains(.cancelPendingWarning))
    #expect(plan.effects.contains(.showOverlay(.error(reason: .deviceRemoved))))
    // error must not trigger .complete-path effects.
    #expect(!plan.effects.contains(.refreshCompletedTranscript))
    #expect(!plan.effects.contains(.reportDictationCompleted))
  }

  // PR-5 Rung 5 (#827) deleted: WhisperKit-specific error-state assertion is
  // redundant now that both backends share `PipelineState.error(_)` (covered
  // by `errorStateEmitsReportPipelineFailed` above).

  // MARK: - Advisory telemetry identity (#1923/#1925)
  //
  // The advisory bucket presents one shared sentence for three producers, but
  // each keeps its OWN `pipeline.failed.error_code` so the three underlying
  // series never merge. This is the regression guard for a defect caught
  // before it shipped: an earlier draft would have routed `.noTransport`
  // through the `.zeroSignal` code, silently corrupting the `zero_signal`
  // baseline the whole Phase 2 analysis rests on.

  @Test("advisory zeroSignal still reports the unchanged zero_signal code")
  func advisoryZeroSignalReportsUnchangedCode() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.advisory(.zeroSignal),
      pipelineOverlayIntent: .advisory(reason: .zeroSignal),
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects.contains(
        .reportPipelineFailed(errorCode: TerminalNoticeReason.zeroSignal.rawValue)))
  }

  @Test("advisory noTransport reports the pre-existing no_audio_captured code, not zero_signal")
  func advisoryNoTransportReportsNoAudioCapturedCode() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.advisory(.noTransport),
      pipelineOverlayIntent: .advisory(reason: .noTransport),
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects.contains(
        .reportPipelineFailed(errorCode: TerminalNoticeReason.noAudioCaptured.rawValue)))
    // TWO-WAY CONTROL: the defect this test guards against would have this
    // pass too, since both codes would be emitted under a merged series.
    #expect(
      !plan.effects.contains(
        .reportPipelineFailed(errorCode: TerminalNoticeReason.zeroSignal.rawValue)))
  }

  @Test("advisory vadGateNoSpeech still emits nothing here, unchanged")
  func advisoryVadGateStillEmitsNothing() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.advisory(.vadGateNoSpeech),
      pipelineOverlayIntent: .advisory(reason: .vadGateNoSpeech),
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    for effect in plan.effects {
      if case .reportPipelineFailed = effect {
        Issue.record("vadGateNoSpeech must not emit reportPipelineFailed (already counted by audio.vad_gate_no_speech)")
      }
    }
  }

  // MARK: - Effect ordering guarantees

  @Test("complete success plan produces canonical effect order")
  func completeSuccessEffectOrder() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    // Order matches the production closure: show overlay, reload history,
    // report telemetry. No warning-cancel, no warning-schedule.
    #expect(
      plan.effects == [
        .showOverlay(.hidden),
        .refreshCompletedTranscript,
        .reportDictationCompleted,
      ])
  }

  @Test("complete + polish failed plan produces canonical effect order")
  func completePolishFailedEffectOrder() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: PolishNotice(leadIn: .failed, text: "fail"),
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects == [
        .schedulePolishFailedWarning,
        .showOverlay(.hidden),
        .refreshCompletedTranscript,
        .reportDictationCompleted,
      ])
  }

  @Test("complete + clipboard fallback plan produces canonical effect order")
  func completeClipboardFallbackEffectOrder() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      isClipboardFallback: true,
      isAccessibilityToast: false,
      lastPolishNotice: PolishNotice(leadIn: .failed, text: "fail"),
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects == [
        .showOverlay(.clipboardFallback),
        .refreshCompletedTranscript,
        .reportDictationCompleted,
      ])
  }

  @Test("non-complete plan produces cancel-before-show ordering")
  func nonCompleteCancelBeforeShowOrder() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.recording,
      pipelineOverlayIntent: .recording(audioLevel: 0),
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects == [
        .cancelPendingWarning,
        .showOverlay(.recording(audioLevel: 0)),
      ])
  }

  @Test("error plan produces cancel, show, report order")
  func errorEffectOrder() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.error(.modelWedged),
      pipelineOverlayIntent: .error(reason: .modelWedged),
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil
    )
    #expect(
      plan.effects == [
        .cancelPendingWarning,
        .showOverlay(.error(reason: .modelWedged)),
        .reportPipelineFailed(errorCode: TerminalNoticeReason.modelWedged.rawValue),
      ])
  }

  // MARK: - #1167 history-save best-effort

  @Test("complete + history save failed -> pill scheduled, append skipped, telemetry still fires")
  func completeHistorySaveFailedSchedulesPillSkipsAppend() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: false,
      historySaveReason: "disk is full"
    )
    #expect(plan.effects.contains(.scheduleHistorySaveFailedWarning(reason: "disk is full")))
    // Append skipped (so onDurableSave is skipped -> spool retained); the row
    // was never persisted, so an in-memory append would show a phantom entry.
    #expect(!plan.effects.contains(.refreshCompletedTranscript))
    // Telemetry still fires so the degraded-save dimension is recorded.
    #expect(plan.effects.contains(.reportDictationCompleted))
  }

  @Test("complete + history save failed + polish failed -> history pill wins the single slot")
  func completeHistorySaveFailedSuppressesPolishWarning() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: PolishNotice(leadIn: .failed, text: "openai 429 rate-limited"),
      hasCurrentTranscript: true,
      historySaved: false,
      historySaveReason: "permission denied"
    )
    #expect(plan.effects.contains(.scheduleHistorySaveFailedWarning(reason: "permission denied")))
    #expect(!plan.effects.contains(.schedulePolishFailedWarning))
  }

  // MARK: - #1434 salvaged-lead disclosure

  @Test("complete + salvaged lead -> salvage pill scheduled in the single warning slot")
  func salvagedLeadSchedulesPill() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      salvagedLead: true
    )
    #expect(plan.effects.contains(.scheduleSalvagedLeadWarning))
    #expect(plan.effects.contains(.refreshCompletedTranscript))
  }

  @Test("complete + salvaged lead + polish failed -> salvage pill wins, polish pill suppressed")
  func salvagedLeadBeatsPolishPill() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: PolishNotice(leadIn: .failed, text: "Polish failed"),
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      salvagedLead: true
    )
    #expect(plan.effects.contains(.scheduleSalvagedLeadWarning))
    #expect(!plan.effects.contains(.schedulePolishFailedWarning))
  }

  @Test("complete + salvaged lead + history save failed -> history pill wins the single slot")
  func historyPillBeatsSalvagePill() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: false,
      historySaveReason: "disk is full",
      salvagedLead: true
    )
    #expect(plan.effects.contains(.scheduleHistorySaveFailedWarning(reason: "disk is full")))
    #expect(!plan.effects.contains(.scheduleSalvagedLeadWarning))
  }

  @Test("non-complete transition with salvaged lead does not schedule the pill")
  func salvagePillOnlyOnComplete() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.recording,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil,
      salvagedLead: true
    )
    #expect(!plan.effects.contains(.scheduleSalvagedLeadWarning))
  }

  // MARK: - #1408 interruption disclosure + the four-way notice ranking

  /// The single post-completion warning slot is last-writer-wins, so the ranking
  /// is not array order — it is a set of suppression conditions in this pure
  /// projection. Parametric over disclosure (nil / .deviceRemoved /
  /// .otherInterruption) × history-save × lead-trim × polish — the full A1
  /// validation matrix from plan §21.3.
  ///
  /// At most one notice per completion: exactly one whenever any claimant
  /// applies, none when no claimant applies. No combination may lose a signal.
  /// The both-ends-lost case (interruption AND lead-trim) is the one that would:
  /// under a plain ranking the user would hear only that the text was cut short,
  /// never that the opening was dropped. It gets its own copy instead.
  @Test(
    "notice ranking: at most one pill per completion, across the full claimant matrix",
    arguments: [false, true],
    [nil, CompletionInterruptionDisclosure.deviceRemoved, .otherInterruption])
  func noticeRankingIsAtMostOnePill(
    historySaveFailed: Bool, disclosure: CompletionInterruptionDisclosure?
  ) {
    for salvagedLead in [false, true] {
      for polishFailed in [false, true] {
        let plan = PipelineStateChangePlanner.plan(
          to: PipelineState.complete,
          pipelineOverlayIntent: Self.hiddenIntent,
          isClipboardFallback: false,
          isAccessibilityToast: false,
          lastPolishNotice: polishFailed
            ? PolishNotice(leadIn: .failed, text: "polish failed for some reason") : nil,
          hasCurrentTranscript: true,
          historySaved: !historySaveFailed,
          historySaveReason: historySaveFailed ? "disk full" : nil,
          salvagedLead: salvagedLead,
          interruptionDisclosure: disclosure
        )
        let pills = plan.effects.filter { effect in
          switch effect {
          case .scheduleHistorySaveFailedWarning, .scheduleInterruptionWarning,
            .scheduleSalvagedLeadWarning, .schedulePolishFailedWarning,
            .scheduleClipboardPolishWarning:
            true
          default:
            false
          }
        }
        let label =
          "historySaveFailed=\(historySaveFailed) disclosure=\(String(describing: disclosure)) "
          + "salvagedLead=\(salvagedLead) polishFailed=\(polishFailed)"

        // Exactly one pill when any claimant applies, zero when none does.
        let anyClaimant = historySaveFailed || disclosure != nil || salvagedLead || polishFailed
        #expect(pills.count == (anyClaimant ? 1 : 0), "\(label) -> \(pills)")

        // Rank 1: the history-save pill always wins the slot.
        if historySaveFailed {
          #expect(pills == [.scheduleHistorySaveFailedWarning(reason: "disk full")], "\(label)")
        } else if let disclosure {
          // Rank 2: the interruption pill, carrying BOTH the disclosure (which
          // sentence family) and whether the opening was ALSO lost. This is the
          // signal that must never be dropped — for `.otherInterruption` too
          // (grounded review A1: a non-disconnect salvage must not paste
          // truncated text silently).
          #expect(
            pills == [
              .scheduleInterruptionWarning(disclosure: disclosure, alsoTrimmedLead: salvagedLead)
            ], "\(label)")
        } else if salvagedLead {
          #expect(pills == [.scheduleSalvagedLeadWarning], "\(label)")
        } else if polishFailed {
          #expect(pills == [.schedulePolishFailedWarning], "\(label)")
        }
      }
    }
  }

  @Test(
    "the both-ends-lost completion gets its own copy, for BOTH sentence families",
    arguments: [CompletionInterruptionDisclosure.deviceRemoved, .otherInterruption])
  func bothEndsLostEmitsCombinedNotice(disclosure: CompletionInterruptionDisclosure) {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      salvagedLead: true,
      interruptionDisclosure: disclosure
    )
    #expect(
      plan.effects.contains(
        .scheduleInterruptionWarning(disclosure: disclosure, alsoTrimmedLead: true)))
    #expect(
      !plan.effects.contains(
        .scheduleInterruptionWarning(disclosure: disclosure, alsoTrimmedLead: false)))
    #expect(!plan.effects.contains(.scheduleSalvagedLeadWarning))
  }

  @Test("a history-save failure still outranks the interruption pill")
  func historySaveFailureOutranksInterruption() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: true,
      historySaved: false,
      historySaveReason: "disk full",
      salvagedLead: false,
      interruptionDisclosure: .deviceRemoved
    )
    #expect(plan.effects.contains(.scheduleHistorySaveFailedWarning(reason: "disk full")))
    #expect(
      !plan.effects.contains(
        .scheduleInterruptionWarning(disclosure: .deviceRemoved, alsoTrimmedLead: false)))
  }

  @Test("a non-complete transition with an interruption schedules no pill")
  func interruptionPillOnlyOnComplete() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.recording,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: false,
      isAccessibilityToast: false,
      lastPolishNotice: nil,
      hasCurrentTranscript: false,
      historySaved: true,
      historySaveReason: nil,
      salvagedLead: false,
      interruptionDisclosure: .deviceRemoved
    )
    let hasInterruptionPill = plan.effects.contains { effect in
      if case .scheduleInterruptionWarning = effect { return true }
      return false
    }
    #expect(!hasInterruptionPill)
  }

  // MARK: - #1408 A1: the disclosure derivation from the stamped cause

  /// The one mapping the coordinator call sites rely on: nil cause → nil
  /// disclosure; the verified removal → `.deviceRemoved`; every other cause →
  /// `.otherInterruption`. Exhaustive over the cause enum so a new case must
  /// pick a side here at compile time.
  @Test("CompletionInterruptionDisclosure derives from the cause by isDeviceLoss")
  func disclosureDerivation() {
    #expect(CompletionInterruptionDisclosure(cause: nil) == nil)
    for cause in EngineInterruptionCause.allCases {
      let disclosure = CompletionInterruptionDisclosure(cause: cause)
      if cause.isDeviceLoss {
        #expect(disclosure == .deviceRemoved, "\(cause)")
      } else {
        #expect(disclosure == .otherInterruption, "\(cause)")
      }
    }
  }

  // MARK: - Activity projection integrity

  @Test("Parakeet state activity mapping is stable")
  func parakeetActivityMapping() {
    #expect(PipelineState.idle.activity == .idle)
    #expect(PipelineState.loadingModel.activity == .preparing)
    #expect(PipelineState.recording.activity == .recording)
    #expect(PipelineState.transcribing.activity == .processing)
    #expect(PipelineState.polishing.activity == .processing)
    #expect(PipelineState.complete.activity == .complete)
    #expect(PipelineState.error(.modelWedged).activity == .error(.modelWedged))
  }

  @Test(
    "#3438 a confirmed unfinished setup replaces the failure pill; an ordinary failure keeps it")
  func confirmedSetupProblemReplacesThePill() {
    func plan(blocked: Bool, notice: PolishNotice?, historySaved: Bool = true)
      -> PipelineStateChangePlan
    {
      PipelineStateChangePlanner.plan(
        to: PipelineState.complete, pipelineOverlayIntent: Self.hiddenIntent,
        isClipboardFallback: false, isAccessibilityToast: false, lastPolishNotice: notice,
        hasCurrentTranscript: true, historySaved: historySaved,
        historySaveReason: historySaved ? nil : "disk full",
        polishSetupBlocked: blocked)
    }
    let rejected = PolishNotice(
      leadIn: .failed, text: "AI polish failed: OpenAI rejected your API key.")
    // Confirmed: the card tells it; no pill.
    #expect(
      plan(blocked: true, notice: rejected).effects.contains(.schedulePolishFailedWarning) == false)
    // Not confirmed (Gemini text-only, a rate limit, a server error): today's pill.
    #expect(plan(blocked: false, notice: rejected).effects.contains(.schedulePolishFailedWarning))
    // Everything else about the completion is unchanged.
    let blocked = plan(blocked: true, notice: rejected).effects
    #expect(blocked.contains(.showOverlay(.hidden)))
    #expect(blocked.contains(.refreshCompletedTranscript))
    #expect(blocked.contains(.reportDictationCompleted))
    // The setup card stands aside only for a data-loss disclosure the plan really schedules.
    #expect(plan(blocked: true, notice: rejected).schedulesDataLossDisclosure == false)
    #expect(plan(blocked: true, notice: rejected, historySaved: false).schedulesDataLossDisclosure)
    // A higher-priority disclosure is untouched: a failed History save still warns.
    #expect(
      plan(blocked: true, notice: rejected, historySaved: false).effects.contains {
        if case .scheduleHistorySaveFailedWarning = $0 { return true }
        return false
      })
  }

  // MARK: - #5005 §3.7 one translation warning per completion

  private static let translationNotice = PolishNotice(
    leadIn: .failed, text: "Couldn’t translate. Your original-language text was kept.",
    isTranslationFailure: true)

  /// Every warning-slot effect a plan holds, the translation warning included.
  private static func slotEffects(_ plan: PipelineStateChangePlan) -> [PipelineStateSideEffect] {
    plan.effects.filter { effect in
      switch effect {
      case .scheduleHistorySaveFailedWarning, .scheduleInterruptionWarning,
        .scheduleSalvagedLeadWarning, .schedulePolishFailedWarning,
        .scheduleClipboardPolishWarning, .scheduleTranslationWarning:
        true
      default:
        false
      }
    }
  }

  enum TranslationDelivery: String, CaseIterable, CustomTestStringConvertible {
    case pasted, clipboardFallback, remoteCopied, screenSharingOff, screenSharingUnreadable
    case suppressedByNewerWrite, accessibility, copiedByPreference, copyNotConfirmed
    var testDescription: String { rawValue }
    /// One case per delivery route, plus the skipped tone on the ordinary paste route, the only
    /// route where the provider notice's tone changes the initial plan (Codex whole-diff round 7).
    static let representativeTones: [(TranslationDelivery, PolishFailureReason.LeadIn)] =
      allCases.map { ($0, .failed) } + [(.pasted, .skipped)]
  }

  @Test(
    "A failed translation gets one disclosure that keeps the real delivery result",
    arguments: TranslationDelivery.representativeTones)
  func translationWarningKeepsDeliveryResult(
    delivery: TranslationDelivery, tone: PolishFailureReason.LeadIn
  ) {
    let notice = PolishNotice(leadIn: tone, text: "Provider detail.", isTranslationFailure: true)
    let reason: ClipboardFallbackReason =
      switch delivery {
      case .remoteCopied: .remoteCopied
      case .screenSharingOff: .screenSharingClipboardOff
      case .screenSharingUnreadable: .screenSharingClipboardUnreadable
      case .suppressedByNewerWrite: .suppressedByNewerWrite
      default: .standard
      }
    let clipboardCopy: Bool? =
      switch delivery {
      case .copiedByPreference: true
      case .copyNotConfirmed: false
      default: nil
      }
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: ![.pasted, .copyNotConfirmed].contains(delivery),
      clipboardFallbackReason: reason,
      isAccessibilityToast: delivery == .accessibility,
      lastPolishNotice: notice,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      clipboardCopy: clipboardCopy,
      clipboardPolishReason: clipboardCopy == nil ? nil : notice.text)

    let overlays = plan.effects.compactMap { effect -> OverlayIntent? in
      if case .showOverlay(let intent) = effect { return intent }
      return nil
    }
    #expect(plan.schedulesDataLossDisclosure == false)
    guard delivery != .accessibility else {
      // The Accessibility fallback keeps its actionable toast, which says the translation fact:
      // no warning, so no second pill replaces the toast and its Grant button.
      #expect(Self.slotEffects(plan).isEmpty)
      #expect(overlays == [.accessibilityToastUntranslated])
      #expect(plan.schedulesTranslationWarning == false)
      return
    }
    let deliveryNotice: OverlayIntent? =
      switch delivery {
      case .pasted, .suppressedByNewerWrite, .copyNotConfirmed, .accessibility: nil
      case .clipboardFallback, .copiedByPreference: .clipboardFallback
      case .remoteCopied: .remoteClipboardFallback
      case .screenSharingOff: .screenSharingClipboardNotice(verifiedOff: true)
      case .screenSharingUnreadable: .screenSharingClipboardNotice(verifiedOff: false)
      }
    guard let deliveryNotice else {
      // No delivery notice to keep (an ordinary paste, a write a newer one replaced, or a copy
      // route that confirmed nothing): the translation sentence shows at completion in the
      // overlay's place and claims no copy, so a dictation started within 400 ms cannot cancel
      // it (Codex whole-diff round 7). A copy route that confirmed nothing keeps the reason
      // main's copy warning said.
      #expect(Self.slotEffects(plan).isEmpty)
      #expect(overlays.isEmpty, "the notice replaces the completion overlay")
      #expect(
        plan.effects.filter {
          if case .showUntranslatedDeliveryNotice = $0 { return true }
          return false
        } == [
          .showUntranslatedDeliveryNotice(
            primary: nil, detail: delivery == .copyNotConfirmed ? "Provider detail." : nil)
        ])
      #expect(plan.schedulesTranslationWarning == false)
      #expect(plan.showsUntranslatedDeliveryNotice)
      return
    }
    // #5005 (Codex whole-diff round 2, P2-2): the clipboard result and the translation fact are
    // ONE notice shown at completion, in the delivery notice's place. Nothing waits in the
    // delayed slot, so a dictation started within 400 ms cannot cancel either fact.
    #expect(Self.slotEffects(plan).isEmpty)
    #expect(overlays.isEmpty, "the combined notice replaces the plain delivery notice")
    #expect(
      plan.effects.filter {
        if case .showUntranslatedDeliveryNotice = $0 { return true }
        return false
      } == [
        .showUntranslatedDeliveryNotice(
          primary: deliveryNotice,
          // Codex whole-diff round 3, P3: a copy keeps the provider's reason main's copy
          // warning gave; a fallback's own notice had none.
          detail: delivery == .copiedByPreference ? "Provider detail." : nil)
      ])
    #expect(plan.showsUntranslatedDeliveryNotice)
    #expect(plan.schedulesTranslationWarning == false)
  }

  @Test(
    "An ordinary take's clipboard notices stay immediate and unchanged",
    arguments: TranslationDelivery.representativeTones)
  func ordinaryTakeDeliveryNoticesUnchanged(
    delivery: TranslationDelivery, tone: PolishFailureReason.LeadIn
  ) {
    let reason: ClipboardFallbackReason =
      switch delivery {
      case .remoteCopied: .remoteCopied
      case .screenSharingOff: .screenSharingClipboardOff
      case .screenSharingUnreadable: .screenSharingClipboardUnreadable
      case .suppressedByNewerWrite: .suppressedByNewerWrite
      default: .standard
      }
    let clipboardCopy: Bool? =
      switch delivery {
      case .copiedByPreference: true
      case .copyNotConfirmed: false
      default: nil
      }
    for notice in [nil, PolishNotice(leadIn: tone, text: "Provider detail.")] {
      let plan = PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: Self.hiddenIntent,
        isClipboardFallback: ![.pasted, .copyNotConfirmed].contains(delivery),
        clipboardFallbackReason: reason,
        isAccessibilityToast: delivery == .accessibility,
        lastPolishNotice: notice,
        hasCurrentTranscript: true,
        historySaved: true,
        historySaveReason: nil,
        clipboardCopy: clipboardCopy,
        clipboardPolishReason: clipboardCopy == nil ? nil : notice?.text)
      let overlays = plan.effects.compactMap { effect -> OverlayIntent? in
        if case .showOverlay(let intent) = effect { return intent }
        return nil
      }
      // Main's table, written out literally: the delivery notice shows at completion; a polish
      // failure adds main's own warning; a copy by preference with a reason keeps main's copy
      // warning in place of the overlay.
      let copyWarns = clipboardCopy != nil && notice != nil
      let expectedOverlay: OverlayIntent =
        switch delivery {
        case .pasted, .suppressedByNewerWrite, .copyNotConfirmed: .hidden
        case .clipboardFallback: .clipboardFallback
        case .copiedByPreference: copyWarns ? .hidden : .clipboardFallback
        case .remoteCopied: .remoteClipboardFallback
        case .screenSharingOff: .screenSharingClipboardNotice(verifiedOff: true)
        case .screenSharingUnreadable: .screenSharingClipboardNotice(verifiedOff: false)
        case .accessibility: .accessibilityToast
        }
      #expect(overlays == [expectedOverlay])
      let expectedSlot: [PipelineStateSideEffect] =
        if copyWarns {
          [.scheduleClipboardPolishWarning(copied: clipboardCopy!, reason: "Provider detail.")]
        } else if notice != nil, tone == .failed,
          [.pasted, .copyNotConfirmed].contains(delivery)
        {
          [.schedulePolishFailedWarning]
        } else {
          []
        }
      #expect(Self.slotEffects(plan) == expectedSlot)
      #expect(plan.showsUntranslatedDeliveryNotice == false)
      #expect(plan.showsUntranslatedAccessibilityToast == false)
      #expect(plan.schedulesTranslationWarning == false)
    }
  }

  enum TranslationOutranked: String, CaseIterable, CustomTestStringConvertible {
    case historySaveFailed, interrupted, salvagedLead, interruptedAndSalvaged
    var testDescription: String { rawValue }
  }

  @Test(
    "A higher-priority disclosure stays primary and carries the translation fact",
    arguments: TranslationOutranked.allCases, [false, true])
  func higherPriorityDisclosureCarriesTranslation(winner: TranslationOutranked, clipboard: Bool) {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: clipboard,
      isAccessibilityToast: false,
      lastPolishNotice: Self.translationNotice,
      hasCurrentTranscript: true,
      historySaved: winner != .historySaveFailed,
      historySaveReason: winner == .historySaveFailed ? "disk full" : nil,
      salvagedLead: [.salvagedLead, .interruptedAndSalvaged].contains(winner),
      interruptionDisclosure: [.interrupted, .interruptedAndSalvaged].contains(winner)
        ? .deviceRemoved : nil,
      polishSetupBlocked: true,
      polishSetupReason: "OpenAI needs an API key")

    let primary: RecordingWarningReason =
      switch winner {
      case .historySaveFailed: .historySaveFailed(reason: "disk full")
      case .interrupted: .interruptedTail(disclosure: .deviceRemoved, alsoTrimmedLead: false)
      case .salvagedLead: .salvagedBeginning
      case .interruptedAndSalvaged:
        .interruptedTail(disclosure: .deviceRemoved, alsoTrimmedLead: true)
      }
    // One warning; the data-loss sentence leads; the setup reason waits with the card.
    #expect(
      Self.slotEffects(plan) == [
        .scheduleTranslationWarning(primary: .warning(reason: primary), setupReason: nil)
      ])
    // The delivery overlay before it is today's.
    #expect(plan.effects.contains(.showOverlay(clipboard ? .clipboardFallback : .hidden)))
    #expect(plan.schedulesDataLossDisclosure, "the setup card still stands aside")
  }

  @Test(
    "A setup-blocked translate take holds its warning for the setup card and keeps today's overlay")
  func setupBlockedTranslationDefersToTheCard() {
    let copied = false
    func plan(_ notice: PolishNotice) -> PipelineStateChangePlan {
      PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: Self.hiddenIntent,
        isClipboardFallback: copied,
        isAccessibilityToast: false,
        lastPolishNotice: notice,
        hasCurrentTranscript: true,
        historySaved: true,
        historySaveReason: nil,
        polishSetupBlocked: true,
        polishSetupReason: "OpenAI needs an API key")
    }
    let translate = plan(
      PolishNotice(leadIn: .skipped, text: "OpenAI needs an API key.", isTranslationFailure: true))
    let ordinary = plan(PolishNotice(leadIn: .skipped, text: "OpenAI needs an API key."))

    // Nothing writes the warning slot now: the card can carry the translation sentence.
    #expect(Self.slotEffects(translate).isEmpty)
    #expect(translate.schedulesTranslationWarning == false, "the card may be offered")
    // The held warning keeps the words the folded warning had: delivery lead and setup reason.
    #expect(
      translate.effects.contains(
        .deferTranslationWarning(primary: nil, setupReason: "OpenAI needs an API key")))
    // Otherwise the plan is exactly the ordinary setup-blocked take's.
    #expect(
      translate.effects.filter {
        if case .deferTranslationWarning = $0 { return false }
        return true
      } == ordinary.effects)
  }

  @Test("A setup-blocked translate take on the Accessibility fallback keeps the toast, not a hold")
  func setupBlockedAccessibilityKeepsTheToast() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: true,
      isAccessibilityToast: true,
      lastPolishNotice: PolishNotice(
        leadIn: .skipped, text: "OpenAI needs an API key.", isTranslationFailure: true),
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      polishSetupBlocked: true,
      polishSetupReason: "OpenAI needs an API key")
    #expect(Self.slotEffects(plan).isEmpty)
    #expect(plan.effects.contains(.showOverlay(.accessibilityToastUntranslated)))
    #expect(
      plan.effects.contains {
        if case .deferTranslationWarning = $0 { return true }
        return false
      } == false)
    // The toast is this take's one disclosure: the setup card is withheld for it.
    #expect(plan.showsUntranslatedAccessibilityToast)
  }

  @Test(
    "A setup-blocked translate take that fell back to the clipboard says both facts at completion")
  func setupBlockedClipboardFallbackSaysBothNow() {
    // Codex whole-diff round 3, P2: the clipboard notice would occupy the overlay and refuse the
    // card, leaving the translation fact on a timer the next take cancels.
    for notice in [
      PolishNotice(leadIn: .skipped, text: "OpenAI needs an API key.", isTranslationFailure: true),
      PolishNotice.untranslatedOnly,
    ] {
      let plan = PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: Self.hiddenIntent,
        isClipboardFallback: true,
        isAccessibilityToast: false,
        lastPolishNotice: notice,
        hasCurrentTranscript: true,
        historySaved: true,
        historySaveReason: nil,
        polishSetupBlocked: true,
        polishSetupReason: "OpenAI needs an API key")
      #expect(Self.slotEffects(plan).isEmpty)
      #expect(
        plan.effects.contains(
          .showUntranslatedDeliveryNotice(
            primary: .clipboardFallback, detail: "OpenAI needs an API key")))
      #expect(
        plan.effects.contains {
          if case .deferTranslationWarning = $0 { return true }
          if case .showOverlay(.clipboardFallback) = $0 { return true }
          return false
        } == false)
      #expect(plan.showsUntranslatedDeliveryNotice)
    }
  }

  @Test("A copy by preference on a setup-blocked translate take says both facts at completion")
  func setupBlockedIntentionalCopySaysBothNow() {
    let plan = PipelineStateChangePlanner.plan(
      to: PipelineState.complete,
      pipelineOverlayIntent: Self.hiddenIntent,
      isClipboardFallback: true,
      isAccessibilityToast: false,
      lastPolishNotice: Self.translationNotice,
      hasCurrentTranscript: true,
      historySaved: true,
      historySaveReason: nil,
      polishSetupBlocked: true,
      clipboardCopy: true,
      clipboardPolishReason: "OpenAI needs an API key",
      polishSetupReason: "OpenAI needs an API key")
    #expect(Self.slotEffects(plan).isEmpty)
    #expect(
      plan.effects.contains(
        .showUntranslatedDeliveryNotice(
          primary: .clipboardFallback, detail: "OpenAI needs an API key")))
    #expect(plan.showsUntranslatedDeliveryNotice)
    #expect(plan.schedulesTranslationWarning == false)
  }

  @Test("Ordinary takes keep exactly today's warnings", arguments: [false, true])
  func ordinaryTakesKeepTodaysWarnings(blocked: Bool) {
    for tone in [PolishFailureReason.LeadIn.failed, .skipped] {
      let plan = PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: Self.hiddenIntent,
        isClipboardFallback: false,
        isAccessibilityToast: false,
        lastPolishNotice: PolishNotice(leadIn: tone, text: "Provider detail."),
        hasCurrentTranscript: true,
        historySaved: true,
        historySaveReason: nil,
        polishSetupBlocked: blocked,
        polishSetupReason: "OpenAI needs an API key")
      let warns = tone == .failed && !blocked
      #expect(Self.slotEffects(plan) == (warns ? [.schedulePolishFailedWarning] : []))
      #expect(plan.schedulesTranslationWarning == false)
    }
  }

  @Test(
    "An Escape Recovery completion plans exactly as without the translation fact",
    arguments: [PolishFailureReason.LeadIn.failed, .skipped])
  func escapeRecoveryKeepsItsOffer(tone: PolishFailureReason.LeadIn) {
    func plan(_ notice: PolishNotice) -> PipelineStateChangePlan {
      PipelineStateChangePlanner.plan(
        to: PipelineState.complete,
        pipelineOverlayIntent: Self.hiddenIntent,
        isClipboardFallback: false,
        isAccessibilityToast: false,
        lastPolishNotice: notice,
        hasCurrentTranscript: true,
        historySaved: true,
        historySaveReason: nil,
        escapeRecoveryOutcome: .saved)
    }
    let translate = plan(
      PolishNotice(leadIn: tone, text: "Provider detail.", isTranslationFailure: true))
    let ordinary = plan(PolishNotice(leadIn: tone, text: "Provider detail."))

    #expect(translate.effects.contains(.refreshPendingTranscript))
    // No translation warning is added or swapped in: the offer keeps what main's plan gives it.
    #expect(translate == ordinary)
    #expect(translate.schedulesTranslationWarning == false)
    // Literal control: main's plan for a failed polish on a saved recovery holds its polish pill.
    #expect(
      Self.slotEffects(translate) == (tone == .failed ? [.schedulePolishFailedWarning] : []))
  }

  // PR-5 Rung 5 (#827) deleted: WhisperKit's bespoke state-activity mapping
  // is gone. Both backends now share `PipelineState`, covered by
  // `parakeetActivityMapping` above.
}
