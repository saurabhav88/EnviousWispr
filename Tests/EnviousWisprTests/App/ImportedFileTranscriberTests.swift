import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline

extension Result where Success == Transcript, Failure == ImportedFileTranscriber.Failure {
  /// The failure, or nil on success (`Transcript` is not `Equatable`).
  var failure: ImportedFileTranscriber.Failure? {
    if case .failure(let reason) = self { return reason }
    return nil
  }
}

/// Test doubles shared by the Transcribe again with suites (#3147 PR3 lane C).
@MainActor
final class FakeImportedEngines: ImportedASREngines {
  var loads: [ImportedASRSelection] = []
  var transcribedLanguages: [String?] = []
  var unloads = 0
  var loadError: (any Error)?
  var transcribeError: (any Error)?
  var result = ASRResult(
    text: "fresh words from the file", language: "en", duration: 1, processingTime: 0.5,
    backendType: .whisper)
  /// When true, `transcribe` waits inside its "native call" until `releaseTranscribe()`,
  /// ignoring cancellation, as a running Core ML or ggml decode does.
  var holdsTranscribe = false
  var onTranscribeEntered: (@MainActor () async -> Void)?
  /// The progress callback of the last `transcribe`, for a test to report through.
  var reportProgress: (@MainActor @Sendable (Double) -> Void)?
  private(set) var isInsideTranscribe = false
  private var enteredWaiter: CheckedContinuation<Void, Never>?
  private var release: CheckedContinuation<Void, Never>?

  func load(_ selection: ImportedASRSelection) async throws {
    loads.append(selection)
    if let loadError { throw loadError }
  }

  func transcribe(
    _ samples: [Float], language: String?,
    onProgress: @escaping @MainActor @Sendable (Double) -> Void,
    onInferenceEntered: ASRInferenceEntryObserver?
  ) async throws -> ASRResult {
    transcribedLanguages.append(language)
    reportProgress = onProgress
    await onTranscribeEntered?()
    if holdsTranscribe {
      isInsideTranscribe = true
      enteredWaiter?.resume()
      enteredWaiter = nil
      await withCheckedContinuation { release = $0 }
      isInsideTranscribe = false
    }
    if let transcribeError { throw transcribeError }
    return result
  }

  func unload() async { unloads += 1 }

  /// Returns once `transcribe` is inside its held native call (the subject's own signal).
  func waitUntilInsideTranscribe() async {
    if isInsideTranscribe { return }
    await withCheckedContinuation { enteredWaiter = $0 }
  }

  func releaseTranscribe() {
    release?.resume()
    release = nil
  }
}

@MainActor
final class ImportedTranscriberRig {
  let lease = EngineLease()
  let engines = FakeImportedEngines()
  var frozenBackends: [ASRBackendType] = []
  var releases = 0
  /// Per release: whether the lease and the job's guards were already clear inside it.
  var clearAtRelease: [Bool] = []
  weak var transcriber: ImportedFileTranscriber?
  var polisherReady = true
  var processedParts: [[String]] = []
  /// Per part: the polished words, or nil for a part whose polish failed.
  var polish: (Int, String) -> String? = { index, piece in "Polished \(index): \(piece)" }
  var processThrowsAfter: Int?
  var identityNow = ImportedSourceIdentity(byteCount: 10, durationMs: 1000, digest: "aa")
  var languageMode: LanguageMode = .auto
  /// The polish provider and model the frozen snapshot names (EG-1 unless a test says otherwise).
  var polishProvider: LLMProvider = .egOne
  var polishModelName = "eg-1"
  var installed: [ImportedASRChoice] = []
  /// The models that may run now; nil admits every one.
  var admitted: Set<SpeechModelID>?
  /// #4611: the speaker step Transcribe again with runs; nil skips it.
  var speakerLabeler: (@MainActor ([Float], TimeInterval) async -> SpeakerAnalysis)?

