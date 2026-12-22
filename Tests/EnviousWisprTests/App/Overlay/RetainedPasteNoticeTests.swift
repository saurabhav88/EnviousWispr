import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprLLM
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline

// MARK: - The late clipboard notice (#3106 PR B)
//
// When a paste went nowhere and the clipboard cleanup kept the words, the EXISTING "Copied. Press
// ⌘V to paste" notice shows, about 0.3 s after the paste, but only on an idle, empty overlay, only
// for the latest take, and only while the board still holds the kept text.

/// Product Outcome: when these fail, the user is told their words are on the clipboard when they are
/// not (a newer take, or they copied since), a notice about an old paste displaces something on
/// screen, or the notice is missing after a real miss.
@MainActor
@Suite("Late clipboard notice: admission (#3106 PR B)", .tags(.productOutcome))
struct RetainedPasteNoticeReducerTests {

  @Test(
    "An idle, empty overlay admits it with the clipboard-fallback copy, width, dwell and sentence")
  func admittedOnAnEmptySlot() throws {
    let id = PresentationID()
    var r = OverlayReducer(makeID: { id })
    let plan = r.reduce(.retainedClipboardFallback(takeID: "take-1"))
    let shown = try #require(plan.presentation)
    let base = PillCatalog.entry(for: .clipboardFallback, id: id)
    let baseDefinition = try #require(base.definition)
    guard case .notice(let baseNotice) = baseDefinition.content else {
      Issue.record("the clipboard fallback is not a notice")
      return
    }
    #expect(shown.content == .retainedClipboardFallback(baseNotice, takeID: "take-1"))
    #expect(shown.expiry == baseDefinition.expiry)
    #expect(shown.requestedWidth == baseDefinition.requestedWidth)
    #expect(plan.announcement == base.announcement)
    #expect(shown.content.reChecksOwnerBeforeRender)
    #expect(r.state.pipelineIntent == .hidden, "a feature, not a pipeline state")
  }

  @Test("It never displaces anything: another feature, a notice, or a busy pipeline refuses it")
  func refusedWhenTheSlotIsTakenOrBusy() {
    var bluetooth = OverlayReducer()
    _ = bluetooth.reduce(.bluetoothAwareness(deviceName: nil))
    #expect(bluetooth.reduce(.retainedClipboardFallback(takeID: "t")) == .noChange)
    #expect(bluetooth.state.current?.content == .bluetoothAwareness(deviceName: nil))

    var status = OverlayReducer()
    _ = status.reduce(.importStatus(message: "Imported 12 words"))
    let before = status.state.current
    #expect(status.reduce(.retainedClipboardFallback(takeID: "t")) == .noChange)
    #expect(status.state.current == before)

    var recovery = OverlayReducer()
    _ = recovery.reduce(.pipeline(.escapeRecovery(transcriptID: UUID())))
    let offer = recovery.state.current
    #expect(recovery.reduce(.retainedClipboardFallback(takeID: "t")) == .noChange)
    #expect(recovery.state.current == offer)

    var processing = OverlayReducer()
    _ = processing.reduce(.pipeline(.processing(phase: .transcribing)))
    #expect(processing.reduce(.retainedClipboardFallback(takeID: "t")) == .noChange)

    var recording = OverlayReducer()
    recording.startRecordingForTests(audioLevel: 0.2)
    #expect(recording.reduce(.retainedClipboardFallback(takeID: "t")) == .noChange)
  }

  /// #5005: the late notices an Escape Recovery Undo of an untranslated take raises. Each event
  /// the refusal list above applies to, so neither can displace anything either.
  /// `nil` is the translation warning; a reason is the untranslated Copied notice for it.
  private static func untranslatedUndoEvent(_ reason: ClipboardFallbackReason?) -> OverlayEvent {
    guard let reason else { return .retainedTranslationWarning(takeID: "t") }
    return .retainedClipboardFallback(takeID: "t", reason: reason, untranslated: true)
  }

