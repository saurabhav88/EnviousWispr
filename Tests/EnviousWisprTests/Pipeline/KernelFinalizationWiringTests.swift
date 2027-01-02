import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprServices
import Foundation
import Testing
import os

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing

// MARK: - KernelFinalizationWiringTests (epic #827, PR-4 §11.4)
//
// Unit coverage for `KernelFinalizationWiring` — the processText / store /
// deliver closures and the wedge-tuning constants. `save` / `deliverPaste`
// are fake closures so the suite touches neither disk nor the AX paste APIs.

@MainActor
@Suite struct KernelFinalizationWiringTests {

  /// A deterministic word oracle, injected through the wiring's own seam.
  ///
  /// Six cases here drive the real production repair, which needs word
  /// knowledge. This is INJECTED rather than installed into
  /// `SeamCasingOracleRuntime`: mutating that process-global would race
  /// `SeamCasingOracleTests`, which legitimately resets and latches it, and
  /// Swift Testing runs suites concurrently — a flake that passes until it does
  /// not (local diff review, P2).
  ///
  /// A FAKE rather than a real prewarm, because the live oracle reads the
  /// machine's dictionaries, part-of-speech assets and the user's learned words;
  /// gating CI on those would be flaky by construction (#1803 plan §11.2).
  static let testOracle = SeamCasingOracle(
    unavailableReason: nil,
    dictionaryVerdict: {
      ["review", "the", "store", "testing"].contains($0) ? .ordinary : .notOrdinary
    },
    isLearnedWord: { _ in false },
    isRecognizedName: { _, _ in false },
    // Never consulted on this suite's path: the veto runs only where
    // `CasingPolicy.nounVeto` is set, and every case here resolves English.
    // `false` rather than the conservative `true` so a future case that DOES
    // reach it fails loudly instead of silently keeping every capital.
    isNoun: { _ in false })

  /// Availability without stranding a lease.
  ///
  /// `snapshot(for:)` takes a decision lease when it answers ready, and a lease
  /// nobody releases stops every later language from ever preparing. An
  /// assertion is not a decision, so it hands the lease straight back.
  static func oracleIsAvailable(_ base: String = "en") -> Bool {
    let oracle = SeamCasingOracleRuntime.snapshot(for: base)
    if oracle.isAvailable { SeamCasingOracleRuntime.releaseDecisionLease() }
    return oracle.isAvailable
  }

  static func oracleUnavailableReason(
    _ base: String = "en"
  ) -> CursorInsertionRepair.CaseSkipReason? {
    let oracle = SeamCasingOracleRuntime.snapshot(for: base)
    if oracle.isAvailable { SeamCasingOracleRuntime.releaseDecisionLease() }
    return oracle.unavailableReason
  }

  // MARK: Wedge tuning (PR-4 §3.6)

  @Test("wedge tuning is precedent-derived: 10 ticks x 100ms = a 1.0s window")
  func wedgeTuning() {
    #expect(KernelFinalizationWiring.wedgeStallTicks == 10)
    #expect(KernelFinalizationWiring.tickDurationSeconds == 0.1)
    // 1.0 s window >= LoadProgressWatcher's 0.8 s silence floor.
    let windowSeconds =
      Double(KernelFinalizationWiring.wedgeStallTicks)
      * KernelFinalizationWiring.tickDurationSeconds
    #expect(windowSeconds >= 0.8)
  }

