import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprPipeline

/// #5414: Transcribe a File picks the speech model and language for ONE file.
///
/// **When this fails, a person who transcribes one Greek file with Cohere finds dictation
/// switched to Cohere and Greek afterwards**, or a file runs on a model it was not given, or an
/// 8 GB Mac holds two speech models and the polisher at once because a copy outlived its run.
@Suite(.tags(.productOutcome))
@MainActor
struct TranscribeFileModelCopyTests {

  // MARK: - Fixtures

  /// One ordered record of what the run did, across the copy, the polisher and the claim.
  @MainActor
  final class CallLog {
    private(set) var entries: [String] = []
    func add(_ entry: String) { entries.append(entry) }
  }

  /// The file's own copy of a model. Records every call; can hold the decode until released.
  @MainActor
  final class FakeCopies: ImportedASREngines {
    let log: CallLog
    var result: ASRResult
    var loadError: (any Error)?
    var holdsDecode = false
    var progress: [Double] = []
    private var held: CheckedContinuation<Void, Never>?

    init(log: CallLog, result: ASRResult) {
      self.log = log
      self.result = result
    }

    var isDecodeHeld: Bool { held != nil }

    func load(_ selection: ImportedASRSelection) async throws {
      log.add("load \(selection.modelID.rawValue)")
      if let loadError { throw loadError }
    }

    func transcribe(
      _ samples: [Float], language: String?,
      onProgress: @escaping @MainActor @Sendable (Double) -> Void,
      onInferenceEntered: ASRInferenceEntryObserver?
    ) async throws -> ASRResult {
      log.add("decode \(language ?? "auto")")
      onInferenceEntered?()
      for fraction in progress { onProgress(fraction) }
      if holdsDecode {
        await withCheckedContinuation { held = $0 }
        try Task.checkCancellation()
      }
      return result
    }

    func unload() async { log.add("unload") }

    func releaseDecode() {
      held?.resume()
      held = nil
    }
  }

  private static let anyURL = URL(fileURLWithPath: "/tmp/team-interview.m4a")

  nonisolated private static func decoded(seconds: Double) -> AudioFileDecoder.Decoded {
    AudioFileDecoder.Decoded(
      samples: Array(repeating: 0.1, count: Int(seconds * 16_000)),
      seconds: seconds, byteCount: Int64(seconds * 32_000), codec: "AAC",
      sampleRate: 44_100, channelCount: 1)
  }

  private static func selection(_ model: SpeechModelID) -> ImportedASRSelection {
    switch model {
    case .cohereLarge, .cohereSmall:
      .cohere(
        model, modelFile: URL(fileURLWithPath: "/tmp/\(model.rawValue).gguf"),
        identity: ASRModelIdentity(name: model.rawValue, revision: "c1", variant: "Q4_K_M"))
    case .whisper:
      .whisper(
        modelFile: URL(fileURLWithPath: "/tmp/whisper.bin"),
        identity: ASRModelIdentity(name: "whisper", revision: nil, variant: "Q8_0"))
    case .parakeet:
      .whisper(
        modelFile: URL(fileURLWithPath: "/tmp/never.bin"),
        identity: ASRModelIdentity(name: "never", revision: nil, variant: nil))
    }
  }

  private static func settings() throws -> SettingsManager {
    let suite = try #require(TestDefaults.suite("ew-5414-file-\(UUID().uuidString)"))
    let settings = SettingsManager(defaults: suite)
    settings.selectedSpeechModel = .parakeet
    settings.languageMode = .locked("en")
    return settings
  }

  /// Dictation's model and language as the person left them.
  private struct DictationState: Equatable {
    let model: SpeechModelID
    let language: LanguageMode
    let spelling: EnglishSpelling
    @MainActor init(_ settings: SettingsManager) {
      model = settings.selectedSpeechModel
      language = settings.languageMode
      spelling = settings.englishSpelling
    }
  }