  @Test(
    "An untranslated Undo notice never displaces anything either",
    arguments: [nil, .standard, .remoteCopied, .screenSharingClipboardOff] as [ClipboardFallbackReason?])
  func untranslatedUndoNoticeIsRefusedWhenTakenOrBusy(reason: ClipboardFallbackReason?) {
    let event = Self.untranslatedUndoEvent(reason)
    var bluetooth = OverlayReducer()
    _ = bluetooth.reduce(.bluetoothAwareness(deviceName: nil))
    #expect(bluetooth.reduce(event) == .noChange)
    #expect(bluetooth.state.current?.content == .bluetoothAwareness(deviceName: nil))

    var recovery = OverlayReducer()
    _ = recovery.reduce(.pipeline(.escapeRecovery(transcriptID: UUID())))
    let offer = recovery.state.current
    #expect(recovery.reduce(event) == .noChange)
    #expect(recovery.state.current == offer)

    var processing = OverlayReducer()
    _ = processing.reduce(.pipeline(.processing(phase: .transcribing)))
    let processingPill = processing.state.current
    #expect(processing.reduce(event) == .noChange)
    #expect(processing.state.current == processingPill)

    var recording = OverlayReducer()
    recording.startRecordingForTests(audioLevel: 0.2)
    let recordingPill = recording.state.current
    #expect(recording.reduce(event) == .noChange)
    #expect(recording.state.current == recordingPill)

    var idle = OverlayReducer()
    #expect(idle.reduce(event).presentation != nil, "control: an idle, empty slot admits it")
  }

  /// #5005 (Codex whole-diff round 11): a failed translation's warning shows at completion, so a
  /// checked paste miss reported after it must replace that warning with words that say both
  /// facts, or the user is never told the words are on the clipboard. Another take's late notice
  /// is still never replaced.
  @Test("A late clipboard notice replaces the same take's translation warning with both facts")
  func lateNoticeReplacesTheTranslationWarning() throws {
    let both = DictationNarrator.clipboardFallbackUntranslatedText
    func text(_ plan: OverlayPlan) -> String? {
      guard case .retainedClipboardFallback(let notice, _)? = plan.presentation?.content else {
        return nil
      }
      return notice.text
    }
    // The completion's own warning (a paste that later missed).
    var completion = OverlayReducer()
    _ = completion.reduce(
      .pipeline(
        .warning(reason: .translationFailed(message: PolishNotice.translationFailureText))))
    #expect(
      text(
        completion.reduce(
          .retainedClipboardFallback(
            takeID: "take-1", untranslated: true, latestDictationTake: true))) == both)
    #expect(completion.state.pipelineIntent == .hidden, "the pipeline has nothing left on screen")