  @Test(
    "currentTick advances by the number of whole logical ticks elapsed",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/900",
      "logical tick rate was unverified (tautology)"
    )
  )
  func currentTickAdvancesWithClock() async {
    // Inject a manual clock so logical time advances by hand — no Task.sleep
    // cadence (`tests-no-real-time-scheduling-precision`). The old test asserted
    // `first == currentTick() || currentTick() >= first`, true for any monotonic
    // or even frozen clock, so a frozen clock or wrong tick divisor passed.
    let clock = ManualClock()
    let wiring = makeWiring(currentTime: { clock.now })
    let first = wiring.currentTick()  // floor(0 / 0.1) == 0

    // Advance 3.5 ticks: landing mid-window means floating-point error in
    // `UInt64(now / tickDurationSeconds)` cannot straddle a tick boundary, so
    // exactly 3 whole ticks have elapsed. (Advancing a clean 3.0 ticks would
    // rely on the lucky rounding of `0.1 * 3 / 0.1`; 3.5 is boundary-safe.)
    clock.advance(by: KernelFinalizationWiring.tickDurationSeconds * 3.5)
    #expect(wiring.currentTick() == first + 3)

    await wiring.sleepTicks(0)  // a zero-tick sleep returns promptly (liveness)
  }

  // MARK: processText

  @Test("processText runs the limb chain and writes the polish side-channel")
  func processTextWritesSideChannel() async throws {
    let outcome = KernelFinalizationOutcome()
    let wiring = makeWiring(outcome: outcome)
    // ITN-transformable input: if the limb chain were bypassed (raw text passed
    // straight through, side-channel set to raw), both assertions would read
    // "the code is two zero three". The chain actually running formats it to
    // "the code is 203", so the exact-match assertions pin real limb work — the
    // old `!isEmpty` + `!= nil` pair stayed green under a full bypass.
    let result = try await wiring.processText("the code is two zero three") {}
    #expect(result == "the code is 203")
    #expect(
      outcome.rawText == "the code is 203",
      "the post-chain floor text is recorded on the side channel for the store closure")
  }

  @Test("processText wires onPolishStarted into LLMPolishStep.onWillProcess")
  func processTextWiresPolishSignal() async throws {
    let steps = makeSteps()
    let wiring = makeWiring(steps: steps)
    let signal = SignalFlag()
    _ = try await wiring.processText("hello") { signal.fired = true }
    // The closure is now installed on the polish step — the limb emits, the
    // kernel observes (D18 closed, PR-4 §3.8).
    steps.llmPolish.onWillProcess?()
    #expect(signal.fired)
  }

  // MARK: ITN floor (#145)

  @Test("ITN runs in the live chain: spoken numbers are formatted (floor on)")
  func itnFormatsInChain() async throws {
    let outcome = KernelFinalizationOutcome()
    let wiring = makeWiring(outcome: outcome)
    // Polish is OFF in this harness (no API key) → the chain's final text is
    // the post-ITN text = the raw-fallback floor.
    let result = try await wiring.processText("the code is two zero three") {}
    #expect(result == "the code is 203")
    #expect(outcome.itnRan)
    #expect(outcome.itnChanged)
    #expect(outcome.itnSkipReason == nil)
  }

  @Test("ITN floor is delivered end-to-end: metrics flag the polish-off floor")
  func itnFloorDeliveredMetrics() async throws {
    let outcome = KernelFinalizationOutcome()
    let saved = SavedTranscriptBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context, save: { t, _ in saved.transcript = t; return nil })

    let floored = try await wiring.processText(
      "call me at two one two five five five zero one four seven"
    ) {}
    try await wiring.store(floored, UUID(), .ordinary)
    _ = await wiring.deliver(floored, .ordinary)

    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.itnRan == true)
    #expect(metrics.itnChanged == true)
    #expect(metrics.itnFloorDelivered == true, "polish off + ITN changed => the user got the floor")
    #expect(metrics.itnSkipReason == nil)
    #expect((metrics.itnLenBefore ?? 0) > 0)
  }

  @Test(
    "#3423: the record-start focus-owner state reaches the take's metrics unchanged",
    arguments: [KernelSessionContext.FocusOwnerState.disagree, .noElement, nil])
  func focusOwnerStateReachesMetrics(_ state: KernelSessionContext.FocusOwnerState?) async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    context.focusOwnerState = state
    let wiring = makeWiring(outcome: outcome, context: context, save: { _, _ in nil })

    let result = try await wiring.processText("hello there friend") {}
    try await wiring.store(result, UUID(), .ordinary)
    _ = await wiring.deliver(result, .ordinary)

    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.focusOwnerState == state?.rawValue)
  }

  @Test("plain prose is a no-op: ITN ran, changed nothing, floor not delivered")
  func itnNoOpPassthrough() async throws {
    let outcome = KernelFinalizationOutcome()
    let saved = SavedTranscriptBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context, save: { t, _ in saved.transcript = t; return nil })

    let result = try await wiring.processText("hello there friend") {}
    try await wiring.store(result, UUID(), .ordinary)
    _ = await wiring.deliver(result, .ordinary)

    #expect(result == "hello there friend")
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.itnRan == true)
    #expect(metrics.itnChanged == false)
    #expect(metrics.itnFloorDelivered == false)
  }

  /// #3124: a British take is delivered British through the real wiring, and its facts reach the
  /// saved transcript's metrics (and from there `dictation.completed`); an American take carries
  /// neither field.
  @Test("English (UK): delivered British, and the preference and swaps reach the metrics")
  func englishSpellingReachesMetrics() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, languageMode: .locked("en"), englishSpelling: .british)
    let wiring = makeWiring(outcome: outcome, context: context, save: { _, _ in nil })

    let result = try await wiring.processText("the color of the center") {}
    #expect(result == "the colour of the centre")
    try await wiring.store(result, UUID(), .ordinary)
    _ = await wiring.deliver(result, .ordinary)
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.englishSpelling == .british)
    #expect(metrics.spellingSwaps == 2)

    let american = KernelFinalizationOutcome()
    let americanContext = KernelSessionContext()
    americanContext.config = .testDefault(
      autoPasteToActiveApp: true, languageMode: .locked("en"), englishSpelling: .american)
    let americanWiring = makeWiring(
      outcome: american, context: americanContext, save: { _, _ in nil })
    let americanResult = try await americanWiring.processText("the color of the center") {}
    #expect(americanResult == "the color of the center")
    try await americanWiring.store(americanResult, UUID(), .ordinary)
    _ = await americanWiring.deliver(americanResult, .ordinary)
    let americanMetrics = try #require(american.transcript?.metrics)
    #expect(americanMetrics.englishSpelling == nil)
    #expect(americanMetrics.spellingSwaps == nil)
  }

  @Test("chain order: filler removal runs BEFORE ITN")
  func itnRunsAfterFillerRemoval() async throws {
    let steps = makeSteps()
    steps.fillerRemoval.fillerRemovalEnabled = true
    let outcome = KernelFinalizationOutcome()
    let wiring = makeWiring(outcome: outcome, steps: steps)
    // The output "the code is 203" is order-INSENSITIVE — both orders reach it —
    // so it cannot prove the chain order. The real proof is the length ITN
    // recorded for its input: filler removal runs first and strips the leading
    // "um ", so ITN sees the 26-char cleaned text. If ITN ran before filler
    // removal it would see the 29-char raw ("um " still present) and lenBefore
    // would be 3 longer.
    let result = try await wiring.processText("um the code is two zero three") {}
    #expect(result == "the code is 203")
    #expect(outcome.itnLenBefore == "the code is two zero three".count)
  }

  @Test("per-session gate wire reads the engine LID capability, not an identity literal")
  func itnBackendCapabilityWired() async throws {
    let steps = makeSteps()
    let wiring = makeWiring(steps: steps)
    _ = try await wiring.processText("hello") {}
    // The Parakeet-class adapter does not support LID → the step's gate hint is
    // wired to false (run on English-or-unknown), sourced from
    // `adapter.capabilities.supportsLanguageDetection`.
    #expect(steps.inverseTextNormalization.backendSupportsLID == false)
  }

  @Test(
    "itn_floor_delivered is true whenever polish did not deliver a distinct result",
    arguments: [
      // (itnChanged, polished, raw, fellBack, expected)
      (false, String?.none, String?.some("203"), false, false),  // ITN didn't change → never
      (true, String?.none, String?.some("203"), false, true),  // disabled or too-short bypass → floor
      (true, String?.some("203"), String?.some("203"), true, true),  // rejected → floor
      (true, String?.some("203"), String?.some("203"), false, true),  // ran-but-identical (==) → floor
      (true, String?.some("Two oh three"), String?.some("203"), false, false),  // distinct polish → not floor
    ])
  func floorDeliveredLogic(
    itnChanged: Bool, polished: String?, raw: String?, fellBack: Bool, expected: Bool
  ) {
    #expect(
      KernelFinalizationWiring.itnFloorDelivered(
        itnChanged: itnChanged, polishedText: polished, rawText: raw,
        pipelineFellBackToRaw: fellBack) == expected)
  }

  // MARK: store

  @Test(
    "short dictation through the real chain persists no polish output and no provider stamp",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1022",
      "AI badge on short dictations AI never touched"
    )
  )
  func shortDictationStoresBypass() async throws {
    let outcome = KernelFinalizationOutcome()
    let saved = SavedTranscriptBox()
    let steps = makeSteps()
    // Polish ON (provider + mocked polisher) so the nil comes from the
    // too-short gate, not from the disabled-step path the other tests use.
    steps.llmPolish.setPolish(provider: .openAI)
    steps.llmPolish.llmModel = "gpt-4o-mini"
    steps.llmPolish.makePolisher = { _, _, _, _ in CannedPolisher() }
    let wiring = makeWiring(
      outcome: outcome, steps: steps, save: { t, _ in saved.transcript = t; return nil })

    let result = try await wiring.processText("Other apps") {}
    try await wiring.store(result, UUID(), .ordinary)

    // The unit-level proxy for "history row shows no AI badge" (#1022).
    let transcript = try #require(saved.transcript)
    #expect(transcript.text == "Other apps")
    #expect(transcript.polishedText == nil)
    #expect(transcript.llmProvider == nil)
    #expect(transcript.llmModel == nil)
  }

  @Test("store builds the Transcript from the side-channel and persists it")
  func storeBuildsAndSaves() async throws {
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "raw asr text"
    outcome.polishedText = "polished text"
    outcome.llmProvider = "openai"
    outcome.llmModel = "gpt-4o-mini"
    let saved = SavedTranscriptBox()
    let wiring = makeWiring(
      outcome: outcome, save: { transcript, _ in saved.transcript = transcript; return nil })

    let rowID = UUID()
    try await wiring.store("polished text", rowID, .ordinary)

    #expect(saved.transcript?.text == "raw asr text")
    // #3147: only a successful ORDINARY save is a receipt for a saved recording, bound to its row.
    #expect(outcome.permanentSaveRowID == rowID)
    #expect(saved.transcript?.polishedText == "polished text")
    #expect(saved.transcript?.backendType == .parakeet)
    #expect(saved.transcript?.llmProvider == "openai")
    #expect(outcome.transcript?.text == "raw asr text", "the driver reads the transcript here")
    // #1167: a clean save marks the outcome saved and clears any prior error.
    #expect(outcome.historySaved)
    #expect(outcome.historySaveError == nil)
    // #2087 control for the recovery case below: an ordinary dictation carries
    // no recovery stamp, so the row is permanent History with no clock on it.
    #expect(saved.transcript?.escapeRecoveredAt == nil)
  }

  /// #2087. The stamp is what makes a kept row a KEPT row.
  ///
  /// Everything a user sees about a held recovery is derived from
  /// `escapeRecoveredAt`: the Kept badge, the countdown, the read-time expiry,
  /// its exclusion from search and from their dictation count. Without it the
  /// take is written as ordinary permanent History — a dictation they cancelled,
  /// sitting in their list forever with nothing marking where it came from and
  /// no clock to remove it.
  ///
  /// The stamp is the moment of the KEYPRESS, carried on the disposition, not a
  /// fresh `Date()` read here: reading the clock at storage time would silently
  /// hand back the minutes a long transcription spent, which is exactly the part
  /// of the 24-hour promise most likely to matter on the takes people cancel.
  @Test("store stamps a kept recovery with the moment the user pressed cancel")
  func storeStampsAKeptRecovery() async throws {
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "kept text"
    let pressedAt = Date(timeIntervalSince1970: 1_700_000_000)
    let saved = SavedTranscriptBox()
    let wiring = makeWiring(
      outcome: outcome, save: { transcript, _ in saved.transcript = transcript; return nil })

    try await wiring.store("kept text", UUID(), .escapeRecovery(triggeredAt: pressedAt))
    // #3147: a held (pending) row never gets a saved recording, even after a later Keep.
    #expect(outcome.permanentSaveRowID == nil)

    #expect(
      saved.transcript?.escapeRecoveredAt == pressedAt,
      "the 24-hour window starts when the user pressed cancel, not when ASR finished")
  }

  @Test(
    "store absorbs a storage failure: records it on the outcome + telemetry, does NOT throw (#1167)",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1167",
      "a history-save throw must not abort delivery"
    )
  )
  func storeAbsorbsStorageFailure() async throws {
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "the delivered words"
    let telemetryState = KernelTelemetryState()
    let wiring = makeWiring(
      outcome: outcome,
      save: { _, _ in throw WiringTestError.storage },
      telemetryState: telemetryState)
    // Best-effort: the save throw is absorbed — `store` does NOT propagate it,
    // so the kernel proceeds to deliver instead of routing a terminal failure.
    outcome.permanentSaveRowID = UUID()  // a stale receipt from an earlier save
    try await wiring.store("the delivered words", UUID(), .ordinary)
    #expect(outcome.historySaved == false)
    // #3147: a failed save is no receipt, and clears any earlier one.
    #expect(outcome.permanentSaveRowID == nil)
    #expect(outcome.historySaveError != nil)
    // The transcript is set BEFORE the save attempt, so completion telemetry +
    // paste metrics populate and delivery proceeds with the polished text.
    #expect(outcome.transcript?.text == "the delivered words")
    // Mirrored onto the telemetry side-channel so the lifecycle sink withholds
    // the "transcript durably saved" success marker.
    #expect(telemetryState.historySaveFailed)
  }

  @Test("a measured failed commit keeps its error and records its timing on the take (#4930)")
  func measuredFailureKeepsErrorAndTiming() async throws {
    let outcome = KernelFinalizationOutcome()
    let timing = HistoryCommitTiming(queueMs: 9, commitMs: 4)
    let wiring = makeWiring(
      outcome: outcome,
      save: { _, _ in throw HistoryCommitFailure(underlying: WiringTestError.storage, timing: timing) })
    try await wiring.store("words", UUID(), .ordinary)
    #expect(outcome.historySaved == false)
    #expect(outcome.historySaveError as? WiringTestError == .storage)
    #expect(outcome.historyCommitTiming == timing)
  }

  // MARK: emoji-restore telemetry never leaks across dictations (#761)

  @Test(
    "emoji telemetry from a prior AFM dictation never rides a later non-emoji transcript (#761)")
  func emojiTelemetryClearsOnNonAFM() async throws {
    // The reused outcome carries a prior AFM dictation's stamped emoji counts.
    let outcome = KernelFinalizationOutcome()
    outcome.emojiRan = true
    outcome.emojiInInput = 2
    outcome.emojiDropped = 2
    outcome.emojiRestored = 2
    outcome.emojiLatencyMs = 0.1
    // This harness runs polish OFF → the dictation is non-AFM → the always-on
    // step clears its own `lastRun` → the wiring must RESET the stale outcome
    // rather than leave the prior counts attached to this transcript.
    let wiring = makeWiring(outcome: outcome)
    _ = try await wiring.processText("the code is two zero three") {}
    #expect(outcome.emojiRan == false)
    #expect(outcome.emojiInInput == nil)
    #expect(outcome.emojiDropped == nil)
    #expect(outcome.emojiRestored == nil)
    #expect(outcome.emojiLatencyMs == nil)
  }

  // MARK: deliver

  @Test("deliver pastes when auto-paste is on and the cascade delivered")
  func deliverPastes() async {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(context: context, deliverPaste: { _ in Self.deliveredResult })
    let outcome = await wiring.deliver("hello", .ordinary)
    #expect(outcome == .pasted)
    #expect(outcome.wroteNowhere == false, "#5582: a pasted dictation reached the person")
  }

  /// #2087. The kept take is HELD, not delivered, and the report must say so.
  ///
  /// `.clipboardOnly` is the wrong answer twice over: it is a lie about where
  /// the text went, and it can raise the clipboard-fallback overlay, which tells
  /// the user to press paste for something that was never put on their
  /// clipboard. Auto-paste is deliberately ON here — the point is that the
  /// disposition overrules it, so a fixture with paste off would pass whether or
  /// not the branch exists.
  @Test("deliver reports suppressed for an Escape Recovery, whatever auto-paste says")
  func deliverSuppressesAKeptRecovery() async {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(context: context, deliverPaste: { _ in Self.deliveredResult })

    let outcome = await wiring.deliver("hello", .escapeRecovery(triggeredAt: Date()))

    #expect(
      outcome == .suppressed,
      "the user pressed cancel: nothing is pasted and nothing touches the clipboard")
  }

  @Test("deliver reports clipboardOnly when the cascade fell back")
  func deliverClipboardFallback() async {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(context: context, deliverPaste: { _ in Self.clipboardResult })
    let outcome = await wiring.deliver("hello", .ordinary)
    #expect(outcome == .clipboardOnly)
    #expect(outcome.wroteNowhere == false, "#5582: a clipboard fallback still delivered the words")
  }

  @Test("deliver reports clipboardOnly for a copy-to-clipboard-only session")
  func deliverCopyOnly() async {
    // #2146: this test takes the copy-only branch, so it copies. It never said so
    // and never mentioned a clipboard, which is exactly why a name-based search
    // for the defect missed it — the fail-closed seam default found it on the
    // first run instead.
    let recorder = ClipboardRecorder()
    let context = KernelSessionContext()
    context.config = .testDefault(autoCopyToClipboard: true, autoPasteToActiveApp: false)
    let wiring = makeWiring(
      context: context,
      deliverPaste: { _ in Self.deliveredResult },
      copyToClipboard: { text, _ in recorder.record(text) })
    let outcome = await wiring.deliver("hello", .ordinary)
    #expect(outcome == .clipboardOnly, "no auto-paste => never .pasted")
    #expect(recorder.copies == ["hello"], "clipboardOnly must mean it actually copied")
  }

  /// #5331: a context whose take stopped on a record chord the gate already answered (`.none`:
  /// this gate has no listener). Nil and `.none` differ, so a read proves the join ran.
  private static func chordStopContext(_ config: DictationSessionConfig) async
    -> KernelSessionContext
  {
    let gate = ModifierReleaseGate(
      environment: .init(
        live: { _ in nil },
        post: { _, _, _ in Issue.record("a gate with no listener never posts a release") }))
    let press = ModifierReleaseGate.Press(
      role: .record, keyCode: 49, modifiers: [.control], pressTime: 1, releaseTime: 1.01,
      installation: 1)
    _ = await gate.clear(press)
    let context = KernelSessionContext()
    context.config = config
    context.stopToken = press.token
    context.chordModifierClear = ChordModifierClearRelay(gate: gate)
    return context
  }

  @Test("#5331: the dictation paste hands the cascade its stop press and keeps its receipt")
  func dictationPasteCarriesTheStopToken() async {
    let context = await Self.chordStopContext(.testDefault(autoPasteToActiveApp: true))
    let outcome = KernelFinalizationOutcome()
    outcome.transcript = Transcript(text: "hello", processingTime: 0, backendType: .parakeet)
    var carried: ModifierReleaseGate.StopToken?
    let wiring = makeWiring(
      outcome: outcome, context: context,
      deliverPaste: { request in
        carried = request.withoutClipboardRestore().stopToken
        var result = Self.deliveredResult
        result.chordModifierClear = .confirmed([.control])
        return result
      })
    #expect(await wiring.deliver("hello", .ordinary) == .pasted)
    #expect(carried == context.stopToken)
    #expect(outcome.chordModifierClear == .confirmed([.control]))
    #expect(outcome.transcript?.metrics?.pasteModifierClear == "confirmed")
    #expect(outcome.transcript?.metrics?.pasteCGEventFailure == nil, "the key route posted")
  }

  @Test("#5331: a key route refused by a held modifier reports its typed reason")
  func heldModifierReasonReachesTheMetrics() async {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let outcome = KernelFinalizationOutcome()
    outcome.transcript = Transcript(text: "hello", processingTime: 0, backendType: .parakeet)
    let wiring = makeWiring(
      outcome: outcome, context: context,
      deliverPaste: { _ in
        var result = Self.deliveredResult
        result.cgEventFailure = .modifiersHeld
        return result
      })
    _ = await wiring.deliver("hello", .ordinary)
    #expect(outcome.transcript?.metrics?.pasteCGEventFailure == "modifiers_held")
    #expect(outcome.transcript?.metrics?.pasteModifierClear == nil, "no chord stop")

    // A copy-only take on the same outcome never inherits that reason.
    context.config = .testDefault(
      autoCopyToClipboard: false, autoPasteToActiveApp: false, copyOnlyByPreference: true)
    outcome.transcript = Transcript(text: "again", processingTime: 0, backendType: .parakeet)
    let copyOnly = makeWiring(outcome: outcome, context: context, copyToClipboard: { _, _ in true })
    _ = await copyOnly.deliver("again", .ordinary)
    #expect(outcome.transcript?.metrics?.pasteTier == nil)
    #expect(outcome.transcript?.metrics?.pasteCGEventFailure == nil)
  }

  @Test("#5331: a copy-only take reads its stop's clear; a take without a chord stop reads none")
  func copyOnlyTakeReadsTheStopClear() async {
    let context = await Self.chordStopContext(
      .testDefault(
        autoCopyToClipboard: false, autoPasteToActiveApp: false, copyOnlyByPreference: true))
    let outcome = KernelFinalizationOutcome()
    outcome.transcript = Transcript(text: "hello", processingTime: 0, backendType: .parakeet)
    let wiring = makeWiring(
      outcome: outcome, context: context, copyToClipboard: { _, _ in true })
    _ = await wiring.deliver("hello", .ordinary)
    #expect(outcome.chordModifierClear == .some(.none))
    #expect(outcome.transcript?.metrics?.pasteModifierClear == "none")
    #expect(outcome.transcript?.metrics?.pasteCGEventFailure == nil)

    let plain = KernelSessionContext()
    plain.config = .testDefault(autoPasteToActiveApp: true)
    let plainOutcome = KernelFinalizationOutcome()
    _ = await makeWiring(outcome: plainOutcome, context: plain).deliver("hello", .ordinary)
    #expect(plainOutcome.chordModifierClear == nil)
  }

  @Test("intentional clipboard delivery writes once without attempting paste", arguments: [true, false])
  func intentionalClipboardDelivery(copied: Bool) async {
    let text = "The final dictated words."
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoCopyToClipboard: false, autoPasteToActiveApp: false, copyOnlyByPreference: true,
      restoreClipboardAfterPaste: true, keepDictationsOutOfClipboardHistory: true)
    let outcome = KernelFinalizationOutcome()
    outcome.transcript = Transcript(text: text, processingTime: 0, backendType: .parakeet)
    let recorder = ClipboardRecorder()
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      deliverPaste: { _ in
        Issue.record("intentional clipboard delivery must not call paste")
        return Self.deliveredResult
      },
      copyToClipboard: { written, kind in
        guard case .keptHidden = kind else {
          Issue.record("the requested kept copy must carry the clipboard history marker")
          return false
        }
        _ = recorder.record(written)
        return copied
      })

    let result = await wiring.deliver(text, .ordinary)

    #expect(result == .intentionalClipboard(copied: copied))
    #expect(result.wroteNowhere == !copied, "#5582: a failed copy is not a dictation that counts")
    #expect(recorder.copies == [text])
    #expect(outcome.transcript?.metrics?.pasteTier == nil)
    #expect(outcome.transcript?.metrics?.pasteLatencyMs == nil)
    #expect(
      outcome.transcript?.metrics?.deliveryOutcome == (copied ? "automatic_paste_disabled" : nil))
  }

  /// #2639. A multi-line snippet is DELIVERED, not diverted to the clipboard.
  ///
  /// The removed #628 guard sent any snippet-bearing payload containing a newline straight to
  /// `copyToClipboard` without calling the cascade at all, so nothing appeared at the caret and
  /// the user had to press Cmd+V by hand. Founder decision 2026-09-03: a user who saved a
  /// multi-line snippet asked for a multi-line snippet.
  ///
  /// The fixture is deliberately the exact state the old branch keyed on — auto-paste ON and
  /// `snippetExpansionFired` TRUE — because a fixture missing either one passes whether or not
  /// the branch is still there, and would pin nothing.
  ///
  /// Both assertions are required for the same reason. "Outcome is `.pasted`" alone does not
  /// prove the newline survived, and "the clipboard is untouched" alone does not prove the
  /// cascade ever ran. The pair is what the promise actually is.
  @Test("#2639 a multi-line snippet reaches the paste cascade with its line breaks intact")
  func multiLineSnippetIsDeliveredNotDivertedToTheClipboard() async {
    let recorder = ClipboardRecorder()
    let requests = PasteRequestRecorder()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    context.snippetExpansionFired = true

    let signature = "Thanks,\nSaurabh\nEnvious Labs"
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        requests.record(request.legacyText)
        return Self.deliveredResult
      },
      copyToClipboard: { text, _ in recorder.record(text) })

    let outcome = await wiring.deliver(signature, .ordinary)

    #expect(outcome == .pasted)
    #expect(requests.legacyTexts.count == 1, "the cascade is called exactly once")

    // Asserted EXACTLY, trailing space included, and the earlier draft of this test trimmed
    // it away — which is the whole reason to pin it. For a language written with spaces
    // `CursorInsertionRepair.legacyPayload` is `text.hasSuffix(" ") ? text : text + " "`, so
    // every such delivered payload gains a space it did not have (#3876 exempts only the
    // languages written without spaces). That is shared behaviour, not snippet behaviour: single-line snippets
    // have always carried it. What CHANGED here is that a multi-line snippet used to bypass
    // the cascade and reach the clipboard byte-exact, and now takes the same path as
    // everything else, so it gains the space too. A snippet ending in a newline therefore
    // ends "\n ", a line holding one space — visible in a code block. #2643 owns whether
    // snippets should be exempt from the trailing space; that is a product question about
    // ALL snippets, not something to special-case here.
    //
    // Pinned rather than trimmed so the day somebody changes this, they change it on purpose
    // and see this test. A trim would have let the delivered bytes drift silently, which is
    // exactly what it did before Codex named it.
    #expect(
      requests.legacyTexts == [signature + " "],
      "the cascade receives the snippet's line breaks intact, plus the shared trailing space")

    #expect(
      recorder.copies.isEmpty,
      "nothing may be diverted to the clipboard behind the cascade's back")
  }

  @Test(
    "#3876 a locked Japanese take reaches the cascade with no trailing space",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/3876", "stray space after CJK"))
  func lockedJapaneseTakeHasNoTrailingSpace() async {
    let requests = PasteRequestRecorder()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, languageMode: .locked("ja"))
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        requests.record(request.legacyText)
        return Self.deliveredResult
      },
      copyToClipboard: { _, _ in true })

    let outcome = await wiring.deliver("今日は晴れです。", .ordinary)

    #expect(outcome == .pasted)
    #expect(requests.legacyTexts == ["今日は晴れです。"])
  }

  // MARK: - #3876 the language for the deadline's payload

  static let japanese = DictationLanguageResolver.Resolution(
    language: "ja", learnLanguage: "ja", source: .dictation, confidenceBucket: .ge90)
  static let abstained = DictationLanguageResolver.Resolution(
    language: nil, learnLanguage: nil, source: .none, confidenceBucket: .none)

  @Test("#3876 a resolution the gate froze wins, including its nil language")
  func deadlineLanguagePrefersTheFrozenResolution() {
    let resolved = LanguageRepairDeadlineGate()
    #expect(resolved.beginRepair(Self.japanese))
    #expect(
      KernelFinalizationWiring.deadlineFallbackLanguage(
        frozen: resolved.timeOut(), lockedLanguageCode: "en", engineDetectsLanguage: true,
        engineReportedLanguage: "de") == "ja")

    let abstained = LanguageRepairDeadlineGate()
    #expect(abstained.beginRepair(Self.abstained))
    #expect(
      KernelFinalizationWiring.deadlineFallbackLanguage(
        frozen: abstained.timeOut(), lockedLanguageCode: "ja", engineDetectsLanguage: true,
        engineReportedLanguage: "zh") == nil,
      "the resolver abstained; nil keeps the spaced payload")
  }

  @Test("#3876 before any resolution: the lock, then a detecting engine, else nil")
  func deadlineLanguageBeforeResolution() {
    func language(
      locked: String?, detects: Bool, reported: String?
    ) -> String? {
      // A gate that timed out before the language stage finished froze no resolution.
      let snapshot = LanguageRepairDeadlineGate().timeOut()
      return KernelFinalizationWiring.deadlineFallbackLanguage(
        frozen: snapshot, lockedLanguageCode: locked, engineDetectsLanguage: detects,
        engineReportedLanguage: reported)
    }
    #expect(language(locked: "ja", detects: true, reported: "en") == "ja")
    #expect(language(locked: "", detects: true, reported: "zh") == "zh")
    #expect(language(locked: nil, detects: true, reported: "th") == "th")
    #expect(
      language(locked: nil, detects: false, reported: "ja") == nil,
      "an engine that does not detect languages stamps one anyway; it is not evidence")
    #expect(language(locked: nil, detects: true, reported: "") == nil)
    #expect(language(locked: nil, detects: true, reported: nil) == nil)
    #expect(
      KernelFinalizationWiring.deadlineFallbackLanguage(
        frozen: nil, lockedLanguageCode: "ja", engineDetectsLanguage: false,
        engineReportedLanguage: nil) == "ja",
      "no snapshot at all behaves the same as one with no resolution")
  }

  @Test("#1921 A clipboard-only delivery cannot inherit the previous session's language fields")
  func clipboardOnlyDeliveryClearsStaleLanguageFields() async {
    // `outcome` is SHARED and reused across sessions, and everything describing
    // the insertion repair is written inside the auto-paste branch. So a
    // clipboard-only delivery skips those assignments entirely.
    //
    // Without a default written at the top of `deliver`, this session would
    // report the PREVIOUS dictation's language decision as if it were its own —
    // stale telemetry that is indistinguishable from a real reading in the
    // field, which is the worst kind. Found by chunk review; the first version
    // of the production comment claimed these were "written on EVERY path".
    let outcome = KernelFinalizationOutcome()
    outcome.languageResolutionSource = "dictation"
    outcome.languageConfidenceBucket = "ge90"

    let context = KernelSessionContext()
    context.config = .testDefault(autoCopyToClipboard: true, autoPasteToActiveApp: false)
    // #2146: copy-only, so it copies — incidental to what this test asserts, but
    // it must be absorbed rather than reach the developer's real clipboard.
    let wiring = makeWiring(
      outcome: outcome, context: context, deliverPaste: { _ in Self.deliveredResult },
      copyToClipboard: { _, _ in true })

    _ = await wiring.deliver("hello", .ordinary)

    #expect(
      outcome.languageResolutionSource == nil,
      "a clipboard-only session never reaches the resolver, so nothing was MEASURED")
    #expect(
      outcome.languageConfidenceBucket == nil,
      "nil means no attempt; \"none\" would claim an attempt that produced no answer")
  }

  // MARK: - Contracts migrated to the live finalization wiring
  //
  // The retired test-only seam was never constructed by shipped code, so its
  // contract tests proved nothing about production. Each still-valid contract
  // now runs against the live wiring, where a regression in the real delivery
  // path actually fails.

  @Test("A provider failure preserves the source text and details",
        arguments: [nil, .english, .german] as [DictationTranslationTarget?])
  func limbFailurePreservesRawTextAndSavesOnce(target: DictationTranslationTarget?) async throws {
    // A polish throw is the realistic limb failure; the chain surfaces it and
    // the heart path still delivers the raw words.
    let outcome = KernelFinalizationOutcome()
    let saves = SaveCountBox()
    let context = KernelSessionContext()
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    let provider: LLMProvider = target == nil ? .openAI : .claude
    polish.setPolish(provider: provider)
    // #4353 D2: the step has no implicit model; a cloud step without one is a bypass.
    polish.llmModel = target == nil ? "gpt-4o-mini" : "claude-haiku-4-5"
    if let target {
      context.config = .testDefault(languageMode: .locked("en"), translationTarget: target)
    }
    polish.makePolisher = { _, _, _, _ in ThrowingPolisher() }
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      steps: makeSteps(polish: polish),
      save: { transcript, _ in
        saves.count += 1
        saves.last = transcript
        return nil
      })

    // 4+ words: production's `LLMPolishStep` skips polish at 3 words or fewer
    // (`minWordsForPolish`), so a shorter input would never reach the polisher
    // and the limb could not fail at all.
    let text = try await wiring.processText("hello world this is a test") {}
    try await wiring.store(text, UUID(), .ordinary)

    #expect(text == "hello world this is a test", "raw ASR text survives a limb failure")
    #expect(outcome.polishedText == nil)
    let notice = try #require(outcome.polishNotice)
    #expect(notice.isTranslationFailure == (target == .german))
    #expect(notice.text.isEmpty == false)
    #expect(notice.text != PolishNotice.translationFailureText, "Provider details stay available")
    #expect(saves.count == 1)
    #expect(saves.last?.text == "hello world this is a test")
  }

  // #5005 §3.7: the frozen take target decides, not what Ollama admitted. A Record and translate
  // take on a local model was asked to translate and returned untranslated text, so it warns.
  @Test("An Ollama polish failure on a translate take is a failed translation, local or hosted",
        arguments: [false, true])
  func ollamaFailureIsTranslationFailureLocalOrHosted(remote: Bool) async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(
      languageMode: .locked("en"), translationTarget: try #require(
        DictationTranslationTarget(rawValue: "es")))
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .ollama)
    polish.llmModel = remote ? "gpt-oss:20b-cloud" : "llama3.2:3b"
    polish.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: remote, thinks: false))
    }
    polish.makePolisher = { _, _, _, _ in ThrowingPolisher() }
    let wiring = makeWiring(outcome: outcome, context: context, steps: makeSteps(polish: polish))

    let text = try await wiring.processText("hello world this is a test") {}

    #expect(text == "hello world this is a test")
    let notice = try #require(outcome.polishNotice)
    #expect(notice.leadIn == .failed)
    #expect(notice.isTranslationFailure)
    #expect(notice.text != PolishNotice.translationFailureText, "Provider details stay available")
  }

  @Test("A local Ollama translate take polishes in the spoken language and warns once")
  func localOllamaTranslateTakeWarns() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(
      languageMode: .locked("en"), translationTarget: try #require(
        DictationTranslationTarget(rawValue: "es")))
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .ollama)
    polish.llmModel = "llama3.2:3b"
    polish.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: false, thinks: false))
    }
    polish.makePolisher = { _, _, _, _ in CannedPolisher(output: "Hello world, this is a test.") }
    let wiring = makeWiring(outcome: outcome, context: context, steps: makeSteps(polish: polish))

    _ = try await wiring.processText("hello world this is a test") {}

    #expect(outcome.polishedText == "Hello world, this is a test.")
    #expect(outcome.acceptedTranslationTarget == nil)
    let notice = try #require(outcome.polishNotice)
    #expect(notice.isTranslationFailure)
    #expect(notice.text == "Couldn’t translate. Your original-language text was kept.")
  }

  @Test("A translation that drops a snippet delivers the prepared source exactly once")
  func translationThatDropsSnippetKeepsSource() async throws {
    let outcome = KernelFinalizationOutcome()
    let requests = PasteRequestRecorder()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, languageMode: .locked("en"), llmProvider: .claude,
      llmModel: "claude-haiku-4-5", translationTarget: .german)
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .claude)
    polish.llmModel = "claude-haiku-4-5"
    polish.makePolisher = { _, _, _, _ in
      CannedPolisher(
        output: "Der Code lautet 203, und du kannst ihn heute per E-Mail schicken.",
        expectedInstruction: "Translate this dictation into German.")
    }
    let steps = makeSteps(polish: polish)
    steps.snippetExpansion.snippetVocabulary = SnippetVocabulary(
      snippets: [Snippet(trigger: "my email address", expansion: "sam@example.com")],
      keyword: SnippetVocabulary.defaultKeyword, generation: 1)
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: steps,
      deliverPaste: { request in
        requests.record(request.legacyText)
        return Self.deliveredResult
      })

    let text = try await wiring.processText(
      "the code is two zero three and you can email it to backslash my email address today") {}
    try await wiring.store(text, UUID(), .ordinary)
    let delivery = await wiring.deliver(text, .ordinary)

    let original = "the code is 203 and you can email it to sam@example.com today"
    #expect(outcome.polishFallbackReason == SnippetFinalizer.sentinelLossReason)
    #expect(outcome.polishNotice?.text == "Couldn’t translate. Your original-language text was kept.")
    #expect(outcome.polishNotice?.isTranslationFailure == true)
    #expect(outcome.transcript?.text == original)
    #expect(outcome.transcript?.polishedText == nil)
    #expect(delivery == .pasted)
    #expect(requests.legacyTexts == [original + " "])
  }

  // MARK: #5005 §3.7 one translation outcome, decided from the take's frozen target

  /// How a Record and translate take ends with untranslated text. Each is admitted (the take
  /// froze German) but the selected route cannot or did not deliver a translation.
  enum UntranslatedEnd: String, CaseIterable, CustomTestStringConvertible {
    case polishOff, appleSpokenLanguage, appleFrameworkUnavailable, hostedOllamaTimeoutBeforeAdmission
    case missingCredentials, noCloudModelSkip, rejectedReply, whitespaceReply
    case localOllama, validatorEcho, snippetLoss
    var testDescription: String { rawValue }
  }

  /// The dictation each end speaks; `snippetLoss` says a snippet trigger the reply then drops.
  private static func untranslatedInput(_ end: UntranslatedEnd) -> String {
    end == .snippetLoss
      ? "the code is two zero three and you can email it to backslash my email address today"
      : "hello world this is a test"
  }

  private func runUntranslatedTake(
    _ end: UntranslatedEnd, outcome: KernelFinalizationOutcome
  ) async throws -> String {
    let context = KernelSessionContext()
    context.config = .testDefault(languageMode: .locked("en"), translationTarget: .german)
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    var runner: TextProcessingRunner?
    let steps = makeSteps(polish: polish)
    switch end {
    case .polishOff:
      break
    case .appleSpokenLanguage, .appleFrameworkUnavailable:
      polish.setPolish(provider: .appleIntelligence)
      polish.llmModel = "apple-intelligence"
      polish.appleDeadlineExecutor = { _, operation in await operation() }
      polish.makePolisher = { _, _, _, _ in
        end == .appleSpokenLanguage
          ? CannedPolisher(output: "Hello world, this is a test.") as any TranscriptPolisher
          : ErrorPolisher(error: LLMError.frameworkUnavailable("pre-26"))
      }
    case .hostedOllamaTimeoutBeforeAdmission:
      polish.setPolish(provider: .ollama)
      polish.llmModel = "gpt-oss:20b-cloud"
      polish.ollamaReadinessProbe = { _ in
        .ready(facts: OllamaModelFacts(isRemote: true, thinks: false))
      }
      polish.makePolisher = { _, _, _, _ in CannedPolisher(output: "Hallo Welt, das ist ein Test.") }
      // Only the polish step's 15 s budget times out, before the step runs at all.
      runner = TextProcessingRunner(timeoutExecutor: { seconds, operation in
        if (15..<16).contains(seconds) { throw TimeoutError(seconds: seconds) }
        return try await operation()
      })
    case .missingCredentials, .noCloudModelSkip, .rejectedReply, .whitespaceReply:
      polish.setPolish(provider: .claude)
      polish.llmModel = end == .noCloudModelSkip ? "" : "claude-haiku-4-5"
      polish.makePolisher = { _, _, _, _ in
        end == .missingCredentials
          ? ErrorPolisher(error: LLMError.classified(.apiKeyMissing)) as any TranscriptPolisher
          : CannedPolisher(output: end == .whitespaceReply ? "  \n " : "")
      }
    case .localOllama:
      // Admitted with German frozen, then dropped at the step: a local model cannot translate.
      polish.setPolish(provider: .ollama)
      polish.llmModel = "llama3.2:3b"
      polish.ollamaReadinessProbe = { _ in
        .ready(facts: OllamaModelFacts(isRemote: false, thinks: false))
      }
      polish.makePolisher = { _, _, _, _ in CannedPolisher(output: "Hello world, this is a test.") }
    case .validatorEcho:
      // The model returns the source unchanged: the validator's `translation_echo` guard.
      polish.setPolish(provider: .claude)
      polish.llmModel = "claude-haiku-4-5"
      polish.makePolisher = { _, _, _, _ in CannedPolisher(output: "hello world this is a test") }
    case .snippetLoss:
      // A German reply that drops the snippet's sentinel: `SnippetFinalizer` restores the source.
      context.config = .testDefault(
        autoPasteToActiveApp: true, languageMode: .locked("en"), llmProvider: .claude,
        llmModel: "claude-haiku-4-5", translationTarget: .german)
      polish.setPolish(provider: .claude)
      polish.llmModel = "claude-haiku-4-5"
      polish.makePolisher = { _, _, _, _ in
        CannedPolisher(output: "Der Code lautet 203, und du kannst ihn heute per E-Mail schicken.")
      }
      steps.snippetExpansion.snippetVocabulary = SnippetVocabulary(
        snippets: [Snippet(trigger: "my email address", expansion: "sam@example.com")],
        keyword: SnippetVocabulary.defaultKeyword, generation: 1)
    }
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: steps, textProcessingRunner: runner)
    return try await wiring.processText(Self.untranslatedInput(end)) {}
  }

  @Test("A translate take that ends untranslated warns once and keeps provider details",
        arguments: UntranslatedEnd.allCases)
  func untranslatedTranslateTakeWarns(end: UntranslatedEnd) async throws {
    let outcome = KernelFinalizationOutcome()

    let text = try await runUntranslatedTake(end, outcome: outcome)

    #expect(outcome.acceptedTranslationTarget == nil)
    let notice = try #require(outcome.polishNotice)
    #expect(notice.isTranslationFailure)
    switch end {
    case .polishOff, .appleFrameworkUnavailable, .rejectedReply, .whitespaceReply, .validatorEcho:
      // No provider sentence to keep: the translation sentence is the notice.
      #expect(notice.leadIn == .failed)
      #expect(notice.text == "Couldn’t translate. Your original-language text was kept.")
      #expect(text == "hello world this is a test", "the original-language text is delivered")
      if end == .validatorEcho { #expect(outcome.polishValidatorGuard == "translation_echo") }
      // #5005: exactly the created notice the planner treats as no notice on Escape Recovery
      // (`EscapeRecoveryPlanRoutingTests.createdTranslationNoticeEqualsNoNoticeOnRecovery`).
      // `rejectedReply` is empty output, `whitespaceReply` whitespace only, `validatorEcho` the
      // echoed source.
      #expect(notice == .untranslatedOnly)
    case .snippetLoss:
      #expect(outcome.polishFallbackReason == SnippetFinalizer.sentinelLossReason)
      #expect(notice.leadIn == .failed)
      #expect(notice.text == "Couldn’t translate. Your original-language text was kept.")
      #expect(
        text == "the code is 203 and you can email it to sam@example.com today",
        "the prepared source, snippet expanded, is delivered")
    case .localOllama:
      #expect(notice.text == "Couldn’t translate. Your original-language text was kept.")
      #expect(text == "Hello world, this is a test.", "ordinary polish in the spoken language")
    case .appleSpokenLanguage:
      #expect(notice.text == "Couldn’t translate. Your original-language text was kept.")
      #expect(text == "Hello world, this is a test.", "ordinary polish in the spoken language")
    case .hostedOllamaTimeoutBeforeAdmission, .noCloudModelSkip:
      // A skipped-tone provider notice keeps its tone and words and still carries the fact.
      #expect(notice.leadIn == .skipped)
      #expect(notice.text != PolishNotice.translationFailureText)
    case .missingCredentials:
      #expect(notice.text != PolishNotice.translationFailureText, "Provider details stay available")
    }
  }

  enum TranslatedOrExempt: String, CaseIterable, CustomTestStringConvertible {
    case accepted, sameLanguage, shortBypass, ordinaryTakeWithFailure
    var testDescription: String { rawValue }
  }

  @Test("No translation warning for an accepted reply, a same-language target, a short take or an ordinary take",
        arguments: TranslatedOrExempt.allCases)
  func translatedOrExemptTakeDoesNotWarn(end: TranslatedOrExempt) async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    let target: DictationTranslationTarget? =
      switch end {
      case .accepted, .shortBypass: .german
      case .sameLanguage: .english
      case .ordinaryTakeWithFailure: nil
      }
    context.config = .testDefault(languageMode: .locked("en"), translationTarget: target)
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .claude)
    polish.llmModel = "claude-haiku-4-5"
    polish.makePolisher = { _, _, _, _ in
      switch end {
      case .accepted:
        CannedPolisher(
          output: "Hallo Welt, das ist ein Test.",
          expectedInstruction: "Translate this dictation into German.") as any TranscriptPolisher
      case .sameLanguage, .shortBypass:
        CannedPolisher(output: "Hello world, this is a test.")
      case .ordinaryTakeWithFailure:
        ThrowingPolisher()
      }
    }
    let wiring = makeWiring(outcome: outcome, context: context, steps: makeSteps(polish: polish))

    _ = try await wiring.processText(end == .shortBypass ? "hello there" : "hello world this is a test") {}

    #expect(outcome.polishNotice?.isTranslationFailure != true)
    switch end {
    case .accepted:
      #expect(outcome.acceptedTranslationTarget == .german)
      #expect(outcome.polishNotice == nil)
    case .sameLanguage, .shortBypass:
      #expect(outcome.polishNotice == nil)
    case .ordinaryTakeWithFailure:
      // The normal key's polish failure keeps exactly its existing notice.
      #expect(outcome.polishNotice?.leadIn == .failed)
    }
  }

  // MARK: #1914 remoteness carrier, through the real wiring

  /// Drives the actual `processText` → `store` → `deliver` path with an injected
  /// Ollama readiness answer and a canned polisher, then reads BOTH ends of the
  /// transfer: the outcome carrier and the persisted `ExecutionMetrics`. Neither
  /// copy is re-created in test code, so deleting either assignment in
  /// `KernelFinalizationWiring` fails this rather than passing on a parallel path.
  private func runOllamaPolish(
    facts: OllamaModelFacts,
    outcome: KernelFinalizationOutcome
  ) async throws {
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .ollama)
    polish.llmModel = "some-unknown-model:7b"
    polish.ollamaReadinessProbe = { _ in .ready(facts: facts) }
    polish.makePolisher = { _, _, _, _ in CannedPolisher() }
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: makeSteps(polish: polish))

    let text = try await wiring.processText("hello world this is a test") {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)
  }

  @Test(
    "a completed Ollama polish carries remoteness from context to persisted metrics",
    arguments: [true, false])
  func remotenessReachesPersistedMetrics(remote: Bool) async throws {
    let outcome = KernelFinalizationOutcome()

    try await runOllamaPolish(
      facts: OllamaModelFacts(isRemote: remote, thinks: false), outcome: outcome)

    #expect(outcome.polishRanRemote == remote)
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishRanRemote == remote)
  }

  /// The nil arm through the same real path. A cloud polish leaves the carrier
  /// empty at every stage, so nothing downstream has to filter it out.
  @Test("a completed cloud polish leaves remoteness nil in outcome and metrics")
  func cloudPolishLeavesRemotenessNil() async throws {
    let outcome = KernelFinalizationOutcome()
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .openAI)
    polish.llmModel = "gpt-4o-mini"
    polish.makePolisher = { _, _, _, _ in CannedPolisher() }
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: makeSteps(polish: polish))

    let text = try await wiring.processText("hello world this is a test") {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)

    #expect(outcome.polishedText != nil, "the polish really did complete")
    #expect(outcome.polishRanRemote == nil)
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishRanRemote == nil)
  }

  /// Drives a remote-ready failure through the real wiring. The runner retains
  /// its pre-step context when `process` throws, and the wiring persists that
  /// context, so both the outcome and metrics must keep remoteness nil.
  ///
  /// The probe returns facts with `isRemote == true`, proving readiness completed
  /// before the failure. This test freezes the failed-path result; the successful
  /// carrier links are pinned by the completed-polish mutation controls.
  @Test("a FAILED remote polish leaves remoteness nil in outcome and metrics")
  func failedPolishLeavesRemotenessNil() async throws {
    let outcome = KernelFinalizationOutcome()
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .ollama)
    polish.llmModel = "gpt-oss:20b-cloud"
    polish.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: true, thinks: false))
    }
    polish.makePolisher = { _, _, _, _ in ThrowingPolisher() }
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: makeSteps(polish: polish))

    let text = try await wiring.processText("hello world this is a test") {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)

    #expect(outcome.polishError != nil, "the polish really did fail")
    #expect(outcome.polishRanRemote == nil)
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishRanRemote == nil)
  }

  /// #1358's empty-output recovery turns a completed generation into a skip.
  /// A canned polisher returns empty without throwing so this test reaches that
  /// finalization branch directly and verifies its remoteness clear.
  @Test("an empty remote polish becomes a skip and drops remoteness")
  func emptyRemotePolishDropsRemoteness() async throws {
    let outcome = KernelFinalizationOutcome()
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .ollama)
    polish.llmModel = "deepseek-v4-flash:latest"
    polish.ollamaReadinessProbe = { _ in
      .ready(facts: OllamaModelFacts(isRemote: true, thinks: false))
    }
    polish.makePolisher = { _, _, _, _ in EmptyPolisher() }

    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: makeSteps(polish: polish))

    let input = "please clean up this sentence now"
    let text = try await wiring.processText(input) {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)

    #expect(text == input)
    #expect(outcome.llmProvider == LLMProvider.ollama.rawValue)
    #expect(outcome.polishedText == nil)
    #expect(outcome.polishFallbackReason == "empty_output_floor")
    #expect(outcome.polishRanRemote == nil)
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishRanRemote == nil)
  }

  @Test("whitespace-only chain output reaches the kernel's empty guard unchanged")
  func whitespaceOnlyOutputIsNotGuardedAtThisLayer() async throws {
    // The deleted seam threw `.emptyAfterProcessing` here. In production that
    // guard lives one layer up, in `RecordingSessionKernel` (the
    // `processed.trimmingCharacters(...).isEmpty` check that finishes
    // `.noSpeech(.emptyAfterProcessing)` BEFORE store or deliver runs). This
    // pins the wiring's half of that contract: it passes the text through
    // without inventing an error type. The terminal mapping itself is covered by
    // KernelLifecycleTelemetrySinkTests and TerminalNoticeReasonMappingTests.
    let saves = SaveCountBox()
    let wiring = makeWiring(save: { _, _ in saves.count += 1; return nil })

    let text = try await wiring.processText("   \n\t  ") {}

    #expect(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    #expect(saves.count == 0, "the wiring does not save on its own; the kernel gates first")
  }

  @Test(
    "a storage failure is absorbed and delivery still runs exactly once with the legacy payload")
  func storageFailureStillDeliversExactlyOnce() async throws {
    // REPLACES two obsolete contracts from the dead seam:
    // `storeThrowWrapsAsStorageFailed` (a typed .storageFailed wrap) and
    // `storeFailureShortCircuitsPaste` (store failure aborted the paste).
    // Production reversed the second one deliberately in #1167: storage is
    // best-effort and MUST NOT cost the user their delivery. Proven end to end
    // here — store then deliver — rather than as two isolated tests.
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "hello world"
    let telemetryState = KernelTelemetryState()
    let saveAttempts = SaveCountBox()
    let delivered = DeliveredPayloadBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      save: { _, _ in
        saveAttempts.count += 1
        throw WiringTestError.storage
      },
      deliverPaste: { request in
        delivered.payloads.append(request.legacyText)
        return Self.deliveredResult
      },
      telemetryState: telemetryState)

    try await wiring.store("hello world", UUID(), .ordinary)
    let deliveryOutcome = await wiring.deliver("hello world", .ordinary)

    #expect(saveAttempts.count == 1, "the save was attempted exactly once")
    #expect(outcome.historySaved == false)
    #expect(outcome.historySaveError != nil)
    #expect(telemetryState.historySaveFailed, "the lifecycle sink must see the degraded save")
    #expect(outcome.transcript?.text == "hello world", "the side-channel survives for delivery")
    #expect(deliveryOutcome == .pasted)
    #expect(
      delivered.payloads == ["hello world "],
      "delivery runs exactly once, with the legacy trailing space appended exactly once")
  }

  @Test("#4930: a save answering after a newer take began never writes that take's save fields")
  func lateSaveAnswerIsIgnoredForANewerTake() async throws {
    for (shouldThrow, rotateTakeID) in [(false, true), (true, true), (false, false)] {
      let outcome = KernelFinalizationOutcome()
      outcome.rawText = "hello world"
      let telemetryState = KernelTelemetryState()
      telemetryState.takeID = "TAKE-A"
      let (held, release) = AsyncStream.makeStream(of: Void.self)
      let saving = BoundedWait.Signal()
      let oldID = UUID()
      let publication = FinishedTakePublication(
        rowID: oldID, pending: false, token: 99,
        timing: HistoryCommitTiming(queueMs: 1, commitMs: 2))
      let wiring = makeWiring(
        outcome: outcome,
        save: { _, _ in
          saving.fire()
          for await _ in held { break }
          if shouldThrow {
            throw HistoryCommitFailure(
              underlying: WiringTestError.storage, timing: HistoryCommitTiming(queueMs: 3, commitMs: 4))
          }
          return publication
        },
        telemetryState: telemetryState)

      let storing = Task { try await wiring.store("hello world", oldID, .ordinary) }
      defer { release.finish() }
      try await BoundedWait.until(saving)
      if rotateTakeID { telemetryState.takeID = "TAKE-B" }
      if !rotateTakeID {
        outcome.transcript = Transcript(text: "newer", backendType: .parakeet)
      }
      outcome.historySaved = shouldThrow
      outcome.historySaveError = shouldThrow ? nil : WiringTestError.storage
      outcome.historyPublication = nil
      outcome.historyCommitTiming = nil
      outcome.permanentSaveRowID = nil
      telemetryState.historySaveFailed = false
      release.finish()
      try await BoundedWait.result(of: storing, onExpiry: { release.finish() }).get()

      #expect(
        outcome.historySaved == shouldThrow,
        "shouldThrow=\(shouldThrow), rotateTakeID=\(rotateTakeID): late save overwrote historySaved")
      #expect((outcome.historySaveError == nil) == shouldThrow)
      #expect(outcome.historyPublication == nil)
      #expect(outcome.historyCommitTiming == nil)
      #expect(outcome.permanentSaveRowID == nil)
      #expect(!telemetryState.historySaveFailed)
    }
  }

  @Test("#4930: a saved take keeps the publication its History commit answered")
  func savedTakeKeepsItsPublication() async throws {
    let outcome = KernelFinalizationOutcome()
    let id = UUID()
    let publication = FinishedTakePublication(rowID: id, pending: false, token: 7)
    try await makeWiring(outcome: outcome, save: { _, _ in publication }).store("hi", id, .ordinary)
    #expect(outcome.historyPublication == publication && outcome.permanentSaveRowID == id)
  }

  /// Holds the session WEAKLY, so only the wiring can be what keeps it alive.
  @MainActor private final class WeakSession { weak var session: PasteArrivalCapture? }

  @Test(
    "#3106: the wiring alone keeps a committed arrival session alive through its whole shadow, off the delivery path, with this take's id",
    .timeLimit(.minutes(1)))
  func arrivalSessionOutlivesDelivery() async throws {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let telemetryState = KernelTelemetryState()
    telemetryState.takeID = "TAKE-42"
    let ax = PastedRegionFakeAX()
    ax.focusedByApplication[42] = .element(PastedRegionFakeAX.field(42))
    ax.focused[42] = .element(PastedRegionFakeAX.field(42))
    ax.reads = [.text("Hello")]
    ax.selectedRange = .range(location: 5, length: 0)
    let clock = PastedRegionFakeScheduler()
    let (lines, sink) = AsyncStream<String>.makeStream()
    var requestTakeID: String??
    let holder = WeakSession()
    let finalization = KernelFinalizationOutcome()
    let wiring = makeWiring(
      outcome: finalization,
      context: context,
      deliverPaste: { request in
        requestTakeID = .some(request.takeID)
        let prepared = PasteArrivalCapture.prepare(
          .init(
            tier: .cgEvent, pid: 42, takeID: request.takeID, bundleID: "com.apple.TextEdit",
            payload: request.legacyText),
          capturedTarget: PastedRegionFakeAX.field(42), restoringCapturedTimeoutTo: 0, ax: ax,
          scheduler: clock, patience: nil, report: { _ in }, log: { sink.yield($0) })
        prepared?.commit()
        holder.session = prepared
        var result = Self.deliveredResult
        result.arrivalCapture = prepared
        return result
      },
      telemetryState: telemetryState)

    let outcome = await wiring.deliver("hello world", .ordinary)
    #expect(outcome == .pasted)
    #expect(requestTakeID == .some("TAKE-42"), "snapshotted before the delivery awaited")
    // The recorded paste result also holds the session; drop it so only the owner task can.
    finalization.pasteResult = nil
    // Delivery returned without waiting for the decision; the cascade result and the delivery
    // closure are gone, and the test holds the session only weakly: the wiring's owner holds it.
    #expect(holder.session?.context.takeID == "TAKE-42")
    #expect(holder.session?.phase == .watching)
    #expect(holder.session?.landing == nil)

    telemetryState.takeID = "TAKE-43"  // the next take starts; this session keeps its own id
    // A potential miss: decided at 300 ms, then watched to the 2.5 s cap (#4426); its timers hold it weakly.
    clock.advance(ms: 2_500)
    var iterator = lines.makeAsyncIterator()
    let line = try #require(await iterator.next())
    #expect(
      line.hasPrefix("PASTE_LANDING tier=cgevent observed=absent reason=absent"),
      "the session survived its whole shadow: \(line)")
    #expect(
      line.hasSuffix("late_check=completed_no_hit patience_ms=1500 focus_reannounced=0"),
      "\(line)")
  }

  @Test("a clipboard-only cascade result is non-fatal and still completes delivery")
  func clipboardOnlyIsNonFatal() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      outcome: outcome, context: context,
      deliverPaste: { _ in Self.clipboardResult })

    let deliveryOutcome = await wiring.deliver("paste me", .ordinary)

    #expect(deliveryOutcome == .clipboardOnly)
    #expect(outcome.pasteResult?.tier == .clipboardOnly)
  }

  @Test("a cancellation-like limb preserves raw text and still saves and delivers once")
  func cancellationLikeLimbStillStoresAndDeliversOnce() async throws {
    // The runner's `isCancellationLike` classification is covered by its own
    // suite, but classification alone does not prove the heart path survives.
    // This pins the consequence at the live boundary: raw text preserved, saved
    // once, delivered once, no duplicate and no loss.
    let outcome = KernelFinalizationOutcome()
    let saves = SaveCountBox()
    let delivered = DeliveredPayloadBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)

    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .openAI)
    // #4353 D2: the step has no implicit model; a cloud step without one is a bypass.
    polish.llmModel = "gpt-4o-mini"
    polish.makePolisher = { _, _, _, _ in CancellingPolisher() }

    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      steps: makeSteps(polish: polish),
      save: { transcript, _ in
        saves.count += 1
        saves.last = transcript
        return nil
      },
      deliverPaste: { request in
        delivered.payloads.append(request.legacyText)
        return Self.deliveredResult
      })

    let raw = "hello world this is a test"
    let processed = try await wiring.processText(raw) {}
    try await wiring.store(processed, UUID(), .ordinary)
    let delivery = await wiring.deliver(processed, .ordinary)

    #expect(processed == raw)
    #expect(
      outcome.polishError == nil,
      "a cancellation-like failure is absorbed silently, not surfaced to the user")
    #expect(saves.count == 1)
    #expect(saves.last?.text == raw)
    #expect(delivery == .pasted)
    #expect(delivered.payloads == ["hello world this is a test "])
  }

  // MARK: - Paste-completion event gating (migrated, #640)

  private final class CapturingObserver: PasteCompletionObserver {
    var events: [PasteCompletionEvent] = []
    func pasteCompleted(_ event: PasteCompletionEvent) { events.append(event) }
  }

  @Test("a delivered paste emits exactly one completion event carrying the pasted payload")
  func completionEventOnDelivered() async {
    let registry = PasteCompletionRegistry()
    let observer = CapturingObserver()
    registry.subscribe(observer)
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      context: context, deliverPaste: { _ in Self.deliveredResult }, registry: registry)

    _ = await wiring.deliver("hello", .ordinary)

    #expect(observer.events.count == 1)
    #expect(observer.events.first?.pastedText == "hello ")
  }

  @Test(
    "the completion event carries exactly its delivery's arrival session: a key tier's or Tier 1's edit-only one"
  )
  func completionEventCarriesItsArrivalSession() async {
    let ax = PastedRegionFakeAX()
    ax.focusedByApplication[42] = .element(PastedRegionFakeAX.field(42))
    ax.reads = [.text("Hello")]
    let clock = PastedRegionFakeScheduler()
    // Not `#require`: its expansion wants Sendable arguments, and the fakes hold AX handles.
    guard
      let keyed = PasteArrivalCapture.prepare(
        .init(tier: .cgEvent, pid: 42, takeID: nil, bundleID: nil, payload: "hello "),
        capturedTarget: nil, restoringCapturedTimeoutTo: 0, ax: ax, scheduler: clock,
        patience: nil, report: { _ in }, log: { _ in })
    else {
      Issue.record("the key-tier session did not prepare")
      return
    }
    keyed.commit()
    let tier1 = PasteArrivalCapture.editOnly(
      pid: 42, bundleID: nil, payload: "hello ", ax: ax, scheduler: clock)
    for session in [keyed, tier1] {
      let registry = PasteCompletionRegistry()
      let observer = CapturingObserver()
      registry.subscribe(observer)
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true)
      let wiring = makeWiring(
        context: context,
        deliverPaste: { _ in
          var result = Self.deliveredResult
          result.arrivalCapture = session
          return result
        }, registry: registry)
      _ = await wiring.deliver("hello", .ordinary)
      #expect(observer.events.count == 1)
      #expect(observer.events.first?.editCapture === session)
    }
    keyed.cancel()
  }

  @Test("the completion event carries the payload the route actually committed")
  func completionEventCarriesTheDeliveredPayload() async throws {
    // #629's subscriber watches for edits to the pasted text and learns custom
    // words from them. Announcing the legacy payload after a route committed the
    // repaired one would make our own spacing and casing read as the user
    // correcting us — teaching the app from its own output.
    let registry = PasteCompletionRegistry()
    let observer = CapturingObserver()
    registry.subscribe(observer)
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { _ in
        PasteDeliveryResult(
          tier: .cgEvent, durationMs: 5,
          outcome: .delivered(tier: .cgEvent, durationMs: 5),
          submittedPayload: .repaired)
      },
      registry: registry,
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    let processed = try await wiring.processText("Review this before the meeting") {}
    _ = await wiring.deliver(processed, .ordinary)

    let event = try #require(observer.events.first)
    #expect(
      event.pastedText == "review this before the meeting ",
      "the repaired payload landed, so that is what the observer must be told")
  }

  @Test("a route that submitted today's payload still announces today's payload")
  func completionEventFallsBackToLegacy() async throws {
    let registry = PasteCompletionRegistry()
    let observer = CapturingObserver()
    registry.subscribe(observer)
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { _ in
        PasteDeliveryResult(
          tier: .cgEvent, durationMs: 5,
          outcome: .delivered(tier: .cgEvent, durationMs: 5),
          submittedPayload: .legacy)
      },
      registry: registry,
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    let processed = try await wiring.processText("Review this before the meeting") {}
    _ = await wiring.deliver(processed, .ordinary)

    let event = try #require(observer.events.first)
    #expect(event.pastedText == "Review this before the meeting ")
  }

  @Test("a clipboard-only fallback emits no completion event")
  func completionEventSilentOnClipboardOnly() async {
    // Phase 7 auto-learn would otherwise watch a destination where nothing landed.
    let registry = PasteCompletionRegistry()
    let observer = CapturingObserver()
    registry.subscribe(observer)
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(
      context: context, deliverPaste: { _ in Self.clipboardResult }, registry: registry)

    _ = await wiring.deliver("hello", .ordinary)

    #expect(observer.events.isEmpty)
  }

  @Test("the copy-only branch emits no completion event and never calls the cascade")
  func completionEventSilentOnCopyOnly() async {
    let registry = PasteCompletionRegistry()
    let observer = CapturingObserver()
    registry.subscribe(observer)
    let recorder = ClipboardRecorder()
    let context = KernelSessionContext()
    context.config = .testDefault(autoCopyToClipboard: true, autoPasteToActiveApp: false)
    let wiring = makeWiring(
      context: context,
      deliverPaste: { _ in
        Issue.record("the cascade must not run on the copy-only path")
        return Self.deliveredResult
      },
      registry: registry,
      copyToClipboard: { text, _ in recorder.record(text) })

    _ = await wiring.deliver("hello", .ordinary)

    #expect(observer.events.isEmpty)
    // The branch under test is the COPY-only one, so prove it copied. Previously
    // implicit: the old version read the shared board, which a parallel suite
    // could overwrite between the write and the read.
    #expect(recorder.copies == ["hello"])
  }

  // MARK: - Clipboard wiring (migrated, #726)

  @Test(
    "the restore-clipboard flag is forwarded to the paste request exactly",
    arguments: [true, false])
  func restoreFlagForwards(_ restore: Bool) async {
    let captured = RestoreFlagBox()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, restoreClipboardAfterPaste: restore)
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.value = request.restoreClipboardAfterPaste
        return Self.deliveredResult
      })

    _ = await wiring.deliver("hello", .ordinary)

    #expect(captured.value == restore)
  }

  @Test("copy-only writes the DISPLAY text to the clipboard, never the raw ASR text")
  func copyOnlyWritesDisplayText() async {
    let polished = "POLISHED-\(UUID().uuidString)"
    let recorder = ClipboardRecorder()
    let context = KernelSessionContext()
    context.config = .testDefault(autoCopyToClipboard: true, autoPasteToActiveApp: false)
    let wiring = makeWiring(
      context: context,
      deliverPaste: { _ in
        Issue.record("the cascade must not run when auto-paste is off")
        return Self.deliveredResult
      },
      copyToClipboard: { text, _ in recorder.record(text) })

    _ = await wiring.deliver(polished, .ordinary)

    // #726's question — display text, not raw ASR — asked of the copy CALL rather
    // than of a shared board's surviving contents. The old sentinel dance existed
    // only to detect that something else had overwritten the board mid-test; with
    // an injected recorder there is nothing else to detect.
    #expect(recorder.copies == [polished], "the clipboard must carry the display text")
  }

  @Test("with both auto-paste and auto-copy off the clipboard is left untouched")
  func neitherFlagTouchesClipboard() async {
    let context = KernelSessionContext()
    context.config = .testDefault(autoCopyToClipboard: false, autoPasteToActiveApp: false)
    // No `copyToClipboard:` argument on purpose. The helper's fail-closed default
    // records an Issue if anything copies, so "the clipboard is left untouched" is
    // now asserted by the seam itself rather than by reading a sentinel back off a
    // board that a parallel suite could have rewritten.
    let wiring = makeWiring(
      context: context,
      deliverPaste: { _ in
        Issue.record("the cascade must not run when auto-paste is off")
        return Self.deliveredResult
      })

    _ = await wiring.deliver("hello", .ordinary)
  }

  // MARK: Helpers

  @Test("#5331 Phase B: a held-key wait that ended without a write is suppressed, never Copied")
  func heldKeyWaitEndedIsSuppressed() async {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let outcome = KernelFinalizationOutcome()
    outcome.transcript = Transcript(text: "hello", processingTime: 0, backendType: .parakeet)
    let wiring = makeWiring(
      outcome: outcome, context: context,
      deliverPaste: { _ in
        var result = PasteDeliveryResult(
          tier: .clipboardOnly, durationMs: 1, outcome: .notDelivered(heldKeyWait: .escape))
        result.heldKeyWait = .ended(.escape, waitedMs: 400)
        return result
      })
    let result = await wiring.deliver("hello", .ordinary)
    #expect(result == .suppressed)
    #expect(result.wroteNowhere, "#5582: not a dictation that counts")
    #expect(outcome.transcript?.metrics?.pasteTier == nil, "no paste tier, so no Copied notice")
    #expect(outcome.transcript?.metrics?.pasteKeyWait == "ended_escape")
    #expect(outcome.transcript?.metrics?.pasteKeyWaitMs == 400)
  }

  private static let deliveredResult = PasteDeliveryResult(
    tier: .cgEvent, durationMs: 5,
    outcome: .delivered(tier: .cgEvent, durationMs: 5))

  private static let clipboardResult = PasteDeliveryResult(
    tier: .clipboardOnly, durationMs: 1,
    outcome: .clipboardOnlyAccessibilityDenied(targetBundleID: nil))

  // MARK: - Dual-payload composition (#1785 Chunk 6)
  //
  // `deliver` now composes BOTH payloads and hands the caret evidence along
  // with them, so a later route-local decision can revalidate against the same
  // reading rather than reading the field a second time and getting a different
  // answer.
  //
  // These tests drive the real `KernelFinalizationWiring` and inspect what the
  // injected delivery seam actually received. Constructing payloads in the test
  // and comparing them would prove nothing about the production path.

  /// A caret element the injected reader can be handed. Its identity is all
  /// that matters — the reader is a fake and never touches the real field.
  private static func stubCaretElement() -> AXUIElement {
    AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
  }

  /// A real, LIVE `NSRunningApplication` — genuinely running and not
  /// terminated, which the #1980 P2 retry-liveness guard now depends on.
  ///
  /// Two things that look right and are not, verified empirically (`swift`
  /// one-liner) before writing this: `NSRunningApplication(processIdentifier:
  /// ProcessInfo.processInfo.processIdentifier)` returns nil for a bare
  /// xctest process (not a registered `.app` bundle — the earlier crash this
  /// comment used to warn about). `.current` does NOT crash, but is a
  /// DEGENERATE stand-in under xctest: `pid == -1`, `isTerminated == true`,
  /// `bundleIdentifier == nil` — silently wrong for any test that reads
  /// those properties rather than merely checking `!= nil` (the existing
  /// `KernelDictationDriverTests.swift` precedent only ever does the latter).
  ///
  /// `NSWorkspace.shared.runningApplications` is the real system list and is
  /// non-empty and genuinely live on any macOS capable of running this AX
  /// test suite at all (loginwindow/Dock/Finder-class processes are always
  /// present) — confirmed 100 entries, `.first` live and not terminated.
  private static func stubTargetApp() -> NSRunningApplication {
    // swift-format-ignore: NeverForceUnwrap — the system's own running-app
    // list cannot be empty on a machine capable of running this suite.
    NSWorkspace.shared.runningApplications.first!
  }

  /// An engine that has already transcribed, which is the only state delivery
  /// runs in: the text being delivered exists BECAUSE a result was produced.
  /// A pre-finalize adapter reports no language, and the repair reads a missing
  /// language as "unknown" and declines to recase — correct behaviour against a
  /// state production cannot reach, and a misleading test if left in place.
  private static func transcribedEngine(language: String? = "en") -> FakeEngine {
    let engine = FakeEngine(behavior: .batchSuccess(text: ""), clock: FakeClock())
    engine.lastResult = ASRResult(
      text: "", language: language, duration: 0, processingTime: 0, backendType: .parakeet)
    return engine
  }

  private static let midSentenceCaret = PasteService.CaretContext(
    leftWindow: "I went to the ",
    rightWindow: "",
    selectionLocation: 14,
    selectionLength: 0,
    // The window is as long as the caret's offset, so it began at the field's
    // own start — the value Pipeline used to derive from exactly that test.
    leftReachesDocumentStart: true)

  @Test(
    "delivery carries today's payload, the contextual candidate, and the caret evidence")
  func deliveryTransportsBothPayloadsAndTheCaretEvidence() async throws {
    let captured = DeliveryRequestBox()
    let saved = SavedTranscriptBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      save: { transcript, _ in saved.transcript = transcript; return nil },
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    let processed = try await wiring.processText("Review this before the meeting") {}
    try await wiring.store(processed, UUID(), .ordinary)
    _ = await wiring.deliver(processed, .ordinary)

    #expect(captured.requests.count == 1, "delivery still runs exactly once")
    let request = try #require(captured.requests.first)
    // Today's payload is unchanged and always present, so a route that cannot
    // use the candidate has the correct fallback already in hand.
    #expect(request.legacyText == "Review this before the meeting ")
    // The candidate lowercases the leading word: the caret sits mid-sentence
    // after "the ", and "review" is an ordinary lowercase word.
    #expect(
      request.repairedText == "review this before the meeting ",
      "the contextual candidate must reach delivery, not be recomputed there")
    // The evidence the candidate was computed FROM travels with it.
    #expect(request.caretContext == Self.midSentenceCaret)
  }

  /// #5556: when this fails, an email shows up in one block or is split in the middle of
  /// a sentence that was already there, or line breaks read off the screen end
  /// up in History or on the clipboard.
  @Test("An email is laid out only in what is pasted into the message", arguments: [
          (true, LineEdges(startsLine: true, endsLine: true)),
          (true, LineEdges(startsLine: false, endsLine: false)),
          (true, nil),
          (false, LineEdges(startsLine: true, endsLine: true)),
        ])
  func emailLayoutReachesOnlyThePaste(isMail: Bool, edges: LineEdges?) async throws {
    let cursor = OSAllocatedUnfairLock(initialState: edges)
    let isLaidOut = isMail && edges?.startsLine == true
    let spoken = "Hi Maria, can we move the review to Tuesday? Thanks, Elena."
    let laidOut = "Hi Maria,\n\nCan we move the review to Tuesday?\n\nThanks,\nElena"
    let captured = DeliveryRequestBox()
    let saved = SavedTranscriptBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, languageMode: .locked("en"))
    let box = Self.stubCaretElement()
    context.targetElement = box
    nonisolated(unsafe) let focused = box
    let reader = ScreenReader(
      system: ScreenReader.System(
        isTrusted: { true }, isSecureInputOn: { false }, focusedElement: { _, _ in focused },
        attribute: { _, name, _ in
          name == kAXRoleAttribute ? (.success, "AXTextArea" as CFString) : (.noValue, nil)
        },
        isSettable: { _, _, _ in true }, lineEdges: { _ in cursor.withLock { $0 } }, wait: { _ in }))
    await reader.begin(
      ScreenReader.Target(
        pid: 1, bundleID: isMail ? "com.microsoft.Outlook" : "com.apple.TextEdit",
        isRemoteDesktop: false),
      enabled: true, skippedApps: [])?.value
    context.screenReader = reader
    let wiring = makeWiring(
      outcome: outcome, context: context,
      save: { transcript, _ in saved.transcript = transcript; return nil },
      deliverPaste: { request in
        captured.requests.append(request)
        var result = Self.deliveredResult
        result.submittedPayload = .legacy
        result.submittedScreenVersion = request.screenVariant(
          of: (request.allowedScreenTexts[.legacy] ?? request.legacyText, .legacy))
        return result
      })

    let processed = try await wiring.processText(spoken) {}
    try await wiring.store(processed, UUID(), .ordinary)
    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.legacyText == spoken + " ")
    #expect(
      request.allowedLayouts?[.legacy]?.text == (isLaidOut ? laidOut + " " : nil))
    cursor.withLock { $0 = LineEdges(startsLine: false, endsLine: false) }
    #expect(request.allowedLayouts == nil, "the cursor moved into a sentence")
    cursor.withLock { $0 = edges }
    reader.settingsChanged(enabled: false, skippedApps: [])
    #expect(request.allowedLayouts == nil, "a paste that still waits goes back to plain text")
    #expect(saved.transcript?.displayText == spoken)
    #expect(outcome.transcript?.metrics?.screenRead == "ready")
    #expect(outcome.transcript?.metrics?.emailLayoutApplied == isLaidOut)
  }

  /// #5556: when this fails, an email dictated right after Chrome opens or a short one
  /// whose language is not certain, stays in one block, or one
  /// pasted into a box that was never read gets line breaks.
  @Test("A box found only at the end is laid out when it is the one that was read",
        arguments: [true, false])
  func emailLayoutAcceptsTheSameBoxFoundLate(isSameBox: Bool) async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, smartInsertion: true, languageMode: .auto)
    context.targetApp = Self.stubTargetApp()
    let box = Self.stubCaretElement()
    nonisolated(unsafe) let read = isSameBox ? box : AXUIElementCreateSystemWide()
    let reader = ScreenReader(
      system: ScreenReader.System(
        isTrusted: { true }, isSecureInputOn: { false }, focusedElement: { _, _ in read },
        attribute: { _, name, _ in
          name == kAXRoleAttribute ? (.success, "AXTextArea" as CFString) : (.noValue, nil)
        },
        isSettable: { _, _, _ in true },
        lineEdges: { _ in LineEdges(startsLine: true, endsLine: true) }, wait: { _ in }))
    await reader.begin(
      ScreenReader.Target(pid: 1, bundleID: "com.microsoft.Outlook", isRemoteDesktop: false),
      enabled: true, skippedApps: [])?.value
    context.screenReader = reader
    let wiring = makeWiring(
      context: context,
      deliverPaste: { captured.requests.append($0); return Self.deliveredResult },
      focusedElementInTargetApp: { _ in box },
      resolveLanguage: { _, _, _, _, _ in
        DictationLanguageResolver.Resolution(
          language: nil, learnLanguage: nil, source: .none, confidenceBucket: .f50to70)
      })

    _ = await wiring.deliver(
      try await wiring.processText("Hi Maria, see you soon. Thanks, Elena.") {},
      .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.targetElementIsRetried)
    #expect((request.allowedLayouts != nil) == isSameBox)
  }

  /// The finished read of a text box in a code editor with a file name and two people beside it.
  private static func editorScreen(
    box: AXUIElement, file: String? = "SessionStore.swift"
  ) async -> ScreenReader {
    nonisolated(unsafe) let focused = box
    var system = ScreenReader.System(
      isTrusted: { true }, isSecureInputOn: { false }, focusedElement: { _, _ in focused },
      attribute: { _, name, _ in
        name == kAXRoleAttribute ? (.success, kAXTextAreaRole as CFString) : (.noValue, nil)
      }, isSettable: { _, _, _ in true }, lineEdges: { _ in nil }, wait: { _ in })
    system.values = { _, names, _ in
      names.map {
        switch $0 {
        case kAXDescriptionAttribute: file as CFString?
        case kAXTitleAttribute: "Bryan Keller, Joaquin Reyes" as CFString
        default: nil
        }
      }
    }
    system.words = { .sample }
    let reader = ScreenReader(system: system)
    await reader.begin(
      ScreenReader.Target(pid: 1, bundleID: "com.microsoft.VSCode", isRemoteDesktop: false), enabled: true,
      skippedApps: [], didSeeCodeNames: {})?.value
    return reader
  }

  private struct SureChecker: LearnedWordChecking {
    let armName = "test"
    let scoresAreComparable = true
    let asked = OSAllocatedUnfairLock(initialState: 0)
    func decide(_ questions: [LearnedWordCheckQuestion]) async throws -> [LearnedWordCheckDecision] {
      asked.withLock { $0 += questions.count }
      return questions.map { .init(questionID: $0.id, approved: true, score: 0.99) }
    }
  }

  /// #5556 part 3: when this fails, a name read off the screen is sent to the AI that polishes, is
  /// saved in History, is learned as the user's own word, or is missing from the pasted text.
  @Test(
    "A file name and a person's name on screen reach only the paste, and people alone do too",
    arguments: ["SessionStore.swift", nil])
  func screenNamesReachOnlyThePaste(file: String?) async throws {
    let captured = DeliveryRequestBox()
    let saved = SavedTranscriptBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, languageMode: .locked("en"), llmProvider: .claude,
      llmModel: "claude-haiku-4-5")
    let box = Self.stubCaretElement()
    context.targetElement = box
    let reader = await Self.editorScreen(box: box, file: file)
    context.screenReader = reader
    let checker = SureChecker()
    context.screenNameCheck = checker
    // A busy test Mac answers late, and that is not what this test is about.
    context.screenNameDeadline = .seconds(60)

    let spoken = "Ask Brian and Joakim to add a test for session store dot swift."
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .claude)
    polish.llmModel = "claude-haiku-4-5"
    let sent = OSAllocatedUnfairLock(initialState: [String]())
    polish.makePolisher = { _, _, _, _ in CannedPolisher(output: spoken, sent: sent) }
    let registry = PasteCompletionRegistry()
    let learned = CapturingObserver()
    registry.subscribe(learned)
    let wiring = makeWiring(
      outcome: outcome, context: context, steps: makeSteps(polish: polish),
      save: { transcript, _ in saved.transcript = transcript; return nil },
      deliverPaste: { request in
        captured.requests.append(request)
        var result = Self.deliveredResult
        result.submittedPayload = .legacy
        result.submittedScreenVersion = request.screenVariant(
          of: (request.allowedScreenTexts[.legacy] ?? request.legacyText, .legacy))
        return result
      },
      registry: registry)

    let processed = try await wiring.processText(spoken) {}
    try await wiring.store(processed, UUID(), .ordinary)
    await context.rememberedNameCheck?.early?.value
    #expect(checker.asked.withLock { $0 } == 1, "asked while the polish runs")
    _ = await wiring.deliver(processed, .ordinary)
    #expect(checker.asked.withLock { $0 } == 1, "and not again at the paste")

    let request = try #require(captured.requests.first)
    let pasted = "Ask Bryan and Joaquin to add a test for \(file ?? "session store dot swift"). "
    #expect(request.allowedScreenTexts[.legacy] == pasted)
    #expect(request.legacyText == spoken + " ", "every copy that stays keeps the spoken spelling")
    #expect(request.allowedLayouts == nil, "names open no new way to paste")
    #expect(learned.events.map(\.pastedText) == [pasted] && learned.events.allSatisfy(\.screenNamesApplied))
    #expect(
      learned.events.first?.screenPairs == [
        ScreenPair(heard: "Brian", shown: "Bryan"), ScreenPair(heard: "Joakim", shown: "Joaquin"),
      ])
    var expectedEdits = [
      ScreenAppliedEdit(
        kind: .personName, heard: "Brian", shown: "Bryan", tokenRange: 1..<2,
        learnablePair: ScreenPair(heard: "Brian", shown: "Bryan")),
      ScreenAppliedEdit(
        kind: .personName, heard: "Joakim", shown: "Joaquin", tokenRange: 3..<4,
        learnablePair: ScreenPair(heard: "Joakim", shown: "Joaquin")),
    ]
    if let file {
      expectedEdits.append(
        ScreenAppliedEdit(
          kind: .fileName, heard: "session store dot swift", shown: file, tokenRange: 9..<10,
          learnablePair: nil))
    }
    #expect(learned.events.first?.screenEdits == expectedEdits)
    #expect(saved.transcript?.displayText == spoken)
    let prompts = sent.withLock { $0 }
    #expect(!prompts.isEmpty && prompts.allSatisfy { $0.contains(spoken) })
    for shown in ["SessionStore", "Bryan", "Joaquin"] {
      #expect(prompts.allSatisfy { !$0.contains(shown) }, "\(shown)")
    }
    let metrics = outcome.transcript?.metrics
    #expect(metrics?.screenFileNames == (file == nil ? nil : 1) && metrics?.screenNames == 2)
    #expect(metrics?.screenNameCheck == "answered")
    // The file's own name without its ending is a code name. Its place is the file name's.
    #expect(metrics?.screenCodeNames == (file == nil ? nil : 0))
    #expect(metrics?.screenCodeNameCheck == (file == nil ? nil : "none"))
    reader.settingsChanged(enabled: false, skippedApps: [])
    #expect(request.allowedScreenTexts.isEmpty, "a paste that still waits goes back to plain text")
  }

  /// #5556: when this fails, a name the user took back with Undo is written from the screen again.
  @Test("A pair the user blocked is pasted as heard")
  func blockedScreenPairStaysAsHeard() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, languageMode: .locked("en"))
    let box = Self.stubCaretElement()
    context.targetElement = box
    context.screenReader = await Self.editorScreen(box: box)
    context.screenNameCheck = SureChecker()
    context.screenNameDeadline = .seconds(60)
    context.blockedScreenPairs = [CorrectionPairKey.make(original: "Brian", corrected: "Bryan")]
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      })

    _ = await wiring.deliver(
      try await wiring.processText("Ask Brian and Joakim to add a test.") {}, .ordinary)

    let pasted = try #require(captured.requests.first?.allowedScreenTexts[.legacy])
    #expect(pasted == "Ask Brian and Joaquin to add a test. ")
  }

  /// #5556: when this fails, the app works on names for a text that can take none.
  @Test("Nothing is asked during the polish for a text that takes no names")
  func asksOnlyForAPaste() async throws {
    let context = KernelSessionContext()
    let box = Self.stubCaretElement()
    context.screenReader = await Self.editorScreen(box: box)
    context.screenNameCheck = SureChecker()
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .claude)
    polish.llmModel = "claude-haiku-4-5"
    polish.makePolisher = { _, _, _, _ in CannedPolisher(output: "Ask Joakim to add a test.") }
    let steps = makeSteps(polish: polish)
    steps.snippetExpansion.snippetVocabulary = Self.emailSnippets
    let wiring = makeWiring(context: context, steps: steps)
    let usual = "Ask Joakim to add a test."
    for (name, said, pastes, copyOnly, language, isHeld) in [
      ("usual", usual, true, false, "en", false),
      ("held by Escape Recovery", usual, true, false, "en", true),
      ("no paste", usual, false, false, "en", false),
      ("copy only", usual, true, true, "en", false),
      ("German", usual, true, false, "de", false),
      ("three words", "Ask Joakim now.", true, false, "en", false),
      ("a snippet", "Ask Joakim at backslash my email address.", true, false, "en", false),
    ] {
      context.config = .testDefault(
        autoPasteToActiveApp: pastes, copyOnlyByPreference: copyOnly, languageMode: .locked(language),
        llmProvider: .claude, llmModel: "claude-haiku-4-5")
      context.holdsText = isHeld
      _ = try await wiring.processText(said) {}
      #expect((context.rememberedNameCheck != nil) == (name == "usual"), "\(name)")
      // A model that loads sends this signal too.
      polish.onWillProcess?()
      #expect((context.rememberedNameCheck != nil) == (name == "usual"), "\(name)")
    }
  }

  @Test("Paste spacing follows an accepted translation and falls back to the spoken language",
        arguments: [true, false])
  func translatedContinuationUsesWrittenSpacing(accepted: Bool) async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, smartInsertion: true, languageMode: .locked("ja"),
      llmProvider: .claude, llmModel: "claude-haiku-4-5", translationTarget: .english)
    context.targetElement = Self.stubCaretElement()
    let polish = LLMPolishStep(keychainManager: KeychainManager(), localPolishers: .llamaForTests)
    polish.setPolish(provider: .claude)
    polish.llmModel = "claude-haiku-4-5"
    let translated = "bring the papers tomorrow morning"
    polish.makePolisher = { _, _, _, _ in
      CannedPolisher(
        output: accepted ? translated : "",
        expectedInstruction: "Translate this dictation into English.")
    }
    let caret = PasteService.CaretContext(
      leftWindow: "Please", rightWindow: "", selectionLocation: 6, selectionLength: 0,
      leftReachesDocumentStart: true)
    let wiring = makeWiring(
      context: context, steps: makeSteps(polish: polish),
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in caret },
      seamCasingOracle: { _ in Self.testOracle })

    let source = "明日の朝その書類を持ってきてください"
    let processed = try await wiring.processText(source) {}
    _ = await wiring.deliver(processed, .ordinary)

    #expect(captured.requests.count == 1)
    let request = try #require(captured.requests.first)
    let text = request.repairedText ?? request.legacyText
    #expect(text == (accepted ? " " + translated + " " : source))
  }

  // The language the repair acts on is RESOLVED, not read off the engine's
  // result, and this proves it through the production wiring.
  //
  // The simulator stands in for Parakeet: `supportsLanguageDetection == false`
  // and a hard-coded `"en"` on every result, which is exactly what the real
  // backend does while transcribing 25 European languages. Believing that field
  // recased German dictations with English rules on the DEFAULT engine (cloud
  // review, PR #1802).
  @Test("German text is not recased even when the engine claims English")
  func germanTextIsNotRecasedOnAnEnglishClaimingEngine() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in
        PasteService.CaretContext(
          leftWindow: "Ich gehe zum ", rightWindow: "", selectionLocation: 13,
          selectionLength: 0, leftReachesDocumentStart: true)
      },
      adapter: Self.transcribedEngine(language: "en"))

    // Long enough to identify, and unambiguous. `Start` is an ordinary English
    // lowercase word AND a German noun — the collision the language gate exists
    // for.
    let processed = try await wiring.processText(
      "Start ist heute Abend und danach gehen wir in die Stadt"
    ) {}
    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    let delivered = request.repairedText ?? request.legacyText
    #expect(
      delivered.hasPrefix("Start"),
      "a German noun must keep its capital even though the engine reported English")
  }

  // Seam de-duplication, checked through the REAL delivery composition (#1803).
  //
  // The unit table in `CursorInsertionRepairTests` proves the rule's logic with
  // hand-built arguments. It cannot prove the rule is wired to the right INPUT,
  // and that is exactly the class that escaped #1785's eight local rounds, four
  // apps of live UAT and 4,000 tests: a language gate reading a hard-coded "en",
  // caught only by cloud review. These drive the actual `deliver` closure.
  @Test("a word repeated across the seam is delivered once")
  func duplicateSeamWordIsDroppedThroughTheRealComposition() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in
        PasteService.CaretContext(
          leftWindow: "I want to go to the ", rightWindow: "", selectionLocation: 20,
          selectionLength: 0, leftReachesDocumentStart: true)
      },
      adapter: Self.transcribedEngine(language: "en"))

    let processed = try await wiring.processText(
      "The store is closed today and I will go tomorrow instead"
    ) {}
    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    let repaired = try #require(request.repairedText)
    #expect(
      repaired.hasPrefix("store"),
      "the duplicated determiner must be gone, leaving: \(repaired)")
    #expect(!repaired.lowercased().hasPrefix("the "))
  }

  @Test("a locked unsegmented language refuses the drop even with a space in the text")
  func lockedJapaneseRefusesTheDrop() async throws {
    // Proves the rule reads the RESOLVED language rather than the presence of a
    // space. An English reading of this text would find a word boundary and a
    // matching leading token.
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, smartInsertion: true, languageMode: .locked("ja"))
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in
        PasteService.CaretContext(
          leftWindow: "\u{4ECA}\u{65E5}", rightWindow: "", selectionLocation: 2,
          selectionLength: 0, leftReachesDocumentStart: true)
      },
      adapter: Self.transcribedEngine(language: "ja"))

    let processed = try await wiring.processText("\u{4ECA}\u{65E5} \u{6674}\u{308C}") {}
    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    let delivered = request.repairedText ?? request.legacyText
    #expect(
      delivered.hasPrefix("\u{4ECA}\u{65E5}"),
      "an unsegmented script has no word to de-duplicate: \(delivered)")
  }

  @Test("an unreadable caret yields no candidate, so today's payload is delivered")
  func unreadableCaretDeliversLegacyPayload() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in nil })

    let processed = try await wiring.processText(
      "The store is closed today and I will go tomorrow instead"
    ) {}
    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.repairedText == nil)
    #expect(request.legacyText.hasPrefix("The store"))
  }

  @Test("English text on the same engine is still recased")
  func englishTextIsStillRecased() async throws {
    // The fix must not cost the majority case its feature.
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      adapter: Self.transcribedEngine(language: "en"))

    let processed = try await wiring.processText(
      "Review this before the meeting and then send it along"
    ) {}
    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.repairedText?.hasPrefix("review") == true)
  }

  // The read gate is a closed 2x2: the surrounding document may be read ONLY
  // when the feature is on AND there is a field to read from. All four cells are
  // enumerated rather than sampled, because three of them are silent — a read
  // that happens when it shouldn't leaves no trace in the delivered text, so
  // only a call counter can catch it. This is a privacy boundary, not a cost one.
  @Test(
    "the surrounding document is read only when the feature is on and a field exists",
    arguments: [
      (smartInsertion: true, hasTarget: true, expectedReads: 1),
      (smartInsertion: true, hasTarget: false, expectedReads: 0),
      (smartInsertion: false, hasTarget: true, expectedReads: 0),
      (smartInsertion: false, hasTarget: false, expectedReads: 0),
    ])
  func caretReadGateIsClosed(
    _ cell: (smartInsertion: Bool, hasTarget: Bool, expectedReads: Int)
  ) async {
    let reads = SaveCountBox()
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, smartInsertion: cell.smartInsertion)
    context.targetElement = cell.hasTarget ? Self.stubCaretElement() : nil
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in
        reads.count += 1
        return Self.midSentenceCaret
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(
      reads.count == cell.expectedReads,
      "reads for on=\(cell.smartInsertion) target=\(cell.hasTarget): expected \(cell.expectedReads), got \(reads.count)"
    )
    // Every cell that does not read must deliver exactly today's payload, with
    // no candidate and no caret evidence attached.
    let request = captured.requests.first
    if cell.expectedReads == 0 {
      #expect(request?.repairedText == nil)
      #expect(request?.caretContext == nil)
    } else {
      #expect(request?.repairedText != nil)
      #expect(request?.caretContext != nil)
    }
    #expect(
      request?.legacyText == "Review this before the meeting ",
      "today's payload is delivered unchanged in every cell")
  }

  // MARK: - Delivery-time retry (#1980)
  //
  // The record-start focus capture is a single AX read that can transiently
  // fail (Chromium/Electron lazy-AX warm-up, #277's own documented class).
  // When it does, `context.targetElement` stays nil for the whole session and
  // smart insertion silently never fires. These four cases prove the retry:
  // succeeds, fails, is correctly never armed with no app to retry against,
  // and stays correctly OFF when the record-start capture already succeeded.

  @Test("a failed record-start capture is retried once, scoped to the target app's pid")
  func retrySucceedsAndRecoversTheCaretRead() async throws {
    let captured = DeliveryRequestBox()
    let reads = SaveCountBox()
    let retrySeam = RetrySeamBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    context.targetElement = nil
    let recovered = Self.stubCaretElement()
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      currentTime: { retrySeam.tick() },
      readCaretContext: { element, _, _ in
        reads.count += 1
        #expect(element == recovered, "the caret read must use the RECOVERED element")
        return Self.midSentenceCaret
      },
      focusedElementInTargetApp: { pid in
        retrySeam.callCount += 1
        retrySeam.lastPID = pid
        return recovered
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(retrySeam.callCount == 1, "the retry fires exactly once")
    #expect(retrySeam.lastPID == context.targetApp?.processIdentifier)
    #expect(reads.count == 1, "the caret read runs against the recovered element")
    #expect(context.targetElement == recovered, "the retry mutates the shared context in place")

    let request = try #require(captured.requests.first)
    #expect(request.targetElement == recovered)
    #expect(request.repairedText != nil)
    #expect(request.targetElementIsRetried == true)
    #expect(outcome.caretContextOutcome != "no_target")
    #expect(outcome.caretCaptureRetried == true)
    let retryMs = try #require(outcome.caretCaptureRetryMs)
    #expect(retryMs == 1_000, "matches the deterministic fake clock's one-tick advance")
  }

  @Test("a retry that also fails leaves today's no_target behavior exactly as it was")
  func retryAttemptedButAlsoFails() async throws {
    let captured = DeliveryRequestBox()
    let reads = SaveCountBox()
    let retrySeam = RetrySeamBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    context.targetElement = nil
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      currentTime: { retrySeam.tick() },
      readCaretContext: { _, _, _ in
        reads.count += 1
        return Self.midSentenceCaret
      },
      focusedElementInTargetApp: { pid in
        retrySeam.callCount += 1
        retrySeam.lastPID = pid
        return nil
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(retrySeam.callCount == 1, "the retry still fires exactly once, even though it fails")
    #expect(retrySeam.lastPID == context.targetApp?.processIdentifier)
    #expect(reads.count == 0, "no caret read without a recovered element")
    #expect(context.targetElement == nil)

    let request = try #require(captured.requests.first)
    #expect(request.targetElement == nil)
    #expect(request.repairedText == nil)
    #expect(request.caretContext == nil)
    #expect(request.targetElementIsRetried == true, "attempted, though it did not recover")
    #expect(outcome.caretContextOutcome == "no_target")
    #expect(
      outcome.caretCaptureRetried == true, "attempted is recorded whether or not it recovers"
    )
    let retryMs = try #require(outcome.caretCaptureRetryMs)
    #expect(retryMs == 1_000, "matches the deterministic fake clock's one-tick advance")
  }

  @Test(
    "a retry that recovers a NON-text element is discarded, preserving the missing-target fallback")
  func retryRecoversAnUnusableElementAndIsDiscarded() async throws {
    // Whole-diff review (P1): a recovered element that is present but not a
    // text field must NOT be adopted. `context.targetElement == nil`
    // classifies at the paste layer as `.missing`, which still attempts Tier 2
    // blind Cmd+V (#277's Chromium lazy-AX fallback — why paste itself already
    // works today even when caret repair no-ops). Adopting a non-text element
    // instead reclassifies as `.nonText`, which skips Tier 2 and falls to
    // clipboard-only — silently downgrading a today-working automatic paste.
    let captured = DeliveryRequestBox()
    let reads = SaveCountBox()
    let retrySeam = RetrySeamBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    context.targetElement = nil
    let unusable = Self.stubCaretElement()
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      currentTime: { retrySeam.tick() },
      readCaretContext: { _, _, _ in
        reads.count += 1
        return Self.midSentenceCaret
      },
      focusedElementInTargetApp: { pid in
        retrySeam.callCount += 1
        retrySeam.lastPID = pid
        return unusable
      },
      isRetryTargetUsable: { element in
        #expect(element == unusable, "the usability check must see exactly the recovered element")
        return false
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(retrySeam.callCount == 1, "the retry still fires and recovers SOMETHING")
    #expect(reads.count == 0, "an unusable element must never reach the caret read")
    #expect(context.targetElement == nil, "the unusable element must not be adopted")

    let request = try #require(captured.requests.first)
    #expect(
      request.targetElement == nil,
      "nil, not the unusable element — preserves .missing classification")
    #expect(request.repairedText == nil)
    #expect(request.targetElementIsRetried == true, "the retry WAS attempted")
    #expect(outcome.caretContextOutcome == "no_target")
    #expect(outcome.caretCaptureRetried == true)
  }

  // MARK: - Recorded window (#3304)
  //
  // A sleeping Chromium host hides its focused text box, so record start keeps the app's focused
  // window instead. The delivery-time retry may then adopt a recovered field only when it sits in
  // that window; the window itself always reaches the paste request.

  @Test("record start keeps the app window with no field, the field's own window with one (#3961)")
  func recordStartTargetRules() {
    let app = Self.stubTargetApp()
    let field = Self.stubCaretElement()
    let window = AXUIElementCreateApplication(7_101)
    let context = KernelSessionContext()
    var asked: [pid_t] = []

    // #3961: a captured field records its OWN window (one read of that field) and never the
    // app's focused window; the two are never recorded together.
    let fieldWindow = AXUIElementCreateApplication(7_103)
    var fieldsAsked: [AXUIElement] = []
    context.recordStartTarget(
      front: app, focus: .focused(element: field, ownerPID: app.processIdentifier), trusted: true,
      captureWindow: {
        asked.append($0)
        return window
      },
      captureFieldWindow: {
        fieldsAsked.append($0)
        return fieldWindow
      })
    #expect(context.targetElement == field)
    #expect(context.targetWindow == nil, "a captured field needs no app window")
    #expect(asked.isEmpty, "and the app's window is never even read")
    #expect(fieldsAsked.count == 1 && fieldsAsked.first.map { CFEqual($0, field) } == true)
    #expect(context.targetFieldWindow == fieldWindow)

    context.recordStartTarget(
      front: app, focus: .focused(element: field, ownerPID: app.processIdentifier), trusted: false,
      captureWindow: {
        asked.append($0)
        return window
      },
      captureFieldWindow: {
        fieldsAsked.append($0)
        return fieldWindow
      })
    #expect(context.targetFieldWindow == nil, "untrusted: no field window, and the old one is gone")
    #expect(fieldsAsked.count == 1, "untrusted: never read")

    context.recordStartTarget(
      front: app, focus: .focused(element: field, ownerPID: app.processIdentifier), trusted: true,
      captureWindow: {
        asked.append($0)
        return window
      }, captureFieldWindow: { _ in nil })
    #expect(context.targetFieldWindow == nil, "an unreadable field window records nothing")

    // A terminated target (the degenerate `NSRunningApplication()` reports `isTerminated`) is
    // never read. Termination DURING the read is guarded by the same post-read liveness check as
    // the #3304 window and cannot be staged with a real running app here.
    let dead = NSRunningApplication()
    context.recordStartTarget(
      front: dead, focus: .focused(element: field, ownerPID: dead.processIdentifier), trusted: true,
      captureWindow: {
        asked.append($0)
        return window
      },
      captureFieldWindow: {
        fieldsAsked.append($0)
        return fieldWindow
      })
    #expect(context.targetFieldWindow == nil)
    #expect(fieldsAsked.count == 1, "a terminated app is never read")

    context.targetFieldWindow = fieldWindow

    context.recordStartTarget(front: app, focus: .noElement, trusted: true) {
      asked.append($0)
      return window
    }
    #expect(context.targetApp == app)
    #expect(context.targetWindow == window)
    #expect(context.targetFieldWindow == nil, "no field: the last take's field window is reset")
    #expect(asked == [app.processIdentifier], "read once, scoped to the recorded app")

    context.recordStartTarget(front: app, focus: .noElement, trusted: false) {
      asked.append($0)
      return window
    }
    #expect(context.targetWindow == nil, "untrusted: nothing recorded, and the old window is gone")

    context.targetWindow = window
    context.recordStartTarget(front: nil, focus: .noElement, trusted: true) {
      asked.append($0)
      return window
    }
    #expect(context.targetWindow == nil, "no app: reset, nothing recorded")

    context.recordStartTarget(front: app, focus: .noElement, trusted: true) { _ in nil }
    #expect(context.targetWindow == nil, "an unreadable window records nothing")
    #expect(asked.count == 1)
  }

  @Test("a recovered field in the recorded window is adopted and repaired as before")
  func retryInsideRecordedWindowIsAdopted() async throws {
    let captured = DeliveryRequestBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    let window = AXUIElementCreateApplication(7_102)
    context.targetWindow = window
    let recovered = Self.stubCaretElement()
    let checked = WindowCheckBox()
    let wiring = makeWiring(
      outcome: outcome, context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      focusedElementInTargetApp: { _ in recovered },
      recoveredIsInRecordedWindow: { element, recorded in
        checked.calls.append((element, recorded))
        return true
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(checked.calls.count == 1)
    #expect(checked.calls.first.map { $0.0 == recovered && $0.1 == window } == true)
    #expect(context.targetElement == recovered)
    let request = try #require(captured.requests.first)
    #expect(request.targetElement == recovered)
    #expect(request.recordedWindow == window, "the window still protects the paste")
    #expect(request.caretContext == Self.midSentenceCaret)
    #expect(request.repairedText != nil, "partial-sentence repair survives an accepted retry")
    #expect(request.targetElementIsRetried == true)
    #expect(outcome.caretContextOutcome != "no_target")
  }

  @Test("the dictation's paste request carries the field window recorded at start (#3961)")
  func deliveryForwardsTheCapturedFieldWindow() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    context.targetElement = Self.stubCaretElement()
    let fieldWindow = AXUIElementCreateApplication(7_104)
    context.targetFieldWindow = fieldWindow
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.capturedFieldWindow == fieldWindow)
    #expect(request.recordedWindow == nil, "a captured field records no app window")
  }

  @Test("a recovered field with a selection keeps its caret evidence inside the recorded window")
  func retryInsideRecordedWindowKeepsSelection() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    context.targetWindow = AXUIElementCreateApplication(7_103)
    let selected = PasteService.CaretContext(
      leftWindow: "I went to the ", rightWindow: " today", selectionLocation: 14,
      selectionLength: 5, leftReachesDocumentStart: true)
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in selected },
      focusedElementInTargetApp: { _ in Self.stubCaretElement() },
      recoveredIsInRecordedWindow: { _, _ in true })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    let request = try #require(captured.requests.first)
    #expect(
      request.caretContext == selected, "the selected replacement's evidence reaches the paste")
    #expect(request.legacyText == "Review this before the meeting ")
  }

  @Test("a recovered field in ANOTHER window is rejected, and today's missing-target paste ships")
  func retryOutsideRecordedWindowIsRejected() async throws {
    let captured = DeliveryRequestBox()
    let reads = SaveCountBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    let window = AXUIElementCreateApplication(7_104)
    context.targetWindow = window
    let wiring = makeWiring(
      outcome: outcome, context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in
        reads.count += 1
        return Self.midSentenceCaret
      },
      focusedElementInTargetApp: { _ in Self.stubCaretElement() },
      recoveredIsInRecordedWindow: { _, _ in false })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(context.targetElement == nil, "a field in another window is never adopted")
    #expect(reads.count == 0, "no caret read, so no contextual candidate or surrounding text")
    let request = try #require(captured.requests.first)
    #expect(request.targetElement == nil)
    #expect(request.caretContext == nil)
    #expect(request.repairedText == nil)
    #expect(request.legacyText == "Review this before the meeting ")
    #expect(request.targetElementIsRetried == true, "the retry WAS attempted")
    #expect(request.recordedWindow == window)
    #expect(outcome.caretContextOutcome == "no_target")
    #expect(outcome.caretCaptureRetried == true)
  }

  @Test("the recorded window reaches the paste even with smart insertion off (no retry at all)")
  func recordedWindowReachesPasteWithoutSmartInsertion() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: false)
    context.targetApp = Self.stubTargetApp()
    let window = AXUIElementCreateApplication(7_105)
    context.targetWindow = window
    let retrySeam = RetrySeamBox()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      focusedElementInTargetApp: { _ in
        retrySeam.callCount += 1
        return nil
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(retrySeam.callCount == 0)
    let request = try #require(captured.requests.first)
    #expect(request.recordedWindow == window)
    #expect(request.targetElement == nil)
  }

  @Test("no recorded window: the request carries none and the window check is never asked")
  func noRecordedWindowIsTodaysBehaviour() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    let recovered = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      focusedElementInTargetApp: { _ in recovered })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.recordedWindow == nil)
    #expect(request.targetElement == recovered, "the #1980 retry adopts as before")
  }

  @Test("no target app means the retry is not attempted at all — never a failed retry")
  func noTargetAppMeansNoRetryAttempt() async throws {
    let captured = DeliveryRequestBox()
    let reads = SaveCountBox()
    let retrySeam = RetrySeamBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = nil
    context.targetElement = nil
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in
        reads.count += 1
        return Self.midSentenceCaret
      },
      focusedElementInTargetApp: { pid in
        retrySeam.callCount += 1
        retrySeam.lastPID = pid
        return nil
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(retrySeam.callCount == 0, "no pid to query with — the retry seam must never be called")
    #expect(reads.count == 0, "no element to read against without a target app")
    let request = try #require(captured.requests.first)
    #expect(request.targetElement == nil)
    #expect(request.repairedText == nil)
    #expect(request.targetElementIsRetried == false)
    #expect(outcome.caretContextOutcome == "no_target")
    #expect(outcome.caretCaptureRetried == false, "unattempted, not a failed attempt")
    #expect(outcome.caretCaptureRetryMs == nil)
  }

  @Test("a record-start capture that already succeeded is never retried")
  func existingTargetElementIsNeverRetried() async throws {
    let captured = DeliveryRequestBox()
    let reads = SaveCountBox()
    let retrySeam = RetrySeamBox()
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetApp = Self.stubTargetApp()
    let original = Self.stubCaretElement()
    context.targetElement = original
    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { element, _, _ in
        reads.count += 1
        #expect(element == original)
        return Self.midSentenceCaret
      },
      focusedElementInTargetApp: { pid in
        retrySeam.callCount += 1
        retrySeam.lastPID = pid
        return Self.stubCaretElement()
      })

    _ = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(retrySeam.callCount == 0, "the record-start capture already succeeded — no retry")
    #expect(reads.count == 1)
    #expect(
      context.targetElement == original, "the retry must not overwrite an already-present element")

    let request = try #require(captured.requests.first)
    #expect(request.targetElement == original)
    #expect(request.repairedText != nil)
    #expect(request.targetElementIsRetried == false)
    #expect(outcome.caretContextOutcome == "read_selected")
    #expect(outcome.caretCaptureRetried == false)
    #expect(outcome.caretCaptureRetryMs == nil)
  }

  @Test("an unreadable field yields no candidate, and today's payload still ships")
  func unreadableFieldFallsBackToTodaysPayload() async {
    // The accessibility read fails open. The distinction that matters is that it
    // produces NO candidate rather than a wrong one, and never blocks delivery.
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in nil })

    let outcome = await wiring.deliver("Review this before the meeting", .ordinary)

    #expect(outcome == .pasted, "an unreadable field must never cost the user their delivery")
    #expect(captured.requests.first?.repairedText == nil)
    #expect(captured.requests.first?.caretContext == nil)
    #expect(captured.requests.first?.legacyText == "Review this before the meeting ")
  }

  @Test("a later process refreshes canonicals and aliases never protect output")
  func laterProcessRefreshesSnapshotAndExcludesAliases() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()

    let steps = makeSteps()
    steps.wordCorrection.correctorVocabulary = CorrectorVocabulary(
      terms: [CustomWord(canonical: "Review")],
      generation: 1)

    let wiring = makeWiring(
      context: context,
      steps: steps,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    let first = try await wiring.processText("Review this before the meeting") {}
    _ = await wiring.deliver(first, .ordinary)

    steps.wordCorrection.correctorVocabulary = CorrectorVocabulary(
      terms: [CustomWord(canonical: "Other", aliases: ["Review"])],
      generation: 2)

    let second = try await wiring.processText("Review this before the meeting") {}
    _ = await wiring.deliver(second, .ordinary)

    try #require(captured.requests.count == 2)
    #expect(captured.requests[0].repairedText == "Review this before the meeting ")
    #expect(captured.requests[1].repairedText == "review this before the meeting ")
  }

  @Test("mid-word refusal carries its evidence but no contextual candidate")
  func midWordRefusalCarriesContextAndLegacyPayload() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()

    let midWord = PasteService.CaretContext(
      leftWindow: "sto",
      rightWindow: "re",
      selectionLocation: 3,
      selectionLength: 0,
      leftReachesDocumentStart: true)

    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in midWord })

    _ = await wiring.deliver("Store today", .ordinary)

    let request = try #require(captured.requests.first)
    // The evidence still travels, so a route can tell a deliberate refusal apart
    // from a field it could not read at all.
    #expect(request.caretContext == midWord)
    #expect(request.repairedText == nil)
    #expect(request.legacyText == "Store today ")
  }

  @Test("input that already ends in a space is not double-spaced through the wiring")
  func alreadySpacedInputIsNotDoubleSpaced() async throws {
    // Kept separate from the gate matrix so a failure says which property broke.
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let wiring = makeWiring(
      context: context,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    _ = await wiring.deliver("Review this before the meeting ", .ordinary)

    let request = try #require(captured.requests.first)
    #expect(request.legacyText == "Review this before the meeting ")
    #expect(request.repairedText == "review this before the meeting ")
  }

  @Test(
    "custom words added mid-dictation do not change a decision for text already in flight")
  func protectedSpellingsAreSnapshotAtProcessingStart() async throws {
    let captured = DeliveryRequestBox()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let steps = makeSteps()
    let wiring = makeWiring(
      context: context,
      steps: steps,
      deliverPaste: { request in
        captured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    // The vocabulary is EMPTY while this dictation is processed, so nothing
    // protects the leading word.
    #expect(steps.wordCorrection.correctorVocabulary.terms.isEmpty)
    let processed = try await wiring.processText("Review this before the meeting") {}

    // Now the user adds "Review" as a custom word — mid-dictation, exactly what
    // `CustomWordsPropagator` does when a settings edit lands. The words the
    // user is already saying must not be re-decided under them.
    steps.wordCorrection.correctorVocabulary = CorrectorVocabulary(
      terms: [CustomWord(canonical: "Review")], generation: 1)

    _ = await wiring.deliver(processed, .ordinary)

    let request = try #require(captured.requests.first)
    #expect(
      request.repairedText == "review this before the meeting ",
      "the late custom word must not retroactively protect this dictation")

    // Control, so the assertion above cannot pass for the wrong reason: with the
    // SAME vocabulary present from the start, the word is protected and the
    // candidate keeps its capital.
    let secondCaptured = DeliveryRequestBox()
    let secondContext = KernelSessionContext()
    secondContext.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    secondContext.targetElement = Self.stubCaretElement()
    let secondSteps = makeSteps()
    secondSteps.wordCorrection.correctorVocabulary = CorrectorVocabulary(
      terms: [CustomWord(canonical: "Review")], generation: 1)
    let secondWiring = makeWiring(
      context: secondContext,
      steps: secondSteps,
      deliverPaste: { request in
        secondCaptured.requests.append(request)
        return Self.deliveredResult
      },
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      seamCasingOracle: { _ in Self.testOracle })

    let secondProcessed = try await secondWiring.processText("Review this before the meeting") {}
    _ = await secondWiring.deliver(secondProcessed, .ordinary)

    let secondRequest = try #require(secondCaptured.requests.first)
    #expect(
      secondRequest.repairedText == "Review this before the meeting ",
      "a custom word present at processing time IS honoured")
  }

  // MARK: - Chat full stop (#5556)

  @Test("Casual mode: a second dictation in the same box offers the first one's full stop back")
  func secondCasualDictationRestoresTheFullStop() async throws {
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()
    let steps = makeSteps()
    steps.casualEnding.casualModeEnabled = true
    var field = ""
    var fallbackNext = false
    var requests: [PasteDeliveryRequest] = []
    let wiring = makeWiring(
      context: context, steps: steps,
      deliverPaste: { request in
        requests.append(request)
        if fallbackNext { return Self.clipboardResult }
        var result = Self.deliveredResult
        result.submittedPayload = request.fullStopJoin == nil ? .legacy : .fullStopJoin
        return result
      },
      readCaretContext: { _, _, _ in
        PasteService.CaretContext(
          leftWindow: String(field.suffix(20)), rightWindow: "",
          selectionLocation: field.utf16.count, selectionLength: 0,
          leftReachesDocumentStart: field.count <= 20)
      })
    func dictate(_ spoken: String) async throws -> PasteDeliveryRequest {
      let text = try await wiring.processText(spoken) {}
      _ = await wiring.deliver(text, .ordinary)
      return try #require(requests.last)
    }

    let first = try await dictate("I am running late.")
    #expect(first.legacyText == "I am running late ")
    #expect(first.fullStopJoin == nil)

    field = first.legacyText
    let second = try await dictate("The store is closed.")
    #expect(
      second.fullStopJoin
        == PasteService.FullStopJoin(text: "late. The store is closed ", replacedLength: 5))
    #expect(second.legacyText == "The store is closed ", "every other route keeps today's text")
    #expect(second.withoutClipboardRestore().fullStopJoin == second.fullStopJoin)

    // The joined text is what the third one continues.
    field = "I am running late. The store is closed "
    let third = try await dictate("Is that fine?")
    #expect(third.fullStopJoin?.text == "closed. Is that fine? ")

    // A question left nothing off, so nothing is owed.
    field += "Is that fine? "
    #expect(try await dictate("Thanks.").fullStopJoin == nil)

    // Casual mode off: today's behaviour, even with a full stop owed.
    field += "Thanks "
    steps.casualEnding.casualModeEnabled = false
    #expect(try await dictate("See you.").fullStopJoin == nil)

    // A failed paste ends the previous claim so a later dictation cannot inherit it.
    steps.casualEnding.casualModeEnabled = true
    field = ""
    field = try await dictate("I am running late.").legacyText
    fallbackNext = true
    _ = try await dictate("Hold on.")
    fallbackNext = false
    #expect(try await dictate("Are you ready?").fullStopJoin == nil)
  }

  @Test("A file name at the end is written as shown in Casual mode, and the next dictation does not type it again")
  func fileNameAtTheEndInCasualMode() async throws {
    let context = KernelSessionContext()
    context.config = .testDefault(
      autoPasteToActiveApp: true, smartInsertion: true, languageMode: .locked("en"))
    let box = Self.stubCaretElement()
    context.targetElement = box
    context.screenReader = await Self.editorScreen(box: box)
    context.screenNameDeadline = .seconds(60)
    let steps = makeSteps()
    steps.casualEnding.casualModeEnabled = true
    var field = ""
    var joins: [PasteService.FullStopJoin?] = []
    let wiring = makeWiring(
      context: context, steps: steps,
      deliverPaste: { request in
        joins.append(request.fullStopJoin)
        let pasted = request.allowedScreenTexts[.legacy] ?? request.legacyText
        field += pasted
        var result = Self.deliveredResult
        result.submittedPayload = .legacy
        result.submittedScreenVersion = request.screenVariant(of: (pasted, .legacy))
        return result
      },
      readCaretContext: { _, _, _ in
        PasteService.CaretContext(
          leftWindow: String(field.suffix(20)), rightWindow: "",
          selectionLocation: field.utf16.count, selectionLength: 0,
          leftReachesDocumentStart: field.count <= 20)
      })
    for spoken in ["Open session store dot swift and add a test to session store dot swift.", "We can close it today."] {
      _ = await wiring.deliver(try await wiring.processText(spoken) {}, .ordinary)
    }
    #expect(field.hasPrefix("Open SessionStore.swift and add a test to SessionStore.swift "))
    #expect(joins == [nil, nil], "the name of the screen stays out of the next text")
  }

  // MARK: - Snippet startup readiness (#4930 phase 6)

  /// The first take after launch can reach finalization before the snippet store has published.
  /// When this fails the user's first dictation pastes the trigger words instead of the
  /// snippet, or a stuck startup holds every paste.
  private static let emailSnippets = SnippetVocabulary(
    snippets: [Snippet(trigger: "my email address", expansion: "sam@example.com")],
    keyword: SnippetVocabulary.defaultKeyword, generation: 1)
  private static let spoken = "please email backslash my email address now"

  @Test("A take held at startup expands as soon as startup publishes; the wait is one bounded wait")
  func takeWaitsForStartupThenExpands() async throws {
    let deadline = ManualDeadline()
    let gate = deadline.gate()
    let steps = makeSteps()
    let wiring = makeWiring(steps: steps, snippetStartup: gate)
    let take = Task { try await wiring.processText(Self.spoken) {} }
    try await BoundedWait.until(deadline.reached)

    steps.snippetExpansion.snippetVocabulary = Self.emailSnippets
    gate.markReady()

    #expect(try await take.value.contains("sam@example.com"))
  }

  @Test("At the budget the take still delivers without expansion; once startup publishes, the next take expands")
  func expiredTakeDeliversThenLaterTakeExpands() async throws {
    let deadline = ManualDeadline()
    let gate = deadline.gate()
    let steps = makeSteps()
    steps.snippetExpansion.snippetVocabulary = Self.emailSnippets
    let wiring = makeWiring(steps: steps, snippetStartup: gate)
    let first = Task { try await wiring.processText(Self.spoken) {} }
    try await BoundedWait.until(deadline.reached)

    deadline.fire()
    let expired = try await first.value
    #expect(expired.contains("my email address") && !expired.contains("sam@example.com"))

    gate.markReady()
    #expect(try await wiring.processText(Self.spoken) {}.contains("sam@example.com"))
  }

  @Test("A take that ended while it waited does not process its text")
  func endedTakeIsNotProcessedAfterTheWait() async throws {
    let deadline = ManualDeadline()
    let gate = deadline.gate()
    let telemetry = KernelTelemetryState()
    telemetry.takeID = "first"
    let wiring = makeWiring(telemetryState: telemetry, snippetStartup: gate)
    let take = Task { try await wiring.processText(Self.spoken) {} }
    try await BoundedWait.until(deadline.reached)

    telemetry.takeID = "second"
    gate.markReady()

    await #expect(throws: CancellationError.self) { try await take.value }
  }

  // MARK: - Private helpers

  private func makeSteps(polish: LLMPolishStep? = nil) -> LimbSteps {
    LimbSteps(
      snippetExpansion: SnippetExpansionStep(),
      wordCorrection: WordCorrectionStep(),
      learnedWordCheck: LearnedWordCheckStep(),
      fillerRemoval: FillerRemovalStep(),
      emojiFormatter: EmojiFormatterStep(),
      inverseTextNormalization: InverseTextNormalizationStep(deadlines: .unbounded),
      englishSpelling: EnglishSpellingStep(target: .text),
      llmPolish: polish ?? LLMPolishStep(
        keychainManager: KeychainManager(), localPolishers: .llamaForTests),
      englishSpellingAfterPolish: EnglishSpellingStep(target: .polishedText),
      emojiRestore: EmojiRestoreStep(), casualEnding: CasualEndingStep())
  }

  private func makeWiring(
    outcome: KernelFinalizationOutcome = KernelFinalizationOutcome(),
    context: KernelSessionContext = KernelSessionContext(),
    steps: LimbSteps? = nil,
    save: @escaping @MainActor (Transcript, FinalizationDisposition) async throws
      -> FinishedTakePublication? = { _, _ in nil },
    deliverPaste: @escaping @MainActor (PasteDeliveryRequest) async -> PasteDeliveryResult = {
      _ in Self.deliveredResult
    },
    telemetryState: KernelTelemetryState = KernelTelemetryState(),
    snippetStartup: SnippetStartupGate = .alreadyReady,
    registry: PasteCompletionRegistry? = nil,
    currentTime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
    // Defaults to UNREADABLE, so every pre-existing test in this suite keeps
    // exactly today's behaviour and only tests that opt in see a candidate.
    readCaretContext: @escaping @MainActor (
      AXUIElement, TerminalResolutionBudget, ((TerminalContextRefusal) -> Void)?
    ) -> PasteService.CaretContext? = { _, _, _ in
      nil
    },
    // #1980 delivery-time retry seam. Defaults to "never recovers", so every
    // pre-existing test in this suite keeps exactly today's behaviour and
    // only a test that opts in observes a retry.
    focusedElementInTargetApp: @escaping @MainActor (pid_t) -> AXUIElement? = { _ in nil },
    // #1980 whole-diff review (P1) gate. Defaults to "usable", so every
    // existing retry-success test in this suite keeps treating its recovered
    // stub as adoptable; the dedicated non-text-recovery test opts into
    // `{ _ in false }` to prove the OTHER direction.
    isRetryTargetUsable: @escaping @MainActor (AXUIElement) -> Bool = { _ in true },
    // #3304 recorded-window check. Fails the test if asked: only a test that records a window
    // (`context.targetWindow`) may reach it, and that test passes its own answer.
    recoveredIsInRecordedWindow: @escaping @MainActor (AXUIElement, AXUIElement) -> Bool = {
      _, _ in
      Issue.record("unexpected recorded-window check without a recorded window")
      return false
    },
    // Delivery only ever runs after a transcription produced the text being
    // delivered, so the adapter it reads has a result by then. The default
    // stands in for exactly that state; language tests vary the code.
    adapter: (any ASREngineAdapter)? = nil,
    // Injected, never installed into the process-global runtime: mutating that
    // would race `SeamCasingOracleTests` under concurrent suite execution.
    //
    // Takes the resolved language (#1922) and ignores it by default, so every
    // pre-existing case keeps the one oracle it always had. A language-specific
    // case passes its own closure and reads the argument.
    seamCasingOracle: @escaping @MainActor (String?) -> SeamCasingOracle = { _ in
      Self.testOracle
    },
    releaseOracleLease: @escaping @Sendable () -> Void = {},
    // #1921 language-resolver seam. Defaults to the real resolver so every
    // pre-existing case keeps today's behaviour; the two deadline tests inject a
    // blocking one to drive the REAL 100 ms deadline into its timeout paths.
    resolveLanguage: (
      @Sendable (String?, Bool, String?, String, String) ->
        DictationLanguageResolver.Resolution
    )? = nil,
    // #2146 clipboard seam. FAIL-CLOSED on purpose, and the opposite of the
    // production default: reaching the real clipboard from a test must be an
    // explicit act, never something a test inherits by not mentioning it.
    //
    // Three tests in this suite used to write fixture text — including the
    // literal "hello" — to the process-global board, which is the developer's own
    // clipboard, and `restoreClipboard`'s change-count guard then declined to put
    // it back whenever a parallel suite had touched it. The founder lost copies to
    // this for months.
    //
    // A test that WANTS to observe the copy passes a recorder. A test that copies
    // without meaning to now fails here instead of silently damaging the machine.
    copyToClipboard: @escaping @MainActor (String, PasteService.WriteKind) -> Bool = { text, _ in
      Issue.record("unexpected clipboard copy: \(text)")
      return false
    },
    // #996: a runner whose executor runs BETWEEN the wiring's entry and its
    // language stamp, so a test can observe `processText`'s mid-chain state.
    // Defaults to the deterministic runner every other case uses.
    textProcessingRunner: TextProcessingRunner? = nil
  ) -> KernelFinalizationWiring {
    KernelFinalizationWiring(
      outcome: outcome,
      context: context,
      adapter: adapter ?? Self.transcribedEngine(),
      steps: steps ?? makeSteps(),
      // #989: deterministic executor — this suite asserts chain SEMANTICS
      // (ordering, side channels, delivery), never step timing. The
      // production `withThrowingTimeout` executor let full-suite MainActor
      // contention starve a short-budget limb (FillerRemoval, 50ms) past its
      // deadline, silently discarding its output and flaking the chain-order
      // test. Timeout behavior itself is covered by TextProcessingRunnerTests
      // and HeartPathIntegrationTests with the same fake.
      textProcessingRunner: textProcessingRunner
        ?? TextProcessingRunner(
          timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run),
      save: save,
      deliverPaste: deliverPaste,
      readCaretContext: readCaretContext,
      focusedElementInTargetApp: focusedElementInTargetApp,
      isRetryTargetUsable: isRetryTargetUsable,
      recoveredIsInRecordedWindow: recoveredIsInRecordedWindow,
      seamCasingOracle: seamCasingOracle,
      releaseOracleLease: releaseOracleLease,
      resolveLanguage: resolveLanguage
        ?? {
          DictationLanguageResolver.resolve(
            lockedLanguage: $0, engineDetectsLanguage: $1, engineReportedLanguage: $2,
            text: $3, surroundingText: $4)
        },
      pasteCompletionRegistry: registry,
      currentTime: currentTime,
      telemetryState: telemetryState,
      snippetStartup: snippetStartup,
      copyToClipboard: copyToClipboard)
  }

  /// Records what the copy-only branch asked to put on the clipboard.
  ///
  /// A stronger assertion than the old real-pasteboard read, which could only
  /// observe whatever survived the race between suites. This observes the call
  /// itself, so it proves WHAT was copied and HOW MANY times.
  @MainActor
  private final class ClipboardRecorder {
    private(set) var copies: [String] = []
    func record(_ text: String) -> Bool {
      copies.append(text)
      return true
    }
  }

  /// #2639. What the cascade was actually handed. Records the legacy payload rather than a
  /// call count, because the question is whether the NEWLINE survived the trip, and a count
  /// cannot answer that. Takes the String rather than the request: `legacyText` is main-actor
  /// isolated, so it is read at the call site inside the closure and handed over as a value.
  private final class PasteRequestRecorder {
    private(set) var legacyTexts: [String] = []
    func record(_ legacyText: String) { legacyTexts.append(legacyText) }
  }

  // MARK: Fallback metrics gate (#1624, widened #158)
  //
  // `KernelFinalizationWiring`'s real gate is `emitFallbackFields =
  // outcome.polishMetadata != nil || outcome.polishFallbackReason ==
  // "empty_output_floor" || outcome.llmProvider != nil` — drive it end to
  // end (store, THEN deliver, since deliver is what calls
  // updateTranscriptMetrics) rather than recomputing a simplified version of
  // the condition inside the test.

  @Test(
    "with no provider stamped at all, fallback reasons remain suppressed from metrics",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1624",
      "fallback metrics gate was recomputed inside its test"
    )
  )
  func unstampedFallbackReasonIsSuppressed() async throws {
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "original transcript text"
    outcome.polishMetadata = nil
    outcome.llmProvider = nil
    outcome.pipelineFellBackToRaw = true
    outcome.polishFallbackReason = "validator_discard"

    let wiring = makeWiring(outcome: outcome)
    try await wiring.store("original transcript text", UUID(), .ordinary)
    _ = await wiring.deliver("original transcript text", .ordinary)

    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishFellBackToRaw == nil)
    #expect(metrics.polishFallbackReason == nil)
  }

  @Test(
    "issue #158: a successful non-AFM provider call whose output was rejected now emits honestly"
  )
  func claudeSuccessfulCallWithRejectedOutputEmitsFallback() async throws {
    // Models the real production shape a successful "all other providers"
    // polish call leaves behind (LLMPolishStep.swift's success path stamps
    // llmProvider unconditionally, for every provider, not just AFM) — the
    // validator rejected the polished output and fell back to raw.
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "original transcript text"
    outcome.polishMetadata = nil
    outcome.llmProvider = "claude"
    outcome.pipelineFellBackToRaw = true
    outcome.polishFallbackReason = "validator_discard"

    let wiring = makeWiring(outcome: outcome)
    try await wiring.store("original transcript text", UUID(), .ordinary)
    _ = await wiring.deliver("original transcript text", .ordinary)

    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishFellBackToRaw == true)
    #expect(metrics.polishFallbackReason == "validator_discard")
  }

  @Test(
    "AFM metadata emits explicit false when polish did not fall back",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/1624",
      "fallback metrics gate was recomputed inside its test"
    )
  )
  func successfulAFMEmitsFalseFallback() async throws {
    let outcome = KernelFinalizationOutcome()
    outcome.rawText = "original transcript text"
    outcome.polishedText = "Polished transcript text."
    outcome.polishMetadata = PolishMetadata(filterTripped: nil, filterFellBackToRaw: false)
    outcome.pipelineFellBackToRaw = false
    outcome.polishFallbackReason = nil

    let wiring = makeWiring(outcome: outcome)
    try await wiring.store("Polished transcript text.", UUID(), .ordinary)
    _ = await wiring.deliver("Polished transcript text.", .ordinary)

    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.polishFilterTripped == nil)
    #expect(metrics.polishFellBackToRaw == false)
    #expect(metrics.polishFallbackReason == nil)
  }

  // MARK: - #1921 Chunk 2: the language/repair deadline handoff

  /// A resolution to hand the gate, distinct enough that its survival is visible.
  static let gateResolution = DictationLanguageResolver.Resolution(
    language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)

  @Test("#1921 The deadline gate's four phases, including the completed distinction")
  func deadlineGateFourPhaseMatrix() {
    // Obligation 10's third race order lives inside `withOffActorOrderedDeadline`, in the
    // gap between `await operation()` returning and `claim()` (`TaskTimeout.swift:193-195`).
    // No injected seam reaches it, and timing against the 100 ms boundary would be
    // a clock race. So that ordering is proven HERE, on the state machine itself,
    // and the production call site is verified structurally in the receipt.
    //
    // The `repair` versus `completed` distinction is the entire reason this gate
    // has four states rather than three: a three-state gate permanently disables a
    // word oracle that had already finished successfully.

    // Timeout while still resolving: nothing to report, nothing to disable.
    let resolving = LanguageRepairDeadlineGate()
    let fromResolving = resolving.timeOut()
    #expect(fromResolving.resolution == nil)
    #expect(fromResolving.shouldDisableOracle == false, "the oracle never ran")

    // Timeout while repair is running AND the oracle was genuinely consulted:
    // keep the resolution, disable.
    let running = LanguageRepairDeadlineGate()
    #expect(running.beginRepair(Self.gateResolution))
    #expect(
      running.beginOracleUse("dictionary") != nil,
      "an authorised repair may consult the oracle")
    let fromOracle = running.timeOut()
    #expect(fromOracle.resolution?.language == "en")
    #expect(fromOracle.resolution?.confidenceBucket == .ge90)
    #expect(fromOracle.shouldDisableOracle, "a genuinely stuck oracle must be disabled")

    // Timeout while repair is running but the oracle was NEVER touched.
    //
    // Integration review found this: `beginRepair` runs before
    // `CursorInsertionRepair.repair`, and repair has early exits and does its
    // spacing work before it ever consults the oracle. Arming on "repair began"
    // would permanently disable a healthy oracle that was never involved — the
    // exact harm this gate exists to prevent, moved one step later.
    //
    // Not reachable through the real wiring: the window is inside repair, and
    // forcing it would need either a production seam in `CursorInsertionRepair`
    // or a clock race. Proven here, on the state machine, like the completed
    // ordering above.
    let authorizedButUntouched = LanguageRepairDeadlineGate()
    #expect(authorizedButUntouched.beginRepair(Self.gateResolution))
    let fromUntouched = authorizedButUntouched.timeOut()
    #expect(
      fromUntouched.resolution?.language == "en",
      "the resolution still survives; only the disable decision differs")
    #expect(
      fromUntouched.shouldDisableOracle == false,
      "an oracle that was never consulted must not be punished for repair stalling")

    // Timeout after repair already returned: keep the resolution, do NOT disable.
    let completed = LanguageRepairDeadlineGate()
    #expect(completed.beginRepair(Self.gateResolution))
    #expect(completed.beginOracleUse("dictionary") != nil)
    completed.completeRepair()
    let fromCompleted = completed.timeOut()
    #expect(fromCompleted.resolution?.language == "en", "a finished run keeps its answer")
    #expect(
      fromCompleted.shouldDisableOracle == false,
      "a healthy oracle that already finished must NOT be disabled")

    // A second timeout is inert — and #1946 CHANGED what "inert" returns.
    //
    // The load-bearing invariant is unchanged and asserted first: a repeat must
    // never punish the oracle again. That is what "inert" was protecting.
    //
    // What changed is the second line. Before #1946 a repeat returned a nil
    // resolution, because the phase had become `.timedOut` and that case mapped
    // to nil. That was the old implementation's incidental behaviour, not a
    // required property — and for a DIAGNOSTIC it is the wrong one: the gate now
    // stores the frozen snapshot and hands back the SAME evidence, so two
    // readers can never be told two different things about one instant. A
    // recomputing repeat would also re-measure `oracleInFlightMs` against a
    // later clock. Asserting the new value rather than deleting the case,
    // because idempotent evidence is now a property worth freezing.
    let repeated = completed.timeOut()
    #expect(
      repeated.shouldDisableOracle == false,
      "a repeated timeout must never disable the oracle a second time")
    #expect(
      repeated.resolution?.language == "en",
      "and it must return the SAME frozen evidence, not a blank one (#1946)")

    // Repair can never start once the timeout owns the phase.
    let lateStart = LanguageRepairDeadlineGate()
    _ = lateStart.timeOut()
    #expect(
      lateStart.beginRepair(Self.gateResolution) == false,
      "a resolver the deadline could not preempt must not enter repair")

    // And an un-preempted repair ALREADY INSIDE the deadline must not reach the
    // oracle once the timeout has claimed the phase.
    //
    // Integration review round 2 found this. Cancellation "cannot preempt a
    // blocked thread" (`TaskTimeout.swift:200`), so a repair authorised before
    // the deadline keeps running after it. Without this refusal it walks into
    // the real word oracle after the timeout gave up, making exactly the
    // unbounded blocking call the deadline exists to bound.
    let lateOracle = LanguageRepairDeadlineGate()
    #expect(lateOracle.beginRepair(Self.gateResolution))
    let lateTimeout = lateOracle.timeOut()
    #expect(
      lateTimeout.shouldDisableOracle == false,
      "it had not been consulted at the moment the deadline fired")
    #expect(
      lateOracle.beginOracleUse("dictionary") == nil,
      "and it must be refused entry afterwards, not merely recorded")

    // `completeRepair` from a phase that never began is inert, not a promotion.
    let neverBegan = LanguageRepairDeadlineGate()
    neverBegan.completeRepair()
    let afterInertComplete = neverBegan.timeOut()
    #expect(afterInertComplete.resolution == nil)
    #expect(afterInertComplete.shouldDisableOracle == false)
  }

  @Test("#1921 The language resolution reaches the real transcript metrics")
  func languageResolutionReachesTranscriptMetrics() async throws {
    // The first hop of the telemetry chain, exercised through the REAL
    // `updateTranscriptMetrics` rather than by constructing an `ExecutionMetrics`
    // in the test — which would prove only that I can copy two strings.
    //
    // `document` / `f70to90` are deliberately distinctive: neither is a default,
    // and neither is what any other path would produce, so a hop that silently
    // dropped the value could not pass by coincidence.
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
    context.targetElement = Self.stubCaretElement()

    let wiring = makeWiring(
      outcome: outcome,
      context: context,
      readCaretContext: { _, _, _ in Self.midSentenceCaret },
      resolveLanguage: { _, _, _, _, _ in
        DictationLanguageResolver.Resolution(
          language: "de", learnLanguage: nil, source: .document, confidenceBucket: .f70to90)
      })

    let processed = try await wiring.processText("Review this before the meeting") {}
    try await wiring.store(processed, UUID(), .ordinary)
    let delivery = await wiring.deliver(processed, .ordinary)

    #expect(delivery == .pasted, "the normal non-timeout route must still deliver")
    #expect(outcome.languageResolutionSource == "document")
    #expect(outcome.languageConfidenceBucket == "f70to90")

    let metrics = try #require(outcome.transcript?.metrics, "delivery must produce metrics")
    #expect(
      metrics.languageResolutionSource == "document",
      "the value must survive the outcome -> ExecutionMetrics hop unchanged")
    #expect(metrics.languageConfidenceBucket == "f70to90")
  }

  @Test("#1921 A stalled LANGUAGE stage times out without disabling the word oracle")
  func languageStageTimeoutLeavesOracleEnabled() async throws {
    // Race order one, through the REAL deadline. Before #1921 language
    // resolution ran outside it entirely, so this stall had no bound at all.
    //
    // A language stall must not latch an unrelated, healthy component off for
    // the rest of the process. A naive "did the oracle begin" flag gets this
    // right only by luck, because cancellation here cannot preempt the blocked
    // call.
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.resetForTesting()
      SeamCasingOracleRuntime.installForTesting(Self.testOracle)
      #expect(
        Self.oracleIsAvailable(),
        "precondition: the oracle starts enabled, or this test cannot fail")

      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      let exited = DispatchSemaphore(value: 0)
      // Records WHY the blocking wait ended. Without it, `exited` fires whether
      // the test released the blocker or the five-second fail-safe expired, so
      // the fallback could silently become the normal path.
      let releaseOutcome = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()
      let captured = CapturedRequest()

      let wiring = makeWiring(
        outcome: outcome,
        context: context,
        deliverPaste: { request in
          captured.request = request
          return Self.deliveredResult
        },
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        resolveLanguage: { _, _, _, _, _ in
          entered.signal()
          // deadline-fallback: `release` is the signal; this bound only stops a defect hanging the suite
          let waited = release.wait(timeout: .now() + 5)
          releaseOutcome.withLock { $0 = waited }
          exited.signal()
          return DictationLanguageResolver.Resolution(
            language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)
        })

      let delivery = Task { await wiring.deliver("Warmer and summer starts.", .ordinary) }

      // Prove the ordering this test is NAMED for. Without it the case passes
      // even if the resolver is never reached at all.
      #expect(await awaitSignal(entered), "the resolver must have been entered before the deadline")

      _ = await delivery.value

      // Cleanup BEFORE any throwing assertion, so a failure below cannot strand
      // a blocked thread for the rest of the suite.
      release.signal()
      #expect(await awaitSignal(exited), "the blocked resolver must have exited")
      #expect(
        releaseOutcome.withLock { $0 } == .success,
        "it must have exited because we released it, not because the fail-safe expired")

      let request = try #require(captured.request, "the paste route must have been reached")
      #expect(
        request.repairedText == nil,
        "a timed-out repair must offer no candidate, only today's payload")
      #expect(
        request.legacyText == "Warmer and summer starts. ",
        "and that payload must be exactly today's, trailing space included")
      #expect(
        outcome.languageResolutionSource == "none",
        "nothing was resolved in time, and the field must say so rather than guess")
      #expect(outcome.languageConfidenceBucket == "none")
      #expect(
        Self.oracleIsAvailable(),
        "the oracle never ran, so the language stall must NOT have latched it off")
    }
  }

  @Test("#1921 A stalled ORACLE still latches, and the language answer survives")
  func oracleStageTimeoutLatchesAndKeepsResolution() async throws {
    // Race order two. Repair genuinely entered the oracle, so today's latching
    // must be preserved exactly — and the resolution the language stage already
    // produced must survive into telemetry rather than being reported as `none`,
    // which is what a gate without a payload would do.
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.resetForTesting()
      SeamCasingOracleRuntime.installForTesting(Self.testOracle)
      #expect(Self.oracleIsAvailable(), "precondition")

      let entered = DispatchSemaphore(value: 0)
      let release = DispatchSemaphore(value: 0)
      let exited = DispatchSemaphore(value: 0)
      let releaseOutcome = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let blockingOracle = SeamCasingOracle(
        unavailableReason: nil,
        dictionaryVerdict: { _ in
          entered.signal()
          // deadline-fallback: `release` is the signal; this bound only stops a defect hanging the suite
          let waited = release.wait(timeout: .now() + 5)
          releaseOutcome.withLock { $0 = waited }
          exited.signal()
          return .ordinary
        },
        isLearnedWord: { _ in false },
        isRecognizedName: { _, _ in false },
        isNoun: { _ in false })

      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()
      let captured = CapturedRequest()

      let wiring = makeWiring(
        outcome: outcome,
        context: context,
        deliverPaste: { request in
          captured.request = request
          return Self.deliveredResult
        },
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        seamCasingOracle: { _ in blockingOracle },
        resolveLanguage: { _, _, _, _, _ in
          DictationLanguageResolver.Resolution(
            language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)
        })

      let delivery = Task { await wiring.deliver("Review this before the meeting", .ordinary) }

      #expect(
        await awaitSignal(entered),
        "repair must have genuinely reached the oracle, not merely timed out near it")

      _ = await delivery.value

      release.signal()
      #expect(await awaitSignal(exited), "the blocked oracle must have exited")
      #expect(
        releaseOutcome.withLock { $0 } == .success,
        "it must have exited because we released it, not because the fail-safe expired")

      let request = try #require(captured.request, "the paste route must have been reached")
      #expect(request.repairedText == nil, "a timed-out repair offers no candidate")
      #expect(
        request.legacyText == "Review this before the meeting ",
        "and the delivered payload must be exactly today's")
      #expect(
        Self.oracleUnavailableReason() == .oracleTimedOut,
        "a genuinely stuck oracle must still be latched off, exactly as before #1921")
      #expect(
        outcome.languageResolutionSource == "dictation",
        "the language stage had already answered; the timeout must not erase it")
      #expect(outcome.languageConfidenceBucket == "ge90")
    }
  }

  @Test("#1946 The production casing snapshot reaches the oracle while the main actor is busy")
  func productionCasingSnapshotDoesNotWaitForTheMainActor() async throws {
    // The PRODUCTION default snapshot closure, which is why this case builds the
    // wiring directly instead of using `makeWiring`. That helper's injected
    // oracle seam is `@MainActor`, so it hops by construction and could never
    // pose this question. It is driven through the real `deliver` rather than
    // called on its own, because a default argument has no call site to grep:
    // testing the closure in isolation would leave "and the wiring uses it"
    // unproven.
    //
    // Shape. `resolveLanguage` runs inside the deadline's operation task, which
    // is off the main actor. It queues a block that OCCUPIES the main actor,
    // waits until that block is running, and only then returns. The oracle fetch
    // is the very next thing the operation does. A fetch that first waits for
    // the main actor can never reach the oracle here, so the consultation never
    // happens, so the occupying block ends on its fail-safe instead of on the
    // signal — which is what the shipped code did before #1946.
    //
    // Each precondition is its OWN expectation with its own message, because a
    // fixture that did not establish its scenario must not be read as an answer
    // about the code. Two review rounds landed on exactly that, one round apart.
    //
    // KNOWN LIMIT, stated rather than machined around. This is a scheduling
    // test. It asserts that the occupying block held the main actor before the
    // fetch and that the deadline had not already claimed, and both of those are
    // checkable. It CANNOT establish that the operation task got CPU between
    // `beginRepair` and the occupying block's bound, so a starved worker fails
    // this case against correct code. Healthy cost measured at 35-44 ms, so that
    // is rare; re-run once before reading a red here as the hop returning. An
    // earlier revision retried unstaged attempts three times, which added a
    // state machine without covering this case, and was deleted.
    //
    // It occupies the shared main actor, briefly when healthy and for the full
    // bound when not, so prefer running it alone when investigating a failure.
    try await withSeamCasingOracleExclusion {
      let mainOccupied = DispatchSemaphore(value: 0)
      let consulted = DispatchSemaphore(value: 0)
      let mainReleased = DispatchSemaphore(value: 0)
      // WHY each wait stopped, never merely that it stopped. A bare signal fires
      // on the fail-safe too, so the broken path would report what the fixed one
      // reports.
      let sawConsultation = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let occupiedMain = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)

      // Signals from `dictionaryVerdict` because the #1921 oracle-stall case
      // above already establishes that this text reaches that closure.
      SeamCasingOracleRuntime.resetForTesting()
      SeamCasingOracleRuntime.installForTesting(
        SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in
            consulted.signal()
            return .ordinary
          },
          isLearnedWord: { _ in false },
          isRecognizedName: { _, _ in false },
          isNoun: { _ in false }))
      #expect(
        Self.oracleIsAvailable(),
        "precondition: the installed oracle must come back available, or nothing can consult it")

      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()

      let wiring = KernelFinalizationWiring(
        outcome: outcome,
        context: context,
        adapter: Self.transcribedEngine(),
        steps: makeSteps(),
        textProcessingRunner: TextProcessingRunner(
          timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run),
        save: { _, _ in nil },
        deliverPaste: { _ in Self.deliveredResult },
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        // `seamCasingOracle` is deliberately NOT passed. The production default
        // is the subject of this case.
        resolveLanguage: { _, _, _, _, _ in
          DispatchQueue.main.async {
            mainOccupied.signal()
            // deadline-fallback: the consultation is the signal; this bound only
            // stops a defect hanging the suite.
            let waited = consulted.wait(timeout: .now() + 5)
            sawConsultation.withLock { $0 = waited }
            mainReleased.signal()
          }
          // deadline-fallback: the block reaching the main actor is the signal.
          // Its RESULT is kept and asserted below, because a block that arrives
          // AFTER the fetch would see `consulted` already signalled and report a
          // pass the code never earned.
          let occupied = mainOccupied.wait(timeout: .now() + 5)
          occupiedMain.withLock { $0 = occupied }
          return DictationLanguageResolver.Resolution(
            language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)
        },
        pasteCompletionRegistry: nil,
        copyToClipboard: { text, _ in
          Issue.record("unexpected clipboard copy: \(text)")
          return false
        })

      _ = await wiring.deliver("Review this before the meeting", .ordinary)

      #expect(
        await awaitSignal(mainReleased),
        "precondition: the occupying block must have finished, or this run measured nothing")
      #expect(
        occupiedMain.withLock { $0 } == .success,
        "precondition: the occupying block must hold the main actor BEFORE the fetch")
      #expect(
        outcome.languageResolutionSource == "dictation",
        """
        precondition: the 100 ms deadline must not have claimed before repair began. \
        The gate freezes without a resolution only in that case, and no fetch is \
        attempted, so the run says nothing about where the fetch would have run
        """)
      #expect(
        sawConsultation.withLock { $0 } == .success,
        """
        the production snapshot must reach the oracle while the main actor is \
        occupied; a fetch that first waits for the main actor cannot, and the \
        occupying block then ends on its fail-safe instead of on the consultation
        """)
    }
  }

  // MARK: - #1946 chunk 2 — the casing deadline off the main actor

  @Test("#1946 The casing timeout is handled while the main actor stays blocked")
  func casingTimeoutIsHandledWhileTheMainActorStaysBlocked() async throws {
    // The defect this chunk removes, stated as a schedule. A real oracle
    // consultation is in flight and the main actor is occupied for far longer
    // than the 100 ms budget. Under the shipped main-actor timer no timeout
    // handling could happen at all until the main actor was free again, so the
    // baseline failure is the ABSENCE of handling while the main actor is held,
    // never an assumed phase after cleanup.
    //
    // The observation happens entirely OFF the main actor, because the main
    // actor is exactly what is unavailable. It also releases both holds itself,
    // so a red cannot leave a blocked main actor behind for the rest of the run.
    //
    // KNOWN LIMIT, stated rather than machined around. This cannot establish
    // that the timer task got CPU inside its own bound, so a badly starved
    // machine fails it against correct code. Re-run once before reading a red
    // here as the fix regressing. It occupies the shared main actor, so prefer
    // running it alone when investigating a failure.
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.resetForTesting()

      let oracleEntered = DispatchSemaphore(value: 0)
      let releaseOracle = DispatchSemaphore(value: 0)
      let oracleExited = DispatchSemaphore(value: 0)
      let mainOccupied = DispatchSemaphore(value: 0)
      let releaseMain = DispatchSemaphore(value: 0)
      let mainReleased = DispatchSemaphore(value: 0)
      // WHY each wait ended, never merely that it ended. A bare signal fires on
      // the fail-safe too, so the broken path would report what the fixed one
      // reports.
      let occupiedMain = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let mainReleaseOutcome = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let latchSeen = OSAllocatedUnfairLock<Bool?>(initialState: nil)
      let decisionElapsedMs = OSAllocatedUnfairLock<Int?>(initialState: nil)

      SeamCasingOracleRuntime.installForTesting(
        SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in
            oracleEntered.signal()
            // deadline-fallback: `releaseOracle` is the signal; this bound only stops a defect hanging the suite
            _ = releaseOracle.wait(timeout: .now() + 20)
            oracleExited.signal()
            return .ordinary
          },
          isLearnedWord: { _ in false },
          isRecognizedName: { _, _ in false },
          isNoun: { _ in false }))
      #expect(
        Self.oracleIsAvailable(),
        "precondition: the installed oracle must come back available, or nothing can consult it")

      let started = ContinuousClock.now
      DispatchQueue.global().async {
        // Wait for the REAL consultation first, so the watcher cannot report a
        // latch that some earlier state produced.
        // deadline-fallback: the consultation is the signal; this bound only stops a defect hanging the suite
        guard oracleEntered.wait(timeout: .now() + 10) == .success else {
          releaseMain.signal()
          releaseOracle.signal()
          return
        }
        var seen = false
        // bounded poll: the latch is the signal; this bound only stops a defect hanging the suite
        for _ in 0..<600 {
          if casingLatchReason() == .oracleTimedOut {
            seen = true
            break
          }
          usleep(5_000)
        }
        // Copied to a `let` first: `withLock` takes an escaping closure, and a
        // captured `var` is not Sendable.
        let observed = seen
        latchSeen.withLock { $0 = observed }
        decisionElapsedMs.withLock { $0 = Int((ContinuousClock.now - started) / .milliseconds(1)) }
        // Cleanup ALWAYS, and here rather than in the test body, because the
        // test body cannot run while the main actor is held.
        releaseMain.signal()
        releaseOracle.signal()
      }

      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()
      let captured = CapturedRequest()

      let wiring = KernelFinalizationWiring(
        outcome: outcome,
        context: context,
        adapter: Self.transcribedEngine(),
        steps: makeSteps(),
        textProcessingRunner: TextProcessingRunner(
          timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run),
        save: { _, _ in nil },
        deliverPaste: { request in
          captured.request = request
          return Self.deliveredResult
        },
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        // `seamCasingOracle` and `releaseOracleLease` are deliberately NOT
        // passed. The production defaults are the subject of this case.
        resolveLanguage: { _, _, _, _, _ in
          DispatchQueue.main.async {
            mainOccupied.signal()
            // deadline-fallback: `releaseMain` is the signal; this bound only stops a defect hanging the suite
            let waited = releaseMain.wait(timeout: .now() + 20)
            mainReleaseOutcome.withLock { $0 = waited }
            mainReleased.signal()
          }
          // deadline-fallback: the block reaching the main actor is the signal.
          // Its RESULT is kept, because a block arriving after the consultation
          // would report a hold this run never had.
          let occupied = mainOccupied.wait(timeout: .now() + 5)
          occupiedMain.withLock { $0 = occupied }
          return DictationLanguageResolver.Resolution(
            language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)
        },
        pasteCompletionRegistry: nil,
        copyToClipboard: { text, _ in
          Issue.record("unexpected clipboard copy: \(text)")
          return false
        })

      let callerStarted = ContinuousClock.now
      _ = await wiring.deliver("Review this before the meeting", .ordinary)
      let callerElapsedMs = Int((ContinuousClock.now - callerStarted) / .milliseconds(1))

      #expect(
        await awaitSignal(mainReleased),
        "precondition: the occupying block must have finished, or this run measured nothing")
      #expect(
        occupiedMain.withLock { $0 } == .success,
        "precondition: the occupying block must hold the main actor BEFORE the consultation")
      #expect(
        outcome.languageResolutionSource == "dictation",
        """
        precondition: the deadline must not have claimed before repair began, or \
        no consultation was attempted and the run says nothing about the timer
        """)
      #expect(
        mainReleaseOutcome.withLock { $0 } == .success,
        """
        precondition: the main actor must have been held continuously until the \
        watcher released it, not freed by its own fail-safe
        """)

      // The product assertion. Wrapper waiting and the caller's ability to
      // continue are reported separately on purpose: the decision is bounded
      // here, the CALLER's return is not, and this chunk never claimed it would
      // be.
      #expect(
        latchSeen.withLock { $0 } == true,
        """
        the casing timeout must be handled while the main actor is unavailable. \
        Decision observed after \(decisionElapsedMs.withLock { $0 } ?? -1)ms; the \
        main-actor caller could not continue for \(callerElapsedMs)ms
        """)

      #expect(await awaitSignal(oracleExited), "the blocked consultation must have exited")
      let request = try #require(captured.request, "the paste route must have been reached")
      #expect(
        request.repairedText == nil,
        "a timed-out repair must offer no candidate, only today's payload")
    }
  }

  @Test("#1946 The casing lease is released without waiting for the main actor")
  func productionLeaseReleaseAllowsQueuedLanguagePreparationWhileMainActorIsBlocked() async throws {
    // The lease-release seam, folded into this chunk because it is the same
    // class as the timer: a release queued onto the main actor happens only when
    // the main actor is next free, and that is exactly when the NEXT language's
    // preparation can start. The user-visible cost is a second language staying
    // unprepared behind a decision that already finished.
    //
    // `SeamCasingRuntimeSerializationTests` already proves a lease blocks
    // preparation at the OWNER level. This case is about the WIRING's release,
    // which that one does not touch.
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.resetForTesting()

      let mainOccupied = DispatchSemaphore(value: 0)
      let releaseMain = DispatchSemaphore(value: 0)
      let mainReleased = DispatchSemaphore(value: 0)
      let preparationEntered = DispatchSemaphore(value: 0)
      let occupiedMain = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let mainReleaseOutcome = OSAllocatedUnfairLock<DispatchTimeoutResult?>(initialState: nil)
      let preparationSeenWhileMainHeld = OSAllocatedUnfairLock<Bool?>(initialState: nil)
      let leasesDuringPreparation = OSAllocatedUnfairLock<Int?>(initialState: nil)
      let leasesWhileGermanRefused = OSAllocatedUnfairLock<Int?>(initialState: nil)
      let germanRefusal = OSAllocatedUnfairLock<CursorInsertionRepair.CaseSkipReason?>(
        initialState: nil)
      let queuedGerman = OSAllocatedUnfairLock(initialState: false)

      SeamCasingOracleRuntime.setPreparationOverrideForTesting { _ in
        // REPORTS the production transition, never performs one: the drain has
        // genuinely started this builder, which is the fact under test.
        leasesDuringPreparation.withLock {
          $0 = SeamCasingOracleRuntime.outstandingLeasesForTesting()
        }
        preparationEntered.signal()
        return SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in .ordinary },
          isLearnedWord: { _ in false },
          isRecognizedName: { _, _ in false },
          isNoun: { _ in false })
      }
      defer { SeamCasingOracleRuntime.setPreparationOverrideForTesting(nil) }

      SeamCasingOracleRuntime.installForTesting(
        SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in
            // Once. Repair consults per word, and this stages a one-time
            // scenario rather than a per-word one.
            let first = queuedGerman.withLock { done -> Bool in
              if done { return false }
              done = true
              return true
            }
            guard first else { return .ordinary }
            // The English decision holds its lease right now, so a language that
            // has never been prepared must ENQUEUE and be refused.
            let german = SeamCasingOracleRuntime.snapshot(for: "de")
            germanRefusal.withLock { $0 = german.unavailableReason }
            leasesWhileGermanRefused.withLock {
              $0 = SeamCasingOracleRuntime.outstandingLeasesForTesting()
            }
            DispatchQueue.main.async {
              mainOccupied.signal()
              // deadline-fallback: `releaseMain` is the signal; this bound only stops a defect hanging the suite
              let waited = releaseMain.wait(timeout: .now() + 20)
              mainReleaseOutcome.withLock { $0 = waited }
              mainReleased.signal()
            }
            // deadline-fallback: the block reaching the main actor is the signal
            let occupied = mainOccupied.wait(timeout: .now() + 5)
            occupiedMain.withLock { $0 = occupied }
            return .ordinary
          },
          isLearnedWord: { _ in false },
          isRecognizedName: { _, _ in false },
          isNoun: { _ in false }))
      #expect(Self.oracleIsAvailable(), "precondition: English must be ready to lease")

      DispatchQueue.global().async {
        // deadline-fallback: the queued preparation is the signal; this bound only stops a defect hanging the suite
        let entered = preparationEntered.wait(timeout: .now() + 5)
        preparationSeenWhileMainHeld.withLock { $0 = entered == .success }
        releaseMain.signal()
      }

      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()

      let wiring = KernelFinalizationWiring(
        outcome: outcome,
        context: context,
        adapter: Self.transcribedEngine(),
        steps: makeSteps(),
        textProcessingRunner: TextProcessingRunner(
          timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run),
        save: { _, _ in nil },
        deliverPaste: { _ in Self.deliveredResult },
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        // Production `seamCasingOracle` AND production `releaseOracleLease`.
        // The release is the subject; injecting either would test the fixture.
        resolveLanguage: { _, _, _, _, _ in
          DictationLanguageResolver.Resolution(
            language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)
        },
        pasteCompletionRegistry: nil,
        copyToClipboard: { text, _ in
          Issue.record("unexpected clipboard copy: \(text)")
          return false
        })

      _ = await wiring.deliver("Review this before the meeting", .ordinary)

      #expect(
        await awaitSignal(mainReleased),
        "precondition: the occupying block must have finished")
      #expect(
        occupiedMain.withLock { $0 } == .success,
        "precondition: the occupying block must hold the main actor before the decision exits")
      #expect(
        germanRefusal.withLock { $0 } == .oracleWarming,
        "precondition: German must have enqueued behind the English lease")
      #expect(
        leasesWhileGermanRefused.withLock { $0 } == 1,
        "a REFUSED snapshot must take no lease, so the count stays at the one English holds")

      // The product assertion.
      #expect(
        preparationSeenWhileMainHeld.withLock { $0 } == true,
        """
        the queued language's preparation must be able to start while the main \
        actor is still blocked. A release queued onto the main actor cannot, and \
        the watcher then ends on its fail-safe instead of on the preparation
        """)
      #expect(
        mainReleaseOutcome.withLock { $0 } == .success,
        "the main actor must have been held until the watcher released it")
      #expect(
        leasesDuringPreparation.withLock { $0 } == 0,
        "no decision may still hold a lease while preparation is inside the shared checker")
      #expect(
        SeamCasingOracleRuntime.outstandingLeasesForTesting() == 0,
        "and the decision's own lease must be back")
    }
  }

  @Test(
    "#1946 A timed-out casing decision keeps its latch, its evidence and its neighbours' leases")
  func timedOutCasingDecisionPreservesLatchEvidenceAndLeases() async throws {
    // The preservation obligation. Casing's timeout execution and its
    // lease-release scheduling both change in this chunk, so what the timeout
    // protects has to be re-established rather than assumed. This one need not
    // fail on baseline; it is validated against mutations that remove the
    // protection (recipe on the test-hardening issue).
    //
    // Simulated: the external dictionary taking too long. Real: lease
    // acquisition, timeout handling, latching, snapshot reads, frozen-evidence
    // protection and cleanup. Nothing is reset or replaced after the timeout —
    // that would manufacture the outcome.
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.resetForTesting()

      let oracleEntered = DispatchSemaphore(value: 0)
      let releaseOracle = DispatchSemaphore(value: 0)
      let cleanupDone = DispatchSemaphore(value: 0)
      // Joined before this case leaves the exclusion. The reader polls for a
      // further stretch after cleanup signals, and the NEXT case resets the
      // runtime — an unjoined reader would then be taking snapshots against
      // somebody else's state and reporting them here.
      let readersDone = DispatchSemaphore(value: 0)
      let readerRefused = OSAllocatedUnfairLock<CursorInsertionRepair.CaseSkipReason?>(
        initialState: nil)
      let readersSawOnlyRefusals = OSAllocatedUnfairLock(initialState: true)
      let leasesAfterCleanup = OSAllocatedUnfairLock<Int?>(initialState: nil)

      SeamCasingOracleRuntime.installForTesting(
        SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in
            oracleEntered.signal()
            // deadline-fallback: `releaseOracle` is the signal; this bound only stops a defect hanging the suite
            _ = releaseOracle.wait(timeout: .now() + 20)
            return .ordinary
          },
          isLearnedWord: { _ in false },
          isRecognizedName: { _, _ in false },
          isNoun: { _ in false }))

      // The WITNESS lease, taken through the real decision API before the timed
      // attempt. Asserting zero leases after the abandoned decision unwinds
      // would MISS an extra release, because releasing at zero silently refuses.
      let witness = SeamCasingOracleRuntime.snapshot(for: "en")
      #expect(witness.isAvailable, "precondition: English must be ready to lease")
      #expect(SeamCasingOracleRuntime.outstandingLeasesForTesting() == 1)

      DispatchQueue.global().async {
        defer { readersDone.signal() }
        // deadline-fallback: the consultation is the signal; this bound only stops a defect hanging the suite
        guard oracleEntered.wait(timeout: .now() + 10) == .success else {
          releaseOracle.signal()
          return
        }
        // Real readers on the real API, racing the abandoned operation. Require
        // an observed refusal BEFORE the dictionary is released, so the refusal
        // cannot be an artefact of the operation having already finished.
        var refusal: CursorInsertionRepair.CaseSkipReason?
        // bounded poll: the latch is the signal; this bound only stops a defect hanging the suite
        for _ in 0..<600 {
          if let reason = casingLatchReason() {
            refusal = reason
            break
          }
          usleep(5_000)
        }
        let observedRefusal = refusal
        readerRefused.withLock { $0 = observedRefusal }
        releaseOracle.signal()
        // Now race the late completion and its cleanup. Every reader here must
        // still be refused: the latch outlives anything the abandoned call does.
        for _ in 0..<200 {
          if casingLatchReason() != .oracleTimedOut {
            readersSawOnlyRefusals.withLock { $0 = false }
            break
          }
          usleep(1_000)
        }
      }

      let outcome = KernelFinalizationOutcome()
      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()
      let captured = CapturedRequest()

      let wiring = KernelFinalizationWiring(
        outcome: outcome,
        context: context,
        adapter: Self.transcribedEngine(),
        steps: makeSteps(),
        textProcessingRunner: TextProcessingRunner(
          timeoutExecutor: FakeTimeoutExecutor(throwBelowSeconds: 0).run),
        save: { _, _ in nil },
        deliverPaste: { request in
          captured.request = request
          return Self.deliveredResult
        },
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        // The PRODUCTION release, plus a report that it finished. The signal
        // has to come from after the lease `defer`; the dictionary stub's own
        // return is too early, because authorisation completion, repair
        // completion and the `defer` all follow it.
        releaseOracleLease: {
          SeamCasingOracleRuntime.releaseDecisionLease()
          cleanupDone.signal()
        },
        resolveLanguage: { _, _, _, _, _ in
          DictationLanguageResolver.Resolution(
            language: "en", learnLanguage: "en", source: .dictation, confidenceBucket: .ge90)
        },
        pasteCompletionRegistry: nil,
        copyToClipboard: { text, _ in
          Issue.record("unexpected clipboard copy: \(text)")
          return false
        })

      _ = await wiring.deliver("Review this before the meeting", .ordinary)

      #expect(
        await awaitSignal(cleanupDone),
        "precondition: the abandoned operation must have unwound through its lease defer")
      #expect(
        await awaitSignal(readersDone),
        "precondition: the readers must finish before anything resets the runtime under them")
      leasesAfterCleanup.withLock { $0 = SeamCasingOracleRuntime.outstandingLeasesForTesting() }

      #expect(
        readerRefused.withLock { $0 } == .oracleTimedOut,
        "a reader after the timeout must be refused through the latch, not served")
      #expect(
        readersSawOnlyRefusals.withLock { $0 },
        "and the late completion must not un-latch the runtime for a later reader")
      #expect(
        leasesAfterCleanup.withLock { $0 } == 1,
        """
        the abandoned decision must release ONLY its own lease. The witness must \
        survive; releasing at zero silently refuses, so a bare zero here would \
        hide an extra release
        """)
      SeamCasingOracleRuntime.releaseDecisionLease()
      #expect(
        SeamCasingOracleRuntime.outstandingLeasesForTesting() == 0,
        "and the witness must be the thing that takes it back to zero")

      let request = try #require(captured.request, "the paste route must have been reached")
      #expect(
        request.repairedText == nil,
        "the frozen evidence must still say the repair produced no candidate")
      #expect(
        outcome.languageResolutionSource == "dictation",
        "and the resolution the language stage produced must survive the freeze")
    }
  }

  /// #1946 chunk 2 — the CONDITION on the lease release, which nothing bound.
  ///
  /// The operation's `defer` reads `if holdsOracleLease { releaseOracleLease() }`.
  /// `timedOutCasingDecisionPreservesLatchEvidenceAndLeases` drives a scenario whose
  /// snapshot comes back READY, so `holdsOracleLease` is true there and removing the
  /// condition changes nothing it can observe — measured 2026-09-09 on #2723's battery,
  /// where that mutant survived with not one test changing status. The row was not weak;
  /// the mutant was a no-op on the only path any case reached.
  ///
  /// **The condition is load-bearing exactly when the snapshot REFUSES.** Leases carry no
  /// identity, so `releaseDecisionLease()` decrements whichever decision currently holds
  /// the count. A decision that took no lease and released one anyway takes somebody
  /// else's, and the drain may then start preparing while that other decision is still
  /// inside the shared spell checker — the race the lease exists to close.
  ///
  /// The WITNESS is what makes an extra release visible: `releaseDecisionLease()` silently
  /// refuses at zero, so a count that starts at zero cannot show one.
  ///
  /// No timing, no semaphores, no main-actor occupancy. The refusal is injected through
  /// the wiring's own seam while the runtime keeps a real lease, so the two halves are
  /// independent by construction.
  @Test("#1946 a casing decision that took no lease releases none")
  func casingDecisionWithoutALeaseReleasesNothing() async throws {
    try await withSeamCasingOracleExclusion {
      SeamCasingOracleRuntime.resetForTesting()
      SeamCasingOracleRuntime.installForTesting(
        SeamCasingOracle(
          unavailableReason: nil,
          dictionaryVerdict: { _ in .ordinary },
          isLearnedWord: { _ in false },
          isRecognizedName: { _, _ in false },
          isNoun: { _ in false }))

      let witness = SeamCasingOracleRuntime.snapshot(for: "en")
      #expect(witness.isAvailable, "precondition: English must be ready to lease")
      #expect(
        SeamCasingOracleRuntime.outstandingLeasesForTesting() == 1,
        "precondition: the witness must hold a lease, or an extra release is invisible")

      let context = KernelSessionContext()
      context.config = .testDefault(autoPasteToActiveApp: true, smartInsertion: true)
      context.targetElement = Self.stubCaretElement()
      let wiring = makeWiring(
        context: context,
        readCaretContext: { _, _, _ in Self.midSentenceCaret },
        // The refusal is the whole scenario: no lease is taken, so nothing is owed.
        seamCasingOracle: { _ in .unavailable(.oracleWarming) },
        // The PRODUCTION release, not a no-op — a no-op seam could not tell the two
        // code shapes apart, which is how this went unbound in the first place.
        releaseOracleLease: { SeamCasingOracleRuntime.releaseDecisionLease() })

      _ = await wiring.deliver("Review this before the meeting", .ordinary)

      #expect(
        SeamCasingOracleRuntime.outstandingLeasesForTesting() == 1,
        """
        a decision that never took a lease must release none; releasing unconditionally \
        decrements the witness, which is another decision's count
        """)

      SeamCasingOracleRuntime.releaseDecisionLease()
    }
  }

}

