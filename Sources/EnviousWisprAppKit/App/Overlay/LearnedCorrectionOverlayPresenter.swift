import Foundation

// MARK: - The Undo pill's presenter adapter (#996, 2026-09-21 plan §3.1 step 9)
//
// The one object that speaks both vocabularies: `LearnedCorrectionPresenting`
// on the coordinator's side (show, showUndone, showError, showUndoError,
// close) and the director's typed pill boundary on the overlay's side
// (present, resolve, close). It keeps only the admitted presentation
// identities needed for same-identity result morphs; vocabulary and Undo
// state remain owned by the coordinator, and the reducer's `PresentationID`
// gates every morph.
//
// Callback order, per learned word:
//   present(request, onResult)          the coordinator has recorded the Undo
//   │  isStillWanted()                  read by the director immediately before the
//   │                                   pill is committed: a newer learn that replaced
//   │                                   the record rolls this offer back unrendered
//   ├─ .notPresented, place taken       the offer waits and is made again when the place is
//   │                                   free (#5708); a newer learn replaces a waiting offer
//   ├─ .notPresented otherwise          coordinator.pillEnded(pillID)
//   └─ .presented(receipt)              coordinator.pillAdmitted(pillID) (learn_undo_shown)
//   deliver(.undoLearnedCorrection)     → coordinator.claimUndo(pillID:), then performUndo(record:pillID:)
//   effect correctionLearnedEnded       → coordinator.pillEnded(pillID)
//   showUndone / showUndoError          → director.resolveLearnedCorrection (same identity)
//   close                               → director.closeLearnedCorrection (id-gated)

/// What the adapter needs from the overlay. `OverlayDirector` conforms; tests
/// supply a fake that records requests and answers `onResult` on demand.
@MainActor
protocol LearnedCorrectionOverlayHosting: AnyObject {
  /// False while a recording, its processing or any other pill holds the place.
  var learnedPillMayShow: Bool { get }
  @discardableResult
  func present(
    _ request: PillRequest, onResult: @escaping (PillPresentationResult) -> Void
  ) -> PillReceipt?
  func resolveLearnedCorrection(
    pillID: UUID, presentation: PresentationID, phase: LearnedCorrectionPillModel.Phase)
  func closeLearnedCorrection(pillID: UUID)
}

extension OverlayDirector: LearnedCorrectionOverlayHosting {}

@MainActor
final class LearnedCorrectionOverlayPresenter: LearnedCorrectionPresenting {
  private let host: any LearnedCorrectionOverlayHosting
  /// Strong on purpose: the coordinator holds its presenter weakly, so the
  /// composition root retains this adapter and this adapter retains the
  /// coordinator; there is no cycle.
  private let coordinator: LearnedCorrectionCoordinator
  /// The presentation identity of the pill this adapter last saw admitted,
  /// by pill id, so a result morph names the right `PresentationID` and a
  /// stale result (for a pill that was replaced) names nothing current.
  private var presentations: [UUID: PresentationID] = [:]
  /// An offer that waits for its place (#5708). A fix is often accepted only when the next
  /// recording starts, so the recording pill is already there.
  private var waiting: Task<Void, Never>?
  private let wait: @MainActor (Duration) async -> Void
  /// How often a waiting offer looks. The place must be free two times in a row: a warning about
  /// the same dictation can take it 0.4 s after the dictation completes.
  static let retryTime = Duration.seconds(1)

  /// The last Undo the pill started, kept so a test can wait for it.
  private var undoInFlight: Task<Void, Never>?

  // Not DEBUG-only, so the Release test lane compiles the tests that use it.
  func awaitUndoForTesting() async {
    await undoInFlight?.value
  }

  init(
    host: any LearnedCorrectionOverlayHosting, coordinator: LearnedCorrectionCoordinator,
    wait: @escaping @MainActor (Duration) async -> Void = { try? await Task.sleep(for: $0) }
  ) {
    self.host = host
    self.coordinator = coordinator
    self.wait = wait
  }

  func show(pill: LearnedCorrectionPillModel) {
    waiting?.cancel()
    waiting = nil
    offer(pill)
  }

  private func offerWhenFree(_ pill: LearnedCorrectionPillModel) {
    waiting = Task { [weak self, wait] in
      var wasFree = false
      while true {
        await wait(Self.retryTime)
        guard !Task.isCancelled, let self else { return }
        guard self.coordinator.offerIsCurrent(pillID: pill.id) else {
          self.coordinator.pillEnded(pillID: pill.id)
          return
        }
        let isFree = self.host.learnedPillMayShow
        if isFree, wasFree { return self.offer(pill) }
        wasFree = isFree
      }
    }
  }

  private func offer(_ pill: LearnedCorrectionPillModel) {
    let coordinator = self.coordinator
    let request = PillRequest.correctionLearned(
      model: pill,
      // Read by the director at the last moment before the pill is drawn: a
      // record a newer learn replaced is not offered.
      isStillWanted: { coordinator.offerIsCurrent(pillID: pill.id) },
      // The Undo claims its record SYNCHRONOUSLY at the click (the director delivers this action
      // before it renders the Pending morph), then a retained task runs the write as one
      // dictionary command that may finish after the pill is gone. No record to claim: the
      // coordinator has already closed this pill and there is nothing to write.
      onUndo: { [weak self] in
        guard let record = coordinator.claimUndo(pillID: pill.id) else { return }
        let undo = Task { _ = await coordinator.performUndo(record: record, pillID: pill.id) }
        self?.undoInFlight = undo
      },
      onEnded: { [weak self] in
        self?.presentations.removeValue(forKey: pill.id)
        coordinator.pillEnded(pillID: pill.id)
      })
    host.present(request) { [weak self] result in
      guard case .presented(let receipt) = result else {
        // A free place means that the overlay could not draw the pill: asking again would not help.
        if let self, !self.host.learnedPillMayShow, coordinator.offerIsCurrent(pillID: pill.id) {
          self.offerWhenFree(pill)
        } else {
          coordinator.pillEnded(pillID: pill.id)
        }
        return
      }
      self?.presentations[pill.id] = receipt.presentationID
      coordinator.pillAdmitted(pillID: pill.id)
    }
  }

  func showUndone(pillID: UUID) {
    guard let presentation = presentations.removeValue(forKey: pillID) else { return }
    host.resolveLearnedCorrection(pillID: pillID, presentation: presentation, phase: .undone)
  }

  func showUndoError(_ error: LearnedCorrectionUndoError) {
    guard let presentation = presentations.removeValue(forKey: error.pillID) else { return }
    host.resolveLearnedCorrection(pillID: error.pillID, presentation: presentation, phase: .undoError)
  }

  /// Known limit (second-pass review 2026-09-22): the notice is a feature
  /// request, so a recording or a pipeline notice on screen at that moment
  /// refuses it and the refusal is not queued; the failure is still counted
  /// (`learn_save_failed`) and nothing was written. A queued notice would
  /// need the director to hold state for a pill that is not on screen, which
  /// the overlay contract does not do for any other feature.
  func showError(_ error: LearnedCorrectionSaveError) {
    host.present(.correctionLearnedSaveError(error)) { _ in }
  }

  func close(pillID: UUID) {
    presentations.removeValue(forKey: pillID)
    host.closeLearnedCorrection(pillID: pillID)
  }
}
