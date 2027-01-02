import AVFoundation
import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprStorage
import EnviousWisprAppKitTestSupport

/// #2772 finding 11 — imports reach History, and the RAW words get there first.
///
/// Founder: "We had agreed when planning this feature that transcriptions would be saved to
/// history once done." The approved plan said so in three places and none of it shipped: on
/// merged main, `TranscriptStore.save(_:)` had exactly two callers and neither was the file
/// import.
///
/// **What fails when these fail is a person losing words.** Product coverage, not a drift
/// guard: a forty-minute cleanup runs after the audio has been released, so words that are
/// not durable before the cleanup starts have nothing left to be recovered from.
@MainActor
@Suite("File import reaches History (#2772)", .tags(.productOutcome))
struct FileImportHistoryTests {

  /// Records every write, and can be told to refuse. A real store cannot be made to fail on
  /// demand, and the failing path is the one the approved plan writes a rule about.
  @MainActor
  private final class HistorySpy {
    private(set) var writes: [Transcript] = []
    var refuse = false
    private(set) var refusals = 0

    struct Refused: Error {}

    /// Inserting saves attempted, refused or not. `update` never counts here.
    private(set) var inserts = 0

    func save(_ transcript: Transcript) throws {
      inserts += 1
      if refuse {
        refusals += 1
        throw Refused()
      }
      writes.append(transcript)
      // A save puts the row in History, whatever happened to it before.
      rowWasDeleted = false
    }

    /// Whether the user removed this import from History. The real coordinator answers by
    /// looking for the row and finding nothing, which is what `exists` stands for.
    var rowWasDeleted = false

    func exists(_ id: UUID) -> Bool { !rowWasDeleted }

    /// History's current row: the last write for that id, unless the user deleted it.
    func current(_ id: UUID) -> Transcript? {
      rowWasDeleted ? nil : writes.last { $0.id == id }
    }

    /// #4075 S1: holds the next inserting save until `releaseHeldSave()`, the way a store
    /// write already submitted behaves: cancelling the waiting run does not withdraw it.
    var holdNextSave = false
    /// Deletes the row right after the next successful save, before its caller resumes.
    var deleteAfterNextSave = false
    private var heldSave: CheckedContinuation<Void, Never>?
    var isHoldingSave: Bool { heldSave != nil }

    /// The awaited save the coordinator calls.
    func submit(_ transcript: Transcript) async throws {
      if holdNextSave {
        holdNextSave = false
        await withCheckedContinuation { heldSave = $0 }
      }
      try save(transcript)
      if deleteAfterNextSave {
        deleteAfterNextSave = false
        rowWasDeleted = true
      }
    }

    func releaseHeldSave() {
      holdNextSave = false
      let held = heldSave
      heldSave = nil
      held?.resume()
    }

    /// The cleaned write, which may only ever update. Returning false is a deletion, not a
    /// failure, so it records neither a write nor a refusal.
    func update(_ transcript: Transcript) throws -> Bool {
      if refuse {
        refusals += 1
        throw Refused()
      }
      guard !rowWasDeleted else { return false }
      writes.append(transcript)
      return true
    }
  }

  private static let anyURL = URL(fileURLWithPath: "/tmp/marketing-sync.m4a")

  nonisolated private static func decoded() -> AudioFileDecoder.Decoded {
    AudioFileDecoder.Decoded(
      samples: Array(repeating: 0.1, count: 16_000), seconds: 61,
      byteCount: 279_000, codec: "AAC", sampleRate: 22_050, channelCount: 1)
  }

  private static func coordinator(
    spy: HistorySpy, raw: String = "um one two three", cleaned: String = "One two three.",
    polisherStarts: Bool = true,
    onPart: (@MainActor () -> Void)? = nil,
    onSpeakerStep: (@MainActor () -> Void)? = nil,
    onTranscribe: (@MainActor ([Float]) -> Void)? = nil,
    onRunTelemetry: (@MainActor () -> Void)? = nil,
    onEngineReleased: (@MainActor () -> Void)? = nil,
    decode: @escaping @Sendable (URL) async throws -> AudioFileDecoder.Decoded = { _ in
      Self.decoded()
    }
  ) -> FileImportCoordinator {
    FileImportCoordinator(
      decode: decode,
      transcribe: { samples, _, _, _ in
        onTranscribe?(samples)
        return ASRResult(
          text: raw, language: "en", duration: 0, processingTime: 0, backendType: .parakeet)
      },
      speakerLabeler: { _, _ in
        onSpeakerStep?()
        return .failed(.modelsUnavailable)
      },
      emitRunTelemetry: { _, _, _, _, _, _, _, _, _ in onRunTelemetry?() },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      onEngineReleased: { onEngineReleased?() },
      beginRun: { _ in
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
      },
      prepareLocalPolish: { _ in polisherStarts },
      saveToHistory: { try await spy.submit($0) },
      updateHistoryRow: { try spy.update($0) },
      mergeSpeakerFields: { _, _, _, _ in true },
      currentHistoryRow: { spy.current($0) },
      historyRowExists: { spy.exists($0) },
      processParts: serialFileImportTestProcessor { _, _ in
        onPart?()
        return FileImportRunner.PartOutcome(
          text: cleaned, polishedText: cleaned)
      })
  }

  /// #2854: a deadline-bounded wait on the condition, never a yield count. The
  /// earlier note here said cooperative yielding was what advanced the run; the
  /// coordinator's work is detached, so it is not.
  /// Owner: `FileImportSettle.swift`.
  @discardableResult
  private func settleUntil(_ condition: @MainActor @escaping () -> Bool) async -> Bool {
    await settleUntilObserved { condition() }
  }

  private func run(_ c: FileImportCoordinator) async {
    c.choose(url: Self.anyURL)
    await settleUntil { if case .ready = c.state { return true } else { return false } }
    c.start()
    await settleUntil { c.state == .finished }
  }

  /// Half a second of 16 kHz mono silence written as a WAV file.
  private static func writeClip() throws -> URL {
    let url = TestTemporaryDirectory.url
      .appendingPathComponent("ew-3147-import-\(UUID().uuidString).wav")
    let format = try #require(
      AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
    buffer.frameLength = 8_000
    try file.write(from: buffer)
    return url
  }

