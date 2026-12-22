import AppKit
import Darwin
import EnviousWisprAppKitTestSupport
@testable import EnviousWisprPipeline
@testable import EnviousWisprServices
import Foundation
import os
import Testing

/// Real-AppKit coverage for `PasteService`'s snapshot / restore / change-count
/// guard, run against an ISOLATED pasteboard rather than the user's.
///
/// #2146: these tests used to drive the process-global board — the developer's
/// own clipboard — and put it back only when `restoreClipboard`'s guard
/// allowed it. `.serialized` orders this suite's own tests and nothing else, so a
/// sibling suite running in parallel advanced the count, the guard correctly
/// declined, and the fixture text stayed on the founder's clipboard.
///
/// The board is still a REAL `NSPasteboard` with real `changeCount` semantics, so
/// nothing is faked and no assertion is weakened; it simply is not the one the
/// user pastes from. `.serialized` is retained because these tests are cheap and
/// ordering them costs nothing, but it is no longer load-bearing.
@MainActor
@Suite("PasteService clipboard helpers", .serialized)
struct PasteServiceClipboardTests {

  /// Runs `body` against a private, system-named pasteboard.
  ///
  /// `withUniqueName()` carries a system uniqueness guarantee; a hand-rolled UUID
  /// name would only make collision unlikely. Released in a same-scope `defer`,
  /// which covers the throwing path too. Per TEST, not per suite: Swift Testing
  /// builds a fresh suite value for each instance test, so there is no suite-wide
  /// teardown to hang this on.
  ///
  /// Known limit, stated rather than hidden: an abrupt process crash bypasses
  /// `releaseGlobally()` and can leave a pasteboard-server resource behind until
  /// the server resets. Uniqueness prevents that from colliding with anything.
  private func withPrivatePasteboard(_ body: (NSPasteboard) throws -> Void) rethrows {
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
      pasteboard.clearContents()
      pasteboard.releaseGlobally()
    }
    try body(pasteboard)
  }

  private func withPrivatePasteboard(_ body: (NSPasteboard) async throws -> Void) async rethrows {
    let pasteboard = NSPasteboard.withUniqueName()
    defer {
      pasteboard.clearContents()
      pasteboard.releaseGlobally()
    }
    try await body(pasteboard)
  }

  @Test("copyToClipboardReturningChangeCount writes string and returns the new changeCount")
  func copyToClipboardReturningChangeCountWritesString() {
    withPrivatePasteboard { pasteboard in
      let text = "dictation-\(UUID().uuidString)"
      let returnedChangeCount = PasteService.copyToClipboardReturningChangeCount(
        text, to: pasteboard, kind: .temporary).changeCount

      #expect(pasteboard.string(forType: .string) == text)
      #expect(pasteboard.changeCount == returnedChangeCount)
    }
  }

  @Test("restoreClipboard restores a saved snapshot when changeCount still matches our paste write")
  func restoreClipboardRestoresSavedSnapshot() async throws {
    try await withPrivatePasteboard { pasteboard in
      let originalText = "before-\(UUID().uuidString)"
      Self.setClipboardString(originalText, on: pasteboard)
      let snapshot = try #require(await PasteService.saveClipboard(from: pasteboard))

      let pastedText = "after-\(UUID().uuidString)"
      let changeCountAfterPaste = PasteService.copyToClipboardReturningChangeCount(
        pastedText, to: pasteboard, kind: .temporary).changeCount
      #expect(pasteboard.string(forType: .string) == pastedText)

      PasteService.restoreClipboard(
        snapshot, changeCountAfterPaste: changeCountAfterPaste, markTransient: false, on: pasteboard)

      #expect(pasteboard.string(forType: .string) == originalText)
    }
  }

  @Test("#729: restoreClipboard restores an empty prior clipboard to empty (clears our paste text)")
  func restoreClipboardRestoresEmptyToEmpty() async throws {
    try await withPrivatePasteboard { pasteboard in
      // Prior clipboard is empty.
      pasteboard.clearContents()
      let emptySnapshot = try #require(await PasteService.saveClipboard(from: pasteboard))
      #expect(emptySnapshot.items.isEmpty)

      // Our paste writes text onto the board.
      let pastedText = "dictated-\(UUID().uuidString)"
      let changeCountAfterPaste = PasteService.copyToClipboardReturningChangeCount(
        pastedText, to: pasteboard, kind: .temporary).changeCount
      #expect(pasteboard.string(forType: .string) == pastedText)

      PasteService.restoreClipboard(
        emptySnapshot, changeCountAfterPaste: changeCountAfterPaste, markTransient: false, on: pasteboard)

      // The board must be cleared back to empty, not left holding our paste text.
      #expect(pasteboard.string(forType: .string) == nil)
    }
  }

  @Test("restoreClipboard skips restore when clipboard changed after our paste write")
  func restoreClipboardSkipsWhenClipboardAdvanced() async throws {
    try await withPrivatePasteboard { pasteboard in
      let originalText = "before-\(UUID().uuidString)"
      Self.setClipboardString(originalText, on: pasteboard)
      let snapshot = try #require(await PasteService.saveClipboard(from: pasteboard))

      let pastedText = "after-\(UUID().uuidString)"
      let changeCountAfterPaste = PasteService.copyToClipboardReturningChangeCount(
        pastedText, to: pasteboard, kind: .temporary).changeCount
      #expect(pasteboard.string(forType: .string) == pastedText)

      let userClipboardText = "user-followup-\(UUID().uuidString)"
      Self.setClipboardString(userClipboardText, on: pasteboard)

      PasteService.restoreClipboard(
        snapshot, changeCountAfterPaste: changeCountAfterPaste, markTransient: false, on: pasteboard)

      #expect(pasteboard.string(forType: .string) == userClipboardText)
    }
  }

  /// #2146 review gap: `saveClipboard`/`restoreClipboard` have always round-tripped
  /// MULTIPLE items and MULTIPLE representations per item, and nothing asserted it —
  /// every prior case used a single string or an empty board. A user copying rich
  /// text or a file and then dictating depends on this path, so a silent regression
  /// here would lose real clipboard content with no test going red.
  @Test("snapshot and restore preserve multiple items and representations")
  func restoreClipboardPreservesMultipleItemsAndTypes() async throws {
    try await withPrivatePasteboard { pasteboard in
      let first = NSPasteboardItem()
      first.setData(Data("plain".utf8), forType: .string)
      first.setData(Data(#"{\rtf1 rich}"#.utf8), forType: .rtf)

      let second = NSPasteboardItem()
      second.setData(Data("second".utf8), forType: .string)

      pasteboard.clearContents()
      #expect(pasteboard.writeObjects([first, second]))

      let snapshot = try #require(await PasteService.saveClipboard(from: pasteboard))
      let changeCountAfterPaste = PasteService.copyToClipboardReturningChangeCount(
        "replacement", to: pasteboard, kind: .temporary).changeCount

      PasteService.restoreClipboard(
        snapshot, changeCountAfterPaste: changeCountAfterPaste, markTransient: false, on: pasteboard)

      let restored = try #require(pasteboard.pasteboardItems)
      #expect(restored.count == 2)
      #expect(restored[0].data(forType: .string) == Data("plain".utf8))
      #expect(restored[0].data(forType: .rtf) == Data(#"{\rtf1 rich}"#.utf8))
      #expect(restored[1].data(forType: .string) == Data("second".utf8))
    }
  }

  // MARK: - Transient marker (#3528)
  // The literal type string is the oracle on purpose: it is the nspasteboard.org convention that
  // clipboard managers read, not our own constant.

  @Test("#3528: a temporary write is ONE item carrying the text and the transient marker")
  func temporaryWriteCarriesMarkerOnOneItem() throws {
    try withPrivatePasteboard { pasteboard in
      PasteService.copyToClipboard("dictated words", to: pasteboard, kind: .temporary)

      let items = try #require(pasteboard.pasteboardItems)
      #expect(items.count == 1)
      #expect(items[0].types.map(\.rawValue).contains("org.nspasteboard.TransientType"))
      #expect(items[0].string(forType: .string) == "dictated words")
      #expect(pasteboard.string(forType: .string) == "dictated words")
    }
  }

  @Test("#3528: a kept write carries no marker")
  func keptWriteCarriesNoMarker() throws {
    try withPrivatePasteboard { pasteboard in
      PasteService.copyToClipboard("dictated words", to: pasteboard, kind: .kept)

      let items = try #require(pasteboard.pasteboardItems)
      #expect(
        items.allSatisfy { !$0.types.map(\.rawValue).contains("org.nspasteboard.TransientType") })
      #expect(pasteboard.string(forType: .string) == "dictated words")
    }
  }

  @Test("#3528: a temporary write reports the new change count")
  func temporaryWriteReturnsChangeCount() {
    withPrivatePasteboard { pasteboard in
      let before = pasteboard.changeCount
      let returned = PasteService.copyToClipboardReturningChangeCount(
        "dictated words", to: pasteboard, kind: .temporary).changeCount
      #expect(returned == pasteboard.changeCount)
      #expect(returned != before)
    }
  }

  @Test("#3528: restoreClipboard marks the restored items and keeps every representation")
  func restoreMarksItemsAndKeepsRepresentations() async throws {
    try await withPrivatePasteboard { pasteboard in
      let original = NSPasteboardItem()
      original.setData(Data("user text".utf8), forType: .string)
      original.setData(
        Data([0x01, 0x02, 0x03]), forType: NSPasteboard.PasteboardType("com.example.custom"))
      pasteboard.clearContents()
      #expect(pasteboard.writeObjects([original]))
      let snapshot = try #require(await PasteService.saveClipboard(from: pasteboard))

      // The plain AppKit write stands in for the paste, so this body also builds on the parent
      // commit and goes red there on the marker line alone.
      Self.setClipboardString("dictated words", on: pasteboard)
      let count = pasteboard.changeCount
      #expect(
        PasteService.restoreClipboard(snapshot, changeCountAfterPaste: count, markTransient: true, on: pasteboard)
          == true)

      let restored = try #require(pasteboard.pasteboardItems)
      #expect(restored.count == 1)
      #expect(restored[0].types.map(\.rawValue).contains("org.nspasteboard.TransientType"))
      #expect(restored[0].data(forType: .string) == Data("user text".utf8))
      #expect(
        restored[0].data(forType: NSPasteboard.PasteboardType("com.example.custom"))
          == Data([0x01, 0x02, 0x03]))
    }
  }

  // #3672: the setting decides whether a restore adds the marker. The literal type string is the
  // oracle, never our own constant. These live here because this file is the only test file the
  // clipboard isolation scan allows to call PasteService restore helpers.
  private func boardWithUserClipboard(
    _ pasteboard: NSPasteboard, markedItem: Bool
  ) async -> ClipboardSnapshot? {
    let item = NSPasteboardItem()
    item.setString("user text", forType: .string)
    item.setData(Data([1, 2, 3]), forType: NSPasteboard.PasteboardType("com.example.custom"))
    if markedItem {
      item.setData(
        Data([0]), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
    }
    pasteboard.clearContents()
    pasteboard.writeObjects([item])
    return await PasteService.saveClipboard(from: pasteboard)
  }

  private func typeNames(_ pasteboard: NSPasteboard) -> [String] {
    (pasteboard.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) }.sorted()
  }

  @Test("#3672: restoring with the setting off adds no marker and changes no representation")
  func restoreOffAddsNothing() async throws {
    try await withPrivatePasteboard { pasteboard in
      let snapshot = try #require(await boardWithUserClipboard(pasteboard, markedItem: false))
      let before = typeNames(pasteboard)
      Self.setClipboardString("dictated words", on: pasteboard)

      #expect(
        PasteService.restoreClipboard(
          snapshot, changeCountAfterPaste: pasteboard.changeCount, markTransient: false,
          on: pasteboard))
      #expect(typeNames(pasteboard) == before)
      #expect(!typeNames(pasteboard).contains("org.nspasteboard.TransientType"))
    }
  }

  @Test("#3672: restoring with the setting on adds the marker and keeps every representation")
  func restoreOnAddsTheMarker() async throws {
    try await withPrivatePasteboard { pasteboard in
      let snapshot = try #require(await boardWithUserClipboard(pasteboard, markedItem: false))
      let before = typeNames(pasteboard)
      Self.setClipboardString("dictated words", on: pasteboard)

      #expect(
        PasteService.restoreClipboard(
          snapshot, changeCountAfterPaste: pasteboard.changeCount, markTransient: true,
          on: pasteboard))
      #expect(typeNames(pasteboard) == (before + ["org.nspasteboard.TransientType"]).sorted())
      #expect(pasteboard.string(forType: .string) == "user text")
    }
  }

  @Test("#3672: a marker the user's own clipboard carried comes back as it was, in both states")
  func existingMarkerSurvivesRestore() async throws {
    for setting in [false, true] {
      try await withPrivatePasteboard { pasteboard in
        let snapshot = try #require(await boardWithUserClipboard(pasteboard, markedItem: true))
        let before = typeNames(pasteboard)
        Self.setClipboardString("dictated words", on: pasteboard)

        #expect(
          PasteService.restoreClipboard(
            snapshot, changeCountAfterPaste: pasteboard.changeCount, markTransient: setting,
            on: pasteboard))
        #expect(typeNames(pasteboard) == before)
      }
    }
  }

  @Test("#3528: restoring an empty prior clipboard leaves an empty, unmarked board")
  func restoreEmptySnapshotLeavesEmptyBoard() async throws {
    try await withPrivatePasteboard { pasteboard in
      pasteboard.clearContents()
      let empty = try #require(await PasteService.saveClipboard(from: pasteboard))
      let count = PasteService.copyToClipboardReturningChangeCount(
        "dictated words", to: pasteboard, kind: .temporary).changeCount

      #expect(
        PasteService.restoreClipboard(empty, changeCountAfterPaste: count, markTransient: false, on: pasteboard) == true)
      #expect(pasteboard.pasteboardItems?.isEmpty ?? true)
    }
  }

  @Test("#3528: the paste entry publishes the requested marker before dispatch")
  func pasteEntryPublishesRequestedMarker() throws {
    let cases: [(PasteService.WriteKind, Bool)] = [(.temporary, true), (.kept, false), (.keptHidden, true), (.thisMacOnly, true)]
    for (kind, expectedMarker) in cases {
      try withPrivatePasteboard { board in
        var posts = 0
        let result = PasteService.pasteToActiveApp(
          "dictated words", to: board, kind: kind,
          postKeystroke: {
            posts += 1
            return true
          })
        guard case .cgEventCreationFailed = result else {
          Issue.record("An isolated board must refuse dispatch")
          return
        }
        let items = try #require(board.pasteboardItems)
        #expect(items.count == 1)
        #expect(items[0].string(forType: .string) == "dictated words")
        #expect(
          items[0].types.map(\.rawValue).contains("org.nspasteboard.TransientType")
            == expectedMarker)
        #expect(result.changeCount == board.changeCount)
        #expect(posts == 0)
      }
    }
  }

  private static func setClipboardString(_ text: String, on pasteboard: NSPasteboard) {
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
  }
}

