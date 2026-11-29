import AppKit
import EnviousWisprCore
import EnviousWisprServices

/// Clipboard hygiene that outlives the delivery which scheduled it (#2197).
///
/// **Why this type exists.** Every clipboard paste route waits 200 ms before
/// handing the user's clipboard back, so the target app has time to read what we
/// put there. That wait used to sit *inside* the awaited delivery call, so the
/// dictation's own completion — terminal state, telemetry, overlay dismissal,
/// readiness for the next one — queued behind it. Nothing downstream of delivery
/// reads the restored board, so nothing needed to wait.
///
/// The delay is unchanged, the change-count guard is unchanged, and the user's
/// clipboard comes back at the same wall-clock moment it always did. What
/// changes is that the dictation no longer waits for it.
///
/// **A checked cleanup (#3106 PR B) holds the slot longer.** It keeps the same
/// 200 ms minimum, then waits for the paste's retention verdict before restoring or
/// keeping the dictation. A paste seen in the field resolves it at first sight; a
/// potential miss waits for the effective patience frozen for that paste (#4426: the
/// learned estimate floored by the app's deadline, scheduled 300 to 2,500 ms after
/// dispatch, 1,500 for an app not yet learned), so text an app reveals late is
/// restored, not kept. The "same wall-clock moment" above holds for an unchecked cleanup; a
/// checked one restores at the later of 200 ms and the verdict.
///
/// **DO NOT REPLACE THIS WITH "DETECT WHEN THE APP HAS READ IT". It was built,
/// measured, and refused.** The obvious improvement is to stop waiting a fixed
/// period and instead learn the moment the target app reads the pasteboard —
/// macOS offers exactly that, via lazy provision: declare a type with an owner
/// and `pasteboard(_:provideDataForType:)` fires when a client asks for the
/// bytes. The mechanism works. Apps read in 2.0-38 ms, exactly one read per
/// paste, and lazily provided text does paste correctly.
///
/// It is unusable because **the callback proves SOMEONE read the board, never
/// WHO.** A clipboard manager reads it the same way the target app does, both
/// are other processes, and the promise is one-shot — whoever reads first spends
/// the signal. Restoring on a stolen read puts the user's PREVIOUS clipboard
/// into their document instead of their dictation, on the one path that must
/// never fail.
///
/// Timing cannot separate them, and that was measured rather than assumed:
/// thefts land at 0.0 ms and 3.2 ms after the keystroke, against a fastest
/// genuine app read of 2.0 ms. The distributions overlap, so no threshold
/// exists. (The probe and the full write-up live outside the repo — `docs/` and
/// `.claude/` are gitignored — which is why the conclusion is recorded HERE, in
/// the file someone would edit while re-deriving it.)
///
/// **The one new thing is pending work, and it needs its own bookkeeping.**
/// Cleanup can still be outstanding after `deliver` has returned, which creates
/// states that could not previously exist. The plan enumerates them
/// exhaustively (`docs/feature-requests/issue-2197-…`, "the class, enumerated");
/// the three that shape this file are:
///
/// 1. A later delivery must not photograph a board that still holds OUR payload
///    — it would save the previous dictation as "the user's clipboard" and then
///    faithfully restore it. `snapshotForDelivery` inherits instead.
/// 2. …but it MUST photograph when the board has moved, or a stale snapshot
///    overwrites something the user copied during the window. That is the same
///    bug inverted and strictly worse: misplacing a clipboard versus destroying
///    one.
/// 3. Cancellation must mean ABANDON, never "run it now". `try? await
///    Task.sleep` swallows a cancellation and falls straight through to the
///    body, performing it *early* — before the target app has read the payload
///    we already posted. That is the wrong-text failure, and `try?` is the
///    shorter, equivalent-looking spelling a later tidy-up would reach for.
///
/// **On 3, measured rather than asserted, because the first version of this
/// comment overstated it.** Two mechanisms protect that outcome — the
/// `do/catch` here and the `pending?.id == id` identity check below — and a
/// mutation run showed they are fully redundant: removing EITHER alone leaves
/// the suite green, because the other still covers every reachable path.
/// Removing BOTH is caught. So neither line is individually load-bearing, and
/// neither should be deleted on the grounds that a test still passes without
/// it. That is what defence in depth looks like from inside a mutation run, and
/// it is easy to misread as a vacuous test.
///
/// The same is true of both production `task.cancel()` calls below. Removing
/// either one also leaves the suite green because the identity check refuses the
/// stale task when it wakes. Cancellation still matters: it abandons superseded
/// work immediately instead of retaining and waking it later. A green
/// single-line mutant is evidence of the backstop, not evidence that either
/// cancellation is dead code (#2215).
@MainActor
public enum ClipboardCleanup {

  /// The two kinds of pending cleanup.
  ///
  /// Modelled as one enum rather than a snapshot plus a flag because they carry
  /// *different inputs*: a restore holds the user's clipboard, a legacy rewrite
  /// holds replacement text. A type that could represent only the first had no
  /// answer for what a later delivery should inherit while a rewrite was
  /// pending — found by review, and the reason this is an enum.
  private enum Operation {
    /// Put the user's clipboard back. `markTransient` is the frozen "keep dictations out of
    /// clipboard history" value (#3672): it says whether the paste write was marked transient, so the
    /// restore of the user's own items and the keep path's unmarked rewrite follow the same value.
    case restore(ClipboardSnapshot, markTransient: Bool)
    /// Replace our contextual payload with the legacy one, so a manual ⌘V pastes
    /// what the user expects. Only ever pending when clipboard restore is OFF,
    /// because `mustRewriteClipboardToLegacy` requires `!willRestoreUserClipboard`.
    /// Since #3106 PR B it is also pending for a checked paste whose payload was
    /// already legacy, so the one task can wait for the landing decision; its
    /// rewrite is then a no-op.
    case legacyRewrite(String)

    var label: String {
      switch self {
      case .restore: return "restore"
      case .legacyRewrite: return "legacy_rewrite"
      }
    }
  }

  private struct Pending {
    /// Identity, so a task can tell whether the slot is still ITS work. Without
    /// it, delivery N completing clears a slot that now belongs to N+1, and
    /// N+1's cleanup becomes invisible to the next inherit check and to
    /// `hasPending`.
    let id: UUID
    let operation: Operation
    /// The board's change count immediately after this delivery wrote it.
    /// Doubles as the test for "does the board still hold what this cleanup was
    /// written for".
    let changeCountAfterPaste: Int
    let task: Task<Void, Never>
  }

  private static var pending: Pending?