    // Round 12: the completion warning's setup reason stays in the clipboard words.
    var setup = OverlayReducer()
    _ = setup.reduce(
      .pipeline(
        .warning(
          reason: .translationFailed(
            message: "OpenAI needs an API key. " + PolishNotice.translationFailureText))))
    #expect(
      text(
        setup.reduce(
          .retainedClipboardFallback(
            takeID: "take-1", untranslated: true, latestDictationTake: true)))
        == "\(DictationNarrator.clipboardFallbackText). OpenAI needs an API key. "
        + PolishNotice.translationFailureText)

    // Round 13: an Undo's late notice (not the dictation owner's latest take) never replaces a
    // completion's translation warning, which may belong to a newer take.
    var undoLate = OverlayReducer()
    _ = undoLate.reduce(
      .pipeline(
        .warning(reason: .translationFailed(message: PolishNotice.translationFailureText))))
    let newerWarning = undoLate.state.current
    #expect(
      undoLate.reduce(.retainedClipboardFallback(takeID: "older-take", untranslated: true))
        == .noChange)
    #expect(undoLate.state.current == newerWarning)

    // Round 12: a late notice whose requester did not confirm an untranslated take (Paste Last's
    // own copy) never replaces a translation warning or borrows its words.
    var pasteLast = OverlayReducer()
    _ = pasteLast.reduce(
      .pipeline(
        .warning(reason: .translationFailed(message: PolishNotice.translationFailureText))))
    let warning = pasteLast.state.current
    #expect(pasteLast.reduce(.retainedClipboardFallback(takeID: "paste-last-7")) == .noChange)
    #expect(pasteLast.state.current == warning)

    // Undo's own translation warning, then its checked miss.
    var undo = OverlayReducer()
    _ = undo.reduce(.retainedTranslationWarning(takeID: "take-1"))
    #expect(
      text(undo.reduce(.retainedClipboardFallback(takeID: "take-1", untranslated: true))) == both)

    // Control: another take's late notice stays.
    var other = OverlayReducer()
    _ = other.reduce(.retainedTranslationWarning(takeID: "take-1"))
    let shown = other.state.current
    #expect(other.reduce(.retainedClipboardFallback(takeID: "take-2", untranslated: true)) == .noChange)
    #expect(other.state.current == shown)

    // Control: an ordinary warning is not replaced.
    var ordinary = OverlayReducer()
    _ = ordinary.reduce(.pipeline(.warning(reason: .polishFailed)))
    #expect(
      ordinary.reduce(.retainedClipboardFallback(takeID: "take-1", untranslated: true))
        == .noChange)
  }

  @Test("Undo's translation warning on an idle slot is the completion's own translation warning")
  func translationWarningIsTheCompletionWarning() throws {
    let id = PresentationID()
    var r = OverlayReducer(makeID: { id })
    let plan = r.reduce(.retainedTranslationWarning(takeID: "take-1"))
    let shown = try #require(plan.presentation)
    let base = PillCatalog.entry(
      for: .warning(reason: .translationFailed(message: PolishNotice.translationFailureText)),
      id: id)
    let baseDefinition = try #require(base.definition)
    guard case .notice(let baseNotice) = baseDefinition.content else {
      Issue.record("the translation warning is not a notice")
      return
    }
    #expect(baseNotice.text == PolishNotice.translationFailureText)
    #expect(shown.content == .retainedClipboardFallback(baseNotice, takeID: "take-1"))
    #expect(shown.expiry == baseDefinition.expiry)
    #expect(shown.requestedWidth == baseDefinition.requestedWidth)
    #expect(plan.announcement == base.announcement)
    #expect(shown.content.reChecksOwnerBeforeRender)
    #expect(r.state.pipelineIntent == .hidden)
  }

  @Test("Undo of an untranslated take that ended on the clipboard shows the untranslated wording")
  func untranslatedClipboardWording() throws {
    func notice(_ reason: ClipboardFallbackReason) throws -> (NoticeModel, OverlayPlan) {
      var r = OverlayReducer()
      let plan = r.reduce(
        .retainedClipboardFallback(takeID: "take-1", reason: reason, untranslated: true))
      let shown = try #require(plan.presentation)
      guard case .retainedClipboardFallback(let notice, let takeID) = shown.content else {
        throw Failure.notALateNotice
      }
      #expect(takeID == "take-1")
      return (notice, plan)
    }
    let translation = PolishNotice.translationFailureText

    let (standard, standardPlan) = try notice(.standard)
    #expect(standard.text == "\(DictationNarrator.clipboardFallbackText). \(translation)")
    #expect(standard.text == DictationNarrator.clipboardFallbackUntranslatedText)
    #expect(standardPlan.announcement?.text == standard.text, "VoiceOver says what it shows")

    let (remote, _) = try notice(.remoteCopied)
    #expect(remote.text == "\(DictationNarrator.remoteCopiedText) \(translation)")
    let (off, _) = try notice(.screenSharingClipboardOff)
    #expect(
      off.text
        == "\(DictationNarrator.screenSharingClipboardNoticeText(verifiedOff: true)). \(translation)")
    let (unreadable, _) = try notice(.screenSharingClipboardUnreadable)
    #expect(
      unreadable.text
        == "\(DictationNarrator.screenSharingClipboardNoticeText(verifiedOff: false)). \(translation)")

    var suppressed = OverlayReducer()
    #expect(
      suppressed.reduce(
        .retainedClipboardFallback(
          takeID: "t", reason: .suppressedByNewerWrite, untranslated: true)) == .noChange)
  }

  @Test(
    "An ordinary late notice keeps its catalog wording for every reason",
    arguments: [
      ClipboardFallbackReason.standard, .remoteCopied, .screenSharingClipboardOff,
      .screenSharingClipboardUnreadable,
    ])
  func ordinaryLateNoticeWordingIsUnchanged(reason: ClipboardFallbackReason) throws {
    let id = PresentationID()
    var r = OverlayReducer(makeID: { id })
    let plan = r.reduce(.retainedClipboardFallback(takeID: "take-1", reason: reason))
    let shown = try #require(plan.presentation)
    let request: PillCatalogRequest =
      switch reason {
      case .standard: .clipboardFallback
      case .remoteCopied: .remoteClipboardFallback
      case .screenSharingClipboardOff: .screenSharingClipboardNotice(verifiedOff: true)
      default: .screenSharingClipboardNotice(verifiedOff: false)
      }
    let base = PillCatalog.entry(for: request, id: id)
    guard case .notice(let baseNotice)? = base.definition?.content else {
      Issue.record("the clipboard fallback is not a notice")
      return
    }
    #expect(shown.content == .retainedClipboardFallback(baseNotice, takeID: "take-1"))
    #expect(plan.announcement == base.announcement)
  }

  private enum Failure: Error { case notALateNotice }
}

