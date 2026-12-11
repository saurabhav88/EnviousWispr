import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Testing

@testable import EnviousWisprAppKit

private final class ModalTestPanel: NSPanel {}

/// #5194 / #4825 / #4898: Real AppKit modal boundary (`NSApp.runModal(for:)`).
///
/// Proves on `origin/main` (parent RED) that `CenteredRelocationPresenter.showFailure` freezes
/// `DispatchQueue.main` and `@MainActor` tasks past the AppHang timeout (`ObservabilityBootstrap.appHangTimeout`) while open, and
/// passes after migrating onto `MainRunLoopModal`. Also owns unit boundary checks that open live
/// `NSApp.runModal(for:)` windows so the everyday test lane never invokes process-wide modal loops.
@MainActor
@Suite(.tags(.productOutcome, .realBoundary), .realBoundaryRun, .serialized)
struct MainRunLoopModalRealBoundaryTests {
  init() {
    _ = NSApplication.shared
  }

  nonisolated private static var appKitAvailable: Bool {
    NSClassFromString("NSApplication") != nil
  }

  private static func waitUntil(
    timeout: TimeInterval = 2, _ condition: @MainActor () -> Bool
  ) async {
    // deadline-fallback: stop polling if condition never becomes true
    let end = Date().addingTimeInterval(timeout)
    while !condition(), Date() < end {
      try? await Task.sleep(for: .milliseconds(5))
    }
  }

  @Test(
    "CenteredRelocationPresenter.showFailure keeps DispatchQueue.main and @MainActor alive across the AppHang timeout",
    .enabled(if: appKitAvailable))
  func showFailureDoesNotBlockMainQueueOrMainActor() async throws {
    try await assertHeartbeatsDuringModal { presenter in
      await presenter.showFailure(.nothingMoved(.diskFull))
    }
  }

  @Test(
    "CenteredRelocationPresenter.present keeps DispatchQueue.main and @MainActor alive across the AppHang timeout",
    .enabled(if: appKitAvailable))
  func presentMoveOfferDoesNotBlockMainQueueOrMainActor() async throws {
    try await assertHeartbeatsDuringModal { presenter in
      _ = await presenter.present()
    }
  }

  @Test(
    "single-flight runPanel refuses open overlaps and runs once clear",
    .enabled(if: appKitAvailable))
  func singleFlightRefusalAndSequentialReuse() async {
    let stopTimer = Timer(timeInterval: 1.5, repeats: true) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(stopTimer, forMode: .modalPanel)
    RunLoop.main.add(stopTimer, forMode: .default)
    defer { stopTimer.invalidate() }

    var openOverlapRefused = false
    var builtOverlap = false
    let modalTask = Task { @MainActor in
      await MainRunLoopModal.runWindowModal {
        let panel = ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true)
        Task { @MainActor in
          let result: Int? = await MainRunLoopModal.runPanel {
            builtOverlap = true
            return (NSSavePanel(), { _ in 3 })
          }
          openOverlapRefused = (result == nil)
          NSApp.stopModal()
        }
        return (panel, { _ in 10 })
      }
    }
    let modalResult = await modalTask.value
    #expect(modalResult == 10)
    #expect(openOverlapRefused == true)
    #expect(builtOverlap == false)
    #expect(MainRunLoopModal.isActive == false)