  // KNOWN LIMIT, raised by review three times and adjudicated three times, so
  // the reasoning is here rather than in a review thread nobody will find.
  //
  // If the process exits inside the cleanup window (200 ms, or through the
  // landing decision for a checked cleanup), this task is destroyed and
  // the user's clipboard keeps our dictated payload instead of their own.
  //
  // THAT LOSS IS NOT NEW. There is no `applicationShouldTerminate` in this app
  // (swept: `AppDelegate` implements only
  // `applicationShouldTerminateAfterLastWindowClosed`), so `NSApp.terminate` runs
  // straight through to exit as one synchronous main-thread chain. Today's
  // INLINE `Task.sleep` in `deliver` is abandoned by that chain in exactly the
  // same way — a suspended task cannot interleave into it.
  //
  // WHAT DOES CHANGE IS LIKELIHOOD, and it is worth saying rather than claiming
  // strict equality: after this change the session has already finished when the
  // window opens, so the app looks idle and a user is marginally more likely to
  // quit inside it.
  //
  // Both proposed fixes are worse than the defect. A synchronous flush restores
  // BEFORE the delay expires, which can pull our payload off the board before the
  // target app has read the ⌘V we already posted — the wrong-text failure, via a
  // teardown hook. Deferring termination introduces an app that may not quit, in
  // an app that has never had a termination hook at all. A lost clipboard entry
  // is recoverable; neither of those is.
  //
  // What IS closed is the only newly-reachable route: an update relaunch, which
  // `UpdateCoordinator.installRefusedNow` now refuses while cleanup is pending.

  // MARK: Test seams
  //
  // Deliberately NOT `#if DEBUG`. A DEBUG-only declaration referenced from a
  // test breaks the RELEASE build, and a Debug-only local run cannot see it by
  // construction (tools-and-apps.md RULE: xcode-test-entrypoint). Three internal
  // statics cost nothing in the shipped binary and remove that whole class.

  /// Shortens the wait so a test does not sleep 200 ms per case. Nil in
  /// production, and nothing in `Sources/` ever assigns it.
  static var testDelayOverrideMs: Int?

  /// Replaces the keep path's clipboard write, so a test can make it fail the way a refused
  /// `setString` would (#3106 PR B). Nil in production, and nothing in `Sources/` assigns it.
  static var testKeepWriteOverride: (@MainActor (String, NSPasteboard) -> Void)?

  /// Awaits the currently-pending cleanup, so a test learns it is done from the
  /// subject rather than by sleeping and hoping
  /// (testing-philosophy.md RULE: never-guess-when-the-subject-is-finished).
  static func awaitPendingCleanup() async {
    await pending?.task.value
  }

  /// The pending cleanup's task, so a test that supersedes or cancels it can still await it and
  /// prove what it did NOT do once it resumes (#3106 PR B).
  static func pendingTaskForTests() -> Task<Void, Never>? { pending?.task }

  /// Drops any pending cleanup between cases. Cancels first, so an abandoned
  /// task cannot fire against the next case's board.
  static func resetPendingForTests() {
    pending?.task.cancel()
    pending = nil
    activeTakeover = nil
    activeAsyncHold = nil
    supersededTakeovers.removeAll()
  }

  /// Cancels pending cleanup and waits for that task to actually finish.
  ///
  /// The waiting is the point. Proving cleanup was ABANDONED means proving
  /// something did not happen, and the tempting way to do that is to sleep and
  /// look. A cancelled task still RUNS TO COMPLETION — it just returns early —
  /// so awaiting it is a real signal from the subject with no clock in it
  /// (testing-philosophy.md RULE: never-guess-when-the-subject-is-finished).
  static func cancelPendingAndAwait() async {
    guard let current = pending else { return }
    pending = nil
    current.task.cancel()
    await current.task.value
  }

  /// Whether cleanup is outstanding.
  ///
  /// Read by the update coordinator, which already refuses to install an update
  /// mid-dictation and now also refuses while cleanup is pending: a Sparkle
  /// relaunch inside the window would take the process down before the user's
  /// clipboard came back. Declining to *start* an install for 200 ms (through the
  /// retention verdict for a checked cleanup, whose watch is scheduled to end by 2,500 ms since
  /// #4426, with the 3.0 s decision bound catching any overrun) is a strictly smaller
  /// refusal than the one already shipping.
  ///
  /// **Includes an active takeover since #2465.** A Sparkle relaunch during one takes the process
  /// down while the user's clipboard is held in memory by a caller that has already written to the
  /// board, which loses it exactly the way the 200 ms window this property was created for does.
  public static var hasPending: Bool {
    pending != nil || activeTakeover != nil || activeAsyncHold != nil
  }

  /// Active async board transaction (e.g. Apple Screen Sharing's cooperative focus bounce across
  /// an `await`) so `isBoardHeldForManualWrite`, `beginTakeover`, and `hasPending` see the in-flight
  /// clipboard ownership (#1070).
  private static var activeAsyncHold: UUID?

  static func beginAsyncBoardHold() -> UUID {
    let id = UUID()
    activeAsyncHold = id
    return id
  }

  static func endAsyncBoardHold(_ id: UUID) {
    if activeAsyncHold == id { activeAsyncHold = nil }
  }

  // MARK: - The takeover, and why it has to be visible to delivery (#2465)

  /// A clipboard transaction that is NOT a dictation delivery, currently in flight.
  ///
  /// **This exists because the fallback and a dictation are two owners of one board, and only one
  /// of them used to be visible.** The takeover cleared `pending` and registered nothing, so a
  /// delivery beginning during the fallback's wait — which awaits, releasing the main actor — saw
  /// an idle `ClipboardCleanup` and photographed a board mid-transaction. Two failures follow, and
  /// the second is the one this codebase is built to prevent: Quick Add reads the DICTATION's
  /// payload as the target app's Copy response, and then its restore pulls that payload off the
  /// board before the target app has read the paste we already posted. That is the wrong-text
  /// failure, reached through a limb.
  ///
  /// **Heart and limbs decides who yields.** Dictation is the heart and must never wait for Quick
  /// Add, so delivery takes the board and the takeover ABANDONS: it inherits nothing, restores
  /// nothing, and refuses.
  private struct ActiveTakeover {
    let id: UUID
    /// The user's real clipboard, held so a delivery starting mid-takeover inherits IT rather than
    /// photographing whatever the board holds at that instant.
    let payload: ClipboardSnapshot
  }

  private static var activeTakeover: ActiveTakeover?
  /// Tokens whose takeover was taken over. Read by the holder after each await.
  private static var supersededTakeovers: Set<UUID> = []

  /// Whether the delivery path claimed the board while this takeover was in flight.
  ///
  /// **Check after EVERY await.** Between two awaits the main actor is free and a dictation can run
  /// to a paste.
  static func wasSuperseded(_ token: UUID) -> Bool { supersededTakeovers.contains(token) }

  /// Tell an in-flight takeover that a dictation delivery is claiming the board.
  ///
  /// **`snapshotForDelivery` is NOT called on every delivery, which is the hole this closes.** It
  /// runs only when `restoreClipboardAfterPaste` is on; with the setting OFF a delivery writes the
  /// board and schedules a legacy rewrite without ever asking this type anything. A takeover in
  /// flight would then never learn it had lost the board, and would restore over a payload the
  /// target app had not read yet — the same wrong-text failure, reached through a setting.
  ///
  /// Called by `snapshotForDelivery` itself, so the restore-on path needs no second call, and
  /// called directly by the restore-off path.
  /// Public because a delivery writer lives in AppKit too: Escape Recovery's Undo with auto-paste off
  /// copies through `PasteService` directly rather than through the cascade. The visibility follows the CALL GRAPH
  /// rather than the layer, which is what stops the one writer outside this module from being the
  /// one that is invisible.
  public static func deliveryClaimsBoard() {
    guard let takeover = activeTakeover else { return }
    supersededTakeovers.insert(takeover.id)
    activeTakeover = nil
  }