/// Forwards to the real director and counts the asks. The render-time `isStillWanted` re-check
/// refuses a stale request too, so what reaches the screen cannot tell "dropped before asking"
/// from "asked and refused"; only the count can (#3122 row 5, #3451 row 8).
@MainActor
private final class CountingHost: RetainedPasteNoticeHosting {
  let inner: OverlayDirector
  var asked = 0
  init(_ inner: OverlayDirector) { self.inner = inner }
  func present(
    _ request: PillRequest, onResult: @escaping (PillPresentationResult) -> Void
  ) -> PillReceipt? {
    asked += 1
    return inner.present(request, onResult: onResult)
  }
}

@MainActor
@Suite("Late clipboard notice: owner and render (#3106 PR B)", .tags(.productOutcome))
struct RetainedPasteNoticeDirectorTests {

  // Held by the suite: the clock's scheduler captures itself unowned, and the director does not
  // keep its host alive for the test.
  let clock = LearnedPillClock()
  let host = WindowlessOverlayHost()

  private final class Log {
    var shown: [(String, Bool)] = []
    var announcements: [OverlayAnnouncement] = []
  }

  /// A director whose first render runs when the test says so (`deferred`), or at once.
  private func director(_ log: Log, deferring: Bool) -> (OverlayDirector, () -> (() -> Void)?) {
    var deferred: (() -> Void)?
    let d = OverlayDirector(
      host: host, scheduler: clock.scheduler,
      announce: { log.announcements.append($0) },
      livePreview: .disabled, grantAccessibility: {}, openMicrophoneSettings: {}, openMicrophoneHelp: {},
      advisoryHint: { _ in nil }, selections: { .shipped },
      firstRenderSchedule: { deferring ? (deferred = $0) : $0() })
    return (d, { deferred })
  }

  private func isShowing(_ d: OverlayDirector) -> Bool {
    if case .retainedClipboardFallback? = d.renderModel.state.presentation?.content { return true }
    return false
  }

  @MainActor
  private final class Board { var count = 10 }

  private func notice(_ board: Board, _ log: Log) -> RetainedPasteNotice {
    RetainedPasteNotice(boardChangeCount: { board.count })
  }

