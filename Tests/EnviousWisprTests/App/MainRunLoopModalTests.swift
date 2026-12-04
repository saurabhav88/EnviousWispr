import AppKit
import Testing
import os

@testable import EnviousWisprAppKit

private final class ModalTestPanel: NSPanel {}

@MainActor
@Suite(.tags(.productOutcome), .serialized)
struct MainRunLoopModalTests {
  init() {
    _ = NSApplication.shared
  }

  private static func pumpUntil(
    mode _: RunLoop.Mode, timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool
  ) async {
    // deadline-fallback: stop polling if condition never becomes true
    let end = Date().addingTimeInterval(timeout)
    while !condition(), Date() < end {
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test("single-flight runPanel refuses active overlaps and runs once clear")
  func singleFlightRefusalAndSequentialReuse() async {
    let stopTimer = Timer(timeInterval: 0.2, repeats: true) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(stopTimer, forMode: .modalPanel)
    RunLoop.main.add(stopTimer, forMode: .default)
    defer { stopTimer.invalidate() }

    var openOverlapRefused = false
    var builtOverlap = false
    let modalTask = Task { @MainActor in
      await MainRunLoopModal.runWindowModal {
        let panel = ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true)
        Task { @MainActor in
          let result: Int? = await MainRunLoopModal.runPanel {
            builtOverlap = true
            return (NSSavePanel(), { _ in 3 })
          }
          openOverlapRefused = (result == nil)
          NSApp.stopModal()
        }
        return (panel, { _ in 10 })
      }
    }
    let modalResult = await modalTask.value
    #expect(modalResult == 10)
    #expect(openOverlapRefused == true)
    #expect(builtOverlap == false)
    #expect(MainRunLoopModal.isActive == false)

    // Ineligible runPanel returns nil without calling build().
    var builtIneligible = false
    let ineligibleResult: Int? = await MainRunLoopModal.runPanel(isEligible: { false }) {
      builtIneligible = true
      return nil
    }
    #expect(ineligibleResult == nil)
    #expect(builtIneligible == false)
    #expect(MainRunLoopModal.isActive == false)

    // Sequential reuse after prior modal closed invokes build() on RunLoop.main.
    var builtSequential = false
    let sequentialResult: Int? = await MainRunLoopModal.runPanel {
      builtSequential = true
      return nil
    }
    #expect(sequentialResult == nil)
    #expect(builtSequential == true)
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test("waitUntilClosed wakes on Task cancellation without spinning and after modal close")
  func waitUntilClosedCancellationAndRelease() async {
    let stopTimer = Timer(timeInterval: 1.5, repeats: true) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(stopTimer, forMode: .modalPanel)
    RunLoop.main.add(stopTimer, forMode: .default)
    defer { stopTimer.invalidate() }

    let activeTask = Task { @MainActor in
      await MainRunLoopModal.runWindowModal {
        let panel = ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true)
        return (panel, { _ in 1 })
      }
    }
    await Task.yield()
    #expect(MainRunLoopModal.isActive == true)

    let waiter = Task { @MainActor in
      await MainRunLoopModal.waitUntilClosed(reason: "cancelTest")
    }
    await Self.pumpUntil(mode: .default) { MainRunLoopModal.hasWaiter }
    waiter.cancel()
    await waiter.value

    activeTask.cancel()
    NSApp.stopModal()
    await Self.pumpUntil(mode: .default) { !MainRunLoopModal.isActive }
    _ = await activeTask.value
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test("queued runWindowModal skips presenting when eligibility becomes false while waiting")
  func queuedSkipsWhenIneligible() async {
    let stopTimer = Timer(timeInterval: 1.5, repeats: true) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(stopTimer, forMode: .modalPanel)
    RunLoop.main.add(stopTimer, forMode: .default)
    defer { stopTimer.invalidate() }

    var eligible = true
    var built = false
    let blocker = Task { @MainActor in
      await MainRunLoopModal.runWindowModal {
        let panel = ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true)
        return (panel, { _ in 1 })
      }
    }
    await Task.yield()
    let queued = Task { @MainActor in
      await MainRunLoopModal.runWindowModal(queued: true, isEligible: { eligible }) {
        built = true
        return (ModalTestPanel(), { _ in 2 })
      }
    }
    await Self.pumpUntil(mode: .default) { MainRunLoopModal.hasWaiter }
    eligible = false
    blocker.cancel()
    NSApp.stopModal()
    _ = await blocker.value
    let result = await queued.value
    #expect(result == nil)
    #expect(built == false)
  }

  @Test("PreflightShareNoticeGate coalesces pre-offer shares, keeps original messages, and drops when ineligible")
  func preflightShareGateCoalescingAndEligibility() async {
    var eligibility: PreflightShareNoticeGate.Eligibility = .awaitOfferOrProgress
    var presented: [(MainRunLoopModal.AlertPlacement, String)] = []
    let gate = PreflightShareNoticeGate { placement, notice in
      presented.append((placement, notice.messageText))
      return true
    }

    gate.enqueue(.unavailable) { eligibility }
    gate.enqueue(.moveToApplications) { eligibility }
    await Task.yield()
    #expect(presented.isEmpty)
    #expect(MainRunLoopModal.isActive == false)

    eligibility = .eligibleStandalone
    MainRunLoopModal.notifyStateWaiters()
    await Self.pumpUntil(mode: .default) { presented.count == 1 }
    #expect(presented.count == 1)
    #expect(presented.first?.1 == SharedMediaNotice.moveToApplications.messageText)

    gate.enqueue(.unavailable) { eligibility }
    await Self.pumpUntil(mode: .default) { presented.count == 2 }
    #expect(presented.last?.1 == SharedMediaNotice.unavailable.messageText)

    eligibility = .ineligible
    gate.enqueue(.moveToApplications) { eligibility }
    await Task.yield()
    #expect(presented.count == 2)
  }

  @Test("early pre-offer unavailable share nests over active Move card and keeps original message")
  func preflightShareGateNestsOverActiveRelocationOffer() async {
    let eligibility: PreflightShareNoticeGate.Eligibility = .awaitOfferOrProgress
    var presentedPlacements: [(MainRunLoopModal.AlertPlacement, String)] = []
    var observedOfferID: UUID?

    // deadline-fallback: stop modal if nested share never fires
    let fallbackTimer = Timer(timeInterval: 2.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    defer { fallbackTimer.invalidate() }

    let gate = PreflightShareNoticeGate { placement, notice in
      presentedPlacements.append((placement, notice.messageText))
      NSApp.stopModal()
      return true
    }

    // Share arrives BEFORE Move offer presents; must wait rather than displace the Move offer.
    gate.enqueue(.unavailable) { eligibility }
    #expect(MainRunLoopModal.isActive == false)

    let offerResult = await MainRunLoopModal.runWindowModal(role: .relocationOffer) {
      observedOfferID = MainRunLoopModal.activeRelocationOfferID
      return (
        ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true),
        { _ in 42 }
      )
    }

    #expect(offerResult == 42)
    #expect(observedOfferID != nil)
    #expect(presentedPlacements.count == 1)
    #expect(presentedPlacements.first?.1 == SharedMediaNotice.unavailable.messageText)
    if case .nestedOverRelocationOffer(let nestedOfferID, _) = presentedPlacements.first?.0 {
      #expect(nestedOfferID == observedOfferID)
    } else {
      Issue.record("expected nestedOverRelocationOffer placement")
    }
    #expect(MainRunLoopModal.isActive == false)
  }
}
