import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

/// #5307: the watch reads the app list on a later main-queue turn, never inside the KVO callout.
/// ENVIOUSWISPR-J1 (#4604): matching runs off the main queue, because asking a new app for its
/// `bundleIdentifier` waits on LaunchServices. When this fails, EnviousWispr can crash when several
/// other apps quit at once, freeze while apps open or quit, or miss an Ollama start or another
/// EnviousWispr copy's exit.
@MainActor
@Suite(
  "Running apps watch snapshots on main and matches off main (#5307, #4604)", .tags(.productOutcome)
)
struct RunningApplicationsWatchTests {
  /// The fake workspace. It owns the watch; the watch's closures hold it unowned.
  @MainActor
  final class World {
    let matchQueue = DispatchQueue(label: "RunningApplicationsWatchTests.match")
    /// Matching pids.
    var pids: Set<pid_t> = [10]
    /// Listed pids whose bundle ID reads `nil` (for example, a copy that quit before its match).
    var unnamed: Set<pid_t> = []
    /// Listed pids of other apps.
    var others: Set<pid_t> = []
    var reads = 0
    /// One entry per match run: whether it ran on the main thread.
    let matchedOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
    var callout: (@Sendable () -> Void)?
    var changes: [[Set<pid_t>]] = []
    lazy var watch: RunningApplicationsWatch? = RunningApplicationsWatch(
      read: { [unowned self] in
        self.reads += 1
        let snapshot = RunningApplicationsWatch.Match(
          all: self.pids.union(self.unnamed).union(self.others), matched: self.pids,
          unclassified: self.unnamed)
        let log = self.matchedOnMain
        return { [log] in
          log.withLock { $0.append(Thread.isMainThread) }
          return snapshot
        }
      },
      subscribe: { [unowned self] callout in
        self.callout = callout
        return NSObject()
      },
      onChange: { [unowned self] previous, now in self.changes.append([previous, now]) },
      matchQueue: matchQueue)

    var matchRuns: [Bool] { matchedOnMain.withLock { $0 } }

    /// Resumes after the queued main turn, its match, and the main turn that receives the result.
    /// Each hop is a FIFO queue barrier, not a clock.
    func drain() async {
      await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
      await withCheckedContinuation { done in
        matchQueue.async { DispatchQueue.main.async { done.resume() } }
      }
    }
  }

  @Test("Callouts read nothing; later main-queue turns report a launch, no change, then an exit")
  func launchUnchangedExit() async throws {
    let world = World()
    world.watch?.start()
    let callout = try #require(world.callout)
    world.pids = [10, 11]
    callout()
    #expect(world.reads == 1, "the callout only queues")
    await world.drain()
    callout()
    await world.drain()
    #expect(world.reads == 3, "the unchanged list was read")
    world.pids = [11]
    callout()
    await world.drain()
    #expect(world.changes == [[[10], [10, 11]], [[10, 11], [11]]])
  }

  @Test("Matching runs off the main thread, and results arrive in snapshot order")
  func matchingRunsOffMain() async throws {
    let world = World()
    world.watch?.start()
    let callout = try #require(world.callout)
    // Three snapshots queued back to back: their results must still compare in order.
    world.pids = [10, 11]
    callout()
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    world.pids = [11]
    callout()
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
    world.pids = [11, 12]
    callout()
    await world.drain()
    #expect(world.matchRuns == [false, false, false, false], "every match ran off main")
    #expect(world.changes == [[[10], [10, 11]], [[10, 11], [11]], [[11], [11, 12]]])
  }

  @Test(
    "A copy that quits before its match is reported as an exit when it leaves the list, never as a launch"
  )
  func unnamedPidLeavingIsAnExit() async throws {
    let world = World()
    world.pids = []
    // The start snapshot lists pid 20, but its bundle ID already read `nil` (it was quitting).
    world.unnamed = [20]
    world.watch?.start()
    let callout = try #require(world.callout)
    callout()
    await world.drain()
    #expect(world.changes.isEmpty, "still listed: nothing to report, and no launch")
    world.unnamed = []
    callout()
    await world.drain()
    #expect(world.changes == [[[20], []]], "the unnamed pid left the list: a possible exit")
    callout()
    await world.drain()
    #expect(world.changes.count == 1, "reported once")
  }

  @Test("An unnamed pid that is later named, or an unrelated app quitting, reports nothing")
  func namedLaterOrUnrelatedIsQuiet() async throws {
    let world = World()
    world.unnamed = [30]
    world.others = [40]
    world.watch?.start()
    let callout = try #require(world.callout)
    // Pid 30 now reads as another app's bundle ID; pid 40 quits.
    world.unnamed = []
    world.others = [30]
    callout()
    await world.drain()
    world.others = []
    callout()
    await world.drain()
    #expect(world.changes.isEmpty)
  }

  @Test("Releasing the owner releases the watch; a callout queued before the release reads nothing")
  func releaseEndsTheWatch() async throws {
    let world = World()
    world.watch?.start()
    weak let released = world.watch
    let callout = try #require(world.callout)
    callout()
    world.watch = nil
    #expect(released == nil, "the stored callout and the match hold the watch weakly")
    await world.drain()
    #expect(world.reads == 1, "only the start snapshot")
    #expect(world.changes.isEmpty)
  }
}
