import EnviousWisprCore
import EnviousWisprPipeline
import Foundation

/// The card after a dictation whose AI polish did not run because its chosen model is not set
/// up (#3438, plan §3.4). At most one shown per warning episode; offered only for a concluded
/// take the warning owner took in, whose typed outcome confirmed the problem.
///
/// Ownership follows the Bluetooth card (`BluetoothAwarenessPresenter`): a request the overlay
/// admitted but has not drawn yet is PENDING; once drawn it is CURRENT. Only a drawn card
/// spends the episode's allowance and reports `shown`, and only while its ticket is still live.
/// Every card freezes what it showed (the take, the ticket, the problem and provider), so its
/// buttons and rows describe that card even after settings change. A limb: when it fails, a
/// reminder is missing; dictation is unaffected.
@MainActor
final class PolishSetupCardPresenter {
  /// What one card is about, frozen when it was offered: the take, the permission it was
  /// raised under, its subject and the exact words it shows.
  struct Card: Equatable {
    /// A setup card spends its warning episode's allowance; an outside-stop notice (#3988)
    /// spends the allowance its stopped engine earned.
    enum Ticket: Equatable {
      case setup(PolishSetupCardTicket)
      case outsideStop(OutsideStopNoticeTicket)
    }

    let takeID: UUID
    let ticket: Ticket
    let subject: PolishSetupPromptSubject
    let model: PolishSetupCardModel
  }

  enum Answer {
    case finishSetup
    case notNow
    /// #3988: closes an outside-stop notice.
    case ok
    /// #3988: the repeat notice's button: opens AI Polish to pick another engine.
    case chooseEngine
    /// #1454: the Apple Intelligence card's primary on macOS 26: opens System Settings.
    case openSystemSettings
  }

  private let overlay: any OverlayPresenting
  private let monitor: PolishSetupMonitor
  /// Opens AI Polish; `openModelMenu` also asks dictation's model menu to open (#4353 D4).
  private let openAIPolish: @MainActor (_ openModelMenu: Bool) -> Void
  /// #1454: opens the Apple Intelligence page in System Settings (the leave dialog's opener).
  private let openSystemSettings: @MainActor () -> Void
  /// The displaying Mac's macOS major version, read by the Apple Intelligence card's words;
  /// tests inject it.
  private let osMajor: Int
  private let log: @MainActor (String) -> Void

  /// Admitted, waiting for its first render. #5005: `translation` is the held translation
  /// warning of the take this card is for; it is written if the card never renders validly.
  private var pending:
    (attempt: UInt64, card: Card, receipt: PillReceipt?, translation: SetupCardTranslationNotice?)?
  /// On screen. #5005: its held translation warning is written only if the card is withdrawn
  /// because its episode no longer applies; a card the user answered, or the overlay replaced,
  /// was seen and drops it.
  private var current:
    (attempt: UInt64, card: Card, receipt: PillReceipt, translation: SetupCardTranslationNotice?)?
  private var attempts: UInt64 = 0
  private var reconciling = false

  init(
    overlay: any OverlayPresenting, monitor: PolishSetupMonitor,
    openAIPolish: @escaping @MainActor (_ openModelMenu: Bool) -> Void,
    openSystemSettings: @escaping @MainActor () -> Void,
    osMajor: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
    log: @escaping @MainActor (String) -> Void = PolishSetupCardPresenter.appLog
  ) {
    self.overlay = overlay
    self.monitor = monitor
    self.openAIPolish = openAIPolish
    self.openSystemSettings = openSystemSettings
    self.osMajor = osMajor
    self.log = log
  }

  // MARK: - Offer

  /// Whether a concluded take's outcome may raise the card: a confirmed (actionable) setup
  /// problem that actually kept polish from running. Readiness alone never raises it.
  static func isCandidate(_ outcome: PolishTakeOutcome) -> Bool {
    guard outcome.setupProblem != nil else { return false }
    switch outcome.result {
    case .skippedSilently, .skippedWithNotice, .failed: return true
    case .notRequested, .polished, .bypassed, .cancelled: return false
    }
  }

