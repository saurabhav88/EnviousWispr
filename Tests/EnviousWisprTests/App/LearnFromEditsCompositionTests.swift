import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import SwiftUI
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprLLM

/// The composed learn-from-edits runtime (#996 chunk 5h): one holder, built
/// the way `WisprBootstrapper` builds it, with a scripted paste observer in
/// place of the accessibility API and a typed-in score in place of the model.
/// What a paste, a toggle, a recording start and a failed load do once the
/// pieces are wired; what the Settings environment receives.
@MainActor
@Suite("Learn from edits: composition (#996 chunk 5h)", .tags(.productOutcome), .serialized)
struct LearnFromEditsCompositionTests {
  typealias T = TelemetryService.LearnFromEditsTelemetry

  final class Armed {
    var work: OverlayScheduledWork?
  }

  struct Fixture {
    let settings: SettingsManager
    let customWords: CustomWordsCoordinator
    let packs: VocabularyPackManager
    let overlay: OverlayDirector
    let overlayHost: WindowlessOverlayHost
    let registry: PasteCompletionRegistry
    let observer: ObserverFake
    let clock: ObserverClock
    let judge: DictionaryJudge
    /// How many times the model was loaded, and the cause of every Sentry report.
    let loads: OSAllocatedUnfairLock<Int>
    let reports: OSAllocatedUnfairLock<[String]>
    let telemetry: LearnTelemetrySpy
    let wiring: LearnFromEditsWiring
    let dir: URL
  }