  /// Release a takeover that finished on its own terms.
  static func endTakeover(_ token: UUID) {
    if activeTakeover?.id == token { activeTakeover = nil }
    supersededTakeovers.remove(token)
  }

  /// The user's clipboard as it stood before OUR payloads began landing on it.
  ///
  /// Routes call this instead of `PasteService.saveClipboard()` so a delivery
  /// beginning while cleanup is outstanding cannot photograph our own previous
  /// payload and mistake it for the user's clipboard.
  static func snapshotForDelivery(from board: NSPasteboard = .general) -> ClipboardSnapshot {
    // **A NON-DELIVERY transaction is in flight, and the heart does not wait for a limb (#2465).**
    // Quick Add's clipboard fallback holds the board across awaits, so a dictation can reach its
    // paste in the middle of one. The board right now may hold the target app's Copy response or
    // nothing meaningful, and photographing it would hand the user that instead of their clipboard.
    //
    // So delivery INHERITS the user's clipboard from the takeover, exactly as it inherits from a
    // pending restore, and the takeover is marked superseded: it will abandon rather than restore
    // over the payload this delivery is about to write. Checked FIRST because a takeover has
    // already cancelled any `pending`, so there is nothing below to find.
    if let payload = activeTakeover?.payload {
      deliveryClaimsBoard()
      return payload
    }

    guard let current = pending else { return PasteService.saveClipboard(from: board) }

    guard board.changeCount == current.changeCountAfterPaste else {
      // The board moved: someone else owns it now, the pending value is stale,
      // and its cleanup must not fire either — it would overwrite whatever the
      // user just copied.
      current.task.cancel()
      pending = nil
      return PasteService.saveClipboard(from: board)
    }

    switch current.operation {
    case .restore(let snapshot, markTransient: _):
      // Our payload is still on the board and a real user clipboard is being
      // held for it. THAT is the user's clipboard, not what the board shows.
      return snapshot

    case .legacyRewrite(let legacyText):
      // No user clipboard is held here — restore was off for that delivery. But
      // the board holds the REPAIRED payload and this delivery is about to
      // supersede the rewrite that would have replaced it, so photographing the
      // board would preserve exactly the text the rewrite exists to remove.
      // Inherit what the board WOULD have held had the rewrite run.
      return ClipboardSnapshot(
        items: [[.string: Data(legacyText.utf8)]],
        changeCount: board.changeCount)
    }
  }

  /// The plain text of the logical clipboard `snapshotForDelivery` would select (#3018).
  ///
  /// **A READER. It claims nothing, cancels nothing and supersedes nothing.** A `{{clipboard}}`
  /// snippet needs the same answer a delivery needs — what the user's clipboard really holds, as
  /// opposed to whatever our own last payload left on the board — and `snapshotForDelivery` cannot
  /// be called for it: that method claims the board and can cancel a pending task, so asking it a
  /// question would abandon a Quick Add takeover mid-transaction.
  ///
  /// **Its contract is AGREEMENT with `snapshotForDelivery`, not a second set of clipboard rules.**
  /// From equivalent starting states it returns the text that method would have selected. The
  /// branches are deliberately not shared with it, for the reason `intendedPayload` already gives
  /// on this type: one is a query and the other is a step in a transaction, and collapsing them is
  /// how a refusal comes to have side effects. The agreement is enforced by test rather than by
  /// this comment.
  ///
  /// Three limits, recorded because each is a real answer rather than a defect:
  ///
  /// - **The legacy-rewrite branch can return our own previous dictation.** With clipboard restore
  ///   turned off, no pre-dictation user clipboard is retained anywhere, so the logical clipboard
  ///   there is the text the delivery intends to leave behind — which is ours. That text genuinely
  ///   IS what the user's clipboard will hold, so agreement is still the right answer. What must
  ///   not be claimed is that every answer excludes our own text.
  /// - **A stale pending task is left alone.** `snapshotForDelivery` cancels it; a reader must not,
  ///   and need not: the retained restore re-checks the change count before writing, the legacy
  ///   rewrite checks freshness before copying, and the scheduled task clears its own slot even
  ///   when it declines. The worst outcome is a logged skip.
  /// - **Reading a takeover payload breaks no invariant.** Superseding is what changes the token
  ///   set and clears ownership; extracting text does neither.
  ///
  /// **Plain text only.** `PasteService.saveClipboard` collects every representation, which on a
  /// clipboard holding a screenshot means copying megabytes to answer a question about text. This
  /// needs one flavour, so it materializes one.
  ///
  /// **No default board.** `snapshotForDelivery` has one for historical reasons; a new entry point
  /// that reaches the user's real clipboard does not get one, so no caller can arrive there by
  /// omission and no test can reach the developer's own clipboard by writing `userPlainText()`
  /// (`ClipboardIsolationFreezeTests`, whose first layer is a required seam rather than a scan).
  ///
  /// It promises nothing atomic against writes by other processes, and nothing here needs it to.
  static func userPlainText(from board: NSPasteboard) -> String? {
    guard var text = logicalPlainText(from: board) else { return nil }
    // **Made contiguous here, once, and the reason is measured.** A string still bridged from
    // `NSString` has no UTF-8 buffer to hand `memmem`, so the snippet matcher's search would fall
    // back to `String.contains` at 126 ms per 10 MiB instead of 4 ms (#3018 §16b). The copy is
    // paid once at the boundary; the matcher searches this text several times per take.
    text.makeContiguousUTF8()
    return text
  }

  private static func logicalPlainText(from board: NSPasteboard) -> String? {
    // Checked FIRST, exactly as `snapshotForDelivery` checks it: a takeover has already cancelled
    // any `pending`, so there is nothing below to find.
    if let payload = activeTakeover?.payload { return plainText(in: payload) }

    guard let current = pending, board.changeCount == current.changeCountAfterPaste else {
      // Nothing pending, or the board moved on and the pending value is stale. Either way what is
      // on the board now IS the user's clipboard.
      return board.string(forType: .string)
    }

    switch current.operation {
    case .restore(let snapshot, markTransient: _):
      // Our payload is still on the board and the real clipboard is held for it.
      return plainText(in: snapshot)

    case .legacyRewrite(let legacyText):
      // The board holds the repaired payload; the legacy text is what it will hold.
      return legacyText
    }
  }

  /// The first plain-text representation in a held snapshot, or nil for a snapshot holding none.
  ///
  /// Decoded from the snapshot rather than read off the board, because in every branch that uses
  /// it the board does NOT hold the text in question — that is the whole reason the snapshot is
  /// being held.
  private static func plainText(in snapshot: ClipboardSnapshot) -> String? {
    for item in snapshot.items {
      if let data = item[.string] { return String(decoding: data, as: UTF8.self) }
    }
    return nil
  }

  // MARK: - Taking the board over for a non-delivery write (#2465)