  /// Called with a take the warning owner has just TAKEN IN (its stale and duplicate checks
  /// passed). Asks the overlay once; a refusal keeps the allowance for a later take. When the
  /// same completion scheduled a data-loss disclosure (`dataLossDisclosureScheduled`), that
  /// disclosure replaces anything shown now, so no card is offered and the allowance waits.
  /// #5005 §9: `translation` is a setup-blocked Record and translate take's held translation
  /// warning. The card shows its sentence after the line. Its warning is written exactly once
  /// unless the card renders and stays valid: when this offer declines (any guard below), the
  /// overlay refuses it, it is withdrawn at first render or later because its episode no longer
  /// applies, or it is cancelled while pending.
  /// #3988: a take that missed polish because the engine was stopped from outside raises the
  /// outside-stop notice instead, under the monitor's frozen-miss rules.
  func offer(
    after outcome: PolishTakeOutcome, dataLossDisclosureScheduled: Bool,
    translation: SetupCardTranslationNotice? = nil
  ) {
    // Every return before the overlay owns the card is a decline: the held warning shows.
    var declined = true
    defer { if declined { translation?.showFallbackWarning() } }
    let missedOutsideStop = PolishSetupMonitor.outsideStopMissed(outcome) != nil
    guard missedOutsideStop || Self.isCandidate(outcome) else { return }
    guard dataLossDisclosureScheduled == false else {
      log("card not offered: another disclosure follows this dictation")
      return
    }
    guard pending == nil, current == nil else {
      log("card not offered: one is already pending or shown")
      return
    }
    guard let takeID = UUID(uuidString: outcome.takeID) else {
      // No card without its join key: a card row must name its take.
      log("card not offered: take id is not a UUID")
      return
    }
    var card: Card
    if missedOutsideStop {
      guard let ticket = monitor.outsideStopNoticeTicket(for: outcome) else {
        log("outside-stop notice not offered: not earned, already shown, or no longer applies")
        return
      }
      let stop = ticket.stop
      card = Card(
        takeID: takeID, ticket: .outsideStop(ticket),
        subject: PolishSetupPromptSubject(
          problem: .localEngineStoppedOutside(stop.provider, stop), provider: stop.provider),
        model: PolishSetupCardModel(outsideStop: stop, variant: ticket.variant))
    } else {
      // The ticket and subject are read AFTER ingestion, so a take that started with no episode
      // (an unknown key presence its own read resolved) can raise the episode's card.
      guard let ticket = monitor.cardTicket(), let subject = monitor.promptSubject else {
        log("card not offered: not eligible (answered, spent, or nothing to show)")
        return
      }
      // #1454: an Apple card describes the take's own confirmed tag; a report that moved between
      // reasons since ingestion (not ready to unavailable) raises nothing.
      if let tag = subject.problem.appleCardTag, outcome.setupProblem != tag {
        log("card not offered: the Apple Intelligence reason changed since this take")
        return
      }
      card = Card(
        takeID: takeID, ticket: .setup(ticket), subject: subject,
        model: PolishSetupCardModel(
          problem: subject.problem, egOneSize: subject.egOneSize, osMajor: osMajor))
    }
    if let sentence = translation?.sentence {
      card = Card(
        takeID: card.takeID, ticket: card.ticket, subject: card.subject,
        model: card.model.addingTranslationSentence(sentence))
    }
    declined = false
    attempts &+= 1
    let attempt = attempts
    var settledSynchronously = false
    let dismissAnswer: Answer = card.model.variant == nil ? .notNow : .ok
    // #1454: an Apple card's primary opens System Settings when it has a secondary (macOS 26
    // switched off), else it picks another model; the secondary always picks another model.
    let primaryAnswer: Answer
    if card.model.secondaryLabel != nil {
      primaryAnswer = .openSystemSettings
    } else if card.model.variant != nil || card.subject.problem.appleCardTag != nil {
      primaryAnswer = .chooseEngine
    } else {
      primaryAnswer = .finishSetup
    }
    let admitted = overlay.present(
      .polishSetupCard(
        model: card.model,
        onFinishSetup: { [weak self] in self?.answer(primaryAnswer, attempt: attempt) },
        onNotNow: { [weak self] in self?.answer(dismissAnswer, attempt: attempt) },
        onChooseModel: { [weak self] in self?.answer(.chooseEngine, attempt: attempt) }),
      onResult: { [weak self] result in
        // One result per request: a repeated answer from the host settles nothing again.
        guard settledSynchronously == false else { return }
        settledSynchronously = true
        self?.settle(result, attempt: attempt, card: card, translation: translation)
      })
    if !settledSynchronously {
      pending = (attempt, card, admitted, translation)
      log("card admitted, waiting for its first render")
    }
  }

  private func settle(
    _ result: PillPresentationResult, attempt: UInt64, card: Card,
    translation: SetupCardTranslationNotice?
  ) {
    // Only the newest attempt clears the pending slot; an older result settles nothing else.
    if pending?.attempt == attempt { pending = nil }
    guard attempt == attempts else {
      // A cancelled attempt that still reached the screen is removed, never left unowned. Its
      // held translation warning was written when it was cancelled.
      if case .presented(let receipt) = result { overlay.dismissIfCurrent(receipt) }
      return
    }
    guard case .presented(let receipt) = result else {
      log("card refused by the overlay; the allowance is kept")
      translation?.showFallbackWarning()
      return
    }
    // Spend only while the ticket is live: a card drawn after its episode ended is withdrawn.
    guard spend(card.ticket) else {
      overlay.dismissIfCurrent(receipt)
      log("card withdrawn at first render: its episode no longer applies")
      translation?.showFallbackWarning()
      return
    }
    current = (attempt, card, receipt, translation)
    monitor.recordPrompt(
      .card, .shown, subject: card.subject, takeID: card.takeID, variant: card.model.variant)
    log("card shown")
  }

  // MARK: - Answers