  @Test("#3147 PR3: an unchanged file keeps its link; one replaced during the decode keeps none")
  func sourceLinkOnlyForTheDecodedFile() async throws {
    let steady = try Self.writeClip()
    defer { try? FileManager.default.removeItem(at: steady) }
    let kept = Self.coordinator(spy: HistorySpy())
    kept.choose(url: steady)
    await settleUntil { if case .ready = kept.state { return true } else { return false } }
    #expect(kept.file?.sourceBookmark != nil)
    #expect(kept.file?.sourceFingerprint?.hasPrefix("v1:") == true)

    let swapped = try Self.writeClip()
    defer { try? FileManager.default.removeItem(at: swapped) }
    let replaced = Self.coordinator(
      spy: HistorySpy(),
      decode: { url in
        // Another app finishes rewriting the file while it is being decoded.
        var bytes = try Data(contentsOf: url)
        bytes.append(contentsOf: [UInt8](repeating: 7, count: 64))
        try bytes.write(to: url)
        return Self.decoded()
      })
    replaced.choose(url: swapped)
    await settleUntil { if case .ready = replaced.state { return true } else { return false } }
    #expect(replaced.file != nil, "the import itself still proceeds")
    #expect(replaced.file?.sourceBookmark == nil)
    #expect(replaced.file?.sourceFingerprint == nil)
  }

