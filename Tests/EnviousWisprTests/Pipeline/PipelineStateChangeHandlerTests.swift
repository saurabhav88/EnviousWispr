import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprPipeline

/// Unit tests for `PipelineStateChangeHandler` — the stateful wrapper that
/// drives plan execution through injected dependencies.
///
/// These tests complement `PipelineStateChangePlannerTests` (which pin the
/// pure decision logic). These verify that each `PipelineStateSideEffect`
/// maps to the correct injected callback and that transcript-conditional
/// effects honour their guards.
@MainActor
@Suite("PipelineStateChangeHandler — execution contract")
struct PipelineStateChangeHandlerTests {

  // MARK: - Test doubles

  /// Spy that captures every `showOverlay` callback invocation. Replaces
  /// the protocol-existential overlay of earlier designs — static dispatch,
  /// no @MainActor class boundary to cross.
  final class OverlaySpy {
    struct Call: Equatable {
      let intent: OverlayIntent
    }
    var calls: [Call] = []

    func record(_ intent: OverlayIntent) {
      calls.append(Call(intent: intent))
    }
  }

  /// Callback bundle — counts invocations and captures payloads so tests can
  /// assert against effect routing.
  final class CallbackRecorder {
    var cancelWarningCount = 0
    var scheduleWarningCount = 0
    var polishWarningReason: RecordingWarningReason?
    var appendedCalls: [Transcript] = []
    var completedCalls: [Transcript] = []
    var failedCalls: [String] = []
    /// #1167: reasons passed to the history-save-failed pill.
    var historySaveWarnings: [String] = []
    /// #1408 A1: (disclosure, alsoTrimmedLead) pairs forwarded to the
    /// interruption pill callback.
    var interruptionWarnings: [(CompletionInterruptionDisclosure, Bool)] = []
  }

  private static func makeHandler(
    overlay: OverlaySpy,
    callbacks: CallbackRecorder
  ) -> PipelineStateChangeHandler {
    PipelineStateChangeHandler(
      showOverlay: { intent in overlay.record(intent) },
      cancelPendingWarning: { callbacks.cancelWarningCount += 1 },
      schedulePolishFailedWarning: { reason in
        callbacks.scheduleWarningCount += 1
        callbacks.polishWarningReason = reason
      },
      refreshCompletedTranscript: { t, _ in callbacks.appendedCalls.append(t) },
      reportDictationCompleted: { callbacks.completedCalls.append($0) },
      reportPipelineFailed: { callbacks.failedCalls.append($0) },
      scheduleHistorySaveFailedWarning: { callbacks.historySaveWarnings.append($0) },
      scheduleInterruptionWarning: { disclosure, alsoTrimmedLead in
        callbacks.interruptionWarnings.append((disclosure, alsoTrimmedLead))
      }
    )
  }

  /// `makeHandler` plus the remote desktop discovery seam (#5073).
  private static func makeDiscoveryHandler(
    overlay: OverlaySpy, callbacks: CallbackRecorder,
    presentRemoteDesktopDiscovery: @escaping @MainActor (String) -> Bool
  ) -> PipelineStateChangeHandler {
    PipelineStateChangeHandler(
      showOverlay: { intent in overlay.record(intent) },
      cancelPendingWarning: { callbacks.cancelWarningCount += 1 },
      schedulePolishFailedWarning: { reason in
        callbacks.scheduleWarningCount += 1
        callbacks.polishWarningReason = reason
      },
      refreshCompletedTranscript: { t, _ in callbacks.appendedCalls.append(t) },
      reportDictationCompleted: { callbacks.completedCalls.append($0) },
      reportPipelineFailed: { callbacks.failedCalls.append($0) },
      scheduleHistorySaveFailedWarning: { callbacks.historySaveWarnings.append($0) },
      presentRemoteDesktopDiscovery: presentRemoteDesktopDiscovery)
  }

  private static func makeTranscript(pasteTier: String? = nil) -> Transcript {
    Transcript(
      text: "hello world",
      processingTime: 0.05,
      backendType: .parakeet,
      metrics: pasteTier.map {
        ExecutionMetrics(
          asrLatencySeconds: 0.1, llmLatencySeconds: 0.2,
          pasteTier: $0, pasteLatencyMs: 12, targetApp: "test.app",
          e2eSeconds: 0.8)
      }
    )
  }

