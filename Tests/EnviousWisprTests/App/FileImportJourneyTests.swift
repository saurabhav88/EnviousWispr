import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5498 — the `file_import_journey` attempt summary. What fails when this fails: the
/// Transcribe a File funnel (files read → Start → result use) reads wrong numbers, an
/// attempt is sent twice or never, or a file's name reaches PostHog.
///
/// Tagged `.observabilityContract`: nothing here changes what a user sees.
@Suite(.tags(.observabilityContract))
@MainActor
struct FileImportJourneyTests {

  @MainActor
  private final class Box {
    var now = Date(timeIntervalSince1970: 1_000)
    var summaries: [TelemetryService.FileImportJourneySummary] = []
    var followsDictation = true
    var usageMetricsOn = true
    var failTranscribe = false
    var holdTranscribe = false
    var transcribeEntered = false
    func advance(_ seconds: Double) { now = now.addingTimeInterval(seconds) }
  }

  private struct ReadError: Error {}
  private struct EngineError: Error {}

  /// A distinctive name: no property of any row may contain it.
  private static let secretURL = URL(fileURLWithPath: "/tmp/Zebra-Secret-Interview.m4a")
  nonisolated private static let unreadableURL = URL(fileURLWithPath: "/tmp/Zebra-Unreadable-Interview.m4a")

  nonisolated private static func decoded(seconds: Double) -> AudioFileDecoder.Decoded {
    AudioFileDecoder.Decoded(
      samples: Array(repeating: 0.1, count: Int(seconds * 16_000)),
      seconds: seconds, byteCount: Int64(seconds * 32_000), codec: "AAC",
      sampleRate: 44_100, channelCount: 1)
  }

  private func makeCoordinator(_ box: Box, lease: EngineLease = EngineLease())
    -> FileImportCoordinator
  {
    FileImportCoordinator(
      decode: { url in
        if url == Self.unreadableURL { throw ReadError() }
        return Self.decoded(seconds: 1.0)
      },
      transcribe: { _, _, _, _ in
        box.transcribeEntered = true
        if box.failTranscribe { throw EngineError() }
        // settle: not a timing wait; a run held open until the test's Stop cancels it.
        if box.holdTranscribe { try await Task.sleep(for: .seconds(60)) }
        return ASRResult(
          text: "One. Two. Three.", language: nil, duration: 0, processingTime: 0,
          backendType: .parakeet)
      },
      emitJourneyTelemetry: { box.summaries.append($0) },
      polishFollowsDictationNow: { box.followsDictation },
      usageMetricsOn: { box.usageMetricsOn },
      journeyClock: { box.now },
      engineAdmission: .live(lease: lease, as: .fileImport),
      beginRun: { _ in
        FileImportCoordinator.RunConfiguration(
          polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
          ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet, asrModel: nil)
      },
      saveToHistory: { _ in },
      updateHistoryRow: { _ in true },
      mergeSpeakerFields: { _, _, _, _ in true },
      historyRowExists: { _ in true },
      processParts: serialFileImportTestProcessor { part, _ in
        FileImportRunner.PartOutcome(text: part, polishedText: part)
      })
  }

  private func chooseAndRead(_ coordinator: FileImportCoordinator, url: URL = secretURL) async {
    coordinator.choose(url: url)
    _ = await settleUntilObserved {
      if case .ready = coordinator.state { return true }
      if case .rejected = coordinator.state { return true }
      return false
    }
  }

  private func expectNoName(_ summary: TelemetryService.FileImportJourneySummary) {
    for (key, value) in summary.properties {
      let text = String(describing: value)
      #expect(!text.contains("Zebra") && !text.contains("Interview"), "\(key) leaked the name")
    }
  }

  @Test("a full attempt reports steps, Start, the AI Polish change and confirmed saves, once")
  func fullAttempt() async throws {
    let box = Box()
    let coordinator = makeCoordinator(box)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator)  // file ready at t=1000

    coordinator.goBack()  // to the file
    coordinator.advance()  // Set up again
    box.advance(10)
    coordinator.openSetupPage(.polish)  // at 1010
    coordinator.notePolishReadiness(.blocked(.needsSetup))
    box.advance(5)
    coordinator.notePolishChoiceChanged()
    coordinator.cancelSetupPage()  // at 1015: 5 s on AI polish, left while blocked
    #expect(coordinator.journey?.polishChangedInWizard == false, "Cancel put the engine back")
    box.advance(5)
    coordinator.openSetupPage(.polish)  // again at 1020
    coordinator.notePolishChoiceChanged()
    coordinator.notePolishReadiness(.ready)
    box.advance(2)
    coordinator.openSetupPage(.overview)  // at 1022: 7 s on AI polish in all
    box.followsDictation = false
    box.advance(8)
    coordinator.advance()  // Start pressed at 1030
    _ = await settleUntilObserved { coordinator.state == .finished }