  /// The answer to a takeover request.
  ///
  /// **Two values on the granted case, because they answer two different questions and conflating
  /// them is the defect this API exists to avoid.** `payload` is what the user must get back;
  /// `baseline` is the number a change-count poll compares against. `snapshotForDelivery` returns a
  /// snapshot whose own `changeCount` is from when the DICTATION snapshot was taken, so using it as
  /// a copy baseline compares against a number from the past and the very first poll reads as
  /// "something changed".
  /// Not `Equatable`, because `ClipboardSnapshot` is not and making it so to satisfy a test would
  /// hand that test an oracle with the wrong shape: "the clipboard came back" means the ITEMS match
  /// and the change count deliberately does not.
  enum Takeover {
    /// The board is yours. Restore `payload` on every exit path; poll against `baseline`.
    ///
    /// **Nothing else will put the user's clipboard back once this is returned.** Any pending
    /// cleanup has been cancelled, which is the point — an armed restore would otherwise fire on
    /// top of yours — and it is also the obligation: an early return between here and the restore
    /// strands whatever is on the board.
    /// `token` identifies THIS takeover. Hand it back to `endTakeover`, and check
    /// `wasSuperseded(_:)` after every await — a dictation delivery starting while you hold the
    /// board takes it from you, and continuing after that would put your restore on top of a
    /// payload the target app has not read yet.
    case granted(payload: ClipboardSnapshot, baseline: Int, token: UUID)
    /// The clipboard is larger than the caller's budget, so nothing was touched.
    ///
    /// **Pending cleanup is left ARMED on this path**, deliberately. Refusing must not damage the
    /// state we declined to take responsibility for, and a caller that gets this back has no
    /// restore obligation precisely because it was given nothing to restore.
    case clipboardTooLarge
    /// Another takeover already holds the board.
    ///
    /// **Its own case rather than reusing `clipboardTooLarge`, because that one carries a SENTENCE.**
    /// The caller maps refusals to user-facing copy, and "your clipboard is too large to be kept
    /// safe" would be a confident lie about a state that has nothing to do with size. Unreachable in
    /// production, which is not a reason to answer it wrongly.
    case alreadyInFlight
    /// The board would not hold still long enough to be photographed with a matching change count.
    ///
    /// **Its own case for the same reason as the one above, and by the same mistake.** This path
    /// used to fall through to `clipboardTooLarge`, so a user whose clipboard held four characters
    /// and a busy clipboard manager was told their clipboard was too large to keep safe. A refusal
    /// that carries a SENTENCE cannot be reused as a general "no".
    case boardTooBusy
    /// A dictation delivery wrote the board and its target has not finished reading it.
    ///
    /// **The board is not ours to take during that window**, and taking it would overwrite a paste
    /// mid-read. Distinct from the others because it is TRANSIENT by design: the same request a
    /// fraction of a second later succeeds.
    case deliveryInFlight
  }

  /// Take the user's clipboard over for a write that is not a dictation delivery.
  ///
  /// Quick Add's clipboard fallback (#2465) posts a synthetic Copy at the frontmost app, reads what
  /// lands, and puts the board back. That is the same preservation problem `snapshotForDelivery`
  /// solves for a delivery, with two differences that make a bare snapshot wrong here:
  ///
  /// 1. **A pending operation must be CONSUMED, not merely read.** `snapshotForDelivery` leaves it
  ///    armed on the path where the board has not moved, because a delivery goes on to schedule its
  ///    own cleanup which supersedes it. This caller schedules nothing, so an armed restore survives
  ///    and fires on top of the board it just handed back.
  /// 2. **The baseline must be the board's CURRENT count**, not the snapshot's. See `Takeover`.
  ///
  /// - Parameter maximumBytes: the largest clipboard this caller is willing to READ. The budget is
  ///   the CALLER's policy rather than this type's: the number belongs beside the feature that
  ///   decided how much risk one word is worth.
  ///
  ///   **It bounds the branch that reads the BOARD, and only that one.** The other two branches
  ///   return a value already held in memory — a pending restore's snapshot, or a pending legacy
  ///   rewrite's text — where bounding saves nothing and refusing would decline to hand back a
  ///   clipboard we are holding either way. Said explicitly because the parameter's name invites
  ///   the wider reading, and a test used to depend on it.
  static func beginTakeover(
    maximumBytes: Int,
    from board: NSPasteboard = .general
  ) -> Takeover {
    // **A second takeover REFUSES rather than replacing the first.** Overwriting `activeTakeover`
    // would leave the first token unmarked, so its owner would pass `wasSuperseded`, fail to clear
    // the newer takeover because the ids differ, and restore over work it does not own.
    //
    // Production cannot reach this today — both doors sit behind one `isAcquiring` flag in
    // `QuickAddWiring` — and that is exactly why the primitive has to say no rather than rely on it.
    // A guard one layer up in another module is a convention; this is the contract. Refusing rather
    // than choosing is what `tools-and-apps.md` asks of anything that ACTS on a shared resource.
    guard activeTakeover == nil else { return .alreadyInFlight }
    if activeAsyncHold != nil { return .deliveryInFlight }

    // **The payload and the baseline must describe the SAME MOMENT, and an earlier version sampled
    // them at two.** It read the payload, then took `board.changeCount` afterwards as the baseline.
    // A write landing between those two reads produced a stale payload paired with a baseline
    // saying nothing had changed since — so the caller would later restore that stale payload over
    // the interloper's write, believing it still owned the board. `saveClipboard` also iterates the
    // items, so a concurrent write can tear the payload itself.
    //
    // Fixed by bracketing: read the count, build the payload, read the count again, and accept only
    // when it did not move. That makes "the payload and the baseline agree" a checked fact rather
    // than an assumption about how fast two adjacent lines run.
    //
    // Bounded rather than looped forever: a board being written continuously is a board we should
    // not be taking over at all, and `clipboardTooLarge` is the honest answer for "we could not get
    // a clean picture of your clipboard, so we left it alone" — it is the refusal that promises the
    // caller nothing was touched, which is exactly what happened.
    //
    // Found by a refutation run against this file's class enumeration, on the CORRELATED-VALUE
    // ATOMICITY axis, which that enumeration did not have.
    // **REFUSE while a FRESH cleanup is pending, because the board is not ours to take.**
    //
    // A fresh pending operation means a dictation just wrote the board and the target application is
    // still reading it — asynchronously, on its own schedule. That 200 ms window is the entire
    // reason `clipboardRestoreDelayMs` exists. A checked cleanup (#3106 PR B) holds the slot through
    // its landing decision, so Quick Add refuses for that longer window too. An earlier version CANCELLED that cleanup and granted
    // the takeover, and the caller then posted a Copy that replaced the board content before the
    // target had read the paste we already sent it. That is the wrong-text failure, reached from the
    // other direction: not restoring too late, but overwriting too early.
    //
    // Heart and limbs again, and the limb yields again: Quick Add's fallback simply does not run
    // during that window. The cost is a refusal while cleanup remains pending: 200 ms for an
    // unchecked paste, or through the landing decision for a checked paste; the alternative is
    // corrupting the paste itself. Found by cloud review on PR #2472.
    //
    // A STALE pending operation is a different thing — its board has already moved on, so nothing is
    // mid-read and `intendedPayload` correctly snapshots the user's current clipboard.
    if let current = pending, board.changeCount == current.changeCountAfterPaste {
      return .deliveryInFlight
    }

    var payload: ClipboardSnapshot?
    var baseline = 0
    for _ in 0..<Self.takeoverSnapshotAttempts {
      let before = board.changeCount
      // The budget is passed DOWN so it bounds what we touch, not just what we keep. Nil here means
      // the clipboard exceeded it and nothing usable was captured.
      guard let candidate = intendedPayload(from: board, maximumBytes: maximumBytes) else {
        // This one IS the budget: the snapshot refused because the bytes exceeded it.
        return .clipboardTooLarge
      }
      guard board.changeCount == before else { continue }
      payload = candidate
      baseline = before
      break
    }
    // Distinct from the budget refusal: the attempts ran out because the board kept MOVING, which
    // says nothing about its size.
    guard let payload else { return .boardTooBusy }

    // Commit. Any pending operation is abandoned whether or not it was stale: a fresh one would fire
    // on top of our restore, a stale one would overwrite whatever the user copied, and the caller is
    // about to write to the board either way.
    if let current = pending {
      pending = nil
      current.task.cancel()
    }

    // Registered BEFORE returning, so a delivery starting one line later can already see it. The
    // window between granting and registering would otherwise be the very race this closes.
    let token = UUID()
    activeTakeover = ActiveTakeover(id: token, payload: payload)

    // The baseline is the count that was VERIFIED to describe this payload, never a fresh read
    // taken here — a fresh read would reintroduce the gap this method just closed.
    return .granted(payload: payload, baseline: baseline, token: token)
  }