  private func fixture(modelLoads: Bool = true) async -> Fixture {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-learn-composition-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let name = "ew.learn.composition.\(UUID().uuidString)"
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: defaults)
    let customWords = CustomWordsCoordinator(
      manager: CustomWordsManager(fileURL: dir.appendingPathComponent("custom-words.json")))
    _ = await customWords.add(CustomWord(canonical: "Saira"))
    let packs = VocabularyPackManager(defaults: defaults)
    let armed = Armed()
    let overlayHost = WindowlessOverlayHost()
    let overlay = OverlayDirector(
      host: overlayHost,
      scheduler: .manual { armed.work = $0 },
      announce: { _ in },
      livePreview: .disabled,
      grantAccessibility: {}, openMicrophoneSettings: {}, openMicrophoneHelp: {}, advisoryHint: { _ in nil },
      selections: { .shipped },
      firstRenderSchedule: { $0() })
    let registry = PasteCompletionRegistry()
    let observer = ObserverFake()
    let clock = ObserverClock()
    let loads = OSAllocatedUnfairLock(initialState: 0)
    let reports = OSAllocatedUnfairLock(initialState: [String]())
    let availability = LearnFromEditsAvailability()
    let judge = DictionaryJudge(
      load: {
        loads.withLock { $0 += 1 }
        guard modelLoads else { throw OutputClassifierError.disabled(.missingFile) }
        return LearnScoreFake(learn: 9)
      },
      onUnavailable: LearnFromEditsWiring.judgeUnavailableHandler(
        availability: availability,
        reporter: LearnJudgeFailureReporter(osMajor: 27) { _, cause, _ in
          reports.withLock { $0.append(cause) }
        }))
    let telemetry = LearnTelemetrySpy()
    let activeApplications: @MainActor (String?) -> [ActiveApplication] = { _ in
      [ActiveApplication(pid: 42, bundleID: "com.apple.Notes", isFocusOwner: false)]
    }
    let wiring = LearnFromEditsWiring(
      settings: settings, customWords: customWords, packs: packs, overlay: overlay,
      pasteCompletionRegistry: registry, judge: judge, availability: availability,
      telemetry: telemetry, legacyLedgerDirectory: dir,
      observer: observer, scheduler: clock,
      activeApplications: activeApplications)
    return Fixture(
      settings: settings, customWords: customWords, packs: packs, overlay: overlay,
      overlayHost: overlayHost, registry: registry, observer: observer, clock: clock, judge: judge,
      loads: loads, reports: reports, telemetry: telemetry, wiring: wiring, dir: dir)
  }

  /// A delivered paste; `edits` stands in for its arrival session, which answers #996's capture
  /// request (#3106 PR A).
  private func paste(
    _ edits: EditCaptureFake? = nil, text: String = "Ask sarah today"
  ) -> PasteCompletionEvent {
    PasteCompletionEvent(
      pastedText: text, destinationBundleID: "com.apple.Notes", editCapture: edits)
  }

  @Test(
    "#3975: the words coordinator, Undo and the watcher share one learning memory, and a Settings delete reaches learn_refused_by_user"
  )
  func oneMemoryAndUserRefusalTelemetry() async throws {
    let f = await fixture()
    let word = CustomWord(canonical: "Kwmala", aliases: ["kumala"], learnedAliases: ["kumala"])
    await #expect(f.customWords.add(word) == nil)
    await #expect(f.customWords.deleteByUser(shownAs: word) == nil)
    #expect(f.telemetry.events.last == .refusedByUser(.deleteWord, .watching))
    let key = CorrectionPairKey.make(original: "kumala", corrected: "Kwmala")
    // The learned coordinator sees the same store: its save-time check refuses
    // once the second no lands.
    await f.customWords.learnMemory.recordUndo(key)
    await #expect(
      f.wiring.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
        == .blocked)
  }

  @Test("a model that does not load: the edit is not learned, Settings says Not available, Sentry hears it once, and the next paste is not watched (#5673)")
  func failedLoadLearnsNothing() async throws {
    let f = await fixture(modelLoads: false)
    #expect(f.wiring.availability.isAvailable && f.loads.withLock { $0 } == 0, "no question yet")
    let edits = EditCaptureFake()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    f.registry.emit(paste(edits))
    try #require(await waitUntil { f.observer.starts == 1 })
    f.observer.fire(.settled(region: "Ask Saira today"))
    #expect(
      await waitUntil { f.telemetry.events.contains(.judged(.classifier, .unavailable, 1, 0)) },
      "\(f.telemetry.events)")
    #expect(await waitUntil { !f.wiring.availability.isAvailable })
    f.observer.fire(.ended(.focusChanged))

    f.registry.emit(paste(edits))
    #expect(await waitUntil { f.telemetry.events.contains(.skipped(.modelUnavailable)) })
    #expect(f.observer.starts == 1 && f.loads.withLock { $0 } == 1)
    #expect(f.reports.withLock { $0 } == ["missing_file"])
    let saira = try #require(f.customWords.customWords.first { $0.canonical == "Saira" })
    #expect(saira.aliases.isEmpty && f.wiring.coordinator.undoRecord == nil)
  }

  /// When this fails, the fix of learned words loses its model while its switch is on, or the
  /// model stays in memory with nothing left to use it.
  @Test(
    "the model is let go only when neither learning nor fixing uses it; on again loads nothing until the next question (#5673)",
    arguments: [false, true])
  func lastUserOffReleasesTheModel(byEnableDictionary: Bool) async throws {
    let f = await fixture()
    let edits = EditCaptureFake()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0)),
      .captured(ObserverFake.target(pasted: "Ask zorab today", pastedAtMs: 0)),
    ]
    f.registry.emit(paste(edits))
    try #require(await waitUntil { f.observer.starts == 1 })
    f.observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { f.telemetry.events.contains(.added(.existingWord, .judge)) })
    #expect(f.loads.withLock { $0 } == 1)

    let lastSwitch: SettingsManager.SettingKey =
      byEnableDictionary ? .wordCorrectionEnabled : .fixLearnedWords
    func turn(_ key: SettingsManager.SettingKey, on isOn: Bool) {
      switch key {
      case .learnFromEdits: f.settings.learnFromEdits = isOn
      case .fixLearnedWords: f.settings.fixLearnedWords = isOn
      default: f.settings.wordCorrectionEnabled = isOn
      }
      f.wiring.settingChanged(key, settings: f.settings)
    }
    turn(.learnFromEdits, on: false)
    #expect(f.judge.isLoaded, "fixing learned words still uses it")
    turn(lastSwitch, on: false)
    #expect(f.judge.isLoaded == false)
    turn(lastSwitch, on: true)
    turn(.learnFromEdits, on: true)
    #expect(f.judge.loading == nil && f.loads.withLock { $0 } == 1)

    f.registry.emit(paste(edits, text: "Ask zorab today"))
    try #require(await waitUntil { f.observer.starts == 2 })
    f.observer.fire(.settled(region: "Ask Saurabh today"))
    #expect(await waitUntil { f.telemetry.events.contains(.added(.newWord, .judge)) })
    #expect(f.loads.withLock { $0 } == 2, "the first model was let go")
    #expect(f.reports.withLock { $0 }.isEmpty)
  }

  @Test("the graph is retained and wired: a paste with no judge is counted as model_unavailable, and a judged fix is saved at once and offered with Undo")
  func graphIsWired() async throws {
    let f = await fixture()
    #expect(f.wiring.coordinator.undoRecord == nil)
    // The registry holds the watcher weakly; the wiring is what keeps it alive.
    #expect(f.settings.learnFromEdits, "on by default")
    let edits = EditCaptureFake()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    f.registry.emit(paste(edits))
    #expect(await waitUntil { f.observer.starts == 1 }, "a paste through the registry started a watch")
    f.observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { f.telemetry.events.contains(.undoShown) }, "\(f.telemetry.events)")
    guard case .correctionLearned(let pill)? = f.overlay.renderModel.state.presentation?.content else {
      Issue.record("the Undo pill did not reach the overlay through the attached presenter")
      return
    }
    #expect(pill.canonical == "Saira" && pill.kind == .updated && pill.phase == .learned)
    let saira = try #require(f.customWords.customWords.first { $0.canonical == "Saira" })
    #expect(saira.aliases == ["sarah"] && saira.learnedAliases == ["sarah"], "durably saved and marked")
    #expect(f.telemetry.events.contains(.added(.existingWord, .judge)))
    #expect(f.telemetry.judgeRevisions == ["dj-1"])
    #expect(f.wiring.coordinator.undoRecord?.pillID == pill.id)
    f.overlay.dismissCurrent(.silent)

    let g = await fixture()
    g.wiring.availability.judgeBecameUnavailable()
    g.registry.emit(paste())
    #expect(await waitUntil { g.telemetry.events.contains(.skipped(.modelUnavailable)) }, "the paste reached the watcher and found no judge: \(g.telemetry.events)")
  }

  @Test(
    "× on the offered pill, through the composed graph, closes it and ends the Undo offer while the saved word stays; Undo then has nothing to claim"
  )
  func closeKeepsTheWordAndEndsTheOffer() async throws {
    let f = await fixture()
    let edits = EditCaptureFake()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    f.registry.emit(paste(edits))
    try #require(await waitUntil { f.observer.starts == 1 }, "a paste through the registry started a watch")
    f.observer.fire(.settled(region: "Ask Saira today"))
    try #require(await waitUntil { f.telemetry.events.contains(.undoShown) }, "\(f.telemetry.events)")
    guard case .correctionLearned(let pill)? = f.overlay.renderModel.state.presentation?.content else {
      Issue.record("the Undo pill did not reach the overlay")
      return
    }
    #expect(f.wiring.coordinator.undoRecord?.pillID == pill.id, "the offer was not live before ×")
    let eventsBefore = f.telemetry.events

    try f.overlayHost.sendCurrentUserActionThroughRoot(.dismissLearnedCorrection(pillID: pill.id))

    #expect(f.overlay.renderModel.state.presentation == nil, "× left the pill on screen")
    #expect(f.wiring.coordinator.undoRecord == nil, "the Undo offer outlived the pill")
    let saira = try #require(f.customWords.customWords.first { $0.canonical == "Saira" })
    #expect(saira.aliases == ["sarah"] && saira.learnedAliases == ["sarah"], "× took the saved word back")
    #expect(f.telemetry.events == eventsBefore, "× emitted telemetry")
    // The offer is gone: an Undo naming the closed pill finds no presentation and claims nothing.
    #expect(f.overlay.renderModel.state.presentation == nil)
    #expect(f.wiring.coordinator.claimUndo(pillID: pill.id) == nil)
    #expect(f.customWords.customWords.first { $0.canonical == "Saira" }?.aliases == ["sarah"])
  }

  @Test("with a serving judge a paste starts a watch; the toggle fan-out cancels it as toggle_off; a recording start finishes the next as next_dictation_started")
  func toggleAndRecordingReachTheWatcher() async {
    let f = await fixture()
    let edits = EditCaptureFake()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0)),
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0)),
    ]
    f.registry.emit(paste(edits))
    #expect(await waitUntil { f.observer.starts == 1 }, "a paste through the registry started a watch")

    f.settings.learnFromEdits = false
    f.wiring.settingChanged(.learnFromEdits, settings: f.settings)
    #expect(f.observer.stops == 1)
    #expect(f.telemetry.events.last == .skipped(.toggleOff))
    // An unrelated key reaches nothing.
    f.wiring.settingChanged(.appearance, settings: f.settings)
    #expect(f.observer.stops == 1)

    f.settings.learnFromEdits = true
    f.wiring.settingChanged(.learnFromEdits, settings: f.settings)
    f.registry.emit(paste(edits))
    #expect(await waitUntil { f.observer.starts == 2 })
    f.wiring.recordingStarted()
    // A live watch is finished, not cancelled: the observer reads the box once
    // more and flushes a pending fix before ending (#3090).
    #expect(f.observer.stops == 1 && f.observer.finishes == [.nextDictationStarted])
    #expect(f.telemetry.events.last == .observationEnded(.nextDictationStarted, 0, .native))
  }

  @Test("the Settings environment carries the availability that the watcher reads")
  func settingsEnvironment() async {
    let f = await fixture()
    struct Probe: View {
      @Environment(LearnFromEditsAvailability.self) var availability: LearnFromEditsAvailability?
      let report: @MainActor (LearnFromEditsAvailability?) -> Void
      var body: some View {
        Color.clear.onAppear { report(availability) }
      }
    }
    final class Seen {
      var availability: LearnFromEditsAvailability?
    }
    let seen = Seen()
    let root = Probe { seen.availability = $0 }
      // Only what the bootstrapper injects now.
      .environment(f.wiring.availability)
    let host = NSHostingView(rootView: AnyView(root.frame(width: 10, height: 10)))
    host.layoutSubtreeIfNeeded()
    _ = host.fittingSize
    #expect(seen.availability === f.wiring.availability)
  }
}
