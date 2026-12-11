import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5307: the watch reads the app list on a later main-queue turn, never inside the KVO callout.
/// When this fails, EnviousWispr can crash when several other apps quit at once, or miss an Ollama
/// start or another EnviousWispr copy's exit.
@MainActor
@Suite("Running apps watch reads on a later main-queue turn (#5307)", .tags(.productOutcome))
struct RunningApplicationsWatchTests {
  /// The fake workspace. It owns the watch; the watch's closures hold it unowned.
  @MainActor
  final class World {
    var pids: Set<pid_t> = [10]
    var reads = 0
    var callout: (@Sendable () -> Void)?
    var changes: [[Set<pid_t>]] = []
    lazy var watch: RunningApplicationsWatch? = RunningApplicationsWatch(
      read: { [unowned self] in
        self.reads += 1
        return self.pids
      },
      subscribe: { [unowned self] callout in
        self.callout = callout
        return NSObject()
      },
      onChange: { [unowned self] previous, now in self.changes.append([previous, now]) })
  }

  /// Resumes after every block already on the FIFO main queue, the callout's included.
  func drain() async {
    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
  }

  @Test("Callouts read nothing; later main-queue turns report a launch, no change, then an exit")
  func launchUnchangedExit() async throws {
    let world = World()
    world.watch?.start()
    let callout = try #require(world.callout)
    world.pids = [10, 11]
    callout()
    #expect(world.reads == 1, "the callout only queues")
    await drain()
    callout()
    await drain()
    #expect(world.reads == 3, "the unchanged list was read")
    world.pids = [11]
    callout()
    await drain()
    #expect(world.changes == [[[10], [10, 11]], [[10, 11], [11]]])
  }

  @Test("Releasing the owner releases the watch; a callout queued before the release reads nothing")
  func releaseEndsTheWatch() async throws {
    let world = World()
    world.watch?.start()
    weak let released = world.watch
    let callout = try #require(world.callout)
    callout()
    world.watch = nil
    #expect(released == nil, "the stored callout holds the watch weakly")
    await drain()
    #expect(world.reads == 1, "only the start snapshot")
  }
}