/// Observability Contract: `restoreClipboard`'s return value is what the cleanup
/// log line reports. When it lies, a diagnosis reads the wrong outcome.
@Suite("restoreClipboard reports whether it applied (#2197)", .tags(.observabilityContract))
@MainActor
struct RestoreClipboardResultTests {

  @Test("True when the board was ours to write")
  func trueWhenApplied() async throws {
    let pb = NSPasteboard.withUniqueName()
    PasteService.copyToClipboard("user clipboard", to: pb, kind: .kept)
    let snapshot = try #require(await PasteService.saveClipboard(from: pb))
    PasteService.copyToClipboard("our payload", to: pb, kind: .temporary)
    #expect(
      PasteService.restoreClipboard(snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, on: pb)
        == true)
  }

  @Test("False when the guard declined")
  func falseWhenDeclined() async throws {
    let pb = NSPasteboard.withUniqueName()
    PasteService.copyToClipboard("user clipboard", to: pb, kind: .kept)
    let snapshot = try #require(await PasteService.saveClipboard(from: pb))
    PasteService.copyToClipboard("our payload", to: pb, kind: .temporary)
    let stale = pb.changeCount
    PasteService.copyToClipboard("someone else", to: pb, kind: .kept)
    #expect(PasteService.restoreClipboard(snapshot, changeCountAfterPaste: stale, markTransient: false, on: pb) == false)
  }

  @Test("Reports a REAL write, not an assumed one")
  func reportsTheActualWrite() {
    // Guards the #2197 diff-review finding: the previous body ignored
    // `writeObjects`' result and always returned true, so the cleanup log would
    // have recorded `applied=true` for a restoration AppKit had refused. A
    // multi-item snapshot exercises the item-construction path too.
    let pb = NSPasteboard.withUniqueName()
    PasteService.copyToClipboard("user clipboard", to: pb, kind: .kept)
    let snapshot = ClipboardSnapshot(
      items: [
        [.string: Data("first".utf8)],
        [.string: Data("second".utf8)],
      ],
      changeCount: pb.changeCount)
    PasteService.copyToClipboard("our payload", to: pb, kind: .temporary)
    #expect(
      PasteService.restoreClipboard(snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, on: pb)
        == true)
    // `string(forType:)` on a MULTI-ITEM board returns every item's string joined
    // by newlines — real AppKit behaviour, not a defect, and the first version of
    // this assertion expected "first" and was simply wrong about it. Asserting the
    // item COUNT is the honest check here: it proves both items were written,
    // which is what the return value above is claiming.
    #expect(pb.pasteboardItems?.count == 2)
    #expect(pb.string(forType: .string) == "first\nsecond")
  }

  @Test("True for an empty prior clipboard, which is restored by clearing")
  func trueWhenPriorWasEmpty() async throws {
    let pb = NSPasteboard.withUniqueName()
    let snapshot = try #require(await PasteService.saveClipboard(from: pb))
    PasteService.copyToClipboard("our payload", to: pb, kind: .temporary)
    #expect(
      PasteService.restoreClipboard(snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, on: pb)
        == true)
    #expect(pb.string(forType: .string) == nil)
  }
}

