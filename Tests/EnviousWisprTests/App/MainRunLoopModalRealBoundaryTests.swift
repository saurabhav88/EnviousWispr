import AppKit
import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5194 / #4825: Real AppKit modal responsiveness boundary (`NSApp.runModal(for:)`).
///
/// Proves on `origin/main` (parent RED) that `CenteredRelocationPresenter.showFailure` freezes
/// `DispatchQueue.main` and `@MainActor` tasks past the 2.0 s AppHang timeout while open, and
/// passes after migrating onto `MainRunLoopModal`.
@MainActor
@Suite(.tags(.productOutcome, .realBoundary), .realBoundaryRun, .serialized)
struct MainRunLoopModalRealBoundaryTests {
  init() {
    _ = NSApplication.shared
  }

  nonisolated private static var appKitAvailable: Bool {
    NSClassFromString("NSApplication") != nil
  }

  @Test(
    "CenteredRelocationPresenter.showFailure keeps DispatchQueue.main and @MainActor alive across >2.0s open",
    .enabled(if: appKitAvailable))
  func showFailureDoesNotBlockMainQueueOrMainActor() async throws {
    try await assertHeartbeatsDuringModal { presenter in
      await presenter.showFailure(.nothingMoved(.diskFull))
    }
  }

  @Test(
    "CenteredRelocationPresenter.present keeps DispatchQueue.main and @MainActor alive across >2.0s open",
    .enabled(if: appKitAvailable))
  func presentMoveOfferDoesNotBlockMainQueueOrMainActor() async throws {
    try await assertHeartbeatsDuringModal { presenter in
      _ = await presenter.present()
    }
  }

  private func assertHeartbeatsDuringModal(
    _ runModal: @escaping @MainActor (CenteredRelocationPresenter) async -> Void
  ) async throws {
    let effects = RecordingDesktopPresentationEffects()
    let presenter = CenteredRelocationPresenter(application: effects, panels: effects)

    final class HeartbeatBox: @unchecked Sendable {
      var closedAt: TimeInterval?
    }
    let box = HeartbeatBox()
    var mainQueueTimes: [TimeInterval] = []
    var mainActorTimes: [TimeInterval] = []
    let start = ProcessInfo.processInfo.systemUptime

    let queueTimer = DispatchSource.makeTimerSource(queue: .main)
    queueTimer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
    queueTimer.setEventHandler {
      if box.closedAt == nil {
        mainQueueTimes.append(ProcessInfo.processInfo.systemUptime - start)
      }
    }
    queueTimer.resume()
    defer { queueTimer.cancel() }

    let actorTask = Task { @MainActor in
      while !Task.isCancelled && box.closedAt == nil {
        try? await Task.sleep(for: .milliseconds(250))
        if box.closedAt == nil {
          mainActorTimes.append(ProcessInfo.processInfo.systemUptime - start)
        }
      }
    }
    defer { actorTask.cancel() }

    let dismissTimer = Timer(timeInterval: 2.3, repeats: false) { _ in
      MainActor.assumeIsolated {
        box.closedAt = ProcessInfo.processInfo.systemUptime - start
        NSApp.stopModal()
      }
    }
    RunLoop.main.add(dismissTimer, forMode: .modalPanel)
    RunLoop.main.add(dismissTimer, forMode: .default)
    defer { dismissTimer.invalidate() }

    let presentationTask = Task { @MainActor in
      await runModal(presenter)
    }
    await presentationTask.value
    if box.closedAt == nil {
      box.closedAt = ProcessInfo.processInfo.systemUptime - start
    }

    let openDuration = try #require(box.closedAt)
    #expect(openDuration >= 2.0, "modal closed too early (\(openDuration)s) to cross 2.0s AppHang bound")
    #expect(mainQueueTimes.count >= 4, "expected >=4 DispatchQueue.main ticks while open, got \(mainQueueTimes.count)")
    #expect(mainActorTimes.count >= 4, "expected >=4 @MainActor ticks while open, got \(mainActorTimes.count)")
  }
}