  /// The whole finding, in one row.
  @Test("a finished import is in History, named by the file it came from")
  func afinishedImportReachesHistory() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)

    #expect(!spy.writes.isEmpty, "nothing was written to History")
    #expect(spy.writes.last?.importedFileName == "marketing-sync.m4a")
    #expect(spy.writes.last?.isImported == true)
    #expect(c.isSavedToHistory)
  }

  /// A deletion the user made while the cleanup ran must stand.
  ///
  /// The two writes are minutes apart and History is reachable the whole time, so this is an
  /// ordinary thing to do: start a long import, go and tidy History, remove the row. The
  /// cleaned write then found no row, PUT ONE BACK, and rewrote its file. Found by the cloud
  /// review of PR #2786.
  ///
  /// The control is in the same test, because a rule that simply stopped writing would pass
  /// the first half and fail the second.
  @Test("an import deleted from History while it was cleaning does not come back")
  func adeletedImportStaysDeleted() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy, onPart: { spy.rowWasDeleted = true })
    await run(c)

    #expect(spy.writes.count == 1, "the cleaned write recreated a row the user deleted")
    #expect(spy.writes.last?.polishedText == nil, "the row put back carries the cleaned text")
    #expect(c.historyRowWasDeleted)
    #expect(!c.isSavedToHistory)
    #expect(c.historySaveFailure == nil, "a deletion is not a failure and offers no retry")
    // The words are still on screen, which is what makes the deletion safe to respect.
    #expect(!c.documentText.isEmpty)
    #expect(
      c.historySaveNotice
        == "You deleted this from History, so it is not saved there. Copy or save it before you leave."
    )

    // A deletion AFTER the run is the same fact, asked live: the badge must not keep
    // reporting a write that once succeeded.
    let late = HistorySpy()
    let lateRun = Self.coordinator(spy: late)
    await run(lateRun)
    #expect(lateRun.isSavedToHistory)
    late.rowWasDeleted = true
    #expect(!lateRun.isSavedToHistory)
    #expect(lateRun.historyRowWasDeleted)

    // The control: the same run with nothing deleted writes twice and says it saved.
    let kept = HistorySpy()
    let keptRun = Self.coordinator(spy: kept)
    await run(keptRun)
    #expect(kept.writes.count == 2)
    #expect(!keptRun.historyRowWasDeleted)
    #expect(keptRun.isSavedToHistory)
  }

  /// After a deletion, Clean it again is a fresh request for this document and writes the
  /// row anew, so the notice must stop saying it is gone. Found by Codex: the raw re-save
  /// left the deletion fact standing.
  @Test("cleaning again after a deletion writes the row back and drops the deletion notice")
  func cleaningAgainAfterADeletionWritesTheRowBack() async {
    let spy = HistorySpy()
    // Deleted during the FIRST cleanup only: the hook fires again on the re-clean, when the
    // raw row has been written twice, and must not stage a second deletion there.
    let c = Self.coordinator(
      spy: spy, onPart: { if spy.writes.count == 1 { spy.rowWasDeleted = true } })
    await run(c)
    #expect(c.historyRowWasDeleted)

    // The user restores the row by asking for the work again; the raw re-save recreates it.
    c.rePolish()
    await settleUntil { c.state == .finished }

    #expect(!c.historyRowWasDeleted, "the notice still says the row is gone")
    #expect(spy.writes.count == 3, "raw, then raw again, then cleaned")
    #expect(c.isSavedToHistory)
    #expect(c.historySaveNotice == nil)
  }

  /// #4075 S1: a deletion made after the raw save and before the cleanup's own raw gate must
  /// stand. Each run decides its raw save once; the cleanup's gate used to look at History
  /// again, find the row gone and insert it back, undoing a deletion made while the run was
  /// busy finding speakers. Clean it again is a new run and may still write the row back.
  @Test("a deletion between the raw save and the cleanup does not bring the row back")
  func aDeletionBetweenTheRawGatesStands() async throws {
    let spy = HistorySpy()
    var rawSavedAtDeletion: Bool?
    var deleted = false
    let c = Self.coordinator(
      spy: spy,
      onSpeakerStep: {
        // Only the first run's speaker step deletes; a re-clean does not run one.
        guard !deleted else { return }
        deleted = true
        rawSavedAtDeletion = spy.writes.count == 1 && spy.inserts == 1
        spy.rowWasDeleted = true
      })
    await run(c)
    try #require(c.state == .finished, "the originating run never finished")

    #expect(rawSavedAtDeletion == true, "the deletion was not staged after the raw save")
    #expect(spy.inserts == 1, "the cleanup's raw gate put back a row the user deleted")
    #expect(spy.writes.count == 1)
    #expect(c.historyRowWasDeleted)
    #expect(c.historySaveFailure == nil, "a deletion is not a failure and offers no retry")
    #expect(c.documentText.isEmpty == false, "the words must stay on screen")
    #expect(
      c.historySaveNotice
        == "You deleted this from History, so it is not saved there. Copy or save it before you leave."
    )

    // Clean it again is a new request for this document: it writes the row back once, under
    // the same identity, and the cleaned update lands on it.
    let firstID = try #require(spy.writes.first?.id)
    c.rePolish()
    try #require(await settleUntil { c.state == .finished }, "Clean it again never finished")
    #expect(spy.inserts == 2, "Clean it again did not write the deleted row back")
    #expect(spy.writes.count == 3, "raw, raw again, then cleaned")
    #expect(spy.writes.allSatisfy { $0.id == firstID })
    #expect(spy.writes.last?.polishedText != nil)
    #expect(c.historyRowWasDeleted == false)
    #expect(c.historySaveNotice == nil)
  }

  #if DEBUG
    private func isReady(_ c: FileImportCoordinator) -> Bool {
      if case .ready = c.state { return true } else { return false }
    }

    /// #4075 S1: the raw save is awaited. While it waits nothing downstream starts, and a
    /// held save that fails still stops the run after one attempt.
    @Test("a held raw save starts no speaker analysis or cleaning until it succeeds")
    func heldRawSaveGatesTheSlowHalf() async throws {
      for refuses in [false, true] {
        let spy = HistorySpy()
        spy.holdNextSave = true
        defer { spy.releaseHeldSave() }
        var speakerSteps = 0
        var cleanedParts = 0
        var settled: [Bool] = []
        let c = Self.coordinator(
          spy: spy, onPart: { cleanedParts += 1 }, onSpeakerStep: { speakerSteps += 1 })
        c.rawSaveDidSettleForTesting = { settled.append($0) }
        c.choose(url: Self.anyURL)
        try #require(await settleUntil { self.isReady(c) })
        c.start()
        try #require(await settleUntil { spy.isHoldingSave }, "the raw save never arrived")
        #expect(speakerSteps == 0)
        #expect(cleanedParts == 0)
        #expect(c.isRunning)
        spy.refuse = refuses
        spy.releaseHeldSave()
        try #require(await settleUntil { c.state == .finished }, "the run never finished")
        #expect(settled == [refuses == false])
        #expect(spy.inserts == 1)
        if refuses {
          #expect(speakerSteps == 0)
          #expect(cleanedParts == 0)
          #expect(c.historySaveFailure != nil)
          #expect(c.isSavedToHistory == false)
        } else {
          #expect(speakerSteps == 1)
          #expect(cleanedParts > 0)
          #expect(c.isSavedToHistory)
        }
      }
    }

    @Test("Clean it again of a deleted row waits for its raw save before cleaning")
    func heldRawSaveGatesAReClean() async throws {
      let spy = HistorySpy()
      var cleanedParts = 0
      let c = Self.coordinator(spy: spy, onPart: { cleanedParts += 1 })
      await run(c)
      try #require(c.state == .finished, "the first run never finished")
      spy.rowWasDeleted = true
      let partsBefore = cleanedParts
      spy.holdNextSave = true
      defer { spy.releaseHeldSave() }
      c.rePolish()
      try #require(await settleUntil { spy.isHoldingSave }, "the raw save never arrived")
      #expect(cleanedParts == partsBefore, "the cleanup ran before the raw words were saved")
      spy.releaseHeldSave()
      try #require(await settleUntil { c.state == .finished }, "Clean it again never finished")
      #expect(spy.inserts == 2)
      #expect(cleanedParts > partsBefore)
      #expect(c.isSavedToHistory)
    }

    /// #4075 S1: Stop while the raw save waits. The save still settles for the same stopped
    /// document: saved if it worked, unsaved if not, and nothing downstream starts.
    @Test("a Stop while the raw save waits keeps the stopped document's real save result")
    func stopDuringHeldRawSave() async throws {
      for refuses in [false, true] {
        let spy = HistorySpy()
        spy.holdNextSave = true
        defer { spy.releaseHeldSave() }
        var speakerSteps = 0
        var cleanedParts = 0
        var settled: [Bool] = []
        var engineReleases = 0
        let c = Self.coordinator(
          spy: spy, onPart: { cleanedParts += 1 }, onSpeakerStep: { speakerSteps += 1 },
          onEngineReleased: { engineReleases += 1 })
        c.rawSaveDidSettleForTesting = { settled.append($0) }
        c.choose(url: Self.anyURL)
        try #require(await settleUntil { self.isReady(c) })
        c.start()
        try #require(await settleUntil { spy.isHoldingSave }, "the raw save never arrived")
        c.stop()
        #expect(c.state == .stopped)
        spy.refuse = refuses
        spy.releaseHeldSave()
        try #require(await settleUntil { settled.count == 1 }, "the raw save never settled")
        try #require(await settleUntil { engineReleases == 1 }, "the old run never ended")
        #expect(settled == [refuses == false])
        #expect(c.state == .stopped)
        #expect(speakerSteps == 0)
        #expect(cleanedParts == 0)
        if refuses {
          #expect(c.isSavedToHistory == false)
          #expect(c.historySaveFailure != nil)
        } else {
          #expect(c.isSavedToHistory, "the stopped document's raw words were saved")
          #expect(c.historySaveFailure == nil)
        }
      }
    }

    /// #4075 S1: a file chosen while the old raw save waits gets nothing from that save.
    @Test("a new file chosen while the raw save waits is untouched by that save's result")
    func replacementDuringHeldRawSave() async throws {
      for refuses in [false, true] {
        let spy = HistorySpy()
        spy.holdNextSave = true
        defer { spy.releaseHeldSave() }
        var speakerSteps = 0
        var settled: [Bool] = []
        var engineReleases = 0
        var runTelemetry = 0
        var transcribed: [[Float]] = []
        let c = Self.coordinator(
          spy: spy, onSpeakerStep: { speakerSteps += 1 },
          onTranscribe: { transcribed.append($0) }, onRunTelemetry: { runTelemetry += 1 },
          onEngineReleased: { engineReleases += 1 })
        c.rawSaveDidSettleForTesting = { settled.append($0) }
        c.choose(url: Self.anyURL)
        try #require(await settleUntil { self.isReady(c) })
        c.start()
        try #require(await settleUntil { spy.isHoldingSave }, "the raw save never arrived")
        c.stop()
        c.choose(url: URL(fileURLWithPath: "/tmp/replacement.m4a"))
        try #require(await settleUntil { self.isReady(c) })
        let stateBefore = c.state
        let phaseBefore = c.phase
        let telemetryBefore = runTelemetry
        spy.refuse = refuses
        spy.releaseHeldSave()
        try #require(await settleUntil { settled.count == 1 }, "the raw save never settled")
        try #require(await settleUntil { engineReleases == 1 }, "the old run never ended")
        #expect(runTelemetry == telemetryBefore, "the old run reported a terminal outcome")
        #expect(c.file?.name == "replacement.m4a")
        #expect(c.state == stateBefore)
        #expect(c.phase == phaseBefore)
        #expect(c.historyID == nil, "the replacement took the old file's History identity")
        #expect(c.historySaveFailure == nil, "the old save's failure reached the new file")
        #expect(c.isSavedToHistory == false)
        #expect(speakerSteps == 0)
        // The replacement's own audio is intact: its run transcribes real samples.
        spy.refuse = false
        c.start()
        try #require(await settleUntil { c.state == .finished }, "the replacement never finished")
        #expect(transcribed.count == 2)
        #expect(transcribed.last?.isEmpty == false, "the replacement's audio was cleared")
      }
    }

    /// #4075 S1: Clean it again pressed while the stopped run's raw save still waits. The
    /// old run still holds the engine, so today's admission refuses it; once that save
    /// settles, Clean it again works and finds the raw words already saved.
    @Test("Clean it again during a stopped run's raw save is refused, then works after it settles")
    func reCleanDuringHeldRawSave() async throws {
      let spy = HistorySpy()
      spy.holdNextSave = true
      defer { spy.releaseHeldSave() }
      var settled: [Bool] = []
      var engineReleases = 0
      let c = Self.coordinator(spy: spy, onEngineReleased: { engineReleases += 1 })
      c.rawSaveDidSettleForTesting = { settled.append($0) }
      c.choose(url: Self.anyURL)
      try #require(await settleUntil { self.isReady(c) })
      c.start()
      try #require(await settleUntil { spy.isHoldingSave }, "the raw save never arrived")
      c.stop()
      c.rePolish()
      #expect(c.isRunning == false, "Clean it again started while the old run held the engine")
      spy.releaseHeldSave()
      try #require(await settleUntil { settled.count == 1 }, "the raw save never settled")
      try #require(await settleUntil { engineReleases == 1 }, "the old run kept the engine")
      c.rePolish()
      try #require(await settleUntil { c.state == .finished }, "Clean it again never finished")
      #expect(spy.inserts == 1, "the raw words were already saved; nothing to insert again")
      #expect(spy.writes.last?.polishedText != nil)
      #expect(c.isSavedToHistory)
    }
  #endif

  /// #4075 S1: the raw save lands and the row is deleted before the run resumes. That run's
  /// raw decision stays satisfied, so its cleanup gate does not write the row back; a later
  /// Clean it again still may.
  @Test("a row deleted as the raw save lands stays deleted for that run")
  func aDeletionAsTheRawSaveLandsStands() async throws {
    let spy = HistorySpy()
    spy.deleteAfterNextSave = true
    let c = Self.coordinator(spy: spy)
    await run(c)
    try #require(c.state == .finished, "the originating run never finished")
    #expect(spy.inserts == 1, "the run's cleanup gate put back a row the user deleted")
    #expect(c.historyRowWasDeleted)
    c.rePolish()
    try #require(await settleUntil { c.state == .finished }, "Clean it again never finished")
    #expect(spy.inserts == 2)
    #expect(c.historyRowWasDeleted == false)
  }

  /// #4075 S1: the importer wired to the REAL History coordinator, the way WisprBootstrapper
  /// wires it, on a temporary store. The raw save, the cleaned update and the speaker write go
  /// through History's queue and storage worker; the fresh store is the oracle.
  private static func coordinatorOnRealHistory(
    _ history: TranscriptCoordinator, onSpeakerStep: (@MainActor () async -> Void)? = nil
  ) -> FileImportCoordinator {
    FileImportCoordinator(
      decode: { _ in Self.decoded() },
      transcribe: { _, _, _, _ in
        ASRResult(
          text: "um one two three", language: "en", duration: 0, processingTime: 0,
          backendType: .parakeet)
      },
      speakerLabeler: { _, _ in
        await onSpeakerStep?()
        return .failed(.modelsUnavailable)
      },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      beginRun: { _ in
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
      },
      saveToHistory: { try await history.saveAndShow($0) },
      updateHistoryRow: { try await history.updateExistingRow($0) },
      mergeSpeakerFields: { id, _, analysis, turns in
        try await history.mergeSpeakerFields(id: id, analysis: analysis, turns: turns)
      },
      writeExplicitRename: { id, analysis, turns, rename in
        try await history.mergeSpeakerFields(
          id: id, analysis: analysis, turns: turns, explicitRename: rename)
      },
      currentHistoryRow: { history.currentRow(id: $0) },
      historyRowExists: { history.hasRow(id: $0) },
      processParts: serialFileImportTestProcessor { _, _ in
        FileImportRunner.PartOutcome(text: "One two three.", polishedText: "One two three.")
      })
  }

  @Test("through the real History, an import lands raw then cleaned, and a deletion mid-run stands")
  func importThroughTheRealHistory() async throws {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4075-import-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let history = TranscriptCoordinator(store: TranscriptStore(directory: dir))
    let c = Self.coordinatorOnRealHistory(history)
    await run(c)
    try #require(c.state == .finished, "the import never finished")
    let id = try #require(c.historyID)
    let fresh = try await TranscriptStore(directory: dir).loadAll()
    let row = try #require(fresh.first { $0.id == id })
    #expect(row.text == "um one two three")
    #expect(row.polishedText == "One two three.")
    #expect(row.importedFileName == "marketing-sync.m4a")
    #expect(c.isSavedToHistory)

    // A deletion between the raw save and the cleanup, through the real History: it stands.
    let dir2 = TestTemporaryDirectory.url
      .appendingPathComponent("ew-4075-import-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir2) }
    let history2 = TranscriptCoordinator(store: TranscriptStore(directory: dir2))
    var deletedBeforeCleanup: Bool?
    var deleter: FileImportCoordinator?
    let c2 = Self.coordinatorOnRealHistory(
      history2,
      onSpeakerStep: {
        // Between the raw save and the cleanup: the delete commits before the run goes on.
        guard deletedBeforeCleanup == nil, let id = deleter?.historyID,
          let row = history2.currentRow(id: id)
        else { return }
        await history2.delete(row)
        deletedBeforeCleanup = history2.hasRow(id: id) == false
      })
    deleter = c2
    await run(c2)
    try #require(c2.state == .finished, "the second import never finished")
    try #require(deletedBeforeCleanup == true, "the deletion was not committed before the cleanup")
    let id2 = try #require(c2.historyID)
    #expect(history2.hasRow(id: id2) == false, "the import put back a row the user deleted")
    #expect(try await TranscriptStore(directory: dir2).loadAll().contains { $0.id == id2 } == false)
    #expect(c2.historyRowWasDeleted)
  }

  #if DEBUG
    /// #4075 S1, cloud review of PR #4095: Clean it again of a deleted row queues its raw
    /// save; a Stop before that save lands restores the kept cleanup. The settlement's cleaned
    /// update runs after the raw save, so History holds the cleanup the screen shows.
    @Test("a Stop while Clean it again's raw save of a deleted row waits still saves the kept cleanup")
    func stopDuringReCleanRawSaveOfADeletedRow() async throws {
      let dir = TestTemporaryDirectory.url
        .appendingPathComponent("ew-4075-import-\(UUID().uuidString)", isDirectory: true)
      defer { try? FileManager.default.removeItem(at: dir) }
      let history = TranscriptCoordinator(store: TranscriptStore(directory: dir))
      let c = Self.coordinatorOnRealHistory(history)
      await run(c)
      try #require(c.state == .finished, "the import never finished")
      let id = try #require(c.historyID)
      let row = try #require(history.currentRow(id: id))
      await history.delete(row)
      try #require(history.hasRow(id: id) == false, "the delete did not land")

      let gate = TranscriptCoordinatorMeetingTests.WorkerGate()
      defer { gate.releaseAll() }
      history.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = { gate.hook() }
      c.rePolish()
      try #require(await gate.waitForStart(), "Clean it again's raw save never reached the worker")
      c.stop()
      #expect(history.hasRow(id: id) == false, "the raw save landed before the Stop")
      gate.releaseAll()
      try #require(
        await settleUntil { c.hasPendingSettlement == false }, "the restoration never settled")
      #expect(gate.anyTimedOut == false)
      let fresh = try await TranscriptStore(directory: dir).loadAll()
      let saved = try #require(fresh.first { $0.id == id }, "the raw save did not recreate the row")
      #expect(saved.polishedText == "One two three.", "History kept the raw words")
      #expect(c.isSavedToHistory)
    }
  #endif

  /// The saved badge answers about the words ON SCREEN (#2772).
  ///
  /// Staged with the raw write landed and the cleaned write refused, which leaves History
  /// holding the raw words under a document with cleaned parts. That is what a Stop after one
  /// part looks like too. With Show original words pressed the screen and Copy both carry
  /// the raw transcript, which IS saved, and the badge used to compare the cleaned document
  /// and say it was not. Found by the cloud review of PR #2786.
  @Test("with the original words showing, the badge reports whether THOSE are saved")
  func theBadgeFollowsTheToggle() async {
    let spy = HistorySpy()
    // The raw write has already landed when the first part runs; refusing from here on
    // leaves the cleaned write unsaved.
    let c = Self.coordinator(spy: spy, onPart: { spy.refuse = true })
    await run(c)
    #expect(spy.writes.count == 1)
    #expect(!c.parts.isEmpty, "the staging needs a cleaned part on screen")

    #expect(!c.isSavedToHistory, "the cleaned document was refused and still reads as saved")
    #expect(c.exportText == "One two three.")

    c.documentView = .original
    #expect(c.isSavedToHistory, "the raw words are on screen and in History")
    #expect(c.externalImportBlock == .unsavedDocument)
    #expect(
      c.startOverDiscardsUnsavedWork,
      "New transcription would clear the only cleaned copy without asking")
    #expect(c.discardWarning == FileImportCoordinator.cleanedVersionUnsavedWarning)
    #expect(c.exportText == "um one two three")
    #expect(c.historySaveNotice == nil)

    c.documentView = .cleaned
    #expect(!c.isSavedToHistory)
  }

  @Test("A shared copy leaves its transcript and identity in History without keeping staged audio")
  func sharedCopyLeavesNoTemporaryPlaybackLink() async throws {
    let source = try Self.writeClip()
    let directory = TestTemporaryDirectory.url
      .appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    defer {
      try? FileManager.default.removeItem(at: source)
      try? FileManager.default.removeItem(at: directory)
    }
    let transfer = SharedMediaTransfer(root: directory)
    let receiver = directory.appendingPathComponent("Receiving App.app")
    let offer = try transfer.offer(
      source, suffix: "wav", suggestedName: "Interview.wav", receiver: receiver)
    let spy = HistorySpy()
    let coordinator = Self.coordinator(spy: spy)
    var claim = transfer.claim(offer, receiver: receiver)
    let staged = try #require(claim?.url)
    let stagedDeleted = BoundedWait.Signal()
    do {
      let selected = try #require(claim)
      selected.observeReleaseForTesting { stagedDeleted.fire() }
      #expect(coordinator.chooseSharedMedia(selected))
    }
    claim = nil
    try #require(await settleUntil {
      if case .ready = coordinator.state { return true }
      return false
    })
    // Wait for `SharedMediaTransfer.Claim` teardown rather than `.ready` alone (#5669).
    try await BoundedWait.until(stagedDeleted)
    #expect(coordinator.file?.isSharedMediaCopy == true)
    #expect(coordinator.externalImportBlock == .fileInHand)
    #expect(spy.writes.isEmpty, "Share selected the file without starting transcription")
    #expect(FileManager.default.fileExists(atPath: staged.path) == false)
    #expect(FileManager.default.fileExists(atPath: source.path))
    coordinator.start()
    try #require(await settleUntil { coordinator.state == .finished })
    let row = try #require(spy.writes.last)
    #expect(row.importedFileName == "Interview.wav")
    #expect(row.sourceBookmark == nil)
    #expect(row.sourceFingerprint != nil)
    #expect(coordinator.externalImportBlock == nil)
  }

  /// A deletion followed by Stop never reaches the cleaned write, so a flag set there
  /// missed it and the badge said "Saved to History" over a row that was gone. Found by the
  /// cloud review of PR #2786. The badge now asks History itself.
  @Test("a row deleted and then stopped before cleanup finishes is not reported saved")
  func aDeletedThenStoppedImportIsNotReportedSaved() async {
    let spy = HistorySpy()
    let box = CoordinatorBox()
    let c = Self.coordinator(
      spy: spy,
      onPart: {
        spy.rowWasDeleted = true
        box.coordinator?.stop()
      })
    box.coordinator = c
    c.choose(url: Self.anyURL)
    await settleUntil { if case .ready = c.state { return true } else { return false } }
    c.start()
    await settleUntil { c.state == .stopped }

    #expect(spy.writes.count == 1)
    #expect(!c.isSavedToHistory, "the badge reports a row the user deleted")
    #expect(c.historyRowWasDeleted)
    #expect(c.historySaveNotice?.contains("You deleted this from History") == true)
    // With the original words showing, the answer is the same: those are gone too.
    c.documentView = .original
    #expect(!c.isSavedToHistory)
  }

  /// The Continue gate admits an installed bundled engine whatever its server is doing and
  /// leaves health to the run. The run then discarded the answer, so an engine that failed
  /// to start produced a whole document of raw words with no refusal anywhere. Found by the
  /// cloud review of PR #2786.
  @Test("a bundled polisher that does not start refuses the cleanup, after the words are safe")
  func aPolisherThatDoesNotStartRefusesTheCleanup() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy, polisherStarts: false)
    c.choose(url: Self.anyURL)
    await settleUntil { if case .ready = c.state { return true } else { return false } }
    c.start()
    await settleUntil { if case .rejected = c.state { return true } else { return false } }

    #expect(c.state == .rejected(.polisherNotReady))
    #expect(c.step == .done, "the refusal renders beside the words, not on Upload")
    #expect(spy.writes.count == 1, "the raw words were not made durable before the refusal")
    #expect(c.parts.isEmpty, "the cleanup ran against an engine that never started")
    #expect(c.hasDocument)
    #expect(c.isSavedToHistory)
    #expect(!c.canRetry, "Try again would re-transcribe; only the cleanup needs redoing")
  }

  /// #5613: the finished card says "ready" only about words that are in History, so an end is
  /// told after the run's writes, once, and by what History took.
  @Test("a run says ready only when History has its words", arguments: ["saved", "refused", "raw"])
  func theEndFollowsHistory(_ kind: String) async {
    let spy = HistorySpy()
    let c = Self.coordinator(
      spy: spy, polisherStarts: kind != "raw",
      onPart: { if kind == "refused" { spy.refuse = true } })
    var ends: [FileImportCoordinator.RunEnd] = []
    var settling: [Bool] = []
    c.onRunNotice = { notice in
      guard case .ended(let end, _) = notice else { return }
      ends.append(end)
      settling.append(c.isSettlingRunPersistence)
    }
    c.choose(url: Self.anyURL)
    await settleUntil { c.isReadyToRun }
    c.start()
    await settleUntil { !ends.isEmpty && !c.isEngineHeld }
    #expect(ends == [kind == "saved" ? .ready : .needsAttention])
    #expect(settling == [false], "told before the writes were done")
  }

  /// Lets a hook fired from inside the run reach the coordinator that owns it.
  @MainActor
  private final class CoordinatorBox {
    var coordinator: FileImportCoordinator?
  }

  /// The marked-up view (#2773) exports the CLEANED text, because marks have no plain-text
  /// form, and reports the cleanup's counts from the two texts the run holds.
  @Test("the marked-up view exports cleaned words and counts what the cleanup did")
  func theMarkedUpViewExportsCleanedAndCounts() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)
    c.documentView = .markedUp
    #expect(!c.screenShowsRawWords)
    #expect(c.exportText == "One two three.")
    #expect(c.isSavedToHistory, "the cleaned document is what is saved and what exports")
    // Nothing until the comparison has been made off the main actor.
    #expect(c.markedUp == nil)
    await c.prepareMarkedUp()
    // "um one two three" → "One two three.": one word removed, nothing changed.
    #expect(c.markedUp?.removedWords == 1)
    #expect(c.markedUp?.changedWords == 0)
    #expect(c.markedUp?.segments.map(\.kind) == [.removed, .same, .same, .same])
    // A new file starts on Cleaned again, with no comparison carried over.
    c.startOver()
    #expect(c.documentView == .cleaned)
    #expect(c.markedUp == nil)
  }

  /// After a Stop, the passages the cleanup never reached are not "removed" (#2773). The
  /// comparison runs against the finished parts plus the untouched tail. Found by Codex; the
  /// first version of this test stopped from the FIRST part, which lands nothing, and
  /// guarded itself out. It now stops during the second, so one part is finished and at
  /// least one piece is still waiting.
  @Test("a stopped import compares against the untouched tail, not against nothing")
  func aStoppedImportDoesNotMarkTheTailRemoved() async throws {
    let spy = HistorySpy()
    let box = CoordinatorBox()
    let raw = Array(repeating: "alpha", count: 600).joined(separator: " ") + " four five six"
    let calls = CallCounter()
    let c = Self.coordinator(
      spy: spy, raw: raw, cleaned: "Alpha.",
      onPart: {
        calls.count += 1
        if calls.count == 2 { box.coordinator?.stop() }
      })
    box.coordinator = c
    c.choose(url: Self.anyURL)
    #expect(await settleUntil { if case .ready = c.state { return true } else { return false } })
    c.start()
    #expect(await settleUntil { c.state == .stopped })
    try #require(c.parts.count == 1)
    try #require(c.pendingPieces.count > 1)

    c.documentView = .markedUp
    await c.prepareMarkedUp()
    let result = try #require(c.markedUp)
    // EVERY word of every waiting passage is untouched, not only the distinctive one: the
    // first passage's alphas may be removed, the waiting passages' alphas may not.
    let firstPassageWords = c.pendingPieces[0].split(whereSeparator: \.isWhitespace).count
    #expect(result.removedWords == firstPassageWords - 1, "\(result.removedWords) removed")
    #expect(result.changedWords == 0)
    let waitingWords = c.pendingPieces.dropFirst().joined(separator: " ")
      .split(whereSeparator: \.isWhitespace).count
    #expect(result.segments.suffix(waitingWords).allSatisfy { $0.kind == .same })
    let tail = try #require(result.segments.first { $0.text == "four" })
    #expect(tail.kind == .same, "an unfinished passage was marked \(tail.kind)")
    // And the rendering rebuilds the transcript byte for byte across the passage cuts: the
    // splitter drops the whitespace between its pieces, and a version that concatenated them
    // rendered "alphaalpha" at every boundary. Codex, confirming round.
    #expect(result.segments.map { $0.text + $0.trailing }.joined() == raw)
    // Copy, Save and Share follow the screen: the untouched tail the view shows is in the
    // export, and the Cleaned view's export stays the finished prefix alone. Found by the
    // cloud review of PR #2799.
    #expect(c.exportText.contains("four five six"), "the marked-up export dropped the visible tail")
    #expect(c.exportText.hasPrefix("Alpha."))
    // The untouched part of the export is the transcript's own text from the first piece's
    // end, whitespace included: nothing invented between the pieces. Found by the cloud review.
    let firstPiece = c.pendingPieces[0]
    let tailStart = raw.range(of: firstPiece)!.upperBound
    #expect(c.exportText == "Alpha." + String(raw[tailStart...]))
    c.documentView = .cleaned
    #expect(!c.exportText.contains("four"))
  }

  @MainActor
  private final class CallCounter {
    var count = 0
  }

  /// **The ordering IS the feature.** The raw words must be durable before the slow half
  /// starts, because by then the audio has been released and there is nothing left to redo
  /// the transcription from.
  @Test("the raw words are written BEFORE any cleaning happens")
  func rawWordsAreWrittenFirst() async {
    let spy = HistorySpy()
    // **Asked from INSIDE the cleaning**, not from the finished list. Reading the order
    // afterwards cannot tell a write that preceded the cleaning from one that merely
    // appeared earlier in the array, so the first version of this row would have passed
    // against a re-polish that saved nothing until the very end. Found by Codex.
    var rawWasDurableWhenCleaningStarted: Bool?
    let c = Self.coordinator(
      spy: spy,
      onPart: {
        if rawWasDurableWhenCleaningStarted == nil {
          rawWasDurableWhenCleaningStarted = spy.writes.contains {
            $0.text == "um one two three" && $0.polishedText == nil
          }
        }
      })
    await run(c)

    #expect(
      rawWasDurableWhenCleaningStarted == true,
      "cleaning began before the raw words were saved")
    #expect(spy.writes.count >= 2, "expected a raw write and a finished write")
    #expect(spy.writes.first?.text == "um one two three", "the first write is not the raw words")
    #expect(spy.writes.first?.polishedText == nil)
  }

  /// The same question about a RE-POLISH, which reaches the cleaning by a different door.
  /// A document whose first write was refused could otherwise lose everything to a second
  /// interrupted cleanup. Found by Codex.
  @Test("a re-polish also saves the raw words before cleaning")
  func arePolishSavesRawBeforeCleaning() async {
    let spy = HistorySpy()
    spy.refuse = true
    var rawWasDurableWhenCleaningStarted: Bool?
    let c = Self.coordinator(
      spy: spy,
      onPart: {
        if rawWasDurableWhenCleaningStarted == nil {
          rawWasDurableWhenCleaningStarted = spy.writes.contains { $0.polishedText == nil }
        }
      })
    await run(c)
    #expect(spy.writes.isEmpty)

    spy.refuse = false
    c.rePolish()
    await settleUntil { spy.writes.count >= 2 }

    #expect(
      rawWasDurableWhenCleaningStarted == true,
      "the re-polish began cleaning before the raw words were saved")
  }

  /// One recording, one row. The store names its file by id, so two ids would be two rows for
  /// one import and History would show the recording twice.
  @Test("both writes share one identity, so History holds one row")
  func bothWritesShareOneIdentity() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)

    let ids = Set(spy.writes.map(\.id))
    #expect(ids.count == 1, "expected one History identity, found \(ids.count)")
    #expect(c.historyID == ids.first)
  }

  /// The promise the page makes on the screen that says "Original kept".
  @Test("the finished write never overwrites the original words")
  func theOriginalSurvivesTheUpdate() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)

    #expect(
      spy.writes.last?.text == "um one two three",
      "the original words were replaced by the cleaned ones")
    #expect(spy.writes.last?.polishedText == "One two three.")
  }

  /// The approved plan's failure table, and the direction matters: cleaning into a document
  /// nobody can save is how a user loses words while watching a progress bar.
  @Test("a refused first write stops the run before any cleaning")
  func arefusedFirstWriteStopsTheRun() async throws {
    let spy = HistorySpy()
    spy.refuse = true
    var speakerSteps = 0
    var cleanedParts = 0
    let c = Self.coordinator(
      spy: spy, onPart: { cleanedParts += 1 }, onSpeakerStep: { speakerSteps += 1 })
    await run(c)
    try #require(c.state == .finished, "the originating run never finished")

    #expect(spy.writes.isEmpty, "a write succeeded after the store refused")
    #expect(spy.refusals == 1, "the run retried a write it was told to stop on")
    #expect(spy.inserts == 1, "the second raw gate tried the refused save again")
    #expect(speakerSteps == 0, "speaker analysis ran on words that were not saved")
    #expect(cleanedParts == 0, "the cleanup ran on words that were not saved")
    #expect(c.parts.isEmpty, "the run cleaned parts after failing to save the words")
    #expect(!c.isSavedToHistory, "the screen would claim a save that did not happen")
    #expect(c.hasDocument, "the raw words must still be on screen to copy")
    #expect(
      c.historySaveNotice
        == "Copy or save this transcript before starting over."
    )
    #expect(c.nothingSavedToHistory, "Done would not say the transcript is unsaved")
    #expect(c.startOverDiscardsUnsavedWork, "New transcription would clear unsaved words without asking")
  }

  /// A re-polish of a document whose first write was refused has no row to update, so it must
  /// write one. Without this the cleaned words would have nowhere to land and the retry would
  /// look identical to the original failure.
  @Test("a re-polish with no saved row writes the raw words first")
  func arePolishWithoutARowWritesOneFirst() async {
    let spy = HistorySpy()
    spy.refuse = true
    let c = Self.coordinator(spy: spy)
    await run(c)
    #expect(spy.writes.isEmpty)

    spy.refuse = false
    c.rePolish()
    await settleUntil { spy.writes.count >= 2 }

    #expect(spy.writes.count >= 2, "the retry did not write the raw words before the cleaned ones")
    #expect(spy.writes.first?.polishedText == nil)
    #expect(c.isSavedToHistory)
  }

  /// Stopping after one cleaned part leaves a document that matches neither write. The badge
  /// claimed "Saved to History" over it, because both writes had reported success. Found by
  /// Codex.
  ///
  /// **Every assertion runs unconditionally.** The first version wrapped them in an `if` that
  /// checked the very situation it was meant to prove, so a run that never produced a partial
  /// document passed without testing anything. Codex named that; the input is now long enough
  /// to split into several parts and the Stop is fired from inside the second one, so the
  /// state is STAGED rather than hoped for.
  @Test("a part-cleaned document is not reported as saved")
  func apartialDocumentIsNotReportedAsSaved() async {
    let spy = HistorySpy()
    let raw = Array(repeating: "one two three four five.", count: 300).joined(separator: " ")

    var calls = 0
    var c: FileImportCoordinator!
    c = Self.coordinator(
      spy: spy, raw: raw,
      onPart: {
        calls += 1
        if calls == 2 { c.stop() }
      })

    c.choose(url: Self.anyURL)
    #expect(await settleUntil { if case .ready = c.state { return true } else { return false } })
    c.start()
    #expect(await settleUntil { c.state == .stopped })

    #expect(c.parts.count == 1, "the Stop did not land after exactly one cleaned part")
    #expect(spy.writes.count == 1, "only the raw write should have happened")
    #expect(c.documentText != spy.writes.last?.displayText)
    #expect(!c.isSavedToHistory, "the badge claimed a save for words that were not saved")
    #expect(
      c.historySaveNotice
        == "Your original words are saved to History. This cleaned version is not. Copy or save it before you leave.",
      "the user was told nothing, or the wrong thing, about the mismatch")
  }

  /// Two writes, one recording, one moment in time. Rebuilding the row per write took
  /// `Date()` each time, so the two disagreed about when the recording happened. Found by
  /// Codex.
  @Test("both writes describe the same recording, not the moment of the write")
  func bothWritesDescribeTheSameRecording() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)

    #expect(spy.writes.count >= 2)
    #expect(
      spy.writes.first?.createdAt == spy.writes.last?.createdAt,
      "the two writes disagree about when the recording happened")
    #expect(spy.writes.first?.backendType == spy.writes.last?.backendType)
    #expect(spy.writes.first?.importedFileName == spy.writes.last?.importedFileName)
  }

  /// **A row must not claim an AI polish that did not happen.** Same defect as the Done
  /// header's credit, in the persisted copy: six readers treat a non-nil `polishedText` as
  /// evidence a polisher ran, from the History badge to the polish-success metric. Found by
  /// the cloud review of PR #2786.
  @Test("a document with no successful polish carries no AI evidence")
  func nopolishMeansNoAIEvidence() async {
    let spy = HistorySpy()
    let c = FileImportCoordinator(
      decode: { _ in Self.decoded() },
      transcribe: { _, _, _, _ in
        ASRResult(
          text: "um one two three", language: "en", duration: 0, processingTime: 0,
          backendType: .parakeet)
      },
      engineAdmission: .live(lease: EngineLease(), as: .fileImport),
      beginRun: { _ in
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
      },
      saveToHistory: { try spy.save($0) },
      updateHistoryRow: { try spy.update($0) },
      mergeSpeakerFields: { _, _, _, _ in true },
      currentHistoryRow: { spy.current($0) },
      historyRowExists: { spy.exists($0) },
      // Every part comes back with NO polished text, which is what a bypassed or entirely
      // failed polish produces.
      processParts: serialFileImportTestProcessor { part, _ in
        FileImportRunner.PartOutcome(text: part, polishedText: nil)
      })
    await run(c)

    let final = spy.writes.last
    #expect(final != nil)
    #expect(final?.polishedText == nil, "the row claims an AI polish that never ran")
    #expect(final?.llmProvider == nil, "the row credits an engine that did nothing")
    #expect(final?.llmModel == nil)
    // The derived document still survives: numbers, dates and saved words are real work.
    #expect(final?.processedText != nil, "the derived document was thrown away")
    #expect(final?.text == "um one two three", "the original words changed")
  }

  /// The other direction, so a rule that stripped evidence from every row would fail here.
  @Test("a successful polish still carries its provenance")
  func asuccessfulPolishKeepsItsProvenance() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)

    #expect(spy.writes.last?.polishedText == "One two three.")
    #expect(spy.writes.last?.llmProvider == "egOne")
    #expect(spy.writes.last?.llmModel == "eg-1")
  }

  /// A different file is a different recording. Carrying the id forward would make the next
  /// import overwrite the last one's words, because the store keys on id.
  @Test("starting over takes a new identity")
  func startingOverTakesANewIdentity() async {
    let spy = HistorySpy()
    let c = Self.coordinator(spy: spy)
    await run(c)
    let first = c.historyID
    #expect(first != nil)

    c.startOver()
    #expect(c.historyID == nil, "the finished import's identity survived Start Over")

    await run(c)
    #expect(c.historyID != nil)
    #expect(c.historyID != first, "the second import would overwrite the first one's row")
  }
}