/// Product-outcome & real-boundary coverage for `#2705` (PR 7A / `#4899`):
/// proves `@MainActor` never stalls >= 2,000 ms on a slow/frozen pasteboard provider,
/// never collapses a timed-out snapshot into an empty restore, and enforces single-lane
/// `.busy` containment.
@Suite(
  "PasteService clipboard budget & non-blocking read (#2705, #4899)", .serialized,
  .tags(.productOutcome, .realBoundary), .realBoundaryRun)
struct PasteServiceClipboardBudgetTests {

  @MainActor
  @Test("saveClipboard, .busy containment, and lane recovery on SIGSTOP'd external provider")
  func saveClipboardDoesNotFreezeOnStoppedProvider() async throws {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let initialCount = board.changeCount
    let child = try StoppedPasteboardProviderProcess.spawn(
      boardName: board.name.rawValue, text: "promised")
    defer { child.cleanup() }

    try await child.waitForReady(on: board, initialChangeCount: initialCount)
    child.stop()

    let watchdog = MainActorHeartbeatWatchdog(killPidOnTimeout: child.pid, timeoutSeconds: 2.0)
    defer { watchdog.cancel() }
    watchdog.start()

    let start = ContinuousClock.now
    let snapshot = await PasteService.saveClipboard(from: board)
    let elapsed = ContinuousClock.now - start

    // While child is still stopped and the worker stays wedged, a second read must fail fast as .busy.
    let busyStart = ContinuousClock.now
    let secondResult = await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil)
    let busyElapsed = ContinuousClock.now - busyStart

    let snapshotState = watchdog.stopAndCollect()
    child.resume()
    let reachedPromise = await child.waitForPromised(timeoutSeconds: 2.0)

    #expect(!snapshotState.watchdogFired, "MainActor wedged until watchdog rescued the stopped child")
    #expect(elapsed < .seconds(1.2), "Expected bounded read (<1.2s), got \(elapsed)")
    #expect(snapshotState.heartbeats >= 3, "MainActor did not stay responsive while provider stalled")
    #expect(snapshot == nil, "Timed-out saveClipboard must return nil rather than fake empty snapshot")
    if case .busy = secondResult {
      // Expected single-lane .busy containment
    } else {
      Issue.record("Expected .busy while stopped provider held lane, got \(secondResult)")
    }
    #expect(busyElapsed < .seconds(0.1), "Expected instant .busy return, got \(busyElapsed)")
    #expect(reachedPromise, "Admitted read never reached promised flavor on stopped provider")