/// Hand-advanced logical clock for the tick-rate test. Local `@MainActor` copy:
/// the `ManualClock` in `LoadProgressWatcherTests` is `private` to that suite and
/// cannot be reused. Satisfies the `@MainActor () -> TimeInterval` clock seam.
@MainActor
private final class ManualClock {
  private(set) var now: TimeInterval = 0
  func advance(by seconds: TimeInterval) { now += seconds }
}

/// #1946 chunk 2. Reads the casing runtime's latch through the REAL decision
/// API, from whatever thread calls it, without ever stranding a lease.
///
/// Free-standing and nonisolated because the observation has to happen OFF the
/// main actor — the property under test is that the timeout is handled while
/// the main actor is unavailable, so a `@MainActor` probe could not run at the
/// moment that matters. `snapshot(for:)` is the production read and takes a
/// decision lease when it answers ready; a probe that kept one would stop every
/// later language preparing.
private func casingLatchReason(
  _ base: String = "en"
) -> CursorInsertionRepair.CaseSkipReason? {
  let oracle = SeamCasingOracleRuntime.snapshot(for: base)
  if oracle.isAvailable { SeamCasingOracleRuntime.releaseDecisionLease() }
  return oracle.unavailableReason
}

private enum WiringTestError: Error { case storage }