  @Test("A kept dictation for the latest take shows the notice once and reports it shown")
  func latestTakeIsShown() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    let board = Board()
    let n = notice(board, log)
    n.connect(d)
    n.takeAccepted("take-1")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }
    #expect(isShowing(d))
    #expect(log.announcements.count == 1)
    #expect(log.shown.count == 1 && log.shown.first?.0 == "take-1" && log.shown.first?.1 == true)
  }

  /// #5005 (Codex whole-diff round 12): the owner asks the take's drivers whether its translation
  /// failed, so only that take's late notice says both facts and may replace its warning.
  @Test("A kept untranslated take says both facts in place of its translation warning")
  func untranslatedTakeSaysBothFacts() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    let n = notice(Board(), log)
    n.connect(d)
    n.isUntranslatedTake = { $0 == "take-1" }
    d.present(.warning(reason: .translationFailed(message: PolishNotice.translationFailureText)))
    n.takeAccepted("take-1")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }
    guard case .retainedClipboardFallback(let shown, _)? = d.renderModel.state.presentation?.content
    else {
      Issue.record("the late notice did not replace the translation warning")
      return
    }
    #expect(shown.text == DictationNarrator.clipboardFallbackUntranslatedText)
    #expect(log.shown.first?.1 == true)
  }

  @Test("The user copies before a deferred first render: nothing renders, nothing is spoken")
  func userCopyBeforeRenderRefuses() throws {
    let log = Log()
    let (d, deferred) = director(log, deferring: true)
    let board = Board()
    let n = notice(board, log)
    n.connect(d)
    n.takeAccepted("take-1")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }
    #expect(log.shown.isEmpty, "nothing answered before the render")
    board.count = 11
    let render = try #require(deferred())
    render()
    #expect(isShowing(d) == false)
    #expect(log.announcements.isEmpty)
    #expect(log.shown.count == 1 && log.shown.first?.1 == false)
  }

  @Test("A newer take starts before a deferred first render: the old notice never renders")
  func newerTakeBeforeRenderRefuses() throws {
    let log = Log()
    let (d, deferred) = director(log, deferring: true)
    let n = notice(Board(), log)
    n.connect(d)
    n.takeAccepted("take-1")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }
    n.takeAccepted("take-2")
    let render = try #require(deferred())
    render()
    #expect(isShowing(d) == false)
    #expect(log.announcements.isEmpty)
    #expect(log.shown.first?.1 == false)
  }

  @Test("A report for an older take, a moved board, or no overlay yet is dropped without asking")
  func staleReportsAreDropped() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    let board = Board()
    let n = notice(board, log)

    n.takeAccepted("take-1")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }  // not connected yet
    let counting = CountingHost(d)
    n.connect(counting)
    n.takeAccepted("take-2")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }  // older take
    n.retained(takeID: "take-2", changeCount: 9) { log.shown.append(("take-2", $0)) }  // board moved since
    #expect(isShowing(d) == false)
    #expect(log.announcements.isEmpty)
    #expect(log.shown.map(\.1) == [false, false, false])
    #expect(counting.asked == 0, "a stale report must not ask the overlay at all")
  }

  @Test("An occupied overlay refuses it, and the notice reports it not shown")
  func occupiedOverlayIsReported() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    _ = d.present(.importStatus(message: "Imported 12 words"))
    let announcedBefore = log.announcements.count
    let n = notice(Board(), log)
    n.connect(d)
    n.takeAccepted("take-1")
    n.retained(takeID: "take-1", changeCount: 10) { log.shown.append(("take-1", $0)) }
    #expect(isShowing(d) == false)
    #expect(log.announcements.count == announcedBefore)
    #expect(log.shown.first?.1 == false)
  }

  @Test("The pre-render question exists only for a matching binding with a predicate; otherwise it refuses")
  func ownerRecheckFailsClosed() {
    let id = PresentationID()
    let other = PresentationID()
    #expect(OverlayDirector.ownerRecheck(for: id, bindingID: nil, predicate: { true }) == nil)
    #expect(OverlayDirector.ownerRecheck(for: id, bindingID: other, predicate: { true }) == nil)
    #expect(OverlayDirector.ownerRecheck(for: id, bindingID: id, predicate: nil) == nil)
    let found = OverlayDirector.ownerRecheck(for: id, bindingID: id, predicate: { false })
    #expect(found?() == false, "the owner's own answer is what is returned")
  }
}

// MARK: - The Copied notice after an Escape Recovery Undo (#3437)

/// When these fail, an Undo that ended on the clipboard either says nothing (the user thinks the
/// text is gone), says Copied when the board no longer holds the text, or covers a newer
/// dictation's pill.
@MainActor
@Suite("Escape Recovery Undo: the Copied notice (#3437)", .tags(.productOutcome))
struct EscapeRecoveryNoticeTests {

  let clock = LearnedPillClock()
  let host = WindowlessOverlayHost()

  @MainActor
  private final class Log {
    var shown: [Bool] = []
    var announcements: [OverlayAnnouncement] = []
  }

  @MainActor
  private final class Board { var count = 10 }

  private func director(_ log: Log, deferring: Bool) -> (OverlayDirector, () -> (() -> Void)?) {
    var deferred: (() -> Void)?
    let d = OverlayDirector(
      host: host, scheduler: clock.scheduler,
      announce: { log.announcements.append($0) },
      livePreview: .disabled, grantAccessibility: {}, openMicrophoneSettings: {}, openMicrophoneHelp: {},
      advisoryHint: { _ in nil }, selections: { .shipped },
      firstRenderSchedule: { deferring ? (deferred = $0) : $0() })
    return (d, { deferred })
  }