    // After child resumes and finishes providing, the serial lane clears and recovers cleanly.
    var recovered: ClipboardSnapshot?
    let recoveryDeadline = ContinuousClock.now + .seconds(2.0)
    while ContinuousClock.now < recoveryDeadline {
      if let candidate = await PasteService.saveClipboard(from: board) {
        recovered = candidate
        break
      }
      try await Task.sleep(for: .milliseconds(30))
    }
    let recoveredSnapshot = try #require(recovered, "ClipboardReadLane did not recover after child resumed")
    #expect(
      PasteService.plainText(fromItems: recoveredSnapshot.items) == .text("promised"))
  }

  @MainActor
  @Test("beginTakeover refuses without touching board when external provider is SIGSTOP'd")
  func beginTakeoverRefusesWithoutStallOnStoppedProvider() async throws {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let initialCount = board.changeCount
    let child = try StoppedPasteboardProviderProcess.spawn(
      boardName: board.name.rawValue, text: "promised")
    defer { child.cleanup() }

    try await child.waitForReady(on: board, initialChangeCount: initialCount)
    let countBefore = board.changeCount
    child.stop()

    let watchdog = MainActorHeartbeatWatchdog(killPidOnTimeout: child.pid, timeoutSeconds: 2.0)
    defer { watchdog.cancel() }
    watchdog.start()

    let start = ContinuousClock.now
    let takeover = await ClipboardCleanup.beginTakeover(maximumBytes: 1024 * 1024, from: board)
    let elapsed = ContinuousClock.now - start

    let state = watchdog.stopAndCollect()
    child.resume()
    let reachedPromise = await child.waitForPromised(timeoutSeconds: 2.0)

    #expect(!state.watchdogFired, "Quick Add takeover stalled @MainActor on frozen provider")
    #expect(elapsed < .seconds(1.2), "Expected bounded takeover refusal, got \(elapsed)")
    #expect(state.heartbeats >= 3, "MainActor did not stay responsive during takeover")
    #expect(board.changeCount == countBefore, "Refused takeover must leave board untouched")
    if case .boardTooBusy = takeover {
      // Expected refusal
    } else {
      Issue.record("Expected .boardTooBusy, got \(takeover)")
    }
    #expect(reachedPromise, "Admitted read never reached promised flavor on stopped provider")

    // Drain lane before next test exits.
    try? await drainSharedLane(on: board)
  }

  @MainActor
  @Test("manualPasteWithResult degrades to kept write without stall when external provider is SIGSTOP'd")
  func manualPasteWritesKeptWithoutStallOnStoppedProvider() async throws {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let initialCount = board.changeCount
    let child = try StoppedPasteboardProviderProcess.spawn(
      boardName: board.name.rawValue, text: "promised")
    defer { child.cleanup() }

    try await child.waitForReady(on: board, initialChangeCount: initialCount)
    child.stop()

    let watchdog = MainActorHeartbeatWatchdog(killPidOnTimeout: child.pid, timeoutSeconds: 2.0)
    defer { watchdog.cancel() }
    watchdog.start()

    var wroteKinds: [PasteService.WriteKind] = []
    let start = ContinuousClock.now
    let result = await ClipboardCleanup.manualPasteWithResult(
      text: "dictated text",
      restore: true,
      markTransient: true,
      on: board,
      write: { text, targetBoard, kind in
        wroteKinds.append(kind)
        return ClipboardCleanup.defaultManualWrite(text, targetBoard, kind)
      },
      dispatch: { .posted }
    )
    let elapsed = ContinuousClock.now - start

    let state = watchdog.stopAndCollect()
    child.resume()
    let reachedPromise = await child.waitForPromised(timeoutSeconds: 2.0)

    #expect(!state.watchdogFired, "Manual paste stalled @MainActor on frozen provider")
    #expect(elapsed < .seconds(1.2), "Expected bounded manual paste, got \(elapsed)")
    #expect(state.heartbeats >= 3, "MainActor did not stay responsive during manual paste")
    #expect(result == .dispatched)
    #expect(wroteKinds == [.kept], "Unavailable snapshot with restore=true must fall back to .kept")
    #expect(board.string(forType: .string) == "dictated text")
    #expect(!ClipboardCleanup.hasPending, "Unavailable snapshot must not schedule an empty restore")
    #expect(reachedPromise, "Admitted read never reached promised flavor on stopped provider")

    try? await drainSharedLane(on: board)
  }

  @MainActor
  private func drainSharedLane(on board: NSPasteboard) async throws {
    let deadline = ContinuousClock.now + .seconds(2.0)
    while ContinuousClock.now < deadline {
      let res = await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil)
      if case .busy = res {
        try await Task.sleep(for: .milliseconds(25))
      } else {
        return
      }
    }
  }
}

/// Deterministic fast unit coverage for lane timeout/late rejection, `.changedDuringRead` refusal
/// with unchanged AppKit `changeCount`, RTF/file-URL fidelity, post-capture destination revalidation,
/// and concurrent main-actor writes alongside HIServices worker reads.
@Suite(
  "PasteService clipboard race, format, and ownership contracts (#2705, #4899)", .serialized,
  .tags(.productOutcome))
struct PasteServiceClipboardContractTests {

  @Test("ClipboardReadLane rejects a result arriving past deadline, enforces .busy, and recovers")
  func laneRejectsLateCompletionAndClearsBusyOnExit() async {
    let clockLock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    let startInstant = clockLock.withLock { $0 }
    let lane = ClipboardReadLane(
      scheduleDeadline: { _, _ in nil },
      now: { clockLock.withLock { $0 } })

    let lateResult = await lane.bounded(bound: .milliseconds(500)) { _, _ in
      clockLock.withLock { $0 = startInstant + .milliseconds(600) }
      return "late-value"
    }
    if case .timedOut = lateResult {
      // Late worker result arrived after absolute deadline even without timer firing -> must timeout.
    } else {
      Issue.record("Expected .timedOut for late worker result, got \(lateResult)")
    }

    // Worker has exited, so lane must be clean and serve the next read normally.
    clockLock.withLock { $0 = startInstant + .milliseconds(1000) }
    let recovered = await lane.bounded(bound: .milliseconds(500)) { _, _ in "ok" }
    if case .value("ok") = recovered {
      // Expected
    } else {
      Issue.record("Expected recovered .value(\"ok\"), got \(recovered)")
    }
  }

  @MainActor
  @Test("Worker .changedDuringRead with unchanged AppKit count refuses manualCopy and manualPaste without touching board")
  func changedDuringReadRefusesManualWritersEvenWithUnchangedAppKitCount() async {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("user prior clipboard", forType: .string)
    let countBefore = board.changeCount

    let changedReader: PasteService.SnapshotWorkerReader = { _, _, _, _ in .changedDuringRead }
    var writes = 0

    let copyResult = await ClipboardCleanup.manualCopy(
      text: "dictation copy",
      on: board,
      write: { text, b, kind in
        writes += 1
        return ClipboardCleanup.defaultManualWrite(text, b, kind)
      },
      snapshotReader: changedReader)
    #expect(copyResult == .clipboardBusy)
    #expect(writes == 0)
    #expect(board.changeCount == countBefore)
    #expect(board.string(forType: .string) == "user prior clipboard")

    var dispatches = 0
    let pasteResult = await ClipboardCleanup.manualPasteWithResult(
      text: "dictation paste",
      restore: true,
      markTransient: true,
      on: board,
      write: { text, b, kind in
        writes += 1
        return ClipboardCleanup.defaultManualWrite(text, b, kind)
      },
      snapshotReader: changedReader,
      dispatch: {
        dispatches += 1
        return .posted
      })
    #expect(pasteResult == .clipboardBusy)
    #expect(writes == 0)
    #expect(dispatches == 0)
    #expect(board.changeCount == countBefore)
    #expect(board.string(forType: .string) == "user prior clipboard")
  }

