import AppKit
import Testing

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

// MARK: - ClipboardCleanupTests (#2197)
//
// Every case drives an ISOLATED pasteboard (`pasteboardWithUniqueName`), never
// `NSPasteboard.general` — the developer's real clipboard is not a fixture
// (`ClipboardIsolationFreezeTests`, #2146).
//
// No case sleeps to decide the subject is finished. `awaitPendingCleanup()` and
// `cancelPendingAndAwait()` both await the subject's own task, including the
// case that proves cleanup was ABANDONED — a cancelled task still runs to
// completion, so its completion is a real signal
// (testing-philosophy.md RULE: never-guess-when-the-subject-is-finished).

/// Product Outcome: when these fail, the user's clipboard is not returned, or is
/// replaced with the wrong thing.
@Suite(
  "Clipboard cleanup scheduling (#2197)", .tags(.productOutcome), .serialized,
  .clipboardCleanupExclusive)
@MainActor
struct ClipboardCleanupTests {

  private static let fast = 5  // ms

  // Board access here is deliberately plain AppKit, NOT `PasteService`.
  //
  // `ClipboardIsolationFreezeTests` allows exactly one suite to touch
  // clipboard-capable `PasteService` entry points, and widening that allowlist
  // to admit this file would weaken the guard for every future test in it. These
  // helpers need none of that capability: they set up and read an isolated
  // board, which AppKit does directly.
  private func put(_ text: String, on pb: NSPasteboard) {
    pb.clearContents()
    pb.setString(text, forType: .string)
  }

  private func snapshot(of pb: NSPasteboard) -> ClipboardSnapshot {
    ClipboardSnapshot(
      items: pb.string(forType: .string).map { [[.string: Data($0.utf8)]] } ?? [],
      changeCount: pb.changeCount)
  }

  private func string(_ snapshot: ClipboardSnapshot) -> String? {
    snapshot.items.first?[.string].map { String(decoding: $0, as: UTF8.self) }
  }

  private func string(_ capture: ClipboardCleanup.DeliverySnapshotCapture) -> String? {
    capture.snapshot.flatMap { string($0) }
  }

  private func board(holding text: String) -> NSPasteboard {
    let pb = NSPasteboard.withUniqueName()
    put(text, on: pb)
    return pb
  }

  private func withFastCleanup(_ body: () async -> Void) async {
    ClipboardCleanup.resetPendingForTests()
    ClipboardCleanup.testDelayOverrideMs = Self.fast
    await body()
    ClipboardCleanup.resetPendingForTests()
    ClipboardCleanup.testDelayOverrideMs = nil
  }

  // MARK: The change itself

