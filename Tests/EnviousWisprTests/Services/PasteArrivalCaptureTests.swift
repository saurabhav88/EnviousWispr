import ApplicationServices
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

/// The arrival session (#3106 PR A): one reader per key paste, a landing decision at the first new
/// occurrence or at the deadline, a late-hit shadow for a potential miss, one report, and #996's
/// separately timed edit-watch capture. Driven by the scripted AX fake and the logical clock:
/// nothing here waits on wall time.
@MainActor
@Suite(.tags(.productOutcome))
struct PasteArrivalCaptureTests {
  let ax = PastedRegionFakeAX()
  let scheduler = PastedRegionFakeScheduler()
  let pid: pid_t = 42
  final class Reports { var list: [PasteArrivalObservation] = [] }
  let reports = Reports()
  var field: AXUIElement { PastedRegionFakeAX.field(pid) }

  init() {
    // The baseline asks the application for its focus; every later read asks by pid.
    ax.focusedByApplication[pid] = .element(PastedRegionFakeAX.field(pid))
    ax.focused[pid] = .element(PastedRegionFakeAX.field(pid))
    ax.reads = [.text("Hi ")]
    ax.selectedRange = .range(location: 3, length: 0)
  }

  func prepare(
    _ payload: String = "Sarah ", tier: PasteTier = .cgEvent,
    bundle: String? = "com.apple.TextEdit",
    patience: PasteRevealPatience? = nil, origin: String? = nil,
    landingCheckExpected: Bool = false, superseding: PasteArrivalCapture? = nil,
    log: (@MainActor (String) -> Void)? = nil
  ) throws -> PasteArrivalCapture {
    let reports = self.reports
    // Not `#require`: its expansion wants a Sendable value, and a session holds AX handles.
    guard
      let session = PasteArrivalCapture.prepare(
        .init(
          tier: tier, pid: pid, takeID: "take-1", bundleID: bundle, payload: payload,
          origin: origin, landingCheckExpected: landingCheckExpected),
        superseding: superseding, capturedTarget: nil, restoringCapturedTimeoutTo: 0, ax: ax,
        scheduler: scheduler, patience: patience, report: { reports.list.append($0) }, log: log)
    else { throw NotPrepared() }
    return session
  }

  struct NotPrepared: Error {}

