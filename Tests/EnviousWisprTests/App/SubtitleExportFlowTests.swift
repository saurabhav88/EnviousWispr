import AVFoundation
import AppKit
import Darwin
import EnviousWisprASR
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Observation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprLivePreview
@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprStorage

/// End-to-end flow tests covering subtitle export contracts across FileImportCoordinator,
/// TranscriptRetranscription / TranscriptCoordinator, MeetingCoordinator timing settlement &
/// launch recovery, MeetingExport strict echo hiding, pre-publish proof/stamp checks, and
/// MeetingGapMarker parity (#5044).
#if DEBUG
@MainActor
@Suite(
  "Subtitle export flow contracts (#5044)", .tags(.productOutcome, .localParallel),
  .timeLimit(.minutes(1)))
struct SubtitleExportFlowTests {

  // MARK: - Helpers

  private final class Sandbox {
    let root: URL
    var transcriptsURL: URL { root.appendingPathComponent("transcripts", isDirectory: true) }
    var meetingsURL: URL { root.appendingPathComponent("Meetings", isDirectory: true) }

    init() throws {
      root = TestTemporaryDirectory.url
        .appendingPathComponent("5044-flow-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    func cleanup() {
      try? FileManager.default.removeItem(at: root)
    }
  }

  private final class TimedFakeEngines: ImportedASREngines {
    var result: ASRResult
    var holdsTranscribe = false
    private(set) var enteredTranscribe = false
    private var transcribeContinuation: CheckedContinuation<Void, Never>?

    init(result: ASRResult, holdsTranscribe: Bool = false) {
      self.result = result
      self.holdsTranscribe = holdsTranscribe
    }

    func load(_ selection: ImportedASRSelection) async throws {}

    func transcribe(
      _ samples: [Float], language: String?,
      onProgress: @escaping @MainActor @Sendable (Double) -> Void,
      onInferenceEntered: ASRInferenceEntryObserver?
    ) async throws -> ASRResult {
      enteredTranscribe = true
      if holdsTranscribe {
        await withCheckedContinuation { transcribeContinuation = $0 }
      }
      return result
    }

    func releaseTranscribe() {
      transcribeContinuation?.resume()
      transcribeContinuation = nil
    }

    func unload() async {}
  }

  private final class StaticSources: ImportedSourceAccessing {
    var stateNow: ImportedSourceState
    init(_ state: ImportedSourceState) { self.stateNow = state }
    func revision(for rowID: UUID) -> Int { 0 }
    func state(for rowID: UUID) async -> ImportedSourceState { stateNow }
    func freshState(for rowID: UUID) async -> ImportedSourceState { stateNow }
    func playbackSource(for rowID: UUID) async throws -> ImportedPlaybackSource? { nil }
    func relocate(rowID: UUID, to url: URL, userConfirmed: Bool) async throws
      -> ImportedRelocationOutcome
    { .stale }
  }

  @MainActor
  @Observable
  final class LocalRecorder: MeetingRecording {
    let configuration: MeetingRecorder.Configuration
    @ObservationIgnored var onSegment: MeetingRecorder.SegmentHandler = { _, _ in }
    @ObservationIgnored var liveSamples: MeetingRecorder.LiveSamplesObserver?
    var boundMicrophoneUID: String? { "fake-mic" }
    var microphoneLevel: Float { 0 }
    var callSoundLevel: Float { 0 }
    var anchor: UInt64 = mach_absolute_time()
    var microphoneHealth: MeetingTrackWriter.Health? { nil }

    init(configuration: MeetingRecorder.Configuration) {
      self.configuration = configuration
    }

    func start() async throws -> MeetingRecorder.StartResult {
      try MeetingAudioFixture.writeSegment(
        in: configuration.folder, index: 1, startMs: 0, frames: 160_000)
      return MeetingRecorder.StartResult(
        microphone: .captured, callSound: .off, echoProvenance: nil)
    }

    func stop() async -> MeetingRecorder.StopReport {
      MeetingRecorder.StopReport(microphone: .finalized, callSound: nil)
    }

    func stopForQuit(deadline: DispatchTime) -> MeetingRecorder.StopReport {
      MeetingRecorder.StopReport(microphone: .finalized, callSound: nil)
    }

    func applySilenceStep(_ step: @escaping MeetingSilenceStep) {}
    func setSilenceClock(_ step: MeetingSilenceStep?) {}
    func setMicrophoneMuted(_ muted: Bool) {}
  }

  @MainActor
  private final class LocalJob: MeetingProcessing {
    let resultFactory: @MainActor (MeetingAttemptConfiguration) -> MeetingTranscriptionJob.Result
    let onRun: (@MainActor () async -> Void)?
    var isEngineResident: Bool { false }
    var isUnitInFlight: Bool { false }
    var isOwnModelResident: Bool { false }
    var onWaitingForDictation: (@MainActor (Bool) -> Void)?

    init(
      onRun: (@MainActor () async -> Void)? = nil,
      resultFactory: @escaping @MainActor (MeetingAttemptConfiguration) ->
        MeetingTranscriptionJob.Result
    ) {
      self.onRun = onRun
      self.resultFactory = resultFactory
    }

    func run(
      tracks: [MeetingTrackKind: MeetingTrackAudio], microphoneCopy: MeetingMicrophoneCopy,
      language: String?, checkpoint access: MeetingTranscriptionJob.CheckpointAccess?,
      missingAudio: [MeetingTrackKind: [MeetingTranscriptionJob.MissingAudio]],
      callSpeakers: MeetingCallSpeakerEvidence,
      onStage: @escaping @MainActor (MeetingTranscriptionJob.Stage) -> Void,
      attempt: MeetingAttemptConfiguration
    ) async throws -> MeetingTranscriptionJob.Result {
      if let onRun { await onRun() }
      return resultFactory(attempt)
    }

    func cancel() {}
  }

  private struct TimingWriteError: Error {}

  nonisolated private static func decodedStub() -> AudioFileDecoder.Decoded {
    AudioFileDecoder.Decoded(
      samples: Array(repeating: 0.1, count: 16_000), seconds: 3.0,
      byteCount: 32_000, codec: "PCM", sampleRate: 16_000, channelCount: 1)
  }