  @Test("The user's clipboard is still restored, with the same content")
  func restoresAfterTheDelay() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)

      put("our dictated payload", on: pb)
      let afterOurWrite = pb.changeCount

      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: afterOurWrite, markTransient: false, tier: .cgEvent, on: pb)

      // The point of the change: the caller is NOT blocked, so our payload is
      // still on the board the instant after scheduling.
      #expect(pb.string(forType: .string) == "our dictated payload")

      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "the user's own clipboard")
    }
  }

  @Test("A board the user changed during the window is left alone")
  func declinesWhenTheBoardMoved() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      let afterOurWrite = pb.changeCount

      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: afterOurWrite, markTransient: false, tier: .cgEvent, on: pb)
      // The user copies something while we wait.
      put("something the user just copied", on: pb)

      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "something the user just copied")
    }
  }

  // MARK: The takeover (#2465)
  //
  // Quick Add's clipboard fallback writes to the board for a reason that is not a delivery, so it
  // needs the same preservation `snapshotForDelivery` gives a delivery plus two things a delivery
  // does not: the pending operation CONSUMED rather than read, and a baseline that is the board's
  // current count rather than the snapshot's. Both differences are defects if they are wrong, and
  // both are invisible from a happy-path run.

  /// **The baseline must be the board's CURRENT count, never the snapshot's**, which is the reason
  /// this API exists at all rather than callers using `snapshotForDelivery`.
  ///
  /// Staged with a STALE pending cleanup, because that is now the only way a takeover proceeds with
  /// pending work present: a FRESH one refuses outright, since its target is still reading the
  /// board. The stale case is what still exercises the numbers.
  @Test("The takeover's baseline is the board's current count, not the snapshot's")
  func takeoverBaselineIsTheCurrentCount() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)
      put("something the user just copied", on: pb)   // the board moves; pending goes stale

      guard
        case .granted(let payload, let baseline, let token) = await ClipboardCleanup.beginTakeover(
          maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("a stale pending cleanup must not block the takeover")
        return
      }
      #expect(string(payload) == "something the user just copied")

      // The snapshot's own count is from when the DICTATION snapshot was taken, so a poll comparing
      // against it would read "something changed" on its very first look.
      #expect(baseline == pb.changeCount)
      #expect(baseline != snapshot.changeCount, "or the two numbers are indistinguishable here")
      ClipboardCleanup.endTakeover(token)

      // **KNOWN GAP, stated rather than papered over with a test that cannot see it.** The payload
      // and the baseline are also required to describe the SAME MOMENT, which `beginTakeover`
      // enforces by reading the count, building the payload, and reading the count again. No
      // single-threaded test can distinguish that from the torn version — the same reason
      // `validation-discipline.md` gives for why a contract test cannot tell an atomic primitive
      // from check-then-act. Racing a writer against the takeover is filed on #2469.
    }
  }

  /// **A granted takeover CONSUMES the stale pending restore, so nothing fires on top of it.**
  ///
  /// `snapshotForDelivery` would leave it armed, because a delivery goes on to schedule its own
  /// cleanup which supersedes it. This caller schedules nothing, so a surviving restore fires on
  /// top of the board it just handed back.
  @Test("A granted takeover consumes the stale pending restore")
  func takeoverConsumesStalePendingCleanup() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)
      put("something the user just copied", on: pb)
      #expect(ClipboardCleanup.hasPending)

      guard case .granted(_, _, let token) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("a stale pending cleanup must not block the takeover")
        return
      }

      // **Asserted AFTER releasing the takeover, and the indirection is the point.** `hasPending`
      // is the union of "a cleanup is scheduled" and "a takeover is in flight", so during one it is
      // true for a reason that says nothing about the pending RESTORE. Releasing removes only the
      // takeover's half, so a `false` here can only mean the restore was consumed.
      ClipboardCleanup.endTakeover(token)
      #expect(!ClipboardCleanup.hasPending, "an armed restore would overwrite the fallback's work")

      put("the copied word", on: pb)
      #expect(pb.string(forType: .string) == "the copied word")
    }
  }

  @Test("A takeover refused on budget leaves the pending restore exactly as it found it")
  func takeoverRefusedOnBudgetDoesNotDamagePendingWork() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)

      // **The board moves, which makes the pending value stale and sends the takeover down the
      // branch that READS the board.** That is the only branch a budget can refuse: the other two
      // return a value already held in memory, where bounding saves nothing and refusing would
      // decline to hand back a clipboard we are holding anyway.
      //
      // This scenario is what the row needs after #2465's confirming round moved the budget from a
      // post-hoc measurement into the snapshot itself. Before that, ANY pending state plus a tiny
      // budget produced a refusal; now the refusal has one route and the test has to take it.
      put("something the user just copied", on: pb)

      // Refusing must not tear down state we declined to take responsibility for: a caller that
      // gets nothing back has nothing to restore, so if the pending work were cancelled here the
      // user's clipboard would be gone with no owner left.
      guard case .clipboardTooLarge = await ClipboardCleanup.beginTakeover(maximumBytes: 1, from: pb)
      else {
        Issue.record("a one-byte budget must refuse on the board-reading branch")
        return
      }
      #expect(ClipboardCleanup.hasPending, "the refusal cancelled work it was not taking over")

      // And the pending cleanup, left armed, still declines on its own terms because the board
      // moved — so the user's newer copy survives, which is the outcome the arming exists to allow.
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "something the user just copied")
    }
  }

  @Test("The budget counts EVERY representation, not just the readable one")
  func takeoverBudgetCountsEveryRepresentation() async {
    await withFastCleanup {
      let pb = NSPasteboard.withUniqueName()
      pb.clearContents()
      let item = NSPasteboardItem()
      item.setData(Data("word".utf8), forType: .string)
      // A large non-text representation beside a tiny string. Measuring the string alone would let
      // this through as "small" and then hold the whole thing in memory.
      item.setData(Data(repeating: 0, count: 64 * 1024), forType: .tiff)
      pb.writeObjects([item])

      guard case .clipboardTooLarge = await ClipboardCleanup.beginTakeover(maximumBytes: 8 * 1024, from: pb)
      else {
        Issue.record("a 64 KB image under an 8 KB budget must refuse")
        return
      }
      // **The budget bounds what we TOUCH, not what we keep (#2465, confirming round).** It used to
      // snapshot everything and measure afterwards, so a large image was fully materialized on the
      // main actor before the budget got a say; `boundedSaveClipboard` now stops at the
      // representation that crosses the line.
      //
      // Exercised THROUGH `beginTakeover` rather than by calling that function here, deliberately.
      // `ClipboardIsolationFreezeTests` permits exactly one suite to touch clipboard-capable
      // `PasteService` entry points, and it refused this file when the call was written directly —
      // correctly, since widening the allowlist to admit this suite would weaken the guard for
      // every future test in it. The real caller is the subject anyway.
      // The pair, or the row above passes against a budget check that refuses everything.
      guard case .granted = await ClipboardCleanup.beginTakeover(maximumBytes: 1 << 20, from: pb) else {
        Issue.record("the same clipboard must be accepted under a budget that fits it")
        return
      }
    }
  }

  /// **The two clipboard transactions are two owners of one board, and only one used to be
  /// visible.** Quick Add's fallback holds the board across awaits, so a dictation can reach its
  /// paste in the middle of one. Before #2465's confirming round the takeover cleared `pending` and
  /// registered nothing, so a delivery beginning mid-fallback saw an idle `ClipboardCleanup`.
  ///
  /// Product Outcome, and it is the one this codebase exists to prevent: the delivery photographs a
  /// board mid-transaction, Quick Add reads the DICTATION's payload as the target app's Copy
  /// response, and its restore then pulls that payload off the board before the target app has read
  /// the paste already posted. Wrong text in the user's document, reached through a limb.
  @Test("A delivery starting mid-takeover inherits the user's clipboard, never the board")
  func aDeliveryDuringATakeoverInheritsRatherThanPhotographing() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")

      guard case .granted = await ClipboardCleanup.beginTakeover(maximumBytes: 1 << 20, from: pb) else {
        Issue.record("the takeover was refused on a small clipboard")
        return
      }
      // The fallback has written to the board: this is the target app's Copy response.
      put("the copied word", on: pb)

      // A dictation reaches its paste now. Photographing the board would save "the copied word" as
      // the user's clipboard and hand it back to them later.
      #expect(string(await ClipboardCleanup.snapshotForDelivery(from: pb)) == "the user's own clipboard")
    }
  }

  /// The other half, and the half that prevents the wrong-text paste: the takeover must LEARN it
  /// lost the board, so it abandons instead of restoring over the dictation's payload.
  @Test("A takeover that lost the board to a delivery is told, once")
  func aSupersededTakeoverIsTold() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")

      guard case .granted(_, _, let token) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("the takeover was refused on a small clipboard")
        return
      }
      #expect(!ClipboardCleanup.wasSuperseded(token), "nothing has claimed the board yet")

      _ = await ClipboardCleanup.snapshotForDelivery(from: pb)
      #expect(ClipboardCleanup.wasSuperseded(token), "the holder would restore over the dictation")

      // And releasing clears it, so a later takeover cannot inherit this one's verdict.
      ClipboardCleanup.endTakeover(token)
      #expect(!ClipboardCleanup.wasSuperseded(token))
    }
  }

  /// **The restore-OFF delivery path writes the board and never snapshots, so it needed its own
  /// way to say so.** `snapshotForDelivery` runs only when `restoreClipboardAfterPaste` is on; with
  /// the setting off a delivery writes and schedules a legacy rewrite without asking this type
  /// anything. A takeover in flight would never learn it lost the board and would restore over a
  /// payload the target app had not read yet — the same wrong-text failure, reached through a
  /// SETTING rather than through timing.
  ///
  /// Found by sweeping the concurrency axis after round 5 named it, rather than by a later round.
  @Test("A delivery that does not snapshot still takes the board from a takeover")
  func aDeliveryWithRestoreOffStillSupersedes() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")

      guard case .granted(_, _, let token) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("the takeover was refused on a small clipboard")
        return
      }

      // This is the whole restore-off delivery path's interaction with this type.
      ClipboardCleanup.deliveryClaimsBoard()

      #expect(
        ClipboardCleanup.wasSuperseded(token),
        "a delivery that never snapshots still writes the board, and the holder must abandon")
      #expect(!ClipboardCleanup.hasPending, "the takeover is released, not merely flagged")
    }
  }

  /// **A second takeover REFUSES rather than replacing the first, and the case it returns matters.**
  ///
  /// Overwriting would leave the first token unmarked, so its owner passes `wasSuperseded`, fails to
  /// clear the newer takeover because the ids differ, and restores over work it does not own.
  ///
  /// Production cannot reach this — both Quick Add doors sit behind one flag in `QuickAddWiring` —
  /// and that is exactly why the primitive says no rather than relying on a convention one layer up
  /// in another module. `tools-and-apps.md` RULE: a-harness-that-ACTS-on-a-shared-resource-must-
  /// refuse-not-choose is about precisely this.
  @Test("A second takeover is refused, with a case that does not claim a size problem")
  func aSecondTakeoverIsRefused() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")

      guard case .granted(_, _, let first) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("the first takeover was refused on a small clipboard")
        return
      }

      guard case .alreadyInFlight = await ClipboardCleanup.beginTakeover(maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("a second takeover replaced the first instead of refusing")
        return
      }

      // And the first is untouched: still in flight, still not superseded, still its own token.
      #expect(!ClipboardCleanup.wasSuperseded(first))
      #expect(ClipboardCleanup.hasPending)

      ClipboardCleanup.endTakeover(first)
      // The pair: once released, a takeover is available again.
      guard case .granted(_, _, let second) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("a released takeover must be re-grantable")
        return
      }
      ClipboardCleanup.endTakeover(second)
    }
  }

  /// The pair: with no takeover in flight this is a no-op, so the restore-off path pays nothing and
  /// cannot corrupt state that is not there.
  @Test("Claiming the board with nothing in flight changes nothing")
  func claimingWithNoTakeoverIsANoOp() async {
    await withFastCleanup {
      ClipboardCleanup.deliveryClaimsBoard()
      #expect(!ClipboardCleanup.hasPending)
    }
  }

  /// **A takeover REFUSES while a dictation paste is still being read, and this is the sharpest edge
  /// the whole feature has.**
  ///
  /// A fresh pending cleanup means a dictation just wrote the board and the target application is
  /// reading it asynchronously — the entire reason `clipboardRestoreDelayMs` exists. An earlier
  /// version CANCELLED that cleanup and granted, and the caller then posted a Copy that replaced the
  /// board before the target had read the paste already sent to it.
  ///
  /// Product Outcome, and it is the wrong-text failure from the other direction: not restoring too
  /// late, but overwriting too early. Heart and limbs decides it — the limb does not run.
  @Test("A takeover refuses while a dictation paste is still being read")
  func aTakeoverRefusesWhileAPasteIsMidRead() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)

      guard case .deliveryInFlight = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("the takeover took a board a target is still reading")
        return
      }

      // And the refusal left the delivery's cleanup ARMED, because refusing must not damage the
      // state it declined to take.
      #expect(ClipboardCleanup.hasPending)
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "the user's own clipboard")
    }
  }

  /// The pair, and it is what stops the guard above from simply disabling the feature: a STALE
  /// pending cleanup is a different thing. Its board has already moved on, so nothing is mid-read,
  /// and the takeover proceeds with the user's CURRENT clipboard.
  @Test("A stale pending cleanup does not block a takeover")
  func aStalePendingCleanupDoesNotBlock() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)

      // The user copies something: the pending value is now stale and nothing is mid-read.
      put("something the user just copied", on: pb)

      guard case .granted(let payload, _, let token) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("a stale pending cleanup must not block the takeover")
        return
      }
      #expect(
        string(payload) == "something the user just copied",
        "and the payload is what the user actually has, not the stale held value")
      ClipboardCleanup.endTakeover(token)
    }
  }

  /// **An update installing mid-takeover loses the user's clipboard the same way the 200 ms window
  /// does**, so the property the update coordinator reads has to cover both.
  @Test("An active takeover counts as pending, so an update install is refused during one")
  func anActiveTakeoverBlocksAnUpdateInstall() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      #expect(!ClipboardCleanup.hasPending)

      guard case .granted(_, _, let token) = await ClipboardCleanup.beginTakeover(
        maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("the takeover was refused on a small clipboard")
        return
      }
      #expect(ClipboardCleanup.hasPending, "a Sparkle relaunch here takes the clipboard with it")

      ClipboardCleanup.endTakeover(token)
      #expect(!ClipboardCleanup.hasPending)
    }
  }

  // MARK: Pending-cleanup states — the class this design had to close

  @Test(
    "A delivery starting while cleanup is pending inherits, never photographing our own payload")
  func inheritsRatherThanPhotographingOurPayload() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("dictation one", on: pb)

      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)

      // A second delivery begins before the first cleanup ran. The board still
      // holds OUR text; photographing it would save dictation one as "the user's
      // clipboard" and hand it back to them later.
      #expect(string(await ClipboardCleanup.snapshotForDelivery(from: pb)) == "the user's own clipboard")
    }
  }

  @Test("A delivery starting after the board MOVED photographs it, never a stale snapshot")
  func photographsWhenTheBoardMoved() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("dictation one", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)

      // The user copies something. The pending snapshot is now stale, and
      // inheriting it would destroy what they just copied — the inverse of the
      // bug above, and the worse one.
      put("something the user just copied", on: pb)

      #expect(
        string(await ClipboardCleanup.snapshotForDelivery(from: pb)) == "something the user just copied")
      #expect(ClipboardCleanup.hasPending == false)
    }
  }

  @Test(
    "A pending LEGACY REWRITE is inherited as its legacy text, not the repaired payload on the board"
  )
  func inheritsLegacyTextNotTheRepairedPayload() async {
    await withFastCleanup {
      let pb = NSPasteboard.withUniqueName()
      // Restore is OFF on this path, so the board holds our REPAIRED payload and
      // a rewrite to the legacy one is pending.
      put("repaired payload", on: pb)
      ClipboardCleanup.scheduleLegacyRewrite(
        legacyText: "legacy payload", submittedChangeCount: pb.changeCount,
        tier: .cgEvent, on: pb)

      #expect(string(await ClipboardCleanup.snapshotForDelivery(from: pb)) == "legacy payload")
    }
  }

  @Test("A cancelled cleanup ABANDONS its work rather than performing it early")
  func cancellationAbandons() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)

      // Cancelling must not be read as "do it now". If it were, the restore would
      // fire before the target app had read our payload — the wrong-text failure.
      // Awaiting the cancelled task is what makes this a real assertion: the task
      // has demonstrably finished, and it did not touch the board.
      await ClipboardCleanup.cancelPendingAndAwait()

      #expect(pb.string(forType: .string) == "our dictated payload")
    }
  }

  @Test("A superseded cleanup does not clear the slot that replaced it")
  func supersedeKeepsTheNewerSlot() async {
    await withFastCleanup {
      let pbA = NSPasteboard.withUniqueName()
      put("first payload", on: pbA)
      ClipboardCleanup.scheduleRestore(
        snapshot(of: pbA), changeCountAfterPaste: pbA.changeCount,
        markTransient: false, tier: .cgEvent, on: pbA)

      let pbB = NSPasteboard.withUniqueName()
      put("the user's own clipboard", on: pbB)
      let snapshotB = snapshot(of: pbB)
      put("second payload", on: pbB)
      ClipboardCleanup.scheduleRestore(
        snapshotB, changeCountAfterPaste: pbB.changeCount, markTransient: false, tier: .cgEvent, on: pbB)

      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pbB.string(forType: .string) == "the user's own clipboard")
      // And the superseded one must NOT have fired. Asserting only on pbB left
      // this test blind: a mutation run showed that removing the identity guard
      // entirely still passed, because nothing observed the older board.
      #expect(pbA.string(forType: .string) == "first payload")
      #expect(ClipboardCleanup.hasPending == false)
    }
  }

  @Test("The slot is cleared even when the restore guard DECLINES")
  func slotClearsOnDecline() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)
      // Force the guard to decline.
      put("user copied this", on: pb)

      await ClipboardCleanup.awaitPendingCleanup()
      // A slot left populated would be inherited by the next delivery AND would
      // block update installs forever, because `hasPending` gates them.
      #expect(ClipboardCleanup.hasPending == false)
    }
  }

  @Test("hasPending is true only while cleanup is outstanding")
  func hasPendingTracksTheWindow() async {
    await withFastCleanup {
      #expect(ClipboardCleanup.hasPending == false)
      let pb = board(holding: "the user's own clipboard")
      let snapshot = snapshot(of: pb)
      put("our dictated payload", on: pb)
      ClipboardCleanup.scheduleRestore(
        snapshot, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)
      #expect(ClipboardCleanup.hasPending == true)
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(ClipboardCleanup.hasPending == false)
    }
  }

  @Test("A legacy rewrite keeps its own body: it applies, and it declines on a moved board")
  func legacyRewriteKeepsItsOwnBody() async {
    await withFastCleanup {
      let pb = NSPasteboard.withUniqueName()
      put("repaired payload", on: pb)
      ClipboardCleanup.scheduleLegacyRewrite(
        legacyText: "legacy payload", submittedChangeCount: pb.changeCount,
        tier: .cgEvent, on: pb)
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "legacy payload")

      let pb2 = NSPasteboard.withUniqueName()
      put("repaired payload", on: pb2)
      ClipboardCleanup.scheduleLegacyRewrite(
        legacyText: "legacy payload", submittedChangeCount: pb2.changeCount,
        tier: .cgEvent, on: pb2)
      put("user copied this", on: pb2)
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb2.string(forType: .string) == "user copied this")
    }
  }

  // MARK: - userPlainText: the same answer, none of the side effects (#3018)
  //
  // A `{{clipboard}}` snippet needs the text `snapshotForDelivery` would select, and cannot call
  // that method: it claims the board and can cancel a pending task. AGREEMENT is the contract, so
  // these cases ARE the contract rather than a second reading of it.
  //
  // Every case builds the SAME starting state TWICE — once for the reader, once for the oracle —
  // and never calls the mutating oracle first, which would compare the reader against a world the
  // oracle had already changed.

  @Test("With nothing pending, the reader agrees with delivery and moves nothing")
  func readerAgreesWithNothingPending() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let before = pb.changeCount

      #expect(await ClipboardCleanup.userPlainText(from: pb) == "the user's own clipboard")
      #expect(pb.changeCount == before)
      #expect(ClipboardCleanup.hasPending == false)

      ClipboardCleanup.resetPendingForTests()
      let oracleBoard = board(holding: "the user's own clipboard")
      #expect(
        string(await ClipboardCleanup.snapshotForDelivery(from: oracleBoard))
          == "the user's own clipboard")
    }
  }

  @Test("With a restore pending, the reader returns the held clipboard and the restore still runs")
  func readerAgreesWithAPendingRestore() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let held = snapshot(of: pb)
      put("dictation one", on: pb)
      ClipboardCleanup.scheduleRestore(
        held, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)
      let afterScheduling = pb.changeCount

      // The board holds OUR text; the user's own clipboard is the one being held for them.
      #expect(await ClipboardCleanup.userPlainText(from: pb) == "the user's own clipboard")
      #expect(pb.changeCount == afterScheduling)
      #expect(ClipboardCleanup.hasPending, "the reader must not consume the pending restore")

      // The strongest no-mutation proof available: the restore the reader saw still fires.
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "the user's own clipboard")

      ClipboardCleanup.resetPendingForTests()
      let oraclePb = board(holding: "the user's own clipboard")
      let oracleHeld = snapshot(of: oraclePb)
      put("dictation one", on: oraclePb)
      ClipboardCleanup.scheduleRestore(
        oracleHeld, changeCountAfterPaste: oraclePb.changeCount, markTransient: false, tier: .cgEvent, on: oraclePb)
      #expect(
        string(await ClipboardCleanup.snapshotForDelivery(from: oraclePb)) == "the user's own clipboard")
    }
  }

  /// The case that separates a reader from a transaction. Both return what the user just copied;
  /// only the oracle CANCELS the stale pending work as a side effect of being asked.
  @Test("On a moved board the reader agrees, and leaves the stale pending work alone")
  func readerAgreesOnAMovedBoard() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      let held = snapshot(of: pb)
      put("dictation one", on: pb)
      ClipboardCleanup.scheduleRestore(
        held, changeCountAfterPaste: pb.changeCount, markTransient: false, tier: .cgEvent, on: pb)
      put("something the user just copied", on: pb)

      #expect(await ClipboardCleanup.userPlainText(from: pb) == "something the user just copied")
      #expect(ClipboardCleanup.hasPending, "the reader must not cancel the stale restore")
      // And the stale restore declines on its own, which is why the reader need not cancel it.
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "something the user just copied")

      ClipboardCleanup.resetPendingForTests()
      let oraclePb = board(holding: "the user's own clipboard")
      let oracleHeld = snapshot(of: oraclePb)
      put("dictation one", on: oraclePb)
      ClipboardCleanup.scheduleRestore(
        oracleHeld, changeCountAfterPaste: oraclePb.changeCount, markTransient: false, tier: .cgEvent, on: oraclePb)
      put("something the user just copied", on: oraclePb)
      #expect(
        string(await ClipboardCleanup.snapshotForDelivery(from: oraclePb))
          == "something the user just copied")
      #expect(ClipboardCleanup.hasPending == false, "the oracle consumes it; the reader does not")
    }
  }

  /// Restore is OFF on this path, so the text the reader returns is the one the rewrite will
  /// leave behind — which is OURS. Recorded rather than hidden: the promise is that the answer
  /// matches the user's clipboard, not that it can never contain our own text.
  @Test("With a legacy rewrite pending, the reader returns the legacy text, as delivery does")
  func readerAgreesWithAPendingLegacyRewrite() async {
    await withFastCleanup {
      let pb = NSPasteboard.withUniqueName()
      put("repaired payload", on: pb)
      ClipboardCleanup.scheduleLegacyRewrite(
        legacyText: "legacy payload", submittedChangeCount: pb.changeCount,
        tier: .cgEvent, on: pb)
      let afterScheduling = pb.changeCount

      #expect(await ClipboardCleanup.userPlainText(from: pb) == "legacy payload")
      #expect(pb.changeCount == afterScheduling)
      #expect(ClipboardCleanup.hasPending)

      // The rewrite the reader saw still RUNS. Cancelling it without clearing the slot would pass
      // the `hasPending` check above, so the proof is the work completing, not the flag.
      await ClipboardCleanup.awaitPendingCleanup()
      #expect(pb.string(forType: .string) == "legacy payload")
      #expect(ClipboardCleanup.hasPending == false)

      ClipboardCleanup.resetPendingForTests()
      let oraclePb = NSPasteboard.withUniqueName()
      put("repaired payload", on: oraclePb)
      ClipboardCleanup.scheduleLegacyRewrite(
        legacyText: "legacy payload", submittedChangeCount: oraclePb.changeCount,
        tier: .cgEvent, on: oraclePb)
      #expect(string(await ClipboardCleanup.snapshotForDelivery(from: oraclePb)) == "legacy payload")
    }
  }

  /// The one that would be a real defect if the reader behaved like the oracle: asking what the
  /// clipboard says must not abandon a Quick Add takeover mid-transaction.
  @Test("During a takeover the reader returns the held clipboard and does not supersede it")
  func readerAgreesDuringATakeover() async {
    await withFastCleanup {
      let pb = board(holding: "the user's own clipboard")
      guard
        case .granted(_, _, let token) = await ClipboardCleanup.beginTakeover(
          maximumBytes: 1 << 20, from: pb)
      else {
        Issue.record("the takeover was refused on a small clipboard")
        return
      }
      put("the copied word", on: pb)
      let afterTheFallbackWrote = pb.changeCount

      #expect(await ClipboardCleanup.userPlainText(from: pb) == "the user's own clipboard")
      #expect(pb.changeCount == afterTheFallbackWrote)
      #expect(!ClipboardCleanup.wasSuperseded(token), "a read must not take the board")
      #expect(ClipboardCleanup.hasPending, "the takeover is still in flight")
      ClipboardCleanup.endTakeover(token)

      ClipboardCleanup.resetPendingForTests()
      let oraclePb = board(holding: "the user's own clipboard")
      guard
        case .granted(_, _, let oracleToken) = await ClipboardCleanup.beginTakeover(
          maximumBytes: 1 << 20, from: oraclePb)
      else {
        Issue.record("the takeover was refused on a small clipboard")
        return
      }
      put("the copied word", on: oraclePb)
      #expect(
        string(await ClipboardCleanup.snapshotForDelivery(from: oraclePb)) == "the user's own clipboard")
      #expect(
        ClipboardCleanup.wasSuperseded(oracleToken),
        "the oracle takes the board; the reader does not")
      ClipboardCleanup.endTakeover(oracleToken)
    }
  }

  @Test("A board holding no plain text reads as nothing, rather than as a guess")
  func readerReturnsNilForAnEmptyBoard() async {
    await withFastCleanup {
      let pb = NSPasteboard.withUniqueName()
      pb.clearContents()
      #expect(await ClipboardCleanup.userPlainText(from: pb) == nil)
    }
  }
}