  // MARK: - Happy paths

  @Test("complete + success transcript: show overlay, reload, report completed")
  func completeSuccessRoutesEffects() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "direct")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(spy.calls == [OverlaySpy.Call(intent: .hidden)])
    #expect(calls.appendedCalls.count == 1)
    #expect(calls.completedCalls.count == 1)
    #expect(calls.completedCalls.first?.id == transcript.id)
    #expect(calls.failedCalls.isEmpty)
    #expect(calls.cancelWarningCount == 0)
    #expect(calls.scheduleWarningCount == 0)
  }

  @Test("A completed paste schedules the appropriate polish warning", arguments: [false, true])
  func completePolishFailedRoutesWarningSchedule(translation: Bool) {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "direct")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .failed, text: "provider timeout", isTranslationFailure: translation),
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil
    )

    if translation {
      // #5005 (Codex whole-diff round 7): a failed translation's warning shows at completion in
      // the overlay's place, so a dictation started right after the paste cannot cancel it.
      #expect(calls.scheduleWarningCount == 0)
      #expect(
        spy.calls == [
          OverlaySpy.Call(
            intent: .warning(
              reason: .translationFailed(
                message: "Couldn’t translate. Your original-language text was kept.")))
        ])
    } else {
      #expect(calls.scheduleWarningCount == 1)
      #expect(calls.polishWarningReason == .polishFailed)
      #expect(spy.calls == [OverlaySpy.Call(intent: .hidden)])
    }
    #expect(calls.cancelWarningCount == 0)
    #expect(calls.appendedCalls.count == 1)
    #expect(calls.completedCalls.count == 1)
  }

  @Test("complete + clipboard fallback wins over polish warning")
  func completeClipboardFallbackRoutesEffects() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "clipboard_only")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(leadIn: .failed, text: "still set but fallback wins"),
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(spy.calls == [OverlaySpy.Call(intent: .clipboardFallback)])
    #expect(calls.scheduleWarningCount == 0)
    #expect(calls.appendedCalls.count == 1)
    #expect(calls.completedCalls.count == 1)
  }

  @Test("a confirmed copy by preference shows Copied without a paste result")
  func confirmedIntentionalCopyShowsCopied() {
    let overlay = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: calls)
    var transcript = Self.makeTranscript()
    transcript.metrics = ExecutionMetrics(deliveryOutcome: "automatic_paste_disabled")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil)

    #expect(overlay.calls == [OverlaySpy.Call(intent: .clipboardFallback)])
    #expect(calls.appendedCalls.count == 1)
    #expect(calls.completedCalls.count == 1)
  }

  @Test("clipboard-only completion with a polish failure shows one accurate warning",
        arguments: [false, true])
  func intentionalCopyWithPolishFailureWarnsOnce(isTranslationFailure: Bool) {
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)
    let reason = "The model did not answer."
    var transcript = Self.makeTranscript()
    transcript.metrics = ExecutionMetrics(deliveryOutcome: "automatic_paste_disabled")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .failed, text: reason, isTranslationFailure: isTranslationFailure),
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      clipboardCopy: true,
      clipboardPolishReason: reason,
      translationLeadSentence: Self.leadSentence)

    // #5005: a failed translation keeps the real delivery result (copied) and says it was not
    // translated, without claiming the polish failed (it may have polished in the spoken
    // language), and keeps the provider's reason. That one notice shows at completion, never through the delayed slot, so a
    // dictation started within 400 ms cannot cancel the copied fact.
    if isTranslationFailure {
      #expect(
        overlay.calls == [
          OverlaySpy.Call(
            intent: .warning(
              reason: .translationFailed(
                message:
                  "Copied. The model did not answer. Couldn’t translate. Your original-language text was kept."
              )))
        ])
      #expect(callbacks.scheduleWarningCount == 0)
    } else {
      #expect(overlay.calls == [OverlaySpy.Call(intent: .hidden)])
      #expect(callbacks.scheduleWarningCount == 1)
      #expect(callbacks.polishWarningReason == .clipboardPolishFailed(copied: true, reason: reason))
    }
    #expect(callbacks.completedCalls.count == 1)
  }

  /// #5005: stands in for AppKit's narrator, one distinct sentence per disclosure, so each test
  /// can read which disclosure led the translation warning.
  private static func leadSentence(_ intent: OverlayIntent) -> String? {
    switch intent {
    case .clipboardFallback: "Copied"
    case .remoteClipboardFallback: "Copied. Paste it yourself."
    case .warning(.historySaveFailed(let reason)): reason
    case .warning(.salvagedBeginning): "Beginning was skipped"
    case .warning(.interruptedTail): "Recording interrupted. Text may be cut short."
    default: nil
    }
  }

  private static let translationSentence = "Couldn’t translate. Your original-language text was kept."

  @Test("#5005: each completion branch shows ONE disclosure carrying the translation sentence",
        arguments: [
          ("direct", false, false, false, nil, "Couldn’t translate. Your original-language text was kept."),
          ("clipboard_only", false, false, false, nil, "Copied. Couldn’t translate. Your original-language text was kept."),
          ("direct", true, false, false, nil,
           "Couldn’t save to history. Couldn’t translate. Your original-language text was kept."),
          ("clipboard_only", false, true, false, nil,
           "Beginning was skipped. Couldn’t translate. Your original-language text was kept."),
          ("direct", false, false, true, nil,
           "Recording interrupted. Text may be cut short. Couldn’t translate. Your original-language text was kept."),
          ("direct", true, false, false, "OpenAI needs an API key",
           "Couldn’t save to history. Couldn’t translate. Your original-language text was kept."),
        ] as [(String, Bool, Bool, Bool, String?, String)])
  func translationWarningPerBranch(
    pasteTier: String, historyFailed: Bool, salvaged: Bool, interrupted: Bool,
    setupReason: String?, expected: String
  ) {
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)

    let cardTerms = handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      // A skipped-tone provider notice: the translation fact must survive it.
      lastPolishNotice: PolishNotice(
        leadIn: setupReason == nil ? .failed : .skipped, text: "Provider detail.",
        isTranslationFailure: true),
      currentTranscript: Self.makeTranscript(pasteTier: pasteTier),
      historySaved: !historyFailed,
      historySaveReason: historyFailed ? "Couldn’t save to history" : nil,
      salvagedLead: salvaged,
      interruptionDisclosure: interrupted ? .otherInterruption : nil,
      polishSetupBlocked: setupReason != nil,
      polishSetupReason: setupReason,
      translationLeadSentence: Self.leadSentence)

    #expect(callbacks.historySaveWarnings.isEmpty)
    #expect(callbacks.interruptionWarnings.isEmpty)
    let dataLoss = historyFailed || salvaged || interrupted
    if !dataLoss {
      // A paste or a clipboard fallback says its delivery fact (if any) and the translation fact
      // as ONE notice at completion; nothing waits in the delayed slot (Codex whole-diff rounds
      // 2 and 7).
      #expect(callbacks.scheduleWarningCount == 0)
      #expect(
        overlay.calls == [
          OverlaySpy.Call(intent: .warning(reason: .translationFailed(message: expected)))
        ])
    } else {
      // A data-loss disclosure keeps main's delayed slot and carries the translation sentence;
      // today's delivery overlay stays before it.
      #expect(callbacks.scheduleWarningCount == 1)
      #expect(callbacks.polishWarningReason == .translationFailed(message: expected))
      let expectedOverlay: OverlayIntent =
        dataLoss && pasteTier == "clipboard_only" ? .clipboardFallback : .hidden
      #expect(overlay.calls == [OverlaySpy.Call(intent: expectedOverlay)])
    }
    #expect(
      cardTerms.withholdsSetupCard, "the setup card never shows beside the translation warning")
    #expect(cardTerms.translationNotice == nil)
  }

  @Test("#5005: a setup-blocked translate take hands the card its sentence and one held warning")
  func setupBlockedTranslationHandsTheCardItsSentence() throws {
    let pasteTier = "direct"
    let fallback = "OpenAI needs an API key. Couldn’t translate. Your original-language text was kept."

    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)

    let cardTerms = handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .skipped, text: "Provider detail.", isTranslationFailure: true),
      currentTranscript: Self.makeTranscript(pasteTier: pasteTier),
      historySaved: true,
      historySaveReason: nil,
      polishSetupBlocked: true,
      polishSetupReason: "OpenAI needs an API key",
      translationLeadSentence: Self.leadSentence)

    // The card may be offered and is the disclosure: nothing is scheduled yet, and the overlay is
    // the ordinary setup-blocked take's.
    #expect(cardTerms.withholdsSetupCard == false)
    #expect(callbacks.scheduleWarningCount == 0)
    #expect(overlay.calls == [OverlaySpy.Call(intent: .hidden)])
    let notice = try #require(cardTerms.translationNotice)
    #expect(notice.sentence == Self.translationSentence)
    // A card that declines in the completion's own turn shows the held warning at once, once,
    // with the words the folded warning would have had (Codex whole-diff round 8).
    notice.showFallbackWarning()
    notice.showFallbackWarning()
    #expect(callbacks.scheduleWarningCount == 0)
    #expect(
      overlay.calls == [
        OverlaySpy.Call(intent: .hidden),
        OverlaySpy.Call(intent: .warning(reason: .translationFailed(message: fallback))),
      ])

    // A card that declines after the completion's turn writes the delayed slot instead, which
    // never replaces a newer take's overlay.
    let later = try #require(
      handler.handle(
        to: PipelineState.complete,
        pipelineOverlayIntent: .hidden,
        lastPolishNotice: PolishNotice(
          leadIn: .skipped, text: "Provider detail.", isTranslationFailure: true),
        currentTranscript: Self.makeTranscript(pasteTier: pasteTier),
        historySaved: true,
        historySaveReason: nil,
        polishSetupBlocked: true,
        polishSetupReason: "OpenAI needs an API key",
        translationLeadSentence: Self.leadSentence
      ).translationNotice)
    later.completionTurnEnded()
    later.showFallbackWarning()
    later.showFallbackWarning()
    #expect(callbacks.scheduleWarningCount == 1)
    #expect(callbacks.polishWarningReason == .translationFailed(message: fallback))
    #expect(overlay.calls.count == 3, "a late decline showed nothing now")
  }

  @Test("#5005: a setup-blocked translate take that fell back to the clipboard says all of it now")
  func setupBlockedClipboardFallbackSaysEverythingNow() {
    // Codex whole-diff round 3, P2: the clipboard notice would refuse the card and leave the
    // translation fact on a timer the next take cancels.
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)
    let cardTerms = handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .skipped, text: "Provider detail.", isTranslationFailure: true),
      currentTranscript: Self.makeTranscript(pasteTier: "clipboard_only"),
      historySaved: true,
      historySaveReason: nil,
      polishSetupBlocked: true,
      polishSetupReason: "OpenAI needs an API key",
      translationLeadSentence: Self.leadSentence)
    #expect(
      overlay.calls == [
        OverlaySpy.Call(
          intent: .warning(
            reason: .translationFailed(
              message: "Copied. OpenAI needs an API key. " + Self.translationSentence)))
      ])
    #expect(callbacks.scheduleWarningCount == 0)
    #expect(cardTerms.withholdsSetupCard)
    #expect(cardTerms.translationNotice == nil)
  }

  @Test("#5005: the Accessibility fallback keeps its toast, which says the translation fact",
        arguments: [false, true])
  func accessibilityFallbackKeepsTheToast(setupBlocked: Bool) {
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)

    let cardTerms = handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .failed, text: "Provider detail.", isTranslationFailure: true),
      currentTranscript: Self.makeTranscript(pasteTier: "clipboard_only_ax_denied"),
      historySaved: true,
      historySaveReason: nil,
      polishSetupBlocked: setupBlocked,
      polishSetupReason: setupBlocked ? "OpenAI needs an API key" : nil,
      translationLeadSentence: Self.leadSentence)

    // One pill, the actionable toast; no warning arrives 400 ms later to replace it, and no
    // setup card is offered over it (the toast is this take's one disclosure; the card's
    // allowance waits). Nothing is held, because the toast already says the translation fact.
    #expect(overlay.calls == [OverlaySpy.Call(intent: .accessibilityToastUntranslated)])
    #expect(callbacks.scheduleWarningCount == 0)
    #expect(callbacks.polishWarningReason == nil)
    #expect(cardTerms.translationNotice == nil)
    #expect(cardTerms.withholdsSetupCard, "a setup card would compete with the toast")

    // Control: an ordinary (not translate) take on the same path keeps today's plain toast and
    // today's card terms.
    let ordinaryOverlay = OverlaySpy()
    let ordinaryCallbacks = CallbackRecorder()
    let ordinary = Self.makeHandler(overlay: ordinaryOverlay, callbacks: ordinaryCallbacks)
    let ordinaryTerms = ordinary.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .failed, text: "Provider detail.", isTranslationFailure: false),
      currentTranscript: Self.makeTranscript(pasteTier: "clipboard_only_ax_denied"),
      historySaved: true,
      historySaveReason: nil,
      polishSetupBlocked: setupBlocked,
      polishSetupReason: nil,
      translationLeadSentence: Self.leadSentence)
    #expect(ordinaryOverlay.calls == [OverlaySpy.Call(intent: .accessibilityToast)])
    #expect(ordinaryTerms.withholdsSetupCard == false)
    #expect(ordinaryTerms.translationNotice == nil)
  }

  @Test("#5005: a copy by preference keeps its real copy result in the one warning's words",
        arguments: [(true, true), (false, true), (true, false), (false, false)])
  func intentionalCopyTranslationWarningText(copied: Bool, isTranslationFailure: Bool) {
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)
    let reason = "The model did not answer."
    var transcript = Self.makeTranscript()
    transcript.metrics = ExecutionMetrics(deliveryOutcome: "automatic_paste_disabled")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .failed, text: reason, isTranslationFailure: isTranslationFailure),
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      clipboardCopy: copied,
      clipboardPolishReason: reason,
      translationLeadSentence: Self.leadSentence)

    if isTranslationFailure {
      // One notice at completion: a confirmed copy says Copied first; a copy that was not
      // confirmed claims nothing and keeps only its reason and the translation fact.
      let lead = copied ? "Copied. " : ""
      #expect(
        overlay.calls == [
          OverlaySpy.Call(
            intent: .warning(
              reason: .translationFailed(
                message: lead + reason + " " + Self.translationSentence)))
        ])
      #expect(callbacks.scheduleWarningCount == 0)
      return
    }
    // Ordinary takes keep exactly today's warning.
    #expect(overlay.calls == [OverlaySpy.Call(intent: .hidden)])
    #expect(callbacks.scheduleWarningCount == 1)
    #expect(callbacks.polishWarningReason == .clipboardPolishFailed(copied: copied, reason: reason))
  }

  @Test("#5005: without the narrator the translation sentence still shows alone")
  func translationWarningWithoutLeadSentence() {
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    let handler = Self.makeHandler(overlay: overlay, callbacks: callbacks)

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: PolishNotice(
        leadIn: .failed, text: "Provider detail.", isTranslationFailure: true),
      currentTranscript: Self.makeTranscript(pasteTier: "clipboard_only"),
      historySaved: true,
      historySaveReason: nil)

    #expect(
      overlay.calls == [
        OverlaySpy.Call(
          intent: .warning(reason: .translationFailed(message: Self.translationSentence)))
      ])
    #expect(callbacks.scheduleWarningCount == 0)
  }

  /// #5005 (Codex whole-diff round 2, P2-2): every clipboard-style delivery of a failed
  /// translation shows its delivery sentence and the translation sentence as one notice at
  /// completion. Remote clipboard and Screen Sharing included; the remote desktop discovery card
  /// is not offered over it on this take.
  @Test(
    "#5005: remote clipboard and Screen Sharing fallbacks say both facts at completion",
    arguments: [
      (ClipboardFallbackReason.remoteCopied, "Copied. Paste it yourself. Couldn’t translate. Your original-language text was kept."),
      (.screenSharingClipboardOff, "Screen Sharing is on. Couldn’t translate. Your original-language text was kept."),
      (.screenSharingClipboardUnreadable, "Screen Sharing may be on. Couldn’t translate. Your original-language text was kept."),
    ])
  func clipboardStyleFallbacksSayBothFactsAtCompletion(
    reason: ClipboardFallbackReason, expected: String
  ) {
    let overlay = OverlaySpy()
    let callbacks = CallbackRecorder()
    var discoveryOffers: [String] = []
    let handler = Self.makeDiscoveryHandler(overlay: overlay, callbacks: callbacks) {
      discoveryOffers.append($0)
      return true
    }
    var transcript = Self.makeTranscript(pasteTier: "clipboard_only")
    transcript.metrics?.clipboardFallbackReason = reason.rawValue

    let terms = handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: .untranslatedOnly,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      translationLeadSentence: { intent in
        switch intent {
        case .remoteClipboardFallback: "Copied. Paste it yourself."
        case .screenSharingClipboardNotice(true): "Screen Sharing is on."
        case .screenSharingClipboardNotice(false): "Screen Sharing may be on."
        default: nil
        }
      },
      remoteDesktopDiscoveryAppName: "Remote Desktop")

    #expect(
      overlay.calls == [
        OverlaySpy.Call(intent: .warning(reason: .translationFailed(message: expected)))
      ])
    #expect(callbacks.scheduleWarningCount == 0, "nothing waits in the delayed slot")
    #expect(discoveryOffers.isEmpty)
    #expect(terms.withholdsSetupCard)
    #expect(terms.translationNotice == nil)

    // Control: an ordinary take on the same route keeps today's immediate notice (and its
    // discovery card on the remote route).
    let ordinaryOverlay = OverlaySpy()
    var ordinaryOffers: [String] = []
    let ordinary = Self.makeDiscoveryHandler(
      overlay: ordinaryOverlay, callbacks: CallbackRecorder()
    ) {
      ordinaryOffers.append($0)
      return true
    }
    let ordinaryTerms = ordinary.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      remoteDesktopDiscoveryAppName: "Remote Desktop")
    if reason == .remoteCopied {
      #expect(ordinaryOffers == ["Remote Desktop"])
      #expect(ordinaryOverlay.calls.isEmpty)
    } else {
      #expect(
        ordinaryOverlay.calls == [
          OverlaySpy.Call(
            intent: .screenSharingClipboardNotice(verifiedOff: reason == .screenSharingClipboardOff))
        ])
    }
    #expect(ordinaryTerms.withholdsSetupCard == false)
  }

  @Test("#729: menu_paste tier is a successful delivery, not a clipboard fallback")
  func completeMenuPasteRoutesAsSuccess() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "menu_paste")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil
    )

    // Must NOT show the clipboard-fallback or accessibility-toast overlay —
    // menu_paste delivered the text, same as any other success tier.
    #expect(spy.calls == [OverlaySpy.Call(intent: .hidden)])
    #expect(calls.completedCalls.count == 1)
    #expect(calls.failedCalls.isEmpty)
  }

  @Test("complete + AX-denied paste tier routes to accessibilityToast overlay")
  func completeAccessibilityDeniedRoutesToToast() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "clipboard_only_ax_denied")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(spy.calls == [OverlaySpy.Call(intent: .accessibilityToast)])
    #expect(calls.scheduleWarningCount == 0)
    #expect(calls.appendedCalls.count == 1)
    #expect(calls.completedCalls.count == 1)
  }

  // MARK: - Transcript-conditional guards

  @Test("complete without current transcript: neither append nor telemetry fires (Phase C)")
  func completeWithoutTranscriptSkipsBothAppendAndTelemetry() {
    // Phase C (#428): `.complete` with nil transcript emits overlay only.
    // The in-memory cache is stale until next `load()`; finalizer has
    // already persisted the row, so disk is authoritative.
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: nil,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(calls.appendedCalls.isEmpty)
    #expect(calls.completedCalls.isEmpty)
    #expect(spy.calls.count == 1)
  }

  // MARK: - Non-complete transitions cancel warning

  @Test("recording transition cancels pending warning and shows overlay")
  func recordingCancelsWarning() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)

    handler.handle(
      to: PipelineState.recording,
      pipelineOverlayIntent: .recording(audioLevel: 0),
      lastPolishNotice: nil,
      currentTranscript: nil,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(calls.cancelWarningCount == 1)
    #expect(calls.scheduleWarningCount == 0)
    #expect(spy.calls == [OverlaySpy.Call(intent: .recording(audioLevel: 0))])
    #expect(calls.appendedCalls.count == 0)
    #expect(calls.completedCalls.isEmpty)
    #expect(calls.failedCalls.isEmpty)
  }

  // PR-5 Rung 5 (#827) deleted: the bespoke WhisperKit `.ready` case is gone;
  // the kernel driver maps it onto `PipelineState.idle`. The equivalent
  // behavior is covered by the `.idle`-state assertions in this suite.

  // MARK: - Error path

  @Test("error state cancels warning, shows overlay, reports pipelineFailed with code")
  func errorStateRoutesReportFailed() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)

    handler.handle(
      to: PipelineState.error(.deviceRemoved),
      pipelineOverlayIntent: .error(reason: .deviceRemoved),
      lastPolishNotice: nil,
      currentTranscript: nil,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(calls.cancelWarningCount == 1)
    #expect(
      spy.calls == [OverlaySpy.Call(intent: .error(reason: .deviceRemoved))])
    #expect(calls.failedCalls == [TerminalNoticeReason.deviceRemoved.rawValue])
    #expect(calls.appendedCalls.count == 0)
    #expect(calls.completedCalls.isEmpty)
  }

  // MARK: - Cumulative lifecycle

  @Test("two successive complete calls route two telemetry reports and two history reloads")
  func handlerIsStateless() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let first = Self.makeTranscript(pasteTier: "direct")
    let second = Self.makeTranscript(pasteTier: "direct")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: first,
      historySaved: true,
      historySaveReason: nil
    )
    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: second,
      historySaved: true,
      historySaveReason: nil
    )

    #expect(calls.appendedCalls.count == 2)
    #expect(calls.completedCalls.count == 2)
    #expect(calls.completedCalls.map(\.id) == [first.id, second.id])
  }

  // MARK: - #1167 history-save best-effort

  @Test("complete + history save failed: pill scheduled, append skipped, telemetry still fires")
  func completeHistorySaveFailedRoutesPill() {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "direct")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: false,
      historySaveReason: "disk is full"
    )

    #expect(calls.historySaveWarnings == ["disk is full"])
    // The row was never persisted -> no in-memory append (no phantom entry).
    #expect(calls.appendedCalls.isEmpty)
    // Telemetry still fires so the degraded-save dimension is recorded.
    #expect(calls.completedCalls.count == 1)
    #expect(calls.scheduleWarningCount == 0)
  }

  // MARK: - #1408 A1: interruption-pill forwarding

  /// The handler is a pure dispatcher: the typed effect's payload (which
  /// sentence family, whether the lead was also lost) must reach the injected
  /// callback intact — the factory picks the copy from exactly these two values.
  @Test(
    "complete + interruption disclosure forwards (disclosure, alsoTrimmedLead) to the callback",
    arguments: [CompletionInterruptionDisclosure.deviceRemoved, .otherInterruption],
    [false, true])
  func interruptionWarningForwardsPayload(
    disclosure: CompletionInterruptionDisclosure, alsoTrimmedLead: Bool
  ) {
    let spy = OverlaySpy()
    let calls = CallbackRecorder()
    let handler = Self.makeHandler(overlay: spy, callbacks: calls)
    let transcript = Self.makeTranscript(pasteTier: "direct")

    handler.handle(
      to: PipelineState.complete,
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: transcript,
      historySaved: true,
      historySaveReason: nil,
      salvagedLead: alsoTrimmedLead,
      interruptionDisclosure: disclosure
    )

    #expect(calls.interruptionWarnings.count == 1)
    #expect(calls.interruptionWarnings.first?.0 == disclosure)
    #expect(calls.interruptionWarnings.first?.1 == alsoTrimmedLead)
    // The interruption pill owns the single slot: no other notice fires.
    #expect(calls.scheduleWarningCount == 0)
    #expect(calls.historySaveWarnings.isEmpty)
  }
}
