import EnviousWisprASR
import EnviousWisprCore
@testable import EnviousWisprLLM
import CoreGraphics
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline
import EnviousWisprServices

/// Test-only migration of existing per-piece stubs to the required producer contract.
/// Production forwards directly to FileImportRunner's multipart API.
@MainActor
func serialFileImportTestProcessor(
  _ processPart: @escaping @MainActor (String, String?) async throws -> FileImportRunner.PartOutcome
) -> FileImportCoordinator.ProcessParts {
  { pieces, language, emit in
    for (index, piece) in pieces.enumerated() {
      try Task.checkCancellation()
      let outcome: FileImportRunner.PartOutcome
      do { outcome = try await processPart(piece, language) }
      catch is CancellationError { throw CancellationError() }
      catch { outcome = FileImportRunner.PartOutcome(text: piece, polishedText: nil) }
      try Task.checkCancellation()
      guard emit(index, outcome) else { throw CancellationError() }
    }
  }
}

/// #2648 — the state machine behind Transcribe a File.
///
/// **When this fails, the user presses Stop and the screen carries on, or presses Stop and a dictation
/// is admitted while their import is still inside the polish server, or picks a second file and gets the
/// first one's transcript.** Product coverage.
@Suite(.tags(.productOutcome))
@MainActor
struct FileImportCoordinatorTests {

  // MARK: - A controllable part processor

  /// Lets a row hold a part inside the runner for as long as it wants, which is the only way to observe
  /// the property that matters: Stop changes the screen at once, and the claim waits for the work.
  /// Counts calls made from a `@Sendable` closure. Same shape as `PartGate`
  /// below: a plain captured var is refused by strict concurrency, and a lock
  /// here would be a second way of doing what the suite already does once.
  private actor CallCounter {
    private var count = 0
    func record() { count += 1 }
    var value: Int { count }
  }

  private actor PartGate {
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var enteredCount = 0
    private var arrivalCount = 0

    var entered: Int { enteredCount }

    /// Counts a caller REACHING the gate and returns its 1-based position (#2779).
    ///
    /// **Separate from `entered`, and the separation is the bug this fixes.** `entered`
    /// counts callers that are BLOCKED, and it only moves inside `wait()`. A caller that
    /// asks `entered >= 1` before anybody has waited always reads 0, skips the wait, and
    /// leaves the counter at 0 for the next caller — so a gate written that way never
    /// blocks anything, and the test around it passes or fails purely on scheduling.
    /// Ask "am I the first to arrive", never "is anyone already blocked".
    func arrive() -> Int {
      arrivalCount += 1
      return arrivalCount
    }

    func wait() async {
      enteredCount += 1
      await withCheckedContinuation { continuations.append($0) }
    }

    func releaseAll() {
      let held = continuations
      continuations = []
      for continuation in held { continuation.resume() }
    }
  }

  /// A plain counter for rows that only need to know how many times something ran.
  private actor Counter {
    private var value = 0
    var count: Int { value }
    func bump() { value += 1 }
  }

  /// A decoded file of a given length, with plausible metadata. The Upload step
  /// shows every one of these fields, so a fixture that returned only samples
  /// could not exercise the screen the user actually sees.
  nonisolated private static func decoded(seconds: Double) -> AudioFileDecoder.Decoded {
    AudioFileDecoder.Decoded(
      samples: Array(repeating: 0.1, count: Int(seconds * 16_000)),
      seconds: seconds, byteCount: Int64(seconds * 32_000), codec: "AAC",
      sampleRate: 44_100, channelCount: 1)
  }

  private static func outcome(_ text: String) -> FileImportRunner.PartOutcome {
    FileImportRunner.PartOutcome(text: text, polishedText: text)
  }

  private func makeCoordinator(
    lease: EngineLease,
    decode: @escaping @Sendable (URL) async throws -> AudioFileDecoder.Decoded = { _ in
      Self.decoded(seconds: 1.0)
    },
    transcribe: @escaping @MainActor ([Float]) async throws -> String = { _ in "One. Two. Three." },
    /// #2918: an engine that reports progress through the run's sink; when given it replaces
    /// `transcribe`.
    transcribeWithProgress: (@MainActor ([Float], @escaping @MainActor @Sendable (Double) -> Void) async throws -> String)? = nil,
    /// The engine's reported language, which most rows do not care about.
    engineLanguage: String? = nil,
    processPart: @escaping @MainActor (String) async throws -> FileImportRunner.PartOutcome = {
      Self.outcome($0)
    },
    beginRun: @escaping @MainActor () -> FileImportCoordinator.RunConfiguration = {
      FileImportCoordinator.RunConfiguration(
        polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
        ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
    },
    engineSelectionSettled: @escaping @MainActor () -> Bool = { true },
    ensureEngineReady: @escaping @MainActor () async -> FileImportCoordinator.EngineReadiness = {
      .ready
    },
    onEngineReleased: @escaping @MainActor () -> Void = {},
    processPartsOverride: FileImportCoordinator.ProcessParts? = nil,
    onHistoryUpdate: @escaping @MainActor () -> Void = {},
    readStill: @escaping @Sendable (URL) async -> CGImage? = { _ in nil }
  ) -> FileImportCoordinator {
    FileImportCoordinator(
      decode: decode,
      readStill: readStill,
      // The rows above pass a plain text closure; the language rides alongside
      // it so a row that does not care about language never mentions one.
      transcribe: { samples, _, onProgress, _ in
        let text: String
        if let transcribeWithProgress {
          text = try await transcribeWithProgress(samples, onProgress)
        } else {
          text = try await transcribe(samples)
        }
        return ASRResult(
          text: text, language: engineLanguage, duration: 0,
          processingTime: 0, backendType: .parakeet)
      },
      engineAdmission: .live(lease: lease, as: .fileImport),
      engineSelectionSettled: engineSelectionSettled,
      ensureEngineReady: { _ in await ensureEngineReady() },
      onEngineReleased: onEngineReleased,
      beginRun: { _ in beginRun() },
      // History is SIMULATED here, deliberately: these rows are about the run, and
      // `FileImportHistoryTests` owns what reaches History. A no-op save that reports
      // success is the explicit statement of that, not a default.
      saveToHistory: { _ in },
      updateHistoryRow: { _ in onHistoryUpdate(); return true },
      mergeSpeakerFields: { _, _, _, _ in true },
      historyRowExists: { _ in true },
      processParts: processPartsOverride ?? serialFileImportTestProcessor { part, _ in try await processPart(part) })
  }

  /// Drives a coordinator to a finished document, so a test about what happens
  /// AFTER a run does not restate the run.
  private func finishedCoordinator(
    lease: EngineLease,
    transcribe: @escaping @MainActor ([Float]) async throws -> String = { _ in
      "One. Two. Three."
    },
    onEngineReleased: @escaping @MainActor () -> Void = {}
  ) async -> FileImportCoordinator {
    let coordinator = makeCoordinator(
      lease: lease, transcribe: transcribe, onEngineReleased: onEngineReleased)
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    await settleUntil { coordinator.isEngineHeld == false }
    return coordinator
  }

  @Test("Unexpected bulk failure and invalid/incomplete rosters keep accepted parts and every remaining source piece",
    arguments: ["throws", "incomplete", "duplicate", "order", "range"])
  func bulkFailurePreservesRoster(kind: String) async throws {
    struct Failed: Error {}
    let finished = BoundedWait.Signal()
    let raw = (0..<450).map { "word\($0)" }.joined(separator: " ")
    var supplied: [String] = []
    let coordinator = makeCoordinator(
      lease: EngineLease(), transcribe: { _ in raw }, onEngineReleased: { finished.fire() },
      processPartsOverride: { pieces, _, emit in
        supplied = pieces
        #expect(pieces.count == 3)
        if kind == "order" || kind == "range" {
          #expect(emit(kind == "order" ? 1 : pieces.count, Self.outcome("WRONG")) == false)
          #expect(emit(0, Self.outcome("LATE")) == false)
          return
        }
        #expect(emit(0, Self.outcome("Kept first result.")))
        if kind == "throws" { throw Failed() }
        if kind == "duplicate" {
          #expect(emit(0, Self.outcome("WRONG")) == false)
          #expect(emit(1, Self.outcome("LATE")) == false)
          throw CancellationError()
        }
      })
    coordinator.choose(url: Self.anyURL)
    try #require(await settleUntil { if case .ready = coordinator.state { return true }; return false })
    coordinator.start()
    try await BoundedWait.until(finished)
    #expect(coordinator.state == .finished)
    #expect(coordinator.parts.map(\.id) == [0, 1, 2])
    let kept = kind == "order" || kind == "range" ? 0 : 1
    if kept == 1 { #expect(coordinator.parts[0].text == "Kept first result.") }
    #expect(Array(coordinator.parts.dropFirst(kept).map(\.text)) == Array(supplied.dropFirst(kept)))
    #expect(coordinator.parts.dropFirst(kept).allSatisfy { $0.isUnpolished && $0.polishWasAttempted })
  }

  @Test("A multipart dependency completing after Stop cannot append or save, and the claim waits for exit")
  func lateBulkCompletionAfterStop() async throws {
    let lease = EngineLease()
    let entered = BoundedWait.Signal(); let release = BoundedWait.Signal(); let exited = BoundedWait.Signal()
    var writes = 0; var lateAccepted: Bool?
    let coordinator = makeCoordinator(
      lease: lease, onEngineReleased: { exited.fire() },
      processPartsOverride: { pieces, _, emit in
        entered.fire()
        try await BoundedWait.until(release)
        // Deliberately ignore cancellation: the coordinator must reject this independently.
        lateAccepted = emit(0, Self.outcome(pieces[0]))
      }, onHistoryUpdate: { writes += 1 })
    defer { release.fire() }
    coordinator.choose(url: Self.anyURL)
    try #require(await settleUntil { if case .ready = coordinator.state { return true }; return false })
    coordinator.start()
    try await BoundedWait.until(entered)
    coordinator.stop()
    let writesAtStop = writes
    #expect(coordinator.state == .stopped)
    #expect(lease.isBusy)
    release.fire()
    try await BoundedWait.until(exited)
    #expect(lateAccepted == false)
    #expect(coordinator.parts.isEmpty)
    #expect(writes == writesAtStop)
    #expect(lease.isBusy == false)
    #expect(coordinator.state == .stopped)
  }

  // MARK: - The engine the user picked has to be the engine that runs

  /// **Set up promises an engine by name.** Choosing All Languages
  /// without its model downloaded leaves the app's active engine unchanged, so
  /// the import ran the fast English engine while the screen said otherwise —
  /// silently, with a plausible transcript. Nothing about the output says which
  /// engine produced it, which is why this is a refusal and not a fallback.
  @Test(
    "an import refuses rather than running an engine the user did not pick",
    arguments: [
      (
        FileImportCoordinator.EngineReadiness.notInstalled,
        FileImportCoordinator.FileImportRejection.engineNotInstalled
      ),
      (.notReady, .engineNotReady),
    ])
  func refusesWhenTheChosenEngineIsNotReady(
    _ readiness: FileImportCoordinator.EngineReadiness,
    _ expected: FileImportCoordinator.FileImportRejection
  ) async {
    var transcribed = false
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      transcribe: { _ in
        transcribed = true
        return "Should never run."
      },
      ensureEngineReady: { readiness })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }

    coordinator.start()
    await settleUntil { coordinator.state == .rejected(expected) }

    #expect(coordinator.state == .rejected(expected))
    #expect(transcribed == false, "the import transcribed on an engine it was told was not ready")
    // **Stays on Set up, because nothing about the FILE needs redoing.** The
    // audio is decoded and in memory; sending the user to Choose a file made the only
    // recovery choosing the file again and paying the read a second time, which
    // on a long recording is the slowest part of the whole job.
    #expect(coordinator.step == .setUp, "an engine refusal sent the user back to the file picker")
    #expect(coordinator.canRetry, "the message says try again and nothing offers it")
  }