  private struct World {
    let coordinator: FileImportCoordinator
    let copies: FakeCopies
    let log: CallLog
    let lease: EngineLease
    let plans: () -> [FileRunPlan]
    let rows: () -> [Transcript]
    let sharedLanguages: () -> [String?]
    let readinessAsked: () -> [SpeechModelID]
  }

  private func makeWorld(
    settings: SettingsManager,
    copyResult: ASRResult = ASRResult(
      text: "Kalimera. Ti kaneis?", language: "el", duration: 0, processingTime: 0,
      backendType: .cohere),
    sharedText: String = "One. Two. Three.",
    admits: @escaping @MainActor (SpeechModelID) -> Bool = { _ in true },
    installed: @escaping @MainActor (SpeechModelID) -> Bool = { _ in true }
  ) -> World {
    let log = CallLog()
    let lease = EngineLease()
    lease.onReleased = { log.add("release") }
    let copies = FakeCopies(log: log, result: copyResult)
    var plans: [FileRunPlan] = []
    var rows: [String: Transcript] = [:]
    var order: [String] = []
    var sharedLanguages: [String?] = []
    var readinessAsked: [SpeechModelID] = []
    func store(_ row: Transcript) {
      if rows[row.id.uuidString] == nil { order.append(row.id.uuidString) }
      rows[row.id.uuidString] = row
    }
    let coordinator = FileImportCoordinator(
      decode: { _ in Self.decoded(seconds: 1.0) },
      transcribe: { _, language, _, _ in
        sharedLanguages.append(language)
        return ASRResult(
          text: sharedText, language: "en", duration: 0, processingTime: 0,
          backendType: settings.selectedSpeechModel.family)
      },
      engineAdmission: .live(lease: lease, as: .fileImport),
      ensureEngineReady: { model in
        readinessAsked.append(model)
        return .ready
      },
      dictationModel: { settings.selectedSpeechModel },
      admitsModel: { admits($0) },
      modelCopies: .init(
        selection: { installed($0) ? Self.selection($0) : nil }, engines: copies),
      beginRun: { plan in
        plans.append(plan)
        return FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: plan.choice.model.family,
          modelID: plan.choice.model)
      },
      prepareLocalPolish: { _ in
        log.add("polish prepare")
        return true
      },
      saveToHistory: { store($0) },
      updateHistoryRow: { row in
        store(row)
        return true
      },
      mergeSpeakerFields: { _, _, _, _ in true },
      historyRowExists: { rows[$0.uuidString] != nil },
      processParts: serialFileImportTestProcessor { part, _ in
        FileImportRunner.PartOutcome(text: part, polishedText: part)
      })
    return World(
      coordinator: coordinator, copies: copies, log: log, lease: lease,
      plans: { plans }, rows: { order.compactMap { rows[$0] } },
      sharedLanguages: { sharedLanguages }, readinessAsked: { readinessAsked })
  }

  private func settle(_ condition: @MainActor () async -> Bool) async -> Bool {
    await settleUntilObserved(condition)
  }

  private func chooseFile(_ world: World) async {
    world.coordinator.choose(url: Self.anyURL)
    _ = await settle {
      if case .ready = world.coordinator.state { return true } else { return false }
    }
  }

  private func runToEnd(_ world: World) async {
    world.coordinator.start()
    _ = await settle { !world.coordinator.isRunning && !world.coordinator.isEngineHeld }
  }

  // MARK: - Dictation never changes

  @Test("a file on dictation's model runs on dictation's engine and leaves dictation as it was")
  func sharedRunLeavesDictation() async throws {
    let settings = try Self.settings()
    let before = DictationState(settings)
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    #expect(world.coordinator.fileSpeech == FileSpeechChoice(model: .parakeet))
    await runToEnd(world)

    #expect(world.coordinator.state == .finished)
    #expect(world.copies.log.entries.contains { $0.hasPrefix("load") } == false)
    #expect(world.readinessAsked().allSatisfy { $0 == .parakeet })
    // The file's language is Automatic: dictation's English lock never reaches the engine.
    #expect(world.sharedLanguages() == [nil])
    #expect(DictationState(settings) == before)
  }

  @Test("a file on another model runs on its own copy and leaves dictation as it was")
  func copyRunLeavesDictation() async throws {
    let settings = try Self.settings()
    let before = DictationState(settings)
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.chooseFileLanguage(code: "el")
    await runToEnd(world)

    #expect(world.coordinator.state == .finished)
    #expect(world.readinessAsked().isEmpty, "a copy run never drives dictation's engine")
    #expect(world.sharedLanguages().isEmpty, "a copy run never decodes on dictation's engine")
    #expect(world.plans().first?.copy?.modelID == .cohereSmall)
    #expect(world.plans().first?.choice.language == .locked("el"))
    #expect(DictationState(settings) == before)
  }

  @Test("Use anyway and a download from the file's list change only the file")
  func fileChoicesLeaveDictation() async throws {
    let settings = try Self.settings()
    let before = DictationState(settings)
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileLanguage(code: "el")
    world.coordinator.useFileModelAnyway(.parakeet)
    #expect(world.coordinator.editedSpeech == FileSpeechChoice(model: .parakeet, language: .auto))

    world.coordinator.holdFileModelUntilDownloaded(.cohereLarge)
    #expect(world.coordinator.editedSpeech.model == .parakeet, "the file keeps its model meanwhile")
    world.coordinator.noteModelInstalled(.cohereSmall)
    #expect(
      world.coordinator.editedSpeech.model == .parakeet, "another model's download is not a pick")
    world.coordinator.noteModelInstalled(.cohereLarge)
    #expect(world.coordinator.editedSpeech.model == .cohereLarge)
    world.coordinator.useSpeechDraft()
    #expect(world.coordinator.fileSpeech.model == .cohereLarge)
    #expect(DictationState(settings) == before)
  }

  @Test("a paused download no longer lands on the file; Resume from the file holds it again")
  func pauseDropsFilePick() async throws {
    let world = makeWorld(settings: try Self.settings())
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileModel(.parakeet)
    world.coordinator.holdFileModelUntilDownloaded(.whisper)
    world.coordinator.personPausedDownload(.whisper)
    #expect(world.coordinator.downloadPick == .whisper, "the paused line stays")
    world.coordinator.noteModelInstalled(.whisper)
    #expect(world.coordinator.editedSpeech.model == .parakeet, "finished elsewhere: not switched")

    world.coordinator.holdFileModelUntilDownloaded(.whisper)
    world.coordinator.noteModelInstalled(.whisper)
    #expect(world.coordinator.editedSpeech.model == .whisper)
  }

  @Test("Download & use anyway sets the file's language to Automatic only when the model lands")
  func downloadAnywayLandsOnAutomatic() async throws {
    let settings = try Self.settings()
    let before = DictationState(settings)
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileLanguage(code: "ja")
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.holdFileModelUntilDownloaded(.parakeet, anyway: "ja")
    #expect(
      world.coordinator.editedSpeech == FileSpeechChoice(model: .whisper, language: .locked("ja")))
    world.coordinator.noteModelInstalled(.parakeet)
    #expect(world.coordinator.editedSpeech == FileSpeechChoice(model: .parakeet, language: .auto))
    #expect(DictationState(settings) == before)
  }

  @Test("a language changed during the download: the model lands only if it knows it")
  func languageChangedDuringDownload() async throws {
    let world = makeWorld(settings: try Self.settings())
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.chooseFileLanguage(code: "ja")
    world.coordinator.holdFileModelUntilDownloaded(.parakeet, anyway: "ja")
    world.coordinator.chooseFileLanguage(code: "hi")
    world.coordinator.noteModelInstalled(.parakeet)
    #expect(
      world.coordinator.editedSpeech == FileSpeechChoice(model: .whisper, language: .locked("hi")))
    #expect(world.coordinator.downloadPick == nil)

    world.coordinator.holdFileModelUntilDownloaded(.cohereLarge)
    world.coordinator.chooseFileLanguage(code: "el")
    world.coordinator.noteModelInstalled(.cohereLarge)
    #expect(
      world.coordinator.editedSpeech
        == FileSpeechChoice(model: .cohereLarge, language: .locked("el")))
  }

  @Test("a download lands on the file only while nothing else was picked and the file is the same")
  func downloadPickIsDropped() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.holdFileModelUntilDownloaded(.cohereLarge)
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.noteModelInstalled(.cohereLarge)
    #expect(world.coordinator.editedSpeech.model == .whisper, "a later pick wins")

    world.coordinator.holdFileModelUntilDownloaded(.cohereLarge)
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.noteModelInstalled(.cohereLarge)
    #expect(
      world.coordinator.editedSpeech == FileSpeechChoice(model: .parakeet),
      "another file starts on dictation's model, on Automatic, and ignores the old download")
  }

  @Test("Cancel on the speech model page keeps the file's choice, a later download included")
  func cancelDropsTheDraft() async throws {
    let world = makeWorld(settings: try Self.settings())
    await chooseFile(world)
    let kept = world.coordinator.fileSpeech
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.chooseFileLanguage(code: "el")
    #expect(world.coordinator.fileSpeech == kept, "nothing is written before Use")
    world.coordinator.holdFileModelUntilDownloaded(.cohereLarge)
    world.coordinator.cancelSetupPage()
    world.coordinator.noteModelInstalled(.cohereLarge)
    #expect(world.coordinator.fileSpeech == kept)
    #expect(world.coordinator.editedSpeech == kept)

    // Going to another page of the app is a Cancel too.
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.holdFileModelUntilDownloaded(.cohereLarge)
    world.coordinator.noteWizardDismissed()
    world.coordinator.noteModelInstalled(.cohereLarge)
    #expect(world.coordinator.fileSpeech == kept && world.coordinator.setupPage == .overview)

    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileLanguage(code: "el")
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.useSpeechDraft()
    #expect(
      world.coordinator.fileSpeech
        == FileSpeechChoice(model: .cohereSmall, language: .locked("el")))
    #expect(world.coordinator.setupPage == .overview)
  }

  @Test("a refusal opens the pop-up, and choosing another model answers the refusal")
  func modelChoiceAnswersTheRefusal() async throws {
    let world = makeWorld(settings: try Self.settings(), admits: { $0 != .cohereLarge })
    await chooseFile(world)
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileModel(.cohereLarge)
    world.coordinator.useSpeechDraft()
    #expect(world.coordinator.problemIsOpen == false)
    world.coordinator.start()
    #expect(await settle { world.coordinator.state == .rejected(.engineNotInstalled) })
    #expect(world.coordinator.problemIsOpen)
    world.coordinator.closeProblem()

    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.cancelSetupPage()
    #expect(
      world.coordinator.state == .rejected(.engineNotInstalled), "Cancel keeps the refusal")
    world.coordinator.openSetupPage(.speechModel)
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.useSpeechDraft()
    let name = try #require(world.coordinator.file?.name)
    #expect(world.coordinator.state == .ready(fileName: name, seconds: 1))
  }

  @Test("Stop during a copy decode leaves dictation as it was and unloads before the claim goes")
  func stopDuringCopyDecode() async throws {
    let settings = try Self.settings()
    let before = DictationState(settings)
    let world = makeWorld(settings: settings)
    world.copies.holdsDecode = true
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.start()
    #expect(await settle { world.copies.isDecodeHeld })

    world.coordinator.stop()
    #expect(world.coordinator.isEngineHeld, "the claim waits for the decode to exit")
    world.copies.releaseDecode()
    #expect(await settle { world.coordinator.isEngineHeld == false })

    #expect(world.log.entries == ["load cohere-small", "decode auto", "unload", "release"])
    #expect(world.log.entries.filter { $0 == "unload" }.count == 1)
    #expect(DictationState(settings) == before)
  }

  // MARK: - The copy's order

  @Test("a copy run loads, decodes, unloads, and only then readies the polisher")
  func copyOrder() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.chooseFileModel(.whisper)
    await runToEnd(world)

    #expect(world.coordinator.state == .finished)
    #expect(
      world.log.entries == ["load whisper", "decode auto", "unload", "polish prepare", "release"])
  }

  @Test("dictation's model changing during a copy run does not touch the file's run")
  func dictationChangeMidCopy() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    world.copies.holdsDecode = true
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.start()
    #expect(await settle { world.copies.isDecodeHeld })
    settings.selectedSpeechModel = .cohereSmall
    world.copies.releaseDecode()
    #expect(await settle { world.coordinator.state == .finished })
    #expect(world.coordinator.rawTranscript == "Kalimera. Ti kaneis?")
  }

  @Test("a model that is not installed is refused before anything loads; nothing downloads")
  func missingModel() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings, admits: { $0 != .cohereLarge })
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereLarge)
    world.coordinator.start()
    #expect(await settle { world.coordinator.state == .rejected(.engineNotInstalled) })
    #expect(world.log.entries.isEmpty, "no load, no claim: \(world.log.entries)")
    #expect(world.plans().isEmpty)
  }

  @Test("a copy whose model went away at load is the installed-model refusal")
  func copyGoneAtLoad() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    world.copies.loadError = ImportedModelUnavailable()
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.start()
    #expect(await settle { world.coordinator.state == .rejected(.engineNotInstalled) })
    #expect(await settle { world.coordinator.isEngineHeld == false })
    #expect(world.log.entries == ["load cohere-small", "unload", "release"])
  }

  @Test("a language the file's model does not know refuses Start with no run")
  func mismatchRefusesStart() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    // Parakeet does not know Japanese.
    world.coordinator.chooseFileLanguage(code: "ja")
    let generation = world.coordinator.generation
    world.coordinator.start()
    #expect(world.coordinator.generation == generation, "no run began")
    #expect(world.coordinator.step != .working)
    #expect(world.plans().isEmpty && world.log.entries.isEmpty)
  }

  @Test("the file's model and language cannot change while it runs")
  func noChangeWhileRunning() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    world.copies.holdsDecode = true
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.start()
    #expect(await settle { world.copies.isDecodeHeld })
    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.chooseFileLanguage(code: "de")
    #expect(world.coordinator.fileSpeech == FileSpeechChoice(model: .cohereSmall))
    world.copies.releaseDecode()
    #expect(await settle { world.coordinator.state == .finished })
  }

  // MARK: - What is saved

  @Test("the History row names its model; an incomplete text is kept, flagged, with no message")
  func incompleteTextIsKept() async throws {
    let settings = try Self.settings()
    let world = makeWorld(
      settings: settings,
      copyResult: ASRResult(
        text: "The first half only.", language: "en", duration: 0, processingTime: 0,
        backendType: .cohere, incomplete: .cutShort))
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereLarge)
    await runToEnd(world)

    #expect(world.coordinator.state == .finished, "no refusal, no notice")
    #expect(world.coordinator.rawTranscript == "The first half only.")
    let rows = world.rows()
    #expect(rows.count == 1)
    #expect(rows.first?.speechModel == .cohereLarge)
    #expect(rows.first?.incomplete == .cutShort, "the final write keeps the flag")
  }

  @Test("an incomplete transcription with no words is the ordinary failure, never no speech")
  func incompleteEmptyIsFailure() async throws {
    let settings = try Self.settings()
    let world = makeWorld(
      settings: settings,
      copyResult: ASRResult(
        text: "  ", language: nil, duration: 0, processingTime: 0, backendType: .cohere,
        incomplete: .repeated))
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.start()
    #expect(
      await settle {
        if case .rejected(.failed) = world.coordinator.state { return true } else { return false }
      })
    #expect(world.rows().isEmpty)
  }

  @Test("a row from dictation's model names that model")
  func sharedRowNamesModel() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    await runToEnd(world)
    #expect(world.rows().first?.speechModel == .parakeet)
    #expect(world.rows().first?.incomplete == nil)
  }

  @Test("Clean it again freezes with the model and language the text came from")
  func cleanAgainUsesRunModel() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    world.coordinator.chooseFileLanguage(code: "el")
    await runToEnd(world)
    #expect(world.coordinator.state == .finished)

    world.coordinator.chooseFileModel(.whisper)
    world.coordinator.chooseFileLanguage(code: nil)
    settings.selectedSpeechModel = .whisper
    world.coordinator.rePolish()
    #expect(
      await settle { world.coordinator.state == .finished && !world.coordinator.isEngineHeld })

    let last = try #require(world.plans().last)
    #expect(world.plans().count == 2)
    #expect(last.choice.model == .cohereSmall)
    #expect(last.choice.language == .locked("el"))
    #expect(
      world.log.entries.filter { $0.hasPrefix("load") }.count == 1, "nothing transcribes again")
  }

  @Test("Done names the model that wrote the words, never the list or dictation's model now")
  func doneNamesRunModel() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    #expect(TranscribeFileView.speechModelName(world.coordinator) == nil, "no run yet")
    world.coordinator.chooseFileModel(.cohereLarge)
    await runToEnd(world)
    #expect(world.coordinator.state == .finished)
    #expect(TranscribeFileView.speechModelName(world.coordinator) == "Cohere Large")
    #expect(
      TranscribeFileView.speechModelSpoken("Cohere Large") == "Speech engine: Cohere Large")

    // A later pick in the file's list, a dictation change and Clean it again keep the name.
    world.coordinator.chooseFileModel(.whisper)
    settings.selectedSpeechModel = .cohereSmall
    world.coordinator.rePolish()
    #expect(
      await settle { world.coordinator.state == .finished && !world.coordinator.isEngineHeld })
    #expect(TranscribeFileView.speechModelName(world.coordinator) == "Cohere Large")

    // A new transcription forgets it, and the next file names its own model.
    world.coordinator.startOver()
    #expect(TranscribeFileView.speechModelName(world.coordinator) == nil)
    await chooseFile(world)
    world.coordinator.chooseFileModel(.whisper)
    await runToEnd(world)
    #expect(world.coordinator.state == .finished)
    #expect(TranscribeFileView.speechModelName(world.coordinator) == "Whisper")
  }

  @Test("a Stop before the first words shows no model on an empty Done")
  func doneNamesNoModelWithoutWords() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    world.copies.holdsDecode = true
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereLarge)
    world.coordinator.start()
    #expect(await settle { world.copies.isDecodeHeld })
    world.coordinator.stop()
    world.copies.releaseDecode()
    #expect(await settle { world.coordinator.isEngineHeld == false })
    #expect(world.coordinator.step == .done)
    #expect(world.coordinator.runSpeech?.model == .cohereLarge, "the run was frozen")
    #expect(TranscribeFileView.speechModelName(world.coordinator) == nil, "no words, no claim")
  }

  @Test("Done names Parakeet when the file ran on dictation's own model")
  func doneNamesSharedModel() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    await runToEnd(world)
    #expect(world.coordinator.state == .finished)
    #expect(TranscribeFileView.speechModelName(world.coordinator) == "Parakeet")
  }

  @Test("Working says how long a model with no progress usually takes for this file")
  func usualTimeLine() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    #expect(
      world.coordinator.usualTranscriptionText(model: .cohereLarge)
        == "Usually under a minute for this file")
  }

  // MARK: - A model with no times

  @Test("a Cohere result with no times stores no turns and offers no subtitles or speaker retry")
  func cohereWithoutTimes() async throws {
    let settings = try Self.settings()
    let world = makeWorld(settings: settings)
    await chooseFile(world)
    world.coordinator.chooseFileModel(.cohereSmall)
    await runToEnd(world)
    #expect(world.coordinator.state == .finished)
    #expect(world.rows().last?.turns == nil)
    #expect(world.coordinator.subtitleCapabilities.canExport == false)
    #expect(world.coordinator.canRetrySpeakerAnalysis == false)
  }
}