/// Awaits a `DispatchSemaphore` WITHOUT occupying the caller's actor.
///
/// The blocking side of these tests is a synchronous production closure, so a
/// semaphore is the only thing it can signal. But `DispatchSemaphore.wait` is
/// unavailable from an async context, and waiting on the `@MainActor` test body
/// would block the very actor `deliver` needs to make progress — a guaranteed
/// deadlock rather than a slow test.
///
/// So the wait happens on a global queue and the result comes back through a
/// continuation. The SIGNAL is the semaphore; the bound is a fail-safe so a
/// defect fails one case instead of hanging the suite.
private func awaitSignal(_ semaphore: DispatchSemaphore) async -> Bool {
  await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
    DispatchQueue.global().async {
      // deadline-fallback: the semaphore is the signal; this bound is the fail-safe
      continuation.resume(returning: semaphore.wait(timeout: .now() + 5) == .success)
    }
  }
}

/// Captures the real delivery request so a timeout test can assert on the
/// payload that ACTUALLY reached the paste route, rather than on the outcome
/// fields alone. `@MainActor` because `deliverPaste` is.
@MainActor
private final class CapturedRequest {
  var request: PasteDeliveryRequest?
}

/// Deterministic polisher for the #1022 short-dictation test: enables the
/// polish step (provider set, connector mocked) so the persisted nil can only
/// come from the too-short gate. If the gate ever let the short input through,
/// the test would see "canned polish output" persisted instead of nil.
private struct CannedPolisher: TranscriptPolisher {
  var output = "canned polish output"
  var expectedInstruction: String? = nil
  /// Everything the polish was given.
  var sent: OSAllocatedUnfairLock<[String]>? = nil

  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    if let expectedInstruction {
      #expect(instructions.systemPrompt.contains(expectedInstruction))
    }
    sent?.withLock { $0 += [text + "\n" + instructions.systemPrompt] }
    return LLMResult(polishedText: output)
  }
}