  // MARK: - #2918 the transcribing fraction

  /// The engine's ticks reach the card through the coordinator: the fraction only moves up,
  /// a stale run's tick is dropped, and the run's end reads as 1 before the speaker step.
  @Test("ticks only move the fraction up, a stale generation's tick is dropped, the end reads 1")
  func transcribingFractionFollowsTheEngine() async {
    // The fake needs the coordinator it is driving; the box breaks the construction cycle.
    // `weak`: the test's own `let` holds the coordinator for the test's lifetime, and a
    // strong box would close a cycle (coordinator → fake → box → coordinator).
    final class Box: @unchecked Sendable { weak var coordinator: FileImportCoordinator? }
    let box = Box()
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      decode: { _ in Self.decoded(seconds: 600) },
      transcribeWithProgress: { _, onProgress in
        onProgress(0.25)
        // A tick from the PREVIOUS run, HIGHER than the live fraction, while the run is in
        // flight: only the generation guard can drop it. The monotone rule cannot, which is
        // what let a loosened guard survive the 2026-09-14 night battery (#2924 row 7): the
        // old stale tick was 0.5 against a finished run pinned at 1.
        if let c = box.coordinator {
          c.noteTranscribing(fraction: 0.9, generationAtStart: c.generation - 1)
          #expect(c.transcribingFraction == 0.25, "a stale generation's tick moved the bar")
        } else {
          Issue.record("the fake ran before the coordinator was boxed")
        }
        onProgress(0.10)  // a window that finished late: never moves the bar back
        onProgress(0.60)
        return "One. Two. Three."
      })
    box.coordinator = coordinator
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    #expect(coordinator.transcribingFraction == nil)
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    // The run's end pins the fraction at 1 (the last window can report an end under the
    // padded tail), and it stays there through the speaker step and the cleanup.
    #expect(coordinator.transcribingFraction == 1)

