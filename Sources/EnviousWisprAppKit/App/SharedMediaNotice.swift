import AppKit

/// The receiver owns failures after macOS has delivered the share.
package enum SharedMediaNotice: Equatable, Sendable {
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

  private var pendingNotices: [SharedMediaNotice] = []
  private var inFlightNotice: SharedMediaNotice?
  private var drainTask: Task<Void, Never>?
  private var drainToken: UUID?
  private var onWillPresent: (@MainActor (SharedMediaNotice) -> Void)?
  private let presentAlert: @MainActor (MainRunLoopModal.AlertPlacement, SharedMediaNotice) async -> Bool

  package convenience init() {
    self.init(presentAlert: nil)
  }

  init(
    presentAlert: (@MainActor (MainRunLoopModal.AlertPlacement, SharedMediaNotice) async -> Bool)?
  ) {
    if let presentAlert {
      self.presentAlert = presentAlert
    } else {
      var weakSelfBox: WeakGateRef?
      let box = WeakGateRef()
      weakSelfBox = box
      self.presentAlert = { placement, notice in
        await MainRunLoopModal.runAlert(placement: placement) {
          weakSelfBox?.gate?.onWillPresent?(notice)
          return notice.makeAlert()
        }
      }
      box.gate = self
    }
  }

  private final class WeakGateRef {
    weak var gate: PreflightShareNoticeGate?
  }

  package func setWillPresent(_ handler: @escaping @MainActor (SharedMediaNotice) -> Void) {
    onWillPresent = handler
  }

  package func enqueue(
    _ notice: SharedMediaNotice,
    eligibility: @escaping @MainActor (SharedMediaNotice) -> Eligibility
  ) {
    guard eligibility(notice) != .ineligible else { return }
    if !pendingNotices.contains(notice) {
      pendingNotices.append(notice)
    }
    guard drainTask == nil else { return }
    let token = UUID()
    drainToken = token
    drainTask = Task { @MainActor [weak self] in
      await self?.drain(token: token, eligibility: eligibility)
    }
  }

  package func cancel() {
    pendingNotices.removeAll()
    inFlightNotice = nil
    drainToken = nil
    drainTask?.cancel()
    drainTask = nil
  }

  /// Cancels only queued (not-yet-presented) notices matching `notice`. Does not cancel an
  /// unrelated in-flight alert that is already awaiting its presentation turn.
  package func cancelPending(_ notice: SharedMediaNotice) {
    pendingNotices.removeAll { $0 == notice }
    if pendingNotices.isEmpty, inFlightNotice == nil || inFlightNotice == notice {
      cancel()
    }
  }

  private func drain(
    token: UUID,
    eligibility: @escaping @MainActor (SharedMediaNotice) -> Eligibility
  ) async {
    defer {
      if drainToken == token {
        drainToken = nil
        drainTask = nil
        inFlightNotice = nil
        pendingNotices.removeAll()
      }
    }
    while !Task.isCancelled {
      pendingNotices.removeAll { eligibility($0) == .ineligible }
      guard let current = pendingNotices.first else { return }
      switch eligibility(current) {
      case .ineligible:
        continue
      case .awaitOfferOrProgress:
        guard let offerID = MainRunLoopModal.activeRelocationOfferID else {
          await MainRunLoopModal.waitForStateChange()
          continue
        }
        let notice = pendingNotices.removeFirst()
        inFlightNotice = notice
        let shown = await presentAlert(
          .nestedOverRelocationOffer(
            offerID: offerID,
            isEligible: { eligibility(notice) == .awaitOfferOrProgress }
          ),
          notice
        )
        inFlightNotice = nil
        if !shown, !pendingNotices.contains(notice) {
          await requeueAndWaitIfNeeded(notice, eligibility: eligibility)
          continue
        }
        if pendingNotices.isEmpty { return }

      case .eligibleStandalone:
        guard !MainRunLoopModal.isActive else {
          await MainRunLoopModal.waitForStateChange()
          continue
        }
        let notice = pendingNotices.removeFirst()
        inFlightNotice = notice
        let shown = await presentAlert(
          .queued(
            reason: "preflightShareNotice",
            isEligible: { eligibility(notice) == .eligibleStandalone }
          ),
          notice
        )
        inFlightNotice = nil
        if !shown, !pendingNotices.contains(notice) {
          await requeueAndWaitIfNeeded(notice, eligibility: eligibility)
          continue
        }
        if pendingNotices.isEmpty { return }
      }
    }
  }

  private func requeueAndWaitIfNeeded(
    _ notice: SharedMediaNotice,
    eligibility: @MainActor (SharedMediaNotice) -> Eligibility
  ) async {
    let next = eligibility(notice)
    guard next != .ineligible else { return }
    pendingNotices.insert(notice, at: 0)
    let readyNow: Bool =
      switch next {
      case .ineligible: false
      case .awaitOfferOrProgress: MainRunLoopModal.activeRelocationOfferID != nil
      case .eligibleStandalone: !MainRunLoopModal.isActive
      }
    if readyNow {
      await Task.yield()
    } else {
      await MainRunLoopModal.waitForStateChange()
    }
  }
}
