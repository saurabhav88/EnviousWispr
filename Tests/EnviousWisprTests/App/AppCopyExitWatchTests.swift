import Foundation
import Testing
import os

@testable import EnviousWisprAppKit

/// #5419: another EnviousWispr copy's exit is seen without observing the running-apps list. When
/// this fails, a speech language left over from the other copy keeps its place, or the main thread
/// can freeze while macOS looks a bundle ID up (#4604).
@MainActor
@Suite("Another app copy is found, watched and its exit reported (#5167, #5419)", .tags(.productOutcome))
struct AppCopyExitWatchTests {
  @Test("a live copy defers, and its exit is reported while the list still names it")
  func exitIsReported() async throws {
    let copy = Process()
    copy.executableURL = URL(fileURLWithPath: "/bin/cat")
    copy.standardInput = Pipe()
    let reaped = BoundedWait.Signal()
    copy.terminationHandler = { _ in reaped.fire() }
    try copy.run()
    defer { if copy.isRunning { copy.terminate() } }
    let pid = copy.processIdentifier
    let me = ProcessInfo.processInfo.processIdentifier
    let lookedUpOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
    let watch = AppCopyExitWatch(listedPIDs: {
      lookedUpOnMain.withLock { $0.append(Thread.isMainThread) }
      return [me, pid]
    })
    let exited = BoundedWait.Signal()
    let exits = OSAllocatedUnfairLock(initialState: 0)
    watch.observeExits {
      exits.withLock { $0 += 1 }
      exited.fire()
    }

    #expect(await watch.otherCopyRunning())
    #expect(await watch.otherCopyRunning(), "a second check does not watch the copy twice")
    copy.terminate()
    try await BoundedWait.until(exited)
    try await BoundedWait.until(reaped)
    #expect(await watch.otherCopyRunning() == false, "still listed, but its process is gone")
    #expect(exits.withLock { $0 } == 1)
    #expect(lookedUpOnMain.withLock { $0 } == [false, false, false])
  }
}

/// #5419: observing the running-apps list makes any read of it on another thread able to crash the
/// app, and no test reproduces that race on demand. So the observation itself stays out.
@Suite("Nothing observes the running-apps list (#5419)", .tags(.driftGuard))
struct RunningApplicationsObservationBanTests {
  @Test("no source names runningApplications as a key path")
  func noKeyPath() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("../../../Sources").standardizedFileURL
    let keyPath = /\\(NSWorkspace)?\.runningApplications|"runningApplications"|#keyPath\([^)]*runningApplications/
    #expect(#"observe(\.runningApplications)"#.contains(keyPath), "the pattern finds an observation")
    let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
    var scanned = 0
    for case let file as URL in files where file.pathExtension == "swift" {
      scanned += 1
      let source = try String(contentsOf: file, encoding: .utf8)
      #expect(!source.contains(keyPath), "\(file.lastPathComponent) observes the running-apps list")
    }
    #expect(scanned > 100, "the scan reached Sources")
  }
}