    // A tick from a run nobody is watching (the generation moved on) is dropped, and a tick
    // outside a run is dropped: the bar belongs to the run in flight.
    coordinator.noteTranscribing(fraction: 0.5, generationAtStart: coordinator.generation - 1)
    #expect(coordinator.transcribingFraction == 1)
    coordinator.noteTranscribing(fraction: 0.5, generationAtStart: coordinator.generation)
    #expect(coordinator.transcribingFraction == 1, "finished: not running, dropped")
  }

  @Test("the fraction never decreases within a run and resets on a new run")
  func transcribingFractionIsMonotoneAndResets() async {
    let coordinator = makeCoordinator(lease: EngineLease(), decode: { _ in Self.decoded(seconds: 600) })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    // Drive the sink by hand inside a running state: `start()` is what sets it, so the
    // monotone rule is checked on the finished run's generation with `isRunning` false
    // (dropped) and, below, through the engine in the test above. Here: reset on a new choose.
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    #expect(coordinator.transcribingFraction == 1)
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    #expect(coordinator.transcribingFraction == nil, "a new file starts with no bar")
  }

  /// **Stopping frees the audio, and only `stop()` can do it.**
  ///
  /// Every `releaseDecodedAudio()` sits behind the generation guard so a late
  /// task cannot erase a file the user has since chosen — and `stop()` bumps the
  /// generation, so after a Stop both the late-success and the cancellation path
  /// return at that guard and the samples stayed resident for the life of the
  /// app. Hundreds of megabytes on the multi-hour recordings this feature
  /// advertises. Found by cloud review; introduced by the fix that moved the
  /// guard in front of the release, which is why the property is asserted rather
  /// than the ordering.
  ///
  /// Asserted through `canRetry`, which is false with no samples in hand and is
  /// the only reader of that field outside the run.
  @Test("stopping releases the decoded audio rather than holding it for the session")
  func stopFreesTheDecodedAudio() async {
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      transcribe: { _ in
        await gate.wait()
        return "One. Two. Three."
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { await gate.entered >= 1 }

    coordinator.stop()
    await gate.releaseAll()
    await settleUntil { coordinator.isEngineHeld == false }

    // A rejection about the engine is the one state that reports whether audio
    // is still held; reaching it here would need a run, so the field is read
    // through the coordinator's own view of "is there anything to retry with".
    #expect(coordinator.canRetry == false)
    #expect(coordinator.state == .stopped)
    #expect(!coordinator.canGo(to: .setUp), "Set up would offer a Start that does nothing")
    #expect(!coordinator.polisherWasAsked, "Done would say that the text went to the engine")
    #expect(
      coordinator.hasDocument == false,
      "the fixture produced a transcript, so this row is not testing the stop path it names")
  }

  /// **An abandoned read is STOPPED, not ignored.**
  ///
  /// The generation check answers "whose file is this" after the work is done,
  /// which is a different question from "should this still be running". A
  /// three-hour recording decodes to about 690 MB of samples, so picking a
  /// second file while the first was reading left both running and both arrays
  /// growing, to throw one away. Found by Codex.
  ///
  /// Asserted on the DECODER observing its own cancellation, not on the visible
  /// state: the screen looks identical either way, which is exactly why this
  /// went unnoticed.
  @Test("choosing another file stops the read already in progress")
  func replacingAFileCancelsItsRead() async {
    let started = PartGate()
    let cancelled = CallCounter()
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      decode: { _ in
        // Park inside the decode, and record whether the wait ended because the
        // task was cancelled — which is what `AudioFileDecoder`'s own
        // `Task.checkCancellation()` would see.
        await started.wait()
        if Task.isCancelled { await cancelled.record() }
        try Task.checkCancellation()
        return Self.decoded(seconds: 1.0)
      })

    coordinator.choose(url: Self.anyURL)
    await settleUntil { await started.entered >= 1 }

    // The user picks a different file while the first is still reading.
    coordinator.choose(url: URL(fileURLWithPath: "/tmp/second.m4a"))
    await started.releaseAll()
    for _ in 0..<50 { await Task.yield() }

    #expect(
      await cancelled.value >= 1,
      "the abandoned read carried on to the end, holding its samples the whole way")
  }

  /// Try again does what it says: no second read, no second decode.
  @Test("retrying after a busy engine reuses the audio already in memory")
  func retryDoesNotReadTheFileAgain() async {
    let lease = EngineLease()
    let decodes = CallCounter()
    let coordinator = makeCoordinator(
      lease: lease,
      decode: { _ in
        await decodes.record()
        return Self.decoded(seconds: 1.0)
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    #expect(await decodes.value == 1)

    // Something else holds the engine, so Start is refused.
    guard case .granted(let token) = lease.admit(.dictation) else {
      Issue.record("the fixture could not take the engine")
      return
    }
    coordinator.advance()
    await settleUntil { coordinator.state == .rejected(.engineBusy(.dictation)) }
    #expect(coordinator.canRetry)

    // The engine frees up and the user presses Try again.
    lease.release(token)
    coordinator.retry()
    await settleUntil { coordinator.state == .finished }

    #expect(await decodes.value == 1, "Try again read the file a second time")
    #expect(!coordinator.rawTranscript.isEmpty)
  }

  /// The claim is taken only AFTER the engine is confirmed, so a refused import
  /// must not be holding it — otherwise the next dictation is blocked by a run
  /// that never happened.
  @Test("a refused import holds nothing")
  func aRefusedImportHoldsNothing() async {
    let lease = EngineLease()
    let coordinator = makeCoordinator(lease: lease, ensureEngineReady: { .notInstalled })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }

    coordinator.start()
    await settleUntil { coordinator.state == .rejected(.engineNotInstalled) }

    #expect(coordinator.isEngineHeld == false)
    #expect(lease.currentHolder == nil, "a refused import left the engine claimed")
  }

  // MARK: - What the finished screen lets the user do

  /// **Copy and Save must hand over what the page is showing.** Stopping inside
  /// the first passage leaves no finished parts and a full raw transcript, which
  /// Done renders — and Copy used to put nothing on the clipboard while Save
  /// wrote an empty file over the user's only copy.
  @Test("the exported document is the words on screen, not an empty string")
  func exportMatchesWhatIsRendered() async {
    let lease = EngineLease()
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: lease,
      transcribe: { _ in "The whole recording, transcribed." },
      processPart: { text in
        await gate.wait()
        return Self.outcome(text)
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { !coordinator.rawTranscript.isEmpty }

    coordinator.stop()
    // The stopped run still holds the engine, so Clean it again is refused. The words on Done are
    // still the stopped ones, and the page must not call them ready.
    coordinator.rePolish()
    #expect(coordinator.state != .stopped && coordinator.documentWasStopped)
    await gate.releaseAll()
    await settleUntil { coordinator.isEngineHeld == false }

    #expect(coordinator.parts.isEmpty, "the fixture did not reach the state under test")
    #expect(
      coordinator.documentText == "The whole recording, transcribed.",
      "Copy and Save would have handed the user an empty document")
  }

  /// A save the user believes happened, and did not, costs them the document:
  /// New transcription is the next button along and it clears everything.
  @Test("a failed save says so and a successful one names the file")
  func saveOutcomesAreReported() async {
    let coordinator = await finishedCoordinator(lease: EngineLease())
    #expect(coordinator.saveMessage == nil, "a run that has not been saved claims a save")

    coordinator.noteSaveFailed(CocoaError(.fileWriteOutOfSpace))
    #expect(coordinator.saveMessage?.contains("couldn't be saved") == true)
    #expect(
      coordinator.saveMessage?.contains("still here") == true,
      "the failure does not tell the user their words survived")

    coordinator.noteSaveSucceeded(fileName: "Meeting.txt")
    #expect(coordinator.saveMessage?.contains("Meeting.txt") == true)
  }

  // MARK: - Where the step bar may take you

  /// **Every mover reads ONE function**, so a step cannot look clickable and
  /// refuse, and no route can strand the document. Three rounds each found a
  /// different mover with its own rule: the BAR offered Working after a run,
  /// BACK walked to Choose a file where Continue is refused because the
  /// state is finished, and a REFUSAL sent the user there too, whose only offer
  /// is choosing another file — which clears the words they were trying to keep.
  ///
  /// **The property, stated once: from anywhere the user can reach, the finished
  /// document is still reachable.** The rows below check it by walking, not by
  /// restating the rule.
  @Test("a finished document stays reachable from every step the user can reach")
  func theDocumentIsNeverStranded() async {
    let coordinator = await finishedCoordinator(lease: EngineLease())
    #expect(coordinator.step == .done)
    let document = coordinator.documentText
    #expect(!document.isEmpty)

    // Dead ends are refused outright.
    #expect(coordinator.canGo(to: .working) == false)
    #expect(
      coordinator.canGo(to: .upload) == false,
      "Choose a file with a document offers only the thing that destroys it")

    // Walk to the one step the bar DOES offer, open each of its pages, and walk back.
    for page in FileImportCoordinator.SetupPage.allCases {
      #expect(coordinator.canGo(to: .setUp), "Set up is unreachable after a run")
      coordinator.jump(to: .setUp)
      coordinator.openSetupPage(page)
      #expect(coordinator.step == .setUp && coordinator.setupPage == page)
      #expect(coordinator.canGo(to: .done), "from \(page) there is no way back to the document")
      coordinator.jump(to: .done)
      #expect(coordinator.step == .done)
      #expect(coordinator.documentText == document, "the walk changed the document")
    }
  }

  /// The walk Codex found, on today's pages: Change, then away again by either button.
  @Test("leaving Change never leaves the document behind")
  func backFromChangeStaysReachable() async {
    let coordinator = await finishedCoordinator(lease: EngineLease())
    coordinator.choosePolisherAgain()
    #expect(coordinator.step == .setUp && coordinator.setupPage == .polish)
    coordinator.cancelSetupPage()
    #expect(coordinator.step == .done, "Cancel did not go back to the words it came from")

    // Taking a choice goes to Set up, where Back returns to the words and never to
    // Choose a file, where Continue is refused.
    coordinator.choosePolisherAgain()
    coordinator.openSetupPage(.overview)
    #expect(coordinator.step == .setUp && coordinator.setupPage == .overview)
    coordinator.goBack()
    #expect(coordinator.step == .done)
  }

  /// A choice page opened from Set up goes back to Set up, and none opens during a run.
  @Test("a choice page returns to where it was opened, and stays shut during a run")
  func setupPagesReturnToTheirOpener() async {
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: EngineLease(), transcribe: { _ in await gate.wait(); return "One." })
    coordinator.openSetupPage(.polish)
    #expect(coordinator.setupPage == .overview, "a choice page opened with no file")
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil { coordinator.step == .setUp }

    coordinator.openSetupPage(.speechModel)
    coordinator.cancelSetupPage()
    #expect(coordinator.step == .setUp && coordinator.setupPage == .overview)

    coordinator.openSetupPage(.polish)
    coordinator.advance()
    #expect(coordinator.setupPage == .overview, "the run left a choice page open behind it")
    coordinator.openSetupPage(.speechModel)
    #expect(coordinator.setupPage == .overview, "a choice page opened during a run")
    await gate.releaseAll()
    await settleUntil { coordinator.state == .finished }
  }

  /// The page stays open while another sidebar page is shown, and the view is made again.
  @Test("Cancel on AI polish still knows the earlier choice after the page was left")
  func polishChoiceSurvivesLeaving() async {
    let coordinator = makeCoordinator(lease: EngineLease())
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil { coordinator.step == .setUp }
    coordinator.openSetupPage(.polish)
    let settings = SettingsManager(defaults: TestDefaults.suite("polish-\(UUID())")!)
    settings.fileImportLLMProvider = .egOne
    coordinator.notePolishChoiceAtOpen(settings.fileImportPolishChoice)
    coordinator.noteWizardDismissed()
    coordinator.noteWizardPresented()
    settings.fileImportLLMProvider = .openAI
    coordinator.notePolishChoiceAtOpen(settings.fileImportPolishChoice)
    #expect(coordinator.setupPage == .polish)
    #expect(coordinator.polishRestore?.opened.provider == .egOne)
    coordinator.cancelSetupPage()
    #expect(coordinator.polishRestore == nil, "the next opening would restore an old choice")
  }

  /// A refusal must not cost the user the document either. Cleaning again while
  /// a dictation holds the engine is refused, and the refusal has to be readable
  /// somewhere the words still are.
  @Test("a refusal with a document in hand lands where the document is")
  func aRefusalKeepsTheDocumentReachable() async {
    let lease = EngineLease()
    let coordinator = await finishedCoordinator(lease: lease)
    let document = coordinator.documentText

    // Something else takes the engine, then the user asks to clean again.
    guard case .granted = lease.admit(.dictation) else {
      Issue.record("the fixture could not take the engine")
      return
    }
    coordinator.rePolish()

    #expect(coordinator.state == .rejected(.engineBusy(.dictation)))
    #expect(coordinator.step == .done, "the refusal stranded the finished document")
    #expect(coordinator.documentText == document, "the refusal ate the document")
  }

  // MARK: - The (step, state) matrix, enumerated

  /// **Every finding in rounds 2, 3 and 5 was ONE cell of this matrix**, found
  /// by a reviewer imagining a path: Working while rejected rendered no message,
  /// Done with no parts exported nothing, Choose a file while finished refused
  /// Continue, Done after an early Stop offered Copy over an empty clipboard.
  /// Four cells, three rounds, and each fix left the next cell invisible.
  ///
  /// So this row stops describing the set and ENUMERATES it. It drives the
  /// coordinator down every path the machine has and records the (step, state)
  /// pairs it actually reaches, then asserts two things of each:
  ///
  /// 1. **The pair is one somebody decided on.** A new one fails until it is
  ///    listed, which is the freeze.
  /// 2. **The user is not stuck**, and if a document exists it is reachable.
  ///
  /// The pairs come from RUNNING the machine, not from reading it. A list
  /// written by reading can only contain the paths the author thought of, which
  /// is exactly how the four cells above were missed.
  @Test("every reachable screen-and-state pair is one we chose, and none is a dead end")
  func theStepStateMatrixIsEnumerated() async {
    var seen: Set<String> = []

    func record(_ coordinator: FileImportCoordinator) {
      seen.insert("\(coordinator.step)/\(Self.label(for: coordinator.state))")
      // **Property 2, checked at every pair rather than at the end.** "Not
      // stuck" means: a run is in flight, or some step is reachable, or the
      // one-button reset is available. And a document, once it exists, is never
      // more than one move from the user.
      let canMove =
        coordinator.isRunning
        || FileImportCoordinator.Step.allCases.contains { coordinator.canGo(to: $0) }
        || coordinator.step == .upload
      #expect(
        canMove,
        "\(coordinator.step)/\(Self.label(for: coordinator.state)) has no way out")
      if coordinator.hasDocument, !coordinator.isRunning {
        #expect(
          coordinator.step == .done || coordinator.canGo(to: .done),
          "\(coordinator.step)/\(Self.label(for: coordinator.state)) strands the document")
      }
      // **"Somewhere to move" was too weak, and round 9 proved it.** From a
      // refusal, going BACKWARDS was allowed, so the check passed — and
      // the user who went back could not come forward
      // again, because Continue asked for a state a refusal had already left.
      // The property is not "can move" but "can still get FORWARD", which is
      // what reaches Start.
      if coordinator.isReadyToRun, !coordinator.isRunning,
        let next = FileImportCoordinator.Step(rawValue: coordinator.step.rawValue + 1),
        coordinator.step.rawValue < FileImportCoordinator.Step.setUp.rawValue
      {
        #expect(
          coordinator.canGo(to: next, advancing: true),
          """
          \(coordinator.step)/\(Self.label(for: coordinator.state)) cannot go forward to \
          \(next.title), so Start is unreachable with audio already in hand
          """)
      }
    }

    // Path A: the ordinary run, recorded at every step.
    let a = makeCoordinator(lease: EngineLease())
    record(a)
    a.choose(url: Self.anyURL)
    record(a)
    _ = await settleUntil { if case .ready = a.state { return true } else { return false } }
    record(a)
    a.goBack()
    record(a)
    a.advance()
    record(a)
    a.advance()
    await settleUntil { a.state == .finished }
    await settleUntil { a.isEngineHeld == false }
    record(a)
    // Back to the choices with a document in hand.
    a.jump(to: .setUp)
    record(a)
    a.jump(to: .done)
    record(a)
    a.startOver()
    record(a)

    // Path B: a file that cannot be read.
    let b = makeCoordinator(
      lease: EngineLease(), decode: { _ in throw AudioFileDecoder.Rejection.noAudio })
    b.choose(url: Self.anyURL)
    await settleUntil { b.state == .rejected(.noAudio) }
    record(b)

    // Path C: the engine the user picked is not there. Lands on Set up with the
    // audio still in hand, which is the `setUp/rejected` cell.
    let c = makeCoordinator(lease: EngineLease(), ensureEngineReady: { .notInstalled })
    c.choose(url: Self.anyURL)
    _ = await settleUntil { if case .ready = c.state { return true } else { return false } }
    c.advance()
    await settleUntil { c.state == .rejected(.engineNotInstalled) }
    record(c)

    // Path D: stopped BEFORE any words arrived, and stopped after some.
    for stopEarly in [true, false] {
      let gate = PartGate()
      let d = makeCoordinator(
        lease: EngineLease(),
        transcribe: { _ in
          if stopEarly { await gate.wait() }
          return "One. Two. Three."
        },
        processPart: { text in
          if !stopEarly { await gate.wait() }
          return Self.outcome(text)
        })
      d.choose(url: Self.anyURL)
      _ = await settleUntil { if case .ready = d.state { return true } else { return false } }
      d.start()
      // **Settle on the SPECIFIC state, not on `isRunning`.** Both working
      // states answer that true, so waiting on it recorded whichever came first
      // and the polishing cell was never visited — the freeze caught its own
      // walk being incomplete, which is the point of freezing the set rather
      // than describing it.
      if stopEarly {
        await settleUntil {
          if case .transcribing = d.state { return true } else { return false }
        }
      } else {
        await settleUntil {
          if case .polishing = d.state { return true } else { return false }
        }
      }
      record(d)
      d.stop()
      await gate.releaseAll()
      await settleUntil { d.isEngineHeld == false }
      record(d)
    }

    // Path D2: refused, then Back to the file and forward again: the walk round 9
    // found, which no earlier path took.
    let d2 = makeCoordinator(lease: EngineLease(), ensureEngineReady: { .notInstalled })
    d2.choose(url: Self.anyURL)
    _ = await settleUntil { if case .ready = d2.state { return true } else { return false } }
    d2.advance()
    await settleUntil { d2.state == .rejected(.engineNotInstalled) }
    record(d2)
    d2.goBack()
    record(d2)
    d2.advance()
    #expect(d2.step == .setUp, "the user could not get back to Start")
    record(d2)

    // Path E: a refusal WITH a document in hand.
    let lease = EngineLease()
    let e = await finishedCoordinator(lease: lease)
    guard case .granted = lease.admit(.dictation) else {
      Issue.record("the fixture could not take the engine")
      return
    }
    e.rePolish()
    record(e)

    // **The freeze.** A pair not listed here is either a new screen nobody has
    // designed the words for, or a state that was not supposed to reach it.
    let expected: Set<String> = [
      "upload/idle",
      "upload/reading",
      "upload/ready",
      "upload/rejected",
      "setUp/ready",
      "setUp/finished",
      "working/transcribing",
      "working/polishing",
      "done/finished",
      "done/stopped",
      "done/rejected",
      // An ENGINE refusal with the audio still in memory. The user stays where
      // Try again is rather than being sent back to the file picker, and can go
      // back to the file and come forward again.
      "setUp/rejected",
    ]
    #expect(
      seen == expected,
      """
      the reachable pairs changed.
        new, and nobody has said what the screen shows: \(seen.subtracting(expected).sorted())
        listed but no longer reachable: \(expected.subtracting(seen).sorted())
      """)
  }

  /// A stable name per state CASE, ignoring its payload — the payload varies per
  /// run and the matrix is about which screen meets which kind of state.
  private static func label(for state: FileImportCoordinator.State) -> String {
    switch state {
    case .idle: return "idle"
    case .reading: return "reading"
    case .ready: return "ready"
    case .transcribing: return "transcribing"
    case .polishing: return "polishing"
    case .finished: return "finished"
    case .rejected: return "rejected"
    case .stopped: return "stopped"
    }
  }

  /// **A behavioural walk cannot establish that every WRITER asks the rule.**
  /// Round 4 enumerated the writers from the source and found five of seven
  /// navigation sites bypassing the authority the commit message claimed was
  /// single — and every behavioural row still passed, because they exercised the
  /// two writers that did ask. So this row reads the FILE.
  ///
  /// The eight permitted direct writers are the two resets, the file that was read
  /// (#5613: it opens Set up by itself) and the five run transitions, each named at
  /// `jump(to:advancing:)`. A new one fails here until somebody says which it is.
  ///
  /// **RE-FROZEN from eight to seven by #2772 chunk 5, deliberately and downward.**
  /// `polishAll` wrote the run's terminal in TWO places and chunk 5 needed a third, for a
  /// refused History write. Three copies of a terminal is three chances for the next one to
  /// forget the History write, which is the defect that chunk exists to fix, so the three
  /// were consolidated into `finishRun(savingDocument:)` instead. The number went DOWN
  /// because a writer was removed, never because one was waved through.
  /// #2851 (cloud review of PR #2871, rounds 3 and 6): a revision bump that does not cancel
  /// the in-flight alignment lets the next cleanup wait on an obsolete job under the engine
  /// lease. `advanceGeneration()` is the one writer; this pins that no second one appears.
  @Test("every cleanup-revision bump goes through advanceGeneration", .tags(.driftGuard))
  func generationHasOneWriter() throws {
    let source = try String(
      contentsOf: RepoRoot.url.appendingPathComponent(
        "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift"),
      encoding: .utf8)
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
    func isBump(_ line: String) -> Bool {
      guard !line.hasPrefix("//") else { return false }
      return line.hasPrefix("generation += ") || line.hasPrefix("self.generation += ")
        || line.hasPrefix("generation = generation +")
    }
    #expect(isBump("generation += 1"), "the detector misses the plain bump")
    #expect(!isBump("let generationAtStart = generation"), "the detector counts a read")
    #expect(!isBump("// generation += 1"), "the detector counts a comment")
    let bumps = lines.filter(isBump)
    #expect(bumps.count == 1, "one bump, inside advanceGeneration(): \(bumps)")
    #expect(
      lines.filter { $0 == "advanceGeneration()" || $0.hasPrefix("advanceGeneration()") }.count == 5,
      "five callers: choose, startOver, start, stop, rePolish")
  }

  @Test("every navigation writer goes through the one authority")
  func navigationHasOneWriter() throws {
    let source = try String(
      contentsOf: RepoRoot.url.appendingPathComponent(
        "Sources/EnviousWisprAppKit/App/FileImportCoordinator.swift"),
      encoding: .utf8)

    // **Matches the ASSIGNMENT, not one of its spellings.** The first version
    // required the value on the same line, so `showRejection`'s multi-line
    // `step =` followed by an `if` expression was invisible to it and the count
    // came back one short — a detector comparing a RENDERING rather than the
    // property it is about. This accepts `step =`, `step=`, `self.step =` and a
    // value on the next line, and rejects `==`.
    func isAssignment(_ line: String) -> Bool {
      guard !line.hasPrefix("//") else { return false }
      guard let equals = line.range(of: "step") else { return false }
      let after = line[equals.upperBound...].drop { $0 == " " }
      guard after.first == "=", after.dropFirst().first != "=" else { return false }
      // `myStep = x` and `a.step = x` are not writes to THIS property.
      let beforeIndex = equals.lowerBound
      if beforeIndex > line.startIndex {
        let previous = line[line.index(before: beforeIndex)]
        if previous.isLetter || previous.isNumber || previous == "_" { return false }
        if previous == "." { return line.contains("self.step") }
      }
      return true
    }

    // **Two-way control, because a count from a detector I just wrote is a
    // hypothesis.** A line that IS a write must match and a comparison must not,
    // or the number below is measuring the detector rather than the file.
    #expect(isAssignment("step = .upload"), "the detector misses a plain write")
    #expect(isAssignment("step ="), "the detector misses a multi-line write")
    #expect(isAssignment("self.step = .done"), "the detector misses a qualified write")
    #expect(!isAssignment("if step == .done {"), "the detector counts a comparison")
    #expect(!isAssignment("previousStep = .done"), "the detector counts another property")

    let writers = source.split(separator: "\n", omittingEmptySubsequences: false)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter(isAssignment)

    // `step = target` is the authority's own write and is not counted.
    let direct = writers.filter { $0 != "step = target" }
    #expect(
      direct.count == 8,
      """
      \(direct.count) direct writes to `step`, expected 8 \
      (choose, choose when the file is read, startOver, showRejection, start, stop, rePolish, finishRun). \
      A new one is either a navigation — which must call `jump(to:advancing:)` \
      — or an exception that needs naming at `jump`. Found: \(direct)
      """)
    #expect(
      writers.contains("step = target"),
      "the authority no longer writes the step; this test is measuring nothing")
  }

  /// The other direction, so a rule that refused everything would fail too.
  @Test("before any run the bar goes back to Choose a file and no further forward")
  func freshRunNavigatesBackwardsOnly() async {
    let coordinator = makeCoordinator(lease: EngineLease())
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    #expect(coordinator.step == .setUp, "a file that reads well opens Set up by itself")

    #expect(coordinator.canGo(to: .upload))
    #expect(coordinator.canGo(to: .done) == false, "Done was offered with no document")

    // Continue is the one mover that goes forward, one step, and only then.
    coordinator.goBack()
    #expect(coordinator.step == .upload)
    #expect(coordinator.canGo(to: .setUp) == false, "the bar skipped a step forward")
    #expect(coordinator.canGo(to: .setUp, advancing: true))
    #expect(
      coordinator.canGo(to: .done, advancing: true) == false,
      "Continue could skip the whole wizard")
  }

  /// **Continue must not work before a file has been read.** `advance()` used to
  /// carry that check itself, which is exactly why it could not call the
  /// authority; folding it in is what let every writer share one rule.
  @Test("Continue does nothing with no file chosen")
  func continueNeedsAFile() {
    let coordinator = makeCoordinator(lease: EngineLease())
    #expect(coordinator.step == .upload)

    coordinator.advance()

    #expect(coordinator.step == .upload, "the wizard advanced with no file chosen")
  }

  /// A save confirmation belongs to ONE set of words. Left standing over a new
  /// document it is the exact belief that makes a user press New transcription
  /// and lose them.
  @Test("the save confirmation does not survive the document it was about")
  func saveMessageDoesNotOutliveItsDocument() async {
    let coordinator = await finishedCoordinator(lease: EngineLease())
    coordinator.noteSaveSucceeded(fileName: "Meeting.txt")
    #expect(coordinator.saveMessage != nil)

    coordinator.startOver()
    #expect(
      coordinator.saveMessage == nil,
      "a new import claimed the previous document's save")

    let second = await finishedCoordinator(lease: EngineLease())
    second.noteSaveSucceeded(fileName: "Meeting.txt")
    second.rePolish()
    await settleUntil { second.state == .finished }
    #expect(
      second.saveMessage == nil,
      "re-cleaned words claimed the save of the words they replaced")
  }

  /// Change hands the user the choice instead of re-running what they already
  /// have. The document survives the move, which is the point of keeping it.
  @Test("Change opens the AI polish page with the document intact")
  func changeOffersAChoiceAndKeepsTheDocument() async {
    let coordinator = await finishedCoordinator(lease: EngineLease())
    let before = coordinator.documentText
    #expect(!before.isEmpty)

    coordinator.choosePolisherAgain()

    #expect(coordinator.step == .setUp && coordinator.setupPage == .polish)
    #expect(coordinator.documentText == before, "Change threw the document away")
    #expect(!coordinator.rawTranscript.isEmpty, "Change lost the words a re-run needs")
  }

  /// #2854: a deadline-bounded wait on the condition, never a yield count. The
  /// earlier note here said everything was main-actor work with no real waiting
  /// in it; the coordinator's decode, speaker analysis and turn assembly are
  /// detached tasks, and on the hosted runner a yield count ran out before they
  /// finished. Owner: `FileImportSettle.swift`.
  @discardableResult
  private func settleUntil(_ condition: @MainActor () async -> Bool) async -> Bool {
    await settleUntilObserved(condition)
  }

  private static let anyURL = URL(fileURLWithPath: "/tmp/recording.m4a")

  // MARK: - Choosing a file

  @Test("a file that cannot be read is refused, and no engine is touched")
  func unreadableFileIsRejected() async {
    let lease = EngineLease()
    let coordinator = makeCoordinator(
      lease: lease, decode: { _ in throw AudioFileDecoder.Rejection.unreadable })

    coordinator.choose(url: Self.anyURL)
    await settleUntil { coordinator.state == .rejected(.cannotRead) }

    #expect(coordinator.state == .rejected(.cannotRead))
    #expect(lease.isBusy == false, "a refused file must not have claimed the engine")
  }

  @Test("a file with no audio is refused by its own name")
  func noAudioFileIsRejected() async {
    let coordinator = makeCoordinator(
      lease: EngineLease(), decode: { _ in throw AudioFileDecoder.Rejection.noAudioTrack })

    coordinator.choose(url: Self.anyURL)
    await settleUntil { coordinator.state == .rejected(.noAudio) }

    #expect(coordinator.state == .rejected(.noAudio))
  }

  /// Picking a second file while the first is still being read is an ordinary thing to do. Without a
  /// generation bump on `choose`, whichever decode finishes last wins — which can be the file the user
  /// already replaced.
  @Test("a second file replaces the first, even if the first finishes reading later")
  func aSecondChoiceWinsRegardlessOfOrder() async {
    let slowFirst = PartGate()
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      decode: { url in
        if url.lastPathComponent == "first.m4a" {
          await slowFirst.wait()
          return Self.decoded(seconds: 10.0)
        }
        return Self.decoded(seconds: 1.0)
      })

    coordinator.choose(url: URL(fileURLWithPath: "/tmp/first.m4a"))
    await settleUntil { await slowFirst.entered == 1 }
    coordinator.choose(url: URL(fileURLWithPath: "/tmp/second.m4a"))
    await settleUntil { coordinator.state == .ready(fileName: "second.m4a", seconds: 1.0) }

    // The first file's decode now finishes, late.
    await slowFirst.releaseAll()
    for _ in 0..<50 { await Task.yield() }

    #expect(
      coordinator.state == .ready(fileName: "second.m4a", seconds: 1.0),
      "a late decode from a replaced file overwrote the current one")
  }

  // MARK: - Starting

  @Test("start is refused while another workload holds the engine")
  func startRefusedWhileEngineHeld() async {
    let lease = EngineLease()
    let coordinator = makeCoordinator(lease: lease)
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    guard case .granted = lease.admit(.dictation) else {
      Issue.record("a fresh lease refused the first claim")
      return
    }

    coordinator.start()

    #expect(coordinator.state == .rejected(.engineBusy(.dictation)))
    #expect(lease.currentHolder == .dictation, "the refusal must not disturb the holder")
  }

  @Test("a finished run hands the engine back")
  func finishedRunReleasesTheEngine() async {
    let lease = EngineLease()
    let coordinator = makeCoordinator(lease: lease)
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }

    coordinator.start()
    await settleUntil { coordinator.state == .finished }

    #expect(coordinator.state == .finished)
    #expect(coordinator.parts.count == 1, "three short sentences pack into one part")
    #expect(lease.isBusy == false, "a finished run left the engine claimed")
  }

  @Test("no speech in the file is its own refusal, not an empty document")
  func noSpeechIsRejected() async {
    let lease = EngineLease()
    let coordinator = makeCoordinator(lease: lease, transcribe: { _ in "   " })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }

    coordinator.start()
    await settleUntil { coordinator.state == .rejected(.noSpeechFound) }

    #expect(coordinator.state == .rejected(.noSpeechFound))
    #expect(lease.isBusy == false)
    // #5613: another speech model is often the answer, so the audio stays for a second try and
    // the person lands where a model is chosen. A new Share is still let in.
    #expect(coordinator.step == .setUp && coordinator.canRetry)
    #expect(coordinator.audioInHand?.durationMs == 1_000)
    #expect(coordinator.externalImportBlock == nil)
    // Set up names the model picked for the second try, not the one that heard nothing.
    coordinator.chooseFileModel(.whisper)
    #expect(coordinator.setupSpeech.model == .whisper)
    // The second try starts empty, not on the full timeline of the first.
    #expect(coordinator.transcribingFraction == 1)
    coordinator.advance()
    #expect(coordinator.step == .working)
    #expect(coordinator.transcribingFraction == nil && coordinator.runConfiguration == nil)
  }

  /// #5613: whoever tells the person about an end hears each end once, and hears when it is old.
  @Test("a run's end is told once; Stop and a new file only withdraw it")
  func runNotices() async {
    var notices: [FileImportCoordinator.RunNotice] = []
    let gate = PartGate()
    var holds = false
    let coordinator = makeCoordinator(
      lease: EngineLease(), transcribe: { _ in if holds { await gate.wait() }; return "One." })
    coordinator.onRunNotice = { notices.append($0) }
    coordinator.choose(url: Self.anyURL)
    await settleUntil { coordinator.isReadyToRun }
    coordinator.start()
    await settleUntil { coordinator.state == .finished && !coordinator.isEngineHeld }
    #expect(notices == [.superseded, .superseded, .ended(.ready, fileName: "recording.m4a")])

    notices = []
    holds = true
    coordinator.choose(url: Self.anyURL)
    await settleUntil { coordinator.isReadyToRun }
    coordinator.start()
    await settleUntil { await gate.entered == 1 }
    coordinator.stop()
    await gate.releaseAll()
    await settleUntil { !coordinator.isEngineHeld }
    #expect(notices == [.superseded, .superseded, .superseded], "Stop was announced as an end")
  }

  /// #5613: Set up shows the file's sound and, for a video, its picture. A slow picture never
  /// holds the page back, and one that arrives late never lands on another file.
  @Test("the preview shows sound first, then the picture, and only for its own file")
  func previewFollowsItsFile() async throws {
    let gate = PartGate()
    let picture = try #require(
      CGContext(
        data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      readStill: { url in
        guard url.pathExtension == "mov" else { return nil }
        await gate.wait()
        return picture
      })
    coordinator.choose(url: URL(fileURLWithPath: "/tmp/talk.mov"))
    await settleUntil { coordinator.preview != nil }
    #expect(coordinator.step == .setUp && coordinator.preview?.still == nil)
    // A quick Start does not lose the picture: Working draws it too.
    coordinator.start()
    await gate.releaseAll()
    await settleUntil { coordinator.preview?.still != nil && coordinator.state == .finished }
    #expect(coordinator.preview?.still === picture)

    coordinator.choose(url: URL(fileURLWithPath: "/tmp/second.mov"))
    #expect(coordinator.preview == nil, "the old file's picture stayed under a new name")
    await settleUntil { await gate.entered == 2 }
    coordinator.choose(url: Self.anyURL)
    await settleUntil { coordinator.preview != nil }
    await gate.releaseAll()
    for _ in 0..<50 { await Task.yield() }
    #expect(coordinator.preview?.still == nil, "a late picture landed on another file")
  }

  // MARK: - Stopping — the property the whole design is built around

  /// **Two guarantees, and they are separate.** The screen must stop at once, because the user pressed
  /// Stop. The claim must NOT come back until the work has physically left the engine, because a
  /// dictation admitted on top of a part still inside the polish server is the exact collision this
  /// feature exists to prevent.
  ///
  /// A test that only checked the visible state would pass against a design that released the claim in
  /// `stop()`, which is the mistake the plan's review round found.
  @Test("stop changes the screen at once and still holds the engine until the work exits")
  func stopIsImmediateButTheClaimWaits() async {
    let lease = EngineLease()
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: lease,
      transcribe: { _ in "One. Two. Three." },
      processPart: { text in
        await gate.wait()
        return Self.outcome(text)
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { await gate.entered == 1 }

    coordinator.stop()

    // Immediately, with no awaiting in between.
    #expect(coordinator.state == .stopped)
    #expect(lease.isBusy, "the claim came back while a part was still inside the engine")

    // The part now finishes and the run task exits.
    await gate.releaseAll()
    await settleUntil { lease.isBusy == false }
    #expect(lease.isBusy == false, "the claim never came back after the work exited")
  }

  @Test("Done names the polisher only for text it was asked about", arguments: [true, false])
  func polisherWasAsked(asked: Bool) async {
    let coordinator = makeCoordinator(
      lease: EngineLease(), transcribe: { _ in "See you tomorrow" },
      processPart: { .init(text: $0, polishedText: nil, polishAttempted: asked) })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    #expect(coordinator.parts.count == 1)
    #expect(coordinator.polisherWasAsked == asked)
  }

  /// The run freezes its choices only after the engine is ready, so this Stop leaves none.
  @Test("a Stop while the engine gets ready does not say that the text went to the cloud")
  func stopBeforeTheRunStarts() async {
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      ensureEngineReady: {
        await gate.wait()
        return .ready
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { await gate.entered >= 1 }
    func leavesTheMac() -> Bool {
      TranscribeFileView.polishLeavesTheMac(
        step: coordinator.step, run: coordinator.runConfiguration,
        polisherWasAsked: coordinator.polisherWasAsked, liveChoice: true)
    }
    #expect(leavesTheMac(), "Working names the cloud engine that is chosen")

    coordinator.stop()
    await gate.releaseAll()
    #expect(coordinator.step == .done)
    #expect(!leavesTheMac(), "nothing was transcribed, so nothing was sent")
  }

  @Test("stop keeps what already finished")
  func stopKeepsFinishedParts() async {
    let lease = EngineLease()
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: lease,
      // Long enough to split into several parts.
      transcribe: { _ in (0..<900).map { "word\($0)" }.joined(separator: " ") },
      // Part 1 passes; every part after it BLOCKS until released. #2779: this used to
      // read `if await gate.entered >= 1`, which never blocked at all — see `arrive()`.
      processPart: { text in
        if await gate.arrive() > 1 { await gate.wait() }
        return Self.outcome(text)
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    // #2779: wait for the CONDITION the test needs, not for a count that happens to
    // coincide with it. `parts.count == 1` says part 1 finished and says nothing about
    // where part 2 is; `entered == 1` says part 2 is provably parked at the gate, so Stop
    // lands in a window that is CLOSED rather than merely narrow.
    await settleUntil { await gate.entered == 1 }
    #expect(coordinator.parts.count == 1, "part 1 must be recorded before part 2 blocks")

    coordinator.stop()
    #expect(coordinator.polisherWasAsked, "part 2 was out when the run stopped")
    await gate.releaseAll()
    // #2779: a condition, not a yield count. `50` was a parameter tuned to one machine —
    // enough on a fast runner, and nothing about the system. The run is over when the
    // engine claim comes back.
    await settleUntil { coordinator.isEngineHeld == false }

    #expect(coordinator.state == .stopped)
    #expect(
      coordinator.parts.count == 1, "stopping threw away work the user had already waited for")
    #expect(coordinator.hasCleanedVersion, "without turns the page shows the finished part")
    // **Keeping the work is only half of it: the user has to be able to REACH
    // it.** Asserting the state alone passes against a screen still showing a
    // progress bar that will never move, beside a Stop button already pressed,
    // with Copy and Save on a step nothing navigates to.
    #expect(
      coordinator.step == .done,
      "stopping left the user on the progress screen with no way to the words it kept")
  }

  /// A part that lands after Stop must not write into a run the user has ended.
  @Test("a late part from a stopped run cannot write into the document")
  func aLatePartCannotWrite() async {
    let lease = EngineLease()
    let gate = PartGate()
    let coordinator = makeCoordinator(
      lease: lease,
      processPart: { text in
        await gate.wait()
        return Self.outcome(text)
      })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    coordinator.start()
    await settleUntil { await gate.entered == 1 }

    coordinator.stop()
    await gate.releaseAll()
    for _ in 0..<50 { await Task.yield() }

    #expect(coordinator.parts.isEmpty, "a part from a stopped run reached the document")
    #expect(coordinator.state == .stopped, "a stopped run moved on to another state")
  }

  /// **The finished document's disclosure must describe the run that produced it.**
  ///
  /// Cloud review found the page reading LIVE settings: start with a cloud polisher, switch to a local
  /// one, and the page claimed "Nothing is uploaded" over text that had just gone to the cloud. The
  /// coordinator now holds the frozen configuration and keeps it until a new run starts.
  @Test("the run's configuration is frozen at Start and survives the run")
  func runConfigurationIsFrozen() async {
    let lease = EngineLease()
    var cloud = true
    let coordinator = makeCoordinator(
      lease: lease,
      beginRun: {
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: cloud, localPolishModel: cloud ? nil : .egOne,
          polishProvider: cloud ? .openAI : .egOne, ollamaModel: nil, polishModel: "eg-1",
          backendType: .parakeet)
      })
    coordinator.choose(url: Self.anyURL)
    await settleUntil { if case .ready = coordinator.state { return true } else { return false } }

    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    #expect(coordinator.runConfiguration?.polishIsCloud == true)

    // The user now picks a local polisher. The FINISHED document was still
    // produced by the cloud one, so the disclosure must not change.
    cloud = false
    #expect(
      coordinator.runConfiguration?.polishIsCloud == true,
      "the finished document's disclosure changed under it")

    // A NEW run adopts the new choice, and pins its local server while running.
    coordinator.rePolish()
    await settleUntil { coordinator.state == .finished }
    #expect(coordinator.runConfiguration?.polishIsCloud == false)

    // **The pin follows the ENGINE, not the screen.** The document is on screen
    // before the run task has unwound, and in that window the polish server is
    // still this run's. Releasing the pin when the screen finished would let a
    // provider switch tear the server down under work still inside it.
    await settleUntil { coordinator.isEngineHeld == false }
    #expect(coordinator.pinnedLocalPolishModel == nil, "a released run pins nothing")
  }

  /// **Clean it again freezes a new polisher and keeps the engine that made the words.**
  ///
  /// #2918: the Working page names the transcription engine from the frozen configuration.
  /// A re-polish runs no transcription, so freezing the engine selected NOW would let the
  /// page say All Languages over a transcript Fast produced.
  @Test("a re-polish freezes the new polisher but keeps the transcript's engine")
  func rePolishKeepsTheTranscriptsEngine() async {
    let lease = EngineLease()
    var engine = ASRBackendType.parakeet
    var polisher = LLMProvider.egOne
    let coordinator = makeCoordinator(
      lease: lease,
      beginRun: {
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: polisher,
          ollamaModel: nil, polishModel: polisher.rawValue, backendType: engine)
      })
    coordinator.choose(url: Self.anyURL)
    await settleUntil { if case .ready = coordinator.state { return true } else { return false } }
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    #expect(coordinator.runConfiguration?.backendType == .parakeet)

    // The user switches the shared engine and picks another polisher, then cleans again.
    engine = .whisper
    polisher = .ollama
    coordinator.rePolish()
    await settleUntil { coordinator.state == .finished }
    #expect(coordinator.runConfiguration?.polishProvider == .ollama, "the new polisher is frozen")
    #expect(coordinator.runConfiguration?.backendType == .parakeet, "the engine that made the words")
  }

  /// #3111: "Clean it again" re-runs the saved text through the real import runner, and the
  /// second pass is told the language exactly as the first was. When this fails, cleaning a
  /// Polish import again comes back in English.
  @Test("#3111 Clean it again names the language on the second pass, from the saved text")
  func rePolishNamesTheLanguage() async {
    let capture = NamedPromptCapture()
    let runner = FileImportRunner(
      keychainManager: KeychainManager(),
      localPolishers: .llamaForTests.replacingEGOne { _ in
        PromptCapturingPolisher(capture: capture)
      },
      egOneRuntime: ReadyEGOneRuntime(), additionalLocalRuntimes: [:], s1MiniRuntime: nil,
      // Polish only for the SAVED raw text: a second pass fed the first pass's cleaned output
      // (which differs from the raw text) would read as English and name nothing.
      outputClassifierHolder: nil,
      languageIdentifier: { text in
        text == FileImportRunnerTests.polishPart ? ("pl", 0.97) : ("en", 0.97)
      },
      promptPlanner: DefaultPromptPlanner(egOneFamily: .egOneEnvelopeNamedLanguage))
    runner.freeze(settings: FileImportRunnerTests.egOneSnapshot, vocabulary: nil, cloudModelList: nil)
    final class Parts: @unchecked Sendable { var seen: [String] = [] }
    let parts = Parts()
    let coordinator = makeCoordinator(
      lease: EngineLease(),
      transcribe: { _ in FileImportRunnerTests.polishPart },
      processPart: { part in
        parts.seen.append(part)
        return try await runner.process(part: part)
      })
    coordinator.choose(url: Self.anyURL)
    await settleUntil { if case .ready = coordinator.state { return true } else { return false } }
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    let firstPass = capture.systemPrompts.count
    #expect(firstPass > 0)

    coordinator.rePolish()
    await settleUntil { coordinator.state == .finished && capture.systemPrompts.count > firstPass }
    #expect(capture.systemPrompts.count > firstPass, "the second pass reached EG-1")
    #expect(capture.systemPrompts.allSatisfy { $0 == FileImportRunnerTests.namedPolishPrompt })
    #expect(
      parts.seen.allSatisfy { $0 == FileImportRunnerTests.polishPart },
      "every pass, the re-clean included, ran on the saved raw text")
  }

  // MARK: - Changing the polisher

  /// **The file is never read a second time.** That is the whole reason the raw transcript is kept, and
  /// the decode call count is the oracle: a re-polish that re-read the file would show two.
  @Test("changing the polisher re-runs from the transcript, never from the file")
  func rePolishNeverReadsTheFileAgain() async {
    let lease = EngineLease()
    let decodes = Counter()
    let coordinator = makeCoordinator(
      lease: lease,
      decode: { _ in
        await decodes.bump()
        return Self.decoded(seconds: 1.0)
      })

    coordinator.choose(url: Self.anyURL)
    await settleUntil { if case .ready = coordinator.state { return true } else { return false } }
    coordinator.start()
    await settleUntil { coordinator.state == .finished }
    #expect(await decodes.count == 1)

    coordinator.rePolish()
    await settleUntil { coordinator.state == .finished && !coordinator.parts.isEmpty }

    #expect(await decodes.count == 1, "changing the polisher read the file again")
    #expect(!coordinator.parts.isEmpty)
    #expect(lease.isBusy == false, "the re-polish left the engine claimed")
  }

  // MARK: - #3289: every run that took the engine hands the word check back

  /// The engine-release hook is where the app drops an import's cached word-check selection, so
  /// the word check's model is not held after the job. When one of these fails, a finished,
  /// stopped, rejected or failed import keeps about 500 MB in memory, or a refused Start releases
  /// something it never held. These pass on the code before #3289: they guard the terminals the
  /// new release call relies on, not the call itself.
  @MainActor private final class ReleaseCount { var value = 0 }

  private func readyCoordinator(
    lease: EngineLease, count: ReleaseCount,
    transcribe: @escaping @MainActor ([Float]) async throws -> String = { _ in "One. Two. Three." },
    processPart: @escaping @MainActor (String) async throws -> FileImportRunner.PartOutcome = {
      Self.outcome($0)
    },
    engineSelectionSettled: @escaping @MainActor () -> Bool = { true },
    ensureEngineReady: @escaping @MainActor () async -> FileImportCoordinator.EngineReadiness = {
      .ready
    }
  ) async -> FileImportCoordinator {
    let coordinator = makeCoordinator(
      lease: lease, transcribe: transcribe, processPart: processPart,
      engineSelectionSettled: engineSelectionSettled,
      ensureEngineReady: ensureEngineReady,
      onEngineReleased: { count.value += 1 })
    coordinator.choose(url: Self.anyURL)
    _ = await settleUntil {
      if case .ready = coordinator.state { return true } else { return false }
    }
    return coordinator
  }

  @Test("a finished run fires the engine-release hook once")
  func releaseHookOnFinish() async {
    let count = ReleaseCount()
    let coordinator = await readyCoordinator(lease: EngineLease(), count: count)
    coordinator.start()
    _ = await settleUntil { count.value >= 1 && coordinator.state == .finished }
    #expect(coordinator.state == .finished)
    #expect(count.value == 1)
  }

  @Test("a stopped run fires the hook once, only after its work exits")
  func releaseHookOnStop() async {
    let count = ReleaseCount()
    let gate = PartGate()
    let coordinator = await readyCoordinator(
      lease: EngineLease(), count: count,
      processPart: { text in
        await gate.wait()
        return Self.outcome(text)
      })
    coordinator.start()
    _ = await settleUntil { await gate.entered == 1 }
    coordinator.stop()
    #expect(count.value == 0, "released while a part was still inside the engine")
    await gate.releaseAll()
    _ = await settleUntil { count.value >= 1 }
    #expect(count.value == 1)
  }

  @Test("Clean it again fires the hook once more")
  func releaseHookOnRePolish() async {
    let count = ReleaseCount()
    let coordinator = await finishedCoordinator(
      lease: EngineLease(), onEngineReleased: { count.value += 1 })
    #expect(count.value == 1)
    coordinator.rePolish()
    _ = await settleUntil { count.value >= 2 && coordinator.state == .finished }
    #expect(coordinator.state == .finished)
    #expect(count.value == 2)
  }

  @Test("a rejection after the claim fires the hook once", arguments: [false, true])
  func releaseHookOnPostClaimRejection(requiresRetry: Bool) async {
    let count = ReleaseCount()
    let readinessCalls = Counter()
    let coordinator = await readyCoordinator(
      lease: EngineLease(), count: count,
      // Ready at the first check, and not ready again by the time the claim is taken.
      ensureEngineReady: {
        await readinessCalls.bump()
        if await readinessCalls.count == 1 { return .ready }
        return requiresRetry ? .requiresExplicitRetry : .notReady
      })
    coordinator.start()
    _ = await settleUntil { count.value >= 1 }
    #expect(
      coordinator.state == .rejected(requiresRetry ? .engineRequiresExplicitRetry : .engineNotReady))
    #expect(count.value == 1)
  }

  @Test("an installed engine requiring Retry refuses before the file claims it")
  func explicitRetryRefusesBeforeClaim() async {
    let count = ReleaseCount()
    let lease = EngineLease()
    let coordinator = await readyCoordinator(
      lease: lease, count: count, ensureEngineReady: { .requiresExplicitRetry })
    coordinator.start()
    _ = await settleUntil { coordinator.state == .rejected(.engineRequiresExplicitRetry) }
    #expect(coordinator.state == .rejected(.engineRequiresExplicitRetry))
    #expect(coordinator.file != nil)
    #expect(lease.isBusy == false)
    #expect(count.value == 0)
  }

  /// #3546 Chunk 12 whole-PR review r4: the user changed engines while the first readiness
  /// drive loaded the old one. When this fails, the import waits under its claim for a switch
  /// the engine owner defers until that claim is released: neither side finishes, and the
  /// held engine blocks dictation.
  @Test("an engine choice changed before the claim is refused, not awaited, under the claim")
  func changedSelectionUnderClaimIsRefused() async {
    let count = ReleaseCount()
    let readinessCalls = Counter()
    let coordinator = await readyCoordinator(
      lease: EngineLease(), count: count,
      engineSelectionSettled: { false },
      ensureEngineReady: {
        await readinessCalls.bump()
        return .ready
      })
    coordinator.start()
    _ = await settleUntil { count.value >= 1 }
    #expect(coordinator.state == .rejected(.engineNotReady))
    #expect(await readinessCalls.count == 1, "no readiness drive under the claim")
    #expect(coordinator.isEngineHeld == false, "the claim is released")
    #expect(count.value == 1)
  }

  /// #3546 Chunk 12 whole-PR review r6: the engine choice changes WHILE the readiness drive
  /// under the claim waits (an in-session Ultra activation). When this fails, the import
  /// freezes the new choice and transcribes on the old engine, or keeps waiting.
  @Test("an engine choice changed during the claimed readiness drive is refused")
  func selectionChangedDuringClaimedDriveIsRefused() async {
    let count = ReleaseCount()
    let readinessCalls = Counter()
    var settledReads = 0
    let coordinator = await readyCoordinator(
      lease: EngineLease(), count: count,
      // Settled before the drive, changed by the time it returns.
      engineSelectionSettled: {
        settledReads += 1
        return settledReads == 1
      },
      ensureEngineReady: {
        await readinessCalls.bump()
        return .ready
      })
    coordinator.start()
    _ = await settleUntil { count.value >= 1 }
    #expect(coordinator.state == .rejected(.engineNotReady))
    #expect(await readinessCalls.count == 2, "both drives ran; the second returned ready")
    #expect(settledReads == 2)
    #expect(coordinator.isEngineHeld == false, "the claim is released")
  }

  @Test("a run that fails after the claim fires the hook once")
  func releaseHookOnFailure() async {
    struct EngineBroke: Error {}
    let count = ReleaseCount()
    let coordinator = await readyCoordinator(
      lease: EngineLease(), count: count, transcribe: { _ in throw EngineBroke() })
    coordinator.start()
    _ = await settleUntil { count.value >= 1 }
    #expect(coordinator.isEngineHeld == false)
    #expect(count.value == 1)
  }

  @Test("a refused Start and a refused Clean it again never fire the hook")
  func releaseHookNeverOnRefusal() async {
    let lease = EngineLease()
    let count = ReleaseCount()
    let refused = await readyCoordinator(lease: lease, count: count)
    guard case .granted(let dictation) = lease.admit(.dictation) else {
      Issue.record("a fresh lease refused the first claim")
      return
    }
    refused.start()
    #expect(refused.state == .rejected(.engineBusy(.dictation)))
    #expect(count.value == 0)
    _ = lease.release(dictation)

    let finished = await finishedCoordinator(lease: lease, onEngineReleased: { count.value += 1 })
    #expect(count.value == 1)
    guard case .granted = lease.admit(.dictation) else {
      Issue.record("the fixture could not take the engine")
      return
    }
    finished.rePolish()
    #expect(count.value == 1, "a refused Clean it again released a claim it never took")
  }
}

