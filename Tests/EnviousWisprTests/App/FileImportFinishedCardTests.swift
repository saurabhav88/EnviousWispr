import EnviousWisprAppKitTestSupport
import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

/// #5613: the finished-file card. When these fail, a customer is not told that their file is
/// done, is told while looking at it, or loses the card before they could see it.
@MainActor
@Suite(.tags(.productOutcome))
struct FileImportFinishedCardTests {
  @MainActor
  final class Rig {
    let clock = ManualCardClock()
    let driver = RecordingOverlayPanelDriver()
    lazy var panel = CallPromptPanel(anchor: { nil }, makePanel: { [driver] in driver })
    var looking = false
    private(set) var opens = 0
    private(set) var notes: [FileImportJourney.FinishedCard] = []
    lazy var card = FileImportFinishedCard(
      seat: panel.files,
      isLookingAtPage: { [unowned self] in self.looking },
      open: { [unowned self] in self.opens += 1 },
      note: { [unowned self] in self.notes.append($0) },
      clock: clock)

    func end(_ end: FileImportCoordinator.RunEnd = .ready) {
      card.handle(.ended(end, fileName: "interview.m4a"))
    }
  }

  @Test("no card while the person is looking at the page")
  func lookingAtThePage() {
    let rig = Rig()
    rig.looking = true
    rig.end()
    #expect(rig.card.notice == nil)
    #expect(rig.driver.isVisible == false)
    #expect(rig.notes.isEmpty)
  }

  @Test(
    "away from the page the card says how the file ended, and Open goes to it",
    arguments: [FileImportCoordinator.RunEnd.ready, .needsAttention])
  func openFromTheCard(end: FileImportCoordinator.RunEnd) {
    let rig = Rig()
    rig.end(end)
    let expected: CallPromptContent =
      end == .ready
      ? .fileReady(name: "interview.m4a") : .fileNeedsAttention(name: "interview.m4a")
    #expect(rig.panel.files.content == expected)
    #expect(rig.panel.files.isShowing)
    rig.panel.files.actions.open()
    #expect(rig.opens == 1)
    #expect(rig.notes == [.shown, .opened])
    #expect(rig.card.notice == nil)
    #expect(rig.driver.isVisible == false)
  }

  enum Leaving: CaseIterable {
    case closeButton, reachedThePage, newRun
  }

  @Test(
    "the card goes on its close button, on reaching the page and when a new run starts",
    arguments: Leaving.allCases)
  func leaves(how: Leaving) {
    let rig = Rig()
    rig.end()
    switch how {
    case .closeButton: rig.panel.files.actions.dismiss()
    case .reachedThePage:
      // The page can come up while the person is in another app; that is not seeing it.
      rig.card.pageReached()
      #expect(rig.driver.isVisible)
      rig.looking = true
      rig.card.pageReached()
    case .newRun: rig.card.handle(.superseded)
    }
    #expect(rig.card.notice == nil)
    #expect(rig.driver.isVisible == false)
    #expect(rig.opens == 0)
    #expect(rig.notes == [.shown])
  }

  @Test("a stopped run shows no card")
  func stopGivesNoCard() {
    let rig = Rig()
    rig.card.handle(.superseded)
    #expect(rig.card.notice == nil)
    #expect(rig.driver.isVisible == false)
  }

  @Test("a card behind a meeting card gets its whole minute from the moment it is drawn")
  func minuteStartsWhenDrawn() async {
    let rig = Rig()
    _ = rig.card
    rig.panel.show(.firstTip, actions: CallPromptActions())
    rig.end()
    rig.clock.advance(by: .seconds(100))
    #expect(rig.card.expiry == nil)
    #expect(rig.notes.isEmpty)

    rig.panel.hide()
    #expect(rig.notes == [.shown])
    await rig.clock.waitForSleeper()
    #expect(rig.clock.deadlines == [.seconds(160)])
    let expiry = rig.card.expiry
    rig.clock.advance(by: .seconds(59))
    #expect(rig.panel.files.isShowing)
    rig.clock.advance(by: .seconds(1))
    await expiry?.value
    #expect(rig.card.notice == nil)
    #expect(rig.driver.isVisible == false)
  }
}

/// Time moves only when the test says so.
final class ManualCardClock: Clock {
  struct Instant: InstantProtocol {
    var offset: Duration
    func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
    func duration(to other: Instant) -> Duration { other.offset - offset }
    static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
  }

  private struct Waiting {
    let deadline: Instant
    let continuation: CheckedContinuation<Void, any Error>
  }

  private struct State {
    var now = Instant(offset: .zero)
    var deadlines: [Duration] = []
    var waiting: [UUID: Waiting] = [:]
    var watchers: [CheckedContinuation<Void, Never>] = []
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  var now: Instant { state.withLock { $0.now } }
  var minimumResolution: Duration { .zero }
  /// Every deadline asked for.
  var deadlines: [Duration] { state.withLock { $0.deadlines } }

  // settle: the Clock requirement itself; it resumes only on advance(by:), never on wall time
  func sleep(until deadline: Instant, tolerance: Duration?) async throws {
    let id = UUID()
    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (sleeper: CheckedContinuation<Void, any Error>) in
        for watcher in register(id, until: deadline, sleeper) { watcher.resume() }
      }
    } onCancel: {
      let cancelled = state.withLock { $0.waiting.removeValue(forKey: id) }
      cancelled?.continuation.resume(throwing: CancellationError())
    }
  }

  /// Resumes a sleeper that has nothing to wait for, keeps any other, and hands back who watched.
  private func register(
    _ id: UUID, until deadline: Instant, _ sleeper: CheckedContinuation<Void, any Error>
  ) -> [CheckedContinuation<Void, Never>] {
    state.withLock { state in
      state.deadlines.append(deadline.offset)
      if Task.isCancelled {
        sleeper.resume(throwing: CancellationError())
      } else if deadline <= state.now {
        sleeper.resume()
      } else {
        state.waiting[id] = Waiting(deadline: deadline, continuation: sleeper)
      }
      defer { state.watchers = [] }
      return state.watchers
    }
  }

  /// Returns once something has asked to wait.
  func waitForSleeper() async {
    await withCheckedContinuation { continuation in
      let asked = state.withLock { state in
        if state.deadlines.isEmpty { state.watchers.append(continuation) }
        return !state.deadlines.isEmpty
      }
      if asked { continuation.resume() }
    }
  }

  func advance(by duration: Duration) {
    let due = state.withLock { state in
      state.now = state.now.advanced(by: duration)
      let due = state.waiting.filter { $0.value.deadline <= state.now }
      for id in due.keys { state.waiting[id] = nil }
      return due.values.map(\.continuation)
    }
    for continuation in due { continuation.resume() }
  }
}