  /// How many times to try for a payload and a change count that describe the same moment.
  ///
  /// Three rather than one because an ordinary clipboard manager writing once should not cost the
  /// user the feature, and rather than unbounded because a board being written continuously is a
  /// board we should not be taking over.
  private static let takeoverSnapshotAttempts = 3

  /// What the user's clipboard IS right now, for a caller about to overwrite it.
  ///
  /// **Pure: it reads `pending` and the board and mutates neither.** That is the whole difference
  /// from `snapshotForDelivery`, which cancels a stale pending operation as a side effect of being
  /// asked. The three cases are the same three, and they are deliberately NOT shared with that
  /// method: one is a query and the other is a step in a transaction, and collapsing them is how a
  /// refusal comes to have side effects.
  ///
  /// **Takes the budget rather than being measured afterwards.** Only the board-reading branch can
  /// exceed it: the other two return values we are already holding in memory, so there is nothing
  /// to bound and nothing to refuse.
  private static func intendedPayload(
    from board: NSPasteboard,
    maximumBytes: Int
  ) -> ClipboardSnapshot? {
    guard let current = pending, board.changeCount == current.changeCountAfterPaste else {
      // Either nothing is pending, or the board has moved on and the pending value is stale. In
      // both cases what is on the board now IS the user's clipboard — and it is the one branch that
      // materializes anything, so it is the one the budget applies to.
      return PasteService.boundedSaveClipboard(from: board, maximumBytes: maximumBytes)
    }

    switch current.operation {
    case .restore(let snapshot, markTransient: _):
      // Our own payload is still on the board and the real user clipboard is being held for it.
      // Photographing the board here is the loss this whole method exists to prevent.
      return snapshot

    case .legacyRewrite(let legacyText):
      // No user clipboard is held, but the board holds the CONTEXTUAL payload that the pending
      // rewrite exists to replace. Inherit what the board would have held had the rewrite run.
      return ClipboardSnapshot(
        items: [[.string: Data(legacyText.utf8)]],
        changeCount: board.changeCount)
    }
  }

  /// Hand the user's clipboard back after the target app has had time to read
  /// ours, without making the dictation wait for it.
  ///
  /// With a `landing` check (#3106 PR B), the same task also waits for the paste's landing decision
  /// and keeps the dictation instead of restoring when the paste was a permitted miss.
  static func scheduleRestore(
    _ snapshot: ClipboardSnapshot,
    changeCountAfterPaste: Int,
    markTransient: Bool,
    tier: PasteTier,
    on board: NSPasteboard = .general,
    landing: LandingCheck? = nil
  ) {
    schedule(
      operation: .restore(snapshot, markTransient: markTransient),
      changeCountAfterPaste: changeCountAfterPaste,
      tier: tier,
      board: board,
      landing: landing
    ) {
      PasteService.restoreClipboard(
        snapshot, changeCountAfterPaste: changeCountAfterPaste, markTransient: markTransient,
        on: board)
    }
  }

  /// Replace our contextual payload with the legacy one after the target app has
  /// had time to read the contextual one.
  ///
  /// A separate operation from the restore on purpose: the wait is shared, the
  /// body is not. Collapsing them would swap one behaviour for the other.
  ///
  /// With a `landing` check (#3106 PR B, clipboard restore OFF), the rewrite still runs at today's
  /// moment, and is skipped when the board already holds `legacyText`; the same task then waits for
  /// the landing decision only to report a kept dictation.
  static func scheduleLegacyRewrite(
    legacyText: String,
    submittedChangeCount: Int,
    tier: PasteTier,
    on board: NSPasteboard = .general,
    landing: LandingCheck? = nil
  ) {
    schedule(
      operation: .legacyRewrite(legacyText),
      changeCountAfterPaste: submittedChangeCount,
      tier: tier,
      board: board,
      landing: landing
    ) {
      // The same freshness question the restore asks, asked separately because
      // the POLICY ("should this be rewritten at all") was answered before the
      // wait and the FRESHNESS question can only be answered after it.
      guard
        clipboardUntouchedSinceSubmit(
          submitted: submittedChangeCount,
          current: board.changeCount)
      else { return false }
      PasteService.copyToClipboard(legacyText, to: board, kind: .kept)
      return true
    }
  }

  // MARK: - Keeping the dictation when its paste went nowhere (#3106 PR B)

  /// What a checked cleanup did about a paste that was a permitted miss.
  public enum LandingOutcome: Equatable, Sendable {
    /// The board holds this take's legacy text, verified by reading it back. `changeCount` is the
    /// board's count at that moment: the receipt a later reader compares against to know the board
    /// still holds it.
    case retained(changeCount: Int)
    /// Someone else wrote the board before the decision (the user copied), so nothing was written.
    case yielded
  }

  /// The arrival evidence a pending cleanup waits for, bound by the cascade for one paste.
  struct LandingCheck {
    /// The committed arrival session's retention verdict (#4426: `retentionVerdict()`, which waits
    /// for a potential miss's late watch up to the app's patience). Nil is never a miss.
    let decision: @MainActor () async -> PasteArrivalLanding?
    /// `PasteLandingPolicy.mayRetain` for this paste's app, class and route.
    let mayRetain: @MainActor (PasteArrivalLanding) -> Bool
    /// What a manual ⌘V should paste: the legacy text, never a context-adjusted payload.
    let legacyText: String
    /// Called at most once, and only by the cleanup that still owns the slot.
    let onOutcome: @MainActor (LandingOutcome) -> Void
    /// Ends the arrival session when its decision did not come within the bound.
    var onDecisionTimeout: @MainActor () -> Void = {}
    /// How long to wait for the decision. Production keeps the default; a test shortens it to prove
    /// the timeout path without waiting seconds.
    var decisionBoundSeconds: Double = ClipboardCleanup.landingDecisionBoundSeconds
    /// The 200 ms minimum before the board may change. Injectable so a test releases it rather
    /// than sleeping; it must THROW on cancellation, so a cancelled cleanup abandons.
    var minimumWait: @MainActor () async throws -> Void = ClipboardCleanup.defaultMinimumWait
  }