// MARK: - #4353 D9: the cloud setup notice follows the document on screen

extension FileImportCoordinatorTests {
  /// Three capitalized sentences of 150 words each: over the local 200-word ceiling together,
  /// so the document is cut into one piece per sentence. Literal, so the expected words do not come
  /// from the splitter under test.
  private static let cloudSentences = ["alpha", "bravo", "charlie"].map { word in
    ([word.capitalized] + Array(repeating: word, count: 148) + ["\(word)."]).joined(separator: " ")
  }
  private static let goneModel = CloudPolishSetupOutcome.modelUnavailable(
    provider: .openAI, model: "gpt-x")

  /// A processor that refuses the "Bravo" piece with the gone model while `refuse` is set, and
  /// cleans every other piece. The cleaned text is the piece itself, so every word is checkable.
  /// With a `gate`, the "Bravo" piece is held inside the processor until the gate opens.
  private func cloudCoordinator(
    refuse: @escaping @MainActor () -> Bool, gate: PartGate? = nil
  ) -> FileImportCoordinator {
    makeCoordinator(
      lease: EngineLease(),
      transcribe: { _ in Self.cloudSentences.joined(separator: " ") },
      processPart: { piece in
        if let gate, piece.hasPrefix("Bravo") { await gate.wait() }
        guard refuse(), piece.hasPrefix("Bravo") else { return Self.outcome(piece) }
        return FileImportRunner.PartOutcome(
          text: piece, polishedText: nil, cloudSetup: Self.goneModel)
      })
  }

