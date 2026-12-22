import EnviousWisprCore
import EnviousWisprPipeline
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #2292 chunk C2. The arbitration and identity rules that decide WHAT occupies
/// the overlay slot.
///
/// **Product Outcome, and the sentence finishes easily for every case here:**
/// when one of these fails the user sees the wrong pill, sees a pill vanish
/// mid-recording, or sees a notice from a dictation that already ended.
///
/// Every test in this suite runs with no AppKit, no window server, no run loop
/// and no clock. That is not a convenience — it is the property the reducer was
/// extracted to have. The rules it encodes are today spread across a shared
/// `currentIntent` slot, an importStatusOwnsCurrentSlot computed property, a
/// Bluetooth `isPresented` flag and a passive-chip generation counter, and
/// nothing holds those four to the same answer because no test can reach them
/// together.
@Suite(.tags(.productOutcome))
struct OverlayReducerTests {

  @Test("a summary limit takes only an idle, empty slot and stays until replaced")
  func meetingSummaryLimitCard() throws {
    var reducer = OverlayReducer()
    _ = reducer.reduce(.pipeline(.processing(phase: .transcribing)))
    #expect(reducer.reduce(.meetingSummaryLimit(.egOne)) == .noChange)
    _ = reducer.reduce(.pipeline(.hidden))

    _ = reducer.reduce(.importStatus(message: "Importing"))
    #expect(reducer.reduce(.meetingSummaryLimit(.egOne)) == .noChange)
    _ = reducer.reduce(.pipeline(.hidden))

    let plan = reducer.reduce(.meetingSummaryLimit(.egOne))
    let shown = try #require(plan.presentation)
    #expect(shown.requestedWidth == .fixed(320))
    #expect(shown.expiry == .untilReplaced)
    #expect(shown.reservesFixedHeight == nil)
    #expect(shown.content == .meetingSummaryLimit(.egOne))
    #expect(shown.content.reChecksOwnerBeforeRender)
    #expect(plan.announcement == .medium("Try another engine? EG-1 couldn't summarize this meeting. Its choices are also in the EnviousWispr menu bar menu."))
    #expect(reducer.reduce(.expiryFired(shown.id)) == .noChange)
    #expect(reducer.reduce(.meetingSummaryLimit(.claude)) == .noChange)
    #expect(reducer.state.current?.id == shown.id)

    let replacement = reducer.reduce(.bluetoothAwareness(deviceName: nil))
    #expect(replacement.presentation?.content == .bluetoothAwareness(deviceName: nil))
  }

  /// Deterministic ids, so identity can be asserted rather than inferred.
  private static func sequencedReducer() -> (OverlayReducer, () -> PresentationID) {
    var n = 0
    let make = {
      n += 1
      return PresentationID(
        rawValue: UUID(uuidString: "00000000-0000-0000-0000-\(String(format: "%012d", n))")!)
    }
    return (OverlayReducer(makeID: make), make)
  }

  private static func makeReducer() -> OverlayReducer { sequencedReducer().0 }

  // MARK: - The arbitration rule