@MainActor
private final class SignalFlag {
  var fired = false
}

@MainActor
private final class SaveCountBox {
  var count = 0
  var last: Transcript?
}

/// Captures how the #1980 delivery-time retry seam was called, plus a
/// deterministic fake clock so `caretCaptureRetryMs` is a real, nonzero,
/// non-flaky advance rather than a real wall-clock read.
@MainActor
private final class RetrySeamBox {
  var callCount = 0
  var lastPID: pid_t?
  private var clock: TimeInterval = 0
  func tick() -> TimeInterval {
    clock += 1
    return clock
  }
}

@MainActor
private final class DeliveredPayloadBox {
  var payloads: [String] = []
}

@MainActor
private final class RestoreFlagBox {
  var value: Bool?
}

/// The whole delivery request, not just its text. Chunk 6 transports three
/// things now, so a box that keeps only the payload cannot see the other two.
@MainActor
private final class DeliveryRequestBox {
  var requests: [PasteDeliveryRequest] = []
}

/// #3304: every recorded-window check the retry asked, as (recovered field, recorded window).
@MainActor
private final class WindowCheckBox {
  var calls: [(AXUIElement, AXUIElement)] = []
}

/// Cancels mid-polish. The runner absorbs this silently rather than surfacing
/// it, so the heart path continues with the pre-step text.
private struct CancellingPolisher: TranscriptPolisher {
  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    throw CancellationError()
  }
}