  /// Waits for a signal FROM THE SESSION (`arm` receives the one-shot `fire`). The fake clock
  /// drives behaviour; the wall-clock deadline only turns a signal that never comes into a loud
  /// failure instead of a hung suite.
  @MainActor
  static func awaitSignal(
    _ what: String, sourceLocation: SourceLocation = #_sourceLocation,
    arm: (@escaping @MainActor () -> Void) -> Void
  ) async {
    final class Once { var done = false }
    let once = Once()
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      let fire: @MainActor () -> Void = {
        guard !once.done else { return }
        once.done = true
        continuation.resume()
      }
      arm(fire)
      Task { @MainActor in
        // deadline-fallback: only reached when the subject never signals; normal runs resume first.
        try? await Task.sleep(for: .seconds(5))
        guard !once.done else { return }
        Issue.record("never signalled: \(what)", sourceLocation: sourceLocation)
        fire()
      }
    }
  }

  /// #996's answer, kept on the main actor: it holds AX handles, so it cannot leave through a
  /// `Task`'s value. `result()` waits for the session's own resolution, not for time.
  @MainActor
  final class EditProbe {
    private(set) var outcome: PastedRegionCaptureOutcome?
    private var resolved: (@MainActor () -> Void)?
    func finish(_ outcome: PastedRegionCaptureOutcome) {
      self.outcome = outcome
      resolved?()
    }
    func result() async -> PastedRegionCaptureOutcome {
      if outcome == nil {
        await PasteArrivalCaptureTests.awaitSignal("#996's request resolved") { fire in
          resolved = fire
        }
      }
      return outcome ?? .ended(.captureUnsupported)
    }
  }

  var registration: PastedRegionFakeRegistration? { ax.landingRegistrations.last }

  // MARK: Reader preference (#4426)

  /// WhatsApp and Messages expose an EMPTY composer only through the range reader (no AXValue) and
  /// the filled one through AXValue. Before #4426 the arrival read switched readers, so a landed
  /// paste was `reader_changed` and, after a fast Send emptied the box, `absent` plus "Copied".
  @Test(
    "An empty range baseline confirms the paste through that reader when AXValue appears",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func emptyRangeBaselineKeepsComparableReader() throws {
    ax.reads = [.absent]
    ax.counts = [.count(0)]
    ax.selectedRange = .range(location: 0, length: 0)
    let session = try prepare()

    ax.reads = [.text("Sarah ")]
    ax.counts = [.count(6)]
    ax.rangeReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 300)

    #expect(session.landing == .found(.sameField))
  }

  @Test("A stale preferred range cannot authorize absence while AXValue exposes text")
  func stalePreferredRangeCannotStrengthenMiss() throws {
    ax.reads = [.absent]
    ax.counts = [.count(0)]
    let session = try prepare()
    ax.reads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 300)

    #expect(session.landing == .inconclusive(.readerChanged))
    #expect(ax.rangeCalls.isEmpty, "the host still reports an empty range")
  }

  @Test("Absent and non-text preferred ranges may reselect, without cross-reader confirmation")
  func unavailablePreferredRangeRemainsIncomparable() throws {
    for unavailable in [PastedRegionValueRead.absent, .notText] {
      ax.reads = [.absent]
      ax.counts = [.count(0)]
      let session = try prepare()
      ax.reads = [.text("Sarah ")]
      ax.counts = [.count(6)]
      ax.rangeReads = [unavailable]
      session.commit()
      scheduler.advance(ms: 300)

      #expect(session.landing == .inconclusive(.readerChanged))
    }
  }

  @Test("A failed preferred range is not rescued by a populated AXValue")
  func failedPreferredRangePreservesFailure() throws {
    ax.reads = [.absent]
    ax.counts = [.count(0)]
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 275)
    ax.reads = [.text("Sarah ")]
    ax.counts = [.count(6)]
    ax.rangeReads = [.failed(.cannotComplete)]
    let valueReads = ax.readCount
    scheduler.advance(ms: 25)

    #expect(session.landing == .cannotRead(.queryFailed))
    #expect(ax.readCount == valueReads, "query failure must not trigger alternate-reader rescue")
  }

  @Test("An unstable preferred range keeps its retryable final disposition")
  func unstablePreferredRangePreservesUncertainty() throws {
    ax.reads = [.absent]
    ax.counts = [.count(0)]
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 275)
    ax.reads = [.text("Sarah ")]
    ax.counts = [.count(6), .count(7)]
    ax.rangeReads = [.text("Sarah ")]
    let valueReads = ax.readCount
    scheduler.advance(ms: 25)

    #expect(session.landing == .inconclusive(.unstable))
    #expect(ax.readCount == valueReads, "a changing range is not an unavailable attribute")
  }

  @Test("An over-limit preferred range refuses before reading another representation")
  func overLimitPreferredRangeIsNotReselected() throws {
    ax.reads = [.absent]
    ax.counts = [.count(0)]
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 275)
    ax.reads = [.text("Sarah ")]
    ax.counts = [.count(PastedRegionTiming.maxValueUTF16 + 1)]
    let valueReads = ax.readCount
    scheduler.advance(ms: 25)

    #expect(session.landing == .cannotRead(.unsupported))
    #expect(ax.readCount == valueReads)
    #expect(ax.rangeCalls.isEmpty, "over-limit text must not be materialized")
  }

  @Test("A reader preference never follows focus to a different field")
  func preferredReaderIsBoundToItsOriginalField() throws {
    ax.reads = [.absent]
    ax.counts = [.count(0)]
    let session = try prepare()
    ax.focused[pid] = .element(AXUIElementCreateApplication(99))
    ax.reads = [.text("Sarah ")]
    ax.counts = [.count(6)]
    ax.rangeReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 300)

    #expect(session.landing == .inconclusive(.moved))
    #expect(
      ax.rangeCalls.isEmpty, "the original field's range reader cannot describe another field")
  }

  // MARK: Retention verdict and learned patience (#4426)

  /// Teaches `patience` `count` admitted sightings of `ms` for TextEdit, outside any session.
  func teach(
    _ patience: PasteRevealPatience, _ ms: Int, count: Int = 1,
    bundle: String = "com.apple.TextEdit"
  ) {
    for _ in 0..<count {
      let token = patience.recordDispatch(bundleID: bundle)!
      patience.recordSighting(token, revealMs: ms)
    }
  }

  @Test("A found paste resolves the retention verdict at once, as found")
  func foundResolvesRetentionAtOnce() async throws {
    let session = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .found(.sameField))
  }

  @Test(
    "A sighting at 500 ms, after the 300 ms absent decision, is found for the clipboard",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func lateHitWithinPatienceIsFoundForRetention() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    #expect(session.retentionSettled == false, "a potential miss waits for its patience")
    scheduler.advance(ms: 175)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .found(.sameField))
    // The historical observation is unchanged.
    #expect(reports.list.map(\.landing) == [.absent])
    #expect(reports.list.first?.resolveMs == 300)
    #expect(reports.list.first?.lateCheck == .found(ms: 500))
  }

  @Test("An untouched miss keeps its absent decision exactly at the default 1,500 ms patience")
  func untouchedMissResolvesAtPatience() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 1_499)
    #expect(session.retentionSettled == false)
    scheduler.advance(ms: 1)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .absent)
    #expect(reports.list.isEmpty, "still watched to the 2,500 ms cap")
    scheduler.advance(ms: 1_000)
    #expect(reports.list.map(\.lateCheck) == [.completedNoHit])
  }

  @Test("A sighting after patience keeps the verdict but teaches: 1,800 ms grows patience to 2,500")
  func hitAfterPatienceTeachesWithoutRewriting() async throws {
    let patience = PasteRevealPatience()
    let session = try prepare(patience: patience)
    session.commit()
    scheduler.advance(ms: 1_500)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .absent)
    scheduler.advance(ms: 275)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .absent, "a resolved verdict is never rewritten")
    #expect(reports.list.first?.lateCheck == .found(ms: 1_800))
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 2_500)
  }

  @Test("A sighting at the same moment patience runs out is found, not kept")
  func sameMomentSightingBeatsPatience() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 1_499)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 1)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .found(.sameField))
  }

  @Test("Permission lost just before patience runs out never keeps the dictation")
  func permissionLostAtPatienceDoesNotRetain() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 1_499)
    ax.trusted = false
    scheduler.advance(ms: 1)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == nil)
  }

  @Test("A watch that lost its destination neither keeps nor learns when the text shows up later")
  func lostThenReturnedTeachesNothing() async throws {
    let patience = PasteRevealPatience()
    teach(patience, 20, count: 9)
    let session = try prepare(patience: patience)
    session.commit()
    scheduler.advance(ms: 300)
    registration?.fire(.focusedElementChanged, element: AXUIElementCreateApplication(7_777))
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == nil)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 200)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == nil, "a resolved verdict is never rewritten")
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 1_500, "still nine samples")
  }

  @Test("Patience never resolves sooner than the app's own deadline: Ghostty stays at 700 ms")
  func patienceRespectsTheDeadlineFloor() throws {
    let patience = PasteRevealPatience()
    teach(patience, 20, count: 25, bundle: "com.mitchellh.ghostty")
    #expect(patience.patienceMs(bundleID: "com.mitchellh.ghostty") == 300)
    let session = try prepare(bundle: "com.mitchellh.ghostty", patience: patience)
    session.commit()
    #expect(session.effectivePatienceMs == 700)
  }

  @Test("Losing the destination before patience never keeps the dictation")
  func lostComparisonBeforePatienceDoesNotRetain() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    registration?.fire(.focusedElementChanged, element: AXUIElementCreateApplication(7_777))
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == nil)
    #expect(session.landing == .absent, "the historical decision is unchanged")
  }

  @Test(
    "A field edited during the watch without the text appearing never keeps the dictation",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4426"))
  func editedFieldDuringTheWatchDoesNotRetain() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    ax.reads = [.text("Hi there ")]
    scheduler.advance(ms: 25)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == nil)
    scheduler.advance(ms: 2_200)
    #expect(session.landing == .absent, "the historical decision is unchanged")
    #expect(reports.list.map(\.lateCheck) == [.completedNoHit], "the late check is unchanged")
  }

  @Test("Cancellation resolves an open verdict to nil and never rewrites a resolved one")
  func cancellationAndResolvedVerdicts() async throws {
    let open = try prepare()
    open.commit()
    scheduler.advance(ms: 300)
    open.cancel()
    try #require(open.retentionSettled)
    #expect(await open.retentionVerdict() == nil)

    let resolved = try prepare()
    resolved.commit()
    scheduler.advance(ms: 1_500)
    resolved.cancel()
    try #require(resolved.retentionSettled)
    #expect(await resolved.retentionVerdict() == .absent)
  }

  @Test("Uncommitted and edit-only sessions have no verdict")
  func uncommittedAndEditOnlyHaveNoVerdict() async throws {
    let armed = try prepare()
    #expect(await armed.retentionVerdict() == nil)
    let editOnly = PasteArrivalCapture.editOnly(
      pid: pid, bundleID: "com.apple.TextEdit", payload: "Sarah ", ax: ax, scheduler: scheduler)
    #expect(await editOnly.retentionVerdict() == nil)
  }

  @Test("Concurrent waiters share one verdict")
  func concurrentRetentionWaitersShareOneVerdict() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    let first = Task { await session.retentionVerdict() }
    let second = Task { await session.retentionVerdict() }
    await Self.awaitSignal("two waiters joined") { fire in
      var joined = 0
      session.onLandingWaiter = {
        joined += 1
        if joined == 2 { fire() }
      }
    }
    scheduler.advance(ms: 1_200)
    try #require(session.retentionSettled)
    #expect(await first.value == .absent)
    #expect(await second.value == .absent)
  }

  @Test("One paste teaches exactly one sample: the tenth admitted sample shrinks once, to 1,350")
  func onePasteTeachesOneSample() throws {
    let patience = PasteRevealPatience()
    teach(patience, 20, count: 9)
    let session = try prepare(patience: patience)
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    #expect(session.landing == .found(.sameField))
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 1_350)
  }

  @Test("An older paste's sighting is refused once a newer paste to the same app was dispatched")
  func overlappedPasteDoesNotTeach() throws {
    let patience = PasteRevealPatience()
    let older = try prepare(patience: patience)
    older.commit()
    let newer = try prepare(patience: patience)
    newer.commit()
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    // Both sessions see the text; only the newer dispatch may teach. One 25 ms sample during
    // warm-up leaves the default; a refused one leaves it too, so check the count via warm-up.
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 1_500)
    teach(patience, 20, count: 8)
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 1_500, "nine admitted so far")
    teach(patience, 20)
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 1_350)
  }

  @Test("After a bounded contaminated sample (2,400 to 2,160), a 1,000 ms arrival is still found")
  func contaminatedPatienceStillCoversASlowArrival() async throws {
    let patience = PasteRevealPatience()
    teach(patience, 1_600, count: 9)
    teach(patience, 500)
    #expect(patience.patienceMs(bundleID: "com.apple.TextEdit") == 2_160)
    let session = try prepare(patience: patience)
    session.commit()
    #expect(session.effectivePatienceMs == 2_160)
    scheduler.advance(ms: 1_000)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    try #require(session.retentionSettled)
    #expect(await session.retentionVerdict() == .found(.sameField))
  }

  // MARK: Positives

  @Test("Ghostty's miss waits for its own 700 ms deadline; another app's is decided at 300 ms")
  func slowRevealAppWaitsLonger() throws {
    let ghostty = try prepare(bundle: "com.mitchellh.ghostty")
    ghostty.commit()
    scheduler.advance(ms: 300)
    #expect(ghostty.landing == nil, "not decided at the default deadline")
    scheduler.advance(ms: 400)
    #expect(ghostty.landing == .absent)
    ghostty.cancel()

    let textEdit = try prepare()
    textEdit.commit()
    scheduler.advance(ms: 300)
    #expect(textEdit.landing == .absent)
    textEdit.cancel()
  }

  @Test(
    "a value notification wakes a read that finds the new occurrence at once; one report, all torn down"
  )
  func immediateHit() throws {
    let session = try prepare()
    #expect(session.registrationComplete)
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    registration?.fire(.valueChanged)
    #expect(session.landing == .found(.sameField))
    #expect(reports.list.count == 1)
    #expect(reports.list.first?.lateCheck == .notApplicable)
    #expect(reports.list.first?.resolveMs == 0)
    #expect(registration?.invalidated == 1)
    #expect(scheduler.pending.isEmpty, "no timer outlives the decision")
  }

  @Test("without notifications the 25 ms poll finds the paste")
  func hitAfterPolling() throws {
    let session = try prepare()
    ax.reads = [.text("Hi "), .text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    #expect(session.landing == nil)
    scheduler.advance(ms: 25)
    #expect(session.landing == .found(.sameField))
    #expect(reports.list.map(\.resolveMs) == [50])
  }

  @Test("an identical chunk pasted twice is found by its count, not by its words")
  func repeatedChunkIsFound() throws {
    ax.reads = [.text("thanks ")]
    ax.selectedRange = .range(location: 7, length: 0)
    let session = try prepare("thanks ")
    ax.reads = [.text("thanks thanks ")]
    session.commit()
    scheduler.advance(ms: 25)
    #expect(session.landing == .found(.sameField))
  }

  @Test("a partial registration can still find a positive")
  func partialRegistrationFindsAPositive() throws {
    ax.landingNotificationFailures = [.elementDestroyed]
    let session = try prepare()
    #expect(session.registrationComplete == false)
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    #expect(session.landing == .found(.sameField))
  }

  // MARK: Negatives and their guards

  @Test(
    "a stable field without the text is absent at 300 ms, then watched to the 2.5 s cap before one report (#4426)"
  )
  func stableMissShadowsThenReports() throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 299)
    #expect(session.landing == nil)
    scheduler.advance(ms: 1)
    #expect(session.landing == .absent)
    #expect(session.phase == .shadowing)
    #expect(reports.list.isEmpty, "a potential miss reports only after its shadow")
    scheduler.advance(ms: 2_200)
    #expect(reports.list.count == 1)
    #expect(reports.list.first?.landing == .absent)
    #expect(reports.list.first?.lateCheck == .completedNoHit)
    #expect(reports.list.first?.resolveMs == 300)
    #expect(scheduler.pending.isEmpty)
  }

  @Test("text that appears after the decision is a late hit; the decision stands")
  func lateHitAfterTheDecision() throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    #expect(session.landing == .absent)
    #expect(reports.list.map(\.lateCheck) == [.found(ms: 325)])
  }

  @Test(
    "an incomplete registration, a focus change or a destroyed element makes a negative inconclusive"
  )
  func negativesNeedAnIntactComparison() throws {
    ax.landingNotificationFailures = [.elementDestroyed]
    let partial = try prepare()
    partial.commit()
    scheduler.advance(ms: 300)
    #expect(partial.landing == .inconclusive(.registrationIncomplete))

    ax.landingNotificationFailures = []
    let focus = try prepare()
    focus.commit()
    registration?.fire(.focusedElementChanged)
    scheduler.advance(ms: 300)
    #expect(focus.landing == .inconclusive(.focusChanged))

    let destroyed = try prepare()
    destroyed.commit()
    registration?.fire(.elementDestroyed)
    scheduler.advance(ms: 300)
    #expect(destroyed.landing == .inconclusive(.elementDestroyed))
  }

  @Test("a focus notification naming the pre-write focus is a re-announcement, not a move (#3152)")
  func focusReannouncementKeepsTheMiss() throws {
    // Chrome re-posts the unchanged page focus after a Cmd+V into it (measured, #3152).
    let session = try prepare()
    session.commit()
    registration?.fire(.focusedElementChanged, element: field)
    registration?.fire(.focusedElementChanged, element: field)
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    // Still a miss the shadow watches to the end: the re-announcement lost nothing.
    registration?.fire(.focusedElementChanged, element: field)
    scheduler.advance(ms: 2_200)
    #expect(reports.list.map(\.lateCheck) == [.completedNoHit])
  }

  @Test("a focus notification naming another element is a move, even if focus comes back (#3152)")
  func focusElsewhereStaysInconclusive() throws {
    let other = AXUIElementCreateApplication(7_777)
    let moved = try prepare()
    moved.commit()
    registration?.fire(.focusedElementChanged, element: other)
    scheduler.advance(ms: 300)
    #expect(moved.landing == .inconclusive(.focusChanged))

    // Away and back: the move is not undone by a later notification naming the original field.
    let bounced = try prepare()
    bounced.commit()
    registration?.fire(.focusedElementChanged, element: other)
    registration?.fire(.focusedElementChanged, element: field)
    scheduler.advance(ms: 300)
    #expect(bounced.landing == .inconclusive(.focusChanged))
  }

  @Test("with nothing focused before the write, every focus notification is a move (#3152)")
  func noPriorFocusHasNothingToReannounce() throws {
    ax.focusedByApplication[pid] = .noFocus
    ax.focused[pid] = .noFocus
    let session = try prepare()
    session.commit()
    registration?.fire(.focusedElementChanged, element: field)
    scheduler.advance(ms: 300)
    #expect(session.landing == .inconclusive(.focusChanged))
  }

  @Test("in the shadow, another element censors the late check; the pre-write focus does not")
  func shadowCensorsOnlyARealMove() throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    registration?.fire(.focusedElementChanged, element: field)
    registration?.fire(.focusedElementChanged, element: AXUIElementCreateApplication(7_777))
    scheduler.advance(ms: 2_200)
    #expect(reports.list.map(\.lateCheck) == [.censored])
  }

  @Test("an unstable final read is inconclusive, never absent")
  func unstableIsNotAbsent() throws {
    let session = try prepare()
    ax.reads = [.unstable]
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .inconclusive(.unstable))
    #expect(reports.list.count == 1, "not a miss: reported at once, no shadow")
  }

  @Test(
    "with the text already there, an unchanged count needs a selection that rules out an identical replacement"
  )
  func nonzeroBaselineNeedsTheSelection() throws {
    ax.reads = [.text("thanks ")]
    ax.selectedRange = .range(location: 7, length: 0)
    let caret = try prepare("thanks ")
    caret.commit()
    scheduler.advance(ms: 300)
    #expect(caret.landing == .absent)

    ax.selectedRange = .unavailable
    let unknown = try prepare("thanks ")
    unknown.commit()
    scheduler.advance(ms: 300)
    #expect(unknown.landing == .inconclusive(.selectionUnavailable))

    ax.selectedRange = .range(location: 0, length: 7)
    let over = try prepare("thanks ")
    over.commit()
    scheduler.advance(ms: 300)
    #expect(over.landing == .inconclusive(.selectionOverlap))
  }

  @Test("nothing focused before and throughout is no_target; something focused later is not")
  func noTarget() throws {
    ax.focusedByApplication[pid] = .noFocus
    ax.focused[pid] = .noFocus
    let none = try prepare()
    #expect(none.registrationComplete)
    none.commit()
    scheduler.advance(ms: 300)
    #expect(none.landing == .noTarget)

    let moved = try prepare()
    ax.focused[pid] = .element(field)
    moved.commit()
    scheduler.advance(ms: 300)
    #expect(moved.landing == .inconclusive(.moved))
  }

  @Test(
    "an unknown manual-accessibility answer, a secure field, or an unreadable baseline never makes a negative"
  )
  func unknownEvidenceIsNotANegative() throws {
    ax.manualReadFails = [pid]
    let unknown = try prepare()
    unknown.commit()
    scheduler.advance(ms: 300)
    #expect(unknown.landing == .inconclusive(.manualAccessibilityUnknown))

    ax.manualReadFails = []
    ax.subroles["\(CFHash(field))"] = .subrole(kAXSecureTextFieldSubrole as String)
    let secure = try prepare()
    secure.commit()
    scheduler.advance(ms: 300)
    #expect(secure.landing == .cannotRead(.baselineUnreadable))
  }

  @Test(
    "a front-app change is an app switch even for a destination inactive at both reads, and it outranks an unreadable baseline (#3423)"
  )
  func switchTokenKeepsTheFrontComparison() throws {
    ax.subroles["\(CFHash(field))"] = .subrole(kAXSecureTextFieldSubrole as String)
    ax.frontmost = 7
    let steady = try prepare()
    steady.commit()
    scheduler.advance(ms: 300)
    #expect(steady.landing == .cannotRead(.baselineUnreadable), "no switch: B stayed front")

    let switched = try prepare()
    switched.commit()
    ax.frontmost = 8
    scheduler.advance(ms: 300)
    #expect(switched.landing == .inconclusive(.appSwitched), "B to C, neither the destination")
  }

  @Test(
    "a launcher destination is observed as active, and losing the keyboard focus is an app switch (#3423)"
  )
  func focusOwnerDestination() throws {
    ax.frontmost = 7
    ax.keyboardFocus = .focused(element: field, ownerPID: pid)
    let landed = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    landed.commit()
    scheduler.advance(ms: 25)
    #expect(landed.landing == .found(.sameField), "the panel's field is read, not a mismatch")

    ax.reads = [.text("Hi ")]
    let closed = try prepare()
    closed.commit()
    ax.keyboardFocus = .focused(element: PastedRegionFakeAX.field(9), ownerPID: 9)
    scheduler.advance(ms: 300)
    #expect(closed.landing == .inconclusive(.appSwitched), "the panel closed: never a miss")
  }

  @Test("only the same field through the same reader proves a new occurrence")
  func positivesNeedTheSameFieldAndReader() throws {
    // Another field already holding the phrase proves nothing.
    let other = AXUIElementCreateApplication(99)
    let moved = try prepare()
    ax.focused[pid] = .element(other)
    ax.reads = [.text("Sarah ")]
    moved.commit()
    scheduler.advance(ms: 300)
    #expect(moved.landing == .inconclusive(.moved))

    // No readable baseline: an occurrence seen later may have been there all along.
    ax.focused[pid] = .element(field)
    ax.focusedByApplication[pid] = .queryFailed(.cannotComplete)
    let blind = try prepare()
    blind.commit()
    scheduler.advance(ms: 300)
    #expect(blind.landing == .cannotRead(.baselineUnreadable))

    // The same field read through the other reader is not comparable.
    ax.focusedByApplication[pid] = .element(field)
    ax.reads = [.text("Hi ")]
    let changedReader = try prepare()
    ax.reads = [.absent]
    ax.counts = [.count(9)]
    ax.rangeReads = [.text("Hi Sarah ")]
    changedReader.commit()
    scheduler.advance(ms: 300)
    #expect(changedReader.landing == .inconclusive(.readerChanged))
  }

  @Test("#5556: only a read-back direct write or a new occurrence proves that the paste arrived")
  func arrivalProof() async throws {
    let arrived = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    arrived.commit()
    scheduler.advance(ms: 300)
    #expect(await arrived.arrivalProven())

    ax.reads = [.text("Hi ")]
    let missed = try prepare()
    missed.commit()
    scheduler.advance(ms: 3_000)
    #expect(await missed.arrivalProven() == false)

    // The same text already stood in the box and the field is now read another way: #996 would
    // watch that one occurrence, and nothing shows that this paste added it.
    ax.reads = [.text("Sarah ")]
    let old = try prepare()
    ax.reads = [.absent]
    ax.counts = [.count(6)]
    ax.rangeReads = [.text("Sarah ")]
    old.commit()
    scheduler.advance(ms: 3_000)
    #expect(await old.arrivalProven() == false)

    for verified in [true, false] {
      let direct = PasteArrivalCapture.editOnly(
        pid: pid, bundleID: "com.apple.TextEdit", payload: "Sarah ", writeVerified: verified,
        ax: ax, scheduler: scheduler)
      #expect(await direct.arrivalProven() == verified)
    }
  }

  @Test("an unrelated edit with the phrase still absent is inconclusive, not absent")
  func unrelatedEditIsNotAbsent() throws {
    let session = try prepare()
    ax.reads = [.text("Bye ")]
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .inconclusive(.valueChanged))
  }

  @Test("a saved selection is validated before any arithmetic")
  func selectionIsValidated() throws {
    ax.reads = [.text("thanks ")]
    for bad: PastedRegionSelectedRange in [
      .range(location: Int.max, length: 1), .range(location: -1, length: 0),
      .range(location: 0, length: -1), .range(location: 50, length: 0),
    ] {
      ax.selectedRange = bad
      let session = try prepare("thanks ")
      session.commit()
      scheduler.advance(ms: 300)
      #expect(session.landing == .inconclusive(.selectionUnavailable), "\(bad)")
    }
  }

  @Test("no focus with an unknown manual-accessibility answer is not no_target")
  func noFocusNeedsAKnownHost() throws {
    ax.focusedByApplication[pid] = .noFocus
    ax.focused[pid] = .noFocus
    ax.manualReadFails = [pid]
    let session = try prepare(bundle: "com.google.Chrome")
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .inconclusive(.manualAccessibilityUnknown))
  }

  @Test("a host that needs the opt-in is never no_target, whether or not its opt-in succeeds")
  func noFocusOnAManualHostIsNeverNoTarget() throws {
    ax.focusedByApplication[pid] = .noFocus
    ax.focused[pid] = .noFocus
    ax.manualHosts = [pid]
    for succeeds in [false, true] {
      ax.enableSucceeds = succeeds
      reports.list = []
      let session = try prepare(bundle: "com.google.Chrome")
      session.commit()
      scheduler.advance(ms: 300)
      #expect(session.landing == .inconclusive(.manualAccessibilityHost), "opt-in \(succeeds)")
      #expect(reports.list.count == 1, "not a miss: reported at once, no shadow")
    }
    // The control: a host that needs no opt-in, with the same answers, is no_target.
    ax.manualHosts = []
    let native = try prepare()
    native.commit()
    scheduler.advance(ms: 300)
    #expect(native.landing == .noTarget)
  }

  @Test(
    "permission lost by the final read is cannot_read/permission_lost behind every comparison doubt"
  )
  func permissionLossIsNeverHidden() throws {
    // Each doubt alone (trust intact) is its own inconclusive; with trust gone it is permission_lost.
    let doubts: [(String, PasteArrivalLanding, () -> Void)] = [
      (
        "manual host, nothing focused", .inconclusive(.manualAccessibilityHost),
        {
          ax.focusedByApplication[pid] = .noFocus
          ax.focused[pid] = .noFocus
          ax.manualHosts = [pid]
        }
      ),
      (
        "unknown host, nothing focused", .inconclusive(.manualAccessibilityUnknown),
        {
          ax.focusedByApplication[pid] = .noFocus
          ax.focused[pid] = .noFocus
          ax.manualReadFails = [pid]
        }
      ),
      (
        "incomplete registration", .inconclusive(.registrationIncomplete),
        {
          ax.landingNotificationFailures = [.elementDestroyed]
        }
      ),
      ("spent budget", .inconclusive(.budgetSpent), { scheduler.tickPerNowRead = 150 }),
    ]
    for (name, doubtAlone, arrange) in doubts {
      for losesTrust in [false, true] {
        ax.trusted = true
        ax.focusedByApplication[pid] = .element(field)
        ax.focused[pid] = .element(field)
        ax.manualHosts = []
        ax.manualReadFails = []
        ax.landingNotificationFailures = []
        arrange()
        let session = try prepare()
        scheduler.tickPerNowRead = 0
        session.commit()
        if losesTrust { ax.trusted = false }
        scheduler.advance(ms: 300)
        let expected = losesTrust ? .cannotRead(.permissionLost) : doubtAlone
        #expect(session.landing == expected, "\(name), trust lost: \(losesTrust)")
      }
    }
  }

  @Test("a destination lost during the shadow censors the late check instead of claiming no hit")
  func shadowLossCensors() throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    registration?.fire(.focusedElementChanged)
    scheduler.advance(ms: 2_200)
    #expect(reports.list.map(\.lateCheck) == [.censored])
    #expect(reports.list.first?.landing == .absent, "the decision stands")
  }

  @Test("a shadow read that cannot finish counting censors the late check")
  func incompleteShadowReadCensors() throws {
    // A text whose count can run out of budget on an adversarial field: 100 "a" then "c".
    let payload = String(repeating: "a", count: 100) + "c"
    let session = try prepare(payload)
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    // One shadow read of the same element through the same reader whose count spends its budget
    // (about 19,900 starts x 101 units), then the ordinary field again.
    ax.reads = [.text(String(repeating: "a", count: 19_999) + "b"), .text("Hi ")]
    scheduler.advance(ms: 2_200)
    #expect(reports.list.map(\.lateCheck) == [.censored])
  }

  @Test("a #996 target captured before cancellation is not handed out after it")
  func cancelledSessionHandsOutNoCachedTarget() async throws {
    let session = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    guard case .captured = await startEditRequest(session).result() else {
      Issue.record("expected a capture before cancellation")
      return
    }
    session.cancel()
    let reads = ax.readCount
    let again = await session.editWatchCapture(pastedAtMs: 0)
    #expect(again == .ended(.captureUnsupported))
    #expect(ax.readCount == reads)
  }

  // MARK: Cancellation and stale callbacks

  @Test(
    "cancel before commit is silent; after commit it is inconclusive/cancelled; after the decision it keeps it"
  )
  func cancellation() async throws {
    let unwritten = try prepare()
    unwritten.cancelUnlessCommitted()
    #expect(await unwritten.landingDecision() == nil)
    #expect(reports.list.isEmpty)
    #expect(registration?.invalidated == 1)

    let early = try prepare()
    early.commit()
    early.cancel()
    #expect(early.landing == .inconclusive(.cancelled))
    #expect(reports.list.last?.lateCheck == .censored)

    let late = try prepare()
    late.commit()
    scheduler.advance(ms: 300)
    late.cancel()
    #expect(late.landing == .absent)
    #expect(reports.list.last?.lateCheck == .censored)
    #expect(reports.list.count == 2, "one report per committed session")
    late.cancel()
    #expect(reports.list.count == 2)
  }

  @Test("callbacks queued before teardown do nothing")
  func staleCallbacks() throws {
    let session = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    registration?.fire(.valueChanged)
    let reads = ax.readCount
    registration?.fire(.valueChanged)
    registration?.fire(.focusedElementChanged)
    scheduler.advance(ms: 2_000)
    #expect(ax.readCount == reads)
    #expect(reports.list.count == 1)
  }

  @Test("every waiter gets the same decision")
  func waitersShareTheDecision() async throws {
    let session = try prepare()
    session.commit()
    final class Count { var joined = 0 }
    let count = Count()
    await Self.awaitSignal("two landing waiters joined") { fire in
      session.onLandingWaiter = {
        count.joined += 1
        if count.joined == 2 { fire() }
      }
      Task { _ = await session.landingDecision() }
      Task { _ = await session.landingDecision() }
    }
    let first = Task { await session.landingDecision() }
    scheduler.advance(ms: 300)
    #expect(await first.value == .absent)
    #expect(await session.landingDecision() == .absent)
  }

  // MARK: #996's edit-watch capture

  /// Starts #996's request and returns once its first read has happened, so the test can move
  /// the clock while the request is still waiting.
  func startEditRequest(_ session: PasteArrivalCapture, pastedAtMs: Int = 0) async -> EditProbe {
    let probe = EditProbe()
    await Self.awaitSignal("#996's first read") { fire in
      session.onEditAttempt = fire
      Task { @MainActor in probe.finish(await session.editWatchCapture(pastedAtMs: pastedAtMs)) }
    }
    return probe
  }

  @Test("#996 gets the new occurrence even when it asks long after the landing session ended")
  func editRequestAfterTheSession() async throws {
    let session = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    #expect(session.phase == .finished)
    scheduler.advance(ms: 2_000)
    let probe = await startEditRequest(session, pastedAtMs: 7)
    guard case .captured(let target) = await probe.result() else {
      Issue.record("expected captured")
      return
    }
    #expect(target.renderedText == "Sarah ")
    #expect(target.anchors == PastedRegionAnchors(before: "Hi ", after: ""))
    #expect(target.pastedAtMs == 7)
  }

  @Test("#996's grace runs from its own request: not there yet, then there")
  func editRequestRetriesOnItsOwnTimer() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 2_600)  // the landing session has decided and shadowed out
    #expect(session.phase == .finished)
    let probe = await startEditRequest(session)
    scheduler.advance(ms: 1_000)
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    guard case .captured = await probe.result() else {
      Issue.record("expected captured within the request's own 1.5 s")
      return
    }
  }

  @Test("#996's grace ends 1.5 s after its request with the not-found answer")
  func editRequestGivesUp() async throws {
    let session = try prepare()
    session.commit()
    let probe = await startEditRequest(session)
    scheduler.advance(ms: 1_500)
    let outcome = await probe.result()
    #expect(outcome == .ended(.dictatedTextNotFound))
  }

  @Test(
    "#996 watches only the occurrence PROVEN new: the pre-write selection proves it, a caret never does"
  )
  func editRequestPicksOnlyTheNewOccurrence() async throws {
    // Where the paste went is known (the caret was at the end), so the new occurrence is [7, 14),
    // even with the post-paste caret parked on the OLD one at 7.
    ax.reads = [.text("thanks ")]
    ax.selectedRange = .range(location: 7, length: 0)
    let proven = try prepare("thanks ")
    ax.reads = [.text("thanks thanks ")]
    proven.commit()
    guard case .captured(let target) = await startEditRequest(proven).result() else {
      Issue.record("expected the proven new occurrence")
      return
    }
    #expect(target.anchors == PastedRegionAnchors(before: "thanks ", after: ""))

    // Without the pre-write selection the two alignments disagree ([7,14) or [0,7)): ambiguous.
    ax.reads = [.text("thanks ")]
    ax.selectedRange = .unavailable
    let unproven = try prepare("thanks ")
    ax.reads = [.text("thanks thanks ")]
    unproven.commit()
    let ambiguous = await startEditRequest(unproven).result()
    #expect(ambiguous == .ended(.anchorAmbiguous))
  }

  @Test(
    "a phrase absent before and present once after is this paste's, even when the ends coincide")
  func singleNewOccurrenceIsTheRegion() async throws {
    // #3105 live test (Ghostty): the old text ends like the pasted one ("Done." / "...name."), so
    // the suffix-first alignment ([3, 20)) cuts into the insertion [5, 22) and the two alignments
    // disagree; no selection is known. The phrase was absent before, so its only hit is the paste.
    ax.reads = [.text("Done.")]
    ax.selectedRange = .unavailable
    let pasted = try prepare("Sorab is my name.")
    ax.reads = [.text("Done.Sorab is my name.")]
    pasted.commit()
    guard case .captured(let target) = await startEditRequest(pasted).result() else {
      Issue.record("expected the only new occurrence")
      return
    }
    #expect(target.anchors == PastedRegionAnchors(before: "Done.", after: ""))
  }

  @Test("cancellation ends #996's request: before it is made, and while it is retrying")
  func cancellationEndsTheEditRequest() async throws {
    let finished = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    finished.commit()
    scheduler.advance(ms: 25)
    #expect(finished.phase == .finished)
    finished.cancel()
    let reads = ax.readCount
    let refused = await finished.editWatchCapture(pastedAtMs: 0)
    #expect(refused == .ended(.captureUnsupported))
    #expect(ax.readCount == reads, "a cancelled session reads nothing for #996")

    ax.reads = [.text("Hi ")]
    let retrying = try prepare()
    retrying.commit()
    let probe = await startEditRequest(retrying)
    scheduler.advance(ms: 50)
    retrying.cancel()
    let outcome = await probe.result()
    #expect(outcome == .ended(.captureUnsupported))
  }

  @Test("#996 withdrawing its request stops its reads at once; the landing shadow and report go on")
  func withdrawnEditRequestStopsReading() async throws {
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.phase == .shadowing)
    let probe = await startEditRequest(session)
    final class Count { var attempts = 0 }
    let count = Count()
    session.onEditAttempt = { count.attempts += 1 }
    scheduler.advance(ms: 50)
    let before = count.attempts
    #expect(before > 0, "the request is retrying")
    session.cancelEditWatchCapture()
    #expect(await probe.result() == .ended(.captureUnsupported))
    scheduler.advance(ms: 500)
    #expect(count.attempts == before, "no read for a withdrawn request")
    session.cancelEditWatchCapture()  // idempotent
    scheduler.advance(ms: 2_000)
    #expect(reports.list.map(\.lateCheck) == [.completedNoHit], "the landing report is untouched")
  }

  @Test(
    "a failed opt-in is asked again at a later read, at most three times, and never after it succeeds"
  )
  func failedOptInIsRetriedBounded() throws {
    ax.manualHosts = [pid]
    ax.enableSucceeds = false
    let recovers = try prepare()
    recovers.commit()
    scheduler.advance(ms: 25)
    #expect(ax.enableCalls == [pid])
    ax.enableSucceeds = true
    scheduler.advance(ms: 25)
    #expect(ax.enableCalls == [pid, pid], "asked again after the failure")
    scheduler.advance(ms: 100)
    #expect(ax.enableCalls == [pid, pid], "never again once it succeeded")
    recovers.cancel()

    ax.enableCalls = []
    ax.enableSucceeds = false
    let busy = try prepare()
    busy.commit()
    scheduler.advance(ms: 300)
    #expect(ax.enableCalls == [pid, pid, pid], "three bounded attempts, then no more")
    busy.cancel()
  }

  // MARK: Tier 1 (AX direct): #996 only

  func editOnly(_ payload: String = "Sarah ") -> PasteArrivalCapture {
    PasteArrivalCapture.editOnly(
      pid: pid, bundleID: "com.apple.TextEdit", payload: payload, ax: ax, scheduler: scheduler)
  }

  @Test(
    "a Tier 1 session observes no landing: no AX work, no timer, no decision, no report, nothing to await"
  )
  func editOnlyObservesNoLanding() async throws {
    let session = editOnly()
    #expect(session.phase == .finished)
    #expect(ax.readCount == 0 && ax.landingCalls.isEmpty && ax.landingRegistrations.isEmpty)
    #expect(ax.selectedRangeReads == 0 && ax.enableCalls.isEmpty)
    #expect(scheduler.scheduledCount == 0, "no deadline, poll or shadow")
    #expect(await session.landingDecision() == nil)
    await session.terminated()  // returns at once: the wiring's owner task holds nothing
    session.cancel()
    #expect(reports.list.isEmpty && scheduler.scheduledCount == 0)
  }

  @Test(
    "a Tier 1 session gives #996 its capture: opt-in at the request, a late arrival, the paste time kept"
  )
  func editOnlyCapturesForTheWatch() async throws {
    ax.manualHosts = [pid]
    ax.reads = [.text("Hi ")]
    let session = editOnly()
    #expect(ax.enableCalls.isEmpty, "nothing before #996 asks")
    let probe = await startEditRequest(session, pastedAtMs: 9)
    #expect(ax.enableCalls == [pid], "opted in once, at #996's first read")
    ax.reads = [.text("Hi Sarah ")]
    scheduler.advance(ms: 25)
    guard case .captured(let target) = await probe.result() else {
      Issue.record("expected captured")
      return
    }
    #expect(target.renderedText == "Sarah ")
    #expect(target.pastedAtMs == 9)
    #expect(target.isManualAccessibilityHost)
    #expect(ax.enableCalls == [pid])
  }

  @Test("a Tier 1 capture asks a failed opt-in again on its own retries, then captures")
  func editOnlyRetriesAFailedOptIn() async throws {
    ax.manualHosts = [pid]
    ax.enableSucceeds = false
    ax.focusOnlyAfterOptIn = [pid]  // hides its field until an opt-in SUCCEEDS
    ax.reads = [.text("Hi Sarah ")]
    let probe = await startEditRequest(editOnly())
    #expect(ax.enableCalls == [pid])
    #expect(probe.outcome == nil, "the field is still hidden after the failed opt-in")
    ax.enableSucceeds = true
    scheduler.advance(ms: 25)
    guard case .captured = await probe.result() else {
      Issue.record("expected captured after the second opt-in")
      return
    }
    #expect(ax.enableCalls == [pid, pid])
  }

  @Test("a Tier 1 session asks about manual accessibility only behind an installed timeout")
  func editOnlyManualQueryIsBounded() async throws {
    ax.manualHosts = [pid]
    ax.timeoutFailsFor = [pid]
    let refused = await startEditRequest(editOnly()).result()
    #expect(refused == .ended(.captureUnsupported), "the reader's own bounded failure")
    #expect(ax.manualQueries.isEmpty && ax.enableCalls.isEmpty, "no unbounded query, no opt-in")

    ax.timeoutFailsFor = []
    ax.reads = [.text("Hi Sarah ")]
    let timeoutsBefore = ax.timeoutsSet.count
    guard case .captured = await startEditRequest(editOnly()).result() else {
      Issue.record("expected captured")
      return
    }
    #expect(ax.manualQueries.first == pid, "asked once the bound is in place")
    let first = ax.timeoutsSet.dropFirst(timeoutsBefore).first
    #expect(
      first?.0 == pid && first?.1 == PasteService.axMessagingTimeoutSeconds, "the bound comes first"
    )
  }

  @Test(
    "a Tier 1 session has no baseline: one occurrence is watched, two are ambiguous, none times out at 1.5 s"
  )
  func editOnlyWithoutABaseline() async throws {
    ax.reads = [.text("thanks thanks ")]
    let twice = await startEditRequest(editOnly("thanks ")).result()
    #expect(twice == .ended(.anchorAmbiguous))

    ax.reads = [.text("Hi ")]
    let missing = await startEditRequest(editOnly())
    scheduler.advance(ms: 1_475)
    #expect(missing.outcome == nil, "still inside the request's own 1.5 s")
    scheduler.advance(ms: 25)
    #expect(await missing.result() == .ended(.dictatedTextNotFound))
  }

  // MARK: Preparation

  @Test(
    "only the three key-paste tiers are observed; neither preparation nor commit opts a host in")
  func preparation() throws {
    #expect(
      PasteArrivalCapture.prepare(
        .init(tier: .axDirect, pid: pid, takeID: nil, bundleID: nil, payload: "x"),
        capturedTarget: nil, restoringCapturedTimeoutTo: 0, ax: ax, scheduler: scheduler,
        patience: nil, report: { _ in }) == nil)
    ax.manualHosts = [pid]
    let session = try prepare()
    #expect(ax.enableCalls == [], "the baseline reads the host as it is")
    session.commit()
    #expect(ax.enableCalls == [], "commit does no AX work: it runs before the restore is scheduled")
    scheduler.advance(ms: 25)
    #expect(ax.enableCalls == [pid], "opted in once, at the first read after dispatch")
    scheduler.advance(ms: 100)
    #expect(ax.enableCalls == [pid], "never per read")
  }

  // MARK: #3305 the marker witness (Antigravity agent app)

  static let antigravity = "com.google.antigravity"
  final class Lines { var list: [String] = [] }

  /// The measured Antigravity shape: AXValue keeps the pre-paste text ("Hi ") while the text
  /// markers hold `markerBaseline` before the paste.
  func witness(
    markerBaseline: String = "", patience: PasteRevealPatience = PasteRevealPatience(),
    origin: String? = nil, landingCheckExpected: Bool = true, bundle: String = Self.antigravity,
    superseding: PasteArrivalCapture? = nil, lines: Lines? = nil
  ) throws -> PasteArrivalCapture {
    ax.role = kAXTextAreaRole as String
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text(markerBaseline)]
    return try prepare(
      bundle: bundle, patience: patience, origin: origin,
      landingCheckExpected: landingCheckExpected, superseding: superseding,
      log: { lines?.list.append($0) })
  }

  /// The retention verdict, required to be settled already: a regression that leaves it pending
  /// fails here instead of parking the test on a continuation no clock will resume.
  func settledVerdict(_ session: PasteArrivalCapture) async throws -> PasteArrivalLanding? {
    try #require(session.retentionSettled, "the retention verdict is still pending")
    return await session.retentionVerdict()
  }

  func witnessRow(_ lines: Lines) throws -> String {
    let rows = lines.list.filter { $0.hasPrefix("PASTE_MARKER_WITNESS ") }
    #expect(rows.count == 1)
    return try #require(rows.first)
  }

  @Test(
    "An early marker hit lets a landed Antigravity paste skip Copied; the landing stays absent",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3305"))
  func witnessEarlyHitSuppliesVerdict() async throws {
    let lines = Lines()
    let patience = PasteRevealPatience()
    let session = try witness(patience: patience, lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    let readsAfterHit = ax.markerStringCalls
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(ax.markerStringCalls == readsAfterHit, "an early hit needs no further read, verdict included")
    #expect(try await settledVerdict(session) == .found(.sameField))
    #expect(reports.list.map(\.landing) == [.absent])
    #expect(patience.patienceMs(bundleID: Self.antigravity) == PasteRevealPatience.defaultMs,
      "the witness teaches patience nothing")
    let row = try witnessRow(lines)
    #expect(row.contains("primary=absent"))
    #expect(row.contains("marker=supplied_verdict stop=found"))
    #expect(row.contains("marker_found_ms=25"))
    #expect(row.contains("cost_us="))
    #expect(!row.contains("Sarah"))
  }

  @Test("A verdict-time marker hit rescues a draft the early samples did not see")
  func witnessVerdictOnlyHit() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    session.commit()
    scheduler.advance(ms: 400)
    ax.markerReads = [.text("Sarah ")]
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .found(.sameField))
    let row = try witnessRow(lines)
    #expect(row.contains("marker=supplied_verdict"))
    #expect(row.contains("verdict_sample=found"))
  }

  @Test("A transient Accessibility error in an early sample leaves the verdict sample eligible")
  func witnessTransientErrorStaysEligible() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    ax.markerReads = [.failed(.cannotComplete)]
    session.commit()
    scheduler.advance(ms: 400)
    ax.markerReads = [.text("Sarah ")]
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .found(.sameField))
    #expect(try witnessRow(lines).contains("verdict_sample=found"))
  }

  @Test("An unreadable verdict sample is reported as unreadable, never as no match")
  func witnessUnreadableVerdictSample() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    session.commit()
    scheduler.advance(ms: 400)
    ax.markerReads = [.unstable]
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .absent)
    let row = try witnessRow(lines)
    #expect(row.contains("verdict_sample=unreadable"))
  }

  @Test("No new marker occurrence keeps today's recovery")
  func witnessNoRiseRetains() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    session.commit()
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .absent)
    let row = try witnessRow(lines)
    #expect(row.contains("marker=no_positive"))
    #expect(row.contains("verdict_sample=no_new_match"))
  }

  @Test("A positive survives the draft being sent or cleared before the verdict")
  func witnessPositiveIsSticky() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    ax.markerReads = [.text("")]
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .found(.sameField))
    #expect(try witnessRow(lines).contains("marker=supplied_verdict"))
  }

  @Test("At the 2,500 ms cap the verdict sample is skipped; only early evidence counts",
    arguments: [false, true])
  func witnessVerdictSkippedAtCap(earlyHit: Bool) async throws {
    let patience = PasteRevealPatience()
    let token = try #require(patience.recordDispatch(bundleID: Self.antigravity))
    patience.recordSighting(token, revealMs: 2_000)
    #expect(patience.patienceMs(bundleID: Self.antigravity) == PasteRevealPatience.capMs)
    let lines = Lines()
    let session = try witness(patience: patience, lines: lines)
    if earlyHit { ax.markerReads = [.text("Sarah ")] }
    session.commit()
    scheduler.advance(ms: 400)
    ax.markerReads = [.text("Sarah ")]
    let reads = ax.markerStringCalls
    let focusReads = ax.keyboardFocusReads
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == (earlyHit ? .found(.sameField) : .absent))
    #expect(ax.markerStringCalls == reads, "no read at the cap")
    #expect(ax.keyboardFocusReads == focusReads, "the destination check makes no AX read")
    let row = try witnessRow(lines)
    if !earlyHit { #expect(row.contains("verdict_sample=skipped")) }
  }

  @Test(
    "Observed loss before the verdict discards a positive; after a witness verdict it changes nothing",
    arguments: [false, true])
  func witnessLossOrdering(lossAfterVerdict: Bool) async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: lossAfterVerdict ? PasteRevealPatience.defaultMs : 400)
    registration?.fire(.focusedElementChanged, element: PastedRegionFakeAX.field(pid + 1))
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == (lossAfterVerdict ? .found(.sameField) : nil))
    let row = try witnessRow(lines)
    #expect(row.contains(lossAfterVerdict ? "marker=supplied_verdict" : "marker=discarded"))
  }

  /// Runs one take whose front app changes at 400 ms while the destination keeps keyboard focus,
  /// and returns the keyboard-focus reads made in the verdict's own millisecond.
  func focusReadsAtVerdictAfterFrontSwitch(bundle: String, lines: Lines) async throws -> Int {
    ax.frontmost = pid
    ax.keyboardFocus = .unreadable
    let session = try witness(bundle: bundle, lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 400)
    ax.frontmost = 7
    ax.keyboardFocus = .focused(element: PastedRegionFakeAX.field(pid), ownerPID: pid)
    scheduler.advance(ms: PasteRevealPatience.defaultMs - 400 - 1)
    let before = ax.keyboardFocusReads
    scheduler.advance(ms: 1)
    let atVerdict = ax.keyboardFocusReads - before
    #expect(session.retentionSettled, "settled at the verdict tick")
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .absent, "the primary verdict stands")
    return atVerdict
  }

  @Test(
    "A front-app switch while Antigravity keeps keyboard focus discards a positive at the verdict")
  func witnessFrontAppSwitchDiscards() async throws {
    let control = try await focusReadsAtVerdictAfterFrontSwitch(
      bundle: "com.apple.TextEdit", lines: Lines())
    let lines = Lines()
    let withWitness = try await focusReadsAtVerdictAfterFrontSwitch(
      bundle: Self.antigravity, lines: lines)
    #expect(withWitness == control, "the destination check adds no keyboard-focus read")
    #expect(try witnessRow(lines).contains("marker=discarded stop=destination_changed"))
  }

  @Test("A focus owner behind an unchanged front app keeps its rescue, with no extra focus read")
  func witnessUnchangedFocusOwnerRescues() async throws {
    func run(bundle: String, lines: Lines) async throws -> (PasteArrivalLanding?, Int) {
      ax.frontmost = 7
      ax.keyboardFocus = .focused(element: PastedRegionFakeAX.field(pid), ownerPID: pid)
      let session = try witness(bundle: bundle, lines: lines)
      ax.markerReads = [.text("Sarah ")]
      session.commit()
      scheduler.advance(ms: PasteRevealPatience.defaultMs - 1)
      let before = ax.keyboardFocusReads
      scheduler.advance(ms: 1)
      let atVerdict = ax.keyboardFocusReads - before
      #expect(session.retentionSettled, "settled at the verdict tick")
      scheduler.advance(ms: PasteRevealPatience.capMs)
      return (try await settledVerdict(session), atVerdict)
    }
    let (controlVerdict, controlReads) = try await run(bundle: "com.apple.TextEdit", lines: Lines())
    #expect(controlVerdict == .absent)
    let lines = Lines()
    let (verdict, reads) = try await run(bundle: Self.antigravity, lines: lines)
    #expect(verdict == .found(.sameField))
    #expect(reads == controlReads, "the destination check adds no keyboard-focus read")
    #expect(try witnessRow(lines).contains("marker=supplied_verdict"))
  }

  @Test("A switch the deadline observes freezes a positive as discarded")
  func witnessDeadlineSwitchDiscards() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 250)
    ax.frontmost = 7
    ax.keyboardFocus = .focused(element: PastedRegionFakeAX.field(pid), ownerPID: pid)
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(session.landing == .inconclusive(.appSwitched))
    #expect(try witnessRow(lines).contains("marker=discarded stop=destination_changed"))
  }

  @Test("Element destruction before the verdict discards a positive")
  func witnessElementDestroyedDiscards() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 400)
    registration?.fire(.elementDestroyed)
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == nil)
    #expect(try witnessRow(lines).contains("marker=discarded"))
  }

  @Test(
    "A recovery or recorded-window paste to the same app discards a positive and reads nothing",
    arguments: [("escape_recovery_undo", true), (nil, false)] as [(String?, Bool)])
  func witnessOverlapAfterHitDiscards(origin: String?, landingCheckExpected: Bool) async throws {
    let patience = PasteRevealPatience()
    let lines = Lines()
    let session = try witness(patience: patience, lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    let reads = ax.markerStringCalls
    let other = try witness(
      markerBaseline: "Sarah ", patience: patience, origin: origin,
      landingCheckExpected: landingCheckExpected)
    #expect(ax.markerStringCalls == reads, "the other paste reads no markers")
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .absent)
    #expect(try witnessRow(lines).contains("marker=discarded stop=overlap"))
    other.cancel()
  }

  /// The second capture of one Antigravity paste. `supersedesArmed`: the executor's refresh after a
  /// suspended clipboard snapshot read, passing the still-armed original. `independentAfterCommit`:
  /// a different paste prepared after the first was dispatched, passing nothing.
  enum SecondCapture: String, CaseIterable, CustomTestStringConvertible {
    case supersedesArmed, independentAfterCommit
    var testDescription: String { rawValue }
  }

  @Test(
    "A refreshed capture replaces its armed original and keeps the witness; a paste after a commit still overlaps",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5311"),
    arguments: SecondCapture.allCases)
  func witnessSupersededCaptureLeavesOverlap(second: SecondCapture) async throws {
    let patience = PasteRevealPatience()
    let firstLines = Lines()
    let secondLines = Lines()
    switch second {
    case .supersedesArmed:
      let original = try witness(patience: patience, lines: firstLines)
      let refreshed = try witness(patience: patience, superseding: original, lines: secondLines)
      #expect(original.phase == .finished, "the armed original leaves before the refreshed witness joins")
      refreshed.commit()
      ax.markerReads = [.text("Sarah ")]
      scheduler.advance(ms: PasteRevealPatience.capMs)
      #expect(try await settledVerdict(refreshed) == .found(.sameField))
      #expect(try witnessRow(secondLines).contains("marker=supplied_verdict"))
      #expect(
        !firstLines.list.contains { $0.hasPrefix("PASTE_MARKER_WITNESS ") },
        "the replaced original reports nothing")
      #expect(reports.list.map(\.landing) == [.absent], "one report: the refreshed capture's")
    case .independentAfterCommit:
      let committed = try witness(patience: patience, lines: firstLines)
      committed.commit()
      let later = try witness(patience: patience, lines: secondLines)
      later.commit()
      scheduler.advance(ms: PasteRevealPatience.capMs)
      #expect(try witnessRow(firstLines).contains("stop=overlap"))
      #expect(try witnessRow(secondLines).contains("stop=overlap"))
    }
  }

  @Test("An unlisted app with the same shape never reads markers")
  func witnessUnlistedAppReadsNothing() async throws {
    let session = try witness(bundle: "com.apple.TextEdit")
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(ax.markerStringCalls == 0)
    #expect(try await settledVerdict(session) == .absent)
  }

  @Test("A non-text-area field in an allowlisted app never reads markers")
  func witnessNonTextAreaRoleIsInert() async throws {
    ax.role = kAXTextFieldRole as String
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("")]
    let lines = Lines()
    let session = try prepare(
      bundle: Self.antigravity, patience: PasteRevealPatience(), landingCheckExpected: true,
      log: { lines.list.append($0) })
    #expect(ax.markerRangeCalls == 0)
    #expect(ax.markerStringCalls == 0)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(ax.markerRangeCalls == 0)
    #expect(ax.markerStringCalls == 0)
    #expect(try await settledVerdict(session) == .absent)
    #expect(try witnessRow(lines).contains("marker=unavailable stop=no_baseline"))
  }

  @Test("A transient field loss without an AX notification discards an earlier positive")
  func witnessSilentFieldLossDiscards() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    // Primary loses focus briefly without an AX notification, then returns before the deadline.
    ax.focused[pid] = .noFocus
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    ax.focused[pid] = .element(field)
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .absent)
    #expect(try witnessRow(lines).contains("marker=discarded stop=comparison_lost"))
  }

  @Test("An identical occurrence already in the box is not a new one")
  func witnessPreexistingOccurrenceIsNotAHit() async throws {
    let session = try witness(markerBaseline: "Sarah ")
    session.commit()
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .absent)
  }

  @Test("A baseline that cannot fit the 25 ms allowance leaves the witness inert")
  func witnessBudgetExhaustedIsInert() async throws {
    let lines = Lines()
    // Slow enough to spend the witness's 25 ms, far inside the primary's own preparation budget.
    scheduler.tickPerNowRead = 9
    let session = try witness(lines: lines)
    scheduler.tickPerNowRead = 0
    #expect(session.registrationComplete)
    let reads = ax.markerStringCalls
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(reports.list.map(\.landing) == [.absent], "the primary's preparation succeeded")
    #expect(ax.markerStringCalls == reads)
    #expect(try witnessRow(lines).contains("marker=unavailable stop=budget"))
  }

  @Test("Early samples keep a full poll interval in reserve before the cleanup and the deadline")
  func witnessEarlySamplesYieldToCutoff() throws {
    let session = try witness()
    session.commit()
    let cutoff = min(
      TimingConstants.clipboardRestoreDelayMs,
      PasteLandingPolicy.landingDeadlineMs(bundleID: Self.antigravity))
    let poll = PastedRegionTiming.arrivalPollMs
    // The last poll that may still sample: more than one poll interval before the cutoff.
    let lastSampling = ((cutoff - poll - 1) / poll) * poll
    scheduler.advance(ms: lastSampling)
    let reads = ax.markerStringCalls
    #expect(reads == 1 + lastSampling / poll, "baseline plus one sample per earlier poll")
    scheduler.advance(ms: cutoff - lastSampling - 1)
    #expect(ax.markerStringCalls == reads, "no sample within the reserve")
    session.cancel()
  }

  @Test("A recovery-origin paste joins overlap tracking but reads no markers")
  func witnessRecoveryOriginJoinsOverlapOnly() throws {
    let patience = PasteRevealPatience()
    let recovery = try witness(patience: patience, origin: "escape_recovery_undo")
    #expect(ax.markerStringCalls == 0)
    let lines = Lines()
    let dictation = try witness(patience: patience, lines: lines)
    #expect(ax.markerStringCalls == 0, "the overlap is decided before any baseline")
    dictation.commit()
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try witnessRow(lines).contains("marker=unavailable stop=overlap"))
    recovery.cancel()
  }

  @Test("An immediate primary success pays only the baseline")
  func witnessImmediatePrimarySuccess() async throws {
    let lines = Lines()
    let session = try witness(lines: lines)
    #expect(ax.markerStringCalls == 1)
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    #expect(session.landing == .found(.sameField))
    #expect(ax.markerStringCalls == 1)
    #expect(try witnessRow(lines).contains("marker=not_needed"))
  }

  @Test("Patience equal to the deadline takes exactly one verdict sample in either timer order",
    arguments: [false, true])
  func witnessPatienceEqualsDeadline(patienceTimerFirst: Bool) async throws {
    let patience = PasteRevealPatience()
    for _ in 0..<60 {
      let token = try #require(patience.recordDispatch(bundleID: Self.antigravity))
      patience.recordSighting(token, revealMs: 0)
    }
    #expect(patience.patienceMs(bundleID: Self.antigravity) == PasteRevealPatience.floorMs)
    let lines = Lines()
    let session = try witness(patience: patience, lines: lines)
    session.commit()
    // The early samples run at the 25 ms polls; the verdict sample is the one read at 300 ms.
    scheduler.advance(ms: 299)
    ax.markerReads = [.text("Sarah ")]
    let reads = ax.markerStringCalls
    scheduler.jump(ms: 1)
    var due = scheduler.works.filter { !$0.cancelled && $0.dueAt == 300 }
    if patienceTimerFirst { due.reverse() }
    for work in due where !work.cancelled {
      work.cancel()
      work.action()
    }
    #expect(ax.markerStringCalls == reads + 1, "exactly one verdict sample")
    #expect(session.retentionSettled, "settled at 300 ms, without waiting for a later timer")
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(session) == .found(.sameField))
    #expect(try witnessRow(lines).contains("verdict_sample=found"))
  }

  @Test("An unstable fresh read at the verdict follows the primary rules and takes no sample")
  func witnessUnstableVerdictReadTakesNoSample() async throws {
    let session = try witness()
    session.commit()
    scheduler.advance(ms: 400)
    ax.reads = [.unstable]
    ax.markerReads = [.text("Sarah ")]
    let reads = ax.markerStringCalls
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(ax.markerStringCalls == reads)
    #expect(try await settledVerdict(session) == nil)
  }

  // MARK: #3863 a web area whose AXValue is empty (Apple Mail's compose body)

  /// Mail's body as measured on macOS 27.2: `AXValue` is a successful empty string before and
  /// after a paste, while the text markers return the real body.
  func mailShapedBody(markerReads: [PastedRegionValueRead]) {
    ax.reads = [.text("")]
    ax.role = "AXWebArea"
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = markerReads
    ax.selectedRange = .unavailable
  }

  @Test(
    "a web area that answers an empty AXValue is read through its text markers: the paste is found",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3863", "false miss in Mail"))
  func webAreaWithEmptyValueReadsMarkers() throws {
    mailShapedBody(markerReads: [.text("")])
    let session = try prepare("Sarah ", tier: .menuPaste, bundle: "com.apple.mail")
    // Mail ends a pasted line with a no-break space; the count folds it like a space.
    ax.markerReads = [.text("Sarah\u{00A0}")]
    session.commit()
    registration?.fire(.valueChanged)
    #expect(session.landing == .found(.sameField))
    #expect(
      ax.markerRangesPassed.allSatisfy { CFEqual($0, PastedRegionFakeAX.markerRange) },
      "the opaque marker range is handed back unchanged")
  }

  @Test("the same web area with the paste missing is still absent (the miss stays a miss)")
  func webAreaMissStaysAbsent() throws {
    mailShapedBody(markerReads: [.text("Dear Maya,")])
    let session = try prepare("Sarah ", tier: .menuPaste, bundle: "com.apple.mail")
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    session.cancel()
  }

  @Test("an empty AXValue on anything that is not a web area keeps today's value reader")
  func emptyValueOnOtherRolesIsUnchanged() throws {
    ax.reads = [.text("")]
    ax.role = kAXTextAreaRole as String
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("Sarah ")]
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent)
    #expect(ax.markerRangeCalls == 0, "markers are never read off a web area")
    session.cancel()
  }

  @Test("a non-empty AXValue never asks the role or the markers")
  func nonEmptyValueSkipsTheNewReads() throws {
    let session = try prepare()
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    registration?.fire(.valueChanged)
    #expect(session.landing == .found(.sameField))
    #expect(ax.roleReads == 0)
    #expect(ax.markerRangeCalls == 0)
  }

  @Test("a web area without marker support keeps the value reader and today's verdict")
  func webAreaWithoutMarkersKeepsValue() throws {
    ax.reads = [.text("")]
    ax.role = "AXWebArea"
    ax.markerRanges = []  // absent: no support
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .absent, "exactly today's answer")
    session.cancel()
  }

  @Test(
    "a failed marker read is not quietly replaced by the empty value: the baseline is unreadable")
  func failedMarkerReadPropagates() throws {
    ax.reads = [.text("")]
    ax.role = "AXWebArea"
    ax.markerRanges = [.failed(.cannotComplete)]
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .cannotRead(.baselineUnreadable))
    session.cancel()
  }

  @Test("a web area whose marker text is over the cap is unreadable, never absent")
  func overCapMarkerTextIsUnreadable() throws {
    mailShapedBody(
      markerReads: [.text(String(repeating: "a", count: PastedRegionTiming.maxValueUTF16 + 1))])
    let session = try prepare()
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .cannotRead(.baselineUnreadable))
    session.cancel()
  }

  @Test("marker support that disappears after the baseline is a changed reader, never a verdict")
  func markerSupportFlipIsInconclusive() throws {
    mailShapedBody(markerReads: [.text("")])
    let session = try prepare()
    // Every later read finds no marker support: those reads fall back to the value reader.
    ax.markerRanges = [.absent]
    session.commit()
    scheduler.advance(ms: 300)
    #expect(session.landing == .inconclusive(.readerChanged))
    session.cancel()
  }

  @Test("a transient marker loss is not latched: a later matching read still finds the paste")
  func markerSupportRecovers() throws {
    mailShapedBody(markerReads: [.text("")])
    let session = try prepare()
    // Two absent answers: since #4426 one arrival read asks the preferred marker reader first and,
    // when it is unavailable, the ordinary selector asks again within the same read.
    ax.markerRanges = [.absent, .absent, .range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("Sarah ")]
    session.commit()
    scheduler.advance(ms: 25)
    #expect(session.landing == nil, "the value-reader attempt proves nothing")
    scheduler.advance(ms: 25)
    #expect(session.landing == .found(.sameField))
  }

  @Test("a refusal before the role read stops the baseline: it is unreadable, not an answer")
  func admissionRefusalBeforeRoleIsUnreadable() throws {
    ax.reads = [.text("")]
    ax.role = "AXWebArea"
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("")]
    var admitted = 0
    let read = PastedRegionObserver.selectTextReader(
      of: field, ax: ax,
      admit: { _ in
        admitted += 1
        return admitted < 2  // the value read is admitted; the role read is refused
      })
    #expect(read == nil)
    #expect(ax.roleReads == 0)
  }

  @Test("a refusal between the marker range and its string stops the read")
  func admissionRefusalBeforeMarkerStringIsNil() throws {
    mailShapedBody(markerReads: [.text("Sarah ")])
    var admitted = 0
    let read = PastedRegionObserver.selectTextReader(
      of: field, ax: ax,
      admit: { _ in
        admitted += 1
        return admitted < 4  // value, role, marker range admitted; marker string refused
      })
    #expect(read == nil)
    #expect(ax.markerRangeCalls == 1)
    #expect(ax.markerStringCalls == 0)
  }

  @Test("#996 captures the pasted region in a web area through the text-marker reader")
  func editWatchCapturesThroughMarkers() async throws {
    mailShapedBody(markerReads: [.text("")])
    let session = try prepare("Sarah ")
    ax.markerReads = [.text("Hi Sarah ")]
    session.commit()
    guard case .captured(let target) = await startEditRequest(session).result() else {
      Issue.record("expected a capture")
      return
    }
    #expect(target.reader == .textMarkers)
    session.cancel()
  }

  @Test(
    "accepted limit: after a reader flip #996 may watch one occurrence that was already there")
  func editWatchAfterReaderFlipWatchesASingleOccurrence() async throws {
    // Baseline without marker support: the value reader, empty.
    ax.reads = [.text("")]
    ax.role = "AXWebArea"
    ax.markerRanges = []
    let session = try prepare("Sarah ")
    // Markers appear later and show one occurrence; nothing proves it is this paste's.
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("Sarah was here ")]
    session.commit()
    guard case .captured(let target) = await startEditRequest(session).result() else {
      Issue.record("expected the incomparable-baseline single-occurrence capture")
      return
    }
    #expect(target.reader == .textMarkers)
    session.cancel()
  }

  @Test("a marker range that changes during the read is unstable, never a prefix taken as the text")
  func markerRangeChangeIsUnstable() throws {
    mailShapedBody(markerReads: [.text("Hi ")])
    // The range read after the string differs from the one the string was read through.
    ax.markerRanges = [
      .range(PastedRegionFakeAX.markerRange), .range("a-later-range" as CFString),
    ]
    let read = PastedRegionObserver.readText(
      of: field, using: .textMarkers, ax: ax, admit: { _ in true })
    #expect(read == .unstable)
    #expect(ax.markerRangeCalls == 2, "read before and after the text")
  }

  // MARK: #5791 Antigravity .textMarkers edit-watch fallback

  @Test(
    "#5791: readable Antigravity AXValue stays on .value even when marker witness saw a positive",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5791"))
  func antigravityReadableValueStaysOnValueEvenWithWitnessPositive() async throws {
    ax.role = kAXTextAreaRole as String
    ax.reads = [.text("Hi ")]
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("Hi ")]
    let session = try prepare(
      bundle: Self.antigravity, patience: PasteRevealPatience(), landingCheckExpected: true)
    ax.markerReads = [.text("Hi Sarah ")]
    ax.reads = [.text("Hi Sarah ")]
    session.commit()
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    guard case .captured(let target) = await startEditRequest(session).result() else {
      Issue.record("expected captured")
      return
    }
    #expect(target.reader == .value)
    #expect(try await settledVerdict(session) == .found(.sameField))
  }

  @Test(
    "#5791: collapsed Antigravity AXValue falls back to .textMarkers in edit-watch, disambiguates duplicates via marker selection, and leaves PASTE_LANDING unchanged",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5791"))
  func antigravityCollapsedTextMarkersCaptureAndDuplicates() async throws {
    // Case A: collapsed "\n" pre- and post-paste with duplicate phrase; AXSelectedTextRange is 0..0 while marker selection is at 7..0.
    ax.role = kAXTextAreaRole as String
    ax.reads = [.text("\n")]
    ax.selectedRange = .range(location: 0, length: 0)
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("thanks ")]
    ax.markerSelectedRange = .range(location: 7, length: 0)
    let duplicateSession = try prepare(
      "thanks ", bundle: Self.antigravity, patience: PasteRevealPatience(),
      landingCheckExpected: true)
    let baselineMarkerStringCalls = ax.markerStringCalls
    #expect(baselineMarkerStringCalls == 1, "marker baseline reuses witness initial read")
    ax.markerReads = [.text("thanks thanks ")]
    duplicateSession.commit()
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    guard case .captured(let duplicateTarget) = await startEditRequest(duplicateSession).result()
    else {
      Issue.record("expected disambiguated .textMarkers capture")
      return
    }
    #expect(duplicateTarget.reader == .textMarkers)
    #expect(duplicateTarget.anchors == PastedRegionAnchors(before: "thanks ", after: ""))
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(reports.list.map(\.landing) == [.absent])
    #expect(try await settledVerdict(duplicateSession) == .found(.sameField))

    // Case B: empty "" before paste collapses to "\n" after paste without patience witness.
    ax.reads = [.text("")]
    ax.markerReads = [.text("")]
    ax.markerSelectedRange = .unavailable
    let emptySession = try prepare(bundle: Self.antigravity)
    ax.reads = [.text("\n")]
    ax.markerReads = [.text("Sarah ")]
    emptySession.commit()
    guard case .captured(let emptyTarget) = await startEditRequest(emptySession).result() else {
      Issue.record("expected .textMarkers capture after empty -> newline collapse")
      return
    }
    #expect(emptyTarget.reader == .textMarkers)
    #expect(emptyTarget.renderedText == "Sarah ")
    emptySession.cancel()
  }

  @Test(
    "#5791: non-markerWitnessApps never invoke .textMarkers reads on collapsed AXTextArea",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5791"),
    arguments: [
      "com.google.Chrome", "com.tinyspeck.slackmacgap", "com.microsoft.VSCode", "notion.id",
    ])
  func unlistedAppsStayOffTextMarkersOnNewlineTextArea(bundle: String) async throws {
    ax.role = kAXTextAreaRole as String
    ax.reads = [.text("\n")]
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("Sarah ")]
    let session = try prepare(bundle: bundle, patience: PasteRevealPatience(), landingCheckExpected: true)
    session.commit()
    let probe = await startEditRequest(session)
    scheduler.advance(ms: PastedRegionTiming.arrivalShadowMs)
    #expect(await probe.result() == .ended(.dictatedTextNotFound))
    #expect(ax.markerRangeCalls == 0)
    #expect(ax.markerStringCalls == 0)
  }

  @Test(
    "#5791: #5311 superseding prepare preserves marker witness isolation and captures via .textMarkers",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5791"))
  func supersedingPreparePreservesMarkerWitnessAndEditWatch() async throws {
    let patience = PasteRevealPatience()
    let firstLines = Lines()
    let secondLines = Lines()
    ax.role = kAXTextAreaRole as String
    ax.reads = [.text("\n")]
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("")]
    let original = try prepare(
      bundle: Self.antigravity, patience: patience, landingCheckExpected: true,
      log: { firstLines.list.append($0) })
    let refreshed = try prepare(
      bundle: Self.antigravity, patience: patience, landingCheckExpected: true,
      superseding: original, log: { secondLines.list.append($0) })
    #expect(original.phase == .finished)
    ax.markerReads = [.text("Sarah ")]
    refreshed.commit()
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    guard case .captured(let target) = await startEditRequest(refreshed).result() else {
      Issue.record("expected .textMarkers capture on refreshed session")
      return
    }
    #expect(target.reader == .textMarkers)
    scheduler.advance(ms: PasteRevealPatience.capMs)
    #expect(try await settledVerdict(refreshed) == .found(.sameField))
    #expect(try witnessRow(secondLines).contains("marker=supplied_verdict"))
  }

  @Test(
    "#5791: transient .cannotComplete or exhausted budget in .textMarkers editAttempt retries inside arrivalShadowMs",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5791"))
  func transientCannotCompleteAndBudgetExhaustionRetryInTextMarkersFallback() async throws {
    ax.role = kAXTextAreaRole as String
    ax.reads = [.text("\n")]
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("")]
    let session = try prepare(bundle: Self.antigravity)
    session.commit()

    // 1. Spend remaining budget between readFocusedField's check and budget.admit(field.element).
    ax.onValueRead = { [scheduler] _ in
      scheduler.jump(ms: PasteLandingPrepareBudget.defaultMs - 3)
      scheduler.tickPerNowRead = 1
    }
    let probe = await startEditRequest(session)
    scheduler.tickPerNowRead = 0
    #expect(probe.outcome == nil)

    // 2. Transient roleRead(.cannotComplete) on next poll retries instead of failing.
    ax.onValueRead = nil
    ax.roleError = .cannotComplete
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    #expect(probe.outcome == nil)

    // 3. Transient .textMarkers .failed(.cannotComplete) on next poll retries instead of failing.
    ax.roleError = nil
    ax.markerRanges = [.failed(.cannotComplete)]
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    #expect(probe.outcome == nil)

    // 4. Recovery succeeds on the following poll within arrivalShadowMs.
    ax.markerRanges = [.range(PastedRegionFakeAX.markerRange)]
    ax.markerReads = [.text("Sarah ")]
    scheduler.advance(ms: PastedRegionTiming.arrivalPollMs)
    guard case .captured(let target) = await probe.result() else {
      Issue.record("expected .textMarkers capture after transient failures recovered")
      return
    }
    #expect(target.reader == .textMarkers)
    session.cancel()
  }
}