  @MainActor
  @Test("Genuine empty board vs .unreadable flavor never collapses failure into clearContents()")
  func genuineEmptyVsUnreadableDoesNotClobber() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    board.clearContents()
    let emptyRes = await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil)
    if case .captured(let snap) = emptyRes {
      #expect(snap.items.isEmpty)
    } else {
      Issue.record("Expected .captured(items: []) for cleared board")
    }

    board.clearContents()
    board.setString("keep me safe", forType: .string)
    let unreadableReader: PasteService.SnapshotWorkerReader = { _, _, _, _ in .unreadable }
    let badRes = await PasteService.boundedSaveClipboard(
      from: board, maximumBytes: nil, reader: unreadableReader)
    if case .unreadable = badRes {
      // Expected distinct .unreadable outcome
    } else {
      Issue.record("Expected .unreadable, got \(badRes)")
    }
    #expect(await PasteService.saveClipboard(from: board) != nil)
    #expect(board.string(forType: .string) == "keep me safe")
  }

  private func capturedItems(_ res: PasteService.ClipboardSnapshotReadResult) -> [[NSPasteboard.PasteboardType: Data]]? {
    if case .captured(let snapshot) = res { return snapshot.items }
    return nil
  }

  private func frozenClockLane() -> ClipboardReadLane {
    let fixedNow = ContinuousClock.now
    return ClipboardReadLane(scheduleDeadline: { _, _ in nil }, now: { fixedNow })
  }

  @MainActor
  @Test("HIServices mismatch returns .unreadable", .bug("https://github.com/saurabhav88/EnviousWispr/issues/5478"))
  func mismatchOnIdleBoardReturnsUnreadable() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    let outcome = PasteService.readSnapshotWithHIServices(
      boardName: board.name.rawValue, maximumBytes: nil,
      deadline: ContinuousClock.now + .seconds(1), now: { ContinuousClock.now },
      declaredTypesPerItem: [["public.utf8-plain-text"]])
    #expect(String(describing: outcome) == "unreadable")
  }

  @MainActor
  @Test("Stable foreign unreadable vs moved board", .bug("https://github.com/saurabhav88/EnviousWispr/issues/5478"))
  func boundedSaveClipboardStableForeignUnreadableVsMovedBoard() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("foreign copy", forType: .string)
    let stable = await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil, reader: { _, _, _, _ in .unreadable })
    #expect(String(describing: stable) == "unreadable")
    nonisolated(unsafe) let targetBoard = board
    let moved = await PasteService.boundedSaveClipboard(
      from: board, maximumBytes: nil,
      reader: { _, _, _, _ in
        DispatchQueue.main.sync {
          targetBoard.clearContents()
          targetBoard.setString("newer copy", forType: .string)
        }
        return .unreadable
      })
    #expect(String(describing: moved) == "changedDuringRead")
  }

  @MainActor
  @Test("Owned writes recover snapshots within byte and deadline budgets", .bug("https://github.com/saurabhav88/EnviousWispr/issues/5478"))
  func ownedWriteRecoversMultiFlavorSnapshotEnforcesByteAndDeadlineBudget() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let customType = NSPasteboard.PasteboardType("com.example.owned")
    let unreadable: PasteService.SnapshotWorkerReader = { _, _, _, _ in .unreadable }
    let copyCount = PasteService.copyToClipboardReturningChangeCount("seed", to: board, kind: .temporary).changeCount
    let copied = try #require(capturedItems(await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil, reader: unreadable)))
    #expect(copied.first?[.string] == Data("seed".utf8))
    #expect(copied.first?[PasteService.transientMarkerType] == Data())
    let snap = ClipboardSnapshot(items: [[.string: Data("owned".utf8), customType: Data([7, 8])]], changeCount: copyCount)
    #expect(PasteService.restoreClipboard(snap, changeCountAfterPaste: copyCount, markTransient: true, on: board) == true)
    let restored = try #require(capturedItems(await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil, reader: unreadable)))
    #expect(restored.first?[.string] == Data("owned".utf8))
    #expect(restored.first?[customType] == Data([7, 8]))
    #expect(restored.first?[PasteService.transientMarkerType] == Data())
    #expect(String(describing: await PasteService.boundedSaveClipboard(from: board, maximumBytes: 4, reader: unreadable)) == "exceededBytes")
    let expired = await PasteService.boundedSaveClipboard(
      from: board, maximumBytes: nil, timeoutSeconds: 0.05, lane: frozenClockLane(),
      reader: { _, _, _, _ in
        Thread.sleep(forTimeInterval: 0.06)  // test-fixture-timer: exhaust shared budget during worker read
        return .unreadable
      })
    #expect(String(describing: expired) == "timedOut")
    let clearSeed = PasteService.copyToClipboardReturningChangeCount("temp", to: board, kind: .kept).changeCount
    #expect(PasteService.restoreClipboard(ClipboardSnapshot(items: [], changeCount: clearSeed), changeCountAfterPaste: clearSeed, markTransient: false, on: board) == true)
    #expect(String(describing: await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil, reader: unreadable)) == "unreadable")
  }

  @MainActor
  @Test("Owned plain text recovers within shared deadline", .bug("https://github.com/saurabhav88/EnviousWispr/issues/5478"))
  func ownedPlainTextRecoversWithinSharedDeadlineOnWorkerAbsent() async {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let absentWorker: PasteService.PlainTextWorkerReader = { _, _, _ in .absent }
    board.clearContents()
    board.setString("foreign text", forType: .string)
    #expect(await PasteService.boundedReadPlainText(from: board, reader: absentWorker) == .absent)
    let ownedCount = PasteService.copyToClipboardReturningChangeCount("owned snippet", to: board, kind: .kept).changeCount
    #expect(await PasteService.boundedReadPlainText(from: board, reader: absentWorker) == .text("owned snippet"))
    let expired = await PasteService.boundedReadPlainText(
      from: board, timeoutSeconds: 0.05, lane: frozenClockLane(),
      reader: { _, _, _ in
        Thread.sleep(forTimeInterval: 0.06)  // test-fixture-timer: exhaust shared budget before decode
        return .absent
      })
    #expect(expired == .timedOut)
    #expect(await PasteService.boundedPlainText(fromItems: [[.string: Data("x".utf8)]], deadline: ContinuousClock.now - .milliseconds(1)) == .timedOut)
    #expect(PasteService.restoreClipboard(ClipboardSnapshot(items: [[.png: Data([1, 2, 3])]], changeCount: ownedCount), changeCountAfterPaste: ownedCount, markTransient: false, on: board) == true)
    #expect(await PasteService.boundedReadPlainText(from: board, reader: absentWorker) == .absent)
  }

  @MainActor
  @Test("RTF-only and multi-item file URLs round-trip and decode identically across live and held reads")
  func rtfOnlyAndMultiItemFilesRoundTripAndDecode() async throws {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let rtf = try NSAttributedString(string: "Formatted\nSnippet").data(
      from: NSRange(location: 0, length: 17),
      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    board.clearContents()
    #expect(board.setData(rtf, forType: .rtf))

    let livePlain = await PasteService.boundedReadPlainText(from: board)
    #expect(livePlain == .text("Formatted\nSnippet"))

    let rtfSnapshot = try #require(await PasteService.saveClipboard(from: board))
    #expect(PasteService.plainText(fromItems: rtfSnapshot.items) == .text("Formatted\nSnippet"))

    // Inherited pending snapshot must agree with live read even when board holds temporary dictation.
    let pasteCount = PasteService.copyToClipboardReturningChangeCount(
      "temporary dictation", to: board, kind: .temporary).changeCount
    ClipboardCleanup.scheduleRestore(
      rtfSnapshot, changeCountAfterPaste: pasteCount, markTransient: true, tier: .cgEvent, on: board)
    #expect(await ClipboardCleanup.userPlainText(from: board) == "Formatted\nSnippet")
    ClipboardCleanup.resetPendingForTests()

    // Multi-item file URLs round-trip cleanly.
    let urls = [
      TestTemporaryDirectory.url.appendingPathComponent("ew-file-a") as NSURL,
      TestTemporaryDirectory.url.appendingPathComponent("ew-file-b") as NSURL,
    ]
    board.clearContents()
    #expect(board.writeObjects(urls))
    let filesSnapshot = try #require(await PasteService.saveClipboard(from: board))
    #expect(filesSnapshot.items.count == 2)

    let afterWrite = PasteService.copyToClipboardReturningChangeCount(
      "temp overwrite", to: board, kind: .temporary).changeCount
    #expect(
      PasteService.restoreClipboard(
        filesSnapshot, changeCountAfterPaste: afterWrite, markTransient: false, on: board))
    #expect(board.pasteboardItems?.count == 2)
  }

  @MainActor
  @Test("Post-capture destination revalidation blocks window switch and suppresses newer clipboard copies")
  func postCaptureRevalidationBlocksWindowSwitchAndNewerCopy() {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("initial", forType: .string)

    let ax = PastedRegionFakeAX()
    let scheduler = PastedRegionFakeScheduler()
    let app = NSRunningApplication.current
    let pid = app.processIdentifier
    let expectedWindow = AXUIElementCreateApplication(pid + 20_000)
    let switchedWindow = AXUIElementCreateApplication(pid + 20_001)
    ax.runningPIDs = [pid]
    ax.frontmost = pid
    ax.focusedWindows[pid] = .window(expectedWindow)

    let executor = PasteCascadeExecutor(
      pasteboard: board, policy: .baseline, revealPatience: nil,
      landingAX: ax, landingScheduler: scheduler)
    let request = PasteDeliveryRequest(
      legacyText: "dictation", repairedText: nil, caretContext: nil,
      candidateDeletesDictatedText: false, targetApp: app, targetElement: nil,
      targetElementIsRetried: false, restoreClipboardAfterPaste: true,
      keepDictationsOutOfClipboardHistory: false, terminalBudget: nil)
    let payload: (text: String, kind: PasteService.PastePayloadKind) = ("dictation", .legacy)

    // 1. User switches windows during capture suspension -> refused cleanly before write.
    let count1 = board.changeCount
    let gen1 = ClipboardCleanup.deliveryGeneration
    ax.focusedWindows[pid] = .window(switchedWindow)
    let switchedResult = executor.revalidateDestinationAfterSnapshotCapture(
      capture: .unavailableOnStableBoard,
      captureSuspended: true,
      tier: .cgEvent,
      stage: "cgevent",
      app: app,
      target: .window(expectedWindow),
      request: request,
      tier1BoundTheTarget: false,
      bundleId: app.bundleIdentifier ?? "test",
      requireCapturedFocus: false,
      checkOmnibox: false,
      preSnapshotBoardCount: count1,
      preSnapshotGeneration: gen1,
      preSnapshotBoardID: ObjectIdentifier(board),
      initialPayload: payload,
      original: nil)
    if case .refused(_, let isWindowRefusal) = switchedResult {
      #expect(isWindowRefusal)
    } else {
      Issue.record("Expected window switch refusal, got \(switchedResult)")
    }

    // 2. Window stays valid, but user copies newer text during capture suspension -> suppressed.
    ax.focusedWindows[pid] = .window(expectedWindow)
    let count2 = board.changeCount
    let gen2 = ClipboardCleanup.deliveryGeneration
    board.clearContents()
    board.setString("user copied during read", forType: .string)
    let newerCopyResult = executor.revalidateDestinationAfterSnapshotCapture(
      capture: .unavailableOnStableBoard,
      captureSuspended: true,
      tier: .appleScript,
      stage: "applescript",
      app: app,
      target: .window(expectedWindow),
      request: request,
      tier1BoundTheTarget: false,
      bundleId: app.bundleIdentifier ?? "test",
      requireCapturedFocus: false,
      checkOmnibox: false,
      preSnapshotBoardCount: count2,
      preSnapshotGeneration: gen2,
      preSnapshotBoardID: ObjectIdentifier(board),
      initialPayload: payload,
      original: nil)
    if case .suppressed = newerCopyResult {
      // Expected newer-copy suppression
    } else {
      Issue.record("Expected newer copy suppression, got \(newerCopyResult)")
    }
  }

  @MainActor
  @Test(
    "A capture that did not suspend proceeds with the exact original arrival capture",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5311"))
  func postCaptureRevalidationKeepsOriginalWhenNotSuspended() {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let ax = PastedRegionFakeAX()
    let scheduler = PastedRegionFakeScheduler()
    let app = NSRunningApplication.current
    let executor = PasteCascadeExecutor(
      pasteboard: board, policy: .baseline, revealPatience: nil, landingAX: ax,
      landingScheduler: scheduler)
    let request = PasteDeliveryRequest(
      legacyText: "dictation", repairedText: nil, caretContext: nil,
      candidateDeletesDictatedText: false, targetApp: app, targetElement: nil,
      targetElementIsRetried: false, restoreClipboardAfterPaste: true,
      keepDictationsOutOfClipboardHistory: false, terminalBudget: nil)
    let original = PasteArrivalCapture.editOnly(
      pid: app.processIdentifier, bundleID: nil, payload: "dictation", ax: ax,
      scheduler: scheduler)
    let result = executor.revalidateDestinationAfterSnapshotCapture(
      capture: .unavailableOnStableBoard, captureSuspended: false, tier: .cgEvent,
      stage: "cgevent", app: app, target: .window(AXUIElementCreateApplication(1)),
      request: request, tier1BoundTheTarget: false, bundleId: "test",
      requireCapturedFocus: false, checkOmnibox: false, preSnapshotBoardCount: 0,
      preSnapshotGeneration: 0, preSnapshotBoardID: ObjectIdentifier(board),
      initialPayload: ("dictation", .legacy), original: original)
    guard case .proceed(_, .none, let arrival?) = result else {
      Issue.record("Expected .proceed with no fresh gate and a capture, got \(result)")
      return
    }
    #expect(arrival === original, "the tier commits the capture it prepared")
  }

  @MainActor
  @Test("Concurrent main-actor NSPasteboard writes alongside off-main HIServices reads produce zero torn snapshots")
  func concurrentMainActorWritesAndOffMainReadsRemainCoherent() async throws {
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    for iteration in 0..<25 {
      let textA = "coherent-A-\(iteration)"
      let textB = "coherent-B-\(iteration)"
      PasteService.copyToClipboard(textA, to: board, kind: .kept)

      let readTask = Task { @MainActor in
        await PasteService.boundedSaveClipboard(from: board, maximumBytes: nil)
      }
      if iteration.isMultiple(of: 2) {
        await Task.yield()
      }
      // Mutate immediately on MainActor while the off-main HIServices reader is running.
      PasteService.copyToClipboard(textB, to: board, kind: .kept)
      let outcome = await readTask.value

      switch outcome {
      case .captured(let snapshot):
        if case .text(let value) = PasteService.plainText(fromItems: snapshot.items) {
          #expect(value == textA || value == textB)
        } else {
          Issue.record("Torn non-text snapshot on iteration \(iteration)")
        }
      case .changedDuringRead:
        // Expected when @MainActor overwrite raced mid-read.
        break
      case .unreadable, .timedOut, .busy, .exceededBytes, .cancelled:
        Issue.record("Unexpected read outcome on local concurrent write: \(outcome)")
      }
    }
  }

  @MainActor
  @Test("Delivery snapshot and manual paste preserve only declared clipboard formats")
  func deliveryAndManualPastePreserveDeclaredFormatsOnly() async throws {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let customType = NSPasteboard.PasteboardType("com.example.custom")
    func writeUserBoard() {
      board.clearContents()
      let item = NSPasteboardItem()
      item.setData(Data("user text".utf8), forType: .string)
      item.setData(Data([1, 2, 3, 4]), forType: customType)
      #expect(board.writeObjects([item]))
    }

    // 1. Production delivery path (`ClipboardCleanup.snapshotForDelivery`) must not synthesize extra types.
    writeUserBoard()
    let expectedTypes = (board.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) }.sorted()
    let capture = await ClipboardCleanup.snapshotForDelivery(from: board)
    guard case .captured(let deliverySnapshot) = capture else {
      Issue.record("Expected .captured from snapshotForDelivery, got \(capture)")
      return
    }
    let afterDeliveryWrite = PasteService.copyToClipboardReturningChangeCount(
      "delivered", to: board, kind: .temporary).changeCount
    #expect(
      PasteService.restoreClipboard(
        deliverySnapshot, changeCountAfterPaste: afterDeliveryWrite, markTransient: false,
        on: board))
    let restoredDeliveryTypes = (board.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) }
      .sorted()
    #expect(restoredDeliveryTypes == expectedTypes)

    // 2. Manual paste path (`ClipboardCleanup.manualPasteWithResult` default reader) preserves exact types on restore.
    ClipboardCleanup.testDelayOverrideMs = 1
    defer { ClipboardCleanup.testDelayOverrideMs = nil }
    writeUserBoard()
    let pasteResult = await ClipboardCleanup.manualPasteWithResult(
      text: "manual paste", restore: true, markTransient: false, on: board,
      dispatch: { .posted })
    #expect(pasteResult == .dispatched)
    if let pendingTask = ClipboardCleanup.pendingTaskForTests() {
      await pendingTask.value
    }
    let restoredManualTypes = (board.pasteboardItems ?? []).flatMap { $0.types.map(\.rawValue) }
      .sorted()
    #expect(restoredManualTypes == expectedTypes)
  }

  @MainActor
  @Test("Inherited RTF pending snapshot decodes off MainActor under bounded budget")
  func inheritedRTFPendingDecodesOffMainActorUnderBudget() async throws {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }

    let rtf = try NSAttributedString(string: "Inherited\nRTF").data(
      from: NSRange(location: 0, length: 13),
      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
    let heldSnapshot = ClipboardSnapshot(items: [[.rtf: rtf]], changeCount: board.changeCount)
    let after = PasteService.copyToClipboardReturningChangeCount(
      "our temporary payload", to: board, kind: .temporary).changeCount
    ClipboardCleanup.scheduleRestore(
      heldSnapshot, changeCountAfterPaste: after, markTransient: true, tier: .cgEvent, on: board)

    // Verify `userPlainText` runs decoding off @MainActor through `ClipboardCleanup` and `ClipboardReadLane`.
    let decoded = await ClipboardCleanup.userPlainText(from: board)
    #expect(decoded == "Inherited\nRTF")

    // Verify held snapshot decoding still succeeds even when `sharedClipboardReadLane` is occupied (.busy).
    let laneOccupied = OSAllocatedUnfairLock(initialState: false)
    let holdEnded = OSAllocatedUnfairLock(initialState: false)
    let releaseOccupied = DispatchSemaphore(value: 0)
    defer { releaseOccupied.signal() }
    let holdTask = Task {
      let res = await PasteService.sharedClipboardReadLane.bounded(bound: .seconds(2.0)) { _, _ in
        laneOccupied.withLock { $0 = true }
        _ = releaseOccupied.wait(timeout: .now() + 2.0)
        return "held"
      }
      holdEnded.withLock { $0 = true }
      return res
    }
    let occupyDeadline = ContinuousClock.now + .seconds(2.0)
    while !laneOccupied.withLock({ $0 }) && !holdEnded.withLock({ $0 })
      && ContinuousClock.now < occupyDeadline
    {
      try await Task.sleep(for: .milliseconds(5))
    }
    try #require(
      laneOccupied.withLock { $0 }, "sharedClipboardReadLane did not admit hold task within 2s")
    let heldDecodedWhileReadLaneBusy = await ClipboardCleanup.userPlainText(from: board)
    #expect(
      !holdEnded.withLock { $0 },
      "Hold on sharedClipboardReadLane must remain active through held decoding")
    releaseOccupied.signal()
    let holdOutcome = await holdTask.value
    if case .value("held") = holdOutcome {
      // Expected
    } else {
      Issue.record("Expected hold on sharedClipboardReadLane to finish cleanly, got \(holdOutcome)")
    }
    #expect(heldDecodedWhileReadLaneBusy == "Inherited\nRTF")

    // Verify `boundedPlainText` drops an over-budget late decode cleanly without touching @MainActor.
    let slowClockLock = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    let startInstant = slowClockLock.withLock { $0 }
    let slowLane = ClipboardReadLane(
      scheduleDeadline: { _, _ in nil },
      now: { slowClockLock.withLock { $0 } })
    let timedOutResult = await PasteService.boundedPlainText(
      fromItems: heldSnapshot.items,
      timeoutSeconds: 0.5,
      lane: slowLane)
    // First call succeeds fast; advance clock past deadline during a pre-expired instant check via lane.
    #expect(timedOutResult == .text("Inherited\nRTF"))
    slowClockLock.withLock { $0 = startInstant }
    let expiredOutcome = await slowLane.bounded(bound: .milliseconds(500)) { _, _ in
      slowClockLock.withLock { $0 = startInstant + .seconds(2) }
      return PasteService.plainText(fromItems: heldSnapshot.items)
    }
    if case .timedOut = expiredOutcome {
      // Expected budget enforcement when decoding overruns deadline
    } else {
      Issue.record("Expected .timedOut for over-budget RTF decode, got \(expiredOutcome)")
    }
  }

  @MainActor
  @Test("ClipboardWriteReceipt with lostOwnership never overwrites concurrent newer clipboard")
  func writeReceiptLostOwnershipRefusesRollbackAndOwnsBoard() async {
    ClipboardCleanup.resetPendingForTests()
    defer { ClipboardCleanup.resetPendingForTests() }

    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    board.clearContents()
    board.setString("initial user text", forType: .string)
    let before = board.changeCount

    let losingWrite: @MainActor (String, NSPasteboard, PasteService.WriteKind) -> ClipboardWriteReceipt = {
      _, targetBoard, _ in
      // Simulate clearContents() advancing once, then another writer winning the board concurrently.
      let ourClear = targetBoard.clearContents()
      targetBoard.clearContents()
      targetBoard.setString("concurrent newer copy", forType: .string)
      return ClipboardWriteReceipt(wrote: false, changeCount: ourClear, lostOwnership: true)
    }

    let pasteResult = await ClipboardCleanup.manualPasteWithResult(
      text: "dictation paste", restore: true, markTransient: true, on: board,
      write: losingWrite, dispatch: { .posted })
    #expect(pasteResult == .clipboardBusy)
    #expect(board.string(forType: .string) == "concurrent newer copy")

    board.clearContents()
    board.setString("before copy", forType: .string)
    let copyResult = await ClipboardCleanup.manualCopy(
      text: "dictation copy", on: board, write: losingWrite)
    #expect(copyResult == .clipboardBusy)
    #expect(board.string(forType: .string) == "concurrent newer copy")
    #expect(!ClipboardWriteReceipt(wrote: false, changeCount: before + 1, lostOwnership: true).ownsBoard(on: board, previousCount: before))
  }
}