  /// The production minimum wait: the same sleep an unchecked cleanup takes.
  static func defaultMinimumWait() async throws {
    try await Task.sleep(
      for: .milliseconds(testDelayOverrideMs ?? TimingConstants.clipboardRestoreDelayMs))
  }

  // MARK: - Reusing the last dictation on request (#3106)

  /// What a Paste or Copy Last Dictation request did to the board.
  public enum ManualClipboardResult: Equatable, Sendable {
    /// The text was written and Cmd+V was posted. Says nothing about where the paste landed.
    case dispatched
    /// The text was written for the user to paste themselves.
    case copied
    /// The text was written but Cmd+V could not be posted. The text is left on the board, so the
    /// user can still paste it by hand, and no restore is scheduled.
    case dispatchFailed
    /// The board was not ours to take, and nothing was touched: a dictation's paste is still being
    /// read, or Quick Add is mid-transaction. The text stays in History.
    case clipboardBusy
    /// The write did not take: reading the board back did not return the text. Nothing was pasted,
    /// and the prior clipboard was put back where it could be. The text stays in History.
    case writeFailed
  }

  /// Paste `text` into the frontmost app because the user asked for it again (#3106).
  ///
  /// **Synchronous on purpose: no `await` between deciding and writing.** The caller does all of its
  /// waiting (activating the target, re-checking the row) BEFORE calling this, so a dictation or a
  /// Quick Add transaction cannot start between the busy check and the write.
  ///
  /// Obeys the same restore setting as a dictation. With restore on, the user's clipboard comes back
  /// after the usual delay under the usual change-count guard; with it off, the text stays.
  /// `markTransient` is the "keep dictations out of clipboard history" setting (#3672); it marks the
  /// write and the restore only while `restore` is on, because only then are they undone.
  ///
  /// - Parameter dispatch: posts Cmd+V and returns whether it was posted. Never writes the board.
  /// - Parameter write: puts `text` on `board` as the given kind and returns the change count after
  ///   the write. Tests pass a write that does not take; production uses the default.
  public static func manualPaste(
    text: String, restore: Bool, markTransient: Bool, on board: NSPasteboard,
    write: @MainActor (String, NSPasteboard, PasteService.WriteKind) -> Int = defaultManualWrite,
    beforeDispatch: (() -> Bool)? = nil,
    dispatch: () -> Bool
  ) -> ManualClipboardResult {
    manualPasteWithResult(
      text: text, restore: restore, markTransient: markTransient, on: board, write: write,
      beforeDispatch: beforeDispatch,
      dispatch: { dispatch() ? .posted : .eventCreationFailed })
  }

  /// Typed-result sibling of `manualPaste` (#1070): separates pre-post / held-modifier refusals
  /// (returning `.copied` after rewriting any `.temporary` write to `.kept`, or `.clipboardBusy` if
  /// a newer copy took the board) from genuine CGEvent creation failure (`.dispatchFailed`).
  public static func manualPasteWithResult(
    text: String, restore: Bool, markTransient: Bool, on board: NSPasteboard,
    write: @MainActor (String, NSPasteboard, PasteService.WriteKind) -> Int = defaultManualWrite,
    beforeDispatch: (() -> Bool)? = nil,
    dispatch: () -> PasteService.PasteKeystrokeResult
  ) -> ManualClipboardResult {
    guard claimBoardForManualWrite(board) else { return .clipboardBusy }
    let snapshot = snapshotForDelivery(from: board)
    let marked = restore && markTransient
    let changeCountAfterWrite = write(text, board, marked ? .temporary : .kept)
    guard boardHolds(text, board) else {
      PasteService.restoreClipboard(
        snapshot, changeCountAfterPaste: changeCountAfterWrite, markTransient: marked, on: board)
      return .writeFailed
    }
    if let beforeDispatch {
      guard beforeDispatch() else {
        return finalizeRefusedManualWrite(
          text: text, snapshot: snapshot, changeCountAfterWrite: changeCountAfterWrite,
          marked: marked, on: board, write: write, resultWhenKept: .copied)
      }
    }
    // Check clipboard receipt unconditionally immediately before posting (#1070).
    guard board.changeCount == changeCountAfterWrite else { return .clipboardBusy }
    switch dispatch() {
    case .posted:
      if restore {
        scheduleRestore(
          snapshot, changeCountAfterPaste: changeCountAfterWrite, markTransient: marked,
          tier: .cgEvent, on: board)
      }
      return .dispatched
    case .modifiersHeld:
      return finalizeRefusedManualWrite(
        text: text, snapshot: snapshot, changeCountAfterWrite: changeCountAfterWrite,
        marked: marked, on: board, write: write, resultWhenKept: .copied)
    case .eventCreationFailed:
      return finalizeRefusedManualWrite(
        text: text, snapshot: snapshot, changeCountAfterWrite: changeCountAfterWrite,
        marked: marked, on: board, write: write, resultWhenKept: .dispatchFailed)
    }
  }

  /// Outcome of an async pre-dispatch gate (e.g. Apple Screen Sharing focus bounce) (#1070).
  public enum AsyncManualDispatchGate: Equatable, Sendable {
    /// Proceed to post the keystroke if clipboard ownership still holds.
    case proceed
    /// Target / bounce / Shared Clipboard refused: keep the text copied on the board.
    case keepCopied
    /// Caller invalidated mid-await (dictation started, task cancelled, row deleted/edited, newer
    /// Copy Last, target quit, AX revoked): restore the prior clipboard under the change-count
    /// guard and do not report `.copied`.
    case abortAndRestore
  }

  /// Async sibling of `manualPasteWithResult` for Apple Screen Sharing's cooperative focus bounce
  /// (#1070). Registers board ownership across the `await`, distinguishes fallback `.keepCopied`
  /// from caller invalidation `.abortAndRestore`, and verifies clipboard ownership unconditionally
  /// before posting.
  public static func manualPasteAsync(
    text: String, restore: Bool, markTransient: Bool, on board: NSPasteboard,
    write: @MainActor (String, NSPasteboard, PasteService.WriteKind) -> Int = defaultManualWrite,
    beforeDispatch: @MainActor (_ writtenChangeCount: Int) async -> AsyncManualDispatchGate,
    dispatch: @MainActor () -> PasteService.PasteKeystrokeResult
  ) async -> ManualClipboardResult {
    guard claimBoardForManualWrite(board) else { return .clipboardBusy }
    let holdID = beginAsyncBoardHold()
    defer { endAsyncBoardHold(holdID) }
    let snapshot = snapshotForDelivery(from: board)
    let marked = restore && markTransient
    let changeCountAfterWrite = write(text, board, marked ? .temporary : .kept)
    guard boardHolds(text, board) else {
      PasteService.restoreClipboard(
        snapshot, changeCountAfterPaste: changeCountAfterWrite, markTransient: marked, on: board)
      return .writeFailed
    }
    switch await beforeDispatch(changeCountAfterWrite) {
    case .proceed:
      break
    case .keepCopied:
      return finalizeRefusedManualWrite(
        text: text, snapshot: snapshot, changeCountAfterWrite: changeCountAfterWrite,
        marked: marked, on: board, write: write, resultWhenKept: .copied)
    case .abortAndRestore:
      // Two guards protect a newer user copy here: this check and the same change-count check
      // inside `PasteService.restoreClipboard`. Neither is the only guard on any path, so a
      // mutation battery removing this one alone reads as a survivor (#5063).
      if board.changeCount == changeCountAfterWrite {
        PasteService.restoreClipboard(
          snapshot, changeCountAfterPaste: changeCountAfterWrite, markTransient: marked, on: board)
      }
      return .clipboardBusy
    }
    guard board.changeCount == changeCountAfterWrite else { return .clipboardBusy }
    switch dispatch() {
    case .posted:
      if restore {
        scheduleRestore(
          snapshot, changeCountAfterPaste: changeCountAfterWrite, markTransient: marked,
          tier: .cgEvent, on: board)
      }
      return .dispatched
    case .modifiersHeld:
      return finalizeRefusedManualWrite(
        text: text, snapshot: snapshot, changeCountAfterWrite: changeCountAfterWrite,
        marked: marked, on: board, write: write, resultWhenKept: .copied)
    case .eventCreationFailed:
      return finalizeRefusedManualWrite(
        text: text, snapshot: snapshot, changeCountAfterWrite: changeCountAfterWrite,
        marked: marked, on: board, write: write, resultWhenKept: .dispatchFailed)
    }
  }

