import AppKit
import Testing

@testable import EnviousWisprAppKit

@MainActor
@Suite(.tags(.productOutcome), .serialized)
struct MainRunLoopModalTests {
  init() {
    _ = NSApplication.shared
  }

  private static func waitUntil(
    timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool
  ) async {
    // deadline-fallback: stop polling if condition never becomes true
    let end = Date().addingTimeInterval(timeout)
    while !condition(), Date() < end {
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test("runPanel and nested runAlert return early when ineligible or no offer is presented")
  func fastPathGuardsLeaveModalIdle() async {
    #expect(MainRunLoopModal.isActive == false)

    var builtIneligible = false
    let ineligibleResult: Int? = await MainRunLoopModal.runPanel(isEligible: { false }) {
      builtIneligible = true
      return nil
    }
    #expect(ineligibleResult == nil)
    #expect(builtIneligible == false)
    #expect(MainRunLoopModal.isActive == false)

    var builtSequential = false
    let nilResult: Int? = await MainRunLoopModal.runPanel {
      builtSequential = true
      return nil
    }
    #expect(nilResult == nil)
    #expect(builtSequential == true)
    #expect(MainRunLoopModal.isActive == false)

    var builtNested = false
    let nestedShown = await MainRunLoopModal.runAlert(
      placement: .nestedOverRelocationOffer(offerID: UUID())
    ) {
      builtNested = true
      return NSAlert()
    }
    #expect(nestedShown == false)
    #expect(builtNested == false)

    await MainRunLoopModal.waitUntilClosed(reason: "idleCheck")
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test("PreflightShareNoticeGate coalesces pre-offer shares, respects cancelPending, and updates per-notice eligibility")
  func preflightShareGateCoalescingAndEligibility() async {
    var phaseStarted = false
    var allowStandalone = false
    var presented: [(MainRunLoopModal.AlertPlacement, String)] = []
    let gate = PreflightShareNoticeGate { placement, notice in
      presented.append((placement, notice.messageText))
      return true
    }

    let eligibility: @MainActor (SharedMediaNotice) -> PreflightShareNoticeGate.Eligibility = { notice in
      if phaseStarted {
        return notice == .unavailable ? .eligibleStandalone : .ineligible
      }
      return allowStandalone ? .eligibleStandalone : .awaitOfferOrProgress
    }

    // Earlier .unavailable is NOT erased when a later valid share arrives and cancels .moveToApplications on start.
    gate.enqueue(.unavailable, eligibility: eligibility)
    gate.enqueue(.moveToApplications, eligibility: eligibility)
    await Task.yield()
    #expect(presented.isEmpty)
    #expect(MainRunLoopModal.isActive == false)

    gate.cancelPending(.moveToApplications)
    await Task.yield()
    #expect(presented.isEmpty)

    phaseStarted = true
    MainRunLoopModal.notifyStateWaiters()
    await Self.waitUntil { presented.count == 1 }
    #expect(presented.count == 1)
    #expect(presented.first?.1 == SharedMediaNotice.unavailable.messageText)

    // Standalone .moveToApplications shows while waiting + standalone, but drops once started.
    phaseStarted = false
    allowStandalone = true
    gate.enqueue(.moveToApplications, eligibility: eligibility)
    await Self.waitUntil { presented.count == 2 }
    #expect(presented.last?.1 == SharedMediaNotice.moveToApplications.messageText)

    phaseStarted = true
    gate.enqueue(.moveToApplications, eligibility: eligibility)
    await Task.yield()
    #expect(presented.count == 2)
  }

  @Test("re-queued standalone notice retries without parking when eligibility already shifted before presentAlert returns false")
  func requeuedNoticeRetriesWhenEligibleBeforeWait() async {
    var eligibility: PreflightShareNoticeGate.Eligibility = .eligibleStandalone
    var calls: [MainRunLoopModal.AlertPlacement] = []
    var firstAttempt = true

    let gate = PreflightShareNoticeGate { placement, _ in
      calls.append(placement)
      if firstAttempt {
        firstAttempt = false
        // Simulate presentAlert returning false after modal/eligibility already settled standalone.
        eligibility = .eligibleStandalone
        return false
      }
      return true
    }

    gate.enqueue(.unavailable) { _ in eligibility }
    await Self.waitUntil { calls.count == 2 }
    #expect(calls.count == 2)
  }

  @Test("cancelPending(.moveToApplications) keeps an active .unavailable alert alive")
  func cancelPendingDoesNotCancelActiveUnrelatedNotice() async {
    var unavailableStarted = false
    var unavailableFinished = false
    var unavailableCancelled = false
    var resumeUnavailable: CheckedContinuation<Void, Never>?

    let gate = PreflightShareNoticeGate { _, notice in
      if notice == .unavailable {
        unavailableStarted = true
        await withCheckedContinuation { cont in
          resumeUnavailable = cont
        }
        unavailableCancelled = Task.isCancelled
        unavailableFinished = true
      }
      return true
    }

    gate.enqueue(.unavailable) { _ in .eligibleStandalone }
    await Self.waitUntil { unavailableStarted && resumeUnavailable != nil }
    gate.enqueue(.moveToApplications) { _ in .eligibleStandalone }

    // Cancelling the queued .moveToApplications notice while .unavailable is awaiting turn
    // must keep .unavailable's drain task alive.
    gate.cancelPending(.moveToApplications)
    await Task.yield()
    resumeUnavailable?.resume()
    await Self.waitUntil { unavailableFinished }
    #expect(unavailableFinished == true)
    #expect(unavailableCancelled == false)
  }
}
