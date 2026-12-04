import AppKit

/// The receiver owns failures after macOS has delivered the share.
package enum SharedMediaNotice: Sendable {
  case unavailable
  case finishSetup
  case moveToApplications
  case importInUse

  @MainActor package var messageText: String {
    switch self {
    case .unavailable:
      return String(localized: "EnviousWispr couldn’t open this recording. Try sharing it again.")
    case .finishSetup:
      return String(localized: "Finish setting up EnviousWispr, then share the file again.")
    case .moveToApplications:
      return String(localized: "Open EnviousWispr from Applications, then share the file again.")
    case .importInUse:
      return String(localized: "Finish or clear the current import, then share the file again.")
    }
  }

  @MainActor package func makeAlert() -> NSAlert {
    let alert = NSAlert()
    alert.messageText = String(localized: "Transcribe a File")
    alert.informativeText = messageText
    return alert
  }

  @MainActor package func present() {
    if case .moveToApplications = self {
      // Preflight share refusals should route through `PreflightShareNoticeGate`; if called
      // standalone outside the gate, run queued off the main queue without dropping.
      Task { @MainActor in
        await MainRunLoopModal.runAlert(placement: .queued(reason: "sharedMediaNotice")) {
          makeAlert()
        }
      }
    } else if let window = NSApp.keyWindow {
      makeAlert().beginSheetModal(for: window)
    } else {
      Task { @MainActor in
        await MainRunLoopModal.runAlert(placement: .queued(reason: "sharedMediaNotice")) {
          makeAlert()
        }
      }
    }
  }
}

/// Coalesces preflight file-share notices so an early share never displaces a due Move offer,
/// nests only over the matching presented Move card, and drops once startup or handoff finishes.
@MainActor
package final class PreflightShareNoticeGate {
  package enum Eligibility: Equatable, Sendable {
    /// App started normally, handoff committed, or process terminating.
    case ineligible
    /// Move offer is due or active (not yet resolved).
    case awaitOfferOrProgress
    /// Offer resolved without starting/committing (e.g. Move in progress, phase still `.waiting`).
    case eligibleStandalone
  }

  private var pendingNotice: SharedMediaNotice?
  private var drainTask: Task<Void, Never>?
  private let presentAlert: @MainActor (MainRunLoopModal.AlertPlacement, SharedMediaNotice) async -> Bool

  package convenience init() {
    self.init { placement, notice in
      await MainRunLoopModal.runAlert(placement: placement) { notice.makeAlert() }
    }
  }

  init(
    presentAlert: @escaping @MainActor (MainRunLoopModal.AlertPlacement, SharedMediaNotice) async -> Bool
  ) {
    self.presentAlert = presentAlert
  }

  package func enqueue(
    _ notice: SharedMediaNotice,
    eligibility: @escaping @MainActor () -> Eligibility
  ) {
    guard eligibility() != .ineligible else { return }
    pendingNotice = notice
    guard drainTask == nil else { return }
    drainTask = Task { @MainActor [weak self] in
      await self?.drain(eligibility: eligibility)
    }
  }

  package func cancel() {
    pendingNotice = nil
    drainTask?.cancel()
    drainTask = nil
  }

  private func drain(eligibility: @escaping @MainActor () -> Eligibility) async {
    defer {
      drainTask = nil
      pendingNotice = nil
    }
    while !Task.isCancelled {
      switch eligibility() {
      case .ineligible:
        return
      case .awaitOfferOrProgress:
        guard let offerID = MainRunLoopModal.activeRelocationOfferID else {
          await MainRunLoopModal.waitForStateChange()
          continue
        }
        guard let notice = pendingNotice else { return }
        pendingNotice = nil
        let shown = await presentAlert(
          .nestedOverRelocationOffer(
            offerID: offerID,
            isEligible: { eligibility() == .awaitOfferOrProgress }
          ),
          notice
        )
        if !shown, pendingNotice == nil, eligibility() != .ineligible {
          pendingNotice = notice
          await MainRunLoopModal.waitForStateChange()
        }
        if pendingNotice == nil { return }

      case .eligibleStandalone:
        guard !MainRunLoopModal.isActive else {
          await MainRunLoopModal.waitForStateChange()
          continue
        }
        guard let notice = pendingNotice else { return }
        pendingNotice = nil
        let shown = await presentAlert(
          .queued(
            reason: "preflightShareNotice",
            isEligible: { eligibility() == .eligibleStandalone }
          ),
          notice
        )
        if !shown, pendingNotice == nil, eligibility() != .ineligible {
          pendingNotice = notice
          await MainRunLoopModal.waitForStateChange()
        }
        if pendingNotice == nil { return }
      }
    }
  }
}
