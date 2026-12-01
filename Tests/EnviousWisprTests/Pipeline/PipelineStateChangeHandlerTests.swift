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

    #expect(calls.scheduleWarningCount == 1)
    let expectedReason: RecordingWarningReason = translation
      ? .translationFailed(message: "Couldn’t translate. Your original-language text was kept.")
      : .polishFailed
    #expect(calls.polishWarningReason == expectedReason)
    #expect(calls.cancelWarningCount == 0)
    #expect(spy.calls == [OverlaySpy.Call(intent: .hidden)])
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
      clipboardPolishReason: reason)

    #expect(overlay.calls == [OverlaySpy.Call(intent: .hidden)])
    #expect(callbacks.scheduleWarningCount == 1)
    #expect(callbacks.polishWarningReason == .clipboardPolishFailed(copied: true, reason: reason))
    #expect(callbacks.completedCalls.count == 1)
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