  private func isShowing(_ d: OverlayDirector) -> Bool {
    if case .retainedClipboardFallback? = d.renderModel.state.presentation?.content { return true }
    return false
  }

  private func show(
    _ d: (any RetainedPasteNoticeHosting)?, receipt: Int?, board: Board, log: Log
  ) {
    EscapeRecoveryNotice.show(
      identity: "take-1", receipt: receipt, reason: nil, host: d,
      reportShown: { log.shown.append($0) }, boardChangeCount: { board.count })
  }

  @Test("An idle overlay shows Copied once and reports it shown")
  func idleOverlayShowsTheNotice() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    show(d, receipt: 10, board: Board(), log: log)
    #expect(isShowing(d))
    #expect(log.shown == [true])
  }

  @Test("A missing receipt, a moved board or no overlay: nothing shown, reported once as not shown")
  func staleOrMissingReceiptIsRefused() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    let board = Board()
    let counting = CountingHost(d)
    show(counting, receipt: nil, board: board, log: log)
    show(counting, receipt: 9, board: board, log: log)
    show(nil, receipt: 10, board: board, log: log)
    #expect(isShowing(d) == false)
    #expect(log.shown == [false, false, false])
    #expect(counting.asked == 0, "a stale receipt must not ask the overlay at all (#3437)")
  }

  @Test("The board moves before a deferred first render: the notice never renders")
  func boardMovedBeforeRender() throws {
    let log = Log()
    let (d, deferred) = director(log, deferring: true)
    let board = Board()
    show(d, receipt: 10, board: board, log: log)
    #expect(log.shown.isEmpty, "nothing answered before the render")
    board.count = 11
    let render = try #require(deferred())
    render()
    #expect(isShowing(d) == false)
    #expect(log.shown == [false])
  }

  /// The race the guard exists for: the user presses Undo, starts a new dictation while the
  /// delivery is still running, and the delivery then ends on the clipboard. The new
  /// dictation's pill must stay exactly as it is.
  @Test("An Undo finishing during a new dictation never replaces that dictation's pill")
  func undoFinishingDuringANewDictationLeavesItsPill() async {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    let board = Board()
    let held = CancelUndoPayload(
      transcriptID: UUID(), targetApp: nil, targetElement: nil, targetWindow: nil,
      takeFacts: .testNone)
    var resume: CheckedContinuation<HeldTextDeliveryResult, Never>?
    let started = AsyncStream<Void>.makeStream()

    let undo = Task { @MainActor in
      await EscapeRecoveryPasteAction.paste(
        payload: held,
        restorable: { _ in ("kept", Date(), "take-1") },
        deliver: { _, _, _ in
          await withCheckedContinuation { continuation in
            resume = continuation
            started.continuation.yield()
          }
        },
        presentNotice: { result, takeID, transcriptID, _ in
          EscapeRecoveryNotice.show(
            identity: takeID ?? transcriptID.uuidString,
            receipt: result.fallbackClipboardChangeCount, reason: nil, host: d,
            reportShown: { log.shown.append($0) }, boardChangeCount: { board.count })
        },
        presentTranslationWarning: { _, _ in Issue.record("an ordinary take never warns") },
        report: { _, _, _ in })
    }
    var waiter = started.stream.makeAsyncIterator()
    _ = await waiter.next()

    _ = d.present(.processing(phase: .transcribing))
    let newPill = d.renderModel.state.presentation
    let announcedBefore = log.announcements.count

    resume?.resume(
      returning: HeldTextDeliveryResult(outcome: .clipboardOnly, fallbackClipboardChangeCount: 10))
    await undo.value

    #expect(d.renderModel.state.presentation == newPill, "the new dictation's pill is untouched")
    #expect(isShowing(d) == false)
    #expect(log.announcements.count == announcedBefore, "nothing spoken over the new dictation")
    #expect(log.shown == [false])
  }
  // MARK: #5005: an Undo of a Record and translate take whose translation failed

  private func recordingInput() -> RecordingPillInput {
    RecordingPillInput(
      audioLevel: 0.2, levelSampleProvider: { AudioLevelSample(level: 0.2, capturedAt: 0) }, recordingElapsedProvider: { nil },
      isLocked: false)
  }

  private func shownNotice(_ d: OverlayDirector) -> NoticeModel? {
    if case .retainedClipboardFallback(let notice, _)? = d.renderModel.state.presentation?.content
    {
      return notice
    }
    return nil
  }

  @Test("Undo pasted an untranslated take on an idle overlay: one translation warning")
  func untranslatedPasteWarnsOnceWhenIdle() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    EscapeRecoveryNotice.showTranslationWarning(
      identity: "take-1", host: d, reportShown: { log.shown.append($0) })
    #expect(shownNotice(d)?.text == PolishNotice.translationFailureText)
    #expect(log.shown == [true])
    #expect(log.announcements.count == 1, "spoken once")
  }

  @Test(
    "Undo's translation warning never replaces a live recording or processing pill",
    arguments: [true, false])
  func translationWarningIsRefusedOverALivePill(recording: Bool) {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    _ = d.present(recording ? .recording(recordingInput()) : .processing(phase: .transcribing))
    let livePill = d.renderModel.state.presentation
    #expect(livePill != nil, "control: a live pill is up")
    let announcedBefore = log.announcements.count

    EscapeRecoveryNotice.showTranslationWarning(
      identity: "take-1", host: d, reportShown: { log.shown.append($0) })

    #expect(d.renderModel.state.presentation == livePill, "the live pill is untouched")
    #expect(isShowing(d) == false)
    #expect(log.announcements.count == announcedBefore, "nothing spoken over it")
    #expect(log.shown == [false])
  }

  @Test("Undo of an untranslated take that ended on the clipboard shows the untranslated notice")
  func untranslatedClipboardNoticeShows() {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    EscapeRecoveryNotice.show(
      identity: "take-1", receipt: 10, reason: nil, untranslated: true, host: d,
      reportShown: { log.shown.append($0) }, boardChangeCount: { Board().count })
    #expect(shownNotice(d)?.text == DictationNarrator.clipboardFallbackUntranslatedText)
    #expect(log.shown == [true])
  }

  /// The race again, for an untranslated take whose Undo pastes: the warning arrives while a new
  /// dictation's pill is up and must leave it exactly as it is.
  @Test("An untranslated Undo pasting during a new dictation never replaces that dictation's pill")
  func untranslatedUndoPastingDuringANewDictationLeavesItsPill() async {
    let log = Log()
    let (d, _) = director(log, deferring: false)
    let held = CancelUndoPayload(
      transcriptID: UUID(), targetApp: nil, targetElement: nil, targetWindow: nil,
      takeFacts: .testNone, translationFailed: true)
    var resume: CheckedContinuation<HeldTextDeliveryResult, Never>?
    let started = AsyncStream<Void>.makeStream()
    var warned = 0

    let undo = Task { @MainActor in
      await EscapeRecoveryPasteAction.paste(
        payload: held,
        restorable: { _ in ("kept", Date(), "take-1") },
        deliver: { _, _, _ in
          await withCheckedContinuation { continuation in
            resume = continuation
            started.continuation.yield()
          }
        },
        presentNotice: { _, _, _, _ in Issue.record("a paste raises no Copied notice") },
        presentTranslationWarning: { takeID, transcriptID in
          warned += 1
          EscapeRecoveryNotice.showTranslationWarning(
            identity: takeID ?? transcriptID.uuidString, host: d,
            reportShown: { log.shown.append($0) })
        },
        report: { _, _, _ in })
    }
    var waiter = started.stream.makeAsyncIterator()
    _ = await waiter.next()

    _ = d.present(.recording(recordingInput()))
    let newPill = d.renderModel.state.presentation
    #expect(newPill != nil, "control: the new dictation's pill is up")
    let announcedBefore = log.announcements.count

    resume?.resume(
      returning: HeldTextDeliveryResult(outcome: .pasted, fallbackClipboardChangeCount: nil))
    await undo.value

    #expect(warned == 1, "control: the warning was asked for")
    #expect(d.renderModel.state.presentation == newPill, "the new dictation's pill is untouched")
    #expect(isShowing(d) == false)
    #expect(log.announcements.count == announcedBefore, "nothing spoken over the new dictation")
    #expect(log.shown == [false])
  }
}