  static let identity = ImportedSourceIdentity(byteCount: 10, durationMs: 1000, digest: "aa")
  static let parakeetChoice = ImportedASRSelection.parakeet(
    ParakeetModelSelection(
      model: .ultra, revision: "r1", directory: URL(fileURLWithPath: "/tmp/ultra"),
      cacheOnly: true, displayBytes: 1, repairable: false, generation: 1),
    identity: ASRModelIdentity(name: "parakeet-ultra", revision: "r1", variant: nil))
  static let whisperChoice = ImportedASRSelection.whisper(
    modelFile: URL(fileURLWithPath: "/tmp/whisper-large-v3-turbo-Q8_0.gguf"),
    identity: ASRModelIdentity(name: "whisper-large-v3-turbo", revision: nil, variant: "Q8_0"))

  static let cohereLargeChoice = ImportedASRSelection.cohere(
    .cohereLarge, modelFile: URL(fileURLWithPath: "/tmp/cohere-large.gguf"),
    identity: ASRModelIdentity(name: "cohere-transcribe-2.0", revision: "c1", variant: "Q4_K_M"))
  static let cohereSmallChoice = ImportedASRSelection.cohere(
    .cohereSmall, modelFile: URL(fileURLWithPath: "/tmp/cohere-small.gguf"),
    identity: ASRModelIdentity(name: "cohere-transcribe-2.0-nano", revision: "c2", variant: "Q5_K_M"))

  func snapshot(_ backend: ASRBackendType) -> RecordingSettingsSnapshot {
    RecordingSettingsSnapshot(
      backendType: backend, backendSupportsLanguageDetection: backend == .whisper,
      languageMode: languageMode, wordCorrectionEnabled: true, fillerRemovalEnabled: false,
      emojiFormatterEnabled: false, spokenPunctuationEnabled: false,
      spokenPunctuationStartWords: nil, spokenPunctuationEnglishPeriodWord: nil,
      llmProvider: polishProvider.rawValue, llmModel: polishModelName, egOneSize: nil,
      s1Control: nil, englishSpelling: nil, casualModeEnabled: false)
  }

  func makeTranscriber() -> ImportedFileTranscriber {
    let made = ImportedFileTranscriber(
      admission: .live(lease: lease, as: .fileImport),
      engines: engines,
      cleanup: .init(
        freeze: { [unowned self] selection, language in
          let backend = selection.backendType
          languageMode = language
          frozenBackends.append(backend)
          return .init(
            settings: snapshot(backend),
            configuration: FileImportCoordinator.RunConfiguration(
              polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
              ollamaModel: nil, polishModel: "eg-1", backendType: backend))
        },
        prepareLocalPolish: { [unowned self] _ in polisherReady },
        processParts: { [unowned self] pieces, _, onOutcome in
          processedParts.append(pieces)
          for (index, piece) in pieces.enumerated() {
            if let limit = processThrowsAfter, index >= limit {
              throw CancellationError()
            }
            let polished = polish(index, piece)
            guard
              onOutcome(
                index, FileImportRunner.PartOutcome(text: piece, polishedText: polished))
            else { return }
          }
        },
        release: { [unowned self] in
          releases += 1
          clearAtRelease.append(
            lease.currentHolder == nil && transcriber?.heldRun == nil
              && transcriber?.isEngineHeld == false)
        }),
      decode: { _ in
        AudioFileDecoder.Decoded(
          samples: [Float](repeating: 0.1, count: 16_000), seconds: 1, byteCount: 10,
          codec: "PCM", sampleRate: 16_000, channelCount: 1)
      },
      readIdentity: { [identityNow] _ in identityNow },
      admits: { [unowned self] in admitted?.contains($0) ?? true },
      speakerLabeler: speakerLabeler)
    transcriber = made
    return made
  }

  /// True when nothing holds the shared engine any more.
  var engineIsFree: Bool { lease.currentHolder == nil }
}