// MARK: - Helpers

private final class MainActorHeartbeatWatchdog: @unchecked Sendable {
  private let queue = DispatchQueue(label: "com.enviouswispr.test.watchdog")
  private let lock = NSLock()
  private let killPidOnTimeout: pid_t
  private let timeoutSeconds: Double
  private var heartbeats = 0
  private var watchdogFired = false
  private var cancelled = false
  private var timer: DispatchSourceTimer?

  init(killPidOnTimeout: pid_t, timeoutSeconds: Double) {
    self.killPidOnTimeout = killPidOnTimeout
    self.timeoutSeconds = timeoutSeconds
  }

  func start() {
    let deadlineTimer = DispatchSource.makeTimerSource(queue: queue)
    deadlineTimer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
    let started = ContinuousClock.now
    deadlineTimer.setEventHandler { [weak self] in
      guard let self else { return }
      let isCancelled = self.lock.withLock { self.cancelled }
      if isCancelled {
        deadlineTimer.cancel()
        return
      }
      DispatchQueue.main.async { [weak self] in
        guard let self else { return }
        self.lock.withLock {
          if !self.cancelled { self.heartbeats += 1 }
        }
      }
      if ContinuousClock.now - started >= .seconds(self.timeoutSeconds) {
        let shouldFire = self.lock.withLock { () -> Bool in
          guard !self.cancelled && !self.watchdogFired else { return false }
          self.watchdogFired = true
          return true
        }
        if shouldFire {
          kill(self.killPidOnTimeout, SIGCONT)
          kill(self.killPidOnTimeout, SIGKILL)
        }
        deadlineTimer.cancel()
      }
    }
    lock.withLock { self.timer = deadlineTimer }
    deadlineTimer.resume()
  }