    coordinator.noteFinishedCard(.shown)
    coordinator.noteFinishedCard(.opened)
    coordinator.noteFinishedCard(.shown)
    coordinator.notePlayedAudio()
    coordinator.noteCopyPressed()
    coordinator.noteSaveSucceeded(fileName: "Zebra-Secret-Interview.srt")
    coordinator.noteSaveSucceeded(fileName: "Zebra-Secret-Interview.txt")
    #expect(box.summaries.isEmpty, "nothing is sent while the attempt is open")
    coordinator.startOver()

    #expect(box.summaries.count == 1)
    let row = try #require(box.summaries.first)
    #expect(row.end == .startOver)
    #expect(row.source == "file")
    #expect(row.screenOpens == 1)
    #expect(row.fileReady)
    #expect(row.furthestStep == "done")
    #expect(row.backMoves == 1)
    #expect(row.polishSeconds == 7)
    #expect(row.polishBlocked == "needs_setup", "the first visit ended while blocked")
    #expect(row.polishChangedInWizard)
    #expect(row.startRequests == 1 && row.starts == 1)
    #expect(row.startSeconds == 30)
    #expect(row.polishFollowsDictation == false)
    #expect(row.lastStartRefusal == nil)
    #expect(row.stopped == false)
    #expect(row.resultAvailable)
    #expect(row.copyPresses == 1)
    #expect(row.savesSrt == 1 && row.savesTxt == 1 && row.savesVtt == 0)
    #expect(row.finishedCard == "opened", "a card shown later hid that one was opened")
    #expect(row.playedAudio)
    expectNoName(row)