  private func startAndFinish(_ coordinator: FileImportCoordinator) async throws {
    coordinator.choose(url: Self.anyURL)
    try #require(await settleUntil { if case .ready = coordinator.state { return true }; return false })
    coordinator.start()
    try #require(await settleUntil { coordinator.state == .finished })
  }

  @Test("#4353 a gone model on one piece: one notice, every word of every piece still on screen")
  func cloudNoticeFromTheRealAppend() async throws {
    let coordinator = cloudCoordinator(refuse: { true })
    try await startAndFinish(coordinator)
    #expect(coordinator.parts.map(\.text) == Self.cloudSentences)
    #expect(coordinator.parts.map(\.cloudSetup) == [nil, Self.goneModel, nil])
    #expect(coordinator.parts.map(\.isUnpolished) == [false, true, false])
    #expect(coordinator.cloudSetupNotice == Self.goneModel)
  }

  @Test("#4353 the notice clears on a working Clean it again, on Start over and on a new file")
  func cloudNoticeLifecycle() async throws {
    var refuse = true
    let coordinator = cloudCoordinator(refuse: { refuse })
    try await startAndFinish(coordinator)
    #expect(coordinator.cloudSetupNotice == Self.goneModel)

    refuse = false
    coordinator.rePolish()
    try #require(await settleUntil {
      coordinator.state == .finished && coordinator.parts.count == Self.cloudSentences.count
        && coordinator.parts.allSatisfy { $0.isUnpolished == false }
    })
    #expect(coordinator.cloudSetupNotice == nil, "a working run kept the old notice")
    #expect(coordinator.parts.map(\.text) == Self.cloudSentences)

    refuse = true
    coordinator.rePolish()
    try #require(await settleUntil {
      coordinator.state == .finished && coordinator.cloudSetupNotice == Self.goneModel
    })
    try #require(await settleUntil { coordinator.isEngineHeld == false })
    coordinator.startOver()
    #expect(coordinator.cloudSetupNotice == nil, "Start over kept the old notice")

    try await startAndFinish(coordinator)
    #expect(coordinator.cloudSetupNotice == Self.goneModel)
    try #require(await settleUntil { coordinator.isEngineHeld == false })
    coordinator.choose(url: Self.anyURL)
    #expect(coordinator.cloudSetupNotice == nil, "a new file kept the old notice")
  }

  @Test("#4353 a gone-model piece from a stopped run cannot bring the notice back")
  func staleCloudOutcomeCannotRestoreTheNotice() async throws {
    let gate = PartGate()
    let coordinator = cloudCoordinator(refuse: { true }, gate: gate)
    coordinator.choose(url: Self.anyURL)
    try #require(await settleUntil { if case .ready = coordinator.state { return true }; return false })
    coordinator.start()
    try #require(await settleUntil { await gate.entered == 1 })

    coordinator.stop()
    await gate.releaseAll()
    // Every held and later piece passes the gate at once; the run is over when it hands the
    // engine back, and no piece of it may have landed.
    try #require(await settleUntil {
      await gate.releaseAll()
      return coordinator.isEngineHeld == false
    })
    #expect(coordinator.parts.map(\.text) == [Self.cloudSentences[0]], "stop keeps the finished piece")
    #expect(coordinator.parts.allSatisfy { $0.cloudSetup == nil })
    #expect(coordinator.cloudSetupNotice == nil, "a stopped run's piece raised the notice")
  }
}