  /// Shared cleanup when a manual paste wrote `text` but did not post a keystroke (#1070).
  /// Preserves any newer clipboard write (returning `.clipboardBusy`), rewrites any `.temporary`
  /// write to `.kept` under the change-count guard, and returns `resultWhenKept`.
  private static func finalizeRefusedManualWrite(
    text: String,
    snapshot: ClipboardSnapshot,
    changeCountAfterWrite: Int,
    marked: Bool,
    on board: NSPasteboard,
    write: @MainActor (String, NSPasteboard, PasteService.WriteKind) -> Int,
    resultWhenKept: ManualClipboardResult
  ) -> ManualClipboardResult {
    guard board.changeCount == changeCountAfterWrite else { return .clipboardBusy }
    if marked {
      let changeCountAfterRewrite = write(text, board, .kept)
      guard boardHolds(text, board), !boardCarriesTransientMarker(board) else {
        guard board.changeCount == changeCountAfterRewrite else { return .clipboardBusy }
        PasteService.restoreClipboard(
          snapshot, changeCountAfterPaste: changeCountAfterRewrite, markTransient: marked,
          on: board)
        return .writeFailed
      }
    }
    return resultWhenKept
  }

  /// Put `text` on the clipboard for the user to paste themselves (#3106). No restore: the text on
  /// the clipboard is the whole point.
  public static func manualCopy(
    text: String, on board: NSPasteboard,
    write: @MainActor (String, NSPasteboard, PasteService.WriteKind) -> Int = defaultManualWrite
  ) -> ManualClipboardResult {
    guard claimBoardForManualWrite(board) else { return .clipboardBusy }
    // Kept only to put the user's clipboard back if the write does not take.
    let prior = PasteService.saveClipboard(from: board)
    let changeCountAfterWrite = write(text, board, .kept)
    guard boardHolds(text, board) else {
      // Not a dictation, so released behavior: the user's own items go back with no marker added.
      PasteService.restoreClipboard(
        prior, changeCountAfterPaste: changeCountAfterWrite, markTransient: false, on: board)
      return .writeFailed
    }
    return .copied
  }

  /// The real write behind `manualPaste` and `manualCopy`.
  public static func defaultManualWrite(
    _ text: String, _ board: NSPasteboard, _ kind: PasteService.WriteKind
  ) -> Int {
    PasteService.copyToClipboardReturningChangeCount(text, to: board, kind: kind)
  }

  /// Whether any item on the board carries the transient marker (#3528). A kept dictation must not.
  private static func boardCarriesTransientMarker(_ board: NSPasteboard) -> Bool {
    board.pasteboardItems?.contains { $0.types.contains(PasteService.transientMarkerType) } ?? false
  }

  /// Whether the board's string is exactly `text`, compared in UTF-16 code units.
  static func boardHolds(_ text: String, _ board: NSPasteboard) -> Bool {
    PasteService.boardHolds(text, board)
  }

  /// Take the board for a manual write, or refuse without touching anything.
  ///
  /// Refuses exactly where `beginTakeover` refuses, for the same reasons:
  /// - a FRESH pending restore or legacy rewrite means a dictation just wrote the board and the target
  ///   app may still be reading it; writing now would replace the paste mid-read (the wrong-text
  ///   failure `beginTakeover` documents);
  /// - an active Quick Add takeover is holding the user's clipboard across awaits, and this write
  ///   would be restored over or mistaken for the target app's Copy response.
  ///
  /// A reuse request is a limb, like Quick Add, so it yields rather than taking the board from
  /// either. A STALE pending operation is cancelled: its board has already moved on, and left armed
  /// it would fire on top of this write.
  private static func claimBoardForManualWrite(_ board: NSPasteboard) -> Bool {
    guard !isBoardHeldForManualWrite(board) else { return false }
    if let current = pending {
      pending = nil
      current.task.cancel()
    }
    return true
  }

  /// Whether `manualPaste` / `manualCopy` would refuse with `.clipboardBusy` right now (#3135): a
  /// Quick Add takeover is active, or a pending cleanup still owns the board it wrote. The one
  /// predicate `claimBoardForManualWrite` refuses on, so a caller waiting on it waits for exactly
  /// that. A stale pending (the board has moved on) is not a hold; the claim cancels it.
  public static func isBoardHeldForManualWrite(_ board: NSPasteboard) -> Bool {
    if activeTakeover != nil || activeAsyncHold != nil { return true }
    if let current = pending, board.changeCount == current.changeCountAfterPaste { return true }
    return false
  }

  /// How long Paste / Copy Last may wait for a held board to be released (#3135): the checked
  /// cleanup's own decision bound plus a margin. A failure bound; a healthy cleanup releases the
  /// board at the retention verdict, whose watch is scheduled to end by 2,500 ms after dispatch
  /// (#4426). A slow Accessibility read or a busy main actor can overrun that schedule; the
  /// decision bound and its non-retaining fallback cover the overrun.
  public static let manualWriteWaitBound: Duration = .milliseconds(
    Int(landingDecisionBoundSeconds * 1000) + 500)

  // MARK: - Private

  /// - Parameter body: performs the cleanup and returns whether it applied.
  ///   `false` means a guard declined, which is a normal outcome.
  private static func schedule(
    operation: Operation,
    changeCountAfterPaste: Int,
    tier: PasteTier,
    board: NSPasteboard? = nil,
    landing: LandingCheck? = nil,
    body: @escaping @MainActor () -> Bool
  ) {
    let id = UUID()
    let label = operation.label

    let task = Task { @MainActor in
      // `do/catch { return }`, NOT `try?`. A cancelled wait must ABANDON this
      // cleanup, never fall through and perform it early — see the type doc.
      do {
        if let landing {
          try await landing.minimumWait()
        } else {
          try await Task.sleep(
            for: .milliseconds(testDelayOverrideMs ?? TimingConstants.clipboardRestoreDelayMs))
        }
      } catch {
        return
      }
      // Superseded while we slept: their cleanup owns the board now.
      guard pending?.id == id else { return }

      // #3106 PR B: a checked paste takes its own path, so a cleanup without a check runs exactly
      // as it always has.
      if let landing, let board {
        await finishChecked(
          id: id, operation: operation, changeCountAfterPaste: changeCountAfterPaste, tier: tier,
          board: board, landing: landing, body: body)
        return
      }

      let applied = body()

      // Cleared on EVERY path that reaches here, including the one where the
      // guard declined. A slot left populated would be inherited by the next
      // delivery and would keep `hasPending` true, blocking update installs
      // indefinitely.
      finish(id)

      Task {
        await AppLogger.shared.log(
          "Clipboard cleanup: op=\(label), applied=\(applied), "
            + "delay=\(TimingConstants.clipboardRestoreDelayMs)ms, tier=\(tier.rawValue)",
          level: .info, category: "PipelineTiming"
        )
      }
    }

    // A newer cleanup supersedes an older one outright: only one can own the
    // board, and leaving the old task running would race it.
    pending?.task.cancel()
    pending = Pending(
      id: id,
      operation: operation,
      changeCountAfterPaste: changeCountAfterPaste,
      task: task)
  }