    coordinator.flushJourney()
    #expect(box.summaries.count == 1, "New transcription opens no attempt until a pick or visit")
  }

  @Test("AI polish time pauses while the screen is closed")
  func polishPausesOffScreen() async throws {
    let box = Box()
    let coordinator = makeCoordinator(box)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator)
    coordinator.openSetupPage(.polish)  // at 1000
    box.advance(4)
    coordinator.noteWizardDismissed()  // 4 s counted
    box.advance(100)  // Settings closed: not counted
    coordinator.noteWizardPresented()
    box.advance(3)
    coordinator.flushJourney()  // 3 more
    let row = try #require(box.summaries.first)
    #expect(row.polishSeconds == 7)
    #expect(row.screenOpens == 2)
    #expect(row.furthestStep == "setup")
    #expect(row.finishedCard == "none" && row.playedAudio == false)
    #expect(row.started == false)
  }

  @Test("each pick is its own attempt, even after a refused read")
  func newFileBoundary() async throws {
    let box = Box()
    let coordinator = makeCoordinator(box)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator, url: Self.unreadableURL)  // refused: no file in hand
    #expect(box.summaries.isEmpty)
    await chooseAndRead(coordinator)  // the refused pick ends; this one reads

    #expect(box.summaries.count == 1)
    let refused = try #require(box.summaries.first)
    #expect(refused.end == .newFile)
    #expect(refused.screenOpens == 1, "the first pick adopts the screen visit")
    #expect(refused.fileReady == false)
    #expect(refused.uploadRefusal != nil)
    #expect(refused.started == false && refused.startRequests == 0)
    #expect(refused.startSeconds == nil)
    #expect(refused.furthestStep == "upload")
    expectNoName(refused)

    await chooseAndRead(coordinator)  // replaces a read file
    #expect(box.summaries.count == 2)
    #expect(box.summaries.last?.fileReady == true)
    #expect(box.summaries.last?.screenOpens == 0, "only real appearances are counted")
    #expect(box.summaries.last?.uploadRefusal == nil)
  }

  @Test("an attempt with nothing in it is never sent, and a flush sends an attempt only once")
  func emptyAndRepeatedFlush() async {
    let box = Box()
    let coordinator = makeCoordinator(box)
    coordinator.flushJourney()
    #expect(box.summaries.isEmpty, "never opened: no row")

    coordinator.noteWizardPresented()
    coordinator.noteWizardDismissed()
    coordinator.noteWizardPresented()
    coordinator.flushJourney()
    coordinator.flushJourney()
    #expect(box.summaries.count == 1)
    #expect(box.summaries.first?.screenOpens == 2)
    #expect(box.summaries.first?.fileReady == false)
    #expect(box.summaries.first?.source == nil)
  }

  @Test("a run failure after admission is not a Start refusal")
  func runFailureIsNotAStartRefusal() async throws {
    let box = Box()
    box.failTranscribe = true
    let coordinator = makeCoordinator(box)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator)
    coordinator.start()
    _ = await settleUntilObserved {
      if case .rejected = coordinator.state { return true } else { return false }
    }
    coordinator.flushJourney()
    let row = try #require(box.summaries.first)
    #expect(row.starts == 1, "the run was admitted before the engine failed")
    #expect(row.lastStartRefusal == nil, "file_import_completed owns run outcomes")
    #expect(row.uploadRefusal == nil)
    #expect(row.polishFollowsDictation == true)
  }

  @Test("a Start refused before admission is a Start refusal, and a later retry counts once")
  func refusedThenRetried() async throws {
    let box = Box()
    let lease = EngineLease()
    let coordinator = makeCoordinator(box, lease: lease)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator)
    guard case .granted(let held) = lease.admit(.dictation) else {
      Issue.record("the fixture could not take the engine")
      return
    }
    coordinator.start()  // refused at the press: the engine is busy
    #expect(coordinator.state == .rejected(.engineBusy(.dictation)))
    _ = lease.release(held)
    coordinator.retry()
    _ = await settleUntilObserved { coordinator.state == .finished }
    coordinator.flushJourney()
    let row = try #require(box.summaries.first)
    #expect(row.startRequests == 2)
    #expect(row.starts == 1)
    #expect(row.lastStartRefusal == "engine_busy")
  }

  @Test("Stop during a run is recorded")
  func stopIsRecorded() async throws {
    let box = Box()
    box.holdTranscribe = true
    let coordinator = makeCoordinator(box)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator)
    coordinator.start()
    _ = await settleUntilObserved { box.transcribeEntered }
    #expect(box.transcribeEntered, "the run really began before Stop")
    coordinator.stop()
    coordinator.flushJourney()
    let row = try #require(box.summaries.first)
    #expect(row.stopped)
    #expect(row.furthestStep == "done")
    #expect(row.end == .appExit)
  }

  @Test("an attempt that saw usage metrics off is never sent, even after sharing is back on")
  func usageMetricsOffIsNeverSent() async {
    let box = Box()
    let coordinator = makeCoordinator(box)
    coordinator.noteWizardPresented()
    await chooseAndRead(coordinator)
    coordinator.discardJourneyTelemetry()  // sharing turned off mid-attempt
    box.usageMetricsOn = true  // and back on
    coordinator.noteWizardDismissed()
    coordinator.noteWizardPresented()  // reopening does not start a fresh row for this file
    coordinator.startOver()
    #expect(box.summaries.isEmpty)

    box.usageMetricsOn = false  // an attempt that opens while sharing is off
    await chooseAndRead(coordinator)
    box.usageMetricsOn = true
    coordinator.flushJourney()
    #expect(box.summaries.isEmpty)

    await chooseAndRead(coordinator)  // a later attempt with sharing on is sent
    coordinator.flushJourney()
    #expect(box.summaries.count == 1)
  }

  /// An update banner click flushes telemetry and can then be refused (the app keeps
  /// running), so a flush must never end an attempt. The only way to send `app_exit` is
  /// `flushJourney()`, so its one caller must be the committed quit.
  @Test("only a committed quit ends an attempt as app_exit; a telemetry flush does not")
  func onlyQuitEndsAnAttempt() throws {
    let root = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let sources = root.appendingPathComponent("Sources")
    let files = try #require(
      FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
    var callers: [String] = []
    for case let url as URL in files where url.pathExtension == "swift" {
      let lines = try String(contentsOf: url, encoding: .utf8).components(separatedBy: "\n")
      var enclosing = "<top>"
      for line in lines {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("//") { continue }
        if let range = trimmed.range(of: "func ") {
          enclosing = String(trimmed[range.upperBound...].prefix { $0 != "(" })
        }
        if trimmed.contains("flushJourney()"), !trimmed.contains("func flushJourney") {
          callers.append("\(url.lastPathComponent):\(enclosing)")
        }
      }
    }
    #expect(callers == ["WisprBootstrapper.swift:applicationWillTerminate"])

    let bootstrapper = try String(
      contentsOf: sources.appendingPathComponent("EnviousWisprAppKit/App/WisprBootstrapper.swift"),
      encoding: .utf8)
    let flushHook = try #require(bootstrapper.range(of: "TelemetryService.shared.onBeforeFlush = {"))
    let hookBody = bootstrapper[flushHook.upperBound...].prefix { $0 != "}" }
    #expect(!hookBody.contains("Journey"), "the flush hook must not reach the attempt")
  }

  @Test("the row omits nil keys and carries no $value")
  func propertyShape() {
    var journey = FileImportJourney()
    journey.noteScreenOpened()
    journey.noteRefusal("cannot_read")
    let props = journey.summary(end: .appExit, now: Date(timeIntervalSince1970: 0)).properties
    #expect(props["$value"] == nil)
    #expect(props["start_seconds"] == nil)
    #expect(props["polish_follows_dictation"] == nil)
    #expect(props["source"] == nil)
    #expect(props["last_start_refusal"] == nil)
    #expect(props["upload_refusal"] as? String == "cannot_read")
    #expect(props["file_ready"] as? Bool == false)
    #expect(props["started"] as? Bool == false)
  }
}