  func stopAndCollect() -> (heartbeats: Int, watchdogFired: Bool) {
    lock.withLock {
      cancelled = true
      timer?.cancel()
      timer = nil
      return (heartbeats, watchdogFired)
    }
  }

  func cancel() {
    _ = stopAndCollect()
  }
}

private final class StoppedPasteboardProviderProcess: @unchecked Sendable {
  private static let cachedBinaryURL = OSAllocatedUnfairLock<URL?>(initialState: nil)

  let process: Process
  var pid: pid_t { process.processIdentifier }
  private let stdoutHandle: FileHandle
  private let lineLock = NSLock()
  private var lines: [String] = []
  private var stopped = false

  private init(process: Process, stdoutHandle: FileHandle) {
    self.process = process
    self.stdoutHandle = stdoutHandle
    stdoutHandle.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      guard !data.isEmpty, let chunk = String(data: data, encoding: .utf8) else { return }
      self?.appendLines(chunk)
    }
  }

  private func appendLines(_ chunk: String) {
    lineLock.withLock {
      for part in chunk.split(separator: "\n", omittingEmptySubsequences: true) {
        lines.append(String(part))
      }
    }
  }

  private func hasLine(_ prefix: String) -> Bool {
    lineLock.withLock { lines.contains { $0.hasPrefix(prefix) } }
  }

  static func spawn(boardName: String, text: String) throws -> StoppedPasteboardProviderProcess {
    let binary = try helperBinaryURL()
    let process = Process()
    process.executableURL = binary
    process.arguments = [boardName, text]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try process.run()
    return StoppedPasteboardProviderProcess(process: process, stdoutHandle: pipe.fileHandleForReading)
  }

  @MainActor
  func waitForReady(
    on board: NSPasteboard, initialChangeCount: Int, timeoutSeconds: Double = 5.0
  ) async throws {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    while ContinuousClock.now < deadline {
      if hasLine("READY") && board.changeCount != initialChangeCount { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    throw NSError(domain: "StoppedPasteboardProviderProcess", code: 1, userInfo: [
      NSLocalizedDescriptionKey: "Child provider did not publish promise within \(timeoutSeconds)s",
    ])
  }

  func waitForPromised(timeoutSeconds: Double) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(timeoutSeconds)
    while ContinuousClock.now < deadline {
      if hasLine("PROMISED") { return true }
      try? await Task.sleep(for: .milliseconds(20))
    }
    return hasLine("PROMISED")
  }

  func stop() {
    stopped = true
    kill(pid, SIGSTOP)
  }

  func resume() {
    if stopped {
      kill(pid, SIGCONT)
      stopped = false
    }
  }

  func cleanup() {
    resume()
    stdoutHandle.readabilityHandler = nil
    if process.isRunning {
      kill(pid, SIGKILL)
    }
    process.waitUntilExit()
  }

  private static func helperBinaryURL() throws -> URL {
    if let cached = cachedBinaryURL.withLock({ $0 }),
      FileManager.default.isExecutableFile(atPath: cached.path)
    {
      return cached
    }
    let dir = TestTemporaryDirectory.url
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let sourceURL = dir.appendingPathComponent("ew_pasteboard_provider_\(ProcessInfo.processInfo.processIdentifier).swift")
    let binURL = dir.appendingPathComponent("ew_pasteboard_provider_\(ProcessInfo.processInfo.processIdentifier)")
    let source = """
      import AppKit
      import Foundation

      final class Provider: NSObject, NSPasteboardItemDataProvider {
        let text: String
        init(text: String) { self.text = text }
        func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
          print("PROMISED \\(type.rawValue)")
          fflush(stdout)
          item.setString(text, forType: type)
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { exit(0) }
        }
        func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
      }

      let args = CommandLine.arguments
      guard args.count >= 3 else { exit(2) }
      let board = NSPasteboard(name: .init(args[1]))
      let provider = Provider(text: args[2])
      let item = NSPasteboardItem()
      item.setDataProvider(provider, forTypes: [.string])
      board.clearContents()
      guard board.writeObjects([item]) else { exit(3) }
      DispatchQueue.main.async {
        print("READY")
        fflush(stdout)
      }
      DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { exit(0) }
      RunLoop.main.run()
      """
    try source.write(to: sourceURL, atomically: true, encoding: .utf8)
    let compiler = Process()
    compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    compiler.arguments = ["swiftc", "-O", sourceURL.path, "-o", binURL.path]
    let errPipe = Pipe()
    compiler.standardError = errPipe
    try compiler.run()
    compiler.waitUntilExit()
    guard compiler.terminationStatus == 0 else {
      let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
      throw NSError(domain: "StoppedPasteboardProviderProcess", code: 4, userInfo: [
        NSLocalizedDescriptionKey: "swiftc failed: \(msg)",
      ])
    }
    cachedBinaryURL.withLock { $0 = binURL }
    return binURL
  }
}