  /// The rest of a checked cleanup, after the 200 ms minimum (#3106 PR B).
  ///
  /// **The wait for the decision happens INSIDE the one pending task, never in a second one.** The
  /// slot keeps its operation while it waits, so a delivery starting now inherits the user's
  /// clipboard exactly as it would at 200 ms, and supersedes this task the same way.
  ///
  /// A decision published before this wake returns at once, so a miss decided while the main actor
  /// was busy still keeps the dictation.
  private static func finishChecked(
    id: UUID,
    operation: Operation,
    changeCountAfterPaste: Int,
    tier: PasteTier,
    board: NSPasteboard,
    landing: LandingCheck,
    body: @MainActor () -> Bool
  ) async {
    var owned = changeCountAfterPaste
    var applied = false
    if case .legacyRewrite = operation {
      // Restore OFF: today's rewrite runs at today's moment and does not wait for the decision. A
      // board that already holds the legacy text needs no write.
      if !boardHolds(landing.legacyText, board) {
        applied = body()
        if applied {
          owned = board.changeCount
          rebasePending(id, to: owned)
        }
      }
    }

    // Bounded, although a committed session always decides (its deadline is scheduled at commit and
    // a cancellation publishes): a decision that never came would hold the slot, and with it the
    // user's clipboard and every manual request, forever. Timing out is "not a miss".
    let decision = landing.decision
    let bounded: PasteArrivalLanding?? =
      await withDeadline(seconds: landing.decisionBoundSeconds) { await decision() }
    // Timed out: end the session too, so an abandoned one neither keeps reading nor keeps a waiter.
    if bounded == nil { landing.onDecisionTimeout() }
    let decided: PasteArrivalLanding? = bounded ?? nil
    // Superseded or cancelled while waiting: a newer delivery owns the board and the slot, and this
    // task may neither write nor report.
    guard !Task.isCancelled, pending?.id == id else { return }

    var label = operation.label
    var outcome: LandingOutcome?
    var keepWriteFailed = false
    var afterFailedWrite = 0
    if let decided, landing.mayRetain(decided) {
      // The paste write was marked exactly when its pending restore carries the flag (#3672).
      let pasteWriteWasMarked: Bool
      if case .restore(_, markTransient: let marked) = operation {
        pasteWriteWasMarked = marked
      } else {
        pasteWriteWasMarked = false
      }
      switch keepDictation(
        landing.legacyText, owned: owned, on: board, rewriteUnconditionally: pasteWriteWasMarked)
      {
      case .kept(let kept): outcome = kept
      case .writeFailed(let afterAttempt):
        keepWriteFailed = true
        afterFailedWrite = afterAttempt
      }
    }
    if let outcome {
      label = outcome == .yielded ? "yield" : "keep_dictation"
      applied = outcome != .yielded
    } else if keepWriteFailed {
      // Our own failed write moved the board, so today's restore (guarded by the count from before
      // it) would refuse and leave the board empty. Hand the user's clipboard back, guarded by the
      // count read right after OUR attempt, so a copy made after it is never restored over; with
      // restore off there is nothing held to hand back.
      label = "keep_failed"
      if case .restore(let snapshot, markTransient: let marked) = operation {
        applied = PasteService.restoreClipboard(
          snapshot, changeCountAfterPaste: afterFailedWrite, markTransient: marked, on: board)
      }
    } else if case .restore = operation {
      applied = body()
    }
    finish(id)
    if let outcome { landing.onOutcome(outcome) }
    let loggedLabel = label
    let loggedApplied = applied
    Task {
      await AppLogger.shared.log(
        "Clipboard cleanup: op=\(loggedLabel), applied=\(loggedApplied), "
          + "delay=\(TimingConstants.clipboardRestoreDelayMs)ms, tier=\(tier.rawValue), checked=true",
        level: .info, category: "PipelineTiming"
      )
    }
  }

  private enum KeepResult {
    case kept(LandingOutcome)
    /// The board could not be made to hold the text, and our attempt may have changed it: the
    /// caller restores guarded by `changeCountAfterAttempt` and reports nothing, because an
    /// unverified board is not a receipt.
    case writeFailed(changeCountAfterAttempt: Int)
  }

  /// How long a checked cleanup waits for its landing decision before treating it as not a miss.
  /// Above the paste watch's scheduled cap (`PasteRevealPatience.capMs`, 2,500 ms, #4426) plus a
  /// final read. A verdict delayed past it by slow Accessibility reads or a busy main actor, or
  /// one that never comes, reaches it and is treated as not a miss.
  /// `watchCapIsInsideTheDecisionBound` checks the gap.
  nonisolated static let landingDecisionBoundSeconds = 3.0

  /// Leave this take's legacy text on the board for a manual ⌘V, or yield to whoever wrote it.
  ///
  /// - Parameter rewriteUnconditionally: true when the paste write was marked transient (the
  ///   `.restore` operation). The text may already be on the board, but with the marker, so it is
  ///   written again unmarked or the kept dictation stays out of the user's clipboard history (#3528).
  private static func keepDictation(
    _ legacyText: String, owned: Int, on board: NSPasteboard, rewriteUnconditionally: Bool
  ) -> KeepResult {
    guard board.changeCount == owned else { return .kept(.yielded) }
    if rewriteUnconditionally || !boardHolds(legacyText, board) {
      if let write = testKeepWriteOverride {
        write(legacyText, board)
      } else {
        PasteService.copyToClipboard(legacyText, to: board, kind: .kept)
      }
    }
    let afterAttempt = board.changeCount
    guard boardHolds(legacyText, board),
      !rewriteUnconditionally || !boardCarriesTransientMarker(board)
    else {
      return .writeFailed(changeCountAfterAttempt: afterAttempt)
    }
    return .kept(.retained(changeCount: board.changeCount))
  }

  /// This task wrote the board mid-wait: the slot's ownership count follows, so a delivery or a
  /// manual request compares against the board as it now stands.
  private static func rebasePending(_ id: UUID, to changeCount: Int) {
    guard let current = pending, current.id == id else { return }
    pending = Pending(
      id: id, operation: current.operation, changeCountAfterPaste: changeCount,
      task: current.task)
  }

  private static func finish(_ id: UUID) {
    guard pending?.id == id else { return }
    pending = nil
  }
}
