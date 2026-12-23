import Foundation
import Observation

/// Decides when the card under the menu bar icon says that a file is ready or needs attention
/// (#5613). It hears how a run ended, asks whether the person is looking at the page, and owns
/// the card's lifetime. The panel draws it, and may keep it waiting behind a meeting card.
@MainActor
@Observable
final class FileImportFinishedCard {
  /// How long the card stays after it was first drawn, as "Your notes are ready" does.
  nonisolated static let lifetimeSeconds: TimeInterval = 60

  struct Notice: Equatable {
    let fileName: String
    let end: FileImportCoordinator.RunEnd
  }

  /// What the card and the menu bar menu say.
  nonisolated static func title(_ end: FileImportCoordinator.RunEnd) -> LocalizedStringResource {
    switch end {
    case .ready:
      LocalizedStringResource(
        "Your transcript is ready",
        comment:
          "Card under the menu bar icon, and the heading of the last step of Transcribe a File: the file's words are done."
      )
    case .needsAttention:
      LocalizedStringResource(
        "Your file needs attention",
        comment:
          "Card under the menu bar icon: a file being transcribed stopped on a problem the person has to look at."
      )
    }
  }

  /// The end the person has not answered yet, drawn or still waiting. The menu bar menu offers
  /// the same Open while this is set.
  private(set) var notice: Notice?

  /// The running lifetime: nil until the card is first drawn.
  @ObservationIgnored private(set) var expiry: Task<Void, Never>?
  @ObservationIgnored private let seat: any FileImportCardSeat
  @ObservationIgnored private let isLookingAtPage: @MainActor () -> Bool
  @ObservationIgnored private let open: @MainActor () -> Void
  @ObservationIgnored private let note: @MainActor (FileImportJourney.FinishedCard) -> Void
  @ObservationIgnored private let clock: any Clock<Duration>

  init(
    seat: any FileImportCardSeat,
    isLookingAtPage: @escaping @MainActor () -> Bool,
    open: @escaping @MainActor () -> Void,
    note: @escaping @MainActor (FileImportJourney.FinishedCard) -> Void,
    clock: any Clock<Duration> = ContinuousClock()
  ) {
    self.seat = seat
    self.isLookingAtPage = isLookingAtPage
    self.open = open
    self.note = note
    self.clock = clock
    seat.onDrawn = { [weak self] in self?.cardDrawn() }
  }

  func handle(_ runNotice: FileImportCoordinator.RunNotice) {
    switch runNotice {
    case .superseded:
      dismiss()
    case .ended(let end, let fileName):
      dismiss()
      // On the page the person sees the end for themselves.
      guard !isLookingAtPage() else { return }
      notice = Notice(fileName: fileName, end: end)
      let content: CallPromptContent =
        switch end {
        case .ready: .fileReady(name: fileName)
        case .needsAttention: .fileNeedsAttention(name: fileName)
        }
      seat.show(
        content,
        actions: CallPromptActions(
          open: { [weak self] in self?.openFile() },
          dismiss: { [weak self] in self?.dismiss() }))
    }
  }

  /// The page, its window or the app came forward. Once the person is looking at the page there
  /// is nothing left to tell them.
  func pageReached() {
    if isLookingAtPage() { dismiss() }
  }

  /// Open, from the card or from the menu bar menu.
  func openFile() {
    guard notice != nil else { return }
    note(.opened)
    dismiss()
    open()
  }

  private func dismiss() {
    expiry?.cancel()
    expiry = nil
    guard notice != nil else { return }
    notice = nil
    seat.hide()
  }

  /// A card can be drawn again after a meeting card covered it; only the first time counts.
  private func cardDrawn() {
    guard notice != nil, expiry == nil else { return }
    note(.shown)
    expiry = clock.expiring(after: .seconds(Self.lifetimeSeconds)) { [weak self] in
      self?.dismiss()
    }
  }
}

extension Clock where Duration == Swift.Duration {
  /// A wait whose end is taken now, not when its task first runs: the card's minute counts from
  /// the draw.
  fileprivate func expiring(
    after duration: Duration, _ expire: @escaping @MainActor @Sendable () -> Void
  ) -> Task<Void, Never> {
    let deadline = now.advanced(by: duration)
    return Task { @MainActor in
      try? await self.sleep(until: deadline, tolerance: nil)
      guard !Task.isCancelled else { return }
      expire()
    }
  }
}