/// Fails every polish, so the chain surfaces the error and the heart path
/// still delivers the raw words.
private struct ThrowingPolisher: TranscriptPolisher {
  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    throw WiringTestError.storage
  }
}

/// #5005: fails with one chosen error, so a test can drive a typed provider outcome.
private struct ErrorPolisher: TranscriptPolisher {
  let error: any Error

  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    throw error
  }
}

/// #1914: succeeds and returns nothing, which is what drives #1358's
/// empty-output recovery. Distinct from `ThrowingPolisher`: this one COMPLETES,
/// so every carrier link runs and only finalization decides it was a skip.
private struct EmptyPolisher: TranscriptPolisher {
  func polish(
    text: String,
    instructions: PolishInstructions,
    config: LLMProviderConfig,
    onToken: (@Sendable (String) -> Void)?
  ) async throws -> LLMResult {
    LLMResult(polishedText: "")
  }
}

@MainActor
private final class SavedTranscriptBox {
  var transcript: Transcript?
}

// MARK: - #2614 cleanup language reaches the transcript metrics

@MainActor
extension KernelFinalizationWiringTests {

  @Test("#2614 the cleanup language, its source and bucket reach the transcript metrics")
  func cleanupLanguageReachesMetrics() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    // The default fake adapter is Parakeet-class (no language detection) and stamps
    // "en" on its result; the resolver refuses that constant and reads the text.
    let wiring = makeWiring(outcome: outcome, context: context)

