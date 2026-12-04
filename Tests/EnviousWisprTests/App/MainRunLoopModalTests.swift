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

    gate.enqueue(.unavailable, eligibility: eligibility)
    gate.enqueue(.moveToApplications, eligibility: eligibility)
    await Task.yield()
    #expect(presented.isEmpty)
    #expect(MainRunLoopModal.isActive == false)

    // Delivering claimed shares on start cancels only a pending .moveToApplications notice.
    gate.cancelPending(.unavailable)
    gate.cancelPending(.moveToApplications)
    await Task.yield()
    #expect(presented.isEmpty)

    // Re-queue .unavailable before normal startup finishes; transitioning to started keeps .unavailable visible.
    gate.enqueue(.unavailable, eligibility: eligibility)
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
}