  private func answer(_ answer: Answer, attempt: UInt64) {
    // Bound to the card that drew the button, still on screen, and acted on at most once.
    reconcile()
    guard let shown = current, shown.attempt == attempt else { return }
    // Each card answers only with its own buttons: a notice has no setup action, and only the
    // repeat notice has Choose engine.
    let reported: PolishSetupPromptEvent.Action
    switch (answer, shown.card.ticket) {
    case (.finishSetup, .setup): reported = .finishSetup
    case (.notNow, .setup): reported = .notNow
    case (.ok, .outsideStop): reported = .ok
    case (.chooseEngine, .outsideStop(let notice)) where notice.variant == .escalated:
      reported = .chooseEngine
    case (.chooseEngine, .setup) where shown.card.subject.problem.appleCardTag != nil:
      reported = .chooseEngine
    case (.openSystemSettings, .setup) where shown.card.model.secondaryLabel != nil:
      reported = .openSystemSettings
    case (.finishSetup, .outsideStop), (.notNow, .outsideStop), (.ok, .setup),
      (.chooseEngine, .setup), (.chooseEngine, .outsideStop), (.openSystemSettings, .setup),
      (.openSystemSettings, .outsideStop):
      return
    }
    current = nil
    overlay.dismissIfCurrent(shown.receipt)
    monitor.recordPrompt(
      .card, reported, subject: shown.card.subject, takeID: shown.card.takeID,
      variant: shown.card.model.variant)
    switch shown.card.ticket {
    case .setup(let ticket):
      switch answer {
      case .finishSetup:
        openAIPolish(shown.card.subject.problem.opensModelMenu)
      case .chooseEngine:
        openAIPolish(false)
      case .openSystemSettings:
        openSystemSettings()
      case .notNow, .ok:
        // Only the card, only for the episode it showed.
        monitor.acknowledge(.card, in: ticket.episode)
      }
    case .outsideStop:
      // The notice was spent when it appeared. Choose engine opens AI Polish, where provider
      // requirements and setup status are shown; OK only closes it.
      if answer == .chooseEngine { openAIPolish(false) }
    }
  }

  private func spend(_ ticket: Card.Ticket) -> Bool {
    switch ticket {
    case .setup(let setup): return monitor.cardPresented(setup)
    case .outsideStop(let notice): return monitor.outsideStopNoticePresented(notice)
    }
  }

  private func stillApplies(_ ticket: Card.Ticket) -> Bool {
    switch ticket {
    case .setup(let setup): return monitor.cardStillApplies(setup)
    case .outsideStop(let notice): return monitor.outsideStopNoticeStillApplies(notice)
    }
  }

  // MARK: - Invalidation

  /// The warning owner's episode state changed (told synchronously): a pending or shown card
  /// whose episode ended, whose eligibility was lost (polish off, onboarding reset, a new
  /// provider, model or key, a confirmed repair) leaves now. A card the overlay already
  /// replaced (a recording, another feature) is released without touching the slot.
  func reconcile() {
    guard !reconciling else { return }
    reconciling = true
    defer { reconciling = false }
    if let waiting = pending, !stillApplies(waiting.card.ticket) {
      pending = nil
      attempts &+= 1  // the outstanding result can no longer commit
      if let receipt = waiting.receipt { overlay.dismissIfCurrent(receipt) }
      log("pending card cancelled: its episode no longer applies")
      waiting.translation?.showFallbackWarning()
    }
    if let shown = current {
      if !overlay.isCurrent(shown.receipt) {
        // Seen, then replaced by the overlay: the card was the take's disclosure.
        current = nil
      } else if !stillApplies(shown.card.ticket) {
        current = nil
        overlay.dismissIfCurrent(shown.receipt)
        log("shown card withdrawn: its episode no longer applies")
        shown.translation?.showFallbackWarning()
      }
    }
  }

  /// App teardown or a new recording: no result or button may act after this. #5005: a card
  /// still pending never rendered, so its held translation warning is handed to the warning
  /// slot; a shown card was the take's disclosure. Known limit: when a new recording is what
  /// stops the card, that slot's writer (`DictationLifecycleCoordinator.
  /// schedulePostCompletionWarning`) shows nothing, because no driver is still `.complete`
  /// after its 400 ms wait. That is the same rule that drops any post-completion warning when
  /// the next take starts quickly; this call does not make the warning visible in that case.
  func stop() {
    attempts &+= 1
    let waiting = pending
    if let receipt = waiting?.receipt { overlay.dismissIfCurrent(receipt) }
    if let shown = current { overlay.dismissIfCurrent(shown.receipt) }
    pending = nil
    current = nil
    waiting?.translation?.showFallbackWarning()
  }

  #if DEBUG
    var isPendingForTesting: Bool { pending != nil }
    var isShowingForTesting: Bool { current != nil }
  #endif

  static func appLog(_ message: String) {
    Task {
      await AppLogger.shared.log(
        "polish setup card: \(message)", level: .info, category: "PolishSetup")
    }
  }
}