  private static func makeAudioClip(in dir: URL) throws -> URL {
    let url = dir.appendingPathComponent("clip-\(UUID().uuidString).wav")
    let format = try #require(
      AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
    let file = try AVAudioFile(forWriting: url, settings: format.settings)
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_000))
    buffer.frameLength = 8_000
    try file.write(from: buffer)
    return url
  }

  private static func makeSidecar(
    _ text: String, attemptID: UUID? = nil, endMs: Int,
    _ spans: [TranscriptTimingSidecar.Span]
  ) -> TranscriptTimingSidecar {
    TranscriptTimingSidecar(
      attemptID: attemptID, textSHA256: MeetingDocumentHash.sha256(text),
      mediaEndMs: endMs, spans: spans)
  }

  private static func makeImportCoordinator(
    transcribe: @escaping @MainActor (
      [Float], String?, @escaping @MainActor @Sendable (Double) -> Void, ASRInferenceEntryObserver?
    ) async throws -> ASRResult,
    speakerLabeler: @escaping @MainActor ([Float], TimeInterval) async -> SpeakerAnalysis = { _, _ in
      .failed(.modelsUnavailable)
    },
    lease: EngineLease = EngineLease(),
    prepareLocalPolish: @escaping @MainActor (FileImportCoordinator.RunConfiguration) async -> Bool = {
      _ in true
    },
    saveToHistory: @escaping @MainActor (Transcript) async throws -> Void = { _ in },
    saveToHistoryWithTiming: @escaping @MainActor (Transcript, TranscriptTimingSidecar?) async throws -> Void = {
      _, _ in
    },
    updateHistoryRow: @escaping @MainActor (Transcript) async throws -> Bool = { _ in true },
    mergeSpeakerFields: @escaping @MainActor (UUID, UUID?, TranscriptSpeakerAnalysis, [Turn]?)
      async throws -> Bool = { _, _, _, _ in true },
    currentHistoryRow: @escaping @MainActor (UUID) -> Transcript? = { _ in nil },
    historyRowExists: @escaping @MainActor (UUID) -> Bool = { _ in true },
    processParts: @escaping FileImportCoordinator.ProcessParts
  ) -> FileImportCoordinator {
    FileImportCoordinator(
      decode: { _ in Self.decodedStub() },
      transcribe: transcribe,
      speakerLabeler: speakerLabeler,
      emitRunTelemetry: { _, _, _, _, _, _, _, _, _ in },
      engineAdmission: .live(lease: lease, as: .fileImport),
      onEngineReleased: {},
      beginRun: { _ in
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
      },
      prepareLocalPolish: prepareLocalPolish,
      saveToHistory: saveToHistory,
      saveToHistoryWithTiming: saveToHistoryWithTiming,
      updateHistoryRow: updateHistoryRow,
      mergeSpeakerFields: mergeSpeakerFields,
      currentHistoryRow: currentHistoryRow,
      historyRowExists: historyRowExists,
      processParts: processParts)
  }

  private static func span(
    _ range: Range<Int>, _ startMs: Int, _ endMs: Int,
    provenance: TranscriptTimingSidecar.Provenance = .word, trackID: UInt8? = 0
  ) -> TranscriptTimingSidecar.Span {
    TranscriptTimingSidecar.Span(
      utf16Start: range.lowerBound, utf16End: range.upperBound,
      startMs: startMs, endMs: endMs, provenance: provenance, trackID: trackID)
  }

  private static func makeWordSidecar(
    text: String, attemptID: UUID? = UUID(), words: [(String, Int, Int)],
    trackID: UInt8 = 0, mediaEndMs: Int? = nil
  ) -> TranscriptTimingSidecar {
    var spans: [TranscriptTimingSidecar.Span] = []
    var cursor = 0
    for (word, sMs, eMs) in words {
      let ns = (text as NSString).range(
        of: word, range: NSRange(location: cursor, length: text.utf16.count - cursor))
      precondition(ns.location != NSNotFound)
      spans.append(
        TranscriptTimingSidecar.Span(
          utf16Start: ns.location, utf16End: ns.location + ns.length,
          startMs: sMs, endMs: eMs, provenance: .word, trackID: trackID))
      cursor = ns.location + ns.length
    }
    return TranscriptTimingSidecar(
      attemptID: attemptID, textSHA256: MeetingDocumentHash.sha256(text),
      mediaEndMs: mediaEndMs ?? words.last?.2 ?? 2_000, spans: spans)
  }

  private static func makeSingleTrackResult(
    text: String, attemptID: UUID = UUID(), startMs: Int = 100, endMs: Int = 1_800,
    echoTurnIDs: [String] = [], audioSeconds: Double = 2.0, words: [(String, Int, Int)]
  ) -> MeetingTranscriptionJob.Result {
    var asrWords: [ASRWordTiming] = []
    var cursor = 0
    for (word, sMs, eMs) in words {
      let ns = (text as NSString).range(
        of: word, range: NSRange(location: cursor, length: text.utf16.count - cursor))
      precondition(ns.location != NSNotFound)
      asrWords.append(
        ASRWordTiming(
          word: word, range: ns.location..<(ns.location + ns.length), startMs: sMs, endMs: eMs))
      cursor = ns.location + ns.length
    }
    let piece = MeetingTrackPiece(text: text, startMs: startMs, endMs: endMs, words: asrWords)
    let raw = MeetingTranscriptComposer.compose(
      tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
      hidesEcho: false)
    let comp =
      echoTurnIDs.isEmpty
      ? raw
      : MeetingComposition(
        text: raw.text, turns: raw.turns, speakerNames: raw.speakerNames,
        echoTurnIDs: echoTurnIDs, speakerCount: raw.speakerCount, timingSidecar: raw.timingSidecar)
    return MeetingTranscriptionJob.Result(
      composition: comp, speakerOutcomes: [.microphone: .single],
      forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
      checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: audioSeconds,
      resolved: MeetingResolvedAttempt(
        attemptID: attemptID, requestedEngine: .parakeet, resolvedEngine: .parakeet,
        effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
  }

  private static func makeMeetingDeps(
    store: MeetingStore,
    transcripts: TranscriptCoordinator? = nil,
    durableRows: OSAllocatedUnfairLock<[UUID: Transcript]>? = nil,
    wirePendingJournal: Bool = false,
    makeJob: @escaping @MainActor (MeetingEngineResolution) -> MeetingProcessing = { _ in
      LocalJob(resultFactory: { _ in Self.buildMeetingResult() })
    },
    resolveEngine: (@MainActor (MeetingAttemptConfiguration) async -> MeetingEngineResolution?)? = nil,
    liveVocabulary: (@MainActor () -> LivePreviewVocabulary)? = nil,
    saveTranscript: (@MainActor (Transcript, SpeakerNamingPass?) async throws -> (
      row: Transcript, naming: SpeakerNamingSummary?
    ))? = nil,
    settleTranscriptTiming: (
      @MainActor (UUID, UUID?, TranscriptTimingSidecar?) async throws -> Void
    )? = nil,
    savePendingTranscriptTiming: (
      @MainActor (UUID, UUID, UUID?, TranscriptTimingSidecar?) async -> Void
    )? = nil,
    releasePendingTranscriptTimingLock: (@MainActor (UUID, UUID?) async -> Void)? = nil,
    discardPendingTranscriptTiming: (@MainActor (UUID, UUID?) async -> Void)? = nil,
    retryPendingTranscriptTiming: (@MainActor (UUID) async -> Void)? = nil,
    correctTranscript: (
      @MainActor (
        Transcript, WordCorrector.Lookups, @escaping @MainActor () -> Bool,
        @escaping @MainActor (Bool) -> Void
      ) async -> Void
    )? = nil,
    durableHistoryRow: (@MainActor (UUID) async throws -> Transcript?)? = nil,
    writeCommitReceipt: (
      @Sendable (MeetingStore, MeetingTranscriptReplacement) throws -> Void
    )? = nil,
    writeCommitTiming: (
      @Sendable (MeetingStore, MeetingTranscriptReplacementTiming) throws -> Void
    )? = nil,
    writeCommitPreviousTiming: (
      @Sendable (MeetingStore, MeetingTranscriptReplacementTiming) throws -> Void
    )? = nil,
    writeRecord: (@Sendable (MeetingStore, MeetingRecord) throws -> Void)? = nil
  ) -> MeetingCoordinator.Dependencies {
    let defaultSave:
      @MainActor (Transcript, SpeakerNamingPass?) async throws -> (
        row: Transcript, naming: SpeakerNamingSummary?
      ) = { row, _ in
        if let transcripts {
          try await transcripts.saveAndShowDurably(row)
        }
        if let durableRows {
          durableRows.withLock { $0[row.id] = row }
        }
        return (row, nil)
      }
    var deps = MeetingCoordinator.Dependencies(
      store: store,
      makeRecorder: { cfg, onSeg, _ in
        let r = LocalRecorder(configuration: cfg)
        r.onSegment = onSeg
        return r
      },
      makeJob: makeJob,
      microphoneSelection: { (nil, [:]) },
      captureCallSound: { false },
      microphoneAuthorized: { true },
      settleDictationHold: { true },
      freeDiskBytes: { 10_000_000_000 }, cachedFreeDiskBytes: { 10_000_000_000 },
      saveTranscript: saveTranscript ?? defaultSave,
      removeTranscriptRow: { _ in },
      emitEnded: { _ in },
      log: { _ in },
      beginActivity: { nil },
      endActivity: { _ in })
    if let resolveEngine { deps.resolveEngine = resolveEngine }
    if let liveVocabulary { deps.liveVocabulary = liveVocabulary }
    if let settleTranscriptTiming {
      deps.settleTranscriptTiming = settleTranscriptTiming
    } else if let transcripts {
      deps.settleTranscriptTiming = { rowID, expectedAttempt, sidecar in
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      }
    }
    if let savePendingTranscriptTiming {
      deps.savePendingTranscriptTiming = savePendingTranscriptTiming
    } else if wirePendingJournal, let transcripts {
      deps.savePendingTranscriptTiming = { meetingID, rowID, expectedAttempt, sidecar in
        await transcripts.journalPendingTiming(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt, meetingID: meetingID,
          holdInFlightLock: true)
      }
    }
    if let releasePendingTranscriptTimingLock {
      deps.releasePendingTranscriptTimingLock = releasePendingTranscriptTimingLock
    } else if wirePendingJournal, let transcripts {
      deps.releasePendingTranscriptTimingLock = { rowID, expectedAttempt in
        await transcripts.releasePendingTimingJournalLock(
          forRowID: rowID, expectedAttemptID: expectedAttempt)
      }
    }
    if let discardPendingTranscriptTiming {
      deps.discardPendingTranscriptTiming = discardPendingTranscriptTiming
    } else if wirePendingJournal, let transcripts {
      deps.discardPendingTranscriptTiming = { rowID, expectedAttempt in
        await transcripts.discardPendingTimingJournal(
          forRowID: rowID, expectedAttemptID: expectedAttempt)
      }
    }
    if let retryPendingTranscriptTiming {
      deps.retryPendingTranscriptTiming = retryPendingTranscriptTiming
    } else if wirePendingJournal, let transcripts {
      deps.retryPendingTranscriptTiming = { rowID in
        await transcripts.retryPendingTimingSettlements(for: rowID)
      }
    }
    if wirePendingJournal, let transcripts {
      deps.hasPendingTranscriptTimingJournal = { rowID, expectedAttempt in
        await transcripts.hasPendingTimingJournal(for: rowID, attemptID: expectedAttempt)
      }
    }
    if let correctTranscript { deps.correctTranscript = correctTranscript }
    if let durableHistoryRow {
      deps.durableHistoryRow = durableHistoryRow
    } else if let durableRows {
      deps.durableHistoryRow = { id in durableRows.withLock { $0[id] } }
    } else if let transcripts {
      deps.durableHistoryRow = { [transcripts] id in
        await MainActor.run { transcripts.currentRow(id: id) }
      }
    }
    if let writeRecord { deps.writeRecord = writeRecord }
    if let writeCommitReceipt { deps.writeCommitReceipt = writeCommitReceipt }
    if let writeCommitTiming { deps.writeCommitTiming = writeCommitTiming }
    if let writeCommitPreviousTiming { deps.writeCommitPreviousTiming = writeCommitPreviousTiming }
    return deps
  }

  private static func buildMeetingResult(
    echoTurnIDs: [String] = []
  ) -> MeetingTranscriptionJob.Result {
    let micPiece = MeetingTrackPiece(
      text: "Hello everyone", startMs: 100, endMs: 1_200,
      words: [
        ASRWordTiming(word: "Hello", range: 0..<5, startMs: 100, endMs: 600),
        ASRWordTiming(word: "everyone", range: 6..<14, startMs: 650, endMs: 1_200),
      ])
    let composition = MeetingTranscriptComposer.compose(
      tracks: [MeetingTrackInput(kind: .microphone, pieces: [micPiece], speakerSegments: [])],
      hidesEcho: false)
    let patchedComposition = MeetingComposition(
      text: composition.text, turns: composition.turns, speakerNames: composition.speakerNames,
      echoTurnIDs: echoTurnIDs, speakerCount: composition.speakerCount,
      timingSidecar: composition.timingSidecar)
    return MeetingTranscriptionJob.Result(
      composition: patchedComposition, speakerOutcomes: [.microphone: .single],
      forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
      checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 1.5,
      resolved: MeetingResolvedAttempt(
        attemptID: UUID(), requestedEngine: .parakeet, resolvedEngine: .parakeet,
        effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
  }

  // MARK: - 1. MeetingGapPresentation & MeetingGapMarker Parity

  @Test("MeetingGapPresentation delegates gap detection and localization to MeetingGapMarker")
  func meetingGapPresentationParity() {
    let sample =
      "Before [Could not transcribe 0:10 to 0:25] middle [Could not transcribe from 1:05:00] after."
    #expect(MeetingGapPresentation.containsGap(sample))
    #expect(MeetingGapMarker.containsGap(sample))
    #expect(!MeetingGapPresentation.containsGap("Before [Could not transcribe soon] after."))

    let customForms = MeetingGapPresentation.Forms(
      bounded: { start, end in "<GAP \(start)-\(end)>" },
      from: { start in "<GAP \(start)+>" })
    let localized = MeetingGapPresentation.localized(sample, forms: customForms)
    #expect(localized == "Before <GAP 0:10-0:25> middle <GAP 1:05:00+> after.")
  }

  // MARK: - 2. Wizard retainedTimingSidecar Lifecycle

  @Test(
    "FileImportCoordinator retains timing sidecar through raw failure and rePolish, clears on reset"
  )
  func wizardTimingSidecarLifecycle() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let clipA = try Self.makeAudioClip(in: sandbox.root)
    let clipB = try Self.makeAudioClip(in: sandbox.root)

    var refuseRawSave = true
    var savedTranscripts: [Transcript] = []
    var savedSidecars: [TranscriptTimingSidecar?] = []
    let rawText = "Hello world."
    let cleanedText = "Hello, world!"

    let coordinator = Self.makeImportCoordinator(
      transcribe: { _, _, _, _ in
        ASRResult(
          text: rawText, language: "en", duration: 3.0, processingTime: 0.1,
          backendType: .parakeet,
          wordTimings: [
            ASRWordTiming(word: "Hello", range: 0..<5, startMs: 100, endMs: 450),
            ASRWordTiming(word: "world.", range: 6..<12, startMs: 500, endMs: 1_000),
          ])
      },
      saveToHistory: { row in savedTranscripts.append(row) },
      saveToHistoryWithTiming: { row, sidecar in
        if refuseRawSave {
          struct RawSaveFailure: Error {}
          throw RawSaveFailure()
        }
        savedTranscripts.append(row)
        savedSidecars.append(sidecar)
      },
      currentHistoryRow: { _ in savedTranscripts.last },
      historyRowExists: { _ in !savedTranscripts.isEmpty },
      processParts: { pieces, _, onOutcome in
        for (idx, piece) in pieces.enumerated() {
          _ = onOutcome(idx, FileImportRunner.PartOutcome(text: piece, polishedText: cleanedText))
        }
      })

    coordinator.choose(url: clipA)
    try #require(
      await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      })

    coordinator.start()
    try #require(await settleUntilObserved { coordinator.state == .finished })

    // Even when raw History save failed, retainedTimingSidecar survives `releaseRetryInputs()`
    // so Wizard Done subtitle export works cleanly.
    #expect(savedTranscripts.isEmpty)
    let firstSidecar = try #require(coordinator.retainedTimingSidecar)
    #expect(firstSidecar.attemptID != nil)
    #expect(coordinator.subtitleCapabilities.canExport)

    let snapshotBeforeRepolish = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(coordinator.isCurrentSubtitleSnapshot(snapshotBeforeRepolish))

    refuseRawSave = false
    coordinator.rePolish()
    try #require(await settleUntilObserved { coordinator.state == .finished })

    #expect(coordinator.isCurrentSubtitleSnapshot(snapshotBeforeRepolish) == false)
    #expect(
      coordinator.subtitleSnapshotPublishState(snapshotBeforeRepolish) == .editedInPlace)
    #expect(savedSidecars.count == 1)
    let savedRow = try #require(savedTranscripts.first)
    let retriedSidecar = try #require(savedSidecars.first ?? nil)
    #expect(retriedSidecar.attemptID == savedRow.importAttemptID)
    #expect(retriedSidecar.spans == firstSidecar.spans)

    // Choosing a new file clears retainedTimingSidecar.
    coordinator.choose(url: clipB)
    #expect(coordinator.retainedTimingSidecar == nil)
    #expect(coordinator.subtitleCapabilities == .unavailable)

    // And startOver clears retained state as well.
    coordinator.startOver()
    #expect(coordinator.retainedTimingSidecar == nil)
  }

  // MARK: - 3. History Retranscription Timing Sidecar Lifecycle

  @Test(
    "TranscriptRetranscription replaces timing sidecar, clears stale on untimed ASR, and protects row/sidecar on cancel"
  )
  func historyRetranscriptionTimingSidecar() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let clipURL = try Self.makeAudioClip(in: sandbox.root)

    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let history = TranscriptCoordinator(store: store)

    let attempt1 = UUID()
    let oldText = "old timed words"
    let row = Transcript(
      text: oldText, polishedText: "Old timed words.", duration: 2, backendType: .parakeet,
      createdAt: Date(timeIntervalSince1970: 1_000), importedFileName: clipURL.lastPathComponent,
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:aa", importAttemptID: attempt1)
    let oldSidecar = Self.makeSidecar(oldText, attemptID: attempt1, endMs: 2_000, [
        Self.span(0..<3, 100, 400)
      ])
    try await history.saveAndShow(row, timingSidecar: oldSidecar)
    let initialLoaded = TranscriptTimingStore.loadValidated(
      for: try #require(history.currentRow(id: row.id)), in: sandbox.transcriptsURL)
    #expect(initialLoaded.sidecar == oldSidecar)

    let identity = ImportedSourceIdentity(byteCount: 10, durationMs: 1000, digest: "aa")
    let resolved = ResolvedImportedSource(
      rowID: row.id, reference: ImportedSourceReference(row), url: clipURL, identity: identity)
    let sources = StaticSources(.available(resolved))
    let choice = ImportedASRSelection.whisper(
      modelFile: URL(fileURLWithPath: "/tmp/whisper.gguf"),
      identity: ASRModelIdentity(name: "whisper", revision: nil, variant: nil))

    func makeOwner(engines: TimedFakeEngines) -> (
      owner: TranscriptRetranscription, lease: EngineLease
    ) {
      let lease = EngineLease()
      let cleanup = ImportedFileTranscriber.Cleanup(
        freeze: { selection, _ in
          .init(
            settings: RecordingSettingsSnapshot(
              backendType: selection.backendType, backendSupportsLanguageDetection: true,
              languageMode: .auto, wordCorrectionEnabled: false, fillerRemovalEnabled: false,
              emojiFormatterEnabled: false, spokenPunctuationEnabled: false,
              spokenPunctuationStartWords: nil, spokenPunctuationEnglishPeriodWord: nil,
              llmProvider: LLMProvider.egOne.rawValue, llmModel: "eg-1",
              egOneSize: nil, s1Control: nil, englishSpelling: nil, casualModeEnabled: false),
            configuration: FileImportCoordinator.RunConfiguration(
              polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
              ollamaModel: nil, polishModel: "eg-1", backendType: selection.backendType))
        },
        prepareLocalPolish: { _ in true },
        processParts: { pieces, _, onOutcome in
          for (idx, piece) in pieces.enumerated() {
            _ = onOutcome(idx, FileImportRunner.PartOutcome(text: piece, polishedText: piece))
          }
        },
        release: {})
      let transcriber = ImportedFileTranscriber(
        admission: .live(lease: lease, as: .fileImport),
        engines: engines, cleanup: cleanup,
        decode: { _ in Self.decodedStub() },
        readIdentity: { _ in identity },
        speakerLabeler: nil)
      let owner = TranscriptRetranscription(
        history: history, sources: sources, transcriber: transcriber, models: { [] })
      return (owner, lease)
    }

    // (a) Cancelled before storage write leaves prior row + prior sidecar untouched.
    let cancelEngines = TimedFakeEngines(
      result: ASRResult(
        text: "should not land", language: "en", duration: 2, processingTime: 0.1,
        backendType: .whisper),
      holdsTranscribe: true)
    let (cancelOwner, cancelLease) = makeOwner(engines: cancelEngines)
    _ = cancelLease
    let cancelTask = Task { await cancelOwner.startConfirmed(rowID: row.id, selection: choice) }
    try #require(await settleUntilObserved { cancelEngines.enteredTranscribe })
    cancelOwner.cancel(rowID: row.id)
    cancelEngines.releaseTranscribe()
    #expect(await cancelTask.value == .cancelled)
    let afterCancel = try #require(history.currentRow(id: row.id))
    #expect(afterCancel.text == oldText)
    #expect(
      TranscriptTimingStore.loadValidated(for: afterCancel, in: sandbox.transcriptsURL).sidecar
        == oldSidecar)

    // (b) Timed retranscription replaces timing sidecar with validated new-attempt timing.
    let timedText = "new clear words"
    let replaceEngines = TimedFakeEngines(
      result: ASRResult(
        text: timedText, language: "en", duration: 2, processingTime: 0.1, backendType: .whisper,
        wordTimings: [
          ASRWordTiming(word: "new", range: 0..<3, startMs: 100, endMs: 400),
          ASRWordTiming(word: "clear", range: 4..<9, startMs: 450, endMs: 850),
          ASRWordTiming(word: "words", range: 10..<15, startMs: 900, endMs: 1_400),
        ]))
    let (replaceOwner, replaceLease) = makeOwner(engines: replaceEngines)
    _ = replaceLease
    #expect(await replaceOwner.startConfirmed(rowID: row.id, selection: choice) == .replaced)
    let afterReplace = try #require(history.currentRow(id: row.id))
    #expect(afterReplace.text == timedText)
    let newLoaded = TranscriptTimingStore.loadValidated(
      for: afterReplace, in: sandbox.transcriptsURL)
    #expect(newLoaded.sidecar?.attemptID == afterReplace.importAttemptID)
    #expect(newLoaded.sidecar?.spans.count == 3)

    // (c) Untimed retranscription deletes the stale .timings/<rowID>.json.
    let untimedText = "untimed replacement"
    let untimedEngines = TimedFakeEngines(
      result: ASRResult(
        text: untimedText, language: "en", duration: 2, processingTime: 0.1,
        backendType: .whisper, wordTimings: nil, segmentTimings: nil))
    let (untimedOwner, untimedLease) = makeOwner(engines: untimedEngines)
    _ = untimedLease
    #expect(await untimedOwner.startConfirmed(rowID: row.id, selection: choice) == .replaced)
    let afterUntimed = try #require(history.currentRow(id: row.id))
    #expect(afterUntimed.text == untimedText)
    #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcriptsURL) == .absent)
  }

  // MARK: - 4. MeetingCoordinator Lifecycle, Launch Replay & Strict Echo Hiding

  @Test(
    "MeetingCoordinator settles sidecar, unblocks Custom Words on timing-only retry, preserves sidecar on deleteAudio, and hides echo for subtitles"
  )
  func meetingTimingLifecycleAndEchoStrictness() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    var failTimingSettle = true
    var customWordRuns = 0
    @MainActor final class RetranscribeGate {
      var hold = false
      var entered = false
      var continuation: CheckedContinuation<Void, Never>?
      var entryWaiter: CheckedContinuation<Void, Never>?
      func enterIfHeld() async {
        guard hold else { return }
        entered = true
        entryWaiter?.resume()
        entryWaiter = nil
        await withCheckedContinuation { continuation = $0 }
      }
      func waitUntilEntered(timeout: Duration = .seconds(5)) async -> Bool {
        if entered { return true }
        let timeoutTask = Task { @MainActor [weak self] in
          try? await Task.sleep(for: timeout)
          self?.entryWaiter?.resume()
          self?.entryWaiter = nil
        }
        await withCheckedContinuation { entryWaiter = $0 }
        timeoutTask.cancel()
        return entered
      }
      func release() {
        hold = false
        entryWaiter?.resume()
        entryWaiter = nil
        continuation?.resume()
        continuation = nil
      }
    }
    let gate = RetranscribeGate()

    func makeMeetingCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: store,
        transcripts: transcripts,
        durableRows: durableRows,
        makeJob: { _ in
          LocalJob(
            onRun: { await gate.enterIfHeld() },
            resultFactory: { _ in Self.buildMeetingResult(echoTurnIDs: ["mic-0"]) })
        },
        liveVocabulary: {
          LivePreviewVocabulary(
            lookups: WordCorrector.buildLookups(
              words: [CustomWord(canonical: "Hi", aliases: ["Hello"])]),
            contextualPhrases: [], dictionaryEnabled: true)
        },
        settleTranscriptTiming: { rowID, attemptID, sidecar in
          if failTimingSettle { throw TimingWriteError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: attemptID)
        },
        correctTranscript: { _, _, canCorrect, _ in
          if canCorrect() { customWordRuns += 1 }
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeMeetingCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    #expect(first.isActive(meetingID) == false)
    #expect(first.record(id: meetingID)?.state == .ready)

    // Published row landed, Custom Words ran, and `canTranscribeAgain` stays usable even though
    // timing sidecar settlement failed, while `transcript-replacement.json` stayed on disk!
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    #expect(transcripts.currentRow(id: rowID) != nil)
    #expect(customWordRuns == 1)
    #expect(first.canTranscribeAgain(meetingID))
    #expect(
      FileManager.default.fileExists(atPath: store.transcriptReplacementURL(for: meetingID).path))
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)

    // Relaunch with healthy timing settle: await launch recovery completion directly before asserting
    // `.timings/<rowID>.json` and starting Transcribe again.
    failTimingSettle = false
    first.prepareForTermination()
    let relaunched = makeMeetingCoordinator()
    relaunched.launch()
    await relaunched.waitForLaunchRecoveryForTesting()
    #expect(!FileManager.default.fileExists(atPath: store.transcriptReplacementURL(for: meetingID).path))
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    let loadedSidecar = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(loadedSidecar != nil)

    // While a real Transcribe again pass is in flight (meeting is active), subtitle export
    // pre-publish checks refuse stale writes and return a retry message.
    let activeAttempt = try #require(liveRow.meetingTranscriptAttemptID)
    let activeCheckRow = Transcript(
      id: rowID,
      text: "Hello host\nProbable echo line",
      backendType: .parakeet,
      turns: [
        Turn(
          id: "t-visible", speakerId: "call:guest", startMs: 0, endMs: 500,
          originalTextRange: 0..<10),
        Turn(
          id: "t-echo", speakerId: "mic:you", startMs: 500, endMs: 900,
          originalTextRange: 11..<29),
      ],
      meetingID: meetingID,
      meetingTranscriptAttemptID: activeAttempt)
    let activeVerified = try #require(await transcripts.verifiedRowWithTiming(id: rowID))
    gate.hold = true
    defer { gate.release() }
    let retranscribeTask = Task {
      await relaunched.transcribeAgain(meetingID: meetingID, engine: .parakeet)
    }
    let reachedGate = await gate.waitUntilEntered()
    #expect(reachedGate && relaunched.isActive(meetingID))
    if !reachedGate {
      gate.release()
      _ = await retranscribeTask.value
      return
    }
    #expect(
      MeetingExport.visibleSubtitleTurnIDs(
        for: activeCheckRow, meetingID: meetingID, meetings: relaunched, transcripts: transcripts)
        == nil)
    let activePrecheck = HistoryDelivery.meetingSubtitlePublishPrecheck(
      meetingID: meetingID, row: activeVerified.row, visibleTurnIDs: Set(["t-visible"]),
      versions: activeVerified.versions, timingProof: activeVerified.timingProof,
      meetings: relaunched, transcripts: transcripts)
    guard case .retryMessage(let activeMsg) = activePrecheck else {
      Issue.record("Expected retryMessage when meeting becomes active mid-export")
      gate.release()
      _ = await retranscribeTask.value
      return
    }
    #expect(activeMsg.isEmpty == false)
    gate.release()
    _ = await retranscribeTask.value
    await relaunched.waitForQueueIdleForTesting()
    #expect(relaunched.isActive(meetingID) == false)
    #expect(relaunched.record(id: meetingID)?.state == .ready)
    let refreshedRowID = try #require(relaunched.record(id: meetingID)?.transcriptID)
    let refreshedRow = try #require(transcripts.currentRow(id: refreshedRowID))

    // Delete audio removes audio segments while preserving `.timings/<rowID>.json`.
    #expect(await relaunched.deleteAudio(meetingID: meetingID))
    #expect(
      TranscriptTimingStore.loadValidated(for: refreshedRow, in: sandbox.transcriptsURL).sidecar
        != nil)

    // Mirror real `MeetingWiring` visibility lookup: facts exist ONLY for live meetings held by
    // `MeetingCoordinator`; an orphan meeting lacks a record, so export refuses cleanly.
    let attempt = try #require(refreshedRow.meetingTranscriptAttemptID)
    let twoTurnRow = Transcript(
      id: UUID(),
      text: "Hello host\nProbable echo line",
      backendType: .parakeet,
      turns: [
        Turn(
          id: "t-visible", speakerId: "call:guest", startMs: 0, endMs: 500,
          originalTextRange: 0..<10),
        Turn(
          id: "t-echo", speakerId: "mic:you", startMs: 500, endMs: 900,
          originalTextRange: 11..<29),
      ],
      meetingID: meetingID,
      meetingTranscriptAttemptID: attempt)
    transcripts.meetingPresenter.meetingInfo = { [weak relaunched] id in
      guard relaunched?.record(id: id) != nil else { return nil }
      return MeetingHistoryInfo(
        generation: attempt,
        echoTurnIDs: ["t-echo"],
        title: "Meeting",
        speakerOutcomes: [.microphone: .single],
        previous: nil)
    }
    let orphanID = UUID()
    let orphanRow = Transcript(
      id: UUID(),
      text: "Hello host\nProbable echo line",
      backendType: .parakeet,
      turns: twoTurnRow.turns,
      meetingID: orphanID,
      meetingTranscriptAttemptID: attempt)
    transcripts.meetingPresenter.setShowEcho(true, rowID: orphanRow.id)
    #expect(
      MeetingExport.visibleSubtitleTurnIDs(
        for: orphanRow, meetingID: orphanID, meetings: relaunched, transcripts: transcripts) == nil)
    #expect(
      MeetingExport.subtitleCapabilities(orphanRow, transcripts: transcripts, sidecar: nil)
        == .unavailable)

    // Live meeting row matching `record.transcriptID` also excludes probable echo regardless of UI toggle:
    let liveTurnRow = Transcript(
      id: refreshedRowID,
      text: "Hello host\nProbable echo line",
      backendType: .parakeet,
      turns: twoTurnRow.turns,
      meetingID: meetingID,
      meetingTranscriptAttemptID: attempt)
    transcripts.meetingPresenter.setShowEcho(true, rowID: liveTurnRow.id)
    let liveVisibleIDs = MeetingExport.visibleSubtitleTurnIDs(
      for: liveTurnRow, meetingID: meetingID, meetings: relaunched, transcripts: transcripts)
    #expect(liveVisibleIDs == Set(["t-visible"]))
  }

  // MARK: - 5. Pre-Publish Proof, Stamp & UTType Verification

  @Test(
    "Pre-publish verification catches modified sidecars, changed destination stamps, and cancelled snapshots"
  )
  func prePublishProofAndStampRefusal() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }

    #expect(
      HistoryDelivery.subtitleUTType(for: .srt)?.preferredFilenameExtension?.lowercased() == "srt")
    #expect(
      HistoryDelivery.subtitleUTType(for: .vtt)?.preferredFilenameExtension?.lowercased() == "vtt")

    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)
    let attempt = UUID()
    let text = "Hello world."
    let row = Transcript(
      text: text, importedFileName: "clip.wav", processedText: text, importAttemptID: attempt)
    let sidecar = Self.makeSidecar(text, attemptID: attempt, endMs: 2_000, [
        Self.span(0..<5, 100, 500),
        Self.span(6..<12, 550, 1_100),
      ])
    try await transcripts.saveAndShow(row, timingSidecar: sidecar)

    let verified = try #require(await transcripts.verifiedRowWithTiming(id: row.id))
    #expect(
      transcripts.verifyRowAndTimingProof(
        id: row.id, versions: verified.versions, timingProof: verified.timingProof))

    // Mutate `.timings/<id>.json` externally -> proof mismatches.
    let updatedSidecar = TranscriptTimingSidecar(
      attemptID: attempt, textSHA256: sidecar.textSHA256, mediaEndMs: 2_500, spans: sidecar.spans)
    _ = try store.timingOperations().settle(
      updatedSidecar, forRowID: row.id, expectedAttemptID: attempt)
    #expect(
      transcripts.verifyRowAndTimingProof(
        id: row.id, versions: verified.versions, timingProof: verified.timingProof) == false)

    // Pre-publish destination stamp mismatch refuses without overwriting the file.
    let dest = sandbox.root.appendingPathComponent("output.srt")
    try Data("ORIGINAL".utf8).write(to: dest)
    let originalStamp = try #require(HistoryDelivery.SubtitleDestinationStamp.read(dest))
    try Data("CHANGED_BY_USER".utf8).write(to: dest)

    let outcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: dest,
      approvedStamp: originalStamp,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false,
          mediaEndMs: 2_000)
      },
      checkPublish: { .allow })
    switch outcome {
    case .failedMessage(let message):
      #expect(message.isEmpty == false)
    default:
      Issue.record("Expected failedMessage on destination FileStamp mismatch")
    }
    #expect(try String(contentsOf: dest, encoding: .utf8) == "CHANGED_BY_USER")

    // `checkPublish() == .silentCancel` returns `.cancelled` without writing to a new destination.
    let newDest = sandbox.root.appendingPathComponent("cancelled.vtt")
    let cancelOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: newDest,
      approvedStamp: nil,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .original, format: .vtt, includeSpeakerNames: false,
          mediaEndMs: 2_000)
      },
      checkPublish: { .silentCancel })
    switch cancelOutcome {
    case .cancelled:
      break
    default:
      Issue.record("Expected .cancelled when checkPublish returns .silentCancel")
    }
    #expect(FileManager.default.fileExists(atPath: newDest.path) == false)

    // Editing the saved History row (e.g., speaker rename / kept polish) returns `.retryMessage`
    // and surfaces an actionable retry alert instead of failing silently, while deleting stays silent.
    let editedDest = sandbox.root.appendingPathComponent("edited.srt")
    let verifiedBeforeEdit = try #require(await transcripts.verifiedRowWithTiming(id: row.id))
    let editedRow = Transcript(
      id: row.id, text: row.text, importedFileName: row.importedFileName,
      processedText: "Edited cleaned text", importAttemptID: attempt)
    try await transcripts.saveAndShow(editedRow, timingSidecar: sidecar)
    let editOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: editedDest,
      approvedStamp: nil,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false,
          mediaEndMs: 2_000)
      },
      checkPublish: {
        HistoryDelivery.historySubtitlePublishPrecheck(
          rowID: row.id, versions: verifiedBeforeEdit.versions,
          timingProof: verifiedBeforeEdit.timingProof, transcripts: transcripts)
      })
    var surfacedEditRetry: String?
    HistoryDelivery.surfaceHistorySubtitleOutcome(editOutcome) { surfacedEditRetry = $0 }
    #expect(surfacedEditRetry?.isEmpty == false)
    #expect(FileManager.default.fileExists(atPath: editedDest.path) == false)

    // Closing or navigating away from the History transcript window (`SubtitlePresentationScope`)
    // cancels pending export cleanly via `.silentCancel` even when the row on disk is unchanged.
    let latestVerified = try #require(await transcripts.verifiedRowWithTiming(id: row.id))
    let scope = HistoryDelivery.SubtitlePresentationScope()
    #expect(
      HistoryDelivery.historySubtitlePublishPrecheck(
        rowID: row.id, versions: latestVerified.versions, timingProof: latestVerified.timingProof,
        transcripts: transcripts, isPresentationCurrent: { scope.isActive }) == .allow)
    _ = scope.invalidateAndReset()
    #expect(
      HistoryDelivery.historySubtitlePublishPrecheck(
        rowID: row.id, versions: latestVerified.versions, timingProof: latestVerified.timingProof,
        transcripts: transcripts, isPresentationCurrent: { scope.isActive }) == .silentCancel)

    // `saveHistoryTranscriptSubtitles` pins the pre-dialog snapshot before opening the Save panel
    // and refuses cleanly if the live History row changes while the panel is open.
    let pinnedDest = sandbox.root.appendingPathComponent("pinned-panel.srt")
    var mutatedError: String?
    let liveAttempt = try #require(transcripts.currentRow(id: row.id)?.importAttemptID)
    let updatedRowInPanel = Transcript(
      id: row.id, text: row.text, importedFileName: row.importedFileName,
      processedText: "Mutated while save dialog was open", importAttemptID: liveAttempt)
    let flowTask = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: row.id, defaultName: "pinned-panel", mode: .original, format: .srt,
      capabilities: .unavailable, transcripts: transcripts,
      chooseSaveURL: { _ in
        try? store.save(updatedRowInPanel)
        return HistoryDelivery.SubtitlePanelChoice(url: pinnedDest, includeSpeakerNames: false)
      },
      onError: { mutatedError = $0 })
    await flowTask?.value
    #expect(mutatedError?.isEmpty == false)
    #expect(FileManager.default.fileExists(atPath: pinnedDest.path) == false)

    // When Cleaned export is disabled while Original is exportable, `subtitleMenuItem` keeps the
    // submenu openable to surface the "Try exporting Original" guidance while keeping SRT/VTT disabled.
    let hintMenu = HistoryDelivery.subtitleMenuItem(
      isEnabled: false, originalFallbackAvailable: true, select: { _ in })
    #expect(hintMenu.isEnabled == true)
    if case .submenu(let children) = hintMenu.kind {
      #expect(children.contains { $0.id == "export-subtitles-srt" && $0.isEnabled == false })
      #expect(children.contains { $0.id == "export-subtitles-vtt" && $0.isEnabled == false })
      #expect(
        children.contains {
          $0.id == "export-subtitles-original-hint" && $0.isEnabled == false
            && $0.title == SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage
        })
    } else {
      Issue.record("Expected submenu on HistoryDelivery.subtitleMenuItem")
    }

    _ = try await transcripts.removeRow(id: row.id)
    #expect(
      HistoryDelivery.historySubtitlePublishPrecheck(
        rowID: row.id, versions: verifiedBeforeEdit.versions,
        timingProof: verifiedBeforeEdit.timingProof, transcripts: transcripts) == .silentCancel)

    // Corrupt/unreadable transcript on disk surfaces `.changedOrUnreadable` (actionable retry alert)
    // instead of returning nil silently like a genuine deletion.
    let corruptRow = Transcript(
      text: "Unreadable test.", importedFileName: "bad.wav", processedText: "Unreadable test.",
      importAttemptID: attempt)
    try await transcripts.saveAndShow(corruptRow, timingSidecar: nil)
    let badFile = sandbox.transcriptsURL.appendingPathComponent("\(corruptRow.id.uuidString).json")
    try Data("{not-valid-json".utf8).write(to: badFile)
    let loadOutcome = await transcripts.loadVerifiedRowWithTiming(id: corruptRow.id)
    switch loadOutcome {
    case .changedOrUnreadable:
      break
    default:
      Issue.record("Expected .changedOrUnreadable for corrupt transcript JSON on disk")
    }

    // `.failedError` from destination write failure is surfaced to History error handlers.
    let missingDirDest = sandbox.root
      .appendingPathComponent("nonexistent-\(UUID().uuidString)", isDirectory: true)
      .appendingPathComponent("fail.srt")
    let writeFailOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: missingDirDest,
      approvedStamp: nil,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false,
          mediaEndMs: 2_000)
      },
      checkPublish: { .allow })
    var surfacedError: String?
    HistoryDelivery.surfaceHistorySubtitleOutcome(writeFailOutcome) { surfacedError = $0 }
    #expect(surfacedError?.isEmpty == false)
  }

  // MARK: - 6. Concurrent .busy Request Preserves Active Transcriber Timing

  @Test("Rejected .busy transcribe request never clears an in-flight job's captured timing")
  func concurrentBusyRequestPreservesActiveTiming() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let clip = try Self.makeAudioClip(in: sandbox.root)

    let raw = "Active job words."
    let engines = TimedFakeEngines(
      result: ASRResult(
        text: raw, language: "en", duration: 2.0, processingTime: 0.1, backendType: .parakeet,
        wordTimings: [
          ASRWordTiming(word: "Active", range: 0..<6, startMs: 100, endMs: 400),
          ASRWordTiming(word: "job", range: 7..<10, startMs: 450, endMs: 700),
          ASRWordTiming(word: "words.", range: 11..<17, startMs: 750, endMs: 1_200),
        ]))

    var enteredPolish = false
    var polishGate: CheckedContinuation<Void, Never>?
    let lease = EngineLease()
    let transcriber = ImportedFileTranscriber(
      admission: .live(lease: lease, as: .fileImport),
      engines: engines,
      cleanup: .init(
        freeze: { selection, _ in
          .init(
            settings: RecordingSettingsSnapshot(
              backendType: selection.backendType, backendSupportsLanguageDetection: true,
              languageMode: .auto, wordCorrectionEnabled: false, fillerRemovalEnabled: false,
              emojiFormatterEnabled: false, spokenPunctuationEnabled: false,
              spokenPunctuationStartWords: nil, spokenPunctuationEnglishPeriodWord: nil,
              llmProvider: LLMProvider.egOne.rawValue, llmModel: "eg-1",
              egOneSize: nil, s1Control: nil, englishSpelling: nil, casualModeEnabled: false),
            configuration: FileImportCoordinator.RunConfiguration(
              polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
              ollamaModel: nil, polishModel: "eg-1", backendType: selection.backendType))
        },
        prepareLocalPolish: { _ in
          enteredPolish = true
          await withCheckedContinuation { polishGate = $0 }
          return true
        },
        processParts: { pieces, _, onOutcome in
          for (idx, piece) in pieces.enumerated() {
            _ = onOutcome(idx, FileImportRunner.PartOutcome(text: piece, polishedText: piece))
          }
        },
        release: {}),
      decode: { _ in Self.decodedStub() },
      readIdentity: { _ in ImportedSourceIdentity(byteCount: 10, durationMs: 1000, digest: "aa") },
      speakerLabeler: nil)

    let id = ImportedSourceIdentity(byteCount: 10, durationMs: 1000, digest: "aa")
    let selection = ImportedASRSelection.whisper(
      modelFile: URL(fileURLWithPath: "/tmp/whisper.gguf"),
      identity: ASRModelIdentity(name: "whisper", revision: nil, variant: nil))

    let firstTask = Task { await transcriber.transcribe(
      url: clip, identity: id, selection: selection, language: .auto) }
    try #require(await settleUntilObserved { enteredPolish })

    // Second concurrent call fails with .busy after ASR finished on job 1.
    let busyResult = await transcriber.transcribe(
      url: clip, identity: id, selection: selection, language: .auto)
    if case .failure(.busy) = busyResult {
    } else {
      Issue.record("Expected .failure(.busy) for overlapping transcribe call")
    }

    polishGate?.resume()
    let firstOutcome = await firstTask.value
    let firstTranscript = try firstOutcome.get()
    let sidecar = try #require(transcriber.takeLastTimingSidecar(for: firstTranscript))
    #expect(sidecar.spans.count == 3)
  }

  // MARK: - 7. Wizard Specific Message & Stale Async Failure Suppression

  @Test("Wizard surfaces subtitle-specific messages directly and suppresses stale snapshot failures")
  func wizardMessageAndStaleFailureSuppression() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let clip = try Self.makeAudioClip(in: sandbox.root)

    var stopDuringPolish = false
    let sharedLease = EngineLease()
    weak var weakCoordinator: FileImportCoordinator?
    let coordinator = Self.makeImportCoordinator(
      transcribe: { _, _, _, _ in
        ASRResult(
          text: "Original speech.", language: "en", duration: 2.0, processingTime: 0.1,
          backendType: .parakeet,
          wordTimings: [
            ASRWordTiming(word: "Original", range: 0..<8, startMs: 100, endMs: 500),
            ASRWordTiming(word: "speech.", range: 9..<16, startMs: 550, endMs: 1_000),
          ])
      },
      lease: sharedLease,
      processParts: { pieces, _, onOutcome in
        if stopDuringPolish {
          weakCoordinator?.stop()
          return
        }
        for (idx, piece) in pieces.enumerated() {
          _ = onOutcome(
            idx, FileImportRunner.PartOutcome(text: piece, polishedText: "Rewritten summary."))
        }
      })
    weakCoordinator = coordinator

    coordinator.choose(url: clip)
    try #require(
      await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      })
    coordinator.start()
    try #require(await settleUntilObserved { coordinator.state == .finished })

    let snapshot = try #require(coordinator.makeSubtitleExportSnapshot())
    coordinator.noteSubtitleSaveFailed(
      message: SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage)
    #expect(
      coordinator.saveMessage
        == SubtitleUnavailableReason.cleanedTimingUnavailable.userFacingMessage)

    // When snapshot becomes stale mid-export (e.g., user ran startOver), `stageAndPublishSubtitle`
    // suppresses async `.failed` / `.failedError` outcomes via `.cancelled` instead of reporting stale errors.
    let staleDest = sandbox.root
      .appendingPathComponent("missing-\(UUID().uuidString)", isDirectory: true)
      .appendingPathComponent("out.srt")
    coordinator.startOver()
    #expect(coordinator.subtitleSnapshotPublishState(snapshot) == .dismissedOrReplaced)
    let suppressed = await HistoryDelivery.stageAndPublishSubtitle(
      destination: staleDest,
      approvedStamp: nil,
      build: {
        SubtitleExporter.exportDocument(
          rawText: snapshot.rawText, cleanedText: snapshot.cleanedText, turns: snapshot.turns,
          speakerNames: snapshot.speakerNames, language: snapshot.language, sidecar: snapshot.sidecar,
          mode: .cleaned, format: .srt, includeSpeakerNames: false, mediaEndMs: snapshot.mediaEndMs)
      },
      checkPublish: {
        switch coordinator.subtitleSnapshotPublishState(snapshot) {
        case .current: return .allow
        case .dismissedOrReplaced: return .silentCancel
        case .editedInPlace: return .retryMessage("retry")
        }
      })
    switch suppressed {
    case .cancelled:
      break
    default:
      Issue.record("Expected stale snapshot build/stage failure to be suppressed as .cancelled")
    }

    // Closing Settings (`noteWizardDismissed()`) also invalidates an active snapshot even when
    // the coordinator keeps its document in memory.
    let sandbox2 = try Sandbox()
    defer { sandbox2.cleanup() }
    let clip2 = try Self.makeAudioClip(in: sandbox2.root)
    coordinator.choose(url: clip2)
    try #require(
      await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      })
    coordinator.start()
    try #require(await settleUntilObserved { coordinator.state == .finished })
    let liveSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(coordinator.isCurrentSubtitleSnapshot(liveSnap))
    coordinator.noteWizardDismissed()
    #expect(coordinator.isCurrentSubtitleSnapshot(liveSnap) == false)

    // Stopping cleanup after transcription ends leaves `state == .stopped` with an unchanged
    // original transcript; subtitle export precheck must still allow exporting it.
    coordinator.startOver()
    stopDuringPolish = true
    coordinator.choose(url: clip2)
    try #require(
      await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      })
    coordinator.start()
    try #require(await settleUntilObserved { coordinator.state == .stopped })
    #expect(coordinator.subtitleCapabilities.canExport)
    let capInputs = try #require(coordinator.makeSubtitleCapabilityInputs())
    let offMainCaps = SubtitleExporter.documentCapabilities(
      rawText: capInputs.rawText, cleanedText: capInputs.cleanedText, turns: capInputs.turns,
      speakerNames: capInputs.speakerNames, sidecar: capInputs.sidecar, mode: capInputs.mode)
    #expect(offMainCaps == coordinator.subtitleCapabilities)
    let stopSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(stopSnap.state == .stopped)
    #expect(coordinator.subtitleSnapshotPublishState(stopSnap) == .current)
    #expect(coordinator.isCurrentSubtitleSnapshot(stopSnap))

    // Refused cleanup retry (`rePolish()` while dictation holds the engine) leaves `state` at
    // `.rejected(.engineBusy(.dictation))` with the unchanged document on Done; subtitle export
    // must allow snapshots captured in that state while still rejecting pre-retry snapshots.
    guard case .granted(let dictationToken) = sharedLease.admit(.dictation) else {
      Issue.record("Expected sharedLease to grant .dictation token")
      return
    }
    defer { sharedLease.release(dictationToken) }
    coordinator.rePolish()
    #expect(coordinator.state == .rejected(.engineBusy(.dictation)))
    #expect(coordinator.subtitleSnapshotPublishState(stopSnap) == .editedInPlace)
    let rejectedSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(rejectedSnap.state == .rejected(.engineBusy(.dictation)))
    #expect(coordinator.subtitleSnapshotPublishState(rejectedSnap) == .current)
    #expect(coordinator.isCurrentSubtitleSnapshot(rejectedSnap))

    // TranscriptCoordinator bumps `timingRevision(for:)` when sidecars settle so History refreshes.
    let tStore = TranscriptStore(directory: sandbox2.transcriptsURL)
    let tCoord = TranscriptCoordinator(store: tStore)
    let attempt = UUID()
    let text = "Hello world."
    let tRow = Transcript(
      text: text, importedFileName: "clip.wav", processedText: text, importAttemptID: attempt)
    let sidecar = Self.makeSidecar(text, attemptID: attempt, endMs: 2_000, [
        Self.span(0..<5, 100, 500)
      ])
    try await tCoord.saveAndShow(tRow, timingSidecar: nil)
    let revBefore = tCoord.timingRevision(for: tRow.id)
    try await tCoord.settleTimingDurably(sidecar, forRowID: tRow.id, expectedAttemptID: attempt)
    #expect(tCoord.timingRevision(for: tRow.id) > revBefore)
  }

  @Test(
    "Interrupted Transcribe again recovers when only subtitle timing failed while unpublished receipt stays guarded"
  )
  func interruptedRetryRecoversOnTimingOnlyFailure() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    let failTimingSettle = true
    var failHistorySave = false
    var retryGateHold = false
    var retryEntered = false
    var retryRelease: CheckedContinuation<Void, Never>?

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: store,
        transcripts: transcripts,
        durableRows: durableRows,
        makeJob: { _ in
          LocalJob(
            onRun: {
              if retryGateHold {
                retryEntered = true
                await withCheckedContinuation { retryRelease = $0 }
              }
            },
            resultFactory: { _ in Self.buildMeetingResult() })
        },
        saveTranscript: { row, _ in
          if failHistorySave { throw TimingWriteError() }
          try await transcripts.saveAndShowDurably(row)
          durableRows.withLock { $0[row.id] = row }
          return (row, nil)
        },
        settleTranscriptTiming: { rowID, attemptID, sidecar in
          if failTimingSettle { throw TimingWriteError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: attemptID)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    #expect(first.isActive(meetingID) == false)
    #expect(first.record(id: meetingID)?.state == .ready)
    #expect(first.canTranscribeAgain(meetingID))
    #expect(
      FileManager.default.fileExists(atPath: store.transcriptReplacementURL(for: meetingID).path))

    // Start Transcribe again, pause inside the job once durable state is `.processing`, then simulate
    // app termination before the job completes.
    retryGateHold = true
    let queuedTask = Task {
      await first.transcribeAgain(meetingID: meetingID, engine: .parakeet)
    }
    defer {
      retryGateHold = false
      retryRelease?.resume()
      retryRelease = nil
    }
    try #require(await settleUntilObserved { retryEntered })
    try #require(await settleUntilObserved {
      (try? store.load(id: meetingID).state) == .processing
    })
    first.prepareForTermination()
    retryRelease?.resume()
    retryRelease = nil
    _ = await queuedTask.value
    retryGateHold = false

    // 1. If the History row for the previous committed receipt is NOT yet durable (unpublished
    //    transcript receipt), launch recovery must keep the interrupted `.processing` pass guarded.
    let savedDurable = durableRows.withLock { rows -> [UUID: Transcript] in
      let copy = rows
      rows.removeAll()
      return copy
    }
    failHistorySave = true
    let blockedLaunch = makeCoordinator()
    blockedLaunch.launch()
    await blockedLaunch.waitForLaunchRecoveryForTesting()
    #expect(blockedLaunch.record(id: meetingID)?.state == .processing)
    #expect(blockedLaunch.isCommitReceiptPending(meetingID))
    #expect(blockedLaunch.audioCompactionCandidates().contains(meetingID) == false)
    blockedLaunch.prepareForTermination()

    // 2. When only subtitle timing failed (History row IS durable), launch recovery still recovers
    //    the interrupted `.processing` retry automatically even while timing writes continue failing,
    //    and audio compaction stays eligible.
    failHistorySave = false
    durableRows.withLock { $0 = savedDurable }
    let recoveredLaunch = makeCoordinator()
    recoveredLaunch.launch()
    await recoveredLaunch.waitForLaunchRecoveryForTesting()
    await recoveredLaunch.waitForQueueIdleForTesting()
    #expect(recoveredLaunch.isActive(meetingID) == false)
    #expect(recoveredLaunch.record(id: meetingID)?.state == .ready)
    // Timing still failed in this session, so the new receipt remains pending for future settle
    // without blocking `Transcribe again` or audio compaction.
    #expect(recoveredLaunch.isCommitReceiptPending(meetingID))
    #expect(recoveredLaunch.canTranscribeAgain(meetingID))
    #expect(recoveredLaunch.audioCompactionCandidates().contains(meetingID))
    recoveredLaunch.prepareForTermination()
  }

  @Test(
    "Imported saveAndShow and commitImportedReplacement retain failed timing settlements and retry on updateExistingRow / verified load"
  )
  func importTimingRetryOnCleanItAgainAndReplacement() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)
    let timingsBlocker = TranscriptTimingStore.timingsDirectory(in: sandbox.transcriptsURL)

    // Block `.timings` writes transiently (a regular file at `.timings` lets row JSON saves
    // succeed while `settleTiming` fails, simulating a full disk during timing settlement).
    try FileManager.default.createDirectory(at: sandbox.transcriptsURL, withIntermediateDirectories: true)
    try Data("disk-full-blocker".utf8).write(to: timingsBlocker)

    // 1. `saveAndShow` retains timing sidecar on `.timings` failure, then `updateExistingRow`
    //    (matching Clean it again / polish save) settles `.timings/<id>.json` once cleared.
    let attempt1 = UUID()
    let raw1 = "Hello world."
    let row1 = Transcript(
      text: raw1, duration: 2, backendType: .parakeet,
      createdAt: Date(timeIntervalSince1970: 1_000), importedFileName: "clip1.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:aa", importAttemptID: attempt1)
    let sidecar1 = Self.makeSidecar(raw1, attemptID: attempt1, endMs: 2_000, [
        Self.span(0..<5, 100, 500),
        Self.span(6..<12, 550, 1_200),
      ])

    try await transcripts.saveAndShow(row1, timingSidecar: sidecar1)
    #expect(transcripts.currentRow(id: row1.id) != nil)
    #expect(transcripts.hasPendingTimingSettlement(for: row1.id))
    #expect(
      TranscriptTimingStore.fileProof(for: row1.id, in: sandbox.transcriptsURL)
        == .unreadable(ENOTDIR))

    // Free space, then Clean it again (`updateExistingRow`) settles the retained sidecar.
    try FileManager.default.removeItem(at: timingsBlocker)
    let revBeforeUpdate = transcripts.timingRevision(for: row1.id)
    let cleanedRow1 = row1.withImportResult(
      "Hello, world!", wasPolished: true, llmProvider: LLMProvider.egOne.rawValue, llmModel: "eg-1")
    #expect(try await transcripts.updateExistingRow(cleanedRow1))
    #expect(!transcripts.hasPendingTimingSettlement(for: row1.id))
    #expect(transcripts.timingRevision(for: row1.id) > revBeforeUpdate)

    guard case .loaded(let loadedAfterClean) = await transcripts.loadVerifiedRowWithTiming(id: row1.id)
    else {
      Issue.record("Expected loaded timing sidecar after updateExistingRow retry")
      return
    }
    #expect(loadedAfterClean.timingSidecar == sidecar1)
    let caps1 = SubtitleExporter.importCapabilities(
      loadedAfterClean.row, sidecar: loadedAfterClean.timingSidecar, mode: .cleaned)
    #expect(caps1.canExport)

    // 2. `commitImportedReplacement` retains timing sidecar on `.timings` failure, then
    //    `loadVerifiedRowWithTiming` retries and settles it once storage recovers.
    try FileManager.default.removeItem(at: timingsBlocker)
    try Data("disk-full-blocker".utf8).write(to: timingsBlocker)
    let ticket = try #require(await transcripts.beginImportedReplacement(for: row1.id))
    let raw2 = "Fresh take now."
    let replacementResult = Transcript(
      text: raw2, duration: 2, backendType: .whisper, importedFileName: "clip1.wav",
      importAttemptID: ticket.attemptID)
    let sidecar2 = Self.makeSidecar(raw2, attemptID: ticket.attemptID, endMs: 2_500, [
        Self.span(0..<5, 100, 450),
        Self.span(6..<10, 500, 900),
        Self.span(11..<15, 950, 1_400),
      ])

    #expect(
      try await transcripts.commitImportedReplacement(
        replacementResult, timingSidecar: sidecar2, ticket: ticket))
    #expect(transcripts.hasPendingTimingSettlement(for: row1.id))
    #expect(
      TranscriptTimingStore.fileProof(for: row1.id, in: sandbox.transcriptsURL)
        == .unreadable(ENOTDIR))

    // Unblock `.timings` and load for export -> retries settlement cleanly.
    try FileManager.default.removeItem(at: timingsBlocker)
    let revBeforeLoad = transcripts.timingRevision(for: row1.id)
    guard case .loaded(let loadedAfterReplace) = await transcripts.loadVerifiedRowWithTiming(id: row1.id)
    else {
      Issue.record("Expected loaded replacement timing sidecar after retry")
      return
    }
    #expect(!transcripts.hasPendingTimingSettlement(for: row1.id))
    #expect(transcripts.timingRevision(for: row1.id) > revBeforeLoad)
    #expect(loadedAfterReplace.timingSidecar == sidecar2)
  }

  @Test(
    "Uncommitted replacement preserves prior meeting timing across restart and saveMeetingSubtitles rechecks commands"
  )
  func uncommittedReplacementPreservesPreviousTimingAndCommandRecheck() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    var failTimingSettle = true
    var allowRetryPass = true
    let failSecondCommitBarrier = OSAllocatedUnfairLock(initialState: false)
    var secondPassEchoIDs: [String] = []

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: store,
        transcripts: transcripts,
        durableRows: durableRows,
        makeJob: { _ in
          let echoIDs = secondPassEchoIDs
          return LocalJob(resultFactory: { _ in Self.buildMeetingResult(echoTurnIDs: echoIDs) })
        },
        resolveEngine: { attempt in
          guard allowRetryPass else { return nil }
          return MeetingEngineResolution(
            engine: attempt.requestedEngine,
            effectiveLanguage: attempt.requestedEffectiveLanguage)
        },
        settleTranscriptTiming: { rowID, attemptID, sidecar in
          if failTimingSettle { throw TimingWriteError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: attemptID)
        },
        writeRecord: { meetingStore, record in
          if failSecondCommitBarrier.withLock({ $0 }) && record.state == .ready {
            throw TimingWriteError()
          }
          try meetingStore.save(record)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    // Pass 1 commits its History row while timing settle fails (receipt1 is the only copy of timing1).
    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    #expect(first.isActive(meetingID) == false)
    #expect(first.record(id: meetingID)?.state == .ready)
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let pass1Generation = try #require(first.record(id: meetingID)?.committedTranscriptGeneration)

    // Pass 2 overwrites `transcript-replacement.json`, then its ready barrier fails before committing.
    failSecondCommitBarrier.withLock { $0 = true }
    secondPassEchoIDs = []
    #expect(await first.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await first.waitForQueueIdleForTesting()
    #expect(first.isActive(meetingID) == false)
    #expect(first.record(id: meetingID)?.committedTranscriptGeneration == pass1Generation)
    #expect(
      FileManager.default.fileExists(atPath: store.transcriptReplacementURL(for: meetingID).path))
    first.prepareForTermination()
    failSecondCommitBarrier.withLock { $0 = false }

    // Relaunch while timing writes still fail: `transcript-replacement.json` must remain on disk to
    // preserve pass 1's timing until it settles.
    allowRetryPass = false
    let stillFailing = makeCoordinator()
    stillFailing.launch()
    await stillFailing.waitForLaunchRecoveryForTesting()
    await stillFailing.waitForQueueIdleForTesting()
    #expect(stillFailing.isActive(meetingID) == false)
    #expect(
      FileManager.default.fileExists(atPath: store.transcriptReplacementURL(for: meetingID).path))
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)
    stillFailing.prepareForTermination()

    // Relaunch once storage recovers: pass 1's timing is settled into `.timings/<rowID>.json` and
    // the uncommitted replacement receipt is cleared.
    failTimingSettle = false
    let recovered = makeCoordinator()
    recovered.launch()
    await recovered.waitForLaunchRecoveryForTesting()
    await recovered.waitForQueueIdleForTesting()
    #expect(recovered.isActive(meetingID) == false)
    #expect(!FileManager.default.fileExists(atPath: store.transcriptReplacementURL(for: meetingID).path))
    let row = try #require(transcripts.currentRow(id: rowID))
    #expect(
      TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcriptsURL).sidecar?.attemptID
        == pass1Generation)

    transcripts.meetingPresenter.meetingInfo = { [weak recovered] id in
      guard let record = recovered?.record(id: id),
        let gen = record.committedTranscriptGeneration
      else { return nil }
      return MeetingHistoryInfo(
        generation: gen,
        echoTurnIDs: Set(record.echoTurnIDs),
        title: "Meeting",
        speakerOutcomes: record.speakerOutcomes,
        previous: nil)
    }

    // R21-2: `saveMeetingSubtitles` refuses when `isCommandAllowed` turns false (both before panel
    // open and while the panel/staging runs).
    let blockedDest = sandbox.root.appendingPathComponent("blocked-command.srt")
    var commandAllowed = false
    var prePanelError: String?
    let preTask = HistoryDelivery.saveMeetingSubtitles(
      meetingID: meetingID, rowID: rowID, defaultName: "meeting", format: .srt,
      capabilities: .unavailable, meetings: recovered, transcripts: transcripts,
      isCommandAllowed: { commandAllowed },
      chooseSaveURL: { _ in
        Issue.record("Save panel should not open when command is in flight")
        return HistoryDelivery.SubtitlePanelChoice(url: blockedDest, includeSpeakerNames: false)
      },
      onError: { prePanelError = $0 })
    await preTask?.value
    #expect(prePanelError?.isEmpty == false)
    #expect(FileManager.default.fileExists(atPath: blockedDest.path) == false)

    commandAllowed = true
    var midChooseCalled = false
    var midPanelError: String?
    let midTask = HistoryDelivery.saveMeetingSubtitles(
      meetingID: meetingID, rowID: rowID, defaultName: "meeting", format: .srt,
      capabilities: .unavailable, meetings: recovered, transcripts: transcripts,
      isCommandAllowed: { commandAllowed },
      chooseSaveURL: { _ in
        midChooseCalled = true
        commandAllowed = false
        return HistoryDelivery.SubtitlePanelChoice(url: blockedDest, includeSpeakerNames: false)
      },
      onError: { midPanelError = $0 })
    await midTask?.value
    #expect(midChooseCalled)
    #expect(midPanelError?.isEmpty == false)
    #expect(FileManager.default.fileExists(atPath: blockedDest.path) == false)
    recovered.prepareForTermination()
  }

  @Test(
    "saveMeetingSubtitles retries pending meeting timing settlement in-session and exports word-level cues (#5044)"
  )
  func saveMeetingSubtitlesRetriesPendingTimingInSession() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    var failTimingSettle = true
    struct InSessionTimingWriteError: Error {}

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Alpha Omega", attemptID: attemptID, startMs: 100, endMs: 1_800, audioSeconds: 2.0,
      words: [("Alpha", 100, 500), ("Omega", 1_300, 1_800)])

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in result })
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        if failTimingSettle { throw InSessionTimingWriteError() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    #expect(coordinator.isActive(meetingID) == false)
    #expect(coordinator.record(id: meetingID)?.state == .ready)

    let rowID = try #require(coordinator.record(id: meetingID)?.transcriptID)
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path))

    transcripts.meetingPresenter.meetingInfo = { [weak coordinator] id in
      guard let record = coordinator?.record(id: id),
        let gen = record.committedTranscriptGeneration
      else { return nil }
      return MeetingHistoryInfo(
        generation: gen, echoTurnIDs: Set(record.echoTurnIDs), title: "Meeting",
        speakerOutcomes: record.speakerOutcomes, previous: nil)
    }

    // Storage recovers in the same session without relaunching or starting another meeting.
    failTimingSettle = false
    let destURL = sandbox.root.appendingPathComponent("in-session-retry.vtt")
    var exportError: String?
    let exportTask = HistoryDelivery.saveMeetingSubtitles(
      meetingID: meetingID, rowID: rowID, defaultName: "meeting", format: .vtt,
      capabilities: .unavailable, meetings: coordinator, transcripts: transcripts,
      chooseSaveURL: { _ in
        HistoryDelivery.SubtitlePanelChoice(url: destURL, includeSpeakerNames: false)
      },
      onError: { exportError = $0 })
    await exportTask?.value

    #expect(exportError == nil)
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    let settledSidecar = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(settledSidecar != nil)
    #expect(!coordinator.hasPendingTimingSettlement(for: meetingID))
    #expect(
      !FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path))
    let exported = try String(contentsOf: destURL, encoding: .utf8)
    // Exact word-level timings split "Alpha" [100, 500) (extended toward 1s -> 1100) and
    // "Omega" [1300, 1800) (extended toward 1s -> 2300 within recorded duration) into 2 cues.
    #expect(exported.hasPrefix("WEBVTT\n\n"))
    #expect(exported.contains("00:00:00.100 --> 00:00:01.100\nAlpha"))
    #expect(exported.contains("00:00:01.300 --> 00:00:02.300\nOmega"))
    #expect(exported.contains("00:00:00.100 --> 00:00:01.800") == false)
    coordinator.prepareForTermination()
  }

  @Test(
    "Stale timing retry does not clear a newer meeting replacement receipt written during retry (#5044)"
  )
  func staleTimingRetryDoesNotClearNewerMeetingReceipt() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    var failTimingSettle = true
    var injectNewerReceipt: (@MainActor () throws -> Void)?
    struct InitialTimingWriteError: Error {}

    let attempt1 = UUID()
    let attempt2 = UUID()
    let result = Self.makeSingleTrackResult(
      text: "First attempt text", attemptID: attempt1, startMs: 100, endMs: 1_800, audioSeconds: 2.0,
      words: [("First", 100, 500), ("attempt", 600, 1_100), ("text", 1_200, 1_800)])

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in result })
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        if failTimingSettle { throw InitialTimingWriteError() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        try await MainActor.run {
          try injectNewerReceipt?()
        }
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))

    let newerRow = Transcript(
      text: "Newer attempt text", language: "en",
      meetingID: meetingID, meetingTranscriptAttemptID: attempt2)
    let newerReceipt = MeetingTranscriptReplacement(
      meetingID: meetingID,
      previous: .init(generation: attempt1, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
      previousRow: nil,
      candidate: .init(generation: attempt2, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
      candidateRow: newerRow)

    failTimingSettle = false
    injectNewerReceipt = {
      try meetingStore.saveTranscriptReplacement(newerReceipt)
    }

    await coordinator.retryPendingTimingSettlements()

    if case .receipt(let onDisk) = meetingStore.loadTranscriptReplacement(meeting: meetingID) {
      #expect(onDisk.candidate.generation == attempt2)
    } else {
      Issue.record("Expected newer transcript replacement receipt to remain intact on disk")
    }
  }

  @Test(
    "Timed receipt failure falls back to text-only receipt so meeting text publishes and in-memory timing still settles (#5044)"
  )
  func timedReceiptFailureFallsBackToTextOnlyReceipt() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Disk tight fallback", attemptID: attemptID, startMs: 100, endMs: 1_200, audioSeconds: 1.5,
      words: [("Disk", 100, 400), ("tight", 450, 800), ("fallback", 850, 1_200)])

    struct TimedReceiptTooLargeError: Error {}
    let sawTimedReceiptRejected = OSAllocatedUnfairLock(initialState: false)
    let sawTextOnlyReceiptSaved = OSAllocatedUnfairLock(initialState: false)

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in result })
      },
      writeCommitReceipt: { store, receipt in
        sawTextOnlyReceiptSaved.withLock { $0 = true }
        try store.saveTranscriptReplacement(receipt)
      },
      writeCommitTiming: { _, timing in
        if timing.candidateTimingSidecar != nil {
          sawTimedReceiptRejected.withLock { $0 = true }
          throw TimedReceiptTooLargeError()
        }
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    #expect(sawTimedReceiptRejected.withLock { $0 })
    #expect(sawTextOnlyReceiptSaved.withLock { $0 })
    #expect(coordinator.isActive(meetingID) == false)
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    let rowID = try #require(coordinator.record(id: meetingID)?.transcriptID)
    let row = try #require(transcripts.currentRow(id: rowID))
    #expect(row.text == "Disk tight fallback")
    #expect(TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcriptsURL).sidecar != nil)
    coordinator.prepareForTermination()
  }

  @Test(
    "Low-space meeting retry preserves previous unsettled timing in fallback receipt when commit fails (#5044)"
  )
  func lowSpaceRetryPreservesPreviousPendingMeetingTiming() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    let pass1Text = "Previous meeting words preserved"
    let pass1AttemptID = UUID()
    let pass2AttemptID = UUID()
    let pass1Piece = MeetingTrackPiece(
      text: pass1Text, startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "Previous", range: 0..<8, startMs: 100, endMs: 400),
        ASRWordTiming(word: "meeting", range: 9..<16, startMs: 450, endMs: 800),
        ASRWordTiming(word: "words", range: 17..<22, startMs: 850, endMs: 1_150),
        ASRWordTiming(word: "preserved", range: 23..<32, startMs: 1_200, endMs: 1_500),
      ])
    let pass2Piece = MeetingTrackPiece(
      text: "Updated attempt words", startMs: 100, endMs: 1_100,
      words: [
        ASRWordTiming(word: "Updated", range: 0..<7, startMs: 100, endMs: 400),
        ASRWordTiming(word: "attempt", range: 8..<15, startMs: 450, endMs: 750),
        ASRWordTiming(word: "words", range: 16..<21, startMs: 800, endMs: 1_100),
      ])

    var useSecondPass = false
    var failTimingSettle = true
    let failSecondTimedReceipt = OSAllocatedUnfairLock(initialState: false)
    let failSecondCommitBarrier = OSAllocatedUnfairLock(initialState: false)
    let sawTextOnlyFallback = OSAllocatedUnfairLock(initialState: false)

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        durableRows: durableRows,
        makeJob: { _ in
          LocalJob(resultFactory: { _ in
            let activeAttempt = useSecondPass ? pass2AttemptID : pass1AttemptID
            let activePiece = useSecondPass ? pass2Piece : pass1Piece
            let comp = MeetingTranscriptComposer.compose(
              tracks: [MeetingTrackInput(kind: .microphone, pieces: [activePiece], speakerSegments: [])],
              hidesEcho: false)
            return MeetingTranscriptionJob.Result(
              composition: comp, speakerOutcomes: [.microphone: .single],
              forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
              checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 2.0,
              resolved: MeetingResolvedAttempt(
                attemptID: activeAttempt, requestedEngine: .parakeet, resolvedEngine: .parakeet,
                effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
          })
        },
        resolveEngine: { attempt in
          MeetingEngineResolution(
            engine: attempt.requestedEngine,
            effectiveLanguage: attempt.requestedEffectiveLanguage)
        },
        settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
          struct LowSpaceTimingError: Error {}
          if failTimingSettle { throw LowSpaceTimingError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        },
        savePendingTranscriptTiming: { meetingID, rowID, expectedAttempt, sidecar in
          await transcripts.journalPendingTiming(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt, meetingID: meetingID)
        },
        writeCommitReceipt: { store, receipt in
          if failSecondTimedReceipt.withLock({ $0 }), receipt.candidateTimingOmitted {
            sawTextOnlyFallback.withLock { $0 = true }
          }
          try store.saveTranscriptReplacement(receipt)
        },
        writeCommitTiming: { store, timing in
          struct TimedReceiptTooLargeError: Error {}
          if failSecondTimedReceipt.withLock({ $0 }),
            timing.candidateTimingSidecar != nil || timing.previousTimingSidecar != nil
          {
            throw TimedReceiptTooLargeError()
          }
          try store.saveTranscriptReplacementTiming(timing)
        },
        writeCommitPreviousTiming: { store, timing in
          struct TimedReceiptTooLargeError: Error {}
          if failSecondTimedReceipt.withLock({ $0 }),
            timing.candidateTimingSidecar != nil || timing.previousTimingSidecar != nil
          {
            throw TimedReceiptTooLargeError()
          }
          try store.saveTranscriptReplacementPreviousTiming(timing)
        },
        writeRecord: { store, record in
          struct BarrierFailure: Error {}
          if failSecondCommitBarrier.withLock({ $0 }) && record.state == .ready {
            throw BarrierFailure()
          }
          try store.save(record)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    // Pass 1 commits its transcript while timing settle fails (leaving pending timing receipt).
    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let pass1Generation = try #require(first.record(id: meetingID)?.committedTranscriptGeneration)
    #expect(first.hasPendingTimingSettlement(for: meetingID))
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)

    // Pass 2 hits low space when writing its timed commit receipt AND its ready barrier fails
    // before committing. The fallback receipt drops both timing sidecars so text saves freely while
    // Pass 1's unsettled timing stays preserved via pending recovery and settles once unblocked.
    useSecondPass = true
    failSecondTimedReceipt.withLock { $0 = true }
    failSecondCommitBarrier.withLock { $0 = true }
    #expect(await first.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await first.waitForQueueIdleForTesting()

    #expect(sawTextOnlyFallback.withLock { $0 })
    #expect(first.record(id: meetingID)?.committedTranscriptGeneration == pass1Generation)
    #expect(first.hasPendingTimingSettlement(for: meetingID))
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingURL(
          for: rowID, expectedAttemptID: pass1Generation, in: sandbox.transcriptsURL).path))
    let retainedReceipt: MeetingTranscriptReplacement? =
      switch meetingStore.loadTranscriptReplacement(meeting: meetingID) {
      case .receipt(let loaded): loaded
      default: nil
      }
    #expect(retainedReceipt?.previousTimingSidecar == nil)

    failTimingSettle = false
    await first.retryPendingTimingSettlements(only: meetingID)
    #expect(!first.hasPendingTimingSettlement(for: meetingID))
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    #expect(liveRow.text == pass1Text)
    let restoredTiming = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(restoredTiming?.attemptID == pass1Generation)
    #expect(restoredTiming?.spans.count == 4)
    first.prepareForTermination()
  }

  @Test("Replacing existing subtitle file preserves its POSIX permissions while new files use 0o644 (#5044)")
  func subtitleReplacementPreservesPosixPermissions() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let fm = FileManager.default
    let privateURL = sandbox.root.appendingPathComponent("private.vtt")
    try Data("OLD".utf8).write(to: privateURL)
    try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateURL.path)
    let stamp = try #require(HistoryDelivery.SubtitleDestinationStamp.read(privateURL))

    let attemptID = UUID()
    let transcript = Transcript(
      text: "Hello world.", importedFileName: "clip.wav", processedText: "Hello world.",
      turns: [
        Turn(
          id: "t0", speakerId: "speaker_0", startMs: 0, endMs: 1_000,
          originalTextRange: 0..<12, processedText: "Hello world.", wasPolished: true)
      ],
      importAttemptID: attemptID)
    let replacementOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: privateURL,
      approvedStamp: stamp,
      build: {
        SubtitleExporter.exportImport(
          transcript, sidecar: nil, mode: .original, format: .vtt, includeSpeakerNames: false)
      },
      checkPublish: { .allow })
    guard case .saved = replacementOutcome else {
      Issue.record("Expected private subtitle replacement to succeed")
      return
    }
    var privateInfo = stat()
    #expect(lstat(privateURL.path, &privateInfo) == 0)
    #expect((privateInfo.st_mode & 0o777) == 0o600)

    let freshURL = sandbox.root.appendingPathComponent("fresh.vtt")
    let freshOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: freshURL,
      approvedStamp: nil,
      build: {
        SubtitleExporter.exportImport(
          transcript, sidecar: nil, mode: .original, format: .vtt, includeSpeakerNames: false)
      },
      checkPublish: { .allow })
    guard case .saved = freshOutcome else {
      Issue.record("Expected fresh subtitle write to succeed")
      return
    }
    let controlURL = sandbox.root.appendingPathComponent("umask-control.vtt")
    let controlFD = Foundation.open(controlURL.path, O_CREAT | O_WRONLY | O_TRUNC, 0o666)
    #expect(controlFD >= 0)
    if controlFD >= 0 { _ = Foundation.close(controlFD) }
    var controlInfo = stat()
    #expect(lstat(controlURL.path, &controlInfo) == 0)

    var freshInfo = stat()
    #expect(lstat(freshURL.path, &freshInfo) == 0)
    #expect((freshInfo.st_mode & 0o777) == (controlInfo.st_mode & 0o777))
  }

  @Test(
    "Replaying a text-only fallback commit receipt at launch preserves matching already-settled subtitle timing (#5044)"
  )
  func textOnlyReceiptReplayPreservesSettledTiming() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Preserved word timings", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("Preserved", 100, 500), ("word", 550, 900), ("timings", 950, 1_500)])

    struct TimedReceiptRejectedError: Error {}
    let savedFallbackReceipt = OSAllocatedUnfairLock<MeetingTranscriptReplacement?>(initialState: nil)

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        makeJob: { _ in
          LocalJob(resultFactory: { _ in result })
        },
        durableHistoryRow: { id in try? await transcriptStore.loadAll().first { $0.id == id } },
        writeCommitReceipt: { store, receipt in
          savedFallbackReceipt.withLock { $0 = receipt }
          try store.saveTranscriptReplacement(receipt)
        },
        writeCommitTiming: { _, timing in
          if timing.candidateTimingSidecar != nil {
            throw TimedReceiptRejectedError()
          }
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()

    let fallback = try #require(savedFallbackReceipt.withLock { $0 })
    #expect(fallback.candidateTimingOmitted == true)
    #expect(fallback.candidateTimingSidecar == nil)
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let initialRow = try #require(transcripts.currentRow(id: rowID))
    #expect(
      TranscriptTimingStore.loadValidated(for: initialRow, in: sandbox.transcriptsURL).sidecar != nil)

    // Simulate quitting before `clearTranscriptReplacement` cleared the text-only receipt on disk.
    try meetingStore.saveTranscriptReplacement(fallback)
    first.prepareForTermination()

    let relaunched = makeCoordinator()
    relaunched.launch()
    await relaunched.waitForLaunchRecoveryForTesting()

    #expect(
      !FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path))
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    #expect(
      TranscriptTimingStore.loadValidated(for: liveRow, in: sandbox.transcriptsURL).sidecar != nil)
    relaunched.prepareForTermination()
  }

  @Test(
    "Wizard subtitle export exports polished speaker turns updated in History even when parts is empty (#5044)"
  )
  func wizardSubtitleExportFollowsPolishedTurnsWhenPartsEmpty() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let clip = try Self.makeAudioClip(in: sandbox.root)
    let rawText = "Um raw turn words."
    var liveRow: Transcript?

    let coordinator = Self.makeImportCoordinator(
      transcribe: { _, _, _, _ in
        ASRResult(
          text: rawText, language: "en", duration: 2.0, processingTime: 0.1,
          backendType: .parakeet,
          wordTimings: [
            ASRWordTiming(word: "Um", range: 0..<2, startMs: 100, endMs: 300),
            ASRWordTiming(word: "raw", range: 3..<6, startMs: 350, endMs: 700),
            ASRWordTiming(word: "turn", range: 7..<11, startMs: 750, endMs: 1_200),
            ASRWordTiming(word: "words.", range: 12..<18, startMs: 1_250, endMs: 1_800),
          ])
      },
      speakerLabeler: { _, _ in
        .labeled(
          count: 1,
          segments: [
            SpeakerSegment(speakerId: "speaker_0", startMs: 0, endMs: 1_900, quality: 1.0)
          ])
      },
      prepareLocalPolish: { _ in false },
      saveToHistory: { row in liveRow = row },
      saveToHistoryWithTiming: { row, _ in liveRow = row },
      updateHistoryRow: { row in
        liveRow = row
        return true
      },
      mergeSpeakerFields: { _, _, _, turns in
        if let current = liveRow {
          liveRow = Transcript(
            id: current.id, text: current.text, backendType: current.backendType,
            turns: turns, importAttemptID: current.importAttemptID)
        }
        return true
      },
      currentHistoryRow: { _ in liveRow },
      historyRowExists: { _ in liveRow != nil },
      processParts: { _, _, _ in })

    coordinator.choose(url: clip)
    try #require(
      await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      })
    coordinator.start()
    try #require(
      await settleUntilObserved {
        if case .rejected = coordinator.state, !coordinator.isSettlingTurns { return true }
        return false
      })

    // Simulate polishing the speaker turns later in History while `coordinator.parts` stays empty.
    let saved = try #require(liveRow)
    let savedTurns = try #require(saved.turns)
    let polishedTurns = savedTurns.map { turn in
      Turn(
        id: turn.id, speakerId: turn.speakerId, startMs: turn.startMs, endMs: turn.endMs,
        originalTextRange: turn.originalTextRange, processedText: "Cleaned turn words.",
        wasPolished: true)
    }
    liveRow = Transcript(
      id: saved.id, text: saved.text, backendType: saved.backendType,
      speakerNames: saved.speakerNames, turns: polishedTurns, importAttemptID: saved.importAttemptID)

    #expect(coordinator.parts.isEmpty)
    #expect(coordinator.screenShowsRawWords)
    #expect(coordinator.documentView == .cleaned)

    let cleanedSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(cleanedSnap.mode == .cleaned)
    let cleanedExport = try SubtitleExporter.exportDocument(
      rawText: cleanedSnap.rawText, cleanedText: cleanedSnap.cleanedText, turns: cleanedSnap.turns,
      speakerNames: cleanedSnap.speakerNames, language: cleanedSnap.language,
      sidecar: cleanedSnap.sidecar, mode: cleanedSnap.mode, format: .vtt,
      includeSpeakerNames: false, mediaEndMs: cleanedSnap.mediaEndMs
    ).get()
    #expect(cleanedExport.text.contains("Cleaned turn words."))
    #expect(!cleanedExport.text.contains("Um raw turn words."))

    coordinator.documentView = .markedUp
    let markedSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(markedSnap.mode == .cleaned)

    coordinator.documentView = .original
    let origSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(origSnap.mode == .original)
    let origExport = try SubtitleExporter.exportDocument(
      rawText: origSnap.rawText, cleanedText: origSnap.cleanedText, turns: origSnap.turns,
      speakerNames: origSnap.speakerNames, language: origSnap.language, sidecar: origSnap.sidecar,
      mode: origSnap.mode, format: .vtt, includeSpeakerNames: false,
      mediaEndMs: origSnap.mediaEndMs
    ).get()
    #expect(origExport.text.contains("Um raw turn words."))
    #expect(origExport.text.contains("Cleaned turn words.") == false)

    // Overwriting the History row with a new importAttemptID (History "Transcribe again")
    // must keep the open wizard's turns, speakerNames, plain-text export, and subtitle export
    // bound to the wizard's original attempt.
    let replacementText = "Replaced history words."
    let replacementTurn = Turn(
      id: "replaced-0", speakerId: "speaker_9", startMs: 0, endMs: 1_500,
      originalTextRange: 0..<replacementText.utf16.count, processedText: replacementText,
      wasPolished: true)
    liveRow = Transcript(
      id: saved.id, text: replacementText, backendType: .whisper,
      speakerNames: ["speaker_9": "Intruder"], turns: [replacementTurn],
      importAttemptID: UUID())
    coordinator.documentView = .cleaned
    #expect(coordinator.turns == nil)
    #expect(coordinator.speakerNames.isEmpty)
    #expect(
      TranscriptDocumentPresenter.exportText(
        turns: coordinator.turns, rawText: coordinator.rawTranscript,
        speakerNames: coordinator.speakerNames, timesOn: false, mode: .cleaned) == nil)
    let keptSnap = try #require(coordinator.makeSubtitleExportSnapshot())
    #expect(keptSnap.turns == nil)
    #expect(keptSnap.speakerNames.isEmpty)
    let keptSubs = try SubtitleExporter.exportDocument(
      rawText: keptSnap.rawText, cleanedText: keptSnap.cleanedText, turns: keptSnap.turns,
      speakerNames: keptSnap.speakerNames, language: keptSnap.language, sidecar: keptSnap.sidecar,
      mode: keptSnap.mode, format: .srt, includeSpeakerNames: true,
      mediaEndMs: keptSnap.mediaEndMs
    ).get()
    #expect(keptSubs.text.contains("Um raw turn words."))
    #expect(keptSubs.text.contains("Intruder") == false)
    #expect(keptSubs.text.contains("Replaced history words.") == false)
  }

  @Test("Subtitle file replacement preserves existing macOS ACLs (#5044)")
  func subtitleReplacementPreservesDestinationACL() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let destURL = sandbox.root.appendingPathComponent("acl-protected.srt")
    try Data("1\n00:00:00,000 --> 00:00:01,000\nOld\n\n".utf8).write(to: destURL)

    let chmodProc = Process()
    chmodProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
    chmodProc.arguments = ["+a", "user:nobody deny read", destURL.path]
    try chmodProc.run()
    chmodProc.waitUntilExit()
    #expect(chmodProc.terminationStatus == 0)

    let beforeACL = acl_get_file(destURL.path, ACL_TYPE_EXTENDED)
    #expect(beforeACL != nil)
    if let beforeACL { acl_free(UnsafeMutableRawPointer(beforeACL)) }

    let approvedStamp = try #require(HistoryDelivery.SubtitleDestinationStamp.read(destURL))
    let raw = "Replaced subtitle line."
    let attempt = UUID()
    let sidecar = Self.makeSidecar(raw, attemptID: attempt, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_500)
      ])
    let transcript = Transcript(
      text: raw, importedFileName: "acl-protected.wav", processedText: raw,
      importAttemptID: attempt)

    let outcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: destURL, approvedStamp: approvedStamp,
      build: {
        SubtitleExporter.exportImport(
          transcript, sidecar: sidecar, mode: .original, format: .srt, includeSpeakerNames: false)
      },
      checkPublish: { .allow })
    guard case .saved = outcome else {
      Issue.record("Expected subtitle overwrite with ACL preservation to succeed: \(outcome)")
      return
    }
    let replacedText = try String(contentsOf: destURL, encoding: .utf8)
    #expect(replacedText.contains("Replaced subtitle line."))

    let afterACL = acl_get_file(destURL.path, ACL_TYPE_EXTENDED)
    #expect(afterACL != nil)
    if let afterACL {
      defer { acl_free(UnsafeMutableRawPointer(afterACL)) }
      let cText = acl_to_text(afterACL, nil)
      let aclText = cText.map { String(cString: $0) } ?? ""
      if let cText { acl_free(UnsafeMutableRawPointer(cText)) }
      #expect(aclText.contains("nobody"))
      #expect(aclText.contains("deny:read"))
    }
  }

  @Test("Pending import timing survives app restarts for both initial imports and Transcribe again (#5044)")
  func pendingImportTimingSurvivesRestartForInitialImportAndRetranscription() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let timingsBlocker = sandbox.transcriptsURL.appendingPathComponent(AppConstants.transcriptTimingsDir)

    // 1. Initial import succeeds writing row while `.timings` is blocked; pending timing persists
    //    to disk and recovers automatically in a fresh coordinator instance after restart.
    try FileManager.default.createDirectory(at: sandbox.transcriptsURL, withIntermediateDirectories: true)
    try Data("disk-full-blocker".utf8).write(to: timingsBlocker)
    let attempt1 = UUID()
    let raw1 = "Initial restart words."
    let row1 = Transcript(
      text: raw1, duration: 2, backendType: .parakeet, importedFileName: "restart.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:bb", importAttemptID: attempt1)
    let sidecar1 = Self.makeSidecar(raw1, attemptID: attempt1, endMs: 2_000, [
        Self.span(0..<7, 100, 500),
        Self.span(8..<raw1.utf16.count, 550, 1_500),
      ])

    do {
      let store1 = TranscriptStore(directory: sandbox.transcriptsURL)
      let coords1 = TranscriptCoordinator(store: store1)
      try await coords1.saveAndShow(row1, timingSidecar: sidecar1)
      #expect(coords1.hasPendingTimingSettlement(for: row1.id))
      #expect(
        FileManager.default.fileExists(
          atPath: TranscriptTimingStore.pendingTimingURL(
            for: row1.id, expectedAttemptID: attempt1, in: sandbox.transcriptsURL).path))
    }

    try FileManager.default.removeItem(at: timingsBlocker)
    let store2 = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords2 = TranscriptCoordinator(store: store2)
    await coords2.waitForStartupTimingRecoveryForTesting()
    #expect(coords2.hasPendingTimingSettlement(for: row1.id))
    guard case .loaded(let recovered1) = await coords2.loadVerifiedRowWithTiming(id: row1.id) else {
      Issue.record("Expected initial import timing to recover across restart")
      return
    }
    #expect(recovered1.timingSidecar == sidecar1)
    #expect(!coords2.hasPendingTimingSettlement(for: row1.id))
    #expect(
      !FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingURL(
          for: row1.id, expectedAttemptID: attempt1, in: sandbox.transcriptsURL).path))

    // 2. Transcribe again commits replacement while `.timings` is blocked again, and another
    //    restarted coordinator settles the replacement timing cleanly once storage recovers.
    coords2.load()
    try #require(await settleUntilObserved { coords2.currentRow(id: row1.id) != nil })
    try? FileManager.default.removeItem(at: timingsBlocker)
    try Data("disk-full-blocker".utf8).write(to: timingsBlocker)
    let ticket = try #require(await coords2.beginImportedReplacement(for: row1.id))
    let raw2 = "Second attempt after restart."
    let replacementResult = Transcript(
      text: raw2, duration: 2, backendType: .whisper, importedFileName: "restart.wav",
      importAttemptID: ticket.attemptID)
    let sidecar2 = Self.makeSidecar(raw2, attemptID: ticket.attemptID, endMs: 2_500, [
        Self.span(0..<raw2.utf16.count, 100, 1_800, provenance: .segment)
      ])
    #expect(
      try await coords2.commitImportedReplacement(
        replacementResult, timingSidecar: sidecar2, ticket: ticket))
    #expect(coords2.hasPendingTimingSettlement(for: row1.id))
    #expect(
      FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingURL(
          for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL).path))

    try FileManager.default.removeItem(at: timingsBlocker)
    let store3 = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords3 = TranscriptCoordinator(store: store3)
    await coords3.waitForStartupTimingRecoveryForTesting()
    #expect(coords3.hasPendingTimingSettlement(for: row1.id))
    guard case .loaded(let recovered2) = await coords3.loadVerifiedRowWithTiming(id: row1.id) else {
      Issue.record("Expected Transcribe again timing to recover across restart")
      return
    }
    #expect(recovered2.timingSidecar == sidecar2)
    #expect(!coords3.hasPendingTimingSettlement(for: row1.id))
    #expect(
      !FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingURL(
          for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL).path))
  }

  @Test("Pre-write timing journal covers force-quit before settle and stale retries keep newer copy timing (#5044)")
  func preWriteJournalAndStaleRetryIsolation() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }

    // 1. Both `saveAndShow` and `commitImportedReplacement` persist the pending-timing journal
    //    BEFORE `performWrite` runs, so an interruption after the row write leaves recoverable timing.
    let store1 = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords1 = TranscriptCoordinator(store: store1)
    let attempt1 = UUID()
    let raw1 = "Pre-write journaled import."
    let row1 = Transcript(
      text: raw1, duration: 2, backendType: .parakeet, importedFileName: "prewrite.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:cc", importAttemptID: attempt1)
    let sidecar1 = Self.makeSidecar(raw1, attemptID: attempt1, endMs: 2_000, [
        Self.span(0..<raw1.utf16.count, 100, 1_500)
      ])

    let expectedJournal1 = TranscriptTimingStore.pendingTimingURL(
      for: row1.id, expectedAttemptID: attempt1, in: sandbox.transcriptsURL)
    let sawJournalBeforeWrite1 = OSAllocatedUnfairLock(initialState: false)
    coords1.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = {
      if FileManager.default.fileExists(atPath: expectedJournal1.path) {
        sawJournalBeforeWrite1.withLock { $0 = true }
      }
    }
    try await coords1.saveAndShow(row1, timingSidecar: sidecar1)
    #expect(sawJournalBeforeWrite1.withLock { $0 })
    #expect(!FileManager.default.fileExists(atPath: expectedJournal1.path))

    let ticket = try #require(await coords1.beginImportedReplacement(for: row1.id))
    let raw2 = "Pre-write journaled replacement."
    let rep = Transcript(
      text: raw2, duration: 2, backendType: .whisper, importedFileName: "prewrite.wav",
      importAttemptID: ticket.attemptID)
    let sidecar2 = Self.makeSidecar(raw2, attemptID: ticket.attemptID, endMs: 2_200, [
        Self.span(0..<raw2.utf16.count, 100, 1_700, provenance: .segment)
      ])
    let expectedJournal2 = TranscriptTimingStore.pendingTimingURL(
      for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL)
    let sawJournalBeforeWrite2 = OSAllocatedUnfairLock(initialState: false)
    coords1.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = {
      if FileManager.default.fileExists(atPath: expectedJournal2.path) {
        sawJournalBeforeWrite2.withLock { $0 = true }
      }
    }
    #expect(try await coords1.commitImportedReplacement(rep, timingSidecar: sidecar2, ticket: ticket))
    #expect(sawJournalBeforeWrite2.withLock { $0 })
    #expect(!FileManager.default.fileExists(atPath: expectedJournal2.path))
    coords1.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = nil

    // Simulate interruption right after row write (before settle): stale sidecar deleted, journal kept.
    try? FileManager.default.removeItem(
      at: TranscriptTimingStore.timingURL(for: row1.id, in: sandbox.transcriptsURL))
    try store1.timingOperations().savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: row1.id, expectedAttemptID: ticket.attemptID, sidecar: sidecar2))
    let crashRecoveredStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let crashRecoveredCoords = TranscriptCoordinator(store: crashRecoveredStore)
    await crashRecoveredCoords.waitForStartupTimingRecoveryForTesting()
    guard case .loaded(let recovered) = await crashRecoveredCoords.loadVerifiedRowWithTiming(id: row1.id)
    else {
      Issue.record("Expected pre-write journal to recover after interrupted settle")
      return
    }
    #expect(recovered.timingSidecar == sidecar2)

    // 2. Two app copies sharing History: Copy A holds stale attempt1 while Copy B saves newer
    //    attempt2 with blocked `.timings`. Copy A's stale retry gets `.skippedStale`, cleans ONLY
    //    attempt1's journal, and leaves Copy B's attempt2 journal intact to recover once unblocked.
    let staleSandbox = try Sandbox()
    defer { staleSandbox.cleanup() }
    let copyAStore = TranscriptStore(directory: staleSandbox.transcriptsURL)
    let copyBStore = TranscriptStore(directory: staleSandbox.transcriptsURL)
    let copyACoords = TranscriptCoordinator(store: copyAStore)
    let copyBCoords = TranscriptCoordinator(store: copyBStore)
    await copyACoords.waitForStartupTimingRecoveryForTesting()
    await copyBCoords.waitForStartupTimingRecoveryForTesting()

    let timingsBlocker = staleSandbox.transcriptsURL.appendingPathComponent(
      AppConstants.transcriptTimingsDir)
    try Data("blocked".utf8).write(to: timingsBlocker)

    let staleAttempt = UUID()
    let staleRaw = "Copy A stale version."
    let sharedRowID = UUID()
    let staleRow = Transcript(
      id: sharedRowID, text: staleRaw, duration: 2, backendType: .parakeet,
      importedFileName: "shared.wav", sourceBookmark: Data([1]),
      sourceFingerprint: "v1:10:1000:dd", importAttemptID: staleAttempt)
    let staleSidecar = Self.makeSidecar(staleRaw, attemptID: staleAttempt, endMs: 2_000, [
        Self.span(0..<staleRaw.utf16.count, 100, 1_400)
      ])
    try await copyACoords.saveAndShow(staleRow, timingSidecar: staleSidecar)
    #expect(copyACoords.hasPendingTimingSettlement(for: sharedRowID))

    // Copy B saves a newer attempt for the same row while `.timings` is still blocked.
    copyBCoords.load()
    try #require(await settleUntilObserved { copyBCoords.currentRow(id: sharedRowID) != nil })
    let newerTicket = try #require(await copyBCoords.beginImportedReplacement(for: sharedRowID))
    let newerRaw = "Copy B newer replacement."
    let newerRow = Transcript(
      text: newerRaw, duration: 3, backendType: .whisper, importedFileName: "shared.wav",
      importAttemptID: newerTicket.attemptID)
    let newerSidecar = Self.makeSidecar(newerRaw, attemptID: newerTicket.attemptID, endMs: 3_000, [
        Self.span(0..<newerRaw.utf16.count, 100, 2_300, provenance: .segment)
      ])
    #expect(
      try await copyBCoords.commitImportedReplacement(
        newerRow, timingSidecar: newerSidecar, ticket: newerTicket))
    let newerJournalURL = TranscriptTimingStore.pendingTimingURL(
      for: sharedRowID, expectedAttemptID: newerTicket.attemptID, in: staleSandbox.transcriptsURL)
    #expect(FileManager.default.fileExists(atPath: newerJournalURL.path))

    // Unblock `.timings` and trigger Copy A's stale retry FIRST.
    try FileManager.default.removeItem(at: timingsBlocker)
    await copyACoords.retryPendingTimingSettlements(for: sharedRowID)
    #expect(!copyACoords.hasPendingTimingSettlement(for: sharedRowID))
    // Copy A must NOT delete Copy B's newer journal, nor overwrite `.timings/<id>.json` with stale data!
    #expect(FileManager.default.fileExists(atPath: newerJournalURL.path))

    // Copy B's pending journal is still intact and settles cleanly on Copy B (or a restarted instance).
    guard case .loaded(let finalLoaded) = await copyBCoords.loadVerifiedRowWithTiming(id: sharedRowID)
    else {
      Issue.record("Expected Copy B newer timing journal to survive Copy A stale retry and settle")
      return
    }
    #expect(finalLoaded.timingSidecar == newerSidecar)
    #expect(!FileManager.default.fileExists(atPath: newerJournalURL.path))
  }

  @Test("Cancel during commitImportedReplacement pre-write journaling leaves original transcript and timing intact (#5044)")
  func cancelDuringPreWriteJournalingHonorsCancel() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords = TranscriptCoordinator(store: store)
    await coords.waitForStartupTimingRecoveryForTesting()

    let attempt1 = UUID()
    let raw1 = "Original kept text."
    let row1 = Transcript(
      text: raw1, duration: 2, backendType: .parakeet, importedFileName: "cancel.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:ee", importAttemptID: attempt1)
    let sidecar1 = Self.makeSidecar(raw1, attemptID: attempt1, endMs: 2_000, [
        Self.span(0..<raw1.utf16.count, 100, 1_500)
      ])
    try await coords.saveAndShow(row1, timingSidecar: sidecar1)

    let ticket = try #require(await coords.beginImportedReplacement(for: row1.id))
    let raw2 = "Cancelled replacement text."
    let replacement = Transcript(
      text: raw2, duration: 3, backendType: .whisper, importedFileName: "cancel.wav",
      importAttemptID: ticket.attemptID)
    let sidecar2 = Self.makeSidecar(raw2, attemptID: ticket.attemptID, endMs: 3_000, [
        Self.span(0..<raw2.utf16.count, 100, 2_200, provenance: .segment)
      ])

    let didJournalSem = DispatchSemaphore(value: 0)
    let allowResumeSem = DispatchSemaphore(value: 0)
    coords.transactionExecutorForTesting.pendingTimingDidSaveForTesting = {
      didJournalSem.signal()
      _ = allowResumeSem.wait(timeout: .now() + .seconds(10))
    }

    let commitTask = Task {
      try await coords.commitImportedReplacement(
        replacement, timingSidecar: sidecar2, ticket: ticket)
    }

    // Wait on utility queue so @MainActor isn't blocked while storageWorker signals us.
    let signaled = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(
          returning: didJournalSem.wait(timeout: .now() + .seconds(10)) == .success)
      }
    }
    #expect(signaled)
    coords.invalidateImportedReplacement(for: row1.id)
    allowResumeSem.signal()

    let committed = try await commitTask.value
    coords.transactionExecutorForTesting.pendingTimingDidSaveForTesting = nil
    #expect(committed == false)
    #expect(coords.currentRow(id: row1.id)?.text == raw1)
    #expect(
      !FileManager.default.fileExists(
        atPath: TranscriptTimingStore.pendingTimingURL(
          for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL).path))
    guard case .loaded(let verified) = await coords.loadVerifiedRowWithTiming(id: row1.id) else {
      Issue.record("Expected original transcript timing to remain intact after cancel")
      return
    }
    #expect(verified.row.text == raw1)
    #expect(verified.timingSidecar == sidecar1)
  }

  @Test("Low-disk meeting receipt fallback strips both timing sidecars and journals previous timing separately (#5044)")
  func lowDiskMeetingReceiptDropsBothTimingsAndJournalsPrevious() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    await transcripts.waitForStartupTimingRecoveryForTesting()

    var currentPhaseText = "First pass speech."
    var failTimingSettle = true
    struct TimingWriteBlocked: Error {}
    struct TimedReceiptRejected: Error {}
    let savedSecondFallback = OSAllocatedUnfairLock<MeetingTranscriptReplacement?>(initialState: nil)

    func makeResult(text: String, attemptID: UUID) -> MeetingTranscriptionJob.Result {
      let piece = MeetingTrackPiece(
        text: text, startMs: 100, endMs: 1_500,
        words: [ASRWordTiming(word: text, range: 0..<text.utf16.count, startMs: 100, endMs: 1_500)])
      let comp = MeetingTranscriptComposer.compose(
        tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
        hidesEcho: false)
      return MeetingTranscriptionJob.Result(
        composition: comp, speakerOutcomes: [.microphone: .single],
        forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
        checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.1, audioSeconds: 2.0,
        resolved: MeetingResolvedAttempt(
          attemptID: attemptID, requestedEngine: .parakeet, resolvedEngine: .parakeet,
          effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
    }

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { attempt in makeResult(text: currentPhaseText, attemptID: attempt.attemptID) })
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        if failTimingSettle { throw TimingWriteBlocked() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      savePendingTranscriptTiming: { meetingID, rowID, expectedAttempt, sidecar in
        await transcripts.journalPendingTiming(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt, meetingID: meetingID)
      },
      durableHistoryRow: { id in try? await transcriptStore.loadAll().first { $0.id == id } },
      writeCommitReceipt: { store, receipt in
        if receipt.previous != nil {
          savedSecondFallback.withLock { $0 = receipt }
        }
        try store.saveTranscriptReplacement(receipt)
      },
      writeCommitTiming: { store, timing in
        // On second pass (when previousGeneration != nil), reject companion timing payload.
        if timing.previousGeneration != nil,
          timing.candidateTimingSidecar != nil || timing.previousTimingSidecar != nil
        {
          throw TimedReceiptRejected()
        }
        try store.saveTranscriptReplacementTiming(timing)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }

    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    let prevAttempt = try #require(coordinator.record(id: meetingID)?.committedTranscriptGeneration)
    let rowID = try #require(coordinator.record(id: meetingID)?.transcriptID)
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))

    // Transcribe again with timing blocked in receipts: commit still succeeds using text-only
    // receipt (both candidateTimingSidecar and previousTimingSidecar cleared) and journals prevAttempt.
    currentPhaseText = "Second pass speech."
    failTimingSettle = false
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    #expect(coordinator.record(id: meetingID)?.state == .ready)
    let newAttempt = try #require(coordinator.record(id: meetingID)?.committedTranscriptGeneration)
    #expect(newAttempt != prevAttempt)
    let fallbackReceipt = try #require(savedSecondFallback.withLock { $0 })
    #expect(fallbackReceipt.candidateTimingSidecar == nil)
    #expect(fallbackReceipt.candidateTimingOmitted == true)
    #expect(fallbackReceipt.previousTimingSidecar == nil)
    #expect(transcripts.currentRow(id: rowID)?.text == "Second pass speech.")
    // prevAttempt journal was written cleanly (or already cleaned as stale once newAttempt landed);
    // verify newAttempt still exported / settled cleanly without being blocked.
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    #expect(
      TranscriptTimingStore.loadValidated(for: liveRow, in: sandbox.transcriptsURL).sidecar != nil)
  }

  @Test("External root lock contention during startup defers recovery completion and retries before reading (#5044)")
  func startupContentionRetriesReconciliationBeforeLoadingJournals() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }

    let attempt = UUID()
    let raw = "Locked startup timing words."
    let row = Transcript(
      text: raw, duration: 2, backendType: .parakeet, importedFileName: "locked.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:ff", importAttemptID: attempt)
    let sidecar = Self.makeSidecar(raw, attemptID: attempt, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 100, 1_500)
      ])

    do {
      let setupStore = TranscriptStore(directory: sandbox.transcriptsURL)
      try setupStore.save(row)
      try setupStore.timingOperations().savePendingTiming(
        TranscriptTimingStore.PendingTimingRecord(
          rowID: row.id, expectedAttemptID: attempt, sidecar: sidecar))
      _ = try TranscriptTimingStore.stageRowTimingForRemoval(
        for: row.id, in: sandbox.transcriptsURL)
    }

    // Hold the shared root lock externally across store + coordinator init so initial startup
    // reconciliation cannot restore `.deleting-*.tmp` yet.
    let lockURL = TranscriptStore.sharedRootLockURL(besides: sandbox.transcriptsURL)
    let lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(lockFD >= 0)
    #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)

    let reopenedStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let reopenedCoords = TranscriptCoordinator(store: reopenedStore)
    await reopenedCoords.waitForStartupTimingRecoveryForTesting()
    // Recovery did not succeed yet, so pending state remains guarded instead of permanently empty.
    #expect(reopenedCoords.hasPendingTimingSettlement(for: row.id))

    // Release the lock and read: recovery re-runs reconciliation, restores the journal, and settles.
    Darwin.close(lockFD)
    guard case .loaded(let verified) = await reopenedCoords.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected deferred startup reconciliation to recover timing once lock cleared")
      return
    }
    #expect(verified.timingSidecar == sidecar)
    #expect(!reopenedCoords.hasPendingTimingSettlement(for: row.id))
  }

  @Test("HistoryMenuPresenter opens immediately and updates open menu items in place (#5044)")
  func historyMenuPresenterUpdatesOpenMenuInPlace() throws {
    let panels = RecordingDesktopPresentationEffects()
    let presenter = HistoryMenuPresenter(panels: panels)
    let anchor = NSView(frame: NSRect(x: 10, y: 10, width: 30, height: 30))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.contentView = anchor
    defer {
      presenter.dismiss()
      window.contentView = nil
    }

    presenter.toggle(
      items: [HistoryDelivery.subtitleMenuItem(isEnabled: false) { _ in }], from: anchor)
    #expect(presenter.isOpen(from: anchor))

    presenter.update(
      items: [HistoryDelivery.subtitleMenuItem(isEnabled: true) { _ in }], from: anchor)
    #expect(presenter.isOpen(from: anchor))

    presenter.dismiss()
    #expect(!presenter.isOpen(from: anchor))
  }

  @Test(
    "In-flight journal lock prevents a second coordinator from deleting an un-written row's pending timing before crash recovery (#5044)"
  )
  func inFlightJournalLockPreservesPendingTimingAcrossStaleRetryUntilCrashRecovery() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let attemptID = UUID()
    let raw = "In flight timing durability check."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "inflight.wav", processedText: raw,
      importAttemptID: attemptID)
    let span = Self.span(0..<raw.utf16.count, 100, 2_000)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_500, [span])
    let record = TranscriptTimingStore.PendingTimingRecord(
      rowID: row.id, expectedAttemptID: attemptID, sidecar: sidecar)

    let inFlightLock = try #require(
      TranscriptTimingStore.acquireInFlightJournalLock(
        for: row.id, expectedAttemptID: attemptID, in: sandbox.transcriptsURL))
    var lockReleased = false
    defer {
      if !lockReleased {
        _ = Darwin.close(inFlightLock.fd)
      }
    }
    try TranscriptTimingStore.savePendingTiming(
      record, in: sandbox.transcriptsURL, expectedRootIdentity: inFlightLock.rootIdentity)
    let pendingURL = TranscriptTimingStore.pendingTimingURL(
      for: row.id, expectedAttemptID: attemptID, in: sandbox.transcriptsURL)
    #expect(FileManager.default.fileExists(atPath: pendingURL.path))

    let copyBStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let copyB = TranscriptCoordinator(store: copyBStore)
    await copyB.waitForStartupTimingRecoveryForTesting()
    await copyB.retryPendingTimingSettlements(for: row.id)

    #expect(FileManager.default.fileExists(atPath: pendingURL.path))
    #expect(copyB.hasPendingTimingSettlement(for: row.id))
    #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcriptsURL) == .absent)

    // Simulate Copy A writing the permanent row and then crashing (kernel drops flock on fd close).
    let copyAStore = TranscriptStore(directory: sandbox.transcriptsURL)
    try copyAStore.save(row)
    _ = Darwin.close(inFlightLock.fd)
    lockReleased = true

    let copyCStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let copyC = TranscriptCoordinator(store: copyCStore)
    await copyC.waitForStartupTimingRecoveryForTesting()
    guard case .loaded(let verified) = await copyC.loadVerifiedRowWithTiming(id: row.id) else {
      Issue.record("Expected next coordinator recovery to settle timing after crash")
      return
    }
    #expect(verified.timingSidecar == sidecar)
    #expect(!copyC.hasPendingTimingSettlement(for: row.id))
    #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
  }

  @Test(
    "Staged timing restore blocked by ACL keeps startup recovery pending and succeeds on in-session retry once writable (#5044)"
  )
  func aclBlockedStagedRestoreRetriesInSessionWhenWritable() async throws {
    let sandbox = try Sandbox()
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcriptsURL)
    func clearTimingsACL() {
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/bin/chmod")
      proc.arguments = ["-N", timingsDir.path]
      try? proc.run()
      proc.waitUntilExit()
    }
    defer {
      clearTimingsACL()
      sandbox.cleanup()
    }

    let attemptID = UUID()
    let raw = "ACL recovery retry check."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "acl-retry.wav", processedText: raw,
      importAttemptID: attemptID)
    let span = Self.span(0..<raw.utf16.count, 100, 1_800)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_200, [span])

    let initialStore = TranscriptStore(directory: sandbox.transcriptsURL)
    try initialStore.save(row)
    #expect(
      try initialStore.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: attemptID) == .saved)
    let staged = try TranscriptTimingStore.stageRowTimingForRemoval(
      for: row.id, in: sandbox.transcriptsURL)
    let stagedURL = try #require(staged.stagedURL)

    let aclProc = Process()
    aclProc.executableURL = URL(fileURLWithPath: "/bin/chmod")
    aclProc.arguments = ["+a", "user:\(NSUserName()) deny add_file", timingsDir.path]
    try aclProc.run()
    aclProc.waitUntilExit()
    #expect(aclProc.terminationStatus == 0)

    let blockedStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords = TranscriptCoordinator(store: blockedStore)
    await coords.waitForStartupTimingRecoveryForTesting()
    #expect(coords.hasPendingTimingSettlement(for: row.id))
    #expect(FileManager.default.fileExists(atPath: stagedURL.path))

    clearTimingsACL()
    guard case .loaded(let verified) = await coords.loadVerifiedRowWithTiming(id: row.id) else {
      Issue.record("Expected same-session read to retry staged timing restore once ACL cleared")
      return
    }
    #expect(verified.timingSidecar == sidecar)
    #expect(!coords.hasPendingTimingSettlement(for: row.id))
    #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
  }

  @Test("HistoryMenuPresenter update enables subtitle export submenu on open menu (#5044)")
  func historyMenuPresenterUpdateEnablesSubtitleMenuChildren() {
    let panels = RecordingDesktopPresentationEffects()
    let presenter = HistoryMenuPresenter(panels: panels)
    let anchor = NSView(frame: NSRect(x: 10, y: 10, width: 30, height: 30))
    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless],
      backing: .buffered, defer: false)
    window.contentView = anchor
    defer {
      presenter.dismiss()
      window.contentView = nil
    }

    presenter.toggle(
      items: [HistoryDelivery.subtitleMenuItem(isEnabled: false) { _ in }], from: anchor)
    #expect(presenter.isOpen(from: anchor))
    let initialSubmenu = presenter.openMenuItems.first
    #expect(initialSubmenu?.isEnabled == false)
    if case .submenu(let initialChildren)? = initialSubmenu?.kind {
      #expect(initialChildren.allSatisfy { !$0.isEnabled })
    } else {
      Issue.record("Expected subtitle menu item with submenu")
    }

    presenter.update(
      items: [HistoryDelivery.subtitleMenuItem(isEnabled: true) { _ in }], from: anchor)
    #expect(presenter.isOpen(from: anchor))
    let updatedSubmenu = presenter.openMenuItems.first
    #expect(updatedSubmenu?.isEnabled == true)
    if case .submenu(let updatedChildren)? = updatedSubmenu?.kind {
      #expect(updatedChildren.contains { $0.id == "export-subtitles-srt" && $0.isEnabled })
      #expect(updatedChildren.contains { $0.id == "export-subtitles-vtt" && $0.isEnabled })
    } else {
      Issue.record("Expected updated subtitle menu item with submenu")
    }
  }

  @Test("Overwriting an existing subtitle file preserves its POSIX group and mode (#5044)")
  func overwritingSubtitleFilePreservesPosixGroupAndMode() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let destination = sandbox.root.appendingPathComponent("existing.srt")
    try Data("old\n".utf8).write(to: destination)
    #expect(chmod(destination.path, 0o640) == 0)

    var beforeInfo = stat()
    #expect(lstat(destination.path, &beforeInfo) == 0)
    var gids = [gid_t](repeating: 0, count: 64)
    let gidCount = Int(Darwin.getgroups(Int32(gids.count), &gids))
    var targetGID = beforeInfo.st_gid
    if gidCount > 0 {
      for candidate in gids[0..<gidCount] where candidate != beforeInfo.st_gid {
        if chown(destination.path, uid_t(bitPattern: -1), candidate) == 0 {
          targetGID = candidate
          break
        }
      }
    }
    var updatedInfo = stat()
    #expect(lstat(destination.path, &updatedInfo) == 0)
    #expect(updatedInfo.st_gid == targetGID)
    #expect((updatedInfo.st_mode & 0o777) == 0o640)

    let stamp = try #require(HistoryDelivery.SubtitleDestinationStamp.read(destination))
    let syntheticRaw = "Hello"
    let syntheticSidecar = Self.makeSidecar(syntheticRaw, attemptID: nil, endMs: 1_500, [
        Self.span(0..<syntheticRaw.utf16.count, 0, 1_000)
      ])
    let outcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: destination, approvedStamp: stamp,
      build: {
        SubtitleExporter.exportDocument(
          rawText: syntheticRaw, cleanedText: syntheticRaw, turns: nil, speakerNames: nil,
          language: "en", sidecar: syntheticSidecar, mode: .cleaned, format: .srt,
          includeSpeakerNames: false)
      },
      checkPublish: { .allow })
    guard case .saved(let fileName) = outcome else {
      Issue.record("Expected overwrite to succeed, got \(outcome)")
      return
    }
    #expect(fileName == "existing.srt")
    var afterInfo = stat()
    #expect(lstat(destination.path, &afterInfo) == 0)
    #expect((afterInfo.st_mode & 0o777) == 0o640)
    #expect(afterInfo.st_gid == targetGID)
  }

  @Test(
    "saveHistoryTranscriptSubtitles reuses verified capabilities only when versions and timingProof match (#5044)"
  )
  func saveHistoryTranscriptSubtitlesChecksVerifiedCapabilitiesProof() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let attemptID = UUID()
    let raw = "Single speaker subtitle line."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "proof-check.wav", processedText: raw,
      importAttemptID: attemptID)
    let span = Self.span(0..<raw.utf16.count, 0, 2_000)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_500, [span])
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords = TranscriptCoordinator(store: store)
    try await coords.saveAndShow(row, timingSidecar: sidecar)

    guard case .loaded(let verified) = await coords.loadVerifiedRowWithTiming(id: row.id) else {
      Issue.record("Expected saved row to load with timing")
      return
    }

    // Build real `hasMultipleSpeakers: true` capabilities via the public API as a canary cache.
    let twoText = "One\nTwo"
    let twoAttempt = UUID()
    let twoRow = Transcript(
      text: twoText, language: "en", importedFileName: "two.wav", processedText: twoText,
      speakerNames: ["s0": "Alex", "s1": "Sam"],
      turns: [
        Turn(id: "t0", speakerId: "s0", startMs: 0, endMs: 1_000, originalTextRange: 0..<3),
        Turn(id: "t1", speakerId: "s1", startMs: 1_000, endMs: 2_000, originalTextRange: 4..<7),
      ],
      importAttemptID: twoAttempt)
    let twoSidecar = Self.makeSidecar(twoText, attemptID: twoAttempt, endMs: 2_500, [
        Self.span(0..<3, 0, 1_000),
        Self.span(4..<7, 1_000, 2_000),
      ])
    let multiCaps = SubtitleExporter.importCapabilities(twoRow, sidecar: twoSidecar, mode: .cleaned)
    #expect(multiCaps.canExport && multiCaps.hasMultipleSpeakers)

    // Matching versions + timingProof reuses cached capabilities (canary hasMultipleSpeakers == true).
    let matchingURL = sandbox.root.appendingPathComponent("proof-match.srt")
    let matchingCache = HistoryDelivery.VerifiedSubtitleCapabilities(
      versions: verified.versions, timingProof: verified.timingProof,
      mode: .cleaned, visibleTurnIDs: nil, capabilities: multiCaps)
    var matchingSawMultiSpeaker: Bool?
    var matchingError: String?
    let t1 = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: row.id, defaultName: "proof-match", mode: .cleaned, format: .srt,
      capabilities: matchingCache.capabilities, verifiedCapabilities: matchingCache,
      transcripts: coords,
      chooseSaveURL: { multi in
        matchingSawMultiSpeaker = multi
        return HistoryDelivery.SubtitlePanelChoice(url: matchingURL, includeSpeakerNames: false)
      },
      onError: { matchingError = $0 })
    await t1?.value
    #expect(matchingError == nil)
    #expect(matchingSawMultiSpeaker == true)
    #expect(FileManager.default.fileExists(atPath: matchingURL.path))

    // Mismatched timingProof ignores the stale cache and recomputes actual single-speaker capability.
    let mismatchURL = sandbox.root.appendingPathComponent("proof-mismatch.srt")
    let staleCache = HistoryDelivery.VerifiedSubtitleCapabilities(
      versions: verified.versions, timingProof: .absent,
      mode: .cleaned, visibleTurnIDs: nil, capabilities: multiCaps)
    var mismatchSawMultiSpeaker: Bool?
    var mismatchError: String?
    let t2 = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: row.id, defaultName: "proof-mismatch", mode: .cleaned, format: .srt,
      capabilities: staleCache.capabilities, verifiedCapabilities: staleCache,
      transcripts: coords,
      chooseSaveURL: { multi in
        mismatchSawMultiSpeaker = multi
        return HistoryDelivery.SubtitlePanelChoice(url: mismatchURL, includeSpeakerNames: false)
      },
      onError: { mismatchError = $0 })
    await t2?.value
    #expect(mismatchError == nil)
    #expect(mismatchSawMultiSpeaker == false)
    #expect(FileManager.default.fileExists(atPath: mismatchURL.path))
  }

  @Test(
    "Text-only commit fallback journals candidate timing so launch replay recovers it after quit (#5044)"
  )
  func textOnlyFallbackJournalsCandidateTimingForLaunchReplayRecovery() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Candidate timing preserved across fallback quit", attemptID: attemptID, startMs: 100, endMs: 1_800, audioSeconds: 2.0,
      words: [("Candidate", 100, 400), ("timing", 450, 750), ("preserved", 800, 1_150), ("across", 1_200, 1_450), ("fallback", 1_480, 1_650), ("quit", 1_660, 1_800)])

    let rejectTimedReceipt = OSAllocatedUnfairLock(initialState: true)
    let failTimingSettle = OSAllocatedUnfairLock(initialState: true)
    let sawOmittedFallback = OSAllocatedUnfairLock(initialState: false)

    func makeCoordinator(transcripts: TranscriptCoordinator) -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
        settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
          struct TimingFailure: Error {}
          if failTimingSettle.withLock({ $0 }) { throw TimingFailure() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        },
        savePendingTranscriptTiming: { meetingID, rowID, expectedAttempt, sidecar in
          await transcripts.journalPendingTiming(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt, meetingID: meetingID,
            holdInFlightLock: true)
        },
        releasePendingTranscriptTimingLock: { rowID, expectedAttempt in
          await transcripts.releasePendingTimingJournalLock(
            forRowID: rowID, expectedAttemptID: expectedAttempt)
        },
        retryPendingTranscriptTiming: { rowID in
          await transcripts.retryPendingTimingSettlements(for: rowID)
        },
        writeCommitReceipt: { store, receipt in
          if rejectTimedReceipt.withLock({ $0 }), receipt.candidateTimingOmitted {
            sawOmittedFallback.withLock { $0 = true }
          }
          try store.saveTranscriptReplacement(receipt)
        },
        writeCommitTiming: { store, timing in
          struct TimedTooLarge: Error {}
          if rejectTimedReceipt.withLock({ $0 }), timing.candidateTimingSidecar != nil {
            throw TimedTooLarge()
          }
          try store.saveTranscriptReplacementTiming(timing)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let firstTranscripts = TranscriptCoordinator(store: TranscriptStore(directory: sandbox.transcriptsURL))
    let first = makeCoordinator(transcripts: firstTranscripts)
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    #expect(sawOmittedFallback.withLock { $0 })
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)
    first.prepareForTermination()

    // Relaunch with a brand new coordinator pair: launch replay commits from the text-only
    // receipt and recovers `.timings/<rowID>.json` from the candidate pending journal.
    failTimingSettle.withLock { $0 = false }
    let relaunchedTranscripts = TranscriptCoordinator(
      store: TranscriptStore(directory: sandbox.transcriptsURL))
    let relaunched = makeCoordinator(transcripts: relaunchedTranscripts)
    relaunched.launch()
    await relaunched.waitForLaunchRecoveryForTesting()
    await relaunched.waitForQueueIdleForTesting()

    guard case .loaded(let verified) = await relaunchedTranscripts.loadVerifiedRowWithTiming(id: rowID)
    else {
      Issue.record("Expected relaunched coordinator to recover candidate timing for committed meeting")
      return
    }
    #expect(verified.timingSidecar?.attemptID == attemptID)
    #expect(TranscriptTimingStore.loadValidated(for: verified.row, in: sandbox.transcriptsURL).sidecar != nil)
    relaunched.prepareForTermination()
  }

  @Test(
    "Protected meeting candidate timing journal survives unrelated import retry until meeting row publishes (#5044)"
  )
  func protectedMeetingTimingJournalSurvivesUnrelatedImportUntilRowPublishes() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)

    let meetingID = UUID()
    let attemptID = UUID()
    let rawMeeting = "Protected meeting timing line."
    let meetingRow = Transcript(
      text: rawMeeting, language: "en", turns: [
        Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<rawMeeting.utf16.count)
      ],
      meetingID: meetingID, meetingTranscriptAttemptID: attemptID)
    let meetingSidecar = Self.makeSidecar(rawMeeting, attemptID: attemptID, endMs: 2_000, [
        Self.span(0..<rawMeeting.utf16.count, 0, 1_500)
      ])

    // Hold in-flight protection for `meetingRow.id` before `meetingRow` is saved on disk.
    await transcripts.journalPendingTiming(
      meetingSidecar, forRowID: meetingRow.id, expectedAttemptID: attemptID, holdInFlightLock: true)
    let pendingURL = TranscriptTimingStore.pendingTimingURL(
      for: meetingRow.id, expectedAttemptID: attemptID, in: sandbox.transcriptsURL)
    #expect(FileManager.default.fileExists(atPath: pendingURL.path))
    #expect(transcripts.hasPendingTimingSettlement(for: meetingRow.id))

    // An unrelated file import runs `retryAllPendingTimingsInCommand()` while `meetingRow` is still absent.
    let unrelatedAttempt = UUID()
    let rawOther = "Unrelated import."
    let unrelatedRow = Transcript(
      text: rawOther, language: "en", importedFileName: "other.wav", processedText: rawOther,
      importAttemptID: unrelatedAttempt)
    let unrelatedSidecar = Self.makeSidecar(rawOther, attemptID: unrelatedAttempt, endMs: 1_500, [
        Self.span(0..<rawOther.utf16.count, 0, 1_000)
      ])
    try await transcripts.saveAndShow(unrelatedRow, timingSidecar: unrelatedSidecar)

    // Meeting journal must remain intact on disk and pending until the meeting row publishes.
    #expect(FileManager.default.fileExists(atPath: pendingURL.path))
    #expect(transcripts.hasPendingTimingSettlement(for: meetingRow.id))

    // Publishing the meeting row settles `.timings/<rowID>.json` and cleans up the pending journal.
    try await transcripts.saveAndShowDurably(meetingRow)
    guard case .loaded(let verified) = await transcripts.loadVerifiedRowWithTiming(id: meetingRow.id)
    else {
      Issue.record("Expected protected meeting timing to settle once meeting row saved")
      return
    }
    #expect(verified.timingSidecar == meetingSidecar)
    #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
    #expect(!transcripts.hasPendingTimingSettlement(for: meetingRow.id))
  }

  @Test(
    "Meeting text-only fallback discards optional pending timing journals and retries once on ENOSPC (#5044)"
  )
  func meetingCommitRetriesTextOnlyAfterDiscardingOptionalTimingJournalsOnOutOfSpace() async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Critical meeting transcript text", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("Critical", 100, 400), ("meeting", 420, 760), ("transcript", 800, 1_200), ("text", 1_220, 1_500)])

    let transcriptsURL = sandbox.transcriptsURL
    let transcripts = TranscriptCoordinator(store: TranscriptStore(directory: transcriptsURL))
    let receiptWritesWhileJournalExisted = OSAllocatedUnfairLock(initialState: 0)
    let textOnlyRetrySucceeded = OSAllocatedUnfairLock(initialState: false)

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      wirePendingJournal: true,
      makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
      writeCommitReceipt: { store, receipt in
        textOnlyRetrySucceeded.withLock { $0 = true }
        try store.saveTranscriptReplacement(receipt)
      },
      writeCommitTiming: { _, timing in
        if timing.candidateTimingSidecar != nil {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
      },
      writeRecord: { store, record in
        if record.state == .ready {
          let pendingURL = TranscriptTimingStore.pendingTimingURL(
            for: record.transcriptID, expectedAttemptID: attemptID, in: transcriptsURL)
          if FileManager.default.fileExists(atPath: pendingURL.path) {
            receiptWritesWhileJournalExisted.withLock { $0 += 1 }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
          }
        }
        try store.save(record)
      })
    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    defer { coordinator.prepareForTermination() }

    let record = try #require(coordinator.record(id: meetingID))
    #expect(record.state == .ready)
    #expect(receiptWritesWhileJournalExisted.withLock { $0 == 1 })
    #expect(textOnlyRetrySucceeded.withLock { $0 })
    let pendingURL = TranscriptTimingStore.pendingTimingURL(
      for: record.transcriptID, expectedAttemptID: attemptID, in: transcriptsURL)
    #expect(!FileManager.default.fileExists(atPath: pendingURL.path))
    #expect(!transcripts.hasPendingTimingSettlement(for: record.transcriptID))
    #expect(transcripts.rawTranscriptsForTesting.contains(where: { $0.id == record.transcriptID }))
  }

  @Test(
    "Imported transcript save discards optional pre-write timing journal and retries once on ENOSPC (#5044)"
  )
  func importedSaveRetriesWithoutOptionalPreWriteJournalOnOutOfSpace() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let transcriptsURL = sandbox.transcriptsURL
    let store = TranscriptStore(directory: transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)

    let attemptID = UUID()
    let raw = "Important imported text preserved under tight disk."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "tight-disk.wav", processedText: raw,
      importAttemptID: attemptID)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_800)
      ])
    let pendingURL = TranscriptTimingStore.pendingTimingURL(
      for: row.id, expectedAttemptID: attemptID, in: transcriptsURL)
    let blockedAttempts = OSAllocatedUnfairLock(initialState: 0)

    transcripts.transactionExecutorForTesting.ordinaryWriteErrorForTesting = { target in
      guard target.id == row.id else { return nil }
      if FileManager.default.fileExists(atPath: pendingURL.path) {
        blockedAttempts.withLock { $0 += 1 }
        return CocoaError(.fileWriteOutOfSpace)
      }
      return nil
    }

    try await transcripts.saveAndShow(row, timingSidecar: sidecar)

    #expect(blockedAttempts.withLock { $0 == 1 })
    #expect(transcripts.rawTranscriptsForTesting.contains(where: { $0.id == row.id }))
    let persisted = try await store.loadAll()
    #expect(persisted.contains(where: { $0.id == row.id && $0.text == raw }))
  }

  @Test(
    "currentTimingFileProof detects external sidecar write without transcript row modification (#5044)"
  )
  func currentTimingFileProofDetectsExternalSidecarWriteWithoutRowChange() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let transcriptsURL = sandbox.transcriptsURL
    let storeA = TranscriptStore(directory: transcriptsURL)
    let coordsA = TranscriptCoordinator(store: storeA)

    let attemptID = UUID()
    let raw = "Cross instance timing arrival updates More menu availability."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "cross-instance.wav", processedText: raw,
      importAttemptID: attemptID)
    try await coordsA.saveAndShow(row, timingSidecar: nil)

    let initialProof = await coordsA.currentTimingFileProof(for: row.id)
    #expect(initialProof == .absent)
    guard case .loaded(let verifiedBefore) = await coordsA.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected loaded row before external sidecar write")
      return
    }
    #expect(verifiedBefore.timingProof == .absent)
    #expect(
      !SubtitleExporter.importCapabilities(
        verifiedBefore.row, sidecar: verifiedBefore.timingSidecar, mode: .cleaned
      ).canExport)

    // Another app instance settles the timing sidecar without rewriting `<rowID>.json`.
    let storeB = TranscriptStore(directory: transcriptsURL)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_500, [
        Self.span(0..<raw.utf16.count, 0, 2_000)
      ])
    #expect(
      try storeB.timingOperations().settle(
        sidecar, forRowID: row.id, expectedAttemptID: attemptID) == .saved)

    let liveProof = await coordsA.currentTimingFileProof(for: row.id)
    #expect(liveProof != verifiedBefore.timingProof)
    guard case .loaded(let verifiedAfter) = await coordsA.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected loaded row after external sidecar write")
      return
    }
    #expect(
      SubtitleExporter.importCapabilities(
        verifiedAfter.row, sidecar: verifiedAfter.timingSidecar, mode: .cleaned
      ).canExport)
  }

  @Test(
    "History and meeting subtitle exports reject an attempt switch before opening the Save panel (#5044)"
  )
  func historyAndMeetingSubtitleExportsRejectAttemptSwitchBeforePanelOpens() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let transcriptsURL = sandbox.transcriptsURL
    let store = TranscriptStore(directory: transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)

    // 1. Imported History row: older selected attempt vs newer live attempt on disk.
    let staleAttemptID = UUID()
    let liveAttemptID = UUID()
    let raw = "Retranscribed row content."
    let liveImport = Transcript(
      text: raw, language: "en", importedFileName: "switch.wav", processedText: raw,
      importAttemptID: liveAttemptID)
    let liveSidecar = Self.makeSidecar(raw, attemptID: liveAttemptID, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_500)
      ])
    try await transcripts.saveAndShow(liveImport, timingSidecar: liveSidecar)

    let blockedImportDest = sandbox.root.appendingPathComponent("switched-import.srt")
    var importPanelOpened = false
    var importError: String?
    let importTask = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: liveImport.id, defaultName: "switch", mode: .cleaned, format: .srt,
      capabilities: .unavailable,
      expectedAttemptID: .exact(staleAttemptID),
      transcripts: transcripts,
      chooseSaveURL: { _ in
        importPanelOpened = true
        return HistoryDelivery.SubtitlePanelChoice(url: blockedImportDest, includeSpeakerNames: false)
      },
      onError: { importError = $0 })
    await importTask?.value
    #expect(importPanelOpened == false)
    #expect(importError?.isEmpty == false)
    #expect(!FileManager.default.fileExists(atPath: blockedImportDest.path))

    // 2. Meeting row: older selected generation vs newer committed generation on disk.
    let staleGeneration = UUID()
    let liveGeneration = UUID()
    let meetingID = UUID()
    let meetingRaw = "Retranscribed meeting content."
    let liveMeeting = Transcript(
      text: meetingRaw, language: "en",
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 0, endMs: 1_500,
          originalTextRange: 0..<meetingRaw.utf16.count)
      ],
      meetingID: meetingID,
      meetingTranscriptAttemptID: liveGeneration)
    try await transcripts.saveAndShowDurably(liveMeeting)
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let meetingDeps = Self.makeMeetingDeps(store: meetingStore, makeJob: { _ in LocalJob(resultFactory: { _ in fatalError("unused") }) })
    let meetings = MeetingCoordinator(dependencies: meetingDeps)
    defer { meetings.prepareForTermination() }

    let blockedMeetingDest = sandbox.root.appendingPathComponent("switched-meeting.vtt")
    var meetingPanelOpened = false
    var meetingError: String?
    let meetingTask = HistoryDelivery.saveMeetingSubtitles(
      meetingID: meetingID, rowID: liveMeeting.id, defaultName: "meeting-switch", format: .vtt,
      capabilities: .unavailable,
      expectedAttemptID: .exact(staleGeneration),
      meetings: meetings, transcripts: transcripts,
      chooseSaveURL: { _ in
        meetingPanelOpened = true
        return HistoryDelivery.SubtitlePanelChoice(url: blockedMeetingDest, includeSpeakerNames: false)
      },
      onError: { meetingError = $0 })
    await meetingTask?.value
    #expect(meetingPanelOpened == false)
    #expect(meetingError?.isEmpty == false)
    #expect(!FileManager.default.fileExists(atPath: blockedMeetingDest.path))
  }

  @Test(
    "Meeting replacement receipt recovers intact transcript text when optional timing has unknown provenance (#5044)"
  )
  func meetingReceiptRecoversTranscriptTextWhenTimingSidecarHasUnknownProvenance() throws {
    let attemptID = UUID()
    let meetingID = UUID()
    let raw = "Recovered meeting text."
    let row = Transcript(
      text: raw, language: "en",
      turns: [
        Turn(
          id: "m0", speakerId: "mic:you", startMs: 0, endMs: 1_500,
          originalTextRange: 0..<raw.utf16.count)
      ],
      meetingID: meetingID, meetingTranscriptAttemptID: attemptID)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_500)
      ])
    let receipt = MeetingTranscriptReplacement(
      meetingID: meetingID,
      previous: nil,
      previousRow: nil,
      candidate: .init(generation: attemptID, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
      candidateRow: row,
      candidateTimingSidecar: sidecar)
    let encoded = try JSONEncoder().encode(receipt)
    let mutatedString = try #require(String(data: encoded, encoding: .utf8))
      .replacingOccurrences(of: "\"provenance\":\"word\"", with: "\"provenance\":\"future_unknown\"")
    let decoded = try JSONDecoder().decode(
      MeetingTranscriptReplacement.self, from: Data(mutatedString.utf8))

    #expect(decoded.candidateRow.id == row.id)
    #expect(decoded.candidateRow.text == raw)
    #expect(decoded.candidateTimingSidecar == nil)
    #expect(decoded.candidateTimingOmitted)

    let companion = MeetingTranscriptReplacementTiming(
      meetingID: meetingID, candidateGeneration: attemptID, candidateTimingSidecar: sidecar)
    let companionEncoded = try JSONEncoder().encode(companion)
    let companionMutated = try #require(String(data: companionEncoded, encoding: .utf8))
      .replacingOccurrences(of: "\"provenance\":\"word\"", with: "\"provenance\":\"future_unknown\"")
    let companionDecoded = try JSONDecoder().decode(
      MeetingTranscriptReplacementTiming.self, from: Data(companionMutated.utf8))
    #expect(companionDecoded.meetingID == meetingID)
    #expect(companionDecoded.candidateGeneration == attemptID)
    #expect(companionDecoded.candidateTimingSidecar == nil)
  }

  @Test(
    "Ready barrier reclaims companion timing file on low disk and publishes meeting intact (#5044)"
  )
  func meetingReadySaveReclaimsCompanionTimingOnLowDiskAndPublishes() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Ready retry", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("Ready", 100, 500), ("retry", 600, 1_500)])

    let readyFailuresWhileCompanionExists = OSAllocatedUnfairLock(initialState: 0)
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
      writeRecord: { store, record in
        if record.state == .ready,
          FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
        {
          readyFailuresWhileCompanionExists.withLock { $0 += 1 }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    #expect(readyFailuresWhileCompanionExists.withLock { $0 == 1 })
    let record = try #require(coordinator.record(id: meetingID))
    #expect(record.state == .ready)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementTimingURL(for: meetingID).path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path) == false)
    let savedRow = try #require(transcripts.currentRow(id: record.transcriptID))
    #expect(savedRow.text == "Ready retry")
    #expect(
      TranscriptTimingStore.fileProof(for: savedRow.id, in: sandbox.transcriptsURL) == .absent)
  }

  @Test(
    "History publish reclaims companion timing file on ENOSPC and publishes meeting intact (#5044)"
  )
  func meetingHistoryPublishReclaimsCompanionTimingOnENOSPCAndPublishes() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "History retry", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("History", 100, 500), ("retry", 600, 1_500)])

    let saveFailuresWhileCompanionExists = OSAllocatedUnfairLock(initialState: 0)
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
      saveTranscript: { row, _ in
        if let mid = row.meetingID,
          FileManager.default.fileExists(
            atPath: meetingStore.transcriptReplacementTimingURL(for: mid).path)
        {
          saveFailuresWhileCompanionExists.withLock { $0 += 1 }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try await transcripts.saveAndShowDurably(row)
        return (row, nil)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    #expect(saveFailuresWhileCompanionExists.withLock { $0 == 1 })
    let record = try #require(coordinator.record(id: meetingID))
    #expect(record.state == .ready)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementTimingURL(for: meetingID).path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path) == false)
    let savedRow = try #require(transcripts.currentRow(id: record.transcriptID))
    #expect(savedRow.text == "History retry")
    #expect(
      TranscriptTimingStore.fileProof(for: savedRow.id, in: sandbox.transcriptsURL) == .absent)
  }

  @Test(
    "New subtitle export file respects restrictive process umask instead of forcing 0644 (#5044)"
  )
  func newSubtitleExportRespectsRestrictiveUmask() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let attemptID = UUID()
    let raw = "Private subtitle export."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "private.wav", processedText: raw,
      importAttemptID: attemptID)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_500)
      ])

    let dest = sandbox.root.appendingPathComponent("private-subtitles.srt")
    let lockedMode = OSAllocatedUnfairLock<mode_t?>(initialState: nil)
    let result = await HistoryDelivery.stageAndPublishSubtitle(
      destination: dest,
      approvedStamp: nil,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
      },
      checkPublish: { .allow },
      openStagedFile: { path, flags, mode in
        lockedMode.withLock { $0 = mode }
        return Foundation.open(path, flags, mode & ~0o077)
      })

    guard case .saved(let fileName) = result else {
      Issue.record("Expected saved subtitle result, got \(result)")
      return
    }
    #expect(fileName == "private-subtitles.srt")
    #expect(lockedMode.withLock { $0 } == 0o666)
    var info = stat()
    #expect(lstat(dest.path, &info) == 0)
    #expect((info.st_mode & 0o777) == 0o600)
  }

  @Test(
    "Interrupted retry between overwriting receipt and companion timing preserves previous timing on relaunch (#5044)"
  )
  func interruptedRetryBetweenReceiptAndCompanionWritePreservesPreviousTiming() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    var failTimingSettle = true
    struct UnsettledTimingError: Error {}

    let attempt1 = UUID()
    let attempt2 = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Preserved on interrupted retry", attemptID: attempt1, startMs: 100, endMs: 1_800, audioSeconds: 2.0,
      words: [("Preserved", 100, 500), ("on", 550, 800), ("interrupted", 850, 1_300), ("retry", 1_350, 1_800)])

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
        settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
          if failTimingSettle { throw UnsettledTimingError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let companionBefore = try #require(meetingStore.loadTranscriptReplacementTiming(meeting: meetingID))
    #expect(companionBefore.candidateGeneration == attempt1)
    #expect(companionBefore.candidateTimingSidecar != nil)
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)
    first.prepareForTermination()

    // Simulate quit right after overwriting `transcript-replacement.json` for pass 2 before
    // `transcript-replacement-timing.json` is updated (companion still carries pass 1 as candidate).
    let pass2CandidateRow = Transcript(
      id: rowID, text: "Uncommitted pass 2", language: "en",
      meetingID: meetingID, meetingTranscriptAttemptID: attempt2)
    let interruptedPass2Receipt = MeetingTranscriptReplacement(
      meetingID: meetingID,
      previous: .init(generation: attempt1, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
      previousRow: nil,
      candidate: .init(generation: attempt2, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
      candidateRow: pass2CandidateRow,
      candidateTimingSidecar: nil,
      candidateTimingOmitted: true,
      previousTimingSidecar: nil)
    try meetingStore.saveTranscriptReplacement(interruptedPass2Receipt)

    failTimingSettle = false
    let relaunched = makeCoordinator()
    defer { relaunched.prepareForTermination() }
    relaunched.launch()
    await relaunched.waitForLaunchRecoveryForTesting()
    await relaunched.waitForQueueIdleForTesting()

    let liveRow = try #require(transcripts.currentRow(id: rowID))
    let recoveredSidecar = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(recoveredSidecar?.attemptID == attempt1)
    #expect(recoveredSidecar?.spans.count == 4)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementTimingURL(for: meetingID).path) == false)
  }

  @Test(
    "Low-disk ready retry holds commit fence and preserves concurrent meeting rename (#5044)"
  )
  func lowDiskReadyRetryPreservesConcurrentMeetingRename() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Rename across retry", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("Rename", 100, 400), ("across", 450, 900), ("retry", 950, 1_500)])

    final class CoordinatorBox: @unchecked Sendable {
      weak var coordinator: MeetingCoordinator?
    }
    let box = CoordinatorBox()
    let renameTasks = OSAllocatedUnfairLock<[Task<Bool, Never>]>(initialState: [])
    let readyFailures = OSAllocatedUnfairLock(initialState: 0)

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
      writeRecord: { store, record in
        if record.state == .ready,
          FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
        {
          readyFailures.withLock { $0 += 1 }
          let id = record.id
          let task = Task { @MainActor in
            guard let coordinator = box.coordinator else { return false }
            return await coordinator.rename(meetingID: id, title: "Renamed during retry")
          }
          renameTasks.withLock { $0.append(task) }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    box.coordinator = coordinator
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    let spawned = renameTasks.withLock { $0 }
    #expect(spawned.isEmpty == false)
    for task in spawned {
      _ = await task.value
    }

    let failureCount = readyFailures.withLock { $0 }
    #expect(failureCount == 1)
    #expect(coordinator.notice == nil)
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    #expect(coordinator.record(id: meetingID)?.title == "Renamed during retry")
    #expect((try meetingStore.load(id: meetingID)).title == "Renamed during retry")
  }

  @Test(
    "Unreadable companion timing file retains both recovery files across relaunch and settles once readable (#5044)"
  )
  func unreadableCompanionTimingRetainsRecoveryFilesAcrossRelaunch() async throws {
    let sandbox = try Sandbox()
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    var failTimingSettle = true
    struct TimingError: Error {}
    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Companion unreadable recovery", attemptID: attemptID, startMs: 100, endMs: 1_800, audioSeconds: 2.0,
      words: [("Companion", 100, 600), ("unreadable", 650, 1_200), ("recovery", 1_250, 1_800)])

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
        settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
          if failTimingSettle { throw TimingError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let companionURL = meetingStore.transcriptReplacementTimingURL(for: meetingID)
    defer {
      _ = Darwin.chmod(companionURL.path, 0o600)
      sandbox.cleanup()
    }
    first.prepareForTermination()

    #expect(FileManager.default.fileExists(atPath: companionURL.path))
    #expect(Darwin.chmod(companionURL.path, 0o000) == 0)

    failTimingSettle = false
    let blockedRelaunch = makeCoordinator()
    blockedRelaunch.launch()
    await blockedRelaunch.waitForLaunchRecoveryForTesting()
    await blockedRelaunch.waitForQueueIdleForTesting()
    #expect(
      FileManager.default.fileExists(atPath: meetingStore.transcriptReplacementURL(for: meetingID).path))
    #expect(FileManager.default.fileExists(atPath: companionURL.path))
    #expect(blockedRelaunch.isCommitReceiptPending(meetingID))
    #expect(blockedRelaunch.hasPendingTimingSettlement(for: meetingID))
    #expect(blockedRelaunch.canTranscribeAgain(meetingID))
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)
    blockedRelaunch.prepareForTermination()

    #expect(Darwin.chmod(companionURL.path, 0o600) == 0)
    let recovered = makeCoordinator()
    defer { recovered.prepareForTermination() }
    recovered.launch()
    await recovered.waitForLaunchRecoveryForTesting()
    await recovered.waitForQueueIdleForTesting()
    #expect(
      FileManager.default.fileExists(atPath: meetingStore.transcriptReplacementURL(for: meetingID).path)
        == false)
    #expect(FileManager.default.fileExists(atPath: companionURL.path) == false)
    #expect(recovered.isCommitReceiptPending(meetingID) == false)
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    let settled = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(settled?.attemptID == attemptID)
    #expect(settled?.spans.count == 3)
  }

  @Test(
    "Unreadable companion timing allows in-session retry once readable (#5044)"
  )
  func unreadableCompanionTimingAllowsTranscribeAgainAndInSessionRetry() async throws {
    let sandbox = try Sandbox()
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    var failTimingSettle = true
    struct TimingError: Error {}
    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "In session companion retry", attemptID: attemptID, startMs: 100, endMs: 1_800, audioSeconds: 2.0,
      words: [("In", 100, 400), ("session", 450, 900), ("companion", 950, 1_350), ("retry", 1_400, 1_800)])

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
        settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
          if failTimingSettle { throw TimingError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let companionURL = meetingStore.transcriptReplacementTimingURL(for: meetingID)
    defer {
      _ = Darwin.chmod(companionURL.path, 0o600)
      sandbox.cleanup()
    }
    first.prepareForTermination()

    #expect(Darwin.chmod(companionURL.path, 0o000) == 0)
    failTimingSettle = false

    let session = makeCoordinator()
    defer { session.prepareForTermination() }
    session.launch()
    await session.waitForLaunchRecoveryForTesting()
    await session.waitForQueueIdleForTesting()
    #expect(session.hasPendingTimingSettlement(for: meetingID))
    #expect(session.canTranscribeAgain(meetingID))

    #expect(Darwin.chmod(companionURL.path, 0o600) == 0)
    await session.retryPendingTimingSettlements(only: meetingID)
    #expect(session.hasPendingTimingSettlement(for: meetingID) == false)
    #expect(session.isCommitReceiptPending(meetingID) == false)
    #expect(FileManager.default.fileExists(atPath: companionURL.path) == false)
    #expect(
      FileManager.default.fileExists(atPath: meetingStore.transcriptReplacementURL(for: meetingID).path)
        == false)
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    let settled = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(settled?.attemptID == attemptID)
    #expect(settled?.spans.count == 4)
  }

  @Test(
    "Low-disk ready retry unlinks candidate companion without rewriting previous companion timing (#5044)"
  )
  func lowDiskReadyRetryUnlinksCandidateWithoutSecondTimingWrite() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attempt1 = UUID()
    let attempt2 = UUID()
    let pass1Piece = MeetingTrackPiece(
      text: "First pass unsettled", startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "First", range: 0..<5, startMs: 100, endMs: 500),
        ASRWordTiming(word: "pass", range: 6..<10, startMs: 550, endMs: 900),
        ASRWordTiming(word: "unsettled", range: 11..<20, startMs: 950, endMs: 1_500),
      ])
    let pass2Piece = MeetingTrackPiece(
      text: "Second pass ENOSPC retry", startMs: 100, endMs: 1_800,
      words: [
        ASRWordTiming(word: "Second", range: 0..<6, startMs: 100, endMs: 500),
        ASRWordTiming(word: "pass", range: 7..<11, startMs: 550, endMs: 850),
        ASRWordTiming(word: "ENOSPC", range: 12..<18, startMs: 900, endMs: 1_300),
        ASRWordTiming(word: "retry", range: 19..<24, startMs: 1_350, endMs: 1_800),
      ])

    let passLock = OSAllocatedUnfairLock(initialState: false)
    let settleFailingAttempt = OSAllocatedUnfairLock<UUID?>(initialState: attempt1)
    let candidateTimingWriteCalls = OSAllocatedUnfairLock(initialState: 0)
    let sawPreviousCompanionDuringRetry = OSAllocatedUnfairLock(initialState: false)
    struct TimingError: Error {}

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let second = passLock.withLock { $0 }
          let id = second ? attempt2 : attempt1
          let piece = second ? pass2Piece : pass1Piece
          let composition = MeetingTranscriptComposer.compose(
            tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: composition, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 2.0,
            resolved: MeetingResolvedAttempt(
              attemptID: id, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        if settleFailingAttempt.withLock({ $0 }) == expectedAttempt { throw TimingError() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      writeCommitTiming: { store, timing in
        if passLock.withLock({ $0 }) {
          let count = candidateTimingWriteCalls.withLock {
            $0 += 1
            return $0
          }
          if count >= 2 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
          }
        }
        try store.saveTranscriptReplacementTiming(timing)
      },
      writeRecord: { store, record in
        if passLock.withLock({ $0 }), record.state == .ready {
          if FileManager.default.fileExists(
            atPath: store.transcriptReplacementPreviousTimingURL(for: record.id).path)
          {
            sawPreviousCompanionDuringRetry.withLock { $0 = true }
          }
          if FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
          {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
          }
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))

    // Pass 2 hits ENOSPC when persisting ready: must unlink candidate timing directly without
    // attempting a second atomic companion write, keep previous timing intact across retry, and commit.
    passLock.withLock { $0 = true }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    #expect(candidateTimingWriteCalls.withLock { $0 } == 1)
    #expect(sawPreviousCompanionDuringRetry.withLock { $0 })
    #expect(coordinator.notice == nil)
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    #expect(coordinator.record(id: meetingID)?.committedTranscriptGeneration == attempt2)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementTimingURL(for: meetingID).path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementPreviousTimingURL(for: meetingID).path)
        == false)
  }

  @Test(
    "stageAndPublishSubtitle rechecks destination stamp after ACL copy before replacing (#5044)"
  )
  func stageAndPublishSubtitleRechecksDestinationStampAfterCopyingACL() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let attemptID = UUID()
    let raw = "Overwrite safety subtitle."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "acl-race.wav", processedText: raw,
      importAttemptID: attemptID)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_500)
      ])

    let dest = sandbox.root.appendingPathComponent("acl-race.srt")
    try Data("original-content".utf8).write(to: dest)
    let approvedStamp = HistoryDelivery.SubtitleDestinationStamp.read(dest)

    let result = await HistoryDelivery.stageAndPublishSubtitle(
      destination: dest,
      approvedStamp: approvedStamp,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
      },
      checkPublish: { .allow },
      copyACL: { destinationURL, _ in
        try Data("external-update-changed-length".utf8).write(to: destinationURL, options: .atomic)
      })

    guard case .failedMessage = result else {
      Issue.record("Expected failedMessage when destination changed during ACL copy, got \(result)")
      return
    }
    let finalText = try String(contentsOf: dest, encoding: .utf8)
    #expect(finalText == "external-update-changed-length")
  }

  @Test(
    "MeetingStore.StoreError.syncFailed(ENOSPC) triggers candidate timing reclaim and ready retry (#5044)"
  )
  func typedSyncEnospcErrorTriggersCandidateTimingReclaim() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Sync error ENOSPC retry", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("Sync", 100, 400), ("error", 450, 800), ("ENOSPC", 850, 1_150), ("retry", 1_200, 1_500)])

    let syncFailures = OSAllocatedUnfairLock(initialState: 0)
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
      writeRecord: { store, record in
        if record.state == .ready,
          FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
        {
          syncFailures.withLock { $0 += 1 }
          throw MeetingStore.StoreError.syncFailed(ENOSPC)
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    #expect(syncFailures.withLock { $0 } == 1)
    #expect(coordinator.notice == nil)
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    #expect(coordinator.record(id: meetingID)?.committedTranscriptGeneration == attemptID)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementTimingURL(for: meetingID).path) == false)
  }

  @Test(
    "Unreadable companion preserves committed generation timing across occupied previous slot and failed retry (#5044)"
  )
  func unreadableCompanionPreservesCommittedGenerationWhenPreviousSlotOccupied() async throws {
    let sandbox = try Sandbox()
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attempt1 = UUID()
    let attempt2 = UUID()
    let pass1Piece = MeetingTrackPiece(
      text: "Committed unreadable timing", startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "Committed", range: 0..<9, startMs: 100, endMs: 500),
        ASRWordTiming(word: "unreadable", range: 10..<20, startMs: 550, endMs: 1_000),
        ASRWordTiming(word: "timing", range: 21..<27, startMs: 1_050, endMs: 1_500),
      ])
    let pass2Piece = MeetingTrackPiece(
      text: "Failed retry attempt two", startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "Failed", range: 0..<6, startMs: 100, endMs: 400),
        ASRWordTiming(word: "retry", range: 7..<12, startMs: 450, endMs: 750),
        ASRWordTiming(word: "attempt", range: 13..<20, startMs: 800, endMs: 1_150),
        ASRWordTiming(word: "two", range: 21..<24, startMs: 1_200, endMs: 1_500),
      ])

    let passLock = OSAllocatedUnfairLock(initialState: false)
    let failTimingSettle = OSAllocatedUnfairLock(initialState: true)
    let failSecondBarrier = OSAllocatedUnfairLock(initialState: false)
    struct TimingError: Error {}
    struct BarrierError: Error {}

    func makeCoordinator() -> MeetingCoordinator {
      let deps = Self.makeMeetingDeps(
        store: meetingStore,
        transcripts: transcripts,
        makeJob: { _ in
          LocalJob(resultFactory: { _ in
            let second = passLock.withLock { $0 }
            let id = second ? attempt2 : attempt1
            let piece = second ? pass2Piece : pass1Piece
            let composition = MeetingTranscriptComposer.compose(
              tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
              hidesEcho: false)
            return MeetingTranscriptionJob.Result(
              composition: composition, speakerOutcomes: [.microphone: .single],
              forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
              checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 2.0,
              resolved: MeetingResolvedAttempt(
                attemptID: id, requestedEngine: .parakeet, resolvedEngine: .parakeet,
                effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
          })
        },
        settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
          if failTimingSettle.withLock({ $0 }) { throw TimingError() }
          try await transcripts.settleTimingDurably(
            sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
        },
        writeRecord: { store, record in
          if failSecondBarrier.withLock({ $0 }), record.state == .ready {
            throw BarrierError()
          }
          try store.save(record)
        })
      return MeetingCoordinator(dependencies: deps)
    }

    let first = makeCoordinator()
    await first.start(from: .history)
    let meetingID = try #require(first.meetings.first?.id)
    await first.stop(reason: .user)
    await first.waitForQueueIdleForTesting()
    let rowID = try #require(first.record(id: meetingID)?.transcriptID)
    let primaryCompanionURL = meetingStore.transcriptReplacementTimingURL(for: meetingID)
    let genCompanionURL = meetingStore.transcriptReplacementTimingURL(
      for: meetingID, generation: attempt1)
    let occupiedPreviousURL = meetingStore.transcriptReplacementPreviousTimingURL(for: meetingID)
    defer {
      _ = Darwin.chmod(primaryCompanionURL.path, 0o600)
      _ = Darwin.chmod(genCompanionURL.path, 0o600)
      sandbox.cleanup()
    }
    first.prepareForTermination()

    // Occupy the previous-timing slot with an older generation and chmod 000 the current companion.
    let staleOlderGen = UUID()
    let stalePrevious = MeetingTranscriptReplacementTiming(
      meetingID: meetingID, candidateGeneration: staleOlderGen, candidateTimingSidecar: nil)
    try meetingStore.saveTranscriptReplacementPreviousTiming(stalePrevious)
    #expect(FileManager.default.fileExists(atPath: occupiedPreviousURL.path))
    #expect(Darwin.chmod(primaryCompanionURL.path, 0o000) == 0)

    let blockedSession = makeCoordinator()
    defer { blockedSession.prepareForTermination() }
    blockedSession.launch()
    await blockedSession.waitForLaunchRecoveryForTesting()
    await blockedSession.waitForQueueIdleForTesting()
    #expect(blockedSession.canTranscribeAgain(meetingID))

    // Run pass 2 whose ready barrier fails: attempt1 must remain committed and its timing preserved
    // in the generation-keyed companion file rather than overwritten in the primary slot.
    passLock.withLock { $0 = true }
    failSecondBarrier.withLock { $0 = true }
    #expect(await blockedSession.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await blockedSession.waitForQueueIdleForTesting()

    #expect(blockedSession.record(id: meetingID)?.committedTranscriptGeneration == attempt1)
    #expect(FileManager.default.fileExists(atPath: genCompanionURL.path))
    #expect(blockedSession.hasPendingTimingSettlement(for: meetingID))

    failTimingSettle.withLock { $0 = false }
    #expect(Darwin.chmod(genCompanionURL.path, 0o600) == 0)
    await blockedSession.retryPendingTimingSettlements(only: meetingID)

    #expect(blockedSession.hasPendingTimingSettlement(for: meetingID) == false)
    #expect(blockedSession.isCommitReceiptPending(meetingID) == false)
    let liveRow = try #require(transcripts.currentRow(id: rowID))
    let settled = TranscriptTimingStore.loadValidated(
      for: liveRow, in: sandbox.transcriptsURL
    ).sidecar
    #expect(settled?.attemptID == attempt1)
    #expect(settled?.spans.count == 3)
    #expect(FileManager.default.fileExists(atPath: genCompanionURL.path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path) == false)
  }

  @Test(
    "History ENOSPC retry still reclaims previous companion timing after ready barrier already reclaimed candidate timing (#5044)"
  )
  func historyEnospcRetryReclaimsRemainingPreviousTimingAfterReadyReclaim() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attempt1 = UUID()
    let attempt2 = UUID()
    let pass1Piece = MeetingTrackPiece(
      text: "Previous unsettled timing", startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "Previous", range: 0..<8, startMs: 100, endMs: 500),
        ASRWordTiming(word: "unsettled", range: 9..<18, startMs: 550, endMs: 1_000),
        ASRWordTiming(word: "timing", range: 19..<25, startMs: 1_050, endMs: 1_500),
      ])
    let pass2Piece = MeetingTrackPiece(
      text: "Candidate replacement wins", startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "Candidate", range: 0..<9, startMs: 100, endMs: 500),
        ASRWordTiming(word: "replacement", range: 10..<21, startMs: 550, endMs: 1_050),
        ASRWordTiming(word: "wins", range: 22..<26, startMs: 1_100, endMs: 1_500),
      ])

    let passLock = OSAllocatedUnfairLock(initialState: false)
    let failTimingForAttempt = OSAllocatedUnfairLock<UUID?>(initialState: attempt1)
    let saveTranscriptCallsOnPass2 = OSAllocatedUnfairLock(initialState: 0)
    struct TimingError: Error {}

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let second = passLock.withLock { $0 }
          let id = second ? attempt2 : attempt1
          let piece = second ? pass2Piece : pass1Piece
          let composition = MeetingTranscriptComposer.compose(
            tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: composition, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 2.0,
            resolved: MeetingResolvedAttempt(
              attemptID: id, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      },
      saveTranscript: { row, _ in
        if passLock.withLock({ $0 }) {
          saveTranscriptCallsOnPass2.withLock { $0 += 1 }
          if FileManager.default.fileExists(
            atPath: meetingStore.transcriptReplacementPreviousTimingURL(for: row.meetingID ?? UUID())
              .path)
          {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
          }
        }
        try await transcripts.saveAndShowDurably(row)
        return (row, nil)
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        if failTimingForAttempt.withLock({ $0 }) == expectedAttempt { throw TimingError() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      writeRecord: { store, record in
        if passLock.withLock({ $0 }), record.state == .ready,
          FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
        {
          throw MeetingStore.StoreError.syncFailed(ENOSPC)
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    let rowID = try #require(coordinator.record(id: meetingID)?.transcriptID)
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))

    // Pass 2 hits ENOSPC twice:
    // 1. Ready persist fails while candidate timing exists -> reclaims candidate timing ONLY (keeps previous companion).
    // 2. History save fails while previous companion exists -> MUST reclaim previous companion and retry!
    passLock.withLock { $0 = true }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    #expect(saveTranscriptCallsOnPass2.withLock { $0 } == 2)
    #expect(coordinator.notice == nil)
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    #expect(coordinator.record(id: meetingID)?.committedTranscriptGeneration == attempt2)
    let published = try #require(transcripts.currentRow(id: rowID))
    #expect(published.meetingTranscriptGeneration == attempt2)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementPreviousTimingURL(for: meetingID).path) == false)
    #expect(
      FileManager.default.fileExists(
        atPath: meetingStore.transcriptReplacementURL(for: meetingID).path) == false)
  }

  @Test(
    "Text-only replacement after ENOSPC timing reclaim removes obsolete prior-generation timing sidecar (#5044)"
  )
  func textOnlyReplacementReclaimingCandidateRemovesObsoletePriorTimingSidecar() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attempt1 = UUID()
    let attempt2 = UUID()
    let pass1Piece = MeetingTrackPiece(
      text: "Original generation with timing", startMs: 100, endMs: 1_500,
      words: [
        ASRWordTiming(word: "Original", range: 0..<8, startMs: 100, endMs: 450),
        ASRWordTiming(word: "generation", range: 9..<19, startMs: 500, endMs: 900),
        ASRWordTiming(word: "with", range: 20..<24, startMs: 950, endMs: 1_150),
        ASRWordTiming(word: "timing", range: 25..<31, startMs: 1_200, endMs: 1_500),
      ])
    let pass2Piece = MeetingTrackPiece(
      text: "Replacement drops candidate timing", startMs: 100, endMs: 1_600,
      words: [
        ASRWordTiming(word: "Replacement", range: 0..<11, startMs: 100, endMs: 500),
        ASRWordTiming(word: "drops", range: 12..<17, startMs: 550, endMs: 850),
        ASRWordTiming(word: "candidate", range: 18..<27, startMs: 900, endMs: 1_250),
        ASRWordTiming(word: "timing", range: 28..<34, startMs: 1_300, endMs: 1_600),
      ])

    let passLock = OSAllocatedUnfairLock(initialState: false)
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let second = passLock.withLock { $0 }
          let id = second ? attempt2 : attempt1
          let piece = second ? pass2Piece : pass1Piece
          let composition = MeetingTranscriptComposer.compose(
            tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: composition, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 2.0,
            resolved: MeetingResolvedAttempt(
              attemptID: id, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      },
      writeRecord: { store, record in
        if passLock.withLock({ $0 }), record.state == .ready,
          FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
        {
          throw MeetingStore.StoreError.syncFailed(ENOSPC)
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    let rowID = try #require(coordinator.record(id: meetingID)?.transcriptID)
    let pass1Row = try #require(transcripts.currentRow(id: rowID))
    #expect(
      TranscriptTimingStore.loadValidated(for: pass1Row, in: sandbox.transcriptsURL).sidecar?
        .attemptID == attempt1)

    // Pass 2 reclaims candidate timing on ENOSPC and publishes text-only: obsolete pass1 sidecar
    // must be removed rather than left orphaned beside the pass2 transcript.
    passLock.withLock { $0 = true }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    let pass2Row = try #require(transcripts.currentRow(id: rowID))
    #expect(pass2Row.meetingTranscriptGeneration == attempt2)
    #expect(TranscriptTimingStore.fileProof(for: rowID, in: sandbox.transcriptsURL) == .absent)
  }

  @Test(
    "VerifiedHistoryRowWithTiming detects unreadable chmod 000 sidecar and refreshes when 0600 is restored (#5044)"
  )
  func verifiedHistoryRowTimingProofRecoversAfterChmodRestore() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)
    let attemptID = UUID()
    let raw = "Permission restore updates proof for subtitle export."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "perm-restore.wav", processedText: raw,
      importAttemptID: attemptID)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_500, [
        Self.span(0..<raw.utf16.count, 0, 2_000)
      ])
    try await transcripts.saveAndShow(row, timingSidecar: sidecar)

    let timingURL = TranscriptTimingStore.timingURL(for: row.id, in: sandbox.transcriptsURL)
    defer { _ = Darwin.chmod(timingURL.path, 0o600) }
    #expect(Darwin.chmod(timingURL.path, 0o000) == 0)

    guard case .loaded(let verifiedDenied) = await transcripts.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected loaded row when timing file is unreadable")
      return
    }
    #expect(verifiedDenied.timingSidecar == nil)
    #expect(verifiedDenied.timingProof.isUnreadable)
    #expect(
      SubtitleExporter.importCapabilities(
        verifiedDenied.row, sidecar: verifiedDenied.timingSidecar, mode: .cleaned
      ).canExport == false)

    #expect(Darwin.chmod(timingURL.path, 0o600) == 0)
    let liveProof = await transcripts.currentTimingFileProof(for: row.id)
    #expect(liveProof != verifiedDenied.timingProof)

    guard case .loaded(let verifiedRestored) = await transcripts.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected loaded row after chmod 0600 restore")
      return
    }
    #expect(verifiedRestored.timingSidecar == sidecar)
    #expect(
      SubtitleExporter.importCapabilities(
        verifiedRestored.row, sidecar: verifiedRestored.timingSidecar, mode: .cleaned
      ).canExport)
  }

  @Test(
    "Orphaned meeting fails closed with production MeetingWiring.historyInfo instead of exporting unfiltered text (#5044)"
  )
  func orphanedMeetingFailsClosedWithProductionHistoryInfo() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let transcripts = TranscriptCoordinator(store: TranscriptStore(directory: sandbox.transcriptsURL))
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let deps = Self.makeMeetingDeps(store: meetingStore, makeJob: { _ in LocalJob(resultFactory: { _ in Self.buildMeetingResult() }) })
    let meetings = MeetingCoordinator(dependencies: deps)
    defer { meetings.prepareForTermination() }
    transcripts.meetingPresenter.meetingInfo = { [weak meetings] id in
      MeetingWiring.historyInfo(meetings, meetingID: id)
    }

    let orphanMeetingID = UUID()
    let orphanAttempt = UUID()
    let raw = "Host hello\nEchoed hello\nGuest reply"
    let t0End = "Host hello".utf16.count
    let t1Start = t0End + 1
    let t1End = t1Start + "Echoed hello".utf16.count
    let t2Start = t1End + 1
    let turns = [
      Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<t0End),
      Turn(
        id: "t1", speakerId: "sys:guest", startMs: 100, endMs: 1_600,
        originalTextRange: t1Start..<t1End),
      Turn(
        id: "t2", speakerId: "sys:guest", startMs: 2_000, endMs: 4_000,
        originalTextRange: t2Start..<raw.utf16.count),
    ]
    let row = Transcript(
      text: raw, language: "en", processedText: raw,
      speakerNames: ["mic:you": "You", "sys:guest": "Sam"],
      turns: turns, meetingID: orphanMeetingID, meetingTranscriptAttemptID: orphanAttempt)
    try await transcripts.saveAndShow(row)

    #expect(transcripts.meetingPresenter.visibleSubtitleTurnIDs(of: row) == nil)
    #expect(
      MeetingExport.visibleSubtitleTurnIDs(
        for: row, meetingID: orphanMeetingID, meetings: meetings, transcripts: transcripts) == nil)
    let caps = MeetingExport.subtitleCapabilities(row, transcripts: transcripts, sidecar: nil)
    #expect(caps.canExport == false)

    guard case .loaded(let verified) = await transcripts.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected verified row for orphan")
      return
    }
    let precheck = HistoryDelivery.meetingSubtitlePublishPrecheck(
      meetingID: orphanMeetingID, row: verified.row, visibleTurnIDs: Set(["t0", "t1", "t2"]),
      versions: verified.versions, timingProof: verified.timingProof,
      meetings: meetings, transcripts: transcripts)
    #expect(precheck == .silentCancel)

    let orphanSRT = sandbox.root.appendingPathComponent("orphan-must-not-exist.srt")
    var openedPanel = false
    var orphanError: String?
    let task = HistoryDelivery.saveMeetingSubtitles(
      meetingID: orphanMeetingID, rowID: row.id, defaultName: "Orphan", format: .srt,
      capabilities: caps, meetings: meetings, transcripts: transcripts,
      chooseSaveURL: { _ in
        openedPanel = true
        return HistoryDelivery.SubtitlePanelChoice(url: orphanSRT, includeSpeakerNames: true)
      },
      onError: { orphanError = $0 })
    await task?.value
    #expect(openedPanel == false)
    #expect(orphanError == nil)
    #expect(FileManager.default.fileExists(atPath: orphanSRT.path) == false)
  }

  private func runOrdinaryDictationUnreadableTimings() async throws -> Duration {
    let sandbox = try Sandbox()
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let timingsDir = TranscriptTimingStore.timingsDirectory(in: sandbox.transcriptsURL)
    try FileManager.default.createDirectory(at: timingsDir, withIntermediateDirectories: true)
    #expect(Darwin.chmod(timingsDir.path, 0o000) == 0)
    defer {
      _ = Darwin.chmod(timingsDir.path, 0o700)
      sandbox.cleanup()
    }

    let transcripts = TranscriptCoordinator(store: store)
    let dictation = Transcript(text: "Quick ordinary dictation")
    let clock = ContinuousClock()
    let start = clock.now
    try await transcripts.saveAndShow(dictation)
    let elapsed = start.duration(to: clock.now)
    #expect(transcripts.rawTranscriptsForTesting.contains(where: { $0.id == dictation.id }))
    return elapsed
  }

  @Test(
    "Ordinary dictation saveAndShow succeeds when .timings is unreadable (#5044)"
  )
  func ordinaryDictationSaveSucceedsWithUnreadableTimingFolder() async throws {
    _ = try await runOrdinaryDictationUnreadableTimings()
  }

  @Test(
    "Ordinary dictation saveAndShow does not stall or retry timing scans when .timings is unreadable (#5044)",
    .tags(.realBoundary), .realBoundaryRun
  )
  func ordinaryDictationSaveDoesNotWaitOnUnreadableTimingFolder() async throws {
    let elapsed = try await runOrdinaryDictationUnreadableTimings()
    #expect(elapsed < .seconds(2))
  }

  @Test(
    "Turn-bounded export revalidates unchanged directory at sidecar path without claiming transcript changed (#5044)"
  )
  func turnBoundedExportSucceedsWithUnchangedDirectoryAtSidecarPath() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let transcripts = TranscriptCoordinator(store: TranscriptStore(directory: sandbox.transcriptsURL))
    let raw = "Fallback turns keep working reliably."
    let row = Transcript(
      text: raw, language: "en", duration: 3.0, importedFileName: "dir-sidecar.wav",
      processedText: raw,
      turns: [
        Turn(
          id: "t0", speakerId: "single", startMs: 0, endMs: 2_500,
          originalTextRange: 0..<raw.utf16.count)
      ],
      importAttemptID: UUID())
    try await transcripts.saveAndShow(row, timingSidecar: nil)

    let timingPath = TranscriptTimingStore.timingURL(for: row.id, in: sandbox.transcriptsURL)
    try FileManager.default.createDirectory(at: timingPath, withIntermediateDirectories: true)

    guard case .loaded(let verified) = await transcripts.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected loaded row when directory sits at sidecar path")
      return
    }
    #expect(verified.timingReadFailed)
    #expect(verified.timingProof == .unreadable(EISDIR))
    #expect(
      transcripts.checkRowAndTimingProof(
        id: row.id, versions: verified.versions, timingProof: verified.timingProof) == .unchanged)

    let fallbackCaps = SubtitleExporter.importCapabilities(
      verified.row, sidecar: verified.timingSidecar, mode: .cleaned)
    #expect(fallbackCaps.canExport)
    let dest = sandbox.root.appendingPathComponent("fallback-dir.srt")
    var errorMessage: String?
    let task = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: row.id, defaultName: "Fallback", mode: .cleaned, format: .srt,
      capabilities: fallbackCaps,
      verifiedCapabilities: HistoryDelivery.VerifiedSubtitleCapabilities(
        versions: verified.versions, timingProof: verified.timingProof,
        timingReadFailed: verified.timingReadFailed,
        mode: .cleaned, visibleTurnIDs: nil,
        capabilities: fallbackCaps),
      transcripts: transcripts,
      chooseSaveURL: { _ in
        HistoryDelivery.SubtitlePanelChoice(url: dest, includeSpeakerNames: false)
      },
      onError: { errorMessage = $0 })
    await task?.value
    #expect(errorMessage == nil)
    #expect(FileManager.default.fileExists(atPath: dest.path))
  }

  @Test(
    "stageAndPublishSubtitle rechecks checkPublish after copyACL before replacing destination (#5044)"
  )
  func stageAndPublishRechecksCheckPublishAfterCopyACLBeforeReplace() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let raw = "Fresh subtitle text before external edit."
    let sidecar = Self.makeSidecar(raw, attemptID: nil, endMs: 2_000, [
        Self.span(0..<raw.utf16.count, 0, 1_500)
      ])
    let row = Transcript(
      text: raw, language: "en", duration: 2.0, importedFileName: "acl-recheck.wav",
      processedText: raw)

    let dest = sandbox.root.appendingPathComponent("recheck.srt")
    let originalBytes = Data("original-untouched-subtitles".utf8)
    try originalBytes.write(to: dest)
    let stamp = try #require(HistoryDelivery.SubtitleDestinationStamp.read(dest))

    let publishState = OSAllocatedUnfairLock<HistoryDelivery.PublishPrecheck>(initialState: .allow)
    let retryOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: dest, approvedStamp: stamp,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
      },
      checkPublish: { publishState.withLock { $0 } },
      copyACL: { _, _ in
        publishState.withLock { $0 = .retryMessage("Transcript changed during copyACL.") }
      })
    guard case .failedMessage(let retryMsg) = retryOutcome else {
      Issue.record("Expected failedMessage when checkPublish fails during copyACL, got \(retryOutcome)")
      return
    }
    #expect(retryMsg.contains("changed during copyACL"))
    #expect(try Data(contentsOf: dest) == originalBytes)

    publishState.withLock { $0 = .allow }
    let cancelOutcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: dest, approvedStamp: stamp,
      build: {
        SubtitleExporter.exportImport(
          row, sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
      },
      checkPublish: { publishState.withLock { $0 } },
      copyACL: { _, _ in
        publishState.withLock { $0 = .silentCancel }
      })
    guard case .cancelled = cancelOutcome else {
      Issue.record("Expected cancelled when checkPublish becomes silentCancel during copyACL")
      return
    }
    #expect(try Data(contentsOf: dest) == originalBytes)
  }

  @Test(
    "saveMeetingSubtitles refuses export when another instance marks deletionRequested on meeting.json while row stays on disk (#5044)"
  )
  func saveMeetingSubtitlesRejectsStaleCacheWhenOnDiskMeetingMarkedDeleted() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let transcripts = TranscriptCoordinator(store: TranscriptStore(directory: sandbox.transcriptsURL))
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let attemptID = UUID()
    let raw = "Cross instance meeting deletion check."
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let piece = MeetingTrackPiece(
            text: raw, startMs: 100, endMs: 1_800,
            words: [
              ASRWordTiming(word: "Cross", range: 0..<5, startMs: 100, endMs: 400),
              ASRWordTiming(word: "instance", range: 6..<14, startMs: 420, endMs: 900),
              ASRWordTiming(word: "meeting", range: 15..<22, startMs: 920, endMs: 1_300),
              ASRWordTiming(word: "deletion", range: 23..<31, startMs: 1_320, endMs: 1_600),
              ASRWordTiming(word: "check.", range: 32..<38, startMs: 1_620, endMs: 1_800),
            ])
          let comp = MeetingTranscriptComposer.compose(
            tracks: [MeetingTrackInput(kind: .microphone, pieces: [piece], speakerSegments: [])],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: comp, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.1, audioSeconds: 2.0,
            resolved: MeetingResolvedAttempt(
              attemptID: attemptID, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      })
    let meetings = MeetingCoordinator(dependencies: deps)
    defer { meetings.prepareForTermination() }
    transcripts.meetingPresenter.meetingInfo = { [weak meetings] id in
      guard let record = meetings?.record(id: id),
        let gen = record.committedTranscriptGeneration
      else { return nil }
      return MeetingHistoryInfo(
        generation: gen, echoTurnIDs: Set(record.echoTurnIDs), title: "Meeting",
        speakerOutcomes: record.speakerOutcomes, previous: nil)
    }

    await meetings.start(from: .history)
    let meetingID = try #require(meetings.meetings.first?.id)
    await meetings.stop(reason: .user)
    await meetings.waitForQueueIdleForTesting()
    let liveRecord = try #require(meetings.record(id: meetingID))
    let row = try #require(transcripts.currentRow(id: liveRecord.transcriptID))
    let visible = try #require(
      MeetingExport.visibleSubtitleTurnIDs(
        for: row, meetingID: meetingID, meetings: meetings, transcripts: transcripts))
    let caps = SubtitleExporter.meetingCapabilities(row, visibleTurnIDs: visible, sidecar: nil)
    #expect(caps.canExport)

    // Another instance marks `meeting.json` as `deletionRequested = true` while this instance still
    // holds the cached non-deleted `MeetingRecord` and the transcript row remains on disk.
    let secondStore = MeetingStore(root: sandbox.meetingsURL)
    var deletedOnDisk = liveRecord
    deletedOnDisk.deletionRequested = true
    try secondStore.save(deletedOnDisk)

    let outURL = sandbox.root.appendingPathComponent("stale-meeting.srt")
    var openedPanel = false
    var errorMsg: String?
    let task = HistoryDelivery.saveMeetingSubtitles(
      meetingID: meetingID, rowID: row.id, defaultName: "Meeting", format: .srt,
      capabilities: caps, meetings: meetings, transcripts: transcripts,
      chooseSaveURL: { _ in
        openedPanel = true
        return HistoryDelivery.SubtitlePanelChoice(url: outURL, includeSpeakerNames: false)
      },
      onError: { errorMsg = $0 })
    await task?.value
    #expect(openedPanel == false)
    #expect(errorMsg == nil)
    #expect(FileManager.default.fileExists(atPath: outURL.path) == false)

    // Same precheck also rejects after the initial snapshot if deletion lands right before publish.
    var restored = liveRecord
    restored.deletionRequested = false
    try secondStore.save(restored)
    let initialProof = try #require(meetings.meetingRecordFileProof(for: meetingID))
    try secondStore.save(deletedOnDisk)
    guard case .loaded(let verified) = await transcripts.loadVerifiedRowWithTiming(id: row.id)
    else {
      Issue.record("Expected loaded row")
      return
    }
    let postDeletePrecheck = HistoryDelivery.meetingSubtitlePublishPrecheck(
      meetingID: meetingID, row: verified.row, visibleTurnIDs: visible,
      versions: verified.versions, timingProof: verified.timingProof,
      meetingRecordProof: initialProof,
      meetings: meetings, transcripts: transcripts)
    #expect(postDeletePrecheck == .silentCancel)
  }

  @Test("Ready persist failure still reports storageFailed banner when ENOSPC retry fails (#5044)")
  func readyPersistFailureReportsStorageFailedBannerWhenEnospcRetryFails() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)

    let attemptID = UUID()
    let result = Self.makeSingleTrackResult(
      text: "Repeated ENOSPC failure", attemptID: attemptID, startMs: 100, endMs: 1_500, audioSeconds: 2.0,
      words: [("Repeated", 100, 500), ("ENOSPC", 550, 1_000), ("failure", 1_050, 1_500)])

    let readyAttempts = OSAllocatedUnfairLock(initialState: 0)
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      makeJob: { _ in LocalJob(resultFactory: { _ in result }) },
      writeRecord: { store, record in
        if record.state == .ready {
          readyAttempts.withLock { $0 += 1 }
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    defer { coordinator.prepareForTermination() }
    await coordinator.start(from: .history)
    _ = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    #expect(readyAttempts.withLock { $0 } == 2)
    #expect(coordinator.notice == .storageFailed)
  }

  @Test(
    "Launch recovery preserves un-replayed meeting timing journals when another meeting settles first (#5044)"
  )
  func launchRecoveryPreservesUnreplayedMeetingJournalAcrossOtherSettlement() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let timingOps = TranscriptTimingStore.Operations(transcriptDirectory: sandbox.transcriptsURL)

    let meetingA = UUID()
    let rowAID = UUID()
    let attemptA1 = UUID()
    let attemptA2 = UUID()

    let meetingB = UUID()
    let rowBID = UUID()
    let attemptB1 = UUID()
    let attemptB2 = UUID()

    let meetingC = UUID()
    let rowCID = UUID()
    let attemptC1 = UUID()
    let attemptC2 = UUID()

    func makeRecord(meetingID: UUID, rowID: UUID, generation: UUID, createdAt: Date) -> MeetingRecord {
      var record = MeetingRecord(
        id: meetingID, transcriptID: rowID, title: "Meeting", createdAt: createdAt,
        engine: .parakeet, trackStatus: [.microphone: .captured, .callSound: .off])
      record.state = .ready
      record.commitAttempt(
        MeetingResolvedAttempt(
          attemptID: generation, requestedEngine: .parakeet, resolvedEngine: .parakeet,
          effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
      record.speakerOutcomes = [.microphone: .single]
      return record
    }

    func makeSidecar(text: String, attemptID: UUID, words: [(String, Int, Int)]) -> TranscriptTimingSidecar {
      var spans: [TranscriptTimingSidecar.Span] = []
      var cursor = 0
      for (word, sMs, eMs) in words {
        let ns = (text as NSString).range(
          of: word, range: NSRange(location: cursor, length: text.utf16.count - cursor))
        precondition(ns.location != NSNotFound)
        spans.append(
          Self.span(ns.location..<ns.location + ns.length, sMs, eMs))
        cursor = ns.location + ns.length
      }
      return Self.makeSidecar(text, attemptID: attemptID, endMs: words.last?.2 ?? 2_000, spans)
    }

    let textA1 = "Alpha first generation"
    let textA2 = "Alpha replacement generation"
    let rowA1 = Transcript(
      id: rowAID, text: textA1, language: "en", processedText: textA1,
      turns: [Turn(id: "a1", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<textA1.utf16.count)],
      meetingID: meetingA, meetingTranscriptAttemptID: attemptA1)
    let rowA2 = Transcript(
      id: rowAID, text: textA2, language: "en", processedText: textA2,
      turns: [Turn(id: "a2", speakerId: "mic:you", startMs: 0, endMs: 1_800, originalTextRange: 0..<textA2.utf16.count)],
      meetingID: meetingA, meetingTranscriptAttemptID: attemptA2)
    let sidecarA2 = makeSidecar(
      text: textA2, attemptID: attemptA2,
      words: [("Alpha", 0, 500), ("replacement", 600, 1_100), ("generation", 1_200, 1_800)])

    let textB1 = "Bravo old generation"
    let textB2 = "Bravo journaled generation"
    let rowB1 = Transcript(
      id: rowBID, text: textB1, language: "en", processedText: textB1,
      turns: [Turn(id: "b1", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<textB1.utf16.count)],
      meetingID: meetingB, meetingTranscriptAttemptID: attemptB1)
    let rowB2 = Transcript(
      id: rowBID, text: textB2, language: "en", processedText: textB2,
      turns: [Turn(id: "b2", speakerId: "mic:you", startMs: 0, endMs: 2_100, originalTextRange: 0..<textB2.utf16.count)],
      meetingID: meetingB, meetingTranscriptAttemptID: attemptB2)
    // Meeting B's ONLY timing copy is in `.timing-recovery` (companion omitted in receipt).
    let sidecarB2 = makeSidecar(
      text: textB2, attemptID: attemptB2,
      words: [("Bravo", 0, 600), ("journaled", 700, 1_300), ("generation", 1_400, 2_100)])

    let textC1 = "Charlie committed generation"
    let textC2 = "Charlie rejected candidate"
    let rowC1 = Transcript(
      id: rowCID, text: textC1, language: "en", processedText: textC1,
      turns: [Turn(id: "c1", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<textC1.utf16.count)],
      meetingID: meetingC, meetingTranscriptAttemptID: attemptC1)
    let rowC2 = Transcript(
      id: rowCID, text: textC2, language: "en", processedText: textC2,
      turns: [Turn(id: "c2", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<textC2.utf16.count)],
      meetingID: meetingC, meetingTranscriptAttemptID: attemptC2)
    let sidecarC2 = makeSidecar(
      text: textC2, attemptID: attemptC2,
      words: [("Charlie", 0, 500), ("rejected", 600, 1_000), ("candidate", 1_100, 1_500)])

    try transcriptStore.save(rowA1)
    try transcriptStore.save(rowB1)
    try transcriptStore.save(rowC1)

    let now = Date()
    // Ensure Meeting A replays before Meeting B (createdAt older -> published first or list order).
    try meetingStore.create(makeRecord(meetingID: meetingA, rowID: rowAID, generation: attemptA2, createdAt: now))
    try meetingStore.create(makeRecord(meetingID: meetingB, rowID: rowBID, generation: attemptB2, createdAt: now.addingTimeInterval(-60)))
    try meetingStore.create(makeRecord(meetingID: meetingC, rowID: rowCID, generation: attemptC1, createdAt: now.addingTimeInterval(-120)))

    try meetingStore.saveTranscriptReplacement(
      MeetingTranscriptReplacement(
        meetingID: meetingA,
        previous: .init(generation: attemptA1, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
        previousRow: rowA1,
        candidate: .init(generation: attemptA2, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
        candidateRow: rowA2,
        candidateTimingSidecar: sidecarA2))
    try meetingStore.saveTranscriptReplacement(
      MeetingTranscriptReplacement(
        meetingID: meetingB,
        previous: .init(generation: attemptB1, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
        previousRow: rowB1,
        candidate: .init(generation: attemptB2, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
        candidateRow: rowB2,
        candidateTimingSidecar: nil,
        candidateTimingOmitted: true))
    try meetingStore.saveTranscriptReplacement(
      MeetingTranscriptReplacement(
        meetingID: meetingC,
        previous: .init(generation: attemptC1, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
        previousRow: rowC1,
        candidate: .init(generation: attemptC2, echoTurnIDs: [], speakerOutcomes: [.microphone: .single]),
        candidateRow: rowC2,
        candidateTimingSidecar: sidecarC2))

    try timingOps.savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: rowBID, expectedAttemptID: attemptB2, sidecar: sidecarB2, meetingID: meetingB))
    try timingOps.savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: rowCID, expectedAttemptID: attemptC2, sidecar: sidecarC2, meetingID: meetingC))

    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let coordinatorsBox = OSAllocatedUnfairLock<MeetingCoordinator?>(initialState: nil)
    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      wirePendingJournal: true,
      makeJob: { _ in LocalJob(resultFactory: { _ in Self.buildMeetingResult() }) })
    let coordinator = MeetingCoordinator(dependencies: deps)
    coordinatorsBox.withLock { $0 = coordinator }
    defer { coordinator.prepareForTermination() }
    transcripts.isMeetingTimingJournalProtected = { [weak coordinator] meetingID, rowID, attemptID in
      coordinator?.isTimingJournalProtected(meetingID: meetingID, rowID: rowID, attemptID: attemptID)
        ?? true
    }

    coordinator.launch()
    await coordinator.waitForLaunchRecoveryForTesting()
    await transcripts.waitForStartupTimingRecoveryForTesting()

    // Meeting A settled first; Meeting B's pending journal must NOT have been deleted as stale,
    // so Meeting B's replay restores both its candidate text and original timing sidecar.
    let publishedB = try #require(transcripts.currentRow(id: rowBID))
    #expect(publishedB.meetingTranscriptGeneration == attemptB2)
    if case .loaded(let loadedB, _, _) = timingOps.loadValidated(for: publishedB) {
      #expect(loadedB == sidecarB2)
    } else {
      Issue.record("Expected Meeting B's timing sidecar to survive Meeting A's settlement")
    }
    #expect(timingOps.loadPendingTimingRecords().contains { $0.rowID == rowBID } == false)

    // Meeting C's uncommitted receipt was rejected: its rejected candidate journal was discarded.
    #expect(timingOps.loadPendingTimingRecords().contains { $0.rowID == rowCID } == false)
  }

  @Test(
    "Unreadable .timing-recovery journal keeps startup recovery incomplete and retries once readable (#5044)"
  )
  func unreadablePendingJournalKeepsRecoveryIncompleteUntilRestored() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let timingOps = TranscriptTimingStore.Operations(transcriptDirectory: sandbox.transcriptsURL)

    let attemptID = UUID()
    let raw = "Recover timing after unreadable journal"
    let row = Transcript(
      text: raw, language: "en", importedFileName: "retry.wav", processedText: raw,
      importAttemptID: attemptID)
    let sidecar = Self.makeSidecar(raw, attemptID: attemptID, endMs: 2_500, [
        Self.span(0..<raw.utf16.count, 0, 2_200)
      ])
    try store.save(row)
    try timingOps.savePendingTiming(
      TranscriptTimingStore.PendingTimingRecord(
        rowID: row.id, expectedAttemptID: attemptID, sidecar: sidecar))

    let journalURL = TranscriptTimingStore.pendingTimingURL(
      for: row.id, expectedAttemptID: attemptID, in: sandbox.transcriptsURL)
    #expect(Darwin.chmod(journalURL.path, 0o000) == 0)
    defer { _ = Darwin.chmod(journalURL.path, 0o600) }

    let coordinator = TranscriptCoordinator(store: store)
    await coordinator.waitForStartupTimingRecoveryForTesting()
    #expect(coordinator.hasPendingTimingSettlement(for: row.id))
    #expect(TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcriptsURL) == .absent)

    #expect(Darwin.chmod(journalURL.path, 0o600) == 0)
    await coordinator.retryPendingTimingSettlements(for: row.id)

    #expect(coordinator.hasPendingTimingSettlement(for: row.id) == false)
    if case .loaded(let settled, _, _) = timingOps.loadValidated(for: row) {
      #expect(settled == sidecar)
    } else {
      Issue.record("Expected pending timing journal to settle once journal readability returned")
    }
  }

  @Test(
    "commitImportedReplacement revalidates row under shared root lock after writing pending timing journal (#5044)"
  )
  func commitImportedReplacementRevalidatesUnderRootLockAgainstConcurrentCopy() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let copyAStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let copyBStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let copyACoords = TranscriptCoordinator(store: copyAStore)
    await copyACoords.waitForStartupTimingRecoveryForTesting()

    let attempt1 = UUID()
    let raw1 = "Initial shared transcript."
    let row1 = Transcript(
      text: raw1, duration: 2, backendType: .parakeet, importedFileName: "shared-race.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:ff", importAttemptID: attempt1)
    let sidecar1 = Self.makeSidecar(raw1, attemptID: attempt1, endMs: 2_000, [
      Self.span(0..<raw1.utf16.count, 100, 1_500)
    ])
    try await copyACoords.saveAndShow(row1, timingSidecar: sidecar1)

    let ticket = try #require(await copyACoords.beginImportedReplacement(for: row1.id))
    let rawA = "Copy A stale replacement."
    let replacementA = Transcript(
      text: rawA, duration: 3, backendType: .whisper, importedFileName: "shared-race.wav",
      importAttemptID: ticket.attemptID)
    let sidecarA = Self.makeSidecar(rawA, attemptID: ticket.attemptID, endMs: 3_000, [
      Self.span(0..<rawA.utf16.count, 100, 2_200, provenance: .segment)
    ])

    let externalAttempt = UUID()
    let rawB = "Copy B concurrent replacement."
    let concurrentRowB = Transcript(
      id: row1.id, text: rawB, duration: 4, backendType: .parakeet,
      importedFileName: "shared-race.wav", processedText: rawB, sourceBookmark: Data([1]),
      sourceFingerprint: "v1:10:1000:ff", importAttemptID: externalAttempt)
    let sidecarB = Self.makeSidecar(rawB, attemptID: externalAttempt, endMs: 4_000, [
      Self.span(0..<rawB.utf16.count, 100, 3_500)
    ])
    let copyBOps = copyBStore.operations()
    let copyBTimingOps = copyBStore.timingOperations()
    let copyBReadRow = copyBStore.rowReader()
    let injectedExternalEdit = OSAllocatedUnfairLock(initialState: false)
    copyACoords.transactionExecutorForTesting.pendingTimingDidSaveForTesting = {
      guard injectedExternalEdit.withLock({ wasSet -> Bool in
        if wasSet { return false }
        wasSet = true
        return true
      }) else { return }
      try? copyBOps.save(concurrentRowB)
      _ = try? copyBTimingOps.settle(
        sidecarB, forRowID: row1.id, expectedAttemptID: externalAttempt, durable: true)
    }

    let committed = try await copyACoords.commitImportedReplacement(
      replacementA, timingSidecar: sidecarA, ticket: ticket)
    #expect(committed == false)

    let timingOps = TranscriptTimingStore.Operations(transcriptDirectory: sandbox.transcriptsURL)
    let diskRow = try #require(try copyBReadRow(row1.id))
    #expect(diskRow.importAttemptID == externalAttempt)
    #expect(diskRow.text == rawB)
    if case .loaded(let settledSidecar, _, _) = timingOps.loadValidated(for: diskRow) {
      #expect(settledSidecar == sidecarB)
    } else {
      Issue.record("Expected concurrent Copy B sidecar to survive Copy A refused replacement")
    }
    let staleJournalURL = TranscriptTimingStore.pendingTimingURL(
      for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL)
    let staleLockURL = TranscriptTimingStore.inFlightLockURL(
      for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL)
    #expect(FileManager.default.fileExists(atPath: staleJournalURL.path) == false)
    #expect(FileManager.default.fileExists(atPath: staleLockURL.path) == false)
  }

  @Test(
    "saveHistoryTranscriptSubtitles shows retry message when History changes during failing prepare (#5044)"
  )
  func saveHistoryTranscriptSubtitlesSurfacesRetryMessageWhenRowChangesBeforeFailurePrecheck()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let attemptID = UUID()
    let raw = "Initial untimed import text."
    let row = Transcript(
      text: raw, language: "en", importedFileName: "retry-msg.wav", processedText: raw,
      importAttemptID: attemptID)
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords = TranscriptCoordinator(store: store)
    try await coords.saveAndShow(row, timingSidecar: nil)

    // 1. Concurrent modification while prepare fails surfaces `.retryMessage`.
    var changedError: String?
    var openedPanel = false
    let t1 = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: row.id, defaultName: "retry-msg", mode: .cleaned, format: .srt,
      capabilities: .unavailable, transcripts: coords,
      prepareOverride: { currentRow, sidecar, mode in
        try? await coords.saveAndShow(
          currentRow.renamed(to: "Renamed mid-prepare"), timingSidecar: sidecar)
        return SubtitleExporter.prepareImport(currentRow, sidecar: sidecar, mode: mode)
      },
      chooseSaveURL: { _ in
        openedPanel = true
        return nil
      },
      onError: { changedError = $0 })
    await t1?.value
    #expect(openedPanel == false)
    #expect(changedError != nil)
    #expect(changedError != SubtitleUnavailableReason.missingOrInvalidTiming.userFacingMessage)

    // 2. Unreadable transcript directory while prepare fails surfaces `.retryMessage` (never silent).
    let unreadableRow = Transcript(
      text: raw, language: "en", importedFileName: "unreadable-proof.wav", processedText: raw,
      importAttemptID: attemptID)
    try await coords.saveAndShow(unreadableRow, timingSidecar: nil)
    let transcriptsPath = sandbox.transcriptsURL.path
    var unreadableError: String?
    let t2 = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: unreadableRow.id, defaultName: "unreadable-proof", mode: .cleaned, format: .srt,
      capabilities: .unavailable, transcripts: coords,
      prepareOverride: { currentRow, sidecar, mode in
        _ = Darwin.chmod(transcriptsPath, 0o000)
        return SubtitleExporter.prepareImport(currentRow, sidecar: sidecar, mode: mode)
      },
      chooseSaveURL: { _ in nil },
      onError: { unreadableError = $0 })
    defer { _ = Darwin.chmod(transcriptsPath, 0o700) }
    await t2?.value
    _ = Darwin.chmod(transcriptsPath, 0o700)
    #expect(unreadableError != nil)
    #expect(unreadableError != SubtitleUnavailableReason.missingOrInvalidTiming.userFacingMessage)

    // 3. Concurrent deletion stays silent (`.silentCancel`).
    let storeOps = store.operations()
    var deletedError: String?
    let t3 = HistoryDelivery.saveHistoryTranscriptSubtitles(
      rowID: row.id, defaultName: "retry-msg", mode: .cleaned, format: .srt,
      capabilities: .unavailable, transcripts: coords,
      prepareOverride: { currentRow, sidecar, mode in
        _ = try? storeOps.remove(id: currentRow.id)
        return SubtitleExporter.prepareImport(currentRow, sidecar: sidecar, mode: mode)
      },
      chooseSaveURL: { _ in nil },
      onError: { deletedError = $0 })
    await t3?.value
    #expect(deletedError == nil)
  }

  @Test(
    "stageAndPublishSubtitle rejects same-size mtime-preserved in-place edits via ctime (#5044)"
  )
  func stageAndPublishSubtitleDetectsSameSizeMtimePreservedEditViaCtime() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let dest = sandbox.root.appendingPathComponent("same-size.srt")
    try Data("1111".utf8).write(to: dest)

    let approvedStamp = try #require(HistoryDelivery.SubtitleDestinationStamp.read(dest))

    // Overwrite the exact byte length in place, then restore exact original mtime so size and
    // mtime stay equal while `ctime` advances.
    let handle = try FileHandle(forUpdating: dest)
    try handle.seek(toOffset: 0)
    try handle.write(contentsOf: Data("2222".utf8))
    try handle.synchronize()
    try handle.close()
    var times: [timespec] = [
      timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
      timespec(tv_sec: approvedStamp.mtimeSec, tv_nsec: approvedStamp.mtimeNsec),
    ]
    #expect(
      dest.withUnsafeFileSystemRepresentation { pathPtr in
        guard let pathPtr else { return -1 }
        return Darwin.utimensat(AT_FDCWD, pathPtr, &times, 0)
      } == 0)
    // Wait until a distinct metadata change guarantees ctime != approvedStamp if same nanosecond;
    // `utimensat` itself already updates st_ctimespec on APFS.
    #expect(HistoryDelivery.SubtitleDestinationStamp.read(dest) != approvedStamp)

    let raw = "Hello"
    let sidecar = Self.makeSidecar(raw, attemptID: nil, endMs: 1_500, [Self.span(0..<5, 0, 1_000)])
    let outcome = await HistoryDelivery.stageAndPublishSubtitle(
      destination: dest, approvedStamp: approvedStamp,
      build: {
        SubtitleExporter.exportDocument(
          rawText: raw, cleanedText: raw, turns: nil, speakerNames: [:], language: "en",
          sidecar: sidecar, mode: .cleaned, format: .srt, includeSpeakerNames: false)
      },
      checkPublish: { .allow })
    guard case .failedMessage = outcome else {
      Issue.record("Expected same-size mtime-preserved in-place edit to refuse replacement")
      return
    }
    #expect(try String(contentsOf: dest, encoding: .utf8) == "2222")
  }

  @Test(
    "Cancel during replaceIfUnchanged rereading refuses before disk write and cleans pending journal (#5044)"
  )
  func cancelDuringReplaceIfUnchangedRefusesBeforeDiskWrite() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let coords = TranscriptCoordinator(store: store)
    await coords.waitForStartupTimingRecoveryForTesting()

    let attempt1 = UUID()
    let raw1 = "Original row before late cancel."
    let row1 = Transcript(
      text: raw1, duration: 2, backendType: .parakeet, importedFileName: "late-cancel.wav",
      sourceBookmark: Data([1]), sourceFingerprint: "v1:10:1000:ee", importAttemptID: attempt1)
    let sidecar1 = Self.makeSidecar(raw1, attemptID: attempt1, endMs: 2_000, [
      Self.span(0..<raw1.utf16.count, 100, 1_500)
    ])
    try await coords.saveAndShow(row1, timingSidecar: sidecar1)

    let ticket = try #require(await coords.beginImportedReplacement(for: row1.id))
    let raw2 = "Cancelled replacement must not land."
    let rep = Transcript(
      text: raw2, duration: 3, backendType: .whisper, importedFileName: "late-cancel.wav",
      importAttemptID: ticket.attemptID)
    let sidecar2 = Self.makeSidecar(raw2, attemptID: ticket.attemptID, endMs: 3_000, [
      Self.span(0..<raw2.utf16.count, 100, 2_400, provenance: .segment)
    ])

    let didInvalidate = OSAllocatedUnfairLock(initialState: false)
    let rowID = row1.id
    coords.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = {
      let shouldInvalidate = didInvalidate.withLock { flag -> Bool in
        if flag { return false }
        flag = true
        return true
      }
      guard shouldInvalidate else { return }
      DispatchQueue.main.sync {
        MainActor.assumeIsolated { coords.invalidateImportedReplacement(for: rowID) }
      }
    }
    defer { coords.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = nil }

    let committed = try await coords.commitImportedReplacement(
      rep, timingSidecar: sidecar2, ticket: ticket)
    #expect(committed == false)

    let diskRow = try #require(try store.rowReader()(row1.id))
    #expect(diskRow.text == raw1)
    #expect(diskRow.importAttemptID == attempt1)
    let pendingJournal = TranscriptTimingStore.pendingTimingURL(
      for: row1.id, expectedAttemptID: ticket.attemptID, in: sandbox.transcriptsURL)
    #expect(FileManager.default.fileExists(atPath: pendingJournal.path) == false)
  }

  @Test(
    "Re-transcribe ready ENOSPC reclaims duplicate previous-attempt timing journal while preserving original companion (#5044)"
  )
  func meetingRetranscriptionEnospcReclaimsDuplicatePreviousTimingKeepingOriginalCopy()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    let pass1Attempt = UUID()
    let pass2Attempt = UUID()
    let piece1 = MeetingTrackPiece(
      text: "First pass words", startMs: 100, endMs: 1_000,
      words: [
        ASRWordTiming(word: "First", range: 0..<5, startMs: 100, endMs: 400),
        ASRWordTiming(word: "pass", range: 6..<10, startMs: 450, endMs: 700),
        ASRWordTiming(word: "words", range: 11..<16, startMs: 750, endMs: 1_000),
      ])
    let piece2 = MeetingTrackPiece(
      text: "Second pass words", startMs: 100, endMs: 1_000,
      words: [
        ASRWordTiming(word: "Second", range: 0..<6, startMs: 100, endMs: 400),
        ASRWordTiming(word: "pass", range: 7..<11, startMs: 450, endMs: 700),
        ASRWordTiming(word: "words", range: 12..<17, startMs: 750, endMs: 1_000),
      ])

    var useSecondPass = false
    var failTimingSettle = true
    let failPass2Companions = OSAllocatedUnfairLock(initialState: false)
    let failFirstReadySave = OSAllocatedUnfairLock(initialState: false)
    let sawOriginalCompanionAtRetry = OSAllocatedUnfairLock(initialState: false)
    let discardedAttempts = OSAllocatedUnfairLock<[UUID?]>(initialState: [])

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      durableRows: durableRows,
      wirePendingJournal: true,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let activeAttempt = useSecondPass ? pass2Attempt : pass1Attempt
          let comp = MeetingTranscriptComposer.compose(
            tracks: [
              MeetingTrackInput(
                kind: .microphone, pieces: [useSecondPass ? piece2 : piece1], speakerSegments: [])
            ],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: comp, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 1.5,
            resolved: MeetingResolvedAttempt(
              attemptID: activeAttempt, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      },
      resolveEngine: { attempt in
        MeetingEngineResolution(
          engine: attempt.requestedEngine, effectiveLanguage: attempt.requestedEffectiveLanguage)
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        struct TimingSettleBlocked: Error {}
        if failTimingSettle || expectedAttempt == pass1Attempt { throw TimingSettleBlocked() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      discardPendingTranscriptTiming: { rowID, expectedAttempt in
        discardedAttempts.withLock { $0.append(expectedAttempt) }
        await transcripts.discardPendingTimingJournal(
          forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      writeCommitTiming: { store, timing in
        if failPass2Companions.withLock({ $0 }) {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.saveTranscriptReplacementTiming(timing)
      },
      writeCommitPreviousTiming: { store, timing in
        if failPass2Companions.withLock({ $0 }) {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.saveTranscriptReplacementPreviousTiming(timing)
      },
      writeRecord: { store, record in
        if record.state == .ready,
          failFirstReadySave.withLock({ pending -> Bool in
            guard pending else { return false }
            pending = false
            return true
          })
        {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        if record.state == .ready && record.committedTranscriptGeneration == pass2Attempt {
          let exists = FileManager.default.fileExists(
            atPath: store.transcriptReplacementTimingURL(for: record.id).path)
          sawOriginalCompanionAtRetry.withLock { $0 = exists }
        }
        try store.save(record)
      })
    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    let primaryCompanionURL = meetingStore.transcriptReplacementTimingURL(for: meetingID)
    #expect(FileManager.default.fileExists(atPath: primaryCompanionURL.path))
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))

    useSecondPass = true
    failTimingSettle = false
    failPass2Companions.withLock { $0 = true }
    failFirstReadySave.withLock { $0 = true }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    let discarded = Set(discardedAttempts.withLock { $0 }.compactMap { $0 })
    #expect(discarded.contains(pass2Attempt))
    #expect(discarded.contains(pass1Attempt))
    #expect(sawOriginalCompanionAtRetry.withLock { $0 })
    #expect(coordinator.record(id: meetingID)?.state == .ready)
    #expect(coordinator.record(id: meetingID)?.committedTranscriptGeneration == pass2Attempt)
    coordinator.prepareForTermination()
  }

  @Test("Parakeet meeting checkpoint piece round-trip preserves pause clamping and measured ends (#5044)")
  func parakeetMeetingCheckpointRoundTripPreservesPauseClamping() throws {
    let raw = "Hello there."
    let words = [
      ASRWordTiming(
        word: "Hello", range: 0..<5, startMs: 0, endMs: 3_200, endEstimatedFromNextOnset: true),
      ASRWordTiming(word: "there.", range: 6..<12, startMs: 3_250, endMs: 3_600),
    ]
    let asr = ASRResult(
      text: raw, language: "en", duration: 4.0, processingTime: 0.1, backendType: .parakeet,
      wordTimings: words)
    let rawPiece = MeetingTranscriptionJob.wholeRunPiece(result: asr, startMs: 0, endMs: 4_000)
    let stored = MeetingProcessingCheckpoint.Piece(
      startSample: 0, endSample: 64_000, forcedCut: false, text: rawPiece.text,
      words: rawPiece.words.map {
        .init(
          word: $0.word, lower: $0.range.lowerBound, upper: $0.range.upperBound,
          startMs: $0.startMs, endMs: $0.endMs,
          endEstimatedFromNextOnset: $0.endEstimatedFromNextOnset,
          estimatedEndAnchorStartMs: $0.estimatedEndAnchorStartMs)
      },
      segments: MeetingTranscriptionJob.storedSegments(rawPiece),
      speechPreparation: rawPiece.speechPreparation,
      wordEndsEstimatedFromNextOnset: rawPiece.wordEndsEstimatedFromNextOnset == true ? true : nil)
    let data = try JSONEncoder().encode(stored)
    let decoded = try JSONDecoder().decode(MeetingProcessingCheckpoint.Piece.self, from: data)
    let restored = try #require(MeetingTranscriptionJob.trackPiece(decoded))
    let comp = MeetingTranscriptComposer.compose(
      tracks: [MeetingTrackInput(kind: .microphone, pieces: [restored], speakerSegments: [])],
      hidesEcho: false)
    let attemptID = UUID()
    let sidecar = try #require(comp.timingSidecar).withAttemptID(attemptID)
    let transcript = Transcript(
      text: comp.text, language: "en", speakerNames: comp.speakerNames, turns: comp.turns,
      meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let srt = try SubtitleExporter.exportMeeting(
      transcript, visibleTurnIDs: Set(comp.turns.map(\.id)), sidecar: sidecar, format: .srt,
      includeSpeakerNames: false
    ).get()
    #expect(srt.cues.count == 2)
    #expect(srt.cues[0].endMs == 1_000)
    #expect(srt.cues[1].startMs >= 2_500)

    let measuredAsr = ASRResult(
      text: raw, language: "en", duration: 4.0, processingTime: 0.1, backendType: .parakeet,
      wordTimings: [
        ASRWordTiming(word: "Hello", range: 0..<5, startMs: 0, endMs: 1_100),
        ASRWordTiming(word: "there.", range: 6..<12, startMs: 1_150, endMs: 1_600),
      ])
    let measuredPiece = MeetingTranscriptionJob.wholeRunPiece(
      result: measuredAsr, startMs: 0, endMs: 4_000)
    let measuredComp = MeetingTranscriptComposer.compose(
      tracks: [MeetingTrackInput(kind: .microphone, pieces: [measuredPiece], speakerSegments: [])],
      hidesEcho: false)
    let measuredSidecar = try #require(measuredComp.timingSidecar).withAttemptID(attemptID)
    let measuredTranscript = Transcript(
      text: measuredComp.text, language: "en", speakerNames: measuredComp.speakerNames,
      turns: measuredComp.turns, meetingID: UUID(), meetingTranscriptAttemptID: attemptID)
    let measuredSrt = try SubtitleExporter.exportMeeting(
      measuredTranscript, visibleTurnIDs: Set(measuredComp.turns.map(\.id)),
      sidecar: measuredSidecar, format: .srt, includeSpeakerNames: false
    ).get()
    let firstCue = try #require(measuredSrt.cues.first)
    #expect(firstCue.endMs >= 1_100)
  }

  @Test(
    "Re-transcribe keeps sole primary companion timing intact when both previous backup and journal fail (#5044)"
  )
  func meetingRetranscriptionKeepsPrimaryCompanionWhenPreviousBackupAndJournalFail()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    let pass1Attempt = UUID()
    let pass2Attempt = UUID()
    let piece1 = MeetingTrackPiece(
      text: "First pass words", startMs: 100, endMs: 1_000,
      words: [
        ASRWordTiming(word: "First", range: 0..<5, startMs: 100, endMs: 400),
        ASRWordTiming(word: "pass", range: 6..<10, startMs: 450, endMs: 700),
        ASRWordTiming(word: "words", range: 11..<16, startMs: 750, endMs: 1_000),
      ])
    let piece2 = MeetingTrackPiece(
      text: "Second pass words", startMs: 100, endMs: 1_000,
      words: [
        ASRWordTiming(word: "Second", range: 0..<6, startMs: 100, endMs: 400),
        ASRWordTiming(word: "pass", range: 7..<11, startMs: 450, endMs: 700),
        ASRWordTiming(word: "words", range: 12..<17, startMs: 750, endMs: 1_000),
      ])

    var useSecondPass = false
    let dropPreviousJournalAndBlockCommit = OSAllocatedUnfairLock(initialState: false)
    let overwrotePrimaryDuringPass2 = OSAllocatedUnfairLock(initialState: false)
    let journaledCandidateAttempts = OSAllocatedUnfairLock<[UUID]>(initialState: [])

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      durableRows: durableRows,
      wirePendingJournal: true,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let activeAttempt = useSecondPass ? pass2Attempt : pass1Attempt
          let comp = MeetingTranscriptComposer.compose(
            tracks: [
              MeetingTrackInput(
                kind: .microphone, pieces: [useSecondPass ? piece2 : piece1], speakerSegments: [])
            ],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: comp, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 1.5,
            resolved: MeetingResolvedAttempt(
              attemptID: activeAttempt, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      },
      resolveEngine: { attempt in
        MeetingEngineResolution(
          engine: attempt.requestedEngine, effectiveLanguage: attempt.requestedEffectiveLanguage)
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        struct TimingSettleBlocked: Error {}
        if expectedAttempt == pass1Attempt { throw TimingSettleBlocked() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      savePendingTranscriptTiming: { meetingID, rowID, expectedAttempt, sidecar in
        if dropPreviousJournalAndBlockCommit.withLock({ $0 }), expectedAttempt == pass1Attempt {
          return
        }
        if dropPreviousJournalAndBlockCommit.withLock({ $0 }), let expectedAttempt {
          journaledCandidateAttempts.withLock { $0.append(expectedAttempt) }
        }
        await transcripts.journalPendingTiming(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt, meetingID: meetingID,
          holdInFlightLock: true)
      },
      writeCommitTiming: { store, timing in
        if dropPreviousJournalAndBlockCommit.withLock({ $0 }) {
          overwrotePrimaryDuringPass2.withLock { $0 = true }
        }
        try store.saveTranscriptReplacementTiming(timing)
      },
      writeCommitPreviousTiming: { store, timing in
        if dropPreviousJournalAndBlockCommit.withLock({ $0 }) {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.saveTranscriptReplacementPreviousTiming(timing)
      },
      writeRecord: { store, record in
        if dropPreviousJournalAndBlockCommit.withLock({ $0 }),
          record.state == .ready,
          record.committedTranscriptGeneration == pass2Attempt
        {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()

    // Ensure the primary companion file is the ONLY copy of pass1Attempt timing on disk.
    let primaryCompanion = try #require(
      meetingStore.loadTranscriptReplacementTiming(meeting: meetingID))
    #expect(primaryCompanion.timing(forGeneration: pass1Attempt) != nil)
    if let transcriptID = coordinator.record(id: meetingID)?.transcriptID {
      await transcripts.discardPendingTimingJournal(
        forRowID: transcriptID, expectedAttemptID: pass1Attempt)
    }

    useSecondPass = true
    dropPreviousJournalAndBlockCommit.withLock { $0 = true }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    #expect(overwrotePrimaryDuringPass2.withLock { $0 } == false)
    let retainedCompanion = try #require(
      meetingStore.loadTranscriptReplacementTiming(meeting: meetingID))
    #expect(retainedCompanion.timing(forGeneration: pass1Attempt) != nil)
    #expect(journaledCandidateAttempts.withLock { $0 }.contains(pass2Attempt))
    coordinator.prepareForTermination()
  }

  private static func waitForSemaphore(
    _ semaphore: DispatchSemaphore, seconds: Int = 5
  ) async -> Bool {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        continuation.resume(
          returning: semaphore.wait(timeout: .now() + .seconds(seconds)) == .success)
      }
    }
  }

  @Test(
    "Concurrent renameTitle and commitImportedReplacement across two coordinators preserve both fields (#5044)"
  )
  func renameTitleAndImportedRetranscriptionPreserveEachOthersFieldsAcrossTwoStores() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let storeA = TranscriptStore(directory: sandbox.transcriptsURL)
    let storeB = TranscriptStore(directory: sandbox.transcriptsURL)
    let coordA = TranscriptCoordinator(store: storeA)
    let coordB = TranscriptCoordinator(store: storeB)
    let initialAttempt = UUID()
    let row = Transcript(
      text: "Original text.", duration: 2, backendType: .parakeet,
      importedFileName: "race.wav", importAttemptID: initialAttempt)
    try await coordA.saveAndShow(row)
    coordB.append(row)

    let ticket = try #require(await coordA.beginImportedReplacement(for: row.id))
    let allowRenameWrite = DispatchSemaphore(value: 0)
    let renameWriteTimedOut = OSAllocatedUnfairLock(initialState: false)
    let executorB = coordB.transactionExecutorForTesting
    executorB.ordinaryWriteWillStartForTesting = {
      if allowRenameWrite.wait(timeout: .now() + .seconds(5)) != .success {
        renameWriteTimedOut.withLock { $0 = true }
      }
    }
    defer {
      executorB.ordinaryWriteWillStartForTesting = nil
      allowRenameWrite.signal()
    }

    let replaceTask = Task {
      try await coordA.commitImportedReplacement(
        Transcript(
          text: "Replaced text.", duration: 2, backendType: .whisper,
          importedFileName: "race.wav", importAttemptID: ticket.attemptID),
        timingSidecar: nil, ticket: ticket)
    }
    let renameTask = Task {
      await coordB.renameTitle(id: row.id, title: "Renamed Title")
    }
    let replaced = try await replaceTask.value
    #expect(replaced)
    allowRenameWrite.signal()
    let renamed = await renameTask.value
    #expect(renamed)
    #expect(renameWriteTimedOut.withLock { $0 } == false)

    let onDisk = try #require(try storeA.rowReader()(row.id))
    #expect(onDisk.text == "Replaced text.")
    #expect(onDisk.customTitle == "Renamed Title")
    #expect(onDisk.importAttemptID == ticket.attemptID)
  }

  @Test(
    "meetingSubtitlePublishPrecheck returns silentCancel as soon as Delete All marks live record before disk save (#5044)"
  )
  func saveMeetingSubtitlesCancelsWhenDeleteAllMarksLiveRecordBeforeDiskPersist() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])
    let enteredDeleteWrite = DispatchSemaphore(value: 0)
    let allowDeleteWrite = DispatchSemaphore(value: 0)
    let deleteWriteTimedOut = OSAllocatedUnfairLock(initialState: false)

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      durableRows: durableRows,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in Self.buildMeetingResult() })
      },
      writeRecord: { store, record in
        if record.deletionRequested {
          enteredDeleteWrite.signal()
          if allowDeleteWrite.wait(timeout: .now() + .seconds(5)) != .success {
            deleteWriteTimedOut.withLock { $0 = true }
          }
        }
        try store.save(record)
      })
    let coordinator = MeetingCoordinator(dependencies: deps)
    defer {
      allowDeleteWrite.signal()
      coordinator.prepareForTermination()
    }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    let readyRecord = try #require(coordinator.record(id: meetingID))
    let row = try #require(transcripts.currentRow(id: readyRecord.transcriptID))
    let versions = try transcriptStore.historyRowProofReader()(row.id)
    let timingProof = TranscriptTimingStore.fileProof(for: row.id, in: sandbox.transcriptsURL)

    let deleteTask = Task {
      defer { enteredDeleteWrite.signal() }
      await coordinator.deleteForHistoryDeleteAll(meetingIDs: [meetingID])
    }
    let reachedDeleteWrite = await Self.waitForSemaphore(enteredDeleteWrite)
    #expect(reachedDeleteWrite)
    #expect(coordinator.isDeletionRequested(for: meetingID))
    #expect((coordinator.record(id: meetingID)?.deletionRequested ?? false) == false)

    let precheck = HistoryDelivery.meetingSubtitlePublishPrecheck(
      meetingID: meetingID, row: row, visibleTurnIDs: Set(row.turns?.map(\.id) ?? []),
      versions: versions, timingProof: timingProof, meetings: coordinator, transcripts: transcripts)
    if case .silentCancel = precheck {
      // Expected silent cancellation while Delete All has marked live record in flight.
    } else {
      Issue.record("Expected silentCancel while Delete All has marked live record in flight")
    }
    allowDeleteWrite.signal()
    _ = await deleteTask.value
    #expect(deleteWriteTimedOut.withLock { $0 } == false)
  }

  @Test(
    "applyMeetingWordCorrections rechecks permission after digest waits and honors workerCanWrite before write (#5044)"
  )
  func applyMeetingWordCorrectionsRechecksCanWriteAfterDigestAndWorkerGuard() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: store)
    let gen = UUID()
    let row = Transcript(
      text: "Original text.", duration: 2, backendType: .parakeet,
      turns: [
        Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<14)
      ],
      meetingID: UUID(), meetingTranscriptAttemptID: gen)
    try await transcripts.saveAndShowDurably(row)

    var checks = 0
    let postDigestDenied = try await transcripts.applyMeetingWordCorrections(
      to: row, text: "Corrected text.",
      turns: [
        Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<15)
      ],
      canWrite: {
        checks += 1
        return checks <= 2
      })
    #expect(postDigestDenied == false)
    #expect(try store.rowReader()(row.id)?.text == "Original text.")

    let workerAllowed = OSAllocatedUnfairLock(initialState: true)
    let executor = transcripts.transactionExecutorForTesting
    executor.ordinaryWriteWillStartForTesting = {
      workerAllowed.withLock { $0 = false }
    }
    defer { executor.ordinaryWriteWillStartForTesting = nil }
    let workerDenied = try await transcripts.applyMeetingWordCorrections(
      to: row, text: "Corrected text.",
      turns: [
        Turn(id: "t0", speakerId: "mic:you", startMs: 0, endMs: 1_500, originalTextRange: 0..<15)
      ],
      canWrite: { true },
      workerCanWrite: { workerAllowed.withLock { $0 } })
    #expect(workerDenied == false)
    #expect(try store.rowReader()(row.id)?.text == "Original text.")
  }

  @Test(
    "saveAndShow throws when another store runs deleteAll after the timing journal lands (#5044)"
  )
  func saveAndShowThrowsWhenDeleteAllReplacesHistoryRootAfterJournalWrite() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let storeA = TranscriptStore(directory: sandbox.transcriptsURL)
    let storeB = TranscriptStore(directory: sandbox.transcriptsURL)
    let coordA = TranscriptCoordinator(store: storeA)

    let existing = Transcript(
      text: "Existing row.", duration: 1, backendType: .parakeet,
      importedFileName: "old.wav", importAttemptID: UUID())
    try await coordA.saveAndShow(existing)

    let attemptID = UUID()
    let freshRaw = "Timed import text."
    let freshImport = Transcript(
      text: freshRaw, duration: 2, backendType: .parakeet,
      importedFileName: "fresh.wav", importAttemptID: attemptID)
    let sidecar = Self.makeWordSidecar(
      text: freshRaw, attemptID: attemptID, words: [("Timed", 0, 500)])

    let didJournal = OSAllocatedUnfairLock(initialState: false)
    let journalPhaseDone = DispatchSemaphore(value: 0)
    let unblockWrite = DispatchSemaphore(value: 0)
    let writeWaitTimedOut = OSAllocatedUnfairLock(initialState: false)
    coordA.transactionExecutorForTesting.pendingTimingDidSaveForTesting = {
      didJournal.withLock { $0 = true }
      journalPhaseDone.signal()
    }
    coordA.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = {
      guard didJournal.withLock({ $0 }) else {
        journalPhaseDone.signal()
        return
      }
      if unblockWrite.wait(timeout: .now() + .seconds(5)) != .success {
        writeWaitTimedOut.withLock { $0 = true }
      }
    }
    defer {
      unblockWrite.signal()
      journalPhaseDone.signal()
      coordA.transactionExecutorForTesting.pendingTimingDidSaveForTesting = nil
      coordA.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = nil
    }

    let saveTask = Task {
      defer { journalPhaseDone.signal() }
      try await coordA.saveAndShow(freshImport, timingSidecar: sidecar)
    }
    let phaseSignaled = await Self.waitForSemaphore(journalPhaseDone)
    #expect(phaseSignaled)
    let wroteJournal = didJournal.withLock { $0 }
    #expect(wroteJournal)
    if wroteJournal {
      try storeB.deleteAll()
    }
    unblockWrite.signal()

    var threwError = false
    do {
      try await saveTask.value
    } catch {
      threwError = true
    }
    #expect(threwError)
    #expect(writeWaitTimedOut.withLock { $0 } == false)
    #expect(try storeB.rowReader()(freshImport.id) == nil)
    #expect(coordA.currentRow(id: freshImport.id) == nil)
  }

  @Test("Raw import and History edits save when lock parent is read-only and reject stale root (#5044)")
  func rawImportSavesWhenLockParentIsReadOnlyAndRejectsChangedRoot() async throws {
    let sandbox = try Sandbox()
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let lockURL = TranscriptStore.sharedRootLockURL(besides: sandbox.transcriptsURL)
    let lockParent = sandbox.transcriptsURL.deletingLastPathComponent()
    let initialIdentity = try #require(store.timingOperations().directoryIdentity())
    _ = try? FileManager.default.removeItem(at: lockURL)
    #expect(Darwin.chmod(lockParent.path, 0o555) == 0)
    defer {
      _ = Darwin.chmod(lockParent.path, 0o755)
      sandbox.cleanup()
    }

    let transcripts = TranscriptCoordinator(store: store)
    let rawImport = Transcript(
      text: "Raw import stays saveable without root lock.", duration: 1, backendType: .whisper,
      importedFileName: "raw-no-lock.wav", importAttemptID: UUID())
    try await transcripts.saveAndShow(rawImport)
    #expect(transcripts.currentRow(id: rawImport.id)?.text == rawImport.text)

    let edited = try #require(
      try store.operations().replaceIfUnchangedWithProof(id: rawImport.id) {
        $0.renamed(to: "Renamed without lock")
      })
    #expect(edited.row.customTitle == "Renamed without lock")
    #expect(edited.versions == (try store.historyRowProofReader()(rawImport.id)))
    #expect(try store.rowReader()(rawImport.id)?.customTitle == "Renamed without lock")

    let matchingSave = Transcript(
      text: "Matched root while lock unavailable.", duration: 1, backendType: .parakeet,
      importedFileName: "matched.wav", importAttemptID: UUID())
    #expect(try store.operations().save(matchingSave, expectedRootIdentity: initialIdentity))
    #expect(try store.rowReader()(matchingSave.id) != nil)

    let staleIdentity = TranscriptTimingStore.DirectoryIdentity(device: 0, inode: 0)
    let rejectedSave = Transcript(
      text: "Stale root must be rejected.", duration: 1, backendType: .parakeet,
      importedFileName: "rejected.wav", importAttemptID: UUID())
    #expect(
      try store.operations().save(rejectedSave, expectedRootIdentity: staleIdentity) == false)
    #expect(try store.rowReader()(rejectedSave.id) == nil)
  }

  @Test("saveAndShow saves timed import under held root lock and settles timing once unlocked (#5044)")
  func saveAndShowSavesTimedImportUnderHeldRootLockAndSettlesLater() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let store = TranscriptStore(directory: sandbox.transcriptsURL)
    let lockURL = TranscriptStore.sharedRootLockURL(besides: sandbox.transcriptsURL)
    var lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(lockFD >= 0)
    #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
    defer {
      if lockFD >= 0 {
        flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)
      }
    }

    let coord = TranscriptCoordinator(store: store)
    let attemptID = UUID()
    let raw = "Held root lock text."
    let timedImport = Transcript(
      text: raw, duration: 2, backendType: .parakeet,
      importedFileName: "held-lock.wav", importAttemptID: attemptID)
    let sidecar = Self.makeWordSidecar(
      text: raw, attemptID: attemptID, words: [("Held", 0, 500), ("text.", 600, 1_100)])

    try await coord.saveAndShow(timedImport, timingSidecar: sidecar)
    #expect(try store.rowReader()(timedImport.id)?.text == raw)
    #expect(coord.currentRow(id: timedImport.id)?.text == raw)

    flock(lockFD, LOCK_UN)
    Darwin.close(lockFD)
    lockFD = -1

    let followUp = Transcript(
      text: "Follow up import.", duration: 1, backendType: .whisper,
      importedFileName: "follow-up.wav", importAttemptID: UUID())
    try await coord.saveAndShow(followUp)
    #expect(
      TranscriptTimingStore.loadValidated(for: timedImport, in: sandbox.transcriptsURL).sidecar
        == sidecar)
  }

  @Test(
    "Re-transcribe ready ENOSPC reclaiming only duplicate previous journal still settles in-memory candidate timing (#5044)"
  )
  func meetingRetranscriptionEnospcReclaimingOnlyPreviousJournalPreservesCandidateTiming()
    async throws
  {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let meetingStore = MeetingStore(root: sandbox.meetingsURL)
    let transcriptStore = TranscriptStore(directory: sandbox.transcriptsURL)
    let transcripts = TranscriptCoordinator(store: transcriptStore)
    let durableRows = OSAllocatedUnfairLock<[UUID: Transcript]>(initialState: [:])

    let pass1Attempt = UUID()
    let pass2Attempt = UUID()
    let piece1 = MeetingTrackPiece(
      text: "First pass words", startMs: 100, endMs: 1_000,
      words: [
        ASRWordTiming(word: "First", range: 0..<5, startMs: 100, endMs: 400),
        ASRWordTiming(word: "pass", range: 6..<10, startMs: 450, endMs: 700),
        ASRWordTiming(word: "words", range: 11..<16, startMs: 750, endMs: 1_000),
      ])
    let piece2 = MeetingTrackPiece(
      text: "Second pass words", startMs: 100, endMs: 1_000,
      words: [
        ASRWordTiming(word: "Second", range: 0..<6, startMs: 100, endMs: 400),
        ASRWordTiming(word: "pass", range: 7..<11, startMs: 450, endMs: 700),
        ASRWordTiming(word: "words", range: 12..<17, startMs: 750, endMs: 1_000),
      ])

    var useSecondPass = false
    var failTimingSettle = true
    let failPass2Companions = OSAllocatedUnfairLock(initialState: false)
    let failPass2PendingSave = OSAllocatedUnfairLock(initialState: false)
    let failFirstReadySave = OSAllocatedUnfairLock(initialState: false)
    let discardedAttempts = OSAllocatedUnfairLock<[UUID?]>(initialState: [])

    let deps = Self.makeMeetingDeps(
      store: meetingStore,
      transcripts: transcripts,
      durableRows: durableRows,
      wirePendingJournal: true,
      makeJob: { _ in
        LocalJob(resultFactory: { _ in
          let activeAttempt = useSecondPass ? pass2Attempt : pass1Attempt
          let comp = MeetingTranscriptComposer.compose(
            tracks: [
              MeetingTrackInput(
                kind: .microphone, pieces: [useSecondPass ? piece2 : piece1], speakerSegments: [])
            ],
            hidesEcho: false)
          return MeetingTranscriptionJob.Result(
            composition: comp, speakerOutcomes: [.microphone: .single],
            forcedCuts: 0, failedPieces: 0, failedRanges: [:], resumedPieces: 0,
            checkpointSaveFailures: 0, yieldCount: 0, processingSeconds: 0.2, audioSeconds: 1.5,
            resolved: MeetingResolvedAttempt(
              attemptID: activeAttempt, requestedEngine: .parakeet, resolvedEngine: .parakeet,
              effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
        })
      },
      resolveEngine: { attempt in
        MeetingEngineResolution(
          engine: attempt.requestedEngine, effectiveLanguage: attempt.requestedEffectiveLanguage)
      },
      settleTranscriptTiming: { rowID, expectedAttempt, sidecar in
        struct TimingSettleBlocked: Error {}
        if failTimingSettle || expectedAttempt == pass1Attempt { throw TimingSettleBlocked() }
        try await transcripts.settleTimingDurably(
          sidecar, forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      savePendingTranscriptTiming: { meetingID, rowID, attemptID, sidecar in
        if attemptID == pass2Attempt && failPass2PendingSave.withLock({ $0 }) {
          return
        }
        await transcripts.journalPendingTiming(
          sidecar, forRowID: rowID, expectedAttemptID: attemptID, meetingID: meetingID,
          holdInFlightLock: true)
      },
      discardPendingTranscriptTiming: { rowID, expectedAttempt in
        discardedAttempts.withLock { $0.append(expectedAttempt) }
        await transcripts.discardPendingTimingJournal(
          forRowID: rowID, expectedAttemptID: expectedAttempt)
      },
      writeCommitTiming: { store, timing in
        if failPass2Companions.withLock({ $0 }) {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.saveTranscriptReplacementTiming(timing)
      },
      writeCommitPreviousTiming: { store, timing in
        if failPass2Companions.withLock({ $0 }) {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.saveTranscriptReplacementPreviousTiming(timing)
      },
      writeRecord: { store, record in
        if record.state == .ready,
          failFirstReadySave.withLock({ pending -> Bool in
            guard pending else { return false }
            pending = false
            return true
          })
        {
          throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        }
        try store.save(record)
      })

    let coordinator = MeetingCoordinator(dependencies: deps)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await coordinator.waitForQueueIdleForTesting()
    #expect(coordinator.hasPendingTimingSettlement(for: meetingID))

    useSecondPass = true
    failTimingSettle = false
    failPass2Companions.withLock { $0 = true }
    failPass2PendingSave.withLock { $0 = true }
    failFirstReadySave.withLock { $0 = true }
    #expect(await coordinator.transcribeAgain(meetingID: meetingID, engine: .parakeet))
    await coordinator.waitForQueueIdleForTesting()

    let discarded = Set(discardedAttempts.withLock { $0 }.compactMap { $0 })
    #expect(discarded.contains(pass1Attempt))
    #expect(discarded.contains(pass2Attempt) == false)
    #expect(coordinator.record(id: meetingID)?.state == MeetingState.ready)
    #expect(coordinator.record(id: meetingID)?.committedTranscriptGeneration == pass2Attempt)
    let savedRow = try #require(durableRows.withLock { $0.values.first })
    let row = try #require(try transcriptStore.rowReader()(savedRow.id))
    let loadedSidecar = try #require(
      TranscriptTimingStore.loadValidated(for: row, in: sandbox.transcriptsURL).sidecar)
    #expect(loadedSidecar.attemptID == pass2Attempt)
    #expect(loadedSidecar.spans.count == 3)
    coordinator.prepareForTermination()
  }

  @Test(
    "Contended import retry rejects Delete All occurring between fallback scheduling and worker write (#5044)"
  )
  func saveAndShowContentionRetryRejectsDeleteAllBeforeWorkerWrite() async throws {
    let sandbox = try Sandbox()
    defer { sandbox.cleanup() }
    let storeA = TranscriptStore(directory: sandbox.transcriptsURL)
    let storeB = TranscriptStore(directory: sandbox.transcriptsURL)
    let coord = TranscriptCoordinator(store: storeA)

    let lockURL = TranscriptStore.sharedRootLockURL(besides: sandbox.transcriptsURL)
    var lockFD = Darwin.open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    #expect(lockFD >= 0)
    #expect(flock(lockFD, LOCK_EX | LOCK_NB) == 0)

    let writeAttempts = OSAllocatedUnfairLock(initialState: 0)
    let enteredRetryWrite = DispatchSemaphore(value: 0)
    let unblockRetryWrite = DispatchSemaphore(value: 0)
    let waitTimedOut = OSAllocatedUnfairLock(initialState: false)
    coord.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = {
      let attempt = writeAttempts.withLock { count -> Int in
        count += 1
        return count
      }
      if attempt == 2 {
        enteredRetryWrite.signal()
        if unblockRetryWrite.wait(timeout: .now() + .seconds(5)) != .success {
          waitTimedOut.withLock { $0 = true }
        }
      }
    }
    defer {
      unblockRetryWrite.signal()
      enteredRetryWrite.signal()
      coord.transactionExecutorForTesting.ordinaryWriteWillStartForTesting = nil
      if lockFD >= 0 {
        flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)
        lockFD = -1
      }
    }

    let attemptID = UUID()
    let raw = "Contended import text."
    let timedImport = Transcript(
      text: raw, duration: 2, backendType: .parakeet,
      importedFileName: "contended.wav", importAttemptID: attemptID)
    let sidecar = Self.makeWordSidecar(
      text: raw, attemptID: attemptID, words: [("Contended", 0, 500)])

    let saveTask = Task {
      defer { enteredRetryWrite.signal() }
      try await coord.saveAndShow(timedImport, timingSidecar: sidecar)
    }
    let reachedRetry = await Self.waitForSemaphore(enteredRetryWrite)
    #expect(reachedRetry)
    #expect(writeAttempts.withLock { $0 } == 2)

    if lockFD >= 0 {
      flock(lockFD, LOCK_UN)
      Darwin.close(lockFD)
      lockFD = -1
    }
    try storeB.deleteAll()
    unblockRetryWrite.signal()

    var threw = false
    do {
      try await saveTask.value
    } catch {
      threw = true
    }
    #expect(threw)
    #expect(waitTimedOut.withLock { $0 } == false)
    let remainingJSON = try FileManager.default.contentsOfDirectory(
      at: sandbox.transcriptsURL, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "json" }
    #expect(remainingJSON.isEmpty)
    #expect(coord.currentRow(id: timedImport.id) == nil)
  }
}
#endif