/// Class: `.productOutcome`: when these fail, Transcribe again with runs a model the user did not
/// choose, cleans with the global engine's settings, loses a cleaned part's words, or leaves the
/// engine claimed so dictation stays refused.
@MainActor
@Suite("Imported file transcriber (#3147 PR3)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct ImportedFileTranscriberTests {

  @Test("manual meeting polish sends only visible speech and releases the shared lease")
  func manualMeetingPolishUsesOriginalVisibleSpeech() async throws {
    let rig = ImportedTranscriberRig()
    let speech = "Visible original words."
    let gap = "Some words [Could not transcribe 0:01 to 0:02] more words."
    let echo = "Hidden probable echo."
    let original = [speech, gap, echo].joined(separator: "\n")
    let source = original as NSString
    let turns = [speech, gap, echo].enumerated().map { index, words in
      let range = source.range(of: words)
      return Turn(
        id: String(index), speakerId: "speaker", startMs: index * 1000,
        endMs: (index + 1) * 1000, originalTextRange: range.location..<(range.location + range.length),
        processedText: "Prior polish.")
    }
    let row = Transcript(text: original, turns: turns, meetingID: UUID())
    let choice = HistoryPolishChoice(provider: .egOne, model: "eg-1")
    let freeze: (ASRBackendType) -> ImportedFileTranscriber.FrozenRun = { backend in
      .init(
        settings: rig.snapshot(backend),
        configuration: .init(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: backend))
    }
    let runner = HistoryRepolishRunner(
      choices: { _ in [choice] }, admission: .live(lease: rig.lease, as: .fileImport),
      freeze: { backend, selected, _ in
        #expect(selected == choice)
        return freeze(backend)
      },
      cleanup: .init(
        freeze: { selection, _ in freeze(selection.backendType) },
        prepareLocalPolish: { _ in rig.lease.currentHolder == .fileImport },
        processParts: { pieces, _, report in
          rig.processedParts.append(pieces)
          for (index, piece) in pieces.enumerated() {
            _ = report(index, .init(text: piece, polishedText: "Polished visible words."))
          }
        },
        release: { rig.releases += 1 }),
      polishDictation: { _, _ in nil }, meetingInfo: { _ in .init(echoTurnIDs: ["2"]) },
      ollamaModelUsed: { _ in })

    let result = try await runner.candidate(for: row, choice: choice)
    #expect(rig.processedParts == [[speech]])
    #expect(result.comparisonCurrentText == "Prior polish.\n\nPrior polish.")
    #expect(result.comparisonNewText == "Polished visible words.\n\n" + gap)
    #expect(result.turns?.map(\.processedText) == ["Polished visible words.", nil, nil])
    #expect(result.turns?.map(\.originalTextRange) == turns.map(\.originalTextRange))
    #expect(rig.lease.currentHolder == nil)
    #expect(rig.releases == 1)
  }

  @Test(
    "a transcription the model stopped early is refused, with or without text, so the old row stays",
    arguments: [ASRIncompleteReason.cutShort, .repeated], ["some words", ""])
  func incompleteIsRefused(reason: ASRIncompleteReason, text: String) async {
    let rig = ImportedTranscriberRig()
    rig.engines.result = ASRResult(
      text: text, language: nil, duration: 1, processingTime: 0.5, backendType: .cohere,
      incomplete: reason)
    let outcome = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.cohereLargeChoice, language: .auto)
    #expect(outcome.failure == .incomplete)
    #expect(rig.processedParts.isEmpty && rig.engineIsFree && rig.engines.unloads == 1)
  }

  @Test("one installed Cohere size does not admit the other")
  func admissionIsPerModel() async throws {
    let rig = ImportedTranscriberRig()
    rig.admitted = [.cohereSmall]
    let refused = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.cohereLargeChoice, language: .auto)
    #expect(refused.failure == .modelUnavailable && rig.engines.loads.isEmpty)
    let row = try await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.cohereSmallChoice, language: .auto
    ).get()
    #expect(row.speechModel == .cohereSmall && row.backendType == .cohere)
  }

  @Test("progress is passed on while the engine decodes and never after")
  func progressEndsWithTheDecode() async {
    let rig = ImportedTranscriberRig()
    var seen: [Double] = []
    rig.engines.onTranscribeEntered = { rig.engines.reportProgress?(0.4) }
    _ = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.whisperChoice, language: .auto,
      onProgress: { seen.append($0) })
    rig.engines.reportProgress?(0.9)
    #expect(seen == [0.4])
  }

  @Test("the chosen engine runs, settings freeze for it, and the words are cleaned")
  func chosenEngineAndCleanup() async throws {
    let rig = ImportedTranscriberRig()
    let outcome = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.whisperChoice, language: .locked("de"))
    let row = try outcome.get()
    #expect(row.speechModel == .whisper, "History shows which model wrote the words")
    #expect(rig.engines.loads == [ImportedTranscriberRig.whisperChoice])
    #expect(rig.frozenBackends == [.whisper], "frozen for the chosen engine, not the global one")
    #expect(rig.engines.transcribedLanguages == ["de"], "the frozen lock reaches the engine")
    #expect(row.text == "fresh words from the file")
    #expect(row.backendType == .whisper)
    #expect(row.polishedText == "Polished 0: fresh words from the file")
    #expect(row.processedText == row.polishedText)
    #expect(row.llmProvider == LLMProvider.egOne.rawValue)
    #expect(row.turns == nil, "no turn can index the new words")
    #expect(rig.engines.unloads == 1)
    #expect(rig.releases == 1)
    #expect(
      rig.clearAtRelease == [true],
      "the retries run after the lease and job guards clear, or a deferred eviction defers again")
    #expect(rig.engineIsFree)
  }

  @Test("one voice: Transcribe again stores paragraph turns, each cleaned as its own part (#4611)")
  func oneVoiceGetsParagraphTimes() async throws {
    let rig = ImportedTranscriberRig()
    // Two sentences of 45 words each with a 3 s pause between them, timed word by word.
    var text = ""
    var words: [ASRWordTiming] = []
    var clock = 0
    for sentence in 0..<2 {
      for n in 0..<45 {
        if !text.isEmpty { text += " " }
        let lower = text.utf16.count
        text += "w\(n)" + (n == 44 ? "." : "")
        words.append(
          ASRWordTiming(word: "w", range: lower..<text.utf16.count, startMs: clock, endMs: clock + 250))
        clock += 300
      }
      if sentence == 0 { clock += 3_000 }
    }
    rig.engines.result = ASRResult(
      text: text, language: "en", duration: 30, processingTime: 0.5, backendType: .parakeet,
      wordTimings: words, wordTimingCoverage: ASRWordTimingCoverage(timed: 90, total: 90))
    var analyzed = 0
    rig.speakerLabeler = { _, _ in
      analyzed += 1
      return .single(segments: [])
    }
    let row = try await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.parakeetChoice, language: .auto
    ).get()
    #expect(analyzed == 1)
    #expect(row.speakerAnalysis == .single)
    let turns = try #require(row.turns)
    #expect(turns.count == 2)
    #expect(turns.map(\.startMs) == [0, 16_500])
    #expect(turns.allSatisfy { $0.speakerId == SingleSpeakerParagraphs.speakerID })
    #expect(rig.processedParts.first?.count == 2, "one cleanup part per paragraph")
    #expect(turns.allSatisfy { $0.processedText?.hasPrefix("Polished") == true })
    #expect(row.speakerNames == nil)
    #expect(rig.engineIsFree)
  }

  @Test("the language set for the file is stored when the engine names none (#5414)")
  func storedLanguageFallsBackToTheFiles() async throws {
    let rig = ImportedTranscriberRig()
    rig.engines.result = ASRResult(
      text: "words", language: nil, duration: 1, processingTime: 0.1, backendType: .parakeet)
    let row = try await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.parakeetChoice, language: .locked("ru")
    ).get()
    #expect(row.language == "ru")
  }

  @Test("a part whose polish failed keeps its words; a refused polisher keeps the raw words")
  func cleanupFloors() async throws {
    let words = (0..<1_400).map { "word\($0)" }.joined(separator: " ")
    let rig = ImportedTranscriberRig()
    rig.engines.result = ASRResult(
      text: words, language: nil, duration: 1, processingTime: 0.1, backendType: .parakeet)
    rig.polish = { index, piece in index == 0 ? nil : "P\(index)" }
    let row = try await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.parakeetChoice, language: .auto
    ).get()
    let pieces = try #require(rig.processedParts.first)
    #expect(pieces.count > 1, "a long transcript is cut into parts")
    let document = try #require(row.processedText)
    #expect(document.hasPrefix(pieces[0]), "the failed part keeps its own words")
    #expect(document.contains("P1"))
    #expect(row.polishedText == document)

    let refused = ImportedTranscriberRig()
    refused.polisherReady = false
    let raw = try await refused.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.parakeetChoice, language: .auto
    ).get()
    #expect(raw.text == "fresh words from the file")
    #expect(raw.processedText == nil && raw.polishedText == nil)
    #expect(refused.processedParts.isEmpty)
  }

  @Test("an engine held by a dictation refuses before anything freezes or loads")
  func busyRefusesFirst() async {
    let rig = ImportedTranscriberRig()
    guard case .granted(let dictation) = rig.lease.admit(.dictation) else {
      Issue.record("the dictation claim was refused")
      return
    }
    let outcome = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.parakeetChoice, language: .auto)
    #expect(outcome.failure == .busy)
    #expect(rig.engines.loads.isEmpty && rig.frozenBackends.isEmpty && rig.releases == 0)
    rig.lease.release(dictation)
  }

  @Test("a file changed since History identified it is refused and nothing is transcribed")
  func changedFileRefused() async {
    let rig = ImportedTranscriberRig()
    rig.identityNow = ImportedSourceIdentity(byteCount: 11, durationMs: 1000, digest: "bb")
    let outcome = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.parakeetChoice, language: .auto)
    #expect(outcome.failure == .sourceChanged)
    #expect(rig.engines.loads.isEmpty)
    #expect(rig.releases == 1 && rig.engineIsFree)
  }

  @Test("a model that is not installed fails, unloads once and frees the engine")
  func missingModel() async {
    let rig = ImportedTranscriberRig()
    rig.engines.loadError = ImportedModelUnavailable()
    let outcome = await rig.makeTranscriber().transcribe(
      url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
      selection: ImportedTranscriberRig.whisperChoice, language: .auto)
    #expect(outcome.failure == .modelUnavailable)
    #expect(rig.engines.unloads == 1 && rig.releases == 1 && rig.engineIsFree)
    #expect(rig.processedParts.isEmpty)
  }

  @Test("Cancel during a decode waits for it, unloads and frees the engine exactly once")
  func cancelDrains() async {
    let rig = ImportedTranscriberRig()
    rig.engines.holdsTranscribe = true
    let transcriber = rig.makeTranscriber()
    let task = Task {
      await transcriber.transcribe(
        url: URL(fileURLWithPath: "/tmp/talk.m4a"), identity: ImportedTranscriberRig.identity,
        selection: ImportedTranscriberRig.parakeetChoice, language: .auto)
    }
    await rig.engines.waitUntilInsideTranscribe()
    task.cancel()
    #expect(transcriber.isEngineHeld, "the claim is kept while the native call runs")
    #expect(rig.engineIsFree == false)
    rig.engines.releaseTranscribe()
    let outcome = await task.value
    #expect(outcome.failure == .cancelled)
    #expect(rig.engines.unloads == 1 && rig.releases == 1)
    #expect(rig.engineIsFree && transcriber.isEngineHeld == false && transcriber.heldRun == nil)
    #expect(rig.clearAtRelease == [true], "a cancelled run's retries also see the engine free")
    #expect(rig.processedParts.isEmpty, "a cancelled run cleans nothing")
  }
}