    var builtSequential = false
    let sequentialResult: Int? = await MainRunLoopModal.runPanel {
      builtSequential = true
      return nil
    }
    #expect(sequentialResult == nil)
    #expect(builtSequential == true)
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test(
    "waitUntilClosed wakes immediately on Task cancellation while modal remains onscreen",
    .enabled(if: appKitAvailable))
  func waitUntilClosedCancellationAndRelease() async {
    let fallbackTimer = Timer(timeInterval: 5.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    RunLoop.main.add(fallbackTimer, forMode: .default)
    defer { fallbackTimer.invalidate() }

    let activeTask = Task { @MainActor in
      await MainRunLoopModal.runWindowModal {
        let panel = ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true)
        return (panel, { _ in 1 })
      }
    }
    await Self.waitUntil { MainRunLoopModal.isPresentedActive }
    #expect(MainRunLoopModal.isPresentedActive == true)

    let waiter = Task { @MainActor in
      await MainRunLoopModal.waitUntilClosed(reason: "cancelTest")
    }
    await Self.waitUntil { MainRunLoopModal.hasWaiter }
    waiter.cancel()
    await waiter.value

    // Cancellation must wake waitUntilClosed while the modal itself is still open.
    #expect(MainRunLoopModal.isActive == true)
    #expect(MainRunLoopModal.isPresentedActive == true)
    #expect(MainRunLoopModal.hasWaiter == false)

    activeTask.cancel()
    NSApp.stopModal()
    await Self.waitUntil { !MainRunLoopModal.isActive }
    _ = await activeTask.value
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test(
    "queued runWindowModal skips presenting when eligibility becomes false while waiting",
    .enabled(if: appKitAvailable))
  func queuedSkipsWhenIneligible() async {
    let fallbackTimer = Timer(timeInterval: 5.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    RunLoop.main.add(fallbackTimer, forMode: .default)
    defer { fallbackTimer.invalidate() }

    var eligible = true
    var built = false
    let blocker = Task { @MainActor in
      await MainRunLoopModal.runWindowModal {
        let panel = ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true)
        return (panel, { _ in 1 })
      }
    }
    await Self.waitUntil { MainRunLoopModal.isPresentedActive }
    let queued = Task { @MainActor in
      await MainRunLoopModal.runWindowModal(queued: true, isEligible: { eligible }) {
        built = true
        return (ModalTestPanel(), { _ in 2 })
      }
    }
    await Self.waitUntil { MainRunLoopModal.hasWaiter }
    eligible = false
    blocker.cancel()
    NSApp.stopModal()
    _ = await blocker.value
    let result = await queued.value
    #expect(result == nil)
    #expect(built == false)
  }

  @Test(
    "early pre-offer unavailable share nests over active Move card and keeps original message",
    .enabled(if: appKitAvailable))
  func preflightShareGateNestsOverActiveRelocationOffer() async {
    let eligibility: PreflightShareNoticeGate.Eligibility = .awaitOfferOrProgress
    var presentedPlacements: [(MainRunLoopModal.AlertPlacement, String)] = []
    var observedOfferID: UUID?

    // deadline-fallback: stop modal if nested share never fires
    let fallbackTimer = Timer(timeInterval: 2.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    RunLoop.main.add(fallbackTimer, forMode: .default)
    defer { fallbackTimer.invalidate() }

    let gate = PreflightShareNoticeGate { placement, notice in
      presentedPlacements.append((placement, notice.messageText))
      NSApp.stopModal()
      return true
    }

    // Share arrives BEFORE Move offer presents; must wait rather than displace the Move offer.
    gate.enqueue(.unavailable) { _ in eligibility }
    #expect(MainRunLoopModal.isActive == false)

    let offerResult = await MainRunLoopModal.runWindowModal(role: .relocationOffer) {
      observedOfferID = MainRunLoopModal.activeRelocationOfferID
      return (
        ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true),
        { _ in 42 }
      )
    }

    #expect(offerResult == 42)
    #expect(observedOfferID != nil)
    #expect(presentedPlacements.count == 1)
    #expect(presentedPlacements.first?.1 == SharedMediaNotice.unavailable.messageText)
    if case .nestedOverRelocationOffer(let nestedOfferID, _) = presentedPlacements.first?.0 {
      #expect(nestedOfferID == observedOfferID)
    } else {
      Issue.record("expected nestedOverRelocationOffer placement")
    }
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test(
    "nested share notice retries standalone without parking if Move offer closes before presentAlert returns false",
    .enabled(if: appKitAvailable))
  func nestedShareRetriesStandaloneAfterOfferCloses() async {
    var eligibility: PreflightShareNoticeGate.Eligibility = .awaitOfferOrProgress
    var placements: [MainRunLoopModal.AlertPlacement] = []

    // deadline-fallback: ensure test never stalls on modal runloop
    let fallbackTimer = Timer(timeInterval: 3.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    RunLoop.main.add(fallbackTimer, forMode: .default)
    defer { fallbackTimer.invalidate() }

    let gate = PreflightShareNoticeGate { placement, _ in
      placements.append(placement)
      if case .nestedOverRelocationOffer = placement {
        // Close the Move offer and let its release notification fire BEFORE returning false.
        eligibility = .eligibleStandalone
        NSApp.stopModal()
        await MainRunLoopModal.waitUntilClosed(reason: "simulatePreReturnClose")
        return false
      }
      return true
    }

    gate.enqueue(.unavailable) { _ in eligibility }
    let offerResult: Int? = await MainRunLoopModal.runWindowModal(role: .relocationOffer) {
      (
        ModalTestPanel(
          contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
          styleMask: [.borderless], backing: .buffered, defer: true),
        { _ in 7 }
      )
    }
    #expect(offerResult == 7)
    await Self.waitUntil { placements.count == 2 }
    #expect(placements.count == 2)
    if case .queued = placements.last {
    } else {
      Issue.record("expected .queued retry after Move offer closed, got \(placements)")
    }
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test(
    "PR 1B file panels refuse open overlaps without blocking or evaluating post-OK work",
    .enabled(if: appKitAvailable))
  func allPR1BPanelEntryPointsRefuseOpenOverlapWithoutBlocking() async {
    let fallbackTimer = Timer(timeInterval: 3.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    RunLoop.main.add(fallbackTimer, forMode: .default)
    defer { fallbackTimer.invalidate() }

    var snippetsRefreshed = false
    var transcribeTextEvaluated = false
    var snippetsOutcome: SnippetsExportAction.Outcome?
    var wordsSelection: (URL, CustomWordsExportFormat)?
    var wordsImportURL: URL?
    var snippetImportURL: URL?
    var transcribeOutcome: TranscribeFileExport.SaveOutcome?
    var historySaveURL: URL?
    var historyDest: (url: URL, approved: DictationRecordings.FileStamp?)?

    let vocabulary = SnippetVocabulary(
      snippets: [Snippet(trigger: "t", expansion: "e")], keyword: "hey", generation: 1)

    let modalResult: Int? = await MainRunLoopModal.runWindowModal {
      let panel = ModalTestPanel(
        contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
        styleMask: [.borderless], backing: .buffered, defer: true)
      Task { @MainActor in
        snippetsOutcome = await SnippetsExportAction.run(
          vocabulary: vocabulary,
          currentVocabulary: {
            snippetsRefreshed = true
            return .notVerified(vocabulary)
          }
        )
        wordsSelection = await CustomWordsExportPanel.chooseDestination(
          exportableCount: 1, formats: [.json, .csv])
        wordsImportURL = await CustomWordsImportFilePanel.chooseFile()
        snippetImportURL = await SnippetImportFilePanel.chooseFile()
        transcribeOutcome = await TranscribeFileExport.save(
          suggestedName: "Sample",
          text: {
            transcribeTextEvaluated = true
            return "Transcript"
          }
        )
        historySaveURL = await HistoryDelivery.chooseSaveURL(
          defaultName: "Transcript", types: [.plainText])
        historyDest = await HistoryAudioExport.Effects.live.chooseURL("Recording")
        NSApp.stopModal()
      }
      return (panel, { _ in 99 })
    }

    #expect(modalResult == 99)
    #expect(snippetsOutcome == .cancelled)
    #expect(snippetsRefreshed == false)
    #expect(wordsSelection == nil)
    #expect(wordsImportURL == nil)
    #expect(snippetImportURL == nil)
    #expect(transcribeOutcome == nil)
    #expect(transcribeTextEvaluated == false)
    #expect(historySaveURL == nil)
    #expect(historyDest == nil)
    #expect(MainRunLoopModal.isActive == false)
  }

  @Test(
    "overlapping approved audio saves wait for active modal reservation and never both replace the same file version",
    .enabled(if: appKitAvailable))
  func overlappingApprovedAudioSavesSerializeAcrossLiveModalBarrier() async throws {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-audio-barrier-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let source1 = dir.appendingPathComponent("src1.m4a")
    let source2 = dir.appendingPathComponent("src2.m4a")
    try Data("recording-one".utf8).write(to: source1)
    try Data("recording-two".utf8).write(to: source2)

    let destination = dir.appendingPathComponent("Shared.m4a")
    try Data("original-version".utf8).write(to: destination)
    let sharedStamp = DictationRecordings.FileStamp.read(destination)

    var notices1: [HistoryAudioExport.Notice] = []
    var notices2: [HistoryAudioExport.Notice] = []
    var export1Admitted = false

    let export1 = HistoryAudioExport(
      effects: HistoryAudioExport.Effects(
        chooseURL: { _ in (url: destination, approved: sharedStamp) },
        reveal: { _ in },
        notify: { notice, _ in notices1.append(notice) }
      )
    )
    let export2 = HistoryAudioExport(
      effects: HistoryAudioExport.Effects(
        chooseURL: { _ in (url: destination, approved: sharedStamp) },
        reveal: { _ in },
        notify: { notice, _ in notices2.append(notice) }
      )
    )

    // Hold a live modal reservation representing Save 2's open picker while Save 1 finishes
    // staging off-main, then verify Save 1 stays parked until the modal reservation closes.
    // deadline-fallback: stop modal if test stalls
    let fallbackTimer = Timer(timeInterval: 3.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(fallbackTimer, forMode: .modalPanel)
    RunLoop.main.add(fallbackTimer, forMode: .default)
    defer { fallbackTimer.invalidate() }

    var save1Task: Task<HistoryAudioExport.Outcome, Never>?
    var destinationWhileModalOpen: Data?
    var save1ParkedOnBarrier = false

    let modalResult: Int? = await MainRunLoopModal.runWindowModal {
      let panel = ModalTestPanel(
        contentRect: NSRect(x: 0, y: 0, width: 40, height: 40),
        styleMask: [.borderless], backing: .buffered, defer: true)
      Task { @MainActor in
        save1Task = export1.save(
          HistoryAudioExport.Request(
            key: .dictation(UUID()), defaultName: "Shared",
            admit: {
              export1Admitted = true
              return .file(source1)
            },
            check: { .deliverable }
          )
        )
        // Give Save 1 time to stage off-main and park on MainRunLoopModal.waitUntilClosed.
        await Self.waitUntil { export1Admitted && MainRunLoopModal.hasWaiter }
        save1ParkedOnBarrier = MainRunLoopModal.hasWaiter
        destinationWhileModalOpen = try? Data(contentsOf: destination)
        NSApp.stopModal()
      }
      return (panel, { _ in 11 })
    }

    #expect(modalResult == 11)
    #expect(save1ParkedOnBarrier == true)
    #expect(destinationWhileModalOpen == Data("original-version".utf8))

    let outcome1 = await save1Task?.value
    let outcome2 = await export2.save(
      HistoryAudioExport.Request(
        key: .dictation(UUID()), defaultName: "Shared",
        admit: { .file(source2) },
        check: { .deliverable }
      )
    )?.value

    #expect(outcome1 == .saved(destination))
    #expect(outcome2 == .notSaved(.targetChanged))
    #expect(try Data(contentsOf: destination) == Data("recording-one".utf8))
    #expect(notices1.isEmpty)
    #expect(notices2 == [.targetChanged])
    #expect(MainRunLoopModal.isActive == false)
  }

  private func assertHeartbeatsDuringModal(
    _ runModal: @escaping @MainActor (CenteredRelocationPresenter) async -> Void
  ) async throws {
    #expect(MainRunLoopModal.isActive == false)
    let effects = RecordingDesktopPresentationEffects()
    let presenter = CenteredRelocationPresenter(application: effects, panels: effects)

    // Arm an independent RunLoop failsafe BEFORE launching presentationTask so that if a
    // regression ever runs a synchronous blocking NSApp.runModal directly on @MainActor, the
    // modal still exits and fails assertions instead of hanging the suite.
    // deadline-fallback: stop any blocking modal loop 3s after the AppHang timeout
    let hangBound = ObservabilityBootstrap.appHangTimeout
    let failsafeTimer = Timer(timeInterval: hangBound + 3.0, repeats: false) { _ in
      MainActor.assumeIsolated { NSApp.stopModal() }
    }
    RunLoop.main.add(failsafeTimer, forMode: .modalPanel)
    RunLoop.main.add(failsafeTimer, forMode: .default)
    defer { failsafeTimer.invalidate() }

    let presentationTask = Task { @MainActor in
      await runModal(presenter)
    }
    // deadline-fallback: abort waiting if the modal fails to enter presentation within 2.0s
    let openDeadline = Task { @MainActor in
      try? await Task.sleep(for: .seconds(2))
      if !MainRunLoopModal.isPresentedActive {
        presentationTask.cancel()
        MainRunLoopModal.notifyStateWaiters()
      }
    }
    defer { openDeadline.cancel() }

    while !MainRunLoopModal.isPresentedActive, !presentationTask.isCancelled {
      await MainRunLoopModal.waitForStateChange()
    }
    let modalOpened = MainRunLoopModal.isPresentedActive
    try #require(modalOpened, "tested modal did not enter presentation before open deadline")

    final class HeartbeatBox: @unchecked Sendable {
      var closedAt: TimeInterval?
    }
    let box = HeartbeatBox()
    var mainQueueTimes: [TimeInterval] = []
    var mainActorTimes: [TimeInterval] = []
    let modalStart = ProcessInfo.processInfo.systemUptime

    let queueTimer = DispatchSource.makeTimerSource(queue: .main)
    queueTimer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
    queueTimer.setEventHandler {
      if box.closedAt == nil {
        mainQueueTimes.append(ProcessInfo.processInfo.systemUptime - modalStart)
      }
    }
    queueTimer.resume()
    defer { queueTimer.cancel() }

    let actorTask = Task { @MainActor in
      while !Task.isCancelled && box.closedAt == nil {
        try? await Task.sleep(for: .milliseconds(250))
        if box.closedAt == nil {
          mainActorTimes.append(ProcessInfo.processInfo.systemUptime - modalStart)
        }
      }
    }
    defer { actorTask.cancel() }

    let dismissTimer = Timer(timeInterval: hangBound + 0.3, repeats: false) { _ in
      MainActor.assumeIsolated {
        box.closedAt = ProcessInfo.processInfo.systemUptime - modalStart
        NSApp.stopModal()
      }
    }
    RunLoop.main.add(dismissTimer, forMode: .modalPanel)
    RunLoop.main.add(dismissTimer, forMode: .default)
    defer { dismissTimer.invalidate() }

    await presentationTask.value
    if box.closedAt == nil {
      box.closedAt = ProcessInfo.processInfo.systemUptime - modalStart
    }

    let openDuration = try #require(box.closedAt)
    #expect(
      openDuration >= hangBound,
      "modal closed too early (\(openDuration)s) to cross \(hangBound)s AppHang bound")
    #expect(mainQueueTimes.count >= 4, "expected >=4 DispatchQueue.main ticks while open, got \(mainQueueTimes.count)")
    #expect(mainActorTimes.count >= 4, "expected >=4 @MainActor ticks while open, got \(mainActorTimes.count)")
    #expect(MainRunLoopModal.isActive == false)
  }
}