    let german = "Ich gehe heute Abend zum See und danach in die Stadt zurück."
    let text = try await wiring.processText(german) {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)

    #expect(outcome.cleanupLanguage == "de")
    #expect(outcome.cleanupLanguageSource == "dictation")
    #expect(outcome.cleanupLanguageBucket == "ge90")
    // German has a registered rule set (#1677): the take runs the German language route, so no
    // ITN skip reason is recorded.
    #expect(outcome.itnSkipReason == nil, "a resolved German take runs the German language route")

    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.cleanupLanguage == "de")
    #expect(metrics.cleanupLanguageSource == "dictation")
    #expect(metrics.cleanupLanguageBucket == "ge90")
    #expect(metrics.itnSkipReason == nil)
  }

  @Test("#2614 the live wiring hands a detecting engine's answer to the chain: ITN runs on English")
  func detectingEngineAnswerReachesTheChain() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let engine = Self.transcribedEngine(language: "en")
    engine.detectsLanguage = true
    let wiring = makeWiring(outcome: outcome, context: context, adapter: engine)

    let text = try await wiring.processText("the budget is seventy eight thousand dollars") {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)

    #expect(text.contains("78,000"), "\(text)")
    #expect(outcome.itnRan == true)
    #expect(outcome.itnSkipReason == nil)
    #expect(outcome.cleanupLanguage == "en")
    #expect(outcome.cleanupLanguageSource == "engine")
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.cleanupLanguageSource == "engine")
  }
}