/// Class: `.productOutcome`: when these fail, Transcribe again with loads a model other than
/// the chosen one, downloads, or lets Remove delete a model while it is being read.
@MainActor
@Suite("Imported engine copies (#3147 PR3)", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct ImportedEngineCopiesTests {

  actor FakeSpeechBackend: MeetingSpeechBackend {
    var prepared: [ParakeetModelSelection] = []
    var unloaded = 0
    func prepareMeeting(selection: ParakeetModelSelection) async throws {
      prepared.append(selection)
    }
    func transcribeMeeting(samples: [Float], language: String?) async throws -> ASRResult {
      ASRResult(
        text: "parakeet words", language: nil, duration: 1, processingTime: 0.1,
        backendType: .parakeet)
    }
    func transcribeFile(
      samples: [Float], language: String?, onProgress: (@Sendable (Double) -> Void)?,
      onInferenceEntered: ASRInferenceEntryObserver?
    ) async throws -> ASRResult {
      onProgress?(0.5)
      return try await transcribeMeeting(samples: samples, language: language)
    }
    func unload() async { unloaded += 1 }
  }

  /// What the Cohere copy was asked to do.
  @MainActor
  final class CohereLog {
    var installed: [SpeechModelID: String] = [.cohereLarge: "/tmp/cohere-large.gguf"]
    var loads: [String] = []
    var languages: [String?] = []
    var unloads = 0
  }

  private static func cohere(_ log: CohereLog) -> ImportedEngineCopies.Cohere {
    .init(
      admittedModelPath: { log.installed[$0] },
      load: { log.loads.append("\($0.rawValue) \($1)") },
      transcribe: { _, language, _ in
        log.languages.append(language)
        return ASRResult(
          text: "cohere words", language: nil, duration: 1, processingTime: 0.1,
          backendType: .cohere)
      },
      unload: { log.unloads += 1 })
  }

  private func copies(
    backend: FakeSpeechBackend, gate: MeetingModelUseGate, admitted: Bool = true,
    whisperPath: String? = "/tmp/whisper-large-v3-turbo-Q8_0.gguf",
    whisperLoads: @escaping @MainActor (String) -> Void = { _ in },
    cohere: ImportedEngineCopies.Cohere = .none
  ) -> ImportedEngineCopies {
    ImportedEngineCopies(
      parakeet: .init(
        offlineModeAdmission: ASRManager(
          engineMutationScope: .alwaysAllowedForTesting,
          parakeetSelection: ParakeetSelectionProvider()),
        isModelSourceUsable: { true }, isInstallAdmitted: { _ in admitted },
        modelUseGate: gate, makeBackend: { backend }),
      whisper: .init(
        admittedModelPath: { whisperPath }, isDeliveryEnabled: { true },
        load: { whisperLoads($0) },
        transcribe: { _, _, _, _ in
          ASRResult(
            text: "whisper words", language: "en", duration: 1, processingTime: 0.1,
            backendType: .whisper)
        },
        unload: {}),
      cohere: cohere)
  }

  @Test("a Cohere copy loads the chosen size only, transcribes in the file's language and unloads")
  func cohereLoadsOnlyTheChosenSize() async throws {
    let log = CohereLog()
    let engines = copies(
      backend: FakeSpeechBackend(), gate: MeetingModelUseGate(), cohere: Self.cohere(log))
    // Small is not installed, and an install at another place is not the file the person chose.
    await #expect(throws: ImportedModelUnavailable.self) {
      try await engines.load(ImportedTranscriberRig.cohereSmallChoice)
    }
    log.installed[.cohereSmall] = "/tmp/elsewhere.gguf"
    await #expect(throws: ImportedModelUnavailable.self) {
      try await engines.load(ImportedTranscriberRig.cohereSmallChoice)
    }
    #expect(log.loads.isEmpty)
    try await engines.load(ImportedTranscriberRig.cohereLargeChoice)
    #expect(log.loads == ["cohere-large /tmp/cohere-large.gguf"])
    let words = try await engines.transcribe(
      [0.1], language: "de", onProgress: { _ in }, onInferenceEntered: nil)
    #expect(words.text == "cohere words" && log.languages == ["de"])
    let before = log.unloads
    await engines.unload()
    #expect(log.unloads == before + 1)
  }

  @Test("a Parakeet copy passes on how far its transcription is")
  func parakeetReportsProgress() async throws {
    let engines = copies(backend: FakeSpeechBackend(), gate: MeetingModelUseGate())
    try await engines.load(ImportedTranscriberRig.parakeetChoice)
    var seen: Double?
    _ = try await engines.transcribe(
      [0.1], language: nil, onProgress: { seen = $0 }, onInferenceEntered: nil)
    #expect(await settleUntilObserved { seen == 0.5 })
    await engines.unload()
  }

  @Test("a Parakeet copy loads the chosen install and holds it against Remove until unloaded")
  func parakeetHoldsInstall() async throws {
    let gate = MeetingModelUseGate()
    let backend = FakeSpeechBackend()
    let engines = copies(backend: backend, gate: gate)
    guard case .parakeet(let selection, _) = ImportedTranscriberRig.parakeetChoice else { return }
    let key = MeetingModelUseGate.key(forInstallDirectory: selection.directory)
    try await engines.load(ImportedTranscriberRig.parakeetChoice)
    #expect(await backend.prepared == [selection])
    #expect(engines.loadedParakeetSelection == selection)
    #expect(await gate.isInUse(key))
    let words = try await engines.transcribe(
      [0.1], language: nil, onProgress: { _ in }, onInferenceEntered: nil)
    #expect(words.text == "parakeet words")

    let removal = Task { try await gate.beginMutation(key) }
    await gate.waitForMutationRequest()
    #expect(await gate.isInUse(key), "Remove waits while the copy is loaded")
    await engines.unload()
    try await removal.value
    #expect(await backend.unloaded == 1)
    #expect(await gate.isInUse(key) == false)
    await gate.endMutation(key)
  }

  @Test("a Parakeet install that is no longer admitted is not loaded, and its hold ends")
  func parakeetNotAdmitted() async {
    let gate = MeetingModelUseGate()
    let backend = FakeSpeechBackend()
    let engines = copies(backend: backend, gate: gate, admitted: false)
    await #expect(throws: ImportedModelUnavailable.self) {
      try await engines.load(ImportedTranscriberRig.parakeetChoice)
    }
    #expect(await backend.prepared.isEmpty)
    await engines.unload()
    guard case .parakeet(let selection, _) = ImportedTranscriberRig.parakeetChoice else { return }
    #expect(
      await gate.isInUse(MeetingModelUseGate.key(forInstallDirectory: selection.directory))
        == false)
  }

  @Test("a Whisper copy loads only the admitted file the user chose")
  func whisperLoadsOnlyTheChosenFile() async throws {
    var loaded: [String] = []
    let other = copies(
      backend: FakeSpeechBackend(), gate: MeetingModelUseGate(), whisperPath: "/tmp/other.gguf",
      whisperLoads: { loaded.append($0) })
    await #expect(throws: ImportedModelUnavailable.self) {
      try await other.load(ImportedTranscriberRig.whisperChoice)
    }
    let none = copies(
      backend: FakeSpeechBackend(), gate: MeetingModelUseGate(), whisperPath: nil,
      whisperLoads: { loaded.append($0) })
    await #expect(throws: ImportedModelUnavailable.self) {
      try await none.load(ImportedTranscriberRig.whisperChoice)
    }
    #expect(loaded.isEmpty)
    let chosen = copies(
      backend: FakeSpeechBackend(), gate: MeetingModelUseGate(),
      whisperLoads: { loaded.append($0) })
    try await chosen.load(ImportedTranscriberRig.whisperChoice)
    #expect(loaded == ["/tmp/whisper-large-v3-turbo-Q8_0.gguf"])
    let words = try await chosen.transcribe(
      [0.1], language: "en", onProgress: { _ in }, onInferenceEntered: nil)
    #expect(words.text == "whisper words")
  }
}