  @Test("a feature cannot take the slot while the pipeline is recording")
  func featureIsRefusedDuringRecording() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.4)

    let plan = r.reduce(.importStatus(message: "Imported 12 words"))

    #expect(plan.didChange == false)
    #expect(plan.presentation == nil)
    // The recording pill is still the occupant — the feature did not displace it.
    if case .recording = r.state.current?.content {
    } else {
      Issue.record("recording pill lost the slot to a feature request")
    }
  }

  /// The PAIRED accepted case. Without it, a reducer that refuses every feature
  /// request unconditionally would pass the test above and look correct.
  @Test("a feature takes the slot while the pipeline is idle")
  func featureIsAcceptedWhenIdle() {
    var r = Self.makeReducer()
    let plan = r.reduce(.importStatus(message: "Imported 12 words"))

    #expect(plan.didChange)
    guard case .notice(let notice)? = plan.presentation?.content else {
      Issue.record("expected an import-status notice to occupy the slot")
      return
    }
    #expect(notice.text == "Imported 12 words")
  }

  /// **Two features, not four** (#2292 C5c). This swept `OverlayRequest`'s four
  /// cases, two of which were never reachable as feature requests: the language
  /// chip travels as `.pipeline(.passiveChip)` and the accessibility toast
  /// through `reduceAccessibilityNotice`. Sweeping them here asserted the rule
  /// about two routes nothing used, and the duplicate spellings are what made a
  /// bare `.bluetoothAwareness` resolve to the wrong overload and recurse until
  /// the stack ended. Both features that DO arbitrate are still swept.
  @Test(
    "every feature request obeys the same arbitration rule",
    arguments: [
      OverlayEvent.importStatus(message: "x"),
      .bluetoothAwareness(deviceName: nil),
    ])
  func everyFeatureObeysTheRule(request: OverlayEvent) {
    // The defect this guards is not one feature getting it wrong; it is the
    // features DISAGREEING, which is what separate ownership flags produce.
    var busy = Self.makeReducer()
    _ = busy.startRecordingForTests(audioLevel: 0.1)
    #expect(busy.reduce(request).didChange == false)

    var idle = Self.makeReducer()
    #expect(idle.reduce(request).didChange)
  }

  // MARK: - Identity

  @Test("audio-level updates keep the recording pill's identity")
  func meteringDoesNotChurnIdentity() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.1)
    let first = r.state.current?.id

    for level in [Float(0.2), 0.3, 0.9, 0.0] {
      _ = r.startRecordingForTests(audioLevel: level)
    }

    #expect(r.state.current?.id == first)
    // A new id per metering tick would re-arm expiry and re-measure the frame on
    // every audio callback, which is many times a second.
    guard case .recording(let level, _, _, _)? = r.state.current?.content else {
      Issue.record("expected a recording pill")
      return
    }
    #expect(level == 0.0)
  }

  /// **The case the dedup guard is exempt FOR, and nothing tested it.**
  /// `reduce` drops a repeated intent, and `isRecordingIntent` exempts
  /// recordings so metering keeps flowing. `meteringDoesNotChurnIdentity`
  /// above pushes 0.2, 0.3, 0.9, 0.0 — all DIFFERENT, so each one is a new
  /// intent and the exemption is never reached.
  ///
  /// Two consecutive IDENTICAL levels is not a contrived input: silence is the
  /// one passage where consecutive audio samples are bit-identical, which is
  /// the defect #2216 already paid for once — the meter froze mid-shape
  /// exactly when the user stopped talking. Without the exemption the second
  /// tick returns `.noChange` and the pill stops updating.
  ///
  /// Found by a mutation making `isRecordingIntent` always false, which no
  /// test in this suite or in `PillRequestParityTests` noticed.
  @Test("a repeated identical audio level is not deduped away")
  func aRepeatedIdenticalLevelStillUpdates() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.4)

    let first = r.reduce(.pipeline(.recording(audioLevel: 0.5)))
    #expect(first.didChange)

    // The SAME level again. `isNewIntent` is false here, so only the recording
    // exemption keeps this from being dropped.
    let repeated = r.reduce(.pipeline(.recording(audioLevel: 0.5)))
    // A `Comment` takes a literal, so this cannot be a concatenation.
    #expect(
      repeated.didChange,
      "a repeated identical level must still reach the pill: dropping it freezes the meter for as long as the audio is unchanging, which is what silence looks like")
    guard case .recording(let level, _, _, _)? = r.state.current?.content else {
      Issue.record("expected a recording pill")
      return
    }
    #expect(level == 0.5)
  }

  @Test("a stale expiry cannot dismiss the presentation that replaced it")
  func staleExpiryIsDropped() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.warning(reason: .polishFailed)))
    let stale = try! #require(r.state.current?.id)

    // A newer presentation takes the slot before the old timer fires.
    _ = r.startRecordingForTests(audioLevel: 0.5)
    let live = try! #require(r.state.current?.id)
    #expect(stale != live)

    let plan = r.reduce(.expiryFired(stale))

    #expect(plan.didChange == false)
    #expect(r.state.current?.id == live, "a stale expiry dismissed the live recording pill")
  }

  /// Paired accepted case: the CURRENT id's expiry must still work, or the guard
  /// above is satisfied by a reducer that ignores expiry entirely.
  @Test("the current presentation's own expiry dismisses it")
  func currentExpiryDismisses() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.warning(reason: .polishFailed)))
    let live = try! #require(r.state.current?.id)

    let plan = r.reduce(.expiryFired(live))

    #expect(plan.didChange)
    #expect(plan.presentation == nil)
    #expect(r.state.current == nil)
  }

  @Test("natural expiry keeps its receipt until the slot is replaced or explicitly hidden")
  func naturalExpiryKeepsFollowUpOwnership() throws {
    var reducer = Self.makeReducer()
    _ = reducer.reduce(.pipeline(.cachingModel(engineLabel: "Parakeet")))
    let warming = try #require(reducer.state.current?.id)
    _ = reducer.reduce(.expiryFired(warming))
    #expect(reducer.state.lastNaturalExpiry == warming)

    _ = reducer.reduce(.pipeline(.engineReady))
    let ready = try #require(reducer.state.current?.id)
    #expect(reducer.state.lastNaturalExpiry == nil)
    _ = reducer.reduce(.expiryFired(ready))
    #expect(reducer.state.lastNaturalExpiry == ready)

    _ = reducer.reduce(.pipeline(.hidden))
    #expect(reducer.state.lastNaturalExpiry == nil)
  }

  @Test("a stale action is dropped")
  func staleActionIsDropped() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.accessibilityToast))
    let stale = try! #require(r.state.current?.id)
    _ = r.startRecordingForTests(audioLevel: 0.2)

    let plan = r.reduce(.action(stale, .grantAccessibility))

    #expect(plan.deliverAction == nil, "an action from a dismissed pill reached a feature")
  }

  @Test("the current presentation's action is delivered")
  func currentActionIsDelivered() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.accessibilityToast))
    let live = try! #require(r.state.current?.id)

    #expect(r.reduce(.action(live, .grantAccessibility)).deliverAction == .grantAccessibility)
  }

  // MARK: - The in-panel notice

  @Test("an in-panel notice morphs the live recording pill rather than replacing it")
  func inPanelNoticeMorphsRatherThanReplaces() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.3)
    let id = try! #require(r.state.current?.id)

    let plan = r.reduce(.inPanelNotice(.approachingCap, dismissAfter: nil))

    #expect(plan.didChange)
    #expect(plan.presentation?.id == id, "the notice replaced the pill instead of morphing it")
    guard case .recording(let level, _, let notice, _)? = plan.presentation?.content else {
      Issue.record("expected the recording pill to survive")
      return
    }
    #expect(notice?.reason == .approachingCap)
    #expect(level == 0.3, "the notice discarded the live audio level")
  }

  @Test("an in-panel notice with no recording pill is a no-op")
  func inPanelNoticeWithoutRecordingIsIgnored() {
    var r = Self.makeReducer()
    #expect(r.reduce(.inPanelNotice(.autoStopUnavailable, dismissAfter: 4)).didChange == false)
    #expect(r.state.current == nil)
  }

  // MARK: - #4841 silent-mic notice: clear by kind

  private static func notice(_ r: OverlayReducer) -> InPanelNotice? {
    guard case .recording(_, _, let notice, _)? = r.state.current?.content else { return nil }
    return notice
  }

  @Test("clearing mic silence removes the silence notice and keeps the pill, lock and identity")
  func clearMicSilenceRemovesOnlyThatNotice() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.2)
    _ = r.reduce(.lockStateChanged(true))
    let id = try! #require(r.state.current?.id)
    _ = r.reduce(.inPanelNotice(.micSilent(.strong), dismissAfter: nil))

    let plan = r.reduce(.clearInPanelNotice(.micSilent))

    #expect(plan.didChange)
    #expect(plan.expiryCommand == .unchanged, "a clear must not touch any armed timer")
    #expect(r.state.current?.id == id)
    #expect(Self.notice(r) == nil)
    guard case .recording(_, let locked, _, _)? = r.state.current?.content else {
      Issue.record("the recording pill did not survive the clear")
      return
    }
    #expect(locked)
  }

  @Test("clearing mic silence leaves another kind's notice and its timer alone")
  func clearMicSilenceIgnoresOtherKinds() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.2)
    let id = try! #require(r.state.current?.id)
    let armed = r.reduce(.inPanelNotice(.secureInputActive, dismissAfter: 5.0))
    #expect(armed.expiryCommand == .arm(id: id, seconds: 5.0, target: .inPanelNotice))

    let plan = r.reduce(.clearInPanelNotice(.micSilent))

    #expect(plan.didChange == false)
    #expect(Self.notice(r)?.reason == .secureInputActive)
    // The Secure Input dwell still ends it.
    #expect(r.reduce(.inPanelNoticeExpiryFired(id)).didChange)
    #expect(Self.notice(r) == nil)
  }

  @Test("calm and strong are one kind: a strong notice replaces calm and one clear removes it")
  func calmAndStrongShareAKind() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.2)
    _ = r.reduce(.inPanelNotice(.micSilent(.calm), dismissAfter: nil))
    _ = r.reduce(.inPanelNotice(.micSilent(.strong), dismissAfter: nil))
    #expect(Self.notice(r)?.reason == .micSilent(.strong))
    #expect(r.reduce(.clearInPanelNotice(.micSilent)).didChange)
    #expect(Self.notice(r) == nil)
  }

  @Test("a late timed expiry never clears the persistent silence notice that replaced it")
  func staleExpiryNeverClearsAPersistentReplacement() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.2)
    let id = try! #require(r.state.current?.id)
    _ = r.reduce(.inPanelNotice(.autoStopUnavailable, dismissAfter: 4.0))
    let replaced = r.reduce(.inPanelNotice(.micSilent(.calm), dismissAfter: nil))
    #expect(replaced.expiryCommand == .cancel)

    let late = r.reduce(.inPanelNoticeExpiryFired(id))

    #expect(late.didChange == false)
    #expect(Self.notice(r)?.reason == .micSilent(.calm))
  }

  @Test("a clear with no recording, or no notice, is a no-op")
  func clearWithoutRecordingOrNoticeIsIgnored() {
    var r = Self.makeReducer()
    #expect(r.reduce(.clearInPanelNotice(.micSilent)).didChange == false)
    _ = r.startRecordingForTests(audioLevel: 0.2)
    #expect(r.reduce(.clearInPanelNotice(.micSilent)).didChange == false)
  }

  // MARK: - Hover

  @Test("hovering a pausable presentation stops it expiring, and leaving re-arms it")
  func hoverPausesExpiry() {
    var r = Self.makeReducer()
    let payload = LanguageChipPayload(
      lang: "es", displayName: "Spanish", state: .askToLock, generation: 1)
    _ = r.reduce(.pipeline(.passiveChip(payload: payload)))
    let id = try! #require(r.state.current?.id)

    #expect(r.reduce(.hoverChanged(id, true)).expiryCommand == .cancel,
      "hover-enter did not cancel the armed timer, so hover-pause does nothing")
    // While hovered, the timer firing must not dismiss it.
    #expect(r.reduce(.expiryFired(id)).didChange == false)
    #expect(r.state.current?.id == id)

    let leaving = r.reduce(.hoverChanged(id, false))
    #expect(
      leaving.expiryCommand == .arm(id: id, seconds: 6, target: .presentation),
      "leaving a hovered chip did not re-arm its dismissal")
  }

  // MARK: - No-ops

  @Test("hiding an already-empty slot is not a change")
  func hidingAnEmptySlotIsANoOp() {
    var r = Self.makeReducer()
    #expect(r.reduce(.pipeline(.hidden)).didChange == false)
  }

  @Test("hiding an occupied slot is a change")
  func hidingAnOccupiedSlotIsAChange() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.1)
    let plan = r.reduce(.pipeline(.hidden))
    #expect(plan.didChange)
    #expect(plan.presentation == nil)
  }

  // MARK: - The reserved interaction frame

  @Test("the recording pill is content-sized, with no reserved height (#4841)")
  func recordingPillIsContentSized() {
    // #4841: the Capsule used to reserve a 92-point frame so the #1060 banner fit
    // a pill that could not grow. Its notice is now a separate bubble and the
    // window follows the measured height, so nothing is reserved.
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.1)
    #expect(r.state.current?.reservesFixedHeight == nil)
    #expect(r.state.current?.requestedWidth == .fixed(185))

    _ = r.reduce(.pipeline(.hidden))
    _ = r.reduce(.pipeline(.clipboardFallback))
    #expect(r.state.current?.reservesFixedHeight == nil)
  }

  // MARK: - Regressions cloud review found in the first version of this chunk

  /// **The expensive one.** Shipped `hide()` sets `currentIntent = .hidden`
  /// (`05411427:Sources/EnviousWisprAppKit/App/RecordingOverlayPanel.swift`), so once a notice
  /// auto-dismisses the pipeline is idle and features may take the slot again.
  /// The first reducer left `pipelineIntent` at `.warning` forever, so EVERY
  /// feature pill was blocked for the rest of the session after any pipeline
  /// notice — the arbitration rule this reducer exists to state, failing in the
  /// direction nothing would ever report.
  @Test("a feature can take the slot again after a pipeline notice expires")
  func pipelineReturnsToIdleWhenItsNoticeExpires() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.warning(reason: .polishFailed)))
    let id = try! #require(r.state.current?.id)
    _ = r.reduce(.expiryFired(id))

    #expect(
      r.reduce(.importStatus(message: "Imported 12 words")).didChange,
      "features stayed blocked after a pipeline notice expired")
  }

  /// A `.untilReplaced` presentation has no timer, so an expiry naming it is by
  /// definition stale. The first version dismissed it, which would close the
  /// recording pill mid-dictation.
  @Test("an expiry cannot dismiss a presentation that has no timer")
  func expiryCannotDismissAPersistentPresentation() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.4)
    let id = try! #require(r.state.current?.id)

    let plan = r.reduce(.expiryFired(id))

    #expect(plan.didChange == false)
    #expect(r.state.current?.id == id, "a stray expiry closed the live recording pill")
  }

  /// Hover must not suppress the expiry of a notice whose policy is `.ignore`.
  /// The first version recorded hover unconditionally and only then checked
  /// whether the dwell reacts to hover, so a stray pointer over an ordinary notice left it on
  /// screen until something replaced it. No existing test reached it because
  /// every hover case in this suite used a kind that reacts to hover.
  @Test("hovering a non-pausable notice does not stop it expiring")
  func hoverDoesNotPauseAnOrdinaryNotice() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.error(reason: .asrFailed)))
    let id = try! #require(r.state.current?.id)

    _ = r.reduce(.hoverChanged(id, true))
    let plan = r.reduce(.expiryFired(id))

    #expect(plan.didChange, "a hover kept a non-pausable notice on screen indefinitely")
    #expect(r.state.current == nil)
  }

  /// A width the shipped code DISCARDS must not be carried as a literal.
  /// `showPanel(fitToContent:)` sizes from the view's own `fittingSize` and
  /// ignores the `width` argument (`05411427:Sources/EnviousWisprAppKit/App/RecordingOverlayPanel.swift`), so
  /// a row whose view pins no width is `.measured` however plausible the number
  /// at its call site looks. Two review rounds were spent on this exact shape.
  @Test(
    "a presentation whose view does not pin a width is measured, not a literal",
    arguments: [
      OverlayIntent.processing(phase: .transcribing),
      .clipboardFallback,
    ])
  func viewSizedPresentationsAreMeasured(intent: OverlayIntent) {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(intent))
    #expect(r.state.current?.requestedWidth == .measured)
  }

  /// The paired case, or the guard above is satisfied by making everything
  /// measured. `BluetoothAwarenessCardView` pins `.frame(width: 320)` of its own
  ///, so it stays fixed despite `fitToContent: true` at the call
  /// site — the call-site flag is not the discriminator, the VIEW is.
  @Test("a presentation whose view pins its own width stays fixed")
  func viewPinnedPresentationsStayFixed() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.bluetoothAwareness))
    #expect(r.state.current?.requestedWidth == .fixed(320))
  }

  /// A new occupant must never inherit the previous one's timer. `.unchanged`
  /// here would leave a dismissal armed for a pill that is gone, which is the
  /// stale-dismissal defect one level up from the id check.
  @Test("a persistent presentation cancels the previous occupant's timer")
  func persistentPresentationCancelsTheArmedTimer() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.warning(reason: .polishFailed)))
    let plan = r.startRecordingForTests(audioLevel: 0.3)
    #expect(plan.expiryCommand == .cancel)
  }

  // MARK: - Facts a bare enum case would have thrown away

  /// `LanguageSuggestionPresenter.currentChip` is cleared by a
  /// GENERATION-GATED call, so an expiry that says only "the slot is
  /// empty" leaves the presenter holding a chip forever.
  @Test("an auto-dismissed language chip tells its owner, with the generation")
  func chipExpiryNotifiesItsOwner() {
    var r = Self.makeReducer()
    let payload = LanguageChipPayload(
      lang: "fr", displayName: "French", state: .askToLock, generation: 42)
    _ = r.reduce(.pipeline(.passiveChip(payload: payload)))
    let id = try! #require(r.state.current?.id)

    let plan = r.reduce(.expiryFired(id))

    #expect(plan.effects.contains(.languageChipExpired(generation: 42)))
  }

  /// The escape-recovery payload is taken by transcript id
  /// (`05411427:Sources/EnviousWisprAppKit/App/RecordingOverlayPanel.swift`), a one-shot take. If the pill expires
  /// unpressed, the owner must drop it.
  @Test("an expired escape-recovery pill releases its payload")
  func escapeRecoveryExpiryReleasesThePayload() {
    var r = Self.makeReducer()
    let transcript = UUID()
    _ = r.reduce(.pipeline(.escapeRecovery(transcriptID: transcript)))
    let id = try! #require(r.state.current?.id)

    let plan = r.reduce(.expiryFired(id))

    // **The routing marker is gone since C4a** — the director holds the
    // payload and clears it itself, so there is no owner outside to tell.
    // What a user actually experiences is the pill disappearing when they
    // ignore it, which is what this now asserts.
    #expect(plan.presentation == nil)
  }

  /// setRecordingIntentObserver had no representation at all in the
  /// first model — not a wrong value, an absent one.
  @Test("the recording intent observer is told when recording starts and stops")
  func recordingIntentIsObservable() {
    var r = Self.makeReducer()
    #expect(
      r.startRecordingForTests(audioLevel: 0.2).effects
        == [.recordingStateChanged(true)])
    // A metering update is not a start: it must not re-notify.
    #expect(r.startRecordingForTests(audioLevel: 0.9).effects.isEmpty)
    #expect(r.reduce(.pipeline(.hidden)).effects == [.recordingStateChanged(false)])
  }

  /// updateLockState morphs the live recording pill and does nothing
  /// otherwise. The first model carried `isLocked` with no event able to set it.
  @Test("hands-free lock morphs the live recording pill")
  func lockMorphsTheRecordingPill() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.5)
    let id = try! #require(r.state.current?.id)

    let plan = r.reduce(.lockStateChanged(true))

    #expect(plan.didChange)
    #expect(plan.presentation?.id == id, "locking replaced the pill instead of morphing it")
    guard case .recording(let level, let locked, _, _)? = plan.presentation?.content else {
      Issue.record("expected the recording pill to survive locking")
      return
    }
    #expect(locked)
    #expect(level == 0.5, "locking discarded the live audio level")
    // Idempotent: the same state again is not a change.
    #expect(r.reduce(.lockStateChanged(true)).didChange == false)
  }

  @Test("a lock change with no recording pill draws nothing but is remembered")
  func lockWithoutRecordingIsRemembered() {
    var r = Self.makeReducer()
    // Shipped updateLockState has NO recording guard.
    #expect(r.reduce(.lockStateChanged(true)).didChange == false)
    #expect(r.state.isLocked, "the lock was dropped because no pill was showing")
  }

  /// `show(...isRecordingLocked:)` exists so a pill is BORN locked. The
  /// first model always started `isLocked: false`, so a locked start would have
  /// rendered unlocked for a frame and then morphed.
  @Test("a recording pill that starts while locked is born locked")
  func recordingIsBornLocked() {
    var r = Self.makeReducer()
    _ = r.reduce(.lockStateChanged(true))

    let plan = r.startRecordingForTests(audioLevel: 0.3)

    guard case .recording(_, let locked, _, _)? = plan.presentation?.content else {
      Issue.record("expected a recording pill")
      return
    }
    #expect(locked, "the pill rendered unlocked despite the lock being on")
  }

  @Test("a recording pill that starts unlocked is not born locked")
  func recordingIsNotBornLockedByDefault() {
    var r = Self.makeReducer()
    let plan = r.startRecordingForTests(audioLevel: 0.3)
    guard case .recording(_, let locked, _, _)? = plan.presentation?.content else {
      Issue.record("expected a recording pill")
      return
    }
    #expect(locked == false)
  }

  /// `BluetoothAwarenessPresenter` emits `.dismissed/.gotIt` versus
  /// `.dismissed/.closed`. Collapsing them into one action would
  /// have made the dashboard unable to tell "I understand" from "go away".
  @Test("acknowledging and closing the Bluetooth card stay distinct")
  func bluetoothDismissalsStayDistinct() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.bluetoothAwareness))
    let id = try! #require(r.state.current?.id)

    #expect(
      r.reduce(.action(id, .acknowledgeBluetoothAwareness)).deliverAction
        == .acknowledgeBluetoothAwareness)
    #expect(
      r.reduce(.action(id, .closeBluetoothAwareness)).deliverAction
        == .closeBluetoothAwareness)
    #expect(PillAction.acknowledgeBluetoothAwareness != .closeBluetoothAwareness)
  }

  /// onEscapeRecoveryPaste takes the payload, and the panel looks it up by id
  /// with a one-shot take. A bare `.pasteEscapeRecovery` would have delivered
  /// "the user pressed Undo" with nothing to undo.
  @Test("the Undo action carries the transcript it undoes")
  func undoCarriesItsTranscript() {
    var r = Self.makeReducer()
    let transcript = UUID()
    _ = r.reduce(.pipeline(.escapeRecovery(transcriptID: transcript)))
    let id = try! #require(r.state.current?.id)

    #expect(
      r.reduce(.action(id, .pasteEscapeRecovery(transcriptID: transcript))).deliverAction
        == .pasteEscapeRecovery(transcriptID: transcript))
  }

  /// **Every notice names the leaf view that draws it, and the mapping is
  /// pinned.** Collapsing eleven `transitionTo*` methods into one model does not
  /// collapse their appearance: a sentence, a severity and a dwell do not say
  /// whether to draw a spinner, a spectrum wheel or a warning triangle.
  ///
  /// Swept over the closed set rather than spot-checked, because the failure is
  /// a WRONG icon rather than a missing one — a cold-start pill that renders the
  /// ready mark looks perfectly fine and says the opposite of the truth.
  ///
  /// **THE ORACLE IS `RecordingOverlayPanel.apply(intent:)`, NOT THIS TABLE.**
  /// The first version of this test listed whatever the reducer already
  /// returned, which makes it a tautology dressed as a guard: it pinned the
  /// mapping to itself and passed. It was rewritten after reading the shipped
  /// switch for all eleven intents, one at a time, and one row was WRONG —
  /// `.recoverySucceeded` draws `ColdStartNoticeView(icon: .ready)`, a green
  /// success mark, and the reducer was routing it through
  /// `NotificationOverlayView`, which paints a warning. So the table below
  /// carries the shipped call site's own line for each row: a reader can check
  /// it, and re-deriving it from the reducer reproduces the tautology.
  ///
  /// Severity rides in the same table because kind alone does not decide the
  /// picture: five intents share `.notification` and only the severity tells
  /// them apart.
  @Test(
    "every notice carries the visual identity its shipped pill had",
    arguments: [
      // intent, kind, severity, shipped call site in RecordingOverlayPanel
      (OverlayIntent.processing(phase: .transcribing), NoticeModel.Kind.processing,
        NoticeModel.Severity.neutral, "showPolishing"),
      (.clipboardFallback, .processing, .neutral, "showClipboardFallback"),
      (.accessibilityToast, .accessibilityToast, .neutral, "showAccessibilityToast"),
      (.warning(reason: .polishFailed), .notification, .warning, "showWarning style .warning"),
      (.error(reason: .asrFailed), .notification, .error, "showError style .error"),
      (.advisory(reason: .zeroSignal), .notification, .advisory, "showAdvisory style .advisory"),
      (.interruption(reason: .deviceRemoved), .notification, .distress,
        "showNotification style .interruption"),
      (.cachingModel(engineLabel: "Parakeet"), .warmingUp, .neutral,
        "ColdStartNoticeView icon .spinner"),
      (.engineReady, .ready, .neutral, "ColdStartNoticeView icon .ready"),
      (.recoveringLastRecording, .recovery, .neutral, "RecoveryNoticeView"),
      (.recoverySucceeded, .ready, .neutral, "ColdStartNoticeView icon .ready"),
    ])
  func noticeVisualIdentityIsPinned(
    row: (
      intent: OverlayIntent, kind: NoticeModel.Kind, severity: NoticeModel.Severity,
      shipped: String
    )
  ) {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(row.intent))
    guard case .notice(let notice)? = r.state.current?.content else {
      Issue.record("\(row.intent) did not produce a notice")
      return
    }
    #expect(
      notice.kind == row.kind,
      "\(row.intent) should draw as \(row.kind) — the shipped panel uses \(row.shipped)")
    #expect(
      notice.severity == row.severity,
      "\(row.intent) should carry severity \(row.severity) — shipped: \(row.shipped)")
  }

  /// **No `.notification` notice may take the severity default.** `.neutral` is
  /// the notice helper's default and is harmless on every other kind, because no
  /// other kind consults it. `.notification` is the one that does:
  /// `OverlayRootView.style(for:)` turns severity into the pill's colour and
  /// icon, so a row that forgets to state one renders as a warning whatever it
  /// actually is.
  ///
  /// This is the guard that would have caught the `.recoverySucceeded` defect
  /// from the other direction, and it is a SET sweep rather than a row: it walks
  /// every intent the reducer can be handed, so a new one cannot be added
  /// without either stating a severity or failing here.
  @Test("a notification-styled notice always states its own severity")
  func notificationNoticesNeverTakeTheSeverityDefault() {
    let everyIntent: [OverlayIntent] = [
      .processing(phase: .transcribing), .clipboardFallback, .accessibilityToast,
      .warning(reason: .polishFailed), .error(reason: .asrFailed),
      .advisory(reason: .zeroSignal), .interruption(reason: .deviceRemoved),
      .cachingModel(engineLabel: "Parakeet"), .engineReady,
      .recoveringLastRecording, .recoverySucceeded,
    ]
    for intent in everyIntent {
      var r = Self.makeReducer()
      _ = r.reduce(.pipeline(intent))
      guard case .notice(let notice)? = r.state.current?.content else { continue }
      guard notice.kind == .notification else { continue }
      #expect(
        notice.severity != .neutral,
        "\(intent) renders through NotificationOverlayView with no severity of its own, so it would paint as a warning regardless of what it means")
    }
  }

  /// **Every notice's BOX comes from its shipped `showPanel` call, and omitting
  /// a height is a decision rather than a default.** The first port carried every
  /// width and no height at all, so eight pills that reserve a fixed box became
  /// content-sized — a geometry change with no compiler error, no failing test
  /// and nothing in the diff to look at, because `reservesFixedHeight` simply
  /// defaults to nil.
  ///
  /// Oracle is `RecordingOverlayPanel`, read one call site at a time; each row
  /// names it. `nil` means the shipped site passes `fitToContent: true`, which
  /// makes the height content-driven and DISCARDS the width argument.
  ///
  /// **#3912 deliberately moved the message pills off their shipped boxes:** they
  /// now wrap at `PillCatalog.messageWidth` with a content height, so a long
  /// translation adds lines instead of ending in "…". Those rows say so, and
  /// `messagePillsWrapAtTheMessageWidth` pins the width they wrap at.
  @Test(
    "every notice reserves the box its shipped pill reserved",
    arguments: [
      // intent, fixed height or nil for content-sized, shipped call site
      (OverlayIntent.processing(phase: .transcribing), CGFloat?.none, "showPanel fitToContent"),
      (.clipboardFallback, nil, "showPanel fitToContent"),
      (.accessibilityToast, nil, "#3912 wraps; was showPanel height: 56"),
      (.warning(reason: .polishFailed), nil, "#3912 wraps; was showPanel default height 44"),
      (.error(reason: .asrFailed), nil, "#3912 wraps; was showPanel default height 44"),
      (.interruption(reason: .deviceRemoved), nil, "#3912 wraps; was showPanel default height 44"),
      // The one notification that IS content-sized: `fitToContent:` is passed
      // `style.isMultiline`, and advisory is the only style where that is true.
      (.advisory(reason: .zeroSignal), nil, "showPanel fitToContent style.isMultiline"),
      (.cachingModel(engineLabel: "Parakeet"), nil, "#3912 wraps; was presentTransientNotice height 56"),
      (.engineReady, nil, "#3912 wraps; was presentTransientNotice height 44"),
      (.recoveringLastRecording, nil, "#3912 wraps; was presentTransientNotice height 56"),
      (.recoverySucceeded, nil, "#3912 wraps; was presentTransientNotice height 56"),
    ])
  func noticeGeometryIsPinned(row: (intent: OverlayIntent, height: CGFloat?, shipped: String)) {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(row.intent))
    guard let presentation = r.state.current else {
      Issue.record("\(row.intent) produced no presentation")
      return
    }
    #expect(
      presentation.reservesFixedHeight == row.height,
      "\(row.intent) should reserve \(String(describing: row.height)) — shipped: \(row.shipped)")
  }

  /// #3912: every message pill wraps at ONE width, so no translation can make it
  /// wider and none can cut it off. A row taken off this list must say why.
  @Test(
    "every message pill wraps at the message width",
    arguments: [
      OverlayIntent.warning(reason: .polishFailed), .error(reason: .asrFailed),
      .interruption(reason: .deviceRemoved), .cachingModel(engineLabel: "Parakeet"),
      .engineReady, .recoveringLastRecording, .recoverySucceeded,
    ])
  func messagePillsWrapAtTheMessageWidth(intent: OverlayIntent) {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(intent))
    guard let presentation = r.state.current else {
      Issue.record("\(intent) produced no presentation")
      return
    }
    #expect(
      presentation.requestedWidth == .fixed(PillCatalog.messageWidth),
      "\(intent) asks for \(presentation.requestedWidth), not the message width")
    #expect(presentation.reservesFixedHeight == nil, "\(intent) reserves a fixed height")
  }

  /// The two presentations that are not notices carry a box too, and neither
  /// goes through the notice factory, so the sweep above cannot see them.
  @Test("the language chip and the accessibility request grow with their sentences")
  func nonNoticePresentationsKeepTheirBoxes() {
    var chip = Self.makeReducer()
    _ = chip.reduce(
      .pipeline(
        .passiveChip(
          payload: LanguageChipPayload(
            lang: "es", displayName: "Spanish", state: .askToLock, generation: 1))))
    // #3912: the chip keeps its 340 width and takes its height from the sentence.
    #expect(
      chip.state.current?.reservesFixedHeight == nil,
      "the language chip reserves a fixed height, so a long translation is cut off")

    var toast = Self.makeReducer()
    _ = toast.reduceAccessibilityNotice(showingToast: { true })
    #expect(
      toast.state.current?.reservesFixedHeight == nil,
      "the accessibility toast reserves a fixed height, so a long translation is cut off")
  }

  /// The accessibility half of the notice table. The closed-set sweep above
  /// walks PIPELINE intents only, so this row could carry any kind at all and
  /// nothing would notice.
  ///
  /// **Driven through `reduceAccessibilityNotice`** (#2292 C5c). It used to send
  /// `.featureRequest(.accessibilityToast)`, a second route to the same
  /// presentation that no caller ever took — `presentAccessibilityNotice` has
  /// always gone through the eligibility branch, because the announcement has to
  /// be posted whether the toast is drawn or the clipboard hint replaces it.
  @Test("the accessibility notice renders as an accessibility toast")
  func featureAccessibilityToastKind() {
    var r = Self.makeReducer()
    _ = r.reduceAccessibilityNotice(showingToast: { true })
    guard case .notice(let notice)? = r.state.current?.content else {
      Issue.record("expected a notice")
      return
    }
    #expect(notice.kind == .accessibilityToast)
  }

  /// **Every pipeline intent announces itself, and the priority is per-intent.**
  /// The shipped panel posts for all sixteen; deleting it without these would
  /// make the app silent for VoiceOver users with nothing failing anywhere.
  ///
  /// The priority is NOT derivable from severity — `.recording` and
  /// `.engineReady` are high while `.warning` is medium — so it is enumerated
  /// against the shipped switch rather than computed.
  @Test(
    "every pipeline intent announces itself at its shipped priority",
    arguments: [
      (OverlayIntent.hidden, false), (.recording(audioLevel: 0), true),
      (.processing(phase: .transcribing), false), (.clipboardFallback, true),
      (.accessibilityToast, true), (.warning(reason: .polishFailed), false),
      (.error(reason: .asrFailed), true), (.advisory(reason: .zeroSignal), true),
      (.interruption(reason: .deviceRemoved), true),
      (.cachingModel(engineLabel: "Parakeet"), false), (.engineReady, true),
      (.recoveringLastRecording, true), (.recoverySucceeded, true),
      (.bluetoothAwareness, false),
      // The two the first version of this table left out while its commit body
      // claimed all sixteen. A count in prose is a claim; this is the set.
      (
        .passiveChip(
          payload: LanguageChipPayload(
            lang: "es", displayName: "Spanish", state: .askToLock, generation: 1)), false
      ),
      (
        .escapeRecovery(
          transcriptID: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!), false
      ),
    ])
  func everyIntentAnnouncesAtItsShippedPriority(row: (intent: OverlayIntent, high: Bool)) {
    var r = Self.makeReducer()
    // A fresh reducer's `pipelineIntent` is `.hidden`, exactly as the shipped
    // panel's `currentIntent` is, so a first `.hidden` push is a REPEAT in both
    // and is correctly silent in both. The row still has to be exercised, so it
    // is primed with something else — the priming is what makes it a change, not
    // a workaround for a defect.
    if case .hidden = row.intent { _ = r.reduce(.pipeline(.engineReady)) }
    // **Recording goes through the two-stage path since #2375 C3a**, because a
    // fresh one needs a resolved design. The announcement is unchanged and still
    // travels on the plan — it is carried on the PREPARE token and re-attached,
    // so this row asserts the same observable fact as the other fifteen.
    let plan: OverlayPlan
    if case .recording(let level) = row.intent {
      plan = r.startRecordingForTests(audioLevel: level)
    } else {
      plan = r.reduce(.pipeline(row.intent))
    }
    guard let announcement = plan.announcement else {
      Issue.record("\(row.intent) announced nothing — a VoiceOver user hears silence")
      return
    }
    // #5047: the persistent Bluetooth card also says where its choices are.
    let menuHint = row.intent == .bluetoothAwareness ? " Its choices are also in the EnviousWispr menu bar menu." : ""
    #expect(
      announcement.text == DictationNarrator.announcement(for: row.intent) + menuHint,
      "the narrator is the sole author of the sentence (#1569 E4)")
    #expect(
      announcement.isHighPriority == row.high,
      "\(row.intent) announced at the wrong priority")
  }

  /// **A repeated intent is silent**, which is the shipped dedup guard's own
  /// condition: the post sits after `guard intent != currentIntent`. Without
  /// this, a live dictation would re-announce on every push.
  @Test("a repeated intent does not announce again")
  func repeatedIntentIsSilent() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0)

    let second = r.startRecordingForTests(audioLevel: 0)

    #expect(
      second.announcement == nil,
      "the same intent announced twice, so a VoiceOver user hears it repeatedly")
  }

  /// **A repeated intent is DROPPED, not merely silenced.** The first cutover
  /// returned a fresh presentation with a new ID and re-armed the expiry, so a
  /// duplicate push restarted a notice's dwell and reset SwiftUI identity — the
  /// #930 flicker arriving through the guard that exists to prevent it.
  @Test("a repeated non-recording intent changes nothing at all")
  func repeatedIntentIsACompleteNoOp() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.warning(reason: .polishFailed)))
    let first = r.state.current?.id

    let again = r.reduce(.pipeline(.warning(reason: .polishFailed)))

    #expect(again.didChange == false, "a duplicate rebuilt the presentation")
    #expect(again.expiryCommand == .unchanged, "a duplicate restarted the dwell")
    #expect(r.state.current?.id == first, "a duplicate reset SwiftUI identity")
  }

  /// **Import status may only replace ITSELF.** Pipeline idleness alone is not
  /// the shipped rule: a status pill could otherwise take the slot from the
  /// Bluetooth card, which the panel refused.
  @Test("import status cannot take the slot from another feature")
  func importStatusCannotStealAFeatureSlot() {
    var r = Self.makeReducer()
    _ = r.reduce(.bluetoothAwareness(deviceName: nil))

    let stolen = r.reduce(.importStatus(message: "Importing…"))

    #expect(stolen.didChange == false)
    guard case .bluetoothAwareness? = r.state.current?.content else {
      Issue.record("import status evicted the Bluetooth card")
      return
    }

    // The paired ACCEPTED case: it must still replace its own kind, which is the
    // race the #1701 pill exists to survive.
    var live = Self.makeReducer()
    _ = live.reduce(.importStatus(message: "Importing…"))
    let replaced = live.reduce(.importStatus(message: "Finished."))
    #expect(replaced.didChange)
  }

  /// **#1060's `dismissAfter` is a real dwell and it must be ARMED.** It reached
  /// the model and was never read, so the "auto-stop unavailable" banner would
  /// have sat inside the pill until the recording ended.
  @Test("a timed in-panel notice arms its own dwell and clears itself")
  func timedInPanelNoticeClears() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.2)
    let id = try! #require(r.state.current?.id)

    let armed = r.reduce(.inPanelNotice(.autoStopUnavailable, dismissAfter: 4.0))
    #expect(
      armed.expiryCommand == .arm(id: id, seconds: 4.0, target: .inPanelNotice),
      "the banner's dwell was never armed, so it would never clear")

    let fired = r.reduce(.inPanelNoticeExpiryFired(id))

    guard case .recording(_, _, let notice, _)? = r.state.current?.content else {
      Issue.record("the expiry ended the whole recording instead of the banner")
      return
    }
    #expect(notice == nil, "the banner outlived its dwell")
    #expect(fired.didChange)
    #expect(r.state.current?.id == id, "clearing the banner replaced the pill")
  }

  /// The approaching-cap banner passes NO dwell and is persistent until the
  /// recording ends. The paired case for the one above: without it, "arm a timer"
  /// would also be satisfied by arming one for every notice.
  @Test("an untimed in-panel notice arms nothing")
  func untimedInPanelNoticeIsPersistent() {
    var r = Self.makeReducer()
    _ = r.startRecordingForTests(audioLevel: 0.2)

    let plan = r.reduce(.inPanelNotice(.approachingCap, dismissAfter: nil))

    #expect(plan.expiryCommand == .cancel, "the persistent cap banner armed a dwell")
  }

  @Test("an import-status request renders as import status")
  func importStatusKind() {
    var r = Self.makeReducer()
    _ = r.reduce(.importStatus(message: "Imported 12 words"))
    guard case .notice(let notice)? = r.state.current?.content else {
      Issue.record("expected a notice")
      return
    }
    #expect(notice.kind == .importStatus)
  }

  /// #1891: the advisory is deliberately NOT an error. Its own severity rather
  /// than `neutral + isMultiline`, because inferring a paint from a LAYOUT flag
  /// is how a wrapping change silently repaints a pill.
  @Test("a user-setup advisory is not painted as an error")
  func advisoryIsNotAnError() {
    var r = Self.makeReducer()
    _ = r.reduce(.pipeline(.advisory(reason: .zeroSignal)))
    guard case .notice(let notice)? = r.state.current?.content else {
      Issue.record("expected a notice")
      return
    }
    #expect(notice.severity == .advisory)
    #expect(notice.severity != .error, "an advisory painted as an error blames our software")
  }

  // MARK: - The committed intent, which is not always the picture (#2292 C6)

  /// **The language chip travels as a PIPELINE intent, and that is what makes
  /// arbitration work.** A feature request leaves `pipelineIntent` alone; the
  /// chip does not, so the pipeline sees the slot as busy while a chip is up.
  ///
  /// Moved here from `OverlayDirectorTests` (#2292 C6), which asserted it
  /// through a `pipelineIntentForTesting` hatch. It is a statement about what the
  /// reducer commits, so the reducer suite can make it directly — and in the
  /// Release lane, which the director suite could not.
  @Test("a language chip commits the pipeline intent; a Bluetooth card does not")
  func chipCommitsThePipelineIntentAndTheCardDoesNot() {
    let payload = LanguageChipPayload(
      lang: "es", displayName: "Spanish", state: .askToLock, generation: 1)

    var chip = Self.makeReducer()
    _ = chip.reduce(.pipeline(.passiveChip(payload: payload)))
    #expect(
      chip.state.pipelineIntent == .passiveChip(payload: payload),
      "the chip left the pipeline idle, so a recording could take the slot under it")

    // The paired case: without it, "the chip commits an intent" is also satisfied
    // by a reducer that commits one for everything.
    var card = Self.makeReducer()
    _ = card.reduce(.bluetoothAwareness(deviceName: nil))
    #expect(
      card.state.pipelineIntent == .hidden,
      "a feature changed the PIPELINE intent, which arbitration reads")
  }

  /// **The committed intent follows the DECISION, not the picture.** A suppressed
  /// accessibility toast draws the CLIPBOARD FALLBACK, and the intent stays
  /// `.accessibilityToast` — because the decision that was made is "tell them
  /// about accessibility", and the picture is only how it was told.
  ///
  /// Moved here from `OverlayDirectorTests` (#2292 C6) for the same reason as the
  /// case above. The director suite keeps the half a user meets: the drawn pill
  /// is the clipboard hint and the sentence spoken is still the accessibility one.
  /// #5005 §3.7: the untranslated notice follows the same rule, as ONE transition: the toast
  /// keeps its Grant button and the translation sentence; suppressed, one pill says the copy and
  /// the translation fact, and the intent stays the untranslated toast's.
  @Test("#5005: the untranslated accessibility notice is one pill, toast or fallback")
  func untranslatedAccessibilityNotice() throws {
    let translation = "Couldn’t translate. Your original-language text was kept."
    var shown = Self.makeReducer()
    _ = shown.reduceAccessibilityNotice(untranslated: true, showingToast: { true })
    guard case .notice(let toast)? = shown.state.current?.content else {
      Issue.record("expected the toast")
      return
    }
    #expect(toast.kind == .accessibilityToast)
    #expect(toast.text == "Auto-paste needs Accessibility. " + translation)
    #expect(toast.action?.action == .grantAccessibility)
    #expect(shown.state.pipelineIntent == .accessibilityToastUntranslated)

    var suppressed = Self.makeReducer()
    let plan = suppressed.reduceAccessibilityNotice(untranslated: true, showingToast: { false })
    guard case .notice(let fallback)? = suppressed.state.current?.content else {
      Issue.record("expected the fallback")
      return
    }
    #expect(fallback.text == "Copied. Press \u{2318}V to paste. " + translation)
    #expect(fallback.action == nil)
    #expect(plan.announcement?.text == fallback.text)
    #expect(suppressed.state.pipelineIntent == .accessibilityToastUntranslated)
    // The SAME clipboard-fallback pill an ordinary take draws there: kind, width rule and dwell,
    // not a warning pill. Only the words differ.
    var ordinary = Self.makeReducer()
    _ = ordinary.reduceAccessibilityNotice(showingToast: { false })
    let ordinaryPill = try #require(ordinary.state.current)
    let untranslatedPill = try #require(suppressed.state.current)
    guard case .notice(let ordinaryNotice) = ordinaryPill.content else {
      Issue.record("expected the ordinary fallback")
      return
    }
    #expect(fallback.kind == .processing)
    #expect(fallback.kind == ordinaryNotice.kind)
    #expect(fallback.severity == ordinaryNotice.severity)
    #expect(fallback.isMultiline == ordinaryNotice.isMultiline)
    #expect(untranslatedPill.expiry == ordinaryPill.expiry)
    #expect(untranslatedPill.requestedWidth == ordinaryPill.requestedWidth)
    #expect(ordinaryNotice.text == "Copied. Press \u{2318}V to paste")
    // A setup card cannot replace the toast or its fallback while the toast intent holds.
    #expect(
      shown.reduce(.polishSetupCard(PolishSetupCardModel(problem: .cloudKeyMissing(.openAI))))
        .didChange == false)
    guard case .notice(let stillToast)? = shown.state.current?.content else {
      Issue.record("the setup card replaced the toast")
      return
    }
    #expect(stillToast.text == "Auto-paste needs Accessibility. " + translation)
    #expect(stillToast.action?.action == .grantAccessibility)
    // An ordinary take's toast, or its fallback, holds the slot the same way, so a setup-blocked
    // ordinary take whose card is offered meets a refusal there too: the untranslated take's
    // withheld card shows nothing an ordinary take would have shown.
    var ordinaryToast = Self.makeReducer()
    _ = ordinaryToast.reduceAccessibilityNotice(showingToast: { true })
    for var holder in [ordinaryToast, ordinary] {
      #expect(holder.state.pipelineIntent == .accessibilityToast)
      #expect(
        holder.reduce(.polishSetupCard(PolishSetupCardModel(problem: .cloudKeyMissing(.openAI))))
          .didChange == false)
      guard case .notice(let held)? = holder.state.current?.content else {
        Issue.record("the setup card replaced an ordinary take's notice")
        return
      }
      #expect(
        held.text == "Auto-paste needs Accessibility" || held.text == "Copied. Press \u{2318}V to paste")
    }
    // A duplicate push of the same notice costs nothing.
    var ask = 0
    #expect(
      suppressed.reduceAccessibilityNotice(
        untranslated: true, showingToast: { ask += 1; return true }).didChange == false)
    #expect(ask == 0)
  }

  @Test("a suppressed accessibility toast still commits the toast intent")
  func suppressedToastCommitsTheToastIntent() {
    var r = Self.makeReducer()

    _ = r.reduceAccessibilityNotice(showingToast: { false })

    #expect(
      r.state.pipelineIntent == .accessibilityToast,
      "the logical intent followed the picture instead of the decision")
    guard case .notice(let notice)? = r.state.current?.content else {
      Issue.record("expected the clipboard fallback to be drawn")
      return
    }
    #expect(notice.kind == .processing, "the suppressed case drew something other than the hint")
  }
}