// MARK: - #996 the outcome holds THIS take's language

@MainActor
extension KernelFinalizationWiringTests {

  @Test(
    "#996 a delivered paste emits one event, and the outcome holds the take's resolved language"
  )
  func deliveredTakeHoldsItsLanguage() async throws {
    let registry = PasteCompletionRegistry()
    let observer = CapturingObserver()
    registry.subscribe(observer)
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(outcome: outcome, context: context, registry: registry)

    let german = "Ich gehe heute Abend zum See und danach in die Stadt zurück."
    let text = try await wiring.processText(german) {}
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)

    #expect(outcome.cleanupLanguage == "de")
    #expect(observer.events.count == 1)
    #expect(outcome.learnLanguage == "de")
    // The delivered payload carries the paste-time trailing space, as
    // `completionEventOnDelivered` already pins.
    #expect(observer.events.first?.pastedText == text + " ")
  }

  @Test("#996 the previous take's language is cleared at processText entry, before any limb runs")
  func cleanupLanguageClearedAtEntry() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    // Observed from the executor seam: it runs once per limb, so the first call
    // is strictly after the entry clear and strictly before the stamp.
    @MainActor final class Probe {
      var seen: [String?] = []
    }
    let probe = Probe()
    let runner = TextProcessingRunner(timeoutExecutor: { _, op in
      probe.seen.append(outcome.cleanupLanguage)
      return try await op()
    })
    let wiring = makeWiring(outcome: outcome, context: context, textProcessingRunner: runner)

    let german = "Ich gehe heute Abend zum See und danach in die Stadt zurück."
    _ = try await wiring.processText(german) {}
    #expect(outcome.cleanupLanguage == "de")
    #expect(outcome.cleanupLanguageSource != nil && outcome.cleanupLanguageBucket != nil)
    probe.seen.removeAll()

    // Take two on the SAME outcome: every limb of the second take sees nil,
    // never the first take's "de".
    let english = "please send the invoice to the client before the meeting tomorrow"
    _ = try await wiring.processText(english) {}
    #expect(probe.seen.isEmpty == false, "the executor ran at least one limb")
    #expect(probe.seen.allSatisfy { $0 == nil }, "\(probe.seen)")
    #expect(outcome.cleanupLanguage == "en")
  }
}

// MARK: - #2450 the spoken-punctuation facts reach the transcript metrics

@MainActor
extension KernelFinalizationWiringTests {

  /// The default fake adapter is Parakeet-class: no language detection, so the resolver reads the
  /// text, exactly as in the #2614 rows above. The switch is turned ON on the step the wiring uses.
  private func punctuationSteps() -> LimbSteps {
    let steps = makeSteps()
    steps.inverseTextNormalization.spokenPunctuation = SpokenPunctuationSettings(
      enabled: true, startWordOverrides: [:], englishPeriodWord: true)
    return steps
  }

  @Test(
    "#2450 a German take's punctuation status and count travel from the step to the transcript metrics"
  )
  func punctuationFactsReachMetrics() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(outcome: outcome, context: context, steps: punctuationSteps())

    let german = "Ich gehe heute Abend zum See und danach in die Stadt zurück Diktiere Punkt"
    let text = try await wiring.processText(german) {}
    #expect(text == "Ich gehe heute Abend zum See und danach in die Stadt zurück.")
    // Hop 1 and 2: the step's run outcome reached the finalization outcome.
    #expect(outcome.cleanupLanguage == "de")
    #expect(outcome.punctuationStatus == "rewrote")
    #expect(outcome.punctuationRulesFired == 1)
    #expect(outcome.punctuationLanguage == "de")
    #expect(outcome.punctuationResolutionSource == "dictation")

    // Hop 3: the metrics the transcript stores, written when the take is delivered (the same
    // order the #2614 rows above use).
    try await wiring.store(text, UUID(), .ordinary)
    _ = await wiring.deliver(text, .ordinary)
    let metrics = try #require(outcome.transcript?.metrics)
    #expect(metrics.punctuationStatus == "rewrote")
    #expect(metrics.punctuationRulesFired == 1)
    #expect(metrics.punctuationLanguage == "de")
    #expect(metrics.punctuationResolutionSource == "dictation")
  }

  @Test("#2450 a German take with no command reports ran_no_match and a zero count")
  func noCommandReportsRanNoMatch() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(outcome: outcome, context: context, steps: punctuationSteps())

    _ = try await wiring.processText("Ich gehe heute Abend zum See und danach in die Stadt zurück.")
    {}
    #expect(outcome.punctuationStatus == "ran_no_match")
    #expect(outcome.punctuationRulesFired == 0)
  }

  @Test("#2450 a later English take on the same outcome carries no punctuation fields")
  func nothingRidesALaterTake() async throws {
    let outcome = KernelFinalizationOutcome()
    let context = KernelSessionContext()
    context.config = .testDefault(autoPasteToActiveApp: true)
    let wiring = makeWiring(outcome: outcome, context: context, steps: punctuationSteps())

    _ = try await wiring.processText(
      "Ich gehe heute Abend zum See und danach in die Stadt zurück Diktiere Punkt"
    ) {}
    #expect(outcome.punctuationStatus == "rewrote")

    _ = try await wiring.processText(
      "please send the invoice to the client before the meeting tomorrow"
    ) {}
    #expect(outcome.cleanupLanguage == "en")
    #expect(outcome.punctuationStatus == nil)
    #expect(outcome.punctuationRulesFired == nil)
    #expect(outcome.punctuationLanguage == "en", "the English route names its language")
    #expect(outcome.punctuationResolutionSource == outcome.cleanupLanguageSource)
  }
}
